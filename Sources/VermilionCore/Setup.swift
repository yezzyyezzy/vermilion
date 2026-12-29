import Foundation

/// 能接入的命令行工具。
public enum CLITool: Hashable, Sendable {
    case claude, agy
    /// 用 CLAUDE_CONFIG_DIR 另开的一份 Claude Code，和默认的那份各有各的配置。值是用户文件夹里的目录名，例如 .claude-work。
    case claudeCopy(String)

    /// 总是列出来的两个。另开的那些见 `Setup.tools`。
    public static let standard: [CLITool] = [.claude, .agy]

    public var isCopy: Bool { if case .claudeCopy = self { return true } else { return false } }

    public var name: String {
        switch self {
        case .claude: return "Claude Code"
        case .agy: return "AGY"
        case .claudeCopy(let folder): return "Claude Code（~/\(folder)）"
        }
    }

    /// 接好以后还要说的。启动时带了 --strict-mcp-config 的话，它不看自己目录里的登记（2.1.358 上实测，插件也一样），要用 --mcp-config 再指一次。
    public var note: String? {
        guard case .claudeCopy(let folder) = self else { return nil }
        return "如果 /mcp 里没有 vermilion，看看启动它的命令有没有带 --strict-mcp-config。有的话，在后面加上 --mcp-config=\"$HOME/\(folder)/.claude.json\"，等号不能换成空格。"
    }

    /// 接好以后让用户打开哪个。另开的那份怎么启动由用户自己定，只能说是哪个目录的。
    public var command: String {
        switch self {
        case .claude: return "claude"
        case .agy: return "agy"
        case .claudeCopy(let folder): return "用 ~/\(folder) 的 Claude Code"
        }
    }
}

/// 把 Vermilion 接入 Claude Code 和 AGY，或者撤销。设置页和 `vermilion setup` 共用。
///
/// - 只增删 Vermilion 自己的内容，写之前先备份。
/// - 先把要改的文件全部读懂、改好、核对过，再动手写。有一个读不懂就停下，什么都不改。
/// - 命令行工具开着也能改。每个文件都在写的前一刻重新读，写完再看一遍，见 `change`。
/// - 配置里写的是 /Applications 里的固定路径，换新版应用时不用重新登记。技能说明是复制出去的，
///   新版改了说明时，状态会变成「需要更新」。
/// - 应用原来叫 Zhupi。接入时把那时的登记、许可、技能和应用换成现在的，撤销时也一起去掉。
public struct Setup {
    public enum State: Equatable, Sendable {
        case off
        case on
        /// 接入过，但少了几项，或者说明是旧版。再接入一次就好。
        case stale
        case unreadable(String)

        public var summary: String {
            switch self {
            case .off: return "未接入"
            case .on: return "已接入"
            case .stale: return "需要更新"
            case .unreadable(let reason): return reason
            }
        }
    }

    public struct Status: Equatable, Sendable {
        public let isInstalled: Bool
        public let state: State
    }

    let home: URL
    /// 正在运行的这一份应用，登记内容和技能从它里面拿。
    let bundle: URL
    /// 接入以后一直用的那一份。
    public let app: URL
    /// 列出进程，每行是进程号和命令。
    var processes: () throws -> String
    /// 旧应用扔到哪里。Mac 上是废纸篓，还能找回来。
    var discard: (URL) throws -> Void = { url in
        #if os(macOS)
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        #else
        try FileManager.default.removeItem(at: url)
        #endif
    }
    /// 写完配置以后，等多久再看一遍，单位是微秒。
    var pause: UInt32 = 700_000

    private static let name = "vermilion", oldName = "zhupi"
    private var oldApp: URL { app.deletingLastPathComponent().appendingPathComponent("Zhupi.app") }

    public init(bundle: URL) {
        let environment = ProcessInfo.processInfo.environment   // 只有测试会设这两个
        self.init(home: URL(fileURLWithPath: environment["HOME"] ?? NSHomeDirectory()), bundle: bundle,
                  app: URL(fileURLWithPath: environment["VERMILION_APPLICATIONS"] ?? "/Applications").appendingPathComponent("Vermilion.app"),
                  processes: { try Self.run("/bin/ps", ["-axo", "pid=,command="]).output })
    }

