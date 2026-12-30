#!/usr/bin/env python3
"""全区全台自检（1.10.103 / 154 用）

对着 Resources/sources.json 里的每一个区、每一台，按 App 起播时的方式真发一次请求：
  · YouTube 台   → 问解析库要当前直链 → 拉清单 → 拉一片测速
  · 网关台       → 拼 live.php 入口 → 跟随 302 → 拉清单/首包测速
  · 普通 m3u8/ts → 直接拉清单 + 首片测速
  · 磁力 / 115   → 沙箱没有 App 内登录态和做种人，标记 SKIP（真机才能测）

产出：selfcheck_154.json（明细）+ 屏幕上的分区汇总。
注意：沙箱出口 IP 跟 iPad 不在一条网上，台湾/成人那批源的结果只能当参考。
"""
import json, re, socket, ssl, sys, time, urllib.parse, urllib.request
from concurrent.futures import ThreadPoolExecutor

ROOT = "/var/deepbot/sessions/727390837/ws/work/zakatv-ci"
SRC = ROOT + "/Resources/sources.json"

CFG = json.load(open(ROOT + "/Resources/app-config.json", encoding="utf-8"))
GW_BASE = CFG["gw_base"]                      # http://.../fytv/live.php?uid=..&id=
GW_YT = CFG["gw_yt"]                          # .../records?filter=key=%22
UA = "ZakaTV-iPad/1.0"
TIMEOUT = 9.0

# 沙箱里测不了的类型
SKIP_GROUPS = ("vmg_",)          # 磁力：靠做种人，沙箱不是那个网络
npages = 0


def http_get(url, timeout=TIMEOUT, maxbytes=200_000):
    """返回 (状态码, 类型, 花费秒, 前若干字节, 错误)"""
    t0 = time.time()
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            data = r.read(maxbytes)
            return r.status, r.headers.get("content-type", ""), time.time() - t0, data, None
    except urllib.error.HTTPError as e:
        try:
            body = e.read(200)
        except Exception:
            body = b""
        return e.code, e.headers.get("content-type", "") if e.headers else "", time.time() - t0, body, None
    except Exception as e:
        return 0, "", time.time() - t0, b"", type(e).__name__ + ":" + str(e)[:80]


def is_yt(gw):
    if gw.startswith("yt|"):
        return True
    g = gw.split("|", 1)[0]
    return g in ("yt",) or g.startswith("yt_") or g.startswith("yt-")


def split_gw(gw):
    g = gw[3:] if gw.startswith("yt|") else gw
    if "|" in g:
        a, b = g.split("|", 1)
        try:
            return int(a), b
        except ValueError:
            return 3, g
    return 3, g


def yt_base(gw):
    s, ident = split_gw(gw)
    url = GW_YT + ident + "&s=" + str(s)
    st, _, _, data, err = http_get(url, timeout=8, maxbytes=20000)
    if err or st != 200:
        return None, "解析库 %s %s" % (st, err or "")
    try:
        items = json.loads(data).get("items") or []
        if not items:
            return None, "解析库无记录"
        return items[0]["base"], None
    except Exception as e:
        return None, "解析库返回不是 JSON（%s）" % e


