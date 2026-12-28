#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""给 8 大系列区（含两个 RAW）下发官方英文 logo（1.10.75 / 126）。

清单里 group 加一个字段：
    "logo": "bundle:logo_blacked.png"

App 见 bundle: 前缀就直接读包里 Resources/logos_series 那张图，不走网络。
daily.py 是原地往 groups 里加条目、不重建数组，所以这个字段加一次就一直留着。

用法：python3 daily/apply_logos.py [--dry]
"""
import json
import os
import sys
import time

ROOT = os.path.dirname(os.path.abspath(__file__))

# 清单里的分区 id → 包内 logo 文件
MAP = {
    "vmg_b_blacked_raw": "logo_blackedraw.png",
    "vmg_b_blacked":     "logo_blacked.png",
    "vmg_b_tushy_raw":   "logo_tushyraw.png",
    "vmg_b_tushy":       "logo_tushy.png",
    "vmg_b_deeper":      "logo_deeper.png",
    "vmg_b_vixen":       "logo_vixen.png",
    "vmg_b_slayed":      "logo_slayed.png",
    "vmg_b_milfy":       "logo_milfy.png",
    "vmg_b_wifey":       "logo_wifey.png",
}


def apply_to(path, dry=False):
    d = json.load(open(path, encoding="utf-8"))
    hit, miss = 0, []
    for g in d["groups"]:
        want = MAP.get(g["id"])
        if not want:
            continue
        if g.get("logo") == "bundle:" + want:
            hit += 1
            continue
        g["logo"] = "bundle:" + want
        hit += 1
    for gid, fn in MAP.items():
        if not any(g["id"] == gid for g in d["groups"]):
            miss.append(gid)
    if hit and not dry:
        d["version"] = int(d.get("version") or 0) + 1
        d["updated"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        json.dump(d, open(path, "w", encoding="utf-8"), ensure_ascii=False, separators=(",", ":"))
    print(f"{os.path.basename(path)}: 系列区 {hit} 个写好 logo"
          f"{'（dry 不落盘）' if dry else ''} version={d.get('version')}"
          + (f" · 清单里没有的区: {miss}" if miss else ""))
    return hit


def main():
    dry = "--dry" in sys.argv
    targets = [
        os.path.join(ROOT, "sources.json"),
        os.path.join(os.path.dirname(ROOT), "Resources", "sources.json"),
    ]
    for p in targets:
        if os.path.exists(p):
            apply_to(p, dry)
        else:
            print("跳过（不存在）", p)


if __name__ == "__main__":
    main()
