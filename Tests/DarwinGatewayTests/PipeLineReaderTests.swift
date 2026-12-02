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
        // check it reads the closed handle as EOF and ends the reader a second time.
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

        try pipe.fileHandleForWriting.write(contentsOf: Data("one\ntwo\nthree".utf8))
        try pipe.fileHandleForWriting.close()
        await ends.waitForCount(1)

        #expect(lines.values == ["one", "two", "three"])
        #expect(pipe.fileHandleForReading.readabilityHandler == nil)
        reader.stop()
        #expect(ends.count == 1)
    }
}
