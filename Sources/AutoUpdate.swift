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
        // 2026-12-30：这个 cid 之前写错了一位（3592592… → 3592582…），拿它扫出来的是**另一个文件夹**
        // 里的 134 部国产片（精东/麻豆那批），一旦并进 SLAYED 区就是一堆不相干的片。
        // 已按 115 根目录核对改正；SLAYED 里是 40 个子文件夹、视频在子层，直读这一层拿不到新片，
        // 所以这区现在扫不出新片（不会塞错东西），也不再往别的区乱并。
        "vmg_b_slayed": "3592582432752141912",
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
    /// 每个区一次最多并入多少部新片（1.10.103 / 154：30 → 200）
    ///
    /// 用户原话：「这个区我不是说了加新加入的片子951部吗？你怎么老算原来的891部」
    /// 差的那 60 部不是没扫到，是**扫到了也只让进 30 部**：LTX 区 891 内置 + 60 新片 = 951，
    /// 上限卡在 30，永远停在 921。现在放到 200，一次扫描就能把 LTX 那 60 部全并进来。
    /// 扫描本身还是「没见过的才加」，重复跑不会重复并入。
    private static let maxNewPerZone = 200

    private static let lock = NSLock()

    /// 本机已并进各区的新片（区 id → 条目）
    private static var added: [String: [ChannelDTO]] = {
        guard let d = UserDefaults.standard.data(forKey: storeKey),
              let m = try? JSONDecoder().decode([String: [ChannelDTO]].self, from: d) else { return [:] }
        // 137：老本机数据里的封面还是 mono/movie/adult 那条（现在一律占位图），
        // 读出来的时候就地换成 digital/video，免得升级后还挂着「NOW PRINTING」。
        // 注：**不能在遍历 m 的同时往 m 里写**（字典边遍历边改会崩），重建一份。
        var out: [String: [ChannelDTO]] = [:]
        for (k, list) in m {
            out[k] = list.map { c in
                var x = c
                x.coverRemote = fixCoverPath(c.coverRemote)
                return x
            }
        }
        return out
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
        guard let cid = dmmCID(file) else { return nil }
        // **137：路径要写 `digital/video`。**
        // 137 实测：`mono/movie/adult` 这条老路径现在对**所有** cid 都 302 到
        // `pics.dmm.com/mono/noimage/now_printing.jpg`（2732 字节）—— 就是用户截图里
        // 那两张「NOW PRINTING」。换成 `digital/video` 后真图直接 200
        // （ssis00992 → 147804 字节、snos00334 → 147965、ipzz00001 → 205332），
        // 没有的才 302 到 now_printing。所以路径对了，判活就只剩一件事：
        // 看最终落到的是不是那张占位图（见 probeCover）。
        return "https://pics.dmm.co.jp/digital/video/\(cid)/\(cid)pl.jpg"
    }

    /// 文件名 → DMM 的 cid（`ssis-992` → `ssis00992`）。
    private static func dmmCID(_ file: String) -> String? {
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
        return pre + num
    }

    /// 这张 DMM 封面是**真的**还是那张 NOW PRINTING 占位图（137）。
    ///
    /// 占位图也是 HTTP 200、也是一张正常 JPEG，光看状态码分不出来 ——
    /// 判据只有一条：**跟随 302 之后落在哪个地址**。
    /// 真图停在 `pics.dmm.co.jp/digital/video/<cid>/<cid>pl.jpg`，
    /// 占位图落到 `pics.dmm.com/mono/noimage/now_printing.jpg`（或 imgsrc.dmm.com/…/now_printing.jpg）。
    private static func probeCover(_ urlStr: String) async -> Bool {
        guard let u = URL(string: urlStr) else { return false }
        var req = URLRequest(url: u)
        req.timeoutInterval = 8
        req.setValue("Mozilla/5.0 (iPad; CPU OS 17_1 like Mac OS X) AppleWebKit/605.1.15 "
                     + "(KHTML, like Gecko) Version/17.1 Mobile/15E148 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.dmm.co.jp/", forHTTPHeaderField: "Referer")
        // 只要头，不要那 150KB 图
        req.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return false }
        let fin = (resp.url?.absoluteString ?? "").lowercased()
        if fin.contains("now_printing") || fin.contains("noimage") { return false }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return code == 200 || code == 206
    }

    /// 一批新片：把封面是占位图的挑掉（置 nil → 列表显示片名卡，不是一张假海报）。
    /// 并发 4 个，30 部大约 5 秒；这一步在 scan 里是**写入之前**做的，所以不会闪一下占位图。
    private static func verifyCovers(_ list: [ChannelDTO]) async -> [ChannelDTO] {
        guard !list.isEmpty else { return list }
        var out: [ChannelDTO] = []
        out.reserveCapacity(list.count)
        var i = 0
        while i < list.count {
            let batch = Array(list[i..<min(i + 4, list.count)])
            let res = await withTaskGroup(of: (Int, ChannelDTO).self) { g -> [(Int, ChannelDTO)] in
                for (j, ch) in batch.enumerated() {
                    g.addTask {
                        var c = ch
                        if let cr = ch.coverRemote, await probeCover(cr) == false {
                            c.coverRemote = nil
                        }
                        return (j, c)
                    }
                }
                var r: [(Int, ChannelDTO)] = []
                for await x in g { r.append(x) }
                return r.sorted { $0.0 < $1.0 }
            }
            out.append(contentsOf: res.map { $0.1 })
            i += 4
        }
        return out
    }

    /// 把以前存下来的封面地址换成新路径（老数据是 mono/movie/adult，一律占位图）。
    private static func fixCoverPath(_ u: String?) -> String? {
        guard let u, !u.isEmpty else { return nil }
        if u.contains("/mono/movie/adult/") {
            return u.replacingOccurrences(of: "/mono/movie/adult/", with: "/digital/video/")
        }
        return u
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
                // 137：写入之前先把封面判一遍活。DMM 对没有图的番号一律 302 到
                // NOW PRINTING 占位图（用户截图里那两张），占位图宁可不要 ——
                // 显示片名卡，比显示一张假海报强。
                let ok = await verifyCovers(fresh)
                lock.lock()
                let cur = added[zone] ?? []
                added[zone] = ok + cur
                persistLocked()
                lock.unlock()
            }
            let n = fresh.count
            DispatchQueue.main.async { completion(n) }
        }
    }

    /// 137：把本机已经存下来的封面再判一遍（老数据里可能挂着 NOW PRINTING 占位图）。
    ///
    /// 结论记在内存 + UserDefaults 里，同一张图不会每次启动都去问一遍。
    /// 判失败只做一件事：把 `coverRemote` 置 nil —— 打开时显示片名卡，不会是一张假海报。
    /// 限一批（默认 240 条）跑，剩下的下次启动接着判，免得一次把网络占满。
    static func revalidateCovers(limit: Int = 240) {
        Task.detached(priority: .background) {
            let snap = loadAll()
            var items: [(id: String, url: String)] = []
            for (_, list) in snap {
                for c in list {
                    if let cr = c.coverRemote, !cr.isEmpty { items.append((c.id, cr)) }
                }
            }
            guard !items.isEmpty else { return }
            if items.count > limit { items = Array(items.prefix(limit)) }
            var bad = Set<String>()
            var i = 0
            while i < items.count {
                let batch = Array(items[i..<min(i + 6, items.count)])
                // 注意：任务组内部的结果要先收回来再由外面处理 ——
                // 在 group 的 body 里直接改外面这个 `bad` 属于并发写同一个变量，编译不过。
                let res = await withTaskGroup(of: (String, Bool).self) { g -> [(String, Bool)] in
                    for it in batch {
                        g.addTask { (it.id, await probeCover(it.url)) }
                    }
                    var r: [(String, Bool)] = []
                    for await x in g { r.append(x) }
                    return r
                }
                for (id, ok) in res where !ok { bad.insert(id) }
                i += 6
            }
            guard !bad.isEmpty else { return }
            lock.lock()
            // 同样不能在遍历 `added` 的同时往里写
            var fixed: [String: [ChannelDTO]] = [:]
            for (z, list) in added {
                fixed[z] = list.map { c in
                    var x = c
                    if bad.contains(c.id) { x.coverRemote = nil }
                    return x
                }
            }
            added = fixed
            persistLocked()
            lock.unlock()
            Diag.shared.add("封面判活 · 剔掉 \(bad.count) 张占位图（DMM 的 NOW PRINTING）")
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .zakaCoversCleaned, object: nil)
            }
        }
    }
}

extension Notification.Name {
    /// 本机新片封面判活完成（列表可以重读一遍，把占位图换回片名卡）
    static let zakaCoversCleaned = Notification.Name("zaka.covers.cleaned.v137")
}
