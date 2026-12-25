import Foundation
import UIKit
import WebKit

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        return true
    }
}

class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let s = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: s)
        w.rootViewController = ChatController()
        w.makeKeyAndVisible()
        window = w
    }
}

/// Breaks the loop between the web view and the controller.
class Weak: NSObject, WKScriptMessageHandler {
    weak var to: ChatController?
    init(_ c: ChatController) { to = c }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        // only the page itself, never a frame with code from an AI
        guard m.frameInfo.isMainFrame, let t = m.body as? String else { return }
        to?.got(t)
    }
}

class ChatController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    let home = URL(string: "https://app.aigroupchat.invalid/")!
    var web: WKWebView!
    var net: Net!

    override var preferredStatusBarStyle: UIStatusBarStyle { return .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)
        let c = WKWebViewConfiguration()
        c.allowsInlineMediaPlayback = true
        c.mediaTypesRequiringUserActionForPlayback = []
        c.userContentController.add(Weak(self), name: "aigc")
        web = WKWebView(frame: view.bounds, configuration: c)
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.isOpaque = false
        web.backgroundColor = view.backgroundColor
        web.scrollView.backgroundColor = view.backgroundColor
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.bounces = false
        web.navigationDelegate = self
        web.uiDelegate = self
        view.addSubview(web)
        net = Net { [weak self] id, type, data in self?.js(id, type, data) }
        load()
    }

    func load() {
        guard let u = Bundle.main.url(forResource: "page", withExtension: "html"), var t = try? String(contentsOf: u, encoding: .utf8) else { return }
        if let r = t.range(of: "<body>") { t.replaceSubrange(r, with: "<body><script>window.AIGC_TOKEN='ios'</script>") }
        web.loadHTMLString(t, baseURL: home)
    }

    func js(_ id: Int, _ type: String, _ data: String) {
        guard let d = try? JSONSerialization.data(withJSONObject: [data], options: []), let q = String(data: d, encoding: .utf8) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.web.evaluateJavaScript("window.__n&&__n(\(id),'\(type)',\(q)[0])", completionHandler: nil)
        }
    }

    func got(_ text: String) {
        guard let d = text.data(using: .utf8), let any = try? JSONSerialization.jsonObject(with: d, options: []), let o = any as? [String: Any], let op = o["op"] as? String else { return }
        switch op {
        case "http": net.start(o)
        case "abort": if let id = o["id"] as? Int { net.stop(id) }
        case "open":
            if let s = o["url"] as? String, let u = URL(string: s), u.scheme == "https" || u.scheme == "http" { UIApplication.shared.open(u, options: [:], completionHandler: nil) }
        case "save":
            if let n = o["name"] as? String, let b = o["data"] as? String, let f = Data(base64Encoded: b) { share(n, f) }
        default: break
        }
    }

    func share(_ name: String, _ data: Data) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let f = dir.appendingPathComponent(name.replacingOccurrences(of: "/", with: "_"))
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
            try data.write(to: f)
        } catch { return }
        let a = UIActivityViewController(activityItems: [f], applicationActivities: nil)
        a.popoverPresentationController?.sourceView = view
        a.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        a.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: dir) }
        present(a, animated: true, completion: nil)
    }

    // The page never leaves home. Frames may only show what the page wrote into them.
    func webView(_ webView: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let u = a.request.url
        if let f = a.targetFrame, f.isMainFrame {
            decisionHandler(u == home || u?.absoluteString == "about:blank" ? .allow : .cancel)
        } else {
            decisionHandler(u?.scheme == "about" ? .allow : .cancel)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { load() }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default, handler: { _ in completionHandler() }))
        if presentedViewController == nil { present(a, animated: true, completion: nil) } else { completionHandler() }
    }
}

