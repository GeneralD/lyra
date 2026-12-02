import Foundation
import Testing

@testable import DarwinGateway

@Suite("LineSplitter")
struct LineSplitterTests {
    /// Feeds `chunks` in order, then finishes, and returns every line it gave out.
    private func lines(_ chunks: [String]) -> [String] {
        lines(bytes: chunks.map { Array($0.utf8) })
    }

    private func lines(bytes chunks: [[UInt8]]) -> [String] {
        var splitter = LineSplitter()
        let complete = chunks.flatMap { splitter.append(Data($0)) }
        return complete + (splitter.finish().map { [$0] } ?? [])
    }

    @Test("ends a line at \\n and gives out only the lines a chunk completes")
    func completeLinesOnly() {
        var splitter = LineSplitter()
        #expect(splitter.append(Data("one\ntw".utf8)) == ["one"])
        #expect(splitter.append(Data("o\nthree".utf8)) == ["two"])
        #expect(splitter.finish() == "three")
        // A line that arrives in chunks with no `\n` among them is kept whole.
        #expect(lines(["a", "b", "c\nd"]) == ["abc", "d"])
    }

    @Test("drops the \\r of \\r\\n, even when the two arrive in different chunks")
    func crlf() {
        #expect(lines(["a\r\nb\r\n"]) == ["a", "b"])
        #expect(lines(["a\r", "\nb"]) == ["a", "b"])
    }

    @Test("skips empty lines")
    func emptyLines() {
        #expect(lines(["a\n\n\r\nb\n"]) == ["a", "b"])
    }

    @Test("ends a line at \\n only: a lone \\r, U+0085, U+2028 and U+2029 stay inside it")
    func otherBreaksStayInside() {
        #expect(lines(["a\rb\n"]) == ["a\rb"])
        // At EOF too: no `\n` follows the `\r`, so it is not the `\r` of a `\r\n`.
        #expect(lines(["a\r"]) == ["a\r"])
        #expect(lines(["a\u{85}b\u{2028}c\u{2029}d\n"]) == ["a\u{85}b\u{2028}c\u{2029}d"])
    }

    @Test("decodes a character whose bytes arrive in two chunks")
    func multiByteAcrossChunks() {
        // あ is E3 81 82 in UTF-8.
        #expect(lines(bytes: [[0xE3, 0x81], [0x82, 0x0A]]) == ["あ"])
    }

    @Test("repairs invalid UTF-8 with U+FFFD")
    func invalidUTF8() {
        #expect(lines(bytes: [Array("a".utf8) + [0xFF] + Array("\nb".utf8)]) == ["a\u{FFFD}", "b"])
    }

    @Test("finish gives out the unterminated last line once, and nothing when there is none")
    func finish() {
        var splitter = LineSplitter()
        #expect(splitter.append(Data("a\nb".utf8)) == ["a"])
        #expect(splitter.finish() == "b")
        #expect(splitter.finish() == nil)
        #expect(lines(["a\n"]) == ["a"])
        #expect(lines([]) == [])
    }
}
