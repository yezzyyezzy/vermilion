import Foundation
import Testing
@testable import VermilionCore

struct QueueListTests {
    let box: Sandbox
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws { box = try Sandbox() }

    private func send(_ conversation: String, _ names: [String], minutes: Double = 0) throws -> Session {
        try box.store.open(paths: names.map { try box.write($0, "文\n") }, client: "claude-code", live: true,
                           origin: Origin(conversationId: conversation, title: conversation), now: start.addingTimeInterval(minutes * 60))
    }

    private func names(_ sections: [QueueList.Section]) -> [[String]] {
        sections.map { [$0.group.title] + $0.entries.map(\.name) + ["|"] + $0.passed.map(\.name) }
    }

    @Test func foldsPassedFiles() throws {
        let queue = ReviewQueue(store: box.store)
        let one = queue.review(try send("甲", ["a.md", "b.md", "c.md"]))
        _ = try send("乙", ["d.md"], minutes: 1)
        var list = QueueList()
        func refresh(_ current: OpenReview?, _ later: TimeInterval = 120) {
            list.currentID = current.map { "\($0.session.id)#\($0.index)" }
            list.update(queue.groups(current: current, now: start.addingTimeInterval(later)))
        }
        one.select(0)
        try one.approve(0, now: start)
        refresh(one)
        // 开着的那份收起时也看得见，切走才藏起来。
        #expect(names(list.sections) == [["甲", "b.md", "c.md", "|", "a.md"], ["乙", "d.md", "|"]])
        one.select(1)
        refresh(one)
        #expect(names(list.sections) == [["甲", "b.md", "c.md", "|"], ["乙", "d.md", "|"]] && list.sections[0].passedCount == 1)
        let group = list.groups[0].id
        list.toggle(group)
        #expect(names(list.sections)[0] == ["甲", "b.md", "c.md", "|", "a.md"])
        // 撤回通过，回到等着批的里面。
        try one.reopen(0)
        refresh(one)
        #expect(names(list.sections)[0] == ["甲", "a.md", "b.md", "c.md", "|"] && list.sections[0].passedCount == 0)

        // 全部通过，移到最下面，切走以后还找得到。
        for file in 0..<3 { try one.approve(file, now: start) }
        refresh(one)
        #expect(names(list.sections) == [["乙", "d.md", "|"]] && names(list.passedSections) == [["甲", "b.md", "|"]])
        refresh(nil)
        #expect(list.passedSections.isEmpty && list.passedGroupCount == 1 && !list.showsByItself && list.first?.name == "d.md")
        list.togglePassed()
        #expect(names(list.passedSections) == [["甲", "a.md", "b.md", "c.md", "|"]])
        // 点回去看，还是原来那次。
        #expect(queue.review(one.session) === one)

        // b.md 又送审，旧的那行不再列。
        _ = try send("甲", ["b.md"], minutes: 3)
        refresh(nil, 240)
        #expect(names(list.sections) == [["甲", "b.md", "|", "a.md", "c.md"], ["乙", "d.md", "|"]])

        // 过了一天，通过的不再列，等着批的都在。
        refresh(nil, 90000)
        #expect(names(list.sections) == [["乙", "d.md", "|"], ["甲", "b.md", "|"]])
    }

    /// 用户收起的会话，只有又来了要批的文件才自己展开。
    @Test func foldsSections() throws {
        let queue = ReviewQueue(store: box.store)
        let one = queue.review(try send("甲", ["a.md", "b.md"]))
        _ = try send("乙", ["c.md"], minutes: 1)
        var list = QueueList()
        func refresh() { list.update(queue.groups(current: one, now: start.addingTimeInterval(600))) }
        refresh()
        let first = list.groups[0].id, second = list.groups[1].id
        list.toggleFold(first)
        list.toggleFold(second)
        #expect(list.isFolded(first) && list.isFolded(second))
        // 定时刷新、批完一份，都保持收起。
        refresh()
        try one.approve(0, now: start)
        refresh()
        #expect(list.isFolded(first) && list.groups[0].waitingCount == 1)
        // 同一个会话新送来一份，只展开它。
        _ = try send("甲", ["d.md"], minutes: 2)
        refresh()
        #expect(!list.isFolded(first) && list.isFolded(second))
        // 只看收起的那个会话，要看得见里面的文件。
        list.show(only: second)
        #expect(list.filter == second && !list.isFolded(second))
        list.toggleFold(second)
        #expect(list.isFolded(second))
    }

    /// 只有「通过」留下来，要求修改和放弃的照旧。
    @Test func onlyApprovedStays() throws {
        let queue = ReviewQueue(store: box.store)
        for (name, outcome) in [("a.md", Outcome.approved), ("b.md", .dismissed), ("c.md", .changesRequested)] {
            try queue.review(try send(name, [name])).finish(outcome, now: start)
        }
        let groups = queue.groups(current: nil, now: start)
        #expect(groups.map(\.title) == ["a.md"] && groups[0].entries.allSatisfy(\.isHistory))
        // 应用重启后也找得到。
        #expect(ReviewQueue(store: box.store).groups(current: nil, now: start) == groups)
        var list = QueueList()
        list.update(groups)
        #expect(list.first == nil && list.hasOthers && !list.showsByItself)
    }

    @Test func filtering() throws {
        let queue = ReviewQueue(store: box.store)
        let one = queue.review(try send("甲", ["a.md"])), two = queue.review(try send("乙", ["b.md", "c.md"], minutes: 1))
        var list = QueueList()
        func refresh() { list.update(queue.groups(current: nil, now: start.addingTimeInterval(600))) }
        refresh()
        list.show(only: list.groups[0].id)
        #expect(names(list.sections) == [["甲", "a.md", "|"]] && list.hiddenWaitingCount == 2)
        try two.approve(0, now: start)
        refresh()
        #expect(list.filter != nil && list.hiddenWaitingCount == 1)

        // 同一个会话的不影响筛选，别的会话新送来的要看得见。
        list.reveal(session: one.session.id)
        #expect(list.filter != nil)
        let new = try send("丙", ["e.md"], minutes: 2)
        refresh()
        #expect(list.hiddenWaitingCount == 2)
        list.reveal(session: new.id)
        #expect(list.filter == nil && list.sections.count == 3)

        // 选中的会话批完了，自动回到全部。
        list.show(only: list.groups[0].id)
        try one.approve(0, now: start)
        refresh()
        #expect(list.filter == nil && list.hiddenWaitingCount == 0 && names(list.sections) == [["乙", "c.md", "|"], ["丙", "e.md", "|"]])
        list.show(only: "没有这个会话")
        #expect(list.filter == nil)
    }
}
