import Foundation
import UIKit
import UniformTypeIdentifiers

/// 本地影片导入的文件选择器（1.10.127 / 178，1.10.129 / 181 重做）
///
/// **为什么不用 SwiftUI 的 `.fileImporter`**
/// 174~177 的真机反馈是「选完文件点打开，没反应」——回调一次都没进来，
/// 日志里连一行都没有，等于整条路断在最前面，还看不出断在哪。
/// `.fileImporter` 挂在卡片网格的 body 上，那个 body 每滚一下、每来一批
/// `store.visibleChannels` 更新就会重算一次，pending 的呈现请求跟着丢；
/// 加上 iPad 多窗口 / 分栏下 rootViewController 不一定还是它原来那个，
/// 结果就是「选完了、点了打开、什么都没发生」。
///
/// **178 换成 UIDocumentPicker 之后仍然「没反应」，179 日志给出了第二个原因（181 修）：**
/// ```
/// 23:27:59.052  本地影片 · 打开文件选择器
/// 23:28:30.979  本地影片 · 选择器取消了      ← 中间一条 didPick 都没有
/// 23:30:08.044  主线程卡住 52.8 秒
/// ```
/// 两个毛病叠在一起：
///
/// ① **主线程被 34 个区的新片扫描占满 52 秒**（每区无条件重刷 autoNew →
///    5600 台全量重算 + 重绘）。用户在系统选择器里点「打开」，回调要排到 App 主线程，
///    主线程根本没空闲 → 点了完全没动静，最后系统按超时/关闭处理，只回来一个 cancel。
///    这条已在 `Store.scanNewPicks` 修掉（只有真扫到新片才刷新）。
///
/// ② **`asCopy: false`（原地打开）对第三方 File Provider 不可靠**：
///    网盘类（115 / 百度 / OneDrive）的 Provider 往往不支持 open-in-place，
///    用户点「打开」时系统发现拿不到原地句柄，就直接当取消 —— 日志里那一行
///    「选择器取消了」正是这么来的。这里改成 **`asCopy: true`（复制一份给 App）**，
///    任何 Provider 都能走通；代价是大文件要先复制，所以下面每一步都打日志。
///
/// 另外补上两处以前根本没写过的保底：
///  · 同时实现已弃用的单数回调 `didPickDocumentAt` —— 某些系统版本只回这一条；
///  · 复制模式交给我们的是 App 临时目录里的副本，系统随时会清，
///    `LocalVault.absorb` 会把它搬进 App 自己的 Documents 再登记（不然「今天导进来、明天点开是空的」）。
enum FileImport {

    /// 认哪些类型：常见容器 + 常见封装都放进来，最后 `.data` 兜底，
    /// 免得 mkv / ts 这类在系统里没有统一 UTType 的文件在选择器里是灰的、点不动。
    /// 真正的把关在 `LocalVault.absorb`（按扩展名判，不认的会明说「不是视频格式」）。
    static var contentTypes: [UTType] {
        // **`folder` 必须放最前面（1.10.135 / 186）。**
        //
        // 用户原话：「本地导入打开文件夹不显示视频」。
        // 以前这里只有影片类型：系统选择器里**文件夹是灰的、点不了「打开」**，
        // 他要整季整包地导，只能一部一部点；真把一个目录硬塞进来（外部 App 打开方式），
        // 下游 `absorb` 又只认扩展名，目录第一步就被判「不是视频格式」——
        // 两条路都断，看着就是「文件夹里明明有片，导进去一部都没有」。
        var t: [UTType] = [.folder, .movie, .mpeg4Movie, .quickTimeMovie, .video, .mpeg2TransportStream]
        for ext in ["mkv", "webm", "flv", "wmv", "avi", "m2ts", "ts", "mpg", "mpeg"] {
            if let u = UTType(filenameExtension: ext) { t.append(u) }
        }
        t.append(.data)
        return t
    }

