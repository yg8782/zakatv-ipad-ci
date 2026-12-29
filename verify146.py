#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.95(146) 逐字节核包。

140 只做一件事：把 139 真机日志里暴露的四个判断错误修掉，并把 MissAV 的默认改回原生。

四条实锤（都来自 139 真机日志，不是推断）：
1. `14:56:50.939 网页内嵌播放 · 打开 …` → `14:56:50.953 换域名重试 missav.ai`
   —— 只隔 14 毫秒。换片/重载时旧的 load 会被系统 cancel，回调 `-999 cancelled`，
   139 把它当成「域名打不开」，于是域名乱跳、页面永远出不来。140 直接忽略 -999。
2. `14:57:16.193 / 19.698 / 23.202` 三条候选全部 timeout，**间隔正好 3.5 秒**
   —— 不是地址错、也不是 403，是每条都被 3.5 秒掐死。140 放到 6 秒。
3. `14:56:22` 设备直连 `c.surrit.com` 拿到过 `HTTP 200 · 58695 字节 · #EXTM3U`，
   但 `14:57:32` 一次超时就 `markMavHostDown`，`14:58:04` 整区预检被跳过。
   同一台机器 90 秒前刚通，90 秒后判死 —— 140 加了 `mavHostOK` 否决：5 分钟内成功过就不许判死。
4. 139 默认 `mavWeb = true`（一进区就开网页）的前提是「设备直连也会被 CF 按出口拦」，
   而第 3 条那个 200 直接推翻了它。140 默认回原生，网页保留成按钮；并做一次性迁移，
   清掉 139 在误判下写进本机的选择。

核这些：
1. 版本 1.10.89 / 140；上一版串 1.10.88 (139) 已消失
2. 140 的每一句用户可见文案 / 关键常量都在二进制里
3. 资源不退化（封面 / 海报 / 台标 / 系列 logo / 字幕 / MissAV 区台数）
4. 源码接线：四处判断真的改了，不是只改了文案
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

# 140 新增：必须出现在二进制里（挑够长的串，避免被 Swift 内联进指令、不进字符串池）
NEW = [
    "MissAV 三处身份统一成一个 UA",                      # 146 横幅
    "中继取清单补一次分块请求",                            # 146 横幅
    "没拿到 CDN 凭据时不再空换节点",                       # 146 横幅
    "快速路取到地址后补跑一次真浏览器收凭据",                # 146 横幅
    "还没拿到 CDN 的放行凭据",                            # 146 日志：无凭据不空扫
    "补分块请求头取到了真清单",                            # 146 日志：分块重试成功
    "从左栏挑一个分区",                                  # 145 首页引导
    "我的收藏 · ",                                     # 145 首页收藏入口
    "台标按素材真实形状放大",                                # 144 横幅：台标这次按素材形状改
    "140 的 104×60 横容器把方图压成 48×48",                  # 144 横幅：说清上一版为什么没用
    "MissAV 走 App 自己的播放器起播",                        # 142 保留：方针
    "控制条那颗切换按钮已撤",                                # 142 保留：网页播放入口撤了
    "封面按图片自身宽高显示",                                # 142 保留：封面比例
    "卡片小字不再显示",                                     # 142 保留：note 清洗
    "片源页 15 秒没响应",                                   # 140 保留
    "这次超时不算整台不通",                                  # 140 保留
    "清单确认超时（8 秒）",                                  # 140 保留
    "片源 Referer 也从 missav.ws 改成 missav.live",           # 143 保留
    "Referer 换成",                                        # 143 保留
]

OLD = [
    "1.10.94 (145)",
    "Chrome/131.0.0.0",                                 # 146：Mac Chrome UA 必须消失
    "1.10.93 (144)",
    "1.10.92 (143)",
    "1.10.91 (142)",
    "1.10.90 (141)",
    "1.10.89 (140)",
    "原生播放",
    "这台 3 分钟内证实过连不上",
    "清单确认超时 → 走真浏览器重新解析",
]

