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
        // 「铺满」时这一层等比放大到比屏幕还大（多出来的边靠裁切），
        // 渲染分辨率不能跟着涨到上亿像素，按屏幕像素封顶、长宽同比例缩，画面比例不变。
        let screen = UIScreen.main.bounds.size
        var k = scale
        if screen.width > 1, screen.height > 1 {
            k = min(k, screen.width * scale / size.width, screen.height * scale / size.height)
        }
        let want = CGSize(width: max(2, size.width * k), height: max(2, size.height * k))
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
    @Published var failed: String = ""
    /// 出画面了但解码一直在报坏帧 —— 用户看到的就是「一片马赛克/绿块」。按这个换源。
    @Published var badQuality: Bool = false
    @Published var ready: Bool = false
    @Published var paused: Bool = false

    private var mpv: OpaquePointer?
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
    /// 上一次 loadfile 的时刻。用来识别「上一条流的收尾事件」——它是异步投递的，到得比 load 还晚
    private var loadAt = Date.distantPast
    private var lastEnd = Date.distantPast
    private var endedSeq = 0
    /// 这台已经出过画面（True 之后断流按「原地重连」处理，不再整台重开）
    private var hadPicture = false
    /// 这台是否已经量过「源画面自带的黑边」（每台只量一次）
    private var edgeChecked = false
    /// 上一次画面真的在推进的时刻（monitor 靠它判「卡死」，不靠尺寸清零）
    var lastProgress = Date()
    private var lastPos: Double = -1
    /// 出过画面之后静默重连了几次
    private var softReconnects = 0
    private var lastSoftAt = Date.distantPast
    /// 解码坏帧计数：libavcodec 遇到 corrupt packet / slice header 错误会走 warn 级日志，
    /// 一条流 3 秒里报十几条就是花屏，正常流一条都没有。这是「花屏」唯一可靠的量化指标。
    private var decodeErr = 0
    private var qualityFrom = Date.distantPast
    private var qualityJudged = true
    /// 内核「Will reconnect」计数：有的源回 200 但只给几十字节（CCTV-12 那条回 78 字节），
    /// mpv 会一直重连、永远出不了画面，必须靠这个把它认出来
    private var reconnectSeq = 0
    /// 清单过期 / 跳片计数：薄清单（只剩 2~3 片）播十几秒就整段过期，内核跳过旧片后
    /// 音视频时间戳会跳（日志 `Reset playback due to audio timestamp reset`），表现就是一顿一顿。
    private var staleListHits = 0
    private var lastStaleAt = Date.distantPast
    private var lastRealignAt = Date.distantPast
    private var realignCount = 0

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

        // 直播缓存：以前给了 20 秒。直播流一卡就要追回 20 秒的积压，表现就是「卡住就一直卡」，
        // 追不上还会来回抖。8 秒足够扛家宽抖动，追起来也快。
        mpv_set_option_string(h, "cache", "yes")
        mpv_set_option_string(h, "cache-secs", "8")
        mpv_set_option_string(h, "demuxer-max-bytes", "64MiB")
        mpv_set_option_string(h, "demuxer-max-back-bytes", "8MiB")
        mpv_set_option_string(h, "demuxer-readahead-secs", "8")
        mpv_set_option_string(h, "demuxer-seekable-cache", "yes")
        mpv_set_option_string(h, "cache-pause-initial", "no")
        mpv_set_option_string(h, "cache-pause-wait", "1")

        mpv_set_option_string(h, "framedrop", "decoder+vo")
        // 直播流的音频时间戳本来就抖（尤其组播转单播）。video-sync=audio 会不停等音频、追音频，
        // 看着就是一顿一顿。desync 让画面跟着解码走，不追音频 —— 音画最多差几十毫秒，感觉不到。
        mpv_set_option_string(h, "video-sync", "desync")
        mpv_set_option_string(h, "interpolation", "no")
        mpv_set_option_string(h, "stream-buffer-size", "2MiB")

        mpv_set_option_string(h, "hls-bitrate", "max")
        mpv_set_option_string(h, "network-timeout", "10")
        mpv_set_option_string(h, "stream-lavf-o",
                              "reconnect=1,reconnect_streamed=1,reconnect_delay_max=2")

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
            // 「铺满」时这一层会比屏幕大（等比放大、四周溢出被裁掉），
            // 渲染分辨率不能跟着一起涨到几千万像素（Metal 交换链受不了），
            // 这里按屏幕像素数封顶：长宽同比例缩，画面比例不变，只是后端渲染得小一点。
            let screen = UIScreen.main.bounds.size
            var k = s
            if screen.width > 0, screen.height > 0 {
                k = min(k, screen.width * s / l.bounds.width, screen.height * s / l.bounds.height)
            }
            let want = CGSize(width: max(2, l.bounds.width * k), height: max(2, l.bounds.height * k))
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
            DispatchQueue.main.async {
                if pos > self.lastPos + 0.04 {
                    self.lastPos = pos
                    self.lastProgress = Date()
                }
                self.applyResolution(w, hh)
                self.pollLock.lock()
                self.pollInFlight = false
                self.pollLock.unlock()
            }
        }
    }

    /// 把内核报的分辨率贴到 UI 上，顺便判花屏
    private func applyResolution(_ w: Int, _ hh: Int) {
        if w > 0 { hadPicture = true; lastProgress = Date(); autoCropOnce() }
        // 比例抖动会让 SwiftUI 的 aspectRatio 反复重排 —— 看上去就是画面一直在闪。
        // 只有比例真的变了（>1.5%）才更新，出画那一下就按真实比例定住。
        if w > 0, hh > 0 {
            let oldR = videoHeight > 0 ? Double(videoWidth) / Double(videoHeight) : 0
            let newR = Double(w) / Double(hh)
            if oldR == 0 || abs(newR - oldR) / newR > 0.015 {
                videoWidth = w
                videoHeight = hh
            }
        }

        // 花屏判定：出画面起算 3.5 秒，坏帧 ≥6 条就是这条源的花屏。
        // 阈值定在 6：干净源（HLS/flv）实测 0 条，残源实测 3 秒 15~60 条，隔着一条街。
        if w > 0 {
            if qualityJudged {
                qualityJudged = false
                qualityFrom = Date()
                decodeErr = 0
            } else if !badQuality, Date().timeIntervalSince(qualityFrom) > 3.5, decodeErr >= 6 {
                badQuality = true
                Diag.shared.add("这条流花屏（3.5 秒 \(decodeErr) 个坏帧），准备换源")
            }
        }
    }

    // MARK: 控制

    func load(url: String) {
        uiURL = url
        failed = ""
        videoWidth = 0
        videoHeight = 0
        loadAt = Date()
        endedSeq = 0
        reconnectSeq = 0
        hadPicture = false
        edgeChecked = false
        lastProgress = Date()
        lastPos = -1
        softReconnects = 0
        staleListHits = 0
        realignCount = 0
        lastRealignAt = Date.distantPast

        // 裸流（辽宁那批 /rtp/ 组播转单播）单独一套解码参数，这是「打开就花屏卡顿」的两条根：
        //
        // ① 软解。VideoToolbox 碰到 TCP 丢包造成的坏帧不会自愈，会一直花到下一个关键帧 ——
        //    家宽转发的裸流丢包本来就常见，所以一打开就花。软解遇到坏帧丢掉接着解，画面很快自己回来。
        //    iPad 软解 1080p 毫无压力，代价只是耗电。
        // ② 明确按 mpegts 解。`/rtp/232.0.0.154:1234` 没有扩展名，以前全靠 lavf 自己 probe，
        //    猜偏了就是花屏或时长错乱。
        let raw = Net.isRaw(url)
        decodeErr = 0
        qualityJudged = true
        qualityFrom = Date.distantPast
        badQuality = false

        guard mpv != nil else {
            // 内核还在起：以前这里直接 return，loadfile 就丢了，
            // 用户看到的是「正在找线路」直到超时换源（第一台几乎必踩）。
            pendingURL = url
            Diag.shared.add("内核还没就绪，先记下这台，起来立刻开：\(url)")
            return
        }
        Diag.shared.add("起播 \(url)")

        // 全部 mpv 调用排到 core 队列：主线程只负责改 UI 状态
        core.async { [weak self] in
            guard let self else { return }
            // 裸流（辽宁那批 /rtp/ 组播转单播）单独一套解码参数
            self.setProp("hwdec", raw ? "no" : "videotoolbox")
            if raw {
                self.setProp("demuxer-lavf-format", "mpegts")
                // 这批 /rtp/ 源实测 10 秒只解出 78 帧（应 250 帧），TS 包本身是残的。
                // discardcorrupt：坏包直接丢，别喂给解码器 —— 宁可偶尔跳一下，也不要满屏绿块。
                self.setProp("demuxer-lavf-o", "fflags=+discardcorrupt")
            } else {
                // 这里**绝对不能**写 "auto"：mpv 只认具体格式名（flv/mpegts/hls…），
                // "auto" 不是合法格式名，内核会报 `lavf: Unknown lavf format auto`
                // 紧接着 `Failed to recognize file format` —— 所有台全灭。
                // 上一台如果是裸流（设了 mpegts），换普通台必须清回空串，否则 mpegts 残留在 flv 上。
                self.setProp("demuxer-lavf-format", "")
                self.setProp("demuxer-lavf-o", "")
            }
            // 画面「铺满 / 适应」现在由 SwiftUI 这边按视频宽高比等比放大 + 裁切来做，
            // 内核必须 1:1 等比出画（不留黑边也不拉伸）—— 见 PlayerPane 的 displaySize。
            // 以前靠 panscan=1 让内核自己裁，在 MoltenVK 这条渲染路径上直接把画面横向拉宽，
            // 用户看到的就是「铺满之后脸是扁的」。panscan 一律关掉，缩放交给我们。
            self.setProp("keepaspect", "yes")
            self.setProp("panscan", "0")
            self.setProp("video-unscaled", "no")
            // 上一台如果裁过源自带的黑边，这台必须清掉，否则会拿上一台的裁切框切新台
            self.setProp("video-crop", "")

            // 播放列表里写的是相对地址（台湾 4gtv 那批全是 `/proxy/ts?url=...`）时先过本地改写：
            // mpv 给 ffmpeg 的是自定义 AVIO，base URL 是空的，相对地址解出来还是相对地址，
            // 内核直接报 `No protocol handler found to open URL /proxy/ts?url=...`，整区全黑。
            let real = PlaylistRelay.shared.wrap(url)

            let rc = self.commandAsync(["loadfile", real, "replace"])
            if rc < 0 {
                Diag.shared.add("载入被拒 rc=\(rc)，去参数重试")
                _ = self.commandAsync(["loadfile", real])
            }
            _ = self.commandAsync(["set", "pause", "no"])
        }
    }

    /// 画面「铺满 / 适应」：缩放和裁切由 PlayerPane 按视频宽高比做（等比放大、裁掉多余边缘），
    /// 内核这边永远 1:1 等比出画 —— 这样不管屏幕什么比例都不可能变形。
    func setFill(_ on: Bool) {
        guard mpv != nil else { return }
        core.async { [weak self] in
            self?.setProp("keepaspect", "yes")
            self?.setProp("panscan", "0")
        }
    }

    func stop() {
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

    private func readEvents() {
        events.async { [weak self] in
            guard let self, let h = self.mpv else { return }
            while let ev = mpv_wait_event(h, 0) {
                if ev.pointee.event_id == MPV_EVENT_NONE { break }
                switch ev.pointee.event_id {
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
                            // 「Will reconnect at 78 in 0 second(s)」这类一秒能刷几十条，
                            // 会把有用日志全挤出缓冲、自检页还一直重绘
                            // 花屏计数：只算解码层的坏帧，别把网络重连也算进去
                            if s.contains("corrupt") || s.contains("decode_slice_header")
                                || s.contains("error while decoding") || s.contains("concealing")
                                || s.contains("Invalid data found") {
                                self.decodeErr += 1
                            }
                            if s.contains("Will reconnect") || s.contains("reconnect") {
                                // 真流断一下重连是正常的（出过画面就不算死）；
                                // 一直重连又一直没画面 = 源回的是几十字节的空壳，换下一条。
                                self.reconnectSeq += 1
                                if self.reconnectSeq >= 4 && self.videoWidth == 0 {
                                    self.raise("源一直回空数据（反复重连）")
                                }
                                Diag.shared.addThrottled("内核 " + s, key: "reconnect", seconds: 3)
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

        if now.timeIntervalSince(lastEnd) > 2.5 { endedSeq = 0 }
        lastEnd = now
        endedSeq += 1

        if endedSeq >= 3 && videoWidth == 0 {
            raise("反复结束、一直没画面")
            return
        }
        Diag.shared.addThrottled("流已结束（等重连） · \(uiURL)", key: "eof", seconds: 1.5)
    }

    /// 清单过期 / 跳片 / 音频时间戳被重置时调这里。
    ///
    /// 为什么不能只交给内核自己跳：它会「跳过一段 → 音轨时间戳跳 → 整段重置 → 再跳」，
    /// 用户看到的就是一直一顿一顿、声音跟画面差一截。这里连着两次就在原地重载一份当前清单，
    /// 让内核从新窗口对齐接着播 —— 不换台、不清画面状态，最多重载 3 次（每次至少隔 8 秒）。
    private func noteStalePlaylist() {
        let now = Date()
        if now.timeIntervalSince(lastStaleAt) > 20 { staleListHits = 0 }
        lastStaleAt = now
        staleListHits += 1

        guard hadPicture, staleListHits >= 2,
              now.timeIntervalSince(lastRealignAt) > 8,
              realignCount < 3 else { return }

        lastRealignAt = now
        staleListHits = 0
        realignCount += 1
        let n = realignCount
        Diag.shared.addThrottled("清单过期跳片 → 原地重载对齐（第 \(n) 次，不换台） · \(uiURL)",
                                 key: "realign", seconds: 4)
        loadAt = Date()
        core.async { [weak self] in
            guard let self, self.mpv != nil else { return }
            // uiURL 是源地址；4gtv 那批写的是相对地址，必须再经中继补全，否则重载必黑
            let real = PlaylistRelay.shared.wrap(self.uiURL)
            _ = self.commandAsync(["loadfile", real, "replace"])
        }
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
            if now.timeIntervalSince(lastSoftAt) > 2.0, softReconnects < 6 {
                lastSoftAt = now
                softReconnects += 1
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
    /// 以前只能二选一：留着（用户看到「两边黑边过多」）或者整体放大（把台标字幕切掉）。
    /// 现在把真实画面框量出来，只裁掉那圈黑，内容一像素不动。
    ///
    /// 每台只量一次，出画 2.5 秒后落定；量不到就什么都不做。
    private func autoCropOnce() {
        guard !edgeChecked else { return }
        edgeChecked = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self else { return }
            self.core.async { [weak self] in
                guard let self, self.mpv != nil else { return }
                _ = self.commandAsync(["vf", "add", "@cd:lavfi=[cropdetect=limit=24:round=2:reset=0]"])
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self else { return }
                self.core.async { [weak self] in
                    guard let self, let h = self.mpv else { return }
                    let sw = self.getString(h, "vf-metadata/cd/lavfi.cropdetect.w")
                    let sh = self.getString(h, "vf-metadata/cd/lavfi.cropdetect.h")
                    let sx = self.getString(h, "vf-metadata/cd/lavfi.cropdetect.x")
                    let sy = self.getString(h, "vf-metadata/cd/lavfi.cropdetect.y")
                    _ = self.commandAsync(["vf", "remove", "@cd"])
                    guard let w = Int(sw ?? ""), let hh = Int(sh ?? ""), w > 64, hh > 64 else { return }
                    let x = Int(sx ?? "0") ?? 0
                    let y = Int(sy ?? "0") ?? 0
                    let ow = Int(self.getInt(h, "video-params/w"))
                    let oh = Int(self.getInt(h, "video-params/h"))
                    if ow > 0, oh > 0, w * hh < Int(Double(ow * oh) * 0.97) {
                        self.setProp("video-crop", "\(w):\(hh):\(x):\(y)")
                        Diag.shared.add("画面自带黑边已裁掉：\(w)×\(hh) 起点 \(x),\(y)（原始 \(ow)×\(oh)）")
                    }
                }
            }
        }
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

    // MARK: mpv 底层

    /// 运行时改属性（mpv_set_option_* 只能在 initialize 之前用）。
    /// hwdec / demuxer-lavf-format 都是可写属性，改了对下一次 loadfile 生效。
    private func setProp(_ name: String, _ value: String) {
        guard let h = mpv else { return }
        _ = mpv_set_property_string(h, name, value)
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

    private func getInt(_ h: OpaquePointer, _ name: String) -> Int64 {
        var data: Int64 = 0
        mpv_get_property(h, name, MPV_FORMAT_INT64, &data)
        return data
    }
}

// MARK: - SwiftUI 承载

struct MPVSurface: UIViewRepresentable {
    let engine: MPVEngine

    func makeUIView(context: Context) -> MPVHostView {
        let v = MPVHostView(frame: .zero)
        v.onSized = { [weak engine = self.engine] size in engine?.surfaceSized(size) }
        engine.attach(v.metal)
        return v
    }

    func updateUIView(_ uiView: MPVHostView, context: Context) {}
}
