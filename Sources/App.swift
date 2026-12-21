import SwiftUI
import AVFoundation
import UIKit

@main
struct ZakaTVApp: App {
    init() {
        AppConfig.loadBundled()
        MainThreadWatchdog.shared.start()
        let s = AVAudioSession.sharedInstance()
        // 先按播放模式要；个别系统上 moviePlayback + AirPlay 会被拒，
        // 拒了以前整段 catch 掉、会话根本没激活 —— 表现就是「有的台没声音」。
        do {
            try s.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        } catch {
            do {
                try s.setCategory(.playback, mode: .default)
            } catch {
                Diag.shared.add("音频会话设置失败：\(error.localizedDescription)")
            }
        }
        do {
            try s.setActive(true)
        } catch {
            Diag.shared.add("音频会话激活失败：\(error.localizedDescription)")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(.dark)
        }
    }
}

struct RootView: View {
    @StateObject private var store = LiveStore()
    @State private var showLists = true
    @State private var showSettings = false
    @State private var passAsk: GroupDTO? = nil
    @State private var passWrong = false

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(store: store, showSettings: $showSettings, onGroup: openGroup)
                .frame(width: showLists ? 172 : 0)
                .opacity(showLists ? 1 : 0)
                .clipped()

            if showLists {
                Divider().background(Color(white: 0.18))
            }

            ChannelList(store: store)
                .frame(width: showLists ? 288 : 0)
                .opacity(showLists ? 1 : 0)
                .clipped()

            if showLists {
                Divider().background(Color(white: 0.18))
            }

            PlayerPane(store: store, showLists: $showLists)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black)
        .ignoresSafeArea(.keyboard)
        .sheet(isPresented: $showSettings) {
            SettingsSheet(store: store)
        }
        .sheet(item: $passAsk, onDismiss: { passWrong = false }) { g in
            PasswordSheet(groupName: g.name, wrong: $passWrong) { pw in
                if pw == Prefs.adultPass {
                    store.adultUnlocked = true
                    store.selectGroup(g.id)
                    passAsk = nil
                    passWrong = false
                } else {
                    passWrong = true
                }
            }
        }
    }

    private func openGroup(_ g: GroupDTO) {
        if g.id == "adult", !store.adultUnlocked, !Prefs.adultPass.isEmpty {
            passAsk = g
            return
        }
        if g.id == "adult" { store.adultUnlocked = true }
        store.selectGroup(g.id)
    }
}

// MARK: - 左栏

struct Sidebar: View {
    @ObservedObject var store: LiveStore
    @Binding var showSettings: Bool
    let onGroup: (GroupDTO) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text("ZakaTV").font(.system(size: 21, weight: .heavy))
                Text("iPad · 直播盒子").font(.system(size: 10)).foregroundColor(.gray)
            }
            .padding(.horizontal, 12)
            .padding(.top, 16)
            .padding(.bottom, 10)

            ScrollView {
                VStack(spacing: 3) {
                    ForEach(store.groups) { g in
                        Button {
                            onGroup(g)
                        } label: {
                            HStack(spacing: 6) {
                                Text(g.id == "adult" ? "🔞" : icon(g.id))
                                    .font(.system(size: 14))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(g.name)
                                        .font(.system(size: 13, weight: store.groupId == g.id ? .bold : .regular))
                                        .lineLimit(1)
                                    Text("\(g.channels.count) 台")
                                        .font(.system(size: 9))
                                        .foregroundColor(.gray)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(store.groupId == g.id ? Color(red: 0.22, green: 0.09, blue: 0.14) : Color.clear)
                            .cornerRadius(8)
                            .foregroundColor(store.groupId == g.id ? .white : .init(white: 0.82))
                        }
                        .buttonStyle(.plain)
                    }

                    if !store.favorites.isEmpty {
                        Button {
                            store.selectGroup("__fav")
                        } label: {
                            HStack(spacing: 6) {
                                Text("★").font(.system(size: 14)).foregroundColor(.yellow)
                                Text("收藏").font(.system(size: 13))
                                Spacer(minLength: 0)
                                Text("\(store.favorites.count)").font(.system(size: 9)).foregroundColor(.gray)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 10)
                            .background(store.groupId == "__fav" ? Color(red: 0.22, green: 0.09, blue: 0.14) : Color.clear)
                            .cornerRadius(8)
                            .foregroundColor(store.groupId == "__fav" ? .white : .init(white: 0.82))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 6)
            }

            Divider().background(Color(white: 0.2))

            Button {
                showSettings = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "gearshape")
                    Text("设置 · 播放自检").font(.system(size: 12))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .foregroundColor(.init(white: 0.8))
            }
            .buttonStyle(.plain)
        }
        .background(Color(red: 0.07, green: 0.07, blue: 0.09))
    }

    private func icon(_ id: String) -> String {
        switch id {
        case "taiwan": return "🇨🇳"
        case "liaoning": return "📺"
        case "unicom": return "📡"
        case "cctv": return "🎬"
        default: return "📻"
        }
    }
}

