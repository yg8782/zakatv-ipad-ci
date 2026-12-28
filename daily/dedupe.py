#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""清单去重：同一部片被列了两条（短名/全名、大小写差异）时，只留最高画质那条。

只动 vmg_ 开头的点播区（8 大系列 + 女优专区），直播台和 MissAV 一个字不碰。
判重很保守：同组 + 片名归一化后完全相同，或一方是另一方的前缀（长度 ≥18）。

用法：python3 daily/dedupe.py [--dry]
"""
import json
import os
import re
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "sources.json")
DRY = "--dry" in sys.argv


# 片名末尾的「Part 2 / -2 / (1)」这种分段号：序号不同的不是同一部，不能合并。
# 花絮/特辑类后缀：和正片不是同一部，不合并。
EXTRA = ("bts", "behind", "backstage", "teaser", "trailer", "preview", "making of",
         "interview", "bonus", "deleted", "outtake", "compilation", "full scene")


def is_extra(name):
    l = (name or "").lower()
    return any(w in l for w in EXTRA)


SEQ = re.compile(r"(?:part|pt|ep|episode|scene)?\s*[-–—(\[]?\s*\d{1,2}\s*[)\]]?$")


def norm(s):
    t = (s or "").lower()
    t = re.sub(r"[^a-z0-9]+", "", t)
    return t


def seq_tag(s):
    """取出片名尾部序号；没有就空串。有且两方不同就不合并。"""
    t = (s or "").lower().strip()
    t = re.sub(r"(4k|2160p|1080p|720p|hevc|x265|x264|mp4|xxx)\s*-?\s*c?$", "", t).strip()
    m = re.search(r"(?:part|pt|ep|episode|scene)\s*([0-9]{1,2})$", t)
    if m:
        return "p" + m.group(1)
    m = re.search(r"[\s\-–—(\[]([0-9]{1,2})[)\]]?$", t)
    if m:
        return "n" + m.group(1)
    return ""


def qrank(c):
    n = c.get("note") or ""
    for q, v in (("4K", 5), ("2160", 5), ("1440", 4), ("1080", 3), ("720", 2), ("480", 1)):
        if q in n:
            return v
    return 0


def has115(c):
    return any((s.get("url") or "").startswith("c115:") for s in c.get("sources") or [])


def main():
    doc = json.load(open(SRC, encoding="utf-8"))
    removed = 0
    report = []
    for g in doc["groups"]:
        if not g["id"].startswith("vmg_"):
            continue
        ch = g["channels"]
        ns = [norm(c.get("name")) for c in ch]
        parent = list(range(len(ch)))

        def find(x):
            while parent[x] != x:
                parent[x] = parent[parent[x]]
                x = parent[x]
            return x

        def union(a, b):
            ra, rb = find(a), find(b)
            if ra != rb:
                parent[rb] = ra

        for i in range(len(ch)):
            if not ns[i]:
                continue
            for j in range(i + 1, len(ch)):
                a, b = ns[i], ns[j]
                if not b:
                    continue
                if seq_tag(ch[i].get("name")) != seq_tag(ch[j].get("name")):
                    continue
                if is_extra(ch[i].get("name")) != is_extra(ch[j].get("name")):
                    continue
                if a == b or (len(a) >= 18 and len(b) >= 18 and (a in b or b in a)):
                    union(i, j)

        groups = {}
        for i in range(len(ch)):
            groups.setdefault(find(i), []).append(i)
        drop = set()
        for idxs in groups.values():
            if len(idxs) < 2:
                continue
            # 保留的那条必须能播（有 115 直链）；一组里没有可播的就整组不动。
            playable = [i for i in idxs if has115(ch[i])]
            if not playable:
                continue
            keeper = max(playable, key=lambda i: (qrank(ch[i]), len(ch[i].get("name") or "")))
            for i in idxs:
                if i != keeper:
                    drop.add(i)
            report.append((g["id"], [ch[i]["name"][:56] for i in idxs], ch[keeper]["name"][:56]))
        if drop:
            g["channels"] = [c for i, c in enumerate(ch) if i not in drop]
            removed += len(drop)

    print("去掉重复 %d 条，涉及 %d 组" % (removed, len(report)))
    for gid, names, keep in report[:8]:
        print("  %s → 保留 %s" % (gid, keep[:50]))
    if removed and not DRY:
        doc["version"] = int(doc.get("version") or 0) + 1
        doc["updated"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        doc["note"] = (doc.get("note") or "") + " | v%d 同片去重：清掉 %d 条重复" % (doc["version"], removed)
        json.dump(doc, open(SRC, "w", encoding="utf-8"), ensure_ascii=False, separators=(",", ":"))
        print("写入 v%d（%d 区 / %d 台）" % (doc["version"], len(doc["groups"]),
                                         sum(len(x["channels"]) for x in doc["groups"])))
    return 0


if __name__ == "__main__":
    sys.exit(main())
