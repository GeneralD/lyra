import Darwin
import Dependencies
import Domain
import Testing

@testable import ProcessHandler

/// The labels `brew services` has used for lyra's launchd job: current, then legacy.
private let homebrewLabels = ["sh.brew.lyra", "homebrew.mxcl.lyra"]

@Suite("ProcessHandlerImpl")
struct ProcessHandlerImplTests {
    // MARK: - start

    @Suite("start")
    struct Start {
        @Test("returns alreadyRunning when lock is held")
        func lockedReturnsAlreadyRunning() async {
            await withEnvironment(gateway: StubProcessGateway(locked: true)) {
                let result = await makeHandler().start()
                guard case .failure(.alreadyRunning) = result else {
                    Issue.record("Expected .alreadyRunning")
                    return
                }
            }
        }

        @Test("returns alreadyRunning when overlay PIDs exist")
        func pidsReturnsAlreadyRunning() async {
            await withEnvironment(gateway: StubProcessGateway(pids: [12345])) {
                let result = await makeHandler().start()
                guard case .failure(.alreadyRunning) = result else {
                    Issue.record("Expected .alreadyRunning")
                    return
                }
            }
        }

        @Test("returns spawnFailed when gateway fails to spawn")
        func spawnFailed() async {
            await withEnvironment(gateway: StubProcessGateway(spawnResult: nil)) {
                let result = await makeHandler().start()
                guard case .failure(.spawnFailed) = result else {
                    Issue.record("Expected .spawnFailed, got \(result)")
                    return
                }
            }
        }

        @Test("returns daemonExitedImmediately when spawned daemon dies before health check")
        func daemonExitedImmediately() async {
            await withEnvironment(gateway: StubProcessGateway(spawnResult: 42)) {
                let result = await makeHandler().start()
                guard case .failure(.daemonExitedImmediately) = result else {
                    Issue.record("Expected .daemonExitedImmediately, got \(result)")
                    return
                }
            }
        }

        @Test("returns started with PID on success")
        func success() async {
            await withEnvironment(gateway: StubProcessGateway(spawnResult: 42, runningPIDs: [42])) {
                let result = await makeHandler().start()
                guard case .success(.started(let pid)) = result else {
                    Issue.record("Expected .started, got \(result)")
                    return
                }
                #expect(pid == 42)
            }
        }

        @Test("default delays still start daemon")
        func defaultInitStart() async {
            await withEnvironment(gateway: StubProcessGateway(spawnResult: 42, runningPIDs: [42])) {
                let result = await ProcessHandlerImpl().start()
                #expect(result == .success(.started(pid: 42)))
            }
        }

        @Test("a registered but unloaded brew services plist still spawns the daemon itself")
        func plistOnlySpawns() async {
            let spy = SpyProcessGateway(spawnResult: 42, runningResponses: [42: [true]])
            await withEnvironment(gateway: spy, probe: StubProbe(isRegistered: true)) {
                let result = await makeHandler().start()
                #expect(result == .success(.started(pid: 42)))
            }
            #expect(spy.spawnCount == 1)
            #expect(spy.kickstarts.isEmpty)
        }
    }

    // MARK: - start under launchd (#385)

    @Suite("start with a loaded brew services job")
    struct StartLoaded {
        @Test("returns alreadyRunning without kickstart when the lock is held")
        func locked() async {
            let spy = SpyProcessGateway(locked: true)
            await withEnvironment(gateway: spy, probe: StubProbe(loadedLabel: "sh.brew.lyra")) {
                #expect(await makeHandler().start() == .failure(.alreadyRunning))
            }
            #expect(spy.kickstarts.isEmpty)
            #expect(spy.spawnCount == 0)
        }

        @Test("returns alreadyRunning without kickstart when overlay PIDs exist")
        func pids() async {
            let spy = SpyProcessGateway(overlayPIDs: [12345])
            await withEnvironment(gateway: spy, probe: StubProbe(loadedLabel: "sh.brew.lyra")) {
                #expect(await makeHandler().start() == .failure(.alreadyRunning))
            }
            #expect(spy.kickstarts.isEmpty)
        }

