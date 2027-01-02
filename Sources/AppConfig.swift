import Foundation

/// 运行时配置：网关入口 + 清单站。
/// 随包带一份兜底，启动后再从站点拉一次最新的（网关 uid 变了不用重装 App）。
enum AppConfig {

    static var gwBase: String = ""
    /// YouTube 直播的专用网关：那批直链每 6 小时就作废，必须由服务端现签。
    /// 跟 gwBase 分开是硬要求 —— 两条线的入口不是同一个服务，混用会把台湾台一起搞死。
    static var gwYt: String = ""
    static var site: String = "https://zakatv-src.web.zaka1.live"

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
        applyZoneRoutes(obj["zone_routes"])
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
    /// **1.10.137 / 230（本轮真机日志）：加 `fb4wd00001.f3322.net`。**
    ///
    /// 这台是辽宁那批 `/rtp/` 组播转单播的公共代理，也是辽宁 8 台现在**唯一**活着的一条路
    /// （原来的 CDN 分片全 502、旧代理整站 502）。不接管的话日志是这样的：
    /// ```
    /// 一分钟内重连回退 5 次（这条源一直在断）→ 换下一条
    /// ```
    /// 它实测 20 秒里会掐 1~2 次连接。每掐一次，内核就重连一次、**解码器重置一次**，
    /// 新连接进来的 PTS 跟旧的接不上 —— 于是 `Invalid audio PTS`、
    /// `Audio/Video desynchronisation`、`Packet corrupt`、满屏花屏全来了，
    /// 最后被上面那条判定踢去换源。可这台只有这一条活路，换也换不出东西。
    ///
    /// 交给中继续接之后，内核看到的是**一条不断的长流**，解码器不再反复重置。
    private(set) static var rawRelayHosts: Set<String> = ["kstv.us", "fb4wd00001.f3322.net"]

    /// **必须让内核直连的主机（1.10.70 / 121）**
    ///
    /// 台湾成人那批（`15.204.105.50` 的松视1/2/3台、香蕉台 HD…）120 真机日志里
    /// 每一台都在报 `h264: non-existing SPS 0 referenced in buffering period`、
    /// 而且**全都没声音**。走的是中继自己的裸流转发（/raw/），
    /// 那条是给「上游周期性掐断」的 kstv 那批用的；台湾这批地址不需要特殊请求头，
    /// 放内核直连（它自己从 PAT/PMT 起读、音轨信息全）声音就回来了。
    /// `Tunnel.forceHost` 对这批主机一律不生效，`isForcedHost` 也恒为 false。
    static let kernelDirectHosts: Set<String> = ["15.204.105.50"]

