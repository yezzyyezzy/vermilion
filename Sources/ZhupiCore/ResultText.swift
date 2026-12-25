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
