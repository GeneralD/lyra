import App
import ArgumentParser
import Dependencies
import Domain
import Testing

@testable import CLI

// MARK: - Shared Test Doubles

private struct StubProcessHandler: ProcessHandler {
    var startResult: StartResult = .success(.started(pid: 42))
    var stopResult: StopResult = .success(.stopped)
    var restartResult: StartResult = .success(.started(pid: 43))
    var acquireDaemonLockResult = false

    func start() async -> StartResult { startResult }
    func stop() async -> StopResult { stopResult }
    func restart() async -> StartResult { restartResult }
    func acquireDaemonLock() -> Bool { acquireDaemonLockResult }
}

/// Counts `stop()` so a test can prove the command never reached it.
private final class SpyProcessHandler: ProcessHandler, @unchecked Sendable {
    private(set) var stopCount = 0

    func start() async -> StartResult { .success(.started(pid: 42)) }
    func stop() async -> StopResult {
        stopCount += 1
        return .success(.stopped)
    }
    func restart() async -> StartResult { .success(.started(pid: 43)) }
    func acquireDaemonLock() -> Bool { false }
}

private struct StubServiceHandler: ServiceHandler {
    var installReadiness: ServiceInstallReadinessResult = .success(.ready)
    var installResult: ServiceInstallResult = .success(.installed(path: "/tmp/plist"))
    var uninstallResult: ServiceUninstallResult = .success(.uninstalled)

    func install() -> ServiceInstallResult { installResult }
    func uninstall() -> ServiceUninstallResult { uninstallResult }
}

private struct StubHealthHandler: HealthHandler {
    var report: HealthCheckReport = .success(HealthCheckPassed(entries: []))

    func check() async -> HealthCheckReport { report }
}

private struct StubConfigHandler: ConfigHandler {
    var templateResult: String? = "# config template"
    var writeResult: ConfigWriteResult = .success(.created(path: "/tmp/config.toml"))
    var pathResult: ConfigPathResult = .success(.found(path: "/tmp/config.toml"))
    var editResult: ConfigLaunchResult = .success(.launched(path: "/tmp/config.toml"))
    var openResult: ConfigLaunchResult = .success(.launched(path: "/tmp/config.toml"))

    func template(format: ConfigFormat) -> String? { templateResult }
    func writeTemplate(format: ConfigFormat, force: Bool) -> ConfigWriteResult { writeResult }
    func configPath() -> ConfigPathResult { pathResult }
    func editConfig() -> ConfigLaunchResult { editResult }
    func openConfig() -> ConfigLaunchResult { openResult }
}

private struct StubTrackHandler: TrackHandler {
    var info = NowPlayingInfo(title: "Test Song", artist: "Test Artist")

    func fetchInfo(query: TrackQuery) async -> NowPlayingInfo { info }
}

private struct StubBenchmarkHandler: BenchmarkHandler {
    var entries: [BenchmarkEntry] = [
        BenchmarkEntry(
            scenario: .idle,
            durationSeconds: 5,
            cpuUserSeconds: 0.01,
            cpuSystemSeconds: 0.005,
            peakRSSBytes: 1024,
            currentRSSBytes: 512
        )
    ]

    func run(scenarios: [BenchmarkScenario], duration: Double) -> AsyncStream<BenchmarkUpdate> {
        let entries = self.entries
        return AsyncStream { continuation in
            continuation.yield(.header)
            for entry in entries {
                continuation.yield(.completed(entry))
            }
            continuation.finish()
        }
    }

    func measure(scenarios: [BenchmarkScenario], duration: Double) async -> [BenchmarkEntry] {
        entries
    }
}

private struct StubVersionHandler: VersionHandler {
    var version: String = "1.0.0"
}

private final class SpyStandardOutput: StandardOutput, @unchecked Sendable {
    private(set) var writtenMessages: [String] = []
    private(set) var writtenJsonCount = 0
    private(set) var writtenBenchmarkUpdates: [BenchmarkUpdate] = []
    private(set) var writtenInstallReadiness: [ServiceInstallReadinessResult] = []
    private(set) var writtenInstallResults: [ServiceInstallResult] = []
    private(set) var writtenUninstallResults: [ServiceUninstallResult] = []

