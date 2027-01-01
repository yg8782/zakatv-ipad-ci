import SwiftUI
import AVFoundation
import UIKit
import ImageIO
import UniformTypeIdentifiers

@main
struct ZakaTVApp: App {
    init() {
        // 写一个对端已经关掉的 socket 会触发 SIGPIPE —— iOS 上默认动作是**直接杀进程**，
        // 没有任何日志、没有崩溃栈，用户看到的就是「点开台闪一下 App 就没了」。
        // 本机中继给播放器送分片时，换台 / 超时跳源都会让内核先把连接掐掉，
        // 中继还在往那条连接上写几 MB 的分片 → 必中。整个进程忽略 SIGPIPE，
        // 之后 send 只会返回 -1（EPIPE），由我们自己的代码收尾。
        _ = signal(SIGPIPE, SIG_IGN)
        // 封面缓存放大：默认 URLCache 只有几 MB 内存 + 几十 MB 磁盘，滚两屏就丢光，
        // 每次回滚都重新下载、重新等。这里给到 128MB 内存 / 1GB 磁盘，
        // 除了包里内置的那批（欧美中文区 199 张），其余区的封面第二次打开就是本地命中。
        URLCache.shared = URLCache(memoryCapacity: 128 * 1024 * 1024,
                                   diskCapacity: 1024 * 1024 * 1024,
                                   directory: FileManager.default
                                       .urls(for: .cachesDirectory, in: .userDomainMask)[0]
                                       .appendingPathComponent("covercache"))
        // YouTube 那批台家里直连到不了 googlevideo，隧道必须先就绪（本地 SOCKS5，
        // 只对 googlevideo/youtube 的地址生效，其它区一行都不碰）。
        AppConfig.loadPersisted()
        Tunnel.shared.start()
        AppConfig.loadBundled()
        // 每次启动写一行横幅：日志里没有这行，说明装的还是旧包（旧包磁力片只会提示去填播放服务地址）。
        // **151 启动要先清旧铺法键**：147 及以前那个全局 `video.fitmode` 会把
        // 「铺满/拉伸」永久带到每一个没单独设过的台（见 Prefs.legacyFramingKeys）。
        let clearedFraming = Prefs.migrateFramingOnce()
        Diag.shared.add("启动 · \(Diag.shared.versionLine) · 216 直播缓冲 45 秒 / 起播点 3 片 / 缓冲回填等待 1.2 秒（卡顿三处根因）· 封面标题带裁切 + 中等两列 · MissAV 整条链改由页面身份接管（165）：①取票那个网页真的挂进窗口（2×2 透明）—— 以前没挂窗口，页面一直是 document.hidden，Cloudflare 的挑战跑不完，表现就是「一直验证 / 取票超时」；②分片本机缓存 + 起播先抢 6 片、播放中每片再抢后面 5 片，命中直接给内核，不再每片等一圈；③某台主机原生取片被挡一次，这台之后全部直接走页面身份，不再每片白等 2.5 秒；④页面代取上限 3.5MB → 12MB（1080p 一片 2~4MB，以前一半的片直接超上限被判 502）；⑤取票成功顺手跑一遍「清单→首片」整链自检，日志里一行看清哪层通、哪层断 · 172：铺满/拉伸三档恢复生效（osd-dimensions 是整数像素，改用 getNum 两格式读，171 三档全读成 0 所以点了不动） + 云盘点播/暂停不再被 8 秒计时器误杀（帧号推进也算活、暂停跳过判定并推平时钟，点播门槛 18 秒） + kstv/松视面板型 HLS 起播不再 4 秒判死 + HLS 清单读到底不再打断内核 + 磁力直连连续 3 个种子 0 peer 自动切隧道出口 + 星球级清理 93 条源站级死源（清单 v221） + 单片 4K：Stunning Mylf Is Horny 走 3840×2160，并自动下到下载专区 + 下载专区加删除按钮（卡片垃圾桶 / 已存列表逐行删 / 全部删除）")
        MainThreadWatchdog.shared.start()
        let s = AVAudioSession.sharedInstance()
        // 先按播放模式要；个别系统上 moviePlayback + AirPlay 会被拒，
        // 拒了以前整段 catch 掉、会话根本没激活 —— 表现就是「有的台没声音」。
        do {
            try s.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        } catch {
            do {
                try s.setCategory(.playback, mode: .default)
            } catch {
                Diag.shared.add("音频会话设置失败：\(error.localizedDescription)")
            }
        }
        do {
            try s.setActive(true)
        } catch {
            Diag.shared.add("音频会话激活失败：\(error.localizedDescription)")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(.dark)
                // **从外面打开影片（1.10.129 / 181）。**
                // 这是本地导入的第二条路，不依赖文件选择器：
                // 在「文件」App 里长按一部片 → 共享 → ZakaTV，直接收进本地影片区。
                // 选择器那条哪天再被系统拦，用户也还有这一条能走。
                .onOpenURL { url in
                    guard url.isFileURL else { return }
                    Diag.shared.add("本地影片 · 从外部打开 · \(url.lastPathComponent)")
                    Task { @MainActor in await LocalVault.shared.add(urls: [url]) }
                }
        }
    }
}

struct RootView: View {
    @StateObject private var store = LiveStore()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showLists = true
    @State private var showSettings = false
    @State private var showDiag = false
    @State private var passAsk: GroupDTO? = nil
    @State private var passWrong = false
    /// 女优专区展开时把左栏让宽（136）——海报墙要用上「最大尺寸」
    @State private var actorWallOpen = false

    var body: some View {
        // 画面拿满整块屏幕，列表改成浮在上面的抽屉。
        //
        // 这是「下面一大片黑」的真病根：以前左右两栏是写在 HStack 里的兄弟视图，
        // 侧栏 172 + 频道列 288 + 两条分割线，一共吃掉 462pt 宽度。
        // iPad 横屏是 1024×768（4:3），播放区就剩 562×768 的竖条；
        // 16:9 的直播流按等比塞进这个竖条 → 562×316，上下各空 226pt，
        // **整个播放区 59% 是黑的**，画面还被顶在上半截（下半截全黑）。
        // 现在列表浮层不占宽度，播放区就是整屏 1024×768，16:9 只留 96pt 的上下边。
        GeometryReader { geo in
        // **136：两个宽度都改成跟着内容走。**
        // 用户原话：「女优海报尺寸还是小必须要最大的尺寸」「成人A片区所有图标及内置的片子封面
        // 尺寸必须要最大而且清晰」。原来左栏死 220、频道列死 288 —— 这就是海报一格只有 96pt、
        // 封面卡只有 148~208pt 的硬顶，字号怎么调都显小。
        // 现在：女优专区展开时左栏让到 420；点播封面区时频道列让到 540。
        // 两个都夹在屏幕宽度的比例内，iPad 竖屏（768）也不会溢出。
        let sideW: CGFloat = min(actorWallOpen ? 420 : 264, geo.size.width * 0.56)
        let chW: CGFloat = min(store.isPosterZone ? 540 : 320,
                               max(236, geo.size.width - sideW - 2))
        ZStack(alignment: .topLeading) {
            PlayerPane(store: store, showLists: $showLists)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if showLists {
                HStack(spacing: 0) {
                    // 133：左栏 172 → 220；136：220 → 264，女优专区展开时 420（见上面 sideW）。
                    Sidebar(store: store, showSettings: $showSettings,
                            actorWallOpen: $actorWallOpen, onGroup: openGroup)
                        .frame(width: sideW)
                    Divider().background(Color(white: 0.18))
                    ChannelList(store: store)
                        .frame(width: chW)
                }
                .frame(maxHeight: .infinity)
                .background(Color.black.opacity(0.97))
                .overlay(alignment: .trailing) {
                    Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1)
                }
                .transition(.move(edge: .leading))
                .zIndex(3)
            }

            // **外链播放提示（1.10.102 / 153）**
            // MissAV 点开是跳到系统浏览器，App 这边得有一句话说清"人不在我这了"，
            // 否则用户回到 App 只看到原封不动的封面墙，会以为点空了。7 秒自己消失。
            if let tip = store.externalTip {
                VStack {
                    HStack(spacing: 9) {
                        Image(systemName: "safari.fill")
                            .font(.system(size: 15))
                        Text(tip)
                            .font(.system(size: 13))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Button { store.externalTip = nil } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .semibold))
                                .padding(4)
                        }
                        .buttonStyle(.plain)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color(red: 0.13, green: 0.36, blue: 0.58).opacity(0.96))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.6))
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    Spacer()
                }
                .zIndex(20)
                .transition(.move(edge: .top).combined(with: .opacity))
                .allowsHitTesting(true)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: store.externalTip)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black)
        .ignoresSafeArea(.keyboard)
        .onChange(of: store.current?.id) { _ in
            // 选中一台就收起抽屉，画面立刻占满整屏；要看列表点右上角那颗按钮
            if showLists { withAnimation(.easeInOut(duration: 0.18)) { showLists = false } }
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(store: store)
        }
        // 自检别再藏进设置里兜圈子：播放区右上角一颗按钮直接开。
        .onReceive(NotificationCenter.default.publisher(for: .zakaShowDiag)) { _ in
            showDiag = true
        }
        .sheet(isPresented: $showDiag) {
            SelfCheckSheet(store: store)
        }
        // 回到前台就对一次线上清单：以前只在启动拉一次，App 一直挂着不退出，
        // 线上发了新分区也永远看不到（这就是「没看见新开的区」的根因）。
        .onChange(of: scenePhase) { ph in
            guard ph == .active else { return }
            Task { @MainActor in
                let msg = await store.syncPlaylist()
                if msg.hasPrefix("已更新") { Diag.shared.add(msg) }
            }
        }
        .sheet(item: $passAsk, onDismiss: { passWrong = false }) { g in
            PasswordSheet(groupName: g.name, wrong: $passWrong) { pw in
                if pw == Prefs.adultPass {
                    store.adultUnlocked = true
                    store.selectGroup(g.id)
                    passAsk = nil
                    passWrong = false
                } else {
                    passWrong = true
                }
            }
        }
    }

    private func openGroup(_ g: GroupDTO) {
        if g.id.hasPrefix("adult"), !store.adultUnlocked, !Prefs.adultPass.isEmpty {
            passAsk = g
            return
        }
        if g.id.hasPrefix("adult") { store.adultUnlocked = true }
        store.selectGroup(g.id)
    }
}

// MARK: - 左栏

struct Sidebar: View {
    @ObservedObject var store: LiveStore
    @Binding var showSettings: Bool
    /// 女优专区展开时置真，RootView 据此把左栏放宽（136）
    @Binding var actorWallOpen: Bool
    let onGroup: (GroupDTO) -> Void

    /// 展开着的「大区」（现在只有成人A片区）
    @State private var openSections: Set<String> = []

    /// 大区搜索框的内容（成人A片区这一层直接搜片名/番号）
    @State private var sectionQuery: String = ""

    /// 没有大区归属的分区：直接摆左栏顶层（直播那批）
    private var plainGroups: [GroupDTO] {
        store.groups.filter { $0.section == nil }
    }

    /// 有大区归属的分区：按清单里的顺序聚成「大区 → 分区」。
    /// 8 大系列 + 8 个女优 + LTX + 欧美中文 = 19 行，全平铺在左栏要翻半屏才到底。
    private var sections: [(name: String, groups: [GroupDTO])] {
        var order: [String] = []
        var map: [String: [GroupDTO]] = [:]
        for g in store.groups {
            guard let s = g.section, !s.isEmpty else { continue }
            if map[s] == nil { order.append(s) }
            map[s, default: []].append(g)
        }
        return order.map { (name: $0, groups: map[$0] ?? []) }
    }

    @ViewBuilder
    private func groupRow(_ g: GroupDTO) -> some View {
        Button {
            onGroup(g)
        } label: {
            HStack(spacing: 9) {
                if let poster = g.image {
                    // 女优专区（132）：官网那张竖版女优海报，按官网原比例摆，不裁不拉
                    // 136：42/46 → 66/74（左栏也放宽了，图标跟着放到最大）
                    // **148：`.id(poster)` 是关键。** ActorPoster 把图存在 `@State` 里、
                    // 只在 init 时读一次 —— SwiftUI 复用同一个位置的视图时不会再跑 init，
                    // 于是换区之后**图还是上一个女优那张**（名字和部数换了，脸没换）。
                    // 用 raw 当身份，图一变视图就重建。
                    ActorPoster(raw: poster, width: store.groupId == g.id ? 74 : 66)
                        .id(poster)
                } else if g.logo != nil {
                    // 8 大系列区：显示品牌官网的英文 logo（1.10.75 / 126）
                    // 136：25/28 → 34/38，宽字标不再被压扁
                    SeriesLogo(raw: g.logo, height: store.groupId == g.id ? 38 : 34)
                        .id(g.logo ?? "")
                } else {
                    Text(g.id.hasPrefix("adult") ? "🔞" : icon(g.id))
                        .font(.system(size: 27))
                        .frame(width: 32)
                }
                VStack(alignment: .leading, spacing: 2) {
                    if g.logo == nil {
                        Text(g.name)
                            .font(.system(size: 15, weight: store.groupId == g.id ? .bold : .regular))
                            .lineLimit(1)
                    }
                    Text(g.id.hasPrefix("vmg_") || g.id == LocalVault.groupId
                         ? "\(g.channels.count) 部" : "\(g.channels.count) 台")
                        .font(.system(size: 10.5))
                        .foregroundColor(.gray)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(store.groupId == g.id ? Color(red: 0.22, green: 0.09, blue: 0.14) : Color.clear)
            .cornerRadius(8)
            .foregroundColor(store.groupId == g.id ? .white : .init(white: 0.82))
        }
        .buttonStyle(.plain)
    }

    /// 大区标题：点一下展开/收起下面的分区。默认收着，省地方；
    /// 当前正在看的台属于这个区时自动展开（不然一开 App 找不到自己看到哪了）。
    @ViewBuilder
    private func sectionBlock(_ sec: (name: String, groups: [GroupDTO])) -> some View {
        let open = openSections.contains(sec.name)
        let total = sec.groups.reduce(0) { $0 + $1.channels.count }
        Button {
            if open { openSections.remove(sec.name) } else { openSections.insert(sec.name) }
        } label: {
            HStack(spacing: 8) {
                Text("🔞").font(.system(size: 30))
                VStack(alignment: .leading, spacing: 2) {
                    Text(sec.name).font(.system(size: 17, weight: .bold)).lineLimit(1)
                    Text("\(sec.groups.count) 个分区 · \(total) 台")
                        .font(.system(size: 11)).foregroundColor(.gray)
                }
                Spacer(minLength: 0)
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 12)).foregroundColor(.gray)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(red: 0.13, green: 0.10, blue: 0.13))
            .cornerRadius(8)
            .foregroundColor(.init(white: 0.9))
        }
        .buttonStyle(.plain)
        if open {
            // **大区搜索（1.10.65 / 116）**：用户要的是「在成人A片区这一层就能搜」，
            // 而不是先进某个分区再翻封面。这里输入即切到聚合视图，19 个分区一起搜。
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11)).foregroundColor(.gray)
                TextField("搜整个\(sec.name) · 片名 / 番号", text: $sectionQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .autocorrectionDisabled(true)
                    .onChange(of: sectionQuery) { v in
                        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !t.isEmpty else { return }
                        store.search = t
                        if store.groupId != LiveStore.sectionGroupId || store.sectionScope != sec.name {
                            store.selectSection(sec.name)
                        }
                    }
                if !sectionQuery.isEmpty {
                    Button {
                        sectionQuery = ""
                        if store.groupId == LiveStore.sectionGroupId { store.search = "" }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11)).foregroundColor(.gray)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(white: 0.16))
            .cornerRadius(8)
            .padding(.leading, 10)

