import Foundation
import WebKit
import UIKit

// MARK: - 票务桥（1.10.104 / 155）
//
// MissAV 这个区二十多个版本没通，根子不在「出口被挡」，也不在「Referer 写错」，
// 而在**取清单这一步的身份**。2026-12-30 在本机把三种身份并排打了一遍（同一条地址、
// 同一台机器、同一张网、同一个 UA）：
//
//   · curl / URLSession 取 `c.surrit.com/<uuid>/1080p/video.m3u8` → 403 / 4545 字节 hotlink 页；
//   · 真机日志里同样的请求 → 200 / 1482944 字节 / 无 #EXTM3U / cf-cache-status: HIT（挑战页）；
//   · **片源页里的 `fetch(同一条地址)`（不带 credentials）→ 200 / 60645 字节 / 真清单**：
//     `#EXTM3U` + `#EXT-X-TOKEN` + 1866 条 `#EXTINF` + 分片是 `video0.jpeg…` 相对路径。
//
// 差别只有一处：**这个请求是页面发的** —— 带着浏览器的 TLS/HTTP2 指纹，和它跑完人机校验之后
// 那一套 cookie。所以「原生请求怎么写头都过不去」是必然的，前二十版一直在改头，方向本身错。
//
// 这套的解法是把「页面那一次请求」的结果搬回原生：
//   ① 真 WKWebView 打开片源页（人机校验由 WebKit 自己跑完）；
//   ② 页面里 `fetch` 拿清单原文（上面实测 200 的那一条）；
//   ③ 顺手把 WebKit 里**全部域的 cookie**（含 HttpOnly 的 cf_clearance）导出；
//   ④ 清单原文交给原生中继，分片请求由中继带上这套 cookie/UA/Referer 去取；
//   ⑤ 播放仍然是原生内核 —— 控制条、三档铺法、外挂字幕、本机下载全部保留。
//
// 分片万一仍被挡（TLS 指纹这类判据），中继还能让页面代取那一片再把字节交回来（兜底）。

/// 取回来的票：清单原文 + 它自己的地址 + 页面凭据。线程安全（中继在后台线程读）。
final class MavTicketStore {
    static let shared = MavTicketStore()

    struct Ticket {
        let slug: String
        /// 片源页地址（分片/清单请求要用它当 Referer —— 实测页面发的就是这个，不是域名根）
        let pageURL: String
        /// 清单真地址（清单里分片是相对路径，靠它拼绝对地址）
        let listURL: String
        /// 清单原文
        let text: String
        /// 域 → "a=b; c=d"（含 HttpOnly 的 cf_clearance、__cf_bm）
        let cookies: [String: String]
        let at: Date
        /// **163：取票时顺手取回的子清单（页面身份）。**
        ///
        /// 票里那份 `text` 十有八九是 master：hook 截到的是页面播放器**加载的第一条** m3u8，
        /// 也就是带 `#EXT-X-STREAM-INF` 的档位表，不是带 `#EXTINF` 的媒体清单。
        /// 中继拿到 master 之后还得回 CDN 再要一次子清单 —— 而那一跳恰好是 CDN
        /// 只放行页面身份的地方。162 真机日志 23:31:07 那轮就是这么死的：
        /// 票是 71928 字节的 master，中继去取子清单，一次直连 8 秒 + 一次节点 10 秒，
        /// 19 秒正好被内核判死，分片一跳连一个请求都没发出去。
        var mediaURL: String? = nil
        var mediaText: String? = nil

        /// 清单本身是有寿命的：VOD 整表 1866 片不会变，但 token / 签名会过期。
        /// 6 小时足够看完一整部，过期就重取一次（重取约 2~4 秒）。
        var fresh: Bool { Date().timeIntervalSince(at) < 6 * 3600 }
    }

    private var bySlug: [String: Ticket] = [:]
    private var byUUID: [String: Ticket] = [:]
    /// uuid → slug 的轻量别名：走原生直连时还没有票，但已经知道这一部的地址，
    /// 记下来之后分片被挡也能立刻找回它是哪一部、让页面去代取。
    private var alias: [String: String] = [:]
    private let lock = NSLock()

