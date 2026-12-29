import Foundation

/// 新片自动更新（1.10.70 / 121）
///
/// 用户提的两件事：
///  · 「我往 115 网盘各区文件夹新更新的片子在对应区怎么没有更新按钮」→ 各区顶部给一个「新片更新」按钮；
///  · 「115 网盘那个更新也是自动的」→ App 每天自动扫一遍（启动后超过 24 小时就扫），
///    新片直接并进对应区。
///
/// 只走一条现成的路：115 的 `/files` 列表接口（Cookie 就是包里内置那四个，和播放在用同一套）。
/// 扫到的新片存成本机一份 overlay（UserDefaults），不改线上清单、也不动包内清单 ——
/// 等线上清单自己也收进这批片（同一个 pickcode）时自动去重，不会出现两条。
enum AutoUpdate {
    /// 区 id → 115 文件夹 cid（各区自己的文件夹，2026-12-27 用 115 根目录列表核对过）
    static let zoneFolders: [String: String] = [
        "vmg_b_blacked_raw": "3592422414476117811",
        "vmg_b_blacked": "3592422434214512548",
        "vmg_b_tushy_raw": "3592422454103902204",
        "vmg_b_tushy": "3592422474261726308",
        "vmg_b_deeper": "3592422494067229898",
        "vmg_b_vixen": "3592422513713349919",
        "vmg_b_milfy": "3592422533770511753",
        "vmg_b_wifey": "3592422553802507758",
        "vmg_b_slayed": "3592592432752141912",
        "vmg_a_melissa_stratton": "3592422574606255688",
        "vmg_a_sophia_locke": "3592422594378204814",
        "vmg_a_angel_youngs": "3592422614032713445",
        "vmg_a_jessi_rae": "3592422634047931890",
        "vmg_a_lexi_luna": "3592422653928932956",
        "vmg_a_savvy_suxx": "3592422673835099883",
        "vmg_a_amber_moore": "3592422694043256457",
        "vmg_a_penny_barber": "3592422719838226221",
        // 122 新加的 5 位女优区（115 根目录下各自的文件夹）
        "vmg_a_isa_bella": "3593657824883770398",
        "vmg_a_ambar_lapiedra": "3593657845066761323",
        "vmg_a_nicole_vaunt": "3593657864998094023",
        "vmg_a_bonni_gee": "3593657885827007824",
        "vmg_a_azul_hermosa": "3593657906085496286",
        "vmg_a_ella_reese": "3593721140922549823",
        "ltx_nomosaic": "3566307057353099133",
        "cn_4k": "3569457472529762235",
    ]

    static let lastRunKey = "zaka.auto.lastrun.v121"
    private static let storeKey = "zaka.auto.zones.v121"
    private static let maxNewPerZone = 30

    private static let lock = NSLock()

    /// 本机已并进各区的新片（区 id → 条目）
    private static var added: [String: [ChannelDTO]] = {
        guard let d = UserDefaults.standard.data(forKey: storeKey),
              let m = try? JSONDecoder().decode([String: [ChannelDTO]].self, from: d) else { return [:] }
        return m
    }()

    static func loadAll() -> [String: [ChannelDTO]] {
        lock.lock(); defer { lock.unlock() }
        return added
    }

    private static func persistLocked() {
        if let d = try? JSONEncoder().encode(added) {
            UserDefaults.standard.set(d, forKey: storeKey)
        }
    }

    private static let videoExts: Set<String> = ["mp4", "mkv", "ts", "mov", "m4v", "avi", "wmv", "flv"]

    private static func isVideo(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return videoExts.contains(ext)
    }