    func write(_ message: String) { writtenMessages.append(message) }
    func writeError(_ message: String) {}
    func writeJson(_ value: some Encodable & Sendable) { writtenJsonCount += 1 }
    func write(_ result: StartResult) {}
    func write(_ result: StopResult) {}
    func write(_ result: ServiceInstallResult) { writtenInstallResults.append(result) }
    func write(_ result: ServiceInstallReadinessResult) { writtenInstallReadiness.append(result) }
    func write(_ result: ServiceUninstallResult) { writtenUninstallResults.append(result) }
    func write(_ result: ConfigWriteResult) {}
    func write(_ result: ConfigPathResult) {}
    func write(_ result: ConfigLaunchResult) {}
    func write(_ result: HealthCheckReport) {}
    func write(_ update: BenchmarkUpdate) { writtenBenchmarkUpdates.append(update) }
}

@MainActor
private final class SpyForegroundApplicationRunner {
    private(set) var runCount = 0

    func runAccessory() {
        runCount += 1
    }
}

// MARK: - StartCommand

@Suite("StartCommand")
struct StartCommandTests {
    @Test("success path does not throw")
    func successPath() async throws {
        try await withDependencies {
            $0.processHandler = StubProcessHandler(startResult: .success(.started(pid: 123)))
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = StartCommand()
            try await cmd.run()
        }
    }

