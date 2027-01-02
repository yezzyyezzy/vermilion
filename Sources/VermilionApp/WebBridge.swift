import AppKit
import Combine
import WebKit
import VermilionCore

/// 装着正文的 WKWebView，以及它和 Swift 之间的全部通信。
@MainActor
final class WebBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKURLSchemeHandler {
    private static let scheme = "vermilion-app"
    private static let pageFiles = [
        "index.html": "text/html", "theme.css": "text/css", "renderer.bundle.js": "text/javascript",
        "diagram.bundle.js": "text/javascript", "highlight.bundle.js": "text/javascript",
    ]
    private static let maxRemoteImageBytes = 20 * 1024 * 1024

    private(set) var view: WKWebView!
    private var appearanceWatch: AnyCancellable?
    var onMessage: ((WebMessage) -> Void)?
    var onCrash: (() -> Void)?
    var documentPath: (() -> String?)?

    override init() {
        super.init()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(self, forURLScheme: WebBridge.scheme)
        configuration.userContentController.add(self, name: "vermilion")
        view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        // 网页视图只记下设的那一刻的颜色，所以每次换深浅色都要重设。
        appearanceWatch = NSApplication.shared.publisher(for: \.effectiveAppearance).sink { [weak self] appearance in
            appearance.performAsCurrentDrawingAppearance { self?.view.underPageBackgroundColor = Palette.paperColor }
        }
    }

    func loadPage() {
        view.load(URLRequest(url: URL(string: "\(WebBridge.scheme)://web/index.html")!))
    }

    // MARK: Swift 到网页

    func run(_ webCall: WebCall) { call(webCall.function, webCall.argument) }

    /// 参数通过 arguments 传，不拼进脚本。
    func call(_ function: String, _ argument: Any, _ second: Any = "", completion: ((String?) -> Void)? = nil) {
        view.callAsyncJavaScript(
            "const r = window.vermilion[name](first, second); return typeof r === 'string' ? r : '';",
            arguments: ["name": function, "first": argument, "second": second],
            in: nil, in: .page
        ) { result in
            switch result {
            case .success(let value): completion?(value as? String)
            case .failure(let error):
                NSLog("Vermilion：网页调用 %@ 失败：%@", function, "\(error)")
                completion?(nil)
            }
        }
    }

    func commit(_ completion: @escaping ([WebMessage]) -> Void) {
        call("commit", "") { json in completion(json.flatMap { WebMessage.decodeList($0) } ?? []) }
    }

    /// 只在用户点了「加载」之后调用。
    func loadRemoteImage(_ url: URL, source: String) {
        let limit = WebBridge.maxRemoteImageBytes
        let task = URLSession(configuration: .ephemeral).dataTask(with: url) { [weak self] data, response, _ in
            var result = ""
            if let data, data.count <= limit, let type = response?.mimeType, type.hasPrefix("image/") {
                result = "data:\(type);base64,\(data.base64EncodedString())"
            }
            let dataURL = result
            Task { @MainActor in self?.call("setImage", source, dataURL) }
        }
        task.resume()
    }

    // MARK: 网页到 Swift

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let json = message.body as? String else { return }
        guard let decoded = WebMessage.decode(json) else {
            NSLog("Vermilion：丢弃一条看不懂的网页消息")
            return
        }
        onMessage?(decoded)
    }

    // MARK: 页面文件和本地图片

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let (path, type) = resource(for: url),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                  "Content-Type": type.hasPrefix("text/") ? "\(type); charset=utf-8" : type,
                  "Content-Length": "\(data.count)",
                  "Cache-Control": "no-store",
                  // 画流程图和给代码上色的 Worker 不受 index.html 里那条策略约束，在这里禁止它联网。
                  "Content-Security-Policy": type == "text/javascript" ? "default-src 'none'" : "",
              ]) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    private func resource(for url: URL) -> (String, String)? {
        if url.host == "web" {
            let name = url.lastPathComponent
            guard let type = WebBridge.pageFiles[name], let folder = Bundle.main.resourceURL else { return nil }
            return (folder.appendingPathComponent("web/\(name)").path, type)
        }
        guard url.host == "doc", let document = documentPath?(),
              let reference = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                  .queryItems?.first(where: { $0.name == "p" })?.value,
              let image = ContentPolicy.localImage(reference, documentPath: document) else { return nil }
        return (image.path, image.mimeType)
    }

    // MARK: 导航

    /// 除了自己的页面，哪里都不去。外部链接由网页上报后交给浏览器。
    @objc(webView:decidePolicyForNavigationAction:decisionHandler:)
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        decisionHandler(url?.scheme == WebBridge.scheme && url?.host == "web" ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onCrash?()
        loadPage()
    }
}