    init(home: URL, bundle: URL, app: URL, processes: @escaping () throws -> String) {
        self.home = home
        self.bundle = bundle
        self.app = app
        self.processes = processes
    }

    // MARK: 状态

    /// 标准的两个，加上在用户文件夹里找到的另开的 Claude Code。
    public var tools: [CLITool] { CLITool.standard + claudeCopies() }

    /// CLAUDE_CONFIG_DIR 指到别处时，Claude Code 把 .claude.json 也放进那个目录，凭这个认。
    private func claudeCopies() -> [CLITool] {
        let manager = FileManager.default
        var seen: Set = [(try? resolveRealPath(home.appendingPathComponent(".claude").path)) ?? ""]
        return ((try? manager.contentsOfDirectory(atPath: home.path)) ?? []).sorted().filter { name in
            let folder = home.appendingPathComponent(name)
            return name.hasPrefix(".") && name != ".claude"
                && manager.fileExists(atPath: folder.appendingPathComponent(".claude.json").path)
                && ["settings.json", "projects"].contains { manager.fileExists(atPath: folder.appendingPathComponent($0).path) }
                && seen.insert((try? resolveRealPath(folder.path)) ?? folder.path).inserted      // 链到同一处的只算一个
        }.map { .claudeCopy($0) }
    }

    /// 命令行里写的 claude、agy，或者另开的那份的目录：.claude-work、~/.claude-work、绝对路径都行。
    public func tool(named raw: String) -> CLITool? {
        if let known = CLITool.standard.first(where: { $0.command == raw }) { return known }
        var path = raw
        for prefix in ["~/", home.path + "/"] where path.hasPrefix(prefix) { path.removeFirst(prefix.count) }
        while path.hasSuffix("/") { path.removeLast() }
        return tools.first { $0 == .claudeCopy(path) }
    }

    public func status(_ tool: CLITool) -> Status {
        if tool.isCopy { return Status(isInstalled: true, state: state(tool)) }      // 有它的目录才会列出来
        // 从程序坞打开的应用拿不到终端里的 PATH，所以看常见的安装位置和它留下的文件夹。
        let places = ["\(home.path)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"].map { "\($0)/\(tool.command)" }
        let traces = tool == .claude ? [".claude.json", ".claude"] : [".gemini/antigravity-cli"]
        let found = (places + traces.map { home.appendingPathComponent($0).path }).contains(where: FileManager.default.fileExists)
        return Status(isInstalled: found, state: state(tool))
    }

    private func state(_ tool: CLITool) -> State {
        do {
            let part = try parts(tool)
            let servers = try Config(part.server).value["mcpServers"]
            let hasOld = servers?[Self.oldName].map(isOurs) ?? false
            guard let server = servers?[Self.name] else { return hasOld ? .stale : .off }
            guard isOurs(server) else { return .unreadable("已经有一个叫 vermilion 的服务，但不是这个应用登记的") }
            let allowed = try Config(part.settings).rules
            let skill = try? Data(contentsOf: part.skill)
            return !hasOld && server == part.registration && part.rules.allSatisfy(allowed.contains)
                && skill == part.skillText ? .on : .stale
        } catch { return .unreadable("\(error)") }
    }

    /// 正在运行的和 /Applications 里的不是同一份内容。
    public var needsAppCopy: Bool { bundle.standardizedFileURL != app.standardizedFileURL && !sameContents(bundle, app) }

    /// 接入时会改的地方，给用户在点头之前看。
    public func plan(_ tools: [CLITool]) throws -> [String] {
        try (needsAppCopy ? [app.path] : []) + tools.flatMap { tool in
            let part = try parts(tool)
            return [part.server, part.settings, part.skill].map(short)
                + (isFolder(part.oldSkill) ? ["删除旧的 \(short(part.oldSkill))"] : [])
        } + (isOldApp && !oldAppIsNeeded(besides: tools) ? ["把旧的 \(oldApp.path) 放进废纸篓"] : [])
    }

