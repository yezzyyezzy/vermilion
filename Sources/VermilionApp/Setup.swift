import AppKit
import Combine
import SwiftUI
import VermilionCore

/// 「接入命令行工具」窗口。要做的事都在 VermilionCore 的 Setup 里，和 `vermilion setup` 是同一套。
@MainActor
final class SetupModel: ObservableObject {
    struct Row: Identifiable {
        let tool: CLITool
        let status: Setup.Status
        var id: String { tool.name }
    }

    @Published private(set) var rows: [Row] = []
    @Published private(set) var check = "正在自检…"
    @Published private(set) var isBusy = false
    @Published private(set) var problem: String?
    @Published private(set) var done: String?
    /// 现在开着的不是 /Applications 里的那一份。
    @Published private(set) var canSwitch = false

    private static let seenKey = "setupSeen"

    /// 每次现建，后台线程用自己的一份。
    private nonisolated static func setup() -> Setup { Setup(bundle: Bundle.main.bundleURL) }

    /// 第一次打开，或者更新应用后说明变旧了，就主动显示。
    var wantsAttention: Bool {
        !UserDefaults.standard.bool(forKey: Self.seenKey)
            || Self.setup().tools.contains { Self.setup().status($0).state == .stale }
    }

    /// 还没接好的，可以一起接。另开的 Claude Code 没接过的不算，要不要接由用户单独点。
    var unfinished: [CLITool] {
        rows.filter { $0.status.isInstalled && ($0.status.state == .stale || $0.status.state == .off && !$0.tool.isCopy) }.map(\.tool)
    }

    func refresh() {
        UserDefaults.standard.set(true, forKey: Self.seenKey)
        update()
        Task {
            let result = await Task.detached { () -> String in
                let setup = Self.setup()
                do {
                    try Setup.selfCheck(setup.needsAppCopy ? Bundle.main.bundleURL : setup.app)
                    return "自检正常：vermilion mcp 能应答"
                } catch { return "\(error)" }
            }.value
            check = result
        }
    }

    private func update() {
        let setup = Self.setup()
        rows = setup.tools.map { Row(tool: $0, status: setup.status($0)) }
        canSwitch = setup.app.standardizedFileURL != Bundle.main.bundleURL.standardizedFileURL && !setup.needsAppCopy
    }

    func connect(_ tools: [CLITool]) { change(tools, connecting: true) }
    func disconnect(_ tool: CLITool) { change([tool], connecting: false) }

    private func change(_ tools: [CLITool], connecting: Bool) {
        guard !isBusy else { return }
        problem = nil
        done = nil
        let setup = Self.setup()
        do {
            guard try !connecting || !setup.appIsOpen() else {
                problem = "「应用程序」里的 Vermilion 也开着，退出那一份再点一次。"
                return
            }
            guard confirm(tools, connecting, try setup.plan(tools)) else { return }
        } catch {
            problem = "\(error)"
            return
        }
        isBusy = true
        Task {
            let result = await Task.detached { () -> Result<[String], Error> in
                Result { try connecting ? Self.setup().connect(tools) : Self.setup().disconnect(tools) }
            }.value
            isBusy = false
            switch result {
            case .success:
                let names = tools.map(\.command).joined(separator: " 或 ")
                let notes = tools.compactMap(\.note).map { "\n" + $0 }.joined()
                done = connecting ? "接好了。新开一个 \(names)，输入 /mcp，看到 vermilion 已连接就行。已经开着的会话不受影响，重新打开后才能用 Vermilion。" + notes : "已撤销，新开的会话不会再连 Vermilion。应用和批注记录都还在。"
            case .failure(let error): problem = "\(error)"
            }
            update()
        }
    }

    private func confirm(_ tools: [CLITool], _ connecting: Bool, _ plan: [String]) -> Bool {
        let names = tools.map(\.name).joined(separator: "和 ")
        let alert = NSAlert()
        alert.messageText = connecting ? "把 Vermilion 接入 \(names)？" : "从 \(names) 撤销 Vermilion？"
        alert.informativeText = connecting
            ? "会改这些地方，只加 Vermilion 自己的内容，改配置前先备份：\n\n" + plan.joined(separator: "\n")
            : "只去掉 Vermilion 自己加的登记、许可和技能说明，其他内容不动，改之前先备份。"
        alert.addButton(withTitle: connecting ? "接入" : "撤销")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func switchToInstalledApp() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", Self.setup().app.path]
        do { try process.run() } catch {
            problem = "打不开：\(error.localizedDescription)"
            return
        }
        NSApp.terminate(nil)
    }
}

struct SetupView: View {
    @ObservedObject var model: SetupModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("接入以后，它们写完长文档会自己打开 Vermilion 请你审，等你批完再接着改。")
                .font(.system(size: 13)).foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                ForEach(model.rows) { row in
                    if row.id != model.rows.first?.id { Rule() }
                    SetupRow(row: row, model: model)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.line))
            if let problem = model.problem {
                Text(problem).font(.system(size: 13)).foregroundStyle(Palette.mark)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let done = model.done {
                Text(done).font(.system(size: 13)).foregroundStyle(Palette.changed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.canSwitch {
                HStack(spacing: 10) {
                    Text("现在开着的不是「应用程序」里的那一份。").font(.system(size: 12)).foregroundStyle(Palette.muted)
                    Button("换到那一份") { model.switchToInstalledApp() }
                }
            }
            HStack(spacing: 10) {
                Text(model.isBusy ? "正在处理…" : model.check).font(.system(size: 12)).foregroundStyle(Palette.muted)
                Spacer(minLength: 12)
                if model.unfinished.count > 1 {
                    Button { model.connect(model.unfinished) } label: { Text("全部接入") }
                        .buttonStyle(MarkButtonStyle())
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .background(Palette.paper)
    }
}

struct SetupRow: View {
    let row: SetupModel.Row
    @ObservedObject var model: SetupModel

    private var state: Setup.State { row.status.state }
    private var detail: String {
        switch state {
        case .stale: return "需要更新，点「更新」就好"
        case .off where !row.status.isInstalled: return "没在这台 Mac 上找到"
        default: return state.summary
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.tool.name).font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.text)
                Text(detail).font(.system(size: 12)).foregroundStyle(state == .on ? Palette.changed : Palette.muted)
            }
            Spacer(minLength: 12)
            if state == .off { Button("接入") { model.connect([row.tool]) } }
            if state == .stale { Button("更新") { model.connect([row.tool]) } }
            if state == .on || state == .stale { Button("撤销") { model.disconnect(row.tool) } }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