        @Test("asks launchd to start the stopped job, without killing, under the loaded label", arguments: homebrewLabels)
        func kickstarts(label: String) async {
            let spy = SpyProcessGateway(kickstartResult: .success(77), runningResponses: [77: [true]])
            let probe = StubProbe(loadedLabel: label)
            await withEnvironment(gateway: spy, probe: probe) {
                #expect(await makeHandler().start() == .success(.started(pid: 77)))
            }
            #expect(spy.kickstarts == [.init(label: label, killRunning: false)])
            #expect(spy.spawnCount == 0)
            #expect(spy.sentSignals.isEmpty)
            #expect(probe.loadedLabelQueries == 1)
        }

        @Test("reports a failed kickstart", arguments: [LaunchdKickstartFailure.exitStatus(113), .missingPID])
        func kickstartFails(failure: LaunchdKickstartFailure) async {
            let spy = SpyProcessGateway(kickstartResult: .failure(failure))
            let probe = StubProbe(loadedLabel: "sh.brew.lyra")
            await withEnvironment(gateway: spy, probe: probe) {
                #expect(await makeHandler().start() == .failure(.kickstartFailed(failure)))
            }
            #expect(spy.kickstarts == [.init(label: "sh.brew.lyra", killRunning: false)])
            #expect(spy.spawnCount == 0)
            #expect(probe.loadedLabelQueries == 1)
        }

        @Test("returns daemonExitedImmediately when the kickstarted daemon is already gone")
        func daemonExits() async {
            let spy = SpyProcessGateway(kickstartResult: .success(77), runningResponses: [77: [false]])
            await withEnvironment(gateway: spy, probe: StubProbe(loadedLabel: "sh.brew.lyra")) {
                #expect(await makeHandler().start() == .failure(.daemonExitedImmediately))
            }
        }
    }

    // MARK: - stop

    @Suite("stop")
    struct Stop {
        @Test("public init returns notRunning on stop when no process exists")
        func publicInitSmoke() async {
            await withEnvironment(gateway: StubProcessGateway()) {
                let result = await ProcessHandlerImpl().stop()
                #expect(result == .success(.notRunning))
            }
        }

        @Test("returns notRunning when no PIDs and lock is free")
        func noPidsNoLock() async {
            await withEnvironment(gateway: StubProcessGateway()) {
                let result = await makeHandler().stop()
                guard case .success(.notRunning) = result else {
                    Issue.record("Expected .notRunning")
                    return
                }
            }
        }

        @Test("cleans up stale lock when no PIDs but lock is held")
        func staleLock() async {
            let spy = SpyProcessGateway(locked: true)
            await withEnvironment(gateway: spy) {
                let result = await makeHandler().stop()
                guard case .success(.notRunning) = result else {
                    Issue.record("Expected .notRunning")
                    return
                }
            }
            #expect(spy.releaseLockCalled)
        }

        @Test("stops after TERM when process exits cleanly")
        func stopsAfterTerm() async {
            let spy = SpyProcessGateway(
                overlayPIDs: [42],
                locked: true,
                runningResponses: [42: [false, false]]
            )
            await withEnvironment(gateway: spy) {
                let result = await makeHandler().stop()
                #expect(result == .success(.stopped))
            }
            #expect(spy.sentSignals == [.init(pid: 42, signal: SIGTERM)])
            #expect(spy.releaseLockCalled)
        }

        @Test("falls back to KILL when TERM does not stop the process")
        func escalatesToKill() async {
            let spy = SpyProcessGateway(
                overlayPIDs: [42],
                locked: true,
                runningResponses: [42: Array(repeating: true, count: 21)]
            )
            await withEnvironment(gateway: spy) {
                let result = await makeHandler().stop()
                #expect(result == .success(.stopped))
            }
            #expect(spy.sentSignals == [.init(pid: 42, signal: SIGTERM), .init(pid: 42, signal: SIGKILL)])
            #expect(spy.releaseLockCalled)
        }

