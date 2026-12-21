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
        /// nil = 不是 HLS 清单（裸流 / flv / ts / 直链），谈不上片数
        var segments: Int?

        var isThin: Bool {
            if let n = segments { return n < 4 }
            return false
        }
    }

    func alive(_ urlString: String, timeout: Double = 2.2) async -> Bool {
        await judge(urlString, timeout: timeout) == .alive
    }

    func judge(_ urlString: String, timeout: Double = 4.0) async -> Verdict {
        await scan(urlString, timeout: timeout).verdict
    }

    /// 起播前并行探活用这个：一次请求同时回答「这一刻有没有数据」和「清单够不够厚」
    func scan(_ urlString: String, timeout: Double = 4.0) async -> Scan {
        guard let url = URL(string: urlString) else {
            return Scan(verdict: .dead, segments: nil)
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        // 以前带 Range: bytes=0-1 去探。实测有一批源站对 Range 请求直接回 416 / 空 body，
        // 被判成「明确不通」——日志里成片「探活判定这条明确不通」，底下那条源其实拉得动。
        // 现在按普通 GET 要第一包，拿到数据就断，代价只有几十 KB。
        req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        return await One(url: req, timeout: timeout, countSegments: true).start()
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
            let segs = segments ?? (isPlaylist == true ? seg : nil)
            lock.unlock()
            session?.invalidateAndCancel()
            session = nil
            c?.resume(returning: Scan(verdict: v, segments: segs))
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
                seg = Self.countSegments(in: text)
                // 够厚了就不必再读：已经能确定它不是薄清单
                if seg >= 4 { decided = (.alive, seg) }
                else if text.utf8.count > 256 * 1024 { decided = (.alive, seg) }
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
    }
}
