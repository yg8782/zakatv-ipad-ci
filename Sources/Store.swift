import SwiftUI
import Foundation

/// 探活结果标记（给首帧等待用：探到死就立刻换，不必等满超时）
final class ProbeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var dead = false
    func trip() {
        lock.lock()
        dead = true
        lock.unlock()
    }
    var tripped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return dead
    }
}

/// 播放逻辑：
/// 进区预热探活 → 点开直接用本机验证过能播的那条 → 不行自动跳下一条（不让你盯黑屏等）。
@MainActor
final class LiveStore: ObservableObject {

    @Published var playlist: PlaylistDTO
    @Published var groupId: String
    @Published var current: ChannelDTO?
    @Published var status: String = "选一个台开始"
    @Published var favorites: Set<String>
    @Published var search: String = ""
    @Published var adultUnlocked = false

    let engine = MPVEngine()

    private var playGen = 0
    private var playTask: Task<Void, Never>?
    private var heatTask: Task<Void, Never>?
    private var retryRound = 0
    private var refreshing = false

    init() {
        let builtin = SourceRepo.builtin()
        let cached = SourceRepo.remoteCached(builtinVersion: builtin.version)
        playlist = cached ?? builtin
        groupId = Prefs.lastGroup
        favorites = Prefs.favorites
        let f = Fast.shared.counts
        Diag.shared.add("清单 v\(playlist.version) · \(playlist.groups.count) 个分组 · \(channels.count) 个台")
        Diag.shared.add("源记忆：能播 \(f.ok) 台 / 不通 \(f.bad) 条")

        Task { @MainActor in
            AppConfig.refresh()
            Prefs.remoteChecked = Date()
            if let remote = await SourceRepo.fetchRemote(), remote.version > self.playlist.version {
                self.playlist = remote
                Diag.shared.add("线上清单已切到 v\(remote.version) · \(remote.groups.count) 组 / \(remote.groups.reduce(0) { $0 + $1.channels.count }) 台")
            }
            if let g = self.playlist.groups.first(where: { $0.id == self.groupId }) {
                self.preheat(g)
            }
        }
    }

    // MARK: 分组

    var groups: [GroupDTO] { playlist.groups }
    var channels: [ChannelDTO] { groups.flatMap { $0.channels } }
    var currentGroup: GroupDTO? { groups.first { $0.id == groupId } }

