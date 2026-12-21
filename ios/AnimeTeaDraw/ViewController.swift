import UIKit
import WebKit
import AVFoundation

final class ViewController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {

    static let kUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    private var mainWeb: WKWebView!
    private var detailWeb: WKWebView!
    private var scrapeWeb: WKWebView!
    private var playWeb: WKWebView!

    private var injectPersist: String?

    private struct ScrapeJob {
        let id: Int
        let url: String
        let script: String
        let referer: String
    }
    private var queue: [ScrapeJob] = []
    private var running: ScrapeJob?
    private var tries = 0
    private var pollLeft = 0

    // 原生播放解析任务
    private var pendingPlayId = -1
    private var playDetailUrl = ""
    private var playTitle = ""
    private var playPageUrl = ""
    private var playDepth = 0
    private var playTicks = 0
    private var triedFrames: [String] = []
    private var playTimer: Timer?

    private let uaMobile = ViewController.kUA

    override var preferredStatusBarStyle: UIStatusBarStyle { .darkContent }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.957, green: 0.965, blue: 0.976, alpha: 1.0)

        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.userContentController.add(self, name: "gh")

        mainWeb = WKWebView(frame: view.bounds, configuration: cfg)
        mainWeb.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mainWeb.scrollView.bounces = false
        mainWeb.navigationDelegate = self
        view.addSubview(mainWeb)

        let cfg2 = WKWebViewConfiguration()
        cfg2.allowsInlineMediaPlayback = true
        cfg2.mediaTypesRequiringUserActionForPlayback = []
        cfg2.userContentController.add(self, name: "gh")

        detailWeb = WKWebView(frame: view.bounds, configuration: cfg2)
        detailWeb.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        detailWeb.navigationDelegate = self
        detailWeb.isHidden = true
        detailWeb.backgroundColor = .white
        detailWeb.isOpaque = true
        view.addSubview(detailWeb)

        let cfg3 = WKWebViewConfiguration()
        scrapeWeb = WKWebView(frame: view.bounds, configuration: cfg3)
        scrapeWeb.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrapeWeb.navigationDelegate = self
        scrapeWeb.alpha = 0.02
        scrapeWeb.isUserInteractionEnabled = false
        scrapeWeb.customUserAgent = uaMobile
        view.insertSubview(scrapeWeb, belowSubview: mainWeb)

        let cfg4 = WKWebViewConfiguration()
        cfg4.allowsInlineMediaPlayback = true
        cfg4.mediaTypesRequiringUserActionForPlayback = []
        playWeb = WKWebView(frame: view.bounds, configuration: cfg4)
        playWeb.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        playWeb.navigationDelegate = self
        playWeb.alpha = 0.02
        playWeb.isUserInteractionEnabled = false
        playWeb.customUserAgent = uaMobile
        view.insertSubview(playWeb, belowSubview: mainWeb)

        guard let path = Bundle.main.path(forResource: "index", ofType: "html", inDirectory: "web") else {
            return
        }
        let fileURL = URL(fileURLWithPath: path)
        mainWeb.loadFileURL(fileURL, allowingReadAccessTo: fileURL.deletingLastPathComponent())
    }

    // MARK: - bridge

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let op = body["op"] as? String else { return }
        let id = (body["id"] as? NSNumber)?.intValue ?? -1

        switch op {
        case "fetch":
            let url = body["url"] as? String ?? ""
            let referer = body["referer"] as? String ?? ""
            fetchHtml(id, url, referer)
        case "scrape":
            let url = body["url"] as? String ?? ""
            let script = body["script"] as? String ?? ""
            let referer = body["referer"] as? String ?? ""
            queue.append(ScrapeJob(id: id, url: url, script: script, referer: referer))
            pump()
        case "play":
            let url = body["url"] as? String ?? ""
            let title = body["title"] as? String ?? ""
            startPlay(id, url, title)
        case "open":
            let url = body["url"] as? String ?? ""
            let script = body["script"] as? String ?? ""
            openDetail(url, script)
        case "close":
            closeDetail()
        case "back":
            if detailWeb.canGoBack { detailWeb.goBack() }
        case "log":
            print("[web] \(body["msg"] as? String ?? "")")
        default:
            break
        }
    }

    private func fetchHtml(_ id: Int, _ urlStr: String, _ referer: String) {
        guard let url = URL(string: urlStr) else {
            reply(id, ["ok": false, "msg": "bad url"])
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.setValue(uaMobile, forHTTPHeaderField: "User-Agent")
        req.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        if !referer.isEmpty { req.setValue(referer, forHTTPHeaderField: "Referer") }
        URLSession.shared.dataTask(with: req) { data, resp, err in
            DispatchQueue.main.async {
                if let data = data, data.count > 0 {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
                    self.reply(id, ["ok": true, "status": code, "b64": data.base64EncodedString()])
                } else {
                    self.reply(id, ["ok": false, "msg": err?.localizedDescription ?? "网络请求失败"])
                }
            }
        }.resume()
    }

    // MARK: - 列表抓取

    private func pump() {
        guard running == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        running = job
        tries = 0
        loadScrape(job)
    }

    private func loadScrape(_ job: ScrapeJob) {
        tries += 1
        guard let url = URL(string: job.url) else {
            finishScrape(nil)
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        if !job.referer.isEmpty { req.setValue(job.referer, forHTTPHeaderField: "Referer") }
        scrapeWeb.load(req)
    }

    private func startScrapePoll() {
        pollLeft = 12
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.scrapePoll() }
    }

    private func scrapePoll() {
        guard let job = running else { return }
        scrapeWeb.evaluateJavaScript(job.script) { value, _ in
            let s = (value as? String) ?? ""
            if s.count > 2 {
                self.reply(job.id, ["ok": true, "s": s])
                self.running = nil
                self.pump()
                return
            }
            if self.pollLeft > 0 {
                self.pollLeft -= 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.scrapePoll() }
            } else {
                self.finishScrape(nil)
            }
        }
    }

    private func finishScrape(_ result: String?) {
        guard let job = running else { return }
        if let s = result, s.count > 2 {
            reply(job.id, ["ok": true, "s": s])
            running = nil
            pump()
        } else if tries < 3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.loadScrape(job) }
        } else {
            reply(job.id, ["ok": false, "msg": "站点没有返回内容"])
            running = nil
            pump()
        }
    }

    // MARK: - 详情页（网页兜底）

    private func openDetail(_ urlStr: String, _ script: String) {
        guard let url = URL(string: urlStr) else { return }
        injectPersist = script.isEmpty ? nil : script
        detailWeb.isHidden = false
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.setValue(uaMobile, forHTTPHeaderField: "User-Agent")
        detailWeb.load(req)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.mainWeb.evaluateJavaScript("window.__ghOpening && window.__ghOpening();", completionHandler: nil)
        }
    }

    private func closeDetail() {
        injectPersist = nil
        detailWeb.evaluateJavaScript("(function(){var v=document.querySelectorAll('video');for(var i=0;i<v.length;i++){try{v[i].pause()}catch(e){}}})()", completionHandler: nil)
        detailWeb.isHidden = true
        detailWeb.stopLoading()
        detailWeb.loadHTMLString("<html><body></body></html>", baseURL: nil)
        mainWeb.evaluateJavaScript("window.__ghClosed && window.__ghClosed();", completionHandler: nil)
    }

    private func reply(_ id: Int, _ obj: [String: Any]) {
        guard id >= 0,
              let data = try? JSONSerialization.data(withJSONObject: obj, options: []) else { return }
        let b64 = data.base64EncodedString()
        let js = "window.__gh(\(id),'\(b64)')"
        mainWeb.evaluateJavaScript(js, completionHandler: nil)
        detailWeb.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - 原生播放：地址推导

    /// 由作品详情地址推导出真正的播放页地址
    private func playPageURL(for detail: String) -> String? {
        let lower = detail.lowercased()
        guard let host = URL(string: detail)?.host?.lowercased() else { return nil }

        // 4K 站（国剧/日剧/美剧/韩剧/番剧/剧场版/豆瓣/最近更新/新片）
        if host.contains("cz4k") || host.contains("4kcz") {
            if lower.contains("/v_play/") { return detail }
            if let mid = firstMatch(detail, pattern: #"/movie/(\d+)"#) {
                let code = "mv_\(mid)-nm_1"
                let b64 = Data(code.utf8).base64EncodedString()
                return "https://www.4kcz.com/v_play/\(b64).html"
            }
            return nil
        }

        // 哔咪站（推荐 / 搜索）
        if host.contains("bimiacg") {
            if lower.contains("/play/") { return detail }
            if let bid = firstMatch(detail, pattern: #"/bangumi/(?:bi/)?(\d+)"#) {
                return "https://www.bimiacg14.net/bangumi/\(bid)/play/1/1/"
            }
            return nil
        }
        return nil
    }

    private func firstMatch(_ text: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, options: [], range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1 else { return nil }
        let r = m.range(at: 1)
        if r.location == NSNotFound { return nil }
        return ns.substring(with: r)
    }

    // MARK: - 原生播放：解析链路

    private func startPlay(_ id: Int, _ url: String, _ title: String) {
        guard pendingPlayId == -1 else {
            reply(id, ["ok": false, "msg": "正在解析中"])
            return
        }
        guard !url.isEmpty, let page = playPageURL(for: url) else {
            reply(id, ["ok": false, "msg": "该页面暂不支持原生播放"])
            return
        }
        pendingPlayId = id
        playDetailUrl = url
        playTitle = title
        playPageUrl = page
        playDepth = 0
        playTicks = 0
        triedFrames = []
        resolveLoad(page, referer: url)
    }

    private func resolveLoad(_ urlStr: String, referer: String) {
        playwrightStop()
        guard let url = URL(string: urlStr) else { failPlay("地址无效"); return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.setValue(uaMobile, forHTTPHeaderField: "User-Agent")
        if !referer.isEmpty { req.setValue(referer, forHTTPHeaderField: "Referer") }
        playWeb.load(req)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.pollPlay() }
    }

    private func playwrightStop() {
        playTimer?.invalidate()
        playTimer = nil
    }

    private func nudgePlayer() {
        // 静音触发一次播放，让播放器把真实地址请求出去
        let js = "(function(){try{var vs=document.querySelectorAll('video');for(var i=0;i<vs.length;i++){try{vs[i].muted=true;vs[i].play()}catch(e){}}}catch(e){}" +
            "try{var ifs=document.querySelectorAll('iframe');for(var j=0;j<ifs.length;j++){try{var w=ifs[j].contentWindow;try{if(w.artplayer)w.artplayer.play();if(w.art)w.art.play();}catch(e){}var cd=ifs[j].contentDocument;if(cd){var v2=cd.querySelectorAll('video');for(var k=0;k<v2.length;k++){try{v2[k].muted=true;v2[k].play()}catch(e){}}}}catch(e){}}}catch(e){}" +
            "return 'ok';})()"
        playWeb.evaluateJavaScript(js, completionHandler: nil)
    }

    private func pollPlay() {
        guard pendingPlayId >= 0 else { return }
        playTicks += 1
        if playTicks == 3 || playTicks == 8 { nudgePlayer() }

        playWeb.evaluateJavaScript(ViewController.extractJS) { value, _ in
            guard self.pendingPlayId >= 0 else { return }
            let text = (value as? String) ?? ""
            let obj = ViewController.jsonObject(text)
            let streams = (obj["streams"] as? [String]) ?? []
            let frames = (obj["frames"] as? [String]) ?? []

            if let s = streams.first {
                self.playStream(s)
                return
            }

            if self.playTicks >= 8, self.playDepth < 2 {
                if let f = frames.first(where: { !self.triedFrames.contains($0) && !$0.isEmpty }) {
                    self.triedFrames.append(f)
                    self.tryFrame(f)
                    return
                }
            }

            if self.playTicks >= 30 {
                self.failPlay("没有找到可播放的地址")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.pollPlay() }
        }
    }

    /// 先用 URLSession 直抓播放器壳页，抓不到再丢进 WebView
    private func tryFrame(_ frameUrl: String) {
        var req = URLRequest(url: URL(string: frameUrl) ?? URL(string: "about:blank")!,
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue(uaMobile, forHTTPHeaderField: "User-Agent")
        req.setValue(playPageUrl, forHTTPHeaderField: "Referer")

        URLSession.shared.dataTask(with: req) { data, _, _ in
            DispatchQueue.main.async {
                guard self.pendingPlayId >= 0 else { return }
                if let data = data,
                   let html = String(data: data, encoding: .utf8),
                   let stream = self.extractStream(from: html) {
                    self.playStream(stream)
                    return
                }
                if self.playDepth < 2 {
                    self.playDepth += 1
                    self.playTicks = 0
                    self.resolveLoad(frameUrl, referer: self.playDetailUrl)
                } else {
                    self.failPlay("播放器没有给出视频地址")
                }
            }
        }.resume()
    }

    private func extractStream(from html: String) -> String? {
        let patterns = [
            #"https?://[^\s"'<>()\\]+?\.(?:m3u8|mp4)(?:[^\s"'<>()\\]*)?"#,
            #"https?:\\/\\/[^\s"'<>]+?\.(?:m3u8|mp4)[^\s"'<>]*"#
        ]
        let texts = [html.replacingOccurrences(of: "\\/", with: "/"), html]
        for text in texts {
            for p in patterns {
                guard let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) else { continue }
                let ns = text as NSString
                let matches = re.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
                for m in matches {
                    var s = ns.substring(with: m.range)
                    s = s.replacingOccurrences(of: "\\/", with: "/")
                    s = s.replacingOccurrences(of: "&amp;", with: "&")
                    if s.contains("data:") { continue }
                    if s.contains("/cache/d41d8cd9") { continue }
                    if s.contains(".m3u8") || s.contains(".mp4") { return s }
                }
            }
        }
        return nil
    }

    private func playStream(_ stream: String) {
        let id = pendingPlayId
        pendingPlayId = -1
        playwrightStop()
        playWeb.stopLoading()
        playWeb.loadHTMLString("<html><body></body></html>", baseURL: nil)
        reply(id, ["ok": true, "url": stream])

        guard let url = URL(string: stream) else { return }
        let vc = PlayerViewController(stream: url, referer: playPageUrl, title: playTitle)
        vc.modalPresentationStyle = .fullScreen
        vc.modalTransitionStyle = .crossDissolve
        present(vc, animated: true, completion: nil)
    }

    private func failPlay(_ msg: String) {
        let id = pendingPlayId
        pendingPlayId = -1
        playwrightStop()
        playWeb.stopLoading()
        playWeb.loadHTMLString("<html><body></body></html>", baseURL: nil)
        reply(id, ["ok": false, "msg": msg])
    }

    private static func jsonObject(_ text: String) -> [String: Any] {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = obj as? [String: Any] else { return [:] }
        return dict
    }

    /// 在播放页里找真实视频地址：video / artplayer / 资源列表 / iframe
    private static let extractJS: String = "(function(){try{" +
        "var d=document,out={streams:[],frames:[],title:''};" +
        "function abs(u){try{return new URL(u,location.href).href}catch(e){return u||''}}" +
        "function add(s){if(!s)return; s=String(s).replace(/\\\\u002F/g,'/').replace(/&amp;/g,'&');" +
        "if(s.indexOf('data:')===0)return; if(s.indexOf('/cache/d41d8cd9')>=0)return;" +
        "if(s.indexOf('.m3u8')<0&&s.indexOf('.mp4')<0)return;" +
        "if(out.streams.indexOf(s)<0&&out.streams.length<10)out.streams.push(s);}" +
        "var bs=String.fromCharCode(92);" +
        "function clean(t){if(!t)return '';return t.split(bs+'/').join('/').split(bs+'u002F').join('/');}" +
        "function scan(t){if(!t)return;t=clean(t);var kinds=['.m3u8','.mp4'];" +
        "for(var ki=0;ki<kinds.length;ki++){var k=kinds[ki],pos=0;while(true){var idx=t.indexOf(k,pos);if(idx<0)break;" +
        "var st=t.lastIndexOf('http',idx);if(st>=0&&idx-st<600){var en=idx+k.length;" +
        "while(en<t.length&&'?#&=%/:._-abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'.indexOf(t.charAt(en))>=0)en++;" +
        "add(t.substring(st,en));}pos=idx+k.length;}}}" +
        "try{var h=d.querySelector('h1');out.title=((h&&h.textContent)||d.title||'').replace(/\\s+/g,' ').trim().slice(0,80);}catch(e){}" +
        "try{var vs=d.querySelectorAll('video');for(var i=0;i<vs.length;i++){add(vs[i].currentSrc);add(vs[i].getAttribute('src'));var ss=vs[i].querySelectorAll('source');for(var j=0;j<ss.length;j++)add(ss[j].getAttribute('src'));}}catch(e){}" +
        "try{var a=window.artplayer||window.art;if(a){add(a.url);if(a.option)add(a.option.url);}}catch(e){}" +
        "try{if(window.xingchaoArt){add(window.xingchaoArt.url);if(window.xingchaoArt.option)add(window.xingchaoArt.option.url);}}catch(e){}" +
        "try{var pe=performance.getEntriesByType('resource');for(var k=0;k<pe.length;k++)add(pe[k].name);}catch(e){}" +
        "try{scan(d.documentElement?d.documentElement.innerHTML:'');}catch(e){}" +
        "try{var ifs=d.querySelectorAll('iframe');for(var f=0;f<ifs.length&&f<6;f++){var fr=ifs[f];var src=fr.getAttribute('src');if(src&&src.indexOf('about:')!==0)out.frames.push(abs(src));" +
        "var cd=null;try{cd=fr.contentDocument}catch(e){}" +
        "if(cd){try{var v2=cd.querySelectorAll('video');for(var q=0;q<v2.length;q++){add(v2[q].currentSrc);add(v2[q].getAttribute('src'));}}catch(e){}" +
        "try{var w=fr.contentWindow;if(w.xingchaoArt){add(w.xingchaoArt.url);}}catch(e){}" +
        "try{scan(cd.documentElement?cd.documentElement.innerHTML:'');}catch(e){}" +
        "try{var fp=fr.contentWindow.performance.getEntriesByType('resource');for(var z=0;z<fp.length;z++)add(fp[z].name);}catch(e){}}}}catch(e){}" +
        "return JSON.stringify(out);}catch(e){return '{\"streams\":[],\"frames\":[],\"title\":\"\"}'}})()"

    // MARK: - navigation

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView == scrapeWeb {
            startScrapePoll()
        } else if webView == detailWeb, let js = injectPersist {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                webView.evaluateJavaScript(js, completionHandler: nil)
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView == scrapeWeb { finishScrape(nil) }
        if webView == playWeb && pendingPlayId >= 0 { failPlay("页面加载失败") }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView == scrapeWeb { finishScrape(nil) }
        if webView == playWeb && pendingPlayId >= 0 { failPlay("页面加载失败") }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(.allow)
    }
}

