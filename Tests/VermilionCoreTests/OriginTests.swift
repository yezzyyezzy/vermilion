import Foundation
import Testing
@testable import VermilionCore

struct OriginTests {
    let box: Sandbox
    let old = "87A0E25B-d222-49c7-8a0c-b9707f89c12b".lowercased(), new = "88714a01-51b5-4205-b8f9-3c3508de1acf"

    init() throws { box = try Sandbox() }

    private func finder(_ environment: [String: String]) -> OriginFinder {
        OriginFinder(home: box.root, environment: environment, directory: "/work/here", parent: 77)
    }

    private func transcript(_ id: String, _ lines: [String]) throws {
        try box.write(".claude/projects/-work-proj/\(id).jsonl", lines.joined(separator: "\n") + "\n")
    }

    @Test func claudeTitle() throws {
        let environment = ["CLAUDE_CODE_SESSION_ID": old, "CLAUDE_PROJECT_DIR": "/work/proj"]
        #expect(finder(environment).find(client: "claude-code") == Origin(conversationId: old, folder: "/work/proj"))

        let quoted = #"{"type":"user","message":"{\"type\":\"custom-title\",\"customTitle\":\"假的\"}"}"#
        try transcript(old, [#"{"type":"ai-title","aiTitle":"旧标题"}"#, quoted, #"{"type":"ai-title","aiTitle":"比较\n两种  托管"}"#, #"{"type":"ai-ti"#])
        #expect(finder(environment).find(client: "claude-code").title == "比较 两种 托管")

        // 用户自己起的名字优先，不管写在前面还是后面。
        try transcript(old, [#"{"type":"custom-title","customTitle":"我起的"}"#, #"{"type":"ai-title","aiTitle":"自动的"}"#])
        #expect(finder(environment).find(client: "claude-code").title == "我起的")
    }

    /// 记录很长时，标题可能只在开头。
    @Test func titleInLongTranscript() throws {
        let filler = #"{"type":"user","message":"\#(String(repeating: "字", count: 2000))"}"#
        try transcript(old, [#"{"type":"ai-title","aiTitle":"开头"}"#] + Array(repeating: filler, count: 1000))
        #expect(finder(["CLAUDE_CODE_SESSION_ID": old]).find(client: "claude-code").title == "开头")
    }

    /// /clear 以后环境变量还是旧会话，以进程登记文件为准。
    @Test func clearedConversation() throws {
        try transcript(old, [#"{"type":"ai-title","aiTitle":"旧的"}"#])
        try transcript(new, [#"{"type":"ai-title","aiTitle":"新的"}"#])
        try box.write(".claude/sessions/77.json", #"{"pid":77,"sessionId":"\#(new)","cwd":"/work/proj"}"#)
        let origin = finder(["CLAUDE_CODE_SESSION_ID": old]).find(client: "claude-code")
        #expect(origin.conversationId == new && origin.title == "新的")
    }

    @Test func agyTitle() throws {
        let meta = ["antigravity.google/conversation_id": new, "antigravity.google/root_conversation_id": old]
        #expect(finder([:]).find(client: "antigravity-client", meta: meta) == Origin(conversationId: old, folder: "/work/here"))
        try box.write(".gemini/antigravity-cli/annotations/\(old).pbtxt", #"title:"选\"数据库\"" last_user_view_time:{seconds:1}"#)
        #expect(finder([:]).find(client: "antigravity-client", meta: meta).title == #"选"数据库""#)
        #expect(finder([:]).find(client: "agy", meta: ["antigravity.google/conversation_id": "../x"]).conversationId == nil)
        #expect(OriginFinder.textProtoTitle(Data(#"a:1 title: "\346\234\261\n批""#.utf8)) == "朱 批")
        #expect(OriginFinder.textProtoTitle(Data(#"subtitle:"x""#.utf8)) == nil && OriginFinder.textProtoTitle(Data(#"title:"没写完"#.utf8)) == nil)
    }

    @Test func untrustedInput() throws {
        // 在 Claude Code 里启动的 AGY 也看得到这个变量，不能认错。
        #expect(finder(["CLAUDE_CODE_SESSION_ID": old]).find(client: "antigravity-client").conversationId == nil)
        #expect(finder(["CLAUDE_CODE_SESSION_ID": "../../x"]).find(client: "claude-code") == Origin(folder: "/work/here"))
        #expect(OriginFinder.clean(" \n ") == nil && OriginFinder.clean(String(repeating: "长", count: 500))?.count == 121)
    }

    @Test func grouping() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let day = calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 9, minute: 5))!
        func open(_ name: String, _ client: String, _ origin: Origin?, minutes: Double) throws -> OpenReview {
            let path = try box.write(name, "文\n")
            return OpenReview(session: try box.store.open(paths: [path], client: client, origin: origin,
                                                          now: day.addingTimeInterval(minutes * 60)), store: box.store)
        }
        func groups(_ reviews: [OpenReview], now: Date) -> [[String]] {
            Conversation.group(reviews, now: now, calendar: calendar).map { group in
                [group.title, group.detail] + group.reviews.map { ($0.session.request.paths[0] as NSString).lastPathComponent }
            }
        }
        let reviews = [
            try open("a.md", "claude-code", Origin(conversationId: old, folder: "/w/zhupi", title: "起初"), minutes: 0),
            try open("b.md", "antigravity-client", Origin(folder: "/w/报告"), minutes: 1),
            try open("c.md", "claude-code", Origin(conversationId: old, folder: "/w/zhupi", title: "选数据库"), minutes: 2),
            try open("d.md", "claude-code", Origin(conversationId: new, folder: "/w/zhupi", title: "选数据库"), minutes: 3),
            try open("旧/e.md", "vermilion", nil, minutes: 4),
            try open("旧/f.md", "vermilion", nil, minutes: 4.5),
        ]
        #expect(groups(reviews, now: day) == [
            ["选数据库", "Claude Code · zhupi · 9:05", "a.md", "c.md"],
            ["报告", "AGY · 9:06 送审", "b.md"],
            ["选数据库", "Claude Code · zhupi · 9:08", "d.md"],
            ["旧", "终端 · 9:09 送审", "e.md"],
            ["旧", "终端 · 9:09 送审（2）", "f.md"],
        ])
        #expect(groups([reviews[1]], now: day.addingTimeInterval(86400)) == [["报告", "AGY · 12月28日 9:06 送审", "b.md"]])
    }

    /// 标题只写进会话文件夹，中途变了会更新。
    @Test func stored() throws {
        let path = try box.write("a.md", "文\n")
        let session = try box.store.open(paths: [path], client: "claude-code", origin: Origin(conversationId: old, title: "一"))
        #expect(try box.store.session(id: session.id).request.origin?.title == "一")
        try box.store.update(Origin(conversationId: old, title: "二"), for: session)
        #expect(try box.store.session(id: session.id).request.origin?.title == "二")
        #expect(try MarkdownFile.load(path).text == "文\n")
        // 不知道来历的再次送审，不抹掉已有的。
        #expect(try box.store.open(paths: [path], client: "vermilion").request.origin?.title == "二")
    }
}
