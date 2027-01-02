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
        /// 首源这一刻不通、备源能播。**算通** —— 以前这种被算成「不通」，
        /// 报告里整区看着全红，用户以为整区废了，其实一点就能播。
        case okBackup      = "通(备)"
        case dns           = "域名解析不了"
        case refused       = "连接被拒/重置"
        case timeout       = "连接超时"
        case forbid        = "HTTP 403 被拒"
        /// 我们自己把面板的连接槽位占满了（403/407/509 里的一种），不是源坏了。
        /// 判据：同一条 URL 隔一两秒再来就好了 —— 实测 629205 第一次 407、4 秒后 200。
        case slotClash     = "面板槽位冲突"
        case notFound      = "HTTP 404 不存在"
        case server        = "HTTP 5xx 源站/网关错误"
        case other         = "HTTP 其它错误"
        case empty         = "返回空内容"
        case vod           = "点播清单(播完即停)"
        case segDead       = "清单通但分片拉不到"
        case bad           = "地址不合法"
        /// 115 云盘：清单里写的是 `c115:<pickcode>`，不是网址。
        /// 这类要按「115 换址 → master → 子清单 → 首片」那条真播放链去验（带登录态），
        /// 不能当 URL 直连 —— 以前整区报「地址不合法」就是把它当网址了。
        case cloudOK       = "115 云盘 通"
        case cloudDead     = "115 云盘 断"
        /// 磁力条目（`vmg:`）要等 peer，根本不走 HTTP，自检不测它。
        case magnet      = "磁力片(不测)"
        /// 同区同批（同一个 115 文件夹同一账号），已抽查过，这一台没单独测。
        case skipped      = "同批抽样未测"
        /// 本机导入的文件（`localv:<id>`）：不走网络，查文件在不在、读不读得到。
        case localOK      = "本机文件 在"
        case localDead    = "本机文件 找不到"
        /// MissAV 那类片源：静态清单必须带「取票」那套身份才给，直连 403 是常态，
        /// 不能算「这台坏了」——真播的时候走取票/中继那条路。
        case ticket       = "片源需取票(不判死)"

        /// 一句话说清这条该怎么理解 —— 自检报告里直接给用户看的是这句，不是错误码。
        var explain: String {
            switch self {
            case .ok:        return "能播"
            case .okBackup:  return "首源这一刻不通，备源能播"
            case .dns:       return "你的网络解析不了这个域名"
            case .refused:   return "连到一半被掐断（源站或中间设备）"
            case .timeout:   return "你的网络到这台机器不通/太慢"
            case .forbid:    return "源站拒绝你的 IP 或账号"
            case .slotClash: return "面板的连接槽位被占满了，等一两秒同一条地址就能播，不是源坏了"
            case .notFound:  return "该频道已下架"
            case .server:    return "源站或它前面的网关出错"
            case .other:     return "源站回了个异常状态"
            case .empty:     return "源站什么都没给"
            case .vod:       return "这场直播已经播完（收尾清单），不是播放器的问题"
            case .segDead:   return "清单能拿到，但里面的分片拉不到"
            case .bad:       return "清单里这条地址本身有问题"
            case .cloudOK:   return "115 云盘这条链通（清单→子清单→分片都拿到了）"
            case .cloudDead: return "115 云盘这条链断了，具体断在哪一段见说明"
            case .magnet:    return "磁力片要等 peer，不走 HTTP，这次没测"
            case .skipped:   return "同一个区同一个 115 文件夹，本区已抽几部实测过，这台没单独测"
            case .localOK:   return "本机文件在，直接能放"
            case .localDead: return "本机文件找不到了（被删或没下载下来）"
            case .ticket:    return "片源要取票才给，直连 403 是正常的，不算这台坏"
            }
        }

        /// 报告里算不算「这台能看」
        var isOK: Bool { self == .ok || self == .okBackup || self == .cloudOK }

        /// 压根没测（不该算进「不通」，否则报告把好区涂成红的）
        var isUntested: Bool { self == .magnet || self == .skipped }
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
            // 走节点的那几条线路是跨境的（实测台湾节点拉清单 0.3~4 秒），给 8 秒
            c.timeoutIntervalForRequest = headTimeout + 4.5
            c.timeoutIntervalForResource = headTimeout + 8
            if let p = Tunnel.shared.proxiedSession, Tunnel.shared.port != 0 {
                _ = p
                c.connectionProxyDictionary = [
                    "SOCKSEnable": 1,
                    "SOCKSProxy": "127.0.0.1",
                    "SOCKSPort": Int(Tunnel.shared.port),
                ] as [AnyHashable: Any]
            }
        } else {
            // **首源预算 3.5 秒（2026-12-25 实测改的）**：以前 6 秒。
            // 38.64.72.148 那条在自检里「6 秒没响应」，我这边连打三次是
            // 206 / 375ms、353ms、431ms —— 同一个源、同一分钟两样结果。
            // 6 秒一条，一个区十几台就是白等一两分钟，而且一条瞬时抖动就判成不通。
            // 现在 3.5 秒 + 同 URL 再试一次（见 probe），两次都超时才写「连接超时」。
            c.timeoutIntervalForRequest = headTimeout
            c.timeoutIntervalForResource = headTimeout + 2.5
        }
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: c)
    }

    /// 单条源一次体检的预算（秒）。同 URL 会重试一次，所以两条加起来 7 秒封顶。
    static let headTimeout: Double = 3.5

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
    private static func fetchHead(_ u: URL, session: URLSession, maxBytes: Int,
                                  timeout: Double? = nil) async throws -> (Int, URL, Data) {
        var r = URLRequest(url: u)
        // 走节点的线路跨境，预算要放宽一档；直连的就 3.5 秒
        r.timeoutInterval = timeout ?? (Tunnel.shared.shouldProxy(u.absoluteString)
                                        ? headTimeout + 4.5 : headTimeout)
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

    /// 一条地址体检（带重试编排）。返回 (判定, 说明, 毫秒)。
    ///
    /// 三条规则都是实测倒逼出来的，别再把它们并成「一次失败就算死」：
    /// ① **403 / 407 / 509 = 面板槽位冲突**：同一条 URL 隔一两秒再来就好
    ///    （629205 实测：第一次 407 / 0 字节，4 秒后同 URL 200、清单正常）。
    ///    自检串行跑都被撞到，说明这不是源坏了，是我们占它槽位。→ 退避 0.8 / 2.5 秒各再来一次。
    /// ② **超时只算「慢」**：38.64.72.148 在自检里「6 秒没响应」，同一分钟我连打三次
    ///    206 / 375ms、353ms、431ms。→ 3.5 秒 + 同 URL 再打一次，两次都超时才写超时。
    /// ③ **YouTube 的 ENDLIST 先当「旧直链」处理**：丢缓存重签一次，
    ///    重签出来还是收尾清单才判「这场直播播完了」——不能拿一条过期直链给整台判死刑。
    private static func probe(_ raw: String, gw: String? = nil) async -> (Verdict, String, Int) {
        var (v, d, ms) = await probeOnce(raw)

        if v == .slotClash {
            for wait in [0.8, 2.5] {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                let again = await probeOnce(raw)
                ms += again.2
                if again.0 == .ok {
                    return (.ok, again.1 + " · 槽位冲突退避 \(wait) 秒后通了", ms)
                }
                (v, d) = (again.0, again.1)
                if again.0 != .slotClash { break }
            }
            if v == .slotClash {
                // **退避两次还是 403，就不是「我们自己占满槽位」了 —— 是源站/CDN 把出口拒了。**
                // 以前这一步也一并叫「面板槽位冲突」，MissAV 那 2424 台全显示这句，
                // 用户以为是「等一两秒就好」，其实换出口才有戏。报告得说实话：
                // 2k 那种面板类源退避一次就通，能留在这个分支里的基本都是真挡。
                return (.forbid, d + " · 退避两次仍被拒（要换出口）", ms)
            }
        } else if v == .timeout {
            let again = await probeOnce(raw)
            ms += again.2
            if again.0 == .ok {
                return (.ok, again.1 + " · 首测超时，同一条地址重试一次通了", ms)
            }
            return (again.0, again.1, ms)
        }

        // YouTube：清单带 ENDLIST 只说明「手里这条直链是收尾场次」，不代表这台没直播。
        if v == .vod, let gw = gw, GwResolver.isYouTube(gw) {
            GwResolver.shared.drop(gw)
            if let fresh = await GwResolver.shared.resolveWithin(gw, seconds: 5), fresh != raw {
                let again = await probeOnce(fresh)
                ms += again.2
                if again.0 == .ok {
                    return (.ok, again.1 + " · 旧直链是收尾清单，重签后通", ms)
                }
                if again.0 == .vod {
                    return (.vod, "重新签过直链仍是收尾清单（这场直播确实播完了）", ms)
                }
                return (again.0, again.1, ms)
            }
            return (.vod, d + " · 重签直链没换来新场次", ms)
        }
        return (v, d, ms)
    }

    /// 一次 HTTP 体检（不带任何重试）。所有「等一下再来」都在 probe 里做。
    private static func probeOnce(_ raw: String) async -> (Verdict, String, Int) {
        // 清单里的 115 云盘 / 磁力条目本来就不是网址：`c115:<pickcode>` / `vmg:<...>`。
        // 以前这里直接丢给 `URL(string:)`，host 解不出来 → 判「地址不合法」，
        // 136 那份报告里 BLACKED RAW 69 台整区假红就是这么来的。
        if raw.hasPrefix("c115:") {
            return (.skipped, "115 云盘条目，走换址链路（不做直连）", 0)
        }
        if raw.hasPrefix("vmg:") {
            return (.magnet, "磁力条目，不走 HTTP", 0)
        }
        guard let u = URL(string: raw), u.host != nil else { return (.bad, raw, 0) }
        // 出口按地址选：YouTube / 已被证实直连不通的主机走节点，其余直连
        let sess = session(for: raw)
        let t0 = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }

        do {
            let (code, finalURL, data) = try await fetchHead(u, session: sess, maxBytes: 48 * 1024)
            let took = ms()

            // 403 / 407 / 509 一律先归「槽位冲突」，由外面的 probe 退避重试决定它到底是
            // 我们自己占满了、还是源站真把我们拒了（重试两次仍 403 才认成真拒）。
            if code == 403 || code == 407 || code == 509 {
                return (.slotClash, "HTTP \(code) · \(finalURL.host ?? "-")", took)
            }
            if code == 404 { return (.notFound, "HTTP 404 · \(finalURL.host ?? "-")", took) }
            if (500..<600).contains(code) { return (.server, "HTTP \(code) · \(finalURL.host ?? "-")", took) }
            guard (200..<400).contains(code) else { return (.other, "HTTP \(code) · \(finalURL.host ?? "-")", took) }

            let text = String(data: data, encoding: .utf8) ?? ""
            if text.contains("#EXTM3U") {
                if text.contains("#EXT-X-ENDLIST") { return (.vod, "清单带 ENDLIST（这场已播完）· \(finalURL.host ?? "-")", took) }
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
                    return (.timeout, "\(u.host ?? "-") \(Int(headTimeout)) 秒没响应（同一条地址已重试一次）", took)
                case .secureConnectionFailed, .serverCertificateUntrusted:
                    return (.refused, "\(u.host ?? "-") 证书/TLS 不过", took)
                default:
                    return (.refused, "\(u.host ?? "-") \(e.localizedDescription)", took)
                }
            }
            return (.bad, shortErr(error), took)
        }
    }

    // MARK: - 115 云盘体检（跟真播放同一条链）

    /// 带 115 登录态取一次：Cookie + 115 的 UA + Referer，三样少一样就 403。
    /// 返回 (状态码, 文本前 64KB, 实际字节数)。
    private static func cloudFetch(_ raw: String, seconds: Double = 8) async -> (Int, String, Int)? {
        guard let u = URL(string: raw) else { return nil }
        var r = URLRequest(url: u)
        r.timeoutInterval = seconds
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.setValue(C115.ua, forHTTPHeaderField: "User-Agent")
        r.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        r.setValue(C115.cookie, forHTTPHeaderField: "Cookie")
        do {
            let (data, resp) = try await URLSession.shared.data(for: r)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let text = String(data: data.prefix(64 * 1024), encoding: .utf8) ?? ""
            return (code, text, data.count)
        } catch {
            return nil
        }
    }

    /// 带重试的取法。
    ///
    /// **实测（2026-12-29）**：同一条子清单第一次 16 秒超时、隔一会再打 200 / 31053 字节。
    /// 115 的 cpats01 那条链是阿里云 OSS 回源，抖动很常见 —— 一次超时不能判生死，
    /// 否则自检又会把能播的片报成「② 子清单连不上」。
    private static func cloudFetchRetry(_ raw: String, seconds: Double = 10) async -> (Int, String, Int)? {
        if let r = await cloudFetch(raw, seconds: seconds) { return r }
        try? await Task.sleep(nanoseconds: 800_000_000)
        return await cloudFetch(raw, seconds: seconds + 6)
    }

    /// 115 云盘一条的体检：换址 → master → 子清单 → 首片。
    ///
    /// **为什么必须单独一条路**：清单里写的是 `c115:<pickcode>`，那是内部条目号不是网址。
    /// 136 的自检直接把它塞给 `URL(string:)`，host 解不出来，整区 69 台报「地址不合法」——
    /// 而实际清单里有 26 个区、3300 多台全是这种条目（LTX 891 / 欧美中文4K 218 / VIXEN 116 …），
    /// 等于所有点播区一台没测，报告全红等于没报告。
    ///
    /// 四段分开报：断在换址、master、子清单、分片，各有各的修法。
    private static func probeCloud(_ pickcode: String) async -> (Verdict, String, Int) {
        let t0 = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }

        let urls = await C115.playURLs(pickcode: pickcode, seconds: 10)
        guard let master = urls.first, !master.isEmpty else {
            return (.cloudDead, "① 换址没给地址（115 登录态或文件状态）", ms())
        }
        guard let (c1, t1, _) = await cloudFetchRetry(master) else {
            return (.cloudDead, "① 清单连不上 115", ms())
        }
        if c1 == 403 {
            return (.cloudDead, "① 清单 403 · 115 登录态过期（要换 UID/CID/SEID/KID）", ms())
        }
        guard c1 == 200, t1.contains("#EXTM3U") else {
            return (.cloudDead, "① 清单 HTTP \(c1) · 回来的不是清单", ms())
        }
        let picked = C115.pickVariant(t1, want4K: Prefs.cloud4K)
        let variant = picked.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("http") }
        guard let variant else {
            return (.cloudOK, "① 清单 200 · 单档直出（\(Prefs.cloud4K ? "4K" : "1080P")）", ms())
        }
        guard let (c2, t2, _) = await cloudFetchRetry(variant, seconds: 12) else {
            return (.cloudDead, "② 子清单连不上", ms())
        }
        if c2 == 403 {
            return (.cloudDead, "② 子清单 403 · UA 签名对不上", ms())
        }
        guard c2 == 200, t2.contains("#EXTM3U") else {
            return (.cloudDead, "② 子清单 HTTP \(c2)", ms())
        }
        let segs = t2.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard let seg = segs.last,
              let segURL = URL(string: seg, relativeTo: URL(string: variant))?.absoluteURL.absoluteString else {
            return (.cloudDead, "③ 子清单里没有分片", ms())
        }
        guard let (c3, _, n3) = await cloudFetchRetry(segURL, seconds: 12) else {
            return (.cloudDead, "③ 分片连不上", ms())
        }
        if c3 == 403 {
            return (.cloudDead, "③ 分片 403", ms())
        }
        guard (200..<400).contains(c3), n3 >= 1024 else {
            return (.cloudDead, "③ 分片 HTTP \(c3) · \(n3) 字节", ms())
        }
        let k = Prefs.cloud4K ? "4K" : "1080P"
        return (.cloudOK, "清单→子清单→分片都通 · \(k) · 分片 \(n3 / 1024)KB", ms())
    }

    private static func shortErr(_ e: Error) -> String {
        let s = (e as NSError).localizedDescription
        return s.count > 40 ? String(s.prefix(40)) : s
    }

    // MARK: - 全区跑

    /// 自检报告。`onProgress` 每测完一批回调（(已完成, 总数)）。
    static func run(groups: [GroupDTO], version: String, playlistVersion: Int,
                    onProgress: @escaping @MainActor (Int, Int) -> Void) async -> String {
        struct Job {
            var group: String
            var channel: String
            var primary: String
            var backup: String?
            /// 这台在清单里的网关号（YouTube 台重签直链要用）
            var gw: String?
        }

        // 按主机分桶：同一台机器上的源一条一条测。
        // 面板类源（成人区那种）并发一多直接回 403，那样测出来的 403 是自检自己造成的，
        // 报告就假了 —— 所以宁可慢一点，也别把好源测死。
        var buckets: [String: [Job]] = [:]
        var hostOrder: [String] = []
        var total = 0
        var rows: [Row] = []

        // ① 先分三类：115 云盘条目 / 磁力条目 / 真直连。
        //    以前不分类，一律 `URL(string:)?.host` —— 云盘条目解不出 host、全部落进 "-"
        //    这个桶里，再被「同主机前三条不通」短路掉，整区 69 台一模一样一行红。
        var cloudByGroup: [String: [(name: String, pickcode: String)]] = [:]
        var magnetRows: [Row] = []
        for g in groups {
            for ch in g.channels {
                let all = ch.sources.compactMap { $0.url }.filter { !$0.isEmpty }
                if let cloud = all.first(where: { $0.hasPrefix("c115:") }) {
                    cloudByGroup[g.name, default: []].append((ch.name, String(cloud.dropFirst(5))))
                } else if all.contains(where: { $0.hasPrefix("vmg:") }) {
                    magnetRows.append(Row(group: g.name, channel: ch.name, url: all.first ?? "",
                                          host: "磁力", verdict: .magnet,
                                          detail: "磁力条目要等 peer，不走 HTTP，自检不测", ms: 0,
                                          backupVerdict: nil))
                    total += 1
                }
            }
        }

        // ② 115 云盘按「区」抽样：每区最多 2 部真跑一遍整链。
        //    **绝不逐台跑**：3400 多台各调一次 115 接口，等于自己把接口打成限流，
        //    测出来的 403 是自检自己造成的，报告又成了假的。
        var cloudTally: [String: (verdict: Verdict, detail: String, ms: Int, sampled: Int)] = [:]
        if !cloudByGroup.isEmpty {
            // 每批 4 个区（一点播区 2 部 → 最多 8 个请求在飞）。
            // 26 个区一起放开就是几十个 115 请求同时打，跟播放侧预热那次限流一个下场。
            let names = Array(cloudByGroup.keys).sorted()
            var cursor = 0
            while cursor < names.count {
                let slice = Array(names[cursor..<min(cursor + 4, names.count)])
                await withTaskGroup(of: (String, Verdict, String, Int, Int).self) { tg in
                    for gname in slice {
                        let list = cloudByGroup[gname] ?? []
                        tg.addTask {
                            var worst: Verdict = .cloudOK
                            var detail = ""
                            var ms = 0
                            let picks = Array(list.prefix(2))
                            for (i, one) in picks.enumerated() {
                                let r = await probeCloud(one.pickcode)
                                ms += r.2
                                detail += (i == 0 ? "" : " ｜② ") + r.1
                                if !r.0.isOK { worst = .cloudDead }
                            }
                            return (gname, worst, detail, ms, picks.count)
                        }
                    }
                    for await (gname, v, d, m, n) in tg { cloudTally[gname] = (v, d, m, n) }
                }
                cursor += 4
            }
        }

        // ③ 把云盘的结论铺回每一台：抽到的那一台带全链路明细，同区其余标「同批未测」。
        for g in groups {
            guard let t = cloudTally[g.name], let list = cloudByGroup[g.name], let first = list.first else { continue }
            rows.append(Row(group: g.name, channel: first.name, url: "c115:\(first.pickcode)",
                            host: "115 云盘", verdict: t.verdict,
                            detail: "本区 \(list.count) 台同为 115 云盘 · 抽 \(t.sampled) 部实测 · \(t.detail)",
                            ms: t.ms, backupVerdict: nil))
            total += 1
            for one in list.dropFirst() {
                rows.append(Row(group: g.name, channel: one.name, url: "c115:\(one.pickcode)",
                                host: "115 云盘", verdict: .skipped,
                                detail: "同批 115（同账号同文件夹）· 见本区抽查行", ms: 0,
                                backupVerdict: nil))
                total += 1
            }
        }
        rows.append(contentsOf: magnetRows)

        // ④ 真直连的台（直播那些）：照旧按主机分桶，同主机一条一条测。
        //    面板类源（成人区那种）并发一多直接回 403，那样测出来的 403 是自检自己造成的，
        //    报告就假了 —— 所以宁可慢一点，也别把好源测死。
        for g in groups {
            for ch in g.channels {
                let all = ch.sources.compactMap { $0.url }.filter { !$0.isEmpty }
                if all.contains(where: { $0.hasPrefix("c115:") || $0.hasPrefix("vmg:") }) { continue }
                var urls = all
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
                                                   backup: urls.count > 1 ? urls[1] : nil,
                                                   gw: ch.gw))
                if !hostOrder.contains(h) { hostOrder.append(h) }
                total += 1
            }
        }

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
                            var (v, d, ms) = await probe(j.primary, gw: j.gw)
                            var bv: Verdict? = nil
                            if !v.isOK, let b = j.backup {
                                // 备源也走同一套（超时重试 / 槽位冲突退避），但不再触发网关重签：
                                // 那是同一台的第 2 条地址，重签出来的还是同一条首源。
                                let br = await probe(b)
                                bv = br.0
                                ms += br.2
                                // **备源能播就是这台能播**：以前照样算进「不通」，
                                // 用户看报告以为整区废了，其实点开就有画面。
                                if br.0 == .ok {
                                    v = .okBackup
                                    d = d + " · 备源：\(br.1)"
                                    bv = .ok
                                }
                            }
                            out.append(Row(group: j.group, channel: j.channel, url: j.primary,
                                           host: h, verdict: v, detail: d, ms: ms, backupVerdict: bv))
                            switch v {
                            case .timeout, .refused, .dns, .slotClash, .forbid:
                                // 槽位冲突也算「这台这会儿不顺」：连着撞三台就没必要继续白等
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
        out.append("共测 \(rows.count) 条（直播台逐台测首源、备源能播记「通(备)」；115 云盘按区抽 2 部跑完整链；磁力不测）")
        out.append("")

        // 按清单里的分组顺序输出，没测到的分组也要出现
        var order: [String] = []
        for g in groups where !order.contains(g.name) { order.append(g.name) }
        for r in rows where !order.contains(r.group) { order.append(r.group) }

        for name in order {
            let rs = rows.filter { $0.group == name }
            guard !rs.isEmpty else { continue }
            let okN = rs.filter { $0.verdict.isOK }.count
            let skipN = rs.filter { $0.verdict.isUntested }.count
            let badN = rs.count - okN - skipN
            var head = "【\(name)】\(rs.count) 台 → 通 \(okN) / 不通 \(badN)"
            if skipN > 0 { head += " / 未测 \(skipN)" }
            out.append(head)
            // **139**：MissAV 区已经改走「网页内嵌播放」——
            // 这区点开后是片源页自己的播放器在 App 内发请求（走设备 IP 和指纹），
            // 下面这些判定是**原生路（中继换出口）**的结论，跟网页路不是一条线。
            // 不写这句，用户会拿「要换出口」当成「这区还是播不了」，白放弃 2400 多部。
            if name.contains("MissAV") {
                out.append("  注：这区走「网页内嵌播放」（片源页自己发请求，走你的网络），")
                out.append("      下面是原生路的体检结论，仅供参考；这区能不能播，点开一部最快。")
            }

            // 根因归类：按「判定 + 主机」聚合，最多的排前面
            var buckets: [String: Int] = [:]
            for r in rs where !r.verdict.isOK && !r.verdict.isUntested {
                buckets["\(r.verdict.rawValue)|\(r.host)", default: 0] += 1
            }
            let top = buckets.sorted { $0.value > $1.value }.prefix(4)
            for (k, n) in top {
                let parts = k.split(separator: "|", maxSplits: 1)
                let v = Verdict(rawValue: String(parts[0])) ?? .other
                let h = parts.count > 1 ? String(parts[1]) : "-"
                out.append("  · \(n) 台 · \(h) → \(v.rawValue)：\(v.explain)")
            }
            out.append("  —— 逐台（只列不通的，通的按主机汇总） ——")
            // **134：报告必须瘦。** 真机上「全区自检」跑完直接闪退 ——
            // 5570 台逐台一行、每行还带 detail，整份近 1MB，
            // 回到界面上一把塞进 SwiftUI 的 Text 去排版，内存当场顶爆。
            // 现在：通的台只按主机汇总（真正要看的就是「哪几台不通」），
            // 不通的逐台列，detail 截到 72 字，整份报告再加一道硬上限。
            //
            // **137 追加**：115 云盘的抽查结论必须单独列出来 —— 那是整区的代表，
            // 通也要看见它验到了哪一段，否则用户不知道这区到底测没测。
            for r in rs where r.verdict == .cloudOK || r.verdict == .cloudDead {
                out.append("  ▸ 115 抽查 \(pad(r.channel, 12)) \(pad(r.verdict.rawValue, 14)) \(r.ms)ms  \(trim(r.detail, 120))")
            }
            var badLines = 0
            var shortN = 0
            for r in rs where !r.verdict.isOK && !r.verdict.isUntested {
                // 同主机短路那一大批合起来报一行：MissAV 这种 2424 台同一个 CDN 的区，
                // 逐台列就是 2400 多行一样的话，报告又会长到装不下、用户也看不出信息。
                if r.detail.hasPrefix("同主机前面") { shortN += 1; continue }
                var line = "  \(pad(r.channel, 12)) \(pad(r.verdict.rawValue, 14)) \(r.ms)ms  \(trim(r.detail))"
                if let b = r.backupVerdict { line += " · 备源：\(b.rawValue)" }
                // 动画名里有中文引号/竖线，一行太长会糊成一团，这里再收一道
                out.append(line)
                badLines += 1
            }
            if shortN > 0 {
                out.append("  同主机另 \(shortN) 台未重复测（同一条 CDN，与上面第一个错因相同）")
            }
            if badN == 0 { out.append("  （这个区测到的全部通）") }
            if skipN > 0 {
                let cloudSkip = rs.filter { $0.verdict == .skipped }.count
                let magSkip = rs.filter { $0.verdict == .magnet }.count
                var seg: [String] = []
                if cloudSkip > 0 { seg.append("115 云盘同批 \(cloudSkip) 台") }
                if magSkip > 0 { seg.append("磁力 \(magSkip) 台") }
                out.append("  未测 \(skipN) 台：" + seg.joined(separator: "、") + "（没逐台测，不代表不通）")
            }
            if okN > 0 {
                let okHosts2 = Set(rs.filter { $0.verdict.isOK }.map { $0.host })
                let shown = okHosts2.sorted().prefix(6).joined(separator: "、")
                let more = okHosts2.count > 6 ? " 等 \(okHosts2.count) 台主机" : ""
                out.append("  通的 \(okN) 台，走：" + shown + more)
            }
            out.append("")
        }

        // 全局结论：同一个主机大面积同一个错，基本就是那条链路的事，不是播放器的事
        var hostBad: [String: [Verdict: Int]] = [:]
        for r in rows where !r.verdict.isOK && !r.verdict.isUntested { hostBad[r.host, default: [:]][r.verdict, default: 0] += 1 }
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
        // 硬上限：真要遇上整区整区不通，报告也不能无限制膨胀（回到界面就是闪退）
        var text = out.joined(separator: "\n")
        let cap = 240_000
        if text.count > cap {
            text = String(text.prefix(cap)) + "\n……报告过长，后面的 \(text.count - cap) 字已省略（先看上面的链路汇总）"
        }
        return text
    }

    /// 单行 detail 截断：错误描述带完整 URL 时一行能有几百字，几千行就是几百 KB。
    private static func trim(_ s: String, _ n: Int = 72) -> String {
        s.count <= n ? s : String(s.prefix(n)) + "…"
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
    /// 完整报告（只用于「复制」和落盘，**不要再丢给 Text 渲染**）
    @Published var report = ""
    /// 界面上真正显示的那一份（截断到 8000 字）
    @Published var preview = ""
    @Published var savedPath = ""
    /// 报告文件的 URL（137）：给 ShareLink 用，长文本复制不动时直接发文件
    @Published var savedURL: URL?

    private init() {}

    @MainActor
    func start(store: LiveStore) {
        guard !running, !store.groups.isEmpty else { return }
        running = true
        report = ""
        preview = ""
        savedPath = ""
        progress = "准备中…"
        let groups = store.groups
        let ver = Diag.shared.versionLine
        let pv = store.playlist.version
        Task { @MainActor in
            let text = await SelfCheck.run(groups: groups, version: ver, playlistVersion: pv) { done, total in
                self.progress = "已测 \(done)/\(total)"
            }
            // **134：闪退就出在这一步。** 以前把整份报告直接塞给界面上的 Text，
            // 5570 台逐台一行的报告近 1MB，SwiftUI 排版时内存顶爆 → 自检跑完就闪退。
            // 现在完整版只落盘 + 供复制，界面只看前 8000 字。
            self.report = text
            self.preview = SelfCheckModel.previewText(text)
            self.savedPath = SelfCheckModel.saveReport(text)
            self.savedURL = SelfCheckModel.lastSavedURL
            self.progress = "测完了 · 点「复制自检报告」整段发我"
                + (self.savedPath.isEmpty ? "" : "（也已存到「文件」里的 ZakaTV 目录）")
            self.running = false
            Diag.shared.add("全区严格自检完成 · \(groups.count) 个区 · 报告 \(text.count) 字")
        }
    }

    /// 界面显示用：截断，绝不让 Text 去排几十万字。
    static func previewText(_ s: String, limit: Int = 8000) -> String {
        guard s.count > limit else { return s }
        return String(s.prefix(limit)) + "\n……（共 \(s.count) 字，完整版点上面「复制自检报告」）"
    }

    /// 上一次落盘的报告文件（137：分享用）
    private(set) static var lastSavedURL: URL?

    /// 完整报告存一份到 Documents，方便直接找出来发。
    static func saveReport(_ s: String) -> String {
        lastSavedURL = nil
        let fm = FileManager.default
        guard let dir = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return "" }
        let f = DateFormatter()
        f.dateFormat = "MMdd-HHmm"
        let name = "自检报告-\(f.string(from: Date())).txt"
        let url = dir.appendingPathComponent(name)
        do {
            try s.write(to: url, atomically: true, encoding: .utf8)
            lastSavedURL = url
            return name
        } catch {
            Diag.shared.add("自检报告落盘失败：\(error.localizedDescription)")
            return ""
        }
    }
}
