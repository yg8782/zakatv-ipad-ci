#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""真拉真解帧检测：给一条 url，量首帧耗时 / 是否真出画面 / 分辨率 / 切片数。
用法: probe_url.py urls.txt [并发]  -> 结果 json
"""
import sys, os, json, re, subprocess, tempfile, base64, concurrent.futures, urllib.parse, time

UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
CURL = ["curl", "-sSL", "--max-time", "12", "-A", UA, "-H", "Accept: */*",
        "-H", "Referer: " + "https://www.google.com/"]


def curl(url, extra=None, maxsize=None):
    cmd = CURL + (extra or [])
    p = subprocess.run(cmd + [url], capture_output=True, timeout=30)
    b = p.stdout
    if maxsize:
        b = b[:maxsize]
    return p.returncode, b


def media_probe(data, suffix):
    """用 ffmpeg 从内存/临时文件解一帧，返回 (ok, w, h, t)"""
    with tempfile.NamedTemporaryFile(suffix=suffix, delete=False) as f:
        f.write(data)
        p = f.name
    try:
        t0 = time.time()
        r = subprocess.run(["ffmpeg", "-hide_banner", "-v", "error", "-i", p,
                            "-frames:v", "1", "-f", "null", "-"],
                           capture_output=True, timeout=25,
                           env={**os.environ, "AV_LOG_FORCE_NOCOLOR": "1"})
        dt = time.time() - t0
        ok = r.returncode == 0 and not r.stderr.strip()
        # 尺寸
        meta = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0",
                               "-show_entries", "stream=width,height", "-of", "csv=p=0", p],
                              capture_output=True, timeout=20)
        wh = meta.stdout.decode(errors="ignore").strip().replace(",", "x")
        return ok, wh, round(dt, 2), r.stderr.decode(errors="ignore")[:120]
    except Exception as e:
        return False, "", -1, str(e)[:80]
    finally:
        try:
            os.unlink(p)
        except Exception:
            pass


def probe_one(url):
    res = {"url": url, "ok": False, "kind": "", "http": 0, "ttfb": 0,
           "segs": 0, "wh": "", "err": "", "warn": ""}
    t0 = time.time()
    try:
        if ".m3u8" in url or url.endswith(".m3u"):
            rc, body = curl(url)
            res["ttfb"] = round(time.time() - t0, 2)
            head = body[:400].decode(errors="ignore")
            if b"#EXTM3U" not in body:
                res["err"] = "no m3u8: " + head.replace("\n", " ")[:100]
                return res
            res["kind"] = "hls"
            txt = body.decode(errors="ignore")
            # master 清单：取第一个子清单
            if "#EXT-X-STREAM-INF" in txt:
                subs = [l.strip() for l in txt.splitlines() if l.strip() and not l.startswith("#")]
                if subs:
                    sub = urllib.parse.urljoin(url, subs[0])
                    rc, body = curl(sub)
                    txt = body.decode(errors="ignore")
                    if "#EXTM3U" not in txt:
                        res["err"] = "sub-list fail"
                        return res
                    res["warn"] = "master"
            segs = [l.strip() for l in txt.splitlines() if l.strip() and not l.startswith("#")]
            res["segs"] = len(segs)
            if not segs:
                res["err"] = "empty playlist"
                return res
            # 拉最后一片（最新、最可能有效）
            seg_url = urllib.parse.urljoin(url, segs[-1])
            rc, seg = curl(seg_url, maxsize=4_000_000)
            if not seg:
                # 退回第一片
                seg_url = urllib.parse.urljoin(url, segs[0])
                rc, seg = curl(seg_url, maxsize=4_000_000)
            if not seg:
                res["err"] = "seg fetch fail"
                return res
            ok, wh, dt, err = media_probe(seg, ".ts")
            res["ok"] = ok
            res["wh"] = wh
            res["err"] = "" if ok else err
            res["total"] = round(time.time() - t0, 2)
        else:
            # FLV / TS / 直推：拉前 1.5MB 解帧
            rc, data = curl(url, ["-r", "0-1500000"])
            res["ttfb"] = round(time.time() - t0, 2)
            if len(data) < 2000:
                res["err"] = "short body %d" % len(data)
                return res
            res["kind"] = "flv" if data[:3] == b"FLV" else "raw"
            ok, wh, dt, err = media_probe(data, ".flv" if res["kind"] == "flv" else ".ts")
            res["ok"] = ok
            res["wh"] = wh
            res["err"] = "" if ok else err
            res["segs"] = 1
            res["total"] = round(time.time() - t0, 2)
    except subprocess.TimeoutExpired:
        res["err"] = "timeout"
    except Exception as e:
        res["err"] = str(e)[:100]
    return res


def main():
    src = sys.argv[1]
    conc = int(sys.argv[2]) if len(sys.argv) > 2 else 6
    urls = [l.strip() for l in open(src, encoding="utf-8") if l.strip() and not l.startswith("#")]
    out = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=conc) as ex:
        for r in ex.map(probe_one, urls):
            out.append(r)
            flag = "OK " if r["ok"] else "NO "
            print(flag, r.get("total", r["ttfb"]), r["segs"], r["wh"], r["url"][:105],
                  "" if r["ok"] else ("| " + r["err"][:75]), flush=True)
    json.dump(out, open(src + ".result.json", "w"), ensure_ascii=False, indent=1)
    ok = sum(1 for r in out if r["ok"])
    print("\n%d/%d 出画面" % (ok, len(out)))


if __name__ == "__main__":
    main()
