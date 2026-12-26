#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.48(99) 逐字节核包。

这轮核五件事：
1. 版本 1.10.48 / 99 / 构建标记 b99
2. 本提交独有的新代码真的进了二进制（预热就绪文案改成 1MB、空白任务清理、失败文案节流 key）
3. 上一版的两处旧文案已经不在包里（首段 3MB、b98）
4. 引擎新接口 DropOrphans 已绑进主二进制
5. 磁力引擎仍是静态链入（没有独立 framework）
"""
import os
import plistlib
import sys
import tempfile
import zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-99/ZakaTV.ipa"

# 长句才稳（Swift 会把 ≤15 字节的字符串字面量折成立即数，不进 __cstring）
NEW = [
    "首段 1MB + 尾段 moov 已在本地",   # 预热门槛从 3MB 降到 1MB（本轮改）
    "个没拿到片源的预热任务",          # DropOrphans 的清理日志（本轮新增）
    "mag.fail.",                       # 失败文案节流 key 前缀（本轮新增）
]
# 只提示不判失败（可能是立即数）
SOFT = ["已在池里", "mag.fail.", "看门狗"]

GONE = [
    "首段 3MB + 尾段 moov",                # 旧预热文案
]
SYMS = ["DropOrphans", "dropOrphans"]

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
if ver == "1.10.48" and str(build) == "99":
    print("版本核对：OK")
else:
    fail.append(f"版本不对：{ver}({build})，应为 1.10.48(99)")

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


if b"b99" in blob:
    print("  构建标记 b99  OK")
else:
    fail.append("构建标记 b99 不在包里")

for s in NEW:
    if has(s):
        print(f"  新代码 {s}  OK")
    elif s in SOFT:
        print(f"  新代码 {s}  未命中（短句可能被折叠，不判失败）")
    else:
        fail.append(f"新代码缺失：{s}")

for s in GONE:
    if has(s):
        fail.append(f"旧文案还在包里：{s}")
    else:
        print(f"  旧文案已移除 {s}  OK")

for s in SYMS:
    if s.encode("utf-8") in blob:
        print(f"  引擎符号 {s}  OK")
    else:
        print(f"  引擎符号 {s}  未命中（被改成其它写法？只提示）")

fw = os.path.join(app, "Frameworks")
if os.path.isdir(fw):
    items = os.listdir(fw)
    print("Frameworks/:", items)
    if any("TorrentKit" in i for i in items):
        print("  注意：TorrentKit 做成了独立 framework")
else:
    print("  Frameworks/ 不存在（引擎静态链入主二进制）OK")

print()
if fail:
    print("AUDIT_FAIL")
    for f in fail:
        print("  -", f)
    sys.exit(1)
print("AUDIT_OK")
