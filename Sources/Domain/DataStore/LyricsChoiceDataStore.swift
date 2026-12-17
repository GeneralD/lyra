import Dependencies

// What a person picked for a track, keyed by the title and artist the media source
// reported — not by any normalized form, which the resolution can change between
// releases while the track itself stays the same. The whole result is kept, so a pick
// outlives the cache row it was made from.
public protocol LyricsChoiceDataStore: Sendable {
    func read(title: String, artist: String) async -> LyricsResult?
    func write(title: String, artist: String, result: LyricsResult) async throws
    func delete(title: String, artist: String) async throws
}

public enum LyricsChoiceDataStoreKey: TestDependencyKey {
    public static let testValue: any LyricsChoiceDataStore = UnimplementedLyricsChoiceDataStore()
}

extension DependencyValues {
    public var lyricsChoiceStore: any LyricsChoiceDataStore {
        get { self[LyricsChoiceDataStoreKey.self] }
        set { self[LyricsChoiceDataStoreKey.self] = newValue }
    }
}

private struct UnimplementedLyricsChoiceDataStore: LyricsChoiceDataStore {
    func read(title: String, artist: String) async -> LyricsResult? { nil }
    func write(title: String, artist: String, result: LyricsResult) async throws {}
    func delete(title: String, artist: String) async throws {}
}
