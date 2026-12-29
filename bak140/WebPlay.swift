import Foundation
import SwiftUI
import WebKit

// MARK: - 内嵌网页播放（1.10.88 / 139）

/// MissAV 区「让页面自己播」这条路。
///
/// **为什么要有它**：`c.surrit.com` 在 Cloudflare 后面按**出口 IP 段**拦。
/// 131 实测（vmg-probe 起 SOCKS，curl 打 c.surrit.com）：
/// 台湾/香港/日本家宽、美国直连、美国 IEPL、新加坡 —— **全部 403**
/// （`Attention Required!` / `Sorry, you have been blocked`）；
/// 同一批地址从 GitHub runner（不被当成代理的 IP）取，是 200 真清单。
/// 也就是说：原生 AVPlayer 那条路必须经过中继，而中继的出口在人家黑名单上，
/// 换几条线都没用 —— 整区 2400 多部会一律「播不了」。
///
/// **能走的只有一条**：让页面在 WebKit 里自己播。
/// 清单、分片这些请求由 WebKit 以**页面自己的身份**、带着页面自己跑出来的人机通行 cookie 发出，
/// 走设备的 IP 和指纹 —— 站方认得出来，就不拦。这是夜匣验过的同一招。
///
/// **代价**（用户已知并同意）：原生那条链上的进度条、字幕、选集在网页里用不上，
/// 所以这一层自己补：进度（读页面 video 的 currentTime/duration）、
/// 上下切片（沿用 App 的上一部/下一部）、暂停、重载、切回原生。
final class WebBox: ObservableObject {
    /// 页面里 `<video>` 的实时进度（读不到时是 0，进度条自然不显示）
    @Published var time: Double = 0
    @Published var duration: Double = 0
    @Published var paused = true
    /// 页面里已经找到 `<video>` 了（= 播放器出来了）
    @Published var ready = false
    @Published var status = "网页内嵌播放"
    @Published var pageTitle = ""
    /// 换一部片就变一次，SwiftUI 靠它触发重新载入
    @Published var pageToken = 0
    @Published var pageURL = ""

    /// 站上换过好几次域名：按顺序试，哪个能开出页面用哪个
    var hostList = MavResolve.hosts
    var hostIndex = 0

    weak var web: WKWebView?
    /// 单击画面呼出控制条（手势不吞掉网页自己的点击，页面控件照常能按）
    var onTap: (() -> Void)?

    func reset() {
        time = 0
        duration = 0
        paused = true
        ready = false
        pageTitle = ""
    }

    /// 离开网页模式：把页面停掉，别让它在后台继续拉流
    func teardown() {
        reset()
        pageURL = ""
        pageToken += 1
        hostIndex = 0
        status = "网页内嵌播放"
        web?.stopLoading()
        web?.loadHTMLString("<html><body style='background:#000'></body></html>", baseURL: nil)
    }

    /// 重新载入当前片源页（页面卡住 / 白屏时用；换了域名就从头试）
    func reload() {
        hostIndex = 0
        reset()
        status = "正在重新打开片源页"
        pageToken += 1
    }

    func playPause() {
        let js = """
        (function(){
          var v=document.querySelector('video');
          if(!v) return 'novideo';
          if(v.paused){ var p=v.play(); if(p&&p.catch)p.catch(function(){}); return 'play'; }
          v.pause(); return 'pause';
        })();
        """
        web?.evaluateJavaScript(js) { _, _ in }
        paused.toggle()
    }

    func seek(_ t: Double) {
        let js = "var v=document.querySelector('video'); if(v){ v.currentTime=\(max(0, t)); } 1;"
        web?.evaluateJavaScript(js, completionHandler: nil)
        time = t
    }

    /// 刷新一次的 JS：进度、时长、有没有 video、页面里几个 iframe、播放器在用的地址
    static let pollJS = """
    (function(){
      try{
        var v=document.querySelector('video');
        var fr=document.querySelectorAll('iframe').length;
        var ti=document.title||'';
        if(!v) return JSON.stringify({n:0,f:fr,t:ti});
        var s=(v.currentSrc||v.src||'');
        return JSON.stringify({
          n:1,
          t8:(v.currentTime||0),
          d:(v.duration||0),
          p:(v.paused?1:0),
          r:(v.readyState||0),
          f:fr,
          s:s.slice(0,240),
          t:ti
        });
      }catch(e){ return JSON.stringify({n:0,f:0,t:''}); }
    })();
    """

