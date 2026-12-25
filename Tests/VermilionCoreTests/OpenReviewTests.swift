import Foundation
import Testing
@testable import VermilionCore

@Suite struct OpenReviewTests {
    let box: Sandbox
    init() throws { box = try Sandbox() }

    /// 代替网页：让文件排好版，再批一句。
    private func annotate(_ document: DocumentController, _ quote: String, _ text: String) throws {
        let call = try #require(try document.load(force: true))
        let generation = try #require((JSONSerialization.jsonObject(with: Data(call.argument.utf8)) as? [String: Any])?["generation"] as? Int)
        let page = render(try MarkdownFile.load(document.path).text), p = position(quote, in: page)
        _ = try document.handle(.rendered(generation: generation, text: page.text, blocks: page.blocks, headings: []))
        _ = try document.handle(.save(generation: generation, id: nil, start: p.start, end: p.end, kind: .comment, text: text, isDraft: false))
    }

    @Test func severalFilesOneConclusion() throws {
        let a = try box.write("a.md", "甲文\n"), b = try box.write("b.md", "乙文\n"), c = try box.write("c.md", "丙文\n")
        let session = try box.store.open(paths: [a, b, a, c], client: "claude-code")
        #expect(session.request.paths == [a, b, c])
        let open = OpenReview(session: session, store: box.store, showing: b)
        #expect(open.index == 1 && open.unviewed == [a, c])
        try annotate(open.current, "乙文", "改乙")
        open.select(0)
        try annotate(open.current, "甲文", "改甲")
        try open.setOverallComment("一起改")

        // 重新打开，两份文件的批注都还在。
        let again = OpenReview(session: session, store: box.store)
        #expect(again.items.map(\.annotation.id) == ["a1", "b1"] && again.overallComment == "一起改")
        let text = ResultText.format(try again.finish(.changesRequested), resultPath: "/r")
        #expect(text == """
        审阅结果：需要修改（2 条批注）
        会话：\(session.id)
        文件：3 份，批注按文件分组列在下面
        完整结果：/r

        总体意见：一起改

        == 文件 1/3：\(a)
        用户直接改过文件：否

        [a1] 第 1 行 · 意见
        原文：甲文
        批注：改甲

        == 文件 2/3：\(b)
        用户直接改过文件：否

        [b1] 第 1 行 · 意见
        原文：乙文
        批注：改乙

        == 文件 3/3：\(c)
        用户直接改过文件：否
        这份没有批注。
        """)
    }

    @Test func overlappingRequestAddsFiles() throws {
        let a = try box.write("a.md", "甲"), b = try box.write("b.md", "乙")
        let first = try box.store.open(paths: [a], client: "x")
        let open = OpenReview(session: first, store: box.store)
        let second = try box.store.open(paths: [b, a], client: "x")
        #expect(second.id == first.id && second.request.paths == [a, b])
        open.refreshRequest()
        #expect(open.documents.map(\.path) == [a, b])
        #expect(throws: VermilionError.self) { try box.store.open(paths: [], client: "x") }
    }

    @Test func watchingTheRevision() throws {
        let a = try box.write("a.md", "甲文\n"), b = try box.write("b.md", "乙文\n")
        let session = try box.store.open(paths: [a, b], client: "claude-code"), start = Date()
        try box.store.heartbeat(session, waiting: true, now: start)
        let open = OpenReview(session: session, store: box.store)
        try annotate(open.current, "甲文", "改")
        try open.finish(.changesRequested, now: start)
        #expect(open.phase == .revising && open.current.mode == .watch)
        #expect(open.status(now: start) == "批注已送回Claude Code")

        func serve(_ time: Date) throws { try box.store.heartbeat(session, waiting: false, serving: true, now: time) }
        try serve(start)
        #expect(open.status(now: start) == "批注已送回，Claude Code 正在处理")
        #expect(box.store.revising(now: start).map(\.id) == [session.id])

        // 锁住时，正文和批注都动不了。
        let call = try #require(try open.current.load(force: true))
        #expect(call.argument.contains(#""mode":"watch""#))
        #expect(try open.current.handle(.remove(id: "a1")) == nil && open.items.count == 1)

        open.checkOthers(now: start)
        #expect(open.changed.isEmpty)
        try box.write("b.md", "乙文，改过\n")
        open.checkOthers(now: start)
        #expect(open.changed == [1])
        #expect(open.status(now: start) == "Claude Code 正在修改 · 刚刚改过 b.md")
        let later = start.addingTimeInterval(300)
        try serve(later)
        #expect(open.status(now: later) == "Claude Code 有 5 分钟没改动了，可能已经改完，或在终端等你")
        #expect(open.status(now: later.addingTimeInterval(30)) == "Claude Code 已退出 · 5 分钟前改过 b.md")

        open.unlock()
        #expect(open.documents.allSatisfy { $0.mode == .edit })

        // 下一轮：和上一轮看到的内容比。
        let next = try box.store.open(paths: [b], client: "claude-code", previousSessionId: session.id)
        try serve(later)
        #expect(box.store.revising(now: later).isEmpty)
        let nextOpen = OpenReview(session: next, store: box.store)
        #expect(nextOpen.current.baseline == "乙文\n" && nextOpen.current.mode == .review)
        // 应用重启后，正在改的那次接得上。
        #expect(OpenReview(session: session, store: box.store).changed == [1])
    }

    @Test func otherEndings() throws {
        let terminal = try box.store.open(path: try box.write("a.md", "甲"), client: "vermilion")
        let open = OpenReview(session: terminal, store: box.store)
        try open.finish(.changesRequested)
        #expect(open.status() == "批注已送回终端，文件一有改动就会显示在这里")
        let gone = OpenReview(session: try box.store.open(path: try box.write("b.md", "乙"), client: "claude-code"), store: box.store)
        try gone.finish(.changesRequested)
        #expect(gone.status() == "Claude Code 已断开，批注已保存，它回来后可以取回")
        let good = OpenReview(session: try box.store.open(path: try box.write("c.md", "丙"), client: "claude-code"), store: box.store)
        try good.finish(.approved)
        #expect(good.status() == "已通过" && good.current.mode == .watch)
    }

    @Test func readsVersionOne() throws {
        let id = UUID().uuidString, folder = "home/sessions/\(id)/"
        try box.write(folder + "request.json", #"{"schemaVersion":1,"sessionId":"\#(id)","path":"/x/a.md","contentHash":"sha256:0","client":"vermilion","note":null,"previousSessionId":null,"replies":[],"createdAt":"2026-12-25T00:00:00Z"}"#)
        try box.write(folder + "result.json", #"{"schemaVersion":1,"sessionId":"\#(id)","path":"/x/a.md","outcome":"approved","overallComment":"","userEditedFile":true,"annotations":[],"completedAt":"2026-12-25T00:00:00Z"}"#)
        let session = try box.store.session(id: id)
        #expect(session.request.paths == ["/x/a.md"])
        #expect(box.store.result(session)?.files == [FileResult(path: "/x/a.md", userEditedFile: true, annotations: [])])
    }
}
