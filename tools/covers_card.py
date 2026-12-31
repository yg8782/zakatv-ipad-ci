#!/usr/bin/env python3
"""把「从视频里截的裸图」做成成品封面卡（1.10.129 / 181）。

用户从 178 抱怨到现在的那句：「封面你就给补上得了为什么等 app 自动补？」
以及「成人A片区封面问题依旧是一点也没改」。

实测这批到底是什么（用识图工具看过原图）：
  `off_*.jpg` 1020 张全部是 **499×281 / 640×360 的视频截帧** ——
  画面是正片中间那一帧，没有片名、没有厂牌、没有日期，缩成卡片就是一张裸截图。
  而 `ag_*.jpg` 那 778 张是「官方场景图 + 片名/厂牌/日期叠字」的成品卡，用户认这一种。

为什么不能全换成官方竖版海报：
  VMG 系（Vixen / Blacked / Tushy / Deeper / Milfy / Wifey / Slayed / BlackedRaw /
  TushyRaw）和 OnlyFans 那批，**官方本来就不发竖版发行海报** —— 它们只在自家站内放
  横版场景图，而且那些站（vixen.com / milfy.com）整站被 Cloudflare 挡，构建机取不到。
  所以这 1020 张能拿到的「真图」只有它们自己的场景画面。

这里做的事：把裸截图升级成和 `ag_` 同一个样式的成品卡 ——
  · 620×1060 竖版（跟 A 区现有卡同规格）
  · 原图完整放进画面中央，不裁内容
  · 同图放大模糊 + 压暗铺底，补满上下
  · 顶部厂牌小标、底部片名两行白字 + 日期
  · 4K 条目右上角挂标

输出 `Resources/covers_a/card_<hash>.jpg`，并就地改清单里的 `cover` 引用。
幂等：已经指向 card_ 的条目跳过（重复跑不会二次压缩）。
"""
import hashlib
import json
import os
import re
import sys
from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
COVERS = os.path.join(ROOT, "Resources", "covers_a")
SOURCES = os.path.join(ROOT, "Resources", "sources.json")

W, H = 620, 1060   # 跟 A 区现有 ag_ 卡同规格（真机里主流就是 620×1060，不能一区两种高矮）
FONT_BOLD = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"
FONT_REG = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"

# 这些前缀是「裸截图」，都要做卡。frame_/fill_/tx_ 同理（历史遗留命名）。
RAW_PREFIX = ("off_", "frame_", "fill_", "tx_")

# 厂牌名统一写法（只影响卡面显示）
BRAND_FIX = {
    "blackedraw": "BLACKED RAW",
    "blacked": "BLACKED",
    "tushyraw": "TUSHY RAW",
    "tushy": "TUSHY",
    "vixen": "VIXEN",
    "deeper": "DEEPER",
    "milfy": "MILFY",
    "wifey": "WIFEY",
    "slayed": "SLAYED",
    "onlyfans": "ONLYFANS",
    "brazzersexxtra": "BRAZZERS",
    "milfed": "MILFED",
    "milfty": "MILFTY",
    "elegantangel": "ELEGANT ANGEL",
}


def parse_title(name: str):
    """片名 → (厂牌, 日期, 正文)。清单里的命名格式是 '厂牌 YY MM DD 演员 标题'。"""
    s = name.strip()
    brand = ""
    date = ""
    m = re.match(r"^(\S+)\s+(\d{2})\s+(\d{2})\s+(\d{2})\s+(.*)$", s)
    if m:
        brand = m.group(1)
        date = f"20{m.group(2)}-{m.group(3)}-{m.group(4)}"
        s = m.group(5)
    else:
        m2 = re.match(r"^(\S+)\s+(.*)$", s)
        if m2 and m2.group(1).lower() in BRAND_FIX:
            brand = m2.group(1)
            s = m2.group(2)
    s = re.sub(r"\s+", " ", s).strip(" -_")
    return brand, date, s


def wrap(draw, text, font, max_w, max_lines=2):
    words = text.split()
    lines, cur = [], ""
    for w in words:
        t = (cur + " " + w).strip()
        if draw.textlength(t, font=font) <= max_w:
            cur = t
        else:
            if cur:
                lines.append(cur)
            cur = w
            if len(lines) == max_lines:
                break
    if cur and len(lines) < max_lines:
        lines.append(cur)
    if not lines:
        return []
    # 最后一行放不下就截断加省略号
    while draw.textlength(lines[-1], font=font) > max_w and len(lines[-1]) > 3:
        lines[-1] = lines[-1][:-2]
    if len(lines) == max_lines:
        joined = " ".join(lines)
        if len(joined) < len(text) and not joined.endswith("…"):
            lines[-1] = lines[-1][:-1] + "…"
    return lines


def size_for(gid: str):
    """A 区按现有 ag_ 卡的 620×1060；8 大系列区按 normalize_covers.py 给 vmg_b 定的 720×814。
    尺寸跟该区目标不一致的话，构建期那张统一脚本会拿「模糊补边」硬塞，卡片会被糊一圈。"""
    if gid.startswith("vmg_b"):
        return 720, 814
    return 620, 1060


