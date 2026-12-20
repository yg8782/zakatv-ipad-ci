#!/usr/bin/env python3
"""把解码库 framework 的 MinimumOSVersion 拉回 16.0。

MPVKit 随包 framework 的最低系统版本是 17.x 时，TrollStore 在 iOS 16 上装不上，
打包前统一改一遍。用法：python3 scripts/fix_minos.py <要扫描的目录> [目录2 ...]
"""
import glob
import os
import plistlib
import sys

TARGET = "16.0"


def fix_dir(base):
    if not os.path.isdir(base):
        print("跳过(目录不存在):", base)
        return 0, 0
    pats = [
        os.path.join(base, "**", "*.framework", "Info.plist"),
        os.path.join(base, "**", "*.framework", "Versions", "*", "Resources", "Info.plist"),
    ]
    files = []
    for pat in pats:
        files += glob.glob(pat, recursive=True)
    files = sorted(set(files))
    fixed = 0
    for p in files:
        try:
            with open(p, "rb") as f:
                d = plistlib.load(f)
        except Exception:
            continue
        v = str(d.get("MinimumOSVersion", "")).strip()
        if not v:
            continue
        try:
            major = float(v.split(".")[0])
        except Exception:
            continue
        if major > 16.0:
            d["MinimumOSVersion"] = TARGET
            with open(p, "wb") as f:
                plistlib.dump(d, f, fmt=plistlib.FMT_XML, sort_keys=False)
            fixed += 1
            print("修正:", p.split("/")[-2], "原值", v)
    print(base, "-> 检查", len(files), "个, 修正", fixed, "个")
    return len(files), fixed


def main():
    bases = sys.argv[1:]
    if not bases:
        print("用法: python3 scripts/fix_minos.py <目录> [目录2 ...]")
        return 1
    for b in bases:
        fix_dir(b)
    return 0


if __name__ == "__main__":
    sys.exit(main())
