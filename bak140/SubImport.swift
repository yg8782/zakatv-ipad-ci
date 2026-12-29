import Foundation

/// 订阅导入：把用户机场订阅里的 ss 节点读进来，跟内置那 9 个一起参与
/// 「体检 / 挑顺序 / 走隧道」。
///
/// 为什么必须有：内置表是写死的 9 个（台湾1~5 / 香港1·3 / 日本1 / 美国1），
/// 用户机场里其它节点（更多台湾、新加坡、韩国、德国…）在 App 里**根本不存在**，
/// 体检当然只测得到 9 个 —— 这不是体检漏了，是节点表只有这么多。
///
/// 只收 Shadowsocks + `chacha20-ietf-poly1305`：隧道层就是这套 AEAD
/// （见 Tunnel.swift 的 SsAEAD），aes-256-gcm / vmess / trojan / ssr 进来也连不上，
/// 所以如实跳过去并计数，不往里塞连不上的假节点。
enum SubImport {

    static let storeKey = "sub.nodes.v1"

    struct Item: Codable {
        var host: String
        var port: Int
        var label: String
        var password: String
    }

    private static let lock = NSLock()
    private static var cache: [Item]?

    static var items: [Item] {
        lock.lock(); defer { lock.unlock() }
        if let c = cache { return c }
        guard let d = UserDefaults.standard.data(forKey: storeKey),
              let a = try? JSONDecoder().decode([Item].self, from: d) else {
            cache = []
            return []
        }
        cache = a
        return a
    }

    static var nodes: [SsNode] {
        items.compactMap {
            guard $0.port > 0, $0.port <= 65535 else { return nil }
            return SsNode(host: $0.host, port: UInt16($0.port), label: $0.label, password: $0.password)
        }
    }

