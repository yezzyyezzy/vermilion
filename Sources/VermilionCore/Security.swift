import Foundation

/// vermilion://session/<UUID>。任何网页都能触发这种链接，所以只认会话 ID，不认路径和参数。
public enum SessionLink {
    public static func url(sessionID: String) -> URL { URL(string: "vermilion://session/\(sessionID)")! }

    public static func sessionID(from url: URL) -> String? {
        let text = url.absoluteString
        let prefix = "vermilion://session/"
        guard text.lowercased().hasPrefix(prefix) else { return nil }
        return SessionStore.normalizedID(String(text.dropFirst(prefix.count)))
    }
}

public enum ContentPolicy {
    /// 报告里的链接，只有 http 和 https 能交给浏览器。
    public static func externalLink(_ raw: String) -> URL? {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    private static let imageTypes = [
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp",
        "svg": "image/svg+xml", "bmp": "image/bmp", "tif": "image/tiff", "tiff": "image/tiff",
        "heic": "image/heic", "avif": "image/avif",
    ]

    /// 本地图片只能在 Markdown 所在目录和它的子目录里，先解析符号链接再判断。
    public static func localImage(_ reference: String, documentPath: String) -> (path: String, mimeType: String)? {
        guard !reference.isEmpty, !reference.contains("\0") else { return nil }
        let folder = (documentPath as NSString).deletingLastPathComponent
        let joined = reference.hasPrefix("/") ? reference : folder + "/" + reference
        guard let root = try? resolveRealPath(folder), let real = try? resolveRealPath(joined),
              real.hasPrefix(root == "/" ? "/" : root + "/"),
              let type = imageTypes[(real as NSString).pathExtension.lowercased()] else { return nil }
        return (real, type)
    }
}