// MARK: - 频道列表

struct ChannelList: View {
    @ObservedObject var store: LiveStore

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundColor(.gray)
                TextField("搜索台名", text: $store.search)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .autocorrectionDisabled(true)
                if !store.search.isEmpty {
                    Button { store.search = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.gray)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(white: 0.14))
            .cornerRadius(8)
            .padding(10)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(store.visibleChannels) { ch in
                        ChannelRow(
                            channel: ch,
                            active: store.current?.id == ch.id,
                            fav: store.favorites.contains(ch.id),
                            onTap: { store.play(ch) },
                            onFav: { store.toggleFav(ch) }
                        )
                    }
                    if store.visibleChannels.isEmpty {
                        Text(store.groupId == "__fav" ? "还没有收藏的台" : "这个分组是空的")
                            .font(.system(size: 12))
                            .foregroundColor(.gray)
                            .padding(.top, 30)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 16)
            }
        }
        .background(Color(red: 0.10, green: 0.10, blue: 0.12))
    }
}

struct ChannelRow: View {
    let channel: ChannelDTO
    let active: Bool
    let fav: Bool
    let onTap: () -> Void
    let onFav: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onTap) {
                HStack(spacing: 6) {
                    Text(channel.name)
                        .font(.system(size: 15, weight: active ? .semibold : .regular))
                        .lineLimit(1)
                    if channel.gw != nil {
                        Text("网关")
                            .font(.system(size: 8.5))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color(white: 0.25))
                            .cornerRadius(3)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onFav) {
                Image(systemName: fav ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundColor(fav ? .yellow : Color(white: 0.35))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 10)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .background(active ? Color(red: 0.30, green: 0.10, blue: 0.16) : Color.clear)
        .cornerRadius(6)
        .foregroundColor(active ? .white : .init(white: 0.85))
    }
}

// MARK: - 播放区

struct PlayerPane: View {
    @ObservedObject var store: LiveStore
    @Binding var showLists: Bool
    @ObservedObject private var engine: MPVEngine
    /// 控制条收起来 = 全屏只看画面（点画面任意处切回来）
    @State private var chromeHidden = false
    /// 画面铺满（等比放大、裁掉多余边缘）/ 适应（完整显示、留黑边）
    @State private var fill = Prefs.fillScreen
    @State private var hideToken = 0

    init(store: LiveStore, showLists: Binding<Bool>) {
        _store = ObservedObject(wrappedValue: store)
        _showLists = showLists
        _engine = ObservedObject(wrappedValue: store.engine)
    }

    private var showLoading: Bool { engine.videoWidth == 0 }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                // 画面：**永远按视频宽高比等比缩放**。
                // 铺满 = 放大到溢出容器（多出来的边由 .clipped 裁掉），适应 = 缩到装得下。
                // 内核那边固定等比出画（panscan=0），所以不管屏幕是 4:3 还是 16:10，都不可能被拉扁。
                MPVSurface(engine: engine)
                    .frame(width: surfaceSize(in: geo.size).width,
                           height: surfaceSize(in: geo.size).height)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                    .allowsHitTesting(false)

                // 点画面：显示 / 收起控制条；双击：铺满 / 适应
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { toggleFill() }
                    .onTapGesture { toggleChrome() }

