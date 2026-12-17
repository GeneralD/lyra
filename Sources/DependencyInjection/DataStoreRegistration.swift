import Dependencies
import Domain
import SQLiteDataStore

private enum SharedDatabaseManager {
    static let instance: DatabaseManager? = try? DatabaseManager()
}

extension LLMMetadataDataStoreKey: DependencyKey {
    public static let liveValue: any MetadataDataStore<Track> = {
        guard let db = SharedDatabaseManager.instance else { return NoopCache() }
        return GRDBLLMMetadataDataStore(dbManager: db)
    }()
}

extension LyricsDataStoreKey: DependencyKey {
    public static let liveValue: any LyricsDataStore = {
        guard let db = SharedDatabaseManager.instance else { return NoopLyricsDataStore() }
        return GRDBLyricsDataStore(dbManager: db)
    }()
}

extension LyricsChoiceDataStoreKey: DependencyKey {
    public static let liveValue: any LyricsChoiceDataStore = {
        guard let db = SharedDatabaseManager.instance else { return NoopLyricsChoiceDataStore() }
        return GRDBLyricsChoiceDataStore(dbManager: db)
    }()
}

extension MusicBrainzMetadataDataStoreKey: DependencyKey {
    public static let liveValue: any MetadataDataStore<[MusicBrainzMetadata]> = {
        guard let db = SharedDatabaseManager.instance else { return NoopCache() }
        return GRDBMetadataDataStore(dbManager: db)
    }()
}

extension WallpaperCacheStoreKey: DependencyKey {
    public static let liveValue: any WallpaperCacheStore = {
        guard let db = SharedDatabaseManager.instance else { return NoopWallpaperCache() }
        return GRDBWallpaperCacheStore(dbManager: db)
    }()
}

// MARK: - Noop fallbacks

private struct NoopCache<Value: Sendable>: MetadataDataStore {
    func read(title: String, artist: String) async -> Value? { nil }
    func write(title: String, artist: String, value: Value) async throws {}
}

private struct NoopLyricsDataStore: LyricsDataStore {
    func read(title: String, artist: String) async -> LyricsResult? { nil }
    func write(title: String, artist: String, result: LyricsResult) async throws {}
}

// A pick that cannot be saved must say so: the repository turns a thrown error into
// `false`, and the interactor then leaves the screen alone instead of showing lyrics the
// next lookup would replace.
private struct ChoiceStoreUnavailable: Error {}

private struct NoopLyricsChoiceDataStore: LyricsChoiceDataStore {
    func read(title: String, artist: String) async -> LyricsResult? { nil }
    func write(title: String, artist: String, result: LyricsResult) async throws { throw ChoiceStoreUnavailable() }
    func delete(title: String, artist: String) async throws { throw ChoiceStoreUnavailable() }
}

private struct NoopWallpaperCache: WallpaperCacheStore {
    func read(url: String) async -> WallpaperCacheEntry? { nil }
    func write(url: String, contentHash: String, fileExt: String) async throws {}
}
