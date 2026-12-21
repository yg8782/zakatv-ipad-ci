#!/usr/bin/env python3
# 清单体检（修正版）
#
# 上一版把 master.m3u8 数成「0 片」——那是多码率主清单，里面只有 #EXT-X-STREAM-INF
# 分支，本来就没有 #EXTINF。不是坏源，也不能判成薄清单（程序里同样不能犯这个错）。
#
# 真正会「播十几秒就顿」的是**媒体清单窗口太短**：清单里覆盖的总时长
# 不够播放器刷一次列表的间隔，一刷新就整段过期，内核跳片 → 时间戳跳 → 音画不同步。
# 所以这里量 window = 所有 #EXTINF 时长之和，以及片数、目标时长。
import json, sys, re, urllib.request, concurrent.futures, collections

UA = {"User-Agent": "ZakaTV-iPad/1.0"}
TIMEOUT = 6
CAP = 256 * 1024


def fetch(url):
    req = urllib.request.Request(url, headers=UA)
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
            data = r.read(CAP)
    except urllib.error.HTTPError as e:
        return {"ok": False, "err": "HTTP %d" % e.code}
    except Exception as e:
        return {"ok": False, "err": type(e).__name__}
    txt = data.decode("utf-8", "replace")
    if not txt.lstrip().startswith("#EXTM3U"):
        return {"ok": False, "err": "非清单"}
    if "#EXT-X-STREAM-INF" in txt:
        return {"ok": True, "kind": "master", "segs": None, "window": None}
    durs = [float(x) for x in re.findall(r"#EXTINF:\s*([0-9.]+)", txt)]
    m = re.search(r"#EXT-X-MEDIA-SEQUENCE:(\d+)", txt)
    td = re.search(r"#EXT-X-TARGETDURATION:(\d+)", txt)
    return {
        "ok": True, "kind": "media",
        "segs": len(durs),
        "window": round(sum(durs), 1),
        "avg": round(sum(durs) / len(durs), 2) if durs else 0,
        "target": int(td.group(1)) if td else None,
        "seq": int(m.group(1)) if m else None,
        "bytes": len(data),
    }


def main(path, out_path="thin-report.json"):
    d = json.load(open(path))
    rows = []
    for g in d["groups"]:
        for ch in g["channels"]:
            for s in ch.get("sources", []):
                u = (s.get("url") or "").strip()
                if not u or s.get("ipv6"):
                    continue
                low = u.lower()
                if not (".m3u8" in low or "playlist" in low or "/hls/" in low):
                    continue
                rows.append((g["name"], ch["name"], u, s.get("label") or ""))

    print("要体检的 HLS 源：%d 条" % len(rows), flush=True)
    out = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
        futs = {ex.submit(fetch, r[2]): r for r in rows}
        for i, f in enumerate(concurrent.futures.as_completed(futs), 1):
            g, ch, u, label = futs[f]
            out.append({"group": g, "channel": ch, "url": u, "label": label, **f.result()})

    ok = [r for r in out if r.get("ok")]
    media = [r for r in ok if r.get("kind") == "media" and r.get("segs")]
    master = [r for r in ok if r.get("kind") == "master"]
    empty = [r for r in ok if r.get("kind") == "media" and not r.get("segs")]

    print("可读 %d / %d ｜ 媒体清单 %d ｜ 主清单(master) %d ｜ 空媒体清单 %d"
          % (len(ok), len(out), len(media), len(master), len(empty)))

    hist = collections.Counter(r["segs"] for r in media)
    print("片数分布：", dict(sorted(hist.items())))
    wh = collections.Counter(r["window"] for r in media)
    print("窗口时长分布（秒:条数）：", dict(sorted(wh.items())[:15]))

    # 「薄」：窗口 < 6 秒（播放器刷一次列表就过期），或只有 1 片
    thin = [r for r in media if r["window"] < 6 or r["segs"] < 2]
    print("\n短窗口源（<6 秒 或 只有 1 片）：%d 条" % len(thin))
    by = collections.defaultdict(list)
    for r in thin:
        by[(r["group"], r["channel"])].append(r)
    for (g, ch), rs in sorted(by.items()):
        print("  %s / %s：%d 条（%s）"
              % (g, ch, len(rs), "、".join("%.1fs/%d片" % (x["window"], x["segs"]) for x in rs)))

    if empty:
        print("\n空媒体清单（没有片，真坏）：%d 条" % len(empty))
        for r in empty:
            print("  %s / %s · %s" % (r["group"], r["channel"], r["url"][:100]))

    json.dump(out, open(out_path, "w"), ensure_ascii=False, indent=1)
    print("\n明细写到 %s" % out_path)


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "Resources/sources.json",
         sys.argv[2] if len(sys.argv) > 2 else "thin-report.json")
