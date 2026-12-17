@preconcurrency import Combine
import Dependencies
import Domain
import Foundation
import TestSupport
import Testing
import os

@testable import TrackInteractor

// MARK: - Stubs

private struct CandidateMetadataUseCase: MetadataUseCase, Sendable {
    let candidates: [Track]
    func resolve(track: Track) async -> Track? { candidates.first }
    func resolveCandidates(track: Track) async -> [Track] { candidates }
    func isAIMetadataCached(track: Track) async -> Bool { true }
}

private struct StubConfigUseCase: ConfigUseCase, Sendable {
    var appStyle: AppStyle { .init() }
    func reload() -> ConfigReloadOutcome { .updated(appStyle) }
    func template(format: ConfigFormat) -> String? { nil }
    func writeTemplate(format: ConfigFormat, force: Bool) throws -> String { "" }
    var existingConfigPath: String? { nil }
}

private func automatic(for track: Track) -> LyricsResult {
    LyricsResult(trackName: "Auto \(track.title)", artistName: "Auto Artist", syncedLyrics: "automatic")
}
private let picked = LyricsResult(trackName: "Picked Song", artistName: "Picked Artist", syncedLyrics: "picked")

private struct Listing: Equatable, Sendable {
    let track: Track
    let candidates: [Track]
}

private func option(_ result: LyricsResult) -> LyricsOption {
    LyricsOption(
        result: result, source: .customScript, verification: .verified,
        candidate: Track(title: "Song", artist: "Artist"))
}

/// A lyrics use case that keeps one pick, records what it is asked, and can hold a call
/// until the test lets it go, so the order of "a person picks" and "a fetch finishes" is a
/// fact the test sets up and not a race it hopes to win.
private final class PickableLyricsUseCase: LyricsUseCase, @unchecked Sendable {
    private struct State {
        var pins: [String: LyricsResult] = [:]
        var fetches: [Track] = []
        var selected: [Track] = []
        var reset: [Track] = []
        var fetchCount = 0
        var choicesCount = 0
        var listings: [Listing] = []
    }

    private let state: OSAllocatedUnfairLock<State>
    let stores: Bool
    let holdFetchAt: Int?
    let holdFirstChoices: Bool
    let holdSelectAt: Int?
    let listedOptions: [LyricsOption]?
    let fetchStarted = Collector<Void>()
    let fetchRelease = Collector<Void>()
    let choicesStarted = Collector<Void>()
    let choicesRelease = Collector<Void>()
    let selectStarted = Collector<Void>()
    let selectRelease = Collector<Void>()

    init(
        stores: Bool = true, holdFetchAt: Int? = nil, holdFirstChoices: Bool = false,
        holdSelectAt: Int? = nil, pins: [String: LyricsResult] = [:], listedOptions: [LyricsOption]? = nil
    ) {
        self.stores = stores
        self.holdFetchAt = holdFetchAt
        self.holdFirstChoices = holdFirstChoices
        self.holdSelectAt = holdSelectAt
        self.listedOptions = listedOptions
        state = OSAllocatedUnfairLock(initialState: State(pins: pins))
    }

    var fetches: [Track] { state.withLock { $0.fetches } }
    var selected: [Track] { state.withLock { $0.selected } }
    var reset: [Track] { state.withLock { $0.reset } }
    var listings: [Listing] { state.withLock { $0.listings } }

    func fetchLyrics(track: Track) async -> LyricsResult { automatic(for: track) }
    func fetchLyrics(candidates: [Track]) async -> LyricsResult { automatic(for: candidates[0]) }

    func fetchLyrics(for track: Track, candidates: [Track]) async -> LyricsResult {
        // Read before holding: a fetch that was already running when the pick landed has
        // read the state as it was.
        let (result, index) = state.withLock { state -> (LyricsResult, Int) in
            state.fetches.append(track)
            state.fetchCount += 1
            return (state.pins[track.title] ?? automatic(for: track), state.fetchCount)
        }
        guard index == holdFetchAt else { return result }
        fetchStarted.append(())
        await fetchRelease.waitForCount(1)
        return result
    }

    func lyricsChoices(for track: Track, candidates: [Track]) async -> LyricsChoices {
        let index = state.withLock { state -> Int in
            state.choicesCount += 1
            state.listings.append(Listing(track: track, candidates: candidates))
            return state.choicesCount
        }
        let listed = LyricsChoices(
            options: listedOptions ?? [option(automatic(for: rawTrack)), option(picked)], selectedIndex: nil)
        guard holdFirstChoices, index == 1 else { return listed }
        choicesStarted.append(())
        await choicesRelease.waitForCount(1)
        return listed
    }

