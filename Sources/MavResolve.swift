import Foundation
import WebKit

/// MissAV 片源的「真浏览器重新解析」（1.10.80 / 131）。
///
/// 为什么要这么干：片单里每条 MissAV 条目存的都是**当时的**清单地址
/// （`https://c.surrit.com/<uuid>/1080p/video.m3u8`）。这条地址会以两种方式失效：
/// ① 源站把片撤了 → 那个 uuid 永远 404（`cf-cache-status: EXPIRED`，换哪个出口都一样）；
/// ② 站点把播放清单换了签名/路径 → 老地址回 CF 拦截页。
/// 光拿 URLSession 去撞是撞不出来的 —— Cloudflare 认的是**真浏览器跑完挑战之后的那次请求**。
///
/// 所以照夜匣（NightVault）验过的路子来：
/// 1. 先把片源页 HTML 用普通请求取一次，里面常常直接写着现成的清单地址（快，约 1 秒）；
/// 2. 没有就开一个**真 WKWebView** 把片源页跑起来，让页面自己的播放器去要清单，
///    再用 JS 从 `performance.getEntriesByType('resource')` / `<video>.currentSrc` 里
///    把它正在用的那条 m3u8 抄下来（慢，十几秒，但拿到的就是浏览器正在播的那条）；
/// 3. 顺手把 surrit 域发下来的 cookie 收着，之后中继取清单/分片都带上。
final class MavResolve {
    static let shared = MavResolve()

    /// 跟 Safari 一致的 iPad 身份。固定一套、一次启动不变（同一秒里换身份更容易被认出来）。
    static let ua = "Mozilla/5.0 (iPad; CPU OS 17_1 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.1 Mobile/15E148 Safari/604.1"
    static let acceptLanguage = "zh-CN,zh-Hans;q=0.9,en;q=0.8"

    /// 站上换过好几次域名：按顺序试，哪个能开出页面用哪个。
    ///
    /// **140 用户指定 `missav.live` 为准、放第一位。** 用户原话：「missav 网站的网址是
    /// missav.live，用这个网站做 miss 区的内置播放应该比原生强」。.ws 和 .ai 留在后面当备胎：
    /// 这站一直三域名轮换，谁先挂都不一定，只是**首选**听用户的。
    static let hosts = ["https://missav.live", "https://missav.ws", "https://missav.ai"]

    /// 片单里 MissAV 条目的 id 就是 `mav_<slug>`，slug 直接能拼出片源页。
    static func slug(_ id: String) -> String? {
        guard id.hasPrefix("mav_") else { return nil }
        let s = String(id.dropFirst(4))
        return s.count > 2 ? s : nil
    }

    private var memo: [String: (url: String, at: Date)] = [:]
    private let lock = NSLock()

    /// 上一轮 freshStreams 空的**原因**（1.10.83 / 134）。
    ///
    /// `network` 网络到源站不通（超时）· `gone` 源站撤片（404）· `challenge` 人机校验
    /// · `blocked` CDN 拦截页 · `none` 页面里本来就没地址。
    /// 133 把这几样一律当「源站可能真没这部了」，用户会以为片被删了。
    private(set) var lastEmptyWhy = ""

    /// 给状态栏/日志说人话用。
    var emptyReasonText: String {
        switch lastEmptyWhy {
        case "network": return "网络连不上片源服务器（超时）"
        case "gone": return "源站撤片（404）"
        case "challenge": return "源站这会儿要人机验证"
        case "blocked": return "CDN 拦截页（按出口拦）"
        default: return "页面里没取到播放地址"
        }
    }

    /// 起播失败时给用户看的那一句。**超时不能写成「片没了」** —— 等会儿还能播。
    var emptyReasonHint: String {
        switch lastEmptyWhy {
        case "network": return "这台的网络现在连不上片源服务器（超时，不是片被撤）· 换张网或过一会儿再试"
        case "challenge": return "源站这会儿在做验证 · 过几分钟再点"
        case "gone": return "这部在源站已经没有可用片源了 · 换一部试试"
        case "blocked": return "片源这会儿把这条线路挡了 · 过一会儿再点"
        default: return "这部这会儿取不到片源 · 换一部或稍后再试"
        }
    }

