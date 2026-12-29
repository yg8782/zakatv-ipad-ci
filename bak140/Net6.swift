import Foundation

/// 本机此刻能不能走 IPv6（有全局单播地址、非链路本地、接口是起着的）。
///
/// 为什么要判：清单里的 IPv6 源是运营商 IPv6 单播，只有本机真有 IPv6 出口才连得上；
/// 没有的时候去连它只会让用户对着「正在连接」多等一截，所以直接跳过，不参与候选。
enum Net6 {

    static let available: Bool = detect()

    private static func detect() -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return false }
        defer { freeifaddrs(head) }

        var p: UnsafeMutablePointer<ifaddrs>? = first
        var found = false

        while let cur = p {
            let a = cur.pointee
            if let sa = a.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET6) {
                let flags = Int32(bitPattern: a.ifa_flags)
                let up = (flags & IFF_UP) != 0
                let loopback = (flags & IFF_LOOPBACK) != 0
                if up && !loopback {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let rc = getnameinfo(sa, socklen_t(sa.pointee.sa_len),
                                         &host, socklen_t(host.count),
                                         nil, 0, NI_NUMERICHOST)
                    if rc == 0 {
                        let s = String(cString: host).lowercased()
                        // fe80:: 是链路本地，出不了公网
                        if !s.hasPrefix("fe80") && s.contains(":") && s != "::1" {
                            found = true
                        }
                    }
                }
            }
            p = a.ifa_next
        }
        return found
    }
}
