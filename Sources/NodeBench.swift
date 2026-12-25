import Foundation
import Combine

/// 节点体检：把「直连」和每一个节点（内置 + 订阅导入的）拿去打**清单每一个区的真实源**，
/// 每个区各自算出让怎么走（直连 / 走哪个节点），然后按区落地（forceHost 落盘，切台立刻生效）。
///
/// 为什么要在真机上跑：机场节点域名走阿里云 GTM，只对用户所在网络回 A 记录，
/// 服务端那边解析不出来 —— 「哪个节点能打通哪一区的源」只有用户自己的网络知道。
///
/// 为什么每个区都要测：直连对台湾成人面板是「一字节不给」，对欧美面板是 403，
/// 但对大陆/央视那批直连反而是最快的（多走一跳 6.8~12Mbps 掉到 0.4~4.8Mbps）。
/// 所以不能一刀切「全走代理」或「全直连」，只能一个区一个区比。
///
/// 判据不是延迟，是**能不能拿到真数据**：一路跟 302 → m3u8 → 真分片，
/// 分片 ≥20KB 且 200/206 才算这个方式在这个区可用（只拿到几百字节清单不算），
/// 而且**吞吐要到 80KB/s 以上才算「能看」**（540p 的底线；1080p 要 350KB/s）。
/// 以前只看「拿到多少字节」，一条 19KB/s 的线也能被选成「最优」——
/// 选上去等于把整区钉死在一条根本不够看的线路上，比不选更糟。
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
    }

    struct Region {
        let key: String        // 组 id（清单里的 group.id）
        let name: String
        let targets: [Target]
    }

    /// 一次「某种走法 × 某台源」的结果
    struct RunResult {
        var ok = 0            // 真拿到 ≥20KB 分片
        var total = 0
        var bytes = 0
        var firstSum: Double = 0
        var firstN = 0
        var seconds: Double = 0
        var bestFirst: Double? = nil
        var listOK = 0        // 清单拿到过（200/206）
        var denied = 0        // 403：面板按来源 IP 拒（换出口能救）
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

    private let lock = NSLock()
    private var busy = false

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
            // 源多的台优先：源少或者 0 条的，多半上游早就死了，拿它当代表台会整区误判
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
                targets.append(Target(label: ch.name, host: h, port: UInt16(u.port ?? 80), path: path))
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
    static func measure(_ node: SsNode?, target: Target, budget: Double) -> RunResult {
        var agg = RunResult()
        agg.total = 1
        let t0 = Date()
        let r: Tunnel.BenchStat
        if let n = node {
            r = Tunnel.shared.benchVia(n, host: target.host, port: target.port,
                                       path: target.path, budget: budget)
        } else {
            r = Tunnel.shared.benchDirect(host: target.host, port: target.port,
                                          path: target.path, budget: budget)
        }
        let dt = max(0.2, Date().timeIntervalSince(t0))
        agg.listOK = r.listOK
        agg.denied = r.denied
        agg.noSub = r.noSub
        agg.gone = r.gone
        if r.code != 0 { agg.touched = 1 }
        agg.bytes = r.bytes
        agg.seconds = dt
        if r.bytes >= 20_000, r.code == 200 || r.code == 206 {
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

    /// 一种走法打一批台（同一台机器的主机组）。
    static func measure(_ node: SsNode?, targets: [Target], budget: Double) -> RunResult {
        var agg = RunResult()
        for t in targets {
            let one = measure(node, target: t, budget: budget)
            agg.ok += one.ok
            agg.total += one.total
            agg.bytes += one.bytes
            agg.seconds += one.seconds
            agg.listOK += one.listOK
            agg.denied += one.denied
            agg.touched += one.touched
            if let f = one.bestFirst {
                agg.bestFirst = min(agg.bestFirst ?? f, f)
            }
            if one.firstN > 0 {
                agg.firstSum += one.firstSum
                agg.firstN += one.firstN
            }
        }
        return agg
    }

    // MARK: - 判定

    /// 一台主机到底怎么走。
    ///
    /// `picked` 就是「最优节点」那一列要显示的东西 —— 以前表格自己另算一次最优，
    /// 排序口径和 decide 不同（一个按 usable→ok→吞吐差 40 才比首字节，一个按吞吐直接取 max），
    /// 于是出现过「最优节点列写 新加坡-IEPL-Basic，结论列写走节点 hk3」这种自相矛盾。
    /// 现在两边用同一个结果，报告不会再自己打自己。
    struct Verdict {
        var advice: String
        var picked: (node: SsNode, r: RunResult)?
        var pin: SsNode?
        var forceTunnel: Bool
        var dead: Bool
    }

    /// 判据顺序（先看能不能看，再看谁更快）：
    ///   ① 直连够看、节点不够看 → 直连
    ///   ② 都够看 → 节点要快 25% 以上才值得多跳一次
    ///   ③ 只有节点够看 → 走节点（钉死这个节点）
    ///   ④ 都不够看但拿到过数据 → 走节点（不钉，记「太慢」）
    ///   ⑤ 403 → 面板按 IP 拒，强行走隧道（出口问题，不是源死）
    ///   ⑥ 407 → 账号没订这频道 / 单连接槽位被占，换出口救不了
    ///   ⑦ 404 → 清单在、分片被上游删了，源本身坏了
    ///   ⑧ 连清单都拿不到 → 源不通
    static func decide(direct: RunResult, rows: [(node: SsNode, r: RunResult)]) -> Verdict {
        var sorted = rows
        sorted.sort { a, b in
            if a.r.usable != b.r.usable { return a.r.usable }
            if a.r.ok != b.r.ok { return a.r.ok > b.r.ok }
            if abs(a.r.kBps - b.r.kBps) > 40 { return a.r.kBps > b.r.kBps }
            return (a.r.avgFirst ?? 9) < (b.r.avgFirst ?? 9)
        }
        let best = sorted.first
        // 表格显示用：优先「能看的最快」，没有就「拿到过数据最快的」，再没有就空
        let usable = sorted.filter { $0.r.usable }
        let any = sorted.filter { $0.r.ok > 0 }
        let display = usable.max(by: { $0.r.kBps < $1.r.kBps }) ?? any.max(by: { $0.r.kBps < $1.r.kBps })
        let dUse = direct.usable
        let nUse = best?.r.usable ?? false

        if dUse && !nUse { return Verdict(advice: "直连（节点没更快，少一跳）", picked: display, pin: nil, forceTunnel: false, dead: false) }
        if dUse && nUse, let b = best {
            if b.r.ok > direct.ok || b.r.kBps > direct.kBps * 1.25 {
                return Verdict(advice: "走节点 \(b.node.label)", picked: (b.node, b.r), pin: b.node, forceTunnel: true, dead: false)
            }
            return Verdict(advice: "直连（节点没更快，少一跳）", picked: display, pin: nil, forceTunnel: false, dead: false)
        }
        if !dUse && nUse, let b = best {
            return Verdict(advice: "走节点 \(b.node.label)", picked: (b.node, b.r), pin: b.node, forceTunnel: true, dead: false)
        }
        if let b = best, b.r.ok > 0 {
            // 拿到了但太慢（<80KB/s）：**不钉死这个节点**。
            // 钉死等于把这台主机绑在一条根本不够看的线路上；而且这种数字多半是当刻抖动，
            // 钉上去下次还认它。正确做法：隧道照走（出口还是要换），节点交给通道层动态挑。
            return Verdict(advice: "走节点（\(b.node.label) 只拿到 \(Int(b.r.kBps))KB/s，太慢不钉死）",
                           picked: (b.node, b.r), pin: nil, forceTunnel: true, dead: false)
        }
        // 一个字节都没拿到：分清「面板按 IP 拒」「账号没订」「上游缺片」「源真死」
        if direct.denied > 0 || sorted.contains(where: { $0.r.denied > 0 }) {
            return Verdict(advice: "被面板拒（清单通但分片 403），已强制走节点",
                           picked: display, pin: nil, forceTunnel: true, dead: false)
        }
        if direct.noSub > 0 || sorted.contains(where: { $0.r.noSub > 0 }) {
            // 407 是账号层的事（没订这频道 / max_connections 被占），换出口白搭。
            return Verdict(advice: "407（账号没订这频道 / 槽位被占），换出口救不了",
                           picked: display, pin: nil, forceTunnel: false, dead: true)
        }
        if direct.gone > 0 || sorted.contains(where: { $0.r.gone > 0 }) {
            return Verdict(advice: "清单通·分片 404（上游缺片），源本身坏了",
                           picked: display, pin: nil, forceTunnel: false, dead: true)
        }
        if direct.touched > 0 || sorted.contains(where: { $0.r.touched > 0 }) {
            return Verdict(advice: "连上了但一个字节没给，源本身可能死了",
                           picked: display, pin: nil, forceTunnel: false, dead: true)
        }
        return Verdict(advice: "两样都拿不到数据（复测 \(max(1, direct.total)) 次仍无数据，源本身可能死了）",
                       picked: display, pin: nil, forceTunnel: false, dead: true)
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
        progress = "开始体检：\(regions.count) 个区 × 每区最多 3 台 ×（直连 + \(nodes.count) 个节点）"
        report = ""

        Task.detached(priority: .utility) { [weak self] in
            guard let me = self else { return }
            let started = Date()
            let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let stamp = fmt.string(from: started)

            // 每个区：第一台把所有节点全测一遍（快筛），再拿前 8 个节点补测第 2、3 台。
            // 全节点 × 3 台 × 7 区 = 1200+ 次，一轮要十几分钟；两阶段能砍掉三分之二还不丢精度。
            var perRegion: [(region: Region, direct: [RunResult],
                             rows: [[(node: SsNode, r: RunResult)]])] = []
            let sem = DispatchSemaphore(value: nodes.count > 20 ? 6 : 3)

            for (ri, region) in regions.enumerated() {
                await MainActor.run {
                    me.progress = "[\(ri + 1)/\(regions.count)] \(region.name) · 第 1 台 × 全部节点"
                }

                var directs: [RunResult] = []
                var rowSets: [[(node: SsNode, r: RunResult)]] = []

                guard let head = region.targets.first else { continue }
                // 一次 4 秒没数据 ≠ 源死：上游这会儿可能正好在换片、丢包、或被限频退避。
                // 2026-12-25 的铁证：报告判「台湾频道 源本身可能死了」的那台，
                // 换一分钟连测三次全 206/2MB。所以判死前**必须复测**，任一成功就以成功那次为准。
                var d0 = Self.measure(nil, target: head, budget: 4.0)
                if d0.ok == 0 {
                    for _ in 0..<2 {
                        Thread.sleep(forTimeInterval: 1.2)
                        d0 = Self.merge(d0, Self.measure(nil, target: head, budget: 4.0))
                        if d0.ok > 0 { break }
                    }
                }
                directs.append(d0)

                let box = NBBox([RunResult](repeating: RunResult(), count: nodes.count))
                let rlock = NSLock()
                let grp = DispatchGroup()
                for (i, node) in nodes.enumerated() {
                    grp.enter()
                    DispatchQueue.global(qos: .utility).async {
                        sem.wait()
                        let r = Self.measure(node, target: head, budget: 4.0)
                        rlock.lock(); box.value[i] = r; rlock.unlock()
                        sem.signal()
                        grp.leave()
                    }
                }
                grp.wait()
                var headRows: [(node: SsNode, r: RunResult)] = zip(nodes, box.value).map { (node: $0.0, r: $0.1) }
                let sortRows: ([(node: SsNode, r: RunResult)]) -> [(node: SsNode, r: RunResult)] = { rows in
                    var s = rows
                    s.sort { a, b in
                        if a.r.usable != b.r.usable { return a.r.usable }
                        if a.r.ok != b.r.ok { return a.r.ok > b.r.ok }
                        if a.r.listOK != b.r.listOK { return a.r.listOK > b.r.listOK }
                        if a.r.denied != b.r.denied { return a.r.denied < b.r.denied }
                        return a.r.kBps > b.r.kBps
                    }
                    return s
                }
                headRows = sortRows(headRows)

                // 直连和全部节点都没拿到数据时，再给「节点里的前三名」各补一次：
                // 单次抖动不能让整台源被判成「两样都拿不到」。
                if d0.ok == 0, !headRows.contains(where: { $0.r.ok > 0 }) {
                    for i in 0..<min(3, headRows.count) {
                        Thread.sleep(forTimeInterval: 1.0)
                        let again = Self.measure(headRows[i].node, target: head, budget: 4.0)
                        headRows[i].r = Self.merge(headRows[i].r, again)
                    }
                    headRows = sortRows(headRows)
                }
                rowSets.append(headRows)

                // 第二、三台：只用前 8 个节点，省时间又不丢结论
                let top = Array(headRows.prefix(8))
                for (ti, t) in region.targets.dropFirst().enumerated() {
                    await MainActor.run {
                        me.progress = "[\(ri + 1)/\(regions.count)] \(region.name) · 第 \(ti + 2) 台 × 前 8 个节点"
                    }
                    let dd0 = Self.measure(nil, target: t, budget: 4.0)
                    // 同样：判死前补一次，别让一台源抖一下就把这台主机判成「不通」
                    let dd: RunResult = dd0.ok > 0 ? dd0
                        : Self.merge(dd0, Self.measure(nil, target: t, budget: 4.0))
                    let tbox = NBBox([RunResult](repeating: RunResult(), count: top.count))
                    let tlock = NSLock()
                    let tgrp = DispatchGroup()
                    for (i, item) in top.enumerated() {
                        tgrp.enter()
                        DispatchQueue.global(qos: .utility).async {
                            sem.wait()
                            let r = Self.measure(item.node, target: t, budget: 4.0)
                            tlock.lock(); tbox.value[i] = r; tlock.unlock()
                            sem.signal()
                            tgrp.leave()
                        }
                    }
                    tgrp.wait()
                    directs.append(dd)
                    let tRows: [(node: SsNode, r: RunResult)] =
                        zip(top.map { $0.node }, tbox.value).map { (node: $0.0, r: $0.1) }
                    rowSets.append(tRows)
                }

                perRegion.append((region: region, direct: directs, rows: rowSets))
                await MainActor.run {
                    me.progress = "[\(ri + 1)/\(regions.count)] \(region.name) 测完"
                }
            }

            // 出报告 + 按主机落地
            var lines: [String] = []
            var overview: [String] = []
            var routeLines: [String] = []
            lines.append("节点体检 · \(stamp) · 清单 v\(playlist.version)")
            lines.append("方法：每区最多 3 台代表台，同一台源分别用「直连」和「每个节点」各打一遍，一路跟到真分片（302 → m3u8 → 分片，最多 400KB），看谁真拿到数据——不看延迟。")
            lines.append("判据：分片 ≥20KB 且 200/206 算「通」；吞吐 ≥\(Int(Self.gateKBps))KB/s 才算「能看」（540p 底线，1080p 要 350KB/s）。")
            lines.append("节点：内置 \(SsPool.builtin.count) + 订阅 \(SubImport.items.count) = \(nodes.count) 个 · 区：\(regions.count) 个")
            lines.append("")

            for item in perRegion {
                let region = item.region
                lines.append("【\(region.name)】")
                lines.append(Self.pad("代表台", 14) + Self.pad("直连", 22)
                             + Self.pad("最优节点", 30) + "结论")

                var directCount = 0, nodeCount = 0, deadCount = 0
                for (i, t) in region.targets.enumerated() {
                    let direct = i < item.direct.count ? item.direct[i] : RunResult()
                    let rows = i < item.rows.count ? item.rows[i] : []
                    let d = Self.decide(direct: direct, rows: rows)
                    // 表格「最优节点」列直接用 decide 选中的那一个 —— 两边各算一次会出现
                    // 「最优列写新加坡-IEPL-Basic、结论列写走节点 hk3」这种自相矛盾。
                    let shown = d.picked
                    lines.append(Self.pad(t.label, 14) + Self.pad(Self.cell(direct), 22)
                                 + Self.pad(shown.map { "\($0.node.label) \(Self.cell($0.r))" } ?? "—", 30)
                                 + d.advice)
                    routeLines.append("\(region.key) · \(t.host) = " + d.advice)

                    // 落地：按**主机**钉，不按整个区一刀切。
                    // 欧美区里 31.43/88.212 直连就通、2k/primep2 直连必 403，
                    // 一个区一个结论会把这两种台拧成同一种走法，必有一半是错的。
                    let h = t.host.lowercased()
                    if let n = d.pin {
                        Tunnel.shared.forceHost(h)
                        UserDefaults.standard.set(n.label, forKey: "node.host.best.\(h)")
                        nodeCount += 1
                    } else if d.forceTunnel, !d.dead {
                        Tunnel.shared.forceHost(h)
                        UserDefaults.standard.removeObject(forKey: "node.host.best.\(h)")
                        nodeCount += 1
                    } else if direct.ok > 0 {
                        Tunnel.shared.releaseHost(h)
                        UserDefaults.standard.removeObject(forKey: "node.host.best.\(h)")
                        directCount += 1
                    } else {
                        deadCount += 1
                    }
                    UserDefaults.standard.set(d.advice, forKey: "node.host.advice.\(h)")
                    // 这台主机本轮在真机上测过了：站点下发的按主机规则要给它让路
                    // （优先级是本机实测 > 站点 zone_routes，不然每次启动都被下发覆盖回去）
                    UserDefaults.standard.set(Date(), forKey: "node.bench.host.\(h)")
                }

                // 区级兜底（老逻辑还按区查，写真机上最优的那个标签）
                let regionBest: (node: SsNode, r: RunResult)? = {
                    guard let rs = item.rows.first else { return nil }
                    let usable = rs.filter { $0.r.usable }
                    return usable.isEmpty ? nil : usable.max(by: { $0.r.kBps < $1.r.kBps })
                }()
                if let rb = regionBest {
                    UserDefaults.standard.set(rb.node.label, forKey: "node.best.\(region.key)")
                } else {
                    UserDefaults.standard.removeObject(forKey: "node.best.\(region.key)")
                }
                UserDefaults.standard.set(Date(), forKey: "node.bench.at.\(region.key)")

                overview.append(Self.pad(region.name, 16)
                                + Self.pad("直连 \(directCount) 台", 16)
                                + Self.pad("走节点 \(nodeCount) 台", 18)
                                + (deadCount > 0 ? "不通 \(deadCount) 台" : ""))

                Diag.shared.add("节点体检 · \(region.name)：直连 \(directCount) / 走节点 \(nodeCount) / 不通 \(deadCount)")
                lines.append("")
            }

            var out: [String] = []
            out.append(contentsOf: lines.prefix(5))
            out.append("【总览】")
            out.append(Self.pad("区", 16) + Self.pad("直连", 16) + Self.pad("走节点", 18) + "不通")
            out.append(contentsOf: overview)
            out.append("")
            out.append("【明细】")
            out.append(contentsOf: lines.dropFirst(5))
            out.append("【落地明细】")
            out.append(contentsOf: routeLines)
            out.append("")
            out.append("提示：报告可整段复制发我，我按这份把每个区的默认走法固化进配置（以后重装、换节点都不用再盲猜）。")

            let text = out.joined(separator: "\n")
            await MainActor.run {
                me.running = false
                me.progress = "体检完成（\(regions.count) 个区 · 用时 \(Int(Date().timeIntervalSince(started))) 秒）"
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

    static func first(_ r: RunResult) -> String {
        r.avgFirst.map { String(format: "%.2fs", $0) } ?? "—"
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

/// 并发写结果用的小盒子（Swift 5 里直接改捕获的 var 数组会警告）
final class NBBox<T> {
    var value: T
    init(_ v: T) { value = v }
}
