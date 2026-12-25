import Foundation
import Combine

/// 节点体检：把「直连」和每一个节点（内置 + 订阅导入的）拿去打**清单每一个区的真实源**，
/// 每个区各自算出让怎么走（直连 / 走哪个节点），然后按主机落地（forceHost 落盘，切台立刻生效）。
///
/// 为什么要在真机上跑：机场节点域名走阿里云 GTM，只对用户所在网络回 A 记录，
/// 服务端那边解析不出来 —— 「哪个节点能打通哪一区的源」只有用户自己的网络知道。
///
/// 为什么每个区都要测：直连对台湾成人面板是「一字节不给」，对欧美面板是 403，
/// 但对大陆/央视那批直连反而是最快的（多走一跳 6.8~12Mbps 掉到 0.4~4.8Mbps）。
/// 所以不能一刀切「全走代理」或「全直连」，只能一个区一个区比。
///
/// ## 测法（1.10.37 / 88 重写，这是前面几版误判的根源）
///
/// 87 版及以前：同一个区、同一台源，**6 路并发**跑 60 个节点。这有两处硬伤：
///
/// 1. **吞吐是假的**。用户宽带是固定的，6 条流同时从同一台源拉 400KB，
///    每条测到的只是总带宽的 1/6。于是所有数字一起掉到 13~30KB/s，
///    「太慢不钉死」满屏，好节点被当成慢节点，慢节点被当成死节点。
/// 2. **把好源打成了 403**。面板按连接数/频率限流（2k 那类账号 `max_connections=1`），
///    我们自己并行打过去，槽位一秒就满 → 回 403 → 判「被面板拒」→ 强制走隧道。
///    实测：同一台 15.204.105.50 串行 200/10MB，并发 6 路全 200 —— 但那是运气，
///    2k 那种单连接账号并发必 403。
///
/// 现在改成：
/// - **不同主机可以并行（4 路），同一台源上的直连 + 所有节点一条一条串行**；
/// - **两阶段**：先小样本（16KB / 1.8 秒）快筛「这条路能不能拿到数据」，
///   再对筛出来的前 8 个做 400KB 精测量真吞吐（16KB 还在 TCP 慢启动里，量不出速度）；
/// - 直连也用同样的 400KB 口径，跟节点可比。
///
/// 判据不是延迟，是**能不能拿到真数据**：一路跟 302 → m3u8 → 真分片，
/// 分片 ≥20KB 且 200/206 才算这个方式在这个区可用（只拿到几百字节清单不算），
/// 而且**吞吐要到 80KB/s 以上才算「能看」**（540p 的底线；1080p 要 350KB/s）。
final class NodeBenchModel: ObservableObject {

    static let shared = NodeBenchModel()

    @Published var running = false
    @Published var progress = ""
    @Published var report = ""

    /// 一条代表主线（某个区的某台频道，取它最像样的那条源）
    struct Target {
        let label: String
        let host: String
        let port: UInt16
        let path: String
        /// 同一台频道名下的**其它源**。判死之前必须再过一遍：
        /// 只看一条源就下「源本身可能死了」的结论，会把好台判死——
        /// 88 版就是这么干的：辽宁都市主选那条是 120.76.248.139（上游 502），
        /// 而这台另一条（fb4wd00001 的 rtp）在播放日志里 1 秒出画面。
        var alts: [Target] = []
    }

    struct Region {
        let key: String        // 组 id（清单里的 group.id）
        let name: String
        let targets: [Target]
    }

    /// 一次「某种走法 × 某台源」的结果
    struct RunResult {
        var ok = 0            // 真拿到 ≥ 门槛 的分片
        var total = 0
        var bytes = 0
        var firstSum: Double = 0
        var firstN = 0
        var seconds: Double = 0
        var bestFirst: Double? = nil
        var listOK = 0        // 清单拿到过（200/206）
        var denied = 0        // 403：面板按来源 IP / 连接数拒（换出口可能能救）
        var noSub = 0         // 407：账号没订这个频道 / 单连接槽位被占（换出口救不了）
        var gone = 0          // 404/410：清单在、分片被上游删了（取错片或真缺片）
        var touched = 0       // 连上并回了 HTTP 头

