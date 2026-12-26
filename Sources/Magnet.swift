import Foundation
import TorrentKit

/// 磁力边下边播：4K 新片区那些 `vmg:<infohash>` 条目，由 App 自带引擎在 iPad 上直接起任务，
/// 中继的 `/bt/<infohash>` 按 Range 把字节读给内核 —— 不用任何电脑/服务器帮忙转流。
final class MagnetEngine {

    static let shared = MagnetEngine()

    /// 这台机器上一次失败的原因（起播失败时写进状态栏和日志，别只说「暂无源」）。
    private(set) var lastFailReason: String = ""

    private let cond = NSCondition()
    private var client: TorrentkitClient?
    private var streams: [String: TorrentkitStream] = [:]
    private var failed: [String: Date] = [:]
    private var starting: Set<String> = []
    private var order: [String] = []

    /// 一次会话里看过的片：下了多少、删了多少。用户要看得见的账。
    struct Watched {
        var name: String
        var gotMB: Int
        var freedMB: Int
    }
    private(set) var watched: [Watched] = []
    private(set) var totalGotMB = 0
    private(set) var totalFreedMB = 0

    /// 磁力片缓存目录（App 沙盒里的 Caches/torrents，系统空间紧张时会自动清）。
    private lazy var cacheDir: String = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.path ?? NSTemporaryDirectory()
        let d = base + "/torrents"
        try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        return d
    }()

    /// 公共 tracker：磁力站给的种子大多不带 tracker，只靠 DHT 找人。
    /// 国内网络下 DHT 常被掐，多挂几条 TCP/UDP tracker 明显更容易连上做种的人。
    static let trackers: [String] = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://tracker.openbittorrent.com:6969/announce",
        "udp://tracker.dler.org:6969/announce",
        "udp://opentracker.io:6969/announce",
        "udp://tracker.tiny-vps.com:6969/announce",
        "udp://explodie.org:6969/announce",
        "udp://tracker.gbitt.info:80/announce",
        "udp://tracker.tamersunion.org:3227/announce",
        "http://tracker.openbittorrent.com:80/announce",
        "http://tracker.opentrackr.org:1337/announce",
        "https://tracker.tamersunion.org:443/announce",
        "https://tr.bangumi.moe:9696/announce",
    ]

    private func ensureClient() -> TorrentkitClient? {
        if let c = client { return c }
        // **固定直连**：用户明确要求 8 大系列区 / 女优区一律走他自己的宽带，
        // 不许吃代理节点流量。所以这里不再有「走节点」这条路。
        let c = TorrentkitNewClient(cacheDir)
        if let c = c {
            client = c
            Diag.shared.add("磁力引擎就绪 · \(cacheDir) · 模式 \(c.mode())")
            return c
        }
        Diag.shared.add("磁力引擎起不来：\(TorrentkitLastInitError())")
        return nil
    }

    /// 重建引擎（一个进程里只能有一个 client）。
    func resetEngine() {
        cond.lock()
        let all = streams
        streams.removeAll()
        order.removeAll()
        failed.removeAll()
        cond.unlock()
        for (_, s) in all { s.close() }
        TorrentkitReset()
        client = nil
        Diag.shared.add("磁力引擎已重置 · 固定直连（不吃节点流量）")
    }

    /// 这条片实时播放需要多少 KB/s。4K 按 20Mbps 粗算，其余按 1080p 底线。
    /// 自检和起播前的判断都用它 —— 以前自检里「首尾都能读出来」就判「可以边下边播」，
    /// 可实测只有 16KB/s（读 512KB 花了 31.9 秒），这个结论等于骗人。
    ///
    /// 1080p 的底线从 600 调到 500（1.10.47）：真机 97 版日志里实测 493KB/s 一直在推进、
    /// 画面也出来了（10:49:23 出画到 10:50:12 才停），说明 600 这个估算偏高，
    /// 按 600 报「速度不够」是虚警。真要卡不卡，看的是引擎实时速率和缓冲，不是这个常数。
    static func needKBps(size: Int64, name: String) -> Int {
        let n = name.lowercased()
        if n.contains("2160") || n.contains("4k") || n.contains("uhd") { return 2000 }
        if n.contains("1080") { return 500 }
        return size > (4 << 30) ? 2000 : 500
    }

    /// 当前任务的 peer 数（从引擎那行 `peers=N seeds=..` 里取）。
    func peersCount(_ ih: String) -> Int {
        guard let s = stream(ih) else { return 0 }
        for part in s.peers().split(separator: " ") where part.hasPrefix("peers=") {
            return Int(part.dropFirst(6)) ?? 0
        }
        return 0
    }

    /// 这部片实时播放需要多少 KB/s（按文件名/大小估）。
    func needKBps(_ ih: String) -> Int {
        guard let s = stream(ih) else { return 600 }
        return Self.needKBps(size: s.size(), name: s.name())
    }

    /// 引擎此刻的下载速率（人话，直方显示 / 日志用）。
    func speedText(_ ih: String) -> String {
        guard let s = stream(ih) else { return "0 B/s" }
        return s.speed()
    }

    /// 引擎此刻的速率（KB/s 整数），状态栏拿它跟「需要多少」比。
    func speedKBps(_ ih: String) -> Int {
        guard let s = stream(ih) else { return 0 }
        return s.speedKBps()
    }

    /// 这部片现在有几个做种的人（从 `seeds=N` 里取）。
    func seedsCount(_ ih: String) -> Int {
        guard let s = stream(ih) else { return 0 }
        for part in s.peers().split(separator: " ") where part.hasPrefix("seeds=") {
            return Int(part.dropFirst(6)) ?? 0
        }
        return 0
    }

    /// 引擎此刻的 peer 概况（人话）。
    func peersText(_ ih: String) -> String {
        guard let s = stream(ih) else { return "peers=0" }
        return s.peers()
    }

    /// 起播前量一下：最多等 wait 秒，看有没有字节真进来、每秒进来多少。
    /// 有数据就提前返回，不拖慢「本来就能播」的片；一个字节都没有时调用方据此直接给出
    /// 能操作的提示，而不是让播放器干等 20 秒再弹一句「报错 loading failed」。
    func warmup(_ ih: String, wait: TimeInterval = 8) -> (kb: Int, kbps: Int, peers: Int) {
        guard let s = stream(ih) else { return (0, 0, 0) }
        let t0 = Date()
        var last = s.got()
        var lastAt = t0
        var kbps = 0
        while Date().timeIntervalSince(t0) < wait {
            Thread.sleep(forTimeInterval: 0.5)
            let g = s.got()
            let now = Date()
            let dt = now.timeIntervalSince(lastAt)
            if dt >= 0.4 {
                let d = g - last
                if d > 0 { kbps = Int(Double(d) / 1024.0 / dt) }
                last = g
                lastAt = now
            }
            if g >= (4 << 20) { break }   // 本地已经有 4MB，够起播了
        }
        return (Int(s.got() / 1024), kbps, peersCount(ih))
    }

    func stream(_ ih: String) -> TorrentkitStream? {
        cond.lock()
        defer { cond.unlock() }
        return streams[ih]
    }

    /// 引擎当前一句话状态（selfTest 和日志里用）。
    func engineStat() -> String {
        guard let c = client else { return "引擎未启动" }
        return "\(c.mode()) · \(c.stat())"
    }

    /// 缓存盘可用空间。空间不足是「磁力片能拿元数据、但一个字节都读不出来」的最常见原因：
    /// 4K 一部 7GB，库在写盘失败后会把整个任务标成「禁止下载」。
    func diskFreeText() -> String {
        guard let c = client else {
            _ = ensureClient()
            return client?.freeDisk() ?? "引擎未启动"
        }
        return c.freeDisk()
    }

    private func magnetURL(_ ih: String) -> String {
        let tr = Self.trackers
            .map { "&tr=" + ($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0) }
            .joined()
        return "magnet:?xt=urn:btih:\(ih)" + tr
    }

    /// 起任务并等元数据。true = 可以播了。
    /// 会阻塞当前线程（最多 wait 秒）——只能在后台线程调，别在 MainActor 上调。
    func prepare(_ ih: String, wait: TimeInterval = 60) -> Bool {
        let key = ih.lowercased()
        cond.lock()
        while starting.contains(key) {
            cond.wait(until: Date().addingTimeInterval(0.5))
        }
        if streams[key] != nil { cond.unlock(); return true }
        if let t = failed[key], Date().timeIntervalSince(t) < 15 { cond.unlock(); return false }
        starting.insert(key)
        cond.unlock()

        var ok = false
        var reason = ""
        let t0 = Date()
        if let c = ensureClient() {
            Diag.shared.add("磁力开始 \(key.prefix(8)) · 等片源（最多 \(Int(wait)) 秒）· 缓存盘可用 \(c.freeDisk()) · 模式 \(c.mode())")
            // 等的时候每 1.5 秒把引擎状态打进日志：连了几个 peer、下了多少、元数据到没到。
            // 以前这里是一片空白，用户只能看到「正在连接 4K 片源…」然后失败，
            // 到底是没人做种、还是网络封了 BT，谁都看不出来。
            let gate = NSCondition()
            var alive = true
            let ticker = Thread {
                while true {
                    gate.lock()
                    let stop = !alive
                    gate.unlock()
                    if stop { break }
                    Thread.sleep(forTimeInterval: 1.5)
                    gate.lock()
                    let stop2 = !alive
                    gate.unlock()
                    if stop2 { break }
                    let st = c.stat()
                    Diag.shared.add("磁力进度 \(key.prefix(8)) · \(st)")
                }
            }
            ticker.stackSize = 512 << 10
            ticker.start()
            defer {
                gate.lock(); alive = false; gate.unlock()
            }
            do {
                let s = try c.add(magnetURL(key), timeoutSec: Int(wait))
                cond.lock()
                streams[key] = s
                order.removeAll { $0 == key }
                order.append(key)
                // 只留最近 2 部 4K：每次开新片把最老的收掉，别让 4K 一直堆着占空间和带宽。
                while order.count > 1 {
                    let old = order.removeFirst()
                    if old != key, let os = streams.removeValue(forKey: old) {
                        record(os)
                        os.close()
                    }
                }
                cond.unlock()
                ok = true
                let secs = String(format: "%.1f", Date().timeIntervalSince(t0))
                Diag.shared.add("磁力任务就绪 \(key.prefix(8)) · \(s.name()) · \(s.size()) 字节 · 用时 \(secs) 秒")
            } catch {
                reason = error.localizedDescription
                Diag.shared.add("磁力任务没起来 \(key.prefix(8))：\(reason)")
            }
        } else {
            reason = "引擎没起来：" + TorrentkitLastInitError()
            Diag.shared.add("磁力任务没起来 \(key.prefix(8))：\(reason)")
        }

        cond.lock()
        starting.remove(key)
        if !ok { failed[key] = Date() }
        cond.broadcast()
        cond.unlock()
        lastFailReason = ok ? "" : reason
        return ok
    }

    /// async 版本：把阻塞等待挪到后台线程，不卡界面。
    func prepareAsync(_ ih: String, wait: TimeInterval = 60) async -> Bool {
        if stream(ih) != nil { return true }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = self.prepare(ih, wait: wait)
                cont.resume(returning: ok)
            }
        }
    }

    /// 自检：真起任务、真等元数据、真读首尾两段字节。
    /// 返回逐行结果，用户点一下按钮就能知道卡在哪一步 —— 不用再靠猜。
    func selfTest(_ ih: String, wait: TimeInterval = 30) async -> [String] {
        var out: [String] = []
        out.append("引擎：\(ensureClient() == nil ? "起不来 · " + TorrentkitLastInitError() : "就绪 · " + cacheDir)")
        if client == nil { return out }
        let t0 = Date()
        let ok = await prepareAsync(ih, wait: wait)
        let secs = String(format: "%.1f", Date().timeIntervalSince(t0))
        out.append("等片源 \(Int(wait)) 秒上限：\(ok ? "拿到元数据（用时 \(secs) 秒）" : "失败（用时 \(secs) 秒）")")
        if !ok {
            out.append("原因：\(lastFailReason.isEmpty ? "未知" : lastFailReason)")
            out.append("引擎状态：\(engineStat())")
            if engineStat().contains("peers=0") {
                out.append("判读：一个 peer 都没连上 —— 这条网络把 BT 的 UDP/TCP 通道掐了，或者这个种子没人做种")
            } else {
                out.append("判读：连上了 peer 但拿不到元数据 —— 对方没有完整种子，换一部片再试")
            }
            return out
        }
        guard let s = stream(ih) else {
            out.append("元数据到了但流没建起来")
            return out
        }
        let total = s.size()
        out.append("文件：\(s.name()) · \(total) 字节")
        out.append("模式：\(client?.mode() ?? "未知")")
        out.append("peer：\(s.peers())")
        // 首段：内核点开第一件事
        // 阻塞读一定放后台线程：真机实测这一读要 31.9 秒（没人做种时更久），
        // 落在主线程上就是整个界面冻 30 多秒 —— 用户点「自检」直接以为 App 死了。
        let (head, a1) = await readAsync(s, off: 0, n: 512 << 10)
        out.append(String(format: "读首 512KB：%@ · %.1f 秒", head.isEmpty ? "空（还没下下来）" : "\(head.count) 字节", a1))
        // 尾段：MP4 的 moov 索引常在文件末尾，读不到就起不来
        let tailOff = max(0, total - (512 << 10))
        let (tail, b1) = await readAsync(s, off: tailOff, n: 512 << 10)
        out.append(String(format: "读尾 512KB：%@ · %.1f 秒", tail.isEmpty ? "空（还没下下来）" : "\(tail.count) 字节", b1))

        // 「能读出字节」不等于「能播」。真机实测：首尾都读得出来，但读 512KB 花了 31.9 秒
        // ＝ 约 16KB/s，4K 实时要 2500KB/s，差 150 倍。以前这里写「可以边下边播」，是错判。
        let need = Self.needKBps(size: total, name: s.name())
        if head.isEmpty {
            out.append("判读：一个字节都没进来 —— 连上了 peer 但对方不给数据（做种的人不足 / 网络卡着 BT）")
            out.append("原因：这张网把 BT 的 P2P 连接掐了（不是种子的问题，其它 BT 软件也一样）")
            out.append("能做的：换一部刚发布、做种多的新片；或换一张网（手机热点）再试")
            return out
        }
        let kbps = Double(head.count) / 1024.0 / a1
        out.append(String(format: "实测速率：%.0f KB/s（按读首段算）· 实时播放需要 ≥ %d KB/s", kbps, need))
        let ratio = kbps / Double(need)
        if ratio >= 0.9 {
            out.append("判读：够 —— 这条可以边下边播（实测 ≥ 需要的 \(Int(ratio * 100))%）")
        } else if ratio >= 0.4 {
            out.append("判读：勉强 —— 起播出来也会频繁缓冲（实测只有需要的 \(Int(ratio * 100))%）")
            out.append("下一步：这条做种的人不多，换一部刚发布的新片")
        } else {
            out.append("判读：不够 —— 实测只有需要的 \(Int(ratio * 100))%，播起来会一直转圈")
            out.append("下一步：这条片的做种人数就这么点，换一部刚发布、做种多的新片")
        }
        if !tail.isEmpty && b1 < 1.0 {
            out.append("备注：尾段瞬间读完，是因为首尾几片被提了最高优先级，已在本地缓存里")
        }
        // 附上账目：这部片下了多少、删了多少、现在占多少（用户要求写明白）
        out.append("————")
        out.append(contentsOf: storageReport())
        return out
    }

    /// 停掉所有任务，并把磁盘上那部片的缓存一起删掉。
    /// 用户的要求是「只留正在看的这一部，看别的/停了立刻腾空间」——
    /// 以前按「停止」只停了解码，磁力任务和几个 GB 的缓存还躺在 iPad 上。
    func stopAll() {
        cond.lock()
        let all = streams
        streams.removeAll()
        order.removeAll()
        cond.unlock()
        guard !all.isEmpty else { return }
        for (_, s) in all {
            record(s)
            s.close()
        }
        Diag.shared.add("磁力缓存已清（停止/切台）")
    }

    private func mbText(_ mb: Int) -> String {
        mb >= 1024 ? String(format: "%.1f GB", Double(mb) / 1024.0) : "\(mb) MB"
    }

    /// 关掉一个任务之前先把账记上：这一部下到多少、删掉多少。
    private func record(_ s: TorrentkitStream) {
        let got = Int(s.got() / (1 << 20))
        let disk = Int(s.diskBytes() / (1 << 20))
        guard got > 0 || disk > 0 else { return }
        totalGotMB += got
        totalFreedMB += disk
        let name = s.name()
        watched.insert(Watched(name: String(name.prefix(46)), gotMB: got, freedMB: disk), at: 0)
        if watched.count > 6 { watched.removeLast() }
    }

    /// 把阻塞读挪到后台线程，返回 (数据, 耗时秒)。
    /// 一定不能在主线程上调 `s.read` —— 它在等 piece 时会一直阻塞（没人做种就是几十秒到无限）。
    private func readAsync(_ s: TorrentkitStream, off: Int64, n: Int) async -> (Data, Double) {
        await withCheckedContinuation { (c: CheckedContinuation<(Data, Double), Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let t0 = Date()
                let d = s.read(off, n: n) ?? Data()
                c.resume(returning: (d, max(0.01, Date().timeIntervalSince(t0))))
            }
        }
    }

    /// 自检里那几行账：当前这部 + 本次会话累计 + 最近看过的。
    /// 用户的原话：「看了什么片、下了多少 G、删掉多少 G、不占空间，这个得写明白」。
    func storageReport() -> [String] {
        var out: [String] = []
        cond.lock()
        let active = streams.values.first
        cond.unlock()
        if let s = active {
            let got = Int(s.got() / (1 << 20))
            let disk = Int(s.diskBytes() / (1 << 20))
            out.append("当前在看：\(s.name())")
            out.append("  已下 \(mbText(got)) · 缓存占用 \(mbText(disk))（播到哪写到哪，不是整部下完）")
        } else {
            out.append("当前在看：无 · 磁力缓存已清空，不占空间")
        }
        out.append("本次会话：累计下载 \(mbText(totalGotMB)) · 已删 \(mbText(totalFreedMB)) · 现在占用 \(cacheUsed())")
        if watched.isEmpty {
            out.append("  还没看过磁力片")
        } else {
            for w in watched.prefix(5) {
                out.append("  \(w.name) · 下 \(mbText(w.gotMB)) · 删 \(mbText(w.freedMB))")
            }
        }
        return out
    }

    /// 缓存目录现在占多少（人话）。自检页显示用，用户随时能确认没被占满。
    func cacheUsed() -> String {
        let fm = FileManager.default
        guard let en = fm.enumerator(atPath: cacheDir) else { return "0 B" }
        var total: Int64 = 0
        for case let f as String in en {
            let p = cacheDir + "/" + f
            if let att = try? fm.attributesOfItem(atPath: p), let sz = att[.size] as? NSNumber {
                total += sz.int64Value
            }
        }
        if total >= (1 << 30) { return String(format: "%.1f GB", Double(total) / Double(1 << 30)) }
        return String(format: "%.0f MB", Double(total) / Double(1 << 20))
    }

    /// 停掉一个任务（用户切走台 / 播完）。
    func stop(_ ih: String) {
        let key = ih.lowercased()
        cond.lock()
        let s = streams.removeValue(forKey: key)
        let others = streams
        streams.removeAll()
        cond.unlock()
        if let s = s { record(s); s.close() }
        // 读流看门狗掐任务时，顺带把别的残留也清掉：用户要的是「不看的立刻腾空间」
        for (_, o) in others {
            record(o)
            o.close()
        }
    }

}
