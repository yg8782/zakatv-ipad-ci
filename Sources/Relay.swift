import Foundation

/// 播放列表本地改写中继。
///
/// **为什么必须有这个东西**：libmpv 把流交给 ffmpeg 时用的是自己的 AVIO，base URL 是空的。
/// 列表里凡是写相对地址的（台湾 4gtv 那批全是 `/proxy/ts?url=...`），ffmpeg 按空 base 解析
/// 得到的还是相对地址，回给内核就变成：
///     `No protocol handler found to open URL /proxy/ts?url=...`
/// 于是整区所有台一个都起不来（日志里 311/312/313 全栽在这）。
/// 这里在 127.0.0.1 起一个只做「取列表 → 相对地址补成绝对 → 回给内核」的小服务，
/// 内核拿到的每一行都是完整的 http 地址，段地址再由它自己去拉（不占手机带宽的转发）。
///
/// 不是列表的响应（比如网关 302 之后其实是裸流）直接 302 让内核自己去连，绝不在本机当中转。
///
/// ## 滚动窗口（2026-12-21 · 治「播十秒重播一遍」）
///
/// 实测（本机真拉 CCTV-14 `122.136.195.178:8085/hls/14/index.m3u8`）：
/// ``` 
/// #EXT-X-MEDIA-SEQUENCE:503236
/// #EXTINF:5.0,
/// chunk_503234.ts      ← 序号和文件名已经错位 2 片
/// chunk_503235.ts
/// chunk_503236.ts      ← 整个清单就 3 片 / 15 秒
/// ```
/// 播放器把这 3 片播完去重读清单，而这时候源站早就又前进了 —— 75 秒里真实拉到的片段是：
/// `503236 → 503237 → [重读] → 503240 → 503241 → [重读] → 503246 → 503247 → …`
/// 每次重读都丢掉 2~5 片。丢掉的那段让 PTS 断开，内核 `Reset playback due to audio timestamp reset`，
/// 上层再「原地重载对齐」→ 跳回窗口开头 → **重播刚看过的画面**，如此循环。
///
/// 所以这里不再原样透传：把见过的片段按地址去重、按顺序**累加**成一个 12 片的连续窗口
/// （= 60 秒，远超播放器 8 秒的预读），并且由中继自己发 `#EXT-X-MEDIA-SEQUENCE`。
/// 序号严格等于「被挤出去的片数」，和列表一一对应 —— 不管源站怎么错位、怎么跳，
/// 内核拿到的永远是一段连续、序号自洽的清单，永远不会回绕重播。
final class PlaylistRelay {
    static let shared = PlaylistRelay()

    /// 滚动窗口片数。60 秒足够覆盖播放器的预读与重读间隔，又不会让历史片段过期 404。
    private static let windowCap = 12

    private let lock = NSLock()
    private var upstream: [String: String] = [:]
    private var idByURL: [String: String] = [:]
    private var order: [String] = []
    private var seq = 0
    private(set) var port: UInt16 = 0
    private var listenFD: Int32 = -1

