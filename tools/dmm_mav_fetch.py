#!/usr/bin/env python3
"""MissAV 区封面：按番号去 DMM 官网取各自官方封面（pl.jpg 800 宽）。

规则（本轮实测，勿凭记忆改）：
  PRED-895  → digital/video/pred00895/pred00895pl.jpg          ← 无前缀 + 5 位补零
  START-672 → digital/video/1start00672/1start00672pl.jpg      ← 带 1 前缀
  OKZ-102   → digital/video/1okz00102/1okz00102pl.jpg
  DLDSS-534 → digital/video/1dldss00534/1dldss00534pl.jpg
  HAWA-391  → digital/video/1hawa00391/1hawa00391pl.jpg
  KING-346  → digital/video/1king00346/1king00346pl.jpg
  WO-027    → digital/video/1wo00027/1wo00027pl.jpg
不存在的 cid 一律 302 → now_printing.jpg（19378 字节占位），按体积判掉。
素人/无码専用厂牌（mium 部分、siro、skmj、umd、jrze、instv…）DMM 不上架，取不到就保留原图。

用法：
  python3 tools/dmm_mav_fetch.py            # 全量（断点续跑，已下过的不再下）
  python3 tools/dmm_mav_fetch.py --limit 50 # 先跑 50 部试水
"""
import json, os, re, sys, time, urllib.request
import concurrent.futures as cf

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "Resources", "sources.json")
OUT = os.path.join(ROOT, "work", "dmm_covers")
MAP = os.path.join(ROOT, "work", "dmm_map.json")
UA = "Mozilla/5.0 (iPad; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15"
MIN_BYTES = 20000          # 占位图 19378，真图 140KB+
PLACEHOLDER_MAX = 20000


def code_of(cid):
    m = re.match(r"mav_([a-z0-9]+)-(\d+)-", cid)
    return (m.group(1), m.group(2)) if m else None


def cid_candidates(p, n):
    base5 = f"{p}{n.zfill(5)}"
    out = [base5]
    if n != n.zfill(5):
        out.append(f"{p}{n}")
    out.append("1" + base5)
    if n != n.zfill(5):
        out.append("1" + p + n)
    return out


def fetch(url, timeout=15):
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Referer": "https://www.dmm.co.jp/"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        if r.status != 200:
            return None
        return r.read()


def work(item):
    ch_id, (p, n) = item
    dst = os.path.join(OUT, ch_id + ".jpg")
    if os.path.exists(dst) and os.path.getsize(dst) > MIN_BYTES:
        return (ch_id, "cached", os.path.getsize(dst), None)
    for cid in cid_candidates(p, n):
        url = f"https://pics.dmm.co.jp/digital/video/{cid}/{cid}pl.jpg"
        try:
            b = fetch(url)
        except Exception as e:
            b = None
        if not b or len(b) <= PLACEHOLDER_MAX:
            continue
        with open(dst, "wb") as f:
            f.write(b)
        return (ch_id, "hit", len(b), cid)
    return (ch_id, "miss", 0, None)


def main():
    limit = None
    if "--limit" in sys.argv:
        limit = int(sys.argv[sys.argv.index("--limit") + 1])
    d = json.load(open(SRC))
    g = [x for x in d["groups"] if x.get("id") == "missav_unc"][0]
    items = []
    for c in g["channels"]:
        code = code_of(c["id"])
        if code:
            items.append((c["id"], code))
    if limit:
        items = items[:limit]
    os.makedirs(OUT, exist_ok=True)
    old = {}
    if os.path.exists(MAP):
        try:
            old = json.load(open(MAP))
        except Exception:
            old = {}
    stat = {"hit": 0, "miss": 0, "cached": 0, "err": 0}
    with cf.ThreadPoolExecutor(6) as ex:
        for i, (ch_id, kind, sz, cid) in enumerate(ex.map(work, items), 1):
            stat[kind if kind in stat else "err"] += 1
            if kind == "hit":
                old[ch_id] = cid
            elif kind == "miss":
                old.pop(ch_id, None)
            if i % 100 == 0:
                print(f"[{i}/{len(items)}] hit={stat['hit']} miss={stat['miss']} cached={stat['cached']}", flush=True)
                json.dump(old, open(MAP, "w"), ensure_ascii=False, indent=0)
    json.dump(old, open(MAP, "w"), ensure_ascii=False, indent=0)
    print("DONE", json.dumps(stat, ensure_ascii=False), "mapped=", len(old))


if __name__ == "__main__":
    main()
