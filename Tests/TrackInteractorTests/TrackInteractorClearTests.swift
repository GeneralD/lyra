@preconcurrency import Combine
import Dependencies
import Domain
import Foundation
import TestSupport
import Testing

@testable import TrackInteractor

// MARK: - Stubs

/// Replays a `CurrentValueSubject` (initial `nil` included) the way the live use case's
/// `AsyncStream` does, and records every time the interactor's consumer loop asks for its
/// next value.
///
/// The loop calls `next()` for value *k + 1* only after the body for value *k* — a plain
/// synchronous `send` through the Combine pipeline — has returned. So once `pulls` holds
/// *k + 1* entries, value *k* has been fully taken in: its effect on the pipeline (a
/// `switchToLatest` cancelling the armed grace, the scan swallowing a repeated `nil`) has
/// happened, and nothing was sent through the pipeline to learn that. That is the
/// sentinel a "nothing more happens" check needs: any update the test sent just to prove
/// the ingestion would itself cancel the very timer the check is about.
///
/// The number of values to wait for is what the stub *handed the loop* (`yielded`), not
/// what the test sent: a value sent before the loop subscribes replaces the replayed one
/// instead of adding to it, so a count of `send` calls would run ahead of the loop and
/// the wait would never end.
private final class StubPlaybackUseCase: PlaybackUseCase, @unchecked Sendable {
    private let subject = CurrentValueSubject<NowPlaying?, Never>(nil)
    private let yielded = Collector<Void>()
    private let pulls = Collector<Void>()

    func send(_ value: NowPlaying?) {
        subject.send(value)
    }

