import Foundation
import UIKit
import WebKit
import Combine

extension Notification.Name {
    /// 封面自愈成功一张（视图收到后重读本机图）。object 是片 id。
    static let coverHealed = Notification.Name("ZakaCoverHealed")
}

/// 封面自愈（1.10.98 / 149）
///
/// 用户选的是「App 内自愈，走我设备的网络按番号取」这条路（原话：选①）。
///
/// 为什么必须在 App 里做：出问题的这批封面（女优区那 177 张）要从片源站拿官方图，
/// 而片源站和它的图床都按出口 IP / Referer 拦。实测部署机那条出口：
/// `missav.live` 回 CF 拦截页（403），图床回 `AccessDenied`（阿里云 OSS 403），
/// 服务器上重抓这条路是死的。真机上用户的网络是通的（他日志里 `c.surrit.com`
/// 直连预检 200、跑完还带 `cf-cache-status: HIT`），所以只有 **App 自己按番号去页面取**
/// 才拿得到 —— 这就是这一版做的事。
///
/// 取图分三步（**注意：这批是欧美片，没有日本那种番号** —— 走的是片名，不是番号）：
/// 1. 开一个**真 WKWebView**（跟片源重新解析那条同款，不进视图层级）跑片源页。
///    地址由**片名**拼：`Blacked 25 12 14 Angel Youngs` → `/cn/blacked-25-12-14-angel-youngs`；
///    拼不中就打站内搜索 `/cn/search/Blacked 25 12 14 Angel Youngs`，
///    在结果里按「片期（25 12 14）+ 厂牌 + 演员名」命中数挑那一条。
/// 2. 页面里读 `og:image`，没有就翻 `img`：**只认尺寸够大的**（宽 ≥ 260、高 ≥ 180、
///    比例 0.5~2.3），站点图标、横幅、占位图一律进不来。
/// 3. 带 Referer + 页面 cookie 把图下载下来，**再验一遍**（解析得动、够大、形状对），
///    重编码成 720 宽 JPEG 存本机 —— 之后这个区不再联网，滚多快都有图。
///
/// 只补「同一个区里多部片共用同一张图」的那些（名单 `Resources/cover_heal.json`），
/// 不全区重抓：一个区一百多部，逐部开浏览器就是几十分钟，没必要。
///
/// 顺带分清两条来源，别混：
/// - **女优区（vmg_a_*，欧美片）**：没有番号。按片名拼页面地址 + 站内搜索，走这套。
/// - **LTX（日本片）**：有真番号，走 DMM 直图；那批 149 版里已经直接换进包了，不进这里。
final class CoverHeal: ObservableObject {
    static let shared = CoverHeal()

    // MARK: - 设置页直接读的进度

    @Published private(set) var running = false
    @Published private(set) var doneCount = 0
    @Published private(set) var totalCount = 0
    @Published private(set) var okCount = 0
    @Published private(set) var line = ""

    // MARK: - 内部状态

    private let root: URL
    private let lock = NSLock()
    private var mem: [String: UIImage] = [:]
    private var needs: Set<String> = []
    private var okIDs: Set<String> = []
    private var failAt: [String: Double] = [:]
    private var booted = false
    private var stopFlag = false

