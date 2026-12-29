#!/usr/bin/env python3
"""把 DMM 抓回来的官方封面压成包内规格，覆盖 Resources/covers_mav/。

口径：
- 只覆盖**抓到了 DMM 原图**的那些（work/dmm_covers/<id>.jpg），没抓到的片保留原图
  （素人/无码専用厂牌 DMM 不上架，那批只能走片子自己的画面，见 150 的抽帧那条）。
- 输出 520 宽（原来包内是 400×268，DMM 原图 800×538）。上一版用户要「封面尽量大且清晰」，
  520 比 400 宽 30%，单张约 45KB；640 宽会到 70KB，2400 张就是 +90MB 包体，不划算。
- 保持横版比例，不裁不补，显示端按图自身宽高摆框（148 那条）。
"""
import os, sys, json
from PIL import Image, ImageFilter

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "work", "dmm_covers")
DST = os.path.join(ROOT, "Resources", "covers_mav")
W = 500
Q = 80
MIN_IN = 20000


def main():
    applied = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    if not applied:
        pass
    names = sorted(os.listdir(SRC))
    done = skip = fail = 0
    before = after = 0
    for fn in names:
        if not fn.endswith(".jpg"):
            continue
        p = os.path.join(SRC, fn)
        if os.path.getsize(p) < MIN_IN:
            skip += 1
            continue
        dst = os.path.join(DST, fn)
        if not os.path.exists(dst):
            skip += 1
            continue
        before += os.path.getsize(dst)
        try:
            im = Image.open(p).convert("RGB")
        except Exception:
            fail += 1
            continue
        w, h = im.size
        if w <= 0 or h <= 0:
            fail += 1
            continue
        nh = max(1, round(h * W / w))
        im = im.resize((W, nh), Image.LANCZOS)
        # 轻微锐化：DMM 原图本身干净，重采样后锐一点，缩到卡片上更利索
        im = im.filter(ImageFilter.UnsharpMask(radius=1.1, percent=45, threshold=2))
        tmp = dst + ".tmp"
        im.save(tmp, "JPEG", quality=int(Q), optimize=True, progressive=True)
        os.replace(tmp, dst)
        after += os.path.getsize(dst)
        done += 1
    print(json.dumps({
        "covers_dir_files": len([f for f in names if f.endswith('.jpg')]),
        "replaced": done, "skipped": skip, "failed": fail,
        "bytes_before": before, "bytes_after": after,
    }, ensure_ascii=False))
    # 记一份清单，核验脚本要用
    json.dump({"replaced": done, "w": W, "q": Q},
              open(os.path.join(ROOT, "work", "covers_swap_report.json"), "w"), ensure_ascii=False)


if __name__ == "__main__":
    main()
