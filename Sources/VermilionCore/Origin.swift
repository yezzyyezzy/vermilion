import Foundation

/// 送审来自命令行工具的哪个会话。只用来在左侧分组和显示标题，查不到的留空。
public struct Origin: Codable, Equatable, Sendable {
    public var conversationId: String?
    /// 会话所在的项目文件夹，绝对路径。
    public var folder: String?
    /// 命令行工具自己给会话起的标题，或者用户改的名字。
    public var title: String?

    public init(conversationId: String? = nil, folder: String? = nil, title: String? = nil) {
        self.conversationId = conversationId
        self.folder = folder
        self.title = title
    }
}

/// 从启动 vermilion 的命令行工具那里查会话。只读对方的文件，任何一步读不到都不影响送审。
public struct OriginFinder: Sendable {
    let home: URL
    let environment: [String: String]
    let directory: String
    let parent: Int32

    public init() {
        let environment = ProcessInfo.processInfo.environment
        self.init(home: URL(fileURLWithPath: environment["HOME"] ?? NSHomeDirectory()), environment: environment,
                  directory: FileManager.default.currentDirectoryPath, parent: getppid())
    }

    init(home: URL, environment: [String: String], directory: String, parent: Int32) {
        self.home = home
        self.environment = environment
        self.directory = directory
        self.parent = parent
    }

    /// meta 是这次工具调用的 _meta。AGY 把会话 ID 写在里面，启动服务时还不给。
    public func find(client: String, meta: [String: Any] = [:]) -> Origin {
        let name = displayName(client: client)
        // 环境变量会传给子进程：在 Claude Code 里启动的 AGY 也看得到 Claude Code 的会话 ID，所以先认客户端。
        if name == "Claude Code" || isTerminal(client: client), let origin = claude() { return origin }
        var origin = Origin(folder: directory == "/" ? nil : directory)
        if name == "AGY", let id = agyConversation(meta) {
            origin.conversationId = id
            origin.title = agyTitle(id)
        }
        return origin
    }

    // MARK: AGY

    /// 子会话送来的归到主会话。
    private func agyConversation(_ meta: [String: Any]) -> String? {
        ["root_conversation_id", "conversation_id"].lazy.compactMap { meta["antigravity.google/" + $0] as? String }
            .first { UUID(uuidString: $0) != nil }      // 要拼进路径，只认 UUID
    }

    private func agyTitle(_ id: String) -> String? {
        let url = home.appendingPathComponent(".gemini/antigravity-cli/annotations/\(id).pbtxt")
        return (try? Data(contentsOf: url)).flatMap(OriginFinder.textProtoTitle).flatMap(OriginFinder.clean)
    }

    /// 从 protobuf 文本格式里取 title:"…"。汉字可能原样写，也可能写成 \345 这样的八进制字节。
    static func textProtoTitle(_ data: Data) -> String? {
        let bytes = [UInt8](data), key = Array("title:".utf8)
        guard var at = bytes.indices.first(where: { ($0 == 0 || [9, 10, 13, 32].contains(bytes[$0 - 1])) && bytes[$0...].starts(with: key) })
        else { return nil }
        at += key.count
        while at < bytes.count, bytes[at] == 32 { at += 1 }
        guard at < bytes.count, bytes[at] == 34 || bytes[at] == 39 else { return nil }
        let quote = bytes[at]
        var out: [UInt8] = []
        at += 1
        while at < bytes.count, bytes[at] != quote {
            guard bytes[at] == 92, at + 1 < bytes.count else { out.append(bytes[at]); at += 1; continue }
            at += 1
            let digits = bytes[at...].prefix(3).prefix { (48...55).contains($0) }
            if !digits.isEmpty {
                out.append(UInt8(truncatingIfNeeded: digits.reduce(0) { $0 * 8 + Int($1 - 48) }))
                at += digits.count
            } else {
                out.append([110, 114, 116].contains(bytes[at]) ? 32 : bytes[at])    // 换行和制表符当作空格
                at += 1
            }
        }
        return at < bytes.count ? String(decoding: out, as: UTF8.self) : nil
    }

    // MARK: Claude Code

    private struct ClaudeProcess: Decodable { var pid: Int32, sessionId: String }

