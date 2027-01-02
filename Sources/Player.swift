import SwiftUI
import UIKit
import AVFoundation

#if canImport(Libmpv)
import Libmpv
#elseif canImport(MPVKit)
import MPVKit
#endif

// MARK: - 画面承载层

/// MoltenVK 偶尔把 drawableSize 写成 1x1 来结束一帧，那一下会闪黑，这里挡掉。
final class ZKMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if Int(newValue.width) > 1 && Int(newValue.height) > 1 {
                super.drawableSize = newValue
            }
        }
    }

    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread {
                super.wantsExtendedDynamicRangeContent = newValue
            } else {
                DispatchQueue.main.sync { super.wantsExtendedDynamicRangeContent = newValue }
            }
        }
    }
}

final class MPVHostView: UIView {
    override class var layerClass: AnyClass { ZKMetalLayer.self }
    var metal: ZKMetalLayer { layer as! ZKMetalLayer }

    /// 视图真正拿到尺寸时回调：内核必须等到这一刻再起（见下面 attach 的注释）
    var onSized: ((CGSize) -> Void)?
    private var told = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        metal.backgroundColor = UIColor.black.cgColor
        metal.isOpaque = true
        // 视频层不接手势：它一旦接住触摸，盖在上面的 SwiftUI 按钮/列表就可能点不到。
        // 画面本身不需要任何手势，关掉最省事。
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("不支持") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width >= 2, size.height >= 2 else { return }

        // 这一行就是「画面缩在中间一小块、四周全是黑」的病根：
        // mpv 经 MoltenVK 出画，交换链按 layer 的 drawableSize 建。
        // 以前从来没人给 drawableSize 赋过值（只设过 frame），
        // 内核就用它启动那一刻的默认尺寸一直画，画完再由 CoreAnimation 贴到 layer 上 —— 永远是那个小块。
        // 现在渲染分辨率跟视图尺寸绑死：多大视图就画多大，改尺寸时同步换交换链。
        let scale = UIScreen.main.nativeScale
        metal.contentsScale = scale
        // **170：这里以前有一道「按屏幕像素封顶」的削减 —— 那正是「画面只画进左下角、
        // 右边和上边一片黑」的根。**
        //
        // 铺满那一档当年是「把这一层放大到比屏幕还大再裁」，怕交换链太大才封顶；
        // 封顶之后 drawableSize 比 layer 的实际像素尺寸**小**，贴到 layer 上时
        // 只会按它自己的大小占住一角（不是拉伸填满），于是不管点哪一档、
        // 屏幕上都是一块小画面 + 大片黑。
        // 现在画面层永远等于播放区（见 App.stage），层本来就不比屏幕大，封顶没有任何必要，
        // 直接让「缓冲区 = 视图 × 缩放」一像素不差。
        let want = CGSize(width: max(2, size.width * scale),
                          height: max(2, size.height * scale))
        let now = metal.drawableSize
        if abs(now.width - want.width) > 0.5 || abs(now.height - want.height) > 0.5 {
            metal.drawableSize = want
        }

        if !told {
            told = true
            onSized?(size)
        }
    }
}

// MARK: - 内核

/// libmpv 内核（和安卓那版 libvlc 同一个解码底子）：FLV 直链、裸 TS、m3u8 都能吃。
final class MPVEngine: ObservableObject {

    @Published var videoWidth: Int = 0
    @Published var videoHeight: Int = 0
    /// 上一次确认下来的好比例（宽/高）。换台/重连时 videoWidth 会归零，
    /// 这个值**故意不清**：画面框照着它摆，就不会在重连那一瞬间跳成 16:9 再跳回来。
    @Published var lastGoodAspect: Double = 0
    /// 内核报的显示宽高比（`video-params/aspect`，含像素比与旋转）。
    /// 铺满的放大倍数就按它算——这是"这块画面该显示成多宽"的权威值。
    @Published var reportedAspect: Double = 0
    /// **172：这块画面该显示成多宽（三路兜底：display aspect → 解码尺寸 → 原始尺寸）。**
    ///
    /// 外层 `ZKStageView` 在**量不到内核画面矩形**时靠它用几何算出画面该占哪一块
    /// （内核 keepaspect=yes，画面在渲染面里等比居中，矩形完全由这个比例决定）。
    /// 有它之后，三档切换不再依赖"内核必须报 osd-dimensions"这一个前提。
    @Published var displayAspect: Double = 0
    /// **170：画面在内核渲染面里的真实矩形（归一化 0~1，原点左上）。**
    ///
    /// 这一版之前，铺满/拉伸/还原全靠「外层把画面层摆成多大 + 内核自己怎么缩」两边各算一套，
    /// 只要有一边算得跟另一边不一样（带像素比的片、内核报的中途尺寸、内核画布比渲染面小），
    /// 屏幕上就露一条黑，且三档怎么点都不动。
    ///
    /// 现在改成**量**：内核自己会报 `osd-dimensions`（它的画布多大、画面摆在哪），
    /// 拿它算出画面占了渲染面的百分之几，再由 CoreAnimation 把这个矩形精确映射到
    /// 「还原 / 铺满 / 拉伸」要求的位置。内核算得准不准都不影响最终观感。
    @Published var picFrac: CGRect = .zero
    /// 内核画布宽高比（`osd-dimensions/w ÷ h`）。跟渲染面比例不一致就说明内核画布没跟上视图尺寸。
    @Published var canvasAspect: Double = 0
    /// **172：外层真正生效的画面矩形**（播放区坐标，已按当前铺法缩放/裁切）。
    /// 由 `ZKStageView` 布局完回写，供自检页显示「用户实际看到的那一块」——
    /// 量出来的还是按比例算的，`picAppliedBy` 会写明。
    var picApplied: CGRect = .zero
    var picAppliedBy: String = ""
    /// 比例连续判定用的暂存（见 applyResolution）
    private var pendingW = 0
    private var pendingH = 0
    private var pendingCount = 0
    /// 当前铺法（内核 keepaspect 每代重新推一次要用）
    private var fitMode: FitMode = .fit
    /// 这一代是否已经重推过铺法
    private var fitPushed = false
    @Published var failed: String = ""
    /// 出画面了但解码一直在报坏帧 —— 用户看到的就是「一片马赛克/绿块」。按这个换源。
    @Published var badQuality: Bool = false
    @Published var ready: Bool = false
    /// 内核实际解出来的帧率（estimated-vf-fps）。
    ///
    /// 为什么要这个：有的源「有画面、有声音、播放位置也在走」，但码流本身只给
    /// 2 帧/秒（本轮自检实测到 8 秒只解出 10~16 帧、画面 8 秒完全不动的那种残流）。
    /// 以前只判「尺寸为 0」和「解码报坏帧」，这种源一条都识别不出来 ——
    /// 用户看到的就是「画面像张照片、声音在走」，或者「反复播同一个画面」。
    @Published var vfFps: Double = 0
    /// 播放位置往回退了 1 秒以上的次数。
    /// 直播里「播十秒又倒回刚才那段」= 源给的清单窗口不动 / 内核原地重连，
    /// 光看帧率看不出来（帧是满的），只能靠位置回退次数判。
    @Published var rewinds: Int = 0
    @Published var paused: Bool = false
    /// 当前挂着的字幕（面板上显示「现在用的是哪一条」）
    @Published var subLabel: String = ""
    /// 字幕偏差（秒）。正数 = 字幕更晚出现
    @Published var subDelay: Double = 0

    // MARK: 点播进度（8 大系列区 / 女优专区那些磁力片要用）
    /// 当前播放位置（秒）。直播流也会涨，但进度条只对点播显示。
    @Published var position: Double = 0
    /// 这条流的总时长（秒）。直播流内核报 0 或 inf，进度条据此不出现。
    @Published var duration: Double = 0
    /// 已经缓冲到哪儿（秒）＝当前位置 + 内核缓存余量。磁力流拿它告诉用户「拖到哪儿不用等」。
    @Published var bufferedTo: Double = 0

    private var mpv: OpaquePointer?
    /// 这条流的音画时间戳错位量（秒，`audio - video`）。
    ///
    /// 台湾成人那批裸 TS 里有几条把音频 PES 的 PTS 标到视频前面几十秒（松视1台 +31.43s /
    /// 惊艳台 +97.38s / 香蕉台HD +45.63s，实测见 `AVStamp.swift`）。播放器按 PTS 对齐，
    /// 音频就被排到几十秒后，画面正常、一直没声。起播前量出来，载入时写进 `audio-delay`。
    private var pendingAudioDelay: Double = 0
    private let events = DispatchQueue(label: "zakatv.mpv.events", qos: .userInitiated)
    /// 所有 mpv 调用都排到这条串行队列上。
    /// **绝不可以在主线程同步调 mpv**：mpv_get_property / mpv_command 都要抢内核的 core lock，
    /// 而开流、换源、死源超时的时候内核正抱着这把锁做网络 IO（network-timeout 10 秒）。
    /// 主线程一等，整个 App 就冻住 —— 用户看到的就是「点了台没反应，自检日志也不往下走」。
    private let core = DispatchQueue(label: "zakatv.mpv.core", qos: .userInitiated)
    /// 轮询背压：上一次读内核还没回来，这一拍就跳过
    private let pollLock = NSLock()
    private var pollInFlight = false
    private var tick: Timer?
    private var layer: CAMetalLayer?
    private var starting = false
    private var pendingURL: String?
    private var failSeq = 0
    private var uiURL = ""
    /// 现在真正加载的地址（给「换源」算「下一条是哪条」用）
    var currentURL: String { uiURL }
    /// **本地字幕文件名（1.10.64 / 115）**
    ///
    /// 用户要的是「点开就有中文字幕、不用等加载」：
    /// missav 每部片自带一条官方中文字幕，已经随包打进 `subs_mav/`，
    /// 播放时按包内路径直接挂给内核（`sub-add <路径> select`），一个网络请求都不发。
    private var subName: String?
    /// 当前这一部的 id（外挂字幕按片记住，要靠它）
    private var channelID = ""
    /// 这次 load 属于哪一台（1.10.70 / 121）
    private var loadedChannelID = ""
    /// 用户已经换台了（旧流还在收尾）—— 它的 EOF 不许再原地续播。
    /// 120 日志：换到奧視3台之后，上一台（85.ts）给完自己又「原地续播（第 1 次）」，
    /// 界面上是新台、底下跑的是旧台，用户当然点不动也看不到新内容。
    private var staleStream = false
    /// 这一部的番号（在线字幕自动加载用；认不出就是 nil，不瞎搜）
    private var autoCode: String?
    /// 上一次 loadfile 的时刻。用来识别「上一条流的收尾事件」——它是异步投递的，到得比 load 还晚
    /// （216：判定层要读它做「刚换源 12 秒内不判抖」，所以 getter 放开到 internal）
    private(set) var loadAt = Date.distantPast
    private var lastEnd = Date.distantPast
    private var endedSeq = 0
    /// 直播流自己结束（EOF）时的原地续播：Xtream 面板的 `/live/u/p/123.ts` 一次只给一段
    /// 缓冲（实测 15~60 秒），给完就 EOF。以前这里只记一行日志，画面就定在最后一帧，
    /// 要等 20 秒「没有进展」才判卡死→换源→从头再播，用户看到的就是「播一会儿卡住」。
    private var lastEOFReload = Date.distantPast
    private var eofReloads = 0
    /// 这台已经出过画面（True 之后断流按「原地重连」处理，不再整台重开）
    private var hadPicture = false
    /// 这台是否已经量过「源画面自带的黑边」（每台只量一次）
    private var edgeChecked = false
    /// 上一次画面真的在推进的时刻（monitor 靠它判「卡死」，不靠尺寸清零）
    var lastProgress = Date()
    private var lastPos: Double = -1
    /// **171：画面帧号（`estimated-frame-number`）最后一次变化的时刻。**
    ///
    /// 为什么非要有它：`time-pos` 是**时间戳**，不是「画面在不在动」的证据。
    /// 169 真机日志（115 云盘点播 · PenthouseGold / Melissa Stratton 那部）：
    ///   14:13:33 出画面 ✔
    ///   14:15:55 播放位置 8 秒没动 → 判定断流
    ///             （云盘点播（不看中继统计）· 内核缓冲到 313 秒 · 帧率 30.0 · 没缓冲）
    ///   14:15:58 重新出画面 ✔（位置退回）
    /// 缓冲 313 秒、帧率 30、没在缓冲 —— 这条片明明在正常播，
    /// 却被「pos 停了 8 秒」掐掉重开；重开又退回几秒，再掐一次，永远好不了。
    /// 帧号才是「解码器还在按点吐帧」的直接证据：帧号在涨，画面就没死。
    var lastFrameAt = Date()
    private var lastFrameNo: Int = -1
    /// 这台源到底报不报帧号（老内核 / 个别解复用器不报，就一直当「不知道」，
    /// 判死退回只看 pos，不能因为读不到帧号就永远判活）。
    var frameKnown = false
    /// **171：内核自己是否处于暂停态**（用户按暂停、锁屏、切后台都算）。
    /// 暂停时 `time-pos` 本来就不走，这不是「流死了」，以前会被 8 秒判死掐掉重开。
    var corePaused = false
    /// **本代 loadfile 之后内核是否真的重建过视频输出。**
    ///
    /// 这是「点开显示已出画面、其实黑屏几秒后才换台」的根：
    /// `loadfile` 是异步命令，返回时内核还没处理；而轮询那 250ms 一拍读到的
    /// `dwidth/dheight` 仍是**上一条流**的尺寸 —— 于是 videoWidth 立刻 > 0，
    /// 外层把这一条记成「出画面 ✔」，实际上画面是黑的。等上一条流的资源真被释放，
    /// 尺寸清零 → 外层判断流 → 换源。用户看到的就是「点台黑一下、过几秒又自己换台」。
    ///
    /// mpv 打开新视频轨一定会发 VIDEO_RECONFIG；只认这个事件之后的尺寸。
    private var frameReady = false
    /// 内核发过 VIDEO_RECONFIG 但还没核对过「是哪一代的」。
    /// `loadfile` 是异步的，切换途中旧流也可能重建视频输出 —— 那种 reconfig 不能算新台出画。
    /// 先记下来，等 poll 拿 mpv 自己报的 path 核对过再认。
    private var reconfigPending = false
    /// 出过画面之后静默重连了几次
    private var softReconnects = 0
    private var lastSoftAt = Date.distantPast
    /// 内核直连时在面板上真占的那条 TCP 的 host key（见 `noteDirectPlayback`）。
    /// 只在主线程读写（`load` / `stop` 都在主线程）。
    private var directHoldKey: String?
    /// 上次给直连名额续租约的时刻（见 `Net.HostConn.touchLive`）。
    /// 只在主线程读写。
    private var lastDirectTouch = Date.distantPast
    /// 硬解在这一台源站上崩过的记录（host → 已降级）。
    ///
    /// 为什么按源站记而不是按台记：`Amazing 彩虹台` 和 `Penthouse Gold` 是两台不同的台，
    /// 但它们的流都来自同一种 restream 拼接（坏 GOP、参考帧序号越界），
    /// VideoToolbox 解不了就整条崩 —— 记源站，同一台机器上下一台直接软解，不用再崩一次。
    private var hwFallback: Set<String> = []
    private let hwLock = NSLock()
    /// 本代里硬解失败的次数（出画之后才算）
    private var hwFailHits = 0
    /// 本代是否已经因为硬解崩而降级重载过（每台只做一次，避免反复重载撞面板配额）
    private var hwDowngraded = false
    /// 这一代到底是不是硬解在跑（降级之后置 false）
    private var hwActive = false
    /// 最近一次硬解报错的时刻。`noteAvJump` 见到失步时靠它分辨
    /// 「是 VideoToolbox 被坏 GOP 撞崩了」还是「源本身时间轴乱」——
    /// 前者该降软解，后者才该重开。
    private var lastHwFailAt = Date.distantPast
    /// 解码坏帧计数：libavcodec 遇到 corrupt packet / slice header 错误会走 warn 级日志，
    /// 一条流 3 秒里报十几条就是花屏，正常流一条都没有。这是「花屏」唯一可靠的量化指标。
    private var decodeErr = 0
    /// **231：坏帧要带时刻。**
    ///
    /// 只靠一个累加数判花屏，等于「这条流开播以来一共报过几条错」——出画面越久越容易被判死，
    /// 而真正该看的是「最近这一小段是不是一直在花」。见 applyResolution 里那段说明。
    /// 写它的线程是内核回调线程、读它在主线程，所以过一把短锁（数组并发读写会直接崩）。
    private let errLock = NSLock()
    private var decodeErrAt: [Date] = []
    /// 裸流花屏的分轮计数：丢包型组播流第一轮命中也只记一笔，隔 20 秒还在花才真换源。
    private var rawBlurStrikes = 0
    private var lastRawBlurAt = Date.distantPast
    private var qualityFrom = Date.distantPast
    private var qualityJudged = true
    /// 内核「Will reconnect」计数：有的源回 200 但只给几十字节（CCTV-12 那条回 78 字节），
    /// mpv 会一直重连、永远出不了画面，必须靠这个把它认出来
    private var reconnectSeq = 0
    /// 清单过期 / 跳片计数：薄清单（只剩 2~3 片）播十几秒就整段过期，内核跳过旧片后
    /// 音视频时间戳会跳（日志 `Reset playback due to audio timestamp reset`），表现就是一顿一顿。
    private var staleListHits = 0
    private var lastStaleAt = Date.distantPast
    /// 音轨时间戳跳变 / 音画失步计数（2026-12-23）。
    ///
    /// 用户日志里那段致命的链条：
    /// ```
    /// Segment 5 ... failed too many times, skipping      ← 丢了一整片
    /// mpegts: Packet corrupt (dts = 8231351302)          ← 时间轴不连续
    /// ad: Invalid audio PTS: 24.992000 -> 29.960000      ← 音轨被硬接到 4.968 秒后
    /// Audio/Video desynchronisation detected!            ← 从此音画错位
    /// ```
    /// 一旦音轨被硬接过去，内核只会自己反复「重置」，画面和声音永远差那几秒。
    /// 这时候**继续播是没救的**，只能把这条流整台重开、重新对齐时间轴。
    private var avJumpHits = 0
    private var lastAvJumpAt = Date.distantPast
    /// 最近一次「时间戳真的跳了」的时刻。失步消息要挂在它后面才算数。
    private var lastHardJumpAt = Date.distantPast
    private var avRealigns = 0
    /// 内核是否正在为缓冲停机（`paused-for-cache`）。
    ///
    /// 缓冲时播放位置本来就不往前走 —— 以前 monitor 只认「10 秒没进展=断流」，
    /// 于是一片 5.4MB 的源一下载跟不上就被判死、原地重连同一条，
    /// 而重连又正好退回到 10 秒前的画面：用户看到的就是「播十秒卡一下、反复播同一段」。
    /// 这个标记让上层能区分「在等数据」和「真冻住」。
    private(set) var buffering = false
    /// 缓存填充度 0~100（`cache-buffering-state`）。给自检页看，用来分辨慢源。
    private(set) var bufferPercent = 0

