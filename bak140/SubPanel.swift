import SwiftUI
import UniformTypeIdentifiers

/// **字幕面板（1.10.67 / 118）**
///
/// 用户原话：
///   「播放时能不能同时加载对应的中文字幕 必须严格自检匹配率必须90%以上」
///   「外挂字幕你就加个接口 我直接加载本地字幕」
///   「在线字幕方面走 Javzimu.com 这个网站或者相类似的中文字幕网站」
///
/// 所以这里三件事都能做，谁也不挡谁：
///  ① 本地导入：系统文件选择器选 .srt/.ass/.vtt，选完立刻挂上
///  ② 在线搜：按番号搜 Javzimu，列出每条的字长/语言，挑片长最接近的那条
///  ③ 直链：任何 http(s) 的字幕地址粘进来就能取（源站寒了也不至于没法用）
///
/// 每一条挂上之前都过自检并把数字摆在面板上（条数 / 中文占比 / 末条时间码 vs 片长），
/// 差太多会明说「这版可能是别的片长」，不闷着挂上去让人对不上口型。
struct SubPanel: View {

    @ObservedObject var store: LiveStore
    @Binding var isPresented: Bool
    @ObservedObject private var engine: MPVEngine

    @State private var importing = false
    @State private var record: SubtitleKit.Record?
    @State private var msg: String = ""
    @State private var msgBad = false

    @State private var code = ""
    @State private var searching = false
    @State private var hits: [SubtitleKit.Hit] = []
    @State private var downloading = ""

    @State private var link = ""
    @State private var loadingLink = false

    init(store: LiveStore, isPresented: Binding<Bool>) {
        _store = ObservedObject(wrappedValue: store)
        _isPresented = isPresented
        _engine = ObservedObject(wrappedValue: store.engine)
    }

    private var channelID: String { store.current?.id ?? "" }
    private var channelName: String { store.current?.name ?? "未选片" }

