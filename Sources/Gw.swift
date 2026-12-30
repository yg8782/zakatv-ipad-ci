import Foundation

/// 网关：台湾台 gw="3|N"、成人线 gw="11|N"。
///
/// 为什么非要有这一层：这两条线的 stream key 是轮换的，清单里写死的地址过一阵就 404 了。
/// 起播前问一次网关，拿到的是**此刻有效**的那条。同一台反复问是稳定的，所以缓存 90 分钟。
final class GwResolver {

    static let shared = GwResolver()

    /// 网关入口（随包兜底一份，运行时可从站点刷新）
    private var base: String { AppConfig.gwBase }

    /// YouTube 那条线走另一个网关：清单里写成 `yt|...` 前缀。
    /// 它返回的不是一条固定地址，而是「此刻正在播的那场」的临时直链。
    ///
    /// 2026-12-24 真机日志：清单里明明写着 `yt|` 前缀，App 却拼出老网关
    /// `43.143.112.172/fytv/live.php?id=yt_tvbs%22&fields=base`（那个站早已 404），
    /// 12 台全黑。只认一个 `yt|` 前缀太脆 —— 前缀少一个字符就把整批打回老网关。
    /// 所以现在按「key 本身是不是 YouTube 台」判：yt| / yt_ / yt- 都算，
    /// 只要判成 YouTube，就绝不再往老的 live.php 上拼。
    private static let ytPrefix = "yt|"

    static func isYouTube(_ gw: String) -> Bool {
        if gw.hasPrefix(ytPrefix) { return true }
        var g = gw
        if let bar = g.firstIndex(of: "|") { g = String(g[..<bar]) }
        return g.hasPrefix("yt_") || g.hasPrefix("yt-") || g == "yt"
    }

    private func baseFor(_ gw: String) -> String {
        Self.isYouTube(gw) ? AppConfig.gwYt : base
    }

    /// 解析接口**本身**的地址（YouTube 那条解析库的 JSON 查询地址）。
    ///
    /// 它回的是 `{"items":[{"base":"https://manifest.googlevideo.com/..."}]}`，不是媒体流。
    /// 2026-12-24 真机日志里这个地址被当成播放地址起播过两次：
    /// 「起播 https://…/api/collections/yt_chan/records?filter=key=…&s=3」→ 播十秒后
    /// `Failed to recognize file format` 断流，中视新闻更是在这条上白等 5 秒才跳下一条。
    ///
    /// 源头是「已验证线路」表里存过它（上一版确实拿它起播成功过一次，因为中继把
    /// 非清单响应 302 回了原地址，内核跟着去拉 JSON）。三层都要挡：候选、缓存、中继。
    ///
    /// 只挡 YouTube 解析库这一类：台湾线那条 `live.php?...&id=` 是设计上的长线兜底，
    /// 由网关自己 302 到当前有效 key，是**能用**的，别一起打死。
    static func isGatewayEndpoint(_ url: String) -> Bool {
        guard !url.isEmpty else { return false }
        let u = url.lowercased()
        if u.contains("/api/collections/yt_chan") { return true }
        if u.contains("fields=base") && u.contains("filter=key") { return true }
        let b = AppConfig.gwYt.lowercased()
        if !b.isEmpty, u.hasPrefix(b) { return true }
        return false
    }
    /// key 轮换比这快得多。以前存 90 分钟，等于把一份可能已经作废的地址当命根子用一整集；
    /// 现在 15 分钟重问，而且播不出来会主动丢掉（drop）立刻问当前 key。
    private let ttl: TimeInterval = 15 * 60
    private var cache: [String: (url: String, at: Date)] = [:]
    /// 最近一次判过「这条直链不是收尾清单」的时刻（同一个网关号 5 分钟内不重复判）
    private var playableAt: [String: Date] = [:]
    private var inflight: [String: Task<String?, Never>] = [:]
    private let lock = NSLock()

