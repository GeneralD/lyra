import Files
import Foundation
import GRDB
import Testing

@testable import SQLiteDataStore

@Suite("DatabaseManager migrations")
struct DatabaseManagerMigrationTests {
    @Test("in-memory database creates all required tables")
    func allTablesCreated() throws {
        let db = try DatabaseManager(inMemory: true)
        let tables = try db.dbQueue.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")
        }
        #expect(tables.contains("lrclib_tracks"))
        #expect(tables.contains("lyrics_lookup"))
        #expect(tables.contains("musicbrainz_cache"))
        #expect(tables.contains("ai_metadata_cache"))
        #expect(tables.contains("wallpaper_cache"))
        #expect(tables.contains("lyrics_choice"))
    }

    @Test("lyrics_lookup has unique constraint on title+artist")
    func lyricsLookupUnique() throws {
        let db = try DatabaseManager(inMemory: true)
        try db.dbQueue.write { db in
            // Insert a track first
            try db.execute(
                sql: "INSERT INTO lrclib_tracks (id, track_name) VALUES (1, 'Song')"
            )
            try db.execute(
                sql: "INSERT INTO lyrics_lookup (title, artist, lrclib_id) VALUES ('Song', 'Artist', 1)"
            )
            // Duplicate should fail
            #expect(throws: (any Error).self) {
                try db.execute(
                    sql:
                        "INSERT INTO lyrics_lookup (title, artist, lrclib_id) VALUES ('Song', 'Artist', 1)"
                )
            }
        }
    }

    @Test("musicbrainz_cache accepts multiple rows per query key — v5 stores every candidate recording")
    func musicbrainzAllowsMultipleCandidatesPerQuery() throws {
        let db = try DatabaseManager(inMemory: true)
        try db.dbQueue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO musicbrainz_cache
                    (query_title, query_artist, resolved_title, resolved_artist, musicbrainz_id)
                    VALUES ('Song', 'Artist', 'Song', 'Artist', 'id1')
                    """
            )
            // v5 dropped the old UNIQUE(query_title, query_artist) constraint: the lyrics
            // flow can cache a hit under any MusicBrainz candidate, so the cache must hold
            // the full candidate set (one row each) for a query.
            try db.execute(
                sql: """
                    INSERT INTO musicbrainz_cache
                    (query_title, query_artist, resolved_title, resolved_artist, musicbrainz_id)
                    VALUES ('Song', 'Artist', 'Song2', 'Artist2', 'id2')
                    """
            )
            let count = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM musicbrainz_cache WHERE query_title = 'Song' AND query_artist = 'Artist'")
            #expect(count == 2)
        }
    }

    @Test("wallpaper_cache uses url as primary key")
    func wallpaperPrimaryKey() throws {
        let db = try DatabaseManager(inMemory: true)
        try db.dbQueue.write { db in
            try db.execute(
                sql:
                    "INSERT INTO wallpaper_cache (url, content_hash, file_ext) VALUES ('https://a.com', 'hash1', 'mp4')"
            )
            #expect(throws: (any Error).self) {
                try db.execute(
                    sql:
                        "INSERT INTO wallpaper_cache (url, content_hash, file_ext) VALUES ('https://a.com', 'hash2', 'mp4')"
                )
            }
        }
    }

    @Test("file-based init creates database at custom path")
    func fileBased() throws {
        let tmp = try Folder.temporary.createSubfolder(named: UUID().uuidString)
        defer { try? tmp.delete() }

        let db = try DatabaseManager(cacheFolder: tmp)
        let tables = try db.dbQueue.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")
        }
        #expect(tables.contains("lrclib_tracks"))
        #expect(tables.contains("wallpaper_cache"))
        #expect(tmp.containsFile(named: "database"))
    }

    @Test("migrations are idempotent — running on same DB twice does not error")
    func idempotent() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let queue = try DatabaseQueue(path: tmp.path)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("stub") { _ in }
        try migrator.migrate(queue)
        // Second run on same DB should not error
        try migrator.migrate(queue)
    }
}
