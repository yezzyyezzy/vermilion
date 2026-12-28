import Foundation

/// 左侧列出的全部审阅。每次审阅只建一个 OpenReview，切走再切回，看过哪些、改过哪些都还在。
public final class ReviewQueue {
    /// 整次通过以后还在左侧留多久，方便找回来看。记录本身保留 30 天。
    static let keepsPassed: TimeInterval = 24 * 3600

    private let store: SessionStore
    private var reviews: [String: OpenReview] = [:]
    /// 结论写下就不再变，每次只读一遍。值为 nil 表示不是「通过」。
    private var approvedAt: [String: Date?] = [:]

    public init(store: SessionStore) { self.store = store }

    public func review(_ session: Session) -> OpenReview {
        if let known = reviews[session.id] { return known }
        let review = OpenReview(unopened: session, store: store)
        reviews[session.id] = review
        return review
    }

    /// 待审的、对方正在改的、刚通过不久的，加上现在开着的这次，按会话分好组。
    public func groups(current: OpenReview?, now: Date = Date()) -> [QueueGroup] {
        let sessions = store.all()
        let active = refresh(current: current, among: sessions, now: now)
        let passed = recentlyPassed(sessions, except: Set(active.map(\.session.id)), now: now)
        for (session, _) in passed { _ = review(session) }
        let files = Dictionary(uniqueKeysWithValues: passed.map { ($0.session.id, $0.files) })
        return Conversation.group(active + passed.map { review($0.session) }, now: now).map { conversation in
            QueueGroup(id: conversation.id, title: conversation.title, detail: conversation.detail,
                       entries: conversation.reviews.flatMap {
                           // 待命的和已结束的一样收起来，正开着的除外。
                           QueueEntry.list($0, recentlyPassed: files[$0.session.id], isHistory: $0.isStandby && $0 !== current)
                       })
        }
    }

    /// 没开着的顺便看一眼有没有变化，开着的由窗口自己更新。
    func refresh(current: OpenReview?, among known: [Session]? = nil, now: Date = Date()) -> [OpenReview] {
        let sessions = known ?? store.all()
        var listed = (sessions.filter { !store.isFinished($0) } + store.revising(now: now, among: sessions))
            .map { $0.id == current?.session.id ? current! : review($0) }
        if let current, !listed.contains(where: { $0 === current }) { listed.append(current) }
        for review in listed where review !== current {
            review.refreshRequest()
            review.checkChanges(now: now)
        }
        let ended = listed.filter { review in
            guard review.isStandby, let index = sessions.firstIndex(where: { $0.id == review.session.id }) else { return false }
            let isReplaced = sessions[(index + 1)...].contains { !Set($0.request.paths).isDisjoint(with: review.session.request.paths) }
            return review.endStandby(isReplaced: isReplaced, now: now) && review !== current
        }
        listed.removeAll { review in ended.contains { $0 === review } }
        return listed
    }

    /// 不久前整次通过的。其中又送来审过的文件不列，免得同一份出现两次。
    private func recentlyPassed(_ sessions: [Session], except active: Set<String>, now: Date) -> [(session: Session, files: [Int])] {
        var found: [(session: Session, files: [Int])] = []
        for (index, session) in sessions.enumerated() where !active.contains(session.id) && store.isFinished(session) {
            if approvedAt[session.id] == nil {
                guard let result = store.result(session) else { continue }
                approvedAt.updateValue(result.outcome == .approved ? result.completedAt : nil, forKey: session.id)
            }
            guard let at = approvedAt[session.id].flatMap({ $0 }), now.timeIntervalSince(at) < ReviewQueue.keepsPassed else { continue }
            // 时间只记到秒，同一秒建的分不出先后，所以接着这一轮的另外认。
            let later = sessions.enumerated().filter { $0.offset > index || $0.element.request.previousSessionId == session.id }
            let again = Set(later.flatMap(\.element.request.paths))
            let files = session.request.paths.indices.filter { !again.contains(session.request.paths[$0]) }
            if !files.isEmpty { found.append((session, files)) }
        }
        // 太久的和被取代的不再留着。
        let kept = active.union(found.map(\.session.id))
        reviews = reviews.filter { kept.contains($0.key) }
        return found
    }
}
