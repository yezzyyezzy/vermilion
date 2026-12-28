import Foundation

public let currentSchemaVersion = 3

public enum VermilionError: Error, Equatable, CustomStringConvertible {
    case fileNotFound(String)
    case notAFile(String)
    case notUTF8(String)
    case fileTooLarge(String)
    case invalidSessionID(String)
    case sessionNotFound(String)
    case alreadyFinished
    case annotationNotFound(String)
    case invalidRange
    case emptyAnnotation
    case changedOnDisk(String)
    case system(String)

    public var description: String {
        switch self {
        case .fileNotFound(let path): return "找不到文件：\(path)"
        case .notAFile(let path): return "不是普通文件：\(path)"
        case .notUTF8(let path): return "不是 UTF-8 文本：\(path)"
        case .fileTooLarge(let path): return "文件超过 20 MB，打不开：\(path)"
        case .invalidSessionID(let id): return "会话 ID 不对：\(id)"
        case .sessionNotFound(let what): return "没有对应的审阅：\(what)"
        case .alreadyFinished: return "这次审阅已经有结论了"
        case .annotationNotFound(let id): return "没有这条批注：\(id)"
        case .invalidRange: return "选中的位置不对"
        case .emptyAnnotation: return "批注是空的"
        case .changedOnDisk(let path): return "文件已被别处改动，没有写入：\(path)"
        case .system(let message): return message
        }
    }
}

public enum ReplyStatus: String, Codable, Sendable { case done, partial, declined, question }

public struct Reply: Codable, Equatable, Sendable {
    public var annotationId: String
    public var status: ReplyStatus
    public var message: String

    public init(annotationId: String, status: ReplyStatus, message: String) {
        self.annotationId = annotationId
        self.status = status
        self.message = message
    }

    // 命令行和 MCP 的参数用 annotation_id，存盘用 annotationId，两种都认。
    private enum Keys: String, CodingKey { case annotationId, annotation_id, status, message }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        annotationId = try c.decodeIfPresent(String.self, forKey: .annotationId)
            ?? c.decode(String.self, forKey: .annotation_id)
        status = try c.decode(ReplyStatus.self, forKey: .status)
        message = try c.decode(String.self, forKey: .message)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(annotationId, forKey: .annotationId)
        try c.encode(status, forKey: .status)
        try c.encode(message, forKey: .message)
    }
}

/// 送审的一个文件，以及送审那一刻的内容哈希。
public struct FileReference: Codable, Equatable, Sendable {
    public var path: String
    public var contentHash: String
}

/// request.json，只由 vermilion 写。一次请求可以带几份文件，顺序不变，只会往后加。
public struct SessionRequest: Codable, Equatable, Sendable {
    public static let maxFiles = 20

    public var schemaVersion = currentSchemaVersion
    public var sessionId: String
    public var files: [FileReference]
    public var client: String
    public var note: String?
    public var previousSessionId: String?
    public var replies: [Reply]
    /// 对方能一条一条地收批注。终端里的 vermilion review 只能等结论。
    public var live: Bool
    /// 来自命令行工具的哪个会话。旧的会话里没有这一项。
    public var origin: Origin?
    public var createdAt: Date

    public var paths: [String] { files.map(\.path) }

    public init(sessionId: String, files: [FileReference], client: String,
                note: String?, previousSessionId: String?, replies: [Reply], live: Bool = false, origin: Origin? = nil, createdAt: Date) {
        self.sessionId = sessionId
        self.files = files
        self.client = client
        self.note = note
        self.previousSessionId = previousSessionId
        self.replies = replies
        self.live = live
        self.origin = origin
        self.createdAt = createdAt
    }

