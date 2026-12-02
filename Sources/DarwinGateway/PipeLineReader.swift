import Foundation
import os

/// Reads a child's output pipe line by line without holding a cooperative thread (#401).
///
/// `FileHandle.AsyncBytes` waits in `read(2)` on a cooperative thread until the next byte or
/// EOF, and reads one handle at a time for the whole process. So while a child stayed quiet —
/// the MediaRemote helper between two tracks — it kept one of the pool's `processorCount`
/// threads, and every other `AsyncBytes` read in the process waited behind it. Here a
/// `readabilityHandler` reads only once the pipe is readable, on the dispatch queue Foundation
/// runs it on, and nothing waits in between.
///
/// The installed handler holds the reader until EOF or `stop()` removes it.
/// `@unchecked Sendable`: `splitter` and `isStopped` are touched only inside `lock`.
final class PipeLineReader: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = OSAllocatedUnfairLock()
    private var splitter = LineSplitter()
    private var isStopped = false

    init(_ handle: FileHandle) {
        self.handle = handle
    }

    /// Delivers each complete line to `onLine` in order, then calls `onEnd` once at EOF —
    /// after the last line, unterminated or not. Both run outside the lock: `onEnd` finishes
    /// the stream, whose `onTermination` calls `stop()`, which takes the lock. No read starts
    /// after `stop()`, but lines read just before it may still reach `onLine`.
    func start(onLine: @escaping @Sendable (String) -> Void, onEnd: @escaping @Sendable () -> Void) {
        handle.readabilityHandler = { [self] handle in
            // The read and the check share the lock with `stop()`, so the descriptor is never
            // closed under a read, and a handler already queued when `stop()` ran reads nothing.
            let chunk: (lines: [String], ended: Bool)? = lock.withLock {
                guard !isStopped else { return nil }
                let data = handle.availableData
                guard !data.isEmpty else {
                    isStopped = true
                    return (splitter.finish().map { [$0] } ?? [], true)
                }
                return (splitter.append(data), false)
            }
            guard let chunk else { return }
            chunk.lines.forEach(onLine)
            guard chunk.ended else { return }
            handle.readabilityHandler = nil
            onEnd()
        }
    }

    /// Stops reading and closes the pipe, so a child still writing gets `SIGPIPE`. Waits for a
    /// read in progress to finish first.
    func stop() {
        lock.withLock { isStopped = true }
        handle.readabilityHandler = nil
        try? handle.close()
    }
}
