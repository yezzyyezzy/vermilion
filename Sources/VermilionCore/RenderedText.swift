import Foundation

/// 排版后的一个文字块，例如一段、一个标题、一个单元格、一个代码块。
public struct TextBlock: Codable, Equatable, Sendable {
    public var start: Int       // 在全文里的位置，UTF-16，含首不含尾
    public var end: Int
    public var startLine: Int   // 源码行号，从 1 开始，首尾都包含
    public var endLine: Int
    public var codeLine: Int?   // 代码块第一行内容的源码行号。有它就能精确到行

    public init(start: Int, end: Int, startLine: Int, endLine: Int, codeLine: Int? = nil) {
        self.start = start
        self.end = end
        self.startLine = startLine
        self.endLine = endLine
        self.codeLine = codeLine
    }
}

/// 网页排好版后报回来的文字，加上它对应的源码。所有定位都在这上面做。
public struct RenderedText: Sendable {
    public static let contextLength = 32

    public let text: String
    public let blocks: [TextBlock]
    let sourceLines: [Substring]
    private let units: [UInt16]

    public init?(text: String, blocks: [TextBlock], source: String) {
        self.text = text
        self.blocks = blocks
        units = Array(text.utf16)
        sourceLines = source.split(separator: "\n", omittingEmptySubsequences: false)
        var previousEnd = 0
        for b in blocks {
            guard b.start >= previousEnd, b.end >= b.start, b.end <= units.count,
                  b.startLine >= 1, b.endLine >= b.startLine, b.endLine <= sourceLines.count,
                  b.codeLine.map({ $0 >= b.startLine && $0 <= b.endLine + 1 }) ?? true else { return nil }
            previousEnd = b.end
        }
    }

    public var length: Int { units.count }

    func slice(_ start: Int, _ end: Int) -> String {
        var s = max(0, start), e = min(units.count, end)
        guard s < e else { return "" }
        // 不从表情符号的中间切开。
        if s > 0, UTF16.isTrailSurrogate(units[s]) { s += 1 }
        if e < units.count, UTF16.isTrailSurrogate(units[e]) { e -= 1 }
        return s < e ? String(decoding: units[s..<e], as: UTF16.self) : ""
    }

    /// 去掉两头的空白，选到空白或越界时返回 nil。
    func trimmed(_ start: Int, _ end: Int) -> Range<Int>? {
        guard start >= 0, end <= units.count, start < end else { return nil }
        var s = start, e = end
        func isSpace(_ u: UInt16) -> Bool { u == 32 || (9...13).contains(u) || u == 0xA0 || u == 0x3000 }
        while s < e, isSpace(units[s]) { s += 1 }
        while e > s, isSpace(units[e - 1]) { e -= 1 }
        if s < e, s > 0, UTF16.isTrailSurrogate(units[s]) { s -= 1 }
        if e < units.count, e > s, UTF16.isTrailSurrogate(units[e]) { e += 1 }
        return s < e ? s..<e : nil
    }

    func lines(for range: Range<Int>) -> ClosedRange<Int>? {
        // 按行看的文件每行一块，有几万块，所以先折半找到第一块。
        var from = 0, to = blocks.count
        while from < to {
            let middle = (from + to) / 2
            if blocks[middle].end <= range.lowerBound { from = middle + 1 } else { to = middle }
        }
        let touched = blocks[from...].prefix { $0.start < range.upperBound }.filter { $0.end > range.lowerBound }
        guard !touched.isEmpty else { return nil }
        var low = Int.max, high = 0
        for block in touched {
            var first = block.startLine, last = block.endLine
            if let codeLine = block.codeLine {
                let from = max(range.lowerBound, block.start), to = min(range.upperBound, block.end)
                first = min(codeLine + units[block.start..<from].filter { $0 == 10 }.count, block.endLine)
                last = min(first + units[from..<to].filter { $0 == 10 }.count, block.endLine)
            }
            low = min(low, first)
            high = max(high, last)
        }
        return low...high
    }

    func excerpt(_ lines: ClosedRange<Int>) -> String {
        sourceLines[(lines.lowerBound - 1)...(lines.upperBound - 1)].joined(separator: "\n")
    }

    /// 把位置信息填进批注：引文、前后文、行号、源码。
    func anchor(_ annotation: inout Annotation, at range: Range<Int>) -> Bool {
        guard let lines = lines(for: range) else { return false }
        annotation.quote = slice(range.lowerBound, range.upperBound)
        annotation.prefix = slice(range.lowerBound - RenderedText.contextLength, range.lowerBound)
        annotation.suffix = slice(range.upperBound, range.upperBound + RenderedText.contextLength)
        annotation.startLine = lines.lowerBound
        annotation.endLine = lines.upperBound
        annotation.sourceExcerpt = excerpt(lines)
        annotation.orphaned = false
        return true
    }

    // MARK: 重新定位

    /// 文件变了以后，给旧批注找新位置。找相同的文字，有多处时先比前后文，再比行号远近。
    /// 没把握就返回 nil，不猜。
    func locate(_ annotation: Annotation) -> Range<Int>? {
        let quote = Array(annotation.quote.utf16)
        guard !quote.isEmpty, quote.count <= units.count else { return nil }
        let prefix = Array(annotation.prefix.utf16), suffix = Array(annotation.suffix.utf16)

        var best: (range: Range<Int>, context: Int, distance: Int)?
        var matches = 0
        for start in occurrences(of: quote) {
            let range = start..<(start + quote.count)
            guard let lines = lines(for: range) else { continue }
            matches += 1
            var before = 0
            while before < prefix.count, start - before > 0,
                  units[start - before - 1] == prefix[prefix.count - before - 1] { before += 1 }
            var after = 0
            while after < suffix.count, range.upperBound + after < units.count,
                  units[range.upperBound + after] == suffix[after] { after += 1 }
            let candidate = (range, before + after, abs(lines.lowerBound - annotation.startLine))
            if let b = best, (b.context, -b.distance) >= (candidate.1, -candidate.2) { continue }
            best = candidate
        }
        guard let best else { return nil }

        // 够长又只出现一次，文字本身就是证据。否则前后文至少要对上四分之一。
        if matches == 1, quote.count >= 6 { return best.range }
        return best.context * 4 >= prefix.count + suffix.count ? best.range : nil
    }

    private func occurrences(of quote: [UInt16]) -> [Int] {
        var found: [Int] = []
        units.withUnsafeBufferPointer { text in
            quote.withUnsafeBufferPointer { q in
                var i = 0
                let last = text.count - q.count
                while i <= last {
                    if text[i] == q[0] {
                        var j = 1
                        while j < q.count, text[i + j] == q[j] { j += 1 }
                        if j == q.count { found.append(i) }
                    }
                    i += 1
                }
            }
        }
        return found
    }
}
