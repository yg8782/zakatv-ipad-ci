import Foundation

/// 音画时间戳错位探测（1.10.99 / 150）
///
/// **用户症状**：「台湾成人区有的台还没有声音，例如松视1台、惊艳台、香蕉台」。
///
/// **实测根因（2026-12-29，逐条量过）**：这批裸 TS（`15.204.105.50` 面板）里，
/// 有一部分台的**音频 PES 把 PTS 标到了视频前面几十秒**：
///
/// | 台 | video PTS | audio PTS | 差 | 有没有声音 |
/// |---|---|---|---|---|
/// | 松视1台 88.ts | 49601.29 | 49632.72 | **+31.43s** | 没有 |
/// | 惊艳台 85.ts | 48917.75 | 49015.14 | **+97.38s** | 没有 |
/// | 香蕉台HD 117.ts | 35506.83 | 35552.45 | **+45.63s** | 没有 |
/// | 潘朵拉 86.ts | 58309.21 | 58309.22 | +0.01s | 有 |
/// | 东森新闻 | 897.95 | 897.95 | +0.00s | 有 |
/// | TVBS | 896.44 | 896.45 | +0.02s | 有 |
/// | VIXEN | 10632.06 | 10632.07 | +0.02s | 有 |
/// | BLACKED | 190.40 | 190.21 | -0.19s | 有 |
///
/// 流本身**是有声的**（`ffmpeg -af volumedetect` 实测 max_volume -7.5 ~ -17.6 dB，
/// AAC-LC 48kHz 立体声 66~131 kb/s 都正常）。播放器按 PTS 对齐，
/// 音频被排到几十秒之后 → 画面正常、一直没有声音。
///
/// 所以：起播前先把差值量出来，用 mpv 的 `audio-delay` 把这几十秒补掉
/// （`audio-delay = -diff` 即把音频提前到与视频同一时刻）。
///
/// **为什么必须在起播前量**：这批源是单连接面板（同一台机器挂 7~8 个台），
/// 内核已经在用时再开一条去探测会抢槽位，直接 403。串行跑，量完立刻断开。
/// 代价一条流约 0.3~0.8 秒，换来声音回来。
enum AVStamp {

    /// 只有裸 TS 直连那批会错位。HLS / 云盘点播 / 走中继的一律不探。
    static func shouldProbe(_ url: String) -> Bool {
        guard let u = URL(string: url) else { return false }
        guard let h = u.host, !h.isEmpty else { return false }
        if AppConfig.isKernelDirectHost(h) { return true }
        if AppConfig.isRawRelayHost(h) { return true }
        if Net.isRaw(url) { return true }
        return false
    }

    /// 探测：返回 `audio - video`（秒）。nil = 量不出来（照常起播，不补）。
    ///
    /// 读前 1.2MB：这批台视频 2~3 Mbps，1.2MB 里至少有几十个视频 PES 头和
    /// 同样数量的音频 PES 头，够拿到两路的第一帧时间戳。
    static func probe(_ url: String,
                      bytes: Int = 1_200_000,
                      timeout: TimeInterval = 3.0,
                      done: @escaping (Double?) -> Void) {
        guard let u = URL(string: url) else { done(nil); return }
        var req = URLRequest(url: u)
        req.timeoutInterval = timeout
        req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")

        let box = Sink(need: bytes, done: done)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: cfg, delegate: box, delegateQueue: nil)
        box.session = session
        box.task = session.dataTask(with: req)
        box.task?.resume()

