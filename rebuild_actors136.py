#!/usr/bin/env python3
"""136：女优海报重制到官网原尺寸（620×1060），名字用矢量字重新烧。

为什么不用官网原图：官网模特墙今天对直取一律 403（连无签名路径也挡），
包里那张 300×513 是当初从 620×1060 缩下来的，是全份资料里最清楚的底。
做法：底图 Lanczos 2.07× 放大 + 轻度锐化 → 到 620×1060；
      底部名字带按原带位置重建（先纵向拉伸覆盖旧字，再叠渐变压暗），
      名字用 DejaVu Sans Bold 以 620 画布的字号重新写一遍 —— 照片是插值的，
      但名字是矢量重绘，放大到 190pt 显示仍然锐利。
"""
import glob
import os
import json
from PIL import Image, ImageDraw, ImageFont, ImageFilter

W, H = 620, 1060
# 原图 300×513 上名字带从 y≈432 起（84.2%），照这个比例落到新画布
BAND_TOP = int(H * 0.835)
BAND_H = H - BAND_TOP

FONTS = [
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf",
]


def font(size):
    for p in FONTS:
        if os.path.exists(p):
            return ImageFont.truetype(p, size)
    raise SystemExit("没找到可用字体")


def fit_font(draw, text, max_w, start, floor=40):
    size = start
    while size > floor:
        f = font(size)
        w = draw.textbbox((0, 0), text, font=f)[2]
        if w <= max_w:
            return f
        size -= 2
    return font(floor)


def rebuild(src, dst, name):
    im = Image.open(src).convert("RGB").resize((W, H), Image.LANCZOS)
    im = im.filter(ImageFilter.UnsharpMask(radius=2.2, percent=62, threshold=2))

    # 1) 名字带：把带顶部往上 6px 那一行纵向拉满整条带，覆盖旧字（不残留重影）
    strip = im.crop((0, BAND_TOP - 6, W, BAND_TOP - 1)).resize((W, BAND_H), Image.LANCZOS)
    strip = strip.filter(ImageFilter.GaussianBlur(6))
    im.paste(strip, (0, BAND_TOP))

    # 2) 叠一层从浅到深的渐变，压暗的同时保留一点照片质感
    shade = Image.new("L", (1, BAND_H))
    for i in range(BAND_H):
        t = i / max(1, BAND_H - 1)
        shade.putpixel((0, i), int(90 + 118 * t))
    shade = shade.resize((W, BAND_H))
    dark = Image.new("RGB", (W, BAND_H), (9, 7, 12))
    im.paste(Image.composite(dark, im.crop((0, BAND_TOP, W, H)), shade), (0, BAND_TOP))

    # 3) 名字：字号按名字长度自适应，居中，底下垫一层阴影
    d = ImageDraw.Draw(im)
    f = fit_font(d, name, W - 72, 76)
    bb = d.textbbox((0, 0), name, font=f)
    tw, th = bb[2] - bb[0], bb[3] - bb[1]
    x = (W - tw) / 2 - bb[0]
    y = BAND_TOP + (BAND_H - th) / 2 - bb[1] - 8
    d.text((x + 2, y + 3), name, font=f, fill=(0, 0, 0))
    d.text((x, y), name, font=f, fill=(245, 243, 248))
    im.save(dst, "JPEG", quality=90, optimize=True, progressive=True)
    return im.size, f.size


def main():
    groups = json.load(open("Resources/sources.json"))["groups"]
    names = {g["image"].split("bundle:")[-1]: g["name"]
             for g in groups if g["id"].startswith("vmg_a_") and g.get("image")}
    for fn, name in sorted(names.items()):
        src = os.path.join("bak-actors-135", fn)
        if not os.path.exists(src):
            print("缺底图", fn)
            continue
        dst = os.path.join("Resources/actors_a", fn)
        size, fsz = rebuild(src, dst, name)
        print("%-28s -> %s %s 字号%d %.0fKB" % (
            name, size, "620x1060", fsz, os.path.getsize(dst) / 1024))


if __name__ == "__main__":
    main()
