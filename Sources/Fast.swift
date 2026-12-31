import Foundation

/// 「这台用哪条源能播」的记忆，落盘保存，冷启动也带着。
///
/// 为什么必须落盘：这批源的 key 会轮换，源站也会时段性断流。上一次在本机验证过能播的那条，
/// 重开 App、从收藏进、左右换台时都该直接用，不该再从头一条条试（安卓那版就是这么做的）。
///
/// 两个方向分开记：
/// · 能播：台 → 地址，20 分钟有效（key 换得比这快，过期就重新解析）
/// · 不通：地址 → (时间, 台)，25 分钟有效（出画面立刻清掉，别做成永久黑名单）
@MainActor
final class Fast {

    static let shared = Fast()

    private struct Ok: Codable {
        var url: String
        var at: Double
    }

    private struct Bad: Codable {
        var at: Double
        var ch: String
        /// dead = 连不上 / 没数据；quality = 能出画面但一直花
        var kind: String?
    }

    /// 薄清单：HLS 列表里只剩 3 段这种。
    /// 为什么单独记：实测 CCTV-1 那条源清单只有 301 字节（3 片），播 10 秒就全部过期，
    /// 内核跳过旧片后音视频时间戳从 9.98 直接跳到 19.99 → `Reset playback due to audio timestamp reset`
    /// → 画面一顿、声音对不上。这不是解码参数的事，是这条源本身给不出连续的直播窗口。
    private struct Thin: Codable {
        var at: Double
        var seg: Int
    }

    /// 这条源上次量到的下载速度（KB/s）。
    /// 挑「最优源」不能只看连不连得上 —— 连得上但只有 300KB/s 的 1080p 源，
    /// 播起来就是缓冲、卡住、倒回同一段。速度记住，换源时直接按它排。
    private struct Speed: Codable {
        var at: Double
        var kbps: Double
    }

    private let d = UserDefaults.standard
    private let kOK = "fast.ok.v1"
    private let kBad = "fast.bad.v1"
    private let kThin = "fast.thin.v1"
    private let kSpeed = "fast.speed.v1"

    private let okTTL: Double = 20 * 60
    private let badTTL: Double = 25 * 60
    /// 花屏的源恢复得比死源快（家宽抖动），别让它被封太久
    private let badQTTL: Double = 8 * 60
    /// 薄清单是源站推流窗口短，短时间不会变厚；但换 key 会换源，20 分钟重测一次
    private let thinTTL: Double = 20 * 60
    /// 速度随时段变（晚高峰掉一半），15 分钟重测一次
    private let speedTTL: Double = 15 * 60

    private var ok: [String: Ok] = [:]
    private var bad: [String: Bad] = [:]
    private var thin: [String: Thin] = [:]
    private var speed: [String: Speed] = [:]

    private init() {
        load()
        prune()
    }

    // MARK: 存取

