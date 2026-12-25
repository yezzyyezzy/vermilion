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
