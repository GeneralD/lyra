@preconcurrency import Combine
import Dependencies
import Domain
import Foundation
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

/// Replays a `CurrentValueSubject` (initial `nil` included) the way the live use case's
/// `AsyncStream` does, and records every time the interactor's consumer loop asks for its
/// next value.
///
/// The loop calls `next()` for value *k + 1* only after the body for value *k* — a plain
/// synchronous `send` through the Combine pipeline — has returned. So once `pulls` holds
/// *k + 1* entries, value *k* has been fully taken in: its effect on the pipeline (a
/// `switchToLatest` cancelling the armed grace, the scan swallowing a repeated `nil`, a
/// timer's publisher subscribed to *and asked for its output*) has happened, and nothing
/// was sent through the pipeline to learn that. That is the sentinel a "nothing more
/// happens" check needs: any update the test sent just to prove the ingestion would itself
/// cancel the very timer the check is about.
///
/// The number of values to wait for is what the stub *handed the loop* (`yielded`), not
/// what the test sent: a value sent before the loop subscribes replaces the replayed one
/// instead of adding to it, so a count of `send` calls would run ahead of the loop and
/// the wait would never end.
///
/// The loop's subscription and `send` take one lock (`order`). The loop subscribes from a
/// task of its own, so a test's first `send` can run while the `CurrentValueSubject` is
/// replaying its current value to that subscription — and the subject then delivers the
/// two in either order, or the new value twice. A `nil` handed over *after* the first
/// track opens a run of `nil` nobody sent: it arms a grace the test did not ask for, and
/// the `nil` the test sends later is a repeat that arms none, so the wait for that grace
/// ends at the suite's `.timeLimit` (#387). The replay happens inside `sink`, so under the
/// lock a value sent meanwhile either replaces the replayed one or follows it.
final class PullRecordingPlaybackUseCase: PlaybackUseCase, @unchecked Sendable {
    private let subject = CurrentValueSubject<NowPlaying?, Never>(nil)
    private let order = NSLock()
    private let yielded = Collector<Void>()
    private let pulls = Collector<Void>()

    func send(_ value: NowPlaying?) {
        order.withLock { subject.send(value) }
    }

    /// Ends the stream: the interactor's loop returns and its pipelines finish, once no timer
    /// they hold is left pending (`expectFinished`).
    func finish() {
        order.withLock { subject.send(completion: .finished) }
    }

    /// Suspends until the interactor has taken in every value handed to it so far, and
    /// returns whether it has — `false` only when the wait was cancelled first. Call it once
    /// the loop is known to be running (a sleep it armed has reached the clock).
    func waitUntilIngested() async -> Bool {
        let target = yielded.count + 1
        await pulls.waitForCount(target)
        return pulls.count >= target
    }

    func fetchNowPlaying() async -> NowPlaying? { nil }

    func observeNowPlaying() -> AsyncStream<NowPlaying?> {
        let (upstream, continuation) = AsyncStream<NowPlaying?>.makeStream()
        let cancellable = order.withLock {
            subject.sink(
                receiveCompletion: { _ in continuation.finish() },
                receiveValue: { [yielded] in
                    yielded.append(())
                    continuation.yield($0)
                }
            )
        }
        continuation.onTermination = { _ in cancellable.cancel() }
        let source = Source(upstream.makeAsyncIterator())
        return AsyncStream(unfolding: { [pulls] in
            pulls.append(())
            return await source.next()
        })
    }

    func elapsedTime(for np: NowPlaying) -> TimeInterval? { np.rawElapsed }

    /// Holds the buffered stream's iterator so the unfolding stream can pull from it; the
    /// interactor's loop is its only consumer.
    private final class Source: @unchecked Sendable {
        private var iterator: AsyncStream<NowPlaying?>.Iterator

        init(_ iterator: AsyncStream<NowPlaying?>.Iterator) { self.iterator = iterator }

        func next() async -> NowPlaying?? { await iterator.next() }
    }
}

/// Sends `value` and suspends until the timer it arms — a sleep of `length` — is on the
/// clock *and* the interactor has taken the value in. Time moves only after both (#387):
///
/// - The sleep is on record, so the advance moves time over a timer the clock knows about.
///   Advancing first would move `now` past a deadline the sleep has not been asked for yet,
///   and no later advance short of the full length would wake it.
/// - The value has been taken in, so the pipeline has asked the timer's publisher for its
///   output. The interactor starts the timer's task the moment that publisher is subscribed
///   to — one step before the request for output reaches the `PassthroughSubject` the task
///   sends on, and a subject drops what nobody has asked for yet. A real timer's length
///   covers that step many times over; on a test clock nothing does. The loop feeding the
///   pipeline can be held up between the two while the test, woken by the sleep, moves
///   time: the task then runs out and sends into a subject with no request, what it sent is
///   lost, and the wait for it ends at the suite's `.timeLimit`.
///
/// Every earlier sleep of `length` must already be on record (`waitForSleep(of:after:)`).
func send(
    _ value: NowPlaying?, arming length: Duration,
    via playback: PullRecordingPlaybackUseCase, on clock: RecordedClock,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try #require(
        await clock.waitForSleep(of: length) { playback.send(value) },
        "the timer the value arms reaches the clock", sourceLocation: sourceLocation)
    try #require(
        await playback.waitUntilIngested(),
        "the interactor finishes taking the value in", sourceLocation: sourceLocation)
}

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
