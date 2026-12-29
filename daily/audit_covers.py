#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""封面体检：找出「不同片、不同文件名，但图片内容一模一样」的封面。

为什么需要它：女优区/系列区的封面有两条来路 —— 官方海报，和早期用 115 抽帧补的。
抽帧那条路对多部片返回过同一张图，于是同一个区里好几格摆的是同一张脸，
用户看到的就是「资源封面有的全是错误的」。

用法: python3 daily/audit_covers.py [--json]
输出：分区一张表 + 总量；退出码 0 恒为 0（这是体检不是门禁）。
"""
import collections
import hashlib
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SRC = os.path.join(HERE, "sources.json")
DIRS = ["covers_a", "covers_cn", "covers_mav"]


def main():
    doc = json.load(open(SRC, encoding="utf-8"))
    files = {}
    for d in DIRS:
        p = os.path.join(ROOT, "Resources", d)
        if os.path.isdir(p):
            for f in os.listdir(p):
                files[f] = os.path.join(p, f)

    md5 = {}
    for f, p in files.items():
        try:
            md5[f] = hashlib.md5(open(p, "rb").read()).hexdigest()
        except OSError:
            pass

    # 口径：只算「**同一个区里**不同片摆同一张图」。
    # 跨区同图不算错（同一个番号的 4K / LTX / UC 版本本来就用同一张封面，
    # 不同区的同名文件也是这样），所以按 (区, 图内容) 分组。
    total = 0
    per_key = collections.defaultdict(list)
    for g in doc["groups"]:
        for c in g.get("channels", []):
            cv = c.get("cover") or ""
            if not cv.startswith("bundle:"):
                continue
            f = cv[len("bundle:"):]
            h = md5.get(f)
            if not h:
                continue
            total += 1
            per_key[(g["id"], h)].append((f, c.get("name") or ""))

    per_group = collections.defaultdict(lambda: [0, 0])
    for g in doc["groups"]:
        per_group[g["id"]][1] = len(g.get("channels", []))
    for (gid, _h), items in per_key.items():
        if len(items) > 1:
            per_group[gid][0] += len(items)
    # LTX 那种「同番号多版本」是合理的：单独列出来，但不算「错封面」
    bad_total = sum(v[0] for k, v in per_group.items() if k != "ltx_nomosaic")
    if "--json" in sys.argv:
        print(json.dumps({
            "version": doc.get("version"),
            "total": total,
            "bad": bad_total,
            "groups": {k: {"bad": v[0], "n": v[1]} for k, v in per_group.items() if v[0]},
        }, ensure_ascii=False, indent=1))
        return 0

    print("封面合计 %d 张；区内「不同片摆同一张图」%d 张（不含同番号多版本）" % (total, bad_total))
    rows = sorted(((v[0], k, v[1]) for k, v in per_group.items() if v[0]), reverse=True)
    for bad, gid, n in rows:
        print("  %-28s %4d / %-4d" % (gid, bad, n))
    return 0


if __name__ == "__main__":
    sys.exit(main())
