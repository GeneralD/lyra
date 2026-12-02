@preconcurrency import Combine
import Domain
import Foundation
import TestSupport

/// Replays a `CurrentValueSubject` (its current value included) the way the live use case's
/// `AsyncStream` does, and records every time the interactor's consumer loop asks for its
/// next value. Every `TrackInteractorTests` suite feeds the interactor through it (#392).
///
/// The loop calls `next()` for value *k + 1* only after the body for value *k* — a plain
/// synchronous `send` through the Combine pipeline — has returned. So once `pulls` holds
/// *k + 1* entries, value *k* has been fully taken in: its effect on the pipeline (a
/// `switchToLatest` cancelling the armed grace, the scan swallowing a repeated `nil`, a
/// timer's publisher subscribed to) has happened, and nothing was sent through the pipeline
/// to learn that. That is the sentinel a "nothing more happens" check needs: any update the
/// test sent just to prove the ingestion would itself cancel the very timer the check is
/// about.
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
    private let subject: CurrentValueSubject<NowPlaying?, Never>
    private let order = NSLock()
    private let yielded = Collector<Void>()
    private let pulls = Collector<Void>()

    /// - Parameter current: what the source is already reporting when the interactor
    ///   subscribes. The default `nil` is the live use case's start — nothing playing yet —
    ///   and, being the first `nil` of a run, it arms the clear's grace. An `ImmediateClock`
    ///   runs that grace out at once, so a suite on one that is not about the start passes
    ///   its first track here instead: sent after subscribing, the track races that clear,
    ///   and the clear can land first (#392).
    init(current: NowPlaying? = nil) {
        subject = CurrentValueSubject(current)
    }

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