    /// ——「播一播顿一下就好」的量化（2026-12-24 补）——
    /// 上一代 monitor 只认「帧率塌到 4 以下」和「连续缓冲 25 秒」，中间那档
    /// （25fps 掉到 10~14fps、或每十几秒缓冲一两次）一条都判不出来，用户看到的就是
    /// 「播着播着顿一下，然后自己好了」——所有区所有台都这样，根因在跨境/丢包链路，
    /// 但能不能自动跳开烂链路的源，得先把「顿挫」量出来。
    /// 本代累计「进入缓冲」的次数（paused-for-cache 0→1 的跳变）
    private(set) var cacheStalls = 0
    /// 本代累计缓冲时长（秒）——缓冲期间的墙钟时间，不含正常播放
    private(set) var cacheWaitSec: Double = 0
    /// 本代出画后观测到的最高解码帧率，当作这条流的目标基准（25/30）。判「掉一半」靠它。
    private(set) var baseFps: Double = 0
    /// 上一拍的缓冲态，用来数跳变
    private var wasBuffering = false
    /// 上一拍的墙钟时刻（数缓冲时长用）
    private var lastPollAt = Date()

    var failToken: Int { failSeq }

    deinit { tick?.invalidate() }

    /// 视图挂上来。**注意：这里尺寸往往是 0**（SwiftUI 刚创建，还没布局）。
    /// 以前就在这里初始化内核 → mpv 拿 0 尺寸当窗口，画面永远是默认那一小块。
    /// 现在等视图真拿到尺寸（surfaceSized）再起，另有 1.5 秒兜底，别让用户干等。
    func attach(_ layer: CAMetalLayer) {
        self.layer = layer
        if layer.bounds.width >= 2, layer.bounds.height >= 2 {
            beginSetup()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                // 兜底：极少数情况下 layout 回调没来，也别一直不起内核
                self?.beginSetup()
            }
        }
    }

    /// 视图拿到真实尺寸了：还没起内核就现在起
    func surfaceSized(_ size: CGSize) {
        guard size.width >= 2, size.height >= 2 else { return }
        beginSetup()
    }

    private func beginSetup() {
        guard !starting, mpv == nil else { return }
        starting = true
        DispatchQueue.main.async { [weak self] in self?.setup() }
    }

    func setup() {
        guard mpv == nil, let layer = layer else { return }
        guard let h = mpv_create() else {
            Diag.shared.add("内核创建失败：mpv_create 返回空")
            DispatchQueue.main.async { self.failed = "播放内核没起来" }
            return
        }
        mpv = h
        Diag.shared.add("内核创建：libmpv")

        mpv_set_option_string(h, "config", "no")
        mpv_set_option_string(h, "terminal", "no")
        mpv_set_option_string(h, "idle", "yes")

        // 渲染：Metal（经 MoltenVK）
        mpv_set_option_string(h, "vo", "gpu-next")
        mpv_set_option_string(h, "gpu-api", "vulkan")
        mpv_set_option_string(h, "gpu-context", "moltenvk")

        // 解码：默认走 VideoToolbox 硬解。裸流（辽宁那批组播转单播）在 load() 里会切成软解 ——
        // VideoToolbox 遇到丢包造成的坏帧不会自愈，会一直花到下一个关键帧（这就是「打开就花屏」）。
        mpv_set_option_string(h, "hwdec", "videotoolbox")
        mpv_set_option_string(h, "hwdec-codecs", "h264,hevc,prores")

        // 直播缓存：以前给了 8 秒。实测央视联通单播那条一片就是 5.4MB / 5 秒，
        // 8 秒才等于一片半 —— 播到片尾时下一片还在路上，每片边界都顿一下，
        // 看着就是「播十秒卡一下」。现在给 15 秒（两到三片），
        // 并且起播先攒够 2 秒再开声，而不是边下边播。
        mpv_set_option_string(h, "cache", "yes")
        // **216：30 → 45 秒。** 用户反复报的「所有区所有台播一播就卡」，
        // 有一条是纯缓冲算术：央视那批（CCTV-1/12 最明显）**一片 10 秒、4~5MB**，
        // 30 秒缓存只等于 3 片，扣掉起播滞后（live-edge）手里就剩两片 ——
        // 片边界那一下下一片还在路上，缓存见底 → `paused-for-cache` → 画面定住。
        // 45 秒 = 4 片多，播一片、手里还有三片，片边界不再见底。
        mpv_set_option_string(h, "cache-secs", "45")
        // 缓冲掉下去之后**恢复的门槛**要低，否则攒回 15 秒才继续播 = 一停十几秒。
        // 4 秒：抖完立刻接着走，观感是「顿一下」，不是「卡住半天」。
        mpv_set_option_string(h, "min-cache-secs", "4")
        mpv_set_option_string(h, "demuxer-max-bytes", "256MiB")
        mpv_set_option_string(h, "demuxer-max-back-bytes", "24MiB")
        mpv_set_option_string(h, "demuxer-readahead-secs", "45")
        mpv_set_option_string(h, "demuxer-seekable-cache", "yes")
        mpv_set_option_string(h, "cache-pause-initial", "yes")
        // 缓冲掉下去时内核会先停一下等数据。**这里 0.3 秒是 215 之前留下的坑**：
        // 0.3 秒只够内核收回一丁点数据就往下走，走两步又立刻见底 ——
        // 表现就是「画面一直在小幅一停一顿」，所有区所有台都一样（这是播放器通用路径）。
        // 1.2 秒：够攒回一两秒、又不至于让用户看出停顿。
        mpv_set_option_string(h, "cache-pause-wait", "1.2")

        // **这条是「播十秒重播同一段」的根治**。
        // ffmpeg 的 hls 解复用默认从「清单倒数第 3 片」起播（live_start_index=-3）。
        // 我们中继给的窗口是滚动累加的连续窗口，倒数第 3 片往往就是 10~15 秒之前的画面；
        // 于是每次重连（内核自己重连、或上层原地重连）都会退回去把那 10 秒再播一遍 ——
        // 用户看到的就是「播十秒→回到刚才那段→再播十秒」无限循环。
        // 但设成 1 又走到另一个极端：从最后一片起播 = 手上一片缓冲都没有，
        // 播完这一片就只能干等源站生成下一片。实测（同一条台湾源、中继挂上去连播 120 秒）：
        //   live-edge=1 → 播放速度 0.973~1.03 倍，贴着 1.0 卡边，抖动一下就积压 → 卡顿
        //   live-edge=2 → 1.03~1.08 倍，稳定有余量
        // **216：2 → 3。** 2 片对 1~5 秒一片的源够用，对**10 秒一片**的央视/台湾成人
        // 就等于手里只有 10 秒、播到 8 秒时下一片还在路上 —— 每片边界顿一下，
        // 正是用户说的「CCTV-1 / CCTV-12 播一播就卡，最严重」。
        // 3 片：10 秒片的源手里握着 20 秒余量，片边界不再卡。
        // 中继给的窗口是 90 秒（9 片 10 秒片），够它整段预读，不会退到窗口外。
        mpv_set_option_string(h, "hls-live-edge", "3")

        mpv_set_option_string(h, "framedrop", "decoder+vo")
        // 直播流的音频时间戳本来就抖（尤其组播转单播）。video-sync=audio 会不停等音频、追音频，
        // 看着就是一顿一顿。desync 让画面跟着解码走，不追音频 —— 音画最多差几十毫秒，感觉不到。
        mpv_set_option_string(h, "video-sync", "desync")
        mpv_set_option_string(h, "interpolation", "no")
        // 2MiB 对「一片 5.4MB」的央视源太小：一次 read 就要跨好几个缓冲块，
        // 片边界那一下的拷贝和等待全算在起播/续播的延迟里。给 8MiB，够一整片。
        mpv_set_option_string(h, "stream-buffer-size", "8MiB")

        mpv_set_option_string(h, "hls-bitrate", "max")
        // 20 秒：央视那批一片 5.4MB（≈8.6 Mbps），手机链路上拉一片接近 8 秒是常态。
        // 原来 10 秒，一抖就判超时 —— 而超时之后 ffmpeg 的 hls 会对**整片**放弃（skipping），
        // 丢掉的正好是 4.968 秒，音轨 PTS 随即从 24.992 跳到 29.960，从此音画错位、花屏。
        // 用户日志里那一串 non-existing PPS / Missing reference picture 全是这一跳的下游后果。
        mpv_set_option_string(h, "network-timeout", "20")
        mpv_set_option_string(h, "stream-lavf-o",
                              "reconnect=1,reconnect_streamed=1,reconnect_delay_max=2")

        // **1.10.137 / 230：这一段曾经把上面 216 的 45 秒缓存整个盖掉。**
        //
        // mpv 的 option 是「后写的赢」，而 188 这段排在 216 那段的**后面**：
        //   cache-secs        45 → 12
        //   demuxer-max-bytes 256MiB → 64MiB
        // 也就是说 216 那轮「缓存提到 45 秒吸收 10 秒一片的源」从来没生效过，
        // 真机一直跑在 12 秒 / 64MiB 上 —— 用户「所有区所有台播一播就卡」，
        // 缓存这一路的原因根本没被修掉。
        //
        // 现在这里只留「起播不攒满」这一条。缓冲深度改由 `performLoad` 按流类型设：
        //   HLS → 45 秒（10 秒一片的央视/联通源，手里握着 4 片）、256MiB
        //   裸流 → 28 秒（吸收组播转发带宽抖动）、192MiB
        // 按类型分开是必须的：裸流没有「片」的概念，缓存深只是多排点字节，不影响出画面；
        // HLS 缓存再深也没用，卡的是片边界，得靠 live-edge。
        mpv_set_option_string(h, "cache", "yes")
        mpv_set_option_string(h, "cache-pause-initial", "no")

        // 台湾/成人区那批网关源是 302 跳到 https，但证书名跟域名对不上（CDN 前置），
        // mpv 默认 tls-verify=yes 会直接拒绝 → 台全黑。这类转发站证书普遍不规范，关掉校验才能解。
        mpv_set_option_string(h, "tls-verify", "no")
        mpv_set_option_string(h, "http-header-fields", "User-Agent: ZakaTV-iPad/1.0")

        // 这些源是 http 明文 + 裸流，别让字幕/音轨自动挑走
        mpv_set_option_string(h, "subs-fallback", "no")
        mpv_set_option_string(h, "sub-auto", "no")
        mpv_set_option_string(h, "audio-file-auto", "no")

        var wid = Int64(bitPattern: UInt64(UInt(bitPattern: Unmanaged.passUnretained(layer).toOpaque())))
        mpv_set_option(h, "wid", MPV_FORMAT_INT64, &wid)

        let st = mpv_initialize(h)
        guard st >= 0 else {
            Diag.shared.add("mpv_initialize 失败：\(st)")
            DispatchQueue.main.async { self.failed = "播放内核没起来（初始化 \(st)）" }
            mpv_terminate_destroy(h)
            mpv = nil
            return
        }
        Diag.shared.add("内核就绪：mpv_initialize 成功")

        mpv_request_log_messages(h, "warn")
        mpv_set_wakeup_callback(h, { ctx in
            guard let ctx else { return }
            let me = Unmanaged<MPVEngine>.fromOpaque(ctx).takeUnretainedValue()
            me.readEvents()
        }, Unmanaged.passUnretained(self).toOpaque())

        setVolume(Prefs.volume)
        DispatchQueue.main.async {
            self.ready = true
            self.startTicker()
            if let p = self.pendingURL {
                self.pendingURL = nil
                self.load(url: p)
            }
        }
    }

    private func startTicker() {
        tick?.invalidate()
        tick = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    private func poll() {
        guard let h = mpv, let l = layer else { return }

        // 兜底：layoutSubviews 在少数情况下不会再触发（SwiftUI 复用视图、切后台回来重建 surface），
        // 每 250ms 顺手把渲染分辨率和视图尺寸对一次 —— 只要对不上就重设，
        // 免得又回到「画面缩在中间一小块」那个老毛病上。
        // （这一段是纯 UIKit 属性，留在主线程没问题）
        if l.bounds.width >= 2, l.bounds.height >= 2 {
            let s = l.contentsScale > 0 ? l.contentsScale : UIScreen.main.nativeScale
            // 170：不再按屏幕像素封顶 —— 封顶会让交换链比 layer 的实际像素小，
            // 贴上去只占一角，整个屏幕就变成"一小块画面 + 大片黑"。
            // 现在画面层永远等于播放区，缓冲区直接跟着视图尺寸走。
            let want = CGSize(width: max(2, l.bounds.width * s),
                              height: max(2, l.bounds.height * s))
            if abs(l.drawableSize.width - want.width) > 0.5
                || abs(l.drawableSize.height - want.height) > 0.5 {
                l.drawableSize = want
            }
        }

        // 读内核状态放到 core 队列，别在主线程同步读（见 core 的注释）
        // 背压：上一次还没回来就跳过这一拍。内核卡在死源上时 mpv_get_property 会等好几秒，
        // 不跳过的话 core 队列会被 4 次/秒的轮询塞满，后面真正的 loadfile 排在这堆轮询后面 —— 起播白白变慢。
        pollLock.lock()
        if pollInFlight {
            pollLock.unlock()
            return
        }
        pollInFlight = true
        pollLock.unlock()

        core.async { [weak self] in
            guard let self else { return }
            // 优先取「显示尺寸」：dwidth/dheight 已经把 anamorphic 像素比和旋转算进去了，
            // 拿它算比例才不会把 4:3 的裸流铺成一条。老内核没有这两个属性时退回 width/height。
            var w = Int(self.getInt(h, "dwidth"))
            var hh = Int(self.getInt(h, "dheight"))
            if w <= 0 { w = Int(self.getInt(h, "width")) }
            if hh <= 0 { hh = Int(self.getInt(h, "height")) }
            // 直播流的播放位置一直在往前走；它停住 = 真卡死。
            // 以前靠「画面尺寸清零」判卡死，可尺寸一清界面就黑一下，闪得厉害。
            let pos = self.getDouble(h, "time-pos")
            // **171：这条流的「活证据」—— 解码器已经吐出多少帧。**
            // pos 停住但帧号在涨 = 时基没走而已，画面是活的（169 日志里被误杀的就是这种）。
            let frameNo = Int(self.getInt(h, "estimated-frame-number"))
            // 内核自己的暂停态（用户暂停 / 锁屏 / 切后台）。暂停时 pos 不走是正常的。
            let pausedNow = self.getInt(h, "pause") != 0
            // 点播进度条要的三个数（磁力片/8大系列与女优专区）：
            // duration 直播流通常是 0 或 inf，进度条就不出现；demuxer-cache-time 是内核手里
            // 还压着多少秒，拿它算「已缓冲到哪儿」，拖动时能直接告诉用户这一下要不要等。
            let durV = self.getDouble(h, "duration")
            let cacheSec = self.getDouble(h, "demuxer-cache-time")
            // 缓冲态：paused-for-cache=1 表示内核自己停了在等数据（不是卡死）；
            // cache-buffering-state 是百分数，给自检页看「这条源下不动」还是「真冻住」。
            let bufPct = Int(self.getInt(h, "cache-buffering-state"))
            let waiting = self.getInt(h, "paused-for-cache") != 0
            // 实际解码帧率：直播正常 25/30。残流（8 秒只 10~16 帧）会掉到 2 以下，
            // 画面看着就是冻住的。老内核没这个属性时读 0，上层按「不知道」处理。
            let fps = self.getDouble(h, "estimated-vf-fps")
            // 内核算出来的**显示宽高比**（SAR / 旋转 / 变形像素都算进去了）。
            // 铺满的放大倍数完全靠这个数：dwidth/dheight 个别解码路径给的还是码流尺寸，
            // 带像素比的片（1440×1080 当成 16:9）就差着一截 —— 铺满时差多少就露多少黑。
            let vAsp = self.getDouble(h, "video-params/aspect")
            // **170：内核画布有多大、画面摆在哪一块。**
            // `osd-dimensions/x0..y1` 就是"画面矩形"，是内核自己算完的结果 ——
            // 外层不再猜比例，直接按这个矩形缩放到目标位置（见 ZKStageView）。
            // **172：这六个属性是整数像素，必须走 getNum（先 DOUBLE 后 INT64），
            // 用 getDouble 硬读会全变 0 —— 171 三档不动就是这个原因。**
            let ow = self.getNum(h, "osd-dimensions/w")
            let oh = self.getNum(h, "osd-dimensions/h")
            let ox0 = self.getNum(h, "osd-dimensions/x0")
            let oy0 = self.getNum(h, "osd-dimensions/y0")
            let ox1 = self.getNum(h, "osd-dimensions/x1")
            let oy1 = self.getNum(h, "osd-dimensions/y1")
            var pic = CGRect.zero
            var canvas: Double = 0
            if ow.isFinite, oh.isFinite, ox0.isFinite, oy0.isFinite,
               ox1.isFinite, oy1.isFinite,
               ow > 2, oh > 2, ox1 > ox0 + 1, oy1 > oy0 + 1 {
                pic = CGRect(x: ox0 / ow, y: oy0 / oh,
                             width: (ox1 - ox0) / ow, height: (oy1 - oy0) / oh)
                canvas = ow / oh
            }
            // 内核自己报的「当前装载的文件」。`loadfile` 是异步的：下发之后到真正切流之间，
            // time-pos / dwidth 读到的**全是上一条流的**。不核对这一点，
            // 换台瞬间就会拿上一台的分辨率和进度当这一台用 ——
            // 表现就是「刚点开就显示已出画」其实黑屏、以及「上一台还在跑，
            // 这一台永远等不到断流」。这一代起播一律以 path 对上为准。
            let cur = self.getString(h, "path") ?? ""
            DispatchQueue.main.async {
                self.bufferPercent = max(0, min(100, bufPct))
                // 顿挫量化：进来一次缓冲算「停一次」，缓冲时长按实际拍间隔累加。
                // 轮询有背压（上拍没回来这拍跳过），所以间隔不能按固定 0.25 算，取真实墙钟差。
                let now = Date()
                let dt = max(0, min(1.0, now.timeIntervalSince(self.lastPollAt)))
                self.lastPollAt = now
                // **171：帧号在涨 = 解码器还在按点吐帧 = 这条流活着。**
                // 判死那边拿 lastFrameAt 跟 lastProgress 取小的那个（任一在推进就算活）。
                if frameNo > 0 {
                    if !self.frameKnown { self.frameKnown = true }
                    if frameNo != self.lastFrameNo {
                        self.lastFrameNo = frameNo
                        self.lastFrameAt = now
                    }
                }
                self.corePaused = pausedNow
                if waiting {
                    self.cacheWaitSec += dt
                    if !self.wasBuffering { self.cacheStalls += 1 }
                }
                self.wasBuffering = waiting
                self.buffering = waiting
                // 播放还在跑：直连名额续租（4 秒一次够了，租约是 30 秒）。
                // 不续的话租约到期会把「正在播的台」当成已经停播，
                // 探活和清单刷新就会去打一台已经被播放占满的面板 → 403。
                if self.frameReady, let k = self.directHoldKey,
                   now.timeIntervalSince(self.lastDirectTouch) > 4 {
                    self.lastDirectTouch = now
                    Net.HostConn.shared.touchLive(k)
                }
                self.vfFps = fps
                // 画面矩形只在真的变了才刷新（0.25 秒一拍，别把界面刷爆）
                if pic != .zero,
                   abs(pic.minX - self.picFrac.minX) > 0.002
                    || abs(pic.minY - self.picFrac.minY) > 0.002
                    || abs(pic.width - self.picFrac.width) > 0.002
                    || abs(pic.height - self.picFrac.height) > 0.002 {
                    self.picFrac = pic
                }
                if canvas > 0.2, canvas < 6, abs(canvas - self.canvasAspect) > 0.005 {
                    self.canvasAspect = canvas
                }
                // **172：画面该显示成多宽。** 外层在量不到 osd 矩形时靠它算画面该占哪一块。
                var aspShow = vAsp
                if !(aspShow > 0.2 && aspShow < 6) {
                    aspShow = (w > 2 && hh > 2) ? Double(w) / Double(hh) : 0
                }
                if aspShow > 0.2, aspShow < 6, abs(aspShow - self.displayAspect) > 0.005 {
                    self.displayAspect = aspShow
                }
                // 进度条三件套。传上来的时长可能是 inf（直播）或负数（还没解析完），都能滤掉：
                // 只有 0 < dur < 72 小时才当成「这是一部点播片」。
                if pos.isFinite, pos >= 0 { self.position = pos }
                if durV.isFinite, durV > 1, durV < 86400 * 3 {
                    self.duration = durV
                }
                if pos.isFinite, cacheSec.isFinite, cacheSec >= 0 {
                    let b = pos + cacheSec
                    self.bufferedTo = (self.duration > 1) ? min(b, self.duration) : b
                }
                // 目标帧率基准：出画后取观测峰值（25/30），用来判「掉了一半」
                if self.frameReady, fps > self.baseFps, fps < 121 { self.baseFps = fps }
                // path 对不上 = 内核还没切到这一代（或者根本没有 path 属性，老内核按可用处理）
                // 注意：内核报的 path 是我们真正下发的地址 —— 需要中继改写的源
                // （台湾那批相对地址）下发的是 `http://127.0.0.1:port/pl/<id>`，不是原始地址。
                // 所以拿 wrap(uiURL) 再算一次（同源同 id，幂等）来比。
                let expect = PlaylistRelay.shared.wrap(self.uiURL)
                let sameFile = cur.isEmpty || cur == self.uiURL || cur == expect
                // 播放位置真的在往前走 —— 这一条**不受 path 影响**。
                // path 只用来判断「这是不是这一代」，绝不能拿它挡进度计时：
                // 源站 302 到 CDN、或内核对地址做了归一化时 path 永远对不上，
                // 那样 lastProgress 会永远冻住 → 10 秒后被判断流 → 原地重连 → 退回重播。
                if pos > 0 {
                    // 位置后退 = 又开始重播前面那段，计一次
                    if self.lastPos > 0, pos < self.lastPos - 1.0 {
                        self.rewinds += 1
                    }
                    if self.lastPos < 0
                        || pos > self.lastPos + 0.04
                        || pos < self.lastPos - 1.0 {
                        self.lastPos = pos
                        self.lastProgress = Date()
                    }
                }
                if sameFile {
                    if self.reconfigPending { self.frameReady = true; self.reconfigPending = false }
                    // 兜底：极少数情况下 VIDEO_RECONFIG 没投递到（内核刚起、事件被合并），
                    // load 过去 1.5 秒且位置在走、且内核报的确实已经是这一代，就认它出画。
                    if !self.frameReady, pos > 0,
                       Date().timeIntervalSince(self.loadAt) > 1.5 {
                        self.frameReady = true
                    }
                } else if !self.frameReady, pos > 0,
                          Date().timeIntervalSince(self.loadAt) > 2.5 {
                    // 兜底：path 一直对不上（个别内核对地址做了归一化）但位置确实在走。
                    // 宁可放行也不能让画面永远黑着 —— 这一条只在上面那条走不通时才生效。
                    self.frameReady = true
                }
                // 尺寸照旧交给 applyResolution —— 它自己被 frameReady 挡着，
                // 上一条流的尺寸进不来（frameReady 在这一代出画前一直是 false）。
                self.applyResolution(w, hh, vAsp)
                // 这一代真的出画了 → 把铺法重新推一次（新流可能把 keepaspect 覆盖掉，
                // 覆盖成 no 的画面就是被拉扁的）。
                if self.frameReady, !self.fitPushed {
                    self.fitPushed = true
                    self.pushFit()
                }
                self.pollLock.lock()
                self.pollInFlight = false
                self.pollLock.unlock()
            }
        }
    }

    /// 把内核报的分辨率贴到 UI 上，顺便判花屏
    private func applyResolution(_ w: Int, _ hh: Int, _ aspect: Double = 0) {
        // 自动裁边已经彻底摘掉（见 autoCropOnce 的说明）：它对直播流根本判不准，
        // 会把画面顶部整段当黑边裁掉，用户看到的就是「只剩腿和脚、上半身没了」。
        //
        // 本代还没重建视频输出时，读到的尺寸属于上一条流 —— 必须当作「还没出画」。
        guard frameReady else { return }
        if w > 0 { hadPicture = true }

        // **151：比例这块重写。**
        // 老逻辑是「比例变化 <1.5% 就当没变」。解码器换轨/切档那一瞬间报出来的中间值
        // （比如先给 1920×1080、随后才给带像素比的 1440×1080）差值正好落在 1.5% 以内时，
        // 画面框就**一直是错的** —— 用户看到的就是「有的台打开比例就不对」
        // 和「播一播忽然变形、过一会儿又自己好了」。
        // 现在改成：同一个尺寸**连续两拍（约 0.5 秒）一致**才认。抖动过不了这一关，
        // 真变化 0.5 秒内一定生效，而且一到位就是准的、不再差一点点。
        if w > 2, hh > 2 {
            if w == pendingW, hh == pendingH {
                pendingCount += 1
            } else {
                pendingW = w
                pendingH = hh
                pendingCount = 1
            }
            // 这一代还没出过尺寸：第一拍就认，别让用户为「稳」多等半秒黑屏。
            let firstTime = videoWidth == 0 || videoHeight == 0
            if firstTime || pendingCount >= 2 {
                if videoWidth != w || videoHeight != hh {
                    videoWidth = w
                    videoHeight = hh
                    let r = Double(w) / Double(hh)
                    if r > 0.2, r < 6 {
                        lastGoodAspect = r
                        if !loadedChannelID.isEmpty {
                            Prefs.setAspectFor(loadedChannelID, CGFloat(r))
                        }
                    }
                    Diag.shared.addThrottled(
                        String(format: "画面比例 %d×%d = %.3f", w, hh, r),
                        key: "aspect", seconds: 4)
                }
            }
        }

        // **166：显示宽高比单独记一份。**
        // dwidth/dheight 在带像素比的片（1440×1080 = 16:9）上会给出 4:3，
        // 铺满时按 4:3 放大 → 画面只盖住中间一段，两边各露一条黑。
        // 内核自己算好的 video-params/aspect 才是"这块画面该显示成多宽"。
        if aspect > 0.2, aspect < 6 {
            if abs(reportedAspect - aspect) > 0.005 {
                reportedAspect = aspect
                if !loadedChannelID.isEmpty {
                    Prefs.setAspectFor(loadedChannelID, CGFloat(aspect))
                }
                Diag.shared.addThrottled(
                    String(format: "显示比例 %.3f（含像素比）", aspect),
                    key: "aspect2", seconds: 4)
            }
        }

        // 花屏判定：**按时间窗内的坏帧密度**，不再按「出画面起累积几条」。
        //
        // 1.10.137 真机日志（辽宁都市 · `/rtp/232.0.0.154:1234` 组播转单播）：
        // ```
        // 21:26:16  辽宁都市：出画面 ✔（第 1/3 条）
        // 21:27:01  内核 mpegts: Packet corrupt
        // 21:27:03  这条流花屏（3.5 秒 6 个坏帧），准备换源     ← 播了 46 秒，画面一直是好的
        // 21:27:04  换下一条（第 2 条，hywy.top:6639 —— 这条其实是死的）
        // 21:27:41  辽宁都市：所有候选都不通
        // ```
        // 老代码的 `qualityFrom` 是「出画面那一刻」，`decodeErr` 一直累加不清，
        // 于是「3.5 秒 6 个坏帧」实际变成了「46 秒里攒够 6 个」。对丢包 9~31% 的
        // 组播转单播流这几乎是必中——等于每条组播源播一会儿都会被主动扔掉，
        // 而换出去的那几条（bfgd 502 / hywy 拉一半断）都是死的，用户从「偶尔糊一块」直接变全黑。
        //
        // 现在：干净 HLS 源照旧严（6 秒 / 6 条，实测干净源 0 条、残源 15~60 条，隔着一条街）；
        // 裸流（组播转单播）按 20 秒 / 45 条，并且要**隔 20 秒两轮都还在花**才换源——
        // 丢包糊一块是这种源的常态，不该拿它当「这条源坏了」。
        if w > 0 {
            if qualityJudged {
                qualityJudged = false
                qualityFrom = Date()
                decodeErr = 0
                errLock.lock(); decodeErrAt.removeAll(); errLock.unlock()
                rawBlurStrikes = 0
                lastRawBlurAt = Date.distantPast
            }
            let now = Date()
            let rawNow = Net.isRaw(uiURL)
            let win: TimeInterval = rawNow ? 20 : 6
            let need = rawNow ? 45 : 6
            errLock.lock()
            let stamps = decodeErrAt
            errLock.unlock()
            let recent = stamps.reduce(0) { $0 + (now.timeIntervalSince($1) <= win ? 1 : 0) }
            // 窗口里一条坏帧都没有 = 刚才那一阵花已经过去了，分轮计数归零
            if recent == 0, !badQuality { rawBlurStrikes = 0 }
            if !badQuality, now.timeIntervalSince(qualityFrom) > max(3.5, win), recent >= need {
                if rawNow {
                    // 组播流：第一轮只记一笔，隔 20 秒还在花才真换。
                    // 宁可让用户偶尔糊一下，也不要把唯一活着的那条线换掉。
                    if now.timeIntervalSince(lastRawBlurAt) >= 20 {
                        if rawBlurStrikes >= 1 {
                            badQuality = true
                            Diag.shared.add("这条组播流持续花屏（\(Int(win)) 秒 \(recent) 个坏帧，两轮都超标），换源")
                        } else {
                            rawBlurStrikes = 1
                            lastRawBlurAt = now
                            Diag.shared.add("这条组播流在花（\(Int(win)) 秒 \(recent) 个坏帧），先留着播，再花一轮才换源")
                        }
                    }
                } else {
                    badQuality = true
                    Diag.shared.add("这条流花屏（\(Int(win)) 秒 \(recent) 个坏帧），准备换源")
                }
            }
        }
    }

    // MARK: 控制

    func load(url: String) {
        uiURL = url
        loadedChannelID = channelID
        staleStream = false
        // 216：换台开新的一轮，渲染后端重建次数归零（不然一天里攒够 3 次就一直被判成源坏）
        voRestarts = 0
        // 217：换台也要清掉「重连回退」的窗口，不然上一台的抖动会算到这一台头上
        avRewinds = []
        lastAvRewindAt = Date.distantPast
        // **磁力点播单独给内核更长的等字节时间（1.10.47 / 98）**。
        // 本地 /bt/ 流是边下边读：某一块还没下到时中继会原地重试（不再断连接），
        // 这段时间 socket 上可能十几秒没有新字节。直播用的 20 秒超时会把它判成死连接，
        // 播放器于是丢掉连接、从头 Range 0 重下 —— 97 版 10:50:30 那次重连
        // 预取 768KB 花了 17.4 秒，就是这么滚起来的。
        // 点播允许慢：磁力流给 120 秒；直播流照旧 20 秒，不让死源拖住换台。
        if let h = mpv {
            let isBT = url.contains("/bt/")
            _ = mpv_set_property_string(h, "network-timeout", isBT ? "120" : "20")
        }
        failed = ""
        videoWidth = 0
        videoHeight = 0
        // 待定比例清掉（新流要从头量两拍）；**lastGoodAspect 故意不动**：
        // 重连/换源那一刻 videoWidth 归零，画面框照着上次的好比例摆，才不会跳一下。
        pendingW = 0
        pendingH = 0
        pendingCount = 0
        // 显示比例跟着这一代一起清（它是这条流的属性，不能留给下一条）。
        reportedAspect = 0
        fitPushed = false
        loadAt = Date()
        endedSeq = 0
        reconnectSeq = 0
        hadPicture = false
        frameReady = false
        reconfigPending = false
        edgeChecked = false
        lastProgress = Date()
        lastPos = -1
        rewinds = 0
        softReconnects = 0
        staleListHits = 0
        avJumpHits = 0
        avRealigns = 0
        eofReloads = 0
        lastEOFReload = Date.distantPast
        // 换片就把进度清零，否则新片开头会先显示上一部的时长
        duration = 0
        position = 0
        bufferedTo = 0

        // 裸流（辽宁那批 /rtp/ 组播转单播）单独一套解码参数，这是「打开就花屏卡顿」的两条根：
        //
        // ① 软解。VideoToolbox 碰到 TCP 丢包造成的坏帧不会自愈，会一直花到下一个关键帧 ——
        //    家宽转发的裸流丢包本来就常见，所以一打开就花。软解遇到坏帧丢掉接着解，画面很快自己回来。
        //    iPad 软解 1080p 毫无压力，代价只是耗电。
        // ② 明确按 mpegts 解。`/rtp/232.0.0.154:1234` 没有扩展名，以前全靠 lavf 自己 probe，
        //    猜偏了就是花屏或时长错乱。
        let raw = Net.isRaw(url)
        // 硬解降级：这台源站以前把 VideoToolbox 撞崩过（restream 拼出来的坏 GOP、
        // 参考帧序号越界），这一代直接软解，不用再崩一次。
        // 记源站而不记台：同一台机器上下一台大概率是同样的拼接流。
        let softOnly = raw || softOnlySource(url)
        hwActive = !softOnly
        decodeErr = 0
        errLock.lock(); decodeErrAt.removeAll(); errLock.unlock()
        rawBlurStrikes = 0
        lastRawBlurAt = Date.distantPast
        hwFailHits = 0
        hwDowngraded = false
        lastHwFailAt = Date.distantPast
        qualityJudged = true
        qualityFrom = Date.distantPast
        badQuality = false
        vfFps = 0
        cacheStalls = 0
        cacheWaitSec = 0
        baseFps = 0
        wasBuffering = false
        lastPollAt = Date()

        guard mpv != nil else {
            // 内核还在起：以前这里直接 return，loadfile 就丢了，
            // 用户看到的是「正在找线路」直到超时换源（第一台几乎必踩）。
            pendingURL = url
            Diag.shared.add("内核还没就绪，先记下这台，起来立刻开：\(url)")
            return
        }
        // 这条地址要是由内核自己去连上游（不进中继），面板上就真有一条我们的 TCP ——
        // 账上必须占着，否则探活/清单以为没人用照打，面板 max_connections=1 一打就 403。
        noteDirectPlayback(url)
        Diag.shared.add("起播 \(url)")

        // **起播前先量音画时间戳差**（1.10.99 / 150）
        //
        // 台湾成人那批裸 TS 里有几条台把音频 PES 的 PTS 标到视频前面几十秒：
        // 松视1台 +31.43s、惊艳台 +97.38s、香蕉台 HD +45.63s（实测表见 AVStamp.swift）。
        // 流本身有声（AAC 48k 立体声，volumedetect max -7.5~-17.6 dB），
        // 是播放器按 PTS 对齐把音频排到几十秒后 —— 用户看到的就是「画面正常、一直没声」。
        //
        // 放在 loadfile 之前量：这批是单连接面板，等内核连上了再开第二条去探测会抢槽位。
        if AVStamp.shouldProbe(url) {
            // 上次量到过就直接用（同一台的偏移是源侧固定标错，真机日志里两次一模一样）。
            // 第一次仍然实探；第二、三次点开省掉这 2 秒，切台利索得多。
            if let c0 = AVStamp.cachedDiff(url) {
                let c = max(-AVStamp.clampMax, min(AVStamp.clampMax, c0))
                pendingAudioDelay = abs(c) > AVStamp.threshold ? c : 0
                if abs(pendingAudioDelay) > AVStamp.threshold {
                    Diag.shared.add("音画偏移沿用上次量到的 \(String(format: "%+.2f", c0)) 秒（跳过探测，直接起播）")
                }
                core.async { [weak self] in
                    guard let self else { return }
                    self.performLoad(url)
                }
                return
            }
            AVStamp.probe(url) { [weak self] d in
                guard let self else { return }
                AVStamp.rememberDiff(url, d)
                if let dv = d, abs(dv) > AVStamp.threshold {
                    let c = max(-AVStamp.clampMax, min(AVStamp.clampMax, dv))
                    self.pendingAudioDelay = c
                    Diag.shared.add("音画时间戳错位 \(String(format: "%+.2f", dv)) 秒（音频 PES 的 PTS 标在视频之后）→ 起播即把音频提前对齐")
                } else {
                    self.pendingAudioDelay = 0
                }
                self.core.async { [weak self] in
                    guard let self else { return }
                    self.performLoad(url)
                }
            }
        } else {
            pendingAudioDelay = 0
            // 全部 mpv 调用排到 core 队列：主线程只负责改 UI 状态
            core.async { [weak self] in
                guard let self else { return }
                self.performLoad(url)
            }
        }
    }

    /// 真正的载入（1.10.99 / 150 从 `load` 里抽出来：探测完音画时间戳后再进来）
    private func performLoad(_ url: String) {
            // 裸流（辽宁那批 /rtp/ 组播转单播）单独一套解码参数
            // **146：裸流这批的硬解从 zero-copy 换成 copy。**
            // 台湾成人（15.204.105.50 松视那批）和 kstv 那批是「上游送什么就解什么」的裸 TS，
            // 真机日志里一直在报 `h264: non-existing SPS 0 referenced in buffering period` ——
            // 解码器拿到的是一段没有 SPS/PPS 的画面。这种流喂进 VideoToolbox 的
            // zero-copy 直通路径，边界一坏就是整个进程被系统杀掉，
            // 用户看到的就是「播一播 App 自己闪退」（松视2台）。
            // copy 模式让解码器先拿到一份完整帧再交出去，代价是一次内存拷贝，
            // 换来不掉进程。其它源（HLS / 115 / MissAV）照旧 zero-copy，性能不动。
            // 1.10.99 / 150：这段从 `load` 的 core.async 闭包里抽成了独立方法，
            // `raw` / `softOnly` 原本是 load 里的局部变量（闭包能捕获，方法不能），
            // 这里必须自己算一遍 —— 漏了就是 `cannot find 'raw' in scope`（150 第一次构建的编译错误）。
            let raw = Net.isRaw(url)
            let softOnly = raw || self.softOnlySource(url)
            let fragileHost = URL(string: url)?.host ?? ""
            let fragile = raw || AppConfig.isKernelDirectHost(fragileHost)
                || AppConfig.isRawRelayHost(fragileHost)
            self.setProp("hwdec", softOnly ? "no" : (fragile ? "videotoolbox-copy" : "videotoolbox"))
            if raw {
                self.setProp("demuxer-lavf-format", "mpegts")
                // **这里曾经挂过 `fflags=+discardcorrupt`，现在删掉**（2026-12-24 实测推翻）：
                // 同一路辽宁裸流 20 秒对比 —— 不加 239 帧，加了只剩 45 帧。
                // 原因：discardcorrupt 会把整个坏 GOP 判死丢掉，然后干等下一个关键帧，
                // 而这条流恰好每个 GOP 都带坏包 —— 于是「每几秒冻 1 秒」变得更狠。
                // 宁可让解码器带着坏帧往前糊一块，也不要大面积跳秒。
                // 实测这批组播代理推的流在丢包：8 秒只解出 2~6 帧，满屏
                // `co located POCs unavailable` / `intra4x4 mode -1` / `bytestream -7`。
                // 解码器碰到坏宏块会反复重试整帧，越重试越卡 —— 用户看到的就是
                // 「花屏 + 播两秒顿一下」，换个代理也一样（是回传丢包，不是这一台的事）。
                // skiploopfilter=all：跳过去块滤波。本来就糊的流看不出差别，
                //   但省掉大量逐帧运算，卡顿明显减轻。
                // vd-lavc-fast：允许跳过非关键参考帧直接出画，代价是偶尔糊一小块，
                //   收益是不再整帧卡住等参考 —— 残流上这是唯一划得来的取舍（软解，不占硬件）。
                self.setProp("vd-lavc-skiploopfilter", "all")
                self.setProp("vd-lavc-fast", "yes")
                // 软解多给几路线程：坏帧不会堵住整条解码队列
                self.setProp("vd-lavc-threads", "4")
                // **1.10.137 / 230（本轮真机日志）：裸流的缓冲按类型单独给。**
                //
                // 辽宁都市这条组播转单播（232.0.0.154）本轮实测带宽：
                // 起播那头 8 秒只给 221KB（≈27KB/s），之后 10 秒给 686KB/s ~ 983KB/s。
                // 1080p 要 500KB/s 上下，也就是说它会在「够」和「不够」之间来回跳。
                // 12 秒缓存（188 遗留值）扛不住这种跳 —— 一跳就见底、一见底画面就定住，
                // 用户看到的就是「播一播就卡，卡完还花屏」。
                //
                // 28 秒：够跨两次大抖动。裸流没有片边界，缓存深只是排队的字节多，
                // 出画面的速度不受影响（起播仍然是 cache-pause-initial=no 直接出图）。
                self.setProp("cache-secs", "28")
                self.setProp("demuxer-max-bytes", "192MiB")
                self.setProp("demuxer-max-back-bytes", "16MiB")
                // 上一个台若是 HLS，残留的是 hls 专用选项；套到 mpegts 上会报 invalid option。
                self.setProp("demuxer-lavf-o", "")
            } else {
                // 这里**绝对不能**写 "auto"：mpv 只认具体格式名（flv/mpegts/hls…），
                // "auto" 不是合法格式名，内核会报 `lavf: Unknown lavf format auto`
                // 紧接着 `Failed to recognize file format` —— 所有台全灭。
                // 上一台如果是裸流（设了 mpegts），换普通台必须清回空串，否则 mpegts 残留在 flv 上。
                self.setProp("demuxer-lavf-format", "")
                // 上一台是组播裸流时设过宽容解码，换到普通台必须清回去 ——
                // 属性是全局的，不清就会让正常高清台也跳过去块滤波（画面糊一层）。
                self.setProp("vd-lavc-skiploopfilter", "default")
                self.setProp("vd-lavc-fast", "no")
                self.setProp("vd-lavc-threads", "0")
                // **217：这里只留重试次数，起播点不许再写。**
                //
                // 起播点由内核初始化时的 `hls-live-edge`（3 片）统一管。
                // 216 之前这里还写着 `live_start_index=-1`，等于把「留 3 片缓冲」改成「只留 1 片」——
                // 两个参数都在往 ffmpeg 的 hls 解复用器塞同一个键，谁最后生效不确定，
                // 而按 -1 生效就是**手里永远只有一片**：播完这一片，下一片还在路上，
                // 片边界必然 `paused-for-cache`。这正是「CCTV-1 / CCTV-12 播一播就卡」的样子
                // （央视那批 10 秒一片，一片就是一个坎）。
                // seg_max_retry：ffmpeg 的 hls 解复用器默认**一片失败就直接放弃**
                // （`seg_max_retry` 默认 0，日志里 `failed too many times, skipping` 就是它）。
                // 放弃一整片 = 直接丢掉 5 秒画面和这段音轨，时间轴就断了 ——
                // 这是「音画不同步」真正的起点。217 从 3 提到 6：
                // YouTube 分片失败时中继回的是 502（让内核重试这一片，不再 302 交回内核），
                // 多给几次重试，抖一下就自己补回来了。
                self.setProp("demuxer-lavf-o", "seg_max_retry=6")
                // **1.10.137 / 230：45 秒 / 256MiB 在这里真正落地。**
                // 初始化里那段 45 秒一直被 188 的 12 秒盖着（同一 option 后写的赢），
                // 从没进过内核。上一台若是裸流（设了 28 秒 / 192MiB），换回 HLS 必须改回来，
                // 否则 10 秒一片的央视源手里只剩两三片，片边界继续卡。
                self.setProp("cache-secs", "45")
                self.setProp("demuxer-max-bytes", "256MiB")
                self.setProp("demuxer-max-back-bytes", "24MiB")
            }
            // 画面「铺满 / 适应 / 拉伸」全部由外层按实测画面矩形来缩放（170），
            // 内核这边永远等比、居中、不裁剪 —— 换台/换源回来也不会被上一档的设置带跑。
            self.setProp("keepaspect", "yes")
            self.setProp("panscan", "0")
            self.setProp("video-unscaled", "no")
            self.setProp("video-align-x", "0")
            self.setProp("video-align-y", "0")
            self.setProp("video-pan-x", "0")
            self.setProp("video-pan-y", "0")
            self.setProp("video-zoom", "0")
            // 上一台如果裁过源自带的黑边，这台必须清掉，否则会拿上一台的裁切框切新台
            self.setProp("video-crop", "")

            // 播放列表里写的是相对地址（台湾 4gtv 那批全是 `/proxy/ts?url=...`）时先过本地改写：
            // mpv 给 ffmpeg 的是自定义 AVIO，base URL 是空的，相对地址解出来还是相对地址，
            // 内核直接报 `No protocol handler found to open URL /proxy/ts?url=...`，整区全黑。
            // 115 云盘那条要带登录态：它的接口和 CDN 没 Cookie 直接回 403。
            // 换回普通源时必须复位，别把云盘的 Cookie 发给别人家的服务器。
            if C115.isCloudHost(url) {
                self.setFileOption("http-header-fields", C115.headerFields)
                // **UA 必须单独设，塞在 http-header-fields 里等于没设**（真机 102 那次 403 的一半原因）：
                // ffmpeg 的 http 协议里 `user_agent` 会盖掉 headers 里的 User-Agent，
                // 而 115 的分片地址带 `se=u,ua` —— 签名就是按 UA 签的，UA 不对必 403。
                self.setFileOption("user-agent", C115.ua)
            } else {
                self.setFileOption("http-header-fields", "User-Agent: ZakaTV-iPad/1.0")
                self.setFileOption("user-agent", "ZakaTV-iPad/1.0")
            }
            let real = PlaylistRelay.shared.wrap(url)

            // **音画时间戳错位补偿**（1.10.99 / 150，见 AVStamp.swift）
            //
            // 台湾成人那批里，音频 PES 的 PTS 比视频晚 31~97 秒的台，播放器会把音频
            // 排到几十秒之后 —— 画面正常、一直没声。量出来的差值写进 audio-delay 抵掉：
            // 正值 = 延迟音频，所以要传 `-diff`（音频提前回到与视频同一时刻）。
            // 正常台 diff≈0 → 这里写 0，不改变任何行为；换台时也会先归零，
            // 免得上一台的补偿值留给这一台（那会把本来正常的台搞成音画不同步）。
            self.setProp("audio-delay", String(format: "%.3f", -self.pendingAudioDelay))
            if abs(self.pendingAudioDelay) > AVStamp.threshold {
                Diag.shared.add("已对齐音频 · audio-delay \(String(format: "%+.2f", -self.pendingAudioDelay)) 秒")
            }

            let rc = self.commandAsync(["loadfile", real, "replace"])
            if rc < 0 {
                Diag.shared.add("载入被拒 rc=\(rc)，去参数重试")
                _ = self.commandAsync(["loadfile", real])
            }
            _ = self.commandAsync(["set", "pause", "no"])
            // **字幕紧跟着挂上**：优先「用户给这部挂过的外挂字幕」，没有就用包内自带的
            self.attachSubtitleForCurrent()
    }

    /// 挂字幕：外挂（用户自己导的/在线搜的）优先，其次包内自带。
    ///
    /// 为什么在 loadfile 之后立刻挂、而不是等出画面：
    /// 等出画面再挂，用户会先看到一两秒没有字幕的画面；
    /// 紧跟 loadfile 挂上，出第一帧就有字幕了。命令都是异步投递的，
    /// 内核按顺序处理：先换文件、再挂字幕轨，不会挂到上一条片子上。
    private func attachSubtitleForCurrent() {
        _ = commandAsync(["sub-remove"])
        setProp("sub-delay", "0")

        // ① 外挂字幕（按片记住的那一条）
        if let r = SubtitleKit.remembered(for: channelID), r.exists {
            let path = r.url.path
            let d = r.delay
            core.async { [weak self] in
                guard let self, self.mpv != nil else { return }
                _ = self.commandAsync(["sub-add", path, "select"])
                self.setProp("sub-delay", String(format: "%.2f", d))
            }
            let lb = r.label, dl = r.delay
            DispatchQueue.main.async { [weak self] in
                self?.subLabel = lb
                self?.subDelay = dl
            }
            Diag.shared.add("外挂字幕已挂上 · \(r.label) · 偏差 \(String(format: "%+.1f", r.delay))s")
            return
        }

        // ② 包内自带的（MissAV 那批已经打进包，点开就有、不走网络）
        guard let n = subName, !n.isEmpty else {
            DispatchQueue.main.async { [weak self] in
                self?.subLabel = ""
                self?.subDelay = 0
            }
            autoOnlineSubtitle()
            return
        }
        let ns = n as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension.isEmpty ? "vtt" : ns.pathExtension
        guard let p = Bundle.main.url(forResource: base, withExtension: ext, subdirectory: "subs_mav") else {
            Diag.shared.addThrottled("包内没找到这条字幕 · \(n)", key: "sub.miss.\(n)", seconds: 60)
            DispatchQueue.main.async { [weak self] in
                self?.subLabel = ""
                self?.subDelay = 0
            }
            autoOnlineSubtitle()
            return
        }
        let path = p.path
        core.async { [weak self] in
            guard let self, self.mpv != nil else { return }
            _ = self.commandAsync(["sub-add", path, "select"])
        }
        DispatchQueue.main.async { [weak self] in
            self?.subLabel = n
            self?.subDelay = 0
        }
        Diag.shared.addThrottled("本地中文字幕已挂上（包内，不走网络）· \(n)",
                                 key: "sub.local.\(n)", seconds: 60)
    }

    /// 播放时自动在线找中文字幕（1.10.68 / 119）。
    ///
    /// 用户要的是「点开就有字幕、不用手点」。内置字幕只有 18 条，其余这部片子
    /// 只能在播放时自动按番号去字幕站搜 → 下载 → 过四条合格线 → 按片记住。
    /// `SubtitleKit.autoFetch` 自己做了 12 小时节流（源站按 IP 记罚）。
    private func autoOnlineSubtitle(attempt: Int = 0) {
        let cid = channelID
        guard !cid.isEmpty, let code = autoCode, code.count >= 4 else { return }
        guard SubtitleKit.remembered(for: cid) == nil else { return }
        // **170：片长没读到就先等两秒再来。**
        //
        // 以前这里不等到时长就直接拉：`targetSec` 是 0，字幕站按番号回一堆
        // 「同一部片的不同剪辑/合集」版本，排序里片长那一项等于没起作用，
        // 结果挂上的那条整条时间轴都对不上 —— 用户说的「加载的字幕全是错的」。
        // 现在最多等 8 拍（16 秒），拿到片长再按片长挑。
        if duration <= 60, attempt < 8 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, self.channelID == cid else { return }
                self.autoOnlineSubtitle(attempt: attempt + 1)
            }
            return
        }
        let secs = duration > 60 ? duration : 0
        SubtitleKit.autoFetch(channel: cid, code: code, targetSec: secs) { [weak self] rec, msg in
            guard let rec else {
                Diag.shared.addThrottled("在线字幕自动加载没成（\(msg)）· \(cid)",
                                         key: "sub.auto.fail.\(cid)", seconds: 120)
                return
            }
            DispatchQueue.main.async {
                guard let self, self.channelID == cid else { return }
                self.useSubtitle(rec)
                Diag.shared.add("在线字幕自动挂上 · \(rec.label) · \(rec.cues) 条 · 中文 \(String(format: "%.0f%%", rec.chinese * 100))")
            }
        }
    }

    /// 点开某一部时把番号带进来（在线字幕自动加载靠它）
    func setAutoCode(_ c: String?) {
        autoCode = c
    }

    /// 点开某一部时把它的包内字幕名带进来（nil = 这部没有字幕）
    func setSubtitle(_ name: String?) {
        subName = name
    }

    /// 点开某一部时把 id 带进来 —— 「按片记住字幕」靠它。
    ///
    /// 换了另一台就把旧流标成 stale（120 日志：换台后旧裸流还在「原地续播」）。
    func setChannelID(_ id: String) {
        if !loadedChannelID.isEmpty, id != loadedChannelID {
            staleStream = true
            eofReloads = 0
        }
        channelID = id
    }

    /// 面板里换字幕：传 nil 表示关掉字幕。
    func useSubtitle(_ r: SubtitleKit.Record?) {
        if let r, r.exists {
            let path = r.url.path
            core.async { [weak self] in
                guard let self, self.mpv != nil else { return }
                _ = self.commandAsync(["sub-remove"])
                _ = self.commandAsync(["sub-add", path, "select"])
                self.setProp("sub-delay", String(format: "%.2f", r.delay))
            }
            subLabel = r.label
            subDelay = r.delay
            Diag.shared.add("外挂字幕已挂上 · \(r.label) · \(r.cues) 条 · 中文 \(String(format: "%.0f%%", r.chinese * 100))")
        } else {
            core.async { [weak self] in
                guard let self, self.mpv != nil else { return }
                _ = self.commandAsync(["sub-remove"])
            }
            subLabel = ""
            subDelay = 0
            Diag.shared.add("字幕已关闭（这部）")
        }
    }

    /// 偏差微调：每点一下 0.1 秒，立刻生效并落盘（下次点开这部自动带上）
    func setSubDelay(_ d: Double, remember: Bool = true) {
        let v = (d * 10).rounded() / 10
        subDelay = v
        core.async { [weak self] in
            self?.setProp("sub-delay", String(format: "%.2f", v))
        }
        if remember, !channelID.isEmpty {
            SubtitleKit.setDelay(v, for: channelID)
        }
    }

    /// 画面铺法（1.10.67 / 118）：
    /// · `fit` / `cover` —— 内核 1:1 等比出画，缩放和裁切由 PlayerPane 按视频宽高比做；
    /// · `stretch` —— 内核 `keepaspect=no`，把画面铺满整块（非等比，会变形，是用户自己要的选项）。
    func setFitMode(_ m: FitMode) {
        fitMode = m
        pushFit()
    }

    /// 把当前铺法推给内核。
    ///
    /// **每出一代新画面都要再推一次**（见 poll 里 frameReady 那两处）。
    /// 换台时新流的初始化有可能把 `keepaspect` 覆盖掉，一旦被覆盖成 `no`，
    /// 画面就被拉扁 —— 用户说的「播一播就变形」有一路正是这个。
    private func pushFit() {
        guard mpv != nil else { return }
        core.async { [weak self] in
            guard let self else { return }
            // **170：内核这边只做一件事 —— 等比、居中、不裁剪。**
            //
            // 「还原 / 铺满 / 拉伸」三档不再让内核去猜自己拿到的是多宽多窄的画布，
            // 全部交给外层：外层按 `picFrac`（画面在内核画布里的实测矩形）精确缩放平移。
            // 这样内核哪怕把画布算小了、把画面贴到了左边，观感也不会跑偏 ——
            // 以前三档怎么点都是一条黑，根子就是「两边各算一套，谁也没量过另一边」。
            self.setProp("keepaspect", "yes")
            self.setProp("panscan", "0")
            self.setProp("video-unscaled", "no")
            self.setProp("video-align-x", "0")
            self.setProp("video-align-y", "0")
            self.setProp("video-pan-x", "0")
            self.setProp("video-pan-y", "0")
            self.setProp("video-zoom", "0")
        }
    }

    /// 旧接口（双击切铺满）保留：true = 铺满，false = 还原比例
    func setFill(_ on: Bool) {
        setFitMode(on ? .cover : .fit)
    }

    func stop() {
        // 内核停下 = 那条直连上游的 TCP 就没了，账上必须立刻还回去；
        // 不还的话这台源站会被永久当成「有人在播」，探活和清单会一直给它让路。
        releaseDirectHold()
        staleStream = true
        guard mpv != nil else { return }
        core.async { [weak self] in
            guard let self else { return }
            // 异步：停也得立刻回，不能排在某条死源后面
            _ = self.commandAsync(["stop"])
        }
        videoWidth = 0
        videoHeight = 0
    }

    @discardableResult
    func togglePause() -> Bool {
        guard mpv != nil else { return paused }
        let next = !paused
        paused = next
        core.async { [weak self] in
            guard let self, let h = self.mpv else { return }
            var v: Int32 = next ? 1 : 0
            mpv_set_property(h, "pause", MPV_FORMAT_FLAG, &v)
        }
        return next
    }

    /// 拖进度条：绝对定位跳到 seconds。
    /// 磁力片是边下边播，跳到还没下到的位置会先等数据 —— 上层拿 `bufferedTo`
    /// 提前告诉用户「这一下要等」，别以为是卡死了。
    func seek(to seconds: Double) {
        guard mpv != nil else { return }
        let t = max(0, seconds)
        // 先把界面拨过去，别等下一拍轮询（250ms）才动，拖动才有跟手感
        position = t
        core.async { [weak self] in
            guard let self else { return }
            _ = self.commandAsync(["seek", String(format: "%.3f", t), "absolute+exact"])
        }
    }

    func setVolume(_ v: Double) {
        guard mpv != nil else { return }
        let d = max(0, min(100, v))
        core.async { [weak self] in
            guard let self, let h = self.mpv else { return }
            var val = d
            mpv_set_property(h, "volume", MPV_FORMAT_DOUBLE, &val)
        }
    }

    // MARK: 事件

    /// 内核日志噪音表（2026-12-25 加）。
    ///
    /// **为什么必须治**：用户 1.10.23 日志里 Sexy Hot 那条源音频是坏的，
    /// `mp3float: Header missing` + `ad: Error decoding audio` 一次刷了**几千行**；
    /// Blue Hustler 的 HEVC 起播又刷一片 `Could not find ref with POC`；
    /// 台湾成人那批每次起播都刷几十条 `non-existing PPS 0 referenced`。
    /// 这些以前全走**不限流**的 `Diag.shared.add`，900 行缓冲里 95% 是垃圾 ——
    /// 真正的线索（谁先断的、哪个源停更、续接对不对缝）被挤得找不着。
    /// 现在同一类 8 秒最多留一条，噪音让位给判断。
    private static let noiseKeys: [(String, String)] = [
        ("non-existing PPS", "pps"),
        ("non-existing SPS", "sps"),
        ("no frame!", "noframe"),
        ("Header missing", "mp3hdr"),
        ("Error decoding audio", "audecc"),
        ("Could not find ref with POC", "hevcpoch"),
        ("Error constructing the frame RPS", "hevcrps"),
        ("Skipping invalid undecodable NALU", "hevcnalu"),
        ("mmco: unref short failure", "mmco"),
        ("exceeds max", "refframes"),
        ("Disabling http_persistent", "persist"),
        ("Disabling http_multiple", "multi"),
        ("Could not find codec parameters", "codecpar"),
        ("Consider increasing the value for", "probesize"),
        ("Increasing reorder buffer", "reorder"),
        ("Cannot seek in this stream", "cantseek"),
        ("force-seekable", "cantseek"),
        ("Packet corrupt", "pktcorrupt"),
        ("out of order", "dtsorder"),
        ("Immediate exit requested", "immexit"),
    ]

    private func noiseBucket(for s: String) -> String? {
        for (needle, key) in Self.noiseKeys where s.contains(needle) { return key }
        return nil
    }

    private func readEvents() {
        events.async { [weak self] in
            guard let self, let h = self.mpv else { return }
            while let ev = mpv_wait_event(h, 0) {
                if ev.pointee.event_id == MPV_EVENT_NONE { break }
                switch ev.pointee.event_id {
                case MPV_EVENT_VIDEO_RECONFIG:
                    // 内核重建了视频输出。但这不是「这就是新台」的证据 ——
                    // 换台的异步窗口里，正在收尾的旧流也会发这个事件。
                    // 先挂起，交给 poll 用 mpv 报的 path 核对过再认（见 reconfigPending）。
                    DispatchQueue.main.async { self.reconfigPending = true }
                case MPV_EVENT_END_FILE:
                    if let raw = ev.pointee.data {
                        // 刚 loadfile 就到的结束事件必然是上一条流的收尾（异步投递，比 load 还晚）。
                        // 这里不挡的话，新地址会被上一条的结束记成「明确不通」——日志里
                        // 起播后 40 毫秒就判死的那些台全是这么来的。
                        if Date().timeIntervalSince(self.loadAt) < 0.45 { break }
                        let end = raw.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                        if end.error != 0 {
                            let why = mpv_error_string(end.error).map { String(cString: $0) } ?? "未知"
                            // 「Immediate exit requested」是我们自己换源把上一条打断，不是源站死了
                            if why.contains("Immediate exit") || why.contains("exit requested") {
                                self.ended()
                            } else {
                                self.raise(why)
                            }
                        } else {
                            // 正常 EOF：可能是换源收尾，也可能是这条真播不下去，交给 ended() 分辨
                            self.ended()
                        }
                    }
                case MPV_EVENT_LOG_MESSAGE:
                    if let raw = ev.pointee.data {
                        let m = raw.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                        var line = ""
                        if let p = m.prefix { line += String(cString: p) + ": " }
                        if let t = m.text { line += String(cString: t) }
                        let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !s.isEmpty {
                            // 清单过期 / 跳片：这条源给不出连续窗口（实测 CCTV-1 那条只有 3 片），
                            // 内核自己跳过旧片后音轨时间戳会跳，接着就是重置和音画不同步。
                            if s.contains("expired from playlists")
                                || (s.contains("skipping") && s.contains("segments ahead"))
                                || s.contains("Reset playback due to audio timestamp reset") {
                                self.noteStalePlaylist()
                            }
                            // 音轨时间戳被硬接（跳片的下游后果）→ 准备重新对齐，见 avJumpHits。
                            //
                            // 分清两类，否则永远修不到点子上：
                            // · hard：时间戳真的跳了（`Invalid audio PTS` / `audio timestamp reset`）。
                            //   用户日志里只出现 1 次 —— 单靠它计数永远到不了阈值。
                            // · 症状：`Audio/Video desynchronisation detected` 之后每 2~3 秒刷一条，
                            //   这才是「已经错位、正在持续错」的直接证据。
                            // 只有「近期发生过 hard 跳变 + 随后持续失步」才动手重开，
                            // 免得把单纯的卡顿（CPU 慢也会报失步）也当成时间轴错乱。
                            // **回退一片 ≠ 音画错位（217，真机日志根因）**
                            //
                            // 2026-12-31 13:10~13:12 的日志里这一串是每 30 秒刷一遍的：
                            // ```
                            // cplayer: Invalid video timestamp: 29.966667 -> 25.000000
                            // ad:       Invalid audio PTS:       30.006979 -> 25.014689
                            // cplayer:  Reset playback due to audio timestamp reset.
                            // ```
                            // 退的永远是 4.97 秒 = 正好一片。这不是源的错，也不是解码的错，
                            // 是 HLS 直播的固定代价：**重连之后从当前片的开头重新起播**。
                            // 而且内核已经自己接住了（Reset playback），画面照常往前走。
                            //
                            // 以前这里一律算 hard jump，攒 3 次就「整台重开重新对齐」，
                            // 重开又退一片、又攒 3 次 …… 一轮 30 秒，永远出不来。
                            // 用户看到的就是「播十几秒顿一下，画面跳回去 / 黑屏重连」。
                            //
                            // 现在分开判：退 ≤ 一片半（15 秒）= 重连回退，只记数；
                            // 时间戳**往前跳**（跳片，真错位）或退得离谱，才走真处理。
                            if let rew = Self.timestampRewind(s) {
                                // **179 真机：往前跳也算硬错位 → 整台重开（这条修掉）。**
                                //
                                // 日志里反复出现的是这一对：
                                //   Invalid video timestamp: 10.966667 -> 10.000000   (rew = +0.97 回退)
                                //   Invalid audio PTS:       11.016911 -> 12.015367   (rew = -1.00 往前)
                                // 第一条走 noteRewind（对），第二条掉进 else 被当成 hard jump（错）。
                                // 音频比视频晚到、重连后第一帧音频超前 1 秒，是 HLS 拼接的常态，
                                // 不是错位。攒够 3 次就「音画时间轴已错位，整台重开」——
                                // 用户看到的就是播几秒黑一下、从头开始。
                                //
                                // 判据改成看**跳变幅度**：一片以内（±15 秒）都只记数，
                                // 只有真的跳掉一片以上（跳片/时间轴乱）才走硬处理。
                                if abs(rew) <= 15 {
                                    DispatchQueue.main.async { self.noteRewind(abs(rew)) }
                                } else {
                                    DispatchQueue.main.async { self.noteAvJump(hard: true) }
                                }
                            } else if s.contains("Reset playback due to audio timestamp reset") {
                                // 内核自己做的恢复动作，是「已经在自愈」的证据，不是错位的证据
                                DispatchQueue.main.async { self.noteRewind(0) }
                            } else if s.contains("Invalid audio PTS")
                                        || s.contains("Invalid video timestamp") {
                                DispatchQueue.main.async { self.noteAvJump(hard: true) }
                            } else if s.contains("Audio/Video desynchronisation") {
                                DispatchQueue.main.async { self.noteAvJump(hard: false) }
                            }
                            // 「Will reconnect at 78 in 0 second(s)」这类一秒能刷几十条，
                            // 会把有用日志全挤出缓冲、自检页还一直重绘
                            // 硬解被坏 GOP 撞崩：restream 拼出来的流参考帧序号越界，
                            // VideoToolbox 解不了就整帧放弃，紧接着就是时间戳倒退
                            // → 音画错位 → 整台重开。这几条一定要在这里认出，
                            // 好走「降软解重载」那条便宜的路（见 noteHardwareFail）。
                            if s.contains("hardware accelerator failed")
                                || s.contains("Failed setup for format videotoolbox")
                                || s.contains("hwaccel initialisation returned error")
                                || s.contains("Error while decoding frame (hardware decoding)")
                                // 217：VideoToolbox 会话被打坏之后每帧都报这句
                                // （真机 13:12:38 `h264: Failed to decode frame (invalid session, -12903)`），
                                // 以前不认识它，于是硬解一直在废会话上空转，画面全黑声音照走。
                                || s.contains("decode frame (invalid session")
                                || s.contains("Cannot use hardware decoding") {
                                DispatchQueue.main.async { self.noteHardwareFail(true) }
                            } else if s.contains("output image buffer is null")
                                        || s.contains("vt decoder cb") {
                                DispatchQueue.main.async { self.noteHardwareFail(false) }
                            }
                            // **216：渲染后端掉线**（真机 2026-12-31 13:12 日志抓到的那条）。
                            // `VK_ERROR_DEVICE_LOST` 之后每一帧都 `Failed presenting frame`，
                            // 内核还在往前走、声音照放，但**画面永久定住**，换源/重连/等缓冲都没用。
                            // 只有把整个播放内核重建（重新建 Vulkan 实例）才能救回来。
                            if s.contains("VK_ERROR_DEVICE_LOST")
                                || s.contains("Failed presenting frame")
                                || s.contains("Failed acquiring swapchain image")
                                || s.contains("Failed holding swapchain image") {
                                DispatchQueue.main.async { self.noteVOLost() }
                            }
                            // 花屏计数：只算解码层的坏帧，别把网络重连也算进去
                            if s.contains("corrupt") || s.contains("decode_slice_header")
                                || s.contains("error while decoding") || s.contains("concealing")
                                || s.contains("Invalid data found") {
                                self.decodeErr += 1
                                let now = Date()
                                self.errLock.lock()
                                self.decodeErrAt.append(now)
                                // 只留最近 60 秒：判定窗口最长 20 秒，留三倍余量就够。
                                // 不清的话一场两小时的直播能攒上万条。
                                if self.decodeErrAt.count > 240 {
                                    self.decodeErrAt.removeFirst(self.decodeErrAt.count - 120)
                                }
                                self.errLock.unlock()
                            }
                            if s.contains("Will reconnect") || s.contains("reconnect") {
                                // 真流断一下重连是正常的（出过画面就不算死）；
                                // 一直重连又一直没画面 = 源回的是几十字节的空壳，换下一条。
                                self.reconnectSeq += 1
                                if self.reconnectSeq >= 4 && self.videoWidth == 0 {
                                    self.raise("源一直回空数据（反复重连）")
                                }
                                Diag.shared.addThrottled("内核 " + s, key: "reconnect", seconds: 3)
                            } else if let bucket = self.noiseBucket(for: s) {
                                // 同一类噪音 8 秒最多一条，别把 900 行缓冲冲干净（见 noiseKeys）
                                Diag.shared.addThrottled("内核 " + s, key: "noise.\(bucket)", seconds: 8)
                            } else {
                                Diag.shared.add("内核 " + s)
                            }
                        }
                    }
                default:
                    break
                }
            }
        }
    }

    /// 正常 EOF（`end.error == 0`）走这里，不再一律记成「这条死了」。
    ///
    /// 两种完全不同的情况以前被混成一个「明确不通」：
    /// · **换源收尾**：`loadfile replace` 会让上一条流先报结束，事件是异步投递的，
    ///   到这一步 uiURL 已经换成新地址了 —— 于是把上一条的结束记到**新地址**头上，
    ///   刚预热命中、明明能播的地址被判死 25 分钟（日志里 40 毫秒就「明确不通」全是这个）。
    /// · **真播不下去**：HLS 播完一小段就结束，或源回了 78 字节的垃圾页（内核反复「Will reconnect」）。
    ///   这种会在 2.5 秒里连报几次，且一直没画面 —— 那才算死。
    private func ended() {
        let now = Date()
        // 刚 load 完这 0.45 秒内的结束事件，只能是上一条的收尾
        if now.timeIntervalSince(loadAt) < 0.45 { return }
        // 已经换台了：这条收尾事件属于上一台，收掉就完事 —— 不许再「原地续播」把它救回来
        if staleStream {
            Diag.shared.addThrottled("旧台流已结束（已换台，不再续播）· \(uiURL)", key: "eof.stale", seconds: 3)
            return
        }

        if now.timeIntervalSince(lastEnd) > 2.5, videoWidth > 0 { endedSeq = 0 }
        lastEnd = now
        endedSeq += 1

        if endedSeq >= 3 && videoWidth == 0 {
            raise("反复结束、一直没画面")
            return
        }
        // **172：m3u8 的 EOF 不是「这段流给完了」，不要拿它去打断内核。**
        //
        // 真机日志（kstv 那批 · XY Max HD）：
        //   17:31:26.359  起播 .../47219.m3u8
        //   17:31:27.486  流给完了，原地续播（第 1 次） · .../47219.m3u8   ← 起播 1.1 秒
        //   17:31:32.490  列表已补全绝对地址 · 385 字节                    ← 中继这时才拿到清单
        //   17:31:33.757  第 1 条没出画面（超时）
        // 清单读到底只代表「这一份 m3u8 解析完了」，直播清单内核自己会反复重读。
        // 我们在这时候 loadfile replace 一次，等于把它刚建好的连接打断、从头再来一遍，
        // 首帧预算全被这一下白烧。出过画面的 HLS 照旧走续播（辽宁那种一段一段给的真流就是靠它）。
        if videoWidth == 0, Self.isHLSPlaylist(uiURL) {
            Diag.shared.addThrottled("清单读到底（HLS 由内核自己重读，不打断）· \(uiURL)",
                                     key: "eof.hls", seconds: 5)
            return
        }
        // 出过画面还 EOF：这是「这一段给完了」，不是死源 —— 同一地址立刻续上，
        // 不换台、不退回窗口起点。上限 40 次（约半小时），防止真死源无限自播。
        //
        // **217：没出画面也要续。** 真机日志 13:09:56 辽宁都市（组播源给一段就断）：
        // ```
        // 13:09:56.450  流已结束（等重连） · http://fb4wd00001.f3322.net:1111/rtp/…
        // 13:09:56.658  辽宁都市：出画面 ✔（第 1/7 条）
        // ```
        // 画面其实 200 毫秒后就出来了，可这一步先跑、hadPicture 还是 false →
        // 只记一句「等重连」就再没有下文（流断了不会再来第二次 EOF 事件）。
        // 用户看到的就是「点开能看见画面，然后就定格了」。
        // 现在不看有没有画面，都走原地续播；真死源由上面 endedSeq>=3 判死换走。
        if now.timeIntervalSince(lastEOFReload) > 1.0, eofReloads < 40 {
            lastEOFReload = now
            eofReloads += 1
            loadAt = now
            lastProgress = now
            lastPos = -1
            let real = PlaylistRelay.shared.wrap(uiURL)
            core.async { [weak self] in
                guard let self, self.mpv != nil else { return }
                _ = self.commandAsync(["loadfile", real, "replace"])
                _ = self.commandAsync(["set", "pause", "no"])
            }
            Diag.shared.addThrottled("流给完了，原地续播（第 \(eofReloads) 次） · \(uiURL)",
                                     key: "eofreload", seconds: 3)
            return
        }
        Diag.shared.addThrottled("流已结束（等重连） · \(uiURL)", key: "eof", seconds: 1.5)
    }

    // MARK: 连接账 / 解码降级

    /// 这台源站以前把 VideoToolbox 撞崩过 → 直接软解，别再崩一次。
    private func softOnlySource(_ url: String) -> Bool {
        guard let h = URL(string: url)?.host?.lowercased(), !h.isEmpty else { return false }
        hwLock.lock(); defer { hwLock.unlock() }
        return hwFallback.contains(h)
    }

    private func markSoftOnly(_ url: String) {
        guard let h = URL(string: url)?.host?.lowercased(), !h.isEmpty else { return }
        hwLock.lock(); hwFallback.insert(h); hwLock.unlock()
    }

    /// **内核自己去连上游时，账上必须如实占一条。**
    ///
    /// 1.10.23 那本全局连接账（`Net.HostConn`）只记了中继开的连接，漏了内核直连的那批
    /// （`.ts` / `.flv` 面板直链）。后果是账上看空着，探活与清单刷新以为没人用、照打；
    /// 而面板 `max_connections=1`，一打就 403 —— 用户看到的「探 N 条 → 0 条有数据」
    /// 「切台第一条不通」有一半是这么来的。
    ///
    /// 走中继的地址不记：内核连的是本机 127.0.0.1，上游那条在中继手里，那边自己记。
    /// 同一台机器换台不重复记（内核只有一条 TCP，关旧的换新的）。
    private func noteDirectPlayback(_ url: String) {
        guard !PlaylistRelay.shared.routesThroughRelay(url) else {
            releaseDirectHold()
            return
        }
        let key = Net.hostKey(url)
        if directHoldKey == key {
            // 同一条地址换源/重载：名额还是那一个，只续租约，不重复 +1
            Net.HostConn.shared.touchLive(key)
            lastDirectTouch = Date()
            return
        }
        releaseDirectHold()
        Net.HostConn.shared.holdLive(key)
        directHoldKey = key
        lastDirectTouch = Date()
        Diag.shared.addThrottled("内核直连上游，连接账 +1（探活/清单会让路）· \(key)",
                                 key: "directhold", seconds: 1.5)
    }

    private func releaseDirectHold() {
        guard let k = directHoldKey else { return }
        Net.HostConn.shared.release(k)
        directHoldKey = nil
    }

    /// 硬解被这台源撞崩了。
    ///
    /// 真机日志（1.10.21 / 1.10.22 两批源同一症状）：
    /// ```
    /// ffmpeg/video: h264: vt decoder cb: output image buffer is null: -12909, reconfig 1
    /// ffmpeg/video: h264: hardware accelerator failed to decode picture
    /// vd: Error while decoding frame (hardware decoding)!
    /// cplayer: Invalid video timestamp: 50.917933 -> 50.052089
    /// → 音画错位 → 整台重开
    /// ```
    /// 以前只能整台重开：重新探活、重新起播、候选顺序重排，代价是整个区都慢下来，
    /// 而且换到同一台机器上的下一个台还会再崩一次。
    ///
    /// 真正需要的只是把解码器从 VideoToolbox 换成软解 —— 坏 GOP 在软解上丢掉接着解，
    /// 画面很快自己回来。iPad 软解 1080p 毫无压力，代价只是耗电。
    /// 所以这里**只重载同一条地址**，不换源、不重新探活、不动候选顺序；
    /// 顺便把这台源站记下来，同机器上的台直接软解起播。
    private func noteHardwareFail(_ severe: Bool) {
        guard hadPicture, mpv != nil, !hwDowngraded else { return }
        lastHwFailAt = Date()
        hwFailHits += 1
        // 轻症（偶发丢一帧）先忍一次；重症（初始化失败 / 解码器直接报错）一次就降
        if !severe, hwFailHits < 2 { return }
        hwDowngraded = true
        hwActive = false
        hwFailHits = 0
        markSoftOnly(uiURL)
        // 换解码器要重载，但这不是「断流」：把判死计时和音画重开预算都重置，
        // 免得刚降级就被上一轮的计时器打断，又去走整台重开那条更贵的路。
        avJumpHits = 0
        loadAt = Date()
        lastProgress = Date()
        lastPos = -1
        softReconnects = min(softReconnects, 5)
        let real = PlaylistRelay.shared.wrap(uiURL)
        core.async { [weak self] in
            guard let self, self.mpv != nil else { return }
            self.setProp("hwdec", "no")
            _ = self.commandAsync(["loadfile", real, "replace"])
            _ = self.commandAsync(["set", "pause", "no"])
        }
        Diag.shared.add("硬解被这台源的坏 GOP 撞崩了，改软解重载（不整台重开）· \(uiURL)")
    }

    /// 渲染后端掉线（216）
    ///
    /// 真机日志（2026-12-31 13:12 东森综合台）抓到的原样：
    /// ```
    /// h264: hardware accelerator failed to decode picture
    /// vo/gpu-next/libplacebo: vkQueueSubmit2: VK_ERROR_DEVICE_LOST
    /// vo/gpu-next/libplacebo: Failed acquiring swapchain image: VK_ERROR_DEVICE_LOST
    /// vo/gpu-next: Failed presenting frame!
    /// ```
    /// 这是整条产品线里最像「卡死」的一种故障：**内核还在解、声音还在走、画面永久定住**，
    /// 而且它不挑源、不挑区 —— MoltenVK 这个实例一旦掉了，后面每一帧都提交失败。
    /// 换源、重连、加大缓冲都治不了，唯一有效的动作是**把播放内核整个重建**。
    /// 以前这一条完全没接：日志里刷满 `Failed presenting frame` 也没人管，用户只能杀进程重开。
    private var voLostAt = Date.distantPast
    private var voRestarts = 0
    private var restartingVO = false

    private func noteVOLost() {
        guard mpv != nil, !restartingVO else { return }
        // 设备一掉，日志会一秒刷几十条失败；重建过 8 秒内不再重复触发
        guard Date().timeIntervalSince(voLostAt) > 8 else { return }
        voLostAt = Date()
        voRestarts += 1
        // 连续重建三次还是掉：这台机器的 GPU 就是被这条流（编码/分辨率）打崩的，
        // 再怎么重建也撑不住 —— 交给外层换下一条源，别让用户在原地反复黑屏。
        if voRestarts > 3 {
            Diag.shared.add("渲染后端连续掉线 \(voRestarts) 次 → 换下一条源 · \(uiURL)")
            badQuality = true
            return
        }
        Diag.shared.add("渲染后端掉线（VK_ERROR_DEVICE_LOST）· 画面定住但声音还在走 → 重建播放内核（第 \(voRestarts) 次）")
        recoverRenderer()
    }

    /// 把 mpv 实例整个重建，然后用同一个地址接着播
    private func recoverRenderer() {
        guard !restartingVO, let old = mpv else { return }
        restartingVO = true
        let keepURL = uiURL
        let keepID = channelID
        // 先把引用摘掉：poll() 下一拍就 guard 不过，不会有新命令进内核
        mpv = nil
        tick?.invalidate()
        frameReady = false
        hadPicture = false
        ready = false
        core.async { [weak self] in
            // 销毁放后台队列：设备丢失时这一步可能卡住几秒，绝不能占着主线程
            mpv_terminate_destroy(old)
            DispatchQueue.main.async {
                guard let self else { return }
                self.mpv = nil
                self.starting = false
                self.pendingURL = keepURL.isEmpty ? nil : keepURL
                self.channelID = keepID
                self.restartingVO = false
                self.beginSetup()
            }
        }
    }

    /// 清单过期 / 跳片 / 音频时间戳被重置时调这里。
    ///
    /// **这里以前会 `loadfile replace` 重载同一条源 —— 那正是「播十秒重播一遍」的制造者**
    /// （2026-12-21 实测改掉）。重载会回到 `live_start_index` 指定的窗口位置，
    /// 也就是把刚才播过的那段重新播一遍，于是「跳片 → 重载 → 重播 → 再跳」无限循环。
    ///
    /// 真正的根子在源站只给 2~4 片的短清单（实测 CCTV-14 那条 188 字节 / 3 片 / 15 秒），
    /// 已经交给 `PlaylistRelay` 的滚动窗口从根上解决：中继把见过的片累加成 12 片连续窗口、
    /// 序号自己发，内核不会再 `expired from playlists`。
    ///
    /// 所以这里只做记录，不再动播放位置。真丢了几秒就让内核自己追 —— 丢几秒远好过重播。
    private func noteStalePlaylist() {
        let now = Date()
        if now.timeIntervalSince(lastStaleAt) > 20 { staleListHits = 0 }
        lastStaleAt = now
        staleListHits += 1
        guard staleListHits >= 4 else { return }
        staleListHits = 0
        Diag.shared.addThrottled("清单持续过期（源给不出连续窗口）· \(uiURL)",
                                 key: "stale4", seconds: 20)
    }

    /// 从内核日志里取「时间戳退了多少秒」。
    ///
    /// `cplayer: Invalid video timestamp: 29.966667 -> 25.000000` → 4.97
    /// `ad: Invalid audio PTS: 30.006979 -> 25.014689`          → 4.99
    /// 不是这两类 → nil。
    /// 返回值 ≤ 0 表示**往前跳**（跳掉了一片，那才是真错位）。
    private static func timestampRewind(_ s: String) -> Double? {
        for k in ["Invalid video timestamp: ", "Invalid audio PTS: "] {
            guard let r = s.range(of: k) else { continue }
            let rest = String(s[r.upperBound...])
            let parts = rest.components(separatedBy: "->")
            guard parts.count >= 2 else { return nil }
            guard let a = Double(parts[0].trimmingCharacters(in: .whitespaces)),
                  let b = Double(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }
            return a - b
        }
        return nil
    }

    /// 重连回退计数（217）
    ///
    /// 退一片本身不用管 —— 内核自己接住了，画面照走。但它是「这条链路在反复断」的可靠信号：
    /// 一分钟里退 5 次，说明这个出口/这条源撑不住，与其让用户看着画面反复跳回去，
    /// 不如换下一条源（有下一条就切，没有就留着播，不按黑屏）。
    private var avRewinds: [Date] = []
    private var lastAvRewindAt = Date.distantPast

    private func noteRewind(_ secs: Double) {
        let now = Date()
        // `Invalid video timestamp` 与 `Invalid audio PTS` 是同一次回退的两条日志，2 秒内只算一次
        if now.timeIntervalSince(lastAvRewindAt) < 2 { return }
        lastAvRewindAt = now
        avRewinds = avRewinds.filter { now.timeIntervalSince($0) < 60 }
        avRewinds.append(now)
        let n = avRewinds.count
        // **1.10.137 / 230（本轮真机日志）：裸流的「回退」跟 HLS 不是一回事。**
        //
        // 日志里这条螺旋：
        // ```
        // 重连回退 0.2 秒（HLS 从当前片头重起…）· 一分钟内第 1 次
        // ...
        // 一分钟内重连回退 5 次（这条源一直在断）→ 换下一条
        // ```
        // 可这条地址是 `/rtp/232.0.0.154:1234`，裸 TS，**没有片**，谈不上「从片头重起」。
        // 它退的真正原因是组播代理把连接掐了、续接处要重新对齐时间轴。
        // 判成「源坏」代价特别大：辽宁这 8 台现在只有这一条活路，
        // 换出去的 bfgd 那条分片是 502 死的 —— 等于把用户从「有点花」推到「全黑」。
        // 所以裸流把阈值抬到 60 秒 12 次（真撑不住了才换），文案也按真实原因写。
        let isRawNow = Net.isRaw(uiURL)
        let limit = isRawNow ? 12 : 5
        Diag.shared.addThrottled("重连回退 \(String(format: "%.1f", max(0, secs))) 秒（\(isRawNow ? "裸流上游断开、续接处重新对齐" : "HLS 从当前片头重起")，内核已自行接住）· 一分钟内第 \(n) 次",
                                 key: "rewind", seconds: 6)
        guard n >= limit, hadPicture else { return }
        avRewinds = []
        Diag.shared.add("一分钟内重连回退 \(n) 次（这条源一直在断）→ 换下一条 · \(uiURL)")
        badQuality = true
    }

    /// 音轨/视频时间戳被硬接上时调这里 —— 这是「音画不同步」的唯一入口，见 `avJumpHits`。
    ///
    /// 内核自己的处理是 `Reset playback due to audio timestamp reset`：把新到的片子直接
    /// 接在旧时间轴后面。跳掉一片（4.968 秒）之后这么接，音轨就永久落后那 5 秒，
    /// 之后每一帧都是 `Audio/Video desynchronisation`，画面还会因为参考帧缺失而花屏。
    /// 只靠内核自愈只会反复重置，永远回不到对齐状态。
    ///
    /// 判据取「30 秒内连跳 3 次」：偶发一次（源抖一下）内核自己扛得住，不动它，
    /// 免得为了一个小抖动整台重开、画面闪一下。
    private func noteAvJump(hard: Bool) {
        let now = Date()
        if hard {
            // 记下「真跳过时间戳」的时刻；60 秒内出现的失步才能算到它头上
            lastHardJumpAt = now
        } else {
            // 纯失步消息：只有最近 60 秒真的跳变过才计分，否则是卡顿/CPU 慢，不动
            guard now.timeIntervalSince(lastHardJumpAt) < 60 else { return }
        }
        if now.timeIntervalSince(lastAvJumpAt) > 30 { avJumpHits = 0 }
        lastAvJumpAt = now
        avJumpHits += 1
        guard avJumpHits >= 3 else { return }
        avJumpHits = 0
        // 刚报过硬解失败 → 这条链是「坏 GOP 撞崩 VideoToolbox → 时间戳倒退」，
        // 先降软解（只换解码器、同一条地址重载），比整台重开便宜得多。
        // 降过一次还错位，那就是源本身时间轴乱，才走下面重开/换源那条路。
        if !hwDowngraded, hwActive, now.timeIntervalSince(lastHwFailAt) < 12 {
            noteHardwareFail(true)
            return
        }
        // 已经重新对齐过两次还错位，说明是这条源本身的时间轴就乱，别无限重开
        guard hadPicture, avRealigns < 2 else {
            // 重开两次还是错位：这条源的时间轴本身就是乱的，再重开只会再错一次。
            // 以前这里只记一行日志就停在那儿 —— 用户看到的是「画面和声音一直对不上」。
            // 现在标 badQuality 交给外层换下一条（有下一条就切，没有就留着播，不按黑屏）。
            Diag.shared.add("音画时间轴持续错位（已重开 \(avRealigns) 次），换下一条 · \(uiURL)")
            badQuality = true
            return
        }
        avRealigns += 1
        loadAt = now
        lastProgress = now
        lastPos = -1
        eofReloads = min(eofReloads, 39)
        let real = PlaylistRelay.shared.wrap(uiURL)
        core.async { [weak self] in
            guard let self, self.mpv != nil else { return }
            _ = self.commandAsync(["loadfile", real, "replace"])
            _ = self.commandAsync(["set", "pause", "no"])
        }
        Diag.shared.addThrottled("音画时间轴已错位，整台重开重新对齐（第 \(avRealigns) 次）· \(uiURL)",
                                 key: "avrealign", seconds: 10)
    }

    private func raise(_ why: String) {        failSeq += 1
        let u = uiURL

        // 已经出过画面 = 这台是能播的，这一下只是源断了一口气。
        //
        // 以前不管出没出过画，一有错就 failed 置上、尺寸清零 → 界面回到黑屏加载态 →
        // 外层判「断流、这条不通」→ 整台重新起播（日志里每隔三秒一条「N 条候选线路」）——
        // 用户看到的就是画面一直在闪。现在改成：不清状态、不换台，原地把同一条流重新接上。
        if hadPicture {
            let now = Date()
            // **缓冲中绝不重连。**
            // 内核 paused-for-cache 说明它只是在等下一片数据，重连不但会把已经下好的缓存扔掉，
            // 还会让 ffmpeg 从清单起点重新起播 —— 正好退回十几秒前，把刚看过的画面再播一遍。
            // 用户看到的就是「播十秒卡一下、反复同一段」。
            if buffering {
                Diag.shared.addThrottled("缓冲中（等数据），不重连 · \(u)", key: "softbuf", seconds: 5)
                return
            }
            // 重连间隔给到 6 秒：`loadfile replace` 会让内核从清单尾部重新起播，
            // 3 秒一次的话，源抖两下就变成「重载 → 回退 → 再重载」的循环，
            // 看着就是画面每隔几秒跳回同一段。慢一点，让内核自己的 reconnect 先试。
            if now.timeIntervalSince(lastSoftAt) > 6.0, softReconnects < 6 {
                lastSoftAt = now
                softReconnects += 1
                // 重连之后给新一轮判死预算，否则刚连上就被上一轮的计时器判死
                lastProgress = now
                Diag.shared.addThrottled("断了一下，原地重连（第 \(softReconnects) 次）· \(u)",
                                         key: "softdrop", seconds: 3)
                core.async { [weak self] in
                    guard let self, self.mpv != nil else { return }
                    _ = self.commandAsync(["loadfile", self.uiURL, "replace"])
                }
                return
            }
            if softReconnects < 6 {
                Diag.shared.addThrottled("断了一下，内核重连中 · \(u)", key: "softdrop2", seconds: 3)
                return
            }
            // 连着断六次，确实是这条源不行了，交给外层换源
            Diag.shared.add("这条源反复断流（6 次），换下一条 · \(u)")
        } else {
            Diag.shared.add("报错 \(why) · \(u)")
        }

        DispatchQueue.main.async {
            if self.failed.isEmpty { self.failed = why }
            self.videoWidth = 0
            self.videoHeight = 0
        }
    }

    /// 量一次「源画面自带的黑边」并裁掉。
    ///
    /// 实测证据（本机拉真实流抽帧）：辽宁影视剧 1920×1080 的画面里，
    /// 左右各有 16.8% 是纯黑 —— 那是 4:3 的原始信号装在 16:9 画布里。
    /// 自动裁边：**已停用**。
    ///
    /// 原来出画 2.5 秒后挂一次 cropdetect，判出「黑边」就设 video-crop 把边框裁掉。
    /// 实测这条在直播流上就是灾难：
    /// ① 广告/电视剧/夜景大量区域本来就暗（limit=24 判成黑），判出来的框会把画面顶部或两侧整段切掉 ——
    ///    用户看到的是「画面被放大了一截、人只剩半截」；
    /// ② 生效时机在开播 5 秒后，画面会毫无预兆地跳一下，看着像卡了/闪了；
    /// ③ 每台只测一次、测完就定死，切场景（亮场→暗场）后那个框就彻底错了。
    /// 直播画面里真正需要裁的源极少，裁错的代价却是整幅画面废掉 —— 这笔买卖不划算，一律不裁。
    private func autoCropOnce() {
        // 故意留空：保留函数名，避免别处引用编译不过；逻辑已移除。
    }

    private func getString(_ h: OpaquePointer, _ name: String) -> String? {
        var p: UnsafeMutablePointer<CChar>? = nil
        let rc = mpv_get_property(h, name, MPV_FORMAT_STRING, &p)
        guard rc >= 0, let c = p else { return nil }
        defer { mpv_free(UnsafeMutableRawPointer(c)) }
        return String(cString: c)
    }

    private func getDouble(_ h: OpaquePointer, _ name: String) -> Double {
        var d: Double = 0
        mpv_get_property(h, name, MPV_FORMAT_DOUBLE, &d)
        return d
    }

    /// **172：按属性自己的格式读数字。**
    ///
    /// 171 的坑：`osd-dimensions/w|h|x0|y0|x1|y1` 在 mpv 里是**整数像素**（MPV_FORMAT_INT64），
    /// 拿 MPV_FORMAT_DOUBLE 去读一律返回格式错误，六个值全读成 0 →
    /// `ow > 2` 不成立 → `picFrac` 永远是零 → 自检页写「画面 还没量到 · 画布比 0.000」，
    /// `ZKStageView` 第一行就 return → 铺满/拉伸/还原三档点了只改标志位，画面根本不动。
    /// 真机日志（171）：
    ///   17:23:18.927  画面自检 播放区 1366×1024 视频 1920×1080 · 画面 还没量到 · 铺满 · 画布比 0.000
    ///   17:23:34.333  画面自检 ...              · 画面 还没量到 · 还原比例 · 画布比 0.000
    /// 现在先按 DOUBLE 读，失败再按 INT64 读，两种格式谁在上都能取到。
    private func getNum(_ h: OpaquePointer, _ name: String) -> Double {
        var d: Double = 0
        if mpv_get_property(h, name, MPV_FORMAT_DOUBLE, &d) >= 0 { return d }
        var i: Int64 = 0
        if mpv_get_property(h, name, MPV_FORMAT_INT64, &i) >= 0 { return Double(i) }
        return 0
    }

    // MARK: mpv 底层

    /// 运行时改属性（mpv_set_option_* 只能在 initialize 之前用）。
    /// hwdec / demuxer-lavf-format 都是可写属性，改了对下一次 loadfile 生效。
    private func setProp(_ name: String, _ value: String) {
        guard let h = mpv else { return }
        _ = mpv_set_property_string(h, name, value)
    }

    /// 只对「下一次装载」生效的选项（必须在 loadfile 之前设）。
    /// 请求头这种每部片都不一样的，不能靠初始化时那一份。
    private func setFileOption(_ name: String, _ value: String) {
        guard let h = mpv else { return }
        _ = mpv_set_option_string(h, name, value)
    }

    @discardableResult
    private func command(_ args: [String]) -> Int32 {
        guard let h = mpv else { return -1 }
        var list: [String?] = args
        list.append(nil)
        var cArgs: [UnsafePointer<CChar>?] = list.map { item in
            guard let s = item, let dup = strdup(s) else { return nil }
            return UnsafePointer(dup)
        }
        defer {
            for p in cArgs {
                if let p { free(UnsafeMutablePointer(mutating: p)) }
            }
        }
        var ptr = cArgs
        return mpv_command(h, &ptr)
    }

    /// 不阻塞的 mpv_command：**这条是「开了一个死台，后面整片全黑」的根**。
    ///
    /// 同步 `mpv_command("loadfile")` 要等这条流真的打开（网络不通就干等 network-timeout，
    /// 实测 10 秒以上）才返回；命令全排在一条串行队列上，于是一条死源把后面所有
    /// loadfile / stop 都堵死在队列里。用户换台、换源、点下一台，全都排在那条死源后面，
    /// 表现就是「点哪台都没反应、整片全黑」，只能杀掉 App 重开。
    /// 异步版只把命令塞进内核队列立刻返回，队列永远不会被某条流拖住。
    @discardableResult
    private func commandAsync(_ args: [String]) -> Int32 {
        guard let h = mpv else { return -1 }
        var list: [String?] = args
        list.append(nil)
        var cArgs: [UnsafePointer<CChar>?] = list.map { item in
            guard let s = item, let dup = strdup(s) else { return nil }
            return UnsafePointer(dup)
        }
        defer {
            for p in cArgs {
                if let p { free(UnsafeMutablePointer(mutating: p)) }
            }
        }
        var ptr = cArgs
        return mpv_command_async(h, 0, &ptr)
    }

    /// 这个地址是不是 HLS 清单。中继只换 host，路径和扩展名照旧。
    static func isHLSPlaylist(_ url: String) -> Bool {
        url.lowercased().contains(".m3u8")
    }

    private func getInt(_ h: OpaquePointer, _ name: String) -> Int64 {
        var data: Int64 = 0
        mpv_get_property(h, name, MPV_FORMAT_INT64, &data)
        return data
    }
}

