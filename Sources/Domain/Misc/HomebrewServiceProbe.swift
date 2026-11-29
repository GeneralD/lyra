import Dependencies

/// Tells whether `brew services` owns lyra's daemon (#385).
///
/// Homebrew registers lyra as a launchd job with `KeepAlive = true`, so lyra cannot stop
/// that daemon by signalling it and must ask launchd to start or restart it instead.
/// "Owned" is decided by what launchd has loaded, not by a plist on disk: `brew services run`
/// loads the job without writing a plist, and `brew services stop --keep` leaves the plist
/// without loading it.
public protocol HomebrewServiceProbe: Sendable {
    /// The `brew services` plist is in LaunchAgents. Whether launchd has it loaded is not
    /// asked.
    var isRegistered: Bool { get }
    /// The label of the brew job launchd has loaded, if any. `KeepAlive` starts the daemon
    /// again whenever it dies.
    var loadedLabel: String? { get }
}

public enum HomebrewServiceProbeKey: TestDependencyKey {
    public static let testValue: any HomebrewServiceProbe = UnimplementedHomebrewServiceProbe()
}

extension DependencyValues {
    public var homebrewServiceProbe: any HomebrewServiceProbe {
        get { self[HomebrewServiceProbeKey.self] }
        set { self[HomebrewServiceProbeKey.self] = newValue }
    }
}

private struct UnimplementedHomebrewServiceProbe: HomebrewServiceProbe {
    var isRegistered: Bool { fatalError("HomebrewServiceProbe.isRegistered not implemented") }
    var loadedLabel: String? { fatalError("HomebrewServiceProbe.loadedLabel not implemented") }
}
