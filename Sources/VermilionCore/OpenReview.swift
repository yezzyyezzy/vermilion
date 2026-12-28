import Foundation

/// 窗口里打开的一次审阅：几份文件、看到第几份、走到哪一步。不碰界面，所以在 Linux 上也能测。
public final class OpenReview {
    public enum Phase: Equatable, Sendable { case reviewing, revising, approved, dismissed }

    public private(set) var session: Session
    public private(set) var documents: [DocumentController] = []
    public private(set) var index = 0
    public private(set) var phase = Phase.reviewing
    /// 看过的文件。完成前提醒还有哪几份没打开过。
    public private(set) var viewed: Set<Int> = []
    /// 完成之后改过的文件，显示在左侧。
    public private(set) var changed: Set<Int> = []
    public private(set) var isUnlocked = false

    private let store: SessionStore
    private var finishedAt: Date?
    private var lastChange: (at: Date, file: Int)?

    /// path 是想先看的文件，没有就看第一份。
    public convenience init(session: Session, store: SessionStore, showing path: String? = nil) {
        self.init(unopened: session, store: store)
        select(path.flatMap { session.request.paths.firstIndex(of: $0) } ?? 0)
    }

    /// 只列在左侧、用户还没点开，不算看过。
    init(unopened session: Session, store: SessionStore) {
        self.session = session
        self.store = store
        if let result = store.result(session) {
            phase = OpenReview.phase(after: result.outcome)
            finishedAt = result.completedAt
        }
        addDocuments()
        showReplies()
    }

    public var current: DocumentController { documents[index] }
    public var items: [DraftItem] { documents.flatMap { $0.review?.items ?? [] } }
    public var overallComment: String { documents[0].review?.draft.overallComment ?? "" }
    public var unviewed: [String] { documents.indices.filter { !viewed.contains($0) }.map { documents[$0].path } }

    public func select(_ file: Int) {
        guard documents.indices.contains(file) else { return }
        index = file
        viewed.insert(file)
    }

    public func setOverallComment(_ text: String) throws { try documents[0].review?.setOverallComment(text) }

    /// 重复请求可能改了备注、加了文件，或者补了回应。返回 true 表示有变化。
    @discardableResult
    public func refreshRequest() -> Bool {
        guard let latest = try? store.session(id: session.id), latest != session else { return false }
        session = latest
        addDocuments()
        showReplies()
        return true
    }

    /// 看一眼每份文件有没有被对方改过。重新排版由 current.load() 负责。
    public func checkChanges(now: Date = Date()) {
        for (file, document) in documents.enumerated() where document.contentChanged() && phase != .reviewing {
            changed.insert(file)
            lastChange = (now, file)
        }
    }

    // MARK: 结论

    @discardableResult
    public func finish(_ outcome: Outcome, includeDrafts: Bool = true, now: Date = Date()) throws -> ReviewResult {
        let result = ReviewResult(
            sessionId: session.id, outcome: outcome,
            overallComment: overallComment.trimmingCharacters(in: .whitespacesAndNewlines),
            files: documents.compactMap { $0.review?.result(includeDrafts: includeDrafts) }, completedAt: now)
        // 先存好用户看到的内容，再写结论：结论一出现，对方就可能开始改文件。
        for (file, document) in documents.enumerated() {
            if let text = try? MarkdownFile.load(document.path).text { try store.saveReviewed(text, for: session, file: file) }
        }
        try store.save(result, for: session)
        phase = OpenReview.phase(after: outcome)
        finishedAt = now
        documents.indices.forEach(prepare)
        showReplies()
        return result
    }

    /// 对方改完或停下以后，用户想自己动手。对方再改同一处时，存盘前的哈希核对会拦住，不会互相覆盖。
    public func unlock() {
        guard phase != .reviewing else { return }
        isUnlocked = true
        documents.forEach { $0.mode = .edit }
    }

    // MARK: 状态

