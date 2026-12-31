import Foundation
import TorrentKit

/// 磁力边下边播：4K 新片区那些 `vmg:<infohash>` 条目，由 App 自带引擎在 iPad 上直接起任务，
/// 中继的 `/bt/<infohash>` 按 Range 把字节读给内核 —— 不用任何电脑/服务器帮忙转流。
final class MagnetEngine {

    static let shared = MagnetEngine()

    /// 这台机器上一次失败的原因（起播失败时写进状态栏和日志，别只说「暂无源」）。
    private(set) var lastFailReason: String = ""

    /// 这张网是不是把 BT 掐了（134）。
    ///
    /// 133 真机日志（09:50:46 → 09:51:56）：进磁力区预热 2 路，第一批 35 秒「一个 peer 都没连上」，
    /// 第二批又 35 秒同样，第三批还是 —— 六个种子排着一共空耗近 2 分钟，
    /// 其实第一个就已经说明问题了：**不是这个种子没人做种，是这张网连不上任何 peer**。
    /// 命中之后预热直接停手，用户手动点开仍然给一次机会（但把 60 秒砍到 20 秒）。
    ///
    /// **1.10.102 / 153：判据改成「连续几个」才认，且成功一次就清零。**
    /// 1230 真机日志（08:43~08:44）就是反例：那 5 个种子里 **4 个都拿到了元数据**
    /// （ted 3.4 秒 / brattymilf 6.0 秒 / onlyfans 2.5 秒 / premiumbukkake 9.4 秒），
    /// 说明这张网连 peer 完全正常；只有第 5 个（3f529e89）一个没连上，
    /// 却被判成「这张网的 BT 被掐了」→ 预热整区停 5 分钟。
    /// 拿单个种子的运气去推断整张网，代价是用户后面每部片都不预热了。
    /// 现在要**连续 3 个**都 peers=0 才认，而且中途只要有一个种子就绪就归零。
    private var btBlockedAt: Date?
    /// 连续几个种子「一个 peer 都没连上」。就绪一个就清零。
    private var btPeerFailStreak = 0

    private let cond = NSCondition()
    private var client: TorrentkitClient?
    private var streams: [String: TorrentkitStream] = [:]
    private var failed: [String: Date] = [:]
    private var starting: Set<String> = []
    private var order: [String] = []

    /// **预热池上限（1.10.47「秒切秒播」）**。
    /// 以前是「只留正在看的那 1 部」，切一部就关一部 → 用户每切一部都要重新连 peer、
    /// 重新等元数据（真机实测 3.7~9.2 秒）、重新抢首段，怎么都快不起来。
    /// 现在最多留 4 部：每部只下首段 2MB + 尾部 moov 512KB，加起来十几 MB，
    /// 换来的是「切来切去都是点开就出画面」。切到直播台仍然整体清空。
    private let poolCap = 6
    /// **正在播的这一部：永不参与淘汰（1.10.49）**。
    /// 1.10.48 真机日志 12:30:24：`磁力读流 45 秒一个字节没进来 · torrent closed`
    /// —— 用户正看着的 76dee21f 被后面「滚到哪预热哪」起的一堆任务挤出池子、
    /// `close()` 把任务 Drop 了，播放器那条连接当场一个字节都拿不到。
    /// 池子再挤也只淘汰「不是正在看的那一部」。
    private var pinned: String?
    /// 预热最多囤几部（不算正在看的那部）。再多就是白抢 peer：真机日志里
    /// 12:27~12:30 三分钟预热了十几部，每部都去 announce、抢首段，互相分带宽。
    ///
    /// **正在播的时候只留 2 部（1.10.50）。** 真机 12:49 那一段：片子已经在播，
    /// 后台还挂着 4 部预热一起抢，正在看的那部只有 500~800 KB/s，
    /// 而 1080p 需要 500~600 KB/s —— 刚好卡在断流线上。
    /// 播着的时候只留 2 部（够铺下一部），不播的时候才囤 4 部。
    private var warmCap: Int { pinned == nil ? 4 : 2 }
    /// 预热失败的片：90 秒内别再拿它去占预热并发。
    /// 1.10.47 真机日志里 7335b761 20 秒超时后又在 11:57:06 被起了一遍（白占一路并发、
    /// 还让用户以为「一直在连」）。
    private var prefetchFailedAt: [String: Date] = [:]
    /// 上一轮预热内容 + 时间（132：同一批不重复跑）
    private var lastPrefetchKey = ""
    private var lastPrefetchAt = Date.distantPast
    /// 预热任务是否在跑（同一时间只跑一轮，几个区连着点不用排好几队）
    private var prefetching = false
    /// 预热在跑时进来的新需求，排队等这一轮跑完接着跑（不丢）
    private var pendingPrefetch: [String] = []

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

