#!/usr/bin/env python3
# 对网关某线路组的有效 id 逐个解帧，存帧图供认台
import subprocess, sys, json, os, time, concurrent.futures as cf

S = sys.argv[1]
SCAN = sys.argv[2]           # scan_gw 输出的 json
OUTDIR = sys.argv[3]
os.makedirs(OUTDIR, exist_ok=True)
UA = 'Mozilla/5.0 (iPad; CPU OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1'
BASE = 'http://43.143.112.172:8168/fytv/live.php?uid=13600944913&ukey=123456&id={i}&s=' + S

d = json.load(open(SCAN))
ids = [r['id'] for r in d if r['code'] == '302' and r['loc']]
print('解帧', len(ids), '个 id', flush=True)

def one(i):
    url = BASE.format(i=i)
    f = os.path.join(OUTDIR, f's{S}_id{i:03d}.jpg')
    if os.path.exists(f) and os.path.getsize(f) > 3000:
        return {'id': i, 'ok': True, 'cached': True, 'frame': f}
    cmd = ['ffmpeg', '-hide_banner', '-loglevel', 'error', '-user_agent', UA,
           '-rw_timeout', '16000000', '-i', url, '-t', '7', '-frames:v', '1', '-y', f]
    t0 = time.time()
    try:
        subprocess.run(cmd, capture_output=True, timeout=40)
    except subprocess.TimeoutExpired:
        pass
    ok = os.path.exists(f) and os.path.getsize(f) > 3000
    return {'id': i, 'ok': ok, 'sec': round(time.time() - t0, 1),
            'frame': f if ok else '', 'size': os.path.getsize(f) if ok else 0}

res = []
with cf.ThreadPoolExecutor(max_workers=8) as ex:
    fut = {ex.submit(one, i): i for i in ids}
    done = 0
    for f in cf.as_completed(fut):
        res.append(f.result())
        done += 1
        if done % 25 == 0:
            print(f'  {done}/{len(ids)} 出画 {sum(1 for r in res if r["ok"])}', flush=True)
res.sort(key=lambda r: r['id'])
json.dump(res, open(os.path.join(OUTDIR, f'scan_s{S}.json'), 'w'), ensure_ascii=False, indent=1)
ok = [r for r in res if r['ok']]
print(f's={S} 出画 {len(ok)}/{len(ids)}')
print('OK ids:', ' '.join(str(r['id']) for r in ok))
