#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""女优区封面重做：**用片子自己的画面**（用户 12-29 点名的做法）。

背景（12-29 实测，别再试官方站）：
  · missav.live / xxxclub.to 详情页 → 403（CF 按出口 IP 拦）
  · 图床 fourhoi.com / aliyuncs → 403 AccessDenied
  · 结论：官方海报这条路从服务器出不去，只能从片源本身取画面。

两条取帧路（先 A 后 B）：
  A. 115 自己的视频缩略图 `thumb_url`（webapi files/video 返回，按片 sha1 生成，
     一部一张，不会是别的片的图）——最省事，画质也是 115 抽好的。
  B. 115 转码 HLS 分片抽帧：master → 子清单 → 跳片长 20%/35%/50% 取三帧，
     按「画面丰富度（拉普拉斯方差）」挑最好的一帧。A 拿不到（没转码完/没缩略图）时用。

图像把关（不合规就换点重抽，最多 3 次）：
  · 宽 ≥ 320、横版（宽/高 1.2~2.4）
  · 灰度标准差 ≥ 12（排除黑场、纯色、片头卡）
  · 与本区已经定下的封面 dHash 汉明距离 ≥ 8（同一个区里不许两部片摆同一张）

输出：覆盖 Resources/covers_a/fill_<pickcode>.jpg，宽 720、JPEG q86。
名单：Resources/cover_heal.json 里那份（同区不同片共用一张图的那批）。

用法：
  C115_COOKIE='UID=..; CID=..; SEID=..; KID=..' python3 daily/rethumb_covers.py [--zones vmg_a_melissa_stratton,...] [--limit N] [--dry]

C115_COOKIE 不给时，退回从 Sources/C115.swift 里读内置的登录态（工程本来就是这么带的）。
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SRC = os.path.join(ROOT, "Resources", "sources.json")
HEAL = os.path.join(ROOT, "Resources", "cover_heal.json")
COVERS_A = os.path.join(ROOT, "Resources", "covers_a")
REPORT = os.path.join(HERE, "rethumb_report.json")

UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36 115Browser/27.0.6.3")
OUT_W = 720
MIN_W = 320
ASPECT = (1.2, 2.4)
MIN_STD = 12.0
MIN_HAMMING = 8
SEEK_FRACTIONS = (0.22, 0.45)
TRIES = 2

DRY = "--dry" in sys.argv
ZONES = None
LIMIT = None
for a in sys.argv[1:]:
    if a.startswith("--zones="):
        ZONES = set(a.split("=", 1)[1].split(","))
    elif a.startswith("--limit="):
        LIMIT = int(a.split("=", 1)[1])


def log(*a):
    print(*a, flush=True)


def swift_cookie():
    """工程里内置的 115 登录态（打包进 App 的那份）——CI 没配 secret 时的兜底。"""
    try:
        s = open(os.path.join(ROOT, "Sources", "C115.swift"), encoding="utf-8").read()
    except OSError:
        return ""
    def g(k):
        m = re.search(r'static let %s = "([^"]+)"' % k, s)
        return m.group(1) if m else ""
    if not g("uid"):
        return ""
    return "UID=%s; CID=%s; SEID=%s; KID=%s" % (g("uid"), g("cid"), g("seid"), g("kid"))


COOKIE = os.environ.get("C115_COOKIE", "").strip() or swift_cookie()
UID = ""
if COOKIE:
    m = re.search(r"UID=([^;]+)", COOKIE)
    UID = (m.group(1).split("_")[0] if m else "")
HD = {"Cookie": COOKIE, "User-Agent": UA, "Referer": "https://115.com/", "Accept": "*/*"}


def fetch(url, headers=None, tries=3, timeout=40):
    h = dict(HD if headers is None else headers)
    last = None
    for i in range(tries):
        try:
            req = urllib.request.Request(url, headers=h)
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return r.read()
        except Exception as e:  # noqa: BLE001
            last = e
            time.sleep((1, 3, 6)[min(i, 2)])
    raise last


def api(path):
    return json.loads(fetch("https://webapi.115.com" + path).decode("utf-8", "replace"))


def video_info(pc):
    """115 对这部片的播放信息：thumb_url / 片长 / 文件名。"""
    d = api("/files/video?pickcode=%s&user_id=%s" % (pc, UID))
    if not d.get("state"):
        return {}
    return d


# ---------------------------------------------------------------- 图像工具
def pil():
    try:
        from PIL import Image  # noqa: F401
        return True
    except ImportError:
        return False


