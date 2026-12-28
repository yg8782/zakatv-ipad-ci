#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""模拟真机：不解包外观，只把 App 里真实的资源查找逻辑复刻一遍。

App 侧 SeriesLogo.load(bundle:xxx) 的查找顺序（Sources/App.swift）：
  1. 精确：Bundle.url(forResource:name, withExtension:ext, subdirectory:dir)
     dir 依次试 actors_a / logos_tv / logos_series / 拍平根目录
     名字带 tv_ 前缀时再试一次去掉前缀的（128 的坑）
  2. looseLoad：列目录，名字做 NFC 归一化 + 忽略大小写再比（130 中文名/编码的坑）
  3. indexedLoad：把目录里所有 png 压成「只留字母数字、去掉开头 tv」建索引再比，
     最后再试「互为前缀」（132 下划线/横线写法不一致的坑）

这里按同一顺序、同一套归一化，把包内清单里每条资源都走一遍：
  - 直播台台标 154 条
  - 女优专区 14 条（官网竖版海报）
  - 系列区 logo 9 条
  - 点播/成人区封面抽样（covers_a / covers_mav / covers_cn）
任何一条三级兜底都读不到，就是真机上会看到色块/占位图的那条。
"""
import json
import os
import re
import sys
import unicodedata
import zipfile

APP = "Payload/ZakaTV.app"
DIRS = ["actors_a", "logos_tv", "logos_series", None]
SCAN_DIRS = ["actors_a", "logos_tv", "logos_series"]


def nfc(s):
    return unicodedata.normalize("NFC", s).lower()


def loose_key(s):
    t = unicodedata.normalize("NFC", s).lower()
    if t.startswith("tv_") or t.startswith("tv-"):
        t = t[3:]
    return re.sub(r"[^a-z0-9]", "", t)


class Bundle:
    """包内文件树，模拟 Bundle.main。"""

    def __init__(self, names):
        self.files = {}
        for n in names:
            if not n.startswith(APP + "/"):
                continue
            rel = n[len(APP) + 1:]
            if rel.endswith("/"):
                continue
            self.files[rel] = n
        self._listing = {}
        for rel in self.files:
            d = os.path.dirname(rel)
            self._listing.setdefault(d, []).append(os.path.basename(rel))

    def listing(self, d):
        return self._listing.get(d or ".", []) if d else self._listing.get("", [])

    def has(self, rel):
        return rel in self.files

    def load(self, raw, dirs=None):
        """复刻 SeriesLogo.load，返回 (路径, 走的第几级)。
        传 dirs 时按 PosterCover.loadBundled 的规则：只精确查这几个目录，不做归一兜底。"""
        if not raw or not raw.startswith("bundle:"):
            return None, "非 bundle 字段"
        if dirs:
            fn = raw[len("bundle:"):]
            name, ext = os.path.splitext(fn)
            ext = ext.lstrip(".") or "png"
            for d in dirs:
                rel = d + "/" + name + "." + ext
                if self.has(rel):
                    return rel, "1精确"
            return None, "读不到"
        fn = raw[len("bundle:"):]
        name, ext = os.path.splitext(fn)
        ext = ext.lstrip(".") or "png"
        names = [name]
        if name.startswith("tv_"):
            names.append(name[3:])

        # 1 精确 subdirectory
        for d in DIRS:
            for n in names:
                rel = (d + "/" if d else "") + n + "." + ext
                if self.has(rel):
                    return rel, "1精确"
        # 2 列目录 + NFC、忽略大小写
        for d in SCAN_DIRS:
            for n in names:
                want = nfc(n + "." + ext)
                for f in self.listing(d):
                    if nfc(f) == want:
                        return d + "/" + f, "2归一"
        # 3 索引（去分隔符 / 去 tv 前缀）+ 互为前缀
        for d in SCAN_DIRS:
            items = [f for f in self.listing(d) if f.lower().endswith(".png")]
            for n in names:
                want = loose_key(n)
                if not want:
                    continue
                for f in items:
                    if loose_key(os.path.splitext(f)[0]) == want:
                        return d + "/" + f, "3索引"
                for f in items:
                    key = loose_key(os.path.splitext(f)[0])
                    if key and (want.startswith(key) or key.startswith(want)):
                        return d + "/" + f, "3索引·前缀"
        return None, "读不到"


def main():
    ipa = sys.argv[1] if len(sys.argv) > 1 else "ZakaTV.ipa"
    z = zipfile.ZipFile(ipa)
    b = Bundle(z.namelist())
    pl = json.loads(z.read(APP + "/sources.json"))

    print("包内清单 v%s · %d 区" % (pl["version"], len(pl["groups"])))
    print()

    stats = {}
    bad = []

    def check(kind, ident, raw):
        p, how = b.load(raw) if raw else (None, "字段空")
        stats[how] = stats.get(how, 0) + 1
        if p is None:
            bad.append((kind, ident, raw, how))
        return p, how

    # 女优专区
    acts = 0
    for g in pl["groups"]:
        if not g["id"].startswith("vmg_a_"):
            continue
        acts += 1
        p, how = check("女优海报", g["id"], g.get("image"))
        if acts <= 3:
            print("  女优 %-22s %-24s → %s [%s]" % (g["id"], g.get("name"), p, how))
    print("女优专区 %d 个，读完" % acts)

    # 系列 logo
    series = 0
    for g in pl["groups"]:
        lg = g.get("logo") if isinstance(g.get("logo"), str) else None
        if lg and lg.startswith("bundle:"):
            series += 1
            p, how = check("系列logo", g["id"], lg)
    print("系列区 logo %d 个，读完" % series)

    # 直播台台标
    tv = 0
    for g in pl["groups"]:
        for c in g.get("channels") or []:
            lg = c.get("logo")
            if lg and str(lg).startswith("bundle:"):
                tv += 1
                check("台标", c["id"], lg)
    print("直播台标 %d 个，读完" % tv)

    # 点播封面（covers_a / covers_mav / covers_cn 都抽）
    cov = 0
    for g in pl["groups"]:
        for c in g.get("channels") or []:
            cv = c.get("cover")
            if cv and str(cv).startswith("bundle:"):
                cov += 1
                p, how = b.load(cv, dirs=["covers_a", "covers_cn", "covers_mav"])
                if p is None:
                    if c.get("coverRemote"):
                        stats["封面走远程"] = stats.get("封面走远程", 0) + 1
                    else:
                        stats[how] = stats.get(how, 0) + 1
                        bad.append(("封面", c["id"], cv, how))
    print("点播封面 %d 张，读完" % cov)

    print()
    print("兜底命中分布：")
    for k in sorted(stats, key=lambda x: -stats[x]):
        print("  %-12s %d" % (k, stats[k]))
    print()
    if bad:
        print("SIM_FAIL 真机上会回落成色块/占位图的 %d 条：" % len(bad))
        for kind, ident, raw, how in bad[:30]:
            print("  -", kind, ident, raw, "→", how)
        sys.exit(1)
    print("SIM_OK 清单里所有 bundle 资源都能按 App 的查找顺序读到真文件")


if __name__ == "__main__":
    main()
