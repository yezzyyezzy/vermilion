import AppKit
import Combine
import VermilionCore

/// 左侧的一行：某次审阅里的一份文件。
struct QueueEntry: Identifiable, Equatable {
    let session: String
    let file: Int
    let name: String
    let detail: String
    let isChanged: Bool
    var id: String { "\(session)#\(file)" }
}

/// 左侧的一组：命令行工具里同一个会话送来的文件。
struct QueueGroup: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let entries: [QueueEntry]
}

/// 正文宽度。rawValue 会存进偏好设置，也传给网页，各是多宽写在 theme.css 里。
enum PageWidth: String, CaseIterable, Identifiable {
    case standard, medium, wide, fit
    var id: String { rawValue }
    var title: String {
        switch self {
        case .standard: return "标准"
        case .medium: return "较宽"
        case .wide: return "宽"
        case .fit: return "自适应页面宽度"
        }
    }
}

/// 深浅色。整个应用一起换，网页和流程图跟着应用走。
enum Theme: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
    /// nil 就是跟随系统。
    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// 正文字体。rawValue 会存进偏好设置，也传给网页。代码总是等宽字体，不受影响。
enum TextFont: String, CaseIterable, Identifiable {
    case sans, serif
    var id: String { rawValue }
    var title: String { self == .sans ? "黑体" : "宋体" }
}

/// 正文字号，单位像素。
enum TextSize {
    static let standard = 16
    static let range = 15...21
    static func clamp(_ size: Int) -> Int { min(max(size, range.lowerBound), range.upperBound) }
}

