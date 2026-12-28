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

    /// 实时送出的批注和回应。
    public let live: LiveReview
    public var isLive: Bool { session.request.live }

    private let store: SessionStore
    private var finishedAt: Date?
    private var lastChange: (at: Date, file: Int)?

    /// path 是想先看的文件，没有就看第一份。
    public init(session: Session, store: SessionStore, showing path: String? = nil) {
        self.session = session
        self.store = store
        live = LiveReview(session: session, store: store)
        if let result = store.result(session) {
            phase = OpenReview.phase(after: result.outcome)
            finishedAt = result.completedAt
        }
        addDocuments()
        showReplies()
        select(path.flatMap { session.request.paths.firstIndex(of: $0) } ?? 0)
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

    /// 看一眼没在显示的文件；正在显示的那份由 current.load() 负责。
    public func checkOthers(now: Date = Date()) {
        for (file, document) in documents.enumerated() where file != index {
            if document.contentChanged() { noteChange(file, now: now) }
        }
    }

    public func noteChange(_ file: Int, now: Date = Date()) {
        guard phase != .reviewing else { return }
        changed.insert(file)
        lastChange = (now, file)
    }

    // MARK: 实时

    /// 写完一条就送，还是攒着等用户点「送出」。
    public var sendsImmediately = true

    /// 处理当前文件的网页消息。实时审阅走这里，批注和正文的变化才会送给对方。
    public func handle(_ message: WebMessage) throws -> WebCall? {
        guard isLive, phase == .reviewing else { return try current.handle(message) }
        switch message {
        case .remove(let id) where live.isSent(id):
            guard try live.withdraw(id) else { throw VermilionError.system("对方已经收到这条批注，收不回来了，可以接着往下说") }
        case .save(_, let id?, _, _, _, _, _) where live.isSent(id):
            throw VermilionError.system("这条批注已经送出，要补充就接着往下说")
        default: break
        }
        let call = try current.handle(message)
        if case .edited = message { try live.noteUserEdit() }
        try live.moved(current.review?.items.map(\.annotation) ?? [])
        if sendsImmediately, case .save(_, _, _, _, _, _, false) = message { try sendHeld() }
        return call
    }

    /// 写好、还没送出的批注。
    public var held: [DraftItem] { items.filter { !$0.isDraft && !live.isSent($0.annotation.id) } }

    /// 把写好的都送出去。「写完就送」每存一条就调用，「攒着一起送」由用户点。
    public func sendHeld(overall: String = "", now: Date = Date()) throws {
        guard isLive, phase == .reviewing else { return }
        let ready = documents.enumerated().flatMap { file, document in
            (document.review?.items ?? []).filter { !$0.isDraft }.map { (file: file, annotation: $0.annotation) }
        }
        try live.send(ready, overall: overall, now: now)
    }

    public func followUp(_ id: String, _ text: String, now: Date = Date()) throws {
        guard isLive, phase == .reviewing else { return }
        try live.followUp(id, text, now: now)
    }

    /// 返回 true 表示有新的回应或状态变了。
    @discardableResult
    public func refreshReplies() -> Bool { isLive && live.refresh() }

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

    public func status(now: Date = Date()) -> String {
        let name = displayName(client: session.request.client)
        let waiter = store.waiter(session)
        switch phase {
        case .reviewing:
            if isLive, waiter?.isServing(now: now) == true { return liveStatus(name, waiter, now) }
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

    /// 对方取走了批注，还没有回来等下一条。
    private func liveStatus(_ name: String, _ waiter: Waiter?, _ now: Date) -> String {
        let working = live.states.filter { $0 == .working }.count
        guard working > 0 else {
            // 回应和接着等是同一次调用，所以都回应了却没在等，就是停下了。
            return "\(name) 没有在等了，去终端对它说一声「继续」，批注会保留"
        }
        let since = live.lastDelivery.map { now.timeIntervalSince($0) } ?? 0
        if since >= 180 { return "\(name) 处理了 \(Int(since / 60)) 分钟还没回应，可能在终端等你" }
        return "\(name) 正在处理 \(working) 条批注"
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
