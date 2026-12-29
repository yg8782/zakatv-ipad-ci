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
        /// 本区**全部**明文 http 主机。报告要如实说出「这区有 N 台主机，这轮只测了 M 台」——
        /// 每区只测 3~4 台代表台，没测到的那几台切过去用的是区级默认走法，
        /// 不写出来用户会以为「体检过了 = 本区每一台都测过了」。
        var allHosts: [String] = []
    }

    /// 一次「某种走法 × 某台源」的结果
    struct RunResult {
        var ok = 0            // 真拿到 ≥ 门槛 的分片
        var total = 0
        var bytes = 0
        /// 只累计**拿到数据那几次**的字节和耗时。
        /// 90 版把「失败那天补测的 4 秒」也算进分母：直连第一次 400KB/1 秒、补测超时 4 秒，
        /// 于是 400KB ÷ 5 秒 = 80KB/s —— 好路被自己的补测拖成「不够看」。
        /// 报告里「直连 1/2 88KB/s 却被判两边都不到」就是这条。
        var okBytes = 0
        var okSeconds: Double = 0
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
        var kBps: Double { okSeconds > 0 ? Double(okBytes) / 1024.0 / okSeconds : 0 }
        /// 拿到数据 **且** 够看。只有 80KB/s 以上才配叫「能看」。
        var usable: Bool { ok > 0 && kBps >= NodeBenchModel.gateKBps }
        /// 这条走法**每次都拿到了**（1/1、2/2）。1/2 = 两次里只成一次 = 抖动。
        /// 为什么单独一条：89 报告里「大立电视台 直连 1/2 121KB/s」照样落地钉成直连，
        /// 而它两次里失败一次——下一次失败就是黑屏。抖动数字不许拿来钉配置。
        var stable: Bool { ok > 0 && ok >= total }
        /// 撑得住 1080p（≥350KB/s）。报告里打 ★，用户一眼知道哪台是「能看」而不是「真流畅」。
        var hd: Bool { ok > 0 && kBps >= NodeBenchModel.hdKBps }
    }

    /// 能看的底线：540p 大约 100KB/s，这里取 80 留点余量。
    static let gateKBps: Double = 80
    /// 1080p 的底线：一瓶 1080p50 的 HLS（4~6Mbps）折算下来 350~500KB/s。
    static let hdKBps: Double = 350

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
    static func regions(from playlist: PlaylistDTO, perRegion limit: Int = 4) -> [Region] {
        var out: [Region] = []
        for g in playlist.groups {
            // 先把本区**所有**明文 http 主机扫出来：报告要如实说「这区多少台、测了几台」。
            // 只测 4 台代表台，剩下那些切过去用的是区级默认走法——这件事不写出来，
            // 用户会以为「体检跑完 = 每台都测过了」。
            var allHosts: [String] = []
            for ch in g.channels {
                for s in ch.sources {
                    guard let raw = s.url, !raw.isEmpty,
                          let u = URL(string: raw),
                          u.scheme?.lowercased() == "http",
                          let h = u.host?.lowercased(), !h.isEmpty else { continue }
                    if !allHosts.contains(h) { allHosts.append(h) }
                }
            }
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
                out.append(Region(key: g.id, name: g.name, targets: targets, allHosts: allHosts))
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
            agg.okBytes = r.bytes
            agg.okSeconds = dt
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
        m.okBytes += b.okBytes
        m.okSeconds += b.okSeconds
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
    static func otherSourceAlive(_ t: Target) -> (host: String, r: RunResult, via: String)? {
        // 复核要走**这台主机实际在用的那条路**：如果它已经钉了节点 / 强制走隧道，
        // 却拿直连去测另一条源，测出来的是「直连行不行」，跟播放实际走的路不是一条线。
        let h = t.host.lowercased()
        let label = Tunnel.bestNodeLabel(for: h)
        let pinned = label.flatMap { l in SsPool.nodes.first { $0.label == l } }
        let viaTunnel = pinned != nil || Tunnel.shared.isForcedHost(h)
        for a in t.alts.prefix(4) {
            var r = measure(pinned, target: a, budget: 2.5, sample: quickSample, minBytes: quickMin)
            if r.ok == 0, viaTunnel {
                // 钉的那个节点不通时，「动态换出口」也可能救得回来，补一条直连对照
                Thread.sleep(forTimeInterval: 0.3)
                r = merge(r, measure(nil, target: a, budget: 2.2, sample: quickSample, minBytes: quickMin))
            }
            if r.ok > 0 {
                let via = (pinned != nil && r.ok > 0) ? "经 \(pinned!.label)" : "直连"
                return (a.host, r, via)
            }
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
        /// 这条结论所依据的那条路是不是**每次都拿到**。land 且 stable 才真落地。
        /// 单独拆一个字段是因为「够看但抖动」（1/2 拿 121KB/s）和「够看且稳定」（2/2 拿 121）
        /// 是两种东西：前者钉下去，下一次第一趟失败就是黑屏。
        var stable: Bool = false
        /// 落地的依据吞吐（KB/s）。同一台主机在多区给出不同结论时按这个择优合并。
        var score: Double = 0
        /// 这条结论是**哪一区、哪台代表台**测出来的。
        /// 复测必须打同一条台：同一台主机在不同区各挂一条代表台
        /// （107.150.60.122 在辽宁是 lnys.m3u8、在央视是另一条），
        /// 90 版拿 `entries.first(where: host)` 随便挑一条去复测，测的不是这条结论依据的那条源，
        /// 于是出现「复测 0/3」把一个本该落地的结论废掉。
        var basisZone: String = ""
        var basisTarget: String = ""
    }

    /// 1/2 这种抖动要写在结论里，不然用户只看到「1/2」不知道那是什么意思。
    static func wobble(_ r: RunResult) -> String {
        guard r.ok > 0, r.ok < r.total else { return "" }
        return "（\(r.total) 次只成 \(r.ok) 次，抖动不钉死）"
    }

    /// 报告里所有 KB/s 走这一个取整，别一处 Int() 截断、一处 %.0f 四舍五入——
    /// 90 报告里同一格「最优列 51、结论括号里 50」就是这么来的。
    static func kb(_ v: Double) -> Int { Int(v.rounded()) }

    /// 同一台主机在不同区算出两条结论时取哪条：
    /// 能落地的优先 → 稳的优先 → 吞吐高的优先 → 已经钉了节点的优先。
    /// 为什么不按区各存一条：配置键是**主机**（forceHost / node.host.best.<host>），
    /// 同一个 IP 只能有一种走法。以前不合并，后遍历的区会把前面写的那条盖掉——
    /// 报告里三条互斥、实际只生效一条，用户当然看不懂。
    static func betterWins(_ a: Verdict, over b: Verdict) -> Bool {
        if a.land != b.land { return a.land }
        if a.stable != b.stable { return a.stable }
        if abs(a.score - b.score) > 1 { return a.score > b.score }
        if a.pin != nil && b.pin == nil { return true }
        return false
    }

    /// 判据顺序（先看能不能看，再看谁更快）：
    ///   ① 直连够看、节点不够看 → 直连
    ///   ② 都够看 → 节点要快 25% 以上（或直连抖、节点稳）才值得多跳一次
    ///   ③ 只有节点够看 → 走节点（钉死这个节点）
    ///   ④ 都不够看但拿到过数据 → 节点确实更快才说「走节点（太慢不钉死）」；
    ///      直连更快就写「保持原设置」——别把人推去更慢的那条路
    ///   ⑤ 403 → 面板按 IP / 连接数拒，换出口可能能救（有节点真拿到数据才强制走）
    ///   ⑥ 407 → 账号没订这频道 / 单连接槽位被占，换出口救不了
    ///   ⑦ 404 → 清单在、分片被上游删了，源本身坏了
    ///   ⑧ 连清单都拿不到 → 源不通
    /// 落地只看一件事：够看 **且** 两次都拿到（land && stable）。其余一律不动现有配置。
    static func decide(direct: RunResult, rows: [(node: SsNode, r: RunResult)],
                       altAlive: (host: String, r: RunResult, via: String)? = nil) -> Verdict {
        var sorted = rows
        // 排序口径只有一个：能看 > 稳 > 快。
        // 以前这里有一条「差 40KB/s 以内改比首字节」——那是「最优节点」列和「结论」列
        // 互相打架的最后一个来源（差 40 以内两列可能各选一个）。现在只留一个口径。
        sorted.sort { a, b in
            if a.r.usable != b.r.usable { return a.r.usable }
            if a.r.stable != b.r.stable { return a.r.stable }
            return a.r.kBps > b.r.kBps
        }
        let best = sorted.first
        let dUse = direct.usable
        let nUse = best?.r.usable ?? false

        if dUse && !nUse {
            return Verdict(advice: "直连（节点没更快，少一跳）" + wobble(direct), picked: best,
                           pin: nil, forceTunnel: false, dead: false,
                           land: true, stable: direct.stable, score: direct.kBps)
        }
        if dUse && nUse, let b = best {
            // 都够看：节点要快 25% 以上，或者「直连抖、节点稳」，才值多跳这一下
            if b.r.kBps > direct.kBps * 1.25 || (b.r.stable && !direct.stable) {
                return Verdict(advice: "走节点 \(b.node.label)" + wobble(b.r), picked: (b.node, b.r),
                               pin: b.node, forceTunnel: true, dead: false,
                               land: true, stable: b.r.stable, score: b.r.kBps)
            }
            return Verdict(advice: "直连（节点没更快，少一跳）" + wobble(direct), picked: (b.node, b.r),
                           pin: nil, forceTunnel: false, dead: false,
                           land: true, stable: direct.stable, score: direct.kBps)
        }
        if !dUse && nUse, let b = best {
            return Verdict(advice: "走节点 \(b.node.label)" + wobble(b.r), picked: (b.node, b.r),
                           pin: b.node, forceTunnel: true, dead: false,
                           land: true, stable: b.r.stable, score: b.r.kBps)
        }
        // 都不够看，但至少有一条拿到了数据
        if let b = best, b.r.ok > 0 {
            // 直连比节点快（只是两边都没过门槛）→ 别把人推去更慢的那条路。
            // 89 报告里 TVBS「直连 71 / 节点 31」写成「走节点」、民视「64 / 19」也一样，
            // 数字自己就否掉了结论。这种格子正确结论是「保持原设置」。
            if direct.ok > 0 && direct.kBps >= b.r.kBps {
                return Verdict(advice: "两边都不到 \(kb(gateKBps))KB/s（直连 \(kb(direct.kBps)) > 节点 \(kb(b.r.kBps))）→ 保持原设置",
                               picked: (b.node, b.r), pin: nil, forceTunnel: false, dead: false)
            }
            // 节点确实更快但还是不达标：隧道照走（出口还是要换），**不钉节点、不落盘**。
            // 钉死等于把这台主机绑在一条不够看的线路上，而那数字多半是当刻带宽被分走。
            return Verdict(advice: "走节点（\(b.node.label) 只拿到 \(kb(b.r.kBps))KB/s，太慢不钉死）",
                           picked: (b.node, b.r), pin: nil, forceTunnel: true, dead: false)
        }
        // 直连拿到过分片、只是慢（没过 80KB/s 门槛），节点又一条都没拿到：
        // 这**不是死源**。88 版这里会一路落到「一个字节都没给，源本身可能死了」，
        // 于是 CCTV-8K 那格出现「直连 1/1 66KB/s」配「源本身可能死了」——自相矛盾。
        if direct.ok > 0 {
            return Verdict(advice: "直连偏慢（\(kb(direct.kBps))KB/s，低于能看门槛），节点更差 → 保持原设置不落地",
                           picked: nil, pin: nil, forceTunnel: false, dead: false)
        }
        // 主选那条源不通，但同频道的其它源里还有活的 → 不判死。
        if let a = altAlive {
            let gate = a.r.usable ? "够看" : "低于门槛"
            return Verdict(advice: "主选源不通，但同频道另一条源能拿到 \(a.host) \(kb(a.r.kBps))KB/s（\(a.via)，\(gate)）→ 不判死、不落地",
                           picked: nil, pin: nil, forceTunnel: false, dead: false)
        }
        // 一个字节都没拿到：分清「面板按 IP 拒」「账号没订」「上游缺片」「源真死」
        let denyRoads = (direct.denied > 0 ? 1 : 0) + sorted.filter { $0.r.denied > 0 }.count
        let noSubRoads = (direct.noSub > 0 ? 1 : 0) + sorted.filter { $0.r.noSub > 0 }.count
        if denyRoads >= 2 {
            // 有节点真拿到过数据 → 换出口确实能救，强制走隧道
            if let b = sorted.first(where: { $0.r.ok > 0 }) {
                return Verdict(advice: "被面板拒（分片 403），换出口能救" + wobble(b.r), picked: (b.node, b.r),
                               pin: nil, forceTunnel: true, dead: false,
                               land: true, stable: b.r.stable, score: b.r.kBps)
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
        return Verdict(advice: "两样都拿不到数据（主选源和同频道其它源都不通）→ 本轮不落地",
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

            // ── ① 先只算结论，一个字都不落地
            var entries: [(ri: Int, box: Box, d: Verdict)] = []
            for (ri, _) in regions.enumerated() {
                for box in jobs[ri] {
                    var d = Self.decide(direct: box.direct, rows: box.rows)
                    // 只有要下「死」这个结论的时候，才去复核同频道的其它源（省时间）
                    if d.dead, let a = Self.otherSourceAlive(box.target) {
                        d = Self.decide(direct: box.direct, rows: box.rows, altAlive: a)
                    }
                    // 记下这条结论是哪一区、哪台代表台测出来的：复测必须打同一条台
                    d.basisZone = box.regionName
                    d.basisTarget = box.target.label
                    entries.append((ri, box, d))
                }
            }

            // ── ② 同一台主机合并成一条
            //
            // 配置键是**主机**（forceHost / node.host.best.<host>），一个 IP 只能有一种走法。
            // 以前边算边写：同一台 38.64.72.148 在「台湾频道」算出走节点 A、在「台湾新闻」
            // 算出走节点 B，后遍历的把前面覆盖掉——报告里三条互斥、实际只生效一条。
            // 现在先合再写：能落地 > 稳 > 吞吐高。
            var hostPick: [String: (d: Verdict, box: Box)] = [:]
            var hostDiff: Set<String> = []
            var hostZones: [String: [String]] = [:]
            for e in entries {
                let h = e.box.target.host.lowercased()
                if let cur = hostPick[h] {
                    if cur.d.advice != e.d.advice { hostDiff.insert(h) }
                    // 胜出的那条连它的代表台一起带走：后面复测要打这条台
                    if Self.betterWins(e.d, over: cur.d) { hostPick[h] = (e.d, e.box) }
                } else {
                    hostPick[h] = (e.d, e.box)
                }
                var zs = hostZones[h] ?? []
                if !zs.contains(e.box.regionKey) { zs.append(e.box.regionKey) }
                hostZones[h] = zs
            }

            // ── ③ 落地前确认：单次成功可能是运气（源正好抖了一下）。
            // 要写进配置的那条路再打一次，两次都成且够看才写；不稳就退回「本轮不动」。
            // 只对已经够看的结论补这一下，不 land 的照旧省时间。
            for h in Array(hostPick.keys) {
                guard let rec0 = hostPick[h], rec0.d.land, rec0.d.stable else { continue }
                var d = rec0.d
                let box = rec0.box
                // 复测打的就是**这条结论依据的那条台**。
                // 90 版这里取 `entries.first(where: host)`——同一台主机在多个区各挂一条代表台，
                // 拿到的往往是另一个区的另一条源，测出来 0/3 就把好结论废了。
                Thread.sleep(forTimeInterval: 1.2)   // 给上游/面板一口气：体检已经把这台主机打了几十次
                let base: RunResult
                let again: RunResult
                if let n = d.pin {
                    base = box.rows.first(where: { $0.node.label == n.label })?.r ?? RunResult()
                    again = Self.measure(n, target: box.target, budget: 4.0)
                } else {
                    base = box.direct
                    again = Self.measure(nil, target: box.target, budget: 4.0)
                }
                let m = Self.merge(base, again)
                // 复测没拿到数据要分清两种：源自己不稳，还是我们自己把上游打限频了。
                // 403/407 是面板按来源 IP / 槽位拒（体检串行打了 60 个节点，同一台主机几十次），
                // 拿它否掉一条「已经拿到数据且够看」的路，等于把好配置换成默认。
                let throttled = again.ok == 0 && (again.denied > 0 || again.noSub > 0)
                if m.usable && m.stable {
                    d.score = m.kBps
                } else if throttled, base.ok > 0, base.usable {
                    d.advice += "（复测遇上游限频 \(again.denied > 0 ? "403" : "407")，按首次结果落地）"
                    d.score = base.kBps
                } else {
                    d.land = false
                    let why = (again.ok == 0 && again.gone > 0) ? "分片404" : "无数据"
                    d.advice += "（复测 \(m.ok)/\(m.total) \(why)，不够稳 → 本轮不落地）"
                }
                var rec = rec0
                rec.d = d
                hostPick[h] = rec
            }

            // ── ④ 按区出表（每格用合并后的结论，本区原本算的是另一条就注明）
            var body: [String] = []
            var overview: [String] = []
            let stampLine = "节点体检 · \(stamp) · 清单 v\(playlist.version)"

            for (ri, region) in regions.enumerated() {
                body.append("【\(region.name)】")
                body.append(Self.pad("代表台", 14) + Self.pad("直连", 24)
                            + Self.pad("最优节点", 34) + "结论")

                var directCount = 0, nodeCount = 0, deadCount = 0, keepCount = 0, landCount = 0
                for box in jobs[ri] {
                    guard let e = entries.first(where: { $0.ri == ri && $0.box === box }),
                          let rec = hostPick[box.target.host.lowercased()] else { continue }
                    let d = rec.d
                    let shown = d.picked
                    // 只有「合并后跟本区原判不是同一条」才标注；③ 里追加的复测说明不算
                    let merged = !d.advice.hasPrefix(e.d.advice)
                    // 合并后的结论里内嵌的数字来自胜出那一台，必须写清「按哪台合并」——
                    // 否则同一主机在另一区的那一行会出现「直连 88 / 节点 282，结论却写直连」，
                    // 用户横着读就是自相矛盾（90 报告的辽宁卫视、CCTV-1 两格）。
                    let advice = merged
                        ? d.advice + "〔同主机合并，按 \(d.basisZone)·\(d.basisTarget) 那次；本区原判：\(e.d.advice)〕"
                        : d.advice
                    body.append(Self.pad(box.target.label, 14)
                                + Self.pad(Self.cell(box.direct), 24)
                                + Self.pad(shown.map { "\($0.node.label) \(Self.cell($0.r))" } ?? "—", 34)
                                + advice)

                    // land 且 stable 才真写配置：抖动（1/2）的数字不能钉死走法。
                    if d.land && d.stable {
                        landCount += 1
                        if d.pin != nil || d.forceTunnel { nodeCount += 1 } else { directCount += 1 }
                    } else {
                        keepCount += 1
                        if d.dead { deadCount += 1 }
                    }
                }

                // 本区有多少台主机这轮压根没测——如实说，别让「体检过了」被理解成全覆盖
                let untested = region.allHosts.filter { h in
                    !jobs[ri].contains { $0.target.host.lowercased() == h }
                }
                if !untested.isEmpty {
                    let list = untested.prefix(6).joined(separator: " / ")
                    body.append("本区共 \(region.allHosts.count) 台主机，这轮测了 \(jobs[ri].count) 台；"
                                + "没测的 \(untested.count) 台切过去用区级默认走法：\(list)"
                                + (untested.count > 6 ? " …" : ""))
                }

                // 区级兜底：只有本区真有可信结论时才写，否则站点下发的正确走法会被永久屏蔽
                if landCount > 0 {
                    let usable = jobs[ri].flatMap { $0.rows }.filter { $0.r.usable && $0.r.stable }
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

            // ── ④ 按主机落地（每台只写一次）
            var routeLines: [String] = []
            var wrote = 0, held = 0
            for h in hostPick.keys.sorted() {
                guard let rec = hostPick[h] else { continue }
                let d = rec.d
                let zones = (hostZones[h] ?? []).joined(separator: " / ")
                // 只有「拿到数据 + 够看 + 每次都拿到」才写；抖动/偏慢/403 一律不写时间戳，
                // 站点下发的按主机规则继续生效。
                if d.land && d.stable {
                    if let n = d.pin {
                        Tunnel.shared.forceHost(h)
                        UserDefaults.standard.set(n.label, forKey: "node.host.best.\(h)")
                    } else if d.forceTunnel, !d.dead {
                        Tunnel.shared.forceHost(h)
                        UserDefaults.standard.removeObject(forKey: "node.host.best.\(h)")
                    } else {
                        Tunnel.shared.releaseHost(h)
                        UserDefaults.standard.removeObject(forKey: "node.host.best.\(h)")
                    }
                    // 这台在真机上测出了可信结论：站点下发的按主机规则给它让路
                    UserDefaults.standard.set(Date(), forKey: "node.bench.host.\(h)")
                    wrote += 1
                    routeLines.append("\(h) = \(d.advice)   # \(zones)")
                } else {
                    held += 1
                    routeLines.append("\(h) = （本轮不动）\(d.advice)   # \(zones)")
                }
                UserDefaults.standard.set(d.advice, forKey: "node.host.advice.\(h)")
            }
            if !hostDiff.isEmpty {
                routeLines.append("")
                routeLines.append("同主机多区结论不一致、已按上面合并的 \(hostDiff.count) 台："
                                  + hostDiff.sorted().joined(separator: " / "))
            }
            routeLines.append("")
            routeLines.append("本轮真写进配置 \(wrote) 台；其余 \(held) 台数字不可信或不够看，现有走法一个字没动。")

            var out: [String] = []
            out.append(stampLine)
            out.append("⚠️ 体检时如果正开着台播：带宽被分走、单连接面板（2k / 15.204.105.50）的槽位被占，数字会低一半以上、还会回 403 —— 那些格子的「慢」和「被拒」是自己造的，不是源的问题。要准就停播再跑。")
            out.append("测法：同一台源上的「直连 + 全部节点」**逐条串行**打（并发打同一台源，测到的是几条流分掉的带宽，不是这条路的速度；还会把面板打到限流回 403）。先快筛判「这条路拿不拿得到数据」，再对上榜的拿 400KB 精测量真吞吐。吞吐只按**拿到数据那几次**算，失败补测的耗时不进分母。")
            out.append("判据：分片 ≥20KB 且 200/206 算「通」；吞吐 ≥\(Int(Self.gateKBps))KB/s 才算「能看」（540p 底线）；≥\(Int(Self.hdKBps))KB/s 标 ★，那才是撑得住 1080p 的。")
            out.append("稳定性：要写进配置的那条路，落地前会用**同一条代表台**再打一次；两次都拿到才算稳。复测撞上 403/407（面板按来源 IP / 单连接槽位拒）不算源不稳——那是体检自己把同一台主机打了几十次造成的，按首次结果落地。真正的抖动（1/2）和 404/空清单不落地。")
            out.append("落地：只有「拿到数据 + 够看 + 两次都拿到」才写进配置。抖动 / 偏慢 / 太慢 / 403 / 一个分片都没拿到，一律不落地，现有走法一个字不动。")
            out.append("合并：同一台主机在多个区各算出一条结论时，按「能落地 > 稳 > 吞吐高」合成一条（配置键是主机，一个 IP 只能有一种走法）。")
            out.append("节点：内置 \(SsPool.builtin.count) + 订阅 \(SubImport.items.count) = \(nodes.count) 个 · 区：\(regions.count) 个")
            out.append("")
            out.append("【总览】")
            out.append(Self.pad("区", 16) + Self.pad("直连", 16) + Self.pad("走节点", 18)
                       + Self.pad("不通", 14) + "未落地")
            out.append(contentsOf: overview)
            out.append("")
            out.append("【明细】")
            out.append(contentsOf: body)
            out.append("【落地明细】（按主机，一行一台）")
            out.append(contentsOf: routeLines)
            out.append("")
            out.append("提示：体检时别同时开着台播——带宽会被分走、单连接面板的槽位也会被占，数字会偏低甚至回 403。标了「未落地 / 本轮不动」的台，现有走法没动。报告可整段复制发我。")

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
        if r.ok > 0 { return "\(r.ok)/\(r.total) " + rate(r) + (r.hd ? "★" : "") }
        if r.denied > 0 { return "\(r.ok)/\(r.total) 403×\(r.denied)" }
        if r.noSub > 0 { return "\(r.ok)/\(r.total) 407×\(r.noSub)" }
        if r.gone > 0 { return "\(r.ok)/\(r.total) 分片404×\(r.gone)" }
        if r.listOK > 0 { return "\(r.ok)/\(r.total) 清单通·分片断" }
        return "\(r.ok)/\(r.total) —"
    }
}