    /// 页面一出来就干三件事：
    /// 1. 把整站的页头/页脚/广告/浮层藏掉，只留播放器（不然一屏里一半是导航和横幅）；
    /// 2. 自动开播（iOS 只允许静音自动播，所以先静音起画面）；
    /// 3. 盯着 `video` 出现就把声音放开，页面给了「点这个播放」的封面按钮也顺手点掉。
    static let kickJS = """
    (function(){
      if (window.__zk139) { return; }
      window.__zk139 = 1;
      function inject(){
        var st=document.createElement('style');
        st.type='text/css';
        st.textContent = [
          'html,body{background:#000 !important;margin:0 !important;padding:0 !important;overflow:hidden !important;}',
          'header,footer,nav,.header,.footer,.navbar,.sidebar,.site-header,.site-footer{display:none !important;}',
          '.ad,.ads,.advert,.advertisement,.popup,.modal,.notice,.cookie,.age-gate,.age-verification{display:none !important;}',
          'video{max-width:100vw !important;max-height:100vh !important;object-fit:contain !important;background:#000 !important;}',
          '.player,.video-player,.plyr,.vjs-tech,.fluid_video_wrapper{margin:0 !important;padding:0 !important;}',
          '[class*="download"],[class*="related"],[class*="recommend"]{display:none !important;}'
        ].join('');
        (document.head||document.documentElement).appendChild(st);
      }
      function kick(){
        var v=document.querySelector('video');
        if(v){
          if(!window.__zkSound){
            try{ v.muted=true; }catch(e){}
            var p=v.play();
            if(p&&p.catch)p.catch(function(){});
            setTimeout(function(){
              try{ v.muted=false; }catch(e){}
              window.__zkSound=1;
              var q=v.play(); if(q&&q.catch)q.catch(function(){});
            }, 1200);
          }
          return true;
        }
        var sels=['.play-btn','.btn-play','.vjs-big-play-button','[class*="play-button"]',
                  '[aria-label*="Play"]','[title*="播放"]','button[class*="play"]'];
        for(var i=0;i<sels.length;i++){
          var b=document.querySelector(sels[i]);
          if(b){ try{ b.click(); }catch(e){} return false; }
        }
        return false;
      }
      if(document.readyState==='loading'){
        document.addEventListener('DOMContentLoaded', function(){ inject(); kick(); });
      }else{ inject(); kick(); }
      var n=0;
      var t=setInterval(function(){
        n++;
        kick();
        if(n>60) clearInterval(t);
      }, 500);
    })();
    """

    /// 把页面的实时状态读回 App（轮询里调用）
    fileprivate func apply(_ obj: [String: Any]) {
        let n = (obj["n"] as? Int) ?? 0
        pageTitle = (obj["t"] as? String) ?? pageTitle
        guard n == 1 else {
            // 页面里还没有 <video>：可能还在载入，也可能播放器在跨域 iframe 里
            let fr = (obj["f"] as? Int) ?? 0
            if fr > 0, !ready, status.hasPrefix("网页内嵌播放 · 页面已加载") {
                status = "播放器在页面内嵌页里 · 点一下画面开始播放"
            }
            return
        }
        if !ready {
            ready = true
            status = "网页内嵌播放 · 画面已出"
            Diag.shared.add("网页内嵌播放 · 页面播放器已就位 · \(pageTitle.prefix(40))")
        }
        time = (obj["t8"] as? Double) ?? 0
        duration = (obj["d"] as? Double) ?? 0
        paused = ((obj["p"] as? Int) ?? 1) == 1
    }
}

// MARK: - SwiftUI 承载

struct WebSurface: UIViewRepresentable {
    @ObservedObject var box: WebBox

    func makeCoordinator() -> WebCoordinator { WebCoordinator(box: box) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        // 空集合 = 任何媒体都不需要用户手势就能放（否则自动开播一定被拦）
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.allowsPictureInPictureMediaPlayback = true
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false
        // 用默认的持久 cookie 罐：人机校验过一次，后面切片就不用再走一遍
        cfg.websiteDataStore = .default()
        cfg.userContentController.addUserScript(
            WKUserScript(source: WebBox.kickJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false))

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.customUserAgent = MavResolve.ua
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.backgroundColor = .black
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.bounces = false
        web.allowsBackForwardNavigationGestures = false
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator

        // 单击画面 = 呼出/收起控制条。`cancelsTouchesInView = false`，
        // 页面自己的控件（播放键、音量、页面进度）照常收得到这一下。
        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(WebCoordinator.handleTap))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        web.addGestureRecognizer(tap)

        box.web = web
        context.coordinator.load(box)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        box.web = web
        if context.coordinator.loadedKey != "\(box.pageURL)#\(box.pageToken)" {
            context.coordinator.load(box)
        }
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: WebCoordinator) {
        coordinator.stop()
        web.stopLoading()
        web.navigationDelegate = nil
        web.uiDelegate = nil
    }
}

// MARK: - 导航 / 轮询

final class WebCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate, UIGestureRecognizerDelegate {
    private let box: WebBox
    private var timer: Timer?
    private(set) var loadedKey = ""
    private var loggedStream = false
    private var waitTicks = 0

    init(box: WebBox) {
        self.box = box
        super.init()
    }

    deinit {
        timer?.invalidate()
        timer = nil
    }

