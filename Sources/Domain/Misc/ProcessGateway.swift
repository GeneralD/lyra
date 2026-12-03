import Dependencies

public protocol ProcessGateway: Sendable {
    // Resource sampling
    var resourceSnapshot: ResourceSnapshot { get }

    // Process discovery
    var overlayPIDs: [Int32] { get }

    // Process spawning
    func spawnDaemon(executablePath: String) -> Int32?

    // Signals
    func sendSignal(_ pid: Int32, signal: Int32) -> Bool
    func isRunning(_ pid: Int32) -> Bool

    // Lock (PID file + flock)
    func acquireLock() -> Bool
    var isLocked: Bool { get }
    func releaseLock()
    /// Writes `detail` after the pid line of the lock file this instance holds, replacing
    /// the detail written before (#412). Does nothing while the lock is not held.
    func recordLockDetail(_ detail: String)
    /// The lock file's contents while some process holds the lock (#412), whoever holds
    /// it; an empty string when it is held but nothing has been written yet. `nil` when
    /// nobody holds it, whatever the file still says.
    var heldLockContents: String? { get }

    // launchctl
    @discardableResult
    func runLaunchctl(_ arguments: [String]) -> Int32
    /// Whether launchd has loaded the job `label`, in the `gui/<uid>` domain or, failing
    /// that, `user/<uid>` (where brew puts jobs under SSH or sudo). A loaded job that is
    /// not running counts.
    func isLaunchdJobLoaded(label: String) -> Bool
    /// `launchctl kickstart -p` of the job `label`, with `-k` (kill the running instance
    /// first) when `killRunning`. The success value is the PID launchd reports.
    func kickstartLaunchdJob(label: String, killRunning: Bool) -> Result<Int32, LaunchdKickstartFailure>

    // Executable discovery
    func findExecutable(_ name: String) -> String?

    // Subprocess execution
    func run(executable: String, arguments: [String]) -> Int32
    /// Runs a shell command interactively with proper TTY job-control handoff.
    /// Parent blocks SIGINT/SIGQUIT during execution so Ctrl+C reaches the
    /// child editor instead of killing both.
    func runInteractiveShell(_ command: String) -> Int32
    func runCapturingOutput(executable: String, arguments: [String]) -> String?
    func runStreaming(executable: String, arguments: [String]) -> AsyncStream<String>

    /// Async subprocess primitive for `ProcessExecutor` (#340): spawns the child,
    /// drains stdout/stderr *without blocking a thread pool*, and runs to completion.
    /// Timeout is deliberately NOT a parameter here — the clock-driven timeout lives
    /// in `ProcessExecutor` so it stays testable. On task **cancellation** (the
    /// executor's timeout path), the child is terminated (SIGTERM, then SIGKILL after
    /// a short grace) and `CancellationError` is thrown.
    func runProcess(
        executable: String, arguments: [String], environment: [String: String]
    ) async throws -> (status: Int32, stdout: String, stderr: String)
}

/// Defaults for the lock-file detail (#412), so a test double that never meets the
/// heartbeat need not spell them out. `DarwinGateway` implements both, and
/// `UnimplementedProcessGateway` traps on both, so a gateway that forgot them is found.
extension ProcessGateway {
    public func recordLockDetail(_ detail: String) {}
    public var heldLockContents: String? { nil }
}

public enum ProcessGatewayKey: TestDependencyKey {
    public static let testValue: any ProcessGateway = UnimplementedProcessGateway()
}

extension DependencyValues {
    public var processGateway: any ProcessGateway {
        get { self[ProcessGatewayKey.self] }
        set { self[ProcessGatewayKey.self] = newValue }
    }
}

private struct UnimplementedProcessGateway: ProcessGateway {
    var resourceSnapshot: ResourceSnapshot { fatalError("ProcessGateway.resourceSnapshot not implemented") }
    var overlayPIDs: [Int32] { fatalError("ProcessGateway.overlayPIDs not implemented") }
    func spawnDaemon(executablePath: String) -> Int32? { fatalError("ProcessGateway.spawnDaemon not implemented") }
    func sendSignal(_ pid: Int32, signal: Int32) -> Bool { fatalError("ProcessGateway.sendSignal not implemented") }
    func isRunning(_ pid: Int32) -> Bool { fatalError("ProcessGateway.isRunning not implemented") }
    func acquireLock() -> Bool { fatalError("ProcessGateway.acquireLock not implemented") }
    var isLocked: Bool { fatalError("ProcessGateway.isLocked not implemented") }
    func releaseLock() { fatalError("ProcessGateway.releaseLock not implemented") }
    func recordLockDetail(_ detail: String) { fatalError("ProcessGateway.recordLockDetail not implemented") }
    var heldLockContents: String? { fatalError("ProcessGateway.heldLockContents not implemented") }
    func runLaunchctl(_ arguments: [String]) -> Int32 { fatalError("ProcessGateway.runLaunchctl not implemented") }
    func isLaunchdJobLoaded(label: String) -> Bool {
        fatalError("ProcessGateway.isLaunchdJobLoaded not implemented")
    }
    func kickstartLaunchdJob(label: String, killRunning: Bool) -> Result<Int32, LaunchdKickstartFailure> {
        fatalError("ProcessGateway.kickstartLaunchdJob not implemented")
    }
    func findExecutable(_ name: String) -> String? { fatalError("ProcessGateway.findExecutable not implemented") }
    func run(executable: String, arguments: [String]) -> Int32 { fatalError("ProcessGateway.run not implemented") }
    func runInteractiveShell(_ command: String) -> Int32 {
        fatalError("ProcessGateway.runInteractiveShell not implemented")
    }
    func runCapturingOutput(executable: String, arguments: [String]) -> String? {
        fatalError("ProcessGateway.runCapturingOutput not implemented")
    }
    func runStreaming(executable: String, arguments: [String]) -> AsyncStream<String> {
        fatalError("ProcessGateway.runStreaming not implemented")
    }
    func runProcess(
        executable: String, arguments: [String], environment: [String: String]
    ) async throws -> (status: Int32, stdout: String, stderr: String) {
        fatalError("ProcessGateway.runProcess not implemented")
    }
}
