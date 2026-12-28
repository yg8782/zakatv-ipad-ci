#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.73(124) 逐字节核包。

1. 版本 1.10.71 / 122
2. 五个新女优区（Isa Bella / Ambar Lapiedra / Nicole Vaunt / Bonni Gee / Azul Hermosa）
3. 卡框按清单下发（poster / landscape 字符串在二进制里）
4. 上版版本串 1.10.70 (121) 已消失
5. 包内清单 v182（33 区 / 5528 台）
6. 5 个新女优区每一条的 bundle:fill_*.jpg 都能在包里找到（缺一张都不算过）
7. 上一版的东西没被搞丢：封面三目录、字幕、磁力引擎、外挂字幕通路
"""
import json
import os
import plistlib
import sys
import tempfile
import zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-123/ZakaTV.ipa"

NEW = [
    "每日自动更新：清单多源取最新（线上站 + jsDelivr 每日自动生成的新片清单，谁版本高用谁）",
    "cdn.jsdelivr.net/gh/yg8782/zakatv-ipad-ci@main/daily/sources.json",
    "fastly.jsdelivr.net/gh/yg8782/zakatv-ipad-ci@main/daily/sources.json",
    "线上清单选定 v",
]
GONE = ["1.10.72 (123)"]
NEW_GROUPS = ["vmg_a_isa_bella", "vmg_a_ambar_lapiedra", "vmg_a_nicole_vaunt",
              "vmg_a_bonni_gee", "vmg_a_azul_hermosa", "vmg_a_ella_reese"]
WANT_VER, WANT_BUILD = "1.10.73", "124"
WANT_PL_VER, WANT_GROUPS, WANT_ITEMS = 183, 34, 5622
EXPECT = {"covers_a": 2950, "covers_cn": 200, "covers_mav": 2300}
WANT_SUBS_MIN = 18

tmp = tempfile.mkdtemp()
with zipfile.ZipFile(IPA) as z:
    z.extractall(tmp)

app = None
for root, dirs, _ in os.walk(tmp):
    for d in dirs:
        if d.endswith(".app"):
            app = os.path.join(root, d)
if not app:
    sys.exit("找不到 .app")

with open(os.path.join(app, "Info.plist"), "rb") as f:
    pl = plistlib.load(f)
ver = pl.get("CFBundleShortVersionString")
build = pl.get("CFBundleVersion")
print(f"版本：{ver} ({build})")
fail = []
if ver == WANT_VER and str(build) == WANT_BUILD:
    print("版本核对：OK")
else:
    fail.append(f"版本不对：{ver}({build})，应为 {WANT_VER}({WANT_BUILD})")

bins = []
for root, dirs, files in os.walk(app):
    for fn in files:
        p = os.path.join(root, fn)
        if os.path.isfile(p) and os.path.getsize(p) > 500_000:
            bins.append(p)
blob = b""
for p in bins:
    with open(p, "rb") as f:
        blob += f.read()
print("二进制：", [os.path.basename(b) for b in bins], f"合计 {len(blob)/1048576:.1f}MB")


def has(s):
    return s.encode("utf-8") in blob or s.encode("utf-16-le") in blob


for s in NEW:
    if has(s):
        print(f"  新标记「{s[:40]}」 OK")
    else:
        fail.append(f"新标记不在包里：{s[:40]}")

for s in GONE:
    if has(s):
        fail.append(f"旧串还在包里：{s}")
    else:
        print(f"  旧串「{s}」已消失 OK")

# 包内清单
pl_path = os.path.join(app, "sources.json")
if not os.path.exists(pl_path):
    fail.append("包里没有 sources.json")
    d = {"groups": []}
else:
    d = json.load(open(pl_path, encoding="utf-8"))
    n_items = sum(len(g["channels"]) for g in d["groups"])
    print(f"  包内清单：v{d.get('version')} · {len(d['groups'])} 区 · {n_items} 台")
    if d.get("version") != WANT_PL_VER:
        fail.append(f"包内清单版本 {d.get('version')}，应为 {WANT_PL_VER}")
    if len(d["groups"]) != WANT_GROUPS:
        fail.append(f"包内清单 {len(d['groups'])} 区，应为 {WANT_GROUPS}")
    if n_items != WANT_ITEMS:
        fail.append(f"包内清单 {n_items} 台，应为 {WANT_ITEMS}")

# 五个新女优区 + 封面引用
covers_dir = os.path.join(app, "covers_a")
have = set(os.listdir(covers_dir)) if os.path.isdir(covers_dir) else set()
for gid in NEW_GROUPS:
    g = next((x for x in d["groups"] if x["id"] == gid), None)
    if not g:
        fail.append(f"清单里没有 {gid}")
        continue
    miss = []
    for ch in g["channels"]:
        cv = ch.get("cover") or ""
        if not cv.startswith("bundle:"):
            miss.append(ch["id"] + "(无封面字段)")
            continue
        fn = cv[len("bundle:"):]
        if fn not in have:
            miss.append(fn)
    print(f"  {g['name']}：{len(g['channels'])} 部 · poster={g.get('poster')} · "
          f"封面缺 {len(miss)}")
    if g.get("poster") != "landscape":
        fail.append(f"{gid} 没下发 landscape")
    # Ella 有 5 部站上没条目、转码也抽不出帧，允许缺；其余一张都不能缺
    allow = 5 if gid == "vmg_a_ella_reese" else 0
    if len(miss) > allow:
        fail.append(f"{gid} 封面缺 {len(miss)} 张（允许 {allow}）：{miss[:3]}")

# 老东西别丢
for name, minn in EXPECT.items():
    p = os.path.join(app, name)
    if not os.path.isdir(p):
        fail.append(f"包里没有 {name} 目录")
        continue
    names = [x for x in os.listdir(p) if x.lower().endswith((".jpg", ".jpeg", ".png"))]
    mb = sum(os.path.getsize(os.path.join(p, x)) for x in names) / 1048576
    print(f"  {name}：{len(names)} 张 / {mb:.1f}MB")
    if len(names) < minn:
        fail.append(f"{name} 只有 {len(names)} 张（应 ≥ {minn}）")

sp = os.path.join(app, "subs_mav")
subs = [x for x in os.listdir(sp) if x.lower().endswith((".srt", ".vtt", ".ass"))] if os.path.isdir(sp) else []
print(f"  subs_mav：{len(subs)} 条")
if len(subs) < WANT_SUBS_MIN:
    fail.append(f"subs_mav 只有 {len(subs)} 条（内置字幕丢了）")

for s in ["javzimu.com", "/api/captcha/challenge", "还原比例", "铺满", "拉伸",
          "115 新片自动更新", "直播台台标"]:
    if not has(s):
        fail.append(f"上版功能串不见了：{s}")

print()
if fail:
    print("VERIFY_FAIL")
    for f in fail:
        print("  ✗", f)
    sys.exit(1)
print("VERIFY_OK")
