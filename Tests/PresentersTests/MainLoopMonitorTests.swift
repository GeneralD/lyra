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

    @Test("an on-time wake-up writes nothing; the stall after it is the first line")
    func onTimeWritesNothing() async throws {
        let fixture = try Fixture()
        fixture.monitor.start()
        #expect(await fixture.clock.waitForSleeps(of: period, count: 1))

        await fixture.wake(after: 2)
        // The next sleep is requested only after the first wake-up was observed.
        #expect(await fixture.clock.waitForSleeps(of: period, count: 2))
        await fixture.wake(after: 5)

        await fixture.log.lines.waitForCount(1)
        #expect(fixture.log.lines.count == 1)
        #expect(fixture.log.lines.values.first?.contains(" main loop was 3.0s late ") == true)
    }

    @Test("with the stall log disabled, start runs nothing")
    func disabledLogStartsNothing() throws {
        let fixture = try Fixture(enabled: false)

        fixture.monitor.start()

        #expect(!fixture.monitor.isRunning)
        #expect(fixture.clock.sleepCount(of: period) == 0)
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

/// A monitor built on a recording test clock, a hand-moved uptime and a spy log.
@MainActor
private struct Fixture {
    let clock = RecordingClock(TestClock())
    let log: SpyStallLog
    let uptime = OSAllocatedUnfairLock(initialState: 100.0)
    let monitor: MainLoopMonitor

    init(enabled: Bool = true) throws {
        let log = SpyStallLog(enabled: enabled)
        let date = try Date("2026-12-02T19:12:55Z", strategy: .iso8601)
        let probe = MainLoopProbe(
            uptime: { [uptime] in uptime.withLock { $0 } },
            loadAverages: { [134.2, 129.8, 101.1] },
            coreCount: { 10 },
            mainThreadPriority: { 31 },
            processID: { 1637 })
        self.log = log
        self.monitor = withDependencies { [clock] in
            $0.continuousClock = clock
            $0.mainLoopStallLog = log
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