# 源码接线（出包 commit 就是工作区这一份，同时核源码，防「文案编进去了但逻辑没接上」）
SRC_MUST = [
    # 142：网页播放入口撤掉，MissAV 走播放器
    ("Sources/Models.swift", "get { false }", "mavWeb 恒 false（网页播放关掉）"),
    ("Sources/MavResolve.swift", "https://missav.live", "片源页首选 missav.live"),
    ("Sources/App.swift", "cleanNote(channel.note)", "卡片小字走清洗"),
    ("Sources/App.swift", "private var boxW: CGFloat { 76 }", "台标方形容器 76"),
    ("Sources/App.swift", "private var boxH: CGFloat { 76 }", "台标方形容器高 76"),
    ("Sources/App.swift", ".frame(width: boxW - 8, height: boxH - 8)", "台标内框跟着放（不再留 12 的边）"),
    ("Sources/App.swift", "clampRatio", "封面比例按图自身算"),
    # 140 的判断修复不能丢
    ("Sources/WebPlay.swift", "NSURLErrorCancelled", "-999 取消不再当域名失败"),
    ("Sources/MavResolve.swift", "timeout: Double = 6.0", "候选实检 6 秒"),
    ("Sources/Store.swift", "req.timeoutInterval = 8", "清单判活 8 秒"),
    ("Sources/Relay.swift", "func mavHostRecentlyOK", "成功否决在"),
    ("Sources/Relay.swift", "timeIntervalSince(t) > 45", "整台不通 45 秒到期"),
    # 145：启动一律回首页（不再自动选中上次的分区）
    ("Sources/Store.swift", "groupId = Self.homeGroupId", "启动落首页"),
    ("Sources/Store.swift", "static let homeGroupId", "首页 id 在"),
    ("Sources/Store.swift", "func goHome()", "回首页方法在"),
    ("Sources/Models.swift", 'd.string(forKey: "last.group") ?? ""', "lastGroup 默认空"),
    ("Sources/App.swift", "if store.atHome {", "频道列首页分支"),
    ("Sources/App.swift", "struct HomeLanding", "首页引导视图"),
    ("Sources/App.swift", "store.goHome()", "左栏首页行"),
    ("Sources/App.swift", 'Text("继续上次")', "首页那颗继续上次按钮"),
    # 143：Referer 域名跟着主站走（这条就是"网址弄错了"的落点）
    ("Sources/AppConfig.swift", '"https://missav.live/"', "Referer 首选 missav.live"),
    ("Sources/AppConfig.swift", "func switchMissavReferer", "能换到备选 Referer"),
    ("Sources/MavResolve.swift", "AppConfig.missavReferer", "实检用当前 Referer"),
    ("Sources/Relay.swift", "Referer 换成", "403 时自动换通行证"),
    # 146：三处身份统一 + 中继分块重试 + 无凭据不空扫
    ("Sources/AppConfig.swift", "static let missavUA = MavResolve.ua", "CDN 身份统一成一份"),
    ("Sources/MavResolve.swift", "PlaylistRelay.decorate(&req)", "预检走中继那套统一头"),
    ("Sources/Relay.swift", "mav.range.", "中继补分块请求重试在"),
    ("Sources/Relay.swift", "这轮不换节点", "无凭据时不空扫节点"),
    ("Sources/MavResolve.swift", "快速路取到地址后补跑一次真浏览器收凭据", "快速路补收凭据在"),
]

