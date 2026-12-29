import Foundation
import Testing
@testable import VermilionCore

/// 全部在临时文件夹里，用假的用户文件夹、假的进程列表和假的应用。登记内容用仓库里真的那份。
private final class Desk {
    let box: Sandbox
    var programs = ""
    var home: URL { box.root.appendingPathComponent("home") }
    var bundle: URL { box.root.appendingPathComponent("代码 目录/build/Vermilion.app") }
    var app: URL { box.root.appendingPathComponent("Applications/Vermilion.app") }
    var setup: Setup {
        var setup = Setup(home: home, bundle: bundle, app: app, processes: { self.programs })
        setup.pause = 50_000
        return setup
    }

    static let files = [".claude.json", ".claude/settings.json", ".gemini/config/mcp_config.json", ".gemini/antigravity-cli/settings.json"]
    static let skills = [".claude/skills/vermilion-review", ".gemini/config/skills/vermilion-review"]

    init() throws {
        box = try Sandbox()
        for folder in ["home", "Applications", "代码 目录/build/Vermilion.app/Contents/Resources"] {
            try FileManager.default.createDirectory(at: box.root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: #filePath).appendingPathComponent("../../../integrations").standardized,
                                         to: bundle.appendingPathComponent("Contents/Resources/integrations"))
        try write("代码 目录/build/Vermilion.app/Contents/MacOS/Vermilion", "#!/bin/sh\n")
        try info(version: "1")
        try helper("""
            while read -r line; do case "$line" in *tools/list*)
            echo '{"id":2,"result":{"tools":[{"name":"request_review"},{"name":"reply_and_wait"},{"name":"get_review"}]}}';; esac; done
            """)
    }

    func helper(_ script: String) throws {
        let path = try write("代码 目录/build/Vermilion.app/Contents/Helpers/vermilion", "#!/bin/sh\n" + script + "\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        try sign()
    }

    func info(version: String) throws {
        try write("代码 目录/build/Vermilion.app/Contents/Info.plist", """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>io.github.yezzyyezzy.vermilion</string>
            <key>CFBundleExecutable</key><string>Vermilion</string>
            <key>CFBundlePackageType</key><string>APPL</string>
            <key>CFBundleVersion</key><string>\(version)</string>
            </dict></plist>
            """)
    }

    /// 在 Mac 上，安装前会核对签名，所以假应用也要像 build-app.sh 那样签好。
    func sign() throws {
        #if os(macOS)
        for path in [bundle.path + "/Contents/Helpers/vermilion", bundle.path] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            process.arguments = ["--force", "--sign", "-", path]
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw VermilionError.system("假应用签不了名：\(path)") }
        }
        #endif
    }

    @discardableResult func write(_ name: String, _ text: String) throws -> String { try box.write(name, text) }
    @discardableResult func put(_ name: String, _ text: String) throws -> String { try box.write("home/" + name, text) }
    func read(_ name: String) -> String? { (try? Data(contentsOf: home.appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) } }

    func snapshot() -> [String: Data] {
        var all: [String: Data] = [:]
        for name in (try? FileManager.default.subpathsOfDirectory(atPath: home.path)) ?? [] {
            all[name] = try? Data(contentsOf: home.appendingPathComponent(name))
        }
        return all
    }

    func mode(_ name: String) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(name).path))?[.posixPermissions] as? NSNumber)?.intValue
    }
}

