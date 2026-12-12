import Domain
import Foundation
import TestSupport
import Testing

@testable import DaemonHealth

/// The lock file's contents and the uptime come from the test, so every verdict and detail
/// is fixed. The contents are what the daemon writes: the pid line, then the heartbeat line
/// `HeartbeatCodec` encodes.
@Suite("DaemonHealthCheck")
struct DaemonHealthCheckTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let label: String
        let heartbeat: DaemonHeartbeat
        let now: Double
        let status: HealthCheckResult.Status
        var testDescription: String { "\(label) → \(status)" }
    }

    @Test(
        "the lateness now fails from 10 s and warns from 2 s, as does the worst of the last 60 s",
        arguments: [
            Case(label: "just written", heartbeat: beat(), now: 100, status: .pass),
            Case(label: "due, not late", heartbeat: beat(), now: 102, status: .pass),
            Case(label: "1.99 s late now", heartbeat: beat(), now: 103.99, status: .pass),
            Case(label: "2 s late now", heartbeat: beat(), now: 104, status: .warn),
            Case(label: "9.99 s late now", heartbeat: beat(), now: 111.99, status: .warn),
            Case(label: "10 s late now", heartbeat: beat(), now: 112, status: .fail),
            Case(label: "an hour late now", heartbeat: beat(), now: 3_700, status: .fail),
            // The lateness now is counted from the heartbeat's own sleep, not a fixed 2 s.
            Case(label: "6.5 s after a 5 s sleep", heartbeat: beat(interval: 5), now: 106.5, status: .pass),
            Case(label: "worst of 60 s 1.99", heartbeat: beat(worstRecent: 1.99), now: 100, status: .pass),
            Case(label: "worst of 60 s 2.0", heartbeat: beat(worstRecent: 2), now: 100, status: .warn),
            Case(label: "this wake-up 2.0 late", heartbeat: beat(lag: 2), now: 100, status: .warn),
            // A stall the daemon recovered from long ago does not warn.
            Case(label: "recovered", heartbeat: beat(stalls: 3, worstSince: 21.94), now: 100, status: .pass),
            // A heartbeat ahead of this process's uptime (the codec rounds it to the
            // millisecond) is fresh, not overdue.
            Case(label: "written after now", heartbeat: beat(), now: 99, status: .pass),
        ])
    func verdict(_ test: Case) async {
        let result = await check([contents(test.heartbeat)], now: test.now).healthCheck()

        #expect(result.status == test.status)
    }

    @Test("a fail and a warning from now name the lateness and the heartbeat's age")
    func overdueDetail() async {
        let failed = await check([contents(beat())], now: 125.9).healthCheck()
        let warned = await check([contents(beat())], now: 105.5).healthCheck()

        #expect(failed.detail == "pid 1637, main loop is 23.9s late (last heartbeat 25.9s ago)")
        #expect(warned.detail == "pid 1637, main loop is 3.5s late (last heartbeat 5.5s ago)")
    }

    @Test("a warning from the last 60 s names the worst lateness there")
    func recentDetail() async {
        let result = await check([contents(beat(worstRecent: 21.94))], now: 100).healthCheck()

        #expect(result.detail == "pid 1637, main loop was 21.9s late in the last 60s")
    }

    @Test("seconds are cut, not rounded, so a lateness under a limit never prints as the limit")
    func truncatedSeconds() async {
        let result = await check([contents(beat())], now: 111.99).healthCheck()

        #expect(result.status == .warn)
        #expect(result.detail == "pid 1637, main loop is 9.9s late (last heartbeat 11.9s ago)")
    }

    @Test(
        "a pass names the stalls since start and the worst of them",
        arguments: [
            (beat(), "pid 1637, main loop on time (no stalls since start)"),
            (beat(stalls: 1, worstSince: 2.5), "pid 1637, main loop on time (1 stall since start, worst 2.5s)"),
            (beat(stalls: 3, worstSince: 21.94), "pid 1637, main loop on time (3 stalls since start, worst 21.9s)"),
        ])
    func passDetail(_ heartbeat: DaemonHeartbeat, _ detail: String) async {
        let result = await check([contents(heartbeat)], now: 100).healthCheck()

        #expect(result.status == .pass)
        #expect(result.detail == detail)
    }

    @Test("with no process holding the lock, the line skips as not running")
    func notRunning() async {
        let calls = Collector<String>()

        let result = await check([nil], calls: calls).healthCheck()

        #expect(result.status == .skip)
        #expect(result.detail == "not running")
        #expect(calls.values == ["uptime", "lock"])
    }

    @Test(
        "a holder with no heartbeat line yet skips, naming the pid when there is one",
        arguments: [
            ("1637\n", "no heartbeat yet (pid 1637)"),
            ("1637", "no heartbeat yet (pid 1637)"),
            ("", "no heartbeat yet"),
            ("0\n", "no heartbeat yet"),
            // A pid is an Int32 on this system, so a larger number is no pid.
            ("2147483648\n", "no heartbeat yet"),
        ])
    func noHeartbeat(_ contents: String, _ detail: String) async {
        let result = await check([contents]).healthCheck()

        #expect(result.status == .skip)
        #expect(result.detail == detail)
    }

    @Test("a heartbeat caught halfway through a write is read once more and then judged")
    func tornThenWhole() async {
        let calls = Collector<String>()

        let result = await check(["1637\nv1 00001", contents(beat())], now: 100, calls: calls).healthCheck()

        #expect(result.status == .pass)
        #expect(calls.values == ["uptime", "lock", "lock", "uptime"])
    }

    @Test("a whole heartbeat is read once, between two reads of the clock")
    func readOnce() async {
        let calls = Collector<String>()

        _ = await check([contents(beat()), nil], now: 100, calls: calls).healthCheck()

        #expect(calls.values == ["uptime", "lock", "uptime"])
    }

    @Test("a pause of this process between its reads never fails a daemon that kept writing")
    func pauseBetweenReads() async {
        // The first clock read happens at 100. This process is then held up for 15 s, and
        // the daemon, still on time, rewrites its heartbeat meanwhile.
        let reads = Collector<String>()
        let time: @Sendable () -> Double = { reads.values.count > 1 ? 115 : 100 }
        let paused = DaemonHealthCheck(
            lockContents: {
                reads.append("lock")
                return contents(beat(uptime: time()))
            },
            uptime: {
                reads.append("uptime")
                return time()
            })

        let result = await paused.healthCheck()

        #expect(result.status == .pass)
    }

    @Test("a pause of this process after the first clock read never passes a daemon that stopped")
    func pauseBeforeLockRead() async {
        // The clock reads 100, this process is held up until 115, and the daemon stopped
        // writing at 101: newer than the first read, yet 12 s past its next wake-up. The
        // clock read after the lock shows it, and the second try judges it alone.
        let calls = Collector<String>()

        let result = await check([contents(beat(uptime: 101))], clock: [100, 115], calls: calls)
            .healthCheck()

        #expect(result.status == .fail)
        #expect(result.detail == "pid 1637, main loop is 12.0s late (last heartbeat 14.0s ago)")
        #expect(calls.values == ["uptime", "lock", "uptime", "uptime", "lock", "uptime"])
    }

    @Test("a pause of a second or more makes the lateness a floor and names the pause")
    func longPauseMarksFloor() async {
        // Heartbeat at 96 after a 2 s sleep: 2.0 s late at the clock read of 100, 7.0 s late
        // at the one of 105. Both warn, so the verdict stands, but the file was read
        // somewhere in between, so 2.0 s is only the least it can be.
        let result = await check([contents(beat(uptime: 96))], clock: [100, 105]).healthCheck()

        #expect(result.status == .warn)
        #expect(
            result.detail
                == "pid 1637, main loop is at least 2.0s late (last heartbeat at least 4.0s ago), "
                + "this check was held up 5.0s")
    }

    @Test("a pause under a second leaves the detail as read, and a pause of one second marks it")
    func pauseBoundary() async {
        let brief = await check([contents(beat(uptime: 96))], clock: [100, 100.9]).healthCheck()
        let exact = await check([contents(beat(uptime: 96))], clock: [100, 101]).healthCheck()

        #expect(brief.detail == "pid 1637, main loop is 2.0s late (last heartbeat 4.0s ago)")
        #expect(
            exact.detail
                == "pid 1637, main loop is at least 2.0s late (last heartbeat at least 4.0s ago), "
                + "this check was held up 1.0s")
    }

    @Test("a pause leaves a line that passes as it was, since it has no lateness to understate")
    func longPauseKeepsPass() async {
        // 100 → 101.5 on a heartbeat from 99: on time at both reads.
        let result = await check([contents(beat(uptime: 99))], clock: [100, 101.5]).healthCheck()

        #expect(result.status == .pass)
        #expect(result.detail == "pid 1637, main loop on time (no stalls since start)")
    }

    @Test("held up across a limit on both tries, the line skips as inconclusive")
    func heldUpTwice() async {
        // The daemon rewrites its heartbeat between the tries (101, then 130), and each try
        // reads the clock on both sides of a limit.
        let result = await check(
            [contents(beat(uptime: 101)), contents(beat(uptime: 130))], clock: [100, 115, 116, 145]
        ).healthCheck()

        #expect(result.status == .skip)
        #expect(result.detail == "inconclusive, this check was held up 29.0s (pid 1637)")
    }

    @Test(
        "a heartbeat still unreadable on the second read skips rather than guess a verdict",
        arguments: [
            ("1637\nv1 00001", "unreadable heartbeat (pid 1637)"),
            ("1637\nhello", "unreadable heartbeat (pid 1637)"),
            ("abc\n" + HeartbeatCodec().encoded(beat()), "unreadable heartbeat"),
            // No process has a pid of 0 or below, so a whole heartbeat under one is not judged.
            ("0\n" + HeartbeatCodec().encoded(beat()), "unreadable heartbeat"),
            ("-1\n" + HeartbeatCodec().encoded(beat()), "unreadable heartbeat"),
            // Darwin pids are Int32, so a line past that range is as unreal as a negative one.
            ("2147483648\n" + HeartbeatCodec().encoded(beat()), "unreadable heartbeat"),
            ("99999999999\n" + HeartbeatCodec().encoded(beat()), "unreadable heartbeat"),
        ])
    func unreadable(_ contents: String, _ detail: String) async {
        let calls = Collector<String>()

        let result = await check([contents, contents], calls: calls).healthCheck()

        #expect(result.status == .skip)
        #expect(result.detail == detail)
        #expect(calls.values == ["uptime", "lock", "lock"])
    }

    @Test("a daemon that exits between the two reads skips as not running")
    func exitedBetweenReads() async {
        let result = await check(["1637\nv1 00001", nil]).healthCheck()

        #expect(result.status == .skip)
        #expect(result.detail == "not running")
    }

    @Test("the live clock is this machine's uptime, the one the daemon writes its heartbeat on")
    func liveUptime() async {
        let fresh = DaemonHealthCheck(lockContents: {
            contents(beat(uptime: ProcessInfo.processInfo.systemUptime))
        })
        let stale = DaemonHealthCheck(lockContents: {
            contents(beat(uptime: ProcessInfo.processInfo.systemUptime - 30))
        })

        let freshResult = await fresh.healthCheck()
        let staleResult = await stale.healthCheck()

        #expect(freshResult.status == .pass)
        #expect(freshResult.detail == "pid 1637, main loop on time (no stalls since start)")
        // Written 30 s ago on the same clock, so about 28 s past its next wake-up.
        #expect(staleResult.status == .fail)
    }

    @Test("the line is named Daemon")
    func name() {
        #expect(check([nil]).serviceName == "Daemon")
    }

    /// A check whose clock stands still at `now`.
    private func check(
        _ reads: [String?], now: Double = 100, calls: Collector<String> = Collector()
    ) -> DaemonHealthCheck {
        check(reads, clock: [now], calls: calls)
    }

    /// A check that answers `reads` in turn (the last one again once they run out), reads
    /// `clock` in turn the same way as the uptime, and records each lock read and clock read
    /// in `calls`.
    private func check(
        _ reads: [String?], clock: [Double], calls: Collector<String> = Collector()
    ) -> DaemonHealthCheck {
        DaemonHealthCheck(
            lockContents: {
                let index = calls.values.filter { $0 == "lock" }.count
                calls.append("lock")
                return reads[min(index, reads.count - 1)]
            },
            uptime: {
                let index = calls.values.filter { $0 == "uptime" }.count
                calls.append("uptime")
                return clock[min(index, clock.count - 1)]
            })
    }
}

/// A heartbeat written at uptime 100 s after a 2 s sleep, on time unless a test says
/// otherwise.
private func beat(
    uptime: Double = 100, interval: Double = 2, lag: Double = 0, worstRecent: Double = 0, stalls: Int = 0,
    worstSince: Double = 0
) -> DaemonHeartbeat {
    DaemonHeartbeat(
        uptime: uptime, interval: interval, lag: lag, worstRecentLag: worstRecent, stalls: stalls,
        worstLagSinceStart: worstSince)
}

/// `lyra.pid` as the daemon with pid 1637 leaves it: the pid line, then the heartbeat line.
private func contents(_ heartbeat: DaemonHeartbeat) -> String {
    "1637\n" + HeartbeatCodec().encoded(heartbeat)
}