        @Test("fails when lock never releases after stopping")
        func lockReleaseTimesOut() async {
            let spy = SpyProcessGateway(
                overlayPIDs: [42],
                locked: true,
                runningResponses: [42: [false, false]],
                releaseClearsLock: false
            )
            await withEnvironment(gateway: spy) {
                let result = await makeHandler().stop()
                #expect(result == .failure(.lockReleaseTimedOut))
            }
            #expect(spy.releaseLockCalled)
        }

        @Test("a registered but unloaded brew services plist is stopped as before (#385)")
        func plistOnlyStops() async {
            let spy = SpyProcessGateway(
                overlayPIDs: [42],
                locked: true,
                runningResponses: [42: [false, false]]
            )
            await withEnvironment(gateway: spy, probe: StubProbe(isRegistered: true)) {
                #expect(await makeHandler().stop() == .success(.stopped))
            }
            #expect(spy.sentSignals == [.init(pid: 42, signal: SIGTERM)])
            #expect(spy.releaseLockCalled)
        }
    }

    // MARK: - stop under launchd (#385)

    @Suite("stop with a loaded brew services job")
    struct StopLoaded {
        struct Scene: Sendable, CustomTestStringConvertible {
            let name: String
            let pids: [Int32]
            let locked: Bool
            var testDescription: String { name }
        }

        static let scenes = [
            Scene(name: "daemon running and locked", pids: [42], locked: true),
            Scene(name: "stale lock, nothing running", pids: [], locked: true),
            Scene(name: "nothing running, lock free", pids: [], locked: false),
        ]

        @Test(
            "refuses without a single signal, lock release or kickstart",
            arguments: scenes, homebrewLabels)
        func refuses(scene: Scene, label: String) async {
            let spy = SpyProcessGateway(
                overlayPIDs: scene.pids, locked: scene.locked, runningResponses: [42: [true, true]])
            let probe = StubProbe(loadedLabel: label)
            await withEnvironment(gateway: spy, probe: probe) {
                #expect(await makeHandler().stop() == .failure(.managedByHomebrew))
            }
            #expect(spy.sentSignals.isEmpty)
            #expect(!spy.releaseLockCalled)
            #expect(spy.kickstarts.isEmpty)
            #expect(spy.locked == scene.locked)
            #expect(probe.loadedLabelQueries == 1)
        }
    }

    // MARK: - restart

    @Suite("restart")
    struct Restart {
        @Test("returns stopFailed when stop fails")
        func stopFails() async {
            // PIDs exist but isRunning always true → stop can't kill → lockReleaseTimedOut → restart fails
            await withEnvironment(gateway: StubProcessGateway(pids: [99], locked: true, runningPIDs: [99])) {
                let result = await makeHandler().restart()
                guard case .failure(.stopFailed) = result else {
                    Issue.record("Expected .stopFailed, got \(result)")
                    return
                }
            }
        }

        @Test("restarts successfully when stop and start both succeed")
        func success() async {
            let spy = RestartSuccessProcessGateway()
            await withEnvironment(gateway: spy) {
                let result = await makeHandler().restart()
                #expect(result == .success(.started(pid: 84)))
            }
            #expect(spy.sentSignals == [.init(pid: 42, signal: SIGTERM)])
            #expect(spy.releaseLockCalled)
            #expect(spy.spawnCount == 1)
            #expect(spy.kickstarts.isEmpty)
        }

        @Test("asks launchd again when a brew services job is loaded while the daemon is stopping (#385)")
        func jobLoadedMeanwhile() async {
            let spy = RestartSuccessProcessGateway()
            // Not loaded when restart() looks, loaded when start() looks after the stop.
            let probe = StubProbe(loadedLabels: [nil, "sh.brew.lyra"])
            await withEnvironment(gateway: spy, probe: probe) {
                #expect(await makeHandler().restart() == .success(.started(pid: 84)))
            }
            #expect(spy.sentSignals == [.init(pid: 42, signal: SIGTERM)])
            #expect(spy.kickstarts == [.init(label: "sh.brew.lyra", killRunning: false)])
            #expect(spy.spawnCount == 0)
            #expect(probe.loadedLabelQueries == 2)
        }
    }

