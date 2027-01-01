import Foundation

// MARK: - 清单数据结构（与线上 sources.json 一致）

struct SrcDTO: Codable {
    var url: String?
    var label: String?
    var verified: Bool?
    var ipv6: Bool?
    var unicom: Bool?
    var ms: Double?
    var tier: Int?
    var noaudio: Bool?
    var slow: Bool?
    /// 这条源从来没被实测过（填进来时本平台出口测不到）。
    /// 起播前必须先花 1.2 秒探一下，不能当成实测源直接开——
    /// 否则它连不上时用户要盯着一整个首帧预算的黑屏（成人区松视4台/彩虹R台就是这种）。
    var probe: Bool?
    /// **这一条要 4K 档（2026-12-31，用户指定的那部片）**
    ///
    /// 115 的转码 master 里有两档（3840×2160 / 7.5Mbps 与 1920×1080 / 3Mbps），
    /// App 默认把 4K 那档裁掉、只留 1080（省带宽，网络一抖 4K 就缓冲）。
    /// 用户明确要哪一部走 4K 原画时，清单在这条源上标 `"k4": true` ——
    /// 起播时把 pickcode 记进 `Prefs.pick4K`，中继按它单独给这一部 4K 档，
    /// 别的 115 片照旧 1080（不动全局设置）。
    var k4: Bool?
    /// **装好就自己下到本机（2026-12-31 用户要的）**
    ///
    /// 清单里某部片的源标了 `"autodl": true`：App 起来、清单拉下来之后
    /// 自动把它离线下载到「下载专区」，不用手点。
    var autodl: Bool?

    init() {}
    init(url: String?, label: String? = nil, verified: Bool? = nil) {
        self.url = url
        self.label = label
        self.verified = verified
    }
}

struct ChannelDTO: Codable, Identifiable, Hashable {
    var id: String = ""
    var name: String = ""
    var gw: String?
    var group: String?
    var note: String?
    var sources: [SrcDTO] = []
    /// 封面图地址（4K 新片区 / 女优专区：取自磁力站同一条目的封面，自建图床）
    var cover: String?
    /// 同一张封面的远程地址（1.10.76 / 127）。
    ///
    /// `cover` 写 `bundle:xxx.jpg` 时，这张图只在**打过它的那一版包**里。
    /// 每日自动收进来的新片封面是跑完流水线才进包的，装着的旧包没有这张图 ——
    /// 原先只能显示占位图标，得等下一版重装。现在清单同时给一个远程地址，
    /// 包里找不到就按这个地址取，装旧包也能立刻看到新片封面。
    var coverRemote: String?
    /// 直播台自己的台标（1.10.77 / 128）：`bundle:tv_<台id>.png`，图内置在包里。
    ///
    /// 用户原话：「直播台要的是每个电视台的台标做成图标」。
    /// 之前是拿台名生成色块+缩写（辽宁都市台→辽宁），那只是占位，不是台标。
    /// 现在清单给真台标文件，包里读，不联网；没有台标的台照旧回落到色块。
    var logo: String?
    /// **点播片区的两个排序键（1.10.64 / 115）**
    ///
    /// 用户要「最近更新 / 发行日期」两个排序、手点立刻切换：
    /// · `added` —— 收录顺序（0 = 最新进来那条，源站列表本身就是按更新倒序给的）；
    /// · `released` —— 片子自己的发行日期 `yyyy-MM-dd`，从片源详情页抓的。
    /// 直播台没有这两个值（nil），排序时原样保持清单顺序，一行都不动。
    var added: Int?
    var released: String?
    /// 本地字幕文件名（`bundle:` 不带前缀，直接写 `xxx.vtt`）。
    /// 字幕已经打进安装包，播放时从包里读，不走网络 —— 点开就有，不用等。
    var sub: String?

    /// 这一条是「点播片」还是「直播台」（1.10.70 / 121）。
    ///
    /// 用来挡「直播台也去在线字幕站按番号搜字幕」：120 的真机日志里
    /// 松视1台 / 香蕉台 HD / 松视3台 点开都在搜字幕（`ad_88` 被当成番号），
    /// 一连点了十几台，等于拿用户 IP 对字幕站打十几枪 —— 字幕站按 IP 记罚，
    /// 等真要看点播片时反而被封。
    /// 判据：带收录序/发行日期（点播区才有）、或 MissAV 的 `mav_` id、
    /// 或带 `c115:` / `vmg:`（115 云盘 / 磁力）源 —— 直播台都不占。
    /// 这部片要不要自动下到本机（清单在源上标了 `autodl`）
    var wantsAutoDownload: Bool { sources.contains { $0.autodl == true } }

