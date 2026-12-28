#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""从品牌官网首页 HTML 里抽出 9 个品牌的官方 logo（inline sprite 里的 <symbol>），
各自落成独立 SVG，再渲染成 PNG 进 App 包。

用法：python3 daily/extract_logos.py <html目录> <输出目录>
"""
import os
import re
import subprocess
import sys

# 品牌 → 官网首页 HTML 文件（9 家里随便哪一份都带全集团 9 个 logo 的 sprite）
SRC = "blacked.html"

# 需要抽的品牌（App 里 8 大系列用到的全在）
WANT = [
    "blacked", "blackedraw", "tushy", "tushyraw", "deeper",
    "vixen", "slayed", "milfy", "wifey",
]


def main():
    html_dir, out_dir = sys.argv[1], sys.argv[2]
    raw = open(os.path.join(html_dir, SRC), encoding="utf-8", errors="replace").read()

    # viewBox：从引用处（<svg viewBox="..."><use href="#xxx-logo">）取
    boxes = {}
    for m in re.finditer(r'<svg[^>]*viewBox="([^"]+)"[^>]*>\s*<use href="#([a-z0-9\-]+-logo)"', raw, re.I):
        boxes.setdefault(m.group(2), m.group(1))

    os.makedirs(os.path.join(out_dir, "svg"), exist_ok=True)
    os.makedirs(os.path.join(out_dir, "png"), exist_ok=True)

    made = []
    for key in WANT:
        sid = f"{key}-logo"
        m = re.search(r'<symbol[^>]*id="%s"[^>]*>(.*?)</symbol>' % re.escape(sid), raw, re.S | re.I)
        if not m:
            print("MISS", sid)
            continue
        inner = m.group(1)
        vb = boxes.get(sid)
        if not vb:
            print("NOVB", sid)
            continue
        # 外部引用（渐变/clip）没法自包含的一律报出来，别悄悄生成坏图
        ext = re.findall(r'url\(#([^)]+)\)', inner)
        if ext:
            print("EXTREF", sid, ext[:4])
        svg = ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="%s">%s</svg>' % (vb, inner))
        p = os.path.join(out_dir, "svg", f"logo_{key}.svg")
        open(p, "w", encoding="utf-8").write(svg)
        made.append((key, vb, len(inner), len(svg), ext))
        print("OK", key, "viewBox", vb, "svg", len(svg), "B", ("ext=" + ",".join(ext[:3])) if ext else "")
    return made


if __name__ == "__main__":
    main()
