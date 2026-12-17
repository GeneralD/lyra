import Dependencies
import Foundation

public protocol LyricsUseCase: Sendable {
    func fetchLyrics(track: Track) async -> LyricsResult
    func fetchLyrics(candidates: [Track]) async -> LyricsResult
    func parseLyricsContent(from result: LyricsResult?) -> LyricsContent?

    // A person's pick for `track` (as the media source reported it) outranks automatic
    // resolution; see `LyricsRepository`.
    func fetchLyrics(for track: Track, candidates: [Track]) async -> LyricsResult
    func lyricsChoices(for track: Track, candidates: [Track]) async -> LyricsChoices
    func select(_ option: LyricsOption, for track: Track) async -> Bool
    func resetSelection(for track: Track) async -> Bool
}

// A use case with no store for picks has none to honour: it resolves automatically, lists
// nothing to choose from, and cannot remember a choice. Implementations that do keep
// picks override all four.
extension LyricsUseCase {
    public func fetchLyrics(for track: Track, candidates: [Track]) async -> LyricsResult {
        await fetchLyrics(candidates: candidates)
    }
    public func lyricsChoices(for track: Track, candidates: [Track]) async -> LyricsChoices {
        LyricsChoices(options: [])
    }
    public func select(_ option: LyricsOption, for track: Track) async -> Bool { false }
    public func resetSelection(for track: Track) async -> Bool { false }
}

public enum LyricsUseCaseKey: TestDependencyKey {
    public static let testValue: any LyricsUseCase = UnimplementedLyricsUseCase()
}

extension DependencyValues {
    public var lyricsUseCase: any LyricsUseCase {
        get { self[LyricsUseCaseKey.self] }
        set { self[LyricsUseCaseKey.self] = newValue }
    }
}

private struct UnimplementedLyricsUseCase: LyricsUseCase {
    func fetchLyrics(track: Track) async -> LyricsResult { .empty }
    func fetchLyrics(candidates: [Track]) async -> LyricsResult { .empty }
    func parseLyricsContent(from result: LyricsResult?) -> LyricsContent? { nil }
}
