import Foundation

/// 运行时配置：网关入口 + 清单站。
/// 随包带一份兜底，启动后再从站点拉一次最新的（网关 uid 变了不用重装 App）。
enum AppConfig {

    static var gwBase: String = ""
    /// YouTube 直播的专用网关：那批直链每 6 小时就作废，必须由服务端现签。
    /// 跟 gwBase 分开是硬要求 —— 两条线的入口不是同一个服务，混用会把台湾台一起搞死。
    static var gwYt: String = ""
    static var site: String = "https://zakatv-src.web.zaka.live"

    static func loadBundled() {
        guard let url = Bundle.main.url(forResource: "app-config", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        if let v = obj["gw_base"] as? String { gwBase = v }
        if let v = obj["gw_yt"] as? String { gwYt = v }
        if let v = obj["site"] as? String, !v.isEmpty { site = v }
        applyTunnelHosts(obj["tunnel_hosts"])
    }

    /// 站点配置里 `tunnel_hosts` = 直连连不上的域名（运营商掐到这些 IP 的），
    /// 这些主机一律走用户自己的节点；其余域名一行不动。
    static func applyTunnelHosts(_ raw: Any?) {
        guard let arr = raw as? [String] else { return }
        for h in arr where !h.isEmpty { Tunnel.shared.forceHost(h) }
    }

    static func refresh() {
        guard let u = URL(string: site + "/app-config.json") else { return }
        var req = URLRequest(url: u)
        req.timeoutInterval = 8
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            // 走节点的域名表也跟着站点下发：运营商今天掐这批 Cloudflare IP、明天可能换一批，
            // 改配置就行，不用因为一条源连不上就重装整个 App。
            applyTunnelHosts(obj["tunnel_hosts"])
            let base = obj["gw_base"] as? String
            let yt = obj["gw_yt"] as? String
            DispatchQueue.main.async {
                if let base, !base.isEmpty, gwBase != base {
                    gwBase = base
                    Diag.shared.add("网关入口已更新")
                }
                if let yt, !yt.isEmpty, gwYt != yt {
                    gwYt = yt
                    Diag.shared.add("YouTube 网关入口已更新")
                }
            }
        }.resume()
    }
}