    // MARK: - restart under launchd (#385)

    @Suite("restart with a loaded brew services job")
    struct RestartLoaded {
        @Test("kickstarts the job with -k under the loaded label and signals nothing", arguments: homebrewLabels)
        func kickstarts(label: String) async {
            let spy = SpyProcessGateway(
                overlayPIDs: [42], locked: true,
                kickstartResult: .success(77), runningResponses: [77: [true]])
            let probe = StubProbe(loadedLabel: label)
            await withEnvironment(gateway: spy, probe: probe) {
                #expect(await makeHandler().restart() == .success(.started(pid: 77)))
            }
            #expect(spy.kickstarts == [.init(label: label, killRunning: true)])
            #expect(spy.sentSignals.isEmpty)
            #expect(!spy.releaseLockCalled)
            #expect(spy.spawnCount == 0)
            #expect(probe.loadedLabelQueries == 1)
        }

        @Test("reports a failed kickstart", arguments: [LaunchdKickstartFailure.exitStatus(113), .missingPID])
        func kickstartFails(failure: LaunchdKickstartFailure) async {
            let spy = SpyProcessGateway(kickstartResult: .failure(failure))
            let probe = StubProbe(loadedLabel: "sh.brew.lyra")
            await withEnvironment(gateway: spy, probe: probe) {
                #expect(await makeHandler().restart() == .failure(.kickstartFailed(failure)))
            }
            #expect(spy.kickstarts == [.init(label: "sh.brew.lyra", killRunning: true)])
            #expect(spy.sentSignals.isEmpty)
            #expect(probe.loadedLabelQueries == 1)
        }

        @Test("returns daemonExitedImmediately when the restarted daemon is already gone")
        func daemonExits() async {
            let spy = SpyProcessGateway(kickstartResult: .success(77), runningResponses: [77: [false]])
            await withEnvironment(gateway: spy, probe: StubProbe(loadedLabel: "sh.brew.lyra")) {
                #expect(await makeHandler().restart() == .failure(.daemonExitedImmediately))
            }
        }
    }

    // MARK: - acquireDaemonLock

    @Suite("acquireDaemonLock")
    struct AcquireDaemonLock {
        @Test("delegates to gateway.acquireLock")
        func delegates() {
            withDependencies {
                $0.processGateway = StubProcessGateway(acquireResult: true)
            } operation: {
                #expect(makeHandler().acquireDaemonLock())
            }
        }

        @Test("returns false when lock fails")
        func fails() {
            withDependencies {
                $0.processGateway = StubProcessGateway(acquireResult: false)
            } operation: {
                #expect(!makeHandler().acquireDaemonLock())
            }
        }
    }
}

private func makeHandler() -> ProcessHandlerImpl {
    ProcessHandlerImpl()
}

/// Runs `operation` with the gateway, the brew services probe (not loaded unless a test
/// says so) and an immediate clock in place.
private func withEnvironment(
    gateway: any ProcessGateway,
    probe: any HomebrewServiceProbe = StubProbe(),
    operation: () async -> Void
) async {
    await withDependencies {
        $0.processGateway = gateway
        $0.homebrewServiceProbe = probe
        $0.continuousClock = ImmediateClock()
    } operation: {
        await operation()
    }
}

// MARK: - Stubs

/// Answers `loadedLabel` from a sequence — one entry per query, the last repeating — and
/// counts the queries, so a test can pin how often a handler method asks.
private final class StubProbe: HomebrewServiceProbe, @unchecked Sendable {
    let isRegistered: Bool
    private let loadedLabels: [String?]
    private(set) var loadedLabelQueries = 0

    init(isRegistered: Bool = false, loadedLabels: [String?]) {
        self.isRegistered = isRegistered
        self.loadedLabels = loadedLabels
    }

