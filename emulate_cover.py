#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""模拟真机封面加载：完全照 CoverThumb.init 的逻辑走一遍。

App 里的逻辑（Sources/App.swift · CoverThumb）：
  url 以 "bundle:" 开头 → 取文件名 → 拆成 base + ext →
  依次在 Bundle 的 covers_a / covers_cn 子目录里找 base.ext →
  找到就直接 UIImage(contentsOfFile:) 同步显示（不走网络），找不到才退回 AsyncImage。

这里用同一套规则在解开的 .app 里跑一遍，任何一个引用没命中，就说明真机上那部片会去等网络。
"""
import json
import os
import sys

APP = sys.argv[1]
sp = os.path.join(APP, "sources.json")
d = json.load(open(sp, encoding="utf-8"))

dirs = ["covers_a", "covers_cn"]


def resolve(fn):
    base, ext = os.path.splitext(fn)
    ext = ext.lstrip(".")
    for sub in dirs:
        p = os.path.join(APP, sub, base + ("." + ext if ext else ""))
        if os.path.isfile(p) and os.path.getsize(p) > 0:
            return p
    return None


total = local = remote = 0
miss = []
seen = set()
for g in d.get("groups", []):
    for it in g.get("channels", []):
        c = it.get("cover") or ""
        total += 1
        if not c.startswith("bundle:"):
            remote += 1
            continue
        fn = c[len("bundle:"):]
        if fn in seen:
            local += 1
            continue
        p = resolve(fn)
        if p:
            seen.add(fn)
            local += 1
        else:
            remote += 1
            miss.append((g.get("name"), it.get("name"), fn))

print(f"清单 v{d.get('version')} · 条目 {total}")
print(f"  包内直读（秒出，不走网络）：{local}")
print(f"  退回网络加载：{remote}")
if miss:
    print("  未命中前 8 条：")
    for m in miss[:8]:
        print("   ", m)
print("EMU_OK" if not miss else "EMU_PARTIAL")
