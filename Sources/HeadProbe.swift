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
        let owned = await Net.HostGate.shared.acquire(key, maxWait: gateWait)
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        // 以前带 Range: bytes=0-1 去探。实测有一批源站对 Range 请求直接回 416 / 空 body，
        // 被判成「明确不通」——日志里成片「探活判定这条明确不通」，底下那条源其实拉得动。
        // 现在按普通 GET 要第一包，拿到数据就断，代价只有几十 KB。
        req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        let out = await One(url: req, timeout: timeout, countSegments: true).start()
        if owned { await Net.HostGate.shared.release(key) }
        return out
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
            lock.unlock()
            session?.invalidateAndCancel()
            session = nil
            c?.resume(returning: Scan(verdict: v, segments: segs, window: win, isMaster: master))
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(.dead)
                return
            }
            if (200...299).contains(http.statusCode) {
                completionHandler(.allow)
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
                    // 已经能确定它不薄（片够多或窗口够长），就不必再读完整份
                    if seg >= 6 || winAcc >= 12 { decided = (.alive, seg) }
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
                 .unsupportedURL, .badURL, .secureConnectionFailed,
                 .appTransportSecurityRequiresSecureConnection, .httpTooManyRedirects,
                 .redirectToNonExistentLocation, .userAuthenticationRequired:
                finish(.dead)
            case .timedOut, .networkConnectionLost, .notConnectedToInternet:
                // 这三样都可能只是这一下慢/网络抖，别当死源
                finish(.unknown)
            default:
                finish(.unknown)
            }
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
