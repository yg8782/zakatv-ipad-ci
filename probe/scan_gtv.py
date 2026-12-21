#!/usr/bin/env python3
# 扫 4gtv 镜像 220.135.64.124:5050 的频道号：拉清单→补全绝对地址→ffmpeg 解帧→存帧认台
import subprocess, os, sys, json, concurrent.futures as cf, time, hashlib, urllib.parse

BASE = 'http://220.135.64.124:5050'
CH = sys.argv[1] if len(sys.argv) > 1 else '1-220'
OUTJ = '/tmp/gtv_scan.json'
FR = '/tmp/gtv_frames'
os.makedirs(FR, exist_ok=True)
lo, hi = [int(x) for x in CH.split('-')]

def fetch(url, obj=12):
    try:
        p = subprocess.run(['curl', '-s', '-m', str(obj), '--max-filesize', '400000', url],
                           capture_output=True, timeout=obj + 3)
        return p.stdout.decode('utf-8', 'ignore')
    except Exception:
        return ''

def probe(num):
    tag = f'4gtv-4gtv{num:03d}'
    url = f'{BASE}/of-{tag}/index.m3u8'
    txt = fetch(url, 12)
    if '#EXTINF' not in txt:
        return {'num': num, 'ok': False, 'why': 'no-list', 'len': len(txt)}
    lines = []
    for ln in txt.splitlines():
        ln = ln.strip()
        if not ln:
            continue
        if ln.startswith('#'):
            lines.append(ln)
        elif ln.startswith('/'):
            lines.append(BASE + ln)
        elif ln.startswith('http'):
            lines.append(ln)
        else:
            lines.append(urllib.parse.urljoin(url, ln))
    extinf = sum(1 for l in lines if l.startswith('#EXTINF'))
    loc = f'/tmp/_gl_{num}.m3u8'
    open(loc, 'w').write('\n'.join(lines) + '\n')
    frame = f'{FR}/{tag}.jpg'
    cmd = ['ffmpeg', '-hide_banner', '-loglevel', 'error', '-protocol_whitelist', 'file,http,https,tcp,tls,crypto', '-rw_timeout', '15000000',
           '-i', loc, '-t', '6', '-frames:v', '1', '-y', frame]
    t0 = time.time()
    try:
        subprocess.run(cmd, capture_output=True, timeout=32)
    except subprocess.TimeoutExpired:
        pass
    os.path.exists(loc) and os.remove(loc)
    ok = os.path.exists(frame) and os.path.getsize(frame) > 3000
    return {'num': num, 'tag': tag, 'ok': ok, 'segs': extinf,
            'sec': round(time.time() - t0, 1), 'bytes': len(txt),
            'frame': frame if ok else ''}

res = []
t0 = time.time()
with cf.ThreadPoolExecutor(max_workers=8) as ex:
    fut = {ex.submit(probe, n): n for n in range(lo, hi + 1)}
    for f in cf.as_completed(fut):
        res.append(f.result())
res.sort(key=lambda r: r['num'])
json.dump(res, open(OUTJ, 'w'), ensure_ascii=False)
ok = [r for r in res if r['ok']]
print(f'扫描 {lo}-{hi} 用时 {round(time.time()-t0)}s  有清单 {sum(1 for r in res if r.get("segs"))}  能解帧 {len(ok)}')
print('能解帧频道号:', ' '.join(f"{r['num']:03d}" for r in ok))
