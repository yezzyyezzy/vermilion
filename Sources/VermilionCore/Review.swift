import Foundation

/// 一份文件的批注。批注以这里为准，网页只负责显示和上报位置。每次改动都立即存草稿。
public final class Review {
    public let session: Session
    public let store: SessionStore
    /// 是会话里的第几份文件，从 0 开始。
    public let file: Int
    public private(set) var draft: Draft
    public private(set) var rendered: RenderedText?

    public init(session: Session, store: SessionStore, file: Int = 0) {
        self.session = session
        self.store = store
        self.file = file
        draft = store.draft(session, file: file) ?? Draft(contentHash: session.request.files[file].contentHash)
        if let composing = draft.composing { restore(composing) }
    }

    /// 按正文顺序排，找不到位置的排在最后。
    public var items: [DraftItem] {
        draft.items.sorted {
            ($0.annotation.orphaned ? 1 : 0, $0.start, $0.end, number($0)) <
                ($1.annotation.orphaned ? 1 : 0, $1.start, $1.end, number($1))
        }
    }

    // MARK: 正文

    /// 网页排好版后调用。内容和上次一样就沿用原位置，变了就逐条重新定位。
    /// positions 是用户在应用里改正文时，网页跟踪到的新位置，比重新找更准。
    public func show(_ text: RenderedText, contentHash: String, positions: [String: [Int]] = [:]) throws {
        let sameContent = contentHash == draft.contentHash
        rendered = text
        for index in draft.items.indices {
            let item = draft.items[index]
            if let p = positions[item.annotation.id] {
                if let range = text.trimmed(p[0], p[1]), text.anchor(&draft.items[index].annotation, at: range) {
                    draft.items[index].start = range.lowerBound
                    draft.items[index].end = range.upperBound
                } else {
                    draft.items[index].annotation.orphaned = true
                }
                continue
            }
            if sameContent, !item.annotation.orphaned, item.end > item.start,
               text.slice(item.start, item.end) == item.annotation.quote { continue }
            if let range = text.locate(item.annotation), text.anchor(&draft.items[index].annotation, at: range) {
                draft.items[index].start = range.lowerBound
                draft.items[index].end = range.upperBound
            } else {
                draft.items[index].annotation.orphaned = true
            }
        }
        draft.contentHash = contentHash
        try save()
    }

    public func markEdited() { draft.userEditedFile = true }

    /// 写不进原文件的正文另存到会话文件夹，一个字都不丢。返回保存的位置。
    public func keepUnsaved(_ markdown: String, now: Date = Date()) throws -> String {
        let type = (session.request.files[file].path as NSString).pathExtension
        let url = session.directory.appendingPathComponent("unsaved-\(Int(now.timeIntervalSince1970)).\(type.isEmpty ? "txt" : type)")
        try JSONFile.writeData(Data(markdown.utf8), to: url)
        return url.path
    }

    // MARK: 批注

    @discardableResult
    public func add(start: Int, end: Int, kind: AnnotationKind, text: String, isDraft: Bool) throws -> String {
        let item = try makeItem(id: newID(), start: start, end: end, kind: kind, text: text, isDraft: isDraft)
        draft.nextNumber += 1
        draft.items.append(item)
        draft.composing = nil
        try save()
        return item.annotation.id
    }

    public func update(id: String, kind: AnnotationKind, text: String, isDraft: Bool) throws {
        guard let index = draft.items.firstIndex(where: { $0.annotation.id == id }) else {
            throw VermilionError.annotationNotFound(id)
        }
        draft.composing = nil
        try Review.fill(&draft.items[index].annotation, kind: kind, text: text)
        draft.items[index].isDraft = isDraft
        try save()
    }

    public func remove(id: String) throws {
        draft.items.removeAll { $0.annotation.id == id }
        try save()
    }

    /// 边打字边存。文字清空就等于没在写。
    public func compose(id: String?, start: Int, end: Int, kind: AnnotationKind, text: String) throws {
        if Review.isBlank(text) {
            draft.composing = nil
        } else if let id {
            guard var item = draft.items.first(where: { $0.annotation.id == id }) else {
                throw VermilionError.annotationNotFound(id)
            }
            try Review.fill(&item.annotation, kind: kind, text: text)
            draft.composing = Composing(id: id, item: item)
        } else {
            draft.composing = Composing(id: nil, item: try makeItem(id: "", start: start, end: end, kind: kind,
                                                                   text: text, isDraft: true))
        }
        try save()
    }

    public func setOverallComment(_ text: String) throws {
        guard draft.overallComment != text else { return }
        draft.overallComment = text
        try save()
    }

    // MARK: 结论

    public func result(includeDrafts: Bool) -> FileResult {
        FileResult(path: session.request.files[file].path, userEditedFile: draft.userEditedFile ?? false,
                   annotations: items.filter { includeDrafts || !$0.isDraft }.map(\.annotation))
    }

    // MARK: 内部

    private func save() throws { try store.save(draft, for: session, file: file) }

    /// 每份文件用自己的字母：第一份 a1、a2，第二份 b1、b2。这样编号在整次审阅里不重复，回应能对上号。
    private func newID() -> String { "\(Character(UnicodeScalar(UInt8(97 + file))))\(draft.nextNumber)" }

    private func number(_ item: DraftItem) -> Int { Int(item.annotation.id.dropFirst()) ?? 0 }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func fill(_ annotation: inout Annotation, kind: AnnotationKind, text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard kind == .delete || !trimmed.isEmpty else { throw VermilionError.emptyAnnotation }
        annotation.kind = kind
        annotation.body = kind == .replace ? "" : trimmed
        annotation.replacement = kind == .replace ? trimmed : nil
    }

    private func makeItem(id: String, start: Int, end: Int, kind: AnnotationKind, text: String,
                          isDraft: Bool) throws -> DraftItem {
        var annotation = Annotation(id: id, kind: kind, quote: "", prefix: "", suffix: "", startLine: 1, endLine: 1,
                                    sourceExcerpt: "", body: "", replacement: nil, orphaned: false)
        try Review.fill(&annotation, kind: kind, text: text)
        guard let rendered, let range = rendered.trimmed(start, end), rendered.anchor(&annotation, at: range) else {
            throw VermilionError.invalidRange
        }
        return DraftItem(annotation: annotation, isDraft: isDraft, start: range.lowerBound, end: range.upperBound, createdAt: Date())
    }

    /// 上次退出时正在写的那条：新批注变成草稿，改到一半的旧批注保留新文字。
    private func restore(_ composing: Composing) {
        draft.composing = nil
        if let id = composing.id {
            if let index = draft.items.firstIndex(where: { $0.annotation.id == id }) {
                draft.items[index].annotation.kind = composing.item.annotation.kind
                draft.items[index].annotation.body = composing.item.annotation.body
                draft.items[index].annotation.replacement = composing.item.annotation.replacement
            }
        } else {
            var item = composing.item
            item.annotation.id = newID()
            draft.nextNumber += 1
            draft.items.append(item)
        }
        try? save()
    }
}
