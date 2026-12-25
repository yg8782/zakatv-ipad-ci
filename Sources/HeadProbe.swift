import Foundation

/// 一条源此刻的判定结果。
///
/// 为什么非得分三态：以前只有「活 / 死」，探活 1.4 秒没数据就往「死」里算。
/// 实测成人线首字节 1.6~6.6 秒（24/32 台其实能播），这一刀下去大半台直接被判死，
/// 还被拉黑 25 分钟 —— 用户看到的就是「点了半天一个台都不出来」。
/// 现在只有明确连不上、明确非 2xx、明确回 HTML 才算死；慢只是慢，记「不确定」，不拉黑。
enum Verdict {
    case alive
    case dead
    case unknown
}

/// 探活：只取 1 字节，看有没有真数据回来。
/// 预览/预热就是靠它把「这一刻哪条线路真能出数据」挑出来，点开就不用再试错。
final class HeadProbe {

    static let shared = HeadProbe()

    /// 一次探活的结果：能不能出数据 + 如果是 HLS 清单，里面有几片。
    ///
    /// **为什么要把片数带出来**：实测 CCTV-1 那条源清单只有 301 字节 / 3 片，
    /// 播十秒就整段过期，内核跳过旧片后时间戳从 9.98 直接跳到 19.99
    /// （日志 `Reset playback due to audio timestamp reset` + `Audio/Video desynchronisation`），
    /// 表现就是一顿一顿、声音对不上。这不是解码参数能治的，是这条源给不出连续窗口。
    /// 数片数不额外发请求 —— 清单本身只有几百字节，探活这一下顺手就数了。
    struct Scan {
        var verdict: Verdict
        /// nil = 不是 HLS 媒体清单（裸流 / flv / ts / 直链 / 多码率主清单）
        var segments: Int?
        /// 这份媒体清单覆盖的总时长（秒）。片数×段长才是播放器真正能用的窗口。
        var window: Double?
        /// 多码率主清单：里面只有分支，没有片，谈不上薄厚
        var isMaster: Bool = false
        /// 清单里最后一个直播时间点（EXT-X-PROGRAM-DATE-TIME + 段长）离「现在」差多少秒。
        /// 节点活着、清单也在回，但窗口停在几分钟前 —— 播起来就是同一段反复重播。
        var liveLag: Double? = nil

        /// 点播/已收尾清单：带 `#EXT-X-ENDLIST` 或 `#EXT-X-PLAYLIST-TYPE:VOD`。
        ///
        /// 这类源最坑人：探活是 200、片数也够、首帧也能出画面 —— 播完清单里那几片就到头，
        /// 内核停在最后一帧干等（或原地重播同一段），观感就是「播十秒卡住 / 反复播同一画面」。
        /// 一条源要白等一整个首帧预算再播十几秒才暴露，6 条候选串起来正好是用户说的「切台等两分钟」。
        /// 所以必须在起播前就认出来，不让它进播放队列。
        var isEnded: Bool = false

        /// 清单里第一个分片的**绝对地址**。
        ///
        /// 为什么要把这个带出来：有一类源「清单能拉到、分片在另一个域名上」——
        /// 北方广电官方那套就是，清单在 120.76.248.139，分片在 httplive.slave.bfgd.com.cn。
        /// 以前探活只验清单（200 就判活），起播后播放器去拉分片拉不到 → 黑屏干等一整轮
        /// 才换源。用户说的「辽宁广电那个源点不到、点了就黑」就是这一段。
        /// 现在只要分片换了域名，就顺手验一下分片，验不过的不往第一位放。
        var firstSegment: String? = nil

        /// 这一次探活拿到的 HTTP 状态码（连接层失败 / 超时是 nil）。
        /// 用来区分「源站回 403/509 = 明确在限流」和「慢/抖」——
        /// 前者必须退避（再打就把用户 IP 一起封进去），后者可以重试。
        var status: Int? = nil

        /// 落后一分多钟 = 这个节点这会儿不给新内容，换别的源
        var isStale: Bool {
            guard let l = liveLag else { return false }
            return l > 60
        }

