import Foundation
import SwiftUI

/// 全区严格自检：直接测出「这个区为什么不能看」，不用用户描述现象。
///
/// 以前的「播放自检」只是把播放过程记下来 —— 用户要描述半天（卡、花屏、黑、等两分钟），
/// 还常常说不清是哪一台、哪一步断的。这里反过来：对清单里每一台的首源做网络层体检，
/// 把结果归类成根因，最后每个区给一行结论。
///
/// 体检链路跟真播放一致（同一套 UA、跟随 302、清单相对地址按最终地址补全、
/// 分片用第一个真去拉），所以「这里判死」≈「点开就是黑屏」。
enum SelfCheck {

    enum Verdict: String {
        case ok            = "通"
        case dns           = "域名解析不了"
        case refused       = "连接被拒/重置"
        case timeout       = "连接超时"
        case forbid        = "HTTP 403 被拒"
        case notFound      = "HTTP 404 不存在"
        case server        = "HTTP 5xx 源站/网关错误"
        case other         = "HTTP 其它错误"
        case empty         = "返回空内容"
        case vod           = "点播清单(播完即停)"
        case segDead       = "清单通但分片拉不到"
        case bad           = "地址不合法"

        /// 一句话说清这条该怎么理解 —— 自检报告里直接给用户看的是这句，不是错误码。
        var explain: String {
            switch self {
            case .ok:        return "能播"
            case .dns:       return "你的网络解析不了这个域名"
            case .refused:   return "连到一半被掐断（源站或中间设备）"
            case .timeout:   return "你的网络到这台机器不通/太慢"
            case .forbid:    return "源站拒绝你的 IP 或账号"
            case .notFound:  return "该频道已下架"
            case .server:    return "源站或它前面的网关出错"
            case .other:     return "源站回了个异常状态"
            case .empty:     return "源站什么都没给"
            case .vod:       return "这是一段点播，播完就停，必然卡住"
            case .segDead:   return "清单能拿到，但里面的分片拉不到"
            case .bad:       return "清单里这条地址本身有问题"
            }
        }

        var isOK: Bool { self == .ok }
    }

    struct Row: Identifiable {
        let id = UUID()
        var group: String
        var channel: String
        var url: String
        var host: String
        var verdict: Verdict
        var detail: String
        var ms: Int
        /// 首源不通时，备源测出来什么（有备源才有值）
        var backupVerdict: Verdict?
    }

    // MARK: - 单个地址体检

