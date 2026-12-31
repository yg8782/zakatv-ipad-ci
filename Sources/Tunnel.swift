import Foundation
import Darwin
import CryptoKit

// MARK: - 节点池
//
// 用户自己的机场（只有必须走境外的台才用：YouTube 直播那批）。
// 为什么不给其它区用：实测同一批分片，直连 6.8~12 Mbps，走节点只剩 0.4~4.8 Mbps ——
// 走代理对境外的普通源是减速不是加速。只有 googlevideo 这种「家里物理到不了」的才必须走。

struct SsNode {
    let host: String
    let port: UInt16
    let label: String
    /// 这个节点自己的密码：内置 9 个共用机房账号；订阅导入的节点按 ss:// 里自带的密码走。
    var password: String = SsPool.password
}

enum SsPool {
    static let password = "bba532be-4cb6-4dfd-9d10-4035335e8532"
    static let method = "chacha20-ietf-poly1305"

    /// 内置那 9 个节点（同一个机房账号）。体检 / 挑顺序用的是 `nodes`：
    /// 内置 + 用户订阅导入的全部节点。
    static let builtin: [SsNode] = [
        SsNode(host: "tw1.network-cdn-gw-yd.net", port: 46611, label: "台湾-Basic-BGP-01"),
        SsNode(host: "tw02.network-cdn-gw-yd.net", port: 46612, label: "台湾-Basic-BGP-02"),
        SsNode(host: "tw03.network-cdn-gw-yd.net", port: 46613, label: "台湾-Pro家宽-01"),
        SsNode(host: "tw04.network-cdn-gw-yd.net", port: 46614, label: "台湾-Pro家宽-02"),
        SsNode(host: "tw05.network-cdn-gw-yd.net", port: 46615, label: "台湾-Pro家宽-03"),
        SsNode(host: "hkp1.network-cdn-gw-yd.net", port: 49911, label: "香港-Pro专线-01"),
        SsNode(host: "hkp2.network-cdn-gw-yd.net", port: 49912, label: "香港-Pro专线-02"),
        SsNode(host: "hkp3.network-cdn-gw-yd.net", port: 49913, label: "香港-Pro专线-03"),
        SsNode(host: "hkp4.network-cdn-gw-yd.net", port: 49904, label: "香港-Pro专线-04"),
        SsNode(host: "hkp5.network-cdn-gw-yd.net", port: 49905, label: "香港-Pro专线-05"),
        SsNode(host: "hkp6.network-cdn-gw-yd.net", port: 48017, label: "香港-Pro家宽-06"),
        SsNode(host: "hkp07.network-cdn-gw-yd.net", port: 49083, label: "香港-Pro家宽-07"),
        SsNode(host: "hkp8.network-cdn-gw-yd.net", port: 48018, label: "香港-Pro家宽-08"),
        SsNode(host: "hkp9.network-cdn-gw-yd.net", port: 48019, label: "香港-Pro家宽-09"),
        SsNode(host: "hkp11.network-cdn-gw-yd.net", port: 48020, label: "香港-Pro家宽-10"),
        SsNode(host: "jp01.network-cdn-gw-yd.net", port: 48821, label: "日本-Basic-BGP-01"),
        SsNode(host: "jp3.network-cdn-gw-yd.net", port: 48803, label: "日本-Pro家宽-01"),
        SsNode(host: "jp04.network-cdn-gw-yd.net", port: 48804, label: "日本-Pro家宽-02"),
        SsNode(host: "jp05.network-cdn-gw-yd.net", port: 48805, label: "日本-Pro家宽-03"),
        SsNode(host: "kr01.network-cdn-gw-yd.net", port: 41117, label: "韩国-EIPL-Pro专线-"),
        SsNode(host: "kr03.network-cdn-gw-yd.net", port: 36220, label: "韩国-IEPL-Basic专线-"),
        SsNode(host: "sgp01.network-cdn-gw-yd.net", port: 45106, label: "新加坡-IEPL-Basic专线-01"),
        SsNode(host: "sgp02.network-cdn-gw-yd.net", port: 45107, label: "新加坡-IEPL-Pro专线-01线路"),
        SsNode(host: "sgp3.network-cdn-gw-yd.net", port: 45108, label: "新加坡-IEPL-Pro专线-02线路"),
        SsNode(host: "sgp4.network-cdn-gw-yd.net", port: 45109, label: "新加坡-IEPL-Pro专线-03线路"),
        SsNode(host: "sgp05.network-cdn-gw-yd.net", port: 45511, label: "新加坡-IEPL-Pro专线-04线路"),
        SsNode(host: "us06.network-cdn-gw-yd.net", port: 43101, label: "美国-Basic-01"),
        SsNode(host: "us07.network-cdn-gw-yd.net", port: 43201, label: "美国-Basic-02"),
        SsNode(host: "us08.network-cdn-gw-yd.net", port: 43207, label: "美国-Basic-03"),
        SsNode(host: "us9.network-cdn-gw-yd.net", port: 43203, label: "美国-Basic直连-01三网优化线路"),
        SsNode(host: "us10.network-cdn-gw-yd.net", port: 43205, label: "美国-Basic直连-02三网优化线路"),
        SsNode(host: "us01.network-cdn-gw-yd.net", port: 44111, label: "美国-IEPL-Pro专线-01专用线路"),
        SsNode(host: "us02.network-cdn-gw-yd.net", port: 44412, label: "美国-IEPL-Pro专线-02专用线路"),
        SsNode(host: "us03.network-cdn-gw-yd.net", port: 44413, label: "美国-IEPL-Pro专线-03专用线路"),
        SsNode(host: "us04.network-cdn-gw-yd.net", port: 44414, label: "美国-IEPL-Pro专线-04专用线路"),
        SsNode(host: "us05.network-cdn-gw-yd.net", port: 44415, label: "美国-IEPL-Pro专线-05专用线路"),
        SsNode(host: "usp01.network-cdn-gw-yd.net", port: 44416, label: "美国-Pro直连-06三网优化线路"),
        SsNode(host: "usp02.network-cdn-gw-yd.net", port: 44417, label: "美国-Pro直连-07三网优化线路"),
        SsNode(host: "usp03.network-cdn-gw-yd.net", port: 44418, label: "美国-Pro直连-08三网优化线路"),
        SsNode(host: "usp04.network-cdn-gw-yd.net", port: 44419, label: "美国-Pro直连-09三网优化线路"),
        SsNode(host: "usp05.network-cdn-gw-yd.net", port: 44411, label: "美国-Pro直连-10三网优化线路"),
        SsNode(host: "hk3.network-cdn-gw-yd.net", port: 21388, label: "hk3"),
        SsNode(host: "es01.network-cdn-gw-yd.net", port: 50001, label: "俄罗斯-IEPL-Pro专线-01"),
        SsNode(host: "ca.network-cdn-gw-yd.net", port: 20007, label: "加拿大-IEPL-Pro专线-01"),
        SsNode(host: "in01.network-cdn-gw-yd.net", port: 43304, label: "印度-IEPL-Pro专线-01"),
        SsNode(host: "tr03.network-cdn-gw-yd.net", port: 36222, label: "土耳其-IEPL-Pro专线-01"),
        SsNode(host: "fl.network-cdn-gw-yd.net", port: 43302, label: "巴西-IEPL-Pro专线-01"),
        SsNode(host: "brd.network-cdn-gw-yd.net", port: 41118, label: "德国-IEPL-Pro专线-01"),
        SsNode(host: "it.network-cdn-gw-yd.net", port: 21386, label: "意大利-IEPL-Pro专线01"),
        SsNode(host: "fr.network-cdn-gw-yd.net", port: 21384, label: "法国-IEPL-Pro专线-01"),
        SsNode(host: "tk.network-cdn-gw-yd.net", port: 41116, label: "泰国-IEPL-Pro专线-01"),
        SsNode(host: "au.network-cdn-gw-yd.net", port: 21383, label: "澳大利亚-IEPL-Pro专线-01"),
        SsNode(host: "uks1.network-cdn-gw-yd.net", port: 10014, label: "英国-IEPL-Basic专线-01"),
        SsNode(host: "uks2.network-cdn-gw-yd.net", port: 10015, label: "英国-IEPL-Pro专线-02"),
        SsNode(host: "ph.network-cdn-gw-yd.net", port: 21385, label: "菲律宾-IEPL-Pro专线-01"),
        SsNode(host: "vn01.network-cdn-gw-yd.net", port: 20011, label: "越南-IEPL-Basic专线-01"),
        SsNode(host: "vn02.network-cdn-gw-yd.net", port: 20002, label: "越南-IEPL-Pro专线-02"),
        SsNode(host: "at01.network-cdn-gw-yd.net", port: 50004, label: "阿根廷-IEPL-Pro专线-01"),
        SsNode(host: "mas.network-cdn-gw-yd.net", port: 43305, label: "马来西亚-IEPL-Pro专线-01"),
        SsNode(host: "mas1.network-cdn-gw-yd.net", port: 43307, label: "马来西亚-IEPL-Pro专线-02"),
    ]

    /// 真正参与体检 / 走隧道的节点表 = 内置 9 个 + 订阅导入的（见 SubImport）。
    static var nodes: [SsNode] { builtin + SubImport.nodes }

