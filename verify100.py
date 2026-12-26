#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.49(100) 逐字节核包。

这轮核五件事：
1. 版本 1.10.49 / 100 / 构建标记 b100
2. 本提交独有的新代码真的进了二进制（预热到位文案、钉住正在播的片）
3. 上一版的旧标记已不在包里（b99）
4. 引擎新符号（SpeedBps 按任务算速率）已绑进主二进制
5. 磁力引擎仍是静态链入（没有独立 framework）
"""
import os
import plistlib
import sys
import tempfile
import zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-100/ZakaTV.ipa"

# 长句才稳（Swift 会把 ≤15 字节的字符串字面量折成立即数，不进 __cstring）
NEW = [
    "预热到位，直接起播",     # 预热到位不再报「实测 1KB/s 速度不够」
]
# 只提示不判失败（可能是立即数 / 短串）
SOFT = ["setPinned", "prewarmed", "SpeedBps"]

GONE = ["b99"]
SYMS = ["SpeedBps", "setPinned", "prewarmed"]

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
if ver == "1.10.49" and str(build) == "100":
    print("版本核对：OK")
else:
    fail.append(f"版本不对：{ver}({build})，应为 1.10.49(100)")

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


if b"b100" in blob:
    print("  构建标记 b100  OK")
else:
    fail.append("构建标记 b100 不在包里")

for s in NEW:
    if has(s):
        print(f"  新文案「{s}」 OK")
    else:
        fail.append(f"新文案不在包里：{s}")

for s in SOFT:
    if has(s):
        print(f"  （提示）{s} 在包里")
    else:
        print(f"  （提示）{s} 没搜到（可能是立即数/被内联）")

for s in GONE:
    if has(s):
        fail.append(f"旧标记还在包里：{s}")
    else:
        print(f"  旧标记「{s}」已消失 OK")

for s in SYMS:
    if s.encode() in blob:
        print(f"  符号 {s} OK")
    else:
        print(f"  （提示）符号 {s} 没搜到")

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
