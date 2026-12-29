import Foundation

// 实时批注：用户写完一条就送出，对方处理完马上回应，直到用户给出结论。
// 应用只写 comments.json，vermilion 只写 replies.json，所以任何一方崩溃都不丢批注。

/// 用户说的一句话。同一条批注可以来回说几次，annotationId 相同。
public struct CommentMessage: Codable, Equatable, Sendable {
    /// 对整次审阅说的话，不属于哪一段。
    public static let wholeReview = "all"

    public var seq: Int
    public var annotationId: String
    public var file: Int
    public var text: String
    /// 位置跟着正文更新。对整次审阅说的话没有它。
    public var annotation: Annotation?
    public var isFollowUp: Bool
    public var sentAt: Date
}

/// comments.json，只由应用写。
public struct CommentLog: Codable, Equatable, Sendable {
    public var schemaVersion = currentSchemaVersion
    public var messages: [CommentMessage] = []
    /// 用户自己存了几次正文，用来提醒对方重新读文件。
    public var userEdits = 0
    /// 已经通过的文件，是会话里的第几份。
    public var approvedFiles: [Int] = []
    /// 最后一次通过的时间，用来判断待命了多久。
    public var approvedAt: Date?
    public init() {}
}

/// replies.json，只由 vermilion 写。
public struct ReplyLog: Codable, Equatable, Sendable {
    public struct Answer: Codable, Equatable, Sendable {
        /// 回应的是这条批注到第几句为止。
        public var seq: Int
        public var reply: Reply
        public var at: Date
    }

    public var schemaVersion = currentSchemaVersion
    /// 每一句送出过几次，键是 seq。
    public var deliveries: [String: Int] = [:]
    public var answers: [Answer] = []
    public var deliveredAt: Date?
    public var seenEdits = 0
    /// 交给后台分身、还没回应的批注，键是批注编号。以前的记录里没有这一项。
    public var handoffs: [String: Handoff]?
    public init() {}

    public struct Handoff: Codable, Equatable, Sendable {
        /// 登记它的 vermilion 服务。服务没了，分身也就没了。
        public var pid: Int32
        public var at: Date
    }

    /// 分身还在做的。服务退出了，或者一小时都没有回应，就当它没了，批注会再送一次。
    public func handoff(_ id: String, now: Date = Date()) -> Handoff? {
        guard let found = handoffs?[id], now.timeIntervalSince(found.at) < 3600,
              kill(found.pid, 0) == 0 || errno == EPERM else { return nil }
        return found
    }

    public func deliveryCount(_ message: CommentMessage) -> Int { deliveries[String(message.seq)] ?? 0 }
    public func isAnswered(_ message: CommentMessage) -> Bool {
        answers.contains { $0.reply.annotationId == message.annotationId && $0.seq >= message.seq }
    }
}

/// 一条批注走到哪了，显示在卡片上。
public enum ThreadState: Equatable, Sendable {
    case held                    // 还没送出
    case queued                  // 送出了，对方在忙，还没取走
    case working                 // 对方取走了，或者交给了后台分身，正在处理
    case taken                   // 对方取走以后断开了，不知道还在不在做
    case answered(ReplyStatus)
    case unanswered              // 送过两次都没有回应
}

/// 一条批注下面的来回对话。
public struct CommentThread: Equatable, Sendable {
    public enum Entry: Equatable, Sendable { case mine(CommentMessage), theirs(ReplyLog.Answer) }
    public var id: String
    public var entries: [Entry]
    public var state: ThreadState
}

extension SessionStore {
    /// 没有回应的批注最多送两次。再送下去，对方也只会再漏一次。
    static let maxDeliveries = 2

    public func comments(_ session: Session) -> CommentLog { JSONFile.read(CommentLog.self, from: session.commentsURL) ?? CommentLog() }
    public func replies(_ session: Session) -> ReplyLog { JSONFile.read(ReplyLog.self, from: session.repliesURL) ?? ReplyLog() }