    func select(_ option: LyricsOption, for track: Track) async -> Bool {
        guard stores else { return false }
        let index = state.withLock { state -> Int in
            state.pins[track.title] = option.result
            state.selected.append(track)
            return state.selected.count
        }
        guard index == holdSelectAt else { return true }
        selectStarted.append(())
        await selectRelease.waitForCount(1)
        return true
    }

    func resetSelection(for track: Track) async -> Bool {
        guard stores else { return false }
        state.withLock {
            $0.pins[track.title] = nil
            $0.reset.append(track)
        }
        return true
    }

    func parseLyricsContent(from result: LyricsResult?) -> LyricsContent? {
        guard let synced = result?.syncedLyrics, !synced.isEmpty else { return nil }
        return .timed([LyricLine(time: 0, text: synced)])
    }
}

// MARK: - Helpers

private let rawNowPlaying = NowPlaying(
    title: "Raw Title", artist: "Raw Artist", artworkData: nil,
    duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil)
private let rawTrack = Track(title: "Raw Title", artist: "Raw Artist")
private let resolvedCandidates = [Track(title: "Song", artist: "Artist")]

private func makeInteractor(
    playback: PullRecordingPlaybackUseCase, lyrics: PickableLyricsUseCase,
    resolution: TrackResolutionState = TrackResolutionState()
) -> TrackInteractorImpl {
    withDependencies {
        $0.continuousClock = ImmediateClock()
        $0.playbackUseCase = playback
        $0.metadataUseCase = CandidateMetadataUseCase(candidates: resolvedCandidates)
        $0.lyricsUseCase = lyrics
        $0.configUseCase = StubConfigUseCase()
    } operation: {
        TrackInteractorImpl(resolution: resolution)
    }
}

/// The choices of the track on screen, listed the way the menu does when it opens.
private func listed(_ interactor: TrackInteractorImpl) async throws -> LyricsChoices {
    try #require(await interactor.lyricsChoices())
}

private let nextNowPlaying = NowPlaying(
    title: "Next Title", artist: "Next Artist", artworkData: nil,
    duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil)

private func isResolved(_ update: TrackUpdate) -> Bool { update.lyricsState == .resolved }

// MARK: - Tests

// Every suite starts the source on the track: a `nil` start arms the clear's grace, which an
// `ImmediateClock` runs out at once, and an `.idle` would land ahead of the track (#392).
@Suite("TrackInteractor lyrics choices", .serialized, .timeLimit(.minutes(1)))
struct TrackInteractorChoiceTests {
    @Test("there is nothing to choose between before a track has resolved")
    func noChoicesWithoutTrack() async {
        let interactor = makeInteractor(playback: PullRecordingPlaybackUseCase(), lyrics: PickableLyricsUseCase())
        #expect(await interactor.lyricsChoices() == nil)
    }

    @Test("the choices are the use case's, listed for the raw track and the resolved candidates")
    func choicesForTheTrackOnScreen() async throws {
        let lyrics = PickableLyricsUseCase()
        let interactor = makeInteractor(playback: PullRecordingPlaybackUseCase(current: rawNowPlaying), lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))

