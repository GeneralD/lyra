import Darwin
import Domain
import Foundation
import os

// libc's system(3): runs a shell command, blocking SIGINT/SIGQUIT in the
// parent so Ctrl+C reaches the child editor instead of killing the CLI.
// Apple marks `Darwin.system` unavailable to Swift; bind the C symbol
// directly so we can use it on macOS where the call is appropriate.
@_silgen_name("system")
private func libcSystem(_ command: UnsafePointer<CChar>?) -> Int32

public final class DarwinGateway: @unchecked Sendable {
    private let lockState = OSAllocatedUnfairLock(initialState: LockState())
    private let lockDirectory: URL
    /// Launches the configured `Process` in `runProcess`. Injectable so tests can
    /// hold the child unlaunched until task cancellation lands — the only way to
    /// close the launch/cancel race deterministically (the real `run()` returns
    /// too fast to interleave reliably).
    let spawnProcess: @Sendable (Process) throws -> Void

    public convenience init(
        lockDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/lyra")
    ) {
        self.init(lockDirectory: lockDirectory, spawnProcess: { try $0.run() })
    }

    init(
        lockDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/lyra"),
        spawnProcess: @escaping @Sendable (Process) throws -> Void
    ) {
        self.lockDirectory = lockDirectory
        self.spawnProcess = spawnProcess
    }

    deinit {
        _ = lockState.withLock { state in
            state.fileDescriptor.map { close($0) }
        }
    }
}

private struct LockState {
    var fileDescriptor: Int32?
    /// Where the detail starts: the byte length of the pid line (#412).
    var detailOffset = 0
}

/// The most of the lock file `heldLockContents` reads: a pid line and a heartbeat line
/// come to well under 100 bytes, so this only bounds a file something else filled.
private let lockFileReadLimit = 4096

// MARK: - ProcessGateway

extension DarwinGateway: ProcessGateway {

    // MARK: Resource Sampling

    public var resourceSnapshot: ResourceSnapshot {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else {
            return ResourceSnapshot(cpuUser: 0, cpuSystem: 0, peakRSS: 0, currentRSS: 0)
        }

        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }

