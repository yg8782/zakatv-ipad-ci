import Foundation
import Combine

/// 节点体检：把「直连」和每一个节点（内置 9 个 + 订阅导入的）拿去打**清单里每一个区**的真实源，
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
/// 分片 ≥20KB 且 200/206 才算这个方式在这个区可用（只拿到几百字节清单不算）。
final class NodeBenchModel: ObservableObject {

    static let shared = NodeBenchModel()

    @Published var running = false
    @Published var progress = ""
    @Published var report = ""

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

    struct RunResult {
        var ok = 0
        var total = 0
        var bytes = 0
        var firstSum: Double = 0
        var firstN = 0
        var seconds: Double = 0
        var bestFirst: Double? = nil

        var avgFirst: Double? { firstN > 0 ? firstSum / Double(firstN) : nil }
        var kBps: Double { seconds > 0 ? Double(bytes) / 1024.0 / seconds : 0 }
        var score: Double { Double(ok) * 10_000 + kBps }
    }

    private let lock = NSLock()
    private var busy = false

    // MARK: - 区与代表台

    /// 清单里每一个「有明文 http 源」的组都算一个区，每区最多挑 2 台代表台（主机去重）：
    /// 同一台机器测三遍没意义，但只测 1 台又容易被单条源误导。
    /// YouTube 那个组是 https，隧道里不做 TLS，自动跳过（它本来就走网关）。
    static func regions(from playlist: PlaylistDTO, perRegion limit: Int = 2) -> [Region] {
        var out: [Region] = []
        for g in playlist.groups {
            var seenHost = Set<String>()
            var targets: [Target] = []
            for ch in g.channels {
                for s in ch.sources {
                    guard let raw = s.url, let u = URL(string: raw),
                          u.scheme?.lowercased() == "http",
                          let host = u.host, !host.isEmpty else { continue }
                    if seenHost.contains(host) { continue }
                    seenHost.insert(host)
                    let port = UInt16(u.port ?? 80)
                    var path = u.path.isEmpty ? "/" : u.path
                    if let q = u.query, !q.isEmpty { path += "?" + q }
                    targets.append(Target(label: ch.name, host: host, port: port, path: path))
                    break
                }
                if targets.count >= limit { break }
            }
            if !targets.isEmpty {
                out.append(Region(key: g.id, name: g.name, targets: targets))
            }
        }
        return out
    }

    // MARK: - 实测

    /// 一种走法（node == nil 即直连）打某区的全部代表台。
    static func measure(_ node: SsNode?, region: Region, budget: Double) -> RunResult {
        var agg = RunResult()
        for t in region.targets {
            let t0 = Date()
            let r: (first: Double?, bytes: Int, code: Int)
            if let n = node {
                r = Tunnel.shared.benchVia(n, host: t.host, port: t.port, path: t.path, budget: budget)
            } else {
                r = Tunnel.shared.benchDirect(host: t.host, port: t.port, path: t.path, budget: budget)
            }
            let dt = max(0.2, Date().timeIntervalSince(t0))
            agg.total += 1
            guard r.bytes >= 20_000, r.code == 200 || r.code == 206 else { continue }
            agg.ok += 1
            agg.bytes += r.bytes
            agg.seconds += dt
            if let f = r.first {
                agg.firstSum += f
                agg.firstN += 1
                agg.bestFirst = min(agg.bestFirst ?? f, f)
            }
        }
        return agg
    }

    // MARK: - 开始

