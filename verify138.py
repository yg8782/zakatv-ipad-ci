#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.87(138) 逐字节核包。

138（用户贴的 136 全区自检报告暴露的）：
11. **26 个区、3300 多台 115 云盘条目被自检当网址**，整区报「地址不合法」——
    等于所有点播区一台没测。现在按真链路验（换址→清单→子清单→分片，带登录态+重试），
    每区抽 2 部，其余标「同批未测」，磁力条目不测也不再计入「不通」。
12. **403 一律叫「面板槽位冲突」是误导**：MissAV 2424 台全显示「等一两秒就好」，
    其实退避两次仍被拒是出口被 CDN 挡。现在改判「HTTP 403 被拒 · 要换出口」。
13. 同主机短路那一大批合成一行，报告不再两千多行、能整段复制。


134（真机日志 09:49~09:52 点出来的）：
1. 直连超时、3 个家宽出口全超时，却报「源站可能真没这部了」→ 实检按结果分类，
   超时说「网络不通」，撤片才说「源站没了」；证实不通后整台记 3 分钟。
2. 连不上还串行试 3 个出口（一进区白等 40 秒）→ 只试 2 个、每个 4 秒，预检也认记忆。
3. 磁力六个种子各等 35 秒、0 peer → 判整网封 BT，预热停手，用户点开仍给 20 秒。
4. 线上四个源都只是旧版却报「没取到」→ 报「无新版」。
5. LTX 891 部全是 115 云盘（本就不预热）却算成「命中 0 台」→ 从统计里剔出。

135（用户这一轮点出来的三条）：
6. **全区自检跑完直接闪退** —— 5570 台逐台写进报告（近 1MB），整段塞给 SwiftUI 的 Text
   排版，内存顶爆。现在报告瘦身（只逐台列不通的）+ 落盘，界面只渲染 8000 字预览。
7. 直播台图标「还是老样子」—— 133 只从 46 加到 58，看不出来。135 直接 72（色块 80）。
8. LTX 新片 60 部全没封面 —— 它们是 App 扫 115 临时并进来的，清单里没有。
   现在按番号拼 DMM 直图当远程兜底（规则与 daily/fetch_dmm_covers.py 一致）。

136（用户这一轮点出来的两条）：
9. **女优海报尺寸还是小** —— 133 那版两列每格只有 96pt（左栏死 220），字号怎么调都显小。
   136：女优专区展开时左栏让到 420、海报墙自适应（每格约 195pt，面积是 133 的 4 倍），
   海报图同时从 300×513 重制到官网原尺寸 620×1060（名字用矢量字重烧，放大后不糊）。
10. **成人A片区图标与内置封面要最大且清晰** —— 左栏 220→264、频道列在点播区 288→540，
    分区图标（🔞 30 / 品牌字标 34-38 / 女优行海报 66-74）、封面卡（148~208 → 236~340）、
    列表缩略图（60×80 → 92×122）一并放大。

核这些：
1. 版本 1.10.85 / 136；旧串 1.10.84 (135) 已消失
2. 新行为标记在二进制里
3. 旧误导串已消失（「源站可能真没这部了」）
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
    "超时和撤片分开报",                      # 134 启动标记
    "网络连不上片源服务器（超时）",          # 实检分类：超时
    "源站撤片（404）",                       # 实检分类：撤片
    "这台的网络现在连不上片源服务器（超时，不是片被撤）",   # 用户看到的那句
    "整条不通",                              # 整台记忆 3 分钟
    "不再开浏览器重解析",                    # 记住后点开直接给实话
    "这张网连不上任何 peer",                 # 0 peer = 整网封 BT
    "线上清单无新版",                        # 只是旧版，不再报「没取到」
    "部云盘直连（点开现取，不预热）",        # LTX 891 部不再算成 0 命中
    "进区不预热",                            # 整区都是云盘时不预热
    "全区自检报告瘦身",                      # 135 启动标记
    "报告过长",                              # 报告硬上限截断
    "pics.dmm.co.jp",                        # 135 新片按番号取 DMM 封面
    "女优海报墙与封面墙放到最大",            # 136 启动标记
    "封面墙",                                # 136 启动标记（同上一条）
    "115 云盘 通",                           # 138：云盘条目走真链路验通
    "115 云盘 断",                           # 138：云盘链路断了（分段报）
    "磁力片(不测)",                          # 138：磁力不再算「地址不合法」
    "同批抽样未测",                          # 138：同区同批不再逐台跑
    "台未重复测（同一条 CDN",                # 138：短路那批合成一行（短常量会被编译器内联，核长串）
    "115 云盘条目，走换址链路",              # 138：兜底不再当网址解析
    "退避两次仍被拒（要换出口）",            # 138：403 不再冒充槽位冲突
    "清单→子清单→分片都通",                  # 138：云盘抽查的通过说明
]

OLD = [
    "1.10.84 (135)",
    "源站可能真没这部了",                    # 不再把超时说成「片被撤了」
    "10 分钟内不再重复试",                   # 收短成 3 分钟
    "1.10.86 (137)",                         # 上一版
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
    if ver != "1.10.87" or str(build) != "138":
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

    # 海报尺寸（136 起就是官网原尺寸 620×1060：显示放到 195pt 也不糊）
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
        if (w, h) != (620, 1060):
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
        ("actorWallOpen ? 420 : 264", "左栏常态 264 / 女优专区展开 420"),
        ("store.isPosterZone ? 540 : 320", "频道列点播区 540"),
        (".adaptive(minimum: 176, maximum: 320)", "女优海报墙自适应大格"),
        (".adaptive(minimum: 236, maximum: 340)", "封面墙大卡 236~340"),
        ("store.groupId == g.id ? 74 : 66", "女优行海报 66 / 选中 74"),
        ("store.groupId == g.id ? 38 : 34", "系列字标 34 / 选中 38"),
        ('Text("🔞").font(.system(size: 30))', "大区图标 30"),
        ("width: 72, height: 72", "直播台标 72"),
        ("width: 92, height: 122", "列表缩略图 92×122"),
        ("width: 132, height: 132 * ActorPoster.ratio", "区头海报 132"),
    ]
    ui_must_not = [
        ("adaptive(minimum: 148, maximum: 208)", "封面卡还是 148~208"),
        ("store.groupId == g.id ? 46 : 42", "女优行海报还是 46/42"),
        ("spacing: 8), count: 2", "女优墙还是死两列"),
    ]
    for s, what in ui_must:
        if s not in src:
            fail.append("界面没改到: " + what)
    for s, what in ui_must_not:
        if s in src:
            fail.append("界面还是旧值: " + what)
    print("界面尺寸核完（左栏 420 / 频道列 540 / 海报墙 195 / 封面卡 236~340 / 图标全放大）")

    print()
    if fail:
        print("FAIL")
        for f in fail:
            print(" -", f)
        sys.exit(1)
    print("PASS 136 全部核过")


if __name__ == "__main__":
    main()