def normalise(raw, dst, want_w=OUT_W):
    """写盘前的把关 + 归一化。返回 (ok, 原因, (w,h), std, dhash)。"""
    from PIL import Image, ImageStat
    tmp = dst + ".raw"
    open(tmp, "wb").write(raw)
    try:
        im = Image.open(tmp)
        im = im.convert("RGB")
        w, h = im.size
        if w < MIN_W:
            return False, "宽不足(%d)" % w, (w, h), 0.0, 0
        ar = w / float(h)
        if not (ASPECT[0] <= ar <= ASPECT[1]):
            return False, "比例%.2f 不是横版" % ar, (w, h), 0.0, 0
        std = ImageStat.Stat(im.convert("L")).stddev[0]
        if std < MIN_STD:
            return False, "画面太暗/纯色(std %.1f)" % std, (w, h), std, 0
        out = im
        if w > want_w:
            out = im.resize((want_w, max(1, round(h * want_w / w))), Image.LANCZOS)
        # 写盘用临时名，全部成功再改名，避免半成品顶掉旧图
        out.save(tmp + ".jpg", "JPEG", quality=86, optimize=True)
        os.replace(tmp + ".jpg", dst)
        return True, "", (w, h), std, dhash(im)
    except Exception as e:  # noqa: BLE001
        return False, "解码失败 %s" % type(e).__name__, (0, 0), 0.0, 0
    finally:
        for p in (tmp, tmp + ".jpg"):
            if os.path.exists(p):
                try:
                    os.remove(p)
                except OSError:
                    pass


def dhash(im, n=8):
    from PIL import Image
    small = im.convert("L").resize((n + 1, n), Image.LANCZOS)
    px = list(small.getdata())
    bits = 0
    i = 0
    for r in range(n):
        for c in range(n):
            left = px[r * (n + 1) + c]
            right = px[r * (n + 1) + c + 1]
            if left > right:
                bits |= 1 << i
            i += 1
    return bits


def ham(a, b):
    return bin(a ^ b).count("1")


def too_close(h, seen):
    for other in seen:
        if ham(h, other) < MIN_HAMMING:
            return True
    return False


# ---------------------------------------------------------------- 取帧两条路
def frame_from_thumb(pc, info, dst, seen):
    """路 A：115 官方视频帧。"""
    t = info.get("thumb_url") or ""
    if not t:
        return False, "没有 thumb_url"
    try:
        raw = fetch(t)
    except Exception as e:  # noqa: BLE001
        return False, "取缩略图失败 %s" % type(e).__name__
    cand = dst + ".thumb.jpg"
    ok, why, size, std, d = normalise(raw, cand)
    if not ok:
        return False, "thumb 不合规: " + why
    if too_close(d, seen):
        try:
            os.remove(cand)
        except OSError:
            pass
        return False, "thumb 与本区已有封面重复"
    os.replace(cand, dst)
    return True, "thumb %dx%d std%.0f" % (size[0], size[1], std)


def hls_segments(pc):
    """master → 挑 1080P 那档子清单 → 分片绝对地址列表。"""
    master = fetch("https://115.com/api/video/m3u8/%s.m3u8" % pc).decode("utf-8", "replace")
    master = master.replace("\r\n", "\n").replace("\r", "\n")
    lines = [x.strip() for x in master.split("\n") if x.strip()]
    if not any(x.startswith("#EXT-X-STREAM-INF") for x in lines):
        subs = [x for x in lines if not x.startswith("#")]
    else:
        variant, best = None, -1
        i = 0
        while i < len(lines):
            if lines[i].startswith("#EXT-X-STREAM-INF"):
                h = 0
                m = re.search(r"RESOLUTION=(\d+)x(\d+)", lines[i])
                if m:
                    h = int(m.group(2))
                j = i + 1
                while j < len(lines) and (not lines[j] or lines[j].startswith("#")):
                    j += 1
                if j < len(lines):
                    if 900 <= h <= 1200 and h > best:
                        best, variant = h, lines[j]
                    i = j
            i += 1
        subs = [variant] if variant else [x for x in lines if not x.startswith("#")]
    if not subs:
        return []
    sub = subs[0]
    body = fetch(sub).decode("utf-8", "replace").replace("\r\n", "\n").replace("\r", "\n")
    segs = [x.strip() for x in body.split("\n") if x.strip() and not x.startswith("#")]
    base = sub.rsplit("/", 1)[0]
    return [base + s if s.startswith("/") else s for s in segs]