                if showLoading {
                    VStack(spacing: 10) {
                        ProgressView().progressViewStyle(.circular).tint(.white)
                        Text(store.current?.name ?? "ZakaTV")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(.white)
                        Text(store.status)
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.65))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    .allowsHitTesting(false)
                }

                // 全屏时右下角这颗：放在最上层（最后一个），点它一定先吃到
                if chromeHidden {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Button { showChrome() } label: {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 60, height: 60)
                                    .background(Color.black.opacity(0.45))
                                    .clipShape(Circle())
                                    .overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: 1))
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, 22)
                            .padding(.bottom, 22)
                        }
                    }
                    .transition(.opacity)
                }

                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Text(store.current?.name ?? "未选台")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Text(store.status)
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.6))
                            .lineLimit(1)
                        Spacer()
                        Button { withAnimation(.easeInOut(duration: 0.18)) { showLists.toggle() } } label: {
                            Image(systemName: showLists
                                  ? "sidebar.left"
                                  : "list.bullet")
                                .font(.system(size: 18))
                                .foregroundColor(.white)
                                .frame(width: 52, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(LinearGradient(colors: [Color.black.opacity(0.72), Color.clear],
                                               startPoint: .top, endPoint: .bottom))

                    Spacer()

                    HStack(spacing: 12) {
                        Button { store.step(-1) } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "backward.end.fill").font(.system(size: 16))
                                Text("上一台").font(.system(size: 15, weight: .medium))
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 46)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button { engine.togglePause() } label: {
                            Image(systemName: engine.paused ? "play.fill" : "pause.fill")
                                .font(.system(size: 22))
                                .frame(width: 52, height: 46)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button { store.step(1) } label: {
                            HStack(spacing: 6) {
                                Text("下一台").font(.system(size: 15, weight: .medium))
                                Image(systemName: "forward.end.fill").font(.system(size: 16))
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 46)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Image(systemName: "speaker.wave.2.fill")
                            .font(.system(size: 14))
                            .foregroundColor(.white.opacity(0.7))
                        Slider(value: Binding(get: { Prefs.volume }, set: { v in
                            Prefs.volume = v
                            store.engine.setVolume(v)
                        }), in: 0...100)
                        .frame(width: 120)

                        Spacer()

                        Button { store.switchSource() } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 15))
                                Text(store.sourceCount > 1
                                     ? "换源 \(min(store.sourceIndex + 1, store.sourceCount))/\(store.sourceCount)"
                                     : "换源")
                                .font(.system(size: 14, weight: .medium))
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 46)
                            .background(Color.white.opacity(store.sourceCount > 1 ? 0.18 : 0.08))
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(store.sourceCount <= 1)

                        Button { toggleFill() } label: {
                            HStack(spacing: 6) {
                                Image(systemName: fill
                                      ? "rectangle.inset.filled"
                                      : "rectangle.expand.vertical")
                                    .font(.system(size: 15))
                                Text(fill ? "铺满" : "适应")
                                    .font(.system(size: 14, weight: .medium))
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 46)
                            .background(Color.white.opacity(0.18))
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        if let c = store.current {
                            Button { store.toggleFav(c) } label: {
                                Image(systemName: store.favorites.contains(c.id) ? "star.fill" : "star")
                                    .font(.system(size: 19))
                                    .foregroundColor(store.favorites.contains(c.id) ? .yellow : .white)
                                    .frame(width: 46, height: 46)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        // 全屏：收起控制条，画面铺满整屏
                        Button { hideChrome() } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 18))
                                .frame(width: 52, height: 46)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(LinearGradient(colors: [Color.clear, Color.black.opacity(0.78)],
                                               startPoint: .top, endPoint: .bottom))
                }
                .opacity(chromeHidden ? 0 : 1)
                .allowsHitTesting(!chromeHidden)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .animation(.easeInOut(duration: 0.18), value: chromeHidden)
        }
        .background(Color.black)
        // 画面铺到整屏（含状态栏那一块）
        .ignoresSafeArea()
        .onAppear {
            engine.setFill(fill)
            // 起台就是全屏：只留画面，点一下才出控制条
            if store.current != nil { chromeHidden = true }
        }
        .onChange(of: store.current?.id) { _ in
            guard store.current != nil else { return }
            // 点开台 → 收列表、进全屏、铺满（用户要的就是「一打开就占满整屏」）
            if showLists { withAnimation(.easeInOut(duration: 0.18)) { showLists = false } }
            if !fill {
                fill = true
                Prefs.fillScreen = true
                engine.setFill(true)
            }
            chromeHidden = true
        }
    }

    /// 画面尺寸：按视频宽高比等比缩放。铺满就放大到溢出（多出的边被裁掉），适应就缩到装得下。
    /// 这是「铺满之后脸是扁的」的根治办法 —— 比例算死，永远不拉伸。
    private func surfaceSize(in container: CGSize) -> CGSize {
        let vw = CGFloat(max(engine.videoWidth, 0))
        let vh = CGFloat(max(engine.videoHeight, 0))
        guard vw > 0, vh > 0, container.width > 1, container.height > 1 else { return container }
        let sc = fill ? max(container.width / vw, container.height / vh)
                      : min(container.width / vw, container.height / vh)
        return CGSize(width: vw * sc, height: vh * sc)
    }

    private func toggleFill() {
        fill.toggle()
        Prefs.fillScreen = fill
        engine.setFill(fill)
        if chromeHidden == false { scheduleHide() }
    }

    private func toggleChrome() {
        if chromeHidden { showChrome() } else { hideChrome() }
    }

    private func showChrome() {
        chromeHidden = false
        scheduleHide()
    }

    private func hideChrome() {
        hideToken += 1
        chromeHidden = true
    }

    /// 控制条不再动它 6 秒后自动收起（全屏看台时不该一直挂着按钮）
    private func scheduleHide() {
        hideToken += 1
        let token = hideToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            guard token == hideToken, !chromeHidden else { return }
            chromeHidden = true
        }
    }
}

