import Foundation

public struct Session: Equatable, Sendable {
    public let directory: URL
    public var request: SessionRequest
    public var id: String { request.sessionId }

    var requestURL: URL { directory.appendingPathComponent("request.json") }
    var waiterURL: URL { directory.appendingPathComponent("waiter.json") }
    public var resultURL: URL { directory.appendingPathComponent("result.json") }

    /// 实时送出的批注，应用写。
    var commentsURL: URL { directory.appendingPathComponent("comments.json") }
    /// 对方的回应，vermilion 写。
    var repliesURL: URL { directory.appendingPathComponent("replies.json") }

    // 第一份文件叫 draft.json，后面的叫 draft-2.json、draft-3.json。
    func draftURL(_ file: Int = 0) -> URL { numbered("draft", file, "json") }
    /// 送审时的原文，vermilion 写。
    func snapshotURL(_ file: Int = 0) -> URL { numbered("snapshot", file, "md") }
    /// 用户点完成时看到的内容，应用写。之后的改动都和它比。
    func reviewedURL(_ file: Int = 0) -> URL { numbered("reviewed", file, "md") }

    private func numbered(_ name: String, _ file: Int, _ type: String) -> URL {
        directory.appendingPathComponent(file == 0 ? "\(name).\(type)" : "\(name)-\(file + 1).\(type)")
    }
}

/// 会话文件夹。每个文件只有一个写入方：request、waiter、snapshot、replies 归 vermilion，draft、comments、reviewed、result 归应用。
public struct SessionStore: Sendable {
    public static let retention: TimeInterval = 30 * 24 * 3600

    public let root: URL

    public init(root: URL) { self.root = root }

    /// VERMILION_HOME 只给测试用。应用由系统启动，看不到终端里的环境变量。
    public static func standard() -> SessionStore {
        if let override = ProcessInfo.processInfo.environment["VERMILION_HOME"], !override.isEmpty {
            return SessionStore(root: URL(fileURLWithPath: override).appendingPathComponent("sessions"))
        }
        let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let store = SessionStore(root: support.appendingPathComponent("Vermilion/sessions"))
        store.adopt(from: support.appendingPathComponent("Zhupi/sessions"))
        return store
    }