    /// 应用写。
    public func save(_ log: CommentLog, for session: Session) throws { try JSONFile.write(log, to: session.commentsURL) }

    public func unanswered(_ session: Session) -> [CommentMessage] {
        let replies = replies(session)
        return comments(session).messages.filter { !replies.isAnswered($0) }
    }

    /// 还没回应的，分成要对方自己做的，和分身正在做的。
    func leftover(_ session: Session, now: Date = Date()) -> (todo: [CommentMessage], background: [String]) {
        let replies = replies(session), all = unanswered(session)
        return (all.filter { replies.handoff($0.annotationId, now: now) == nil },
                Set(all.map(\.annotationId)).filter { replies.handoff($0, now: now) != nil }.sorted())
    }

    /// 全部文件都通过了，用户还没点「结束审阅」。对方照样在等，随时能补意见。
    public func isStandby(_ session: Session) -> Bool {
        guard session.request.live, !isFinished(session) else { return false }
        return Set(comments(session).approvedFiles).isSuperset(of: session.request.files.indices)
    }

    /// 另一个进程正在等这次审阅。
    func isHeldByOther(_ session: Session, now: Date = Date()) -> Bool {
        waiter(session).map { $0.pid != getpid() && $0.isConnected(now: now) } ?? false
    }

    /// 取走该处理的批注，并记下送出过。includesStale：对方重新开始时，把以前漏掉的也送一遍。
    func take(_ session: Session, includesStale: Bool, now: Date = Date()) throws -> LiveBatch? {
        let log = comments(session)
        guard !log.messages.isEmpty else { return nil }
        return try locked {
            var replies = replies(session)
            // 分身在做的那条，用户又补的话也先留着：现在送出去，分身的回应会被当成连这句也答了。
            let messages = log.messages.filter {
                !replies.isAnswered($0) && replies.handoff($0.annotationId, now: now) == nil && (includesStale || replies.deliveryCount($0) < SessionStore.maxDeliveries)
            }
            guard !messages.isEmpty else { return nil }
            let again = Set(messages.filter { replies.deliveryCount($0) > 0 }.map(\.seq))
            for message in messages {
                replies.deliveries[String(message.seq), default: 0] += 1
                replies.handoffs?[message.annotationId] = nil
            }
            let edited = log.userEdits != replies.seenEdits
            replies.seenEdits = log.userEdits
            replies.deliveredAt = now
            try JSONFile.write(replies, to: session.repliesURL)
            return LiveBatch(messages: messages, again: again, userEdited: edited, approvedFiles: log.approvedFiles)
        }
    }

    /// 编号有一个不对就一条都不记，让对方改正后整个重来。background 是交给后台分身的批注编号。
    func record(_ new: [Reply], background: [String] = [], for session: Session, now: Date = Date()) throws {
        guard !new.isEmpty || !background.isEmpty else { return }
        let messages = comments(session).messages
        try locked {
            var log = replies(session)
            for reply in new {
                let delivered = messages.filter { $0.annotationId == reply.annotationId && log.deliveryCount($0) > 0 }
                guard let last = delivered.map(\.seq).max() else { throw VermilionError.annotationNotFound(reply.annotationId) }
                // 调用断开后对方会原样再来一次，不重复显示。
                if let previous = log.answers.last(where: { $0.reply.annotationId == reply.annotationId }),
                   previous.seq == last, previous.reply == reply { continue }
                log.answers.append(.init(seq: last, reply: reply, at: now))
                log.handoffs?[reply.annotationId] = nil
            }
            for id in background {
                let delivered = messages.filter { $0.annotationId == id && log.deliveryCount($0) > 0 }
                guard let last = delivered.max(by: { $0.seq < $1.seq }) else { throw VermilionError.annotationNotFound(id) }
                // 分身手快，已经回应了；或者上次就登记过。
                if log.isAnswered(last) || log.handoff(id, now: now) != nil { continue }
                log.handoffs = log.handoffs ?? [:]
                log.handoffs?[id] = .init(pid: getpid(), at: now)
            }
            try JSONFile.write(log, to: session.repliesURL)
        }
    }
}

