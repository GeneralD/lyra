import Dependencies

/// Where the daemon's main loop publishes its heartbeat (#412). Write-only, like the
/// output sinks: nothing in the daemon reads it back. The live instance writes it after the
/// pid line of the lock file `lyra.pid`, where `lyra healthcheck` reads it.
public protocol DaemonHeartbeatWriter: Sendable {
    /// Whether the writer is turned on. The main-loop watch runs while this or the stall
    /// log is on.
    var isEnabled: Bool { get }
    /// Publishes one heartbeat, replacing the last. No-op when disabled.
    func publish(_ heartbeat: DaemonHeartbeat)
}

public enum DaemonHeartbeatWriterKey: TestDependencyKey {
    /// Disabled by default, so a test that does not override `$0.daemonHeartbeatWriter`
    /// writes no heartbeat and does not start the main-loop watch on its account.
    public static let testValue: any DaemonHeartbeatWriter = DisabledDaemonHeartbeatWriter()
}

extension DependencyValues {
    public var daemonHeartbeatWriter: any DaemonHeartbeatWriter {
        get { self[DaemonHeartbeatWriterKey.self] }
        set { self[DaemonHeartbeatWriterKey.self] = newValue }
    }
}

private struct DisabledDaemonHeartbeatWriter: DaemonHeartbeatWriter {
    var isEnabled: Bool { false }
    func publish(_ heartbeat: DaemonHeartbeat) {}
}
