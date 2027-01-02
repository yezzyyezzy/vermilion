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

        open.checkChanges(now: start)
        #expect(open.changed.isEmpty)
        try box.write("b.md", "乙文，改过\n")
        open.checkChanges(now: start)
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

    /// 左侧的小字只看文件自己，点开哪一份都不变。
    @Test func fileStatusIgnoresSelection() throws {
        let a = try box.write("a.md", "甲文\n"), b = try box.write("b.md", "乙文\n"), c = try box.write("c.md", "丙文\n")
        let d = try box.write("d.md", "丁文\n"), now = Date()
        let first = try box.store.open(paths: [a, b], client: "agy"), second = try box.store.open(paths: [c, d], client: "agy")
        let queue = ReviewQueue(store: box.store)
        func rows(_ current: OpenReview?) -> [String: [String]] {
            Dictionary(uniqueKeysWithValues: queue.refresh(current: current, now: now).map { open in
                (open.session.id, open.documents.indices.map(open.fileStatus))
            })
        }
        #expect(rows(nil) == [first.id: ["还没看", "还没看"], second.id: ["还没看", "还没看"]])

        // 待审：看过的切走以后还算看过。
        let one = queue.review(first), two = queue.review(second)
        one.select(0)
        try annotate(one.current, "甲文", "改")
        one.select(1)
        two.select(0)
        let pending = [first.id: ["1 条批注", "没有批注"], second.id: ["没有批注", "还没看"]]
        #expect(rows(one) == pending && rows(two) == pending && rows(nil) == pending)
        #expect(queue.review(first) === one)

        // 送回以后：没开着的那次，文件改了也要显示。
        for (open, session) in [(one, first), (two, second)] {
            try open.finish(.changesRequested, now: now)
            try box.store.heartbeat(session, waiting: false, serving: true, now: now)
        }
        let sent = [first.id: ["1 条批注，还没改", "没有批注"], second.id: ["没有批注", "没有批注"]]
        #expect(rows(one) == sent && rows(two) == sent)
        try box.write("a.md", "甲文，改过\n")
        let changed = [first.id: ["已改动", "没有批注"], second.id: ["没有批注", "没有批注"]]
        #expect(rows(two) == changed)
        one.checkChanges(now: now)
        #expect(rows(one) == changed && rows(nil) == changed)
    }

    /// 用户解锁后自己改的字，不算对方改的。
    @Test func ownEditsAreNotTheirs() throws {
        let a = try box.write("a.md", "甲文\n")
        let open = OpenReview(session: try box.store.open(path: a, client: "agy"), store: box.store)
        try annotate(open.current, "甲文", "改")
        try open.finish(.changesRequested)
        open.unlock()
        let generation = try #require(sent(open.current.load(force: true))["generation"] as? Int)
        let before = render("甲文\n"), page = render("甲文，自己改\n")
        _ = try open.current.handle(.rendered(generation: generation, text: before.text, blocks: before.blocks, headings: []))
        _ = try open.current.handle(.edited(generation: generation, version: 1, markdown: "甲文，自己改\n", text: page.text,
                                            blocks: page.blocks, headings: [], positions: [:]))
        open.checkChanges()
        #expect(open.fileStatus(0) == "1 条批注，还没改")
        try box.write("a.md", "甲文，对方改\n")
        open.checkChanges()
        #expect(open.fileStatus(0) == "已改动")
    }

    /// 网页还没说这一份排好了，送来的改动不能写进去，另存一份。
    @Test func refusesEditsBeforeRendering() throws {
        let a = try box.write("a.md", "甲文\n")
        let session = try box.store.open(path: a, client: "agy"), open = OpenReview(session: session, store: box.store)
        let generation = try #require(sent(open.current.load(force: true))["generation"] as? Int)
        let page = render("别的内容\n")
        #expect(throws: VermilionError.self) {
            try open.current.handle(.edited(generation: generation, version: 1, markdown: "别的内容\n", text: page.text,
                                            blocks: page.blocks, headings: [], positions: [:]))
        }
        #expect(try MarkdownFile.load(a).text == "甲文\n")
        let kept = try FileManager.default.contentsOfDirectory(atPath: session.directory.path).filter { $0.hasPrefix("unsaved-") }
        #expect(kept.count == 1)
    }

    private func sent(_ call: WebCall?) throws -> [String: Any] {
        let argument = try #require(call).argument
        return try #require(JSONSerialization.jsonObject(with: Data(argument.utf8)) as? [String: Any])
    }

    /// 网页排好版以后，交给它的上一轮批注。
    private func earlier(_ document: DocumentController) throws -> [[String: Any]] {
        let generation = try #require(sent(document.load(force: true))["generation"] as? Int)
        let page = render(try MarkdownFile.load(document.path).text)
        let call = try document.handle(.rendered(generation: generation, text: page.text, blocks: page.blocks, headings: []))
        return try #require(sent(call)["earlier"] as? [[String: Any]])
    }

    /// 连着三轮：每一轮都看到上一轮的批注和回应，位置对得上，编号不和这一轮的混。
    @Test func repliesUnderEarlierNotes() throws {
        let a = try box.write("a.md", "甲文第一句很长\n乙句要改掉\n"), b = try box.write("b.md", "丙文第一句很长\n")
        let first = OpenReview(session: try box.store.open(paths: [a, b], client: "claude-code"), store: box.store)
        #expect(try earlier(first.current).isEmpty)
        try annotate(first.current, "甲文第一句很长", "一")
        try annotate(first.current, "乙句要改掉", "二")
        first.select(1)
        try annotate(first.current, "丙文第一句很长", "三")
        try first.finish(.changesRequested)

        try box.write("a.md", "新加一行\n甲文第一句很长\n完全不同\n")
        let next = try box.store.open(paths: [a, b], client: "claude-code", previousSessionId: first.session.id, replies: [
            Reply(annotationId: "a2", status: .done, message: "改了"), Reply(annotationId: "b1", status: .question, message: "哪一种？"),
            Reply(annotationId: "a9", status: .declined, message: "编号写错"),
        ])
        let second = OpenReview(session: next, store: box.store)
        let notes = try earlier(second.current)
        #expect(notes.map { $0["id"] as? String } == ["earlier-a1", "earlier-a2", "earlier-?0"])
        #expect(notes.map { ($0["replies"] as? [Any])?.count } == [0, 1, 1])
        #expect(notes[0]["start"] as? Int == 5 && notes[0]["end"] as? Int == 12)
        #expect(notes[1]["start"] as? Int == notes[1]["end"] as? Int && notes[1]["quote"] as? String == "乙句要改掉")
        #expect(second.documents[1].earlier.map(\.replies.first?.status) == [.question])
        #expect(second.items.isEmpty)      // 旧批注不算这一轮的

        // 审到一半补来的回应也收得到。
        _ = try box.store.open(paths: [a], client: "claude-code", replies: [Reply(annotationId: "a1", status: .partial, message: "补")])
        #expect(second.refreshRequest() && !second.refreshRequest())
        #expect(second.current.earlier[0].replies.map(\.message) == ["补"])

        try annotate(second.current, "完全不同", "四")
        try second.finish(.changesRequested)
        #expect(second.documents.allSatisfy { $0.earlier.isEmpty })   // 送回以后只留这一轮的

        // 第三轮只送一份：看到的是第二轮的，不是第一轮的。
        let third = OpenReview(session: try box.store.open(paths: [a], client: "claude-code", previousSessionId: second.session.id,
            replies: [Reply(annotationId: "a1", status: .done, message: "好")]), store: box.store)
        #expect(third.current.earlier.map(\.annotation?.body) == ["四"] && third.current.earlier[0].replies.count == 1)
        try third.finish(.approved)

        // 没说接着哪一轮，也没有回应：当成新的审阅。
        let fresh = OpenReview(session: try box.store.open(paths: [a], client: "claude-code"), store: box.store)
        #expect(fresh.current.earlier.isEmpty)
    }

    /// 上一轮批过的文件这一轮没有送审，它的回应放在第一份里。
    @Test func repliesForFilesLeftOut() throws {
        let a = try box.write("a.md", "甲文\n"), b = try box.write("b.md", "乙文\n")
        let first = OpenReview(session: try box.store.open(paths: [a, b], client: "agy"), store: box.store, showing: b)
        try annotate(first.current, "乙文", "改")
        try first.finish(.changesRequested)
        let next = try box.store.open(paths: [a], client: "agy", previousSessionId: first.session.id,
                                      replies: [Reply(annotationId: "b1", status: .done, message: "改好了")])
        let note = try #require(OpenReview(session: next, store: box.store).current.earlier.first)
        #expect(note.isElsewhere && note.annotation?.quote == "乙文" && note.replies.count == 1)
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
