import Foundation

/// 内容相同就相等，不管空白怎么排。数字和文字保留原来的写法，所以 1.0 和 1 不相等。
public indirect enum JSONValue: Equatable, Sendable {
    case object([JSONMember])
    case array([JSONValue])
    case scalar(String)

    static func string(_ text: String) -> JSONValue { .scalar(JSONText.quote(text)) }

    subscript(key: String) -> JSONValue? {
        guard case .object(let members) = self else { return nil }
        return members.last { $0.key == key }?.value
    }

    /// 内容是文字时，去掉引号和转义。
    var text: String? {
        guard case .scalar(let raw) = self, raw.hasPrefix("\"") else { return nil }
        return JSONText.unquote(raw)
    }

    func setting(_ path: ArraySlice<String>, to value: JSONValue) -> JSONValue {
        guard let key = path.first else { return value }
        guard case .object(var members) = self else { return self }
        if let index = members.lastIndex(where: { $0.key == key }) {
            members[index].value = members[index].value.setting(path.dropFirst(), to: value)
        } else {
            members.append(JSONMember(key: key, value: JSONValue.object([]).setting(path.dropFirst(), to: value)))
        }
        return .object(members)
    }
}

public struct JSONMember: Equatable, Sendable {
    let key: String
    var value: JSONValue
}

/// 在 JSON 原文里增删一项，其余一个字节都不动。
/// 用户的配置里可能有各种写法，重新输出一遍会改掉缩进、数字和转义，所以直接改原文。
/// 只认标准 JSON。有注释、多余的逗号就报错，不去猜。
struct JSONText {
    struct Problem: Error, CustomStringConvertible {
        let line: Int
        var description: String { "第 \(line) 行看不懂，可能有注释或多余的逗号" }
    }

    private struct Node {
        enum Kind { case object([(key: String, start: Int, value: Node)]), array([Node]), scalar }
        let kind: Kind
        let start: Int, end: Int

        /// 每一项从哪开始、到哪结束。对象的项从键开始算。
        var items: [(start: Int, end: Int)] {
            switch kind {
            case .object(let members): return members.map { ($0.start, $0.value.end) }
            case .array(let values): return values.map { ($0.start, $0.end) }
            case .scalar: return []
            }
        }
    }

    private(set) var bytes: [UInt8]
    private var root: Node
    private(set) var value: JSONValue

    init(_ bytes: [UInt8]) throws {
        var parser = Parser(bytes: bytes)
        root = try parser.document()
        self.bytes = bytes
        value = Self.value(root, bytes)
    }

    // MARK: 修改

    /// 沿路没有的键一起补上。已经有的值换掉。
    mutating func set(_ path: [String], to new: JSONValue) throws {
        var node = root, depth = 0
        while depth < path.count, case .object(let members) = node.kind,
              let next = members.last(where: { $0.key == path[depth] }) {
            node = next.value
            depth += 1
        }
        if depth == path.count {
            try replace(node.start..<node.end, with: render(new, margin: margin(node.start), spread: isSpread(root)))
        } else {
            let rest = JSONValue.object([]).setting(path[(depth + 1)...], to: new)
            try insert(into: node, key: path[depth], path.count == depth + 1 ? new : rest)
        }
    }

    mutating func append(_ new: JSONValue, to path: [String]) throws {
        guard let node = find(path) else { return try set(path, to: .array([new])) }
        try insert(into: node, key: nil, new)
    }

    mutating func removeMember(_ key: String, from path: [String]) throws {
        guard let node = find(path), case .object(let members) = node.kind,
              let index = members.lastIndex(where: { $0.key == key }) else { return }
        try remove(index, from: node)
    }

    mutating func removeElements(_ unwanted: JSONValue, from path: [String]) throws {
        while let node = find(path), case .array(let values) = node.kind,
              let index = values.firstIndex(where: { Self.value($0, bytes) == unwanted }) {
            try remove(index, from: node)
        }
    }

    private func find(_ path: [String]) -> Node? {
        path.reduce(Optional(root)) { node, key in
            guard case .object(let members)? = node?.kind else { return nil }
            return members.last { $0.key == key }?.value
        }
    }

    private mutating func replace(_ range: Range<Int>, with text: String) throws {
        self = try JSONText(Array(bytes[..<range.lowerBound]) + Array(text.utf8) + Array(bytes[range.upperBound...]))
    }

    private mutating func insert(into node: Node, key: String?, _ new: JSONValue) throws {
        let items = node.items
        let name = key.map { Self.quote($0) + ": " } ?? ""
        // 照着旁边的样子写：原来一行写完的就接着写在一行里。
        let spread = items.first.map { bytes[node.start..<$0.start].contains(10) } ?? isSpread(root)
        guard spread else {
            let text = name + render(new, margin: "", spread: false)
            if let last = items.last { return try replace(last.end..<last.end, with: ", " + text) }
            return try replace(node.start + 1..<node.end - 1, with: text)
        }
        let outer = margin(node.start)
        let inner = items.first.map { margin($0.start) } ?? outer + unit
        let text = newline + inner + name + render(new, margin: inner, spread: true)
        if let last = items.last { return try replace(last.end..<last.end, with: "," + text) }
        try replace(node.start + 1..<node.end - 1, with: text + newline + outer)
    }

