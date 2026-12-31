import Foundation
import CoreFoundation

/// **外挂字幕（1.10.67 / 118）**
///
/// 用户要的三件事，这里一次做完：
///  ① 选本地 `.srt/.ass/.vtt` 直接挂上（不依赖任何网站，最稳）
///  ② 偏差 ±0.1 秒微调，按片记住（下次点开这部自动挂同一条、同一个偏差）
///  ③ 在线按番号搜（Javzimu 一类中文站），挑「片长最接近」的那条，下载后过四条合格线
///
/// 为什么下载/挑版逻辑写在这里而不是播放器里：
/// 播放器只管 `sub-add <路径>`；文件的取、洗、验、记全部归这一层，
/// 以后换源站只改这一层，播放通路一行都不用动。
enum SubtitleKit {

    // MARK: - 数据

    struct Record: Codable, Equatable {
        /// 文件名（存在 App 自己的 Subs 目录里）。**不存绝对路径**：
        /// App 升级/重装后沙盒路径会变，存绝对路径会让「按片记住」全部失效。
        var file: String
        /// 偏差（秒）。正数 = 字幕更晚出现
        var delay: Double
        var label: String
        /// local / online / bundle
        var source: String
        var cues: Int
        /// 中文字符占比 0~1
        var chinese: Double
        /// 末条时间码 `hh:mm:ss`
        var lastTS: String

        var url: URL { SubtitleKit.dir.appendingPathComponent(file) }
        var exists: Bool { FileManager.default.fileExists(atPath: url.path) }
    }

    /// 一条在线搜索结果
    struct Hit: Identifiable {
        let id = UUID()
        var cid: String
        var ext: String
        var name: String
        var durationSec: Double
        var languages: [String]
        var query: String

        var durationText: String {
            guard durationSec > 0 else { return "—" }
            let s = Int(durationSec.rounded())
            return String(format: "%d:%02d", s / 60, s % 60)
        }
        var langText: String { languages.isEmpty ? "—" : languages.joined(separator: "/") }
    }

    enum SearchResult {
        case hits([Hit])
        case empty
        case blocked(String)
        case failed(String)
    }

    // MARK: - 目录

    static var dir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("Subs", isDirectory: true)
        if !FileManager.default.fileExists(atPath: d.path) {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        return d
    }

    // MARK: - 按片记住

    private static let storeKey = "sub.byChannel.v2"

    private static func table() -> [String: Record] {
        guard let s = UserDefaults.standard.string(forKey: storeKey),
              let d = s.data(using: .utf8),
              let m = try? JSONDecoder().decode([String: Record].self, from: d) else { return [:] }
        return m
    }

    private static func write(_ m: [String: Record]) {
        guard let d = try? JSONEncoder().encode(m), let s = String(data: d, encoding: .utf8) else { return }
        UserDefaults.standard.set(s, forKey: storeKey)
    }

    static func remembered(for channel: String) -> Record? {
        guard !channel.isEmpty, let r = table()[channel] else { return nil }
        return r.exists ? r : nil
    }

    static func remember(_ r: Record?, for channel: String) {
        guard !channel.isEmpty else { return }
        var m = table()
        if let r { m[channel] = r } else { m.removeValue(forKey: channel) }
        write(m)
    }

    /// 只改偏差（微调时每点一下都走这里，落盘一次）
    static func setDelay(_ d: Double, for channel: String) {
        guard !channel.isEmpty, var r = table()[channel] else { return }
        r.delay = (d * 10).rounded() / 10
        var m = table()
        m[channel] = r
        write(m)
    }

    /// 记过的全部清掉（设置页「清空外挂字幕记录」用）
    static func forgetAll() {
        UserDefaults.standard.removeObject(forKey: storeKey)
    }

    // MARK: - 解析与自检

