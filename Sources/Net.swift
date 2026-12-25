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
        let key = hostKey(url)
        // 这台机器刚回过 403/509：冷却期里一次都不打（再打只会把封禁续期）。
        // 返回「不确定」，不判死、不进黑名单 —— 解封后照常能播。
        if await HostGate.shared.penalized(key) { return .unknown }
        // **播放优先（2026-12-25）**：这台机器上已经有真实播放/清单/分片连接在占着，
        // 或者刚被我们自己挤满过 → 这一次探活**一次都不打**，直接按「不确定」放行。
        //
        // 实测那两个面板（`2k` origin / `15.204.105.50`）的配额只有 1~2 条：
        // 播放一条常驻，探活再插一条就是 403，而 403 一封好几分钟 ——
        // 用户日志里「探 N 条 → 0 条有数据」之后的整区全黑，就是这么自己敲出来的。
        if HostConn.shared.liveCount(key) >= 1 || HostConn.shared.crowded(key) { return .unknown }
        // 这台机器本轮已经「连着 3 台都探不出结论」：不再敲它。
        // 实测（2026-12-25 用户日志）：8 台里 7 台都是「探 N 条 → 0 条有数据」，
        // 探活一个结论都没给出，却把 15.204.105.50 那个面板敲成了 403（一封好几分钟）。
        // 拿不到结论的探活不但没用，还在制造故障。
        if await HostGate.shared.probeMuted(key) { return .unknown }
        if isRaw(url) {
            let owned = await HostGate.shared.acquire(key, maxWait: gateWait)
            let ok = await portOpen(url, timeout: 0.8)
            if owned { await HostGate.shared.release(key) }
            await HostGate.shared.noteVerdict(key, ok ? .alive : .dead)
            return ok ? .alive : .dead
        }
        let v = await HeadProbe.shared.judge(url, timeout: httpTimeout, gateWait: gateWait)
        await HostGate.shared.noteVerdict(key, v)
        return v
    }

    /// 探活的分组键：同一个 host:port 算作同一台机器
    static func hostKey(_ url: String) -> String {
        guard let u = URL(string: url), let h = u.host, !h.isEmpty else { return url }
        if let p = u.port { return "\(h):\(p)" }
        return h
    }

    /// 一台源站机器上「此刻真实挂着几条连接」的**全局一本账**。
    ///
    /// **为什么原来那道闸不够（2026-12-25 实测）**：`HostGate` 只管「探活别互相撞」，
    /// 它看不见播放——于是同一台面板上会出现：播放常驻 1 条 + 探活 1 条 + 清单刷新 1 条 +
    /// 分片预取 1 条 = 同时 4 条。实测那个 2k 面板（`2k.tstvs.com` → 185.245.0.223）
    /// 账号 `max_connections=1`：
    /// ```
    /// 单条 15 秒：200 / 20,031,836 B（≈10.7 Mbps）
    /// 并发 2 条：一条 200，另一条 403，0.4 秒就回
    /// 并发 4 条：2 条 200，2 条 403
    /// ```
    /// 台湾成人那台（`15.204.105.50`）也是一秒三次就 403、一封好几分钟。
    ///
    /// 所以 403/509 里有一半不是「源烂了」，是**我们自己把它连接数打满了**。
    /// 这种情况下换源是彻底错的：换源 = 再开一条新连接，配额更紧 → 403 更多 →
    /// 用户看到的就是「切台后第一条不通、来回在第一第二条之间走、整区全黑」。
    ///
    /// 这本账跨模块共用（裸流播放 / 清单 / 分片 / 探活），谁开真实连接谁记账，
    /// 上限按机器实测值（默认 2，实测只容 1 条的降到 1）。
    final class HostConn: @unchecked Sendable {
        static let shared = HostConn()

        private let lock = NSLock()
        /// 每台机器的上限（按 host:port 记，也就是「真实的那条 TCP 打到哪」）
        private var capByHost: [String: Int] = [:]
        /// 此刻占着的条数
        private var live: [String: Int] = [:]
        /// 内核直连播放占的那格，单独记（见 holdLive）。不能用 live 混记：
        /// 混记之后「租约到期归零」会把中继手里真实在飞的那几条一起抹掉。
        private var direct: [String: Int] = [:]
        /// 直连那格最后一次确认还在播的时刻
        private var directAt: [String: Date] = [:]
        /// 直连名额的租约（秒）。内核只有一条 TCP，正常播放会每几秒被续一次；
        /// 30 秒没续就是那条路径没归还，账必须自己归零。
        private static let directLeaseSec: Double = 30
        /// 最近一次「因为满了被拒」的时刻（3 秒内算刚撞过，探活别再打）
        private var deniedAt: [String: Date] = [:]

        /// 已经实测「同时只容得下一条」的机器。
        ///
        /// `2k.tstvs.com` 的门户只是 Cloudflare 壳，302 到真实 origin `185.245.0.223`；
        /// `185.245.0.3` 是它另一台流媒体机；`15.204.105.50` 是台湾成人那批唯一活着的面板
        /// （实测 1 秒 3 次就 403、停手 6 分钟还 403）。
        private static let single: Set<String> = [
            "2k.tstvs.com", "185.245.0.223", "185.245.0.3", "15.204.105.50"
        ]

        static func norm(_ key: String) -> String {
            key.split(separator: ":").first.map(String.init)?.lowercased() ?? key.lowercased()
        }

        func cap(_ key: String) -> Int {
            let n = Self.norm(key)
            lock.lock(); defer { lock.unlock() }
            if let c = capByHost[n] { return c }
            let c = Self.single.contains(n) ? 1 : 2
            capByHost[n] = c
            return c
        }

        /// 此刻这台机器上占着几条
        func liveCount(_ key: String) -> Int {
            let n = Self.norm(key)
            lock.lock(); defer { lock.unlock() }
            return (live[n] ?? 0) + directCount(n)
        }

        /// 没有余量了（播放正在占着）
        func saturated(_ key: String) -> Bool {
            liveCount(key) >= cap(key)
        }

        /// 这台 403 是不是「我们自己撞出来的」：账上已经不止一条在飞（>1）
        func selfClash(_ key: String) -> Bool {
            liveCount(key) > 1
        }

        /// 实测配额比账上更小（撞了 403）：永久降到 1 条。
        func shrink(_ key: String) {
            let n = Self.norm(key)
            lock.lock()
            capByHost[n] = 1
            lock.unlock()
        }

        /// 占一个名额。`wait` 秒内拿不到就返回 false —— 调用方照旧放行（软限制）：
        /// 宁可让面板偶尔被多打一下，也绝不能把起播卡在排队上。
        @discardableResult
        func acquire(_ key: String, wait: Double = 0) -> Bool {
            let n = Self.norm(key)
            let deadline = Date().addingTimeInterval(wait)
            while true {
                lock.lock()
                let limit = capByHost[n] ?? (Self.single.contains(n) ? 1 : 2)
                capByHost[n] = limit
                let now = live[n] ?? 0
                if now < limit {
                    live[n] = now + 1
                    lock.unlock()
                    return true
                }
                deniedAt[n] = Date()
                lock.unlock()
                if Date() >= deadline { return false }
                usleep(30_000)
            }
        }

        func release(_ key: String) {
            let n = Self.norm(key)
            lock.lock()
            live[n] = max((live[n] ?? 1) - 1, 0)
            lock.unlock()
        }

        /// **强制记一条：连接已经真实存在，账必须如实反映。**
        ///
        /// 和 `acquire` 的区别是「要不要申请名额」：`acquire` 拿不到就放行不占，
        /// 这个是「内核已经在连了，你占不占都改变不了事实」—— 不记的后果是账上看空着，
        /// 探活/清单以为没人用，照打；而面板 `max_connections=1`，一打就 403。
        ///
        /// 这就是 1.10.23 那本账最后漏掉的一格：**不进中继、由内核直接连的那批**
        /// （`.ts` / `.flv` 面板直链，`Relay.needsRelay` 返回 false 的那些）。
        /// 中继拉上游会记账，内核自己也拉一条同样的 TCP，却一分钱不记 ——
        /// 于是「有播放就不探活」那条规则对这批台完全失效。
        func holdLive(_ key: String) {
            let n = Self.norm(key)
            lock.lock()
            direct[n] = (direct[n] ?? 0) + 1
            directAt[n] = Date()
            lock.unlock()
        }

        /// 播放还在继续，续一下租约（换源/重载同一条地址时调）。
        ///
        /// **为什么要租约（2026-12-25 真机日志）**：直连那格是靠 `Player.stop()` 归还的，
        /// 而「这台所有候选都不通，停在这里等用户操作」那条路径**从不调 stop** ——
        /// 最后一轮 `load` 占的那一条就永远挂着。
        /// 日志里的铁证：Dusk 两条候选已经全判不通、屏幕上根本没有台在播，
        /// 紧接着却打出 `面板并发已被播放占满，清单先用手上这份 · c`。
        /// 账上看还有播放在占，于是之后每一台的新清单刷新都被主动跳过 ——
        /// 拿的都是旧清单，切什么台都起不来，直到 App 重启。
        /// 现在给这格加租约：30 秒没人续就当它已经没了，账自己归零。
        func touchLive(_ key: String) {
            let n = Self.norm(key)
            lock.lock()
            if (direct[n] ?? 0) > 0 { directAt[n] = Date() }
            lock.unlock()
        }

        /// 直连那格此刻真实有效的条数（超出租约的一律算 0）
        private func directCount(_ n: String) -> Int {
            guard let d = direct[n], d > 0 else { return 0 }
            if let at = directAt[n], Date().timeIntervalSince(at) < Self.directLeaseSec {
                return d
            }
            // 租约过期：这条 TCP 早就不在了（没有 stop 的路径也能自愈）
            direct[n] = 0
            return 0
        }

        /// 这台机器现在「别去惹它」：满载，或者刚在 3 秒内被我们撞满过。
        func crowded(_ key: String) -> Bool {
            let n = Self.norm(key)
            lock.lock(); defer { lock.unlock() }
            let limit = capByHost[n] ?? (Self.single.contains(n) ? 1 : 2)
            if (live[n] ?? 0) + directCount(n) >= limit { return true }
            if let d = deniedAt[n], Date().timeIntervalSince(d) < 3 { return true }
            return false
        }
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

        // MARK: 被判限流的主机（403 / 509）

        /// **2026-12-24 夜（实测，代价很大的一条）**
        /// 台湾成人那批面板（15.204.105.50）被刷狠之后回的 403 **不是「隔几秒就放行」**：
        /// 实测连打三次 → 第三次 403；停手 100 秒仍 403；停手 6 分钟**还是** 403。
        /// 也就是说面板一封就是好几分钟起步，而且这段时间里**再探一次只会把它续期**。
        ///
        /// 起播探活 / 进区预热如果还照常往上打，等于把「用户自己家的 IP」往黑名单里按，
        /// 表现出来就是整区全黑、等很久自己才好。所以这台机器一旦回 403/509，
        /// 冷却期内**一次都不再打它**，直接按「不确定」处理（不判死、不拉黑源）。
        private var penaltyUntil: [String: Date] = [:]
        private var penaltyCount: [String: Int] = [:]

        /// 这台机器现在是不是还在「被封」的冷却期里
        func penalized(_ key: String) -> Bool {
            guard let until = penaltyUntil[key] else { return false }
            if Date() < until { return true }
            penaltyUntil.removeValue(forKey: key)
            return false
        }

        /// 记一笔限流。越封越久：120 秒起，翻倍，封顶 600 秒。
        func penalize(_ key: String, base: Double = 120) {
            let n = (penaltyCount[key] ?? 0) + 1
            penaltyCount[key] = n
            let secs = min(base * pow(2, Double(n - 1)), 600)
            let until = Date().addingTimeInterval(secs)
            if let old = penaltyUntil[key], old > until { return }
            penaltyUntil[key] = until
            // 解封之后也别马上连发：这台机器的两次探测之间拉长到 4 秒
            gapByHost[key] = 4.0
            // 403/509 还说明一件事：这台机器的真实并发配额**比我们以为的小**。
            // 后面一律按「只容 1 条」算，播放占着的时候清单/探活全部让路。
            HostConn.shared.shrink(key)
        }

        /// 这台机器两次探测之间至少留多久（默认 0.5 秒；被判过限流的 4 秒）
        private var gapByHost: [String: Double] = [:]

        // MARK: 探活熔断（2026-12-25）

        /// 连着几次探活**一个结论都没给**（全是「不确定」）。
        ///
        /// 用户日志（1.10.21 / 72）里最刺眼的一组：8 台里 7 台都是
        /// 「探 N 条 → 0 条有数据 / N 条慢待试」，探活白等 0.8~1.6 秒，
        /// 结论是零，然后照旧去敲 15.204.105.50 那个面板 —— 而它一秒 3 次就回 403、
        /// 一封好几分钟。也就是说：**探活不但没帮上忙，还是把整区敲黑的元凶。**
        /// 同一台机器连着 3 次拿不到结论，本轮就不再敲它（直接按「不确定」放行，
        /// 不判死、不拉黑），等过了静音期再试一次。
        private var noVerdictRun: [String: Int] = [:]
        private var probeMuteUntil: [String: Date] = [:]

        /// 这台机器本轮是不是已经废掉的探活对象
        func probeMuted(_ key: String) -> Bool {
            guard let until = probeMuteUntil[key] else { return false }
            if Date() < until { return true }
            probeMuteUntil.removeValue(forKey: key)
            noVerdictRun[key] = 0
            return false
        }

        /// 记一次探活结论（给上面的熔断用）
        func noteVerdict(_ key: String, _ v: Verdict) {
            switch v {
            case .unknown:
                let n = (noVerdictRun[key] ?? 0) + 1
                noVerdictRun[key] = n
                if n >= 3, probeMuteUntil[key] == nil {
                    probeMuteUntil[key] = Date().addingTimeInterval(600)
                    Diag.shared.add("探活熔断：\(key) 连着 \(n) 次没给出结论，本轮不再敲它（600 秒后再试）")
                }
            default:
                noVerdictRun[key] = 0
            }
        }

        /// 起播前的「预探」额度：同一台机器 `window` 秒内只给一次。
        ///
        /// 裸流（Xtream 面板的 .ts、组播 /rtp/）的端口快探结论在上层只算「不确定」，
        /// 本来就不参与排序 —— 探它是为了提前排除「明确连不上」，一架机器探一次就够了。
        /// 台湾成人 7 台全挂在 `15.204.105.50` 上，以前点开一台就拨它一次，7 台 7 次。
        private var preProbeAt: [String: Date] = [:]

        func takePreProbe(_ key: String, window: Double = 60) -> Bool {
            if let t = preProbeAt[key], Date().timeIntervalSince(t) < window { return false }
            preProbeAt[key] = Date()
            return true
        }

        /// 每台机器最近 60 秒被探了几次（只留时间戳）。
        ///
        /// 用户「切台快」的时候，每台点开都会探 2~3 条，连着切四五台就是十几次请求
        /// 落在同一个面板上 —— 一样会把它打成 403。这个计数让探活自己降速：
        /// 一分钟内探满 6 次，这台机器后面的探测就自动拉开到 3 秒一条。
        private var recentHits: [String: [Date]] = [:]

        // MARK: 预热预算（同一个面板同时在预热几台）

        /// 一个 host 在**同一轮进区预热**里最多探几台。
        /// 台湾成人 10 台只挂在 2 个面板上，7 台一个面板 —— 原来每台 3 条候选全探，
        /// 十几秒里打同一个面板二十来次，正好把它打成 403（这就是整区全黑的起点）。
        private var heatUsed: [String: Int] = [:]

        func takeHeatSlot(_ key: String, limit: Int) -> Bool {
            let n = heatUsed[key] ?? 0
            if n >= limit { return false }
            heatUsed[key] = n + 1
            return true
        }

        func resetHeat() {
            heatUsed.removeAll()
        }

        func acquire(_ key: String, maxWait: Double) async -> Bool {
            let deadline = Date().addingTimeInterval(maxWait)
            while true {
                if !busy.contains(key) {
                    if let last = lastDone[key] {
                        let need = (gapByHost[key] ?? gap) - Date().timeIntervalSince(last)
                        if need > 0 {
                            if Date().addingTimeInterval(need) > deadline { return false }
                            try? await Task.sleep(nanoseconds: UInt64(need * 1_000_000_000))
                            if Task.isCancelled { return false }
                            continue
                        }
                    }
                    busy.insert(key)
                    // 记一笔「刚才探过这台机器」，用来判断要不要自己降速
                    var arr = (recentHits[key] ?? []).filter { Date().timeIntervalSince($0) < 60 }
                    arr.append(Date())
                    recentHits[key] = arr
                    if arr.count >= 6 {
                        gapByHost[key] = max(gapByHost[key] ?? gap, 3.0)
                    }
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