struct LiveBatch: Equatable {
    var messages: [CommentMessage]
    var again: Set<Int>
    var userEdited: Bool
    var approvedFiles: [Int] = []
}

/// 等下一条批注，或者等到结论。
public enum LiveWait {
    enum End: Equatable { case comments(LiveBatch), finished(ReviewResult), cancelled, superseded }

    static func run(_ session: Session, store: SessionStore, includesStale: Bool = false, pollInterval: TimeInterval = 0.5,
                    heartbeatInterval: TimeInterval = 5, isCancelled: () -> Bool, isSuperseded: () -> Bool) throws -> End {
        var lastBeat = Date.distantPast
        while true {
            // 已经有新的等待接手时，心跳归它写。它可能在另一个进程里：后台命令，或者另开的会话。
            if isSuperseded() || lastBeat != .distantPast && store.isHeldByOther(session) { return .superseded }
            if isCancelled() {
                try? store.heartbeat(session, waiting: false)
                return .cancelled
            }
            // 先看结论：结论出来以后，剩下的批注和它一起送。
            if let result = store.result(session) {
                // Vermilion 自己收尾的不叫醒对方：没有要它做的事，叫醒一次就要重读整段对话，白费额度。
                if result.isQuiet == true {
                    usleep(UInt32(max(pollInterval, 0.5) * 1_000_000))
                    continue
                }
                try? store.heartbeat(session, waiting: false, serving: true)
                return .finished(result)
            }
            if let batch = try store.take(session, includesStale: includesStale) {
                try? store.heartbeat(session, waiting: false, serving: true)
                return .comments(batch)
            }
            let now = Date()
            if abs(now.timeIntervalSince(lastBeat)) >= heartbeatInterval {
                try store.heartbeat(session, waiting: true, now: now)
                lastBeat = now
            }
            usleep(UInt32(pollInterval * 1_000_000))
        }
    }
}

/// 应用这一边：送出批注，读回应。
public final class LiveReview {
    private let session: Session
    private let store: SessionStore
    public private(set) var log: CommentLog
    public private(set) var replies: ReplyLog
    private var waiter: Waiter?
    private var now = Date()
    private struct Snapshot: Equatable { var state: ThreadState, isLocked: Bool }
    private var shown: [Snapshot] = []
    private var answered = 0

    init(session: Session, store: SessionStore) {
        self.session = session
        self.store = store
        log = store.comments(session)
        replies = store.replies(session)
        refresh()
    }

    /// 返回 true 表示对方有新动静。
    @discardableResult
    func refresh(now: Date = Date()) -> Bool {
        replies = store.replies(session)
        waiter = store.waiter(session)
        self.now = now
        let latest = Set(log.messages.map(\.annotationId)).sorted().map { Snapshot(state: thread($0).state, isLocked: isLocked($0)) }
        defer { (shown, answered) = (latest, replies.answers.count) }
        return latest != shown || replies.answers.count != answered
    }

    /// 对方正在处理时，那一段先锁住，免得两边改到一处。太久没有回应就放开。
    func isLocked(_ id: String) -> Bool {
        guard id != CommentMessage.wholeReview, thread(id).state == .working,
              let since = replies.handoff(id, now: now)?.at ?? replies.deliveredAt else { return false }
        return now.timeIntervalSince(since) < 180
    }

    func isSent(_ id: String) -> Bool { log.messages.contains { $0.annotationId == id } }

    /// 几条一起写进去，对方就会一起收到。
    func send(_ items: [(file: Int, annotation: Annotation)], overall: String = "", now: Date = Date()) throws {
        var next = log
        for item in items where !isSent(item.annotation.id) {
            next.append(item.annotation.id, file: item.file, text: item.annotation.replacement ?? item.annotation.body,
                        annotation: item.annotation, isFollowUp: false, now: now)
        }
        let overall = overall.trimmingCharacters(in: .whitespacesAndNewlines)
        if !overall.isEmpty {
            next.append(CommentMessage.wholeReview, file: 0, text: overall, annotation: nil,
                        isFollowUp: isSent(CommentMessage.wholeReview), now: now)
        }
        try save(next)
    }