    private let okKey = "coverheal.ok.v1"
    private let failKey = "coverheal.fail.v1"

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        root = base.appendingPathComponent("cover_heal", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    // MARK: - 启动装载

    /// 读名单 + 已补好的图进内存。**只做一次**（耗时几十毫秒，别每次滚列表都读盘）。
    func bootstrap() {
        lock.lock()
        if booted { lock.unlock(); return }
        booted = true
        lock.unlock()

        let ids = UserDefaults.standard.stringArray(forKey: okKey) ?? []
        let fails = UserDefaults.standard.dictionary(forKey: failKey) ?? [:]
        var f: [String: Double] = [:]
        for (k, v) in fails {
            if let n = v as? Double { f[k] = n }
            else if let i = v as? Int { f[k] = Double(i) }
        }
        let need = Self.loadHealList()

        var loaded: [String: UIImage] = [:]
        for id in ids {
            let p = diskURL(id).path
            if let img = UIImage(contentsOfFile: p) { loaded[id] = img }
        }

        lock.lock()
        needs = need
        okIDs = Set(ids.filter { loaded[$0] != nil })
        mem = loaded
        failAt = f
        lock.unlock()
    }

    /// 包里那份名单：区 id → 需要自愈的片 id 数组
    private static func loadHealList() -> Set<String> {
        guard let u = Bundle.main.url(forResource: "cover_heal", withExtension: "json"),
              let d = try? Data(contentsOf: u),
              let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let zones = obj["zones"] as? [String: [String]] else { return [] }
        var out = Set<String>()
        for (_, v) in zones { for id in v { out.insert(id) } }
        return out
    }

    // MARK: - 查询（视图用，必须快）

    func safeName(_ id: String) -> String {
        let ok = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        var s = ""
        for ch in id { s.append(ok.contains(ch) ? ch : "_") }
        return s
    }

    func diskURL(_ id: String) -> URL {
        root.appendingPathComponent(safeName(id) + ".jpg")
    }

    /// 本机补好的图（没有就 nil，视图继续用包里那张）
    func image(for id: String) -> UIImage? {
        if !booted { bootstrap() }
        lock.lock(); defer { lock.unlock() }
        return mem[id]
    }

    func hasHealed(_ id: String) -> Bool {
        if !booted { bootstrap() }
        lock.lock(); defer { lock.unlock() }
        return okIDs.contains(id)
    }

    /// 这一部是不是在名单里、且还没补好
    func needsHeal(_ id: String) -> Bool {
        if !booted { bootstrap() }
        lock.lock(); defer { lock.unlock() }
        return needs.contains(id) && okIDs.contains(id) == false
    }

    /// 某个区里还需要补的（按传入顺序，保持片单顺序）
    func pending(in ids: [String]) -> [String] {
        if !booted { bootstrap() }
        lock.lock(); defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        return ids.filter { id in
            guard needs.contains(id), !okIDs.contains(id) else { return false }
            // 失败过的等 24 小时再试（同一张图连着撞三次没意义）
            if let t = failAt[id], now - t < 24 * 3600 { return false }
            return true
        }
    }

    // MARK: - 跑

    /// 停掉当前这一轮（设置页那颗「停」）
    func stop() {
        lock.lock(); stopFlag = true; lock.unlock()
        line = "已停下"
    }

    private var shouldStop: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopFlag
    }