    private var isOldApp: Bool { identifier(oldApp).contains("local.zhupi.app") }

    private func identifier(_ app: URL) -> String {
        (try? String(contentsOf: app.appendingPathComponent("Contents/Info.plist"), encoding: .utf8)) ?? ""
    }

    /// 没有一起换过来的工具还登记着旧应用时，旧应用要留着。看不懂配置时也留着。
    private func oldAppIsNeeded(besides tools: [CLITool]) -> Bool {
        self.tools.filter { !tools.contains($0) }.contains { tool in
            guard let config = try? Config(parts(tool).server) else { return true }
            return config.value["mcpServers"]?[Self.oldName].map(isOurs) ?? false
        }
    }

    // MARK: 正在运行的程序

    /// 要换掉的那份 Vermilion 还开着。命令行工具不用退出，它们启动的 `vermilion mcp` 会继续用已经读进内存的旧程序。
    public func appIsOpen() throws -> Bool {
        try needsAppCopy && isRunning(app.path + "/Contents/MacOS/")
    }

    private func isRunning(_ prefix: String) throws -> Bool {
        try processes().split(separator: "\n").contains { line in
            line.drop { $0 == " " }.drop { $0.isNumber }.drop { $0 == " " }.hasPrefix(prefix)
        }
    }

    private func requireAppClosed() throws {
        guard try !appIsOpen() else { throw VermilionError.system("「应用程序」里的 Vermilion 还开着，退出它再试一次。") }
    }

    // MARK: 接入和撤销

    /// 返回做了什么，一行一件。
    public func connect(_ tools: [CLITool]) throws -> [String] {
        try requireAppClosed()
        let parts = try tools.map(parts)
        let edits = parts.flatMap { part in
            [Edit(url: part.server, isLocked: part.isLocked) { config in
                if let old = config.value["mcpServers"]?[Self.name], !isOurs(old) {
                    throw VermilionError.system("\(short(part.server)) 里已经有一个叫 vermilion 的服务，但不是这个应用登记的，没有改。")
                }
                if let old = config.value["mcpServers"]?[Self.oldName], isOurs(old) { try config.unregister(Self.oldName) }
                try config.register(Self.name, part.registration)
            }, Edit(url: part.settings, isLocked: part.isLocked) { config in
                try config.disallow(part.oldRules)
                try config.allow(part.rules)
            }]
        }
        try rehearse(edits)
        // 应用先放好、能应答，再登记。中途停下时，配置里不会留着打不开的服务。
        var done = try placeApp()
        try Self.selfCheck(app)
        for part in parts { done += try placeSkill(part) }
        done += try change(edits)
        done += try removeOldParts(parts, tools)
        if isOldApp, !oldAppIsNeeded(besides: tools) {
            // 还开着的会话在用旧应用，拿走它们就打不开了。
            guard try !isRunning(oldApp.path + "/") else {
                return done + ["旧的 \(oldApp.path) 还有会话在用，先留着，以后可以自己拖进废纸篓"]
            }
            try attempt { try discard(oldApp) }
            done.append("已把旧的 \(oldApp.path) 放进废纸篓")
        }
        return done
    }

    public func disconnect(_ tools: [CLITool]) throws -> [String] {
        let parts = try tools.map(parts)
        let edits = parts.flatMap { part in
            [Edit(url: part.server, isLocked: part.isLocked) { config in
                for name in [Self.name, Self.oldName] {
                    if let old = config.value["mcpServers"]?[name], isOurs(old) { try config.unregister(name) }
                }
            }, Edit(url: part.settings, isLocked: part.isLocked) { try $0.disallow(part.rules + part.oldRules) }]
        }
        try rehearse(edits)
        var done = try change(edits)
        for part in parts { done += try removeSkill(part.skill.deletingLastPathComponent()) }
        if tools.contains(.agy) { done += try removeCache(Self.name) }
        return try done + removeOldParts(parts, tools)
    }

    private func removeOldParts(_ parts: [Parts], _ tools: [CLITool]) throws -> [String] {
        try parts.flatMap { try removeSkill($0.oldSkill) } + (tools.contains(.agy) ? removeCache(Self.oldName) : [])
    }

