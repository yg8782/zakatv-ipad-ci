#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.74(125) 逐字节核包。

1. 版本 1.10.74 / 125；旧串 1.10.73 (124) 已消失
2. 新标记：每日新片封面收进包（covers_a / covers_mav · 远程只是兜底）
3. 清单多源取最新（jsDelivr 两条地址 + 线上站）还在
4. 包内清单 v186（34 区 / 5643 台）
5. 每一条 bundle: 封面都能在包里找到；远程封面必须是 0 条
6. 老东西没丢：封面三目录、字幕、磁力引擎、外挂字幕通路、五位女优区
"""
import json
import os
import plistlib
import sys
import tempfile
import zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-125/ZakaTV.ipa"

NEW = [
    "每日新片封面收进包（covers_a / covers_mav · 远程只是兜底）",
    "每日自动更新：清单多源取最新（线上站 + jsDelivr 每日自动生成的新片清单，谁版本高用谁）",
    "cdn.jsdelivr.net/gh/yg8782/zakatv-ipad-ci@main/daily/sources.json",
    "fastly.jsdelivr.net/gh/yg8782/zakatv-ipad-ci@main/daily/sources.json",
    "线上清单选定 v",
]
GONE = ["1.10.73 (124)"]
WANT_VER, WANT_BUILD = "1.10.74", "125"
WANT_PL_VER, WANT_GROUPS, WANT_ITEMS = 186, 34, 5643
EXPECT = {"covers_a": 2966, "covers_cn": 202, "covers_mav": 2408}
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
        print(f"  新标记「{s[:44]}」 OK")
    else:
        fail.append(f"新标记不在包里：{s[:44]}")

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

# 每一条 bundle: 封面都要在包里；远程地址必须是 0 条
have = set()
for dn in ("covers_a", "covers_cn", "covers_mav"):
    dp = os.path.join(app, dn)
    if os.path.isdir(dp):
        have |= set(os.listdir(dp))
missing, remote = [], []
for g in d["groups"]:
    for ch in g["channels"]:
        cv = ch.get("cover") or ""
        if not cv:
            continue
        if cv.startswith("bundle:"):
            if cv[len("bundle:"):] not in have:
                missing.append((g["id"], ch["id"], cv[len("bundle:"):]))
        else:
            remote.append((g["id"], ch["id"], cv[:60]))
print(f"  封面引用：bundle 缺 {len(missing)} 张 · 还挂远程 {len(remote)} 条")
if missing:
    fail.append(f"bundle 封面缺 {len(missing)} 张：{missing[:5]}")
if remote:
    fail.append(f"还有 {len(remote)} 条远程封面：{remote[:5]}")

# 三位新女优区抽查
for gid in ["vmg_a_isa_bella", "vmg_a_azul_hermosa", "vmg_a_ella_reese"]:
    g = next((x for x in d["groups"] if x["id"] == gid), None)
    if not g:
        fail.append(f"清单里没有 {gid}")
        continue
    miss = [c["id"] for c in g["channels"] if not (c.get("cover") or "").startswith("bundle:")]
    print(f"  {g['name']}：{len(g['channels'])} 部 · poster={g.get('poster')} · 没内置封面 {len(miss)}")
    if g.get("poster") != "landscape":
        fail.append(f"{gid} 没下发 landscape")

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