    static func split(_ gw: String) -> (s: Int, id: String) {
        var g = gw
        if g.hasPrefix(ytPrefix) { g = String(g.dropFirst(ytPrefix.count)) }
        let parts = g.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 { return (Int(parts[0]) ?? 3, String(parts[1])) }
        return (3, g)
    }

    func cached(_ gw: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let e = cache[gw], Date().timeIntervalSince(e.at) < ttl {
            // 光看「问了多久」不够：解析库里那条自己也可能已经到期（服务端那一轮没刷成功）。
            // 离到期不足 5 分钟的当没有，让下面重新问一次，别拿它去撞首帧。
            if let left = Self.linkRemaining(e.url), left < 300 {
                cache[gw] = nil
                return nil
            }
            return e.url
        }
        return nil
    }

    /// 缓存里的那条直链放久了就丢掉，点开时现问一次（1.10.70 / 121）。
    ///
    /// 120 日志：东森新闻拿「预签」留下的那条起播，4.5 秒没出画面被跳，
    /// 丢掉重签（现问）后 1.2 秒就出画面了。这种「看着还有 5 小时、其实已经不通」的旧链，
    /// 点开前先扔了，省得白等一截再跳。
    func dropStale(_ gw: String, maxAge: TimeInterval = 300) {
        lock.lock()
        if let e = cache[gw], Date().timeIntervalSince(e.at) > maxAge {
            cache[gw] = nil
        }
        lock.unlock()
    }

    /// googlevideo 直链里的 `/expire/<unix 秒>`：过了这个点再拉必然 403/404。
    /// 只认这个明确字段；面板 token、社区 HLS 的 query 一律不判，免得误伤正常源。
    static func linkRemaining(_ url: String) -> TimeInterval? {
        guard let r = url.range(of: "/expire/") else { return nil }
        let digits = url[r.upperBound...].prefix(while: { $0.isNumber })
        guard let ts = Double(digits), ts > 1_600_000_000 else { return nil }
        return ts - Date().timeIntervalSince1970
    }

    /// 解析（带缓存 + 合并并发请求）。返回当前有效直链。
    func resolve(_ gw: String) async -> String? {
        if let c = cached(gw) { return c }

        lock.lock()
        if let t = inflight[gw] {
            lock.unlock()
            return await t.value
        }
        let task = Task<String?, Never> { [weak self] in
            guard let self else { return nil }
            for _ in 0..<2 {
                if let u = await self.ask(gw) { return u }
            }
            return nil
        }
        inflight[gw] = task
        lock.unlock()

        let r = await task.value

        lock.lock()
        inflight[gw] = nil
        if let r, !r.isEmpty { cache[gw] = (r, Date()) }
        lock.unlock()
        return r
    }

    /// 签一条**此刻真能播**的直链。
    ///
    /// 为什么不能直接信缓存/接口给的那条：清单里写死的直链、以及服务端还没来得及刷的
    /// 那一条，都可能是一份 `#EXT-X-ENDLIST` 的**收尾清单**——探活 200、首帧也出，
    /// 播完那几片就定住，用户看到的是「播十秒停住 / 停在最后一帧」。
    /// 用户自检（1.10.23）里 TVBS新闻 / 台视新闻 / TVBS选新闻 三台就是这个。
    ///
    /// 处理：判到收尾清单就 `drop` 丢掉旧地址、现签一次；重签出来还是收尾清单，
    /// 才说明这场直播确实播完了（交给上层提示换台，不空等）。
    /// 同一个网关号 5 分钟内只判一次（判过是好的就不再为它多花一趟网络）。
    func resolvePlayable(_ gw: String, seconds: Double = 4) async -> String? {
        guard var u = await resolveWithin(gw, seconds: seconds) else { return nil }
        lock.lock()
        let checkedAt = playableAt[gw]
        let cachedNow = cache[gw]?.url
        lock.unlock()
        if let t = checkedAt, Date().timeIntervalSince(t) < 300, cachedNow == u { return u }

        if await HeadProbe.endedPlaylist(u) {
            let short = Self.keyOf(gw) ?? gw
            drop(gw)
            if let fresh = await resolveWithin(gw, seconds: seconds), fresh != u {
                u = fresh
                Diag.shared.add("解析 \(short) · 旧直链是收尾清单（这场已播完），已重签一次")
            } else {
                Diag.shared.add("解析 \(short) · 重签后仍是收尾清单（这场直播确实播完了）")
            }
        }
        lock.lock(); playableAt[gw] = Date(); lock.unlock()
        return u
    }