// MARK: - 设置

struct SettingsSheet: View {
    @ObservedObject var store: LiveStore
    @Environment(\.dismiss) private var dismiss
    @State private var diag = ""
    @State private var pass = Prefs.adultPass
    @State private var remoteMsg = ""
    @State private var copied = false
    @State private var fastOK = 0
    @State private var fastBad = 0

    var body: some View {
        NavigationView {
            Form {
                Section("清单") {
                    HStack {
                        Text("当前清单版本")
                        Spacer()
                        Text("v\(store.playlist.version)").foregroundColor(.secondary)
                    }
                    HStack {
                        Text("分组 / 台数")
                        Spacer()
                        Text("\(store.groups.count) / \(store.channels.count)").foregroundColor(.secondary)
                    }
                    if !remoteMsg.isEmpty {
                        Text(remoteMsg).font(.system(size: 12)).foregroundColor(.secondary)
                    }
                    Button("检查线上源更新") {
                        Task { @MainActor in
                            remoteMsg = "正在检查…"
                            if let r = await SourceRepo.fetchRemote() {
                                if r.version > store.playlist.version {
                                    store.playlist = r
                                    remoteMsg = "已更新到 v\(r.version)"
                                } else {
                                    remoteMsg = "已是最新（线上 v\(r.version)）"
                                }
                            } else {
                                remoteMsg = "没取到，稍后再试"
                            }
                        }
                    }
                }

                Section("成人区密码") {
                    TextField("留空 = 不设密码，直接进", text: $pass)
                        .keyboardType(.numberPad)
                    Button("保存密码") {
                        Prefs.adultPass = pass.trimmingCharacters(in: .whitespaces)
                        store.adultUnlocked = Prefs.adultPass.isEmpty
                    }
                }

                Section("源记忆（点开即用）") {
                    HStack {
                        Text("本机验证能播")
                        Spacer()
                        Text("\(fastOK) 台").foregroundColor(.secondary)
                    }
                    HStack {
                        Text("标记不通")
                        Spacer()
                        Text("\(fastBad) 条").foregroundColor(.secondary)
                    }
                    Text("真出过画面的台会记 20 分钟，重开 App、从收藏进、左右换台都直接用这条；不通的 25 分钟自动过期，源恢复就能再看。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Button("清空源记忆") {
                        Fast.shared.wipe()
                        refreshFast()
                    }
                }

                Section("播放自检") {
                    Text(diag)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                    Button(copied ? "已复制" : "复制自检日志") {
                        UIPasteboard.general.string = diag
                        copied = true
                    }
                    Button("清空日志") {
                        Diag.shared.clear()
                        diag = Diag.shared.dump()
                    }
                    Button("刷新") { diag = Diag.shared.dump() }
                }

                Section("关于") {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text(Diag.shared.versionLine.replacingOccurrences(of: "ZakaTV ", with: "")).foregroundColor(.secondary)
                    }
                    Text("内核：libmpv（MPVKit）· 渲染：Metal / MoltenVK · 解码：VideoToolbox")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                diag = Diag.shared.dump()
                refreshFast()
            }
        }
    }
    @MainActor
    private func refreshFast() {
        let f = Fast.shared.counts
        fastOK = f.ok
        fastBad = f.bad
    }
}

struct PasswordSheet: View {
    let groupName: String
    @Binding var wrong: Bool
    let onOK: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        VStack(spacing: 16) {
            Text("进入\(groupName)").font(.system(size: 18, weight: .semibold))
            SecureField("密码", text: $text)
                .textFieldStyle(.roundedBorder)
                .keyboardType(.numberPad)
                .frame(width: 220)
            if wrong {
                Text("密码不对").font(.system(size: 12)).foregroundColor(.red)
            }
            HStack(spacing: 12) {
                Button("取消") { dismiss() }
                Button("进入") { onOK(text) }
                    .disabled(text.isEmpty)
            }
        }
        .padding(28)
    }
}
