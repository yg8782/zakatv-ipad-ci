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

    func dump() -> String {
        lock.lock(); defer { lock.unlock() }
        return ([versionLine, String(repeating: "─", count: 26)] + lines).joined(separator: "\n")
    }

    func clear() {
        lock.lock(); lines.removeAll(); lock.unlock()
    }
}
