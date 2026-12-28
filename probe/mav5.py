#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""MissAV 清单/分片真实形态探针：
- master 全文（看 #EXT-X-TOKEN 与分片命名）
- 真实分片（video0.jpeg）在不同 header 下的结果
- 分片是否必须带 token / Referer
结果写 probe/mav5_out.json
"""
import json
import subprocess

UUID = "adaa96ab-b639-441c-b266-05d3bd84c6de"
BASE = "https://c.surrit.com/%s/" % UUID
UA_MAC = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
          "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
HD = {"Referer": "https://missav.ws/", "User-Agent": UA_MAC,
      "Accept-Language": "zh-TW,zh;q=0.9"}

out = {"master": {}, "seg": {}}


def get(url, headers=None, rng=None, to=30):
    cmd = ["curl", "-s", "-m", str(to),
           "-w", "\n__C__%{http_code}|%{size_download}|%{content_type}"]
    for k, v in (headers or {}).items():
        cmd += ["-H", "%s: %s" % (k, v)]
    if rng:
        cmd += ["-H", "Range: " + rng]
    cmd.append(url)
    p = subprocess.run(cmd, capture_output=True)
    raw = p.stdout.decode("utf-8", "replace")
    if "__C__" in raw:
        body, meta = raw.rsplit("__C__", 1)
        code, size, ctype = (meta.strip().split("|") + ["", "", ""])[:3]
    else:
        body, code, size, ctype = raw, "?", str(len(raw)), ""
    return body, code, size, ctype


for q in ("1080p/video.m3u8", "720p/video.m3u8", "480p/video.m3u8"):
    b, code, size, ctype = get(BASE + q, HD)
    out["master"][q] = {"code": code, "size": size, "type": ctype,
                        "hls": "#EXTM3U" in b[:32], "text": b[:900]}

# 拿 1080p 的完整清单，取第一个真实分片
mb = out["master"]["1080p/video.m3u8"]["text"]
mfull, _, _, _ = get(BASE + "1080p/video.m3u8", HD)
lines = [l.strip() for l in mfull.splitlines() if l.strip() and not l.startswith("#")]
seg = lines[0] if lines else ""
seg_url = BASE + "1080p/" + seg if seg else ""
out["seg"]["name"] = seg
for tag, hd in (("hd", HD), ("ua_only", {"User-Agent": UA_MAC}), ("none", {}),
                ("ipad", {"Referer": "https://missav.ws/",
                          "User-Agent": ("Mozilla/5.0 (iPad; CPU OS 17_6 like Mac OS X) "
                                         "AppleWebKit/605.1.15 (KHTML, like Gecko) "
                                         "Version/17.6 Mobile/15E148 Safari/604.1")})):
    b, code, size, ctype = get(seg_url, hd, rng="bytes=0-4095")
    out["seg"][tag] = {"code": code, "size": size, "type": ctype,
                       "magic": b[:4].encode("unicode_escape").decode()[:20]}

# token 用法猜测：带 query 的
tok = ""
for l in mfull.splitlines():
    if l.startswith("#EXT-X-TOKEN"):
        tok = l.split("=", 1)[-1].strip()
        break
out["token"] = tok[:40]
if tok and seg:
    b, code, size, ctype = get(seg_url + "?token=" + tok, HD, rng="bytes=0-2047")
    out["seg"]["with_token"] = {"code": code, "size": size, "type": ctype}

with open("probe/mav5_out.json", "w", encoding="utf-8") as f:
    json.dump(out, f, ensure_ascii=False, indent=1)
print(json.dumps(out, ensure_ascii=False, indent=1)[:5000])
