#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把包内台标文件名对齐成清单里写的那个名字（1.10.86 / 137）。

为什么要有这一步
----------------
清单里直播台的台标写的是 `bundle:tv_tw_ctv.png` / `bundle:tv-uni-cctv1.png` /
`bundle:tv-ln-weishi.png`；而 Resources/logos_tv 里的文件是另一套写法
（`tw_ctv.png` / `tv-uni-cctv1.png` / `ln-weishi.png`）。两边靠 App 里的
「去 tv_ 前缀 + 只留字母数字」兜底去对 —— 这条兜底只要有一处没对上，
真机上就整行回落成色块（用户看到的「台标还是老样子」就是这么来的）。

这里改成**构建前把名字对齐**：清单要什么名，包里就有一模一样的一份。
App 端第一层精确查找直接命中，一行兜底逻辑都不用跑。

输入：Resources/sources.json（包内清单）+ 可选一份线上清单（--live <path/url>）
输出：Resources/logos_tv/ 下补齐清单要求的所有文件名；打印补齐/缺失统计。
"""
import json
import os
import shutil
import sys
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
TV_DIR = os.path.join(ROOT, "Resources", "logos_tv")
SERIES_DIR = os.path.join(ROOT, "Resources", "logos_series")


def loose(s):
    """跟 App 里 looseKey 同一套规则：小写、去 tv_/tv- 前缀、只留字母数字。"""
    t = s.lower()
    if t.startswith("tv_") or t.startswith("tv-"):
        t = t[3:]
    return "".join(ch for ch in t if ch.isalnum())


def load_playlists():
    out = []
    p = os.path.join(ROOT, "Resources", "sources.json")
    if os.path.exists(p):
        with open(p, encoding="utf-8") as f:
            out.append(json.load(f))
    for a in sys.argv[1:]:
        if a == "--live":
            continue
        try:
            if a.startswith("http"):
                raw = urllib.request.urlopen(a, timeout=60).read().decode("utf-8", "replace")
                out.append(json.loads(raw))
            elif os.path.exists(a):
                with open(a, encoding="utf-8") as f:
                    out.append(json.load(f))
        except Exception as e:
            print("读另一份清单失败", a, e)
    return out


def wants(doc, key):
    """收集一份清单里所有 bundle: 名字（key='logo' 或 'cover'）。"""
    need = set()
    gs = doc.get("groups") or []
    if isinstance(gs, dict):
        gs = list(gs.values())
    for g in gs:
        if isinstance(g, dict) and key == "group":
            lg = g.get("logo")
            if lg and lg.startswith("bundle:"):
                need.add(lg.split(":", 1)[1])
            continue
        for c in (g.get("channels") or []):
            lg = c.get(key)
            if lg and lg.startswith("bundle:"):
                need.add(lg.split(":", 1)[1])
    return need


def align(dirpath, need, exts=(".png",)):
    files = sorted(f for f in os.listdir(dirpath) if f.lower().endswith(exts))
    by_loose = {}
    for f in files:
        by_loose.setdefault(loose(os.path.splitext(f)[0]), f)
    have = set(files)
    added, missing = [], []
    for fn in sorted(need):
        if fn in have:
            continue
        src = by_loose.get(loose(os.path.splitext(fn)[0]))
        if not src:
            missing.append(fn)
            continue
        shutil.copyfile(os.path.join(dirpath, src), os.path.join(dirpath, fn))
        have.add(fn)
        added.append((fn, src))
    return have, added, missing


def main():
    docs = load_playlists()
    if not docs:
        print("没有可读的清单")
        return 1
    tv_need, series_need = set(), set()
    for d in docs:
        tv_need |= wants(d, "logo")
        series_need |= wants(d, "group")
    # 系列 logo 在 Resources/logos_series，直播台标在 Resources/logos_tv。
    # 两份清单里的 logo 字段是混在一起的，按目录里的文件名分流。
    series_files = {f for f in os.listdir(SERIES_DIR) if f.lower().endswith(".png")} if os.path.isdir(SERIES_DIR) else set()
    tv_only = {n for n in tv_need if n not in series_files}
    series_only = {n for n in tv_need if n in series_files} | series_need

    have_tv, add_tv, miss_tv = align(TV_DIR, tv_only)
    have_s, add_s, miss_s = align(SERIES_DIR, series_only) if os.path.isdir(SERIES_DIR) else (set(), [], [])

    print("清单要的台标 %d 个 · 包内 %d 个 · 本次补齐 %d" % (len(tv_only), len(have_tv), len(add_tv)))
    for fn, src in add_tv[:10]:
        print("   + %s  ←  %s" % (fn, src))
    if len(add_tv) > 10:
        print("   … 另外 %d 个" % (len(add_tv) - 10))
    if miss_tv:
        print("   对不上的 %d 个：%s" % (len(miss_tv), ", ".join(sorted(miss_tv)[:12])))
    print("系列 logo：要 %d · 有 %d · 补 %d · 缺 %d" % (len(series_only), len(have_s), len(add_s), len(miss_s)))

    total_missing = len(miss_tv) + len(miss_s)
    print("ALIGN_OK" if total_missing == 0 else "ALIGN_MISS %d" % total_missing)
    return 0 if total_missing == 0 else 2


if __name__ == "__main__":
    sys.exit(main())
