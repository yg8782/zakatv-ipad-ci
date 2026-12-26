import Foundation

/// 115 云盘点播。
///
/// 登录态直接内置在包里（这个号是用户自己的），装上就能播，不用每次再登。
/// 播放不走 CDN 直链（那个要 Cookie 且对大于一定体积的文件不给），而是走 115 自己的
/// HLS：`https://115.com/api/video/m3u8/<pickcode>.m3u8`，带 Cookie + 115 的 UA 才回 200。
/// 好处是：进去就是 1080P 自适应档，可以在 4K 原档没转码前先播着，也不占本机空间。
enum C115 {
    static let uid = "84678387_A1_1798266030"
    static let cid = "e177dbcac926c18ca4a483e0e71f9585"
    static let seid = "f8dabe77478577ade9255443ff41eab423b895fa73b89002050753b88a2167e73d9a35984d9832c7433df5222b35084018d08fbe41dc0a0338d96bc6"
    static let kid = "8809f3d59c658d140389b87ef244fc06"

    static let cookie = "UID=\(uid); CID=\(cid); SEID=\(seid); KID=\(kid)"
    /// 115 对它自己的接口和 CDN 都认这个 UA，换了就 403。
    static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36 115Browser/27.0.6.3"

    /// 交给播放内核的请求头（115 那条地址没 Cookie 就是 403）。
    static var headerFields: String {
        "User-Agent: \(ua),Referer: https://115.com/,Cookie: \(cookie)"
    }

    /// 清单里写 `c115:<pickcode>`，这里换成 115 的 HLS 清单地址。
    static func hlsURL(_ pickcode: String) -> String? {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pc.count >= 8, pc.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return "https://115.com/api/video/m3u8/\(pc).m3u8"
    }

    static func isCloudHost(_ url: String) -> Bool {
        url.contains("115.com") || url.contains("115cdn.net")
    }