    /// AGY 自己记下的工具说明。
    private func removeCache(_ name: String) throws -> [String] {
        let cache = home.appendingPathComponent(".gemini/antigravity-cli/mcp/\(name)")
        guard isFolder(cache) else { return [] }
        try attempt { try FileManager.default.removeItem(at: cache) }
        return ["已删除 \(short(cache))"]
    }

    // MARK: 自检

    /// 像命令行工具那样启动 `vermilion mcp`，问它有哪些工具。没答对就抛错。
    public static func selfCheck(_ app: URL) throws {
        let asks = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"setup","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        ]
        let helper = app.appendingPathComponent("Contents/Helpers/vermilion")
        let answer = try run(helper.path, ["mcp"], input: asks.joined(separator: "\n") + "\n").output
        let names = answer.split(separator: "\n").compactMap { try? JSONText(Array($0.utf8)).value }
            .flatMap { reply -> [String] in
                guard case .array(let tools)? = reply["result"]?["tools"] else { return [] }
                return tools.compactMap { $0["name"]?.text }
            }
        guard Set(names).isSuperset(of: ["request_review", "reply_and_wait", "get_review"]) else {
            throw VermilionError.system("自检没过：vermilion mcp 没有列出审阅工具。它的输出：\(answer.prefix(300))")
        }
    }