    private func claude() -> Origin? {
        let root = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".claude")
        // 用户 /clear 以后换了会话，但 MCP 服务不重启，环境变量还是旧的。进程登记文件里的才是现在的。
        let running = JSONFile.read(ClaudeProcess.self, from: root.appendingPathComponent("sessions/\(parent).json"))
        let raw = running.flatMap { $0.pid == parent ? $0.sessionId : nil } ?? environment["CLAUDE_CODE_SESSION_ID"]
        guard let raw, UUID(uuidString: raw) != nil else { return nil }    // 要拼进路径，只认 UUID
        return Origin(conversationId: raw, folder: environment["CLAUDE_PROJECT_DIR"] ?? directory,
                      title: claudeTitle(raw, projects: root.appendingPathComponent("projects")))
    }

    private struct ClaudeTitle: Decodable { var type: String, aiTitle: String?, customTitle: String? }

    /// 会话记录每行一条 JSON，标题每轮会重写一次，所以看结尾，没有再看开头。用户用 /rename 起的优先。
    private func claudeTitle(_ id: String, projects: URL) -> String? {
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []
        let files = folders.map { projects.appendingPathComponent("\($0)/\(id).jsonl") }
        guard let url = files.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let file = try? FileHandle(forReadingFrom: url), let size = try? file.seekToEnd() else { return nil }
        defer { try? file.close() }
        let part: UInt64 = 4 << 20
        for start in size > part ? [size - part, 0] : [0] {
            guard (try? file.seek(toOffset: start)) != nil, let data = try? file.read(upToCount: Int(part)) else { return nil }
            var made: String?, named: String?
            for line in data.split(separator: 10) where line.starts(with: Data(#"{"type":""#.utf8)) && line.count < 4096 {
                guard let entry = try? JSONDecoder().decode(ClaudeTitle.self, from: Data(line)) else { continue }
                if entry.type == "ai-title" { made = entry.aiTitle ?? made }
                if entry.type == "custom-title" { named = entry.customTitle ?? named }
            }
            if let title = OriginFinder.clean(named) ?? OriginFinder.clean(made) { return title }
        }
        return nil
    }

    /// 标题来自别的程序，压成一行，太长就截断。
    static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let words = raw.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.controlCharacters)).filter { !$0.isEmpty }
        let line = words.joined(separator: " ")
        return line.isEmpty ? nil : line.count > 120 ? line.prefix(120) + "…" : line
    }
}

/// 左侧的一组：命令行工具里同一个会话送来的几次审阅。
public struct Conversation {
    public let id: String
    public internal(set) var title: String
    /// 标题下面的小字：哪个工具、哪个项目。
    public internal(set) var detail: String
    public internal(set) var reviews: [OpenReview]

    /// 按会话归组，组的先后看最早的那次送审。查不到会话的，一次送审算一组。
    public static func group(_ unsorted: [OpenReview], now: Date = Date(), calendar: Calendar = .current) -> [Conversation] {
        let reviews = unsorted.enumerated().sorted {
            ($0.element.session.request.createdAt, $0.offset) < ($1.element.session.request.createdAt, $1.offset)
        }.map(\.element)
        var order: [String] = [], members: [String: [OpenReview]] = [:]
        for review in reviews {
            let request = review.session.request
            let key = request.origin?.conversationId.map { "\(displayName(client: request.client)) \($0)" } ?? request.sessionId
            if members[key] == nil { order.append(key) }
            members[key, default: []].append(review)
        }
        var groups = order.map { key -> Conversation in
            let reviews = members[key]!, requests = reviews.map(\.session.request)
            let folder = requests.lazy.compactMap { $0.origin?.folder }.first ?? (requests[0].paths[0] as NSString).deletingLastPathComponent
            let place = (folder as NSString).lastPathComponent, tool = displayName(client: requests[0].client)
            // 会话的标题中途会变，以最近一次送审时的为准。
            if let title = requests.last(where: { $0.origin?.title != nil })?.origin?.title {
                return Conversation(id: key, title: title, detail: "\(tool) · \(place)", reviews: reviews)
            }
            return Conversation(id: key, title: place, detail: "\(tool) · \(time(requests[0].createdAt, now, calendar)) 送审", reviews: reviews)
        }
        // 标题和项目都一样的几个会话，加上时间才分得清。
        let labels = groups.map { [$0.title, $0.detail] }
        for index in groups.indices where labels.filter({ $0 == labels[index] }).count > 1 && !labels[index][1].hasSuffix("送审") {
            groups[index].detail += " · \(time(groups[index].reviews[0].session.request.createdAt, now, calendar))"
        }
        // 同一分钟送来的，再编个号。
        var seen: [[String]: Int] = [:]
        for index in groups.indices {
            let label = [groups[index].title, groups[index].detail]
            seen[label, default: 0] += 1
            if let count = seen[label], count > 1 { groups[index].detail += "（\(count)）" }
        }
        return groups
    }

    private static func time(_ date: Date, _ now: Date, _ calendar: Calendar) -> String {
        let at = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let clock = String(format: "%d:%02d", at.hour!, at.minute!)
        return calendar.isDate(date, inSameDayAs: now) ? clock : "\(at.month!)月\(at.day!)日 \(clock)"
    }
}
