#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""抓 Vixen Group 官网女优资料：官方名字 + 官网那张竖版女优海报（模特墙用的 listing 原图）。

用户要求（原话）：
  「成人A片区女优专区的女优名，用 Vixen Group 公司女优介绍里每个女优的海报 + 官网写的女优名」
  「女优海报+名字尺寸也按官网的来，让人看海报一眼就知道是哪个女优的专区」
  「全都内置本地」

做法：
  1. 翻 www.vixen.com/performers 模特墙（每页 18 个，约 364 个），收全量 {name, slug, 海报 url}
     —— 官网模特卡就是竖版海报（150x256，2x 是 300x512），这才是「一眼认出是谁」的那张；
  2. 按名字对上我们要的 14 位，下载官网海报原图（300x512）到 probe/actors/；
  3. 官方名以官网列表里的 name 为准；
  4. 列表里没有的，退到该女优的 /performers/<slug> 页，用 aside / hero 图兜底（并记下来）。

本地访问这些站一律 403，脚本在 GitHub runner 上跑，产物由 workflow 提交回仓库。
"""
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

ACTORS = [
    "Melissa Stratton", "Sophia Locke", "Angel Youngs", "Jessi Rae",
    "Lexi Luna", "Savvy Suxx", "Amber Moore", "Penny Barber",
    "Isa Bella", "Ambar Lapiedra", "Nicole Vaunt", "Bonni Gee",
    "Azul Hermosa", "Ella Reese",
]
OUT = "probe/actors"


def get(url, max_bytes=5_000_000):
    req = urllib.request.Request(url, headers=HDRS)
    try:
        with urllib.request.urlopen(req, timeout=50) as r:
            return r.status, r.read(max_bytes), r.headers.get("Content-Type", "")
    except urllib.error.HTTPError as e:
        return e.code, e.read(200_000), e.headers.get("Content-Type", "")
    except Exception as e:
        return -1, str(e)[:200].encode(), ""


def next_data(html):
    m = re.search(r'id="__NEXT_DATA__"[^>]*>(.*?)</script>', html, re.S)
    if not m:
        return None
    try:
        return json.loads(m.group(1))
    except Exception:
        return None


def norm(s):
    return re.sub(r"[^a-z0-9]", "", (s or "").lower())


def listing_urls(model):
    """从模特的 images.listing 里挑最大的那张（highdpi.double 优先）。"""
    imgs = (model.get("images") or {}).get("listing") or []
    best = None
    best_px = 0
    for it in imgs:
        cands = []
        for key in ("src",):
            if it.get(key):
                cands.append(it[key])
        hd = it.get("highdpi") or {}
        for k in ("triple", "double", "single"):
            if hd.get(k):
                cands.append(hd[k])
        for u in cands:
            dims = re.findall(r"_(\d+)x(\d+)\.(?:jpe?g|png|webp)", u)
            px = int(dims[0][0]) * int(dims[0][1]) if dims else 0
            if px > best_px:
                best_px, best = px, u
    return (best or "").replace("&amp;", "&"), best_px


def main():
    os.makedirs(OUT, exist_ok=True)
    wall = {}
    pages = []
    wanted = {norm(x) for x in ACTORS}
    for page in range(1, 23):
        url = "https://www.vixen.com/performers?page=%d" % page
        code, body, _ = get(url)
        if code != 200:
            print("page", page, "code", code)
            break
        d = next_data(body.decode("utf-8", "ignore"))
        if not d:
            print("page", page, "no next data")
            break
        pp = d.get("props", {}).get("pageProps", {})
        models = pp.get("models") or []
        pages.append({"page": page, "count": len(models), "total": pp.get("totalCount")})
        new = 0
        for m in models:
            slug = m.get("slug")
            if not slug or slug in wall:
                continue
            poster, px = listing_urls(m)
            wall[slug] = {"name": m.get("name"), "slug": slug, "poster": poster,
                          "px": px, "rating": m.get("rating")}
            new += 1
        print("page", page, "models", len(models), "新增", new, "累计", len(wall))
        if not models or len(wall) >= (pp.get("totalCount") or 0):
            break
        if wanted and wanted.issubset({norm(wall[k]["name"]) for k in wall}):
            print("14 位都找到了，提前收工")
            break
        time.sleep(0.4)

    open(os.path.join(OUT, "wall.json"), "w").write(
        json.dumps({"pages": pages, "models": wall}, ensure_ascii=False, indent=1))

    # 对上 14 位
    report = {}
    by_name = {}
    for slug, m in wall.items():
        by_name.setdefault(norm(m["name"]), m)
    for name in ACTORS:
        hit = by_name.get(norm(name))
        entry = {"name": name, "officialName": hit["name"] if hit else None,
                 "slug": hit["slug"] if hit else None,
                 "posterUrl": hit["poster"] if hit else None,
                 "px": hit["px"] if hit else 0, "saved": None, "source": "wall"}
        if hit and hit["poster"]:
            code, img, ct = get(hit["poster"], max_bytes=4_000_000)
            if code == 200 and len(img) > 5000 and ct.startswith("image"):
                ext = "jpg" if img[:3] == b"\xff\xd8\xff" else "png"
                fn = "%s.%s" % (hit["slug"], ext)
                open(os.path.join(OUT, fn), "wb").write(img)
                entry["saved"] = fn
                entry["bytes"] = len(img)
        # 兜底：模特墙里没有（或图挂了），去该女优自己的页面拿 aside / hero
        if not entry["saved"]:
            slug = entry["slug"] or re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")
            code, body, _ = get("https://www.vixen.com/performers/%s" % slug)
            if code == 200:
                d = next_data(body.decode("utf-8", "ignore"))
                pp = (d or {}).get("props", {}).get("pageProps", {}) or {}
                entry["officialName"] = pp.get("name") or entry["officialName"]
                for key in ("aside", "hero"):
                    u = ((pp.get(key) or {}).get("src") or "").replace("&amp;", "&")
                    if not u:
                        continue
                    c2, img, ct = get(u, max_bytes=4_000_000)
                    if c2 == 200 and len(img) > 5000 and ct.startswith("image"):
                        ext = "jpg" if img[:3] == b"\xff\xd8\xff" else "png"
                        fn = "%s.%s" % (slug, ext)
                        open(os.path.join(OUT, fn), "wb").write(img)
                        entry.update(saved=fn, bytes=len(img), posterUrl=u,
                                     source="performer-" + key)
                        break
        report[name] = entry
        print(f"{name:18s} -> {entry['officialName']!r} {entry['saved']} "
              f"{entry.get('bytes')}B src={entry['source']}")

    open(os.path.join(OUT, "actors.json"), "w").write(
        json.dumps(report, ensure_ascii=False, indent=1))
    print("完成 %d/%d" % (sum(1 for v in report.values() if v["saved"]), len(ACTORS)))


if __name__ == "__main__":
    main()