        var avgFirst: Double? { firstN > 0 ? firstSum / Double(firstN) : nil }
        var kBps: Double { seconds > 0 ? Double(bytes) / 1024.0 / seconds : 0 }
        /// 拿到数据 **且** 够看。只有 80KB/s 以上才配叫「能看」。
        var usable: Bool { ok > 0 && kBps >= NodeBenchModel.gateKBps }
    }

    /// 能看的底线：540p 大约 100KB/s，这里取 80 留点余量。
    static let gateKBps: Double = 80

    /// 快筛样本：只用来判「这条路能不能拿到数据」，不需要量速度。
    static let quickSample = 16_000
    static let quickMin = 4_000
    /// 精测样本：400KB。这个量级才出得了真吞吐，也才跟直连可比。
    static let fullSample = 400_000
    static let fullMin = 20_000

    private let lock = NSLock()
    private var busy = false

    /// 一台代表台的容器（并发跑不同主机时各自往自己的盒子里写，不用锁全局表）
    private final class Box {
        let regionKey: String
        let regionName: String
        let target: Target
        var direct = RunResult()
        var rows: [(node: SsNode, r: RunResult)] = []
        var candidates: [SsNode] = []
        init(_ key: String, _ name: String, _ t: Target) {
            regionKey = key; regionName = name; target = t
        }
    }

    // MARK: - 区与代表台

    /// 清单里每一个「有明文 http 源」的组都算一个区，每区最多挑 3 台代表台：
    /// **主机去重**（同一台机器测三遍没意义），台按「源多的优先」排（源多说明这台上游活着），
    /// 同一台里优先 `.m3u8` 那条源（体检要跟到真分片，HLS 才走得通）。
    /// YouTube 那个组是 https，隧道里不做 TLS，自动跳过（它本来就走网关）。
    static func regions(from playlist: PlaylistDTO, perRegion limit: Int = 3) -> [Region] {
        var out: [Region] = []
        for g in playlist.groups {
            var seenHost = Set<String>()
            var targets: [Target] = []
            let channels = g.channels.sorted { $0.sources.count > $1.sources.count }
            for ch in channels {
                guard let raw = bestSourceURL(ch),
                      let u = URL(string: raw),
                      u.scheme?.lowercased() == "http",
                      let host = u.host, !host.isEmpty else { continue }
                let h = host.lowercased()
                if seenHost.contains(h) { continue }
                seenHost.insert(h)
                var path = u.path.isEmpty ? "/" : u.path
                if let q = u.query, !q.isEmpty { path += "?" + q }
                // 同台的其它源一起带上（最多 5 条），给「判死前复核」用
                var alts: [Target] = []
                for s in ch.sources {
                    guard let raw2 = s.url, !raw2.isEmpty,
                          let u2 = URL(string: raw2),
                          u2.scheme?.lowercased() == "http",
                          let h2 = u2.host, !h2.isEmpty else { continue }
                    let hh = h2.lowercased()
                    var p2 = u2.path.isEmpty ? "/" : u2.path
                    if let q2 = u2.query, !q2.isEmpty { p2 += "?" + q2 }
                    if hh == h && p2 == path { continue }
                    alts.append(Target(label: ch.name, host: hh,
                                       port: UInt16(u2.port ?? 80), path: p2))
                    if alts.count >= 5 { break }
                }
                targets.append(Target(label: ch.name, host: h, port: UInt16(u.port ?? 80),
                                      path: path, alts: alts))
                if targets.count >= limit { break }
            }
            if !targets.isEmpty {
                out.append(Region(key: g.id, name: g.name, targets: targets))
            }
        }
        return out
    }

    /// 一台台里挑一条最适合体检的源：先 `.m3u8`（且不是待探活的），再 `.m3u8`，最后才 `.ts`。
    static func bestSourceURL(_ ch: ChannelDTO) -> String? {
        let urls = ch.sources.compactMap { $0.url }.filter { !$0.isEmpty }
        let hls = urls.filter { $0.lowercased().contains(".m3u8") }
        if let v = hls.first(where: { u in
            !(ch.sources.first(where: { $0.url == u })?.probe ?? false)
        }) { return v }
        if let v = hls.first { return v }
        return urls.first
    }

    // MARK: - 实测

