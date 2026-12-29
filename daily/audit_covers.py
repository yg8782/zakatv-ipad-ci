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

    by_hash = collections.defaultdict(list)
    total = 0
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
            by_hash[h].append((g["id"], f, c.get("name") or ""))

    per_group = collections.defaultdict(lambda: [0, 0])
    for h, items in by_hash.items():
        if len(items) < 2:
            continue
        names = {i[1] for i in items}
        if len(names) < 2:      # 同一张图的两个文件名不算「不同片摆同一张脸」
            continue
        for gid, f, _n in items:
            per_group[gid][0] += 1
    for g in doc["groups"]:
        per_group[g["id"]][1] = len(g.get("channels", []))

    bad_total = sum(v[0] for v in per_group.values())
    if "--json" in sys.argv:
        print(json.dumps({
            "version": doc.get("version"),
            "total": total,
            "bad": bad_total,
            "groups": {k: {"bad": v[0], "n": v[1]} for k, v in per_group.items() if v[0]},
        }, ensure_ascii=False, indent=1))
        return 0

    print("封面合计 %d 张，其中「同一张图被多部共用」%d 张" % (total, bad_total))
    rows = sorted(((v[0], k, v[1]) for k, v in per_group.items() if v[0]), reverse=True)
    for bad, gid, n in rows:
        print("  %-28s %4d / %-4d" % (gid, bad, n))
    return 0


if __name__ == "__main__":
    sys.exit(main())