    /// Ends the stream: the interactor's loop returns and its pipelines finish, once no timer
    /// they hold is left pending (`expectFinished`).
    func finish() {
        subject.send(completion: .finished)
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
        let cancellable = subject.sink(
            receiveCompletion: { _ in continuation.finish() },
            receiveValue: { [yielded] in
                yielded.append(())
                continuation.yield($0)
            }
        )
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

private struct InstantMetadataUseCase: MetadataUseCase, Sendable {
    func resolve(track: Track) async -> Track? { nil }
    func resolveCandidates(track: Track) async -> [Track] { [] }
    func isAIMetadataCached(track: Track) async -> Bool { true }
}

private struct StubLyricsUseCase: LyricsUseCase, Sendable {
    func fetchLyrics(track: Track) async -> LyricsResult {
        LyricsResult(trackName: track.title, artistName: track.artist, syncedLyrics: "[\(track.title)]")
    }

    func fetchLyrics(candidates: [Track]) async -> LyricsResult {
        guard let first = candidates.first else { return LyricsResult() }
        return await fetchLyrics(track: first)
    }

    func parseLyricsContent(from result: LyricsResult?) -> LyricsContent? {
        guard let synced = result?.syncedLyrics, !synced.isEmpty else { return nil }
        return .timed([LyricLine(time: 0, text: synced)])
    }
}

private struct StubConfigUseCase: ConfigUseCase, Sendable {
    var appStyle: AppStyle { .init() }
    func reload() -> ConfigReloadOutcome { .updated(appStyle) }
    func template(format: ConfigFormat) -> String? { nil }
    func writeTemplate(format: ConfigFormat, force: Bool) throws -> String { "" }
    var existingConfigPath: String? { nil }
}

// MARK: - Helpers

private func makeInteractor(
    playback: StubPlaybackUseCase,
    clock: RecordedClock
) -> TrackInteractorImpl {
    withDependencies {
        $0.continuousClock = clock
        $0.playbackUseCase = playback
        $0.metadataUseCase = InstantMetadataUseCase()
        $0.lyricsUseCase = StubLyricsUseCase()
        $0.configUseCase = StubConfigUseCase()
    } operation: {
        TrackInteractorImpl()
    }
}

private func nowPlaying(
    title: String?,
    artist: String?,
    artworkData: Data? = nil,
    playbackRate: Double = 1
) -> NowPlaying {
    NowPlaying(
        title: title, artist: artist, artworkData: artworkData,
        duration: nil, rawElapsed: nil, playbackRate: playbackRate, timestamp: nil)
}

/// Sends `track`, waits for the debounce it starts to reach the clock, then advances over it.
/// Advancing before the sleep is requested would move `now` past a deadline the sleep has
/// not been asked for yet, and no later advance short of the full 300 ms would wake it; the
/// step goes a hair past the deadline (`elapsing`) so a sleep the base clock registers a
/// moment after its request is still run out.
private func resolve(
    _ track: NowPlaying, via playback: StubPlaybackUseCase, on clock: RecordedClock
) async throws {
    try #require(await clock.waitForSleep(of: debounce) { playback.send(track) })
    await clock.base.advance(by: clock.elapsing(debounce))
}

/// Proves, after time has moved, that no grace on record was left to wake: every one has
/// ended, and none by running out — each one the subject dropped ended in a cancellation.
/// That outcome is on record before the test reads it, so unlike "no `.idle` arrived" it
/// does not depend on a woken timer's emission having landed yet.
///
/// It reaches only graces that are on record: a grace whose task has not called `sleep` yet
/// is invisible (with none recorded the wait returns at once and `elapsedCount` is `0`). So
/// it is for a test that waited for the grace first (`transientNilKeepsDisplay`,
/// `suppressedCancelsGrace`). Where no grace is meant to exist there is none to wait for —
/// a regression that arms one is the very thing being ruled out — and the test ends the
/// source and reads `elapsedSleeps` once `trackChange` has finished instead
/// (`expectFinished`: `mutedArtistStaysDisplayed`, `pausedClientStaysDisplayed`).
private func expectGracesCancelled(
    on clock: RecordedClock, _ comment: Comment, sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try #require(await clock.waitForNoPendingSleeps(of: grace), sourceLocation: sourceLocation)
    #expect(clock.elapsedCount(of: grace) == 0, comment, sourceLocation: sourceLocation)
}

// MARK: - Tests

@Suite("TrackInteractor source-gone clear", .serialized, .timeLimit(.minutes(1)))
struct TrackInteractorClearTests {

    @Test("nil NowPlaying persisting past the grace emits one .idle clear update")
    func sustainedNilClearsDisplay() async throws {
        let playback = StubPlaybackUseCase()
        let clock = RecordedClock(TestClock())
        let interactor = makeInteractor(playback: playback, clock: clock)

        let collector = Collector<TrackUpdate>()
        let finished = Collector<Void>()
        let cancellable = interactor.trackChange.sink(
            receiveCompletion: { _ in finished.append(()) },
            receiveValue: { collector.append($0) })
        defer { cancellable.cancel() }

        try await resolve(nowPlaying(title: "Track A", artist: "Artist A"), via: playback, on: clock)
        _ = try #require(await collector.waitFor { $0.title == "Track A" && $0.lyricsState == .resolved })

        // The grace is on the clock before time moves, so what follows is measured
        // against its real 5 s deadline.
        try #require(await clock.waitForSleep(of: grace) { playback.send(nil) })

        // Inside the grace window nothing clears.
        await clock.base.advance(by: .seconds(4))
        #expect(!collector.contains { $0.lyricsState == .idle }, "grace has not elapsed")

        // The grace runs from the run's *first* nil: a nil repeated inside the window neither
        // replaces nor postpones it. The repeats are taken in before time moves again, so a
        // regression that re-arms the grace per nil has by then dropped the first one
        // (`switchToLatest` cancels it as the replacement subscribes) and the replacement
        // cannot run out before 9 s. The clear awaited below then never arrives and the test
        // fails at that wait — whenever the replacement's task reaches the clock, so this
        // proof does not depend on the scheduler.
        playback.send(nil)
        playback.send(nil)
        try #require(await playback.waitUntilIngested())

        await clock.base.advance(by: .seconds(2))
        let idle = try #require(await collector.waitFor { $0.lyricsState == .idle })
        #expect(idle.title == nil && idle.artist == nil && idle.lyrics == nil)

        // Once cleared, the run still arms nothing further: the repeats are taken in (no
        // sentinel update that would cancel a re-armed grace is sent) and time then runs
        // well past any grace they could have armed. Graces are counted from here, not from
        // the start: whether the subject's replayed initial nil armed one is up to the
        // scheduler, so a total would be off by one from run to run.
        //
        // The source is then ended and `trackChange` awaited to its completion, so a grace
        // armed after the clear cannot be missed for having reached the clock late: one
        // that got there by the advance has run out and is listed, and one that had not
        // keeps the pipeline open and fails the wait. What ran out is read under any length
        // (`elapsedSleeps`): a grace requested just as time moved is recorded with what was
        // left of it, not as a sleep of `grace`. The `.idle` count cannot see that regression
        // on its own, because `trackChange` drops a repeated `nil` as a duplicate anyway; it
        // guards the case where both layers broke at once.
        let elapsedBeforeRepeats = clock.elapsedSleeps
        playback.send(nil)
        playback.send(nil)
        try #require(await playback.waitUntilIngested())
        await clock.base.advance(by: .seconds(10))
        try await expectFinished(finished) { playback.finish() }
        #expect(collector.values.filter { $0.lyricsState == .idle }.count == 1)
        #expect(
            clock.elapsedSleeps == elapsedBeforeRepeats,
            "a nil repeated inside the run arms no further grace")
    }

    @Test("nil recovering inside the grace emits no clear")
    func transientNilKeepsDisplay() async throws {
        let playback = StubPlaybackUseCase()
        let clock = RecordedClock(TestClock())
        let interactor = makeInteractor(playback: playback, clock: clock)

        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }

        try await resolve(nowPlaying(title: "Track A", artist: "Artist A"), via: playback, on: clock)
        _ = try #require(await collector.waitFor { $0.lyricsState == .resolved })

        try #require(await clock.waitForSleep(of: grace) { playback.send(nil) })
        await clock.base.advance(by: .seconds(3))

        // The grace is still pending on the clock when Track B arrives; B must cancel it.
        try await resolve(nowPlaying(title: "Track B", artist: "Artist B"), via: playback, on: clock)
        _ = try #require(await collector.waitFor { $0.title == "Track B" && $0.lyricsState == .resolved })

        // Past the deadline the cancelled grace would have had.
        await clock.base.advance(by: .seconds(10))
        try await expectGracesCancelled(on: clock, "Track B's arrival cancelled the pending clear")
        #expect(!collector.contains { $0.lyricsState == .idle }, "recovered before grace elapsed")
    }

