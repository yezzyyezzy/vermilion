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

        // 通过第一份：锁住它的正文，第二份照样能批、能送，审阅没结束。
        try open.approve(0)
        #expect(open.phase == .reviewing && !box.store.isFinished(session))
        #expect(open.documents.map(\.isApproved) == [true, false] && open.fileStatus(0) == "已通过" && open.fileStatus(1) == "1 条批注")
        try note(open, second, "乙文第一句", "三")
        try open.sendHeld(in: 1)
        let batch = try #require(try box.store.take(session, includesStale: false))
        #expect(batch.messages.map(\.annotationId) == ["b1", "b2"])
        #expect(ResultText.format(batch, session: session).contains("不要再改：\(open.documents[0].path)\n"))
        #expect(OpenReview(session: session, store: box.store).documents.map(\.isApproved) == [true, false])   // 重启后还记得

        try open.reopen(0)
        #expect(!open.documents[0].isApproved)
        try open.approve(1)
        #expect(open.phase == .reviewing)
        try open.approve(0)
        #expect(open.isStandby && !box.store.isFinished(session))
        try open.end()
        #expect(open.phase == .approved && box.store.result(session)?.outcome == .approved)
    }

    /// 全部通过以后还能补意见，补了就撤回那一份的通过；点「结束审阅」才有结论。
    @Test func commentsAfterEverythingPassed() throws {
        let open = try open([try box.write("a.md", "甲文第一句\n"), try box.write("b.md", "乙文第一句\n")]), session = open.session
        let generation = try show(open)
        for file in 0..<2 { try open.approve(file) }
        #expect(open.isStandby && box.store.isStandby(session) && box.store.awaiting().isEmpty)
        #expect(OpenReview(session: session, store: box.store).isStandby)
        try open.end(); try open.end()   // 点两次不出错
        #expect(!open.isStandby)

        let second = try self.open([try box.write("c.md", "丙文第一句\n"), try box.write("d.md", "丁文第一句\n")]), s = second.session
        let shown = try show(second)
        #expect(shown > generation)
        for file in 0..<2 { try second.approve(file) }
        // 草稿不算，写好的才算。
        try note(second, shown, "丙文第一句", "草", isDraft: true)
        #expect(second.isStandby)
        try note(second, shown, "丙文第一句", "补一条")
        #expect(!second.isStandby && !second.isApproved(0) && second.isApproved(1))
        let batch = try #require(try box.store.take(s, includesStale: false))
        #expect(batch.messages.map(\.text) == ["补一条"] && batch.approvedFiles == [1])
        try box.store.record([reply(batch.messages[0].annotationId)], for: s)
        // 再通过（草稿一起送出），再追问一句，也一样；整篇意见撤回正在看的那份。
        try second.approve(0)
        _ = try second.handle(.reply(id: batch.messages[0].annotationId, text: "再短些"))
        #expect(!second.isApproved(0) && box.store.unanswered(s).count == 2)
        try second.approve(0)
        try second.sendOverall("口气再直接些")
        #expect(!second.isApproved(0))
        try second.approve(0)
        // 结束时还有没处理的，一起带给对方。
        #expect(second.isStandby && second.waitingCount() == 3)
        try second.end()
        #expect(box.store.result(s)?.outcome == .approved && box.store.unanswered(s).count == 3)
    }

    /// 没有人在等时说得出来，意见都留着，接上以后送到。
    @Test func nobodyWaitingIsVisible() throws {
        let open = try open([try box.write("a.md", "甲文第一句\n")]), session = open.session, start = Date()
        let generation = try show(open)
        try open.approve(0, now: start)
        try box.store.heartbeat(session, waiting: true, now: start)
        #expect(!open.isAbandoned(now: start) && open.status(now: start) == "已全部通过 · Claude Code 在后台待命，想到什么还能接着批")
        try box.store.heartbeat(session, waiting: false, serving: true, now: start)      // 按了 Esc
        #expect(open.isAbandoned(now: start) && open.status(now: start).hasPrefix("已全部通过 · Claude Code 没有在等了，再写的意见会存好"))
        try note(open, generation, "甲文第一句", "补一条")
        try box.store.heartbeat(session, waiting: false, serving: false, now: start)     // 退出了终端
        #expect(open.status(now: start) == "Claude Code 已断开，你的 1 条意见已存好，回到它的会话说「继续审阅」就能接上")
        #expect(open.resumeLine.contains(session.id))
        #expect(try box.store.take(session, includesStale: true)?.messages.map(\.text) == ["补一条"])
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

    @Test func handedOffCommentsDoNotHoldUpTheRest() throws {
        let open = try open([try box.write("a.md", "甲文第一句\n\n乙文第二句\n")]), session = open.session, start = Date()
        let page = try show(open)
        try note(open, page, "甲文第一句", "慢")
        _ = try box.store.take(session, includesStale: false, now: start)
        open.refreshReplies(now: start)
        #expect(open.live.thread("a1").state == .taken)         // 取走以后没有心跳
        try box.store.record([], background: ["a1"], for: session, now: start)
        try box.store.heartbeat(session, waiting: true, now: start)
        open.refreshReplies(now: start)
        #expect(open.live.thread("a1").state == .working && open.live.isLocked("a1"))
        #expect(open.status(now: start) == "Claude Code 在后台处理 1 条，可以接着批")
        // 对这条又补了一句：等分身回应以后再送，不会算成已经答过。
        try open.followUp("a1", "顺便短些")
        try note(open, page, "乙文第二句", "快")
        #expect(try box.store.take(session, includesStale: true, now: start)?.messages.map(\.text) == ["快"])
        try box.store.record([reply("a1")], for: session, now: start)
        #expect(try box.store.take(session, includesStale: false, now: start)?.messages.map(\.text) == ["顺便短些", "快"])

        // 分身一小时没有回应，或者服务退出了，再送一次。
        try box.store.record([reply("a2")], background: ["a1"], for: session, now: start)
        #expect(try box.store.take(session, includesStale: false, now: start) == nil)
        #expect(try box.store.take(session, includesStale: false, now: start.addingTimeInterval(3700))?.messages.map(\.text) == ["顺便短些"])
        var log = box.store.replies(session)
        log.handoffs = ["a1": .init(pid: 99_999_999, at: start)]
        #expect(log.handoff("a1", now: start) == nil)
        // 以前的记录里没有这一项，照样读得出来。
        #expect(try JSONDecoder().decode(ReplyLog.self, from: Data(#"{"schemaVersion":3,"deliveries":{},"answers":[],"seenEdits":0}"#.utf8)).handoffs == nil)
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

    /// 后台命令和 MCP 服务是两个进程：后来的接手，先来的悄悄退出，不会两边都等。
    @Test func laterProcessTakesOver() throws {
        let session = try open([try box.write("a.md", "甲文第一句\n")]).session, url = session.directory.appendingPathComponent("waiter.json")
        var looks = 0
        let end = try LiveWait.run(session, store: box.store, pollInterval: 0.01, isCancelled: {
            looks += 1
            if looks == 3 { try? JSONFile.write(Waiter(pid: getpid() + 1, waiting: true, heartbeatAt: Date()), to: url) }
            return looks > 200
        }, isSuperseded: { false })
        #expect(end == .superseded && looks < 10 && box.store.isHeldByOther(session))
        #expect(!box.store.isHeldByOther(session, now: Date().addingTimeInterval(30)))   // 那边没了
    }

    /// 只有接入时许可过，才让 Claude Code 用后台命令等。
    @Test func standbyCommandNeedsPermission() throws {
        let session = try open([try box.write("a.md", "甲\n")]).session, helper = StandbyCommand.helper
        func find(_ executable: String = StandbyCommand.helper) -> String? {
            StandbyCommand.find(session, executable: executable, home: box.root, environment: [:])
        }
        #expect(find() == nil)
        let shipped = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../integrations/claude-code/settings.json").standardized
        try FileManager.default.createDirectory(at: box.root.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: shipped, to: box.root.appendingPathComponent(".claude/settings.json"))
        #expect(find() == "\(helper) wait \(session.id)" && find("/tmp/vermilion") == nil)
        let other = try box.store.open(path: try box.write("b.md", "乙\n"), client: "antigravity-client")
        #expect(StandbyCommand.find(other, executable: helper, home: box.root, environment: [:]) == nil)
        try box.write(".gemini/antigravity-cli/settings.json", String(contentsOf: shipped.appendingPathComponent("../../agy/settings.json").standardized, encoding: .utf8))
        #expect(StandbyCommand.find(other, executable: helper, home: box.root, environment: [:]) == "\(helper) wait \(other.id)")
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