    /// 从地址里提 uuid（`c.surrit.com/<uuid>/1080p/video.m3u8`）—— 同一部片换档位 uuid 不变
    static func uuid(_ s: String) -> String? {
        guard let re = try? NSRegularExpression(
            pattern: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}") else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range)
    }

    func put(_ t: Ticket) {
        lock.lock(); defer { lock.unlock() }
        bySlug[t.slug] = t
        if let u = Self.uuid(t.listURL) { byUUID[u] = t }
    }

    func get(slug: String) -> Ticket? {
        lock.lock(); defer { lock.unlock() }
        guard let t = bySlug[slug], t.fresh else { return nil }
        return t
    }

    /// 中继只知道上游地址，按 uuid 反查这张票
    func get(upstream: String) -> Ticket? {
        guard let u = Self.uuid(upstream) else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let t = byUUID[u], t.fresh else { return nil }
        return t
    }

    /// 某个主机该带的 cookie（浏览器是按域发的，这里也按域匹配，别把 A 站的票塞给 B 站）
    func cookie(forHost host: String?) -> String {
        guard let h = host?.lowercased(), !h.isEmpty else { return "" }
        lock.lock(); defer { lock.unlock() }
        var parts: [String] = []
        for t in bySlug.values where t.fresh {
            for (dom, ck) in t.cookies where !ck.isEmpty {
                let d = dom.lowercased()
                if h == d || h.hasSuffix("." + d) { parts.append(ck) }
            }
        }
        // 同名 cookie 只留一份（不同域可能有同名，值一样，重复发给源站反而奇怪）
        var seenName = Set<String>()
        var out: [String] = []
        for chunk in parts.joined(separator: "; ").split(separator: ";") {
            let kv = chunk.trimmingCharacters(in: .whitespaces)
            guard let name = kv.split(separator: "=").first.map(String.init), !name.isEmpty else { continue }
            if seenName.contains(name) { continue }
            seenName.insert(name)
            out.append(kv)
        }
        return out.joined(separator: "; ")
    }

    /// 这条地址属于哪一部（中继只有上游地址，分片兜底要拿它去问页面）
    func slug(forUpstream s: String) -> String? {
        guard let u = Self.uuid(s) else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let t = byUUID[u], t.fresh { return t.slug }
        return alias[u]
    }

    /// 记一条「这个 uuid 属于哪一部」（不需要票）
    func noteSlug(_ slug: String, forUpstream s: String) {
        guard let u = Self.uuid(s) else { return }
        lock.lock(); alias[u] = slug; lock.unlock()
    }

    /// 这条地址对应的片源页（Referer 用）。查不到就返回 nil，交给上层用默认值。
    func referer(forUpstream s: String) -> String? {
        guard let u = Self.uuid(s) else { return nil }
        lock.lock(); defer { lock.unlock() }
        return byUUID[u]?.pageURL
    }

    func dropAll() {
        lock.lock(); defer { lock.unlock() }
        bySlug.removeAll()
        byUUID.removeAll()
    }

    /// 这一部作废（清单里的 token 过期 / 源站换了 uuid 时用）。下次会重新取票。
    func invalidate(slug: String) {
        lock.lock(); defer { lock.unlock() }
        if let t = bySlug.removeValue(forKey: slug), let u = Self.uuid(t.listURL) {
            byUUID.removeValue(forKey: u)
        }
    }

    // MARK: - 分片本机缓存（165）
    //
    // 页面代取下来的那几片直接存在本机，播放器来要的时候**零等待**给出去。
    // 以前每片都要「中继线程 → 主线程 → JS 桥 → 回传」走一圈，一片几百毫秒到两秒，
    // 播放器一快就跟不上（内核 20 秒判死就是这么来的）。
    // 现在由页面提前抢 5 片，中继命中即回；没命中才去要。