    /// 网关长线：不带具体 key 的入口，播放时由网关自己 302 到此刻有效的那条。
    /// 清单里那条直链的 key 轮换掉以后，这条还能把台救回来（最后兜底）。
    func longLine(_ gw: String) -> String? {
        let b = baseFor(gw)
        guard !b.isEmpty else { return nil }
        let (s, id) = Self.split(gw)
        return b + id + "&s=" + String(s)
    }

    /// 丢掉这台记着的地址。播不出来时必须调：否则下一次起播还是拿同一条死地址，
    /// 重试几次都一模一样 —— 成人台每台只有这一个入口，key 一换就整台黑。
    func drop(_ gw: String) {
        lock.lock()
        cache[gw] = nil
        playableAt[gw] = nil
        lock.unlock()
    }

    /// 进区时一次性把整批 YouTube 直链签回来。
    ///
    /// 逐台点开各问一次，每次 0.4~1.0 秒；服务端的批量接口一次就回全部
    /// （实测 12 台 0.78 秒 / 16.9KB）。进区先签一遍，之后点哪台都是缓存命中，
    /// 起播路径上不再有「等一次解析」这一环 —— 这是「秒切」的第一步。
    func warm(_ gws: [String]) {
        var need: [String] = []
        for gw in gws where Self.isYouTube(gw) && !gw.isEmpty {
            if cached(gw) == nil { need.append(gw) }
        }
        guard !need.isEmpty, let url = Self.bulkURL() else { return }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self, let data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let items = obj["items"] as? [[String: Any]] else { return }
            var byKey: [String: String] = [:]
            for it in items {
                guard let k = it["key"] as? String, let b = it["base"] as? String,
                      !k.isEmpty, b.hasPrefix("http") else { continue }
                byKey[k] = b
            }
            guard !byKey.isEmpty else { return }

            var hit = 0
            self.lock.lock()
            for gw in need {
                guard let k = Self.keyOf(gw), let b = byKey[k] else { continue }
                // 快过期的不要：拿它起播只会先黑一段再重新签
                if let left = Self.linkRemaining(b), left < 300 { continue }
                self.cache[gw] = (b, Date())
                hit += 1
            }
            self.lock.unlock()

            if hit > 0 {
                Diag.shared.addThrottled("预签 YouTube \(hit) 台 · 点开即用",
                                         key: "ytwarm", seconds: 60)
            }
        }.resume()
    }

    /// `yt|yt_tvbs%22&fields=base` → `yt_tvbs`（批量接口里的 key）
    static func keyOf(_ gw: String) -> String? {
        var g = gw
        if let i = g.range(of: "yt|") { g = String(g[i.upperBound...]) }
        if let r = g.range(of: "%22") { g = String(g[..<r.lowerBound]) }
        if let a = g.firstIndex(of: "&") { g = String(g[..<a]) }
        g = g.trimmingCharacters(in: .whitespaces)
        return g.isEmpty ? nil : g
    }

    /// 批量入口：把单条查询的 `?filter=key=%22` 换成 `?perPage=50&fields=key,base`。
    static func bulkURL() -> URL? {
        let b = AppConfig.gwYt
        guard !b.isEmpty, let q = b.firstIndex(of: "?") else { return nil }
        let head = String(b[..<q])
        guard head.contains("yt_chan") else { return nil }
        return URL(string: head + "?perPage=100&fields=key,base")
    }

    /// 最多等 seconds 秒的解析：切换台时不为了网关把用户挂在「正在找线路」上。
    func resolveWithin(_ gw: String, seconds: Double) async -> String? {
        if let c = cached(gw) { return c }
        return await withTaskGroup(of: String?.self) { grp in
            grp.addTask { await self.resolve(gw) }
            grp.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await grp.next() ?? nil
            grp.cancelAll()
            return first
        }
    }

    private func ask(_ gw: String) async -> String? {
        let (s, id) = Self.split(gw)
        let b = baseFor(gw)
        // YouTube 那条：**必须带一个每次都不同的参数**。
        // 2026-12-30 实测过这件事的代价：签约服务停摆后，接口本身还在回，
        // 但回的是几天前那一份（中间任何一层缓存都会这样）。
        // 光带 `Cache-Control: no-cache` 不够——有的中间层照样把旧 JSON 端回来，
        // 于是 App 一遍遍拿到已经过期的直链，日志里就只有「解析不通」，看不出是「源在刷新」。
        let bust = Self.isYouTube(gw) ? "&_=" + String(Int(Date().timeIntervalSince1970)) : ""
        guard !b.isEmpty, let url = URL(string: b + id + "&s=" + String(s) + bust) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let got = await OneShotFetcher().run(req)
        let short = id.components(separatedBy: "%").first ?? id
        if let u = got {
            if let left = Self.linkRemaining(u) {
                // 让日志自己说清楚：这条还能用多久。23 点以后再点开，这里应该显示
                // 「剩 3xx 分钟」而不是 0 —— 显示 0 才说明服务端那一轮没刷成功。
                Diag.shared.addThrottled("解析 \(short) · 直链剩 \(max(0, Int(left / 60))) 分钟",
                                         key: gw, seconds: 60)
                if left < 60 { return nil }
            }
            return u
        }
        // 解析不通就说清楚是哪一环：网关入口回不出地址，跟「流本身播不了」是两回事。
        // YouTube 那批还要再多一句：「源那边这轮还没刷出新直链」和「这台真的没在播」
        // 对用户是两回事 —— 前者过一会儿再点就能看，后者换台。
        if Self.isYouTube(gw) {
            Diag.shared.addThrottled("解析 · \(short) · 源还在刷新，这轮没有新直链（过一会儿再点）",
                                     key: "gwfail_" + gw, seconds: 120)
        } else {
            Diag.shared.addThrottled("解析不通 · \(short) · \(URL(string: b)?.host ?? "网关")",
                                     key: "gwfail_" + gw, seconds: 120)
        }
        return nil
    }
}

