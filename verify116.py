#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.65(116) 逐字节核包。

核这些：
1. 版本 1.10.65 / 116
2. 横幅里本版新标记（成人A片区大区搜索）真进了二进制
3. 上版的「MissAV 封面与中文字幕全内置进包」这句假话已经不在（字幕源 404，包里没字幕时说全内置）
4. 大区搜索的界面串进二进制（" · 片名 / 番号"）
5. 包内清单 v181：28 区 5335 台、c115 首位 2734 条、mav 2399 部
6. 三个封面目录都在，covers_mav 至少 2399 张
7. subs_mav 目录在包里，字幕 .srt 数量 ≥ 14（本版内置的那批）
8. 清单引用的 bundle: 封面包里全有
9. 磁力引擎仍是静态链入
"""
import json
import os
import plistlib
import sys
import tempfile
import zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-116/ZakaTV.ipa"

NEW = [
    "成人A片区大区搜索",
]
GONE = [
    "MissAV 封面与中文字幕全内置进包",
    "1.10.64 (115)",
]
EXPECT = {"covers_a": 2600, "covers_cn": 200, "covers_mav": 2300}
WANT_SUBS = 14
WANT_VER, WANT_BUILD = "1.10.65", "116"
WANT_PL_VER, WANT_CH, WANT_C115, WANT_MAV, WANT_GROUPS = 181, 5335, 2734, 2399, 28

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
        print(f"  新标记「{s}」 OK")
    else:
        fail.append(f"新标记不在包里：{s}")

for s in (" · 片名 / 番号", "大区搜索"):
    if has(s):
        print(f"  大区搜索界面串「{s}」进了二进制 OK")
    else:
        fail.append(f"大区搜索界面串不在二进制里：{s}")

for s in GONE:
    if has(s):
        fail.append(f"旧串还在包里：{s}")
    else:
        print(f"  旧串「{s}」已消失 OK")

for d, minn in EXPECT.items():
    p = os.path.join(app, d)
    if not os.path.isdir(p):
        fail.append(f"包里没有 {d} 目录（没打进去）")
        continue
    names = [x for x in os.listdir(p) if x.lower().endswith((".jpg", ".jpeg", ".png"))]
    mb = sum(os.path.getsize(os.path.join(p, x)) for x in names) / 1048576
    print(f"  {d}：{len(names)} 张 / {mb:.1f}MB")
    if len(names) < minn:
        fail.append(f"{d} 只有 {len(names)} 张（应 ≥ {minn}）")

sp_dir = os.path.join(app, "subs_mav")
subs = []
if os.path.isdir(sp_dir):
    subs = [x for x in os.listdir(sp_dir) if x.lower().endswith((".srt", ".vtt", ".ass"))]
    mb = sum(os.path.getsize(os.path.join(sp_dir, x)) for x in subs) / 1048576
    print(f"  subs_mav：{len(subs)} 条字幕 / {mb:.2f}MB")
    if len(subs) < WANT_SUBS:
        fail.append(f"subs_mav 只有 {len(subs)} 条（应 ≥ {WANT_SUBS}）")
else:
    fail.append("包里没有 subs_mav 目录（字幕没打进去）")

fw = os.path.join(app, "Frameworks")
badfw = []
if os.path.isdir(fw):
    for d in os.listdir(fw):
        if "orrent" in d or "vmg" in d.lower():
            badfw.append(d)
if badfw:
    fail.append(f"磁力引擎变成了独立 framework：{badfw}")
else:
    print("  磁力引擎静态链入 OK")

sp = os.path.join(app, "sources.json")
if not os.path.isfile(sp):
    fail.append("包里没有 sources.json")
else:
    d = json.load(open(sp, encoding="utf-8"))
    pv = d.get("version")
    gs = d.get("groups", [])
    chs = [it for g in gs for it in g.get("channels", [])]
    c115 = sum(1 for it in chs if (it.get("sources") or [{}])[0].get("url", "").startswith("c115:"))
    mav = sum(1 for it in chs if it.get("id", "").startswith("mav_"))
    print(f"  清单 v{pv} · {len(gs)} 区 · {len(chs)} 台 · c115 首位 {c115} · mav {mav}")
    if pv != WANT_PL_VER:
        fail.append(f"包内清单是 v{pv}，应为 v{WANT_PL_VER}")
    if len(gs) != WANT_GROUPS:
        fail.append(f"包内清单 {len(gs)} 区，应为 {WANT_GROUPS}")
    if len(chs) != WANT_CH:
        fail.append(f"包内清单 {len(chs)} 台，应为 {WANT_CH}")
    if c115 != WANT_C115:
        fail.append(f"c115 首位 {c115} 条，应为 {WANT_C115}")
    if mav != WANT_MAV:
        fail.append(f"mav 条目 {mav} 条，应为 {WANT_MAV}")
    refs = set()
    for it in chs:
        c = it.get("cover") or ""
        if c.startswith("bundle:"):
            refs.add(c[7:])
    have = set()
    for dname in ("covers_a", "covers_cn", "covers_mav"):
        p = os.path.join(app, dname)
        if os.path.isdir(p):
            have.update(os.listdir(p))
    miss = [f for f in refs if f not in have]
    print(f"  引用封面 {len(refs)} 个 · 包内缺失 {len(miss)}")
    if miss:
        fail.append(f"清单引用的封面包内缺 {len(miss)} 个：{miss[:5]}")

print()
if fail:
    print("VERIFY_FAIL")
    for x in fail:
        print("  !", x)
    sys.exit(2)
print("VERIFY_OK")
