import Foundation

/// 返回给命令行工具的文字。结构固定，便于模型阅读。
public enum ResultText {
    public static func format(_ result: ReviewResult, resultPath: String) -> String {
        let count = result.annotations.count
        let headline: String
        switch result.outcome {
        case .changesRequested: headline = count > 0 ? "需要修改（\(count) 条批注）" : "需要修改"
        case .approved: headline = count > 0 ? "通过（另有 \(count) 条批注，仅供参考）" : "通过"
        case .dismissed: headline = "用户放弃了这次审阅，没有给出结论"
        }
        let many = result.files.count > 1
        var out = ["审阅结果：\(headline)", "会话：\(result.sessionId)"]
        out.append(many ? "文件：\(result.files.count) 份，批注按文件分组列在下面" : "文件：\(result.files.first?.path ?? "")")
        out.append("完整结果：\(resultPath)")
        if !many { out.append(edited(result.files.first)) }
        if !result.overallComment.isEmpty { out += ["", "总体意见：\(result.overallComment)"] }
        for (index, file) in result.files.enumerated() {
            if many {
                out += ["", "== 文件 \(index + 1)/\(result.files.count)：\(file.path)", edited(file)]
                if file.annotations.isEmpty { out.append("这份没有批注。") }
            }
            for a in file.annotations {
                out += ["", "[\(a.id)] \(position(a)) · \(name(a.kind))", "原文：\(oneLine(a.quote))"]
                if let replacement = a.replacement { out.append("替换为：\(replacement)") }
                if !a.body.isEmpty { out.append("批注：\(a.body)") }
            }
        }
        return out.joined(separator: "\n")
    }

    /// 实时送出的一批批注。
    static func format(_ batch: LiveBatch, session: Session) -> String {
        (["新批注 \(batch.messages.count) 条，审阅还没结束。处理完调用 reply_and_wait，每条都要回应。", "会话：\(session.id)"]
            + body(batch, session)).joined(separator: "\n")
    }

    static func body(_ batch: LiveBatch, _ session: Session) -> [String] {
        (batch.userEdited ? ["用户刚直接改过文件，修改前请重新读取。"] : [])
            + approved(batch, session) + list(batch.messages, again: batch.again, session)
    }

    private static func approved(_ batch: LiveBatch, _ session: Session) -> [String] {
        let paths = batch.approvedFiles.filter { session.request.paths.indices.contains($0) }.sorted().map { session.request.paths[$0] }
        return paths.isEmpty ? [] : ["用户已经通过这几份，除了下面列出的批注，不要再改：" + paths.joined(separator: "、")]
    }

    /// 实时审阅的结论。leftover 是还没处理的批注。
    static func format(_ result: ReviewResult, leftover: [CommentMessage], session: Session) -> String {
        var out = [result.outcome == .approved ? "审阅结束：通过" : "审阅结束：用户放弃了这次审阅，没有给出结论", "会话：\(session.id)"]
        if !result.overallComment.isEmpty { out.append("总体意见：\(result.overallComment)") }
        if result.outcome == .approved, !leftover.isEmpty {
            out += ["还有 \(leftover.count) 条批注没处理。改好就结束，不用再送审，也不用再调用 reply_and_wait。"]
            out += list(leftover, again: [], session)
        } else {
            out.append("不要再改这些文件，也不用再调用 reply_and_wait。")
        }
        return out.joined(separator: "\n")
    }

    static func list(_ messages: [CommentMessage], again: Set<Int>, _ session: Session) -> [String] {
        let paths = session.request.paths
        var out = paths.count == 1 ? ["文件：\(paths[0])"] : []
        for message in messages {
            out.append("")
            let marks = (message.isFollowUp ? " · 接着这条往下说" : "") + (again.contains(message.seq) ? " · 送过一次，还没收到回应" : "")
            if let a = message.annotation {
                out.append("[\(a.id)] \(position(a)) · \(name(message.isFollowUp ? .comment : a.kind))\(marks)")
                if paths.count > 1, paths.indices.contains(message.file) { out.append("文件：\(paths[message.file])") }
                out.append("原文：\(oneLine(a.quote))")
            } else {
                out.append("[\(message.annotationId)] 总体意见\(marks)")
            }
            if !message.text.isEmpty {
                out.append((message.annotation?.kind == .replace && !message.isFollowUp ? "替换为：" : "批注：") + message.text)
            }
        }
        return out
    }

    private static func edited(_ file: FileResult?) -> String {
        file?.userEditedFile == true ? "用户直接改过文件：是。修改前请重新读取文件。" : "用户直接改过文件：否"
    }

    static func position(_ a: Annotation) -> String {
        let lines = a.startLine == a.endLine ? "第 \(a.startLine) 行" : "第 \(a.startLine)–\(a.endLine) 行"
        return a.orphaned ? "原文已变，找不到位置（原来在\(lines)）" : lines
    }

    static func name(_ kind: AnnotationKind) -> String {
        switch kind {
        case .comment: return "意见"
        case .replace: return "替换"
        case .delete: return "删除"
        }
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