    @objc func handleTap() {
        box.onTap?()
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    // MARK: 载入

    func load(_ box: WebBox) {
        guard let u = URL(string: box.pageURL), !box.pageURL.isEmpty else { return }
        loadedKey = "\(box.pageURL)#\(box.pageToken)"
        waitTicks = 0
        loggedStream = false
        box.web?.load(URLRequest(url: u))
        startPolling()
        Diag.shared.add("网页内嵌播放 · 打开 \(box.pageURL)")
        // 状态文字延后一拍改：这一句是在 SwiftUI 的 updateUIView 里跑的，
        // 当场写 @Published 会撞「Modifying state during view update」的警告。
        DispatchQueue.main.async {
            box.reset()
            box.status = "网页内嵌播放 · 正在打开片源页"
        }
        // **加载看门狗（140）**：片源页 15 秒既没加载完也没报错，不能让用户对着黑屏干等。
        // 139 真机日志：14:56:26 打开后 24 秒一声不响，用户只能自己切走 —— 什么都看不出来。
        let token = "\(box.pageURL)#\(box.pageToken)"
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.loadedKey == token else { return }
            guard !self.box.ready, self.box.status.contains("正在打开片源页") else { return }
            self.box.status = "片源页 15 秒没响应 · 点「重载页面」再试，或用那颗地球切原生"
            Diag.shared.add("网页内嵌播放 · 15 秒没等到页面加载 · \(self.box.pageURL)")
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: 轮询

    private func startPolling() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.poll()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func poll() {
        guard let web = box.web else { return }
        web.evaluateJavaScript(WebBox.pollJS) { [weak self] value, _ in
            guard let self = self, let s = value as? String,
                  let d = s.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return }
            self.box.apply(obj)
            self.waitTicks += 1
            // 页面播放器在用哪条地址：只记一次，留给以后原生路复用
            if !self.loggedStream, let src = obj["s"] as? String, src.contains("m3u8") {
                self.loggedStream = true
                let tail = src.split(separator: "/").suffix(3).joined(separator: "/")
                Diag.shared.add("网页内嵌播放 · 页面在用 \(tail)")
            }
            if self.waitTicks == 15, !self.box.ready,
               !self.box.status.contains("内嵌页") {
                // 页面里压根没 video，也不是 iframe：这条路对这页无效，得让用户能一键切回去
                self.box.status = "页面里没找到播放器 · 点控制条那颗地球切回原生，或点「重载页面」再试"
            }
        }
    }

    // MARK: 导航

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        box.status = "网页内嵌播放 · 页面已加载，正在起播"
        webView.evaluateJavaScript(WebBox.kickJS) { _, _ in }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        retryOtherHost(error)
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        retryOtherHost(error)
    }

    /// 片源站会换域名：这个打不开就换下一个，别让用户对着黑屏猜
    ///
    /// **140 修的第一个真机 bug**：139 把所有错误都当「域名打不开」。
    /// 可换片/重载时，上一次 load 会被系统 cancel，回调拿到的是
    /// `NSURLErrorDomain -999 cancelled` —— 那不是失败。
    /// 真机日志 14:56:50.939 点开、**14 毫秒后**就打「换域名重试 missav.ai」，
    /// 就是这个假失败把域名乱跳的，用户看到的是黑屏 + 域名乱换。
    private func retryOtherHost(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        let list = box.hostList
        guard !list.isEmpty else { return }
        box.hostIndex += 1
        if box.hostIndex >= list.count {
            box.status = "片源页几个域名都打不开 · 换张网或过一会儿再点"
            Diag.shared.add("网页内嵌播放 · 域名全试完打不开（\(error.localizedDescription)）")
            return
        }
        guard var comp = URLComponents(string: box.pageURL) else { return }
        let host = list[box.hostIndex]
        comp.scheme = URL(string: host)?.scheme ?? "https"
        comp.host = URL(string: host)?.host
        guard let next = comp.url else { return }
        box.pageURL = next.absoluteString
        loadedKey = "\(next.absoluteString)#\(box.pageToken)"
        box.status = "这个域名打不开 · 换 \(comp.host ?? "") 再试"
        Diag.shared.add("网页内嵌播放 · 换域名重试 \(comp.host ?? "")（\(ns.domain)#\(ns.code)）")
        box.web?.load(URLRequest(url: next))
    }

    /// 只放行片源站自己的主框架跳转：广告位、支付页、「在新窗口打开」一律拦掉，
    /// 否则用户点错一下就被带到站外，回来还得重开。
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        // 页面里 target=_blank 的广告：直接不给开
        if navigationAction.targetFrame == nil {
            decisionHandler(.cancel)
            return
        }
        // 子框架（播放器 iframe）一律放行
        if navigationAction.targetFrame?.isMainFrame != true {
            decisionHandler(.allow)
            return
        }
        let scheme = (url.scheme ?? "").lowercased()
        if scheme != "http" && scheme != "https" && scheme != "about" {
            decisionHandler(.cancel)
            return
        }
        let h = (url.host ?? "").lowercased()
        let allowed = h.contains("missav")
            || h.hasSuffix("surrit.com")
            || h.contains("javdb")
        if !allowed {
            decisionHandler(.cancel)
            Diag.shared.add("网页内嵌播放 · 拦掉站外跳转 \(h)")
            return
        }
        decisionHandler(.allow)
    }

    /// 不许开新窗口（弹窗广告）
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil
    }
}
