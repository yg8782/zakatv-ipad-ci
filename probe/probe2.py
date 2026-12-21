#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""真播放检测：让 ffmpeg 真的把流拉下来播 3 秒，数出真实帧数。
这是最接近 App 真实播放的判定，不会因为截取单个 TS 片段缺 SPS/PPS 而误杀好源。

用法: probe2.py urls.txt [并发]
输出: urls.txt.result.json
"""
import sys, os, json, subprocess, concurrent.futures, time, re

UA = ("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
      "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")


def probe_one(url):
    r = {"url": url, "ok": False, "frames": 0, "first_frame": 0.0,
         "total": 0.0, "wh": "", "err": "", "mb": 0.0}
    t0 = time.time()
    cmd = ["ffmpeg", "-hide_banner", "-nostdin", "-user_agent", UA,
           "-rw_timeout", "8000000",
           "-progress", "pipe:1", "-v", "error",
           "-i", url, "-t", "3", "-an",
           "-vf", "scale=64:36", "-f", "rawvideo", "-pix_fmt", "gray", "-"]
    try:
        p = subprocess.run(cmd, capture_output=True, timeout=40)
    except subprocess.TimeoutExpired:
        r["err"] = "ffmpeg timeout"
        r["total"] = round(time.time() - t0, 2)
        return r
    # 解析 progress：拿帧数 / 首帧时间
    prog = p.stdout
    frames = 0
    first = 0.0
    for line in prog.split(b"\n"):
        line = line.decode(errors="ignore")
        if line.startswith("frame="):
            try:
                n = int(line.split("=", 1)[1])
            except ValueError:
                continue
            if n > 0 and first == 0.0:
                first = round(time.time() - t0, 2)
            frames = max(frames, n)
    r["frames"] = frames
    r["first_frame"] = first
    r["total"] = round(time.time() - t0, 2)
    r["ok"] = frames >= 5
    if not r["ok"]:
        err = p.stderr.decode(errors="ignore").strip().splitlines()
        r["err"] = (err[-1][:110] if err else "no frame")
    else:
        # 补分辨率
        try:
            m = subprocess.run(["ffprobe", "-v", "error", "-user_agent", UA,
                                "-select_streams", "v:0", "-show_entries",
                                "stream=width,height", "-of", "csv=p=0",
                                "-rw_timeout", "8000000", url],
                               capture_output=True, timeout=20)
            r["wh"] = m.stdout.decode(errors="ignore").strip().replace(",", "x")
        except Exception:
            pass
    return r


def main():
    src = sys.argv[1]
    conc = int(sys.argv[2]) if len(sys.argv) > 2 else 6
    urls = [l.strip() for l in open(src, encoding="utf-8") if l.strip() and not l.startswith("#")]
    out = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=conc) as ex:
        for r in ex.map(probe_one, urls):
            out.append(r)
            print(("OK  " if r["ok"] else "NO  "),
                  r["first_frame"], r["frames"], r["wh"], r["url"][:95],
                  "" if r["ok"] else "| " + r["err"][:70], flush=True)
    json.dump(out, open(src + ".result.json", "w"), ensure_ascii=False, indent=1)
    print("\n%d/%d 真出画面" % (sum(1 for x in out if x["ok"]), len(out)))


if __name__ == "__main__":
    main()
