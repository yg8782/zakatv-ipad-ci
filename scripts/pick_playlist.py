#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""构建前挑清单：Resources/sources.json、daily/sources.json、线上站 三份里取版本最高的那份。

线上站是手工发的，daily/sources.json 是每日流水线写的，两边版本会差开。
哪份版本高用哪份，选中的拷成 Resources/sources.json（打包用）。
"""
import json
import os
import shutil
import sys

cands = ["Resources/sources.json", "daily/sources.json", "/tmp/src_remote.json"]
best, bestv = None, -1
for p in cands:
    if not os.path.exists(p) or os.path.getsize(p) < 5000:
        print("没有/太小，跳过:", p)
        continue
    try:
        d = json.load(open(p, encoding="utf-8"))
    except Exception as e:
        print("解析失败，跳过:", p, e)
        continue
    v = int(d.get("version") or 0)
    n = sum(len(g.get("channels", [])) for g in d.get("groups", []))
    print("候选 %s v%d · %d 区 / %d 台" % (p, v, len(d.get("groups", [])), n))
    if v > bestv:
        best, bestv = p, v
if not best:
    sys.exit("没有任何可用的清单")
if os.path.abspath(best) != os.path.abspath("Resources/sources.json"):
    shutil.copy(best, "Resources/sources.json")
print("选用 %s v%d → Resources/sources.json" % (best, bestv))
