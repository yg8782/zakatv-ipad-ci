import Foundation

/// 播放自检日志：出问题让用户点「设置 → 播放自检」，一眼能看到卡在哪一步。
final class Diag {
    static let shared = Diag()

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
        return "ZakaTV iPad \(v) (\(b)) · b94"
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
                    Diag.shared.add(String(format: "主线程卡住 %.1f 秒（这段时间点击和日志都不动）", gap))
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
