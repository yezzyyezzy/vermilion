import Foundation
import Testing
@testable import VermilionCore

@Suite struct SessionTests {
    let box: Sandbox
    init() throws { box = try Sandbox() }

    func finish(_ session: Session, at date: Date = Date()) throws {
        try box.store.save(ReviewResult(session, .approved, at: date), for: session)
    }

    @Test func sha256() {
        #expect(SHA256.hexDigest(Array("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(SHA256.hexDigest([]) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(SHA256.hexDigest(Array(repeating: 97, count: 119)).count == 64)
    }

    @Test func createsPrivateFolderWithSnapshot() throws {
        let path = try box.write("a.md", "\u{FEFF}# 标题\r\n正文\r\n")
        let s = try box.store.open(path: path, client: "claude-code", note: "看第三节")
        #expect(try Data(contentsOf: s.snapshotURL()) == Data(contentsOf: URL(fileURLWithPath: path)))
        let mode = try FileManager.default.attributesOfItem(atPath: s.directory.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o700)
        #expect(try box.store.session(id: s.id).request.note == "看第三节")
        #expect(try MarkdownFile.load(path).text == "# 标题\n正文\n")
        let json = try String(contentsOf: s.requestURL, encoding: .utf8)
        #expect(json.contains("\"previousSessionId\" : null"))
    }

    @Test func reusesUnfinishedSession() throws {
        let path = try box.write("a.md", "x")
        let first = try box.store.open(path: path, client: "a", note: "旧")
        let again = try box.store.open(path: path, client: "b", note: "新")
        #expect(first.id == again.id)
        #expect(again.request.note == "新")
        try finish(first)
        #expect(try box.store.open(path: path, client: "a").id != first.id)
    }

    @Test func symlinkIsTheSameFile() throws {
        let path = try box.write("a.md", "x")
        let link = box.root.appendingPathComponent("b.md").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
        #expect(try box.store.open(path: path, client: "a").id == box.store.open(path: link, client: "a").id)
    }

    @Test func concurrentRequestsShareOneSession() async throws {
        let path = try box.write("a.md", "x"), store = box.store
        let ids = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<20 { group.addTask { try store.open(path: path, client: "a").id } }
            return try await group.reduce(into: Set<String>()) { $0.insert($1) }
        }
        #expect(ids.count == 1)
        #expect(store.all().count == 1)
    }

    @Test func halfWrittenFilesAreIgnored() throws {
        let s = try box.store.open(path: try box.write("a.md", "x"), client: "a")
        try Data("{\"schemaVersion\":1,".utf8).write(to: s.resultURL)
        #expect(box.store.result(s) == nil)
        try Data("{".utf8).write(to: s.requestURL)
        #expect(box.store.all().isEmpty)
    }

    @Test func rejectsBadFiles() throws {
        #expect(throws: VermilionError.self) { try box.store.open(path: box.root.path, client: "a") }
        #expect(throws: VermilionError.self) { try box.store.open(path: box.root.path + "/none.md", client: "a") }
        let bad = box.root.appendingPathComponent("bad.md")
        try Data([0xFF, 0xFE, 0x00]).write(to: bad)
        #expect(throws: VermilionError.notUTF8(bad.path)) { try box.store.open(path: bad.path, client: "a") }
    }

    @Test func cleanupKeepsUnfinishedSessions() throws {
        let old = Date(timeIntervalSinceNow: -40 * 86400)
        let done = try box.store.open(path: try box.write("a.md", "x"), client: "a", now: old)
        try finish(done, at: old)
        let unfinished = try box.store.open(path: try box.write("b.md", "x"), client: "a", now: old)
        let recent = try box.store.open(path: try box.write("c.md", "x"), client: "a", now: old)
        try finish(recent)
        box.store.removeExpired(now: Date())
        #expect(Set(box.store.all().map(\.id)) == [unfinished.id, recent.id])
    }

    @Test func waiting() throws {
        let s = try box.store.open(path: try box.write("a.md", "x"), client: "a")
        #expect(try ReviewWait.run(s, store: box.store, timeout: 0.05, pollInterval: 0.01, isCancelled: { false }) == .timedOut)
        #expect(box.store.waiter(s)?.waiting == false)
        #expect(try ReviewWait.run(s, store: box.store, pollInterval: 0.01, isCancelled: { true }) == .cancelled)
        try finish(s)
        guard case .finished(let r) = try ReviewWait.run(s, store: box.store, isCancelled: { false }) else {
            Issue.record("没有拿到结果"); return
        }
        #expect(r.outcome == .approved)
        #expect(throws: VermilionError.alreadyFinished) { try finish(s) }
    }

    @Test func heartbeatGoesStale() {
        let w = Waiter(pid: 1, waiting: true, heartbeatAt: Date(timeIntervalSince1970: 100))
        #expect(w.isConnected(now: Date(timeIntervalSince1970: 119)))
        #expect(!w.isConnected(now: Date(timeIntervalSince1970: 121)))
    }

    @Test func repliesAcceptBothSpellings() throws {
        let json = #"[{"annotation_id":"a1","status":"done","message":"改了"},{"annotationId":"a2","status":"declined","message":"不改"}]"#
        #expect(try JSONDecoder().decode([Reply].self, from: Data(json.utf8)).map(\.annotationId) == ["a1", "a2"])
    }
}