    var isVod: Bool {
        if released != nil || added != nil { return true }
        if id.hasPrefix("mav_") { return true }
        // 本地影片（1.10.123 / 174）：用户自己导进来的片子，按点播片的样式摆
        if id.hasPrefix("localv_") { return true }
        return sources.contains { s in
            let u = s.url ?? ""
            return u.hasPrefix("c115:") || u.hasPrefix("vmg:")
        }
    }

    init() {}
    init(id: String, name: String, gw: String? = nil, group: String? = nil,
         note: String? = nil, sources: [SrcDTO] = [], cover: String? = nil,
         coverRemote: String? = nil,
         added: Int? = nil, released: String? = nil, sub: String? = nil) {
        self.id = id; self.name = name; self.gw = gw
        self.group = group; self.note = note; self.sources = sources
        self.cover = cover
        self.coverRemote = coverRemote
        self.added = added; self.released = released; self.sub = sub
    }

    enum CodingKeys: String, CodingKey {
        case id, name, gw, group, note, sources, cover, coverRemote, added, released, sub, logo
    }

    // 缺字段只丢那一个，不让整份清单报废（v97 就死在「台湾新闻」少个 id 上）
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let n = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        let i = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        name = n
        id = i.isEmpty ? (n.isEmpty ? UUID().uuidString : "g_\(n)") : i
        gw = try? c.decodeIfPresent(String.self, forKey: .gw)
        group = try? c.decodeIfPresent(String.self, forKey: .group)
        note = try? c.decodeIfPresent(String.self, forKey: .note)
        sources = (try? c.decodeIfPresent([SrcDTO].self, forKey: .sources)) ?? []
        let cv = (try? c.decodeIfPresent(String.self, forKey: .cover)) ?? nil
        cover = (cv?.isEmpty ?? true) ? nil : cv
        let cr = (try? c.decodeIfPresent(String.self, forKey: .coverRemote)) ?? nil
        coverRemote = (cr?.isEmpty ?? true) ? nil : cr
        // 167：**这里以前根本没有解码 logo** —— 结构体上有这个字段、清单也下发了 `bundle:tv_xxx.png`、
        // 包里 260 张台标图也都在，但这一层把字段丢了，`channel.logo` 永远是 nil，
        // 于是 128/130/132 三次改查找逻辑都没用，用户看到的永远是色块。
        let lg = (try? c.decodeIfPresent(String.self, forKey: .logo)) ?? nil
        logo = (lg?.isEmpty ?? true) ? nil : lg
        // 这三个都是「有就用、没有就算了」：老清单没这几个键，解不出来也不能整条丢掉
        added = try? c.decodeIfPresent(Int.self, forKey: .added)
        let rel = (try? c.decodeIfPresent(String.self, forKey: .released)) ?? nil
        released = (rel?.isEmpty ?? true) ? nil : rel
        let sb = (try? c.decodeIfPresent(String.self, forKey: .sub)) ?? nil
        sub = (sb?.isEmpty ?? true) ? nil : sb
    }

    static func == (a: ChannelDTO, b: ChannelDTO) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

struct GroupDTO: Codable, Identifiable, Hashable {
    var id: String = ""
    var name: String = ""
    var channels: [ChannelDTO] = []
    /// 归属的大区（清单里下发）。为空 = 直接摆在左栏顶层。
    /// 现在只有「成人A片区」用：8 大系列 + 8 个女优 + LTX + 欧美中文 共 19 个分区收在它下面，
    /// 不占左栏一排一眼看不到头。
    var section: String?
    /// 这个区的封面该用哪种卡框（清单下发）：
    /// "landscape" = 横版官方海报（1.78:1，如新女优区的 XXXClub 原图）、"portrait" = 竖版。
    /// 不给就按老规则推（见 Store.postersArePortrait）。比例用错封面会被裁掉半张。
    var poster: String?
    /// 女优专区的人物海报（132）。清单下发 "bundle:isa-bella.jpg"，
    /// 用 Vixen Group 官网模特墙那张竖版海报（150x256），包内读、不走网络。
    /// 用户原话：「女优海报+名字尺寸也按官网的来，让人看海报一眼就知道是哪个女优的专区。
    var image: String?
    /// 这个区的官方英文 logo（1.10.75 / 126）。清单下发 "bundle:logo_blacked.png"
    /// 就表示用包里内置的那张，不走网络。8 大系列区用它顶掉以前的 emoji + 中文台数那行。
    var logo: String?