    /// 按目标主机挑节点顺序（2026-12-24 逐节点实测，同一片记 bytes / 秒）。
    ///
    /// YouTube 分片（googlevideo 1.79MB）：tw1 1.84 ≈ tw2 1.82 ≈ tw4 1.82 ≈ hk3 1.81 ≈ hk1 1.75 > tw3 1.49 MB/s
    /// 台湾龙华（Cloudflare 8.fast.hidns.vip 1.62MB / 4 秒一片 = 至少 3.2Mbps）：
    ///   hk1 **2.17MB/s** > hk3 1.68 >> tw2 0.65 > tw4 0.59 > tw3 0.46 > tw1 0.13
    /// 也就是说：YouTube 随便挑台湾都够，但龙华在台湾3 上只有 3.65Mbps，擦着 3.2Mbps 的线走高跷，
    /// 台湾1 更是只有 1Mbps（必欠载）。所以强制出境的主机按「主机是谁」分两套顺序，别一锅端。
    static func order(forHost host: String) -> [SsNode] {
        order(forHost: host, preferTaiwan: false, preferWest: false)
    }

    static func order(forHost host: String, preferTaiwan: Bool) -> [SsNode] {
        order(forHost: host, preferTaiwan: preferTaiwan, preferWest: false)
    }

    /// 欧美源（荷兰 / 斯洛伐克 / 美国）：亚洲出口经常**直接拿不到数据**。
    ///
    /// 2026-12-25 实测（同一毫秒、同一地址两套出口）：
    ///   2k.tstvs.com（荷兰 origin）    亚洲出口 403 → 非亚洲出口 200，20 秒 8.4MB
    ///   primep2.tv（芝加哥）           亚洲出口 403 → 非亚洲出口 200，20 秒 11.0MB
    ///   88.212.7.x（斯洛伐克 VIXEN）   两边都 200，不需要节点
    /// 也就是说这不是「快慢」问题，是「拿不拿得到」。而节点池里唯一非亚洲出口是
    /// 美国1，原来排在最后（顺序按香港优先），等于把欧美台往被拒的那条路上送。
    /// 所以这类主机：美国1 → 日本1 → 香港 → 台湾。
    /// 只认台湾来源的目标主机：台湾节点必须排最前。
    ///
    /// 实测（1.10.18/69 真机日志）：125.227.210.55 走香港1/香港3，SOCKS 握手成功、
    /// CONNECT 也成功，但上游一个字节都不给 —— 这台只对台湾 IP 开口。
    /// 香港节点比台湾快 30ms 也没用：快而拿不到数据等于零。
    /// 节点按地区分层：0 台湾 / 1 香港 / 2 日本 / 3 新加坡·韩国 / 4 美国 / 5 其它。
    /// 内置表现在是整份订阅（60 个），写死 label 名单已经没意义了，所以按地区排。
    static func tier(_ n: SsNode) -> Int {
        let l = n.label
        if l.contains("台湾") || l.lowercased().hasPrefix("tw") { return 0 }
        if l.contains("香港") || l.lowercased().hasPrefix("hk") { return 1 }
        if l.contains("日本") || l.lowercased().hasPrefix("jp") { return 2 }
        if l.contains("新加坡") || l.contains("韩国") || l.lowercased().hasPrefix("sg") || l.lowercased().hasPrefix("kr") { return 3 }
        if l.contains("美国") || l.lowercased().hasPrefix("us") { return 4 }
        return 5
    }

    /// 按地区顺序重排（同层内保持内置表顺序），tiers 是「先试哪一层」的顺序。
    private static func arrange(_ tiers: [Int]) -> [SsNode] {
        let all = nodes
        var out: [SsNode] = []
        for t in tiers {
            for n in all where tier(n) == t { out.append(n) }
        }
        for n in all where !out.contains(where: { $0.host == n.host && $0.port == n.port }) { out.append(n) }
        return out
    }

    /// 按目标主机挑节点顺序。
    ///
    /// 2026-12-25：内置表从 9 个扩到整份订阅 60 个（用户要求「全部内置」），
    /// 所以这里从「写死 label 顺序」改成「按地区分层」：
    ///   台湾面板只对台湾 IP 开口 → 台湾层先；欧美面板对亚洲出口 403 → 美国/日本先；
    ///   其它（大陆源/国际源）香港、台湾打头。
    static func order(forHost host: String, preferTaiwan: Bool, preferWest: Bool) -> [SsNode] {
        let h = host.lowercased()
        let isYT = h.contains("googlevideo") || h.contains("youtube") || h.contains("ytimg") || h.contains("ggpht")
        if preferTaiwan { return arrange([0, 1, 2, 3, 4, 5]) }
        if preferWest { return arrange([4, 2, 1, 0, 3, 5]) }
        if isYT { return arrange([0, 4, 1, 2, 3, 5]) }
        return arrange([1, 0, 2, 4, 3, 5])
    }

    /// 节点域名走阿里云 GTM，公共 DNS 常常只回 CNAME（要 ECS 才有 A 记录）。
    /// 域名解析不出来时直接打这个实测通的入口，端口照节点自己的。
    static let fallbackIP = "82.38.81.14"
}

// MARK: - Shadowsocks 协议（chacha20-ietf-poly1305）

enum SsCrypto {
    /// EVP_BytesToKey(MD5)：D_i = MD5(D_{i-1} + password)，取 32 字节
    static func masterKey(_ password: String) -> SymmetricKey {
        let pw = Data(password.utf8)
        var out = Data()
        var prev = Data()
        while out.count < 32 {
            var h = Insecure.MD5()
            h.update(data: prev)
            h.update(data: pw)
            prev = Data(h.finalize())
            out.append(prev)
        }
        return SymmetricKey(data: Data(out.prefix(32)))
    }

    /// HKDF-SHA1(master, salt, "ss-subkey") → 32 字节会话子密钥
    static func subkey(_ master: SymmetricKey, salt: Data) -> SymmetricKey {
        HKDF<Insecure.SHA1>.deriveKey(inputKeyMaterial: master,
                                      salt: salt,
                                      info: Data("ss-subkey".utf8),
                                      outputByteCount: 32)
    }
}

/// 一个方向的 AEAD 流：nonce 是 12 字节小端计数器，每加解密一块 +1
final class SsAEAD {
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    init(key: SymmetricKey) { self.key = key }

    private func nextNonce() -> ChaChaPoly.Nonce? {
        var bytes = [UInt8](repeating: 0, count: 12)
        var c = counter
        for i in 0..<8 {
            bytes[i] = UInt8(c & 0xff)
            c >>= 8
        }
        counter += 1
        return try? ChaChaPoly.Nonce(data: Data(bytes))
    }

    func seal(_ plain: Data) -> Data? {
        guard let n = nextNonce() else { return nil }
        guard let box = try? ChaChaPoly.seal(plain, using: key, nonce: n) else { return nil }
        return box.ciphertext + box.tag
    }

    func open(_ blob: Data) -> Data? {
        guard blob.count >= 16, let n = nextNonce() else { return nil }
        let ct = Data(blob.prefix(blob.count - 16))
        let tag = Data(blob.suffix(16))
        guard let box = try? ChaChaPoly.SealedBox(nonce: n, ciphertext: ct, tag: tag) else { return nil }
        return try? ChaChaPoly.open(box, using: key)
    }
}

/// 发送方向：首包 = salt，之后每块 = [2字节长度加密][数据加密]
final class SsWriter {
    private let salt: Data
    private let aead: SsAEAD

    init(password: String) {
        var s = Data()
        var g = SystemRandomNumberGenerator()
        for _ in 0..<32 { s.append(UInt8.random(in: 0...255, using: &g)) }
        salt = s
        aead = SsAEAD(key: SsCrypto.subkey(SsCrypto.masterKey(password), salt: s))
    }

    /// 首包：salt + 加密后的目标地址（ATYP + 地址 + 端口）
    func handshake(_ target: Data) -> Data {
        var out = salt
        out.append(encode(target))
        return out
    }

    func encode(_ data: Data) -> Data {
        var out = Data()
        var i = 0
        while i < data.count {
            let end = min(i + 0x3FFF, data.count)
            let chunk = Data(data[i..<end])
            var lenBE = UInt16(chunk.count).bigEndian
            let lenData = Data(bytes: &lenBE, count: 2)
            if let e = aead.seal(lenData) { out.append(e) }
            if let e = aead.seal(chunk) { out.append(e) }
            i = end
        }
        return out
    }
}

/// 接收方向：先取 32 字节 salt，之后按 [长度][数据] 逐块解
final class SsReader {
    private let master: SymmetricKey
    private var aead: SsAEAD?
    private var buf = Data()
    private var pendingLen: Int?

    init(password: String) { master = SsCrypto.masterKey(password) }

    func feed(_ d: Data) -> Data {
        buf.append(d)
        var out = Data()

        if aead == nil {
            guard buf.count >= 32 else { return out }
            let salt = Data(buf.prefix(32))
            buf.removeFirst(32)
            aead = SsAEAD(key: SsCrypto.subkey(master, salt: salt))
        }
        guard let a = aead else { return out }

        while true {
            if pendingLen == nil {
                guard buf.count >= 18 else { break }
                let head = Data(buf.prefix(18))
                buf.removeFirst(18)
                guard let ld = a.open(head), ld.count == 2 else { break }
                pendingLen = Int(ld[ld.startIndex]) << 8 | Int(ld[ld.startIndex + 1])
            }
            guard let n = pendingLen else { break }
            guard buf.count >= n + 16 else { break }
            let blob = Data(buf.prefix(n + 16))
            buf.removeFirst(n + 16)
            pendingLen = nil
            guard let p = a.open(blob) else { break }
            out.append(p)
        }
        return out
    }
}

// MARK: - 阻塞 socket 小工具

enum SsIO {
    static func setNoSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// 给节点连接设一个读超时：这条节点一条字节都不回时，别让桥一直挂着。
    /// 30 秒：龙华那种 3.2MB 一片、节点 1.3MB/s 要 2.4 秒，留够余量又不会无限等。
    static func setReadTimeout(_ fd: Int32, _ seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func writeAll(_ fd: Int32, _ d: Data) -> Bool {
        if d.isEmpty { return true }
        var off = 0
        return d.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while off < raw.count {
                let n = send(fd, base + off, raw.count - off, 0)
                if n > 0 { off += n; continue }
                if n < 0 && errno == EINTR { continue }
                return false
            }
            return true
        }
    }