    private var segCache: [String: Data] = [:]
    private var segOrder: [String] = []
    private static let segCacheMaxBytes = 72 * 1024 * 1024

    func cachedSeg(_ url: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard let d = segCache[url], !d.isEmpty else { return nil }
        return d
    }

    func putSeg(_ url: String, _ d: Data) {
        guard !d.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        if segCache[url] == nil { segOrder.append(url) }
        segCache[url] = d
        var total = segCache.reduce(0) { $0 + $1.value.count }
        while total > Self.segCacheMaxBytes, segOrder.count > 1 {
            let k = segOrder.removeFirst()
            if let b = segCache.removeValue(forKey: k) { total -= b.count }
        }
        if segOrder.count > 600 {
            let alive = Set(segCache.keys)
            segOrder = segOrder.filter { alive.contains($0) }
        }
    }

    func dropSegCache() {
        lock.lock(); defer { lock.unlock() }
        segCache.removeAll(); segOrder.removeAll()
    }
}

// MARK: - 取票

/// 真浏览器取票。**只在主线程用**（WKWebView 的约束）。
@MainActor
final class MavTicket {
    static let shared = MavTicket()

    private var engine: MavTicketEngine?
    private var inflight: [String: Task<MavTicketStore.Ticket?, Never>] = [:]

    /// 上一次取票没取到时**卡在哪**（`人机校验没过去` / `源站撤片（404）` / `片源页没打开（网络不通）`）。
    /// 起播失败要给用户一句能分辨原因的实话，而不是一律「播不了」。
    var lastWhy: String { engine?.lastWhy ?? "还没取过票" }