        /// 薄 = 窗口撑不到 6 秒（播放器刷一次列表就整段过期），或只有 1 片。
        /// 主清单永远不算薄 —— 上一版把 master.m3u8 数成 0 片就会把它误排到最后。
        var isThin: Bool {
            if isMaster { return false }
            guard let w = window else { return false }
            return w < 6 || (segments ?? 0) < 2
        }
    }

    func alive(_ urlString: String, timeout: Double = 2.2) async -> Bool {
        await judge(urlString, timeout: timeout) == .alive
    }

    func judge(_ urlString: String, timeout: Double = 4.0, gateWait: Double = 1.2) async -> Verdict {
        await scan(urlString, timeout: timeout, gateWait: gateWait).verdict
    }

    /// 起播前并行探活用这个：一次请求同时回答「这一刻有没有数据」和「清单够不够厚」
    ///
    /// `gateWait`：同一台机器正被别的探活占用时最多排队多久。见 `Net.HostGate`。
    func scan(_ urlString: String, timeout: Double = 4.0, gateWait: Double = 1.2) async -> Scan {
        guard let url = URL(string: urlString) else {
            return Scan(verdict: .dead, segments: nil)
        }
        // 同一台机器串行：那台辽宁组播代理一台机器上挂 31 条源，
        // 进区预热并发打过去会把彼此挤成「超时」，串行重测又全是活的。
        let key = Net.hostKey(urlString)
        // 这台机器刚回过 403/509（在限流）：冷却期里一次都不打。
        // 再打一次 = 把封禁续期，用户那边整区黑着好几分钟。
        if await Net.HostGate.shared.penalized(key) {
            return Scan(verdict: .unknown, segments: nil)
        }
        let owned = await Net.HostGate.shared.acquire(key, maxWait: gateWait)
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        // 以前带 Range: bytes=0-1 去探。实测有一批源站对 Range 请求直接回 416 / 空 body，
        // 被判成「明确不通」——日志里成片「探活判定这条明确不通」，底下那条源其实拉得动。
        // 现在按普通 GET 要第一包，拿到数据就断，代价只有几十 KB。
        req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        let out = await One(url: req, timeout: timeout, countSegments: true).start()
        if owned { await Net.HostGate.shared.release(key) }

        // 源站明确在限流 → 记一笔冷却，本轮后面的探测（预热/起播）全都绕开这台机器
        // 只有「不是我们自己挤的」403/509 才进冷却。
        // 407 = 面板嫌我们并发超限（Xtream 的口径），账上有连接在飞就是自撞 ——
        // 这两种都不该把这台机器静音两分钟（一静音整区就黑，用户看到的是「刚才还能看的台突然没了」）。
        let selfClash = Net.HostConn.shared.selfClash(key) || Net.HostConn.shared.liveCount(key) > 0
        if let code = out.status, code == 403 || code == 509, !selfClash {
            await Net.HostGate.shared.penalize(key, base: 120)
            Diag.shared.addThrottled("源站在限流（\(code)）· \(key) · 暂停探测，先靠已验过的线路播",
                                     key: "probe.penalty.\(key)", seconds: 120)
        }

        // 分片换到别的域名时，顺手验一下分片能不能拉到。
        // 北方广电那套（清单 120.76.248.139 / 分片 httplive.slave.bfgd.com.cn）就是这类：
        // 只验清单会判「活」，起播后播放器去拉分片拉不到，用户看到的是黑屏干等一轮。
        // 验不过只降级成「不确定」（排后面），不判死、不拉黑 —— 分片慢不等于没有。
        if out.verdict == .alive, let fs = out.firstSegment, let su = URL(string: fs),
           let sh = su.host, sh != URL(string: urlString)?.host {
            let ok = await Self.probeFirstByte(su, timeout: 1.0)
            if !ok {
                var r = out
                r.verdict = .unknown
                return r
            }
        }
        return out
    }

