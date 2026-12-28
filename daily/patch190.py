#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""v190 清单整理（一次性的）：

1. `coverRemote`：所有 `bundle:xxx.jpg` 条目补上 jsDelivr 地址。
   装着的 App 包里没有这张图（比如每日新收进来的）时，界面按这个地址去取，
   不用等下一版重装才看到封面。
2. PenthouseGold 23 04 03 Ella Reese 补官方原图（499×281），换成内置 + 远程双写。
3. 清掉两条 `sample` 预览片段（0.01GB / 0.14GB，不是正片）。
"""
import json
import os
import re
import sys

CDN = "https://cdn.jsdelivr.net/gh/yg8782/zakatv-ipad-ci@main/Resources/%s/%s"
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SRC = os.path.join(HERE, "sources.json")
DONOR = ("fill_e2cifxojiteupzs1b.jpg",)  # PenthouseGold 23 04 03 官方原图

dirs = {"covers_a": os.path.join(ROOT, "Resources", "covers_a"),
        "covers_cn": os.path.join(ROOT, "Resources", "covers_cn"),
        "covers_mav": os.path.join(ROOT, "Resources", "covers_mav")}


def main():
    doc = json.load(open(SRC, encoding="utf-8"))
    n_remote = 0
    n_cov = 0
    removed = []
    for g in doc["groups"]:
        keep = []
        for c in g["channels"]:
            nm = (c.get("name") or "")
            if re.match(r"^\s*sample[ _]", nm.lower()) and (g.get("name") or "").startswith("⭐"):
                removed.append("%s | %s" % (g["name"], nm[:80]))
                continue
            cov = c.get("cover") or ""
            if cov.startswith("bundle:"):
                fn = cov[7:]
                for d, path in dirs.items():
                    if os.path.exists(os.path.join(path, fn)):
                        c["coverRemote"] = CDN % (d, fn)
                        n_remote += 1
                        break
            keep.append(c)
        g["channels"] = keep

    # PenthouseGold 23 04 03（pickcode e2cifxojiteupzs1b）换官方原图
    for g in doc["groups"]:
        if not (g.get("name") or "").startswith("⭐"):
            continue
        for c in g["channels"]:
            if any(s.get("url") == "c115:e2cifxojiteupzs1b" for s in c.get("sources", [])):
                c["cover"] = "bundle:" + DONOR[0]
                c["coverRemote"] = CDN % ("covers_a", DONOR[0])
                n_cov += 1

    doc["version"] = int(doc.get("version") or 0) + 1
    import time
    doc["updated"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    doc["note"] = (doc.get("note") or "") + (
        " | v%d 清单整理：封面双写（内置 + 远程地址，装旧包也能看到每日新片封面）"
        "· PenthouseGold 23 04 03 换官方原图 · 清掉 2 条 sample 预览片段" % doc["version"])

    json.dump(doc, open(SRC, "w", encoding="utf-8"), ensure_ascii=False, separators=(",", ":"))
    print("版本 v%d · 区 %d · 条目 %d" % (doc["version"], len(doc["groups"]),
                                       sum(len(g["channels"]) for g in doc["groups"])))
    print("补 coverRemote %d 条 · 换官方原图 %d 条" % (n_remote, n_cov))
    for r in removed:
        print("  删除:", r)


if __name__ == "__main__":
    main()
