import Foundation
import Darwin   // usleep：同主机并发闸门的短等待

/// 播放列表本地改写中继。
///
/// **为什么必须有这个东西**：libmpv 把流交给 ffmpeg 时用的是自己的 AVIO，base URL 是空的。
/// 列表里凡是写相对地址的（台湾 4gtv 那批全是 `/proxy/ts?url=...`），ffmpeg 按空 base 解析
/// 得到的还是相对地址，回给内核就变成：
///     `No protocol handler found to open URL /proxy/ts?url=...`
/// 于是整区所有台一个都起不来（日志里 311/312/313 全栽在这）。
/// 这里在 127.0.0.1 起一个只做「取列表 → 相对地址补成绝对 → 回给内核」的小服务，
/// 内核拿到的每一行都是完整的 http 地址，段地址再由它自己去拉（不占手机带宽的转发）。
///
/// 不是列表的响应（比如网关 302 之后其实是裸流）直接 302 让内核自己去连，绝不在本机当中转。
///
/// ## 滚动窗口（2026-12-21 · 治「播十秒重播一遍」）
///
/// 实测（本机真拉 CCTV-14 `122.136.195.178:8085/hls/14/index.m3u8`）：
/// ``` 
/// #EXT-X-MEDIA-SEQUENCE:503236
/// #EXTINF:5.0,
/// chunk_503234.ts      ← 序号和文件名已经错位 2 片
/// chunk_503235.ts
/// chunk_503236.ts      ← 整个清单就 3 片 / 15 秒
/// ```
/// 播放器把这 3 片播完去重读清单，而这时候源站早就又前进了 —— 75 秒里真实拉到的片段是：
/// `503236 → 503237 → [重读] → 503240 → 503241 → [重读] → 503246 → 503247 → …`
/// 每次重读都丢掉 2~5 片。丢掉的那段让 PTS 断开，内核 `Reset playback due to audio timestamp reset`，
/// 上层再「原地重载对齐」→ 跳回窗口开头 → **重播刚看过的画面**，如此循环。
///
/// 所以这里不再原样透传：把见过的片段按地址去重、按顺序**累加**成一个 12 片的连续窗口
/// （= 60 秒，远超播放器 8 秒的预读），并且由中继自己发 `#EXT-X-MEDIA-SEQUENCE`。
/// 序号严格等于「被挤出去的片数」，和列表一一对应 —— 不管源站怎么错位、怎么跳，
/// 内核拿到的永远是一段连续、序号自洽的清单，永远不会回绕重播。
final class PlaylistRelay {
    static let shared = PlaylistRelay()

    private let lock = NSLock()
    private var upstream: [String: String] = [:]
    private var idByURL: [String: String] = [:]
    private var order: [String] = []
    private var seq = 0
    private(set) var port: UInt16 = 0
    private var listenFD: Int32 = -1

    /// **正在跑着的裸流上游连接**：`relayID → 上游 socket fd`。
    ///
    /// 为什么必须自己记着：`serveRaw` 是阻塞在 `read()` 上等上游数据的。
    /// 用户换台时内核关掉了自己那侧连接，可我们这边**根本不知道** ——
    /// 只要旧台上游静默（不报错、也不给数据），这条连接就一直挂在面板那台机器上。
    /// 2k 那批按「并发连接数」限流，于是切台时新连接先吃一个 509 → 被判「没数据」→ 自动跳，
    /// 用户看到的就是「切台后第一条不通」「来回在第一第二条之间走」。
    ///
    /// 新台起播前把所有旧连接 `shutdown` 掉（见 `dropRawPipes`），
    /// 阻塞的 `read()` 立刻返回，`serveRaw` 自己收尾 close —— 不用我们在这里 double close。
    private var liveRaw: [String: Int32] = [:]

    /// 被我们自己掐掉的裸流（换台）。`serveRaw` 的 read 返回之后要认得出这是「主动断开」，
    /// 不能当成「上游断了」去重连 —— 否则掐一条换回三条，比不掐更糟。
    private var killedRaw: Set<String> = []

    /// 115 云盘已经重取过一次的 master 地址（同一条地址只重试一次，别在空壳上转圈）。
    private var cloudEmptyRetry: Set<String> = []

    /// 每个清单的滚动窗口
    ///
    /// **对齐靠源站自己的 `#EXT-X-MEDIA-SEQUENCE`，不靠地址去重。**
    /// 有限实测（2026-12-22）：
    /// · 央视联通单播：`MEDIA-SEQUENCE:8460622`，片段 `live_1018_1_8460618.ts`
    /// · 台湾 4gtv 镜像：`MEDIA-SEQUENCE:245017873`，片段是
    ///   `/proxy/ts?url=...CTINews_1_245017873.ts%3Fhdnts%3Dexp...`
    /// 后者的路径永远是 `/proxy/ts`，片号藏在 query 里 —— 所以「按地址去重」和
    /// 「按去掉 query 的地址去重」都会失准：前者遇到 token 变化就把同一片当新片反复累加
    /// （表现「反复播同一个画面」），后者把整批当成无法区分。
    /// 序号是源站唯一稳定的东西，用它做游标，两种源都能对。
    private struct Rolling {
        /// 每片对应的源站媒体序号（没有序号的源用本地递增假序号）
        var seqs: [Int] = []
        var segs: [String] = []
        var durations: [String] = []
        /// 每片前面要不要发 `#EXT-X-DISCONTINUITY`（广告口/源切换的时间戳断点）
        var discs: [Bool] = []
        /// 输出给播放器的媒体序号：等于「已经被挤出去的片数」
        var mediaSeq: Int = 0
        /// 上游清单最后一次**真的多出新分片**的时刻（2026-12-25 新增）。
        ///
        /// 为什么要它：用户 1.10.23 日志里 Blacked Raw（2k 面板 629288）的清单
        /// 从 10:48:07 到 10:48:39 六次刷新都是 421 字节，一个分片没多 ——
        /// 上游那一路早就停更了。可外层 monitor 只认「播放位置 20 秒不动」，
        /// 于是 10:48:21 就卡住、10:48:41 才判死，用户白卡 20 秒。
        /// 有了这个时刻，8 秒就能收（见 Store.monitor）。
        var lastAdvanceAt = Date()
    }
    private var rolling: [String: Rolling] = [:]

    /// 最近一次被转发的那份清单属于哪个台。monitor 只有一个播放，用它就够了。
    private var lastPlaylistID: String?

    /// 分片代理（2026-12-23）：源站序号 → 上游地址。
    ///
    /// **为什么要代理分片，而不是像以前那样一律 302 让内核自己去拉**：
    /// 用户 1.9.5(46) 日志里那一串报错的起点是一条超时：
    /// ``` 
    /// 19:51:26.800 http: Error reading HTTP response: Operation timed out
    /// 19:51:26.801 hls: Failed to open segment 5 of playlist 0
    /// 19:51:26.801 hls: Segment 5 of playlist 0 failed too many times, skipping
    /// 19:51:27.344 mpegts: Packet corrupt (stream = 0, dts = 8231351302)
    /// 19:51:27.686 ad: Invalid audio PTS: 24.992000 -> 29.960000
    /// 19:51:27.701 Audio/Video desynchronisation detected!
    /// ```
    /// 央视这批一片 5.4MB / 5 秒（≈8.6 Mbps），客户端直连源站一拉不利索就超时，
    /// ffmpeg 的 hls 解复用器对该片放弃（`skipping`）——**丢的正好是一整片 4.968 秒**，
    /// 接着音轨 PTS 从 24.992 硬跳到 29.960，从此音画错位、花屏、`Missing reference picture`。
    /// 也就是说：用户看到的音画不同步，根子不在解码器，是「跳掉了一片」。
    ///
    /// 分片改走中继之后：中继用和清单同一套兜底链（协议记忆 → 换协议 → 换备用端口 → 换 CF 入口）
    /// 去取，取到就缓存在内存里，内核从 loopback 读几乎不花时间；
    /// 取不到才退回 302 让内核自己去试——**最坏也只是回到今天的行为，不会更差**。
    private var segURL: [String: [Int: String]] = [:]

    /// 已代理下来的分片内容（按源站序号）。单台只留最近 6 片 / 40MB，够播放器回退一片；
    /// 另外还有一条**跨台合计 64MB** 的硬顶（见 trimSegmentCache）——
    /// 以前 80MB 是「每台」的上限、id 要攒到 400 个才淘汰，连点十几个台进程就被系统按内存杀掉。
    private struct SegBody {
        var at = Date()
        var body = Data()
    }
    private var segBody: [String: [Int: SegBody]] = [:]
    private static let segKeepCount = 6
    private static let segKeepBytes = 40 * 1024 * 1024
    private static let segTotalBytes = 64 * 1024 * 1024

    /// 分片在内存里留多久（秒）。以前按「片数」留 6 片 —— 对 1 秒一片的源只有 6 秒。
    ///
    /// 2026-12-24 实测：YouTube 的华视（yt_cts）源站是 `TARGETDURATION:1`、只回 3 片，
    /// 而播放器要 30 秒预读（cache-secs）。窗口和缓存都只给 6 秒，播放器追过去的片
    /// 早被裁掉 → 404 → 跳片 → `expired from playlists` → 音画错位 → 整台重开。
    /// 所以缓存按时间留：90 秒足够盖住 30 秒预读 + 一次重连回退。
    private static let segKeepSec = 150.0
    /// 片数硬顶（防 1 秒一片的源攒出几百片把内存撑爆）
    private static let segKeepMaxCount = 200

    /// 正在后台抢的那几片（`id#seq`）。同一片只抢一次，别让重试把它堆成雪崩。
    private var prefetching: Set<String> = []
    private static let prefetchQueue = DispatchQueue(label: "zaka.relay.prefetch",
                                                     qos: .utility, attributes: .concurrent)

    /// 窗口上限：按「时间」而不是「片数」定。
    ///
    /// 以前固定 12 片。片长 5 秒时就是 60 秒的窗口 —— 源站一般只留 15~30 秒，
    /// 窗口前半截的地址其实已经被源站删了（404）；播放器一旦从窗口头部起播或回退，
    /// 就会连撞几片 404 卡在那儿。现在按 45 秒封顶、至少留 6 片，
    /// 片长 5 秒给 9 片、片长 10 秒给 6 片，够播放器预读又不带死链。
    ///
    /// **2026-12-23 收窄**：实测源站保留时长差别很大 ——
    /// 央视官方 CDN 留 10 片 / 101 秒，中华电信留 10 片 / 60 秒，
    /// 台湾 LiTV 中继只留 5 片 / 50 秒。原来窗口 60 秒 + 最少 6 片，
    /// 对 10 秒一片的源就是「永远留 6 片 = 60 秒」，对 50 秒窗口的源
    /// 就已经把源站删掉的那一片算进清单里 —— 播放器一拉就是 404，
    /// 表现正是「播十秒停住、反复同一画面」。现在 45 秒 / 最少 4 片，
    /// 窗口永远落在源站还留着的范围内。
    private static let windowMaxSec = 45.0
    private static let windowMinSegs = 4

    /// 清单缓存：ffmpeg 歇一会儿就重读一次清单，每次都同步打上游会让片边界顿一下。
    /// 但缓存不能太长：播放器播到片尾会连刷两三次确认有没有新片，1.2 秒的缓存
    /// 会让第二、三次都拿到旧清单，于是它认定「没有下一片」停下来等 —— 这就是片边界的那一顿。
    /// 收到片长 4~5 秒的源时尤其明显。压到 0.4 秒：既挡住同一刻的重叠请求，又不把新片挡在外面。
    private struct CacheEntry {
        var at = Date.distantPast
        var body = Data()
        var type = "application/vnd.apple.mpegurl"
        var status = 200
        var redirect: String?
    }
    private var cache: [String: CacheEntry] = [:]

    /// **163：起播判定（`mavPlaylistUsable`）实取到的清单原文。**
    /// 键是那条上游地址。起播那一跳直接用它，不再向 CDN 要第二次 ——
    /// 第二次正是会被要求人机校验的那一次（162 日志里同一地址 2.6 秒内一真一假）。
    private struct MavPreload { let text: String; let base: URL; let at: Date }
    private var mavPreload: [String: MavPreload] = [:]

    /// 用户改了「115 画质」这类会影响清单内容的开关后调一下：
    /// 把已经裁好的 master 缓存全丢掉，下一次点开就按新偏好重新取。
    /// （不丢的话最多要等 15 秒缓存过期才生效，用户会以为开关没反应。）
    func flushPlaylistCache() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    /// 每个清单「最近一次真往内核送出分片字节」的时刻。
    ///
    /// 起播判超时要靠它把两种完全不同的情况分开：
    /// · 一片都没送出去 → 上游不给数据（配额被占 / 403 / 连不上），该跳下一条；
    /// · 字节一直在走、就是还没解出画面 → 首帧慢（HEVC 1080p 单片 2.4MB 实测、
    ///   高码率 4K、弱网），这时候换源纯粹是白折腾，还多占一次面板配额。
    /// 1.10.26 日志里 Dusk 两条「没出画面（超时）」就是这个：源是活的、片在下，
    /// 4.5 秒预算按 H.264 定的，HEVC 1080p 不够。
    private var segFlowAt: [String: Date] = [:]

    private func noteSegFlow(_ id: String) {
        lock.lock()
        segFlowAt[id] = Date()
        if segFlowAt.count > 450 {
            let cut = Date().addingTimeInterval(-600)
            for (k, v) in segFlowAt where v < cut { segFlowAt.removeValue(forKey: k) }
        }
        lock.unlock()
    }

    /// 这条地址最近 `seconds` 秒里有没有真往内核送过分片字节。
    func recentSegmentFlow(_ url: String, seconds: Double = 4) -> Bool {
        lock.lock()
        var newest: Date?
        for (id, u) in upstream where u == url {
            if let t = segFlowAt[id], newest == nil || t > newest! { newest = t }
        }
        lock.unlock()
        guard let t = newest else { return false }
        return Date().timeIntervalSince(t) < seconds
    }

    /// 对外入口：分片字节真送进内核时给这个条目记一笔（SegPump 的 delegate 队列调的）。
    func noteSegmentFlowFor(_ id: String) {
        noteSegFlow(id)
    }

    /// 「这条地址刚刚被中继明确判死」——空清单 / 上游 4xx-5xx / 连不上。
    ///
    /// 为什么要单独记一份给起播用：这类失败中继这一侧 0.2 秒就有结论了，
    /// 但播放器内核的结束事件会被「刚 loadfile 0.45 秒内的收尾事件一律当上一条」那道门挡掉，
    /// 于是外层拿不到任何信号，只能干等满一整个首帧预算。
    /// 用户日志里就是这么白等的：06:04:58.18「空清单立刻判不通」→ 06:05:02.74「没出画面（超时）」。
    private var failAt: [String: Date] = [:]
    private static let failHoldSec: Double = 20

    /// 最近一次「我们自己主动跳过了上游刷新」（播放优先 / 上游退避）。
    ///
    /// 给外层盯流用：这两种情况下 `rolling.lastAdvanceAt` 不动，但那是**我们没去问**，
    /// 不是上游停更。拿它当「上游 8 秒没出新片」的证据，就会把「我们在省面板配额」
    /// 变成「源死了」→ 判断流 → 重连 → 配额更紧 → 越省越黑。
    private var lastSuppressAt = Date.distantPast

