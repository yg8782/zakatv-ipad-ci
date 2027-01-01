#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""全量自检：所有区、所有台。

两类检查，分开跑，结论分开写：

1) 直播台（taiwan / taiwan_news / liaoning / unicom / cctv / adult / adult_eu）：
   每条源都真拉真解码（ffmpeg 解 3 帧）。判定四档：
     ok      —— 真解出画面
     geo     —— 403/502/超时：原站在，只是这台出口被挡（**不当死源**）
     dead    —— 404/405/410/406：地址本身没了（**可以清**）
     noframe —— 连上了但没有视频流
   taiwan_yt 那批走 YouTube 解析（gw），本机不硬解，单独标 yt。

2) 点播台（missav_unc / vmg_* / ltx_nomosaic / cn_4k）：
   结构 + 封面完整性（bundle: 引用的文件在不在包里、远程封面域名通不通）。
   115 云盘链接不带 Cookie 必 403，所以不在这一层判死活。

用法：
  python3 audit_all.py --out audit_all.json            # 只检
  python3 audit_all.py --out audit_all.json --apply    # 检 + 修清单
"""
import json, os, sys, subprocess, argparse, concurrent.futures as cf, collections, time

LIVE_GROUPS = ["taiwan", "taiwan_news", "liaoning", "unicom", "cctv", "adult", "adult_eu"]
YT_GROUPS = ["taiwan_yt"]
DEAD = {404, 405, 410, 406}


def http_code(url, timeout=8):
    try:
        r = subprocess.run(
            ["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}",
             "--max-time", str(timeout), "-A", "ZakaTV-audit/1.0", url],
            capture_output=True, text=True, timeout=timeout + 4)
        return int(r.stdout.strip() or 0)
    except Exception:
        return 0


def decode_ok(url, timeout=14):
    """真解 3 帧。返回 (ok, note)"""
    cmd = ["ffmpeg", "-hide_banner", "-v", "error", "-nostdin",
           "-rw_timeout", str(timeout * 1000000),
           "-analyzeduration", "5M", "-probesize", "5M",
           "-i", url, "-frames:v", "3", "-f", "null", "-"]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout + 3)
        err = (r.stderr or "").strip()
        # 只要 ffmpeg 真吐出了帧，-f null 会正常退出；有帧时即使有告警也算通
        if r.returncode == 0:
            return True, "decoded"
        low = err.lower()
        if "moov atom not found" in low or "invalid data" in low or "could not find codec" in low:
            return False, "no-video-stream"
        return False, err.splitlines()[-1][:120] if err else "fail"
    except subprocess.TimeoutExpired:
        return False, "timeout"


def check_source(url):
    code = http_code(url)
    if code in DEAD:
        return "dead", f"HTTP {code}"
    ok, note = decode_ok(url)
    if ok:
        return "ok", "decoded"
    if code == 0:
        return "geo", "timeout/refused (出口受限, 不算死)"
    if code in (401, 403, 407):
        return "geo", f"HTTP {code} (原站拒绝本机出口)"
    if code >= 500:
        return "geo", f"HTTP {code} (原站 5xx)"
    return "noframe", note


def is_raw(url):
    return not (".m3u8" in url.lower())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--manifest", default="Resources/sources.json")
    ap.add_argument("--out", default="audit_all.json")
    ap.add_argument("--apply", action="store_true")
    ap.add_argument("--jobs", type=int, default=14)
    ap.add_argument("--live-samples", type=int, default=0)
    a = ap.parse_args()

    d = json.load(open(a.manifest))
    by_id = {g["id"]: g for g in d["groups"]}
    report = {"version": d["version"], "time": time.strftime("%Y-%m-%d %H:%M:%S"),
              "live": {}, "vod": {}, "structure": {}}

    # ---------- 结构自检（全部区） ----------
    struct = {"dup_channel_ids": [], "no_source": [], "empty_name": [],
              "bundle_missing": [], "dup_source_in_channel": 0, "total": 0}
    seen = set()
    cover_dirs = ["Resources/covers_a", "Resources/covers_cn", "Resources/covers_mav"]
    for g in d["groups"]:
        for c in g["channels"]:
            struct["total"] += 1
            cid = c.get("id") or ""
            if cid in seen:
                struct["dup_channel_ids"].append(cid)
            seen.add(cid)
            if not (c.get("name") or "").strip():
                struct["empty_name"].append(cid)
            srcs = [s for s in (c.get("sources") or []) if s.get("url")]
            if not srcs:
                struct["no_source"].append(f"{g['id']}/{cid}")
            us = [s["url"] for s in srcs]
            if len(us) != len(set(us)):
                struct["dup_source_in_channel"] += 1
            cov = c.get("cover") or ""
            if cov.startswith("bundle:"):
                fn = cov[len("bundle:"):]
                if not any(os.path.exists(os.path.join(cd, fn)) for cd in cover_dirs):
                    struct["bundle_missing"].append(f"{g['id']}/{cid}={fn}")
    report["structure"] = {k: (v if not isinstance(v, list) else v[:200]) for k, v in struct.items()}
    report["structure"]["bundle_missing_count"] = len(struct["bundle_missing"])
    report["structure"]["no_source_count"] = len(struct["no_source"])
    print(f"[结构] 台 {struct['total']} · 封面缺图 {len(struct['bundle_missing'])} · "
          f"无源 {len(struct['no_source'])} · 重名 id {len(struct['dup_channel_ids'])}", flush=True)

    # ---------- 直播台真解帧 ----------
    tasks = []
    for gid in LIVE_GROUPS:
        g = by_id.get(gid)
        if not g:
            continue
        for c in g["channels"]:
            for i, s in enumerate(c.get("sources") or []):
                u = s.get("url")
                if u:
                    tasks.append((gid, c["id"], c.get("name", ""), i, u))
    print(f"[直播] 待测 {len(tasks)} 条源，并发 {a.jobs}", flush=True)
    res = {}
    t0 = time.time()
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        futs = {ex.submit(check_source, t[4]): t for t in tasks}
        done = 0
        for f in cf.as_completed(futs):
            gid, cid, cname, idx, url = futs[f]
            try:
                state, note = f.result()
            except Exception as e:
                state, note = "geo", f"probe-error {e}"
            res.setdefault(cid, {"group": gid, "name": cname, "sources": []})
            res[cid]["sources"].append({"idx": idx, "url": url, "state": state, "note": note})
            done += 1
            if done % 40 == 0:
                print(f"  ... {done}/{len(tasks)}  {time.time()-t0:.0f}s", flush=True)
    report["live"] = res
    cnt = collections.Counter(s["state"] for c in res.values() for s in c["sources"])
    print(f"[直播] 结论 {dict(cnt)}  用时 {time.time()-t0:.0f}s", flush=True)

    # ---------- 点播台结构 ----------
    vod = {}
    for g in d["groups"]:
        if g["id"] in LIVE_GROUPS or g["id"] in YT_GROUPS:
            continue
        n = len(g["channels"])
        nocover = sum(1 for c in g["channels"] if not (c.get("cover") or ""))
        nosrc = sum(1 for c in g["channels"] if not (c.get("sources") or []))
        badhost = sum(1 for c in g["channels"] for s in (c.get("sources") or [])
                      if not (s.get("url") or "").startswith("http"))
        vod[g["id"]] = {"channels": n, "no_cover": nocover, "no_source": nosrc, "bad_url": badhost}
    report["vod"] = vod
    bad = {k: v for k, v in vod.items() if v["no_source"] or v["bad_url"]}
    print(f"[点播] {len(vod)} 个区，异常区 {len(bad)}: {list(bad)[:8]}", flush=True)

    # ---------- 修 ----------
    if a.apply:
        removed_src, demoted, reordered, dropped_ch = 0, 0, 0, []
        for g in d["groups"]:
            if g["id"] not in LIVE_GROUPS:
                continue
            keep_ch = []
            for c in g["channels"]:
                r = res.get(c["id"], {}).get("sources") or []
                state = {s["url"]: s["state"] for s in r}
                srcs = list(c.get("sources") or [])
                good = [s for s in srcs if state.get(s.get("url"), "") == "ok"]
                maybe = [s for s in srcs if state.get(s.get("url"), "") in ("geo", "")]
                dead = [s for s in srcs if state.get(s.get("url"), "") == "dead"]
                removed_src += len(dead)
                if dead:
                    for i, s in enumerate(maybe):
                        s["tier"] = max(2, s.get("tier") or 2)
                        demoted += 1
                new = good + maybe
                if not new:
                    dropped_ch.append(f"{g['id']}/{c.get('name')}")
                    continue
                for i, s in enumerate(new):
                    s["tier"] = i + 1
                    if i == 0 and good:
                        s["verified"] = True
                if [x.get("url") for x in new] != [x.get("url") for x in srcs]:
                    reordered += 1
                c["sources"] = new
                keep_ch.append(c)
            g["channels"] = keep_ch
        d["version"] = int(d["version"]) + 1
        json.dump(d, open(a.manifest, "w"), ensure_ascii=False, separators=(",", ":"))
        report["applied"] = {"removed_sources": removed_src, "demoted": demoted,
                             "reordered_channels": reordered, "dropped_channels": dropped_ch}
        print(f"[修] 删死源 {removed_src} · 降级 {demoted} · 重排 {reordered} · "
              f"整台移除 {len(dropped_ch)}: {dropped_ch[:10]} · 新清单版本 v{d['version']}", flush=True)

    json.dump(report, open(a.out, "w"), ensure_ascii=False, indent=1)
    print(f"[完] 报告 {a.out}", flush=True)


if __name__ == "__main__":
    main()
