import Darwin
import Domain
import Foundation

// launchd job queries for the brew services daemon (#385). Split from DarwinGateway.swift
// to keep that file focused; the conformance is completed here.
extension DarwinGateway {
    public func isLaunchdJobLoaded(label: String) -> Bool {
        isLaunchdJobLoaded(label: label, launchctl: Self.launchctlPath)
    }

    public func kickstartLaunchdJob(label: String, killRunning: Bool) -> Result<Int32, LaunchdKickstartFailure> {
        kickstartLaunchdJob(label: label, killRunning: killRunning, launchctl: Self.launchctlPath)
    }
}

// MARK: - Internal (launchctl path is injectable so tests can substitute a script)

extension DarwinGateway {
    static let launchctlPath = "/bin/launchctl"

    func isLaunchdJobLoaded(label: String, launchctl: String) -> Bool {
        loadedLaunchdTarget(label: label, launchctl: launchctl) != nil
    }

    func kickstartLaunchdJob(
        label: String, killRunning: Bool, launchctl: String
    ) -> Result<Int32, LaunchdKickstartFailure> {
        // An unloaded job is aimed at the gui domain, so launchctl itself reports it (113 when
        // that domain exists; 112 or 125 on a machine with no gui domain for this user).
        let target = loadedLaunchdTarget(label: label, launchctl: launchctl) ?? "gui/\(getuid())/\(label)"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: launchctl)
        task.arguments = ["kickstart"] + (killRunning ? ["-k"] : []) + ["-p", target]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return .failure(.exitStatus(-1)) }
        // Read before waiting: a child that fills the pipe buffer blocks until it is drained.
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return .failure(.exitStatus(task.terminationStatus)) }
        guard
            let pid = String(data: output, encoding: .utf8)
                .flatMap({ Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
        else { return .failure(.missingPID) }
        return .success(pid)
    }
}

// MARK: - Private

extension DarwinGateway {
    /// The first domain target in which launchd has the job: `gui/<uid>`, then `user/<uid>` —
    /// brew loads jobs there when it runs under SSH or sudo (Homebrew `services/system.rb`).
    /// `launchctl print` exits 0 for a loaded job even when it is not running.
    private func loadedLaunchdTarget(label: String, launchctl: String) -> String? {
        let uid = getuid()
        return ["gui", "user"]
            .map { "\($0)/\(uid)/\(label)" }
            .first { target in
                runDiscardingOutput(executable: launchctl, arguments: ["print", target]) == 0
            }
    }

    /// `print` writes more than 11 KB for a job, so its output goes to the null device
    /// rather than a pipe nobody drains.
    private func runDiscardingOutput(executable: String, arguments: [String]) -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return -1 }
        task.waitUntilExit()
        return task.terminationStatus
    }
}
