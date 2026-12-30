#!/usr/bin/env python3
"""155 验收：MissAV 票务桥 + 死源清理。

用法：python3 verify155.py [ipa路径或 .app 路径]
没有包时只查源码与清单（构建前自查也能跑）。
"""
import json, os, re, subprocess, sys, zipfile

OK, BAD = [], []
def ok(m): OK.append(m); print("  ✔", m)
def bad(m): BAD.append(m); print("  �’", m)

ROOT = os.path.dirname(os.path.abspath(__file__))
os.chdir(ROOT)

print("== 一、源码 ==")
src = open("Sources/MavTicket.swift").read() if os.path.exists("Sources/MavTicket.swift") else ""
for probe, name in [
    ("final class MavTicketStore", "票据库 MavTicketStore"),
    ("final class MavTicketEngine", "取票机 MavTicketEngine"),
    ("hookJS", "XHR/fetch hook"),
    ("getAllCookies", "全部域 cookie 导出（HttpOnly）"),
    ("atDocumentStart", "钩子注入时机"),
    ("websiteDataStore = .default()", "默认 cookie 罐（不是无痕）"),
    ("sites)", "占位"),
]:
    if probe == "sites)": break
    (ok if probe in src else bad)(name)

relay = open("Sources/Relay.swift").read()
for probe, name in [
    ("MavTicketStore.shared.get(upstream:", "中继清单优先用票据"),
    ("MavTicketStore.shared.cookie(forHost:", "中继带票据 cookie"),
    ("MavTicketStore.shared.referer(forUpstream:", "Referer 用片源页整条地址"),
    ("mavSegmentViaPage", "分片页面代取兜底"),
    ("C115.orderedVariants", "115 多档退让（一档被挡退下一档）"),
    ("relay.c115down.", "115 退档有日志"),
]:
    (ok if probe in relay else bad)(name)

store = open("Sources/Store.swift").read()
for probe, name in [
    ("MavTicket.shared.ensure(slug: slug)", "起播前取票"),
    ("stopWebPlay()", "不再进网页播放（走原生内核）"),
]:
    (ok if probe in store else bad)(name)
if "startWebPlay(ch: ch, slug: slug)" in store:
    bad("play() 里还留着 startWebPlay 分流")
else:
    ok("play() 已不把 MissAV 推进网页播放")

off = open("Sources/Offline.swift").read()
(ok if "var count" in off else bad)("Offline.count（设置页两处 UI 要它）")
(ok if "PlaylistRelay.decorate(&r)" in off else bad)("下载请求走 decorate（带票凭据）")
(ok if "MavTicketStore.shared.get(slug: slug)" in off else bad)("下载取清单优先用票据")

heal = open("Sources/CoverHeal.swift").read()
c115 = open("Sources/C115.swift").read()
for probe, where, name in [
    ("func run115(", heal, "自愈有 115 缩略图通道"),
    ("C115.thumbURL", heal, "自愈调 C115 要 thumb_url"),
    ("static func thumbURL(", c115, "C115.thumbURL 实现"),
    ("static func thumbData(", c115, "C115.thumbData 实现"),
    ("CoverHeal.shared.run115(", store, "进区触发 115 封面补全"),
]:
    (ok if probe in where else bad)(name)

proj = open("project.yml").read()
(ok if 'MARKETING_VERSION: "1.10.104"' in proj else bad)("版本 1.10.104")
(ok if 'CURRENT_PROJECT_VERSION: "155"' in proj else bad)("build 155")

print("== 二、清单（v200 死源清理） ==")
d = json.load(open("Resources/sources.json"))
print("  version =", d.get("version"), "| 总台数 =", sum(len(g["channels"]) for g in d["groups"]))
(ok if d.get("version") == 200 else bad)("清单版本 v200")
gs = {g["id"]: g for g in d["groups"]}
(ok if len(gs.get("missav_unc", {}).get("channels", [])) == 2424 else bad)("MissAV 区 2424 部还在")
removed = ["CGNTV中文台", "原视", "龙华卡通", "奧視2台", "奧視3台", "Sex girl",
           "21 Sextury", "Pierre Woodman", "Evil Angel", "BLACKED 24/7", "Erotic 1"]
names = {c["name"] for g in d["groups"] for c in g["channels"]}
left = [n for n in removed if n in names]
(ok if not left else bad)(f"死台已摘掉（残留 {left}）")
def hosts(c):
    out = []
    for s in c.get("sources", []):
        u = (s.get("url") or "").strip()
        out.append(u.split("/")[2] if u.startswith("http") else u.split(":")[0])
    return out
still = [c["name"] for g in d["groups"] for c in g["channels"] if "2k.tstvs.com" in hosts(c)]
(ok if not still else bad)(f"2k.tstvs.com 死源已摘干净（残留 {still[:3]}）")

print("== 三、包（有就查） ==")
pkg = sys.argv[1] if len(sys.argv) > 1 else None
if not pkg:
    print("  （没给包，跳过二进制检查）")
elif pkg.endswith(".ipa"):
    z = zipfile.ZipFile(pkg)
    binname = [n for n in z.namelist() if re.match(r"Payload/[^/]+\.app/[^/]+$", n)]
    blob = z.read(binname[0]) if binname else b""
    for s, name in [(b"1.10.104", "版本 1.10.104"), (b"(155)", "build 155"),
                    ("MissAV 取票".encode(), "取票日志串"), ("票据清单".encode(), "票据清单标记"),
                    ("页面代取".encode(), "分片代取标记"),
                    ("封面自愈(115)".encode(), "115 封面通道"),
                    ("退下一档".encode(), "115 逐档退让日志"),
                    ("要这部片自己的海报帧".encode(), "115 封面说明串")]:
        (ok if s in blob else bad)(name)
    pl = [n for n in z.namelist() if n.endswith("sources.json")]
    if pl:
        pj = json.loads(z.read(pl[0]))
        (ok if pj.get("version") == 200 else bad)(f"包内清单 v={pj.get('version')}")

print()
print(f"结果：OK {len(OK)} / 失败 {len(BAD)}")
if BAD:
    print("失败项：", BAD)
    sys.exit(1)
print("VERIFY_OK")
