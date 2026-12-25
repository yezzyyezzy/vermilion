import Foundation
import Testing
@testable import VermilionCore

private final class Client: @unchecked Sendable {
    let box: Sandbox
    var server: MCPServer!
    private let lock = NSLock()
    private var lines: [[String: Any]] = []
    private var opened: [Session] = []

    init() throws {
        box = try Sandbox()
        server = MCPServer(store: box.store, openSession: { [unowned self] s in
            lock.lock(); opened.append(s); lock.unlock()
        }, write: { [unowned self] data in
            #expect(data.last == 10 && data.filter { $0 == 10 }.count == 1)
            let object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
            lock.lock(); lines.append(object); lock.unlock()
        })
    }

    func send(_ id: Any?, _ method: String, _ params: [String: Any] = [:], version: String? = nil) {
        var message: [String: Any] = ["jsonrpc": "2.0", "method": method], params = params
        if let version {
            params["_meta"] = ["io.modelcontextprotocol/protocolVersion": version,
                               "io.modelcontextprotocol/clientInfo": ["name": "claude-code", "version": "2"]]
        }
        message["params"] = params
        message["id"] = id
        server.receive(line: String(decoding: try! JSONSerialization.data(withJSONObject: message), as: UTF8.self))
    }

    func call(_ id: Int, _ tool: String, _ arguments: [String: Any], version: String? = "2026-07-28") {
        send(id, "tools/call", ["name": tool, "arguments": arguments], version: version)
    }

    private func wait<T>(_ find: () -> T?) throws -> T {
        for _ in 0..<400 {
            lock.lock(); let found = find(); lock.unlock()
            if let found { return found }
            usleep(10_000)
        }
        throw VermilionError.system("等不到")
    }

    func answer(_ id: Int) throws -> [String: Any] { try wait { lines.first { $0["id"] as? Int == id } } }
    func session(_ index: Int = 0) throws -> Session { try wait { opened.count > index ? opened[index] : nil } }
    var count: Int { lock.lock(); defer { lock.unlock() }; return lines.count }

    func text(_ id: Int) throws -> (String, Bool) {
        let result = try #require(try answer(id)["result"] as? [String: Any])
        let content = try #require(result["content"] as? [[String: Any]])
        return (content[0]["text"] as? String ?? "", result["isError"] as? Bool ?? false)
    }

    func finish(_ session: Session) throws {
        let a = Annotation(id: "a1", kind: .comment, quote: "原", prefix: "", suffix: "", startLine: 1, endLine: 1,
                           sourceExcerpt: "原", body: "改", replacement: nil, orphaned: false)
        try box.store.save(ReviewResult(session, .changesRequested, [a]), for: session)
    }
}

@Suite struct MCPTests {
    fileprivate let c: Client
    init() throws { c = try Client() }

    @Test func modernProtocol() throws {
        c.send(1, "server/discover", version: "2026-07-28")
        c.send(2, "tools/list", version: "2026-07-28")
        c.send(3, "tools/list", version: "1999-01-01")
        let discover = try #require(try c.answer(1)["result"] as? [String: Any])
        #expect((discover["supportedVersions"] as? [String])?.first == "2026-07-28")
        #expect(discover["resultType"] as? String == "complete" && discover["cacheScope"] as? String == "private")
        let tools = (try c.answer(2)["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        #expect(tools?.compactMap { $0["name"] as? String } == ["request_review", "get_review"])
        #expect((try c.answer(3)["error"] as? [String: Any])?["code"] as? Int == -32022)
    }

    @Test func legacyProtocol() throws {
        c.send(1, "initialize", ["protocolVersion": "2025-06-18", "clientInfo": ["name": "old-client"]])
        c.send(nil, "notifications/initialized")
        c.send(2, "ping")
        let result = try #require(try c.answer(1)["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == "2025-06-18" && result["resultType"] == nil)
        #expect((try c.answer(2)["result"] as? [String: Any])?.isEmpty == true)
        c.call(3, "request_review", ["path": try c.box.write("a.md", "x")], version: nil)
        #expect(try c.session().request.client == "old-client")
        c.server.shutDown()
    }

    @Test func malformedInput() throws {
        c.server.receive(line: "{oops")
        c.server.receive(line: "[]")
        c.server.receive(line: "  ")
        c.send(1, "nope")
        c.call(2, "nope", [:])
        #expect((try c.answer(1)["error"] as? [String: Any])?["code"] as? Int == -32601)
        #expect((try c.answer(2)["error"] as? [String: Any])?["code"] as? Int == -32602)
        #expect(c.count == 4)
    }

    @Test func waitsWhileAnsweringOthersThenReturnsTheReview() throws {
        let path = try c.box.write("a.md", "原")
        let previous = UUID().uuidString
        c.call(1, "request_review", ["path": path, "note": "看结论", "previous_session_id": previous,
                                     "replies": [["annotation_id": "a1", "status": "done", "message": "改了"]]])
        let session = try c.session()
        #expect(session.request.client == "claude-code" && session.request.note == "看结论")
        #expect(session.request.previousSessionId == previous && session.request.replies.count == 1)
        c.send(2, "ping")
        _ = try c.answer(2)
        c.call(3, "get_review", ["path": path])
        #expect(try c.text(3).0.contains("还没有结论"))
        #expect(c.box.store.waiter(session)?.waiting == true)
        #expect(c.count == 2)
        try c.finish(session)
        #expect(try c.text(1).0.hasPrefix("审阅结果：需要修改（1 条批注）\n会话：\(session.id)"))
        #expect(c.box.store.waiter(session)?.isServing(now: Date()) == true)
        c.call(4, "get_review", ["session_id": session.id])
        #expect(try c.text(4).0 == c.text(1).0)
        // 改完再送审，几份文件一起；关掉服务后，应用能看出对方退出了。
        c.call(5, "request_review", ["paths": [path, try c.box.write("b.md", "二")], "previous_session_id": session.id])
        #expect(try c.session(1).request.paths.count == 2)
        try c.finish(try c.session(1))
        _ = try c.text(5)
        c.server.shutDown()
        #expect(c.box.store.waiter(session)?.serving == true)
        #expect(c.box.store.waiter(try c.session(1))?.serving == false)
    }

    @Test func cancelledCallStaysSilentAndKeepsTheSession() throws {
        c.call(1, "request_review", ["path": try c.box.write("a.md", "x")])
        let session = try c.session()
        c.send(nil, "notifications/cancelled", ["requestId": 1])
        for _ in 0..<200 where c.box.store.waiter(session)?.waiting != false { usleep(10_000) }
        #expect(c.box.store.waiter(session)?.waiting == false)
        #expect(c.count == 0)
        #expect(c.box.store.pending().map(\.id) == [session.id])
        try c.finish(session)
        c.call(2, "get_review", ["session_id": session.id])
        #expect(try c.text(2).0.contains("[a1]"))
    }

    @Test func badArgumentsAreExplainedToTheModel() throws {
        let path = try c.box.write("a.md", "x")
        let bad: [[String: Any]] = [[:], ["path": "a.md"], ["path": "/none.md"], ["path": 3], ["paths": []], ["paths": ["a.md"]],
                                    ["path": path, "previous_session_id": "x"],
                                    ["path": path, "replies": [["annotation_id": "a1", "status": "ok", "message": ""]]]]
        for (i, arguments) in bad.enumerated() {
            c.call(i, "request_review", arguments)
            #expect(try c.text(i).1, "\(arguments)")
        }
        #expect(c.box.store.all().isEmpty)
    }
}
