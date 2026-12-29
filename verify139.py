#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.88(139) 逐字节核包。

139（用户批准的那条路：MissAV 区内嵌网页播放）
1. **MissAV 区改走「让页面自己播」**：点开就开一个真 WKWebView 把片源页跑起来，
   清单和分片由页面自己的播放器发出 —— 走设备的 IP 和指纹，不是中继出口。
   为什么只能这么走：131 拿台湾/香港/日本家宽、美国直连、美国 IEPL、新加坡逐条打过
   c.surrit.com，**全线 403**；同一批地址从不被当成代理的 IP 取就是 200 真清单。
2. 播放层补的东西：进度（读页面 video 的 currentTime/duration）、暂停、重载、切回原生。
   进度条以前靠内核上报，网页模式下内核是停的、恒为 0 —— 现在两条路各读各的。
3. 音量滑块在网页模式下换成「音量用机身键」：iOS 上 <video>.volume 只读，摆个拖不动的
   滑块只会让人以为坏了。
4. 自检报告里 MissAV 区加一句说明：那一段判定是**原生路**的结论，不代表网页路能不能播。

核这些：
1. 版本 1.10.88 / 139；上一版串 1.10.87 (138) 已消失
2. 网页播放的每一句用户可见文案都在二进制里
3. 资源不退化（封面 / 海报 / 台标 / 系列 logo / 字幕）
4. 源码接线：PlayerPane 有网页分支、Store 有进出网页模式的收尾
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

# 139 新增：这些串必须出现在二进制里，少一个就说明那块代码没编进去
NEW = [
    "网页内嵌播放",                                  # 启动横幅 + 状态栏
    "这条 CDN 按出口 IP 拦，改由页面自己播",          # 点开时的状态
    "音量用机身键",                                  # 网页模式下的音量说明
    "重载页面",                                      # 控制条按钮
    "片源页几个域名都打不开",                        # 域名全试完
    "播放器在页面内嵌页里",                          # 页面播放器在跨域 iframe 时
    "页面已加载，正在起播",                          # didFinish
    "MissAV 播放方式切成",                           # 网页/原生切换日志
    "网页内嵌播放 · 页面播放器已就位",                # 轮询到 video 的日志
]

OLD = [
    "1.10.87 (138)",
]

# 源码接线（出包的 commit 就是工作区这一份，同时核源码，防止「文案编进去了但没接上」）
SRC_MUST = [
    ("Sources/App.swift", "WebSurface(box: web)", "播放区挂上了网页承载层"),
    ("Sources/App.swift", "if !store.webMode {", "网页模式下不加那层挡点击的 Color.clear"),
    ("Sources/App.swift", "let totalDur = store.webMode ? web.duration : engine.duration",
     "进度条两条路各读各的"),
    ("Sources/Store.swift", "webBox.pageURL = \"https://missav.ws/cn/", "点开时打开片源页"),
    ("Sources/Store.swift", "func stopWebPlay()", "离开时把页面停掉"),
    ("Sources/Store.swift", "func toggleWebMode()", "网页 ⇄ 原生 按钮有落点"),
    ("Sources/WebPlay.swift", "allowsContentJavaScript", "页面脚本要能跑"),
    ("Sources/WebPlay.swift", "mediaTypesRequiringUserActionForPlayback", "自动开播开关"),
    ("Sources/WebPlay.swift", "cancelsTouchesInView", "手势不吞页面自己的点击"),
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
    if ver != "1.10.88" or str(build) != "139":
        fail.append("版本不对 %s %s" % (ver, build))

    bin_name = [n for n in names
                if n.startswith(APP + "/ZakaTV") and n.count("/") == 2 and not n.endswith("/")]
    blob = z.read(bin_name[0]) if bin_name else b""
    print("二进制", bin_name[0] if bin_name else "?", len(blob))
    if not blob:
        fail.append("读不到主二进制")

    # 2 新行为在包里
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

    # 5 老功能串还在
    for s in ["磁力边下边播已接线", "115 云盘直连播放已内置", "网页内嵌播放（页面自己发请求"]:
        if s.encode() not in blob:
            fail.append("功能串没了: " + s)

    # 6 源码接线
    for path, needle, why in SRC_MUST:
        s = open(path, encoding="utf-8").read()
        if needle not in s:
            fail.append("源码没接上（%s）: %s" % (why, needle))

    # 7 清单里的 MissAV 区还在（别把这区弄丢）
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
