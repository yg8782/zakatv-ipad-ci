import Foundation
import UIKit
import UniformTypeIdentifiers

/// 本地影片导入的文件选择器（1.10.127 / 178）
///
/// **为什么不用 SwiftUI 的 `.fileImporter`**
/// 174~177 的真机反馈是「选完文件点打开，没反应」——回调一次都没进来，
/// 日志里连一行都没有，等于整条路断在最前面，还看不出断在哪。
/// `.fileImporter` 挂在卡片网格的 body 上，那个 body 每滚一下、每来一批
/// `store.visibleChannels` 更新就会重算一次，pending 的呈现请求跟着丢；
/// 加上 iPad 多窗口 / 分栏下 rootViewController 不一定还是它原来那个，
/// 结果就是「选完了、点了打开、什么都没发生」。
///
/// 这里改成直接拿 keyWindow 的 rootViewController 去 present
/// `UIDocumentPickerViewController`：呈现点是稳定的，回调走 delegate 一定回得来，
/// 而且**每一步都写日志**（打开 / 选了几个 / 每个文件的处理结果），
/// 真出问题从日志一眼看出断在哪一环，不用再靠猜。
enum FileImport {

    /// 认哪些类型：常见容器 + 常见封装都放进来，最后 `.data` 兜底，
    /// 免得 mkv / ts 这类在系统里没有统一 UTType 的文件在选择器里是灰的、点不动。
    /// 真正的把关在 `LocalVault.absorb`（按扩展名判，不认的会明说「不是视频格式」）。
    static var contentTypes: [UTType] {
        var t: [UTType] = [.movie, .mpeg4Movie, .quickTimeMovie, .video, .mpeg2TransportStream]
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

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.modalPresentationStyle = .formSheet

        let del = PickerDelegate(completion: completion)
        picker.delegate = del
        // delegate 是 weak，不 retain 的话回调还没来就被回收 —— 这正好也是「点了没反应」的一种。
        objc_setAssociatedObject(picker, pickerDelegateKey, del, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        Diag.shared.add("本地影片 · 打开文件选择器")
        top.present(picker, animated: true)
    }

    /// 关联对象用的 key。用一块固定内存地址，不用 `&静态变量` —— 那种写法在
    /// 某些 Swift 版本上会报 "address of property required"，编译期就过不去。
    private static let pickerDelegateKey = UnsafeRawPointer(UnsafeMutablePointer<UInt8>.allocate(capacity: 1))
}

private final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
    private let completion: ([URL]) -> Void
    init(completion: @escaping ([URL]) -> Void) { self.completion = completion }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        Diag.shared.add("本地影片 · 选中 \(urls.count) 个文件")
        for u in urls.prefix(3) {
            Diag.shared.add("本地影片 · 选了 \(u.lastPathComponent)（\(u.pathExtension.lowercased())）")
        }
        completion(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        Diag.shared.add("本地影片 · 选择器取消了")
        // 取消也回调一次空数组：按钮那边靠它复位，不然取消一次就再也点不动了。
        completion([])
    }
}
