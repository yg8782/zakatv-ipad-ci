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
    ///
    /// 除 `/rtp/` 那批组播转单播，**直连的 `.ts`（Xtream 面板 `/live/user/pass/12345.ts`）也算裸流**：
    /// 它不是 HLS，没有清单，内核得先探到参数集才出画面。实测台湾这批面板 `.ts`
    /// 首帧要 3.1~6.7 秒（三立都會台 6.72 秒），按 HLS 的 4.5 秒预算判，
    /// 等于把一半能播的台自己判超时跳掉 —— 用户看到的就是「台湾区有的台点开黑一下就过去」。
    /// 按裸流走：预算 14 秒、明确按 mpegts 解、坏包丢弃、软解，画面能稳住。
    static func isRaw(_ url: String) -> Bool {
        if url.contains("/rtp/") { return true }
        let path = url.split(separator: "?").first.map(String.init)?.lowercased() ?? url.lowercased()
        return path.hasSuffix(".ts") && !path.contains("m3u8")
    }

    /// 网关动态入口：`live.php?id=N&s=11` 这种。
    ///
    /// 它不是一条定死的资源，而是个「问一次就 302 到此刻有效 key」的入口。
    /// 所以不能拿一次探活/一次失败给它判死 —— 成人区 32 台每台就靠这一个入口，
    /// 判死一次等于把这台封 25 分钟，用户看到的就是「整区全黑、没有可用地址」。
    static func isDynamic(_ url: String) -> Bool {
        url.contains("/live.php")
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
    static func reachable(_ url: String, httpTimeout: Double = 4.0) async -> Bool {
        await judge(url, httpTimeout: httpTimeout) == .alive
    }

    /// 三态判定：活 / 明确死 / 不确定（慢）。
    /// 只有「明确死」才允许拉黑，慢的留着当候选 —— 成人线首字节 1.6~6.6 秒，一刀切会误杀大半。
    ///
    /// `gateWait`：这台机器正被别的探活占用时最多等多久（秒）。预热传大值、起播传小值。
    static func judge(_ url: String, httpTimeout: Double = 4.0, gateWait: Double = 1.2) async -> Verdict {
        if isRaw(url) {
            let key = hostKey(url)
            let owned = await HostGate.shared.acquire(key, maxWait: gateWait)
            let ok = await portOpen(url, timeout: 0.8)
            if owned { await HostGate.shared.release(key) }
            return ok ? .alive : .dead
        }
        return await HeadProbe.shared.judge(url, timeout: httpTimeout, gateWait: gateWait)
    }

    /// 探活的分组键：同一个 host:port 算作同一台机器
    static func hostKey(_ url: String) -> String {
        guard let u = URL(string: url), let h = u.host, !h.isEmpty else { return url }
        if let p = u.port { return "\(h):\(p)" }
        return h
    }

    /// 同一台机器同一时刻只放一个探活请求，不同机器照旧并行。
    ///
    /// 为什么必须加这道闸：实测那个辽宁组播代理（116.2.161.99:4010）一台机器上
    /// 挂了 31 条源，进区预热会同时打它 3~5 路 —— 并发 8 时 14 条里丢了 7 条，
    /// 串行重测 13 条全是活的（同一个地址在一组判活、另一组判死，铁证是挤的）。
    /// 被挤掉的那条起播时还要再试一遍，用户体感就是「点开慢、先黑一下」。
    /// 拿到独占返回 true（用完必须 release）；等满仍拿不到就返回 false 直接放行，
    /// 宁可按「慢」处理，也不能把播放卡在排队上。
    actor HostGate {
        static let shared = HostGate()
        private var busy: Set<String> = []
        /// 每台机器上一次请求结束的时刻
        private var lastDone: [String: Date] = [:]

        /// 同一台机器两次探测之间至少留这么久。
        ///
        /// 实测（2026-12-23）：成人区那两台直连源站 88.212.7.11 / 31.43.191.125:8080
        /// **不只限并发，还限频率**——慢慢一条一条测，清单 0.35 秒 200、分片 2 秒 4.8MB 全正常；
        /// 连着密集打十几条，它就开始回 502 / 403，整台机器一起瘫。
        /// 停手 60~75 秒，什么都不用改，全部自己恢复。
        ///
        /// 所以「同时只放一个」还不够，两次之间必须留间隔，否则串行地连发照样把它打死。
        /// 用户日志里那片 502 就是这么来的：进区预热对本区 26 台按候选顺序连打，
        /// 同一台机器上 7 个台、每台 3 条源 = 二十来次连发。
        private let gap: Double = 0.5

        func acquire(_ key: String, maxWait: Double) async -> Bool {
            let deadline = Date().addingTimeInterval(maxWait)
            while true {
                if !busy.contains(key) {
                    if let last = lastDone[key] {
                        let need = gap - Date().timeIntervalSince(last)
                        if need > 0 {
                            if Date().addingTimeInterval(need) > deadline { return false }
                            try? await Task.sleep(nanoseconds: UInt64(need * 1_000_000_000))
                            if Task.isCancelled { return false }
                            continue
                        }
                    }
                    busy.insert(key)
                    return true
                }
                if Task.isCancelled { return false }
                if Date() >= deadline { return false }
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }

        func release(_ key: String) {
            busy.remove(key)
            lastDone[key] = Date()
        }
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
