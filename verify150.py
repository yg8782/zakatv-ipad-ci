#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.99(150) 逐字节核包。

这版三件事：

1. **台湾成人区几个台没声音**（松视1台 / 惊艳台 / 香蕉台）
   源站把音频 PES 的 PTS 标在视频之后 31~97 秒，播放器按 PTS 对齐 → 画面正常、永远没声。
   起播前量出差值，写进 mpv 的 `audio-delay` 抵掉。
   数据侧已实测（PTS 差、稳定性、有无音轨），**真机没验**，核验只能说「代码在包里」。

2. **MissAV 封面按番号去 DMM 官网取**（用户指定）
   1827 部换成各自的官方原图（800 宽），重压到 500 宽进包。

3. **一部片一行**
   `PosterWall` / `actorWall` 都是 `adaptive(...)` → 改成 `GridItem(.flexible(...))` 单列。

核这些：
1. 版本 1.10.99 / 150；上一版 1.10.98 (149) 已消失
2. 音频对齐的两条日志串在二进制里
3. 源码接线：AVStamp.shouldProbe / audio-delay / -pendingAudioDelay / 单列网格
4. 封面：covers_mav 张数不退化、500 宽占多数、抽查不走形
5. 资源不退化（海报 / 台标 / 系列 logo / 清单）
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
    "音画时间戳对齐（台湾成人那批里音频 PES 的 PTS 被源站标在视频之后",
    "一部片占一行（点播区/MissAV/LTX 封面墙全改单列",
    "MissAV 封面改按番号取 DMM 官网官方图",
    "音画时间戳错位",          # 运行期日志（探测命中时）
    "已对齐音频 · audio-delay",  # 运行期日志（写进内核时）
    "封面自愈（同一区多部片共用同一张封面的那 149 部",  # 149 保留
    "裸流硬解改 copy",                                # 147 保留
    "面板续接只扫尾部 64 个包",                       # 147 保留
    "封面按图片自身宽高显示",
]

OLD = [
    "1.10.98 (149)",
    "1.10.97 (148)",
    "1.10.93 (144)",
]

SRC_MUST = [
    ("Sources/AVStamp.swift", "if AppConfig.isKernelDirectHost(h) { return true }",
     "内核直连那批要量时间戳"),
    ("Sources/AVStamp.swift", "static func diff(fromTS d: Data) -> Double?",
     "差值算法在"),
    ("Sources/AVStamp.swift", "if diff > 40000 { diff -= 95443.7 }",
     "33 位 PTS 回绕要处理"),
    ("Sources/Player.swift", "if AVStamp.shouldProbe(url) {", "起播前先探测"),
    ("Sources/Player.swift", "self.setProp(\"audio-delay\", String(format: \"%.3f\", -self.pendingAudioDelay))",
     "audio-delay 必须用测量值取反"),
    ("Sources/Player.swift", "private func performLoad(_ url: String)", "载入逻辑抽成方法了"),
    ("Sources/App.swift", "[GridItem(.flexible(minimum: 200), spacing: 0, alignment: .top)]",
     "封面墙单列"),
    ("Sources/App.swift", "[GridItem(.flexible(minimum: 160), spacing: 0)]",
     "女优海报墙单列"),
    ("Sources/App.swift", "private var boxW: CGFloat { 120 }", "台标显示宽度 120"),
    ("Sources/App.swift", "private var boxH: CGFloat { 67 }", "台标按 1.8:1 出框"),
]

SRC_MUST_NOT = [
    ("Sources/App.swift", "GridItem(.adaptive(minimum: 236, maximum: 340)",
     "封面墙不该还是自适应多列"),
    ("Sources/App.swift", "GridItem(.adaptive(minimum: 176, maximum: 320)",
     "女优墙不该还是自适应多列"),
    ("Sources/App.swift", "RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.16))",
     "台标外面那层深灰底应当去掉（素材自带白卡）"),
    ("Sources/App.swift", ".frame(width: boxW - 8, height: boxH - 8)",
     "台标不该再内缩 8pt"),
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
    if ver != "1.10.99" or str(build) != "150":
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

    # 源码接线
    for path, needle, desc in SRC_MUST:
        try:
            src = open(path, encoding="utf-8").read()
        except Exception as e:
            fail.append("读不到源码 %s (%s)" % (path, e))
            continue
        if needle not in src:
            fail.append("源码缺：%s ← %s" % (desc, needle[:60]))
    for path, needle, desc in SRC_MUST_NOT:
        src = open(path, encoding="utf-8").read()
        if needle in src:
            fail.append("源码还有旧的：%s" % desc)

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
    # 150：台标按内容重裁成 1.8:1 白底卡片（原来全是 192×192 方图、内容只占 71%×37%）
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

    # MissAV 封面：这版换了 1827 张 500 宽的 DMM 官方图
    w500 = 0
    other = 0
    bad = []
    for n in mav:
        im = Image.open(io.BytesIO(z.read(n)))
        if im.size[0] == 500:
            w500 += 1
        else:
            other += 1
        if im.size[0] < 300 or im.size[1] < 150:
            bad.append((n, im.size))
    print("MissAV 封面 500 宽", w500, "其余", other, "过小", len(bad))
    if w500 < 1700:
        fail.append("500 宽的 DMM 官方封面只有 %d 张（应该 ≥1700）" % w500)
    if bad:
        fail.append("封面尺寸过小: %s" % bad[:5])

    print("\n" + ("VERIFY_OK" if not fail else "VERIFY_FAIL"))
    for f in fail:
        print(" -", f)
    return 0 if not fail else 1


if __name__ == "__main__":
    sys.exit(main())
