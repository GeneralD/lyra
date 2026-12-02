import Foundation
import os

/// Wraps any `Clock` and records every `sleep` it is asked to perform, so a test can wait
/// for the subject to have *registered* its sleep before it moves the clock (#387).
///
/// A `TestClock` only knows about a sleep once the subject's `clock.sleep` call runs, and
/// that call sits behind a hop the test cannot see — a Combine subscription that spawns an
/// unstructured `Task`. `TestClock.advance` yields a fixed number of times and then moves
/// `now` past whatever it has seen; a sleep that registers after that is measured from the
/// *new* `now`, so no later `advance` short of its full length wakes it, and the test waits
/// until its `.timeLimit`. Reading the subject's output cannot close that window, because
/// the output is exactly what the unregistered sleep still owes. Waiting on the recording
/// does: the test suspends until the sleep it is about to advance over has been requested,
/// and only then advances the base clock (`clock.base.advance(by:)`).
///
/// What is recorded is the sleep's *length* — `base.now.duration(to: deadline)` read as the
/// call enters, so for a `TestClock` the exact `Duration` the subject asked for. A test
/// counts sleeps per length (`.milliseconds(300)` debounces apart from `.seconds(5)`
/// graces), and waits for "one more than before the trigger" through
/// `waitForSleep(of:after:)`: a cumulative count would be shifted by sleeps the subject
/// starts on its own (a `CurrentValueSubject`'s replayed initial value arms one that a
/// later event cancels), by an amount that changes from run to run.
///
/// Recording happens at the *entry* of `sleep`, before the base clock suspends, so a few
/// instructions separate "recorded" from "the base clock knows". The wait's hop back to the
/// test fits in that gap only when the sleeping thread is preempted right there, which is
/// rare but real: with `TASK_MEGA_YIELD_COUNT=0` (no yield before `advance` looks) and the
/// machine saturated, the advance ran first in 2 of 10 runs (#387). What happens then is
/// decided by the deadline the sleep carries: a `TestClock` suspends a sleep whose
/// deadline *equals* `now` until the next advance (`advance(by: .zero)` would do), but
/// returns at once for one strictly behind `now`. A test that is waiting for that sleep's
/// result cannot issue the next advance, so the sleep is as good as stuck. So advance by
/// `elapsing(_:)` — a step past the length — and a sleep that lands late is finished by its
/// own arrival instead of waiting for an advance that never comes. The length stays pinned
/// by the recording (`waitForSleep(of:after:)` matches it exactly), so the step loosens
/// nothing the test asserts.
///
/// How each sleep *ended* is on record too — it ran out (`elapsedCount(of:)`) or was
/// cancelled (`cancelledCount(of:)`) — because "nothing woke the timer" is an absence a
/// test can only read off by racing the emission the timer would have caused. The outcome
/// is an event instead: after the clock has moved, `waitForNoPendingSleeps(of:)` returns
/// once every sleep of a length has ended, and a timer the subject dropped shows up as
/// cancelled where a kept one shows up as elapsed (what that takes for granted about the
/// subject is spelled out below). The outcome is recorded inside `sleep`, before the
/// subject resumes, so it is already there by the time anything the subject does next could
/// be observed.
///
/// A sleep counts as cancelled when its caller is cancelled by the time it ends, whether or
/// not the base clock threw. `TestClock` checks for cancellation on entry; after that, if
/// `now` is already past the deadline, it returns at once without checking again. A cancel
/// and an advance that both land in between therefore end the sleep as if it had run out —
/// to a caller that resumes cancelled all the same. (`TestClock` throws for a cancelled
/// sleep that did suspend; the record reads the early return the same way.)
///
/// "Cancelled" is a fact about the caller. It means "the subject dropped the timer" for a
/// subject that drops a timer whose sleep ended with its task cancelled: one that lets the
/// sleep's error propagate, or one that checks `Task.isCancelled` after a `try?`, as both
/// of `TrackInteractorImpl`'s timers do. A subject that carries on after a `try?` without
/// looking runs its timer's work even for a sleep on record as cancelled; for such a
/// subject, assert on what the timer does instead of on this record. And a cancel that
/// lands after the outcome was written leaves the sleep on record as elapsed.
///
/// Reading an *absence* off the recording reaches only the sleeps that are on record. A
/// sleep the subject has spawned but that has not called `sleep` yet is on nobody's books,
/// so with none recorded `waitForNoPendingSleeps(of:)` returns at once and
/// `elapsedCount(of:)` is trivially `0`. A check built on them is therefore a proof only
/// once every sleep the subject started is on record. Where the check is about a sleep that
/// is meant to exist, the test waits for it first (`waitForSleep(of:after:)`). Where it
/// claims that none exists there is nothing to wait for, and the test needs a signal from
/// the subject that only arrives when no sleep is outstanding — for a Combine pipeline, the
/// completion that `switchToLatest` withholds while its inner publisher still owes a timer
/// (`expectFinished` in `TrackInteractorTests`).
///
/// That second kind of check moves the clock *without* having waited for a sleep, so a
/// sleep the subject should not have started can be requested while time moves. Its
/// deadline was computed by `sleep(for:)` from the `now` before the advance, and the
/// recording reads `now` after it: the length on record is what was left of the sleep, not
/// what was asked for — negative once the advance covered it, in which case the base clock
/// lets it through at once. No count per length finds such a sleep, so "no timer ran out"
/// is read off `elapsedSleeps`, which lists every sleep that ran out under whatever length
/// it was recorded with. (A wait for a sleep is not exposed to this: the test is suspended
/// in it, so nothing moves the clock while the sleep registers. The exception is a subject
/// that re-arms as soon as a sleep runs out, such as `BenchmarkHandlerImpl`'s live updater:
/// its next sleep can register while the advance that woke it is still finishing, and an
/// advance that moves `now` between the subject's read of `now` and the record's leaves a
/// length short by that move, which a wait for the exact length never counts. The window is
/// a few instructions wide, and `liveEveryQuarterSecond` passed 300 repetitions across both
/// yield counts (#400), but a hang at the wait for such a sleep starts here.)
///
/// A request from a task that was cancelled first is not recorded: the base clock throws
/// `CancellationError` for it without suspending, so it is never a sleep a test could
/// advance. Which came first is settled under one lock, because a `Task.isCancelled` check
/// at the entry leaves a gap. A task that passed the check and was preempted before it
/// recorded could be cancelled in between and add its request later, after the test had
/// moved on — where a wait for the *next* sleep of that length (`waitForSleep(of:after:)`)
/// would take the stale request for the one it is waiting for, and let the clock move
/// before the real one registered. The cancellation handler runs inside the `cancel()` call
/// itself, so once the code that dropped a sleep has returned from it, that sleep is either
/// on record already or never will be.
///
/// Only the record is written under that lock; the waits are woken once it is released.
/// Waking a wait resumes a continuation, and a cancellation handler can run while the
/// runtime holds a task's internal lock that the resume needs too. Were the waiting task
/// the one being cancelled, with the sleeper as its child, each side would hold what the
/// other waits for — a hang no `.timeLimit` ends, because a lock wait ignores cancellation.
/// So the record is kept apart from the signal that wakes the waits
/// (`withTaskCancellationHandler` documents the rule: no continuation is resumed under a
/// lock a cancellation handler takes).
///
/// Built on the standard library's `Clock` alone, so `TestSupport` takes no dependency on
/// swift-clocks: the suites that use it pass a `TestClock<Duration>` as the base.
public struct RecordingClock<Base: Clock> where Base.Duration == Swift.Duration {
    /// The clock that actually keeps time — a test advances this one.
    public let base: Base

