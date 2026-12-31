#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""出包后的硬核自检（216 起，每次交付前必须跑）。

只认「包里真实存在的东西」，不看工作区里我改了什么 ——
工作区改对、包里没进去，是这一单最容易出的错（前几次「新加的台看不见」「台标还是色块」
全是这一类：源码/清单改好了，但进包的那份不是它）。

用法： python3 tools/verify_build.py <ipa路径> [--expect-version 216]
全部通过才打印 ALL_PASS；任何一项失败打印 FAIL 并给出原因。
"""
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import zipfile

EXPECT_MANIFEST = 216
EXPECT_GROUPS = 34
EXPECT_CHANNELS = 5684
EXPECT_ADULT = 7
EXPECT_ADULT_EU = 39

fails = []
warns = []


def ok(msg):
    print("  OK   " + msg)


def bad(msg):
    fails.append(msg)
    print("  FAIL " + msg)


def warn(msg):
    warns.append(msg)
    print("  WARN " + msg)


def main():
    ipa = sys.argv[1]
    print("== 1. 包体完整性")
    try:
        with zipfile.ZipFile(ipa) as z:
            broken = z.testzip()
            names = z.namelist()
        if broken:
            bad("zip 内损坏项：%s" % broken)
        else:
            ok("zip 无损坏，%d 个条目，%.1f MB" % (len(names), os.path.getsize(ipa) / 1e6))
    except Exception as e:
        bad("打不开这个包：%r" % e)
        report()
        return

    app = next((n for n in names if n.endswith(".app/Info.plist")), None)
    if not app:
        bad("包里没有 .app/Info.plist")
        report()
        return
    root = app[: -len("Info.plist")]

    print("== 2. 版本号")
    with zipfile.ZipFile(ipa) as z:
        pl = plistlib.loads(z.read(app))
    ver = pl.get("CFBundleShortVersionString")
    build = str(pl.get("CFBundleVersion"))
    want_build = "168"
    if ver == "1.10.117" and build == want_build:
        ok("版本 %s / %s" % (ver, build))
    else:
        bad("版本 %s / %s，期望 1.10.117 / %s" % (ver, build, want_build))

    print("== 3. 包内清单")
    with zipfile.ZipFile(ipa) as z:
        raw = z.read(root + "sources.json")
    d = json.loads(raw.decode("utf-8"))
    if d.get("version") == EXPECT_MANIFEST:
        ok("清单 v%s" % d["version"])
    else:
        bad("清单 v%s，期望 v%s —— 打进包的不是这一版" % (d.get("version"), EXPECT_MANIFEST))
    groups = {g["id"]: g for g in d["groups"]}
    total = sum(len(g["channels"]) for g in d["groups"])
    if len(d["groups"]) == EXPECT_GROUPS and total == EXPECT_CHANNELS:
        ok("分区 %d / 台数 %d" % (len(d["groups"]), total))
    else:
        bad("分区 %d / 台数 %d，期望 %d / %d" % (len(d["groups"]), total, EXPECT_GROUPS, EXPECT_CHANNELS))
    for gid, want in (("adult", EXPECT_ADULT), ("adult_eu", EXPECT_ADULT_EU)):
        have = len(groups.get(gid, {}).get("channels", []))
        if have == want:
            ok("%s %d 台" % (gid, have))
        else:
            bad("%s %d 台，期望 %d —— 补进去的台没进包" % (gid, have, want))

    print("== 4. 直播台逐台有源 + 有台标")
    logos = {os.path.basename(n) for n in names if "/logos_tv/" in n}
    live_ids = ("taiwan", "taiwan_news", "taiwan_yt", "liaoning", "unicom", "cctv", "adult", "adult_eu")
    no_src, no_logo, n_live = [], [], 0
    for gid in live_ids:
        for ch in groups.get(gid, {}).get("channels", []):
            n_live += 1
            urls = [s.get("url") or "" for s in ch.get("sources") or []]
            if not urls:
                no_src.append("%s/%s" % (gid, ch.get("name")))
            lg = (ch.get("logo") or "").replace("bundle:", "")
            if not lg:
                no_logo.append("%s/%s(无logo字段)" % (gid, ch.get("name")))
            elif lg not in logos:
                no_logo.append("%s/%s(%s 不在包里)" % (gid, ch.get("name"), lg))
    if no_src:
        bad("这些直播台没有源：%s" % "、".join(no_src[:6]))
    else:
        ok("%d 个直播台全部有源" % n_live)
    if no_logo:
        bad("这些直播台台标不在包里：%s" % "、".join(no_logo[:6]))
    else:
        ok("%d 个直播台台标全部在包里（logos_tv %d 张）" % (n_live, len(logos)))

    print("== 5. 内置封面引用是否都在包里")
    covers = {os.path.basename(n) for n in names if re.search(r"/covers_(a|cn|mav)/", n)}
    miss = []
    for g in d["groups"]:
        for ch in g["channels"]:
            cv = ch.get("cover") or ""
            if cv.startswith("bundle:"):
                fn = cv[len("bundle:"):]
                if fn not in covers:
                    miss.append("%s/%s" % (g["id"], fn))
    if miss:
        bad("内置封面缺 %d 张：%s" % (len(miss), "、".join(miss[:5])))
    else:
        ok("内置封面引用全部命中（covers 共 %d 张）" % len(covers))

    print("== 6. 二进制里核这一版的改动真进去了")
    binary = root + "ZakaTV"
    with zipfile.ZipFile(ipa) as z:
        blob = z.read(binary)
    marks = [
        ("216 直播缓冲 45 秒", "启动横幅（证明这版二进制是 216）"),
        ("（缓存 ", "顿挫判据新加的缓存余量输出"),
        ("这条线路在抖", "顿挫判定文案"),
        ("#EXT-X-DISCONTINUITY", "断点续接（165 那条）"),
        ("hls-live-edge", "起播点参数"),
        ("cache-secs", "缓冲参数"),
    ]
    for s, why in marks:
        if s.encode("utf-8") in blob:
            ok("%s 在（%s）" % (s, why))
        else:
            bad("二进制里找不到 %s（%s）" % (s, why))

    print("== 7. 成人区新台清单逐条核对")
    kstv = [c for c in groups["adult_eu"]["channels"] if "kstv.us:8080" in (c["sources"][0].get("url") or "")]
    ok("adult_eu 里 kstv 源 %d 台" % len(kstv))
    names_new = {c["name"] for c in groups["adult_eu"]["channels"]}
    for want in ("Penthouse Quickies", "Evil Angel HD", "Reality Kings TV", "XY Max HD", "Babes TV HD"):
        if want in names_new:
            ok("有 " + want)
        else:
            bad("缺新台 " + want)
    if any("ctinews" in (s.get("url") or "") for c in groups["taiwan"]["channels"] for s in c.get("sources", [])):
        ok("中天新闻已带真源")
    else:
        bad("中天新闻还是没有源")

    print("== 8. 央视每台都有轻码率备源")
    no_backup = [c["name"] for c in groups["cctv"]["channels"]
                 if not any("轻码率备源" in (s.get("label") or "") for s in c.get("sources", []))]
    if no_backup:
        warn("这些央视台没有轻码率备源：%s" % "、".join(no_backup))
    else:
        ok("央视全部台都有轻码率备源")

    report()


def report():
    print("\n" + "=" * 46)
    if fails:
        print("FAIL %d 项：" % len(fails))
        for f in fails:
            print("  - " + f)
        if warns:
            print("WARN %d 项" % len(warns))
        sys.exit(1)
    print("ALL_PASS（WARN %d 项）" % len(warns))


if __name__ == "__main__":
    main()