    /// 拿这一部的票：有新鲜的就直接给，没有就开一次真浏览器取（约 2~5 秒）。
    func ensure(slug: String, force: Bool = false) async -> MavTicketStore.Ticket? {
        if !force, let t = MavTicketStore.shared.get(slug: slug) { return t }
        if let running = inflight[slug] { return await running.value }
        let task = Task<MavTicketStore.Ticket?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.harvest(slug: slug)
        }
        inflight[slug] = task
        let t = await task.value
        inflight[slug] = nil
        return t
    }

    /// 页面代取一片（中继原生取分片被挡时的兜底）。
    ///
    /// 走的是同一张票那套身份：页面 `fetch` → arrayBuffer → base64 → 交回原生。
    /// 一片约 200~400KB，桥上一次 100 毫秒上下，跟上 4 秒一片绰绰有余。
    func segment(_ url: String, slug: String) async -> Data? {
        if let hit = MavTicketStore.shared.cachedSeg(url) { return hit }
        guard let eng = engine else { return nil }
        if let b64 = await eng.grabSegment(url, slug: slug),
           let d = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !d.isEmpty {
            MavTicketStore.shared.putSeg(url, d)
            return d
        }
        // 手上那个页面已经被换掉 / 收掉了：重开一次页面（force 才会真的开浏览器），再试一次。
        // **只在真的没有页面时才重开** —— 5 个预取并发时，每片都去开一次浏览器等于自杀。
        if !eng.hasLivePage(slug),
           await ensure(slug: slug, force: true) != nil,
           let b64 = await eng.grabSegment(url, slug: slug),
           let d = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !d.isEmpty {
            MavTicketStore.shared.putSeg(url, d)
            return d
        }
        return nil
    }

    /// 提前把后面几片抢到本机（页面身份去取，本机缓存住）。
    ///
    /// 这是「播得动」和「播不动」的分界线：内核要一片才去取一片，链路一慢就欠载。
    /// 现在中继每送出一片，就让页面把后面 5 片先拉下来存着。
    private var prefetching: Set<String> = []

    func prefetch(_ urls: [String], slug: String) {
        var todo: [String] = []
        for u in urls {
            if MavTicketStore.shared.cachedSeg(u) != nil { continue }
            if prefetching.contains(u) { continue }
            if todo.count >= 5 { break }
            todo.append(u)
        }
        guard !todo.isEmpty else { return }
        for u in todo { prefetching.insert(u) }
        // 并发发出去：每片的 await 都在等 WebKit 的网络，这里不会互相堵。
        // 串行的话 5 片要 5 秒，播放器早就把那一片放完了。
        for u in todo {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if MavTicketStore.shared.cachedSeg(u) == nil {
                    // 手上没页面（走原生直连起播的情形）→ 先把页面备好，再取片
                    if self.engine?.hasLivePage(slug) != true {
                        _ = await self.ensure(slug: slug)
                    }
                    if self.engine?.hasLivePage(slug) != true {
                        _ = await self.ensure(slug: slug, force: true)
                    }
                    _ = await self.segment(u, slug: slug)
                }
                self.prefetching.remove(u)
            }
        }
    }

    /// 整链自证：清单 → 第一个分片。返回一句可直接贴日志的结论。
    @discardableResult
    func chainProbe(slug: String) async -> String {
        let t0 = Date()
        guard let t = MavTicketStore.shared.get(slug: slug) else { return "MissAV 链路自检 · 没有票" }
        let manifest = (t.mediaText?.isEmpty == false ? t.mediaText! : t.text)
        let base = t.mediaURL ?? t.listURL
        guard let seg = Self.firstSegment(text: manifest, base: base) else {
            let line = "MissAV 链路自检 · 清单 \(manifest.count) 字节，但表里没有分片地址"
            Diag.shared.add(line)
            return line
        }
        let bytes = await self.segment(seg, slug: slug)?.count ?? 0
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        let line = bytes > 0
            ? "MissAV 链路自检 ✔ 清单 \(manifest.count) 字节 · 首片 \(bytes) 字节 · \(ms)ms（页面身份取片已通）"
            : "MissAV 链路自检 ✘ 清单 \(manifest.count) 字节，首片取不到（页面身份这条也不通）· \(ms)ms"
        Diag.shared.add(line)
        return line
    }

    /// 清单里的第一条分片（补成绝对地址）
    static func firstSegment(text: String, base: String) -> String? {
        guard let b = URL(string: base) else { return nil }
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.isEmpty || l.hasPrefix("#") { continue }
            return URL(string: l, relativeTo: b)?.absoluteURL.absoluteString
        }
        return nil
    }

    /// 页面凭据 → 原生共享 cookie 罐（见 harvest 里的说明）
    private func syncCookies(_ cookies: [String: String]) {
        let jar = HTTPCookieStorage.shared
        var n = 0
        for (dom, blob) in cookies {
            let d = dom.trimmingCharacters(in: .whitespaces)
            guard !d.isEmpty else { continue }
            for chunk in blob.split(separator: ";") {
                let kv = chunk.trimmingCharacters(in: .whitespaces)
                guard let eq = kv.firstIndex(of: "=") else { continue }
                let name = String(kv[kv.startIndex..<eq])
                let value = String(kv[kv.index(after: eq)...])
                guard !name.isEmpty else { continue }
                var props: [HTTPCookiePropertyKey: Any] = [
                    .domain: d,
                    .path: "/",
                    .name: name,
                    .value: value,
                    .secure: "TRUE",
                ]
                if let exp = Calendar.current.date(byAdding: .hour, value: 12, to: Date()) {
                    props[.expires] = exp
                }
                if let c = HTTPCookie(properties: props) { jar.setCookie(c); n += 1 }
            }
        }
        if n > 0 { Diag.shared.add("MissAV 凭据同步到原生请求 · \(n) 条 cookie") }
    }

    private func harvest(slug: String) async -> MavTicketStore.Ticket? {
        if engine == nil { engine = MavTicketEngine() }
        guard let eng = engine else { return nil }
        Diag.shared.add("MissAV 取票 · 开真浏览器打开片源页（清单只认页面身份）· \(slug)")
        guard let got = await eng.harvest(slug: slug) else {
            Diag.shared.add("MissAV 取票失败 · \(eng.lastWhy) · \(slug)")
            return nil
        }
        let t = MavTicketStore.Ticket(slug: slug,
                                      pageURL: got.pageURL,
                                      listURL: got.listURL,
                                      text: got.text,
                                      cookies: got.cookies,
                                      at: Date(),
                                      mediaURL: got.mediaURL,
                                      mediaText: got.mediaText)
        MavTicketStore.shared.put(t)
        // 取到票就顺手把「清单 → 首片」整条链走一遍，日志里留一行结论。
        // 这样以后出问题不用再猜是哪一层断的：清单字节数、首片字节数、耗时全在同一行。
        let probeSlug = slug
        Task { @MainActor in
            _ = await self.chainProbe(slug: probeSlug)
        }
        // **165：把页面那张通行证同步给原生请求。**
        // cf_clearance 是 HttpOnly 的，只有 WebKit 的 cookieStore 拿得到；
        // 但它同样是标准 cookie，写进共享罐之后 URLSession 取清单/分片就带着它。
        // 以前只存在票里、只给中继拼头用，原生那条路等于没凭据。
        syncCookies(t.cookies)
        Diag.shared.add("MissAV 取票成功 · 清单 \(got.text.count) 字节"
                        + (got.mediaText.map { " · 子清单 \($0.count) 字节" } ?? "")
                        + " · 凭据 \(got.cookies.count) 个域 · \(slug)")
        return t
    }
}

