// 在 Mac 上用系统的 WebKit 量长文档的速度。不显示窗口，不读写 Vermilion 的数据。
//   swiftc -O Tests/web/bench.swift -o /tmp/vermilion-bench
//   /tmp/vermilion-bench Resources/web samples/示例报告.md 100 1024      # 最后是几个长度，单位 KB
import AppKit
import WebKit

let arguments = CommandLine.arguments
guard arguments.count > 3 else { print("用法：bench 网页文件夹 示例.md 长度KB…"); exit(2) }
let web = URL(fileURLWithPath: arguments[1])
let sample = try String(contentsOfFile: arguments[2], encoding: .utf8).components(separatedBy: "---\n").dropFirst(2).joined(separator: "---\n")

final class Files: NSObject, WKURLSchemeHandler {
    func webView(_ view: WKWebView, start task: WKURLSchemeTask) {
        let url = task.request.url!, name = url.lastPathComponent
        guard let data = try? Data(contentsOf: web.appendingPathComponent(name)) else { return task.didFailWithError(URLError(.fileDoesNotExist)) }
        let type = name.hasSuffix("html") ? "text/html" : name.hasSuffix("css") ? "text/css" : "text/javascript"
        task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: data.count, textEncodingName: "utf-8"))
        task.didReceive(data); task.didFinish()
    }
    func webView(_ view: WKWebView, stop task: WKURLSchemeTask) {}
}
final class Messages: NSObject, WKScriptMessageHandler {
    var ready: CheckedContinuation<Void, Never>?
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        if (m.body as? String)?.contains("\"ready\"") == true { ready?.resume(); ready = nil }
    }
}

let steps: [(String, String)] = [
    ("打开", "vermilion.load(one); measure()"),
    ("滚动一下", "scrollBy({ top: 300, behavior: 'instant' }); dispatchEvent(new Event('scroll')); measure()"),
    ("对方改一处", "vermilion.load(two); measure()"),
    ("对方再改一处", "vermilion.load(three); measure()"),
    ("点进正文", "const p = middle(); document.querySelector('.ProseMirror').focus({ preventScroll: true }); getSelection().collapse(p.firstChild, 1); measure()"),
    ("打一个字", "document.execCommand('insertText', false, 'a'); await new Promise((r) => { const c = new MessageChannel(); c.port1.onmessage = r; c.port2.postMessage(0); }); measure()"),
    ("再打一个字", "document.execCommand('insertText', false, 'b'); await new Promise((r) => { const c = new MessageChannel(); c.port1.onmessage = r; c.port2.postMessage(0); }); measure()"),
    ("存盘", "vermilion.commit(); measure()"),
    ("换宽度", "vermilion.setWidth('wide'); measure()"),
]

@MainActor func run(_ size: Int) async throws {
    let count = size * 1024 / sample.utf8.count + 1
    let text = (0..<count).map { sample.replacingOccurrences(of: "## ", with: "## \($0)·").replacingOccurrences(of: "采用新方案后", with: "第\($0)组采用新方案后") }.joined()
    func load(_ generation: Int, _ text: String, _ baseline: String?) throws -> String {
        var next: [String: Any] = ["docId": "/bench.md", "generation": generation, "mode": "review", "markdown": text, "isLive": true, "isApproved": false]
        next["baseline"] = baseline
        return String(decoding: try JSONSerialization.data(withJSONObject: next), as: UTF8.self)
    }
    let two = text.replacingOccurrences(of: "第\(count / 2)组", with: "改过的第\(count / 2)组"), three = two.replacingOccurrences(of: "第0组", with: "换掉的第0组")
    let messages = Messages(), configuration = WKWebViewConfiguration()
    configuration.setURLSchemeHandler(Files(), forURLScheme: "vermilion-app")
    configuration.userContentController.add(messages, name: "vermilion")
    let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1180, height: 860), configuration: configuration)
    let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = view
    await withCheckedContinuation { messages.ready = $0; view.load(URLRequest(url: URL(string: "vermilion-app://web/index.html")!)) }
    let inputs: [String: Any] = ["a": try load(1, text, nil), "b": try load(2, two, text), "c": try load(3, three, text)]
    _ = try await view.callAsyncJavaScript("""
        window.one = a; window.two = b; window.three = c;
        window.middle = () => { const all = document.querySelectorAll('#doc p'); return all[all.length >> 1]; };
        window.measure = () => middle()?.getBoundingClientRect().top; return null
        """, arguments: inputs, in: nil, contentWorld: .page)
    print("\(text.utf8.count / 1024) KB")
    for (name, code) in steps {
        let took = try await view.callAsyncJavaScript("const t = performance.now(); \(code); return performance.now() - t", arguments: [:], in: nil, contentWorld: .page) as! Double
        print("  \(name)\t\(Int(took.rounded())) 毫秒")
        if name == "打开" {
            // 第一次移动和按下鼠标，到网页收到为止。
            _ = try await view.callAsyncJavaScript("scrollTo(0, 5000); for (const k of ['mousemove', 'mousedown']) addEventListener(k, () => { window['got' + k] = Date.now(); }, true); return null", arguments: [:], in: nil, contentWorld: .page)
            for (kind, type) in [("mousemove", NSEvent.EventType.mouseMoved), ("mousedown", .leftMouseDown), ("mouseup", .leftMouseUp)] {
                let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: 400, y: 400), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                let sent = Date().timeIntervalSince1970 * 1000
                switch type { case .mouseMoved: view.mouseMoved(with: event); case .leftMouseDown: view.mouseDown(with: event); default: view.mouseUp(with: event) }
                let got = try await view.callAsyncJavaScript("return window['got\(kind)'] ?? 0", arguments: [:], in: nil, contentWorld: .page) as! Double
                if kind != "mouseup" { print("  第一次 \(kind)\t\(got > 0 ? "\(Int(got - sent)) 毫秒" : "网页没收到")，之后恢复用了 \(Int(Date().timeIntervalSince1970 * 1000 - sent)) 毫秒") }
            }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in
    do { for size in arguments.dropFirst(3).compactMap({ Int($0) }) { try await run(size) } } catch { print("出错：\(error)"); exit(1) }
    exit(0)
}
app.run()