    /// 一种走法（node == nil 即直连）打**一台**代表台。
    static func measure(_ node: SsNode?, target: Target, budget: Double,
                        sample: Int = fullSample, minBytes: Int = fullMin) -> RunResult {
        var agg = RunResult()
        agg.total = 1
        let t0 = Date()
        let r: Tunnel.BenchStat
        if let n = node {
            r = Tunnel.shared.benchVia(n, host: target.host, port: target.port,
                                       path: target.path, budget: budget, sample: sample)
        } else {
            r = Tunnel.shared.benchDirect(host: target.host, port: target.port,
                                          path: target.path, budget: budget, sample: sample)
        }
        let dt = max(0.2, Date().timeIntervalSince(t0))
        agg.listOK = r.listOK
        agg.denied = r.denied
        agg.noSub = r.noSub
        agg.gone = r.gone
        if r.code != 0 { agg.touched = 1 }
        agg.bytes = r.bytes
        agg.seconds = dt
        if r.bytes >= minBytes, r.code == 200 || r.code == 206 {
            agg.ok = 1
            if let f = r.first {
                agg.firstSum = f; agg.firstN = 1; agg.bestFirst = f
            }
        }
        return agg
    }

    /// 两次测量合并（复测用）：任一成功就算成功，字节/耗时累加，错误分类累加。
    static func merge(_ a: RunResult, _ b: RunResult) -> RunResult {
        var m = a
        m.ok += b.ok
        m.total += b.total
        m.bytes += b.bytes
        m.seconds += b.seconds
        m.firstSum += b.firstSum
        m.firstN += b.firstN
        m.listOK += b.listOK
        m.denied += b.denied
        m.noSub += b.noSub
        m.gone += b.gone
        m.touched += b.touched
        if let f = b.bestFirst { m.bestFirst = min(m.bestFirst ?? f, f) }
        return m
    }

    /// 直连也走 400KB 同一口径 —— 直连拿 16KB 快筛数字、节点拿 400KB 精测数字，
    /// 两边不同量级去比速度，本身就不成立。
    private static func benchDirectFull(_ t: Target) -> RunResult {
        var d = measure(nil, target: t, budget: 4.0)
        if d.ok == 0 {
            Thread.sleep(forTimeInterval: 0.8)
            d = merge(d, measure(nil, target: t, budget: 4.0))
        }
        return d
    }

    /// 精测：串行一条条打，400KB 量真吞吐。失败时串行补一次（403/抖动常是一瞬间的事）。
    private static func refine(_ t: Target, _ nodes: [SsNode]) -> [(node: SsNode, r: RunResult)] {
        var out: [(node: SsNode, r: RunResult)] = []
        for n in nodes {
            var r = measure(n, target: t, budget: 4.0)
            if r.ok == 0 {
                Thread.sleep(forTimeInterval: 0.8)
                r = merge(r, measure(n, target: t, budget: 4.0))
            }
            out.append((n, r))
            Thread.sleep(forTimeInterval: 0.15)
        }
        return out
    }

    /// 每个区的第一台：直连 + **全部节点串行快筛** → 筛出来的前 8 个精测。
    private static func runHead(_ box: Box, nodes: [SsNode]) {
        box.direct = benchDirectFull(box.target)
        var quick: [(node: SsNode, r: RunResult)] = []
        for n in nodes {
            let r = measure(n, target: box.target, budget: 1.8,
                            sample: quickSample, minBytes: quickMin)
            quick.append((n, r))
            Thread.sleep(forTimeInterval: 0.1)   // 给面板留口气，别自己把槽位打满
        }
        let alive = quick.filter { $0.r.ok > 0 }.sorted { $0.r.kBps > $1.r.kBps }
        var cands = Array(alive.prefix(8)).map { $0.node }
        if cands.isEmpty {
            // 快筛样本小，可能只是没来得及给够字节；给「清单拿到了」的再补一次机会
            let maybe = quick.filter { $0.r.listOK > 0 }
                .sorted { ($0.r.avgFirst ?? 9) < ($1.r.avgFirst ?? 9) }
            cands = Array(maybe.prefix(4)).map { $0.node }
        }
        box.candidates = cands
        box.rows = refine(box.target, cands)
    }

    /// 其余台：节点列表用本区第一台筛出来的（省时间又不丢结论）。
    private static func runRest(_ box: Box, nodes: [SsNode]) {
        box.direct = benchDirectFull(box.target)
        box.rows = refine(box.target, nodes)
    }

    // MARK: - 判定