    func start(playlist: PlaylistDTO) {
        lock.lock()
        if busy { lock.unlock(); return }
        busy = true
        lock.unlock()

        let nodes = SsPool.nodes
        // 订阅节点多的时候每区只测 1 台，否则整轮会拖到十几分钟
        let per = nodes.count > 14 ? 1 : 2
        let regions = Self.regions(from: playlist, perRegion: per)
        guard !regions.isEmpty else {
            running = false
            progress = "清单里没有可测的明文 http 源"
            lock.lock(); busy = false; lock.unlock()
            return
        }
        running = true
        progress = "开始体检：\(regions.count) 个区 × 每区 \(per) 台 ×（直连 + \(nodes.count) 个节点）"
        report = ""

        Task.detached(priority: .utility) { [weak self] in
            guard let me = self else { return }
            let started = Date()
            let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let stamp = fmt.string(from: started)

            var results: [(region: Region, direct: RunResult, rows: [(node: SsNode, r: RunResult)])] = []

            for (ri, region) in regions.enumerated() {
                // ① 直连打一遍（对照组）
                await MainActor.run {
                    me.progress = "[\(ri + 1)/\(regions.count)] \(region.name) · 直连"
                }
                let direct = Self.measure(nil, region: region, budget: 3.5)

                // ② 每个节点打一遍（3 路并发，别把一条手机带宽塞满）
                let box = NBBox([RunResult](repeating: RunResult(), count: nodes.count))
                let rlock = NSLock()
                // 节点多（整份订阅内置）时并发提到 6，否则一轮体检要等十几分钟
                let sem = DispatchSemaphore(value: nodes.count > 20 ? 6 : 3)
                let grp = DispatchGroup()
                for (i, node) in nodes.enumerated() {
                    grp.enter()
                    DispatchQueue.global(qos: .utility).async {
                        sem.wait()
                        let r = Self.measure(node, region: region, budget: 3.5)
                        rlock.lock(); box.value[i] = r; rlock.unlock()
                        sem.signal()
                        grp.leave()
                    }
                }
                grp.wait()

                let rows = zip(nodes, box.value).map { (node: $0.0, r: $0.1) }
                results.append((region: region, direct: direct, rows: rows))
                await MainActor.run {
                    me.progress = "[\(ri + 1)/\(regions.count)] \(region.name) 测完"
                }
            }

            // ③ 出报告 + 按区落地
            var lines: [String] = []
            var overview: [String] = []
            lines.append("节点体检 · \(stamp) · 清单 v\(playlist.version)")
            lines.append("方法：每个区最多 \(per) 台代表台，**同一台源**分别用「直连」和「每个节点」各打一遍，一路跟到真分片（302 → m3u8 → 分片，最多 400KB），看谁真拿到数据——不看延迟。")
            lines.append("节点：内置 \(SsPool.builtin.count) + 订阅 \(SubImport.items.count) = \(nodes.count) 个 · 区：\(regions.count) 个")
            lines.append("")

            for item in results {
                let region = item.region
                let direct = item.direct
                var rows = item.rows

                // 能拿到数据的排前面；同档再看吞吐；最后看首字节
                rows.sort { a, b in
                    if a.r.ok != b.r.ok { return a.r.ok > b.r.ok }
                    if abs(a.r.kBps - b.r.kBps) > 40 { return a.r.kBps > b.r.kBps }
                    return (a.r.avgFirst ?? 9) < (b.r.avgFirst ?? 9)
                }
                let best = rows.first(where: { $0.r.ok > 0 })

                // 结论：直连 vs 最优节点
                var advice = ""
                var chosen: SsNode? = nil
                let dOK = direct.ok > 0
                let nOK = (best?.r.ok ?? 0) > 0

                if !dOK && !nOK {
                    advice = "两样都拿不到数据（这台源本身可能死了）"
                } else if dOK && !nOK {
                    advice = "直连（节点一个都拿不到数据）"
                } else if !dOK, let b = best {
                    advice = "走节点 \(b.node.label)"
                    chosen = b.node
                } else if let b = best {
                    // 两边都通：节点要明显更好（通过台数更多，或吞吐高 25% 以上）才值得多跳一次
                    if b.r.ok > direct.ok || b.r.kBps > direct.kBps * 1.25 {
                        advice = "走节点 \(b.node.label)"
                        chosen = b.node
                    } else {
                        advice = "直连（节点没更快，少一跳）"
                    }
                }

                // 落地：选了节点就把这两台的主机钉成走隧道；选了直连就把以前的钉住解掉
                let hosts = region.targets.map { $0.host.lowercased() }
                if let n = chosen {
                    for h in hosts { Tunnel.shared.forceHost(h) }
                    if region.key == "adult" || region.key == "adult_eu" {
                        UserDefaults.standard.set(n.label, forKey: "node.best.\(region.key)")
                        UserDefaults.standard.set(Date(), forKey: "node.best.at.\(region.key)")
                    }
                } else if dOK {
                    for h in hosts { Tunnel.shared.releaseHost(h) }
                    if region.key == "adult" || region.key == "adult_eu" {
                        UserDefaults.standard.removeObject(forKey: "node.best.\(region.key)")
                    }
                }
                UserDefaults.standard.set(advice, forKey: "node.advice.\(region.key)")

                overview.append(Self.pad(region.name, 16)
                                + Self.pad(Self.cell(direct), 20)
                                + Self.pad(best.map { "\($0.node.label) \(Self.cell($0.r))" } ?? "—", 26)
                                + advice)

                lines.append("【\(region.name)】测 \(region.targets.count) 台："
                             + region.targets.map { $0.label }.joined(separator: " / "))
                lines.append(Self.pad("方式", 10) + Self.pad("通过", 9)
                             + Self.pad("首字节", 10) + "吞吐")
                lines.append(Self.pad("直连", 10) + Self.pad("\(direct.ok)/\(direct.total)", 9)
                             + Self.pad(Self.first(direct), 10) + Self.rate(direct))
                // 内置整份订阅后节点有 60 个，明细只列前几名（全量在「通过」列里已经体现不出来）
                let shown = Array(rows.prefix(4))
                for row in shown {
                    lines.append(Self.pad(row.node.label, 20) + Self.pad("\(row.r.ok)/\(row.r.total)", 9)
                                 + Self.pad(Self.first(row.r), 10) + Self.rate(row.r))
                }
                if rows.count > shown.count {
                    let rest = rows.count - shown.count
                    let dead = rows.filter { $0.r.ok == 0 }.count
                    lines.append("（其余 \(rest) 个节点没列出；其中 \(dead) 个这区 0 数据）")
                }
                lines.append("→ \(advice)（已按这个落地，切台立刻生效）")
                Diag.shared.add("节点体检 · \(region.name)：\(advice)")
                lines.append("")
            }

            var out: [String] = []
            out.append(contentsOf: lines.prefix(4))
            out.append("【总览】")
            out.append(Self.pad("区", 16) + Self.pad("直连", 20) + Self.pad("最优节点", 26) + "建议")
            out.append(contentsOf: overview)
            out.append("")
            out.append(contentsOf: lines.dropFirst(4))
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
        guard r.ok > 0 else { return "—" }
        if r.kBps >= 1024 { return String(format: "%.1f MB/s", r.kBps / 1024) }
        return String(format: "%.0f KB/s", r.kBps)
    }

    static func cell(_ r: RunResult) -> String {
        "\(r.ok)/\(r.total) " + rate(r)
    }
}

/// 并发写结果用的小盒子（Swift 5 里直接改捕获的 var 数组会警告）
final class NBBox<T> {
    var value: T
    init(_ v: T) { value = v }
}