    /// 应用原来叫 Zhupi。把那时的会话搬过来，还有人在等的先不动，下次启动再搬。
    func adopt(from old: URL, now: Date = Date()) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: old.path) else { return }
        try? makePrivateDirectory(root)
        for session in SessionStore(root: old).all() {
            if let waiter = waiter(session), waiter.isConnected(now: now) || waiter.isServing(now: now) { continue }
            try? manager.moveItem(at: session.directory, to: root.appendingPathComponent(session.id))
        }
        // 都搬完了才删旧文件夹。里面还有别的东西就留着。
        guard (try? manager.contentsOfDirectory(atPath: old.path))?.allSatisfy({ $0 == ".lock" }) == true else { return }
        try? manager.removeItem(at: old)
        rmdir(old.deletingLastPathComponent().path)
    }

    /// 只接受 UUID，所以会话 ID 永远拼不出别的路径。
    public static func normalizedID(_ raw: String) -> String? {
        raw.utf8.count == 36 ? UUID(uuidString: raw)?.uuidString : nil
    }

    // MARK: 读

    public func session(id raw: String) throws -> Session {
        guard let id = SessionStore.normalizedID(raw) else { throw VermilionError.invalidSessionID(raw) }
        let directory = root.appendingPathComponent(id)
        guard let request = JSONFile.read(SessionRequest.self, from: directory.appendingPathComponent("request.json")),
              request.sessionId == id else { throw VermilionError.sessionNotFound(raw) }
        return Session(directory: directory, request: request)
    }

    /// 读得出来的会话，旧的在前。
    public func all() -> [Session] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap { try? session(id: $0) }
            .sorted { ($0.request.createdAt, $0.id) < ($1.request.createdAt, $1.id) }
    }

    public func pending() -> [Session] { all().filter { !isFinished($0) } }
    /// 还等着用户批的，不算全部通过、只在待命的。
    public func awaiting() -> [Session] { pending().filter { !isStandby($0) } }

    public func latest(path: String) -> Session? { all().last { $0.request.paths.contains(path) } }

    public func result(_ session: Session) -> ReviewResult? {
        JSONFile.read(ReviewResult.self, from: session.resultURL)
    }

    public func isFinished(_ session: Session) -> Bool {
        FileManager.default.fileExists(atPath: session.resultURL.path)
    }

    public func waiter(_ session: Session) -> Waiter? { JSONFile.read(Waiter.self, from: session.waiterURL) }

    public func draft(_ session: Session, file: Int = 0) -> Draft? { JSONFile.read(Draft.self, from: session.draftURL(file)) }

    /// 批注已经送回、对方还在改的会话。同一份文件又有了新的一轮，旧的就不算。
    public func revising(now: Date, among known: [Session]? = nil) -> [Session] {
        let sessions = known ?? all()
        return sessions.enumerated().filter { index, session in
            guard waiter(session)?.isServing(now: now) == true, result(session)?.outcome == .changesRequested else { return false }
            // 时间只记到秒，同一秒建的分不出先后，所以接着这一轮的另外认。
            return !sessions.contains { $0.request.previousSessionId == session.id }
                && !sessions[(index + 1)...].contains { !Set($0.request.paths).isDisjoint(with: session.request.paths) }
        }.map(\.element)
    }

    /// 上一轮点完成时这份文件的内容，用来标出这一轮改了哪里。
    public func previousText(path: String, before session: Session) -> String? {
        guard let earlier = previous(path: path, before: session),
              let file = earlier.request.paths.firstIndex(of: path) else { return nil }
        return reviewed(earlier, file: file)
    }

    private func previous(path: String, before session: Session) -> Session? {
        if let id = session.request.previousSessionId {
            return try? self.session(id: id)
        } else {
            return all().last { $0.id != session.id && $0.request.createdAt <= session.request.createdAt
                && $0.request.paths.contains(path) && isFinished($0) }
        }
    }

    /// 上一轮的批注和对方的回应，按这一轮的文件分组。
    /// 对方没说接着哪一轮、也没有回应时，是新的审阅，不翻旧批注。
    public func earlierNotes(for session: Session) -> [[EarlierNote]] {
        let request = session.request
        var notes = [[EarlierNote]](repeating: [], count: request.files.count)
        guard request.previousSessionId != nil || !request.replies.isEmpty else { return notes }
        let files = previous(path: request.paths[0], before: session).flatMap(result)?.files ?? []
        var replies = request.replies
        for file in files {
            let shown = request.paths.firstIndex(of: file.path)
            for annotation in file.annotations {
                let mine = replies.filter { $0.annotationId == annotation.id }
                replies.removeAll { $0.annotationId == annotation.id }
                // 那份文件这一轮没有送审：有回应的放到第一份里，免得看不到。
                if shown == nil, mine.isEmpty { continue }
                notes[shown ?? 0].append(EarlierNote(id: annotation.id, annotation: annotation, replies: mine, isElsewhere: shown == nil))
            }
        }
        // 编号写错的回应对不上批注，也照样显示。
        for (index, reply) in replies.enumerated() {
            notes[0].append(EarlierNote(id: "?\(index)", annotation: nil, replies: [reply], isElsewhere: true))
        }
        return notes
    }

    public func reviewed(_ session: Session, file: Int) -> String? {
        (try? MarkdownFile.load(session.reviewedURL(file).path))?.text
    }

    func snapshot(_ session: Session, file: Int) -> String? {
        (try? MarkdownFile.load(session.snapshotURL(file).path))?.text
    }

    // MARK: vermilion 写

    /// 其中任何一份文件有未完成的会话就接着用，把没有的文件加进去；否则新建。
    public func open(paths: [String], client: String, note: String? = nil, previousSessionId: String? = nil,
                     replies: [Reply] = [], live: Bool = false, origin: Origin? = nil, now: Date = Date()) throws -> Session {
        var files: [FileReference] = []
        for path in paths {
            let real = try resolveRealPath(path)
            guard !files.contains(where: { $0.path == real }) else { continue }
            files.append(FileReference(path: real, contentHash: try MarkdownFile.load(real).contentHash))
        }
        guard !files.isEmpty else { throw VermilionError.system("没有写要审的文件") }
        guard files.count <= SessionRequest.maxFiles else { throw VermilionError.system("一次最多审 \(SessionRequest.maxFiles) 份文件") }
        var previous: String?
        if let raw = previousSessionId {
            guard let id = SessionStore.normalizedID(raw) else { throw VermilionError.invalidSessionID(raw) }
            previous = id
        }

        return try locked {
            // 全部通过、也没有没处理的意见，又送来审就是新的一轮。旧的那次由应用收尾。
            if var existing = pending().last(where: { !Set($0.request.paths).isDisjoint(with: files.map(\.path))
                && !(isStandby($0) && unanswered($0).isEmpty) }) {
                let added = files.filter { !existing.request.paths.contains($0.path) }
                if existing.request.files.count + added.count <= SessionRequest.maxFiles {
                    for file in added {
                        try JSONFile.writeData(MarkdownFile.rawData(file.path), to: existing.snapshotURL(existing.request.files.count))
                        existing.request.files.append(file)
                    }
                    existing.request.client = client
                    existing.request.live = live
                    existing.request.origin = origin ?? existing.request.origin
                    existing.request.note = note ?? existing.request.note
                    existing.request.previousSessionId = previous ?? existing.request.previousSessionId
                    if !replies.isEmpty { existing.request.replies = replies }
                    try JSONFile.write(existing.request, to: existing.requestURL)
                    return existing
                }
            }
            removeExpired(now: now)
            let id = UUID().uuidString
            let request = SessionRequest(sessionId: id, files: files, client: client, note: note,
                                         previousSessionId: previous, replies: replies, live: live, origin: origin, createdAt: now)
            let session = Session(directory: root.appendingPathComponent(id), request: request)
            try makePrivateDirectory(session.directory)
            // request.json 最后写：它出现时，会话才算建好。
            for (index, file) in files.enumerated() {
                try JSONFile.writeData(MarkdownFile.rawData(file.path), to: session.snapshotURL(index))
            }
            try JSONFile.write(request, to: session.requestURL)
            return session
        }
    }

    /// 会话的标题会变：对方起得晚，或者用户改了名。
    func update(_ origin: Origin, for session: Session) throws {
        try locked {
            var latest = try self.session(id: session.id)
            guard latest.request.origin != origin else { return }
            latest.request.origin = origin
            try JSONFile.write(latest.request, to: latest.requestURL)
        }
    }

    public func heartbeat(_ session: Session, waiting: Bool, serving: Bool? = nil, now: Date = Date()) throws {
        try JSONFile.write(Waiter(pid: getpid(), waiting: waiting, serving: serving, heartbeatAt: now), to: session.waiterURL)
    }

    /// 只删有结论且超过 30 天的会话。
    public func removeExpired(now: Date) {
        for session in all() {
            guard let result = result(session),
                  now.timeIntervalSince(result.completedAt) > SessionStore.retention else { continue }
            try? FileManager.default.removeItem(at: session.directory)
        }
    }

    // MARK: 应用写

    public func save(_ draft: Draft, for session: Session, file: Int = 0) throws {
        try JSONFile.write(draft, to: session.draftURL(file))
    }

    public func saveReviewed(_ text: String, for session: Session, file: Int) throws {
        try JSONFile.writeData(Data(text.utf8), to: session.reviewedURL(file))
    }

    public func save(_ result: ReviewResult, for session: Session) throws {
        guard !isFinished(session) else { throw VermilionError.alreadyFinished }
        try JSONFile.write(result, to: session.resultURL)
    }

    // MARK: 内部

    private func makePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// 几个 vermilion 同时启动时，查找和新建必须一起完成。
    func locked<T>(_ body: () throws -> T) throws -> T {
        try makePrivateDirectory(root)
        let descriptor = Foundation.open(root.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw VermilionError.system("打不开会话目录：\(root.path)") }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw VermilionError.system("锁不住会话目录：\(root.path)") }
        }
        return try body()
    }
}