    static func isKernelDirectHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        return kernelDirectHosts.contains(h)
    }

    private static let twKey = "zaka.raw.twHosts"
    /// **121 换 key**：老版本把 15.204.105.50 落过盘（rawRelayHosts 会 formUnion 上来），
    /// 不换 key 的话老用户机器上那个值还在，改了默认表也白改。
    private static let rawKey = "zaka.raw.stitchHosts.v121"
    private static let westKey = "zaka.west.hosts"
    private static let westPreKey = "zaka.west.prefixes"

    /// 一次性迁移（1.10.38/89）：88 及以前的体检会**无条件**把结论写进本地配置。
    /// 而体检时用户常常正开着台播——带宽被分走、单连接面板的槽位被占，
    /// 于是「TVBS 直连 55KB/s（同一条源实测 915KB/s）」「松视 403×2（面板单连接被占）」
    /// 「CCTV-8K 源本身可能死了（其实拿到过 66KB/s）」全被当成结论钉住，
    /// 连带把站点下发的正确走法屏蔽掉（写了 node.bench.at./node.bench.host. 就等于「本机测过，别覆盖」）。
    /// 89 起只有「拿到数据且够看」才落地；旧版写的那批先清一次，让站点下发重新生效。
    static func migrateBenchStateIfNeeded() {
        let key = "zaka.migrated.bench.v89"
        let d = UserDefaults.standard
        guard !d.bool(forKey: key) else { return }
        for k in d.dictionaryRepresentation().keys {
            if k.hasPrefix("node.bench.at.") || k.hasPrefix("node.bench.host.")
                || k.hasPrefix("node.host.best.") || k.hasPrefix("node.host.advice.")
                || k.hasPrefix("node.best.") {
                d.removeObject(forKey: k)
            }
        }
        d.removeObject(forKey: "zaka.tunnel.hosts")
        Tunnel.shared.resetForcedHosts()
        d.set(true, forKey: key)
    }

    /// 一次性迁移（1.10.89/140）：清掉 139 那版在误判下写进本机的「网页/原生」选择。
    ///
    /// 139 的网页层把所有导航失败（连自己取消的 `-999`）都当「域名打不开」——
    /// 真机日志 14:56:50.939 点开、**14 毫秒后**就自动换域名，页面根本没机会出来，
    /// 用户只能反复切「网页/原生」来试，那个选择不能代表他的真实偏好。
    /// 140 修好判断 + 域名换 `missav.live` 之后，清一次让默认（网页内嵌）生效；之后完全听用户的。
    static func migrateMavWebIfNeeded() {
        let key = "zaka.migrated.mavweb.v141"
        let d = UserDefaults.standard
        guard !d.bool(forKey: key) else { return }
        d.removeObject(forKey: "mav.web")
        d.set(true, forKey: key)
    }

    /// 落盘：这些表改了要重启才生效太难受，存一份，下次启动先按上次的来。
    static func loadPersisted() {
        migrateBenchStateIfNeeded()
        migrateMavWebIfNeeded()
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
        loadPersistedZoneRoutes()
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

    // MARK: - MissAV 片源（1.10.64 / 115）

    /// MissAV 的片子挂在两个独立 CDN 上，跟主站不是一个域：
    /// · `d.surrit.com` —— 封面、中文字幕
    /// · `c.surrit.com` —— 播放清单（m3u8）与分片（.ts）
    ///
    /// 这两个 CDN **按 Referer + 浏览器 UA 放行**，两样都要：
    /// 只带 UA 403、只带 Referer 403、两样都带 200（131 实测）。
    /// 但**Referer 的域名必须跟主站一致** —— 主站搬到 `missav.live` 之后，
    /// 还拿 `https://missav.ws/` 当 Referer 就是在拿旧通行证（142 起 .live 优先，见下）。
    static func isMissavCDN(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        if h.hasSuffix("surrit.com") { return true }
        for d in ["missav.ws", "missav.com", "missav.ai", "missav.live", "missav.city", "missav123.com"] {
            if h == d || h.hasSuffix("." + d) { return true }
        }
        return false
    }

    /// 片源 CDN 认的那个 Referer（1.10.91 / 142：首选 missav.live）
    ///
    /// **这里就是「一开始网站就弄错了」那条怀疑的落点。**
    /// 用户指出主站是 `missav.live`，而我们从 115 版起一直写死 `https://missav.ws/`。
    /// 这个站的 CDN（`c.surrit.com` / `d.surrit.com`）是**按 Referer 放行**的 ——
    /// 少它一律 403（131 实测：只带 UA 403、只带 Referer 403、两样都带 200）。
    /// 主站换域名、`.ws` 变成旧镜像之后，还拿 `.ws` 当通行证，就是拿了一张过期的牌。
    ///
    /// 现在 `.live` 优先、`.ws` 兜底；哪个真的被认下来就记住，后续请求不再先撞一次被拒的。
    static let missavReferers = ["https://missav.live/", "https://missav.ws/"]
    /// 当前正在用的那个（`switchMissavReferer` 会换）
    static var missavReferer = "https://missav.live/"

    /// 换到另一个 Referer，返回是否还有别的可试
    @discardableResult
    static func switchMissavReferer() -> Bool {
        let others = missavReferers.filter { $0 != missavReferer }
        guard let next = others.first else { return false }
        missavReferer = next
        return true
    }
    /// 片源 CDN 认的浏览器 UA（用 App 自己的 UA 会被当成爬虫）。
    ///
    /// **146：必须和 `MavResolve.ua` 是同一个字符串。**
    /// Cloudflare 发下来的放行凭据（`cf_clearance`）是**按 UA + 出口 IP 绑定**的：
    /// 真浏览器内核用 iPad Safari 的 UA 跑过挑战、拿到的 cookie，
    /// 拿去配一条 Mac 版 Chrome 的 UA 就是一张废票 —— CDN 照样回拦截页。
    /// 142 之前这里是 Mac Chrome UA，而预检和网页那边是 iPad Safari，
    /// 三处两个身份，谁拿到的凭据都用不上。现在统一成一份。
    static let missavUA = MavResolve.ua

    // MARK: - 每区默认走法（站点下发 zone_routes）

    /// 站点下发的「这个区默认怎么走」：值是 `direct` 或 `node:<节点名>`。
    ///
    /// 为什么要有这个：体检只能在真机上跑（机场节点域名只对用户所在网络回地址），
    /// 每换一台设备、重装一次、换一份订阅就得重测三四分钟。
    /// 把真机测出来、又经过实测复核的结论放到站点上，新装的 App 一启动就是对的走法。
    ///
    /// 优先级：**本机体检结果 > 站点 zone_routes > 内置默认**。
    /// 所以这里落地前先看 `node.bench.at.<区>`：本地测过就一个字都不改。
    private(set) static var zoneRoutes: [String: String] = [:]
    private static let zoneRouteKey = "zaka.zone.routes"
    private static let zoneRouteHostsKey = "zaka.zone.routes.hosts"

    /// 站点里两种写法都认：
    ///   "adult": "node:香港-Pro专线-01"
    ///   "taiwan_news": { "mode": "node:美国-Basic-01", "hosts": ["50.7.38.210", "38.64.72.148"] }
    /// 第二种带主机表，这样不用把清单里的主机名硬编进 App。
    static func applyZoneRoutes(_ raw: Any?) {
        guard let obj = raw as? [String: Any], !obj.isEmpty else { return }
        var m: [String: String] = [:]
        var hosts: [String: [String]] = [:]
        for (k, v) in obj {
            let key = k.lowercased()
            if let s = v as? String, !s.isEmpty {
                m[key] = s
            } else if let o = v as? [String: Any] {
                if let s = o["mode"] as? String, !s.isEmpty { m[key] = s }
                if let hs = o["hosts"] as? [String], !hs.isEmpty {
                    hosts[key] = hs.map { $0.lowercased() }
                }
            }
        }
        guard !m.isEmpty else { return }
        zoneRoutes = m
        UserDefaults.standard.set(m, forKey: zoneRouteKey)
        if !hosts.isEmpty {
            UserDefaults.standard.set(hosts, forKey: zoneRouteHostsKey)
        }
        applyStoredZoneRoutes()
    }

    static func loadPersistedZoneRoutes() {
        if let m = UserDefaults.standard.dictionary(forKey: zoneRouteKey) as? [String: String] {
            zoneRoutes = m
        }
        applyStoredZoneRoutes()
    }

    /// 把 zone_routes 落地成「强制走隧道 / 强制直连」+ 区级最优节点标签。
    static func applyStoredZoneRoutes() {
        for (key, route) in zoneRoutes {
            // 本机测过的区不动：实测 > 下发
            if UserDefaults.standard.object(forKey: "node.bench.at.\(key)") != nil { continue }
            let r = route.lowercased()
            // 再逐台主机核一次：体检也按主机写了时间戳（node.bench.host.<host>），
            // 那台在真机上测过就听真机的，站点只补「本机没测过的」。
            // 不然按主机下发的规则会在每次启动时把用户自己的体检结果盖回去。
            let hosts = defaultHosts(forRegion: key).filter {
                UserDefaults.standard.object(forKey: "node.bench.host.\($0)") == nil
            }
            guard !hosts.isEmpty else { continue }
            if r == "direct" {
                for h in hosts { Tunnel.shared.releaseHost(h) }
            } else if r == "tunnel" {
                // 只换出口、**不钉节点**：面板按来源 IP 拒分片时用这条
                //（2k 那种单连接账号，钉死一个节点反而会把槽位撞满）。
                for h in hosts {
                    Tunnel.shared.forceHost(h)
                    UserDefaults.standard.removeObject(forKey: "node.host.best.\(h)")
                }
            } else if r.hasPrefix("node:") {
                let label = String(route.dropFirst(5))
                guard !label.isEmpty else { continue }
                UserDefaults.standard.set(label, forKey: "node.best.\(key)")
                for h in hosts {
                    Tunnel.shared.forceHost(h)
                    // 主机级也写一份：bestNodeLabel 第一优先查这个，
                    // 否则「台湾新闻」这类非成人区（regionKey 返回 nil）就查不到下发的结论。
                    UserDefaults.standard.set(label, forKey: "node.host.best.\(h)")
                }
            }
        }
    }

    /// 一个区默认牵扯到哪些主机：**优先用站点下发的主机表**，没有才回落到内置的。
    static func defaultHosts(forRegion key: String) -> [String] {
        if let m = UserDefaults.standard.dictionary(forKey: zoneRouteHostsKey) as? [String: [String]],
           let hs = m[key], !hs.isEmpty {
            return hs
        }
        switch key {
        case "adult":    return ["15.204.105.50"] + Array(taiwanHosts)
        case "adult_eu": return Array(westHosts)
        default:         return []
        }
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
            applyZoneRoutes(obj["zone_routes"])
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

/// **包内资源实测数量（1.10.65 / 116）**
///
/// 启动横幅与设置页要用真实数字说话：上一版的横幅写着「中文字幕全内置」，
/// 而包里那个目录是空的 —— 真机上核验时对不上，等于自己坑自己。
/// 这里直接数 bundle 里的文件，有几部就写几部。
enum BundleStats {
    static var mavCovers: Int { count("covers_mav") }
    static var mavSubs: Int { count("subs_mav") }
    /// 包里内置的直播台台标张数（1.10.78 / 129）
    static var tvLogos: Int { count("logos_tv") }

    private static func count(_ dir: String) -> Int {
        guard let d = Bundle.main.resourceURL?.appendingPathComponent(dir),
              let fs = try? FileManager.default.contentsOfDirectory(atPath: d.path) else { return 0 }
        return fs.filter { !$0.hasPrefix(".") }.count
    }

    /// 按频道 id 在包内找这一部的字幕（`mav_hmn-925-uncensored-leak` → `subs_mav/mav_hmn-925-uncensored-leak.srt`）。
    /// 清单里没写 `sub` 字段也能挂上，所以线上清单不用为了字幕再升一版。
    static func subtitle(forChannel id: String) -> String? {
        guard !id.isEmpty else { return nil }
        for ext in ["srt", "vtt", "ass"] {
            if Bundle.main.url(forResource: id, withExtension: ext, subdirectory: "subs_mav") != nil {
                return "\(id).\(ext)"
            }
        }
        return nil
    }
}
