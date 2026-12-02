import Foundation

/// Splits a child's output into lines as its bytes arrive, chunk by chunk.
///
/// A line ends at `\n`, and a `\r` just before it is dropped, so `\r\n` ends a line too.
/// Nothing else ends one: the MediaRemote helper writes one JSON frame per line, and a
/// frame's strings may hold `\r`, U+0085, U+2028 or U+2029 (the helper escapes the last
/// three anyway). Empty lines are skipped and invalid UTF-8 is repaired with U+FFFD, as
/// `FileHandle.AsyncBytes.lines` did before #401. `\n` is a single byte that never occurs
/// inside a multi-byte UTF-8 sequence, so a character split across two chunks is decoded
/// whole.
struct LineSplitter: Sendable {
    private var pending = Data()

    /// Takes the next chunk and returns the lines it completes. Only the new chunk is searched
    /// for a `\n`, so a long line that arrives in many small chunks is not scanned again with
    /// each of them.
    mutating func append(_ chunk: Data) -> [String] {
        guard let lastNewline = chunk.lastIndex(of: UInt8(ascii: "\n")) else {
            pending.append(chunk)
            return []
        }
        let complete = pending + chunk[..<lastNewline]
        pending = Data(chunk[chunk.index(after: lastNewline)...])
        return complete.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
            .compactMap(Self.line(from:))
    }

    /// Returns the last line when the output ended without a `\n`, and empties the buffer. A
    /// `\r` at its end stays, since no `\n` follows it.
    mutating func finish() -> String? {
        defer { pending = Data() }
        return pending.isEmpty ? nil : String(decoding: pending, as: UTF8.self)
    }

    private static func line(from bytes: Data.SubSequence) -> String? {
        let trimmed = bytes.last == UInt8(ascii: "\r") ? bytes.dropLast() : bytes
        return trimmed.isEmpty ? nil : String(decoding: trimmed, as: UTF8.self)
    }
}
