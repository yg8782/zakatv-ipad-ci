#!/usr/bin/env python3
"""给没有封面的点播片，从 115 的播放清单里抽一帧当封面（1.10.104 / 155 补）

为什么要这个：
  `tools/covers_115.py` 走的是 `webapi.115.com` 回的 `thumb_url`，
  但那个地址的图床 `static.115.com` 现在**全球 NXDOMAIN**（Cloudflare / AliDNS 都是 Status=3），
  115 自己都不再解析这个域名 —— 构建机和 App 两边都取不到，那条路是死的。

  115 的播放清单（`115.com/api/video/m3u8/<pickcode>.m3u8`）带登录态是能取的，
  拿到子清单后下 25% 位置那一片，用 ffmpeg 抽一帧就是这部片自己的画面，
  压到 640 宽存 `Resources/covers_a/frame_<pickcode>.jpg`，清单 `cover` 换过去。

失败不拦构建：没抽到的保持原样，App 端进区自愈还会再试。
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.request
import urllib.parse
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "Resources", "sources.json")
OUT = os.path.join(ROOT, "Resources", "covers_a")

UID = "84678387_A1_1798266030"
COOKIE = ("UID=84678387_A1_1798266030; CID=e177dbcac926c18ca4a483e0e71f9585; "
          "SEID=f8dabe77478577ade9255443ff41eab423b895fa73b89002050753b88a2167e73d9a35984d9832c7433df5222b35084018d08fbe41dc0a0338d96bc6; "
          "KID=8809f3d59c658d140389b87ef244fc06")
UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36 115Browser/27.0.6.3")
HDRS = {"User-Agent": UA, "Cookie": COOKIE, "Referer": "https://115.com/"}

WORKERS = int(os.environ.get("FRAME_WORKERS", "5"))
LIMIT = int(os.environ.get("FRAME_LIMIT", "0"))      # 0 = 全部
POS = float(os.environ.get("FRAME_POS", "0.25"))     # 取片子百分之几处那一帧


def http(url, timeout=20, referer=None, max_bytes=None):
    h = dict(HDRS)
    if referer:
        h["Referer"] = referer
    # **174：分片只取前 max_bytes 字节。**
    # 一个 4K 分片整段 2~4MB，而我们只要分片开头几十帧里的一帧；
    # 整段下完是纯浪费 —— 实测全量重抽 1000 部，整段下载要三个小时。
    if max_bytes:
        h["Range"] = "bytes=0-%d" % (max_bytes - 1)
    req = urllib.request.Request(url, headers=h)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        data = r.read(max_bytes) if max_bytes else r.read()
        return data


def pickcode(ch):
    for s in (ch.get("sources") or []):
        u = (s.get("url") or "")
        if u.startswith("c115:"):
            return u[len("c115:"):]
    return None


def grab(ch):
    pc = pickcode(ch)
    if not pc:
        return None, "没有 115 源"
    name = "frame_%s.jpg" % re.sub(r"[^0-9A-Za-z]", "", pc)
    dst = os.path.join(OUT, name)
    if os.path.exists(dst) and os.path.getsize(dst) > 3000:
        return name, "已有"
    try:
        master = http("https://115.com/api/video/m3u8/%s.m3u8" % urllib.parse.quote(pc)).decode("utf-8", "ignore")
    except Exception as e:
        return None, "清单取不到(%s)" % type(e).__name__
    subs = [l.strip() for l in master.splitlines() if l.strip().startswith("http")]
    if not subs:
        return None, "没有子清单"
    # 取分辨率最高的那档（BANDWIDTH 大的在后一般更清晰，这里直接取第一条可用的）
    sub = subs[0]
    try:
        body = http(sub, referer="https://115.com/").decode("utf-8", "ignore")
    except Exception as e:
        return None, "子清单取不到(%s)" % type(e).__name__
    segs = [l.strip() for l in body.splitlines() if l.strip() and not l.startswith("#")]
    if not segs:
        return None, "没有分片"
    # 子清单里的分片要么是绝对地址，要么是「/自己的签名令牌/文件名.ts?...」——
    # 后者只能拼「协议+主机」，不能拼子清单的目录（拼上就成了 .../<pl签名>/<片签名>/xx.ts，源站回 invalid signature）
    _sp = urllib.parse.urlsplit(sub)
    origin = "%s://%s" % (_sp.scheme, _sp.netloc)
    base = sub.rsplit("/", 1)[0] + "/"
    out_segs = []
    for s in segs:
        if s.startswith("http"):
            out_segs.append(s)
        elif s.startswith("/"):
            out_segs.append(origin + s)
        else:
            out_segs.append(base + s)
    segs = out_segs
    i = max(0, min(len(segs) - 1, int(len(segs) * POS)))
    tmp = tempfile.mkdtemp(prefix="frame-")
    ts = os.path.join(tmp, "s.ts")
    ok = False
    for j in (i, i + 1, i - 1, i + 2, 3, 0):
        if j >= len(segs):
            continue
        try:
            data = http(segs[j], referer="https://115.com/", timeout=25,
                        max_bytes=int(os.environ.get("FRAME_SEG_BYTES", "1600000")))
        except Exception:
            continue
        if len(data) < 8000:
            continue
        open(ts, "wb").write(data)
        ok = True
        break
    if not ok:
        return None, "分片取不到"
    # 不能用 -ss 跳：单独一片 ts 从中间起播缺参考帧，跳过之后就一帧都解不出来（实测 Output file is empty）。
    # 改成从头解码、按帧号取（45 帧≈1.5 秒，避开片头黑场）。
    cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", ts,
           "-vf", "select=gte(n\\,45),scale=640:-2",
           "-frames:v", "1", "-vsync", "0", "-q:v", "4", dst]
    r = subprocess.run(cmd, capture_output=True)
    subprocess.run(["rm", "-rf", tmp])
    if r.returncode != 0 or not os.path.exists(dst) or os.path.getsize(dst) < 3000:
        return None, "抽帧失败"
    return name, "OK"


def main():
    d = json.load(open(SRC))
    # **174：先算「坏封面」= 同一张图被 >= DUP_MIN 部片共用。**
    #
    # 用户报「女优区 90% 的封面全变成女优海报、索菲娅区 154 部一模一样」。
    # 实测：Resources/covers_a 里 1039 个 ag_*.jpg 只有 **15 种内容**，
    # 最大一张被 205 部共用（Lexi Luna 区整区）、140 部（Melissa）、130 部（Sophia）——
    # 磁盘上是 1000 多个文件，看着"每部都有自己的封面"，其实全是同一张演员写真。
    # 这里按内容分组，超过阈值的整组当「没有封面」处理，重新从 115 抽这部自己的画面。
    # 阈值设 5：同一部片的 4K/无码/60fps 几个版本共用一张官方海报（2~3 次）是正常的，不能动。
    import hashlib, collections
    DUP_MIN = int(os.environ.get("FRAME_DUP_MIN", "5"))
    byHash = collections.defaultdict(list)
    for g in d["groups"]:
        for ch in g["channels"]:
            cov = (ch.get("cover") or "")
            fn = cov.split(":", 1)[1] if cov.startswith("bundle:") else None
            if not fn:
                continue
            fp = os.path.join(OUT, fn)
            if not os.path.exists(fp):
                continue
            byHash[hashlib.md5(open(fp, "rb").read()).hexdigest()].append(fn)
    dupNames = set()
    for v in byHash.values():
        if len(v) >= DUP_MIN:
            dupNames.update(v)
    print("坏封面文件（同一张被 >=%d 部共用）：%d 个" % (DUP_MIN, len(dupNames)), flush=True)
    todo = []
    for g in d["groups"]:
        for ch in g["channels"]:
            cov = ch.get("cover") or ""
            fn = cov.split(":", 1)[1] if cov.startswith("bundle:") else ""
            # 没封面 / fill_ 占位 / 落在坏封面组里 → 都要重抽
            if cov and "fill_" not in cov and fn not in dupNames:
                continue
            if pickcode(ch):
                todo.append((g["id"], ch))
    def rank(item):
        cov = (item[1].get("cover") or "")
        fn = cov.split(":", 1)[1] if cov.startswith("bundle:") else ""
        return 0 if fn in dupNames else 1
    todo.sort(key=rank)
    if LIMIT:
        todo = todo[:LIMIT]
    print("待抽帧：%d 部" % len(todo), flush=True)
    fixed, fail = {}, []
    done = 0
    with ThreadPoolExecutor(max_workers=WORKERS) as ex:
        for (zid, ch), (name, why) in zip(todo, ex.map(lambda t: grab(t[1]), todo)):
            done += 1
            if done % 25 == 0:
                print("进度 %d/%d · 成功 %d" % (done, len(todo), len(fixed)), flush=True)
            if name:
                fixed[id(ch)] = name
            else:
                fail.append((zid, ch.get("name", ""), why))
    # 回写 cover
    n = 0
    for g in d["groups"]:
        for ch in g["channels"]:
            nm = fixed.get(id(ch))
            if nm:
                ch["cover"] = "bundle:" + nm
                ch.pop("coverRemote", None)
                n += 1
    if n:
        json.dump(d, open(SRC, "w"), ensure_ascii=False, separators=(",", ":"))
    print("抽到 %d 张 / 失败 %d 部" % (n, len(fail)), flush=True)
    for zid, nm, why in fail[:15]:
        print("  失败 ·", zid, nm[:34], "|", why, flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
