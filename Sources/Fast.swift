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

    private let d = UserDefaults.standard
    private let kOK = "fast.ok.v1"
    private let kBad = "fast.bad.v1"

    private let okTTL: Double = 20 * 60
    private let badTTL: Double = 25 * 60
    /// 花屏的源恢复得比死源快（家宽抖动），别让它被封太久
    private let badQTTL: Double = 8 * 60

    private var ok: [String: Ok] = [:]
    private var bad: [String: Bad] = [:]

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
    }

    private func save() {
        if let data = try? JSONEncoder().encode(ok) { d.set(data, forKey: kOK) }
        if let data = try? JSONEncoder().encode(bad) { d.set(data, forKey: kBad) }
    }

    /// 过期就丢，别把旧 key 的地址当命根子
    private func prune() {
        let now = Date().timeIntervalSince1970
        let before = ok.count + bad.count
        ok = ok.filter { now - $0.value.at < okTTL }
        bad = bad.filter {
            guard !Net.isDynamic($0.key) else { return false }
            let ttl = ($0.value.kind == "quality") ? badQTTL : badTTL
            return now - $0.value.at < ttl
        }
        if ok.count + bad.count != before { save() }
    }

    // MARK: 能播

    /// 本机验证过、还没过期的地址（台 → 地址）
    func verified(_ channelId: String) -> String? {
        prune()
        guard let e = ok[channelId] else { return nil }
        return e.url
    }

    /// 真出画面了才记：同时把它从「不通」里清掉（源恢复很常见）
    func remember(_ channelId: String, _ url: String) {
        prune()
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
        prune()
        return bad[url] != nil
    }

    /// 画质坏（能出画面但花屏）：和「连不上」分开记，TTL 短一半，
    /// 起播排序时把这类排到同台最后 —— 用户宁可卡一点，也不要满屏绿块。
    func isBadQuality(_ url: String) -> Bool {
        prune()
        return bad[url]?.kind == "quality"
    }

    func markBad(_ channelId: String, _ url: String, kind: String = "dead") {
        // 同上：动态入口不进黑名单，否则整台被封（成人区每台只有一个入口）
        if Net.isDynamic(url) { return }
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
        save()
    }
}