    /// 最近 `seconds` 秒内有没有压掉过上游刷新
    func refreshSuppressed(_ seconds: Double = 12) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastSuppressAt) < seconds
    }

    /// 清单缓存的两档有效期：`freshSec` 内直接用；
    /// `staleSec` 内**先回旧的再后台更新**（回的时候内核一秒都不等）。
    ///
    /// **2026-12-24 夜 · 台湾成人/欧美「播一播就卡」的真正根子（实测）**
    ///
    /// 拿松视那批面板（台湾成人 7 台的唯一来源）实测：同一秒里连打 3 次清单，
    /// 回的是 `403 / 403 / 403`，整个面板对这台 IP 直接封；分片反而 17/17 全 200。
    /// 也就是说——**是「清单刷得太勤」把用户家 IP 打进了黑名单，不是片拉不动**。
    /// 播放器每过一个片长就要重读一次清单（10 秒片的源就是每 10 秒一次），
    /// 中继原来只缓存 1.6 秒，等于每次刷新都原样打到上游 → 面板判成爬虫 → 403 →
    /// 内核拿不到新片 → 停住等 → 用户看到「播一播就卡」，再严重点整区全黑。
    ///
    /// 所以两档都按「片长」重新定：
    /// · `freshSec` 3 秒：10 秒片的源，播放器 10 秒才来一次，3 秒内的直接回，请求量砍掉 2/3。
    ///   短于一个片长是必须的——不能把「新出的那片」也一起挡在缓存里。
    /// · `staleSec` 15 秒：上游抽风/被限时先用旧的顶住，让画面继续走，
    ///   同时后台去拿新的。顶不住 15 秒就是源真没了，那就该让上层换源，而不是干等。
    private static let freshSec: Double = 3.0
    private static let staleSec: Double = 15

    /// 上游被判「明确拒绝 / 被限流」之后，这段时间内**不再打它**，只用手上那份清单顶。
    ///
    /// 403（面板把客户端拒了）和 509（带宽配额用尽）都是「同一出口再打多少次都一样」的错，
    /// 越重试封得越久。退避期内一律回缓存，过期了才再试一次——用最小的请求量等它解封。
    private var backoff: [String: Date] = [:]
    /// 连续被拒（403/509）的次数：面板的封禁是分钟级的，退避必须一次比一次长
    private var refuseCount: [String: Int] = [:]
    private static let backoffRefusedSec: Double = 12
    private static let backoffFailSec: Double = 5

    /// 同一主机最多同时几条请求在飞。
    ///
    /// 台湾成人那批 7 个台全挂在同一块面板上，而面板实测只给 1~2 路。
    /// 中继这边「清单 + 预取 2 片 + 正在取的 1 片」很容易同时对它发 4 条，
    /// 面板立刻回 403 —— 这是自己把自己打死的典型。
    ///
    /// **2026-12-25 改：这本数挪到全局（`Net.HostConn`），中继不再自己数一遍。**
    /// 原因很实在：模块各数各的等于没数。面板那头数的是「这台客户端同时挂了几条 TCP」，
    /// 我们这边分裸流播放 / 清单 / 分片 / 探活四个地方各开一条，四个地方都觉得自己只有 1 条，
    /// 加起来照样 4 条 —— 实测 `max_connections=1` 的面板必回 403。现在一本账，
    /// 播放占着的时候清单和探活都让路（见 `serve` 的「播放优先」分支与 `Net.judge`）。
    /// 每条清单的 `#EXT-X-TARGETDURATION`（秒）。缓存有效期要按它算：
    /// YouTube 那批是 1 秒一片，播放器一秒就来要一次清单，缓存 3 秒等于卡住它；
    /// 台湾/欧美是 10 秒一片，缓存 3 秒反而把上游请求砍掉 2/3（面板就不会封我们）。
    private var targetDur: [String: Double] = [:]

    /// 占一个「这台机器上一条真实连接」的名额。等不到也照样放行 ——
    /// 这里是软限制，目的是别把面板打成 403，绝不能反过来把播放卡死。
    private func hostAcquire(_ u: URL, wait: Double = 2.5) -> String? {
        guard let h = u.host?.lowercased(), !h.isEmpty else { return nil }
        Net.HostConn.shared.acquire(h, wait: wait)
        return h
    }

    private func hostRelease(_ h: String?) {
        guard let h else { return }
        Net.HostConn.shared.release(h)
    }
    /// 正在后台更新的隧道 id，防同一个 id 叠一堆请求打上游
    private var refreshing: Set<String> = []
    /// 下一次请求这个 id 时必须绕过缓存去上游（后台刷新用）
    private var forceFresh: Set<String> = []

    /// 后台把这条清单更新回缓存。走本机隧道自己再请求一次，逻辑跟正常刷新完全一样，
    /// 免得把 serve() 里那一整套（换协议 / 换端口 / 换 CF 入口）复制一遍。
    private func kickRefresh(_ id: String) {
        lock.lock()
        if refreshing.contains(id) {
            lock.unlock()
            return
        }
        let p = port
        if p == 0 {
            lock.unlock()
            return
        }
        refreshing.insert(id)
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.forceFresh.insert(id)
            self.lock.unlock()
            guard let u = URL(string: "http://127.0.0.1:\(p)/pl/\(id)?fresh=1") else { return }
            var rq = URLRequest(url: u)
            rq.timeoutInterval = 8
            rq.cachePolicy = .reloadIgnoringLocalCacheData
            let t = self.session.dataTask(with: rq) { [weak self] _, _, _ in
                guard let self else { return }
                self.lock.lock()
                self.refreshing.remove(id)
                self.lock.unlock()
            }
            t.resume()
        }
    }

    /// 记下「这条地址刚判死」。key 用原始源地址（不是隧道 id），起播那边拿的是原始地址。
    private func markFail(_ url: String) {
        lock.lock()
        failAt[url] = Date()
        if failAt.count > 400 {
            for (k, v) in failAt where Date().timeIntervalSince(v) > Self.failHoldSec {
                failAt.removeValue(forKey: k)
            }
        }
        lock.unlock()
    }

    /// 这条源又正常了：清掉判死记录（同一个 id 对应同一个源地址）。
    private func clearFailId(_ id: String) {
        lock.lock()
        if let url = upstream[id] { failAt.removeValue(forKey: url) }
        lock.unlock()
    }

    /// 按隧道 id 记「这条源刚判死」（分片全取不到时用）。
    private func markFailId(_ id: String) {
        lock.lock()
        let url = upstream[id]
        lock.unlock()
        guard let url else { return }
        markFail(url)
    }

    /// 这条地址是不是刚刚被判死（20 秒内）。起播等待据此立刻跳下一条，不再干等首帧预算。
    func recentlyFailed(_ url: String) -> Bool {
        lock.lock()
        let at = failAt[url]
        lock.unlock()
        guard let at else { return false }
        return Date().timeIntervalSince(at) < Self.failHoldSec
    }

    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 10
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        session = URLSession(configuration: cfg)
        startListener()
    }

    // MARK: - 出口选择

    /// 必须出境的地址（YouTube 直播那批）走本地隧道；其余一律直连。
    /// 实测同一批分片：直连 6.8~12 Mbps，走节点只剩 0.4~4.8 Mbps —— 对普通境外源，多一跳就是减速。
    private func sessionFor(_ u: URL?) -> URLSession {
        guard let u,
              Tunnel.shared.shouldProxy(u.absoluteString),
              let ps = Tunnel.shared.proxiedSession else { return session }
        return ps
    }

    // MARK: - 上游请求头

    /// 给「中继替内核去取上游」的请求挂上正确的头。
    ///
    /// **115 云盘必须带登录态，而且两段要的东西不一样（2026-12-26 实测）：**
    /// · master 清单 `https://115.com/api/video/m3u8/<pickcode>.m3u8` → **没有 Cookie 直接 403**
    /// · 子清单 / 分片（`cpats01.115.com`，地址里带 `se=u,ua`）→ **认 UA，UA 不对 403**
    ///   （实测同一片：带 Cookie+115 UA 200、只带 115 UA 也 200、只带 Cookie 但普通 UA 403）
    /// 所以两样都得带，而且全程必须是同一个 UA —— 子清单的签名是按发 master 那个 UA 签的。
    ///
    /// 真机 102 日志里的 `上游不通 · 115.com · HTTP 403` 就是这里只写了
    /// `User-Agent: ZakaTV-iPad/1.0`、一个 Cookie 都没带。
    /// 真浏览器内核取到的 surrit cookie（`MavResolve` 写进来）。清单和分片都带上。
    private static var mavCookie = ""

    func setMavCookie(_ c: String) {
        Self.mavCookie = c
    }

    static func decorate(_ req: inout URLRequest) {
        let us = req.url?.absoluteString ?? ""
        // **MissAV 片源**：`c.surrit.com` / `d.surrit.com` 按 Referer + 浏览器 UA 放行，
        // 少一样 403（131 实测三种组合）。142 起 Referer 首选 `missav.live`（主站域名），
        // `.ws` 兜底 —— 见 `AppConfig.missavReferers` 的说明。
        if let h = req.url?.host, AppConfig.isMissavCDN(h) {
            req.setValue(AppConfig.missavUA, forHTTPHeaderField: "User-Agent")
            // **155：Referer 要用「那一部片的片源页」，不是域名根。**
            // 2026-12-30 实测页面发分片时带的是 `https://missav.live/cn/<slug>` 整条地址；
            // 之前一律发 `https://missav.live/`，这跟真浏览器对不上 —— 也是二十版里没验过的一格。
            if let page = MavTicketStore.shared.referer(forUpstream: us) {
                req.setValue(page, forHTTPHeaderField: "Referer")
            } else {
                req.setValue(AppConfig.missavReferer, forHTTPHeaderField: "Referer")
            }
            req.setValue("zh-TW,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
            // 128：把「真浏览器会带、App 原来没带」的那几个补上。
            // 同一地址机房出口 200 真清单、App 这边回 CDN 的拦截页，除了出口，
            // 请求特征是最可能被拿去做二次判定的地方 —— 补齐它，成本低、不伤别的源。
            req.setValue("*/*", forHTTPHeaderField: "Accept")
            // Origin 必须跟着当前 Referer 走：写死 .ws 的话，Referer 换成 .live 之后
            // 两个头互相矛盾，比不带更容易被判成伪造。
            req.setValue(AppConfig.missavReferer.hasSuffix("/")
                         ? String(AppConfig.missavReferer.dropLast())
                         : AppConfig.missavReferer,
                         forHTTPHeaderField: "Origin")
            req.setValue("cross-site", forHTTPHeaderField: "Sec-Fetch-Site")
            req.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
            req.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
            // **155：凭据从票务桥来（含 HttpOnly 的 cf_clearance）。**
            // 131/143 那两版只从 `document.cookie` 里捞 surrit 域的，读不到 HttpOnly 的通行证，
            // 等于每次原生请求都从门外重新撞一遍人机校验。现在按主机域整份带上。
            let jar = MavTicketStore.shared.cookie(forHost: h)
            let ck = jar.isEmpty ? Self.mavCookie : jar
            if !ck.isEmpty { req.setValue(ck, forHTTPHeaderField: "Cookie") }
            return
        }
        guard C115.isCloudHost(us) else {
            req.setValue("ZakaTV-iPad/1.0", forHTTPHeaderField: "User-Agent")
            return
        }
        req.setValue(C115.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        req.setValue(C115.cookie, forHTTPHeaderField: "Cookie")
    }

    // MARK: - 对外

    /// 这条地址最终会不会由**我们自己**去连上游（true = 上游那条 TCP 是我们开的）。
    ///
    /// 播放器要靠它分开两种播放：
    /// · true —— 内核连的是 `127.0.0.1`，真实的上游连接在中继手里，账由中继记；
    /// · false —— 内核**自己去连源站**（`.ts` / `.flv` 面板直链、`232.0.0.25:1234`
    ///   这类裸地址），那条 TCP 面板上看得见，账上不记就成了「账上空着，其实占着」——
    ///   探活与清单以为没人用，照打，而面板 `max_connections=1`，一打就 403。
    ///
    /// 1.10.23 那本全局连接账漏的就是这一格（见 `Net.HostConn.holdLive`）。
    func routesThroughRelay(_ url: String) -> Bool {
        guard port != 0 else { return false }
        return Self.needsRelay(url)
    }

    /// 需要改写的地址就换成本机中继地址，其余原样返回（一行没改的直接透传，零开销）。
    ///
    /// **同一个源地址永远回同一个 id** —— 重载/重连时上游状态和滚动窗口才不会丢。
    func wrap(_ url: String) -> String {
        guard routesThroughRelay(url) else { return url }
        // **本机中继自己的地址绝不能再套一层（真机 10:23 起播失败的根因）。**
        //
        // 磁力流是 `http://127.0.0.1:<本端>/bt/<infohash>`，路径最后一段是 40 位指纹（不含点），
        // needsRelay 按「没有扩展名的清单地址」判它要走中继 → 被包成 `/pl/<id>`。
        // 于是内核拿到的是清单地址，清单层再回去把那条 /bt/ 当 m3u8 拉 —— 4GB 的 mp4
        // 被当成文本往内存里读，字节全喂给了清单解析，播放器那条连接一个字节都收不到，
        // 20 秒后 ffmpeg 报 `Error reading HTTP response: Operation timed out`。
        // 日志上看着像「磁力没数据」，其实磁力一直在 4MB/s 地往清单层的缓冲区里送。
        if url.hasPrefix("http://127.0.0.1:\(port)/") { return url }
        let id = relayID(for: url)
        // 裸流（.ts）如果是「只对台湾 IP 开放」的那批（125.227.210.55），
        // 内核自己连一定超时 —— 必须由中继经本地 SOCKS 把字节流整条搬回来。
        // 判据用 isForcedHost：站点配置下发的那张表，改配置就能增删，不用重装 App。
        // 第二类：上游会周期性掐断的裸流（kstv 那批，一条连接只给约 10MB）。
        // 它们直连能出画面，但内核每次重连都会重置解码器 → 音画失步 / 花屏。
        // 交给中继续接，内核看到的是一条不断的长流。
        if Net.isRaw(url), let h = URL(string: url)?.host,
           Tunnel.shared.isForcedHost(h) || AppConfig.isRawRelayHost(h) {
            return "http://127.0.0.1:\(port)/raw/\(id)"
        }
        return "http://127.0.0.1:\(port)/pl/\(id)"
    }

    private func relayID(for url: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let exist = idByURL[url] { return exist }
        seq += 1
        let id = String(seq, radix: 36)
        idByURL[url] = id
        upstream[id] = url
        order.append(id)
        // 只留最近 400 条（一条直播的列表会被反复刷新，留够就不能把在播的那条挤掉）
        while order.count > 400 {
            let old = order.removeFirst()
            if let u = upstream.removeValue(forKey: old) {
                idByURL.removeValue(forKey: u)
                rolling.removeValue(forKey: old)
                segURL.removeValue(forKey: old)
                segBody.removeValue(forKey: old)
            }
        }
        return id
    }

    /// 新台起播前调用：把所有还在跑的裸流上游连接掐掉。
    ///
    /// 用 `shutdown(SHUT_RDWR)` 而不是 `close`：这些 fd 正被 `serveRaw` 的阻塞 `read()` 拿着，
    /// 我们在这里 close 会和它自己的收尾 close 撞成 double close（可能顺手关掉别的线程新开的 fd）。
    /// shutdown 只让那条连接立刻返回，close 仍由它的持有者做。
    func dropRawPipes(reason: String) {
        lock.lock()
        let fds = Array(liveRaw.values)
        for id in liveRaw.keys { killedRaw.insert(id) }
        liveRaw.removeAll()
        // **持锁 shutdown**：这是为了和 `closeRaw`（先出表、再 close）互斥。
        // 放到锁外就有个毫秒级空隙 —— 那边刚 close、这边快照里还留着那个 fd 号，
        // 而这个号可能已经被新连接复用了，一换台就把别人的连接掐死。
        // shutdown 是本地内核调用（微秒级、不阻塞），持锁做没有代价。
        for fd in fds { _ = shutdown(fd, SHUT_RDWR) }
        lock.unlock()
        guard !fds.isEmpty else { return }
        Diag.shared.addThrottled("换台：已主动断开 \(fds.count) 条旧裸流连接（\(reason)）",
                                 key: "raw.drop", seconds: 10)
    }

    /// 这条裸流是不是被我们主动掐掉的（是 → 别再续接）
    private func rawWasKilled(_ rid: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return killedRaw.contains(rid)
    }

    private func noteRawLive(_ rid: String, _ fd: Int32) {
        lock.lock()
        liveRaw[rid] = fd
        lock.unlock()
    }

    /// 一次裸流转发开始（不是续接）：清掉上一次留下的「主动断开」标记
    private func beginRawServe(_ rid: String) {
        lock.lock()
        killedRaw.remove(rid)
        lock.unlock()
    }

    /// **关上游 socket 的唯一入口。**
    /// 必须「先出表、再 close」：表里留着一个已经 close 的 fd，
    /// 换台时 `dropRawPipes` 就会去 shutdown 它 —— 而那个 fd 号可能已经被
    /// 别的线程的新连接复用了，等于一换台就把别人的连接掐死。
    private func closeRaw(_ rid: String, _ fd: Int32) {
        lock.lock()
        if liveRaw[rid] == fd { liveRaw.removeValue(forKey: rid) }
        lock.unlock()
        close(fd)
    }

    private func clearRawLive(_ rid: String) {
        lock.lock()
        liveRaw.removeValue(forKey: rid)
        killedRaw.remove(rid)
        lock.unlock()
    }

    // MARK: 接缝时刻（给外层「播放中盯流」用）

    /// 最近一次裸流续接开始的时刻。
    ///
    /// **为什么外层需要知道**：续接那一下中继要先「丢掉回退段、追上上一段末尾」，
    /// 实测追平 1.98 秒（台湾成人面板）/ 更快（kstv），这段时间转发给内核的字节是停的。
    /// 外层 monitor 的判据是「播放位置 20 秒没动就判断流」，接缝要是撞上就白判一次，
    /// 判完重连又回退十几秒 —— 那就是用户看到的「每 20 秒跳一段」。
    /// 所以接缝后的宽限期里，位置不动不算断流。
    private var lastRawSeamAt = Date.distantPast

    func markRawSeam() {
        lock.lock()
        lastRawSeamAt = Date()
        lock.unlock()
    }

    /// 最近 `seconds` 秒内是不是刚做过一次续接
    func recentlySeamed(_ seconds: Double = 6) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastRawSeamAt) < seconds
    }

    /// 中继最近一次**从上游真读到字节**的时刻。
    /// 用来把「位置不动」拆成两种完全不同的病：
    /// 中继还在收数据（`rawIdleSeconds` 很小）= 上游没问题、卡在内核那边；
    /// 中继也断了（数值变大）= 上游/线路的事。没有这个数字，日志里两种病长得一模一样。
    private var lastRawBytesAt = Date.distantPast

    func noteRawBytes() {
        lock.lock()
        lastRawBytesAt = Date()
        lock.unlock()
    }

    /// 中继已经多少秒没从上游收到字节（Infinity = 这次起播还没收过）
    func rawIdleSeconds() -> Double {
        lock.lock(); defer { lock.unlock() }
        guard lastRawBytesAt != .distantPast else { return .infinity }
        return Date().timeIntervalSince(lastRawBytesAt)
    }

    /// 每一次起播 / 换台都要先过这一下，把「上一台的中继状态」清干净。
    ///
    /// **为什么必须清（2026-12-25 实测）**：`rawIdleSeconds` 以前是全实例一个字段，
    /// 换台从不重置。用户 1.10.23 日志里 Blacked Raw（HLS 台）判断流时打的是
    /// 「中继 178.8 秒前还在收上游数据」—— 178.8 秒前 = 10:45:42.9，
    /// 那正是**上一台 Redlight HD 那条裸流**最后收字节的时刻；
    /// 而 Blacked Raw 是 HLS，从头到尾没往这个字段写过一次。
    /// 这次数值大、恰好判对；反过来（残值是 2 秒前）就会让真卡死显示成
    /// 「中继还在收、卡在内核」→ 不重连 → 真冻住。
    func beginSession() {
        lock.lock()
        lastRawBytesAt = .distantPast
        lastRawSeamAt = .distantPast
        lastPlaylistID = nil
        // 上游推进时刻一起重算：不刷的话，同一个台重连回来会立刻被判成
        // 「上游已经停更 30 秒」→ 刚接上又被判断流，来回打转。
        let now = Date()
        for k in Array(rolling.keys) { rolling[k]?.lastAdvanceAt = now }
        lock.unlock()
    }

    /// 上游清单已经多少秒没出新分片（Infinity = 这一轮还没拿到过清单）。
    ///
    /// 给外层 monitor 用：这个值变大 + 播放位置不动 = 上游真停更，立刻重连，
    /// 不必傻等满 20 秒。实测 Blacked Raw 那 20 秒就是白等的。
    func upstreamStaleSeconds() -> Double {
        lock.lock(); defer { lock.unlock() }
        guard let k = lastPlaylistID, let st = rolling[k] else { return .infinity }
        return Date().timeIntervalSince(st.lastAdvanceAt)
    }

    var relayedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return upstream.count
    }

    private static func needsRelay(_ url: String) -> Bool {
        let u = url.lowercased()
        guard u.hasPrefix("http") else { return false }
        // 解析接口（YouTube 那条 JSON 查询地址）不是清单也不是流：进中继只会白绕一圈，
        // 中继还会把非清单响应 302 回原地址，内核跟着去拉 JSON。
        if GwResolver.isGatewayEndpoint(url) { return false }
        // **115 云盘一律走中继（1.10.62 / 113）**：master / 子清单 / 分片 / 原档整片，
        // 115 全都要 Cookie + 它自己的 UA，内核手里没有登录态，直连恒定 403。
        // 以前 mp4 原档按「带扩展名的裸流」被判成不用中继 → 302 给内核 → 真机日志里那条
        // `HTTP error 403 Forbidden · cdnfhnfile.115.com` 就是它。
        if C115.isCloudHost(url) { return true }
        // 走隧道的主机（站点配置 `tunnel_hosts` 下发的，见 AppConfig）：
        // 这批地址直连是被运营商/源站掐死的，裸流尤其不能交回内核 ——
        // 内核是直连的，隧道只挂在 App 自己身上，所以必须进中继由我们转。
        if let h = URL(string: url)?.host, Tunnel.shared.isForcedHost(h) { return true }
        // 上游会断的裸流也要进中继（wrap 里走 /raw/）：断了由我们续，不让内核重连
        if let h = URL(string: url)?.host, AppConfig.isRawRelayHost(h) { return true }
        if u.contains("m3u8") || u.contains(".m3u") || u.contains("of-4gtv") || u.contains("playlist") {
            return true
        }
        // 没有扩展名的清单地址（实测 `/163189/cctv1`、`/hls/live` 这类）以前完全不走中继：
        // 源站给的是 `Content-Type: text/plain`，内核的 hls 解复用器看到「无扩展名 + 非 hls 类型」
        // 直接判 `Invalid data found when processing input` —— 表现就是点开这个台一直黑，
        // 换到别的源才出画面。走中继后中继会把类型改成 application/vnd.apple.mpegurl，正常起播。
        //
        // 判据只取「最后一段路径里没有点」：裸流/切片地址都带 `.ts` / `.flv` 或
        // `232.0.0.25:1234` 这种带点的端口段，不会被误拉进中继（中继对非清单响应是
        // 先等满 9 秒再回 302，真把裸流纳进来等于每次起播多等 9 秒）。
        let path = u.split(separator: "?").first.map(String.init) ?? u
        let last = path.split(separator: "/").last.map(String.init) ?? ""
        return !last.contains(".")
    }

    // MARK: - 监听

    private func startListener() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            Diag.shared.add("列表中继：socket 失败")
            return
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        // 对端关掉连接后再 send 不能把进程打死（见 App.swift 里的 SIGPIPE 说明）。
        // 连进程级的忽略都要设。这里再给监听 socket 也挂上，权当双保险。
        var nopipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nopipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)

        let brc = withUnsafePointer(to: &addr) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard brc == 0, listen(fd, 32) == 0 else {
            Diag.shared.add("列表中继：绑定 127.0.0.1 失败（\(brc)）")
            close(fd)
            return
        }

        var got = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nrc = withUnsafeMutablePointer(to: &got) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard nrc == 0 else {
            close(fd)
            return
        }
        port = UInt16(bigEndian: got.sin_port)
        listenFD = fd
        Diag.shared.add("列表中继就绪 · 127.0.0.1:\(port)")

        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { break }
                // 每条连接单独一个线程，不走全局并发队列：
                // 分片代理里每条连接都会阻塞等上游（最多十几秒），
                // 全局队列的线程是有限的——被这些阻塞调用占满后，连清单请求都排不进去，
                // 表现就是「点了台一直转圈、日志也不再往下走」。
                // 再加 read/write 超时：客户端把连接晾着不发/不读，线程也得能自己退出来。
                var np: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &np, socklen_t(MemoryLayout<Int32>.size))
                var rtv = timeval(tv_sec: 6, tv_usec: 0)
                setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &rtv, socklen_t(MemoryLayout<timeval>.size))
                var stv = timeval(tv_sec: 10, tv_usec: 0)
                setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &stv, socklen_t(MemoryLayout<timeval>.size))
                Thread.detachNewThread { self.serve(c) }
            }
        }
    }

    /// 磁力片：按 Range 从 App 内自带的磁力引擎边下边读，把字节直接喂给内核（mpv）。
    private func serveBT(_ fd: Int32, ih: String, req: String) {
        guard let s = MagnetEngine.shared.stream(ih) else {
            reply(fd, 404, "text/plain", Data("no torrent".utf8))
            return
        }
        let total = s.size()
        guard total > 0 else {
            reply(fd, 404, "text/plain", Data("empty".utf8))
            return
        }
        // **一条连接一个独立读游标（1.10.47 / 98）**：
        // 以前所有连接共用一个 Reader。mpv 起播会同时开两路 Range（文件头 + 尾部 moov），
        // 重连时旧连接也还没断气 —— 几路各自 Seek 同一个 Reader，readahead 谁铺开谁被打断，
        // 用户看到的就是「磁力实时 4MB/s、画面却停住」，内核那头还报
        // `Invalid NAL unit size` / `Packet corrupt`（97 版日志 10:50:12、10:50:50 两处）。
        guard let cur = s.newCursor() else {
            reply(fd, 404, "text/plain", Data("no cursor".utf8))
            return
        }
        defer { cur.close() }
        var start: Int64 = 0
        var end: Int64 = total - 1
        var code = 200
        var isHead = false
        for (i, line) in req.split(separator: "\r\n").enumerated() {
            let l = String(line)
            if i == 0 {
                if l.hasPrefix("HEAD ") { isHead = true }
                continue
            }
            let low = l.lowercased()
            guard low.hasPrefix("range:") else { continue }
            let v = l.dropFirst(6).trimmingCharacters(in: .whitespaces)
            guard v.hasPrefix("bytes=") else { continue }
            let spec = String(v.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
            let bits = spec.split(separator: "-", omittingEmptySubsequences: false)
            guard bits.count == 2 else { continue }
            let a = Int64(bits[0].trimmingCharacters(in: .whitespaces))
            let b = Int64(bits[1].trimmingCharacters(in: .whitespaces))
            if let a2 = a, let b2 = b { start = a2; end = b2 }
            else if let a2 = a { start = a2; end = total - 1 }
            else if let b2 = b { start = max(0, total - b2); end = total - 1 }
            code = 206
        }
        if start < 0 { start = 0 }
        if start >= total {
            sendAll(fd, Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(total)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        end = min(end, total - 1)
        if end < start { end = total - 1 }

        var head = code == 206 ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: video/mp4\r\n"
        head += "Accept-Ranges: bytes\r\n"
        head += "Content-Length: \(end - start + 1)\r\n"
        if code == 206 { head += "Content-Range: bytes \(start)-\(end)/\(total)\r\n" }
        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"

        // **起播前先把要的那一段抢到本地（真机 10:23 的教训）。**
        // 以前是把请求头一写就开始读，读不到就干等：播放器等满它自己的 20 秒超时，
        // 判「读响应超时」，然后整条片被判死。现在先花几秒把首段坐实，
        // 播放器一开就能拿到字节，边播边下这段缓冲由后面的读流接力。
        let wantHead: Int64 = 768 << 10
        let tp = Date()
        // **预算 8 秒 → 2.5 秒（1.10.50）。** 真机 12:30:19：
        //   `磁力请求 ddeec9ea · Range 0-… · 预取 0KB / 用了 8.1 秒 · 0 B/s`
        // 那 8 秒播放器一个响应头都没拿到，等于白站着。现在引擎按实测速率算过账，
        // 明显来不及就立刻返回，这里也跟着缩短：先把响应头发出去，让播放器自己慢慢等，
        // 读流那边每 300ms 重试一次，拿到一块就往外送。
        let primed = cur.prime(start, want: wantHead, timeoutMs: 2500)
        let pnote = cur.primeNote()
        Diag.shared.addThrottled("磁力请求 \(ih.prefix(8)) · Range \(start)-\(end) · 预取 \(primed / 1024)KB / 用了 \(String(format: "%.1f", Date().timeIntervalSince(tp))) 秒 · \(MagnetEngine.shared.speedText(ih))\(pnote.isEmpty ? "" : " · " + pnote)",
                                 key: "relay.bt.req.\(ih)", seconds: 6)

        sendAll(fd, Data(head.utf8))
        if isHead { return }

        var off = start
        let chunk: Int64 = 256 << 10
        // 卡死看门狗：4K 种子做种的人少，某个 piece 可能永远等不到。
        // 以前 Read 会一直阻塞 → 中继线程挂在那儿 → 播放器无限转圈，日志一个字都不再往下走。
        // 现在 30 秒没有任何新字节就主动把任务掐掉、断开这条连接，让播放器重连/换源。
        let guard_ = NSLock()
        var lastMove = Date()
        var finished = false
        let stall = Thread {
            while true {
                Thread.sleep(forTimeInterval: 5)
                guard_.lock()
                let done = finished
                let idle = Date().timeIntervalSince(lastMove)
                guard_.unlock()
                if done { break }
                if idle > 60 {
                    // **只断这条连接，不杀任务（1.10.47 / 98）**。
                    // 以前这里 30 秒没字节就 `MagnetEngine.shared.stop(ih)` —— 停了任务就删缓存，
                    // 播放器重连回来得从 0 重下，于是「断 → 重下 → 更慢 → 再断」死循环。
                    // 现在任务和已下的字节全部留着，重连接着用；真没人给数据时上层会按速率说清。
                    Diag.shared.add("磁力读流 60 秒没有新数据 · 只断这条连接、任务留着（缓存不清，重连不从头下） \(ih.prefix(8)) · \(MagnetEngine.shared.speedText(ih)) · \(MagnetEngine.shared.peersText(ih))")
                    break
                } else if idle < 5 {
                    // 播放中每 5 秒报一次真实速率：卡不卡不用猜，日志里直接有数。
                    Diag.shared.add("磁力实时 \(MagnetEngine.shared.speedText(ih)) · \(MagnetEngine.shared.peersText(ih)) · 需要≈\(MagnetEngine.shared.needKBps(ih))KB/s")
                }
            }
        }
        stall.stackSize = 512 << 10
        stall.start()
        while off <= end {
            let n = Int(min(chunk, end - off + 1))
            guard let d = cur.read(off, n: n), !d.isEmpty else {
                // **空读 ≠ 流出错（1.10.47 / 98 的真因之一）**。
                // 磁力点播里某一块还没下到是常态。以前这里直接 break 断连接，
                // 播放器只能从头 Range 0 重下 —— 97 版 10:50:30 那次重连，
                // 预取 768KB 花了 17.4 秒、只有 175KB/s，越重连越慢就是这么滚起来的。
                // 现在原地等 300 毫秒再读同一段；确实 45 秒一个字节都不进来才放弃。
                guard_.lock(); let idleNow = Date().timeIntervalSince(lastMove); guard_.unlock()
                if idleNow > 45 {
                    Diag.shared.add("磁力读流 45 秒一个字节没进来 · 断开让内核重连 \(ih.prefix(8)) · \(cur.lastError()) · \(MagnetEngine.shared.speedText(ih))")
                    break
                }
                Thread.sleep(forTimeInterval: 0.3)
                continue
            }
            guard_.lock(); lastMove = Date(); guard_.unlock()
            if !Self.sendAllBytes(fd, d) { break }
            off += Int64(d.count)
        }
        guard_.lock(); finished = true; guard_.unlock()
    }

    // MARK: - 一次请求

    private func serve(_ fd: Int32) {
        defer { close(fd) }

        guard let req = readRequest(fd) else { return }
        let first = req.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else {
            reply(fd, 400, "text/plain", Data("bad request".utf8))
            return
        }
        let path = String(parts[1])
        // 磁力边下边播：清单里的 `vmg:<infohash>` 由 App 自己下，字节从 /bt/<infohash> 按 Range 出去
        if path.hasPrefix("/bt/") {
            let ih = String(path.dropFirst(4).split(separator: "?").first ?? "").lowercased()
            serveBT(fd, ih: ih, req: req)
            return
        }
        // 走隧道的裸流：整条字节流转发（见 wrap / serveRaw）
        if path.hasPrefix("/raw/") {
            let rid = String(path.dropFirst(5).split(separator: "?").first ?? "")
            serveRaw(fd, id: rid)
            return
        }
        // 115 云盘点播分片：`/sgc/<清单 id>/<片号>`（片号 → 真实地址在 segURL 里）
        if path.hasPrefix("/sgc/") {
            let rest = String(path.dropFirst(5)).split(separator: "?").first.map(String.init) ?? ""
            let bits = rest.split(separator: "/")
            guard bits.count == 2, let n = Int(bits[1]) else {
                reply(fd, 404, "text/plain", Data("bad cloud seg".utf8))
                return
            }
            lock.lock()
            let target = segURL[String(bits[0])]?[n]
            lock.unlock()
            guard let s = target, let cu = URL(string: s) else {
                reply(fd, 404, "text/plain", Data("cloud seg gone".utf8))
                return
            }
            // 115 的分片认 Cookie + 它自己的 UA；MissAV 的分片认 Referer + 浏览器 UA。
            // 两家都是「内核直连必 403」，都得由中继替它带对头。
            //
            // **2027-01-01（184）：115 分片改走 serveSegment，不再走 serveCloudFile。**
            //
            // 以前 115 每一片都新开一条 URLSession、下完才回给内核，没有缓存也没有预取：
            // · mpv 对同一片会重复请求（analyze / 重连 / 回退），每重复一次就是再下 3.7MB，
            //   iPad 那点带宽被反复吃干 —— 这就是「播一播就停」；
            // · 内核要下一片时才去取，取片那几秒没有任何数据进来，缓冲一空就 reconnect。
            // serveSegment 这条路本来就带着「内存缓存 + 命中后立刻预取下一片 + 403 退避」，
            // 直播分片一直靠它跑得稳，115 只是没接上。
            if C115.isCloudHost(cu.absoluteString) {
                serveSegment(fd, id: String(bits[0]), seqNo: n)
            } else if AppConfig.isMissavCDN(cu.host) {
                // **162：MissAV 的分片必须边收边发。**
                // 161 真机日志里「清单拿到了（71896 字节）、画面一个都不出、19 秒超时」就是卡在这一跳：
                // 原来这里走 servePlainSegment —— 一整片下完才回给内核，直连 8 秒 + 节点 10 秒，
                // 最坏 18 秒起步，而内核 20 秒就判死。页面代取那条兜底排在 18 秒之后，
                // 永远赶不上这条窗口，所以日志里「页面代取成功」一次都没出现过。
                serveMissavSegment(fd, url: cu, id: String(bits[0]), seq: n)
            } else {
                servePlainSegment(fd, url: cu)
            }
            return
        }
        // 分片走 /sg/<id>/<源站序号>；清单还是 /pl/<id>
        if path.hasPrefix("/sg/") {
            let rest = String(path.dropFirst(4)).split(separator: "?").first.map(String.init) ?? ""
            let bits = rest.split(separator: "/")
            guard bits.count == 2, let seqNo = Int(bits[1]) else {
                reply(fd, 404, "text/plain", Data("bad seg".utf8))
                return
            }
            serveSegment(fd, id: String(bits[0]), seqNo: seqNo)
            return
        }
        guard path.hasPrefix("/pl/") else {
            reply(fd, 404, "text/plain", Data("no".utf8))
            return
        }
        // 内核偶尔会带 ?query，去掉
        let id = String(path.dropFirst(4).split(separator: "?").first ?? "")

        lock.lock()
        let up = upstream[id]
        lock.unlock()
        guard let up, let u = URL(string: up) else {
            reply(fd, 404, "text/plain", Data("gone".utf8))
            return
        }

        // **兜底：上游是本机磁力流就直接按字节流交给内核。**
        // 正常情况下 wrap 已经不会再把这条件地址套进清单层（见 wrap 里的注释），
        // 但万一还有别的路径把它送进来（旧链接、缓存里的 id），这里必须挡住：
        // 把一条 4GB 的 mp4 当 m3u8 去解析，等于让播放器永远等不到字节。
        if u.path.hasPrefix("/bt/") {
            let ih = String(u.path.dropFirst(4)).lowercased()
            Diag.shared.addThrottled("清单层收到磁力流 · 已按字节流直出 · \(ih.prefix(8))",
                                     key: "relay.bt.passthru.\(ih)", seconds: 60)
            serveBT(fd, ih: ih, req: req)
            return
        }

        // **115 云盘的原档整片（mp4）：内核直连必 403，由中继带 Cookie 流式转发。**
        // 这条以前走「不是列表 → 302 交回内核」，真机 15:58:12.847 那条
        // `内核 ffmpeg: https: HTTP error 403 Forbidden`（cdnfhnfile.115.com）就是它。
        // 现在按 Range 原样透传、边收边发，拖进度照样能用；失败也只断这条，不动别的候选。
        if C115.isCloudHost(u.absoluteString), !u.absoluteString.contains(".m3u8") {
            serveCloudFile(fd, url: u, req: req)
            return
        }

        // **MissAV：手上有新鲜的票，就直接用票据里的清单原文（1.10.104 / 155）**
        //
        // 清单这一步只认页面身份：2026-12-30 同一台机器、同一条地址，
        // `curl`/`URLSession` 拿回来的是 403/挑战页，而片源页里 `fetch` 拿回来的是
        // 60645 字节真清单（`#EXTM3U` + 1866 条 `#EXTINF`）。补头、换出口、换域名都不改变这一点。
        // 票就是那次页面请求的原文，把它交给内核，等于让内核拿到「浏览器拿到的那一份」。
        //
        // **163：起播判定刚实取过这条地址，就用那份原文，不再打第二次 CDN。**
        //
        // 162 真机日志 23:29:36 那轮是这么浪费掉的：
        //   23:29:36.036 预检 `58696 字节 · 含 #EXTM3U`（真清单）
        //   23:29:36.245 判「直连可用 → 直接用」
        //   23:29:38.618 中继取同一条地址 `127088 字节 · 无 #EXTM3U`（拦截页）
        // 两次相隔 2.6 秒，第二次就是 CF 要挑战的那一次。手里明明有一份刚取到的真清单，
        // 却丢掉它再要一遍 —— 这一遍必被挡，然后内核 19 秒没画面。
        lock.lock()
        let pre = mavPreload[u.absoluteString]
        lock.unlock()
        if let pre, Date().timeIntervalSince(pre.at) < 180, AppConfig.isMissavCDN(u.host) {
            Diag.shared.addThrottled("MissAV 用起播判定实取的那份清单 · \(pre.text.count) 字节（不再打第二次 CDN）· \(id)",
                                     key: "relay.mavpre.\(id)", seconds: 30)
            serveMissavPlaylist(fd, text: pre.text, base: pre.base, id: id, skipCache: true)
            return
        }

        if AppConfig.isMissavCDN(u.host), u.absoluteString.contains(".m3u8"),
           let t = MavTicketStore.shared.get(upstream: u.absoluteString),
           let tb = URL(string: t.listURL) {
            Diag.shared.addThrottled("MissAV 用票据清单 · \(t.text.count) 字节（页面身份取的，不再撞 CDN）· \(tb.lastPathComponent)",
                                     key: "relay.mavticket.\(id)", seconds: 30)
            serveMissavPlaylist(fd, text: t.text, base: tb, id: id, skipCache: true)
            return
        }

        var r = URLRequest(url: u)
        r.timeoutInterval = 8
        r.cachePolicy = .reloadIgnoringLocalCacheData
        // 和内核用同一个 UA：不少源按 UA 分线路。
        // 115 云盘那条还要带上登录态（见 decorate：清单认 Cookie、分片认 UA，缺一样就 403）。
        PlaylistRelay.decorate(&r)
        r.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        // 0.4 秒内重读直接回缓存：ffmpeg 解析完清单、拉完片会立刻再来问一次，
        // 每次都同步打上游的话，片与片之间就多出一次往返。
        // 但不能给到 1 秒以上（实测片长 4 秒的源会被拖出片边界停顿）：
        // 播到片尾时播放器连刷两三次，缓存太长会让后几次都拿到旧清单、以为没新片。
        // **陈旧也先回，后台再去拿新的**（stale-while-revalidate）。
        //
        // 为什么非这么改：直播每过几秒就要重读一次清单，每次都同步打上游的话，
        // 内核这一下**必须等我们**（实测央视新源清单要 1.79 秒、欧美那批 0.3~0.4 秒）。
        // 等到这份清单，缓冲已经薄下去一截，mpv 就 `paused-for-cache` 停一下再追上来 ——
        // 用户说的「所有区所有台播着就卡顿一下、然后自己好」正是这个。
        // 现在：手上有 6 秒内的旧清单就先给它，让画面一直往前跑；新的由后台补回缓存，
        // 下次它来要就是新的了。直播清单旧一两秒无所谓（窗口里还有好几片）。
        lock.lock()
        let hit = cache[id]
        let force = forceFresh.remove(id) != nil
        let blocked = backoff[id]
        let td = targetDur[id] ?? 6
        lock.unlock()
        // 缓存有效期按片长算（见 targetDur 注释）：1 秒片给 0.6 秒，10 秒片给 3 秒。
        let freshSec = min(Self.freshSec, max(0.6, td * 0.35))
        // 上游刚被判「明确拒绝 / 限流」：退避期内一律用手上那份清单顶住，一次都不去打它。
        // 这是「别把用户家 IP 打成 403」的关键一步 —— 面板封的是出口，不是你这一条连接。
        //
        // **2026-12-25 真机日志逼出来的第二层**：以前这里还卡了 `age < staleSec(15 秒)`，
        // 退避期最长 120 秒，也就是退避后半段缓存一过期就回 502 —— 日志里
        // `06:37:54 / 06:37:59 内核 ffmpeg: http: HTTP error 502 ERR` +
        // `hls: Failed to reload playlist 0` 正是这个，紧接着就是「流给完了，原地续播」。
        // 明明是自己在退避，却把 502 塞给内核，等于让播放器以为源死了去重开——白折腾一遍。
        // 现在：退避期内只要手上有过 200 的清单就一直顶住（上限 90 秒，防的是几天前的陈货）。
        if !force, let b = blocked, b > Date(),
           let h = hit, h.status == 200, !h.body.isEmpty,
           Date().timeIntervalSince(h.at) < 90 {
            let wait = max(0, Int(b.timeIntervalSinceNow.rounded()))
            lock.lock(); lastSuppressAt = Date(); lock.unlock()
            Diag.shared.addThrottled("上游退避中（还剩 \(wait) 秒），先用上一份清单顶住 · \(id)",
                                     key: "relay.backoff.\(id)", seconds: 30)
            reply(fd, 200, h.type, h.body)
            return
        }
        // **播放优先（2026-12-25）**：这台机器的并发配额已经被真实播放占住了
        // （实测 2k 面板 max_connections=1、台湾那台 1~2 路）。
        // 这时候再为清单新开一条连接，就是拿自己的配额撞自己的配额：回 403，
        // 而播放器手里没新片就会以为源死了去重开 —— 用户看到的就是「播着跳一下再自己回来」。
        // 手上有过 200 的清单就一直顶住（上限 90 秒，防的是几天前的陈货），
        // 等播放那条腾出来，下一次刷新自然就走上游了。
        if !force, Net.HostConn.shared.saturated(Net.hostKey(u.absoluteString)),
           let h = hit, h.status == 200, !h.body.isEmpty,
           Date().timeIntervalSince(h.at) < 90 {
            lock.lock(); lastSuppressAt = Date(); lock.unlock()
            Diag.shared.addThrottled("面板并发已被播放占满，清单先用手上这份 · \(id)",
                                     key: "relay.share.\(id)", seconds: 30)
            reply(fd, 200, h.type, h.body)
            return
        }
        if !force, let hit {
            let age = Date().timeIntervalSince(hit.at)
            if let to = hit.redirect {
                if age < 0.4 {
                    replyRedirect(fd, to)
                    return
                }
            } else if hit.status == 200, !hit.body.isEmpty {
                if age < freshSec {
                    reply(fd, hit.status, hit.type, hit.body)
                    return
                }
                if age < Self.staleSec {
                    reply(fd, hit.status, hit.type, hit.body)
                    kickRefresh(id)
                    return
                }
            } else if age < 0.4 {
                reply(fd, hit.status, hit.type, hit.body)
                return
            }
        }

        // ① 协议优先：这个主机以前被证实「只有另一种协议能通」就直接走它，不再白等一轮失败。
        //
        // 病根在明文 80：欧美那批源全在 Cloudflare 后面、地址又都是 http://，
        // 国内运营商对 80 干扰极重，CF 边缘直接回 502（用户日志里整区 502 就是它）；
        // 同一条地址换 443 走 TLS 就 302 正常。记下来之后该主机所有台直接 443 起播。
        var res: FetchResult
        // MissAV 片源走自己的取数口（直连优先 → 走节点），**不再进下面那套欧美源阶梯**：
        // 118 真机日志 04:39:18 起播 → 04:39:42 内核才报超时（24 秒）：fetchMissav 3+8 秒失败后
        // 又接着走 换协议 / 换端口 / 换 CF 入口 / 再走节点 四轮，每轮 8 秒超时，把首帧预算耗光。
        var missavFast = false
        if let h = u.host, AppConfig.isMissavCDN(h) {
            // **MissAV 片源有自己一套取数，不走下面那套欧美源阶梯（1.10.66 / 117）。**
            //
            // 下面那套是给「源站活着、只是被运营商/Cloudflare 拧了一把」准备的：
            // 换协议 → 换端口 → 换 CF 入口 → 换节点，一层层加时间是按 9 秒起算的。
            // 而 MissAV 的 CDN 是「要么这里连不上（要节点）、要么带 Referer 就通」，
            // 套那一套的结果就是：连不上 → 8 秒超时 → 换协议 8 秒 → 换端口 6 秒……
            // 内核 4~5 秒早就判死跳线了。真机 21:12 那两条「1080p 5 秒 / 720p 15 秒」就是它。
            // 现在：直连只等 2 秒，不通立刻换节点并记住这台主机，后面一律走节点。
            res = fetchMissav(u)
            missavFast = true
        } else if let token = Self.memoGet(u), let mem = Self.memoParse(token),
           let preferred = Self.variant(u, scheme: mem.scheme, port: mem.port) {
            res = fetch(preferred, using: nil)
            if !(200..<400).contains(res.status) || res.body.isEmpty {
                // 记忆过期（源站换了 / 网络变了）：清掉，退回原地址重来
                Self.memoClear(u)
                res = fetch(u, using: r)
            }
        } else {
            res = fetch(u, using: r)
        }

        // 509 = 源站自己的带宽配额用尽（日志 19:44:01 那条 HTTP error 509），
        // 403 = 源站已经把这台客户端拒了。这两种换端口、换 CF 入口都没用
        // （同一台机器、同一个出口配额），白等 9 秒还不如直接失败让内核跳下一条源。
        let hardRefused = (res.status == 509 || res.status == 403 || res.status == 407)

        // 403 隔半秒再来一次。
        //
        // 实测台湾成人那批面板（15.204.105.50）的 403 是「每秒最多几请求」的闸门，
        // 不是永久拒绝：隔一会儿再来就放行，而分片一直是 200。原来把它当硬死直接放弃，
        // 于是清单再也拿不到 → 播放器没新片 → 卡住。这里只补一次、绝不多打
        // （多打就是把面板惹毛、把用户家的 IP 封掉，那是整区全灭）。
        //
        // **2026-12-25 补：403 要分两种，混在一起处理是错的。**
        // ① 源站真拒（没权限 / 按出口 IP 封）—— 重试只加刑，退避。
        // ② **我们自己把它并发配额打满了**（实测 2k 面板 max_connections=1、
        //    台湾那台 1~2 路：单条 200，并发第二条立刻 403）。
        // ②的情况下判源死、换源全是错的：换源 = 再开一条新连接，配额更紧。
        // 判据用本机那本账：此刻同一台机器上不止一条在飞，就是 ②。
        // **403 / 407 / 509 先一律按「面板槽位冲突」处理（2026-12-25 实测定的口径）**：
        //   · 403 = 配额被占满 / 按出口拒；407 = Xtream 面板「你连接太多」的口径；
        //   · 509 = 带宽配额用尽。
        // 三个码的共同点是「同一条 URL 隔一两秒再来就好了」——实测 629205 第一次 407 / 0 字节，
        // 4 秒后同一条 URL 就 200、清单正常；用户自检里 21 Sextury 407 无备源、
        // Balkan Erotic 首源 407，两台备源都是通的。
        // 所以这里**退避重试两次（0.8 / 2.5 秒），同一条地址，绝不换源**：
        // 换源 = 再开一条新连接，配额只会更紧，越换越黑 ——
        // 用户日志里「切台后第一条不通、来回在第一第二条之间走」就是这么来的。
        if hardRefused, !missavFast {
            let clashKey = Net.hostKey(res.finalURL.absoluteString)
            let selfClash = Net.HostConn.shared.selfClash(clashKey)
            if selfClash { Net.HostConn.shared.shrink(clashKey) }
            let firstCode = res.status
            for wait in [0.8, 2.5] {
                usleep(useconds_t(wait * 1_000_000))
                let again = fetch(res.finalURL, using: nil)
                if (200..<400).contains(again.status), !again.body.isEmpty {
                    res = again
                    Diag.shared.addThrottled("清单 \(firstCode) 是面板槽位冲突（本机 \(Net.HostConn.shared.liveCount(clashKey)) 条在飞），退避 \(wait) 秒后已拿到清单 · \(id)",
                                             key: "relay.selfclash.\(id)", seconds: 30)
                    break
                }
                res = again
                if again.status != 403 && again.status != 407 && again.status != 509 { break }
            }
        }

        // 欧美源的 403 跟上面那种不是一回事：**按来源地域拒**，原地退避多少次都好不了。
        //
        // 2026-12-25 实测（同一分钟、同一地址、两套出口）：2k.tstvs.com 与 primep2.tv
        // 亚洲出口恒 403，换非亚洲出口立刻 200 且 20 秒 8~11MB。所以这类主机拿到
        // 403/407 时不该再退避，直接借节点换出口（节点顺序里美国1/日本1 排头，见 SsPool.order）。
        if hardRefused, (res.status == 403 || res.status == 407),
           let h = u.host, AppConfig.isWestHost(h),
           !Tunnel.shared.isForcedHost(h), Tunnel.shared.port != 0 {
            Tunnel.shared.forceHost(h)
            let via = fetch(u, using: nil)
            if (200..<400).contains(via.status), !via.body.isEmpty {
                Diag.shared.addThrottled("欧美源 \(res.status) 是按出口地域拒（亚洲出口拿不到），换出口后通 · \(h)（这台以后都走节点）",
                                         key: "relay.west.\(h)", seconds: 300)
                res = via
            } else {
                Tunnel.shared.releaseHost(h)
            }
        }

        // ⓪ 连接层就失败（status == 0：TCP 建不起来 / TLS 握手不过）→ 直接借用户的节点。
        //
        // 判据要和「源站回了 502」分开：502 是边缘能到源站、只是出错，换协议换端口换 CF 入口
        // 才管用；status==0 是这批 IP 根本连不上（运营商掐的），换什么都白搭 —— 台湾龙华那 7 台
        // （cdn.qd.je / 8.fast.hidns.vip）就是这一种，用户端 6 秒连接超时、我这边 5.7MB/s。
        // 先走节点，别把起播拖成 8 秒 × 3 轮。
        if !hardRefused, !missavFast, res.status == 0,
           let h = u.host, !Tunnel.shared.isForcedHost(h),
           Tunnel.shared.port != 0, Tunnel.shared.proxiedSession != nil {
            Tunnel.shared.forceHost(h)
            let viaTunnel = fetch(u, using: nil)
            if (200..<400).contains(viaTunnel.status), !viaTunnel.body.isEmpty {
                Diag.shared.addThrottled("直连连不上，改走你的节点 · \(h)（这台以后都走节点）",
                                         key: "relay.tunnel0.\(h)", seconds: 300)
                res = viaTunnel
            } else {
                Tunnel.shared.releaseHost(h)
            }
        }

        // 上游没给东西（连不上 / 5xx / 空 body）就换另一种协议再试一次。
        //
        // 为什么必须这样：欧美那批源站的域名挂在 Cloudflare 后面，
        // 实测同一台机器 http 走 80 会被边缘回 502（国内尤其常见），而 https 443 直接 302 正常。
        // 以前只认原地址、一次失败就当源坏了，整区点开全是 502。
        if !hardRefused, !missavFast, (!(200..<400).contains(res.status) || res.body.isEmpty) {
            if let alt = Self.otherScheme(u) {
                let altRes = fetch(alt, using: nil)
                if (200..<400).contains(altRes.status) && !altRes.body.isEmpty {
                    // 记下来：这个主机以后直接走这条协议，不再先撞一次 502
                    Self.memoSet(u, Self.memoToken(scheme: alt.scheme ?? "http", port: alt.port))
                    Diag.shared.addThrottled("上游改走 \(alt.scheme ?? "?") 才通 · \(u.host ?? "")（该主机以后直接走它）",
                                             key: "relay.alt.\(id)", seconds: 120)
                    res = altRes
                } else if res.status == 0 {
                    // 两个协议都不行时，把 https 那次的具体失败原因留下来（比 http 那次更有诊断价值）
                    res.error = "http:\(res.error ?? "-") / \(alt.scheme ?? "?"):\(altRes.error ?? "\(altRes.status)")"
                }
            }
        }
        // ② 还不行就换 Cloudflare 支持的备用端口再打一遍（主解法，实测 2082 通）。
        //
        // 那批源全在 Cloudflare 后面，国内运营商偏偏只盯 80/443 —— 用户日志里欧美区整片 502
        // 就出在这两条上。CF 官方支持 HTTP 走 2082，而 2082 基本没人干扰。
        // 实测 2k.tstvs.com:2082 连打三次：清单 200 / 520 字节，分片直连源站 4.37MB / 1.75 秒，
        // 再换 4 个频道也全部有清单。同段其他端口(8080/8880/2052/2086/2095)回 521，不收录。
        if !hardRefused, !missavFast, (!(200..<400).contains(res.status) || res.body.isEmpty) {
            if let (alt, usedPort) = fetchViaAltPort(u) {
                Self.memoSet(u, Self.memoToken(scheme: "http", port: usedPort))
                Diag.shared.addThrottled("换端口才通 · \(u.host ?? "") → :\(usedPort)（该主机以后直接走它）",
                                         key: "relay.port.\(id)", seconds: 120)
                res = alt
            }
        }
        // 还不行就换 Cloudflare 入口 IP 再打一遍。
        //
        // CF 是 Anycast 网络：同一个域名换成池里任意一个入口 IP、Host 头仍带原域名，
        // 命中的就是另一台 CF 边缘节点。国内最常见的正是「某一个节点抽风，边缘直接回 502」，
        // 而源站本身是好的（实测同一条地址换 IP 就 302 正常、分片 200）。
        if !hardRefused, !missavFast, (!(200..<400).contains(res.status) || res.body.isEmpty) {
            if let alt = fetchViaCFEntry(u) {
                Diag.shared.addThrottled("换 CF 入口才通 · \(u.host ?? "") → \(alt.finalURL.host ?? "")",
                                         key: "relay.cf.\(id)", seconds: 120)
                res = alt
            }
        }
        // ⑤ 直连全部折了，最后一条路：走用户自己的节点再打一遍。
        //
        // 从哪里挖出来的：台湾龙华那 7 台（cdn.qd.je → 8.fast.hidns.vip）在用户家里
        // 「6 秒没响应」，我这边 5.7MB/s 拉得飞快 —— 不是源死，是他家联接到那几个
        // Cloudflare 边缘 IP 连 TCP 都建不起来。这种换协议、换端口、换 CF 入口都没用
        // （全是同一批被掐的 IP），只有借他的节点出境。
        // 只对这台主机生效，成功后记住，其它区一行不动。
        //
        // **2026-12-25 收紧：只认连接层失败才算「直连不通」。**
        // 真机日志（Penthouse Gold 31.43.191.125）：
        //   06:37:26 直连起播 → 出画面 ✔
        //   06:37:31 直连不通，改走你的节点（这台以后走节点）   ← 其实是清单刷新被 403
        //   06:37:43 上游不通 · HTTP 403  → 断流 → 原地续播
        // 403/509 是源站**按出口 IP 限流**，换节点（另一个出口）只会更容易撞 403，
        // 而且 forceHost 是永久的：一次误判，这台以后一直绕节点，越绕越黑。
        // 所以：status==0（连不上/超时/被 RST）或 200 但 body 空（被中间设备吞）才升格；
        // 4xx/5xx 一律不升格，交给上面的退避去等它解封。
        if !hardRefused, !missavFast, Self.isConnectFailure(res),
           let h = u.host, !Tunnel.shared.isForcedHost(h), !Self.isLoopback(h),
           Tunnel.shared.port != 0, Tunnel.shared.proxiedSession != nil {
            Tunnel.shared.forceHost(h)
            let viaTunnel = fetch(u, using: nil)
            if (200..<400).contains(viaTunnel.status), !viaTunnel.body.isEmpty {
                Diag.shared.addThrottled("直连不通，改走你的节点 · \(h)（这台以后走节点）",
                                         key: "relay.tunnel.\(h)", seconds: 300)
                res = viaTunnel
            } else {
                // 走节点也不通 → 撤掉，免得以后每次都白绕一圈
                Tunnel.shared.releaseHost(h)
                if res.status == 0 {
                    res.error = "\(res.error ?? "直连失败") / 节点:\(viaTunnel.error ?? "HTTP \(viaTunnel.status)")"
                }
            }
        }
        // ⑥ **走隧道的源，连接层失败要换节点重取一次（1.10.108 / 158）。**
        //
        // 157 真机日志（东森新闻）：
        // ```
        // 15:58:34  隧道 · 日本-Pro家宽-03 3 秒没给一个字节（这个节点对这台主机不通），换下一个
        // 15:58:34  起播 http://50.7.38.210:8072/ettvnews/playlist.m3u8
        // 15:58:46  上游不通 · 50.7.38.210 · http:网络连接已中断
        // 15:58:46  内核 ffmpeg: http: HTTP error 502 ERR
        // ```
        // 节点首字节 3 秒不给就被拉黑（这一步是对的），但中继**拿着那条已经废掉的连接
        // 直接回 502**：内核等满首帧预算，判死，这台只有一条源，于是「所有候选都不通」。
        // 换节点本来是现成的能力（`openTunnel` 会把拉黑的排到最后），只是没人再问一次。
        // 现在：连接层失败（超时 / RST / SSL）且这台走隧道 → 重取一次，自然就落到别的节点。
        if res.status == 0, let h = u.host, Tunnel.shared.shouldProxy(u.absoluteString) {
            Diag.shared.addThrottled("上游连接断了 · 换节点重取一次 · \(h)",
                                     key: "relay.retrynode.\(id)", seconds: 30)
            let again = fetch(u, using: nil)
            if (200..<400).contains(again.status), !again.body.isEmpty {
                Diag.shared.addThrottled("换节点后取到了 · \(h) · \(again.body.count) 字节",
                                         key: "relay.retrynode.ok.\(id)", seconds: 120)
                res = again
            }
        }
        let body = res.body
        let finalURL = res.finalURL
        let status = res.status
        if status == 0 || status >= 400 {
            // 起播那边靠这条记录立刻跳下一条，不用等满首帧预算
            markFailId(id)
            if u.path.hasPrefix("/bt/") {
                // 磁力片走的是本机引擎：这条「上游」不是源站，是 iPad 自己那个 /bt/<infohash>。
                // **判据必须用真实数字**：以前这里一律写「这是种子没人做种」，
                // 而真机 10:24 那次整条磁力正在 4MB/s 地下、peers=11 seeds=11 ——
                // 日志里两句话互相打脸，把人往「换片源」上带，方向全错。
                // 现在分开说：速率>0 是「起始段没下到」，速率=0 才是「没人给数据」。
                let ih = u.lastPathComponent.lowercased()
                let spd = MagnetEngine.shared.speedKBps(ih)
                let prs = MagnetEngine.shared.peersText(ih)
                if spd > 0 {
                    Diag.shared.addThrottled("磁力流没交出字节 · 但下载在跑 \(spd)KB/s · \(prs) · 卡在起始段没下到（不是没人做种）",
                                             key: "relay.bt.fail.\(id)", seconds: 20)
                } else {
                    Diag.shared.addThrottled("磁力流没字节 · 速率 0 · \(prs) · 没人在给数据",
                                             key: "relay.bt.fail.\(id)", seconds: 20)
                }
            } else {
                Diag.shared.addThrottled("上游不通 · \(u.host ?? "") · \(res.error ?? "HTTP \(status)")",
                                         key: "relay.fail.\(id)", seconds: 60)
            }

            // **2026-12-24 夜 · 这一步是「播一播卡住」的直接解药。**
            //
            // 以前上游一回 403/502 就直接给内核 502：播放器手里没有新片，
            // 停在片边界干等，等到它的重读次数用尽就判这条源死、跳片或整台重开。
            // 而实测松视那批面板是「封几秒又放行」的短时闸门（分片 17/17 全 200，
            // 只有清单被 403）——也就是说这时候源其实是好的，只是不让你刷太勤。
            //
            // 现在：把上游关小黑屋一段（403/509 更久），同时立刻把上一份清单交回内核，
            // 让画面继续往前走；等它解封了，下一次刷新自然又拿到新片。
            lock.lock()
            if status == 403 || status == 509 {
                // **2026-12-24 夜实测**：这面板一封就是几分钟起步（连打 3 次 → 第 3 次 403，
                // 停手 100 秒仍 403，停手 6 分钟还是 403）。所以 12 秒退避根本不够 ——
                // 退完再打一次等于把封禁续期，用户那边就一直黑着。
                // 改成 12 → 24 → 48 → 96 → 120 秒递增，并且把这台机器的状态同步给探活层，
                // 让预热/起播探活也一起绕开它（不然预热几秒后又把它打一次）。
                let n = (refuseCount[id] ?? 0) + 1
                refuseCount[id] = n
                let secs = min(Self.backoffRefusedSec * pow(2, Double(min(n - 1, 4))), 120)
                backoff[id] = Date().addingTimeInterval(secs)
                let hostKeyStr = "\(u.host ?? ""):\(u.port ?? (u.scheme == "https" ? 443 : 80))"
                // MissAV 的 CDN 回 403 只说明「这次没带对 Referer / 走了机房出口」，
                // 不是源站限流。写进惩罚名单只会让后续清单和分片一起被拖住 —— 跳过。
                if !AppConfig.isMissavCDN(u.host) {
                    Task { await Net.HostGate.shared.penalize(hostKeyStr, base: secs) }
                }
            } else {
                backoff[id] = Date().addingTimeInterval(Self.backoffFailSec)
            }
            let prev = cache[id]
            lock.unlock()
            if let prev, prev.status == 200, !prev.body.isEmpty,
               Date().timeIntervalSince(prev.at) < Self.staleSec {
                Diag.shared.addThrottled("上游 \(status) · 先用上一份清单顶住 · \(u.host ?? "")",
                                         key: "relay.keep.\(id)", seconds: 30)
                reply(fd, 200, prev.type, prev.body)
                return
            }
        }
        if status == 509 {
            Diag.shared.addThrottled("源站带宽配额已用尽（509）· \(u.host ?? "") · 换下一条源，等它自己恢复",
                                     key: "relay.509.\(u.host ?? "")", seconds: 300)
        }

        // 有些源站回 gzip / deflate，URLSession 不一定会替我们解
        let text = Self.decodeText(body) ?? ""
        let looksPlaylist = text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U")

        // **115 云盘：master → 子清单 → 分片，全程由中继带登录态走完（1.10.62 / 113）。**
        // 这一段的意义是把「115 的东西不能交给内核」落到代码里：
        // 内核没有 Cookie，任何一条 115 地址被 302 过去都是 403，等于主动把候选送去死。
        if looksPlaylist, C115.isCloudHost(finalURL.absoluteString) {
            serveCloudPlaylist(fd, text: text, base: finalURL, id: id)
            return
        }

        // **MissAV 片源（1.10.64 / 115）**
        // master 由中继自己挑最高档、自己带 Referer 去取子清单；
        // 媒体清单一律**整表保留**（点播全片表，走直播那套滑动窗口会被裁成尾巴，
        // 点开就从片尾起、想拖进度没片 —— 115 那次踩过同一个坑）。
        if looksPlaylist, AppConfig.isMissavCDN(finalURL.host) {
            serveMissavPlaylist(fd, text: text, base: finalURL, id: id)
            return
        }

        if !looksPlaylist {
            // 解析接口回的是 JSON —— 绝不能 302 回原地址让内核去拉：
            // 内核跟着 302 拿到的是一坨文本，报 `Failed to recognize file format`，
            // 表现就是「出画面一下、播十秒断流、再换源」。直接判这条不通，让起播跳下一条。
            if GwResolver.isGatewayEndpoint(finalURL.absoluteString), (200..<400).contains(status) {
                markFailId(id)
                Diag.shared.addThrottled("解析接口被当播放地址 · 已拦下 · \(finalURL.host ?? "")",
                                         key: "relay.gwend.\(id)", seconds: 60)
                reply(fd, 502, "text/plain", Data("gateway endpoint".utf8))
                return
            }
            // 不是列表：把最终地址交回内核，它自己去拉（不在这里转发大文件）
            if (200..<400).contains(status) {
                lock.lock()
                cache[id] = CacheEntry(at: Date(), body: Data(), type: "text/plain", status: 302,
                                       redirect: finalURL.absoluteString)
                lock.unlock()
                replyRedirect(fd, finalURL.absoluteString)
            } else {
                reply(fd, 502, "text/plain", Data("upstream \(status)".utf8))
            }
            return
        }

        let fixed = rewrite(C115.isCloudHost(finalURL.absoluteString)
                            ? C115.pickVariant(text, want4K: C115.want4K(for: finalURL.absoluteString))
                            : text,
                            base: finalURL, id: id)
        // 空清单：源站偶尔就吐一个 8 字节的 `#EXTM3U` 头，里面一片都没有。
        // 辽宁那台北方广电中转就是这样（实测 8 条里 7 条好、1 条空）。
        // 以前这种会原样交给内核，内核报 Empty playlist 之后要干等一整个首帧预算
        // 才被判超时换源 —— 用户看到的就是「辽宁点开黑等 5 秒」。这里直接回错，马上跳下一条。
        let segCount = fixed.components(separatedBy: "\n").reduce(0) { acc, line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return (t.isEmpty || t.hasPrefix("#")) ? acc : acc + 1
        }
        if segCount == 0 {
            // **115 云盘的空 master（2026-12-26 真机 21:25:05 实测）。**
            //
            // 症状：第一条候选 `https://115.com/api/video/m3u8/<pickcode>.m3u8`
            // 0.5 秒就回「空清单立刻判不通 · 115.com」，内核对本地中继报 HTTP 502，
            // 于是跳去第二条原档 CDN（那条对任何请求头都 403）——三条候选全灭、整台停播。
            //
            // 而同一秒 `webapi.115.com/files/video` 是 200、`video_url` 也照给：
            // 登录态和出口都没问题，是这一个 master 这一下回了「只有 #EXTM3U、没有档位」的空壳。
            //
            // 所以 115 这条不能按普通直播源判死：
            //   ① 先原样重取一次（115 这个空壳是瞬时的，隔一次通常就好）
            //   ② 还空就把**原地址** 302 交回内核 —— 内核 http-header-fields 里带的就是
            //      同一套 Cookie + 115 UA，让它自己拉一次，等于换一条干净连接
            //   ③ 全程不 markFailId：否则「所有候选都不通」会把整台判死、直接停播
            if C115.isCloudHost(u.absoluteString) {
                let preview = String(text.prefix(120)).replacingOccurrences(of: "\n", with: "⏎")
                Diag.shared.addThrottled("115 空 master（\(body.count) 字节 / \(preview)）· 重取一次",
                                         key: "relay.c115empty.\(id)", seconds: 10)
                lock.lock()
                let already = cloudEmptyRetry.contains(u.absoluteString)
                if !already { cloudEmptyRetry.insert(u.absoluteString) }
                lock.unlock()
                if !already {
                    var r2 = URLRequest(url: u)
                    r2.timeoutInterval = 8
                    r2.cachePolicy = .reloadIgnoringLocalCacheData
                    PlaylistRelay.decorate(&r2)
                    r2.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                    let res2 = fetch(u, using: r2)
                    let text2 = Self.decodeText(res2.body) ?? ""
                    if (200..<400).contains(res2.status),
                       text2.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") {
                        let fixed2 = rewrite(C115.isCloudHost(u.absoluteString)
                                             ? C115.pickVariant(text2, want4K: C115.want4K(for: u.absoluteString))
                                             : text2,
                                             base: u, id: id)
                        let n2 = fixed2.components(separatedBy: "\n").reduce(0) { acc, line in
                            let t = line.trimmingCharacters(in: .whitespaces)
                            return (t.isEmpty || t.hasPrefix("#")) ? acc : acc + 1
                        }
                        if n2 > 0 {
                            let payload2 = Data(fixed2.utf8)
                            lock.lock()
                            cache[id] = CacheEntry(at: Date(), body: payload2,
                                                   type: "application/vnd.apple.mpegurl",
                                                   status: 200, redirect: nil)
                            lock.unlock()
                            clearFailId(id)
                            Diag.shared.addThrottled("115 重取拿到了（\(n2) 档）· \(u.host ?? "")",
                                                     key: "relay.c115ok.\(id)", seconds: 10)
                            reply(fd, 200, "application/vnd.apple.mpegurl", payload2)
                            return
                        }
                    }
                }
                clearFailId(id)
                Diag.shared.addThrottled("115 还是空 master · 302 交回内核自己拉（带内置登录态）",
                                         key: "relay.c115pass.\(id)", seconds: 10)
                replyRedirect(fd, finalURL.absoluteString)
                return
            }
            // 空清单是「这条明确没内容」，不是慢 —— 记下来让起播立刻跳，不要等首帧预算
            markFailId(id)
            Diag.shared.addThrottled("空清单立刻判不通 · \(finalURL.host ?? "")",
                                     key: "relay.empty.\(id)", seconds: 5)
            reply(fd, 502, "text/plain", Data("empty playlist".utf8))
            return
        }
        // 记下这条清单的片长（缓存有效期按它算，见 targetDur 注释）
        computeTargetDur(text, id: id)
        // 降噪（1.10.109 / 160）：这句原来按「台 id」每 5 秒刷一条。
        // 158 真机日志 20:07:41~20:08:27 连刷了 9 条一模一样的「984 字节」，
        // 同一时段的 `Packet corrupt` / `音画时间轴已错位` / 重连记录全被淹在里面，
        // 你贴给我之后我还得从里面捞真问题 —— 这说明这条日志本身设计错了。
        // 现在按主机聚合、30 秒一条，而且字节数变了才立刻记（清单真刷新时一条不漏）。
        Diag.shared.addThrottled("列表已补全绝对地址 · \(fixed.count) 字节 · \(finalURL.host ?? "")",
                                key: "relay.abs.\(finalURL.host ?? "").\(fixed.count)", seconds: 30)
        clearFailId(id)
        let payload = Data(fixed.utf8)
        lock.lock()
        // 这条源刚成功拿到清单：退避作废，下次照常来拿新的
        backoff.removeValue(forKey: id)
        refuseCount.removeValue(forKey: id)
        cache[id] = CacheEntry(at: Date(), body: payload, type: "application/vnd.apple.mpegurl",
                              status: 200, redirect: nil)
        if cache.count > 200 {
            // 别让缓存无限长（每条直播都会反复刷新）。
            // 先收出名单再删：在 for-in 里直接改字典会踩「边遍历边改」。
            let stale = cache.filter { Date().timeIntervalSince($0.value.at) > 30 }.map(\.key)
            for k in stale { cache.removeValue(forKey: k) }
        }
        lock.unlock()
        reply(fd, 200, "application/vnd.apple.mpegurl", payload)
    }

    // MARK: - 裸流转发（只对台湾 IP 开放的那批）

    /// 内核拿到的是一条 `http://127.0.0.1:port/raw/<id>`，真正的字节由这里经本地 SOCKS 搬回来。
    ///
    /// 为什么必须绕这一圈：mpv 是直连的，App 的隧道只作用于「App 自己发起的请求」。
    /// 台湾那 3 台（奧視2/3、Sex girl）的端口只对台湾 IP 开放，直连永远超时，
    /// 唯一能通的路就是用户在台湾的节点 —— 借 SOCKS 把整条 TS 流拉回来再喂给内核。
    /// 一条裸流上游通道：直连时 reader/writer 为 nil；走用户节点时负责加解密。
    private final class RawPipe {
        let fd: Int32
        private let writer: SsWriter?
        private let reader: SsReader?

        init(fd: Int32, writer: SsWriter? = nil, reader: SsReader? = nil) {
            self.fd = fd
            self.writer = writer
            self.reader = reader
        }

        func write(_ d: Data) -> Bool {
            guard let w = writer else { return SsIO.writeAll(fd, d) }
            return SsIO.writeAll(fd, w.encode(d))
        }

        /// 读一块明文。nil = 上游结束（EOF 或读超时）。
        func read() -> Data? {
            while let raw = SsIO.readSome(fd) {
                guard let rd = reader else { return raw }
                let plain = rd.feed(raw)
                if plain.isEmpty { continue }
                return plain
            }
            return nil
        }
    }

    /// 裸流转发。内核拿到的是 `http://127.0.0.1:port/raw/<id>`，字节由这里搬。
    ///
    /// 两条路，都是真机日志逼出来的：
    ///
    /// **A. 只对台湾 IP 开放的主机**（125.227.210.55）→ 经用户节点。
    /// 69 版日志里 SOCKS 握手成功、CONNECT 也成功（走的是香港1/香港3，延迟最低），
    /// 但上游 4 秒一个字节都不给 —— 这台机器只认台湾来源。所以这里做两件以前没有的事：
    /// ① 节点顺序台湾优先（Tunnel.rawTunnelNodes）；② **在内核同一条连接里依次换节点重试**，
    /// 不再「第一个节点拿不到数据就 502 让内核自己重连」（那样每换一次都从零开始）。
    ///
    /// **B. 上游会周期性掐断的裸流**（kstv 那批）→ 直连 + 上游断了自动续接。
    /// 实测：一条连接给 10.7MB 就 EOF（6.6 秒）。以前是内核自己重连，每重连一次
    /// 解码器就重置一次 → `Invalid audio PTS` / `Audio/Video desynchronisation` / 花屏。
    /// 现在断了由我们续，内核看到的是一条不断的长流。
    private func serveRaw(_ fd: Int32, id: String) {
        defer { clearRawLive(id) }
        beginRawServe(id)
        lock.lock()
        let up = upstream[id]
        lock.unlock()
        guard let up, let u0 = URL(string: up), let host = u0.host else {
            reply(fd, 404, "text/plain", Data("gone".utf8))
            return
        }
        let port = UInt16(u0.port ?? 80)
        let viaTunnel = Tunnel.shared.isForcedHost(host)

        // **占这台机器一个真连接名额（2026-12-25）**
        //
        // 播放是最该优先的那条：它在，探活/预热/清单刷新就都得让路
        // （实测 2k 面板 max_connections=1、台湾那台 1~2 路，多一条就是 403）。
        // 等最多 3 秒：换台时旧连接被 `dropRawPipes` shutdown，几毫秒就释放，
        // 3 秒足够。等不到也照样往下走 —— 绝不把起播卡在排队上。
        let connKey = "\(host):\(port)"
        let ownsConn = Net.HostConn.shared.acquire(connKey, wait: 3.0)
        defer { if ownsConn { Net.HostConn.shared.release(connKey) } }
        /// 上游最近一次给回来的 HTTP 状态码（403 要用来判「是不是自己撞满的」）
        var lastStatus = 0

        // 走节点的主机（台湾那三台）直连是必死的：隧道还没起就等它，别退化成 302 直连。
        // 以前退回直连的结果是内核白等 10 秒才 502，第一条候选就这么废掉了。
        if viaTunnel {
            // 等它两三秒（首启时隧道刚起来），但**不等也不放弃**：
            // 下面连节点用的是「直连节点」，不依赖那个本地 SOCKS 端口。
            // 以前这里 port==0 就退回 302 直连 —— 这类主机直连必死，内核白等 10 秒才 502，
            // 正好把「第一条候选」白白烧掉（日志里 Sex girl 第 1 条就是这么废的）。
            var waited = 0
            while Tunnel.shared.port == 0, waited < 25 {
                usleep(100_000)
                waited += 1
            }
        }

        /// 开一条上游：连（节点或直连）→ 发请求 → 读响应头。3xx 自己跟随，最多 4 跳。
        func openRaw(_ target: URL, _ node: SsNode?, _ depth: Int) -> (RawPipe, Data)? {
            guard let tHost = target.host else { return nil }
            let tPort = UInt16(target.port ?? 80)
            var conn: Int32?
            var writer: SsWriter?
            var reader: SsReader?

            if let nd = node {
                conn = SsIO.connect(nd.host, nd.port, timeout: 3.0)
                if conn == nil { conn = SsIO.connect(SsPool.fallbackIP, nd.port, timeout: 3.0) }
                guard let c = conn else { return nil }
                SsIO.setNoSigPipe(c)
                // 响应头阶段只给 2 秒：台湾节点到台湾目标，握手+首字节实测 <1 秒。
                // 2 秒还没响应就说明这个节点到不了那台机器（香港就是这种：CONNECT 成功、零字节），
                // 立刻换下一个，别把起播预算耗光。拿到头之后会放宽（见返回前）。
                //
                // 2 秒而不是 3 秒的原因：现在一条连接里要试到 5 个节点
                //（台湾 3 个 + 香港/日本 2 个兜底），3 秒 × 5 = 15 秒会超出 Store 给这类候选的
                // 20 秒首帧预算；2 秒 × 5 = 10 秒，既能兜底、又不至于让用户看着黑屏干等。
                SsIO.setReadTimeout(c, 2)
                var tg = Data([3])
                let hb = Data(tHost.utf8)
                tg.append(UInt8(hb.count)); tg.append(hb)
                tg.append(UInt8(tPort >> 8)); tg.append(UInt8(tPort & 0xff))
                let w = SsWriter(password: nd.password)
                guard SsIO.writeAll(c, w.handshake(tg)) else { close(c); return nil }
                writer = w
                reader = SsReader(password: nd.password)
            } else {
                conn = SsIO.connect(tHost, tPort, timeout: 6.0)
                guard let c = conn else { return nil }
                SsIO.setNoSigPipe(c)
                // 直连要跟 302（kstv 会跳到另一台服务器并带新 token），给 6 秒
                SsIO.setReadTimeout(c, 6)
            }
            guard let cfd = conn else { return nil }
            let pipe = RawPipe(fd: cfd, writer: writer, reader: reader)

            // HTTP/1.0：源站就不会用 chunked，字节可以原样转给内核
            let pathq = (target.path.isEmpty ? "/" : target.path)
                + (target.query.map { "?" + $0 } ?? "")
            let get = "GET \(pathq) HTTP/1.0\r\nHost: \(tHost)\r\n"
                + "User-Agent: ZakaTV-iPad/1.0\r\nConnection: close\r\n\r\n"
            guard pipe.write(Data(get.utf8)) else { close(cfd); return nil }

            var buf = Data()
            let sep = Data("\r\n\r\n".utf8)
            while buf.range(of: sep) == nil {
                guard let d = pipe.read(), !d.isEmpty else { break }
                buf.append(d)
                if buf.count > 16384 { break }
            }
            guard let r = buf.range(of: sep) else { close(cfd); return nil }
            let head = String(data: buf[..<r.lowerBound], encoding: .utf8) ?? ""
            let statusLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
            let code = statusLine.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
            lastStatus = code

            // kstv 那批是 302 到另一台服务器并带一次性 token：必须跟着走，而且续接要重新签
            if (300..<400).contains(code), depth < 4,
               let locLine = head.split(separator: "\r\n")
                   .first(where: { $0.lowercased().hasPrefix("location:") }) {
                let loc = String(locLine.dropFirst(9)).trimmingCharacters(in: .whitespaces)
                close(cfd)
                if let next = PlaylistRelay.absoluteURL(loc, base: target) {
                    return openRaw(next, node, depth + 1)
                }
                return nil
            }
            guard code == 200 || code == 206 else {
                close(cfd)
                return nil
            }
            // 进入流式转发：读超时放宽（低码率台一秒没包也正常，别当成断开去续接）
            SsIO.setReadTimeout(cfd, 15)
            return (pipe, Data(buf[r.upperBound...]))
        }

        // 候选：走节点的主机按台湾优先排。
        //
        // 以前只试前 3 个（对台湾专属主机来说全是台湾节点），三个不给数据就 502。
        // 但「只认台湾来源」未必绝对 —— 有些面板是**台湾优先放行、其它地区限速但有数据**。
        // 所以：台湾节点试完，再补 2 个非台湾节点（香港1 / 日本1）兜底；
        // 总预算 5×3 秒 = 15 秒，压在 Store 给这类候选的 20 秒首帧预算之内。
        var nodeOrder: [SsNode?] = []
        if viaTunnel {
            let cand = Tunnel.shared.rawTunnelNodes(host)
            let tw = cand.filter { $0.label.hasPrefix("台湾") }.prefix(3)
            let other = cand.filter { !$0.label.hasPrefix("台湾") }.prefix(2)
            for n in Array(tw) + Array(other) { nodeOrder.append(n) }
        } else {
            nodeOrder.append(nil)
        }

        var first: (RawPipe, Data)?
        var usedNode: SsNode?
        var lastTried: SsNode?
        var tried = 0
        var trace: [String] = []
        for n in nodeOrder {
            tried += 1
            lastTried = n
            if let got = openRaw(u0, n, 0) {
                first = got
                usedNode = n
                break
            }
            trace.append(n?.label ?? "直连")
        }
        // **403/509 + 账上挤着 = 我们自己把它的并发配额撞满了，不是源死（2026-12-25）**
        //
        // 实测那个 2k 面板账号 `max_connections=1`：单条 15 秒 200 / 20,031,836 B，
        // 并发第二条 0.4 秒直接 403。这种情况**绝不能换源** ——
        // 换源就是再开一条新连接，配额只会更紧，越换越黑；
        // 用户日志里「切台后第一条不通、来回在第一第二条之间走」就是它。
        // 让出 1.2 秒（同一条地址，不换 host），再来一次。
        // 403 / 407 / 509 都按槽位冲突处理，**同一台机器同一地址**退避重试两次（0.8 / 2.5 秒）。
        // 换主机/换节点是错的：换过去还是同一个账号、同一个配额，只是多开一条连接。
        // 407 尤其明确：Xtream 面板在并发超限时回它，不是「账号没权限」。
        if first == nil, lastStatus == 403 || lastStatus == 407 || lastStatus == 509 {
            let clash = Net.HostConn.shared.selfClash(connKey)
            if clash { Net.HostConn.shared.shrink(connKey) }
            let firstCode = lastStatus
            for wait in [0.8, 2.5] {
                usleep(useconds_t(wait * 1_000_000))
                first = openRaw(u0, lastTried, 0)
                if first != nil {
                    usedNode = lastTried
                    Diag.shared.addThrottled("裸流 \(firstCode) 是槽位冲突（本机同时 \(Net.HostConn.shared.liveCount(connKey)) 条），退避 \(wait) 秒后已接通 · \(host):\(port)",
                                             key: "raw.selfclash.\(host)", seconds: 30)
                    break
                }
                if lastStatus != 403 && lastStatus != 407 && lastStatus != 509 { break }
            }
        }
        guard let start = first else {
            // 失败**一定**要进日志，而且要知道试了谁。
            // 以前 key 只按 host 限流 60 秒：同一台第二个端口（1022 之后 55643、8917、62698）
            // 的失败全被吞掉，日志里看着就像「一个字都没试就 502」，白瞎一轮排查。
            let detail = viaTunnel
                ? "试了 \(tried) 个节点都不通（\(trace.joined(separator: "→"))）"
                : "直连不通"
            Diag.shared.addThrottled("裸流转发：\(detail) · \(host):\(port)",
                                     key: "raw.fail.\(host):\(port)", seconds: 15)
            reply(fd, 502, "text/plain", Data("raw".utf8))
            return
        }

        // 流式转发：不写 Content-Length，靠 close 收尾
        // kstv 那批：上游每 6~7 秒断一次，续接后要对缝（见 TsStitcher）。
        // 台湾那批走节点的不断流，直连那批才需要。
        let stitcher: TsStitcher? = (!viaTunnel && AppConfig.isRawRelayHost(host)) ? TsStitcher() : nil
        // 记着这条上游连接：换台时由 dropRawPipes 主动掐掉，别让它替下一台占住面板配额
        noteRawLive(id, start.0.fd)

        let outHead = "HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        guard SsIO.writeAll(fd, Data(outHead.utf8)) else {
            closeRaw(id, start.0.fd)
            return
        }
        if !start.1.isEmpty {
            stitcher?.passthrough(start.1)
            if !SsIO.writeAll(fd, start.1) {
                closeRaw(id, start.0.fd)
                return
            }
        }
        let viaLabel = usedNode.map { "\($0.label) · 经你的节点" } ?? "直连"
        Diag.shared.addThrottled("裸流转发已接通 · \(host):\(port)（\(viaLabel)）",
                                 key: "raw.ok.\(host)", seconds: 300)

        var cur: RawPipe? = start.0
        var reconnects = 0
        // 台湾那批面板只给 1~2 路连接，续太勤等于自己把它刷封；kstv 是纯直连，放开续
        let maxReconnect = viaTunnel ? 60 : 400
        /// 续接后是否处于「找缝」状态（丢弃回退段，等追上上一段末尾的关键帧）
        var seeking = false

        while let c = cur {
            cur = nil
            while let d = c.read() {
                noteRawBytes()
                var out = d
                if let st = stitcher {
                    if seeking {
                        out = st.seek(d)
                        if st.seamFound {
                            seeking = false
                            let how = st.gaveUp
                                ? "\(st.gaveUpReason)，直接接上"
                                : "PTS \(st.seamPTS)，丢掉回退段 \(st.droppedKB) KB"
                            Diag.shared.addThrottled("裸流续接已对齐 · \(how) · \(host):\(port)",
                                                     key: "raw.seam.\(host):\(port)", seconds: 20)
                        }
                    } else {
                        st.passthrough(d)
                    }
                }
                if out.isEmpty { continue }
                if !SsIO.writeAll(fd, out) {   // 内核那头断开（换台/退出）立刻收摊
                    closeRaw(id, c.fd)
                    return
                }
            }
            // 上游结束：这条连接先收好，再决定续不续
            closeRaw(id, c.fd)
            // 换台时被我们主动掐的：立刻收摊。绝不能当成「上游断了」去重连 ——
            // 那样旧台会立刻重新占住面板一条连接，下一台照样吃 509。
            if rawWasKilled(id) { return }
            if reconnects >= maxReconnect { break }
            reconnects += 1
            usleep(useconds_t(viaTunnel ? 300_000 : 150_000))

            // 续接用**原始 URL**重新开（kstv 每次都要重新 302 拿新 token），节点还是原来那个。
            // 连续 3 次开不起来就收手，让内核自己重连兜底（总比在这里空转强）。
            var next: (RawPipe, Data)?
            for attempt in 0..<3 {
                if attempt > 0 { usleep(useconds_t(300_000)) }
                if let got = openRaw(u0, usedNode, 0) { next = got; break }
            }
            guard let got = next else { break }
            // 接缝开始：告诉外层「接下来这一两秒没数据是正常的，别判断流」
            markRawSeam()
            if let st = stitcher {
                // 新连接从 DVR 缓冲给起（实测回退 8 秒）：进入找缝，先不往内核送
                st.beginSeek()
                seeking = true
                var head = st.seek(got.1)
                if st.seamFound {
                    seeking = false
                    let how = st.gaveUp
                        ? "\(st.gaveUpReason)，直接接上"
                        : "PTS \(st.seamPTS)，丢掉回退段 \(st.droppedKB) KB"
                    Diag.shared.addThrottled("裸流续接已对齐 · \(how) · \(host):\(port)",
                                             key: "raw.seam.\(host):\(port)", seconds: 20)
                }
                if !head.isEmpty, !SsIO.writeAll(fd, head) {
                    closeRaw(id, got.0.fd)
                    return
                }
            } else if !got.1.isEmpty, !SsIO.writeAll(fd, got.1) {
                closeRaw(id, got.0.fd)
                return
            }
            cur = got.0
            noteRawLive(id, got.0.fd)
            // 新连接刚开好、还没登记的那一小会儿正好撞上换台：这条必须立刻丢，
            // 否则它会替旧台继续占着面板连接（下一台照样吃 509）。
            if rawWasKilled(id) {
                closeRaw(id, got.0.fd)
                return
            }
            Diag.shared.addThrottled("裸流上游断开，已续接 · \(host):\(port) · 第 \(reconnects) 次",
                                     key: "raw.stitch.\(host)", seconds: 60)
        }
        if let left = cur { closeRaw(id, left.fd) }
    }

    /// 把 Location（可能是相对路径）解析成绝对 URL —— 续接和 302 跟随都要用
    private static func absoluteURL(_ loc: String, base: URL) -> URL? {
        if loc.hasPrefix("http://") || loc.hasPrefix("https://") { return URL(string: loc) }
        if loc.hasPrefix("//") { return URL(string: (base.scheme ?? "http") + ":" + loc) }
        guard var comp = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        let parts = loc.split(separator: "?", maxSplits: 1)
        if loc.hasPrefix("/") {
            comp.path = String(parts[0])
        } else {
            var dir = comp.path
            if let i = dir.lastIndex(of: "/") { dir = String(dir[..<i]) + "/" }
            comp.path = dir + String(parts[0])
        }
        comp.query = parts.count > 1 ? String(parts[1]) : nil
        return comp.url
    }

    // MARK: - 115 云盘（1.10.62 / 113）：登录态只在这里面走

    /// 带 115 登录态取一条地址。返回 nil = 连都没连上（不是 403，是没响应）。
    /// 只用于清单 / 首片实检这类小东西；整片走 `serveCloudFile` 的流式转发，绝不整包读进内存。
    private func cloudGet(_ url: String, range: String? = nil,
                          seconds: TimeInterval = 8) -> (status: Int, body: Data)? {
        guard let u = URL(string: url) else { return nil }
        var r = URLRequest(url: u)
        r.timeoutInterval = seconds
        r.cachePolicy = .reloadIgnoringLocalCacheData
        PlaylistRelay.decorate(&r)
        if let range = range { r.setValue(range, forHTTPHeaderField: "Range") }
        r.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let res = fetch(u, using: r)
        if res.status == 0 { return nil }
        return (res.status, res.body)
    }

    /// 115 的清单：master 由中继自己挑档、自己把子清单取回来，
    /// 内核永远只看到一份普通媒体清单。取不到就明确判这条不通 —— **绝不 302 给内核**：
    /// 内核手里没有 Cookie，任何一条 115 地址 302 过去都是 403（112 真机日志就是这么死的）。
    private func serveCloudPlaylist(_ fd: Int32, text rawText: String, base: URL, id: String, depth: Int = 0) {
        // 115 的 master 可能用 CR(0x0D) 单独换行（591 vs 596 字节差的就是 5 行换行），
        // 按 "\n" 切会整份当一行、双档好清单被判成空壳 —— 所有解析前先统一成 LF。
        let text = C115.normalize(rawText)
        // 这一部要不要 4K：全局开关，或清单里标了 4K 的单片名单（2026-12-31）。
        let want4K = C115.want4K(for: base.absoluteString)

        // ① master：按偏好一档一档试 —— 某一档被源站挡了（403/404）就退下一档。
        //    155 之前只挑一档、挡了只记一行日志，整部片就判死 —— 这是那个缺口。
        let tiers = C115.orderedVariants(text, want4K: want4K)
        if !tiers.isEmpty {
            var tried: [String] = []
            for (idx, v) in tiers.enumerated() {
                let vurl = absolute(v, base: base) ?? v
                let tier = Self.cloudTierName(vurl)
                var lastStatus = 0
                for attempt in 0..<2 {
                    guard let got = cloudGet(vurl) else { continue }
                    lastStatus = got.status
                    Diag.shared.addThrottled(
                        "115 子清单\(attempt == 0 ? "取回" : "重取") HTTP \(got.status) · \(got.body.count) 字节 · \(tier)",
                        key: "relay.c115var.\(id)", seconds: 20)
                    guard (200..<400).contains(got.status) else { continue }
                    let vt = Self.decodeText(got.body) ?? ""
                    if vt.contains("#EXTINF") {
                        if finishCloudPlaylist(fd, text: vt, base: URL(string: vurl) ?? base, id: id) { return }
                    } else if let segLine = Self.firstMediaLine(vt),
                              let seg = absolute(segLine, base: URL(string: vurl) ?? base),
                              let bytes = cloudProbe(seg), bytes > 0 {
                        // 子清单还没出分片，但首片能取到字节 —— 说明链路是好的，只是这一下清单没长齐，再要一次
                        Diag.shared.addThrottled("115 子清单没分片、首片实检 \(bytes) 字节 → 再取一次",
                                                 key: "relay.c115probe.\(id)", seconds: 20)
                        continue
                    }
                }
                tried.append("\(tier) HTTP \(lastStatus)")
                if idx + 1 < tiers.count {
                    Diag.shared.addThrottled("115 \(tier) 这档取不到（HTTP \(lastStatus)）→ 退下一档（共 \(tiers.count) 档）",
                                             key: "relay.c115down.\(id)", seconds: 15)
                }
            }
            markFailId(id)
            Diag.shared.addThrottled("115 各档都取不到分片（\(tried.joined(separator: " / "))）· 判这条不通（内核没登录态，不交它）",
                                     key: "relay.c115dead.\(id)", seconds: 15)
            reply(fd, 502, "text/plain", Data("cloud playlist unavailable".utf8))
            return
        }

        // ② 本来就是媒体清单（子清单被单独请求）
        if text.contains("#EXTINF") {
            if finishCloudPlaylist(fd, text: text, base: base, id: id) { return }
        }

        // ③ 真空壳（只有 #EXTM3U、没有档位没有分片）：原地址再取一次
        if depth < 1, let got = cloudGet(base.absoluteString), (200..<400).contains(got.status),
           let t2 = Self.decodeText(got.body),
           t2.contains("#EXTINF") || C115.bestVariant(t2, want4K: want4K) != nil {
            Diag.shared.addThrottled("115 空壳重取拿到了（\(got.body.count) 字节）· 再走一遍",
                                     key: "relay.c115shell.\(id)", seconds: 15)
            serveCloudPlaylist(fd, text: t2, base: base, id: id, depth: depth + 1)
            return
        }
        markFailId(id)
        Diag.shared.addThrottled("115 清单是空壳（\(text.count) 字节 / \(Self.m3uPreview(text))）· 判这条不通",
                                 key: "relay.c115empty2.\(id)", seconds: 15)
        reply(fd, 502, "text/plain", Data("cloud empty playlist".utf8))
    }

    /// 把一份 115 媒体清单（点播全片表）交给内核。
    ///
    /// **不能走 `rewrite`（2026-12-27 实测）**：那套是给直播做的滑动窗口 ——
    /// 会把 `#EXT-X-ENDLIST` 删掉、把 132~984 片裁成「最后 8 片」，
    /// 点开就从片尾开始播，想拖进度也没片（115 的转码清单是完整点播表，不是直播）。
    /// 这里整份原样保留（分片表、时长、ENDLIST 一个不动），只把每条地址换成本机的
    /// `/sgc/<清单id>/<片号>`，片号 → 真实地址存在 segURL 里，由中继带登录态代取。
    private func finishCloudPlaylist(_ fd: Int32, text rawText: String, base: URL, id: String) -> Bool {
        let text = C115.normalize(rawText)
        var out: [String] = []
        var map: [Int: String] = [:]
        var n = 0
        var keptDur = 0
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw)
            if line.hasSuffix("\r") { line.removeLast() }
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if t.hasPrefix("#") {
                if t.hasPrefix("#EXTINF") { keptDur += 1 }
                out.append(line)
                continue
            }
            guard let abs = absolute(t, base: base) else { continue }
            n += 1
            map[n] = abs
            out.append("http://127.0.0.1:\(port)/sgc/\(id)/\(n)")
        }
        guard n > 0 else {
            markFailId(id)
            Diag.shared.addThrottled("\(Self.podName(base))媒体清单里一条分片地址都没有 · 判这条不通",
                                     key: "relay.c115none.\(id)", seconds: 15)
            reply(fd, 502, "text/plain", Data("cloud playlist no segments".utf8))
            return true
        }
        var payloadText = out.joined(separator: "\n") + "\n"
        if !payloadText.hasPrefix("#EXTM3U") { payloadText = "#EXTM3U\n" + payloadText }
        let payload = Data(payloadText.utf8)
        lock.lock()
        segURL[id] = map
        cache[id] = CacheEntry(at: Date(), body: payload,
                               type: "application/vnd.apple.mpegurl", status: 200, redirect: nil)
        lock.unlock()
        clearFailId(id)
        // **起播预热（184）**：内核拿到清单后第一件事就是要第 1 片。
        // 以前这一片只能等内核来要、中继才去 115 取，取完 3~4MB 才出第一帧 ——
        // 真机上「点开先黑两秒、网一慢直接判死」就是这一段。先替它把前两片抢进缓存。
        prefetch(id: id, seq: 1)
        prefetch(id: id, seq: 2)
        // 交给内核的到底是什么（排查「内核说认不出格式」时这一行最有用）：
        // 只记头两行 + 总字节，不带分片签名。
        let headLines = payloadText.split(separator: "\n").prefix(2).joined(separator: " / ")
        Diag.shared.addThrottled("115 清单交给内核 · \(payload.count) 字节 · \(n) 片 · 头 \(String(headLines.prefix(72)))",
                                 key: "relay.c115hand.\(id)", seconds: 20)
        // 点播清单唯一的健康判据：分片地址数 ≥ #EXTINF 数（一一对应才说明整表都拿到了）
        let rate = keptDur > 0 ? "\(n)/\(keptDur)" : "\(n)"
        let podName = Self.podName(base)
        Diag.shared.addThrottled(podName == "MissAV "
                                 ? "MissAV 点播清单就绪 · \(payload.count) 字节 · 分片 \(rate)（整表保留，可拖进度）· 字幕包内"
                                 : "115 点播清单就绪 · \(payload.count) 字节 · 分片 \(rate) · (\(C115.want4K(for: base.absoluteString) ? "4K 3840×2160" : "1080P 1920×1080"))",
                                 key: "relay.c115ok2.\(id)", seconds: 20)
        reply(fd, 200, "application/vnd.apple.mpegurl", payload)
        return true
    }

    // MARK: - MissAV 片源（1.10.64 / 115）

    /// MissAV 的清单：master → 中继自己挑最高档、自己带 Referer 取子清单 → 点播整表交给内核。
    ///
    /// 为什么要单独一条路，不能走通用 `rewrite`：
    /// 通用那套是**直播**用的滑动窗口（会删 `#EXT-X-ENDLIST`、只留最近 90 秒），
    /// 而 MissAV 每部片是完整点播表（几百片 + ENDLIST）。走直播那套的结果是
    /// 点开从片尾起播、想拖进度也没片 —— 115 转码清单那次就是这么废掉的。
    private func serveMissavPlaylist(_ fd: Int32, text rawText: String, base: URL, id: String,
                                     depth: Int = 0, root: URL? = nil, skipCache: Bool = false) {
        let text = C115.normalize(rawText)
        let rootURL = root ?? base

        // ⓿ **清单本地化（131）**：这一部抓到过一次真清单，就把它存本机。
        // 12 小时内再点开直接拿本机这份，只把分片交给中继去取 ——
        // 等于「m3u8 内置到本机」，省掉取清单那一跳；CDN 那边只是换签名/抽风也不会一次点开就死。
        if depth == 0, !skipCache, let hit = Self.mavCacheLoad(rootURL) {
            Diag.shared.addThrottled("MissAV 用本机存的清单 · \(hit.text.count) 字节（不用再跟 CDN 要一遍）· \(rootURL.lastPathComponent)",
                                     key: "relay.mavcache.\(id)", seconds: 30)
            serveMissavCache(fd, text: hit.text, base: hit.base, id: id, root: rootURL)
            return
        }

        // ⓪.5 **媒体清单先认（164 根治）**：手上一到就是「点播全片表」，那就到此为止，
        // 绝不再往下找什么子清单。
        //
        // 163 真机日志：`…/<uuid>/1080p/video.m3u8` 本身回的就是媒体清单
        // （71928 字节、分片叫 `video0.jpeg` / `video9.jpeg`…，一层伪装扩展名的 TS）。
        // 以前先进 ①「按档位分子清单」，而 `variantList` 把**每一行不带 # 的地址**都当档位，
        // 于是 700 多条分片全成了「子清单」：一条条回 CDN 去取，
        // 取回来的当然是分片原文（127088 / 844684 / 2000132 字节，一个 #EXTM3U 都没有），
        // 连试 6 条全判死 → 502 → 内核等不到画面超时 → 换下一条候选 → 整部片播不出来。
        // 日志里那串「MissAV 子清单没取到 · video0.jpeg / video9.jpeg / video19.jpeg…」
        // 就是这个 bug 的指纹，不是 CDN 拦人。
        if text.contains("#EXTINF") {
            Self.mavCacheSave(rootURL, listURL: base, text: text)
            _ = finishCloudPlaylist(fd, text: text, base: base, id: id)
            warmMissavStart(id)
            return
        }

        // ① master：按 BANDWIDTH 从高到低试，取到第一份带分片的子清单
        let variants = variantList(text, base: base)
        // **163：master 的子清单如果在票里，就直接用 —— 绝不回 CDN 再要一次。**
        //
        // 162 真机日志 23:31:07 那轮卡的就是这一跳：票是 71928 字节的 master，
        // 中继拿着它还得回 CDN 取子清单，而那条请求只放行页面身份。
        // 一次直连 8 秒 + 一次节点 10 秒，内核 19 秒判死，分片一跳一个请求都没发出去。
        // 现在取票时那个页面顺手把 1080p 子清单一并取回来了（MavTicket.harvest）。
        if !variants.isEmpty, depth < 2,
           let t = MavTicketStore.shared.get(upstream: rootURL.absoluteString),
           let mt = t.mediaText, mt.contains("#EXTINF") {
            let mb = URL(string: t.mediaURL ?? "") ?? base
            Diag.shared.addThrottled("MissAV 用票据子清单 · \(mt.count) 字节（页面身份取的，不回 CDN 再要一次）· \(mb.lastPathComponent)",
                                     key: "relay.mavsub.\(id)", seconds: 30)
            serveMissavPlaylist(fd, text: mt, base: mb, id: id, depth: depth + 1, root: rootURL)
            return
        }
        if !variants.isEmpty, depth < 2 {
            for v in variants {
                guard let vURL = URL(string: v.url) else { continue }
                let got = fetchMissav(vURL)
                guard (200..<400).contains(got.status), let t2 = Self.decodeText(got.body) else {
                    // 163：这条以前是静默 continue —— 19 秒空转在日志里一个字都不留
                    Diag.shared.addThrottled("MissAV 子清单没取到（\(missavBrief(got))）· \(v.label)",
                                             key: "relay.mavvarfail.\(id).\(depth)", seconds: 20)
                    continue
                }
                if t2.contains("#EXTINF") {
                    Diag.shared.addThrottled("MissAV 子清单取回 HTTP \(got.status) · \(got.body.count) 字节 · \(v.label)",
                                             key: "relay.mavvar.\(id)", seconds: 20)
                    serveMissavPlaylist(fd, text: t2, base: vURL, id: id, depth: depth + 1, root: rootURL)
                    return
                }
            }
            markFailId(id)
            Diag.shared.addThrottled("MissAV 子清单这轮没取到分片 · 判这条不通",
                                     key: "relay.mavdead.\(id)", seconds: 20)
            reply(fd, 502, "text/plain", Data("missav playlist unavailable".utf8))
            return
        }

        // ② 媒体清单（点播全片表）：整表原样保留，只把分片地址换成本机 /sgc/
        if text.contains("#EXTINF") {
            // 抓到真清单就存本机一份（下次点开直接用，见 ⓿）
            Self.mavCacheSave(rootURL, listURL: base, text: text)
            _ = finishCloudPlaylist(fd, text: text, base: base, id: id)
            warmMissavStart(id)
            return
        }

        // ③ 空壳：原地址再取一次（源站偶发只回一行 #EXTM3U）
        if depth < 1, let got = tryGet(base), (200..<400).contains(got.status),
           let t2 = Self.decodeText(got.body), t2.contains("#EXTINF") {
            serveMissavPlaylist(fd, text: t2, base: base, id: id, depth: depth + 1, root: rootURL)
            return
        }
        markFailId(id)
        Diag.shared.addThrottled("MissAV 清单是空壳（\(text.count) 字节 / \(Self.m3uPreview(text))）· 判这条不通",
                                 key: "relay.mavempty.\(id)", seconds: 20)
        reply(fd, 502, "text/plain", Data("missav empty playlist".utf8))
    }

    /// 用本机存的清单起播（分片仍然是中继去 CDN 取）
    private func serveMissavCache(_ fd: Int32, text: String, base: URL, id: String, root: URL) {
        if text.contains("#EXTINF") {
            let ok = finishCloudPlaylist(fd, text: text, base: base, id: id)
            if !ok { Self.mavCacheDrop(root) } else { warmMissavStart(id) }
            return
        }
        Self.mavCacheDrop(root)
        reply(fd, 502, "text/plain", Data("missav cached playlist bad".utf8))
    }

    // MARK: - 清单本机缓存（131）

    private static func mavCachePath(_ u: URL) -> String {
        let dir = NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true).first ?? NSTemporaryDirectory()
        let d = (dir as NSString).appendingPathComponent("mav_pl")
        try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        let host = (u.host ?? "x").replacingOccurrences(of: ".", with: "_")
        // 1080P / 720P 是同一个 uuid、不同路径：键里要带上整条路径，不然两档会互相覆盖
        let path = u.path.replacingOccurrences(of: "/", with: "-")
        return (d as NSString).appendingPathComponent("\(host)\(path).m3u8")
    }

    /// 这部片本机有没有存着清单（有就不用再去确认 CDN 那边活不活了）
    /// 本机存的那份清单现在算不算「活着能用」（132）。
    ///
    /// 以前只看「有缓存、不到 12 小时」。132 日志里缓存下来的其实是 CDN 那页
    /// 27150 字节的 `Not Found`，被当成活着 → 之后永不再解析，点开就是黑屏。
    /// 现在连内容一起验：必须有 #EXTM3U，并且真有一条分片（#EXTINF）。
    func hasCachedPlaylist(_ u: URL) -> Bool {
        guard let c = Self.mavCacheLoad(u) else { return false }
        guard c.text.contains("#EXTM3U"), c.text.contains("#EXTINF") else {
            // 坏缓存当场删掉，别让它继续骗下一次判断
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: Self.mavCachePath(u)))
            return false
        }
        return true
    }

    /// 读本机那份清单：返回（清单原文, 这份清单自己的地址）。超过 12 小时就当没有。
    static func mavCacheLoad(_ root: URL) -> (text: String, base: URL)? {
        let p = mavCachePath(root)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: p),
              let mtime = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(mtime) < 12 * 3600,
              let raw = try? String(contentsOfFile: p, encoding: .utf8) else { return nil }
        var lines = raw.components(separatedBy: "\n")
        guard lines.count > 1, lines[0].hasPrefix("# ZAKA-BASE "),
              let base = URL(string: String(lines[0].dropFirst("# ZAKA-BASE ".count))) else { return nil }
        lines.removeFirst()
        let text = lines.joined(separator: "\n")
        guard text.contains("#EXTINF") else { return nil }
        return (text, base)
    }

    static func mavCacheSave(_ root: URL, listURL: URL, text: String) {
        guard text.contains("#EXTINF") else { return }
        let body = "# ZAKA-BASE " + listURL.absoluteString + "\n" + text
        try? body.write(toFile: mavCachePath(root), atomically: true, encoding: .utf8)
    }

    static func mavCacheDrop(_ root: URL) {
        try? FileManager.default.removeItem(atPath: mavCachePath(root))
    }

    /// master 里的档位列表（BANDWIDTH 从高到低）。`absolute()` 会把相对地址补全。
    /// 115 那两档的显示名（日志里一眼看出在试哪一档）
    private static func cloudTierName(_ u: String) -> String {
        if u.contains("_3840") || u.contains("_2160") { return "3840x2160(4K)" }
        if u.contains("_1920") || u.contains("_1080") { return "1920x1080(1080P)" }
        return "单档"
    }

    /// master 里的档位列表（BANDWIDTH 从高到低）。`absolute()` 会把相对地址补全。
    ///
    /// **164：只认 `#EXT-X-STREAM-INF` 正后面那一行。**
    /// 以前这里是「凡是不带 # 的都是档位」，碰上媒体清单（分片 `video0.jpeg`…）
    /// 会把 700 多条分片全当成子清单地址，一条条回 CDN 去取（127KB~2MB 的分片原文），
    /// 取一条判死一条 —— 163 日志里那一串「子清单没取到 · videoN.jpeg」就是这么来的。
    /// 没有档位标记的裸地址一律当分片，返回空。
    private func variantList(_ text: String, base: URL) -> [(band: Int, url: String, label: String)] {
        var out: [(Int, String, String)] = []
        var pendingBand = 0
        var pendingLabel = ""
        var wantNext = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if t.hasPrefix("#EXT-X-STREAM-INF") {
                pendingBand = 0
                wantNext = true
                if let r = t.range(of: "BANDWIDTH=") {
                    pendingBand = Int(t[r.upperBound...].prefix { $0.isNumber }) ?? 0
                }
                if let r = t.range(of: "RESOLUTION=") {
                    let rest = t[r.upperBound...]
                    pendingLabel = String(rest.prefix { $0 != "," })
                } else {
                    pendingLabel = pendingBand >= 2000000 ? "高清" : "标清"
                }
                continue
            }
            // 其它标签（#EXT-X-MEDIA / #EXT-X-I-FRAME-STREAM-INF / #EXT-X-MAP …）
            // 都不带出档位地址，也不打断「下一个裸地址是档位」这个约定
            guard !t.hasPrefix("#") else { continue }
            guard wantNext else { continue }
            wantNext = false
            guard let u = absolute(t, base: base) else { continue }
            out.append((pendingBand, u, pendingLabel.isEmpty ? (URL(string: u)?.lastPathComponent ?? u) : pendingLabel))
            pendingBand = 0
            pendingLabel = ""
        }
        return out.sorted { $0.0 > $1.0 }
    }

    /// 取一次上游（给空壳重试用）
    private func tryGet(_ u: URL) -> FetchResult? {
        let got = fetchMissav(u)
        return got.status == 0 && got.body.isEmpty ? nil : got
    }

    /// MissAV 片源（清单 / 子清单 / 分片）的统一取数口。
    ///
    /// **直连优先（1.10.67 / 118）**：用户要的是「不挂节点也能播」。
    /// 116 日志里 21:12:42「源站在限流（403）· c.surrit.com」**0.9 秒**就回来了 ——
    /// 说明网络到它是通的，之前那次失败是请求头/探活把主机写进惩罚名单害的。
    /// 所以这里每次都先**真试一次直连**（带 Referer + 浏览器 UA）：
    /// · 通了 → 就直连（之前记成走节点的话，这里改回直连）
    /// · 不通（超时 / 403）→ 才换节点重取一次，并把这台主机记成走节点
    /// · 进区预热时 `retryDirect: true`：哪怕上次记成走节点，也再试一次直连
    ///   （换了 Wi-Fi、开了/关了别的东西，结论可能变；不钉死一辈子）
    /// MissAV 的取数结果算不算「拿到了」。
    ///
    /// **1.10.68 / 119 收紧**：118 只判 `200 + body 非空`，于是
    /// ① 运营商劫持页 / Cloudflare 的 200 提示页也算「通过」→ 日志打出
    ///    「MissAV 片源预检通过 · 直连」，点开却一个字节都取不到；
    /// ② 清单必须是 `#EXTM3U` 打头的东西，拿到别的一律当失败。
    /// 分片是二进制 TS，不能按这个判（playlist: false）。
    private func missavAccept(_ r: FetchResult, playlist: Bool = true) -> Bool {
        guard (200..<400).contains(r.status), !r.body.isEmpty else { return false }
        if !playlist { return true }
        let t = Self.decodeText(r.body) ?? ""
        return t.contains("#EXTM3U") || t.contains("#EXTINF")
    }

    /// 一份取数结果的一句话摘要（给日志用）：多少字节 + 有没有 #EXTM3U。
    ///
    /// 120 日志里「预检通过 · 80575 字节」两秒后又来一句「直连和节点都没取到（直连 HTTP 200 / 节点 HTTP 200）」
    /// —— 两个 200 却不说拿到的是什么，看日志的人根本分不清是空包、HTML 提示页还是清单。
    ///
    /// 127 之后 CDN 会按出口 IP 直接甩一页拦页面（实测：同一地址机房出口 200 真清单，
    /// 被挡的出口回 404 + 27150 字节的 CDN "Not Found" 页）。这种要说清是「被挡」还是「真没片」。
    private func missavBrief(_ r: FetchResult) -> String {
        if r.status == 0 { return "连不上（\(r.error ?? "超时")）" }
        let t = Self.decodeText(r.body) ?? ""
        let has = t.contains("#EXTM3U") || t.contains("#EXTINF")
        var tag = ""
        if !has {
            if t.contains("Just a moment") || t.contains("challenge-platform") || t.contains("cf-chl") {
                tag = " · CDN 人机校验页"
            } else if t.lowercased().contains("cloudflare") || t.contains("<title>Not Found</title>") {
                tag = " · CDN 拦截页"
            } else if t.contains("403 Forbidden") || t.contains("access denied") {
                tag = " · 源站拒绝"
            }
        }
        var where_ = ""
        if let ray = r.headers["cf-ray"] { where_ += " · ray \(ray)" }
        if let srv = r.headers["server"], !srv.isEmpty { where_ += " · \(srv)" }
        if let cc = r.headers["cf-cache-status"] { where_ += " · \(cc)" }
        return "HTTP \(r.status) · \(r.body.count) 字节 · \(has ? "含 #EXTM3U" : "无 #EXTM3U")\(tag)\(where_)"
    }

    /// 正在换节点扫的片源主机（同一台别并发扫，扫一轮就够了）
    private var mavScanning: Set<String> = []
    /// 每台 CDN 上次扫节点的时刻（162）：两分钟内不再扫
    private var mavScanAt: [String: Date] = [:]
    private let mavScanLock = NSLock()

    private func beginMavScan(_ host: String) -> Bool {
        mavScanLock.lock(); defer { mavScanLock.unlock() }
        let h = host.lowercased()
        if mavScanning.contains(h) { return false }
        // **162：同一台 CDN 两分钟内只扫一次。**
        // 161 日志里一轮失败要打 直连 + 节点 + 两次分块重取，再扫 4 个节点；
        // 5 分钟跑了 5 轮 = 对着同一台 CDN 撞了几十次，拦截页从 127KB 涨到 1.8MB（越撞越重）。
        if let t = mavScanAt[h], Date().timeIntervalSince(t) < 120 { return false }
        mavScanAt[h] = Date()
        mavScanning.insert(h)
        return true
    }

    private func endMavScan(_ host: String) {
        mavScanLock.lock(); mavScanning.remove(host.lowercased()); mavScanLock.unlock()
    }

    /// 这台 CDN 此刻整条不通（134）。
    ///
    /// 133 真机日志：09:51:23 直连超时 → 换 3 个家宽出口（13+14+13 秒）全超时 → 40 秒白等；
    /// 09:52:36 用户再点一次，同样的 40 秒又走一遍。**超时是网络层不通，不是出口被挑**，
    /// 连着换同区域的节点基本都是同一个结果，所以整台记下来，十分钟内不再重复烧首帧。
    private var mavHostDown: [String: Date] = [:]

    /// 这台 CDN **最近成功拿到过清单**的时刻（140）。
    ///
    /// 存在的理由是 139 真机日志里那对自相矛盾的行：
    /// ```
    /// 14:56:22  MissAV 片源预检通过 · c.surrit.com · 直连 · HTTP 200 · 58695 字节 · 含 #EXTM3U
    /// 14:57:32  重新解析没取到 · 原因 network
    /// 14:58:04  MissAV 进区预检跳过（这台 3 分钟内证实过连不上）· c.surrit.com
    /// ```
    /// 90 秒前同一台机器刚拿到 200 和真清单，90 秒后就被判「整条不通」——
    /// 那只是当时网络在抖（同一分钟台湾直播源也「连着 3 次没给出结论」），
    /// 结果整区被跳过三分钟，用户以为这部片没了。
    /// 所以：**刚成功过，就不允许一次超时把它判死**。
    private var mavHostOK: [String: Date] = [:]

    /// **165：这台 CDN 的分片，原生这条路已经被证实过不去 → 之后一律走页面身份。**
    ///
    /// CF 是**按主机 + TLS 指纹**判的：同一台主机上原生取分片被挡过一次，
    /// 后面每一片也都会挡。以前每片都要先白等 2.5 秒「原生头部超时」再走页面，
    /// 一片片叠上去，播放器一快就跟不上 —— 这就是「清单拿到了、画面不出/卡死」的来源。
    private var mavPageOnlyAt: [String: Date] = [:]

    private func mavPageOnly(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let t = mavPageOnlyAt[h] else { return false }
        return Date().timeIntervalSince(t) < 6 * 3600
    }

    private func noteMavPageOnly(_ host: String?) {
        guard let h = host?.lowercased(), !h.isEmpty else { return }
        lock.lock()
        let first = mavPageOnlyAt[h] == nil
        mavPageOnlyAt[h] = Date()
        lock.unlock()
        if first {
            Diag.shared.add("MissAV 分片原生被 CDN 按指纹挡 · 这台之后全部走页面身份（不再每片白等）· \(h)")
        }
    }

    /// **172：页面身份也不可用时，别每片都先白等一次。**
    ///
    /// 171 真机日志（PRED-895，画面其实已经在播）：
    /// ```
    /// 17:24:40.776  MissAV 页面代取分片 · 没拿到字节（这片超过 12MB / 页面已经离线）· video0.jpeg
    /// …（一路刷到 video131.jpeg）…
    /// 17:26:44.374  MissAV 页面代取分片 · 没拿到字节 · video131.jpeg
    /// 17:25:29.677  MissAV 链路自检 ✘ 清单 60677 字节，首片取不到（页面身份这条也不通）
    /// ```
    /// 两分钟、每片 4 秒：页面身份这条路早就判定不通，代码还是每片先问它一遍才退回原生，
    /// 播放端就被这一片片拖住。现在连续 2 片拿不到就把这台熔断 120 秒，直接走原生整片取法。
    private var mavPageDeadAt: [String: Date] = [:]
    private var mavPageDeadHits: [String: Int] = [:]

    private func mavPageDead(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let t = mavPageDeadAt[h] else { return false }
        return Date().timeIntervalSince(t) < 120
    }

    private func noteMavPageDead(_ host: String?) {
        guard let h = host?.lowercased(), !h.isEmpty else { return }
        lock.lock()
        let n = (mavPageDeadHits[h] ?? 0) + 1
        mavPageDeadHits[h] = n
        if n >= 2 { mavPageDeadAt[h] = Date() }
        let tripped = n == 2
        lock.unlock()
        if tripped {
            Diag.shared.add("MissAV 页面身份连续 \(n) 片都拿不到 → 这台 2 分钟内直接走原生（不再每片先问一遍）· \(h)")
        }
    }

    private func noteMavPageOK(_ host: String?) {
        guard let h = host?.lowercased(), !h.isEmpty else { return }
        lock.lock()
        mavPageDeadHits[h] = 0
        mavPageDeadAt.removeValue(forKey: h)
        lock.unlock()
    }

    private func noteMavHostOKLocked(_ host: String) {
        mavHostOK[host] = Date()
        // 成功一次就把「不通」清掉，别让旧标记继续拦着
        mavHostDown.removeValue(forKey: host)
    }

    /// 这台 CDN 刚成功过（5 分钟内）——超时不能据此判死，只当这一轮没赶上。
    func mavHostRecentlyOK(_ host: String, window: Double = 300) -> Bool {
        guard !host.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let t = mavHostOK[host] else { return false }
        return Date().timeIntervalSince(t) <= window
    }

    /// 自证：这台 CDN 刚拿到过真清单（预检通过 / 重解析验通时记一笔）
    func noteMavHostOK(_ host: String) {
        guard !host.isEmpty else { return }
        lock.lock(); noteMavHostOKLocked(host); lock.unlock()
    }

    /// 这台 CDN 现在是否已证实「整条不通」（134）。
    ///
    /// **140：180 秒 → 45 秒。** 三分钟太长了：用户点开一部没播成，隔半分钟再点另一部，
    /// 一路都被「这台连不上」挡住，看起来就是整区坏了。45 秒足够躲开网络抖那一波，
    /// 又不至于让人以为功能没了。
    func mavHostIsDown(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let t = mavHostDown[host] else { return false }
        if Date().timeIntervalSince(t) > 45 { mavHostDown.removeValue(forKey: host); return false }
        return true
    }

    /// 别处（比如点开片重解析）证实「网络连不上」时也记一笔，之后点开就别再白等。
    ///
    /// **140：刚成功过的不记。** 见 `mavHostOK` 那段日志 —— 一次超时不能推翻 90 秒前的 200。
    func markMavHostDown(_ host: String) {
        guard !host.isEmpty else { return }
        lock.lock()
        let okAt = mavHostOK[host]
        let veto = okAt.map { Date().timeIntervalSince($0) <= 300 } ?? false
        if !veto { mavHostDown[host] = Date() }
        lock.unlock()
        // 日志放在锁外（Diag 自己有锁，嵌套容易踩死）
        if veto, let okAt {
            Diag.shared.addThrottled("MissAV 这台 \(Int(Date().timeIntervalSince(okAt))) 秒前刚拿到过真清单 · 这次超时不算整台不通 · \(host)",
                                     key: "mav.okveto.\(host)", seconds: 300)
        }
    }

    /// 这台片源被挡时，挨个换节点试，谁能取到清单就把谁钉住。
    ///
    /// 背景：MissAV 的 CDN 按出口 IP 判，一旦当前的「最优节点」被挡，清单就永远是拦截页；
    /// 而 App 原来只认那一个节点，从来不试第二个 —— 于是整区 2408 部全军覆没。
    /// 这里不改出口锁、不动正在播的会话，只找一条能过的新线记下来。
    private func scanMissavNodes(_ u: URL, why: String) {
        let host = u.host ?? ""
        guard !host.isEmpty, beginMavScan(host) else { return }
        // **146：手里一个 CDN 放行凭据都没有的时候，换节点是白换。**
        // 这个 CDN 是「出口 + 凭据」一起判的：换一条没有凭据的线，换到哪条都是同一张拦截页
        // （144 真机日志 16:42:46~48 连换 3 个家宽，三行一模一样的 200/378068 无清单）。
        // 更糟的是它扫完还会把钉住的节点清掉，顺手把正在连的那条也打断。
        // 与其花 18 秒空扫，不如把时间留给「真浏览器跑一遍、把 cookie 拿下来」那条路。
        if Self.mavCookie.isEmpty {
            endMavScan(host)
            Diag.shared.addThrottled("MissAV 还没拿到 CDN 的放行凭据 · 这轮不换节点（换了也是同一张拦截页）· \(host)",
                                     key: "mav.nocookie.\(host)", seconds: 300)
            return
        }
        lock.lock()
        let downAt = mavHostDown[host]
        lock.unlock()
        if let t = downAt, Date().timeIntervalSince(t) < 45 {
            endMavScan(host)
            Diag.shared.addThrottled("MissAV 这台整条不通 · \(host)（\(Int(45 - Date().timeIntervalSince(t))) 秒后再试，不白耗起播时间）",
                                     key: "mav.down.\(host)", seconds: 300)
            return
        }
        let already = Tunnel.bestNodeLabel(for: host)
        let cands = SsPool.order(forHost: host).filter { $0.label != already }
        guard !cands.isEmpty else { endMavScan(host); return }
        // **131：只从「家宽」里挑线。**
        // 131 真机日志那轮换的 4 个全是「香港-Pro专线-01…04」（机房出口），4 个全 404；
        // 家宽（住宅出口）一个都没试 —— 而这批 CDN 恰恰只认住宅出口。
        // 原来 `SsPool.order(forHost:)` 不带 MissAV 的家宽偏好（偏好只写在 openTunnel 的打分里），
        // 所以专线排在前面，扫线扫的就是必然不过的那几个。
        let home = cands.filter { $0.label.contains("家宽") }
        let rest = cands.filter { !$0.label.contains("家宽") }
        // **134：超时和拦截要分开对待。**
        // 超时（连不上）= 亲和网络到这台 CDN 不通，换几个同区域出口都是同一个结果，
        // 所以只试 2 个、每个 4 秒（原来 3 个 × 6 秒，实测一步就要 13 秒）。
        // 拦截（403/404 拦截页）= 出口被挑，那才值得多试几个家宽。
        let networkDown = why.contains("连不上") || why.contains("超时")
        // 注意：picks 的元素是节点对象（有 .label），别写类型标注成 [String]
        let picks = networkDown ? Array((home + rest).prefix(2)) : Array((home + rest).prefix(3))
        let perTry: Double = networkDown ? 4.0 : 6.0
        Diag.shared.addThrottled("MissAV 片源被挡（\(why)）→ 换节点试 \(picks.count) 个（家宽 \(home.count) 个先用）· \(host)",
                                 key: "mav.scan.start.\(host)", seconds: 300)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let me = self else { return }
            defer { me.endMavScan(host) }
            for n in picks {
                Tunnel.shared.setBestNode(n.label, forHost: host)
                Tunnel.shared.setEgressHint(host, viaTunnel: true)
                let r = me.fetchMissav(u, direct: 1.5, viaTunnel: perTry)
                if me.missavAccept(r) {
                    me.lock.lock(); me.mavHostDown.removeValue(forKey: host); me.lock.unlock()
                    Diag.shared.add("MissAV 换节点通了 · \(n.label) · \(me.missavBrief(r)) · \(host)（点开就用这条线）")
                    return
                }
                Diag.shared.addThrottled("MissAV 换到 \(n.label) 也没过（\(me.missavBrief(r))）· \(host)",
                                         key: "mav.scan.try.\(host).\(n.label)", seconds: 300)
            }
            // 全军覆没：把记录清掉，回到按延迟/地区自动排，下次进区重新找
            Tunnel.shared.setBestNode(nil, forHost: host)
            if networkDown {
                me.lock.lock(); me.mavHostDown[host] = Date(); me.lock.unlock()
                Diag.shared.add("MissAV 这台这会儿整条不通（连不上，不是被拦）· \(host) · 3 分钟内不再重复试，换张网或过会儿再来")
            } else {
                Diag.shared.add("MissAV 换过 \(picks.count) 个节点都不通 · \(host)（已清掉钉住的节点，下次进区重试）")
            }
        }
    }


    /// 单条片源「已被源站撤掉」的记录（1.10.80 / 131）。
    ///
    /// 131 真机日志 18:38 那一片：进区预检拿的是**区里第一部**片的清单地址，
    /// 那一部在源站已经撤了（同一地址从干净出口取也是 `404 · 27150 字节 · <title>Not Found</title>`
    /// · `cf-cache-status: EXPIRED`），于是：
    /// ① 预检判「整台 CDN 被挡」→ ② 换 4 个节点白试一遍（同一条死地址）→
    /// ③ 把钉住的节点清掉 → ④ 后面点任何一部都先按「被挡」处理。
    /// 一条死片把整区 2408 部带下水。这里把「这条网址死了」和「这台主机被挡」分开记。
    private var mavGoneSrc: [String: Date] = [:]

    /// 记「源站撤片」和查「源站撤片」都按 **uuid** 算，不看画质（132）。
    ///
    /// 132 真机日志：`…/c544a778-…/1080p/video.m3u8` 回 404 撤片，紧接着
    /// `…/c544a778-…/720p/video.m3u8` 超时 —— 同一个 uuid，上面这条已经证明源站撤了，
    /// 下面这条根本不用再试，更不该因为它超时就去换 3 个节点（白花 14 秒）。
    private static func mavUUIDKey(_ u: URL) -> String {
        let seg = u.path.split(separator: "/").first.map(String.init) ?? ""
        return seg.isEmpty ? u.absoluteString : seg
    }

    private func mavSrcIsGone(_ u: URL) -> Bool {
        let k = Self.mavUUIDKey(u)
        lock.lock(); defer { lock.unlock() }
        guard let t = mavGoneSrc[k] else { return false }
        // 137：源站撤片不是「等一会儿就好」的事 —— 这条 uuid 在 CDN 上是 404 + EXPIRED，
        // 从干净出口取也是同一条死地址（mav7 实测：页面里写的 uuid 跟清单里一模一样）。
        // 原来只记 30 分钟，等于每半小时又把同一部死片重新撞一遍，一部白花 80 秒。
        // 记 6 小时，够它真的被补回来。
        if Date().timeIntervalSince(t) > 6 * 3600 { mavGoneSrc.removeValue(forKey: k); return false }
        return true
    }

    private func markMavSrcGone(_ u: URL) {
        let k = Self.mavUUIDKey(u)
        lock.lock(); mavGoneSrc[k] = Date(); lock.unlock()
    }

    /// 这份结果是不是「源站真撤了这条」（CDN 的 Not Found 页，而不是按出口拦的那种）。
    private static func mavGone(_ r: FetchResult) -> Bool {
        guard r.status == 404, !r.body.isEmpty else { return false }
        let t = decodeText(r.body) ?? ""
        if t.contains("#EXTM3U") { return false }
        // 最硬的证据：CDN 缓存过期（源站已经不再给这个 uuid 内容）。
        // 131/132 实测撤片的地址都是 404 + `cf-cache-status: EXPIRED`。
        if let cc = r.headers["cf-cache-status"], cc.uppercased() == "EXPIRED" { return true }
        return t.contains("<title>Not Found</title>") || r.body.count == 27150
    }

    /// 这台 CDN 的某种出口被 Cloudflare 直接挡了（131）。
    ///
    /// 131 实测（vmg-probe ssprobe 起 SOCKS，curl 走节点打 c.surrit.com）：
    /// 台湾/香港/日本 家宽、美国直连、美国 IEPL、新加坡 —— **全部 403**
    /// （`Attention Required! | Cloudflare` / `Sorry, you have been blocked`）。
    /// 同一批地址从 GitHub runner（不被当成代理的 IP）取，是 200 真清单。
    /// 也就是说「换节点」这条路对这台 CDN 是死的：换 8 个也是 8 个 403，
    /// 白花十几秒、还把首帧预算吃干净。所以：证过一次就记 30 分钟，之后不再走这条。
    private var mavNodeBlocked: [String: Date] = [:]
    private var mavDirectBlocked: [String: Date] = [:]

    private func mavEgressBlocked(_ host: String, viaTunnel: Bool) -> Bool {
        let k = host.lowercased()
        lock.lock(); defer { lock.unlock() }
        let t = viaTunnel ? mavNodeBlocked[k] : mavDirectBlocked[k]
        guard let t else { return false }
        if Date().timeIntervalSince(t) > 1800 {
            if viaTunnel { mavNodeBlocked.removeValue(forKey: k) } else { mavDirectBlocked.removeValue(forKey: k) }
            return false
        }
        return true
    }

    private func noteMavEgressBlocked(_ host: String, viaTunnel: Bool) {
        guard !host.isEmpty else { return }
        let k = host.lowercased()
        lock.lock()
        let first = (viaTunnel ? mavNodeBlocked[k] : mavDirectBlocked[k]) == nil
        if viaTunnel { mavNodeBlocked[k] = Date() } else { mavDirectBlocked[k] = Date() }
        lock.unlock()
        if first {
            Diag.shared.add("MissAV 出口被挡 · \(viaTunnel ? "节点" : "直连") · \(host) —— CF 拦页面（403 Attention Required），30 分钟内不再走这条")
        }
    }

    /// 这一份结果是不是 Cloudflare 的「你被拦了」页。
    private static func mavCFBlocked(_ r: FetchResult) -> Bool {
        guard r.status == 403 || r.status == 451 else { return false }
        let t = decodeText(r.body) ?? ""
        return t.contains("Attention Required") || t.contains("you have been blocked")
            || t.contains("cf-error-details") || r.body.count == 4545
    }

    /// 记下「这台主机最近一次真取到东西走的是哪条路」（起播成功那一下拿它定出口锁）
    private var goodEgress: [String: (viaTunnel: Bool, at: Date)] = [:]

    private func noteGoodEgress(_ host: String, viaTunnel: Bool) {
        guard !host.isEmpty else { return }
        lock.lock()
        goodEgress[host.lowercased()] = (viaTunnel, Date())
        lock.unlock()
    }

    /// 最近 60 秒内从这台主机取到过清单/分片，当时走的是直连还是节点（nil = 没记录）
    func lastGoodViaTunnel(_ host: String?) -> Bool? {
        guard let h = host?.lowercased(), !h.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let e = goodEgress[h], Date().timeIntervalSince(e.at) < 60 else { return nil }
        return e.viaTunnel
    }

    /// MissAV 取清单一律用这个分块头（159）。
    ///
    /// 实测差别只有这一个头：同一台机器、同一条地址、同一个 UA——
    /// 带 `Range` 回的是 200/206 + 真清单（含 `#EXTM3U`、`#EXTINF`），
    /// 不带就回 200 + 一两 MB 的 CF 拦截页（`无 #EXTM3U`）。
    /// 清单本身只有几十到几百 KB，要 1MB 不影响解析，还给末尾的 `#EXT-X-ENDLIST` 留足余量。
    static let mavRangeHeader = "bytes=0-1048575"

    private func fetchMissav(_ u: URL, direct: Double = 8.0, viaTunnel: Double = 8.0,
                             range: String? = nil, retryDirect: Bool = false,
                             playlist: Bool = true) -> FetchResult {
        if playlist, mavSrcIsGone(u) {
            return FetchResult(status: 410, body: Data(), finalURL: u,
                               error: "这条源已被源站撤掉（404 Not Found）")
        }
        func build(_ secs: Double) -> URLRequest {
            var r = URLRequest(url: u)
            r.timeoutInterval = secs
            r.cachePolicy = .reloadIgnoringLocalCacheData
            PlaylistRelay.decorate(&r)
            r.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            if let range { r.setValue(range, forHTTPHeaderField: "Range") }
            return r
        }
        let host = u.host ?? ""
        let tunnelUp = Tunnel.shared.port != 0 && Tunnel.shared.proxiedSession != nil
        // 131：这两条出口有没有被 CF 证过「一律挡」——证过就不再往那条路上撞
        let nodeDead = mavEgressBlocked(host, viaTunnel: true)
        let directDead = mavEgressBlocked(host, viaTunnel: false)

        // **出口锁（1.10.70 / 121）**：起播成功后这台主机的出口已经定死，这里只照它走，
        // 不探、不改判。120 真机日志：后台预检把正在播的直连好线改判成走节点 → 3 秒后断流。
        if tunnelUp, let locked = Tunnel.shared.lockedEgress(host) {
            let r = fetch(u, using: build(locked ? viaTunnel : direct))
            if missavAccept(r, playlist: playlist) {
                noteGoodEgress(host, viaTunnel: locked)
                return r
            }
            if playlist, Self.mavCFBlocked(r) {
                noteMavEgressBlocked(host, viaTunnel: locked)
            }
            // **159：锁定的出口同样要补分块请求。**
            // 起播成功那一刻就把出口钉死了，之后每次重读清单都走这一格。
            // 原来这里只补一次、拿不到就判失败 —— 等于播到第一次重读就断。
            if playlist, !Self.mavGone(r) {
                var ranged = build(locked ? viaTunnel : direct)
                ranged.setValue(Self.mavRangeHeader, forHTTPHeaderField: "Range")
                let rr = fetch(u, using: ranged)
                if missavAccept(rr, playlist: playlist) {
                    noteGoodEgress(host, viaTunnel: locked)
                    Diag.shared.addThrottled("MissAV 锁定出口补分块请求头取到真清单（\(missavBrief(rr))）· \(host)",
                                             key: "mav.range.lock.\(host)", seconds: 300)
                    return rr
                }
            }
            if playlist {
                Diag.shared.addThrottled("MissAV 清单没取到（锁定\(locked ? "走节点" : "直连") · \(missavBrief(r))）· \(host)",
                                         key: "mav.lockfail.\(host)", seconds: 20)
            }
            return r
        }

        // 没锁（没在播 / 换台了）：先按预检提示走；没提示就走直连优先（用户要的不挂代理也能播）
        let hint = Tunnel.shared.egressHint(host)
        if hint == true, tunnelUp, !nodeDead, !retryDirect {
            let via = fetch(u, using: build(viaTunnel))
            if missavAccept(via, playlist: playlist) {
                noteGoodEgress(host, viaTunnel: true)
                return via
            }
            if playlist, Self.mavCFBlocked(via) { noteMavEgressBlocked(host, viaTunnel: true) }
        }
        if !directDead {
            let directRes = fetch(u, using: build(direct))
            if missavAccept(directRes, playlist: playlist) {
                noteGoodEgress(host, viaTunnel: false)
                if hint == true {
                    Tunnel.shared.setEgressHint(host, viaTunnel: false)
                    Diag.shared.addThrottled("MissAV 片源直连通了 → 改回直连 · \(host)",
                                             key: "mav.direct.ok.\(host)", seconds: 300)
                }
                return directRes
            }
            // **159：直连也必须补一次分块请求。这是 158 真机日志里最后一块拼图。**
            //
            // 158 日志（20:00:16 → 20:00:59）同时出现了两种结果、指向同一条地址：
            //   · 20:00:16 预检带 `Range: bytes=0-4095` → 判「直连可用」（真拿到 #EXTM3U）；
            //   · 20:00:59 中继取清单不带 Range → `200 · 1962532 字节 · 无 #EXTM3U`（CF 拦截页）。
            // 于是出现最荒诞的一幕：预检说这条能播、起播后中继自己取不到、19 秒超时跳下一条。
            //
            // 146 那一版已经发现「带分块头能过、不带过不了」，但那条兜底**只补在节点分支**上，
            // 直连这条从来没补过 —— 而直连正好是现在的主路（用户要不挂代理也能播）。
            // 所以前几版「实验室验通了、真机还是不行」：验的是页面身份，漏的是这条原生直连。
            if playlist, !Self.mavGone(directRes) {
                var ranged = build(direct)
                ranged.setValue(Self.mavRangeHeader, forHTTPHeaderField: "Range")
                let rr = fetch(u, using: ranged)
                if missavAccept(rr, playlist: playlist) {
                    noteGoodEgress(host, viaTunnel: false)
                    Tunnel.shared.setEgressHint(host, viaTunnel: false)
                    Diag.shared.addThrottled("MissAV 直连补分块请求头取到了真清单（\(missavBrief(rr))）· \(host)",
                                             key: "mav.range.direct.\(host)", seconds: 300)
                    return rr
                }
            }
            // **132：先判「源站把这部撤了」，再谈出口。**
            // 撤片跟出口一点关系都没有 —— 换 3 个节点只会白花 14 秒（132 日志就是这么耗掉的）。
            if playlist, Self.mavGone(directRes) {
                markMavSrcGone(u)
                Diag.shared.addThrottled("MissAV 这条源已被源站撤掉（直连 · 404 Not Found · 同一部下面几档画质一起跳过）→ 换下一条候选，不算整台不通",
                                         key: "mav.gone.\(Self.mavUUIDKey(u))", seconds: 120)
                return directRes
            }
            if playlist, Self.mavCFBlocked(directRes) { noteMavEgressBlocked(host, viaTunnel: false) }
            guard !host.isEmpty, tunnelUp, !nodeDead else { return directRes }
            let viaRes = fetch(u, using: build(viaTunnel))
            if missavAccept(viaRes, playlist: playlist) {
                Tunnel.shared.setEgressHint(host, viaTunnel: true)
                noteGoodEgress(host, viaTunnel: true)
                Diag.shared.addThrottled("MissAV 片源直连不通（\(missavBrief(directRes))）→ 走节点取到 · \(host)",
                                         key: "mav.node.\(host)", seconds: 300)
                return viaRes
            }
            if playlist, Self.mavGone(viaRes) {
                markMavSrcGone(u)
                Diag.shared.addThrottled("MissAV 这条源已被源站撤掉（节点 · 404 Not Found · 同一部下面几档画质一起跳过）→ 换下一条候选，不算整台不通",
                                         key: "mav.gone.\(Self.mavUUIDKey(u))", seconds: 120)
                return directRes
            }
            // **146：带分块头的请求能过、不带的过不了 —— 这是同一分钟、同一台机器、
            // 同一个 uuid 上量出来的差别（144 真机日志 16:42:45）：**
            //   · 预检（带 `Range: bytes=0-4095`）→ 200 · 58695 字节 · 含 #EXTM3U ✔
            //   · 中继取清单（不带 Range）      → 200 · 378068 字节 · 无 #EXTM3U（CF 拦截页）✘
            // 差别只有这一个头。清单本身才几十 KB，分块要它不影响解析。
            // 所以：先按原样要，没要到真清单就补一次分块请求，别把「本来就拿得到的清单」判成被挡。
            if playlist, !Self.mavGone(viaRes) {
                var ranged = build(viaTunnel)
                ranged.setValue(Self.mavRangeHeader, forHTTPHeaderField: "Range")
                let rr = fetch(u, using: ranged)
                if missavAccept(rr, playlist: playlist) {
                    Tunnel.shared.setEgressHint(host, viaTunnel: true)
                    noteGoodEgress(host, viaTunnel: true)
                    Diag.shared.addThrottled("MissAV 补分块请求头取到了真清单（\(missavBrief(rr))）· \(host)",
                                             key: "mav.range.\(host)", seconds: 300)
                    return rr
                }
            }
            if playlist, Self.mavCFBlocked(viaRes) {
                noteMavEgressBlocked(host, viaTunnel: true)
            }
            Diag.shared.addThrottled("MissAV 片源直连和节点都没取到（直连 \(missavBrief(directRes)) / 节点 \(missavBrief(viaRes))）· \(host)",
                                     key: "mav.bothfail.\(host)", seconds: 60)
            if playlist, !nodeDead, !mavEgressBlocked(host, viaTunnel: true) {
                scanMissavNodes(u, why: missavBrief(directRes))
            }
            return directRes
        }
        // 直连被证过是被 CF 挡的：只剩节点这条路（节点也被挡的话上面已经拦掉，这里返回空结果让上层换候选）
        guard tunnelUp, !nodeDead else { return FetchResult(status: 403, body: Data(), finalURL: u, error: "出口都被挡") }
        let viaOnly = fetch(u, using: build(viaTunnel))
        if missavAccept(viaOnly, playlist: playlist) { noteGoodEgress(host, viaTunnel: true) }
        return viaOnly
    }

    /// 进 MissAV 区时先把「这台片源 CDN 该直连还是走节点」定下来。
    ///
    /// 每次进区都**重新试一次直连**（retryDirect）——通了就改回直连、记下来；
    /// 不通才把主机记成走节点，之后点开第一部就是通的。
    ///
    /// **131：一条片判不了整台 CDN。** 131 真机日志里预检只拿了区里第一部
    /// （那部在源站已经撤了，同地址从干净出口也是 `404 Not Found`），
    /// 于是整台被判「被挡」、还白扫 4 个节点、把钉住的线也清了。
    /// 现在抽最多 3 条（不同地址）试，**任意一条拿到真清单就算这台通**；
    /// 全都失败才算不通，而且扫线用的是第一条「还活着」的地址。
    func prewarmMissav(_ urlStrings: [String]) {
        // 同一部的 1080P/720P 算一条：按 uuid（路径里第一段）去重
        var seen = Set<String>()
        let cands: [URL] = urlStrings.compactMap { s in
            guard let u = URL(string: s) else { return nil }
            let key = u.path.split(separator: "/").first.map(String.init) ?? u.path
            guard !seen.contains(key) else { return nil }
            seen.insert(key)
            return u
        }.filter { !mavSrcIsGone($0) }
        guard let host = cands.first?.host else { return }
        // 134：这台刚才已经证实「整条不通」（连不上，不是被拦），3 分钟内不再预检。
        // 133 真机日志里每次进区都要白等 40 秒把三个出口撞一遍，用户切来切去就是一次次等。
        lock.lock()
        let downAt = mavHostDown[host]
        lock.unlock()
        if let t = downAt, Date().timeIntervalSince(t) < 45 {
            Diag.shared.addThrottled("MissAV 进区预检跳过（这台 45 秒前证实过连不上）· \(host)",
                                     key: "mav.down.prewarm", seconds: 600)
            return
        }
        // 正在播（出口已锁）时预检一律跳过：预检只该在「还没人用这条线」时给个提示，
        // 用户已经点开且在播了，它再去判一次就是捣乱（见 Tunnel.egressHint 注释）。
        if Tunnel.shared.lockedEgress(host) != nil {
            Diag.shared.addThrottled("MissAV 预检跳过（正在播，出口已锁）· \(host)",
                                     key: "mav.prewarm.skip", seconds: 600)
            return
        }
        var last: FetchResult?
        for u in cands.prefix(3) {
            if mavSrcIsGone(u) { continue }
            let got = fetchMissav(u, direct: 8.0, viaTunnel: 8.0)
            last = got
            guard missavAccept(got) else { continue }
            let via = (lastGoodViaTunnel(host) ?? false) ? "走节点" : "直连"
            // 140：**这一笔是给「一次超时别判死整台」用的**。预检刚拿到真清单，
            // 之后哪怕某条候选超时，也不能反过来把整台判成不通（139 就是这么整区跳过的）。
            noteMavHostOK(host)
            Diag.shared.addThrottled("MissAV 片源预检通过 · \(host) · \(via) · \(missavBrief(got))（只作提示，不改判出口）",
                                     key: "mav.prewarm", seconds: 300)
            return
        }
        guard let last else { return }
        Diag.shared.addThrottled("MissAV 片源预检没通过（抽 \(min(3, cands.count)) 条都不行 · 最后一条 \(missavBrief(last))）· \(host)",
                                 key: "mav.prewarm.fail", seconds: 300)
        // 进区这几秒用户还没点片，正是换节点找线的好时机
        if let alive = cands.first(where: { !mavSrcIsGone($0) }) {
            scanMissavNodes(alive, why: missavBrief(last))
        }
    }

    /// MissAV 的分片（162）。三层，按「快」到「慢」排，任何一层都不能让内核干等：
    ///   ① 边收边发：响应头 2.5 秒内到就立刻往内核灌字节（通常 100~300 毫秒首字节）；
    ///   ② 头部 2.5 秒没到（CDN 只认页面身份）= 立刻让取票时那个页面代取这一片（几百毫秒）；
    ///   ③ 页面也没取到，才退回原来那套整片取法（换节点/换协议），最后才 502。
    ///
    /// 161 日志里这条路是反的：先整片取 18 秒，页面代取排在它后面 —— 内核 20 秒早判死了。
    private func serveMissavSegment(_ fd: Int32, url: URL, id: String, seq: Int) {
        let key = url.absoluteString
        let slug = MavTicketStore.shared.slug(forUpstream: key)

        // ⓪ 本机已经预取好这一片 → 零等待给出去。
        // 播放器要一片我们才去取一片，链路再快也赶不上播放；预取是唯一能让它不欠载的办法。
        if let hit = MavTicketStore.shared.cachedSeg(key), !hit.isEmpty {
            reply(fd, 200, "video/mp2t", hit)
            noteMavSegmentOK(url, bytes: hit.count)
            prefetchMissav(id: id, after: seq)
            return
        }

        // ① 这台已经被证实过「原生过不去」→ 直接问页面，不再白等 2.5 秒原生超时。
        if mavPageOnly(url.host), let slug {
            if let b = mavSegmentViaPage(key, slug: slug), !b.isEmpty {
                MavTicketStore.shared.putSeg(key, b)
                reply(fd, 200, "video/mp2t", b)
                noteMavSegmentOK(url, bytes: b.count)
                prefetchMissav(id: id, after: seq)
                return
            }
            // 页面也拿不到：先退回原生整片取法（可能是这一片太大 / 页面刚好在换），
            // 还不行才 502 让播放器重试。**不轻易作废票** —— 票里的清单是好的，
            // 作废了等于把已经能用的清单也扔掉。
            Diag.shared.addThrottled("MissAV 页面取不到这一片 → 退回原生整片取法 · \(url.lastPathComponent)",
                                     key: "seg.mavpagefail.\(id).\(seq)", seconds: 20)
            servePlainSegment(fd, url: url)
            return
        }

        // ② 这一台还没被证实挡 → 先试原生边收边发（通了就是最快的路）
        let deadline = Date().addingTimeInterval(7)
        switch streamSegment(fd, u: url, id: "\(id)-\(seq)", deadline: deadline) {
        case .done(let pumped, _):
            if !pumped.isEmpty {
                noteMavSegmentOK(url, bytes: pumped.count)
                prefetchMissav(id: id, after: seq)
            } else {
                // 头已经发出去了，这时不能再补第二个响应；只把这一台记成「原生不行」
                noteMavPageOnly(url.host)
                Diag.shared.addThrottled("MissAV 分片头已发但 0 字节（这一台改走页面身份）· \(url.lastPathComponent)",
                                         key: "seg.mav.head0", seconds: 20)
            }
            return
        case .notTaken:
            break
        }

        // ③ 原生连头都没回来 → 记下这一台，改页面代取
        noteMavPageOnly(url.host)
        if let slug, let pageBytes = mavSegmentViaPage(key, slug: slug), !pageBytes.isEmpty {
            MavTicketStore.shared.putSeg(key, pageBytes)
            Diag.shared.addThrottled("MissAV 分片改页面身份取到 · \(pageBytes.count) 字节 · \(url.lastPathComponent)",
                                     key: "seg.mavpage2.\(url.lastPathComponent)", seconds: 30)
            reply(fd, 200, "video/mp2t", pageBytes)
            noteMavSegmentOK(url, bytes: pageBytes.count)
            prefetchMissav(id: id, after: seq)
            return
        }
        Diag.shared.addThrottled("MissAV 分片原生和页面都没拿到 → 退回整片取法 · \(url.lastPathComponent)",
                                 key: "seg.mavfallback.\(url.lastPathComponent)", seconds: 20)
        servePlainSegment(fd, url: url)
    }

    /// 把这一部的后面几片提前抢到本机（页面身份）。
    /// 只抢 5 片：再多就是跟正在播的那一片抢带宽。
    private func prefetchMissav(id: String, after seq: Int) {
        lock.lock()
        var urls: [String] = []
        for n in 1...5 {
            if let s = segURL[id]?[seq + n] { urls.append(s) }
        }
        lock.unlock()
        guard !urls.isEmpty, let slug = MavTicketStore.shared.slug(forUpstream: urls[0]) else { return }
        let list = urls
        Task { @MainActor in
            MavTicket.shared.prefetch(list, slug: slug)
        }
    }

    /// 清单刚交给内核时，先把开头几片备好 —— 首帧那一下最怕等。
    private func warmMissavStart(_ id: String) {
        lock.lock()
        let urls = (1...6).compactMap { segURL[id]?[$0] }
        lock.unlock()
        guard !urls.isEmpty, let slug = MavTicketStore.shared.slug(forUpstream: urls[0]) else { return }
        let list = urls
        Task { @MainActor in
            MavTicket.shared.prefetch(list, slug: slug)
        }
    }

    /// 起播前用**中继自己这一套**（跟起播同一身份、同一套请求头）实取一次清单（162）。
    ///
    /// 161 日志 22:30:22 → 22:30:27 是这件事的反例：
    /// `MavResolve.probeKind` 带 4KB Range 判「直连可用」→ 五秒后中继取同一条地址拿到
    /// 127088 字节拦截页 → 起播 → 19 秒没画面。两个身份、两套判定，判定再好也不代表这条路真通。
    func mavPlaylistUsable(_ url: URL) -> Bool {
        let r = fetchMissav(url, direct: 4.0, viaTunnel: 4.0)
        guard missavAccept(r, playlist: true), let t = Self.decodeText(r.body), t.contains("#EXTINF") else {
            return false
        }
        // 163：这份就是起播要用的清单，留着。起播那一跳不再打 CDN。
        lock.lock()
        mavPreload[url.absoluteString] = MavPreload(text: t, base: r.finalURL, at: Date())
        // 只留最近 8 条（用户来回点片，别让这张表长大）
        if mavPreload.count > 8 {
            let now = Date()
            mavPreload = mavPreload.filter { now.timeIntervalSince($0.value.at) < 180 }
        }
        lock.unlock()
        return true
    }

    /// MissAV 的分片：由中继带 Referer + 浏览器 UA 代取（直连不通自动换节点）。
    ///
    /// 内核自己连 c.surrit.com 会被 403（少 Referer），而它又改不了请求头，
    /// 所以这一小段字节必须由中继替它取。
    private func servePlainSegment(_ fd: Int32, url: URL) {
        // 131：直连 2 秒太紧（一片 1~6MB），给到 8 秒；出口被证过挡的那条会自动跳过
        let res = fetchMissav(url, direct: 8.0, viaTunnel: 10.0, playlist: false)
        guard (200..<400).contains(res.status), !res.body.isEmpty else {
            // **1.10.104 / 155：原生这条路又被挡，就让取票时留下的那个页面代取这一片。**
            // 清单已经是页面身份取的了；如果 CDN 连分片也按指纹判（补多少头都没用），
            // 这是唯一还能拿到字节的路：页面 fetch → base64 → 原生。一片 1MB 上下，几百毫秒。
            if let slug = MavTicketStore.shared.slug(forUpstream: url.absoluteString),
               let pageBytes = mavSegmentViaPage(url.absoluteString, slug: slug), !pageBytes.isEmpty {
                let why = res.error ?? "HTTP \(res.status)"
                Diag.shared.addThrottled("MissAV 分片原生被挡（\(why)）→ 页面代取成功 · \(pageBytes.count) 字节 · \(url.lastPathComponent)",
                                         key: "seg.mavpage.\(url.lastPathComponent)", seconds: 30)
                reply(fd, 200, "video/mp2t", pageBytes)
                return
            }
            Diag.shared.addThrottled("MissAV 分片取不到（\(res.error ?? "HTTP \(res.status)")）· \(url.lastPathComponent)",
                                     key: "seg.mav.fail.\(url.lastPathComponent)", seconds: 20)
            // 分片也被挡：顺手把同一部片的清单地址拿去换节点（清单过了分片一般也就过了）
            let dir = url.deletingLastPathComponent()
            if let pl = URL(string: dir.appendingPathComponent("video.m3u8").absoluteString) {
                scanMissavNodes(pl, why: "分片取不到 HTTP \(res.status)")
            }
            reply(fd, 502, "text/plain", Data("missav seg unavailable".utf8))
            return
        }
        noteMavSegmentOK(url, bytes: res.body.count)
        reply(fd, 200, "video/mp2t", res.body)
    }

    /// MissAV 分片到位（159）。
    ///
    /// 以前分片这条**完全静默** —— 成功不打、失败才打。真机上「清单拿到了、画面却不出」时，
    /// 光看日志分不清是分片一片都没到、还是到了但解码不出来，只能靠猜。
    /// 现在成功也留一条（一分钟最多一条，带文件名和字节数）：有这条就说明数据在流动。
    private func noteMavSegmentOK(_ url: URL, bytes: Int) {
        guard AppConfig.isMissavCDN(url.host) else { return }
        Diag.shared.addThrottled("MissAV 分片到位 · \(url.lastPathComponent) · \(bytes) 字节（分片这条路是通的；画质/解码的问题就看别的行）",
                                 key: "seg.mav.ok", seconds: 60)
    }

    /// 点播日志的前缀：同一套「整表保留」逻辑现在两家在用，日志得分得清是谁
    private static func podName(_ base: URL) -> String {
        AppConfig.isMissavCDN(base.host) ? "MissAV " : "115 "
    }

    /// 首片 64KB 实检：115 的「空 master」不能只看清单行数就判死，得真取一次字节。
    private func cloudProbe(_ url: String) -> Int? {
        guard let got = cloudGet(url, range: "bytes=0-65535", seconds: 10) else { return nil }
        guard got.status == 200 || got.status == 206 else { return nil }
        return got.body.count
    }

    /// 清单诊断预览：长地址折成 `<url>`，换行显形成 `⏎`（CR 会标 `⏎CR`）。
    /// 下次再出「空壳」，一眼就能看出是换行不认、还是源站真的只回了 `#EXTM3U`。
    private static func m3uPreview(_ text: String, limit: Int = 180) -> String {
        var s = text.replacingOccurrences(of: "\r\n", with: "⏎")
        s = s.replacingOccurrences(of: "\r", with: "⏎CR")
        s = s.replacingOccurrences(of: "\n", with: "⏎")
        if let re = try? NSRegularExpression(pattern: "https?://[^\\s⏎]+") {
            let ns = s as NSString
            s = re.stringByReplacingMatches(in: s,
                                            range: NSRange(location: 0, length: ns.length),
                                            withTemplate: "<url>")
        }
        return String(s.prefix(limit))
    }

    /// 清单里第一条真正的地址行（不是 # 开头那种属性行）
    private static func firstMediaLine(_ text: String) -> String? {
        let t0 = C115.normalize(text)
        for raw in t0.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t.hasPrefix("#") { continue }
            return t
        }
        return nil
    }

    /// 115 原档整片：带登录态、按 Range 边收边发。内核看到的是一条本机 http 流，拖进度照 Range 走。
    private func serveCloudFile(_ fd: Int32, url: URL, req: String) {
        var r = URLRequest(url: url)
        r.timeoutInterval = 30
        r.cachePolicy = .reloadIgnoringLocalCacheData
        PlaylistRelay.decorate(&r)
        if let rg = Self.headerValue(req, name: "range") {
            r.setValue(rg, forHTTPHeaderField: "Range")
        }
        r.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        let pump = CloudFilePump(fd: fd)
        let session = URLSession(configuration: cfg, delegate: pump, delegateQueue: nil)
        let task = session.dataTask(with: r)
        task.resume()
        _ = pump.done.wait(timeout: .now() + 600)
        session.invalidateAndCancel()
        if pump.failed {
            Diag.shared.addThrottled("115 整片转发中断 · HTTP \(pump.status) · 已送 \(pump.sent) 字节",
                                     key: "cloudfile.f.\(url.lastPathComponent)", seconds: 30)
        } else {
            Diag.shared.addThrottled("115 整片转发完成 · HTTP \(pump.status) · 已送 \(pump.sent) 字节",
                                     key: "cloudfile.ok.\(url.lastPathComponent)", seconds: 30)
        }
    }

    /// 115 整片（mp4）的流式转发泵：响应头一到就先写给内核，之后每来一块转一块。
    private final class CloudFilePump: NSObject, URLSessionDataDelegate {
        let fd: Int32
        private let mtx = NSLock()
        private var _failed = false
        private var _sent = 0
        private var lastNote = Date.distantPast
        var failed: Bool { mtx.lock(); defer { mtx.unlock() }; return _failed }
        var sent: Int { mtx.lock(); defer { mtx.unlock() }; return _sent }
        private(set) var status = 0
        let done = DispatchSemaphore(value: 0)

        init(fd: Int32) { self.fd = fd }

        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let h = response as? HTTPURLResponse else {
                mtx.lock(); _failed = true; mtx.unlock()
                completionHandler(.cancel)
                return
            }
            status = h.statusCode
            guard (200..<300).contains(h.statusCode) else {
                // 上游不给（实测 115 原档 mp4 对带 Cookie / 只带 UA / 什么都不带一律 403）：
                // 明确回一条 502 给内核，让它当场判这条候选不通、立刻跳下一条，不用干等超时。
                let msg = "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = PlaylistRelay.sendAllBytes(fd, Data(msg.utf8))
                mtx.lock(); _failed = true; mtx.unlock()
                completionHandler(.cancel)
                return
            }
            var head = "HTTP/1.1 \(h.statusCode) \(h.statusCode == 206 ? "Partial Content" : "OK")\r\n"
            let ct = h.value(forHTTPHeaderField: "Content-Type") ?? "video/mp4"
            head += "Content-Type: \(ct)\r\n"
            if let cr = h.value(forHTTPHeaderField: "Content-Range") { head += "Content-Range: \(cr)\r\n" }
            if h.expectedContentLength > 0 { head += "Content-Length: \(h.expectedContentLength)\r\n" }
            head += "Accept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            if PlaylistRelay.sendAllBytes(fd, Data(head.utf8)) {
                completionHandler(.allow)
            } else {
                mtx.lock(); _failed = true; mtx.unlock()
                completionHandler(.cancel)
            }
        }

        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if failed { return }
            if PlaylistRelay.sendAllBytes(fd, data) {
                mtx.lock()
                _sent += data.count
                let now = Date()
                let needNote = now.timeIntervalSince(lastNote) > 0.3
                if needNote { lastNote = now }
                mtx.unlock()
                // 让「这台在送字节」的账跟着真实流量走（首帧预算靠它决定要不要多等一会儿）
                if needNote { PlaylistRelay.shared.noteRawBytes() }
            } else {
                // 内核换台/关连接了，别再往这条死连接上灌
                mtx.lock(); _failed = true; mtx.unlock()
                dataTask.cancel()
            }
        }

        func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if error != nil { mtx.lock(); _failed = true; mtx.unlock() }
            done.signal()
        }
    }

    /// 从原始请求头里取一个字段（Range 要用）
    private static func headerValue(_ req: String, name: String) -> String? {
        for line in req.split(separator: "\r\n").dropFirst() {
            guard let i = line.firstIndex(of: ":") else { continue }
            if line[..<i].trimmingCharacters(in: .whitespaces).lowercased() == name {
                return String(line[line.index(after: i)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // MARK: - 分片代理（治「跳片 → 音画失步」）

    /// 内核来要一片。命中内存缓存直接回；没有就去上游取，取不到退回 302。
    ///
    /// 关键取舍：**这里绝不长时间空等**。播放器对一片的耐心就几秒，
    /// 中继把总预算压在 ~16 秒内，超了立刻 302 让内核自己试，
    /// 这样最坏也就是回到「直连源站」的老行为，不会把起播拖死。
    /// 分片的「边收边发」泵。
    ///
    /// 以前一片是 `dataTask` 整片下完 → 再一次性写给内核，也就是 **store-and-forward**：
    /// 用户等的是「这一片在整条链路上跑完的时间」。直连时内核是边下边播的，
    /// 一进中继就变成整片结算 —— 1080p 一片 4.8MB，跨境跑一趟好几秒，
    /// 每十秒卡一下正是这么来的。这里改成 pass-through：上游一回响应头就把头写给内核，
    /// 之后每收到一块就转一块。
    private final class SegPump: NSObject, URLSessionDataDelegate {
        let fd: Int32
        let keepCap: Int
        /// headSent 会被 delegate 队列写、被中继的工作线程读，得有一把锁
        private let mtx = NSLock()
        private var _headSent = false
        var headSent: Bool {
            mtx.lock(); defer { mtx.unlock() }
            return _headSent
        }
        private(set) var aborted = false
        private(set) var finishedClean = false
        private(set) var acc = Data()
        /// 上一次往「中继收字节时刻」记账的时间（限到 0.3 秒一次，别每 16KB 就抢锁）
        private var lastNoteAt = Date.distantPast
        let headReady = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)

        /// 这条分片属于哪个中继条目 —— 「已送进内核」的记账要挂在它名下（见 didReceive data）
        private let segID: String

        init(fd: Int32, keepCap: Int, segID: String) {
            self.fd = fd
            self.keepCap = keepCap
            self.segID = segID
        }

        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let h = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                headReady.signal()
                return
            }
            let status = h.statusCode
            guard (200..<300).contains(status) else {
                completionHandler(.cancel)
                headReady.signal()
                return
            }
            // 有些网关会回 200 + 一张 HTML 错误页。那种东西一旦进内核就是解码报错，
            // 不如当场撒手，交给下面的兜底链去换协议/换线路。
            let ct = (h.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if ct.contains("text/html") || ct.contains("text/plain") {
                completionHandler(.cancel)
                headReady.signal()
                return
            }
            // 上游给了长度就照抄给内核（它收到够数就能收工，不用死等 close）；
            // 没给（chunked / 直播无限流）就用 close 定界 —— 中继返回时一定会关 fd，
            // 内核照样能收到 EOF。
            var head = "HTTP/1.1 200 OK\r\n"
            head += "Content-Type: video/mp2t\r\n"
            if h.expectedContentLength > 0 { head += "Content-Length: \(h.expectedContentLength)\r\n" }
            head += "Cache-Control: no-store\r\n"
            head += "Connection: close\r\n\r\n"
            if PlaylistRelay.sendAllBytes(fd, Data(head.utf8)) {
                mtx.lock(); _headSent = true; mtx.unlock()
                completionHandler(.allow)
            } else {
                aborted = true
                completionHandler(.cancel)
            }
            headReady.signal()
        }

        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard headSent, !aborted else { return }
            if acc.count + data.count <= keepCap { acc.append(data) }
            // HLS 台也要往「中继上次真收到上游字节」记一笔。
            // 以前只有裸流 serveRaw 记，HLS 台判断流时读到的是上一台裸流的残值
            // （实测打出「中继 178.8 秒前还在收上游数据」，那其实是上一台 Redlight HD 的时刻）。
            mtx.lock()
            let now = Date()
            let needNote = now.timeIntervalSince(lastNoteAt) > 0.3
            if needNote { lastNoteAt = now }
            mtx.unlock()
            if needNote { PlaylistRelay.shared.noteRawBytes() }
            if !PlaylistRelay.sendAllBytes(fd, data) {
                // 内核换台/关连接了：别再往这条死连接上灌
                aborted = true
                dataTask.cancel()
                return
            }
            // **「分片真送进内核」的记账（2026-12-25 夜修，之前是空的）**
            //
            // 1.10.29(80) 的首帧顺延靠 `recentSegmentFlow` 判「字节还在往里送」，
            // 可那个时刻只在 streamSegment **整片返回之后**才打点 —— 而 streamSegment
            // 要等这一片下完（最多 16 秒）才返回。首帧预算 4.5 秒到点时，第一片正卡在
            // 传输中间，一次打点都没有 → 判据永远说「没在送」→ 顺延永不触发。
            //
            // 真机铁证（1.10.29(80) 日志 14:06:44 DORCEL TV）：清单 0.9 秒就拿到了，
            // 分片一直在拉（HEVC 单片实测 1.62MB / 分片时长 4~6 秒，用户链路上要 5~8 秒），
            // 4.9 秒一到就「没出画面（超时）」跳走，中间连一句「首帧到点了但分片仍在往里送」
            // 都没打 —— 三条候选全这么死的。
            if needNote { PlaylistRelay.shared.noteSegmentFlowFor(segID) }
        }

        func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finishedClean = (error == nil) && !aborted
            headReady.signal()
            done.signal()
        }
    }

    private enum StreamOutcome {
        case notTaken
        /// 已接管：头和字节都喂给内核了。complete=true 时 body 是完整的一片，可以进缓存。
        case done(Data, complete: Bool)
    }

    /// 尝试流式转发一片。`.notTaken` 表示没接管 —— 调用方接着走原来那套整片兜底链，一条不少。
    private func streamSegment(_ fd: Int32, u: URL, id: String, deadline: Date) -> StreamOutcome {
        let gate = hostAcquire(u)
        defer { hostRelease(gate) }

        let left = max(3, min(15, deadline.timeIntervalSinceNow))
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = left
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        var req = URLRequest(url: u)
        req.timeoutInterval = left
        req.cachePolicy = .reloadIgnoringLocalCacheData
        PlaylistRelay.decorate(&req)
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        let pump = SegPump(fd: fd, keepCap: Self.segKeepBytes, segID: id)
        let session = URLSession(configuration: cfg, delegate: pump, delegateQueue: nil)
        let task = session.dataTask(with: req)
        task.resume()

        // 响应头 2.5 秒内没到（连接层慢/被拒/要换线路）：立刻撒手，交回兜底链，
        // 不让内核干等我们。注意先看 headSent —— 超时那一刻头可能刚好已经发出去了，
        // 那时候再交回兜底，就会对同一条连接写第二个响应。
        _ = pump.headReady.wait(timeout: .now() + 2.5)
        if !pump.headSent {
            task.cancel()
            session.invalidateAndCancel()
            return .notTaken
        }
        if pump.done.wait(timeout: .now() + max(1, deadline.timeIntervalSinceNow)) == .timedOut {
            task.cancel()
        }
        session.finishTasksAndInvalidate()
        return .done(pump.acc, complete: pump.finishedClean)
    }

    /// 让取票时留下的那个页面代取一片（同步等，给中继线程用）
    private final class PageSegBox { var data: Data? }
    private func mavSegmentViaPage(_ url: String, slug: String) -> Data? {
        let box = PageSegBox()
        let sem = DispatchSemaphore(value: 0)
        Task { @MainActor in
            box.data = await MavTicket.shared.segment(url, slug: slug)
            sem.signal()
        }
        // 165：从 9 秒放到 14 秒。一片 2~4MB 走 JS 桥实测 0.4~1.2 秒，
        // 但页面刚重开（人机校验重跑）时第一片要等页面就绪，9 秒会把它掐掉。
        _ = sem.wait(timeout: .now() + 14)
        return box.data
    }

    private func serveSegment(_ fd: Int32, id: String, seqNo: Int) {
        lock.lock()
        if let c = segBody[id]?[seqNo], Date().timeIntervalSince(c.at) < Self.segKeepSec {
            let body = c.body
            lock.unlock()
            reply(fd, 200, "video/mp2t", body)
            noteSegFlow(id)
            // 这一片是本地命中，播放器马上会要下一片 —— 现在就去把下一片抢下来。
            prefetchNext(id: id, after: seqNo)
            return
        }
        let upStr = segURL[id]?[seqNo]
        lock.unlock()

        guard let s = upStr, let u = URL(string: s) else {
            // 窗口已经滚掉这片：让内核去问源站（它手上也可能是旧地址，失败就换下一条）
            reply(fd, 404, "text/plain", Data("seg unknown".utf8))
            return
        }

        // **总预算 16 秒**：内核那边一条片最多等 20 秒（network-timeout=20）。
        // 中继这边以前三级兜底各 15 秒，最坏能拖到 45 秒 —— 内核早就超时把连接掐了，
        // 中继还在往一条已经关闭的 socket 上写几 MB 的数据。那一下就是闪退的来源
        // （对端关闭后继续 send → SIGPIPE，进程直接被系统杀掉）。
        // 现在所有兜底共用这 16 秒，超了就立刻 302 让内核自己接。
        // 单次给到 15 秒不是随便定的：央视那片 5.4MB 在你家链路上实测要 15 秒上下，
        // 给短了反而把本来能下来的片掐掉、只能重下一遍。
        let deadline = Date().addingTimeInterval(16)

        // 直连路径先试「边收边发」：首字节立刻进内核，不用等整片下完。
        // 走隧道的主机不在这儿试（那批要经用户的节点，另有通路）；
        // 刚被源站拒过的也不试，省掉 2.5 秒白等。
        // 115 的分片必须带 Cookie + 它自己的 UA，裸 socket 这条不带任何头，直取必被拒；
        // 让它直接落到下面 fetchSegment（走 decorate，登录态齐）。
        if let h = u.host, !Tunnel.shared.isForcedHost(h),
           !C115.isCloudHost(u.absoluteString), !recentlyFailed(u.absoluteString),
           case .done(let pumped, let complete) = streamSegment(fd, u: u, id: id, deadline: deadline) {
            if complete, !pumped.isEmpty {
                lock.lock()
                var m = segBody[id] ?? [:]
                m[seqNo] = SegBody(at: Date(), body: pumped)
                var totalBytes = Self.trimChannel(&m, keepSeq: seqNo)
                if totalBytes > Self.segKeepBytes {
                    for k in m.keys.sorted() where totalBytes > Self.segKeepBytes && k != seqNo {
                        totalBytes -= (m[k]?.body.count ?? 0)
                        m.removeValue(forKey: k)
                    }
                }
                segBody[id] = m
                Self.trimSegmentCache(&segBody)
                lock.unlock()
            }
            // 这一片已经在往内核走，顺手把下一片也抢下来
            if !pumped.isEmpty { noteSegFlow(id) }
            prefetchNext(id: id, after: seqNo)
            return
        }

        var res = fetchSegment(u, budget: deadline)

        // 403 / 509 是源站**明确拒绝**（没权限 / 带宽配额用尽），不是这一跳抽风。
        // 同一个出口 IP 换协议、换端口、换边缘节点全都一样被拒，重试只会在那儿多打几下，
        // 把本来只封几十秒的源直接打成「整站 502」（欧美那两台 88.212.7.11 / 31.43.191.125
        // 就是这么被打死的）。这种情况立刻退回 302，交给内核自己决定。
        let hardRefused = (res.status == 403 || res.status == 509)
        if hardRefused {
            // 403 隔半秒补一次：台湾成人那批面板的 403 是「同一秒请求太多」的短闸门，
            // 不是永久拒绝——实测分片本身 17/17 都 200，只是打太密才被拒。
            // 只补一次，绝不多打（多打就是把面板惹毛、把用户家的 IP 封掉）。
            //
            // **2026-12-25**：这条 403 也可能是**我们自己**占满了并发配额（播放 1 条 + 这一片）。
            // 那种情况下退避要拉长到 1.2 秒（等播放那条走一段），
            // 并且绝不把播放器 302 回直连 —— 那等于让它再开一条新连接，配额更紧。
            if res.status == 403, deadline.timeIntervalSinceNow > 3 {
                let clashKey = Net.hostKey(u.absoluteString)
                let selfClash = Net.HostConn.shared.selfClash(clashKey)
                if selfClash { Net.HostConn.shared.shrink(clashKey) }
                usleep(selfClash ? 1_200_000 : 500_000)
                let again = fetchSegment(u, budget: deadline)
                if (200..<400).contains(again.status), !again.body.isEmpty {
                    res = again
                    if selfClash {
                        Diag.shared.addThrottled("分片 403 是自己撞出来的，退避 1.2 秒后已取到 · \(u.host ?? "")",
                                                 key: "seg.selfclash.\(id)", seconds: 30)
                    }
                }
            }
            // 欧美源的分片 403 同样是**按出口地域拒**（实测亚洲出口恒 403、换出口 200），
            // 退避多少次都没用，先换出口再取一次；拿到就走，拿不到照旧退 302。
            if (res.status == 403 || res.status == 407), let wh = u.host,
               AppConfig.isWestHost(wh), !Tunnel.shared.isForcedHost(wh),
               Tunnel.shared.port != 0, Tunnel.shared.proxiedSession != nil {
                Tunnel.shared.forceHost(wh)
                let via = fetchSegment(u, budget: deadline)
                if (200..<400).contains(via.status), !via.body.isEmpty {
                    res = via
                    Diag.shared.addThrottled("分片 403 是按出口地域拒，换出口后已取到 · \(wh)",
                                             key: "seg.west.\(wh)", seconds: 300)
                } else {
                    Tunnel.shared.releaseHost(wh)
                }
            }
            if res.status == 403 || res.status == 509 {
                Diag.shared.addThrottled("分片被源站拒绝（\(res.status)），不重试 · \(u.host ?? "")",
                                         key: "seg.refuse.\(id)", seconds: 30)
                replyRedirect(fd, u.absoluteString)
                return
            }
        }

        // ⓪ 连接层就失败（status == 0：TCP 建不起来 / TLS 握手不过）→ 直接借用户的节点。
        //
        // 这类和「源站回了 502」不是一回事：502 是边缘能到源站、只是出错，换协议换端口
        // 换 CF 入口有用；status==0 是根本连不上那批 IP（运营商掐掉的），换什么都白搭，
        // 硬试只会把起播拖成 8 秒 × 3 轮。台湾龙华那 7 台就是这一类。
        if !hardRefused, res.status == 0,
           let h = u.host, !Tunnel.shared.isForcedHost(h),
           Tunnel.shared.port != 0, Tunnel.shared.proxiedSession != nil {
            Tunnel.shared.forceHost(h)
            let viaTunnel = fetchSegment(u, budget: deadline)
            if (200..<400).contains(viaTunnel.status), !viaTunnel.body.isEmpty {
                Diag.shared.addThrottled("分片直连连不上，改走你的节点 · \(h)",
                                         key: "seg.tunnel0.\(h)", seconds: 300)
                res = viaTunnel
            } else {
                Tunnel.shared.releaseHost(h)
            }
        }

        // ① 换协议（http ↔ https）：国内对明文 80 干扰最重
        if !(200..<400).contains(res.status) || res.body.isEmpty,
           deadline.timeIntervalSinceNow > 2, let alt = Self.otherScheme(u) {
            let r2 = fetchSegment(alt, budget: deadline)
            if (200..<400).contains(r2.status), !r2.body.isEmpty {
                Self.memoSet(u, Self.memoToken(scheme: alt.scheme ?? "http", port: alt.port))
                res = r2
            }
        }
        // ② 换 CF 支持的备用端口（实测 2082 能通，国内基本不拦）
        if !(200..<400).contains(res.status) || res.body.isEmpty,
           deadline.timeIntervalSinceNow > 2,
           let (r3, usedPort) = fetchSegmentViaAltPort(u, budget: deadline) {
            Self.memoSet(u, Self.memoToken(scheme: "http", port: usedPort))
            res = r3
        }

        // ③ 直连全折了 → 走用户自己的节点取这一片。
        //
        // 龙华那 7 台清单和分片在同一个被掐的 CF 上：清单走节点救回来了，
        // 分片还得用同一条出口，否则「清单通了、片还是拿不到」，点开照旧黑。
        //
        // 同清单那条：只认连接层失败（见 isConnectFailure）。分片 403 多半是 token 过期
        // 或按 IP 限流，那时换节点 = 换一个出口继续撞，还会把主机永久钉在节点上。
        if Self.isConnectFailure(res),
           deadline.timeIntervalSinceNow > 2,
           let h = u.host, !Tunnel.shared.isForcedHost(h),
           Tunnel.shared.port != 0, Tunnel.shared.proxiedSession != nil {
            Tunnel.shared.forceHost(h)
            let r4 = fetchSegment(u, budget: deadline)
            if (200..<400).contains(r4.status), !r4.body.isEmpty {
                Diag.shared.addThrottled("分片直连不通，改走你的节点 · \(h)",
                                         key: "seg.tunnel.\(h)", seconds: 300)
                res = r4
            } else {
                Tunnel.shared.releaseHost(h)
            }
        }

        guard (200..<400).contains(res.status), !res.body.isEmpty else {
            // 115 的分片绝不 302 交回内核：内核没有 Cookie / 不带 115 的 UA，去了就是 403。
            // 直接 502 让内核重试同一条，中继下一轮再代取（这片的连接有时只是抖一下）。
            if C115.isCloudHost(u.absoluteString) {
                // **184：先重取一份清单换新签名，别拿老地址让内核反复重试。**
                // 115 的签名会过期 / 换边缘，403 是常态而不是「源站封我们」；
                // 重取一次通常就通了，比让内核重试 3 次老地址强得多。
                if retryCloudSeg(id: id, seq: seqNo, fd: fd) { return }
                Diag.shared.addThrottled("115 分片这轮没取到（已重取名一次）· 让内核重试（不交内核直连） · \(res.error ?? "HTTP \(res.status)")",
                                         key: "seg.c115fail.\(id).\(seqNo)", seconds: 20)
                reply(fd, 502, "text/plain", Data("cloud segment retry".utf8))
                return
            }
            // **googlevideo 的分片绝不能 302 交回内核。**
            //
            // 2026-12-31 真机日志原文：
            // ```
            // 13:11:17  分片取不到，退回直连 · rr4---sn-ajab55-5c.googlevideo.com · 发生了SSL错误，无法建立与该服务器的安全连接。
            // 13:12:15  Invalid video timestamp: 29.978822 -> 25.012156
            // 13:12:30  音画时间轴已错位，整台重开重新对齐（第 2 次）
            // ```
            // 它的直链是按「签发时的出口 IP」签的，内核在我们这台设备上直连
            // googlevideo 这台分片机，TLS 都建不起来（国内网络）。302 之后内核必然失败，
            // ffmpeg 的 hls 就重开整份清单 → PTS 退回一片 → 音画错位 → 整台重开。
            // 现在改成 502：内核按 seg_max_retry 重试**这一片**，中继下一轮用同一个出口再取一次。
            // 少一片代价是画面停一下；退回直连的代价是整场直播从头错位。
            if u.host?.lowercased().contains("googlevideo") == true {
                Diag.shared.addThrottled("YouTube 分片这轮没取到 · 让内核重试（不交内核直连）· \(u.host ?? "") · \(res.error ?? "HTTP \(res.status)")",
                                         key: "seg.gvretry.\(id).\(seqNo)", seconds: 20)
                reply(fd, 502, "text/plain", Data("yt segment retry".utf8))
                return
            }
            // 退回老行为：302 让内核自己去试。**绝不会比不代理更差。**
            Diag.shared.addThrottled("分片取不到，退回直连 · \(u.host ?? "") · \(res.error ?? "HTTP \(res.status)")",
                                     key: "seg.fail.\(id).\(seqNo)", seconds: 20)
            // 「清单能拉到、分片 502/404」这类源，光看清单是判不出来的：
            // 辽宁那 8 台的 bfgd 清单一拉就有 3 片，片全回 502。
            // 记下这条源刚判死，起播那边就能立刻跳，不用等满首帧预算。
            markFailId(id)
            replyRedirect(fd, u.absoluteString)
            return
        }

        lock.lock()
        var m = segBody[id] ?? [:]
        m[seqNo] = SegBody(at: Date(), body: res.body)
        // 按**时间**留片，不再按片数（片数对 1 秒一片的源等于只留 6 秒，见 segKeepSec）
        var totalBytes = Self.trimChannel(&m, keepSeq: seqNo)
        if totalBytes > Self.segKeepBytes {
            for k in m.keys.sorted() where totalBytes > Self.segKeepBytes && k != seqNo {
                totalBytes -= (m[k]?.body.count ?? 0)
                m.removeValue(forKey: k)
            }
        }
        segBody[id] = m
        // **全局上限**：以前这个 80MB 是「每台」的上限，而 id 要留 400 个才淘汰 ——
        // 连点十几二十个台之后，每个台墙上都挂着几十 MB 的分片缓存，进程内存一路涨到
        // 被系统按内存杀掉（同样是「闪退」，没有任何报错）。这里改成跨台合计封顶，
        // 超了按时间淘汰最旧的那些片。
        Self.trimSegmentCache(&segBody)
        lock.unlock()

        reply(fd, 200, "video/mp2t", res.body)
        noteSegFlow(id)

        // 当前片刚落地，趁播放器还在播它，把下一片先抢到内存里。
        prefetchNext(id: id, after: seqNo)
    }

    /// 抢先取下一片（治台湾区/欧美区「播一播卡一下」）。
    ///
    /// 那两片区分片都是 10 秒、2~3MB（≈2 Mbps），但跨境单流吞吐一直在抖：
    /// 内核手里的缓冲就一两片，抖一下立刻欠载 → `paused-for-cache` →
    /// 用户看到的就是「播一播卡住，过会儿又自己好」。
    ///
    /// 中继多抢一片放在本地内存：下一次抖动被这片挡掉，播放器来要时直接命中，
    /// 从 loopback 读几乎是零延迟。代价是每台多占一片内存（2~3MB），
    /// 有跨台 64MB 硬顶 + 单台 40MB 上限兜着，不会像 1.9.6 那样把进程撑爆。
    ///
    /// 三条纪律：
    /// 1. 只抢「下一片」，不贪多 —— 抢多了就是跟正在播的那片抢跨境带宽，反而更卡。
    /// 2. 抢失败**不判死源**（markFailId 不在这条路上），预取是加分项，不该影响选源。
    /// 3. 全程后台线程 + 同一片去重，绝不阻塞内核的请求。
    /// **115 分片重签名后再取一次（2027-01-01 / 184）。**
    /// 返回 true = 这一片的字节已经回给内核了，调用方直接 return。
    /// 返回 false = 重取也没成，让调用方照旧报错。
    private func retryCloudSeg(id: String, seq: Int, fd: Int32) -> Bool {
        guard let fresh = refreshCloudSegMap(id: id), let ns = fresh[seq],
              let nu = URL(string: ns) else { return false }
        let again = fetchSegment(nu, budget: Date().addingTimeInterval(16))
        guard (200..<400).contains(again.status), !again.body.isEmpty else { return false }
        lock.lock()
        var m = segBody[id] ?? [:]
        m[seq] = SegBody(at: Date(), body: again.body)
        _ = Self.trimChannel(&m, keepSeq: seq)
        segBody[id] = m
        Self.trimSegmentCache(&segBody)
        lock.unlock()
        Diag.shared.addThrottled("115 分片签名过期 → 重取清单换新地址拿到（第 \(seq) 片 · \(again.body.count) 字节）",
                                 key: "seg.c115refresh.\(id)", seconds: 20)
        reply(fd, 200, "video/mp2t", again.body)
        prefetchNext(id: id, after: seq)
        return true
    }

    /// **重新取一份 115 清单的分片地图（2027-01-01 / 184）。**
    ///
    /// 115 的分片地址是带签名的，签在「签发时那台 CDN 边缘 + 那一刻」上：
    /// 播到一半地址过期、或者 CDN 换了边缘，老地址就一律 403。
    /// 以前这里只回一条 502 让内核重试 —— 内核手里还是同一条老地址，重试几次照样 403，
    /// 于是判这条候选死、跳下一部，用户看到的就是「播到一半自己跳了 / 直接黑屏」。
    ///
    /// 现在由中继重走一遍 master → 子清单，拿到一批新签名的地址写回 `segURL[id]`。
    /// 拿不到就返回 nil，调用方照旧报错，不影响别的通路。
    private func refreshCloudSegMap(id: String) -> [Int: String]? {
        lock.lock()
        let upStr = upstream[id]
        lock.unlock()
        guard let upStr, C115.isCloudHost(upStr), let base = URL(string: upStr) else { return nil }
        guard let got = cloudGet(upStr, seconds: 12), (200..<400).contains(got.status),
              let t0 = Self.decodeText(got.body) else { return nil }
        let text = C115.normalize(t0)

        var listText = text
        var listURL = base
        if !text.contains("#EXTINF") {
            guard let v = C115.bestVariant(text, want4K: C115.want4K(for: upStr)) else { return nil }
            let vurl = absolute(v, base: base) ?? v
            guard let vu = URL(string: vurl),
                  let sub = cloudGet(vurl, seconds: 12), (200..<400).contains(sub.status),
                  let st = Self.decodeText(sub.body) else { return nil }
            listText = st
            listURL = vu
        }
        var map: [Int: String] = [:]
        var n = 0
        for raw in listText.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let abs = absolute(line, base: listURL) else { continue }
            n += 1
            map[n] = abs
        }
        guard !map.isEmpty else { return nil }
        lock.lock()
        segURL[id] = map
        lock.unlock()
        Diag.shared.addThrottled("115 清单已重取 · \(map.count) 片新签名",
                                 key: "seg.c115remark.\(id)", seconds: 30)
        return map
    }

    private func prefetchNext(id: String, after seq: Int) {
        // 2026-12-24：一次抢**两片**。YouTube 那批一片 5 秒 / 2.5~3.6MB，
        // 跨境抖一下就是 1~2 秒，只备一片顶不住；而 1 秒一片的薄源（华视）
        // 每轮只来一片新的，不提前多抢几片就跟不上滚动窗口。
        prefetch(id: id, seq: seq + 1)
        prefetch(id: id, seq: seq + 2)
    }

    private func prefetch(id: String, seq: Int) {
        guard seq > 0 else { return }
        lock.lock()
        guard let nextStr = segURL[id]?[seq], let nextURL = URL(string: nextStr) else {
            lock.unlock(); return
        }
        if let c = segBody[id]?[seq], Date().timeIntervalSince(c.at) < 30 {
            lock.unlock(); return
        }
        let key = "\(id)#\(seq)"
        // 同时在飞的预取封顶 8 条：多台同时切台时不至于把本地网络打满。
        guard !prefetching.contains(key), prefetching.count < 8 else { lock.unlock(); return }
        prefetching.insert(key)
        let host = Self.memoGet(nextURL)
        lock.unlock()

        Self.prefetchQueue.async { [weak self] in
            guard let self else { return }
            var got: Data?
            // 走协议记忆：该主机记住了哪个协议/端口能通，就先按那条打，节省一轮白等。
            var target = nextURL
            if let h = host, let (sch, port) = Self.memoParse(h),
               let alt = Self.variant(nextURL, scheme: sch, port: port) { target = alt }
            let r = self.fetchSegment(target, budget: Date().addingTimeInterval(15))
            if (200..<400).contains(r.status), !r.body.isEmpty {
                got = r.body
            } else if let alt = Self.otherScheme(nextURL) {
                let r2 = self.fetchSegment(alt, budget: Date().addingTimeInterval(12))
                if (200..<400).contains(r2.status), !r2.body.isEmpty { got = r2.body }
            }

            self.lock.lock()
            self.prefetching.remove(key)
            if let body = got, self.segURL[id]?[seq] != nil {
                var m = self.segBody[id] ?? [:]
                m[seq] = SegBody(at: Date(), body: body)
                Self.trimChannel(&m, keepSeq: seq)
                self.segBody[id] = m
                Self.trimSegmentCache(&self.segBody)
            }
            self.lock.unlock()
        }
    }

    /// 单台分片缓存按**时间**裁，返回剩下的总字节。必须在持有 lock 时调用。
    @discardableResult
    private static func trimChannel(_ m: inout [Int: SegBody], keepSeq: Int) -> Int {
        let cutoff = Date().addingTimeInterval(-segKeepSec)
        if m.count > 8 {
            m = m.filter { $0.value.at >= cutoff || $0.key == keepSeq }
        }
        if m.count > segKeepMaxCount {
            var keep = Set(m.keys.sorted().suffix(segKeepMaxCount))
            keep.insert(keepSeq)
            m = m.filter { keep.contains($0.key) }
        }
        return m.values.reduce(0) { $0 + $1.body.count }
    }

    /// 跨台合计的分片缓存封顶（必须在持有 lock 时调用）。
    private static func trimSegmentCache(_ cache: inout [String: [Int: SegBody]]) {
        var all: [(id: String, seq: Int, at: Date, bytes: Int)] = []
        var total = 0
        for (id, m) in cache {
            for (seq, b) in m {
                all.append((id, seq, b.at, b.body.count))
                total += b.body.count
            }
        }
        guard total > segTotalBytes else { return }
        all.sort { $0.at < $1.at }
        for e in all {
            if total <= segTotalBytes { break }
            total -= e.bytes
            cache[e.id]?.removeValue(forKey: e.seq)
            if cache[e.id]?.isEmpty == true { cache.removeValue(forKey: e.id) }
        }
    }

    /// 取一片。单次最多等 15 秒（不超总预算）—— 央视那批一片 5.4MB（≈8.6 Mbps），
    /// 你家链路上实测要 15 秒上下才拉完，给短了就是逼它跳片或白重下一遍。
    private func fetchSegment(_ u: URL, budget: Date) -> FetchResult {
        let left = budget.timeIntervalSinceNow
        var out = FetchResult(finalURL: u)
        guard left > 0.5 else {
            out.error = "超时"
            return out
        }
        let wait = min(15, left)
        var req = URLRequest(url: u)
        req.timeoutInterval = wait
        req.cachePolicy = .reloadIgnoringLocalCacheData
        PlaylistRelay.decorate(&req)
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let sem = DispatchSemaphore(value: 0)
        let gate = hostAcquire(req.url ?? u)
        defer { hostRelease(gate) }
        sessionFor(req.url).dataTask(with: req) { data, resp, err in
            if let h = resp as? HTTPURLResponse {
                out.status = h.statusCode
                if let fu = h.url { out.finalURL = fu }
                for (k, v) in h.allHeaderFields {
                    let key = String(describing: k).lowercased()
                    if key == "cf-ray" || key == "server" || key == "cf-cache-status"
                        || key == "content-type" || key == "x-cache" {
                        out.headers[key] = String(describing: v)
                    }
                }
            }
            if let d = data { out.body = d }
            if let err { out.error = err.localizedDescription }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + wait + 0.5)
        if out.status == 0, out.error == nil { out.error = "超时" }
        return out
    }

    private func fetchSegmentViaAltPort(_ u: URL, budget: Date) -> (FetchResult, Int)? {
        guard (u.scheme ?? "").lowercased() == "http" else { return nil }
        let cur = u.port
        guard cur == nil || cur == 80 else { return nil }
        for p in Self.cfAltPorts {
            guard budget.timeIntervalSinceNow > 1 else { return nil }
            guard let alt = Self.variant(u, scheme: "http", port: p) else { continue }
            let r = fetchSegment(alt, budget: budget)
            if (200..<400).contains(r.status), !r.body.isEmpty { return (r, p) }
        }
        return nil
    }

    // MARK: - 协议记忆（治欧美区整片 502）

    /// 每个主机「哪个协议能通」的记忆，落 UserDefaults，重启 App 不丢。
    ///
    /// 为什么需要它：欧美那批源全挂在 Cloudflare 后面，地址又都是 `http://`。
    /// 国内运营商对明文 80 的干扰极重，CF 边缘直接回 502；同一条地址换 443 走 TLS
    /// 就 302 正常（本机实测 12 个 CF 边缘 IP 走 443 全部 302、清单 200）。
    /// 以前只有「点开失败才换 https」这一层，等于每次点开都先白等一轮 8 秒失败。
    /// 记住之后，该主机所有台直接走能通的那条协议。
    private static var schemeMemo: [String: String] = {
        (UserDefaults.standard.dictionary(forKey: "zakatv.schemeMemo") as? [String: String]) ?? [:]
    }()
    private static let schemeMemoLock = NSLock()

    private static func memoKey(_ u: URL) -> String {
        (u.host ?? "").lowercased() + ":" + (u.port.map(String.init) ?? "")
    }

    /// 记忆里存的是「协议:端口」，默认端口记 0（例：`http:2082`、`https:0`）。
    private static func memoToken(scheme: String, port: Int?) -> String {
        "\(scheme.lowercased()):\(port ?? 0)"
    }

    private static func memoParse(_ token: String) -> (scheme: String, port: Int?)? {
        let parts = token.split(separator: ":")
        guard parts.count == 2, let n = Int(parts[1]) else { return nil }
        let s = String(parts[0]).lowercased()
        guard s == "http" || s == "https" else { return nil }
        return (s, n == 0 ? nil : n)
    }

    private static func memoGet(_ u: URL) -> String? {
        schemeMemoLock.lock(); defer { schemeMemoLock.unlock() }
        return schemeMemo[memoKey(u)]
    }

    private static func memoSet(_ u: URL, _ token: String) {
        guard memoParse(token) != nil else { return }
        schemeMemoLock.lock(); defer { schemeMemoLock.unlock() }
        schemeMemo[memoKey(u)] = token
        // 别让它无限长（主机数量有限，200 条足够覆盖所有区）
        if schemeMemo.count > 200 { schemeMemo.removeAll() }
        UserDefaults.standard.set(schemeMemo, forKey: "zakatv.schemeMemo")
    }

    private static func memoClear(_ u: URL) {
        schemeMemoLock.lock(); defer { schemeMemoLock.unlock() }
        guard schemeMemo.removeValue(forKey: memoKey(u)) != nil else { return }
        UserDefaults.standard.set(schemeMemo, forKey: "zakatv.schemeMemo")
    }

    /// 同一个地址换协议 / 换端口；两样都没变就返回 nil。
    private static func variant(_ u: URL, scheme: String?, port: Int?) -> URL? {
        guard var c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return nil }
        var changed = false
        if let scheme, (c.scheme ?? "").lowercased() != scheme.lowercased() {
            c.scheme = scheme
            changed = true
        }
        if let port, c.port != port {
            c.port = port
            changed = true
        }
        guard changed else { return nil }
        return c.url
    }

    /// 换成指定协议的同一个地址；已经是这个协议就返回 nil。
    private static func schemeVariant(_ u: URL, to scheme: String) -> URL? {
        variant(u, scheme: scheme, port: nil)
    }

    /// 同一个地址换另一种协议（http ↔ https）。换了之后要不要真去试由调用方决定。
    private static func otherScheme(_ u: URL) -> URL? {
        guard var c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return nil }
        switch c.scheme?.lowercased() {
        case "http": c.scheme = "https"
        case "https": c.scheme = "http"
        default: return nil
        }
        guard let out = c.url, out.absoluteString != u.absoluteString else { return nil }
        return out
    }

    /// 「直连不通」只认**连接层**失败 —— 这类才值得借用户节点换一条出口。
    ///
    /// · `status == 0`：连不上 / 握手超时 / 被 RST（fetch 里把 errSec 都归 0）
    /// · `200` 但 body 空：被中间设备吞成空包
    ///
    /// **403 / 404 / 509 / 5xx 一律不算**：那是源站按出口 IP 限流或在报错，
    /// 换节点只是换一个出口继续撞（而且会 forceHost 永久钉住），只会更黑。
    /// 真机证据：Penthouse Gold（31.43.191.125）直连出画面 → 清单刷新 403 →
    /// 被误判「直连不通」永久走节点 → 节点 403 → 断流 → 原地续播。
    private static func isConnectFailure(_ r: FetchResult) -> Bool {
        if r.status == 0 { return true }
        if r.status == 200, r.body.isEmpty { return true }
        return false
    }

    /// 是不是本机回环（中继自己的 127.0.0.1 服务）。
    /// 真机日志（1.10.43/94）：
    ///   08:32:58 上游不通 · 127.0.0.1 · http:请求超时。 / 节点:HTTP 404
    /// 这条就是「磁力片还没读到数据」被当成了「源站直连不通」，于是把 127.0.0.1
    /// 升格成「走你的节点」—— 节点上根本没有用户 iPad 里那个 127.0.0.1:49840，
    /// 必然 404。绕一圈除了多耗时间，还把「没人做种」这个真实原因盖掉了。
    private static func isLoopback(_ h: String) -> Bool {
        let x = h.lowercased()
        return x == "127.0.0.1" || x == "localhost" || x == "::1" || x == "[::1]"
    }

    private struct FetchResult {
        var status = 0
        var body = Data()
        var finalURL: URL
        var error: String?
        /// 上游响应头（小写键）。CDN 拦截时靠 cf-ray / server / cf-cache-status 分辨
        /// 「是这台边缘没这条路」还是「源站真 404」——只看字节数和状态码分不出来。
        var headers: [String: String] = [:]
    }

    /// 同步打一次上游。`r` 传 nil 表示按地址自己造请求（换协议重试时用）。
    private func fetch(_ u: URL, using r: URLRequest?) -> FetchResult {
        var req = r ?? URLRequest(url: u)
        if r == nil {
            req.timeoutInterval = 8
            req.cachePolicy = .reloadIgnoringLocalCacheData
            PlaylistRelay.decorate(&req)
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        }
        let sem = DispatchSemaphore(value: 0)
        var out = FetchResult(finalURL: u)
        let gate = hostAcquire(req.url ?? u)
        defer { hostRelease(gate) }
        sessionFor(req.url).dataTask(with: req) { data, resp, err in
            if let h = resp as? HTTPURLResponse {
                out.status = h.statusCode
                if let fu = h.url { out.finalURL = fu }
                for (k, v) in h.allHeaderFields {
                    let key = String(describing: k).lowercased()
                    if key == "cf-ray" || key == "server" || key == "cf-cache-status"
                        || key == "content-type" || key == "x-cache" {
                        out.headers[key] = String(describing: v)
                    }
                }
            }
            if let d = data { out.body = d }
            if let err { out.error = err.localizedDescription }
            sem.signal()
        }.resume()
        // 131：上限 9 秒 → 12 秒。原来 9 秒是硬顶，请求自己定的 8~10 秒根本没机会跑完，
        // 日志里就一律是「超时」。现在 3 秒/8 秒那套预算才真的按写的那样生效。
        _ = sem.wait(timeout: .now() + 12)
        if out.status == 0, out.error == nil { out.error = "超时" }
        // **142 兜底：片源 CDN 回 403 就说明 Referer 这张通行证不对了。**
        // 主站从 missav.ws 挪到 missav.live 之后，老的 .ws 就不再被认。
        // 这里不作当场重试（不改每个调用点的控制流），只把通行证换掉：
        // 下一次请求（App 本来就会再要清单/分片）自动换成另一个，日志里能看出换了哪一个。
        if out.status == 403, let h = u.host, AppConfig.isMissavCDN(h),
           AppConfig.switchMissavReferer() {
            Diag.shared.addThrottled("MissAV 片源 403 → Referer 换成 \(AppConfig.missavReferer)（下次请求用这张）",
                                     key: "mav.referer.switch", seconds: 60)
        }
        return out
    }

    /// Cloudflare 免费版官方支持的非标准 HTTP 端口里，实测只有 2082 能取到源站
    /// （8080 / 8880 / 2052 / 2086 / 2095 全是 521，CF 边缘取不到源站）。
    private static let cfAltPorts: [Int] = [2082]

    /// 换端口重试：同一个域名、同一条路径，只把端口换成 CF 支持的备用端口。
    ///
    /// 比换 IP 干净得多 —— 域名不变，Host / SNI / 证书全对，不会撞「证书不匹配」。
    /// 只在原地址走默认端口（80）时才试，免得在备用端口上再套一层。
    private func fetchViaAltPort(_ u: URL) -> (FetchResult, Int)? {
        guard (u.scheme ?? "").lowercased() == "http" else { return nil }
        let cur = u.port
        guard cur == nil || cur == 80 else { return nil }
        for p in Self.cfAltPorts {
            guard let alt = Self.variant(u, scheme: "http", port: p) else { continue }
            var req = URLRequest(url: alt)
            req.timeoutInterval = 6
            req.cachePolicy = .reloadIgnoringLocalCacheData
            PlaylistRelay.decorate(&req)
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            let r = fetch(alt, using: req)
            if (200..<400).contains(r.status), !r.body.isEmpty {
                return (r, p)
            }
        }
        return nil
    }

    /// CF Anycast 入口 IP 池。只用于「原地址怎么都打不通」的兜底。
    private static let cfEntryIPs = [
        "104.16.132.229", "104.17.2.5", "104.18.32.7",
        "172.64.80.1", "162.159.140.1", "188.114.96.6"
    ]

    /// 换 CF 入口 IP 重试：只取前 3 个、每个 3 秒，最多多花 9 秒，不让死源把起播拖死。
    /// 只对 http 源启用（https 换 IP 会证书不匹配，没意义）。
    private func fetchViaCFEntry(_ u: URL) -> FetchResult? {
        guard var c = URLComponents(url: u, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == "http",
              let origHost = c.host, !origHost.isEmpty else { return nil }
        for ip in Self.cfEntryIPs.prefix(3) {
            c.host = ip
            guard let alt = c.url else { continue }
            var req = URLRequest(url: alt)
            req.timeoutInterval = 3
            req.cachePolicy = .reloadIgnoringLocalCacheData
            // 关键：Host 头必须是原域名，CF 才知道要服务哪个站点
            req.setValue(origHost, forHTTPHeaderField: "Host")
            PlaylistRelay.decorate(&req)
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            let r = fetch(alt, using: req)
            if (200..<400).contains(r.status) && !r.body.isEmpty { return r }
        }
        return nil
    }

    /// gzip / deflate 兜底解码（部分源站不看 Accept-Encoding 直接压）
    /// 从清单原文里取 `#EXT-X-TARGETDURATION`，存进 `targetDur[id]`。
    /// 只用来定「这份清单能在缓存里待多久」，取不到就用默认 6 秒。
    private func computeTargetDur(_ text: String, id: String) {
        var v = 6.0
        if let r = text.range(of: "#EXT-X-TARGETDURATION:") {
            let tail = text[r.upperBound...]
            let num = tail.prefix { $0.isNumber || $0 == "." }
            if let d = Double(num), d > 0, d < 120 { v = d }
        }
        lock.lock(); targetDur[id] = v; lock.unlock()
    }

    private static func decodeText(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8), s.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#") {
            return s
        }
        return String(data: data, encoding: .utf8)
    }

    private func readRequest(_ fd: Int32) -> String? {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while data.count < 16384 {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
            if let s = String(data: data, encoding: .utf8), s.contains("\r\n\r\n") { return s }
        }
        return String(data: data, encoding: .utf8)
    }

    private func reply(_ fd: Int32, _ code: Int, _ type: String, _ body: Data) {
        var head = "HTTP/1.1 \(code) \(code == 200 ? "OK" : "ERR")\r\n"
        head += "Content-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        // 头和体分开写：一片 5MB 的分片以前要先拼成一个新 Data（等于多占一份内存），
        // 播 1080P 时分片 + 内存缓存 + 内核缓冲本来就吃内存，能少拷一次就少拷一次。
        sendAll(fd, Data(head.utf8))
        if !body.isEmpty { sendAll(fd, body) }
    }

    private func replyRedirect(_ fd: Int32, _ to: String) {
        let head = "HTTP/1.1 302 Found\r\nLocation: \(to)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        sendAll(fd, Data(head.utf8))
    }

    private func sendAll(_ fd: Int32, _ data: Data) {
        _ = Self.sendAllBytes(fd, data)
    }

    /// 返回 false = 对端已经关了（这条连接不用再写了）。
    fileprivate static func sendAllBytes(_ fd: Int32, _ data: Data) -> Bool {
        var ok = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 { ok = false; return }
                sent += n
            }
        }
        return ok
    }

    // MARK: - 改写

    private func rewrite(_ rawText: String, base: URL, id: String) -> String {
        let text = C115.normalize(rawText)
        var header: [String] = []
        var segs: [String] = []
        var durs: [String] = []
        /// 每一片前面有没有 `#EXT-X-DISCONTINUITY`（断点）。
        ///
        /// **这就是「YouTube 播一播就卡」的直接原因（2026-12-30）**：
        /// YouTube 直播每过一段插广告，广告开始/结束处源站会打一个断点标记，
        /// 告诉播放器「下面这段是另一条流，时间戳会跳，别当连续内容接着播」。
        /// 以前这行落进 `header`（只输出一次），等于**全程没有任何断点**，
        /// 于是播到广告口时时间戳突然往前跳几十秒，内核解不出来 →
        /// 画面定住、20 秒后被外层判断流重连 —— 用户看到的就是「播一播就卡」。
        /// 台湾/成人那批没有广告，所以只有 YouTube 区犯这个病。
        var discs: [Bool] = []
        var pendingDisc = false
        var pendingDur = ""
        var skipNext = false
        var droppedZero = 0
        var expectVariant = false
        var isMaster = false
        var targetLine: String?
        var versionLine: String?
        var sourceSeq: Int?
        /// 源清单用 `#EXT-X-BYTERANGE` 切片时**不代理分片**：
        /// 那种清单里一个地址对应多个字节区间，播放器靠 Range 头取其中一段。
        /// 代理整片取回来会把区间语义搞乱（画面错乱/花屏），这种源保持原有直连行为。
        var hasByteRange = false

        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw)
            if line.hasSuffix("\r") { line.removeLast() }
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }

            // 这几行最后统一重写（媒体序号必须由中继自己发，见类注释）
            if t.hasPrefix("#EXTM3U") { continue }
            if t.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                // 只在「按指纹区分不了片段」时才回头用它（见下面 useRaw 分支）
                sourceSeq = Int(t.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)
                    .trimmingCharacters(in: .whitespaces)) ?? sourceSeq
                continue
            }
            if t.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE:") { continue }
            // 断点标记必须**留在原地**（跟着它后面那一片），不能当普通头塞进 header：
            // 挪到开头就等于告诉播放器「整条流没有断点」，广告口一到就是时间戳跳变、画面定住。
            if t.hasPrefix("#EXT-X-DISCONTINUITY") { pendingDisc = true; continue }
            if t.hasPrefix("#EXT-X-ENDLIST") { continue }   // 直播流不能带 ENDLIST
            // 源站标成 VOD 时，播放器读完窗口就认定「播完了」，不会再回来刷新 ——
            // 表现是播一段（十几秒到一分钟）就黑、然后被外层换源。直播源头一律按滑动窗口处理。
            if t.hasPrefix("#EXT-X-PLAYLIST-TYPE") { continue }
            if t.hasPrefix("#EXT-X-ALLOW-CACHE") { continue }
            if t.hasPrefix("#EXT-X-TARGETDURATION:") { targetLine = t; continue }
            if t.hasPrefix("#EXT-X-VERSION:") { versionLine = t; continue }
            if t.hasPrefix("#EXTINF") {
                // 有些源站会吐出 `#EXTINF:0.00` 的零长片（实测三立 61.221.215.25:8800 那条）。
                // 播放器读到零长片会瞬间跳到下一片、紧接着重读清单，一秒重读十几次 ——
                // 源站直接被打成限流，整台就卡在第一片上。这种脏片必须在网关这层丢掉。
                let arg = t.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                let dur = Double(arg.trimmingCharacters(in: .whitespaces)) ?? 0
                if dur <= 0 {
                    skipNext = true
                    droppedZero += 1
                    continue
                }
                pendingDur = t
                continue
            }

            if t.hasPrefix("#EXT-X-STREAM-INF") {
                // 多码率主清单：下一行是子清单地址，子清单本身也可能写相对地址，
                // 不套中继的话子清单里的段地址又解不出来 —— 整台黑屏。
                isMaster = true
                expectVariant = true
                header.append(rewriteAttributes(line, base: base))
                continue
            }
            if t.hasPrefix("#") {
                if t.hasPrefix("#EXT-X-BYTERANGE") { hasByteRange = true }
                // KEY / MAP / BYTERANGE 这些属性里可能是相对地址，必须补全
                header.append(rewriteAttributes(line, base: base))
                continue
            }

            if skipNext { skipNext = false; continue }

            let abs = absolute(t, base: base) ?? line
            if expectVariant {
                expectVariant = false
                header.append(wrap(abs))
            } else {
                segs.append(abs)
                durs.append(pendingDur)
                discs.append(pendingDisc)
                pendingDisc = false
                pendingDur = ""
            }
        }

        // 主清单（多码率）或没有片段：原样拼回，不做滚动
        if droppedZero > 0 {
            Diag.shared.addThrottled("丢掉 \(droppedZero) 个零长脏片（否则会疯狂重读清单）",
                                     key: "zeroseg.\(id)", seconds: 30)
        }

        if isMaster || segs.isEmpty {
            var out = ["#EXTM3U"]
            if let v = versionLine { out.append(v) }
            if let t = targetLine { out.append(t) }
            out.append(contentsOf: header)
            return out.joined(separator: "\n") + "\n"
        }

        // 媒体清单：按源站媒体序号对齐累加成连续窗口。
        //
        // 为什么不用地址去重：台湾 4gtv 那批片段是 `/proxy/ts?url=...245017873.ts`，
        // 路径固定、片号在 query，还带 CDN 签名。按完整地址去重时，
        // 签名一变同一片就被当成新片，反复塞进窗口 → 播放器把「同一段画面」当连续片播，
        // 就是用户说的「反复播同一个画面」。序号是源站唯一稳定的坐标，用它才不会错。
        lock.lock()
        var st = rolling[id] ?? Rolling()
        lastPlaylistID = id

        // 源站重置过序号（换了会话/重新编码）→ 旧窗口整体作废，从头累积
        if let base = sourceSeq, let last = st.seqs.last, base < last - 200 {
            st = Rolling()
            Diag.shared.addThrottled("源站媒体序号重置（\(last) → \(base)），窗口重来 · \(id)",
                                     key: "seqreset.\(id)", seconds: 30)
        }

        var segMap = segURL[id] ?? [:]
        /// 这次清单比上次多出来的分片数。0 = 上游没出新片（可能已经停更）。
        var added = 0
        /// 这一批里第一个「已经在窗口里」的断点要顺延给下一片真新片，
        /// 否则断点跟着那片一起被丢掉，广告口还是会跳时间戳。
        var carriedDisc = false
        for (i, u) in segs.enumerated() {
            let isDisc = i < discs.count && discs[i]
            // 有源站序号就用它，没有就用本地递增的假序号（保证单调）
            let s: Int
            if let base = sourceSeq {
                s = base + i
            } else {
                s = (st.seqs.last ?? 0) + 1
            }
            if let last = st.seqs.last, s <= last {
                if isDisc { carriedDisc = true }
                continue
            }
            st.seqs.append(s)
            added += 1
            st.segs.append(u)
            st.durations.append(i < durs.count && !durs[i].isEmpty ? durs[i] : "#EXTINF:6,")
            st.discs.append(carriedDisc || isDisc)
            carriedDisc = false
            // 序号→上游地址要留得比窗口久：播放器卡一下要的那片往往刚被挤出窗口，
            // 那张正是要救的（救不到就跳片 → 音画失步）。
            segMap[s] = u
        }

        // 按「源站这次清单实际保留几片」裁窗口（2026-12-23 再修）。
        //
        // 上一版按固定 45 秒 / 最少 4 片裁，对 10 秒一片的源就是只留 4 片 = 40 秒。
        // 实测后果：播放器（hls-live-edge=2）落后 20 秒起播，只要卡顿/解码慢超过 20 秒，
        // 它正在播的那片就被窗口挤出去 → 内核报错重连 → 回到「当前窗口倒数第 2 片」，
        // 而那一片正是刚播过的内容 → 用户看到的「播十秒反复同一画面」。
        //
        // 现在两头都不写死：
        //   · 上界 = 源站清单片数（源站只留 5 片就别给 8 片，否则下发的是已被删的 404 死链）
        //   · 下界 3 片、最多 8 片（8 片×10 秒=80 秒缓冲，足够吸收卡顿，也不会把延迟拉大，
        //     起播位置由 live-edge 决定，跟窗口长度无关）
        // 上游这次真多出片了就记一笔：「清单停更 → 立刻判死」靠它（见 upstreamStaleSeconds）
        if added > 0 { st.lastAdvanceAt = Date() }

        let srcKept = max(segs.count, 1)
        // 2026-12-24 改成**按秒**定窗口，不再按片数。
        //
        // 用户这台真机日志里华视（yt_cts）播十几秒就断、20 秒内「整台重开」4 次。
        // 查源站：它 `TARGETDURATION:1`、每片 1 秒、这一轮只回 3 片。
        // 旧逻辑给 6 片窗口 = 只有 6 秒，而播放器要 30 秒预读（cache-secs）——
        // 它追着的片一转眼就被挤出窗口 → `expired from playlists` → 跳片 → 音画错位。
        //
        // 现在窗口 = 38 秒（播放器 30 秒预读 + 一次重连回退的余量），
        // 片长 1 秒就是 38 片、5 秒就是 8 片、10 秒就是 4 片。
        // 源站删掉的老片由本机分片缓存（segKeepSec 90 秒）继续供，不会变成 404。
        let avgSeg = st.durations.isEmpty
            ? 6.0
            : st.durations.map { durOf($0) }.reduce(0, +) / Double(st.durations.count)
        // 2026-12-24 二次修：38 秒窗口比播放器预读还短。
        // 播放器 cache-secs=30、hls-live-edge=2（起播点在窗口末尾往回 2 片），
        // 10 秒一片的源只给 4 片窗口 = 40 秒 —— 扣掉 live-edge 的 20 秒，留给预读只剩 18 秒，
        // 播到第 3 片就欠载 → 所有区（台湾/成人/欧美 10 秒片、YouTube 1 秒片）都「播一播卡一下」。
        // 现在窗口 = 90 秒（30 秒预读 + 20 秒起播滞后 + 40 秒余量），
        // 10 秒片 = 9 片、5 秒片 = 18 片、1 秒片 = 90 片，都够播放器整段预读。
        var windowCap = Int((90.0 / max(avgSeg, 0.5)).rounded(.up))
        windowCap = min(max(windowCap, 6), Self.segKeepMaxCount)
        var total = st.durations.reduce(0.0) { $0 + durOf($1) }
        while st.segs.count > windowCap, st.segs.count > 2 {
            total -= durOf(st.durations[0])
            st.segs.removeFirst(1)
            st.seqs.removeFirst(1)
            st.durations.removeFirst(1)
            if !st.discs.isEmpty { st.discs.removeFirst(1) }
            st.mediaSeq += 1
        }
        // 序号单调递增，留够回退用的
        if segMap.count > Self.segKeepMaxCount, let maxSeq = segMap.keys.max() {
            for k in segMap.keys where k <= maxSeq - Self.segKeepMaxCount { segMap.removeValue(forKey: k) }
        }
        segURL[id] = segMap
        let snap = st
        rolling[id] = st
        lock.unlock()

        if snap.segs.isEmpty {
            // 一个片都没收到（源站空清单）：回原样，别给播放器一个空清单
            var out = ["#EXTM3U", versionLine ?? "#EXT-X-VERSION:3",
                       targetLine ?? "#EXT-X-TARGETDURATION:6"]
            out.append(contentsOf: header)
            return out.joined(separator: "\n") + "\n"
        }

        var out = ["#EXTM3U"]
        out.append(versionLine ?? "#EXT-X-VERSION:3")
        out.append(targetLine ?? "#EXT-X-TARGETDURATION:6")
        out.append("#EXT-X-MEDIA-SEQUENCE:\(snap.mediaSeq)")
        out.append(contentsOf: header)
        for (i, u) in snap.segs.enumerated() {
            if i < snap.discs.count, snap.discs[i] { out.append("#EXT-X-DISCONTINUITY") }
            out.append(snap.durations[i])
            if hasByteRange {
                // 字节区间切片：保持直连，别动它的语义
                out.append(u)
            } else {
                // 分片也走本机中继（见 segURL 注释）：内核从 loopback 读，不会因为
                // 一次 5.4MB 的片拉慢了就跳过整片、把音轨 PTS 拉出 5 秒错位。
                out.append("http://127.0.0.1:\(port)/sg/\(id)/\(snap.seqs[i])")
            }
        }
        // 窗口刚建立就把播放器要起播的那两片抢下来：hls-live-edge=2，它从倒数第 2 片开始。
        // 提前备好，起播就不用再等一次「现拉一片」（跨境 1~2 秒）。这是「秒切」的第二步。
        if let last = snap.seqs.last { prefetchNext(id: id, after: last - 2) }

        return out.joined(separator: "\n") + "\n"
    }

    /// `#EXT-X-KEY:...,URI="seg.key"` / `#EXT-X-MAP:URI="init.mp4"` 这些属性里的地址也要补全
    private func rewriteAttributes(_ line: String, base: URL) -> String {
        guard line.contains("URI=\"") else { return line }
        var out = ""
        var rest = Substring(line)
        while let r = rest.range(of: "URI=\"") {
            out += rest[..<r.upperBound]
            let after = rest[r.upperBound...]
            guard let end = after.firstIndex(of: "\"") else {
                out += after
                return out
            }
            let uri = String(after[..<end])
            out += absolute(uri, base: base) ?? uri
            out += "\""
            rest = after[after.index(after: end)...]
        }
        out += rest
        return out
    }

    private func absolute(_ s: String, base: URL) -> String? {
        if s.hasPrefix("http://") || s.hasPrefix("https://") { return s }
        if s.hasPrefix("#") || s.hasPrefix("data:") { return nil }
        if let u = URL(string: s, relativeTo: base)?.absoluteURL.absoluteString { return u }
        // 分片名里带中文（如 `辽宁都市-1674.ts`）：老解析器遇到未编码字符直接返回 nil，
        // 兜底成「原样相对地址」→ 播放器拿去请求就是 400，整台黑屏。
        // 这里按 URL 规则手工编码再解析一次；已经是 %XX 的不再二次编码。
        let enc = percentEncodeLoose(s)
        if let u = URL(string: enc, relativeTo: base)?.absoluteURL.absoluteString { return u }
        return nil
    }

    /// 只给「含未编码非法字符」的串补编码；已编码的 %XX 原样保留（避免 %25 双重编码）。
    private func percentEncodeLoose(_ s: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.insert(charactersIn: "?&=:+")   // query 分隔符别编码坏
        if s.range(of: "%[0-9A-Fa-f]{2}", options: .regularExpression) != nil {
            // 已经含 %XX：只把剩下的非 ASCII / 空格单独编码
            var out = ""
            for ch in s {
                if let a = ch.unicodeScalars.first, a.isASCII {
                    out.append(ch)
                } else {
                    out += String(ch).addingPercentEncoding(withAllowedCharacters: allowed) ?? String(ch)
                }
            }
            return out.replacingOccurrences(of: " ", with: "%20")
        }
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// 从 `#EXTINF:5.0, desc` 里取出秒数
    private func durOf(_ extinf: String) -> Double {
        guard let c = extinf.firstIndex(of: ":") else { return 6 }
        let after = extinf[extinf.index(after: c)...]
        let num = after.split(separator: ",").first ?? ""
        return Double(num.trimmingCharacters(in: .whitespaces)) ?? 6
    }
}

