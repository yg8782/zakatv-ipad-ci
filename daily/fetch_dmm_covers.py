#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""按番号从 DMM 官网补日片封面（竖版海报 → 合成横版卡片），补完写回清单。

用户的要求（原话）：
  「能不能把 DMM 官网的日片封面全内置到本地，这样以后再加入新片封面就不用再补」

不可能预装全站（DMM 几十万部、几百 GB，而且新片还没出）。可行的是「按番号自动补」：
新片进清单那一步顺手去 DMM 取一次海报，取到就内置进包 —— 以后不用人喊。

实测（LTX 区抽 40 个番号）：走 mono/movie/adult 路径真图命中 29/40（约 73%），
digital/video 那条路径一律回占位图（19378 字节），必须排除。
DLDSS / START 这类厂牌在 DMM 上没有 mono 老路径，漏掉的交给磁力站/115 缩略图。

用法：
  python3 daily/fetch_dmm_covers.py            # 补所有缺封面的条目
  python3 daily/fetch_dmm_covers.py --limit 30 # 只试 30 条
  python3 daily/fetch_dmm_covers.py --dry-run  # 只报能不能取到，不下载不改清单
"""
import io
import json
import os
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

from PIL import Image, ImageEnhance, ImageFilter

UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
COVERS = "Resources/covers_a"
LIST = "daily/sources.json"
W, H = 800, 538          # 卡片横版尺寸（跟现有 LTX 封面一致）
PLACEHOLDER = 19378      # DMM 的占位图大小，别当真图


def parse_code(name):
    """从条目名里抠番号：ssis-992 / jur00811 / ADN-712七海蒂娜 → (前缀, 数字)"""
    s = (name or "").lower()
    m = re.match(r"[\[\( ]*([a-z]{2,6})[-_ ]?(\d{2,6})", s)
    if not m:
        return None
    return m.group(1), m.group(2)


def fetch_poster(pre, num, cache_dir="/tmp/dmm_cache"):
    os.makedirs(cache_dir, exist_ok=True)
    for digits in dict.fromkeys([num.lstrip("0") or num, num.zfill(3), num.zfill(5)]):
        code = pre + digits
        path = os.path.join(cache_dir, code + ".jpg")
        if os.path.exists(path) and os.path.getsize(path) > 40000:
            return code, path
        url = "https://pics.dmm.co.jp/mono/movie/adult/%s/%spl.jpg" % (code, code)
        r = subprocess.run(
            ["curl", "-sL", "-o", path, "-w", "%{http_code} %{size_download}",
             "--max-time", "20", "-A", UA, "-H", "Referer: https://www.dmm.co.jp/", url],
            capture_output=True, text=True)
        try:
            _, size = r.stdout.split()
            size = int(size)
        except Exception:
            size = 0
        if size > 40000 and size != PLACEHOLDER:
            return code, path
    return None, None


def to_landscape(path, out):
    """竖版海报 → 800×538 横版卡片：背景铺满+高斯模糊压暗，人物完整居中，不裁。"""
    im = Image.open(path).convert("RGB")
    scale = max(W / im.width, H / im.height)
    bg = im.resize((max(1, int(im.width * scale)), max(1, int(im.height * scale))), Image.LANCZOS)
    x, y = (bg.width - W) // 2, (bg.height - H) // 2
    bg = bg.crop((x, y, x + W, y + H)).filter(ImageFilter.GaussianBlur(18))
    bg = ImageEnhance.Brightness(bg).enhance(0.55)
    fh = H
    fw = round(im.width * fh / im.height)
    bg.paste(im.resize((fw, fh), Image.LANCZOS), ((W - fw) // 2, 0))
    bg.save(out, "JPEG", quality=88, optimize=True, progressive=True)
    return os.path.getsize(out)


def main():
    args = sys.argv[1:]
    dry = "--dry-run" in args
    limit = None
    if "--limit" in args:
        limit = int(args[args.index("--limit") + 1])

    os.makedirs(COVERS, exist_ok=True)
    have = set()
    for dd in ("covers_a", "covers_cn", "covers_mav"):
        if os.path.isdir("Resources/" + dd):
            have |= set(os.listdir("Resources/" + dd))
    d = json.load(open(LIST, encoding="utf-8"))

    todo = []
    for g in d["groups"]:
        # 只处理点播区（日片/系列/女优/MissAV）；直播台本来就没有封面，别拿台名去 DMM 乱查
        if not g["id"].startswith(("ltx", "vmg", "mav", "adult26", "cn_")):
            continue
        for c in g["channels"]:
            cv = c.get("cover") or ""
            if cv.startswith("bundle:") and cv.split("bundle:", 1)[1] in have:
                continue
            if cv.startswith("http"):
                continue          # 有远程封面，先不动
            code = parse_code(c.get("name"))
            if code:
                todo.append((g["id"], c, code))
    if limit:
        todo = todo[:limit]
    print("缺封面待补", len(todo), "条（执行：%s）" % ("dry-run" if dry else "下载并写回"))

    def work(item):
        gid, c, (pre, num) = item
        code, path = fetch_poster(pre, num)
        if not code:
            return (item, None)
        return (item, (code, path))

    got = 0
    with ThreadPoolExecutor(max_workers=4) as ex:
        for item, res in ex.map(work, todo):
            gid, c, _ = item
            if not res:
                continue
            code, path = res
            fn = "ltx_%s.jpg" % code if gid.startswith("ltx") else "dmm_%s.jpg" % code
            out = os.path.join(COVERS, fn)
            if not dry:
                if fn not in have:
                    to_landscape(path, out)
                    have.add(fn)
                c["cover"] = "bundle:" + fn
            got += 1
            print("  补上", gid, c["name"][:34], "->", fn)

    print("命中 %d / %d" % (got, len(todo)))
    if dry:
        return
    if got:
        d["version"] = int(d.get("version") or 0) + 1
        json.dump(d, open(LIST, "w", encoding="utf-8"), ensure_ascii=False, separators=(",", ":"))
        print("清单写回 v%s" % d["version"])


if __name__ == "__main__":
    main()
