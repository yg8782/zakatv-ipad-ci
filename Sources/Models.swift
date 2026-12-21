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
}

struct ChannelDTO: Codable, Identifiable, Hashable {
    var id: String = ""
    var name: String = ""
    var gw: String?
    var group: String?
    var note: String?
    var sources: [SrcDTO] = []

    static func == (a: ChannelDTO, b: ChannelDTO) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

struct GroupDTO: Codable, Identifiable, Hashable {
    var id: String = ""
    var name: String = ""
    var channels: [ChannelDTO] = []

    static func == (a: GroupDTO, b: GroupDTO) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

struct PlaylistDTO: Codable {
    var version: Int = 0
    var updated: String?
    var note: String?
    var groups: [GroupDTO] = []
}

// MARK: - 清单仓库：内置一份 + 线上更新一份

enum SourceRepo {

    static func decode(_ data: Data) -> PlaylistDTO? {
        guard let p = try? JSONDecoder().decode(PlaylistDTO.self, from: data), !p.groups.isEmpty else { return nil }
        return p
    }

    static func builtin() -> PlaylistDTO {
        guard let url = Bundle.main.url(forResource: "sources", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let p = decode(data) else {
            return PlaylistDTO(version: 0, updated: nil, note: nil, groups: [])
        }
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

    /// 拉线上清单（版本不低于本地才用）
    static func fetchRemote() async -> PlaylistDTO? {
        guard let url = URL(string: "https://zakatv-src.web.zaka.live/sources.json") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            guard let p = decode(data) else { return nil }
            try? data.write(to: remoteCacheURL)
            return p
        } catch {
            return nil
        }
    }
}

// MARK: - 设置

enum Prefs {
    private static let d = UserDefaults.standard

    static var favorites: Set<String> {
        get { Set(d.stringArray(forKey: "fav.ids") ?? []) }
        set { d.set(Array(newValue), forKey: "fav.ids") }
    }

    static var adultPass: String {
        get { d.string(forKey: "adult.pass") ?? "" }
        set { d.set(newValue, forKey: "adult.pass") }
    }

    static var lastGroup: String {
        get { d.string(forKey: "last.group") ?? "taiwan" }
        set { d.set(newValue, forKey: "last.group") }
    }

    /// 是否把「清单里一条源都没有」的台也列出来。
    /// 默认 false：这类台（台湾付费 OTT、央视几个付费频道）公开源确实没有，
    /// 列出来只会让人点进去等黑屏，所以默认不显示；想看台名可在设置里打开。
    static var showEmptyChannels: Bool {
        get { d.bool(forKey: "list.showEmpty") }
        set { d.set(newValue, forKey: "list.showEmpty") }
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

    /// 画面模式：true = 铺满（等比放大到铺满屏幕，切掉多余边缘，不留黑边）；false = 适应（完整显示，留黑边）
    /// 默认铺满 —— 这批源 16:9，iPad 是 4:3/更宽，适应模式四周一大圈黑边，用户第一眼就是「怎么不是全屏」
    static var fillScreen: Bool {
        get { d.object(forKey: "video.fill") == nil ? true : d.bool(forKey: "video.fill") }
        set { d.set(newValue, forKey: "video.fill") }
    }
}