// MARK: - 裸流续接的对缝器

/// kstv 那批裸流的「续接对缝器」—— 治「每 6~7 秒画面往回跳一下 / 音画错位」。
///
/// ## 根因（实测，不是猜）
/// `47169` 连两次 curl：第二段起点 video PTS **比第一段末尾早 8.000 秒**（63700.120 vs 63708.120）。
/// 也就是说服务端每次新连接都从 **DVR 缓冲**给起 —— 续接不是「跳到未来」，是**往回倒 8 秒**。
/// 内核拿到回退的时间戳，于是 `Invalid audio PTS` / `Audio/Video desynchronisation` / 花屏，
/// 用户看到的就是画面反复、声音对不上。
///
/// ## 做法
/// 续接后先不往内核送，逐 188 字节包扫，丢弃回退段，直到落在
/// 「PTS ≥ 上一段末尾」且是关键帧（H.264 IDR / HEVC IRAP，最好带 SPS/PPS）的 PES，
/// 从那一个包开始接上。**不伪造时间戳**：追上直播点之后 PTS 天然连续。
///
/// ## 真解码器验证（ffmpeg -f null -，同一对流）
/// | 处理 | 结果 |
/// |---|---|
/// | k1 + k2 直拼 | `timestamp discontinuity (stream id=256): -8040000` |
/// | 对缝后 | 零 discontinuity |
///
/// 代价：每次续接要多下约 3.7MB（8 秒内容）丢掉的回退段；上限 24MB，超了就退化成直拼。
final class TsStitcher {
    private var carry = Data()
    /// 只用于解析的滑动窗口（原样转发的字节不受影响，见 passthrough）
    private var window = Data()
    /// 已经送给内核的最后一个 video PTS（90kHz）
    private var lastPTS: UInt64?
    /// 已经送给内核的最后一个 audio PTS
    private var lastAudioPTS: UInt64?
    private var videoPID: UInt16?
    private var dropped = 0
    /// 丢弃上限。**2026-12-25 实测重定**：不同面板的回退量差得很远 ——
    /// kstv 是 8 秒（≈3.7MB），台湾成人面板 `15.204.105.50` 是 **21.75 秒 ≈ 18MB**（6.5Mbps 的台）。
    /// 原来 12MB 在台湾这批上必然撞上限 → 退化成直拼 → PTS 倒退 21 秒 → 内核冻住 20 秒被判断流。
    ///
    /// 追平代价实测：重连后 **1.98 秒**就追上（那 2 秒里突发收了 13.5MB，≈54Mbps 的面板灌速）。
    /// 也就是说这段不是一个持续的带宽负担，而是一次 2 秒的突发，内核那几秒的缓冲能吃掉，
    /// 用户不黑屏、不跳段。给 32MB 留足余量（18MB 回退 + 追平期间的新内容）。
    private let dropLimit = 32 << 20
    /// 找不到关键帧时的兜底：丢到 16MB 就接受「任意 PES 起点」
    /// （21 秒回退段里正常有 20+ 个 IDR，走不到这一步；留着是防那台面板 GOP 拉到很长）
    private let keylessLimit = 16 << 20

