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
    /// 左侧会话标题条的底色。
    static let band = Color(nsColor: dynamic(0xEAE9E7, 0x33312F))
    /// 左侧选中那行的边框。深色下底色差得少，主要靠它认。
    static let selectedLine = Color(nsColor: dynamic(0xDAD9D7, 0x5F5C58))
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
                if model.showsSidebar {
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
        .sheet(isPresented: $model.isFinishing) {
            if model.isLive { ApproveSheet(model: model) } else { FinishSheet(model: model) }
        }
        .background(OverallHost(model: model))
    }
}

struct Rule: View {
    var body: some View { Rectangle().fill(Palette.line).frame(height: 1) }
}

struct TopBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            if model.list.hasOthers {
                Button { model.toggleSidebar() } label: { Image(systemName: "sidebar.left") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.muted)
                    .help("显示或收起文件列表")
                    .accessibilityLabel("显示或收起文件列表")
            }
            if model.currentID != nil {
                Text(model.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                    .lineLimit(1).truncationMode(.middle).layoutPriority(1)
                Text(model.status).font(.system(size: 13)).foregroundStyle(Palette.muted)
                    .lineLimit(1).truncationMode(.tail).help(model.status)
                if model.isAbandoned {
                    Button("复制接上的话") { model.copyResumeLine() }
                        .buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(Palette.text).underline()
                        .fixedSize()
                        .help("贴到原来的会话里，对方就会接着处理你的意见")
                }
            }
            Spacer(minLength: 12)
            LookButton(model: model)
            if model.canUnlock {
                Button("自己改") { model.unlock() }
                    .buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(Palette.muted)
                    .help("正文现在锁着，免得和对方互相覆盖。点这里解锁")
            }
            if model.isLive {
                LiveControls(model: model).fixedSize()   // 放不下时只缩左边的文字，按钮不折行
            } else if model.canFinish {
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

/// 实时审阅时顶栏右边的几个按钮。
struct LiveControls: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            if model.isApproved {
                Text(model.isStandby ? "已全部通过" : "这份已通过").font(.system(size: 13)).foregroundStyle(Palette.changed)
                    .help("选中文字就能接着批，这份会改回没通过")
                quiet("撤回通过", help: "解开正文，自己也能改字") { model.reopen() }
                if model.isStandby {
                    quiet("整篇意见", help: "不针对哪一段，对整篇说一句") { model.beginOverall() }
                    Button { model.endReview() } label: { Text("结束审阅") }
                        .buttonStyle(MarkButtonStyle())
                        .help("对方收到结论，不再等你（⌘⇧↩）")
                }
            } else {
                Menu {
                    Picker("批注怎么送", selection: Binding(get: { model.sendsImmediately }, set: { model.setSendsImmediately($0) })) {
                        Text("写完就送").tag(true)
                        Text("攒着一起送").tag(false)
                    }
                    .pickerStyle(.inline)
                } label: {
                    Text(model.sendsImmediately ? "写完就送" : "攒着一起送").font(.system(size: 13))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("批注写完马上送给对方，还是攒几条再一起送")
                quiet("整篇意见", help: "不针对哪一段，对整篇说一句") { model.beginOverall() }
                if model.heldCount > 0 {
                    Button("送出 \(model.heldCount) 条") { model.sendHeld() }
                        .help("只送当前这份文件的批注（⌘⌥↩）")
                }
                Button { model.beginFinish() } label: { Text(model.othersLeft.isEmpty ? "通过" : "通过这份") }
                    .buttonStyle(MarkButtonStyle())
                    .help(model.othersLeft.isEmpty ? "通过。对方继续待命，还能接着提意见（⌘⇧↩）" : "只通过这份，其余的还能接着批（⌘⇧↩）")
            }
        }
    }

    private func quiet(_ title: String, help: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(Palette.muted).help(help)
    }
}

/// 一个视图上只能挂一个 sheet，所以这个挂在背景上。
struct OverallHost: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Color.clear.sheet(isPresented: $model.isWritingOverall) { OverallSheet(model: model) }
    }
}

struct OverallSheet: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("对整篇的意见").font(.system(size: 15, weight: .semibold))
            TextEditor(text: $model.overallNote)
                .font(.system(size: 14))
                .frame(height: 110)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Palette.line))
                .accessibilityLabel("对整篇的意见")
            Text("马上送给对方，回应显示在第一份文件的最上面。").font(.system(size: 12)).foregroundStyle(Palette.muted)
            HStack {
                Button("取消") { model.isWritingOverall = false }.keyboardShortcut(.cancelAction)
                Spacer()
                Button { model.sendOverall() } label: { Text("送出") }
                    .buttonStyle(MarkButtonStyle())
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.overallNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(Palette.paper)
    }
}

