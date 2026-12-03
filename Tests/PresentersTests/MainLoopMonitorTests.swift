import Dependencies
import Domain
import Foundation
import TestSupport
import Testing
import os

@testable import Presenters

/// Drives the monitor one sleep at a time on `RecordingClock(TestClock())` and moves the
/// uptime seam by hand, so how late a wake-up is comes from the test, not from the
/// machine. Never `ImmediateClock`: the loop would spin on the main actor (#400).
@MainActor
@Suite("MainLoopMonitor", .timeLimit(.minutes(1)))
struct MainLoopMonitorTests {
    private let period = Duration.seconds(2)

    @Test("a wake-up 21.9 s late writes one line with the facts of that moment")
    func stallWritesLine() async throws {
        let fixture = try Fixture()
        defer { fixture.monitor.stop() }
        fixture.monitor.start()
        #expect(await fixture.clock.waitForSleeps(of: period, count: 1))

        await fixture.wake(after: 23.9)

        await fixture.log.lines.waitForCount(1)
        #expect(
            fixture.log.lines.values == [
                "2026-12-03T04:12:55+09:00 main loop was 21.9s late (limit 2.0s)"
                    + " | load 134.2/129.8/101.1 on 10 cores | main-thread priority 31 | pid 1637"
            ])
    }

    @Test("a main actor blocked before the loop first runs is a stall, measured from start")
    func stallBeforeFirstTurnIsMeasured() async throws {
        let fixture = try Fixture()
        defer { fixture.monitor.stop() }
        fixture.monitor.start()
        // Still on the main actor, so the loop's task has not had its first turn: 30 s
        // pass here as if the main actor were blocked right after start.
        fixture.uptime.withLock { $0 += 30 }
        #expect(await fixture.clock.waitForSleeps(of: period, count: 1))

        await fixture.wake(after: 2)
        // The next sleep is requested only after the first wake-up was observed, and the
        // line is written before it.
        #expect(await fixture.clock.waitForSleeps(of: period, count: 2))

        #expect(fixture.log.lines.count == 1)
        #expect(fixture.log.lines.values.first?.contains(" main loop was 30.0s late ") == true)
    }

    @Test("an on-time wake-up writes nothing; the stall after it is the first line")
    func onTimeWritesNothing() async throws {
        let fixture = try Fixture()
        defer { fixture.monitor.stop() }
        fixture.monitor.start()
        #expect(await fixture.clock.waitForSleeps(of: period, count: 1))

        await fixture.wake(after: 2)
        // The next sleep is requested only after the first wake-up was observed.
        #expect(await fixture.clock.waitForSleeps(of: period, count: 2))
        // A healthy wake-up pays nothing for the context a line would carry.
        #expect(fixture.contextReadCount == 0)
        await fixture.wake(after: 5)

        await fixture.log.lines.waitForCount(1)
        #expect(fixture.log.lines.count == 1)
        #expect(fixture.log.lines.values.first?.contains(" main loop was 3.0s late ") == true)
        // Load, core count, priority and pid: each read once, for the one line.
        #expect(fixture.contextReadCount == 4)
    }

    @Test("stalls within a minute of a line are only counted, and the next line carries the count")
    func stallsAreThrottledAcrossWakeUps() async throws {
        let fixture = try Fixture()
        defer { fixture.monitor.stop() }
        fixture.monitor.start()
        #expect(await fixture.clock.waitForSleeps(of: period, count: 1))

        await fixture.wake(after: 4)  // 2.0 s late: the first stall gets a line at once
        #expect(await fixture.clock.waitForSleeps(of: period, count: 2))
        await fixture.wake(after: 4)  // 2.0 s late, 4 s after that line: only counted
        #expect(await fixture.clock.waitForSleeps(of: period, count: 3))
        await fixture.wake(after: 62)  // 60.0 s late, 66 s after the first line: a line

        // Lines arrive in order on one loop, so a line for the second stall would be the
        // second one here and fail the checks on it.
        await fixture.log.lines.waitForCount(2)
        let lines = fixture.log.lines.values
        #expect(lines.count == 2)
        #expect(lines.first?.contains(" main loop was 2.0s late ") == true)
        #expect(lines.first?.hasSuffix(" | pid 1637") == true)
        #expect(lines.last?.contains(" main loop was 60.0s late ") == true)
        #expect(lines.last?.hasSuffix(" | pid 1637 | 1 suppressed since last line") == true)
    }

    @Test("with the stall log and the heartbeat writer both disabled, start runs nothing (#412)")
    func bothDisabledStartsNothing() throws {
        let fixture = try Fixture(stallLog: false, heartbeat: false)

        fixture.monitor.start()

        #expect(!fixture.monitor.isRunning)
        #expect(fixture.clock.sleepCount(of: period) == 0)
        #expect(fixture.heartbeats.count == 0)
    }

    @Test("start publishes a heartbeat at once, and every wake-up publishes the next (#412)")
    func heartbeatAtStartAndEachWakeUp() async throws {
        let fixture = try Fixture(heartbeat: true)
        defer { fixture.monitor.stop() }

        fixture.monitor.start()
        // Published before start returns, so a reader has a line from the first moment.
        #expect(
            fixture.heartbeats.values == [
                DaemonHeartbeat(
                    uptime: 100, interval: 2, lag: 0, worstRecentLag: 0, stalls: 0, worstLagSinceStart: 0)
            ])
        #expect(await fixture.clock.waitForSleeps(of: period, count: 1))

        await fixture.wake(after: 2.5)  // 0.5 s late: no stall, but the worst so far
        #expect(await fixture.clock.waitForSleeps(of: period, count: 2))
        await fixture.wake(after: 6)  // 4.0 s late: a stall, with its line
        #expect(await fixture.clock.waitForSleeps(of: period, count: 3))
        await fixture.wake(after: 2)  // on time: the figures so far stay

        await fixture.heartbeats.waitForCount(4)
        #expect(
            Array(fixture.heartbeats.values.dropFirst()) == [
                DaemonHeartbeat(
                    uptime: 102.5, interval: 2, lag: 0.5, worstRecentLag: 0.5, stalls: 0, worstLagSinceStart: 0.5),
                DaemonHeartbeat(
                    uptime: 108.5, interval: 2, lag: 4, worstRecentLag: 4, stalls: 1, worstLagSinceStart: 4),
                DaemonHeartbeat(
                    uptime: 110.5, interval: 2, lag: 0, worstRecentLag: 4, stalls: 1, worstLagSinceStart: 4),
            ])
        // Both outputs are fed from the same wake-ups: the stall also wrote its line.
        #expect(fixture.log.lines.count == 1)
        #expect(fixture.log.lines.values.first?.contains(" main loop was 4.0s late ") == true)
    }

    @Test("a lag over a minute old leaves the recent worst and stays the worst since start (#412)")
    func heartbeatRecentWorstForgetsOldLag() async throws {
        let fixture = try Fixture(stallLog: false, heartbeat: true)
        defer { fixture.monitor.stop() }
        fixture.monitor.start()
        #expect(await fixture.clock.waitForSleeps(of: period, count: 1))

        await fixture.wake(after: 10)  // 8.0 s late at uptime 110
        // 31 on-time wake-ups carry uptime to 172, past the minute the 8.0 s lag counts for.
        for sleeps in 2...32 {
            #expect(await fixture.clock.waitForSleeps(of: period, count: sleeps))
            await fixture.wake(after: 2)
        }
        #expect(await fixture.clock.waitForSleeps(of: period, count: 33))
        await fixture.wake(after: 2.5)  // 0.5 s late at uptime 174.5

        await fixture.heartbeats.waitForCount(34)
        #expect(
            fixture.heartbeats.last
                == DaemonHeartbeat(
                    uptime: 174.5, interval: 2, lag: 0.5, worstRecentLag: 0.5, stalls: 1, worstLagSinceStart: 8))
    }

    @Test("the heartbeat alone runs the watch, and a stall then writes no line and reads no context (#412)")
    func heartbeatAloneWritesNoLine() async throws {
        let fixture = try Fixture(stallLog: false, heartbeat: true)
        defer { fixture.monitor.stop() }

        fixture.monitor.start()
        #expect(fixture.monitor.isRunning)
        #expect(await fixture.clock.waitForSleeps(of: period, count: 1))
        await fixture.wake(after: 6)  // 4.0 s late: a stall
        // The next sleep is requested only after the wake-up was observed, so anything
        // that wake-up would write has been written by now.
        #expect(await fixture.clock.waitForSleeps(of: period, count: 2))

        #expect(fixture.heartbeats.last?.stalls == 1)
        #expect(fixture.log.lines.count == 0)
        #expect(fixture.contextReadCount == 0)
    }

    @Test("the stall log alone runs the watch and publishes no heartbeat (#412)")
    func stallLogAlonePublishesNoHeartbeat() async throws {
        let fixture = try Fixture(stallLog: true, heartbeat: false)
        defer { fixture.monitor.stop() }

        fixture.monitor.start()
        #expect(await fixture.clock.waitForSleeps(of: period, count: 1))
        await fixture.wake(after: 6)  // 4.0 s late: a stall

        await fixture.log.lines.waitForCount(1)
        #expect(fixture.heartbeats.count == 0)
    }

    @Test("stop cancels the pending sleep")
    func stopCancelsSleep() async throws {
        let fixture = try Fixture()
        fixture.monitor.start()
        #expect(await fixture.clock.waitForSleeps(of: period, count: 1))

        fixture.monitor.stop()

        #expect(!fixture.monitor.isRunning)
        #expect(await fixture.clock.waitForNoPendingSleeps(of: period))
        #expect(fixture.clock.cancelledCount(of: period) == 1)
    }

    @Test("a second start keeps one loop: stop leaves no sleep pending")
    func doubleStartKeepsOneLoop() async throws {
        let fixture = try Fixture()
        fixture.monitor.start()
        fixture.monitor.start()
        #expect(await fixture.clock.waitForSleeps(of: period, count: 1))

        fixture.monitor.stop()

        // A second loop would keep a sleep pending that this stop never cancels, and the
        // wait below would run into the time limit.
        #expect(await fixture.clock.waitForNoPendingSleeps(of: period))
        #expect(fixture.clock.sleepCount(of: period) == 1)
    }

    @Test("start after stop runs the watch again")
    func restartAfterStop() async throws {
        let fixture = try Fixture()
        fixture.monitor.start()
        #expect(await fixture.clock.waitForSleeps(of: period, count: 1))
        fixture.monitor.stop()
        #expect(await fixture.clock.waitForNoPendingSleeps(of: period))

        fixture.monitor.start()

        #expect(fixture.monitor.isRunning)
        #expect(await fixture.clock.waitForSleeps(of: period, count: 2))
        fixture.monitor.stop()
    }
}