    private mutating func remove(_ index: Int, from node: Node) throws {
        let items = node.items
        if items.count == 1 { return try replace(node.start + 1..<node.end - 1, with: "") }
        if index == 0 { return try replace(items[0].start..<items[1].start, with: "") }
        try replace(items[index - 1].end..<items[index].end, with: "")
    }

    // MARK: 排版

    private var newline: String { bytes.contains(13) ? "\r\n" : "\n" }

    private var unit: String {
        let first = root.items.first.map { margin($0.start) } ?? ""
        return first.isEmpty ? "  " : first
    }

    /// 空文件按多行写。
    private func isSpread(_ node: Node) -> Bool {
        node.items.isEmpty || bytes[node.start..<node.end].contains(10)
    }

    /// 所在那一行开头的空白。
    private func margin(_ position: Int) -> String {
        let start = bytes[..<position].lastIndex(of: 10).map { $0 + 1 } ?? 0
        return String(decoding: bytes[start..<position].prefix { $0 == 32 || $0 == 9 }, as: UTF8.self)
    }

    private func render(_ value: JSONValue, margin: String, spread: Bool) -> String {
        let parts: [String], open: String, close: String
        let inner = margin + (spread ? unit : "")
        switch value {
        case .scalar(let raw): return raw
        case .object(let members):
            (open, close) = ("{", "}")
            parts = members.map { Self.quote($0.key) + ": " + render($0.value, margin: inner, spread: spread) }
        case .array(let values):
            (open, close) = ("[", "]")
            parts = values.map { render($0, margin: inner, spread: spread) }
        }
        if parts.isEmpty { return open + close }
        guard spread else { return open + parts.joined(separator: ", ") + close }
        return open + newline + inner + parts.joined(separator: "," + newline + inner) + newline + margin + close
    }

    static func quote(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    static func unquote(_ raw: String) -> String? {
        guard raw.contains("\\") else { return String(raw.dropFirst().dropLast()) }
        return try? JSONDecoder().decode(String.self, from: Data(raw.utf8))
    }

    private static func value(_ node: Node, _ bytes: [UInt8]) -> JSONValue {
        switch node.kind {
        case .object(let members): return .object(members.map { JSONMember(key: $0.key, value: value($0.value, bytes)) })
        case .array(let values): return .array(values.map { value($0, bytes) })
        case .scalar: return .scalar(String(decoding: bytes[node.start..<node.end], as: UTF8.self))
        }
    }

    // MARK: 解析

    private struct Parser {
        let bytes: [UInt8]
        var at = 0
        var depth = 0

        mutating func document() throws -> Node {
            skip()
            let node = try node()
            skip()
            guard at == bytes.count else { throw problem }
            return node
        }

        private var problem: Problem { Problem(line: 1 + bytes[..<min(at, bytes.count)].filter { $0 == 10 }.count) }
        private var next: UInt8? { at < bytes.count ? bytes[at] : nil }

        private mutating func skip() {
            while let byte = next, [32, 9, 10, 13].contains(byte) { at += 1 }
        }

        private mutating func take(_ character: Unicode.Scalar) -> Bool {
            guard next == UInt8(ascii: character) else { return false }
            at += 1
            return true
        }

        private mutating func node() throws -> Node {
            depth += 1
            defer { depth -= 1 }
            guard depth < 500 else { throw problem }
            let start = at
            switch next {
            case UInt8(ascii: "{"):
                var members: [(key: String, start: Int, value: Node)] = []
                try list(until: "}") { parser in
                    let begin = parser.at
                    try parser.string()
                    let raw = String(decoding: parser.bytes[begin..<parser.at], as: UTF8.self)
                    parser.skip()
                    guard parser.take(":") else { throw parser.problem }
                    parser.skip()
                    members.append((JSONText.unquote(raw) ?? raw, begin, try parser.node()))
                }
                return Node(kind: .object(members), start: start, end: at)
            case UInt8(ascii: "["):
                var values: [Node] = []
                try list(until: "]") { values.append(try $0.node()) }
                return Node(kind: .array(values), start: start, end: at)
            case UInt8(ascii: "\""): try string()
            default: try word()
            }
            return Node(kind: .scalar, start: start, end: at)
        }

        private mutating func list(until close: Unicode.Scalar, _ item: (inout Parser) throws -> Void) throws {
            at += 1
            skip()
            if take(close) { return }
            while true {
                try item(&self)
                skip()
                if take(close) { return }
                guard take(",") else { throw problem }
                skip()
            }
        }

        private mutating func string() throws {
            guard take("\"") else { throw problem }
            while let byte = next, byte >= 32 {
                at += 1
                if byte == UInt8(ascii: "\"") { return }
                if byte == UInt8(ascii: "\\") { at += 1 }
            }
            throw problem
        }

        private mutating func word() throws {
            let start = at
            while let byte = next, ![32, 9, 10, 13].contains(byte), !",:[]{}\"/".utf8.contains(byte) { at += 1 }
            let word = String(decoding: bytes[start..<at], as: UTF8.self)
            let number = #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#
            guard ["true", "false", "null"].contains(word) || word.range(of: number, options: .regularExpression) != nil else {
                at = start
                throw problem
            }
        }
    }
}