// MARK: - WKWebView 宿主

@MainActor
final class MavTicketEngine {
    private var web: WKWebView?
    /// 取票成功之后**页面留着**：分片被 CDN 挡时要用它代取那一片。
    /// 15 分钟没人用就换掉（一直挂着一个网页比留着几张封面图更占内存）。
    private var kept: (web: WKWebView, slug: String, at: Date)?
    private(set) var lastWhy = "未知"

    /// 页面一进来就挂好钩子：页面播放器自己取清单时顺手截下来（不需要额外请求，最快）。
    /// 注意 hook 要在 `atDocumentStart` 注入 —— 晚了 hls.js 的 loader 已经建好了。
    private static let hookJS = """
    (function(){
      if (window.__zakaHook) { return; }
      window.__zakaHook = 1;
      window.__zakaText = '';
      window.__zakaURL = '';
      function note(u, t){
        try{
          if (typeof t !== 'string' || t.length < 64) { return; }
          if (t.indexOf('#EXTM3U') !== 0) { return; }
          if (t.indexOf('#EXTINF') < 0) { return; }
          var s = String(u || '');
          // 广告位的清单也会被截到（页面里挂着好几个直播 widget）：
          // 本片的清单一定在 surrit 上；别的域名只在比手上这份更长时才采纳。
          if (s.indexOf('surrit.com') < 0 && t.length < 2000) { return; }
          if (t.length < (window.__zakaText || '').length) { return; }
          window.__zakaText = t;
          window.__zakaURL = s;
        }catch(e){}
      }
      try{
        var XO = XMLHttpRequest.prototype.open, XS = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(m, u){ try{ this.__zakaU = u; }catch(e){} return XO.apply(this, arguments); };
        XMLHttpRequest.prototype.send = function(){
          var x = this;
          try{
            x.addEventListener('load', function(){
              try{
                if (x.responseType === '' || x.responseType === 'text') {
                  note(x.responseURL || x.__zakaU, x.responseText);
                }
              }catch(e){}
            });
          }catch(e){}
          return XS.apply(this, arguments);
        };
      }catch(e){}
      try{
        var F = window.fetch;
        if (F) {
          window.fetch = function(){
            var a = arguments;
            var u = (a[0] && a[0].url) ? a[0].url : String(a[0] || '');
            return F.apply(this, a).then(function(r){
              try{
                var c = r.clone();
                c.text().then(function(t){ note(c.url || u, t); }).catch(function(){});
              }catch(e){}
              return r;
            });
          };
        }
      }catch(e){}
    })();
    """