    /// 每个清单的滚动窗口
    private struct Rolling {
        var segs: [String] = []
        var durations: [String] = []
        var seen: Set<String> = []
        var mediaSeq: Int = 0
    }
    private var rolling: [String: Rolling] = [:]

    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 10
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        session = URLSession(configuration: cfg)
        startListener()
    }

    // MARK: - 对外

    /// 需要改写的地址就换成本机中继地址，其余原样返回（一行没改的直接透传，零开销）。
    ///
    /// **同一个源地址永远回同一个 id** —— 重载/重连时上游状态和滚动窗口才不会丢。
    func wrap(_ url: String) -> String {
        guard port != 0, Self.needsRelay(url) else { return url }
        lock.lock()
        let id: String
        if let exist = idByURL[url] {
            id = exist
        } else {
            seq += 1
            id = String(seq, radix: 36)
            idByURL[url] = id
            upstream[id] = url
            order.append(id)
            // 只留最近 400 条（一条直播的列表会被反复刷新，留够就不能把在播的那条挤掉）
            while order.count > 400 {
                let old = order.removeFirst()
                if let u = upstream.removeValue(forKey: old) {
                    idByURL.removeValue(forKey: u)
                    rolling.removeValue(forKey: old)
                }
            }
        }
        lock.unlock()
        return "http://127.0.0.1:\(port)/pl/\(id)"
    }

    var relayedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return upstream.count
    }

    private static func needsRelay(_ url: String) -> Bool {
        let u = url.lowercased()
        guard u.hasPrefix("http") else { return false }
        return u.contains("m3u8") || u.contains(".m3u") || u.contains("of-4gtv") || u.contains("playlist")
    }

    // MARK: - 监听

    private func startListener() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            Diag.shared.add("列表中继：socket 失败")
            return
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)

        let brc = withUnsafePointer(to: &addr) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard brc == 0, listen(fd, 32) == 0 else {
            Diag.shared.add("列表中继：绑定 127.0.0.1 失败（\(brc)）")
            close(fd)
            return
        }

        var got = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nrc = withUnsafeMutablePointer(to: &got) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard nrc == 0 else {
            close(fd)
            return
        }
        port = UInt16(bigEndian: got.sin_port)
        listenFD = fd
        Diag.shared.add("列表中继就绪 · 127.0.0.1:\(port)")

        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { break }
                DispatchQueue.global().async { self.serve(c) }
            }
        }
    }

    // MARK: - 一次请求

    private func serve(_ fd: Int32) {
        defer { close(fd) }

        guard let req = readRequest(fd) else { return }
        let first = req.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else {
            reply(fd, 400, "text/plain", Data("bad request".utf8))
            return
        }
        let path = String(parts[1])
        guard path.hasPrefix("/pl/") else {
            reply(fd, 404, "text/plain", Data("no".utf8))
            return
        }
        // 内核偶尔会带 ?query，去掉
        let id = String(path.dropFirst(4).split(separator: "?").first ?? "")

        lock.lock()
        let up = upstream[id]
        lock.unlock()
        guard let up, let u = URL(string: up) else {
            reply(fd, 404, "text/plain", Data("gone".utf8))
            return
        }

        var r = URLRequest(url: u)
        r.timeoutInterval = 8
        r.cachePolicy = .reloadIgnoringLocalCacheData
        // 和内核用同一个 UA：不少源按 UA 分线路
        r.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        r.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        let sem = DispatchSemaphore(value: 0)
        var body = Data()
        var finalURL = u
        var status = 0
        session.dataTask(with: r) { data, resp, _ in
            if let h = resp as? HTTPURLResponse {
                status = h.statusCode
                if let fu = h.url { finalURL = fu }
            }
            if let d = data { body = d }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 9)

        // 有些源站回 gzip / deflate，URLSession 不一定会替我们解
        let text = Self.decodeText(body) ?? ""
        let looksPlaylist = text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U")

        if !looksPlaylist {
            // 不是列表：把最终地址交回内核，它自己去拉（不在这里转发大文件）
            if (200..<400).contains(status) {
                replyRedirect(fd, finalURL.absoluteString)
            } else {
                reply(fd, 502, "text/plain", Data("upstream \(status)".utf8))
            }
            return
        }

        let fixed = rewrite(text, base: finalURL, id: id)
        Diag.shared.addThrottled("列表已补全绝对地址 · \(fixed.count) 字节 · \(finalURL.host ?? "")",
                                key: "relay.\(id)", seconds: 5)
        reply(fd, 200, "application/vnd.apple.mpegurl", Data(fixed.utf8))
    }

    /// gzip / deflate 兜底解码（部分源站不看 Accept-Encoding 直接压）
    private static func decodeText(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8), s.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#") {
            return s
        }
        return String(data: data, encoding: .utf8)
    }

    private func readRequest(_ fd: Int32) -> String? {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while data.count < 16384 {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
            if let s = String(data: data, encoding: .utf8), s.contains("\r\n\r\n") { return s }
        }
        return String(data: data, encoding: .utf8)
    }

    private func reply(_ fd: Int32, _ code: Int, _ type: String, _ body: Data) {
        var head = "HTTP/1.1 \(code) \(code == 200 ? "OK" : "ERR")\r\n"
        head += "Content-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        sendAll(fd, out)
    }

    private func replyRedirect(_ fd: Int32, _ to: String) {
        let head = "HTTP/1.1 302 Found\r\nLocation: \(to)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        sendAll(fd, Data(head.utf8))
    }

    private func sendAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 { return }
                sent += n
            }
        }
    }

    // MARK: - 改写

    private func rewrite(_ text: String, base: URL, id: String) -> String {
        var header: [String] = []
        var segs: [String] = []
        var durs: [String] = []
        var pendingDur = ""
        var skipNext = false
        var droppedZero = 0
        var expectVariant = false
        var isMaster = false
        var targetLine: String?
        var versionLine: String?

        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw)
            if line.hasSuffix("\r") { line.removeLast() }
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }

            // 这几行最后统一重写（媒体序号必须由中继自己发，见类注释）
            if t.hasPrefix("#EXTM3U") { continue }
            if t.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") { continue }
            if t.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE:") { continue }
            if t.hasPrefix("#EXT-X-ENDLIST") { continue }   // 直播流不能带 ENDLIST
            // 源站标成 VOD 时，播放器读完窗口就认定「播完了」，不会再回来刷新 ——
            // 表现是播一段（十几秒到一分钟）就黑、然后被外层换源。直播源头一律按滑动窗口处理。
            if t.hasPrefix("#EXT-X-PLAYLIST-TYPE") { continue }
            if t.hasPrefix("#EXT-X-ALLOW-CACHE") { continue }
            if t.hasPrefix("#EXT-X-TARGETDURATION:") { targetLine = t; continue }
            if t.hasPrefix("#EXT-X-VERSION:") { versionLine = t; continue }
            if t.hasPrefix("#EXTINF") {
                // 有些源站会吐出 `#EXTINF:0.00` 的零长片（实测三立 61.221.215.25:8800 那条）。
                // 播放器读到零长片会瞬间跳到下一片、紧接着重读清单，一秒重读十几次 ——
                // 源站直接被打成限流，整台就卡在第一片上。这种脏片必须在网关这层丢掉。
                let arg = t.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                let dur = Double(arg.trimmingCharacters(in: .whitespaces)) ?? 0
                if dur <= 0 {
                    skipNext = true
                    droppedZero += 1
                    continue
                }
                pendingDur = t
                continue
            }

            if t.hasPrefix("#EXT-X-STREAM-INF") {
                // 多码率主清单：下一行是子清单地址，子清单本身也可能写相对地址，
                // 不套中继的话子清单里的段地址又解不出来 —— 整台黑屏。
                isMaster = true
                expectVariant = true
                header.append(rewriteAttributes(line, base: base))
                continue
            }
            if t.hasPrefix("#") {
                // KEY / MAP / BYTERANGE 这些属性里可能是相对地址，必须补全
                header.append(rewriteAttributes(line, base: base))
                continue
            }

            if skipNext { skipNext = false; continue }

            let abs = absolute(t, base: base) ?? line
            if expectVariant {
                expectVariant = false
                header.append(wrap(abs))
            } else {
                segs.append(abs)
                durs.append(pendingDur)
                pendingDur = ""
            }
        }

        // 主清单（多码率）或没有片段：原样拼回，不做滚动
        if droppedZero > 0 {
            Diag.shared.addThrottled("丢掉 \(droppedZero) 个零长脏片（否则会疯狂重读清单）",
                                     key: "zeroseg.\(id)", seconds: 30)
        }

        if isMaster || segs.isEmpty {
            var out = ["#EXTM3U"]
            if let v = versionLine { out.append(v) }
            if let t = targetLine { out.append(t) }
            out.append(contentsOf: header)
            return out.joined(separator: "\n") + "\n"
        }

        // 媒体清单：滚动累加
        lock.lock()
        var st = rolling[id] ?? Rolling()
        for (i, u) in segs.enumerated() where !st.seen.contains(u) {
            st.segs.append(u)
            st.durations.append(i < durs.count ? durs[i] : "")
            st.seen.insert(u)
        }
        if st.segs.count > Self.windowCap {
            let drop = st.segs.count - Self.windowCap
            for i in 0..<drop { st.seen.remove(st.segs[i]) }
            st.segs.removeFirst(drop)
            st.durations.removeFirst(drop)
            // 序号严格等于「被挤出去的片数」，和列表一一对应
            st.mediaSeq += drop
        }
        let snap = st
        rolling[id] = st
        lock.unlock()

        var out = ["#EXTM3U"]
        out.append(versionLine ?? "#EXT-X-VERSION:3")
        out.append(targetLine ?? "#EXT-X-TARGETDURATION:6")
        out.append("#EXT-X-MEDIA-SEQUENCE:\(snap.mediaSeq)")
        out.append(contentsOf: header)
        for (i, u) in snap.segs.enumerated() {
            out.append(snap.durations[i])
            out.append(u)
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// `#EXT-X-KEY:...,URI="seg.key"` / `#EXT-X-MAP:URI="init.mp4"` 这些属性里的地址也要补全
    private func rewriteAttributes(_ line: String, base: URL) -> String {
        guard line.contains("URI=\"") else { return line }
        var out = ""
        var rest = Substring(line)
        while let r = rest.range(of: "URI=\"") {
            out += rest[..<r.upperBound]
            let after = rest[r.upperBound...]
            guard let end = after.firstIndex(of: "\"") else {
                out += after
                return out
            }
            let uri = String(after[..<end])
            out += absolute(uri, base: base) ?? uri
            out += "\""
            rest = after[after.index(after: end)...]
        }
        out += rest
        return out
    }

    private func absolute(_ s: String, base: URL) -> String? {
        if s.hasPrefix("http://") || s.hasPrefix("https://") { return s }
        if s.hasPrefix("#") || s.hasPrefix("data:") { return nil }
        return URL(string: s, relativeTo: base)?.absoluteURL.absoluteString
    }
}
