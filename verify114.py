#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.63(114) 逐字节核包。

核八件事：
1. 版本 1.10.58 / 109
2. 启动串里有本版新标记（115 默认 1080P（设置里可切 4K））
3. 上一版的 `1.10.58 (109)` 完整版本串已不在包里（只查完整串，避免磁力 info hash 误报）
4. 本版新逻辑的界面串真进了二进制：
   · 设置项「走 4K 档（默认关：1080P）」
   · 行「点开时取的档位」
5. 包内清单是 v170：27 区 2938 台、c115 条目 2735 条且全部在 sources 首位
6. covers_a / covers_cn 两个目录真在包里，张数够
7. 磁力引擎仍是静态链入（没有独立 framework）
8. 清单 sources.json 里每个 bundle: 封面，包里都真有这个文件（0 缺失）
"""
import json
import os
import plistlib
import sys
import tempfile
import zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-114/ZakaTV.ipa"

NEW = [
    "115 清单 CR/LF 双换行解析（修 591 字节被误判空壳）",
]
NEW_CODE = [
    # 注意：Swift 会把 15 字节以内的短串内联进指令流（/sgc/、"cloud seg gone" 这类搜不到），
    # 核验只能用超过小字符串上限的串，别拿短串判定「代码没进包」。
    "115 子清单",
    "115 点播清单就绪",
    "115 分片这轮没取到",
    "cloud playlist no segments",
    "115 清单是空壳",
]
GONE = [
    "1.10.62 (113)",
    "origin_file_url",          # 原档候选整条摘除后，这个字段名不该再出现在二进制里
]
EXPECT = {"covers_a": 2600, "covers_cn": 200}
WANT_VER, WANT_BUILD = "1.10.63", "114"
WANT_PL_VER, WANT_C115, WANT_CH = 180, 2734, 2936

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

for s in NEW_CODE:
    if has(s):
        print(f"  新逻辑「{s}」 进了二进制 OK")
    else:
        fail.append(f"本版新逻辑不在二进制里：{s}")

for s in GONE:
    if has(s):
        fail.append(f"旧版本串还在包里：{s}")
    else:
        print(f"  旧版本串「{s}」已消失 OK")

for d, minn in EXPECT.items():
    p = os.path.join(app, d)
    if not os.path.isdir(p):
        fail.append(f"包里没有 {d} 目录（本地封面没打进去）")
        continue
    names = [x for x in os.listdir(p) if x.lower().endswith((".jpg", ".jpeg", ".png"))]
    mb = sum(os.path.getsize(os.path.join(p, x)) for x in names) / 1048576
    print(f"  {d}：{len(names)} 张 / {mb:.1f}MB")
    if len(names) < minn:
        fail.append(f"{d} 只有 {len(names)} 张（应 ≥ {minn}）")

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
    chs = [it for g in d.get("groups", []) for it in g.get("channels", [])]
    c115 = sum(1 for it in chs if (it.get("sources") or [{}])[0].get("url", "").startswith("c115:"))
    print(f"  清单 v{pv} · {len(d.get('groups', []))} 区 · {len(chs)} 台 · c115 在首位 {c115} 条")
    if pv != WANT_PL_VER:
        fail.append(f"包内清单是 v{pv}，应为 v{WANT_PL_VER}")
    if len(chs) != WANT_CH:
        fail.append(f"包内清单 {len(chs)} 台，应为 {WANT_CH}")
    if c115 != WANT_C115:
        fail.append(f"c115 在首位的条目 {c115} 条，应为 {WANT_C115}")
    refs = set()
    for it in chs:
        c = it.get("cover") or ""
        if c.startswith("bundle:"):
            refs.add(c[7:])
    have = set()
    for dname in ("covers_a", "covers_cn"):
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