// MARK: - SwiftUI 承载

struct MPVSurface: UIViewRepresentable {
    let engine: MPVEngine
    var mode: FitMode = .fit

    func makeUIView(context: Context) -> ZKStageView {
        let v = ZKStageView(frame: .zero)
        v.onSized = { [weak engine = self.engine] size in engine?.surfaceSized(size) }
        v.onApplied = { [weak engine = self.engine] rect, by in
            engine?.picApplied = rect
            engine?.picAppliedBy = by
        }
        engine.attach(v.metal)
        v.mode = mode
        v.frac = engine.picFrac
        v.canvasAspect = CGFloat(engine.canvasAspect)
        v.videoAspect = CGFloat(engine.displayAspect)
        return v
    }

    func updateUIView(_ uiView: ZKStageView, context: Context) {
        uiView.mode = mode
        uiView.canvasAspect = CGFloat(engine.canvasAspect)
        uiView.frac = engine.picFrac
        uiView.videoAspect = CGFloat(engine.displayAspect)
    }
}

/// **170：画面承载层 + 精确映射。**
///
/// 以前的做法是「外层把画面层摆成一个大矩形（铺满时故意比屏幕大）+ 内核自己缩」，
/// 两边各算一套。只要有一边算得跟另一边不一样 —— 带像素比的片、内核报的中途尺寸、
/// 内核画布比渲染面小一点点 —— 屏幕上就留一条纯黑，而且三档怎么点都不动，
/// 因为外层改的是"框"，画面在里面根本没跟着变。
///
/// 现在只做一件事：**量出画面在渲染面里到底占了哪一块**（内核的 `osd-dimensions`），
/// 再用 CoreAnimation 把这个矩形精确缩放到「还原 / 铺满 / 拉伸」要求的位置。
/// 内核算得准不准都不影响最终观感 —— 显示比例这件事从此只有一个执行者。
final class ZKStageView: UIView {
    let host = MPVHostView(frame: .zero)
    var metal: CAMetalLayer { host.metal }