    static func readSome(_ fd: Int32, max: Int = 65536) -> Data? {
        var b = [UInt8](repeating: 0, count: max)
        while true {
            let n = recv(fd, &b, max, 0)
            if n > 0 { return Data(b[0..<n]) }
            if n == 0 { return nil }
            if errno == EINTR { continue }
            return nil
        }
    }

    static func readExactly(_ fd: Int32, _ n: Int) -> Data? {
        if n <= 0 { return Data() }
        var out = Data()
        while out.count < n {
            guard let d = readSome(fd, max: n - out.count) else { return nil }
            out.append(d)
        }
        return out
    }

    /// 带超时的 connect（非阻塞 + poll）：节点挂了不拖住整条隧道
    static func connect(_ host: String, _ port: UInt16, timeout: Double) -> Int32? {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM,
                             ai_protocol: IPPROTO_TCP, ai_addrlen: 0, ai_canonname: nil,
                             ai_addr: nil, ai_next: nil)
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let first = list else { return nil }
        defer { freeaddrinfo(first) }

        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let ai = cur {
            let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
            if fd >= 0 {
                setNoSigPipe(fd)
                let flags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                let rc = Darwin.connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen)
                if rc == 0 {
                    _ = fcntl(fd, F_SETFL, flags)
                    return fd
                }
                if errno == EINPROGRESS {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&pfd, 1, Int32(max(0.2, timeout) * 1000)) > 0 {
                        var err: Int32 = 0
                        var len = socklen_t(MemoryLayout<Int32>.size)
                        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
                        if err == 0 {
                            _ = fcntl(fd, F_SETFL, flags)
                            return fd
                        }
                    }
                }
                close(fd)
            }
            cur = ai.pointee.ai_next
        }
        return nil
    }
}

// MARK: - 本地 SOCKS5 隧道
//
// 为什么走「本地 SOCKS5 + 系统网络栈」而不是自己写 TLS：
// iOS 的 URLSession 支持 connectionProxyDictionary，把它的出口指到这里的 127.0.0.1，
// TLS / HTTP2 / 重定向全交给系统，我们只管 SOCKS5 → Shadowsocks 这一段。
// 播放器那边一行都不用改：它拉的还是本机中继，中继去拉 googlevideo 时才走隧道。

final class Tunnel {
    static let shared = Tunnel()

    private(set) var port: UInt16 = 0
    private var listenFD: Int32 = -1
    /// 连不上的节点：2 分钟内不再白等它的 3 秒握手（连不上就排到最后，不是永久拉黑）。
    private var badUntil: [String: Date] = [:]
    /// 同一节点「TCP 通了、握手成功、目标一个字节都不给」的连续次数（1.10.109 / 160）。
    /// 连续 3 次就认定是节点坏了，拉黑 2 小时（见 bridge 里那段说明）。
    private var deadHits: [String: Int] = [:]
    /// googlevideo 专用：同一节点连续「一个字节都没给」的片数（成功一片就清零）。
    /// 170：硬钉出口是为了不换 IP，但节点真死了必须能出来 —— 连丢 3 片就解除钉住。
    private var gvStalls: [String: Int] = [:]
    /// 「这一场该重签了」的时间戳（解钉时写，播放器取一次就清）。
    /// googlevideo 的直链是按签发时的出口签的：换了出口就必须重新签一条，
    /// 不重签的话新出口拿旧签名，分片照样不认。
    private var gvResignAt: Date = .distantPast
    /// 各节点实测握手延迟（秒，取两次里小的）。开机扫一轮，之后每 5 分钟重扫。
    private var nodeLatency: [String: Double] = [:]
    private var sweepAt: Date = .distantPast

    // MARK: 出口 IP（googlevideo 会话钉死）2026-12-25
    //
    // googlevideo 直链里带着 `/ip/185.150.190.92/` —— 那一场直播的**所有分片只认签发时的出口 IP**。
    // 我们的节点是按延迟挑的（日志里一会儿台湾1、一会儿香港1），分片落到别的出口就是 403：
    // 用户日志 07:46:45「分片取不到，退回直连 · rr3---sn-…」→ 中继 Error loading first segment →
    // 断流 → 重新问网关，白白烧掉 28 秒。
    //
    // 所以：从直链里读出那个 IP，整条会话（清单 + 分片）只走出口 IP 相同的节点。
    private var sessionEgress: String?
    private var sessionEgressAt = Date.distantPast
    private var egressByNode: [String: String] = [:]
    private var egressProbedAt: Date = .distantPast

    // MARK: - googlevideo 会话出口粘性（1.10.110 / 161）
    //
    // 160 真机日志把这条拍得很清楚：清单和分片落到了**两个不同节点**上。
    //   21:50:05  隧道 · 台湾-Basic-BGP-01 · manifest.googlevideo.com
    //   21:51:05  隧道 · 台湾-Pro家宽-01   · rr2---sn-2op5q5-5u.googlevideo.com
    //   21:51:24  分片取不到，退回直连 · rr2---sn-2op5q5-5u.googlevideo.com · 310
    // 分片是被清单那一次连接「带上去」的：同一场直播的清单和分片必须同一个出口，
    // 换了出口 googlevideo 直接把连接掐掉（内核报 CFNetwork 310），中继只能 302 退回直连。
    //
    // 原来的 `pinnedFirst` 是按直链里 `/ip/185.150.190.92/` 去比对节点出口 IP ——
    // 那个 IP 是签发服务自己的出口，不是我们节点的，`egressByNode` 永远匹配不上，
    // 于是每个 host 各按延迟各挑一次，两个 host 必然是两条出口。
    // 现在换成**按会话粘住节点**：一旦某个节点给 googlevideo 通上了，这一场就跟着它走；
    // 它被拉黑/不可用时照旧降级到别的节点（不会因为粘住而卡死）。
    private var stickyLabel: String?
    private var stickyAt = Date.distantPast

    /// 从 googlevideo 直链里记下这条会话钉住的出口 IP。
    func noteEgress(from url: String) {
        guard url.lowercased().contains("googlevideo.com") else { return }
        guard let r = url.range(of: "/ip/") else { return }
        let rest = url[r.upperBound...]
        guard let end = rest.firstIndex(of: "/") else { return }
        let ip = String(rest[..<end])
        guard !ip.isEmpty, ip.count < 64 else { return }
        lock.lock()
        if sessionEgress != ip { egressProbedAt = .distantPast }
        sessionEgress = ip
        sessionEgressAt = Date()
        lock.unlock()
    }

    /// 穿过某个节点问一次自己的出口 IP（Cloudflare trace 回一行 `ip=`）。
    private func egressVia(_ node: SsNode) -> String? {
        var fd = SsIO.connect(node.host, node.port, timeout: 2.0)
        if fd == nil { fd = SsIO.connect(SsPool.fallbackIP, node.port, timeout: 2.0) }
        guard let conn = fd else { return nil }
        defer { close(conn) }
        let host = "cp.cloudflare.com"
        var target = Data([3])
        let hb = Data(host.utf8)
        target.append(UInt8(hb.count)); target.append(hb)
        target.append(0); target.append(80)
        let w = SsWriter(password: node.password)
        let rd = SsReader(password: node.password)
        guard SsIO.writeAll(conn, w.handshake(target)) else { return nil }
        let req = "GET /cdn-cgi/trace HTTP/1.0\r\nHost: \(host)\r\nUser-Agent: ZakaTV\r\n\r\n"
        guard SsIO.writeAll(conn, w.encode(Data(req.utf8))) else { return nil }
        var buf = Data()
        for _ in 0..<8 {
            var pfd = pollfd(fd: conn, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 1500) > 0 else { break }
            guard let d = SsIO.readSome(conn) else { break }
            buf.append(rd.feed(d))
            if buf.count > 2048 { break }
        }
        guard let text = String(data: buf, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("ip=") {
            let v = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty { return v }
        }
        return nil
    }

    /// 后台把每个节点的出口 IP 学一遍（同一个节点的出口是固定的）。
    /// 只在「有 googlevideo 会话」且超过 15 分钟没学时跑，绝不挡播放。
    func sweepEgress() {
        lock.lock()
        let stale = Date().timeIntervalSince(egressProbedAt) > 900
        let need = sessionEgress != nil && stale
        if need { egressProbedAt = Date() }
        lock.unlock()
        guard need else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let me = self else { return }
            for node in SsPool.nodes {
                guard let ip = me.egressVia(node) else { continue }
                me.lock.lock(); me.egressByNode[node.label] = ip; me.lock.unlock()
            }
        }
    }

