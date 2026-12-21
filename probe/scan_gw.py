#!/usr/bin/env python3
# 扫网关频道表：给定线路组 s，扫 id 范围，记录 302 Location（不下载内容）
import subprocess, sys, json, concurrent.futures as cf, time

S = sys.argv[1]            # 线路组，如 3
IDS = sys.argv[2]          # 例 1-200
OUT = sys.argv[3]
lo, hi = [int(x) for x in IDS.split('-')]
BASE = 'http://43.143.112.172:8168/fytv/live.php?uid=13600944913&ukey=123456&id={i}&s=' + S

def one(i):
    cmd = ['curl', '-s', '-m', '14', '-o', '/dev/null', '-D', '-', '-A',
           'Mozilla/5.0 (iPad; CPU OS 16_0 like Mac OS X) AppleWebKit/605.1.15',
           BASE.format(i=i)]
    try:
        p = subprocess.run(cmd, capture_output=True, timeout=17)
        h = p.stdout.decode('utf-8', 'ignore').replace('\r', '')
    except subprocess.TimeoutExpired:
        return {'id': i, 'code': 'timeout', 'loc': ''}
    code = ''
    loc = ''
    for ln in h.splitlines():
        l = ln.lower()
        if l.startswith('http/'):
            code = ln.split()[1]
        elif l.startswith('location:'):
            loc = ln.split(':', 1)[1].strip()
    return {'id': i, 'code': code, 'loc': loc}

t0 = time.time()
res = []
with cf.ThreadPoolExecutor(max_workers=10) as ex:
    fut = {ex.submit(one, i): i for i in range(lo, hi + 1)}
    for f in cf.as_completed(fut):
        res.append(f.result())
res.sort(key=lambda r: r['id'])
json.dump(res, open(OUT, 'w'), ensure_ascii=False, indent=1)
ok = [r for r in res if r['code'] == '302' and r['loc']]
print(f's={S} 扫 {lo}-{hi} 用时 {round(time.time()-t0)}s 有跳转 {len(ok)}')
doms = {}
for r in ok:
    d = r['loc'].split('/')[2]
    doms.setdefault(d, []).append(r['id'])
for d, ids in sorted(doms.items(), key=lambda x: -len(x[1])):
    print(f'  {d}: {len(ids)} 条  id={ids[:14]}{"..." if len(ids)>14 else ""}')
