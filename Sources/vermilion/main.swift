import Foundation
import VermilionCore

let usage = """
用法：
  vermilion review <文件>... [--note 文字] [--previous 会话ID] [--replies 回应.json] [--wait 秒] [--json]
  vermilion result <会话ID 或文件> [--json]
  vermilion open <文件>
  vermilion wait <会话ID>
  vermilion mcp
  vermilion setup [status | connect | disconnect] [claude | agy | 目录]
  vermilion setup app

review  打开 Vermilion 请用户审阅，一直等到有结论。可以写几份文件，一起审
result  立即取回某次审阅的结果
open    只打开阅读，不等待
wait    等用户在这次审阅里补意见，来了就输出并退出。由 Claude Code 放在后台运行
mcp     作为 MCP 服务运行，由 Claude Code 等工具启动，不用手动运行
setup   查看、接入或撤销 Claude Code 和 AGY，和应用里的「接入命令行工具」是同一回事。不写哪个就是两个都要。
        用 CLAUDE_CONFIG_DIR 另开的 Claude Code 写它的目录，例如 ~/.claude-work。不写时，查看和撤销包括它们，接入不包括
        setup app 只把应用放进 /Applications

退出码：0 有结论，1 运行错误，2 参数错误，3 还没有结论
"""

func fail(_ message: String, code: Int32) -> Never {
    fflush(stdout)
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

/// 选项带值的写在 valued 里，其余当作开关。
func parse(_ arguments: [String], valued: Set<String>, flags: Set<String>) -> (positional: [String], options: [String: String]) {
    var positional: [String] = [], options: [String: String] = [:]
    var index = 0, optionsEnded = false
    while index < arguments.count {
        let argument = arguments[index]
        index += 1
        if optionsEnded || !argument.hasPrefix("--") {
            positional.append(argument)
        } else if argument == "--" {
            optionsEnded = true
        } else if flags.contains(argument) {
            options[argument] = ""
        } else if valued.contains(argument) {
            guard index < arguments.count else { fail("\(argument) 后面缺少内容", code: 2) }
            options[argument] = arguments[index]
            index += 1
        } else {
            fail("不认识的选项：\(argument)\n\n\(usage)", code: 2)
        }
    }
    guard !positional.isEmpty else { fail(usage, code: 2) }
    return (positional, options)
}

func output(_ result: ReviewResult, _ session: Session, json: Bool) throws {
    if json {
        FileHandle.standardOutput.write(try Data(contentsOf: session.resultURL) + Data("\n".utf8))
    } else {
        print(ResultText.format(result, resultPath: session.resultURL.path))
    }
}

func ownBundle() -> URL? {
    let helper = Bundle.main.executableURL?.resolvingSymlinksInPath()
    let bundle = helper?.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return bundle?.pathExtension == "app" ? bundle : nil
}

/// 命令行程序在应用包里时，打开的就是它所在的那一份应用，不会误开别处的旧版本。
func openInApp(_ target: String) throws {
    let process = Process()
    let environment = ProcessInfo.processInfo.environment
    process.executableURL = URL(fileURLWithPath: environment["VERMILION_OPEN"] ?? "/usr/bin/open")
    if let bundle = ownBundle() {
        process.arguments = ["-a", bundle.path, target]
    } else {
        process.arguments = ["-b", "io.github.yezzyyezzy.vermilion", target]
    }
    process.standardOutput = FileHandle.standardError
    do { try process.run() } catch { throw VermilionError.system("打不开 Vermilion：\(error.localizedDescription)") }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw VermilionError.system("打不开 Vermilion，open 的退出码是 \(process.terminationStatus)") }
}

func loadReplies(_ path: String) throws -> [Reply] {
    let data: Data
    do { data = try Data(contentsOf: URL(fileURLWithPath: path)) } catch { throw VermilionError.fileNotFound(path) }
    do { return try JSONDecoder().decode([Reply].self, from: data) } catch {
        fail("回应文件的格式不对：\(path)", code: 2)
    }
}

