#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把一张台标原图做成统一的图标：96×96、白底圆角、内容等比居中（最大 88×80）。

用法：tools_tvlogo.py <原图> <输出.png>
读不出图就返回非 0，交给上层记进「失败」清单，不硬塞一张坏的进去。
"""
import sys

from PIL import Image, ImageDraw, ImageOps

SIZE = 96
PAD = 4
RADIUS = 20


def main():
    src, dst = sys.argv[1], sys.argv[2]
    im = Image.open(src)
    im.load()
    if im.mode in ("RGBA", "LA", "P"):
        im = im.convert("RGBA")
        bg = Image.new("RGBA", im.size, (255, 255, 255, 255))
        bg.alpha_composite(im)
        im = bg
    im = im.convert("RGB")
    im = ImageOps.exif_transpose(im)

    inner = SIZE - PAD * 2
    im.thumbnail((inner, inner), Image.LANCZOS)

    canvas = Image.new("RGB", (SIZE, SIZE), (255, 255, 255))
    canvas.paste(im, ((SIZE - im.width) // 2, (SIZE - im.height) // 2))

    mask = Image.new("L", (SIZE * 4, SIZE * 4), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        [0, 0, SIZE * 4 - 1, SIZE * 4 - 1], radius=RADIUS * 4, fill=255)
    mask = mask.resize((SIZE, SIZE), Image.LANCZOS)

    out = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    out.paste(canvas, (0, 0), mask)
    out.save(dst, "PNG", optimize=True)


if __name__ == "__main__":
    main()