    /// Every step of every sleep, in the order it was taken. Writing it wakes nobody, which is
    /// what lets `sleep` write it under the lock its cancellation handler takes.
    private let entries = OSAllocatedUnfairLock(initialState: [Entry]())

    /// Wakes the waits: appended to after each write to `entries`, once that lock is released.
    private let written = Collector<Void>()

    public init(_ base: Base) {
        self.base = base
    }

    /// Everything recorded so far.
    private var log: [Entry] { entries.withLock { $0 } }

    /// The length of every sleep requested so far, in arrival order.
    public var sleeps: [Swift.Duration] {
        log.filter { $0.phase == .requested }.map(\.length)
    }

    /// The length of every sleep that ran out so far, in the order they did — under
    /// whatever length each was recorded with, so a sleep that time overtook on its way in
    /// (see the type documentation) is listed too. Compare it before and after to read
    /// "no timer ran out since" without naming a length.
    public var elapsedSleeps: [Swift.Duration] {
        log.filter { $0.phase == .elapsed }.map(\.length)
    }

    /// How many sleeps of exactly `duration` have been requested so far.
    public func sleepCount(of duration: Swift.Duration) -> Int {
        count(.requested, of: duration)
    }

    /// How many sleeps of exactly `duration` ran out — the base clock let them through to a
    /// caller that was not cancelled.
    public func elapsedCount(of duration: Swift.Duration) -> Int {
        count(.elapsed, of: duration)
    }

    /// How many sleeps of exactly `duration` ended with their caller cancelled: the base
    /// clock threw, or it returned to a caller that had been cancelled meanwhile. Whether
    /// that means the subject dropped the timer is up to the subject (see the type
    /// documentation).
    public func cancelledCount(of duration: Swift.Duration) -> Int {
        count(.cancelled, of: duration)
    }

    /// Suspends until at least `count` sleeps of `duration` have been requested in total,
    /// and returns whether they have — `false` only when the wait was cancelled first.
    /// No deadline: the suite's `.timeLimit` reports a sleep that never comes.
    public func waitForSleeps(of duration: Swift.Duration, count: Int) async -> Bool {
        await settle { entryCount(.requested, of: duration, in: $0) >= count }
        return sleepCount(of: duration) >= count
    }