    init() {}
    init(id: String, name: String, channels: [ChannelDTO] = [], section: String? = nil,
         poster: String? = nil, logo: String? = nil) {
        self.id = id; self.name = name; self.channels = channels
        self.section = section; self.poster = poster; self.logo = logo
    }

    enum CodingKeys: String, CodingKey { case id, name, channels, section, poster, logo, image }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let n = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        let i = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        name = n
        id = i.isEmpty ? (n.isEmpty ? UUID().uuidString : "g_\(n)") : i
        channels = (try? c.decodeIfPresent([ChannelDTO].self, forKey: .channels)) ?? []
        let sec = (try? c.decodeIfPresent(String.self, forKey: .section)) ?? nil
        section = (sec?.isEmpty ?? true) ? nil : sec
        let ps = (try? c.decodeIfPresent(String.self, forKey: .poster)) ?? nil
        poster = (ps?.isEmpty ?? true) ? nil : ps
        let lg = (try? c.decodeIfPresent(String.self, forKey: .logo)) ?? nil
        logo = (lg?.isEmpty ?? true) ? nil : lg
        let im = (try? c.decodeIfPresent(String.self, forKey: .image)) ?? nil
        image = (im?.isEmpty ?? true) ? nil : im
    }

    static func == (a: GroupDTO, b: GroupDTO) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

struct PlaylistDTO: Codable {
    var version: Int = 0
    var updated: String?
    var note: String?
    var groups: [GroupDTO] = []

    init() {}
    init(version: Int, updated: String? = nil, note: String? = nil, groups: [GroupDTO] = []) {
        self.version = version; self.updated = updated
        self.note = note; self.groups = groups
    }

    enum CodingKeys: String, CodingKey { case version, updated, note, groups }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let v = (try? c.decode(Int.self, forKey: .version)) ?? 0
        if v > 0 {
            version = v
        } else if let s = try? c.decode(String.self, forKey: .version), let n = Int(s) {
            version = n          // 有人手写 "97" 也不至于解不出来
        } else {
            version = 0
        }
        updated = try? c.decodeIfPresent(String.self, forKey: .updated)
        note = try? c.decodeIfPresent(String.self, forKey: .note)
        groups = (try? c.decodeIfPresent([GroupDTO].self, forKey: .groups)) ?? []
    }
}

// MARK: - 清单仓库：内置一份 + 线上更新一份

enum SourceRepo {

    static func decode(_ data: Data) -> PlaylistDTO? {
        guard let p = try? JSONDecoder().decode(PlaylistDTO.self, from: data), !p.groups.isEmpty else { return nil }
        return p
    }