    /// 出口 IP 与这条会话签名一致的节点排到最前（其余保留在后面，连不上时还能兜底）。
    /// 把「这一场已经用通的节点」提到第一位（googlevideo 专用）。
    /// 只提一位，不做硬绑定：该节点被拉黑、或 15 分钟内没再用过，就退回原来的延迟顺序。
    private func stickyFirst(_ nodes: [SsNode], hardPin: Bool = false) -> [SsNode] {
        lock.lock()
        let want = stickyLabel
        let fresh = Date().timeIntervalSince(stickyAt) < 900
        var deadNow = false
        var hits = 0
        if let w = want {
            // `dead` 是 openTunnel 里的局部量，这里只能看类内的 badUntil
            deadNow = (badUntil[w] ?? .distantPast) > Date()
            hits = deadHits[w] ?? 0
        }
        lock.unlock()
        guard let want = want, fresh,
              let hit = nodes.first(where: { $0.label == want }) else { return nodes }
        // **hardPin（googlevideo 专用）：就算它被拉黑了也照样用它。**
        //
        // 2026-12-31 真机日志（东森新闻 / 中天新闻 / 东森综合台）把这条链路拍死了：
        // ```
        // 13:10:22  会话出口钉住 · 台湾-Basic-BGP-01 · manifest.googlevideo.com
        // 13:10:52  隧道 · 台湾-Basic-BGP-01 3 秒没给一个字节（这个节点对这台主机不通，第 1 次）→ 换下一个
        // 13:10:57  会话出口钉住 · 台湾-Pro家宽-01 · rr4---sn-ajab55-5c.googlevideo.com
        // 13:11:17  分片取不到，退回直连 · rr4---… · 发生了SSL错误
        // 13:12:15  Invalid video timestamp: 29.978822 -> 25.012156
        // 13:12:30  音画时间轴已错位，整台重开重新对齐（第 2 次）
        // ```
        // 播放中途换节点 = 换出口 IP，而这条直链是**按签发时的出口 IP 签的**，
        // 新出口拿旧签名 → googlevideo 直接掐连接 → 分片只下了一半
        // （`Stream ends prematurely at 1215608`）→ hls 重开清单 → PTS 退回一片 →
        // 音画错位 → 整台重开 → 重开后又换一次节点 …… 这才是「播一播就卡」的闭环。
        //
        // 所以播放期间宁可让这个节点多试几次（慢一点），也绝不换出口。
        // 逃生门：连着 6 次一个字节都没给，那就是节点真死了，解除钉住换下一个。
        if deadNow && (!hardPin || hits >= 6) { return nodes }
        return [hit] + nodes.filter { $0.label != want }
    }

    /// **172：松开这一场的出口钉住，并把这个节点这次先不用。**
    ///
    /// 171 真机日志（YouTube 那批台）：
    /// ```
    /// 17:30:12  隧道 · 美国-Basic-01 这片没给字节（YouTube 出口已钉住，重试同一出口，第 1 次）
    /// 17:30:14  东森新闻：断流 → 丢掉旧地址重签（第 1/3 次）
    /// 17:30:17  起播 https://manifest.googlevideo.com/...expire/1798730725/ei/hR82a...   ← 和 17:30:06 一模一样
    /// 17:30:24  隧道 · 美国-Basic-01 这片没给字节（…第 1 次）                                ← 同一个节点、同一条路
    /// ```
    /// 「重签」拿回来的地址没变（YouTube 直播签名在有效期内固定），还钉在同一个不干活的节点上，
    /// 所以那三次重签等于什么都没做，`第 1 次` 一直重复。
    ///
    /// 真正能换的是**出口节点**。同时把 `gvStalls` 清零 —— 否则「连丢 3 片自动解钉」那条逃生门
    /// 因为每次重载都从 1 重新数，永远走不到 3。
    func dropEgressPin(reason: String) {
        lock.lock()
        let old = stickyLabel
        stickyLabel = nil
        stickyAt = .distantPast
        sessionEgress = nil
        sessionEgressAt = .distantPast
        if let o = old {
            gvStalls[o] = 0
            deadHits[o] = 0
            // 这个节点这次先排后面（2 分钟），别解钉完又按延迟挑回同一个。
            // 173 日志里 60 秒太短：解钉后下一片又按延迟挑回同一个不给字节的节点。
            badUntil[o] = Date().addingTimeInterval(120)
        }
        // 通知播放器「这一场该重签了」——只换地址不换出口是原地打转，
        // 只换出口不重签则签名和出口对不上，两件事必须一起做。
        gvResignAt = Date()
        lock.unlock()
        if let o = old {
            Diag.shared.add("YouTube 出口 \(o) 这条没数据 → 解钉，换下一个节点（\(reason)）")
        }
    }

    /// 取一次「该重签了」的信号（取完就清）。播放器在卡顿判定里用它提前动作，
    /// 不必等满 12 秒的断流门槛。
    func takeGvResign() -> Bool {
        lock.lock()
        let fresh = Date().timeIntervalSince(gvResignAt) < 30
        gvResignAt = .distantPast
        lock.unlock()
        return fresh
    }

    private func pinnedFirst(_ nodes: [SsNode]) -> [SsNode] {
        lock.lock()
        let want = sessionEgress
        let map = egressByNode
        lock.unlock()
        guard let want = want, !map.isEmpty else { return nodes }
        let match = nodes.filter { map[$0.label] == want }
        guard !match.isEmpty else { return nodes }
        return match + nodes.filter { map[$0.label] != want }
    }
    private let lock = NSLock()
    private var session: URLSession?
    private var started = false

    private init() {
        if let arr = UserDefaults.standard.stringArray(forKey: Self.forcedHostsKey) {
            forcedHosts = Set(arr)
        }
    }

    /// 必须走隧道的地址：YouTube 直播直链与它的分片
    static func isForced(_ url: String) -> Bool {
        let u = url.lowercased()
        return u.contains("googlevideo.com") || u.contains("youtube.com")
            || u.contains("ytimg.com") || u.contains("ggpht.com")
    }

    /// 直连试过、确实不通的主机（本次运行内记住）。
    ///
    /// 为什么需要它：有一类源的域名挂在 Cloudflare 上，而运营商到那几个 CF 边缘 IP 直接
    /// connect 超时 —— 台湾龙华那 7 台（cdn.qd.je / 8.fast.hidns.vip）就是这样：
    /// 源站是活的、分片我这边 5.7MB/s 能拉，用户家里连 TCP 都建不起来。
    /// 这类只能走用户自己的节点，但**只对这台主机**，绝不全局开代理
    /// （其它区实测走节点是减速：直连 6.8~12 Mbps → 节点 0.4~4.8 Mbps）。
    private var forcedHosts: Set<String> = []
    private let hostLock = NSLock()

    /// 落盘：下次启动第一片就走节点，不用再白等一轮直连超时（8 秒 × 每台）。
    private static let forcedHostsKey = "zaka.tunnel.hosts"

    private func persist() {
        UserDefaults.standard.set(Array(forcedHosts), forKey: Self.forcedHostsKey)
    }

    /// 清空强制走隧道的主机表（一次性迁移用：旧版体检写坏的那批结论要能撤掉）
    func resetForcedHosts() {
        hostLock.lock(); forcedHosts.removeAll(); persist(); hostLock.unlock()
    }

    func forceHost(_ host: String) {
        guard !host.isEmpty else { return }
        // 台湾成人那批必须内核直连（修没声音，1.10.70 / 121）：站点 zone_routes 里
        // 还写着 node:…，落地时也会调到这里 —— 一律不生效。
        if AppConfig.isKernelDirectHost(host) { return }
        hostLock.lock(); forcedHosts.insert(host.lowercased()); persist(); hostLock.unlock()
    }

    func releaseHost(_ host: String) {
        guard !host.isEmpty else { return }
        hostLock.lock(); forcedHosts.remove(host.lowercased()); persist(); hostLock.unlock()
    }