/// 实时审阅的「通过」。只有还有没送的、没处理完的时才会出现。
struct ApproveSheet: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("通过 \(model.title)").font(.system(size: 15, weight: .semibold))
            if model.heldCount > 0 { line("还有 \(model.heldCount) 条批注没送出，会一起送给对方改。") }
            if model.waitingCount > 0 { line("还有 \(model.waitingCount) 条对方没处理完，它会接着改完。") }
            if model.draftCount > 0 {
                Toggle("把没写完的 \(model.draftCount) 条草稿也送出去", isOn: $model.includeDrafts).font(.system(size: 13))
            }
            if model.unsaidCount > 0 {
                Text("有 \(model.unsaidCount) 条回复写了一半没发出，还留在卡片里。").font(.system(size: 13)).foregroundStyle(Palette.muted)
            }
            if model.othersLeft.isEmpty {
                line("通过后对方继续待命，你随时能接着提意见，点「结束审阅」才结束。")
            } else {
                line("只锁住这一份。还没通过的：\(model.othersLeft.joined(separator: "、"))")
            }
            if !model.othersLeft.isEmpty, !model.unviewed.isEmpty {
                Text("还没打开看过：\(model.unviewed.joined(separator: "、"))").font(.system(size: 13)).foregroundStyle(Palette.mark)
            }
            HStack(spacing: 10) {
                Button("继续审阅") { model.cancelFinish() }.keyboardShortcut(.cancelAction)
                Spacer()
                if !model.othersLeft.isEmpty { Button("全部通过") { model.approve(all: true) } }
                Button { model.approve(all: false) } label: { Text(model.othersLeft.isEmpty ? "通过" : "通过这份") }
                    .buttonStyle(MarkButtonStyle())
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(Palette.paper)
    }

    private func line(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(Palette.muted)
    }
}

/// 主题、字体、字号和宽度放在一个小面板里，改的时候面板不关，正文马上变，方便对比着挑。
struct LookButton: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Button { model.isShowingLook.toggle() } label: { Image(systemName: "textformat.size") }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.muted)
            .help("显示设置：主题、字体、字号和宽度")
            .accessibilityLabel("显示设置")
            .popover(isPresented: $model.isShowingLook, arrowEdge: .bottom) { LookPanel(model: model) }
    }
}

