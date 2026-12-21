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

    func alive(_ urlString: String, timeout: Double = 2.2) async -> Bool {
        await judge(urlString, timeout: timeout) == .alive
    }

    func judge(_ urlString: String, timeout: Double = 4.0) async -> Verdict {
        guard let url = URL(string: urlString) else { return .dead }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        // 以前带 Range: bytes=0-1 去探。实测有一批源站对 Range 请求直接回 416 / 空 body，
        // 被判成「明确不通」——日志里成片「探活判定这条明确不通」，底下那条源其实拉得动。
        // 现在按普通 GET 要第一包，拿到数据就断，代价只有几十 KB。
        req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        let probe = One(url: req, timeout: timeout)
        return await probe.start()
    }

    private final class One: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
        private let req: URLRequest
        private let timeout: Double
        private var session: URLSession?
        private var cont: CheckedContinuation<Verdict, Never>?
        private var done = false
        private let lock = NSLock()

        init(url: URLRequest, timeout: Double) {
            self.req = url
            self.timeout = timeout
        }

        func start() async -> Verdict {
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

        private func finish(_ v: Verdict) {
            lock.lock()
            if done {
                lock.unlock()
                return
            }
            done = true
            let c = cont
            cont = nil
            lock.unlock()
            session?.invalidateAndCancel()
            session = nil
            c?.resume(returning: v)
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
            if !data.isEmpty {
                // 有的源用 200 回一个错误页，头一段是 HTML 就当没流
                if let head = String(data: data.prefix(16), encoding: .utf8),
                   head.contains("<!DOC") || head.contains("<html") || head.contains("<HTML") {
                    finish(.dead)
                    return
                }
                dataTask.cancel()
                finish(.alive)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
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
    }
}