/// 等用户给出结论。每 0.5 秒看一次结果，每 5 秒写一次心跳。
public enum ReviewWait {
    public enum End: Equatable { case finished(ReviewResult), timedOut, cancelled }

    public static func run(_ session: Session, store: SessionStore, timeout: TimeInterval? = nil,
                           pollInterval: TimeInterval = 0.5, heartbeatInterval: TimeInterval = 5,
                           staysAfterwards: Bool = false,
                           isCancelled: () -> Bool) throws -> End {
        let started = Date()
        var lastBeat = Date.distantPast
        var finished = false
        // staysAfterwards：拿到结果后进程还在（MCP 服务），应用据此显示「正在修改」。
        defer { try? store.heartbeat(session, waiting: false, serving: finished && staysAfterwards ? true : nil) }
        while true {
            if let result = store.result(session) {
                finished = true
                return .finished(result)
            }
            if isCancelled() { return .cancelled }
            let now = Date()
            if let timeout, now.timeIntervalSince(started) >= timeout { return .timedOut }
            if abs(now.timeIntervalSince(lastBeat)) >= heartbeatInterval {
                try store.heartbeat(session, waiting: true, now: now)
                lastBeat = now
            }
            // 用 usleep 而不是 Thread.sleep：收到信号会提前醒来，Control-C 立即生效。
            usleep(UInt32(pollInterval * 1_000_000))
        }
    }
}