            // **133：女优专区改成官网那种海报墙。**
            // 用户原话：「以前是海报+女优名，改成用官网女优海报墙的海报展示，
            // 因为那海报上每个女优都带名字，看起来更方便」。
            // 名字在打包时已经烧进海报本身（Resources/actors_a），所以这里只负责排成墙：
            // 一行三张，一眼一张脸一个名字，不用再去旁边小字里对是谁。
            let actors = sec.groups.filter { $0.id.hasPrefix("vmg_a_") }
            let others = sec.groups.filter { !$0.id.hasPrefix("vmg_a_") }
            if !actors.isEmpty {
                Text("女优专区 · \(actors.count) 位")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(Color(white: 0.60))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 12)
                    .padding(.top, 6)
                actorWall(actors).padding(.horizontal, 10)
            }
            ForEach(others) { g in
                groupRow(g).padding(.leading, 10)
            }
        }
    }

    /// 女优海报墙（133 起；136 放到最大）
    ///
    /// 133：一行两张、每格约 96pt（220 宽左栏）—— 用户看了两版都说「海报尺寸还是小」。
    /// 136：左栏在女优专区展开时让到 420，这里改成自适应，每格落在 190pt 上下
    /// （420 - 左右边距 20 - 列间距 10 → 每格约 195pt，是 133 的两倍宽、四倍面积）。
    /// 屏幕窄的时候自动降列，不会把海报挤成一条。
    private func actorWall(_ list: [GroupDTO]) -> some View {
        // **150：一位女优一行（用户要求）。**
        // 用户原话：「女优区也应是这样一个女优海报占一行，这样看着方便」。
        // 133 是一行两张、136 改成自适应（每格约 195pt）。现在固定单列：
        // 左栏让宽到 420，海报占满一整行（约 400pt 宽，按官网 150:256 → 约 400×680），
        // 一张脸一个名字，一行只看一个人。
        LazyVGrid(columns: [GridItem(.flexible(minimum: 160), spacing: 0)],
                  spacing: 16) {
            ForEach(list) { g in
                Button { onGroup(g) } label: {
                    VStack(spacing: 5) {
                        ActorPoster(raw: g.image ?? "", width: nil)
                        Text("\(g.channels.count) 部")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(store.groupId == g.id ? .white : Color(white: 0.66))
                            .lineLimit(1)
                    }
                    .padding(4)
                    .background(store.groupId == g.id
                                ? Color(red: 0.24, green: 0.10, blue: 0.15) : Color.clear)
                    .cornerRadius(11)
                }
                .buttonStyle(.plain)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text("ZakaTV").font(.system(size: 21, weight: .heavy))
                Text("iPad · 直播盒子").font(.system(size: 10)).foregroundColor(.gray)
                // 把清单版本摆在脸上：以后「改了我看不到」一眼就能定位是没拉到新清单
                Text("清单 v\(store.playlist.version) · \(store.groups.count) 个区 · \(store.playlistIsRemote ? "线上" : "自带")")
                    .font(.system(size: 9))
                    .foregroundColor(.init(white: 0.55))
            }
            .padding(.horizontal, 12)
            .padding(.top, 16)
            .padding(.bottom, 10)

            ScrollView {
                VStack(spacing: 3) {
                    // **首页（145）**：一开 App 就停在这儿，手点也能回来。
                    // 以前启动直接落进上次那个区（首次默认「台湾频道」），
                    // 用户没点就看到满屏台 —— 现在这一行是唯一能回干净的入口。
                    Button {
                        store.goHome()
                    } label: {
                        HStack(spacing: 9) {
                            Text("🏠").font(.system(size: 15))
                            Text("首页").font(.system(size: 15, weight: store.atHome ? .bold : .regular))
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(store.atHome ? Color(red: 0.22, green: 0.09, blue: 0.14) : Color.clear)
                        .cornerRadius(8)
                        .foregroundColor(store.atHome ? .white : .init(white: 0.82))
                    }
                    .buttonStyle(.plain)

                    ForEach(plainGroups) { g in
                        groupRow(g)
                    }
                    ForEach(sections, id: \.name) { sec in
                        sectionBlock(sec)
                    }

                    // **170：收藏 / 观看历史 / 下载专区三格常驻。**
                    // 以前只有「收藏」一格，而且收藏为空时整格都不出现 ——
                    // 用户看到的就是「收藏和历史观看专区我根本也没看见」「最爱的片子找不到」。
                    // 现在三格永远在：空的时候写「还没有」，至少知道东西在哪一栏。
                    pinnedEntry("__fav", "★", Color.yellow, "收藏", store.favorites.count)
                    pinnedEntry("__hist", "🕘", Color(white: 0.75), "观看历史", store.historyIDs.count)
                    pinnedEntry("__off", "⬇︎", Color(red: 0.36, green: 0.78, blue: 0.62),
                                "下载专区", store.downloadedChannels.count)
                }
                .padding(.horizontal, 6)
            }

            Divider().background(Color(white: 0.2))

            Button {
                showSettings = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "gearshape")
                    Text("设置 · 播放自检").font(.system(size: 12))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .foregroundColor(.init(white: 0.8))
            }
            .buttonStyle(.plain)
        }
        .background(Color(red: 0.07, green: 0.07, blue: 0.09))
        .onAppear {
            // 一开 App 就在看成人A片区里某一台时，把这个大区默认展开
            if let sec = store.currentGroup?.section, !sec.isEmpty {
                openSections.insert(sec)
            }
            syncActorWallWidth()
        }
        .onChange(of: openSections) { _ in syncActorWallWidth() }
    }

    /// 收藏 / 观看历史 / 下载专区共用的那一行（170：三格常驻，空着也显示）
    private func pinnedEntry(_ id: String, _ icon: String, _ color: Color,
                             _ title: String, _ count: Int) -> some View {
        Button {
            store.selectGroup(id)
        } label: {
            HStack(spacing: 6) {
                Text(icon).font(.system(size: 14)).foregroundColor(color)
                Text(title).font(.system(size: 13))
                Spacer(minLength: 0)
                Text(count > 0 ? "\(count)" : "—")
                    .font(.system(size: 9))
                    .foregroundColor(count > 0 ? .gray : Color(white: 0.32))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .background(store.groupId == id ? Color(red: 0.22, green: 0.09, blue: 0.14) : Color.clear)
            .cornerRadius(8)
            .foregroundColor(store.groupId == id ? .white : .init(white: 0.82))
        }
        .buttonStyle(.plain)
    }

    /// 136：女优专区一展开就把左栏让宽。
    private func syncActorWallWidth() {
        let open = sections.contains { sec in
            openSections.contains(sec.name) && sec.groups.contains { $0.id.hasPrefix("vmg_a_") }
        }
        if actorWallOpen != open { actorWallOpen = open }
    }

    private func icon(_ id: String) -> String {
        if id == LocalVault.groupId { return "📁" }
        switch id {
        case "taiwan": return "🇨🇳"
        case "liaoning": return "📺"
        case "unicom": return "📡"
        case "cctv": return "🎬"
        default: return "📻"
        }
    }
}

// MARK: - 频道列表

struct ChannelList: View {
    @ObservedObject var store: LiveStore
    /// 下载专区列表里点了垃圾桶：先问一句再删（173）
    @State private var pendingDeleteRow: ChannelDTO? = nil

