#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""probe4: 直接数 rawvideo 帧（避免 -progress 与 rawvideo 抢 stdout 的坑）
用法: probe4.py urls.txt [并发] [秒]
"""
import sys, os, json, time, subprocess, tempfile, concurrent.futures

UA = ("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
      "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")
FSZ = 64 * 36  # 一帧 gray 像素数


def run_capture(url, secs=8):
    """跑 ffmpeg 拉流解帧，返回 (帧数, 首帧秒, 错误尾行)"""
    args = ["ffmpeg", "-hide_banner", "-nostdin", "-v", "error",
            "-user_agent", UA, "-rw_timeout", "10000000",
            "-probesize", "20000000", "-analyzeduration", "20000000",
            "-i", url, "-t", str(secs), "-an",
            "-vf", "scale=64:36", "-f", "rawvideo", "-pix_fmt", "gray", "-"]
    t0 = time.time()
    first = 0.0
    total = 0
    err = b""
    p = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        while True:
            buf = p.stdout.read(FSZ)
            if not buf:
                break
            if len(buf) == FSZ:
                total += 1
                if first == 0.0:
                    first = round(time.time() - t0, 2)
            if time.time() - t0 > secs + 15:
                break
    finally:
        try:
            p.kill()
        except Exception:
            pass
    try:
        err = p.stderr.read() or b""
    except Exception:
        pass
    tail = err.decode("utf-8", "ignore").strip().splitlines()
    return total, first, (tail[-1][:150] if tail else "")


def probe_one(url, secs=8):
    r = {"url": url, "ok": False, "frames": 0, "first": 0.0, "err": "", "total": 0.0}
    t0 = time.time()
    n, first, e = run_capture(url, secs)
    r["total"] = round(time.time() - t0, 2)
    if n >= 5:
        r.update(ok=True, frames=n, first=first)
        return r
    r["frames"] = n
    r["err"] = e or ("帧数 %d" % n)
    return r


def main():
    src = sys.argv[1]
    conc = int(sys.argv[2]) if len(sys.argv) > 2 else 4
    secs = int(sys.argv[3]) if len(sys.argv) > 3 else 8
    urls = [l.strip() for l in open(src, encoding="utf-8") if l.strip() and not l.startswith("#")]
    out = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=conc) as ex:
        futs = {ex.submit(probe_one, u, secs): u for u in urls}
        for f in concurrent.futures.as_completed(futs):
            r = f.result()
            out.append(r)
            print(("OK " if r["ok"] else "NO "), r["first"], r["frames"], r["url"][:95],
                  "" if r["ok"] else "| " + r["err"][:70], flush=True)
    out.sort(key=lambda x: urls.index(x["url"]))
    json.dump(out, open(src + ".result.json", "w"), ensure_ascii=False, indent=1)
    print("\n%d/%d 真出画面" % (sum(1 for x in out if x["ok"]), len(out)))


if __name__ == "__main__":
    main()
