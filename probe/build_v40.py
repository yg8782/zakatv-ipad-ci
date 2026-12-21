#!/usr/bin/env python3
# 出清单 v40：台湾区补网关实测源（s=3 表，台名经抽帧认台确认）
import json, copy, datetime

SRC = '/tmp/live39.json'
OUT = '/var/deepbot/sessions/727390837/ws/work/zakatv-ci/Resources/sources.json'
GW = 'http://43.143.112.172:8168/fytv/live.php?uid=13600944913&ukey=123456&id={i}&s={s}'

# 清单台名 -> [(s,id), ...]  全部来自 s=3 表抽帧认台
MAP = {
    'TVBS歡樂台': [(3, 18), (3, 19)],
    '靖天戏剧': [(3, 20), (3, 29)],
    '靖天育樂': [(3, 21), (3, 31)],
    '靖天卡通': [(3, 22)],
    '靖天综合': [(3, 25), (3, 27)],
    '靖天资讯': [(3, 26)],
    '靖天日本': [(3, 32)],
    '龙华卡通': [(3, 34)],
    '龙华洋片': [(3, 35)],
    '龙华偶像': [(3, 37)],
    '龙华戏剧': [(3, 38)],
    '龙华电影': [(3, 39), (3, 40)],
    # 已有源，但本机实测这条网关线更稳，排最前
    '三立都會台': [(3, 53)],
    '爱尔达影剧': [(3, 55)],
    '民视': [(3, 13)],
    '中视': [(3, 16)],
    '寰宇新闻台': [(3, 8)],
    '中天新闻': [(3, 1)],
    '中视新闻': [(3, 3)],
    '华视新闻': [(3, 5)],
    '镜电视新闻': [(3, 4)],
    '民视新闻': [(3, 7)],
    '台视新闻': [(3, 9)],
    '三立新闻': [(3, 10)],
}

d = json.load(open(SRC))
tw = [g for g in d['groups'] if g['id'] == 'taiwan'][0]
added = 0
for c in tw['channels']:
    if c['name'] not in MAP:
        continue
    srcs = c.get('sources', [])
    new = []
    for (s, i) in MAP[c['name']]:
        u = GW.format(i=i, s=s)
        if any(x['url'] == u for x in srcs):
            continue
        new.append({'url': u, 'verified': True, 'unicom': False, 'label': '网关实测'})
    # 网关源排最前；总源数压到 <=5
    merged = new + [x for x in srcs if x['url'] not in {y['url'] for y in new}]
    c['sources'] = merged[:5]
    if new:
        added += 1
        print(f"  {c['name']}: +{len(new)} 源")
print('台湾补源台数', added)

d['version'] = 40
d['v'] = 40
d['updated'] = datetime.datetime.now().strftime('%Y-%m-%dT%H:%M:%S+08:00')
d['note'] = ('v40：台湾区 12 个原本无源的台补上实测可播网关源（靖天卡通/综合/资讯/戏剧/育樂/日本、'
             '龙华卡通/洋片/偶像/戏剧/电影、TVBS歡樂台），另给 12 个已有台换更稳的实测线路排最前；'
             '源站经 ffmpeg 真拉解帧确认')
json.dump(d, open(OUT, 'w'), ensure_ascii=False, indent=1)
n_tw = sum(len(c.get('sources', [])) for c in tw['channels'])
alive = sum(1 for c in tw['channels'] if c.get('sources'))
print('台湾区', len(tw['channels']), '台 /', n_tw, '源 / 有源台', alive)
