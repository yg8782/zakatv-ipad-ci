import SwiftUI
import AVFoundation
import UIKit
import ImageIO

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
        Diag.shared.add("启动 · \(Diag.shared.versionLine) · MissAV 媒体清单不再当 master（163 真机日志里「子清单没取到 · video0.jpeg / video9.jpeg / video19.jpeg…」那一串不是 CDN 拦人：1080p/video.m3u8 回的就是媒体清单，分片是伪装成 .jpeg 的 TS；以前档位解析把每一行不带 # 的地址都当档位，700 多条分片全被当成子清单，一条条回 CDN 取回分片原文（127088 / 844684 / 2000132 字节，一个 #EXTM3U 都没有），连试 6 条全判死 → 502 → 内核 19 秒超时换线 → 整部片播不出来；现在只认 #EXT-X-STREAM-INF 正后面那一行当档位、媒体清单一到手就整表交给内核、看过一眼就把这份存本机） · 花屏/残流换源（以前「坏帧≥6 → badQuality」判得没错，但外层只在「没画面」的分支里读这个标记，一出画面就永远走不到——158 日志里辽宁都市那种组播烂流花屏播了整整 50 秒、一次没换台；现在有画面的分支也判，3.5 秒坏帧压不住就换下一条候选） · 音画偏移按台缓存（同一台的偏移是源侧固定标错：158 日志里松视1台两次点开都量出 +63.49 秒，一模一样；但每点开都要先拉 1.2MB 才够拿到两路 PES 头，白等 2~2.5 秒。现在首次实探、24 小时内复用，切台明显快） · 死节点连续踩 3 次拉黑 2 小时（157、158 两份日志里都有「日本-Pro家宽-03 3 秒没给一个字节」，隔了 4 小时还在踩同一个，因为原来的黑名单只有 10 分钟） · 清单刷新日志降噪（同一行「984 字节」5 秒一条，把坏流和重连全淹了；现在按主机聚合、30 秒一条，字节数变了才立刻记） · YouTube 广告口的断点标记留在原位（广告前后时间戳会跳；以前这行被挪到清单开头，等于告诉播放器全程没有断点 → 播到广告口画面定住，这就是「播一播就卡」） · 画面铺法回到「还原比例」并清掉旧版全局设定（清掉 \(clearedFraming) 个旧键：以前在任意一个台双击过铺满/点过拉伸，之后每个台打开都继承那个值，看着就是被裁两边或被拉扁） · 每个台单独记住自己的画面比例（修「打开比例不对、播一两秒又自己正常」） · 比例必须连续两拍一致才认（修「播一播忽然变形、又自己回来」） · 台不是还原比例时顶栏挂档位牌子 · 音画时间戳对齐（台湾成人那批里音频 PES 的 PTS 被源站标在视频之后 31~97 秒的台，起播前量出差值用 audio-delay 抵掉，修松视1台/惊艳台/香蕉台没声音；实测偏移稳定、两路数据同时到达，是标签错不是内容滞后） · 一部片占一行（点播区/MissAV/LTX 封面墙全改单列，女优专区一位女优一行） · 直播台台标按内容重裁（260 张素材原本是 192×192 方图、logo 实际只占宽 71%×高 37% 的一条横带，上下全是白；前几版一直在改容器 46/58/72/80/104×60/76 所以怎么改都显小。现在按内容裁成 1.8:1 白底卡片，显示宽度 76→120、并去掉外面那层深灰底+边框+8pt 内缩） · MissAV 封面改按番号取 DMM 官网官方图（1827 部换上各自的 800 宽原图，重压到 500 宽；素人/无码専用厂牌 573 部 DMM 不上架，保留原图） · 封面自愈（同一区多部片共用同一张封面的那 149 部，进区后台按番号去源站取各自官方图，取到当场换、存本机）· LTX 那 121 部按番号从 DMM 换成各自官方封面（装上一眼就对，不用等自愈） · 女优海报墙与封面墙放到最大（左栏/频道列跟着内容变宽，成人A片区图标与封面同步放大） · 台标按素材真实形状放大（方形图标 76×76，260 张素材补到 2 倍并锐化——140 的 104×60 横容器把方图压成 48×48，比上一版还小） · MissAV 三处身份统一成一个 UA（预检 / 中继 / 网页内核，CF 的放行凭据按 UA 绑，之前两个身份等于废票） · 中继取清单补一次分块请求（同地址实测：带 Range 拿到真清单，不带拿到拦截页） · 没拿到 CDN 凭据时不再空换节点（换了也是同一张拦截页，还打断正在连的那条） · 快速路取到地址后补跑一次真浏览器收凭据 · 裸流这批的硬解改 copy 模式（松视那批的 non-existing SPS 喂进 zero-copy 直通会崩掉进程——这就是播一播自动闪退的原因） · 裸流续接对缝只扫尾部 64 个包（原来逐包全扫，高码率突发时 CPU 顶满、画面推不动） · 磁力边下边播已接线 · 每连接独立读游标 · 磁力流按引擎速率判死 · 115 云盘直连播放已内置 · 115 走中继带登录态 · 磁力只走 TCP · 分区按大区收拢 · 成人A片区封面 2736 部已内置 · 115 直链 2735 部（文件夹假地址已穿透）· 115 子清单与分片全由中继代取·空清单先实检·整片由中继转发 · MissAV 区内嵌网页播放（页面自己发请求、走设备 IP，原生路照留在按钮里能切回去） · 115 清单 CR/LF 双换行解析（修 591 字节被误判空壳） · 115 条目不探活 · 115 默认 1080P（设置里可切 4K） · 成人A片区与 MissAV 区改封面墙（夜匣分区样式）· 女优专区官网海报 14 张内置（官网名字，左栏+区头都读包内）· 台标名写法归一（下划线/横线都能认） · MissAV 封面 \(BundleStats.mavCovers) 部 / 中文字幕 \(BundleStats.mavSubs) 部内置 · MissAV 片源被挡时自动换节点（最多试 4 个出口，取到就钉住，日志写明是 CDN 拦截页还是人机校验页） · 直播台换成真台标（\(BundleStats.tvLogos) 张内置进包，清单下发 bundle: 名字直接读，缺的台回落色块） · 封面带远程兜底（清单下发 coverRemote，每日新收的封面装旧包也能显示）· 女优区不再收 sample 预览片段进包 · 成人A片区大区搜索（片名/番号，跨分区一起搜）· 两部一序（最近更新/发行日期）手点切换 · MissAV 片源走中继带 Referer · MissAV 片源直连不通自动走节点（进区先定走法，记一辈子） · 经中继的候选首帧给足 14 秒（修 115 清单刚取到就被判超时） · MissAV CDN 不探活不写限流名单 · 发行日期同日按番号重排（修两键点了没反应） · 外挂字幕（本地导入 / 在线搜番号 / 直链，±0.1s 按片记住）· 全屏三档（铺满 / 还原比例 / 拉伸） · MissAV 片源直连优先（每次进区先试直连，通了就直连、不通才走节点） · MissAV 预检只认真清单（200 且含 #EXTM3U，修误报直连通过）· MissAV 走节点只挑家宽节点（机房出口被 CDN 挡）· MissAV 不再走多余阶梯（修起播白等 24 秒） · 点播进度条放开到 115 云盘（有片长就显示·可拖）· 播放时自动挂在线中文字幕（按番号自动搜/下载/自检/按片记住，12 小时节流） · 直播台不搜在线字幕（只点播片搜） · 起播成功锁死出口（后台预检只提示不改判） · 预检日志写清字节与 #EXTM3U · 云盘点播/直连流断流改看内核缓冲（修 ∞ 秒误判断流） · 台湾成人裸流改内核直连（修没声音） · 旧台收尾不再原地续播（续接只在当前台） · YouTube 起播前丢 5 分钟前的旧直链 · 直播台台标+中文名（18pt 大字） · 115 新片自动更新（每日自动扫各区文件夹 + 新片更新按钮） · 5 位新女优专区（Isa Bella / Ambar Lapiedra / Nicole Vaunt / Bonni Gee / Azul Hermosa 共 193 部，同片取最高画质）· 女优区封面按横版海报出图（清单下发 poster，不再把 499×281 原图裁掉一半） · 新女优封面 193 张全内置进包（官方原图 166 · 站上没有的老片用原片画面 27） · 6 位新女优区也接上了新片更新（各扫自己的 115 文件夹）· 第 6 位 Ella Reese（94 部 · 4K 56） · 每日自动更新：清单多源取最新（线上站 + jsDelivr 每日自动生成的新片清单，谁版本高用谁） · 每日新片封面收进包（covers_a / covers_mav · 远程只是兜底） · 8 大系列区显示品牌官网英文 logo（9 张官网矢量字标内置进包，左栏直接看品牌名） · 系列区台数按「部」计（片库 / 女优区不再混写「台」） · 清单 v187 起每个系列区下发 logo 字段（包里读，不走网络） · MissAV 片源被 CDN 挡时自动换节点（不再钉死一个出口，换 4 个再定） · MissAV 取数日志标出「CDN 拦截页 / 人机校验页」 · 直播台换成真台标（146 台台标内置进包，没有公开台标源的台才回落色块） · 系列区窄字标按比例放大（DEEPER 这类不再显小） · 台标文件名全部改成纯英文（中文名台标在 ipa 里会变乱码，39 张读不出来，这版全部改成 ASCII 名） · 包内图片名 Unicode 归一化兜底（万一还有中文名也读得到） · MissAV 节点出口被 CF 一律拦（实测家宽/专线 7 个全 403）→ 只走直连、换线最多试 3 个 · 一条片被源站撤了不再连累整区（404 Not Found 记 30 分钟、直接跳下一条） · 进区预检抽 3 部不同片（单部死片判不了整台 CDN） · 取数硬顶 9 秒改 12 秒（原来按地址定的 8 秒跑不完，一律记成超时） · 出口被证过挡住的不再重复撞（30 分钟） · MissAV 片源页用真浏览器内核重解析（页面自己的播放器在用哪条清单就抄哪条，顺手收 surrit cookie） · MissAV 清单抓到就存本机（12 小时内再点开直接用本机这份，只跟 CDN 要分片） · MissAV 解析出来的地址先实检再起播（验通几条用几条，不再拿死地址硬起） · 同一部片一条画质被源站撤了，其余画质一起跳过（不再白试 3 个节点） · 本机缓存清单先验内容才算活（修缓存到拦截页后永不再解析） · 线上清单先探版本再决定拉不拉（旧版直接跳过，不再反复拉 3MB） · 全量台表与可见列表按版本缓存（修清单更新时主线程卡 1.6 秒） · 磁力预热同一批不重复跑、首段没下来的冷种不占池子 · 切到点播片不再清空预热池 · 云盘区不预热（不再误报整区 0 命中） · 超时和撤片分开报（超时不再写成「源站没这部了」） · 连不上时换节点只试 2 个（一进区不再白等 40 秒） · 整台不通记 3 分钟（这期间点开直接说网不通，不再开浏览器白解析） · 一个 peer 都没连上就判这张网封了 BT（预热不再逐个排 35 秒） · 线上清单只是旧版时报「无新版」不再报「没取到」 · 全区自检报告瘦身并存文件（修「自检跑完闪退」）· 台标 58→72 · 115 新片按番号取 DMM 封面 · MissAV 走 App 自己的播放器起播（网页播放不再用，控制条那颗切换按钮已撤） · 片源地址改从 missav.live 页面取（你指定的域名，.ws/.ai 留作备胎） · **片源 Referer 也从 missav.ws 改成 missav.live**（CDN 认 Referer，域名不对就一律 403；被拒会自动换回 .ws 并记住哪个能用） · 一条超时不再判整区不通 · 候选实检 3.5 秒改 6 秒 · 整台不通的标记 3 分钟改 45 秒 · 重解析先试片单里的原地址 · 封面按图片自身宽高显示（修成人A区横图被竖框裁掉半张脸） · 卡片小字不再显示「115 原档/直链/GB」 · 台标换横版容器 104×60（修横版 logo 塞进方框只剩一条） · **换女优区海报不跟手已修**（海报图存在视图状态里、SwiftUI 复用同一位置时不重读，进 Sophia Locke 区名字换了、图还是上一个女优那张；左栏、区头、封面格、台标全部按「图/地址」给身份） · **铺满不再改全局默认**（一个台双击铺满会让之后每个新台都继承铺满、边缘被裁——用户看到的就是「画面全是像截断了一样」；现在只记这一台，没设过的台一律还原比例） · 裸流硬解改 copy（治松视那批播一播闪退） · 面板续接只扫尾部 64 个包（治台湾/欧美成人区播一播卡住） · **MissAV 根治**（155：不再拿原生身份去撞 CDN —— CDN 回的是 200 的拦截页不是清单。改成让片源页自己在 App 里发请求：WKWebView 过完 JS 挑战、页面里 fetch 拿到 60645 字节真清单，把清单原文和 cf_clearance 一起交给中继，播放仍走原生内核，控制条/字幕/下载都保住；分片带上页面凭据去取，取不到再由页面代取那一片） · **115 逐档退让**（4K 这档被源站挡了自动退 1080P，不再整部判死） · **封面根治**（115 那批没有番号的片，按 pickcode 要 115 自己的缩略图，不再十几部共用一张 fill_ 占位图） · **补片**（按 115 各专区目录核对：LTX 891→979、4K 218→234，名字与包内无一重复） · **SLAYED 目录号修正**（之前写错一位，扫的是另一个文件夹里的 134 部不相干的片，已改正并撤掉） · **封面不再靠 115 缩略图那条死路**（156：155 用的 `thumb_url` 指向 `static.115.com`，这个域名 115 自己都不解析了，全球 NXDOMAIN，构建机和 App 两头都取不到；现在改成从片子自己的 HLS 清单抽一帧当封面 —— 没封面的 106 部点播片补上 100 张各自的真画面，压到 640 宽进包，装上一眼就不重复） · 进区自愈不再为一个不存在的域名排队等超时 · 清单 v202 · **封面抽帧自愈（157）**：女优区/LTX/4K 里还有 1003 部挂的是 `fill_*` 占位图（一张被十几部共用），155 想走 115 的 `thumb_url` 被图床注销挡死、构建机又被 115 当机房拦（1323 张 0 成功），现在改成**在你自己设备上、用内置 115 登录态取这一部自己的转码清单、抽 12%~75% 处那一帧**当封面，走的是你家的网，115 眼里就是一台正常看片的 115Browser；抽到的帧先过「不是黑屏/纯白/大片同色」这道检查，720 宽统一尺寸（修「同一区里 5~9 种尺寸」），进区一轮补 8 张、补好的当场换图、下次进区接着补 · 115 封面这条通道不再为一个已注销的图床排队（先直连带 Cookie，被挡再借本机中继那条能播的链） · MissAV 取票时把子清单一起取回来（票里那份是档位表，中继拿到还得回 CDN 再要一次子清单——那一跳正好只放行页面身份，一次直连 8 秒 + 一次节点 10 秒，19 秒全烧在这，内核判死后分片一个请求都没发出去；现在那个页面顺手把 1080p 子清单一并取回，起播不再回 CDN 要这一跳） · 起播判定刚实取到的那份清单直接留用（同一地址 2.6 秒内再要一次必挨人机校验，162 日志里一真一假就是这么来的） · 子清单没取到时日志写清原因（以前静默 continue，19 秒空转一个字都不留）")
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
                    Text(g.id.hasPrefix("vmg_") ? "\(g.channels.count) 部" : "\(g.channels.count) 台")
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

                    if !store.favorites.isEmpty {
                        Button {
                            store.selectGroup("__fav")
                        } label: {
                            HStack(spacing: 6) {
                                Text("★").font(.system(size: 14)).foregroundColor(.yellow)
                                Text("收藏").font(.system(size: 13))
                                Spacer(minLength: 0)
                                Text("\(store.favorites.count)").font(.system(size: 9)).foregroundColor(.gray)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 10)
                            .background(store.groupId == "__fav" ? Color(red: 0.22, green: 0.09, blue: 0.14) : Color.clear)
                            .cornerRadius(8)
                            .foregroundColor(store.groupId == "__fav" ? .white : .init(white: 0.82))
                        }
                        .buttonStyle(.plain)
                    }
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

    /// 136：女优专区一展开就把左栏让宽。
    /// 海报墙要「最大尺寸」，而 220 宽里两列每格只有 96pt —— 那就是它一直显小的真正原因。
    private func syncActorWallWidth() {
        let open = sections.contains { sec in
            openSections.contains(sec.name) && sec.groups.contains { $0.id.hasPrefix("vmg_a_") }
        }
        if actorWallOpen != open { actorWallOpen = open }
    }

    private func icon(_ id: String) -> String {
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
                            onFav: { store.toggleFav(ch) }
                        )
                        // **滚到哪预热哪（1.10.48）**：以前只预热进区时的前 5 部，
                        // 用户滚到第 20 部再点开，照样要等元数据 5~30 秒。
                        // 现在每行露出来就把这部排进预热队列（队列自己限流、已在池里的直接跳过），
                        // 手指停在哪儿，那一屏就是热的。
                        .onAppear { store.sawRow(ch) }
                    }
                    if store.visibleChannels.isEmpty {
                        Text(store.groupId == "__fav"
                             ? "还没有收藏的台"
                             : (store.hiddenEmptyCount > 0
                                ? "这个区暂时没有可播的台（\(store.hiddenEmptyCount) 台暂无源已隐藏）\n设置里可以打开「显示暂无源的台」看台名"
                                : "这个分组是空的"))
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

    private var cols: [GridItem] {
        // **150：一部片一行（用户要求）。**
        // 用户原话：「一部片一个封面，我不喜欢你弄的那种两个片就占一行，一般都是一部片占一行；
        // 女优区也应是这样一个女优海报占一行；LTX 也应该这样。」
        //
        // 136 起这里一直是 `adaptive(minimum: 236, maximum: 340)` —— 频道列让宽到 540 时
        // 一屏塞两列，每张封面只有 250pt 左右。现在固定单列：卡片宽度 = 频道列宽（540 减边距），
        // 封面按自己比例出图（横图 1.62 → 约 520×321），一张一行，看片名不用挤。
        // 点播区（成人A片区 / MissAV / LTX / 各女优区）全部走这里，一起变成一行一张。
        [GridItem(.flexible(minimum: 200), spacing: 0, alignment: .top)]
    }

    var body: some View {
        VStack(spacing: 0) {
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
                        canOffline: offline.canDownload(ch),
                        onTap: { store.play(ch) },
                        onFav: { store.toggleFav(ch) },
                        onOffline: { offline.toggle(ch) }
                    )
                    // 滚到哪预热哪：封面一露出来就把这部排进预热队列
                    .onAppear { store.sawRow(ch) }
                }
            }
            .padding(.horizontal, 10)

            if store.visibleChannels.isEmpty {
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
        .padding(.bottom, 20)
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
    var canOffline: Bool = false
    let onTap: () -> Void
    let onFav: () -> Void
    var onOffline: () -> Void = {}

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
            VStack(alignment: .leading, spacing: 8) {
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
        guard let raw, raw.hasPrefix("bundle:") else { return nil }
        let fn = String(raw.dropFirst("bundle:".count))
        let ns = fn as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        for dir in bundleDirs {
            if let p = Bundle.main.url(forResource: base, withExtension: ext, subdirectory: dir),
               let img = UIImage(contentsOfFile: p.path) {
                return img
            }
        }
        return nil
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
        if let raw, !raw.hasPrefix("bundle:"), let u = URL(string: raw) { return u }
        if local == nil, let remote, let u = URL(string: remote) { return u }
        return nil
    }

    /// 卡片比例：**以封面图自己的真实宽高为准**（1.10.89 / 140）
    ///
    /// 之前是「清单给了 poster 字段就听它，没给就按分区猜：非 missav 一律竖版」。
    /// 实测包内清单 34 个区里**只有 6 个区**给了 poster，其余全是 None ——
    /// 于是 `covers_a` 里那批 499×281 的横版官方图被塞进 3:4 竖框，`fill` 把左右各裁掉一大块。
    /// 用户截图里 Melissa Stratton 那个区「张张都显示成这样」就是这么来的。
    /// 现在：图一进内存就量它自己的宽高，横图用横框、竖图用竖框，不再猜、也不用等清单补字段。
    private var ratio: CGFloat {
        if let img = healed, img.size.height > 0 {
            return clampRatio(img.size.width / img.size.height)
        }
        if let img = local, img.size.height > 0 {
            return clampRatio(img.size.width / img.size.height)
        }
        return portrait ? 0.75 : 1.62
    }

    /// 极端长条（超宽横幅 / 细长条）夹一下，别把一行撑得太高或压得太扁
    private func clampRatio(_ r: CGFloat) -> CGFloat { min(max(r, 0.62), 2.2) }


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

    @ViewBuilder
    private var content: some View {
        if let img = healed {
            Image(uiImage: img)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else if let img = local {
            Image(uiImage: img)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else if let u = (mirrorURL ?? posterURL) {
            AsyncImage(url: u, transaction: Transaction(animation: .easeOut(duration: 0.15))) { phase in
                switch phase {
                case .success(let img):
                    // 远程图这里拿到的是 SwiftUI.Image（不是 UIImage），量不到像素尺寸，
                    // 所以就按 `portrait` 那个保守比例显示；能精确量的是内置图那条路（见 ratio）。
                    img.resizable().aspectRatio(contentMode: .fill)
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
            // 132：清单里没封面（新收进来的片子还没抓图）时别只丢一块黑，
            // 明写「暂无封面」，用户一眼知道是缺图，不是加载失败、也不是片坏了。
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

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onTap) {
                HStack(spacing: 10) {
                    if let cv = channel.cover, let u = URL(string: cv) {
                        CoverThumb(url: u, remote: channel.coverRemote, healID: channel.id)
                            .id(cv + "|" + channel.id)
                    } else {
                        // 直播台：彩色台标 + 台名（18pt 加粗，一眼看清）
                        ChannelLogo(name: channel.name, raw: channel.logo)
                            .id((channel.logo ?? "") + "|" + channel.id)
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
        let ns = fn as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        for dir in ["covers_a", "covers_cn"] {
            if let p = Bundle.main.url(forResource: base, withExtension: ext, subdirectory: dir),
               let img = UIImage(contentsOfFile: p.path) {
                _local = State(initialValue: img)
                return
            }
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
            let disp = displaySize(in: geo.size)
            MPVSurface(engine: engine)
                .frame(width: disp.width, height: disp.height)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
                .allowsHitTesting(false)
                .onAppear { logGeom(box: geo.size, disp: disp) }
                .onChange(of: disp) { d in logGeom(box: geo.size, disp: d) }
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
            // 铺满：等比放大到盖住整个播放区，多出来的边裁掉（绝不拉伸）
            return boxA > a
                ? CGSize(width: box.width, height: box.width / a)
                : CGSize(width: box.height * a, height: box.height)
        case .fit:
            // 还原比例：整幅画面全放进来，多出来的地方留黑边（上下 / 左右对称）
            return boxA > a
                ? CGSize(width: box.height * a, height: box.height)
                : CGSize(width: box.width, height: box.width / a)
        }
    }

    /// 真·画面自检：把播放区、视频、实际显示矩形、四条黑边的像素数全记进自检页。
    /// 以前的「自检」只记能不能出画，压根没量过画面摆在哪儿 —— 所以屏幕上一大片黑它照样显示正常。
    private func logGeom(box: CGSize, disp: CGSize) {
        guard box.width > 2, box.height > 2, engine.videoWidth > 2, engine.videoHeight > 2 else { return }
        let vBar = max(0, (box.height - disp.height) / 2)
        let hBar = max(0, (box.width - disp.width) / 2)
        let cover = disp.width > box.width + 1 || disp.height > box.height + 1
        Diag.shared.addThrottled(
            String(format: "画面自检 播放区 %.0f×%.0f 视频 %ld×%ld 显示 %.0f×%.0f 黑边 上下%.0f 左右%.0f %@%@",
                   box.width, box.height, engine.videoWidth, engine.videoHeight,
                   disp.width, disp.height, vBar, hBar,
                   fitMode.title, cover ? "（裁切溢出）" : ""),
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

    private var rows: [Offline.Entry] { off.list }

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
                    .padding(.vertical, 2)
                }
                .onDelete { idx in
                    let arr = rows
                    for i in idx where i < arr.count { off.remove(arr[i].id) }
                }
            }
            .navigationTitle("已存 \(off.count) 部 · \(off.totalText)")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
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