    var body: some View {
        VStack(spacing: 0) {
            if store.atHome {
                // **145：首页。** 一开 App 停在这儿 —— 不替用户选任何分区，
                // 也不摊开任何台。以前首次启动默认进「台湾频道」，用户一句话：
                // 「台湾频道我也没点啊这些台怎么出来了」。
                HomeLanding(store: store)
            } else {
                searchBar

                // 女优专区头图（132）：官网竖版海报 + 官网名字，按官网比例，一眼认出是谁。
                if let g = store.currentGroup, let poster = g.image {
                    // **148：这一处就是用户截图里「进 Sophia Locke 区，名字换了、图还是 Melissa」的根因。**
                    // 视图位置没变（两个区都有海报）→ SwiftUI 直接复用旧视图 → @State 里的图不重读。
                    ActorPosterHeader(raw: poster, name: g.name, count: g.channels.count)
                        .id(poster)
                }

                // **点播片区顶上一排排序（1.10.64 / 115）**：最近更新 / 发行日期 / 名称。
                // 纯本地重排，点一下立刻换序，不联网、不转圈。
                if store.isPosterZone {
                    SortBar(store: store)
                }

                channelScroll
            }
        }
        .background(Color(red: 0.10, green: 0.10, blue: 0.12))
        .alert(pendingDeleteRow.map { $0.id.hasPrefix(LocalVault.idPrefix) } == true
               ? "从列表里移除这部？" : "删掉这部已下载的片？",
               isPresented: Binding(
                get: { pendingDeleteRow != nil },
                set: { if !$0 { pendingDeleteRow = nil } }
               )) {
            Button(pendingDeleteRow.map { $0.id.hasPrefix(LocalVault.idPrefix) } == true
                   ? "移除" : "删除", role: .destructive) {
                if let c = pendingDeleteRow {
                    if c.id.hasPrefix(LocalVault.idPrefix) {
                        LocalVault.shared.remove(c.id)
                        Diag.shared.add("本地影片 · 从列表移除 · \(c.name)")
                    } else {
                        Offline.shared.remove(c.id)
                        Diag.shared.add("下载专区的手动删除 · \(c.name)")
                    }
                }
                pendingDeleteRow = nil
            }
            Button("取消", role: .cancel) { pendingDeleteRow = nil }
        } message: {
            if pendingDeleteRow.map({ $0.id.hasPrefix(LocalVault.idPrefix) }) == true {
                Text("只从这里的列表移除，视频文件本身不删；想再看重新导入一次。")
            } else {
                Text("只删本机这份文件（\(pendingDeleteRow.map { Offline.shared.sizeText($0.id) } ?? "")），清单和收藏都不动；想再看要重新下。")
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundColor(.gray)
            TextField(store.groupId == LiveStore.sectionGroupId
                      ? "搜整个\(store.sectionScope ?? "大区") · 片名 / 番号"
                      : "搜索台名", text: $store.search)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .autocorrectionDisabled(true)
            if !store.search.isEmpty {
                Button { store.search = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundColor(.gray)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(white: 0.14))
        .cornerRadius(8)
        .padding(10)
    }

    /// 空列表时的说明（170：三个常驻专区各说各的）
    private var emptyText: String {
        if store.groupId == LocalVault.groupId {
            return "这里还没有本机影片\n点上面「从「文件」导入影片」，或在「文件」App 里把 mp4 放进 我的 iPad → ZakaTV"
        }
        switch store.groupId {
        case "__fav": return "还没有收藏。点封面右上角的星标就收进这里"
        case "__hist": return "还没有观看记录。看过一部之后就会出现在这里"
        case "__off": return "下载专区还是空的。片卡右上角的 ⬇ 点一下就把整片存到本机"
        default:
            return store.hiddenEmptyCount > 0
                ? "这个区暂时没有可播的台（\(store.hiddenEmptyCount) 台暂无源已隐藏）\n设置里可以打开「显示暂无源的台」看台名"
                : "这个分组是空的"
        }
    }

    private var channelScroll: some View {
        ScrollView {
            if store.isPosterZone {
                PosterWall(store: store)
            } else {
                LazyVStack(spacing: 2) {
                    ForEach(store.visibleChannels) { ch in
                        ChannelRow(
                            channel: ch,
                            active: store.current?.id == ch.id,
                            fav: store.favorites.contains(ch.id),
                            onTap: { store.play(ch) },
                            onFav: { store.toggleFav(ch) },
                            // 下载专区里才给删除（173）：别的区不给，免得手滑删掉已下好的片
                            onDelete: (store.groupId == "__off" || store.groupId == LocalVault.groupId) ? { pendingDeleteRow = ch } : nil
                        )
                        // **滚到哪预热哪（1.10.48）**：以前只预热进区时的前 5 部，
                        // 用户滚到第 20 部再点开，照样要等元数据 5~30 秒。
                        // 现在每行露出来就把这部排进预热队列（队列自己限流、已在池里的直接跳过），
                        // 手指停在哪儿，那一屏就是热的。
                        .onAppear { store.sawRow(ch) }
                    }
                    if store.visibleChannels.isEmpty {
                        Text(emptyText)
                            .multilineTextAlignment(.center)
                            .font(.system(size: 12))
                            .foregroundColor(.gray)
                            .padding(.horizontal, 20)
                            .padding(.top, 30)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 16)
            }
        }
    }
}

// MARK: - 首页（145）

/// 一开 App 就停在这一屏：不选任何分区、不摊开任何台。
///
/// 以前 `Prefs.lastGroup` 默认 "taiwan"，`LiveStore.init` 又直接拿它当当前分组，
/// 于是**装完第一次打开就是「台湾频道」高亮 + 满屏台**，用户一下都没点。
/// 现在启动一律走这里；上次在哪个区只做成一颗按钮，想接着看再点。
struct HomeLanding: View {
    @ObservedObject var store: LiveStore

    /// 上次待过的区（只有真的点进去过才有记录）
    private var lastGroup: GroupDTO? {
        let id = Prefs.lastGroup
        guard !id.isEmpty, id != LiveStore.sectionGroupId, id != LiveStore.homeGroupId,
              let g = store.groups.first(where: { $0.id == id }) else { return nil }
        return g
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 16)
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 30, weight: .light))
                .foregroundColor(Color(white: 0.55))
            Text("从左栏挑一个分区")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Color(white: 0.8))
                .padding(.top, 10)
            Text("清单 v\(store.playlist.version) · \(store.groups.count) 个区 · \(store.channels.count) 个台")
                .font(.system(size: 10))
                .foregroundColor(Color(white: 0.44))
                .padding(.top, 4)

            VStack(spacing: 8) {
                if let g = lastGroup {
                    Button {
                        store.selectGroup(g.id)
                    } label: {
                        HStack(spacing: 6) {
                            Text("继续上次").font(.system(size: 13, weight: .semibold))
                            Text(g.name).font(.system(size: 12)).foregroundColor(Color(white: 0.8))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color(white: 0.18))
                        .foregroundColor(.white)
                        .cornerRadius(9)
                    }
                    .buttonStyle(.plain)
                }
                if !store.favorites.isEmpty {
                    Button {
                        store.selectGroup("__fav")
                    } label: {
                        Text("我的收藏 · \(store.favorites.count)")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color(white: 0.18))
                            .foregroundColor(.white)
                            .cornerRadius(9)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 18)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 封面墙（夜匣分区那种摆法，1.10.64 / 115）

/// 点播片区的排序条：最近更新 / 发行日期 / 名称。
/// 只在本地重排数组，点下去立刻换序 —— 不重新联网、不重取清单。
struct SortBar: View {
    @ObservedObject var store: LiveStore

    var body: some View {
        HStack(spacing: 8) {
            // 8 大系列区（1.10.75 / 126）：进区第一眼就是品牌官网那个英文 logo，
            // 排在排序键前面，一眼知道自己站在哪个厂牌的库里。
            if let lg = store.currentGroup?.logo {
                SeriesLogo(raw: lg, height: 30)
                    .id(lg)
                    .padding(.trailing, 2)
                Rectangle()
                    .fill(Color(white: 0.28))
                    .frame(width: 1, height: 14)
            }
            ForEach(ChannelSort.allCases) { m in
                // 这个区没有发行日期就不摆那个键，免得点了没反应
                if m != .release || store.hasReleaseDates {
                    Button {
                        store.channelSort = m
                    } label: {
                        Text(m.label)
                            .font(.system(size: 14, weight: store.channelSort == m ? .semibold : .regular))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 7)
                            .background(store.channelSort == m
                                        ? Color(red: 0.62, green: 0.15, blue: 0.24)
                                        : Color(white: 0.16))
                            .foregroundColor(store.channelSort == m ? .white : Color(white: 0.72))
                            .cornerRadius(7)
                            .overlay(RoundedRectangle(cornerRadius: 7)
                                .stroke(store.channelSort == m ? Color(red: 0.85, green: 0.30, blue: 0.38)
                                                               : Color(white: 0.24), lineWidth: 0.6))
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)
            // **一行 / 两列 / 三列 循环（176 起；182 改三档、默认两列 = 中等）**
            // 176 默认一行、单格 620 —— 一张封面半屏，跟区顶 132pt 的头图差三倍，
            // 用户看截图就一句「尺寸错误」。默认回到两列（约 240pt，中等），
            // 点一下循环：两列 → 三列 → 一行 → 两列。选过的会记住。
            Button {
                Prefs.posterColumns = Prefs.posterColumns == 2 ? 3 : (Prefs.posterColumns == 3 ? 1 : 2)
                store.visCacheDrop()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: Prefs.posterColumns == 1
                          ? "rectangle.grid.1x2"
                          : (Prefs.posterColumns == 3 ? "square.grid.3x2" : "square.grid.2x2"))
                        .font(.system(size: 13))
                    Text(Prefs.posterColumns == 1 ? "一行" : (Prefs.posterColumns == 3 ? "三列" : "两列"))
                        .font(.system(size: 12, weight: .semibold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(white: 0.16))
                .foregroundColor(Color(white: 0.78))
                .cornerRadius(7)
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .stroke(Color(white: 0.24), lineWidth: 0.6))
            }
            .buttonStyle(.plain)
            if !store.newScanTip.isEmpty {
                Text(store.newScanTip)
                    .font(.system(size: 10))
                    .foregroundColor(Color(white: 0.72))
                    .lineLimit(1)
            }
            // **新片更新（1.10.70 / 121）**：手动扫一遍本区的 115 文件夹（自动的每 24 小时跑一次）
            if AutoUpdate.zoneFolders[store.groupId] != nil {
                Button {
                    store.scanNewPicks(zone: store.groupId, manual: true)
                } label: {
                    Text(store.newScanning ? "扫描中…" : "新片更新")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color(red: 0.16, green: 0.34, blue: 0.26))
                        .foregroundColor(.white)
                        .cornerRadius(7)
                        .overlay(RoundedRectangle(cornerRadius: 7)
                            .stroke(Color(red: 0.28, green: 0.52, blue: 0.40), lineWidth: 0.6))
                }
                .buttonStyle(.plain)
                .disabled(store.newScanning)
            }
            Text("\(store.visibleChannels.count) 部")
                .font(.system(size: 12))
                .foregroundColor(Color(white: 0.50))
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }
}

/// 封面墙本体：一格一部的封面卡片（iPad 宽屏自适应 4~6 列）
struct PosterWall: View {
    @ObservedObject var store: LiveStore
    /// 离线下载账本（1.10.101 / 152）：卡片上的 ⬇ 按钮看它的状态
    @ObservedObject private var offline = Offline.shared
    /// 本机影片库（1.10.123 / 174）
    @ObservedObject private var vault = LocalVault.shared
    /// 下载专区里点了垃圾桶：先问一句再删（删掉的是本机文件，删了要重下）
    @State private var pendingDelete: ChannelDTO? = nil
    /// 本地影片：从「文件」选片子。
    /// 178 起不再用 SwiftUI 的 `.fileImporter`（174~177 真机上是「选完点打开没反应」），
    /// 改成 `FileImport` 直接 present 系统选择器，回调走 delegate，全程写日志。
    /// 这个 flag 只用来给按钮做防连点，不再驱动任何 importer。
    @State private var importerBusy = false

    private var cols: [GridItem] {
        // **182：封面墙固定「中等」尺寸，一格多宽只由档位定，不再跟着图自己变。**
        //
        // 176 是「一行一部、单格最大 620」：官方海报确实看清了，但一张就半屏，
        // 跟区顶 132pt 的女优头图摆在一页里差三倍 —— 用户截图说的「尺寸封面错误」
        // 指的就是这个（一张小海报 + 下面一张巨型横图混在一页）。
        // 三档都落在「中等」区间：
        //   两列（默认）单格 226~272 · 三列 150~190 · 一行 280~460（不再 620）。
        switch Prefs.posterColumns {
        case 1:
            return [GridItem(.flexible(minimum: 280, maximum: 460),
                             spacing: 14, alignment: .top)]
        case 3:
            return [GridItem(.adaptive(minimum: 150, maximum: 190),
                             spacing: 11, alignment: .top)]
        default:
            return [GridItem(.adaptive(minimum: 226, maximum: 272),
                             spacing: 12, alignment: .top)]
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // 本地影片区顶部那条导入栏（1.10.123 / 174）
            if store.groupId == LocalVault.groupId { localBar }
            LazyVGrid(columns: cols, alignment: .leading, spacing: 14) {
                ForEach(store.visibleChannels) { ch in
                    PosterCard(
                        channel: ch,
                        active: store.current?.id == ch.id,
                        fav: store.favorites.contains(ch.id),
                        // 聚合视图里大人区是竖版海报、MissAV 那批是横版截图，
                        // 同一面墙混着摆，比例得按每一部的封面来源定。
                        portrait: ch.id.hasPrefix("mav_") ? false : store.postersArePortrait,
                        offline: offline.state(ch.id),
                        offlineBytes: offline.entries[ch.id]?.bytes ?? 0,
                        canOffline: offline.canDownload(ch),
                        onTap: { store.play(ch) },
                        onFav: { store.toggleFav(ch) },
                        onOffline: { offline.toggle(ch) },
                        // **下载专区里才有删除（2026-12-31 用户要的）**：
                        // 原来只能靠列表左滑删，iPad 上没人发现，片子删不掉、空间一直占着。
                        onDelete: (store.groupId == "__off" || store.groupId == LocalVault.groupId) ? { pendingDelete = ch } : nil
                    )
                    // 滚到哪预热哪：封面一露出来就把这部排进预热队列
                    .onAppear { store.sawRow(ch) }
                }
            }
            .padding(.horizontal, 10)

            if store.visibleChannels.isEmpty {
                if store.groupId == LocalVault.groupId {
                    Text("这里还没有本机影片\n\n点上面「从「文件」导入影片」，可以选单个视频，也可以直接选整个文件夹（里面的 mp4/mkv 会一起收进来）。\n也可以把文件或文件夹放进「文件」App → 我的 iPad → ZakaTV，回到这里自动出现。\n\n播放走文件本身，不转码、不联网。")
                        .multilineTextAlignment(.center)
                        .font(.system(size: 13))
                        .foregroundColor(.gray)
                        .lineSpacing(4)
                        .padding(.horizontal, 30)
                        .padding(.top, 36)
                } else {
                    Text(store.groupId == "__fav"
                         ? "还没有收藏的片"
                         : (store.hiddenEmptyCount > 0
                            ? "这个区暂时没有可播的片（\(store.hiddenEmptyCount) 部暂无源已隐藏）\n设置里可以打开「显示暂无源的台」看片名"
                            : "这个分组是空的"))
                        .multilineTextAlignment(.center)
                        .font(.system(size: 12))
                        .foregroundColor(.gray)
                        .padding(.horizontal, 20)
                        .padding(.top, 30)
                }
            }
        }
        .padding(.bottom, 20)
        .onAppear {
            // 进本地区顺手看一眼「文件」里有没有新放进去的片子（174）
            if store.groupId == LocalVault.groupId {
                Task { @MainActor in await LocalVault.shared.rescanDocuments() }
            }
        }
        .alert(pendingDelete.map { $0.id.hasPrefix(LocalVault.idPrefix) }
               == true ? "从列表里移除这部？" : "删掉这部已下载的片？",
               isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
               )) {
            Button(pendingDelete.map { $0.id.hasPrefix(LocalVault.idPrefix) } == true
                   ? "移除" : "删除", role: .destructive) {
                if let c = pendingDelete {
                    if c.id.hasPrefix(LocalVault.idPrefix) {
                        // 只是从 App 的列表里拿掉，**用户自己的文件一个字节都不动**
                        LocalVault.shared.remove(c.id)
                        Diag.shared.add("本地影片 · 从列表移除 · \(c.name)")
                    } else {
                        offline.remove(c.id)
                        Diag.shared.add("下载专区的手动删除 · \(c.name)")
                    }
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            if pendingDelete.map({ $0.id.hasPrefix(LocalVault.idPrefix) }) == true {
                Text("只从这里的列表移除，你「文件」里那个视频本身不会删；想再看就重新导入一次。")
            } else {
                Text("只删本机这份文件（\(pendingDelete.map { offline.sizeText($0.id) } ?? "")），清单和收藏都不动；想再看要重新下。")
            }
        }
    }

    /// 本地影片区顶上那条：导入按钮 + 读取进度（174）
    private var localBar: some View {
        HStack(spacing: 10) {
            Button {
                guard !importerBusy else { return }
                importerBusy = true
                // 用 Task 包一层：`FileImport.present` 是 MainActor 隔离的，
                // 在按钮闭包里直接同步调用，某些 SwiftUI/Swift 版本组合会报
                // "call to main actor-isolated method in a synchronous nonisolated context"。
                Task { @MainActor in
                    FileImport.present { urls in
                        importerBusy = false
                        guard !urls.isEmpty else { return }
                        Task { @MainActor in await LocalVault.shared.add(urls: urls) }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle.fill").font(.system(size: 15))
                    Text("从「文件」导入影片").font(.system(size: 14, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color(red: 0.36, green: 0.78, blue: 0.62))
                .cornerRadius(9)
            }
            .buttonStyle(.plain)

            if vault.importing {
                ProgressView().scaleEffect(0.7)
                Text(vault.tip.isEmpty ? "正在读取…" : vault.tip)
                    .font(.system(size: 12)).foregroundColor(.gray).lineLimit(1)
            } else if !vault.tip.isEmpty {
                Text(vault.tip)
                    .font(.system(size: 12)).foregroundColor(.gray).lineLimit(1)
            }
            Spacer(minLength: 0)
            Text("原档直接播 · 不转码")
                .font(.system(size: 11))
                .foregroundColor(Color(white: 0.45))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }
}

/// 清单 `note` 的展示清洗（1.10.89 / 140）
///
/// 清单里 note 的原始形态是：
/// `Melissa Stratton · 2026-05-05 · 4K · 3.21 GB · 115 原档 直链（3.21 GB）`
/// 后两段是**内部存储信息**（网盘原始档 / 文件多大 / 从哪条直链来），
/// 摆在卡片上又长又乱 —— 用户截图里那行就是它。
/// 这里按「·」切段，丢掉网盘/大小/直链这类，只留日期、画质、字幕这些用户看得懂的。
func cleanNote(_ raw: String?) -> String? {
    guard let n = raw, !n.isEmpty else { return nil }
    let drop = ["gb", "mb", "kb", "115", "原档", "直链", "网盘", "云盘", "秒传", "转码", "http"]
    let parts = n.components(separatedBy: "·")
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { p in
            guard !p.isEmpty else { return false }
            let low = p.lowercased()
            return !drop.contains { low.contains($0) }
        }
    let out = parts.joined(separator: " · ")
    return out.isEmpty ? nil : out
}

/// 一格封面卡：封面 + 角标（4K / 中文字幕）+ 收藏星 + 片名 + 一行小字
struct PosterCard: View {
    let channel: ChannelDTO
    let active: Bool
    let fav: Bool
    let portrait: Bool
    /// 离线下载状态（1.10.101 / 152）
    var offline: Offline.State = .none
    /// 已下到本机的实际字节数（173）：下载专区里直接标在卡片上。
    ///
    /// 用户拿着 3.8GB 的原档信息来问「怎么只下了 1.43GB」——
    /// 卡片上把真实占用写出来，一眼就能对上，不用再猜。
    var offlineBytes: Int = 0
    var canOffline: Bool = false
    let onTap: () -> Void
    let onFav: () -> Void
    var onOffline: () -> Void = {}
    /// **下载专区里那一颗「删除」（2026-12-31 用户要的）**
    ///
    /// 只在下载专区（`__off`）传进来：传了才在卡片右上角挂一个红色垃圾桶。
    /// 别的区不传 = 不会手滑把已经下好的片删掉（原来只能靠滑动手势删，iPad 上根本没人发现）。
    var onDelete: (() -> Void)? = nil

    /// 角标：从片名 + note 里认（4K / 60fps / restored / 无码 / 原档）
    ///
    /// **1.10.103 / 154：用户报「封面重复」，根子在这里。**
    /// LTX 区同一部番号常有多个版本（4K / 60fps / restored / 无码各一条），
    /// 封面是同一张官方图 —— 摆在列表里就是「好几张一模一样的卡片」。
    /// 但片子一部都不能少（115 里 976 部要全在），所以**不合并**，改成把版本标出来：
    /// 同一部片的多条各自带着自己的版本角标，一眼能分清是"同一部的不同版本"，
    /// 而不是"重复的条目"。
    private var tags: [String] {
        let s = (channel.name + " " + (channel.note ?? "")).uppercased()
        var t: [String] = []
        if s.contains("4K") || s.contains("2160") { t.append("4K") }
        if s.contains("60FPS") || s.contains("60F ") || s.contains("60F.") { t.append("60fps") }
        if s.contains("RESTORED") { t.append("restored") }
        if s.contains("無碼") || s.contains("无码") || s.contains("-U-") || s.contains("_U_") { t.append("无码") }
        if s.contains("原档") || s.contains("原檔") { t.append("原档") }
        if s.contains("中文") || channel.sub != nil { t.append("中文字幕") }
        if s.contains("^WM") || s.contains(" WM") || s.contains("水印") { t.append("水印") }
        return Array(t.prefix(4))
    }

    /// 片名下面那行小字：日期 · 画质 · 字幕（140 起走 cleanNote，网盘/大小那些内部信息不再露出来）
    private var subline: String? { cleanNote(channel.note) }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 10) {
                Button(action: onTap) {
                    PosterCover(raw: channel.cover, remote: channel.coverRemote,
                                portrait: portrait, active: active, healID: channel.id)
                        // 148：封面图也存在 @State 里，复用同一格会串图 —— 按封面地址给身份。
                        .id((channel.cover ?? "") + "|" + channel.id)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 3) {
                    Text(channel.name)
                        .font(.system(size: 15, weight: active ? .semibold : .regular))
                        .foregroundColor(active ? .white : Color(white: 0.88))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if let s = subline {
                        Text(s)
                            .font(.system(size: 11.5))
                            .foregroundColor(Color(white: 0.50))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(alignment: .top, spacing: 4) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(tags, id: \.self) { t in
                        Text(t)
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.62))
                            .foregroundColor(Color(white: 0.95))
                            .cornerRadius(3)
                    }
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 6) {
                    Button(action: onFav) {
                        Image(systemName: fav ? "star.fill" : "star")
                            .font(.system(size: 15))
                            .foregroundColor(fav ? .yellow : Color(white: 0.75))
                            .padding(5)
                            .background(Color.black.opacity(0.45))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    // **删除这颗只在下载专区出现（2026-12-31）**：点一下弹确认，删的是本机文件
                    // 173：正在下载的也给这颗 —— 不然那部自动下载的片下到一半想删也删不了
                    if let onDelete = onDelete,
                       offline.isDone || offline.isWorking || channel.id.hasPrefix(LocalVault.idPrefix) {
                        Button(action: onDelete) {
                            Image(systemName: "trash.fill")
                                .font(.system(size: 14))
                                .foregroundColor(.white)
                                .padding(5)
                                .background(Color(red: 0.86, green: 0.30, blue: 0.30))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    // 173：已完成时把「实际占了多少」直接写在卡片上
                    if offline.isDone, offlineBytes > 0 {
                        Text(Offline.sizeText(offlineBytes))
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(Color.black.opacity(0.62))
                            .cornerRadius(3)
                    }
                    // 离线下载（1.10.101 / 152）：喜欢的片点一下存到本机，以后没网也能看
                    if canOffline || offline.isDone || offline.isWorking {
                        offlineMark
                    }
                }
            }
            .padding(8)
        }
        .contentShape(Rectangle())
    }

    /// 卡片右上角那颗「存到本机」的按钮
    ///
    /// 四个状态各是一种样子，用户不看文字也知道现在到哪一步了：
    /// 未下载 = 下载箭头 / 下载中 = 转圈 + 百分比（点一下取消）/ 已完成 = 绿勾 / 失败 = 橙叹号（点一下重试）
    @ViewBuilder
    private var offlineMark: some View {
        switch offline {
        case .working(let p):
            Button(action: onOffline) {
                ZStack {
                    Circle().fill(Color.black.opacity(0.55)).frame(width: 26, height: 26)
                    Circle()
                        .trim(from: 0, to: max(0.04, min(1, p)))
                        .stroke(Color(red: 0.36, green: 0.86, blue: 0.56),
                                style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                        .frame(width: 19, height: 19)
                        .rotationEffect(.degrees(-90))
                    Text("\(Int(p * 100))")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundColor(.white)
                }
            }
            .buttonStyle(.plain)

        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16))
                .foregroundColor(Color(red: 0.36, green: 0.86, blue: 0.56))
                .padding(5)
                .background(Color.black.opacity(0.45))
                .clipShape(Circle())

        case .failed:
            Button(action: onOffline) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundColor(Color(red: 0.98, green: 0.62, blue: 0.30))
                    .padding(5)
                    .background(Color.black.opacity(0.45))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

        case .none:
            Button(action: onOffline) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 16))
                    .foregroundColor(Color(white: 0.88))
                    .padding(5)
                    .background(Color.black.opacity(0.45))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
        }
    }
}

/// 卡片封面：包里内置的图直接同步读（不走网络），远程的才异步拉
struct PosterCover: View {
    let raw: String?
    let portrait: Bool
    let active: Bool
    @State private var local: UIImage?

    /// 这一部的 id（1.10.98 / 149）。原生图是「同一区里好几部片共用一张」的那批，
    /// App 按番号去源站取回来的官方图存在本机，取到了就压在这里 —— 见 CoverHeal。
    let healID: String?
    @State private var healed: UIImage?

    /// 内置封面的三个目录：成人A片区官方原图 / 欧美中文 / MissAV（本轮新增）
    static let bundleDirs = ["covers_a", "covers_cn", "covers_mav"]

    /// `remote`：包里没有这张图时按它取（1.10.76 / 127）。
    ///
    /// 清单里的封面多是 `bundle:xxx.jpg` —— 图片打在**发出去那一版包**里。
    /// 每日流水线新收进来的封面还没进包，装着的旧包找不到文件，
    /// 原先只能一直显示占位图标；现在清单同时下发远程地址，包里找不到就走它。
    let remote: String?

    init(raw: String?, remote: String? = nil, portrait: Bool, active: Bool,
         healID: String? = nil) {
        self.raw = raw
        self.remote = remote
        self.portrait = portrait
        self.active = active
        self.healID = healID
        _local = State(initialValue: PosterCover.loadBundled(raw))
        _healed = State(initialValue: healID.flatMap { CoverHeal.shared.image(for: $0) })
    }

    static func loadBundled(_ raw: String?) -> UIImage? {
        guard let raw else { return nil }
        // 本地影片（1.10.123 / 174）：缩略图是导入时从片子本身抽的一帧，存在沙盒里
        if raw.hasPrefix(LocalVaultConst.thumbPrefix) {
            let fn = String(raw.dropFirst(LocalVaultConst.thumbPrefix.count))
            return LocalVault.thumbImage(fn)
        }
        guard raw.hasPrefix("bundle:") else { return nil }
        // **186：统一走带上限的缓存，按格子需要的尺寸降采样。**
        // 以前是 `UIImage(contentsOfFile:)`，每张 620×1060 解出来 2.6MB，
        // 三千多张一路滚上去没人回收 → 内存爆、图开始重复和错位。
        return CoverImage.bundled(String(raw.dropFirst("bundle:".count)),
                                  maxPixel: CoverImage.wallPixel)
    }

    /// 只读图片头里的宽高，**不解码整张图**（1.10.103 / 154）
    ///
    /// 用来在摆卡片之前就知道「这个区的封面到底是横的还是竖的」。
    /// 走 CGImageSource 读元数据，一张几十微秒；取 24 张定调，进区那一下感觉不到。
    static func bundleSize(_ fn: String) -> CGSize? {
        let ns = fn as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        for dir in bundleDirs {
            guard let p = Bundle.main.url(forResource: base, withExtension: ext, subdirectory: dir),
                  let src = CGImageSourceCreateWithURL(p as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
                  let h = props[kCGImagePropertyPixelHeight] as? CGFloat,
                  h > 0, w > 0 else { continue }
            return CGSize(width: w, height: h)
        }
        return nil
    }

    /// 远程兜底地址：`cover` 本身是 URL 就用它；是 `bundle:` 且包里没这张图，用 `remote`。
    private var posterURL: URL? {
        if let raw, !raw.hasPrefix("bundle:"), !raw.hasPrefix(LocalVaultConst.thumbPrefix),
           let u = URL(string: raw) { return u }
        if local == nil, let remote, let u = URL(string: remote) { return u }
        return nil
    }

    /// **216：`ag_` 那批竖版海报底部「发行方烧进去的标题带」已经在打包前物理裁掉了**
    /// （Resources/covers_a/ag_*.jpg 从 620×1060 裁成 620×840，黑底白字那一带整个去掉）。
    /// 所以这里不用再在显示层裁一次 —— 再裁就是把照片本身切掉一截。
    ///
    /// 卡片比例：**以封面图自己的真实宽高为准**（1.10.89 / 140）
    ///
    /// 之前是「清单给了 poster 字段就听它，没给就按分区猜：非 missav 一律竖版」。
    /// 实测包内清单 34 个区里**只有 6 个区**给了 poster，其余全是 None ——
    /// 于是 `covers_a` 里那批 499×281 的横版官方图被塞进 3:4 竖框，`fill` 把左右各裁掉一大块。
    /// 用户截图里 Melissa Stratton 那个区「张张都显示成这样」就是这么来的。
    /// 现在：图一进内存就量它自己的宽高，横图用横框、竖图用竖框，不再猜、也不用等清单补字段。
    /// **170：一格卡片固定一个比例，整块区一律一样。**
    ///
    /// 154 起这里是「按封面图自己的宽高算比例」，本意是不把横图塞进竖框，
    /// 结果同一个区里横图、竖图、方图各占一个高度 —— 列表一会儿高一会儿矮，
    /// 用户看到的正是「封面大小不一」。现在比例只由**这个区**决定：
    /// 竖版区一律 0.70（≈ A4 竖海报），横版区一律 1.62。图各不一样就用 `.fill` 裁，
    /// 卡片格子永远整齐。
    // 176：竖版这档从 0.70 调到 0.738 —— 官方竖版海报原图就是 620×840（=0.738），
    // 用 0.70 会在 `.fill` 下把左右各裁掉一点（厂牌那行字常常顶在最边上）。
    //
    // **185：竖版 0.738 → 620/1060（0.585），横版 1.62 → 500/336（1.488）。**
    //
    // 184 把成人区封面全部烤成 620×1060（8 大系列 720×814、4K 区 640×724 也归到这一档），
    // 可格子比例还停在上一个世代的 0.738 —— 图比格子瘦，`framed()` 就按 fit 摆中间、
    // 两侧各用模糊底补 10% 宽。用户看到的就是「封面左右各有一条糊的、图变小了、还是错」。
    // 现在图与格子同比例：`.fit` 下去完全重合，`framed()` 那层模糊底根本露不出来。
    // 以后要换规格，**这里和 tools/normalize_covers.py 必须同时改**，别再只改一边。
    private var ratio: CGFloat { portrait ? 620.0 / 1060.0 : 500.0 / 336.0 }


    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9).fill(Color(white: 0.18))
            content
        }
        .aspectRatio(ratio, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9)
            .stroke(active ? Color(red: 0.88, green: 0.26, blue: 0.36) : Color(white: 0.26),
                    lineWidth: active ? 1.8 : 0.6))
        // 自愈补好一张就现换（149）：补图是后台一张张来的，不刷新就一直是旧图
        .onReceive(NotificationCenter.default.publisher(for: .coverHealed)) { note in
            guard let id = note.object as? String, id == healID, healed == nil else { return }
            healed = CoverHeal.shared.image(for: id)
        }
    }

    /// 主地址取不到时换上的镜像地址（jsDelivr 整包超限就 403）
    @State private var mirrorURL: URL?

    /// 封面图统一画法（182）
    ///
    /// 一个区里封面的来源本来就不止一种：官方竖版海报 620x1060（0.585）、
    /// 裁过的 620x840（0.738）、厂牌横版场景图 499x281（1.776）。
    /// 以前一格只按「这个区多数是哪一种」定比例，少数派被 `.fill` 切掉半张 ——
    /// 用户截图里那张「小海报 + 巨型横图」的错乱感，一半来自格子宽度，另一半就是这里：
    /// 横图塞进竖框，人被裁成一条。
    ///
    /// 现在不裁：**同一张图先铺满一遍压暗模糊当底，再把完整的一张等比放中间**。
    /// 图比例对得上格子时两者完全重合，看起来和以前一样；
    /// 对不上就是把整张完整摆进来，四周用自己那张图的模糊版填。
    /// 结果：格子永远一样大，脸和片名一个字都不切。
    @ViewBuilder
    private func framed(_ img: Image) -> some View {
        // **186：比例对得上就一张铺满，不再无脑叠一层高斯模糊。**
        //
        // 模糊底是给「图比格子胖/瘦」用的补边手段，可 184 起封面已经统一成 620×1060、
        // 格子也是 620:1060 —— 两者完全重合，那层 `blur(radius: 18)` 一点都露不出来，
        // 却让**每一格**都多渲染一遍全尺寸图再高斯模糊一次。三千多格的封面墙滚起来，
        // 这就是掉帧和内存吃紧的大头（内存一紧系统就开始丢图、复用旧图，
        // 用户看到的就是「封面重复 + 张冠李戴」）。
        // 只有确实对不上（比如横版截图掉进竖格子）才保留模糊底。
        if needsBackdrop {
            ZStack {
                img.resizable()
                    .aspectRatio(contentMode: .fill)
                    .blur(radius: 18)
                    .opacity(0.55)
                img.resizable()
                    .aspectRatio(contentMode: .fit)
            }
            .clipped()
        } else {
            img.resizable()
                .aspectRatio(contentMode: .fill)
                .clipped()
        }
    }

    /// 这张图的宽高比和格子差得远不远（差 4% 以内就当同一比例，直接铺满）
    private var needsBackdrop: Bool {
        guard let r = imageAspect, r > 0 else { return false }
        return abs(r - ratio) / ratio > 0.04
    }

    private var imageAspect: CGFloat? {
        if let img = healed, img.size.height > 0 { return img.size.width / img.size.height }
        if let img = local, img.size.height > 0 { return img.size.width / img.size.height }
        return nil
    }

    @ViewBuilder
    private var content: some View {
        if let img = healed {
            framed(Image(uiImage: img))
        } else if let img = local {
            framed(Image(uiImage: img))
        } else if let u = (mirrorURL ?? posterURL) {
            AsyncImage(url: u, transaction: Transaction(animation: .easeOut(duration: 0.15))) { phase in
                switch phase {
                case .success(let img):
                    // 远程图拿到的是 SwiftUI.Image，量不到像素尺寸；走 framed() 就不吃尺寸。
                    framed(img)
                case .failure:
                    if mirrorURL == nil, let alt = CoverMirror.alt(u) {
                        Color.clear.onAppear { mirrorURL = alt }
                    } else {
                        Image(systemName: "photo").font(.system(size: 20)).foregroundColor(Color(white: 0.42))
                    }
                default:
                    ProgressView().scaleEffect(0.7)
                }
            }
        } else {
            // 132：清单里没封面时别只丢一块黑，明写「暂无封面」，用户一眼知道是缺图。
            VStack(spacing: 5) {
                Image(systemName: "photo").font(.system(size: 20))
                    .foregroundColor(Color(white: 0.50))
                Text("暂无封面").font(.system(size: 9))
                    .foregroundColor(Color(white: 0.45))
            }
        }
    }

}


/// 封面远程地址的镜像兜底（1.10.77 / 128）
///
/// 127 起清单里的 `coverRemote` 走 jsDelivr。但 jsDelivr 对 GitHub 仓库有个
/// **整包 50MB** 的上限，这个仓库早就超了 —— 结果只有被 CDN 缓存过的老封面还能出，
/// 每天流水线新收进来的封面一律 403（`Package size exceeded the configured limit of 50 MB`），
/// App 就拿不到 → 新片封面全是黑的（用户原话：「新加入的片子封面都是黑的」）。
/// 所以主地址失败时，换 GitHub raw 再取一次（实测同一个文件 200 / 151KB，不受包大小限制）。
enum CoverMirror {
    static func alt(_ u: URL?) -> URL? {
        guard let s = u?.absoluteString else { return nil }
        var t = s
        if t.contains("cdn.jsdelivr.net/gh/") {
            t = t.replacingOccurrences(of: "cdn.jsdelivr.net/gh/", with: "raw.githubusercontent.com/")
        } else if t.contains("fastly.jsdelivr.net/gh/") {
            t = t.replacingOccurrences(of: "fastly.jsdelivr.net/gh/", with: "raw.githubusercontent.com/")
        } else if t.contains("raw.githubusercontent.com/") {
            // 反过来也兜一次：raw 在某些网络下不通，换 jsDelivr 的 fastly 节点
            // （实测同一个文件 200 / 151KB，那边没吃整包 50MB 的限制）
            t = t.replacingOccurrences(of: "raw.githubusercontent.com/",
                                       with: "fastly.jsdelivr.net/gh/")
            t = t.replacingOccurrences(of: "/main/", with: "@main/")
        } else {
            return nil
        }
        t = t.replacingOccurrences(of: "@main/@main/", with: "@main/")
        t = t.replacingOccurrences(of: "/main/", with: "/main/")
        return URL(string: t)
    }
}

/// 分区品牌的官方英文 logo（1.10.75 / 126）
///
/// 用户原话：「8 大系列的区都换成官网英文 logo 图标」。
/// 取的是各品牌官网上那个矢量字标（BLACKED / TUSHY / DEEPER / VIXEN / SLAYED /
/// MILFY / WIFEY / BLACKED RAW / TUSHY RAW），透明底白字，渲染成 PNG 打进包
/// （Resources/logos_series），左栏点开就有，不等网络。
struct SeriesLogo: View {
    let raw: String?
    let height: CGFloat
    @State private var img: UIImage?

