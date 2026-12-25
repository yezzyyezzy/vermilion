import Foundation
import Testing
@testable import VermilionCore

@Suite struct ReviewTests {
    let box: Sandbox
    init() throws { box = try Sandbox() }

    static let source = "# 报告\n\n第一段讲背景。\n\n成本会下降。细节见表。\n\n中间一段。\n\n成本会下降。另有说明。\n\n结尾 🎉 emoji，成本会下降。"

    func makeReview(_ source: String = Self.source) throws -> Review {
        let path = try box.write("a.md", source)
        let review = Review(session: try box.store.open(path: path, client: "a"), store: box.store)
        try review.show(render(source), contentHash: "1")
        return review
    }

    @discardableResult
    func add(_ review: Review, _ quote: String, occurrence: Int = 1, kind: AnnotationKind = .comment,
             text: String = "意见", isDraft: Bool = false) throws -> String {
        let p = position(quote, in: review.rendered!, occurrence: occurrence)
        return try review.add(start: p.start, end: p.end, kind: kind, text: text, isDraft: isDraft)
    }

    @Test func anchorsQuoteContextAndLines() throws {
        let review = try makeReview()
        try add(review, "成本会下降", occurrence: 2)
        let a = review.items[0].annotation
        #expect(a.startLine == 9 && a.endLine == 9)
        #expect(a.quote == "成本会下降")
        #expect(a.suffix.hasPrefix("。另有说明。\n结尾"))
        #expect(a.sourceExcerpt == "成本会下降。另有说明。")
    }

    @Test func selectionAcrossParagraphs() throws {
        let review = try makeReview()
        let from = position("细节", in: review.rendered!).start, to = position("中间一段", in: review.rendered!).end
        try review.add(start: from, end: to, kind: .comment, text: "x", isDraft: false)
        let a = review.items[0].annotation
        #expect(a.startLine == 5 && a.endLine == 7)
        #expect(a.sourceExcerpt == "成本会下降。细节见表。\n\n中间一段。")
    }

    @Test func trimsWhitespaceAndRejectsBadRanges() throws {
        let review = try makeReview()
        let p = position("报告", in: review.rendered!)
        try review.add(start: p.start, end: p.end + 1, kind: .comment, text: "x", isDraft: false)
        #expect(review.items[0].annotation.quote == "报告")
        for (s, e) in [(-1, 3), (3, 3), (5, 2), (0, 9999), (p.end, p.end + 1)] {
            #expect(throws: VermilionError.invalidRange) { try review.add(start: s, end: e, kind: .comment, text: "x", isDraft: false) }
        }
        #expect(throws: VermilionError.emptyAnnotation) { try add(review, "报告", text: "  \n") }
        #expect(throws: VermilionError.emptyAnnotation) { try add(review, "报告", kind: .replace, text: "") }
        #expect(review.items.count == 1)
    }

    @Test func emojiIsNeverCutInHalf() throws {
        let review = try makeReview()
        let p = position("🎉", in: review.rendered!)
        try review.add(start: p.start + 1, end: p.end, kind: .comment, text: "x", isDraft: false)
        #expect(review.items[0].annotation.quote == "🎉")
        let t = render(String(repeating: "🎉", count: 40) + "目标" + String(repeating: "🎉", count: 40))
        let q = position("目标", in: t)
        var a = review.items[0].annotation
        #expect(t.anchor(&a, at: (q.start + 1)..<q.end))
        #expect(!a.prefix.contains("\u{FFFD}") && !a.suffix.contains("\u{FFFD}"))
    }

