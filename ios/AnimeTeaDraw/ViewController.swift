import UIKit
import WebKit

final class ViewController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {

    private var mainWeb: WKWebView!
    private var detailWeb: WKWebView!
    private var scrapeWeb: WKWebView!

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

    private let uaMobile = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    override var preferredStatusBarStyle: UIStatusBarStyle { .darkContent }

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
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView == scrapeWeb { finishScrape(nil) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(.allow)
    }
}
