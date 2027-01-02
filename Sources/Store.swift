import SwiftUI
import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#endif

/// 点播片区的排序方式（1.10.64 / 115）
///
/// 只在本地重排，一个字都不联网：手指点下去列表立刻换序，不转圈、不等。
enum ChannelSort: String, CaseIterable, Identifiable {
    /// 最近更新：源站列表本身的顺序（新收进来的在最前）
    case recent
    /// 发行日期：片子自己的发行日，新的在前
    case release
    /// 名称
    case name

    var id: String { rawValue }

    var label: String {
        switch self {
        case .recent: return "最近更新"
        case .release: return "发行日期"
        case .name: return "名称"
        }
    }
}

/// 探活结果标记（给首帧等待用：探到死就立刻换，不必等满超时）
final class ProbeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var dead = false
    func trip() {
        lock.lock()
        dead = true
        lock.unlock()
    }
    var tripped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return dead
    }
}

/// 播放逻辑：
/// 进区预热探活 → 点开直接用本机验证过能播的那条 → 不行自动跳下一条（不让你盯黑屏等）。
@MainActor
final class LiveStore: ObservableObject {

    @Published var playlist: PlaylistDTO
    @Published var groupId: String
    /// **大区聚合视图（1.10.65 / 116）**
    ///
    /// 成人A片区底下有 19 个分区（8 大系列 + 8 个女优 + LTX + 欧美中文 + MissAV），
    /// 想找某一部片得先进分区再翻封面，等于没有搜索。用户要的是「在成人A片区这一层
    /// 直接搜」，所以这里记住聚合的大区名：groupId == "__section" 时，
    /// currentGroup 把这些分区的片子合成一个虚拟分组，搜索/排序/封面墙/上下切台全都照旧能跑。
    @Published var sectionScope: String? = nil
    @Published var current: ChannelDTO?
    @Published var status: String = "选一个台开始"
    @Published var favorites: Set<String>
    @Published var search: String = ""
    /// 只用来在「显示暂无源的台」开关切换时让列表立刻刷新，不参与业务
    @Published var listRev = 0
    @Published var adultUnlocked = false
    /// 正在播第几条源 / 这台共几条（播放器上「换源」按钮要显示）
    @Published var sourceIndex = 0
    /// 包里内置清单的版本（设置页要显示：装到旧包/包装错了一眼就看出来）
    @Published var builtinVersion: Int = 0
    /// 当前用的这份清单是不是线上拉回来的（false = 只用了包内那份）
    @Published var playlistIsRemote: Bool = false
    @Published var sourceCount = 0

    /// **新片自动更新（1.10.70 / 121）**
    /// 本机从 115 扫出来的新片（区 id → 条目）。每天自动扫一次，区里「新片更新」按钮手动也能扫。
    @Published var autoNew: [String: [ChannelDTO]] = [:]
    @Published var newScanTip: String = ""
    @Published var newScanning: Bool = false

    /// **170：观看历史**（最新在前）。存 id，按 id 回清单里取条目。
    @Published var historyIDs: [String] = Prefs.watchHistory

    /// 记一条观看历史（点开就算，换台/重开都还在）
    func noteWatched(_ ch: ChannelDTO) {
        guard !ch.id.hasPrefix("__") else { return }
        var list = historyIDs
        list.removeAll { $0 == ch.id }
        list.insert(ch.id, at: 0)
        if list.count > 80 { list = Array(list.prefix(80)) }
        if list != historyIDs {
            historyIDs = list
            Prefs.watchHistory = list
        }
    }

    /// 下载专区：已经存到本机的片（按 Offline 的账本 + 文件真在）
    ///
    /// **2026-12-31：正在下载的也算进来。**
    /// 用户要「自动下到下载专区」—— 如果只列已完成的，后台下的那 1.9GB 在专区里
    /// 连影子都没有，他只会觉得「说好自动下，怎么没有」。现在下到一半就在这儿，
    /// 卡片右上角带进度圆环，点一下可以取消。
    var downloadedChannels: [ChannelDTO] {
        let off = Offline.shared
        var ids = Set(off.entries.keys.filter { off.localFile($0) != nil })
        for (id, st) in off.states where st.isWorking { ids.insert(id) }
        guard !ids.isEmpty else { return [] }
        return ids.compactMap { id in channels.first { $0.id == id } }
    }

    /// **点播片区的排序（1.10.64 / 115）**
    ///
    /// 用户原话：missav 那个区要「最近更新 / 发行日期」两个排序，手点就能切。
    /// 切换只在本地重排已有数组，不重新联网、不转圈 —— 手指点下去立刻变。
    @Published var channelSort: ChannelSort = .recent

    /// 现在这个区是不是按「封面墙」摆（夜匣分区那种一格一格的）
    ///
    /// 判据：成人A片区下的分区、或者八成以上条目带封面的区（点播片）。
    /// 直播台没封面，照旧一行一台 —— 台名 + 收藏星标那套翻起来更快。
    var isPosterZone: Bool {
        // **下载专区也必须按封面墙摆（1.10.122 / 173）**
        //
        // 172 把「删除」那颗红垃圾桶挂在封面卡的 `PosterCard` 上，可下载专区
        // (`__off`) 在 `groups` 里没有对应分组、`currentGroup` 是 nil —— 走到这里
        // 就 `return false`，于是它一直按普通列表摆，那颗按钮**从来没被渲染过**。
        // 用户点了半天「怎么删不了」，真正原因就在这一行。
        // 下载专区里全是已存到本机的点播片，每一部都有封面，本来就该按封面墙摆。
        if groupId == "__off" { return true }
        // 本地影片（1.10.123 / 174）：导进来的片子都有缩略图，按封面墙摆最好找
        if groupId == LocalVault.groupId { return true }
        guard let g = currentGroup else { return false }
        if groupId == "__fav" {
            return g.channels.filter { $0.cover != nil }.count * 10 >= max(g.channels.count, 1) * 8
        }
        if g.section == "成人A片区" { return true }
        let n = g.channels.count
        guard n >= 6 else { return false }
        let c = g.channels.filter { $0.cover != nil }.count
        return c * 10 >= n * 8
    }

    /// 这个区有没有「发行日期」可比（没有的话切换按钮不给点，免得点了没反应）
    var hasReleaseDates: Bool {
        guard let g = currentGroup else { return false }
        return g.channels.contains { $0.released != nil }
    }

    /// 封面墙的卡片比例：成人A片区那批是官方竖版海报（3:4），
    /// MissAV 抓回来的是横版（16:9）—— 比例用错了封面就会被裁掉半张脸。
    /// 122 起清单可以直接给每个区下发 poster（landscape / portrait），
    /// 新女优区的官方原图是 499×281 横版，写竖框会裁掉一多半，所以以清单为准。
    var postersArePortrait: Bool {
        // 本地影片的缩略图是「从片子本身截的一帧」，16:9 横版
        if groupId == LocalVault.groupId { return false }
        if let p = currentGroup?.poster?.lowercased() {
            if p == "landscape" || p == "wide" || p == "horizontal" { return false }
            if p == "portrait" || p == "tall" || p == "vertical" { return true }
        }
        // **1.10.103 / 154：清单没写 poster 的区，按包里那批图的真实宽高数，不猜。**
        //
        // 34 个区里只有 6 个写了 poster，其余全靠下面那句兜底 —— 而兜底写的是
        // 「非 missav 一律竖版」。实测 LTX 区 400 张封面里 **396 张是横图**，
        // 全被塞进 3:4 竖框，`.fill` 把左右各切掉一大块。用户说的「封面显示错误」就是这个。
        if let g = currentGroup, !g.id.hasPrefix("__") {
            return posterIsPortrait(g.id)
        }
        return !groupId.hasPrefix("missav")
    }

    /// 这个区的封面是横版还是竖版（按包里真实图片量，同一个区只数一次）
    private var posterShapeCache: [String: Bool] = [:]

    func posterIsPortrait(_ gid: String) -> Bool {
        if let v = posterShapeCache[gid] { return v }
        guard let g = groups.first(where: { $0.id == gid }) else { return true }
        var portrait = 0, wide = 0, seen = 0
        for ch in g.channels {
            guard let c = ch.cover, c.hasPrefix("bundle:") else { continue }
            guard let sz = PosterCover.bundleSize(String(c.dropFirst("bundle:".count))),
                  sz.height > 0 else { continue }
            if sz.width / sz.height > 1.1 { wide += 1 } else { portrait += 1 }
            seen += 1
            if seen >= 24 { break }     // 取样 24 张就够定调，不必把 891 张全读一遍
        }
        guard seen > 0 else { return true }
        let v = portrait >= wide
        posterShapeCache[gid] = v
        return v
    }

    let engine = MPVEngine()

    /// **网页内嵌播放（1.10.88 / 139）**
    ///
    /// MissAV 区的片源 CDN 按出口 IP 段拦（机房/家宽/专线全 403，131 实测），
    /// 原生路只能借中继，中继出口在人家的黑名单上。这一条是绕过它唯一还走得通的道：
    /// 开一个真 WebKit 把片源页跑起来，清单和分片由**页面自己**去要 —— 走设备的 IP 和指纹，
    /// 站方就不拦。代价是自带进度条/字幕/选集用不上，由这一层自己补（见 WebBox）。
    let webBox = WebBox()
    /// 当前这部是不是正在走网页内嵌播放
    @Published var webMode = false

    /// **外链播放的提示（1.10.102 / 153）**
    ///
    /// MissAV 这部片点了会交给系统浏览器，App 里得说一声「去哪儿了」，
    /// 不然用户以为点空了。几秒后自己消失，不挡操作。
    @Published var externalTip: String?
    private var externalTipSeq = 0

    private var playGen = 0
    private var playTask: Task<Void, Never>?
    private var heatTask: Task<Void, Never>?
    /// 磁力片播放中的实时状态刷新（每 3 秒把「多少 KB/s、几个做种、需要多少」写进状态栏）。
    private var magnetWatch: Task<Void, Never>?
    private var retryRound = 0
    /// 点「换源」时跳过前面几条，直接从下一条开始
    private var skipSources = 0
    /// 「换源」轮到的位置：记的是**这台清单自己的源顺序**里的下标。
    /// 以前记的是「起播队列的下标+1」，而队列每次起播都重排、正在播的那条又被顶到第一个，
    /// 于是每按一次都只在第 1、2 条之间来回跳，第 3 条以后永远轮不到。
    private var srcCursor: [String: Int] = [:]
    /// 这一次起播是用户按「换源」触发的
    private var switching = false
    /// 现在真正在播的那个地址（换源要从它后面那条开始）
    private var playingURL = ""

    /// 当前播的是不是磁力片；是就返回它的 infohash。
    /// 磁力流地址是本机中继的 `http://127.0.0.1:<port>/bt/<40 位指纹>`。
    /// monitor 靠它区分「源站直播流」和「iPad 自己在下的磁力点播」——
    /// 后者不能用直播那套「上游清单几秒没出新片就判死」，那对本地磁力流永远是 ∞。
    private var magnetInfohash: String? {
        guard let r = playingURL.range(of: "/bt/") else { return nil }
        let rest = playingURL[r.upperBound...]
        let ih = String(rest.prefix(40)).lowercased()
        return ih.count == 40 ? ih : nil
    }

    /// 当前是不是「磁力点播」（8 大系列区 / 女优专区那些片）。
    /// 播放界面据此决定要不要出进度条 —— 直播台没有时长，出进度条只会误导。
    var isMagnetPlayback: Bool { magnetInfohash != nil }
    private var refreshing = false
    /// 清单同步正在进行（132）：三个入口撞在一起时不重复拉那份 3MB
    private var syncingPlaylist = false
    /// 这一轮是否已经为「全都不通」重问过网关（防一台死源上无限重问）
    private var gwDropped = false
    /// 「已验证线路」的台：点开先播那条（0.2 秒出画面），同时后台把**其余候选**并行探一遍。
    /// 那条一旦死掉，剩下的候选已经探好，直接按结果接上去 —— 不再一条条盲试。
    /// 用户日志里 Private 10 秒、辽宁影视剧 6.3 秒都是这么来的：已验证线路失效后退化成盲试。
    private var preLive: Set<String> = []

    init() {
        let builtin = SourceRepo.builtin()
        let cached = SourceRepo.remoteCached(builtinVersion: builtin.version)
        builtinVersion = builtin.version
        playlistIsRemote = (cached != nil)
        playlist = cached ?? builtin
        // 145：启动一律回首页 —— 一个区都不替用户预先选中。
        //
        // 以前这一行是拿 Prefs.lastGroup 直接当当前分组，而它的默认值是 "taiwan"：
        // 第一次装完一打开，左栏「台湾频道」自动高亮、频道列哗啦摊开一片台，
        // 用户一下都没点就看到这堆东西（144 的真机截图就是它）。
        // 上次在哪个区不再自动进，只做成首页那颗「继续上次」按钮，想接着看再点。
        groupId = Self.homeGroupId
        favorites = Prefs.favorites
        let f = Fast.shared.counts
        Diag.shared.add("清单 v\(playlist.version) · \(playlist.groups.count) 个分组 · \(channels.count) 个台")
        // **自动下载已按用户要求删掉（2026-12-31 晚）**
        // 用户原话：「自动下载功能删掉 我不用」。
        // 清单里就算还带着 `autodl: true` 也不会再动 —— 下载一律手点卡片上的 ⬇。
        Diag.shared.add("源记忆：能播 \(f.ok) 台 / 不通 \(f.bad) 条")
        autoNew = AutoUpdate.loadAll()
        let autoN = autoNew.values.reduce(0) { $0 + $1.count }
        if autoN > 0 { Diag.shared.add("本机新片更新：已并入 \(autoN) 部（115 各区）") }

        // 137：本机新片的封面再判一遍活（DMM 对没图的番号一律回 NOW PRINTING 占位图）。
        // 后台跑，判完把结果推回列表 —— 占位图换回片名卡。
        coverSub = NotificationCenter.default
            .publisher(for: .zakaCoversCleaned)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.autoNew = AutoUpdate.loadAll()
                self.visCache = nil
                self.listRev &+= 1
            }
        AutoUpdate.revalidateCovers()