    /// 文本解码：BOM → UTF-8 → UTF-16 → GB18030（国内字幕大把是 GBK）
    static func decode(_ data: Data) -> (text: String, encoding: String) {
        if data.count >= 3, data[0] == 0xEF, data[1] == 0xBB, data[2] == 0xBF {
            let d = data.subdata(in: 3..<data.count)
            if let s = String(data: d, encoding: .utf8) { return (s, "UTF-8 BOM") }
        }
        if data.count >= 2, data[0] == 0xFF, data[1] == 0xFE {
            if let s = String(data: data, encoding: .utf16LittleEndian) { return (s, "UTF-16LE") }
        }
        if data.count >= 2, data[0] == 0xFE, data[1] == 0xFF {
            if let s = String(data: data, encoding: .utf16BigEndian) { return (s, "UTF-16BE") }
        }
        if let s = String(data: data, encoding: .utf8) { return (s, "UTF-8") }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let s = String(data: data, encoding: String.Encoding(rawValue: gb)) { return (s, "GB18030") }
        return (String(decoding: data, as: UTF8.self), "未知")
    }

    struct Check {
        var cues: Int
        var chinese: Double
        var lastTS: String
        var encoding: String
        var bytes: Int
        var broken: Bool

        var chineseText: String { String(format: "%.0f%%", chinese * 100) }
        var plain: String {
            "条数 \(cues) · 中文 \(chineseText) · 末条 \(lastTS.isEmpty ? "—" : lastTS) · \(encoding)"
        }
    }

    /// 自检：条数、中文占比、末条时间码、乱码。
    /// 这不是「猜」，全是能从文件本身算出来的数字 —— 面板上直接显示，不合格会说出来。
    static func inspect(_ text: String, encoding: String, bytes: Int) -> Check {
        let norm = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var cues = 0
        var pay: [String] = []
        var lastTS = ""
        let isASS = norm.contains("[Events]") || norm.contains("Dialogue:")
        if isASS {
            for line in norm.components(separatedBy: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                guard t.hasPrefix("Dialogue:") else { continue }
                cues += 1
                let f = t.components(separatedBy: ",")
                if f.count >= 10 { pay.append(f[9...].joined(separator: ",")) }
                if f.count >= 2 { lastTS = srtTS(f[1]) ?? lastTS }
            }
        } else {
            let lines = norm.components(separatedBy: "\n")
            for (i, line) in lines.enumerated() {
                if line.contains("-->") {
                    cues += 1
                    let parts = line.components(separatedBy: "-->")
                    if let l = parts.last { lastTS = srtTS(l) ?? lastTS }
                    // 时间轴下面那几行就是台词（空行结束）
                    var j = i + 1
                    while j < lines.count, !lines[j].trimmingCharacters(in: .whitespaces).isEmpty {
                        let t = lines[j].trimmingCharacters(in: .whitespaces)
                        if !t.hasPrefix("NOTE") { pay.append(t) }
                        j += 1
                    }
                }
            }
        }
        let body = pay.joined()
        var cjk = 0, visible = 0
        for u in body.unicodeScalars {
            let v = u.value
            if v == 32 || v == 9 { continue }
            if v < 0x20 { continue }
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
                || (0xF900...0xFAFF).contains(v) || (0x3040...0x30FF).contains(v) { cjk += 1 }
            visible += 1
        }
        let ratio = visible > 0 ? Double(cjk) / Double(visible) : 0
        let broken = text.contains("\u{FFFD}") || text.contains("????")
        return Check(cues: cues, chinese: ratio, lastTS: lastTS,
                     encoding: encoding, bytes: bytes, broken: broken)
    }

    /// `00:01:23,456` / `00:01:23.456` / `0:01:23` → `00:01:23`
    private static func srtTS(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        let parts = t.replacingOccurrences(of: ".", with: ",").components(separatedBy: ",")
        guard let head = parts.first else { return nil }
        let hms = head.components(separatedBy: ":")
        guard hms.count == 3 else { return nil }
        return String(format: "%02d:%02d:%02d",
                      Int(hms[0]) ?? 0, Int(hms[1]) ?? 0, Int(hms[2]) ?? 0)
    }