    private(set) var seamFound = false
    private(set) var gaveUp = false
    private(set) var gaveUpReason = ""
    /// 对上缝时是不是从关键帧起的（false = 兜底按时间轴硬接）
    private(set) var seamAtKeyframe = false
    private(set) var seamPTS = "—"
    var droppedKB: Int { dropped >> 10 }

    private struct Hdr {
        var pid: UInt16
        var pusi: Bool
        var pts: UInt64?
        var key: Bool
        var isVideo: Bool
        var isAudio: Bool
    }

    func beginSeek() {
        seamFound = false
        gaveUp = false
        dropped = 0
        carry.removeAll(keepingCapacity: true)
        // 手上没有视频 PTS 基准时不能寻缝：起播那一段如果全是非 PES 头
        // （极少见，但别拿 0 当基准去比对），直接接上，别把整段当回退丢掉。
        if lastPTS == nil {
            seamFound = true
            gaveUp = true
            gaveUpReason = "没有可对齐的基准"
        }
    }

    /// 正常转发这一段（字节原样给内核，另外用一个滑动窗口记 PTS / 找包边界）。
    ///
    /// **窗口是必须的**：`read()` 回来的块大小是任意值（socket 缓冲，常见 16KB），
    /// 16KB ÷ 188 = 87.15 包 —— 每块末尾那 28 字节是半个包。直接按 188 切块，
    /// 从第二块起整个解析就偏移 28 字节，读出来的 PTS 全是垃圾，
    /// 续接时拿这个错基准去比对，等于白对（分块验证里那个 -4.0 秒回退就是这么来的）。
    func passthrough(_ chunk: Data) {
        window.append(chunk)
        let skip = Self.syncOffset(window)
        if skip > 0 { window = window.dropFirst(skip) }
        let n = window.count / 188
        guard n > 0 else { return }
        // **146：不再逐包全量扫。**
        // 188 字节一循环，在高码率裸流上是纯烧 CPU：台湾成人那台面板续接时
        // 实测 2 秒突发收 13.5MB（≈7.2 万个 TS 包），每个包都做一次 append+切片+解析，
        // 那块 CPU 直接顶满、画面推不动 —— 用户看到的就是「播一播就卡住」。
        // 这里其实只要「最后送出去的 PTS」一个值，扫尾部 64 个包就够了
        // （64×188≈12KB，6.5Mbps 的台约 15 毫秒，对缝精度绰绰有余）。
        // 唯一例外是第一个块：还得靠全扫认出哪个 PID 是视频轨。
        let scanFrom = videoPID == nil ? 0 : max(0, n - 64)
        for i in scanFrom..<n {
            guard let h = parse(window, i * 188), let pts = h.pts else { continue }
            if h.isVideo {
                if videoPID == nil { videoPID = h.pid }
                if h.pid == videoPID { lastPTS = pts }
            } else if h.isAudio {
                lastAudioPTS = pts
            }
        }
        let tail = window.count % 188
        window = tail > 0 ? window.suffix(tail) : Data()
    }

