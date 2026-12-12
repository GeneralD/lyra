import Dependencies
import Domain
import Foundation
import TestSupport
import Testing

@testable import Presenters

// MARK: - Test helper

/// Mutable date source for deterministic time advancement in tests.
private final class MutableClock: @unchecked Sendable {
    var now: Date
    init(_ initial: Date = Date(timeIntervalSinceReferenceDate: 0)) {
        now = initial
    }
    func advance(by seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
}

@Suite("RippleState", .timeLimit(.minutes(1)))
struct RippleStateTests {

    @MainActor
    @Test("update adds ripple when distance exceeds threshold")
    func updateAddsRipple() {
        let clock = MutableClock()
        withDependencies {
            $0.continuousClock = TestClock()
            $0.date = .init { clock.now }
        } operation: {
            let state = RippleState(config: RippleStyle(enabled: true))
            state.update(screenPoint: CGPoint(x: 0, y: 0))
            state.update(screenPoint: CGPoint(x: 100, y: 100))
            #expect(state.ripples.count >= 1)
        }
    }

    @MainActor
    @Test("update does not add ripple when distance is below threshold")
    func updateBelowThreshold() {
        let clock = MutableClock()
        withDependencies {
            $0.continuousClock = TestClock()
            $0.date = .init { clock.now }
        } operation: {
            let state = RippleState(config: RippleStyle(enabled: true))
            state.update(screenPoint: CGPoint(x: 0, y: 0))
            let countAfterFirst = state.ripples.count
            state.update(screenPoint: CGPoint(x: 5, y: 5))
            #expect(state.ripples.count == countAfterFirst)
        }
    }

    @MainActor
    @Test("update does nothing when disabled")
    func updateDisabled() {
        let clock = MutableClock()
        withDependencies {
            $0.continuousClock = TestClock()
            $0.date = .init { clock.now }
        } operation: {
            let state = RippleState(config: RippleStyle(enabled: false))
            state.update(screenPoint: CGPoint(x: 0, y: 0))
            state.update(screenPoint: CGPoint(x: 100, y: 100))
            #expect(state.ripples.isEmpty)
        }
    }

    @MainActor
    @Test("idle does nothing when disabled")
    func idleDisabled() {
        let clock = MutableClock()
        withDependencies {
            $0.continuousClock = TestClock()
            $0.date = .init { clock.now }
        } operation: {
            let state = RippleState(config: RippleStyle(enabled: false))
            state.idle()
            #expect(state.ripples.isEmpty)
        }
    }

    @MainActor
    @Test("idle does nothing when idle interval is 0")
    func idleZeroInterval() {
        let clock = MutableClock()
        withDependencies {
            $0.continuousClock = TestClock()
            $0.date = .init { clock.now }
        } operation: {
            let state = RippleState(config: RippleStyle(enabled: true, idle: 0))
            state.idle()
            #expect(state.ripples.isEmpty)
        }
    }

    @MainActor
    @Test("idle adds ripple when interval elapsed")
    func idleAddsRipple() {
        let clock = MutableClock()
        withDependencies {
            $0.continuousClock = TestClock()
            $0.date = .init { clock.now }
        } operation: {
            let state = RippleState(config: RippleStyle(enabled: true, idle: 0.01))
            // Below threshold — no ripple
            clock.advance(by: 0.005)
            state.idle()
            #expect(state.ripples.isEmpty)

            // Above threshold — fires
            clock.advance(by: 0.02)
            state.idle()
            #expect(state.ripples.count == 1)
            #expect(state.ripples.first?.idle == true)
        }
    }

    @MainActor
    @Test("pointer ripple is removed by its own clock-driven expiry at duration")
    func pointerRippleExpiresAtDuration() async {
        let clock = RecordingClock(TestClock())
        await withDependencies {
            $0.continuousClock = clock
            $0.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
        } operation: {
            let state = RippleState(config: RippleStyle(enabled: true, duration: 2.0))
            state.update(screenPoint: CGPoint(x: 0, y: 0))
            state.update(screenPoint: CGPoint(x: 100, y: 100))
            #expect(state.ripples.count == 1)

            // The spawn arms exactly one expiry sleep of the pointer window
            // (duration, not duration * 3). Advancing past it drains the array
            // without any further spawn or tick — the task drives itself (#421).
            #expect(await clock.waitForSleeps(of: .milliseconds(2000), count: 1))
            await clock.base.advance(by: clock.elapsing(.milliseconds(2000)))
            #expect(await clock.waitForNoPendingSleeps(of: .milliseconds(2000)))
            // The ended sleep is on record before the expiry task hops back to the
            // main actor to remove the ripple — wait on the removal itself, not on
            // the timer outcome (#421 review).
            await settle { state.ripples.isEmpty }
            #expect(state.ripples.isEmpty)
        }
    }