        return ResourceSnapshot(
            cpuUser: usage.ru_utime.fractionalSeconds,
            cpuSystem: usage.ru_stime.fractionalSeconds,
            peakRSS: Int64(usage.ru_maxrss),
            currentRSS: kr == KERN_SUCCESS ? Int64(info.resident_size) : 0
        )
    }

    // MARK: Process Discovery

    public var overlayPIDs: [Int32] {
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let output = runCapturingOutput(executable: "/usr/bin/pgrep", arguments: ["-f", "lyra"]) else {
            return []
        }
        return
            output
            .split(separator: "\n")
            .compactMap { Int32($0) }
            .filter { $0 != myPID }
    }

    // MARK: Process Spawning

    public func spawnDaemon(executablePath: String) -> Int32? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executablePath)
        task.arguments = ["daemon"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        return task.processIdentifier
    }

    // MARK: Signals

    public func sendSignal(_ pid: Int32, signal: Int32) -> Bool {
        kill(pid, signal) == 0
    }

    public func isRunning(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0
    }

    // MARK: Lock

    public func acquireLock() -> Bool {
        lockState.withLock { state in
            guard state.fileDescriptor == nil else { return true }

            let lockURL = lockURL
            let dir = lockURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
            guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if fd >= 0 { close(fd) }
                return false
            }

            ftruncate(fd, 0)
            let pidString = "\(ProcessInfo.processInfo.processIdentifier)\n"
            _ = pidString.withCString { Darwin.write(fd, $0, strlen($0)) }

            state = LockState(fileDescriptor: fd, detailOffset: pidString.utf8.count)
            return true
        }
    }

    public func recordLockDetail(_ detail: String) {
        lockState.withLock { state in
            guard let fd = state.fileDescriptor else { return }
            let bytes = Array(detail.utf8)
            // One write at the detail's own offset, so the pid line is never touched and a
            // reader never finds the file cut short in between.
            let written = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, off_t(state.detailOffset)) }
            guard written == bytes.count else { return }
            // Cuts the tail a longer detail left behind; when the detail did not shrink,
            // the file already ends here and nothing changes.
            ftruncate(fd, off_t(state.detailOffset + bytes.count))
        }
    }

    /// Probes with a shared lock, which is refused only while someone holds the exclusive
    /// one. Like `isLocked`'s probe, it can make a daemon that starts at that very instant
    /// fail to take the lock.
    public var heldLockContents: String? {
        let fd = open(lockURL.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        // Closing the descriptor also drops the shared lock when it was granted.
        defer { close(fd) }

        guard flock(fd, LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK else { return nil }
        // A read that fails reads as empty: the lock is held either way.
        let bytes = [UInt8](unsafeUninitializedCapacity: lockFileReadLimit) { buffer, count in
            count = max(0, pread(fd, buffer.baseAddress, lockFileReadLimit, 0))
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public var isLocked: Bool {
        if lockState.withLock({ $0.fileDescriptor != nil }) { return true }

        let fd = open(lockURL.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return errno != ENOENT }
        defer { close(fd) }

        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return true }
        flock(fd, LOCK_UN)
        return false
    }

    public func releaseLock() {
        if let fd = lockState.withLock({ state -> Int32? in
            let fd = state.fileDescriptor
            state = LockState()
            return fd
        }) {
            ftruncate(fd, 0)
            flock(fd, LOCK_UN)
            close(fd)
            return
        }

        let fd = open(lockURL.path, O_WRONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }

        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        defer { flock(fd, LOCK_UN) }
        ftruncate(fd, 0)
    }

    // MARK: Launchctl

    @discardableResult
    public func runLaunchctl(_ arguments: [String]) -> Int32 {
        run(executable: Self.launchctlPath, arguments: arguments)
    }

    // MARK: Executable Discovery

    public func findExecutable(_ name: String) -> String? {
        let knownPaths = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
            "/bin/\(name)",
        ]
        for path in knownPaths where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }

        guard let output = runCapturingOutput(executable: "/usr/bin/which", arguments: [name]),
            !output.isEmpty
        else { return nil }
        let resolved = URL(fileURLWithPath: output).standardizedFileURL.path
        guard FileManager.default.isExecutableFile(atPath: resolved) else { return nil }
        return resolved
    }

    // MARK: Subprocess Execution

    @discardableResult
    public func run(executable: String, arguments: [String]) -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return -1 }
        task.waitUntilExit()
        return task.terminationStatus
    }

    @discardableResult
    public func runInteractiveShell(_ command: String) -> Int32 {
        let raw = command.withCString { libcSystem($0) }
        guard raw != -1 else { return -1 }
        let signal = raw & 0x7f
        if signal != 0 { return 128 + signal }
        return (raw >> 8) & 0xff
    }

    public func runCapturingOutput(executable: String, arguments: [String]) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return nil }
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func runStreaming(executable: String, arguments: [String]) -> AsyncStream<String> {
        AsyncStream { continuation in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: executable)
            task.arguments = arguments
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice

            guard (try? task.run()) != nil else {
                continuation.finish()
                return
            }

            // Read off the cooperative pool (#401): `FileHandle.AsyncBytes` waits in `read(2)`
            // on a cooperative thread and reads one handle at a time for the whole process,
            // so a quiet child held a thread and every other `AsyncBytes` read behind it.
            // Each line goes out as soon as it is read: `lyra track` once hung with no
            // now-playing session because `readData(ofLength: 4096)` returns only when it
            // has 4096 bytes or EOF, and the helper's short first line never filled it (#295).
            let reader = PipeLineReader(pipe.fileHandleForReading)
            // Registered before reading starts: a child that closes its stdout at once ends
            // the stream right away, and `finish()` does not call a handler assigned after it.
            continuation.onTermination = { _ in
                reader.stop()
                task.terminate()
            }
            reader.start(onLine: { continuation.yield($0) }, onEnd: { continuation.finish() })
        }
    }
}

// MARK: - Private

extension DarwinGateway {
    private var lockURL: URL {
        lockDirectory.appendingPathComponent("lyra.pid")
    }
}

extension timeval {
    fileprivate var fractionalSeconds: Double {
        Double(tv_sec) + Double(tv_usec) / 1_000_000
    }
}
