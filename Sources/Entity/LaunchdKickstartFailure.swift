/// Why `launchctl kickstart` could not start a launchd job (#385).
public enum LaunchdKickstartFailure: Error, Sendable, Equatable {
    /// `launchctl` exited non-zero (or could not be launched at all, reported as `-1`
    /// like `ProcessGateway.runLaunchctl`).
    case exitStatus(Int32)
    /// `launchctl` succeeded but printed no readable PID on stdout.
    case missingPID
}