    /// surrit CDN 发下来的 cookie（页面跑起来之后才会有）
    private(set) var cdnCookie = ""

    /// 二十秒内重复点开同一部不再重跑一遍浏览器（那一步十几秒，太贵）
    func cached(_ slug: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let m = memo[slug] else { return nil }
        if Date().timeIntervalSince(m.at) > 20 * 60 {
            memo.removeValue(forKey: slug)
            return nil
        }
        return m.url
    }

    private func remember(_ slug: String, _ url: String) {
        lock.lock(); memo[slug] = (url, Date()); lock.unlock()
    }

    func setCDNCookie(_ c: String) {
        let t = c.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock(); cdnCookie = t; lock.unlock()
        PlaylistRelay.shared.setMavCookie(t)
    }

    /// 重新解析出**现在真能播**的清单地址（132 起改成「多候选 + 逐条验」）。
    ///
    /// 132 真机日志（08:17:38）把旧做法的毛病全暴露了：
    /// ```
    /// 页面里现成地址 · rki-778-uncensored-leak
    /// 重新解析到清单 https://c.surrit.com/c544a778-…/1080p/video.m3u8 → 重开
    /// 上游不通 · 这条源已被源站撤掉（404 Not Found）
    /// ```
    /// 三个错叠加在一起：
    /// ① 页面里第一个 surrit uuid 未必是这部片的（广告位、预载位也挂同一个 CDN）；
    /// ② 同一个 uuid 下 1080P 死了，720P 不一定死；只挑一条就是赌；
    /// ③ **拿到就直接当「已验证」起播**，404 让用户白等一轮。
    /// 现在：把能拼的候选都拼出来，逐条用 `alive()` 实检，验通的才算数。
    func freshStreams(slug: String) async -> [String] {
        lastEmptyWhy = ""
        var kinds: [String] = []
        var sawChallenge = false
        if let c = cached(slug) {
            // 缓存里的也要当场再确认一次（可能是十几分钟前的地址，早就撤了）
            let k = await Self.probeKind(c, timeout: 6)
            if k == "ok" { return [c] }
            kinds.append(k)
            lock.lock(); memo.removeValue(forKey: slug); lock.unlock()
        }
        // ① 页面 HTML 里现成的（快，约 1 秒）
        var live: [String] = []
        for host in Self.hosts {
            if let more = await Self.quickCaptures(page: "\(host)/cn/\(slug)"), !more.isEmpty {
                Diag.shared.add("MissAV 重新解析 · 页面里现成地址 \(more.count) 条 · \(slug)")
                let r = await Self.verifyCandidates(more)
                live = r.live
                kinds.append(contentsOf: r.kinds)
                break
            }
        }
        // ② 快速路一条都没验通 → 还是得让真浏览器跑一遍（132 栽的就是这一步没做：
        //    HTML 里那个 uuid 是旧的，验不过就直接返回空，等于白解析一次）
        if live.isEmpty {
            let probe = MavProbe()
            for (i, host) in Self.hosts.enumerated() {
                if let more = await probe.captures(page: "\(host)/cn/\(slug)", timeout: i == 0 ? 14 : 8),
                   !more.isEmpty {
                    Diag.shared.add("MissAV 重新解析 · 真浏览器取到 \(more.count) 条 · \(slug)")
                    let r = await Self.verifyCandidates(more)
                    live = r.live
                    kinds.append(contentsOf: r.kinds)
                    if !live.isEmpty { break }
                }
                if await probe.sawChallenge {
                    Diag.shared.add("MissAV 重新解析 · 撞上人机校验页（\(host)）· \(slug)")
                    sawChallenge = true
                    break
                }
            }
        } else if cdnCookie.isEmpty {
            // **146：快速路（只取页面 HTML 抓地址）根本不跑浏览器，所以 cookie 一直是空的。**
            // 144 真机日志里「MissAV 重新解析 · 页面里现成地址 3 条」走的正是这条路 ——
            // 地址抓到了，凭据一个没收到，后面所有请求都靠裸请求硬撞。
            // 地址已经有了，这里补跑一次真浏览器，只为把 CDN 的放行凭据收下来：
            // 后台跑、不挡这次起播，下次进区就有凭据可用了。
            let slug0 = slug
            Task.detached {
                let probe = MavProbe()
                for host in Self.hosts {
                    if let more = await probe.captures(page: "\(host)/cn/\(slug0)", timeout: 10),
                       !more.isEmpty { break }
                }
            }
        }
        if let first = live.first {
            remember(slug, first)
        } else {
            lastEmptyWhy = Self.classify(kinds, challenge: sawChallenge)
            Diag.shared.add("MissAV 重新解析没取到 · 原因 \(lastEmptyWhy)"
                + (kinds.isEmpty ? "" : " · 候选逐个 \(kinds.prefix(6).joined(separator: "/"))") + " · \(slug)")
        }
        return live
    }

