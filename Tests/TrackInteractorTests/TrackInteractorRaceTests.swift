@preconcurrency import Combine
import Dependencies
import Domain
import Foundation
import TestSupport
import Testing

@testable import TrackInteractor

// MARK: - Stubs

private final class StubPlaybackUseCase: PlaybackUseCase, @unchecked Sendable {
    let subject = CurrentValueSubject<NowPlaying?, Never>(nil)

    func fetchNowPlaying() async -> NowPlaying? { nil }

    func observeNowPlaying() -> AsyncStream<NowPlaying?> {
        AsyncStream { continuation in
            let cancellable = subject.sink(
                receiveCompletion: { _ in continuation.finish() },
                receiveValue: { continuation.yield($0) }
            )
            continuation.onTermination = { _ in cancellable.cancel() }
        }
    }

    func elapsedTime(for np: NowPlaying) -> TimeInterval? { np.rawElapsed }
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

/// Sends `track`, waits for the debounce it starts to reach the clock, and returns once it
/// has — so a later advance moves time over a sleep the clock knows about. Advancing before
/// the sleep is registered would move `now` past a deadline the sleep has not been asked for
/// yet, and no later advance short of the full 300 ms would wake it.
private func sendAwaitingDebounce(
    _ track: NowPlaying, via playback: StubPlaybackUseCase, on clock: RecordedClock
) async throws {
    try #require(await clock.waitForSleep(of: debounce) { playback.subject.send(track) })
}

/// Proves, after the advance over both debounces, that Track A's was dropped and only
/// Track B's ran out: every debounce on record has ended, one by cancellation (A's, ended by
/// B's arrival through `switchToLatest`) and one by running out (B's). A's own emission is
/// not what is read, because that is a race against B's — with `switchToLatest` broken A's
/// and B's debounces share one deadline, both run out in the same advance, and A's `.resolved`
/// may still be on its way when B's has arrived. How a sleep *ended* is on record before the
/// subject resumes, so this fails on that regression whichever emission lands first.
private func expectOnlyLatestDebounceRanOut(
    on clock: RecordedClock, sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try #require(await clock.waitForNoPendingSleeps(of: debounce), sourceLocation: sourceLocation)
    #expect(
        clock.cancelledCount(of: debounce) == 1,
        "A's debounce must be cancelled by B's arrival", sourceLocation: sourceLocation)
    #expect(
        clock.elapsedCount(of: debounce) == 1,
        "only B's debounce may run out", sourceLocation: sourceLocation)
}

private func makeInteractor(
    playback: StubPlaybackUseCase,
    metadata: any MetadataUseCase = InstantMetadataUseCase(),
    lyrics: any LyricsUseCase = StubLyricsUseCase(),
    config: any ConfigUseCase = StubConfigUseCase(),
    clock: any Clock<Duration> = ImmediateClock()
) -> TrackInteractorImpl {
    withDependencies {
        $0.continuousClock = clock
        $0.playbackUseCase = playback
        $0.metadataUseCase = metadata
        $0.lyricsUseCase = lyrics
        $0.configUseCase = config
    } operation: {
        TrackInteractorImpl()
    }
}

// MARK: - Tests

@Suite("TrackInteractor race condition", .serialized, .timeLimit(.minutes(1)))
struct TrackInteractorRaceTests {

    @Test("rapid track change cancels stale resolution — only latest track emits resolved")
    func rapidTrackChangeCancelsStale() async throws {
        let playback = StubPlaybackUseCase()
        let clock = RecordedClock(TestClock())
        let interactor = makeInteractor(playback: playback, clock: clock)

        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange
            .sink { collector.append($0) }
        defer { cancellable.cancel() }

        // Track A's debounce is on the clock before B arrives, and B's before time moves:
        // B's arrival cancels the pending A sleep, and the advance then wakes only B's.
        try await sendAwaitingDebounce(
            NowPlaying(title: "Track A", artist: "Artist A", artworkData: nil, duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil),
            via: playback, on: clock)
        _ = try #require(
            await collector.waitFor { update in
                update.title == "Track A" && update.lyricsState == .loading
            })