    /// 包里那份清单读出来什么情况（设置页显示）。
    /// v93 那次就是这里默默失败、退回 0，谁都看不出来。
    static var lastBuiltinStatus: String {
        get { UserDefaults.standard.string(forKey: "builtin.status") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "builtin.status") }
    }

    static func builtin() -> PlaylistDTO {
        func fail(_ why: String) -> PlaylistDTO {
            lastBuiltinStatus = why
            Diag.shared.add("包里清单不可用：\(why)")
            return PlaylistDTO(version: 0, updated: nil, note: nil, groups: [])
        }
        guard let url = Bundle.main.url(forResource: "sources", withExtension: "json") else {
            return fail("包里没找到 sources.json")
        }
        guard let data = try? Data(contentsOf: url) else {
            return fail("包里 sources.json 读不出来")
        }
        guard let p = decode(data) else {
            return fail("包里清单解码失败（\(data.count) 字节）")
        }
        let total = p.groups.reduce(0) { $0 + $1.channels.count }
        lastBuiltinStatus = "v\(p.version) · \(p.groups.count) 区 / \(total) 台 · \(data.count) 字节"
        return p
    }

    static var remoteCacheURL: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("remote_sources.json")
    }

    static func remoteCached(builtinVersion: Int) -> PlaylistDTO? {
        guard let data = try? Data(contentsOf: remoteCacheURL),
              let p = decode(data), p.version >= builtinVersion else { return nil }
        return p
    }

    /// 上次成功取到清单的那个源（下次优先试它）
    private static var prefURL: String? {
        get { UserDefaults.standard.string(forKey: "remote.prefURL") }
        set { UserDefaults.standard.set(newValue, forKey: "remote.prefURL") }
    }

    /// 只取前 512 字节探版本号（132）。
    ///
    /// sources.json 的 `version` 就在开头，几百字节足够。132 真机日志里
    /// 本机已经是 v196，却把 3MB 的 v193 从头拉了六遍（`线上清单 v193 · 3171166 字节`
    /// 前后出现 3 次），既费流量又把主线程压出 1.6 秒卡顿。
    /// 现在先探版本：不比本机新的源，一个字节都不多拉。
    private static func peekVersion(_ addr: String, timeout: Double = 6) async -> Int? {
        guard let url = URL(string: addr) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("bytes=0-511", forHTTPHeaderField: "Range")
        req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        guard let (d, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200 || http.statusCode == 206 else { return nil }
        let t = String(decoding: d, as: UTF8.self)
        guard let r = t.range(of: "\"version\"") else { return nil }
        let digits = t[r.upperBound...].drop(while: { $0 == " " || $0 == ":" }).prefix(9)
        return Int(digits.prefix(while: { $0.isNumber }))
    }

    private static func hostOf(_ addr: String) -> String {
        URL(string: addr)?.host ?? addr
    }

    /// 拉线上清单（版本不低于 `minVersion` 才值得拉）
    ///
    /// 两处必须是现在这样（改了线上清单用户却看不到，就是这两处造成的）：
    /// 1. `cachePolicy = .reloadIgnoringLocalCacheData`——以前走 URLSession 共享缓存，
    ///    线上发了 v97、本机还拿旧响应（甚至直接命中缓存不联网），于是新分区永远不出现。
    /// 2. 失败重试一次——家宽偶发抖一下，不该让整版新清单作废。
    /// 线上清单地址，按顺序试。第二个是明文 http 兜底：CF 的 TLS 在部分家宽
    /// 会同歇性握手失败，明文那条走的是同站点另一条通道（ATS 已给 zaka.live 开例外）。
    static let remoteURLs: [String] = [
        "https://zakatv-src.web.zaka1.live/sources.json",
        "http://zakatv-src.web.zaka1.live/sources.json",
        "https://cdn.jsdelivr.net/gh/yg8782/zakatv-ipad-ci@main/daily/sources.json",
        "https://fastly.jsdelivr.net/gh/yg8782/zakatv-ipad-ci@main/daily/sources.json",
    ]

    /// 最近一次线上同步的结果（设置页直接显示——只写「没取到」，用户和我都看不出卡在哪）
    static var lastRemoteStatus: String {
        get { UserDefaults.standard.string(forKey: "remote.status") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "remote.status") }
    }

    static func fetchRemote(retries: Int = 1, minVersion: Int = 0) async -> PlaylistDTO? {
        var lastErr = "未知"
        var best: PlaylistDTO? = nil
        var bestData: Data? = nil
        var bestTag = ""
        var bestAddr = ""
        // 上次成功的源排最前：132 原来固定从 zakatv-src 开始，每次先拉那份 3MB 旧清单
        var addrs = remoteURLs
        if let p = prefURL, let i = addrs.firstIndex(of: p), i > 0 {
            addrs.remove(at: i)
            addrs.insert(p, at: 0)
        }
        // ① 先探版本：不比本机新的源直接跳过
        var worth: [String] = []
        var topSeen = minVersion
        // 134：**「线上没有新版」不是「没取到」**。133 真机日志（09:49:59）里四个源
        // 全都不比本机新，却报了「线上清单没取到 · fastly 是旧版 v196」，
        // 看着像清单拉挂了，实际是它本来就该跳过。这两个要分开说。
        var sawOld = false
        var sawErr = false
        for a in addrs {
            if let v = await peekVersion(a) {
                if v > topSeen {
                    worth.append(a)
                    topSeen = v
                } else {
                    sawOld = true
                    // 同一个 host 只记一条：remoteURLs 里 http/https 两个地址会各报一次
                    Diag.shared.addThrottled("线上清单旧版跳过 v\(v) · \(hostOf(a))（本机 v\(minVersion)）",
                                             key: "pl.skip.\(hostOf(a))", seconds: 300)
                }
            } else {
                // 探不出来（有的源不认 Range）就老实拉一次
                worth.append(a)
            }
        }
        if worth.isEmpty {
            lastRemoteStatus = "线上都是旧版 · 本机已是最新 v\(minVersion)"
            Diag.shared.addThrottled("线上清单没有新版 · 本机已是 v\(minVersion)",
                                     key: "pl.nonew", seconds: 300)
            return nil
        }
        // ② 只拉确实更新的那几份，取版本号最大的
        for attempt in 0...max(0, retries) {
            for addr in worth {
                guard let url = URL(string: addr) else { continue }
                var req = URLRequest(url: url)
                // 25 秒：联通/移动家宽到 CF 的链路高峰期很慢，15 秒经常拉不完 100KB
                req.timeoutInterval = 25
                req.cachePolicy = .reloadIgnoringLocalCacheData
                req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
                let host = url.host ?? addr
                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    guard let http = resp as? HTTPURLResponse else { lastErr = "\(host) 无响应"; sawErr = true; continue }
                    guard http.statusCode == 200 else { lastErr = "\(host) HTTP \(http.statusCode)"; sawErr = true; continue }
                    guard let p = decode(data) else { lastErr = "\(host) 解析失败 \(data.count) 字节"; sawErr = true; continue }
                    let total = p.groups.reduce(0) { $0 + $1.channels.count }
                    if p.version <= minVersion {
                        // 探针说不新、结果拉下来也不新（版本在 512 字节之外）：当作旧版跳过，别刷屏
                        lastErr = "\(host) 是旧版 v\(p.version)"
                        sawOld = true
                        Diag.shared.addThrottled("线上清单旧版跳过 v\(p.version) · \(host)（本机 v\(minVersion)）",
                                                 key: "pl.skip.\(host)", seconds: 300)
                        continue
                    }
                    Diag.shared.add("线上清单 v\(p.version) · \(p.groups.count) 组 / \(total) 台 · \(data.count) 字节 · \(host)")
                    if best == nil || p.version > best!.version {
                        best = p
                        bestData = data
                        bestTag = host
                        bestAddr = addr
                    }
                } catch {
                    lastErr = "\(host) \(error.localizedDescription)"
                    sawErr = true
                }
            }
            if best != nil { break }
            if attempt < retries { try? await Task.sleep(nanoseconds: 800_000_000) }
        }
        if let b = best, let d = bestData {
            try? d.write(to: remoteCacheURL)
            if !bestAddr.isEmpty { prefURL = bestAddr }
            let total = b.groups.reduce(0) { $0 + $1.channels.count }
            lastRemoteStatus = "线上清单 v\(b.version) · \(b.groups.count) 区 / \(total) 台 · 取到 \(d.count) 字节 · \(bestTag)"
            Diag.shared.add("线上清单选定 v\(b.version) · \(b.groups.count) 组 / \(total) 台 · 来源 \(bestTag)")
            return b
        }
        if !sawErr, sawOld {
            // 四个源都只是「不比本机新」，一个真错误都没有 —— 这不是没取到
            lastRemoteStatus = "线上无新版 · 本机已是最新 v\(minVersion)"
            Diag.shared.addThrottled("线上清单无新版 · 本机已是 v\(minVersion)（线上源都比它旧）",
                                     key: "pl.nonew", seconds: 300)
            return nil
        }
        lastRemoteStatus = "线上没取到 · \(lastErr)"
        Diag.shared.add("线上清单没取到 · \(lastErr)")
        return nil
    }
}