    private func load() {
        if let data = d.data(forKey: kOK),
           let m = try? JSONDecoder().decode([String: Ok].self, from: data) {
            ok = m
        }
        if let data = d.data(forKey: kBad),
           let m = try? JSONDecoder().decode([String: Bad].self, from: data) {
            bad = m
        }
        if let data = d.data(forKey: kThin),
           let m = try? JSONDecoder().decode([String: Thin].self, from: data) {
            thin = m
        }
        if let data = d.data(forKey: kSpeed),
           let m = try? JSONDecoder().decode([String: Speed].self, from: data) {
            speed = m
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(ok) { d.set(data, forKey: kOK) }
        if let data = try? JSONEncoder().encode(bad) { d.set(data, forKey: kBad) }
        if let data = try? JSONEncoder().encode(thin) { d.set(data, forKey: kThin) }
        if let data = try? JSONEncoder().encode(speed) { d.set(data, forKey: kSpeed) }
    }

    /// 过期就丢，别把旧 key 的地址当命根子
    private func prune() {
        let now = Date().timeIntervalSince1970
        let before = ok.count + bad.count + thin.count + speed.count
        ok = ok.filter { now - $0.value.at < okTTL }
        thin = thin.filter { now - $0.value.at < thinTTL }
        speed = speed.filter { now - $0.value.at < speedTTL }
        bad = bad.filter {
            guard !Net.isDynamic($0.key) else { return false }
            // "probe" = 只被「端口快探」判过，不是内核真报错：8 分钟就放它再来，
            // 不能让它顶替真死源的 25 分钟
            let ttl: Double
            switch $0.value.kind {
            case "quality": ttl = badQTTL
            case "probe": ttl = 8 * 60
            default: ttl = badTTL
            }
            return now - $0.value.at < ttl
        }
        if ok.count + bad.count + thin.count + speed.count != before { save() }
    }

    // MARK: 能播

    /// 本机验证过、还没过期的地址（台 → 地址）
    func verified(_ channelId: String) -> String? {
        prune()
        guard let e = ok[channelId] else { return nil }
        // 旧版本把「YouTube 解析接口地址」也记成了能播（中继把非清单响应当 302 回了原地址，
        // 内核跟着拉到一坨 JSON，界面上还闪过一帧）。那种记录留着 = 每次点开先起播一条
        // 播十秒必断的地址，然后把整台的重播机会浪费掉：论坛日志里「2 条候选、起播
        // …records?filter=key=…&s=3、10 秒后断流」就是它。看见就地清掉。
        if GwResolver.isGatewayEndpoint(e.url) {
            ok[channelId] = nil
            save()
            return nil
        }
        return e.url
    }

    /// 真出画面了才记：同时把它从「不通」里清掉（源恢复很常见）
    func remember(_ channelId: String, _ url: String) {
        prune()
        // 解析接口不是媒体地址，记下来只会让下一轮起播先撞它，纯负收益。
        guard !GwResolver.isGatewayEndpoint(url) else { return }
        ok[channelId] = Ok(url: url, at: Date().timeIntervalSince1970)
        bad[url] = nil
        save()
    }

    func forget(_ channelId: String) {
        guard ok[channelId] != nil else { return }
        ok[channelId] = nil
        save()
    }

    // MARK: 不通

    func isBad(_ url: String) -> Bool {
        // 网关动态入口永远不算死：它每次 302 到当前有效 key，上一次没接上不代表这台没了
        if Net.isDynamic(url) { return false }
        // **115 云盘永远不算死（1.10.129 / 181）**
        //
        // 真机 00:00 这份日志抓到的死循环：
        // ```
        // 23:38  115 4K 那部「源一直回空数据」→ 断流 → markBad
        // 00:01  新启动 · 源记忆：不通 2 条
        // 00:01  115 云盘片源待播 · bdu379b2 · 1 条候选
        // 00:01  清单里真没有源（这台本来就没配），不空转   ← 明明有源
        // ```
        // 115 的地址是**带 Cookie 现取**的（`C115.playURLs` 每次问 files/video），
        // 它这会儿不通的原因九成是转码没完 / 一次网络抖动 / 115 侧限频，
        // 跟「这条源永久死了」不是一回事。把它写进 25 分钟黑名单，
        // 用户看到的就是「点开直接说这台没配源」，而且越点越黑（每次失败再加 25 分钟）。
        // 和探活那条 115 豁免是同一个理由：这条链路该验的是「带 Cookie 能不能取到档位」。
        if C115.isCloudHost(url) { return false }
        prune()
        return bad[url] != nil
    }

    /// 画质坏（能出画面但花屏）：和「连不上」分开记，TTL 短一半，
    /// 起播排序时把这类排到同台最后 —— 用户宁可卡一点，也不要满屏绿块。
    func isBadQuality(_ url: String) -> Bool {
        prune()
        return bad[url]?.kind == "quality"
    }

    /// 清单太薄（段数 < 4）：播十秒就过期，必卡。排序时往后放，有别的源就不选它。
    func isThin(_ url: String) -> Bool {
        prune()
        return thin[url] != nil
    }

    func markThin(_ url: String, segments: Int) {
        prune()
        thin[url] = Thin(at: Date().timeIntervalSince1970, seg: segments)
        save()
    }

    func rememberSpeed(_ url: String, kbps: Double) {
        guard kbps > 0, kbps < 200_000 else { return }
        speed[url] = Speed(at: Date().timeIntervalSince1970, kbps: kbps)
        save()
    }

    /// 上次量到的速度；没量过返回 nil
    func speedOf(_ url: String) -> Double? {
        prune()
        return speed[url]?.kbps
    }

    func clearThin(_ url: String) {
        guard thin[url] != nil else { return }
        thin[url] = nil
        save()
    }

    func markBad(_ channelId: String, _ url: String, kind: String = "dead") {        // 同上：动态入口不进黑名单，否则整台被封（成人区每台只有一个入口）
        if Net.isDynamic(url) { return }
        // 115 云盘不记死：地址每次现取（转码中/限频/抖一下都算「这会儿不给」，
        // 不是「这条源没了」）。见 isBad 里那段真机日志。
        if C115.isCloudHost(url) { return }
        prune()
        bad[url] = Bad(at: Date().timeIntervalSince1970, ch: channelId, kind: kind)
        if ok[channelId]?.url == url { ok[channelId] = nil }
        save()
    }

    func clearBad(_ url: String) {
        guard bad[url] != nil else { return }
        bad[url] = nil
        save()
    }

    /// 「过一会儿再点一次」用：把这一台所有判死标记清掉，不然重试还是撞黑名单
    func clearBads(for channelId: String) {
        let hit = bad.filter { $0.value.ch == channelId }.map { $0.key }
        guard !hit.isEmpty else { return }
        for u in hit { bad[u] = nil }
        save()
    }

    var counts: (ok: Int, bad: Int) {
        prune()
        return (ok.count, bad.count)
    }

    func wipe() {
        ok.removeAll()
        bad.removeAll()
        thin.removeAll()
        speed.removeAll()
        save()
    }
}
