import Foundation

/// 能接入的命令行工具。
public enum CLITool: String, CaseIterable, Sendable {
    case claude, agy

    public var name: String { self == .claude ? "Claude Code" : "AGY" }
    public var command: String { rawValue }
}

public struct RunningProgram: Equatable, Sendable {
    public let name: String
    public let pid: Int32
    public let command: String
}

/// 把朱批接入 Claude Code 和 AGY，或者撤销。设置页和 `vermilion setup` 共用。
///
/// - 只增删朱批自己的内容，写之前先备份。
/// - 先把要改的文件全部读懂、改好、核对过，再动手写。有一个读不懂就停下，什么都不改。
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
    var now = Date()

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

    public func status(_ tool: CLITool) -> Status {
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
            guard isOurs(server) else { return .unreadable("已经有一个叫 vermilion 的服务，但不是朱批") }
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
        CLITool.allCases.filter { !tools.contains($0) }.contains { tool in
            guard let config = try? Config(parts(tool).server) else { return true }
            return config.value["mcpServers"]?[Self.oldName].map(isOurs) ?? false
        }
    }

    // MARK: 正在运行的程序

    /// 命令行工具会自己改写配置，同时改容易互相覆盖，所以要先退出。接入时要换应用，/Applications 里开着的朱批也一样。
    public func running(_ tools: [CLITool], connecting: Bool) throws -> [RunningProgram] {
        let replacesApp = connecting && needsAppCopy
        return try processes().split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, let pid = Int32(parts[0]) else { return nil }
            let command = parts[1].trimmingCharacters(in: .whitespaces)
            let first = (command.split(separator: " ").first.map(String.init) ?? "") as NSString
            let name: String
            if replacesApp && command.hasPrefix(app.path + "/Contents/MacOS/")
                || connecting && command.hasPrefix(oldApp.path + "/Contents/MacOS/") {
                name = "朱批"
            } else if tools.contains(.claude), first.lastPathComponent == "claude"
                        || command.range(of: #"/claude/versions/|/claude-code/[^ ]*(claude|cli\.js)\b"#, options: .regularExpression) != nil {
                // 桌面应用自带一份 Claude Code，在终端里找不到它。
                name = command.contains("/Application Support/Claude/") ? "Claude 桌面应用里的 Claude Code" : CLITool.claude.name
            } else if tools.contains(.agy), first.lastPathComponent == "agy" {
                name = CLITool.agy.name
            } else { return nil }
            return RunningProgram(name: name, pid: pid, command: command)
        }
    }

    // MARK: 接入和撤销

    /// 返回做了什么，一行一件。
    public func connect(_ tools: [CLITool]) throws -> [String] {
        try requireQuit(tools, connecting: true)
        let parts = try tools.map(parts)
        var configs: [Config] = []
        for part in parts {
            var server = try Config(part.server)
            if let old = server.value["mcpServers"]?["vermilion"], !isOurs(old) {
                throw VermilionError.system("\(short(part.server)) 里已经有一个叫 vermilion 的服务，但不是朱批，没有改。")
            }
            if let old = server.value["mcpServers"]?[Self.oldName], isOurs(old) { try server.unregister(Self.oldName) }
            try server.register(Self.name, part.registration)
            var settings = try Config(part.settings)
            try settings.disallow(part.oldRules)
            try settings.allow(part.rules)
            configs += [server, settings]
        }
        // 应用先放好、能应答，再登记。中途停下时，配置里不会留着打不开的服务。
        var done = try placeApp()
        try Self.selfCheck(app)
        for part in parts { done += try placeSkill(part) }
        for config in configs { done += try save(config) }
        done += try removeOldParts(parts, tools)
        if isOldApp, !oldAppIsNeeded(besides: tools) {
            try attempt { try discard(oldApp) }
            done.append("已把旧的 \(oldApp.path) 放进废纸篓")
        }
        return done
    }

    public func disconnect(_ tools: [CLITool]) throws -> [String] {
        try requireQuit(tools, connecting: false)
        let parts = try tools.map(parts)
        var configs: [Config] = []
        for part in parts {
            var server = try Config(part.server)
            for name in [Self.name, Self.oldName] {
                if let old = server.value["mcpServers"]?[name], isOurs(old) { try server.unregister(name) }
            }
            var settings = try Config(part.settings)
            try settings.disallow(part.rules + part.oldRules)
            configs += [server, settings]
        }
        var done: [String] = []
        for config in configs { done += try save(config) }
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

    private func requireQuit(_ tools: [CLITool], connecting: Bool) throws {
        let found = try running(tools, connecting: connecting)
        guard found.isEmpty else {
            let list = found.map { "\($0.name)（进程 \($0.pid)）" }.joined(separator: "、")
            throw VermilionError.system("请先退出：\(list)。它们会自己改写配置，同时改容易互相覆盖。")
        }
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
        guard Set(names).isSuperset(of: ["request_review", "get_review"]) else {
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
    }

    private func parts(_ tool: CLITool) throws -> Parts {
        let folder = bundle.appendingPathComponent("Contents/Resources/integrations")
            .appendingPathComponent(tool == .claude ? "claude-code" : "agy")
        func read(_ name: String) throws -> Data {
            do { return try Data(contentsOf: folder.appendingPathComponent(name)) } catch {
                throw VermilionError.system("这份朱批不完整，缺少 \(name)。请重新编译。")
            }
        }
        func json(_ name: String) throws -> JSONValue { try JSONText(Array(try read(name))).value }
        let skill = "skills/vermilion-review/SKILL.md"
        let server = try json(tool == .claude ? "mcp.json" : "mcp_config.json")["mcpServers"]?["vermilion"]
        guard let server, case .array(let rules)? = try json("settings.json")["permissions"]?["allow"] else {
            throw VermilionError.system("这份朱批不完整，登记内容不对。请重新编译。")
        }
        let (serverFile, settingsFile, skillFile) = tool == .claude
            ? (".claude.json", ".claude/settings.json", ".claude/" + skill)
            : (".gemini/config/mcp_config.json", ".gemini/antigravity-cli/settings.json", ".gemini/config/" + skill)
        return Parts(server: home.appendingPathComponent(serverFile), registration: server,
                     settings: home.appendingPathComponent(settingsFile), rules: rules.compactMap(\.text),
                     skill: home.appendingPathComponent(skillFile), skillText: try read(skill),
                     oldRules: tool == .claude ? ["mcp__zhupi__request_review", "mcp__zhupi__get_review"] : ["mcp(zhupi/*)"],
                     oldSkill: home.appendingPathComponent(tool == .claude ? ".claude" : ".gemini/config")
                         .appendingPathComponent("skills/zhupi-review"))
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

    private func save(_ config: Config) throws -> [String] {
        guard config.isChanged else { return ["不用改 \(short(config.url))"] }
        let manager = FileManager.default
        let now = manager.fileExists(atPath: config.url.path) ? try MarkdownFile.rawData(config.url.path) : nil
        guard now == config.original else {
            throw VermilionError.system("\(short(config.url)) 刚刚被别的程序改过，没有写入。退出命令行工具后再试一次。")
        }
        let note = try config.original == nil ? "新建" : "备份在 \(short(backUp(config.url)))"
        try put(config.data, at: config.url)
        return ["已更新 \(short(config.url))（\(note)）"]
    }

    private func backUp(_ url: URL) throws -> URL {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let copy = URL(fileURLWithPath: "\(url.path).vermilion-backup-\(format.string(from: now))")
        try attempt { try FileManager.default.copyItem(at: url, to: copy) }
        return copy
    }

    private func put(_ data: Data, at url: URL) throws {
        try attempt {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let mode = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions]
        try JSONFile.writeData(data, to: url)
        if let mode { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
    }

    // MARK: 技能

    private func placeSkill(_ part: Parts) throws -> [String] {
        let old = try? Data(contentsOf: part.skill)
        guard old != part.skillText else { return ["不用改 \(short(part.skill))"] }
        if old != nil { _ = try backUp(part.skill) }
        try put(part.skillText, at: part.skill)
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
                return ["留下了 \(short(folder))，里面还有不是朱批放的文件"]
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
        try requireQuit([], connecting: true)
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
                throw VermilionError.system("\(app.path) 已经存在，但不是朱批，没有动它。")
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