// MARK: - 设置

/// 画面铺法（1.10.67 / 118）
///
/// 用户要「和夜匣一样几种常用全屏按钮」，所以给三档，各自说清楚：
/// · `fit` —— 还原比例：整幅画面放进来，多出来的地方留黑边（不裁不变形）
/// · `cover` —— 铺满：等比放大到盖住整屏，多出来的边裁掉（不裁不变形）
/// · `stretch` —— 拉伸：直接铺满整块（非等比，脸会变扁，专门给「宁愿变形也不要黑边」的场景）
enum FitMode: String, CaseIterable {
    case fit
    case cover
    case stretch

    var title: String {
        switch self {
        case .fit: return "还原比例"
        case .cover: return "铺满"
        case .stretch: return "拉伸"
        }
    }

    var icon: String {
        switch self {
        case .fit: return "aspectratio"
        case .cover: return "arrow.up.left.and.arrow.down.right"
        case .stretch: return "arrow.left.and.right.square"
        }
    }
}

enum Prefs {
    private static let d = UserDefaults.standard

    static var favorites: Set<String> {
        get { Set(d.stringArray(forKey: "fav.ids") ?? []) }
        set { d.set(Array(newValue), forKey: "fav.ids") }
    }

    /// **170：观看历史**（最近看过的片，最新的在前面，最多 80 条）。
    /// 用户原话：「收藏和历史观看专区我根本也没看见」——历史以前压根没存过。
    static var watchHistory: [String] {
        get { d.stringArray(forKey: "hist.ids") ?? [] }
        set { d.set(Array(newValue.prefix(80)), forKey: "hist.ids") }
    }