    func isForcedHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        if AppConfig.isKernelDirectHost(h) { return false }
        hostLock.lock(); defer { hostLock.unlock() }
        return forcedHosts.contains(h)
    }

    // MARK: - 出口锁（1.10.70 / 121）

    /// 正在播的那台主机锁死走的出口，后台预检不许再改判。
    ///
    /// **120 真机日志实锤**：05:41:41 进 MissAV 区 → 后台预检开始跑；
    /// 05:41:45.870 点开 PRED-895 直连出画面 ✔；05:41:46.416 那个后台预检才去试节点；
    /// 05:41:46.978 预检判「直连不通 → 走节点」，把正在播的这条 c.surrit.com 改判；
    /// 05:41:54 断流。等于自己的预检把正在播的好线掐了。
    /// 所以：起播成功（出画面）就把这台主机的出口定死（直连/走节点），
    /// 有效期 10 分钟或到用户换台；期间预检只记一句提示、**绝不 forceHost/releaseHost**。
    private var egressLocks: [String: (viaTunnel: Bool, at: Date)] = [:]

    func lockEgress(_ host: String, viaTunnel: Bool) {
        guard !host.isEmpty else { return }
        hostLock.lock()
        egressLocks[host.lowercased()] = (viaTunnel, Date())
        hostLock.unlock()
    }

    /// 返回锁定的出口（true=走节点 / false=直连）；没锁或已过期返回 nil
    func lockedEgress(_ host: String?) -> Bool? {
        guard let h = host?.lowercased(), !h.isEmpty else { return nil }
        hostLock.lock(); defer { hostLock.unlock() }
        guard let e = egressLocks[h] else { return nil }
        if Date().timeIntervalSince(e.at) > 600 { egressLocks.removeValue(forKey: h); return nil }
        return e.viaTunnel
    }

    func unlockEgress(_ host: String) {
        guard !host.isEmpty else { return }
        hostLock.lock(); egressLocks.removeValue(forKey: host.lowercased()); hostLock.unlock()
    }

    func unlockAllEgress() {
        hostLock.lock(); egressLocks.removeAll(); hostLock.unlock()
    }

    // MARK: - 预检提示（1.10.70 / 121）

    /// 进区预检只记「这台主机上次直连行不行」的**提示**，不再直接 forceHost / releaseHost。
    ///
    /// 120 日志里那个自相矛盾的场景就是这么来的：后台预检还在跑（直连 + 节点各等几秒），
    /// 用户此时点开已经直连出画面了，预检随后把主机改判成「走节点」，
    /// 正在播的那条线下一跳就被赶去节点 → 200 但不是清单 → 8 秒断流。
    /// 现在预检只写这里（内存、不落盘），真开口播一路成功后才由起播成功那一下定死。
    private var egressHints: [String: Bool] = [:]

    func setEgressHint(_ host: String, viaTunnel: Bool) {
        guard !host.isEmpty else { return }
        hostLock.lock(); egressHints[host.lowercased()] = viaTunnel; hostLock.unlock()
    }

    func egressHint(_ host: String?) -> Bool? {
        guard let h = host?.lowercased(), !h.isEmpty else { return nil }
        hostLock.lock(); defer { hostLock.unlock() }
        return egressHints[h]
    }

    func shouldProxy(_ url: String) -> Bool {
        guard port != 0 else { return false }
        if Tunnel.isForced(url) {
            // 这条地址里写着会话钉住的出口 IP，先记下来（SOCKS 层只看到 host，看不到这个字段）
            noteEgress(from: url)
            return true
        }
        guard let h = URL(string: url)?.host else { return false }
        return isForcedHost(h)
    }

    var proxiedSession: URLSession? {
        lock.lock()
        if let s = session { lock.unlock(); return s }
        let p = port
        lock.unlock()
        guard p != 0 else { return nil }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 10
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.connectionProxyDictionary = [
            "SOCKSEnable": 1,
            "SOCKSProxy": "127.0.0.1",
            "SOCKSPort": Int(p),
        ] as [AnyHashable: Any]

        let s = URLSession(configuration: cfg)
        lock.lock(); session = s; lock.unlock()
        return s
    }

    func start() {
        sweepLatency()
        lock.lock()
        if started { lock.unlock(); return }
        started = true
        lock.unlock()

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            Diag.shared.add("YouTube 隧道：socket 失败")
            return
        }
        SsIO.setNoSigPipe(fd)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let brc = withUnsafePointer(to: &addr) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard brc == 0, listen(fd, 32) == 0 else {
            Diag.shared.add("YouTube 隧道：监听失败（\(errno)）")
            close(fd)
            return
        }

        var bound = sockaddr_in()
        var blen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &blen)
            }
        }
        lock.lock()
        port = UInt16(bigEndian: bound.sin_port)
        listenFD = fd
        let p = port
        lock.unlock()

        Diag.shared.add("YouTube 隧道就绪 · 127.0.0.1:\(p)")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop(fd)
        }
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            var sa = sockaddr()
            var len = socklen_t(MemoryLayout<sockaddr>.size)
            let c = accept(fd, &sa, &len)
            if c < 0 {
                if errno == EINTR { continue }
                break
            }
            SsIO.setNoSigPipe(c)
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.handle(c)
            }
        }
    }

    /// SOCKS5（无认证，仅 CONNECT）
    private func handle(_ fd: Int32) {
        var handed = false
        defer { if !handed { close(fd) } }

        guard let g = SsIO.readExactly(fd, 2), g[0] == 5 else { return }
        let nm = Int(g[1])
        if nm > 0, SsIO.readExactly(fd, nm) == nil { return }
        guard SsIO.writeAll(fd, Data([5, 0])) else { return }

        guard let r = SsIO.readExactly(fd, 4), r[0] == 5, r[1] == 1 else { return }
        let atyp = r[3]
        var target = Data()
        var host = "?"

        switch atyp {
        case 1:
            guard let ip = SsIO.readExactly(fd, 4) else { return }
            target.append(1)
            target.append(ip)
            host = ip.map { String($0) }.joined(separator: ".")
        case 3:
            guard let l = SsIO.readExactly(fd, 1) else { return }
            let n = Int(l[0])
            guard let d = SsIO.readExactly(fd, n) else { return }
            host = String(data: d, encoding: .utf8) ?? "?"
            target.append(3)
            target.append(UInt8(n))
            target.append(d)
        case 4:
            guard let ip = SsIO.readExactly(fd, 16) else { return }
            target.append(4)
            target.append(ip)
        default:
            return
        }

        guard let pb = SsIO.readExactly(fd, 2) else { return }
        target.append(pb)
        // 先回「连上了」，真正的上游延迟由播放器自己的缓冲吸收
        guard SsIO.writeAll(fd, Data([5, 0, 0, 1, 0, 0, 0, 0, 0, 0])) else { return }

        guard let up = openTunnel(target, host: host) else {
            Diag.shared.addThrottled("隧道：节点都连不上（\(host)）", key: "tunnel-fail", seconds: 30)
            return
        }
        handed = true
        bridge(fd: fd, up: up, host: host)
    }

    private struct Upstream {
        let fd: Int32
        let writer: SsWriter
        let reader: SsReader
        let label: String
    }

    /// 体检用：穿这条节点向**真实频道源**发一次请求，量首字节 + 收到的字节数 + HTTP 状态。
    ///
    /// 跟 firstByteVia 的区别：那里打的是 Cloudflare 的 204（只证明节点活着、快），
    /// 这里打的是清单里的真源 —— 只有这样才能分清「这个节点到这个面板通不通、出不出数据」，
    /// 403 / 黑洞 / 半死都会如实落在 (code, bytes, first) 上，不吃「延迟低但拿不到」的亏。
    ///
    /// ⚠️ 2026-12-25 真物体检报告铁证：欧美区 9 个节点全是 0/3 —— **不是节点废，是这里吃源**：
    ///   ① 欧美台的第一个 http 源多半是 `.m3u8` 清单（实测 DORCEL 的那份只有 **426 字节**），
    ///      哪怕节点完全通也永远过不了「bytes > 2000」这道判据；
    ///   ② `2k.tstvs.com:2082` 那类入口回 **302**，真 origin 在 Location 里
    ///      （实测 → `185.245.0.223` 的 `/live/play/<tok>/629248`），不跟跳就是 0 字节。
    /// 两者叠在一起 = 欧美区怎么测都是 0，体检结论直接反向。
    /// 所以这里按「一路走到真分片」打：跟 302（≤2 跳）→ 遇到 m3u8 就取其中第一条真分片
    /// （master 会再取一层变体，≤2 跳）→ 最后返回的是**分片**的 code/bytes，不是清单的。
    /// 体检一次「某种走法 × 某台源」的回执。
    ///
    /// `denied` 与 `noSub` 必须分开：403 是**面板按来源 IP 拒**（换出口能救），
    /// 407 是**账号没订这个频道 / 单连接槽位被占**（换出口救不了，得账号侧开权限）。
    /// `gone`（404/410）又是第三件事：清单拿到了、但里面那条分片上游已经删了 ——
    /// 以前把这种也归进「被面板拒」，于是把好源判死、还去强制走隧道，白忙。
    struct BenchStat {
        var first: Double?
        var bytes = 0
        var code = 0
        var listOK = 0   // 清单拿到过（200/206 且是 #EXTM3U）
        var denied = 0   // 403：面板按 IP 拒
        var noSub = 0    // 407：账号没订 / 槽位被占
        var gone = 0     // 404/410：清单在、分片没了（上游缺片）
    }

    /// `sample` 是这一趟最多取多少字节：
    ///   快筛阶段只取 16KB（只判「这条通道拿不拿得到数据」，耗时短，60 个节点串行也不慢）；
    ///   精测阶段取 400KB（这个量级才量得出真吞吐，32KB 还在 TCP 慢启动里，数字没意义）。
    func benchVia(_ node: SsNode, host: String, port: UInt16, path: String,
                  budget: Double = 6.0, sample: Int = 400_000) -> BenchStat {
        benchWalk(node, host: host, port: port, path: path, budget: budget, sample: sample)
    }

    /// 同一个区、同一台源，**直连**打一遍（结果拿来和每个节点对照：
    /// 才知道这个区到底是直连流畅、还是非走节点不可）。
    func benchDirect(host: String, port: UInt16, path: String,
                     budget: Double = 6.0, sample: Int = 400_000) -> BenchStat {
        benchWalk(nil, host: host, port: port, path: path, budget: budget, sample: sample)
    }

    /// 体检主循环：跟 302 → 遇 m3u8 取真分片 → 返回**分片**的 code/bytes。
    /// node == nil 走直连，其它走这条 SS 隧道；两条路用的是同一套判据。
    private func benchWalk(_ node: SsNode?, host: String, port: UInt16, path: String,
                           budget: Double, sample: Int) -> BenchStat {
        let t0 = Date()
        var st = BenchStat()
        var listOK = 0          // 清单拿到过（200/206）——用来分清「被面板拒」和「源真死」
        var denied = 0          // 403 次数
        var noSub = 0           // 407 次数
        var gone = 0            // 404/410 次数
        var host = host
        var port = port
        var path = path
        var hops = 0
        var last: (code: Int, headers: [String: String], body: Data, first: Double?) = (0, [:], Data(), nil)
        while true {
            let left = budget - Date().timeIntervalSince(t0)
            if left < 1.0 { break }
            let isPlaylistPath = path.lowercased().contains(".m3u8")
            let r = benchOnce(node, host: host, port: port, path: path,
                              wantRange: !isPlaylistPath, sample: sample,
                              budget: left, base: t0)
            last = r
            if r.code == 403 { denied += 1 }
            if r.code == 407 { noSub += 1 }
            if r.code == 404 || r.code == 410 { gone += 1 }
            if (r.code == 200 || r.code == 206), r.body.starts(with: Data("#EXTM3U".utf8)) {
                listOK += 1
            }

            // ① 跳转：跟到真 origin（2k 那类入口）
            if [301, 302, 303, 307, 308].contains(r.code), hops < 2,
               let loc = r.headers["location"],
               let next = Self.benchURL(loc, baseHost: host, basePort: port, basePath: path) {
                host = next.host; port = next.port; path = next.path; hops += 1
                continue
            }

            // ② HLS 清单：取里面**最新一片**真分片（master 就再取一层变体）
            let isList = isPlaylistPath
                || (r.headers["content-type"]?.lowercased().contains("mpegurl") ?? false)
                || r.body.starts(with: Data("#EXTM3U".utf8))
            if isList, (r.code == 200 || r.code == 206), hops < 4,
               let uri = Self.benchFirstURI(in: r.body),
               let next = Self.benchURL(uri, baseHost: host, basePort: port, basePath: path) {
                host = next.host; port = next.port; path = next.path; hops += 1
                continue
            }
            break
        }
        st.first = last.first
        st.bytes = last.body.count
        st.code = last.code
        st.listOK = listOK
        st.denied = denied
        st.noSub = noSub
        st.gone = gone
        return st
    }

    /// 体检的一次 HTTP 往返：穿节点发一条 GET，读满 budget 或对端关连接。
    /// 返回状态码 / 头 / body / 首字节耗时（**相对 base**，这样多跳累计才是真实首字节）。
    /// node == nil 就是**直连**（体检要拿「同一个源：直连 vs 各节点」做对照）。
    private func benchOnce(_ node: SsNode?, host: String, port: UInt16, path: String,
                           wantRange: Bool, sample: Int, budget: Double, base: Date)
        -> (code: Int, headers: [String: String], body: Data, first: Double?) {
        var fd: Int32?
        var writer: SsWriter?
        var reader: SsReader?

        if let n = node {
            fd = SsIO.connect(n.host, n.port, timeout: 2.5)
            if fd == nil { fd = SsIO.connect(SsPool.fallbackIP, n.port, timeout: 2.5) }
            guard let c = fd else { return (0, [:], Data(), nil) }
            SsIO.setNoSigPipe(c)
            var target = Data([3])
            let hb = Data(host.utf8)
            target.append(UInt8(hb.count)); target.append(hb)
            target.append(UInt8(port >> 8)); target.append(UInt8(port & 0xff))
            let w = SsWriter(password: n.password)
            guard SsIO.writeAll(c, w.handshake(target)) else { close(c); return (0, [:], Data(), nil) }
            writer = w
            reader = SsReader(password: n.password)
        } else {
            fd = SsIO.connect(host, port, timeout: 2.5)
            guard let c = fd else { return (0, [:], Data(), nil) }
            SsIO.setNoSigPipe(c)
        }
        guard let conn = fd else { return (0, [:], Data(), nil) }
        defer { close(conn) }

        var req = "GET \(path) HTTP/1.0\r\nHost: \(host)\r\nUser-Agent: ZakaTV\r\n"
            + "Accept: */*\r\nConnection: close\r\n"
        if wantRange { req += "Range: bytes=0-\(sample)\r\n" }
        req += "\r\n"
        let payload = writer?.encode(Data(req.utf8)) ?? Data(req.utf8)
        guard SsIO.writeAll(conn, payload) else { return (0, [:], Data(), nil) }

        SsIO.setReadTimeout(conn, Int(max(2.0, budget)))
        var buf = Data()
        var first: Double?
        while Date().timeIntervalSince(base) < budget {
            guard let chunk = SsIO.readSome(conn, max: 32768), !chunk.isEmpty else { break }
            let plain = reader?.feed(chunk) ?? chunk
            if plain.isEmpty { continue }
            if first == nil { first = Date().timeIntervalSince(base) }
            buf.append(plain)
            if buf.count > sample + 256_000 { break }
        }

        let sep = Data("\r\n\r\n".utf8)
        guard let r = buf.range(of: sep) else { return (0, [:], buf, first) }
        let head = String(data: buf.subdata(in: 0..<r.lowerBound), encoding: .utf8) ?? ""
        var headers: [String: String] = [:]
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            guard let i = line.firstIndex(of: ":") else { continue }
            let k = line[line.startIndex..<i].lowercased()
            let v = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }
        return (Self.statusCode(head), headers,
                buf.subdata(in: r.upperBound..<buf.count), first)
    }

    /// 清单里的地址（绝对 http / 根相对 / 文件名相对）→ 体检要打的下一条。https 一律不碰（隧道里不做 TLS）。
    static func benchURL(_ raw: String, baseHost: String, basePort: UInt16,
                         basePath: String) -> (host: String, port: UInt16, path: String)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.hasPrefix("#") else { return nil }
        if s.lowercased().hasPrefix("http://") {
            guard let u = URL(string: s), let h = u.host, !h.isEmpty else { return nil }
            var p = u.path.isEmpty ? "/" : u.path
            if let q = u.query, !q.isEmpty { p += "?" + q }
            return (h, UInt16(u.port ?? 80), p)
        }
        if s.contains("://") { return nil }
        if s.hasPrefix("/") { return (baseHost, basePort, s) }
        var dir = basePath
        if let i = dir.lastIndex(of: "/") { dir = String(dir[dir.startIndex..<i]) } else { dir = "" }
        return (baseHost, basePort, dir + "/" + s)
    }

    /// m3u8 里第一条非注释行（master 的第一条变体 / 媒体的第一条分片）。
    /// 从 HLS 清单里挑一条**真能拉到的** URI。
    ///
    /// 以前取第一条 —— 而 HLS 清单的第一条是**最旧**的那片：直播源只保留最近 20~30 片，
    /// 最旧那条早被上游删了，服务器回 404。2026-12-25 实测铁证：
    ///   `www.dalitv.com.tw:4568/live/dali/index.m3u8` 首片 `189699.ts` → 404，
    ///   同一份清单的最后一片 `189732.ts` → 206 / 400KB / 0.44s（源完全正常）。
    /// 于是体检把一家好源判成「清单通·分片断」，甚至判成源死 —— 判据本身把源测坏了。
    /// 现在：媒体清单取**最后一片**（上游正在产的那片）；master 清单（行都是 .m3u8）取第一条变体。
    static func benchFirstURI(in body: Data) -> String? {
        guard let text = String(data: Data(body.prefix(65536)), encoding: .utf8) else { return nil }
        var uris: [String] = []
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            uris.append(line)
        }
        guard !uris.isEmpty else { return nil }
        let allVariants = uris.allSatisfy { $0.lowercased().contains(".m3u8") }
        if allVariants { return uris[0] }        // master：取第一档变体
        return uris[uris.count - 1]              // 媒体清单：最后一片才是还在产的
    }

    /// "HTTP/1.1 200 OK" → 200；解析不出回 0
    static func statusCode(_ head: String) -> Int {
        let parts = head.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP"), let c = Int(parts[1]) else { return 0 }
        return c
    }

    /// 这一区（欧美 / 台湾成人）体检出来的最优节点，没有就是 nil。
    static func bestNodeLabel(for host: String) -> String? {
        let h = host.lowercased()
        // ① 主机级（体检按台钉的，最准：同一区里 31.43 直连通、2k 必须走节点，
        //    区级一个标签盖不住两种源）
        if let v = UserDefaults.standard.string(forKey: "node.host.best.\(h)"), !v.isEmpty {
            return v
        }
        // ② 区级（老版本体检写的，或者是站点 zone_routes 下发的默认）
        guard let key = AppConfig.regionKey(for: h) else { return nil }
        let v = UserDefaults.standard.string(forKey: "node.best.\(key)") ?? ""
        return v.isEmpty ? nil : v
    }

    /// 把「这台主机体检出来的最优节点」钉成指定节点（或者清掉）。
    ///
    /// 为什么需要写入口：`bestNodeLabel` 一旦写进 UserDefaults，`openTunnel` 就按它排第一、
    /// 别的节点全加 1.5 秒罚分 —— 等于**永远只走那一个**。而 MissAV 的 CDN 是按出口 IP 拦的：
    /// 那个节点今天被挡，清单就永远是 CDN 的拦截页，App 一次都不会去试别的节点。
    /// 所以取数失败时要能换一个、再换一个。
    /// `nil` = 清掉主机级与区级两层记录，回到按延迟/地区自动排。
    func setBestNode(_ label: String?, forHost host: String) {
        let h = host.lowercased()
        guard !h.isEmpty else { return }
        if let label, !label.isEmpty {
            UserDefaults.standard.set(label, forKey: "node.host.best.\(h)")
            return
        }
        UserDefaults.standard.removeObject(forKey: "node.host.best.\(h)")
        if let k = AppConfig.regionKey(for: h) {
            UserDefaults.standard.removeObject(forKey: "node.best.\(k)")
        }
    }

    /// 从某个节点真发一个 HTTP 请求，量「套上节点之后第一个字节回来要多久」。
    ///
    /// 只量 TCP 握手没用：这台机场所有节点入口是同一个前置 IP（实测 9 个节点 42~55ms 全一样），
    /// 差异全在机房里那一跳之后。所以要穿过隧道真发一次 `GET /generate_204`（Cloudflare，全球都有，
    /// 回 204 就一个字节），谁先回谁就是这条路最快的节点。
    private func firstByteVia(_ node: SsNode) -> Double? {
        let t0 = Date()
        var fd = SsIO.connect(node.host, node.port, timeout: 2.0)
        if fd == nil { fd = SsIO.connect(SsPool.fallbackIP, node.port, timeout: 2.0) }
        guard let conn = fd else { return nil }
        defer { close(conn) }

        let host = "cp.cloudflare.com"
        var target = Data([3])
        let hb = Data(host.utf8)
        target.append(UInt8(hb.count)); target.append(hb)
        target.append(0); target.append(80)

        let writer = SsWriter(password: node.password)
        guard SsIO.writeAll(conn, writer.handshake(target)) else { return nil }
        let req = "GET /generate_204 HTTP/1.0\r\nHost: \(host)\r\nUser-Agent: ZakaTV\r\n\r\n"
        guard SsIO.writeAll(conn, writer.encode(Data(req.utf8))) else { return nil }

        var pfd = pollfd(fd: conn, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, 3000) > 0 else { return nil }
        return Date().timeIntervalSince(t0)
    }

    /// 扫一遍节点延迟：穿过隧道量首字节耗时（两次取小）。
    /// 为什么要测：机场同一批节点里，今天快的明天可能就绕路；用户那边的体感
    /// 全压在「第一片什么时候到」上，所以顺序不能写死。
    func sweepLatency() {
        lock.lock()
        let stale = Date().timeIntervalSince(sweepAt) > 300
        if !stale { lock.unlock(); return }
        sweepAt = Date()
        lock.unlock()

        // 2026-12-25：内置表扩到 60 个节点后，串行 ×2 次要跑几分钟、还抢带宽。
        // 改成 4 路并发、每个只测一次（挑顺序有 60ms 一档的差就够了，不用求到毫秒）。
        let targets = SsPool.nodes
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let me = self else { return }
            let rlock = NSLock()
            var fresh: [String: Double] = [:]
            var dead: [String: Date] = [:]
            let sem = DispatchSemaphore(value: 4)
            let grp = DispatchGroup()
            for node in targets {
                grp.enter()
                DispatchQueue.global(qos: .utility).async {
                    sem.wait()
                    let ms = me.firstByteVia(node)
                    rlock.lock()
                    if let ms { fresh[node.label] = ms } else { dead[node.label] = Date().addingTimeInterval(120) }
                    rlock.unlock()
                    sem.signal()
                    grp.leave()
                }
            }
            grp.wait()
            me.lock.lock()
            for (k, v) in fresh { me.nodeLatency[k] = v; me.badUntil.removeValue(forKey: k) }
            for (k, v) in dead { me.badUntil[k] = v }
            me.lock.unlock()
            me.lock.lock()
            let top = me.nodeLatency.sorted { $0.value < $1.value }.prefix(3)
                .map { "\($0.key) \(Int($0.value * 1000))ms" }.joined(separator: " / ")
            me.lock.unlock()
            if !top.isEmpty { Diag.shared.addThrottled("节点延迟最低：\(top)", key: "tunnel-lat", seconds: 300) }
        }
    }

    /// 按目标主机挑顺序打节点。
    ///
    /// 以前是一条道走到黑：第一个能连上的节点就锁死给所有主机用。
    /// 结果 YouTube 锁在台湾3（1.49MB/s，够）没事，龙华也走台湾3（0.46MB/s）就卡在欠载线上。
    /// 现在每个主机按自己那套顺序试，连不上的节点拉黑 2 分钟，不让它每次白等 3 秒。
    private func openTunnel(_ target: Data, host: String) -> Upstream? {
        sweepLatency()   // 开机 5 分钟后自动重扫；这里是「到点才动」，不影响当前这次
        let pref = SsPool.order(forHost: host, preferTaiwan: AppConfig.isTaiwanHost(host),
                                preferWest: AppConfig.isWestHost(host))
        // 「节点体检」按区测出来的最优节点：给它绝对优先。
        // 这是实测数据（真打这一区的源），比任何静态顺序和延迟都可信。
        let bestLabel = Self.bestNodeLabel(for: host)
        lock.lock()
        let now = Date()
        let dead: Set<String> = Set(badUntil.filter { $0.value > now }.keys)
        let lat = nodeLatency
        lock.unlock()

        // 延迟优先，但带上「吞吐信誉」的罚分：静态顺序每后一位 +60ms。
        // 这样清单一变（比如香港1 今天抽风 300ms），排第一的自动换成延迟最低的那个；
        // 而吞吐差一档的节点也不会因为快 20ms 就抢到第一位（台湾1 拉龙华只有 1Mbps）。
        func score(_ n: SsNode) -> Double {
            let idx = pref.firstIndex(where: { $0.label == n.label }) ?? pref.count
            // 欧美源：不是美国/日本出口就加 1.2 秒罚分。亚洲出口对这些面板是「直接 403」，
            // 快 30ms 换不来一个字节，所以宁肯多等一会儿也要先试能拿到数据的出口。
            let westPenal = AppConfig.isWestHost(host) && !(n.label.contains("美国") || n.label.contains("日本")) ? 1.2 : 0.0
            // 体检选出来的本区最优节点：别的节点一律 +1.5 秒罚分，保证它排第一
            let bestPenal = (bestLabel != nil && n.label != bestLabel) ? 1.5 : 0.0
            // **MissAV 片源（c.surrit.com）：只认住宅出口。**
            // 118 真机日志 04:39:57「隧道 · 台湾-Basic-BGP-01 · c.surrit.com」→ 04:40:08 超时：
            // 这批 CDN 在 Cloudflare 后面按出口 IP 段拦，Basic/BGP 那类机房节点打过去被挡，
            // 只有 Pro家宽 那种住宅出口能过。非「家宽」节点一律罚 2 秒，排到家宽后面。
            let mavPenal = AppConfig.isMissavCDN(host) && !n.label.contains("家宽") ? 2.0 : 0.0
            return (lat[n.label] ?? 0.6) + Double(idx) * 0.06 + westPenal + bestPenal + mavPenal
        }
        let ranked = pref.enumerated().sorted { a, b in
            let sa = score(a.element), sb = score(b.element)
            if abs(sa - sb) > 0.001 { return sa < sb }
            return a.offset < b.offset
        }.map { $0.element }
        var usable = ranked.filter { !dead.contains($0.label) } + ranked.filter { dead.contains($0.label) }
        // googlevideo：同一场直播的清单和分片必须是同一个出口。
        // ① stickyFirst —— 跟住这一场已经用通的节点（见 stickyLabel 那段说明）；
        // ② pinnedFirst —— 再按直链里 /ip/ 签名兜一层（按实测基本匹配不上，留着不碍事）。
        if host.lowercased().contains("googlevideo") {
            sweepEgress()
            usable = stickyFirst(usable, hardPin: true)
            usable = pinnedFirst(usable)
        }

        for node in usable {
            var fd = SsIO.connect(node.host, node.port, timeout: 3.0)
            if fd == nil {
                fd = SsIO.connect(SsPool.fallbackIP, node.port, timeout: 3.0)
            }
            guard let conn = fd else {
                lock.lock(); badUntil[node.label] = Date().addingTimeInterval(120); lock.unlock()
                continue
            }

            SsIO.setReadTimeout(conn, 30)
            let w = SsWriter(password: node.password)
            let r = SsReader(password: node.password)
            guard SsIO.writeAll(conn, w.handshake(target)) else {
                close(conn)
                lock.lock(); badUntil[node.label] = Date().addingTimeInterval(120); lock.unlock()
                continue
            }
            lock.lock(); badUntil.removeValue(forKey: node.label); lock.unlock()
            // googlevideo：记住这一场用通的节点，后面同一场的分片跟着它走（见 stickyLabel）。
            if host.lowercased().contains("googlevideo") {
                lock.lock()
                let changed = stickyLabel != node.label
                stickyLabel = node.label
                stickyAt = Date()
                lock.unlock()
                if changed {
                    Diag.shared.addThrottled("会话出口钉住 · \(node.label) · \(host)",
                                             key: "tunnel.sticky", seconds: 30)
                }
            }
            Diag.shared.addThrottled("隧道 · \(node.label) · \(host)", key: "tunnel-node", seconds: 60)
            return Upstream(fd: conn, writer: w, reader: r, label: node.label)
        }
        return nil
    }

    /// 给裸流转发用的候选节点顺序：台湾主机台湾优先，连不上的排到最后（不拉黑，还得给别的台用）。
    ///
    /// 跟 `openTunnel` 的区别：那里「TCP 通 + 隧道握手成功」就算选中，
    /// 但台湾那批机器是「握手成功、目标不给数据」，所以裸流这条路要在**内核同一条连接内**
    /// 依次换节点重试（见 Relay.serveRaw 的节点循环），这里只负责给顺序。
    func rawTunnelNodes(_ host: String) -> [SsNode] {
        let pref = SsPool.order(forHost: host, preferTaiwan: AppConfig.isTaiwanHost(host),
                                preferWest: AppConfig.isWestHost(host))
        let bestLabel = Self.bestNodeLabel(for: host)
        lock.lock()
        let now = Date()
        let dead: Set<String> = Set(badUntil.filter { $0.value > now }.keys)
        let lat = nodeLatency
        lock.unlock()
        func score(_ n: SsNode) -> Double {
            let idx = pref.firstIndex(where: { $0.label == n.label }) ?? pref.count
            // 台湾专属目标：非台湾节点加 1.5 秒罚分，保证「台湾几个都试完」才轮到香港
            let twPenal = AppConfig.isTaiwanHost(host) && !n.label.contains("台湾") ? 1.5 : 0.0
            // 欧美源：非美国/日本出口加 1.2 秒罚分（亚洲出口对这批面板直接 403）
            let westPenal = AppConfig.isWestHost(host) && !(n.label.contains("美国") || n.label.contains("日本")) ? 1.2 : 0.0
            let bestPenal = (bestLabel != nil && n.label != bestLabel) ? 1.5 : 0.0
            let mavPenal = AppConfig.isMissavCDN(host) && !n.label.contains("家宽") ? 2.0 : 0.0
            return (lat[n.label] ?? 0.6) + Double(idx) * 0.06 + twPenal + westPenal + bestPenal + mavPenal
        }
        let ranked = pref.sorted { score($0) < score($1) }
        return ranked.filter { !dead.contains($0.label) } + ranked.filter { dead.contains($0.label) }
    }

    private func bridge(fd: Int32, up: Upstream, host: String = "") {
        let writer = up.writer
        let reader = up.reader
        // googlevideo（YouTube 直播的清单与分片）：这一场的出口是**钉死**的，
        // 慢一点也绝不换节点 —— 换了出口 IP，直链签名就作废，分片必断。
        // 所以这条路用一套宽松的读超时 + 不拉黑（详见下面两处分支）。
        let gv = host.lowercased().contains("googlevideo")
        DispatchQueue.global(qos: .utility).async {
            while let d = SsIO.readSome(fd) {
                if !SsIO.writeAll(up.fd, writer.encode(d)) { break }
            }
            close(up.fd)
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var got = 0
            // **首字节只等 3 秒（2026-12-25 夜）**：坏节点最常见的样子就是
            // 「TCP 通、SS 握手成功、目标一个字节都不给」。以前读超时统一 30 秒，
            // 这种节点要白占到 30 秒才换 —— 用户那 4.5 秒首帧预算早就烧完了，
            // 屏幕上是纯黑，日志里就是「隧道 · 美国1 · 2k.tstvs.com」之后一片安静。
            // 现在首字节 3 秒不来就算这个节点对这台主机不通，立刻让上层换下一个；
            // 一拿到数据就放宽，正常节点完全不受影响。
            //
            // **179：googlevideo 例外，首字节给 10 秒。**
            //
            // 2026-12-31 我在这台机器上把用户订阅的 61 个节点逐个打到 googlevideo
            // （同一份 DVR 清单、同一片 3.1MB）：
            //   61/61 全部 200、真给字节；清单首字节 0.7~0.9 秒，
            //   **分片首字节 1.3~1.6 秒**、1MB/s 拿完整片。
            // 也就是说节点一个都没被封（177 之前那个「出口 IP 被油管整批封」的结论是错的）。
            // 病根是这条 3 秒闸门：分片本身就要 1.3~1.6 秒才吐第一个字节，再从国内经一跳节点
            // 还要多 0.2~0.5 秒，网一抖就过 3 秒 → 判「没给字节」→ 解钉换出口 →
            // 已签名的分片全部作废 → 之后每一片都是 403/502，画面就定在那儿。
            // 分片不是清单：多等几秒只是慢一下，换出口是把整场带崩。
            SsIO.setReadTimeout(up.fd, gv ? 10 : 3)
            let t0 = Date()
            var firstMs: Double = -1
            while let d = SsIO.readSome(up.fd) {
                let plain = reader.feed(d)
                if !plain.isEmpty {
                    // **拿到首字节后给多大余量**：普通源 30 秒够；googlevideo 给 60 秒。
                    //
                    // 30 秒对分片是够的，但对 YouTube 那是「一片 2~4MB、隧道抖一下就三五秒没字节」，
                    // 一断就是 `Stream ends prematurely` → hls 重开清单 → PTS 退回一片。
                    // 用户看到的是「播五秒跳回原处」。多点耐心，让这一片自己下完。
                    if got == 0 {
                        SsIO.setReadTimeout(up.fd, gv ? 60 : 30)
                        firstMs = Date().timeIntervalSince(t0) * 1000
                        // **179 留证据**：慢片（首字节 >2.5 秒）记一笔。下一轮用户再发日志，
                        // 这一行能直接说明「10 秒闸门救回来了几片 / 还是根本没救回来」，不用再猜。
                        if gv, firstMs > 2500 {
                            Diag.shared.addThrottled(
                                "YouTube 分片首字节 \(Int(firstMs))ms（10 秒闸门内拿到的）· \(up.label)",
                                key: "gv.slowfirst.\(up.label)", seconds: 60)
                        }
                    }
                    got += plain.count
                    if !SsIO.writeAll(fd, plain) { break }
                }
            }
            close(fd)
            // 一个字节都没回来 → 这条节点对这个主机等于不通，拉黑久一点。
            // 以前拉黑 120 秒、还要顺手把延迟表整个作废重扫（60 个节点各建一条 TCP），
            // 结果是「两分钟后又踩同一个死节点」＋「扫延迟把带宽和配额再吃一遍」。
            // 现在拉黑 10 分钟，也不重扫延迟：rawTunnelNodes 会把死节点排到最后，自然会选别的。
            if got == 0 {
                guard let me = self else { return }
                me.lock.lock()
                let hits = (me.deadHits[up.label] ?? 0) + 1
                me.deadHits[up.label] = hits
                me.lock.unlock()
                // **googlevideo 例外：只记连败，不拉黑、不换节点。**
                //
                // 2026-12-31 13:10:52 真机日志就是这一行把整场直播带崩的：
                // `隧道 · 台湾-Basic-BGP-01 3 秒没给一个字节（这个节点对这台主机不通，第 1 次）→ 换下一个`
                // → 3 秒后出口换成了 台湾-Pro家宽-01 → 已签名的分片全部作废。
                // 这一片没给字节，多半是 googlevideo 那台分片机此刻在排队，不是节点坏了；
                // 让上层按同一个出口重试这一片才是对的（见 stickyFirst 的 hardPin）。
                // 连败到 6 次才算节点真死，那时 hardPin 会自动解除。
                if gv {
                    // **170：钉住归钉住，节点死了必须能出来。**
                    //
                    // 169 的真机日志里，同一台「美国-Basic-02」每 20 秒报一次「这片没给字节，
                    // 第 1 次」——因为连败计数会被别处的成功清零，永远攒不到 6 次，
                    // 于是死节点被钉了一整场，画面就一直停在那儿。
                    // 现在单独记一个只认「整片一个字节都没给」的连败：连丢 3 片就解除钉住换节点。
                    me.lock.lock()
                    let n = (me.gvStalls[up.label] ?? 0) + 1
                    me.gvStalls[up.label] = n
                    me.lock.unlock()
                    // **173：两片零字节就解钉，而且这次要真的换出去。**
                    //
                    // 173 真机日志（东森新闻，20:41 那一段）：
                    // ```
                    // 20:41:18  隧道 · 美国-Basic-03 这片没给字节（出口已钉住，重试同一出口，第 1 次）
                    // 20:41:20  列表已补全绝对地址 · 542 字节        ← 清单取到了，计数被清零
                    // 20:41:30  隧道 · 美国-Basic-03 这片没给字节（… 第 1 次）   ← 又是第 1 次
                    // ```
                    // 清单（几百字节）永远取得回来，而下面那个「成功就清零」的分支把它当成
                    // 「这个出口在工作」，于是「连丢 N 片解钉」这道门一次都走不到，
                    // 一个不给分片的节点被钉满一整场，画面就那么定着。
                    // 现在：清单成功不清计数；分片连续两片零字节就解钉 + 把这台压到队尾。
                    // **179：阈值从「连丢 2 片」改成「连丢 3 片」，且每片已经给足 10 秒。**
                    // 2 片 × 3 秒 = 6 秒就把一个能用的出口换掉，太急；现在 3 片 × 10 秒 = 30 秒，
                    // 真死节点照样能出来，正常节点不会再被网速抖动误杀。
                    if n >= 3 {
                        me.dropEgressPin(reason: "连丢 \(n) 片分片一个字节没给")
                        Diag.shared.add("YouTube 出口 \(up.label) 连丢 \(n) 片 → 解钉换出口，并让播放器提前重签")
                    } else {
                        Diag.shared.addThrottled("隧道 · \(up.label) 10 秒没给字节（试同一出口，第 \(n)/3 次；第 3 次才换）",
                                                 key: "tunnel-gv-stall", seconds: 8)
                    }
                    return
                }
                me.lock.lock()
                // **连续 3 次一个字节都不给 → 这个节点是真坏了，不是抽风**（1.10.109 / 160）
                //
                // 157 和 158 两份真机日志里都躺着同一行：
                //   `隧道 · 日本-Pro家宽-03 3 秒没给一个字节（这个节点对这台主机不通），换下一个`
                // 两次之间隔了 4 小时 —— 说明原来那 10 分钟黑名单根本拦不住它：
                // 每次开机、每次进区都要重新白等 3 秒，然后才换别的节点。
                // 现在判死次数累计到 3 就拉黑 2 小时；中间只要成功送出过一次数据就清零
                // （下面 else 分支），所以偶尔抖一下的节点不会被误伤。
                let secs: TimeInterval = hits >= 3 ? 7200 : 600
                me.badUntil[up.label] = Date().addingTimeInterval(secs)
                me.lock.unlock()
                let tail = hits >= 3 ? "，已拉黑 2 小时" : ""
                Diag.shared.addThrottled("隧道 · \(up.label) 3 秒没给一个字节（这个节点对这台主机不通，第 \(hits) 次）→ 换下一个\(tail)",
                                         key: "tunnel-node-dead", seconds: 120)
            } else if let me = self {
                // 这条节点是好的：把它的连败记录清掉，别让历史旧账把它拉黑。
                me.lock.lock()
                me.deadHits.removeValue(forKey: up.label)
                // **googlevideo：几百字节的清单不算「这个出口在工作」。**
                // 分片一片 2~4MB，只有真送出一整片才把「零字节连败」清零。
                // 否则就像 173 日志那样：清单一直取得到 → 计数一直归零 → 解钉的门永远走不到。
                if !gv || got >= 128 * 1024 { me.gvStalls.removeValue(forKey: up.label) }
                me.lock.unlock()
            }
        }
    }
}

// MARK: - 给探活/中继用的小工具

extension URLSessionConfiguration {
    /// 这条地址要出境就走隧道，其余一律不动（多一跳只会更慢）
    func zakaRoute(for u: URL?) {
        guard let u, Tunnel.shared.shouldProxy(u.absoluteString), Tunnel.shared.port != 0 else { return }
        connectionProxyDictionary = [
            "SOCKSEnable": 1,
            "SOCKSProxy": "127.0.0.1",
            "SOCKSPort": Int(Tunnel.shared.port),
        ] as [AnyHashable: Any]
    }
}
