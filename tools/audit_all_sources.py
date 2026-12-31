#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""全量台源自检：逐台逐源真连、真取首片。
判死口径（跟 App 里一致，不误杀）：
  - 源站 404/5xx、返回网页 HTML、m3u8 里没有分片、分片取不到字节 → 死
  - 401/403（含 googlevideo 快照过期、面板限流）→ 不判死，标 403
  - rtp 组播 / 磁力 / 115 → 本机测不了，标 skip
"""
import json, sys, time, concurrent.futures as cf, urllib.request, urllib.error, ssl, re
from urllib.parse import urljoin

CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE
UA = 'ZakaTV-iPad/1.0'


def get(url, timeout=7, limit=200_000, rng=None):
    req = urllib.request.Request(url, headers={'User-Agent': UA})
    if rng:
        req.add_header('Range', rng)
    try:
        r = urllib.request.urlopen(req, timeout=timeout, context=CTX)
        return r.status, r.read(limit), r.headers.get('Content-Type', '')
    except urllib.error.HTTPError as e:
        return e.code, b'', e.headers.get('Content-Type', '') if e.headers else ''
    except Exception as e:
        return -1, str(e).encode()[:80], ''


def check(url):
    u = url.strip()
    if not u.startswith('http'):
        return ('skip', '非HTTP')
    if 'googlevideo.com' in u or 'manifest.googlevideo' in u:
        return ('skip', 'YouTube快照')
    st, body, ct = get(u, limit=400_000)
    if st in (401, 403, 429):
        return ('403', str(st))
    if st != 200:
        return ('dead', f'HTTP {st}')
    if b'#EXTM3U' in body[:4096]:
        segs = [l.strip() for l in body.decode('utf8', 'replace').splitlines()
                if l.strip() and not l.strip().startswith('#')]
        if not segs:
            return ('dead', '空清单')
        first = urljoin(u, segs[0])
        s2, b2, _ = get(first, limit=120_000)
        if s2 in (401, 403, 429):
            return ('403', f'分片 {s2}')
        if s2 != 200 or len(b2) < 1024:
            return ('dead', f'分片 {s2} {len(b2)}B')
        return ('ok', f'清单{len(body)}B 首片{len(b2)}B')
    # 裸流 / ts
    if len(body) < 1024:
        return ('dead', f'仅 {len(body)}B')
    low = body[:600].lower()
    if b'<html' in low or b'<!doctype' in low:
        return ('dead', '返回网页')
    return ('ok', f'裸流 {len(body)}B')


def main():
    d = json.load(open(sys.argv[1]))
    jobs = []
    for g in d['groups']:
        for c in g.get('channels', []):
            for s in c.get('sources', []) or []:
                jobs.append((g['id'], c['id'], c.get('name', ''), str(s.get('url', ''))))
    print('待检源', len(jobs), flush=True)
    res = []
    t0 = time.time()
    with cf.ThreadPoolExecutor(max_workers=60) as ex:
        futs = {ex.submit(check, u): (z, i, n, u) for z, i, n, u in jobs}
        done = 0
        for f in cf.as_completed(futs):
            z, i, n, u = futs[f]
            try:
                verdict, why = f.result()
            except Exception as e:
                verdict, why = 'dead', type(e).__name__
            res.append({'zone': z, 'id': i, 'name': n, 'url': u, 'verdict': verdict, 'why': why})
            done += 1
            if done % 300 == 0:
                print(f'  {done}/{len(jobs)}  {time.time()-t0:.0f}s', flush=True)
    json.dump(res, open(sys.argv[2], 'w'), ensure_ascii=False)
    from collections import Counter
    c = Counter(r['verdict'] for r in res)
    print('结果', dict(c), f'{time.time()-t0:.0f}s')
    # 每台是否还有活源
    bych = {}
    for r in res:
        bych.setdefault((r['zone'], r['id'], r['name']), []).append(r['verdict'])
    alive = sum(1 for v in bych.values() if 'ok' in v or '403' in v)
    print('台数', len(bych), '有活源(含403)', alive, '全死', len(bych) - alive)


if __name__ == '__main__':
    main()
