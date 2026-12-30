import Foundation
import AVFoundation
import UIKit

/// 从 115 云盘的转码清单里**抽一帧**当封面（1.10.106 / 157）。
///
/// 为什么走到这一步，把死掉的三条路先记清楚：
/// 1. **DMM / 官网海报**：这批片子在 115 里就是「厂牌 年 月 日 演员」的名字，**没有番号**，
///    拿名字去对官方图永远对不上号（`CoverHeal` 走 DMM 那条只对日本片有番号的管用）。
/// 2. **115 自己的 `thumb_url`**：`webapi` 还在回这个字段，可它指向的图床
///    `static.115.com` 已经**全球注销**（Cloudflare / AliDNS 都是 NXDOMAIN），整条死。
/// 3. **构建期抽帧**：部署机 / 云端机的出口 IP 被 115 当机房拦，清单都取不到（155 那步 1323 张 0 成功）。
///
/// 剩下的只有一条：**在用户自己的设备上、用 App 内置的 115 登录态、从这一部自己的转码清单抽第一帧**。
/// 走的还是用户自己家的网，115 眼里这是一台正常在看片的 115Browser，不拦。
///
/// 两条取法（先直接、后中继）：
/// - ① `AVURLAsset` 直接对 115 的 `m3u8`，用 `AVURLAssetHTTPHeaderFieldsKey` 把
///   Cookie / UA / Referer 带上去（115 的清单没 Cookie 就是 403）。
/// - ② 直连被挡就走**本机中继**：`PlaylistRelay.wrap` 换成 `127.0.0.1` 的地址，
///   上游由中继带着 Cookie/UA 去连，清单里的分片地址中继也会一起改写 —— 这条路真机上已经
///   在给播放器用了，等于把「能播的那条链」原样借来抽一帧。
///
/// 抽的时刻不是 0 秒：0 秒经常是黑场 / 片头字卡。取 12%~15% 处，再退几次；
/// 抽到的帧还要过一道「不是纯色」的检查（黑屏、纯白、大片同色的字卡都不当封面）。
enum CoverFrame {

    /// 一帧 JPEG（720 以内），抽不到回 nil。
    static func from115(pickcode: String) async -> Data? {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pc.count >= 8, let hs = C115.hlsURL(pc), let direct = URL(string: hs) else { return nil }

        // ① 直接带 115 的头上清单
        let hf = ["User-Agent": C115.ua,
                  "Referer": "https://115.com/",
                  "Cookie": C115.cookie]
        if let d = await grab(direct, headers: hf) { return d }

        // ② 借本机中继那条已经跑通的链
        let wrapped = PlaylistRelay.shared.wrap(hs)
        if wrapped != hs, let relayed = URL(string: wrapped) {
            if let d = await grab(relayed, headers: nil) { return d }
        }

        // ③ 最后一条：**自己把清单和分片下回来**，拼成本机临时文件再抽。
        //    前两条都靠 AVFoundation 自己去请求——它带的是它自己的 UA，115 的子清单/分片
        //    只认清单里那个签过名的 UA，撞上就 403。这条用的是我们自己的 URLSession（带 115 的头上），
        //    分片落盘之后抽帧就不再涉及网络了。慢一点，但它是唯一不看 AVFoundation 脸色的一条。
        return await grabFromSegments(hs)
    }

    // MARK: - 自己下分片再抽（兜底那条）

    private static func grabFromSegments(_ hs: String) async -> Data? {
        guard let (raw, _) = await fetchText(hs) else { return nil }
        var text = C115.normalize(raw)
        var base = URL(string: hs)

        // master → 取第一档子清单
        if text.contains("#EXT-X-STREAM-INF") {
            let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = lines.first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
                  let v = absolute(first, base: base),
                  let (raw2, b2) = await fetchText(v) else { return nil }
            text = C115.normalize(raw2)
            base = b2 ?? URL(string: v)
        }
        guard text.contains("#EXTINF") else { return nil }

        // fMP4 分片要先下 init（#EXT-X-MAP）
        var parts: [Data] = []
        if let r = text.range(of: "#EXT-X-MAP:URI=\"") {
            let rest = text[r.upperBound...]
            if let q = rest.firstIndex(of: "\""),
               let u = absolute(String(rest[..<q]), base: base),
               let d = await fetchData(u), d.count > 200 { parts.append(d) }
        }
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let seg = lines.first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
              let segURL = absolute(seg, base: base),
              let segData = await fetchData(segURL), segData.count > 20000 else { return nil }
        parts.append(segData)
        // 一片太短（有的源一片只有一两秒）就再拿一片，抽帧才有内容可选
        if segData.count < 600_000, lines.count > 1 {
            if let i = lines.firstIndex(of: seg), i + 1 < lines.count {
                let next = lines[(i + 1)...].first { !$0.isEmpty && !$0.hasPrefix("#") }
                if let n = next, let u = absolute(n, base: base), let d = await fetchData(u) {
                    parts.append(d)
                }
            }
        }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("coverframe_\(UUID().uuidString).ts")
        let blob = parts.reduce(into: Data()) { $0.append($1) }
        guard blob.count > 20000, (try? blob.write(to: tmp)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: tmp) }

