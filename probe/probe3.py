#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""三级真播放检测：
 L1: ffmpeg 直拉 5 秒，数解码帧
 L2: 失败则先把 8 秒流转成 ts 落盘，再从 ts 解帧（补 SPS/PPS，模拟真实播放器）
 只有两级都出不了帧才算死源。

用法: probe3.py urls.txt [并发]
"""
import sys, os, json, subprocess, concurrent.futures, time, tempfile

UA = ("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
      "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")
REFERER = os.environ.get("PROBE_REFERER", "")


def _base(url):
    c = ["ffmpeg", "-hide_banner", "-nostdin", "-user_agent", UA, "-rw_timeout", "10000000",
         "-probesize", "20000000", "-analyzeduration", "20000000"]
    if REFERER:
        c += ["-headers", "Referer: %s\r\n" % REFERER]
    return c


def count_frames(args):
    """跑 ffmpeg，返回 (帧数, 首帧耗时)"""
    t0 = time.time()
    frames, first = 0, 0.0
    try:
        p = subprocess.run(args, capture_output=True, timeout=45)
    except subprocess.TimeoutExpired:
        return 0, 0.0
    for line in p.stdout.split(b"\n"):
        s = line.decode(errors="ignore")
        if s.startswith("frame="):
            try:
                n = int(s.split("=", 1)[1])
            except ValueError:
                continue
            if n > 0 and first == 0.0:
                first = round(time.time() - t0, 2)
            frames = max(frames, n)
    return frames, first


def probe_one(url):
    r = {"url": url, "ok": False, "frames": 0, "first_frame": 0.0,
         "total": 0.0, "wh": "", "err": "", "level": 0, "copy_kb": 0}
    t0 = time.time()
    # L1 直拉
    a = _base(url) + ["-progress", "pipe:1", "-v", "error", "-i", url, "-t", "5", "-an",
                      "-vf", "scale=64:36", "-f", "rawvideo", "-pix_fmt", "gray", "-"]
    frames, first = count_frames(a)
    if frames >= 5:
        r.update(ok=True, frames=frames, first_frame=first, level=1,
                 total=round(time.time() - t0, 2))
        return r
    # L2 先落盘再解
    tmp = tempfile.mktemp(suffix=".mkv")
    try:
        b = _base(url) + ["-v", "error", "-i", url, "-t", "10", "-an", "-c", "copy", "-f", "matroska", "-y", tmp]
        try:
            subprocess.run(b, capture_output=True, timeout=50)
        except subprocess.TimeoutExpired:
            pass
        kb = os.path.getsize(tmp) // 1024 if os.path.exists(tmp) else 0
        r["copy_kb"] = kb
        if kb > 150:
            c = ["ffmpeg", "-hide_banner", "-nostdin", "-progress", "pipe:1", "-v", "error",
                 "-i", tmp, "-t", "5", "-an", "-vf", "scale=64:36",
                 "-f", "rawvideo", "-pix_fmt", "gray", "-"]
            f2, first2 = count_frames(c)
            if f2 >= 5:
                r.update(ok=True, frames=f2, first_frame=round(time.time() - t0, 2),
                         level=2, total=round(time.time() - t0, 2))
                return r
            r["err"] = "ts %dKB 解不出帧" % kb
        else:
            r["err"] = "拉流仅 %dKB（无有效数据）" % kb
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)
    r["total"] = round(time.time() - t0, 2)
    return r


def main():
    src = sys.argv[1]
    conc = int(sys.argv[2]) if len(sys.argv) > 2 else 6
    urls = [l.strip() for l in open(src, encoding="utf-8") if l.strip() and not l.startswith("#")]
    out = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=conc) as ex:
        for r in ex.map(probe_one, urls):
            out.append(r)
            print(("OK%d " % r["level"]) if r["ok"] else "NO   ",
                  r["first_frame"], r["frames"], r["url"][:92],
                  "" if r["ok"] else "| " + r["err"][:60], flush=True)
    json.dump(out, open(src + ".result.json", "w"), ensure_ascii=False, indent=1)
    print("\n%d/%d 真出画面" % (sum(1 for x in out if x["ok"]), len(out)))


if __name__ == "__main__":
    main()