/// 只跟着看 302 的 Location / 正文里那条地址，绝不把流下载下来。
final class OneShotFetcher: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {

    private var session: URLSession?
    private var continuation: CheckedContinuation<String?, Never>?
    private var location: String?
    private var body = Data()
    private var done = false

    func run(_ req: URLRequest) async -> String? {
        await withCheckedContinuation { cont in
            self.continuation = cont
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 6
            cfg.timeoutIntervalForResource = 8
            cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
            self.session = s
            s.dataTask(with: req).resume()
        }
    }

    private func finish(_ v: String?) {
        guard !done else { return }
        done = true
        session?.invalidateAndCancel()
        session = nil
        let c = continuation
        continuation = nil
        c?.resume(returning: v)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if let l = request.url?.absoluteString { location = l }
        completionHandler(nil)
        finish(location)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        body.append(data)
        if let u = Self.extract(body), !u.isEmpty {
            dataTask.cancel()
            finish(u)
        } else if body.count > 4096 {
            dataTask.cancel()
            finish(nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let l = location { finish(l); return }
        finish(Self.extract(body))
    }

    static func extract(_ d: Data) -> String? {
        guard let t = String(data: d, encoding: .utf8) else { return nil }
        guard let r = t.range(of: "http") else { return nil }
        var s = String(t[r.lowerBound...])
        if let stop = s.firstIndex(where: { $0 == "\n" || $0 == "\r" || $0 == " " || $0 == "\"" || $0 == "\t" }) {
            s = String(s[..<stop])
        }
        guard s.contains(".flv") || s.contains(".m3u8") || s.contains(".ts") else { return nil }
        return s
    }
}
