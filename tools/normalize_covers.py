#!/usr/bin/env python3
"""构建期统一封面规格（1.10.103 / 154）

用户原话：「8大系列和女优区封面也有全是重复 错误 尺寸大小不一的」。

查出来的实据：同一个区里混着 5~9 种尺寸（1280x720 / 640x724 / 499x281 /
480x270 / 450x254），来源杂（官网原图、DMM、截图、旧图）。按各自比例显示，
一行一张的卡片就高矮不一、清晰度不一。

这里在打包前把每个区的封面统一成**一个规格**（按该区多数图的真实比例定），
等比缩放、不拉伸：
  · 比例跟目标差 6% 以内的 → 居中裁切
  · 差得多的（比如竖图塞进横框）→ 完整放进目标框 + 模糊背景补边，不硬切内容

幂等：已经是目标尺寸的直接跳过，重复跑不会二次压缩。
"""
import json, os, sys
from PIL import Image, ImageFilter

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "Resources", "sources.json")
COVER_DIRS = ["covers_a", "covers_cn", "covers_mav"]


def target_for(gid):
    """每个区一个规格（按上一轮量出来的中位比例定）

    **2027-01-01（185）：成人区一律 620×1060（竖 0.585），跟 App 里格子比例一字不差。**
    以前这里是「每区按早晚不同定一档」（日片 720×484、8 大系列 720×814、4K 720×814），
    而 App 里竖版格子写死 0.738 —— 两套规格谁也没对上谁，结果每张卡都被 `framed()`
    拿模糊底补一圈：用户看到的就是「封面变小了 / 两边糊成一片 / 怎么改都不对」。
    现在图与格子同一个比例，`.fit` 下去完全重合，一条模糊边都不该有。
    """
    if gid.startswith("ltx"):     return 620, 1060  # 日片：跟成人区同一规格
    if gid.startswith("vmg_b"):   return 620, 1060  # 8 大系列 竖
    # **216：女优区不再统一成横版 720×405。**
    # 那批封面是 620×1060 的竖版官方写真海报，塞进 1.78 的横框只能走「模糊补边」那条路，
    # 结果就是用户截图里看到的样子：一张竖海报缩在横框中间、两边糊成一片，
    # 海报底下那行发行方烧进去的白色片名也被一起缩成一条看不清的字。
    # 竖版海报就该按竖版显示 —— 这里直接跳过，App 按每张图自己的比例摆。
    if gid.startswith("vmg_a"):   return None
    if gid.startswith("cn_4k"):   return 620, 1060  # 4K 区：跟成人区同一规格
    if gid.startswith("missav"):  return 500, 336   # MissAV：横版，跟横格子 1.488 一致
    return None


def resolve(fn):
    for d in COVER_DIRS:
        p = os.path.join(ROOT, "Resources", d, fn)
        if os.path.exists(p):
            return p
    return None


def fit_crop(im, tw, th, tr):
    w, h = im.size
    r = w / h
    if abs(r - tr) / tr <= 0.06:
        scale = max(tw / w, th / h)
        nw, nh = max(tw, int(w * scale)), max(th, int(h * scale))
        im2 = im.resize((nw, nh), Image.LANCZOS)
        x, y = (nw - tw) // 2, (nh - th) // 2
        return im2.crop((x, y, x + tw, y + th))
    # 比例差太多：完整放进目标框，四周用自身放大模糊补边（不拉伸、不切内容）
    bg = im.resize((tw, th), Image.LANCZOS).filter(ImageFilter.GaussianBlur(18))
    scale = min(tw / w, th / h)
    nw, nh = max(1, int(w * scale)), max(1, int(h * scale))
    bg.paste(im.resize((nw, nh), Image.LANCZOS), ((tw - nw) // 2, (th - nh) // 2))
    return bg


def main():
    if not os.path.exists(SRC):
        print("no sources.json, skip")
        return 0
    data = json.load(open(SRC, encoding="utf-8"))
    done = set()
    changed = skipped = errs = 0
    for g in data.get("groups", []):
        if g.get("section") != "成人A片区":
            continue
        tgt = target_for(g.get("id", ""))
        if not tgt:
            continue
        tw, th = tgt
        for ch in g.get("channels", []):
            c = ch.get("cover") or ""
            if not c.startswith("bundle:"):
                continue
            fn = c[7:]
            if fn in done:
                continue
            done.add(fn)
            p = resolve(fn)
            if not p:
                continue
            try:
                with Image.open(p) as im0:
                    if im0.size == (tw, th):
                        skipped += 1
                        continue
                    im = im0.convert("RGB")
                    out = fit_crop(im, tw, th, tw / th)
                    out.save(p, "JPEG", quality=86, optimize=True, progressive=True)
                    changed += 1
            except Exception as e:
                errs += 1
                if errs <= 5:
                    print("  跳过", fn, type(e).__name__)
    print(f"封面统一完成：改 {changed} / 本来就对 {skipped} / 出错 {errs}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