    /// 清单里最后一片的绝对地址（探「分片到底拉不拉得到」用）。
    ///
    /// 取尾不取头：有一类源站只保留最新几片，清单却仍列满 30 片
    /// （大立电视台 2026-12-24 实测：头一片 404，尾部 8 片全 200 / 4.7MB）。
    /// 拿头一片去验，好源会被判成「拉不到」直接沉底。
    private static func firstSegmentURL(in s: String, base: URL?) -> String? {
        var last: String? = nil
        for raw in s.split(separator: "\n") {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { continue }
            if let b = base, let u = URL(string: t, relativeTo: b) {
                last = u.absoluteURL.absoluteString
                continue
            }
            // 分片名带中文（`辽宁都市-1694.ts`）时老解析器给 nil，这里补编码再解一次；
            // 否则地址拿不到，"清单能拉、分片不通"那类源就少了一道验证。
            if let b = base, let u = URL(string: encodedLoose(t), relativeTo: b) {
                last = u.absoluteURL.absoluteString
                continue
            }
            last = t
        }
        return last
    }

    /// 已编码的 %XX 保持原样，只把非 ASCII / 空格编掉
    private static func encodedLoose(_ s: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.insert(charactersIn: "?&=:+")
        if s.range(of: "%[0-9A-Fa-f]{2}", options: .regularExpression) != nil {
            var out = ""
            for ch in s {
                if let a = ch.unicodeScalars.first, a.isASCII {
                    out.append(ch)
                } else {
                    out += String(ch).addingPercentEncoding(withAllowedCharacters: allowed) ?? String(ch)
                }
            }
            return out.replacingOccurrences(of: " ", with: "%20")
        }
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// 只取第一个字节，判断分片这条链路通不通
    private static func probeFirstByte(_ u: URL, timeout: Double) async -> Bool {
        var r = URLRequest(url: u)
        r.timeoutInterval = timeout
        r.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 0.5
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.zakaRoute(for: u)
        let s = URLSession(configuration: cfg)
        defer { s.finishTasksAndInvalidate() }
        guard let (stream, resp) = try? await s.bytes(for: r) else { return false }
        if let h = resp as? HTTPURLResponse, !(200...299).contains(h.statusCode) { return false }
        do {
            for try await _ in stream { return true }
        } catch { return false }
        return false
    }

    /// 这条直链此刻给的清单是不是「已经收尾」的（`ENDLIST` / `VOD`）。
    ///
    /// 只给 googlevideo 这类「直链过期后还能拉到一份收尾清单」的源用：
    /// 探活是 200、首帧也能出、播完那几片就定住 —— 用户自检里
    /// TVBS新闻 / 台视新闻 / TVBS选新闻 三台就是这个现象。
    /// 判定它才有机会「丢掉这条、重签一次」，而不是拿一条已经播完的直链去起播。
    /// 开销很小：清单几 KB，2 秒预算，走隧道。
    static func endedPlaylist(_ urlString: String, timeout: Double = 2.0) async -> Bool {
        guard let u = URL(string: urlString) else { return false }
        var r = URLRequest(url: u)
        r.timeoutInterval = timeout
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 0.5
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 1
        cfg.zakaRoute(for: u)
        let s = URLSession(configuration: cfg)
        defer { s.finishTasksAndInvalidate() }
        guard let (bytes, resp) = try? await s.bytes(for: r) else { return false }
        if let h = resp as? HTTPURLResponse, !(200...299).contains(h.statusCode) { return false }
        var data = Data()
        do {
            for try await b in bytes {
                data.append(b)
                if data.count >= 8 * 1024 { break }
            }
        } catch { /* 读到一半断也拿已读的判断 */ }
        guard let text = String(data: data, encoding: .utf8) else { return false }
        if text.contains("#EXT-X-ENDLIST") { return true }
        if text.contains("#EXT-X-PLAYLIST-TYPE:VOD") { return true }
        return false
    }

    /// 量这条源这一刻真能拉多快（KB/s）。
    ///
    /// 为什么要量：同一台常有 1080p 高码率和低码率两条都「连得上」，
    /// 联通/移动的 CDN 差一条就差好几倍速度。只看连不连得上会挑中一条跑不动的，
    /// 播起来就是「缓冲几秒、卡一下、又倒回同一段」。挑源必须按真实速度排。
    /// 代价很小：只拉清单里倒数第二片的前 120KB、最多 1.2 秒，几条并行跑。
    func speed(_ urlString: String, cap: Double = 1.2, bytes: Int = 120_000) async -> Double? {
        guard let base = URL(string: urlString) else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.5
        cfg.timeoutIntervalForResource = 4.0
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.zakaRoute(for: base)
        let s = URLSession(configuration: cfg)
        defer { s.finishTasksAndInvalidate() }

        var mreq = URLRequest(url: base)
        mreq.timeoutInterval = 2.5
        mreq.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        guard let (pl, _) = try? await s.data(for: mreq), pl.count > 40, pl.count < 400_000 else { return nil }
        let text = String(decoding: pl, as: UTF8.self)
        guard text.hasPrefix("#EXTM3U"), !text.contains("#EXT-X-STREAM-INF") else { return nil }

        var segs: [String] = []
        for raw in text.split(separator: "\n") {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { continue }
            segs.append(t)
        }
        guard !segs.isEmpty else { return nil }
        // 倒数第二片：最后一片常常还没写完，量它会得到一个假的低速度
        let pick = segs.count >= 2 ? segs[segs.count - 2] : segs[segs.count - 1]
        guard let segURL = URL(string: pick, relativeTo: base) else { return nil }

        var req = URLRequest(url: segURL)
        req.timeoutInterval = cap + 1.5
        req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        let t0 = Date()
        guard let (stream, _) = try? await s.bytes(for: req) else { return nil }
        var got = 0
        do {
            for try await b in stream {
                got += 1
                if got >= bytes { break }
                if got % 4096 == 0, Date().timeIntervalSince(t0) >= cap { break }
            }
        } catch {
            // 断了就按已经吃到的算：这里只求速度量级，不追求完整下载
        }
        let dt = max(0.08, Date().timeIntervalSince(t0))
        guard got > 4000 else { return nil }
        return Double(got) / 1024.0 / dt
    }

    private final class One: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
        private let req: URLRequest
        private let timeout: Double
        private let countSegments: Bool
        private var session: URLSession?
        private var cont: CheckedContinuation<Scan, Never>?
        private var done = false
        private let lock = NSLock()
        /// 只对清单累积；非清单第一包就收工
        private var text = ""
        private var isPlaylist: Bool?
        private var seg = 0
        private var winAcc = 0.0
        private var sawMaster = false
        /// 看到的 HTTP 状态码（403/509 要用来退避）
        private var httpStatus: Int?

        init(url: URLRequest, timeout: Double, countSegments: Bool = false) {
            self.req = url
            self.timeout = timeout
            self.countSegments = countSegments
        }

        func start() async -> Scan {
            await withCheckedContinuation { c in
                self.cont = c
                let cfg = URLSessionConfiguration.ephemeral
                cfg.timeoutIntervalForRequest = timeout
                cfg.timeoutIntervalForResource = timeout
                cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                cfg.zakaRoute(for: self.req.url)
                let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
                self.session = s
                s.dataTask(with: self.req).resume()
                // 到点还没回话 = 只是慢，不是死
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout + 0.2) { [weak self] in
                    self?.finish(.unknown)
                }
            }
        }