        let choices = try await listed(interactor)
        #expect(choices.options.map(\.result) == [automatic(for: rawTrack), picked])
        // The listing is keyed by the raw track (where a pick is stored) and searched with the
        // resolved candidates; the playback lookup is a separate call.
        #expect(lyrics.listings == [Listing(track: rawTrack, candidates: resolvedCandidates)])
        #expect(lyrics.fetches == [rawTrack])
    }

    @Test("choices asked for while a different track starts belong to the old one and are dropped")
    func staleChoicesDropped() async throws {
        let lyrics = PickableLyricsUseCase(holdFirstChoices: true)
        let playback = PullRecordingPlaybackUseCase(current: rawNowPlaying)
        let interactor = makeInteractor(playback: playback, lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))

        async let choices = interactor.lyricsChoices()
        await lyrics.choicesStarted.waitForCount(1)
        playback.send(nextNowPlaying)
        let ingested = await playback.waitUntilIngested()
        lyrics.choicesRelease.append(())
        try #require(ingested)

        #expect(await choices == nil)
    }

    @Test("an option that shows nothing is not offered, and the others keep their place and their check mark")
    func unrenderableNotOffered() async throws {
        let broken = option(LyricsResult(trackName: "Broken", syncedLyrics: ""))
        let lyrics = PickableLyricsUseCase(
            listedOptions: [option(automatic(for: rawTrack)), broken, option(picked)])
        let interactor = makeInteractor(playback: PullRecordingPlaybackUseCase(current: rawNowPlaying), lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        let choices = try await listed(interactor)
        let before = collector.count

        #expect(choices.options.map(\.result) == [automatic(for: rawTrack), picked])

        // Picking one anyway (a stale menu, a hand-built call) stores nothing and shows nothing.
        await interactor.select(broken, in: choices)
        #expect(lyrics.selected.isEmpty)
        #expect(collector.count == before)
    }

    @Test("selecting publishes the picked lyrics for the track on screen and stores them for its raw track")
    func selectPublishes() async throws {
        let lyrics = PickableLyricsUseCase()
        let interactor = makeInteractor(playback: PullRecordingPlaybackUseCase(current: rawNowPlaying), lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        let choices = try await listed(interactor)
        let before = collector.count

        await interactor.select(option(picked), in: choices)

        #expect(collector.count == before + 1)
        #expect(collector.last?.title == "Picked Song")
        #expect(collector.last?.artist == "Picked Artist")
        #expect(collector.last?.lyricsState == .resolved)
        #expect(collector.last?.lyrics == .timed([LyricLine(time: 0, text: "picked")]))
        #expect(lyrics.selected == [rawTrack])
    }

    @Test("lyrics with no title or artist of their own show under the raw ones")
    func selectFallsBackToRaw() async throws {
        let interactor = makeInteractor(
            playback: PullRecordingPlaybackUseCase(current: rawNowPlaying), lyrics: PickableLyricsUseCase())
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        let choices = try await listed(interactor)

        await interactor.select(option(LyricsResult(trackName: "", syncedLyrics: "anonymous")), in: choices)

        #expect(collector.last?.title == "Raw Title")
        #expect(collector.last?.artist == "Raw Artist")
    }

    @Test("a pick that could not be stored changes nothing on screen")
    func selectFailureSilent() async throws {
        let lyrics = PickableLyricsUseCase(stores: false)
        let interactor = makeInteractor(playback: PullRecordingPlaybackUseCase(current: rawNowPlaying), lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        let choices = try await listed(interactor)
        let before = collector.count

        await interactor.select(option(picked), in: choices)
        await interactor.resetSelection(in: choices)

        #expect(collector.count == before)
    }

    @Test("resetting publishes what automatic resolution settles on")
    func resetPublishesAutomatic() async throws {
        let lyrics = PickableLyricsUseCase()
        let interactor = makeInteractor(playback: PullRecordingPlaybackUseCase(current: rawNowPlaying), lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        let choices = try await listed(interactor)
        await interactor.select(option(picked), in: choices)
        let before = collector.count

        await interactor.resetSelection(in: choices)

        #expect(collector.count == before + 1)
        #expect(collector.last?.title == "Auto Raw Title")
        #expect(collector.last?.lyrics == .timed([LyricLine(time: 0, text: "automatic")]))
        #expect(lyrics.reset == [rawTrack])
    }

    @Test("a pick made while the first lookup is still running wins over what that lookup finds")
    func pickDuringFetchWins() async throws {
        let lyrics = PickableLyricsUseCase(holdFetchAt: 1)
        let interactor = makeInteractor(playback: PullRecordingPlaybackUseCase(current: rawNowPlaying), lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        // The lookup has read its answer (the automatic lyrics) and is held before it
        // returns it; the track is known, so the person can pick.
        await lyrics.fetchStarted.waitForCount(1)
        let choices = try await listed(interactor)

        await interactor.select(option(picked), in: choices)
        lyrics.fetchRelease.append(())
        // The pick is published at once; the held lookup then finishes, notices the pick
        // landed while it ran, and looks again — a second `Picked Song`.
        await collector.settle { $0.filter { isResolved($0) && $0.title == "Picked Song" }.count >= 2 }

        // The held lookup's stale answer was never published.
        #expect(!collector.contains { $0.title == "Auto Raw Title" })
        #expect(lyrics.fetches.count == 2)
    }

    @Test("a pick that finishes storing after the next track started is not published over it")
    func stalePickDropped() async throws {
        let lyrics = PickableLyricsUseCase(holdSelectAt: 1)
        let playback = PullRecordingPlaybackUseCase(current: rawNowPlaying)
        let interactor = makeInteractor(playback: playback, lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        let choices = try await listed(interactor)

        async let selection: Void = interactor.select(option(picked), in: choices)
        await lyrics.selectStarted.waitForCount(1)
        playback.send(nextNowPlaying)
        let ingested = await playback.waitUntilIngested()
        lyrics.selectRelease.append(())
        await selection
        try #require(ingested)
        await collector.settle { $0.filter(isResolved).count >= 2 }

        // The pick is stored (for the track it was made for) but never reached the screen.
        #expect(lyrics.selected == [rawTrack])
        #expect(!collector.contains { $0.title == "Picked Song" })
    }

    @Test("a reset that finishes fetching after the next track started is not published over it")
    func staleResetDropped() async throws {
        let lyrics = PickableLyricsUseCase(holdFetchAt: 2)
        let playback = PullRecordingPlaybackUseCase(current: rawNowPlaying)
        let interactor = makeInteractor(playback: playback, lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        let choices = try await listed(interactor)
        await interactor.select(option(picked), in: choices)

        async let reset: Void = interactor.resetSelection(in: choices)
        await lyrics.fetchStarted.waitForCount(1)
        playback.send(nextNowPlaying)
        let ingested = await playback.waitUntilIngested()
        let next = await collector.waitFor { $0.title == "Auto Next Title" }
        // Released before anything is required: a missing update must fail the test, not
        // leave the held fetch (and with it the `async let` above) waiting past the limit.
        lyrics.fetchRelease.append(())
        await reset
        try #require(ingested)
        _ = try #require(next)

        // The held reset fetched the first track's automatic lyrics; only the initial resolution
        // ever showed them.
        #expect(collector.last?.title == "Auto Next Title")
        #expect(collector.values.filter { $0.title == "Auto Raw Title" }.count == 1)
    }

    @Test("a reset that finishes fetching after the display cleared does not bring the lyrics back")
    func resetAfterIdleDropped() async throws {
        let lyrics = PickableLyricsUseCase(holdFetchAt: 2)
        let playback = PullRecordingPlaybackUseCase(current: rawNowPlaying)
        let interactor = makeInteractor(playback: playback, lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        let choices = try await listed(interactor)
        await interactor.select(option(picked), in: choices)

        async let reset: Void = interactor.resetSelection(in: choices)
        await lyrics.fetchStarted.waitForCount(1)
        playback.send(nil)
        let cleared = await collector.waitFor { $0.lyricsState == .idle }
        lyrics.fetchRelease.append(())
        await reset
        _ = try #require(cleared)

        #expect(collector.last?.lyricsState == .idle)
    }

    @Test("after the display clears there is no track to choose for, and an old menu changes nothing")
    func nothingToChooseAfterIdle() async throws {
        let lyrics = PickableLyricsUseCase()
        let playback = PullRecordingPlaybackUseCase(current: rawNowPlaying)
        let interactor = makeInteractor(playback: playback, lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        let choices = try await listed(interactor)
        playback.send(nil)
        _ = try #require(await collector.waitFor { $0.lyricsState == .idle })
        let before = collector.count

        await interactor.select(option(picked), in: choices)
        await interactor.resetSelection(in: choices)

        #expect(await interactor.lyricsChoices() == nil)
        #expect(lyrics.selected.isEmpty)
        #expect(lyrics.reset.isEmpty)
        #expect(collector.count == before)
    }

    @Test("a track that reports no artist has nothing to choose for, and the previous track's choices do not carry over")
    func trackWithoutArtist() async throws {
        let lyrics = PickableLyricsUseCase()
        let playback = PullRecordingPlaybackUseCase(current: rawNowPlaying)
        let interactor = makeInteractor(playback: playback, lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        let choices = try await listed(interactor)

        playback.send(
            NowPlaying(
                title: "No Artist", artist: nil, artworkData: nil,
                duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil))
        _ = try #require(await collector.waitFor { $0.title == "No Artist" })
        let before = collector.count

        await interactor.select(option(picked), in: choices)

        #expect(await interactor.lyricsChoices() == nil)
        #expect(lyrics.selected.isEmpty)
        #expect(collector.count == before)
    }

    @Test("a report that names the artist after one that had none resolves the track, and has choices")
    func artistArrivesLater() async throws {
        let lyrics = PickableLyricsUseCase()
        let playback = PullRecordingPlaybackUseCase(current: rawNowPlaying)
        let interactor = makeInteractor(playback: playback, lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        func report(artist: String?) -> NowPlaying {
            NowPlaying(
                title: "Late Song", artist: artist, artworkData: nil,
                duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil)
        }

        playback.send(report(artist: nil))
        _ = try #require(await collector.waitFor { $0.title == "Late Song" })
        #expect(await interactor.lyricsChoices() == nil)

        playback.send(report(artist: "Late Artist"))
        _ = try #require(await collector.waitFor { $0.title == "Auto Late Song" })

        #expect(try await listed(interactor).options.isEmpty == false)
    }

    @Test("a mute report that drops the artist is the same track, not a new one")
    func artistDroppedIsSameTrack() async throws {
        let named = NowPlaying(
            title: "Song", artist: "Artist", artworkData: nil,
            duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil)
        let muted = NowPlaying(
            title: "Song", artist: nil, artworkData: nil,
            duration: nil, rawElapsed: nil, playbackRate: 1, timestamp: nil)

        #expect(TrackInteractorImpl.sameOptionalTrack(named, muted))
        #expect(!TrackInteractorImpl.sameOptionalTrack(muted, named))
        #expect(TrackInteractorImpl.sameOptionalTrack(muted, muted))
        #expect(TrackInteractorImpl.sameOptionalTrack(named, named))
    }

    @Test("a menu made for one track cannot pick or reset on the next")
    func oldMenuCannotActOnNextTrack() async throws {
        let lyrics = PickableLyricsUseCase()
        let playback = PullRecordingPlaybackUseCase(current: rawNowPlaying)
        let interactor = makeInteractor(playback: playback, lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        let oldMenu = try await listed(interactor)

        playback.send(nextNowPlaying)
        _ = try #require(await collector.waitFor { $0.title == "Auto Next Title" })
        let before = collector.count

        await interactor.select(option(picked), in: oldMenu)
        await interactor.resetSelection(in: oldMenu)

        #expect(lyrics.selected.isEmpty)
        #expect(lyrics.reset.isEmpty)
        #expect(collector.count == before)
        // The new track's own menu is stamped for it, and does work.
        let newMenu = try await listed(interactor)
        #expect(newMenu.resolution != oldMenu.resolution)
        await interactor.select(option(picked), in: newMenu)
        #expect(lyrics.selected == [Track(title: "Next Title", artist: "Next Artist")])
    }

    @Test("a lookup that read a pick which has since been forgotten does not publish it")
    func forgottenPickNotPublished() async throws {
        let lyrics = PickableLyricsUseCase(holdFetchAt: 1, pins: ["Raw Title": picked])
        let interactor = makeInteractor(playback: PullRecordingPlaybackUseCase(current: rawNowPlaying), lyrics: lyrics)
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        // The first lookup read the pick and is held before returning it.
        await lyrics.fetchStarted.waitForCount(1)
        let choices = try await listed(interactor)

        await interactor.resetSelection(in: choices)
        lyrics.fetchRelease.append(())
        await collector.settle { $0.filter(isResolved).count >= 2 }

        // Both resolved updates are the automatic lyrics: the held one was outdated, ran again.
        #expect(!collector.contains { $0.title == "Picked Song" })
        #expect(lyrics.fetches.count == 3)
    }

    @Test("two picks made close together leave the screen showing the one that is stored")
    func picksDoNotInterleave() async throws {
        let lyrics = PickableLyricsUseCase(holdSelectAt: 1)
        let queued = Collector<Void>()
        let interactor = makeInteractor(
            playback: PullRecordingPlaybackUseCase(current: rawNowPlaying), lyrics: lyrics,
            resolution: TrackResolutionState(onEnqueue: { queued.append(()) }))
        let collector = Collector<TrackUpdate>()
        let cancellable = interactor.trackChange.sink { collector.append($0) }
        defer { cancellable.cancel() }
        _ = try #require(await collector.waitFor(predicate: isResolved))
        let choices = try await listed(interactor)
        let second = LyricsResult(trackName: "Second Pick", syncedLyrics: "second")

        async let first: Void = interactor.select(option(picked), in: choices)
        await lyrics.selectStarted.waitForCount(1)
        async let next: Void = interactor.select(option(second), in: choices)
        // The second pick is in the queue behind the first, which is still held.
        await queued.waitForCount(2)
        let enteredWhileHeld = lyrics.selected.count
        lyrics.selectRelease.append(())
        await first
        await next

        #expect(enteredWhileHeld == 1)
        #expect(collector.last?.title == "Second Pick")
    }
}