    /// 自愈一批。`titles` 是 id → 片名（取图要拿片名去搜）。
    func run(ids: [String], titles: [String: String], limit: Int = 0) {
        guard !running else { return }
        let todo0 = pending(in: ids)
        var todo = todo0
        if limit > 0, todo.count > limit { todo = Array(todo.prefix(limit)) }
        guard !todo.isEmpty else {
            if todo0.isEmpty {
                line = "这个区没有需要补的封面"
            } else {
                line = "这一轮都轮过了（失败的下次启动再试）"
            }
            return
        }
        let already = todo0.count
        running = true
        stopFlag = false
        doneCount = 0
        okCount = 0
        totalCount = todo.count
        line = "准备取 \(todo.count) 张（这个区还差 \(already) 张）"
        Diag.shared.add("封面自愈 · 开始 · \(todo.count) 张（这个区还差 \(already) 张）")

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var ok = 0
            var done = 0
            for id in todo {
                if self.shouldStop { break }
                let title = titles[id] ?? ""
                let probe = CoverProbe()
                let r = await probe.cover(id: id, title: title)
                done += 1
                if let data = r.data, self.save(data, for: id) {
                    ok += 1
                    await MainActor.run {
                        NotificationCenter.default.post(name: .coverHealed, object: id)
                    }
                    Diag.shared.add("封面自愈 · 补好 · \(String(title.prefix(40)))")
                } else {
                    self.noteFail(id)
                    Diag.shared.add("封面自愈 · 没取到 · \(String(title.prefix(30))) · \(r.reason)")
                }
                let okNow = ok
                let doneNow = done
                let lastLine = r.data != nil ? "刚补好：\(String(title.prefix(22)))"
                    : "没取到：\(String(title.prefix(16))) · \(r.reason)"
                await MainActor.run {
                    self.doneCount = doneNow
                    self.okCount = okNow
                    self.line = lastLine
                }
            }
            let stopped = self.shouldStop
            let okFinal = ok
            await MainActor.run {
                self.running = false
                self.line = stopped
                    ? "已停下 · 这轮补好 \(okFinal) 张"
                    : "这一轮完成 · 补好 \(okFinal) / \(todo.count) 张"
            }
            Diag.shared.add("封面自愈 · 结束 · 补好 \(okFinal) / \(todo.count)")
        }
    }

    // MARK: - 115 那批片（没有番号的那些）

    /// 115 那轮还在跑时（一张要抽 3~10 秒），把这批排到它后面，最多等 `waits` 轮。
    /// 不然 `run` 的 `guard !running` 会把「按片名找图」那批整批吃掉。
    func runWhenFree(ids: [String], titles: [String: String], limit: Int, waits: Int = 3) {
        if running, waits > 0 {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
                await MainActor.run {
                    self?.runWhenFree(ids: ids, titles: titles, limit: limit, waits: waits - 1)
                }
            }
            return
        }
        run(ids: ids, titles: titles, limit: limit)
    }

    /// 从这一部自己的 115 云盘清单里抽一帧当封面（1.10.106 / 157）。
    ///
    /// 女优区 / LTX / 4K 区里 1000 多部片是直接挂 115 网盘的，**没有番号**，
    /// 按片名去片源站搜也常常搜不到（那批名字就是「厂牌 年 月 日 演员」），
    /// 所以包里一直是 `fill_*.jpg` 占位图，一张被十几部共用 —— 看着就是「封面全是重复」。
    ///
    /// 155 试的是「向 115 要 thumb_url」，115 那个图床（static.115.com）已经全球注销，
    /// 这条路整条死。157 改成**抽帧**：拿内置登录态取这一部的转码清单，抽 12% 处那一帧。
    /// 走的还是用户自己家的网、115 眼里就是一台正常看片的 115Browser，不拦。
    ///
    /// `items` 是（片 id, pickcode, 片名）。串行抽、一轮最多 limit 张，补好的当场换图。
    func run115(_ items: [(id: String, pc: String, name: String)], limit: Int = 24) {
        guard !running else { return }
        let now = Date().timeIntervalSince1970
        lock.lock()
        var todo: [(id: String, pc: String, name: String)] = []
        var seen = Set<String>()
        for it in items where !okIDs.contains(it.id) && !seen.contains(it.id) {
            if let t = failAt[it.id], now - t < 24 * 3600 { continue }
            seen.insert(it.id)
            todo.append(it)
        }
        lock.unlock()
        if limit > 0, todo.count > limit { todo = Array(todo.prefix(limit)) }
        guard !todo.isEmpty else { return }

        running = true
        stopFlag = false
        doneCount = 0
        okCount = 0
        totalCount = todo.count
        line = "准备从云盘清单抽 \(todo.count) 张封面"
        Diag.shared.add("封面自愈(115) · 开始 · \(todo.count) 张（从这一部自己的云盘清单抽帧）")

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var ok = 0
            var done = 0
            for it in todo {
                if self.shouldStop { break }
                var data: Data? = nil
                var why = ""
                // ① 115 自己那张缩略图（图床已注销，通常立刻回 nil，留着以防哪天恢复）
                if let t = await C115.thumbURL(it.pc) {
                    data = await C115.thumbData(t)
                }
                // ② 主路：从这一部自己的转码清单里抽一帧（157）
                if data == nil {
                    if let d = await CoverFrame.from115(pickcode: it.pc) {
                        data = d
                    } else {
                        why = "云盘清单里抽不到帧（可能还在转码）"
                    }
                }
                done += 1
                if let d = data, self.save(d, for: it.id) {
                    ok += 1
                    await MainActor.run {
                        NotificationCenter.default.post(name: .coverHealed, object: it.id)
                    }
                    Diag.shared.add("封面自愈(115) · 补好 · \(String(it.name.prefix(36)))")
                } else {
                    self.noteFail(it.id)
                    Diag.shared.add("封面自愈(115) · 没取到 · \(String(it.name.prefix(28))) · \(why)")
                }
                let okNow = ok
                let doneNow = done
                await MainActor.run {
                    self.doneCount = doneNow
                    self.okCount = okNow
                    self.line = data != nil
                        ? "刚补好：\(String(it.name.prefix(20)))"
                        : "没取到：\(String(it.name.prefix(14))) · \(why)"
                }
            }
            let okFinal = ok
            await MainActor.run {
                self.running = false
                self.line = "115 封面这一轮补好 \(okFinal) / \(todo.count) 张"
            }
            Diag.shared.add("封面自愈(115) · 结束 · 补好 \(okFinal) / \(todo.count)")
        }
    }

    // MARK: - 存盘

    private func save(_ data: Data, for id: String) -> Bool {
        guard let img = UIImage(data: data) else { return false }
        let p = diskURL(id)
        guard (try? data.write(to: p, options: .atomic)) != nil else { return false }
        lock.lock()
        mem[id] = img
        okIDs.insert(id)
        failAt.removeValue(forKey: id)
        let list = Array(okIDs)
        let fails = failAt
        lock.unlock()
        UserDefaults.standard.set(list, forKey: okKey)
        UserDefaults.standard.set(fails, forKey: failKey)
        return true
    }

    private func noteFail(_ id: String) {
        lock.lock()
        failAt[id] = Date().timeIntervalSince1970
        let fails = failAt
        lock.unlock()
        UserDefaults.standard.set(fails, forKey: failKey)
    }

    /// 用户要「把补的全清掉，重新来一遍」时用
    func resetAll() {
        lock.lock()
        let ids = Array(okIDs)
        mem.removeAll()
        okIDs.removeAll()
        failAt.removeAll()
        line = "已清空自愈记录"
        lock.unlock()
        for id in ids { try? FileManager.default.removeItem(at: diskURL(id)) }
        UserDefaults.standard.removeObject(forKey: okKey)
        UserDefaults.standard.removeObject(forKey: failKey)
    }
}