// 信号处理里只改一个标记，等待循环看到后再收尾。
var interrupted: sig_atomic_t = 0
signal(SIGINT) { _ in interrupted = 1 }
signal(SIGTERM) { _ in interrupted = 1 }
signal(SIGHUP) { _ in interrupted = 1 }

func review(_ arguments: [String]) throws {
    let (files, options) = parse(arguments, valued: ["--note", "--previous", "--replies", "--wait"], flags: ["--json"])
    var timeout: TimeInterval?
    if let raw = options["--wait"] {
        guard let seconds = TimeInterval(raw), seconds >= 0, seconds.isFinite else { fail("--wait 要写秒数", code: 2) }
        timeout = seconds
    }
    let store = SessionStore.standard()
    let session = try store.open(paths: files, client: "vermilion", note: options["--note"],
                                 previousSessionId: options["--previous"],
                                 replies: options["--replies"].map(loadReplies) ?? [],
                                 origin: OriginFinder().find(client: "vermilion"))
    // 先写心跳再打开应用，应用一出来就知道有人在等。
    try store.heartbeat(session, waiting: true)
    do { try openInApp(SessionLink.url(sessionID: session.id).absoluteString) } catch {
        try? store.heartbeat(session, waiting: false)
        throw error
    }
    FileHandle.standardError.write(Data("已打开 Vermilion，等你批完。按 Control-C 停止等待，批注会保留。\n".utf8))

    switch try ReviewWait.run(session, store: store, timeout: timeout, isCancelled: { interrupted != 0 }) {
    case .finished(let result): try output(result, session, json: options["--json"] != nil)
    case .timedOut:
        print("用户还在审阅\n会话：\(session.id)")
        exit(3)
    case .cancelled: fail("已停止等待，批注会保留。\n会话：\(session.id)", code: 130)
    }
}

func mcp() {
    signal(SIGPIPE, SIG_IGN)
    let server = MCPServer(store: .standard(), origin: { OriginFinder().find(client: $0, meta: $1) },
                           standbyCommand: { StandbyCommand.find($0, executable: Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? "") },
                           openSession: { try openInApp(SessionLink.url(sessionID: $0.id).absoluteString) },
                           write: { try? FileHandle.standardOutput.write(contentsOf: $0) })
    // readLine 会一直卡在读上，所以信号另找线程处理：写好「已断开」再退出。
    let sources = [SIGINT, SIGTERM, SIGHUP].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { server.shutDown(); exit(0) }
        source.resume()
        return source
    }
    withExtendedLifetime(sources) {
        while let line = readLine() { server.receive(line: line) }
        server.shutDown()
    }
}

func result(_ arguments: [String]) throws {
    let (targets, options) = parse(arguments, valued: [], flags: ["--json"])
    guard targets.count == 1, let target = targets.first else { fail(usage, code: 2) }
    let store = SessionStore.standard()
    let session: Session
    if SessionStore.normalizedID(target) != nil {
        session = try store.session(id: target)
    } else {
        guard let found = store.latest(path: try resolveRealPath(target)) else { throw VermilionError.sessionNotFound(target) }
        session = found
    }
    guard let result = store.result(session) else {
        print("用户还在审阅\n会话：\(session.id)")
        exit(3)
    }
    try output(result, session, json: options["--json"] != nil)
}

func wait(_ arguments: [String]) throws {
    let (ids, _) = parse(arguments, valued: [], flags: [])
    guard ids.count == 1 else { fail(usage, code: 2) }
    let store = SessionStore.standard(), session = try store.session(id: ids[0])
    guard session.request.live else { fail("这次审阅不是实时的，用 vermilion result 取结果", code: 2) }
    do {
        guard let text = try LiveWait.text(session, store: store, isCancelled: { interrupted != 0 }) else {
            if interrupted != 0 { exit(130) }
            print("已经有另一次等待接手，不用处理，也不用再等。")
            return
        }
        print(text)
    } catch {
        // 多半是沙箱不让写会话文件夹。
        fail("等不了：\(error)\n改为调用 reply_and_wait，replies 传空数组。", code: 1)
    }
}

