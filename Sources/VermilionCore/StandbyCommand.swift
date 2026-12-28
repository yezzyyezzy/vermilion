import Foundation

/// 对方可以用后台命令 `vermilion wait <会话 ID>` 等用户的批注，不占住主会话。
/// 要用户接入时已经许可过这条命令，不然它会停在许可弹窗上，没有人在等。
public enum StandbyCommand {
    public static let helper = "/Applications/Vermilion.app/Contents/Helpers/vermilion"

    /// executable 是正在运行的这份程序。VERMILION_STANDBY=1 只给测试用，跳过许可检查。
    public static func find(_ session: Session, executable: String, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let settings: URL, rule: String
        switch displayName(client: session.request.client) {
        case "Claude Code":
            let folder = environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".claude")
            (settings, rule) = (folder.appendingPathComponent("settings.json"), "Bash(\(helper) wait:*)")
        case "AGY": (settings, rule) = (home.appendingPathComponent(".gemini/antigravity-cli/settings.json"), "command(\(helper) wait)")
        default: return nil
        }
        guard environment["VERMILION_STANDBY"] == "1" || executable == helper && isAllowed(rule, settings) else { return nil }
        return "\(executable) wait \(session.id)"
    }

    private static func isAllowed(_ rule: String, _ settings: URL) -> Bool {
        guard let data = try? Data(contentsOf: settings),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let permissions = object["permissions"] as? [String: Any] else { return false }
        return (permissions["allow"] as? [String])?.contains(rule) == true
    }
}

extension LiveWait {
    /// `vermilion wait` 用。返回要给对方看的文字，nil 表示被停下，或者有别的等待接手了。
    public static func text(_ session: Session, store: SessionStore, isCancelled: () -> Bool) throws -> String? {
        switch try run(session, store: store, isCancelled: isCancelled, isSuperseded: { false }) {
        case .cancelled, .superseded: return nil
        case .comments(let batch): return ResultText.format(batch, session: (try? store.session(id: session.id)) ?? session)
        case .finished(let result): return ResultText.format(result, leftover: store.unanswered(session), session: session)
        }
    }
}
