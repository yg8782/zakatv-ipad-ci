import Foundation
import Network

/// 裸流地址的「端口快探」。
///
/// 为什么不能全靠 HTTP 探活：辽宁这批 `http://ip:port/rtp/…` 是家宽上的组播转单播，
/// 死地址是 TCP 直接连不上；但播放器不会立刻报错，只会一直等关键帧。
/// 实测连一次端口 0.3~0.6 秒就有结论，而等内核放弃要 2.6~4 秒。
/// 一个区 8 台、每台 3~4 条死源，这个差别就是用户说的「这个区每台都要等」。
enum Net {

    /// 裸流（TS 组播转单播）地址
    static func isRaw(_ url: String) -> Bool {
        url.contains("/rtp/")
    }

    /// TCP 连一次 host:port：连上就是活的，连不上立刻判死。
    static func portOpen(_ urlString: String, timeout: Double = 0.6) async -> Bool {
        guard let u = URL(string: urlString),
              let host = u.host, !host.isEmpty,
              let rawPort = u.port, rawPort > 0, rawPort < 65536,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(rawPort)) else {
            // 没有 host/port 的就不是裸流，别拿它当死的
            return true
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let gate = Gate()
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            conn.stateUpdateHandler = { st in
                switch st {
                case .ready:
                    if gate.set(true) {
                        conn.cancel()
                        c.resume(returning: true)
                    }
                case .failed, .waiting, .cancelled:
                    if gate.set(false) {
                        conn.cancel()
                        c.resume(returning: false)
                    }
                default:
                    break
                }
            }
            conn.start(queue: .global(qos: .utility))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                if gate.set(false) {
                    conn.cancel()
                    c.resume(returning: false)
                }
            }
        }
    }

    /// 一条地址此刻能不能连上：裸流用端口快探，普通流走 HTTP 探活
    static func reachable(_ url: String, httpTimeout: Double = 1.6) async -> Bool {
        if isRaw(url) {
            return await portOpen(url, timeout: 0.6)
        }
        return await HeadProbe.shared.alive(url, timeout: httpTimeout)
    }

    /// 只判生死、最少次，好几次回调只算一次
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?

        /// 第一次设置返回 true（由它负责 resume）
        func set(_ v: Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if value != nil { return false }
            value = v
            return true
        }
    }
}