    /// 向 115 要这个 pickcode 的播放信息：原档直链（4K，能拖进度）优先，
    /// 没有原档才退它自己的转码清单（1080P，起播快但不吃 4K）。
    /// 这个接口只要 Cookie + user_id，不用签名，客户端直接调得通。
    static func playURLs(pickcode: String, seconds: TimeInterval = 10) async -> [String] {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pc.count >= 8 else { return [] }
        var out: [String] = []
        let uidPart = uid.components(separatedBy: "_").first ?? uid
        if let u = URL(string: "https://webapi.115.com/files/video?pickcode=\(pc)&user_id=\(uidPart)") {
            var req = URLRequest(url: u)
            req.timeoutInterval = seconds
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
            req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
            if let (data, _) = try? await URLSession.shared.data(for: req),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let origin = (root["origin_file_url"] as? String) ?? ""
                let video = (root["video_url"] as? String) ?? ""
                let status = (root["file_status"] as? Int) ?? 0
                // **顺序：转码清单在前，原档 CDN 直链退到最后（2026-12-26 实测）。**
                //
                // `origin_file_url`（cdnfhnfile.115.com 那种带 `t=/u=/s=/d=` 签名的地址）
                // 目前对任何请求头组合都回 403：带 Cookie + 115 UA、iPad UA、纯 Chrome、
                // 不带 Range、加 Origin/Referer、HEAD 全试过，一律 403；真机 15:00 那份日志
                // 也是「内核直连上游 → HTTP error 403 Forbidden」。把它排第一，等于每次点开
                // 都先白等一轮 403 再跳下一条。
                //
                // **4K 不靠这条原档直链**：115 的转码清单 master 里本身就带
                // `RESOLUTION=3840x2160` 档（实测 ffprobe 拉出 3840x2160 h264 24fps），
                // 而 Player 早设了 `hls-bitrate = max`，会直接选最高那档 → 看到的就是 4K。
                // 所以原档只留作兜底：万一哪天 115 放行了，它自然轮得上。
                if !video.isEmpty {
                    out.append(video)
                }
                if !origin.isEmpty {
                    out.append(origin)
                }
                if out.isEmpty, status == 1 {
                    // 还在转码：转码清单这个地址是固定的，先把清单给它，转好就能播
                    if let h = hlsURL(pc) { out.append(h) }
                }
            }
        }
        if out.isEmpty, let h = hlsURL(pc) { out.append(h) }
        return out
    }

    /// 自检：真把「清单 → 子清单 → 首片」这条链走一遍。
    ///
    /// 以前只验 master 一个 200 就报「登录态有效」，可真机播不出来时
    /// 光看这一行分不清是清单 403、子清单 403 还是分片 403 —— 三种病因两种药。
    /// 现在逐段报：断在哪一段，一看就知道是登录态的事、UA 的事，还是文件本身在转码。
    static func probe(pickcode: String, seconds: TimeInterval = 12) async -> String {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pc.isEmpty, let hs = hlsURL(pc) else {
            return "没有可用的云盘条目"
        }
        var lines: [String] = []

        // ① master：认 Cookie（没 Cookie 必 403）
        guard let (c1, body1) = await fetch(hs, seconds: seconds) else {
            return "① 取清单没通 · 连不上 115"
        }
        if c1 == 403 {
            return "① 取清单 403 · 登录态过期了（重登一次，把 UID/CID/SEID/KID 换新）"
        }
        guard c1 == 200, body1.contains("#EXTM3U") else {
            return "① 取清单 HTTP \(c1) · 回来的不是清单"
        }
        let variants = body1.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("http") }
        let names = body1.components(separatedBy: "\n")
            .filter { $0.contains("NAME=") }
            .compactMap { $0.components(separatedBy: "NAME=").last }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"\r ")) }
        lines.append("① 清单 200 · \(names.isEmpty ? "单档" : names.joined(separator: " / "))")

        guard let firstVariant = variants.first else {
            lines.append("② 没有子清单（可能是单档直出，直接播）")
            lines.append("→ 这条链能播")
            return lines.joined(separator: "\n")
        }

        // ② 子清单：认 Cookie + UA（子地址里带着 `se=u,ua` 的 UA 签名）
        guard let (c2, body2) = await fetch(firstVariant, seconds: seconds) else {
            lines.append("② 子清单连不上")
            return lines.joined(separator: "\n")
        }
        if c2 == 403 {
            lines.append("② 子清单 403 · UA 签名对不上（这一层只认发清单时那个 UA）")
            return lines.joined(separator: "\n")
        }
        let segCount = body2.components(separatedBy: "\n").filter { $0.contains("#EXTINF") }.count
        guard c2 == 200, segCount > 0 else {
            lines.append("② 子清单 HTTP \(c2) · 里面没有分片")
            return lines.joined(separator: "\n")
        }
        lines.append("② 4K 子清单 200 · \(segCount) 片")

        // ③ 首片：认 UA（这一层连 Cookie 都不看）
        let baseURL = URL(string: firstVariant)
        let segLine = body2.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") } ?? ""
        let segURL: String
        if segLine.hasPrefix("http") {
            segURL = segLine
        } else if segLine.hasPrefix("/"), let b = baseURL,
                  let scheme = b.scheme, let host = b.host {
            segURL = "\(scheme)://\(host)\(segLine)"
        } else {
            segURL = firstVariant.replacingOccurrences(of: firstVariant.split(separator: "/").last.map(String.init) ?? "", with: segLine)
        }
        guard !segURL.isEmpty, let (c3, got) = await fetchHead(segURL, seconds: seconds) else {
            lines.append("③ 首片连不上")
            return lines.joined(separator: "\n")
        }
        if c3 == 403 {
            lines.append("③ 首片 403 · UA 不对（分片这一层只认 UA）")
            return lines.joined(separator: "\n")
        }
        guard c3 == 200 || c3 == 206, got > 0 else {
            lines.append("③ 首片 HTTP \(c3) · 没字节")
            return lines.joined(separator: "\n")
        }
        lines.append("③ 首片 200 · \(String(format: "%.2f", Double(got) / 1048576)) MB")
        lines.append("→ 这条链能播（4K 档在，拖进度也行）")
        return lines.joined(separator: "\n")
    }

    private static func fetch(_ url: String, seconds: TimeInterval) async -> (Int, String)? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = seconds
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, String(data: data, encoding: .utf8) ?? "")
    }

    /// 只取前 64KB：验「这一片能不能拿到字节」，不用为一个自检白下 1MB。
    private static func fetchHead(_ url: String, seconds: TimeInterval) async -> (Int, Int)? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = seconds
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data.count)
    }
}
