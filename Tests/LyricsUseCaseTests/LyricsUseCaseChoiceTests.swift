import Dependencies
import Testing
import os

@testable import Domain
@testable import LyricsUseCase

@Suite("LyricsUseCaseImpl choices")
struct LyricsUseCaseChoiceTests {
    private let track = Track(title: "Raw Title", artist: "Raw Artist")
    private let candidates = [Track(title: "Song", artist: "Artist")]
    private let option = LyricsOption(
        result: LyricsResult(trackName: "Song", plainLyrics: "words"),
        source: .customScript, verification: .verified,
        candidate: Track(title: "Song", artist: "Artist"))

    @Test("fetchLyrics(for:) hands the raw track and the candidates to the repository")
    func fetchPassesBoth() async {
        let repository = RecordingRepository(lyrics: LyricsResult(trackName: "Pinned", plainLyrics: "p"))
        let result = await withDependencies {
            $0.lyricsRepository = repository
        } operation: {
            await LyricsUseCaseImpl().fetchLyrics(for: track, candidates: candidates)
        }
        #expect(result.trackName == "Pinned")
        #expect(repository.fetched == [.init(track: track, candidates: candidates)])
    }

    @Test("fetchLyrics(for:) reads an empty repository answer as no lyrics")
    func fetchEmpty() async {
        let result = await withDependencies {
            $0.lyricsRepository = RecordingRepository(lyrics: nil)
        } operation: {
            await LyricsUseCaseImpl().fetchLyrics(for: track, candidates: candidates)
        }
        #expect(result == .empty)
    }

    @Test("choices come back as the repository listed them")
    func choicesPassThrough() async {
        let listed = LyricsChoices(options: [option], selectedIndex: 0)
        let result = await withDependencies {
            $0.lyricsRepository = RecordingRepository(choices: listed)
        } operation: {
            await LyricsUseCaseImpl().lyricsChoices(for: track, candidates: candidates)
        }
        #expect(result == listed)
    }

    @Test("select and resetSelection report what the repository reported, for the raw track")
    func selectionPassThrough() async {
        let repository = RecordingRepository(stores: true)
        let (selected, reset) = await withDependencies {
            $0.lyricsRepository = repository
        } operation: {
            let useCase = LyricsUseCaseImpl()
            return (await useCase.select(option, for: track), await useCase.resetSelection(for: track))
        }
        #expect(selected)
        #expect(reset)
        #expect(repository.selected == [.init(option: option, track: track)])
        #expect(repository.reset == [track])
    }

    @Test("a repository that cannot store reports failure rather than success")
    func selectionFailurePassesThrough() async {
        let (selected, reset) = await withDependencies {
            $0.lyricsRepository = RecordingRepository(stores: false)
        } operation: {
            let useCase = LyricsUseCaseImpl()
            return (await useCase.select(option, for: track), await useCase.resetSelection(for: track))
        }
        #expect(!selected)
        #expect(!reset)
    }

    @Test("a use case that keeps no picks resolves automatically and offers nothing")
    func defaultsWithoutAStore() async {
        let useCase = NoPickUseCase()
        #expect(await useCase.fetchLyrics(for: track, candidates: candidates).trackName == "Automatic")
        #expect(await useCase.lyricsChoices(for: track, candidates: candidates) == LyricsChoices(options: []))
        #expect(await !useCase.select(option, for: track))
        #expect(await !useCase.resetSelection(for: track))
    }
}

private struct NoPickUseCase: LyricsUseCase {
    func fetchLyrics(track: Track) async -> LyricsResult { .empty }
    func fetchLyrics(candidates: [Track]) async -> LyricsResult { LyricsResult(trackName: "Automatic") }
    func parseLyricsContent(from result: LyricsResult?) -> LyricsContent? { nil }
}

private final class RecordingRepository: LyricsRepository, @unchecked Sendable {
    struct Fetch: Equatable {
        let track: Track
        let candidates: [Track]
    }
    struct Select: Equatable {
        let option: LyricsOption
        let track: Track
    }

    private let lyrics: LyricsResult?
    private let choices: LyricsChoices
    private let stores: Bool
    private let log = LockedLog()

    init(lyrics: LyricsResult? = nil, choices: LyricsChoices = LyricsChoices(options: []), stores: Bool = true) {
        self.lyrics = lyrics
        self.choices = choices
        self.stores = stores
    }

    var fetched: [Fetch] { log.fetched }
    var selected: [Select] { log.selected }
    var reset: [Track] { log.reset }

    func fetchLyrics(track: Track) async -> LyricsResult? { nil }
    func fetchLyrics(candidates: [Track]) async -> LyricsResult? { nil }
    func lyricsOptions(candidates: [Track]) async -> [LyricsOption] { [] }
    func fetchLyrics(for track: Track, candidates: [Track]) async -> LyricsResult? {
        log.recordFetch(.init(track: track, candidates: candidates))
        return lyrics
    }
    func lyricsChoices(for track: Track, candidates: [Track]) async -> LyricsChoices { choices }
    func select(_ option: LyricsOption, for track: Track) async -> Bool {
        log.recordSelect(.init(option: option, track: track))
        return stores
    }
    func resetSelection(for track: Track) async -> Bool {
        log.recordReset(track)
        return stores
    }
}

private final class LockedLog: Sendable {
    private struct State {
        var fetched: [RecordingRepository.Fetch] = []
        var selected: [RecordingRepository.Select] = []
        var reset: [Track] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var fetched: [RecordingRepository.Fetch] { state.withLock { $0.fetched } }
    var selected: [RecordingRepository.Select] { state.withLock { $0.selected } }
    var reset: [Track] { state.withLock { $0.reset } }
    func recordFetch(_ fetch: RecordingRepository.Fetch) { state.withLock { $0.fetched.append(fetch) } }
    func recordSelect(_ select: RecordingRepository.Select) { state.withLock { $0.selected.append(select) } }
    func recordReset(_ track: Track) { state.withLock { $0.reset.append(track) } }
}
