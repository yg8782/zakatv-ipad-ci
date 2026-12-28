#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""MissAV 播放地址探针：抓详情页 → 看当前下发的 m3u8 域名/uuid → 顺带把旧地址各域名试一遍。
结果写 probe/mav3_out.json。
"""
import json
import re
import subprocess
import time

UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
DOMS = ("missav.ws", "missav.ai", "missav.live", "missav123.com")
OLD_UUID = "adaa96ab-b639-441c-b266-05d3bd84c6de"
SLUGS = ("pred-895-uncensored-leak", "dm817/uncensored-leak")

out = {"fetched": [], "urls": [], "hosts": {}, "probe": [], "notes": []}


def curl(url, ref="https://missav.ws/", to=40):
    p = subprocess.run(
        ["curl", "-sL", "-m", str(to), "-A", UA, "--compressed",
         "-H", "Accept-Language: zh-CN,zh;q=0.9",
         "-H", "Accept: text/html,application/xhtml+xml,*/*",
         "-H", "Referer: " + ref,
         "-w", "\n__C__%{http_code}|%{size_download}|%{content_type}", url],
        capture_output=True)
    raw = p.stdout.decode("utf-8", "replace")
    if "__C__" in raw:
        body, meta = raw.rsplit("__C__", 1)
        code, size, ctype = (meta.strip().split("|") + ["", ""])[:3]
    else:
        body, code, size, ctype = raw, "?", str(len(raw)), ""
    return body, code, size, ctype


def deob(h):
    res = []
    for m in re.finditer(
            r"eval\(function\(p,a,c,k,e,d\).*?\}\('((?:[^'\\]|\\.)*)',(\d+),(\d+),"
            r"'((?:[^'\\]|\\.)*)'\.split", h):
        p, a, c, k = m.group(1), int(m.group(2)), int(m.group(3)), m.group(4).split("|")

        def repl(mm):
            w = mm.group(0)
            try:
                n = int(w, 36)
            except Exception:
                return w
            return k[n] if n < c and k[n] else w
        res.append(re.sub(r"\b[0-9a-z]+\b", repl, p))
    return res


# ── 1. 抓详情页 ──────────────────────────────────────────────
pages = {}
for slug in SLUGS:
    for dom in DOMS:
        h, code, size, ctype = curl("https://%s/%s" % (dom, slug), ref="https://%s/" % dom)
        marker = "Just a moment" in h or "challenge-platform" in h
        ok = (code == "200" and not marker and ("surrit" in h or "m3u8" in h or "thumbnail" in h))
        out["fetched"].append({"url": "%s/%s" % (dom, slug), "code": code,
                               "size": size, "type": ctype, "cf": marker, "ok": ok})
        if ok:
            pages[slug] = (dom, h)
            break
    time.sleep(1)

# ── 2. 从页面里扒播放地址 ────────────────────────────────────
blobs = {}
for slug, (dom, h) in pages.items():
    blob = h + " " + " ".join(deob(h))
    blobs[slug] = blob
    for u in set(re.findall(r"https?://[^\s\"'\\<>]+?\.m3u8[^\s\"'\\<>]*", blob)):
        out["urls"].append({"slug": slug, "url": u})
    for hst in set(re.findall(r"[a-z0-9.-]*surrit\.com|[a-z0-9.-]*sixyik\.com|[a-z0-9.-]*javmixer\.com", blob)):
        out["hosts"][hst] = out["hosts"].get(hst, 0) + 1
    uu = sorted(set(re.findall(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", blob)))
    out.setdefault("uuids", []).extend(uu[:6])

if not pages:
    out["notes"].append("一个详情页都没抓到（全是 CF 挑战或非 200）")

# ── 3. 用真实/旧 uuid 试各域名各路径 ────────────────────────
uuids = out.get("uuids") or []
test_uuids = ([uuids[0]] if uuids else []) + [OLD_UUID]
HOSTS = ("c.surrit.com", "surrit.com", "d.surrit.com", "four.surrit.com",
         "sixyik.com", "missav.ws", "njav.tv")
PATHS = ("1080p/video.m3u8", "720p/video.m3u8", "playlist.m3u8", "video.m3u8")
for uuid in test_uuids[:2]:
    for hst in HOSTS:
        for pth in PATHS:
            url = "https://%s/%s/%s" % (hst, uuid, pth)
            b, code, size, _ = curl(url, to=20)
            head = b.lstrip()[:32].replace("\n", " ")
            good = "#EXTM3U" in b[:16]
            out["probe"].append({"url": url, "code": code, "size": size,
                                 "hls": good, "head": head})
            if good:
                break

with open("probe/mav3_out.json", "w", encoding="utf-8") as f:
    json.dump(out, f, ensure_ascii=False, indent=1)
print(json.dumps({k: (v if k != "probe" else [p for p in v if p["hls"] or p["code"] == "200"])
                  for k, v in out.items()}, ensure_ascii=False, indent=1)[:6000])