        // 兜底：无论如何 3 秒后收工。裸流是无限的，拿到够用的字节就主动断。
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout + 0.2) { [weak box] in
            box?.finishOnce()
        }
    }

    // MARK: - 收流

    private final class Sink: NSObject, URLSessionDataDelegate {
        let need: Int
        var buf = Data()
        var session: URLSession?
        var task: URLSessionDataTask?
        private var fired = false
        private let lock = NSLock()
        private let done: (Double?) -> Void

        init(need: Int, done: @escaping (Double?) -> Void) {
            self.need = need
            self.done = done
        }

        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            buf.append(data)
            if buf.count >= need { finishOnce() }
        }

        func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finishOnce()
        }

        func finishOnce() {
            lock.lock()
            if fired { lock.unlock(); return }
            fired = true
            let snap = buf
            lock.unlock()
            session?.invalidateAndCancel()
            let d = AVStamp.diff(fromTS: snap)
            DispatchQueue.main.async { self.done(d) }
        }
    }

    // MARK: - TS 解析

    /// 扫 TS 包，取第一路 video PES 与第一路 audio PES 的 PTS，返回 audio - video（秒）。
    ///
    /// 不走 PMT：直接认 PES 的 stream_id（0xE0~0xEF 视频 / 0xC0~0xDF 音频），
    /// 省掉 PAT/PMT 解析，也避开了这批流 PMT 版本号乱跳的坑。
    static func diff(fromTS d: Data) -> Double? {
        guard d.count > 188 * 4 else { return nil }
        let b = [UInt8](d)
        var v: Double?
        var a: Double?
        var i = 0
        let n = b.count
        while i + 188 <= n {
            if b[i] != 0x47 { i += 1; continue }
            let pusi = (b[i + 1] & 0x40) != 0
            let pid = (Int(b[i + 1] & 0x1F) << 8) | Int(b[i + 2])
            if pusi, pid != 0, pid != 0x1FFF {
                let afc = (b[i + 3] >> 4) & 0x3
                var off = i + 4
                if afc == 2 || afc == 3 {
                    guard off < n else { i += 188; continue }
                    off += Int(b[i + 4]) + 1
                }
                if off + 14 < n,
                   b[off] == 0, b[off + 1] == 0, b[off + 2] == 1 {
                    let sid = b[off + 3]
                    // PTS_DTS_flags：只取带 PTS 的
                    if (b[off + 7] & 0x80) != 0 {
                        let p = pts(b, off + 9)
                        if sid >= 0xE0 && sid <= 0xEF, v == nil { v = p }
                        if sid >= 0xC0 && sid <= 0xDF, a == nil { a = p }
                    }
                }
            }
            if v != nil && a != nil { break }
            i += 188
        }
        guard let vv = v, let aa = a else { return nil }
        var diff = aa - vv
        // 33 位 PTS 回绕（2^33 / 90000 ≈ 95443.7 秒 ≈ 26.5 小时）
        if diff > 40000 { diff -= 95443.7 }
        if diff < -40000 { diff += 95443.7 }
        return diff
    }

    private static func pts(_ b: [UInt8], _ o: Int) -> Double {
        let hi = UInt64(b[o] & 0x0E) << 29
        let m1 = UInt64(b[o + 1]) << 22
        let m2 = UInt64(b[o + 2] & 0xFE) << 14
        let lo = UInt64(b[o + 3]) << 7
        let l2 = UInt64(b[o + 4] & 0xFE) >> 1
        return Double(hi | m1 | m2 | lo | l2) / 90000.0
    }

    /// 多大才值得补：0.4 秒以内是正常抖动，补了反而把对的台搞错。
    static let threshold: Double = 0.4

    // MARK: - 偏移缓存（1.10.109 / 160）

    /// 同一台第二次点开不再量一遍。
    ///
    /// 158 真机日志（松视1台）两次点开：
    ///   20:02:57.487 起播 → 20:02:59.512 量出 +63.49 秒
    ///   20:04:13.525 起播 → 20:04:16.077 又量出 +63.49 秒
    /// 值一模一样 —— 这说明偏移是**源侧固定标错**，不是随机抖动。
    /// 但每点开一次都要先拉 1.2MB 才够拿到两路 PES 头，日志里白等 2~2.5 秒，
    /// 用户感受就是「换个台要愣一会儿才出画」。
    ///
    /// 所以按「主机 + 端口 + 流末段」记下来，24 小时内复用。
    /// 首次照旧实探；探不出来就不记（下次再探，不会拿错的去补）。
    static func cachedDiff(_ url: String) -> Double? {
        guard let e = loadCache()[cacheKey(url)], e.count >= 2 else { return nil }
        guard Date().timeIntervalSince1970 - e[1] < 86_400 else { return nil }
        return e[0]
    }

    static func rememberDiff(_ url: String, _ d: Double?) {
        guard let d, d.isFinite else { return }
        var c = loadCache()
        c[cacheKey(url)] = [d, Date().timeIntervalSince1970]
        saveCache(c)
    }

    private static let cacheStoreKey = "avstamp.diff.v1"

    private static func cacheKey(_ url: String) -> String {
        guard let u = URL(string: url) else { return url }
        let last = u.path.split(separator: "/").last.map(String.init) ?? ""
        return "\(u.host ?? ""):\(u.port.map(String.init) ?? "")/\(last)"
    }

    private static func loadCache() -> [String: [Double]] {
        guard let d = UserDefaults.standard.data(forKey: cacheStoreKey),
              let m = try? JSONDecoder().decode([String: [Double]].self, from: d) else { return [:] }
        return m
    }

    private static func saveCache(_ c: [String: [Double]]) {
        var out = c
        // 只留最近 300 条：台多、清单每天换，不设上限会一路涨。
        if out.count > 300 {
            let keep = out.sorted { $0.value.count > 1 && $1.value.count > 1 ? $0.value[1] > $1.value[1] : false }.prefix(300)
            out = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        if let d = try? JSONEncoder().encode(out) {
            UserDefaults.standard.set(d, forKey: cacheStoreKey)
        }
    }
    /// 补的上限：再大就不是「标错」而是「这条流真有问题」，硬补会把音画拉开。
    static let clampMax: Double = 300
}