    /// 按番号拼 DMM 封面直图（134）。
    ///
    /// 用户问：「LTX 区一共 951 部，为什么有封面的只有原来的 891 部，新加入的片子全都没封面？」
    /// 因为那 891 部是包内清单里的（封面已经打进包里），而这批新片是 App 自己扫 115
    /// 文件夹**临时并进来的**，清单里根本没有它们，自然也没有内置封面。
    ///
    /// 这里按番号去 DMM 取直图当远程兜底。规则跟服务器上跑过的
    /// `daily/fetch_dmm_covers.py` 一致（抽 40 个番号命中 29 个，约七成）：
    /// 只走 `mono/movie/adult` 这条老路径（`digital/video` 一律回占位图），
    /// cid 是「厂牌字母 + 5 位数字」（ssis-992 → ssis00992）。
    /// 取不到就保持 nil —— 列表会显示片名卡片，不会是一块黑。
    static func dmmCover(_ file: String) -> String? {
        let s = (file as NSString).deletingPathExtension.lowercased()
        guard let re = try? NSRegularExpression(pattern: "^[\\[\\(\\s]*([a-z]{2,6})[-_ ]?(\\d{2,6})") else {
            return nil
        }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 3 else { return nil }
        let pre = ns.substring(with: m.range(at: 1))
        var num = ns.substring(with: m.range(at: 2))
        while num.count < 5 { num = "0" + num }
        let cid = pre + num
        return "https://pics.dmm.co.jp/mono/movie/adult/\(cid)/\(cid)pl.jpg"
    }

    private static func makeChannel(pc: String, file: String, idx: Int) -> ChannelDTO {
        let ns = file as NSString
        let title = ns.deletingPathExtension
        let note = "115 新片 · \(ns.pathExtension.uppercased())"
        // added 给负数：点播区「最近更新」排序里它排在所有老片前面（越新越靠前）
        return ChannelDTO(id: "c115n_" + pc,
                          name: title,
                          note: note,
                          sources: [SrcDTO(url: "c115:" + pc, label: "115 云盘 · 新片", verified: true)],
                          cover: nil,
                          coverRemote: dmmCover(file),
                          added: -(idx + 1))
    }

    /// 读 115 一个目录的一页（只取文件；文件夹没有 s 字段，跳过）
    private static func listFolder(cid: String, offset: Int, limit: Int) async -> [(name: String, pc: String)] {
        let urlStr = "https://webapi.115.com/files?aid=1&cid=\(cid)&show_dir=1&limit=\(limit)&offset=\(offset)&natsort=1"
        guard let u = URL(string: urlStr) else { return [] }
        var req = URLRequest(url: u)
        req.timeoutInterval = 12
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue(C115.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        req.setValue(C115.cookie, forHTTPHeaderField: "Cookie")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let rows = (root["data"] as? [[String: Any]]) ?? []
        var out: [(name: String, pc: String)] = []
        for r in rows {
            let name = (r["n"] as? String) ?? ""
            let pc = (r["pc"] as? String) ?? (r["pick_code"] as? String) ?? ""
            guard r["s"] != nil, !pc.isEmpty, !name.isEmpty else { continue }
            out.append((name, pc))
        }
        return out
    }

    /// 扫一个区：拉 115 文件夹前两页，挑出没见过、没并过的视频文件，并进本机 overlay。
    /// - existing: 这个区线上清单里已有的 pickcode（去重用）
    /// - completion: 这次新加了几条（主线程回调）
    static func scan(zone: String, existing: Set<String>, completion: @escaping (Int) -> Void) {
        guard let cid = zoneFolders[zone] else { completion(0); return }
        Task.detached(priority: .utility) {
            var seen = existing
            lock.lock()
            let old = added[zone] ?? []
            lock.unlock()
            for c in old {
                for s in c.sources {
                    if let u = s.url, u.hasPrefix("c115:") { seen.insert(String(u.dropFirst(5))) }
                }
            }
            var fresh: [ChannelDTO] = []
            for page in 0..<2 {
                let rows = await listFolder(cid: cid, offset: page * 100, limit: 100)
                if rows.isEmpty { break }
                for r in rows {
                    guard isVideo(r.name), !seen.contains(r.pc) else { continue }
                    seen.insert(r.pc)
                    fresh.append(makeChannel(pc: r.pc, file: r.name, idx: fresh.count))
                    if fresh.count >= maxNewPerZone { break }
                }
                if fresh.count >= maxNewPerZone || rows.count < 100 { break }
            }
            if !fresh.isEmpty {
                lock.lock()
                let cur = added[zone] ?? []
                added[zone] = fresh + cur
                persistLocked()
                lock.unlock()
            }
            let n = fresh.count
            DispatchQueue.main.async { completion(n) }
        }
    }
}
