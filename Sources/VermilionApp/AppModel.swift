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
    /// 一次审阅的第一行，前面留出间隔。
    var isFirst: Bool { file == 0 }
    var id: String { "\(session)#\(file)" }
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

// 全部用 ObservableObject。macOS 27 SDK 里的 @State 是宏，插件只随 Xcode 提供，
// 只装 Command Line Tools 的机器编译不了，所以界面代码里不用 @State。
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var queue: [QueueEntry] = []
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
    @Published var isFinishing = false
    @Published var overallComment = ""
    @Published var includeDrafts = true

    var onShowSetup: () -> Void = {}
    let web = WebBridge()
    private let store = SessionStore.standard()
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
            show(OpenReview(session: session, store: store, showing: controller?.path))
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
            show(OpenReview(session: session, store: store, showing: session.request.paths[entry.file]))
        } catch { notice = "\(error)" }
    }

    private func show(_ next: OpenReview?, reader nextReader: DocumentController? = nil) {
        commitComposer { [self] in
            review = next
            reader = nextReader
            overallComment = next?.overallComment ?? ""
            isFinishing = false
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
        if webReady, reload(force: false), let review {
            if review.phase == .reviewing { notice = "文件刚被改动，已重新加载" } else { review.noteChange(review.index) }
        }
        review?.checkOthers()
        if ticks % 3 == 1 {
            refreshRequest()
            refreshQueue()
        }
        updateStatus()
    }

    /// 审到一半对方补了回应，马上显示出来。
    private func refreshRequest() {
        guard let review, review.refreshRequest() else { return }
        do {
            if webReady, let call = try review.current.items() { web.run(call) }
        } catch { notice = "\(error)" }
        sync()
    }

    /// 待审的、对方正在改的，加上现在开着的这次。
    private func refreshQueue() {
        let now = Date()
        var sessions = store.pending() + store.revising(now: now)
        if let review, !sessions.contains(where: { $0.id == review.session.id }) { sessions.append(review.session) }
        let entries = sessions.flatMap { session -> [QueueEntry] in
            let open = review?.session.id == session.id ? review : nil
            let paths = session.request.paths, names = paths.map(\.lastPathComponent)
            return paths.indices.map { file in
                // 几份文件重名时，带上所在文件夹。
                let name = names.filter { $0 == names[file] }.count > 1
                    ? paths[file].split(separator: "/").suffix(2).joined(separator: "/") : names[file]
                return QueueEntry(session: session.id, file: file, name: name,
                                  detail: detail(session, file, open, now), isChanged: open?.changed.contains(file) ?? false)
            }
        }
        if entries != queue { queue = entries }
    }

    private func detail(_ session: Session, _ file: Int, _ open: OpenReview?, _ now: Date) -> String {
        if let open {
            let count = open.documents[file].review?.items.count ?? 0
            switch open.phase {
            case .reviewing: return count > 0 ? "\(count) 条批注" : open.viewed.contains(file) ? "没有批注" : "还没看"
            case .revising: return open.changed.contains(file) ? "已改动" : count > 0 ? "\(count) 条批注，还没改" : "没有批注"
            case .approved: return "已通过"
            case .dismissed: return "已放弃"
            }
        }
        let name = displayName(client: session.request.client)
        if store.isFinished(session) { return "\(name) 正在修改" }
        return store.waiter(session)?.isConnected(now: now) == true ? "\(name) 在等你" : "\(name) 已断开"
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
        updateStatus()
    }

    // MARK: 网页消息

    private func receive(_ message: WebMessage) {
        switch message {
        case .ready:
            webReady = true
            applyWidth()
            reload(force: true)
        case .openLink(let raw):
            if let url = ContentPolicy.externalLink(raw) { NSWorkspace.shared.open(url) }
        case .loadImage(let raw):
            if let url = ContentPolicy.externalLink(raw) { web.loadRemoteImage(url, source: raw) }
        default:
            do {
                if let call = try controller?.handle(message) { web.run(call) }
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

    func step(_ direction: Int) { web.call("step", direction) }
    func commentSelection() { web.call("comment", "") }
    func toggleComments() { web.call("toggleComments", "") }

    // MARK: 结论

    func beginFinish() {
        guard canFinish, !isFinishing else { return }
        commitComposer { [self] in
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