        let asset = AVURLAsset(url: tmp, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 720, height: 720)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        var dur: Double = 0
        if let d = try? await asset.load(.duration) {
            let s = CMTimeGetSeconds(d); if s.isFinite, s > 0 { dur = s }
        }
        let times: [Double] = dur > 2 ? [dur * 0.5, min(1.5, dur * 0.8)] : [0.5]
        for t in times {
            guard let r = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)) else { continue }
            guard r.image.width >= 200, isPicture(r.image) else { continue }
            if let d = UIImage(cgImage: r.image).jpegData(compressionQuality: 0.82), d.count > 3000 {
                return d
            }
        }
        return nil
    }

    private static func fetchText(_ url: String) async -> (String, URL?)? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 15
        req.setValue(C115.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        req.setValue(C115.cookie, forHTTPHeaderField: "Cookie")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (200..<300).contains((resp as? HTTPURLResponse)?.statusCode ?? 0),
              let s = String(data: data, encoding: .utf8), s.contains("#EXTM3U") else { return nil }
        return (s, resp.url)
    }

    private static func fetchData(_ url: String) async -> Data? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 20
        req.setValue(C115.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        req.setValue(C115.cookie, forHTTPHeaderField: "Cookie")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (200..<300).contains((resp as? HTTPURLResponse)?.statusCode ?? 0) else { return nil }
        return data
    }

    /// 清单里的相对地址拼成绝对地址
    private static func absolute(_ s: String, base: URL?) -> String? {
        if s.hasPrefix("http") { return s }
        guard let base, let scheme = base.scheme, let host = base.host else { return nil }
        if s.hasPrefix("/") { return "\(scheme)://\(host)\(s)" }
        let dir = base.absoluteString.components(separatedBy: "/").dropLast().joined(separator: "/")
        return "\(dir)/\(s)"
    }

    /// 对一条 HLS 地址抽帧，逐个时刻试，直到拿到一张「有画面」的。
    private static func grab(_ url: URL, headers: [String: String]?) async -> Data? {
        var opts: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: false]
        if let headers { opts["AVURLAssetHTTPHeaderFieldsKey"] = headers }
        let asset = AVURLAsset(url: url, options: opts)

        var dur: Double = 0
        if let d = try? await asset.load(.duration) {
            let s = CMTimeGetSeconds(d)
            if s.isFinite, s > 0 { dur = s }
        }

        // 时刻表：先按比例挑「有内容」的位置，再兜几个固定点
        var times: [Double] = []
        if dur > 12 {
            times.append(min(max(dur * 0.15, 8), 120))
            times.append(min(max(dur * 0.45, 8), 300))
            times.append(min(max(dur * 0.75, 8), 600))
        }
        times.append(contentsOf: [20, 45, 8])

        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 720, height: 720)
        // 容差放宽：封面不需要精确到帧，放宽之后 VBV 不用解到那一帧，快很多
        gen.requestedTimeToleranceBefore = CMTime(seconds: 4, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 4, preferredTimescale: 600)

        for t in times {
            guard let r = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)) else { continue }
            let cg = r.image
            guard cg.width >= 200, cg.height >= 100 else { continue }
            guard isPicture(cg) else { continue }
            if let data = UIImage(cgImage: cg).jpegData(compressionQuality: 0.82), data.count > 3000 {
                return data
            }
        }
        return nil
    }

    /// 这一帧是不是「有画面」：缩到 32×18 灰度，平均值和标准差都得在合理区间。
    /// 黑场（均值 < 18）、纯白字卡（均值 > 246）、大片同色（标准差 < 10）都不算。
    private static func isPicture(_ cg: CGImage) -> Bool {
        let w = 32, h = 18
        var buf = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let vals = buf.map { Double($0) }
        let mean = vals.reduce(0, +) / Double(vals.count)
        if mean < 18 || mean > 246 { return false }
        let varr = vals.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(vals.count)
        return varr.squareRoot() >= 10
    }
}
