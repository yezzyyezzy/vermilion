import Foundation

/// 左侧列出的全部审阅。每次审阅只建一个 OpenReview，切走再切回，看过哪些、改过哪些都还在。
public final class ReviewQueue {
    private let store: SessionStore
    private var reviews: [String: OpenReview] = [:]

    public init(store: SessionStore) { self.store = store }

    public func review(_ session: Session) -> OpenReview {
        if let known = reviews[session.id] { return known }
        let review = OpenReview(unopened: session, store: store)
        reviews[session.id] = review
        return review
    }

    /// 待审的、对方正在改的，加上现在开着的这次。没开着的顺便看一眼有没有变化，开着的由窗口自己更新。
    public func refresh(current: OpenReview?, now: Date = Date()) -> [OpenReview] {
        var listed = (store.pending() + store.revising(now: now)).map { $0.id == current?.session.id ? current! : review($0) }
        if let current, !listed.contains(where: { $0 === current }) { listed.append(current) }
        for review in listed where review !== current {
            review.refreshRequest()
            review.checkChanges(now: now)
        }
        reviews = Dictionary(uniqueKeysWithValues: listed.map { ($0.session.id, $0) })
        return listed
    }
}