@Suite struct SecurityTests {
    @Test func sessionLinks() {
        let id = "6F1C2C0E-6C0B-4C0E-9B57-0B7B3F0C7A11"
        #expect(SessionLink.sessionID(from: SessionLink.url(sessionID: id)) == id)
        #expect(SessionLink.sessionID(from: URL(string: "vermilion://session/\(id.lowercased())")!) == id)
        for bad in ["vermilion://session/../../etc", "vermilion://session/\(id)/x", "vermilion://session/\(id)?path=/etc/passwd",
                    "vermilion://open/\(id)", "vermilion:///etc/passwd", "https://session/\(id)", "vermilion://session/"] {
            #expect(SessionLink.sessionID(from: URL(string: bad)!) == nil, "\(bad)")
        }
    }

    @Test func forgedSessionID() throws {
        let box = try Sandbox()
        #expect(throws: VermilionError.invalidSessionID("../x")) { try box.store.session(id: "../x") }
        #expect(throws: VermilionError.self) { try box.store.session(id: UUID().uuidString) }
    }

    @Test func externalLinks() {
        #expect(ContentPolicy.externalLink("https://example.com/a?b=1") != nil)
        for bad in ["javascript:alert(1)", "file:///etc/passwd", "vermilion://session/x", "https:", "//example.com", "a.md"] {
            #expect(ContentPolicy.externalLink(bad) == nil, "\(bad)")
        }
    }

    @Test func localImages() throws {
        let box = try Sandbox()
        let doc = try box.write("docs/a.md", "x")
        try box.write("docs/img/图 1.png", "p")
        try box.write("secret.png", "p")
        try box.write("docs/notes.txt", "p")
        try box.write("docs-other/x.png", "p")
        let link = box.root.appendingPathComponent("docs/link.png").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: box.root.path + "/secret.png")
        #expect(ContentPolicy.localImage("img/图 1.png", documentPath: doc)?.mimeType == "image/png")
        #expect(ContentPolicy.localImage(box.root.path + "/docs/img/图 1.png", documentPath: doc) != nil)
        for bad in ["../secret.png", "link.png", "notes.txt", "../docs-other/x.png", "none.png", "", "/etc/passwd"] {
            #expect(ContentPolicy.localImage(bad, documentPath: doc) == nil, "\(bad)")
        }
    }

    @Test func webMessages() {
        #expect(WebMessage.decode(#"{"type":"ready"}"#) == .ready)
        #expect(WebMessage.decode(#"{"type":"save","generation":1,"start":0,"end":2,"kind":"comment","text":"好","isDraft":false}"#)
            == .save(generation: 1, id: nil, start: 0, end: 2, kind: .comment, text: "好", isDraft: false))
        for bad in [#"{"type":"run"}"#, #"{"type":"save","start":0}"#, "[]", "x",
                    #"{"type":"save","generation":1,"start":"0","end":2,"kind":"comment","text":"","isDraft":false}"#,
                    #"{"type":"compose","generation":1,"start":0,"end":2,"kind":"evil","text":""}"#] {
            #expect(WebMessage.decode(bad) == nil, "\(bad)")
        }
    }

    @Test func adoptsSessionsFromTheOldName() throws {
        let box = try Sandbox(), now = Date()
        let oldRoot = box.root.appendingPathComponent("Zhupi/sessions"), old = SessionStore(root: oldRoot)
        let idle = try old.open(path: try box.write("a.md", "甲"), client: "zhupi")
        let busy = try old.open(path: try box.write("b.md", "乙"), client: "claude-code")
        try old.heartbeat(busy, waiting: true, now: now)

        box.store.adopt(from: oldRoot, now: now)
        #expect(box.store.all().map(\.id) == [idle.id])
        #expect(old.all().map(\.id) == [busy.id])

        box.store.adopt(from: oldRoot, now: now.addingTimeInterval(60))
        #expect(Set(box.store.all().map(\.id)) == [idle.id, busy.id])
        #expect(!FileManager.default.fileExists(atPath: oldRoot.deletingLastPathComponent().path))
        box.store.adopt(from: oldRoot, now: now)
    }
}
