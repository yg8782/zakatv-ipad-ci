import SwiftUI
import Foundation

/// 播放逻辑：预热探活 → 点开即用已确认能播的那条 → 不行自动跳下一条。
@MainActor
final class LiveStore: ObservableObject {

    @Published var playlist: PlaylistDTO
    @Published var groupId: String
    @Published var current: ChannelDTO?
    @Published var status: String = "选一个台开始"
    @Published var favorites: Set<String>
    @Published var search: String = ""
    @Published var adultUnlocked = false
    /// 已预热好、此刻确认能出数据的地址（台 id → 地址）
    @Published var preferred: [String: String] = [:]

    let engine = MPVEngine()

    private var playGen = 0
    private var playTask: Task<Void, Never>?
    private var heatTask: Task<Void, Never>?
    private var retryRound = 0
    private var dead: [String: Set<String>] = [:]
    private var preferredAt: [String: Date] = [:]
    private let preferredTTL: TimeInterval = 6 * 60

    init() {
        let builtin = SourceRepo.builtin()
        let cached = SourceRepo.remoteCached(builtinVersion: builtin.version)
        playlist = cached ?? builtin
        groupId = Prefs.lastGroup
        favorites = Prefs.favorites
        Diag.shared.add("清单 v\(playlist.version) · \(playlist.groups.count) 个分组 · \(channels.count) 个台")

        Task { @MainActor in
            AppConfig.refresh()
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
        heatTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { grp in
                // 2 路：并发再高就会把源站自己的 CDN 打挂（安卓那版踩过）
                for start in 0..<min(2, chans.count) {
                    grp.addTask {
                        var i = start
                        while i < chans.count {
                            if Task.isCancelled { return }
                            await self.heatOne(chans[i])
                            i += 2
                        }
                    }
                }
            }
        }
    }

    private func heatOne(_ ch: ChannelDTO) async {
        if let at = preferredAt[ch.id], Date().timeIntervalSince(at) < preferredTTL, preferred[ch.id] != nil {
            return
        }
        let list = await candidates(ch, includePreferred: false)
        var n = 0
        for u in list {
            if n >= 2 { break }
            n += 1
            if dead[ch.id]?.contains(u) == true { continue }
            let ok = await HeadProbe.shared.alive(u)
            if Task.isCancelled { return }
            if ok {
                preferred[ch.id] = u
                preferredAt[ch.id] = Date()
                Diag.shared.add("预热命中 \(ch.name) · \(u)")
                return
            } else {
                markDead(ch.id, u)
            }
        }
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

        // 预热已经确认能播的那条先上：点开立刻就有画面，不再挨个试
        if let p = preferred[ch.id], !(dead[ch.id]?.contains(p) ?? false) {
            urls.append(p)
            seen.insert(p)
            status = "已命中预热线路 · 连接中"
        } else {
            status = "正在找线路…"
        }

        let rest = await candidates(ch, includePreferred: true)
        for u in rest where !seen.contains(u) {
            seen.insert(u)
            urls.append(u)
        }

        guard !urls.isEmpty else {
            status = "这台没有可用地址"
            Diag.shared.add("\(ch.name)：没有可用地址")
            return
        }
        Diag.shared.add("\(ch.name)：\(urls.count) 条候选线路")

        for (i, url) in urls.enumerated() {
            var attempt = 0
            while attempt < 2 {
                if gen != playGen || Task.isCancelled { return }
                attempt += 1
                status = "第 \(i + 1)/\(urls.count) 条 · 第 \(attempt) 次连接"
                engine.load(url: url)
                let ok = await waitFirstFrame(gen, timeout: attempt == 1 ? 7.0 : 5.0)
                if gen != playGen { return }
                if !ok {
                    markDead(ch.id, url)
                    if preferred[ch.id] == url {
                        preferred[ch.id] = nil
                        preferredAt[ch.id] = nil
                    }
                    Diag.shared.add("\(ch.name)：第 \(i + 1) 条没出画面，自动跳下一条")
                    break
                }
                preferred[ch.id] = url
                preferredAt[ch.id] = Date()
                status = "播放中 · 第 \(i + 1)/\(urls.count) 条"
                Diag.shared.add("\(ch.name)：出画面 ✔（第 \(i + 1)/\(urls.count) 条）")
                let alive = await monitor(gen)
                if gen != playGen { return }
                if alive { return }
                markDead(ch.id, url)
                if preferred[ch.id] == url {
                    preferred[ch.id] = nil
                    preferredAt[ch.id] = nil
                }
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
        scheduleRetry(ch, gen)
    }

    private func waitFirstFrame(_ gen: Int, timeout: Double) async -> Bool {
        var waited = 0.0
        while waited < timeout {
            if gen != playGen || Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 200_000_000)
            waited += 0.2
            if engine.videoWidth > 0 { return true }
            if !engine.failed.isEmpty { return false }
        }
        return false
    }

    private func monitor(_ gen: Int) async -> Bool {
        var blank = 0.0
        while gen == playGen && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if gen != playGen || Task.isCancelled { return true }
            if !engine.failed.isEmpty { return false }
            if engine.videoWidth == 0 {
                blank += 0.5
                if blank > 20 { return false }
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
            self.dead[ch.id] = nil
            await self.run(ch, gen)
        }
    }

    private func markDead(_ channelId: String, _ url: String) {
        var s = dead[channelId] ?? []
        s.insert(url)
        dead[channelId] = s
    }

    /// 候选线路：
    /// · 网关此刻解析的地址排第一（它才是当前 key 有效的那条）
    /// · 辽宁这批裸流清单第一条实测是坏的，从第二条开始播，第一条留到最后兜底
    /// · 探死过的地址不再浪费时间去连
    private func candidates(_ ch: ChannelDTO, includePreferred: Bool) async -> [String] {
        var out: [String] = []
        var seen = Set<String>()

        func push(_ raw: String?) {
            guard var u = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty else { return }
            if u.hasPrefix("https://") && u.contains("ezzgz.cn") {
                u = "http://" + String(u.dropFirst(8))
            }
            guard u.hasPrefix("http://") || u.hasPrefix("https://") else { return }
            if seen.contains(u) { return }
            if dead[ch.id]?.contains(u) == true { return }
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

        var plain: [String] = []
        for s in ch.sources {
            guard let raw = s.url?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
            plain.append(raw)
        }
        if ch.group == "liaoning" || groupId == "liaoning" {
            if plain.count > 1 {
                let first = plain.removeFirst()
                for u in plain { push(u) }
                push(first)
            } else {
                for u in plain { push(u) }
            }
        } else {
            for u in plain { push(u) }
        }

        // 避免无限长：最多 6 条
        return Array(out.prefix(6))
    }
}
