import Foundation

/// 要在网页里执行的 `vermilion.<function>(argument)`。
public struct WebCall: Equatable, Sendable {
    public let function: String
    public let argument: String
}

/// review 可以批注和改字；watch 看着对方改，正文锁住；edit 只能改字；read 什么都不能动。
public enum DocumentMode: String, Codable, Sendable { case review, watch, edit, read }

/// 一份打开的文件：读文件、和网页对话、把批注交给 Review。不碰任何界面，所以在 Linux 上也能测。
public final class DocumentController {
    public let path: String
    /// nil 表示从「打开…」进来的，只阅读。
    public let review: Review?
    public internal(set) var mode: DocumentMode
    /// 上一轮用户看过的内容。有它就标出之后改了哪里。
    public internal(set) var baseline: String?
    /// 上一轮的批注和对方的回应，显示在这一轮的批注旁边。
    public internal(set) var earlier: [EarlierNote] = []
    public private(set) var headings: [Heading] = []
    /// 网页已经排好版，可以批注了。
    public var isRendered: Bool { renderedGeneration != nil }

    private static let generationLock = NSLock()
    private static var lastGeneration = 0

    private static func nextGeneration() -> Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        lastGeneration += 1
        return lastGeneration
    }
    /// 实时批注的对话。nil 表示这次审阅不是实时的。
    var live: LiveReview?
    /// 已经通过，整次审阅还没结束。正文锁住，但还能批注，批了就撤回通过。
    var isApproved = false
    private var loaded: (file: MarkdownFile, generation: Int)?
    /// 重新加载之前的几份。用户还在打字时网页会晚一点换上新内容，那时送来的改动以它们为底来合并。
    private var superseded: [(file: MarkdownFile, generation: Int)] = []
    private var renderedGeneration: Int?
    private var stamp: String?
    private var version = 0
    private var peekStamp: String?
    private var peekHash: String?

    public init(path: String, review: Review?) {
        self.path = path
        self.review = review
        mode = review == nil ? .read : .review
    }

    /// 对方有没有改过这份文件，在不在显示都一样查。只看一眼内容，不排版。用户在应用里改的不算。
    func contentChanged() -> Bool {
        let now = MarkdownFile.stamp(path)
        guard now != nil, now != peekStamp else { return false }
        peekStamp = now
        guard let hash = try? MarkdownFile.load(path).contentHash, hash != peekHash else { return false }
        defer { peekHash = hash }
        return peekHash != nil
    }

    /// 读文件并让网页排版。内容没变时返回 nil；force 用于网页重新启动之后。
    public func load(force: Bool = false) throws -> WebCall? {
        let now = MarkdownFile.stamp(path)
        if !force, loaded != nil, now != nil, now == stamp { return nil }
        let file = try MarkdownFile.load(path)
        stamp = now
        if !force, loaded?.file.contentHash == file.contentHash { return nil }
        return try show(file)
    }

    private func show(_ file: MarkdownFile) throws -> WebCall {
        let generation = DocumentController.nextGeneration()
        if let loaded { superseded.append(loaded) }
        loaded = (file, generation)

        struct Payload: Encodable { let docId: String, generation: Int, mode: DocumentMode, markdown: String, baseline: String?, isLive: Bool, isApproved: Bool }
        return try call("load", Payload(docId: path, generation: generation, mode: mode,
                                        markdown: file.text, baseline: baseline == file.text ? nil : baseline,
                                        isLive: live != nil, isApproved: isApproved))
    }

    /// 处理网页消息。返回值不是 nil 时，要交给网页执行。
    public func handle(_ message: WebMessage) throws -> WebCall? {
        switch message {
        case .rendered(let generation, let text, let blocks, let headings):
            guard let loaded, generation == loaded.generation else { return nil }
            guard let rendered = RenderedText(text: text, blocks: blocks, source: loaded.file.text) else {
                throw VermilionError.system("排版结果和文件对不上，暂时不能批注")
            }
            self.headings = headings
            renderedGeneration = generation
            superseded = superseded.suffix(1)
            version = 0
            try review?.show(rendered, contentHash: loaded.file.contentHash)
        case .edited(let generation, let version, let markdown, let text, let blocks, let headings, let positions):
            guard let review, mode == .review || mode == .edit, let file = loaded?.file else { return nil }
            do {
                // 这一份还没排好版，送来的不会是它的内容。
                guard generation != loaded?.generation || generation == renderedGeneration else {
                    throw VermilionError.system("这份文件没有排好版，刚才的改动没有写进去")
                }
                if generation != loaded?.generation || !MarkdownFile.isCurrent(file) {
                    // 对方同时改了这份文件。两边改的地方不挨着就都留下，网页按合并后的内容重新排版。
                    let merged = try merge(markdown, generation: generation)
                    review.markEdited()
                    return try show(merged)
                }
                let saved = try MarkdownFile.save(markdown, to: path, expectedHash: file.contentHash)
                loaded = (saved, generation)
                try keepOwnEdit(from: file.text, to: markdown)
                stamp = MarkdownFile.stamp(path)
                (peekStamp, peekHash) = (stamp, saved.contentHash)
                review.markEdited()
            } catch {
                let kept = try review.keepUnsaved(markdown)
                throw VermilionError.system("\(error)。你刚改的内容另存在 \(kept)")
            }
            guard let rendered = RenderedText(text: text, blocks: blocks, source: markdown) else {
                throw VermilionError.system("排版结果和文件对不上，暂时不能批注")
            }
            self.headings = headings
            self.version = version
            try review.show(rendered, contentHash: loaded!.file.contentHash, positions: positions)
        case .save(let generation, let id, let start, let end, let kind, let text, let isDraft):
            guard let review, mode == .review, generation == renderedGeneration else { return nil }
            if let id {
                try review.update(id: id, kind: kind, text: text, isDraft: isDraft)
            } else {
                try review.add(start: start, end: end, kind: kind, text: text, isDraft: isDraft)
            }
        case .compose(let generation, let id, let start, let end, let kind, let text):
            guard let review, mode == .review, generation == renderedGeneration else { return nil }
            try review.compose(id: id, start: start, end: end, kind: kind, text: text)
            return nil
        case .remove(let id):
            guard mode == .review else { return nil }
            try review?.remove(id: id)
        case .ready, .openLink, .loadImage, .reply, .unsaid:
            return nil
        }
        return try items()
    }

    /// 绿线只标对方的改动，所以用户自己改的也写进用来比较的那份。
    private func keepOwnEdit(from old: String, to new: String) throws {
        guard live != nil, let review, let before = baseline, let after = Merge.lines(base: old, mine: new, theirs: before),
              after != before else { return }
        baseline = after
        try review.store.saveReviewed(after, for: review.session, file: review.file)
    }

    private func merge(_ mine: String, generation: Int) throws -> MarkdownFile {
        let at = superseded.firstIndex { $0.generation == generation }
        let base = at.map { superseded[$0].file } ?? (loaded?.generation == generation ? loaded?.file : nil)
        let theirs = try MarkdownFile.load(path)
        guard let base, let text = Merge.lines(base: base.text, mine: mine, theirs: theirs.text) else {
            throw VermilionError.changedOnDisk(path)
        }
        let saved = text == theirs.text ? theirs : try MarkdownFile.save(text, to: path, expectedHash: theirs.contentHash)
        stamp = MarkdownFile.stamp(path)
        try keepOwnEdit(from: base.text, to: mine)
        // 网页换上新内容之前，用户接着打的字是在 mine 上打的。
        let latest = MarkdownFile(text: mine, contentHash: base.contentHash, path: path)
        if let at { superseded[at].file = latest } else { loaded?.file = latest }
        return saved
    }

    /// 把批注和回应交给网页显示。还没排好版时返回 nil。
    public func items() throws -> WebCall? {
        struct Item: Encodable {
            let id: String, kind: AnnotationKind, text: String, quote: String, prefix: String
            let start: Int, end: Int, isDraft: Bool, orphaned: Bool
            let createdAt: Double?   // 毫秒
            let thread: Talk?
        }
        struct Answer: Encodable { let status: ReplyStatus, message: String }
        /// start 等于 end 表示原文已经改掉，网页自己去找原来那一段在哪。
        struct Earlier: Encodable {
            let id: String, kind: AnnotationKind, text: String, quote: String, prefix: String
            let start: Int, end: Int, isElsewhere: Bool, replies: [Answer]
        }
        struct Payload: Encodable { let version: Int, items: [Item], earlier: [Earlier], client: String, overall: Talk?, isApproved: Bool }
        guard let review, let rendered = review.rendered, isRendered else { return nil }
        return try call("setItems", Payload(version: version, items: review.items.map {
            Item(id: $0.annotation.id, kind: $0.annotation.kind, text: $0.annotation.replacement ?? $0.annotation.body,
                 quote: $0.annotation.quote, prefix: $0.annotation.prefix, start: $0.start, end: $0.end, isDraft: $0.isDraft,
                 orphaned: $0.annotation.orphaned,
                 createdAt: $0.createdAt.map { ($0.timeIntervalSince1970 * 1000).rounded() },
                 thread: talk($0.annotation.id))
        }, earlier: earlier.map { note in
            let range = note.isElsewhere ? nil : note.annotation.flatMap(rendered.locate)
            return Earlier(id: "earlier-\(note.id)", kind: note.annotation?.kind ?? .comment,
                           text: note.annotation.map { $0.replacement ?? $0.body } ?? "",
                           quote: note.annotation?.quote ?? "", prefix: note.annotation?.prefix ?? "",
                           start: range?.lowerBound ?? 0, end: range?.upperBound ?? 0, isElsewhere: note.isElsewhere,
                           replies: note.replies.map { Answer(status: $0.status, message: $0.message) })
        }, client: displayName(client: review.session.request.client),
           overall: review.file == 0 ? talk(CommentMessage.wholeReview).flatMap { $0.said.isEmpty ? nil : $0 } : nil, isApproved: isApproved))
    }

    /// 一条批注的对话，按网页要的样子。
    private struct Talk: Encodable {
        struct Line: Encodable { let mine: Bool, text: String, status: ReplyStatus?, at: Double }
        let state: String, isLocked: Bool, canWithdraw: Bool, said: [Line]
    }

    private func talk(_ id: String) -> Talk? {
        guard let live else { return nil }
        let thread = live.thread(id), state: String
        switch thread.state {
        case .held: state = "held"
        case .queued: state = "queued"
        case .working: state = "working"
        case .taken: state = "taken"
        case .answered: state = "answered"
        case .unanswered: state = "unanswered"
        }
        return Talk(state: state, isLocked: live.isLocked(id), canWithdraw: live.canWithdraw(id), said: thread.entries.map {
            switch $0 {
            case .mine(let m): return .init(mine: true, text: m.text, status: nil, at: (m.sentAt.timeIntervalSince1970 * 1000).rounded())
            case .theirs(let a): return .init(mine: false, text: a.reply.message, status: a.reply.status, at: (a.at.timeIntervalSince1970 * 1000).rounded())
            }
        })
    }

    private func call<T: Encodable>(_ function: String, _ value: T) throws -> WebCall {
        WebCall(function: function, argument: String(decoding: try JSONEncoder().encode(value), as: UTF8.self))
    }
}
