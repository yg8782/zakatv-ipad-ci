#!/usr/bin/env python3
"""构建期把 115 那批片的占位封面换成每部片自己的真缩略图（1.10.104 / 155）

为什么要有这一步：
  女优区 / LTX / 4K 区里共 1215 部片是直接挂用户 115 网盘的（源 `c115:<pickcode>`），
  盘里的文件名没有厂牌番号，现成的封面源都对不上号 —— 打包时只能给一张
  `fill_*.jpg` 占位图，同一张图被十几部片共用，用户看到的就是
  「封面全是重复」（Melissa Stratton 17 部共用一张、Angel Youngs 16 部共用一张…）。

115 自己是有每部片缩略图的：`webapi.115.com/files/video?pickcode=…` 回的 `thumb_url`
就是这部片自己的海报帧（同一部片 4K/1080P 共用一条）。这里在打包前按 pickcode 一部一部要回来，
存进 `Resources/covers_a/f115_<pickcode>.jpg`，再把清单里那条 `cover` 换过去 ——
装上一眼就是每部片各自的图，不用等 App 端自愈。

失败不拦构建（`|| true`）：取不到就保持原样，App 端还有自愈那条路兜着。
"""
import json
import os
import sys
import urllib.request
import urllib.parse
import urllib.error
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "Resources", "sources.json")
OUT = os.path.join(ROOT, "Resources", "covers_a")

# 跟 App 里 C115 用的是同一个号（用户自己的），换号时两处一起改
UID = "84678387_A1_1798266030"
COOKIE = ("UID=84678387_A1_1798266030; CID=e177dbcac926c18ca4a483e0e71f9585; "
          "SEID=f8dabe77478577ade9255443ff41eab423b895fa73b89002050753b88a2167e73d9a35984d9832c7433df5222b35084018d08fbe41dc0a0338d96bc6; "
          "KID=8809f3d59c658d140389b87ef244fc06")
UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36 115Browser/27.0.6.3")
HDRS = {"User-Agent": UA, "Cookie": COOKIE, "Referer": "https://115.com/"}

LIMIT = int(os.environ.get("COVERS115_LIMIT", "0"))     # 0 = 不限制（调试用）
WORKERS = int(os.environ.get("COVERS115_WORKERS", "6"))


def http(url, timeout=10):
    req = urllib.request.Request(url, headers=HDRS)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.status, r.read()


def thumb_for(pickcode):
    """这一部的缩略图地址；没有就 None"""
    api = ("https://webapi.115.com/files/video?pickcode=%s&user_id=%s"
           % (urllib.parse.quote(pickcode), UID.split("_")[0]))
    try:
        st, body = http(api)
    except Exception:
        return None
    if st != 200:
        return None
    try:
        j = json.loads(body.decode("utf-8", "ignore"))
    except Exception:
        return None
    if not j.get("state"):
        return None
    t = (j.get("thumb_url") or "").strip()
    if not t.startswith("http"):
        return None
    return t


def grab(ch):
    """取一部片的封面，成功就返回新的 cover 名"""
    src = ""
    for s in (ch.get("sources") or []):
        u = (s.get("url") or "")
        if u.startswith("c115:"):
            src = u[len("c115:"):]
            break
    if not src:
        return None
    name = "f115_%s.jpg" % "".join(c for c in src if c.isalnum())
    path = os.path.join(OUT, name)
    if os.path.exists(path) and os.path.getsize(path) > 3000:
        return name
    t = thumb_for(src)
    if not t:
        return None
    try:
        st, body = http(t, timeout=20)
    except Exception:
        return None
    if st != 200 or len(body) < 3000 or not body[:3] == b"\xff\xd8\xff":
        return None
    with open(path, "wb") as f:
        f.write(body)
    return name


def main():
    if not os.path.exists(SRC):
        print("no sources.json, skip")
        return 0
    data = json.load(open(SRC, encoding="utf-8"))
    todo = []
    for g in data.get("groups", []):
        if g.get("section") != "成人A片区":
            continue
        for ch in g.get("channels", []):
            cov = (ch.get("cover") or "").replace("bundle:", "")
            # 两批都要补：①占了 fill_ 占位图的（1215 张，同一张被十几部共用）
            #            ②刚补进清单、还没有封面的新片（cover 空）
            srcs = [(s2.get("url") or "") for s2 in (ch.get("sources") or [])]
            if cov.startswith("fill_") or (not cov and any(u.startswith("c115:") for u in srcs)):
                todo.append(ch)
    if LIMIT:
        todo = todo[:LIMIT]
    print("占位封面 %d 张，开始向 115 要各自的缩略图（%d 路）" % (len(todo), WORKERS))

    ok = fail = 0
    with ThreadPoolExecutor(max_workers=WORKERS) as ex:
        for ch, name in zip(todo, ex.map(grab, todo)):
            if name:
                ch["cover"] = "bundle:" + name
                ok += 1
            else:
                fail += 1
    print("取到 %d / 失败 %d" % (ok, fail))

    if ok:
        json.dump(data, open(SRC, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
        print("清单已更新")
    return 0


if __name__ == "__main__":
    sys.exit(main())