// MARK: - 原生播放页

final class PlayerViewController: UIViewController {

    private let stream: URL
    private let referer: String
    private let movieTitle: String

    private var player: AVPlayer?
    private var playerLayer: AVPlayerLayer?
    private var timeObserver: Any?

    private let topBar = UIView()
    private let bottomBar = UIView()
    private let backButton = UIButton(type: .system)
    private let titleLabel = UILabel()
    private let playButton = UIButton(type: .system)
    private let back10Button = UIButton(type: .system)
    private let forward10Button = UIButton(type: .system)
    private let slider = UISlider()
    private let curLabel = UILabel()
    private let durLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let tipLabel = UILabel()
    private var hideTimer: Timer?
    private var scrubbing = false

    init(stream: URL, referer: String, title: String) {
        self.stream = stream
        self.referer = referer
        self.movieTitle = title
        super.init(nibName: nil, bundle: nil)
        modalPresentationCapturesStatusBarAppearance = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let asset = AVURLAsset(url: stream, options: [
            "AVURLAssetHTTPHeaderFieldsKey": [
                "Referer": referer,
                "User-Agent": ViewController.kUA
            ]
        ])
        let item = AVPlayerItem(asset: asset)
        let p = AVPlayer(playerItem: item)
        p.automaticallyWaitsToMinimizeStalling = true
        player = p

        let layer = AVPlayerLayer(player: p)
        layer.videoGravity = .resizeAspect
        layer.frame = view.bounds
        layer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.layer.addSublayer(layer)
        playerLayer = layer

        buildTopBar()
        buildBottomBar()

        spinner.color = .white
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        spinner.startAnimating()

        tipLabel.text = "视频正在加载中…"
        tipLabel.textColor = UIColor.white.withAlphaComponent(0.85)
        tipLabel.font = UIFont.systemFont(ofSize: 14, weight: .bold)
        tipLabel.textAlignment = .center
        tipLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tipLabel)

        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -10),
            tipLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            tipLabel.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 12)
        ])

        addObservers(item: item)
        installTimeObserver()
        p.play()
        UIApplication.shared.isIdleTimerDisabled = true
        scheduleHide()

        let tap = UITapGestureRecognizer(target: self, action: #selector(toggleBars))
        tap.delegate = self
        view.addGestureRecognizer(tap)
    }

    private func buildTopBar() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        view.addSubview(topBar)

        backButton.translatesAutoresizingMaskIntoConstraints = false
        backButton.setTitle("‹", for: .normal)
        backButton.setTitleColor(.white, for: .normal)
        backButton.titleLabel?.font = UIFont.systemFont(ofSize: 26, weight: .bold)
        backButton.addTarget(self, action: #selector(closeSelf), for: .touchUpInside)
        topBar.addSubview(backButton)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = movieTitle
        titleLabel.textColor = .white
        titleLabel.font = UIFont.systemFont(ofSize: 16, weight: .bold)
        titleLabel.lineBreakMode = .byTruncatingTail
        topBar.addSubview(titleLabel)

        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topBar.topAnchor.constraint(equalTo: view.topAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 48),

            backButton.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 10),
            backButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            backButton.widthAnchor.constraint(equalToConstant: 40),
            backButton.heightAnchor.constraint(equalToConstant: 40),

            titleLabel.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -16),
            titleLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor)
        ])
    }

    private func buildBottomBar() {
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        view.addSubview(bottomBar)

        [playButton, back10Button, forward10Button].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            $0.setTitleColor(.white, for: .normal)
            $0.titleLabel?.font = UIFont.systemFont(ofSize: 22, weight: .bold)
            bottomBar.addSubview($0)
        }
        playButton.setTitle("❚❚", for: .normal)
        back10Button.setTitle("↺", for: .normal)
        forward10Button.setTitle("↻", for: .normal)
        playButton.addTarget(self, action: #selector(togglePlay), for: .touchUpInside)
        back10Button.addTarget(self, action: #selector(jumpBack), for: .touchUpInside)
        forward10Button.addTarget(self, action: #selector(jumpForward), for: .touchUpInside)

        [curLabel, durLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            $0.textColor = .white
            $0.font = UIFont.systemFont(ofSize: 12, weight: .bold)
            $0.text = "00:00"
        }
        bottomBar.addSubview(curLabel)
        bottomBar.addSubview(durLabel)

        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.minimumValue = 0
        slider.maximumValue = 1
        slider.minimumTrackTintColor = UIColor(red: 0.18, green: 0.5, blue: 0.93, alpha: 1)
        slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.3)
        slider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderStart), for: [.touchDown])
        slider.addTarget(self, action: #selector(sliderEnd), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        bottomBar.addSubview(slider)

        NSLayoutConstraint.activate([
            bottomBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bottomBar.heightAnchor.constraint(equalToConstant: 86),

            playButton.centerXAnchor.constraint(equalTo: bottomBar.centerXAnchor),
            playButton.bottomAnchor.constraint(equalTo: bottomBar.bottomAnchor, constant: -12),
            playButton.widthAnchor.constraint(equalToConstant: 54),
            playButton.heightAnchor.constraint(equalToConstant: 34),

            back10Button.trailingAnchor.constraint(equalTo: playButton.leadingAnchor, constant: -36),
            back10Button.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
            forward10Button.leadingAnchor.constraint(equalTo: playButton.trailingAnchor, constant: 36),
            forward10Button.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),

            curLabel.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: 16),
            curLabel.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
            durLabel.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -16),
            durLabel.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),

            slider.leadingAnchor.constraint(equalTo: curLabel.trailingAnchor, constant: 10),
            slider.trailingAnchor.constraint(equalTo: durLabel.leadingAnchor, constant: -10),
            slider.centerYAnchor.constraint(equalTo: playButton.centerYAnchor)
        ])
    }

    private func addObservers(item: AVPlayerItem) {
        NotificationCenter.default.addObserver(self, selector: #selector(itemFailed), name: .AVPlayerItemFailedToPlayToEndTime, object: item)
        item.addObserver(self, forKeyPath: #keyPath(AVPlayerItem.status), options: [.new], context: nil)
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == #keyPath(AVPlayerItem.status), let item = object as? AVPlayerItem {
            if item.status == .readyToPlay { hideLoading() }
            if item.status == .failed { showError("视频加载失败，请返回重试") }
        }
    }

    @objc private func itemFailed() { showError("视频加载失败，请返回重试") }

    private func hideLoading() {
        spinner.stopAnimating()
        tipLabel.isHidden = true
    }

    private func showError(_ text: String) {
        spinner.stopAnimating()
        tipLabel.isHidden = false
        tipLabel.text = text
    }

    private func installTimeObserver() {
        guard let p = player else { return }
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] t in
            guard let self = self, !self.scrubbing else { return }
            let cur = CMTimeGetSeconds(t)
            let dur = CMTimeGetSeconds(p.currentItem?.duration ?? .indefinite)
            if cur.isFinite { self.curLabel.text = PlayerViewController.timeText(cur) }
            if dur.isFinite && dur > 0 {
                self.slider.maximumValue = Float(dur)
                self.slider.value = Float(cur)
                self.durLabel.text = PlayerViewController.timeText(dur)
            }
        }
    }

    private static func timeText(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "00:00" }
        let total = Int(s.rounded())
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    @objc private func sliderStart() { scrubbing = true }

    @objc private func sliderChanged() {
        curLabel.text = PlayerViewController.timeText(Double(slider.value))
    }

    @objc private func sliderEnd() {
        let target = CMTime(seconds: Double(slider.value), preferredTimescale: 600)
        player?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        scrubbing = false
    }

    @objc private func togglePlay() {
        guard let p = player else { return }
        if p.timeControlStatus == .playing {
            p.pause()
            playButton.setTitle("▶", for: .normal)
            invalidateHide()
        } else {
            p.play()
            playButton.setTitle("❚❚", for: .normal)
            scheduleHide()
        }
    }

    @objc private func jumpBack() {
        guard let p = player else { return }
        let t = CMTimeGetSeconds(p.currentTime()) - 10
        p.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600))
        invalidateHide()
    }

    @objc private func jumpForward() {
        guard let p = player else { return }
        let cur = CMTimeGetSeconds(p.currentTime())
        let dur = CMTimeGetSeconds(p.currentItem?.duration ?? .indefinite)
        let t = dur.isFinite ? min(dur, cur + 10) : cur + 10
        p.seek(to: CMTime(seconds: t, preferredTimescale: 600))
        invalidateHide()
    }

    @objc private func toggleBars() {
        let hidden = topBar.alpha < 0.5
        UIView.animate(withDuration: 0.2) {
            self.topBar.alpha = hidden ? 1 : 0
            self.bottomBar.alpha = hidden ? 1 : 0
        }
        if hidden { scheduleHide() } else { invalidateHide() }
    }

    private func invalidateHide() {
        hideTimer?.invalidate()
        hideTimer = nil
    }

    private func scheduleHide() {
        invalidateHide()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            if self.player?.timeControlStatus == .playing {
                UIView.animate(withDuration: 0.25) {
                    self.topBar.alpha = 0
                    self.bottomBar.alpha = 0
                }
            }
        }
    }

    @objc private func closeSelf() {
        dismiss(animated: true, completion: nil)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        playerLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    deinit {
        invalidateHide()
        if let to = timeObserver { player?.removeTimeObserver(to) }
        if let item = player?.currentItem {
            item.removeObserver(self, forKeyPath: #keyPath(AVPlayerItem.status))
        }
        NotificationCenter.default.removeObserver(self)
        player?.pause()
    }
}

extension PlayerViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // 点击控件不触发显示/隐藏
        let point = touch.location(in: view)
        if topBar.frame.contains(point) || bottomBar.frame.contains(point) { return false }
        return true
    }
}