    @MainActor
    @Test("idle ripple is removed by its own clock-driven expiry at duration times three")
    func idleRippleExpiresAtTripleDuration() async {
        let clock = RecordingClock(TestClock())
        let dates = MutableClock()
        await withDependencies {
            $0.continuousClock = clock
            $0.date = .init { dates.now }
        } operation: {
            let state = RippleState(config: RippleStyle(enabled: true, duration: 2.0, idle: 0.01))
            // First idle() only anchors the interval; the spawn lands on the
            // next tick once `idle` seconds have passed on the date source.
            state.idle()
            dates.advance(by: 0.02)
            state.idle()
            #expect(state.ripples.contains { $0.idle })

            // The idle ripple's sleep must run for the tripled window — the
            // same value the ring's animation duration is derived from, so the
            // ring never vanishes mid-expansion.
            #expect(await clock.waitForSleeps(of: .milliseconds(6000), count: 1))
            await clock.base.advance(by: clock.elapsing(.milliseconds(6000)))
            #expect(await clock.waitForNoPendingSleeps(of: .milliseconds(6000)))
            await settle { state.ripples.isEmpty }
            #expect(state.ripples.isEmpty)
        }
    }

    @Test(
        "expiryDelay normalizes windows that cannot become a sleep",
        arguments: [
            (2.0, Duration.milliseconds(2000)),
            (1e20, Duration.seconds(86_400)),
            (.infinity, Duration.seconds(86_400)),
            (.nan, Duration.zero),
            (0, Duration.zero),
            (-1, Duration.zero),
        ] as [(TimeInterval, Duration)])
    func expiryDelayNormalizes(window: TimeInterval, expected: Duration) {
        #expect(RippleState.expiryDelay(for: window) == expected)
    }

    @MainActor
    @Test("a duration far beyond the expiry cap neither traps nor sleeps longer than a day")
    func oversizedDurationCapsExpiry() async {
        let clock = RecordingClock(TestClock())
        await withDependencies {
            $0.continuousClock = clock
            $0.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
        } operation: {
            let state = RippleState(config: RippleStyle(enabled: true, duration: 1e20))
            state.update(screenPoint: CGPoint(x: 0, y: 0))
            state.update(screenPoint: CGPoint(x: 100, y: 100))
            #expect(state.ripples.count == 1)

            // The spawned expiry slept on the capped window, not on the raw
            // duration — the Int conversion that used to trap on this value.
            #expect(await clock.waitForSleeps(of: .seconds(86_400), count: 1))
        }
    }

    @MainActor
    @Test("visibleWindow caps only windows beyond the expiry cap")
    func visibleWindowCap() throws {
        let clock = MutableClock()
        try withDependencies {
            $0.continuousClock = TestClock()
            $0.date = .init { clock.now }
        } operation: {
            let state = RippleState(config: RippleStyle(enabled: true, duration: 43_200, idle: 0.01))
            state.update(screenPoint: CGPoint(x: 0, y: 0))
            state.update(screenPoint: CGPoint(x: 100, y: 100))
            let pointer = try #require(state.ripples.last)
            #expect(!pointer.idle)
            // Under the cap: the window reaches the animation unchanged.
            #expect(state.visibleWindow(for: pointer) == 43_200)

            // duration * 3 = 129_600 exceeds the cap, so the idle ring would
            // vanish mid-expansion if only the expiry were capped (#421 review).
            state.idle()
            clock.advance(by: 0.02)
            state.idle()
            let idle = try #require(state.ripples.last)
            #expect(idle.idle)
            #expect(state.visibleWindow(for: idle) == 86_400)
        }
    }

    @MainActor
    @Test("visibleWindow triples duration for idle ripples only")
    func visibleWindowPerKind() {
        withDependencies {
            $0.continuousClock = TestClock()
            $0.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
        } operation: {
            let state = RippleState(config: RippleStyle(enabled: true, duration: 2.0))
            let pointer = RippleState.Ripple(
                position: .zero, startTime: Date(timeIntervalSinceReferenceDate: 0), idle: false)
            let idle = RippleState.Ripple(
                position: .zero, startTime: Date(timeIntervalSinceReferenceDate: 0), idle: true)
            #expect(state.visibleWindow(for: pointer) == 2.0)
            #expect(state.visibleWindow(for: idle) == 6.0)
        }
    }

    @Suite("Ripple")
    struct Ripple {
        @Test("memberwise init stores fields and picks a hueShift inside the jitter range")
        func memberwiseDefaults() {
            let ripple = RippleState.Ripple(
                position: CGPoint(x: 10, y: 20),
                startTime: Date(timeIntervalSinceReferenceDate: 0),
                idle: true)

            #expect(ripple.position == CGPoint(x: 10, y: 20))
            #expect(ripple.startTime == Date(timeIntervalSinceReferenceDate: 0))
            #expect(ripple.idle)
            #expect((-0.15...0.15).contains(ripple.hueShift))
        }
    }
}
