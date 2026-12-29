#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.10.86(137) 核包 —— 重点只有一件事：**台标在包里到底叫什么名字**。

136 之前的通病：清单写 `bundle:tv_tw_ctv.png`，包里是 `tw_ctv.png`；
清单写 `bundle:tv-uni-cctv1.png`，包里是 `uni-CCTV-13 新闻.png`。
App 里靠「去 tv_ 前缀 + 只留字母数字」兜底去对，真机上没兜住 ——
于是整张列表一路回落成彩色块+台名（用户截图里那两张 TVBS / 东森）。

137 的做法是构建前把包里文件名**直接改成清单写的那个名字**（daily/align_tv_logos.py），
所以这里核的就是：清单要求的 153 个名字，包里是不是一个不差都能精确找到。
精确命中是硬要求 —— 只要缺一个，那个台就还是色块。

跑法：python3 verify137.py <ipa 路径> [清单 json]
"""
import json
import plistlib
import re
import sys
import zipfile


def main():
    ipa = sys.argv[1]
    live = sys.argv[2] if len(sys.argv) > 2 else None
    z = zipfile.ZipFile(ipa)
    names = z.namelist()
    app = next(n for n in names if n.endswith(".app/") and n.count("/") <= 2)
    info = plistlib.loads(z.read(app + "Info.plist"))
    ver = info.get("CFBundleShortVersionString")
    build = info.get("CFBundleVersion")
    print("版本 %s (%s) · %s" % (ver, build, "OK" if (ver, build) == ("1.10.86", "137") else "MISMATCH"))

    tv = [n for n in names if "/logos_tv/" in n and n.lower().endswith(".png")]
    tv_names = {n.rsplit("/", 1)[-1] for n in tv}
    ser = {n.rsplit("/", 1)[-1] for n in names if "/logos_series/" in n and n.lower().endswith(".png")}
    print("包里台标 %d 张 · 系列 logo %d 张" % (len(tv_names), len(ser)))

    need_tv, need_ser = set(), set()
    for p in [n for n in [live] if n]:
        with open(p, encoding="utf-8") as f:
            doc = json.load(f)
        gs = doc.get("groups") or []
        if isinstance(gs, dict):
            gs = list(gs.values())
        for g in gs:
            lg = g.get("logo")
            if lg and lg.startswith("bundle:"):
                need_ser.add(lg.split(":", 1)[1])
            for c in (g.get("channels") or []):
                lg = c.get("logo")
                if lg and lg.startswith("bundle:"):
                    fn = lg.split(":", 1)[1]
                    (need_ser if fn in ser else need_tv).add(fn)

    miss = sorted(need_tv - tv_names)
    print("清单要台标 %d 个 · 包里精确同名 %d · 缺 %d"
          % (len(need_tv), len(need_tv & tv_names), len(miss)))
    if miss:
        print("   缺的例子：", ", ".join(miss[:12]))
    miss_s = sorted(need_ser - ser)
    print("清单要系列 logo %d 个 · 缺 %d" % (len(need_ser), len(miss_s)))

    # 二进制里核这版改动是否真进包
    blob = b""
    for n in names:
        if n.startswith(app) and n.endswith("/ZakaTV"):
            blob = z.read(n)
            break
    def has(s):
        return s.encode() in blob
    checks = [
        ("DMM 封面走 digital/video", "pics.dmm.co.jp/digital/video/" in blob.decode("utf-8", "ignore")),
        ("旧封面路径 mono/movie/adult 已消失", "pics.dmm.co.jp/mono/movie/adult/" not in blob.decode("utf-8","ignore")),
        ("自检报告可分享", has("分享报告文件")),
        ("自检复制反馈", has("复制自检报告")),
    ]
    for k, v in checks:
        print(("  %-24s " % k) + ("OK" if v else "MISS"))

    ok = (ver, build) == ("1.10.86", "137") and not miss and not miss_s and all(v for _, v in checks)
    print("VERIFY_OK" if ok else "VERIFY_FAIL")


if __name__ == "__main__":
    main()
