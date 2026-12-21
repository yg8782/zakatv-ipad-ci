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
        let want = CGSize(width: size.width * scale, height: size.height * scale)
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
    @Published var ready: Bool = false
    @Published var paused: Bool = false

    private var mpv: OpaquePointer?
    private let events = DispatchQueue(label: "zakatv.mpv.events", qos: .userInitiated)
    private var tick: Timer?
    private var layer: CAMetalLayer?
    private var starting = false
    private var pendingURL: String?
    private var failSeq = 0
    private var uiURL = ""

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

        // 解码：iPad 上走 VideoToolbox 硬解
        mpv_set_option_string(h, "hwdec", "videotoolbox")
        mpv_set_option_string(h, "hwdec-codecs", "h264,hevc,prores")

        // 直播缓存：给一点余量，断一下不至于直接黑
        mpv_set_option_string(h, "cache", "yes")
        mpv_set_option_string(h, "cache-secs", "20")
        mpv_set_option_string(h, "demuxer-max-bytes", "96MiB")
        mpv_set_option_string(h, "demuxer-max-back-bytes", "16MiB")
        mpv_set_option_string(h, "demuxer-readahead-secs", "20")
        mpv_set_option_string(h, "demuxer-seekable-cache", "yes")
        mpv_set_option_string(h, "cache-pause-initial", "no")
        mpv_set_option_string(h, "cache-pause-wait", "2")

        mpv_set_option_string(h, "framedrop", "decoder+vo")
        mpv_set_option_string(h, "video-sync", "audio")
        mpv_set_option_string(h, "interpolation", "no")
        mpv_set_option_string(h, "stream-buffer-size", "2MiB")

        mpv_set_option_string(h, "hls-bitrate", "max")
        mpv_set_option_string(h, "network-timeout", "15")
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
        guard let h = mpv else { return }

        // 兜底：layoutSubviews 在少数情况下不会再触发（SwiftUI 复用视图、切后台回来重建 surface），
        // 每 250ms 顺手把渲染分辨率和视图尺寸对一次 —— 只要对不上就重设，
        // 免得又回到「画面缩在中间一小块」那个老毛病上。
        if let l = layer, l.bounds.width >= 2, l.bounds.height >= 2 {
            let s = l.contentsScale > 0 ? l.contentsScale : UIScreen.main.nativeScale
            let want = CGSize(width: l.bounds.width * s, height: l.bounds.height * s)
            if abs(l.drawableSize.width - want.width) > 0.5
                || abs(l.drawableSize.height - want.height) > 0.5 {
                l.drawableSize = want
            }
        }

        let w = Int(getInt(h, "width"))
        let hh = Int(getInt(h, "height"))
        if w != videoWidth { videoWidth = w }
        if hh != videoHeight { videoHeight = hh }
    }

    // MARK: 控制

    func load(url: String) {
        uiURL = url
        failed = ""
        videoWidth = 0
        videoHeight = 0
        guard let h = mpv else {
            // 内核还在起：以前这里直接 return，loadfile 就丢了，
            // 用户看到的是「正在找线路」直到超时换源（第一台几乎必踩）。
            pendingURL = url
            Diag.shared.add("内核还没就绪，先记下这台，起来立刻开：\(url)")
            return
        }
        Diag.shared.add("起播 \(url)")
        let rc = command(["loadfile", url, "replace"])
        if rc < 0 {
            Diag.shared.add("载入被拒 rc=\(rc)，去参数重试")
            _ = command(["loadfile", url])
        }
        _ = command(["set", "pause", "no"])
    }

    func stop() {
        guard mpv != nil else { return }
        _ = command(["stop"])
        videoWidth = 0
        videoHeight = 0
    }

    @discardableResult
    func togglePause() -> Bool {
        guard let h = mpv else { return paused }
        var flag: Int32 = paused ? 1 : 0
        mpv_get_property(h, "pause", MPV_FORMAT_FLAG, &flag)
        var next: Int32 = flag == 0 ? 1 : 0
        mpv_set_property(h, "pause", MPV_FORMAT_FLAG, &next)
        paused = next != 0
        return paused
    }

    func setVolume(_ v: Double) {        guard let h = mpv else { return }
        var d = max(0, min(100, v))
        mpv_set_property(h, "volume", MPV_FORMAT_DOUBLE, &d)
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
                        let end = raw.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                        if end.error != 0 {
                            let why = mpv_error_string(end.error).map { String(cString: $0) } ?? "未知"
                            self.raise(why)
                        } else {
                            self.raise("流已结束")
                        }
                    }
                case MPV_EVENT_LOG_MESSAGE:
                    if let raw = ev.pointee.data {
                        let m = raw.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                        var line = ""
                        if let p = m.prefix { line += String(cString: p) + ": " }
                        if let t = m.text { line += String(cString: t) }
                        let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !s.isEmpty { Diag.shared.add("内核 " + s) }
                    }
                default:
                    break
                }
            }
        }
    }

    private func raise(_ why: String) {
        failSeq += 1
        let u = uiURL
        Diag.shared.add("报错 \(why) · \(u)")
        DispatchQueue.main.async {
            if self.failed.isEmpty { self.failed = why }
            self.videoWidth = 0
            self.videoHeight = 0
        }
    }

    // MARK: mpv 底层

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