func open(_ arguments: [String]) throws {
    let (files, _) = parse(arguments, valued: [], flags: [])
    guard files.count == 1, let file = files.first else { fail(usage, code: 2) }
    let path = try resolveRealPath(file)
    _ = try MarkdownFile.load(path)
    try openInApp(path)
}

func setup(_ arguments: [String]) throws {
    guard let bundle = ownBundle() else { fail("要用应用包里的 vermilion 运行，它在 Vermilion.app/Contents/Helpers 里", code: 2) }
    let setup = Setup(bundle: bundle)
    let action = arguments.first ?? "status"
    let names = arguments.dropFirst()
    // 没点名就不去动另开的 Claude Code；撤销要全部撤干净。
    let tools = names.isEmpty ? (action == "connect" ? CLITool.standard : setup.tools) : names.compactMap(setup.tool)
    guard ["status", "connect", "disconnect"].contains(action) || action == "app" && names.isEmpty, names.isEmpty || tools.count == names.count else {
        if let unknown = names.first(where: { setup.tool(named: $0) == nil }), ["status", "connect", "disconnect"].contains(action) {
            fail("找不到 \(unknown)。能写 claude、agy，或者用户文件夹里另开的 Claude Code 的目录（里面有 .claude.json）", code: 2)
        }
        fail(usage, code: 2)
    }
    if action == "status" {
        for tool in tools {
            let status = setup.status(tool)
            print("\(tool.name)：\(status.isInstalled ? "" : "没找到，")\(status.state.summary)")
        }
        return
    }
    let connecting = action != "disconnect"
    // 命令行工具不用退出。只有要换掉的那份 Vermilion 开着时才等。
    while try connecting && setup.appIsOpen() {
        guard isatty(STDIN_FILENO) != 0 else { fail("「应用程序」里的 Vermilion 还开着，退出它再运行一次。", code: 1) }
        print("「应用程序」里的 Vermilion 还开着。退出它以后按回车继续，不想继续就按 Control-C：", terminator: "")
        fflush(stdout)
        guard readLine() != nil else { fail("已取消，什么都没改。", code: 130) }
    }
    if action == "app" {
        for line in try setup.installApp() { print(line) }
        return
    }
    for line in try connecting ? setup.connect(tools) : setup.disconnect(tools) { print("  " + line) }
    if connecting {
        print("\n接好了。新开一个 \(tools.map(\.command).joined(separator: " 或 "))，输入 /mcp，看到 vermilion 已连接就行。")
        print("已经开着的会话不受影响，重新打开后才能用 Vermilion。")
        tools.compactMap(\.note).forEach { print($0) }
    } else {
        print("\n已撤销。应用还在 \(setup.app.path)，不想要就拖进废纸篓。")
        print("批注记录还在 ~/Library/Application Support/Vermilion，要不要删由你决定。")
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    switch arguments.first {
    case "review": try review(Array(arguments.dropFirst()))
    case "result": try result(Array(arguments.dropFirst()))
    case "wait": try wait(Array(arguments.dropFirst()))
    case "open": try open(Array(arguments.dropFirst()))
    case "mcp":
        // 另开的 Claude Code 登记时带着自己的目录，见 Setup。
        if arguments.count == 3, arguments[1] == "--config-dir" { setenv("CLAUDE_CONFIG_DIR", arguments[2], 1) }
        else if arguments.count != 1 { fail(usage, code: 2) }
        mcp()
    case "setup":
        // 等用户按回车时，Control-C 要能直接停下。
        [SIGINT, SIGTERM, SIGHUP].forEach { signal($0, SIG_DFL) }
        try setup(Array(arguments.dropFirst()))
    case "help", "--help", "-h": print(usage)
    default: fail(usage, code: 2)
    }
} catch {
    fail("\(error)", code: 1)
}