    @Test("same track returning after a clear re-resolves")
    func resumedTrackResolvesAgain() async throws {
        let playback = StubPlaybackUseCase()
        let clock = RecordedClock(TestClock())
        let interactor = makeInteractor(playback: playback, clock: clock)

        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }

        try await resolve(nowPlaying(title: "Track A", artist: "Artist A"), via: playback, on: clock)
        _ = try #require(await collector.waitFor { $0.lyricsState == .resolved })

        try #require(await clock.waitForSleep(of: grace) { playback.send(nil) })
        await clock.base.advance(by: .seconds(6))
        _ = try #require(await collector.waitFor { $0.lyricsState == .idle })

        try await resolve(nowPlaying(title: "Track A", artist: "Artist A"), via: playback, on: clock)
        // The second resolve is async past the debounce — wait on the
        // collector itself rather than reading values on a timing guess.
        await collector.settle {
            $0.filter { $0.title == "Track A" && $0.lyricsState == .resolved }.count >= 2
        }
        #expect(
            collector.values.filter { $0.title == "Track A" && $0.lyricsState == .resolved }.count
                == 2,
            "the nil boundary must break dedup so the same track re-resolves")
    }

    @Test("artwork emits nil when the clear fires")
    func artworkClears() async throws {
        let playback = StubPlaybackUseCase()
        let clock = RecordedClock(TestClock())
        let interactor = makeInteractor(playback: playback, clock: clock)

        let collector = Collector<Data?>()
        let cancellable = interactor.artwork.sink { collector.append($0) }
        defer { cancellable.cancel() }

        playback.send(
            nowPlaying(title: "Track A", artist: "Artist A", artworkData: Data([1, 2, 3])))
        _ = try #require(await collector.waitFor { $0 == Data([1, 2, 3]) })

        try #require(await clock.waitForSleep(of: grace) { playback.send(nil) })
        await clock.base.advance(by: .seconds(6))

        _ = try #require(await collector.waitFor { $0 == nil })
    }

    @Test("artist-drop events (mute) never trigger a clear")
    func mutedArtistStaysDisplayed() async throws {
        let playback = StubPlaybackUseCase()
        let clock = RecordedClock(TestClock())
        let interactor = makeInteractor(playback: playback, clock: clock)

        let collector = Collector<TrackUpdate>()
        let finished = Collector<Void>()
        let cancellable = interactor.trackChange.sink(
            receiveCompletion: { _ in finished.append(()) },
            receiveValue: { collector.append($0) })
        defer { cancellable.cancel() }

        try await resolve(nowPlaying(title: "Track A", artist: "Artist A"), via: playback, on: clock)
        _ = try #require(await collector.waitFor { $0.lyricsState == .resolved })

        // Muted-style report: same title, artist newly empty — swallowed,
        // not a nil boundary, so no grace is ever armed. The report is taken in before
        // time moves, without sending anything that would cancel a grace it armed. It is
        // sent once on purpose: a second one would no longer be suppressed (the last track
        // now has an empty artist) and would cancel, through `switchToLatest`, a grace the
        // first had armed before that grace's task ran — and a task cancelled that early
        // never reaches the clock, so the regression would go unrecorded.
        //
        // A grace the subject wrongly armed is on record only once its task has called
        // `sleep`, and no grace is meant to exist, so there is none to wait for. The source
        // is ended instead and `trackChange` awaited to its completion: a grace that reached
        // the clock by the advance has run out by then (an `.idle`, an elapsed sleep), and
        // one that had not keeps the pipeline open and fails the wait.
        let elapsedBeforeReport = clock.elapsedSleeps
        playback.send(nowPlaying(title: "Track A", artist: ""))
        try #require(await playback.waitUntilIngested())
        await clock.base.advance(by: .seconds(30))
        try await expectFinished(finished) { playback.finish() }

        #expect(!collector.contains { $0.lyricsState == .idle }, "suppressed events are not a clear boundary")
        #expect(clock.elapsedSleeps == elapsedBeforeReport, "a suppressed report arms no grace")
    }

    @Test("a suppressed report inside the grace cancels the pending clear")
    func suppressedCancelsGrace() async throws {
        let playback = StubPlaybackUseCase()
        let clock = RecordedClock(TestClock())
        let interactor = makeInteractor(playback: playback, clock: clock)

        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }

        try await resolve(nowPlaying(title: "Track A", artist: "Artist A"), via: playback, on: clock)
        _ = try #require(await collector.waitFor { $0.lyricsState == .resolved })

        try #require(await clock.waitForSleep(of: grace) { playback.send(nil) })
        await clock.base.advance(by: .seconds(3))

        // A titled client answering again — even a muted-style report whose
        // display is suppressed — proves the source is alive: the armed
        // grace must be cancelled, not left to fire on a live display. The
        // cancel is issued while the report is taken in, so once it has been, the
        // grace cannot be woken by any amount of time.
        playback.send(nowPlaying(title: "Track A", artist: ""))
        try #require(await playback.waitUntilIngested())
        await clock.base.advance(by: .seconds(30))

        try await expectGracesCancelled(on: clock, "the suppressed report cancelled the pending clear")
        #expect(
            !collector.contains { $0.lyricsState == .idle },
            "a live client's suppressed report cancels the pending clear")

        // A nil run that starts *after* the suppressed report is a new run:
        // it arms a fresh grace and clears on expiry.
        try #require(await clock.waitForSleep(of: grace) { playback.send(nil) })
        await clock.base.advance(by: .seconds(6))
        _ = try #require(await collector.waitFor { $0.lyricsState == .idle })
    }

    @Test("pause (rate 0) never triggers a clear and still reaches playbackPosition")
    func pausedClientStaysDisplayed() async throws {
        let playback = StubPlaybackUseCase()
        let clock = RecordedClock(TestClock())
        let interactor = makeInteractor(playback: playback, clock: clock)

        let updates = Collector<TrackUpdate>()
        let finished = Collector<Void>()
        let updatesCancellable = interactor.trackChange.sink(
            receiveCompletion: { _ in finished.append(()) },
            receiveValue: { updates.append($0) })
        defer { updatesCancellable.cancel() }

        let positions = Collector<PlaybackPosition>()
        let positionsCancellable = interactor.playbackPosition.sink { positions.append($0) }
        defer { positionsCancellable.cancel() }

        try await resolve(nowPlaying(title: "Track A", artist: "Artist A"), via: playback, on: clock)
        _ = try #require(await updates.waitFor { $0.lyricsState == .resolved })

        let elapsedBeforePause = clock.elapsedSleeps
        playback.send(nowPlaying(title: "Track A", artist: "Artist A", playbackRate: 0))
        _ = try #require(await positions.waitFor { $0.playbackRate == 0 })

        // As in `mutedArtistStaysDisplayed`, no grace is meant to be armed, so there is none
        // to wait for before moving time: ending the source and awaiting `trackChange`'s
        // completion is what rules out one that had not reached the clock yet.
        await clock.base.advance(by: .seconds(30))
        try await expectFinished(finished) { playback.finish() }
        #expect(!updates.contains { $0.lyricsState == .idle }, "a paused client keeps the display")
        #expect(clock.elapsedSleeps == elapsedBeforePause, "a pause arms no grace that could run out")
    }
}