    init(raw: String?, height: CGFloat) {
        self.raw = raw
        self.height = height
        _img = State(initialValue: SeriesLogo.load(raw))
    }

    /// 文件名（不带扩展名），按它查高度补偿
    private var fileKey: String {
        guard let raw, raw.hasPrefix("bundle:") else { return "" }
        return ((raw.dropFirst("bundle:".count)) as NSString).deletingPathExtension
    }

    /// 各品牌字标的画布宽度差得太远（DEEPER 470×144，BLACKED RAW 1526×144），
    /// 统一按高度缩放时，窄的那个看着就「小一号」—— 用户原话：「Deeper 怎么做的那么小」。
    ///
    /// 所以按「画布宽高比」给窄字标补一点高度，宽的那些一律不动（它们本来够长）：
    /// 只放大不缩，最多 +32%，别把整行撑变形。
    /// 133：**统一高度，不再给窄字标单独放大。**
    /// 132 给 DEEPER 补了 1.32 倍高，结果它自己跟旁边九个不在一个调上
    /// （用户原话「peeper 图标还是和其他的不一致」——说的就是 DEEPER 这个被单独放大的）。
    /// 现在九个品牌一律同高，靠统一高度和左对齐取得视觉一致，宽度各按自家字标比例走。
    private static func heightScale(for fn: String) -> CGFloat { 1.0 }

    /// bundle 资源名兼容（1.10.78 / 129）：
    /// 清单里系列区 logo 写 `bundle:logo_blacked.png`，直播台台标写 `bundle:tv_<台id>.png`，
    /// 但包内 logos_tv/ 下的文件是 `<台id>.png`（不带 tv_ 前缀）。
    /// 上一版只在 logos_series 和拍平路径里找 → 146 个台标一个都读不出来，全回落成色块。
    /// 现在：目录补 logos_tv，并且带 tv_ 前缀的名字再试一次去掉前缀。
    static func load(_ raw: String?) -> UIImage? {
        guard let raw, raw.hasPrefix("bundle:") else { return nil }
        let fn = String(raw.dropFirst("bundle:".count))
        let ns = fn as NSString
        let name = ns.deletingPathExtension
        let ext = ns.pathExtension.isEmpty ? "png" : ns.pathExtension
        var names = [name]
        if name.hasPrefix("tv_") { names.append(String(name.dropFirst(3))) }
        for dir in ["actors_a", "logos_tv", "logos_series", nil] as [String?] {
            for n in names {
                if let p = Bundle.main.url(forResource: n, withExtension: ext, subdirectory: dir),
                   let i = UIImage(contentsOfFile: p.path) {
                    return i
                }
            }
        }
        // 130 兜底：万一还有中文名文件（ipa 里可能被存成 NFD / 别的编码形式），
        // 直接按目录枚举，名字做 Unicode 归一化 + 忽略大小写再比一次。
        for dir in ["actors_a", "logos_tv", "logos_series"] {
            for n in names {
                if let i = Self.looseLoad(dir: dir, name: n, ext: ext) {
                    return i
                }
            }
        }
        // 132 兜底（真机上 130 的坑）：清单和包里的台标名写法不一致 ——
        // 清单 `tv_tw_cti.png` / 包里 `tv-tw-cti.png`，清单 `tv_uni_cctv1.png` / 包里 `cctv1.png`。
        // 130 实测 154 个台标里 107 个一个都读不出来，用户看到还是色块。
        // 这里建一份「只留字母数字、去掉开头 tv」的索引，按索引再兜一次。
        for dir in ["actors_a", "logos_tv", "logos_series"] {
            for n in names {
                if let i = Self.indexedLoad(dir: dir, name: n) {
                    return i
                }
            }
        }
        return nil
    }

