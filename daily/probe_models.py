#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""抓 Vixen Group 各站女优（models）页原文，供本地解析官方名 + 官方海报。

本地网络到 www.vixen.com / blacked.com 等一律 403（Cloudflare），
这个脚本在 GitHub runner（干净出口）上跑，把页面原文落到 probe/models/ 再由 workflow 提交回仓库。

133 改法：curl 版在 runner 上正文一律 0 字节（HEAD 200 但 GET 空，编码/校验问题），
改用 urllib + Accept-Encoding: identity 直取，并把状态码/编码/前 200 字一起记下来。
"""
import gzip
import json
import os
import re
import urllib.error
import urllib.request

UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
HDRS = {
    "User-Agent": UA,
    "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
    "Accept-Language": "en-US,en;q=0.9",
    "Accept-Encoding": "identity",
    "Upgrade-Insecure-Requests": "1",
}

SITES = ["vixen", "blacked", "tushy", "deeper", "slayed", "milfy", "wifey",
         "blackedraw", "tushyraw"]

OUT = "probe/models"


def get(url, max_bytes=4_000_000):
    req = urllib.request.Request(url, headers=HDRS)
    try:
        with urllib.request.urlopen(req, timeout=50) as r:
            raw = r.read(max_bytes)
            enc = r.headers.get("Content-Encoding", "")
            if "gzip" in enc:
                try:
                    raw = gzip.decompress(raw)
                except Exception:
                    pass
            return r.status, r.headers.get("Content-Type", ""), raw
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get("Content-Type", ""), e.read(200_000)
    except Exception as e:
        return -1, type(e).__name__, str(e)[:300].encode()


def main():
    os.makedirs(OUT, exist_ok=True)
    summary = {"sites": {}}

    for key in SITES:
        url = "https://www.%s.com/models" % key
        code, ctype, body = get(url)
        open(os.path.join(OUT, key + ".html"), "wb").write(body)
        text = body.decode("utf-8", "ignore")
        title = re.search(r"<title[^>]*>([^<]*)", text, re.I)
        next_data = re.search(r'id="__NEXT_DATA__"[^>]*>(.{0,300000}?)</script>', text, re.S)
        build = None
        if next_data:
            b = re.search(r'"buildId":"([^"]+)"', next_data.group(1))
            build = b.group(1) if b else None
        hrefs = sorted(set(re.findall(r'href="(?:https://www\.[a-z]+\.com)?(/models?/[^"?#]+)"', text)))
        imgs = sorted(set(re.findall(r'(?:src|data-src|srcset)="(https?://[^"\s]+?\.(?:jpg|jpeg|png|webp)[^"\s]*)"', text)))
        summary["sites"][key] = {
            "url": url, "status": code, "ctype": ctype, "bytes": len(body),
            "title": title.group(1).strip()[:120] if title else None,
            "head": text[:300].replace("\n", " "),
            "nextData": bool(next_data), "buildId": build,
            "modelHrefs": hrefs[:80], "modelHrefCount": len(hrefs),
            "imgCount": len(imgs), "imgSample": imgs[:25],
            "hasRSC": "self.__next_f.push" in text,
            "blocked": bool(re.search(r"Just a moment|Attention Required|cf-challenge|Enable JavaScript", text, re.I)),
        }
        print(f"{key}: {code} {len(body)}B title={summary['sites'][key]['title']!r} "
              f"href={len(hrefs)} img={len(imgs)} rsc={summary['sites'][key]['hasRSC']} "
              f"blocked={summary['sites'][key]['blocked']}")

        # 有 buildId 就试 Next.js data 路由
        if build:
            u2 = "https://www.%s.com/_next/data/%s/models.json" % (key, build)
            c2, _, b2 = get(u2, max_bytes=3_000_000)
            if c2 == 200 and b2.lstrip().startswith(b"{"):
                open(os.path.join(OUT, key + "_models.json"), "wb").write(b2)
                print(f"  next-data 命中 {c2} {len(b2)}B")

    open(os.path.join(OUT, "summary.json"), "w").write(
        json.dumps(summary, ensure_ascii=False, indent=1))
    print("done")


if __name__ == "__main__":
    main()
