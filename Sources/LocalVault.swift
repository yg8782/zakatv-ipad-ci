import Foundation
import AVFoundation
import Combine
#if canImport(UIKit)
import UIKit
#endif

/// 本地影片库（1.10.123 / 174）
///
/// **为什么要有这一层**
///
/// 用户要的是 115 里那份 3.8GB 的 4K 原档（14.8Mbps）。实测两条路都被 115 挡住：
/// 下载接口直接回 50028「文件大小超出限制，请使用115电脑端下载」，
/// 原档直链带 cookie、带 115 UA 一律 403 `no cookie`（VIP 也一样）。
/// App 里能拿到的最高画质只有 115 的在线转码档（3840×2160 / 7.5Mbps，约 1.43GB）。
///
/// 所以「真要看原档」只剩一条路：**在 115 电脑客户端下完 → 放进 iPad → App 直接播这个文件**。
/// 这一层就是那条路：不经转码、不经中继、不联网，画质就是文件本身的画质。
///
/// **收两种来源**
/// ① 文件选择器选中的外部位置（iCloud Drive / 其它 App 的目录）：
///    存 security-scoped 书签，下次点开还能打；文件被移走会明说，不会假装能播。
/// ② 「文件」App → 我的 iPad → ZakaTV 里放着的 mp4：
///    在 App 自己的沙盒里，不需要书签，进区自己出现（`UIFileSharingEnabled` 已在 Info.plist）。
///
/// **不拷贝文件**：3.8GB 拷一份就是双倍占地，用户装不下。只记路径 + 书签。

/// 编译期常量（跟主线程无关：封面视图在非主线程上下文初始化时也要读）
enum LocalVaultConst {
    static let groupId = "localv"
    static let idPrefix = "localv_"
    static let thumbPrefix = "localthumb:"
    static let exts: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "ts", "avi", "webm", "flv", "wmv", "mpg", "mpeg", "m2ts"
    ]
}

@MainActor
final class LocalVault: ObservableObject {

    static let shared = LocalVault()

    /// 这一区在左栏的 id（虚拟分区，不写进清单）
    nonisolated static var groupId: String { LocalVaultConst.groupId }
    /// 条目 id 前缀（`ChannelDTO.id` 用它区分来源，播放时分派到本机文件）
    nonisolated static var idPrefix: String { LocalVaultConst.idPrefix }
    /// 封面地址前缀：`localthumb:<文件名>` → 从沙盒缩略图目录读
    nonisolated static var thumbPrefix: String { LocalVaultConst.thumbPrefix }

    /// 认哪些扩展名（mp4/mov 是主力，其余顺手收着，播不动会明说）
    nonisolated static var exts: Set<String> { LocalVaultConst.exts }

    struct Entry: Codable, Identifiable, Equatable {
        var id: String
        /// 显示名（文件名去掉扩展名，点/下划线换成空格）
        var name: String
        /// 上次能用的绝对路径（书签解析失败时用它兜底）
        var path: String
        /// 外部文件的安全作用域书签；沙盒内的文件没有
        var bookmark: Data?
        var bytes: Int64
        var seconds: Double
        var addedAt: Double
        /// 缩略图文件名（沙盒 `thumbs/` 下）
        var thumb: String?
        /// 在 App 自己的 Documents 里（不需要书签）
        var inSandbox: Bool
    }

    @Published private(set) var entries: [Entry] = []
    /// 正在读取导入的这批（读时长 / 抽帧，大文件要几秒）
    @Published private(set) var importing = false
    @Published private(set) var tip: String = ""
    /// 每变一次就 +1，Store 的可见列表缓存靠它失效
    @Published private(set) var rev = 0

    private let fm = FileManager.default
    private let root: URL
    private let thumbDir: URL
    /// 正在持有的安全作用域（播放期间必须一直拿着，mpv 在后台读文件）
    private var scoped: [String: URL] = [:]
    private var cachedChannels: [ChannelDTO]?

    private var indexURL: URL { root.appendingPathComponent("index.json") }

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        root = base.appendingPathComponent("LocalVault", isDirectory: true)
        thumbDir = root.appendingPathComponent("thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)
        load()
    }