    /// 判死前复核：这台频道的**其它源**里还有没有能拿到数据的。
    /// 只看主选那一条就判死，是 88 版最冤的一条误判——
    /// 辽宁都市主选 120.76.248.139 回 502，同台的 fb4wd00001:1111/rtp 一秒出画面。
    static func otherSourceAlive(_ t: Target) -> (host: String, r: RunResult)? {
        for a in t.alts.prefix(5) {
            let r = measure(nil, target: a, budget: 2.5, sample: quickSample, minBytes: quickMin)
            if r.ok > 0 { return (a.host, r) }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return nil
    }

    struct Verdict {
        var advice: String
        /// 「最优节点」那一列显示什么。**结论里点了谁的 name，这里就必须是谁** ——
        /// 两列各算一次就会出现「最优列写 A、结论列写 B」；87 版统一了变量来源，
        /// 但「差 40KB/s 内比首字节」这一档还是能让两列分叉，现在同一个对象出。
        var picked: (node: SsNode, r: RunResult)?
        var pin: SsNode?
        var forceTunnel: Bool
        var dead: Bool
        /// 这条结论**值不值得写进配置**。
        /// 只有「拿到了数据、而且够看」才配落地；偏慢/太慢/403/抖动这些一律不落，
        /// 否则体检时用户正开着台播（带宽被分走、单连接面板槽位被占）就能把好配置冲掉。
        var land: Bool = false
    }

    /// 判据顺序（先看能不能看，再看谁更快）：
    ///   ① 直连够看、节点不够看 → 直连
    ///   ② 都够看 → 节点要快 25% 以上才值得多跳一次
    ///   ③ 只有节点够看 → 走节点（钉死这个节点）
    ///   ④ 都不够看但拿到过数据 → 走节点（不钉，记「太慢」）
    ///   ⑤ 403 → 面板按 IP / 连接数拒，换出口可能能救（有节点真拿到数据才强制走）
    ///   ⑥ 407 → 账号没订这频道 / 单连接槽位被占，换出口救不了
    ///   ⑦ 404 → 清单在、分片被上游删了，源本身坏了
    ///   ⑧ 连清单都拿不到 → 源不通
    static func decide(direct: RunResult, rows: [(node: SsNode, r: RunResult)],
                       altAlive: (host: String, r: RunResult)? = nil) -> Verdict {
        var sorted = rows
        sorted.sort { a, b in
            if a.r.usable != b.r.usable { return a.r.usable }
            if a.r.ok != b.r.ok { return a.r.ok > b.r.ok }
            if abs(a.r.kBps - b.r.kBps) > 40 { return a.r.kBps > b.r.kBps }
            return (a.r.avgFirst ?? 9) < (b.r.avgFirst ?? 9)
        }
        let best = sorted.first
        let dUse = direct.usable
        let nUse = best?.r.usable ?? false

        if dUse && !nUse {
            return Verdict(advice: "直连（节点没更快，少一跳）", picked: best,
                           pin: nil, forceTunnel: false, dead: false, land: true)
        }
        if dUse && nUse, let b = best {
            if b.r.ok > direct.ok || b.r.kBps > direct.kBps * 1.25 {
                return Verdict(advice: "走节点 \(b.node.label)", picked: (b.node, b.r),
                               pin: b.node, forceTunnel: true, dead: false, land: true)
            }
            return Verdict(advice: "直连（节点没更快，少一跳）", picked: (b.node, b.r),
                           pin: nil, forceTunnel: false, dead: false, land: true)
        }
        if !dUse && nUse, let b = best {
            return Verdict(advice: "走节点 \(b.node.label)", picked: (b.node, b.r),
                           pin: b.node, forceTunnel: true, dead: false, land: true)
        }
        if let b = best, b.r.ok > 0 {
            // 拿到了但太慢（<80KB/s）：**不钉死这个节点，也不落盘**。
            // 钉死等于把这台主机绑在一条根本不够看的线路上；这种数字也多半是当刻抖动
            //（体检时正开着台播，带宽被分走）。
            // 正确做法：隧道照走（出口还是要换），节点交给通道层动态挑。
            return Verdict(advice: "走节点（\(b.node.label) 只拿到 \(Int(b.r.kBps))KB/s，太慢不钉死）",
                           picked: (b.node, b.r), pin: nil, forceTunnel: true, dead: false)
        }
        // 直连拿到过分片、只是慢（没过 80KB/s 门槛），节点又一条都没拿到：
        // 这**不是死源**。88 版这里会一路落到「一个字节都没给，源本身可能死了」，
        // 于是 CCTV-8K 那格出现「直连 1/1 66KB/s」配「源本身可能死了」——自相矛盾。
        if direct.ok > 0 {
            return Verdict(advice: "直连偏慢（\(Int(direct.kBps))KB/s，低于能看门槛），节点更差 → 保持原设置不落地",
                           picked: nil, pin: nil, forceTunnel: false, dead: false)
        }
        // 主选那条源不通，但同名的其它源里还有活的 → 不判死。
        if let a = altAlive {
            return Verdict(advice: "主选源不通，但同台另有一条源可用（\(a.host) \(Int(a.r.kBps))KB/s）→ 不判死",
                           picked: nil, pin: nil, forceTunnel: false, dead: false)
        }
        // 一个字节都没拿到：分清「面板按 IP 拒」「账号没订」「上游缺片」「源真死」
        let denyRoads = (direct.denied > 0 ? 1 : 0) + sorted.filter { $0.r.denied > 0 }.count
        let noSubRoads = (direct.noSub > 0 ? 1 : 0) + sorted.filter { $0.r.noSub > 0 }.count
        if denyRoads >= 2 {
            // 有节点真拿到过数据 → 换出口确实能救，强制走隧道
            if sorted.contains(where: { $0.r.ok > 0 }) {
                let b = sorted.first { $0.r.ok > 0 }!
                return Verdict(advice: "被面板拒（分片 403），换出口能救", picked: (b.node, b.r),
                               pin: nil, forceTunnel: true, dead: false, land: true)
            }
            return Verdict(advice: "面板 403（按来源 IP 拒，或本机正在播/预热占着连接）→ 本轮不落地、保留原设置",
                           picked: nil, pin: nil, forceTunnel: false, dead: false)
        }
        if noSubRoads >= 2 || direct.noSub > 0 {
            return Verdict(advice: "407（账号没订这频道 / 槽位被占），换出口救不了", picked: nil,
                           pin: nil, forceTunnel: false, dead: true)
        }
        if direct.gone > 0 || sorted.contains(where: { $0.r.gone > 0 }) {
            return Verdict(advice: "清单通·分片 404（上游缺片），源本身坏了", picked: nil,
                           pin: nil, forceTunnel: false, dead: true)
        }
        if direct.touched > 0 || sorted.contains(where: { $0.r.touched > 0 }) {
            return Verdict(advice: "连上了但一个分片都没给（可能是源坏了，也可能是本机在播占着连接）→ 本轮不落地",
                           picked: nil, pin: nil, forceTunnel: false, dead: true)
        }
        return Verdict(advice: "两样都拿不到数据（主选源和同台其它源都不通）→ 本轮不落地",
                       picked: nil, pin: nil, forceTunnel: false, dead: true)
    }

    // MARK: - 开始

    func start(playlist: PlaylistDTO) {
        lock.lock()
        if busy { lock.unlock(); return }
        busy = true
        lock.unlock()

        let nodes = SsPool.nodes
        let regions = Self.regions(from: playlist, perRegion: 3)
        guard !regions.isEmpty else {
            running = false
            progress = "清单里没有可测的明文 http 源"
            lock.lock(); busy = false; lock.unlock()
            return
        }
        running = true
        progress = "开始体检：\(regions.count) 个区 · 同一台源上的直连和 \(nodes.count) 个节点逐条串行测"
        report = ""

        Task.detached(priority: .utility) { [weak self] in
            guard let me = self else { return }
            let started = Date()
            let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let stamp = fmt.string(from: started)

            var jobs: [[Box]] = regions.map { r in
                r.targets.map { Box(r.key, r.name, $0) }
            }
            let heads = regions.indices.compactMap { jobs[$0].first }
            let totalJobs = jobs.reduce(0) { $0 + $1.count }
            var doneJobs = 0
            let doneLock = NSLock()

            func noteDone(_ label: String) {
                doneLock.lock(); doneJobs += 1; let d = doneJobs; doneLock.unlock()
                DispatchQueue.main.async {
                    me.progress = "已测 \(d)/\(totalJobs) 台 · 刚完成 \(label)"
                }
            }

            // ── 第一遍：每区第 1 台 × 全部节点（不同主机并行 4 路，同一台源内部串行）
            let sem = DispatchSemaphore(value: 4)
            let g1 = DispatchGroup()
            for box in heads {
                sem.wait()
                g1.enter()
                DispatchQueue.global(qos: .utility).async {
                    Self.runHead(box, nodes: nodes)
                    noteDone(box.target.label)
                    sem.signal(); g1.leave()
                }
            }
            g1.wait()

            // ── 第二遍：其余台，用本区第 1 台筛出来的节点（最多 6 个）
            let g2 = DispatchGroup()
            for ri in regions.indices {
                let cands = Array((jobs[ri].first?.candidates ?? []).prefix(6))
                // 第一台一个节点都没筛出来时给个兜底，别让这台只剩直连一条结论
                let pool = cands.isEmpty ? Array(nodes.prefix(8)) : cands
                for box in jobs[ri].dropFirst() {
                    sem.wait()
                    g2.enter()
                    DispatchQueue.global(qos: .utility).async {
                        Self.runRest(box, nodes: pool)
                        noteDone(box.target.label)
                        sem.signal(); g2.leave()
                    }
                }
            }
            g2.wait()

            // ── 出报告 + 按主机落地
            var body: [String] = []
            var overview: [String] = []
            var routeLines: [String] = []
            let stampLine = "节点体检 · \(stamp) · 清单 v\(playlist.version)"

            for (ri, region) in regions.enumerated() {
                body.append("【\(region.name)】")
                body.append(Self.pad("代表台", 14) + Self.pad("直连", 24)
                            + Self.pad("最优节点", 34) + "结论")

                var directCount = 0, nodeCount = 0, deadCount = 0, keepCount = 0, landCount = 0
                for box in jobs[ri] {
                    var d = Self.decide(direct: box.direct, rows: box.rows)
                    // 只有要下「死」这个结论的时候，才去复核同台的其它源（省时间）
                    if d.dead, let a = Self.otherSourceAlive(box.target) {
                        d = Self.decide(direct: box.direct, rows: box.rows, altAlive: a)
                    }
                    let shown = d.picked
                    body.append(Self.pad(box.target.label, 14)
                                + Self.pad(Self.cell(box.direct), 24)
                                + Self.pad(shown.map { "\($0.node.label) \(Self.cell($0.r))" } ?? "—", 34)
                                + d.advice)
                    routeLines.append("\(region.key) · \(box.target.host) = " + d.advice)

                    // 落地：按**主机**钉，不按整个区一刀切。
                    // 欧美区里 31.43/88.212 直连就通、2k/primep2 直连必 403，
                    // 一个区一个结论会把这两种台拧成同一种走法，必有一半是错的。
                    //
                    // 但只有 `d.land`（拿到数据且够看）才真写进配置：
                    // 体检时用户常常正开着台播——带宽被分走、单连接面板的槽位被占，
                    // 这时候量出来的 55KB/s、403 全是自己造的，写进去就是把好配置冲掉。
                    let h = box.target.host.lowercased()
                    if d.land {
                        landCount += 1
                        if let n = d.pin {
                            Tunnel.shared.forceHost(h)
                            UserDefaults.standard.set(n.label, forKey: "node.host.best.\(h)")
                            nodeCount += 1
                        } else if d.forceTunnel, !d.dead {
                            Tunnel.shared.forceHost(h)
                            UserDefaults.standard.removeObject(forKey: "node.host.best.\(h)")
                            nodeCount += 1
                        } else if box.direct.ok > 0, !d.dead {
                            Tunnel.shared.releaseHost(h)
                            UserDefaults.standard.removeObject(forKey: "node.host.best.\(h)")
                            directCount += 1
                        } else {
                            deadCount += 1
                        }
                        // 这台在真机上测出了可信结论：站点下发的按主机规则给它让路
                        UserDefaults.standard.set(Date(), forKey: "node.bench.host.\(h)")
                    } else {
                        // 不可信 → 现有配置一个字都不动，也不写时间戳（站点下发继续生效）
                        keepCount += 1
                        if d.dead { deadCount += 1 }
                    }
                    UserDefaults.standard.set(d.advice, forKey: "node.host.advice.\(h)")
                }

                // 区级兜底（老逻辑还按区查，写本区实测最优的那个标签）
                // 同样只在「本区至少有一条可信结论」时才写：一区全是抖动数字的时候，
                // 写了 node.bench.at.<区> 就会把站点下发的正确走法永久屏蔽掉。
                if landCount > 0 {
                    let usable = jobs[ri].flatMap { $0.rows }.filter { $0.r.usable }
                    if let rb = usable.max(by: { $0.r.kBps < $1.r.kBps }) {
                        UserDefaults.standard.set(rb.node.label, forKey: "node.best.\(region.key)")
                    } else {
                        UserDefaults.standard.removeObject(forKey: "node.best.\(region.key)")
                    }
                    UserDefaults.standard.set(Date(), forKey: "node.bench.at.\(region.key)")
                }

                overview.append(Self.pad(region.name, 16)
                                + Self.pad("直连 \(directCount) 台", 16)
                                + Self.pad("走节点 \(nodeCount) 台", 18)
                                + Self.pad(deadCount > 0 ? "不通 \(deadCount) 台" : "", 14)
                                + (keepCount > 0 ? "未落地 \(keepCount) 台" : ""))

                Diag.shared.add("节点体检 · \(region.name)：直连 \(directCount) / 走节点 \(nodeCount) / 不通 \(deadCount) / 未落地 \(keepCount)")
                body.append("")
            }

            var out: [String] = []
            out.append(stampLine)
            out.append("测法：同一台源上的「直连 + 全部节点」**逐条串行**打（并发打同一台源，测到的是几条流分掉的带宽，不是这条路的速度；还会把面板打到限流回 403）。先 16KB 快筛能不能拿到数据，再对上榜的做 400KB 精测吞吐。")
            out.append("判据：分片 ≥20KB 且 200/206 算「通」；吞吐 ≥\(Int(Self.gateKBps))KB/s 才算「能看」（540p 底线，1080p 要 350KB/s）。")
            out.append("落地：只有「拿到数据、而且够看」的结论才写进配置。偏慢 / 太慢 / 403 / 一个分片都没拿到 一律不落地，现有走法一个字不动。")
            out.append("节点：内置 \(SsPool.builtin.count) + 订阅 \(SubImport.items.count) = \(nodes.count) 个 · 区：\(regions.count) 个")
            out.append("")
            out.append("【总览】")
            out.append(Self.pad("区", 16) + Self.pad("直连", 16) + Self.pad("走节点", 18)
                       + Self.pad("不通", 14) + "未落地")
            out.append(contentsOf: overview)
            out.append("")
            out.append("【明细】")
            out.append(contentsOf: body)
            out.append("【落地明细】")
            out.append(contentsOf: routeLines)
            out.append("")
            out.append("提示：体检时别同时开着台播——带宽会被分走、单连接面板的槽位也会被占，数字会偏低甚至回 403。标了「未落地」的台，现有走法没动。报告可整段复制发我。")

            let text = out.joined(separator: "\n")
            await MainActor.run {
                me.running = false
                me.progress = "体检完成（\(regions.count) 个区 · \(totalJobs) 台 · 用时 \(Int(Date().timeIntervalSince(started))) 秒）"
                me.report = text
            }
            me.lock.lock(); me.busy = false; me.lock.unlock()
        }
    }

    // MARK: - 表格文字

    static func pad(_ s: String, _ n: Int) -> String {
        // 中文按 2 个字宽算，表格才对得齐
        let w = s.reduce(0) { $0 + (($1.unicodeScalars.first?.value ?? 0) > 0x2E80 ? 2 : 1) }
        return s + String(repeating: " ", count: max(0, n - w))
    }

    static func rate(_ r: RunResult) -> String {
        guard r.ok > 0 || r.bytes > 0 else { return "—" }
        if r.kBps >= 1024 { return String(format: "%.1f MB/s", r.kBps / 1024) }
        return String(format: "%.0f KB/s", r.kBps)
    }

    /// 一格结果：分清「通」「403 被拒」「407 没订」「404 缺片」「清单通但分片断」「死」
    /// —— 这是以前最大的误判来源：把 404（上游缺片）和 403（面板按 IP 拒）混成一种。
    static func cell(_ r: RunResult) -> String {
        if r.ok > 0 { return "\(r.ok)/\(r.total) " + rate(r) }
        if r.denied > 0 { return "\(r.ok)/\(r.total) 403×\(r.denied)" }
        if r.noSub > 0 { return "\(r.ok)/\(r.total) 407×\(r.noSub)" }
        if r.gone > 0 { return "\(r.ok)/\(r.total) 分片404×\(r.gone)" }
        if r.listOK > 0 { return "\(r.ok)/\(r.total) 清单通·分片断" }
        return "\(r.ok)/\(r.total) —"
    }
}