    convenience init(isRegistered: Bool = false, loadedLabel: String? = nil) {
        self.init(isRegistered: isRegistered, loadedLabels: [loadedLabel])
    }

    var loadedLabel: String? {
        defer { loadedLabelQueries += 1 }
        return loadedLabels[min(loadedLabelQueries, loadedLabels.count - 1)]
    }
}

private struct KickstartCall: Equatable {
    let label: String
    let killRunning: Bool
}

private struct StubProcessGateway: ProcessGateway {
    var pids: [Int32] = []
    var locked: Bool = false
    var spawnResult: Int32? = 42
    var acquireResult: Bool = false
    var runningPIDs: Set<Int32> = []

    var resourceSnapshot: ResourceSnapshot { .init(cpuUser: 0, cpuSystem: 0, peakRSS: 0, currentRSS: 0) }
    var overlayPIDs: [Int32] { pids }
    func spawnDaemon(executablePath: String) -> Int32? { spawnResult }
    func sendSignal(_ pid: Int32, signal: Int32) -> Bool { true }
    func isRunning(_ pid: Int32) -> Bool { runningPIDs.contains(pid) }
    func acquireLock() -> Bool { acquireResult }
    var isLocked: Bool { locked }
    func releaseLock() {}
    func runLaunchctl(_ arguments: [String]) -> Int32 { 0 }
    func isLaunchdJobLoaded(label: String) -> Bool { false }
    func kickstartLaunchdJob(label: String, killRunning: Bool) -> Result<Int32, LaunchdKickstartFailure> {
        fatalError("unused: the stub is never under launchd")
    }
    func findExecutable(_ name: String) -> String? { nil }
    func run(executable: String, arguments: [String]) -> Int32 { 0 }
    func runInteractiveShell(_ command: String) -> Int32 { 0 }
    func runCapturingOutput(executable: String, arguments: [String]) -> String? { nil }
    func runProcess(executable: String, arguments: [String], environment: [String: String]) async throws -> (
        status: Int32, stdout: String, stderr: String
    ) { fatalError("unused") }
    func runStreaming(executable: String, arguments: [String]) -> AsyncStream<String> {
        AsyncStream { $0.finish() }
    }
}

private final class SpyProcessGateway: ProcessGateway, @unchecked Sendable {
    struct SignalCall: Equatable {
        let pid: Int32
        let signal: Int32
    }

    let overlayPIDsValue: [Int32]
    var locked: Bool
    private let spawnResult: Int32?
    private let kickstartResult: Result<Int32, LaunchdKickstartFailure>
    private let releaseClearsLock: Bool
    private var runningResponses: [Int32: [Bool]]
    private(set) var releaseLockCalled = false
    private(set) var sentSignals: [SignalCall] = []
    private(set) var kickstarts: [KickstartCall] = []
    private(set) var spawnCount = 0

    init(
        overlayPIDs: [Int32] = [],
        locked: Bool = false,
        spawnResult: Int32? = nil,
        kickstartResult: Result<Int32, LaunchdKickstartFailure> = .failure(.exitStatus(113)),
        runningResponses: [Int32: [Bool]] = [:],
        releaseClearsLock: Bool = true
    ) {
        self.overlayPIDsValue = overlayPIDs
        self.locked = locked
        self.spawnResult = spawnResult
        self.kickstartResult = kickstartResult
        self.runningResponses = runningResponses
        self.releaseClearsLock = releaseClearsLock
    }