    // MARK: - 对外：有哪些片

    /// 卡片数据（按加入时间倒序，最新的排最前）
    var channels: [ChannelDTO] {
        if let c = cachedChannels { return c }
        let list = entries.sorted { $0.addedAt > $1.addedAt }.map { channel($0) }
        cachedChannels = list
        return list
    }

    /// 左栏那一行（**空库也要有**，用户得点进来才找得到导入按钮）
    var group: GroupDTO {
        GroupDTO(id: Self.groupId, name: "📁 本地影片", channels: channels)
    }

    func has(_ id: String) -> Bool {
        id.hasPrefix(Self.idPrefix) && entries.contains { $0.id == id }
    }

    func entry(_ id: String) -> Entry? { entries.first { $0.id == id } }

    /// 缩略图（走 sandbox 目录，不联网）
    /// nonisolated：封面视图在非主线程上下文里初始化时也要能读
    nonisolated static func thumbImage(_ fn: String) -> UIImage? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let u = base.appendingPathComponent("LocalVault/thumbs/\(fn)")
        return UIImage(contentsOfFile: u.path)
    }

    private func channel(_ e: Entry) -> ChannelDTO {
        var c = ChannelDTO(id: e.id, name: e.name)
        // 这条源只是标记「本机文件」，播放时由 `playURL` 换成真实路径；
        // 也顺手让 `isEmptyChannel` 认得出它不是空台。
        c.sources = [SrcDTO(url: "localv:\(e.id)", label: "本机文件")]
        c.cover = e.thumb.map { LocalVaultConst.thumbPrefix + $0 }
        c.note = Self.note(e)
        return c
    }

    private static func note(_ e: Entry) -> String {
        var parts: [String] = ["本机文件"]
        if e.seconds > 1 { parts.append(clock(e.seconds)) }
        if e.bytes > 0 { parts.append(size(e.bytes)) }
        return parts.joined(separator: " · ")
    }

    nonisolated static func clock(_ s: Double) -> String {
        let t = Int(s.rounded())
        let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec)
                     : String(format: "%d:%02d", m, sec)
    }

    nonisolated static func size(_ b: Int64) -> String {
        let gb = Double(b) / 1_073_741_824
        if gb >= 1 { return String(format: "%.2f GB", gb) }
        return String(format: "%.0f MB", Double(b) / 1_048_576)
    }

    // MARK: - 导入

    /// 从文件选择器选的这一批收进库（可以多选，也可以直接选文件夹）
    func add(urls: [URL]) async {
        guard !urls.isEmpty else { return }
        importing = true

        // **选目录的先展开（1.10.135 / 186）。**
        //
        // 用户原话：「本地导入打开文件夹不显示视频」——他选的是整个文件夹。
        // 以前这里拿到的每个 URL 都直接丢给 `absorb`，而 `absorb` 第一步按扩展名把关，
        // 目录没有扩展名 → `.failed("不是视频格式")`，于是「导进来了、一部都没有」，
        // 提示还只有一句「没导进来：xxx（不是视频格式）」。
        // 现在：目录就地展开（含子文件夹），里面的视频逐个收；一个都没有时明说清楚。
        var files: [URL] = []
        var emptyFolders: [String] = []
        // 目录的外部权限要**持到整批 absorb 跑完**才松：
        // 展开完就 stop 的话，子文件再读会「没有读取权限」（iCloud / 网盘目录最容易中）。
        var scopedDirs: [(URL, Bool)] = []
        defer { for (d, s) in scopedDirs where s { d.stopAccessingSecurityScopedResource() } }

        for u in urls {
            let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDir {
                scopedDirs.append((u, u.startAccessingSecurityScopedResource()))
                let got = expandFolder(u)
                Diag.shared.add("本地影片 · 文件夹「\(u.lastPathComponent)」里找到 \(got.count) 个视频")
                if got.isEmpty { emptyFolders.append(u.lastPathComponent) }
                files.append(contentsOf: got)
            } else {
                files.append(u)
            }
        }

        guard !files.isEmpty else {
            importing = false
            if emptyFolders.isEmpty {
                tip = "没有可导入的新文件"
            } else {
                let names = emptyFolders.prefix(2).joined(separator: "、")
                tip = "「\(names)」里没找到视频（支持 mp4 / mov / mkv / ts）"
            }
            Diag.shared.add("本地影片 · \(tip)")
            return
        }

        tip = "正在读取 \(files.count) 个文件…"
        var ok = 0
        var failed: [String] = []
        for u in files {
            let r = await absorb(u)
            switch r {
            case .added: ok += 1
            case .duplicate: break
            case .failed(let why): failed.append("\(u.lastPathComponent)（\(why)）")
            }
        }
        importing = false
        tips(ok: ok, failed: failed)
    }

    /// 把一个目录（含子目录，最深 5 层）里的视频全找出来（1.10.135 / 186）。
    ///
    /// 现场：用户把一整季按文件夹下好，放进「文件」App，点导入时选的是那个文件夹。
    /// 老逻辑只认文件，目录直接判失败 —— 这就是「打开文件夹不显示视频」。
    private func expandFolder(_ dir: URL) -> [URL] {
        // 权限由 `add` 统一持有到整批导完，这里不再自己 start/stop
        var out: [URL] = []
        let keys: Set<URLResourceKey> = [.isRegularFileKey]
        if let en = fm.enumerator(at: dir,
                                  includingPropertiesForKeys: Array(keys),
                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            while let u = en.nextObject() as? URL {
                // 再深就是在往里挖别人的备份目录了，五层够放「剧名/季/集」
                if en.level > 5 { en.skipDescendants(); continue }
                guard Self.exts.contains(u.pathExtension.lowercased()) else { continue }
                if (try? u.resourceValues(forKeys: keys).isRegularFile) == true {
                    out.append(u)
                }
            }
        }
        // 按文件名排：剧集按集号顺，不会每次导入顺序乱跳
        return out.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    private enum Absorb { case added, duplicate, failed(String) }

    private func absorb(_ rawURL: URL) async -> Absorb {
        // **复制模式（`asCopy: true`）的副本要搬走（1.10.129 / 181）。**
        //
        // 系统选择器在 asCopy 模式下给我们的是一份放在 App `tmp/` 里的副本。
        // tmp 由系统随时清理（内存紧张、重启、几天后），直接登记这个路径的结果就是
        // 「今天导进来能播，明天点开是空的」。搬进 Documents 才留得住，
        // 而且放在 Documents/Videos 下，用户在「文件」App → 我的 iPad → ZakaTV 里还能自己管理。
        let url = adoptCopy(rawURL)
        let ext = url.pathExtension.lowercased()
        guard Self.exts.contains(ext) else { return .failed("不是视频格式") }
        let inBox = isInsideDocuments(url)
        let started = inBox ? false : url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        // iCloud 上「只在云端」的文件要等系统下下来，这一下读不到就先等等，
        // 别急着报「读不到」——用户看到的会是「明明选了却没导进来」。
        if !fm.isReadableFile(atPath: url.path) {
            // 最多等 20 秒（网速慢的 4K 原档也就这量级），每 0.3 秒探一次
            for _ in 0..<66 {
                if fm.isReadableFile(atPath: url.path) { break }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        guard fm.isReadableFile(atPath: url.path) else {
            return .failed(started ? "还在云端没下到本机（先在「文件」里点一下下载）" : "没有读取权限")
        }
        let path = url.path
        // 同一份文件又选了一次：不重复摆一张卡
        if entries.contains(where: { $0.path == path }) { return .duplicate }
        let attrs = try? fm.attributesOfItem(atPath: path)
        let bytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let (sec, img) = await probe(url)
        var e = Entry(id: Self.makeID(prefix: inBox ? "localv_doc_" : "localv_bk_", path: path),
                      name: Self.cleanName(url),
                      path: path,
                      bookmark: nil,
                      bytes: bytes,
                      seconds: sec,
                      addedAt: Date().timeIntervalSince1970,
                      thumb: nil,
                      inSandbox: inBox)
        if !inBox {
            e.bookmark = try? url.bookmarkData(options: [],
                                              includingResourceValuesForKeys: nil,
                                              relativeTo: nil)
        }
        if let img { e.thumb = saveThumb(img, id: e.id) }
        entries.append(e)
        return .added
    }

    /// 复制模式交来的临时副本 → 搬进 Documents/Videos（见 `absorb` 开头那段）。
    /// 搬不动就原样返回：能播一次也比直接拒了好。
    private func adoptCopy(_ url: URL) -> URL {
        // 已经在 Documents 里的（用户自己拷进「文件」App 的那种）不用搬
        if isInsideDocuments(url) { return url }
        // 只搬系统临时目录里的副本；别的外部路径（iCloud / 网盘原地打开）留给书签那条路
        guard url.path.contains("/tmp/") else { return url }
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return url }
        let dir = docs.appendingPathComponent("Videos", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var dst = dir.appendingPathComponent(url.lastPathComponent)
        // 重名不覆盖：加 (2)、(3)…
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var i = 2
        while fm.fileExists(atPath: dst.path) {
            let name = ext.isEmpty ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)"
            dst = dir.appendingPathComponent(name)
            i += 1
        }
        do {
            try fm.moveItem(at: url, to: dst)
            Diag.shared.add("本地影片 · 副本已存进 App 目录 · \(dst.lastPathComponent)")
            return dst
        } catch {
            Diag.shared.add("本地影片 · 副本没能搬进 App 目录（\(error.localizedDescription)）· 先按临时路径收")
            return url
        }
    }

    private func tips(ok: Int, failed: [String]) {
        if ok == 0 && failed.isEmpty {
            tip = "没有可导入的新文件"
        } else if failed.isEmpty {
            tip = "已导入 \(ok) 部"
        } else if ok == 0 {
            tip = "没导进来：" + failed.prefix(2).joined(separator: "、")
        } else {
            tip = "已导入 \(ok) 部；\(failed.count) 部没成：" + failed.prefix(2).joined(separator: "、")
        }
        if ok > 0 { bump() }
        Diag.shared.add("本地影片 · \(tip)")
    }

    /// 读时长 + 抽一张封面（读不动不算失败：能播就行，卡片用占位图）
    private func probe(_ url: URL) async -> (Double, UIImage?) {
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true
        ])
        var secs: Double = 0
        if let d = try? await asset.load(.duration) {
            let s = CMTimeGetSeconds(d)
            if s.isFinite, s > 0, s < 60 * 60 * 24 { secs = s }
        }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 720, height: 720)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        let at = secs > 60 ? min(secs * 0.12, 90) : max(secs * 0.3, 0.5)
        var img: UIImage?
        if let got = try? await gen.image(at: CMTime(seconds: at, preferredTimescale: 600)) {
            img = UIImage(cgImage: got.image)
        }
        return (secs, img)
    }

    private func saveThumb(_ img: UIImage, id: String) -> String? {
        guard let d = img.jpegData(compressionQuality: 0.82) else { return nil }
        let fn = "\(id).jpg"
        do {
            try d.write(to: thumbDir.appendingPathComponent(fn), options: .atomic)
            return fn
        } catch {
            return nil
        }
    }

    // MARK: - 沙盒里已有的一批（文件 App 放进来的）

    /// 扫一遍「文件」→ 我的 iPad → ZakaTV（= App 的 Documents）。
    /// 只扫两层，跳过 Offline（那是下载专区，自己有一套账，别重复摆）。
    func rescanDocuments() async {
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        var found: [URL] = []
        let keys: [URLResourceKey] = [.isRegularFileKey]
        if let en = fm.enumerator(at: docs, includingPropertiesForKeys: keys,
                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            while let u = en.nextObject() as? URL {
                let p = u.path
                if p.contains("/Offline/") || p.contains("/.") { continue }
                guard Self.exts.contains(u.pathExtension.lowercased()) else { continue }
                if (try? u.resourceValues(forKeys: Set(keys)).isRegularFile) == true {
                    found.append(u)
                }
                // **185 起不再卡「只往下一层」。**
                // 用户把剧集按文件夹放：Documents/剧名/第一季/01.mp4 是第 3 层，
                // 老判断 `level > 2` 直接跳过 → 打开本地区一部都没有（「文件夹不显示视频」）。
                // 放到 6 层，跳的还是隐藏文件和包，不会去翻下载专区和别人的目录。
                if en.level > 6 { en.skipDescendants() }
            }
        }
        guard !found.isEmpty else { return }
        var changed = false
        for u in found {
            if entries.contains(where: { $0.path == u.path }) { continue }
            if case .added = await absorb(u) { changed = true }
        }
        if changed {
            tip = "在「文件」里找到 \(found.count) 部影片，已加入"
            bump()
        }
    }

    // MARK: - 播放用地址

    /// 拿到能交给播放内核的地址（外部文件会顺手拿到安全作用域，**播放期间不能松**）
    func playURL(_ id: String) -> URL? {
        guard let e = entry(id) else { return nil }
        var target: URL?
        if !e.inSandbox, let bm = e.bookmark {
            var stale = false
            if let r = try? URL(resolvingBookmarkData: bm, options: [.withoutUI],
                                relativeTo: nil, bookmarkDataIsStale: &stale) {
                target = r
                if stale {
                    // 文件还在、只是书签过期：当场换一张新的存回去
                    if let nb = try? r.bookmarkData(options: [],
                                                    includingResourceValuesForKeys: nil,
                                                    relativeTo: nil) {
                        if let i = entries.firstIndex(where: { $0.id == id }) {
                            entries[i].bookmark = nb
                            entries[i].path = r.path
                            save()
                        }
                    }
                }
            }
        }
        if target == nil, fm.fileExists(atPath: e.path) {
            target = URL(fileURLWithPath: e.path)
        }
        guard let u = target, fm.isReadableFile(atPath: u.path) else { return nil }
        if !e.inSandbox, scoped[id] == nil {
            if u.startAccessingSecurityScopedResource() { scoped[id] = u }
        }
        return u
    }

    /// 播放结束 / 换片时松手
    func endAccess(_ id: String) {
        if let u = scoped.removeValue(forKey: id) {
            u.stopAccessingSecurityScopedResource()
        }
    }

    // MARK: - 删

    /// 从库里移除（**不删源文件**：那是用户自己的片子，挪走了就找不回来）
    func remove(_ id: String) {
        endAccess(id)
        if let e = entry(id), let t = e.thumb {
            try? fm.removeItem(at: thumbDir.appendingPathComponent(t))
        }
        entries.removeAll { $0.id == id }
        tip = "已从列表移除（文件本身没动）"
        bump()
    }

    // MARK: - 落盘

    private func load() {
        guard let d = try? Data(contentsOf: indexURL),
              let list = try? JSONDecoder().decode([Entry].self, from: d) else { return }
        entries = list
    }

    private func save() {
        guard let d = try? JSONEncoder().encode(entries) else { return }
        try? d.write(to: indexURL, options: .atomic)
    }

    private func bump() {
        cachedChannels = nil
        rev &+= 1
        objectWillChange.send()
        save()
    }

    // MARK: - 小工具

    private func isInsideDocuments(_ u: URL) -> Bool {
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        return u.path.hasPrefix(docs.path)
    }

    /// 稳定 id：同一个路径每次算出同一个值（用 hashValue 会每次启动都变，卡片会重复）
    private static func makeID(prefix: String, path: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in path.utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        return prefix + String(h, radix: 16)
    }

    /// 文件名当片名：去掉扩展名，点/下划线换空格，多空格合一
    private static func cleanName(_ u: URL) -> String {
        var n = u.deletingPathExtension().lastPathComponent
        n = n.replacingOccurrences(of: "_", with: " ")
             .replacingOccurrences(of: ".", with: " ")
        while n.contains("  ") { n = n.replacingOccurrences(of: "  ", with: " ") }
        n = n.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? "未命名影片" : n
    }
}