        private func finish(_ v: Verdict, segments: Int? = nil) {
            lock.lock()
            if done {
                lock.unlock()
                return
            }
            done = true
            let c = cont
            cont = nil
            // 主清单（只有 #EXT-X-STREAM-INF）不带片也不带窗口，别拿 0 片去判薄
            let usable = isPlaylist == true && !sawMaster
            let segs = segments ?? (usable ? seg : nil)
            let win = usable ? winAcc : nil
            let master = sawMaster
            let lag = usable ? Self.liveLagSeconds(in: text) : nil
            let ended = usable ? Self.isEndedPlaylist(text) : false
            let firstSeg = usable ? HeadProbe.firstSegmentURL(in: text, base: req.url) : nil
            let code = httpStatus
            lock.unlock()
            session?.invalidateAndCancel()
            session = nil
            c?.resume(returning: Scan(verdict: v, segments: segs, window: win,
                                      isMaster: master, liveLag: lag, isEnded: ended,
                                      firstSegment: firstSeg, status: code))
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(.dead)
                return
            }
            lock.lock()
            httpStatus = http.statusCode
            lock.unlock()
            // **403 / 407 / 509 不判死（2026-12-25）**：这三个码在 Xtream 面板上有一半是
            // 「你自己把连接槽位占满了」——实测 629205 第一次 407 / 0 字节，4 秒后同 URL 200。
            // 探活把它判死，播放就会跳过一条其实能播的源，用户看到的是「明明有画面却被换走」。
            // 交给上层：状态码带着走，由中继/起播去退避重试，探活只说「不确定」。
            if (200...299).contains(http.statusCode) {
                completionHandler(.allow)
            } else if http.statusCode == 403 || http.statusCode == 407 || http.statusCode == 509 {
                completionHandler(.cancel)
                finish(.unknown)
            } else if http.statusCode == 416 {
                // Range 相关的状态码，说明不了这条流死没死
                completionHandler(.cancel)
                finish(.unknown)
            } else if (300...399).contains(http.statusCode) {
                // 网关入口就是 302。以前这里一刀判死 —— 成人区每台只有这一个入口，
                // 预热一判死，起播时候选列表直接是空的（日志里「没有可用地址」就是这么来的）。
                // 重定向目标是「此刻有效」的地址，会轮换，探活这一下说明不了任何事：记不确定。
                completionHandler(.cancel)
                finish(.unknown)
            } else {
                completionHandler(.cancel)
                finish(.dead)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty else { return }
            // 有的源用 200 回一个错误页，头一段是 HTML 就当没流
            if let head = String(data: data.prefix(16), encoding: .utf8),
               head.contains("<!DOC") || head.contains("<html") || head.contains("<HTML") {
                dataTask.cancel()
                finish(.dead)
                return
            }
            guard countSegments else {
                dataTask.cancel()
                finish(.alive)
                return
            }

            var decided: (Verdict, Int?)?

            lock.lock()
            if isPlaylist == nil {
                text += String(decoding: data, as: UTF8.self)
                if text.count >= 7 {
                    isPlaylist = text.hasPrefix("#EXTM3U")
                    if isPlaylist == false { decided = (.alive, nil) }
                }
            } else if isPlaylist == true {
                text += String(decoding: data, as: UTF8.self)
                // 多码率主清单里只有 #EXT-X-STREAM-INF 分支，本来就没有片。
                // 以前会把这种清单数成「0 片」→ 当薄清单排到最后，等于把好源自己埋了。
                if text.contains("#EXT-X-STREAM-INF") {
                    sawMaster = true
                    decided = (.alive, nil)
                } else {
                    seg = Self.countSegments(in: text)
                    winAcc = Self.windowSeconds(in: text)
                    // 已经能确定它是「厚直播清单」就不必读完整份（窗口 90 秒以上、或 20 片以上）。
                    // 阈值为什么定这么高：`#EXT-X-ENDLIST` 写在清单**末尾**，一看到 6 片就收工
                    // 会漏判点播清单 —— 那种源探活看着完美，播几十秒照样停在那儿。
                    // 清单本身只有几十 KB，读完整份的代价远小于放一条残源进去。
                    if seg >= 20 || winAcc >= 90 { decided = (.alive, seg) }
                    else if text.utf8.count > 256 * 1024 { decided = (.alive, seg) }
                }
            } else {
                decided = (.alive, nil)
            }
            lock.unlock()

            if let d = decided {
                dataTask.cancel()
                finish(d.0, segments: d.1)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if error == nil {
                // 正常读完。清单能读全，这条源这一刻就是活的（薄清单也算活，只是记下来排后）
                lock.lock()
                let pl = isPlaylist
                lock.unlock()
                finish(pl == true ? .alive : .unknown)
                return
            }
            guard let error = error as? URLError else {
                finish(.unknown)
                return
            }
            switch error.code {
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .unsupportedURL, .badURL, .httpTooManyRedirects,
                 .redirectToNonExistentLocation, .userAuthenticationRequired:
                finish(.dead)
            case .appTransportSecurityRequiresSecureConnection, .secureConnectionFailed:
                // **这两个不是源死了，是我们自己这边没谈成。**
                // ATS 策略拦明文（plist 配错时整批域名源全军覆没）、TLS 协商失败
                // （证书名对不上 / CDN 前置），源站本身可能完全正常。
                // 以前把它们判成 dead，后果是：2k.tstvs.com 在探活阶段就被踢出候选，
                // 欧美区每台只剩下 31.43.191.125 / 88.212.7.11 那两台限频源 → 整片全黑。
                // 用户日志里 Playboy「探 2 条 → 1 条不通直接跳 / 1 条候选线路」就是这个。
                // 改成「不确定」：不判死、排到后面，起播时真去拉一次再定。
                finish(.unknown)
            case .timedOut, .networkConnectionLost, .notConnectedToInternet:
                // 这三样都可能只是这一下慢/网络抖，别当死源
                finish(.unknown)
            default:
                finish(.unknown)
            }
        }

        /// 这份媒体清单是不是「已经收尾的点播清单」。
        ///
        /// 判据只有两样，都是 HLS 规范里的硬标记：
        ///  · `#EXT-X-ENDLIST` —— 清单结束，后面不会再有新片（直播流不会写这个）
        ///  · `#EXT-X-PLAYLIST-TYPE:VOD` —— 点播清单
        ///
        /// 实测踩过的那批免费池源（4gtv 免费池、`220.135.64.124:5050` 那类）就是这种：
        /// 清单里写死 segment_000/001 两片，播完就没了 —— 用户看到的「播十秒必卡住」
        /// 「切台要等两分钟」全是它。没有这两个标记的一律当直播源，不凭片数瞎判。
        private static func isEndedPlaylist(_ s: String) -> Bool {
            if s.contains("#EXT-X-ENDLIST") { return true }
            if s.contains("#EXT-X-PLAYLIST-TYPE:VOD") { return true }
            return false
        }

        /// 清单里最新那一段的「直播时间点」比现在落后多少秒。
        ///
        /// 用途：CDN 节点还活着、清单也回 200，但窗口停住不动（自身卡在几分钟前）。
        /// 播放器播到窗口末尾就只能在原地打转 —— 用户看到的是「播十秒又看到同一画面」。
        /// 有 EXT-X-PROGRAM-DATE-TIME 才算；没有的源一律当不落后（不能凭这个拒源）。
        private static func liveLagSeconds(in s: String) -> Double? {
            let marker = "#EXT-X-PROGRAM-DATE-TIME:"
            guard let r = s.range(of: marker, options: .backwards) else { return nil }
            let rest = s[r.upperBound...]
            guard let lineEnd = rest.firstIndex(where: { $0 == "\n" || $0 == "\r" }) else { return nil }
            let stamp = String(rest[..<lineEnd]).trimmingCharacters(in: .whitespaces)
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime]
            var date = fmt.date(from: stamp)
            if date == nil {
                let f2 = ISO8601DateFormatter()
                f2.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                date = f2.date(from: stamp)
            }
            guard let start = date else { return nil }
            // 这段时间点之后还有几段、共多长
            let after = String(s[r.upperBound...])
            let tail = windowSeconds(in: after)
            return Date().timeIntervalSince(start) - tail
        }

        private static func countSegments(in s: String) -> Int {
            var n = 0
            var idx = s.startIndex
            while let r = s.range(of: "#EXTINF", range: idx..<s.endIndex) {
                n += 1
                idx = r.upperBound
                if n >= 200 { break }
            }
            return n
        }

        /// 清单覆盖的总时长 = 所有 `#EXTINF:<秒>,` 之和。
        /// 这才是播放器真正能用的窗口：3 片 × 1 秒只有 3 秒，刷一次列表就全过期；
        /// 3 片 × 4 秒有 12 秒，稳得很。只看片数会把这两种当成一回事。
        private static func windowSeconds(in s: String) -> Double {
            var total = 0.0
            for part in s.components(separatedBy: "#EXTINF:").dropFirst() {
                let head = part.prefix { $0 != "," && $0 != "\n" && $0 != "\r" }
                if let v = Double(head.trimmingCharacters(in: .whitespaces)) {
                    total += v
                }
                if total > 600 { break }
            }
            return total
        }
    }
}
