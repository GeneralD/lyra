import Dependencies
import Domain
import Foundation

public struct ProcessHandlerImpl {
    private let startupDelay: Duration
    private let pollDelay: Duration
    private let maxPollingAttempts: Int

    public init(
        startupDelay: Duration = .milliseconds(500),
        pollDelay: Duration = .milliseconds(100),
        maxPollingAttempts: Int = 20
    ) {
        self.startupDelay = startupDelay
        self.pollDelay = pollDelay
        self.maxPollingAttempts = maxPollingAttempts
    }

    @Dependency(\.processGateway) private var gateway
    @Dependency(\.homebrewServiceProbe) private var homebrew
    @Dependency(\.continuousClock) private var clock
}

// When launchd owns the daemon (a loaded brew services job, #385), `start` and `restart`
// ask launchd to do it, and `stop` refuses: the job's `KeepAlive` starts the daemon again
// the moment it dies, so a stop from here cannot hold.
extension ProcessHandlerImpl: ProcessHandler {
    public func start() async -> StartResult {
        guard !gateway.isLocked, gateway.overlayPIDs.isEmpty else {
            return .failure(.alreadyRunning)
        }
        guard let label = homebrew.loadedLabel else { return await spawnedDaemon() }
        return await launchdStarted(label: label, killRunning: false)
    }

    public func stop() async -> StopResult {
        guard homebrew.loadedLabel == nil else { return .failure(.managedByHomebrew) }
        return await signalStop()
    }

    public func restart() async -> StartResult {
        if let label = homebrew.loadedLabel { return await launchdStarted(label: label, killRunning: true) }
        guard case .success = await signalStop() else { return .failure(.stopFailed) }
        // Through `start()`, not a shared body: stopping takes seconds, and `brew services
        // start` can load the job in between.
        return await start()
    }

    public func acquireDaemonLock() -> Bool {
        gateway.acquireLock()
    }
}

extension ProcessHandlerImpl {
    private func spawnedDaemon() async -> StartResult {
        let executablePath = Bundle.main.executablePath ?? CommandLine.arguments[0]
        guard let pid = gateway.spawnDaemon(executablePath: executablePath) else {
            return .failure(.spawnFailed(detail: "Failed to launch daemon process"))
        }
        return await confirmedRunning(pid: pid)
    }

    private func launchdStarted(label: String, killRunning: Bool) async -> StartResult {
        switch gateway.kickstartLaunchdJob(label: label, killRunning: killRunning) {
        case .success(let pid): return await confirmedRunning(pid: pid)
        case .failure(let failure): return .failure(.kickstartFailed(failure))
        }
    }

    private func confirmedRunning(pid: Int32) async -> StartResult {
        try? await clock.sleep(for: startupDelay)
        guard gateway.isRunning(pid) else {
            return .failure(.daemonExitedImmediately)
        }
        return .success(.started(pid: pid))
    }

    private func signalStop() async -> StopResult {
        let pids = gateway.overlayPIDs
        guard !pids.isEmpty else {
            guard gateway.isLocked else { return .success(.notRunning) }
            gateway.releaseLock()
            return .success(.notRunning)
        }

        for pid in pids { _ = gateway.sendSignal(pid, signal: SIGTERM) }
        for _ in 0..<maxPollingAttempts {
            guard pids.contains(where: { gateway.isRunning($0) }) else { break }
            try? await clock.sleep(for: pollDelay)
        }
        for pid in pids where gateway.isRunning(pid) { _ = gateway.sendSignal(pid, signal: SIGKILL) }
        try? await clock.sleep(for: pollDelay)
        gateway.releaseLock()

        for _ in 0..<maxPollingAttempts {
            guard gateway.isLocked else { return .success(.stopped) }
            try? await clock.sleep(for: pollDelay)
        }
        return gateway.isLocked ? .failure(.lockReleaseTimedOut) : .success(.stopped)
    }
}
