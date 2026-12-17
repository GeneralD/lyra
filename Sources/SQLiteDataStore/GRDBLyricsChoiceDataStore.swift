import Domain
import GRDB

public struct GRDBLyricsChoiceDataStore: LyricsChoiceDataStore {
    private let dbManager: DatabaseManager

    public init(dbManager: DatabaseManager) {
        self.dbManager = dbManager
    }

    public func read(title: String, artist: String) async -> LyricsResult? {
        try? await dbManager.dbQueue.read { db in
            try LyricsChoiceRecord
                .filter(Column("raw_title") == title && Column("raw_artist") == artist)
                .fetchOne(db)?
                .toLyricsResult()
        }
    }

    public func write(title: String, artist: String, result: LyricsResult) async throws {
        try await dbManager.dbQueue.write { db in
            try LyricsChoiceRecord(title: title, artist: artist, result: result)
                .save(db, onConflict: .replace)
        }
    }

    public func delete(title: String, artist: String) async throws {
        try await dbManager.dbQueue.write { db in
            _ =
                try LyricsChoiceRecord
                .filter(Column("raw_title") == title && Column("raw_artist") == artist)
                .deleteAll(db)
        }
    }
}

extension GRDBLyricsChoiceDataStore: Sendable {}