        // 本地影片库变了（导入了新的 / 删了一条）→ 这一屏立刻跟着变（174）
        vaultSub = LocalVault.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.visCache = nil
                self.listRev &+= 1
            }

        Task { @MainActor in
            AppConfig.refresh()
            _ = await syncPlaylist(force: true)
            if let g = self.playlist.groups.first(where: { $0.id == self.groupId }) {
                self.preheat(g)
            }
            self.autoNewPicksIfDue()
        }
    }

    // MARK: 分组

    /// **1.10.103 / 154：MissAV 区整个去掉。**
    ///
    /// 用户原话：「missav区删掉吧」。
    /// 这个区的片源在 Cloudflare 后面按出口 IP 拦：直连和节点都回 200 + 1.4MB + 无 #EXTM3U
    /// + cf-cache-status: HIT —— 拿到的始终是挑战页，不是清单。App 内播了二十多个版本没通，
    /// 交给系统浏览器也不是他要的（他自己用夜匣看更顺）。那就不要了，别拿一个永远不会通的区
    /// 占着他的左栏和搜索。
    ///
    /// 裁在清单入口处，不写在 UI 上：收藏页、聚合大区、搜索结果、每日新片、上下切台
    /// 都是从 `playlist` 往下走的，入口裁一刀全都干净；写在界面上就得每条路径都记得过滤，
    /// 早晚漏一处又冒出来。
    static func strippingMissAV(_ p: PlaylistDTO) -> PlaylistDTO {
        let hasMissAV = p.groups.contains {
            $0.id.hasPrefix("missav") || $0.channels.contains { $0.id.hasPrefix("mav_") }
        }
        guard hasMissAV else { return p }
        var q = p
        var dropped = 0
        q.groups = p.groups.compactMap { g in
            if g.id.hasPrefix("missav") { dropped += g.channels.count; return nil }
            guard g.channels.contains(where: { $0.id.hasPrefix("mav_") }) else { return g }
            var gg = g
            gg.channels = g.channels.filter { !$0.id.hasPrefix("mav_") }
            dropped += g.channels.count - gg.channels.count
            // 整个区都是 MissAV 片（没人会有这种区，但漏了就留个空壳区在左栏）
            if gg.channels.isEmpty && !g.channels.isEmpty { return nil }
            return gg
        }
        if dropped > 0 {
            Diag.shared.add("MissAV 区已移除 · 去掉 \(dropped) 部（这个区的片源被 CDN 按出口拦，永远播不了）")
        }
        return q
    }

    /// **同区同番号只留一条 —— 当前不启用（2026-12-30 用户否决）**
    ///
    /// 用户原话：「封面显示错误和重复你是点也没改」。
    /// 查清单查出来的实据：LTX 区 891 部里有 **59 个番号各占 2~3 条**
    /// （4K 版 / restored 版 / LTX 编码版 / 无码版各一条），封面是同一张官方图。
    /// 用户翻这个区，看到的就是「好几张一模一样的封面挨在一起」。
    ///
    /// 处理：按番号归并，每部片只留一条 —— 优先 4K，其次无码 / restored。
    /// 被合并掉的条数写进 note（「另有 2 个版本」），不偷偷藏掉，用户知道这回事。
    ///
    /// 只对 LTX 区做：别的区名字里没有稳定番号（`Vixen 26-12-03 Sumiko` 这种日期样式
    /// 会被误当成番号，把一整个区合成一条 —— 那比重复严重得多）。
    /// ⚠️ 未启用：用户要的是「一部都不能少」（115 里 976 部要全在）。
    /// 同番号的多个版本改成在卡片上打版本角标区分，不做合并。
    static func deduped(_ p: PlaylistDTO) -> PlaylistDTO {
        var q = p
        var totalRemoved = 0
        q.groups = p.groups.map { g in
            guard g.id.hasPrefix("ltx") else { return g }
            var index: [String: Int] = [:]     // 番号 → keep 里的下标
            var keep: [ChannelDTO] = []
            var merged: [Int: Int] = [:]       // keep 下标 → 合并掉几条
            for ch in g.channels {
                guard let code = Self.releaseCode(ch.name) else { keep.append(ch); continue }
                if let idx = index[code] {
                    merged[idx, default: 0] += 1
                    totalRemoved += 1
                    if Self.qualityScore(ch) > Self.qualityScore(keep[idx]) { keep[idx] = ch }
                } else {
                    index[code] = keep.count
                    keep.append(ch)
                }
            }
            guard keep.count != g.channels.count else { return g }
            var gg = g
            gg.channels = keep.enumerated().map { i, ch in
                guard let n = merged[i], n > 0 else { return ch }
                var c = ch
                let extra = "另有 \(n) 个版本"
                c.note = (c.note?.isEmpty == false) ? (c.note! + " · " + extra) : extra
                return c
            }
            return gg
        }
        if totalRemoved > 0 {
            Diag.shared.add("同番号多版本已归并 · 去掉 \(totalRemoved) 条重复（每部片只留一条，优先 4K）")
        }
        return q
    }

    /// 从片名里认番号：`SSIS-886…` / `SONE-930 [4K60F]` / `jur_868` 都认。
    /// 认不出返回 nil（保持原样，不参与归并）。
    static func releaseCode(_ name: String) -> String? {
        let s = name.uppercased()
        guard let r = s.range(of: "[A-Z]{2,6}[-_ ]?[0-9]{2,5}", options: .regularExpression) else { return nil }
        let raw = String(s[r])
        // 至少一个字母后面跟 2 位以上数字才算；`SSIS` 这种光字母不算
        let digits = raw.filter { $0.isNumber }
        guard digits.count >= 2 else { return nil }
        return raw.replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "_", with: "-")
    }

    /// 同一番号多条时，哪条更值得留：4K > 无码 > restored > 其它
    static func qualityScore(_ ch: ChannelDTO) -> Int {
        let s = (ch.name + " " + (ch.note ?? "")).uppercased()
        var v = 0
        if s.contains("4K") { v += 100 }
        if s.contains("無碼") || s.contains("无码") || s.contains("-U-") || s.contains("_U_") { v += 30 }
        if s.contains("RESTORED") { v += 20 }
        if s.contains("60FPS") { v += 10 }
        return v
    }

    /// 清单里的分组 + 一个本地区（1.10.123 / 174）。
    ///
    /// 本地区不写进清单（清单是线的、所有设备共用），它只在**这台 iPad**上存在：
    /// 用户在「文件」里选中的 mp4 都摆在这里，点开播的是本机文件本身，不经转码。
    var groups: [GroupDTO] {
        var gs = playlist.groups
        // 放在最前面：用户导进来的片子是他自己的，比任何一个线上分区都优先
        gs.insert(LocalVault.shared.group, at: 0)
        return gs
    }

    /// 全量台表（132 加缓存）。
    ///
    /// 原来是 `groups.flatMap { $0.channels }` —— 每次访问都把 5570 台重新摊一遍、
    /// 分配一个新数组。清单换一版时所有视图同时重算，几遍下来就是 132 日志里
    /// 那句「主线程卡住 1.6 秒」。同一版本里 DTO 是不变的，按版本号缓存一次就够。
    private var cachedAllChannels: (version: Int, list: [ChannelDTO])?

    var channels: [ChannelDTO] {
        if let c = cachedAllChannels, c.version == playlist.version { return c.list }
        let list = playlist.groups.flatMap { $0.channels }
        cachedAllChannels = (playlist.version, list)
        return list
    }

    /// 当前分组。`__section` = 大区聚合视图（成人A片区跨分区搜片）。
    var currentGroup: GroupDTO? {
        if groupId == Self.sectionGroupId, let sec = sectionScope {
            let chs = Self.dedupeSection(groups.filter { $0.section == sec }.flatMap { $0.channels })
            return GroupDTO(id: Self.sectionGroupId, name: sec, channels: chs, section: sec)
        }
        return groups.first { $0.id == groupId }
    }

    /// **187 · 大区聚合去重（用户原话：「成人A片区封面还是全是重复和错误」）**
    ///
    /// 真因不在渲染、也不在内存：A 区是把 19 个分区**摊平**成一页（8 大系列 + 8 位女优
    /// + LTX + 欧美中文 + MissAV），同一部片本来就会同时属于「厂牌区」和「女优区」，
    /// 于是同一条片、同一张内置封面在聚合页里出现两次 —— 实测 3015 条里 80 张封面
    /// 被 160 条条目共用，全都是这种「一片两挂」。用户看到的就是一片重复。
    ///
    /// 这里按片名做一层归并：同一部片只留第一条（优先留带内置封面的那条），
    /// 各分区内部照旧一条不少，只有聚合视图不再重复。
    static func dedupeSection(_ list: [ChannelDTO]) -> [ChannelDTO] {
        var best: [String: Int] = [:]
        var out: [ChannelDTO] = []
        out.reserveCapacity(list.count)
        for c in list {
            let k = sectionKey(c)
            if k.isEmpty {
                out.append(c)
                continue
            }
            if let i = best[k] {
                // 已经有了：只有「新这条带内置封面、旧那条没有」才换掉，其余一律跳过
                if out[i].cover == nil, c.cover != nil { out[i] = c }
                continue
            }
            best[k] = out.count
            out.append(c)
        }
        return out
    }

    /// 聚合页的归并键。
    ///
    /// 优先用**内置封面文件名**：A 区这批官方海报一部片一张，文件名跟片子一一对应。
    /// 实测这样能精确抓到同一部片的两次挂载（各分区里片名写法不一样：
    /// 「Transfixed 26 09 23 …」和「Narcos-tfx-26-09-23-…」、「SONE-930 [4K60F].restored」
    /// 和「SONE-930-LTX」，靠片名怎么归一都合不到一起，靠封面文件一次就准）。
    /// 没有内置封面的条目退回片名归一，按画质/修复/水印后缀合。
    static func sectionKey(_ c: ChannelDTO) -> String {
        if let cov = c.cover, cov.hasPrefix("bundle:") {
            return "cov:" + String(cov.dropFirst("bundle:".count)).lowercased()
        }
        return "t:" + filmKey(c.name)
    }

    /// 片名归一：去掉画质 / 修复 / 水印这类「同一部片的不同版本」后缀，只留片名本身。
    static func filmKey(_ name: String) -> String {
        let stop: Set<String> = ["4k", "2k", "8k", "hd", "fhd", "uhd", "sd",
                                 "1080p", "720p", "2160p", "1080", "720", "2160",
                                 "ltx", "restored", "restore", "wm", "watermark",
                                 "uncensored", "uncen", "sub", "unc", "fix", "reup"]
        var buf = ""
        for ch in name.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(ch) {
                buf.unicodeScalars.append(ch)
            } else {
                buf.append(" ")
            }
        }
        let kept = buf.split(separator: " ").map(String.init).filter { !stop.contains($0) }
        return kept.joined(separator: "")
    }

    /// 大区聚合视图的假分组 id
    static let sectionGroupId = "__section"

    /// **首页（145）**：没选任何分区的那一屏。
    /// 一开 App 就停在这儿，左栏没有任何行被高亮，频道列也不摊开任何台
    /// —— 以前默认值是 "taiwan"，等于替用户点了台湾频道。
    static let homeGroupId = ""

    /// 现在是不是停在首页（没选分区）
    var atHome: Bool { groupId == Self.homeGroupId }

    /// 回首页：清掉分区、大区、搜索词，排序复位。
    func goHome() {
        groupId = Self.homeGroupId
        sectionScope = nil
        search = ""
        channelSort = .recent
    }

    /// 切到「整个大区」：把该大区下所有分区的片子合成一页。
    /// 搜索框的输入保留（用户就是带着关键词进来的）。
    func selectSection(_ name: String) {
        sectionScope = name
        groupId = Self.sectionGroupId
        channelSort = .recent
    }

    /// 新片更新（115 各区，1.10.70 / 121）：区里按钮手动触发 / 每天自动一次。
    func scanNewPicks(zone: String, manual: Bool = false, done: (() -> Void)? = nil) {
        guard !newScanning, AutoUpdate.zoneFolders[zone] != nil else { done?(); return }
        newScanning = true
        newScanTip = "正在扫 115 网盘新片…"
        var ex = Set<String>()
        for g in groups where g.id == zone {
            for c in g.channels {
                for s in c.sources {
                    if let u = s.url, u.hasPrefix("c115:") { ex.insert(String(u.dropFirst(5))) }
                }
            }
        }
        AutoUpdate.scan(zone: zone, existing: ex) { [weak self] n in
            guard let self else { done?(); return }
            // **179 真机 52.8 秒主线程卡死的真因（这条修掉）。**
            //
            // 以前这里**每个区都无条件** `self.autoNew = AutoUpdate.loadAll()`：
            // autoNew 是 @Published，一换 → visibleChannels 的缓存 key 变 → computeVisible()
            // 把 5600 多台整个重算一遍 + SwiftUI 重绘。34 个区 = 34 次全量重算，
            // 每区间隔 1.2 秒 → 主线程连续 50 多秒没空闲，watchdog 直接记成
            // 「主线程卡住 52.8 秒」。用户正好在这段时间点「本地导入 → 打开」，
            // 选择器的点击事件全被排在后面，日志里连 didPick 都不刷 —— 就是"没反应"。
            //
            // 实际绝大多数学区的新片数是 0，本来什么都不用变。
            // 只有真扫到新片（n > 0）才更新一次。
            if n > 0 { self.autoNew = AutoUpdate.loadAll() }
            self.newScanning = false
            self.newScanTip = n > 0 ? "新片更新：\(n) 部新片已并入" : "115 盘里没有新片（已是最新）"
            Diag.shared.add("新片更新 · \(zone) · 新片 \(n) 部")
            done?()
            if manual || n > 0 {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 6_000_000_000)
                    if self.newScanTip.hasPrefix("新片更新") || self.newScanTip.hasPrefix("115 盘") {
                        self.newScanTip = ""
                    }
                }
            }
        }
    }

    /// 每天自动扫一次（App 启动后超过 24 小时就扫；一个区扫完再下一个，别把 115 接口打太密）
    private func autoNewPicksIfDue() {
        let d = UserDefaults.standard
        if let t = d.object(forKey: AutoUpdate.lastRunKey) as? Date,
           Date().timeIntervalSince(t) < 24 * 3600 { return }
        d.set(Date(), forKey: AutoUpdate.lastRunKey)
        let zones = Array(AutoUpdate.zoneFolders.keys).sorted()
        Task { @MainActor in
            // **179 真机：启动后 20 秒就开始扫 34 个区，正撞在用户第一次点「本地导入」上。**
            // 先让 App 用起来（启动 + 拉清单 + 用户点几下），90 秒后再在后台慢慢扫。
            try? await Task.sleep(nanoseconds: 90_000_000_000)
            for z in zones {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    self.scanNewPicks(zone: z) { c.resume() }
                }
                // 1.2 秒太密：34 个区连着跑，中间用户一操作就被抢主线程。放宽到 3 秒。
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    /// 可见列表的缓存（132）。清单版本、分区、搜索词、排序、收藏任一变了就重算，
    /// 否则直接给上一份 —— 这个属性在 SwiftUI 里每次重绘都会被读，重算一次是几十毫秒。
    private var visCache: (key: String, list: [ChannelDTO])?

    /// 封面判活完成的通知订阅（137）
    private var coverSub: AnyCancellable?
    /// 本地影片库变了（导入/移除）→ 清可见列表缓存、通知视图重绘（174）
    private var vaultSub: AnyCancellable?

    /// 展示类偏好变了（比如封面墙一行/两列，176）——清缓存并让视图重算
    func visCacheDrop() {
        visCache = nil
        listRev &+= 1
    }

    var visibleChannels: [ChannelDTO] {
        let key = "\(playlist.version)|\(groupId)|\(sectionScope ?? "")|\(favorites.count)"
            + "|\(historyIDs.count)|\(Offline.shared.entries.count)"
            + "|\(Offline.shared.downloadingIDs.joined(separator: ","))"
            + "|\(autoNew[groupId]?.count ?? 0)|\(search)|\(channelSort.rawValue)"
            + "|\(Prefs.showEmptyChannels)|\(LocalVault.shared.rev)"
        if let c = visCache, c.key == key { return c.list }
        let r = computeVisible()
        visCache = (key, r)
        return r
    }

    private func computeVisible() -> [ChannelDTO] {
        var base: [ChannelDTO]
        if groupId == "__fav" {
            // 本地影片也能收藏（174）：收藏区里它跟线上片子并排
            base = (channels + LocalVault.shared.channels).filter { favorites.contains($0.id) }
        } else if groupId == "__hist" {
            // 观看历史：按看过的时间倒序，清单里已经没有的条目自动跳过
            base = historyIDs.compactMap { id in
                channels.first { $0.id == id } ?? LocalVault.shared.channels.first { $0.id == id }
            }
        } else if groupId == "__off" {
            base = downloadedChannels
        } else if groupId == LocalVault.groupId {
            // 本机影片（174）：直接就是这一台 iPad 上导进来的那几部
            base = LocalVault.shared.channels
        } else {
            base = currentGroup?.channels ?? []
            // **本机新片（115 各区，1.10.70 / 121）**：自动扫到 / 按钮扫到的先摆最前。
            // 已经进了线上清单的（同一个 pickcode）不再重复摆一条。
            if let extra = autoNew[groupId], !extra.isEmpty {
                var have = Set<String>()
                for c in base {
                    for s in c.sources {
                        if let u = s.url, u.hasPrefix("c115:") { have.insert(String(u.dropFirst(5))) }
                    }
                }
                let add = extra.filter { c in
                    guard let u = c.sources.first?.url, u.hasPrefix("c115:") else { return false }
                    return !have.contains(String(u.dropFirst(5)))
                }
                if !add.isEmpty { base = add + base }
            }
        }
        // 清单里一条源都没有、也没有网关入口的台：默认不列出来。
        // 这类台点开只能等一个「暂无可用源」，不如让它不出现，用户点到的每一个都能播。
        if !Prefs.showEmptyChannels {
            base = base.filter { !isEmptyChannel($0) }
        }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            // 片名里带番号（"HMN-925 學生時代…"），但清单 id 里也有（mav_hmn-925-…）。
            // 用户习惯直接打番号，带不带横杠都要能搜到，所以两边都匹配。
            let ql = q.lowercased()
            let qn = ql.replacingOccurrences(of: "-", with: "")
            let qn2 = ql.replacingOccurrences(of: " ", with: "")
            base = base.filter { c in
                if c.name.localizedCaseInsensitiveContains(q) { return true }
                let id = c.id.lowercased()
                if id.contains(ql) { return true }
                let idn = id.replacingOccurrences(of: "-", with: "")
                return idn.contains(qn) || idn.contains(qn2)
            }
        }
        // 点播片区按用户选的排序摆；直播区原样（清单顺序就是台号顺序）
        if isPosterZone {
            base = sortPosters(base)
        }
        return base
    }

    /// id → 在清单里的位置。**不能用 Dictionary(uniqueKeysWithValues:)**：
    /// 收藏区（__fav）是把各区的条目拼起来的，跨区同 id 会重复，那个初始化器遇到重复键直接崩。
    private func positionMap(_ list: [ChannelDTO]) -> [String: Int] {
        var m: [String: Int] = [:]
        for (i, c) in list.enumerated() where m[c.id] == nil { m[c.id] = i }
        return m
    }

    /// 封面墙的排序：**只在本地重排，不联网、不刷新清单。**
    private func sortPosters(_ list: [ChannelDTO]) -> [ChannelDTO] {
        switch channelSort {
        case .recent:
            // added 是清单里的收录顺序（0 = 最新进来的那条），没有就按清单位置
            let idx = positionMap(list)
            return list.sorted { a, b in
                let x = a.added ?? idx[a.id] ?? 0
                let y = b.added ?? idx[b.id] ?? 0
                if x == y { return (idx[a.id] ?? 0) < (idx[b.id] ?? 0) }
                return x < y
            }
        case .release:
            // 发行日期新的在前；没有日期的沉到后面。
            //
            // **同一天的那些必须再排一次（1.10.66 / 117）。**
            // 用户反馈「最近更新 / 发行日期 两个键点了没作用」——查下来是数据本身：
            // MissAV「無碼流出」这个区的清单就是按发行日抓的（2399 部逐条比过，
            // 两种排法位置差 0），站点也只给发行日期这一个日期字段，没有「上架/更新」时间。
            // 所以两键排出来必然一模一样，等于白摆两个键。
            // 现在同一天的按「番号」再排一次（一天平均二三十部，第一屏立刻能看出换了顺序），
            // 同时「最近更新」保留源站列表顺序 —— 往后每天上新补片，两者会自然拉开。
            let idx = positionMap(list)
            return list.sorted { a, b in
                switch (a.released, b.released) {
                case let (x?, y?):
                    if x == y {
                        let c = a.name.localizedStandardCompare(b.name)
                        if c == .orderedSame { return (idx[a.id] ?? 0) < (idx[b.id] ?? 0) }
                        return c == .orderedAscending
                    }
                    return x > y
                case (_?, nil): return true
                case (nil, _?): return false
                default:
                    let c = a.name.localizedStandardCompare(b.name)
                    if c == .orderedSame { return (idx[a.id] ?? 0) < (idx[b.id] ?? 0) }
                    return c == .orderedAscending
                }
            }
        case .name:
            return list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    /// 这台是不是「清单里根本没源」（不是探活失败，是压根没有地址可试）
    func isEmptyChannel(_ ch: ChannelDTO) -> Bool {
        let hasGw = !(ch.gw ?? "").isEmpty
        let hasSrc = ch.sources.contains { u in
            guard let s = u.url?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return !s.isEmpty
        }
        return !hasGw && !hasSrc
    }

    /// 当前分组里因为没源被隐藏掉的台数（设置页给个数，免得起疑）
    var hiddenEmptyCount: Int {
        guard !Prefs.showEmptyChannels else { return 0 }
        var base: [ChannelDTO]
        if groupId == "__fav" {
            base = channels.filter { favorites.contains($0.id) }
        } else {
            base = currentGroup?.channels ?? []
        }
        return base.filter { isEmptyChannel($0) }.count
    }

    func selectGroup(_ id: String) {
        // 从「整个大区」的搜索结果点进某个分区时，把大区那把关键词一起收掉，
        // 不然进了分区还是被过滤成空列表，看着像「这个分区没片」。
        if groupId == Self.sectionGroupId {
            search = ""
        }
        groupId = id
        sectionScope = nil
        Prefs.lastGroup = id
        // 进区一律回到「最近更新」——上次在某区切到日期排序，换区还留着会让人以为清单乱了
        channelSort = .recent
        if let g = groups.first(where: { $0.id == id }) {
            warmYouTube(g)
            preheat(g)
            healCovers(g)
        }
    }

    /// 进区时把「同一个区里好几部片共用同一张封面」的那批交给自愈（1.10.98 / 149）。
    ///
    /// 只补名单里的（`Resources/cover_heal.json`，按包内封面逐张内容哈希算出来的），
    /// 一次最多 12 张、后台串行 —— 每张要开一次真浏览器跑片源页，不能一口气全上。
    /// 用户滚到第二屏时第一批就补好了，补好的当场换图（PosterCover 收通知重读）。
    private func healCovers(_ g: GroupDTO) {
        guard Prefs.coverHealAuto else { return }

        // ① 115 那批（女优区 / LTX / 4K 里直接挂网盘的片）：没有番号，按片名去片源站也常搜不到，
        //    包里只能给 fill_*.jpg 占位图（1003 张，一张被十几部共用）。这批发给 115 通道，
        //    用内置登录态取这一部自己的转码清单、**抽一帧**当封面（157）。
        var items115: [(id: String, pc: String, name: String)] = []
        for c in g.channels {
            let cov = (c.cover ?? "").replacingOccurrences(of: "bundle:", with: "")
            guard cov.isEmpty || cov.hasPrefix("fill_") else { continue }
            for s in c.sources {
                let u = s.url ?? ""
                if u.hasPrefix("c115:") {
                    items115.append((c.id, String(u.dropFirst("c115:".count)), c.name))
                    break
                }
            }
        }
        if !items115.isEmpty {
            Diag.shared.add("封面自愈(115) · 进区 · \(g.name) · 这区还差 \(items115.count) 张")
            // 一轮只抽 8 张：一张要拉清单 + 解一帧，串着来 3~10 秒；一口气 24 张会把
            // 进区这几分钟都占住（还要和正在播的那条抢带宽）。滚一屏有 8 张新的就够看，
            // 下次再进这个区接着补。
            CoverHeal.shared.run115(items115, limit: 8)
        }

        // ② 有番号/有官网页的那批（同一个区里多部片共用一张图的）：开真浏览器按片名找
        let ids = g.channels.map { $0.id }
        let todo = CoverHeal.shared.pending(in: ids)
        guard !todo.isEmpty else { return }
        var titles: [String: String] = [:]
        for c in g.channels where todo.contains(c.id) { titles[c.id] = c.name }
        Diag.shared.add("封面自愈 · 进区 · \(g.name) · 这区还差 \(todo.count) 张")
        // **179 真机：一轮 12 张太慢（用户原话「90% 全是女优海报，一点也没改」）。**
        // 女优区现在整区都在名单里（v3 把兜底合成图条目全纳入了），
        // 12 张/轮意味着一个 118 部的区要滚十几次才补完，用户看到的一直是兜底图。
        // 40 张/轮：直取 HTML 那条路每张约 1~3 秒，一轮 1~2 分钟，后台跑不挡操作。
        CoverHeal.shared.runWhenFree(ids: todo, titles: titles, limit: 40)
    }

    /// YouTube 那批：进区就一次性把 12 条直链签回来（服务端批量接口 0.8 秒）。
    /// 之后点哪台都是缓存命中，起播路径上不用再等一次解析。
    private func warmYouTube(_ g: GroupDTO) {
        let gws = g.channels.compactMap { $0.gw }.filter { GwResolver.isYouTube($0) }
        guard !gws.isEmpty else { return }
        GwResolver.shared.warm(gws)
    }

    // MARK: 线上清单同步

    /// 跟线上清单对齐，返回一句人话（设置页直接显示）。
    ///
    /// 以前只有 init 里拉一次：App 一直在后台挂着、或者没彻底退出重开，
    /// 线上发了新分区（v97 的「台湾新闻 · YouTube」）用户永远看不到。
    /// 现在三个入口都走这里：启动、回到前台、设置里手动点。
    @discardableResult
    func syncPlaylist(force: Bool = false) async -> String {
        if !force {
            let since = Date().timeIntervalSince(Prefs.remoteChecked)
            if since >= 0, since < 300 { return "刚同步过清单（5 分钟内不重复拉）" }
        }
        // 132：三个入口（启动 / 回前台 / 手动点）会撞在一起，同时拉同一份清单。
        // 日志里 08:17:57 和 08:17:59 那两条就是这么来的 —— 一次同步还没完又起一次。
        if syncingPlaylist { return "正在同步清单，稍等一下" }
        syncingPlaylist = true
        defer { syncingPlaylist = false }
        Prefs.remoteChecked = Date()
        guard let r = await SourceRepo.fetchRemote(minVersion: playlist.version) else {
            let why = SourceRepo.lastRemoteStatus
            if why.contains("旧版") { return "已是最新（v\(playlist.version)）" }
            return why.isEmpty ? "没取到线上清单（稍后再点一次）" : "没取到线上清单 · \(why)"
        }
        let total = r.groups.reduce(0) { $0 + $1.channels.count }
        guard r.version > playlist.version else {
            return "已是最新（线上 v\(r.version)，本机 v\(playlist.version)）"
        }
        let before = playlist.version
        playlist = r
        playlistIsRemote = true
        Diag.shared.add("线上清单已切到 v\(r.version) · \(r.groups.count) 组 / \(total) 台")
        // 当前区在新清单里还在就重新预热，新加的分组/新换的源立刻生效
        if let g = groups.first(where: { $0.id == groupId }) { preheat(g) }
        return "已更新 v\(before) → v\(r.version)（\(r.groups.count) 个区 / \(total) 台）"
    }

    // MARK: 预热：进区先把这批台「此刻哪条线路真能出数据」探一遍

    func preheat(_ g: GroupDTO) {
        heatTask?.cancel()
        // 磁力区（8 大系列 / 女优专区）：**不能整区预热**（1600 多部种子，机器和网都扛不住），
        // 但完全不预热就是用户现在体感的「点开等几十秒」。
        // 折中（1.10.47「秒切秒播」）：只把区里最前面 3 部提前起任务、抢首段 2MB + 尾索引，
        // 每部占地几 MB。用户进区第一屏看到、先点的就是这几部 —— 点下去直接出画面。
        if g.id.hasPrefix("vmg_") {
            let ihs: [String] = g.channels.compactMap { ch -> String? in
                guard let u = ch.sources.compactMap({ $0.url }).first(where: { $0.hasPrefix("vmg:") }),
                      u.count >= 44 else { return nil }
                return String(u.dropFirst(4).prefix(40)).lowercased()
            }
            if !ihs.isEmpty {
                Diag.shared.add("进磁力区 · 预热前 \(min(5, ihs.count)) 部首段（点开就是秒开）")
                MagnetEngine.shared.prefetch(Array(ihs.prefix(5)))
            }
            return
        }
        // **MissAV 区（1.10.64 / 115）：不整区探活。**
        //
        // 这个区几百部片，全都在同一个片源 CDN（c.surrit.com）上。
        // 整区探一遍 = 一口气朝那台机器打几百个请求，轻则限流、重则整个区点开都 403；
        // 而且用户真正会点的就第一屏那几部，探完也是白探。
        // 片源清单本身是 HTTPS 直连，起播本来就快，这里直接不预热。
        if g.id.hasPrefix("missav") {
            Diag.shared.add("进 MissAV 区 · \(g.channels.count) 部 · 不整区探活（免得把片源 CDN 打成限流）")
            // 顺手把这台片源 CDN 的走法定下来（直连 / 走节点），省掉第一片点开先白等一轮超时。
            // **131：抽前几部（最多 3 个不同片源地址）**——单拿第一部会在「那一部被源站撤了」时
            // 把整台判成被挡（131 日志就是这么把整区带下水的）。
            let samples: [String] = g.channels.prefix(8).compactMap { ch -> String? in
                ch.sources.compactMap { $0.url }.first { url in
                    AppConfig.isMissavCDN(URL(string: url)?.host ?? "")
                }
            }
            if !samples.isEmpty {
                Task.detached(priority: .utility) { PlaylistRelay.shared.prewarmMissav(Array(samples.prefix(3))) }
            }
            return
        }
        let chans = g.channels
        guard !chans.isEmpty else { return }
        // 134：115 云盘条目一律不预热（heatOne 里早就 return false 了，探活不带登录态必 403）。
        // 但它们还挂在预热池里数数，于是 LTX 那 891 部全报「命中 0 台」——
        // 用户真机日志里看着像整区挂了，其实一部都没真探过。这里先分出来，别再混淆。
        func isCloudOnly(_ ch: ChannelDTO) -> Bool {
            let us = ch.sources.compactMap { $0.url }
            return !us.isEmpty && us.allSatisfy { C115.isCloudHost($0) }
        }
        let cloudOnly = chans.filter { isCloudOnly($0) }.count
        let heatable = cloudOnly > 0 ? chans.filter { !isCloudOnly($0) } : chans
        guard !heatable.isEmpty else {
            Diag.shared.add("进区不预热 · \(chans.count) 部全是云盘直连（点开现取）")
            return
        }
        // 裸流区（辽宁那批）用端口快探，0.6 秒一条、不打源站，整区开 4 路也快；
        // 网关台只是问一次网关（不打流），开 3 路；普通流还是 2 路（并发再高会把源站 CDN 打挂）
        let allRaw = chans.allSatisfy { ch in ch.sources.contains { Net.isRaw($0.url ?? "") } }
        let allGw = chans.allSatisfy { !($0.gw ?? "").isEmpty }
        // 并发：冷启动一个区要先把整区探一遍，2 路在 190 台的分区要几十秒，
        // 这段时间点台就命中不了记忆、只能全量真拉 —— 用户体感就是「刚进来特别慢」。
        // 裸流是端口快探（不打源站）开 5 路；网关只是问网关（不打流）开 4 路；普通流 3 路。
        let workers = allRaw ? 5 : (allGw ? 4 : 3)
        heatTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            // 新一轮预热的「同主机预算」从零算起
            await Net.HostGate.shared.resetHeat()
            var hits = 0
            await withTaskGroup(of: Int.self) { grp in
                for start in 0..<min(workers, heatable.count) {
                    grp.addTask {
                        var got = 0
                        var i = start
                        while i < heatable.count {
                            if Task.isCancelled { return got }
                            if await self.heatOne(heatable[i]) { got += 1 }
                            // 正在播的时候让出带宽：探活放慢，别跟播放抢
                            let busy = await self.current
                            if busy != nil {
                                try? await Task.sleep(nanoseconds: 800_000_000)
                            }
                            i += workers
                        }
                        return got
                    }
                }
                for await got in grp { hits += got }
            }
            if !Task.isCancelled {
                if cloudOnly > 0 {
                    Diag.shared.add("已提前预热本区 \(heatable.count) 台 · 命中 \(hits) 台 · 另有 \(cloudOnly) 部云盘直连（点开现取，不预热）")
                } else {
                    Diag.shared.add("已提前预热本区 \(heatable.count) 台 · 命中 \(hits) 台")
                }
            }
        }
    }

    /// 探一台：先看本机记过没，再按候选顺序最多试几条（裸流的端口快探很便宜，多试几条）
    private func heatOne(_ ch: ChannelDTO) async -> Bool {
        guard Fast.shared.verified(ch.id) == nil else { return true }

        // 同一个面板 / 同一台源站，一轮预热最多探 2 台。
        //
        // 2026-12-24 夜实测：台湾成人 7 台全挂在 15.204.105.50 这一个面板上，
        // 原来 3 路并发 × 每台 3 条候选 = 十几秒里打它二十来次，面板直接 403，
        // 而且一封就是**好几分钟**（停手 100 秒仍 403、停手 6 分钟还是 403）。
        // 用户看到的「台湾成人整区全黑、过好久才好」就是这么来的。
        // 现在一轮只探 2 台，其余交给「点开时现探」——用户看哪台才打哪台。
        //
        // 只对「面板型主机」收紧（同一台机器上既给 .ts 裸流又给 .m3u8 的那种，
        // 台湾成人那 7 台就是）：这类面板按「分钟内的请求数」限流，一过阈值就 403 好几分钟。
        // 台湾区那 40 台挂在 50.7.38.210 上、全是 m3u8，实测一轮全探 38 台命中也不封
        // —— 那批不能砍，砍了进区就不再是「点开就有画面」。
        let urls = ch.sources.compactMap { $0.url }
        let mixedRaw = urls.contains { Net.isRaw($0) } && urls.contains { !Net.isRaw($0) }
        if mixedRaw, let first = urls.first {
            let hk = Net.hostKey(first)
            if await Net.HostGate.shared.penalized(hk) { return false }
            let slot = await Net.HostGate.shared.takeHeatSlot(hk, limit: 2)
            if !slot { return false }
        }

        // 同一台机器此刻正在播，就别去抢它的连接配额。
        // 成人区那两台直连源站一台挂 7 个台，面板只给 1~2 路 ——
        // 预热探同一台的时候中继去拉清单，就是 502 / 分片被掐（2026-12-23 日志实测）。
        if let cur = current,
           let playing = cur.sources.compactMap({ $0.url }).first,
           let mine = ch.sources.compactMap({ $0.url }).first,
           Net.hostKey(playing) == Net.hostKey(mine) {
            return false
        }

        // 网关台（成人线 11|N、台湾线 3|N）：预热的正确做法是「提前把网关解析好」，
        // 不是拿那个动态入口去做 HTTP 探活 —— 入口回的是 302，一探就是「明确死」，
        // 整台进黑名单，起播时候选被过滤空 →「没有可用地址」。
        if let gw = ch.gw, !gw.isEmpty {
            // YouTube 那 38 台走的是另一条路：进区时 warmYouTube() 一次批量签完全部直链。
            // 这里再逐台问一遍等于 38 次重复请求（每台最多等 6 秒），进区就卡成一片。
            // 缓存里有就算预热好，没有就交给批量预签，不在这里等。
            if GwResolver.isYouTube(gw) {
                return GwResolver.shared.cached(gw) != nil
            }
            if GwResolver.shared.cached(gw) != nil { return true }
            if let u = await GwResolver.shared.resolveWithin(gw, seconds: 6.0) {
                Diag.shared.add("预热解析 \(ch.name) · \(u)")
                return true
            }
            return false
        }

        let list = await candidates(ch, cloudFetch: false)
        // YouTube 那批：家里到 googlevideo 物理不通，直连探活必然超时。
        // 探它只会白等（进区一次 12 台 × 4 秒，主线程被挤到卡 10 秒），
        // 真正能不能播由起播时走隧道现拉决定，这里直接不探。
        if !list.isEmpty, list.allSatisfy({ Tunnel.isForced($0) }) { return false }
        // **115 云盘一律不探活。** 探活那条请求不带登录态，115 必回 403，
        // 后果是记成「源站在限流」并熔断 600 秒 —— 真机 102 日志开头那两条
        // `源站在限流（403）· cdnfhnfile.115.com / 115.com` 就是预热自己打出来的，
        // 后面点开时撞上的 403 也有它一份。115 能不能播由点开时现取决定，这里跳过。
        if !list.isEmpty, list.allSatisfy({ C115.isCloudHost($0) }) { return false }
        let cap = list.contains { Net.isRaw($0) } ? 4 : 3
        var n = 0
        for u in list {
            if n >= cap { break }
            if C115.isCloudHost(u) { continue }
            n += 1
            if Fast.shared.isBad(u) { continue }
            // 25 秒太长：一台主机被占住时整个预热就排在这儿干等，日志也跟着停住
            // （94 版真机日志 08:30:54 → 08:32:01 整 66 秒没有任何输出）。
            // 探不到就跳过，交给点开时现探 —— 用户点哪台才真打哪台，代价小得多。
            Diag.shared.mark("预热 \(ch.name)")
            switch await Net.judge(u, gateWait: 8.0) {
            case .alive:
                Fast.shared.remember(ch.id, u)
                Diag.shared.add("预热命中 \(ch.name) · \(u)")
                return true
            case .dead:
                // 探活这一下说明不了死（源站抖 / 并发被打回 / 302 落到临死地址），
                // 不写黑名单；起播时交给内核真刀真枪试，真 404 内核会马上报错。
                break
            case .unknown:
                // 只是慢：不拉黑、不记死，留给起播时真刀真枪试
                break
            }
            if Task.isCancelled { return false }
        }
        return false
    }

    // MARK: 收藏

    func toggleFav(_ ch: ChannelDTO) {
        if favorites.contains(ch.id) { favorites.remove(ch.id) } else { favorites.insert(ch.id) }
        Prefs.favorites = favorites
    }

    // MARK: 播放

    /// 列表里某一行露出来了：磁力片就把它排进预热（「滚到哪预热哪」）。
    /// 只对磁力区生效；预热队列自己限流（最多 8 个待预热、一次跑 2 路），
    /// 滚得再快也只是把最后露出来的几部排上，不会把机器和网压垮。
    func sawRow(_ ch: ChannelDTO) {
        guard let u = ch.sources.compactMap({ $0.url }).first(where: { $0.hasPrefix("vmg:") }),
              u.count >= 44 else { return }
        let ih = String(u.dropFirst(4).prefix(40)).lowercased()
        guard ih.count == 40 else { return }
        MagnetEngine.shared.prefetch([ih])
    }

    /// 把这部片交给系统浏览器（1.10.102 / 153）
    ///
    /// 为什么不在 App 里开一个内嵌网页：Safari 的指纹、cookie、挑战流程是站方认的那一套，
    /// WKWebView 再像也有差异；而且内嵌网页会挡住 App 自己的手势、也容易被系统挂起。
    /// 用户要的是「点了能看」，用他系统里最正常的那个播放器最省事。
    ///
    /// 地址沿用原来网页内嵌那套拼法（`hosts[0]/cn/<slug>`），域名仍是用户指定的 missav.live。
    private func openExternally(ch: ChannelDTO, slug: String) {
        // 正在播的先收掉：跳去看浏览器了，后台还挂一条流只是白耗流量和电
        playTask?.cancel(); playTask = nil
        heatTask?.cancel(); heatTask = nil
        stopMagnetWatch()
        stopWebPlay()
        engine.stop()
        sourceIndex = 0
        sourceCount = 0

        let raw = "\(MavResolve.hosts[0])/cn/\(slug)"
        guard let page = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let u = URL(string: page) else {
            status = "\(ch.name)：这部片的页面地址不合法，打不开"
            return
        }
        status = "已在系统浏览器打开 · \(ch.name)"
        externalTip = "\(ch.name) · 用系统浏览器打开（关掉浏览器回到这里接着翻）"
        externalTipSeq += 1
        let seq = externalTipSeq
        Diag.shared.add("\(ch.name)：交给系统浏览器 · \(page)")
        #if canImport(UIKit)
        UIApplication.shared.open(u, options: [:]) { ok in
            if !ok {
                Task { @MainActor in
                    self.status = "\(ch.name)：系统没能打开浏览器"
                    Diag.shared.add("\(ch.name)：系统没能打开浏览器 · \(page)")
                }
            }
        }
        #endif
        // 提示自己消失，不用用户手动关
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            if self.externalTipSeq == seq { self.externalTip = nil }
        }
    }

    func play(_ ch: ChannelDTO) {
        // 第一行就记：这条日志在，说明点击真的进来了；不在，就是界面被卡住了没收到点击
        Diag.shared.add("点开 \(ch.name)")
        Diag.shared.mark("起播 \(ch.name)")
        noteWatched(ch)

        // **本地影片（1.10.123 / 174）**
        //
        // 用户自己的 3.8GB 4K 原档从「文件」导进来的：直接播本机文件，
        // 不探活、不连源站、不经中继、不算任何线路，也没网照样看。
        // 这条分支必须走在这儿 —— 下面的磁力/网关/隧道全是为线上片源准备的，
        // 一条本机路径混进去只会被那些逻辑当成「源不通」。
        if LocalVault.shared.has(ch.id) {
            heatTask?.cancel()
            heatTask = nil
            stopMagnetWatch()
            MagnetEngine.shared.stopAll()
            Tunnel.shared.unlockAllEgress()
            switching = false
            gwDropped = false
            retryRound = 0
            skipSources = 0
            current = ch
            Prefs.lastChannel = ch.id
            playGen += 1
            let gen = playGen
            playTask?.cancel()
            stopWebPlay()
            playTask = Task { await runLocalVault(ch, gen) }
            return
        }

        // 用户点开了，预热立刻收手：把源站的连接配额整条让给这一条。
        // 成人区那两台源站一台挂 7 个台、只给 1~2 路；预热还在后台探同一台的话，
        // 中继去拉清单就会被挤成 502 / 分片被掐，用户看到的就是「点开黑等一轮」。
        heatTask?.cancel()
        heatTask = nil
        stopMagnetWatch()
        // **磁力片之间切换不再清空缓存（1.10.47「秒切秒播」）**：
        // 以前每切一部就 stopAll()，等于每部都重新连 peer、重新等元数据、重新抢首段，
        // 怎么都快不起来。现在池子最多留 4 部（各只下首段 2MB + 尾索引，占地十几 MB），
        // 切回来还是秒开；切到直播台仍然整体清掉，不会把片子堆在 iPad 上。
        if ch.sources.contains(where: { ($0.url ?? "").hasPrefix("vmg:") }) {
            MagnetEngine.shared.trim(to: 6)
            // **点开一部就顺手预热它后面两部（1.10.47「秒切秒播」）**：
            // 连续看片的场景是「看完一部接着点下一部」，点的就是这两部。
            // 预热点开就是 1~2 秒出画面，不预热又要等元数据。
            let list = visibleChannels
            if let i = list.firstIndex(where: { $0.id == ch.id }) {
                var ihs: [String] = []
                for j in (i + 1)..<min(i + 3, list.count) {
                    if let u = list[j].sources.compactMap({ $0.url }).first(where: { $0.hasPrefix("vmg:") }),
                       u.count >= 44 {
                        ihs.append(String(u.dropFirst(4).prefix(40)).lowercased())
                    }
                }
                if !ihs.isEmpty { MagnetEngine.shared.prefetch(ihs) }
            }
        } else {
            // **132：切到 MissAV 点播片时不再清空预热池。**
            // 132 日志：08:16:56 进磁力区预热了 4 部，08:17:25 点开一部 MissAV 片
            // 立刻「磁力缓存已清（停止/切台）」，刚抢好的首段全没了，切回去又得重来一遍。
            // 预热每部只占首段 1~2MB + 尾索引，留 3 部 ≈ 5MB，不占地方。
            // 切到直播台仍然整体清空（那才是真占空间的场景）。
            let isMissavVod = MavResolve.slug(ch.id) != nil
                || ch.sources.contains {
                    AppConfig.isMissavCDN(URL(string: $0.url ?? "")?.host ?? "")
                }
            if isMissavVod {
                MagnetEngine.shared.trim(to: 3)
            } else {
                MagnetEngine.shared.stopAll()
            }
        }
        current = ch
        Prefs.lastChannel = ch.id
        retryRound = 0
        skipSources = 0
        // 万一进区那一刻批量预签还没回来（或者缓存在别处过期了），这里再补一次，
        // 免得这一下又退回「点开等解析」。单台也可以走同一个批量接口，回的是全表。
        if let gw = ch.gw, GwResolver.isYouTube(gw), GwResolver.shared.cached(gw) == nil {
            // 既然要发一次批量请求，就把这个区缺的都补上（从收藏直接进来时也能一次签全）。
            let want = (currentGroup?.channels ?? [ch])
                .compactMap { $0.gw }
                .filter { GwResolver.isYouTube($0) }
            GwResolver.shared.warm(want.isEmpty ? [gw] : want)
        }
        switching = false
        gwDropped = false
        // 换台 = 上一次「起播成功锁死的出口」作废（1.10.70 / 121），按新这台重新来
        Tunnel.shared.unlockAllEgress()
        playGen += 1
        let gen = playGen
        playTask?.cancel()

        // **网页内嵌播放（1.10.88 / 139）**
        //
        // MissAV 区的片源（c.surrit.com）在 Cloudflare 后面按出口 IP 段拦：
        // 131 拿台湾/香港/日本家宽、美国直连、美国 IEPL、新加坡逐条打过，**全线 403**；
        // 同一批地址从不被当成代理的 IP 取就是 200 真清单。
        // 原生路必须经过中继，而中继出口在人家的黑名单上 —— 换几条线都一样，整区 2400 多部全黑。
        //
        // 所以这个区默认改走「让页面自己播」：清单和分片由 WebKit 以页面自己的身份发出，
        // 走设备 IP 和指纹，站方认得出来，就不拦。开关在设置里可关（关了回原生路）。
        // **1.10.103 / 154：MissAV 一律走 App 内网页播放（用户收回「删掉这个区」）**
        //
        // 原生路（中继带 Referer/UA 取 c.surrit.com 清单）已被证明走不通：
        // 1230 真机日志里直连和节点都是 `HTTP 200 · 1482944 字节 · 无 #EXTM3U · cf-cache-status: HIT`
        // —— CF 回的是挑战页，而且缓存键是 URL，换出口命中同一份东西。
        //
        // 唯一走通过的路是让**页面自己播**：WKWebView 里跑片源页，
        // 清单和分片由 WebKit 以页面自己的身份、带着它跑出来的人机通行 cookie 发出，
        // 走设备 IP 和指纹，站方认得出来（夜匣就是这么播的）。
        // 代价：原生控制条/字幕/下载在这个区用不上 —— 这一层自己补了进度条、暂停、切片。
        // **1.10.104 / 155：MissAV 回到原生内核播放。**
        //
        // 二十多个版本都在「让原生请求去撞 CDN」和「让页面自己播」之间二选一：
        // 前者永远拿到挑战页，后者要牺牲控制条/字幕/下载。第三条路是**借页面身份取清单**：
        // 清单由真浏览器取（页面里 fetch 实测 200 / 60645 字节真清单），
        // 拿到原文后播放仍然交给 mpv —— 控制条、三档铺法、外挂字幕、本机下载全都在。
        // 取票在 run() 开头做（那里能 await，且有状态提示）。
        stopWebPlay()
        // **已下载到本机：直接读沙盒里的文件**（1.10.101 / 152）
        // 不经中继、不连源站、不算任何线路 —— 出门没网也能看。
        if Offline.shared.isDone(ch.id) {
            playTask = Task { await runLocal(ch, gen) }
            return
        }
        playTask = Task { await run(ch, gen) }
    }

    /// 播本机已下载的整片（1.10.101 / 152）
    ///
    /// 走的是同一个内核、同一套画面设置，只是地址换成沙盒里的文件路径
    /// （mpv 的 lavf 直接读 mp4/ts 文件，`PlaylistRelay.wrap` 对非 http 地址原样透传）。
    private func runLocal(_ ch: ChannelDTO, _ gen: Int) async {
        guard let f = Offline.shared.localFile(ch.id) else {
            // 账上有、盘上没了（用户手动删过 / 系统清了沙盒）：抹掉记录，回退联网播
            Offline.shared.forget(ch.id)
            Diag.shared.add("\(ch.name)：显示已下载，但文件不在了 → 清记录、改走网络")
            play(ch)
            return
        }
        engine.setSubtitle(ch.sub ?? BundleStats.subtitle(forChannel: ch.id))
        engine.setChannelID(ch.id)
        engine.setAutoCode(nil)
        sourceIndex = 0
        sourceCount = 1
        switching = false
        status = "本机播放 · 已存 \(Offline.shared.sizeText(ch.id))"
        Diag.shared.add("\(ch.name)：本机已下载，直接播本地文件（不走网、不耗流量）")
        PlaylistRelay.shared.beginSession()
        engine.load(url: f.path)
        let r = await waitFirstFrame(gen, url: f.path, timeout: 8.0, quickProbe: false)
        if gen != playGen { return }
        if !r.got {
            Diag.shared.add("\(ch.name)：本地文件打不开（\(engine.failed)）→ 清记录、改走网络")
            Offline.shared.forget(ch.id)
            play(ch)
            return
        }
        playingURL = f.path
        let st = await monitor(gen)
        if gen != playGen { return }
        if st == .alive { return }
        // 本地文件播到头 / 断了：这不是源站的问题，不重连、不换源
        status = "本机播放 · 播放结束"
        Diag.shared.add("\(ch.name)：本地文件播到结尾")
    }

    /// 播「本地影片」区里导进来的那部（1.10.123 / 174）
    ///
    /// 跟 `runLocal`（下载专区）走同一条内核路，区别只在地址来源：
    /// 这里从 LocalVault 拿 —— 外部文件要拿安全作用域，播放全程不能松手。
    private func runLocalVault(_ ch: ChannelDTO, _ gen: Int) async {
        guard let u = LocalVault.shared.playURL(ch.id) else {
            // 文件被移走 / 删掉 / iCloud 上撤下来了：别装能播
            status = "这部在本机找不到了"
            Diag.shared.add("\(ch.name)：本机影片找不到了（文件被移位或删除）→ 需要重新导入")
            return
        }
        defer { LocalVault.shared.endAccess(ch.id) }

        engine.setSubtitle(nil)
        engine.setChannelID(ch.id)
        engine.setAutoCode(nil)
        sourceIndex = 0
        sourceCount = 1
        switching = false
        let sizeText = LocalVault.shared.entry(ch.id).map { LocalVault.size($0.bytes) } ?? ""
        status = "本机播放 · \(sizeText)"
        Diag.shared.add("\(ch.name)：本机影片，直接播文件（原档、不经转码、不联网）")

        engine.load(url: u.path)
        let r = await waitFirstFrame(gen, url: u.path, timeout: 12.0, quickProbe: false)
        if gen != playGen { return }
        if !r.got {
            status = "这个文件打不开（\(engine.failed)）"
            Diag.shared.add("\(ch.name)：本机文件打不开 · \(engine.failed)")
            return
        }
        playingURL = u.path
        let st = await monitor(gen)
        if gen != playGen { return }
        if st == .alive { return }
        status = "本机播放 · 播放结束"
        Diag.shared.add("\(ch.name)：本机影片播到结尾")
    }

    /// 进网页内嵌播放：引擎先收声/收画，页面接管
    private func startWebPlay(ch: ChannelDTO, slug: String) {
        engine.stop()
        stopMagnetWatch()
        playingURL = ""
        sourceIndex = 0
        sourceCount = 1
        webMode = true
        webBox.hostIndex = 0
        // **140：域名不再写死 .ws，用 `MavResolve.hosts` 的首选（用户指定 missav.live）。**
        // 写死过一次的教训：站方换域名时，这里不动就等于整区开不出页面。
        webBox.pageURL = "\(MavResolve.hosts[0])/cn/\(slug)"
        webBox.pageToken += 1
        webBox.reset()
        webBox.status = "网页内嵌播放 · 正在打开片源页"
        status = "网页内嵌播放 · 这条 CDN 按出口 IP 拦，改由页面自己播"
        Diag.shared.add("\(ch.name)：走网页内嵌播放 · \(webBox.pageURL)")
    }

    /// 离开网页内嵌播放（页面停掉，别让它在后台继续拉流）
    func stopWebPlay() {
        guard webMode else { return }
        webMode = false
        webBox.teardown()
    }

    /// 网页 ⇄ 原生 切换（控制条那个地球按钮）
    ///
    /// **140：按钮已经撤掉，这里没有入口了。** 用户明确不要网页播放。
    /// 函数留着是为了将来万一要回去时不至于连入口都找不到（`Prefs.mavWeb` 现在恒 false）。
    func toggleWebMode() {
        guard let ch = current else { return }
        guard MavResolve.slug(ch.id) != nil else {
            status = "这台不是 MissAV 片 · 没有网页播放模式"
            return
        }
        Prefs.mavWeb.toggle()
        Diag.shared.add("MissAV 播放方式切成 \(Prefs.mavWeb ? "网页内嵌" : "原生")")
        play(ch)
    }

    /// 换源：不换台，只切到本台的下一路源（用户按了就立刻换，不合口味再按）
    ///
    /// 走的是「这台清单自己的源顺序」，不是起播队列的下标 —— 队列每次都按探活/测速重排，
    /// 拿它当游标就会一直在前两条之间打转（用户反馈的「一点换源永远是第 1、2 条反复走」）。
    func switchSource() {
        guard let ch = current else { return }
        let order = Self.canonicalOrder(ch)
        // YouTube 台在清单里只剩那条会过期的直链，过滤掉之后次序只剩一个解析入口。
        // 这时「换源」对用户意味着「这条直链不行，给我换一条」—— 那就强制重签一次。
        // 以前这里直接回「只有一条线路，换不了」，等于把一条能自救的路堵死了。
        if order.count <= 1, let gw = ch.gw, GwResolver.isYouTube(gw) {
            GwResolver.shared.drop(gw)
            status = "换源中…（重新签直链）"
            playGen += 1
            let gen = playGen
            playTask?.cancel()
            playTask = Task { await run(ch, gen) }
            return
        }
        guard order.count > 1 else {
            status = "这台只有一条线路，换不了"
            return
        }
        // 从「正在播的这条」在清单里的位置往后走一格
        let cur = order.firstIndex(of: playingURL) ?? order.firstIndex(of: engine.currentURL) ?? -1
        srcCursor[ch.id] = (cur + 1) % order.count
        switching = true
        playGen += 1
        let gen = playGen
        playTask?.cancel()
        status = "换源中…"
        playTask = Task { await run(ch, gen) }
    }

    /// 磁力片播放中：每 3 秒把真实速率写进状态栏。
    /// 以前只有「正在连接 4K 片源…」一句话，卡不卡、几个人做种全靠猜；
    /// 现在 131 KB/s / 需要 2500 KB/s 就摆在播放器顶上，够不够一眼看清。
    private func startMagnetWatch(_ ih: String) {
        stopMagnetWatch()
        magnetWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { return }
                guard let self = self else { return }
                // 只在确实在播这条磁力流时改状态栏，别把「报错/换源」这类提示冲掉
                guard self.playingURL.contains("/bt/"), self.playingURL.contains(ih.prefix(8)) else { continue }
                let kb = MagnetEngine.shared.speedKBps(ih)
                let seeds = MagnetEngine.shared.seedsCount(ih)
                let peers = MagnetEngine.shared.peersCount(ih)
                let need = MagnetEngine.shared.needKBps(ih)
                var line = "磁力 \(MagnetEngine.shared.speedText(ih)) · 连接 \(peers) 人/做种 \(seeds) · 需要 ≈\(need) KB/s"
                if kb < need / 3 {
                    line += " · 速度不够，会缓冲"
                }
                self.status = line
            }
        }
    }

    private func stopMagnetWatch() {
        magnetWatch?.cancel()
        magnetWatch = nil
    }

    func stop() {
        stopMagnetWatch()
        stopWebPlay()
        // 停止播放就把磁力缓存清掉：用户要的是「不看的立刻腾空间」，
        // 不能等他切台或重开 App 才删（4K 一部几 GB，iPad 装不下）。
        MagnetEngine.shared.stopAll()
        playGen += 1
        playTask?.cancel()
        engine.stop()
        status = "已停止"
    }

    func step(_ delta: Int) {
        let list = visibleChannels
        guard !list.isEmpty else { return }
        let idx = current.flatMap { c in list.firstIndex(where: { $0.id == c.id }) } ?? -1
        var next = idx + delta
        if next < 0 { next = list.count - 1 }
        if next >= list.count { next = 0 }
        play(list[next])
    }

    /// YouTube 直播「卡住 / 断流」后的重签续播（1.10.103 / 154）
    ///
    /// 为什么单给 YouTube 开这个口子：
    /// 别的台卡了还有「下一条源」可换；YouTube 台只有一条 —— 而且那一条是
    /// **6 小时有效的固定签名地址**，分片 host 变了、签名快到期了，都不会自己好。
    /// 以前卡住时上层直接 return「留在当前这条继续播」，用户就是对着定住的画面干等。
    ///
    /// 重签后 mpv 从直播边缘重新起播（hls-live-edge=2），代价是画面往回跳十来秒，
    /// 比卡死强得多。
    ///
    /// - Returns: `true` = 已经处理完（调回来的成功、或这一代播放已作废），调用方直接 return；
    ///            `false` = 没救回来，调用方按原有逻辑继续（换源 / 提示）。
    private func resignYouTube(_ ch: ChannelDTO, gen: Int, round: Int) async -> Bool {
        guard let gw = ch.gw, GwResolver.isYouTube(gw) else { return false }
        // **172：先把钉死的出口松开。**
        // 日志里三次「重签」拿回来的都是同一条地址、同一个美国-Basic-01，
        // 那个节点对 rr5---sn-ajab55-5c 一片都没给过字节。只换地址不换出口 = 原地打转。
        Tunnel.shared.dropEgressPin(reason: "\(ch.name) 重签第 \(round) 次")
        GwResolver.shared.drop(gw)
        status = "卡住了 · 正在重连直播（\(round)/3）"
        guard let fresh = await GwResolver.shared.resolvePlayable(gw, seconds: 6) else {
            Diag.shared.add("\(ch.name)：重签没拿到地址（解析库这会儿没给）")
            return false
        }
        guard gen == playGen else { return true }
        Fast.shared.clearBads(for: ch.id)
        PlaylistRelay.shared.dropRawPipes(reason: "重签 \(ch.name)")
        PlaylistRelay.shared.beginSession()
        engine.load(url: fresh)
        let w = await waitFirstFrame(gen, url: fresh, timeout: 9.0, quickProbe: true)
        guard gen == playGen else { return true }
        guard w.got else {
            Diag.shared.add("\(ch.name)：重签后没出画面（\(engine.failed)）")
            return false
        }
        Fast.shared.remember(ch.id, fresh)
        playingURL = fresh
        lockStreamEgress(fresh)
        status = "播放中 · 已重连直播"
        Diag.shared.add("\(ch.name)：重签后重新出画面 ✔（第 \(round)/3 次）")
        let st = await monitor(gen)
        guard gen == playGen else { return true }
        if st == .alive { return true }
        Diag.shared.add("\(ch.name)：重签后仍在顿挫")
        return false
    }

    private func run(_ ch: ChannelDTO, _ gen: Int) async {
        // **MissAV：原生直连优先，取票只作兜底（1.10.108 / 158）。**
        //
        // 157 真机日志把顺序错误照得很清楚：
        // ```
        // 16:00:04  MissAV 片源预检通过 · 直连 · HTTP 200 · 58695 字节 · 含 #EXTM3U
        // 16:00:18  点开 DLDSS 590 → 取票（开真浏览器）
        // 16:01:27  取票失败 · 页面里没有可取用的清单 → 不起播
        // ```
        // 也就是说：**原生直连这一分钟是通的、拿到的是真清单**，但点开时铁定去开浏览器取票，
        // 取票这条路一卡就是 69 秒，最后还不播。手里有能用的地址却不用，这是自家逻辑卡死的。
        //
        // 现在：点开先用原生直连把片单里那几条过一遍（带 Referer + 浏览器 UA + 已收凭据，
        // 跟预检同一套头），验通就直接起播；**只有真不通才去取票**。
        // 探测放后台线程：候选 ×5 秒超时若在主线程跑，就是日志里「主线程卡住 3.6 秒」那种卡顿。
        var ch = ch
        if let slug = MavResolve.slug(ch.id) {
            var direct: String?
            // 本机刚验过的那条先用（点开秒开，不用再探 5 秒）
            if MavTicketStore.shared.get(slug: slug) == nil,
               let v = Fast.shared.verified(ch.id), !Fast.shared.isBad(v),
               AppConfig.isMissavCDN(URL(string: v)?.host) || v.contains("surrit") {
                direct = v
                Diag.shared.add("\(ch.name)：用本机验过的清单直接起播 · \(MavResolve.short(v))")
            }
            if direct == nil, MavTicketStore.shared.get(slug: slug) == nil {
                let cands = ch.sources.compactMap { $0.url }.filter { u in
                    guard let h = URL(string: u)?.host else { return false }
                    return AppConfig.isMissavCDN(h) || u.contains("surrit")
                }
                if !cands.isEmpty {
                    status = "正在取片源清单…"
                    let probe = cands
                    direct = await Task.detached(priority: .userInitiated) { () -> String? in
                        for u in probe.prefix(3) {
                            // 快速筛：明显被挡 / 撤片的地址直接跳过，省得一条条去实取
                            let kind = await MavResolve.probeKind(u, timeout: 4)
                            guard kind == "ok" else { continue }
                            // **162：判 ok 还不算数，必须用中继自己那一套再确认一次。**
                            // 161 真机日志 22:30:22 判「直连可用」→ 22:30:27 中继取同一条地址
                            // 拿到 127088 字节拦截页 → 照直连起播 → 19 秒没画面 → 白等一轮。
                            // 预筛和起播不是同一个身份，预筛过了不代表这条路真能取到清单。
                            if let uu = URL(string: u), PlaylistRelay.shared.mavPlaylistUsable(uu) { return u }
                        }
                        return nil
                    }.value
                }
            }
            if let d = direct {
                Diag.shared.add("\(ch.name)：MissAV 直连可用 → 直接用（不开浏览器取票）· \(MavResolve.short(d))")
                ch.sources.removeAll { ($0.url ?? "") == d }
                ch.sources.insert(SrcDTO(url: d, label: "直连清单", verified: true), at: 0)
                if let v = Fast.shared.verified(ch.id), v != d { Fast.shared.forget(ch.id) }
                Fast.shared.clearBads(for: ch.id)
                Fast.shared.remember(ch.id, d)
                // **165：直连起播的同时，后台把「页面身份」也备好。**
                // 分片一跳最容易在起播后被按指纹挡；等它挡了再去开页面（几秒到十几秒）
                // 内核早就判死换线了。这里提前备着，挡下来的第一片就能立刻由页面代取。
                MavTicketStore.shared.noteSlug(slug, forUpstream: d)
                Task { @MainActor in
                    _ = await MavTicket.shared.ensure(slug: slug)
                }
            } else if MavTicketStore.shared.get(slug: slug) == nil {
                status = "正在准备片源（借浏览器身份取清单，第一次几秒）…"
                Diag.shared.add("\(ch.name)：MissAV 直连和缓存都没通 → 取票 · \(slug)")
            }
            // 有直连就不取票；直连失败才走下面这条兜底。
            if direct == nil {
                if let t = await MavTicket.shared.ensure(slug: slug) {
                    // 票的清单地址排第一：源站换过 uuid 的时候，片单里那条老地址已经不是这一部了，
                    // 而票里的这条一定是刚才页面真在用的那条。
                    if !ch.sources.contains(where: { MavTicketStore.uuid($0.url ?? "") == MavTicketStore.uuid(t.listURL) }) {
                        ch.sources.insert(SrcDTO(url: t.listURL, label: "票据清单", verified: true), at: 0)
                    }
                    // 片单里那条老地址（旧 uuid）如果曾经验通过，会排在候选第一位把票顶掉 ——
                    // 源站换 uuid 之后它就是死链了，这里连同「验过」的记录一起清掉。
                    if let v = Fast.shared.verified(ch.id),
                       MavTicketStore.uuid(v) != MavTicketStore.uuid(t.listURL) {
                        Fast.shared.forget(ch.id)
                    }
                    Fast.shared.clearBads(for: ch.id)
                    Diag.shared.add("\(ch.name)：票就绪 · 清单 \(t.text.count) 字节 → 原生内核起播")
                } else {
                    // 165：把「卡在哪一层」直接写在状态栏上，不再一律「播不了」。
                    // 人机校验没过去 / 页面没打开 / 网络不通 —— 这三种处理方式完全不同。
                    let why = MavTicket.shared.lastWhy
                    status = "这部没取到片源：\(why) · 再点一次会重走一遍"
                    Diag.shared.add("\(ch.name)：直连和取票都没通（\(why)）→ 不起播（不让你对着黑屏等）")
                    return
                }
            }
        }
        // **MissAV：点开前先确认清单还活着（131）。**
        // 不先确认的话，片源地址一失效就要白等两条候选 ×（直连 + 节点）的各轮超时，
        // 几十秒后才轮到「重新解析」；先花一次一秒级的确认，不活就直接去抓新地址。
        // **155：有票就不再问这一下** —— 票就是刚取的，比任何预检都新。
        if MavResolve.slug(ch.id) != nil, MavTicketStore.shared.get(slug: MavResolve.slug(ch.id) ?? "") == nil,
           await mavNeedsResolve(ch) {
            if await resolveMavAndReplay(ch, gen) { return }
            if gen != playGen { return }
        }
        // 这一部的包内中文字幕先交给内核层（点开就有，不用等下载）。
        // 清单写了 sub 就用它；没写（线上清单还是旧的）就按 id 在包内找同名文件。
        engine.setSubtitle(ch.sub ?? BundleStats.subtitle(forChannel: ch.id))
        // 外挂字幕按片记住，靠这个 id 取
        engine.setChannelID(ch.id)
        // 在线字幕自动加载：番号优先从片名认（`ssis-992 4K60fps` / `PRED-895 …`），认不出再看 id
        // **1.10.70 / 121：只给点播片搜**。直播台的 id（ad_88 / tw_cti / yt_tvbs）也会
        // 匹配到「字母+数字」的番号样式，120 日志里点十几台直播台就白打了十几枪字幕站，
        // 那站按 IP 记罚，封一次一天 —— 真要点播片时反倒搜不了。
        engine.setAutoCode(ch.isVod
                           ? (SubtitleKit.guessCode(ch.name) ?? SubtitleKit.guessCode(ch.id))
                           : nil)
        var urls: [String] = []
        var seen = Set<String>()
        // 清单里标了 slow 的源（8K 超高清实测首帧 14 秒）：单独给长预算，
        // 否则统一 4 秒会把它判超时——明明有流却提示不通
        var slowSet = Set<String>()
        for s in ch.sources where s.slow == true { if let u = s.url { slowSet.insert(u) } }
        // 「从没实测过」的源：本平台出口测不到就填进来的（成人区那批台湾 Hinet 备线）。
        // 它们不能像实测源一样直接开——不通时要让用户对着黑屏等满一整个首帧预算。
        var probeSet = Set<String>()
        for s in ch.sources where s.probe == true || (s.verified == false) { if let u = s.url { probeSet.insert(u) } }
        // 因「顿挫」自动换源的次数：每次点开这台最多换 1 次。
        // 换太勤会更糟 —— 每次换源都要重新连、重新等首帧，用户体感是「更卡」，
        // 而且这批烂源本来就一个比一个烂（辽宁四台实测丢包 9%~31%），换来换去只是白折腾。
        var choppySwaps = 0
        // **YouTube 直播的「卡住重签」次数（1.10.103 / 154）**
        //
        // YouTube 台跟别的台不是一回事：它只有一条源，而这条是「6 小时有效的固定签名地址」。
        // 播着播着卡住，不会像别的台那样「换下一条」就好了 —— 没有下一条。
        // 以前 choppy 分支走的是「全部线路都顿挫，留在当前这条继续播」，等于让用户对着卡住的画面等，
        // 等不来任何东西。日志里那句「90% 播一播就卡」大半是这么来的。
        // 现在：丢掉旧地址、现签一条、把画面重新推到直播边缘（最多 3 次）。
        var ytResigns = 0
        // **231：换源换到全灭 → 退回刚才真出过画面的那条。**
        //
        // 1.10.137 日志（辽宁都市）就是这么黑的：
        //   组播那条出画面播了 46 秒（画面是好的，只在丢包那几秒糊一块）→ 被判花屏换掉
        //   → 第 2 条 hywy.top 拉到 52MB 就断 → 第 3 条 bfgd 分片 502 → 「所有候选都不通」。
        // 用户从「偶尔糊一块」直接被推到全黑，而这个台当时只有第一条是活的。
        // 现在：谁真出过画面就记在这里，换一圈全灭回来先播它（只回退一次，不会打转）。
        var qualityFallback: String? = nil
        var fallbackUsed = false

        // 本机验证过能播的那条先上：重开 App、从收藏进、左右换台都一样，点开就有画面
        if let v = Fast.shared.verified(ch.id), !Fast.shared.isBad(v) {
            urls.append(v)
            seen.insert(v)
            status = "已命中验证过的线路 · 连接中"
        } else {
            status = "正在找线路…"
        }

        let rest = await candidates(ch)
        for u in rest where !seen.contains(u) {
            seen.insert(u)
            urls.append(u)
        }

        // **gw 源这轮没解析出来，不要说成「清单里没有源」（1.10.108 / 158）。**
        // 157 日志里东森新闻第二次点开就是这样：
        // ```
        // 15:59:20  解析不通 · yt_ebc · zakatv-yt-probe-x7k2.web.zaka.live
        // 15:59:25  东森新闻：清单里没有源，直接提示（不空转、不重试）
        // ```
        // 这台清单里本来只有 `gw: yt_ebc` 一条（地址是每次现解析出来的），
        // 解析服务这一刻没回，就被盖成「清单坏了」。而且第一次失败时隧道刚拉黑了一个节点，
        // 这时再解析一次多半就落在别的节点上了 —— 原来一次都不再问。
        if urls.isEmpty, let gw = ch.gw, !GwResolver.isYouTube(gw) {
            Diag.shared.add("\(ch.name)：这轮解析没取到地址（\(gw)）· 换节点再解析一次")
            if let u = await GwResolver.shared.resolvePlayable(gw, seconds: 6), !seen.contains(u) {
                urls.append(u)
                seen.insert(u)
                Diag.shared.add("\(ch.name)：重解析拿到了 · \(u.prefix(48))")
            }
        }

        guard !urls.isEmpty else {
            // 清单里本来就没源（台湾那批付费台、央视几个付费频道）：
            // 以前这里会「刷新一次 → 再排 12 秒/24 秒两轮重试」，用户盯黑屏等半分钟还是黑的。
            // 现在立刻说清楚，让他去点别的台，不空转。
            let isMagnet = ch.sources.contains { ($0.url ?? "").hasPrefix("vmg:") }
            if isMagnet {
                // 磁力片走的是「本机起任务」这条路，失败了会写成「连不上做种的人」，
                // 不能盖成「清单里没有源」（那会让用户以为清单坏了），也不用去刷清单。
                Diag.shared.add("\(ch.name)：磁力片这轮没连上片源（原因见上面的磁力日志）")
                return
            }
            // **158：分清「清单里本来没源」和「这一轮网络没通」**——
            // 对用户是两件事：前者该换台，后者再点一次就好。
            if let gw = ch.gw {
                status = "这轮没解析到地址（网络没通）· 再点一次试试"
                Diag.shared.add("\(ch.name)：解析两次都没取到地址（\(gw)）· 不是清单里没源，是这轮网络没通")
            } else if ch.sources.contains(where: { ($0.url ?? "").hasPrefix("c115:") }) {
                // 115 台这么说才对：它的地址是带 Cookie 现取的，这一下没给 ≠ 这台没配源
                status = "云盘这会儿没给地址 · 再点一次"
                Diag.shared.add("\(ch.name)：115 云盘这轮没取到地址（不是清单里没源）· 再点一次")
            } else {
                status = "这台暂无可用源 · 换一个台"
                Diag.shared.add("\(ch.name)：清单里真没有源（这台本来就没配），不空转")
            }
            _ = await refreshThenReplay(ch, gen)
            return
        }
        // 起播前把候选**整批并发**探一遍（最多 9 条一起，不串行等）：
        //  · 探活明确不通的，本轮直接不进起播队列 —— 以前每条要白等满一整个首帧预算
        //    （HLS 4 秒），台湾/成人那批死源 5 条候选就是 20 秒黑屏，这就是「点开等特别长」的全部来源
        //  · 这一刻有数据的排最前（厚清单优先，薄清单排后）
        //  · 「慢/不确定」的排中间，照旧交给内核真刀真枪试 —— 探活从不下生死结论
        var deadNow = Set<String>()
        // 本机验证过能播的台：不再预探。
        // 以前这里不管三七二十一先并发探 9 条、最多等 2 秒 —— 用户最常点的几个台
        // 每次都要白等这两秒才起播。已验证的台直接开，省掉整轮。
        // 其余台也只探前 6 条、1.2 秒封顶（探活只用来提前排除明确不通的，不下生死结论）。
        let hasVerified = Fast.shared.verified(ch.id) != nil
        // YouTube 台整轮探活跳过 —— 这不是「优化」，是实测出来的白等：
        // 家宽到 googlevideo 直连必超时（必须走节点），探活 100% 回「无结论」；
        // 解析接口那条又只回 JSON。真机日志里 12 台每台都卡在
        // 「探 3 条 → 0 条有数据 / 3 条慢待试」白等 1.6~2.7 秒才起播。
        // 直接交给内核 + 隧道，点开就出画面。
        let isYTChannel = ch.gw.map { GwResolver.isYouTube($0) } ?? false
        // 单条源也要扫一遍。以前单源且没标「待测」就跳过这轮、直接交给内核 ——
        // 而点播池（播十秒就停那批）恰恰多是单源台，于是每次都完美绕过检查，
        // 用户看到的就是「点开播十秒定住」。扫描代价只有几百毫秒，比让他等十秒划算。
        if !hasVerified && !isYTChannel {
            // **同一台主机最多只探 2 条**：台湾/成人那些源大半挂同一块面板，
            // 而面板本身限连接数（实测只给 1~2 路）。以前一次性并发探 6 条 +
            // 再并发测速 4 条 = 同一块面板瞬间吃十个连接，直接被回 403，
            // 整区点开全黑 —— 用户看到的「台湾区一个都播不了」有一半是这个。
            // 标了「备源」的源不参加这一轮重排 —— 它是清单里**刻意排在后面**的。
            // 台湾成人那 7 台就是：裸流是首选，同面板的 m3u8 是「裸流断了才走」的备源。
            // 拿备源去和首选抢第一位，播三十几秒必撞面板 403 —— 这正是「播一播就卡」的起点。
            var labelOf: [String: String] = [:]
            for s in ch.sources {
                if let u = s.url { labelOf[u] = s.label ?? "" }
            }
            var head: [String] = []
            var perHost: [String: Int] = [:]
            for u in urls.prefix(12) {
                if (labelOf[u] ?? "").contains("备源") { continue }
                // 磁力片是本机自己出的流：探活会白占一条连接、还要等内核去取 piece，
                // 反而拖慢起播 —— 直接交给内核边下边播。
                if u.contains("/bt/") { continue }
                // **115 云盘一律不探活（2026-12-26 真机日志 21:25:05）。**
                // 115 的 master / 原档都是「没 Cookie 必 403」：探活本身不带登录态，
                // 打过去 100% 拿 403，既拿不到任何结论（两条都进「慢待试」白排一轮），
                // 还会把 115.com / cdnfhnfile.115.com 塞进 HostGate 的惩罚名单 ——
                // 日志里那两行「源站在限流（403）· 115.com · 暂停探测」就是它，
                // 而紧接着中继去取 master 就空手回来了。
                // 115 这条链路该验的是「带 Cookie 能不能取到档位」，不是这一层。
                if C115.isCloudHost(u) { continue }
                // **MissAV 片源（c.surrit.com / d.surrit.com）同样不探活 —— 1.10.66 / 117。**
                //
                // 真机 116 日志 21:12:42：刚点开 PRED-895 就是
                // 「源站在限流（403）· c.surrit.com · 暂停探测」+「探 2 条 → 0 条有数据」
                // → 两条候选全被排到「慢待试」，接着 1080p 5 秒超时、720p 15 秒超时，全灭。
                //
                // 原因和 115 一样：这台 CDN 只认 `Referer: missav.ws/` + 浏览器 UA，
                // 探活发的是 `ZakaTV-iPad/1.0`、一个 Referer 都没有 → **必然 403**。
                // 探活拿不到任何结论，却把 c.surrit.com 塞进 HostGate 惩罚名单，
                // 随后中继真去取清单/分片也被拖住 —— 等于自己把能播的线掐了。
                if AppConfig.isMissavCDN(URL(string: u)?.host ?? "") { continue }
                let h = URL(string: u)?.host ?? u
                if perHost[h, default: 0] >= 2 { continue }
                perHost[h, default: 0] += 1
                head.append(u)
                if head.count >= 6 { break }
            }
            let scans = await withTaskGroup(of: (Int, HeadProbe.Scan).self) { grp -> [(Int, HeadProbe.Scan)] in
                for (i, u) in head.enumerated() {
                    grp.addTask {
                        // 裸流（/rtp/ 组播转单播、Xtream 面板 .ts）不走 HTTP 探活：
                        // 那等于真去拉一段 TS（几十 KB 起步，白白占带宽），
                        // 端口快探 0.2 秒就有结论，判断效果一样。
                        if Net.isRaw(u) {
                            // 2026-12-25：这块面板（台湾成人 7 台挂同一个 host）只给 1~2 路连接，
                            // 而裸流的端口快探结论在本轮里本来就只算「不确定」（见下面那段），
                            // 排不进「有数据」那一档 —— 也就是说探它**一点用没有，只白占一路连接**，
                            // 日志里 7 台各白等 0.8 秒、还把这个面板敲成 403。
                            // 现在同一个 host 60 秒内只允许探一次，其余直接按「不确定」放行。
                            let hk = Net.hostKey(u)
                            let muted = await Net.HostGate.shared.probeMuted(hk)
                            let fresh = muted ? false : await Net.HostGate.shared.takePreProbe(hk)
                            if muted || !fresh {
                                return (i, HeadProbe.Scan(verdict: .unknown, segments: nil))
                            }
                            let v = await Net.judge(u, httpTimeout: 1.0, gateWait: 0.2)
                            // 端口通但没真拉到数据：按「不确定」算，顺手喂给熔断计数器
                            if v == .alive { await Net.HostGate.shared.noteVerdict(hk, .unknown) }
                            // 裸流这条只做了「端口通」快探，**没真拉到数据**。
                            // 以前它和「清单真拉到片」一样算「有数据」，于是欧美那几个台的起播
                            // 永远落到 kstv 裸流上（2k 的 HLS 清单 1.2 秒探不完就被判「慢」）：
                            // 日志里 HUSTLER 起播第 4/4 条、Passion 第 6/6 条，全是 kstv。
                            // 而 kstv 每条连接只给约 10MB 就断 → 重连 → 音画失步/花屏。
                            // 现在端口通只算「不确定」，真拉到清单的 HLS 排它前面；裸流靠清单顺序。
                            return (i, HeadProbe.Scan(verdict: v == .alive ? .unknown : v, segments: nil))
                        }
                        return (i, await HeadProbe.shared.scan(u, timeout: 1.2, gateWait: 0.35))
                    }
                }
                var out: [(Int, HeadProbe.Scan)] = []
                for await v in grp { out.append(v) }
                return out
            }
            if gen != playGen { return }
            // 有数据的分两档：清单够厚的先开；只剩 2~3 片的排在有厚源之后。
            // 实测 CCTV-1 那条清单 301 字节 / 3 片，播十秒就整段过期，
            // 内核跳片后时间戳从 9.98 跳到 19.99 → 画面一顿、声音对不上。
            var thick: [Int] = []
            var staleIdx: [Int] = []
            var thinIdx: [Int] = []
            var slow: [Int] = []
            // 点播/已收尾清单：播完清单里那几片就停，接着原地重播同一段。
            // 这类源**一律不进起播队列** —— 让它播的代价是：白等一个首帧预算 + 播十秒卡住 +
            // 再判死换下一条，6 条候选就是两分钟。用户点开看到的全是这个。
            var endedIdx: [Int] = []
            for (i, r) in scans {
                switch r.verdict {
                case .alive:
                    if r.isEnded {
                        endedIdx.append(i)
                        Fast.shared.markThin(head[i], segments: r.segments ?? 0)
                        // 点播清单要当「这条源不能用来直播」记下来：只标薄的话，
                        // 它照样会排队、照样会被 remember 成「已验证线路」，
                        // 下次点这个台就跳过检查直接播 → 又回到播十秒定住。
                        Fast.shared.markBad(ch.id, head[i], kind: "vod")
                    } else if r.isThin {
                        Fast.shared.markThin(head[i], segments: r.segments ?? 0)
                        thinIdx.append(i)
                    } else if r.isStale {
                        // 节点活着、清单也在回，但窗口停在一两分钟前 ——
                        // 播起来就是同一段反复重播（「播一会儿又回到刚才那一画面」）。
                        // 排到厚源之后、薄源之前：别的都能用时不选它。
                        staleIdx.append(i)
                    } else {
                        thick.append(i)
                    }
                case .unknown:
                    // 只是慢（源站首字节几秒那种），留给内核真拉，不拉黑也不跳过
                    slow.append(i)
                case .dead:
                    // 明确不通：连不上 / 非 2xx / 回 HTML。本轮不 load，省掉一整个首帧预算
                    deadNow.insert(head[i])
                }
            }
            // 同一档里按「这一刻真能拉多快」排：
            // 联通/移动的 CDN 常有高码率、低码率两条都连得上，差一条就是几倍速度。
            // 只看连不连得上会挑中一条跑不动的 1080p —— 播起来就是缓冲、卡一下、倒回同一段。
            // 只量前 4 条厚的，每条最多 1.2 秒、120KB，几条并行，总体还是 1~2 秒。
            // 测速**不挡起播**：先用已经记住的速度排（上次量过就一直是准的），
            // 量新的放到后台跑完存起来，下次点这个台直接就按真实速度挑。
            // 以前这里是 await，等于每次点台先白等 1.2 秒 —— 用户说的「等半天才出画面」有这个成分。
            var rates: [Int: Double] = [:]
            for i in thick {
                if let s = Fast.shared.speedOf(head[i]) { rates[i] = s }
            }
            if thick.count > 1, Prefs.autoBest {
                // 「切台自动跳最优源」打开时：起播前就量一下（最多 0.6 秒，几条并行跑）。
                // 用户要的就是「一点开直接是那台最快的那条」，宁可多等这半秒，
                // 也不要先播一条慢源、卡一下再换 —— 那一段正是「等半天才出画面」。
                // 测速同样按主机去重：同一块面板量两次就是多占一个连接（面板限连接，会回 403）
                var cans: [String] = []
                var speedHost: [String: Int] = [:]
                for i in thick {
                    let u = head[i]
                    let h = URL(string: u)?.host ?? u
                    if speedHost[h, default: 0] >= 1 { continue }
                    speedHost[h, default: 0] += 1
                    cans.append(u)
                    if cans.count >= 4 { break }
                }
                let measured = await withTaskGroup(of: (String, Double?).self) { grp -> [(String, Double?)] in
                    for u in cans {
                        grp.addTask { (u, await HeadProbe.shared.speed(u, cap: 0.6, bytes: 70_000)) }
                    }
                    var out: [(String, Double?)] = []
                    for await v in grp { out.append(v) }
                    return out
                }
                if gen != playGen { return }
                for (u, r) in measured {
                    if let r = r, r > 20 { Fast.shared.rememberSpeed(u, kbps: r) }
                }
                for i in thick {
                    if let s = Fast.shared.speedOf(head[i]) { rates[i] = s }
                }
            } else if thick.count > 1 {
                // 关闭时严格按清单顺序；这里只把速度记到后台，供下次排序参考
                // 测速同样按主机去重：同一块面板量两次就是多占一个连接（面板限连接，会回 403）
                var cans: [String] = []
                var speedHost: [String: Int] = [:]
                for i in thick {
                    let u = head[i]
                    let h = URL(string: u)?.host ?? u
                    if speedHost[h, default: 0] >= 1 { continue }
                    speedHost[h, default: 0] += 1
                    cans.append(u)
                    if cans.count >= 4 { break }
                }
                Task.detached(priority: .utility) {
                    let measured = await withTaskGroup(of: (String, Double?).self) { grp -> [(String, Double?)] in
                        for u in cans {
                            grp.addTask { (u, await HeadProbe.shared.speed(u, cap: 1.0, bytes: 90_000)) }
                        }
                        var out: [(String, Double?)] = []
                        for await v in grp { out.append(v) }
                        return out
                    }
                    await MainActor.run {
                        for (u, r) in measured {
                            if let r = r, r > 20 { Fast.shared.rememberSpeed(u, kbps: r) }
                        }
                    }
                }
            }
            if Prefs.autoBest {
                thick.sort { a, b in
                    let ra = rates[a] ?? 0, rb = rates[b] ?? 0
                    if abs(ra - rb) > 1 { return ra > rb }
                    return a < b
                }
            }
            staleIdx.sort()
            thinIdx.sort()
            slow.sort()
            // **115 云盘候选不参加探活，但要保住它在队列里的位置（2026-12-26）。**
            // 不探活它们就不在 head 里，会被 pick/rest 的拼法挤到「有数据的源」后面去，
            // 等于把唯一能放的 115 直链排到磁力之后 —— 这里显式放回来：
            // · 转码清单（`115.com/api/video/m3u8/...`）→ 排最前，它就是 4K 的来源
            // · 原档 CDN 直链（`cdnfhnfile.115.com/...`）→ 排最后，它现在对任何请求都 403
            let cloudHeads = urls.filter { C115.isCloudHost($0) && $0.contains("/api/video/m3u8/") }
            let cloudTail = urls.filter { C115.isCloudHost($0) && !$0.contains("/api/video/m3u8/") }
            let pick = cloudHeads + (thick + staleIdx + thinIdx + slow).map { head[$0] } + cloudTail
            // 点播清单和不通过的源都从本轮队列里剔掉（以前只剔 deadNow，
            // 点播源留在 rest 里，排在好源后面照样会被轮到 → 又卡十秒）
            let skipNow = deadNow.union(Set(endedIdx.map { head[$0] }))
            if !pick.isEmpty {
                let rest = urls.filter { !pick.contains($0) && !skipNow.contains($0) }
                urls = pick + rest
                var msg = "\(ch.name)：探 \(head.count) 条 → \(thick.count + thinIdx.count + staleIdx.count) 条有数据"
                if !slow.isEmpty { msg += " / \(slow.count) 条慢待试" }
                if !deadNow.isEmpty { msg += " / \(deadNow.count) 条不通直接跳" }
                if !endedIdx.isEmpty { msg += " / \(endedIdx.count) 条点播清单已跳过" }
                if !staleIdx.isEmpty { msg += "（\(staleIdx.count) 条清单落后排后）" }
                if !thinIdx.isEmpty { msg += "（\(thinIdx.count) 条清单太薄排后）" }
                Diag.shared.add(msg)
            } else if !endedIdx.isEmpty, deadNow.isEmpty {
                // 整台候选全是点播清单：播它必然「播十秒卡住 + 原地重播」。
                // 与其让用户盯黑屏等两分钟再看到一张定住的画面，不如立刻说清楚。
                status = "这台源已停更 · 点「换源」或换台"
                Diag.shared.add("\(ch.name)：\(endedIdx.count) 条候选全是点播清单（播完即停），直接提示不空等")
                return
            } else if !deadNow.isEmpty {
                if !probeSet.isEmpty, probeSet.count == urls.count {
                    // 以前这里直接 return「全为未实测源且探活不通，直接提示不空等」。
                    // 事后证明这个判定太狠：探活本身走 URLSession，域名源会被 ATS 拦
                    // （plist 里 NSAllowsArbitraryLoads 被子键顶掉，见 1.9.5 修复），
                    // 于是整批其实拉得动的台被「根本没试」就判死 —— 用户日志里
                    // Passion XXX / 21 Sextury / Pierre Woodman / Vivid TV Europe /
                    // Pink Club TV / Blacked Raw / Balkan Erotic 全停在这一行。
                    // 现在只提示、照样真拉：单条源打不通时内核自己 0.6 秒就跳下一条，
                    // 多花的那点时间远比「没试就说不通」值得。
                    Diag.shared.add("\(ch.name)：探活全无结论（不判死，按原序真拉）")
                } else {
                    // 其余情况：探活这一刻网络/并发抖了，不能把整台判死，按原序真拉
                    Diag.shared.add("\(ch.name)：探活全部无结论，按原序真拉")
                }
            }
        }

        // 界面上的「第 x/y 条」永远按这台清单自己的顺序算（起播队列会被重排，拿它显得来回跳）
        let canon = Self.canonicalOrder(ch)
        sourceCount = max(canon.count, 1)

        // 「换源」：把这台清单里「下一条」提到最前，从它开始试。
        // 游标是清单里的位置，按一次往后走一格 —— 5 条源就是 1→2→3→4→5→1，不会再卡在前两条。
        if switching {
            switching = false
            if canon.count > 1 {
                var cursor = (srcCursor[ch.id] ?? 0) % canon.count
                var want: String?
                for _ in 0..<canon.count {
                    let cand = canon[cursor]
                    if !deadNow.contains(cand) { want = cand; break }
                    cursor = (cursor + 1) % canon.count
                }
                if let want = want {
                    // 换到的是网关入口（`yt|…`）而不是 http 地址：它是「问一次才给当前有效直链」的查询串，
                    // 直接塞进候选里，内核只会拿到一串非 URL 的字符。这里先现签一次再用。
                    var target = want
                    if !want.hasPrefix("http://"), !want.hasPrefix("https://") {
                        target = (await GwResolver.shared.resolveWithin(want, seconds: 3)) ?? ""
                    }
                    if !target.isEmpty {
                        urls.removeAll { $0 == target }
                        urls.insert(target, at: 0)
                        srcCursor[ch.id] = cursor
                        Diag.shared.add("\(ch.name)：换源 → 清单第 \(cursor + 1)/\(canon.count) 条")
                    } else {
                        Diag.shared.add("\(ch.name)：换源目标是解析入口且此刻签不出直链，保持在当前源")
                    }
                }
            }
        }
        skipSources = 0
        // 两个数不是一回事，别混着报：
        // `urls` 是这一轮真要试的候选（已去掉死源/点播清单），
        // `canon` 是这台清单原本有多少条源（界面「第 x/y 条」的 y 用它，换源游标也按它走）。
        // 以前只报 urls.count，用户看到「6 条候选线路」，下一行却是「第 1/7 条」——
        // 排查换源问题的时候这两个数打架，很容易被当成 bug 追半天。
        if urls.count == canon.count {
            Diag.shared.add("\(ch.name)：\(urls.count) 条候选线路")
        } else {
            Diag.shared.add("\(ch.name)：\(urls.count) 条候选线路（清单 \(canon.count) 条，\(canon.count - urls.count) 条这轮不用）")
        }

        // 已验证线路的台：起播不等探活（用户要的就是 0.2 秒出画面），
        // 但后台同时把**其余候选**并行探一遍。那条一死，剩下的顺序已经排好，直接接上。
        // 以前这里什么都不做：已验证线路一旦失效，整台退回「一条条盲试」，
        // 每条白等满首帧预算 —— 用户日志里 Private 10.0 秒、辽宁影视剧 6.3 秒都是这么来的。
        preLive = []
        if hasVerified, urls.count > 1 {
            let rest = Array(urls.dropFirst().prefix(6))
            Task { [weak self] in
                var live: Set<String> = []
                await withTaskGroup(of: (String, Verdict).self) { grp in
                    for u in rest {
                        grp.addTask {
                            if Net.isRaw(u) {
                                return (u, await Net.judge(u, httpTimeout: 1.0, gateWait: 0.2))
                            }
                            return (u, await HeadProbe.shared.judge(u, timeout: 1.2, gateWait: 0.35))
                        }
                    }
                    for await (u, v) in grp where v == .alive { live.insert(u) }
                }
                guard let self else { return }
                if self.playGen == gen { self.preLive = live }
            }
        }

        var cursor = 0
        while cursor < urls.count {
            // 首条（已验证线路）死了以后：把「此刻真有数据」的候选提到队首，
            // 不再按清单顺序一条条撞。
            if cursor > 0, cursor < urls.count, !preLive.isEmpty,
               let hit = urls[cursor...].firstIndex(where: { preLive.contains($0) }), hit != cursor {
                let u = urls.remove(at: hit)
                urls.insert(u, at: cursor)
            }
            let i = cursor
            let url = urls[i]
            cursor += 1
            var attempt = 0
            while attempt < 2 {
                if gen != playGen || Task.isCancelled { return }
                attempt += 1
                // 界面显示「第几条」按清单顺序算（起播队列会被探活/测速重排，用它的下标会来回跳）
                sourceIndex = canon.firstIndex(of: url) ?? i
                let pos = sourceIndex + 1
                // 裸流先 TCP 快探一次端口（0.6 秒）：家宽那批死地址是直接连不上，
                // 端口不通立刻换下一条，不交给内核干等（以前每条死源白等 4 秒）
                if Net.isRaw(url) {
                    // 走隧道的主机（只对台湾 IP 开放的那批）：直连探端口永远是「不通」，
                    // 探一次等于自己把这台判死。直接交给中继，由中继经本地 SOCKS 连。
                    let viaTunnel = URL(string: url)?.host.map { Tunnel.shared.isForcedHost($0) } ?? false
                    if !viaTunnel {
                        // 0.6 秒对跨洋的裸流太紧：实测连上后第一个字节就要 0.8 秒，
                        // 家宽抖动一下必然超时，然后被写进 25 分钟黑名单 —— 表现就是「点这台点不到」。
                        let open = await Net.portOpen(url, timeout: 2.0)
                        if gen != playGen { return }
                        if !open {
                            // 只记 8 分钟（kind: probe），不当成「源死了」：
                            // 一次端口快探说明不了源真死，成人线只给 1~2 路连接时尤其会误判。
                            Fast.shared.markBad(ch.id, url, kind: "probe")
                            status = "第 \(pos)/\(sourceCount) 条端口不通 · 换下一条"
                            Diag.shared.add("\(ch.name)：裸流端口不通（第 \(pos)/\(sourceCount) 条）→ 换下一条")
                            break
                        }
                    }
                }
                if gen != playGen { return }
                // 换台/换源：先把上一条裸流的上游连接主动掐掉。
                // 2k 那批按并发连接数限流，旧连接只要静默挂着就一直占着配额，
                // 切过去第一条必吃 509 → 被判「没数据」→ 自动跳，用户看到的是「切台后第一条不通」。
                PlaylistRelay.shared.dropRawPipes(reason: "起播 \(ch.name)")
                // 顺手把中继的「上游时刻」清干净：不清的话，这台判断流时读到的是
                // 上一台留下来的残值（实测打出过「中继 178.8 秒前还在收上游数据」）。
                PlaylistRelay.shared.beginSession()
                status = "第 \(pos)/\(sourceCount) 条 · 第 \(attempt) 次连接"
                engine.load(url: url)
                // 首帧预算：成人线实测首字节 1.6~6.6 秒，以前 7 秒根本等不到出画，
                // 大批能播的台就是这么被判死的（快探仍在，明确死源 1 秒内就跳）
                // 网关入口实测 302+首字节约 2 秒：10 秒足够判这一轮，不必让用户盯黑屏等 15 秒
                let budget: Double
                if url.contains("/bt/") {
                    // 本机磁力片（中继 /bt/<infohash>）：
                    // 元数据到了只代表「知道文件长什么样」，首片还得从 peer 真拉下来。
                    // 4K 一片 1~4MB，国内做种的人少，几秒到几十秒都正常。
                    // 以前沿用直播那条 4.5 秒预算 —— 真机日志里 07:37:27 就是这么判死的：
                    // 「第 1 条没出画面（超时）→ 所有候选都不通」，而片源其实正在往里下。
                    budget = attempt == 1 ? 40.0 : 25.0
                } else if slowSet.contains(url) {
                    // 8K 这类高码率源首帧就是十几秒，预算给够再判
                    budget = attempt == 1 ? 16.0 : 12.0
                } else if Net.isRaw(url) {
                    // 实测辽宁影视剧这条家宽转发裸流，首帧要 11.9 秒才出来（1920×1080，
                    // 拉的是真流，不是死源）。以前给 8 秒，等于把能播的台自己判超时跳掉 ——
                    // 用户看到的就是「辽宁区怎么点都是黑的」。
                    //
                    // 走用户节点的裸流（台湾奧視2/3、Sex girl）另算：中继要挨个试台湾节点
                    // （香港节点 CONNECT 成功但拿不到数据，实测），首帧可能 6~12 秒才到。
                    // 给 14 秒会把「第二个候选才通」的台判死，所以这类给 20 秒。
                    let viaNode = URL(string: url)?.host.map { Tunnel.shared.isForcedHost($0) } ?? false
                    budget = viaNode ? (attempt == 1 ? 20.0 : 14.0)
                                     : (attempt == 1 ? 14.0 : 10.0)
                } else if Self.isRelayHeavy(url) {
                    // **115 云盘 / MissAV 片源：这两种绝对不能用 4.5 秒预算（1.10.66 / 117）。**
                    //
                    // 真机 116 日志 21:16 那次就是这么白丢一条好线的：
                    //   21:16:00.863 起播 115 master
                    //   21:16:04.532 115 子清单取回 200 · 44232 字节（此刻才把清单交到内核手里）
                    //   21:16:05.648 第 1 条没出画面（超时）→ 跳磁力
                    // 中继要先 master → 挑档 → 取子清单（- 首片实检）才凑得出一份点播表，
                    // 3.7 秒过去了，4.5 秒预算只剩 0.8 秒给内核建连接 + 解第一片 TS —— 必死。
                    // 这两家又不像死源那样立刻有结论，人家是真能播，只是要等中继把清单拼出来。
                    //
                    // 给 14 秒并不意味着要干等 14 秒：中继判这条不通时会 markFailId()，
                    // waitFirstFrame 据此立刻跳下一条（20 秒内有效），所以死源照样 1 秒跳走。
                    //
                    // **1.10.68 / 119 提到 18 秒**：119 的 fetchMissav 是「直连 3 秒 → 不通立刻走节点 8 秒」
                    // 才拿到清单，11 秒过去了，14 秒只剩 3 秒给内核建连接 + 解第一片 TS，太紧。
                    budget = attempt == 1 ? 18.0 : 12.0
                } else if ch.gw.map({ GwResolver.isYouTube($0) }) ?? false {
                    // **YouTube 直播（googlevideo）4.5 秒太紧（1.10.70 / 121）**
                    // 120 日志：东森新闻第 1 条（预签的直链）4.5 秒没出画就被判超时跳走，
                    // 丢掉重签后 1.2 秒就出画面 —— 白等的那 4 秒是预算给短了。
                    // 走节点 + 现签的地址，首帧 3~6 秒是常态；死链仍会被内核报错 1 秒跳走。
                    budget = attempt == 1 ? 9.0 : 6.0
                } else if Net.isDynamic(url) {
                    // 网关转发源（live.php?id=&s=）实测首帧 3.5~21 秒，普遍 5~9 秒才出画面。
                    // 以前给 10 秒，边界上那些 9.6~10.4 秒的台每回都被判超时跳走 ——
                    // 用户看到的就是「明明有流，一进去就黑、接着换台」。给 12 秒留出余量。
                    budget = attempt == 1 ? 12.0 : 9.0
                } else if Self.panelLiveHLS(url) {
                    // **172：Xtream 面板型直播清单（kstv / 松视那批 `host:8080/live/u/p/123.m3u8`）。**
                    //
                    // 171 真机日志（欧美区）把这条卡点标得很清楚：
                    //   17:31:26.359  起播 .../47219.m3u8
                    //   17:31:32.490  列表已补全绝对地址 · 385 字节 · 206.212.244.188  ← 中继 6.1 秒才拿到清单
                    //   17:31:33.757  第 1 条没出画面（超时）→ 跳下一条 .ts             ← 7 秒预算只剩 1 秒
                    // 面板这条路要先直连试一次、再走节点、再跟 302 到真清单，6 秒就打底了。
                    // 清单到手之后内核只要 1~2 秒 —— 给 14 秒就够，且中继判死会立刻返回，不会真等满。
                    // 这就是「欧美区新台全是废品」的源头：全被判超时、退回 .ts 裸流、二三十秒后花屏。
                    budget = attempt == 1 ? 14.0 : 10.0
                } else {
                    // **216：4.5 → 7 秒（第二次 3.5 → 5 秒）。**
                    //
                    // 4.5 秒是按「一片 1~2MB」定的。可央视那批（CCTV-1 4.2MB / CCTV-12 5.4MB
                    // 一片 10 秒）在国内链路上拉一片就要 3.5~6 秒，加清单 + 建连早就过 4.5 秒了 ——
                    // 明明能播的台被自己判成「没出画面」，跳下一条，下一条一样超时，
                    // 最后落到「这台这会儿源站没给数据」。用户体感就是「央视一进去就黑 / 反复跳」。
                    // 7 秒覆盖 5MB 分片 + 建连；真死源不靠这个兜：内核报错立刻返回，
                    // 有备胎时还会并行探活（见下面 quickProbe）。
                    budget = attempt == 1 ? 7.0 : 5.0
                }
                // 后面还有备胎时才并行探活：源站明确死了就跳，别白等
                let r = await waitFirstFrame(gen, url: url,
                                             timeout: budget,
                                             quickProbe: urls.count > 1 && !Net.isRaw(url))
                if gen != playGen { return }
                if !r.got {
                    // 只有「内核明确报错」才拉黑；探活判的只跳这一条，不写 25 分钟黑名单 ——
                    // 探活那一下说明不了源真的死了（成人线 302 / 并发被打回 5xx / 网络抖都算），
                    // 上一版成人 32 台就是被探活写进黑名单后整区全灭。
                    // 403/429/5xx 是「这会儿不给」不是「这条源死了」：
                    // 新补的三立综合/东森电影/三立都會台挂的是同一台面板账号，实测只给 1 路连接，
                    // 快速换台时新连接会先吃一个 403。以前这里一律拉黑 25 分钟 →
                    // 用户切回来看到的是「这个台没有可用源」，就因为刚才那一下挤到了。
                    if r.dead && !r.byProbe && !Self.transientFailure(engine.failed) {
                        Fast.shared.markBad(ch.id, url)
                    }
                    if gen != playGen { return }
                    Diag.shared.add("\(ch.name)：第 \(pos) 条没出画面（\(r.dead ? "明确不通" : "超时")），自动跳下一条")
                    break
                }
                Fast.shared.remember(ch.id, url)
                playingURL = url
                status = "播放中 · 第 \(pos)/\(sourceCount) 条"
                Diag.shared.add("\(ch.name)：出画面 ✔（第 \(pos)/\(sourceCount) 条）")
                lockStreamEgress(url)
                let st = await monitor(gen)
                if gen != playGen { return }
                if st == .alive { return }
                if st == .badQuality {
                    // 花屏：能出画面但画面是烂的。有下一条就换，没有就留着播 ——
                    // 绝不能把用户按在黑屏上，也不能让他一直盯绿块。
                    //
                    // **231：组播裸流不写黑名单。**
                    // 这种流（`/rtp/`，家宽转单播）丢包 9~31% 是常态，糊一块说明不了这条源废了。
                    // 写进黑名单后，换一圈回来它还排在后面，用户下次点开又得从头撞一遍死源。
                    // 而且它毕竟真出过画面 —— 记成「能播」，下轮直接优先用它。
                    if Net.isRaw(url) {
                        Fast.shared.remember(ch.id, url)
                    } else {
                        Fast.shared.markBad(ch.id, url, kind: "quality")
                    }
                    if i + 1 < urls.count {
                        qualityFallback = url
                        status = "这条画面花 · 自动换下一条"
                        Diag.shared.add("\(ch.name)：第 \(pos)/\(sourceCount) 条花屏 → 换下一条")
                        break
                    }
                    status = "播放中 · 这台线路都偏花"
                    Diag.shared.add("\(ch.name)：全部线路都有花屏，留在最后一条继续播")
                    return
                }
                if st == .choppy {
                    // 链路在抖：有下一条就换。
                    // **165：原来「每次点开只换这一次」，换完还抖就硬扛着播。**
                    // 实测这就是「播一播就卡」最长的一条尾巴：第一条源抖 → 换第二条 →
                    // 第二条也抖 → 从此画面在抖和不抖之间来回，程序再也不动了。
                    // 现在允许把这台的候选都轮一遍（最多 3 次，换源要重连重等首帧，
                    // 无限轮更难受），轮完还没好的台才留着播。
                    Fast.shared.markBad(ch.id, url, kind: "choppy")
                    if i + 1 < urls.count, choppySwaps < 3 {
                        choppySwaps += 1
                        status = "这条线路有顿挫 · 自动换下一条"
                        break
                    }
                    // **1.10.103 / 154：YouTube 直播没有「下一条」，只能重签。**
                    //
                    // 它这一条是 6 小时有效的固定签名地址：播着卡住不会自己回来，
                    // 也不会像别的台那样有备源可换。以前这里直接 return「留在当前这条继续播」，
                    // 用户看到的就是画面定在那儿、进度条不动 —— 他说的「播一播就卡」正是这个。
                    if let gw = ch.gw, GwResolver.isYouTube(gw), ytResigns < 3 {
                        ytResigns += 1
                        Diag.shared.add("\(ch.name)：播着卡住 → 丢掉旧地址重签（第 \(ytResigns)/3 次）")
                        if await resignYouTube(ch, gen: gen, round: ytResigns) { return }
                        status = "这台直播这会儿连不稳 · 换台看看"
                        return
                    }
                    status = "播放中 · 这台线路都偏抖"
                    Diag.shared.add("\(ch.name)：这台所有线路都顿挫，留在当前这条继续播（不反复重连）")
                    return
                }
                if st == .looping {
                    // 画面在原地重播：这条源的清单不往前走，留着只会一直重播同一段
                    Fast.shared.markBad(ch.id, url, kind: "loop")
                    if i + 1 < urls.count {
                        status = "这条源画面在原地重播 · 自动换下一条"
                        Diag.shared.add("\(ch.name)：第 \(pos)/\(sourceCount) 条位置反复回跳（清单不往前走）→ 换下一条")
                        break
                    }
                    status = "播放中 · 这台源都在原地重播"
                    Diag.shared.add("\(ch.name)：全部源都原地重播，留在最后一条继续播")
                    return
                }
                Fast.shared.markBad(ch.id, url)
                Diag.shared.add("\(ch.name)：断流")
                // **1.10.103 / 154：YouTube 断流时别拿同一条旧地址原地重连。**
                // 它会断，常见原因就是那条签名快到期了 / 分片 host 换了 ——
                // 拿同一个地址重连一百次都还是拉不回来。直接重签一条。
                if let gw = ch.gw, GwResolver.isYouTube(gw), ytResigns < 3 {
                    ytResigns += 1
                    Diag.shared.add("\(ch.name)：断流 → 丢掉旧地址重签（第 \(ytResigns)/3 次）")
                    if await resignYouTube(ch, gen: gen, round: ytResigns) { return }
                }
                if attempt < 2 {
                    status = "断流，原地重连同一条"
                    continue
                }
                break
            }
        }

        if gen != playGen { return }

        // **231：换源换到全灭 → 退回刚才真出过画面的那条。**
        //
        // 辽宁都市那台只有组播一条活路，换出去的两条都是死的。
        // 与其让用户对着「这台这会儿源站没给数据」的黑屏，不如退回能出的那条——
        // 偶尔糊一块，比全黑强得多。只回退一次，不会在两条烂源之间打转。
        if let fb = qualityFallback, !fallbackUsed {
            fallbackUsed = true
            Diag.shared.add("\(ch.name)：换出去的候选都不通 → 退回刚才出过画面的那条")
            engine.load(url: fb)
            let w = await waitFirstFrame(gen, url: fb, timeout: 12.0, quickProbe: false)
            if gen != playGen { return }
            if w.got {
                Fast.shared.remember(ch.id, fb)
                playingURL = fb
                lockStreamEgress(fb)
                status = "播放中 · 已退回能出的那条线路"
                Diag.shared.add("\(ch.name)：退回成功 · 出画面 ✔")
                let st = await monitor(gen)
                if gen != playGen { return }
                if st == .alive { return }
                status = "播放中 · 这条线路偶尔会糊，但能看"
                Diag.shared.add("\(ch.name)：退回这条也撑不住，留着继续播（换一圈都是死的）")
                return
            }
            Diag.shared.add("\(ch.name)：退回去也没出画面，按不通处理")
        }

        // 全都不通时，先把这台的网关地址作废、现问一个当前 key 再试一次。
        // 成人台每台只有这一个入口，拿 15 分钟前的地址重试一百次也是同一条死链。
        if !gwDropped, let gw = ch.gw, !gw.isEmpty {
            gwDropped = true
            GwResolver.shared.drop(gw)
            Diag.shared.add("\(ch.name)：全都不通 → 丢掉网关旧地址，现问一次")
            status = "重新问网关要当前地址…"
            if let fresh = await GwResolver.shared.resolveWithin(gw, seconds: 5) {
                if gen != playGen { return }
                Fast.shared.clearBads(for: ch.id)
                PlaylistRelay.shared.dropRawPipes(reason: "网关重问 \(ch.name)")
                engine.load(url: fresh)
                let w = await waitFirstFrame(gen, url: fresh, timeout: 7.0, quickProbe: true)
                if gen != playGen { return }
                if w.got {
                    Fast.shared.remember(ch.id, fresh)
                    status = "播放中 · 网关当前地址"
                    Diag.shared.add("\(ch.name)：出画面 ✔（网关新地址）")
                    lockStreamEgress(fresh)
                    let st = await monitor(gen)
                    if gen != playGen { return }
                    if st == .alive { return }
                }
            }
        }

        if gen != playGen { return }
        // **MissAV（131）：清单地址失效 → 用真浏览器内核把片源页跑一遍，重新抓一条。**
        // 片单里的地址是当时的快照：源站撤片、或者站点换了签名，原地址就永远是 404 / 拦截页。
        // 夜匣那边（同一台 iPad、同一条联通网、不挂代理）就是这么播的：
        // 真 WKWebView 跑页面，让页面自己的播放器去要清单，把它在用的那条抄下来。
        if await resolveMavAndReplay(ch, gen) { return }
        if gen != playGen { return }
        // 线上清单要是真换了地址，就跟一次（有明确状态提示，不是莫名重开）
        if await refreshThenReplay(ch, gen) { return }
        if gen != playGen { return }
        // 但不再按 12/24 秒自己定时重跑。
        //
        // 以前这里排两轮自动重试：用户停在黑屏上，几十秒后画面突然自己重连一次又失败 ——
        // 看到的就是「没人动它，画面自己在闪」。源站这会儿没给数据，隔几秒再试还是同一条死链。
        // 现在把话说清楚，让用户按「换源」或点别的台，由他决定什么时候再试。
        // 磁力片和直播台是两种完全不同的失败：磁力片不通只可能是「没人做种」，
        // 跟线路、节点、源站一个都没关系。笼统说「源站没给数据」会把人往错的方向带
        // （真机日志里接着就打了「上游不通 · 127.0.0.1 · 节点:HTTP 404」）。
        let isMagnetItem = ch.sources.contains { ($0.url ?? "").hasPrefix("vmg:") }
        status = isMagnetItem
            ? "这部片现在没人做种（一个 peer 都没连上）· 换一部刚发布的新片试试"
            : "这台这会儿源站没给数据 · 点「换源」或换台再试"
        // 停在这里 = 内核这条 TCP 已经没在干活了，账上的直连名额必须还回去。
        // 不还的话这台机器会被永久当成「有人在播」→ 之后每一台的清单刷新都被
        // 「播放优先」跳过（日志里 Dusk 全不通之后还打「面板并发已被播放占满 · c」就是这个），
        // 拿到的永远是旧清单，切什么台都起不来，只能重启 App。
        engine.stop()
        // **165：直播台全源不通，不再停死等用户自己点「换源」。**
        // 这就是「播一播卡住就不回来了」的最后一环：源抖一下、候选全试遍、
        // 台被停在这儿，之后没人动它就一直定着。现在按退避自动重连，
        // 源站缓过来就自己接回去；退避用完（5 轮 ≈ 4 分钟）才真停下。
        if !isMagnetItem, retryRound < 5 {
            Diag.shared.add("\(ch.name)：所有候选都不通 → 排自动重连")
            scheduleRetry(ch, gen)
            return
        }
        Diag.shared.add("\(ch.name)：所有候选都不通，停在这里等用户操作")
    }

    private struct FrameWait {
        var got: Bool
        /// 明确判死（源站连不上 / 非 2xx / 回错误页）。超时只是慢，不算死。
        var dead: Bool
        /// 是「探活判死」，不是内核报错：只跳过这一条，不写 25 分钟黑名单
        var byProbe: Bool = false
    }

    /// 等第一帧。head 探活与起播并行：源站真死了不用等满预算。
    /// 临时性失败（源站这会儿不给）：这类不写进 25 分钟黑名单，只跳下一条。
    /// 这条地址是不是「要中继先把清单拼出来」才交得给内核的那两种片源。
    ///
    /// 115：master → 挑档 → 子清单（CR/LF 双换行）→ 首片 64KB 实检，全在中继里走。
    /// MissAV：master → 挑档 → 带 Referer 取子清单，直连不通还要换节点再来一遍。
    /// 这两家的首帧预算必须单独算，用普通 HLS 的 4.5 秒等于白杀（见上面 budget 那段注释）。
    private static func isRelayHeavy(_ url: String) -> Bool {
        if C115.isCloudHost(url) { return true }
        if let h = URL(string: url)?.host, AppConfig.isMissavCDN(h) { return true }
        return false
    }

    /// **172：Xtream / restream 面板型直播清单** —— `host:8080/live/<user>/<pass>/<id>.m3u8`。
    /// 这类源的特点：清单要跟 302、还会按「同时在飞的连接数」给 403，
    /// 起播比普通 HLS 慢一大截（真机实测 6 秒才拿到清单）。
    private static func panelLiveHLS(_ url: String) -> Bool {
        let low = url.lowercased()
        guard low.contains(".m3u8") else { return false }
        guard low.contains("/live/") || low.contains("/restream/") else { return false }
        if let p = URL(string: url)?.port, p != 80, p != 443 { return true }
        return true
    }

    private static func transientFailure(_ text: String) -> Bool {
        let t = text.lowercased()
        if t.isEmpty { return false }
        for k in ["403", "429", "forbidden", "too many", "500", "502", "503", "504",
                  "timeout", "timed out", "temporarily", "busy"] where t.contains(k) {
            return true
        }
        return false
    }

    private func waitFirstFrame(_ gen: Int, url: String, timeout: Double, quickProbe: Bool) async -> FrameWait {
        let flag = ProbeFlag()
        var probe: Task<Void, Never>?
        if quickProbe {
            probe = Task.detached {
                // 只有「明确死」才提前跳。以前 1.4 秒没数据就算死，
                // 成人线首字节 1.6~6.6 秒的台全被误杀（24/32 台其实能播）。
                //
                // 现在再加一道：**一次探活回 dead 不算数，间隔 0.5 秒再探一次，两次都 dead 才跳。**
                // 实测一次探活在 iOS 上会被这些情况打成 dead：源站被并发探活打到回 5xx、
                // 网关 302 正好落到一个当下 502 的地址、网络抖一下。日志里成人 32 台
                // 点开就被「探活判定这条明确不通，直接跳」全灭，就是这一刀太快。
                let v1 = await HeadProbe.shared.judge(url, timeout: 4.0, gateWait: 0.35)
                if v1 == .dead && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    if Task.isCancelled { return }
                    let v2 = await HeadProbe.shared.judge(url, timeout: 4.0, gateWait: 0.35)
                    if v2 == .dead { flag.trip() }
                }
            }
        }
        defer { probe?.cancel() }

        var waited = 0.0
        var budget = timeout
        // 首帧顺延的轮次（0 → 1 → 2），以及下一轮该在哪个时刻复查
        var extensions = 0
        var nextCheck = timeout
        while waited < budget {
            if gen != playGen || Task.isCancelled { return FrameWait(got: false, dead: false) }
            try? await Task.sleep(nanoseconds: 200_000_000)
            waited += 0.2
            if engine.videoWidth > 0 { return FrameWait(got: true, dead: false) }
            if !engine.failed.isEmpty { return FrameWait(got: false, dead: true) }
            // 中继已经判死（空清单 / 上游 4xx-5xx / 连不上）：立刻跳下一条。
            // 以前只等 engine.failed，而内核这类失败常常不出结束事件（或者被
            // 「刚 loadfile 0.45 秒内一律当上一条收尾」那道门挡掉），于是外层白等满整个首帧预算。
            // 用户日志：06:04:58.18 中继已判「空清单立刻判不通」→ 06:05:02.74 才「没出画面（超时）」，
            // 中间那 4.5 秒全是白等，就是切台慢的主因之一。
            if PlaylistRelay.shared.recentlyFailed(url) {
                Diag.shared.add("中继已判这条不通（空清单/上游 4xx-5xx），立刻跳下一条")
                return FrameWait(got: false, dead: true, byProbe: true)
            }
            if flag.tripped {
                Diag.shared.add("探活判定这条明确不通（连续两次），直接跳")
                return FrameWait(got: false, dead: true, byProbe: true)
            }
            // **首帧顺延（2026-12-25 夜放宽到两轮）**：到点了，但中继这一两秒还在真往
            // 内核送分片字节 → 这不是死源，是首帧本来就慢。
            //
            // 为什么从「一次 +60%」改成「两次 +80%」：
            // 88.212.7.11 那批 HEVC 台实测单片 **1.62MB**、分片时长 4~6 秒（不是常见的 2 秒），
            // 用户家链路上这一片要 **5~8 秒**才下来；4.5 秒的预算按 H.264 的 2.2~3.4 秒定的，
            // 差得不是一点。1.10.29(80) 日志里 DORCEL TV 三条候选全部 4.9 秒「超时」就跳，
            // 而同一个地址在本机是 200 / 1.62MB / 1.57 秒（1MB/s）—— 源是好的。
            //
            // 只有「字节真的还在往内核走」才顺延，上游一点不给的那批照旧 4.5 秒就跳；
            // 顺延过一轮之后字节停了，立刻收预算，绝不干等到下一档 —— 起播速度不受影响。
            if waited >= nextCheck {
                if extensions < 2, PlaylistRelay.shared.recentSegmentFlow(url, seconds: 4) {
                    extensions += 1
                    let extra = timeout * 0.8
                    budget += extra
                    nextCheck = budget
                    Diag.shared.add("首帧到点了但分片仍在往里送（慢起播，不是死源）→ 再等 "
                                    + String(format: "%.1f", extra) + " 秒（第 \(extensions) 次）")
                } else if extensions > 0 {
                    // 顺延过、现在字节不走了 → 不白等，这一轮立刻判死换下一条
                    budget = waited
                } else {
                    nextCheck = budget + 1
                }
            }
        }
        return FrameWait(got: false, dead: false)
    }

    /// 播放中盯流：报错立刻算断；画面没了 8 秒才算断（以前 20 秒，用户看到的是一大片黑）
    private enum LiveState {
        case alive
        /// 断流 / 黑屏
        case dropped
        /// 有画面但一直在花（解码层持续报坏帧）
        case badQuality
        /// 帧是满的、进度也在动，但位置反复往回跳 —— 源那段清单没往前走，播来播去同一段
        case looping
        /// 「播一播顿一下就好」：链路在抖，缓冲反复中断、或帧率只到目标的一半。
        /// 画面在走、位置也在走，上面几条一条都判不出来 —— 用户全区的体感问题就出在这。
        case choppy
    }

    /// 起播成功 → 把这台主机的出口定死（1.10.70 / 121）。
    ///
    /// 120 真机日志：点开 PRED-895 直连出画面 ✔，两秒后后台预检判「直连不通 → 走节点」
    /// 把这条正在播的线改判，8 秒后断流。起播成功就是最硬的证据：
    /// 走的是哪条路（直连 / 节点）当场锁死，并把结论写进主机表，后面预检只提示不改判。
    private func lockStreamEgress(_ url: String) {
        guard let h = URL(string: url)?.host, AppConfig.isMissavCDN(h) else { return }
        let via = PlaylistRelay.shared.lastGoodViaTunnel(h) ?? Tunnel.shared.isForcedHost(h)
        Tunnel.shared.lockEgress(h, viaTunnel: via)
        if via { Tunnel.shared.forceHost(h) } else { Tunnel.shared.releaseHost(h) }
        Diag.shared.addThrottled("MissAV 出口已锁 · \(h) · \(via ? "走节点" : "直连")（播放期间预检不再改判）",
                                 key: "mav.lock.\(h)", seconds: 120)
    }

    private func monitor(_ gen: Int) async -> LiveState {
        var blank = 0.0
        var bufferedWait = 0.0
        var qualityFlagged = false
        // 低帧率（残流）累计：出画后连续 8 秒帧率 < 4fps 就判这条源画面是冻的
        var lowFps = 0.0
        // ——「顿挫」窗口（2026-12-24）——
        // 20 秒为一个观察窗：窗内进入缓冲 ≥3 次、或累计缓冲 ≥4 秒 → 这条链路在抖，换下一条。
        // 另外帧率掉到这条流自己峰值的一半以下并持续 10 秒（25fps 掉到 13fps）也算。
        // 这两种情形画面都在走、位置也在走，旧判定全漏。
        var choppyFrom = Date()
        var stallBase = engine.cacheStalls
        var waitBase = engine.cacheWaitSec
        var lowRate = 0.0
        while gen == playGen && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if gen != playGen || Task.isCancelled { return .alive }
            // 用户按了暂停：播放位置本来就不动，不能当成卡死
            // 用户按了暂停 / 锁屏 / 切后台：播放位置本来就不动，不能当成卡死。
            // **171**：这里必须 `continue` 而不是 `return` —— monitor 是个 while 循环，
            // 一 `return` 就把整个监控退掉了，恢复播放后再也没人管这条流。
            // 顺带把两个时钟一起推到当下：以前暂停十分钟再回来，`lastProgress`
            // 还停在十分钟前，一恢复就立刻被判一次死（重连 → 位置退回）。
            if engine.paused || engine.corePaused {
                blank = 0
                bufferedWait = 0
                engine.lastProgress = Date()
                engine.lastFrameAt = Date()
                continue
            }
            if !engine.failed.isEmpty { return .dropped }
            if engine.videoWidth == 0 {
                blank += 0.5
                // 出过画面之后黑屏 5 秒就换源。以前给 8 秒，加上后面还要重试一轮，
                // 用户看到的是「黑了半天才动」。内核自己会先原地重连，这里是最后兜底。
                if blank > 5 { return .dropped }
            } else {
                blank = 0
                // **花屏/残流换源（1.10.109 / 160）**
                //
                // 158 真机日志 20:06:36 辽宁都市（`/rtp/232.0.0.154:1234` 组播转单播）：
                // 起播就出画面 ✔，之后 40 秒全是 `Packet corrupt` / `non-existing PPS`
                // / `error while decoding MB` / `音画时间轴已错位`，一直花屏播下去，一次没换台。
                //
                // 原因：Player 那边「出画面 3.5 秒内坏帧 ≥6 → badQuality」判得好好的，
                // 但**外层只在 `videoWidth == 0`（没画面）的分支里读这个标记**——
                // 一有画面就永远走不到，等于这条判定从来没生效过。
                // 现在挪到有画面的分支里一起判：花屏源 3.5 秒就换下一条候选，
                // 用户不用再对着满地花屏硬等。
                if engine.badQuality && !qualityFlagged {
                    qualityFlagged = true
                    Diag.shared.add("这条流花屏（坏帧压不住）→ 换下一条候选")
                    return .badQuality
                }
                // 位置往回退了 1 秒以上、已经 2 次：源给的清单窗口原地不动，
                // 内核只能在同一段里打转（用户看到的就是「播一会儿又回到刚才那一画面」）。
                // 这类源帧率是满的、进度也在走，上面几条全都判不出来，必须单独判。
                if engine.rewinds >= 2 { return .looping }
                // **缓冲中不算卡死**。内核 paused-for-cache 说明它在等下一片数据，
                // 播放位置本来就不往前走。以前这里一刀切「10 秒没进展就判断流」，
                // 央视那批一片 5.4MB 的源一缓冲就中招 —— 判断流 → 原地重连 →
                // 正好退回十几秒前重播，于是「播十秒卡一下、反复同一段」。
                // 现在给缓冲 25 秒的宽限，只有「明明没在缓冲、位置却 20 秒不动」才算真冻住。
                if engine.buffering {
                    bufferedWait += 0.5
                    // **165：25 秒 → 10 秒。**
                    // 用户说的「播一播就卡住」，一半是这条：欠载进了缓冲，程序给 25 秒
                    // 让它自己缓过来，可这条线路根本补不回码率，25 秒里画面就是定着的。
                    // 观众体感 2 秒就算卡了，10 秒已经是「卡死」的容忍上限。
                    // 换成下一条源要 3~5 秒出画面，比死等 25 秒划算得多。
                    if bufferedWait > 10 { return .dropped }   // 真下不动，换源
                    continue
                }
                bufferedWait = 0
                // 「一张照片在走声音」的那种残流：解码帧率塌到 4 以下并持续 8 秒。
                // 本轮全量自检真抓到这类源（8 秒只解出 10~16 帧、画面 8 秒完全不动）。
                // 以前只判黑屏和解码报坏帧，这种源会一直挂着播，用户看到的就是「画面不动 / 反复同一幅」。
                if engine.vfFps > 0, engine.vfFps < 4 {
                    lowFps += 0.5
                    if lowFps > 8, !qualityFlagged {
                        qualityFlagged = true
                        Diag.shared.add("这条流帧率只有 \(String(format: "%.1f", engine.vfFps))fps，画面等同冻住 → 换源")
                        return .badQuality
                    }
                } else if !engine.buffering {
                    lowFps = 0
                }
                // 顿挫（画面在走、就是时不时停一下）
                // **165：窗口 20 秒 → 12 秒，门槛 3 次/4 秒 → 2 次/2.5 秒。**
                // 20 秒窗口太钝：一条源每 7 秒停一次，20 秒里才攒够 3 次，
                // 可观众的体感是「一直在卡」。12 秒里停 2 次就已经很明显了。
                // **216：门径重写 —— 这一条以前会把「好台」自己判成抖。**
                //
                // 215 定的是「12 秒里进缓冲 2 次、或缓冲累计 2.5 秒就换源」。
                // 对 10 秒一片的央视/台湾成人，播一片就到片边界，进一次缓冲是**正常节拍**，
                // 12 秒里凑两次太容易了 → 换源 → 重连 3~5 秒 → 新源再被判抖 → 再换，
                // 用户看到的就是「所有区所有台播一播就卡」，而每次卡的其实是**换源**本身。
                //
                // 现在三条一起卡住：
                // ① 刚起播/刚换源 12 秒内不判（新源还在填缓存，见下面 loadAt）；
                // ② 门径抬到「12 秒里 3 次」或「累计 4 秒」，正常片边界凑不满；
                // ③ 内核缓存还有九成满（cache-buffering-state ≥ 90）= 根本没欠载，不算抖。
                let warm = Date().timeIntervalSince(engine.loadAt) < 12
                if Date().timeIntervalSince(choppyFrom) >= 12 {
                    let ds = engine.cacheStalls - stallBase
                    let dw = engine.cacheWaitSec - waitBase
                    let starved = engine.bufferPercent < 90
                    if !warm, starved, ds >= 3 || dw >= 4.0 {
                        Diag.shared.add("这条线路在抖：12 秒内停了 \(ds) 次、共 \(String(format: "%.1f", dw)) 秒（缓存 \(engine.bufferPercent)%）→ 换下一条")
                        return .choppy
                    }
                    choppyFrom = Date(); stallBase = engine.cacheStalls; waitBase = engine.cacheWaitSec
                }
                if engine.baseFps >= 12, engine.vfFps > 0,
                   engine.vfFps < engine.baseFps * 0.55, engine.vfFps < 20, !engine.buffering {
                    lowRate += 0.5
                    if lowRate > 10, !qualityFlagged {
                        qualityFlagged = true
                        Diag.shared.add("这条线路只跑 \(String(format: "%.1f", engine.vfFps))fps（这条流本来 \(String(format: "%.0f", engine.baseFps))fps），画面在拖 → 换下一条")
                        return .choppy
                    }
                } else if !engine.buffering {
                    lowRate = 0
                }
                // **接缝宽限（2026-12-25）**：中继续接时先丢回退段、再追平（台湾成人面板实测
                // 回退 21.75 秒、追平 1.98 秒），这一两秒内核收不到新字节，播放位置自然不动。
                // 原来这里一到 20 秒就判「断流」→ 重连 → 又退回十几秒前，正是用户看到的
                // 「每 20 秒准时跳一段」。接缝后的宽限期内不判死；但连续 40 秒不动照判，
                // 免得真卡死被接缝当成借口一直兜着。
                // **快判（2026-12-25 新增）**：中继自己知道上游到底还在不在给东西，
                // 没必要只认「播放位置 20 秒不动」这一条。
                // 实测 Blacked Raw（1.10.23 日志）：清单 421 字节从 10:48:07 到 10:48:39
                // 六次刷新一个字节没变、上游早就不出新片了，程序却一直等到 10:48:41
                // 才判断流 —— 用户白卡 20 秒。
                // 现在：上游 8 秒没出新片 / 8 秒没收到字节，而播放位置也停住 → 8 秒就收。
                // 两个条件都成立才加速，单单内核慢不算。
                // **171：判卡死必须看两个信号，只看 pos 会把正在播的片掐死。**
                // 169 真机日志（115 云盘点播 · PenthouseGold 25 11 20 Melissa Stratton）：
                //   14:13:33 出画面 ✔
                //   14:15:55 播放位置 8 秒没动 → 判定断流
                //             （云盘点播（不看中继统计）· 内核缓冲到 313 秒 · 帧率 30.0 · 没缓冲）
                //   14:15:58 重新出画面 ✔（位置退回）
                // 缓冲 313 秒、帧率 30、没在缓冲 —— 这片明明在正常播。
                // `time-pos` 是时间戳，不是「画面在动」的证据：点播流切档、接缝、补数据那几秒
                // 它本来就不推进，而解码器一直在按点吐帧。取两个信号里**先动起来的那个**：
                // 帧号在涨就算活，两个都停才算死。
                let posStuck = Date().timeIntervalSince(engine.lastProgress)
                let frameStuck = Date().timeIntervalSince(engine.lastFrameAt)
                let stuck = engine.frameKnown ? min(posStuck, frameStuck) : posStuck
                // **172：171 那套「帧号在涨就算活」根本没生效，因为它测错了东西。**
                //
                // `estimated-frame-number` 在 mpv 里是**按 time-pos × 帧率估出来的**，
                // 不是解码器吐了多少帧 —— pos 停住，它一起停。于是
                // `min(posStuck, frameStuck)` 永远等于 posStuck，等于没加这个信号。
                // 171 真机日志里被误杀的每一条都长这样：
                //   17:28:50  CCTV-1 播放位置 5 秒没动（中继 20.2 秒前还在收上游 · 帧率 25.0 · 没缓冲）
                //   17:29:48  CCTV-5+ 播放位置 5 秒没动（中继 2.8 秒前还在收上游 · 帧率 25.0 · 没缓冲）
                //   17:36:03  香蕉 播放位置 5 秒没动（中继 21.7 秒前还在收上游 · 帧率 30.0 · 没缓冲）
                // 帧率 25/30 说明内核正在按点出帧、画面是活的，却被 5 秒计时器掐死重开。
                //
                // 真正的活性证据是**内核自证在出帧**：没在等数据（不是 paused-for-cache）、
                // 没被用户暂停、解码帧率不为 0。三个同时成立 = 画面在走，
                // 这时候时间戳不动只可能是 HLS 接缝/时基对齐，绝不能当死流处理。
                let decoding = !engine.buffering && !engine.corePaused && engine.vfFps >= 0.5
                let rl = PlaylistRelay.shared
                // **磁力点播流不走直播那套判死（1.10.47 / 98 的真因）**
                // 磁力流的「上游」是 iPad 自己那个 /bt/<infohash>，PlaylistRelay 的上游统计对它
                // 永远是空的 —— 97 版日志里就是「中继 ∞ 秒前还在收上游数据 · 上游清单 ∞ 秒没出新片」。
                // 于是 upstreamGone 恒为 true、dropAt 直接落到 8 秒：
                // 一条正在 4MB/s 下载的磁力片，播放位置只要缓 8 秒就被判死、断连、从头重下。
                // 真机 1.10.46(97)：10:49:23 出画面，10:50:12 就死在 8 秒这条判据上，之后一路重连。
                // 磁力点播只能看「引擎还在不在给数据」：
                //   在下载（>0）→ 给足 60 秒缓冲时间，绝不判死；
                //   彻底 0 速   → 45 秒才收，并说清是「数据进得比播放慢」还是「引擎已经不给数据」。
                if let mih = magnetInfohash {
                    let kb = MagnetEngine.shared.speedKBps(mih)
                    let magDropAt: TimeInterval = kb > 0 ? 60 : 45
                    if stuck > magDropAt {
                        Diag.shared.add("磁力片 \(Int(stuck)) 秒没出画面 · 引擎 \(MagnetEngine.shared.speedText(mih)) · \(MagnetEngine.shared.peersText(mih)) → 这条片现在播不动"
                                        + (kb > 0 ? "（数据在进，但进得比播放慢）" : "（引擎已经不给数据了）"))
                        return .dropped
                    }
                    // **172：这里原来是 `return .alive` —— 那是 171 的一个活 bug。**
                    // monitor 是 while 循环，`return` 会把整个监控循环退出：
                    // 磁力片从第一拍起就没人看着了，卡了也不会换、好了也不知道。
                    // 要「这一拍不管」用 continue，循环继续跑。
                    continue
                }
                let stale = rl.upstreamStaleSeconds()
                let idleNow = rl.rawIdleSeconds()
                // 「上游 8 秒没出新片」只有在**我们真去问过**的前提下才算证据。
                // 播放优先 / 上游退避把刷新压掉时，这个数一直在涨，但上游可能好好的 ——
                // 拿它判死就是「我们在省面板配额」变成「源死了」，越省越黑。
                let suppress = rl.refreshSuppressed(12)
                // **1.10.70 / 121：中继统计只对「真走中继的直播流」管用。**
                //
                // 120 真机日志（MissAV 点播 PRED-895）：
                //   05:41:54.058 播放位置 8 秒没动 → 判定断流
                //     （中继 ∞ 秒前还在收上游数据 · 上游清单 ∞ 秒没出新片 · 期间没续接）
                // 两个 ∞ = 这两个字段从来没被写过（云盘点播走的是另一条通道，不写它们），
                // 拿 ∞ 当证据，8 秒就宣布断流 —— 片子刚要续数据就被自己掐了。
                // 所以：云盘点播（115 / MissAV）和内核直连的流（台湾成人裸流那批）
                // 一律**不看中继统计**，只按内核自己的状态判（缓冲中已给 25 秒，没缓冲 20 秒不动才断）。
                let viaRelay = rl.routesThroughRelay(playingURL)
                let cloudVod = Self.isRelayHeavy(playingURL)
                let useRelayStats = viaRelay && !cloudVod
                // **1.10.110 / 161：`∞` 不是「上游断了」，是「这个数根本没用上」。**
                //
                // 160 真机日志 21:51:30 与 21:51:46（东森新闻，两次都是刚出画面十几秒）：
                //   播放位置 8 秒没动 → 判定断流
                //     （中继 ∞ 秒前还在收上游数据 · 上游清单 7.1 秒没出新片 · 期间没续接）
                // `∞` 在这条流上是**必然的**：YouTube 的分片一开始由中继代取，取不到就 302
                // 退回内核直连，之后字节再也不经过中继 → `noteRawBytes()` 一次都不写 →
                // `rawIdleSeconds()` 恒为 `.infinity`。旧判据 `idleNow >= 8` 对它恒成立，
                // 于是 dropAt 从 20 秒掉到 8 秒：直播 HLS 5 秒一片、起播还要填 3 片缓冲，
                // 任何一次正常抖动都会在 8 秒被自己掐掉 → 重签 → 十几秒后再掐一次。
                // 用户看到的就是「播一播就断」，而日志里每一次都写着 8 秒。
                //
                // 改法（三条，都只收紧判据、不放宽换源）：
                // ① `∞` 一律不算证据（`isFinite`）。只有「中继真在收字节」这个数才有意义。
                // ② 清单停滞门槛 8 → 12 秒：YouTube 直播的 target duration 就是 5 秒，
                //    8 秒只等了一次半刷新，源站正常排队也算「停滞」，太窄。
                // ③ 门槛同步抬到 12 秒，跟 ② 对齐，不再出现「12 秒的判据配 8 秒的行动」。
                // 真停更的源照样 12 秒收（160 的 Blacked Raw 那种 8 秒收本来也只快 4 秒，
                // 却把每一条正常直播都当成了停更）。
                // **172：中继统计只当「加速证据」，门槛必须高过一片的长度。**
                // HLS 一片 10 秒，中继 10~14 秒没有新字节本来就是正常取片节奏；
                // 171 拿 10 / 12 秒当「上游死了」，于是每分钟误杀一次 —— 它自己的日志里
                // 每一条判死都写着「中继 20.2 秒前还在收上游数据 · 上游清单 13.5 秒没出新片」。
                let idleKnown = idleNow.isFinite
                let idleGone = idleKnown && idleNow >= 14
                let staleGone = stale.isFinite && stale >= 16 && !suppress
                let upstreamGone = useRelayStats && (idleGone || staleGone)
                // 花屏是真问题，跟「有没有在出帧」无关，先判。
                if engine.badQuality && !qualityFlagged {
                    qualityFlagged = true
                    return .badQuality
                }
                // **172：内核在按帧出画 = 这条流活着，这一拍不判死。**
                // 用 continue，不能用 return —— return 会把这个监控循环整个退出
                // （171 的磁力分支就是这么坏的，磁力片从第一拍起就没人看）。
                // 45 秒硬上限兜住「渲染线程死锁、解码还在空转」那种极端情况。
                if decoding, stuck < 45 { continue }
                // **165 那套「8 秒 / 5 秒」撤掉。** 它的前提是「时间戳不动 = 画面定住」，
                // 171 真机日志证明这个前提不成立（帧率 25/30 还在出帧却被杀）。
                // 现在只在「内核自己也没在出帧」时才按秒数收：
                // 上游确认断了 8 秒、直播 12 秒、点播 18 秒。
                let dropAt: TimeInterval = upstreamGone ? 8 : (cloudVod ? 18 : 12)
                // **173：出口刚被判死，就别再等满 12 秒。**
                // 隧道那边已经确认「连丢两片分片一个字节没给」并解了钉，
                // 这里提前把播放器推到重签那条路（换出口 + 换地址一起做）。
                // 不然用户看到的就是「画面定在那儿十几秒」，然后才开始救。
                if stuck > 3.5, playingURL.contains("googlevideo"), Tunnel.shared.takeGvResign() {
                    Diag.shared.add("YouTube 出口连片没给字节 → 提前重签（不等满 12 秒）")
                    return .dropped
                }
                if stuck > dropAt {
                    if rl.recentlySeamed(6), stuck <= 40 {
                        // 等这一针接缝过去
                    } else {
                        // 把「谁先断的」写进日志，下一份日志就能一眼分开两种病：
                        // 中继还在收 = 上游没问题、卡在内核解码/消费；
                        // 中继也停了 = 上游或线路的事。
                        let idle = idleNow
                        let idleTxt = idle.isFinite ? String(format: "%.1f", idle) : "∞"
                        let staleTxt = stale.isFinite ? String(format: "%.1f", stale) : "∞"
                        let detail: String
                        if useRelayStats {
                            detail = "中继 \(idleTxt) 秒前还在收上游数据"
                                + " · 上游清单 \(staleTxt) 秒没出新片"
                                + (rl.recentlySeamed(30) ? " · 期间续接过" : " · 期间没续接")
                        } else {
                            detail = (cloudVod ? "云盘点播（不看中继统计）" : "内核直连（不走中继）")
                                + " · 内核缓冲到 \(String(format: "%.0f", engine.bufferedTo)) 秒"
                        }
                        Diag.shared.add("播放位置 \(Int(stuck)) 秒没动 → 判定断流"
                                        + "（\(detail)"
                                        + " · 帧率 \(String(format: "%.1f", engine.vfFps))"
                                        + " · \(engine.buffering ? "在缓冲" : "没缓冲")）")
                        return .dropped
                    }
                }
            }
        }
        return .alive
    }

    private func scheduleRetry(_ ch: ChannelDTO, _ gen: Int) {
        // **165：2 轮 × 12/24 秒 → 5 轮退避 8/16/30/60/120 秒。**
        // 用户报的「播一播就卡住、得自己点换源才回来」，根子在这里：
        // 源站断一下、所有候选都试遍之后，程序只排两轮重试就彻底停住，
        // 之后画面就定在那儿，除非用户自己动手。
        // 现在一直排到 2 分钟一节，源站恢复的绝大多数情况都能自己接回来；
        // 用户换台 / 换源时 playGen 会变，这条循环自己就退出了，不会串台。
        let backoff: [Double] = [8, 16, 30, 60, 120]
        guard retryRound < backoff.count else { return }
        let wait = backoff[retryRound]
        retryRound += 1
        status = "这台这会儿没数据 · \(Int(wait)) 秒后自动重连（第 \(retryRound)/\(backoff.count) 次）"
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
            guard let self, gen == self.playGen else { return }
            // 重试前把这台的判死全清掉，否则还是撞黑名单
            Fast.shared.clearBads(for: ch.id)
            Diag.shared.add("\(ch.name)：自动重连第 \(retryRound) 次（\(Int(wait)) 秒后）")
            await self.run(ch, gen)
        }
    }

    /// 全源都不通时自己去看线上有没有换地址（6 小时最多一次），不用用户手动点「检查更新」
    @discardableResult
    private func maybeRefreshRemote(_ ch: ChannelDTO) async -> Bool {
        guard !refreshing else { return false }
        // 以前这里卡 6 小时：一小时内点十几次都是同一批死地址，用户看到的就是「永远播不出来」。
        // 现在 60 秒冷却 —— 源站一换地址，下一次点开就跟上。
        let since = Date().timeIntervalSince(Prefs.remoteTriedAt)
        guard since > 60 else { return false }
        refreshing = true
        Prefs.remoteTriedAt = Date()
        defer { refreshing = false }
        guard let remote = await SourceRepo.fetchRemote(minVersion: playlist.version) else { return false }
        guard remote.version > playlist.version else { return false }
        playlist = remote
        Diag.shared.add("线上清单已自动更新 v\(remote.version) · \(channels.count) 台")
        return true
    }

    /// 每条 MissAV 片已经重新解析过几轮（132）。
    ///
    /// 131 是 `Set<String>` 永久标记：一轮解析拿到条死地址、播挂了，第二次点开就被
    /// 「这条已经重新解析过了」直接挡回去 —— 132 日志里 RKI 778 就死在这一句上，
    /// 1080P 404、720P 超时之后彻底没路可走。现在给 2 轮机会，15 分钟后重置。
    private var mavResolveRounds: [String: Int] = [:]
    private var mavResolvedAt: [String: Date] = [:]
    /// 每部片上次「强取票」的时刻（162）：3 分钟内不重复开浏览器取同一份清单
    private var mavTicketForcedAt: [String: Date] = [:]
    /// 刚由真浏览器解析并实检通过的地址（132：重开时别再验一遍）
    private var mavJustVerified: [String: Date] = [:]
    private let mavResolveMaxRounds = 2

    private func mavCanResolve(_ id: String) -> Bool {
        if let t = mavResolvedAt[id], Date().timeIntervalSince(t) > 15 * 60 {
            mavResolveRounds[id] = 0
        }
        return (mavResolveRounds[id] ?? 0) < mavResolveMaxRounds
    }
    /// 用线上最新那份里同一个台（先按 id、再按台名）的地址重开。
    /// 地址一个字没变就不重开 —— 重开一遍还是同一条死链，只是让用户多等一轮。

    /// 这条 MissAV 清单现在还活着吗（1 秒级）。本机已经存了这份清单就直接算活着。
    private func mavNeedsResolve(_ ch: ChannelDTO) async -> Bool {
        guard let str = ch.sources.compactMap({ $0.url }).first(where: { !$0.isEmpty }),
              let u = URL(string: str) else { return false }
        // 132 日志：解析完拿着刚验通的地址重开，这里又验一次（4 秒）再报「清单不活」。
        // 两分钟内刚实检过的地址直接算活，别重复验、也别打那条误导人的日志。
        if let t = mavJustVerified[u.absoluteString],
           Date().timeIntervalSince(t) < 120 { return false }
        if PlaylistRelay.shared.hasCachedPlaylist(u) { return false }
        var req = URLRequest(url: u)
        // **140：4 → 8 秒。** 139 真机日志 14:57:09 这 4 秒没等满就判「清单确认超时」，
        // 而同一分钟里设备直连同一台 CDN 拿到过 `200 · 58695 字节 · #EXTM3U`（14:56:22），
        // 台湾直播源也在「连着 3 次没给出结论」—— 那是整条网络在抖，不是清单没了。
        // 这一判的代价太大：它直接引出十几秒的浏览器重解析，还会把整台记成不通。
        req.timeoutInterval = 8
        req.cachePolicy = .reloadIgnoringLocalCacheData
        PlaylistRelay.decorate(&req)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else {
            Diag.shared.add("\(ch.name)：清单确认超时（8 秒）→ 走真浏览器重新解析")
            return true
        }
        let text = String(data: data.prefix(4000), encoding: .utf8) ?? ""
        let ok = (200..<400).contains(http.statusCode) && text.contains("#EXTM3U")
        if ok, let h = u.host { PlaylistRelay.shared.noteMavHostOK(h) }
        if !ok {
            Diag.shared.add("\(ch.name)：清单不活（HTTP \(http.statusCode) · \(data.count) 字节 · \(text.isEmpty ? "非文本" : "无 #EXTM3U")）→ 走真浏览器重新解析")
        }
        return !ok
    }

    /// MissAV 片源地址失效 → 真浏览器重新解析 → 换上新地址再播一次。
    /// 返回 true 表示「已经重开」，调用方直接收手（和网关重问、线上刷新同一套语义）。
    @discardableResult
    private func resolveMavAndReplay(_ ch: ChannelDTO, _ gen: Int) async -> Bool {
        guard let slug = MavResolve.slug(ch.id) else { return false }
        // **1.10.104 / 155：先按「票过期了」处理，强制重取一张票。**
        // 这一步几秒钟、成功率高；而下面那套「满世界找可用清单地址」用的还是原生请求，
        // 拿回来的照样是挑战页 —— 那是二十个版本的死路，只留作第二道。
        status = "片源清单失效，正在重新取（借浏览器身份，几秒）…"
        Diag.shared.add("\(ch.name)：清单失效 → 重新取票")
        // **162：同一部片 3 分钟只强取一次票。**
        // 161 日志 22:31:52 / 22:32:58 / 22:34:06 / 22:35:12 取了四次，每次都是同一份
        // 71896 字节的清单、每轮还占掉 47~50 秒。票从来不是问题，问题在分片那一跳（见 serveMissavSegment）。
        // 再取一遍只会让用户对着黑屏多等一轮，不如把话说明白。
        if let t = mavTicketForcedAt[slug], Date().timeIntervalSince(t) < 180 {
            Diag.shared.add("\(ch.name)：3 分钟内已取过票（清单是好的）· 这次不重复开浏览器，先换别的片源")
            status = "这部这会儿分片取不下来（片源只给页面、不给字节）· 换一部试试，或过几分钟再来"
            return false
        }
        mavTicketForcedAt[slug] = Date()
        if let t = await MavTicket.shared.ensure(slug: slug, force: true) {
            if gen != playGen { return true }
            var nc = ch
            nc.sources.removeAll { MavTicketStore.uuid($0.url ?? "") == MavTicketStore.uuid(t.listURL) }
            nc.sources.insert(SrcDTO(url: t.listURL, label: "票据清单", verified: true), at: 0)
            Fast.shared.clearBads(for: ch.id)
            Diag.shared.add("\(ch.name)：重新取票成功 · 清单 \(t.text.count) 字节 → 重开")
            play(nc)
            return true
        }
        Diag.shared.add("\(ch.name)：重新取票也没成（\(MavTicket.shared.lastWhy)）")
        // 134：这台十分钟内已经证实「连不上源站」，这时再开浏览器重解析一定还是空，
        // 只会让用户干等十几秒。直接给实话，别让他以为是片被删了。
        if let str = ch.sources.compactMap({ $0.url }).first(where: { !$0.isEmpty }),
           let h = URL(string: str)?.host,
           PlaylistRelay.shared.mavHostIsDown(h) {
            Diag.shared.add("\(ch.name)：这台这会儿连不上片源服务器（超时）· 不再开浏览器重解析")
            status = "这台的网络现在连不上片源服务器（超时，不是片被撤）· 换张网或过一会儿再试"
            return false
        }
        guard mavCanResolve(ch.id) else {
            Diag.shared.add("\(ch.name)：这条已经重新解析过 \(mavResolveRounds[ch.id] ?? 0) 轮了，不再重跑")
            return false
        }
        mavResolveRounds[ch.id] = (mavResolveRounds[ch.id] ?? 0) + 1
        mavResolvedAt[ch.id] = Date()
        status = "片源地址失效，正在用真浏览器重新解析（十几秒）…"
        Diag.shared.add("\(ch.name)：清单取不到 → 开真浏览器内核跑片源页重新解析")
        guard let slug = MavResolve.slug(ch.id) else { return false }
        let live = await MavResolve.shared.freshStreams(slug: slug)
        guard !live.isEmpty else {
            // 134：超时 ≠ 撤片。133 一律写「源站可能真没这部了」，
            // 但真机日志里那次是直连 + 3 个家宽出口全超时 —— 片还在，是这台机器网络不通。
            Diag.shared.add("\(ch.name)：重新解析没拿到可播地址（\(MavResolve.shared.emptyReasonText)）")
            status = MavResolve.shared.emptyReasonHint
            // 证实是「网络连不上」就记一笔：十分钟内再点这部/这部所在区，直接给实话不白等
            if MavResolve.shared.lastEmptyWhy == "network",
               let str = ch.sources.compactMap({ $0.url }).first(where: { !$0.isEmpty }),
               let h = URL(string: str)?.host {
                PlaylistRelay.shared.markMavHostDown(h)
            }
            return false
        }
        if gen != playGen { return true }
        if let h = live.first.flatMap({ URL(string: $0)?.host }) {
            // 140：验通了就是这台的活证据，先把「整台不通」清掉
            PlaylistRelay.shared.noteMavHostOK(h)
        }
        var nc = ch
        // **验通的全部塞进去（132）**：第一条起播，剩下的当兜底候选。
        // 131 只塞一条，那条 404 之后就只剩老清单里那条死链，来回跳两次直接判死。
        for u in live { mavJustVerified[u] = Date() }
        var srcs: [SrcDTO] = live.map { SrcDTO(url: $0, label: "重新解析", verified: true) }
        // **140：片单里存的那条原地址排第一。**
        // 它是历史真地址：真机 14:56:22 预检就是拿这条拿到 `200 · 58695 字节 · #EXTM3U` 的。
        // 而重新解析现拼的那三条（同一 uuid 的 1080p/720p/480p）是**猜**出来的路径，全超时。
        // 先给真地址一个机会，再给猜出来的，别让猜的挡在前面。
        let liveSet = Set(live)
        let olds = ch.sources.filter { !liveSet.contains($0.url ?? "") }
        if let i = olds.firstIndex(where: { !($0.url ?? "").isEmpty }) {
            srcs.insert(olds[i], at: 0)
            srcs.append(contentsOf: olds.enumerated().filter { $0.offset != i }.map { $0.element })
        } else {
            srcs.append(contentsOf: olds)
        }
        nc.sources = srcs
        Fast.shared.clearBads(for: ch.id)
        Diag.shared.add("\(ch.name)：重新解析到 \(live.count) 条能播清单（先播 \(live[0].prefix(72))）→ 重开")
        play(nc)
        return true
    }

    @discardableResult
    private func refreshThenReplay(_ ch: ChannelDTO, _ gen: Int) async -> Bool {
        guard await maybeRefreshRemote(ch) else { return false }
        guard gen == playGen else { return true }
        guard let fresh = channels.first(where: { $0.id == ch.id })
                ?? channels.first(where: { $0.name == ch.name }) else { return false }
        let oldURLs = Set(ch.sources.compactMap { $0.url })
        let newURLs = Set(fresh.sources.compactMap { $0.url })
        guard oldURLs != newURLs || (fresh.gw ?? "") != (ch.gw ?? "") else {
            Diag.shared.add("\(ch.name)：线上清单没换地址，不原地空转")
            return false
        }
        Fast.shared.clearBads(for: ch.id)
        status = "线上已换地址，按最新源重开"
        Diag.shared.add("\(ch.name)：线上地址有变化，按最新源重开")
        play(fresh)
        return true
    }

    /// 候选线路（顺序就是优先级）：
    /// 1. 网关此刻解析好的直链（少了 302 一跳，实测首字节 0.06~0.26 秒）
    /// 2. 清单里当天实测过的直链；标了「待测」的垫到最后
    /// 3. 网关动态入口（网关自己 302 到当前有效地址）—— 兜底，**永远不空**
    ///
    /// 三条铁律（都是这轮踩出来的）：
    /// · 动态入口不受黑名单约束：成人区 32 台每台只有一个入口，过滤掉就是「没有可用地址」；
    /// · 不为解析把用户挂住：以前最多等 1.2 秒，成人线实测网关 0.9~8.9 秒，等于白等；
    /// · 候选永远不该为空：只要这台有网关号，就一定有一条入口可试。
    /// 辽宁这批裸流全是坏的（10 秒只解出 78 帧 / 该 250 帧），清单已按实测质量重排；花屏的排最后。
    /// 这台清单自己的源顺序（去重、去掉空地址、网关入口垫在最后）。
    /// 界面上的「第 x/y 条」和「换源」的先后都按它算 —— 不受起播时的探活/测速重排影响。
    private static func canonicalOrder(_ ch: ChannelDTO) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for s in ch.sources {
            guard let u = s.url, !u.isEmpty else { continue }
            // **2026-12-25 · 真机日志实锤的「一按换源就断流」**
            //
            // 清单里 YouTube 那批写死的直链是「刷清单那一刻」的快照，自带 `/expire/` 到期时间。
            // 起播路径（candidates）早就会跳过它们，可**换源这条路径用的是 canonicalOrder，
            // 完全没过滤** —— 于是用户按一下「换源」，游标正好落到那条几小时前就过期的地址上，
            // 中继拉它拿 403 → 502，日志里就是：
            //   换源 → 清单第 1/2 条 → 起播 …/expire/1798129331/…（16:22 就过期了）→ 内核 502 → 断流
            // 这条现在直接不进换源序列；YouTube 台的真实地址由网关现签补进来。
            if let left = GwResolver.linkRemaining(u), left < 300 { continue }
            if seen.insert(u).inserted { out.append(u) }
        }
        if let gw = ch.gw, !gw.isEmpty, seen.insert(gw).inserted { out.append(gw) }
        return out
    }

    private func candidates(_ ch: ChannelDTO, cloudFetch: Bool = true) async -> [String] {
        var out: [String] = []
        var seen = Set<String>()

        func push(_ raw: String?, force: Bool = false) async {
            guard var u = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty else { return }
            // 4K 新片区：清单里只写磁力指纹 `vmg:<infohash>`。
            // 有自建播放入口就照旧拼上去；没填的话走 App 自带的磁力引擎：
            // 本机起任务 → 等元数据 → 走中继 `/bt/<infohash>` 按 Range 边下边播。
            if u.hasPrefix("vmg:") {
                let ih = String(u.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                guard ih.count == 40 else { return }
                // 自带引擎优先：不需要任何外部服务，点开就在本机起任务边下边播。
                // 起不来（极端网络把 BT 全封死）才退回到设置里自建的播放入口。
                status = "正在连片源 …(首次 5~30 秒,进度在 设置→播放自检)"
                // 20 秒太短：4K 种子做种的人少，实测常在 25~40 秒才凑够 peer 拿到元数据。
                // 等的时候引擎每 1.5 秒往日志里写一行（连了几个 peer / 下了多少），
                // 失败也能说清是「没人做种」还是「网络封了 BT」。
                // **用户路径**：给足 60 秒，且不受预热失败冷却/预热排队影响（1.10.48）。
                // 以前这里和预热共用一套预算：预热 20 秒判死，用户 12 秒后点开，
                // 拿到的就是那句「这轮没连上片源」—— 人已经连上了（peers=1 seeds=1）。
                // **钉住这一部（1.10.49）**：用户点开的这条从这一刻起不参与池子淘汰，
                // 后面「滚到哪预热哪」起多少部都挤不掉它（1.10.48 日志 12:30:24 torrent closed）。
                MagnetEngine.shared.setPinned(ih)
                let ok = await MagnetEngine.shared.prepareUserAsync(ih, wait: 60)
                if ok {
                    // 元数据到了 ≠ 有数据。真机日志（1.10.43/94）：peers=0 时播放器干等 20 秒，
                    // 最后只弹一句「报错 loading failed」，用户完全看不出是网络把 BT 掐了。
                    // 这里先量最多 8 秒：有字节进来立刻起播（本来就快的片不会多等），
                    // 一个字节都没有就直接说清原因、给下一步，别让他白等那一轮。
                    let warm = await withCheckedContinuation { (c: CheckedContinuation<(kb: Int, kbps: Int, peers: Int), Never>) in
                        DispatchQueue.global(qos: .userInitiated).async {
                            c.resume(returning: MagnetEngine.shared.warmup(ih, wait: 8))
                        }
                    }
                    if warm.kb == 0 && warm.peers == 0 {
                        Diag.shared.add("磁力片 8 秒零字节 · \(ih.prefix(8)) · peers=0 · 直连")
                        MagnetEngine.shared.stop(ih)
                        status = "这部片连不上做种的人（这张网封 P2P）· 换一部更热的新片"
                        return
                    }
                    let need = MagnetEngine.shared.needKBps(ih)
                    if MagnetEngine.shared.prewarmed(ih) {
                        // 预热到位：首段已在本地，起播靠的是本地字节，不拿「此刻速率」判生死。
                        Diag.shared.add("磁力起播 \(ih.prefix(8)) · 已下 \(warm.kb)KB（预热到位，直接起播）· peers=\(warm.peers)")
                    } else {
                        Diag.shared.add("磁力起播 \(ih.prefix(8)) · 已下 \(warm.kb)KB · 实测 \(warm.kbps)KB/s · 需要≈\(need)KB/s · peers=\(warm.peers)")
                        if warm.kbps > 0 && warm.kbps < need / 3 {
                            Diag.shared.add("磁力速度不够 \(ih.prefix(8)) · 实测 \(warm.kbps)KB/s 只有需要的三分之一，播起来会缓冲")
                        }
                    }
                    status = "片源已连上 · 起播中…"
                    u = "http://127.0.0.1:\(PlaylistRelay.shared.port)/bt/\(ih)"
                    startMagnetWatch(ih)
                } else {
                    let svc = Prefs.vmgPlayService
                    guard !svc.isEmpty else {
                        let why = MagnetEngine.shared.lastFailReason
                        // 一次失败只留一行（以前 prepare 里打一条、这里一条、外层再一条，
                        // 同一件事刷三遍，真正的线索反而被淹）。
                        Diag.shared.addThrottled("磁力片没起来（元数据没到）：\(ih.prefix(8)) · \(why)",
                                                 key: "mag.fail.\(ih.prefix(8))", seconds: 20)
                        status = why.contains("peers=0")
                            ? "这条片源连不上做种的人 · 换一部试试"
                            : "这部片暂时取不到片源 · 换一部试试"
                        return
                    }
                    u = svc.hasSuffix("/") ? svc + "v/" + ih : svc + "/v/" + ih
                }
            }
            if u.hasPrefix("https://") && u.contains("ezzgz.cn") {
                u = "http://" + String(u.dropFirst(8))
            }
            guard u.hasPrefix("http://") || u.hasPrefix("https://") else { return }
            // 解析接口（YouTube 那条 JSON 查询地址）永远不是媒体流：拿它起播只能白等一轮，
            // 十秒后 `Failed to recognize file format` 断流。清单/候选/缓存三层都得挡。
            if GwResolver.isGatewayEndpoint(u) { return }
            if seen.contains(u) { return }
            // 直链自己写着到期时间（googlevideo 的 /expire/）：已过期或 5 分钟内就到期，
            // 拿它起播只会先黑一段再跳。直接跳过 —— 新的那条由上面的网关解析补进来。
            if let left = GwResolver.linkRemaining(u), left < 300 { return }
            if !force && !Net.isDynamic(u) && Fast.shared.isBad(u) { return }
            seen.insert(u)
            out.append(u)
        }

        // 1 网关解析好的直链。
        //   以前这里是「有缓存就用，没有就只丢个后台任务、不阻塞」——第一次点开缓存必定空，
        //   于是直接滑到清单里那条写死的直链上。而 YouTube 那批直链 6 小时就作废：
        //   23 点以后再点就是黑屏等超时，用户看到的就是「还得有人刷清单」。
        //   现在：YouTube 台必须等一次现签（正常 0.2~0.5 秒，超时封顶 4 秒），
        //   拿到的就是此刻有效的直链；真解析不到才退回清单直链（且过期的那条已被跳过）。
        if let gw = ch.gw, !gw.isEmpty {
            if GwResolver.isYouTube(gw) {
                // **1.10.70 / 121：预签/上一轮留下的直链超过 5 分钟就当没有，现问一次。**
                // 120 日志：东森新闻拿预签的那条起播，4.5 秒没出画；丢掉重签后 1.2 秒就出画面。
                // 这种「手里那条看着还能用、其实已经不通」的旧链，点开前先丢掉，别白等。
                GwResolver.shared.dropStale(gw, maxAge: 300)
                // **YouTube 台：签之前先确认这条不是「收尾清单」（2026-12-25）**
                // 清单里那条直链过期后，接口仍可能给一份带 ENDLIST 的旧场次：
                // 探活 200、首帧也出，播完那几片就定住 —— 用户自检里
                // TVBS新闻 / 台视新闻 / TVBS选新闻 三台就是这个现象。
                // resolvePlayable 会判一次，是收尾清单就丢掉重签；5 分钟内只判一次。
                if let u = await GwResolver.shared.resolvePlayable(gw, seconds: 4) {
                    await push(u)
                }
                // 都拿不到时不再退回清单里那条（它已被上面按 /expire/ 过滤掉）
            } else if let c = GwResolver.shared.cached(gw) {
                await push(c)
            } else if GwResolver.isYouTube(gw), let u = await GwResolver.shared.resolveWithin(gw, seconds: 4) {
                // 只对 YouTube 台在这里等：它那条必须现签，等 0.2~0.5 秒换来「点开不黑」。
                // 台湾/成人那些 gw 是另一套入口（老的 live.php 早已不通），绝不能在这里等，
                // 否则每台都要白挂 4 秒 —— 那是拿别的区的速度换 YouTube。
                await push(u)
            } else {
                Task { _ = await GwResolver.shared.resolve(gw) }
            }
        }

        // 2 清单直链：已验/实测优先，标「待测」的垫后（那是没验证过的，先别拿它当第一条）
        var ranked: [(url: String, rank: Int, idx: Int)] = []
        // 115 云盘：先把 `c115:<pickcode>` 换成能播的地址（原档 4K 优先，退转码 1080P）。
        // 一次网络请求，放循环外，别每条源重复解。
        var cloudList: [String] = []
        for s in ch.sources {
            guard let raw = s.url?.trimmingCharacters(in: .whitespacesAndNewlines),
                  raw.hasPrefix("c115:") else { continue }
            let pc = String(raw.dropFirst(5))
            // **这一条要 4K 档（2026-12-31 用户指定）**
            // 只有清单明确标了 `"k4": true` 的那部才记 —— 不看 label。
            // 115 区里一堆源的 label 本来就写着「115 云盘 · 4K」，那是"盘里有 4K 原档"的意思，
            // 不是"要按 4K 播"；照 label 泛化会把整片区推到 7.5Mbps，网一抖全转圈。
            if s.k4 == true {
                Prefs.markPick4K(pc)
                Diag.shared.addThrottled("这部片指定 4K 档 · \(pc.prefix(8)) · 中继按 3840×2160 给",
                                         key: "c115.k4.\(pc)", seconds: 30)
            }
            if cloudFetch {
                status = "正在取云盘片源 …"
                cloudList = await C115.playURLs(pickcode: pc)
                if cloudList.isEmpty {
                    Diag.shared.add("115 云盘这条没取到片源 · 退回磁力/直链")
                } else {
                    Diag.shared.add("115 云盘片源待播 · \(pc.prefix(8)) · \(cloudList.count) 条候选（转码清单优先，原档兜底）")
                }
            } else if let h = C115.hlsURL(pc) {
                // **预热一律不发请求。**
                // 真机 102 日志 15:00:16~15:00:28 里刷了上百条「115 云盘片源待播」——
                // 那是预热对列表里每一行都去调了一次 files/video（一屏几十行 × 几个区），
                // 115 立刻当刷接口限流，等用户真点开那一下正撞在 403 上。
                // master 地址本来就是固定的（`/api/video/m3u8/<pickcode>.m3u8`），
                // 预热只需要知道「有这么一条能播的」，用不着去换真地址。
                cloudList = [h]
            }
            break
        }
        for (i, s) in ch.sources.enumerated() {
            guard let raw = s.url?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
            // 115 云盘：排在最前 —— 原档(4K)比转码清单再前一条靠前，原档不通会自动落到转码那条，
            // 都不通才继续往下走磁力/直链（那几条照旧在）。
            if raw.hasPrefix("c115:") {
                for (k, c) in cloudList.enumerated() {
                    ranked.append((c, -2 + k, i))
                }
                continue
            }
            // 本机没有 IPv6 就别拿它的地址去撞：连不上还白占一截超时
            if s.ipv6 == true && !Net6.available { continue }
            let label = s.label ?? ""
            let rank: Int
            if s.ipv6 == true {
                rank = 1                      // 有 IPv6 时正常参与，实测过的直链仍排它前面
            } else if s.probe == true || label.contains("未实测") || label.contains("待测") {
                // 注意顺序：「未实测」里含着「实测」两个字，必须先判它，
                // 否则这种从没验证过的源会被当成实测源排到第一位 —— 点开就是一整段黑等。
                rank = 2
            } else if label.contains("已验") || label.contains("实测") || label.contains("网关直链") || label.contains("网关入口") {
                rank = 0
            } else {
                rank = 1
            }
            // 花屏的源再往后放一格：用户宁可换一条慢的，也不要满屏绿块
            let q = Fast.shared.isBadQuality(raw) ? 10 : 0
            // 薄清单（只剩 2~3 片）播十秒就过期、时间戳一跳就顿，和花屏同等靠后
            let tn = Fast.shared.isThin(raw) ? 9 : 0
            ranked.append((raw, rank + q + tn, i))
        }
        var plain = ranked
            .sorted { a, b in a.rank == b.rank ? a.idx < b.idx : a.rank < b.rank }
            .map { $0.url }

        for u in plain { await push(u) }

        // 3 网关动态入口：兜底，不受黑名单约束，保证「有网关号就一定有条路可试」
        //   YouTube 台除外：它那条「入口」是解析库的一条 JSON 查询地址，
        //   拿它当媒体地址起播只会拉到一坨文本，白占一轮候选。
        if let gw = ch.gw, !GwResolver.isYouTube(gw), let line = GwResolver.shared.longLine(gw) {
            await push(line, force: true)
        }

        // 全被黑名单过滤光了（同一台反复失败）→ 忽略黑名单重铺一遍，绝不返回空
        if out.isEmpty {
            // **115 云盘必须先铺现取回来的地址（1.10.129 / 181）。**
            // 原来这里直接 `push(raw)`，而 raw 是 `c115:<pickcode>` 这种**不是媒体地址**的字符串，
            // 一进去就被 `u.hasPrefix("http")` 那道 guard 丢掉 —— 于是 115 台在
            // 「候选被黑名单过滤光」这一刻必然返回空，界面上就是
            // 「清单里真没有源（这台本来就没配），不空转」，可它明明有源。
            for c in cloudList { await push(c, force: true) }
            for src in ch.sources {
                guard let raw = src.url, !raw.hasPrefix("c115:") else { continue }
                await push(raw, force: true)
            }
            if let gw = ch.gw, !GwResolver.isYouTube(gw), let line = GwResolver.shared.longLine(gw) {
                await push(line, force: true)
            }
        }

        // 避免无限长：最多 6 条
        return Array(out.prefix(6))
    }
}