    /// 台标索引：把目录里所有 png 按「字母数字小写 + 去掉开头 tv」建表。
    /// 键撞了（同一个台两种写法）保留先出现的那个，图是一样的。
    private static func looseKey(_ s: String) -> String {
        var t = s.precomposedStringWithCanonicalMapping.lowercased()
        if t.hasPrefix("tv_") || t.hasPrefix("tv-") { t = String(t.dropFirst(3)) }
        return t.filter { $0.isLetter || $0.isNumber }
    }

    private static func indexedLoad(dir: String, name: String) -> UIImage? {
        guard let base = Bundle.main.resourceURL?.appendingPathComponent(dir),
              let items = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { return nil }
        let want = looseKey(name)
        guard !want.isEmpty else { return nil }
        // 先找键完全相等的
        for f in items where f.lowercased().hasSuffix(".png") {
            if looseKey((f as NSString).deletingPathExtension) == want {
                return UIImage(contentsOfFile: base.appendingPathComponent(f).path)
            }
        }
        // 再找「清单名是包里文件名的一段」的情况（tv_tw_ttvnews2 / tw_ttvnews2_taiwan_news）
        for f in items where f.lowercased().hasSuffix(".png") {
            let key = looseKey((f as NSString).deletingPathExtension)
            if !key.isEmpty && (key == want || want.hasPrefix(key) || key.hasPrefix(want)) {
                return UIImage(contentsOfFile: base.appendingPathComponent(f).path)
            }
        }
        return nil
    }

    private static func norm(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// 目录枚举式查找：不做名字精确匹配，按归一化后的「名字.扩展名」比。
    private static func looseLoad(dir: String, name: String, ext: String) -> UIImage? {
        guard let base = Bundle.main.resourceURL?.appendingPathComponent(dir),
              let items = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { return nil }
        let want = norm(name + "." + ext)
        for f in items where norm(f) == want {
            if let i = UIImage(contentsOfFile: base.appendingPathComponent(f).path) { return i }
        }
        return nil
    }

    var body: some View {
        if let img {
            Image(uiImage: img)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(height: height * SeriesLogo.heightScale(for: fileKey))
                // 136：240 → 400。BLACKED RAW 这种 10.6:1 的宽字标在 34pt 高时要 360pt 宽，
                // 240 会把右边切掉一截（看着像换了半个 logo）。
                .frame(maxWidth: 400, alignment: .leading)
        } else {
            EmptyView()
        }
    }
}

/// 女优专区海报（132）
///
/// 用户原话：「女优海报+名字尺寸也按官网的来，让人看海报一眼就知道是哪个女优的专区」。
/// 图是 Vixen Group 官网模特墙那张竖版海报（官网 150×256，包里存 300×512），
/// 按宽给的等比高度摆，不裁不拉 —— 官网怎么显示的，这里就怎么显示。
struct ActorPoster: View {
    let raw: String
    /// nil = 自适应父容器宽度（女优海报墙用）
    let width: CGFloat?
    @State private var img: UIImage?

    /// 官网模特墙海报的比例：150 : 256
    static let ratio: CGFloat = 256.0 / 150.0

    init(raw: String, width: CGFloat?) {
        self.raw = raw
        self.width = width
        _img = State(initialValue: SeriesLogo.load(raw))
    }

    var body: some View {
        Group {
            if let img {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 4).fill(Color(white: 0.22))
                    .overlay(Image(systemName: "person.fill").font(.system(size: 16))
                        .foregroundColor(Color(white: 0.45)))
            }
        }
        // width 为 nil 时跟着父容器（海报墙的一格）走，比例仍是官网那个 150:256
        .aspectRatio(150.0 / 256.0, contentMode: .fit)
        .frame(width: width)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5)
            .stroke(Color(white: 0.30), lineWidth: 0.6))
    }
}

/// 女优专区头图：官网竖版海报 + 官网名字（进区第一眼就知道站在谁的专区里）
struct ActorPosterHeader: View {
    let raw: String
    let name: String
    let count: Int
    @State private var img: UIImage?

    init(raw: String, name: String, count: Int) {
        self.raw = raw
        self.name = name
        self.count = count
        _img = State(initialValue: SeriesLogo.load(raw))
    }

    var body: some View {
        HStack(spacing: 10) {
            if let img {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    // 136：78 → 132，进区第一眼就看清是谁
                    .frame(width: 132, height: 132 * ActorPoster.ratio)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(white: 0.30), lineWidth: 0.6))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .font(.system(size: 26, weight: .heavy))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text("\(count) 部")
                    .font(.system(size: 13))
                    .foregroundColor(Color(white: 0.55))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }
}

/// 直播台台标（1.10.70 / 121）
///
/// 用户原话：「直播台的区都改成台标+名字的显示方式，举个例子辽宁都市台就是台的图标+中文名，
/// 尺寸要一眼能看明白这是什么名，不必累眼睛」。
/// 直播台没有封面图（封面是点播区的海报），以前就只有一行小字 15pt。
/// 现在：每台配一块彩色台标方块（台名简称）+ 台名 18pt 加粗，扫一眼就知道是哪台。
/// 颜色按台名哈希固定，同一个台每次都是同一个色，不闪不乱。
struct ChannelLogo: View {
    let name: String
    /// 台标图（1.10.77 / 128）：清单下发 `bundle:tv_<台id>.png`，包里读。
    /// 没给的台（成人台这类没有公开台标源的）照旧回落到色块+缩写。
    var raw: String? = nil

    /// 台名简称：拉丁开头取前 4 个字母/数字（TVBS → TVBS），中文取前两个字
    /// （辽宁都市台 → 辽宁 · 东森新闻 → 东森 · 松视1台 → 松视 · 香蕉台 HD → 香蕉）
    private var abbr: String {
        var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = s.range(of: "（") { s = String(s[..<r.lowerBound]) }
        if let r = s.range(of: "(") { s = String(s[..<r.lowerBound]) }
        s = s.trimmingCharacters(in: .whitespaces)
        let lead = s.prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }
        if lead.count >= 2 { return String(lead.prefix(4)).uppercased() }
        var core = s
        for tail in ["频道", "综合", "台"] where core.hasSuffix(tail) {
            core.removeLast(tail.count)
        }
        let cjk = core.filter { !$0.isWhitespace && !$0.isASCII }
        return String(cjk.prefix(2))
    }

    private var hue: Double {
        var h: UInt64 = 1469598103934665603
        for b in name.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return Double(h % 360) / 360.0
    }

    /// 台标容器尺寸（1.10.99 / 150）
    ///
    /// **前几版为什么一直「没改好」**：改的全是容器（46 → 58 → 72 → 80 → 104×60 → 76），
    /// 素材本身没动过。实测包里 260 张台标：画布都是 192×192 正方形，
    /// 而 logo 真实内容只占**宽 71% × 高 37%** 的一条横带（上面 CCTV 图形、下面中文名），
    /// 其余都是白底。正方形素材塞进方形框 → 内容只剩 68×0.37 ≈ 25pt 高，字当然看不清。
    ///
    /// 而且原代码还在图外面再套一层深灰底 + 边框 + 内缩 8pt —— 白底卡片被塞进深灰方框里再缩一圈。
    ///
    /// 150 两头一起改：
    /// · 素材按内容重裁成 1.8:1 的白底圆角卡片（`tools/logos_crop.py`，内容占满、字能看清）
    /// · 这里去掉深灰底/边框/内缩，按 1.8:1 直接铺，宽度给到 120pt（原来有效内容只有约 61pt 宽）
    private var boxW: CGFloat { 120 }
    private var boxH: CGFloat { 67 }

    var body: some View {
        if let img = SeriesLogo.load(raw) {
            Image(uiImage: img)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: boxW, height: boxH)
        } else {
            colorBlock
        }
    }

    private var colorBlock: some View {
        let t = abbr
        // 色块跟真台标同一个容器尺寸（150：120×67）：一行里不会一高一矮，也不会一个宽一个窄
        let fs: CGFloat = t.count >= 4 ? 22 : (t.count == 3 ? 26 : 30)
        return ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(hue: hue, saturation: 0.58, brightness: 0.70))
            Text(t.isEmpty ? "台" : t)
                .font(.system(size: fs, weight: .heavy))
                .foregroundColor(.white)
                .minimumScaleFactor(0.7)
                .lineLimit(1)
                .padding(.horizontal, 4)
        }
        .frame(width: boxW, height: boxH)
    }
}

struct ChannelRow: View {
    let channel: ChannelDTO
    let active: Bool
    let fav: Bool
    let onTap: () -> Void
    let onFav: () -> Void
    /// **下载专区里那一颗删除（1.10.122 / 173）**
    ///
    /// 172 只给封面卡做了删除，可下载专区当时按普通列表摆，这一条路根本没有入口。
    /// 现在两条路都通：封面墙有卡片上的红垃圾桶，列表行有这一颗。
    var onDelete: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onTap) {
                HStack(spacing: 10) {
                    if let cv = channel.cover, let u = URL(string: cv) {
                        CoverThumb(url: u, remote: channel.coverRemote, healID: channel.id)
                            .id(cv + "|" + channel.id)
                    } else {
                        // 直播台：彩色台标 + 台名（18pt 加粗，一眼看清）
                        // 167：清单没给 logo 的台也按 id 再找一次（`tv_<id>.png`），
                        // 这样哪天清单漏字段，只要包里按 id 存的图还在，就照样出图，不回落到色块。
                        ChannelLogo(name: channel.name, raw: channel.logo ?? "bundle:tv_\(channel.id).png")
                            .id((channel.logo ?? channel.id) + "|" + channel.id)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(channel.name)
                            .font(.system(size: channel.cover == nil ? 18 : 15,
                                          weight: (channel.cover == nil || active) ? .semibold : .regular))
                            .lineLimit(channel.cover == nil ? 2 : 2)
                            .multilineTextAlignment(.leading)
                        if channel.cover != nil, let n = cleanNote(channel.note) {
                            Text(n)
                                .font(.system(size: 10))
                                .foregroundColor(active ? Color(white: 0.85) : Color(white: 0.55))
                                .lineLimit(1)
                        }
                    }
                    if channel.gw != nil {
                        Text("网关")
                            .font(.system(size: 8.5))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color(white: 0.25))
                            .cornerRadius(3)
                    }
                    if channel.sources.isEmpty && (channel.gw ?? "").isEmpty {
                        // 这台在清单里就是空的（台湾那批付费 OTT 台，公开转发全停推了）。
                        // 先在列表上标出来，别让人点进去盯黑屏等到超时才明白。
                        Text("暂无源")
                            .font(.system(size: 8.5))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color(white: 0.20))
                            .foregroundColor(Color(white: 0.50))
                            .cornerRadius(3)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onFav) {
                Image(systemName: fav ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundColor(fav ? .yellow : Color(white: 0.35))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)

            if let onDelete = onDelete {
                Button(action: onDelete) {
                    Image(systemName: "trash.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Color(red: 0.90, green: 0.35, blue: 0.35))
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 10)
        .padding(.vertical, channel.cover == nil ? 8 : 7)
        .contentShape(Rectangle())
        .background(active ? Color(red: 0.30, green: 0.10, blue: 0.16) : Color.clear)
        .cornerRadius(6)
        .foregroundColor(active ? .white : .init(white: 0.85))
    }
}

/// 4K 新片区 / 女优专区的封面缩略图：出自磁力站同一条目的海报
struct CoverThumb: View {
    let url: URL
    /// 包里内置的封面（`bundle:xxx.jpg`）直接同步读，不走网络：
    /// 成人A片区那 1500+ 张官方原图都在安装包里（covers_a / covers_cn），
    /// 列表一滚出来就有图，不用等网络。
    @State private var local: UIImage?

    /// `bundle:` 且在包里找不到时改用的地址（1.10.76 / 127）
    let remoteURL: URL?
    /// 主地址 403 时换上的镜像（1.10.77 / 128）：jsDelivr 整包超 50MB 会拒新文件
    @State private var mirrorURL: URL?
    /// 这一部的 id（149）：本机自愈补好的图优先显示
    let healID: String?
    @State private var healed: UIImage?

    init(url: URL, remote: String? = nil, healID: String? = nil) {
        self.url = url
        self.remoteURL = URL(string: remote ?? "")
        self.healID = healID
        _healed = State(initialValue: healID.flatMap { CoverHeal.shared.image(for: $0) })
        let raw = url.absoluteString
        guard raw.hasPrefix("bundle:") else { return }
        let fn = String(raw.dropFirst("bundle:".count))
        // **186：走带总字节上限的缓存 + 按列表尺寸降采样**，并且把 `covers_mav` 补上
        // （以前只找 covers_a / covers_cn，MissAV 区在列表视图里一张图都读不到，全靠联网求）
        if let img = CoverImage.bundled(fn, maxPixel: CoverImage.listPixel) {
            _local = State(initialValue: img)
        }
    }

    var body: some View {
        Group {
            if let img = healed {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 92, height: 122)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(white: 0.28), lineWidth: 0.5))
            } else if let img = local {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 92, height: 122)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(white: 0.28), lineWidth: 0.5))
            } else {
                remote
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .coverHealed)) { note in
            guard let id = note.object as? String, id == healID, healed == nil else { return }
            healed = CoverHeal.shared.image(for: id)
        }
    }

    private var remote: some View {
        let primary = remoteURL ?? url
        let shown = mirrorURL ?? primary
        return AsyncImage(url: shown, transaction: Transaction(animation: .easeOut(duration: 0.15))) { phase in
            switch phase {
            case .success(let img):
                img.resizable().aspectRatio(contentMode: .fill)
            case .failure:
                if mirrorURL == nil, let alt = CoverMirror.alt(primary) {
                    Color.clear.onAppear { mirrorURL = alt }
                } else {
                    ZStack {
                        Color(white: 0.18)
                        Image(systemName: "photo").font(.system(size: 14)).foregroundColor(Color(white: 0.45))
                    }
                }
            default:
                ZStack {
                    Color(white: 0.16)
                    ProgressView().scaleEffect(0.5)
                }
            }
        }
        .frame(width: 60, height: 80)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(white: 0.28), lineWidth: 0.5))
    }
}

// MARK: - 播放区

struct PlayerPane: View {
    @ObservedObject var store: LiveStore
    @Binding var showLists: Bool
    @ObservedObject private var engine: MPVEngine
    /// 网页内嵌播放的状态（MissAV 区，1.10.88 / 139）
    @ObservedObject private var web: WebBox
    /// 离线下载账本（1.10.101 / 152）
    @ObservedObject private var offline = Offline.shared
    /// 控制条收起来 = 全屏只看画面（点画面任意处切回来）
    @State private var chromeHidden = false
    /// 画面铺满（等比放大裁掉多余边缘）/ 完整显示（可能留黑边）。
    /// **默认完整显示**：整幅画面全在，台标、字幕、边角一个都不切。
    /// 双击画面切换铺满，切的时候中间闪一下提示。
    /// 画面铺法：还原比例 / 铺满 / 拉伸（1.10.67 / 118 给的三档按钮）
    @State private var fitMode = FitMode.fit
    @State private var fillTip: String? = nil
    @State private var fillTipToken = 0
    @State private var hideToken = 0
    /// 单击延迟执行用的句柄（双击来了就取消掉，避免两下都生效）
    @State private var pendingTap: DispatchWorkItem? = nil
    /// 点播进度条：是否正在拖、拖到哪儿、拖动提示（磁力片拖到没下到的位置会说清在缓冲）
    @State private var scrubbing = false
    @State private var scrubPos: Double = 0
    @State private var seekTip: String? = nil
    @State private var seekTipToken = 0
    /// 字幕面板（本地导入 / 在线搜索 / 偏差微调）
    @State private var showSubPanel = false

