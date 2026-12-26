#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""逐字节核包：版本号、构建标记、这轮新增的代码、以及被删掉的错判文案。"""
import plistlib
import sys
import zipfile
import os
import tempfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-97/ZakaTV.ipa"

NEW = [
    "卡在起始段没下到",          # 新判读文案
    "磁力请求",                  # Range + 预取日志
    "清单层收到磁力流",          # /pl 层兜底直出
    "download in progress",      # 占位（不存在也不影响）
]
GONE = [
    "这是种子没人做种，不是线路问题",   # 上版那条自相矛盾的错判
]
SYMS = ["Prime", "Available", "Focus"]   # 引擎新增接口（gomobile 绑进二进制）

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

info = os.path.join(app, "Info.plist")
with open(info, "rb") as f:
    pl = plistlib.load(f)
ver = pl.get("CFBundleShortVersionString")
build = pl.get("CFBundleVersion")
print(f"版本：{ver} ({build})")
ok = (ver == "1.10.46" and str(build) == "97")
print("版本核对：", "OK" if ok else "不一致 !!")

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

def has(s, enc):
    return s.encode(enc) in blob

for s in ["b97"] + SYMS:
    print(f"  {s:22s} utf8={'OK' if has(s,'utf-8') else 'NO'}")
for s in NEW:
    u8, u16 = has(s, "utf-8"), has(s, "utf-16-le")
    if u8 or u16:
        print(f"  新代码 {s}  {'OK' if u8 else 'OK(UTF-16)'}")
    else:
        if s == "download in progress":
            continue
        print(f"  新代码 {s}  缺失 !!")

for s in GONE:
    if has(s, "utf-8") or has(s, "utf-16-le"):
        print(f"  旧错判仍在包里 !! {s}")
    else:
        print(f"  旧错判已移除 OK {s}")

fw = os.path.join(app, "Frameworks")
if os.path.isdir(fw):
    print("Frameworks/:", os.listdir(fw))
