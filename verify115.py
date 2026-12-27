#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.64(115) 逐字节核包：
1. 版本 1.10.64 / 115、启动串带本版标记
2. 上一版完整版本串不在包里
3. 本版新代码真进了二进制（封面墙排序 / MissAV 中继 / 包内字幕通路）
4. 包内清单是 v181：28 区、MissAV 区 2399 部、封面 2399
5. covers_mav 目录在包里、张数够、清单引用的每个 bundle 封面都真存在
"""
import json, os, plistlib, sys, tempfile, zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-115/ZakaTV.ipa"
NEW_BANNER = "成人A片区与 MissAV 区改封面墙"
NEW_CODE = [
    "MissAV 点播清单就绪",
    "MissAV 子清单取回",
    "机房出口被拦",
    "MissAV 区 ·",
    "本地中文字幕已挂上",
    "包内没找到这条字幕",
    "最近更新",
    "发行日期",
    "不整区探活",
]
GONE = ["1.10.63 (114)", "1.10.63(114)"]
WANT_VER, WANT_BUILD = "1.10.64", "115"
WANT_PL, WANT_GROUPS, WANT_MAV = 181, 28, 2399

tmp = tempfile.mkdtemp()
with zipfile.ZipFile(IPA) as z:
    z.extractall(tmp)
app = None
for root, dirs, files in os.walk(os.path.join(tmp, "Payload")):
    for d in dirs:
        if d.endswith(".app"):
            app = os.path.join(root, d)
            break
    if app: break
if not app:
    print("包里没找到 .app"); sys.exit(1)
print("app:", os.path.basename(app))

fail = []
pl = plistlib.load(open(os.path.join(app, "Info.plist"), "rb"))
ver, bld = pl.get("CFBundleShortVersionString"), pl.get("CFBundleVersion")
print("版本:", ver, "/", bld)
if ver != WANT_VER or bld != WANT_BUILD:
    fail.append(f"版本不对：{ver}/{bld}，应为 {WANT_VER}/{WANT_BUILD}")

exe = os.path.join(app, pl.get("CFBundleExecutable", "ZakaTV"))
data = open(exe, "rb").read()
print("二进制:", len(data), "字节")
if NEW_BANNER.encode() not in data:
    fail.append("启动串里没有本版标记：" + NEW_BANNER)
for s in NEW_CODE:
    if s.encode() not in data:
        fail.append("二进制里找不到代码串：" + s)
for s in GONE:
    if s.encode() in data:
        fail.append("旧版本串还在包里：" + s)
print("二进制串核验:", "OK" if not fail else "有缺失")

# 清单
pl_path = None
for root, dirs, files in os.walk(app):
    if "sources.json" in files:
        pl_path = os.path.join(root, "sources.json"); break
if not pl_path:
    fail.append("包里没有 sources.json")
else:
    d = json.load(open(pl_path, encoding="utf-8"))
    groups = d["groups"]; total = sum(len(g["channels"]) for g in groups)
    print("包内清单: v", d["version"], "·", len(groups), "区 ·", total, "条")
    if d["version"] != WANT_PL: fail.append(f"清单版本 {d['version']} != {WANT_PL}")
    if len(groups) != WANT_GROUPS: fail.append(f"分区 {len(groups)} != {WANT_GROUPS}")
    mav = [g for g in groups if g.get("id") == "missav_unc"]
    if not mav: fail.append("包里没有 MissAV 区")
    else:
        chs = mav[0]["channels"]
        print("MissAV 区:", len(chs), "部 · 封面", sum(1 for c in chs if c.get("cover")),
              "· 带日期", sum(1 for c in chs if c.get("released")))
        if len(chs) != WANT_MAV: fail.append(f"MissAV 部数 {len(chs)} != {WANT_MAV}")
        if any(not c.get("sources") for c in chs): fail.append("MissAV 有条目没有播放地址")
        # 每个 bundle: 封面都要真在包里
        miss = 0
        for g in groups:
            for c in g["channels"]:
                cv = c.get("cover") or ""
                if cv.startswith("bundle:"):
                    fn = cv[len("bundle:"):]
                    hit = False
                    for dirname in ("covers_a", "covers_cn", "covers_mav"):
                        if os.path.exists(os.path.join(app, dirname, fn)): hit = True; break
                    if not hit: miss += 1
        print("清单引用封面缺失:", miss)
        if miss: fail.append(f"清单里有 {miss} 张封面在包内缺失")

mav_dir = os.path.join(app, "covers_mav")
n = len(os.listdir(mav_dir)) if os.path.isdir(mav_dir) else 0
print("covers_mav 张数:", n)
if n < WANT_MAV: fail.append(f"covers_mav 只有 {n} 张")

print()
if fail:
    print("核验不通过：")
    for f in fail: print(" ✗", f)
    sys.exit(2)
print("全部通过 ✔")