    /// 空的这一轮到底是哪种空（134）。
    ///
    /// 顺序有讲究：**先看有没有真 404**（那是源站撤片，换网络也没用），
    /// 再看超时（网络不通，等会儿还能播），最后才是校验页/拦截页。
    private static func classify(_ kinds: [String], challenge: Bool) -> String {
        if kinds.contains("gone") { return "gone" }
        if kinds.contains("timeout") { return "network" }
        if challenge { return "challenge" }
        if kinds.contains(where: { $0 == "blocked" || $0.hasPrefix("http") }) { return "blocked" }
        return "none"
    }

    /// 逐条实检（最多验 3 条，凑够 2 条活的就停）。
    /// 返回活的和每条的死法 —— 上层要拿「死法」区分是网络不通还是片被撤了。
    static func verifyCandidates(_ cands: [String]) async -> (live: [String], kinds: [String]) {
        var live: [String] = []
        var kinds: [String] = []
        for u in cands.prefix(3) {
            let k = await probeKind(u)
            if k == "ok" {
                live.append(u)
                if live.count >= 2 { break }
            } else {
                kinds.append(k)
                Diag.shared.add("MissAV 重新解析 · 这条候选不通（\(k) · \(short(u))）· 往下验")
            }
        }
        return (live, kinds)
    }

    /// 兼容旧调用：只要一条。
    func freshStream(slug: String) async -> String? {
        await freshStreams(slug: slug).first
    }

    /// 这条清单现在真能播吗。
    ///
    /// 只取前 4KB：HLS 清单第一行必定是 `#EXTM3U`，拿到它就说明源站真在给清单。
    /// 回 CF 那页 27150 字节的 `Not Found`、或者人机校验页，都过不了这一关。
    /// 一次几百毫秒 —— 比让用户点开黑屏等 30 秒划算太多。
    static func alive(_ url: String, timeout: Double = 3.5) async -> Bool {
        let k = await probeKind(url, timeout: timeout)
        return k == "ok"
    }