def build(src: Image.Image, title: str, is4k: bool, W: int = W, H: int = H) -> Image.Image:
    src = src.convert("RGB")
    canvas = Image.new("RGB", (W, H), (12, 12, 14))

    # ① 底：同图放大铺满 + 模糊 + 压暗
    scale = max(W / src.width, H / src.height)
    back = src.resize((max(1, int(src.width * scale)), max(1, int(src.height * scale))),
                      Image.LANCZOS)
    bx = (back.width - W) // 2
    by = (back.height - H) // 2
    back = back.crop((bx, by, bx + W, by + H)).filter(ImageFilter.GaussianBlur(26))
    canvas.paste(back, (0, 0))
    canvas = Image.blend(canvas, Image.new("RGB", (W, H), (6, 6, 8)), 0.45)

    # ② 主图：完整放进画面，不裁内容（宽 620，居中偏上）
    scale = W / src.width
    fw, fh = W, max(1, int(src.height * scale))
    if fh > int(H * 0.58):                      # 太高的图按高度收
        scale = int(H * 0.58) / src.height
        fw, fh = max(1, int(src.width * scale)), int(H * 0.58)
    fg = src.resize((fw, fh), Image.LANCZOS)
    fx = (W - fw) // 2
    fy = int((H * 0.40) - fh / 2)
    fy = max(0, min(fy, H - fh))
    canvas.paste(fg, (fx, fy))

    # ③ 底部渐变（让白字压得住）
    grad = Image.new("L", (1, H), 0)
    for y in range(H):
        t = max(0.0, (y - H * 0.40) / (H * 0.60))
        grad.putpixel((0, y), int(min(1.0, t * 1.25) * 235))
    grad = grad.resize((W, H))
    canvas.paste(Image.new("RGB", (W, H), (0, 0, 0)), (0, 0), grad)

    draw = ImageDraw.Draw(canvas)
    brand, date, body = parse_title(title)

    # ④ 顶部厂牌条
    if brand:
        bf = ImageFont.truetype(FONT_BOLD, max(24, int(H * 0.031)))
        label = BRAND_FIX.get(brand.lower(), brand.upper())
        bar = max(44, int(H * 0.052))
        draw.rectangle([0, 0, W, bar], fill=(0, 0, 0))
        draw.rectangle([0, bar, W, bar + 3], fill=(214, 172, 74))
        draw.text((20, int(bar * 0.22)), label, font=bf, fill=(238, 205, 120))

    # ⑤ 4K 标
    if is4k:
        kf = ImageFont.truetype(FONT_BOLD, 22)
        tw = draw.textlength("4K", font=kf)
        kb = max(58, int(H * 0.062))
        draw.rounded_rectangle([W - tw - 34, kb, W - 14, kb + 38], radius=6, fill=(196, 30, 42))
        draw.text((W - tw - 24, kb + 6), "4K", font=kf, fill=(255, 255, 255))

    # ⑥ 片名 + 日期
    tf = ImageFont.truetype(FONT_BOLD, 34)
    lines = wrap(draw, body or title, tf, W - 60, max_lines=2)
    y = H - 34 - 26 - 8 - len(lines) * 44
    for ln in lines:
        draw.text((30, y), ln, font=tf, fill=(255, 255, 255))
        y += 44
    if date:
        df = ImageFont.truetype(FONT_REG, 24)
        draw.text((30, y + 4), date, font=df, fill=(176, 176, 184))
    return canvas


def main():
    apply = "--apply" in sys.argv
    limit = None
    for a in sys.argv:
        if a.startswith("--limit="):
            limit = int(a.split("=")[1])

    data = json.load(open(SOURCES))
    jobs = []
    for g in data["groups"]:
        for ch in g.get("channels", []):
            c = ch.get("cover") or ""
            if not c.startswith("bundle:"):
                continue
            fn = c[len("bundle:"):]
            if not fn.startswith(RAW_PREFIX):
                continue
            if not os.path.exists(os.path.join(COVERS, fn)):
                continue
            jobs.append((ch, fn, g.get("id", "")))
    if limit:
        jobs = jobs[:limit]
    print(f"要做卡：{len(jobs)} 张")

    done = skip = fail = 0
    for i, (ch, fn, gid) in enumerate(jobs, 1):
        src_path = os.path.join(COVERS, fn)
        h = hashlib.md5((ch.get("id", "") + fn).encode()).hexdigest()[:16]
        out_name = f"card_{h}.jpg"
        out_path = os.path.join(COVERS, out_name)
        try:
            if os.path.exists(out_path):
                skip += 1
            else:
                im = Image.open(src_path)
                cw, chh = size_for(gid)
                card = build(im, ch.get("name", ""), ch.get("k4") is True
                             or "4K" in (ch.get("name") or "").upper()
                             or "4K" in (ch.get("note") or ""), W=cw, H=chh)
                card.save(out_path, "JPEG", quality=84, optimize=True)
                done += 1
        except Exception as e:
            fail += 1
            print(f"  失败 {fn}: {e}")
            continue
        if apply:
            ch["cover"] = f"bundle:{out_name}"
        if i % 100 == 0:
            print(f"  {i}/{len(jobs)} · 新做 {done} 跳过 {skip} 失败 {fail}")

    print(f"新做 {done} · 跳过 {skip} · 失败 {fail}")
    if apply:
        json.dump(data, open(SOURCES, "w"), ensure_ascii=False, separators=(",", ":"))
        print("清单已改（记得 bump version）")


if __name__ == "__main__":
    main()
