#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""每日流水线第 4 步：把已下到 115 的新片，回填成 115 直链源。

daily.py 只把新片以 `vmg:<infohash>`（磁力）写进清单——能播，但走磁力、慢。
离线任务在 115 侧下完之后，这一步把条目补上 `c115:<pick_code>`，App 侧走中继
带登录态直读（1080P/4K 转码都在），磁力留着做兜底。

判定完成不看 status 字段（现在恒为 2），看 display_status / status_text / percentDone：
  115 侧完成的任务：display_percent=100, display_status=finished, status_text=下载成功

用法：
  C115_COOKIE='UID=..; CID=..; SEID=..; KID=..' python3 daily/backfill115.py [--dry]
"""
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "sources.json")
STATE = os.path.join(HERE, "state.json")
COOKIE = os.environ.get("C115_COOKIE", "").strip()
UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
      "Chrome/122.0.0.0 Safari/537.36 115Browser/27.0.6.3")
VIDEO_ICO = {"mp4", "mkv", "wmv", "avi", "mov", "ts", "m4v", "flv", "rmvb", "mpg", "mpeg"}
DRY = "--dry" in sys.argv


def log(*a):
    print(*a, flush=True)


def call(path, host="https://webapi.115.com", tries=4):
    last = None
    for i in range(tries):
        try:
            req = urllib.request.Request(host + path, headers={
                "Cookie": COOKIE, "User-Agent": UA,
                "Accept": "application/json, text/plain, */*",
                "Referer": "https://115.com/",
            })
            with urllib.request.urlopen(req, timeout=45) as r:
                return json.loads(r.read().decode("utf-8", "replace"))
        except Exception as e:
            last = e
            time.sleep((2, 5, 10, 0)[min(i, 3)])
    raise last


def offline_tasks(max_pages=30):
    out, page = [], 1
    total = None
    while page <= max_pages:
        d = call("/lixian/?ct=lixian&ac=task_lists&page=%d" % page, host="https://115.com")
        if total is None:
            total = int(d.get("count") or 0)
        t = d.get("tasks") or []
        if not t:
            break
        out.extend(t)
        if len(out) >= total or len(t) < 30:
            break
        page += 1
        time.sleep(0.6)
    log("离线任务拉到 %d 条（服务端共 %s）" % (len(out), total))
    return out


def finished(t):
    """真正下完了：要的是 display_status=finished 且有 pick_code。"""
    if not t.get("pick_code"):
        return False
    st = (t.get("display_status") or "").lower()
    txt = t.get("status_text") or ""
    if st == "finished" or "下载成功" in txt or "已完成" in txt:
        return True
    return False


def video_pick_code(task):
    """任务可能是一条视频，也可能是「文件夹里一层视频」。返回 (pick_code, 大小, 文件名)。"""
    pc = task.get("pick_code")
    best = None
    try:
        info = call("/files/get_info?pick_code=%s" % urllib.parse.quote(pc))
        data = info.get("data") or []
        cid = data[0].get("cid") if data else None
        if cid:
            d = call("/files?aid=1&cid=%s&show_dir=1&limit=200&offset=0&natsort=1" % cid)
            for it in (d.get("data") or []):
                ico = (it.get("ico") or "").lower()
                size = int(it.get("s") or 0)
                if ico in VIDEO_ICO or (it.get("n") or "").lower().rsplit(".", 1)[-1] in VIDEO_ICO:
                    if best is None or size > best[1]:
                        best = (it.get("pc"), size, it.get("n"))
    except Exception as e:
        log("  列目录失败", (task.get("name") or "")[:40], repr(e)[:80])
    if best and best[0]:
        return best
    # 本身就是一个视频文件
    if (task.get("name") or "").lower().rsplit(".", 1)[-1] in VIDEO_ICO:
        return (pc, int(task.get("size") or 0), task.get("name"))
    return (None, 0, None)


def main():
    if not COOKIE:
        log("没有 C115_COOKIE，跳过回填")
        return 0
    doc = json.load(open(SRC, encoding="utf-8"))
    state = json.load(open(STATE, encoding="utf-8")) if os.path.exists(STATE) else {}

    # 清单里还只有磁力源的条目：vmg:<infohash> → [(group, channel)]
    pending = {}
    for g in doc["groups"]:
        for c in g["channels"]:
            srcs = c.get("sources") or []
            if any((s.get("url") or "").startswith("c115:") for s in srcs):
                continue
            for s in srcs:
                u = s.get("url") or ""
                if u.startswith("vmg:"):
                    ih = u[4:].lower()
                    pending.setdefault(ih, []).append((g["id"], c))
    log("清单里等 115 直链的条目：%d 个指纹 / %d 条" % (
        len(pending), sum(len(v) for v in pending.values())))
    if not pending:
        return 0

    tasks = offline_tasks()
    hit = {}
    for t in tasks:
        ih = (t.get("info_hash") or "").lower()
        if ih in pending and ih not in hit and finished(t):
            hit[ih] = t
    log("其中 115 已下完的：%d 条" % len(hit))

    added = 0
    for ih, t in hit.items():
        pc, size, fname = video_pick_code(t)
        if not pc:
            log("  没找到视频文件：", (t.get("name") or "")[:50])
            continue
        label = "115 云盘 · %s" % ("4K" if (t.get("name") or "").lower().find("2160") >= 0 else "1080P")
        for _gid, c in pending[ih]:
            srcs = c.get("sources") or []
            if any((s.get("url") or "") == "c115:" + pc for s in srcs):
                continue
            c["sources"] = [{"url": "c115:" + pc, "verified": True, "label": label}] + srcs
            added += 1
        log("  回填", (t.get("name") or "")[:48], "→", pc, label)
        time.sleep(0.2)

    if added and not DRY:
        doc["version"] = int(doc.get("version") or 0) + 1
        doc["updated"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        doc["note"] = (doc.get("note") or "") + \
            " | v%d 115 回填：%d 条新片改走云盘直链" % (doc["version"], added)
        json.dump(doc, open(SRC, "w", encoding="utf-8"), ensure_ascii=False,
                  separators=(",", ":"))
        state["last_backfill"] = {"v": doc["version"], "n": added,
                                  "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
        json.dump(state, open(STATE, "w", encoding="utf-8"), ensure_ascii=False, indent=0)
        log("写入 v%d，回填 %d 条" % (doc["version"], added))
    else:
        log("回填 %d 条（未写盘）" % added)
    log("BACKFILL_DONE", json.dumps({"n": added}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
