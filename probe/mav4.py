#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""MissAV 取数特征探针：
1) 同一个 m3u8，换不同 header 组合，看哪些能过（200 + #EXTM3U）
2) 拿到子清单，看分片 URL 是什么域名/形态
3) 实取一个分片（Range），看分片是不是也要过同一套
结果写 probe/mav4_out.json
"""
import json
import subprocess

UUID = "adaa96ab-b639-441c-b266-05d3bd84c6de"
BASE = "https://c.surrit.com/%s/" % UUID
UA_MAC = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
          "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
UA_IPAD = ("Mozilla/5.0 (iPad; CPU OS 17_6 like Mac OS X) AppleWebKit/605.1.15 "
           "(KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1")
UA_VLC = "VLC/3.0.20 LibVLC/3.0.20"

out = {"cases": [], "master": "", "variant": "", "segs": [], "seg_fetch": []}


def get(url, headers=None, rng=None, to=25):
    cmd = ["curl", "-s", "-m", str(to), "-w", "\n__C__%{http_code}|%{size_download}|%{content_type}"]
    for k, v in (headers or {}).items():
        cmd += ["-H", "%s: %s" % (k, v)]
    if rng:
        cmd += ["-H", "Range: " + rng]
    cmd.append(url)
    p = subprocess.run(cmd, capture_output=True)
    raw = p.stdout.decode("utf-8", "replace")
    if "__C__" in raw:
        body, meta = raw.rsplit("__C__", 1)
        parts = (meta.strip().split("|") + ["", "", ""])[:3]
        code, size, ctype = parts[0], parts[1], parts[2]
    else:
        body, code, size, ctype = raw, "?", str(len(raw)), ""
    return body, code, size, ctype


MASTER = BASE + "1080p/video.m3u8"

CASES = [
    ("referer+macUA+al", {"Referer": "https://missav.ws/", "User-Agent": UA_MAC,
                          "Accept-Language": "zh-TW,zh;q=0.9"}),
    ("referer+macUA", {"Referer": "https://missav.ws/", "User-Agent": UA_MAC}),
    ("macUA only", {"User-Agent": UA_MAC}),
    ("referer only", {"Referer": "https://missav.ws/"}),
    ("none", {}),
    ("ipadUA+referer", {"Referer": "https://missav.ws/", "User-Agent": UA_IPAD}),
    ("vlcUA+referer", {"Referer": "https://missav.ws/", "User-Agent": UA_VLC}),
    ("curlUA+referer", {"Referer": "https://missav.ws/", "User-Agent": "curl/8.5.0"}),
    ("referer.com+macUA", {"Referer": "https://missav.com/", "User-Agent": UA_MAC}),
    ("origin+macUA", {"Origin": "https://missav.ws", "User-Agent": UA_MAC}),
]

for name, hd in CASES:
    b, code, size, ctype = get(MASTER, hd)
    out["cases"].append({"case": name, "code": code, "size": size, "type": ctype,
                         "hls": "#EXTM3U" in b[:32], "head": b.lstrip()[:60].replace("\n", " ")})

# 用带 referer + macUA 取 master，再取子清单
hd = {"Referer": "https://missav.ws/", "User-Agent": UA_MAC, "Accept-Language": "zh-TW,zh;q=0.9"}
m, code, size, _ = get(MASTER, hd)
out["master"] = {"code": code, "size": size, "text": m[:800]}

variants = [ln.strip() for ln in m.splitlines()
            if ln.strip() and not ln.strip().startswith("#")]
if variants:
    v = variants[0]
    if v.startswith("/"):
        v = "https://c.surrit.com" + v
    elif not v.startswith("http"):
        v = BASE + v.lstrip("./")
    vb, vcode, vsize, _ = get(v, hd)
    out["variant"] = {"url": v, "code": vcode, "size": vsize, "text": vb[:1200]}
    segs = [ln.strip() for ln in vb.splitlines()
            if ln.strip() and not ln.strip().startswith("#")][:4]
    out["segs"] = segs
    for s in segs[:2]:
        su = s
        if su.startswith("/"):
            su = "https://c.surrit.com" + su
        elif not su.startswith("http"):
            su = v.rsplit("/", 1)[0] + "/" + su
        b2, c2, s2, t2 = get(su, hd, rng="bytes=0-2047", to=25)
        b3, c3, s3, t3 = get(su, {"User-Agent": UA_MAC}, rng="bytes=0-2047", to=25)
        out["seg_fetch"].append({
            "url": su,
            "with_referer": {"code": c2, "size": s2, "type": t2},
            "no_referer": {"code": c3, "size": s3, "type": t3},
        })

with open("probe/mav4_out.json", "w", encoding="utf-8") as f:
    json.dump(out, f, ensure_ascii=False, indent=1)
print(json.dumps(out, ensure_ascii=False, indent=1)[:7000])