/// A monitor built on a recording test clock, a hand-moved uptime, a spy log and a spy
/// heartbeat writer.
@MainActor
private struct Fixture {
    let clock = RecordingClock(TestClock())
    let log: SpyStallLog
    /// Every heartbeat the monitor handed the writer, enabled or not.
    let heartbeats = Collector<DaemonHeartbeat>()
    let uptime = OSAllocatedUnfairLock(initialState: 100.0)
    /// How many times the context a line carries (everything but uptime) was read.
    private let contextReads = OSAllocatedUnfairLock(initialState: 0)
    let monitor: MainLoopMonitor

    var contextReadCount: Int { contextReads.withLock { $0 } }

    init(stallLog: Bool = true, heartbeat: Bool = false) throws {
        let log = SpyStallLog(enabled: stallLog)
        let writer = SpyHeartbeatWriter(enabled: heartbeat, heartbeats: heartbeats)
        let date = try Date("2026-12-02T19:12:55Z", strategy: .iso8601)
        let read: @Sendable () -> Void = { [contextReads] in contextReads.withLock { $0 += 1 } }
        let probe = MainLoopProbe(
            uptime: { [uptime] in uptime.withLock { $0 } },
            loadAverages: {
                read()
                return [134.2, 129.8, 101.1]
            },
            coreCount: {
                read()
                return 10
            },
            mainThreadPriority: {
                read()
                return 31
            },
            processID: {
                read()
                return 1637
            })
        self.log = log
        self.monitor = withDependencies { [clock] in
            $0.continuousClock = clock
            $0.mainLoopStallLog = log
            $0.daemonHeartbeatWriter = writer
            $0.date = .constant(date)
        } operation: {
            MainLoopMonitor(probe: probe, timeZone: TimeZone(secondsFromGMT: 9 * 3600)!)
        }
    }

    /// Ends the pending sleep with `seconds` of uptime gone since it was requested. Call it
    /// only once that sleep is on record, so the uptime it read before sleeping is the old one.
    func wake(after seconds: Double) async {
        uptime.withLock { $0 += seconds }
        await clock.base.advance(by: clock.elapsing(.seconds(2)))
    }
}

private final class SpyStallLog: DeveloperLog {
    let isEnabled: Bool
    let lines = Collector<String>()

    init(enabled: Bool) { isEnabled = enabled }

    func record(_ text: String) { lines.append(text) }
}

/// Records every heartbeat it is handed, even while disabled, so a test sees a publish the
/// monitor should have held back.
private struct SpyHeartbeatWriter: DaemonHeartbeatWriter {
    let isEnabled: Bool
    let heartbeats: Collector<DaemonHeartbeat>

    init(enabled: Bool, heartbeats: Collector<DaemonHeartbeat>) {
        isEnabled = enabled
        self.heartbeats = heartbeats
    }

    func publish(_ heartbeat: DaemonHeartbeat) { heartbeats.append(heartbeat) }
}