    static func save(_ a: [Item]) {
        let capped = Array(a.prefix(300))
        if let d = try? JSONEncoder().encode(capped) {
            UserDefaults.standard.set(d, forKey: storeKey)
        }
        lock.lock(); cache = capped; lock.unlock()
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: storeKey)
        lock.lock(); cache = []; lock.unlock()
    }

    /// 拉订阅 → 解码 → 解析 ss:// → 落盘。done 给一句人话结果。
    static func pull(_ raw: String, done: @escaping (String) -> Void) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { done("先粘订阅链接（或 ss:// / base64 节点文本）"); return }

        let low = text.lowercased()
        if low.hasPrefix("http://") || low.hasPrefix("https://") {
            guard let u = URL(string: text) else { done("链接格式不对"); return }
            var req = URLRequest(url: u)
            req.timeoutInterval = 25
            req.setValue("ZakaTV/1.10", forHTTPHeaderField: "User-Agent")
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            URLSession.shared.dataTask(with: req) { data, resp, err in
                var msg = ""
                if let d = data, !d.isEmpty {
                    msg = ingest(d)
                } else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    msg = "拉订阅失败（\(code > 0 ? "HTTP \(code)" : (err?.localizedDescription ?? "没拿到内容"))）"
                }
                DispatchQueue.main.async { done(msg) }
            }.resume()
            return
        }
        done(ingest(Data(text.utf8)))
    }

    /// 订阅内容可能是：明文 ss:// 列表 / 整段 base64 / 带 BOM 的文本。
    static func ingest(_ data: Data) -> String {
        var text = String(data: data, encoding: .utf8) ?? ""
        text = text.replacingOccurrences(of: "\u{feff}", with: "")
        if !text.contains("://") {
            if let d = Data(base64Encoded: pad(text)), let t = String(data: d, encoding: .utf8) {
                text = t
            }
        }
        return ingestText(text)
    }

    static func ingestText(_ text: String) -> String {
        var merged = items
        // 内置表里已有的不算「新增」：现在整份订阅已经内置，导入同一份不该翻倍
        var seen = Set(merged.map { "\($0.host):\($0.port)" })
        for n in SsPool.builtin { seen.insert("\(n.host.lowercased()):\(n.port)") }
        var labels = Set(merged.map { $0.label })
        var added = 0, dup = 0, bad = 0, other = 0

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let low = line.lowercased()
            guard low.hasPrefix("ss://") else {
                if low.contains("vmess://") || low.contains("vless://")
                    || low.contains("trojan://") || low.contains("ssr://")
                    || low.contains("hysteria") || low.contains("tuic://") { other += 1 }
                continue
            }
            // 带插件的 ss（obfs / v2ray-plugin）隧道层不实现插件握手，进来也是连不上，跳过不塞假节点
            if low.contains("plugin=") { other += 1; continue }
            guard let n = parseSS(line) else { bad += 1; continue }
            let m = n.method.lowercased()
            guard m == "chacha20-ietf-poly1305" || m == "chacha20-poly1305" else { other += 1; continue }
            let k = "\(n.host):\(n.port)"
            if seen.contains(k) { dup += 1; continue }
            seen.insert(k)
            var label = n.label.isEmpty ? n.host : n.label
            if labels.contains(label) {
                var i = 2
                while labels.contains("\(label) #\(i)") { i += 1 }
                label = "\(label) #\(i)"
            }
            labels.insert(label)
            merged.append(Item(host: n.host, port: Int(n.port), label: label, password: n.password))
            added += 1
        }

        save(merged)
        var msg = "订阅节点：新增 \(added) 个 · 现在可用 \(merged.count) 个（内置 9 个另算）"
        if dup > 0 { msg += " · 重复 \(dup)" }
        if other > 0 { msg += " · 跳过 \(other) 个非 ss/chacha20（隧道连不上，不往里塞假节点）" }
        if bad > 0 { msg += " · 解析失败 \(bad)" }
        if added == 0 && dup > 0 { msg += " · 这些节点已经内置在 App 里了，不用再导" }
        return msg
    }

    // MARK: - ss:// 解析

    /// SIP002：`ss://base64(method:password)@host:port/?plugin=…#tag`
    /// 旧格式：`ss://base64(method:password@host:port)#tag`
    static func parseSS(_ raw: String)
        -> (host: String, port: UInt16, method: String, password: String, label: String)? {
        var body = raw
        if let r = body.range(of: "ss://", options: .caseInsensitive) {
            body = String(body[r.upperBound...])
        }
        var label = ""
        if let h = body.firstIndex(of: "#") {
            label = String(body[body.index(after: h)...]).removingPercentEncoding
                ?? String(body[body.index(after: h)...])
            body = String(body[..<h])
        }
        if let q = body.firstIndex(of: "?") { body = String(body[..<q]) }
        body = body.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        var userinfo = ""
        var hostport = ""
        if let at = body.lastIndex(of: "@") {
            userinfo = String(body[..<at])
            hostport = String(body[body.index(after: at)...])
        } else if let d = Data(base64Encoded: pad(body)),
                  let s = String(data: d, encoding: .utf8),
                  let at = s.lastIndex(of: "@") {
            userinfo = String(s[..<at])
            hostport = String(s[s.index(after: at)...])
        } else {
            return nil
        }

        var method = ""
        var password = ""
        if let d = Data(base64Encoded: pad(userinfo)),
           let s = String(data: d, encoding: .utf8), s.contains(":") {
            let p = s.split(separator: ":", maxSplits: 1)
            method = String(p[0])
            password = p.count > 1 ? String(p[1]) : ""
        } else if userinfo.contains(":") {
            let p = userinfo.split(separator: ":", maxSplits: 1)
            method = String(p[0])
            password = p.count > 1 ? String(p[1]) : ""
        }
        guard !method.isEmpty, !password.isEmpty else { return nil }

        guard let colon = hostport.lastIndex(of: ":"),
              let port = UInt16(hostport[hostport.index(after: colon)...]) else { return nil }
        let host = String(hostport[..<colon])
        guard !host.isEmpty else { return nil }
        return (host, port, method, password, label.isEmpty ? host : label)
    }

    /// base64url → 标准 base64，并补齐 padding。
    static func pad(_ s: String) -> String {
        var t = s
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: " ", with: "")
        t = t.replacingOccurrences(of: "=", with: "")
        let r = t.count % 4
        if r == 1 { return "" }
        if r > 1 { t += String(repeating: "=", count: 4 - r) }
        return t
    }
}