    /// 主动取清单：**不带 credentials** 那一次实测 200（带 credentials 反而 CORS 失败）。
    private static let grabJS = """
    (async function(cands){
      function good(t){
        return typeof t === 'string' && t.indexOf('#EXTM3U') === 0 && t.indexOf('#EXTINF') > 0;
      }
      for (var i = 0; i < cands.length; i++) {
        try{
          var r = await fetch(cands[i]);
          var t = await r.text();
          if (good(t)) { return JSON.stringify({url: r.url || cands[i], text: t}); }
        }catch(e){}
      }
      return '';
    })
    """

    private static let segJS = """
    (async function(u){
      try{
        var r = await fetch(u);
        if (!r.ok) { return ''; }
        var b = await r.arrayBuffer();
        var bytes = new Uint8Array(b);
        // **165：上限从 3.5MB 放到 12MB。**
        // 3.5MB 是照「一片几百 KB」定的，可 1080p 一片 4~6 秒实测 2~4MB，
        // 有一半的片直接超过上限 → 页面代取返回空 → 中继 502 → 播放器等不到片。
        // 现象就是「能出第一下、然后卡住/超时」，跟 CDN 拦不拦根本没关系。
        if (bytes.length > 12000000) { return ''; }
        var s = '';
        var CH = 0x8000;
        for (var i = 0; i < bytes.length; i += CH) {
          s += String.fromCharCode.apply(null, bytes.subarray(i, i + CH));
        }
        return btoa(s);
      }catch(e){ return ''; }
    })
    """

    struct Harvested {
        let pageURL: String
        let listURL: String
        let text: String
        let cookies: [String: String]
        var mediaURL: String? = nil
        var mediaText: String? = nil
    }

    func harvest(slug: String) async -> Harvested? {
        var opened = ""
        for host in MavResolve.hosts {
            let page = "\(host)/cn/\(slug)"
            let r = await run(page: page, slug: slug)
            if let r { return r }
            opened = page
            if lastWhy == "源站撤片（404）" { break }   // 404 换域名也一样，别三个域名连撞
        }
        if lastWhy == "未知" { lastWhy = "片源页打不开（\(opened)）" }
        return nil
    }

