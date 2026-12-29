#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""系列区归属自检（1.10.99 / 150）。

**起因**：用户原话「Wifey 这个区里有的片就不是这个系列的，难道你加资源时没有和官网的
片名对应自检吗？」

实测确实有：WIFEY 区 103 部里混了 8 部 **WifeysWorld**（那是另一个站，不是 Vixen 的 Wifey）。
来路是抓取时按关键词 `wifey` 匹配，「WifeysWorld」也命中了 `wifey` 这几个字母。

所以这里补上自检：每个 `vmg_b_*` 系列区，片名首词必须和区名对得上
（`TushyRaw` 允许多出 `Raw`，`Blacked` / `BlackedRaw` 各自认自己的）。

用法：
  python3 tools/series_audit.py                 # 只报告
  python3 tools/series_audit.py --strict        # 有混入就非零退出（CI 用）
  python3 tools/series_audit.py --fix           # 直接摘掉不属于该区的片（改清单）
"""
import json
import re
import sys

PLAYLIST = "Resources/sources.json"

# 片名形如 "Wifey 26 12 19 Serenity Cox ..." / "BlackedRaw 26 11 02 ..."
NAME_RE = re.compile(r"^([A-Za-z][A-Za-z0-9'\. ]*?)\s+(\d{2})\s+(\d{2})\s+(\d{2})\s")


def brand_of(name: str) -> str:
    m = NAME_RE.match(name or "")
    if m:
        return m.group(1).strip()
    # 没有「系列 26 12 19」这种日期格式的，用首词（去掉常见后缀词）
    return (name or "").split(" ")[0]


def norm(s: str) -> str:
    return re.sub(r"[^a-z]", "", (s or "").lower())


def zone_brand(group_id: str) -> str:
    """vmg_b_wifey → wifey；vmg_b_blacked_raw → blackedraw。"""
    return norm(group_id[len("vmg_b_"):])


def fits(zone: str, series: str) -> bool:
    z, s = norm(zone), norm(series)
    if not s:
        return True                      # 没名字的条目不判
    if z == s:
        return True
    # TUSHY / BLACKED 这种有 Raw 子系列：两边都允许带/不带 raw
    if z.replace("raw", "") == s.replace("raw", ""):
        return True
    return False


def main():
    strict = "--strict" in sys.argv
    fix = "--fix" in sys.argv
    d = json.load(open(PLAYLIST, encoding="utf-8"))
    total_bad = 0
    zones = 0
    changed = False

    for g in d.get("groups", []):
        gid = g.get("id", "")
        if not gid.startswith("vmg_b_"):
            continue
        zones += 1
        zone = zone_brand(gid)
        bad, keep = [], []
        for c in g.get("channels", []):
            s = brand_of(c.get("name"))
            if fits(zone, s):
                keep.append(c)
            else:
                bad.append((c.get("id"), c.get("name", "")[:70], s))
        if bad:
            total_bad += len(bad)
            print("❌ %s（%s）%d 部里有 %d 部不属于这个系列："
                  % (g.get("name") or gid, zone, len(g.get("channels", [])), len(bad)))
            for cid, name, s in bad:
                print("     %-22s 首词=%s  %s" % (cid, s, name))
            if fix:
                g["channels"] = keep
                changed = True
        else:
            print("✅ %s（%s）%d 部全部对版" % (g.get("name") or gid, zone, len(g.get("channels", []))))

    print("\n系列区 %d 个，混入合计 %d 部" % (zones, total_bad))

    if fix and changed:
        d["version"] = int(d.get("version") or 0) + 1
        d["note"] = (d.get("note") or "") + " | 系列归属自检摘掉混入条目"
        json.dump(d, open(PLAYLIST, "w", encoding="utf-8"), ensure_ascii=False, separators=(",", ":"))
        print("已写回 %s（版本 %s）" % (PLAYLIST, d["version"]))

    if strict and total_bad:
        print("STRICT_FAIL")
        return 1
    print("SERIES_AUDIT_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
