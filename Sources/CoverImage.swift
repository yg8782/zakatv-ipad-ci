import Foundation
import UIKit
import ImageIO

/// 包内封面图的统一加载口（1.10.135 / 186）
///
/// **为什么要单开这一层**
///
/// 用户从 1.10.13x 起一直说「成人A片区封面全是重复和错误」。数据这头是干净的
/// （A 区 1169 台里只有 11 台共用同一张图、包内 1039 张 ag_ 只有 9 张内容重复、
/// 每张图的宽高和格子比例也对得上），所以不是配错图。
///
/// 真机上的毛病是**内存**：以前每张封面都是 `UIImage(contentsOfFile:)`，
/// 620×1060 的 JPEG 一解码就是 620×1060×4 ≈ 2.6MB，而 A 区三千多张图随着滚动
/// 一张张往上涨，没有一个地方回收 —— iOS 内存吃紧就开始丢图、复用旧图，
/// 屏幕上看到的就是「一张图反复出现 / 张冠李戴」。而旧的两列布局一屏才十来张，
/// 用户滚两下就爆，所以他一直说「什么都没改」。
///
/// 这里做三件事：
/// 1. **按显示需要降采样**：`CGImageSourceCreateThumbnailAtIndex` 直接解出小图，
///    不再把原图整张解到内存（封面墙 1060px 够用，列表 380px 就够）。
/// 2. **NSCache 限总字节**（默认 96MB）：超过就自动淘汰最老的，永远不会一路涨到 OOM。
/// 3. **同一张图只解一次**：`bundleSize()` 之类反复调用的地方也不再重复读盘。
enum CoverImage {

    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 96 * 1024 * 1024
        c.countLimit = 600
        return c
    }()

    /// 封面墙卡片：竖版 620×1060、横版 500×336，长边 1060 足够，一行档也不糊
    static let wallPixel: CGFloat = 1060
    /// 列表缩略图 92×122pt，@3x 也就 276×366
    static let listPixel: CGFloat = 380

    static var dirs: [String] { ["covers_a", "covers_cn", "covers_mav"] }

    /// 从包里取（`covers_a` / `covers_cn` / `covers_mav` 三个目录依次找）
    static func bundled(_ file: String, maxPixel: CGFloat) -> UIImage? {
        let key = "\(Int(maxPixel))|\(file)" as NSString
        if let hit = cache.object(forKey: key) { return hit }

        let ns = file as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        for dir in dirs {
            guard let url = Bundle.main.url(forResource: base, withExtension: ext, subdirectory: dir),
                  let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { continue }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { continue }
            let img = UIImage(cgImage: cg)
            cache.setObject(img, forKey: key, cost: cg.bytesPerRow * cg.height)
            return img
        }
        return nil
    }

    /// 这张封面图的真实宽高比（宽/高）；包里没有就 nil
    static func aspect(_ file: String) -> CGFloat? {
        let ns = file as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        for dir in dirs {
            guard let url = Bundle.main.url(forResource: base, withExtension: ext, subdirectory: dir),
                  let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
                  let h = props[kCGImagePropertyPixelHeight] as? CGFloat,
                  w > 0, h > 0 else { continue }
            return w / h
        }
        return nil
    }
}