    /// 找到第一个「连续两包都对上同步字节」的位置；已经是包边界就返回 0。
    private static func syncOffset(_ d: Data) -> Int {
        guard d.count >= 376 else { return 0 }
        if d[d.startIndex] == 0x47 { return 0 }
        var off = 1
        while off + 376 < d.count {
            if d[d.startIndex + off] == 0x47, d[d.startIndex + off + 188] == 0x47 { return off }
            off += 1
        }
        return 0
    }

    /// 寻缝：返回要交给内核的字节（可能为空 = 这一块全丢掉）
    func seek(_ chunk: Data) -> Data {
        if seamFound { passthrough(chunk); return chunk }
        carry.append(chunk)
        let skip = Self.syncOffset(carry)
        if skip > 0 { carry = carry.dropFirst(skip) }
        let n = carry.count / 188
        guard n > 0 else { return Data() }

        var seamPkt = -1
        /// 音频有没有追上。切点必须落在「音频也已经过了上一段末尾」之后，
        /// 否则内核会看到音频 PTS 回退（直拼实测 -16.9 秒那种），音画从此错位。
        var audioCaught = (lastAudioPTS == nil)
        var i = 0
        while i < n {
            let base = i * 188
            guard carry[carry.startIndex + base] == 0x47 else { dropped += 1; i += 1; continue }
            if let h = parse(carry, base) {
                if h.isAudio, let a = h.pts, !audioCaught {
                    if let lastA = lastAudioPTS, a < lastA {
                        dropped += 188
                        i += 1
                        continue
                    }
                    audioCaught = true
                }
                if h.isVideo, h.pusi, let pts = h.pts {
                    if videoPID == nil { videoPID = h.pid }
                    if h.pid == videoPID, pts >= (lastPTS ?? 0), audioCaught {
                        if h.key {
                            seamPkt = i
                            seamPTS = String(format: "%.2fs", Double(pts) / 90000)
                            lastPTS = pts
                            seamAtKeyframe = true
                            break
                        }
                        if dropped >= keylessLimit {
                            seamPkt = i
                            seamPTS = String(format: "%.2fs（非关键帧）", Double(pts) / 90000)
                            lastPTS = pts
                            seamAtKeyframe = false
                            break
                        }
                    }
                }
            }
            dropped += 188
            i += 1
        }

        if seamPkt < 0 {
            // **只留不足一个包的尾巴**：整块清掉会让后续所有包错位 188 的余数，
            // 那是整条流直接废掉（内核报不出画面）。这里必须保住尾部残包。
            let tail = carry.count % 188
            if tail > 0 {
                carry = carry.suffix(tail)
            } else {
                carry.removeAll(keepingCapacity: true)
            }
            if dropped >= dropLimit {
                // 丢太多（服务端给的历史太长 / 一直找不到关键帧）：放弃对缝，直接接上
                seamFound = true
                gaveUp = true
                gaveUpReason = "回退段超过 \(dropLimit >> 20)MB 没追上"
            }
            return Data()
        }
        let out = carry.subdata(in: (carry.startIndex + seamPkt * 188)..<carry.endIndex)
        carry.removeAll(keepingCapacity: true)
        seamFound = true
        return out
    }