    var body: some View {
        NavigationView {
            ZStack {
                Color(white: 0.07).ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        currentCard
                        localCard
                        onlineCard
                        linkCard
                        delayCard
                        checkCard
                        closeCard
                    }
                    .padding(18)
                }
            }
            .navigationTitle("字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { isPresented = false }
                        .foregroundColor(.white)
                }
            }
            .preferredColorScheme(.dark)
        }
        .navigationViewStyle(.stack)
        .onAppear {
            record = SubtitleKit.remembered(for: channelID)
            code = guessCode(channelID)
            if let r = record { msg = "这部的字幕：\(r.label)" }
        }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: allowedTypes,
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let u = urls.first else { return }
                SubtitleKit.adoptFile(url: u, channel: channelID) { rec, err in
                    DispatchQueue.main.async {
                        if let rec {
                            apply(rec, note: "本地字幕已挂上")
                        } else {
                            fail(err)
                        }
                    }
                }
            case .failure(let e):
                fail("没选到文件：\(e.localizedDescription)")
            }
        }
    }

    // MARK: - 卡片

    private var currentCard: some View {
        card {
            VStack(alignment: .leading, spacing: 6) {
                Text(channelName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(2)
                HStack(spacing: 8) {
                    Image(systemName: engine.subLabel.isEmpty ? "captions.bubble" : "captions.bubble.fill")
                        .font(.system(size: 13))
                        .foregroundColor(engine.subLabel.isEmpty ? .gray : .green)
                    Text(engine.subLabel.isEmpty
                         ? "现在没有字幕"
                         : "\(engine.subLabel) · 偏差 \(String(format: "%+.1f", engine.subDelay))s")
                        .font(.system(size: 12))
                        .foregroundColor(engine.subLabel.isEmpty ? .gray : .white.opacity(0.85))
                        .lineLimit(2)
                }
                if !msg.isEmpty {
                    Text(msg)
                        .font(.system(size: 12))
                        .foregroundColor(msgBad ? .orange : .green)
                }
            }
        }
    }

    private var localCard: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                title("本地字幕", "从「文件」里选 .srt / .ass / .vtt，选完立刻挂上，不走网络")
                Button {
                    importing = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.badge.plus").font(.system(size: 15))
                        Text("选择本地字幕文件").font(.system(size: 14, weight: .medium))
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Color.white.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                Text("小提示：字幕文件先存到「文件」App（iCloud 云盘 / 我的 iPad 都行），这里就能选到。")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.5))
            }
        }
    }

    private var onlineCard: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                title("在线搜字幕", "按番号搜中文字幕站，自动挑片长最接近这部的那条")
                HStack(spacing: 8) {
                    TextField("番号，例：ABC-123", text: $code)
                        .textFieldStyle(.plain)
                        .autocapitalization(.allCharacters)
                        .disableAutocorrection(true)
                        .padding(.horizontal, 12)
                        .frame(height: 42)
                        .background(Color.white.opacity(0.10))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    Button {
                        runSearch()
                    } label: {
                        Text(searching ? "搜…" : "搜索")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 84, height: 42)
                            .background(Color.white.opacity(searching ? 0.10 : 0.22))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .disabled(searching)
                }
                if !hits.isEmpty {
                    ForEach(hits) { h in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(h.name).font(.system(size: 13)).lineLimit(2)
                                Text("片长 \(h.durationText) · \(h.langText) · \(h.ext.uppercased())")
                                    .font(.system(size: 11))
                                    .foregroundColor(.white.opacity(0.55))
                            }
                            Spacer()
                            Button {
                                grab(h)
                            } label: {
                                Text(downloading == h.id.uuidString ? "取…" : "挂上")
                                    .font(.system(size: 13, weight: .semibold))
                                    .padding(.horizontal, 14)
                                    .frame(height: 34)
                                    .background(Color.white.opacity(0.20))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(!downloading.isEmpty)
                        }
                        .padding(.vertical, 6)
                    }
                }
                if engine.duration > 30 {
                    Text("这部片长 \(fmt(engine.duration))，搜回来的第一条就是按这个片长挑的。")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.5))
                }
            }
        }
    }

    private var linkCard: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                title("字幕直链", "有现成地址就直接粘进来（http/https 都行）")
                HStack(spacing: 8) {
                    TextField("https://…/xxx.srt", text: $link)
                        .textFieldStyle(.plain)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .padding(.horizontal, 12)
                        .frame(height: 42)
                        .background(Color.white.opacity(0.10))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    Button {
                        loadLink()
                    } label: {
                        Text(loadingLink ? "取…" : "加载")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 84, height: 42)
                            .background(Color.white.opacity(loadingLink ? 0.10 : 0.22))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .disabled(loadingLink)
                }
            }
        }
    }

    private var delayCard: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                title("字幕偏早 / 偏晚", "每点一下 0.1 秒，按这部记住；下次点开自动带上")
                HStack(spacing: 8) {
                    stepButton("-0.5", -0.5)
                    stepButton("-0.1", -0.1)
                    Text(String(format: "%+.1f s", engine.subDelay))
                        .font(.system(size: 15, weight: .semibold).monospacedDigit())
                        .frame(minWidth: 74, minHeight: 40)
                        .background(Color.white.opacity(0.10))
                        .clipShape(Capsule())
                    stepButton("+0.1", 0.1)
                    stepButton("+0.5", 0.5)
                    Button {
                        engine.setSubDelay(0)
                    } label: {
                        Text("归零").font(.system(size: 13, weight: .medium))
                            .padding(.horizontal, 12).frame(minHeight: 40)
                            .background(Color.white.opacity(0.14))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Text("字幕比声音早出现 → 点 +（往后推）；晚出现 → 点 −（往前提）。")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.5))
            }
        }
    }

    private var checkCard: some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                title("这条字幕的自检", "数字是从文件本身算的，不合格这里会直说")
                if let r = record {
                    Text("条数 \(r.cues) · 中文 \(String(format: "%.0f%%", r.chinese * 100)) · 末条 \(r.lastTS.isEmpty ? "—" : r.lastTS)")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.85))
                    if let last = SubtitleKit.seconds(r.lastTS), engine.duration > 30 {
                        let diff = abs(last - engine.duration)
                        let pct = diff / engine.duration * 100
                        let ok = diff <= max(60, engine.duration * 0.03)
                        Text(ok
                             ? String(format: "末条 %.0fs vs 片长 %.0fs：对得上（差 %.1f%%）", last, engine.duration, pct)
                             : String(format: "末条 %.0fs vs 片长 %.0fs：差 %.0f%%，多半是别的版本，可能对不上口型", last, engine.duration, pct))
                            .font(.system(size: 12))
                            .foregroundColor(ok ? .green : .orange)
                    }
                } else {
                    Text("还没挂外挂字幕（包内自带的那批会在点开时自动挂上）。")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.6))
                }
            }
        }
    }

    private var closeCard: some View {
        card {
            HStack(spacing: 10) {
                Button {
                    engine.useSubtitle(nil)
                    record = nil
                    msg = "这部已关掉字幕"
                    msgBad = false
                } label: {
                    Text("关掉字幕").font(.system(size: 14, weight: .medium))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.white.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)

                Button {
                    // 清掉这部记住的外挂字幕（关掉后下次点开就会用包内那条）
                    SubtitleKit.remember(nil, for: channelID)
                    record = nil
                    msg = "已清掉这部记住的外挂字幕"
                    msgBad = false
                } label: {
                    Text("忘掉这部的设置").font(.system(size: 14, weight: .medium))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 动作

    private func runSearch() {
        searching = true
        hits = []
        msg = ""
        SubtitleKit.search(code: code, targetSec: engine.duration) { r in
            DispatchQueue.main.async {
                searching = false
                switch r {
                case .hits(let h):
                    hits = h
                    msg = "搜到 \(h.count) 条"
                    msgBad = false
                case .empty:
                    msg = "这个番号没搜到字幕（换个写法试试，比如去掉 - 连写）"
                    msgBad = true
                case .blocked(let s):
                    msg = s
                    msgBad = true
                case .failed(let s):
                    msg = s
                    msgBad = true
                }
            }
        }
    }

    private func grab(_ h: SubtitleKit.Hit) {
        downloading = h.id.uuidString
        SubtitleKit.download(h, channel: channelID) { rec, err in
            DispatchQueue.main.async {
                downloading = ""
                if let rec {
                    apply(rec, note: "在线字幕已挂上")
                    hits = []
                } else {
                    fail(err)
                }
            }
        }
    }

    private func loadLink() {
        loadingLink = true
        SubtitleKit.loadURL(link, channel: channelID) { rec, err in
            DispatchQueue.main.async {
                loadingLink = false
                if let rec {
                    apply(rec, note: "直链字幕已挂上")
                    link = ""
                } else {
                    fail(err)
                }
            }
        }
    }

    private func apply(_ rec: SubtitleKit.Record, note: String) {
        record = rec
        engine.useSubtitle(rec)
        var s = "\(note) · \(rec.cues) 条 · 中文 \(String(format: "%.0f%%", rec.chinese * 100))"
        if let last = SubtitleKit.seconds(rec.lastTS), engine.duration > 30 {
            let diff = abs(last - engine.duration)
            if diff > max(60, engine.duration * 0.03) {
                s += String(format: " · 末条与片长差 %.0f%%，可能是别的版本", diff / engine.duration * 100)
                msgBad = true
            } else {
                msgBad = false
            }
        } else {
            msgBad = false
        }
        msg = s
    }

    private func fail(_ s: String) {
        msg = s.isEmpty ? "没成功，再来一次" : s
        msgBad = true
    }

    private var allowedTypes: [UTType] {
        var t: [UTType] = []
        for e in ["srt", "ass", "ssa", "vtt"] {
            if let u = UTType(filenameExtension: e) { t.append(u) }
        }
        if t.isEmpty { t = [.plainText] }
        return t
    }

    /// 从清单 id 猜番号：`mav_pred-895-uncensored-leak` → `PRED-895`
    private func guessCode(_ id: String) -> String {
        var s = id
        if s.hasPrefix("mav_") { s.removeFirst(4) }
        s = s.replacingOccurrences(of: "-uncensored-leak", with: "")
        s = s.replacingOccurrences(of: "_", with: "-")
        return SubtitleKit.normalizeCode(s)
    }

    private func fmt(_ s: Double) -> String {
        let t = Int(max(0, s))
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    private func stepButton(_ title: String, _ delta: Double) -> some View {
        Button {
            engine.setSubDelay(engine.subDelay + delta)
            if let r = SubtitleKit.remembered(for: channelID) { record = r }
        } label: {
            Text(title)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .padding(.horizontal, 12)
                .frame(minHeight: 40)
                .background(Color.white.opacity(0.14))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 小零件

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func title(_ t: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(t).font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
            Text(sub).font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
        }
    }
}