# 142：这些写法**必须消失**（撤掉的入口 / 换掉的做法）
SRC_MUST_NOT = [
    ("Sources/Store.swift", "groupId = Prefs.lastGroup", "启动不该再用上次分区"),
    ("Sources/Models.swift", '?? "taiwan"', "lastGroup 不该再默认 taiwan"),
    ("Sources/App.swift", "store.toggleWebMode()", "控制条的网页/原生切换按钮应已撤掉"),
    ("Sources/App.swift", "private var boxW: CGFloat { 104 }", "140 的 104 横容器应已换掉"),
    # 146：Mac Chrome UA 不许回来
    ("Sources/AppConfig.swift", "Chrome/131.0.0.0", "Mac Chrome UA 应已换掉"),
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
    if ver != "1.10.95" or str(build) != "146":
        fail.append("版本不对 %s %s" % (ver, build))

    bin_name = [n for n in names
                if n.startswith(APP + "/ZakaTV") and n.count("/") == 2 and not n.endswith("/")]
    blob = z.read(bin_name[0]) if bin_name else b""
    print("二进制", bin_name[0] if bin_name else "?", len(blob))
    if not blob:
        fail.append("读不到主二进制")

    # 2 140 的新行为在包里
    for s in NEW:
        if s.encode() not in blob:
            fail.append("二进制缺新标记: " + s)

    # 3 旧串已消失
    for s in OLD:
        if s.encode() in blob:
            fail.append("二进制还有旧串: " + s)

    # 4 清单与资源不退化
    pl = json.loads(z.read(APP + "/sources.json"))
    total = sum(len(g["channels"]) for g in pl["groups"])
    print("包内清单 v", pl["version"], "区", len(pl["groups"]), "台", total)
    if pl["version"] < 196:
        fail.append("包内清单版本落后: %s" % pl["version"])

    posters = [n for n in names if n.startswith(APP + "/actors_a/") and not n.endswith("/")]
    print("包内女优海报", len(posters), "张")
    if len(posters) != 14:
        fail.append("女优海报张数不对 %d" % len(posters))
    for p in posters[:14]:
        im = Image.open(io.BytesIO(z.read(p)))
        if im.size != (620, 1060):
            fail.append("海报尺寸不对 %s %s" % (p, im.size))

    # 144：台标素材 260 张，必须全是 192×192（否则 68pt 显示在 Retina 上就是糊的）
    logo_files = [n for n in names if n.startswith(APP + "/logos_tv/") and not n.endswith("/")]
    print("台标素材", len(logo_files), "张")
    if len(logo_files) != 260:
        fail.append("台标素材张数不对 %d" % len(logo_files))
    bad_size = []
    for n in logo_files:
        im = Image.open(io.BytesIO(z.read(n)))
        if im.size != (192, 192):
            bad_size.append((n.split("/")[-1], im.size))
    if bad_size:
        fail.append("台标素材不是 192×192: %s" % bad_size[:5])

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

    covers_a = sum(1 for n in names if n.startswith(APP + "/covers_a/") and not n.endswith("/"))
    covers_mav = sum(1 for n in names if n.startswith(APP + "/covers_mav/") and not n.endswith("/"))
    series = [n for n in names if n.startswith(APP + "/logos_series/") and not n.endswith("/")]
    subs = sum(1 for n in names if n.startswith(APP + "/subs_mav/") and not n.endswith("/"))
    print("covers_a", covers_a, "covers_mav", covers_mav, "series_logo", len(series), "subs", subs)
    if covers_a < 2900:
        fail.append("covers_a 退化 %d" % covers_a)
    if covers_mav < 2400:
        fail.append("covers_mav 退化 %d" % covers_mav)
    if len(series) != 9:
        fail.append("系列 logo 退化 %d" % len(series))

    # 5 老功能串还在（别为了修这一处把别的弄丢）
    for s in ["磁力边下边播已接线", "115 云盘直连播放已内置", "MissAV 区内嵌网页播放（页面自己发请求"]:
        if s.encode() not in blob:
            fail.append("功能串没了: " + s)

    # 6 源码接线
    for path, needle, why in SRC_MUST:
        s = open(path, encoding="utf-8").read()
        if needle not in s:
            fail.append("源码没接上（%s）: %s" % (why, needle))


    # 6b 142：撤掉的写法必须消失
    for path, needle, why in SRC_MUST_NOT:
        s = open(path, encoding="utf-8").read()
        if needle in s:
            fail.append("还有该撤的写法（%s）: %s" % (why, needle))

    # 7 清单里的 MissAV 区还在（这区是这次改动的对象，不能弄丢）
    mav = next((g for g in pl["groups"] if g["id"].startswith("missav")), None)
    if not mav:
        fail.append("清单里没有 MissAV 区")
    else:
        print("MissAV 区", mav["id"], len(mav["channels"]), "部")

    print()
    if fail:
        print("VERIFY_FAIL")
        for f in fail:
            print(" -", f)
        return 1
    print("VERIFY_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
