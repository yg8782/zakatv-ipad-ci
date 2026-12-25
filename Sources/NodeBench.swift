import Foundation
import Combine

/// 节点体检：把**订阅里所有节点**逐个拿去打「欧美成人」和「台湾成人」两个区的真实源，
/// 每个区算出最优节点，然后自动按区应用（不用手工挑、也不用靠延迟猜）。
///
/// 为什么必须在真机上跑：机场节点域名走阿里云 GTM，只对用户所在网络回 A 记录，
/// 服务端那边解析不出来，所以「哪个节点能打通哪一区的源」只有用户自己的网络知道。
///
/// 判据不是延迟，是**能不能拿到数据**：
///   欧美源（荷兰/斯洛伐克/芝加哥）对亚洲出口直接 403 —— 延迟再低也是 0 字节；
///   台湾成人面板只对台湾 IP 开口 —— 香港节点握手成功但一个字节都不给。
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
        let key: String        // UserDefaults 里的 key 后缀
        let name: String
        let targets: [Target]
    }

    struct NodeResult {
        var ok = 0
        var total = 0
        var firstSum: Double = 0
        var firstN = 0
        var bytes = 0
        var seconds: Double = 0
        var bestFirst: Double? = nil

        var avgFirst: Double? { firstN > 0 ? firstSum / Double(firstN) : nil }
        var kBps: Double { seconds > 0 ? Double(bytes) / 1024.0 / seconds : 0 }
    }

    private let lock = NSLock()
    private var busy = false

    // MARK: - 区与代表台

    /// 从清单里挑两个区的代表台：每区最多 3 台，按「主机互不相同」挑，
    /// 这样才能覆盖到该区不同的机器（同一台机器测三遍没意义）。
    static func regions(from playlist: PlaylistDTO) -> [Region] {
        func pick(_ groupId: String, _ limit: Int) -> [Target] {
            guard let g = playlist.groups.first(where: { $0.id == groupId }) else { return [] }
            var seenHost = Set<String>()
            var out: [Target] = []
            for ch in g.channels {
                for s in ch.sources {
                    guard let raw = s.url, let u = URL(string: raw),
                          u.scheme?.lowercased() == "http",        // 体检只走明文 HTTP（隧道里不做 TLS）
                          let host = u.host, !host.isEmpty else { continue }
                    if seenHost.contains(host) { continue }
                    seenHost.insert(host)
                    let port = UInt16(u.port ?? 80)
                    var path = u.path.isEmpty ? "/" : u.path
                    if let q = u.query, !q.isEmpty { path += "?" + q }
                    out.append(Target(label: ch.name, host: host, port: port, path: path))
                    break
                }
                if out.count >= limit { break }
            }
            return out
        }
        var out: [Region] = []
        let eu = pick("adult_eu", 3)
        if !eu.isEmpty { out.append(Region(key: "adult_eu", name: "欧美成人", targets: eu)) }
        let tw = pick("adult", 3)
        if !tw.isEmpty { out.append(Region(key: "adult", name: "台湾成人", targets: tw)) }
        return out
    }

    // MARK: - 开始

    func start(playlist: PlaylistDTO) {
        lock.lock()
        if busy { lock.unlock(); return }
        busy = true
        lock.unlock()
        let regions = Self.regions(from: playlist)
        guard !regions.isEmpty else {
            running = false
            progress = "清单里没有可测的台（欧美/台湾成人区都需要 http 源）"
            return
        }
        running = true
        progress = "开始体检：\(SsPool.nodes.count) 个节点 × \(regions.reduce(0) { $0 + $1.targets.count }) 台"
        report = ""

        Task.detached(priority: .utility) { [weak self] in
            guard let me = self else { return }
            let started = Date()
            let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let stamp = fmt.string(from: started)
            var lines: [String] = []
            lines.append("节点体检 · \(stamp) · 清单 v\(playlist.version)")
            lines.append("方法：每个节点分别去打该区的真实源，一路跟到真分片（302 → m3u8 → 分片，拿 400KB 实测），不只看延迟——看拿到多少数据。")
            lines.append("")

            for region in regions {
                let nodes = SsPool.nodes
                var table: [(node: SsNode, r: NodeResult)] = []
                for (ni, node) in nodes.enumerated() {
                    var agg = NodeResult()
                    for (ti, t) in region.targets.enumerated() {
                        await MainActor.run {
                            me.progress = "[\(region.name)] \(node.label) · 第 \(ti + 1)/\(region.targets.count) 台（\(t.label)） · 节点 \(ni + 1)/\(nodes.count)"
                        }
                        let t0 = Date()
                        let r = Tunnel.shared.benchVia(node, host: t.host, port: t.port,
                                                       path: t.path, budget: 4.5)
                        let dt = Date().timeIntervalSince(t0)
                        agg.total += 1
                        // 判据是「真分片」，不是「清单」：m3u8 只有几百字节（DORCEL 实测 426B），
                        // 拿清单当通过 = 把「节点能不能播这台」测成全靠运气。真分片 20KB 起步。
                        if r.bytes >= 20_000, r.code == 200 || r.code == 206 {
                            agg.ok += 1
                            agg.bytes += r.bytes
                            agg.seconds += dt
                            if let f = r.first {
                                agg.firstSum += f
                                agg.firstN += 1
                                agg.bestFirst = min(agg.bestFirst ?? f, f)
                            }
                        }
                    }
                    table.append((node, agg))
                    let tag = "\(node.label) \(agg.ok)/\(agg.total)"
                    Diag.shared.addThrottled("节点体检 · \(region.name) · \(tag)", key: "nb.\(region.key).\(node.label)", seconds: 5)
                }

                // 先把「能拿到数据」的排前面，再看吞吐，最后看首字节
                table.sort { a, b in
                    if a.r.ok != b.r.ok { return a.r.ok > b.r.ok }
                    if abs(a.r.kBps - b.r.kBps) > 40 { return a.r.kBps > b.r.kBps }
                    return (a.r.avgFirst ?? 9) < (b.r.avgFirst ?? 9)
                }

                lines.append("【\(region.name)】测 \(region.targets.count) 台："
                             + region.targets.map { $0.label }.joined(separator: " / "))
                func pad(_ s: String, _ n: Int) -> String {
                    // 中文按 2 个字宽算，表格才对得齐
                    let w = s.reduce(0) { $0 + ($1.unicodeScalars.first!.value > 0x2E80 ? 2 : 1) }
                    return s + String(repeating: " ", count: max(0, n - w))
                }
                lines.append(pad("节点", 10) + pad("通过", 8) + pad("首字节", 10) + "吞吐")
                for row in table {
                    let pass = "\(row.r.ok)/\(row.r.total)"
                    let fb = row.r.avgFirst.map { String(format: "%.2fs", $0) } ?? "—"
                    let tp = row.r.ok > 0 ? String(format: "%.0f KB/s", row.r.kBps) : "—"
                    lines.append(pad(row.node.label, 10) + pad(pass, 8) + pad(fb, 10) + tp)
                }
                let winner = table.first
                if let w = winner, w.r.ok > 0 {
                    UserDefaults.standard.set(w.node.label, forKey: "node.best.\(region.key)")
                    UserDefaults.standard.set(Date(), forKey: "node.best.at.\(region.key)")
                    lines.append("→ 本区最优：\(w.node.label)（\(w.r.ok)/\(w.r.total) 台拿到数据，"
                                 + String(format: "%.0f KB/s", w.r.kBps) + "）已自动应用")
                    Diag.shared.add("节点体检 · \(region.name) 最优：\(w.node.label)（\(w.r.ok)/\(w.r.total)）")
                } else {
                    lines.append("→ 本区这轮没有任何节点拿到数据：保留原设置，不动。"
                                 + "（先确认这些台直连能不能看，再看节点是否都欠费/限速）")
                    Diag.shared.add("节点体检 · \(region.name)：全部节点 0 数据，保留原设置")
                }
                lines.append("")
            }

            lines.append("提示：报告可整段复制发我，我按这份把默认顺序固化进配置（以后重装也不用再测）。")
            let text = lines.joined(separator: "\n")
            await MainActor.run {
                me.running = false
                me.progress = "体检完成（用时 \(Int(Date().timeIntervalSince(started))) 秒）"
                me.report = text
            }
            me.lock.lock(); me.busy = false; me.lock.unlock()
        }
    }
}
