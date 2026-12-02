import Foundation
import TestSupport
import Testing

@testable import DarwinGateway

@Suite("PipeLineReader")
struct PipeLineReaderTests {
    @Test("a handler call that comes after stop() reads nothing from the closed pipe", .timeLimit(.minutes(1)))
    func handlerAfterStopReadsNothing() throws {
        let pipe = Pipe()
        let lines = Collector<String>()
        let ends = Collector<Void>()
        let reader = PipeLineReader(pipe.fileHandleForReading)
        reader.start(onLine: { lines.append($0) }, onEnd: { ends.append(()) })
        // A call the dispatch source had already queued when `stop()` ran. Without the
        // check it reads the closed handle as EOF and calls `onEnd` after `stop()`.
        let queued = try #require(pipe.fileHandleForReading.readabilityHandler)

        reader.stop()
        queued(pipe.fileHandleForReading)

        #expect(pipe.fileHandleForReading.readabilityHandler == nil)
        #expect(lines.values.isEmpty)
        #expect(ends.count == 0)
    }

    @Test("gives out each line, the unterminated last one at EOF, then ends once", .timeLimit(.minutes(1)))
    func linesThenEnd() async throws {
        let pipe = Pipe()
        let lines = Collector<String>()
        let ends = Collector<Void>()
        let reader = PipeLineReader(pipe.fileHandleForReading)
        reader.start(onLine: { lines.append($0) }, onEnd: { ends.append(()) })
        let handler = try #require(pipe.fileHandleForReading.readabilityHandler)

        try pipe.fileHandleForWriting.write(contentsOf: Data("one\ntwo\nthree".utf8))
        try pipe.fileHandleForWriting.close()
        await ends.waitForCount(1)

        #expect(lines.values == ["one", "two", "three"])
        #expect(pipe.fileHandleForReading.readabilityHandler == nil)
        // A call queued before the EOF was handled: the pipe would read as EOF again, so
        // without the reader stopping itself at EOF it would end a second time.
        handler(pipe.fileHandleForReading)
        reader.stop()
        #expect(lines.values == ["one", "two", "three"])
        #expect(ends.count == 1)
    }

    @Test("stop() closes the read end, so a child still writing gets EPIPE", .timeLimit(.minutes(1)))
    func stopClosesReadEnd() async throws {
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting.fileDescriptor
        // Report the closed read end as EPIPE instead of raising SIGPIPE in the test process.
        #expect(fcntl(writer, F_SETNOSIGPIPE, 1) == 0)
        let reader = PipeLineReader(pipe.fileHandleForReading)
        reader.start(onLine: { _ in }, onEnd: {})

        reader.stop()

        // A write right after `stop()` can still succeed, as the descriptor is closed a moment
        // later, so the check waits for EPIPE. `pipe` holds the read handle until the test
        // ends, so nothing but `stop()` closes it.
        let byte: [UInt8] = [0]
        #expect(await pollUntil { byte.withUnsafeBytes { Darwin.write(writer, $0.baseAddress, 1) } == -1 && errno == EPIPE })
    }
}
