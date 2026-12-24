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
    private static let ytPrefix = "yt|"

    private func baseFor(_ gw: String) -> String {
        gw.hasPrefix(Self.ytPrefix) ? AppConfig.gwYt : base
    }
    /// key 轮换比这快得多。以前存 90 分钟，等于把一份可能已经作废的地址当命根子用一整集；
    /// 现在 15 分钟重问，而且播不出来会主动丢掉（drop）立刻问当前 key。
    private let ttl: TimeInterval = 15 * 60
    private var cache: [String: (url: String, at: Date)] = [:]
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
        if let e = cache[gw], Date().timeIntervalSince(e.at) < ttl { return e.url }
        return nil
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
        lock.unlock()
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
        guard !b.isEmpty, let url = URL(string: b + id + "&s=" + String(s)) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        return await OneShotFetcher().run(req)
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