    @MainActor
    static func present(completion: @escaping ([URL]) -> Void) {
        guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let win = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first,
              var top = win.rootViewController else {
            Diag.shared.add("本地影片 · 打不开文件选择器（没有可用的窗口）")
            return
        }
        // 屏幕上已经有别的弹层（设置 / 诊断 / 播放页）时，要挂在最上面那一层上，
        // 否则「present 一个已经在 present 的控制器」会被系统直接丢掉，又是没反应。
        while let p = top.presentedViewController, !p.isBeingDismissed { top = p }

        // **`asCopy: true` 是「文件夹选不了」的元凶（1.10.136 / 187）。**
        //
        // 186 已经把 `.folder` 放进类型列表了，用户仍然报「本地导入还是老毛病，
        // 根本看不见文件里的视频文件」——因为这里还在用**复制模式**：
        // 系统规定复制模式**不支持选择文件夹**，文件夹在选择器里直接是灰的、点不了。
        // 也就是说 186 那句「支持文件夹」压根没机会生效。
        //
        // 现在改回**原位模式**：文件夹可选，视频也不用先复制一份（3.8GB 的 4K 原档
        // 复制一份就是双倍占地）。181 当初改成复制模式是为了绕开「点打开没反应」，
        // 那个真因是主线程被新片扫描占满 + 云端文件没下载到本机，两处都已单独处理：
        //  · 主线程占用 → `Store.scanNewPicks` 只在真扫到新片时才刷新；
        //  · 云端「只在云端」的文件 → `LocalVault.absorb` 会等它下载下来，等不到就明说。
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.modalPresentationStyle = .formSheet

        let del = PickerDelegate(completion: completion)
        picker.delegate = del
        // delegate 是 weak，不 retain 的话回调还没来就被回收 —— 这正好也是「点了没反应」的一种。
        objc_setAssociatedObject(picker, pickerDelegateKey, del, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        Diag.shared.add("本地影片 · 打开文件选择器（原位模式 · 可选文件夹）")
        top.present(picker, animated: true)

        // **看门狗**：present 之后如果这个控制器被系统收走了、而 delegate 一次都没回调，
        // 至少要在日志里留一句，下一版不用再靠猜。
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak picker] in
            guard let picker else {
                del.noteGone()
                return
            }
            if picker.presentingViewController == nil && !del.answered {
                Diag.shared.add("本地影片 · 选择器已关闭但没收到任何回调（回调被丢弃）")
            }
        }
    }

    /// 关联对象用的 key。用一块固定内存地址，不用 `&静态变量` —— 那种写法在
    /// 某些 Swift 版本上会报 "address of property required"，编译期就过不去。
    private static let pickerDelegateKey = UnsafeRawPointer(UnsafeMutablePointer<UInt8>.allocate(capacity: 1))
}

final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
    private let completion: ([URL]) -> Void
    /// 回调是不是已经来过（看门狗用）
    fileprivate var answered = false

    init(completion: @escaping ([URL]) -> Void) { self.completion = completion }

    private func deliver(_ urls: [URL], how: String) {
        guard !answered else { return }
        answered = true
        Diag.shared.add("本地影片 · \(how) · 选中 \(urls.count) 个文件")
        for u in urls.prefix(3) {
            Diag.shared.add("本地影片 · 选了 \(u.lastPathComponent)（\(u.pathExtension.lowercased())）")
        }
        completion(urls)
    }

    /// iOS 11+
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        deliver(urls, how: "多选回调")
    }

    /// 已弃用的单数版：个别系统版本 / 某些 Provider 只回这一条。两条都收，先到先用。
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentAt url: URL) {
        deliver([url], how: "单选回调")
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        // 取消也回调一次空数组：按钮那边靠它复位，不然取消一次就再也点不动了。
        guard !answered else { return }
        answered = true
        Diag.shared.add("本地影片 · 选择器取消了（没有拿到文件）")
        completion([])
    }

    fileprivate func noteGone() {
        guard !answered else { return }
        answered = true
        Diag.shared.add("本地影片 · 选择器被系统收走，没回调（这个版本系统不给，换条路）")
        completion([])
    }
}