    private func run(page: String, slug: String) async -> Harvested? {
        guard let url = URL(string: page) else { lastWhy = "地址不合法"; return nil }
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        // **用默认（持久）cookie 罐，不要无痕。**
        // 无痕罐每次都是新的：人机校验跑出来的 `cf_clearance` 存不住，每部片都要重跑一遍挑战（约 2 秒），
        // 而且「隐私模式」本身就是 CF 加重校验的信号之一。用默认罐跟 Safari 一样，
        // 通行证能留 20 来个小时，第二部片起取票基本一步到位。
        cfg.websiteDataStore = .default()
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: Self.hookJS, injectionTime: .atDocumentStart,
                                       forMainFrameOnly: false))
        cfg.userContentController = ucc
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 720), configuration: cfg)
        w.customUserAgent = MavResolve.ua
        web = w
        // **165：把它真的挂进窗口（2×2、几乎透明）。**
        //
        // 这一步是「人机验证能不能自己过」的关键：没挂进窗口的 WKWebView，
        // 页面一直是 `document.hidden == true`，而 Cloudflare 的挑战脚本会读这个值 ——
        // 它认为你没在看，就停在「Just a moment…」不往下跑。
        // 真机上的表现就是「一直在验证」「取票超时」。
        // 挂上去之后它跟用户眼前的 Safari 是同一类页面（可见、可渲染），
        // 人机校验自己跑完，凭据就留在这个持久 cookie 罐里。
        Self.attachToWindow(w)
        var keep = false
        defer {
            if !keep {
                w.stopLoading()
                w.loadHTMLString("", baseURL: nil)
                w.removeFromSuperview()
                if web === w { web = nil }
            }
        }
        w.load(URLRequest(url: url))

        let deadline = Date().addingTimeInterval(22)
        var tick = 0
        var grabbed: String? = nil
        while Date() < deadline {
            if Task.isCancelled { lastWhy = "已取消"; return nil }
            try? await Task.sleep(nanoseconds: 700_000_000)
            tick += 1

            // ① 页面播放器自己取的（hook 截下来的）
            if let t = await eval("(window.__zakaText || '')", in: w), !t.isEmpty,
               let u = await eval("(window.__zakaURL || '')", in: w) {
                grabbed = lastJSON(url: u, text: t)
            }
            // ② 页面还没播（没点播放）：页面里现成的地址自己 fetch 一次
            //    （实测这条路 200 / 60645 字节；见文件头那段三种身份的对比）
            if grabbed == nil, tick >= 3 {
                if let html = await eval("(document.documentElement ? document.documentElement.innerHTML : '')", in: w) {
                    let cands = MavResolve.pickAll(from: [html]).filter { $0.contains("surrit.com") }
                    if !cands.isEmpty {
                        let arg = (try? JSONSerialization.data(withJSONObject: Array(cands.prefix(6)), options: []))
                            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
                        let js = Self.grabJS + "(\(arg));"
                        if let raw = await eval(js, in: w), !raw.isEmpty { grabbed = raw }
                    }
                }
            }
            if let g = grabbed {
                guard let d = g.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                      let listURL = obj["url"] as? String,
                      let text = obj["text"] as? String, !text.isEmpty else { continue }
                let cookies = await exportCookies(from: w)
                // **163：master 的话，子清单当场一起取回来（还是这个页面、这套身份）。**
                // 中继后续只认票里的原文，不会再回 CDN 要第二次 —— 那一次正是被挡的地方。
                var mediaURL: String? = nil
                var mediaText: String? = nil
                if text.contains("#EXT-X-STREAM-INF") {
                    let subs = Self.subPlaylists(in: text, base: listURL)
                    if !subs.isEmpty,
                       let arg = try? JSONSerialization.data(withJSONObject: Array(subs.prefix(4)), options: []),
                       let jsArg = String(data: arg, encoding: .utf8),
                       let rawM = await eval(Self.grabJS + "(\(jsArg));", in: w), !rawM.isEmpty,
                       let dM = rawM.data(using: .utf8),
                       let oM = (try? JSONSerialization.jsonObject(with: dM)) as? [String: Any],
                       let mu = oM["url"] as? String,
                       let mt = oM["text"] as? String, !mt.isEmpty {
                        mediaURL = mu
                        mediaText = mt
                        Diag.shared.add("MissAV 取票 · 子清单一起取回 \(mt.count) 字节（起播不再回 CDN 要这一跳）· \(slug)")
                    } else {
                        Diag.shared.add("MissAV 取票 · 子清单这次没取到（master 里 \(subs.count) 个档位）· 起播时再试 · \(slug)")
                    }
                }
                // 页面留着待命：原生取分片被挡时，就用这个页面代取（见 grabSegment）
                keep = true
                kept = (w, slug, Date())
                web = nil
                return Harvested(pageURL: page, listURL: listURL, text: text, cookies: cookies,
                                 mediaURL: mediaURL, mediaText: mediaText)
            }
            // 撞上人机校验：页面标题会变，这时多等一会儿让它自己跑完
            if tick == 6 {
                let title = await eval("(document.title || '')", in: w) ?? ""
                if title.contains("Just a moment") || title.contains("Attention Required") {
                    Diag.shared.add("MissAV 取票 · 页面正在过人机校验，继续等 · \(slug)")
                }
            }
        }
        // 走完了还没有：给一句能区分原因的实话
        let title = await eval("(document.title || '')", in: w) ?? ""
        if title.contains("Just a moment") || title.contains("Attention Required") || title.contains("blocked") {
            lastWhy = "人机校验没过去"
        } else if title.isEmpty {
            lastWhy = "片源页没打开（网络不通）"
        } else {
            let body = await eval("(document.body ? document.body.innerText.slice(0,200) : '')", in: w) ?? ""
            if body.contains("404") || body.contains("Not Found") { lastWhy = "源站撤片（404）" }
            else { lastWhy = "页面里没有可取用的清单" }
        }
        return nil
    }

    /// master 里的子清单地址（补成绝对地址，按出现顺序 = 码率从高到低）。
    /// 只用来看「票里那份是不是 master」，不参与档位排序（排序在 Relay 里）。
    private static func subPlaylists(in text: String, base: String) -> [String] {
        guard let baseURL = URL(string: base) else { return [] }
        var out: [String] = []
        var want = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if t.hasPrefix("#EXT-X-STREAM-INF") { want = true; continue }
            if t.hasPrefix("#") { continue }
            if want {
                if let u = URL(string: t, relativeTo: baseURL)?.absoluteURL.absoluteString,
                   !out.contains(u) { out.append(u) }
                want = false
            }
        }
        return out
    }

    private func lastJSON(url: String, text: String) -> String? {
        let obj: [String: Any] = ["url": url, "text": text]
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: []),
              let s = String(data: d, encoding: .utf8) else { return nil }
        return s
    }

    /// 把 WebKit 里**全部域**的 cookie 导出来。
    ///
    /// 这一步是整条路的根：`cf_clearance` 是 **HttpOnly** 的，`document.cookie` 读不到，
    /// 只有 `WKWebsiteDataStore.httpCookieStore.getAllCookies` 能拿到它。
    /// 而 131/143 那两版只从 `document.cookie` 里捞、还只留 `surrit` 域的 ——
    /// 等于把唯一那张通行证漏在门外，之后每次原生请求都只能撞到挑战页。
    private func exportCookies(from w: WKWebView) async -> [String: String] {
        let store = w.configuration.websiteDataStore.httpCookieStore
        let list: [HTTPCookie] = await withCheckedContinuation { cont in
            store.getAllCookies { cont.resume(returning: $0) }
        }
        var out: [String: String] = [:]
        for c in list {
            let dom = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain
            let kv = "\(c.name)=\(c.value)"
            if let old = out[dom], !old.isEmpty { out[dom] = old + "; " + kv } else { out[dom] = kv }
        }
        return out
    }

    /// 手上有没有还活着的页面（取票那个页面留着时，分片就由它代取）
    func hasLivePage(_ slug: String) -> Bool {
        if let k = kept, k.slug == slug, Date().timeIntervalSince(k.at) < 15 * 60 { return true }
        return web != nil
    }

    func grabSegment(_ url: String, slug: String) async -> String? {
        let name = URL(string: url)?.lastPathComponent ?? "seg"
        var page: WKWebView? = nil
        if let k = kept, k.slug == slug, Date().timeIntervalSince(k.at) < 15 * 60 { page = k.web }
        if page == nil { page = web }
        guard let w = page,
              let u = url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            Diag.shared.addThrottled("MissAV 页面代取分片 · 手上没有可用页面（票太老或页面被回收）· \(name)",
                                     key: "mav.seg.nopage", seconds: 30)
            return nil
        }
        let js = Self.segJS + "('\(u)');"
        guard let raw = await eval(js, in: w), !raw.isEmpty else {
            Diag.shared.addThrottled("MissAV 页面代取分片 · 没拿到字节（这片超过 12MB / 页面已经离线）· \(name)",
                                     key: "mav.seg.empty.\(name)", seconds: 30)
            return nil
        }
        return raw
    }

    /// 2×2 像素、几乎透明地挂进窗口：既让页面认为自己在屏幕上看，又不打扰用户。
    private static func attachToWindow(_ w: WKWebView) {
        guard w.superview == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let win = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow })
            ?? scenes.flatMap { $0.windows }.first
        guard let win else { return }
        w.frame = CGRect(x: -2, y: -2, width: 2, height: 2)
        w.alpha = 0.02
        w.isUserInteractionEnabled = false
        win.addSubview(w)
    }

    private func eval(_ js: String, in w: WKWebView) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            w.evaluateJavaScript(js) { value, _ in
                cont.resume(returning: value as? String)
            }
        }
    }
}
