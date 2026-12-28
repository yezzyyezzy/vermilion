import Foundation

/// 左侧的一行：某次审阅里的一份文件。
public struct QueueEntry: Identifiable, Equatable, Sendable {
    public let session: String
    public let file: Int
    public let name: String
    public let detail: String
    public let isChanged: Bool
    /// 等用户批。这样的不会自动收起。
    public let isWaiting: Bool
    public let isPassed: Bool
    /// 整次审阅都已通过，留在左侧只为了找得回来，或者想补意见。
    public let isHistory: Bool
    public var id: String { "\(session)#\(file)" }

    /// recentlyPassed 是已结束的审阅里还要列出的文件，nil 表示这次审阅还没结束或正开着。
    static func list(_ open: OpenReview, recentlyPassed: [Int]?, isHistory: Bool = false) -> [QueueEntry] {
        let paths = open.session.request.paths, names = paths.map { ($0 as NSString).lastPathComponent }
        return (recentlyPassed ?? Array(open.documents.indices)).map { file in
            // 几份文件重名时，带上所在文件夹。
            let name = names.filter { $0 == names[file] }.count > 1
                ? paths[file].split(separator: "/").suffix(2).joined(separator: "/") : names[file]
            let isPassed = open.phase == .approved || open.phase == .reviewing && open.isApproved(file)
            return QueueEntry(session: open.session.id, file: file, name: name, detail: open.fileStatus(file),
                              isChanged: open.changed.contains(file) && !isPassed,
                              isWaiting: open.phase == .reviewing && !isPassed, isPassed: isPassed,
                              isHistory: isHistory || recentlyPassed != nil)
        }
    }
}

/// 左侧的一组：命令行工具里同一个会话送来的文件。
public struct QueueGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let entries: [QueueEntry]

    public var waitingCount: Int { entries.filter(\.isWaiting).count }
    var isPassed: Bool { entries.allSatisfy(\.isPassed) }
}

/// 左侧怎么显示：已通过的收起，可以只看一个会话。不碰界面，所以在 Linux 上也能测。
public struct QueueList: Equatable, Sendable {
    /// 一个会话里显示出来的行。passed 收起时，只剩正开着的那一份。
    public struct Section: Identifiable, Equatable, Sendable {
        public let group: QueueGroup
        public let entries: [QueueEntry]
        public let passed: [QueueEntry]
        public let passedCount: Int
        public var id: String { group.id }
    }

    public private(set) var groups: [QueueGroup] = []
    /// 只看哪个会话，nil 表示全部。
    public private(set) var filter: String?
    public var currentID: String?
    private var opened: Set<String> = []
    /// 用户自己收起的会话。
    private var folded: Set<String> = []
    private static let passedKey = "passed"

    public init() {}

    public var entries: [QueueEntry] { groups.flatMap(\.entries) }
    /// 可以拿来筛选的会话：还有文件没通过的。
    public var active: [QueueGroup] { groups.filter { !$0.isPassed } }
    /// 启动时先打开哪一份。
    public var first: QueueEntry? {
        entries.first(where: \.isWaiting) ?? entries.first { !$0.isHistory }
    }
    /// 除了开着的这份，左侧还有别的可看。
    public var hasOthers: Bool { entries.contains { $0.id != currentID } }
    /// 手上不止一份文件，左侧自动出现。只剩以前通过的，不自动出现。
    public var showsByItself: Bool { entries.filter { !$0.isHistory }.count > 1 }

    /// 上面：还有文件没通过的会话。
    public var sections: [Section] {
        active.filter { filter == nil || $0.id == filter }.map { group in
            let passed = group.entries.filter(\.isPassed)
            return Section(group: group, entries: group.entries.filter { !$0.isPassed },
                           passed: isOpen(group.id) ? passed : passed.filter { $0.id == currentID }, passedCount: passed.count)
        }
    }

    /// 最下面：全部通过的会话。筛选时不显示。
    public var passedSections: [Section] {
        guard filter == nil else { return [] }
        return groups.filter(\.isPassed).compactMap { group in
            let shown = isPassedOpen ? group.entries : group.entries.filter { $0.id == currentID }
            return shown.isEmpty ? nil : Section(group: group, entries: shown, passed: [], passedCount: 0)
        }
    }
    public var passedGroupCount: Int { filter == nil ? groups.filter(\.isPassed).count : 0 }

    /// 被筛掉的会话里，还有几份在等用户批。
    public var hiddenWaitingCount: Int {
        filter == nil ? 0 : active.filter { $0.id != filter }.map(\.waitingCount).reduce(0, +)
    }

    public mutating func update(_ groups: [QueueGroup]) {
        // 收起的会话里又有文件要批，自动展开，免得漏看。
        let known = Set(entries.filter(\.isWaiting).map(\.id))
        for group in groups where group.entries.contains(where: { $0.isWaiting && !known.contains($0.id) }) {
            folded.remove(group.id)
        }
        self.groups = groups
        // 这个会话批完了，或者只剩这一个，就回到全部，免得别的会话被漏看。
        if active.count < 2 || !active.contains(where: { $0.id == filter }) { filter = nil }
    }

    public mutating func show(only id: String?) {
        filter = active.contains { $0.id == id } ? id : nil
        if let filter { folded.remove(filter) }
    }

    /// 新送来的、刚打开的要看得见：不在筛选的会话里，就回到全部。
    public mutating func reveal(session: String) {
        if !groups.contains(where: { $0.id == filter && $0.entries.contains { $0.session == session } }) { filter = nil }
    }

    public func isFolded(_ group: String) -> Bool { folded.contains(group) }
    public mutating func toggleFold(_ group: String) {
        if folded.remove(group) == nil { folded.insert(group) }
    }
    public func isOpen(_ group: String) -> Bool { opened.contains("group " + group) }
    public var isPassedOpen: Bool { opened.contains(QueueList.passedKey) }
    public mutating func toggle(_ group: String) { flip("group " + group) }
    public mutating func togglePassed() { flip(QueueList.passedKey) }

    private mutating func flip(_ key: String) {
        if opened.remove(key) == nil { opened.insert(key) }
    }
}
