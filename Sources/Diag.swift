import Foundation

/// 播放自检日志：出问题让用户点「设置 → 播放自检」，一眼能看到卡在哪一步。
final class Diag {
    static let shared = Diag()

    /// 构建标记（出包时**必须**改这一行，与提交一一对应）。
    /// 真机上「设置 → 播放自检」第一行就是它 —— 用户靠这一行确认装的到底是不是新包。
    static let buildTag = "b108"

    /// 主线程卡住时用它说明「卡之前正在干什么」。
    /// 光有「卡了 64.1 秒」定位不到任何东西（94 版真机日志就是这样：卡了 64 秒，
    /// 前后只有预热那几行，谁也说不清是谁堵的）。现在每个可能长时间占线程的环节
    /// 都在开始处记一笔，卡住时一起打出来。
    private var lastAction = "启动"
    private var lastActionAt = Date()

    func mark(_ s: String) {
        lock.lock()
        lastAction = s
        lastActionAt = Date()
        lock.unlock()
    }

    /// 卡住那一刻「正在干什么 · 已经进行多久」
    func actionHint() -> String {
        lock.lock(); defer { lock.unlock() }
        let secs = String(format: "%.1f", Date().timeIntervalSince(lastActionAt))
        return "\(lastAction)（已进行 \(secs) 秒）"
    }

    private let lock = NSLock()
    private var lines: [String] = []
    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = Locale(identifier: "zh_CN")
        return f
    }()

    var versionLine: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        // 构建标记：每包必须唯一，否则没法在真机上确认「装的是不是新包」
        // （94 包缺了该有的进度日志、用户还以为装了新版，就是这个标记没跟着提交走）。
        return "ZakaTV iPad \(v) (\(b)) · \(Diag.buildTag)"
    }

    func add(_ s: String) {
        let line = fmt.string(from: Date()) + "  " + s
        lock.lock()
        lines.append(line)
        if lines.count > 900 { lines.removeFirst(lines.count - 900) }
        lock.unlock()
    }

    /// 同一个 key 的重复噪音限流（内核「Will reconnect at 78 …」这类一秒钟能刷几十条，
    /// 既挤掉有用的日志、又让自检页一直重绘）
    private var throttled: [String: Date] = [:]

    func addThrottled(_ s: String, key: String, seconds: Double) {
        lock.lock()
        let last = throttled[key]
        let now = Date()
        if let last, now.timeIntervalSince(last) < seconds {
            lock.unlock()
            return
        }
        throttled[key] = now
        if throttled.count > 120 { throttled.removeAll() }
        lock.unlock()
        add(s)
    }

    func dump() -> String {
        lock.lock(); defer { lock.unlock() }
        return ([versionLine, String(repeating: "─", count: 26)] + lines).joined(separator: "\n")
    }

    func clear() {
        lock.lock(); lines.removeAll(); lock.unlock()
    }
}

/// 主线程看门狗。
///
/// 为什么需要它：mpv 的所有接口（mpv_command / mpv_get_property）都要拿内核的 core lock，
/// 而开流、换源、死源超时的时候内核正抱着这把锁做网络 IO。只要有一处同步调用落在主线程上，
/// 整个 App 就冻住 —— 表现是「点了台没反应，自检日志也不往下走」，而日志里什么都不会有。
/// 光看日志永远查不出来，所以让后台每 0.5 秒打一次点、主线程负责回应，
/// 超过 1.5 秒没回应就把「卡了多久」记进自检。
final class MainThreadWatchdog {
    static let shared = MainThreadWatchdog()

    private let lock = NSLock()
    private var lastPong = Date()
    private var started = false

    func start() {
        lock.lock()
        if started { lock.unlock(); return }
        started = true
        lock.unlock()

        let t = Thread { [weak self] in
            var lastReport = Date.distantPast
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                guard let me = self else { return }
                me.lock.lock()
                let pong = me.lastPong
                me.lock.unlock()
                let gap = Date().timeIntervalSince(pong)
                if gap > 1.5, Date().timeIntervalSince(lastReport) > 3 {
                    lastReport = Date()
                    Diag.shared.add(String(format: "主线程卡住 %.1f 秒（这段时间点击和日志都不动）· 卡之前：%@", gap, Diag.shared.actionHint()))
                }
                DispatchQueue.main.async { me.pong() }
            }
        }
        t.qualityOfService = .utility
        t.name = "zakatv.watchdog"
        t.start()
    }

    private func pong() {
        lock.lock()
        lastPong = Date()
        lock.unlock()
    }
}
