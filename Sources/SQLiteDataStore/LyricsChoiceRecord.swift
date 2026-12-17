import Domain
import GRDB

// A person's pick, stored whole. It does not reference `lrclib_tracks`: that table is a
// cache whose rows are replaced whenever the same LRCLIB id is fetched again, and a
// foreign key would let that replacement delete the pick with it.
struct LyricsChoiceRecord {
    var id: Int64?
    let rawTitle: String
    let rawArtist: String
    let lrclibId: Int?
    let trackName: String?
    let artistName: String?
    let albumName: String?
    let duration: Double?
    let instrumental: Bool?
    let plainLyrics: String?
    let syncedLyrics: String?

    enum CodingKeys: String, CodingKey {
        case id
        case rawTitle = "raw_title"
        case rawArtist = "raw_artist"
        case lrclibId = "lrclib_id"
        case trackName = "track_name"
        case artistName = "artist_name"
        case albumName = "album_name"
        case duration, instrumental
        case plainLyrics = "plain_lyrics"
        case syncedLyrics = "synced_lyrics"
    }
}

extension LyricsChoiceRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "lyrics_choice"
}

extension LyricsChoiceRecord {
    init(title: String, artist: String, result: LyricsResult) {
        self.init(
            id: nil,
            rawTitle: title,
            rawArtist: artist,
            lrclibId: result.id,
            trackName: result.trackName,
            artistName: result.artistName,
            albumName: result.albumName,
            duration: result.duration,
            instrumental: result.instrumental,
            plainLyrics: result.plainLyrics,
            syncedLyrics: result.syncedLyrics
        )
    }

    func toLyricsResult() -> LyricsResult {
        LyricsResult(
            id: lrclibId,
            trackName: trackName,
            artistName: artistName,
            albumName: albumName,
            duration: duration,
            instrumental: instrumental,
            plainLyrics: plainLyrics,
            syncedLyrics: syncedLyrics
        )
    }
}