    var onSized: ((CGSize) -> Void)? {
        get { host.onSized }
        set { host.onSized = newValue }
    }

    /// 当前铺法
    var mode: FitMode = .fit { didSet { if mode != oldValue { setNeedsLayout() } } }
    /// 画面在内核画布里的归一化矩形（0~1）。零 = 还没量到。
    var frac: CGRect = .zero { didSet { if frac != oldValue { setNeedsLayout() } } }
    /// 内核画布宽高比（0 = 还没量到）
    var canvasAspect: CGFloat = 0 { didSet { if canvasAspect != oldValue { setNeedsLayout() } } }
    /// **172：这块画面该显示成多宽**（内核报的显示比例）。量不到矩形时靠它用几何推算。
    var videoAspect: CGFloat = 0 { didSet { if videoAspect != oldValue { setNeedsLayout() } } }
    /// 布局后回写「真正生效的矩形 + 它是量出来的还是算出来的」，自检页靠它给真机定案。
    var onApplied: ((CGRect, String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError("不支持") }

    /// 内核没报 `osd-dimensions` 时的几何兜底。
    ///
    /// 内核这一代是 `keepaspect=yes` + align/pan/zoom 全归零（见 Player 装载），
    /// 所以画面在渲染面里**必然**是等比居中的 —— 它占哪一块只由显示比例决定，
    /// 不需要问内核。这就是「量不到也能把三档做对」的底。
    private func geometricFrac() -> CGRect? {
        let B = bounds.size
        guard B.width > 2, B.height > 2 else { return nil }
        var a = videoAspect
        if !(a > 0.2 && a < 6) { a = canvasAspect }
        guard a > 0.2, a < 6 else { return nil }
        let boxA = B.width / B.height
        if a > boxA {
            // 画面比播放区更宽：左右顶满，上下留黑
            let hh = boxA / a
            return CGRect(x: 0, y: (1 - hh) / 2, width: 1, height: hh)
        } else {
            // 画面比播放区更窄：上下顶满，左右留黑
            let ww = a / boxA
            return CGRect(x: (1 - ww) / 2, y: 0, width: ww, height: 1)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 先归位再加变换：带变换的视图直接改 frame 会算错
        host.layer.transform = CATransform3DIdentity
        host.bounds = CGRect(origin: .zero, size: bounds.size)
        host.center = CGPoint(x: bounds.midX, y: bounds.midY)
        applyGeometry()
    }

    /// 把「画面实际矩形」映射到「这一档要求的位置」
    private func applyGeometry() {
        let B = bounds.size
        guard B.width > 2, B.height > 2 else { return }
        var f = frac
        var by = "量"
        if f.width < 0.02 || f.height < 0.02 {
            // 171 在这里直接 return —— 三档于是全都没反应。现在算出来接着走。
            guard let g = geometricFrac() else {
                onApplied?(.zero, "等内核报画面")
                return
            }
            f = g
            by = "按比例"
        }

        // 内核画布跟渲染面比例不一致 = 画布没铺满渲染面（内核对窗口尺寸的理解比视图小）。
        // 按「贴左上、等比」折算回渲染面的比例，剩下的交给下面的映射 —— 这样就算内核
        // 把画布算小了，画面也不会偏在左边、右边留一条黑。
        let sa = B.width / B.height
        if canvasAspect > 0.2, canvasAspect < 6, abs(canvasAspect - sa) / sa > 0.02 {
            let k = canvasAspect / sa
            if k < 1 {
                f = CGRect(x: f.minX * k, y: f.minY,
                           width: f.width * k, height: f.height)
            } else {
                f = CGRect(x: f.minX, y: f.minY / k,
                           width: f.width, height: f.height / k)
            }
        }

        let P = CGRect(x: f.minX * B.width, y: f.minY * B.height,
                       width: f.width * B.width, height: f.height * B.height)
        guard P.width > 1, P.height > 1 else { return }
        let a = P.width / P.height
        let boxA = B.width / B.height
        var R: CGRect
        switch mode {
        case .stretch:
            // 拉伸：直接铺满整块，非等比（会变形，是用户自己要的那一档）
            R = CGRect(origin: .zero, size: B)
        case .fit:
            // 还原比例：整幅画面全放进来，多出来的留黑边
            R = a > boxA
                ? CGRect(x: 0, y: (B.height - B.width / a) / 2,
                         width: B.width, height: B.width / a)
                : CGRect(x: (B.width - B.height * a) / 2, y: 0,
                         width: B.height * a, height: B.height)
        case .cover:
            // 铺满：等比放大到盖住整块，多出来的裁掉（绝不拉伸）
            R = a > boxA
                ? CGRect(x: (B.width - B.height * a) / 2, y: 0,
                         width: B.height * a, height: B.height)
                : CGRect(x: 0, y: (B.height - B.width / a) / 2,
                         width: B.width, height: B.width / a)
        }

        let sx = R.width / P.width
        let sy = R.height / P.height
        guard sx.isFinite, sy.isFinite, sx > 0.01, sy > 0.01, sx < 40, sy < 40 else { return }
        let c = CGPoint(x: B.width / 2, y: B.height / 2)
        let pc = CGPoint(x: P.midX, y: P.midY)
        let tx = R.midX - c.x - sx * (pc.x - c.x)
        let ty = R.midY - c.y - sy * (pc.y - c.y)

        host.layer.transform = CATransform3DMakeAffineTransform(
            CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: tx, ty: ty))

        // 回写「真正生效的那块」给自检页：真机上一条日志就能定案
        onApplied?(R.intersection(CGRect(origin: .zero, size: B)), by)

        Diag.shared.addThrottled(
            String(format: "画面映射 %@ 播放区 %.0f×%.0f 画面 %.0f×%.0f@%.0f,%.0f(\(by)) → 目标 %.0f×%.0f 缩放 %.3f×%.3f 画布比 %.3f",
                   mode.title, B.width, B.height,
                   P.width, P.height, P.minX, P.minY,
                   R.width, R.height, sx, sy, canvasAspect),
            key: "map", seconds: 3)
    }
}