struct LookPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
            row("主题") {
                Picker("主题", selection: $model.theme) { ForEach(Theme.allCases) { Text($0.title).tag($0) } }
            }
            row("字体") {
                Picker("正文字体", selection: $model.textFont) { ForEach(TextFont.allCases) { Text($0.title).tag($0) } }
            }
            row("字号") {
                HStack(spacing: 8) {
                    Stepper("正文字号", value: Binding(get: { model.textSize }, set: { model.setTextSize($0) }), in: TextSize.range)
                        .accessibilityValue("\(model.textSize)")
                    Text("\(model.textSize)").monospacedDigit()
                    if model.textSize != TextSize.standard {
                        Button("恢复默认") { model.setTextSize(TextSize.standard) }
                            .buttonStyle(.plain).foregroundStyle(Palette.muted)
                    }
                }
            }
            row("宽度") {
                Picker("正文宽度", selection: $model.pageWidth) {
                    ForEach(PageWidth.allCases) { Text($0 == .fit ? "自适应" : $0.title).tag($0) }
                }
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .font(.system(size: 13))
        .padding(16)
    }

    private func row<Control: View>(_ title: String, @ViewBuilder _ control: () -> Control) -> some View {
        GridRow {
            Text(title).foregroundStyle(Palette.muted)
            control().fixedSize()
        }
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
        let list = model.list, sections = list.sections
        VStack(spacing: 0) {
            // 只有一个会话时没什么可筛的。
            if list.active.count > 1 {
                FilterMenu(model: model)
                Rule()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(sections) { SectionView(model: model, section: $0) }
                    if list.passedGroupCount > 0 {
                        FoldButton(title: "已通过的会话 \(list.passedGroupCount) 个", isOpen: list.isPassedOpen) { model.togglePassed() }
                            .help("最近 24 小时里全部通过的会话")
                            .padding(.horizontal, SectionHeader.inset - 8)   // 按钮自带 8 点，箭头和标题条的对齐
                            .padding(.vertical, 6)
                        if !list.passedSections.isEmpty { Rule() }
                        ForEach(list.passedSections) { SectionView(model: model, section: $0) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if list.hiddenWaitingCount > 0 {
                Rule()
                Button { model.show(only: nil) } label: {
                    Text("别的会话还有 \(list.hiddenWaitingCount) 份等你批").font(.system(size: 12)).foregroundStyle(Palette.text)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("显示全部会话")
            }
        }
        .background(Palette.window)
    }
}

/// 一个会话：横贯整栏的标题条，下面缩进列出它的文件。
struct SectionView: View {
    @ObservedObject var model: AppModel
    let section: QueueList.Section

    var body: some View {
        let list = model.list, isOpen = !list.isFolded(section.id)
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(group: section.group, isOpen: isOpen,
                          reading: section.group.entries.first { $0.id == model.currentID }?.name) {
                model.toggleFold(section.id)
            }
            Rule()
            if isOpen {
                VStack(alignment: .leading, spacing: 2) {
                    rows(section.entries)
                    if section.passedCount > 0 {
                        FoldButton(title: "已通过 \(section.passedCount) 份", isOpen: list.isOpen(section.id)) {
                            model.togglePassed(in: section.id)
                        }
                        rows(section.passed)
                    }
                }
                .padding(.leading, SectionHeader.indent - 8)   // 行里自带 8 点，文件名和标题对齐
                .padding(.trailing, 8)
                .padding(.vertical, 6)
                Rule()
            }
        }
    }

    private func rows(_ entries: [QueueEntry]) -> some View {
        ForEach(entries) { entry in
            SidebarRow(text: entry.name, detail: entry.detail, isChanged: entry.isChanged,
                       isSelected: entry.id == model.currentID) { model.select(entry) }
        }
    }
}

/// 只看某一个会话。标题可能一样，所以带上工具和项目。
struct FilterMenu: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let list = model.list
        Menu {
            Picker("只看哪个会话", selection: Binding(get: { list.filter }, set: { model.show(only: $0) })) {
                Text("全部会话").tag(String?.none)
                ForEach(list.active) { group in
                    Text("\(group.title) · \(group.detail)" + (group.waitingCount > 0 ? "（\(group.waitingCount) 份等你批）" : ""))
                        .tag(String?.some(group.id))
                }
            }
            .pickerStyle(.inline)
        } label: {
            Text(list.active.first { $0.id == list.filter }?.title ?? "全部会话")
                .font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
        }
        .menuStyle(.borderlessButton)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .help("只看某一个会话的文件")
        .accessibilityLabel("按会话筛选")
    }
}

/// 收起或展开已通过的。
struct FoldButton: View {
    let title: String
    let isOpen: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold)).frame(width: 10)
                Text(title).font(.system(size: 12))
            }
            .foregroundStyle(Palette.muted)
            .padding(.vertical, 5)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(isOpen ? "已展开" : "已收起")
    }
}

/// 会话的标题条，整条都能点，收起或展开下面的文件。
struct SectionHeader: View {
    static let inset: CGFloat = 10
    /// 标题文字离左边多远：边距、箭头和间隔。
    static let indent = inset + 10 + 6

    let group: QueueGroup
    let isOpen: Bool
    /// 正开着的文件在这个会话里时，是它的名字。
    let reading: String?
    let action: () -> Void

    var body: some View {
        // 收起以后，也看得出正开着的文件在哪个会话里。
        let hidden = isOpen ? nil : reading
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold)).foregroundStyle(Palette.muted).frame(width: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.text).lineLimit(2)
                    Text(hidden.map { "正在看 \($0)" } ?? group.detail).font(.system(size: 11))
                        .foregroundStyle(hidden == nil ? Palette.muted : Palette.text).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if group.waitingCount > 0 {
                    Text("\(group.waitingCount)").font(.system(size: 11, weight: .medium)).monospacedDigit()
                        .foregroundStyle(Palette.text)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Palette.paper))
                }
            }
            .padding(.horizontal, SectionHeader.inset)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.band)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(group.title)\n\(group.detail)" + (group.waitingCount > 0 ? "\n\(group.waitingCount) 份等你批" : ""))
        .accessibilityLabel("\(group.title)，\(hidden.map { "正在看 \($0)" } ?? group.detail)"
            + (group.waitingCount > 0 ? "，\(group.waitingCount) 份等你批" : ""))
        .accessibilityValue(isOpen ? "已展开" : "已收起")
        .accessibilityAddTraits(.isHeader)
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
            .background {
                // 用正文的底色，和标题条的灰区分开，也看得出右边开着的就是它。
                if isSelected {
                    RoundedRectangle(cornerRadius: 5).fill(Palette.paper)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Palette.selectedLine))
                }
            }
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
