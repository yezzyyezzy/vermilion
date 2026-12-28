import Foundation
import Testing
@testable import VermilionCore

@Suite struct MergeTests {
    let base = "一\n\n二\n\n三\n\n四"

    @Test func separateChangesBothStay() {
        #expect(Merge.lines(base: base, mine: "一改\n\n二\n\n三\n\n四", theirs: "一\n\n二\n\n新段\n\n三改\n\n四") == "一改\n\n二\n\n新段\n\n三改\n\n四")
        #expect(Merge.lines(base: base, mine: "二\n\n三\n\n四", theirs: "一\n\n二\n\n三\n\n四\n\n五") == "二\n\n三\n\n四\n\n五")
        #expect(Merge.lines(base: base, mine: "一\n\n二\n\n三", theirs: "零\n\n" + base) == "零\n\n一\n\n二\n\n三")
        #expect(Merge.lines(base: base, mine: base, theirs: "别的") == "别的")
        #expect(Merge.lines(base: base, mine: "别的", theirs: base) == "别的")
    }

    @Test func sameChangeCountsOnce() {
        #expect(Merge.lines(base: base, mine: "一改\n\n二改\n\n三\n\n四", theirs: "一改\n\n二\n\n三\n\n四改") == "一改\n\n二改\n\n三\n\n四改")
    }

    @Test func overlappingChangesAreRefused() {
        #expect(Merge.lines(base: base, mine: "一\n\n二甲\n\n三\n\n四", theirs: "一\n\n二乙\n\n三\n\n四") == nil)
        #expect(Merge.lines(base: base, mine: "一\n\n三\n\n四", theirs: "一\n\n二乙\n\n三\n\n四") == nil)
        #expect(Merge.lines(base: "甲\n乙", mine: "甲1\n乙", theirs: "甲\n乙1") == nil)     // 挨着的两行
    }
}

@Suite struct LiveTests {
    let box: Sandbox
    init() throws { box = try Sandbox() }

    private func open(_ paths: [String]) throws -> OpenReview {
        OpenReview(session: try box.store.open(paths: paths, client: "claude-code", live: true), store: box.store)
    }

    @discardableResult
    private func show(_ open: OpenReview, force: Bool = true) throws -> Int {
        let call = try #require(try open.current.load(force: force))
        return try rendered(open, call)
    }