// MARK: - 真浏览器取图

/// 开一个不进视图层级的 WKWebView，跑片源页，把这一部的官方封面取回来。
///
/// 跟 `MavProbe` 是同一个路子（那个抄播放清单，这个抄封面图），但**生命周期不一样**：
/// 这里同一个 WebView 要连着用两次 —— 先跑片源页把封面地址读出来，
/// 原地址下载被图床挡了，就地再用同一个 WebView 打开那张图兜一次。
/// 所以不能像 MavProbe 那样读完就关（149 第一稿就是关早了，兜底那条路根本走不到）。
@MainActor
final class CoverProbe {

    /// 从后台任务里造实例是常态（整轮自愈都在后台跑）
    nonisolated init() {}

    private var web: WKWebView?
    private var lastWhy = "页面里没找到封面图"

    /// 单独起名，别叫 Result（会跟 Swift.Result 撞，泛型推断一乱就报一堆看不懂的错）
    struct Shot {
        var data: Data?
        var reason: String
    }

    /// 一部片取一张封面。成功返回**已经重编码好**的 JPEG（720 宽）。
    func cover(id: String, title: String) async -> Shot {
        let pages = candidatePages(id: id, title: title)
        guard !pages.isEmpty else { return Shot(data: nil, reason: "拼不出片源页") }

        for (page, isSearch) in pages {
            guard let pu = URL(string: page) else { continue }
            let imgs = await loadPage(pu)
            if imgs.isEmpty { continue }
            guard let pick = pickImage(imgs, title: title, isSearch: isSearch) else { continue }

            // ① 原生下载（带 Referer + 页面 cookie）—— 大多数图床认这个
            if let d = await download(pick, referer: page) {
                closeWeb()
                return Shot(data: d, reason: "OK")
            }
            // ② 还不行就让 WebView 自己去打开这张图（文档与图同源，canvas 读得出来）
            if let d = await grabInWeb(pick, referer: page) {
                closeWeb()
                return Shot(data: d, reason: "OK(页内)")
            }
            lastWhy = "图床把这张图挡了"
        }
        closeWeb()
        return Shot(data: nil, reason: lastWhy)
    }

    private func closeWeb() {
        guard let w = web else { return }
        w.stopLoading()
        w.loadHTMLString("", baseURL: nil)
        web = nil
    }

    // MARK: 候选页

