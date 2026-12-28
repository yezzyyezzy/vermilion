import AppKit
import SwiftUI
import VermilionCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let model = AppModel()
    private var quitting = false
    private var window: NSWindow?
    private let setup = SetupModel()
    private var setupWindow: NSWindow?

    // 冷启动时，系统可能先送来链接，再通知启动完成。model 从一开始就在，两种顺序都能接住。
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { model.open(url) }
        showWindow()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        model.applyTheme()
        NSApp.mainMenu = makeMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.onShowSetup = { [weak self] in self?.showSetup(nil) }
        model.start()
        showWindow()
        // 稍等一下：如果是命令行工具叫起来的，先让用户看要审的文件。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
            if model.currentID == nil, setup.wantsAttention { showSetup(nil) }
        }
    }

    /// 关窗口不等于放弃审阅，应用留着，点程序坞图标就回来。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// 退出前把刚打的字存好。网页一秒内没有答复就不再等。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 先返回 terminateLater，再回话。
        DispatchQueue.main.async { self.model.saveEverything { self.quit() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.quit() }
        return .terminateLater
    }

    private func quit() {
        guard !quitting else { return }
        quitting = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    private func showWindow() {
        if window == nil {
            let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 860),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                   backing: .buffered, defer: false)
            created.title = "Vermilion"
            created.isReleasedWhenClosed = false
            created.contentMinSize = NSSize(width: 640, height: 420)
            created.contentView = NSHostingView(rootView: RootView(model: model))
            created.center()
            created.setFrameAutosaveName("main")
            window = created
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
        NSApp.activate()
    }

    @objc private func showSetup(_ sender: Any?) {
        if setupWindow == nil {
            let created = NSWindow(contentViewController: NSHostingController(rootView: SetupView(model: setup)))
            created.title = "接入命令行工具"
            created.styleMask = [.titled, .closable]
            created.isReleasedWhenClosed = false
            created.center()
            setupWindow = created
        }
        setup.refresh()
        setupWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    // MARK: 菜单

    private func makeMenu() -> NSMenu {
        let main = NSMenu()

        func add(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = menu
            main.addItem(holder)
            return menu
        }
        // target 为 nil 的交给当前得到焦点的控件，例如拷贝和粘贴。
        func system(_ title: String, _ selector: Selector, _ key: String,
                    _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        func own(_ title: String, _ selector: Selector, _ key: String = "",
                 _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = system(title, selector, key, modifiers)
            item.target = self
            return item
        }

        _ = add("Vermilion", [
            system("关于 Vermilion", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
            .separator(),
            own("接入命令行工具…", #selector(showSetup(_:))),
            .separator(),
            system("隐藏 Vermilion", #selector(NSApplication.hide(_:)), "h"),
            system("隐藏其他", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            .separator(),
            system("退出 Vermilion", #selector(NSApplication.terminate(_:)), "q"),
        ])
        _ = add("文件", [
            own("打开…", #selector(openFile(_:)), "o"),
            .separator(),
            system("关闭窗口", #selector(NSWindow.performClose(_:)), "w"),
        ])
        _ = add("编辑", [
            system("撤销", Selector(("undo:")), "z"),
            system("重做", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            system("剪切", #selector(NSText.cut(_:)), "x"),
            system("拷贝", #selector(NSText.copy(_:)), "c"),
            system("粘贴", #selector(NSText.paste(_:)), "v"),
            system("全选", #selector(NSText.selectAll(_:)), "a"),
        ])
        func choice(_ title: String, _ value: Any) -> NSMenuItem {
            let item = own(title, #selector(setLook(_:)))
            item.representedObject = value
            return item
        }
        // 美式键盘上加号要按 Shift。藏一个 ⌘=，不按 Shift 也能放大。
        let plainLarger = own("放大文字", #selector(enlargeText(_:)), "=")
        plainLarger.isHidden = true
        plainLarger.allowsKeyEquivalentWhenHidden = true
        _ = add("显示", Theme.allCases.map { choice("主题：\($0.title)", $0) } + [.separator()]
            + TextFont.allCases.map { choice("正文字体：\($0.title)", $0) } + [
                .separator(),
                own("放大文字", #selector(enlargeText(_:)), "+"),
                plainLarger,
                own("缩小文字", #selector(shrinkText(_:)), "-"),
                own("恢复默认字号", #selector(resetTextSize(_:)), "0"),
                .separator(),
            ] + PageWidth.allCases.map { choice("正文宽度：\($0.title)", $0) })
        _ = add("审阅", [
            own("完成或通过…", #selector(finish(_:)), "\r", [.command, .shift]),
            own("送出这份的批注", #selector(sendHeld(_:)), "\r", [.command, .option]),
            own("整篇意见…", #selector(writeOverall(_:))),
            own("全部通过…", #selector(approveAll(_:))),
            own("结束审阅", #selector(endReview(_:))),
            .separator(),
            own("批注选中的文字", #selector(commentSelection(_:)), "m", [.command, .option]),
            own("显示或隐藏批注", #selector(toggleComments(_:)), "c", [.option, .shift]),
            .separator(),
            own("上一条批注", #selector(previousAnnotation(_:)), "\u{F700}", .option),
            own("下一条批注", #selector(nextAnnotation(_:)), "\u{F701}", .option),
            .separator(),
            own("放弃这次审阅…", #selector(dismissReview(_:))),
        ])
        NSApp.windowsMenu = add("窗口", [
            system("最小化", #selector(NSWindow.performMiniaturize(_:)), "m"),
            system("缩放", #selector(NSWindow.performZoom(_:)), ""),
        ])
        return main
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(finish(_:)): return model.canFinish && (!model.isApproved || model.isStandby)
        case #selector(commentSelection(_:)): return model.canFinish
        case #selector(endReview(_:)): return model.isStandby
        case #selector(dismissReview(_:)): return model.canFinish
        case #selector(sendHeld(_:)): return model.isLive && model.heldCount > 0
        case #selector(writeOverall(_:)): return model.isLive
        case #selector(approveAll(_:)): return model.isLive && !model.othersLeft.isEmpty
        case #selector(toggleComments(_:)): return model.hasCards
        case #selector(previousAnnotation(_:)), #selector(nextAnnotation(_:)): return model.hasCards
        case #selector(setLook(_:)):
            let isOn: Bool
            switch menuItem.representedObject {
            case let theme as Theme: isOn = theme == model.theme
            case let font as TextFont: isOn = font == model.textFont
            case let width as PageWidth: isOn = width == model.pageWidth
            default: isOn = false
            }
            menuItem.state = isOn ? .on : .off
            return true
        case #selector(enlargeText(_:)): return model.textSize < TextSize.range.upperBound
        case #selector(shrinkText(_:)): return model.textSize > TextSize.range.lowerBound
        case #selector(resetTextSize(_:)): return model.textSize != TextSize.standard
        default: return true
        }
    }

    @objc private func openFile(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "打开一份 Markdown、代码、JSON 或 YAML，只阅读，不批注"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.open(url)
        showWindow()
    }

    @objc private func finish(_ sender: Any?) {
        showWindow()
        if model.isStandby { model.endReview() } else { model.beginFinish() }
    }
    @objc private func endReview(_ sender: Any?) {
        showWindow()
        model.endReview()
    }

    @objc private func setLook(_ sender: NSMenuItem) {
        switch sender.representedObject {
        case let theme as Theme: model.theme = theme
        case let font as TextFont: model.textFont = font
        case let width as PageWidth: model.pageWidth = width
        default: break
        }
    }
    @objc private func enlargeText(_ sender: Any?) { model.setTextSize(model.textSize + 1) }
    @objc private func shrinkText(_ sender: Any?) { model.setTextSize(model.textSize - 1) }
    @objc private func resetTextSize(_ sender: Any?) { model.setTextSize(TextSize.standard) }
    @objc private func sendHeld(_ sender: Any?) { model.sendHeld() }
    @objc private func writeOverall(_ sender: Any?) { model.beginOverall() }
    @objc private func approveAll(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "全部通过？"
        alert.informativeText = "没送出的批注和草稿一起送给对方改。对方继续待命，你还能接着提意见。" + (model.unviewed.isEmpty ? "" : "还没打开看过：\(model.unviewed.joined(separator: "、"))")
        alert.addButton(withTitle: "全部通过")
        alert.addButton(withTitle: "继续审阅")
        if alert.runModal() == .alertFirstButtonReturn { model.approveAll() }
    }
    @objc private func commentSelection(_ sender: Any?) { model.commentSelection() }
    @objc private func toggleComments(_ sender: Any?) { model.toggleComments() }
    @objc private func previousAnnotation(_ sender: Any?) { model.step(-1) }
    @objc private func nextAnnotation(_ sender: Any?) { model.step(1) }

    @objc private func dismissReview(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "放弃这次审阅？"
        alert.informativeText = "对方会收到「用户放弃了这次审阅」，已写的批注作为记录一起送回。"
        alert.addButton(withTitle: "放弃审阅")
        alert.addButton(withTitle: "继续审阅")
        if alert.runModal() == .alertFirstButtonReturn { model.dismissReview() }
    }
}
