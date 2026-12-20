import Foundation

/// 探活：只取 1 字节，2.2 秒内有没有数据就判生死。
/// 预览/预热就是靠它把「这一刻哪条线路真能出数据」挑出来，点开就不用再试错。
final class HeadProbe {

    static let shared = HeadProbe()

    func alive(_ urlString: String, timeout: Double = 2.2) async -> Bool {
        guard let url = URL(string: urlString) else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        let probe = One(url: req, timeout: timeout)
        return await probe.start()
    }

    private final class One: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
        private let req: URLRequest
        private let timeout: Double
        private var session: URLSession?
        private var cont: CheckedContinuation<Bool, Never>?
        private var done = false

        init(url: URLRequest, timeout: Double) {
            self.req = url
            self.timeout = timeout
        }

        func start() async -> Bool {
            await withCheckedContinuation { c in
                self.cont = c
                let cfg = URLSessionConfiguration.ephemeral
                cfg.timeoutIntervalForRequest = timeout
                cfg.timeoutIntervalForResource = timeout
                cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
                self.session = s
                s.dataTask(with: self.req).resume()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout + 0.2) { [weak self] in
                    self?.finish(false)
                }
            }
        }

        private func finish(_ v: Bool) {
            guard !done else { return }
            done = true
            session?.invalidateAndCancel()
            session = nil
            let c = cont
            cont = nil
            c?.resume(returning: v)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(false)
                return
            }
            if http.statusCode == 200 || http.statusCode == 206 {
                completionHandler(.allow)
            } else {
                completionHandler(.cancel)
                finish(false)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if !data.isEmpty {
                // 有的源用 200 回一个错误页，头一段是 HTML 就当没流
                if let head = String(data: data.prefix(16), encoding: .utf8),
                   head.contains("<!DOC") || head.contains("<html") || head.contains("<HTML") {
                    finish(false)
                    return
                }
                dataTask.cancel()
                finish(true)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish(false)
        }
    }
}
