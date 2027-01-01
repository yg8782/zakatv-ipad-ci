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

    /// 把 115 清单的换行统一成 `\n`。
    ///
    /// **2026-12-27 真机 113 日志的铁证**：同一份双档 master，本机实测 596 字节（CRLF），
    /// 真机中继取回 591 字节 —— 差的正好是 5 个字节，而这份 master 恰好 5 行
    /// （`#EXTM3U` / 两条 `#EXT-X-STREAM-INF` / 两条地址）。
    /// 也就是说 115 有时用 **CR(0x0D)** 单独换行，`\r\n` 少了一个 `\n` 就是 5 字节。
    ///
    /// 而 Swift 的 `split(separator: "\n")` 遇到纯 CR 只得到**一整行**，
    /// `#EXT-X-STREAM-INF` 不在行首 → 解析不出档位 → 整份好 master 被判成
    /// 「只有 #EXTM3U 的空壳」，两条候选连着重取也没用（112/113 两版都是这么死的）。
    ///
    /// 所有 115 清单（master / 子清单）在解析前都必须先过这里。
    static func normalize(_ text: String) -> String {
        guard text.contains("\r") else { return text }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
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

    /// 从 115 的 HLS 清单地址里取出 pickcode。
    ///
    /// `https://115.com/api/video/m3u8/<pickcode>.m3u8` —— 中继只有地址，
    /// 拿它对「这部片要不要 4K」这件事（见 `want4K(for:)`）。
    static func pickcode(from url: String) -> String? {
        guard let r = url.range(of: "/api/video/m3u8/") else { return nil }
        var s = String(url[r.upperBound...])
        if let q = s.firstIndex(where: { $0 == "?" || $0 == "/" || $0 == "#" }) {
            s = String(s[..<q])
        }
        if s.lowercased().hasSuffix(".m3u8") { s = String(s.dropLast(5)) }
        return s.count >= 8 ? s : nil
    }

    /// 这条 115 地址该走 4K 档还是 1080 档。
    ///
    /// 三件事按这个顺序判：
    /// 1. 全局开关 `Prefs.cloud4K` 开着 → 所有 115 片都 4K（老行为不变）
    /// 2. 清单里这一部标了 4K（pickcode 在 `Prefs.pick4Ks` 名单里）→ 只给它 4K
    /// 3. 其余一律 1080
    static func want4K(for url: String) -> Bool {
        // **2027-01-01（184）：单片 4K 名单停用，只认设置里的总开关。**
        //
        // 真机 183 日志里唯一播不出来的 115 片，全是「这部片指定 4K 档」那几条：
        // 4K 子清单的分片单张 8~10MB，而内核是串行取片、一片下完才要下一片，
        // iPad 上取一片就要好几秒 —— 缓冲一空就 reconnect，表现就是「点了黑屏 /
        // 播两下就停」。1080 那档单张 2~4MB，同样的网络能连播。
        //
        // 用户真正要的是「点开能播」，不是「一定要 4K」。想看 4K 就在设置里
        // 明着打开「走 4K 档」，他自己知道代价；默认一律 1080，别再拿名单偷偷抬档。
        return Prefs.cloud4K
    }

    /// 把一个 HLS master 清单裁到「只留一档」。
    ///
    /// **为什么要在中继这一层裁，而不是靠内核的 `hls-bitrate`**：
    /// 115 的 master 固定两档 —— `BANDWIDTH=7500000 / RESOLUTION=3840x2160`（BD）
    /// 和 `BANDWIDTH=3000000 / RESOLUTION=1920x1080`（UD）。内核设的是 `hls-bitrate=max`，
    /// 只要两档都在，它必然挑 4K：单条流要 8~10Mbps，网一抖就缓冲。
    /// 而 `hls-bitrate` 的数值语义（挑「最接近」还是「不超过」）在 mpv 各版本上并不完全一样，
    /// 靠它去暗改反而不可控。这里直接从清单里把高码率那档**拿掉**，
    /// 内核只看到一条 variant，选无可选 —— 行为是确定的。
    ///
    /// 只对主清单（带 `#EXT-X-STREAM-INF`）动手；普通媒体清单原样返回。
    /// 裁完一条都不剩（源站只给了一档、或者格式怪）就原样返回，绝不把清单弄空。
    static func pickVariant(_ text: String, want4K: Bool) -> String {
        let t0 = normalize(text)
        guard !want4K else { return t0 }
        let lines = t0.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) else { return t0 }

        struct Variant { let tagIndex: Int; let urlIndex: Int; let height: Int; let bandwidth: Int }
        var variants: [Variant] = []
        var i = 0
        while i < lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("#EXT-X-STREAM-INF") {
                var j = i + 1
                while j < lines.count, lines[j].trimmingCharacters(in: .whitespaces).isEmpty { j += 1 }
                if j < lines.count {
                    let u = lines[j].trimmingCharacters(in: .whitespaces)
                    if !u.isEmpty, !u.hasPrefix("#") {
                        variants.append(Variant(tagIndex: i, urlIndex: j,
                                                height: resolutionHeight(t),
                                                bandwidth: attributeInt(t, "BANDWIDTH")))
                        i = j
                    }
                }
            }
            i += 1
        }
        guard variants.count > 1 else { return t0 }

        // 低的那档：先比竖屏像素（1080 就是 1080），再比带宽兜底
        let keep = variants.min { a, b in
            if a.height != b.height { return a.height < b.height }
            return a.bandwidth < b.bandwidth
        }
        guard let keep else { return t0 }

        var out: [String] = []
        for (idx, line) in lines.enumerated() {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("#EXT-X-STREAM-INF") {
                if idx == keep.tagIndex { out.append(line) }
                continue
            }
            if variants.contains(where: { $0.urlIndex == idx }) {
                if idx == keep.urlIndex { out.append(line) }
                continue
            }
            // 帧率版（I-FRAME）也会带一档 4K 的 URI，留着没意义
            if t.hasPrefix("#EXT-X-I-FRAME-STREAM-INF") { continue }
            out.append(line)
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// 从 115 的 master 里挑出「这一版要播的那一档」的子清单地址。
    ///
    /// 返回 nil = 这份东西不是 master（里面没有 `#EXT-X-STREAM-INF`）。
    ///
    /// **为什么由中继自己挑、自己再去取（1.10.62 / 113）**：
    /// 112 的真机日志里，中继把内核要的 master 判成「空」之后 `302` 交回内核直连，
    /// 而内核手里只有 `http-header-fields` 那点东西 —— 115 的 CDN 认 Cookie + 115 UA，
    /// 内核直连一律 `HTTP error 403 Forbidden`，那条候选就等于被主动送去失败。
    /// master 与子清单必须全程在中继里带登录态走完，内核只该看到一份普通媒体清单。
    /// 档位列表：**按偏好排好序**（want4K 时从高到低，否则从低到高）。
    ///
    /// 中继拿它一档一档试：最高档这一下被源站挡了（403/404），还能退到下一档，
    /// 不至于把整部片判死 —— 155 之前就是「只挑一档、挡了就只记日志」。
    static func orderedVariants(_ text: String, want4K: Bool) -> [String] {
        let t0 = normalize(text)
        let lines = t0.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        struct V { let url: String; let height: Int; let bandwidth: Int }
        var vs: [V] = []
        var i = 0
        while i < lines.count {
            let tag = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if tag.hasPrefix("#EXT-X-STREAM-INF") {
                var j = i + 1
                while j < lines.count,
                      lines[j].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { j += 1 }
                if j < lines.count {
                    let cand = lines[j].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cand.isEmpty, !cand.hasPrefix("#") {
                        vs.append(V(url: cand,
                                    height: resolutionHeight(tag),
                                    bandwidth: attributeInt(tag, "BANDWIDTH")))
                        i = j
                    }
                }
            }
            i += 1
        }
        // 换行彻底认不出来时（整份挤成一行 / CR 被上游吃掉）——直接从全文里捞地址，别再判空壳。
        guard !vs.isEmpty else {
            return scanVariants(t0, want4K: want4K).map { [$0] } ?? []
        }
        // 高的是 3840x2160(BD)、低的是 1920x1080(UD)；高度一样就比带宽
        let sorted = vs.sorted { a, b in
            if a.height != b.height { return want4K ? a.height > b.height : a.height < b.height }
            return want4K ? a.bandwidth > b.bandwidth : a.bandwidth < b.bandwidth
        }
        var seen = Set<String>()
        return sorted.map { $0.url }.filter { seen.insert($0).inserted }
    }

    static func bestVariant(_ text: String, want4K: Bool) -> String? {
        orderedVariants(text, want4K: want4K).first
    }

    /// 兜底：换行不标准时，从全文里直接捞 `https://....m3u8` 地址挑一档。
    ///
    /// 115 的 master 就那两条地址（`..._3840.m3u8` / `..._1920.m3u8`，都带签名），
    /// 换行再怪，这两个地址本身是完整的 —— 与其把好清单判成空壳去重取，不如就地认出来。
    private static func scanVariants(_ text: String, want4K: Bool) -> String? {
        let pat = "https?://[^\\s\"'<>]+?\\.m3u8[^\\s\"'<>]*"
        guard let re = try? NSRegularExpression(pattern: pat) else { return nil }
        let ns = text as NSString
        let hits = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
        var seen = Set<String>()
        var uniq: [String] = []
        for u in hits where !seen.contains(u) {
            seen.insert(u)
            uniq.append(u)
        }
        guard !uniq.isEmpty else { return nil }
        if uniq.count == 1 { return uniq[0] }
        let tall = uniq.filter { $0.contains("_3840") || $0.contains("_2160") }
        let low = uniq.filter { $0.contains("_1920") || $0.contains("_1080") }
        return want4K ? (tall.first ?? uniq.first) : (low.first ?? uniq.first)
    }

    /// 从 `RESOLUTION=1920x1080` 里取高度；没有就给一个很大的数（排到最后）
    private static func resolutionHeight(_ tag: String) -> Int {
        guard let r = tag.range(of: "RESOLUTION=") else { return Int.max }
        let rest = tag[r.upperBound...]
        let val = rest.prefix { $0 != "," && $0 != " " }
        let parts = val.split(separator: "x")
        guard parts.count == 2, let h = Int(parts[1]) else {
            return Int.max
        }
        return h
    }

    private static func attributeInt(_ tag: String, _ name: String) -> Int {
        guard let r = tag.range(of: "\(name)=") else { return 0 }
        let rest = tag[r.upperBound...]
        let val = rest.prefix { $0 != "," && $0 != " " }
        return Int(val) ?? 0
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
                // **画质档由中继裁**（2026-12-27 起）：115 的转码 master 里本来就带
                // `RESOLUTION=3840x2160`（7.5Mbps）和 `RESOLUTION=1920x1080`（3Mbps）两档，
                // 默认把 4K 那档从清单里拿掉、只留 1080 —— 播放端选无可选，网速压力小；
                // 设置里打开「走 4K 档」才把两档都给内核（见 `pickVariant`）。
                // 所以原档只留作兜底：万一哪天 115 放行了，它自然轮得上。
                if !video.isEmpty {
                    out.append(video)
                }
                // **原档候选已摘除（2026-12-27 真机 113 实测）**：连中继带 Cookie 代取都回
                // `115 整片转发中断 · HTTP 403 · 已送 0 字节`，这条线路 115 侧就是不放行；
                // 留着它每次点开都要白等一轮 403 再跳下一条（真机日志里约 1.4 秒）。
                // 要 4K 就切设置里的 4K 档走转码那条（master 里的 3840x2160 档）。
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
        // 自检必须验「用户实际会播的那一档」：默认走 1080P 时就去验 1080，
        // 否则自检报的是 4K 能播、用户点的却是 1080，两边对不上。
        let playable = pickVariant(body1, want4K: Prefs.cloud4K)
        let variants = playable.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("http") }
        let names = playable.components(separatedBy: "\n")
            .filter { $0.contains("NAME=") }
            .compactMap { $0.components(separatedBy: "NAME=").last }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"\r ")) }
        lines.append("① 清单 200 · \(names.isEmpty ? "单档" : names.joined(separator: " / ")) · 走 \(Prefs.cloud4K ? "4K" : "1080P")")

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
        lines.append("② 子清单 200 · \(segCount) 片")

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
        lines.append("→ 这条链能播（\(Prefs.cloud4K ? "4K" : "1080P") 档，拖进度也行）")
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

    /// 这一部片在 115 那边的**自己那张缩略图**（1.10.104 / 155）。
    ///
    /// 女优区那批片是直接挂 115 网盘的，文件名是「厂牌 年 月 日 演员」、**没有番号**，
    /// 拿番号去 DMM/官网找封面永远对不上号，包里只能给一张 `fill_*.jpg` 占位图 ——
    /// 同一张被十几部片共用，用户看到就是「封面全是重复」。
    /// 115 自己是有每部片的海报帧的：`webapi` 回来的 `thumb_url` 就是它（4K/1080P 共用一条）。
    static func thumbURL(_ pickcode: String, seconds: TimeInterval = 10) async -> String? {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pc.count >= 6 else { return nil }
        let uidPart = uid.components(separatedBy: "_").first ?? uid
        guard let u = URL(string: "https://webapi.115.com/files/video?pickcode=\(pc)&user_id=\(uidPart)")
        else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = seconds
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let t = obj["thumb_url"] as? String, t.hasPrefix("http") else { return nil }
        // 156：`thumb_url` 指向的图床 static.115.com 已经整个注销了（Cloudflare / AliDNS 都是 NXDOMAIN），
        // 115 自己的 webapi 还在回这个死域名。直接认掉，别让进区自愈去为一个不存在的域名排队等超时。
        if t.contains("static.115.com") { return nil }
        return t
    }

    /// 把 115 那张缩略图下回来（图床认 UA + Referer；只认真 JPEG、太小的一律当没取到）
    static func thumbData(_ urlStr: String, seconds: TimeInterval = 20) async -> Data? {
        guard let u = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = seconds
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { return nil }
        guard data.count > 3000, data.count > 3 else { return nil }
        let b = [UInt8](data.prefix(3))
        guard b == [0xFF, 0xD8, 0xFF] else { return nil }
        return data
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