    /// Suspends until every sleep of `duration` on record has ended, by running out or by
    /// being cancelled, and returns whether they have — `false` only when the wait was
    /// cancelled first. This is what turns "the pending clear is gone" from an absence into
    /// an event: a timer the subject dropped ends in a cancellation and one it kept ends
    /// when the clock is advanced past it, and either way the outcome is on record before
    /// the test reads it (`elapsedCount(of:)`), with no emission left to race.
    ///
    /// Only sleeps already on record count: with none recorded it returns `true` at once, so
    /// it proves nothing about a sleep that has not yet been requested.
    public func waitForNoPendingSleeps(of duration: Swift.Duration) async -> Bool {
        let ended: @Sendable ([Entry]) -> Bool = { entries in
            entryCount(.requested, of: duration, in: entries)
                == entryCount(.elapsed, of: duration, in: entries)
                + entryCount(.cancelled, of: duration, in: entries)
        }
        await settle(until: ended)
        return ended(log)
    }

    private func count(_ phase: Entry.Phase, of duration: Swift.Duration) -> Int {
        entryCount(phase, of: duration, in: log)
    }

    /// Suspends until the record satisfies `condition` — at once if it already does, and on
    /// task cancellation without it. The record is read anew after every write, so a write
    /// that reaches `entries` before its wake-up is seen by whichever wake-up comes next.
    private func settle(until condition: @escaping @Sendable ([Entry]) -> Bool) async {
        await written.settle { [entries] _ in condition(entries.withLock { $0 }) }
    }

    /// Writes `entry` and wakes the waits. Not for use under a lock that a cancellation
    /// handler takes: the wake-up resumes continuations (see the type documentation).
    private func record(_ entry: Entry) {
        entries.withLock { $0.append(entry) }
        written.append(())
    }

    /// The distance to advance the base clock so a sleep of `duration` runs out even if it
    /// reaches the base clock after the advance — one millisecond past its deadline, since
    /// landing exactly on the deadline leaves a late sleep suspended until the next advance,
    /// which a test waiting on that sleep never issues (see the type documentation). Use it
    /// for the advance that is meant to wake that sleep; an advance that is meant to leave it
    /// pending stays short of `duration` on purpose.
    public func elapsing(_ duration: Swift.Duration) -> Swift.Duration {
        duration + .milliseconds(1)
    }

    /// Runs `trigger` and suspends until one more sleep of `duration` has been requested than
    /// there were when it started. Every earlier sleep of that length must already have
    /// reached the record: one still on its way in can be recorded after the trigger and
    /// satisfy the wait instead. Returns `false` only when the wait was cancelled first.
    public func waitForSleep(of duration: Swift.Duration, after trigger: () -> Void) async -> Bool {
        let before = sleepCount(of: duration)
        trigger()
        return await waitForSleeps(of: duration, count: before + 1)
    }
}

extension RecordingClock: Clock {
    public var now: Base.Instant { base.now }

    public var minimumResolution: Swift.Duration { base.minimumResolution }

    public func sleep(until deadline: Base.Instant, tolerance: Swift.Duration?) async throws {
        // Whether the caller's task was cancelled before its request went on record. The
        // handler sets it from inside the `cancel()` call and the request is written under
        // the same lock, so the two cannot interleave (see the type documentation).
        let cancelledFirst = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            let length = base.now.duration(to: deadline)
            let recorded = cancelledFirst.withLock { [entries] cancelled in
                guard !cancelled else { return false }
                entries.withLock { $0.append(Entry(phase: .requested, length: length)) }
                return true
            }
            guard recorded else {
                // Not recorded: the base clock throws for it without suspending.
                return try await base.sleep(until: deadline, tolerance: tolerance)
            }
            // The lock is released: waking a wait resumes a continuation, which must not
            // happen under a lock the cancellation handler takes.
            written.append(())
            do {
                try await base.sleep(until: deadline, tolerance: tolerance)
                // A base clock may return without throwing to a caller that was cancelled
                // meanwhile. The caller resumes cancelled either way, so that is how the
                // sleep ended (see the type documentation).
                record(Entry(phase: Task.isCancelled ? .cancelled : .elapsed, length: length))
            } catch {
                record(Entry(phase: .cancelled, length: length))
                throw error
            }
        } onCancel: {
            cancelledFirst.withLock { $0 = true }
        }
    }
}

/// One step in a sleep's life, with the length the sleep was asked for.
private struct Entry: Sendable {
    enum Phase: Sendable { case requested, elapsed, cancelled }

    let phase: Phase
    let length: Swift.Duration
}

/// How many entries of `phase` were recorded for a sleep of exactly `duration`.
private func entryCount(_ phase: Entry.Phase, of duration: Swift.Duration, in entries: [Entry]) -> Int {
    entries.filter { $0.phase == phase && $0.length == duration }.count
}
