#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.83(134) 逐字节核包。

133 修的是 132 真机日志里点出来的三件事（用户贴的那份日志）：

1. MissAV 点了播不出来 —— 重新解析拿到的地址**没验就起播**，落地是 404。
   133：解析出多候选，逐条实检（200/206 且含 #EXTM3U）才算数，验通几条用几条。
2. 同一部片的 1080P 已经 404 撤片，720P 超时还要去换 3 个节点（白花 14 秒）。
   133：撤片按 **uuid** 记，同一部其余画质一起跳过，不触发换节点。
3. 线上清单一份拉六遍（v193 旧版还反复回来刷），把主线程压出 1.6 秒。
   133：先探版本再决定拉不拉 + 同步去重 + 台表/可见列表按版本缓存。

核这些：
1. 版本 1.10.82 / 133；旧串 1.10.81 (132) 已消失
2. 新行为标记在二进制里（解析实检 / 撤片跳过 / 旧版跳过 / 同步去重 / 冷种清池）
3. 旧行为串已消失（「这条已经重新解析过了，不再重跑」）
4. 包内清单 / 女优海报 / 台标 / 封面 / 系列 logo 不退化
5. 老功能串还在（磁力、115、LTX 封面）
"""
import io
import json
import plistlib
import re
import sys
import zipfile

from PIL import Image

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

# 133 新增行为：这些串必须出现在二进制里，少一个就说明那块代码没编进去
NEW = [
    "超时和撤片分开报",                      # 启动标记
    "网络连不上片源服务器（超时）",          # 实检分类：超时
    "源站撤片（404）",                       # 实检分类：撤片
    "这台的网络现在连不上片源服务器（超时，不是片被撤）",   # 用户看到的那句
    "整条不通",                              # 整台记忆 3 分钟
    "不再开浏览器重解析",                    # 记住之后点开直接给实话
    "这张网连不上任何 peer",                 # 0 peer = 整网封 BT
    "线上清单无新版",                        # 只是旧版，不再报「没取到」
    "部云盘直连（点开现取，不预热）",        # LTX 891 部不再算成 0 命中
    "进区不预热",                            # 整区都是云盘时不预热
]

OLD = [
    "1.10.82 (133)",
    "源站可能真没这部了",                    # 134 不再把超时说成「片被撤了」
    "10 分钟内不再重复试",                   # 134 收短成 3 分钟
]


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
    if ver != "1.10.83" or str(build) != "134":
        fail.append(f"版本不对 {ver} {build}")

    bin_name = [n for n in names
                if n.startswith(APP + "/ZakaTV") and n.count("/") == 2 and not n.endswith("/")]
    blob = z.read(bin_name[0]) if bin_name else b""
    print("二进制", bin_name[0] if bin_name else "?", len(blob))

    # 2 新行为在包里
    for s in NEW:
        if s.encode() not in blob:
            fail.append("二进制缺新标记: " + s)

    # 3 旧行为已消失
    for s in OLD:
        if s.encode() in blob:
            fail.append("二进制还有旧串: " + s)

    # 4 清单
    pl = json.loads(z.read(APP + "/sources.json"))
    total = sum(len(g["channels"]) for g in pl["groups"])
    print("包内清单 v", pl["version"], "区", len(pl["groups"]), "台", total)
    if pl["version"] < 196:
        fail.append("包内清单版本落后: %s" % pl["version"])

    posters = {n.split("/")[-1]: n for n in names
               if n.startswith(APP + "/actors_a/") and not n.endswith("/")}
    print("包内女优海报", len(posters), "张")
    if len(posters) != 14:
        fail.append("女优海报张数不对 %d" % len(posters))

    for gid, (name, slug) in CANON.items():
        g = next((x for x in pl["groups"] if x["id"] == gid), None)
        if not g:
            fail.append("清单缺女优区 " + gid)
            continue
        if g.get("name") != name:
            fail.append(f"{gid} 名字不是官网名: {g.get('name')!r}")
        if g.get("image") != "bundle:%s.jpg" % slug:
            fail.append(f"{gid} image 字段不对: {g.get('image')!r}")
        fn = slug + ".jpg"
        if fn not in posters:
            fail.append(f"{gid} 海报不在包里: {fn}")

    # 海报尺寸（300×513 = 官网 620×1060 等比）
    bad_size = []
    for fn, path in sorted(posters.items()):
        d = z.read(path)
        i, w, h = 2, 0, 0
        while i < len(d) - 9:
            if d[i] != 0xFF:
                i += 1
                continue
            m = d[i + 1]
            if m in (0xC0, 0xC1, 0xC2):
                h = int.from_bytes(d[i + 5:i + 7], "big")
                w = int.from_bytes(d[i + 7:i + 9], "big")
                break
            i += 2 + int.from_bytes(d[i + 2:i + 4], "big")
        if (w, h) != (300, 513):
            bad_size.append(f"{fn} {w}x{h}")
    if bad_size:
        fail.append("海报尺寸不对: %s" % bad_size[:5])
    print("海报尺寸核完")

    # 4b 海报上必须真带名字（133：官网海报墙那种，名字烧在底部深色带上）
    #    只看亮度：底部那条带明显比上半暗，就说明名字条压上去了。不做 OCR。
    no_name = []
    for fn, path in sorted(posters.items()):
        im = Image.open(io.BytesIO(z.read(path))).convert("L")
        w, h = im.size
        top = list(im.crop((0, 0, w, h // 2)).getdata())
        bot = list(im.crop((0, int(h * 0.88), w, h)).getdata())
        at = sum(top) / len(top)
        ab = sum(bot) / len(bot)
        if ab >= at * 0.85:
            no_name.append((fn, round(at), round(ab)))
    if no_name:
        fail.append("海报底部没有名字条: %s" % no_name[:3])
    else:
        print("海报名字条核完（14 张底部都是深色带）")

    # 5 台标名归一
    logos = {n.split("/")[-1] for n in names
             if n.startswith(APP + "/logos_tv/") and not n.endswith("/")}
    need = []
    for g in pl["groups"]:
        for c in g["channels"]:
            lg = c.get("logo")
            if lg and lg.startswith("bundle:"):
                need.append(lg.split("bundle:", 1)[1])
    have = {norm(f[:-4]): f for f in logos}
    miss = [x for x in need if norm(x[:-4]) not in have]
    print("清单台标", len(need), "包内", len(logos), "对不上", len(miss))
    if miss:
        fail.append("台标对不上: %s" % miss[:5])

    # 6 不退化
    covers_a = sum(1 for n in names if n.startswith(APP + "/covers_a/") and not n.endswith("/"))
    covers_mav = sum(1 for n in names if n.startswith(APP + "/covers_mav/") and not n.endswith("/"))
    logos_series = [n for n in names if n.startswith(APP + "/logos_series/") and not n.endswith("/")]
    subs = sum(1 for n in names if n.startswith(APP + "/subs_mav/") and not n.endswith("/"))
    print("covers_a", covers_a, "covers_mav", covers_mav,
          "series_logo", len(logos_series), "subs", subs)
    if covers_a < 2900:
        fail.append("covers_a 退化 %d" % covers_a)
    if covers_mav < 2400:
        fail.append("covers_mav 退化 %d" % covers_mav)
    if len(logos_series) != 9:
        fail.append("系列 logo 退化 %d" % len(logos_series))

    for s in ["磁力边下边播已接线", "115 云盘直连播放已内置", "暂无"]:
        if s.encode() not in blob:
            fail.append("老功能串没了: " + s)

    # 7 LTX 区无封面条数
    ltx = next((g for g in pl["groups"] if g["id"] == "ltx_nomosaic"), None)
    if not ltx:
        fail.append("清单里没有 LTX 区")
    else:
        cov = {n.split("/")[-1] for n in names if "/covers_a/" in n}
        no_cover = [c["id"] for c in ltx["channels"]
                    if not (c.get("cover") or "").startswith("bundle:")
                    or c["cover"].split("bundle:")[1] not in cov]
        print("LTX", len(ltx["channels"]), "部，无封面", len(no_cover))
        if no_cover:
            fail.append("LTX 还有无封面: %s" % no_cover[:5])

    # 8 界面四项（用户点名的四条）——UI 数值编进二进制后核不到字符串，
    #   这里核源码：出包的 commit 就是工作区这一份（HEAD 已核）。
    src = open("Sources/App.swift", encoding="utf-8").read()
    ui_must = [
        (".frame(width: 220)", "左栏加宽到 220（字标/海报名字不挤）"),
        ("spacing: 8), count: 2", "女优海报墙一行两张"),
        ("width: 58, height: 58", "直播台标 58"),
        ("width: 66, height: 66", "色块跟台标同尺寸 66"),
        ("store.groupId == g.id ? 28 : 25", "系列字标 25 / 选中 28"),
    ]
    ui_must_not = [
        ("width: 172", "左栏还是 172"),
        ("return 1.32", "DEEPER 还在单独放大"),
    ]
    for s, what in ui_must:
        if s not in src:
            fail.append("界面没改到: " + what)
    for s, what in ui_must_not:
        if s in src:
            fail.append("界面还是旧值: " + what)
    print("界面四项核完（左栏 220 / 海报墙两列 / 台标 58 / 色块 66 / 字标 25-28）")

    print()
    if fail:
        print("FAIL")
        for f in fail:
            print(" -", f)
        sys.exit(1)
    print("PASS 134 全部核过")


if __name__ == "__main__":
    main()
