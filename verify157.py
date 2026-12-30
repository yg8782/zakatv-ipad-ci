#!/usr/bin/env python3
"""157 验收：封面抽帧自愈（115 那批没有番号的片）。

用法：python3 verify157.py [ipa路径]
没有包时只查源码与清单（构建前自查也能跑）。
"""
import json, os, subprocess, sys, zipfile

OK, BAD = [], []
def ok(m): OK.append(m); print("  ✔", m)
def bad(m): BAD.append(m); print("  ✗", m)

ROOT = os.path.dirname(os.path.abspath(__file__))
os.chdir(ROOT)

print("== 一、源码：抽帧模块 ==")
cf = open("Sources/CoverFrame.swift").read() if os.path.exists("Sources/CoverFrame.swift") else ""
for probe, name in [
    ("enum CoverFrame", "CoverFrame 模块存在"),
    ("static func from115(pickcode: String) async -> Data?", "from115 入口"),
    ("AVURLAssetHTTPHeaderFieldsKey", "直连带上 115 的 Cookie/UA/Referer"),
    ("PlaylistRelay.shared.wrap(hs)", "被挡时借本机中继那条能播的链"),
    ("AVAssetImageGenerator", "用 AVFoundation 抽帧"),
    ("maximumSize = CGSize(width: 720", "抽到 720 宽（统一尺寸）"),
    ("isPicture(cg)", "抽到的帧要过画面检查"),
    ("mean < 18", "黑场不当封面"),
    (">= 10", "大片同色/纯白字卡不当封面"),
    ("requestedTimeToleranceBefore", "给容差（不必精确到帧）"),
    ("grabFromSegments(hs)", "第三条兜底：自己下分片再抽"),
    ("#EXT-X-MAP:URI=", "fMP4 先下 init 段"),
    ("coverframe_", "分片拼成本机临时文件"),
    ("AVURLAsset(url: tmp", "本地文件抽帧（不靠 AVFoundation 的网络栈）"),
]:
    (ok if probe in cf else bad)(name)
if "import AVFoundation" in cf: ok("import AVFoundation")
else: bad("缺 import AVFoundation")

print("== 二、源码：自愈接线 ==")
heal = open("Sources/CoverHeal.swift").read()
for probe, name in [
    ("func run115(_ items: [(id: String, pc: String, name: String)]", "run115 收片名（日志能写清是哪部）"),
    ("CoverFrame.from115(pickcode: it.pc)", "run115 走抽帧"),
    ("云盘清单里抽不到帧", "抽不到时日志写原因"),
    ("封面自愈(115) · 补好", "补好有日志"),
    ("封面自愈(115) · 没取到", "没取到有日志"),
    ("func runWhenFree(", "按片名那批排到 115 那轮后面"),
]:
    (ok if probe in heal else bad)(name)

store = open("Sources/Store.swift").read()
for probe, name in [
    ("items115.append((c.id, String(u.dropFirst(\"c115:\".count)), c.name))", "进区收集带片名"),
    ("CoverHeal.shared.run115(items115, limit: 8)", "进区一轮 8 张"),
    ("CoverHeal.shared.runWhenFree(ids: todo", "② 那批排队而不是被吃掉"),
]:
    (ok if probe in store else bad)(name)

print("== 三、清单与版本 ==")
d = json.load(open("Resources/sources.json"))
groups = d["groups"]
total = sum(len(g["channels"]) for g in groups)
fill = 0
fill115 = 0
for g in groups:
    for c in g["channels"]:
        cov = (c.get("cover") or "").replace("bundle:", "")
        if cov.startswith("fill_"):
            fill += 1
            if any((s.get("url") or "").startswith("c115:") for s in c.get("sources") or []):
                fill115 += 1
print("  version =%s | 总台数 =%d | 占位封面 =%d（其中 c115 源 =%d）" % (d.get("version"), total, fill, fill115))
(ok if d.get("version") == 202 else bad)("清单版本 v202")
(ok if fill115 > 900 else bad)("占位封面绝大多数是 115 源（抽帧够得着）：%d" % fill115)

proj = open("project.yml").read()
(ok if 'MARKETING_VERSION: "1.10.106"' in proj else bad)("版本 1.10.106")
(ok if 'CURRENT_PROJECT_VERSION: "157"' in proj else bad)("build 157")
(ok if "Sources" in proj else bad)("Sources 整目录进工程（新文件不用手加）")

app = open("Sources/App.swift").read()
(ok if "封面抽帧自愈（157）" in app else bad)("启动横幅写了 157 改了什么")
(ok if "从 115 云盘抽帧补没有番号的那批" in app else bad)("设置页一键补全按钮")
(ok if "heal.run115(items, limit: 200)" in app else bad)("一键补全走 run115（一次 200 张）")

if len(sys.argv) > 1 and sys.argv[1].endswith(".ipa"):
    ipa = sys.argv[1]
    print("== 四、包内 ==")
    try:
        z = zipfile.ZipFile(ipa)
        names = z.namelist()
    except Exception as e:
        bad("打不开 ipa：%s" % e); names = []
    if names:
        plists = [n for n in names if n.endswith(".app/Info.plist")]
        if plists:
            raw = z.read(plists[0])
            s = raw.decode("utf-8", "ignore")
            (ok if "1.10.106" in s else bad)("包内 MARKETING_VERSION 1.10.106")
            (ok if "<string>157</string>" in s else bad)("包内 build 157")
        else:
            bad("包里找不到 Info.plist")
        want = ["ZakaTV", "sources.json", "cover_heal.json"]
        for w in want:
            (ok if any(w in n for n in names) else bad)("包内有 %s" % w)

print()
print("VERIFY_OK %d/%d" % (len(OK), len(OK) + len(BAD)) if not BAD
      else "VERIFY_FAIL %d/%d" % (len(OK), len(OK) + len(BAD)))
if BAD:
    for b in BAD: print("   -", b)
sys.exit(0 if not BAD else 1)