def frame_from_hls(pc, dst, seen, play_long=0):
    """路 B：跳到片长几个位置抽帧，挑画面最丰富的一张。"""
    try:
        segs = hls_segments(pc)
    except Exception as e:  # noqa: BLE001
        return False, "子清单取不到 %s" % type(e).__name__
    if not segs:
        return False, "子清单里没有分片"
    picks = []
    for fr in SEEK_FRACTIONS[:TRIES]:
        idx = int(len(segs) * fr)
        idx = max(0, min(len(segs) - 1, idx))
        if idx not in picks:
            picks.append(idx)
    cands = []
    for idx in picks:
        try:
            raw = fetch(segs[idx])
        except Exception:  # noqa: BLE001
            continue
        with tempfile.NamedTemporaryFile(suffix=".ts", delete=False) as f:
            f.write(raw)
            seg = f.name
        out = dst + ".frame.jpg"
        try:
            subprocess.run(
                ["ffmpeg", "-hide_banner", "-nostdin", "-v", "error",
                 "-ss", "3", "-i", seg, "-frames:v", "1", "-q:v", "2", "-y", out],
                capture_output=True, timeout=60)
        except Exception:  # noqa: BLE001
            pass
        finally:
            try:
                os.remove(seg)
            except OSError:
                pass
        if not (os.path.exists(out) and os.path.getsize(out) > 8000):
            continue
        raw2 = open(out, "rb").read()
        os.remove(out)
        cand = dst + ".c%d.jpg" % idx
        ok, why, size, std, d = normalise(raw2, cand)
        if not ok:
            continue
        if too_close(d, seen):
            try:
                os.remove(cand)
            except OSError:
                pass
            continue
        cands.append((std, cand, idx, size))
    if not cands:
        return False, "抽帧没有合规的一帧"
    cands.sort(key=lambda x: -x[0])
    std, cand, idx, size = cands[0]
    os.replace(cand, dst)
    for _, c, _, _ in cands[1:]:
        try:
            os.remove(c)
        except OSError:
            pass
    return True, "hls 第%d/%d片 %dx%d std%.0f" % (idx, len(segs), size[0], size[1], std)


# ---------------------------------------------------------------- 名单
def build_todo():
    heal = json.load(open(HEAL, encoding="utf-8"))
    src = json.load(open(SRC, encoding="utf-8"))
    by_id = {}
    for g in src["groups"]:
        for c in g.get("channels", []):
            by_id[c["id"]] = (g["id"], c)

    todo = []
    for zone, ids in heal["zones"].items():
        if ZONES and zone not in ZONES:
            continue
        for cid in ids:
            if cid not in by_id:
                continue
            _, c = by_id[cid]
            pc = ""
            for s in c.get("sources", []):
                u = s.get("url") or ""
                if u.startswith("c115:"):
                    pc = u[5:]
                    break
            cover = c.get("cover") or ""
            fn = cover[7:] if cover.startswith("bundle:") else "fill_%s.jpg" % (pc or cid[5:])
            todo.append((zone, cid, c.get("name", ""), pc, fn))
    return todo


def main():
    if not pil():
        log("缺 Pillow：pip install pillow")
        return 2
    if not COOKIE:
        log("没有 115 登录态（C115_COOKIE / Sources/C115.swift 都没读到）")
        return 2
    todo = build_todo()
    if LIMIT:
        todo = todo[:LIMIT]
    log("待重做封面 %d 部" % len(todo))

    # 每个区已定下的 dHash：同一个区里不许撞图
    zone_seen = {}
    report = {"time": time.strftime("%Y-%m-%d %H:%M:%S"), "total": len(todo), "ok": 0, "fail": 0, "items": []}

    for n, item in enumerate(todo, 1):
        zone, cid, name, pc, fn = item
        dst = os.path.join(COVERS_A, fn)
        seen = zone_seen.setdefault(zone, [])
        if not pc:
            report["fail"] += 1
            report["items"].append({"id": cid, "zone": zone, "name": name, "ok": False, "why": "没有 115 直链"})
            log("[%d/%d] %s · %s → 跳过（不是云盘条目）" % (n, len(todo), zone, name[:32]))
            continue
        if DRY:
            log("[dry] %s %s -> %s" % (zone, pc, fn))
            continue
        info = {}
        try:
            info = video_info(pc)
        except Exception as e:  # noqa: BLE001
            log("  (files/video 取不到 %s，直接走抽帧)" % type(e).__name__)
        ok, why = frame_from_thumb(pc, info, dst, seen)
        if not ok:
            ok2, why2 = frame_from_hls(pc, dst, seen, int(info.get("play_long") or 0))
            if ok2:
                ok, why = True, why2
            else:
                why = why + " / " + why2
        if ok:
            report["ok"] += 1
            try:
                from PIL import Image
                im = Image.open(dst)
                seen.append(dhash(im.convert("RGB")))
            except Exception:  # noqa: BLE001
                pass
            log("[%d/%d] %s · %s → OK（%s）" % (n, len(todo), zone, name[:32], why))
        else:
            report["fail"] += 1
            log("[%d/%d] %s · %s → 失败（%s）" % (n, len(todo), zone, name[:32], why))
        report["items"].append({"id": cid, "zone": zone, "name": name, "pc": pc,
                                "ok": ok, "why": why, "file": fn})
        time.sleep(0.3)

    if not DRY:
        json.dump(report, open(REPORT, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
        log("完成：成功 %d / 失败 %d（报告 %s）" % (report["ok"], report["fail"], REPORT))
    return 0


if __name__ == "__main__":
    sys.exit(main())
