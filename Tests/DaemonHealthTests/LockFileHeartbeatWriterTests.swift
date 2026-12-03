import Domain
import TestSupport
import Testing

@testable import DaemonHealth

@Suite("LockFileHeartbeatWriter")
struct LockFileHeartbeatWriterTests {
    @Test("the writer is always on")
    func isEnabled() {
        #expect(LockFileHeartbeatWriter(record: { _ in }).isEnabled)
    }

    @Test("each heartbeat reaches the lock file as its v1 line, in order")
    func publishesLines() {
        let recorded = Collector<String>()
        let writer = LockFileHeartbeatWriter(record: { recorded.append($0) })

        writer.publish(
            DaemonHeartbeat(uptime: 100, interval: 2, lag: 0, worstRecentLag: 0, stalls: 0, worstLagSinceStart: 0))
        writer.publish(
            DaemonHeartbeat(uptime: 108.5, interval: 2, lag: 4, worstRecentLag: 4, stalls: 1, worstLagSinceStart: 4))

        #expect(
            recorded.values == [
                "v1 0000000100.000 02.00 0000.000 0000.000 00000 0000.000\n",
                "v1 0000000108.500 02.00 0004.000 0004.000 00001 0004.000\n",
            ])
    }
}
