#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""探模特墙翻页参数（哪种写法真能翻页）+ 女优页可访问性。"""
import json
import re
import urllib.error
import urllib.request

UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
HDRS = {"User-Agent": UA, "Accept": "text/html,application/xhtml+xml,*/*;q=0.8",
        "Accept-Language": "en-US,en;q=0.9", "Accept-Encoding": "identity"}

URLS = [
    "https://www.vixen.com/performers",
    "https://www.vixen.com/performers?pageNum=2",
    "https://www.vixen.com/performers?page=2",
    "https://www.vixen.com/performers?pageNum=1",
    "https://www.vixen.com/performers?pageSize=500",
    "https://www.vixen.com/performers?limit=500",
    "https://www.vixen.com/performers/isa-bella",
    "https://www.vixen.com/models/isa-bella",
]


def get(url):
    req = urllib.request.Request(url, headers=HDRS)
    try:
        with urllib.request.urlopen(req, timeout=45) as r:
            return r.status, r.read(3_000_000), r.headers.get("Content-Type", "")
    except urllib.error.HTTPError as e:
        return e.code, e.read(100_000), e.headers.get("Content-Type", "")
    except Exception as e:
        return -1, str(e)[:200].encode(), ""


def main():
    out = []
    for url in URLS:
        code, body, ct = get(url)
        text = body.decode("utf-8", "ignore")
        rec = {"url": url, "code": code, "bytes": len(body), "ctype": ct,
               "blocked": bool(re.search(r"Just a moment|Attention Required|Enable JavaScript", text, re.I))}
        m = re.search(r'id="__NEXT_DATA__"[^>]*>(.*?)</script>', text, re.S)
        if m:
            try:
                d = json.loads(m.group(1))
                pp = d.get("props", {}).get("pageProps", {})
                rec["route"] = d.get("page")
                rec["query"] = d.get("query")
                rec["keys"] = list(pp.keys())[:25]
                rec["pageNum"] = pp.get("pageNum")
                rec["totalCount"] = pp.get("totalCount")
                models = pp.get("models") or []
                rec["models"] = [x.get("name") for x in models[:3]]
                rec["modelCount"] = len(models)
                rec["name"] = pp.get("name")
                rec["hasAside"] = bool(pp.get("aside"))
                rec["hasHero"] = bool(pp.get("hero"))
            except Exception as e:
                rec["parseError"] = str(e)[:150]
        out.append(rec)
        print(json.dumps(rec, ensure_ascii=False)[:400])
    open("probe/actors/html/page_probe.json", "w").write(json.dumps(out, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