    private enum Keys: String, CodingKey {
        case schemaVersion, sessionId, files, client, note, previousSessionId, replies, live, origin, createdAt
        case path, contentHash   // 第 1 版只有一个文件，写在最外层
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        files = try c.decodeIfPresent([FileReference].self, forKey: .files)
            ?? [FileReference(path: c.decode(String.self, forKey: .path), contentHash: c.decode(String.self, forKey: .contentHash))]
        guard !files.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .files, in: c, debugDescription: "没有文件")
        }
        client = try c.decode(String.self, forKey: .client)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        previousSessionId = try c.decodeIfPresent(String.self, forKey: .previousSessionId)
        replies = try c.decode([Reply].self, forKey: .replies)
        live = try c.decodeIfPresent(Bool.self, forKey: .live) ?? false
        origin = try c.decodeIfPresent(Origin.self, forKey: .origin)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
    }

    // 空值也写成 null，让读文件的一方看到固定的字段。
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(currentSchemaVersion, forKey: .schemaVersion)
        try c.encode(sessionId, forKey: .sessionId)
        try c.encode(files, forKey: .files)
        try c.encode(client, forKey: .client)
        try c.encode(note, forKey: .note)
        try c.encode(previousSessionId, forKey: .previousSessionId)
        try c.encode(replies, forKey: .replies)
        try c.encode(live, forKey: .live)
        try c.encode(origin, forKey: .origin)
        try c.encode(createdAt, forKey: .createdAt)
    }
}

/// waiter.json，只由 vermilion 写。每 5 秒更新一次，正常退出时把 waiting 改成 false。
/// 结果送回以后，MCP 服务还活着就继续写心跳，serving 为 true，应用据此知道对方还在。
public struct Waiter: Codable, Equatable, Sendable {
    public static let staleAfter: TimeInterval = 20

    public var schemaVersion = currentSchemaVersion
    public var pid: Int32
    public var waiting: Bool
    public var serving: Bool?
    public var heartbeatAt: Date

    public init(pid: Int32, waiting: Bool, serving: Bool? = nil, heartbeatAt: Date) {
        self.pid = pid
        self.waiting = waiting
        self.serving = serving
        self.heartbeatAt = heartbeatAt
    }

    public func isConnected(now: Date) -> Bool {
        waiting && now.timeIntervalSince(heartbeatAt) < Waiter.staleAfter
    }

    /// 已经拿到结果，对方的服务还在运行。
    public func isServing(now: Date) -> Bool {
        serving == true && now.timeIntervalSince(heartbeatAt) < Waiter.staleAfter
    }
}

public enum AnnotationKind: String, Codable, Sendable { case comment, replace, delete }

public struct Annotation: Codable, Equatable, Sendable {
    public var id: String
    public var kind: AnnotationKind
    public var quote: String
    public var prefix: String
    public var suffix: String
    public var startLine: Int
    public var endLine: Int
    public var sourceExcerpt: String
    public var body: String
    public var replacement: String?
    public var orphaned: Bool

    public init(id: String, kind: AnnotationKind, quote: String, prefix: String, suffix: String,
                startLine: Int, endLine: Int, sourceExcerpt: String, body: String,
                replacement: String?, orphaned: Bool) {
        self.id = id
        self.kind = kind
        self.quote = quote
        self.prefix = prefix
        self.suffix = suffix
        self.startLine = startLine
        self.endLine = endLine
        self.sourceExcerpt = sourceExcerpt
        self.body = body
        self.replacement = replacement
        self.orphaned = orphaned
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(quote, forKey: .quote)
        try c.encode(prefix, forKey: .prefix)
        try c.encode(suffix, forKey: .suffix)
        try c.encode(startLine, forKey: .startLine)
        try c.encode(endLine, forKey: .endLine)
        try c.encode(sourceExcerpt, forKey: .sourceExcerpt)
        try c.encode(body, forKey: .body)
        try c.encode(replacement, forKey: .replacement)
        try c.encode(orphaned, forKey: .orphaned)
    }
}

/// 上一轮的一条批注，和对方对它的回应。只用来显示，不存盘。
public struct EarlierNote: Equatable, Sendable {
    public var id: String
    /// nil 表示回应里的编号对不上任何批注。
    public var annotation: Annotation?
    public var replies: [Reply]
    /// 不属于正在显示的这份文件，不去正文里找位置。
    public var isElsewhere: Bool
}

