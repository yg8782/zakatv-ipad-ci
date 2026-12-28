#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""ZakaTV · 每日自动更新（GitHub Actions 每天固定时间跑，也可以本地手跑）

一次跑完四件事：
  1) XXXClub 最新几页（4K 分类 + 1080p 分类）→ 匹配 9 大系列 + 14 位女优
  2) 新片取磁力 / 封面 → 推 115 离线到各自文件夹 → 立刻进清单（磁力可先播）
  3) MissAV 無碼流出 列表 → 新片 → 进 missav_unc 分区
  4) 清单版本 +1，写 daily/sources.json（App 从 jsDelivr / 线上站拿）

去重：清单里已有的磁力指纹（vmg:）跳过；state.seen 记已处理过的种子 id。
115 cookie 走环境变量 C115_COOKIE（格式 UID=..; CID=..; SEID=..; KID=..），不进仓库。

用法: python3 daily/daily.py [--pages 3] [--dry]
"""
import json
import os
import re
import sys
import time
import html
import subprocess
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SRC = os.path.join(HERE, "sources.json")
STATE = os.path.join(HERE, "state.json")
CIDMAP = os.path.join(HERE, "cidmap.json")
COVERS_A = os.path.join(ROOT, "Resources", "covers_a")
COVERS_MAV = os.path.join(ROOT, "Resources", "covers_mav")

UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/124.0 Safari/537.36")
UA115 = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
         "Chrome/122.0.0.0 Safari/537.36 115Browser/27.0.6.3")
XC = "https://xxxclub.to"
# 封面在仓库里的远程地址：包里没有这张图时 App 按它取（1.10.76 / 127）
CDN_COVER = "https://cdn.jsdelivr.net/gh/yg8782/zakatv-ipad-ci@main/Resources/%s/%s"
MAV = "https://missav.ws"
COOKIE = os.environ.get("C115_COOKIE", "").strip()

SERIES = [("blackedraw", "BLACKED RAW"), ("blacked", "BLACKED"),
          ("tushyraw", "TUSHY RAW"), ("tushy", "TUSHY"),
          ("deeper", "DEEPER"), ("vixen", "VIXEN"),
          ("slayed", "SLAYED"), ("milfy", "MILFY"), ("wifey", "WIFEY")]
ACTORS = ["Melissa Stratton", "Sophia Locke", "Angel Youngs", "Jessi Rae",
          "Lexi Luna", "Savvy Suxx", "Amber Moore", "Penny Barber",
          "Isa Bella", "Ambar Lapiedra", "Nicole Vaunt", "Bonni Gee",
          "Azul Hermosa", "Ella Reese"]
MAV_GROUP = "missav_unc"

DRY = "--dry" in sys.argv
PAGES = 3
for a in sys.argv[1:]:
    if a.isdigit():
        PAGES = int(a)

DROP = re.compile(r'\[[^\]]*\]|\([^)]*\)|\b(XXX|MP4|MKV|M4V|P2P|XC|NBQ|WRB|VSEX|WATCH|SITERIP|'
                  r'2160p|4320p|1440p|1080p|720p|480p|4K|8K|UHD|WEB-DL|WEBRip|HEVC|AVC|AAC|INTERNAL)\b', re.I)


def log(*a):
    print(*a, flush=True)


def curl(url, timeout=40, referer=None):
    args = ["curl", "-s", "--max-time", str(timeout), "-A", UA, "--compressed",
            "-H", "Accept-Language: zh-CN,zh;q=0.9"]
    if referer:
        args += ["-e", referer]
    args.append(url)
    try:
        p = subprocess.run(args, capture_output=True)
        return p.stdout.decode("utf-8", "ignore")
    except Exception as e:
        log("curl fail", url[:80], e)
        return ""


# ─────────────────────────── XXXClub ───────────────────────────

LI = re.compile(r"<li>(.*?)</li>", re.S)


def parse_xc_page(h):
    rows, seen = [], set()
    for m in LI.finditer(h):
        blk = m.group(1)
        dm = re.search(r"href=[\"']/torrents/details/(~?\d+)[\"']", blk)
        if not dm:
            continue
        tid = dm.group(1)
        if tid in seen:
            continue
        am = re.search(r"href=[\"']/torrents/details/~?%s[\"'][^>]*>(.*?)</a>" % tid.lstrip("~"), blk, re.S)
        title = html.unescape(re.sub(r"<[^>]+>", " ", am.group(1))) if am else ""
        title = re.sub(r"\s+", " ", title).strip()
        if len(title) < 8:
            continue
        seen.add(tid)
        dm2 = re.search(r"class=[\"'][^\"']*addedtable[^\"']*[\"'][^>]*>([^<]+)<", blk)
        sm = re.search(r"class=[\"'][^\"']*\bsiz\b[^\"']*[\"'][^>]*>([^<]+)<", blk)
        pm = re.search(r"class=[\"']floaterimg[\"'][^>]*src=['\"]([^'\"]+)", blk)
        rows.append({
            "id": tid.lstrip("~"),
            "path": tid,
            "title": title,
            "date_raw": dm2.group(1).strip() if dm2 else "",
            "size": sm.group(1).strip() if sm else "",
            "cover": pm.group(1) if pm else "",
        })
    nxt = None
    for m in re.finditer(r"<a[^>]*title=[\"']Next Page[\"'][^>]*data-no-instant", h):
        am = re.search(r"href=[\"']([^\"']+)", m.group(0))
        if am:
            u = html.unescape(am.group(1))
            nxt = XC + u if u.startswith("/") else u
            break
    return rows, nxt


DATE_RE = re.compile(r"(\d{1,2}) ([A-Z][a-z]{2}) (\d{4})")
MONTHS = dict(Jan="01", Feb="02", Mar="03", Apr="04", May="05", Jun="06",
              Jul="07", Aug="08", Sep="09", Oct="10", Nov="11", Dec="12")


def norm_date(s):
    m = DATE_RE.search(s or "")
    if not m:
        return ""
    return "%s-%s-%02d" % (m.group(3), MONTHS.get(m.group(2), "01"), int(m.group(1)))


def xc_detail(url):
    h = curl(url, timeout=40, referer=XC + "/")
    if not h:
        return {}
    mag = ""
    m = re.search(r"magnet:\?xt=urn:btih:[0-9a-zA-Z]+[^\"'<>\s]*", h)
    if m:
        mag = html.unescape(m.group(0))
    ih = re.search(r"btih:([0-9a-zA-Z]+)", mag).group(1) if mag else ""
    poster = ""
    pm = re.search(r"<img[^>]*class=['\"][^'\"]*detailsposter[^'\"]*['\"][^>]*src=['\"]([^'\"]+)", h)
    if not pm:
        pm = re.search(r"<img[^>]*src=['\"]([^'\"]+)[^'\"]*['\"][^>]*class=['\"][^'\"]*detailsposter", h)
    if pm:
        poster = html.unescape(pm.group(1))
        if poster.startswith("//"):
            poster = "https:" + poster
    return {"magnet": mag, "infohash": ih.lower(), "poster": poster}


def quality_of(title):
    t = title.lower()
    if "4320p" in t or "8k" in t:
        return "8K", 4
    if "2160p" in t or "4k" in t or "uhd" in t:
        return "4K", 3
    if "1440p" in t:
        return "1440P", 2
    if "1080p" in t:
        return "1080P", 1
    if "720p" in t:
        return "720P", 0
    return "HD", 0


def clean_name(t):
    s = DROP.sub(" ", t or "")
    s = re.sub(r"[._\-]+", " ", s)
    s = re.sub(r"\s+", " ", s).strip()
    return s[:90]


def fetch_img(url, dest, referer):
    """下载一张图到 dest，返回 True/False（认 JPEG/PNG 头，别把 HTML 当图存下来）。"""
    tmp = dest + ".part"
    try:
        p = subprocess.run(["curl", "-s", "--max-time", "30", "-A", UA, "-e", referer,
                            "-o", tmp, "-w", "%{http_code}", url], capture_output=True)
        code = (p.stdout or b"").decode("utf-8", "ignore").strip()
        if code != "200" or not os.path.exists(tmp) or os.path.getsize(tmp) < 1500:
            raise ValueError("http " + (code or "?"))
        b = open(tmp, "rb").read(8)
        if not (b[:2] == b"\xff\xd8" or b[:4] == b"\x89PNG"):
            raise ValueError("不是图")
        os.replace(tmp, dest)
        return True
    except Exception as e:
        log("  封面下载失败", url[:70], e)
        try:
            os.remove(tmp)
        except OSError:
            pass
        return False


def bundle_cover(url, dest_dir, filename, referer):
    """把新片封面收进包里（Resources/covers_a / covers_mav），返回 `bundle:<文件名>`。
    下不到就返回 None，调用方回退用远程地址（至少还能显示）。"""
    if not url or not os.path.isdir(os.path.join(ROOT, "Resources")):
        return None
    os.makedirs(dest_dir, exist_ok=True)
    path = os.path.join(dest_dir, filename)
    if os.path.exists(path) and os.path.getsize(path) > 1500:
        return "bundle:" + filename
    if fetch_img(url, path, referer):
        return "bundle:" + filename
    return None


def push115(magnet, cid):
    """推 115 离线。返回 (ok, msg)。"""
    if not COOKIE:
        return False, "no cookie"
    body = urllib.parse.urlencode({"url": magnet, "wp_path_id": cid, "savepath": ""}).encode()
    req = urllib.request.Request(
        "https://115.com/web/lixian/?ct=lixian&ac=add_task_url",
        data=body,
        headers={"Cookie": COOKIE, "User-Agent": UA115, "Referer": "https://115.com/",
                 "Content-Type": "application/x-www-form-urlencoded"},
        method="POST")
    try:
        with urllib.request.urlopen(req, timeout=40) as r:
            d = json.loads(r.read().decode("utf-8", "replace"))
        ok = bool(d.get("state"))
        msg = str(d.get("error_msg") or d.get("msg") or d.get("error") or "")[:100]
        return ok, msg
    except Exception as e:
        return False, repr(e)[:100]


# ─────────────────────────── MissAV ───────────────────────────

def deob(h):
    out = []
    for m in re.finditer(
            r"eval\(function\(p,a,c,k,e,d\).*?\}\('((?:[^'\\]|\\.)*)',(\d+),(\d+),'((?:[^'\\]|\\.)*)'\.split", h):
        p, a, c, k = m.group(1), int(m.group(2)), int(m.group(3)), m.group(4).split("|")

        def repl(mm):
            w = mm.group(0)
            try:
                n = int(w, 36)
            except Exception:
                return w
            return k[n] if n < c and k[n] else w
        out.append(re.sub(r"\b[0-9a-z]+\b", repl, p))
    return out


def mav_fetch(path, need="thumbnail group", tries=4):
    """missav 会间歇性给 Cloudflare 挑战页，换域名 + 重试碰运气，认带内容的真页面。"""
    for i in range(tries):
        for dom in ("missav.ws", "missav.ai", "missav.live"):
            h = curl("https://%s/%s" % (dom, path), timeout=40, referer="https://%s/" % dom)
            if h and "Just a moment" not in h and (need in h):
                return h
        time.sleep(4 + i * 3)
    return ""


def mav_list():
    """抓 missav 無碼流出 列表前两页 → [{slug,title,dur,cover}]"""
    out, seen = [], set()
    for page in (1, 2):
        path = "dm817/uncensored-leak" if page == 1 else "dm817/uncensored-leak?page=%d" % page
        h = mav_fetch(path)
        if not h:
            log("missav list 抓不到 p%d" % page)
            continue
        blocks = re.split(r'<div[^>]*class="thumbnail group"', h)[1:]
        for blk in blocks:
            m = re.search(r'href="https://missav\.(?:ws|ai|live)/([a-z0-9-]+)"', blk)
            if not m:
                continue
            slug = m.group(1)
            if slug in seen:
                continue
            seen.add(slug)
            cov = re.search(r'https://d\.surrit\.com/[^"\s]+/cover-t\.jpg', blk)
            dur = re.search(r">\s*(\d+:\d\d:\d\d)\s*<", blk)
            ti = re.search(r"<a[^>]*>\s*([^<]{3,})\s*</a>\s*</div>", blk)
            alt = re.search(r'title="([^"]{3,})"', blk)
            title = (ti.group(1).strip() if ti else None) or (html.unescape(alt.group(1)) if alt else "")
            out.append({"slug": slug, "title": clean_name(title), "dur": dur.group(1) if dur else "",
                        "cover_t": cov.group(0) if cov else ""})
        log("missav list p%d blocks=%d total=%d" % (page, len(blocks), len(out)))
        time.sleep(0.8)
    return out


def mav_detail(slug):
    h = mav_fetch(slug, need="d.surrit.com")
    if not h:
        return {}
    rel = re.search(r'<time datetime="([^"]+)"', h)
    release = rel.group(1)[:10] if rel else ""
    h1 = re.search(r"<h1[^>]*>(.*?)</h1>", h, re.S)
    title = clean_name(html.unescape(re.sub(r"<[^>]+>", " ", h1.group(1)))) if h1 else ""
    blob = h + " " + " ".join(deob(h))
    uu = re.findall(r"c\.surrit\.com/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})", blob)
    uuid = uu[0] if uu else ""
    return {"release": release, "title": title, "uuid": uuid}


# ─────────────────────────── 主流程 ───────────────────────────

def main():
    doc = json.load(open(SRC, encoding="utf-8"))
    state = json.load(open(STATE, encoding="utf-8"))
    cidmap = json.load(open(CIDMAP, encoding="utf-8"))
    seen = set(state.get("seen") or [])
    pushed = state.setdefault("pushed", {})

    groups = {g["id"]: g for g in doc["groups"]}
    gid_by_name = {g["name"]: g["id"] for g in doc["groups"]}

    # 已有的磁力指纹（清单里所有 vmg: 源）
    have_ih = set()
    for g in doc["groups"]:
        for c in g.get("channels", []):
            for s in c.get("sources", []):
                u = s.get("url") or ""
                if u.startswith("vmg:"):
                    have_ih.add(u[4:].lower())

    log("基线 v%d · %d 区 · 已有磁力 %d 条 · seen %d" %
        (doc["version"], len(doc["groups"]), len(have_ih), len(seen)))

    # ───── 1. XXXClub：抓最新几页 ─────
    cand = {}
    for cat in ("4", "2"):
        url = "%s/torrents/browse/%s/" % (XC, cat)
        for p in range(PAGES):
            h = curl(url, timeout=40, referer=XC + "/")
            if len(h) < 2000:
                log("xc cat%s p%d 抓不到 len=%d" % (cat, p + 1, len(h)))
                break
            rows, nxt = parse_xc_page(h)
            fresh = 0
            for r in rows:
                if r["id"] in seen:
                    continue
                t = r["title"]
                tl = t.lower()
                series = None
                for key, label in SERIES:
                    if tl.startswith(key):
                        series = label
                        break
                actor = None
                for a in ACTORS:
                    if a.lower() in tl:
                        actor = a
                        break
                if not series and not actor:
                    continue
                r = dict(r, series=series, actor=actor, cat=cat, date=norm_date(r["date_raw"]))
                cand[r["id"]] = r
                fresh += 1
            log("xc cat%s p%d rows=%d 新候选 %d" % (cat, p + 1, len(rows), fresh))
            if not nxt:
                break
            url = nxt
            time.sleep(0.4)

    log("本轮候选（未处理过的）%d 条" % len(cand))

    # ───── 2. 详情（拿磁力指纹）─────
    rows_ok = []
    dup_ih = 0
    for i, r in enumerate(cand.values()):
        seen.add(r["id"])
        du = "%s/torrents/details/%s" % (XC, r["path"])
        d = xc_detail(du)
        ih = (d.get("infohash") or "").lower()
        for _try in range(2):
            if ih:
                break
            time.sleep(2.5)
            d = xc_detail(du)
            ih = (d.get("infohash") or "").lower()
        if not ih:
            log("  详情没拿到磁力:", r["title"][:60])
            continue
        if ih in have_ih:
            dup_ih += 1
            continue
        q, rank = quality_of(r["title"])
        r.update(ih=ih, q=q, rank=rank, magnet=d.get("magnet"), poster=d.get("poster"))
        rows_ok.append(r)
        have_ih.add(ih)
        if (i + 1) % 5 == 0:
            log("  详情 %d/%d" % (i + 1, len(cand)))
        time.sleep(0.25)

    log("候选详情到手 %d 条（指纹重复 %d）" % (len(rows_ok), dup_ih))

    # ───── 3. 按区去重（同名已有 → 跳过；批内同名 → 留最高画质）→ 推 115 → 进清单 ─────
    def norm_key(s):
        return re.sub(r"[^a-z0-9]+", "", (s or "").lower())

    n_xc_added = 0
    n_pushed_ok = 0
    for zone_key in [s[1] for s in SERIES] + list(ACTORS):
        zone_name = zone_key if zone_key in gid_by_name else ("⭐ " + zone_key)
        gid = gid_by_name.get(zone_name)
        if not gid:
            continue
        g = groups[gid]
        existing = {norm_key(c.get("name") or "") for c in g["channels"]}
        rows = [r for r in rows_ok if (r.get("series") == zone_key) or (r.get("actor") == zone_key)]
        if not rows:
            continue
        best = {}
        for r in rows:
            k = norm_key(clean_name(r["title"]))
            if k in existing:
                continue
            if k not in best or r["rank"] > best[k]["rank"]:
                best[k] = r
        for r in best.values():
            ih = r["ih"]
            cid = cidmap.get(zone_key)
            if cid and r.get("magnet"):
                pk = "%s|%s" % (ih, zone_key)
                if pk not in pushed or pushed[pk].get("state") == "fail":
                    if DRY:
                        log("  [dry] 推115", zone_key, r["title"][:50])
                    else:
                        ok, msg = push115(r["magnet"], cid)
                        if not ok and "已存在" in (msg or ""):
                            ok, msg = True, "已存在"
                        pushed[pk] = {"at": time.strftime("%Y-%m-%d %H:%M"),
                                      "folder": zone_key, "title": r["title"][:90],
                                      "state": "pushed" if ok else "fail", "msg": msg}
                        if ok:
                            n_pushed_ok += 1
                        else:
                            log("  115 推送失败", zone_key, msg)
                        time.sleep(3.0)
            ch = {
                "id": "vmgv_" + ih[:16],
                "name": clean_name(r["title"]),
                "sources": [{"url": "vmg:" + ih, "verified": True,
                             "label": "磁力 · %s" % r["q"]}],
                "note": "%s · %s · %s · %s" % (zone_name.replace("⭐ ", ""), r.get("date") or "",
                                              r["q"], r.get("size") or ""),
            }
            if r.get("poster"):
                # 新片封面收进包里（covers_a/fill_<指纹>.jpg），装包后离线也能看；下不到才留远程地址
                fn = "fill_%s.jpg" % ih[:16]
                bc = bundle_cover(r["poster"], COVERS_A, fn, XC + "/torrents/details/%s" % r["path"])
                ch["cover"] = bc or r["poster"]
                if bc:
                    # 同一个文件再给一个远程地址：装着的旧包里没这张图时按它取
                    ch["coverRemote"] = CDN_COVER % ("covers_a", fn)
            if r.get("date"):
                ch["released"] = r["date"]
            if any(c["id"] == ch["id"] for c in g["channels"]):
                continue
            g["channels"].insert(0, ch)
            n_xc_added += 1
    log("XXXClub 进清单 %d 条 · 推 115 成功 %d 条" % (n_xc_added, n_pushed_ok))

    # ───── 3. MissAV 新片 ─────
    mg = groups.get(MAV_GROUP)
    mav_added = []
    if mg is not None:
        have_ids = {c["id"] for c in mg["channels"]}
        lst = mav_list()
        log("missav 列表 %d 条" % len(lst))
        todo = [x for x in lst if ("mav_" + x["slug"]) not in have_ids]
        log("missav 新片 %d 条" % len(todo))
        for x in todo[:20]:
            d = mav_detail(x["slug"])
            if not d.get("uuid"):
                log("  详情没解出流:", x["slug"])
                continue
            u = d["uuid"]
            srcs = [
                {"url": "https://c.surrit.com/%s/1080p/video.m3u8" % u, "verified": True, "label": "1080P"},
                {"url": "https://c.surrit.com/%s/720p/video.m3u8" % u, "verified": True, "label": "720P"},
            ]
            note = "無碼流出"
            if d.get("release"):
                note += " · " + d["release"]
            if x.get("dur"):
                note += " · " + x["dur"]
            note += " · 1080P"
            cov_url = "https://d.surrit.com/%s/cover-n.jpg" % x["slug"]
            mfn = "mav_%s.jpg" % x["slug"]
            bc = bundle_cover(cov_url, COVERS_MAV, mfn, MAV + "/")
            ch = {
                "id": "mav_" + x["slug"],
                "name": d.get("title") or x.get("title") or x["slug"],
                "sources": srcs,
                "note": note,
                "added": -(len(mav_added) + 1),
                "cover": bc or cov_url,
            }
            if bc:
                ch["coverRemote"] = CDN_COVER % ("covers_mav", mfn)
            if d.get("release"):
                ch["released"] = d["release"]
            mg["channels"].insert(0, ch)
            mav_added.append(x["slug"])
            log("  missav 新增:", x["slug"], (d.get("release") or ""), len(d.get("title") or ""))
            time.sleep(0.3)

    # ───── 4. 写回 ─────
    total_added = n_xc_added + len(mav_added)
    if total_added == 0:
        log("今天没有新片，清单不动")
    else:
        doc["version"] = int(doc.get("version") or 0) + 1
        doc["updated"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        doc["note"] = (doc.get("note") or "") + \
            " | v%d 每日自动更新：XXXClub 新片 %d 部、MissAV 新片 %d 部" % (
                doc["version"], n_xc_added, len(mav_added))
        if not DRY:
            json.dump(doc, open(SRC, "w", encoding="utf-8"), ensure_ascii=False, separators=(",", ":"))
        log("写入 v%d（%d 区 / %d 台）%s" % (
            doc["version"], len(doc["groups"]),
            sum(len(g["channels"]) for g in doc["groups"]), " [dry]" if DRY else ""))

    state["seen"] = sorted(seen)
    state["last"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    state["last_result"] = {"v": doc["version"], "xc": n_xc_added, "mav": len(mav_added),
                            "pushed115": n_pushed_ok}
    if not DRY:
        json.dump(state, open(STATE, "w", encoding="utf-8"), ensure_ascii=False, indent=0)
    log("DONE", json.dumps(state["last_result"], ensure_ascii=False))


if __name__ == "__main__":
    main()
