import Foundation
import Testing
@testable import VermilionCore

private final class Client: @unchecked Sendable {
    let box: Sandbox
    var server: MCPServer!
    var command: String?
    private let lock = NSLock()
    private var lines: [[String: Any]] = []
    private var opened: [Session] = []

    init() throws {
        box = try Sandbox()
        server = MCPServer(store: box.store, standbyCommand: { [unowned self] _ in command }, openSession: { [unowned self] s in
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
        #expect(tools?.compactMap { $0["name"] as? String } == ["request_review", "reply_and_wait", "get_review"])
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
        // 服务还在，只是没有人等。
        for _ in 0..<200 where c.box.store.waiter(session)?.serving != true { usleep(10_000) }
        #expect(c.box.store.waiter(session)?.isServing(now: Date()) == true)
        #expect(c.box.store.pending().map(\.id) == [session.id])
        try c.finish(session)
        c.call(2, "get_review", ["session_id": session.id])
        #expect(try c.text(2).0.contains("[a1]"))
    }

    /// 通过以后补的意见，回应完换成后台命令等，不占住主会话。
    @Test func standbyWaitsInTheBackground() throws {
        c.command = "vermilion wait x"
        c.call(1, "request_review", ["path": try c.box.write("a.md", "甲文第一句\n")])
        let session = try c.session(), open = OpenReview(session: session, store: c.box.store)
        func say(_ text: String) throws { try open.live.send([], overall: text) }
        try say("一")
        #expect(try c.text(1).0.contains("批注：一"))
        let reply = [["annotation_id": "all", "status": "done", "message": "好"]]
        // 还没全部通过时照旧。
        c.call(2, "reply_and_wait", ["session_id": session.id, "replies": reply])
        for _ in 0..<200 where c.box.store.waiter(session)?.waiting != true { usleep(10_000) }
        try open.approve(0)
        #expect(open.isStandby && c.count == 1)
        try say("二")
        #expect(try c.text(2).0.contains("批注：二"))
        c.call(3, "reply_and_wait", ["session_id": session.id, "replies": reply])
        #expect(try c.text(3).0.contains("run_in_background") && c.text(3).0.hasSuffix("vermilion wait x"))
        #expect(!open.isAbandoned())   // 命令起来之前不说没有人等
        c.call(4, "get_review", ["session_id": session.id])
        #expect(try c.text(4).0.hasSuffix("vermilion wait x"))
        // 命令用不了：不带回应再调用一次，照常等。
        c.call(5, "reply_and_wait", ["session_id": session.id, "replies": []])
        try say("三")
        #expect(try c.text(5).0.contains("批注：三"))
        // 回应时已经有新的，直接给。
        try say("四")
        c.call(6, "reply_and_wait", ["session_id": session.id, "replies": [["annotation_id": "all", "status": "done", "message": "三好"]]])
        #expect(try c.text(6).0.contains("批注：四") || c.text(6).0.contains("run_in_background"))
    }

    /// 换一个会话接上：get_review 列出来的意见，回应要对得上，不再送第二遍。
    @Test func resumingAnswersWhatGetReviewListed() throws {
        c.command = "vermilion wait x"
        let session = try c.box.store.open(paths: [try c.box.write("a.md", "甲文第一句\n")], client: "claude-code", live: true)
        let open = OpenReview(session: session, store: c.box.store)
        try open.approve(0)
        try open.live.send([], overall: "一")
        c.call(1, "get_review", ["session_id": session.id])
        #expect(try c.text(1).0.contains("批注：一"))
        c.call(2, "reply_and_wait", ["session_id": session.id, "replies": [["annotation_id": "all", "status": "done", "message": "好"]]])
        #expect(try c.text(2).0.hasSuffix("vermilion wait x"))
        #expect(c.box.store.unanswered(session).isEmpty && c.box.store.replies(session).answers.count == 1)
    }

    /// AGY 等 MCP 调用时什么都做不了，所以从送审起就用命令。
    @Test func agyAlwaysWaitsInTheBackground() throws {
        c.command = "vermilion wait x"
        let path = try c.box.write("a.md", "甲文第一句\n")
        c.send(1, "tools/call", ["name": "request_review", "arguments": ["path": path], "_meta": [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientInfo": ["name": "antigravity-client"]]])
        let session = try c.session()
        #expect(try c.text(1).0.hasPrefix("已经请用户审阅。") && c.text(1).0.contains("run_command") && c.text(1).0.hasSuffix("vermilion wait x"))
        #expect(c.box.store.waiter(session)?.isConnected(now: Date()) == true)
        try OpenReview(session: session, store: c.box.store).live.send([], overall: "一")
        #expect(try LiveWait.text(session, store: c.box.store, isCancelled: { false })?.contains("批注：一") == true)
    }

    /// 慢的交给分身：主会话接着收后面的，分身只交回应，不取走别的批注。
    @Test func slowCommentsGoToABackgroundAgent() throws {
        c.call(1, "request_review", ["path": try c.box.write("a.md", "原")])
        let session = try c.session()
        try say(session, 1, "慢"); try say(session, 2, "快")
        _ = try c.text(1)
        if c.box.store.replies(session).deliveries.count < 2 { _ = try c.box.store.take(session, includesStale: false) }
        c.call(2, "reply_and_wait", ["session_id": session.id, "replies": answer(2), "background": ["a1"]])
        for _ in 0..<200 where c.box.store.waiter(session)?.waiting != true { usleep(10_000) }
        #expect(c.count == 1)                                  // 没有把 a1 又送一遍
        try say(session, 3, "后来的")
        let next = try c.text(2).0
        #expect(next.contains("[a3]") && !next.contains("[a1]"))
        c.call(3, "reply_and_wait", ["session_id": session.id, "replies": answer(3)])
        for _ in 0..<200 where c.box.store.waiter(session)?.waiting != true { usleep(10_000) }
        c.call(4, "get_review", ["session_id": session.id])
        #expect(try c.text(4).0.hasPrefix("a1 正由后台分身处理"))
        c.call(5, "reply_and_wait", ["session_id": session.id, "replies": answer(1), "wait": false])
        #expect(try c.text(5).0.hasPrefix("回应已经显示给用户。后台分身到这里就结束"))
        #expect(c.box.store.unanswered(session).isEmpty)
        try say(session, 4, "再来")
        #expect(try c.text(3).0.contains("[a4]"))              // 主会话那次等待没有被抢走
        c.call(6, "reply_and_wait", ["session_id": session.id, "replies": [], "background": ["a9"]])
        #expect(try c.text(6).1)
        c.call(7, "reply_and_wait", ["session_id": session.id, "replies": [], "background": ["a4"]])
        for _ in 0..<200 where c.box.store.waiter(session)?.waiting != true { usleep(10_000) }
        try c.box.store.save(ReviewResult(session, .approved), for: session)
        #expect(try c.text(7).0.contains("交给后台分身的 a4 照常做完、回应，然后结束。\n除此以外，不要再改这些文件"))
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

    private func say(_ session: Session, _ seq: Int, _ text: String) throws {
        let a = Annotation(id: "a\(seq)", kind: .comment, quote: "原", prefix: "", suffix: "", startLine: 1, endLine: 1,
                           sourceExcerpt: "原", body: text, replacement: nil, orphaned: false)
        var log = c.box.store.comments(session)
        log.messages.append(CommentMessage(seq: seq, annotationId: a.id, file: 0, text: text, annotation: a, isFollowUp: false, sentAt: Date()))
        try c.box.store.save(log, for: session)
    }

    private func answer(_ seq: Int) -> [[String: Any]] { [["annotation_id": "a\(seq)", "status": "done", "message": "好"]] }

    @Test func liveCommentsOneAtATime() throws {
        let path = try c.box.write("a.md", "原")
        c.call(1, "request_review", ["path": path])
        let session = try c.session()
        #expect(session.request.live)
        try say(session, 1, "一")
        #expect(try c.text(1).0.hasPrefix("新批注 1 条，审阅还没结束。处理完调用 reply_and_wait，每条都要回应。\n会话：\(session.id)\n估计要一分钟以上的"))
        #expect(try c.text(1).0.contains("\n文件：\(path)\n"))
        #expect(c.box.store.waiter(session)?.isServing(now: Date()) == true)
        c.call(2, "get_review", ["session_id": session.id])
        #expect(try c.text(2).0.hasPrefix("审阅还没结束，有 1 条批注没有回应"))

        c.call(3, "reply_and_wait", ["session_id": session.id, "replies": answer(1)])
        for _ in 0..<200 where c.box.store.waiter(session)?.waiting != true { usleep(10_000) }
        #expect(c.box.store.replies(session).answers.map(\.reply.message) == ["好"])
        // 旧的那次没人收了，对方又调用一次：批注送给新的。
        c.call(4, "reply_and_wait", ["session_id": session.id, "replies": []])
        #expect(try c.text(3).0.contains("由后来的一次调用接手"))
        try say(session, 2, "二")
        #expect(try c.text(4).0.contains("[a2]"))

        // 照旧习惯用 request_review 回应，也算数。
        c.call(5, "request_review", ["path": path, "previous_session_id": session.id, "replies": answer(2)])
        #expect(try c.session(1).id == session.id)
        c.call(6, "reply_and_wait", ["session_id": session.id, "replies": answer(9)])
        #expect(try c.text(6).1)
        try say(session, 3, "三")
        _ = try c.text(5)
        try c.box.store.save(ReviewResult(session, .approved), for: session)
        c.call(7, "reply_and_wait", ["session_id": session.id, "replies": []])
        let end = try c.text(7).0
        #expect(end.hasPrefix("审阅结束：通过") && end.contains("还有 1 条批注没处理") && end.contains("[a3]"))
        c.call(8, "reply_and_wait", ["session_id": session.id, "replies": answer(3)])
        #expect(try c.text(8).0.contains("不要再改这些文件"))
    }
}
