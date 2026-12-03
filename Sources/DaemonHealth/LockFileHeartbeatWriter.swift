import Domain

/// Writes the daemon's heartbeat after the pid line of `lyra.pid` (#412), in
/// `HeartbeatCodec`'s line. The line goes to a function value: the live one, wired in
/// `DependencyInjection`, hands it to `ProcessGateway.recordLockDetail` on the gateway that
/// holds the lock, and a test passes its own.
public struct LockFileHeartbeatWriter {
    private let record: @Sendable (String) -> Void
    private let codec = HeartbeatCodec()

    public init(record: @escaping @Sendable (String) -> Void) {
        self.record = record
    }
}

extension LockFileHeartbeatWriter: DaemonHeartbeatWriter {
    public var isEnabled: Bool { true }

    public func publish(_ heartbeat: DaemonHeartbeat) {
        record(codec.encoded(heartbeat))
    }
}