    @Test func codeBlocksArePreciseToTheLine() throws {
        let source = "说明\n\n```python\na = 1\nb = 2\nc = 3\n```"
        let text = "说明\na = 1\nb = 2\nc = 3"
        let r = try #require(RenderedText(text: text, blocks: [
            TextBlock(start: 0, end: 2, startLine: 1, endLine: 1),
            TextBlock(start: 3, end: 20, startLine: 3, endLine: 7, codeLine: 4)], source: source))
        let b = position("b = 2", in: r), bc = position("2\nc", in: r)
        #expect(r.lines(for: b.start..<b.end) == 5...5)
        #expect(r.lines(for: bc.start..<bc.end) == 5...6)
        #expect(r.lines(for: 0..<b.end) == 1...5)
    }

    @Test func rejectsForgedBlocks() {
        for block in [TextBlock(start: 0, end: 99, startLine: 1, endLine: 1), TextBlock(start: 0, end: 1, startLine: 0, endLine: 1),
                      TextBlock(start: 0, end: 1, startLine: 1, endLine: 9), TextBlock(start: 1, end: 0, startLine: 1, endLine: 1)] {
            #expect(RenderedText(text: "abc", blocks: [block], source: "abc") == nil)
        }
    }

    // MARK: 重新定位

    @Test func followsTextWhenParagraphInserted() throws {
        let review = try makeReview()
        try add(review, "成本会下降", occurrence: 2)
        try review.show(render("新加的第一段，成本会下降。\n\n" + Self.source), contentHash: "2")
        let item = review.items[0]
        #expect(!item.annotation.orphaned)
        #expect(item.annotation.startLine == 11)
        #expect(review.rendered!.slice(item.start, item.end + 5) == "成本会下降。另有说明")
    }

    @Test func rewrittenOrDeletedTextIsOrphanedThenRecovers() throws {
        let review = try makeReview()
        try add(review, "成本会下降", occurrence: 2)
        try add(review, "中间一段。")
        let changed = Self.source.replacingOccurrences(of: "成本会下降。另有说明。", with: "费用减少。")
            .replacingOccurrences(of: "中间一段。\n\n", with: "")
        try review.show(render(changed), contentHash: "2")
        #expect(review.items.map(\.annotation.orphaned) == [true, true])
        #expect(review.items.count == 2)
        try review.show(render(Self.source), contentHash: "1")
        #expect(review.items.map(\.annotation.orphaned) == [false, false])
        #expect(review.items.map(\.annotation.startLine) == [7, 9])
    }

    @Test func shortWordWithoutContextIsNotGuessed() throws {
        let review = try makeReview("甲乙丙丁戊己庚辛，关键，壬癸子丑寅卯辰巳")
        try add(review, "关键")
        try review.show(render("完全不同的句子里也有关键两个字"), contentHash: "2")
        #expect(review.items[0].annotation.orphaned)
    }

    @Test func identicalRepeatsKeepTheirPosition() throws {
        let source = Array(repeating: "好", count: 100).joined(separator: "\n")
        let review = try makeReview(source)
        try add(review, "好", occurrence: 50)
        let reopened = Review(session: review.session, store: box.store)
        try reopened.show(render(source), contentHash: "1")
        #expect(reopened.items[0].annotation.startLine == 50)
    }

    // MARK: 草稿和结论

    @Test func survivesRestart() throws {
        let review = try makeReview()
        try add(review, "第一段讲背景", text: "完整")
        let p = position("中间一段", in: review.rendered!)
        try review.compose(id: nil, start: p.start, end: p.end, kind: .comment, text: "写到一半")
        try review.compose(id: "a1", start: 0, end: 0, kind: .comment, text: "改过的")
        #expect(Review(session: review.session, store: box.store).items.map(\.annotation.body) == ["改过的"])

        try review.compose(id: nil, start: p.start, end: p.end, kind: .comment, text: "写到一半")
        let reopened = Review(session: review.session, store: box.store)
        #expect(reopened.items.map(\.annotation.id) == ["a1", "a2"])
        #expect(reopened.items.map(\.isDraft) == [false, true])
        #expect(reopened.items[1].annotation.body == "写到一半")
    }

    @Test func numbersAreNotReused() throws {
        let review = try makeReview()
        try review.remove(id: try add(review, "第一段讲背景"))
        #expect(try add(review, "中间一段") == "a2")
    }

    @Test func finishWritesOrderedResult() throws {
        let review = try makeReview()
        try add(review, "成本会下降", occurrence: 2, text: "给出数字")
        try add(review, "第一段讲背景", kind: .replace, text: "先讲结论")
        try add(review, "细节见表", kind: .delete, text: "")
        try add(review, "报告", text: "草稿", isDraft: true)
        try review.setOverallComment(" 整体可以。\n")
        let open = OpenReview(session: review.session, store: box.store)
        try open.finish(.changesRequested, includeDrafts: false)

        let result = try #require(box.store.result(review.session))
        #expect(result.annotations.map(\.id) == ["a2", "a3", "a1"])
        let text = ResultText.format(result, resultPath: review.session.resultURL.path)
        #expect(text == """
        审阅结果：需要修改（3 条批注）
        会话：\(review.session.id)
        文件：\(review.session.request.paths[0])
        完整结果：\(review.session.resultURL.path)
        用户直接改过文件：否

        总体意见：整体可以。

        [a2] 第 3 行 · 替换
        原文：第一段讲背景
        替换为：先讲结论

        [a3] 第 5 行 · 删除
        原文：细节见表

        [a1] 第 9 行 · 意见
        原文：成本会下降
        批注：给出数字
        """)
        #expect(throws: VermilionError.alreadyFinished) { try open.finish(.approved) }
    }
}
