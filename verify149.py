#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.98(149) 逐字节核包。

148 修两处真机上报的问题（都可复现、都能在源码里指到行）：

1. **「女优区点开片子，女优海报也没换」**
   `ActorPosterHeader` / `ActorPoster` / `SeriesLogo` / `PosterCover` / `CoverThumb` / `ChannelLogo`
   都把图写在 `@State` 里、只在 `init` 读一次。SwiftUI 复用同一个位置的视图时**不会再跑 init**，
   于是从 Melissa 区切到 Sophia Locke 区：名字、部数（普通 let）换了，图（@State）还是旧的。
   修法：给这些视图按「图/地址」一个身份（`.id(...)`），值一变视图重建、图重读。

2. **「画面全是像截断了一样」/「点铺满就这样」**
   `applyFit` 除了按台记住，还写了 `Prefs.fitMode`（全局默认）。
   于是在任意一台双击切「铺满」之后，**之后每个新台都继承铺满**，16:9 片源铺 4:3 屏 → 两边被裁。
   修法：只按台记，不再写全局；没单独设过的台一律「还原比例」（整幅画面全在）。

核这些：
1. 版本 1.10.97 / 148；上一版 1.10.96 (147) / 1.10.93 (144) 已消失
2. 148 横幅在二进制里
3. 源码接线：`.id(poster)` 在、`Prefs.fitMode = m` 没了
4. 资源不退化（封面 / 海报 / 台标 / 系列 logo / 字幕 / MissAV 台数）
5. 顺带量一遍封面体检（同图被多部共用多少张）—— 只报告，不算失败
"""
import io
import json
import plistlib
import re
import subprocess
import sys
import zipfile

from PIL import Image

IPA = sys.argv[1] if len(sys.argv) > 1 else "ZakaTV.ipa"
APP = "Payload/ZakaTV.app"

NEW = [
    "封面自愈（同一区多部片共用同一张封面的那 149 部",   # 149 横幅：自愈
    "LTX 那 121 部按番号从 DMM 换成各自官方封面",
    "封面自愈 · 进区 · ",                # 进区自动补的日志串
    "换女优区海报不跟手已修",              # 148 保留
    "铺满不再改全局默认",                  # 148 保留
    "裸流硬解改 copy",                     # 147 保留
    "面板续接只扫尾部 64 个包",            # 147 保留
    "MissAV 走 App 自己的播放器起播",
    "封面按图片自身宽高显示",
    "台标按素材真实形状放大",
]

OLD = [
    "1.10.97 (148)",
    "1.10.96 (147)",
    "1.10.93 (144)",
]

SRC_MUST = [
    ("Sources/CoverHeal.swift", "func run(ids: [String], titles: [String: String], limit: Int = 0)",
     "自愈主流程在"),
    ("Sources/CoverHeal.swift", "static func normalize(_ data: Data) -> Data?",
     "取回来的图要过尺寸/形状两道验"),
    ("Sources/App.swift", "healID: String? = nil", "封面格接上自愈"),
    ("Sources/App.swift", "NotificationCenter.default.publisher(for: .coverHealed)", "补好当场刷新"),
    ("Sources/App.swift", "CoverHealSection(store: store)", "设置页入口在"),
    ("Sources/Store.swift", "CoverHeal.shared.run(ids: todo, titles: titles, limit: 12)",
     "进区自动补（一次 12 张）"),
    ("Sources/App.swift", "ActorPosterHeader(raw: poster, name: g.name, count: g.channels.count)",
     "区头海报还在"),
    ("Sources/App.swift", ".id(poster)", "区头/左栏海报按图给身份"),
    ("Sources/App.swift", "Prefs.setFitFor(id, m)", "铺满仍按台记住"),
    ("Sources/App.swift", ".id((channel.cover ?? \"\") + \"|\" + channel.id)", "封面格按封面地址给身份"),
    ("Sources/App.swift", ".id((channel.logo ?? \"\") + \"|\" + channel.id)", "列表台标按台给身份"),
]

SRC_MUST_NOT = [
    ("Sources/App.swift", "Prefs.fitMode = m", "铺满不该再写全局默认"),
]


def norm(s):
    v = s.lower()
    if v.startswith("tv_") or v.startswith("tv-"):
        v = v[3:]
    return re.sub(r"[^a-z0-9]", "", v)


def main():
    z = zipfile.ZipFile(IPA)
    names = z.namelist()
    fail = []

    info = plistlib.loads(z.read(APP + "/Info.plist"))
    ver = info.get("CFBundleShortVersionString")
    build = info.get("CFBundleVersion")
    print("版本", ver, build)
    if ver != "1.10.98" or str(build) != "149":
        fail.append("版本不对 %s %s" % (ver, build))

    bin_name = [n for n in names
                if n.startswith(APP + "/ZakaTV") and n.count("/") == 2 and not n.endswith("/")]
    blob = z.read(bin_name[0]) if bin_name else b""
    print("二进制", bin_name[0] if bin_name else "?", len(blob))
    if not blob:
        fail.append("读不到主二进制")

    for s in NEW:
        if s.encode() not in blob:
            fail.append("二进制缺新标记: " + s)
    for s in OLD:
        if s.encode() in blob:
            fail.append("二进制还有旧串: " + s)

    pl = json.loads(z.read(APP + "/sources.json"))
    total = sum(len(g["channels"]) for g in pl["groups"])
    print("包内清单 v", pl["version"], "区", len(pl["groups"]), "台", total)
    if pl["version"] < 197:
        fail.append("包内清单版本落后: %s" % pl["version"])

    posters = [n for n in names if n.startswith(APP + "/actors_a/") and not n.endswith("/")]
    print("包内女优海报", len(posters), "张")
    if len(posters) != 14:
        fail.append("女优海报张数不对 %d" % len(posters))
    for p in posters:
        im = Image.open(io.BytesIO(z.read(p)))
        if im.size != (620, 1060):
            fail.append("海报尺寸不对 %s %s" % (p, im.size))

    logo_files = [n for n in names if n.startswith(APP + "/logos_tv/") and not n.endswith("/")]
    print("台标素材", len(logo_files), "张")
    if len(logo_files) != 260:
        fail.append("台标素材张数不对 %d" % len(logo_files))

    logos = {n.split("/")[-1] for n in logo_files}
    need = []
    for g in pl["groups"]:
        for c in g["channels"]:
            lg = c.get("logo")
            if lg and lg.startswith("bundle:"):
                need.append(lg.split("bundle:", 1)[1])
    have = {norm(f[:-4]): f for f in logos}
    miss = [x for x in need if norm(x[:-4]) not in have]
    print("清单台标", len(need), "对不上", len(miss))
    if miss:
        fail.append("台标对不上: %s" % miss[:5])

    covers_a = sum(1 for n in names if n.startswith(APP + "/covers_a/") and not n.endswith("/"))
    covers_mav = sum(1 for n in names if n.startswith(APP + "/covers_mav/") and not n.endswith("/"))
    series = [n for n in names if n.startswith(APP + "/logos_series/") and not n.endswith("/")]
    print("covers_a", covers_a, "covers_mav", covers_mav, "series_logo", len(series))
    if covers_a < 2968:
        fail.append("covers_a 退化 %d" % covers_a)
    if covers_mav < 2424:
        fail.append("covers_mav 退化 %d" % covers_mav)
    if len(series) != 9:
        fail.append("系列 logo 退化 %d" % len(series))

    mav = [g for g in pl["groups"] if g["id"] == "missav_unc"]
    if not mav or len(mav[0]["channels"]) < 2420:
        fail.append("MissAV 区台数退化")

    for s in ["磁力边下边播已接线", "115 云盘直连播放已内置"]:
        if s.encode() not in blob:
            fail.append("功能串没了: " + s)

    for path, needle, why in SRC_MUST:
        s = open(path, encoding="utf-8").read()
        if needle not in s:
            fail.append("源码没接上（%s）: %s" % (why, needle))
    for path, needle, why in SRC_MUST_NOT:
        s = open(path, encoding="utf-8").read()
        if needle in s:
            fail.append("源码还有旧写法（%s）: %s" % (why, needle))

    # 自愈名单（149 新增）
    if APP + "/cover_heal.json" not in names:
        fail.append("包里没有 cover_heal.json（自愈名单）")
    else:
        hl = json.loads(z.read(APP + "/cover_heal.json"))
        zs = hl.get("zones") or {}
        n = sum(len(v) for v in zs.values())
        print("自愈名单", n, "部 /", len(zs), "个区")
        if n < 140:
            fail.append("自愈名单缩水: %d" % n)
        cache = {c["id"] for g in pl["groups"] for c in g["channels"]}
        bad = [x for v in zs.values() for x in v if x not in cache]
        if bad:
            fail.append("名单里有清单不存在的片: %s" % bad[:3])

    # 封面体检（只报告）
    try:
        out = subprocess.run([sys.executable, "daily/audit_covers.py"],
                             capture_output=True, text=True, timeout=120).stdout
        first = (out.splitlines() or [""])[0]
        print("封面体检:", first)
    except Exception as e:  # noqa: BLE001
        print("封面体检跳过:", e)

    print()
    if fail:
        for f in fail:
            print("FAIL", f)
        print("VERIFY_FAIL")
        return 1
    print("VERIFY_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
