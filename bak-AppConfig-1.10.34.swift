import Foundation

/// 运行时配置：网关入口 + 清单站。
/// 随包带一份兜底，启动后再从站点拉一次最新的（网关 uid 变了不用重装 App）。
enum AppConfig {

    static var gwBase: String = ""
    /// YouTube 直播的专用网关：那批直链每 6 小时就作废，必须由服务端现签。
    /// 跟 gwBase 分开是硬要求 —— 两条线的入口不是同一个服务，混用会把台湾台一起搞死。
    static var gwYt: String = ""
    static var site: String = "https://zakatv-src.web.zaka.live"

    static func loadBundled() {
        guard let url = Bundle.main.url(forResource: "app-config", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        if let v = obj["gw_base"] as? String { gwBase = v }
        if let v = obj["gw_yt"] as? String { gwYt = v }
        if let v = obj["site"] as? String, !v.isEmpty { site = v }
        applyTunnelHosts(obj["tunnel_hosts"])
        applyHostGroups(taiwan: obj["taiwan_hosts"], rawRelay: obj["raw_relay_hosts"],
                        west: obj["west_hosts"], westPrefix: obj["west_prefixes"])
    }

    /// 站点配置里 `tunnel_hosts` = 直连连不上的域名（运营商掐到这些 IP 的），
    /// 这些主机一律走用户自己的节点；其余域名一行不动。
    static func applyTunnelHosts(_ raw: Any?) {
        guard let arr = raw as? [String] else { return }
        for h in arr where !h.isEmpty { Tunnel.shared.forceHost(h) }
    }

    /// 只对**中国台湾 IP** 开放的主机。
    ///
    /// 真机日志（1.10.18/69）实锤：125.227.210.55 走香港节点时 SOCKS CONNECT 是成功的，
    /// 但上游一个字节都不给（`裸流转发：上游没回数据`）。这台机器只认台湾来源，
    /// 所以这类主机的节点顺序必须「台湾优先」，不能按延迟最低挑（香港比台湾快 30ms，
    /// 快是快，拿不到数据等于零）。
    private(set) static var taiwanHosts: Set<String> = ["125.227.210.55"]

    /// 欧美源主机：亚洲出口**直接拿不到数据**，必须走非亚洲出口（美国1 / 日本1）。
    ///
    /// 2026-12-25 实测（同一分钟、同一地址、两套出口对比）：
    ///   2k.tstvs.com（荷兰 origin 185.245.0.223）  亚洲 403 → 非亚洲 200，20 秒 8.4MB
    ///   primep2.tv（芝加哥 152.233.94.111）        亚洲 403 → 非亚洲 200，20 秒 11.0MB
    ///   31.43.191.125（荷兰）                      亚洲 302→200，两边都行
    /// 这跟「快慢」无关，是面板按来源地域回 403。名单可由站点 `west_hosts` 追加，不用重装。
    private(set) static var westHosts: Set<String> = [
        "31.43.191.125", "2k.tstvs.com", "2k.asstvs.com", "primep2.tv", "185.245.0.223",
    ]

    /// 整段都算欧美源的主机前缀（同一家运营商的机器群，逐台列不现实）。
    /// 88.212.7.x / 15.x = 斯洛伐克 ANTIK，VIXEN 那七台镜像都在这里。
    private(set) static var westPrefixes: [String] = ["88.212."]

    /// 上游会周期性掐断的裸流主机。
    ///
    /// kstv 这批（HUSTLER / Private / Redlight HD / Passion XXX）实测：一条连接给 10.7MB
    /// 左右就 EOF（6.6 秒）。内核自己重连 → 解码器重置 → 时间戳跳 → 日志里那一串
    /// `Invalid audio PTS` / `Audio/Video desynchronisation` / 花屏都是这么来的。
    /// 这类裸流改由本机中继接管：上游断了我们续，内核看到的是**一条不断的长流**。
    /// 2026-12-25 追加 `15.204.105.50`（台湾成人 7 台的唯一面板）。
    /// 实测（本轮，88.ts 连续两段）：一条连接 15~20 秒就被上游掐；
    /// 新连接**从 21.75 秒前的 DVR 点给起**（末 PTS 45325.42 - 新段首 45303.67），
    /// 而且前面几秒是突发灌（1.98 秒追平、期间收 13.5MB ≈ 54Mbps），之后按 1.5 倍速推。
    /// 不接管的话中继会把「21 秒前的内容」直接拼在「已经播到的地方」后面 ——
    /// 内核看到 PTS 倒退 21 秒，时间轴错乱、播放位置冻住，20 秒后被外层判「断流」重连，
    /// 用户看到的就是每 20 秒跳一段（就是这份日志里松视1台/香蕉台HD 那两个 20.0x 秒）。
    private(set) static var rawRelayHosts: Set<String> = ["kstv.us", "15.204.105.50"]

    private static let twKey = "zaka.raw.twHosts"
    private static let rawKey = "zaka.raw.stitchHosts"
    private static let westKey = "zaka.west.hosts"
    private static let westPreKey = "zaka.west.prefixes"

    /// 落盘：这些表改了要重启才生效太难受，存一份，下次启动先按上次的来。
    static func loadPersisted() {
        if let a = UserDefaults.standard.stringArray(forKey: twKey), !a.isEmpty {
            taiwanHosts.formUnion(a.map { $0.lowercased() })
        }
        if let a = UserDefaults.standard.stringArray(forKey: rawKey), !a.isEmpty {
            rawRelayHosts.formUnion(a.map { $0.lowercased() })
        }
        if let a = UserDefaults.standard.stringArray(forKey: westKey), !a.isEmpty {
            westHosts.formUnion(a.map { $0.lowercased() })
        }
        if let a = UserDefaults.standard.stringArray(forKey: westPreKey), !a.isEmpty {
            for p in a where !westPrefixes.contains(p) { westPrefixes.append(p) }
        }
    }

    static func applyHostGroups(taiwan: Any?, rawRelay: Any?, west: Any? = nil, westPrefix: Any? = nil) {
        if let arr = taiwan as? [String], !arr.isEmpty {
            taiwanHosts.formUnion(arr.map { $0.lowercased() })
            UserDefaults.standard.set(Array(taiwanHosts), forKey: twKey)
        }
        if let arr = rawRelay as? [String], !arr.isEmpty {
            rawRelayHosts.formUnion(arr.map { $0.lowercased() })
            UserDefaults.standard.set(Array(rawRelayHosts), forKey: rawKey)
        }
        if let arr = west as? [String], !arr.isEmpty {
            westHosts.formUnion(arr.map { $0.lowercased() })
            UserDefaults.standard.set(Array(westHosts), forKey: westKey)
        }
        if let arr = westPrefix as? [String], !arr.isEmpty {
            for p in arr.map({ $0.lowercased() }) where !westPrefixes.contains(p) { westPrefixes.append(p) }
            UserDefaults.standard.set(westPrefixes, forKey: westPreKey)
        }
    }

    /// 这条主机属于哪个「体检区」（体检结果按这个 key 存、按这个 key 应用）。
    ///
    /// 只有两个区需要单独配节点：欧美成人（荷兰/斯洛伐克/芝加哥，亚洲出口常被 403）
    /// 和台湾成人（15.204.105.50 那台面板，只对台湾 IP 开口）。
    static func regionKey(for host: String?) -> String? {
        guard let h = host?.lowercased(), !h.isEmpty else { return nil }
        if h == "15.204.105.50" || isTaiwanHost(h) { return "adult" }
        if isWestHost(h) { return "adult_eu" }
        return nil
    }

    /// 这条主机是不是欧美源（要美国/日本出口才拿得到数据）。
    static func isWestHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        if westHosts.contains(h) { return true }
        for p in westPrefixes where h.hasPrefix(p) { return true }
        return false
    }

    static func isTaiwanHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        return taiwanHosts.contains(h)
    }

    static func isRawRelayHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        return rawRelayHosts.contains(h)
    }

    static func refresh() {
        guard let u = URL(string: site + "/app-config.json") else { return }
        var req = URLRequest(url: u)
        req.timeoutInterval = 8
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            // 走节点的域名表也跟着站点下发：运营商今天掐这批 Cloudflare IP、明天可能换一批，
            // 改配置就行，不用因为一条源连不上就重装整个 App。
            applyTunnelHosts(obj["tunnel_hosts"])
            applyHostGroups(taiwan: obj["taiwan_hosts"], rawRelay: obj["raw_relay_hosts"],
                            west: obj["west_hosts"], westPrefix: obj["west_prefixes"])
            let base = obj["gw_base"] as? String
            let yt = obj["gw_yt"] as? String
            DispatchQueue.main.async {
                if let base, !base.isEmpty, gwBase != base {
                    gwBase = base
                    Diag.shared.add("网关入口已更新")
                }
                if let yt, !yt.isEmpty, gwYt != yt {
                    gwYt = yt
                    Diag.shared.add("YouTube 网关入口已更新")
                }
            }
        }.resume()
    }
}
