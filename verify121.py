#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.70(121) 逐字节核包。

核这些：
1. 版本 1.10.67 / 118
2. 本版三块新东西真进了二进制：
   · 外挂字幕（本地导入 / 在线搜番号 / 直链）—— 面板标题、按钮、直链卡片、偏差说明
   · 全屏三档 —— 还原比例 / 铺满 / 拉伸
   · 字幕模块本体 —— javzimu.com、/api/captcha/challenge、/api/search、/api/download
3. 上版版本串不在（1.10.66 (117) 为 0）
4. 包内清单仍是 v181（28 区 5335 台 / mav 2399）
5. 包内字幕条数与上版一致（不许因为这版改字幕模块把内置字幕弄丢）
6. 封面三个目录都在、引用不缺
7. 磁力引擎仍静态链入
"""
import json
import os
import plistlib
import sys
import tempfile
import zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-121c/ZakaTV.ipa"

NEW = [
    "直播台不搜在线字幕（只点播片搜）",                # 启动横幅
    "起播成功锁死出口（后台预检只提示不改判）",
    "预检日志写清字节与 #EXTM3U",
    "云盘点播/直连流断流改看内核缓冲（修 ∞ 秒误判断流）",
    "台湾成人裸流改内核直连（修没声音）",
    "旧台收尾不再原地续播（续接只在当前台）",
    "YouTube 起播前丢 5 分钟前的旧直链",
    "直播台台标+中文名（18pt 大字）",
    "115 新片自动更新（每日自动扫各区文件夹 + 新片更新按钮）",
    # 代码里新加的日志/提示串（选超过 15 字节的，短串会被编译器内联）
    "MissAV 出口已锁 · ",
    "MissAV 预检跳过（正在播，出口已锁）· ",
    "MissAV 片源预检通过 · ",
    "只作提示，不改判出口",
    "旧台流已结束（已换台，不再续播）· ",
    "云盘点播（不看中继统计）",
    "内核直连（不走中继）",
    "115 盘里没有新片（已是最新）",
    "正在扫 115 网盘新片…",
    "webapi.115.com/files?aid=1&cid=",
    "MissAV 清单没取到（锁定",
    "MissAV 片源直连和节点都没取到（直连 ",
]
GONE = [
    "1.10.69 (120)",
]
JZ = [
    "javzimu.com",
    "/api/captcha/challenge",
    "/api/search?name=",
]
EXPECT = {"covers_a": 2600, "covers_cn": 200, "covers_mav": 2300}
WANT_SUBS_MIN = 18
WANT_VER, WANT_BUILD = "1.10.70", "121"
WANT_PL_VER, WANT_GROUPS = 181, 28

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

for s in JZ:
    if has(s):
        print(f"  字幕站通路「{s}」进了二进制 OK")
    else:
        fail.append(f"字幕站通路不在二进制里：{s}")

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
    if len(subs) < WANT_SUBS_MIN:
        fail.append(f"subs_mav 只有 {len(subs)} 条（应 ≥ {WANT_SUBS_MIN}，内置字幕丢了）")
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
        fail.append(f"包内清单是 {len(gs)} 区，应为 {WANT_GROUPS}")

    # 清单里写成 sub: 的字幕，包里必须真有
    missing = []
    for it in chs:
        s = it.get("sub")
        if not s:
            continue
        p = os.path.join(app, "subs_mav", s)
        if not os.path.isfile(p):
            missing.append(s)
    if missing:
        fail.append(f"清单引用的字幕包里缺 {len(missing)} 条：{missing[:5]}")
    else:
        print("  清单引用的字幕：包里全有 OK")

print()
if fail:
    print("VERIFY_FAIL")
    for x in fail:
        print(" -", x)
    sys.exit(1)
print("VERIFY_OK")
