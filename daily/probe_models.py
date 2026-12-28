#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""抓 Vixen Group 各站女优（models）页原文，供本地解析官方名 + 官方海报。

本地网络到 www.vixen.com / blacked.com 等一律 403（Cloudflare），
这个脚本在 GitHub runner（干净出口）上跑，把页面原文落到 probe/models/ 再由 workflow 提交回仓库。

只做「取原文 + 粗摘要」，不做正式解析 —— 页面结构变了，解析放在本地做，方便反复调。
"""
import json
import os
import re
import subprocess

UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")

SITES = {
    "vixen": "https://www.vixen.com/models",
    "blacked": "https://www.blacked.com/models",
    "tushy": "https://www.tushy.com/models",
    "deeper": "https://www.deeper.com/models",
    "slayed": "https://www.slayed.com/models",
    "milfy": "https://www.milfy.com/models",
    "wifey": "https://www.wifey.com/models",
    "blackedraw": "https://www.blackedraw.com/models",
    "tushyraw": "https://www.tushyraw.com/models",
}

# 这些站是 Next.js / SPA，模特列表未必在 HTML 里；
# 顺手试几个常见的数据端点，命中就把 JSON 也存下来。
ENDPOINTS = [
    "/api/models",
    "/api/v1/models",
    "/api/models?limit=500",
    "/_next/data/{build}/models.json",
]

OUT = "probe/models"


def curl(url, max_bytes=3_000_000, timeout=45):
    cmd = ["curl", "-sL", "--max-time", str(timeout), "-A", UA,
           "-H", "Accept-Language: en-US,en;q=0.9",
           "-H", "Accept: text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8"]
    r = subprocess.run(cmd, capture_output=True, timeout=timeout + 20)
    return r.stdout[:max_bytes]


def head_code(url):
    cmd = ["curl", "-sL", "-o", "/dev/null", "--max-time", "30", "-A", UA,
           "-w", "%{http_code} %{content_type} %{size_download}", url]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    return r.stdout.strip()


def main():
    os.makedirs(OUT, exist_ok=True)
    summary = {"sites": {}, "endpoints": {}}

    for key, url in SITES.items():
        body = curl(url)
        path = os.path.join(OUT, key + ".html")
        open(path, "wb").write(body)
        text = body.decode("utf-8", "ignore")
        title = re.search(r"<title[^>]*>([^<]*)", text, re.I)
        next_data = re.search(r'id="__NEXT_DATA__"[^>]*>(.{0,200000}?)</script>', text, re.S)
        build = None
        if next_data:
            b = re.search(r'"buildId":"([^"]+)"', next_data.group(1))
            build = b.group(1) if b else None
        hrefs = re.findall(r'href="(/models?/[^"?#]+)"', text)
        imgs = re.findall(r'(?:src|data-src)="(https?://[^"]+\.(?:jpg|jpeg|png|webp)[^"]*)"', text)
        summary["sites"][key] = {
            "url": url,
            "bytes": len(body),
            "title": title.group(1).strip()[:120] if title else None,
            "nextData": bool(next_data),
            "buildId": build,
            "modelHrefs": sorted(set(hrefs))[:60],
            "modelHrefCount": len(set(hrefs)),
            "imgCount": len(set(imgs)),
            "imgSample": sorted(set(imgs))[:20],
        }
        print(f"{key}: {len(body)}B title={summary['sites'][key]['title']!r} "
              f"href={len(set(hrefs))} img={len(set(imgs))} next={bool(next_data)}")

        for ep in ENDPOINTS:
            if "{build}" in ep:
                if not build:
                    continue
                ep2 = ep.format(build=build)
            else:
                ep2 = ep
            u = "https://www.%s.com%s" % (key, ep2)
            code = head_code(u)
            summary["endpoints"][key + ep2] = code
            if code.startswith("200") and "json" in code:
                data = curl(u, max_bytes=2_000_000)
                open(os.path.join(OUT, key + "_api.json"), "wb").write(data)
                print(f"  API 命中 {ep2} {code}")

    open(os.path.join(OUT, "summary.json"), "w").write(
        json.dumps(summary, ensure_ascii=False, indent=1))
    print("done", sum(v["bytes"] for v in summary["sites"].values()), "bytes")


if __name__ == "__main__":
    main()