    /// 解析一个 188 字节包的头（只有 pusi 包才带 PES 头）
    private func parse(_ d: Data, _ base: Int) -> Hdr? {
        let s = d.startIndex + base
        guard s + 188 <= d.endIndex, d[s] == 0x47 else { return nil }
        let b1 = d[s + 1]
        let pid = (UInt16(b1 & 0x1f) << 8) | UInt16(d[s + 2])
        let pusi = (b1 & 0x40) != 0
        let afc = (d[s + 3] >> 4) & 3
        guard afc == 1 || afc == 3 else {
            return Hdr(pid: pid, pusi: pusi, pts: nil, key: false, isVideo: false, isAudio: false)
        }
        var off = 4
        if afc == 3 { off = 5 + Int(d[s + 4]) }
        guard pusi, off + 14 <= 188 else {
            return Hdr(pid: pid, pusi: pusi, pts: nil, key: false, isVideo: false, isAudio: false)
        }
        let p = s + off
        guard d[p] == 0, d[p + 1] == 0, d[p + 2] == 1 else {
            return Hdr(pid: pid, pusi: pusi, pts: nil, key: false, isVideo: false, isAudio: false)
        }
        let sid = d[p + 3]
        let isVideo = sid >= 0xE0 && sid <= 0xEF
        let isAudio = sid >= 0xC0 && sid <= 0xDF
        let fl = (d[p + 7] >> 6) & 3
        var pts: UInt64?
        var hdrLen = 9
        if fl == 2 || fl == 3 {
            let q = p + 9
            guard q + 5 <= s + 188 else {
                return Hdr(pid: pid, pusi: pusi, pts: nil, key: false, isVideo: isVideo, isAudio: isAudio)
            }
            let a = (UInt64(d[q] & 0x0E) >> 1) << 30
            let b = UInt64(d[q + 1]) << 22
            let c = (UInt64(d[q + 2] & 0xFE) >> 1) << 15
            let e = UInt64(d[q + 3]) << 7
            let f = (UInt64(d[q + 4] & 0xFE) >> 1)
            pts = a | b | c | e | f
            hdrLen = (fl == 2) ? 14 : 19
        }
        // 关键帧：H.264 的 IDR(5) / HEVC 的 IRAP(16~21)
        var key = false
        var q = p + hdrLen
        let end = s + 188
        while q + 4 <= end {
            if d[q] == 0, d[q + 1] == 0, d[q + 2] == 1 {
                let nal = d[q + 3]
                if (nal & 0x1f) == 5 { key = true; break }
                let hv = (nal >> 1) & 0x3f
                if hv >= 16, hv <= 21 { key = true; break }
                q += 3
            } else {
                q += 1
            }
        }
        return Hdr(pid: pid, pusi: pusi, pts: pts, key: key, isVideo: isVideo, isAudio: isAudio)
    }
}
