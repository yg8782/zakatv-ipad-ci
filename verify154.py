#!/usr/bin/env python3
"""1.10.103 / 154 核验：删 MissAV 区 + 同番号去重 + 封面比例按实测 + YouTube 卡住重签。

只做静态核对（沙箱没有 iPad），任何一条不过就 exit 1。
"""
import os, re, sys, json

ROOT = os.path.dirname(os.path.abspath(__file__))
ok = True


def check(name, cond, detail=""):
    global ok
    print(("PASS " if cond else "FAIL ") + name + (("  · " + detail) if detail and not cond else ""))
    if not cond:
        ok = False


def read(p):
    return open(os.path.join(ROOT, p), encoding="utf-8").read()


def count_files(p):
    d = os.path.join(ROOT, p)
    return sum(len(fs) for _, _, fs in os.walk(d)) if os.path.isdir(d) else 0


pj = read("project.yml")
check("版本号 1.10.103", 'MARKETING_VERSION: "1.10.103"' in pj)
check("构建号 154", 'CURRENT_PROJECT_VERSION: "154"' in pj)

store = read("Sources/Store.swift")
app = read("Sources/App.swift")
off = read("Sources/Offline.swift")
mag = read("Sources/Magnet.swift")

# ---------- MissAV 区去掉 ----------
check("有 strippingMissAV", "static func strippingMissAV(_ p: PlaylistDTO)" in store)
check("init 里裁掉了 MissAV", "Self.deduped(Self.strippingMissAV(cached ?? builtin))" in store)
check("线上清单换版也裁",
      "Self.deduped(Self.strippingMissAV(r))" in store)
check("按 missav 分组前缀丢", 'if g.id.hasPrefix("missav") { dropped += g.channels.count; return nil }' in store)

# ---------- 同番号归并 ----------
check("有 deduped", "static func deduped(_ p: PlaylistDTO)" in store)
check("归并只对 ltx 区", 'guard g.id.hasPrefix("ltx") else { return g }' in store)
check("有番号识别", "static func releaseCode(_ name: String)" in store)
check("有画质优先级", "static func qualityScore" in store)
check("合并后写进 note", '另有 \\(n) 个版本' in store)

# ---------- 封面比例按实测 ----------
check("有 posterIsPortrait", "func posterIsPortrait(_ gid: String) -> Bool" in store)
check("postersArePortrait 用它兜底", "return posterIsPortrait(g.id)" in store)
check("PosterCover 能只读尺寸", "static func bundleSize(_ fn: String) -> CGSize?" in app)
check("App 导入了 ImageIO", "import ImageIO" in app)

# ---------- YouTube 卡住重签 ----------
check("有 resignYouTube", "private func resignYouTube(_ ch: ChannelDTO, gen: Int, round: Int) async -> Bool" in store)
check("顿挫分支会重签",
      re.search(r"if st == \.choppy \{[\s\S]{0,2200}?resignYouTube\(", store) is not None)
check("断流分支会重签",
      re.search(r"Diag\.shared\.add\(\"\\\(ch\.name\)：断流\"\)[\s\S]{0,900}?resignYouTube\(", store) is not None)
check("重签有次数上限", "ytResigns < 3" in store)
check("重签前丢掉旧地址", "GwResolver.shared.drop(gw)" in store)

# ---------- MissAV 不给下载 ----------
cd = re.search(r"func canDownload\(_ ch: ChannelDTO\) -> Bool \{(.+?)\n    \}", off, re.S)
check("MissAV 不给下载按钮", cd is not None and "MavResolve.slug(ch.id) == nil" in cd.group(1))

# ---------- 磁力误判 ----------
check("磁力连续计数", "btPeerFailStreak" in mag and "btPeerFailStreak >= 3" in mag)
check("磁力冷却 90 秒", mag.count("Date().timeIntervalSince(t) < 90") >= 2)

# ---------- 资源 ----------
for d, least in [("Resources/covers_mav", 2000), ("Resources/covers_a", 2900), ("Resources/subs_mav", 1)]:
    n = count_files(d)
    check("资源 %s" % d, n >= least, "实际 %d < %d" % (n, least))

sj = os.path.join(ROOT, "Resources/sources.json")
if os.path.exists(sj):
    pl = json.load(open(sj, encoding="utf-8"))
    check("清单版本 >= 198", isinstance(pl.get("version"), int) and pl["version"] >= 198)
    # 包内清单里 missav 还在没关系（App 启动会裁），但 LTX 的重复要被归并掉
    ltx = next((g for g in pl["groups"] if g["id"].startswith("ltx")), None)
    if ltx:
        codes = {}
        for ch in ltx["channels"]:
            m = re.search(r"[A-Z]{2,6}[-_ ]?[0-9]{2,5}", ch["name"].upper())
            if m:
                codes.setdefault(m.group(0).replace(" ", "-").replace("_", "-"), 0)
                codes[m.group(0).replace(" ", "-").replace("_", "-")] += 1
        dup = sum(v - 1 for v in codes.values() if v > 1)
        check("LTX 区原始重复已知量（App 会归并掉）", dup <= 70, "实际 %d" % dup)

print()
print("全部通过 ✅" if ok else "有未通过项 ❌")
sys.exit(0 if ok else 1)
