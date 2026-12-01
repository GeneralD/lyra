import TestSupport
import Testing

/// A clock whose `now` never moves and whose sleeps park until the task is cancelled —
/// enough to observe what `RecordingClock` records without a real or virtual timeline.
private struct ParkedClock: Clock {
    struct Instant: InstantProtocol {
        let offset: Duration

        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    var now: Instant { Instant(offset: .zero) }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        await suspendUntilCancelled()
        try Task.checkCancellation()
    }
}

/// A clock whose sleeps run out at once — enough to observe the `elapsed` outcome.
private struct InstantClock: Clock {
    typealias Instant = ParkedClock.Instant

    var now: Instant { Instant(offset: .zero) }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {}
}

/// A clock whose sleeps cancel the calling task and then return as if they had run out —
/// what `TestClock` does to a sleep when a cancel and an advance both land between its entry
/// check and its look at `now`.
private struct LateCancelClock: Clock {
    typealias Instant = ParkedClock.Instant

    var now: Instant { Instant(offset: .zero) }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        withUnsafeCurrentTask { $0?.cancel() }
    }
}

/// A clock that runs `onNow` each time `now` is read — the one point a test can reach
/// between `RecordingClock.sleep` being entered and its request going on record. Its
/// sleeps run out at once unless the caller is cancelled.
private struct HookedClock: Clock {
    typealias Instant = ParkedClock.Instant

    let onNow: @Sendable () -> Void

    var now: Instant {
        onNow()
        return Instant(offset: .zero)
    }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
    }
}

/// Pins the contract the TestClock suites rely on (#387): a wait resumes on the request
/// itself, counts are per length, the "after a trigger" wait ignores what was requested
/// before it, a caller cancelled before its request is on record is not recorded at all
/// (whether the cancel landed before the call or on its way in), a sleep that ends with its
/// caller cancelled is on record as cancelled even when the base clock did not throw, and a
/// wait whose sleep never comes ends with the test task's cancel instead of hanging.
@Suite(.timeLimit(.minutes(1)))
struct RecordingClockTests {
    /// How many times a race-shaped test runs. What two of them pin — that a wait does not
    /// return *early* — can only be seen when the sleeper after the one waited for has
    /// already recorded by the time the broken wait returns, which is a coin flip per run.
    /// A single run lets a wait that ignores its count slip through some of the time; every
    /// run is a fresh clock, so the chance that all of them slip through shrinks with each
    /// one. A correct wait passes every run, so the repetition costs nothing but time.
    ///
    /// A third pins that a wait is *woken* by an outcome recorded while it waits. That can
    /// only be seen when the wait has started before the outcome is on record — one that
    /// starts later finds it there and returns without being woken — and which comes first
    /// is also a coin flip.
    private static let attempts = 20

    @Test func recordsTheRequestedLengthAtEntry() async throws {
        let clock = RecordingClock(ParkedClock())
        let sleeper = Task { try await clock.sleep(for: .milliseconds(300)) }

        #expect(await clock.waitForSleeps(of: .milliseconds(300), count: 1))
        #expect(clock.sleeps == [.milliseconds(300)])

        sleeper.cancel()
        await #expect(throws: CancellationError.self) { try await sleeper.value }
    }

    @Test func countsEachLengthApart() async {
        for _ in 0..<Self.attempts {
            let clock = RecordingClock(ParkedClock())
            let sleepers = [
                Task { try await clock.sleep(for: .milliseconds(300)) },
                Task { try await clock.sleep(for: .seconds(5)) },
                Task { try await clock.sleep(for: .seconds(5)) },
            ]

            #expect(await clock.waitForSleeps(of: .seconds(5), count: 2))
            #expect(await clock.waitForSleeps(of: .milliseconds(300), count: 1))
            #expect(clock.sleepCount(of: .seconds(5)) == 2)
            #expect(clock.sleepCount(of: .milliseconds(300)) == 1)
            #expect(clock.sleepCount(of: .seconds(1)) == 0)

            for sleeper in sleepers { sleeper.cancel() }
        }
    }