    static var adultPass: String {
        get { d.string(forKey: "adult.pass") ?? "" }
        set { d.set(newValue, forKey: "adult.pass") }
    }

    /// 自建播放入口：把磁力片转成视频流的那台机器（形如 http://192.168.1.10:8080）。
    /// 清单里 4K 新片区的源写成 `vmg:<infohash>`，起播时用这个地址拼成 /v/<hash>。
    static var vmgPlayService: String {
        get { (d.string(forKey: "vmg.play.service") ?? "").trimmingCharacters(in: .whitespaces) }
        set { d.set(newValue.trimmingCharacters(in: .whitespaces), forKey: "vmg.play.service") }
    }

    /// 上次待过的分区（145：默认空 —— 没真点进去过就没有记录）。
    /// 以前默认值是 "taiwan"，`LiveStore.init` 又拿它当当前分组，
    /// 装完第一次打开就自动选中「台湾频道」、摊开一片台，用户一句话：
    /// 「台湾频道我也没点啊这些台怎么出来了」。现在只当首页那颗「继续上次」用。
    static var lastGroup: String {
        get { d.string(forKey: "last.group") ?? "" }
        set { d.set(newValue, forKey: "last.group") }
    }

    /// 是否把「清单里一条源都没有」的台也列出来。
    /// 默认 false：这类台（台湾付费 OTT、央视几个付费频道）公开源确实没有，
    /// 列出来只会让人点进去等黑屏，所以默认不显示；想看台名可在设置里打开。
    static var showEmptyChannels: Bool {
        get { d.bool(forKey: "list.showEmpty") }
        set { d.set(newValue, forKey: "list.showEmpty") }
    }

    /// 封面墙一行几部（1.10.125 / 176；182 改三档、默认两列 = 中等）。
    ///
    /// 176 把默认设成「一行一部、单格最大 620」—— 1600px 宽的海报拉到 620pt，
    /// 一片墙一张就是半屏，跟区顶 132pt 的女优头图摆在一页里差三倍大小，
    /// 用户截图说的「尺寸封面错误」就是这个。182 起：
    /// **默认两列（单格约 240pt，中等）**，档位改成 一行 / 两列 / 三列 循环，
    /// 想看清切一行（上限 460，不再 620），想扫得快切三列。选过会记住。
    static var posterColumns: Int {
        get {
            // **183：升级后强制回一次「两列」**。
            // 176 那版把默认设成一行，用户点过、值就存在这台机器上了 —— 光改默认值没用，
            // 装上新版还是「一行」：一张片占满整屏、下面一片空（用户截图问「怎么显示成这样」）。
            // 所以迁移一次：这个标记没写过 = 老设置 → 直接重置成两列，之后用户自己切的照旧记住。
            if !d.bool(forKey: "poster.cols.mig183") {
                d.set(2, forKey: "poster.cols")
                d.set(true, forKey: "poster.cols.mig183")
                return 2
            }
            let v = d.integer(forKey: "poster.cols")
            return (v >= 1 && v <= 3) ? v : 2
        }
        set { d.set(min(3, max(1, newValue)), forKey: "poster.cols") }
    }

    /// 进到「封面有错」的区时，后台自动按番号去源站取官方图（1.10.98 / 149）。
    /// 默认开：不打开的话用户得自己去设置里点，等于没修。
    static var coverHealAuto: Bool {
        get {
            if d.object(forKey: "cover.heal.auto") == nil { return true }
            return d.bool(forKey: "cover.heal.auto")
        }
        set { d.set(newValue, forKey: "cover.heal.auto") }
    }

    /// 画面「铺满 / 完整」的选择。默认完整（不裁切）；用户双击选了铺满就记住，
    /// 换台不再被打回完整 —— 否则每次换台都要再双击一次。
    static var fill: Bool {
        get { d.bool(forKey: "video.fill2") }
        set { d.set(newValue, forKey: "video.fill2") }
    }