    /// 末条时间码 → 秒（给「跟片长差多少」用）
    static func seconds(_ ts: String) -> Double? {
        let p = ts.components(separatedBy: ":")
        guard p.count == 3 else { return nil }
        guard let h = Double(p[0]), let m = Double(p[1]), let s = Double(p[2]) else { return nil }
        return h * 3600 + m * 60 + s
    }

    // MARK: - 落地

    static func extOf(_ name: String) -> String {
        let e = (name as NSString).pathExtension.lowercased()
        if ["srt", "ass", "ssa", "vtt"].contains(e) { return e == "ssa" ? "ass" : e }
        return "srt"
    }

    private static func safeName(_ raw: String) -> String {
        var s = (raw as NSString).lastPathComponent
        if s.isEmpty { s = "sub" }
        let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        s = String(s.unicodeScalars.map { ok.contains($0) ? Character($0) : "_" })
        if s.count > 80 { s = String(s.prefix(80)) }
        return s
    }

    /// 把一段字幕字节收进来：解码 → 判合格 → 落盘 → 返回记录。
    /// 不合格（没有时间轴 / 空文件 / 乱码）一律拒绝，不留垃圾文件。
    static func adopt(data: Data, name: String, channel: String, source: String,
                      done: @escaping (Record?, String) -> Void) {
        guard !data.isEmpty else { done(nil, "这个文件是空的"); return }
        guard data.count < 25 * 1024 * 1024 else { done(nil, "文件太大（>25MB），不像字幕"); return }
        let (text, enc) = decode(data)
        let chk = inspect(text, encoding: enc, bytes: data.count)
        guard chk.cues > 0 else {
            done(nil, "读不出时间轴，不像是字幕文件（只会认 srt / ass / vtt）")
            return
        }
        guard !chk.broken else {
            done(nil, "字幕里有乱码，多半是编码不对（把文件另存成 UTF-8 再导）")
            return
        }
        var file = safeName(name)
        if (file as NSString).pathExtension.isEmpty { file += ".srt" }
        // 同名覆盖前先清掉（用户可能重导了修正版）
        let url = dir.appendingPathComponent(file)
        try? FileManager.default.removeItem(at: url)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            done(nil, "存不进本机：\(error.localizedDescription)")
            return
        }
        let rec = Record(file: file, delay: 0, label: name, source: source,
                         cues: chk.cues, chinese: chk.chinese, lastTS: chk.lastTS)
        remember(rec, for: channel)
        done(rec, "")
    }

    /// 导入本地文件（走系统文件选择器给回来的 URL）
    static func adoptFile(url: URL, channel: String, source: String = "local",
                          done: @escaping (Record?, String) -> Void) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = (try? Data(contentsOf: url)) ?? Data()
        adopt(data: data, name: url.lastPathComponent, channel: channel, source: source, done: done)
    }

    // MARK: - 在线（Javzimu）

    /// 桌面 UA：源站对「App/非浏览器」的 UA 会更狠地拦。
    private static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    private static let base = "https://javzimu.com"
    /// 一次人机验证 = 5 次搜索额度；额度用完就在 App 里自己再解一次。
    private static var budget = 0
    private static var busy = false
    /// 源站按 IP 记罚：验证失败/空取次数多了直接封一整天（实测封到次日同一时刻）。
    /// 所以这里自己也要限节奏 —— 封了就别再打，省得把用户的出口彻底烧掉。
    private static var blockedUntil = Date.distantPast
    private static var lastVerify = Date.distantPast

    static var needsVerify: Bool { budget <= 0 }

    // MARK: - 出口（171）

    /// 字幕请求专用的隧道会话。
    ///
    /// 169 真机日志：
    ///   14:13:46 在线字幕自动加载没成（连不上字幕站（检查网络））· vmgv_94c658a4dcdf1efb
    ///   14:15:55 在线字幕自动加载没成（这部今天已经自动找过，不重复打源站）
    /// 这条「连不上」不是源站挂了 —— 字幕站和 YouTube 是同一类站，
    /// 直连 TCP 根本建不起来。隧道本来就在为 googlevideo 跑，顺手拿它当出口。
    /// 超时给 18/30 秒（Tunnel 里那个现成会话是 8/10 秒，对搜索接口太紧）。
    private static var tunnelSession: URLSession?
    private static var tunnelPort: UInt16 = 0

    static func tunneled() -> URLSession? {
        let p = Tunnel.shared.port
        guard p != 0 else { return nil }
        if let s = tunnelSession, tunnelPort == p { return s }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 18
        cfg.timeoutIntervalForResource = 30
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.connectionProxyDictionary = [
            "SOCKSEnable": 1,
            "SOCKSProxy": "127.0.0.1",
            "SOCKSPort": Int(p),
        ] as [AnyHashable: Any]
        let s = URLSession(configuration: cfg)
        tunnelSession = s
        tunnelPort = p
        return s
    }

    /// 取数据：隧道优先 → 直连兜底。
    ///
    /// 顺序是有讲究的：字幕站按出口 IP 记罚（`blockedUntil` 那套），
    /// 直连去撞等于把用户家宽 IP 直接喂给封禁名单，所以能走隧道就先走隧道；
    /// 有的站反而认家宽、把机房 IP 判成爬虫，所以隧道空了再直连补一次，两边都不放弃。
    static func fetch(_ r: URLRequest,
                      done: @escaping (Data?, URLResponse?, Error?) -> Void) {
        guard let t = tunneled() else {
            URLSession.shared.dataTask(with: r) { d, resp, err in done(d, resp, err) }.resume()
            return
        }
        t.dataTask(with: r) { d, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            if let d, !d.isEmpty, (200..<400).contains(code) {
                done(d, resp, err)
                return
            }
            URLSession.shared.dataTask(with: r) { d2, resp2, err2 in
                if let d2, !d2.isEmpty {
                    done(d2, resp2, err2)
                } else {
                    done(d, resp, err ?? err2)
                }
            }.resume()
        }.resume()
    }

    private static func req(_ path: String, method: String = "GET", json: [String: Any]? = nil,
                            done: @escaping (Int, Data) -> Void) {
        guard let u = URL(string: base + path) else { done(-1, Data()); return }
        var r = URLRequest(url: u)
        r.httpMethod = method
        r.timeoutInterval = 15
        r.setValue(ua, forHTTPHeaderField: "User-Agent")
        r.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        r.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        r.setValue(base + "/", forHTTPHeaderField: "Referer")
        if let json {
            r.httpBody = try? JSONSerialization.data(withJSONObject: json)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        fetch(r) { d, resp, _ in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let data = d ?? Data()
            if code == 429 {
                // {"captcha_blocked":true,"blocked_until":1798456663848}
                if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let ms = o["blocked_until"] as? Double, ms > 0 {
                    blockedUntil = Date(timeIntervalSince1970: ms / 1000.0)
                } else {
                    blockedUntil = Date().addingTimeInterval(600)
                }
            }
            done(code, data)
        }.resume()
    }

    /// 解一次人机验证（和自己写的抓取脚本同一套：SVG 里的字按 x 排出来）
    private static func verify(done: @escaping (Bool) -> Void) {
        lastVerify = Date()
        req("/api/captcha/challenge") { code, data in
            guard code == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cid = obj["captchaId"] as? String,
                  let img = obj["image"] as? String else {
                done(false)
                return
            }
            guard let ans = solveCaptcha(img), !ans.isEmpty else { done(false); return }
            req("/api/captcha/verify", method: "POST",
                json: ["captchaId": cid, "answer": ans]) { c2, d2 in
                guard c2 == 200,
                      let o2 = try? JSONSerialization.jsonObject(with: d2) as? [String: Any],
                      (o2["success"] as? Bool) == true else { done(false); return }
                budget = max(1, (o2["remaining"] as? Int) ?? 5)
                done(true)
            }
        }
    }

    /// SVG 验证码：把 `<text>` 里的字按 x 坐标拼起来。
    /// 低透明度（干扰字）和小字号（噪点）跳过 —— 这是实测出来的两条筛法。
    static func solveCaptcha(_ image: String) -> String? {
        var b64 = image
        if let comma = image.firstIndex(of: ",") {
            b64 = String(image[image.index(after: comma)...])
        }
        b64 = b64.replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let d = Data(base64Encoded: b64),
              let svg = String(data: d, encoding: .utf8) else { return nil }
        guard let re = try? NSRegularExpression(pattern: "<text([^>]*)>([^<]*)</text>") else { return nil }
        var items: [(Double, String)] = []
        let ns = svg as NSString
        for m in re.matches(in: svg, range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges >= 3 else { continue }
            let attrs = ns.substring(with: m.range(at: 1))
            let ch = ns.substring(with: m.range(at: 2))
            if ch.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            if let op = capture(attrs, "opacity=\"([\\d.]+)\""), op < 0.35 { continue }
            if let fs = capture(attrs, "font-size=\"(\\d+)\""), fs < 12 { continue }
            let x = capture(attrs, "\\bx=\"(-?[\\d.]+)\"") ?? 0
            items.append((x, ch))
        }
        items.sort { $0.0 < $1.0 }
        let ans = items.map { $0.1 }.joined().replacingOccurrences(of: " ", with: "")
        return ans.isEmpty ? nil : ans
    }

    private static func capture(_ s: String, _ pattern: String) -> Double? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 2 else { return nil }
        return Double(ns.substring(with: m.range(at: 1)))
    }

    /// 番号归一：`abc-123` / `ABC 123` / `abc123` 都认
    static func normalizeCode(_ raw: String) -> String {
        var s = raw.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: " ", with: "-")
        s = s.replacingOccurrences(of: "_", with: "-")
        // 中文/符号全去掉，只留 A-Z0-9 和连字符
        let ok = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        s = String(s.unicodeScalars.filter { ok.contains($0) }.map { Character($0) })
        while s.contains("--") { s = s.replacingOccurrences(of: "--", with: "-") }
        return s
    }

    // MARK: - 播放时自动加载（1.10.68 / 119）

    /// 从片 id / 片名里认番号（`ssis-992 4K60fps.restored` → `SSIS-992`，
    /// `mav_abc-123-uncensored-leak` → `ABC-123`）。认不出就返回 nil ——
    /// 绝不拿 pickcode / 哈希去瞎搜，那只会白白打源站一次。
    static func guessCode(_ raw: String) -> String? {
        var s = raw
        if s.hasPrefix("mav_") { s.removeFirst(4) }
        s = s.replacingOccurrences(of: "-uncensored-leak", with: "")
        s = s.replacingOccurrences(of: "_", with: "-")
        guard let re = try? NSRegularExpression(pattern: "([A-Za-z]{2,6})[-_ ]?(\\d{2,5})") else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 3 else { return nil }
        let a = ns.substring(with: m.range(at: 1))
        let b = ns.substring(with: m.range(at: 2))
        return normalizeCode("\(a)-\(b)")
    }

    private static let autoKey = "sub.auto.tried.v1"

    private static func autoMap() -> [String: Double] {
        guard let d = UserDefaults.standard.dictionary(forKey: autoKey) else { return [:] }
        var out: [String: Double] = [:]
        for (k, v) in d {
            if let n = v as? Double { out[k] = n }
            else if let i = v as? Int { out[k] = Double(i) }
        }
        return out
    }

    private static func autoTried(_ channel: String) -> Bool {
        guard let t = autoMap()[channel] else { return false }
        return Date().timeIntervalSince1970 - t < 12 * 3600
    }

    private static func markAutoTried(_ channel: String) {
        var m = autoMap()
        let now = Date().timeIntervalSince1970
        m[channel] = now
        if m.count > 500 {
            m = m.filter { now - $0.value < 12 * 3600 }
            if m.count > 500 { m = [:] }
        }
        UserDefaults.standard.set(m, forKey: autoKey)
    }

    /// 播放时自动挂中文字幕：按番号搜 → 取排第一的那条（片长最接近 / 中文优先）
    /// → 下载 → 过四条合格线 → 按片记住。
    ///
    /// 同一部片 12 小时内只自动试一次：源站按 IP 记罚，用户每点一次就打一次的话
    /// 当天就把出口烧了（前面踩过，封到次日）。手动面板里搜不受这条限制。
    static func autoFetch(channel: String, code rawCode: String, targetSec: Double,
                          done: @escaping (Record?, String) -> Void) {
        guard !channel.isEmpty else { done(nil, "没有片 id"); return }
        if autoTried(channel) { done(nil, "这部今天已经自动找过，不重复打源站"); return }
        let code = normalizeCode(rawCode)
        guard code.count >= 4 else { done(nil, "没认出番号"); return }
        markAutoTried(channel)
        search(code: code, targetSec: targetSec) { r in
            switch r {
            case .hits(let hs):
                guard let h = hs.first else { done(nil, "没搜到"); return }
                download(h, channel: channel) { rec, err in done(rec, err) }
            case .empty:
                done(nil, "没搜到")
            case .blocked(let m), .failed(let m):
                done(nil, m)
            }
        }
    }

    /// 按番号搜。返回的命中项已经按「片长最接近 targetSec」排好序。
    static func search(code raw: String, targetSec: Double = 0,
                       done: @escaping (SearchResult) -> Void) {
        let code = normalizeCode(raw)
        guard code.count >= 3 else { done(.failed("先输番号，例：ABC-123")); return }
        if busy { done(.failed("上一次搜索还在跑，稍等一下")); return }
        if Date() < blockedUntil {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            done(.blocked("字幕站把这个网络限流了，\(f.string(from: blockedUntil)) 之后才能再搜；先用本地字幕"))
            return
        }
        busy = true

        func finish(_ r: SearchResult) {
            busy = false
            done(r)
        }

        func perform(_ retries: Int) {
            let q = code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? code
            req("/api/search?name=\(q)") { status, data in
                budget -= 1
                if status == 200 {
                    var hits: [Hit] = []
                    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        let arr = (obj["results"] as? [[String: Any]])
                            ?? (obj["data"] as? [[String: Any]]) ?? []
                        for h in arr {
                            let cid = "\(h["cid"] ?? "")"
                            let ext = (h["ext"] as? String) ?? "srt"
                            let name = (h["name"] as? String) ?? code
                            let dur = Double("\(h["duration"] ?? 0)") ?? 0
                            let langs = (h["languages"] as? [String]) ?? []
                            var qs: [String] = []
                            func add(_ k: String, _ v: String) {
                                let e = v.addingPercentEncoding(
                                    withAllowedCharacters: .alphanumerics) ?? v
                                qs.append("\(k)=\(e)")
                            }
                            if let v = h["cid"] { add("cid", "\(v)") }
                            if let v = h["ext"] { add("ext", "\(v)") }
                            if let v = h["name"] { add("name", "\(v)") }
                            if let v = h["_ts"] { add("_ts", "\(v)") }
                            if let v = h["_sig"] { add("_sig", "\(v)") }
                            hits.append(Hit(cid: cid, ext: ext, name: name,
                                            durationSec: dur / 1000.0,
                                            languages: langs,
                                            query: qs.joined(separator: "&")))
                        }
                    }
                    if hits.isEmpty { finish(.empty); return }
                    // **170：先按片长筛一遍。**
                    //
                    // 同一个番号在字幕站上常有好几条：正片、合集、无码剪辑、不同発売版本，
                    // 片长差几十分钟。以前只在排序里比片长，`targetSec` 为 0 时那一项直接失效，
                    // 于是随便挑一条 —— 挂上去时间轴整条对不上（用户：「字幕全是错的」）。
                    // 现在：有片长的只留 ±8%（至少 ±60 秒）以内的；
                    // 一条都对得上号却又全都差很远时，宁可不挂，也不挂一条错的糊弄。
                    var pool = hits
                    if targetSec > 0 {
                        let tol = max(60.0, targetSec * 0.08)
                        let near = hits.filter { $0.durationSec > 0
                            && abs($0.durationSec - targetSec) <= tol }
                        if !near.isEmpty {
                            pool = near
                        } else if hits.contains(where: { $0.durationSec > 0 }) {
                            finish(.empty)
                            return
                        }
                    }
                    // 同一番号常有多条（不同片长）：片长最接近的排最前，中文/简体优先
                    pool.sort { a, b in
                        let da = targetSec > 0 ? abs(a.durationSec - targetSec) : 0
                        let db = targetSec > 0 ? abs(b.durationSec - targetSec) : 0
                        if abs(da - db) > 20 { return da < db }
                        let ca = a.languages.contains { $0.contains("简") || $0.contains("中") } ? 0 : 1
                        let cb = b.languages.contains { $0.contains("简") || $0.contains("中") } ? 0 : 1
                        return ca < cb
                    }
                    finish(.hits(pool))
                    return
                }
                if (status == 403 || status == 429), retries > 0 {
                    budget = 0
                    verify { ok in
                        if ok { perform(retries - 1) }
                        else { finish(.blocked("源站在限流/要人机验证，过几分钟再搜")) }
                    }
                    return
                }
                if status == 403 || status == 429 || status == 503 {
                    finish(.blocked("源站在限流/要人机验证，过几分钟再搜"))
                } else if status < 0 {
                    finish(.failed("连不上字幕站（检查网络）"))
                } else {
                    finish(.failed("源站返回 HTTP \(status)"))
                }
            }
        }

        if budget <= 0 {
            // 连着解验证码会被判「失败验证过多」→ 封 IP 一整天。两次验证之间至少隔 20 秒。
            let gap = Date().timeIntervalSince(lastVerify)
            if gap < 20 {
                busy = false
                done(.blocked("刚验证过一次，等 \(Int(20 - gap) + 1) 秒再搜"))
                return
            }
            verify { ok in
                if ok { perform(1) }
                else { finish(.blocked("源站这会儿要人机验证，过几分钟再搜；也可以直接拖本地字幕进来")) }
            }
        } else {
            perform(1)
        }
    }

    /// 下载一条命中项并落地
    static func download(_ hit: Hit, channel: String,
                         done: @escaping (Record?, String) -> Void) {
        guard !hit.query.isEmpty else { done(nil, "这条没有下载地址"); return }
        req("/api/download?\(hit.query)") { status, data in
            guard status == 200, !data.isEmpty else {
                done(nil, status == 403 ? "下载被源站挡了（限流），过会儿再试"
                                        : "下载失败（HTTP \(status)）")
                return
            }
            // 170：`hit.name` 本身常带着 `.srt`，再拼一次就成了 `xxx_JUR-753.srt.srt`（旧日志里就有）
            let base = hit.name.hasSuffix("." + hit.ext)
                ? String(hit.name.dropLast(hit.ext.count + 1))
                : hit.name
            let name = safeName("\(channel)_\(base).\(hit.ext)")
            adopt(data: data, name: name, channel: channel, source: "online", done: done)
        }
    }

    /// 从直链取一份（面板里的「直链加载」：m3u8 之外任何 http 字幕地址都能用）
    static func loadURL(_ raw: String, channel: String,
                        done: @escaping (Record?, String) -> Void) {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: t), let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            done(nil, "地址不对，要 http/https 开头")
            return
        }
        var r = URLRequest(url: u)
        r.timeoutInterval = 20
        r.setValue("Mozilla/5.0 (iPad; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
                   + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                   forHTTPHeaderField: "User-Agent")
        fetch(r) { d, resp, err in
            guard let d, !d.isEmpty else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                done(nil, code > 0 ? "取不到（HTTP \(code)）"
                                   : (err?.localizedDescription ?? "取不到内容"))
                return
            }
            let ext = (u.path as NSString).pathExtension.lowercased()
            let name = "\(channel)_\(u.lastPathComponent.isEmpty ? "sub.\(extOf(ext))" : u.lastPathComponent)"
            adopt(data: d, name: safeName(name), channel: channel, source: "online", done: done)
        }.resume()
    }
}
