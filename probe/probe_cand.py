#!/usr/bin/env python3
# 对候选 URL 批量真拉真解帧
import json, subprocess, os, sys, time, hashlib, concurrent.futures as cf

CAND = sys.argv[1] if len(sys.argv) > 1 else '/tmp/cand.json'
OUT = sys.argv[2] if len(sys.argv) > 2 else '/tmp/cand_probe.json'
UA = 'Mozilla/5.0 (iPad; CPU OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1'
os.makedirs('/tmp/cfr', exist_ok=True)

def check(url):
    d = hashlib.md5(url.encode()).hexdigest()[:12]
    f = f'/tmp/cfr/{d}.jpg'
    cmd = ['ffmpeg', '-hide_banner', '-loglevel', 'error', '-user_agent', UA,
           '-referer', 'https://www.litv.tv/', '-protocol_whitelist', 'file,http,https,tcp,tls,crypto',
           '-rw_timeout', '13000000', '-i', url, '-t', '7', '-frames:v', '1', '-y', f]
    t0 = time.time()
    try:
        subprocess.run(cmd, capture_output=True, timeout=30)
    except subprocess.TimeoutExpired:
        pass
    ok = os.path.exists(f) and os.path.getsize(f) > 3000
    return ok, round(time.time() - t0, 1), (f if ok else '')

cand = json.load(open(CAND))
jobs = [(t, u) for t, us in cand.items() for u in us]
print('候选', len(jobs), flush=True)
res = {}
with cf.ThreadPoolExecutor(max_workers=8) as ex:
    fut = {ex.submit(check, u): (t, u) for t, u in jobs}
    done = 0
    for fu in cf.as_completed(fut):
        t, u = fut[fu]
        ok, sec, f = fu.result()
        res.setdefault(t, []).append({'url': u, 'ok': ok, 'sec': sec})
        done += 1
        if done % 30 == 0:
            n = sum(1 for v in res.values() for x in v if x['ok'])
            print(f'  {done}/{len(jobs)} 活={n}', flush=True)
json.dump(res, open(OUT, 'w'), ensure_ascii=False, indent=1)
print('\n结果:')
for t, v in res.items():
    alive = [x for x in v if x['ok']]
    print(f"{t}: {len(alive)}/{len(v)} 活")
    for x in sorted(alive, key=lambda y: y['sec'])[:3]:
        print('   ', x['sec'], x['url'])