    /// 这一条到底是「能播」还是「哪种不能播」（1.10.83 / 134）。
    ///
    /// 133 真机日志（09:52:12）栽在这里：直连超时、家宽节点超时、换 3 个出口全超时，
    /// 结果一律报成「重新解析没拿到可播地址（源站可能真没这部了）」——
    /// 用户以为片被删了，其实是**这台机器此刻网络到源站整条不通**。
    /// 超时和撤片是两件完全不同的事，必须分开：超时等会儿还能播，撤片就是永远没了。
    ///
    /// 返回：`ok` 有 #EXTM3U / `timeout` 请求根本没回来 / `gone` 404 撤片
    ///      / `blocked` 200 但不是清单（CDN 拦截页）/ `http<code>` 其它状态码
    ///
    /// **140 把默认超时从 3.5 秒放到 6 秒**：139 真机日志（14:57:16 / 19 / 23）三条候选
    /// 的间隔正好是 3.5 秒 —— 说明不是地址错、也不是 403，是**每一条都被 3.5 秒掐死**。
    /// 而同一分钟里设备直连 c.surrit.com 明明拿到过 `HTTP 200 · 58695 字节 · #EXTM3U`
    /// （14:56:22 那行），同一时刻台湾直播源也「连着 3 次没给出结论」——
    /// 那会儿是整条网络在抖，3.5 秒的量法必然全灭。CF 首次回源本来就要几秒。
    static func probeKind(_ url: String, timeout: Double = 6.0) async -> String {
        guard let u = URL(string: url) else { return "bad" }
        func once(_ withRange: Bool) async -> (Int, Data)? {
            var req = URLRequest(url: u)
            req.timeoutInterval = timeout
            req.cachePolicy = .reloadIgnoringLocalCacheData
            // **146：这里原来自己拼了一套头（UA / Accept-Language / Referer），
            // 和中继取清单那套（`PlaylistRelay.decorate`）是两个身份 ——
            // 少了 Cookie、UA 也不一样，于是同一个地址会出现
            // 「预检判能播、中继取到拦截页」或者反过来的分裂判断（144 真机日志里两种都出现了）。
            // 统一走一套：预检过了，才算真过；预检不过，中继那条也一样不过。
            PlaylistRelay.decorate(&req)
            if withRange { req.setValue("bytes=0-4095", forHTTPHeaderField: "Range") }
            guard let (d, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse else { return nil }
            return (http.statusCode, d)
        }
        var r = await once(true)
        // 有的 CDN 不认 Range（回 416 或直接 200 全量），退一步不带 Range 再问一次
        if let x = r, x.0 != 200, x.0 != 206 { r = await once(false) }
        // **142：403 很可能是 Referer 不对**（主站已经从 missav.ws 挪到 missav.live）。
        // 换另一个 Referer 再问一次；哪个被认下来，AppConfig 会记住，后面的请求就用它。
        if let x = r, x.0 == 403, AppConfig.switchMissavReferer() {
            Diag.shared.add("MissAV 片源 403 · 换 Referer 重试 · \(AppConfig.missavReferer)")
            r = await once(true)
            if let y = r, y.0 != 200, y.0 != 206 { r = await once(false) }
        }
        guard let (code, data) = r else { return "timeout" }
        if code == 404 { return "gone" }
        guard code == 200 || code == 206 else { return "http\(code)" }
        let text = String(data: data.prefix(4096), encoding: .utf8) ?? ""
        return text.contains("#EXTM3U") ? "ok" : "blocked"
    }

    private static func short(_ u: String) -> String {
        // 日志里只留 uuid + 画质，别把整条地址铺满一行
        let parts = u.components(separatedBy: "/")
        guard parts.count >= 3 else { return u }
        return parts.suffix(3).joined(separator: "/")
    }

    /// 片源页 HTML 里能拼出的**全部**清单地址（按优先级排好，去重）。
    static func quickCaptures(page: String) async -> [String]? {
        guard let u = URL(string: page) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 8
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language")
        req.setValue(page, forHTTPHeaderField: "Referer")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
        let text = String(data: data, encoding: .utf8) ?? ""
        guard !text.isEmpty, !text.contains("Just a moment") else { return nil }
        let all = pickAll(from: [text])
        return all.isEmpty ? nil : all
    }

    /// 兼容旧调用
    static func quickCapture(page: String) async -> String? {
        await quickCaptures(page: page)?.first
    }

    /// 从一批文本里挑一条清单地址：1080P 优先，其次 720P，再其次任意 m3u8。
    ///
    /// 131 实测（GitHub runner 真机取页面）：片源页原文里**没有**完整的 m3u8，
    /// 但有一串 JSON 转义过的 CDN 地址 ——
    /// `"https:\/\/c.surrit.com\/c544a778-…\/seek\/_0.jpg"`。
    /// 所以先把 `\/` 还原成 `/`，再从 `c.surrit.com/<uuid>` 里把 uuid 提出来，
    /// 按 CDN 的老规矩拼回 1080P/720P 两条。页面正文里还有两三个广告 iframe 的 uuid，
    /// 只看挂在 surrit 上的那个，别的不要。
    static func pick(from texts: [String]) -> String? {
        var urls: [String] = []
        var cdnUUIDs: [String] = []
        var anyUUIDs: [String] = []
        let urlRe = try? NSRegularExpression(pattern: "https?://[^\"'<>\\s]+?\\.m3u8[^\"'<>\\s]*")
        let cdnRe = try? NSRegularExpression(
            pattern: "c\\.surrit\\.com/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})")
        let uuidRe = try? NSRegularExpression(
            pattern: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
        for raw in texts {
            // JSON / JS 里转义的斜杠先还原，不然 \/ 把地址切碎了（131 就是被这个骗过去的）
            let t = raw.replacingOccurrences(of: "\\/", with: "/")
            let ns = t as NSString
            let all = NSRange(location: 0, length: ns.length)
            for m in urlRe?.matches(in: t, range: all) ?? [] {
                let v = ns.substring(with: m.range)
                if !urls.contains(v) { urls.append(v) }
            }
            for m in cdnRe?.matches(in: t, range: all) ?? [] {
                if m.numberOfRanges > 1 {
                    let v = ns.substring(with: m.range(at: 1))
                    if !cdnUUIDs.contains(v) { cdnUUIDs.append(v) }
                }
            }
            for m in uuidRe?.matches(in: t, range: all) ?? [] {
                let v = ns.substring(with: m.range)
                if !anyUUIDs.contains(v) { anyUUIDs.append(v) }
            }
        }
        func rank(_ u: String) -> Int {
            let l = u.lowercased()
            if l.contains("/2160p/") || l.contains("/4k/") { return 5 }
            if l.contains("/1080p/") { return 4 }
            if l.contains("/720p/") { return 3 }
            if l.contains("/480p/") || l.contains("/360p/") { return 1 }
            if l.contains("playlist.m3u8") || l.contains("master") { return 2 }
            return 0
        }
        if let best = urls.max(by: { rank($0) < rank($1) }) { return best }
        // 只认挂在 surrit 上的 uuid；页面里别的 uuid 是广告位
        if let u = cdnUUIDs.first {
            return "https://c.surrit.com/\(u)/1080p/video.m3u8"
        }
        _ = anyUUIDs
        return nil
    }

    /// 从一批文本里挑出**所有**可能的清单地址（按优先级排好，去重）。
    ///
    /// 132 真机日志（08:17:38）说明「只挑一条」是错的：
    /// ① 页面里第一个 surrit uuid 未必是这部片的（广告位、预载位也挂同一个 CDN）；
    /// ② 同一个 uuid 下 1080P 死了，720P 不一定死。
    /// 所以这里把能拼的都拼出来，交给 `alive()` 逐条实检，验通的那条才算数。
    static func pickAll(from texts: [String]) -> [String] {
        var urls: [String] = []
        var cdnUUIDs: [String] = []
        var anyUUIDs: [String] = []
        let urlRe = try? NSRegularExpression(pattern: "https?://[^\"'<>\\s]+?\\.m3u8[^\"'<>\\s]*")
        let cdnRe = try? NSRegularExpression(
            pattern: "c\\.surrit\\.com/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})")
        let uuidRe = try? NSRegularExpression(
            pattern: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
        for raw in texts {
            let t = raw.replacingOccurrences(of: "\\/", with: "/")
            let ns = t as NSString
            let all = NSRange(location: 0, length: ns.length)
            for m in urlRe?.matches(in: t, range: all) ?? [] {
                let v = ns.substring(with: m.range)
                if !urls.contains(v) { urls.append(v) }
            }
            for m in cdnRe?.matches(in: t, range: all) ?? [] {
                if m.numberOfRanges > 1 {
                    let v = ns.substring(with: m.range(at: 1))
                    if !cdnUUIDs.contains(v) { cdnUUIDs.append(v) }
                }
            }
            for m in uuidRe?.matches(in: t, range: all) ?? [] {
                let v = ns.substring(with: m.range)
                if !anyUUIDs.contains(v) { anyUUIDs.append(v) }
            }
        }
        func rank(_ u: String) -> Int {
            let l = u.lowercased()
            if l.contains("/2160p/") || l.contains("/4k/") { return 5 }
            if l.contains("/1080p/") { return 4 }
            if l.contains("/720p/") { return 3 }
            if l.contains("/480p/") || l.contains("/360p/") { return 1 }
            if l.contains("playlist.m3u8") || l.contains("master") { return 2 }
            return 0
        }
        var out: [String] = []
        // ① 页面里真写着的 m3u8，画质高的在前
        for u in urls.sorted(by: { rank($0) > rank($1) }) where !out.contains(u) { out.append(u) }
        // ② 每个 surrit uuid 按三档画质拼（先把所有 uuid 的 1080P 试完，再下 720P）
        for q in ["1080p", "720p", "480p"] {
            for id in cdnUUIDs {
                let v = "https://c.surrit.com/\(id)/\(q)/video.m3u8"
                if !out.contains(v) { out.append(v) }
            }
        }
        _ = anyUUIDs
        return out
    }
}

/// 用真浏览器内核把片源页跑起来，把播放器自己在用的那条清单地址抄出来。
/// 这样拿到的地址跟用户在 Safari 里点开看的是同一条，不用猜、也不用自己算签名。
@MainActor
final class MavProbe {
    private var web: WKWebView?
    private(set) var sawChallenge = false

    /// 从后台任务里造实例是安全的（真正的 WebKit 操作都在 MainActor 的 capture 里）
    nonisolated init() {}

    /// 兼容旧调用：只要一条
    func capture(page: String, timeout: Double = 14) async -> String? {
        await captures(page: page, timeout: timeout)?.first
    }

    /// 抄出**所有**候选（132）：一条死了还有下一条，不用再跑一遍十六秒的浏览器。
    func captures(page: String, timeout: Double = 14) async -> [String]? {
        guard let url = URL(string: page) else { return nil }
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 720), configuration: cfg)
        web.customUserAgent = MavResolve.ua
        self.web = web
        web.load(URLRequest(url: url))
        defer {
            web.stopLoading()
            web.loadHTMLString("", baseURL: nil)
            self.web = nil
        }

        let js = """
        (function(){
          var out = [];
          try {
            performance.getEntriesByType('resource').forEach(function(e){
              if (e && e.name && e.name.indexOf('m3u8') >= 0) out.push(e.name);
            });
          } catch (e) {}
          try {
            var v = document.querySelector('video');
            if (v) { if (v.currentSrc) out.push(v.currentSrc); if (v.src) out.push(v.src); }
            document.querySelectorAll('source').forEach(function(s){ if (s.src) out.push(s.src); });
          } catch (e) {}
          try {
            var html = document.documentElement ? (document.documentElement.innerHTML || '') : '';
            out.push(html);
          } catch (e) {}
          return JSON.stringify(out);
        })();
        """

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 700_000_000)
            let raw = await evaluate(js, in: web)
            if let raw {
                let cands = MavResolve.pickAll(from: decodeList(raw))
                if !cands.isEmpty {
                    await rememberCookies(from: web)
                    return cands
                }
            }
            if Task.isCancelled { return nil }
        }
        // 没抓到：看一眼是不是撞上人机校验，撞上了就别再拿别的域名连着撞
        let title = await evaluate("document.title || ''", in: web) ?? ""
        if title.contains("Just a moment") || title.contains("Attention Required")
            || title.contains("验证") || title.contains("blocked") {
            sawChallenge = true
        }
        return nil
    }

    private func decodeList(_ raw: String) -> [String] {
        guard let d = raw.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: d)) as? [String] else { return [raw] }
        return arr
    }

    /// CDN 那几个域发下来的 cookie 记下来：之后中继取清单/分片一并带上更稳
    private func rememberCookies(from web: WKWebView) async {
        let store = web.configuration.websiteDataStore.httpCookieStore
        let list: [HTTPCookie] = await withCheckedContinuation { cont in
            store.getAllCookies { cont.resume(returning: $0) }
        }
        let parts = list.filter { $0.domain.contains("surrit") }.map { "\($0.name)=\($0.value)" }
        if !parts.isEmpty {
            MavResolve.shared.setCDNCookie(parts.joined(separator: "; "))
        }
    }

    private func evaluate(_ js: String, in web: WKWebView) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            web.evaluateJavaScript(js) { value, _ in
                cont.resume(returning: value as? String)
            }
        }
    }
}
