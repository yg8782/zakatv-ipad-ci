import Foundation
import TorrentKit

/// 磁力边下边播：4K 新片区那些 `vmg:<infohash>` 条目，由 App 自带引擎在 iPad 上直接起任务，
/// 中继的 `/bt/<infohash>` 按 Range 把字节读给内核 —— 不用任何电脑/服务器帮忙转流。
final class MagnetEngine {

    static let shared = MagnetEngine()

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

    private static let trackers: [String] = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://tracker.openbittorrent.com:6969/announce",
        "udp://tracker.dler.org:6969/announce",
        "udp://opentracker.io:6969/announce",
        "udp://tracker.tiny-vps.com:6969/announce",
    ]

    private func ensureClient() -> TorrentkitClient? {
        if let c = client { return c }
        do {
            let c = try TorrentkitNewClient(cacheDir)
            client = c
            Diag.shared.add("磁力引擎就绪 · \(cacheDir)")
            return c
        } catch {
            Diag.shared.add("磁力引擎起不来：\(error.localizedDescription)")
            return nil
        }
    }

    func stream(_ ih: String) -> TorrentkitStream? {
        cond.lock()
        defer { cond.unlock() }
        return streams[ih]
    }

    /// 起任务并等元数据。true = 可以播了。
    /// 会阻塞当前线程（最多 wait 秒）——只能在后台线程调，别在 MainActor 上调。
    func prepare(_ ih: String, wait: TimeInterval = 25) -> Bool {
        let key = ih.lowercased()
        cond.lock()
        while starting.contains(key) {
            cond.wait(until: Date().addingTimeInterval(0.5))
        }
        if streams[key] != nil { cond.unlock(); return true }
        if let t = failed[key], Date().timeIntervalSince(t) < 60 { cond.unlock(); return false }
        starting.insert(key)
        cond.unlock()

        var ok = false
        var reason = ""
        if let c = ensureClient() {
            let tr = Self.trackers.map { "&tr=" + $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics)! }.joined()
            let magnet = "magnet:?xt=urn:btih:\(key)" + tr
            do {
                let s = try c.add(magnet, timeoutSec: Int(wait))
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
                Diag.shared.add("磁力任务就绪 \(key.prefix(8)) · \(s.name()) · \(s.size()) 字节")
            } catch {
                reason = error.localizedDescription
            }
        } else {
            reason = "引擎没起来"
        }

        cond.lock()
        starting.remove(key)
        if !ok { failed[key] = Date() }
        cond.broadcast()
        cond.unlock()
        if !ok { Diag.shared.add("磁力任务没起来 \(key.prefix(8))：\(reason)") }
        return ok
    }

    /// async 版本：把阻塞等待挪到后台线程，不卡界面。
    func prepareAsync(_ ih: String, wait: TimeInterval = 25) async -> Bool {
        if stream(ih) != nil { return true }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = self.prepare(ih, wait: wait)
                cont.resume(returning: ok)
            }
        }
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
