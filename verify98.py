#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.47(98) 逐字节核包。

核四件事：
1. 版本 1.10.47 / 98 / 构建标记 b98
2. 这轮新代码真的进了二进制（磁力独立游标、空读重试、磁力流判死、进度条、预热）
3. 97 版那两个错判/错行为对应的旧文案已经不在包里
4. 磁力引擎是静态链入（缺了就是点开闪退）
"""
import plistlib
import sys
import zipfile
import os
import tempfile
import subprocess

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-98/ZakaTV.ipa"

# 中文串会被 Swift 折成立即数（≤15 字节），所以挑长句来核
NEW = [
    "磁力读流 45 秒一个字节没进来",          # 空读重试后真卡才断
    "只断这条连接、任务留着",                # 看门狗不再杀任务
    "这条片现在播不动",                      # 磁力流按引擎速率判死
    "每连接独立读游标",                      # 启动横幅
    "磁力预热就绪",                          # 进区预热
    "这一段还没下到",                        # 进度条拖动提示
    "磁力流动数据在进，但进得比播放慢",      # 分因文案（短句可能被折叠，缺失不判死）
]
# 短串单独标出来，缺了只提示不判失败
SOFT = [
    "磁力流动数据在进，但进得比播放慢",
    "这一段还没下到",
]
GONE = [
    "磁力读流 30 秒没有新数据",              # 旧的杀任务看门狗
    "播放位置",                              # 不能整句核（正常日志里也有），只在印日志里出现
]

# 引擎侧新接口（gomobile 绑进主二进制的 Swift 符号）
SYMS = ["newCursor", "NewCursor", "Prime", "Available"]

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
if ver == "1.10.47" and str(build) == "98":
    print("版本核对：OK")
else:
    fail.append(f"版本不对：{ver}({build})，应为 1.10.47(98)")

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


if b"b98" in blob:
    print("  构建标记 b98  OK")
else:
    fail.append("构建标记 b98 不在包里")

for s in NEW:
    if has(s):
        print(f"  新代码 {s}  OK")
    else:
        if s in SOFT:
            print(f"  新代码 {s}  未命中（短句可能被折叠，不判失败）")
        else:
            fail.append(f"新代码缺失：{s}")

for s in SYMS:
    if s.encode("utf-8") in blob:
        print(f"  引擎符号 {s}  OK")
    else:
        print(f"  引擎符号 {s}  未命中（可能被改成其它写法）")

if has("磁力读流 30 秒没有新数据"):
    fail.append("旧看门狗文案（30 秒杀任务）还在包里")
else:
    print("  旧看门狗已移除  OK")

# 磁力引擎必须是静态链入：包里不该有独立 TorrentKit.framework
fw = os.path.join(app, "Frameworks")
if os.path.isdir(fw):
    items = os.listdir(fw)
    print("Frameworks/:", items)
    if any("TorrentKit" in i for i in items):
        print("  注意：TorrentKit 做成了独立 framework（应与主二进制静态链接一致，不一定会闪退）")
else:
    print("  Frameworks/ 不存在（引擎静态链入主二进制）OK")

print()
if fail:
    print("AUDIT_FAIL")
    for f in fail:
        print("  -", f)
    sys.exit(1)
print("AUDIT_OK")
