import Foundation
import Testing
@testable import VermilionCore

@Suite struct EditTests {
    @Test func lineEndings() {
        func restore(_ text: String, _ original: String) -> String {
            String(decoding: MarkdownFile.restoreLineEndings(text, original: Data(original.utf8)), as: UTF8.self)
        }
        #expect(restore("a\nX\nc\n", "a\r\nb\r\nc\r\n") == "a\r\nX\r\nc\r\n")
        #expect(restore("a\nb\nnew\nc", "a\nb\nc") == "a\nb\nnew\nc")
        // 混用换行符的文件，没动的行保持原样。
        #expect(restore("a\nX\nc\nd\n", "a\r\nb\nc\nd\r\n") == "a\r\nX\nc\nd\r\n")
        #expect(restore("x\n", "\u{FEFF}y\r\n") == "\u{FEFF}x\r\n")
        #expect(restore("", "a\r\n") == "")
        #expect(restore("a\nb", "a") == "a\nb")
    }

    @Test func unsavedCopyKeepsTheFileType() throws {
        let box = try Sandbox()
        for (name, type) in [("a.json", "json"), ("b.md", "md"), ("Makefile", "txt")] {
            let session = try box.store.open(path: try box.write(name, "x"), client: "test")
            let kept = try Review(session: session, store: box.store).keepUnsaved("改过")
            #expect(kept.hasSuffix(".\(type)"))
            #expect(try String(contentsOfFile: kept, encoding: .utf8) == "改过")
        }
    }

    /// 按行看的文件：空行也是一块，行号精确。
    @Test func linesOfCode() throws {
        let source = "a\n\n  b\nc\n"
        var at = 0
        let blocks = source.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { index, line in
            defer { at += line.utf16.count + 1 }
            return TextBlock(start: at, end: at + line.utf16.count, startLine: index + 1, endLine: index + 1)
        }
        let page = try #require(RenderedText(text: source, blocks: blocks, source: source))
        #expect(page.lines(for: 0..<1) == 1...1)
        #expect(page.lines(for: 0..<8) == 1...4)
        #expect(page.lines(for: 5..<6) == 3...3)
        #expect(page.lines(for: 2..<2) == nil)
    }

    @Test func savesAndRefusesToOverwrite() throws {
        let box = try Sandbox()
        let path = try box.write("a.md", "一\r\n二\r\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        let file = try MarkdownFile.load(path)
        let saved = try MarkdownFile.save("一\n三\n", to: path, expectedHash: file.contentHash)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("一\r\n三\r\n".utf8))
        #expect(try MarkdownFile.load(path).contentHash == saved.contentHash)
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
        #expect(throws: VermilionError.self) { try MarkdownFile.save("x", to: path, expectedHash: file.contentHash) }
        #expect(try MarkdownFile.load(path).text == "一\n三\n")
    }

    @Test func editedMessages() {
        let edited = #"{"type":"edited","generation":1,"version":2,"markdown":"x","text":"x","blocks":[],"headings":[],"positions":{"a1":[0,1]}}"#
        #expect(WebMessage.decode(edited) == .edited(generation: 1, version: 2, markdown: "x", text: "x", blocks: [], headings: [], positions: ["a1": [0, 1]]))
        #expect(WebMessage.decode(edited.replacingOccurrences(of: "[0,1]", with: "[0]")) == nil)
        #expect(WebMessage.decodeList("[\(edited),{\"type\":\"ready\"}]")?.count == 2)
        #expect(WebMessage.decodeList("[]") == [])
        #expect(WebMessage.decodeList("[{\"type\":\"evil\"}]") == nil)
    }
}