    /// 每个台单独记住「铺满 / 完整」。
    /// 4:3 的老 SD 台铺满才不留两侧黑边，16:9 的台又不想被裁，
    /// 一个全局开关管不了所有台 —— 所以按台存，双击改了只影响这个台。
    static func fillFor(_ id: String) -> Bool? {
        let m = d.dictionary(forKey: "video.fill.byChannel") as? [String: Bool]
        return m?[id]
    }
    static func setFillFor(_ id: String, _ v: Bool) {
        var m = (d.dictionary(forKey: "video.fill.byChannel") as? [String: Bool]) ?? [:]
        m[id] = v
        d.set(m, forKey: "video.fill.byChannel")
    }

    // MARK: 画面铺法（1.10.67 / 118）

    /// **151：整条「全局铺法」拆掉了。**
    ///
    /// 147 及以前，`applyFit` 除了按台记，还写一个全局键 `video.fitmode`。
    /// 于是只要用户在**任意一个台**上双击过一次「铺满」、或者点过一次「拉伸」，
    /// 这个值就永远留在设备上；148 之后虽然不再写它，**打开时却还在读它**
    /// （`Prefs.fitFor(id) ?? Prefs.fitMode`）—— 每个没单独设过的台都继承那个值。
    /// 用户看到的就是「所有区所有台有的打开就是两边被裁的 / 被拉扁的」，
    /// 而且播一会儿画面尺寸报上来又像「自己好了」。这就是那台机器的病根。
    ///
    /// 现在：没单独设过的台一律「还原比例」；旧版这几个键在启动时清一次。
    static let legacyFramingKeys = [
        "video.fitmode",          // 旧全局铺法（铺满/拉伸会被带到这里）
        "video.fill2",            // 更早的双击「铺满」全局开关
        "video.fill.byChannel",   // 更早的按台「铺满」字典
        "video.fitmode.byChannel" // 147 及以前按台写的铺法（那时和全局一起写，值多半是脏的）
    ]

    /// 启动清一次旧铺法键。返回清掉了几个（>0 就写一行启动日志，便于核对装的是新版）。
    @discardableResult
    static func migrateFramingOnce() -> Int {
        if d.bool(forKey: "mig.framing.151") { return 0 }
        var n = 0
        for k in legacyFramingKeys where d.object(forKey: k) != nil {
            d.removeObject(forKey: k)
            n += 1
        }
        d.set(true, forKey: "mig.framing.151")
        return n
    }

    /// 每个台单独记住自己选的铺法（4:3 老台要铺满、16:9 的台要还原比例）
    static func fitFor(_ id: String) -> FitMode? {
        let m = d.dictionary(forKey: "video.fitmode2.byChannel") as? [String: String]
        guard let s = m?[id] else { return nil }
        return FitMode(rawValue: s)
    }

    static func setFitFor(_ id: String, _ m: FitMode) {
        var t = (d.dictionary(forKey: "video.fitmode2.byChannel") as? [String: String]) ?? [:]
        t[id] = m.rawValue
        d.set(t, forKey: "video.fitmode2.byChannel")
    }

    /// 这个台**上次量到的画面比例**（宽/高）。
    ///
    /// 为什么要存：换台之后内核要等新流出画才报 dwidth/dheight，这中间老代码退回 16:9 占位
    /// —— 4:3 的老台一打开就是「宽画幅 + 上下大黑边」，播一两秒才跳成正常（用户说的
    /// 「有的打开就这样、播一播又正常了」）。存下来之后同一个台再打开第一帧就是对的。
    static func aspectFor(_ id: String) -> CGFloat? {
        guard !id.isEmpty else { return nil }
        let m = d.dictionary(forKey: "video.aspect.byChannel") as? [String: Double]
        guard let v = m?[id], v > 0.2, v < 6 else { return nil }
        return CGFloat(v)
    }

    static func setAspectFor(_ id: String, _ r: CGFloat) {
        guard !id.isEmpty, r > 0.2, r < 6 else { return }
        var m = (d.dictionary(forKey: "video.aspect.byChannel") as? [String: Double]) ?? [:]
        let v = (Double(r) * 1000).rounded() / 1000
        if let old = m[id], abs(old - v) < 0.002 { return }
        m[id] = v
        if m.count > 4000 { m.removeAll() }   // 上限保护（真到这一步就重来）
        d.set(m, forKey: "video.aspect.byChannel")
    }

    static var lastChannel: String {
        get { d.string(forKey: "last.channel") ?? "" }
        set { d.set(newValue, forKey: "last.channel") }
    }