/// 草稿里的一条批注。start、end 是它在排版后文字里的位置（UTF-16），只对同一份内容有效。
public struct DraftItem: Codable, Equatable, Sendable {
    public var annotation: Annotation
    public var isDraft: Bool
    public var start: Int
    public var end: Int
    /// 写下的时间，只给卡片显示用。旧草稿里没有这一项。
    public var createdAt: Date?
}

/// 正在输入、还没保存的批注。应用崩溃后靠它找回文字。
public struct Composing: Codable, Equatable, Sendable {
    public var id: String?
    public var item: DraftItem
}

/// draft.json，只由应用写。每个文件一份，总体意见放在第一份里。
public struct Draft: Codable, Equatable, Sendable {
    public var schemaVersion = currentSchemaVersion
    public var contentHash: String
    public var nextNumber = 1
    public var overallComment = ""
    public var items: [DraftItem] = []
    public var composing: Composing?
    /// 用户直接改过正文。旧草稿里没有这一项。
    public var userEditedFile: Bool?

    public init(contentHash: String) { self.contentHash = contentHash }
}

public enum Outcome: String, Codable, Sendable {
    case changesRequested = "changes_requested"
    case approved
    case dismissed
}

public struct FileResult: Codable, Equatable, Sendable {
    public var path: String
    public var userEditedFile: Bool
    public var annotations: [Annotation]

    public init(path: String, userEditedFile: Bool, annotations: [Annotation]) {
        self.path = path
        self.userEditedFile = userEditedFile
        self.annotations = annotations
    }
}

/// result.json，只由应用写。它存在就表示这次审阅有了结论。结论只有一个，批注按文件分组。
public struct ReviewResult: Codable, Equatable, Sendable {
    public var schemaVersion = currentSchemaVersion
    public var sessionId: String
    public var outcome: Outcome
    public var overallComment: String
    public var files: [FileResult]
    public var completedAt: Date
    /// 通过以后很久没有新意见，Vermilion 自己结束的。对方不用知道。
    public var isQuiet: Bool?

    public var annotations: [Annotation] { files.flatMap(\.annotations) }

    public init(sessionId: String, outcome: Outcome, overallComment: String, files: [FileResult], completedAt: Date) {
        self.sessionId = sessionId
        self.outcome = outcome
        self.overallComment = overallComment
        self.files = files
        self.completedAt = completedAt
    }

    private enum OldKeys: String, CodingKey { case path, userEditedFile, annotations }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        outcome = try c.decode(Outcome.self, forKey: .outcome)
        overallComment = try c.decode(String.self, forKey: .overallComment)
        completedAt = try c.decode(Date.self, forKey: .completedAt)
        isQuiet = try c.decodeIfPresent(Bool.self, forKey: .isQuiet)
        if let files = try c.decodeIfPresent([FileResult].self, forKey: .files) {
            self.files = files
        } else {   // 第 1 版
            let old = try decoder.container(keyedBy: OldKeys.self)
            files = [FileResult(path: try old.decode(String.self, forKey: .path),
                                userEditedFile: try old.decode(Bool.self, forKey: .userEditedFile),
                                annotations: try old.decode([Annotation].self, forKey: .annotations))]
        }
    }
}

/// 在终端里直接运行 `vermilion review` 的。改名以前的会话里写的是 zhupi。
func isTerminal(client: String) -> Bool { ["vermilion", "zhupi"].contains(client) }

/// 界面上怎么称呼等待的一方。
public func displayName(client: String) -> String {
    let name = client.lowercased()
    if name.hasPrefix("claude") { return "Claude Code" }
    if name.hasPrefix("antigravity") || name.hasPrefix("agy") { return "AGY" }
    if isTerminal(client: client) { return "终端" }
    return client
}
