#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""直播台真台标（第二版）：从 tvchinese.net 的台标库里按 slug 对号。

它家台标是 uploads/tv/<slug>.jpg（242×150 实图，比各站 32px favicon 强得多）。
sitemap 里有全部频道 slug，这里按「中文台名 → 可能 slug」对号，先 HEAD 确认文件存在再下。

产出：Resources/logos_tv/<台id>.png + tv_logos.json
"""
import json
import os
import re
import subprocess
import sys

UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
BASE = "https://www.tvchinese.net/uploads/tv/%s.jpg"

# 中文台名 → 候选 slug（按可信度排，第一个命中的用）
CAND = {
    # ── 台湾（slug 按 tvchinese 实际文件）──
    "中天新闻": ["ctinews"], "中天综合": ["cti"], "中天娱乐": ["ctient"],
    "中视新闻": ["ctvnews"], "中视": ["ctv"], "中视经典": ["ctvjingdian"],
    "东森新闻": ["etnews"], "东森财经": ["ebccj"], "东森综合": ["ebc32"],
    "东森超视": ["ebc40"], "东森电影": ["etmovie"], "东森洋片": ["ebcyangpian"],
    "东森戏剧": ["ebcdrama"], "东森幼幼": ["ebcyoyo"],
    "寰宇新闻台": ["globalnews", "global"], "寰宇财经": ["globalgo"],
    "民视新闻": ["ftvnews"], "民视": ["ftv"], "民视台湾": ["ftvtaiwan"],
    "民视影剧": ["ftvdiyi"], "民视综艺": ["ftv"],
    "台视": ["ttv", "ttv1"], "台视新闻": ["ttvnews", "ttvxw"], "台视财经": ["ttv-finance"],
    "台视综合": ["ttv-zhonghe"], "台视台语台": ["ttv-taiwan"],
    "华视": ["cts-hd"], "华视新闻": ["cts-news"],
    "三立台湾": ["settaiwan"], "三立都會台": ["setduhui"], "三立都会台": ["setduhui"],
    "三立新闻": ["setxinwen"], "三立iNEWS": ["setinews"], "三立国际": ["setguoji"],
    "TVBS": ["tvbs"], "TVBS新闻": ["tvbsnews", "tvbs55"], "TVBS選新聞": ["tvbsnews"],
    "TVBS歡樂台": ["tvbs42", "tvbshappy"], "TVBS欢乐台": ["tvbs42", "tvbshappy"], "TVBS Asia": ["tvbsasia"],
    "靖天卡通": ["jingtiankatong"], "靖洋卡通": ["jingtianguoji"],
    "靖天日本": ["jingtianriben"], "靖天新闻": ["jingtianxinwen"],
    "龙华卡通": ["jingtiankatong"], "龙华洋片": ["ltvyangpian"],
    "龙华日韩": ["ltvxiju"], "龙华偶像": ["ltvouxiang"], "龙华经典": ["ltvjingdian"],
    "龙华戏剧": ["ltvxiju"], "龙华电影": ["ltvdianying"],
    "亚洲旅游台": ["globaltravel"], "原视": ["tipc"],
    "CGNTV中文台": ["cgntv"], "WXTV": ["wxtv"],
    "香蕉台 HD": ["banana"], "香蕉": ["banana"],
    "潘朵拉完美": ["pandora"], "潘朵拉粉红": ["pandorapink"], "Private": ["private"],
    # ── 大陆 ──
    "辽宁卫视": ["liaoningtv", "lntv", "liaoning"], "湖南卫视": ["hunantv"], "浙江卫视": ["zhejiangtv"],
    "江苏卫视": ["jiangsu"], "东方卫视": ["dongfang"], "北京卫视": ["beijing"],
    "广东卫视": ["guangdong"], "深圳卫视": ["shenzhen"], "安徽卫视": ["anhui"],
    "山东卫视": ["shandong"], "天津卫视": ["tianjin"], "四川卫视": ["sichuan"],
    "湖北卫视": ["hubei"], "河南卫视": ["henan"], "东南卫视": ["dongnan"],
    "海峡卫视": ["haixia"], "凤凰中文": ["fenghuang"], "凤凰资讯": ["fenghuanginfo"],
}

# CCTV 付费/子频道：库里叫 cctv+缩写
CCTV_EXTRA = {
    "CCTV-世界地理": ["cctvsjdl", "cctvworldgeo"],
    "CCTV-兵器科技": ["cctvbqkj"],
    "CCTV-央视台球": ["cctvtq", "cctvbilliards"],
    "CCTV-央视文化精品": ["cctvwhjp"],
    "CCTV-女性时尚": ["cctvnxss"],
    "CCTV-怀旧剧场": ["cctvhjjc"],
    "CCTV-第一剧场": ["cctvdyjc"],
    "CCTV-风云剧场": ["cctvfyjc"],
    "CCTV-风云足球": ["cctvfxzl", "cctvfyzq"],
    "CCTV-风云音乐": ["cctvfyyy"],
}


def head_ok(slug):
    """真文件才算：有些 slug 不存在时站点会 301 回首页（也是 200），
    所以认 content-type 必须是图片，光看状态码会把首页 HTML 当台标下回来。"""
    p = subprocess.run(["curl", "-sIL", "-o", "/dev/null", "-m", "15",
                        "-A", UA, "-w", "%{http_code}|%{content_type}",
                        BASE % slug], capture_output=True)
    out = p.stdout.decode().strip()
    code, _, ctype = out.partition("|")
    return code == "200" and ctype.startswith("image/")


def fetch(slug, out):
    r = subprocess.run(["curl", "-sL", "-m", "30", "-A", UA, "-o", "/tmp/tvlogo.bin", BASE % slug])
    if r.returncode != 0:
        return False
    t = subprocess.run([sys.executable, "tools_tvlogo.py", "/tmp/tvlogo.bin", out],
                       capture_output=True)
    return t.returncode == 0


def main():
    src = json.load(open("/tmp/src.json", encoding="utf-8"))
    lived = ["taiwan", "taiwan_news", "taiwan_yt", "liaoning", "unicom", "cctv", "adult", "adult_eu"]
    ours = []
    for g in src["groups"]:
        if g["id"] in lived:
            for c in g["channels"]:
                ours.append((c["id"], c["name"]))

    os.makedirs("Resources/logos_tv", exist_ok=True)
    ok, miss = {}, []
    cache = {}

    for cid, name in ours:
        out = "Resources/logos_tv/%s.png" % cid
        if os.path.exists(out):
            ok[cid] = os.path.basename(out)
            continue
        cands = []
        m = re.match(r"CCTV-?\s*(\d+)\b", name)
        if m:
            cands = ["cctv" + m.group(1)]
        elif name in CCTV_EXTRA:
            cands = CCTV_EXTRA[name]
        elif name in CAND:
            cands = CAND[name]
        hit = None
        for slug in cands:
            if slug in cache:
                if cache[slug]:
                    hit = slug
                    break
                continue
            good = head_ok(slug)
            cache[slug] = good
            if good:
                hit = slug
                break
        if not hit:
            miss.append((cid, name))
            continue
        if fetch(hit, out):
            ok[cid] = os.path.basename(out)
        else:
            miss.append((cid, name))

    json.dump({"ok": ok, "miss": miss}, open("tv_logos.json", "w", encoding="utf-8"),
              ensure_ascii=False, indent=1)
    print("台标做成", len(ok), "/", len(ours))
    print("没对上", len(miss), "：", " | ".join(x[1] for x in miss))


if __name__ == "__main__":
    main()
