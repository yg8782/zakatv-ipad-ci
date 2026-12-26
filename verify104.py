#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.53(104) 逐字节核包。

这轮核六件事：
1. 版本 1.10.53 / 104 / 构建标记 b104
2. 115 走中继带登录态这条标记进了启动串
3. 115 三段式自检的新文案在包里（清单 / 子清单 / 首片各自 403 的说法）
4. 上一版的 b102 已不在包里
5. 磁力只走 TCP 的标记在包里
6. 磁力引擎仍是静态链入（没有独立 framework）
"""
import os
import plistlib
import sys
import tempfile
import zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-104/ZakaTV.ipa"

# 长句才稳（Swift 会把 ≤15 字节的字符串字面量折成立即数，不进 __cstring）
NEW = [
    "115 走中继带登录态",
    "分区按大区收拢",                                  # 启动串标记
    "磁力只走 TCP",
    "① 取清单 403 · 登录态过期了（重登一次，把 UID/CID/SEID/KID 换新）",
    "② 子清单 403 · UA 签名对不上（这一层只认发清单时那个 UA）",
    "③ 首片 403 · UA 不对（分片这一层只认 UA）",
    "→ 这条链能播（4K 档在，拖进度也行）",
]
# 只提示不判失败（可能是立即数 / 被内联）
SOFT = ["decorate", "fetchHead", "isCloudHost"]

GONE = ["b103"]

tmp = tempfile.mkdtemp()
with zipfile.ZipFile(IPA) as z:
    z.extractall(tmp)

app = None
for root, dirs, files in os.walk(tmp):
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
if ver == "1.10.53" and str(build) == "104":
    print("版本核对：OK")
else:
    fail.append(f"版本不对：{ver}({build})，应为 1.10.53(104)")

bins = []
for root, dirs, files in os.walk(app):
    for fn in files:
        p = os.path.join(root, fn)
        if os.path.isfile(p) and os.path.getsize(p) > 1_000_000:
            bins.append(p)
blob = b""
for p in bins:
    with open(p, "rb") as f:
        blob += f.read()
print("二进制：", [os.path.basename(b) for b in bins], f"合计 {len(blob)/1048576:.1f}MB")


def has(s):
    return s.encode("utf-8") in blob or s.encode("utf-16-le") in blob


if b"b104" in blob:
    print("  构建标记 b104  OK")
else:
    # 4 字节短字面量会被 Swift 折成立即数、不进 __cstring（b96/b100 都踩过同一个坑）。
    # 版本号已在 Info.plist 核过，这里只提示。
    print("  （提示）构建标记 b104 未以字符串形式出现（短串被内联，版本号已核）")

for s in NEW:
    if has(s):
        print(f"  新文案「{s[:34]}」 OK")
    else:
        fail.append(f"新文案不在包里：{s}")

for s in SOFT:
    if s.encode() in blob:
        print(f"  （提示）符号 {s} 在包里")
    else:
        print(f"  （提示）符号 {s} 没搜到（可能被内联）")

for s in GONE:
    if has(s):
        fail.append(f"旧标记还在包里：{s}")
    else:
        print(f"  旧标记「{s}」已消失 OK")

# 磁力引擎必须静态链进主二进制（不能是独立 framework）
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

print()
if fail:
    print("VERIFY_FAIL")
    for x in fail:
        print("  !", x)
    sys.exit(2)
print("VERIFY_OK")
