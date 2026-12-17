import Testing

@testable import Domain
@testable import SQLiteDataStore

@Suite("GRDBLyricsChoiceDataStore")
struct GRDBLyricsChoiceDataStoreTests {
    private func makeStores() throws -> (choices: GRDBLyricsChoiceDataStore, cache: GRDBLyricsDataStore) {
        let db = try DatabaseManager(inMemory: true)
        return (GRDBLyricsChoiceDataStore(dbManager: db), GRDBLyricsDataStore(dbManager: db))
    }

    private let picked = LyricsResult(
        id: 42, trackName: "Song", artistName: "Artist", albumName: "Album", duration: 240,
        instrumental: false, plainLyrics: "words", syncedLyrics: "[00:01.00] words")

    @Test("a pick is read back whole")
    func roundTrip() async throws {
        let (choices, _) = try makeStores()
        try await choices.write(title: "Raw", artist: "Raw Artist", result: picked)
        #expect(await choices.read(title: "Raw", artist: "Raw Artist") == picked)
    }

    @Test("a script result without an id is kept without one")
    func idlessResult() async throws {
        let (choices, _) = try makeStores()
        let scripted = LyricsResult(trackName: "Song", plainLyrics: "words")
        try await choices.write(title: "Raw", artist: "Raw Artist", result: scripted)
        #expect(await choices.read(title: "Raw", artist: "Raw Artist") == scripted)
    }

    @Test("nothing is read for a track that was never picked")
    func missing() async throws {
        let (choices, _) = try makeStores()
        #expect(await choices.read(title: "Raw", artist: "Raw Artist") == nil)
    }

    @Test("title and artist both identify the track")
    func keyedByBoth() async throws {
        let (choices, _) = try makeStores()
        try await choices.write(title: "Raw", artist: "Raw Artist", result: picked)
        #expect(await choices.read(title: "Raw", artist: "Someone Else") == nil)
        #expect(await choices.read(title: "Other", artist: "Raw Artist") == nil)
    }

    @Test("a second pick for the same track replaces the first")
    func replaces() async throws {
        let (choices, _) = try makeStores()
        try await choices.write(title: "Raw", artist: "Raw Artist", result: picked)
        let second = LyricsResult(id: 7, trackName: "Other", plainLyrics: "else")
        try await choices.write(title: "Raw", artist: "Raw Artist", result: second)
        #expect(await choices.read(title: "Raw", artist: "Raw Artist") == second)
    }

    @Test("deleting forgets the pick and leaves other tracks' picks alone")
    func deletes() async throws {
        let (choices, _) = try makeStores()
        try await choices.write(title: "Raw", artist: "Raw Artist", result: picked)
        try await choices.write(title: "Kept", artist: "Raw Artist", result: picked)
        try await choices.delete(title: "Raw", artist: "Raw Artist")
        #expect(await choices.read(title: "Raw", artist: "Raw Artist") == nil)
        #expect(await choices.read(title: "Kept", artist: "Raw Artist") == picked)
    }

    @Test("deleting a track that was never picked is not an error")
    func deleteMissing() async throws {
        let (choices, _) = try makeStores()
        try await choices.delete(title: "Nothing", artist: "Nobody")
    }

    @Test("a pick survives the cache row it was made from being replaced")
    func survivesCacheReplacement() async throws {
        let (choices, cache) = try makeStores()
        try await cache.write(title: "song", artist: "artist", result: picked)
        try await choices.write(title: "Raw", artist: "Raw Artist", result: picked)
        // The cache replaces a row when the same LRCLIB id is fetched again.
        let refetched = LyricsResult(id: 42, trackName: "Song", plainLyrics: "new text")
        try await cache.write(title: "other title", artist: "artist", result: refetched)
        #expect(await choices.read(title: "Raw", artist: "Raw Artist") == picked)
    }
}
