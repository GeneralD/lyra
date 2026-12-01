import Dependencies
import TestSupport
import Testing

// The interactor's two timers, as the clock sees them: the debounce in front of a track's
// resolution, and the grace a run of `nil` has to outlast before the display clears (#387).
//
// Both are restated from `TrackInteractorImpl`, where they are private — `resolveTrack`'s
// `.milliseconds(300)` literal and `clearGrace`. Change them there, change them here: a
// length that no longer matches is a sleep the tests never see arrive, so the suite ends at
// its `.timeLimit` instead of at an assertion.
let debounce: Duration = .milliseconds(300)
let grace: Duration = .seconds(5)

/// A `TestClock` the tests advance (`clock.base.advance(by:)`) and whose sleeps they can
/// wait for before doing so (`waitForSleep(of:after:)`).
typealias RecordedClock = RecordingClock<TestClock<Duration>>

/// Ends the source with `end` and suspends until the pipeline's completion lands in
/// `finished` — the wait that turns "no timer was armed" into a proof (#387).
///
/// `switchToLatest` finishes once its upstream has *and* the inner publisher it currently
/// holds has. A grace or a debounce is such an inner publisher, and it stays open until its
/// task has slept and sent its completion. So with the source ended, the completion arrives
/// only after every timer the subject armed has ended — whenever that timer's task got to
/// run, which is the one thing a test has no other way to order:
/// - a timer that reached the clock before time last moved past its deadline has run out by
///   now. It is on record as elapsed, and what it emitted was delivered ahead of the
///   completion;
/// - a timer that reaches the clock later sleeps from the advanced `now`. Nothing wakes it,
///   the completion never comes, and the test fails at this wait (through `.timeLimit`).
///
/// Correct code holds no open timer when this is called, so the completion follows at once.
/// The source is over afterwards: call it as the test's last step with the subject, and read
/// the absences after it returns — the collected updates, and `elapsedSleeps` for the timers
/// (under any length: a sleep requested while time moved is recorded with what was left of
/// it, not with the length that was asked for).
func expectFinished(
    _ finished: Collector<Void>, afterEnding end: () -> Void,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    end()
    await finished.waitForCount(1)
    try #require(
        finished.count == 1, "the pipeline finishes once no timer is left pending",
        sourceLocation: sourceLocation)
}
