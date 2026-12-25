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
        if let c = TorrentkitNewClient(cacheDir) {
            client = c
            Diag.shared.add("磁力引擎就绪 · \(cacheDir)")
            return c
        }
        Diag.shared.add("磁力引擎起不来：\(TorrentkitLastInitError())")
        return nil
    }

    func stream(_ ih: String) -> TorrentkitStream? {
        cond.lock()
        defer { cond.unlock() }
        return streams[ih]
    }

    /// 引擎当前一句话状态（selfTest 和日志里用）。
    func engineStat() -> String {
        guard let c = client else { return "引擎未启动" }
        return c.stat()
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
            Diag.shared.add("磁力开始 \(key.prefix(8)) · 等片源（最多 \(Int(wait)) 秒）· 缓存盘可用 \(c.freeDisk())")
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
                while order.count > 2 {
                    let old = order.removeFirst()
                    if old != key, let os = streams.removeValue(forKey: old) { os.close() }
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
        out.append("peer：\(s.peers())")
        // 首段：内核点开第一件事
        let a0 = Date()
        let head = s.read(0, n: 512 << 10) ?? Data()
        let a1 = Date().timeIntervalSince(a0)
        out.append(String(format: "读首 512KB：%@ · %.1f 秒", head.isEmpty ? "空（还没下下来）" : "\(head.count) 字节", a1))
        // 尾段：MP4 的 moov 索引常在文件末尾，读不到就起不来
        let tailOff = max(0, total - (512 << 10))
        let b0 = Date()
        let tail = s.read(tailOff, n: 512 << 10) ?? Data()
        let b1 = Date().timeIntervalSince(b0)
        out.append(String(format: "读尾 512KB：%@ · %.1f 秒", tail.isEmpty ? "空（还没下下来）" : "\(tail.count) 字节", b1))
        if head.count > 0 && tail.count > 0 {
            out.append("判读：首尾都能读出来 —— 这条可以边下边播")
        } else {
            out.append("判读：能起任务但读不出数据 —— 做种的人太少，起播会一直转圈")
        }
        return out
    }

    /// 停掉一个任务（用户切走台 / 播完）。
    func stop(_ ih: String) {
        let key = ih.lowercased()
        cond.lock()
        let s = streams.removeValue(forKey: key)
        cond.unlock()
        s?.close()
    }

}
