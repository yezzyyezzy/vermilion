import Foundation

/// 用户和对方同时改了一份文件时，按行合并。改动隔着至少一行没动过的内容才算互不相干，
/// 挨着或重叠就返回 nil，不猜谁对。
enum Merge {
    private struct Hunk {
        var old: Range<Int>
        var new: ArraySlice<Substring>
    }

    static func lines(base: String, mine: String, theirs: String) -> String? {
        if mine == base || mine == theirs { return theirs }
        if theirs == base { return mine }
        let old = split(base)
        let a = hunks(old, split(mine)), b = hunks(old, split(theirs))
        var out: [Substring] = [], at = 0, i = 0, j = 0
        while i < a.count || j < b.count {
            let next: Hunk
            if i < a.count, j < b.count, touches(a[i], b[j]) {
                guard a[i].old == b[j].old, a[i].new == b[j].new else { return nil }
                next = a[i]
                i += 1; j += 1
            } else if j >= b.count || i < a.count && a[i].old.lowerBound < b[j].old.lowerBound {
                next = a[i]
                i += 1
            } else {
                next = b[j]
                j += 1
            }
            out += old[at..<next.old.lowerBound]
            out += next.new
            at = next.old.upperBound
        }
        out += old[at...]
        return out.joined(separator: "\n")
    }

    private static func split(_ text: String) -> [Substring] { text.split(separator: "\n", omittingEmptySubsequences: false) }

    private static func touches(_ a: Hunk, _ b: Hunk) -> Bool {
        a.old.lowerBound <= b.old.upperBound && b.old.lowerBound <= a.old.upperBound
    }

    /// 改动的几段，按位置排好，互不挨着。
    private static func hunks(_ old: [Substring], _ new: [Substring]) -> [Hunk] {
        // 先去掉头尾相同的部分，长文件里只改一处时不用整份比。
        var head = 0
        while head < min(old.count, new.count), old[head] == new[head] { head += 1 }
        var tail = 0
        while tail < min(old.count, new.count) - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        let difference = Array(new[head..<(new.count - tail)]).difference(from: Array(old[head..<(old.count - tail)]))
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset + head)
            case .insert(let offset, _, _): inserted.insert(offset + head)
            }
        }
        var result: [Hunk] = [], i = 0, j = 0
        while i < old.count || j < new.count {
            guard removed.contains(i) || inserted.contains(j) else { i += 1; j += 1; continue }
            let from = i, start = j
            while removed.contains(i) || inserted.contains(j) {
                if removed.contains(i) { i += 1 } else { j += 1 }
            }
            result.append(Hunk(old: from..<i, new: new[start..<j]))
        }
        return result
    }
}