    /// 最多等 15 秒。输出都很短，不会把管道写满。
    static func run(_ program: String, _ arguments: [String], input: String = "") throws -> (output: String, status: Int32) {
        let process = Process(), into = Pipe(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.standardInput = into
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw VermilionError.system("运行不了 \(program)：\(error.localizedDescription)") }
        let timer = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timer)
        defer { timer.cancel() }
        signal(SIGPIPE, SIG_IGN)
        try? into.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try? into.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(decoding: data, as: UTF8.self), process.terminationStatus)
    }

    // MARK: 每个工具改哪里

    private struct Parts {
        let server: URL, registration: JSONValue
        let settings: URL, rules: [String]
        let skill: URL, skillText: Data
        let oldRules: [String], oldSkill: URL
        /// Claude Code 改自己的配置时用锁，见 `withLock`。AGY 没有。
        let isLocked: Bool
    }

    private func parts(_ tool: CLITool) throws -> Parts {
        let folder = bundle.appendingPathComponent("Contents/Resources/integrations")
            .appendingPathComponent(tool == .agy ? "agy" : "claude-code")
        func read(_ name: String) throws -> Data {
            do { return try Data(contentsOf: folder.appendingPathComponent(name)) } catch {
                throw VermilionError.system("这份 Vermilion 不完整，缺少 \(name)。请重新编译。")
            }
        }
        func json(_ name: String) throws -> JSONValue { try JSONText(Array(try read(name))).value }
        let skill = "skills/vermilion-review/SKILL.md"
        let server = try json(tool == .agy ? "mcp_config.json" : "mcp.json")["mcpServers"]?["vermilion"]
        guard var server, case .array(let rules)? = try json("settings.json")["permissions"]?["allow"] else {
            throw VermilionError.system("这份 Vermilion 不完整，登记内容不对。请重新编译。")
        }
        if case .claudeCopy(let folder) = tool {
            // 启动它的脚本可能会清掉 CLAUDE_CONFIG_DIR，服务就不知道自己是哪一份的，所以写进登记里。
            server = server.setting(["args"], to: .array(["mcp", "--config-dir", home.appendingPathComponent(folder).path].map(JSONValue.string)))
        }
        let serverFile: String, settingsFile: String, skillFolder: String
        switch tool {
        case .claude: (serverFile, settingsFile, skillFolder) = (".claude.json", ".claude/settings.json", ".claude")
        case .agy: (serverFile, settingsFile, skillFolder) = (".gemini/config/mcp_config.json", ".gemini/antigravity-cli/settings.json", ".gemini/config")
        case .claudeCopy(let folder): (serverFile, settingsFile, skillFolder) = (folder + "/.claude.json", folder + "/settings.json", folder)
        }
        return Parts(server: home.appendingPathComponent(serverFile), registration: server,
                     settings: home.appendingPathComponent(settingsFile), rules: rules.compactMap(\.text),
                     skill: home.appendingPathComponent(skillFolder).appendingPathComponent(skill), skillText: try read(skill),
                     oldRules: tool == .agy ? ["mcp(zhupi/*)"] : ["mcp__zhupi__request_review", "mcp__zhupi__get_review"],
                     oldSkill: home.appendingPathComponent(skillFolder)
                         .appendingPathComponent("skills/zhupi-review"),
                     isLocked: tool != .agy)
    }

    private func isOurs(_ server: JSONValue) -> Bool {
        let command = server["command"]?.text ?? ""
        return ["/Vermilion.app/Contents/Helpers/vermilion", "/Zhupi.app/Contents/Helpers/zhupi"].contains(where: command.hasSuffix)
    }

    private func short(_ url: URL) -> String {
        url.path.hasPrefix(home.path + "/") ? "~" + url.path.dropFirst(home.path.count) : url.path
    }

    private func attempt<T>(_ work: () throws -> T) throws -> T {
        do { return try work() } catch let error as VermilionError { throw error } catch {
            throw VermilionError.system(error.localizedDescription)
        }
    }

    // MARK: 配置文件

    private struct Config {
        let url: URL
        private let bom: [UInt8]
        let original: Data?
        private var text: JSONText
        private let start: [UInt8]
        private var expected: JSONValue

        var value: JSONValue { text.value }
        var isChanged: Bool { text.bytes != start }
        var data: Data { Data(bom + text.bytes) }

        init(_ url: URL) throws {
            // 配置可能是软链接，改它指向的那份。
            self.url = (try? resolveRealPath(url.path)).map { URL(fileURLWithPath: $0) } ?? url
            original = FileManager.default.fileExists(atPath: self.url.path) ? try MarkdownFile.rawData(self.url.path) : nil
            var bytes = [UInt8](original ?? Data())
            bom = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? [0xEF, 0xBB, 0xBF] : []
            bytes.removeFirst(bom.count)
            if bytes.allSatisfy({ [32, 9, 10, 13].contains($0) }) { bytes = Array("{}\n".utf8) }
            do { text = try JSONText(bytes) } catch { throw VermilionError.system("\(url.path) \(error)，没有改。") }
            start = bytes
            expected = text.value
            guard case .object = text.value else { throw odd() }
        }

        private func odd() -> VermilionError { .system("\(url.path) 的内容和预想的不一样，没有改。") }

        /// 每改一步都核对：除了这一处，其余和原来一样。
        private mutating func check(_ next: JSONValue) throws {
            guard text.value == next else { throw VermilionError.system("\(url.path) 改完核对不上，没有写入。") }
            expected = next
        }

        mutating func register(_ name: String, _ server: JSONValue) throws {
            guard value["mcpServers"]?[name] != server else { return }
            if let servers = value["mcpServers"] { guard case .object = servers else { throw odd() } }
            let path = ["mcpServers", name]
            try text.set(path, to: server)
            try check(expected.setting(path[...], to: server))
        }

        mutating func unregister(_ name: String) throws {
            guard case .object(var servers)? = value["mcpServers"] else { return }
            try text.removeMember(name, from: ["mcpServers"])
            if let index = servers.lastIndex(where: { $0.key == name }) { servers.remove(at: index) }
            try check(expected.setting(["mcpServers"], to: .object(servers)))
        }

        var rules: [String] {
            guard case .array(let rules)? = value["permissions"]?["allow"] else { return [] }
            return rules.compactMap(\.text)
        }

        private func allowed() throws -> [JSONValue]? {
            guard let permissions = value["permissions"] else { return nil }
            guard case .object = permissions else { throw odd() }
            guard let allow = permissions["allow"] else { return nil }
            guard case .array(let rules) = allow else { throw odd() }
            return rules
        }

        mutating func allow(_ rules: [String]) throws {
            for rule in rules {
                let old = try allowed() ?? []
                guard !old.contains(where: { $0.text == rule }) else { continue }
                try text.append(.string(rule), to: ["permissions", "allow"])
                try check(expected.setting(["permissions", "allow"], to: .array(old + [.string(rule)])))
            }
        }

        mutating func disallow(_ rules: [String]) throws {
            for rule in rules {
                guard let old = try allowed(), old.contains(.string(rule)) else { continue }
                try text.removeElements(.string(rule), from: ["permissions", "allow"])
                try check(expected.setting(["permissions", "allow"], to: .array(old.filter { $0 != .string(rule) })))
            }
        }
    }

    // MARK: 和正在运行的命令行工具一起改

    private struct Edit {
        let url: URL
        let isLocked: Bool
        let apply: (inout Config) throws -> Void
    }

    /// 只在内存里改一遍，确认每个文件都读得懂、改得动。
    private func rehearse(_ edits: [Edit]) throws {
        for edit in edits {
            var config = try Config(edit.url)
            try edit.apply(&config)
        }
    }

    /// 两个工具都是在用户改设置、信任文件夹这类时候才写配置，都用改名的办法整份换掉，所以不会读到半个文件，
    /// 要防的只有「它读了旧的，我写了，它又把旧的写回来」和反过来。
    /// - 反过来不会发生：读、改、写在同一刻做完，写之前再比一次。Claude Code 的文件还会先拿到它的锁。
    /// - 它把旧的写回来：写完过一会儿再看，Vermilion 的内容不在了就重新来，最多三遍。
    private func change(_ edits: [Edit]) throws -> [String] {
        var done: [String] = []
        for edit in edits { done.append(try save(edit) ?? "不用改 \(short(edit.url))") }
        for round in 1...3 {
            usleep(pause)
            let lost = try edits.filter { edit in
                var config = try Config(edit.url)
                try edit.apply(&config)
                return config.isChanged
            }
            if lost.isEmpty { return done }
            guard round < 3 else { break }
            for edit in lost { _ = try save(edit) }
        }
        throw VermilionError.system("命令行工具正在改自己的配置，Vermilion 的内容被它换掉了。过几秒再点一次。")
    }

    /// 返回 nil 表示已经是想要的样子。
    private func save(_ edit: Edit) throws -> String? {
        try attempt {
            try FileManager.default.createDirectory(at: edit.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        for _ in 1...20 {
            let line: String?? = try withLock(edit) {
                var config = try Config(edit.url)
                try edit.apply(&config)
                guard config.isChanged else { return .some(nil) }
                let note = try config.original == nil ? "新建" : "备份在 \(short(backUp(config)))"
                guard try put(config.data, at: config.url, replacing: config.original) else { return .none }
                return "已更新 \(short(edit.url))（\(note)）"
            }
            if let line { return line }
            usleep(50_000)   // 刚好被别人改了，重新读
        }
        throw VermilionError.system("\(short(edit.url)) 一直有别的程序在改，没有写入。过几秒再点一次。")
    }

    /// Claude Code 改配置前会建一个 `<文件>.lock` 文件夹，改完删掉。照它的规矩来，它就会等。
    /// 超过 10 秒没更新的锁，是崩溃留下的，它自己也这样判断。
    private func withLock<T>(_ edit: Edit, _ body: () throws -> T) throws -> T {
        guard edit.isLocked else { return try body() }
        let lock = edit.url.path + ".lock"
        let deadline = Date().addingTimeInterval(15)
        while mkdir(lock, 0o777) != 0 {
            guard errno == EEXIST else { throw VermilionError.system("写不了 \(short(edit.url))：\(String(cString: strerror(errno)))") }
            let made = (try? FileManager.default.attributesOfItem(atPath: lock))?[.modificationDate] as? Date
            if let made, abs(made.timeIntervalSinceNow) > 10 { rmdir(lock) }
            guard Date() < deadline else { throw VermilionError.system("Claude Code 正在改自己的配置，过几秒再点一次。") }
            usleep(50_000)
        }
        defer { rmdir(lock) }
        return try body()
    }

    /// 备份的是刚才读到的内容。
    private func backUp(_ config: Config) throws -> URL {
        let copy = backupURL(config.url)
        let mode = try? FileManager.default.attributesOfItem(atPath: config.url.path)[.posixPermissions]
        try JSONFile.writeData(config.original ?? Data(), to: copy)
        if let mode { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: copy.path) }
        return copy
    }

    private func backupURL(_ url: URL) -> URL {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return URL(fileURLWithPath: "\(url.path).vermilion-backup-\(format.string(from: Date()))")
    }

    /// 内容还是 old 时才换成 data，权限不变。返回 false 表示已经被别人改过，没有写。
    private func put(_ data: Data, at url: URL, replacing old: Data?) throws -> Bool {
        let mode = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber
        return try JSONFile.writeData(data, to: url, mode: mode?.intValue ?? 0o600) {
            (try? Data(contentsOf: url)) == old
        }
    }

    // MARK: 技能

    private func placeSkill(_ part: Parts) throws -> [String] {
        let old = try? Data(contentsOf: part.skill)
        guard old != part.skillText else { return ["不用改 \(short(part.skill))"] }
        try attempt {
            if old != nil { try FileManager.default.copyItem(at: part.skill, to: backupURL(part.skill)) }
            try FileManager.default.createDirectory(at: part.skill.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        guard try put(part.skillText, at: part.skill, replacing: old) else {
            throw VermilionError.system("\(short(part.skill)) 刚被别的程序改过，没有写入。再点一次。")
        }
        return ["已放好 \(short(part.skill))"]
    }

    private func removeSkill(_ folder: URL) throws -> [String] {
        guard isFolder(folder) else { return [] }
        return try attempt {
            let manager = FileManager.default
            for name in try manager.contentsOfDirectory(atPath: folder.path)
            where name == "SKILL.md" || name.hasPrefix("SKILL.md.vermilion-backup-")
                || name.hasPrefix("SKILL.md.zhupi-backup-") {
                try manager.removeItem(at: folder.appendingPathComponent(name))
            }
            guard try manager.contentsOfDirectory(atPath: folder.path).isEmpty else {
                return ["留下了 \(short(folder))，里面还有不是 Vermilion 放的文件"]
            }
            try manager.removeItem(at: folder)
            return ["已删除 \(short(folder))"]
        }
    }

    private func isFolder(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory
    }

    // MARK: 应用

    /// 放进 /Applications。返回做了什么。
    public func installApp() throws -> [String] {
        try requireAppClosed()
        let done = try placeApp()
        try Self.selfCheck(app)
        return done
    }

    private func placeApp() throws -> [String] {
        guard needsAppCopy else { return ["不用改 \(app.path)"] }
        let manager = FileManager.default
        let exists = manager.fileExists(atPath: app.path)
        if exists {
            guard identifier(app).contains("io.github.yezzyyezzy.vermilion") else {
                throw VermilionError.system("\(app.path) 已经存在，但不是这个应用，没有动它。")
            }
        }
        return try attempt {
            // 先在旁边放好、核对过，再换过去。
            let work = app.deletingLastPathComponent().appendingPathComponent(".vermilion-\(UUID().uuidString)")
            try manager.createDirectory(at: work, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: work) }
            let fresh = work.appendingPathComponent("Vermilion.app"), old = work.appendingPathComponent("old.app")
            try manager.copyItem(at: bundle, to: fresh)
            #if os(macOS)
            guard try Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", fresh.path]).status == 0 else {
                throw VermilionError.system("应用的签名核对没过，请重新编译。")
            }
            #endif
            if exists { try manager.moveItem(at: app, to: old) }
            do { try manager.moveItem(at: fresh, to: app) } catch {
                if exists { try? manager.moveItem(at: old, to: app) }
                throw error
            }
            return ["已放好 \(app.path)"]
        }
    }

    private func sameContents(_ a: URL, _ b: URL) -> Bool {
        let manager = FileManager.default
        guard let files = try? manager.subpathsOfDirectory(atPath: a.path).sorted(),
              files == (try? manager.subpathsOfDirectory(atPath: b.path).sorted()) else { return false }
        return files.allSatisfy { manager.contentsEqual(atPath: a.appendingPathComponent($0).path, andPath: b.appendingPathComponent($0).path) }
    }
}
