import Foundation

/// 读到内存里的 Markdown。换行统一成 \n，去掉开头的 BOM；哈希按磁盘上的原始字节算。
public struct MarkdownFile: Equatable, Sendable {
    public static let maxBytes = 20 * 1024 * 1024

    public let path: String
    public let text: String
    public let contentHash: String

    public init(text: String, contentHash: String, path: String) {
        self.path = path
        self.text = text
        self.contentHash = contentHash
    }

    public static func load(_ path: String) throws -> MarkdownFile {
        let data = try rawData(path)
        guard var text = String(data: data, encoding: .utf8) else { throw VermilionError.notUTF8(path) }
        if text.unicodeScalars.first == "\u{FEFF}" { text.unicodeScalars.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return MarkdownFile(text: text, contentHash: "sha256:" + SHA256.hexDigest([UInt8](data)), path: path)
    }

    /// 磁盘上还是不是这一份。读不到时当作是，留给存盘那一步报错。
    static func isCurrent(_ file: MarkdownFile) -> Bool {
        (try? load(file.path)).map { $0.contentHash == file.contentHash } ?? true
    }

    static func rawData(_ path: String) throws -> Data {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw VermilionError.fileNotFound(path)
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        guard !isDirectory.boolValue, attributes?[.type] as? FileAttributeType == .typeRegular else {
            throw VermilionError.notAFile(path)
        }
        if let size = (attributes?[.size] as? NSNumber)?.intValue, size > maxBytes {
            throw VermilionError.fileTooLarge(path)
        }
        do { return try Data(contentsOf: URL(fileURLWithPath: path)) } catch {
            throw VermilionError.system("读不了文件 \(path)：\(error.localizedDescription)")
        }
    }

    /// 把改过的文字写回去。磁盘上的内容和 expectedHash 对不上就不写，抛 changedOnDisk。
    /// 没动过的行保留原来的换行符和 BOM，文件权限也不变。
    public static func save(_ text: String, to path: String, expectedHash: String) throws -> MarkdownFile {
        let old = try rawData(path)
        guard "sha256:" + SHA256.hexDigest([UInt8](old)) == expectedHash else { throw VermilionError.changedOnDisk(path) }
        let data = Data(restoreLineEndings(text, original: old))
        let mode = (try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions]
        try JSONFile.writeData(data, to: URL(fileURLWithPath: path))
        if let mode { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path) }
        return MarkdownFile(text: text, contentHash: "sha256:" + SHA256.hexDigest([UInt8](data)), path: path)
    }

    static func restoreLineEndings(_ text: String, original: Data) -> [UInt8] {
        var bytes = [UInt8](original)
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let hasBOM = bytes.starts(with: bom)
        if hasBOM { bytes.removeFirst(3) }

        var old: [(line: ArraySlice<UInt8>, ending: ArraySlice<UInt8>)] = []
        var start = 0, i = 0
        while i < bytes.count {
            guard bytes[i] == 10 || bytes[i] == 13 else { i += 1; continue }
            let end = bytes[i] == 13 && i + 1 < bytes.count && bytes[i + 1] == 10 ? i + 2 : i + 1
            old.append((bytes[start..<i], bytes[i..<end]))
            start = end
            i = end
        }
        old.append((bytes[start...], []))

        let new = Array(text.utf8).split(separator: 10, omittingEmptySubsequences: false)
        var head = 0
        while head < min(old.count, new.count), old[head].line == new[head] { head += 1 }
        var tail = 0
        while tail < min(old.count, new.count) - head, old[old.count - 1 - tail].line == new[new.count - 1 - tail] { tail += 1 }
        let windows = old.filter { $0.ending.count == 2 }.count
        let usual: [UInt8] = windows * 2 > old.count - 1 && windows > 0 ? [13, 10] : [10]

        var out = hasBOM ? bom : []
        for (n, line) in new.enumerated() {
            out += line
            guard n < new.count - 1 else { break }
            let from = n < head ? n : n >= new.count - tail ? old.count - (new.count - n) : -1
            out += from >= 0 && !old[from].ending.isEmpty ? old[from].ending : usual[...]
        }
        return out
    }

    /// 便宜的变动信号，用来决定要不要重新读文件。
    public static func stamp(_ path: String) -> String? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let modified = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(modified)-\((a[.size] as? NSNumber)?.intValue ?? 0)-\((a[.systemFileNumber] as? NSNumber)?.intValue ?? 0)"
    }
}

/// 解析成真实绝对路径，跟随符号链接。文件必须存在。
public func resolveRealPath(_ path: String) throws -> String {
    guard let resolved = realpath(path, nil) else { throw VermilionError.fileNotFound(path) }
    defer { free(resolved) }
    return String(cString: resolved)
}

enum JSONFile {
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// 先写临时文件再改名，读的一方看到的总是完整文件。
    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try writeData(encoder().encode(value), to: url)
    }

    /// isStillValid 在换上去的前一刻才问，回答 false 就不换，返回 false。
    @discardableResult
    static func writeData(_ data: Data, to url: URL, mode: Int = 0o600, isStillValid: () -> Bool = { true }) throws -> Bool {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: mode]) else {
            throw VermilionError.system("写不了文件：\(url.path)")
        }
        guard isStillValid() else {
            unlink(temporary.path)
            return false
        }
        guard rename(temporary.path, url.path) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(temporary.path)
            throw VermilionError.system("写不了文件 \(url.path)：\(reason)")
        }
        return true
    }

    /// 不存在、不完整、字段不对都当作没有。
    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder().decode(type, from: data)
    }
}
