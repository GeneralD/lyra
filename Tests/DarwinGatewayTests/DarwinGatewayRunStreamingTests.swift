import Foundation
import TestSupport
import Testing

@testable import DarwinGateway

@Suite("DarwinGateway runStreaming", .serialized)
struct DarwinGatewayRunStreamingTests {
    private let gateway = DarwinGateway()

    @Test("delivers the first line before the child process exits (#295)", .timeLimit(.minutes(1)))
    func deliversFirstLineBeforeProcessExit() async throws {
        // The child emits one line, then blocks. The stream must deliver that
        // first line promptly — not wait for the process to finish. This is the
        // regression path for #295: the first line never reached a consumer
        // whose calling thread was blocked on a semaphore, because it was
        // yielded from a raw GCD thread instead of the cooperative pool.
        //
        // The reader blocks a cooperative thread in `read(2)` until the pipe's
        // writer is gone, and only releasing the stream terminates the child — in
        // this test's body, which needs a thread of its own. In #400 the other
        // threads were held by other tests, so the body could not run and the read
        // held its thread until `sleep 30` ran out. `exec` turns the shell into the
        // sleep, so the pid the line reports is the pipe's writer, and checking that
        // pid is gone checks that releasing the stream ends the read. (Here
        // `terminate()` also stops a shell's `sleep`, since the child runs in a
        // process group of its own; the check does not lean on that.)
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