@Suite struct SetupTests {
    @Test func connectsFromNothingAndAgainWithoutChange() throws {
        let desk = try Desk()
        #expect(desk.setup.status(.claude) == .init(isInstalled: false, state: .off))
        _ = try desk.setup.connect(CLITool.standard)
        for tool in CLITool.standard { #expect(desk.setup.status(tool) == .init(isInstalled: true, state: .on)) }
        #expect(desk.read(".claude.json") == """
            {
              "mcpServers": {
                "vermilion": {
                  "type": "stdio",
                  "command": "/Applications/Vermilion.app/Contents/Helpers/vermilion",
                  "args": [
                    "mcp"
                  ],
                  "timeout": 86400000
                }
              }
            }

            """)
        #expect(desk.mode(".claude.json") == 0o600)
        #expect(!desk.setup.needsAppCopy)

        let before = desk.snapshot()
        let again = try desk.setup.connect(CLITool.standard)
        #expect(again.allSatisfy { $0.hasPrefix("不用改") })
        #expect(desk.snapshot() == before)

        _ = try desk.setup.disconnect(CLITool.standard)
        for tool in CLITool.standard { #expect(desk.setup.status(tool).state == .off) }
        for skill in Desk.skills { #expect(desk.read(skill + "/SKILL.md") == nil) }
        _ = try desk.setup.disconnect(CLITool.standard)
    }

    /// 用 CLAUDE_CONFIG_DIR 另开的 Claude Code：找得到，各接各的，互不影响。
    @Test func claudeWithItsOwnConfigFolder() throws {
        let desk = try Desk(), copy = CLITool.claudeCopy(".claude-work")
        #expect(desk.setup.tools == CLITool.standard)
        try desk.put(".claude-work/.claude.json", #"{"n": 1}"#)
        #expect(desk.setup.tools == CLITool.standard)                          // 只有这一个文件还认不准
        try desk.put(".claude-work/settings.json", #"{"theme": "dark"}"#)
        try desk.put(".other/settings.json", "{}")
        try desk.put(".claude/.claude.json", "{}")
        try FileManager.default.createSymbolicLink(at: desk.home.appendingPathComponent(".link"), withDestinationURL: desk.home.appendingPathComponent(".claude"))
        #expect(desk.setup.tools == CLITool.standard + [copy])
        for name in [".claude-work", "~/.claude-work/", desk.home.path + "/.claude-work"] { #expect(desk.setup.tool(named: name) == copy) }
        #expect(desk.setup.tool(named: "claude") == .claude && desk.setup.tool(named: "~/.other") == nil)

        _ = try desk.setup.connect(CLITool.standard)
        #expect(desk.setup.status(copy) == .init(isInstalled: true, state: .off) && desk.read(".claude-work/.claude.json") == #"{"n": 1}"#)
        #expect(try desk.setup.plan([copy]) == ["~/.claude-work/.claude.json", "~/.claude-work/settings.json", "~/.claude-work/skills/vermilion-review/SKILL.md"])
        let main = desk.read(".claude.json")
        _ = try desk.setup.connect([copy])
        #expect(desk.setup.status(copy).state == .on && desk.read(".claude.json") == main)
        let args = try JSONText(Array(Data((desk.read(".claude-work/.claude.json") ?? "").utf8))).value["mcpServers"]?["vermilion"]?["args"]
        #expect(args == .array(["mcp", "--config-dir", desk.home.path + "/.claude-work"].map(JSONValue.string)))
        #expect(desk.read(".claude-work/skills/vermilion-review/SKILL.md") == desk.read(".claude/skills/vermilion-review/SKILL.md"))
        #expect(desk.read(".claude-work/settings.json")?.contains("mcp__vermilion__reply_and_wait") == true)
        // 后台等待的命令也认它自己的许可。
        let session = try desk.box.store.open(path: try desk.write("a.md", "甲\n"), client: "claude-code")
        #expect(StandbyCommand.find(session, executable: StandbyCommand.helper, home: desk.box.root,
                                    environment: ["CLAUDE_CONFIG_DIR": desk.home.path + "/.claude-work"]) != nil)
        _ = try desk.setup.disconnect([copy])
        #expect(desk.setup.status(copy).state == .off && desk.setup.status(.claude).state == .on)
        #expect(desk.read(".claude-work/skills/vermilion-review/SKILL.md") == nil)
        // 用户可能让启动脚本用 --mcp-config 指着这个文件，没有 mcpServers 这一项 Claude Code 会启动不了。
        #expect(desk.read(".claude-work/.claude.json")?.contains("mcpServers") == true)
    }

    @Test func leavesEverythingElseByteForByte() throws {
        // 数字的写法、转义、奇怪的缩进、一行写完、制表符、BOM、Windows 换行，都要原样留下。
        let texts = [
            "{\n  \"n\": 1.0e-7, \"big\": 123456789012345678901234567890,\n  \"s\": \"\\u4e2d\\/\\ud83d\",\n"
                + "  \"mcpServers\": {\n    \"other\": {\"command\": \"x\", \"args\": [ ]}\n  },\n  \"z\": [1,2,\n 3]\n}",
            #"{"permissions":{"deny":["Read(.env)"],"allow":["Bash(ls:*)"]},"theme":"dark"}"#,
            "\u{FEFF}{\r\n\t\"mcpServers\": {\r\n\t\t\"a\": {\r\n\t\t\t\"command\": \"a\"\r\n\t\t}\r\n\t}\r\n}\r\n",
            "{\n    \"permissions\": {\n        \"allow\": [\n            \"command(git)\"\n        ]\n    }\n}\n",
        ]
        let desk = try Desk()
        for (name, text) in zip(Desk.files, texts) { try desk.put(name, text) }
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: desk.home.path + "/.claude.json")
        _ = try desk.setup.connect(CLITool.standard)
        for tool in CLITool.standard { #expect(desk.setup.status(tool).state == .on) }
        #expect(desk.mode(".claude.json") == 0o640)
        #expect(desk.read(Desk.files[1]) == #"{"permissions":{"deny":["Read(.env)"],"allow":["Bash(ls:*)", "mcp__vermilion__request_review", "mcp__vermilion__reply_and_wait", "mcp__vermilion__get_review", "Bash(/Applications/Vermilion.app/Contents/Helpers/vermilion wait:*)"]},"theme":"dark"}"#)
        #expect(!desk.read(Desk.files[2])!.replacingOccurrences(of: "\r\n", with: "").utf8.contains(10))
        for (name, text) in zip(Desk.files, texts) {
            let backups = desk.snapshot().filter { $0.key.hasPrefix(name + ".vermilion-backup-") }
            #expect(backups.map(\.value) == [Data(text.utf8)])
        }
        _ = try desk.setup.disconnect(CLITool.standard)
        for (name, text) in zip(Desk.files, texts) { #expect(desk.read(name).map { Data($0.utf8) } == Data(text.utf8)) }
    }

    @Test func oneToolAtATime() throws {
        let desk = try Desk()
        _ = try desk.setup.connect([.agy])
        #expect(desk.read(".claude.json") == nil)
        _ = try desk.setup.connect([.claude])
        _ = try desk.setup.disconnect([.agy])
        #expect(desk.setup.status(.claude).state == .on)
        #expect(desk.setup.status(.agy).state == .off)
    }

    @Test func emptyFilesAndContainers() throws {
        let desk = try Desk()
        for (name, text) in zip(Desk.files, ["{\n  \"mcpServers\": {},\n  \"a\": 1\n}\n", "{\"permissions\": {\"allow\": []}}", "", "{}"]) {
            try desk.put(name, text)
        }
        _ = try desk.setup.connect(CLITool.standard)
        for tool in CLITool.standard { #expect(desk.setup.status(tool).state == .on) }
    }

    @Test func disconnectKeepsLaterChanges() throws {
        let desk = try Desk()
        _ = try desk.setup.connect([.claude])
        let text = try #require(desk.read(".claude.json"))
        try desk.put(".claude.json", text.replacingOccurrences(of: "\"vermilion\": {", with: "\"later\": 1,\n    \"vermilion\": {"))
        try desk.put(Desk.skills[0] + "/笔记.md", "留着")
        _ = try desk.setup.disconnect([.claude])
        #expect(desk.read(".claude.json") == "{\n  \"mcpServers\": {\n    \"later\": 1\n  }\n}\n")
        #expect(desk.read(Desk.skills[0] + "/笔记.md") == "留着")
        #expect(desk.read(Desk.skills[0] + "/SKILL.md") == nil)
    }

    @Test(arguments: [
        (1, "{\n  // 注释\n  \"a\": 1\n}"), (3, "{\"a\": 1,}"), (1, "{\"permissions\": {\"allow\": \"all\"}}"), (1, "{\"permissions\": []}"),
        (0, "{\"mcpServers\": {\"vermilion\": {\"command\": \"/别的/vermilion\"}}}"), (0, "{\"mcpServers\": 1}"), (2, "[]"), (2, "{\"a\": 01}"), (2, "{\"a\": 1"),
    ])
    func stopsBeforeTouchingAnything(file: Int, text: String) throws {
        let desk = try Desk()
        try desk.put(Desk.files[file], text)
        #expect(throws: VermilionError.self) { try desk.setup.connect(CLITool.standard) }
        #expect(desk.snapshot() == [Desk.files[file]: Data(text.utf8)])
        #expect(!FileManager.default.fileExists(atPath: desk.app.path))
    }

    @Test func onlyAnOpenAppHasToQuit() throws {
        let desk = try Desk()
        desk.programs = "  77 \(desk.app.path)/Contents/MacOS/Vermilion\n"
        #expect(throws: VermilionError.self) { try desk.setup.connect(CLITool.standard) }
        #expect(desk.snapshot().isEmpty)

        // 会话开着没关系，它们启动的服务也没关系。
        desk.programs = "  77 claude --resume\n 78 agy\n 79 \(desk.app.path)/Contents/Helpers/vermilion mcp\n"
        _ = try desk.setup.connect(CLITool.standard)
        desk.programs += " 80 \(desk.app.path)/Contents/MacOS/Vermilion\n"
        _ = try desk.setup.connect(CLITool.standard)      // 不用换应用时，开着也行
        _ = try desk.setup.disconnect(CLITool.standard)
    }

    @Test func keepsTheOldAppWhileSessionsUseIt() throws {
        let desk = try Desk()
        try desk.write("Applications/Zhupi.app/Contents/Info.plist", "local.zhupi.app")
        let old = desk.app.deletingLastPathComponent().appendingPathComponent("Zhupi.app").path
        desk.programs = " 5 \(old)/Contents/Helpers/zhupi mcp\n"
        #expect(try desk.setup.connect([.claude]).last!.contains("先留着"))
        #expect(FileManager.default.fileExists(atPath: old))
    }

    @Test func waitsForClaudesLock() throws {
        let desk = try Desk()
        let file = try desk.put(".claude.json", "{}"), lock = file + ".lock"
        try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: false)
        let held = desk
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) {
            _ = try? held.put(".claude.json", #"{"它刚写的": 1}"#)
            rmdir(lock)
        }
        _ = try desk.setup.connect([.claude])
        #expect(desk.setup.status(.claude).state == .on)
        #expect(desk.read(".claude.json")!.contains("它刚写的"))
        #expect(!FileManager.default.fileExists(atPath: lock))

        // 崩溃留下的锁不会一直挡着。
        try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: lock)
        _ = try desk.setup.disconnect([.claude])
        #expect(desk.setup.status(.claude).state == .off)
    }

    /// AGY 没有锁：它在我们读之前读了旧的，之后又写回来。
    @Test func writesAgainWhenOverwritten() throws {
        let desk = try Desk(), name = Desk.files[3]
        try desk.put(name, #"{"theme": "a"}"#)
        let held = desk, started = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            started.signal()
            for _ in 0..<5000 {
                if held.read(name)?.contains("vermilion") == true {
                    // 和 AGY 一样整份换掉，不会让人读到半个文件。
                    _ = try? JSONFile.writeData(Data(#"{"theme": "b"}"#.utf8), to: held.home.appendingPathComponent(name))
                    return
                }
                usleep(1000)
            }
        }
        started.wait()
        var setup = desk.setup
        setup.pause = 500_000      // 机器忙的时候，也要让上面那一下赶在核对之前
        _ = try setup.connect([.agy])
        #expect(desk.setup.status(.agy).state == .on)
        #expect(desk.read(name)!.contains(#""theme": "b""#))
    }

    @Test func noticesOldPartsAndUpdatesThem() throws {
        let desk = try Desk()
        _ = try desk.setup.connect(CLITool.standard)
        try desk.put(Desk.skills[1] + "/SKILL.md", "旧说明")
        try desk.put(Desk.files[0], #"{"mcpServers": {"vermilion": {"command": "/旧/Vermilion.app/Contents/Helpers/vermilion"}, "b": {}}}"#)
        try desk.info(version: "2")
        try desk.sign()
        for tool in CLITool.standard { #expect(desk.setup.status(tool).state == .stale) }
        #expect(desk.setup.needsAppCopy)
        #expect(try desk.setup.plan([.agy]).count == 4)
        _ = try desk.setup.connect(CLITool.standard)
        for tool in CLITool.standard { #expect(desk.setup.status(tool).state == .on) }
        #expect(!desk.setup.needsAppCopy)
        #expect(try FileManager.default.contentsOfDirectory(atPath: desk.app.deletingLastPathComponent().path) == ["Vermilion.app"])
    }

    @Test func refusesForeignAppAndBrokenApp() throws {
        let desk = try Desk()
        try FileManager.default.createDirectory(at: desk.app, withIntermediateDirectories: true)
        #expect(throws: VermilionError.self) { try desk.setup.connect([.claude]) }
        try FileManager.default.removeItem(at: desk.app)
        try desk.helper("exit 1")
        #expect(throws: VermilionError.self) { try desk.setup.connect([.claude]) }
        #expect(desk.snapshot().isEmpty)
    }

    @Test func followsLinkedSettings() throws {
        let desk = try Desk()
        let real = try desk.put("dotfiles/settings.json", "{\n  \"a\": 1\n}\n")
        try FileManager.default.createDirectory(atPath: desk.home.path + "/.claude", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: desk.home.path + "/.claude/settings.json", withDestinationPath: real)
        _ = try desk.setup.connect([.claude])
        #expect(desk.read("dotfiles/settings.json")!.contains("mcp__vermilion__get_review"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: desk.home.path + "/.claude/settings.json") == real)
    }

    /// 用 2026-12-25 的安装脚本装过、应用还叫 Zhupi 的样子。
    @Test func replacesTheOldName() throws {
        let desk = try Desk()
        let old = #"{"command": "/Applications/Zhupi.app/Contents/Helpers/zhupi", "args": ["mcp"]}"#
        try desk.put(Desk.files[0], "{\n  \"a\": 1.0,\n  \"mcpServers\": {\n    \"zhupi\": \(old),\n    \"b\": {}\n  }\n}\n")
        try desk.put(Desk.files[1], #"{"permissions": {"allow": ["x", "mcp__zhupi__request_review", "mcp__zhupi__get_review"]}}"#)
        try desk.put(Desk.files[2], #"{"mcpServers": {"zhupi": \#(old)}}"#)
        try desk.put(Desk.files[3], #"{"permissions": {"allow": ["mcp(zhupi/*)"]}}"#)
        try desk.put(".claude/skills/zhupi-review/SKILL.md", "旧")
        try desk.put(".gemini/config/skills/zhupi-review/SKILL.md", "旧")
        try desk.write("Applications/Zhupi.app/Contents/Info.plist", "local.zhupi.app")
        let oldApp = desk.app.deletingLastPathComponent().appendingPathComponent("Zhupi.app").path
        for tool in CLITool.standard { #expect(desk.setup.status(tool).state == .stale) }

        // 先只换一个，另一个还要用旧应用。
        #expect(try desk.setup.plan([.claude]).contains("删除旧的 ~/.claude/skills/zhupi-review"))
        _ = try desk.setup.connect([.claude])
        #expect(desk.setup.status(.claude).state == .on && desk.setup.status(.agy).state == .stale)
        #expect(FileManager.default.fileExists(atPath: oldApp))

        #expect(try desk.setup.plan([.agy]).last == "把旧的 \(oldApp) 放进废纸篓")
        _ = try desk.setup.connect([.agy])
        #expect(desk.setup.status(.agy).state == .on)
        #expect(!FileManager.default.fileExists(atPath: oldApp))
        for name in Desk.files { #expect(!desk.read(name)!.contains("zhupi")) }
        #expect(desk.read(Desk.files[0])!.hasPrefix("{\n  \"a\": 1.0,\n  \"mcpServers\": {\n    \"b\": {},\n    \"vermilion\": {"))
        #expect(desk.snapshot().keys.filter { $0.contains("zhupi-review") }.isEmpty)
    }

    @Test func disconnectAlsoRemovesTheOldName() throws {
        let desk = try Desk()
        try desk.put(Desk.files[0], #"{"mcpServers": {"zhupi": {"command": "/Applications/Zhupi.app/Contents/Helpers/zhupi"}}}"#)
        try desk.put(Desk.files[1], #"{"permissions": {"allow": ["mcp__zhupi__request_review"]}}"#)
        _ = try desk.setup.disconnect([.claude])
        #expect(desk.read(Desk.files[0]) == #"{"mcpServers": {}}"#)
        #expect(desk.read(Desk.files[1]) == #"{"permissions": {"allow": []}}"#)
    }
}