    /// 上次自动/手动对齐线上清单的时间（源全不通时自己再拉，6 小时最多一次）
    static var remoteChecked: Date {
        get { d.object(forKey: "remote.checked") as? Date ?? .distantPast }
        set { d.set(newValue, forKey: "remote.checked") }
    }

    /// 上次「这台全不通 → 立刻去线上看新地址」的时间（60 秒冷却，别一直点一直拉）
    static var remoteTriedAt: Date {
        get { d.object(forKey: "remote.tried") as? Date ?? .distantPast }
        set { d.set(newValue, forKey: "remote.tried") }
    }

    static var volume: Double {
        get { d.object(forKey: "volume") == nil ? 100 : d.double(forKey: "volume") }
        set { d.set(newValue, forKey: "volume") }
    }

    /// 切台时自动挑「此刻最快」的那条源先播（默认开）。
    ///
    /// 关掉就严格按清单顺序起播。有些台清单第一条是官方 CDN，实际在这一家网络里
    /// 反而不如第二条快 —— 开启时先并发量一下前几条的真实速率，挑第一条最快的，
    /// 代价是起播多等最多 0.6 秒；换来的是不会先播一条慢源再卡一下换源。
    static var autoBest: Bool {
        get { d.object(forKey: "play.autoBest") == nil ? true : d.bool(forKey: "play.autoBest") }
        set { d.set(newValue, forKey: "play.autoBest") }
    }

    /// 115 云盘点播要不要拉 4K 档。**默认关 = 走 1080P**（2026-12-27 用户定）。
    ///
    /// 115 的转码 master 里固定两档：3840x2160 / 7.5Mbps 和 1920x1080 / 3Mbps。
    /// 播放内核原先设的是 `hls-bitrate=max`，等于**永远拿 4K**：
    /// 单条流要稳住 8~10Mbps 才不缓冲，网络一抖就干等，而 1080 只要 3Mbps。
    /// 关着的时候中继直接把 master 裁到只剩 1080 那档，内核连选的机会都没有；
    /// 打开就原样给全部档位，内核按 max 选 3840x2160。
    static var cloud4K: Bool {
        get { d.bool(forKey: "c115.4k") }
        set { d.set(newValue, forKey: "c115.4k") }
    }

    /// **单片走 4K 档（2026-12-31）**
    ///
    /// 清单里某条 115 源标了 `"k4": true`（或 label 里写了 4K）时，
    /// 起播那一刻把它的 pickcode 记进来。中继裁 115 master 时按地址里的
    /// pickcode 对一下：在名单里就给 4K 那档，不在就照旧 1080。
    ///
    /// 为什么不直接开全局 `cloud4K`：那会把 115 全部片都推到 7.5Mbps，
    /// 网一抖就转圈；用户要的只是他点的那一部。
    ///
    /// 为什么是**名单**而不是「当前那一部」：进区预热会把其它几十部的候选也跑一遍，
    /// 只留一个当前值的话，预热点到别的片就把正在播的这部顶掉了 —— 播到一半降回 1080。
    static var pick4Ks: [String] {
        get { d.stringArray(forKey: "c115.pick4k.list") ?? [] }
        set { d.set(Array(newValue.suffix(16)), forKey: "c115.pick4k.list") }
    }

    static func markPick4K(_ pc: String) {
        guard pc.count >= 8 else { return }
        var list = pick4Ks
        if list.contains(pc) { return }
        list.append(pc)
        pick4Ks = list
    }

    /// **MissAV 区走 App 自己的播放器（1.10.89 / 140 用户定）**
    ///
    /// 用户原话：「不喜欢网页播放，还是喜欢播放器播放」。
    /// 所以这层彻底关掉：getter 直接返回 `false`，控制条上那颗「网页/原生」按钮也已经撤掉。
    /// 网页播放那一层的代码**先留着不删** —— 万一哪天要回去，只改这一行；
    /// 现在就把它整块删掉，等于顺手改一大片 body，风险比收益大。
    ///
    /// 原生这条路是有底气的：真机日志 14:56:22 设备直连 `c.surrit.com` 拿到
    /// `HTTP 200 · 58695 字节 · 含 #EXTM3U` —— 这台机器的出口根本没被拦，
    /// 131 那轮「机房/家宽/专线全 403」是沙箱侧测的，不该拿它给原生判死刑。
    static var mavWeb: Bool {
        get { false }
        set { }
    }
}