    @Test("failure path throws ExitCode.failure")
    func failurePath() async {
        await withDependencies {
            $0.processHandler = StubProcessHandler(startResult: .failure(.alreadyRunning))
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = StartCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
    }

    @Test("spawn failure throws ExitCode.failure")
    func spawnFailure() async {
        await withDependencies {
            $0.processHandler = StubProcessHandler(
                startResult: .failure(.spawnFailed(detail: "exec failed"))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = StartCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
    }

    @Test("a failed launchd kickstart throws ExitCode.failure (#385)")
    func kickstartFailure() async {
        await withDependencies {
            $0.processHandler = StubProcessHandler(
                startResult: .failure(.kickstartFailed(.exitStatus(113)))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = StartCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
    }
}

// MARK: - StopCommand

@Suite("StopCommand")
struct StopCommandTests {
    @Test("stopped successfully does not throw")
    func stopped() async throws {
        try await withDependencies {
            $0.processHandler = StubProcessHandler(stopResult: .success(.stopped))
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = StopCommand()
            try await cmd.run()
        }
    }

    @Test("not running does not throw")
    func notRunning() async throws {
        try await withDependencies {
            $0.processHandler = StubProcessHandler(stopResult: .success(.notRunning))
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = StopCommand()
            try await cmd.run()
        }
    }

    @Test("lock release timed out throws ExitCode.failure")
    func lockReleaseTimedOut() async {
        await withDependencies {
            $0.processHandler = StubProcessHandler(stopResult: .failure(.lockReleaseTimedOut))
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = StopCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
    }

    @Test("a daemon managed by brew services throws ExitCode.failure (#385)")
    func managedByHomebrew() async {
        await withDependencies {
            $0.processHandler = StubProcessHandler(stopResult: .failure(.managedByHomebrew))
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = StopCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
    }
}

// MARK: - RestartCommand

@Suite("RestartCommand")
struct RestartCommandTests {
    @Test("success path does not throw")
    func successPath() async throws {
        try await withDependencies {
            $0.processHandler = StubProcessHandler(restartResult: .success(.started(pid: 99)))
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = RestartCommand()
            try await cmd.run()
        }
    }

    @Test("failure path throws ExitCode.failure")
    func failurePath() async {
        await withDependencies {
            $0.processHandler = StubProcessHandler(restartResult: .failure(.stopFailed))
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = RestartCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
    }

    @Test("a failed launchd kickstart throws ExitCode.failure (#385)")
    func kickstartFailure() async {
        await withDependencies {
            $0.processHandler = StubProcessHandler(restartResult: .failure(.kickstartFailed(.missingPID)))
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = RestartCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
    }
}

// MARK: - DaemonCommand

@MainActor
@Suite("DaemonCommand")
struct DaemonCommandTests {
    @Test("acquires daemon lock and runs foreground app")
    func successPath() throws {
        let applicationRunner = SpyForegroundApplicationRunner()

        try withDependencies {
            $0.foregroundApplicationRunner = ForegroundApplicationRunner {
                applicationRunner.runAccessory()
            }
            $0.processHandler = StubProcessHandler(acquireDaemonLockResult: true)
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = DaemonCommand()
            try cmd.run()
        }

        #expect(applicationRunner.runCount == 1)
    }

    @Test("throws and writes message when daemon lock is unavailable")
    func lockUnavailable() {
        let output = SpyStandardOutput()
        let applicationRunner = SpyForegroundApplicationRunner()

        withDependencies {
            $0.foregroundApplicationRunner = ForegroundApplicationRunner {
                applicationRunner.runAccessory()
            }
            $0.processHandler = StubProcessHandler(acquireDaemonLockResult: false)
            $0.standardOutput = output
        } operation: {
            let cmd = DaemonCommand()
            #expect(throws: ExitCode.failure) {
                try cmd.run()
            }
        }

        #expect(applicationRunner.runCount == 0)
        #expect(output.writtenMessages == ["Another lyra daemon is already running"])
    }
}

// MARK: - HealthcheckCommand

@Suite("HealthcheckCommand")
struct HealthcheckCommandTests {
    @Test("all checks pass does not throw")
    func allPass() async throws {
        try await withDependencies {
            $0.healthHandler = StubHealthHandler(
                report: .success(
                    HealthCheckPassed(entries: [
                        HealthReportEntry(
                            serviceName: "A",
                            result: HealthCheckResult(status: .pass, detail: "ok")
                        )
                    ]))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = HealthcheckCommand()
            try await cmd.run()
        }
    }

    @Test("warnings only does not throw")
    func warningsOnly() async throws {
        try await withDependencies {
            $0.healthHandler = StubHealthHandler(
                report: .success(
                    HealthCheckPassed(entries: [
                        HealthReportEntry(
                            serviceName: "A",
                            result: HealthCheckResult(status: .warn, detail: "busy")
                        )
                    ]))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = HealthcheckCommand()
            try await cmd.run()
        }
    }

    @Test("some checks fail throws ExitCode.failure")
    func someFail() async {
        await withDependencies {
            $0.healthHandler = StubHealthHandler(
                report: .failure(
                    HealthCheckFailed(entries: [
                        HealthReportEntry(
                            serviceName: "A",
                            result: HealthCheckResult(status: .fail, detail: "unreachable")
                        )
                    ]))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = HealthcheckCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
    }
}

// MARK: - ServiceInstallCommand

@Suite("ServiceInstallCommand")
struct ServiceInstallCommandTests {
    @Test("stop succeeds and install succeeds does not throw")
    func bothSucceed() async throws {
        let processHandler = SpyProcessHandler()
        let output = SpyStandardOutput()
        try await withDependencies {
            $0.processHandler = processHandler
            $0.serviceHandler = StubServiceHandler(
                installResult: .success(.installed(path: "/tmp/plist"))
            )
            $0.standardOutput = output
        } operation: {
            let cmd = ServiceInstallCommand()
            try await cmd.run()
        }
        #expect(processHandler.stopCount == 1)
        #expect(output.writtenInstallReadiness == [.success(.ready)])
        #expect(output.writtenInstallResults == [.success(.installed(path: "/tmp/plist"))])
    }

    @Test("brew-managed install stops nothing and reports managedByHomebrew (#380)")
    func managedByHomebrewStopsNothing() async {
        let processHandler = SpyProcessHandler()
        let output = SpyStandardOutput()
        await withDependencies {
            $0.processHandler = processHandler
            $0.serviceHandler = StubServiceHandler(installReadiness: .failure(.managedByHomebrew))
            $0.standardOutput = output
        } operation: {
            let cmd = ServiceInstallCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
        #expect(processHandler.stopCount == 0)
        #expect(output.writtenInstallReadiness == [.failure(.managedByHomebrew)])
        #expect(output.writtenInstallResults.isEmpty)
    }

    @Test("stop fails throws before install")
    func stopFails() async {
        await withDependencies {
            $0.processHandler = StubProcessHandler(stopResult: .failure(.lockReleaseTimedOut))
            $0.serviceHandler = StubServiceHandler()
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = ServiceInstallCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
    }

    @Test("stop succeeds but install fails throws ExitCode.failure")
    func installFails() async {
        await withDependencies {
            $0.processHandler = StubProcessHandler(stopResult: .success(.stopped))
            $0.serviceHandler = StubServiceHandler(
                installResult: .failure(.managedByHomebrew)
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = ServiceInstallCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
    }
}

// MARK: - ServiceUninstallCommand

@Suite("ServiceUninstallCommand")
struct ServiceUninstallCommandTests {
    @Test("uninstall succeeds and stop succeeds does not throw")
    func bothSucceed() async throws {
        let processHandler = SpyProcessHandler()
        let output = SpyStandardOutput()
        try await withDependencies {
            $0.serviceHandler = StubServiceHandler(
                uninstallResult: .success(.uninstalled)
            )
            $0.processHandler = processHandler
            $0.standardOutput = output
        } operation: {
            let cmd = ServiceUninstallCommand()
            try await cmd.run()
        }
        #expect(processHandler.stopCount == 1)
        #expect(output.writtenUninstallResults == [.success(.uninstalled)])
    }

    @Test("uninstall that leaves a brew services registration stops nothing and succeeds (#382)")
    func keepingHomebrewStopsNothing() async throws {
        let processHandler = SpyProcessHandler()
        let output = SpyStandardOutput()
        try await withDependencies {
            $0.serviceHandler = StubServiceHandler(
                uninstallResult: .success(.uninstalledKeepingHomebrew)
            )
            $0.processHandler = processHandler
            $0.standardOutput = output
        } operation: {
            let cmd = ServiceUninstallCommand()
            try await cmd.run()
        }
        #expect(processHandler.stopCount == 0)
        #expect(output.writtenUninstallResults == [.success(.uninstalledKeepingHomebrew)])
    }

    @Test("uninstall fails throws ExitCode.failure")
    func uninstallFails() async {
        await withDependencies {
            $0.serviceHandler = StubServiceHandler(
                uninstallResult: .failure(.notInstalled)
            )
            $0.processHandler = StubProcessHandler()
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = ServiceUninstallCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
    }

    @Test("uninstall succeeds but stop fails throws ExitCode.failure")
    func stopFails() async {
        await withDependencies {
            $0.serviceHandler = StubServiceHandler(
                uninstallResult: .success(.uninstalled)
            )
            $0.processHandler = StubProcessHandler(stopResult: .failure(.lockReleaseTimedOut))
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = ServiceUninstallCommand()
            await #expect(throws: ExitCode.failure) {
                try await cmd.run()
            }
        }
    }
}

// MARK: - ConfigTemplateCommand

@Suite("ConfigTemplateCommand")
struct ConfigTemplateCommandTests {
    @Test("template returns string does not throw")
    func templateExists() throws {
        try withDependencies {
            $0.configHandler = StubConfigHandler(templateResult: "# toml template")
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = try ConfigTemplateCommand.parse([])
            try cmd.run()
        }
    }

    @Test("template returns nil throws ValidationError")
    func templateNil() throws {
        try withDependencies {
            $0.configHandler = StubConfigHandler(templateResult: nil)
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = try ConfigTemplateCommand.parse([])
            #expect(throws: ValidationError.self) {
                try cmd.run()
            }
        }
    }
}

// MARK: - ConfigInitCommand

@Suite("ConfigInitCommand")
struct ConfigInitCommandTests {
    @Test("success path does not throw")
    func successPath() throws {
        try withDependencies {
            $0.configHandler = StubConfigHandler(
                writeResult: .success(.created(path: "/tmp/config.toml"))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = try ConfigInitCommand.parse([])
            try cmd.run()
        }
    }

    @Test("failure path throws ExitCode.failure")
    func failurePath() throws {
        try withDependencies {
            $0.configHandler = StubConfigHandler(
                writeResult: .failure(.failed(detail: "file exists"))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = try ConfigInitCommand.parse([])
            #expect(throws: ExitCode.failure) {
                try cmd.run()
            }
        }
    }
}

// MARK: - ConfigEditCommand

@Suite("ConfigEditCommand")
struct ConfigEditCommandTests {
    @Test("success path does not throw")
    func successPath() throws {
        try withDependencies {
            $0.configHandler = StubConfigHandler(
                editResult: .success(.launched(path: "/tmp/config.toml"))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = ConfigEditCommand()
            try cmd.run()
        }
    }

    @Test("failure path when config not found throws ExitCode.failure")
    func configNotFound() {
        withDependencies {
            $0.configHandler = StubConfigHandler(
                editResult: .failure(.failed(detail: "not found"))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = ConfigEditCommand()
            #expect(throws: ExitCode.failure) {
                try cmd.run()
            }
        }
    }

    @Test("launch failure throws ExitCode.failure")
    func launchFailure() {
        withDependencies {
            $0.configHandler = StubConfigHandler(
                editResult: .failure(.failed(detail: "launch failed"))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = ConfigEditCommand()
            #expect(throws: ExitCode.failure) {
                try cmd.run()
            }
        }
    }
}

// MARK: - ConfigOpenCommand

@Suite("ConfigOpenCommand")
struct ConfigOpenCommandTests {
    @Test("success path does not throw")
    func successPath() throws {
        try withDependencies {
            $0.configHandler = StubConfigHandler(
                openResult: .success(.launched(path: "/tmp/config.toml"))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = ConfigOpenCommand()
            try cmd.run()
        }
    }

    @Test("failure path when config not found throws ExitCode.failure")
    func configNotFound() {
        withDependencies {
            $0.configHandler = StubConfigHandler(
                openResult: .failure(.failed(detail: "not found"))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = ConfigOpenCommand()
            #expect(throws: ExitCode.failure) {
                try cmd.run()
            }
        }
    }

    @Test("launch failure throws ExitCode.failure")
    func launchFailure() {
        withDependencies {
            $0.configHandler = StubConfigHandler(
                openResult: .failure(.failed(detail: "launch failed"))
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = ConfigOpenCommand()
            #expect(throws: ExitCode.failure) {
                try cmd.run()
            }
        }
    }
}

// MARK: - TrackCommand

@Suite("TrackCommand")
struct TrackCommandTests {
    @Test("fetches info and writes JSON without throwing")
    func fetchInfo() async throws {
        try await withDependencies {
            $0.trackHandler = StubTrackHandler(
                info: NowPlayingInfo(title: "Song", artist: "Artist")
            )
            $0.standardOutput = SpyStandardOutput()
        } operation: {
            let cmd = try TrackCommand.parse([])
            try await cmd.run()
        }
    }
}

// MARK: - BenchmarkCommand

@Suite("BenchmarkCommand")
struct BenchmarkCommandTests {
    @Test("parse rejects zero duration via validate")
    func zeroDurationRejected() {
        #expect(throws: (any Error).self) {
            try BenchmarkCommand.parse(["--duration", "0"])
        }
    }

    @Test("parse accepts positive duration")
    func positiveDurationAccepted() throws {
        _ = try BenchmarkCommand.parse(["--duration", "5"])
    }

    @Test("json mode calls measure and writeJson")
    func jsonMode() async throws {
        let spy = SpyStandardOutput()
        try await withDependencies {
            $0.benchmarkHandler = StubBenchmarkHandler()
            $0.standardOutput = spy
        } operation: {
            let cmd = try BenchmarkCommand.parse(["--json"])
            try await cmd.run()
        }
        #expect(spy.writtenJsonCount == 1)
    }

    @Test("stream mode iterates run and calls write for each update")
    func streamMode() async throws {
        let spy = SpyStandardOutput()
        try await withDependencies {
            $0.benchmarkHandler = StubBenchmarkHandler()
            $0.standardOutput = spy
        } operation: {
            let cmd = try BenchmarkCommand.parse([])
            try await cmd.run()
        }
        #expect(spy.writtenBenchmarkUpdates.contains { if case .header = $0 { true } else { false } })
        #expect(spy.writtenBenchmarkUpdates.contains { if case .completed = $0 { true } else { false } })
    }
}

// MARK: - VersionCommand

@Suite("VersionCommand unit")
struct VersionCommandUnitTests {
    @Test("writes version string")
    func writesVersion() {
        let spy = SpyStandardOutput()
        withDependencies {
            $0.versionHandler = StubVersionHandler(version: "2.0.0")
            $0.standardOutput = spy
        } operation: {
            let cmd = VersionCommand()
            cmd.run()
        }
        #expect(spy.writtenMessages.contains("2.0.0"))
    }
}
