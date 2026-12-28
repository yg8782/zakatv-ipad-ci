#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.80(131) 逐字节核包。

131 修的是 130 真机日志里「MissAV 整区点开都不动」：
进区预检只拿区里第一部片，那部被源站撤了（404 Not Found），于是整台 CDN 被判被挡、
换的 4 个节点全是专线（机房出口，必被挡）、还把钉住的线清了。
现在：预检抽 3 部不同片；换线只挑家宽（住宅出口）；单条源被撤单独记 30 分钟。
1. 版本 1.10.79 / 129；旧串 1.10.77 (128) 已消失；包标识 b130
2. 新标记：台标读取 / 换节点 / CDN 拦截页 都在二进制里
3. 包内清单：34 区、条目数与线上一致
4. 封面仍全部内置、系列区 logo 仍内置（128 没动这些，必须没退化）
5. 老功能串全在（字幕 / 磁力 / 115 / 台标 / 远程兜底地址）
"""
import json
import os
import plistlib
import sys
import tempfile
import zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-131/ZakaTV.ipa"

# 这版必须能在这三个地方看到改动（少一条就是没编进去）
NEW = [
    "MissAV 节点出口被 CF 一律拦（实测家宽/专线 7 个全 403）→ 只走直连、换线最多试 3 个",
    "取数硬顶 9 秒改 12 秒（原来按地址定的 8 秒跑不完，一律记成超时）",
    "出口被证过挡住的不再重复撞（30 分钟）",
    "MissAV 出口被挡",
    "MissAV 片源页用真浏览器内核重解析（页面自己的播放器在用哪条清单就抄哪条，顺手收 surrit cookie）",
    "MissAV 重新解析 · 真浏览器取到",
    "片源地址失效，正在用真浏览器重新解析",
    "MissAV 清单抓到就存本机（12 小时内再点开直接用本机这份，只跟 CDN 要分片）",
    "MissAV 用本机存的清单",
    "一条片被源站撤了不再连累整区（404 Not Found 记 30 分钟、直接跳下一条）",
    "进区预检抽 3 部不同片（单部死片判不了整台 CDN）",
    "这条源已被源站撤掉",
    "换下一条候选，不算整台不通",
    # 上版的老标记，一并不许退化
    "MissAV 换节点通了",
    "CDN 拦截页",
    "Unicode 归一化兜底",
]
GONE = ["1.10.79 (130)", "1.10.78 (129)"]
WANT_VER, WANT_BUILD, WANT_TAG = "1.10.80", "131", "b131"
WANT_GROUPS = 34
WANT_ITEMS = 5570        # 线上 v192：34 区 / 5570 条
EXPECT = {"covers_a": 2967, "covers_cn": 202, "covers_mav": 2408}
WANT_SUBS_MIN = 18

SERIES = {
    "vmg_b_blacked_raw", "vmg_b_blacked", "vmg_b_tushy_raw", "vmg_b_tushy",
    "vmg_b_deeper", "vmg_b_vixen", "vmg_b_slayed", "vmg_b_milfy", "vmg_b_wifey",
}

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
        print(f"  新标记「{s[:40]}」 OK")
    else:
        fail.append(f"新标记不在包里：{s}")

for s in GONE:
    if has(s):
        fail.append(f"旧串还在包里：{s}")
    else:
        print(f"  旧串「{s}」已消失 OK")

if has(WANT_TAG):
    print(f"  包标识 {WANT_TAG} OK")
else:
    fail.append(f"包标识 {WANT_TAG} 不在包里（版本串没法唯一确认）")

pl_path = os.path.join(app, "sources.json")
if not os.path.exists(pl_path):
    fail.append("包里没有 sources.json")
    d = {"groups": []}
else:
    d = json.load(open(pl_path, encoding="utf-8"))
    n_items = sum(len(g["channels"]) for g in d["groups"])
    print(f"  包内清单：v{d.get('version')} · {len(d['groups'])} 区 · {n_items} 条")
    if len(d["groups"]) != WANT_GROUPS:
        fail.append(f"包内清单 {len(d['groups'])} 区，应为 {WANT_GROUPS}")
    if n_items != WANT_ITEMS:
        fail.append(f"包内清单 {n_items} 条，应为 {WANT_ITEMS}")

# MissAV 区：这次改的就是它，条目数和封面引用必须完好
mav = next((g for g in d["groups"] if g["id"] == "missav_unc"), None)
if not mav:
    fail.append("清单里没有 MissAV 区")
else:
    urls = [s.get("url", "") for c in mav["channels"] for s in c.get("sources", [])]
    cdn = [u for u in urls if "surrit.com" in u]
    print(f"  MissAV 区：{len(mav['channels'])} 部 · 片源 {len(urls)} 条 · c.surrit 域 {len(cdn)} 条")
    if len(mav["channels"]) < 2000:
        fail.append(f"MissAV 区只剩 {len(mav['channels'])} 部")
    if len(cdn) < len(urls) * 0.9:
        fail.append(f"MissAV 片源有 {len(urls) - len(cdn)} 条不在 CDN 域上")

have = set()
for dn in ("covers_a", "covers_cn", "covers_mav"):
    dp = os.path.join(app, dn)
    if os.path.isdir(dp):
        have |= set(os.listdir(dp))
missing = [(g["id"], c["id"]) for g in d["groups"] for c in g["channels"]
           if (c.get("cover") or "").startswith("bundle:") and c["cover"][7:] not in have]
print(f"  bundle 封面缺 {len(missing)} 张")
if missing:
    fail.append(f"bundle 封面缺 {len(missing)} 张：{missing[:5]}")

for gid in SERIES:
    g = next((x for x in d["groups"] if x["id"] == gid), None)
    if not g:
        fail.append(f"清单里没有系列区 {gid}")
        continue
    lg = g.get("logo") or ""
    if not lg.startswith("bundle:"):
        fail.append(f"{gid} 的 logo 不是内置（{lg!r}）")

for name, minn in EXPECT.items():
    p = os.path.join(app, name)
    if not os.path.isdir(p):
        fail.append(f"包里没有 {name} 目录")
        continue
    names = [x for x in os.listdir(p) if x.lower().endswith((".jpg", ".jpeg", ".png"))]
    mb = sum(os.path.getsize(os.path.join(p, x)) for x in names) / 1048576
    print(f"  {name}：{len(names)} 张 / {mb:.1f}MB")
    if len(names) < minn:
        fail.append(f"{name} 只有 {len(names)} 张（应 ≥ {minn}）")

sp = os.path.join(app, "subs_mav")
subs = [x for x in os.listdir(sp) if x.lower().endswith((".srt", ".vtt", ".ass"))] if os.path.isdir(sp) else []
print(f"  subs_mav：{len(subs)} 条")
if len(subs) < WANT_SUBS_MIN:
    fail.append(f"subs_mav 只有 {len(subs)} 条")

# 台标：清单里每一个 logo 字段都要在包里真有这个文件，缺一张就不算过
tvdir = os.path.join(app, "logos_tv")
tv_have = set(os.listdir(tvdir)) if os.path.isdir(tvdir) else set()
tv_ref = [(c["id"], c["logo"]) for g in d["groups"] for c in g["channels"]
          if (c.get("logo") or "").startswith("bundle:")]
def _tv_hit(fn):
    if fn in tv_have:
        return True
    return fn.startswith("tv_") and fn[3:] in tv_have


tv_miss = [x for x in tv_ref if not _tv_hit(x[1][7:])]
print(f"  台标：包里 {len(tv_have)} 张 · 清单引用 {len(tv_ref)} 条 · 缺 {len(tv_miss)}")
if len(tv_have) < 140:
    fail.append(f"包里台标只有 {len(tv_have)} 张（应 ≥140）")
if tv_miss:
    fail.append(f"清单引用的台标有 {len(tv_miss)} 张不在包里：{tv_miss[:5]}")

for s in ["javzimu.com", "/api/captcha/challenge", "还原比例", "铺满", "拉伸",
          "115 新片自动更新", "直播台台标", "cdn.jsdelivr.net/gh/yg8782/zakatv-ipad-ci",
          "MissAV 片源走中继带 Referer", "起播成功锁死出口"]:
    if not has(s):
        fail.append(f"上版功能串不见了：{s}")

print()
if fail:
    print("VERIFY_FAIL")
    for f in fail:
        print("  ✗", f)
    sys.exit(1)
print("VERIFY_OK")
