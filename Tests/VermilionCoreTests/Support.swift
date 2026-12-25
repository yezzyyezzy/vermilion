import Foundation
@testable import VermilionCore

final class Sandbox {
    let root: URL
    let store: SessionStore

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("vermilion-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try resolveRealPath(base.path))
        store = SessionStore(root: root.appendingPathComponent("home/sessions"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func write(_ name: String, _ text: String) throws -> String {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url.path
    }
}

/// 一行一段的简化排版：每个非空行是一块。真正的排版由网页测试覆盖。
func render(_ source: String) -> RenderedText {
    var text = "", blocks: [TextBlock] = []
    for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where !line.isEmpty {
        if !text.isEmpty { text += "\n" }
        let start = text.utf16.count
        text += line
        blocks.append(TextBlock(start: start, end: text.utf16.count, startLine: index + 1, endLine: index + 1))
    }
    return RenderedText(text: text, blocks: blocks, source: source)!
}

func position(_ quote: String, in text: RenderedText, occurrence: Int = 1) -> (start: Int, end: Int) {
    var from = text.text.startIndex, range = text.text.range(of: quote)!
    for _ in 0..<occurrence {
        range = text.text.range(of: quote, range: from..<text.text.endIndex)!
        from = range.upperBound
    }
    return (range.lowerBound.utf16Offset(in: text.text), range.upperBound.utf16Offset(in: text.text))
}

// 多数测试只有一份文件。
extension SessionStore {
    func open(path: String, client: String, note: String? = nil, now: Date = Date()) throws -> Session {
        try open(paths: [path], client: client, note: note, now: now)
    }
}

extension ReviewResult {
    init(_ session: Session, _ outcome: Outcome, _ annotations: [Annotation] = [], at date: Date = Date()) {
        self.init(sessionId: session.id, outcome: outcome, overallComment: "",
                  files: [FileResult(path: session.request.paths[0], userEditedFile: false, annotations: annotations)], completedAt: date)
    }
}