    private static func makeSession(tunnel: Bool = false) -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        if tunnel {
            // 走节点的那几条线路是跨境的，6 秒不够（实测台湾节点拉清单 0.3~4 秒）
            c.timeoutIntervalForRequest = 9
            c.timeoutIntervalForResource = 14
            if let p = Tunnel.shared.proxiedSession, Tunnel.shared.port != 0 {
                _ = p
                c.connectionProxyDictionary = [
                    "SOCKSEnable": 1,
                    "SOCKSProxy": "127.0.0.1",
                    "SOCKSPort": Int(Tunnel.shared.port),
                ] as [AnyHashable: Any]
            }
        } else {
            c.timeoutIntervalForRequest = 6
            c.timeoutIntervalForResource = 9
        }
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: c)
    }

    private static let sessLock = NSLock()
    private static var directSess: URLSession?
    private static var tunnelSess: URLSession?

    /// 按地址选出口：需要出境的（YouTube / 直连已被证实不通的主机）走节点。
    /// 自检必须和真播放走同一条路，否则「自检说不通、点开能播」这种假报告没意义。
    private static func session(for raw: String) -> URLSession {
        let needTunnel = Tunnel.shared.shouldProxy(raw)
        sessLock.lock()
        defer { sessLock.unlock() }
        if needTunnel {
            if let s = tunnelSess { return s }
            let s = makeSession(tunnel: true)
            tunnelSess = s
            return s
        }
        if let s = directSess { return s }
        let s = makeSession()
        directSess = s
        return s
    }

    /// 只读前若干字节就断开 —— 直播裸流是无限的，绝不能整个读完。
    private static func fetchHead(_ u: URL, session: URLSession, maxBytes: Int) async throws -> (Int, URL, Data) {
        var r = URLRequest(url: u)
        r.timeoutInterval = 6
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        let (bytes, resp) = try await session.bytes(for: r)
        var data = Data()
        data.reserveCapacity(min(maxBytes, 8192))
        for try await b in bytes {
            data.append(b)
            if data.count >= maxBytes { break }
        }
        let h = resp as? HTTPURLResponse
        return (h?.statusCode ?? 0, h?.url ?? u, data)
    }

    /// 清单里最后几个分片的绝对地址（按最终地址补全，和真播放完全一致）。
    ///
    /// 为什么验尾巴、不验开头：有一类源站只保留最新的几片，清单里却仍列着 30 片
    /// —— 大立电视台实测（2026-12-24）：第一片 177231.ts 回 404，最后 8 片 177262~177269
    /// 全部 200、4.7MB。播放器是从 live edge 起播的，验开头等于「拿一片已经被删的」
    /// 去判整台死刑，报告就成了「清单通但分片拉不到」，而它其实能播。
    private static func liveSegments(_ text: String, base: URL, take: Int = 2) -> [String] {
        var out: [String] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { continue }
            if let abs = URL(string: t, relativeTo: base)?.absoluteURL.absoluteString {
                out.append(abs)
            } else {
                out.append(t)
            }
        }
        return Array(out.suffix(take))
    }

    private static func probe(_ raw: String) async -> (Verdict, String, Int) {
        guard let u = URL(string: raw), u.host != nil else { return (.bad, raw, 0) }
        // 出口按地址选：YouTube / 已被证实直连不通的主机走节点，其余直连
        let sess = session(for: raw)
        let t0 = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }

        do {
            let (code, finalURL, data) = try await fetchHead(u, session: sess, maxBytes: 48 * 1024)
            let took = ms()

            if code == 403 { return (.forbid, "HTTP 403 · \(finalURL.host ?? "-")", took) }
            if code == 404 { return (.notFound, "HTTP 404 · \(finalURL.host ?? "-")", took) }
            if (500..<600).contains(code) { return (.server, "HTTP \(code) · \(finalURL.host ?? "-")", took) }
            guard (200..<400).contains(code) else { return (.other, "HTTP \(code) · \(finalURL.host ?? "-")", took) }

            let text = String(data: data, encoding: .utf8) ?? ""
            if text.contains("#EXTM3U") {
                if text.contains("#EXT-X-ENDLIST") { return (.vod, "清单带 ENDLIST · \(finalURL.host ?? "-")", took) }
                let segCount = text.split(separator: "\n").filter {
                    let t = $0.trimmingCharacters(in: .whitespaces)
                    return !t.isEmpty && !t.hasPrefix("#")
                }.count
                guard segCount > 0 else { return (.vod, "清单里一个分片都没有", took) }
                guard let segs = liveSegments(text, base: finalURL, take: 2).reversed().first,
                      let su = URL(string: segs) else {
                    return (.segDead, "分片地址补不出来", took)
                }
                // 分片单独验一次（从尾巴往前试两片）：清单 200 但分片 403/404 的源，
                // 点开就是黑等一整轮，必须在这一层就判出来。
                var lastBad = 0
                for cand in liveSegments(text, base: finalURL, take: 2).reversed() {
                    guard let cu = URL(string: cand) else { continue }
                    do {
                        let (sc, _, sd) = try await fetchHead(cu, session: sess, maxBytes: 4096)
                        if (200..<400).contains(sc), !sd.isEmpty {
                            let via = Tunnel.shared.shouldProxy(raw) ? " · 走节点" : ""
                            return (.ok, "清单 \(segCount) 片 · 分片 \(sd.count/1024)KB · \(finalURL.host ?? "-")\(via)", took)
                        }
                        lastBad = sc
                    } catch {
                        lastBad = -1
                    }
                }
                if lastBad == -1 {
                    return (.segDead, "清单 \(segCount) 片，分片拉不到", took)
                }
                return (.segDead, "清单 \(segCount) 片，分片回 HTTP \(lastBad)", took)
            }

            // 裸流（.ts / .flv / 网关直出）：拿到头一段数据就算通
            if data.count >= 20 * 1024 { return (.ok, "裸流 \(data.count/1024)KB · \(finalURL.host ?? "-")", took) }
            if data.isEmpty { return (.empty, "200 但 0 字节 · \(finalURL.host ?? "-")", took) }
            return (.empty, "200 但只 \(data.count) 字节 · \(finalURL.host ?? "-")", took)
        } catch {
            let took = ms()
            if let e = error as? URLError {
                switch e.code {
                case .cannotFindHost, .dnsLookupFailed:
                    return (.dns, "解析不了 \(u.host ?? "-")", took)
                case .cannotConnectToHost, .networkConnectionLost, .badServerResponse:
                    return (.refused, "连不上 \(u.host ?? "-")（\(e.code.rawValue)）", took)
                case .timedOut:
                    return (.timeout, "\(u.host ?? "-") 6 秒没响应", took)
                case .secureConnectionFailed, .serverCertificateUntrusted:
                    return (.refused, "\(u.host ?? "-") 证书/TLS 不过", took)
                default:
                    return (.refused, "\(u.host ?? "-") \(e.localizedDescription)", took)
                }
            }
            return (.bad, shortErr(error), took)
        }
    }

    private static func shortErr(_ e: Error) -> String {
        let s = (e as NSError).localizedDescription
        return s.count > 40 ? String(s.prefix(40)) : s
    }

    // MARK: - 全区跑

    /// 自检报告。`onProgress` 每测完一批回调（(已完成, 总数)）。
    static func run(groups: [GroupDTO], version: String, playlistVersion: Int,
                    onProgress: @escaping @MainActor (Int, Int) -> Void) async -> String {
        struct Job { var group: String; var channel: String; var primary: String; var backup: String? }

        // 按主机分桶：同一台机器上的源一条一条测。
        // 面板类源（成人区那种）并发一多直接回 403，那样测出来的 403 是自检自己造成的，
        // 报告就假了 —— 所以宁可慢一点，也别把好源测死。
        var buckets: [String: [Job]] = [:]
        var hostOrder: [String] = []
        var total = 0
        for g in groups {
            for ch in g.channels {
                var urls = ch.sources.compactMap { $0.url }.filter { !$0.isEmpty }
                // 有网关的台（YouTube 那批直链只有 6 小时寿命）：
                // 先问网关要「此刻正在播」的地址，再拿它当首条去测 —— 否则自检测的是
                // 清单里那条早过期的死链，报告会把能播的台全判红。
                if let gw = ch.gw, !gw.isEmpty,
                   let live = await GwResolver.shared.resolveWithin(gw, seconds: 6) {
                    urls.insert(live, at: 0)
                }
                guard let first = urls.first else { continue }
                let h = URL(string: first)?.host ?? "-"
                buckets[h, default: []].append(Job(group: g.name, channel: ch.name,
                                                   primary: first,
                                                   backup: urls.count > 1 ? urls[1] : nil))
                if !hostOrder.contains(h) { hostOrder.append(h) }
                total += 1
            }
        }

        var rows: [Row] = []
        rows.reserveCapacity(total)
        var done = 0

        await withTaskGroup(of: [Row].self) { tg in
            var next = 0
            var running = 0
            let limit = 6

            func pump() {
                while running < limit, next < hostOrder.count {
                    let h = hostOrder[next]; next += 1; running += 1
                    let jobs = buckets[h] ?? []
                    tg.addTask {
                        var out: [Row] = []
                        // 连接层连续失败 3 次就短路：整台机器都不通，剩下的没必要各等 6 秒
                        var streak = 0
                        var shortCircuit: Verdict? = nil
                        for j in jobs {
                            if let sc = shortCircuit {
                                out.append(Row(group: j.group, channel: j.channel, url: j.primary,
                                               host: h, verdict: sc,
                                               detail: "同主机前面 3 条都不通，未重复测", ms: 0,
                                               backupVerdict: nil))
                                continue
                            }
                            let (v, d, ms) = await probe(j.primary)
                            var bv: Verdict? = nil
                            if !v.isOK, let b = j.backup {
                                bv = (await probe(b)).0
                            }
                            out.append(Row(group: j.group, channel: j.channel, url: j.primary,
                                           host: h, verdict: v, detail: d, ms: ms, backupVerdict: bv))
                            switch v {
                            case .timeout, .refused, .dns:
                                streak += 1
                                if streak >= 3 { shortCircuit = v }
                            default:
                                streak = 0
                            }
                        }
                        return out
                    }
                }
            }

            pump()
            while let batch = await tg.next() {
                running -= 1
                for r in batch { rows.append(r) }
                done += batch.count
                await onProgress(done, total)
                pump()
            }
        }

        return render(rows: rows, groups: groups, version: version, playlistVersion: playlistVersion)
    }

    // MARK: - 出报告

    private static func render(rows: [Row], groups: [GroupDTO], version: String, playlistVersion: Int) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        var out: [String] = []
        out.append("=== ZakaTV 全区严格自检 ===")
        out.append("版本 \(version) · 清单 v\(playlistVersion) · \(fmt.string(from: Date()))")
        out.append("共测 \(rows.count) 台（每台测首源；首源不通的再测一条备源）")
        out.append("")

        // 按清单里的分组顺序输出，没测到的分组也要出现
        var order: [String] = []
        for g in groups where !order.contains(g.name) { order.append(g.name) }
        for r in rows where !order.contains(r.group) { order.append(r.group) }

        for name in order {
            let rs = rows.filter { $0.group == name }
            guard !rs.isEmpty else { continue }
            let okN = rs.filter { $0.verdict.isOK }.count
            out.append("【\(name)】\(rs.count) 台 → 通 \(okN) / 不通 \(rs.count - okN)")

            // 根因归类：按「判定 + 主机」聚合，最多的排前面
            var buckets: [String: Int] = [:]
            for r in rs where !r.verdict.isOK {
                buckets["\(r.verdict.rawValue)|\(r.host)", default: 0] += 1
            }
            let top = buckets.sorted { $0.value > $1.value }.prefix(4)
            for (k, n) in top {
                let parts = k.split(separator: "|", maxSplits: 1)
                let v = Verdict(rawValue: String(parts[0])) ?? .other
                let h = parts.count > 1 ? String(parts[1]) : "-"
                out.append("  · \(n) 台 · \(h) → \(v.rawValue)：\(v.explain)")
            }
            if okN > 0 {
                let okHosts = Set(rs.filter { $0.verdict.isOK }.map { $0.host })
                out.append("  · 能播的走：\(okHosts.sorted().joined(separator: "、"))")
            }
            out.append("  —— 逐台 ——")
            for r in rs {
                var line = "  \(pad(r.channel, 12)) \(pad(r.verdict.rawValue, 14)) \(r.ms)ms  \(r.detail)"
                if let b = r.backupVerdict { line += " · 备源：\(b.rawValue)" }
                out.append(line)
            }
            out.append("")
        }

        // 全局结论：同一个主机大面积同一个错，基本就是那条链路的事，不是播放器的事
        var hostBad: [String: [Verdict: Int]] = [:]
        for r in rows where !r.verdict.isOK { hostBad[r.host, default: [:]][r.verdict, default: 0] += 1 }
        let big = hostBad.sorted { a, b in
            a.value.values.reduce(0, +) > b.value.values.reduce(0, +)
        }.prefix(5)
        if !big.isEmpty {
            out.append("=== 一共这几条链路在拖后腿 ===")
            for (h, m) in big {
                let n = m.values.reduce(0, +)
                let detail = m.sorted { $0.value > $1.value }.map { "\($0.key.rawValue) \($0.value)" }.joined(separator: "、")
                out.append("  \(h)  \(n) 台不通（\(detail)）")
            }
            out.append("")
        }
        out.append("=== 完 · 整段复制发我即可 ===")
        return out.joined(separator: "\n")
    }

    private static func pad(_ s: String, _ n: Int) -> String {
        // 中文按 2 个宽度算，让列对齐
        var w = 0
        for ch in s.unicodeScalars { w += ch.value > 0x2000 ? 2 : 1 }
        if w >= n { return s }
        return s + String(repeating: " ", count: n - w)
    }
}

/// 设置页里驱动自检的壳（全局单例：关掉设置页也继续测完，回来还能看报告）
final class SelfCheckModel: ObservableObject {
    static let shared = SelfCheckModel()
    @Published var running = false
    @Published var progress = ""
    @Published var report = ""

    private init() {}

    @MainActor
    func start(store: LiveStore) {
        guard !running, !store.groups.isEmpty else { return }
        running = true
        report = ""
        progress = "准备中…"
        let groups = store.groups
        let ver = Diag.shared.versionLine
        let pv = store.playlist.version
        Task { @MainActor in
            let text = await SelfCheck.run(groups: groups, version: ver, playlistVersion: pv) { done, total in
                self.progress = "已测 \(done)/\(total)"
            }
            self.report = text
            self.progress = "测完了 · 整段复制发我"
            self.running = false
            Diag.shared.add("全区严格自检完成 · \(groups.count) 个区")
        }
    }
}
