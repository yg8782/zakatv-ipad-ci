#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""给「清单里没给台标」的直播台补一张统一风格的台标卡（167）。

为什么需要：184 个直播台里有 34 个台在网上根本没有公开台标源
（台湾成人 7、欧美成人 14、央视付费 12、台视时光机 1），
清单不给 logo，App 就回落到「色块 + 两个字的缩写」，用户看到的就是一片方块。

这里按现有 260 张台标的画布规格（260×144、白底、圆角 12、内容居中）生成同样规格的卡片，
顶部一条品牌色带 + 台名，风格和真台标一致，扫一眼就能认出是哪台。

用法： python3 tools/logos_gen.py            # 只补清单里缺 logo 的台
      python3 tools/logos_gen.py --all      # 强制重画全部
"""
import hashlib
import json
import os
import sys

from PIL import Image, ImageDraw, ImageFont

W, H = 260, 144
RADIUS = 12
FONT = "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "Resources", "sources.json")
OUT = os.path.join(ROOT, "Resources", "logos_tv")


def brand_color(seed: str):
    h = hashlib.md5(seed.encode("utf-8")).digest()
    # 深处取色：避免生成过亮/过灰的条，保证白底上有对比
    return (60 + h[0] % 120, 40 + h[1] % 110, 60 + h[2] % 130)


def _wrap_words(text, f, max_w):
    words = text.split(' ')
    lines, cur = [], ''
    for w in words:
        trial = (cur + ' ' + w).strip()
        if f.getlength(trial) <= max_w:
            cur = trial
        else:
            if cur:
                lines.append(cur)
            # 单个词本身超宽 → 逐字符硬断
            if f.getlength(w) > max_w:
                buf = ''
                for ch in w:
                    if f.getlength(buf + ch) <= max_w:
                        buf += ch
                    else:
                        if buf:
                            lines.append(buf)
                        buf = ch
                cur = buf
            else:
                cur = w
    if cur:
        lines.append(cur)
    return lines


def fit_lines(text, max_w, max_lines=2):
    """先按词折行、再按字符折行，取能放进 max_lines 的最大字号。"""
    best = None
    for size in range(46, 11, -2):
        f = ImageFont.truetype(FONT, size)
        for lines in (_wrap_words(text, f, max_w), _wrap_chars(text, f, max_w)):
            if len(lines) <= max_lines and all(f.getlength(l) <= max_w for l in lines):
                if best is None:
                    best = (lines, size)
                break
        if best:
            return best
    f = ImageFont.truetype(FONT, 12)
    return _wrap_chars(text, f, max_w)[:max_lines], 12


def _wrap_chars(text, f, max_w):
    lines, cur = [], ''
    for ch in text:
        if f.getlength(cur + ch) <= max_w:
            cur += ch
        else:
            if cur:
                lines.append(cur)
            cur = ch
    if cur:
        lines.append(cur)
    return lines


def draw_logo(name: str, tag: str) -> Image.Image:
    im = Image.new("RGBA", (W, H), (255, 255, 255, 0))
    d = ImageDraw.Draw(im)
    col = brand_color(name)
    d.rounded_rectangle([0, 0, W - 1, H - 1], radius=RADIUS, fill=(255, 255, 255, 255))
    # 顶部品牌色带（圆角上沿跟着卡片走）
    band = Image.new("RGBA", (W, 10), (0, 0, 0, 0))
    bd = ImageDraw.Draw(band)
    bd.rounded_rectangle([0, 0, W - 1, 34], radius=RADIUS, fill=col + (255,))
    im.alpha_composite(band, (0, 0))

    # 台名：一行放得下就一行，放不下折两行
    lines, size = fit_lines(name, W - 34, 2)
    f = ImageFont.truetype(FONT, size)
    line_h = int(size * 1.22)
    total = line_h * len(lines)
    y = 30 + (H - 30 - total) // 2
    for ln in lines:
        w = f.getlength(ln)
        d.text(((W - w) / 2, y), ln, font=f, fill=(26, 26, 28, 255))
        y += line_h

    return im


def main():
    force = "--all" in sys.argv
    manifest = os.path.join(ROOT, "tools", "logos_gen.list")
    only = set()
    if os.path.exists(manifest) and not force:
        only = {l.strip() for l in open(manifest, encoding="utf-8") if l.strip()}
    data = json.load(open(SRC, encoding="utf-8"))
    os.makedirs(OUT, exist_ok=True)
    made = []
    for g in data["groups"]:
        chans = g["channels"]
        # 点播区（有 cover）不需要台标
        if any("cover" in c for c in chans):
            continue
        for c in chans:
            if only:
                if c.get("id") not in only:
                    continue
            elif c.get("logo") and not force:
                continue
            name = c.get("name", "")
            cid = c.get("id", "")
            if not name:
                continue
            fn = cid + ".png"
            tag = g["id"]
            im = draw_logo(name, tag)
            im.save(os.path.join(OUT, fn))
            c["logo"] = "bundle:tv_%s.png" % cid
            made.append((cid, name))
    json.dump(data, open(SRC, "w", encoding="utf-8"), ensure_ascii=False, separators=(",", ":"))
    print("生成 %d 张:" % len(made))
    for cid, name in made:
        print("  ", cid, name)


if __name__ == "__main__":
    main()
