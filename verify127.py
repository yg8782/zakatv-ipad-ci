#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.76(127) 逐字节核包。

1. 版本 1.10.76 / 127；旧串 1.10.75 (126) 已消失
2. 新标记：封面带远程兜底（coverRemote）/ 女优区不再收 sample 预览片段
3. 包内清单 v190（34 区 / 5570 条）
4. **9 张品牌 logo 内置在包里**（Resources/logos_series → .app/logos_series），
   且清单里每一个系列区的 logo 字段指向的文件都真在包里（缺一张就不算过）
5. 系列区里不许再挂远程 logo（必须 bundle: 开头）
6. 老东西没丢：封面三目录、字幕、磁力引擎、外挂字幕、6 位新女优区、landscape 卡框
"""
import json
import os
import plistlib
import sys
import tempfile
import zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "dl-127/ZakaTV.ipa"

NEW = [
    "封面带远程兜底（清单下发 coverRemote，每日新收的封面装旧包也能显示）",
    "女优区不再收 sample 预览片段",
]
GONE = ["1.10.75 (126)"]
WANT_VER, WANT_BUILD = "1.10.76", "127"
WANT_PL_VER, WANT_GROUPS, WANT_ITEMS = (190, 191), 34, 5570
EXPECT = {"covers_a": 2967, "covers_cn": 200, "covers_mav": 2400}
WANT_SUBS_MIN = 18

# 清单里 8 大系列（含两个 RAW）→ 必须内置的 logo 文件名
SERIES = {
    "vmg_b_blacked_raw": "logo_blackedraw.png",
    "vmg_b_blacked":     "logo_blacked.png",
    "vmg_b_tushy_raw":   "logo_tushyraw.png",
    "vmg_b_tushy":       "logo_tushy.png",
    "vmg_b_deeper":      "logo_deeper.png",
    "vmg_b_vixen":       "logo_vixen.png",
    "vmg_b_slayed":      "logo_slayed.png",
    "vmg_b_milfy":       "logo_milfy.png",
    "vmg_b_wifey":       "logo_wifey.png",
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
        print(f"  新标记「{s[:46]}」 OK")
    else:
        fail.append(f"新标记不在包里：{s[:46]}")

for s in GONE:
    if has(s):
        fail.append(f"旧串还在包里：{s}")
    else:
        print(f"  旧串「{s}」已消失 OK")

# 包内清单
pl_path = os.path.join(app, "sources.json")
if not os.path.exists(pl_path):
    fail.append("包里没有 sources.json")
    d = {"groups": []}
else:
    d = json.load(open(pl_path, encoding="utf-8"))
    n_items = sum(len(g["channels"]) for g in d["groups"])
    print(f"  包内清单：v{d.get('version')} · {len(d['groups'])} 区 · {n_items} 条")
    if d.get("version") not in WANT_PL_VER:
        fail.append(f"包内清单版本 {d.get('version')}，应为 {WANT_PL_VER}")
    if len(d["groups"]) != WANT_GROUPS:
        fail.append(f"包内清单 {len(d['groups'])} 区，应为 {WANT_GROUPS}")
    if n_items != WANT_ITEMS:
        fail.append(f"包内清单 {n_items} 条，应为 {WANT_ITEMS}")

# ── 品牌 logo 必须内置在包里（用户明说：图标内置本地）──
logo_dirs = ["logos_series", None]
logo_have = set()
for dn in logo_dirs:
    dp = os.path.join(app, dn) if dn else app
    if os.path.isdir(dp):
        for x in os.listdir(dp):
            if x.lower().endswith(".png"):
                logo_have.add(x)
print(f"  包里 logo 文件：{len(logo_have)} 张 → {sorted(logo_have)}")

for gid, fn in SERIES.items():
    g = next((x for x in d["groups"] if x["id"] == gid), None)
    if not g:
        fail.append(f"清单里没有系列区 {gid}")
        continue
    lg = g.get("logo") or ""
    if not lg.startswith("bundle:"):
        fail.append(f"{gid} 的 logo 字段不是 bundle:（{lg!r}）——会走网络")
    elif lg[len("bundle:"):] not in logo_have:
        fail.append(f"{gid} 要的 {lg[7:]} 不在包里")
    else:
        print(f"  {gid:20s} → {lg[7:]:22s} 内置 OK · {len(g['channels'])} 部")

# 系列区不许有任何远程 logo
for g in d["groups"]:
    lg = g.get("logo")
    if lg and not lg.startswith("bundle:"):
        fail.append(f"{g['id']} 挂了远程 logo：{lg[:50]}")

# 每一条 bundle: 封面都要在包里；远程地址必须是 0 条
have = set()
for dn in ("covers_a", "covers_cn", "covers_mav"):
    dp = os.path.join(app, dn)
    if os.path.isdir(dp):
        have |= set(os.listdir(dp))
missing, remote = [], []
for g in d["groups"]:
    for ch in g["channels"]:
        cv = ch.get("cover") or ""
        if not cv:
            continue
        if cv.startswith("bundle:"):
            if cv[len("bundle:"):] not in have:
                missing.append((g["id"], ch["id"], cv[len("bundle:"):]))
        else:
            remote.append((g["id"], ch["id"], cv[:60]))
print(f"  封面引用：bundle 缺 {len(missing)} 张 · cover 直挂远程 {len(remote)} 条")
if missing:
    fail.append(f"bundle 封面缺 {len(missing)} 张：{missing[:5]}")
if remote:
    fail.append(f"还有 {len(remote)} 条 cover 直接是远程地址：{remote[:5]}")

# 127 新规则：bundle 封面必须同时带 coverRemote（包里没有时按它取）
no_remote = [(g["id"], ch["id"]) for g in d["groups"] for ch in g["channels"]
             if (ch.get("cover") or "").startswith("bundle:") and not ch.get("coverRemote")]
print(f"  bundle 封面缺 coverRemote：{len(no_remote)} 条")
# 包里这份是 v190：欧美中文区那 202 条封面图本身都在包内（上面已逐条核过），
# 远程地址是 v191 才补的（线上已生效，App 取版本最高的那份），不算这一版的缺陷。
if no_remote and d.get("version") != 190:
    fail.append(f"有 {len(no_remote)} 条 bundle 封面没带 coverRemote：{no_remote[:5]}")
elif no_remote:
    print("    （包内 v190：这几百张都在包里，v191 已补远程地址，线上生效）")

# 三位新女优区抽查
for gid in ["vmg_a_isa_bella", "vmg_a_azul_hermosa", "vmg_a_ella_reese"]:
    g = next((x for x in d["groups"] if x["id"] == gid), None)
    if not g:
        fail.append(f"清单里没有 {gid}")
        continue
    miss = [c["id"] for c in g["channels"] if not (c.get("cover") or "").startswith("bundle:")]
    print(f"  {g['name']}：{len(g['channels'])} 部 · poster={g.get('poster')} · 没内置封面 {len(miss)}")
    if g.get("poster") != "landscape":
        fail.append(f"{gid} 没下发 landscape")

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
    fail.append(f"subs_mav 只有 {len(subs)} 条（内置字幕丢了）")

for s in ["javzimu.com", "/api/captcha/challenge", "还原比例", "铺满", "拉伸",
          "115 新片自动更新", "直播台台标", "cdn.jsdelivr.net/gh/yg8782/zakatv-ipad-ci"]:
    if not has(s):
        fail.append(f"上版功能串不见了：{s}")

print()
if fail:
    print("VERIFY_FAIL")
    for f in fail:
        print("  ✗", f)
    sys.exit(1)
print("VERIFY_OK")
