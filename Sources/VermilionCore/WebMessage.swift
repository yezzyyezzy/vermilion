import Foundation

public struct Heading: Codable, Equatable, Sendable {
    public var level: Int
    public var text: String
    public var anchor: String
}

/// 网页发来的消息。只认下面几种，字段不对就整条丢弃。
/// generation 是排版的次数，用来丢掉文件重新加载之前发出的旧位置。
public enum WebMessage: Equatable {
    case ready
    case rendered(generation: Int, text: String, blocks: [TextBlock], headings: [Heading])
    /// 用户直接改了正文。positions 是每条批注在新文字里的位置；version 原样带回，网页用它判断位置过没过时。
    case edited(generation: Int, version: Int, markdown: String, text: String, blocks: [TextBlock], headings: [Heading],
                positions: [String: [Int]])
    case save(generation: Int, id: String?, start: Int, end: Int, kind: AnnotationKind, text: String, isDraft: Bool)
    case compose(generation: Int, id: String?, start: Int, end: Int, kind: AnnotationKind, text: String)
    case remove(id: String)
    /// 在一条已经送出的批注下面接着说。
    case reply(id: String, text: String)
    /// 这份文件里写了一半、还没发出的回复有几条。
    case unsaid(Int)
    case openLink(String)
    case loadImage(String)

    private struct Raw: Decodable {
        var type: String
        var generation: Int?
        var text: String?
        var blocks: [TextBlock]?
        var headings: [Heading]?
        var id: String?
        var start: Int?
        var end: Int?
        var kind: AnnotationKind?
        var isDraft: Bool?
        var url: String?
        var count: Int?
        var version: Int?
        var markdown: String?
        var positions: [String: [Int]]?
    }

    public static func decode(_ json: String) -> WebMessage? {
        (try? JSONDecoder().decode(Raw.self, from: Data(json.utf8))).flatMap(convert)
    }

    /// commit() 一次返回几条消息。有一条看不懂就整批不要。
    public static func decodeList(_ json: String) -> [WebMessage]? {
        guard let raws = try? JSONDecoder().decode([Raw].self, from: Data(json.utf8)) else { return nil }
        let messages = raws.compactMap(convert)
        return messages.count == raws.count ? messages : nil
    }

    private static func convert(_ raw: Raw) -> WebMessage? {
        switch raw.type {
        case "ready": return .ready
        case "rendered", "edited":
            guard let g = raw.generation, let text = raw.text, let blocks = raw.blocks, let headings = raw.headings
            else { return nil }
            if raw.type == "edited" {
                guard let version = raw.version, let markdown = raw.markdown, let positions = raw.positions,
                      positions.values.allSatisfy({ $0.count == 2 }) else { return nil }
                return .edited(generation: g, version: version, markdown: markdown, text: text, blocks: blocks,
                               headings: headings, positions: positions)
            }
            return .rendered(generation: g, text: text, blocks: blocks, headings: headings)
        case "save", "compose":
            guard let g = raw.generation, let start = raw.start, let end = raw.end, let kind = raw.kind,
                  let text = raw.text else { return nil }
            if raw.type == "compose" {
                return .compose(generation: g, id: raw.id, start: start, end: end, kind: kind, text: text)
            }
            guard let isDraft = raw.isDraft else { return nil }
            return .save(generation: g, id: raw.id, start: start, end: end, kind: kind, text: text, isDraft: isDraft)
        case "remove": return raw.id.map { .remove(id: $0) }
        case "reply":
            guard let id = raw.id, let text = raw.text else { return nil }
            return .reply(id: id, text: text)
        case "unsaid": return raw.count.map { .unsaid($0) }
        case "openLink": return raw.url.map { .openLink($0) }
        case "loadImage": return raw.url.map { .loadImage($0) }
        default: return nil
        }
    }
}
