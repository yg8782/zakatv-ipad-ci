#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""131 诊断：MissAV 片源现在到底怎么了。

三件事：
1) 清单里那几条 c.surrit.com 地址，带 Referer + 浏览器 UA 取一次，记 状态/字节/头 300 字（认 HTML 的 title）。
2) 同一部片回 missav 详情页重新解 uuid，跟清单里那个比 —— 判是「uuid 轮换了」还是「CDN 按出口挡」。
3) 抽清单里 8 条片子，看是全挂还是个例。
结果写 probe/mav7_out.json
"""
import html
import json
import re
import subprocess
import time

UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
      "(KHTML, like Gecko) Version/17.0 Safari/605.1.15")
LIVE = "https://zakatv-src.web.zaka.live/sources.json"
out = {"at": time.strftime("%Y-%m-%d %H:%M:%SZ", time.gmtime())}


def curl(url, referer="https://missav.ws/", timeout=25):
    p = subprocess.run(["curl", "-s", "-m", str(timeout), "-A", UA, "--compressed",
                        "-H", "Referer: " + referer,
                        "-H", "Accept-Language: zh-TW,zh;q=0.9",
                        "-D", "/tmp/h.txt", "-o", "/tmp/b.bin",
                        "-w", "%{http_code}", url], capture_output=True)
    code = p.stdout.decode().strip()
    try:
        body = open("/tmp/b.bin", "rb").read()
    except Exception:
        body = b""
    hdr = ""
    try:
        hdr = open("/tmp/h.txt", "r", errors="replace").read()
    except Exception:
        pass
    tags = {}
    for k in ("cf-cache-status", "cf-ray", "server", "content-type", "location"):
        m = re.search(r"^%s:\s*(.+)$" % k, hdr, re.M | re.I)
        if m:
            tags[k] = m.group(1).strip()
    txt = body.decode("utf-8", "replace")
    m = re.search(r"<title[^>]*>(.*?)</title>", txt, re.S | re.I)
    return {"code": code, "size": len(body), "hls": txt.lstrip().startswith("#EXTM3U"),
            "title": (m.group(1).strip()[:120] if m else ""),
            "head": txt[:300].replace("\n", " "), "hdr": tags}


def deob(h):
    out2 = []
    for m in re.finditer(
            r"eval\(function\(p,a,c,k,e,d\).*?\}\('((?:[^'\\]|\\.)*)',(\d+),(\d+),'((?:[^'\\]|\\.)*)'\.split", h):
        p, a, c, k = m.group(1), int(m.group(2)), int(m.group(3)), m.group(4).split("|")

        def repl(mm):
            w = mm.group(0)
            try:
                n = int(w, 36)
            except Exception:
                return w
            return k[n] if n < c and k[n] else w
        out2.append(re.sub(r"\b[0-9a-z]+\b", repl, p))
    return out2


def page(path, need="d.surrit.com", tries=4):
    for i in range(tries):
        for dom in ("missav.ws", "missav.ai", "missav.live"):
            r = curl("https://%s/%s" % (dom, path), referer="https://%s/" % dom, timeout=40)
            if r["code"] == "200" and r["size"] > 5000:
                raw = open("/tmp/b.bin", "rb").read().decode("utf-8", "replace")
                if "Just a moment" not in raw and need in raw:
                    return dom, raw
        time.sleep(3 + i * 2)
    return "", ""


# ── 1) 线上清单的 MissAV 条目
r = curl(LIVE, referer=LIVE)
live = {}
if r["size"] > 10000:
    try:
        live = json.loads(open("/tmp/b.bin", "rb").read().decode("utf-8", "replace"))
    except Exception:
        live = {}
gs = live.get("groups") or []
if isinstance(gs, dict):
    gs = list(gs.values())
out["live"] = {"version": live.get("version"), "groups": len(gs),
               "ids": [str(g.get("id")) for g in gs][:40],
               "counts": {str(g.get("id")): len(g.get("channels") or []) for g in gs if "mav" in str(g.get("id"))}}
chal = [c for g in gs if "missav" in str(g.get("id")).lower() for c in (g.get("channels") or [])]

probes = []
for c in chal[:8]:
    srcs = c.get("sources") or []
    if not srcs:
        continue
    probes.append({"id": c.get("id"), "name": (c.get("name") or "")[:40],
                   "url": srcs[0].get("url"), "res": curl(srcs[0]["url"])})
out["probes"] = probes

# ── 2) 拿第一部回页面重新解 uuid
if probes:
    slug = probes[0]["id"].replace("mav_", "")
    dom, raw = page(slug)
    blob = raw + " " + " ".join(deob(raw))
    uu = re.findall(r"c\.surrit\.com/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})", blob)
    old = re.search(r"c\.surrit\.com/([0-9a-f-]{36})", probes[0]["url"] or "")
    out["resolve"] = {
        "slug": slug, "via": dom, "page_bytes": len(raw),
        "uuid_in_playlist": old.group(1) if old else "",
        "uuid_on_page": uu[0] if uu else "",
        "same": bool(uu) and bool(old) and uu[0] == old.group(1),
        "all_on_page": sorted(set(uu))[:6],
    }
    raw_only = raw
    out["resolve"]["uuid_in_raw_html"] = bool(re.search(
        r"c\.surrit\.com/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})", raw_only))
    out["resolve"]["uuid_any_in_raw"] = sorted(set(re.findall(
        r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", raw_only)))[:4]
    out["resolve"]["m3u8_in_raw"] = sorted(set(re.findall(r"https?://[^\"'<>\s]+\.m3u8[^\"'<>\s]*", raw_only)))[:4]
    ctx = []
    for m in re.finditer(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", raw_only):
        a, b = max(0, m.start() - 90), min(len(raw_only), m.end() + 90)
        ctx.append(raw_only[a:b].replace("\n", " "))
    out["resolve"]["uuid_ctx"] = ctx[:4]
    out["resolve"]["has_eval_pack"] = "eval(function(p,a,c,k,e,d)" in raw_only
    out["resolve"]["surrit_mentions_raw"] = raw_only.count("surrit")
    # 页面里给出的路径形态
    paths = sorted(set(re.findall(r"c\.surrit\.com/[0-9a-f-]{36}/([a-z0-9/]+\.m3u8)", blob)))
    out["resolve"]["paths_on_page"] = paths[:8]
    if uu:
        out["resolve"]["fresh_try"] = curl("https://c.surrit.com/%s/1080p/video.m3u8" % uu[0])

json.dump(out, open("probe/mav7_out.json", "w", encoding="utf-8"), ensure_ascii=False, indent=1)
print(json.dumps(out, ensure_ascii=False, indent=1)[:6000])
