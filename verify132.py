#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.81(132) 逐字节核包。

132 修两件用户点名的事：
  1. 女优专区：用 Vixen Group 官网演员墙那张竖版海报（官网 620×1060）+ 官网写的女优名，
     14 张全内置进包（Resources/actors_a，存 300×513，比例不动），左栏行与区头都读包内；
  2. 直播台标：清单写 tv_tw_cti.png、包里是 tv-tw-cti.png，130 实测 154 个台标 107 个读不出来
     → 读取加「去分隔符、去 tv 前缀」的索引兜底。

核这些：
1. 版本 1.10.81 / 132；旧串 1.10.80 (131) 已消失
2. 包内清单 v195，34 区，14 个女优区都带 image=bundle:<slug>.jpg，且图真在包里
3. 14 张海报尺寸都是 300×513（官网 620×1060 的等比缩图），无裁切
4. 台标：包内 154 个清单台标名与 logos_tv 文件名按「去分隔符、去 tv 前缀」全部能对上
5. 老东西不退化：封面 / drop 系 logo / 台标张数 / 字幕 / 磁力串
"""
import json
import os
import plistlib
import re
import sys
import zipfile

IPA = sys.argv[1] if len(sys.argv) > 1 else "ZakaTV.ipa"
APP = "Payload/ZakaTV.app"

CANON = {
    "vmg_a_melissa_stratton": ("Melissa Stratton", "melissa-stratton"),
    "vmg_a_sophia_locke": ("Sophia Locke", "sophia-locke"),
    "vmg_a_angel_youngs": ("Angel Youngs", "angel-youngs"),
    "vmg_a_jessi_rae": ("Jessi Rae", "jessi-rae"),
    "vmg_a_lexi_luna": ("Lexi Luna", "lexi-luna"),
    "vmg_a_savvy_suxx": ("Savvy Suxx", "savvy-suxx"),
    "vmg_a_amber_moore": ("Amber Moore", "amber-moore"),
    "vmg_a_penny_barber": ("Penny Barber", "penny-barber"),
    "vmg_a_isa_bella": ("Isa Bella", "isa-bella"),
    "vmg_a_ambar_lapiedra": ("Ambar Lapiedra", "ambar-lapiedra"),
    "vmg_a_nicole_vaunt": ("Nicole Vaunt", "nicole-vaunt"),
    "vmg_a_bonni_gee": ("Bonni Gee", "bonni-gee"),
    "vmg_a_azul_hermosa": ("Azul Hermosa", "azul-hermosa"),
    "vmg_a_ella_reese": ("Ella Reese", "ella-reese"),
}

NEW = [
    "女优专区官网海报 14 张内置",
    "官网名字，左栏+区头都读包内",
    "台标名写法归一（下划线/横线都能认）",
]

OLD = ["1.10.80 (131)"]


def norm(s):
    var = s.lower()
    if var.startswith("tv_") or var.startswith("tv-"):
        var = var[3:]
    return re.sub(r"[^a-z0-9]", "", var)


def main():
    z = zipfile.ZipFile(IPA)
    names = z.namelist()
    fail = []

    # 1 版本
    info = plistlib.loads(z.read(APP + "/Info.plist"))
    ver = info.get("CFBundleShortVersionString")
    build = info.get("CFBundleVersion")
    print("版本", ver, build)
    if ver != "1.10.81" or str(build) != "132":
        fail.append(f"版本不对 {ver} {build}")

    bin_name = [n for n in names if n.startswith(APP + "/ZakaTV") and n.count("/") == 2 and not n.endswith("/")]
    blob = z.read(bin_name[0]) if bin_name else b""
    print("二进制", bin_name[0] if bin_name else "?", len(blob))
    for s in NEW:
        if s.encode() not in blob:
            fail.append("二进制缺新标记: " + s)
    for s in OLD:
        if s.encode() in blob:
            fail.append("二进制还有旧串: " + s)

    # 2 清单
    pl = json.loads(z.read(APP + "/sources.json"))
    print("包内清单 v", pl["version"], "区", len(pl["groups"]),
          "台", sum(len(g["channels"]) for g in pl["groups"]))
    if pl["version"] < 196:
        fail.append("包内清单版本落后: %s" % pl["version"])

    posters = {n.split("/")[-1]: n for n in names if n.startswith(APP + "/actors_a/") and not n.endswith("/")}
    print("包内海报", len(posters), "张")
    if len(posters) != 14:
        fail.append("海报张数不对 %d" % len(posters))

    for gid, (name, slug) in CANON.items():
        g = next((x for x in pl["groups"] if x["id"] == gid), None)
        if not g:
            fail.append("清单缺女优区 " + gid)
            continue
        if g.get("name") != name:
            fail.append(f"{gid} 名字不是官网名: {g.get('name')!r}")
        want = "bundle:%s.jpg" % slug
        if g.get("image") != want:
            fail.append(f"{gid} image 字段不对: {g.get('image')!r}")
        fn = slug + ".jpg"
        if fn not in posters:
            fail.append(f"{gid} 海报不在包里: {fn}")
        elif z.getinfo(posters[fn]).file_size < 12000:
            fail.append(f"{gid} 海报太小: {z.getinfo(posters[fn]).file_size}")

    # 3 海报尺寸（读 JPEG 头）
    for fn, path in sorted(posters.items()):
        d = z.read(path)
        i = 2
        w = h = 0
        while i < len(d) - 9:
            if d[i] != 0xFF:
                i += 1
                continue
            m = d[i + 1]
            if m in (0xC0, 0xC1, 0xC2):
                h = int.from_bytes(d[i + 5:i + 7], "big")
                w = int.from_bytes(d[i + 7:i + 9], "big")
                break
            seg = int.from_bytes(d[i + 2:i + 4], "big")
            i += 2 + seg
        if (w, h) != (300, 513):
            fail.append(f"{fn} 尺寸 {w}x{h}（应 300x513）")
    print("海报尺寸核完")

    # 4 台标名
    logos = {n.split("/")[-1] for n in names if n.startswith(APP + "/logos_tv/") and not n.endswith("/")}
    need = []
    for g in pl["groups"]:
        for c in g["channels"]:
            lg = c.get("logo")
            if lg and lg.startswith("bundle:"):
                need.append(lg.split("bundle:", 1)[1])
    have = {norm(f[:-4]): f for f in logos}
    miss = [x for x in need if norm(x[:-4]) not in have]
    print("清单台标", len(need), "包内", len(logos), "按归一化对不上", len(miss))
    if miss:
        fail.append("台标对不上: %s" % miss[:5])
        print("  样本", miss[:5])

    # 5 不退化
    covers_a = sum(1 for n in names if n.startswith(APP + "/covers_a/") and not n.endswith("/"))
    covers_mav = sum(1 for n in names if n.startswith(APP + "/covers_mav/") and not n.endswith("/"))
    logos_series = [n for n in names if n.startswith(APP + "/logos_series/") and not n.endswith("/")]
    subs = sum(1 for n in names if n.startswith(APP + "/subs_mav/") and not n.endswith("/"))
    print("covers_a", covers_a, "covers_mav", covers_mav, "series_logo", len(logos_series), "subs", subs)
    if covers_a < 2900:
        fail.append("covers_a 退化 %d" % covers_a)
    if covers_mav < 2400:
        fail.append("covers_mav 退化 %d" % covers_mav)
    if len(logos_series) != 9:
        fail.append("系列 logo 退化 %d" % len(logos_series))
    for s in ["磁力边下边播已接线", "115 云盘直连播放已内置", "暂无"]:
        if s.encode() not in blob:
            fail.append("老功能串没了: " + s)

    # LTX 区不许再有无封面的条目（用户点名：新加入的片子封面还是黑的）
    ltx = next((g for g in pl["groups"] if g["id"] == "ltx_nomosaic"), None)
    if not ltx:
        fail.append("清单里没有 LTX 区")
    else:
        no_cover = [c["id"] for c in ltx["channels"]
                    if not (c.get("cover") or "").startswith("bundle:")
                    or c["cover"].split("bundle:")[1] not in {n.split("/")[-1] for n in names if "/covers_a/" in n}]
        print("LTX", len(ltx["channels"]), "部，无封面", len(no_cover))
        if no_cover:
            fail.append("LTX 还有无封面: %s" % no_cover[:5])

    print()
    if fail:
        print("FAIL")
        for f in fail:
            print(" -", f)
        sys.exit(1)
    print("PASS 132 全部核过")


if __name__ == "__main__":
    main()
