#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把清单里还挂远程地址的封面收进包里（Resources/covers_a / covers_mav）。

daily.py 以后新片直接落包；这个脚本用来给「之前进清单但封面还是远程」的补一遍。
用法: python3 daily/backfill_covers.py [--dry]
"""
import json
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from daily import SRC, COVERS_A, COVERS_MAV, XC, MAV, bundle_cover, log  # noqa: E402

DRY = "--dry" in sys.argv


def main():
    doc = json.load(open(SRC, encoding="utf-8"))
    todo = []
    for g in doc["groups"]:
        for c in g["channels"]:
            cv = c.get("cover") or ""
            if not cv.startswith("http"):
                continue
            if g["id"] == "missav_unc" and c["id"].startswith("mav_"):
                todo.append((c, COVERS_MAV, c["id"] + ".jpg", MAV + "/"))
            elif c["id"].startswith("vmgv_"):
                todo.append((c, COVERS_A, "fill_%s.jpg" % c["id"][5:21], XC + "/"))
            else:
                log("  不认识的区，跳过", g["id"], c["id"])
    log("待补封面 %d 条" % len(todo))
    n = 0
    for c, d, fn, ref in todo:
        if DRY:
            log("  [dry]", c["id"], "->", fn)
            continue
        bc = bundle_cover(c["cover"], d, fn, ref)
        if bc:
            c["cover"] = bc
            n += 1
            log("  收进包：", c["id"], "->", fn)
        else:
            log("  下不到，留远程：", c["id"])
    log("补齐 %d / %d" % (n, len(todo)))
    if n and not DRY:
        doc["version"] = int(doc.get("version") or 0) + 1
        doc["updated"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        doc["note"] = (doc.get("note") or "") + " | v%d 新片封面收进包（%d 张）" % (doc["version"], n)
        json.dump(doc, open(SRC, "w", encoding="utf-8"), ensure_ascii=False, separators=(",", ":"))
        log("写入 v%d" % doc["version"])


if __name__ == "__main__":
    main()