    @Test func waitForSleepIgnoresWhatWasRequestedBeforeTheTrigger() async {
        for _ in 0..<Self.attempts {
            let clock = RecordingClock(ParkedClock())
            let earlier = Task { try await clock.sleep(for: .seconds(5)) }
            #expect(await clock.waitForSleeps(of: .seconds(5), count: 1))

            // The earlier sleep is already on record; only the one the trigger starts counts.
            let launched = Collector<Task<Void, Error>>()
            #expect(
                await clock.waitForSleep(of: .seconds(5)) {
                    launched.append(Task { try await clock.sleep(for: .seconds(5)) })
                })
            #expect(clock.sleepCount(of: .seconds(5)) == 2)

            earlier.cancel()
            for task in launched.values { task.cancel() }
        }
    }

    @Test func aCancelledCallerIsNotRecorded() async {
        let clock = RecordingClock(ParkedClock())
        let sleeper = Task { () -> Bool in
            // Park until the cancel lands, so the sleep below is requested with it in effect.
            await suspendUntilCancelled()
            return (try? await clock.sleep(for: .seconds(5))) == nil
        }
        sleeper.cancel()
        #expect(await sleeper.value)
        #expect(clock.sleeps.isEmpty)
    }

    @Test func aCallerCancelledOnItsWayInIsNotRecorded() async {
        // The cancel lands after `sleep` was entered and before its request is recorded:
        // the hook cancels the calling task from the `now` read in between. A check of
        // `Task.isCancelled` at the entry has already passed by then and would record the
        // request anyway — late, for a sleep the base clock then refuses.
        let clock = RecordingClock(HookedClock { withUnsafeCurrentTask { $0?.cancel() } })
        let sleeper = Task { () -> Bool in
            let deadline = ParkedClock.Instant(offset: .seconds(5))
            return (try? await clock.sleep(until: deadline, tolerance: nil)) == nil
        }
        #expect(await sleeper.value)
        #expect(clock.sleeps.isEmpty)
        #expect(clock.cancelledCount(of: .seconds(5)) == 0)
    }

    @Test func cancellationEndsAWaitWhoseSleepNeverComes() async {
        let clock = RecordingClock(ParkedClock())
        let waiter = Task { await clock.waitForSleeps(of: .seconds(5), count: 1) }
        waiter.cancel()
        #expect(await waiter.value == false)
        #expect(clock.sleeps.isEmpty)
    }

    @Test func elapsingGoesStrictlyPastTheLengthButOnlyJustSo() {
        let clock = RecordingClock(ParkedClock())
        // Past the deadline, so a sleep that reaches the base clock late finds it behind
        // `now`; just past, so the advance still reads as "the length" in the test.
        #expect(clock.elapsing(.milliseconds(300)) > .milliseconds(300))
        #expect(clock.elapsing(.milliseconds(300)) < .milliseconds(310))
        #expect(clock.elapsing(.seconds(5)) > .seconds(5))
    }

    @Test func recordsWhetherASleepRanOutOrWasCancelled() async throws {
        let instant = RecordingClock(InstantClock())
        try await instant.sleep(for: .seconds(5))
        #expect(instant.elapsedCount(of: .seconds(5)) == 1)
        #expect(instant.cancelledCount(of: .seconds(5)) == 0)
        #expect(instant.elapsedSleeps == [.seconds(5)])

        let parked = RecordingClock(ParkedClock())
        let sleeper = Task { try await parked.sleep(for: .seconds(5)) }
        #expect(await parked.waitForSleeps(of: .seconds(5), count: 1))
        sleeper.cancel()
        await #expect(throws: CancellationError.self) { try await sleeper.value }
        #expect(parked.cancelledCount(of: .seconds(5)) == 1)
        #expect(parked.elapsedCount(of: .seconds(5)) == 0)
        #expect(parked.elapsedSleeps.isEmpty)
    }

    @Test func aSleepThatReturnsToACancelledCallerIsRecordedAsCancelled() async {
        // The base clock does not throw, yet the caller resumes cancelled. A subject that
        // checks for cancellation after its sleep drops the timer there, so a record saying
        // the sleep ran out would fail a check that the timer was dropped — on a subject
        // that dropped it.
        let clock = RecordingClock(LateCancelClock())
        let sleeper = Task { () -> Bool in
            (try? await clock.sleep(for: .seconds(5))) != nil
        }

        // The base clock's normal return is passed through unchanged; only the recorded
        // outcome reflects the cancel.
        #expect(await sleeper.value)
        #expect(clock.cancelledCount(of: .seconds(5)) == 1)
        #expect(clock.elapsedCount(of: .seconds(5)) == 0)
        #expect(clock.elapsedSleeps.isEmpty)
    }

    @Test func aSleepThatTimeOvertookIsRecordedWithWhatWasLeftOfIt() async throws {
        // What `sleep(for: .seconds(5))` hands down when the clock moves ten seconds between
        // its `now` read and the call: a deadline five seconds behind `now`.
        let clock = RecordingClock(InstantClock())
        try await clock.sleep(until: clock.now.advanced(by: .seconds(-5)), tolerance: nil)

        // No count per length finds it under the length that was asked for…
        #expect(clock.sleepCount(of: .seconds(5)) == 0)
        #expect(clock.elapsedCount(of: .seconds(5)) == 0)
        // …but it is on record, and as run out: the reading an absence check goes by.
        #expect(clock.sleeps == [.seconds(-5)])
        #expect(clock.elapsedSleeps == [.seconds(-5)])
    }

    @Test func noPendingSleepsWaitsForEverySleepOfThatLengthToEnd() async {
        for _ in 0..<Self.attempts {
            let clock = RecordingClock(ParkedClock())
            let sleepers = [
                Task { try await clock.sleep(for: .seconds(5)) },
                Task { try await clock.sleep(for: .seconds(5)) },
            ]
            #expect(await clock.waitForSleeps(of: .seconds(5), count: 2))

            // Both sleeps are still pending, so a wait that starts before the cancels are
            // recorded has to be woken by them. The test cannot see which comes first: a
            // wait that starts late finds both outcomes already on record and returns
            // without being woken, and in that run a clock that never wakes its waits
            // passes too. Hence the repetition (see `attempts`).
            // The wait runs in a child task, not a `Task`: left unwoken, it is cancelled
            // with the test by the suite's time limit, and the test ends with that
            // failure. Nothing would cancel a `Task`, and the test would never end.
            async let released = clock.waitForNoPendingSleeps(of: .seconds(5))
            sleepers[0].cancel()
            sleepers[1].cancel()
            #expect(await released)
            #expect(clock.cancelledCount(of: .seconds(5)) == 2)

            // A length nothing ever asked for has nothing pending — which is also why this
            // wait says nothing about a sleep that has not been requested yet.
            #expect(await clock.waitForNoPendingSleeps(of: .milliseconds(300)))
        }
    }

    @Test func cancellationEndsAWaitForSleepsThatNeverEnd() async {
        let clock = RecordingClock(ParkedClock())
        let sleeper = Task { try await clock.sleep(for: .seconds(5)) }
        #expect(await clock.waitForSleeps(of: .seconds(5), count: 1))

        let waiter = Task { await clock.waitForNoPendingSleeps(of: .seconds(5)) }
        waiter.cancel()
        #expect(await waiter.value == false)

        sleeper.cancel()
    }

    @Test func forwardsTimeToTheBase() {
        let clock = RecordingClock(ParkedClock())
        #expect(clock.now == ParkedClock().now)
        #expect(clock.minimumResolution == .zero)
    }
}
