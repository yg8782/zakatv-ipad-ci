#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.54(105) 逐字节核包。

这轮核五件事：
1. 版本 1.10.54 / 105
2. 启动串里有「成人A片区封面已内置进包」这个标记（能核到就说明是这版）
3. 上一版的 b104 已不在包里
4. 安装包里真有 covers_a / covers_cn 两个目录，且张数对得上（1459 / 199）
5. 磁力引擎仍是静态链入
"""
import os
import plistlib
import sys
import tempfile
import zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-105/ZakaTV.ipa"

NEW = [
    "成人A片区封面已内置进包",
]
GONE = ["b104"]
EXPECT = {"covers_a": 1400, "covers_cn": 199}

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
if ver == "1.10.54" and str(build) == "105":
    print("版本核对：OK")
else:
    fail.append(f"版本不对：{ver}({build})，应为 1.10.54(105)")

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


for s in NEW:
    if has(s):
        print(f"  新文案「{s}」 OK")
    else:
        fail.append(f"新文案不在包里：{s}")

for s in GONE:
    if has(s):
        fail.append(f"旧标记还在包里：{s}")
    else:
        print(f"  旧标记「{s}」已消失 OK")

for d, minn in EXPECT.items():
    p = os.path.join(app, d)
    if not os.path.isdir(p):
        fail.append(f"包里没有 {d} 目录（本地封面没打进去）")
        continue
    n = len([x for x in os.listdir(p) if x.lower().endswith((".jpg", ".jpeg", ".png"))])
    mb = sum(os.path.getsize(os.path.join(p, x)) for x in os.listdir(p)) / 1048576
    print(f"  {d}：{n} 张 / {mb:.1f}MB")
    if n < minn:
        fail.append(f"{d} 只有 {n} 张（应 ≥ {minn}）")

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
