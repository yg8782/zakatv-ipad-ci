import Foundation
import Combine

/// 离线下载（1.10.101 / 152）
///
/// 用户原话：「成人A片区资源能不能加下载按钮，遇到喜欢的片可以下到本地」
/// 「是直接 App 的」「iPad 端」。
///
/// **不借助系统那套 HLS 离线包**（`AVAssetDownloadURLSession` 存出来的 `.movpkg`
/// 绑资源、不可控、也不方便搬），而是**按分片把整片拉下来拼成一个文件**存进沙盒：
///
///   1. 拿片源清单 —— 115 云盘用包里内置的登录态换址，跟播放走同一条链
///      （`C115.playURLs` → master）；普通 m3u8 直链直接用那条
///   2. 是 master 就挑一档 —— 跟在线播放一样挑 1080P，一部片省一半空间
///   3. 取子清单，按顺序把分片下下来、首尾相接写进同一个文件
///      （H.264/AAC 的 TS 分片直接拼接就是一条合法流，mpv 播得了）
///   4. 拼接完记进 `index.json`；播放时本地文件优先，不走网、不耗流量
///
/// 三条规矩写死在这里：
/// - **不占主线程**：所有网络与写盘都在后台执行器上跑，只有状态回主线程
/// - **断点不硬扛**：中途取消/失败就把半成品删掉，不留一个播不了的残文件骗用户
/// - **加密清单直接放弃**（`#EXT-X-KEY` 不是 NONE）—— 那种拼出来的文件解不开
final class Offline: ObservableObject {

    static let shared = Offline()

    enum State: Equatable {
        case none
        case working(Double)
        case done
        case failed(String)

        var isWorking: Bool { if case .working = self { return true }; return false }
        var isDone: Bool { self == .done }
    }

    struct Entry: Codable, Identifiable, Equatable {
        var id: String
        var name: String
        var bytes: Int
        var seconds: Double
        var at: Double
        /// 相对 `Offline/` 的文件路径
        var file: String
    }

    @Published private(set) var states: [String: State] = [:]
    @Published private(set) var entries: [String: Entry] = [:]

    let root: URL

    private let fm = FileManager.default
    private let lock = NSLock()
    private var jobs: [String: Task<Void, Never>] = [:]

    private var indexURL: URL { root.appendingPathComponent("index.json") }

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        root = docs.appendingPathComponent("Offline", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        loadIndex()
    }

    // MARK: - 对外

    func state(_ id: String) -> State {
        if let s = states[id] { return s }
        return isDone(id) ? .done : .none
    }

    func isDone(_ id: String) -> Bool { localFile(id) != nil }

    /// 本地文件在哪儿（没有、或文件被系统清掉就 nil）
    func localFile(_ id: String) -> URL? {
        guard let e = entries[id] else { return nil }
        let u = root.appendingPathComponent(e.file)
        guard fm.fileExists(atPath: u.path) else { return nil }
        let size = (try? fm.attributesOfItem(atPath: u.path))?[.size] as? NSNumber
        guard (size?.intValue ?? 0) > 1_000_000 else { return nil }
        return u
    }

    func entry(_ id: String) -> Entry? { entries[id] }

