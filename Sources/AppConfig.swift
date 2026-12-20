import Foundation

/// 运行时配置：网关入口 + 清单站。
/// 随包带一份兜底，启动后再从站点拉一次最新的（网关 uid 变了不用重装 App）。
enum AppConfig {

    static var gwBase: String = ""
    static var site: String = "https://zakatv-src.web.zaka.live"

    static func loadBundled() {
        guard let url = Bundle.main.url(forResource: "app-config", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        if let v = obj["gw_base"] as? String { gwBase = v }
        if let v = obj["site"] as? String, !v.isEmpty { site = v }
    }

    static func refresh() {
        guard let u = URL(string: site + "/app-config.json") else { return }
        var req = URLRequest(url: u)
        req.timeoutInterval = 8
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let base = obj["gw_base"] as? String, !base.isEmpty else { return }
            DispatchQueue.main.async {
                if gwBase != base {
                    gwBase = base
                    Diag.shared.add("网关入口已更新")
                }
            }
        }.resume()
    }
}