    func followUp(_ id: String, _ text: String, now: Date = Date()) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw VermilionError.emptyAnnotation }
        guard let first = log.messages.last(where: { $0.annotationId == id }) else { throw VermilionError.annotationNotFound(id) }
        var next = log
        next.append(id, file: first.file, text: text, annotation: first.annotation, isFollowUp: true, now: now)
        try save(next)
    }

    func canWithdraw(_ id: String) -> Bool {
        isSent(id) && !log.messages.contains { $0.annotationId == id && replies.deliveryCount($0) > 0 }
    }

    /// 只有对方还没取走的能收回。
    func withdraw(_ id: String) throws -> Bool {
        replies = store.replies(session)
        guard canWithdraw(id) else { return false }
        var next = log
        next.messages.removeAll { $0.annotationId == id }
        try save(next)
        return true
    }

    func setApproved(_ file: Int, _ approved: Bool, now: Date = Date()) throws {
        var next = log
        next.approvedFiles.removeAll { $0 == file }
        if approved {
            next.approvedFiles.append(file)
            next.approvedAt = now
        }
        try save(next)
    }

    func noteUserEdit() throws {
        var next = log
        next.userEdits += 1
        try save(next)
    }

    /// 正文变了，还没处理完的批注要带上新的行号。
    func moved(_ annotations: [Annotation]) throws {
        var next = log
        for index in next.messages.indices where !replies.isAnswered(next.messages[index]) {
            guard let now = annotations.first(where: { $0.id == next.messages[index].annotationId }) else { continue }
            next.messages[index].annotation = now
        }
        try save(next)
    }

    public func thread(_ id: String) -> CommentThread {
        let mine = log.messages.filter { $0.annotationId == id }
        let theirs = replies.answers.filter { $0.reply.annotationId == id }
        let entries = mine.flatMap { message in
            [.mine(message)] + theirs.filter { $0.seq == message.seq }.map { CommentThread.Entry.theirs($0) }
        }
        return CommentThread(id: id, entries: entries, state: state(mine.last, theirs.last))
    }

    var lastDelivery: Date? { replies.deliveredAt }
    /// 两边最后一次有动静。
    var lastActivity: Date? { ([log.approvedAt, log.messages.last?.sentAt, replies.answers.last?.at] as [Date?]).compactMap { $0 }.max() }
    var states: [ThreadState] { Set(log.messages.map(\.annotationId)).map { thread($0).state } }

    private func state(_ last: CommentMessage?, _ answer: ReplyLog.Answer?) -> ThreadState {
        guard let last else { return .held }
        if replies.isAnswered(last), let answer { return .answered(answer.reply.status) }
        if replies.handoff(last.annotationId, now: now) != nil { return .working }
        let count = replies.deliveryCount(last)
        // 送了两次，对方又回来等下一条，说明这条漏掉了。
        if count >= SessionStore.maxDeliveries, waiter?.isConnected(now: now) == true { return .unanswered }
        guard count > 0 else { return .queued }
        if waiter?.isServing(now: now) == true { return .working }
        // 漏掉的马上会再送一次；断开的，回来时再送。
        return waiter?.isConnected(now: now) == true ? .queued : .taken
    }

    private func save(_ next: CommentLog) throws {
        guard next != log else { return }
        try store.save(next, for: session)
        log = next
    }
}

private extension CommentLog {
    mutating func append(_ id: String, file: Int, text: String, annotation: Annotation?, isFollowUp: Bool, now: Date) {
        messages.append(CommentMessage(seq: (messages.map(\.seq).max() ?? 0) + 1, annotationId: id, file: file, text: text,
                                       annotation: annotation, isFollowUp: isFollowUp, sentAt: now))
    }
}
