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

    // The three below work on a person's pick for `track`, the title and artist as the
    // media source reported them. A pick outranks everything automatic resolution knows.

    // What `track` should show: the person's pick if there is one, else what
    // `fetchLyrics(candidates:)` returns.
    func fetchLyrics(for track: Track, candidates: [Track]) async -> LyricsResult?
    // The options of `lyricsOptions(candidates:)` and which of them is the person's pick.
    func lyricsChoices(for track: Track, candidates: [Track]) async -> LyricsChoices
    // Remembers `option` as the pick for `track`; `false` when it could not be stored.
    func select(_ option: LyricsOption, for track: Track) async -> Bool
    // Forgets the pick, so automatic resolution decides again; `false` when it could not
    // be removed.
    func resetSelection(for track: Track) async -> Bool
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
    func fetchLyrics(for track: Track, candidates: [Track]) async -> LyricsResult? { nil }
    func lyricsChoices(for track: Track, candidates: [Track]) async -> LyricsChoices { LyricsChoices(options: []) }
    func select(_ option: LyricsOption, for track: Track) async -> Bool { false }
    func resetSelection(for track: Track) async -> Bool { false }
}
