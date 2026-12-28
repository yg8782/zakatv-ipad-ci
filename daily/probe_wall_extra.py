#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""剩下的女优不在 vixen.com 模特墙上 —— 去 Vixen Group 其它站（blacked/tushy/deeper…）的
模特墙里找官网那张竖版海报（listing，620x1060）。找到就输出 URL，图由本地下载。"""
import json
import os
import re
import time
import urllib.error
import urllib.request

UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
HDRS = {"User-Agent": UA, "Accept": "text/html,application/xhtml+xml,*/*;q=0.8",
        "Accept-Language": "en-US,en;q=0.9", "Accept-Encoding": "identity"}

WANT = ["Melissa Stratton", "Sophia Locke", "Lexi Luna", "Savvy Suxx",
        "Penny Barber", "Bonni Gee", "Ella Reese"]
SITES = ["blacked", "tushy", "deeper", "slayed", "milfy", "wifey",
         "blackedraw", "tushyraw"]
OUT = "probe/actors"


def get(url, max_bytes=4_000_000):
    req = urllib.request.Request(url, headers=HDRS)
    try:
        with urllib.request.urlopen(req, timeout=45) as r:
            return r.status, r.read(max_bytes)
    except urllib.error.HTTPError as e:
        return e.code, e.read(100_000)
    except Exception as e:
        return -1, str(e)[:150].encode()


def norm(s):
    return re.sub(r"[^a-z0-9]", "", (s or "").lower())


def next_data(html):
    m = re.search(r'id="__NEXT_DATA__"[^>]*>(.*?)</script>', html, re.S)
    if not m:
        return None
    try:
        return json.loads(m.group(1))
    except Exception:
        return None


def listing(model):
    best, px = "", 0
    for it in (model.get("images") or {}).get("listing") or []:
        cands = [it.get("src")] + list((it.get("highdpi") or {}).values())
        for u in cands:
            if not u:
                continue
            dims = re.findall(r"_(\d+)x(\d+)\.", u)
            p = int(dims[0][0]) * int(dims[0][1]) if dims else 0
            if p > px:
                px, best = p, u
    return best.replace("&amp;", "&"), px


def main():
    os.makedirs(OUT, exist_ok=True)
    want = {norm(x) for x in WANT}
    found = {}
    log = []
    for site in SITES:
        if want.issubset(set(found)):
            break
        for page in range(1, 24):
            code, body = get("https://www.%s.com/performers?page=%d" % (site, page))
            if code != 200:
                log.append([site, page, code])
                break
            d = next_data(body.decode("utf-8", "ignore"))
            if not d:
                log.append([site, page, "no-next"])
                break
            pp = d.get("props", {}).get("pageProps", {})
            models = pp.get("models") or []
            for m in models:
                nm = norm(m.get("name"))
                if nm in want and nm not in found:
                    poster, px = listing(m)
                    found[nm] = {"name": m.get("name"), "slug": m.get("slug"),
                                 "site": site, "poster": poster, "px": px}
                    print("HIT", site, m.get("name"), px)
            if not models or page >= 22:
                break
            time.sleep(0.35)
        log.append([site, "done", len(models) if 'models' in dir() else 0])

    open(os.path.join(OUT, "wall_extra.json"), "w").write(
        json.dumps({"found": found, "log": log}, ensure_ascii=False, indent=1))
    print("命中 %d/%d" % (len(found), len(WANT)), sorted(found))


if __name__ == "__main__":
    main()