/// Does the web requests for the page and streams the answers back.
class Net: NSObject, URLSessionDataDelegate {
    struct Job { let id: Int; let kind: String; var size = 0; var hops = 0; var dead = false }
    let api: Set<String> = ["api.openai.com", "api.anthropic.com", "generativelanguage.googleapis.com", "openrouter.ai", "api.groq.com"]
    let out: (Int, String, String) -> Void
    let queue = OperationQueue()
    var jobs: [Int: Job] = [:] // by task, only touched on the queue
    var tasks: [Int: URLSessionDataTask] = [:]
    lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 300
        c.httpShouldSetCookies = false
        c.waitsForConnectivity = false
        return URLSession(configuration: c, delegate: self, delegateQueue: queue)
    }()

    init(_ out: @escaping (Int, String, String) -> Void) {
        self.out = out
        super.init()
        queue.maxConcurrentOperationCount = 1
    }

    func start(_ o: [String: Any]) {
        queue.addOperation { [self] in
            guard let id = o["id"] as? Int, let kind = o["kind"] as? String, let s = o["url"] as? String, let u = URL(string: s) else { return }
            if kind == "web" {
                // looking up a name can be slow, so not on this queue
                DispatchQueue.global().async {
                    let no = self.check(kind, u)
                    self.queue.addOperation { self.go(id, kind, u, o, no) }
                }
            } else { go(id, kind, u, o, check(kind, u)) }
        }
    }

    private func go(_ id: Int, _ kind: String, _ u: URL, _ o: [String: Any], _ no: String?) {
        if let no = no {
            if kind == "web" { say(id, 403, no) } else { out(id, "x", no) }
            return
        }
        var r = URLRequest(url: u)
        r.httpMethod = o["method"] as? String ?? "GET"
        if kind == "web" {
            r.timeoutInterval = 30
            r.setValue("AIGroupChat/1.0 (personal app)", forHTTPHeaderField: "User-Agent")
        } else {
            for (k, v) in o["headers"] as? [String: String] ?? [:] { r.setValue(v, forHTTPHeaderField: k) }
        }
        if let b = o["body"] as? String, !b.isEmpty { r.httpBody = Data(base64Encoded: b) }
        let t = session.dataTask(with: r)
        jobs[t.taskIdentifier] = Job(id: id, kind: kind)
        tasks[id] = t
        t.resume()
    }

    func stop(_ id: Int) {
        queue.addOperation { [self] in
            guard let t = tasks.removeValue(forKey: id) else { return }
            jobs[t.taskIdentifier]?.dead = true
            t.cancel()
        }
    }

    private func say(_ id: Int, _ status: Int, _ text: String) {
        head(id, status, "text/plain", "", "")
        out(id, "d", Data(text.utf8).base64EncodedString())
        out(id, "e", "")
    }

    private func head(_ id: Int, _ status: Int, _ type: String, _ url: String, _ retry: String) {
        let h: [String: Any] = ["status": status, "type": type, "url": url, "retry": retry]
        if let d = try? JSONSerialization.data(withJSONObject: h, options: []), let s = String(data: d, encoding: .utf8) { out(id, "h", s) }
    }

    /// nil when the address is fine, or the reason it is not
    private func check(_ kind: String, _ u: URL) -> String? {
        let host = u.host ?? "", bad = "That is not a normal web link."
        if host.isEmpty || u.user != nil { return bad }
        if kind == "api" { return u.scheme == "https" && api.contains(host) ? nil : "Not allowed." }
        if kind == "lan" {
            let p = host.split(separator: ".").compactMap { Int($0) }
            let ok = p.count == 4 && (p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168))
            return ok && u.scheme == "http" && u.port == 47840 ? nil : "That PC address does not look right."
        }
        if u.scheme != "https" && u.scheme != "http" { return bad }
        if let p = u.port, p != 80 && p != 443 { return bad }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), nil, &hints, &list) == 0 else { return "The site was not found." }
        defer { freeaddrinfo(list) }
        var a = list
        while let x = a {
            if inside(x.pointee) { return "That address is on a private network, so it stays closed." }
            a = x.pointee.ai_next
        }
        return nil
    }

    private func inside(_ a: addrinfo) -> Bool {
        guard let sa = a.ai_addr else { return true }
        if a.ai_family == AF_INET {
            let v = UnsafeRawPointer(sa).load(as: sockaddr_in.self).sin_addr.s_addr
            return inside4(UInt32(bigEndian: v))
        }
        if a.ai_family == AF_INET6 {
            var six = UnsafeRawPointer(sa).load(as: sockaddr_in6.self).sin6_addr
            let b = withUnsafeBytes(of: &six) { Array($0) }
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff { return inside4(num(b, 12)) }
            if b[0] == 0 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b { return inside4(num(b, 12)) } // phone networks turn old addresses into this
            return b[0] == 0 || (b[0] & 0xfe) == 0xfc || b[0] == 0xff || (b[0] == 0xfe && b[1] >= 0x80) || (b[0] == 0x20 && b[1] == 0x02)
        }
        return true
    }

    private func num(_ b: [UInt8], _ i: Int) -> UInt32 {
        return UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }

    private func inside4(_ v: UInt32) -> Bool {
        let x = Int(v >> 24), y = Int((v >> 16) & 255)
        return x == 0 || x == 10 || x == 127 || x >= 224 || (x == 100 && y >= 64 && y < 128) || (x == 169 && y == 254) || (x == 172 && y >= 16 && y < 32) || (x == 192 && y == 168) || (x == 198 && (y == 18 || y == 19))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard var j = jobs[task.taskIdentifier], j.kind == "web", let u = request.url else { completionHandler(nil); return }
        j.hops += 1
        jobs[task.taskIdentifier] = j
        if j.hops > 6 || check("web", u) != nil {
            jobs[task.taskIdentifier]?.dead = true
            tasks[j.id] = nil
            say(j.id, 403, "The site sent us somewhere the app will not go.")
            completionHandler(nil)
            task.cancel()
        } else { completionHandler(request) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let j = jobs[dataTask.taskIdentifier], !j.dead, let r = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        if j.kind == "web" && r.statusCode >= 300 {
            jobs[dataTask.taskIdentifier]?.dead = true
            tasks[j.id] = nil
            say(j.id, 502, "The site said no (\(r.statusCode)).")
            completionHandler(.cancel)
            return
        }
        head(j.id, r.statusCode, r.value(forHTTPHeaderField: "Content-Type") ?? "", r.url?.absoluteString ?? "", r.value(forHTTPHeaderField: "Retry-After") ?? "")
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard var j = jobs[dataTask.taskIdentifier], !j.dead else { return }
        j.size += data.count
        if j.size > 60 << 20 {
            j.dead = true
            tasks[j.id] = nil
            out(j.id, "x", "It is too big. The most is 60 MB.")
            dataTask.cancel()
        } else { out(j.id, "d", data.base64EncodedString()) }
        jobs[dataTask.taskIdentifier] = j
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let j = jobs.removeValue(forKey: task.taskIdentifier) else { return }
        if j.dead { return }
        tasks[j.id] = nil
        if error != nil { out(j.id, "x", "No connection") } else { out(j.id, "e", "") }
    }
}
