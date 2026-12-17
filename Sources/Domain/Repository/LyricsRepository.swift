import Dependencies

public protocol LyricsRepository: Sendable {
    func fetchLyrics(track: Track) async -> LyricsResult?
    func fetchLyrics(candidates: [Track]) async -> LyricsResult?

    // Every result a person could choose for these candidates, best first. The head is
    // what `fetchLyrics(candidates:)` would return, so the automatic pick is always the
    // first option; the rest are what that resolution dropped. Unlike `fetchLyrics` this
    // does not stop at the first hit, so it costs a full probe of every candidate — call
    // it on a person's request, not on every track change.
    func lyricsOptions(candidates: [Track]) async -> [LyricsOption]
}

public enum LyricsRepositoryKey: TestDependencyKey {
    public static let testValue: any LyricsRepository = UnimplementedLyricsRepository()
}

extension DependencyValues {
    public var lyricsRepository: any LyricsRepository {
        get { self[LyricsRepositoryKey.self] }
        set { self[LyricsRepositoryKey.self] = newValue }
    }
}

private struct UnimplementedLyricsRepository: LyricsRepository {
    func fetchLyrics(track: Track) async -> LyricsResult? { nil }
    func fetchLyrics(candidates: [Track]) async -> LyricsResult? { nil }
    func lyricsOptions(candidates: [Track]) async -> [LyricsOption] { [] }
}
