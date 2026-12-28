#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""抓 14 位女优的官网（Vixen Group：vixen/blacked/tushy/deeper…）资料页：
官方名字 + 官方海报原图，全部下载到 probe/actors/，由 workflow 提交回仓库。

用户要求（原话）：「女优专区用 Vixen Group 公司女优介绍里每个女优的海报 + 官网写的女优名」，
且「全都内置本地」。

本地访问这些站 403（Cloudflare），所以放在 GitHub runner 上跑。
"""
import json
import os
import re
import urllib.error
import urllib.parse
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

# slug 先按官网命名规则（名字小写、空格转 -、撇号去掉）猜，抓不到再按列表页找。
ACTORS = [
    "Melissa Stratton", "Sophia Locke", "Angel Youngs", "Jessi Rae",
    "Lexi Luna", "Savvy Suxx", "Amber Moore", "Penny Barber",
    "Isa Bella", "Ambar Lapiedra", "Nicole Vaunt", "Bonni Gee",
    "Azul Hermosa", "Ella Reese",
]
SITES = ["vixen", "blacked", "tushy", "deeper", "slayed", "milfy", "wifey",
         "blackedraw", "tushyraw"]

OUT = "probe/actors"


def get(url, max_bytes=4_000_000):
    req = urllib.request.Request(url, headers=HDRS)
    try:
        with urllib.request.urlopen(req, timeout=50) as r:
            return r.status, r.read(max_bytes), r.headers.get("Content-Type", "")
    except urllib.error.HTTPError as e:
        return e.code, e.read(200_000), e.headers.get("Content-Type", "")
    except Exception as e:
        return -1, str(e)[:200].encode(), ""


def slugify(name):
    s = name.lower().replace("'", "").replace("’", "")
    s = re.sub(r"[^a-z0-9]+", "-", s).strip("-")
    return s


def load_next(html):
    m = re.search(r'id="__NEXT_DATA__"[^>]*>(.*?)</script>', html, re.S)
    if not m:
        return None
    try:
        return json.loads(m.group(1))
    except Exception:
        return None


def find_actor(node, slug, name, depth=0):
    """在整棵 JSON 里找这个女优的对象（有 slug 或 name 命中，且带 images）。"""
    if depth > 8:
        return None
    if isinstance(node, dict):
        n = (node.get("name") or "")
        s = (node.get("slug") or "")
        if (s == slug or n.lower() == name.lower()) and isinstance(node.get("images"), dict):
            return node
        for v in node.values():
            hit = find_actor(v, slug, name, depth + 1)
            if hit:
                return hit
    elif isinstance(node, list):
        for v in node:
            hit = find_actor(v, slug, name, depth + 1)
            if hit:
                return hit
    return None


def collect_urls(images):
    """把 images 里所有 src 拉平，按「看起来的分辨率」排序，返回最大的几个。"""
    out = []

    def walk(o, key=""):
        if isinstance(o, dict):
            src = o.get("src") or o.get("url")
            if isinstance(src, str) and src.startswith("http"):
                out.append((key, src))
            for k, v in o.items():
                walk(v, k if not isinstance(v, (dict, list)) else key)
        elif isinstance(o, list):
            for v in o:
                walk(v, key)

    walk(images)

    def score(item):
        key, src = item
        s = 0
        dims = re.findall(r"_(\d+)x(\d+)\.", src)
        if dims:
            w, h = int(dims[0][0]), int(dims[0][1])
            s = w * h
        if any(k in src.lower() for k in ("profile", "hero", "poster")):
            s += 10 ** 8
        if key in ("profile", "hero", "poster"):
            s += 10 ** 8
        return s

    seen = set()
    res = []
    for key, src in sorted(out, key=score, reverse=True):
        u = src.replace("&amp;", "&")
        if u in seen:
            continue
        seen.add(u)
        res.append(u)
    return res


def main():
    os.makedirs(OUT, exist_ok=True)
    report = {}

    for name in ACTORS:
        slug = slugify(name)
        entry = {"name": name, "slug": slug, "tries": [], "officialName": None,
                 "poster": None, "all": []}
        for site in SITES:
            for path in ("/performers/%s", "/models/%s", "/pornstars/%s"):
                url = "https://www.%s.com" % site + (path % slug)
                code, body, ctype = get(url)
                entry["tries"].append([url, code, len(body)])
                if code != 200 or b"__NEXT_DATA__" not in body:
                    continue
                data = load_next(body.decode("utf-8", "ignore"))
                if not data:
                    continue
                actor = find_actor(data.get("props", {}).get("pageProps", {}), slug, name)
                if not actor:
                    continue
                entry["officialName"] = actor.get("name")
                entry["site"] = site
                entry["pageUrl"] = url
                urls = collect_urls(actor.get("images") or {})
                entry["all"] = urls[:8]
                # 下载最大那张
                for u in urls[:3]:
                    code2, img, ct = get(u, max_bytes=6_000_000)
                    if code2 == 200 and len(img) > 8000 and ct.startswith("image"):
                        fn = os.path.join(OUT, "%s.jpg" % slug)
                        if img[:3] == b"\xff\xd8\xff":
                            open(fn, "wb").write(img)
                        else:
                            fn = os.path.join(OUT, "%s.png" % slug)
                            open(fn, "wb").write(img)
                        entry["poster"] = os.path.basename(fn)
                        entry["posterBytes"] = len(img)
                        break
                break
            if entry["officialName"]:
                break
        report[name] = entry
        print(f"{name:18s} -> {entry['officialName']!r} site={entry.get('site')} "
              f"poster={entry['poster']} {entry.get('posterBytes')}B")

    open(os.path.join(OUT, "actors.json"), "w").write(
        json.dumps(report, ensure_ascii=False, indent=1))
    got = sum(1 for v in report.values() if v["poster"])
    print(f"完成 {got}/{len(ACTORS)} 张海报")


if __name__ == "__main__":
    main()