        try await sendAwaitingDebounce(
            NowPlaying(title: "Track B", artist: "Artist B", artworkData: nil, duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil),
            via: playback, on: clock)

        await clock.base.advance(by: clock.elapsing(debounce))
        try await expectOnlyLatestDebounceRanOut(on: clock)
        _ = try #require(
            await collector.waitFor { update in
                update.title == "Track B" && (update.lyricsState == .resolved || update.lyricsState == .notFound)
            })

        let resolved = collector.values.filter { $0.lyricsState == .resolved || $0.lyricsState == .notFound }
        #expect(!resolved.contains { $0.title == "Track A" }, "Track A resolution should be cancelled")
        #expect(resolved.contains { $0.title == "Track B" }, "Track B resolution should complete")
    }

    @Test("nil NowPlaying does not emit TrackUpdate — last track info is retained")
    func nilNowPlayingKeepsLastTrack() async throws {
        let playback = StubPlaybackUseCase()
        let clock = RecordedClock(TestClock())
        let interactor = makeInteractor(playback: playback, clock: clock)

        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange
            .sink { collector.append($0) }
        defer { cancellable.cancel() }

        try await sendAwaitingDebounce(
            NowPlaying(
                title: "Track A", artist: "Artist A", artworkData: nil,
                duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil),
            via: playback, on: clock)
        await clock.base.advance(by: clock.elapsing(debounce))
        _ = try #require(
            await collector.waitFor { update in
                update.title == "Track A" && (update.lyricsState == .resolved || update.lyricsState == .notFound)
            })

        #expect(!collector.values.isEmpty, "Track A should have emitted before nil")

        let countBeforeNil = collector.count

        // The grace reaching the clock proves the nil was taken in and armed the clear
        // timer instead of emitting anything — the wait that stands in for a yield. It is
        // one more than there were when the nil went out; the grace the subject's replayed
        // initial nil may have armed is not part of that count, since Track A's arrival has
        // cancelled it, so it is either already on record or never will be.
        try #require(await clock.waitForSleep(of: grace) { playback.subject.send(nil) })

        let afterNil = collector.values.dropFirst(countBeforeNil)
        #expect(afterNil.isEmpty, "nil NowPlaying should not emit any TrackUpdate — last track stays visible")
    }

    @Test("track A loading emits but resolved does not when B arrives quickly")
    func staleLoadingVisibleButResolvedCancelled() async throws {
        let playback = StubPlaybackUseCase()
        let clock = RecordedClock(TestClock())
        let interactor = makeInteractor(playback: playback, clock: clock)

        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange
            .sink { collector.append($0) }
        defer { cancellable.cancel() }

        // Track A's debounce is on the clock before B arrives, and B's before time moves:
        // B's arrival cancels the pending A sleep, and the advance then wakes only B's.
        try await sendAwaitingDebounce(
            NowPlaying(title: "Track A", artist: "Artist A", artworkData: nil, duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil),
            via: playback, on: clock)
        _ = try #require(
            await collector.waitFor { update in
                update.title == "Track A" && update.lyricsState == .loading
            })

        try await sendAwaitingDebounce(
            NowPlaying(title: "Track B", artist: "Artist B", artworkData: nil, duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil),
            via: playback, on: clock)

        await clock.base.advance(by: clock.elapsing(debounce))
        try await expectOnlyLatestDebounceRanOut(on: clock)
        _ = try #require(
            await collector.waitFor { update in
                update.title == "Track B" && (update.lyricsState == .resolved || update.lyricsState == .notFound)
            })

        let resolvedA = collector.values.filter { $0.title == "Track A" && ($0.lyricsState == .resolved || $0.lyricsState == .notFound) }
        #expect(resolvedA.isEmpty, "Track A resolution must be cancelled by switchToLatest")
        #expect(
            collector.contains { $0.title == "Track B" && ($0.lyricsState == .resolved || $0.lyricsState == .notFound) },
            "Track B should still resolve"
        )
    }

    // MARK: - Volume mute deduplication

    @Test("dedup logic: same title with empty artist on either side is treated as same track")
    func dedupLogicVolumeMute() {
        let isDuplicate: (NowPlaying, NowPlaying) -> Bool = { prev, cur in
            let prevArtist = prev.artist ?? ""
            let curArtist = cur.artist ?? ""
            guard !prevArtist.isEmpty, !curArtist.isEmpty else {
                return prev.title == cur.title
            }
            return prev.title == cur.title && prevArtist == curArtist
        }

        let normal = NowPlaying(
            title: "Song", artist: "Artist", artworkData: nil,
            duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil)
        let muted = NowPlaying(
            title: "Song", artist: "", artworkData: nil,
            duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil)
        let nilArtist = NowPlaying(
            title: "Song", artist: nil, artworkData: nil,
            duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil)
        let differentTrack = NowPlaying(
            title: "Other Song", artist: "Artist", artworkData: nil,
            duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil)
        let sameTitleDiffArtist = NowPlaying(
            title: "Song", artist: "Other Artist", artworkData: nil,
            duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil)

        #expect(isDuplicate(normal, muted), "Muted (empty artist) should match normal")
        #expect(isDuplicate(muted, normal), "Restored should match muted")
        #expect(isDuplicate(normal, nilArtist), "Nil artist should match normal")
        #expect(!isDuplicate(normal, differentTrack), "Different title should not match")
        #expect(!isDuplicate(normal, sameTitleDiffArtist), "Different non-empty artist should not match")
        #expect(isDuplicate(muted, muted), "Both empty artist, same title should match")
    }

    // MARK: - resolveTrack guards

    @Test("trackChange emits loading state when NowPlaying has nil title/artist (no resolution attempted)")
    func nilTitleArtistEmitsLoadingOnly() async throws {
        let playback = StubPlaybackUseCase()
        let clock = RecordedClock(TestClock())
        let interactor = makeInteractor(playback: playback, clock: clock)

        let collector = Collector<TrackUpdate>()
        let finished = Collector<Void>()
        let cancellable = interactor.trackChange.sink(
            receiveCompletion: { _ in finished.append(()) },
            receiveValue: { collector.append($0) })
        defer { cancellable.cancel() }

        // Nil title/artist hits the early `guard let title, let artist`
        // branch in resolveTrack and short-circuits to Just(loading) without
        // calling metadata/lyrics services.
        playback.subject.send(
            NowPlaying(
                title: nil, artist: nil, artworkData: nil,
                duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil))

        let loading = try #require(
            await collector.waitFor { update in
                update.title == nil && update.lyricsState == .loading
            })
        #expect(loading.lyricsState == .loading)
        #expect(loading.title == nil)
        #expect(loading.artist == nil)

        // No resolved/notFound should ever follow — the guard returns Just(loading)
        // without scheduling any async work. There is no debounce to wait for before moving
        // time, so the source is ended and `trackChange` awaited to its completion instead:
        // a debounce that reached the clock before the advance has run out and resolved by
        // then, and one that had not keeps the pipeline open and fails the wait.
        await clock.base.advance(by: .milliseconds(500))
        try await expectFinished(finished) { playback.subject.send(completion: .finished) }
        let resolved = collector.values.filter {
            $0.lyricsState == .resolved || $0.lyricsState == .notFound
        }
        #expect(resolved.isEmpty, "no resolution should be attempted for nil title/artist")
        #expect(
            clock.elapsedSleeps.isEmpty,
            "no debounce is armed for a track without a title and artist")
    }
}