    var resourceSnapshot: ResourceSnapshot { .init(cpuUser: 0, cpuSystem: 0, peakRSS: 0, currentRSS: 0) }
    var overlayPIDs: [Int32] { overlayPIDsValue }
    func spawnDaemon(executablePath: String) -> Int32? {
        spawnCount += 1
        return spawnResult
    }
    func sendSignal(_ pid: Int32, signal: Int32) -> Bool {
        sentSignals.append(.init(pid: pid, signal: signal))
        return true
    }
    func isRunning(_ pid: Int32) -> Bool {
        guard var responses = runningResponses[pid], let next = responses.first else { return false }
        responses.removeFirst()
        runningResponses[pid] = responses
        return next
    }
    func acquireLock() -> Bool { false }
    var isLocked: Bool { locked }
    func releaseLock() {
        releaseLockCalled = true
        if releaseClearsLock {
            locked = false
        }
    }
    func runLaunchctl(_ arguments: [String]) -> Int32 { 0 }
    func isLaunchdJobLoaded(label: String) -> Bool { false }
    func kickstartLaunchdJob(label: String, killRunning: Bool) -> Result<Int32, LaunchdKickstartFailure> {
        kickstarts.append(.init(label: label, killRunning: killRunning))
        return kickstartResult
    }
    func findExecutable(_ name: String) -> String? { nil }
    func run(executable: String, arguments: [String]) -> Int32 { 0 }
    func runInteractiveShell(_ command: String) -> Int32 { 0 }
    func runCapturingOutput(executable: String, arguments: [String]) -> String? { nil }
    func runProcess(executable: String, arguments: [String], environment: [String: String]) async throws -> (
        status: Int32, stdout: String, stderr: String
    ) { fatalError("unused") }
    func runStreaming(executable: String, arguments: [String]) -> AsyncStream<String> {
        AsyncStream { $0.finish() }
    }
}

/// A daemon (pid 42) that the handler stops and then starts again as pid 84 — whether the
/// start goes through `spawnDaemon` or launchd's `kickstart`.
private final class RestartSuccessProcessGateway: ProcessGateway, @unchecked Sendable {
    struct SignalCall: Equatable {
        let pid: Int32
        let signal: Int32
    }

    private enum Phase {
        case runningExisting
        case stopped
        case restarted
    }

    private var phase: Phase = .runningExisting
    private(set) var releaseLockCalled = false
    private(set) var sentSignals: [SignalCall] = []
    private(set) var kickstarts: [KickstartCall] = []
    private(set) var spawnCount = 0

    var resourceSnapshot: ResourceSnapshot { .init(cpuUser: 0, cpuSystem: 0, peakRSS: 0, currentRSS: 0) }
    var overlayPIDs: [Int32] {
        switch phase {
        case .runningExisting: [42]
        case .stopped, .restarted: []
        }
    }

    func spawnDaemon(executablePath: String) -> Int32? {
        spawnCount += 1
        phase = .restarted
        return 84
    }

    func sendSignal(_ pid: Int32, signal: Int32) -> Bool {
        sentSignals.append(.init(pid: pid, signal: signal))
        return true
    }

    func isRunning(_ pid: Int32) -> Bool {
        switch (phase, pid) {
        case (.runningExisting, 42):
            return false
        case (.restarted, 84):
            return true
        default:
            return false
        }
    }

    func acquireLock() -> Bool { false }
    var isLocked: Bool { phase == .runningExisting }

    func releaseLock() {
        releaseLockCalled = true
        phase = .stopped
    }

    func runLaunchctl(_ arguments: [String]) -> Int32 { 0 }
    func isLaunchdJobLoaded(label: String) -> Bool { false }
    func kickstartLaunchdJob(label: String, killRunning: Bool) -> Result<Int32, LaunchdKickstartFailure> {
        kickstarts.append(.init(label: label, killRunning: killRunning))
        phase = .restarted
        return .success(84)
    }
    func findExecutable(_ name: String) -> String? { nil }
    func run(executable: String, arguments: [String]) -> Int32 { 0 }
    func runInteractiveShell(_ command: String) -> Int32 { 0 }
    func runCapturingOutput(executable: String, arguments: [String]) -> String? { nil }
    func runProcess(executable: String, arguments: [String], environment: [String: String]) async throws -> (
        status: Int32, stdout: String, stderr: String
    ) { fatalError("unused") }
    func runStreaming(executable: String, arguments: [String]) -> AsyncStream<String> {
        AsyncStream { $0.finish() }
    }
}
