import DaemonHealth
import Dependencies
import Domain

extension DaemonHeartbeatWriterKey: DependencyKey {
    /// The daemon's heartbeat (#412), always on: the second line of `lyra.pid`. Only the
    /// descriptor that holds the lock can write it, so the line goes to the live
    /// `ProcessGateway`, the one instance `ProcessHandler` takes the lock with; a process
    /// that does not hold it, such as the CLI, writes nothing.
    public static let liveValue: any DaemonHeartbeatWriter = LockFileHeartbeatWriter(record: {
        ProcessGatewayKey.liveValue.recordLockDetail($0)
    })
}
