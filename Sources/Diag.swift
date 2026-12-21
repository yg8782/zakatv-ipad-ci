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
        return "ZakaTV iPad \(v) (\(b))"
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
