#!/usr/bin/env python3
# 本机对清单源做真拉真解帧：ffmpeg 拉 6 秒，看是否能解出画面帧
import json, subprocess, sys, os, concurrent.futures as cf, hashlib, time

SRC = sys.argv[1] if len(sys.argv) > 1 else '/tmp/live39.json'
OUT = sys.argv[2] if len(sys.argv) > 2 else '/tmp/probe_now.json'
GROUPS = ('taiwan', 'adult')
UA = 'Mozilla/5.0 (iPad; CPU OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1'

def check(url):
    d = hashlib.md5(url.encode()).hexdigest()[:10]
    frame = f'/tmp/_pf_{d}.jpg'
    cmd = ['ffmpeg', '-hide_banner', '-loglevel', 'error', '-user_agent', UA,
           '-rw_timeout', '12000000', '-i', url, '-t', '6', '-frames:v', '1',
           '-y', frame]
    t0 = time.time()
    try:
        p = subprocess.run(cmd, capture_output=True, timeout=28)
        ok = os.path.exists(frame) and os.path.getsize(frame) > 2000
        err = p.stderr.decode('utf-8', 'ignore').strip().splitlines()
        err = err[-1][:180] if err else ''
        return ok, round(time.time() - t0, 2), err
    except subprocess.TimeoutExpired:
        return False, 28.0, 'timeout'
    finally:
        if os.path.exists(frame):
            os.remove(frame)

d = json.load(open(SRC))
jobs = []
for g in d['groups']:
    if g['id'] not in GROUPS:
        continue
    for c in g['channels']:
        for s in c.get('sources', []):
            jobs.append((g['id'], c['id'], c['name'], s['url'], c.get('gw')))

print('待测', len(jobs), flush=True)
res = []
with cf.ThreadPoolExecutor(max_workers=6) as ex:
    fut = {ex.submit(check, j[3]): j for j in jobs}
    done = 0
    for f in cf.as_completed(fut):
        j = fut[f]
        ok, el, err = f.result()
        done += 1
        res.append({'group': j[0], 'cid': j[1], 'name': j[2], 'url': j[3], 'gw': j[4],
                    'ok': ok, 'sec': el, 'err': err})
        if done % 20 == 0:
            print(f'  {done}/{len(jobs)} 活={sum(1 for r in res if r["ok"])}', flush=True)
json.dump(res, open(OUT, 'w'), ensure_ascii=False, indent=1)
alive = [r for r in res if r['ok']]
print('完成 活', len(alive), '/', len(res))
byg = {}
for r in res:
    a, b = byg.get(r['group'], (0, 0))
    byg[r['group']] = (a + (1 if r['ok'] else 0), b + 1)
print('分组:', byg)
names = {}
for r in res:
    names.setdefault((r['group'], r['name']), []).append(r['ok'])
dead = [k[1] for k, v in names.items() if not any(v)]
print('全灭台数:', len(dead), '/', len(names))
print('全灭台:', ' '.join(x for _, x in list(names.keys()) if not any(names[_]) )[:0])
for gid in GROUPS:
    dd = [k[1] for k in names if k[0] == gid and not any(names[k])]
    print(f'  {gid} 全灭 {len(dd)}:', '、'.join(dd))