    init(store: LiveStore, showLists: Binding<Bool>) {
        _store = ObservedObject(wrappedValue: store)
        _showLists = showLists
        _engine = ObservedObject(wrappedValue: store.engine)
        _web = ObservedObject(wrappedValue: store.webBox)
    }

    private var showLoading: Bool { engine.videoWidth == 0 }

    /// 顶栏（台名 + 状态 + 自检入口 + 列表开关）。抽出来给 body 减负。
    @ViewBuilder
    private var topBar: some View {
    HStack(spacing: 10) {
        Text(store.current?.name ?? "未选台")
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(.white)
            .lineLimit(1)
        Text(store.webMode ? web.status : store.status)
            .font(.system(size: 11))
            .foregroundColor(.white.opacity(0.6))
            .lineLimit(1)
        // 不是「还原比例」时挂个牌子：用户最容易卡在「怎么这个台被裁了/被拉扁了」，
        // 牌子直接写明现在是哪一档，双击画面就能还原，不用猜。
        if !store.webMode, fitMode != FitMode.fit {
            Text(fitMode.title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Color(red: 0.99, green: 0.84, blue: 0.36))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.white.opacity(0.15)))
        }
        Spacer()
        Button {
            // 磁力片播不出来时，用户第一件事就是找「到底卡在哪」。
            // 自检入口必须在主界面上，不能只在设置第二屏。
            NotificationCenter.default.post(name: .zakaShowDiag, object: nil)
        } label: {
            Image(systemName: "stethoscope")
                .font(.system(size: 17))
                .foregroundColor(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        Button { withAnimation(.easeInOut(duration: 0.18)) { showLists.toggle() } } label: {
            Image(systemName: showLists
                  ? "sidebar.left"
                  : "list.bullet")
                .font(.system(size: 18))
                .foregroundColor(.white)
                .frame(width: 52, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(LinearGradient(colors: [Color.black.opacity(0.72), Color.clear],
                               startPoint: .top, endPoint: .bottom))
    }

    /// 点播进度条。单独拎出来同样是为了压 body 的推断负担（里面还有 if let 提示）。
    ///
    /// 只对有真实时长的片显示（直播台内核报 0/inf，这里自然不出现）。
    /// 网页模式读页面 `<video>`、拖动直接给 currentTime；原生照旧走内核。
    @ViewBuilder
    private var progressBar: some View {
    // 进度条：原生看内核上报的时长，网页看页面 <video> 的 duration
    // （网页模式下内核是停的，engine.duration 恒为 0，以前这条就不出现）。
    if playDuration > 1 {
        HStack(spacing: 10) {
            Text(fmtClock(scrubbing ? scrubPos : playPosition))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundColor(.white.opacity(0.9))
                .frame(width: 46, alignment: .trailing)

            Slider(
                value: Binding(
                    get: {
                        let d = max(1, playDuration)
                        let v = scrubbing ? scrubPos : playPosition
                        return min(max(v, 0), d)
                    },
                    set: { scrubPos = $0; scrubbing = true }
                ),
                in: 0...max(1, playDuration),
                onEditingChanged: { editing in
                    if editing {
                        // 拖的时候别让控制条自己收走
                        scheduleHide()
                    } else {
                        let target = scrubPos
                        scrubbing = false
                        if store.webMode {
                            // 网页模式：直接改页面 <video> 的 currentTime
                            web.seek(target)
                        } else {
                            engine.seek(to: target)
                        }
                        if !store.webMode, store.isMagnetPlayback, target > engine.bufferedTo + 3 {
                            seekTipToken += 1
                            let token = seekTipToken
                            seekTip = "这一段还没下到 · 正在缓冲，等几秒出画面"
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
                                if token == seekTipToken { seekTip = nil }
                            }
                        }
                        scheduleHide()
                    }
                }
            )
            .tint(.white)
            .frame(height: 30)

            Text(fmtClock(playDuration))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundColor(.white.opacity(0.6))
                .frame(width: 46, alignment: .leading)

            if let tip = seekTip {
                Text(tip)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.75))
                    .lineLimit(1)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 2)
    }
    }

    /// 画面层。两条路各一支，同样是为了不给 body 添类型推断负担：
    /// 网页模式 = 页面自己的播放器铺满整块（比例页面自己保）；
    /// 原生 = 内核画面按真实比例算死、摆正中。
    @ViewBuilder
    private func stage(_ geo: GeometryProxy) -> some View {
        if store.webMode {
            WebSurface(box: web)
                .frame(width: geo.size.width, height: geo.size.height)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
        } else {
            // **170：画面层永远是整块播放区，一像素都不外扩。**
            //
            // 以前铺满靠"把这一层放大到比屏幕还大、再裁掉溢出"，只要中间任何一环
            // （外层裁切 / 渲染分辨率封顶 / 内核对画布的理解）差一点，屏幕上就留一条黑，
            // 而且三档怎么点都不动。现在这一层就是播放区本身，
            // 「还原 / 铺满 / 拉伸」由里面按实测的画面矩形精确缩放平移（见 ZKStageView）。
            MPVSurface(engine: engine, mode: fitMode)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .onAppear { logGeom(box: geo.size) }
                .onChange(of: fitMode) { _ in logGeom(box: geo.size) }
        }
    }

    /// 网页模式下内核没有画面尺寸，不能拿 showLoading 判；页面加载完就交给页面自己。
    private var stageLoading: Bool {
        if store.webMode {
            return !web.ready
                && !web.status.contains("页面已加载")
                && !web.status.contains("点一下画面")
        }
        return showLoading
    }

    /// 进度条读数：原生读内核，网页读页面 <video>（网页模式内核是停的，恒为 0）。
    private var playDuration: Double { store.webMode ? web.duration : engine.duration }
    private var playPosition: Double { store.webMode ? web.time : engine.position }

    /// 底部按钮行单独拎出来：**body 里的分支一多，Swift 的类型推断会直接超时**。
    /// 139 第一轮 CI 就是挂在 `App.swift:1326 unable to type-check this expression in reasonable time`
    /// ——网页模式那两个 if/else 一进来，整个 body 表达式就超过推断预算了。
    @ViewBuilder
    private var bottomBar: some View {
                HStack(spacing: 12) {
                    Button { store.step(-1) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "backward.end.fill").font(.system(size: 16))
                            Text("上一台").font(.system(size: 15, weight: .medium))
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 46)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        // 网页模式下内核是停的，暂停要打到页面自己的 <video> 上
                        if store.webMode { web.playPause() } else { engine.togglePause() }
                    } label: {
                        Image(systemName: (store.webMode ? web.paused : engine.paused)
                              ? "play.fill" : "pause.fill")
                            .font(.system(size: 22))
                            .frame(width: 52, height: 46)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button { store.step(1) } label: {
                        HStack(spacing: 6) {
                            Text("下一台").font(.system(size: 15, weight: .medium))
                            Image(systemName: "forward.end.fill").font(.system(size: 16))
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 46)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if store.webMode {
                        // 网页里音量归系统管（iOS 上 <video>.volume 只读），
                        // 摆一个拖不动的滑块只会让人以为坏了，直接说明。
                        HStack(spacing: 5) {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.system(size: 13))
                            Text("音量用机身键").font(.system(size: 12))
                        }
                        .foregroundColor(.white.opacity(0.6))
                    } else {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.system(size: 14))
                            .foregroundColor(.white.opacity(0.7))
                        Slider(value: Binding(get: { Prefs.volume }, set: { v in
                            Prefs.volume = v
                            store.engine.setVolume(v)
                        }), in: 0...100)
                        .frame(width: 120)
                    }

                    Spacer()

                    if store.webMode {
                        // 网页模式下没有「换源」这回事（片源页就一个），
                        // 但页面卡住/白屏时要能重开一次
                        Button { web.reload() } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.clockwise").font(.system(size: 15))
                                Text("重载页面").font(.system(size: 14, weight: .medium))
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 46)
                            .background(Color.white.opacity(0.18))
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button { store.switchSource() } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 15))
                                Text(store.sourceCount > 1
                                     ? "换源 \(min(store.sourceIndex + 1, store.sourceCount))/\(store.sourceCount)"
                                     : "换源")
                                .font(.system(size: 14, weight: .medium))
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 46)
                            .background(Color.white.opacity(store.sourceCount > 1 ? 0.18 : 0.08))
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(store.sourceCount <= 1)
                    }

                    // **存到本机（1.10.101 / 152）**：看到喜欢的点一下，整片下进 iPad
                    if !store.webMode, let cur = store.current, offline.canDownload(cur) {
                        OfflineButton(channel: cur)
                    }

                    // 铺满三档和字幕都是内核那套（engine），网页模式下没有意义，藏起来别摆假控件
                    if !store.webMode {
                    // **画面铺法三档（1.10.67 / 118）**：夜匣那套常用全屏按钮照过来
                    // 铺满（等比裁边）/ 还原比例（留黑边）/ 拉伸（非等比铺满）
                    HStack(spacing: 4) {
                        ForEach(FitMode.allCases, id: \.rawValue) { m in
                            Button { applyFit(m) } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: m.icon).font(.system(size: 13))
                                    Text(m.title).font(.system(size: 13, weight: .medium))
                                }
                                .padding(.horizontal, 10)
                                .frame(minHeight: 40)
                                .background(Color.white.opacity(fitMode == m ? 0.30 : 0.10))
                                .clipShape(Capsule())
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    // **字幕（1.10.67 / 118）**：本地导入 / 在线搜 / 偏差微调
                    Button { showSubPanel = true; showChrome() } label: {
                        HStack(spacing: 5) {
                            Image(systemName: engine.subLabel.isEmpty
                                  ? "captions.bubble" : "captions.bubble.fill")
                                .font(.system(size: 15))
                            Text("字幕").font(.system(size: 13, weight: .medium))
                        }
                        .padding(.horizontal, 11)
                        .frame(minHeight: 40)
                        .background(Color.white.opacity(engine.subLabel.isEmpty ? 0.10 : 0.26))
                        .clipShape(Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    }

                    // **140：网页播放入口撤掉了。**
                    // 用户明确说「不喜欢网页播放，还是喜欢播放器播放」——
                    // 那个「网页播放 / 原生播放」的切换按钮不再出现在控制条上。
                    // 播放层的代码先留着不删（万一哪天要回去），但界面不再给这个选择，
                    // 点开 MissAV 就是 App 自己的播放器起播。

                    if let c = store.current {
                        Button { store.toggleFav(c) } label: {
                            Image(systemName: store.favorites.contains(c.id) ? "star.fill" : "star")
                                .font(.system(size: 19))
                                .foregroundColor(store.favorites.contains(c.id) ? .yellow : .white)
                                .frame(width: 46, height: 46)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    // 全屏：收起控制条，画面铺满整屏
                    Button { hideChrome() } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 18))
                            .frame(width: 52, height: 46)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(LinearGradient(colors: [Color.clear, Color.black.opacity(0.78)],
                                           startPoint: .top, endPoint: .bottom))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                // 默认「完整」：整幅画面全放进来，台标字幕一个都不切，多出来的地方留黑边；
                // 双击画面可切「铺满」（等比放大到溢出、裁掉边缘，不拉伸）。
                // 内核固定 keepaspect=yes / panscan=0，等比出画，不会被拉扁。
                // 画面矩形自己算、自己摆到正中：
                // 以前是 aspectRatio + frame 让系统去推，容器尺寸一变（收放列表、转屏、控制条出现）
                // 就会错位，用户看到的就是「画面贴在上边/左边、另一边一大片黑」。
                // 现在宽高按视频真实比例算死，再用 position 摆到容器正中心 —— 永远居中、永远不变形。
                stage(geo)

                // 点画面：单击显示 / 收起控制条；双击：铺满 / 完整显示（没有按钮，不占画面）
                //
                // 这两个手势必须自己做防抖：SwiftUI 把单击和双击叠在同一个视图上时，
                // 双击那一下会先把单击也触发一次 —— 表现就是「想切铺满，结果控制条先弹出来」，
                // 或者控制条刚收起来又被双击带出来，看着像闪。单击延迟 0.26 秒确认没有第二下再执行。
                // 网页模式下这一层不加：它会把页面自己的播放键、音量条全挡住。
                // 网页那边自己挂了一个不吞点击的手势，点画面照样能呼出控制条。
                if !store.webMode {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { onDoubleTap() }
                        .onTapGesture { onSingleTap() }
                }

                // 双击切换时中间闪一下，免得不知道有没有生效
                if let tip = fillTip {
                    Text(tip)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(Color.black.opacity(0.62))
                        .clipShape(Capsule())
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                if stageLoading {
                    VStack(spacing: 10) {
                        ProgressView().progressViewStyle(.circular).tint(.white)
                        Text(store.current?.name ?? "ZakaTV")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(.white)
                        Text(store.webMode ? web.status : store.status)
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.65))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    .allowsHitTesting(false)
                }

                VStack(spacing: 0) {
                    topBar

                    Spacer()

                    // **点播进度条（8 大系列区 / 女优专区）**
                    // 用户原话：「播放的时候应该增加可以手点就出现的进度条，不用的时候自动消失」。
                    // 所以它挂在控制条里：点画面出来、5 秒不碰跟着控制条一起收。
                    // 只对有真实时长的片显示（直播台内核报 0/inf，这里自然不出现）。
                    // 磁力片是边下边播：拖到还没下到的位置会先等数据，
                    // 松手时按 `bufferedTo` 直接说清「这段还在缓冲」，不让用户以为拖坏了。
                    // **119 修：不再限定磁力片。** 成人A片区里 115 云盘那批（c115）也是点播清单，
                    // 内核报得出时长；以前 `isMagnetPlayback` 这一条把它们全挡在门外 → 进度条整个不出现。
                    // 现在只要有时长（>1 秒；直播台报 0/inf 自然不出现）就显示，115 点播也能拖。
                    progressBar


                    bottomBar
                }
                .opacity(chromeHidden ? 0 : 1)
                .allowsHitTesting(!chromeHidden)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .animation(.easeInOut(duration: 0.18), value: chromeHidden)
        }
        .background(Color.black)
        // 画面铺到整屏（含状态栏那一块）
        .ignoresSafeArea()
        .sheet(isPresented: $showSubPanel) {
            SubPanel(store: store, isPresented: $showSubPanel)
        }
        .onAppear {
            engine.setFitMode(fitMode)
            // 网页模式：点画面呼出控制条。手势挂在 WebSurface 上（不吞页面自己的点击），
            // 不能走上面那层 Color.clear —— 那会把页面播放键、音量条全挡住。
            web.onTap = { showChrome() }
            // 起台就是全屏：只留画面，点一下才出控制条
            if store.current != nil { chromeHidden = true }
        }
        .onChange(of: store.webMode) { on in
            // 切进网页播放：直接全屏看画面，跟点开一部片的观感一致
            if on { chromeHidden = true }
        }
        .onChange(of: store.current?.id) { _ in
            guard let cur = store.current else { return }
            // 点开台 → 收列表、进全屏
            if showLists { withAnimation(.easeInOut(duration: 0.18)) { showLists = false } }
            // 只认这个台自己设过的铺法；没设过一律「还原比例」。
            // **151：这里原来还会退到一个旧全局铺法键（铺满/拉伸会留在里面）——
            // 就是「所有区所有台有的打开就被裁/被拉扁」的根。现在那个键已经不读了，
            // 启动时还会被清掉，见 Prefs.legacyFramingKeys。**
            fitMode = Prefs.fitFor(cur.id) ?? .fit
            fillTip = nil
            engine.setFitMode(fitMode)
            chromeHidden = true
            // 切片把进度条状态清掉，别带着上一部的拖动位置和提示
            scrubbing = false
            scrubPos = 0
            seekTip = nil
            seekTipToken += 1
        }
    }

    /// 播区内画面该占多大：按视频真实比例、按「完整 / 铺满」算死，
    /// 再由 position 摆到正中。不交给 SwiftUI 的 aspectRatio 推，避免容器一变就错位。
    private func displaySize(in box: CGSize) -> CGSize {
        let a = max(videoAspect, 0.2)
        guard box.width > 2, box.height > 2 else { return box }
        let boxA = box.width / box.height
        switch fitMode {
        case .stretch:
            // 拉伸：画面直接铺满整块。内核这时候是 keepaspect=no，
            // 所以这里必须给出「整块」的尺寸，否则会被裁成等比。
            return box
        case .cover:
            // 铺满：等比放大到盖住整个播放区，多出来的边裁掉（绝不拉伸）。
            // **166：这里必须硬保证两个方向都不小于播放区。**
            // 比例再怎么偏，也不许让播放区露黑底 —— 以前这里靠"算得准"，
            // 只要比例差一点（带像素比的片、换源那一拍的中间值），
            // 画面就缩在中间、右边留一条黑，用户看到的就是"点了铺满没反应"。
            return CGSize(width: max(box.width, box.height * a),
                          height: max(box.height, box.width / a))
        case .fit:
            // 还原比例：整幅画面全放进来，多出来的地方留黑边（上下 / 左右对称）
            return boxA > a
                ? CGSize(width: box.height * a, height: box.height)
                : CGSize(width: box.width, height: box.width / a)
        }
    }

    /// 真·画面自检：把播放区、视频、实际显示矩形、四条黑边的像素数全记进自检页。
    /// 以前的「自检」只记能不能出画，压根没量过画面摆在哪儿 —— 所以屏幕上一大片黑它照样显示正常。
    private func logGeom(box: CGSize) {
        guard box.width > 2, box.height > 2 else { return }
        // **172：显示外层真正生效的那一块**（ZKStageView 布局完回写）。
        // 171 这里读的是归一化矩形，量不到就写「还没量到」，可画面到底摆在哪一句都没说，
        // 真机上根本没法定案。现在写像素级的位置 + 它是「量」出来的还是「按比例」算的。
        let applied = engine.picApplied
        let f = engine.picFrac
        let pic: String
        if applied.width > 1, applied.height > 1 {
            pic = String(format: "画面 %.0f×%.0f 位于 %.0f,%.0f（%@）",
                         applied.width, applied.height,
                         applied.minX, applied.minY, engine.picAppliedBy)
        } else if f.width > 0.02 {
            pic = String(format: "画面 %.0f×%.0f 位于 %.0f,%.0f（内核归一）",
                         f.width * box.width, f.height * box.height,
                         f.minX * box.width, f.minY * box.height)
        } else {
            pic = "画面 还没量到"
        }
        Diag.shared.addThrottled(
            String(format: "画面自检 播放区 %.0f×%.0f 视频 %ld×%ld · %@ · %@ · 画布比 %.3f",
                   box.width, box.height, engine.videoWidth, engine.videoHeight,
                   pic, fitMode.title, engine.canvasAspect),
            key: "geom", seconds: 2)
    }

    /// 视频真实比例（内核上报的显示宽高，已经把像素比和旋转算进去）。
    ///
    /// **151：不能一拿不到就退回 16:9。** 换台/重连那一刻内核还没报新流尺寸，
    /// 老代码直接给 16:9 —— 4:3 的老台一打开就是「宽画幅 + 上下大黑边」，
    /// 等尺寸报上来才跳成正常，用户看到的就是「有的台打开就这样、播一播又正常了」。
    /// 现在按这个顺序取：内核这一代的实测尺寸 → 这个台上次量到的比例 →
    /// 播放器上一次的好比例 → 16:9（真的一次都没量到过才用）。
    private var videoAspect: CGFloat {
        // **166：内核自己算的显示宽高比排第一。**
        // 它是把像素比（SAR）、旋转、变形像素全算完的"这块画面该显示成多宽"。
        // 以前从 dwidth/dheight 现算，1440×1080 这种带像素比的片会被当成 4:3，
        // 铺满照 4:3 放大 → 画面只盖住中间，两侧各留一条黑，怎么点都不消失。
        let rep = CGFloat(engine.reportedAspect)
        if rep > 0.2, rep < 6 { return rep }
        let vw = CGFloat(max(engine.videoWidth, 0))
        let vh = CGFloat(max(engine.videoHeight, 0))
        if vw > 2, vh > 2 {
            let r = vw / vh
            if r > 0.2, r < 6 { return r }
        }
        if let id = store.current?.id, let r = Prefs.aspectFor(id) { return r }
        let last = CGFloat(engine.lastGoodAspect)
        if last > 0.2, last < 6 { return last }
        return 16.0 / 9.0
    }

    /// 双击画面：铺满 ↔ 完整画面（不留按钮，画面上一个控件都不压）
    private func onDoubleTap() {
        pendingTap?.cancel()
        pendingTap = nil
        toggleFill()
    }

    /// 单击：0.26 秒内没有第二下才切控制条
    private func onSingleTap() {
        pendingTap?.cancel()
        let w = DispatchWorkItem { toggleChrome() }
        pendingTap = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26, execute: w)
    }

    private func toggleFill() {
        // 双击：铺满 ↔ 还原比例（第三档「拉伸」只在按钮里给，双击不会误触发变形）
        applyFit(fitMode == .cover ? .fit : .cover)
    }

    /// 换铺法：立刻生效、按台记住，并在中间闪一下提示
    ///
    /// **148：不再写全局默认。** 以前这里同时写 `Prefs.fitMode`（全局），
    /// 于是你在某一个台双击切了「铺满」，之后每个新台都继承铺满、边缘被裁，
    /// 用户看到的就是「画面全是像截断了一样」。现在只记这一台，
    /// 没单独设过的台一律从「还原比例」开始（整幅画面全在，一个边都不切）。
    private func applyFit(_ m: FitMode) {
        fitMode = m
        if let id = store.current?.id { Prefs.setFitFor(id, m) }
        engine.setFitMode(m)
        Diag.shared.add("画面铺法 · \(m.title)")
        fillTipToken += 1
        let token = fillTipToken
        fillTip = m.title
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
            guard token == fillTipToken else { return }
            fillTip = nil
        }
    }

    private func toggleChrome() {
        if chromeHidden { showChrome() } else { hideChrome() }
    }

    private func showChrome() {
        chromeHidden = false
        scheduleHide()
    }

    private func hideChrome() {
        hideToken += 1
        chromeHidden = true
    }

    /// 控制条不再动它 5 秒后自动收起（全屏看台时不该一直挂着按钮）。
    /// 点播进度条也吃这条：拖完松手 5 秒就跟着一起收，不用时画面上一个控件都不留。
    private func scheduleHide() {
        hideToken += 1
        let token = hideToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            guard token == hideToken, !chromeHidden, !scrubbing else { return }
            chromeHidden = true
        }
    }

    /// 进度条上的时间：0:24 / 1:02:33。直播台的 inf / 负数一律显示 0:00。
    private func fmtClock(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let t = Int(s.rounded())
        if t >= 3600 {
            return String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
        }
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

// MARK: - 设置

/// 封面自愈那一块单独立出来（1.10.98 / 149）。
///
/// 不直接塞进 SettingsSheet 的 Form 里：那个 body 已经很长，再加一段
/// 会被 SwiftUI 的类型推断拖到超时（146 / 147 那两版就是这么栽的），
/// 抽成独立 View 之后两边的推断预算互不影响。
struct CoverHealSection: View {
    @ObservedObject var store: LiveStore
    @ObservedObject private var heal = CoverHeal.shared

    var body: some View {
        Section("封面自愈") {
            Text("装包时有一批片的封面是重复的：同一个区里好几部不同的片，摆的是同一张图（打包时抽帧取错，不是显示问题）。这里按番号/片名去源站把每部自己的官方封面取回来，存在这台 iPad 上，取到一张换一张。\n\n女优区/LTX/4K 里还有 1000 多部是直接挂 115 网盘的、**没有番号**：按片名搜不到官网页，115 的图床（static.115.com）也已经注销，只能从**这一部自己的云盘清单里抽一帧**—— 进到这类区会自动抽 8 张，想一口气补完就点下面第三颗按钮。")
                .font(.footnote)
            Toggle("进到这类区时自动补（一次最多 12 张）", isOn: Binding(
                get: { Prefs.coverHealAuto },
                set: { Prefs.coverHealAuto = $0 }))
            Button(heal.running
                   ? "正在补 · \(heal.doneCount)/\(heal.totalCount)（补好 \(heal.okCount) 张）"
                   : "补这个区的封面") {
                guard !heal.running else { return }
                var titles: [String: String] = [:]
                for c in store.visibleChannels { titles[c.id] = c.name }
                heal.run(ids: store.visibleChannels.map { $0.id }, titles: titles)
            }
            .disabled(heal.running || store.visibleChannels.isEmpty)
            Button("补全部区（一批最多 40 张）") {
                guard !heal.running else { return }
                var ids: [String] = []
                var titles: [String: String] = [:]
                for g in store.playlist.groups {
                    for c in g.channels {
                        ids.append(c.id)
                        titles[c.id] = c.name
                    }
                }
                heal.run(ids: ids, titles: titles, limit: 40)
            }
            .disabled(heal.running)
            // 157：没有番号的那批（女优区 / LTX / 4K 里直接挂 115 网盘的片）上面那颗按钮够不着 ——
            // 它们既搜不到官网页，115 的图床也注销了，只能从**这一部自己的云盘清单里抽一帧**。
            // 进区时会自动抽 8 张，这条是给「想一口气补完」用的：一部要 3~10 秒，1000 多部就是几个钟头，随时能停。
            Button("从 115 云盘抽帧补没有番号的那批（一次 200 张，慢，可停）") {
                guard !heal.running else { return }
                var items: [(id: String, pc: String, name: String)] = []
                for g in store.playlist.groups {
                    for c in g.channels {
                        let cov = (c.cover ?? "").replacingOccurrences(of: "bundle:", with: "")
                        guard cov.isEmpty || cov.hasPrefix("fill_") else { continue }
                        if let u = c.sources.compactMap({ $0.url }).first(where: { $0.hasPrefix("c115:") }) {
                            items.append((c.id, String(u.dropFirst("c115:".count)), c.name))
                        }
                    }
                }
                heal.run115(items, limit: 200)
            }
            .disabled(heal.running)
            if !heal.line.isEmpty {
                Text(heal.line)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if heal.running {
                Button("停下") { heal.stop() }
            }
            Button("清空补过的封面，重新来一遍") {
                guard !heal.running else { return }
                heal.resetAll()
            }
            .disabled(heal.running)
            Text("取图走的是这台设备自己的网络：源站和它的图床都按出口拦，部署机那边一律 403，所以只能在 App 里取。取不到的那几张会留 24 小时再试，不会一直撞。")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }
}

/// 播放控制条上的「存到本机」（1.10.101 / 152）
///
/// 单独抽出来是因为 PlayerPane 的 body 已经很大了 —— 再往里塞一段带 switch 的
/// 表达式，容易撞上 SwiftUI 的类型推断超时（146/147 那两版就是这么栽的）。
struct OfflineButton: View {
    let channel: ChannelDTO
    @ObservedObject private var off = Offline.shared

    var body: some View {
        Button { off.toggle(channel) } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 15))
                Text(title).font(.system(size: 14, weight: .medium))
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .background(Color.white.opacity(off.state(channel.id).isDone ? 0.26 : 0.18))
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(off.state(channel.id).isDone)
    }

    private var icon: String {
        switch off.state(channel.id) {
        case .working: return "stop.circle"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle"
        case .none: return "arrow.down.circle"
        }
    }

    private var title: String {
        switch off.state(channel.id) {
        case .working(let p): return "存中 \(Int(p * 100))%"
        case .done: return "已存本机"
        case .failed: return "存失败 · 重试"
        case .none: return "存到本机"
        }
    }
}

/// 设置页里的「离线下载」一节（1.10.101 / 152）
struct OfflineSection: View {
    @ObservedObject private var off = Offline.shared
    @Binding var show: Bool

    var body: some View {
        Section("离线下载（存到本机）") {
            HStack {
                Text("已存 \(off.count) 部")
                Spacer()
                Text(off.totalText)
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
            }
            if off.count > 0 {
                Button("查看 / 删除已存的片") { show = true }
            }
            Text("片子上点右上角 ⬇ 就把整片下进 iPad；存过的片直接从本机播，出门没网也能看，不耗流量。")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }
}

struct SettingsSheet: View {
    @ObservedObject var store: LiveStore
    @ObservedObject private var sc = SelfCheckModel.shared
    @ObservedObject private var nb = NodeBenchModel.shared
    @ObservedObject private var heal = CoverHeal.shared
    /// 离线下载（1.10.101 / 152）：这一节抽成了 OfflineSection，这里只留开关
    @State private var showOffline = false
    @Environment(\.dismiss) private var dismiss
    @State private var diag = ""
    @State private var pass = Prefs.adultPass
    @State private var remoteMsg = ""
    @State private var copied = false
    /// 137：自检报告复制后的即时反馈（原来点了按钮没有任何回应，用户以为「复制不了」）
    @State private var copiedReport = false
    @State private var fastOK = 0
    @State private var fastBad = 0
    @State private var showEmpty = Prefs.showEmptyChannels
    @State private var autoBest = Prefs.autoBest
    @State private var subText = ""
    @State private var subMsg = ""
    @State private var subRunning = false
    @State private var vmgSvc = Prefs.vmgPlayService
    @State private var vmgTest = ""
    @State private var vmgTesting = false
    @State private var c115Msg = ""
    @State private var c115Testing = false
    @State private var cloud4K = Prefs.cloud4K

    private func firstCloudPickcode() -> String? {
        for g in store.playlist.groups {
            for c in g.channels {
                for s in c.sources {
                    guard let u = s.url, u.hasPrefix("c115:") else { continue }
                    let pc = String(u.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    if pc.count >= 8 { return pc }
                }
            }
        }
        return nil
    }

    private func firstMagnetHash() -> String? {
        for g in store.playlist.groups {
            for c in g.channels {
                for s in c.sources {
                    guard let u = s.url, u.hasPrefix("vmg:") else { continue }
                    let h = String(u.dropFirst(4))
                    if h.count == 40 { return h }
                }
            }
        }
        return nil
    }

    var body: some View {
        NavigationView {
            Form {
                CoverHealSection(store: store)
                // 离线下载（1.10.101 / 152）
                // **抽成独立 View**：这个 Form 已经很长了，146/147 就是因为往里再塞一段
                // 触发「类型推断超时」编译失败。独立的 View 两边预算互不影响。
                OfflineSection(show: $showOffline)
                Section("4K 新片 · 磁力点播") {
                    Text("点开就播：App 自带磁力引擎，在 iPad 本机起任务、边下边读喂给播放内核，不需要电脑 / NAS / 任何外部服务。")
                        .font(.footnote)
                    Button(vmgTesting ? "自检中…（最多 60 秒）" : "磁力自检（拿清单第一部片真跑一遍）") {
                        guard !vmgTesting else { return }
                        vmgTesting = true
                        vmgTest = "正在读取清单…"
                        Task { @MainActor in
                            guard let ih = firstMagnetHash() else {
                                vmgTest = "清单里没找到磁力片"
                                vmgTesting = false
                                return
                            }
                            vmgTest = "开始自检 · \(ih.prefix(8))"
                            let lines = await MagnetEngine.shared.selfTest(ih, wait: 30)
                            vmgTest = lines.joined(separator: "\n")
                            vmgTesting = false
                            diag = Diag.shared.dump()
                        }
                    }
                    .disabled(vmgTesting)
                    if !vmgTest.isEmpty {
                        Button("复制自检结果") { UIPasteboard.general.string = vmgTest }
                        Text(vmgTest)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    TextField("可选：外部播放服务 http://192.168.1.10:8080", text: $vmgSvc)
                        .keyboardType(.URL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .onSubmit { Prefs.vmgPlayService = vmgSvc }
                    Button("保存外部播放入口") {
                        Prefs.vmgPlayService = vmgSvc
                        remoteMsg = vmgSvc.isEmpty ? "已清空外部播放入口" : "外部播放入口已保存"
                    }
                    Text("这一项只在「本机引擎连不上做种的人」时才会用到：填了就走那台机器转流，不填就纯本机播。")
                        .font(.footnote)
                        .foregroundColor(.secondary)

                }
                Section("115 云盘 · 登录态已内置") {
                    Text("这个号的登录态已经打进安装包里，装上就能播，不用每次再登录。点开的片子走 115 自己的播放通道，不占 iPad 空间。")
                        .font(.footnote)
                    HStack {
                        Text("账号")
                        Spacer()
                        Text("UID \(String(C115.uid.prefix(8)))…").foregroundColor(.secondary)
                    }
                    Button(c115Testing ? "自检中…（最多 12 秒）" : "115 自检（拿清单第一部云盘片真取一次）") {
                        guard !c115Testing else { return }
                        c115Testing = true
                        c115Msg = "正在取清单…"
                        Task { @MainActor in
                            guard let pc = firstCloudPickcode() else {
                                c115Msg = "清单里还没有云盘片源（这一版清单的片子还是磁力那批）"
                                c115Testing = false
                                return
                            }
                            let r = await C115.probe(pickcode: pc)
                            c115Msg = r
                            Diag.shared.add("115 自检 · \(r)")
                            c115Testing = false
                        }
                    }
                    if !c115Msg.isEmpty {
                        Text(c115Msg).font(.system(size: 12)).foregroundColor(.secondary)
                    }
                }
                Section("115 云盘画质") {
                    Toggle("走 4K 档（默认关：1080P）", isOn: $cloud4K)
                        .onChange(of: cloud4K) { v in
                            Prefs.cloud4K = v
                            PlaylistRelay.shared.flushPlaylistCache()
                            c115Msg = v
                                ? "已切到 4K：单条流要 8~10Mbps，网速不够会缓冲。重新点开该片生效。"
                                : "已切到 1080P：3Mbps，网速压力小。重新点开该片生效。"
                        }
                    Text(cloud4K
                         ? "现在拉 3840×2160 那档（约 7.5Mbps）。片源本来就只有 4K 的，照样给 4K。"
                         : "现在拉 1920×1080 那档（约 3Mbps），4K 档直接不给内核，它没得挑。想要 4K 就把上面这个打开。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    HStack {
                        Text("点开时取的档位")
                        Spacer()
                        Text(cloud4K ? "3840×2160 · 4K" : "1920×1080 · 1080P").foregroundColor(.secondary)
                    }
                }
                Section("清单") {
                    HStack {
                        Text("当前清单版本")
                        Spacer()
                        Text("v\(store.playlist.version)").foregroundColor(.secondary)
                    }
                    HStack {
                        Text("分组 / 台数")
                        Spacer()
                        Text("\(store.groups.count) / \(store.channels.count)").foregroundColor(.secondary)
                    }
                    HStack {
                        Text("包里自带版本")
                        Spacer()
                        Text("v\(store.builtinVersion)").foregroundColor(.secondary)
                    }
                    if !SourceRepo.lastBuiltinStatus.isEmpty {
                        Text("包里清单：\(SourceRepo.lastBuiltinStatus)")
                            .font(.system(size: 11)).foregroundColor(.secondary)
                    }
                    HStack {
                        Text("这份清单来自")
                        Spacer()
                        Text(store.playlistIsRemote ? "线上" : "包里自带").foregroundColor(.secondary)
                    }
                    if !SourceRepo.lastRemoteStatus.isEmpty {
                        Text("上次联网结果：\(SourceRepo.lastRemoteStatus)")
                            .font(.system(size: 11)).foregroundColor(.secondary)
                    }
                    if !remoteMsg.isEmpty {
                        Text(remoteMsg).font(.system(size: 12)).foregroundColor(.secondary)
                    }
                    Button("检查并更新清单") {
                        Task { @MainActor in
                            remoteMsg = "正在检查…"
                            remoteMsg = await store.syncPlaylist(force: true)
                        }
                    }
                }

                Section("订阅节点（把你机场的全部节点加进来）") {
                    Text("粘机场订阅链接（或直接粘 ss:// 列表）。导进来的节点跟内置这 \(SsPool.builtin.count) 个一起体检、一起走隧道，节点变了再导一次就行，不用重装。只收 Shadowsocks + chacha20-ietf-poly1305，其它协议隧道连不上，会如实跳过去。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    TextField("https://…/sub?token=…", text: $subText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(size: 12))
                    Button(subRunning ? "导入中…" : "导入订阅") {
                        subRunning = true
                        subMsg = ""
                        SubImport.pull(subText) { msg in
                            subMsg = msg
                            subRunning = false
                        }
                    }
                    .disabled(subRunning)
                    HStack {
                        Text("已导入")
                        Spacer()
                        Text("\(SubImport.items.count) 个").foregroundColor(.secondary)
                    }
                    if !subMsg.isEmpty {
                        Text(subMsg).font(.system(size: 11)).foregroundColor(.secondary)
                    }
                    if !SubImport.items.isEmpty {
                        Button("清空导入的节点") {
                            SubImport.clear()
                            subMsg = "已清空，回到内置 \(SsPool.builtin.count) 个"
                        }
                        .foregroundColor(.red)
                    }
                }

                Section("节点体检 / 节点自检（按区测全部节点）") {
                    Text("清单里每个区挑最多 3 台代表台，同一台源上的「直连」和「这 \(SsPool.nodes.count) 个节点」逐条串行各打一遍，一路跟到真分片（302 → m3u8 → 分片），看谁真拿到数据——不看延迟。每个区各自比出「直连还是走哪个节点」，测完自动落地（切台立刻生效）。体检时别同时开着台播，带宽被分走数字会偏低。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Button(nb.running ? "体检中…（可关掉这页，跑完回来还在）" : "开始体检（全部区 × 直连 + \(SsPool.nodes.count) 个节点，约 5~10 分钟）") {
                        nb.start(playlist: store.playlist)
                    }
                    .disabled(nb.running)
                    if !nb.progress.isEmpty {
                        Text(nb.progress).font(.system(size: 12)).foregroundColor(.secondary)
                    }
                    if !nb.report.isEmpty {
                        Button("复制体检报告") {
                            UIPasteboard.general.string = nb.report
                        }
                        Text(nb.report)
                            .font(.system(size: 9, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }

                Section("列表") {
                    Toggle("显示暂无源的台", isOn: $showEmpty)
                        .onChange(of: showEmpty) { v in
                            Prefs.showEmptyChannels = v
                            store.listRev += 1
                        }
                    if !showEmpty {
                        HStack {
                            Text("当前区已隐藏")
                            Spacer()
                            Text("\(store.hiddenEmptyCount) 台").foregroundColor(.secondary)
                        }
                    }
                    Text("这些台是付费 OTT / 运营商付费包的内容，公开源里没有地址。关着的时候列表里不会出现，点到的每个台都能播。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }

                Section("播放") {
                    Toggle("切台自动跳到最优源", isOn: $autoBest)
                        .onChange(of: autoBest) { v in Prefs.autoBest = v }
                    Text("开着的时候，点开一个台会先量一下这台前几条线路的真实速度，直接从最快那条起播（最多多等 0.6 秒）。关掉就严格按清单顺序播第一条。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }

                Section("成人区密码") {
                    TextField("留空 = 不设密码，直接进", text: $pass)
                        .keyboardType(.numberPad)
                    Button("保存密码") {
                        Prefs.adultPass = pass.trimmingCharacters(in: .whitespaces)
                        store.adultUnlocked = Prefs.adultPass.isEmpty
                    }
                }

                Section("源记忆（点开即用）") {
                    HStack {
                        Text("本机验证能播")
                        Spacer()
                        Text("\(fastOK) 台").foregroundColor(.secondary)
                    }
                    HStack {
                        Text("标记不通")
                        Spacer()
                        Text("\(fastBad) 条").foregroundColor(.secondary)
                    }
                    Text("真出过画面的台会记 20 分钟，重开 App、从收藏进、左右换台都直接用这条；不通的 25 分钟自动过期，源恢复就能再看。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Button("清空源记忆") {
                        Fast.shared.wipe()
                        refreshFast()
                    }
                }

                Section("严格自检（每个区的根因）") {
                    Text("把每个区每台台的首源都真测一遍（跟随 302、清单相对地址按最终地址补全、分片真去拉），最后按区列出「为什么不能看」。测完把报告整段复制发我，不用你再描述现象。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Button(sc.running ? "自检中…（可关掉这页，跑完回来还在）" : "开始全区自检") {
                        sc.start(store: store)
                    }
                    .disabled(sc.running)
                    if !sc.progress.isEmpty {
                        Text(sc.progress).font(.system(size: 12)).foregroundColor(.secondary)
                    }
                    if !sc.preview.isEmpty {
                        // 137：复制这条路原来有三个坑 ——
                        // ① 点完没有任何反馈，用户不知道到底复制上没有；
                        // ② 报告是一百多 KB 的长文本，粘到微信/记事本里容易卡死；
                        // ③ 想整份发出来只能复制，没有别的出口。
                        // 现在：按钮立刻变「已复制 ✓」，同时给一份 txt 文件可以直接分享。
                        HStack(spacing: 12) {
                            Button(copiedReport ? "已复制 ✓（\(sc.report.count) 字）" : "复制自检报告") {
                                UIPasteboard.general.string = sc.report
                                copiedReport = true
                            }
                            if let u = sc.savedURL {
                                ShareLink(item: u) {
                                    Label("分享报告文件", systemImage: "square.and.arrow.up")
                                }
                            }
                        }
                        if !sc.savedPath.isEmpty {
                            Text("完整报告已存成文件：\(sc.savedPath)")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                            Text("在「文件」App → 我的 iPad → ZakaTV 里找，可以直接发给我；报告太长粘不动就用这个。")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        }
                        Text(sc.preview)
                            .font(.system(size: 9, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }

                Section("播放自检") {
                    Text(diag)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                    Button(copied ? "已复制" : "复制自检日志") {
                        UIPasteboard.general.string = diag
                        copied = true
                    }
                    Button("清空日志") {
                        Diag.shared.clear()
                        diag = Diag.shared.dump()
                    }
                    Button("刷新") { diag = Diag.shared.dump() }
                }

                Section("关于") {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text(Diag.shared.versionLine.replacingOccurrences(of: "ZakaTV ", with: "")).foregroundColor(.secondary)
                    }
                    Text("内核：libmpv（MPVKit）· 渲染：Metal / MoltenVK · 解码：VideoToolbox")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showOffline) { OfflineSheet() }
            .onAppear {
                diag = Diag.shared.dump()
                refreshFast()
            }
        }
    }
    @MainActor
    private func refreshFast() {
        let f = Fast.shared.counts
        fastOK = f.ok
        fastBad = f.bad
    }
}

/// 已存到本机的片子（1.10.101 / 152）
///
/// 用户要的是「存到本地，以后不用网也能看」，那就得能看见存了哪些、占多大、能删掉。
/// 删除只动沙盒里的文件，不动清单、不动收藏。
struct OfflineSheet: View {
    @ObservedObject private var off = Offline.shared
    @Environment(\.dismiss) private var dismiss
    /// 删除确认：删一部 / 全删。**只挂一个 alert** ——
    /// 同一个视图挂两个 alert 在 iOS 上只有最后一个生效（以前踩过）。
    enum Ask: Equatable {
        case one(Offline.Entry)
        case all
    }
    @State private var ask: Ask? = nil

    private var rows: [Offline.Entry] { off.list }

    private var alertTitle: String {
        if case .all = ask { return "全部删除？" }
        return "删除这一部？"
    }

    private var alertMessage: String {
        switch ask {
        case .all:
            return "会把已存的 \(off.count) 部（\(off.totalText)）全部删掉，删了要重新下。"
        case .one(let e):
            return "\(e.name) · \(Offline.sizeText(e.bytes))\n只删本机这份文件，清单和收藏都不动。"
        case .none:
            return ""
        }
    }

    private func runAsk() {
        switch ask {
        case .one(let e): off.remove(e.id)
        case .all: off.removeAll()
        case .none: break
        }
        ask = nil
    }

    private func dateText(_ t: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    var body: some View {
        NavigationView {
            List {
                if rows.isEmpty {
                    Text("还没存过片。在片子上点右上角 ⬇ 就存进来。")
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                }
                ForEach(rows) { e in
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(e.name)
                                .font(.system(size: 14))
                                .lineLimit(2)
                            HStack(spacing: 10) {
                                Text(Offline.sizeText(e.bytes))
                                if e.seconds > 0 { Text(Offline.secondsText(e.seconds)) }
                                Text(dateText(e.at))
                            }
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 6)
                        // **每行一颗明明白白的删除按钮（2026-12-31 用户要的）**：
                        // 以前只有左滑删除，iPad 上没人知道能滑，片子删不掉。
                        Button {
                            ask = .one(e)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 16))
                                .foregroundColor(Color(red: 0.86, green: 0.32, blue: 0.32))
                                .frame(width: 40, height: 40)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                }
                .onDelete { idx in
                    let arr = rows
                    for i in idx where i < arr.count { off.remove(arr[i].id) }
                }
            }
            .navigationTitle("已存 \(off.count) 部 · \(off.totalText)")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("全部删除") { ask = .all }
                        .disabled(off.count == 0)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert(alertTitle, isPresented: Binding(
                get: { ask != nil },
                set: { if !$0 { ask = nil } }
            )) {
                Button("删除", role: .destructive) { runAsk() }
                Button("取消", role: .cancel) { ask = nil }
            } message: {
                Text(alertMessage)
            }
        }
    }
}

struct PasswordSheet: View {
    let groupName: String
    @Binding var wrong: Bool
    let onOK: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        VStack(spacing: 16) {
            Text("进入\(groupName)").font(.system(size: 18, weight: .semibold))
            SecureField("密码", text: $text)
                .textFieldStyle(.roundedBorder)
                .keyboardType(.numberPad)
                .frame(width: 220)
            if wrong {
                Text("密码不对").font(.system(size: 12)).foregroundColor(.red)
            }
            HStack(spacing: 12) {
                Button("取消") { dismiss() }
                Button("进入") { onOK(text) }
                    .disabled(text.isEmpty)
            }
        }
        .padding(28)
    }
}

// MARK: - 自检（主界面就能开到）

extension Notification.Name {
    static let zakaShowDiag = Notification.Name("zaka.showDiag")
}

/// 磁力片播不出来时，第一件事就是看「到底卡在哪」。
/// 以前这个入口只在设置第二屏，用户找不到就等于没有 —— 直接放到播放区右上角。
struct SelfCheckSheet: View {
    @ObservedObject var store: LiveStore
    @Environment(\.dismiss) private var dismiss
    @State private var out: [String] = []
    @State private var busy = false
    @State private var copied = false
    @State private var log = ""
    @State private var stat = ""
    @State private var free = ""
    @State private var used = ""
    @State private var report: [String] = []

    private func firstMagnetHash() -> String? {
        for g in store.playlist.groups {
            for c in g.channels {
                for s in c.sources {
                    guard let u = s.url, u.hasPrefix("vmg:") else { continue }
                    let h = String(u.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                    if h.count == 40 { return h }
                }
            }
        }
        return nil
    }

    private func refresh() {
        stat = MagnetEngine.shared.engineStat()
        free = MagnetEngine.shared.diskFreeText()
        used = MagnetEngine.shared.cacheUsed()
        report = MagnetEngine.shared.storageReport()
        log = Diag.shared.dump()
    }

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 10) {
                Group {
                    Text(Diag.shared.versionLine)
                        .font(.system(size: 14, weight: .semibold))
                    Text("磁力引擎：\(stat.isEmpty ? "…" : stat)")
                        .font(.system(size: 11, design: .monospaced))
                    Text("磁力缓存占用：\(used.isEmpty ? "…" : used)  ·  只留正在看的这一部，停止/切台立刻清")
                        .font(.system(size: 11, design: .monospaced))
                    Text("缓存盘可用：\(free.isEmpty ? "…" : free)  ·  4K 一部约 7GB，空间不够会读不出字节")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                    ForEach(Array(report.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    Button(busy ? "自检中…" : "跑磁力自检") {
                        guard !busy else { return }
                        busy = true
                        out = ["正在读取清单…"]
                        Task { @MainActor in
                            guard let ih = firstMagnetHash() else {
                                out = ["清单里没找到磁力片"]
                                busy = false
                                return
                            }
                            out = ["开始自检 · \(ih.prefix(8))"]
                            let lines = await MagnetEngine.shared.selfTest(ih, wait: 30)
                            out = lines
                            busy = false
                            refresh()
                        }
                    }
                    .disabled(busy)

                    Button("刷新") { refresh() }
                    Button(copied ? "已复制" : "复制") {
                        UIPasteboard.general.string = (out.joined(separator: "\n") + "\n" + log)
                        copied = true
                    }
                }
                .font(.system(size: 13))

                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if !out.isEmpty {
                            Text(out.joined(separator: "\n"))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.green)
                                .textSelection(.enabled)
                            Divider()
                        }
                        Text(log)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(12)
            .navigationTitle("自检")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear { refresh() }
        }
    }
}
