#!/usr/bin/env python3
# 抽样播放自检：对指定分组的每台第 1 条源，真拉一次流、解出视频帧才算「能播」。
# 只用来核对「哪些台此刻真有流」，不写进任何交付文件。
import json, sys, subprocess, time, concurrent.futures, collections, shutil

FF = shutil.which("ffmpeg") or "ffmpeg"
UA = "ZakaTV-iPad/1.0"


def probe_one(item):
    group, ch, url = item
    t0 = time.time()
    cmd = [
        FF, "-hide_banner", "-nostdin", "-loglevel", "error",
        "-user_agent", UA,
        "-rw_timeout", "15000000",
        "-i", url,
        "-t", "3", "-map", "0:v:0", "-c", "copy", "-f", "null", "-",
    ]
    try:
        p = subprocess.run(cmd, capture_output=True, timeout=18)
        ok = p.returncode == 0
        err = p.stderr.decode("utf-8", "replace").strip().splitlines()
        err = err[-1][:110] if err else ""
    except subprocess.TimeoutExpired:
        ok, err = False, "超时 18s"
    return {"group": group, "channel": ch, "url": url, "ok": ok,
            "sec": round(time.time() - t0, 2), "err": "" if ok else err}


def main():
    path, limit = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 12
    d = json.load(open(path))
    items = []
    for g in d["groups"]:
        for ch in g["channels"][:limit]:
            srcs = [s for s in ch.get("sources", [])
                    if (s.get("url") or "").strip() and not s.get("ipv6")]
            if srcs:
                items.append((g["name"], ch["name"], srcs[0]["url"].strip()))
    print("抽样 %d 台（每区前 %d 台，各取第 1 条源）" % (len(items), limit), flush=True)

    out = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=5) as ex:
        for i, r in enumerate(ex.map(probe_one, items), 1):
            out.append(r)
            mark = "✔" if r["ok"] else "✘"
            print("%2d/%d %s %-6.1fs %s / %s" % (i, len(items), mark, r["sec"], r["group"], r["channel"]), flush=True)

    ok = [r for r in out if r["ok"]]
    print("\n能出画面 %d / %d" % (len(ok), len(out)))
    if ok:
        ok.sort(key=lambda r: r["sec"])
        print("最快：%s（%.1fs） 最慢：%s（%.1fs）"
              % (ok[0]["channel"], ok[0]["sec"], ok[-1]["channel"], ok[-1]["sec"]))
    bad = [r for r in out if not r["ok"]]
    if bad:
        print("\n此刻没出画面 %d 台：" % len(bad))
        for r in bad:
            print("  %s / %s · %s" % (r["group"], r["channel"], r["err"]))
    json.dump(out, open("sample-report.json", "w"), ensure_ascii=False, indent=1)


if __name__ == "__main__":
    main()