    var visibleChannels: [ChannelDTO] {
        var base: [ChannelDTO]
        if groupId == "__fav" {
            base = channels.filter { favorites.contains($0.id) }
        } else {
            base = currentGroup?.channels ?? []
        }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            base = base.filter { $0.name.localizedCaseInsensitiveContains(q) }
        }
        return base
    }

    func selectGroup(_ id: String) {
        groupId = id
        Prefs.lastGroup = id
        if let g = groups.first(where: { $0.id == id }) { preheat(g) }
    }

    // MARK: 预热：进区先把这批台「此刻哪条线路真能出数据」探一遍

    func preheat(_ g: GroupDTO) {
        heatTask?.cancel()
        let chans = g.channels
        guard !chans.isEmpty else { return }
        // 裸流区（辽宁那批）用端口快探，0.6 秒一条、不打源站，整区开 4 路也快；
        // 普通流还是 2 路（并发再高会把源站自己的 CDN 打挂，安卓那版踩过）
        let workers = chans.allSatisfy { ch in ch.sources.contains { Net.isRaw($0.url ?? "") } } ? 4 : 2
        heatTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var hits = 0
            await withTaskGroup(of: Int.self) { grp in
                for start in 0..<min(workers, chans.count) {
                    grp.addTask {
                        var got = 0
                        var i = start
                        while i < chans.count {
                            if Task.isCancelled { return got }
                            if await self.heatOne(chans[i]) { got += 1 }
                            // 正在播的时候让出带宽：探活放慢，别跟播放抢
                            let busy = await self.current
                            if busy != nil {
                                try? await Task.sleep(nanoseconds: 800_000_000)
                            }
                            i += workers
                        }
                        return got
                    }
                }
                for await got in grp { hits += got }
            }
            if !Task.isCancelled {
                Diag.shared.add("已提前预热本区 \(chans.count) 台 · 命中 \(hits) 台")
            }
        }
    }

    /// 探一台：先看本机记过没，再按候选顺序最多试几条（裸流的端口快探很便宜，多试几条）
    private func heatOne(_ ch: ChannelDTO) async -> Bool {
        guard Fast.shared.verified(ch.id) == nil else { return true }
        let list = await candidates(ch)
        let cap = list.contains { Net.isRaw($0) } ? 4 : 3
        var n = 0
        for u in list {
            if n >= cap { break }
            n += 1
            if Fast.shared.isBad(u) { continue }
            switch await Net.judge(u) {
            case .alive:
                Fast.shared.remember(ch.id, u)
                Diag.shared.add("预热命中 \(ch.name) · \(u)")
                return true
            case .dead:
                Fast.shared.markBad(ch.id, u)
            case .unknown:
                // 只是慢：不拉黑、不记死，留给起播时真刀真枪试
                break
            }
            if Task.isCancelled { return false }
        }
        return false
    }

    // MARK: 收藏

    func toggleFav(_ ch: ChannelDTO) {
        if favorites.contains(ch.id) { favorites.remove(ch.id) } else { favorites.insert(ch.id) }
        Prefs.favorites = favorites
    }

    // MARK: 播放

    func play(_ ch: ChannelDTO) {
        current = ch
        Prefs.lastChannel = ch.id
        retryRound = 0
        playGen += 1
        let gen = playGen
        playTask?.cancel()
        playTask = Task { await run(ch, gen) }
    }

    func stop() {
        playGen += 1
        playTask?.cancel()
        engine.stop()
        status = "已停止"
    }

    func step(_ delta: Int) {
        let list = visibleChannels
        guard !list.isEmpty else { return }
        let idx = current.flatMap { c in list.firstIndex(where: { $0.id == c.id }) } ?? -1
        var next = idx + delta
        if next < 0 { next = list.count - 1 }
        if next >= list.count { next = 0 }
        play(list[next])
    }

    private func run(_ ch: ChannelDTO, _ gen: Int) async {
        var urls: [String] = []
        var seen = Set<String>()

        // 本机验证过能播的那条先上：重开 App、从收藏进、左右换台都一样，点开就有画面
        if let v = Fast.shared.verified(ch.id), !Fast.shared.isBad(v) {
            urls.append(v)
            seen.insert(v)
            status = "已命中验证过的线路 · 连接中"
        } else {
            status = "正在找线路…"
        }

        let rest = await candidates(ch)
        for u in rest where !seen.contains(u) {
            seen.insert(u)
            urls.append(u)
        }

        guard !urls.isEmpty else {
            status = "这台这会儿没有可用地址"
            Diag.shared.add("\(ch.name)：没有可用地址")
            await refreshThenReplay(ch, gen)
            return
        }
        Diag.shared.add("\(ch.name)：\(urls.count) 条候选线路")

        for (i, url) in urls.enumerated() {
            var attempt = 0
            while attempt < 2 {
                if gen != playGen || Task.isCancelled { return }
                attempt += 1
                // 裸流先 TCP 快探一次端口（0.6 秒）：家宽那批死地址是直接连不上，
                // 端口不通立刻换下一条，不交给内核干等（以前每条死源白等 4 秒）
                if Net.isRaw(url) {
                    let open = await Net.portOpen(url, timeout: 0.6)
                    if gen != playGen { return }
                    if !open {
                        Fast.shared.markBad(ch.id, url)
                        status = "第 \(i + 1)/\(urls.count) 条端口不通 · 换下一条"
                        Diag.shared.add("\(ch.name)：裸流端口不通（第 \(i + 1)/\(urls.count) 条）→ 换下一条")
                        break
                    }
                }
                if gen != playGen { return }
                status = "第 \(i + 1)/\(urls.count) 条 · 第 \(attempt) 次连接"
                engine.load(url: url)
                // 首帧预算：成人线实测首字节 1.6~6.6 秒，以前 7 秒根本等不到出画，
                // 大批能播的台就是这么被判死的（快探仍在，明确死源 1 秒内就跳）
                let budget: Double = Net.isRaw(url) ? (attempt == 1 ? 8.0 : 6.0)
                                                   : (attempt == 1 ? 15.0 : 12.0)
                // 后面还有备胎时才并行探活：源站明确死了就跳，别白等
                let r = await waitFirstFrame(gen, url: url,
                                             timeout: budget,
                                             quickProbe: urls.count > 1 && !Net.isRaw(url))
                if gen != playGen { return }
                if !r.got {
                    // 只有「明确死」才拉黑；只是慢/没等到就只跳这条，不给台封 25 分钟
                    if r.dead {
                        Fast.shared.markBad(ch.id, url)
                    }
                    if gen != playGen { return }
                    Diag.shared.add("\(ch.name)：第 \(i + 1) 条没出画面（\(r.dead ? "明确不通" : "超时")），自动跳下一条")
                    break
                }
                Fast.shared.remember(ch.id, url)
                status = "播放中 · 第 \(i + 1)/\(urls.count) 条"
                Diag.shared.add("\(ch.name)：出画面 ✔（第 \(i + 1)/\(urls.count) 条）")
                let alive = await monitor(gen)
                if gen != playGen { return }
                if alive { return }
                Fast.shared.markBad(ch.id, url)
                Diag.shared.add("\(ch.name)：断流")
                if attempt < 2 {
                    status = "断流，原地重连同一条"
                    continue
                }
                break
            }
        }

        if gen != playGen { return }
        status = "这台这会儿源站没给数据，过一会儿再点一次"
        if await refreshThenReplay(ch, gen) { return }
        if gen != playGen { return }
        scheduleRetry(ch, gen)
    }

    private struct FrameWait {
        var got: Bool
        /// 明确判死（源站连不上 / 非 2xx / 回错误页）。超时只是慢，不算死。
        var dead: Bool
    }

    /// 等第一帧。head 探活与起播并行：源站真死了不用等满预算。
    private func waitFirstFrame(_ gen: Int, url: String, timeout: Double, quickProbe: Bool) async -> FrameWait {
        let flag = ProbeFlag()
        var probe: Task<Void, Never>?
        if quickProbe {
            probe = Task.detached {
                // 只有「明确死」才提前跳。以前 1.4 秒没数据就算死，
                // 成人线首字节 1.6~6.6 秒的台全被误杀（24/32 台其实能播）。
                let v = await HeadProbe.shared.judge(url, timeout: 4.0)
                if v == .dead { flag.trip() }
            }
        }
        defer { probe?.cancel() }

        var waited = 0.0
        while waited < timeout {
            if gen != playGen || Task.isCancelled { return FrameWait(got: false, dead: false) }
            try? await Task.sleep(nanoseconds: 200_000_000)
            waited += 0.2
            if engine.videoWidth > 0 { return FrameWait(got: true, dead: false) }
            if !engine.failed.isEmpty { return FrameWait(got: false, dead: true) }
            if flag.tripped {
                Diag.shared.add("探活判定这条明确不通（连不上 / 非 2xx），直接跳")
                return FrameWait(got: false, dead: true)
            }
        }
        return FrameWait(got: false, dead: false)
    }

    /// 播放中盯流：报错立刻算断；画面没了 8 秒才算断（以前 20 秒，用户看到的是一大片黑）
    private func monitor(_ gen: Int) async -> Bool {
        var blank = 0.0
        while gen == playGen && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if gen != playGen || Task.isCancelled { return true }
            if !engine.failed.isEmpty { return false }
            if engine.videoWidth == 0 {
                blank += 0.5
                if blank > 8 { return false }
            } else {
                blank = 0
            }
        }
        return true
    }

    private func scheduleRetry(_ ch: ChannelDTO, _ gen: Int) {
        guard retryRound < 2 else { return }
        retryRound += 1
        let wait = retryRound * 12
        status = "这台这会儿源站没给数据 · \(wait) 秒后自动再看一次"
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
            guard let self, gen == self.playGen else { return }
            // 重试前把这台的判死全清掉，否则还是撞黑名单
            Fast.shared.clearBads(for: ch.id)
            await self.run(ch, gen)
        }
    }

    /// 全源都不通时自己去看线上有没有换地址（6 小时最多一次），不用用户手动点「检查更新」
    @discardableResult
    private func maybeRefreshRemote(_ ch: ChannelDTO) async -> Bool {
        guard !refreshing else { return false }
        let since = Date().timeIntervalSince(Prefs.remoteChecked)
        guard since > 6 * 3600 else { return false }
        refreshing = true
        Prefs.remoteChecked = Date()
        defer { refreshing = false }
        guard let remote = await SourceRepo.fetchRemote(), remote.version > playlist.version else { return false }
        playlist = remote
        Diag.shared.add("线上清单已自动更新 v\(remote.version) · \(channels.count) 台")
        return true
    }

    /// 清单换新了就用新清单里同一个台按新地址重开（旧对象带着旧地址，不换等于没用上新清单）
    @discardableResult
    private func refreshThenReplay(_ ch: ChannelDTO, _ gen: Int) async -> Bool {
        guard await maybeRefreshRemote(ch) else { return false }
        guard gen == playGen else { return true }
        guard let fresh = channels.first(where: { $0.id == ch.id }) else { return true }
        status = "源清单已更新到 v\(playlist.version)，按新地址重开"
        play(fresh)
        return true
    }

    /// 候选线路（顺序就是优先级）：
    /// 1. 网关此刻解析的地址（它才是当前 key 有效的那条）
    /// 2. 清单里当天实测过的直链；标了「待测」的垫到最后
    /// 3. 网关长线（302 到当前有效地址）：key 轮换也能跟上的最后兜底
    /// 辽宁这批裸流：清单第一条实测是坏的，本机没验证过第一条能播就从第二条起播，第一条留最后。
    private func candidates(_ ch: ChannelDTO) async -> [String] {
        var out: [String] = []
        var seen = Set<String>()

        func push(_ raw: String?) {
            guard var u = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty else { return }
            if u.hasPrefix("https://") && u.contains("ezzgz.cn") {
                u = "http://" + String(u.dropFirst(8))
            }
            guard u.hasPrefix("http://") || u.hasPrefix("https://") else { return }
            if seen.contains(u) { return }
            if Fast.shared.isBad(u) { return }
            seen.insert(u)
            out.append(u)
        }

        if let gw = ch.gw, !gw.isEmpty {
            if let c = GwResolver.shared.cached(gw) {
                push(c)
            } else {
                // 没预热到就最多等 1.2 秒，别让用户对着「正在找线路」干等
                let r = await GwResolver.shared.resolveWithin(gw, seconds: 1.2)
                if let r { push(r) }
            }
        }

        // 清单直链：已验/实测优先，标「待测」的垫后（那是没验证过的，先别拿它当第一条）
        var ranked: [(url: String, rank: Int, idx: Int)] = []
        for (i, s) in ch.sources.enumerated() {
            guard let raw = s.url?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
            let label = s.label ?? ""
            let rank: Int
            if label.contains("待测") {
                rank = 2
            } else if label.contains("已验") || label.contains("实测") || label.contains("网关直链") {
                rank = 0
            } else {
                rank = 1
            }
            ranked.append((raw, rank, i))
        }
        var plain = ranked
            .sorted { a, b in a.rank == b.rank ? a.idx < b.idx : a.rank < b.rank }
            .map { $0.url }

        let liaoning = ch.group == "liaoning" || groupId == "liaoning"
        if liaoning, plain.count > 1, Fast.shared.verified(ch.id) == nil {
            let first = plain.removeFirst()
            for u in plain { push(u) }
            push(first)
        } else {
            for u in plain { push(u) }
        }

        // 网关长线：永远有效的入口，播放时网关自己 302 到当前 key
        if let gw = ch.gw, let line = GwResolver.shared.longLine(gw) {
            push(line)
        }

        // 避免无限长：最多 6 条
        return Array(out.prefix(6))
    }
}