// 全部用 ObservableObject。macOS 27 SDK 里的 @State 是宏，插件只随 Xcode 提供，
// 只装 Command Line Tools 的机器编译不了，所以界面代码里不用 @State。
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var groups: [QueueGroup] = []
    var queue: [QueueEntry] { groups.flatMap(\.entries) }
    @Published private(set) var currentID: String?          // 左侧那一行的 ID，或只阅读时的文件路径
    @Published private(set) var title = ""
    @Published private(set) var status = ""
    @Published private(set) var annotationCount = 0
    @Published private(set) var draftCount = 0
    /// 有卡片可看，包括上一轮的回应。
    @Published private(set) var hasCards = false
    @Published private(set) var unviewed: [String] = []
    @Published private(set) var canFinish = false
    @Published private(set) var canUnlock = false
    @Published private(set) var emptyMessage = "没有待审的文件"
    @Published private(set) var fileError: String?
    @Published var notice: String?
    @Published var sidebarVisible = true
    @Published var pageWidth = UserDefaults.standard.string(forKey: "pageWidth").flatMap(PageWidth.init) ?? .standard {
        didSet {
            UserDefaults.standard.set(pageWidth.rawValue, forKey: "pageWidth")
            applyWidth()
        }
    }
    @Published var theme = UserDefaults.standard.string(forKey: "theme").flatMap(Theme.init) ?? .system {
        didSet {
            UserDefaults.standard.set(theme.rawValue, forKey: "theme")
            applyTheme()
        }
    }
    @Published var textFont = UserDefaults.standard.string(forKey: "textFont").flatMap(TextFont.init) ?? .sans {
        didSet {
            UserDefaults.standard.set(textFont.rawValue, forKey: "textFont")
            applyText()
        }
    }
    @Published private(set) var textSize = TextSize.clamp(UserDefaults.standard.object(forKey: "textSize") as? Int ?? TextSize.standard)
    /// 顶栏的「显示设置」开着没有。
    @Published var isShowingLook = false
    @Published var isFinishing = false
    @Published var overallComment = ""
    @Published var includeDrafts = true
    /// 实时审阅：批注随时送出，每份文件单独通过。
    @Published private(set) var isLive = false
    @Published private(set) var isApproved = false
    /// 当前这份文件里写好没送的、送出还没回应的、写了一半没发的回复。
    @Published private(set) var heldCount = 0
    @Published private(set) var waitingCount = 0
    @Published private(set) var unsaidCount = 0
    /// 除了当前这份，还没通过的文件。
    @Published private(set) var othersLeft: [String] = []
    @Published var isWritingOverall = false
    @Published var overallNote = ""
    /// 写完一条就送，还是攒着等用户点「送出」。
    @Published private(set) var sendsImmediately = UserDefaults.standard.object(forKey: "sendsImmediately") as? Bool ?? true

    var onShowSetup: () -> Void = {}
    let web = WebBridge()
    private let store = SessionStore.standard()
    private lazy var reviews = ReviewQueue(store: store)
    private var review: OpenReview?
    private var reader: DocumentController?       // 从「打开…」进来的，只阅读
    private var controller: DocumentController? { review?.current ?? reader }
    private var webReady = false
    private var timer: Timer?
    private var ticks = 0
    private var failures = 0

    init() {
        web.onMessage = { [weak self] in self?.receive($0) }
        web.onCrash = { [weak self] in self?.webReady = false }
        web.documentPath = { [weak self] in self?.controller?.path }
        web.loadPage()
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        tick()
        if controller == nil, let first = queue.first { select(first) }
    }

    // MARK: 打开

    func open(_ url: URL) {
        do {
            if url.isFileURL {
                let path = try resolveRealPath(url.path)
                show(nil, reader: DocumentController(path: path, review: nil))
                return
            }
            guard let id = SessionLink.sessionID(from: url) else { return }
            let session = try store.session(id: id)
            guard !store.isFinished(session) else {
                notice = "这次审阅已经有结论了"
                return
            }
            if let review, review.session.id == id {
                refreshRequest()
                refreshQueue()
                return
            }
            // 手上那份批了几条，或正看着别的文件被修改，就不打断，新来的排进左侧。
            // 正在看的这份改完又送审，直接接上。
            if let review, isBusy(review), !continues(review, session) {
                sidebarVisible = true
                refreshQueue()
                notice = "\(session.request.paths[0].lastPathComponent) 也在等你审，已排在左侧"
                return
            }
            let next = reviews.review(session)
            next.select(session.request.paths.firstIndex { $0 == controller?.path } ?? 0)
            show(next)
        } catch { notice = "\(error)" }
    }

    private func isBusy(_ review: OpenReview) -> Bool {
        switch review.phase {
        case .reviewing: return !review.items.isEmpty || isFinishing
        case .revising: return true
        case .approved, .dismissed: return false
        }
    }

    private func continues(_ review: OpenReview, _ next: Session) -> Bool {
        review.phase == .revising && (next.request.previousSessionId == review.session.id
            || !Set(next.request.paths).isDisjoint(with: review.session.request.paths))
    }

    func select(_ entry: QueueEntry) {
        guard entry.id != currentID else { return }
        if let review, review.session.id == entry.session {
            commitComposer { [self] in
                review.select(entry.file)
                shown()
            }
            return
        }
        do {
            let session = try store.session(id: entry.session)
            let next = reviews.review(session)
            next.select(entry.file)
            show(next)
        } catch { notice = "\(error)" }
    }

    private func show(_ next: OpenReview?, reader nextReader: DocumentController? = nil) {
        commitComposer { [self] in
            review = next
            reader = nextReader
            next?.sendsImmediately = sendsImmediately
            overallComment = next?.overallComment ?? ""
            isFinishing = false
            isWritingOverall = false
            shown()
        }
    }

    /// 换了文件或状态以后，把界面和网页都更新一遍。
    private func shown() {
        currentID = review.map { "\($0.session.id)#\($0.index)" } ?? reader?.path
        title = controller?.path.lastPathComponent ?? ""
        notice = nil
        failures = 0
        reload(force: true)
        refreshQueue()
        sync()
    }

    // MARK: 定时检查

    private func tick() {
        ticks += 1
        if webReady, reload(force: false), let review, review.phase == .reviewing, !review.isLive { notice = "文件刚被改动，已重新加载" }
        review?.checkChanges()
        if review?.refreshReplies() == true { showItems() }
        if ticks % 3 == 1 {
            refreshRequest()
            refreshQueue()
        }
        updateStatus()
    }

    /// 审到一半对方补了回应，马上显示出来。
    private func refreshRequest() {
        guard let review, review.refreshRequest() else { return }
        showItems()
    }

    /// 批注和对话有变化，正文没变。
    private func showItems() {
        do {
            if webReady, let call = try review?.current.items() { web.run(call) }
        } catch { notice = "\(error)" }
        sync()
    }

    private func refreshQueue() {
        let groups = Conversation.group(reviews.refresh(current: review)).map { conversation -> QueueGroup in
            let entries = conversation.reviews.flatMap { open -> [QueueEntry] in
                let paths = open.session.request.paths, names = paths.map(\.lastPathComponent)
                return open.documents.indices.map { file in
                    // 几份文件重名时，带上所在文件夹。
                    let name = names.filter { $0 == names[file] }.count > 1
                        ? paths[file].split(separator: "/").suffix(2).joined(separator: "/") : names[file]
                    return QueueEntry(session: open.session.id, file: file, name: name,
                                      detail: open.fileStatus(file), isChanged: open.changed.contains(file))
                }
            }
            return QueueGroup(id: conversation.id, title: conversation.title, detail: conversation.detail, entries: entries)
        }
        if groups != self.groups { self.groups = groups }
    }

    private func updateStatus() {
        let text = review?.status() ?? (reader == nil ? "" : "只阅读")
        if text != status { status = text }
    }

    /// 返回 true 表示内容变了，已经让网页重新排版。
    @discardableResult
    private func reload(force: Bool) -> Bool {
        guard webReady, let controller else { return false }
        do {
            let call = try controller.load(force: force)
            failures = 0
            if fileError != nil { fileError = nil }
            guard let call else { return false }
            web.run(call)
            return true
        } catch {
            // 有些工具先删旧文件再写新的，那一瞬间读不到不算错。
            failures += 1
            let message = "\(error)"
            if force || failures > 3, fileError != message { fileError = message }
            return false
        }
    }

    private func sync() {
        let items = review?.items ?? []
        annotationCount = items.count
        draftCount = items.filter(\.isDraft).count
        hasCards = !items.isEmpty || review?.current.earlier.isEmpty == false
        canFinish = review?.phase == .reviewing
        canUnlock = review.map { $0.phase != .reviewing && !$0.isUnlocked } ?? false
        unviewed = canFinish ? review?.unviewed.map(\.lastPathComponent) ?? [] : []
        isLive = canFinish && review?.isLive == true
        if isLive, let review {
            let file = review.index
            isApproved = review.isApproved(file)
            heldCount = review.held(in: file).count
            draftCount = review.unsent(in: file).filter(\.isDraft).count
            waitingCount = review.waitingCount(in: file)
            othersLeft = review.documents.indices.filter { $0 != file && !review.isApproved($0) }
                .map { review.documents[$0].path.lastPathComponent }
        } else {
            (isApproved, heldCount, waitingCount, othersLeft) = (false, 0, 0, [])
        }
        updateStatus()
    }

    // MARK: 网页消息

    private func receive(_ message: WebMessage) {
        switch message {
        case .ready:
            webReady = true
            applyWidth()
            applyText()
            reload(force: true)
        case .openLink(let raw):
            if let url = ContentPolicy.externalLink(raw) { NSWorkspace.shared.open(url) }
        case .loadImage(let raw):
            if let url = ContentPolicy.externalLink(raw) { web.loadRemoteImage(url, source: raw) }
        case .unsaid(let count):
            unsaidCount = count
        default:
            do {
                if let call = try review.map({ try $0.handle(message) }) ?? reader?.handle(message) { web.run(call) }
            } catch { notice = "\(error)" }
            sync()
        }
    }

    func saveEverything(then next: @escaping () -> Void) { commitComposer(then: next) }

    /// 正在写的批注先收好，再做会换掉页面或结束审阅的事。
    private func commitComposer(then next: @escaping () -> Void) {
        guard webReady, controller?.review != nil else { return next() }
        web.commit { [weak self] messages in
            messages.forEach { self?.receive($0) }
            next()
        }
    }

    private func applyWidth() {
        if webReady { web.call("setWidth", pageWidth.rawValue) }
    }

    /// 要赶在显示窗口之前调用一次，免得先闪一下另一种颜色。
    func applyTheme() { NSApp.appearance = theme.appearance }

    func setTextSize(_ size: Int) {
        let size = TextSize.clamp(size)
        guard size != textSize else { return }
        textSize = size
        UserDefaults.standard.set(size, forKey: "textSize")
        applyText()
    }

    private func applyText() {
        if webReady { web.call("setText", textFont.rawValue, textSize) }
    }

    func step(_ direction: Int) { web.call("step", direction) }
    func commentSelection() { web.call("comment", "") }
    func toggleComments() { web.call("toggleComments", "") }

    // MARK: 结论

    func beginFinish() {
        guard canFinish, !isFinishing, !isApproved else { return }
        commitComposer { [self] in
            sync()
            // 没有要确认的，而且还能撤回，就不多问一句。
            if isLive, !othersLeft.isEmpty, heldCount + draftCount + waitingCount + unsaidCount == 0 { return approve(all: false) }
            includeDrafts = true
            isFinishing = true
        }
    }

    func cancelFinish() {
        saveOverallComment()
        isFinishing = false
    }

    /// 写好结论后窗口留着，用户接着看对方怎么改。
    func finish(_ outcome: Outcome) {
        guard let review, canFinish else { return }
        saveOverallComment()
        do {
            try review.finish(outcome, includeDrafts: includeDrafts)
            isFinishing = false
            shown()
            let waiting = store.pending().count
            if waiting > 0 {
                sidebarVisible = true
                notice = "还有 \(waiting) 次审阅在等你，在左侧"
            }
        } catch {
            isFinishing = false
            notice = "\(error)"
        }
    }

    // MARK: 实时

    /// 换送法。改成「写完就送」时，攒着的马上送出去。
    func setSendsImmediately(_ on: Bool) {
        guard on != sendsImmediately else { return }
        UserDefaults.standard.set(on, forKey: "sendsImmediately")
        sendsImmediately = on
        review?.sendsImmediately = on
        if on, isLive { attempt { try $0.sendHeld() } }
    }

    /// 送出当前这份文件攒着的批注，别的文件不动。
    func sendHeld() {
        guard isLive, !isApproved else { return }
        commitComposer { [self] in attempt { try $0.sendHeld(in: $0.index) } }
    }

    func beginOverall() {
        guard isLive, !isWritingOverall else { return }
        commitComposer { [self] in isWritingOverall = true }
    }

    func sendOverall() {
        attempt {
            try $0.sendOverall(overallNote)
            overallNote = ""
        }
        isWritingOverall = false
    }

    /// 通过当前这份，或者连同其余的一起。全部通过了，这次审阅才结束。
    func approve(all: Bool) {
        guard isLive, let review else { return }
        do {
            let file = review.index
            for other in review.documents.indices where all && other != file && !review.isApproved(other) {
                try review.approve(other, includeDrafts: includeDrafts)
            }
            try review.approve(file, includeDrafts: includeDrafts)
        } catch { notice = "\(error)" }
        let failure = notice
        isFinishing = false
        shown()
        notice = failure
    }

    func approveAll() {
        commitComposer { [self] in
            includeDrafts = true
            approve(all: true)
        }
    }

    func reopen() {
        guard isLive, isApproved, let review else { return }
        attempt { try $0.reopen(review.index) }
        shown()
    }

    private func attempt(_ action: (OpenReview) throws -> Void) {
        guard let review else { return }
        do { try action(review) } catch { notice = "\(error)" }
        showItems()
        refreshQueue()
    }

    /// 正文默认锁住，免得和对方互相覆盖。用户点「自己改」才打开。
    func unlock() {
        guard canUnlock else { return }
        review?.unlock()
        shown()
    }

    func dismissReview() {
        guard canFinish else { return }
        commitComposer { [self] in finish(.dismissed) }
    }

    private func saveOverallComment() {
        do { try review?.setOverallComment(overallComment) } catch { notice = "\(error)" }
    }
}

extension String {
    var lastPathComponent: String { (self as NSString).lastPathComponent }
}
