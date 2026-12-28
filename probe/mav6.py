#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""同一个 m3u8，换不同 HTTP 客户端（TLS 指纹）与不同出口协议，判断 CDN 卡的是 IP 还是客户端特征。
结果写 probe/mav6_out.json
"""
import json
import subprocess
import urllib.request

UUID = "adaa96ab-b639-441c-b266-05d3bd84c6de"
URL = "https://c.surrit.com/%s/1080p/video.m3u8" % UUID
UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
HD = {"Referer": "https://missav.ws/", "User-Agent": UA,
      "Accept-Language": "zh-TW,zh;q=0.9"}

out = {}


def record(name, code, size, text):
    out[name] = {"code": code, "size": size,
                 "hls": text.startswith("#EXTM3U"),
                 "head": text[:50].replace("\n", " ")}


# 1) curl（对照组）
p = subprocess.run(["curl", "-s", "-m", "25", "-A", UA, "--compressed",
                    "-H", "Referer: https://missav.ws/",
                    "-H", "Accept-Language: zh-TW,zh;q=0.9",
                    "-w", "\n__C__%{http_code}|%{size_download}", URL],
                   capture_output=True)
raw = p.stdout.decode("utf-8", "replace")
body, meta = raw.rsplit("__C__", 1) if "__C__" in raw else (raw, "?|0")
record("curl", meta.split("|")[0], int(meta.split("|")[1] or 0), body)

# 2) python urllib（OpenSSL，非 curl 指纹）
try:
    req = urllib.request.Request(URL, headers=HD)
    with urllib.request.urlopen(req, timeout=25) as r:
        b = r.read()
    record("urllib", r.status, len(b), b[:200].decode("utf-8", "replace"))
except Exception as e:
    code = getattr(e, "code", 0)
    body = ""
    if hasattr(e, "read"):
        try:
            body = e.read().decode("utf-8", "replace")
        except Exception:
            pass
    record("urllib", code, len(body), body)

# 3) wget
p = subprocess.run(["wget", "-q", "-O", "-", "-T", "25",
                    "--header", "Referer: https://missav.ws/",
                    "--user-agent", UA, URL], capture_output=True)
b = p.stdout.decode("utf-8", "replace")
err = p.stderr.decode("utf-8", "replace")[:80].replace("\n", " ")
record("wget", p.returncode, len(b), b[:200] if b else "ERR:" + err)

# 4) ffmpeg 的 http 栈（App 内核用的就是它）
p = subprocess.run(["ffmpeg", "-hide_banner", "-nostdin", "-v", "error",
                    "-user_agent", UA, "-headers", "Referer: https://missav.ws/\r\n",
                    "-i", URL, "-t", "1", "-f", "null", "-"], capture_output=True)
err = p.stderr.decode("utf-8", "replace")[:200].replace("\n", " ")
out["ffmpeg"] = {"rc": p.returncode, "err": err}

# 5) IPv4 强制 + curl
p = subprocess.run(["curl", "-4", "-s", "-m", "25", "-A", UA,
                    "-H", "Referer: https://missav.ws/",
                    "-w", "\n__C__%{http_code}|%{size_download}", URL],
                   capture_output=True)
raw = p.stdout.decode("utf-8", "replace")
body, meta = raw.rsplit("__C__", 1) if "__C__" in raw else (raw, "?|0")
record("curl_ipv4", meta.split("|")[0], int(meta.split("|")[1] or 0), body)

with open("probe/mav6_out.json", "w", encoding="utf-8") as f:
    json.dump(out, f, ensure_ascii=False, indent=1)
print(json.dumps(out, ensure_ascii=False, indent=1))