    /// 左侧文件名下面的小字。只说这份文件自己的情况，和有没有选中它无关；对方在做什么由 status() 说。
    public func fileStatus(_ file: Int) -> String {
        let count = documents[file].review?.items.count ?? 0
        switch phase {
        case .reviewing: return count > 0 ? "\(count) 条批注" : viewed.contains(file) ? "没有批注" : "还没看"
        case .revising: return changed.contains(file) ? "已改动" : count > 0 ? "\(count) 条批注，还没改" : "没有批注"
        case .approved: return "已通过"
        case .dismissed: return "已放弃"
        }
    }

    public func status(now: Date = Date()) -> String {
        let name = displayName(client: session.request.client)
        let waiter = store.waiter(session)
        switch phase {
        case .reviewing:
            guard waiter?.isConnected(now: now) == true else { return "\(name) 已断开，批注会保留" }
            return "\(name) 在等你" + (session.request.note.map { " · \($0)" } ?? "")
        case .approved: return "已通过"
        case .dismissed: return "已放弃这次审阅"
        case .revising: break
        }

        let since = now.timeIntervalSince(finishedAt ?? now)
        let recent = lastChange.map { change -> String in
            let file = documents.count > 1 ? " \((documents[change.file].path as NSString).lastPathComponent)" : ""
            return OpenReview.ago(now.timeIntervalSince(change.at)) + "改过\(file)"
        }
        if waiter?.isServing(now: now) != true {
            // 结果刚写好，对方半秒内才会来取。
            if waiter?.isConnected(now: now) == true, since < Waiter.staleAfter { return "批注已送回\(name)" }
            if isTerminal(client: session.request.client) {
                return recent.map { "批注已送回终端 · \($0)" } ?? "批注已送回终端，文件一有改动就会显示在这里"
            }
            if waiter?.serving == nil { return "\(name) 已断开，批注已保存，它回来后可以取回" }
            return "\(name) 已退出" + (recent.map { " · \($0)" } ?? "，文件还没有改动")
        }
        let quiet = now.timeIntervalSince(lastChange?.at ?? finishedAt ?? now)
        if quiet >= 180 {
            return "\(name) 有 \(Int(quiet / 60)) 分钟没改动了，可能已经改完，或在终端等你"
        }
        return recent.map { "\(name) 正在修改 · \($0)" } ?? "批注已送回，\(name) 正在处理"
    }

    private static func ago(_ seconds: TimeInterval) -> String {
        seconds < 60 ? "刚刚" : seconds < 3600 ? "\(Int(seconds / 60)) 分钟前" : "\(Int(seconds / 3600)) 小时前"
    }

    // MARK: 内部

    private static func phase(after outcome: Outcome) -> Phase {
        switch outcome {
        case .changesRequested: return .revising
        case .approved: return .approved
        case .dismissed: return .dismissed
        }
    }

    private func addDocuments() {
        for file in documents.count..<session.request.files.count {
            documents.append(DocumentController(path: session.request.files[file].path,
                                                review: Review(session: session, store: store, file: file)))
            prepare(file)
        }
    }

    /// 审的时候显示上一轮的批注和回应。这一轮送回以后，只留这一轮的。
    private func showReplies() {
        let notes = phase == .reviewing ? store.earlierNotes(for: session) : []
        for (file, document) in documents.enumerated() {
            document.earlier = notes.indices.contains(file) ? notes[file] : []
        }
    }

    private func prepare(_ file: Int) {
        let document = documents[file]
        if phase == .reviewing {
            document.baseline = store.previousText(path: document.path, before: session)
        } else {
            document.mode = isUnlocked ? .edit : .watch
            document.baseline = store.reviewed(session, file: file)
            _ = document.contentChanged()   // 记下现在的内容，之后的改动才算
            if let baseline = document.baseline, let text = try? MarkdownFile.load(document.path).text, text != baseline {
                changed.insert(file)
            }
        }
    }
}
