import AppKit
import SwiftUI
import WebKit
import VermilionCore

/// 和 theme.css 里的颜色一致。红色只用在「完成」按钮和删除线上。
enum Palette {
    static let windowColor = dynamic(0xF6F6F5, 0x262524)
    static let paperColor = dynamic(0xFDFDFD, 0x1F1E1D)

    static let window = Color(nsColor: windowColor)
    static let paper = Color(nsColor: paperColor)
    static let text = Color(nsColor: dynamic(0x211F1E, 0xECEAE6))
    static let muted = Color(nsColor: dynamic(0x6E6E6D, 0xA3A09A))
    static let line = Color(nsColor: dynamic(0xE4E4E3, 0x3A3937))
    static let mark = Color(nsColor: dynamic(0xB8321F, 0xF07A62))
    static let changed = Color(nsColor: dynamic(0x1F754F, 0x6CC79B))
    static let onMark = Color(nsColor: dynamic(0xFFFFFF, 0x141716))

    private static func dynamic(_ light: Int, _ dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

struct WebPane: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct RootView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            TopBar(model: model)
            Rule()
            if let error = model.fileError { Banner(text: error, close: nil) }
            if let notice = model.notice { Banner(text: notice, close: { model.notice = nil }) }
            HStack(spacing: 0) {
                if model.sidebarVisible, model.queue.count > 1 {
                    Sidebar(model: model).frame(width: 208)
                    Rectangle().fill(Palette.line).frame(width: 1)
                }
                ZStack {
                    WebPane(view: model.web.view)
                    if model.currentID == nil {
                        Palette.paper
                        VStack(spacing: 14) {
                            Text(model.emptyMessage).font(.system(size: 15)).foregroundStyle(Palette.muted)
                            Button("接入命令行工具…") { model.onShowSetup() }
                        }
                    }
                }
            }
        }
        .background(Palette.paper)
        .frame(minWidth: 640, minHeight: 420)
        .sheet(isPresented: $model.isFinishing) { FinishSheet(model: model) }
    }
}

struct Rule: View {
    var body: some View { Rectangle().fill(Palette.line).frame(height: 1) }
}

struct TopBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            if model.queue.count > 1 {
                Button { model.sidebarVisible.toggle() } label: { Image(systemName: "sidebar.left") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.muted)
                    .help("显示或收起文件列表")
                    .accessibilityLabel("显示或收起文件列表")
            }
            if model.currentID != nil {
                Text(model.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                    .lineLimit(1).layoutPriority(1)
                Text(model.status).font(.system(size: 13)).foregroundStyle(Palette.muted)
                    .lineLimit(1).truncationMode(.tail).help(model.status)
            }
            Spacer(minLength: 12)
            WidthMenu(model: model)
            if model.canUnlock {
                Button("自己改") { model.unlock() }
                    .buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(Palette.muted)
                    .help("正文现在锁着，免得和对方互相覆盖。点这里解锁")
            }
            if model.canFinish {
                Button { model.beginFinish() } label: {
                    Text(model.annotationCount > 0 ? "完成 \(model.annotationCount)" : "通过")
                }
                .buttonStyle(MarkButtonStyle())
                .help("完成审阅（⌘⇧↩）")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(Palette.paper)
    }
}

struct WidthMenu: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Menu {
            Picker("正文宽度", selection: $model.pageWidth) {
                ForEach(PageWidth.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "arrow.left.and.right")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("正文宽度")
        .accessibilityLabel("正文宽度")
    }
}

struct MarkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Palette.onMark)
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.mark))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct Banner: View {
    let text: String
    let close: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(text).font(.system(size: 13)).foregroundStyle(Palette.text)
                Spacer()
                if let close {
                    Button("知道了", action: close).buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(Palette.muted)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            Rule()
        }
        .background(Palette.window)
    }
}

struct Sidebar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                SectionTitle(text: "文件")
                ForEach(model.queue) { entry in
                    if entry.isFirst, entry.id != model.queue.first?.id { Rule().padding(.vertical, 6) }
                    SidebarRow(text: entry.name, detail: entry.detail, isChanged: entry.isChanged,
                               isSelected: entry.id == model.currentID) { model.select(entry) }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Palette.window)
    }
}

struct SectionTitle: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Palette.muted).padding(.horizontal, 8).padding(.top, 8)
    }
}

struct SidebarRow: View {
    let text: String
    let detail: String
    let isChanged: Bool
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 1) {
                Text(text).font(.system(size: 13)).foregroundStyle(Palette.text).lineLimit(2)
                Text(detail).font(.system(size: 11)).foregroundStyle(isChanged ? Palette.changed : Palette.muted)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 4).fill(isSelected ? Palette.line : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 完成前的最后一步：可留空的总体意见，然后选「要求修改」或「通过」。
struct FinishSheet: View {
    @ObservedObject var model: AppModel

    private var sent: Int { model.annotationCount - (model.includeDrafts ? 0 : model.draftCount) }
    private var hasComment: Bool {
        !model.overallComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var wantsChanges: Bool { sent > 0 || hasComment }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(sent > 0 ? "送回 \(sent) 条批注" : "没有批注")
                .font(.system(size: 15, weight: .semibold))
            Text("总体意见（可以不写）").font(.system(size: 13)).foregroundStyle(Palette.muted)
            TextEditor(text: $model.overallComment)
                .font(.system(size: 14))
                .frame(height: 110)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Palette.line))
                .accessibilityLabel("总体意见")
            if model.draftCount > 0 {
                Toggle("把没写完的 \(model.draftCount) 条草稿也送出去", isOn: $model.includeDrafts)
                    .font(.system(size: 13))
            }
            if !model.unviewed.isEmpty {
                Text("还没打开看过：\(model.unviewed.joined(separator: "、"))")
                    .font(.system(size: 13)).foregroundStyle(Palette.mark)
            }
            if wantsChanges {
                Text("选「通过」的话，对方不会再改文件，批注和意见只作参考。")
                    .font(.system(size: 12)).foregroundStyle(Palette.muted)
            }
            HStack(spacing: 10) {
                Button("继续审阅") { model.cancelFinish() }.keyboardShortcut(.cancelAction)
                Spacer()
                if wantsChanges {
                    Button("通过") { model.finish(.approved) }
                    Button { model.finish(.changesRequested) } label: { Text("要求修改") }
                        .buttonStyle(MarkButtonStyle())
                        .keyboardShortcut(.return, modifiers: .command)
                } else {
                    Button { model.finish(.approved) } label: { Text("通过") }
                        .buttonStyle(MarkButtonStyle())
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(Palette.paper)
    }
}