def probe(first, url=None):
    """测一条清单：能不能拿到 #EXTM3U、首片能不能拉、多快"""
    st, ctype, sec, data, err = http_get(url)
    if err:
        return {"status": "fail", "why": "连不上·" + err.split(":")[0], "sec": round(sec, 2)}
    if st != 200:
        return {"status": "fail", "why": "HTTP %d" % st, "sec": round(sec, 2)}
    if b"#EXTM3U" not in data[:2000]:
        return {"status": "fail", "why": "不是清单（%s / %d 字节）" % (ctype[:24], len(data)),
                "sec": round(sec, 2)}
    # 拉第一片
    txt = data.decode("utf-8", "ignore")
    seg = None
    for line in txt.splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            seg = line
            break
    if not seg:
        return {"status": "ok", "why": "清单空", "sec": round(sec, 2)}
    segurl = urllib.parse.urljoin(url, seg)
    sst, _, ssec, sdata, serr = http_get(segurl, timeout=TIMEOUT, maxbytes=400_000)
    if serr or sst != 200 or not sdata:
        return {"status": "fail", "why": "首片不通（%s %s）" % (sst, serr or ""), "sec": round(sec, 2)}
    kbps = int(len(sdata) * 8 / max(ssec, 0.05) / 1000)
    return {"status": "ok" if kbps >= 300 else "slow",
            "why": "首片 %dKB / %.2fs = %d kbps" % (len(sdata) // 1024, ssec, kbps),
            "sec": round(sec, 2), "kbps": kbps, "seg_sec": round(ssec, 2)}


def check(ch, group):
    name = ch.get("name") or ch.get("id")
    gw = ch.get("gw") or ""
    sources = [s.get("url") for s in (ch.get("sources") or []) if s.get("url")]
    item = {"group": group, "name": name, "id": ch.get("id"), "gw": gw, "kind": ""}

    if any(u.startswith("vmg:") for u in sources):
        item.update(kind="磁力", status="skip", why="靠做种人，沙箱不是那条网")
        return item
    if any(u.startswith("c115:") for u in sources):
        item.update(kind="115云盘", status="skip", why="要 App 内 115 登录态")
        return item

    if gw and is_yt(gw):
        item["kind"] = "youtube"
        base, why = yt_base(gw)
        if not base:
            item.update(status="fail", why=why)
            return item
        left = None
        m = re.search(r"/expire/(\d+)", base)
        if m:
            left = int(m.group(1)) - time.time()
        item["expire_min"] = int(left / 60) if left is not None else None
        r = probe(None, base)
        item.update(r)
        if left is not None and left < 300:
            item.update(status="fail", why="直链剩 %d 分钟，快过期" % (left / 60))
        return item

    if gw:
        item["kind"] = "网关"
        s, ident = split_gw(gw)
        url = GW_BASE + ident + "&s=" + str(s)
        r = probe(None, url)
        item.update(r)
        return item

    # 普通直链
    http_src = [u for u in sources if u.startswith("http")]
    if not http_src:
        item.update(kind="裸流/其它", status="skip", why="非 HTTP（" + ",".join(u.split(":")[0] for u in sources) + "）")
        return item
    item["kind"] = "直链"
    # 多源取第一条能用的
    worst = None
    for u in http_src[:2]:
        r = probe(None, u)
        if r["status"] in ("ok", "slow"):
            item.update(r)
            item["url"] = u[:120]
            return item
        worst = r
    item.update(worst)
    item["url"] = http_src[0][:120]
    return item


def main():
    pl = json.load(open(SRC, encoding="utf-8"))
    jobs = []
    for g in pl["groups"]:
        gid = g.get("id", "")
        chs = g.get("channels", [])
        if gid.startswith(SKIP_GROUPS):
            for ch in chs[:3]:
                jobs.append((ch, gid, g.get("name")))
            continue
        # 点播大区（两千多部）只抽样：取前 6 部
        take = chs if len(chs) <= 60 else chs[:6]
        for ch in take:
            jobs.append((ch, gid, g.get("name")))

    print("共 %d 个台要测（磁力/115 只登记不测）" % len(jobs), flush=True)
    out = []
    with ThreadPoolExecutor(max_workers=8) as ex:
        futs = [ex.submit(check, ch, gid) for ch, gid, _ in jobs]
        for i, f in enumerate(futs, 1):
            try:
                out.append(f.result())
            except Exception as e:
                out.append({"status": "fail", "why": "脚本异常 " + str(e)[:60]})
            if i % 20 == 0:
                print("  已测 %d/%d" % (i, len(jobs)), flush=True)

    json.dump(out, open(ROOT + "/selfcheck_154.json", "w", encoding="utf-8"),
              ensure_ascii=False, indent=1)

    # 分区汇总
    print("\n===== 分区结果 =====")
    by = {}
    for r in out:
        by.setdefault(r.get("group", "?"), []).append(r)
    for gid, rs in by.items():
        ok = sum(1 for r in rs if r["status"] == "ok")
        slow = sum(1 for r in rs if r["status"] == "slow")
        skip = sum(1 for r in rs if r["status"] == "skip")
        fail = sum(1 for r in rs if r["status"] == "fail")
        print("%-22s 测%3d  通%3d  慢%2d  死%3d  跳过%2d" % (gid, len(rs) - skip, ok, slow, fail, skip))

    print("\n===== 死的 / 慢的（按原因归堆）=====")
    reasons = {}
    for r in out:
        if r["status"] in ("fail", "slow"):
            why = re.sub(r"\d+", "N", r.get("why", ""))[:60]
            reasons.setdefault(why, []).append("%s/%s" % (r.get("group"), r.get("name")))
    for why, items in sorted(reasons.items(), key=lambda x: -len(x[1])):
        print("%3d 台  %s" % (len(items), why))
        print("        ", " · ".join(items[:5]))


if __name__ == "__main__":
    main()
