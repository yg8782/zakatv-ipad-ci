#!/usr/bin/env python3
"""打包前的清单把关。

踩过的坑：
1. v93：分区不全就出包 → 用户装上还是老分区。
2. v97：`台湾新闻` 这个分区少了 `id`。Swift 的 Codable 里 id 是非可空 String，
   一个字段缺 → **整份清单解码失败** → App 退回 0，然后永远用本机旧缓存 v93，
   于是包里有 8 个区、用户看到 6 个区，线上改了也没用。
所以这里按 App 的解码规则逐字段查，缺一个就出包失败。

用法：python3 scripts/check_playlist.py Resources/sources.json
"""
import json
import sys

path = sys.argv[1] if len(sys.argv) > 1 else "Resources/sources.json"


def die(msg):
    print("清单不合格：" + msg)
    sys.exit(1)


d = json.load(open(path, encoding="utf-8"))

ver = d.get("version")
if not isinstance(ver, int) or isinstance(ver, bool) or ver <= 0:
    die(f"version 必须是正整数，现在是 {ver!r}")

groups = d.get("groups")
if not isinstance(groups, list) or not groups:
    die("groups 缺失或为空")

n = len(groups)
c = sum(len(g.get("channels") or []) for g in groups)
print(f"清单 v{ver} · {n} 区 · {c} 台")
print("分区：" + "、".join(str(g.get("name")) for g in groups))

gids, cids = set(), set()
for gi, g in enumerate(groups):
    tag = f"第 {gi + 1} 个分区（{g.get('name')!r}）"
    if not isinstance(g.get("id"), str) or not g["id"]:
        die(f"{tag} 缺 id —— 会让整份清单解码失败")
    if not isinstance(g.get("name"), str) or not g["name"]:
        die(f"{tag} 缺 name")
    if g["id"] in gids:
        die(f"{tag} 的 id 重复：{g['id']}")
    gids.add(g["id"])
    chs = g.get("channels")
    gids_seen = set()
    if not isinstance(chs, list):
        die(f"{tag} 的 channels 不是数组")
    for ci, ch in enumerate(chs):
        ctag = f"{tag} 里第 {ci + 1} 个台（{ch.get('name')!r}）"
        if not isinstance(ch.get("id"), str) or not ch["id"]:
            die(f"{ctag} 缺 id")
        if not isinstance(ch.get("name"), str) or not ch["name"]:
            die(f"{ctag} 缺 name")
        # 同一个片子会同时出现在「系列区」和「女优专区」（8 大系列 + 8 女优），
        # id 是按磁力指纹生成的，跨区必然重复 —— 只在**同一个分区内**查重。
        if ch["id"] in gids_seen:
            die(f"{ctag} 的 id 重复：{ch['id']}")
        gids_seen.add(ch["id"])
        cids.add(ch["id"])
        srcs = ch.get("sources")
        if not isinstance(srcs, list):
            die(f"{ctag} 的 sources 不是数组")
        for si, s in enumerate(srcs):
            if not isinstance(s, dict):
                die(f"{ctag} 第 {si + 1} 条源不是对象")
            if not isinstance(s.get("url"), str) or not s["url"].strip():
                die(f"{ctag} 第 {si + 1} 条源缺 url")

need = ["台湾新闻"]
names = [g["name"] for g in groups]
miss = [x for x in need if x not in names]
if miss:
    die("缺分区：" + "、".join(miss))
# YouTube 那个区 2026-12-24 从「台湾新闻 · YouTube」改名成「台湾电视台 · YouTube 直播」
# （12 → 38 台，里面还有综合/戏剧/购物台，叫「新闻」已经不对了）。
# 这里只认「有这么一个 YouTube 分区」，不要再写死全名。
if not any("YouTube" in str(n) for n in names):
    die("缺 YouTube 分区")
if n < 8 or c < 160:
    die(f"分区/台数不足（{n} 区 / {c} 台）")

# **216：这一组是「补进去的台又没进包」的防呆。**
# 起因：上一轮明明说欧美成人区从 20 台补到 39 台，实际改的是一份临时清单，
# daily/sources.json 里一条都没有 —— 用户装上新包，问「新加的台我怎么没看见」。
# 光看总数（5665）看不出来，必须按区对最低台数。
min_count = {
    # **184：7 → 4。** 这条门槛的本意是防「说补了台、实际没进包」，
    # 不是「台越多越好」。183 拿「独立源站 2」（47.242.63.189）凑到 9 台，
    # 184 抽帧一看那家的流是「APP 下载二维码 / 扫码看电视」宣传画面，根本不是频道 ——
    # 9 台里有 5 台是广告位，用户点开就是那张图，还会以为「全部播不出来」。
    # 摘掉假台之后，真能出画面的只有面板那 4 台（85/86/87/117，裸 TS 实测 0.96~1.23MB/s）。
    # 宁缺勿假：留着假台只会把「播不出来」的锅扣在播放器上。
    "adult": 4,        # 台湾成人台：面板只放行 4 条真流（其余 403；假源站已摘）
    "adult_eu": 30,    # 欧美成人台：20 原有 + 19 实测能秒开的（216）
    # **184：25 → 24。** CCTV-4K 超高清 唯一那条源 `vip1.xinketongxun.fun:8082` 实测 404
    # （地址本身没了），摘掉之后剩 24 台 —— 这是修死源，不是漏补台。
    "cctv": 24,
    "taiwan": 30,
}
by_id = {g["id"]: g for g in groups}
for gid, need_n in min_count.items():
    g = by_id.get(gid)
    if g is None:
        die(f"缺分区 {gid}")
    have = len(g.get("channels") or [])
    if have < need_n:
        die(f"分区 {gid}（{g.get('name')}）只有 {have} 台，低于底线 {need_n} —— 补的台没真进清单")

# 直播台：每条源必须是能用的绝对地址（漏一个字段就会静默变成「暂无源」被隐藏）
bad = []
for gid in ("cctv", "adult", "adult_eu", "taiwan", "taiwan_news", "liaoning", "unicom"):
    for ch in (by_id.get(gid) or {}).get("channels") or []:
        urls = [s.get("url") or "" for s in ch.get("sources") or []]
        if not urls:
            bad.append(f"{ch.get('name')}（无源）")
            continue
        for u in urls:
            if not (u.startswith("http://") or u.startswith("https://")):
                bad.append(f"{ch.get('name')}（源不是 http：{u[:30]}）")
if bad:
    die("直播台源不合法：" + "、".join(bad[:8]))

print("Swift 解码等价校验通过（每区每台字段齐全）")
print("分区底线校验通过：" + "、".join(f"{k}≥{v}" for k, v in min_count.items()))
print("清单完整，放行")
