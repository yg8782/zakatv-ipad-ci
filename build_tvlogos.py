#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""直播台真台标：按中文台名映射到 iptv-org 的频道 id，下原图，统一成透明底图标。

产出：
  Resources/logos_tv/<台id>.png      96×96 透明画布、内容居中（给 App 直接显示）
  tv_logos.json                      {台id: 台标文件名} 与未命中清单
"""
import json
import os
import re
import subprocess
import sys

W = 96
H = 96
MAX_H = 84
MAX_W = 88

MAP = {
    # ── 台湾 ──────────────────────────────────────────────
    "中天新闻": "CTiNews.tw",
    "中天综合": "CTiVariety.tw",
    "中天娱乐": "CTiEntertainment.tw",
    "中视新闻": "CTVNewsChannel.tw",
    "中视": "CTV.tw",
    "中视经典": "CTVClassic.tw",
    "东森新闻": "EBCNews.tw",
    "东森财经": "EBCFinancialNews.tw",
    "东森综合": "EBCVariety.tw",
    "东森超视": "EBCSuper.tw",
    "东森电影": "EBCMovie.tw",
    "东森洋片": "EBCForeignMovie.tw",
    "东森戏剧": "EBCDrama.tw",
    "东森幼幼": "EBCYOYO.tw",
    "寰宇新闻台": "GlobalNews.tw",
    "民视新闻": "FTVNews.tw",
    "民视": "FTV.tw",
    "民视台湾": "FTVTaiwan.tw",
    "民视影剧": "FTVDrama.tw",
    "民视综艺": "FTVVariety.tw",
    "台视": "TTV.tw",
    "台视新闻": "TTVNews.tw",
    "台视财经": "TTVFinance.tw",
    "台视综合": "TTVVariety.tw",
    "华视": "CTS.tw",
    "华视新闻": "CTSNews.tw",
    "公视": "PTS.tw",
    "公视新闻": "PTSNews24.tw",
    "公视台语": "PTSTaigi.tw",
    "三立台湾": "SETTaiwan.tw",
    "三立都會台": "SETMetro.tw",
    "三立都会台": "SETMetro.tw",
    "三立新闻": "SETNews.tw",
    "三立iNEWS": "SETiNews.tw",
    "三立国际": "SETInternational.tw",
    "非凡新闻": "UniqueBusinessNews.tw",
    "非凡商业": "UniqueBusinessNews.tw",
    "TVBS": "TVBS.tw",
    "TVBS新闻": "TVBSNews.tw",
    "TVBS歡樂台": "TVBSEntertainmentChannel.tw",
    "TVBS欢乐台": "TVBSEntertainmentChannel.tw",
    "TVBS Asia": "TVBSAsia.tw",
    "亚洲旅游台": "AsiaTravelTV.tw",
    "原视": "TaiwanIndigenousTV.tw",
    "大立电视台": "DaliTV.tw",
    "美丽人生台": "BeautifulLifeTV.tw",
    "CGNTV中文台": "CGNTVChinese.tw",
    "WXTV": "WXTV.tw",
    "香蕉台 HD": "BananaTV.tw",
    "香蕉": "BananaTV.tw",
    "潘朵拉完美": "PandoraPerfectHD.tw",
    "潘朵拉粉红": "PandoraPink.tw",
    "Private": "PrivateCinema.tw",
    "国会频道1": "CongressChannel1.tw",
    "国会频道2": "CongressChannel2.tw",
    "客家电视台": "HakkaTV.tw",
    "原住民族电视台": "IndigenousTV.tw",
    # ── 大陆 ──────────────────────────────────────────────
    "辽宁卫视": "LiaoningTV.cn",
    "湖南卫视": "HunanTV.cn",
    "浙江卫视": "ZhejiangSatelliteTV.cn",
    "江苏卫视": "JiangsuSatelliteTV.cn",
    "东方卫视": "DragonTV.cn",
    "北京卫视": "BeijingSatelliteTV.cn",
    "广东卫视": "GuangdongSatelliteTV.cn",
    "深圳卫视": "ShenzhenSatelliteTV.cn",
    "安徽卫视": "AnhuiSatelliteTV.cn",
    "山东卫视": "ShandongSatelliteTV.cn",
    "天津卫视": "TianjinTV.cn",
    "四川卫视": "SichuanSatelliteTV.cn",
    "湖北卫视": "HubeiSatelliteTV.cn",
    "河南卫视": "HenanTVSatellite.cn",
    "东南卫视": "FujianSoutheastTV.cn",
    "海峡卫视": "FujianStraitsTV.cn",
    "凤凰中文": "PhoenixTV.cn",
    "凤凰资讯": "PhoenixTV.cn",
    # 央视频道里那几个「风云/剧场/付费」子频道
    "CCTV-世界地理": "CCTVWorldGeography.cn",
    "CCTV-兵器科技": "CCTVWeaponTechnology.cn",
    "CCTV-央视台球": "CCTVBilliards.cn",
    "CCTV-央视文化精品": "CCTVCultureofQuality.cn",
    "CCTV-女性时尚": "CCTVWomensFashion.cn",
    "CCTV-怀旧剧场": "CCTVNostalgiaTheater.cn",
    "CCTV-第一剧场": "CCTVTheFirstTheater.cn",
    "CCTV-风云剧场": "CCTVStormTheater.cn",
    "CCTV-风云足球": "CCTVStormFootball.cn",
    "CCTV-风云音乐": "CCTVStormMusic.cn",
}


def cctv_id(name):
    m = re.match(r"CCTV-?\s*(\d+)\b", name)
    return "CCTV%s.cn" % m.group(1) if m else None


def main():
    chs = json.load(open("/tmp/channels.json", encoding="utf-8"))
    lgs = json.load(open("/tmp/logos.json", encoding="utf-8"))
    src = json.load(open("/tmp/src.json", encoding="utf-8"))

    lived = ["taiwan", "taiwan_news", "taiwan_yt", "liaoning", "unicom", "cctv", "adult", "adult_eu"]
    ours = []
    for g in src["groups"]:
        if g["id"] in lived:
            for c in g["channels"]:
                ours.append((c["id"], c["name"]))

    by_id = {}
    for c in chs:
        by_id[c["id"]] = c
    pics = {}
    for l in lgs:
        if not l.get("in_use"):
            continue
        pics.setdefault(l["channel"], []).append(l)

    os.makedirs("Resources/logos_tv", exist_ok=True)
    done, miss, nopic = {}, [], []
    for cid, name in ours:
        iid = MAP.get(name) or cctv_id(name)
        if not iid or iid not in by_id:
            miss.append((cid, name))
            continue
        # 图源按「这台机器真下得动」排：imgur 对我们这边 429，放最后；
        # tvchinese / wikimedia 直连能拿，优先。
        def rank(p):
            u = p.get("url") or ""
            host = 0
            if "tvchinese.net" in u: host = 0
            elif "wikimedia.org" in u: host = 1
            elif "imgur.com" in u: host = 9
            else: host = 5
            return (host, -(p.get("width") or 0))
        cand = sorted(pics.get(iid, []), key=rank)
        cand = [p for p in cand if (p.get("width") or 0) >= 64]
        # imgur 对我们这台机器一直 429（沙箱出口被限），别在它身上耗时间，直接走后面的兜底源
        non_imgur = [p for p in cand if "imgur.com" not in (p.get("url") or "")]
        if non_imgur:
            cand = non_imgur
        if not cand:
            nopic.append((cid, name, iid))
            continue
        url = cand[0]["url"]
        out = "Resources/logos_tv/%s.png" % cid
        if not os.path.exists(out):
            r = subprocess.run(["curl", "-sL", "-m", "40", "-o", "/tmp/logo_src.bin", url])
            if r.returncode != 0 or not os.path.exists("/tmp/logo_src.bin"):
                nopic.append((cid, name, iid + " 下载失败"))
                continue
            code = subprocess.run(["python3", "tools_tvlogo.py", "/tmp/logo_src.bin", out],
                                  capture_output=True)
            if code.returncode != 0:
                nopic.append((cid, name, iid + " 转图失败 " + code.stderr.decode()[:60]))
                continue
        done[cid] = os.path.basename(out)

    json.dump({"ok": done, "miss": miss, "nopic": nopic},
              open("tv_logos.json", "w", encoding="utf-8"), ensure_ascii=False, indent=1)
    print("台标做成", len(done), "/", len(ours))
    print("库里没有这个台：", len(miss))
    for x in miss[:40]:
        print("   ", x[1])
    print("有台无图：", len(nopic))
    for x in nopic[:20]:
        print("   ", x[1], x[2])


if __name__ == "__main__":
    main()
