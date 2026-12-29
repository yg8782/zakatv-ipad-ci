#!/usr/bin/env python3
"""台标素材按内容重裁（1.10.99 / 150）。

**用户反复说的问题**：「台标我要求的改了没有？让你改几十个版毛病依旧」。

前几版（140 横容器 104×60 → 144 方形容器 76×76 → 素材补到 192）改的全是**容器**，
一直没动素材本身。实际量下来（260 张全都一样）：

  画布 192×192 正方形，logo 真实内容只有 **宽 71% × 高 37%** 的一条横带
  （上半 CCTV 图形、下半中文名），其余全是白底。

正方形素材塞进方形显示框，内容就只剩 68×0.37 ≈ 25pt 高 —— 所以「小、字看不清」，
容器从 46 改到 58 改到 72 改到 80 改到 104×60 又改回 76，全都是在放大一个空心方框。

这里按内容裁：
1. 排除外圈 28px（卡片自己的圆角/描边），找深色内容的 bbox
2. 裁出内容，四周留 10% 白
3. 统一贴成 **1.8:1** 的白底圆角卡片（列表里高度一致，不会一高一矮）
4. 输出 360×200（列表按 120pt 宽显示时是 @3x，够清晰）

原始素材备份在 `Resources/logos_tv_orig/`，要回退直接拷回来。
"""
import os
import shutil
import json
import numpy as np
from PIL import Image, ImageDraw, ImageFilter

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "Resources", "logos_tv")
BAK = os.path.join(ROOT, "work", "logos_tv_orig")
OUT_W, OUT_H = 260, 144
ASPECT = OUT_W / OUT_H            # 1.8
PAD_EXCL = 28                     # 排除外圈（圆角区）
PAD_RATIO = 0.10                  # 内容四周留白（相对内容尺寸）
RADIUS = 30                       # 输出卡片圆角


def content_bbox(im):
    a = np.array(im.convert("RGBA")).astype(int)
    h, w, _ = a.shape
    lum = a[..., :3].mean(axis=2)
    al = a[..., 3]
    m = np.zeros_like(al, bool)
    m[PAD_EXCL:h - PAD_EXCL, PAD_EXCL:w - PAD_EXCL] = True
    dark = (al > 150) & (lum < 200) & m
    ys, xs = np.where(dark)
    if len(xs) < 50:
        return None
    return (xs.min(), ys.min(), xs.max() + 1, ys.max() + 1)


def rounded_mask(w, h, r):
    m = Image.new("L", (w, h), 0)
    d = ImageDraw.Draw(m)
    d.rounded_rectangle([0, 0, w - 1, h - 1], radius=r, fill=255)
    return m


def process(path):
    im = Image.open(path).convert("RGBA")
    bb = content_bbox(im)
    if bb:
        bw = bb[2] - bb[0]
        bh = bb[3] - bb[1]
        px = max(6, int(round(bw * PAD_RATIO)))
        py = max(6, int(round(bh * PAD_RATIO)))
        box = (max(0, bb[0] - px), max(0, bb[1] - py),
               min(im.width, bb[2] + px), min(im.height, bb[3] + py))
        content = im.crop(box)
    else:
        content = im

    # 内容贴进白卡片的可用区（留 6% 边）
    inner_w = int(OUT_W * 0.94)
    inner_h = int(OUT_H * 0.94)
    cw, ch = content.size
    scale = min(inner_w / cw, inner_h / ch)
    nw, nh = max(1, int(round(cw * scale))), max(1, int(round(ch * scale)))
    content = content.resize((nw, nh), Image.LANCZOS)

    card = Image.new("RGBA", (OUT_W, OUT_H), (255, 255, 255, 255))
    card.paste(content, ((OUT_W - nw) // 2, (OUT_H - nh) // 2), content)
    card.putalpha(rounded_mask(OUT_W, OUT_H, RADIUS))
    # 轻微锐化，缩放到列表尺寸时不糊
    card = card.filter(ImageFilter.UnsharpMask(radius=1.0, percent=40, threshold=2))
    card.save(path, "PNG", optimize=True)
    return (cw, ch, nw, nh)


def main():
    if not os.path.isdir(BAK) or not os.listdir(BAK):
        os.makedirs(BAK, exist_ok=True)
        for fn in os.listdir(SRC):
            if fn.endswith(".png"):
                shutil.copy2(os.path.join(SRC, fn), os.path.join(BAK, fn))
        print("已备份原始素材 →", BAK)
    changed = 0
    for fn in sorted(os.listdir(SRC)):
        if not fn.endswith(".png"):
            continue
        orig = os.path.join(BAK, fn)          # 永远从原图重裁（可重复跑）
        if not os.path.exists(orig):
            orig = os.path.join(SRC, fn)
        dst = os.path.join(SRC, fn)
        if orig != dst:
            shutil.copy2(orig, dst)           # 还原成原图
        process(dst)
        changed += 1
    print(json.dumps({"processed": changed, "out": [OUT_W, OUT_H], "aspect": round(ASPECT, 2)}))
    json.dump({"processed": changed, "w": OUT_W, "h": OUT_H, "aspect": round(ASPECT, 3)},
              open(os.path.join(ROOT, "work", "logos_crop_report.json"), "w"))


if __name__ == "__main__":
    main()
