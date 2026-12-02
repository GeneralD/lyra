import Foundation
import TestSupport
import Testing

@testable import DarwinGateway

@Suite("DarwinGateway runStreaming", .serialized)
struct DarwinGatewayRunStreamingTests {
    private let gateway = DarwinGateway()

    @Test("delivers the first line before the child process exits (#295)", .timeLimit(.minutes(1)))
    func deliversFirstLineBeforeProcessExit() async throws {
        // The child emits one line, then stays quiet. The stream must deliver that
        // first line promptly — not wait for the process to finish. This is the
        // regression path for #295: `lyra track` hung with no now-playing session
        // because the line was read with `readData(ofLength: 4096)`, which returns
        // only once it has 4096 bytes or EOF.
        //
        // `exec` turns the shell into the sleep, so the pid the line reports is the
        // pipe's writer, and checking that pid is gone checks that releasing the
        // stream ends the child. (`terminate()` also stops a shell's `sleep`, since
        // the child runs in a process group of its own; the check does not lean on
        // that.)
        let pid: pid_t
        do {
            let stream = gateway.runStreaming(
                executable: "/bin/sh", arguments: ["-c", "printf 'ready %s\\n' $$; exec sleep 30"])
            var iterator = stream.makeAsyncIterator()
            let first = try #require(await iterator.next())
            let fields = first.split(separator: " ")
            #expect(fields.first == "ready")
            pid = try #require(fields.last.flatMap { pid_t($0) })
            #expect(isRunning(pid), "the first line must arrive while the child is still running")
        }  // Releasing the stream and its iterator runs onTermination.

        #expect(await pollUntil { !isRunning(pid) })
    }

    @Test("a child that stays quiet does not hold up another child's lines (#401)", .timeLimit(.minutes(1)))
    func quietChildDoesNotHoldUpAnother() async throws {
        // `FileHandle.AsyncBytes` reads one handle at a time for the whole process, waiting in
        // `read(2)` on a cooperative thread, so while the first child stayed quiet the second
        // child's line waited behind it until `sleep 20` ran out, and the check below would
        // find the first child gone.
        let pids = try await withQuietChild { firstPid in
            try await withQuietChild { secondPid in
                #expect(isRunning(firstPid), "the second child's line must arrive while the first is still quiet")
                return [firstPid, secondPid]
            }
        }  // Releasing the streams terminates the children.

        #expect(await pollUntil { !pids.contains(where: isRunning) })
    }

    @Test("ends a child that closed its stdout but keeps running, once the stream ends", .timeLimit(.minutes(1)))
    func endsChildAfterEarlyEOF() async throws {
        // The child writes its pid to a file, closes its stdout and keeps running, so the
        // stream ends at EOF while the child lives, and that end must terminate it. The
        // cleanup is registered before reading starts: `finish()` does not call a handler
        // assigned after it, so an EOF read first would leave the child running.
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("lyra-run-streaming-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        var iterator = gateway.runStreaming(
            executable: "/bin/sh",
            arguments: ["-c", "printf '%s' $$ > \"$1\"; exec >&-; exec sleep 20", "sh", pidFile.path]
        ).makeAsyncIterator()
        #expect(await iterator.next() == nil, "closing stdout ends the stream")
        let pid = try #require(pid_t(try String(contentsOf: pidFile, encoding: .utf8)))
        // The iterator is held until the check is done, so releasing it cannot be what ends
        // the child.
        defer { withExtendedLifetime(iterator) {} }

        #expect(await pollUntil { !isRunning(pid) })
    }

    @Test("delivers many lines in order", .timeLimit(.minutes(1)))
    func deliversManyLinesInOrder() async {
        let stream = gateway.runStreaming(
            executable: "/bin/sh", arguments: ["-c", "for i in 1 2 3 4 5; do echo $i; done"])

        let collected = await stream.reduce(into: [String]()) { $0.append($1) }

        #expect(collected == ["1", "2", "3", "4", "5"])
    }

    @Test("finishes the stream when the child process exits", .timeLimit(.minutes(1)))
    func finishesWhenProcessExits() async {
        // A finite command: the reducing loop can only complete once the stream
        // calls `continuation.finish()`, so the test terminating at all proves it.
        let stream = gateway.runStreaming(executable: "/bin/echo", arguments: ["done"])

        let collected = await stream.reduce(into: [String]()) { $0.append($1) }

        #expect(collected == ["done"])
    }

    /// Starts a child that prints `ready <pid>` and then stays quiet for 20 s, waits for that
    /// line, and runs `body` with the pid while the stream is still held.
    private func withQuietChild<Result>(_ body: (pid_t) async throws -> Result) async throws -> Result {
        var iterator = gateway.runStreaming(
            executable: "/bin/sh", arguments: ["-c", "printf 'ready %s\\n' $$; exec sleep 20"]
        ).makeAsyncIterator()
        let line = try #require(await iterator.next())
        // The stream ends when its iterator is released, so keep it until `body` is done.
        defer { withExtendedLifetime(iterator) {} }
        return try await body(try #require(line.split(separator: " ").last.flatMap { pid_t($0) }))
    }
}

/// Whether `pid` is a process that is still running: neither gone nor a zombie. A child
/// that has exited keeps its pid until it is reaped, which Foundation does on its own
/// schedule, so `kill(pid, 0)` succeeds for it and cannot tell it from a running one.
private func isRunning(_ pid: pid_t) -> Bool {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return false }
    return Int32(info.kp_proc.p_stat) != SZOMB
}
