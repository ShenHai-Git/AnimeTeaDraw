// 动漫茶绘 iOS
import UIKit
import WebKit
import AVFoundation

struct Episode {
    let num: String
    let label: String
    let url: String
}

struct PlayInfo {
    let stream: String
    let episodes: [Episode]
    let title: String
    let pageUrl: String
}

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
    private var resolving = false
    private var resolveDetailUrl = ""
    private var resolveTitle = ""
    private var resolvePageUrl = ""
    private var resolveDepth = 0
    private var resolveTicks = 0
    private var resolveTried: [String] = []
    private var resolveDone: ((PlayInfo?) -> Void)?
    private var lastDetailUrl = ""
    private var playerPage: PlayPageViewController?
    private var currentPlayTitle = ""
    private var currentPlayDetail = ""
    private var currentPlayCover = ""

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
        cfg.setURLSchemeHandler(GhImageHandler.shared, forURLScheme: "ghimg")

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
            if let c = body["cover"] as? String, !c.isEmpty { currentPlayCover = c }
            startPlay(id, url, title)
        case "open":
            let url = body["url"] as? String ?? ""
            let script = body["script"] as? String ?? ""
            openDetail(url, script)
        case "close":
            closeDetail()
        case "accPull":
            accPull(id)
        case "accPush":
            accPush(id, body["json"] as? String ?? "")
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

    // MARK: - 账号库（与安卓共用 gongheguo-accounts 仓库）

    private static let accToken = "github_pat_11CDHMOSQ0Gvh0TphnRN3K_" + "Qla1qwYTXs7tnCieeGVyh59avWoFe8ul6afqedOoKmw7XESQJTAsz2MUZFH"
    private static let accURL = "https://api.github.com/repos/ShenHai-Git/gongheguo-accounts/contents/accounts.json"

    private static func accHeaders(raw: Bool) -> [String: String] {
        return ["Authorization": "Bearer \(accToken)",
                "Accept": raw ? "application/vnd.github.raw" : "application/vnd.github+json",
                "User-Agent": "AnimeTeaDraw",
                "X-GitHub-Api-Version": "2022-11-28"]
    }

    private func accPull(_ id: Int) {
        guard let u = URL(string: ViewController.accURL) else {
            reply(id, ["ok": false]); return
        }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        for (k, v) in ViewController.accHeaders(raw: true) { req.setValue(v, forHTTPHeaderField: k) }
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self = self else { return }
            guard let d = data, let text = String(data: d, encoding: .utf8),
                  text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") else {
                DispatchQueue.main.async { self.reply(id, ["ok": false]) }
                return
            }
            let s = Data(text.utf8).base64EncodedString()
            DispatchQueue.main.async { self.reply(id, ["ok": true, "s": s]) }
        }.resume()
    }

    private func accPush(_ id: Int, _ json: String) {
        guard let u = URL(string: ViewController.accURL), !json.isEmpty else {
            reply(id, ["ok": false]); return
        }
        var tries = 0
        func attempt() {
            var mreq = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            for (k, v) in ViewController.accHeaders(raw: false) { mreq.setValue(v, forHTTPHeaderField: k) }
            URLSession.shared.dataTask(with: mreq) { [weak self] data, _, _ in
                guard let self = self else { return }
                var sha = ""
                if let d = data, let any = try? JSONSerialization.jsonObject(with: d, options: []),
                   let obj = any as? [String: Any] {
                    sha = obj["sha"] as? String ?? ""
                }
                var payload: [String: Any] = ["message": "account",
                                              "content": Data(json.utf8).base64EncodedString(),
                                              "branch": "main"]
                if !sha.isEmpty { payload["sha"] = sha }
                var preq = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
                preq.httpMethod = "PUT"
                for (k, v) in ViewController.accHeaders(raw: false) { preq.setValue(v, forHTTPHeaderField: k) }
                preq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                preq.httpBody = try? JSONSerialization.data(withJSONObject: payload, options: [])
                URLSession.shared.dataTask(with: preq) { [weak self] _, resp, _ in
                    guard let self = self else { return }
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if code == 200 || code == 201 {
                        DispatchQueue.main.async { self.reply(id, ["ok": true]) }
                    } else if code == 409 || code == 422, tries < 2 {
                        tries += 1
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { attempt() }
                    } else {
                        DispatchQueue.main.async { self.reply(id, ["ok": false, "code": code]) }
                    }
                }.resume()
            }.resume()
        }
        attempt()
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

    private func playPageURL(for detail: String) -> String? {
        let lower = detail.lowercased()
        guard let host = URL(string: detail)?.host?.lowercased() else { return nil }

        if host.contains("cz4k") || host.contains("4kcz") {
            if lower.contains("/v_play/") { return detail }
            if let mid = firstMatch(detail, pattern: #"/movie/(\d+)"#) {
                let code = "mv_\(mid)-nm_1"
                let b64 = Data(code.utf8).base64EncodedString()
                return "https://www.4kcz.com/v_play/\(b64).html"
            }
            return nil
        }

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
        guard !resolving else {
            reply(id, ["ok": false, "msg": "正在解析中"])
            return
        }
        guard !url.isEmpty, let page = playPageURL(for: url) else {
            reply(id, ["ok": false, "msg": "该页面暂不支持原生播放"])
            return
        }
        beginResolve(pageUrl: page, referer: url, title: title) { [weak self] info in
            guard let self = self else { return }
            if let info = info {
                self.reply(id, ["ok": true, "url": info.stream])
                self.lastDetailUrl = url
                self.currentPlayDetail = url
                self.currentPlayTitle = title.isEmpty ? info.title : title
                self.presentPlay(info)
            } else {
                self.reply(id, ["ok": false, "msg": "没有找到可播放的地址"])
            }
        }
    }

    private func beginResolve(pageUrl: String, referer: String, title: String,
                              done: @escaping (PlayInfo?) -> Void) {
        resolving = true
        resolveDetailUrl = referer
        resolveTitle = title
        resolvePageUrl = pageUrl
        resolveDepth = 0
        resolveTicks = 0
        resolveTried = []
        resolveDone = done
        resolveLoad(pageUrl, referer: referer)
    }

    private func resolveLoad(_ urlStr: String, referer: String) {
        playwrightStop()
        guard let url = URL(string: urlStr) else { finishResolve(nil); return }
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

    private var playTimer: Timer?

    private func nudgePlayer() {
        let js = "(function(){try{var vs=document.querySelectorAll('video');for(var i=0;i<vs.length;i++){try{vs[i].muted=true;vs[i].play()}catch(e){}}}catch(e){}" +
            "try{var ifs=document.querySelectorAll('iframe');for(var j=0;j<ifs.length;j++){try{var w=ifs[j].contentWindow;try{if(w.artplayer)w.artplayer.play();if(w.art)w.art.play();}catch(e){}var cd=ifs[j].contentDocument;if(cd){var v2=cd.querySelectorAll('video');for(var k=0;k<v2.length;k++){try{v2[k].muted=true;v2[k].play()}catch(e){}}}}catch(e){}}}catch(e){}" +
            "return 'ok';})()"
        playWeb.evaluateJavaScript(js, completionHandler: nil)
    }

    private func pollPlay() {
        guard resolving else { return }
        resolveTicks += 1
        if resolveTicks == 3 || resolveTicks == 8 { nudgePlayer() }

        playWeb.evaluateJavaScript(ViewController.extractJS) { value, _ in
            guard self.resolving else { return }
            let text = (value as? String) ?? ""
            let obj = ViewController.jsonObject(text)
            let streams = (obj["streams"] as? [String]) ?? []
            let frames = (obj["frames"] as? [String]) ?? []

            if let s = streams.first {
                self.finishResolve(self.makeInfo(stream: s, obj: obj))
                return
            }

            if self.resolveTicks >= 8, self.resolveDepth < 2 {
                if let f = frames.first(where: { !self.resolveTried.contains($0) && !$0.isEmpty }) {
                    self.resolveTried.append(f)
                    self.tryFrame(f)
                    return
                }
            }

            if self.resolveTicks >= 30 {
                self.finishResolve(nil)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.pollPlay() }
        }
    }

    private func makeInfo(stream: String, obj: [String: Any]) -> PlayInfo {
        var eps: [Episode] = []
        var seen = Set<String>()
        if let raw = obj["eps"] as? [[String: Any]] {
            for e in raw {
                let u = (e["u"] as? String) ?? ""
                let n = (e["n"] as? String) ?? ""
                let l = (e["l"] as? String) ?? n
                if u.isEmpty || n.isEmpty { continue }
                if seen.contains(u) { continue }
                seen.insert(u)
                eps.append(Episode(num: n, label: l, url: u))
            }
        }
        eps.sort { (Int($0.num) ?? 0) < (Int($1.num) ?? 0) }

        let rawTitle = ((obj["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? resolveTitle : rawTitle
        return PlayInfo(stream: stream, episodes: eps, title: title, pageUrl: resolvePageUrl)
    }

    private func tryFrame(_ frameUrl: String) {
        var req = URLRequest(url: URL(string: frameUrl) ?? URL(string: "about:blank")!,
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue(uaMobile, forHTTPHeaderField: "User-Agent")
        req.setValue(resolvePageUrl, forHTTPHeaderField: "Referer")

        URLSession.shared.dataTask(with: req) { data, _, _ in
            DispatchQueue.main.async {
                guard self.resolving else { return }
                if let data = data,
                   let html = String(data: data, encoding: .utf8),
                   let stream = self.extractStream(from: html) {
                    self.finishResolve(self.makeInfo(stream: stream, obj: [:]))
                    return
                }
                if self.resolveDepth < 2 {
                    self.resolveDepth += 1
                    self.resolveTicks = 0
                    self.resolveLoad(frameUrl, referer: self.resolveDetailUrl)
                } else {
                    self.finishResolve(nil)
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

    private func finishResolve(_ info: PlayInfo?) {
        resolving = false
        playwrightStop()
        playWeb.stopLoading()
        playWeb.loadHTMLString("<html><body></body></html>", baseURL: nil)
        let done = resolveDone
        resolveDone = nil
        done?(info)
    }

    private func presentPlay(_ info: PlayInfo) {
        if let existing = playerPage {
            existing.play(info: info)
            return
        }
        let page = PlayPageViewController(info: info)
        page.onSelectEpisode = { [weak self] ep, pg in
            self?.resolveEpisode(ep, page: pg)
        }
        page.onToggleFav = { [weak self, weak page] in
            guard let self = self, let page = page else { return }
            self.toggleFav(page)
        }
        page.onCloseSelf = { [weak self] in
            self?.playerPage = nil
        }
        page.modalPresentationStyle = .fullScreen
        page.modalTransitionStyle = .coverVertical
        playerPage = page
        present(page, animated: true, completion: nil)
        refreshFavState(page)
    }

    private func jsString(_ s: String) -> String {
        let d = try? JSONSerialization.data(withJSONObject: [s], options: [])
        let arr = d.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }

    private func refreshFavState(_ page: PlayPageViewController) {
        let u = jsString(currentPlayDetail)
        let js = "window.__ghIsFav ? window.__ghIsFav(\(u)) : '0'"
        mainWeb.evaluateJavaScript(js) { [weak page] value, _ in
            guard let page = page else { return }
            let on = (value as? String) == "1" || (value as? NSNumber)?.boolValue == true
            DispatchQueue.main.async { page.setFav(on) }
        }
    }

    private func toggleFav(_ page: PlayPageViewController) {
        let obj: [String: Any] = ["url": currentPlayDetail, "title": currentPlayTitle, "img": currentPlayCover]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
              let arg = String(data: data, encoding: .utf8) else {
            page.toast("收藏失败")
            return
        }
        let js = "window.__ghToggleFav ? window.__ghToggleFav(\(arg)) : '0'"
        mainWeb.evaluateJavaScript(js) { [weak page] value, _ in
            guard let page = page else { return }
            if let s = value as? String, s == "-1" {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    page.toast("请先登录")
                    page.dismiss(animated: true) {
                        self.playerPage = nil
                        self.mainWeb.evaluateJavaScript("showPage('login')", completionHandler: nil)
                    }
                }
                return
            }
            let on = (value as? String) == "1" || (value as? NSNumber)?.boolValue == true
            DispatchQueue.main.async {
                page.setFav(on)
                page.toast(on ? "已收藏" : "已取消收藏")
            }
        }
    }

    private func resolveEpisode(_ ep: Episode, page: PlayPageViewController) {
        guard !resolving else {
            page.toast("正在解析中…")
            return
        }
        page.setLoading(true)
        beginResolve(pageUrl: ep.url, referer: lastDetailUrl, title: page.movieTitle) { [weak page] info in
            guard let page = page else { return }
            page.setLoading(false)
            if let info = info {
                page.play(info: info)
            } else {
                page.toast("这一集暂时无法播放")
            }
        }
    }

    private static func jsonObject(_ text: String) -> [String: Any] {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = obj as? [String: Any] else { return [:] }
        return dict
    }

    /// 在播放页里找真实视频地址和集数
    private static let extractJS: String = "(function(){" +
        "try{" +
        "var d=document,out={streams:[],frames:[],title:'',eps:[],cur:''};" +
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
        "try{out.cur=location.href;}catch(e){}" +
        "try{var hz=d.querySelector('.jujiinfo h3');if(hz&&hz.textContent){var zt=(hz.textContent||'').replace(/\\s+/g,'').slice(0,80);if(zt)out.title=zt;}}catch(e){}" +
        "try{" +
        "var links=d.querySelectorAll('a[href]');var seen={};" +
        "for(var li=0;li<links.length&&out.eps.length<300;li++){" +
        "var a=links[li],hr=a.getAttribute('href')||'',tx=(a.textContent||'').replace(/\\s+/g,'').trim();" +
        "if(!hr)continue;" +
        "var isPlay=(hr.indexOf('/v_play/')>=0)||(/\\/play\\/\\d+/.test(hr));if(!isPlay)continue;" +
        "var mm=tx.match(/\\d{1,4}/);if(!mm)continue;" +
        "if(!/^(第?\\d{1,4}[集话]?|EP?\\d{1,4}|更新至第?\\d{1,4}[集话]?)$/i.test(tx))continue;" +
        "var uu=abs(hr);if(seen[uu])continue;seen[uu]=1;" +
        "var on=(uu===location.href)||/(^|\\s)(on|active|cur|current|selected|pbplay)(\\s|$)/i.test(a.className||'');" +
        "out.eps.push({n:mm[0],l:tx,u:uu,on:on});}" +
        "}catch(e){}" +
        "try{var jas=d.querySelectorAll('.juji_list a');" +
        "for(var ji=0;ji<jas.length&&out.eps.length<300;ji++){" +
        "var j=jas[ji],jt=(j.textContent||'').replace(/\\s+/g,'');" +
        "var jm=jt.match(/\\d{1,4}/);var jn=jm?jm[0]:String(ji+1);" +
        "var ju=abs(j.getAttribute('href')||'');if(!ju||seen[ju])continue;seen[ju]=1;" +
        "var jon=(String(j.className||'').indexOf('pbplay')>=0)||ju===location.href;" +
        "out.eps.push({n:jn,l:jt||jn,u:ju,on:jon});}" +
        "}catch(e){}" +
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
        "return JSON.stringify(out);}catch(e){return '{\"streams\":[],\"frames\":[],\"title\":\"\",\"eps\":[],\"cur\":\"\"}'}})()"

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
        if webView == playWeb && resolving { finishResolve(nil) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView == scrapeWeb { finishScrape(nil) }
        if webView == playWeb && resolving { finishResolve(nil) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(.allow)
    }
}

// MARK: - 原生播放页（竖屏播放 + 选集 + 全屏转横屏）

final class PlayPageViewController: UIViewController {

    private var info: PlayInfo
    private var referer: String
    var movieTitle: String
    private var episodes: [Episode]
    private var currentUrl: String

    var onSelectEpisode: ((Episode, PlayPageViewController) -> Void)?
    var onToggleFav: (() -> Void)?
    var onCloseSelf: (() -> Void)?

    private var player: AVPlayer?
    private var playerLayer: AVPlayerLayer?
    private var timeObserver: Any?
    private var item: AVPlayerItem?

    private let brand = UIColor(red: 0.184, green: 0.502, blue: 0.929, alpha: 1.0)
    private let chipBg = UIColor(red: 0.949, green: 0.953, blue: 0.961, alpha: 1.0)
    private let chipText = UIColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1.0)

    // 竖屏
    private let videoBox = UIView()
    private let detailsScroll = UIScrollView()
    private let contentView = UIView()
    private let titleLabel = UILabel()
    private let metaLabel = UILabel()
    private let epHeader = UILabel()
    private let epScroll = UIScrollView()
    private let epRow = UIView()
    private let backButton = UIButton(type: .system)
    private let pFav = UIButton(type: .system)
    private let pRev = UIButton(type: .system)
    private let tipLabel = UILabel()
    private var reversed = false
    private var favOn = false

    // 竖屏控制
    private let pBar = UIView()
    private let pPlay = UIButton(type: .system)
    private let pSlider = UISlider()
    private let pCur = UILabel()
    private let pDur = UILabel()
    private let pFull = UIButton(type: .system)

    // 全屏控制
    private let fsTopBar = UIView()
    private let fsTitle = UILabel()
    private let fsFav = UIButton(type: .system)
    private let fRev = UIButton(type: .system)
    private let fsExit = UIButton(type: .system)
    private let fsBottom = UIView()
    private let fsRow1 = UIView()
    private let fsRow2 = UIView()
    private let fPlay = UIButton(type: .system)
    private let fBack10 = UIButton(type: .system)
    private let fFwd10 = UIButton(type: .system)
    private let fEp = UIButton(type: .system)
    private let fExit = UIButton(type: .system)
    private let fSlider = UISlider()
    private let fCur = UILabel()
    private let fDur = UILabel()
    private let spinner = UIActivityIndicatorView(style: .whiteLarge)

    // 选集面板
    private let panel = UIView()
    private let panelTitle = UILabel()
    private let panelScroll = UIScrollView()
    private let panelContent = UIView()
    private var panelOpen = false
    private var panelWidth: CGFloat = 300

    private var hideTimer: Timer?
    private var scrubbing = false
    private var isFullscreen = false
    private var barsHidden = false
    private var loadingOverlay = UIView()
    private var loadingLabel = UILabel()

    init(info: PlayInfo) {
        self.info = info
        self.referer = info.pageUrl
        self.movieTitle = info.title
        self.episodes = info.episodes
        self.currentUrl = info.pageUrl
        super.init(nibName: nil, bundle: nil)
        modalPresentationCapturesStatusBarAppearance = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var prefersStatusBarHidden: Bool { isFullscreen }
    override var prefersHomeIndicatorAutoHidden: Bool { isFullscreen }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        isFullscreen ? .landscapeRight : .portrait
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white

        buildVideoBox()
        buildDetails()
        buildFullscreen()

        loadingOverlay.backgroundColor = UIColor(white: 0.06, alpha: 1)
        loadingOverlay.isHidden = true
        view.addSubview(loadingOverlay)
        loadingLabel.text = "视频正在加载中…"
        loadingLabel.textColor = .white
        loadingLabel.font = UIFont.systemFont(ofSize: 14, weight: .bold)
        loadingLabel.textAlignment = .center
        loadingOverlay.addSubview(loadingLabel)

        spinner.color = .white
        videoBox.addSubview(spinner)

        tipLabel.textColor = .white
        tipLabel.font = UIFont.systemFont(ofSize: 13, weight: .bold)
        tipLabel.textAlignment = .center
        tipLabel.numberOfLines = 2
        tipLabel.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        tipLabel.layer.cornerRadius = 8
        tipLabel.clipsToBounds = true
        tipLabel.isHidden = true
        view.addSubview(tipLabel)

        loadStream(info.stream)
        UIApplication.shared.isIdleTimerDisabled = true

        let tap = UITapGestureRecognizer(target: self, action: #selector(onTapVideo))
        tap.delegate = self
        videoBox.addGestureRecognizer(tap)
    }

    // MARK: - 竖屏 UI

    private func buildVideoBox() {
        videoBox.backgroundColor = .black
        videoBox.clipsToBounds = true
        view.addSubview(videoBox)

        backButton.setTitle("‹", for: .normal)
        backButton.setTitleColor(.white, for: .normal)
        backButton.titleLabel?.font = UIFont.systemFont(ofSize: 26, weight: .bold)
        backButton.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        backButton.layer.cornerRadius = 18
        backButton.addTarget(self, action: #selector(closeSelf), for: .touchUpInside)
        videoBox.addSubview(backButton)

        pFav.setTitle("☆", for: .normal)
        pFav.setTitleColor(.white, for: .normal)
        pFav.titleLabel?.font = UIFont.systemFont(ofSize: 20, weight: .bold)
        pFav.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        pFav.layer.cornerRadius = 18
        pFav.addTarget(self, action: #selector(tapFav), for: .touchUpInside)
        videoBox.addSubview(pFav)

        pBar.backgroundColor = UIColor.black.withAlphaComponent(0.4)
        videoBox.addSubview(pBar)

        pPlay.setTitle("▶", for: .normal)
        pPlay.setTitleColor(.white, for: .normal)
        pPlay.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .bold)
        pPlay.addTarget(self, action: #selector(togglePlay), for: .touchUpInside)
        pBar.addSubview(pPlay)

        pSlider.minimumValue = 0
        pSlider.maximumValue = 1
        pSlider.minimumTrackTintColor = brand
        pSlider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.35)
        pSlider.setThumbImage(UIImage(), for: .normal)
        pSlider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
        pSlider.addTarget(self, action: #selector(sliderStart), for: [.touchDown])
        pSlider.addTarget(self, action: #selector(sliderEnd), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        pBar.addSubview(pSlider)

        pCur.textColor = .white
        pCur.font = UIFont.systemFont(ofSize: 11, weight: .bold)
        pCur.text = "00:00"
        pCur.textAlignment = .center
        pBar.addSubview(pCur)

        pDur.textColor = UIColor.white.withAlphaComponent(0.8)
        pDur.font = UIFont.systemFont(ofSize: 11, weight: .bold)
        pDur.text = "00:00"
        pDur.textAlignment = .right
        pBar.addSubview(pDur)

        if let img = UIImage(systemName: "arrow.up.left.and.arrow.down.right") {
            pFull.setImage(img, for: .normal)
            pFull.tintColor = .white
        } else {
            pFull.setTitle("⛶", for: .normal)
        }
        pFull.setTitleColor(.white, for: .normal)
        pFull.titleLabel?.font = UIFont.systemFont(ofSize: 18, weight: .bold)
        pFull.addTarget(self, action: #selector(enterFullscreen), for: .touchUpInside)
        pBar.addSubview(pFull)
    }

    private func buildDetails() {
        detailsScroll.backgroundColor = .white
        detailsScroll.showsVerticalScrollIndicator = false
        view.addSubview(detailsScroll)
        contentView.backgroundColor = .white
        detailsScroll.addSubview(contentView)

        titleLabel.text = movieTitle
        titleLabel.textColor = UIColor(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)
        titleLabel.font = UIFont.systemFont(ofSize: 18, weight: .bold)
        titleLabel.numberOfLines = 2
        contentView.addSubview(titleLabel)

        metaLabel.text = "动漫茶绘 · 原生播放"
        metaLabel.textColor = UIColor(red: 0.45, green: 0.47, blue: 0.5, alpha: 1)
        metaLabel.font = UIFont.systemFont(ofSize: 12, weight: .bold)
        contentView.addSubview(metaLabel)

        epHeader.text = "选集"
        epHeader.textColor = UIColor(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)
        epHeader.font = UIFont.systemFont(ofSize: 17, weight: .bold)
        contentView.addSubview(epHeader)

        pRev.setTitle("倒序 ↓", for: .normal)
        pRev.setTitleColor(brand, for: .normal)
        pRev.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .bold)
        pRev.addTarget(self, action: #selector(toggleReverse), for: .touchUpInside)
        contentView.addSubview(pRev)

        epScroll.showsHorizontalScrollIndicator = false
        epScroll.alwaysBounceHorizontal = true
        contentView.addSubview(epScroll)
        epScroll.addSubview(epRow)
        rebuildPortraitChips()
    }

    private func rebuildPortraitChips() {
        epRow.subviews.forEach { $0.removeFromSuperview() }
        let chipW: CGFloat = 52
        let chipH: CGFloat = 46
        let gap: CGFloat = 8
        var x: CGFloat = 0
        if episodes.isEmpty {
            let lab = UILabel(frame: CGRect(x: 0, y: 0, width: 220, height: chipH))
            lab.text = "正在获取选集…"
            lab.textColor = UIColor(red: 0.55, green: 0.57, blue: 0.6, alpha: 1)
            lab.font = UIFont.systemFont(ofSize: 13, weight: .bold)
            epRow.addSubview(lab)
        }
        for ep in orderedEpisodes {
            let btn = makeChip(ep: ep, width: chipW, height: chipH)
            btn.frame = CGRect(x: x, y: 0, width: chipW, height: chipH)
            epRow.addSubview(btn)
            x += chipW + gap
        }
        let width = max(x, 240)
        epRow.frame = CGRect(x: 0, y: 0, width: width, height: chipH)
        epScroll.contentSize = CGSize(width: width + 32, height: chipH)
    }

    private func makeChip(ep: Episode, width: CGFloat, height: CGFloat) -> UIButton {
        let on = ep.url == currentUrl || (!currentEpNum().isEmpty && ep.num == currentEpNum())
        let btn = UIButton(type: .custom)
        btn.setTitle(shortLabel(ep.num), for: .normal)
        btn.setTitleColor(on ? .white : chipText, for: .normal)
        btn.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .bold)
        btn.backgroundColor = on ? brand : chipBg
        btn.layer.cornerRadius = 8
        btn.tag = episodes.firstIndex(where: { $0.url == ep.url }) ?? 0
        btn.addTarget(self, action: #selector(tapEpisode(_:)), for: .touchUpInside)
        return btn
    }

    private func shortLabel(_ n: String) -> String {
        return n
    }

    private func currentEpNum() -> String {
        if let ep = episodes.first(where: { $0.url == currentUrl }) { return ep.num }
        return ""
    }

    private var orderedEpisodes: [Episode] {
        return reversed ? Array(episodes.reversed()) : episodes
    }

    @objc private func toggleReverse() {
        reversed.toggle()
        rebuildPortraitChips()
        rebuildPanelChips()
        updateRevTitles()
        view.setNeedsLayout()
    }

    private func updateRevTitles() {
        let t = reversed ? "正序 ↑" : "倒序 ↓"
        pRev.setTitle(t, for: .normal)
        fRev.setTitle(t, for: .normal)
    }

    @objc private func tapFav() {
        onToggleFav?()
    }

    func setFav(_ on: Bool) {
        favOn = on
        pFav.setTitle(on ? "★" : "☆", for: .normal)
        fsFav.setTitle(on ? "★" : "☆", for: .normal)
        let gold = UIColor(red: 1.0, green: 0.78, blue: 0.2, alpha: 1.0)
        pFav.setTitleColor(on ? gold : .white, for: .normal)
        fsFav.setTitleColor(on ? gold : .white, for: .normal)
    }

    // MARK: - 全屏 UI

    private func buildFullscreen() {
        fsTopBar.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        fsTopBar.isHidden = true
        view.addSubview(fsTopBar)

        fsExit.setTitle("‹", for: .normal)
        fsExit.setTitleColor(.white, for: .normal)
        fsExit.titleLabel?.font = UIFont.systemFont(ofSize: 24, weight: .bold)
        fsExit.addTarget(self, action: #selector(exitFullscreen), for: .touchUpInside)
        fsTopBar.addSubview(fsExit)

        fsTitle.text = movieTitle
        fsTitle.textColor = .white
        fsTitle.font = UIFont.systemFont(ofSize: 15, weight: .bold)
        fsTopBar.addSubview(fsTitle)

        fsFav.setTitle("☆", for: .normal)
        fsFav.setTitleColor(.white, for: .normal)
        fsFav.titleLabel?.font = UIFont.systemFont(ofSize: 18, weight: .bold)
        fsFav.addTarget(self, action: #selector(tapFav), for: .touchUpInside)
        fsTopBar.addSubview(fsFav)

        fsBottom.isHidden = true
        view.addSubview(fsBottom)
        fsBottom.addSubview(fsRow1)
        fsBottom.addSubview(fsRow2)

        fCur.textColor = .white
        fCur.font = UIFont.systemFont(ofSize: 12, weight: .bold)
        fCur.text = "00:00"
        fsRow1.addSubview(fCur)

        fDur.textColor = UIColor.white.withAlphaComponent(0.8)
        fDur.font = UIFont.systemFont(ofSize: 12, weight: .bold)
        fDur.text = "00:00"
        fDur.textAlignment = .right
        fsRow1.addSubview(fDur)

        fSlider.minimumValue = 0
        fSlider.maximumValue = 1
        fSlider.minimumTrackTintColor = brand
        fSlider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.35)
        fSlider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
        fSlider.addTarget(self, action: #selector(sliderStart), for: [.touchDown])
        fSlider.addTarget(self, action: #selector(sliderEnd), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        fsRow1.addSubview(fSlider)

        fPlay.setTitle("▶", for: .normal)
        fPlay.setTitleColor(.white, for: .normal)
        fPlay.titleLabel?.font = UIFont.systemFont(ofSize: 20, weight: .bold)
        fPlay.addTarget(self, action: #selector(togglePlay), for: .touchUpInside)
        fsRow2.addSubview(fPlay)

        fBack10.setTitle("↺", for: .normal)
        fBack10.setTitleColor(.white, for: .normal)
        fBack10.titleLabel?.font = UIFont.systemFont(ofSize: 20, weight: .bold)
        fBack10.addTarget(self, action: #selector(jumpBack), for: .touchUpInside)
        fsRow2.addSubview(fBack10)

        fFwd10.setTitle("↻", for: .normal)
        fFwd10.setTitleColor(.white, for: .normal)
        fFwd10.titleLabel?.font = UIFont.systemFont(ofSize: 20, weight: .bold)
        fFwd10.addTarget(self, action: #selector(jumpForward), for: .touchUpInside)
        fsRow2.addSubview(fFwd10)

        fEp.setTitle("选集", for: .normal)
        fEp.setTitleColor(.white, for: .normal)
        fEp.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .bold)
        fEp.addTarget(self, action: #selector(togglePanel), for: .touchUpInside)
        fsRow2.addSubview(fEp)

        fExit.setTitle("退出全屏", for: .normal)
        fExit.setTitleColor(.white, for: .normal)
        fExit.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .bold)
        fExit.addTarget(self, action: #selector(exitFullscreen), for: .touchUpInside)
        fsRow2.addSubview(fExit)

        panel.backgroundColor = UIColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 0.98)
        panel.isHidden = true
        view.addSubview(panel)

        panelTitle.text = "视频选集"
        panelTitle.textColor = .white
        panelTitle.font = UIFont.systemFont(ofSize: 16, weight: .bold)
        panel.addSubview(panelTitle)

        fRev.setTitle("倒序 ↓", for: .normal)
        fRev.setTitleColor(brand, for: .normal)
        fRev.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .bold)
        fRev.addTarget(self, action: #selector(toggleReverse), for: .touchUpInside)
        panel.addSubview(fRev)

        panelScroll.showsVerticalScrollIndicator = true
        panelScroll.addSubview(panelContent)
        panel.addSubview(panelScroll)
        rebuildPanelChips()
    }

    private func rebuildPanelChips() {
        panelContent.subviews.forEach { $0.removeFromSuperview() }
        panelTitle.text = episodes.isEmpty ? "视频选集" : "视频选集(更新至第\(episodes.count)集)"
        guard !episodes.isEmpty else {
            let lab = UILabel(frame: CGRect(x: 16, y: 0, width: 220, height: 30))
            lab.text = "正在获取集数…"
            lab.textColor = UIColor.white.withAlphaComponent(0.6)
            lab.font = UIFont.systemFont(ofSize: 13, weight: .bold)
            panelContent.addSubview(lab)
            panelContent.frame = CGRect(x: 0, y: 0, width: panelWidth, height: 40)
            panelScroll.contentSize = CGSize(width: panelWidth, height: 40)
            return
        }
        let inset: CGFloat = 16
        let gap: CGFloat = 8
        let cols = 3
        let w = (panelWidth - inset * 2 - gap * CGFloat(cols - 1)) / CGFloat(cols)
        let h: CGFloat = 40
        var i = 0
        for ep in orderedEpisodes {
            let row = i / cols
            let col = i % cols
            let x = inset + CGFloat(col) * (w + gap)
            let y = CGFloat(row) * (h + gap)
            let btn = makeChip(ep: ep, width: w, height: h)
            btn.frame = CGRect(x: x, y: y, width: w, height: h)
            panelContent.addSubview(btn)
            i += 1
        }
        let rows = (episodes.count + cols - 1) / cols
        let height = CGFloat(rows) * (h + gap) + 6
        panelContent.frame = CGRect(x: 0, y: 0, width: panelWidth, height: height)
        panelScroll.contentSize = CGSize(width: panelWidth, height: height)
    }

    // MARK: - 布局

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let w = view.bounds.width
        let h = view.bounds.height
        let safeTop = view.safeAreaInsets.top
        let safeBottom = view.safeAreaInsets.bottom

        if isFullscreen {
            videoBox.frame = view.bounds
            playerLayer?.frame = videoBox.bounds

            fsTopBar.frame = CGRect(x: 0, y: 0, width: w, height: 40 + safeTop)
            fsExit.frame = CGRect(x: 4, y: safeTop, width: 40, height: 40)
            fsTitle.frame = CGRect(x: 44, y: safeTop, width: max(80, w - 400), height: 40)
            fsFav.frame = CGRect(x: w - 44, y: safeTop, width: 40, height: 40)

            let bottomH: CGFloat = 76
            fsBottom.frame = CGRect(x: 0, y: h - bottomH - max(4, safeBottom), width: w, height: bottomH)
            fsRow1.frame = CGRect(x: 0, y: 0, width: w, height: 30)
            fsRow2.frame = CGRect(x: 0, y: 32, width: w, height: 40)

            fCur.frame = CGRect(x: 8, y: 0, width: 56, height: 30)
            fDur.frame = CGRect(x: w - 64, y: 0, width: 56, height: 30)
            fSlider.frame = CGRect(x: 70, y: 0, width: max(80, w - 140), height: 30)

            fPlay.frame = CGRect(x: 4, y: 0, width: 44, height: 40)
            fBack10.frame = CGRect(x: 52, y: 0, width: 44, height: 40)
            fFwd10.frame = CGRect(x: 100, y: 0, width: 44, height: 40)
            fExit.frame = CGRect(x: w - 92, y: 0, width: 88, height: 40)
            fEp.frame = CGRect(x: w - 148, y: 0, width: 52, height: 40)
        } else {
            let videoH = w * 9.0 / 16.0
            videoBox.frame = CGRect(x: 0, y: 0, width: w, height: videoH + safeTop)
            playerLayer?.frame = CGRect(x: 0, y: safeTop, width: w, height: videoH)

            backButton.frame = CGRect(x: 8, y: safeTop + 8, width: 36, height: 36)
            pFav.frame = CGRect(x: w - 44, y: safeTop + 8, width: 36, height: 36)
            let barH: CGFloat = 34
            pBar.frame = CGRect(x: 0, y: videoBox.bounds.height - barH, width: w, height: barH)
            pPlay.frame = CGRect(x: 8, y: 0, width: 30, height: barH)
            pFull.frame = CGRect(x: w - 38, y: 0, width: 30, height: barH)
            pCur.frame = CGRect(x: 40, y: 0, width: 38, height: barH)
            pDur.frame = CGRect(x: w - 82, y: 0, width: 42, height: barH)
            pSlider.frame = CGRect(x: 82, y: 0, width: max(60, w - 168), height: barH)

            detailsScroll.frame = CGRect(x: 0, y: videoBox.bounds.height, width: w, height: h - videoBox.bounds.height)
            let inset: CGFloat = 16
            titleLabel.frame = CGRect(x: inset, y: 16, width: w - inset * 2, height: 44)
            metaLabel.frame = CGRect(x: inset, y: 62, width: w - inset * 2, height: 18)
            epHeader.frame = CGRect(x: inset, y: 96, width: 100, height: 26)
            pRev.frame = CGRect(x: w - inset - 84, y: 96, width: 84, height: 26)
            epScroll.frame = CGRect(x: 0, y: 130, width: w, height: 46)
            epScroll.contentInset = UIEdgeInsets(top: 0, left: inset, bottom: 0, right: inset)
            contentView.frame = CGRect(x: 0, y: 0, width: w, height: 200)
            detailsScroll.contentSize = CGSize(width: w, height: 200)
        }

        spinner.center = CGPoint(x: videoBox.bounds.width / 2, y: videoBox.bounds.height / 2)
        loadingOverlay.frame = CGRect(x: 0, y: 0, width: w, height: videoBox.bounds.height)
        loadingLabel.frame = CGRect(x: 0, y: videoBox.bounds.height / 2 - 10, width: w, height: 20)
        tipLabel.frame = CGRect(x: w / 2 - 100, y: videoBox.bounds.height / 2 - 22, width: 200, height: 44)
    }

    private func layoutPanel() {
        panelWidth = min(320, max(240, view.bounds.width * 0.55))
        let h = view.bounds.height
        let x = view.bounds.width - panelWidth
        panel.frame = CGRect(x: panelOpen ? x : view.bounds.width, y: 0, width: panelWidth, height: h)
        panelTitle.frame = CGRect(x: 16, y: view.safeAreaInsets.top + 14, width: panelWidth - 104, height: 24)
        fRev.frame = CGRect(x: panelWidth - 88, y: view.safeAreaInsets.top + 14, width: 78, height: 24)
        let top = view.safeAreaInsets.top + 50
        panelScroll.frame = CGRect(x: 0, y: top, width: panelWidth, height: h - top)
        panelScroll.contentInset = UIEdgeInsets(top: 4, left: 0, bottom: 30, right: 0)
    }

    // MARK: - 播放

    private func loadStream(_ stream: String) {
        guard let url = URL(string: stream) else { return }
        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": [
                "Referer": referer,
                "User-Agent": ViewController.kUA
            ]
        ])
        let newItem = AVPlayerItem(asset: asset)

        if let old = item {
            old.removeObserver(self, forKeyPath: #keyPath(AVPlayerItem.status))
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemFailedToPlayToEndTime, object: old)
        }

        if let p = player {
            p.replaceCurrentItem(with: newItem)
        } else {
            let p = AVPlayer(playerItem: newItem)
            p.automaticallyWaitsToMinimizeStalling = true
            player = p
            let layer = AVPlayerLayer(player: p)
            layer.videoGravity = .resizeAspect
            layer.backgroundColor = UIColor.black.cgColor
            playerLayer = layer
            videoBox.layer.insertSublayer(layer, at: 0)
        }
        item = newItem

        newItem.addObserver(self, forKeyPath: #keyPath(AVPlayerItem.status), options: [.new], context: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(itemFailed),
                                               name: .AVPlayerItemFailedToPlayToEndTime, object: newItem)
        installTimeObserverIfNeeded()
        spinner.startAnimating()
        tipLabel.isHidden = true
        pCur.text = "00:00"
        fCur.text = "00:00"
        pSlider.value = 0
        fSlider.value = 0
        player?.play()
        setPlayTitle(isPlaying: true)
        view.setNeedsLayout()
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == #keyPath(AVPlayerItem.status), let it = object as? AVPlayerItem, it === item {
            if it.status == .readyToPlay {
                spinner.stopAnimating()
            }
            if it.status == .failed {
                spinner.stopAnimating()
                tipLabel.isHidden = false
                tipLabel.text = "视频加载失败，换一集试试"
            }
        }
    }

    @objc private func itemFailed() {
        spinner.stopAnimating()
        tipLabel.isHidden = false
        tipLabel.text = "视频加载失败，换一集试试"
    }

    private func installTimeObserverIfNeeded() {
        guard timeObserver == nil, let p = player else { return }
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] t in
            guard let self = self, !self.scrubbing else { return }
            let cur = CMTimeGetSeconds(t)
            let dur = CMTimeGetSeconds(p.currentItem?.duration ?? .indefinite)
            if cur.isFinite {
                let txt = PlayPageViewController.timeText(cur)
                self.pCur.text = txt
                self.fCur.text = txt
            }
            if dur.isFinite && dur > 0 {
                let total = PlayPageViewController.timeText(dur)
                self.pSlider.maximumValue = Float(dur)
                self.fSlider.maximumValue = Float(dur)
                self.pSlider.value = Float(cur)
                self.fSlider.value = Float(cur)
                self.pDur.text = total
                self.fDur.text = total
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

    private func setPlayTitle(isPlaying: Bool) {
        pPlay.setTitle(isPlaying ? "❚❚" : "▶", for: .normal)
        fPlay.setTitle(isPlaying ? "❚❚" : "▶", for: .normal)
    }

    @objc private func togglePlay() {
        guard let p = player else { return }
        if p.timeControlStatus == .playing {
            p.pause()
            setPlayTitle(isPlaying: false)
            invalidateHide()
        } else {
            p.play()
            setPlayTitle(isPlaying: true)
            if isFullscreen { scheduleHide() }
        }
    }

    @objc private func jumpBack() {
        guard let p = player else { return }
        let t = CMTimeGetSeconds(p.currentTime()) - 10
        p.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600))
    }

    @objc private func jumpForward() {
        guard let p = player else { return }
        let cur = CMTimeGetSeconds(p.currentTime())
        let dur = CMTimeGetSeconds(p.currentItem?.duration ?? .indefinite)
        let t = dur.isFinite ? min(dur, cur + 10) : cur + 10
        p.seek(to: CMTime(seconds: t, preferredTimescale: 600))
    }

    @objc private func sliderStart() { scrubbing = true }

    @objc private func sliderChanged() {
        let txt = PlayPageViewController.timeText(Double((isFullscreen ? fSlider : pSlider).value))
        pCur.text = txt
        fCur.text = txt
    }

    @objc private func sliderEnd() {
        let v = isFullscreen ? fSlider.value : pSlider.value
        let target = CMTime(seconds: Double(v), preferredTimescale: 600)
        player?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        scrubbing = false
    }

    // MARK: - 选集

    @objc private func tapEpisode(_ sender: UIButton) {
        guard sender.tag >= 0, sender.tag < episodes.count else { return }
        let ep = episodes[sender.tag]
        if ep.url == currentUrl { return }
        closePanelIfNeeded()
        onSelectEpisode?(ep, self)
    }

    func setLoading(_ on: Bool) {
        loadingOverlay.isHidden = !on
        loadingLabel.text = "正在解析播放源…"
        if on { tipLabel.isHidden = true; spinner.startAnimating() }
    }

    func toast(_ text: String) {
        tipLabel.text = text
        tipLabel.isHidden = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            self?.tipLabel.isHidden = true
        }
    }

    func play(info newInfo: PlayInfo) {
        info = newInfo
        referer = newInfo.pageUrl
        currentUrl = newInfo.pageUrl
        if !newInfo.title.isEmpty {
            movieTitle = newInfo.title
            titleLabel.text = newInfo.title
            fsTitle.text = newInfo.title
        }
        if !newInfo.episodes.isEmpty {
            episodes = newInfo.episodes
            rebuildPortraitChips()
            rebuildPanelChips()
            if !panel.isHidden { layoutPanel() }
        }
        loadingOverlay.isHidden = true
        loadStream(newInfo.stream)
        view.setNeedsLayout()
    }

    // MARK: - 全屏切换

    @objc private func enterFullscreen() {
        guard !isFullscreen else { return }
        isFullscreen = true
        rotate(toLandscape: true)
        applyModeUI()
    }

    @objc private func exitFullscreen() {
        guard isFullscreen else { return }
        closePanelIfNeeded()
        isFullscreen = false
        rotate(toLandscape: false)
        applyModeUI()
    }

    private func rotate(toLandscape: Bool) {
        if #available(iOS 16.0, *) {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(
                .iOS(interfaceOrientations: toLandscape ? .landscapeRight : .portrait))
        } else {
            UIDevice.current.setValue(toLandscape ? UIInterfaceOrientation.landscapeRight.rawValue
                                                  : UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    private func applyModeUI() {
        view.backgroundColor = isFullscreen ? .black : .white
        detailsScroll.isHidden = isFullscreen
        backButton.isHidden = isFullscreen
        pFav.isHidden = isFullscreen
        pBar.isHidden = isFullscreen
        fsTopBar.isHidden = !isFullscreen
        fsBottom.isHidden = !isFullscreen
        fsTopBar.alpha = 1
        fsBottom.alpha = 1
        barsHidden = false
        if isFullscreen { scheduleHide() } else { invalidateHide() }
        setNeedsStatusBarAppearanceUpdate()
        if #available(iOS 11.0, *) { setNeedsUpdateOfHomeIndicatorAutoHidden() }
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { _ in
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
        }, completion: { _ in
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
            if !self.panel.isHidden { self.layoutPanel() }
        })
    }

    // MARK: - 控件显隐（全屏）

    @objc private func onTapVideo() {
        if panelOpen {
            closePanelIfNeeded()
            return
        }
        guard isFullscreen else { return }
        barsHidden.toggle()
        UIView.animate(withDuration: 0.2) {
            self.fsTopBar.alpha = self.barsHidden ? 0 : 1
            self.fsBottom.alpha = self.barsHidden ? 0 : 1
        }
        if barsHidden { invalidateHide() } else { scheduleHide() }
    }

    private func scheduleHide() {
        invalidateHide()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { [weak self] _ in
            guard let self = self, self.isFullscreen, !self.panelOpen else { return }
            if self.player?.timeControlStatus == .playing {
                UIView.animate(withDuration: 0.25) {
                    self.fsTopBar.alpha = 0
                    self.fsBottom.alpha = 0
                }
                self.barsHidden = true
            }
        }
    }

    private func invalidateHide() {
        hideTimer?.invalidate()
        hideTimer = nil
    }

    // MARK: - 选集面板

    @objc private func togglePanel() {
        if panelOpen {
            closePanelIfNeeded()
            return
        }
        panelOpen = true
        invalidateHide()
        rebuildPanelChips()
        panelWidth = min(320, max(240, view.bounds.width * 0.55))
        let h = view.bounds.height
        panel.isHidden = false
        panel.frame = CGRect(x: view.bounds.width, y: 0, width: panelWidth, height: h)
        panelTitle.frame = CGRect(x: 16, y: view.safeAreaInsets.top + 14, width: panelWidth - 104, height: 24)
        fRev.frame = CGRect(x: panelWidth - 88, y: view.safeAreaInsets.top + 14, width: 78, height: 24)
        let top = view.safeAreaInsets.top + 50
        panelScroll.frame = CGRect(x: 0, y: top, width: panelWidth, height: h - top)
        panelScroll.contentInset = UIEdgeInsets(top: 4, left: 0, bottom: 30, right: 0)
        UIView.animate(withDuration: 0.25) {
            self.panel.frame = CGRect(x: self.view.bounds.width - self.panelWidth, y: 0,
                                      width: self.panelWidth, height: h)
        }
    }

    private func closePanelIfNeeded() {
        guard panelOpen else { return }
        panelOpen = false
        let w = view.bounds.width
        UIView.animate(withDuration: 0.25, animations: {
            self.panel.frame = CGRect(x: w, y: 0, width: self.panelWidth, height: self.view.bounds.height)
        }) { _ in
            self.panel.isHidden = true
        }
        if isFullscreen { scheduleHide() }
    }

    // MARK: - 关闭

    @objc private func closeSelf() {
        if isFullscreen {
            exitFullscreen()
            return
        }
        dismiss(animated: true) {
            self.onCloseSelf?()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    deinit {
        invalidateHide()
        if let to = timeObserver { player?.removeTimeObserver(to) }
        if let it = item { it.removeObserver(self, forKeyPath: #keyPath(AVPlayerItem.status)) }
        NotificationCenter.default.removeObserver(self)
        player?.pause()
    }
}

extension PlayPageViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if touch.view is UIControl { return false }
        return true
    }
}

final class GhImageHandler: NSObject, WKURLSchemeHandler {
    static let shared = GhImageHandler()

    private let lock = NSLock()
    private var stopped: Set<ObjectIdentifier> = []

    private lazy var dir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("ghimg", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: nil)
        return d
    }()

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url,
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let q = c.queryItems?.first(where: { $0.name == "u" })?.value,
              let real = URL(string: q), real.scheme == "http" || real.scheme == "https" else {
            return
        }
        let subject = q
        let key = q.data(using: .utf8)?.base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "") ?? "img"
        let file = dir.appendingPathComponent(key)
        if let data = try? Data(contentsOf: file), !data.isEmpty {
            respond(task, url: url, data: data, mime: mime(subject))
            return
        }
        var req = URLRequest(url: real)
        req.setValue(ViewController.kUA, forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .default)
        let t = session.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self else { return }
            defer { session.finishTasksAndInvalidate() }
            if let data = data, !data.isEmpty {
                try? data.write(to: file)
                self.respond(task, url: url, data: data, mime: (resp?.mimeType ?? self.mime(subject)))
            } else if let err = err {
                self.fail(task, err)
            } else {
                self.fail(task, NSError(domain: "ghimg", code: 2))
            }
        }
        t.resume()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        lock.lock(); stopped.insert(ObjectIdentifier(task as AnyObject)); lock.unlock()
    }

    private func isStopped(_ task: WKURLSchemeTask) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped.contains(ObjectIdentifier(task as AnyObject))
    }

    private func respond(_ task: WKURLSchemeTask, url: URL, data: Data, mime: String) {
        if isStopped(task) { return }
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": mime,
                                                  "Cache-Control": "max-age=31536000",
                                                  "Access-Control-Allow-Origin": "*"])
        guard let response = resp else { return }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    private func fail(_ task: WKURLSchemeTask, _ err: Error) {
        if isStopped(task) { return }
        task.didFailWithError(err)
    }

    private func mime(_ u: String) -> String {
        let s = u.lowercased()
        if s.contains(".png") { return "image/png" }
        if s.contains(".webp") { return "image/webp" }
        if s.contains(".gif") { return "image/gif" }
        return "image/jpeg"
    }
}

