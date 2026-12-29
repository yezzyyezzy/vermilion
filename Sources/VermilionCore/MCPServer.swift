import Foundation

/// vermilion 的 MCP 服务（stdio，每行一条 JSON-RPC 消息）。
/// 同时支持 2026-07-28 协议（没有握手，版本和客户端写在每条请求的 _meta 里）和更早的 initialize 握手。
public final class MCPServer: @unchecked Sendable {
    static let modern = "2026-07-28"
    static let legacy = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let versions = [modern] + legacy
    static let metaPrefix = "io.modelcontextprotocol/"
    static let info: [String: Any] = ["name": "vermilion", "version": "0.4.1"]

    private struct RPCError: Error {
        let code: Int, message: String
        var data: [String: Any]?
    }

    private final class Cancellation {
        private let lock = NSLock()
        private var flag = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return flag }
        func set() { lock.lock(); flag = true; lock.unlock() }
    }

    private let store: SessionStore
    private let openSession: (Session) throws -> Void
    private let write: (Data) -> Void
    private let origin: (String, [String: Any]) -> Origin?
    private let standbyCommand: (Session) -> String?
    private let lock = NSLock()                             // 保护输出和下面几个字段
    private var running: [String: Cancellation] = [:]       // 请求 ID -> 取消标记
    private var legacyClient: String?
    private var delivered: [String: Session] = [:]          // 批注已送回、还没有下一轮的会话，替它们继续写心跳
    private var isServing = false
    private var starting: [String: Date] = [:]              // 会话 ID -> 后台命令最晚什么时候该起来，之前先不说没有人等
    private var turns: [String: Int] = [:]                  // 会话 ID -> 第几次等待。只有最新的那次能取批注

    /// openSession 负责把会话显示到应用里；write 每次收到完整的一行；origin 按客户端名称和这次调用的 _meta 查它是哪个会话；
    /// standbyCommand 给出对方可以放在后台等批注的命令，不能用就返回 nil。
    public init(store: SessionStore, origin: @escaping (String, [String: Any]) -> Origin? = { _, _ in nil },
                standbyCommand: @escaping (Session) -> String? = { _ in nil }, openSession: @escaping (Session) throws -> Void, write: @escaping (Data) -> Void) {
        self.store = store
        self.origin = origin
        self.standbyCommand = standbyCommand
        self.openSession = openSession
        self.write = write
    }

    // MARK: 收发

    public func receive(line: String) {
        guard !line.allSatisfy(\.isWhitespace) else { return }
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else {
            return send(["id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
        }
        guard let message = parsed as? [String: Any] else {
            return send(["id": NSNull(), "error": ["code": -32600, "message": "Invalid Request"]])
        }
        guard let method = message["method"] as? String else { return }   // 对方的应答，我们没有发过请求
        let params = message["params"] as? [String: Any] ?? [:]
        guard let id = message["id"], !(id is NSNull) else {
            if method == "notifications/cancelled", let target = params["requestId"] { cancellation(for: target)?.set() }
            return
        }
        guard method == "tools/call" else { return respond(id, method, params, Cancellation()) }

        // 等用户可能要几十分钟，所以每次调用单独一个线程，其他消息照常应答。
        let cancellation = Cancellation()
        lock.lock(); running[key(id)] = cancellation; lock.unlock()
        let thread = Thread { [self] in
            respond(id, method, params, cancellation)
            lock.lock(); running[key(id)] = nil; lock.unlock()
        }
        thread.stackSize = 1 << 20
        thread.start()
    }

    /// 对方关掉了连接：停止等待，写好「已断开」，会话保留。
    public func shutDown() {
        lock.lock(); let all = Array(running.values); lock.unlock()
        all.forEach { $0.set() }
        for _ in 0..<40 {
            lock.lock(); let done = running.isEmpty; lock.unlock()
            if done { break }
            usleep(50_000)
        }
        lock.lock(); let left = Array(delivered.values); delivered = [:]; lock.unlock()
        left.forEach { try? store.heartbeat($0, waiting: false, serving: false) }
    }

    /// 批注送回以后，用户还开着窗口看修改过程。服务活着就继续写心跳。
    private func keepServing(_ session: Session, _ result: ReviewResult) {
        guard result.outcome == .changesRequested else { return }
        keepServing(session)
    }

    private func keepServing(_ session: Session) {
        try? store.heartbeat(session, waiting: false, serving: true)
        lock.lock(); defer { lock.unlock() }
        delivered[session.id] = session
        guard !isServing else { return }
        isServing = true
        Thread { [weak self] in
            while true {
                usleep(5_000_000)
                guard let self else { return }
                self.lock.lock(); let sessions = Array(self.delivered.values); self.lock.unlock()
                for session in sessions where !self.isStarting(session) && !self.store.isHeldByOther(session) && (try? self.store.heartbeat(session, waiting: false, serving: true)) == nil {
                    self.stopServing { $0.id == session.id }
                }
            }
        }.start()
    }

    private func isStarting(_ session: Session) -> Bool {
        let hasStarted = store.isHeldByOther(session)
        lock.lock(); defer { lock.unlock() }
        if hasStarted { starting[session.id] = nil }
        return starting[session.id].map { $0 > Date() } ?? false
    }

    private func stopServing(_ matches: (Session) -> Bool) {
        lock.lock(); defer { lock.unlock() }
        delivered = delivered.filter { !matches($0.value) }
    }

    private func key(_ id: Any) -> String { id is String ? "s:\(id)" : "n:\(id)" }

    private func cancellation(for id: Any) -> Cancellation? {
        lock.lock(); defer { lock.unlock() }
        return running[key(id)]
    }

    private func send(_ body: [String: Any]) {
        var message = body
        message["jsonrpc"] = "2.0"
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes, .sortedKeys])
        else { return }
        lock.lock(); defer { lock.unlock() }
        write(data + Data([10]))
    }

    private func respond(_ id: Any, _ method: String, _ params: [String: Any], _ cancellation: Cancellation) {
        let meta = params["_meta"] as? [String: Any] ?? [:]
        let version = meta[MCPServer.metaPrefix + "protocolVersion"] as? String
        do {
            if let version, !MCPServer.versions.contains(version) {
                throw RPCError(code: -32022, message: "Unsupported protocol version",
                               data: ["supported": MCPServer.versions, "requested": version])
            }
            guard var result = try dispatch(method, params, meta, cancellation) else { return }   // 已取消，不再应答
            if version == MCPServer.modern {
                result["resultType"] = "complete"
                result["_meta"] = [MCPServer.metaPrefix + "serverInfo": MCPServer.info]
                if method == "tools/list" || method == "server/discover" {
                    result["ttlMs"] = 0
                    result["cacheScope"] = "private"
                }
            }
            send(["id": id, "result": result])
        } catch let error as RPCError {
            var body: [String: Any] = ["code": error.code, "message": error.message]
            if let data = error.data { body["data"] = data }
            send(["id": id, "error": body])
        } catch {
            send(["id": id, "error": ["code": -32603, "message": "\(error)"]])
        }
    }

    private func dispatch(_ method: String, _ params: [String: Any], _ meta: [String: Any],
                          _ cancellation: Cancellation) throws -> [String: Any]? {
        let capabilities: [String: Any] = ["tools": [String: Any]()]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            let client = (params["clientInfo"] as? [String: Any])?["name"] as? String
            lock.lock(); legacyClient = client; lock.unlock()
            return ["protocolVersion": MCPServer.legacy.contains(asked) ? asked : MCPServer.legacy[0],
                    "capabilities": capabilities, "serverInfo": MCPServer.info]
        case "server/discover": return ["supportedVersions": MCPServer.versions, "capabilities": capabilities]
        case "ping": return [:]
        case "tools/list": return ["tools": MCPServer.tools]
        case "tools/call":
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            lock.lock(); let fallback = legacyClient; lock.unlock()
            let client = (meta[MCPServer.metaPrefix + "clientInfo"] as? [String: Any])?["name"] as? String
            do {
                switch params["name"] as? String {
                case "request_review":
                    return try requestReview(arguments, client: client ?? fallback ?? "MCP", meta, cancellation).map(text)
                case "reply_and_wait": return try replyAndWait(arguments, meta, cancellation).map(text)
                case "get_review": return text(try getReview(arguments))
                default: throw RPCError(code: -32602, message: "Unknown tool: \(params["name"] ?? "")")
                }
            } catch let error as VermilionError {
                // 工具自己的错误交给模型看，它能改正参数再试。
                return ["content": [["type": "text", "text": "\(error)"]], "isError": true]
            }
        default: throw RPCError(code: -32601, message: "Method not found: \(method)")
        }
    }

    private func text(_ body: String) -> [String: Any] {
        ["content": [["type": "text", "text": body]], "isError": false]
    }

    // MARK: 工具

    private func requestReview(_ arguments: [String: Any], client: String, _ meta: [String: Any],
                               _ cancellation: Cancellation) throws -> String? {
        var previous = try string("previous_session_id", arguments), replies = try replies(arguments)
        // 审阅还没结束就又来请求，等于回应后接着等。
        if let id = previous, let current = try? store.session(id: id), current.request.live, !store.isFinished(current),
           !(store.isStandby(current) && store.unanswered(current).isEmpty) {
            try store.record(replies, for: current)
            (previous, replies) = (nil, [])
        }
        let origin = origin(client, meta)
        let session = try store.open(paths: try paths(arguments), client: client, note: try string("note", arguments),
                                     previousSessionId: previous, replies: replies, live: true, origin: origin)
        if let origin, origin.title == nil { lookAgain(session, client, meta) }
        stopServing { $0.id == session.request.previousSessionId || !Set($0.request.paths).isDisjoint(with: session.request.paths) }
        try store.heartbeat(session, waiting: true)
        do { try openSession(session) } catch {
            try? store.heartbeat(session, waiting: false)
            throw error
        }
        if let command = backgroundCommand(session) {
            return try handOver(session, includesStale: true, "已经请用户审阅。\n" + command)
        }
        return try wait(session, includesStale: true, cancellation)
    }

    /// 改由后台命令来等。已经有批注的，直接给。
    private func handOver(_ session: Session, includesStale: Bool, _ message: String) throws -> String {
        if let result = store.result(session) { return conclusion(session, result) }
        if let batch = try store.take(session, includesStale: includesStale) {
            keepServing(session)
            return ResultText.format(batch, session: session)
        }
        lock.lock(); starting[session.id] = Date().addingTimeInterval(Waiter.staleAfter); lock.unlock()
        keepServing(session)
        try? store.heartbeat(session, waiting: true)
        return message
    }

    /// 标题是对方在第一轮里另外起的，一上来就送审时可能还没写好，过一会儿再看几次。
    private func lookAgain(_ session: Session, _ client: String, _ meta: [String: Any]) {
        Thread { [weak self] in
            for seconds in [5, 15, 40] as [UInt32] {
                sleep(seconds)
                guard let self, !self.store.isFinished(session) else { return }
                guard let origin = self.origin(client, meta), origin.title != nil else { continue }
                try? self.store.update(origin, for: session)
                return
            }
        }.start()
    }

    private func replyAndWait(_ arguments: [String: Any], _ meta: [String: Any], _ cancellation: Cancellation) throws -> String? {
        guard let id = try string("session_id", arguments) else { throw VermilionError.system("缺少参数 session_id") }
        let session = try store.session(id: id), replies = try replies(arguments), background = try background(arguments)
        try store.record(replies, background: background, for: session)
        // 主会话照常在等，分身只交回应，不能把下一批批注取走。
        if arguments["wait"] as? Bool == false {
            // AGY 的分身不碰这个工具，来的总是主会话。
            let agent = displayName(client: session.request.client) == "AGY" ? "" : "后台分身到这里就结束，不要再调用。"
            return "回应已经显示给用户。\(agent)主会话如果没有别的等待在运行，调用 reply_and_wait 接着等，replies 传空数组。"
        }
        if let origin = origin(session.request.client, meta) { try? store.update(origin, for: session) }
        // 没有带回应的调用照常等，那是命令用不了时的退路。
        if !replies.isEmpty || !background.isEmpty, let command = backgroundCommand(session) {
            return try handOver(session, includesStale: false, (replies.isEmpty ? "已经记下交给分身的批注。" : "回应已经显示给用户。") + "审阅还没结束，用户可能还会补意见。\n" + command)
        }
        stopServing { $0.id == session.id }
        return try wait(session, includesStale: false, cancellation)
    }

    /// 等 MCP 调用时，AGY 的主会话一直被占住，Claude Code 是头两分钟；后台命令都不会。
    /// 所以 AGY 总是用命令。Claude Code 只在全部通过过以后用，那之前用户正忙着批，少一次往返更省。
    private func backgroundCommand(_ session: Session) -> String? {
        let isAGY = displayName(client: session.request.client) == "AGY"
        guard !store.isFinished(session), isAGY || store.comments(session).approvedAt != nil, let command = standbyCommand(session) else { return nil }
        let how = isAGY ? "用 run_command 运行下面这条命令，原样运行，不要等它结束，让它留在后台，说一句「已送审」就结束这一轮，不要轮询。用户让你做别的事就照常做。"
            : "用 Bash 工具在后台运行下面这条命令（run_in_background 设为 true），原样运行，不要轮询，然后接着做别的事。"
        return """
        接着等：\(how)\
        它结束时的输出就是下一批批注或结论，照样处理。运行不了就改为调用 reply_and_wait，replies 传空数组。
        \(command)
        """
    }

    /// 等下一条批注或结论。
    private func wait(_ session: Session, includesStale: Bool, _ cancellation: Cancellation) throws -> String? {
        // 对方放弃一次调用时不一定会通知，旧的等待还在。让新的接手，免得批注送给没人收的那次。
        lock.lock()
        let turn = (turns[session.id] ?? 0) + 1
        turns[session.id] = turn
        lock.unlock()
        let end = try LiveWait.run(session, store: store, includesStale: includesStale, isCancelled: { cancellation.isSet },
                                   isSuperseded: { self.lock.lock(); defer { self.lock.unlock() }; return self.turns[session.id] != turn })
        switch end {
        case .cancelled:
            // 用户按了 Esc，或者对方自己停了：服务还在，只是没有人等，应用要看得出来。
            keepServing(session)
            return nil
        case .superseded: return "这次等待已经由后来的一次调用接手，不用处理，也不要再调用。"
        case .comments(let batch):
            // 用户可能中途加了文件，路径以最新的为准。
            let latest = (try? store.session(id: session.id)) ?? session
            keepServing(latest)
            return ResultText.format(batch, session: latest)
        case .finished(let result):
            return conclusion(session, result)
        }
    }

    private func conclusion(_ session: Session, _ result: ReviewResult) -> String {
        if result.outcome == .changesRequested {     // 用户选了攒到最后，走原来的一轮一轮
            keepServing(session, result)
            return ResultText.format(result, resultPath: session.resultURL.path)
        }
        guard !store.comments(session).messages.isEmpty else { return ResultText.format(result, resultPath: session.resultURL.path) }
        return ResultText.format(result, leftover: store.leftover(session), session: session)
    }

    private func getReview(_ arguments: [String: Any]) throws -> String {
        let session: Session
        if let id = try string("session_id", arguments) {
            session = try store.session(id: id)
        } else {
            let path = try resolveRealPath(absolutePath(arguments))
            guard let found = store.latest(path: path) else { throw VermilionError.sessionNotFound(path) }
            session = found
        }
        guard let result = store.result(session) else {
            // 列出来就算送出过，不然回应对不上这几条，会再送一遍，或者说没有这条批注。
            if let batch = try store.take(session, includesStale: true) {
                return (["审阅还没结束，有 \(batch.messages.count) 条批注没有回应。处理完调用 reply_and_wait，接着等下一条。", "会话：\(session.id)"]
                    + ResultText.body(batch, session)).joined(separator: "\n")
            }
            let background = store.leftover(session).background
            if !background.isEmpty {
                return "\(background.joined(separator: "、")) 正由后台分身处理，不用再做。分身已经不在了，就自己处理，再用 reply_and_wait 回应。\n会话：\(session.id)\n"
                    + (backgroundCommand(session) ?? "没有别的等待时，调用 reply_and_wait 接着等，replies 传空数组。")
            }
            if store.isStandby(session) {
                return "用户已经全部通过，还没有结束审阅，可能会补意见。\n会话：\(session.id)\n"
                    + (backgroundCommand(session) ?? "接着等：调用 reply_and_wait，replies 传空数组。")
            }
            if session.request.live, !store.comments(session).messages.isEmpty {
                return "批注都回应过了，审阅还没结束。\n会话：\(session.id)\n"
                    + (backgroundCommand(session) ?? "接着等：调用 reply_and_wait，replies 传空数组。")
            }
            return "用户还在审阅，还没有结论。不要当成已经通过。\n会话：\(session.id)\n文件：\(session.request.paths.joined(separator: "、"))"
                + (session.request.live ? "\n" + (backgroundCommand(session) ?? "没有别的等待时，调用 reply_and_wait 接着等，replies 传空数组。") : "")
        }
        return conclusion(session, result)
    }

    private func string(_ name: String, _ arguments: [String: Any]) throws -> String? {
        guard let value = arguments[name], !(value is NSNull) else { return nil }
        guard let text = value as? String else { throw VermilionError.system("参数 \(name) 要写成文字") }
        return text.isEmpty ? nil : text
    }

    private func absolutePath(_ arguments: [String: Any]) throws -> String {
        guard let path = try string("path", arguments) else { throw VermilionError.system("缺少参数 path") }
        return try absolute(path)
    }

    private func absolute(_ path: String) throws -> String {
        guard path.hasPrefix("/") else { throw VermilionError.system("要写绝对路径：\(path)") }
        return path
    }

    /// 说明里只写 paths；模型写成单个 path 也认。
    private func paths(_ arguments: [String: Any]) throws -> [String] {
        guard let value = arguments["paths"], !(value is NSNull) else {
            guard arguments["path"] != nil else { throw VermilionError.system("缺少参数 paths") }
            return [try absolutePath(arguments)]
        }
        guard let paths = value as? [String], !paths.isEmpty else { throw VermilionError.system("paths 要写成文件路径的列表") }
        return try paths.map(absolute)
    }

    private func background(_ arguments: [String: Any]) throws -> [String] {
        guard let value = arguments["background"], !(value is NSNull) else { return [] }
        guard let ids = value as? [String] else { throw VermilionError.system("background 要写成批注编号的列表") }
        return ids
    }

    private func replies(_ arguments: [String: Any]) throws -> [Reply] {
        guard let value = arguments["replies"], !(value is NSNull) else { return [] }
        guard value is [Any], let data = try? JSONSerialization.data(withJSONObject: value),
              let replies = try? JSONDecoder().decode([Reply].self, from: data) else {
            throw VermilionError.system("replies 的格式不对：每条要有 annotation_id、message，"
                + "以及 status（done、partial、declined、question 之一）")
        }
        return replies
    }

    static let tools: [[String: Any]] = {
        func string(_ description: String) -> [String: Any] { ["type": "string", "description": description] }
        func replySchema(_ description: String) -> [String: Any] {
            [
                "type": "array",
                "description": description,
                "items": [
                    "type": "object",
                    "properties": [
                        "annotation_id": string("批注编号，例如 a1、b2"),
                        "status": ["type": "string", "enum": ["done", "partial", "declined", "question"]],
                        "message": string("一两句话：怎么改的、为什么没改，或者回答用户的问题"),
                    ],
                    "required": ["annotation_id", "status", "message"],
                ] as [String: Any],
            ]
        }
        return [
            [
                "name": "request_review",
                "description": """
                在 Vermilion 应用里打开文件，请用户审阅。Markdown 会排好版，代码、JSON、YAML 等按行显示。会一直等，可能要几十分钟，用户送出批注就返回。\
                一次交付几份文件时，把它们放进同一次请求。\
                等待期间不要修改这些文件，不要重复请求，也不要猜测结果。\
                返回一条命令时，说明改由它在后台等：照它说的运行，命令的输出就是用户的批注。\
                返回「新批注」时，处理完调用 reply_and_wait 回应并接着等，直到返回「审阅结束」。\
                返回「需要修改」时，用户是攒到最后一起给的：重新读取文件，全部改好，\
                再次调用本工具，带上 previous_session_id，并在 replies 里回应每条批注。
                """,
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "paths": [
                            "type": "array", "minItems": 1, "maxItems": SessionRequest.maxFiles,
                            "items": ["type": "string"],
                            "description": "文件的绝对路径，按希望用户阅读的顺序排",
                        ],
                        "note": string("一句话告诉用户重点看什么"),
                        "previous_session_id": string("上一轮的会话 ID"),
                        "replies": replySchema("对上一轮每条批注的回应"),
                    ],
                    "required": ["paths"],
                ],
            ],
            [
                "name": "reply_and_wait",
                "description": """
                把回应显示在用户的批注下面，然后接着等下一条批注。可能几秒就返回，也可能要几十分钟。\
                先按批注把文件改好，再调用。返回「审阅结束」之前，每次处理完都要再调用它，否则用户后面的批注没人收。\
                交给后台分身的批注写进 background，不用等它做完。分身做完后回应自己那条，wait 传 false。
                """,
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "session_id": string("会话 ID"),
                        "replies": replySchema("对做完的每条批注各回一句，会原样显示给用户"),
                        "background": ["type": "array", "items": ["type": "string"],
                                       "description": "交给后台分身、还没做完的批注编号。它们不会重复送来，后面的批注照常送"] as [String: Any],
                        "wait": ["type": "boolean", "description": "默认 true。只交回应、不等下一条时传 false：后台分身回应时，或者已经有别的等待在运行时"],
                    ],
                    "required": ["session_id", "replies"],
                ],
            ],
            [
                "name": "get_review",
                "description": "立即返回某次审阅的结果或状态，不等待。request_review 超时、断开或被取消后，用它取回结果。"
                    + "session_id 和 path 写一个就行。",
                "inputSchema": [
                    "type": "object",
                    "properties": ["session_id": string("会话 ID"), "path": string("文件的绝对路径")],
                ],
            ],
        ]
    }()
}
