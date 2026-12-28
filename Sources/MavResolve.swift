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
    static let hosts = ["https://missav.ws", "https://missav.ai", "https://missav.live"]

    /// 片单里 MissAV 条目的 id 就是 `mav_<slug>`，slug 直接能拼出片源页。
    static func slug(_ id: String) -> String? {
        guard id.hasPrefix("mav_") else { return nil }
        let s = String(id.dropFirst(4))
        return s.count > 2 ? s : nil
    }

    private var memo: [String: (url: String, at: Date)] = [:]
    private let lock = NSLock()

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

    /// 重新解析出一条现在能播的清单地址。
    func freshStream(slug: String) async -> String? {
        if let c = cached(slug) { return c }
        // ① 页面 HTML 里现成的
        for host in Self.hosts {
            if let u = await Self.quickCapture(page: "\(host)/cn/\(slug)") {
                remember(slug, u)
                Diag.shared.add("MissAV 重新解析 · 页面里现成地址 · \(slug)")
                return u
            }
        }
        // ② 真浏览器内核跑一遍
        let probe = MavProbe()
        for (i, host) in Self.hosts.enumerated() {
            if let u = await probe.capture(page: "\(host)/cn/\(slug)", timeout: i == 0 ? 14 : 8) {
                remember(slug, u)
                Diag.shared.add("MissAV 重新解析 · 真浏览器取到 · \(slug)")
                return u
            }
            if await probe.sawChallenge {
                Diag.shared.add("MissAV 重新解析 · 撞上人机校验页（\(host)）· \(slug)")
                break
            }
        }
        return nil
    }

    /// 片源页 HTML 里直接写着的清单地址（含 uuid 拼装）。
    static func quickCapture(page: String) async -> String? {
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
        return pick(from: [text])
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
}

/// 用真浏览器内核把片源页跑起来，把播放器自己在用的那条清单地址抄出来。
/// 这样拿到的地址跟用户在 Safari 里点开看的是同一条，不用猜、也不用自己算签名。
@MainActor
final class MavProbe {
    private var web: WKWebView?
    private(set) var sawChallenge = false

    /// 从后台任务里造实例是安全的（真正的 WebKit 操作都在 MainActor 的 capture 里）
    nonisolated init() {}

    func capture(page: String, timeout: Double = 14) async -> String? {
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
            if let raw, let best = MavResolve.pick(from: decodeList(raw)) {
                await rememberCookies(from: web)
                return best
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
