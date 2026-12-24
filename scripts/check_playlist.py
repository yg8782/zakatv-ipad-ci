#!/usr/bin/env python3
"""打包前的清单把关：分区不全、台数不足就不让出包。
上一版用户装了新版却只有老分区，就是清单缺了没人拦。"""
import json
import sys

path = sys.argv[1] if len(sys.argv) > 1 else "Resources/sources.json"
d = json.load(open(path))
groups = d.get("groups", [])
n = len(groups)
c = sum(len(g.get("channels", [])) for g in groups)
names = [g.get("name", "") for g in groups]
print(f"清单 v{d.get('version')} · {n} 区 · {c} 台")
print("分区：" + "、".join(names))

need = ["台湾新闻", "台湾新闻 · YouTube"]
miss = [x for x in need if x not in names]
if miss:
    print("缺分区：" + "、".join(miss))
    sys.exit(1)
if n < 8 or c < 160:
    print(f"分区/台数不足（{n} 区 / {c} 台），不出包")
    sys.exit(1)
print("清单完整，放行")
