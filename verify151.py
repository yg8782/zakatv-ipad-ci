#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.100(151) 逐字节核包。

这一版只修画面框（比例 / 铺法）这一条线，三处：

1. **旧版全局铺法把每个台都带跑偏**
   147 及以前 `applyFit` 除了按台记，还写全局键 `video.fitmode`。
   用户在任意一个台双击过「铺满」或点过「拉伸」，那之后每个没单独设过的台
   打开都继承它 —— 表现就是「所有区所有台有的打开就被裁两边 / 被拉扁」。
   148 虽然不再写它，**打开时却还在读它**。
   现在：启动清一次旧键，没单独设过的台一律「还原比例」。

2. **打开时比例不对、播一两秒又自己正常**
   换台那一下内核还没报新流尺寸，老代码退回 16:9 占位；4:3 的老台就先显示成
   「宽画幅 + 上下大黑边」，等尺寸报上来才跳正。
   现在按台记住上次量到的比例，重连时也保留上一次的好比例。

3. **播一播忽然变形**
   老逻辑「比例变化 <1.5% 就当没变」会把切档中途的中间尺寸永久留住；
   另外新流出画时 `keepaspect` 可能被覆盖。
   现在：尺寸连续两拍一致才认；每出画一代重推一次铺法。

核这些：
1. 版本 1.10.100 / 151；上一版 1.10.99 (150) 已消失
2. 三条新横幅串在二进制里
3. 源码接线（清旧键 / 按台记比例 / 两拍稳定 / 重推铺法），且旧的全局读取已清干净
4. 资源不退化（海报 / 台标 / 封面 / 清单）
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

NEW = [
    "画面铺法回到「还原比例」并清掉旧版全局设定",
    "每个台单独记住自己的画面比例",
    "比例必须连续两拍一致才认",
    "画面比例 %d×%d = %.3f",          # 运行期日志（认下新尺寸时打一行）
    "音画时间戳对齐（台湾成人那批里音频 PES 的 PTS 被源站标在视频之后",   # 150 保留
    "一部片占一行（点播区/MissAV/LTX 封面墙全改单列",                     # 150 保留
    "MissAV 封面改按番号取 DMM 官网官方图",                               # 150 保留
    "裸流硬解改 copy",                                                    # 147 保留
    "面板续接只扫尾部 64 个包",                                           # 147 保留
]

OLD = [
    "1.10.99 (150)",
    "1.10.98 (149)",
    "1.10.97 (148)",
]

SRC_MUST = [
    ("Sources/Models.swift", '"video.fitmode",', "旧全局铺法键在清理名单里"),
    ("Sources/Models.swift", '"video.fitmode.byChannel"', "147 按台写的脏值也要清"),
    ("Sources/Models.swift", "static func migrateFramingOnce()", "启动清旧键的方法在"),
    ("Sources/Models.swift", 'd.set(true, forKey: "mig.framing.151")', "只清一次（有迁移标记）"),
    ("Sources/Models.swift", '"video.fitmode2.byChannel"', "新的按台铺法键"),
    ("Sources/Models.swift", '"video.aspect.byChannel"', "按台记画面比例"),
    ("Sources/Models.swift", "static func aspectFor(_ id: String) -> CGFloat?", "读比例"),
    ("Sources/Models.swift", "static func setAspectFor(_ id: String, _ r: CGFloat)", "写比例"),
    ("Sources/App.swift", "let clearedFraming = Prefs.migrateFramingOnce()",
     "启动真的调了迁移"),
    ("Sources/App.swift", "@State private var fitMode = FitMode.fit",
     "铺法默认还原比例，不读旧全局值"),
    ("Sources/App.swift", "fitMode = Prefs.fitFor(cur.id) ?? .fit",
     "换台只认按台记的铺法"),
    ("Sources/App.swift", "if let id = store.current?.id, let r = Prefs.aspectFor(id) { return r }",
     "拿不到尺寸时先用这个台上次的真实比例"),
    ("Sources/App.swift", "let last = CGFloat(engine.lastGoodAspect)",
     "再退一步用播放器上次的好比例"),
    ("Sources/App.swift", "if !store.webMode, fitMode != FitMode.fit {",
     "不是还原比例时顶栏挂档位牌子"),
    ("Sources/Player.swift", "@Published var lastGoodAspect: Double = 0", "好比例留在内核层"),
    ("Sources/Player.swift", "if firstTime || pendingCount >= 2 {", "连续两拍一致才认"),
    ("Sources/Player.swift", "Prefs.setAspectFor(loadedChannelID, CGFloat(r))", "认下就把比例记到这个台"),
    ("Sources/Player.swift", "private func pushFit()", "铺法重推方法在"),
    ("Sources/Player.swift", "if self.frameReady, !self.fitPushed {", "出画一代重推一次铺法"),
    ("Sources/Player.swift", "self?.setProp(\"keepaspect\", m == .stretch ? \"no\" : \"yes\")",
     "只有用户要拉伸时才 keepaspect=no"),
]

SRC_MUST_NOT = [
    ("Sources/App.swift", "?? Prefs.fitMode",
     "不许再从旧全局铺法继承（就是「所有台都被裁/被拉扁」的根）"),
    ("Sources/App.swift", "Prefs.fitMode = m",
     "不许再写旧全局铺法"),
    ("Sources/Player.swift", "abs(newR - oldR) / newR > 0.015",
     "1.5% 死区应当已经去掉（它会把切档中间值永久留住）"),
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
    if ver != "1.10.100" or str(build) != "151":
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

    for path, needle, desc in SRC_MUST:
        try:
            src = open(path, encoding="utf-8").read()
        except Exception as e:
            fail.append("读不到源码 %s (%s)" % (path, e))
            continue
        if needle not in src:
            fail.append("源码缺：%s ← %s" % (desc, needle[:60]))
    for path, needle, desc in SRC_MUST_NOT:
        try:
            src = open(path, encoding="utf-8").read()
        except Exception:
            continue
        if needle in src:
            fail.append("源码还有旧的：%s ← %s" % (desc, needle[:40]))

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
    bad_logo = []
    for n in logo_files:
        im = Image.open(io.BytesIO(z.read(n)))
        if im.size != (260, 144):
            bad_logo.append((n.split("/")[-1], im.size))
    print("台标尺寸 260x144 的", len(logo_files) - len(bad_logo), "张，不符", len(bad_logo))
    if bad_logo:
        fail.append("台标不是按内容重裁的: %s" % bad_logo[:5])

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
    mav = [n for n in names if n.startswith(APP + "/covers_mav/") and not n.endswith("/")]
    series = [n for n in names if n.startswith(APP + "/logos_series/") and not n.endswith("/")]
    print("covers_a", covers_a, "covers_mav", len(mav), "series_logo", len(series))
    if covers_a < 2968:
        fail.append("covers_a 少了 %d" % covers_a)
    if len(mav) < 2424:
        fail.append("covers_mav 少了 %d" % len(mav))

    print("\n" + ("VERIFY_OK" if not fail else "VERIFY_FAIL"))
    for f in fail:
        print(" -", f)
    return 0 if not fail else 1


if __name__ == "__main__":
    sys.exit(main())