    /// 这一条能不能下（有云盘源或 m3u8 直链；磁力片走边下边播，不进这里）
    func canDownload(_ ch: ChannelDTO) -> Bool {
        guard ch.isVod else { return false }
        // **1.10.104 / 155：MissAV 片恢复下载按钮。**
        // 153 拿掉它的理由是「中继取不到分片，按钮摆着只会转圈」——
        // 现在分片由中继带着票务桥的凭据去取（拿不到还能让页面代取那一片），
        // 这个区跟别的点播区一样能存到本机。
        return ch.sources.contains { s in
            let u = (s.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return u.hasPrefix("c115:") || (u.hasPrefix("http") && u.contains("m3u8"))
        }
    }

    /// 卡片/控制条上那颗按钮：没下过就开下、正在下就取消
    func toggle(_ ch: ChannelDTO) {
        switch state(ch.id) {
        case .working:
            cancel(ch.id)
        case .done:
            break                     // 已存好：删除放在设置页，卡片上不给你手滑删片的机会
        default:
            start(ch)
        }
    }

    func start(_ ch: ChannelDTO) {
        let id = ch.id
        if isDone(id) { return }
        lock.lock()
        let running = jobs[id] != nil
        lock.unlock()
        if running { return }

        setState(id, .working(0))
        Diag.shared.add("离线下载开始 · \(ch.name)")
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let e = try await self.fetch(ch)
                self.remember(e)
                self.dropJob(id)
                Diag.shared.add("离线下载完成 · \(ch.name) · \(Self.sizeText(e.bytes))")
            } catch is CancellationError {
                self.cleanHalf(id)
                self.setState(id, .none)
                self.dropJob(id)
                Diag.shared.add("离线下载已取消 · \(ch.name)")
            } catch {
                self.cleanHalf(id)
                let why = Self.reasonText(error)
                self.setState(id, .failed(why))
                self.dropJob(id)
                Diag.shared.add("离线下载失败 · \(ch.name) · \(why)")
            }
        }
        lock.lock()
        jobs[id] = task
        lock.unlock()
    }

    func cancel(_ id: String) {
        lock.lock()
        let t = jobs[id]
        lock.unlock()
        t?.cancel()
    }

    func remove(_ id: String) {
        cancel(id)
        let dir = dirFor(id)
        try? fm.removeItem(at: dir)
        onMain {
            self.states[id] = .none
            self.entries.removeValue(forKey: id)
            self.saveIndex()
        }
        Diag.shared.add("离线下载已删除 · \(id)")
    }

    func removeAll() {
        for id in entries.keys { cancel(id) }
        try? fm.removeItem(at: root)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        onMain {
            self.states = [:]
            self.entries = [:]
            self.saveIndex()
        }
    }

    /// 本地文件打不开时把记录清掉（别再拿一个坏文件骗播放器）
    func forget(_ id: String) {
        remove(id)
    }

    func sizeText(_ id: String) -> String {
        Self.sizeText(entries[id]?.bytes ?? 0)
    }

    /// 存了几部（设置页「离线下载（存到本机）」那行「已存 N 部」读它）。
    /// 152 那次就是漏了这个成员，两处 UI 一用编译器就炸 —— 补在这里，别再从 UI 反推。
    var count: Int { entries.count }

    /// 正在下的那几部（下载专区要把它们也摆出来 —— 见 `LiveStore.downloadedChannels`）
    var downloadingIDs: [String] {
        var out: [String] = []
        lock.lock()
        for (k, v) in states where v.isWorking { out.append(k) }
        lock.unlock()
        return out.sorted()
    }

    var totalBytes: Int { entries.values.reduce(0) { $0 + $1.bytes } }
    var totalText: String { Self.sizeText(totalBytes) }
    var list: [Entry] { entries.values.sorted { $0.at > $1.at } }

    static func sizeText(_ n: Int) -> String {
        if n <= 0 { return "0 MB" }
        let mb = Double(n) / 1_048_576
        if mb >= 1024 { return String(format: "%.2f GB", mb / 1024) }
        return String(format: "%.0f MB", mb)
    }

    static func secondsText(_ s: Double) -> String {
        guard s > 0 else { return "" }
        let t = Int(s.rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    // MARK: - 下载

    private struct Fail: LocalizedError {
        let msg: String
        static func m(_ s: String) -> Fail { Fail(msg: s) }
        var errorDescription: String? { msg }
    }

    private struct Media {
        var inits: [String]
        var segs: [String]
        var seconds: Double
        var encrypted: Bool
    }

    private func fetch(_ ch: ChannelDTO) async throws -> Entry {
        // **MissAV：没有票就先取一张**（清单和分片都要页面那套凭据）。
        // 用户可能没点开过这部、直接从卡片按下载 —— 那时票还不存在。
        if let slug = MavResolve.slug(ch.id), MavTicketStore.shared.get(slug: slug) == nil {
            setState(ch.id, .working(0.02))
            if await MavTicket.shared.ensure(slug: slug) == nil {
                throw Fail.m("这部这会儿取不到片源（借浏览器也没拿到清单）")
            }
        }
        guard let master = await masterURL(ch) else {
            throw Fail.m("这部没有可下的片源（磁力片不支持离线存）")
        }
        var subURL = master
        var text = try await Self.text(master)
        // **这部片要 4K 就下 4K（2026-12-31）**
        // 判据跟在线播放同一套：清单标了 `k4`、或全局 4K 开着、或 pickcode 在 4K 名单里。
        // 其余片照旧 1080 —— 一部省一半地方。
        let want4K = Prefs.cloud4K
            || ch.sources.contains { $0.k4 == true }
            || C115.want4K(for: master)
        if want4K { Diag.shared.add("离线下载按 4K 档存 · \(ch.name)") }
        // master → 挑一档（跟在线播放一样 1080P，一部省一半地方）
        if let v = C115.bestVariant(text, want4K: want4K) {
            subURL = Self.absolute(v, master)
            text = try await Self.text(subURL)
        }
        var media = Self.parse(text, base: subURL)
        // 有的源 master 里给的子清单本身还是 master（少见），再解一层
        if media.segs.isEmpty, let v = C115.bestVariant(text, want4K: want4K) {
            subURL = Self.absolute(v, subURL)
            text = try await Self.text(subURL)
            media = Self.parse(text, base: subURL)
        }
        guard !media.encrypted else { throw Fail.m("这条片源加密，存不了") }
        guard !media.segs.isEmpty else { throw Fail.m("清单里没有分片") }

        let all = media.inits + media.segs
        let dir = dirFor(ch.id)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let part = dir.appendingPathComponent("video.part")
        let final = dir.appendingPathComponent("video.m2ts")
        try? fm.removeItem(at: part)
        guard fm.createFile(atPath: part.path, contents: nil),
              let fh = try? FileHandle(forWritingTo: part) else {
            throw Fail.m("沙盒里写不进去（空间不够？）")
        }

        var done = 0
        let batch = 3              // 同时拉三片，顺序写：比一片一片快三倍，内存只多十几兆
        var i = 0
        while i < all.count {
            try Task.checkCancellation()
            let slice = Array(all[i..<min(i + batch, all.count)])
            let datas = try await withThrowingTaskGroup(of: (Int, Data).self) { g -> [(Int, Data)] in
                for (k, u) in slice.enumerated() {
                    g.addTask { () -> (Int, Data) in
                        let d = try await Self.data(u)
                        return (k, d)
                    }
                }
                var out: [(Int, Data)] = []
                for try await r in g { out.append(r) }
                return out.sorted { $0.0 < $1.0 }
            }
            for (_, d) in datas { fh.write(d) }
            done += slice.count
            i += batch
            let p = Double(done) / Double(max(all.count, 1))
            setState(ch.id, .working(min(0.995, p)))
        }
        fh.closeFile()

        try? fm.removeItem(at: final)
        try fm.moveItem(at: part, to: final)
        let size = ((try? fm.attributesOfItem(atPath: final.path))?[.size] as? NSNumber)?.intValue ?? 0
        guard size > 1_000_000 else { throw Fail.m("下下来的文件不完整") }
        return Entry(id: ch.id, name: ch.name, bytes: size, seconds: media.seconds,
                     at: Date().timeIntervalSince1970,
                     file: "\(Self.safe(ch.id))/video.m2ts")
    }

    /// 清单地址：云盘优先（登录态在包里），其次是 m3u8 直链
    private func masterURL(_ ch: ChannelDTO) async -> String? {
        for s in ch.sources {
            let raw = (s.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard raw.hasPrefix("c115:") else { continue }
            let list = await C115.playURLs(pickcode: String(raw.dropFirst(5)))
            if let u = list.first(where: { $0.contains(".m3u8") }) { return u }
            if let u = list.first { return u }
        }
        // **MissAV：优先用票据里那条清单地址。**
        // 片单里存的多半是旧 uuid（源站换过），拿它去下就是 403；票里的这条是刚才页面真在用的。
        if let slug = MavResolve.slug(ch.id), let t = MavTicketStore.shared.get(slug: slug) {
            return t.listURL
        }
        for s in ch.sources {
            let raw = (s.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.hasPrefix("http"), raw.contains("m3u8") { return raw }
        }
        return nil
    }

    // MARK: - 清单解析

    private static func parse(_ text: String, base: String) -> Media {
        let t = C115.normalize(text)
        var inits: [String] = []
        var segs: [String] = []
        var secs: Double = 0
        var enc = false
        var pending: Double = 0
        for raw in t.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-KEY") {
                if !line.contains("METHOD=NONE") { enc = true }
                continue
            }
            if line.hasPrefix("#EXT-X-MAP") {
                if let u = quoted(line, "URI") { inits.append(absolute(u, base)) }
                continue
            }
            if line.hasPrefix("#EXTINF:") {
                let v = line.dropFirst("#EXTINF:".count)
                let num = v.split(separator: ",").first.map(String.init) ?? ""
                pending = Double(num.trimmingCharacters(in: .whitespaces)) ?? 0
                continue
            }
            if line.hasPrefix("#") { continue }
            segs.append(absolute(line, base))
            secs += pending
            pending = 0
        }
        return Media(inits: inits, segs: segs, seconds: secs, encrypted: enc)
    }

    private static func quoted(_ line: String, _ key: String) -> String? {
        guard let r = line.range(of: "\(key)=\"") else { return nil }
        let rest = line[r.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[rest.startIndex..<end])
    }

    private static func absolute(_ u: String, _ base: String) -> String {
        let s = u.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("http") { return s }
        guard let b = URL(string: base) else { return s }
        return URL(string: s, relativeTo: b)?.absoluteString ?? s
    }

    // MARK: - 网络

    private static func request(_ url: String, timeout: Double) -> URLRequest? {
        guard let u = URL(string: url) else { return nil }
        var r = URLRequest(url: u)
        r.timeoutInterval = timeout
        // **155：请求头统一走中继那套。**
        // 115 要 Cookie + 专用 UA；MissAV 要浏览器 UA + 片源页 Referer + 票里的 cookie
        // （含 HttpOnly 的 cf_clearance）。这里以前只给 115 补头，别的地址发 `ZakaTV-iPad/1.0` ——
        // MissAV 的下载必然 403/挑战页，按钮点了只会转圈，153 干脆把这个区的下载禁了。
        // 现在两边一起走 `decorate`，按钮才是真能用的。
        PlaylistRelay.decorate(&r)
        return r
    }

    private static func once(_ url: String) async throws -> Data {
        guard let req = request(url, timeout: 25) else { throw Fail.m("地址不合法") }
        let (d, rsp) = try await URLSession.shared.data(for: req)
        if let h = rsp as? HTTPURLResponse, h.statusCode != 200 {
            throw Fail.m("HTTP \(h.statusCode)")
        }
        return d
    }

    private static func data(_ url: String) async throws -> Data {
        var last: Error = Fail.m("网络不通")
        for k in 0..<3 {
            do { return try await once(url) }
            catch {
                // 取消不能被当成「网络错」再去重试三轮
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                last = error
                if k < 2 { try await Task.sleep(nanoseconds: UInt64(600_000_000 * (k + 1))) }
            }
        }
        throw last
    }

    private static func text(_ url: String) async throws -> String {
        let d = try await data(url)
        guard let s = String(data: d, encoding: .utf8) else { throw Fail.m("清单读不出来") }
        return s
    }

    private static func reasonText(_ e: Error) -> String {
        if let f = e as? Fail { return f.msg }
        let ns = e as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet: return "没有网络"
            case NSURLErrorTimedOut: return "取片源超时"
            case NSURLErrorCancelled: return "已取消"
            default: return "网络错误 \(ns.code)"
            }
        }
        return (e.localizedDescription.isEmpty ? "没下成" : e.localizedDescription)
    }

    // MARK: - 账本

    private func dirFor(_ id: String) -> URL {
        root.appendingPathComponent(Self.safe(id), isDirectory: true)
    }

    private static func safe(_ id: String) -> String {
        let ok = id.map { c -> Character in
            if c.isLetter || c.isNumber || c == "_" || c == "-" { return c }
            return "_"
        }
        return String(ok)
    }

    private func remember(_ e: Entry) {
        onMain {
            self.states[e.id] = .done
            self.entries[e.id] = e
            self.saveIndex()
        }
    }

    private func cleanHalf(_ id: String) {
        try? fm.removeItem(at: dirFor(id))
    }

    private func dropJob(_ id: String) {
        lock.lock()
        jobs[id] = nil
        lock.unlock()
    }

    private func setState(_ id: String, _ s: State) {
        onMain {
            // 已经下好的片子不接受「进度覆盖」——并发点两下时别把 ✓ 抹掉
            if self.states[id] == .done, s.isWorking { return }
            self.states[id] = s
        }
    }

    private func onMain(_ f: @escaping () -> Void) {
        if Thread.isMainThread { f() } else { DispatchQueue.main.async(execute: f) }
    }

    private func loadIndex() {
        guard let d = try? Data(contentsOf: indexURL),
              let list = try? JSONDecoder().decode([Entry].self, from: d) else { return }
        var m: [String: Entry] = [:]
        for e in list {
            let u = root.appendingPathComponent(e.file)
            if fm.fileExists(atPath: u.path) { m[e.id] = e }
        }
        entries = m
    }

    private func saveIndex() {
        let list = Array(entries.values)
        guard let d = try? JSONEncoder().encode(list) else { return }
        try? d.write(to: indexURL)
    }
}
