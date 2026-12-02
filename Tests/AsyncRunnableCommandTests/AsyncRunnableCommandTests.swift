import ArgumentParser
import Foundation
import Testing

@testable import AsyncRunnableCommand

/// Shared actor for observing side effects from async commands.
private actor Witness {
    var called = false
    var value = 0
    var threadLabel = ""

    func markCalled() { called = true }
    func set(_ v: Int) { value = v }
    func setThread(_ label: String) { threadLabel = label }
}

/// Global witnesses keyed by test, avoiding Decodable conformance issues.
private enum Witnesses {
    nonisolated(unsafe) static var current = Witness()
}

@Suite("AsyncRunnableCommand", .serialized)
struct AsyncRunnableCommandTests {
    init() { Witnesses.current = Witness() }

    // MARK: - Normal Behavior

    @Suite("bridges async run to sync ParsableCommand", .serialized)
    struct Bridge {
        @Test("sync run() calls async run() and completes")
        func syncsToAsync() async throws {
            Witnesses.current = Witness()
            try await runSync(SucceedingCommand())
            #expect(await Witnesses.current.called)
        }

        @Test("returns value computed in async context")
        func asyncResult() async throws {
            Witnesses.current = Witness()
            try await runSync(ValueCommand())
            #expect(await Witnesses.current.value == 42)
        }
    }

    // MARK: - Error Propagation

    @Suite("propagates errors from async run")
    struct ErrorPropagation {
        @Test("throws ExitCode from async run")
        func exitCode() async {
            await #expect(throws: ExitCode.failure) {
                try await runSync(FailingCommand())
            }
        }

        @Test("throws custom error from async run")
        func customError() async {
            await #expect(throws: CustomErrorCommand.SomeError.self) {
                try await runSync(CustomErrorCommand())
            }
        }
    }

    // MARK: - Async Features

    @Suite("supports async operations", .serialized)
    struct AsyncFeatures {
        @Test("awaits a suspension resumed from outside the pool without blocking it")
        func foreignThreadResume() async throws {
            Witnesses.current = Witness()
            try await runSync(SuspendingCommand())
            #expect(await Witnesses.current.called)
        }

        @Test("concurrent tasks within async run complete correctly")
        func concurrentTasks() async throws {
            Witnesses.current = Witness()
            try await runSync(ConcurrentCommand())
            #expect(await Witnesses.current.value == 10)
        }
    }

    // MARK: - Thread Safety

    @Suite("thread behavior", .serialized)
    struct ThreadBehavior {
        @Test("async run executes off the main dispatch queue")
        func runsOffMain() async throws {
            Witnesses.current = Witness()
            try await runSync(ThreadCheckCommand())
            #expect(await Witnesses.current.threadLabel != "com.apple.main-thread")
        }
    }
}

// MARK: - Helpers

/// Calls the sync `run() throws` — the bridge under test — on a thread of its own, and
/// suspends the test until it returns. The bridge blocks its caller in `semaphore.wait()`
/// while its own `Task { }` runs on the cooperative pool. A test body runs on that pool too,
/// so calling the bridge inline held one of its `processorCount` threads for as long as the
/// bridge waited — on a 3-core runner, one of the three (#400). The shipped caller is the
/// main thread, which is not a pool thread either.
private func runSync<C: AsyncRunnableCommand>(_ command: C) async throws {
    nonisolated(unsafe) var command = command
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let thread = Thread {
            continuation.resume(with: Result { try command.run() as Void })
        }
        thread.name = "AsyncRunnableCommandTests.bridge"
        thread.start()
    }
}

// MARK: - Test Commands

private struct SucceedingCommand: AsyncRunnableCommand {
    static let configuration = CommandConfiguration(commandName: "succeed")

    mutating func run() async throws {
        await Witnesses.current.markCalled()
    }
}

private struct ValueCommand: AsyncRunnableCommand {
    static let configuration = CommandConfiguration(commandName: "value")

    mutating func run() async throws {
        let v = await Task { 42 }.value
        await Witnesses.current.set(v)
    }
}

private struct FailingCommand: AsyncRunnableCommand {
    static let configuration = CommandConfiguration(commandName: "fail")

    mutating func run() async throws {
        throw ExitCode.failure
    }
}

private struct CustomErrorCommand: AsyncRunnableCommand {
    static let configuration = CommandConfiguration(commandName: "custom-error")
    enum SomeError: Error { case oops }

    mutating func run() async throws {
        throw SomeError.oops
    }
}

/// Suspends for real — the continuation is resumed from a GCD thread, not from the
/// cooperative pool — so the bridge's `semaphore.wait()` has to let that resumption
/// through. A `Task.sleep` proved the same thing with a timer whose length was no part
/// of the test's meaning (#353).
private struct SuspendingCommand: AsyncRunnableCommand {
    static let configuration = CommandConfiguration(commandName: "suspend")

    mutating func run() async throws {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume() }
        }
        await Witnesses.current.markCalled()
    }
}

private struct ConcurrentCommand: AsyncRunnableCommand {
    static let configuration = CommandConfiguration(commandName: "concurrent")

    mutating func run() async throws {
        let sum = await withTaskGroup(of: Int.self, returning: Int.self) { group in
            for i in 1...4 { group.addTask { i } }
            return await group.reduce(0, +)
        }
        await Witnesses.current.set(sum)
    }
}

private struct ThreadCheckCommand: AsyncRunnableCommand {
    static let configuration = CommandConfiguration(commandName: "thread")

    mutating func run() async throws {
        let label = String(cString: __dispatch_queue_get_label(nil))
        await Witnesses.current.setThread(label)
    }
}