    private func rendered(_ open: OpenReview, _ call: WebCall) throws -> Int {
        let sent = try #require(JSONSerialization.jsonObject(with: Data(call.argument.utf8)) as? [String: Any])
        let generation = try #require(sent["generation"] as? Int)
        let page = render(try #require(sent["markdown"] as? String))
        _ = try open.handle(.rendered(generation: generation, text: page.text, blocks: page.blocks, headings: []))
        return generation
    }

    private func note(_ open: OpenReview, _ generation: Int, _ quote: String, _ text: String, isDraft: Bool = false) throws {
        let p = position(quote, in: try #require(open.current.review?.rendered))
        _ = try open.handle(.save(generation: generation, id: nil, start: p.start, end: p.end, kind: .comment, text: text, isDraft: isDraft))
    }

    private func edit(_ open: OpenReview, _ generation: Int, _ text: String) throws -> WebCall? {
        let page = render(text)
        return try open.handle(.edited(generation: generation, version: 1, markdown: text, text: page.text, blocks: page.blocks,
                                       headings: [], positions: [:]))
    }

    private func reply(_ id: String, _ status: ReplyStatus = .done, _ message: String = "好") -> Reply {
        Reply(annotationId: id, status: status, message: message)
    }

    @Test func oneCommentGoesOutAtOnceAndTheThreadContinues() throws {
        let open = try open([try box.write("a.md", "甲文第一句\n\n乙文第二句\n")]), session = open.session
        let page = try show(open)
        try note(open, page, "甲文第一句", "为什么？")
        try note(open, page, "乙文第二句", "没写完", isDraft: true)
        #expect(open.live.thread("a1").state == .queued && open.live.thread("a2").state == .held)

        let batch = try #require(try box.store.take(session, includesStale: false))
        try box.store.heartbeat(session, waiting: false, serving: true)
        #expect(batch.messages.map(\.annotationId) == ["a1"] && batch.again.isEmpty && !batch.userEdited)
        #expect(open.refreshReplies() && open.live.thread("a1").state == .working)
        try box.store.record([reply("a1", .question, "因为……")], for: session)
        #expect(open.refreshReplies() && open.live.thread("a1").state == .answered(.question))
        #expect(try box.store.take(session, includesStale: true) == nil)

        try open.followUp("a1", "那就改短")
        let next = try #require(try box.store.take(session, includesStale: false))
        let text = ResultText.format(next, session: session)
        #expect(text.contains("[a1] 第 1 行 · 意见 · 接着这条往下说\n原文：甲文第一句\n批注：那就改短"))
        try box.store.record([reply("a1")], for: session)
        try box.store.record([reply("a1")], for: session)      // 断开后原样重来
        open.refreshReplies()
        #expect(open.live.thread("a1").entries.count == 4 && open.live.thread("a1").state == .answered(.done))
        // 应用重启后还在。
        #expect(OpenReview(session: session, store: box.store).live.thread("a1").entries.count == 4)
    }

    @Test func heldCommentsGoTogether() throws {
        let open = try open([try box.write("a.md", "甲文第一句\n"), try box.write("b.md", "乙文第一句\n")])
        open.sendsImmediately = false
        try note(open, try show(open), "甲文第一句", "一")
        open.select(1)
        try note(open, try show(open), "乙文第一句", "二")
        #expect(try box.store.take(open.session, includesStale: false) == nil && open.held().count == 2)
        try open.sendHeld(overall: " 口气再直接些 ")
        #expect(open.held().isEmpty)
        let text = ResultText.format(try #require(try box.store.take(open.session, includesStale: false)), session: open.session)
        #expect(text.hasPrefix("新批注 3 条，审阅还没结束。") && text.contains("文件：\(open.documents[1].path)\n原文：乙文第一句"))
        #expect(text.hasSuffix("[all] 总体意见\n批注：口气再直接些"))
        try box.store.record([reply("all")], for: open.session)
    }

    /// 一次审两份：各送各的，各通过各的。
    @Test func filesGoOutAndPassOnTheirOwn() throws {
        let open = try open([try box.write("a.md", "甲文第一句\n"), try box.write("b.md", "乙文第一句\n")]), session = open.session
        open.sendsImmediately = false
        let first = try show(open)
        try note(open, first, "甲文第一句", "一")
        open.select(1)
        let second = try show(open)
        try note(open, second, "乙文第一句", "二")
        try open.sendHeld(in: 0)
        #expect(open.held().map(\.annotation.id) == ["b1"])
        #expect(try box.store.take(session, includesStale: false)?.messages.map(\.annotationId) == ["a1"])
        try box.store.record([reply("a1")], for: session)

        // 通过第一份：锁住它，第二份照样能批、能送，审阅没结束。
        try open.approve(0)
        #expect(open.phase == .reviewing && !box.store.isFinished(session))
        #expect(open.documents.map(\.mode) == [.watch, .review] && open.fileStatus(0) == "已通过" && open.fileStatus(1) == "1 条批注")
        try note(open, second, "乙文第一句", "三")
        try open.sendHeld(in: 1)
        let batch = try #require(try box.store.take(session, includesStale: false))
        #expect(batch.messages.map(\.annotationId) == ["b1", "b2"])
        #expect(ResultText.format(batch, session: session).contains("不要再改：\(open.documents[0].path)\n"))
        #expect(OpenReview(session: session, store: box.store).documents.map(\.mode) == [.watch, .review])   // 重启后还记得

        try open.reopen(0)
        #expect(open.documents[0].mode == .review)
        try open.approve(1)
        #expect(open.phase == .reviewing)
        try open.approve(0)
        #expect(open.phase == .approved && box.store.result(session)?.outcome == .approved)
    }

    /// 绿线只标对方改的，用户自己改的不标；用户连着打字时，对方改了两次也接得上。
    @Test func baselineFollowsOwnEdits() throws {
        let path = try box.write("a.md", "甲文第一句\n\n乙文第二句\n\n丙文第三句\n"), open = try open([path])
        let page = try show(open)
        #expect(open.current.baseline == "甲文第一句\n\n乙文第二句\n\n丙文第三句\n")
        _ = try edit(open, page, "甲文我改\n\n乙文第二句\n\n丙文第三句\n")
        #expect(open.current.baseline == "甲文我改\n\n乙文第二句\n\n丙文第三句\n")
        // 网页还没换上新内容，用户又接着打字。
        try box.write("a.md", "甲文我改\n\n乙文第二句\n\n丙文对方改\n")
        _ = try open.current.load()
        try box.write("a.md", "甲文我改\n\n乙文第二句\n\n丙文对方又改\n")
        _ = try open.current.load()
        _ = try edit(open, page, "甲文我改了\n\n乙文第二句\n\n丙文第三句\n")
        _ = try edit(open, page, "甲文我改了又改\n\n乙文第二句\n\n丙文第三句\n")
        #expect(try MarkdownFile.load(path).text == "甲文我改了又改\n\n乙文第二句\n\n丙文对方又改\n")
        #expect(OpenReview(session: open.session, store: box.store).current.baseline == "甲文我改了又改\n\n乙文第二句\n\n丙文第三句\n")
        open.checkChanges()
        #expect(open.changed == [0])
    }

    @Test func missedCommentsAreSentOnceMore() throws {
        let open = try open([try box.write("a.md", "甲文第一句\n\n乙文第二句\n")]), session = open.session
        let page = try show(open)
        try note(open, page, "甲文第一句", "一")
        try note(open, page, "乙文第二句", "二")
        #expect(throws: VermilionError.self) { try box.store.record([reply("a1")], for: session) }   // 还没送出
        _ = try box.store.take(session, includesStale: false)
        #expect(throws: VermilionError.self) { try box.store.record([reply("a1"), reply("a9")], for: session) }
        #expect(box.store.replies(session).answers.isEmpty)
        try box.store.record([reply("a1")], for: session)
        let again = try #require(try box.store.take(session, includesStale: false))
        #expect(again.messages.map(\.annotationId) == ["a2"] && again.again == [2])
        #expect(try box.store.take(session, includesStale: false) == nil)
        try box.store.heartbeat(session, waiting: true)
        open.refreshReplies()
        #expect(open.live.thread("a2").state == .unanswered)
        #expect(try box.store.take(session, includesStale: true)?.messages.count == 1)      // 对方重新来请求
    }

    @Test func sentCommentsCannotBeChangedOnlyWithdrawnInTime() throws {
        let open = try open([try box.write("a.md", "甲文第一句\n")])
        let page = try show(open)
        try note(open, page, "甲文第一句", "一")
        #expect(throws: VermilionError.self) {
            try open.handle(.save(generation: page, id: "a1", start: 0, end: 3, kind: .comment, text: "换", isDraft: false))
        }
        _ = try open.handle(.remove(id: "a1"))
        #expect(open.items.isEmpty && box.store.comments(open.session).messages.isEmpty)
        try note(open, page, "甲文第一句", "二")
        _ = try box.store.take(open.session, includesStale: false)
        #expect(throws: VermilionError.self) { try open.handle(.remove(id: "a2")) }
        #expect(open.items.count == 1)
    }

    @Test func editingWhileTheOtherSideEdits() throws {
        let path = try box.write("a.md", "甲文第一句\n\n乙文第二句\n\n丙文的第三句\n"), open = try open([path])
        let page = try show(open)
        try note(open, page, "丙文的第三句", "三")
        // 对方改了乙，用户在旧内容上改了甲：都留下，网页拿到合并后的内容。
        try box.write("a.md", "甲文第一句\n\n乙文改过\n\n丙文的第三句\n")
        let call = try #require(try edit(open, page, "开头\n\n甲文第一句，我改\n\n乙文第二句\n\n丙文的第三句\n"))
        let merged = "开头\n\n甲文第一句，我改\n\n乙文改过\n\n丙文的第三句\n"
        #expect(call.function == "load")
        #expect(try MarkdownFile.load(path).text == merged)
        let next = try rendered(open, call)
        let batch = try #require(try box.store.take(open.session, includesStale: false))
        #expect(batch.userEdited && batch.messages[0].annotation?.startLine == 7)     // 行号跟着走

        // 网页已经按新内容排过版，用户在旧内容上打的字才到。
        try box.write("a.md", merged.replacingOccurrences(of: "丙文的第三句", with: "丙文改过"))
        let latest = try show(open, force: false)
        let late = try #require(try edit(open, next, merged.replacingOccurrences(of: "开头", with: "新开头")))
        #expect(late.function == "load" && latest > next)
        #expect(try MarkdownFile.load(path).text == "新开头\n\n甲文第一句，我改\n\n乙文改过\n\n丙文改过\n")

        // 同一段都改了：不覆盖，用户那份另存。
        let last = try rendered(open, late)
        let before = "新开头\n\n甲文第一句，对方改\n\n乙文改过\n\n丙文改过\n"
        try box.write("a.md", before)
        #expect(throws: VermilionError.self) { try edit(open, last, "新开头\n\n甲文第一句，我又改\n\n乙文改过\n\n丙文改过\n") }
        #expect(try MarkdownFile.load(path).text == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: open.session.directory.path).contains { $0.hasPrefix("unsaved-") })
    }

    @Test func statusSaysWhoIsBusy() throws {
        let open = try open([try box.write("a.md", "甲文第一句\n")]), session = open.session, start = Date()
        try note(open, try show(open), "甲文第一句", "一")
        _ = try box.store.take(session, includesStale: false, now: start)
        func serve(_ now: Date) throws { try box.store.heartbeat(session, waiting: false, serving: true, now: now) }
        try serve(start)
        open.refreshReplies(now: start)
        #expect(open.live.isLocked("a1"))
        #expect(open.status(now: start) == "Claude Code 正在处理 1 条批注")
        let later = start.addingTimeInterval(240)
        try serve(later)
        #expect(open.refreshReplies(now: later) && !open.live.isLocked("a1"))
        #expect(open.status(now: later) == "Claude Code 处理了 4 分钟还没回应，可能在终端等你")
        try box.store.record([reply("a1")], for: session)
        open.refreshReplies(now: later)
        #expect(open.status(now: later).contains("没有在等了"))
        try box.store.heartbeat(session, waiting: true, now: later)
        #expect(open.status(now: later) == "Claude Code 在等你")
    }
}
