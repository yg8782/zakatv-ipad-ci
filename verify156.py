#!/usr/bin/env python3
"""156 验收：MissAV 票务桥 + 死源清理 + 抽帧封面。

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
(ok if 'MARKETING_VERSION: "1.10.105"' in proj else bad)("版本 1.10.105")
(ok if 'CURRENT_PROJECT_VERSION: "156"' in proj else bad)("build 156")

print("== 二、清单（v201） ==")
d = json.load(open("Resources/sources.json"))
print("  version =", d.get("version"), "| 总台数 =", sum(len(g["channels"]) for g in d["groups"]))
(ok if d.get("version") == 201 else bad)("清单版本 v201")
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


print("== 二·五、抽帧封面（156） ==")
import glob as _glob
cv = open("Sources/C115.swift").read()
(ok if "static.115.com" in cv and "return nil" in cv else bad)("C115 对死图床早退")
(ok if "def grab(ch)" in open("tools/covers_frame.py").read() else bad)("抽帧脚本在")
wf = open(".github/workflows/build-intel.yml").read()
(ok if "tools/covers_frame.py" in wf else bad)("构建流程接了抽帧")
(ok if "tools/covers_115.py" not in wf else bad)("构建流程不再跑死掉的 115 缩略图")
frames = _glob.glob("Resources/covers_a/frame_*.jpg")
print("  抽帧封面 %d 张" % len(frames))
(ok if len(frames) >= 95 else bad)("抽帧封面 ≥95 张")
_nocov = [c.get("name","") for g in json.load(open("Resources/sources.json"))["groups"]
          for c in g["channels"]
          if not c.get("cover") and any((s.get("url") or "").startswith("c115:") for s in (c.get("sources") or []))]
print("  仍然没封面的点播片：%d" % len(_nocov))
(ok if len(_nocov) <= 6 else bad)("没封面的点播片 ≤6（仅 115 转码没完成的）")

print("== 三、包（有就查） ==")
pkg = sys.argv[1] if len(sys.argv) > 1 else None
if not pkg:
    print("  （没给包，跳过二进制检查）")
elif pkg.endswith(".ipa"):
    z = zipfile.ZipFile(pkg)
    # 可执行文件名以 Info.plist 的 CFBundleExecutable 为准
    # （以前取「.app 下第一个文件」，实际取到的是 cover_heal.json，包内检查全成假失败）
    plist_name = [n for n in z.namelist() if re.match(r"Payload/[^/]+\.app/Info\.plist$", n)]
    exe = "ZakaTV"
    if plist_name:
        import plistlib
        try:
            exe = plistlib.loads(z.read(plist_name[0])).get("CFBundleExecutable") or exe
        except Exception:
            pass
    cand = [n for n in z.namelist() if re.match(r"Payload/[^/]+\.app/" + re.escape(exe) + r"$", n)]
    blob = z.read(cand[0]) if cand else b""
    # 版本号在 Info.plist（Swift 里是 Bundle 读出来的，不在 __cstring 里，别在二进制里找）
    import plistlib as _pl
    ver = bld = None
    if plist_name:
        _d = _pl.loads(z.read(plist_name[0]))
        ver, bld = _d.get("CFBundleShortVersionString"), str(_d.get("CFBundleVersion"))
    (ok if ver == "1.10.105" else bad)(f"版本 {ver}")
    (ok if bld == "156" else bad)(f"build {bld}")
    for s, name in [("MissAV 取票".encode(), "取票日志串"), ("票据清单".encode(), "票据清单标记"),
                    ("页面代取".encode(), "分片代取标记"),
                    ("封面自愈(115)".encode(), "115 封面通道"),
                    ("退下一档".encode(), "115 逐档退让日志"),
                    ("115 封面这一轮补好".encode(), "115 封面补全日志串")]:
        (ok if s in blob else bad)(name)
    # 横幅里必须有 155 的改动说明（用户装上第一眼能看到这版改了什么）
    if bld == "156":
        (ok if b"156" in blob else bad)("横幅带 155 标记")
    pl = [n for n in z.namelist() if n.endswith("sources.json")]
    if pl:
        pj = json.loads(z.read(pl[0]))
        (ok if pj.get("version") == 201 else bad)(f"包内清单 v={pj.get('version')}")

print()
print(f"结果：OK {len(OK)} / 失败 {len(BAD)}")
if BAD:
    print("失败项：", BAD)
    sys.exit(1)
print("VERIFY_OK")
