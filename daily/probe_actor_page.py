#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""探一位女优在 Vixen Group 各站的页面结构（不猜路径，把试过的页面都存下来）。"""
import json
import os
import re
import urllib.error
import urllib.request

UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
HDRS = {"User-Agent": UA, "Accept": "text/html,application/xhtml+xml,*/*;q=0.8",
        "Accept-Language": "en-US,en;q=0.9", "Accept-Encoding": "identity"}

OUT = "probe/actors/html"
SLUG = "isa-bella"

URLS = [
    "https://www.vixen.com/performers/%s" % SLUG,
    "https://www.vixen.com/models/%s" % SLUG,
    "https://www.vixen.com/performers?search=%s" % SLUG,
    "https://www.blacked.com/performers/%s" % SLUG,
    "https://www.deeper.com/performers/%s" % SLUG,
]


def get(url):
    req = urllib.request.Request(url, headers=HDRS)
    try:
        with urllib.request.urlopen(req, timeout=45) as r:
            return r.status, r.read(4_000_000)
    except urllib.error.HTTPError as e:
        return e.code, e.read(200_000)
    except Exception as e:
        return -1, str(e)[:200].encode()


def main():
    os.makedirs(OUT, exist_ok=True)
    report = []
    for url in URLS:
        code, body = get(url)
        text = body.decode("utf-8", "ignore")
        m = re.search(r'id="__NEXT_DATA__"[^>]*>(.*?)</script>', text, re.S)
        info = {"url": url, "code": code, "bytes": len(body), "nextData": bool(m)}
        if m:
            try:
                d = json.loads(m.group(1))
                pp = d.get("props", {}).get("pageProps", {})
                info["pagePropsKeys"] = list(pp.keys())[:40]
                info["route"] = d.get("page")
                info["query"] = d.get("query")
                info["hasSlug"] = SLUG in m.group(1)
                # 任何含 images 的对象，打了哪些键
                found = []

                def walk(o, path="", depth=0):
                    if depth > 6 or len(found) > 6:
                        return
                    if isinstance(o, dict):
                        if isinstance(o.get("images"), dict) and ("name" in o or "slug" in o):
                            found.append({"path": path, "name": o.get("name"),
                                          "slug": o.get("slug"),
                                          "imageKeys": list(o["images"].keys())})
                        for k, v in o.items():
                            walk(v, path + "/" + k, depth + 1)
                    elif isinstance(o, list):
                        for i, v in enumerate(o[:5]):
                            walk(v, path + "/[%d]" % i, depth + 1)

                walk(pp)
                info["modelLikes"] = found
            except Exception as e:
                info["parseError"] = str(e)[:200]
        # 标题
        t = re.search(r"<title[^>]*>([^<]*)", text, re.I)
        info["title"] = t.group(1).strip()[:100] if t else None
        fn = os.path.join(OUT, re.sub(r"[^a-z0-9]+", "_", url.split("//")[1])[:60] + ".html")
        open(fn, "wb").write(body[:600_000])
        report.append(info)
        print(json.dumps(info, ensure_ascii=False)[:800])
    open(os.path.join(OUT, "report.json"), "w").write(json.dumps(report, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