    /// 详情页优先（slug 拼得准就是一步到位），拼不出来 / 打不开再退回搜索页。
    private func candidatePages(id: String, title: String) -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        let slug = Self.slugOf(id: id, title: title)
        for h in MavResolve.hosts.prefix(2) {
            if let s = slug, !s.isEmpty { out.append((h + "/cn/" + s, false)) }
        }
        let q = Self.searchQuery(title)
        if !q.isEmpty {
            let enc = q.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? q
            for h in MavResolve.hosts.prefix(2) { out.append((h + "/cn/search/" + enc, true)) }
        }
        return out
    }

    /// 片 id 能直接给出 slug 就用（MissAV 条目就是 `mav_<slug>`）；
    /// 否则按片名拼：`Blacked 25 12 14 Angel Youngs` → `blacked-25-12-14-angel-youngs`
    static func slugOf(id: String, title: String) -> String? {
        if id.hasPrefix("mav_") {
            let s = String(id.dropFirst(4))
            return s.count > 2 ? s : nil
        }
        var t = title.lowercased()
        let keep = Set("abcdefghijklmnopqrstuvwxyz0123456789 -")
        t = String(t.map { keep.contains($0) ? $0 : " " })
        while t.contains("  ") { t = t.replacingOccurrences(of: "  ", with: " ") }
        t = t.trimmingCharacters(in: .whitespaces)
        t = t.replacingOccurrences(of: " ", with: "-")
        while t.contains("--") { t = t.replacingOccurrences(of: "--", with: "-") }
        guard t.count >= 6 else { return nil }
        return String(t.prefix(90))
    }

    /// 搜索词：片名前面那几段（片商 + 日期 + 演员）最有用，后面的标题词太杂
    static func searchQuery(_ title: String) -> String {
        let parts = title.split(separator: " ").map(String.init)
        guard !parts.isEmpty else { return "" }
        return parts.prefix(5).joined(separator: " ")
    }

    // MARK: 页面

    struct PageImg {
        var url: String
        var alt: String
        var isOG: Bool
    }

    private func loadPage(_ u: URL) async -> [PageImg] {
        // **171：先直取 HTML（能挂隧道）—— 拿到图就不用再养 WKWebView 那 7.2 秒。**
        // 直取这条路顺带解决了「被 CF 挡的站永远等不到图」：WKWebView 挂不了代理，
        // 换隧道出口才能过，而隧道只能给 URLSession 用。
        if let html = await fetchHTML(u) {
            let quick = Self.imgsInHTML(html)
            if !quick.isEmpty { return quick }
        }
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 720), configuration: cfg)
        w.customUserAgent = MavResolve.ua
        web = w
        var req = URLRequest(url: u)
        req.timeoutInterval = 20
        req.setValue(MavResolve.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        w.load(req)

        let js = """
        (function(){
          var out=[];
          try{
            var og=document.querySelector('meta[property="og:image"]');
            if(og&&og.content) out.push(og.content+'\\u0001OG');
          }catch(e){}
          try{
            var all=document.querySelectorAll('img');
            for(var i=0;i<all.length;i++){
              var im=all[i];
              var iw=im.naturalWidth||0,ih=im.naturalHeight||0;
              if(iw<260||ih<180) continue;
              var r=iw/ih; if(r<0.5||r>2.3) continue;
              var src=im.currentSrc||im.src||'';
              if(src.indexOf('http')!==0) continue;
              out.push(src+'\\u0001'+(im.alt||''));
            }
          }catch(e){}
          return JSON.stringify(out.slice(0,40));
        })();
        """

        var got: [PageImg] = []
        // 页面有图就早点收工；没图就多等几轮（站点慢的时候头两秒还是空白）
        for _ in 0..<8 {
            try? await Task.sleep(nanoseconds: 900_000_000)
            if let raw = await eval(js, in: w) {
                got = Self.parseImgs(raw)
                if !got.isEmpty { break }
            }
            if Task.isCancelled { break }
        }
        if got.isEmpty { lastWhy = "页面里没有大图（可能要人机验证）" }
        return got
    }

    private static func parseImgs(_ raw: String) -> [PageImg] {
        guard let d = raw.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: d)) as? [String] else { return [] }
        var out: [PageImg] = []
        for s in arr {
            let parts = s.components(separatedBy: "\u{01}")
            guard let u = parts.first, u.hasPrefix("http") else { continue }
            let alt = parts.count > 1 ? parts[1] : ""
            out.append(PageImg(url: u, alt: alt, isOG: alt == "OG"))
        }
        return out
    }

    /// 详情页：og:image 优先，其次是第一张大图。
    /// 搜索页：按片名的词命中数打分，取最高的那条（避开同页其他片的封面）。
    private func pickImage(_ imgs: [PageImg], title: String, isSearch: Bool) -> String? {
        if let og = imgs.first(where: { $0.isOG }) { return og.url }
        guard isSearch else { return imgs.first?.url }
        let toks = title.lowercased().split(separator: " ").map(String.init)
        // 纯两位数字那段是欧美片的片期（`Blacked 25 12 14 …`），同厂牌同演员的片全靠它区分
        let nums = toks.filter { $0.count == 2 && Int($0) != nil }
        let words = toks
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { $0.count >= 3 }
        guard !words.isEmpty || !nums.isEmpty else { return imgs.first?.url }
        var best: (String, Int)?
        for im in imgs {
            let a = im.alt.lowercased()
            var score = 0
            for n in nums {
                if a.contains(n) { score += 3 }
                if a.contains("20" + n) { score += 3 }   // 页面上日期常写成 2025 这种四位
            }
            for w in words where a.contains(w) { score += 1 }
            if let b = best, b.1 >= score { continue }
            best = (im.url, score)
        }
        return best?.0
    }

    // MARK: - 直取（171）

    /// **171：一个请求打两遍 —— 直连不行就挂隧道。**
    ///
    /// 169 真机日志里封面自愈 12 张全灭，一条条全是「页面里没有大图（可能要人机验证）」；
    /// 一部分图床和厂牌官网页连 CF 都过不去，换隧道出口反而容易过。
    /// 顺序：直连（快，家宽/本地 IP 更像真人）→ 隧道（被墙、被风控时兜底）。
    private static func get(_ req: URLRequest, viaTunnel: Bool) async -> Data? {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        if viaTunnel {
            let p = Tunnel.shared.port
            guard p != 0 else { return nil }
            cfg.connectionProxyDictionary = [
                "SOCKSEnable": 1,
                "SOCKSProxy": "127.0.0.1",
                "SOCKSPort": Int(p),
            ] as [AnyHashable: Any]
        }
        let session = URLSession(configuration: cfg)
        guard let (data, resp) = try? await session.data(for: req) else { return nil }
        if let h = resp as? HTTPURLResponse, h.statusCode != 200 { return nil }
        return data.isEmpty ? nil : data
    }

    /// 直接抓 HTML。比挂 WKWebView 快得多（那边一轮 0.9 秒 × 最多 8 轮 = 7.2 秒才肯放弃，
    /// 12 张就是一分半钟白等），而且**能挂隧道** —— WKWebView 挂不了代理，
    /// 被 CF 挡的站以前只能干等到超时。
    private func fetchHTML(_ u: URL) async -> String? {
        var req = URLRequest(url: u)
        req.setValue(MavResolve.ua, forHTTPHeaderField: "User-Agent")
        req.setValue(MavResolve.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        if let ck = await cookieHeader(), !ck.isEmpty { req.setValue(ck, forHTTPHeaderField: "Cookie") }
        for tunnel in [false, true] {
            guard let d = await Self.get(req, viaTunnel: tunnel) else { continue }
            guard let s = String(data: d, encoding: .utf8)
                    ?? String(data: d, encoding: .isoLatin1) else { continue }
            // 太短的多半是 CF 那张 "Just a moment…" 的壳，不能当页面用
            if s.count > 1200 { return s }
        }
        return nil
    }

    private static func matches(_ s: String, _ pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).compactMap {
            $0.numberOfRanges > 1 ? ns.substring(with: $0.range(at: 1)) : nil
        }
    }

    /// 从 HTML 里捞图：og:image 优先，其次所有像封面的 img。
    static func imgsInHTML(_ html: String) -> [PageImg] {
        var out: [PageImg] = []
        var seen = Set<String>()
        func add(_ raw: String, og: Bool) {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            s = s.replacingOccurrences(of: "&amp;", with: "&")
            if s.hasPrefix("//") { s = "https:" + s }
            guard s.hasPrefix("http") else { return }
            guard seen.insert(s).inserted else { return }
            out.append(PageImg(url: s, alt: og ? "OG" : "", isOG: og))
        }
        // og:image —— 两种属性顺序都认（各站写法不一样，只认一种会漏一半）
        for m in matches(html, #"<meta[^>]+?property=["']og:image["'][^>]*?content=["']([^"']+)"#) {
            add(m, og: true)
        }
        for m in matches(html, #"<meta[^>]+?content=["']([^"']+)["'][^>]*?property=["']og:image["']"#) {
            add(m, og: true)
        }
        // JSON-LD / itemprop 里的图（不少厂牌站页面只有这一份）
        for m in matches(html, #""(?:contentUrl|thumbnailUrl|image)"\s*:\s*"([^"]+)""#) {
            add(m, og: false)
        }
        // img 标签：src 与懒加载的 data-src / data-original 都要
        for attr in ["src", "data-src", "data-original"] {
            for m in matches(html, "<img[^>]+?" + attr + "=[\"']([^\"']+)") {
                add(m, og: false)
            }
        }
        return out
    }

    // MARK: 取图

    private func download(_ urlStr: String, referer: String) async -> Data? {
        guard let u = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 20
        req.setValue(MavResolve.ua, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue(MavResolve.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        if let ck = await cookieHeader(), !ck.isEmpty { req.setValue(ck, forHTTPHeaderField: "Cookie") }
        var raw = await Self.get(req, viaTunnel: false)
        if raw == nil { raw = await Self.get(req, viaTunnel: true) }
        guard let raw else { return nil }
        guard let out = Self.normalize(raw) else {
            lastWhy = "取回来的不是一张能用的图"
            return nil
        }
        return out
    }

    /// 页面会话里发下来的 cookie（图床和片源同一家，带上更稳）
    private func cookieHeader() async -> String? {
        guard let w = web else { return nil }
        let store = w.configuration.websiteDataStore.httpCookieStore
        let got: [HTTPCookie] = await withCheckedContinuation { cont in
            store.getAllCookies { cont.resume(returning: $0) }
        }
        let parts = got.map { "\($0.name)=\($0.value)" }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    /// 让 WebView 自己去打开这张图：这时图片文档和 img 同源，canvas 读得出来。
    private func grabInWeb(_ urlStr: String, referer: String) async -> Data? {
        guard let w = web, let u = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: u)
        req.setValue(referer, forHTTPHeaderField: "Referer")
        w.load(req)

        let js = """
        (function(){
          try{
            var im=document.querySelector('img');
            if(!im) return '';
            var iw=im.naturalWidth||0,ih=im.naturalHeight||0;
            if(iw<260||ih<180) return '';
            var k=Math.min(1,720/iw);
            var c=document.createElement('canvas');
            c.width=Math.round(iw*k); c.height=Math.round(ih*k);
            c.getContext('2d').drawImage(im,0,0,c.width,c.height);
            return c.toDataURL('image/jpeg',0.85);
          }catch(e){ return ''; }
        })();
        """
        for _ in 0..<6 {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let raw = await eval(js, in: w), raw.count > 2000 else { continue }
            guard let comma = raw.firstIndex(of: ",") else { continue }
            let b64 = String(raw[raw.index(after: comma)...])
            if let d = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
               let out = Self.normalize(d) {
                return out
            }
        }
        return nil
    }

    /// 验图 + 重编码：只放行「像一张海报」的图。
    ///
    /// 判掉的东西：站点头像/图标（太小）、横幅广告（比例过宽）、
    /// 1×1 埋点（解析得动但没像素）、以及被拦页那张「人机验证」截图。
    static func normalize(_ data: Data) -> Data? {
        guard data.count >= 6000, let img = UIImage(data: data) else { return nil }
        let w = img.size.width * img.scale
        let h = img.size.height * img.scale
        guard w >= 260, h >= 180 else { return nil }
        let r = w / h
        guard r >= 0.5, r <= 2.3 else { return nil }
        // 统一压到 720 宽（iPad 上两列封面每格约 250pt @2x，720 足够清楚）
        let k = min(1, 720 / w)
        let size = CGSize(width: round(w * k), height: round(h * k))
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        let out = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            img.draw(in: CGRect(origin: .zero, size: size))
        }
        return out.jpegData(compressionQuality: 0.86)
    }

    private func eval(_ js: String, in w: WKWebView) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            w.evaluateJavaScript(js) { v, _ in
                if let s = v as? String { cont.resume(returning: s) }
                else { cont.resume(returning: nil) }
            }
        }
    }
}