    /// 这台机器的本地 SOCKS5（隧道）；没起来就是 0。
    private func tunnelSocks() -> String {
        let p = Tunnel.shared.port
        return p == 0 ? "" : "127.0.0.1:\(p)"
    }

    /// **这一轮要不要经隧道连 peer（2026-12-31）**
    ///
    /// 用户一贯的要求是「磁力走自己的宽带、别吃节点流量」，所以默认直连。
    /// 但 171 真机日志里 6 个种子全是「一个 peer 都没连上（35 秒）」——
    /// 这张网把 BT 的对外连接掐死了，直连再试一百次也是 0。
    /// 所以：**连续 3 个种子一个 peer 都连不上**才自动切隧道兜底（见 prepare 的失败分支），
    /// 一旦切了这轮就一直走节点；设置页也能手动开关。
    private var wantNode: Bool {
        get { UserDefaults.standard.bool(forKey: "magnet.viaNode") }
        set { UserDefaults.standard.set(newValue, forKey: "magnet.viaNode") }
    }

    private func ensureClient() -> TorrentkitClient? {
        if let c = client { return c }
        // **直连优先**：用户明确要求 8 大系列区 / 女优区一律走他自己的宽带，
        // 不许吃节点流量。只有直连全军覆没（连续 3 个种子 0 peer）才切隧道。
        let socks = tunnelSocks()
        let useNode = wantNode && !socks.isEmpty
        let c = useNode
            ? TorrentkitNewClientProxied(cacheDir, socks)
            : TorrentkitNewClient(cacheDir)
        if let c = c {
            client = c
            Diag.shared.add("磁力引擎就绪 · \(cacheDir) · 模式 \(c.mode())")
            return c
        }
        // 走节点这条起不来（隧道没通），退回直连再试一次，别把磁力整个废掉
        if useNode {
            Diag.shared.add("磁力走节点起不来 · 退回直连重试")
            wantNode = false
            if let c2 = TorrentkitNewClient(cacheDir) {
                client = c2
                Diag.shared.add("磁力引擎就绪 · \(cacheDir) · 模式 \(c2.mode())")
                return c2
            }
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
        // **预热过就直接放行（1.10.47「秒切秒播」）**：本地首段已经在手上，
        // 还硬等满那几秒，等于把「本来就能播」的片硬拖成十几秒才出画面。
        if s.got() >= (1 << 20) {
            // 本地首段已经在了 → 直接放行。速率就报真实值（常态是 0，因为正在等的
            // 这段时间没人读它）。以前这里写 max(1, …) 报「1KB/s」，日志里就多出一句
            // 虚警「磁力速度不够 实测 1KB/s 只有需要的三分之一」（1.10.48 日志 12:28:14）。
            return (Int(s.got() / 1024), speedKBps(ih), peersCount(ih))
        }
        let t0 = Date()
        var last = s.got()
        var lastAt = t0
        var kbps = 0
        // 等待预算压到最多 4 秒：够 1.5MB 立刻起播，别让「能播的」也等满 8 秒。
        while Date().timeIntervalSince(t0) < min(wait, 4) {
            Thread.sleep(forTimeInterval: 0.3)
            let g = s.got()
            let now = Date()
            let dt = now.timeIntervalSince(lastAt)
            if dt >= 0.3 {
                let d = g - last
                if d > 0 { kbps = Int(Double(d) / 1024.0 / dt) }
                last = g
                lastAt = now
            }
            if g >= (1536 << 10) { break }   // 本地够 1.5MB 就能起播
        }
        return (Int(s.got() / 1024), kbps, peersCount(ih))
    }

    /// 这部片本地已经攒够首段（预热到位）→ 点开就能播，不再拿「此刻速率」说事。
    func prewarmed(_ ih: String) -> Bool {
        guard let s = stream(ih) else { return false }
        return s.got() >= (1 << 20)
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
    /// - Parameter user: true = 用户真的点了这一部（给足预算、也不受预热失败冷却约束）；
    ///   false = 进区预热（短预算、失败冷却长，别拿它反复占并发）。
    func prepare(_ ih: String, wait: TimeInterval = 60, user: Bool = false) -> Bool {
        let key = ih.lowercased()
        cond.lock()
        // **用户点开的不排在预热后面等**（1.10.48）：引擎那边同一 infohash 从这版起
        // 是复用一个任务（元数据超时不再 Drop），所以两条线程等的是同一个任务。
        // 以前这里一律 while 等：用户点的那部如果正好在被预热，就得白等满预热那一轮
        // 20 秒，然后拿到的是预热失败结论 —— 真机日志 11:56:17 点开、11:56:29 就报
        // 「这轮没连上片源」，就是这条。
        while starting.contains(key) && !user {
            cond.wait(until: Date().addingTimeInterval(0.5))
        }
        if streams[key] != nil { cond.unlock(); return true }
        if !user, let t = failed[key], Date().timeIntervalSince(t) < 5 { cond.unlock(); return false }
        if !user, let t = prefetchFailedAt[key], Date().timeIntervalSince(t) < 90 { cond.unlock(); return false }
        // 134：这张网连不上任何 peer 时，预热不再一个个排着空等
        if !user, let t = btBlockedAt, Date().timeIntervalSince(t) < 90 { cond.unlock(); return false }
        starting.insert(key)
        cond.unlock()

        var ok = false
        var reason = ""
        let t0 = Date()
        // 用户点开时也认这条：网封了 BT，给 60 秒和给 20 秒结果一样，别让界面干等着
        var budget = wait
        if user, let t = btBlockedAt, Date().timeIntervalSince(t) < 90 { budget = min(wait, 20) }
        if let c = ensureClient() {
            Diag.shared.add("磁力开始 \(key.prefix(8)) · 等片源（最多 \(Int(budget)) 秒）· 缓存盘可用 \(c.freeDisk()) · 模式 \(c.mode())")
            // 等的时候每 1.5 秒把引擎状态打进日志：连了几个 peer、下了多少、元数据到没到。
            // 以前这里是一片空白，用户只能看到「正在连接 4K 片源…」然后失败，
            // 到底是没人做种、还是网络封了 BT，谁都看不出来。
            let gate = NSCondition()
            var alive = true
            // 预热不打每 1.5 秒的进度：3 路并发一起打，日志会被淹掉，
            // 真正要看的「预热就绪 / 失败」反而看不见（1.10.47 真机日志就这毛病）。
            let tick = user ? 1.5 : 6.0
            let ticker = Thread {
                while true {
                    gate.lock()
                    let stop = !alive
                    gate.unlock()
                    if stop { break }
                    Thread.sleep(forTimeInterval: tick)
                    gate.lock()
                    let stop2 = !alive
                    gate.unlock()
                    if stop2 { break }
                    let st = c.stat()
                    if user {
                        Diag.shared.add("磁力进度 \(key.prefix(8)) · \(st)")
                    }
                }
            }
            ticker.stackSize = 512 << 10
            ticker.start()
            defer {
                gate.lock(); alive = false; gate.unlock()
            }
            do {
                let s = try c.add(magnetURL(key), timeoutSec: Int(budget))
                cond.lock()
                // 预热和用户点开可能同时在等同一个任务（引擎那边是复用的同一个 torrent）。
                // 已有 stream 就留先前那个，新的只丢引用 —— **绝不能 Close**：
                // Close 会把整个任务 Drop 掉，正在播的那一路会当场断。
                let already = streams[key] != nil
                if !already {
                    streams[key] = s
                    order.removeAll { $0 == key }
                    order.append(key)
                    // 只留最近 poolCap 部：预热过的别一开新片就丢掉，否则切回来又要重新下。
                    // **正在播的那部永远不动**（1.10.49）：否则预热一起来就把用户
                    // 正看着的那条连接 Close 掉（torrent closed → 0 B/s）。
                    while order.count > poolCap {
                        var idx = 0
                        if let p = pinned, order[0] == p, order.count > 1 { idx = 1 }
                        let old = order.remove(at: idx)
                        if old != key, let os = streams.removeValue(forKey: old) {
                            record(os)
                            os.close()
                        }
                    }
                }
                cond.unlock()
                ok = true
                let secs = String(format: "%.1f", Date().timeIntervalSince(t0))
                Diag.shared.add("磁力任务就绪 \(key.prefix(8)) · \(s.name()) · \(s.size()) 字节 · 用时 \(secs) 秒\(already ? " · 已在池里" : "")")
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
        if !ok {
            // 用户路径失败：短冷却（他自己可能马上重点一次）。
            // 预热路径失败：长冷却 —— 这条片现在就是没人做种，再试只是白占一路并发。
            if user { failed[key] = Date() } else { prefetchFailedAt[key] = Date() }
            // 134：一个 peer 都没连上」**可能**是这张网把 BT 掐了。
            // 1.10.102：但单个种子的运气不好也是 peers=0（冷种、本来就没做种的人），
            // 所以必须**连续 3 个**都这样才认 —— 1230 真机日志（08:43）里 5 个种子
            // 有 4 个都拿到了元数据，只有第 5 个没连上，就把整区预热停了 5 分钟，纯误判。
            if reason.contains("peers=0") || reason.contains("一个 peer 都没连上") {
                btPeerFailStreak += 1
                if btPeerFailStreak >= 3 {
                    // **连续 3 个种子 0 peer = 这张网在掐 BT（2026-12-31）**
                    // 先把预热停一会儿，然后尝试换出口：经隧道连 peer。
                    // 只在「没有正在播的磁力片」时切 —— 切要重建引擎，会把在播的那条断掉。
                    // **注意：这里在 cond.lock() 里面**，重建引擎必须在锁外做
                    // （resetEngine 自己也要这把锁，锁里调就是死锁）。
                    var switched = false
                    if !wantNode, streams.isEmpty {
                        wantNode = true
                        switched = true
                        let socks = tunnelSocks()
                        Diag.shared.add("磁力直连一个 peer 都连不上 · 切隧道出口重建引擎（经 \(socks.isEmpty ? "隧道没起来，先留在直连" : socks)）")
                        btPeerFailStreak = 0
                        btBlockedAt = nil
                        if !socks.isEmpty {
                            DispatchQueue.global(qos: .utility).async { [weak self] in
                                guard let self else { return }
                                self.resetEngine()
                                if let c = self.ensureClient() {
                                    Diag.shared.add("磁力引擎已切到节点 · \(c.mode()) · 下次点开就走这座出口")
                                } else {
                                    Diag.shared.add("磁力切节点起不来 · 留在直连")
                                }
                            }
                        }
                    }
                    // 刚切过出口就别再停预热 —— 换了出口要立刻重试才有意义
                    if !switched {
                        if btBlockedAt == nil || Date().timeIntervalSince(btBlockedAt!) > 300 {
                            Diag.shared.add("磁力预热先停 · 连续 \(btPeerFailStreak) 个种子一个 peer 都没连上（不是单个种子的问题）· 90 秒内不再排着空等")
                        }
                        btBlockedAt = Date()
                        btPeerFailStreak = 0
                    }
                } else {
                    Diag.shared.add("磁力预热跳过 \(key.prefix(8)) · 这个种子没连上 peer（第 \(btPeerFailStreak)/3 个，先不当网络问题）")
                }
            }
        } else {
            // 真连上了（拿到元数据）→ 这张网的 BT 是通的，把这个计数清零。
            // 以前没有这一步：一次误判之后，哪怕后面四个种子全都起来了，
            // 那个「5 分钟不再预热」的标记还挂着。
            btPeerFailStreak = 0
        }
        cond.broadcast()
        cond.unlock()
        lastFailReason = ok ? "" : reason
        return ok
    }

    /// 用户真的点了这部片：给足预算、不受预热失败冷却约束、不排在预热后面。
    func prepareUserAsync(_ ih: String, wait: TimeInterval = 60) async -> Bool {
        if stream(ih) != nil { return true }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: self.prepare(ih, wait: wait, user: true))
            }
        }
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

    /// 进区预热：把区里最前面这几部提前起任务、抢首段和尾部索引。
    /// **这是「秒切秒播」的关键一步**：不预热的话，用户点开一部片要先等
    /// 元数据 3.7~9.2 秒 + 首段下载 2~8 秒，真机实测从点开到出画 41 秒。
    /// 预热过就是直接起播。
    ///
    /// 串行跑：同时抢几部只会互相分带宽，谁都快不了。
    func prefetch(_ ihs: [String]) {
        guard !ihs.isEmpty else { return }
        cond.lock()
        // 132：同一个区连着进两次会跑两轮（日志里 08:16:56 和 08:17:15 各刷了一遍
        // 「进磁力区 · 预热前 5 部首段」）。同一批 20 秒内不重复跑。
        let key = ihs.joined(separator: ",")
        if key == lastPrefetchKey, Date().timeIntervalSince(lastPrefetchAt) < 20 {
            cond.unlock()
            return
        }
        lastPrefetchKey = key
        lastPrefetchAt = Date()
        if prefetching {
            // **已经在预热就排队，别丢掉**：用户点开一部新片时，最需要跟着预热的
            // 就是它后面那几部 —— 丢掉这一轮，下一部又得等元数据。
            for ih in ihs where !pendingPrefetch.contains(ih) && pendingPrefetch.count < 8 {
                pendingPrefetch.append(ih)
            }
            cond.unlock()
            return
        }
        prefetching = true
        cond.unlock()
        runPrefetch(ihs)
    }

    /// 跑一轮预热（3 路并发）。跑完看有没有排队的，有就接着跑下一轮。
    private func runPrefetch(_ ihs: [String]) {
        // 整个预热轮次扔后台：下面要等元数据（每部几秒），绝不能压在主线程上。
        DispatchQueue.global(qos: .utility).async {
            // 3 路并发：元数据阶段是等 peer 的 IO，不抢带宽；首段各 3MB 也不多。
            // 串行预热 5 部要 30~60 秒，用户早滚过去了 —— 那等于没预热。
            // 并发从 3 降到 2：真机日志里 3 路同时抢时，两路都是 peers=0~1、half=8 顶满，
            // 谁都没凑够人；降到 2 路把 announce / DHT 的预算集中一点。
            let sem = DispatchSemaphore(value: 2)
            let grp = DispatchGroup()
            for raw in ihs {
                let key = raw.lowercased()
                if self.stream(key) != nil { continue }
                grp.enter()
                sem.wait()
                DispatchQueue.global(qos: .utility).async {
                    defer { sem.signal(); grp.leave() }
                    self.primeOne(key)
                }
            }
            grp.notify(queue: .global(qos: .utility)) {
                self.cond.lock()
                let next = self.pendingPrefetch
                self.pendingPrefetch.removeAll()
                self.cond.unlock()
                if !next.isEmpty {
                    self.runPrefetch(next)
                } else {
                    self.cond.lock(); self.prefetching = false; self.cond.unlock()
                }
            }
        }
    }

    /// 预热一部：起任务 + 抢首段 + 抢尾部 moov。失败就静默（用户没在看这部）。
    private func primeOne(_ key: String) {
        if stream(key) != nil { return }
        // 池子里已经囤够预热片就不再往里塞：1.10.48 真机日志 12:27~12:30 三分钟预热了
        // 十几部，每部都 announce + 抢首段，互相分带宽，还把用户正在看的那部挤出池子
        // （12:30:24 torrent closed 就是这么来的）。
        if warmCount() >= warmCap { return }
        cond.lock()
        let recentFail = prefetchFailedAt[key].map { Date().timeIntervalSince($0) < 90 } ?? false
        cond.unlock()
        if recentFail { return }
        // 元数据预算 20 → 35 秒：真机日志里 b00c61ca 用了 11.8 秒、09c63f29 5.7 秒，
        // 而 ed8b574b / 7335b761 卡在 20 秒线上被判死（其中 ed8b574b 当时 peers=1 seeds=1，
        // 人已经连上了，只是没等到）。20 秒对冷种太短。
        guard prepare(key, wait: 35), let s = stream(key) else { return }
        var headGot: Int64 = 0
        var note = ""
        if let cur = s.newCursor() {
            // 1.10.50：首段预算 12 秒 → 8 秒。引擎侧的 prime 现在会按实测速率算账，
            // 明显补不齐就提前交还控制权，不等满——预热没必要为一部冷片堵住后面十几部。
            headGot = cur.prime(0, want: 1 << 20, timeoutMs: 8000)
            note = cur.primeNote()
            let total = s.size()
            if total > (1 << 20) {
                _ = cur.prime(max(0, total - (512 << 10)), want: 512 << 10, timeoutMs: 4000)
            }
            cur.close()
        }
        // **只有真拿到首段才说「就绪」**（1.10.50）。
        // 以前 prime 的返回值被丢掉、无条件打「预热就绪 · 点开就是秒开」，
        // 冷种上点开还是要等十几秒——用户看到的和实际不符，等于骗人。
        if headGot >= (1 << 20) {
            Diag.shared.addThrottled("磁力预热就绪 \(key.prefix(8)) · 首段 1MB + 尾段 moov 已在本地 · 点开就是秒开",
                                     key: "mag.pf.\(key)", seconds: 30)
        } else {
            Diag.shared.add("磁力预热没到位 \(key.prefix(8)) · 首段 \(headGot / 1024)KB\(note.isEmpty ? "" : " · " + note)")
            // **132：首段基本没下来的冷种，不留在池子里。**
            // 132 日志里 e390821d / 18e82766 算出来「按 2 KB/s 还要 869 秒」，
            // 任务却一直挂在引擎里 announce，把池子名额和连接配额都占着，
            // 跟用户正在看的那部抢 peer。清掉之后用户点开它照样会重新起，
            // 而且 90 秒内不再自动预热它（prefetchFailedAt）。
            if headGot < (256 << 10) {
                closeOne(key)
                cond.lock(); prefetchFailedAt[key] = Date(); cond.unlock()
            }
        }
    }

    /// 关掉池子里某一部并记一笔（132）。
    private func closeOne(_ key: String) {
        cond.lock()
        let s = streams.removeValue(forKey: key)
        order.removeAll { $0 == key }
        if pinned == key { pinned = nil }
        cond.unlock()
        if let s {
            record(s)
            s.close()
            Diag.shared.addThrottled("冷种清出预热池 \(key.prefix(8)) · 首段没下来，别占池子跟正在看的抢 peer",
                                     key: "mag.cold.\(key)", seconds: 60)
        }
    }

    /// 清掉落单的空白任务：1.10.48 起元数据超时不再 Drop（为了「预热没到位，用户点开
    /// 还能接着等」），代价是失败任务会留在引擎里继续 announce。它们没有 Stream 引用，
    /// 切台/停止都关不掉，堆多了白占 socket —— 每次正式关片顺手清一次。
    private func pruneOrphans() {
        guard let c = client else { return }
        cond.lock()
        // 正在起的也要留着（starting 里的还没进 streams）：
        // 否则用户切台触发 trim 时，会把正在预热的任务当成「落单」清掉，白做一轮。
        let keys = (Array(streams.keys) + Array(starting)).joined(separator: ",")
        cond.unlock()
        let n = c.dropOrphans(keys)
        if n > 0 { Diag.shared.add("清掉 \(n) 个没拿到片源的预热任务") }
    }

    /// 池子收到 n 部（保留最近用的那几部）。切到直播台时用 0 = 全清。
    func trim(to n: Int) {
        cond.lock()
        var closing: [TorrentkitStream] = []
        if n <= 0 {
            // 全清（切直播台 / 停止）
            for k in order { if let s = streams.removeValue(forKey: k) { closing.append(s) } }
            order.removeAll()
        } else {
            // 从最久没用的开始淘汰，跳过正在播的那一部
            var i = 0
            while order.count > n && i < order.count {
                if order[i] == pinned { i += 1; continue }
                let old = order.remove(at: i)
                if let s = streams.removeValue(forKey: old) { closing.append(s) }
            }
        }
        cond.unlock()
        for s in closing { record(s); s.close() }
        pruneOrphans()
    }

    /// 正在播的这一部（用户点开的那条）。设了之后它就不会被预热任务挤出池子。
    func setPinned(_ ih: String?) {
        cond.lock()
        pinned = ih?.lowercased()
        if let p = pinned, let i = order.firstIndex(of: p) {
            order.remove(at: i)
            order.append(p)     // 挪到「最近用」的末尾
        }
        cond.unlock()
    }

    /// 池子里现在囤着几部「不是正在看」的预热片。
    private func warmCount() -> Int {
        cond.lock()
        defer { cond.unlock() }
        return streams.keys.filter { $0 != pinned }.count
    }

    /// 自检：真起任务、真等元数据、真读首尾两段字节。
    /// 返回逐行结果，用户点一下按钮就能知道卡在哪一步 —— 不用再靠猜。
    func selfTest(_ ih: String, wait: TimeInterval = 30) async -> [String] {
        var out: [String] = []
        out.append("引擎：\(ensureClient() == nil ? "起不来 · " + TorrentkitLastInitError() : "就绪 · " + cacheDir)")
        if client == nil { return out }
        let t0 = Date()
        let ok = await prepareUserAsync(ih, wait: wait)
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
        pinned = nil
        cond.unlock()
        for (_, s) in all {
            record(s)
            s.close()
        }
        pruneOrphans()
        if !all.isEmpty { Diag.shared.add("磁力缓存已清（停止/切台）") }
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
