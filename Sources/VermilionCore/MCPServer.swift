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
    private let lock = NSLock()                             // 保护输出和下面几个字段
    private var running: [String: Cancellation] = [:]       // 请求 ID -> 取消标记
    private var legacyClient: String?
    private var delivered: [String: Session] = [:]          // 批注已送回、还没有下一轮的会话，替它们继续写心跳
    private var isServing = false

    /// openSession 负责把会话显示到应用里；write 每次收到完整的一行。
    public init(store: SessionStore, openSession: @escaping (Session) throws -> Void, write: @escaping (Data) -> Void) {
        self.store = store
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
                for session in sessions where (try? self.store.heartbeat(session, waiting: false, serving: true)) == nil {
                    self.stopServing { $0.id == session.id }
                }
            }
        }.start()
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
                    return try requestReview(arguments, client: client ?? fallback ?? "MCP", cancellation).map(text)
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

    private func requestReview(_ arguments: [String: Any], client: String, _ cancellation: Cancellation) throws -> String? {
        let session = try store.open(paths: try paths(arguments), client: client,
                                     note: try string("note", arguments),
                                     previousSessionId: try string("previous_session_id", arguments),
                                     replies: try replies(arguments))
        stopServing { $0.id == session.request.previousSessionId || !Set($0.request.paths).isDisjoint(with: session.request.paths) }
        try store.heartbeat(session, waiting: true)
        do { try openSession(session) } catch {
            try? store.heartbeat(session, waiting: false)
            throw error
        }
        guard case .finished(let result) = try ReviewWait.run(session, store: store, staysAfterwards: true, isCancelled: { cancellation.isSet })
        else { return nil }
        keepServing(session, result)
        return ResultText.format(result, resultPath: session.resultURL.path)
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
            return "用户还在审阅，还没有结论。不要当成已经通过。\n会话：\(session.id)\n文件：\(session.request.paths.joined(separator: "、"))"
        }
        keepServing(session, result)
        return ResultText.format(result, resultPath: session.resultURL.path)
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
        return [
            [
                "name": "request_review",
                "description": """
                在朱批应用里打开文件，请用户审阅。Markdown 会排好版，代码、JSON、YAML 等按行显示。会一直等到用户给出结论，可能要几十分钟。\
                一次交付几份文件时，把它们放进同一次请求，用户会一起审完再答复。\
                等待期间不要修改这些文件，不要重复请求，也不要猜测结果。\
                结果是「需要修改」时，先重新读取文件，按批注改好（用户会看着修改过程），\
                再次调用本工具请用户复审，\
                带上 previous_session_id，并在 replies 里回应每条批注。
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
                        "replies": [
                            "type": "array",
                            "description": "对上一轮每条批注的回应",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "annotation_id": string("批注编号，例如 a1、b2"),
                                    "status": ["type": "string", "enum": ["done", "partial", "declined", "question"]],
                                    "message": string("一句话说明怎么改的，或者为什么没改"),
                                ],
                                "required": ["annotation_id", "status", "message"],
                            ],
                        ],
                    ],
                    "required": ["paths"],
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
