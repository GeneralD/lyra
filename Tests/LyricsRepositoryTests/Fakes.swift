import Domain
import Foundation
import os

enum Fakes {
    static func row(
        _ id: Int?, _ title: String, artist: String? = "Artist", plain: String? = nil, synced: String? = nil,
        duration: Double? = nil
    ) -> LyricsResult {
        LyricsResult(
            id: id, trackName: title, artistName: artist, duration: duration, plainLyrics: plain, syncedLyrics: synced)
    }

    final class Cache: LyricsDataStore, @unchecked Sendable {
        private let stored: [String: LyricsResult]
        private let written = OSAllocatedUnfairLock(initialState: 0)

        init(stored: [String: LyricsResult] = [:]) { self.stored = stored }

        var writes: Int { written.withLock { $0 } }

        func read(title: String, artist: String) async -> LyricsResult? { stored["\(title)|\(artist)"] }
        func write(title: String, artist: String, result: LyricsResult) async throws {
            written.withLock { $0 += 1 }
        }
    }

    // The live store's observable behaviour: a written row is read back, and a result
    // with no LRCLIB id is kept under a synthetic negative one (GRDBLyricsDataStore).
    final class StoringCache: LyricsDataStore, @unchecked Sendable {
        private let rows = OSAllocatedUnfairLock(initialState: [String: LyricsResult]())

        func read(title: String, artist: String) async -> LyricsResult? {
            rows.withLock { $0["\(title)|\(artist)"] }
        }
        func write(title: String, artist: String, result: LyricsResult) async throws {
            let stored = LyricsResult(
                id: result.id ?? -abs(("\(title)|\(artist)").hashValue | 1),
                trackName: result.trackName, artistName: result.artistName, albumName: result.albumName,
                duration: result.duration, instrumental: result.instrumental,
                plainLyrics: result.plainLyrics, syncedLyrics: result.syncedLyrics)
            rows.withLock { $0["\(title)|\(artist)"] = stored }
        }
    }

    // Keyed the way the live source is asked: `get` by title, the structured index by the
    // title alone, the free-text index by `"<title> <artist>"`.
    struct LRCLib: LyricsDataSource {
        var exact: [String: LyricsResult] = [:]
        var structured: [String: [LyricsResult]] = [:]
        var free: [String: [LyricsResult]] = [:]
        // Titles whose exact lookup parks until cancelled-or-a-while, so a later
        // candidate's request finishes first.
        var slowTitles: Set<String> = []

        func get(title: String, artist: String, duration: TimeInterval?) async -> LyricsResult? {
            if slowTitles.contains(title) { try? await Task.sleep(for: .milliseconds(150)) }
            return exact[title]
        }
        func search(query: String) async -> [LyricsResult]? { free[query] }
        func search(trackName: String) async -> [LyricsResult]? { structured[trackName] }
    }

    final class Script: LyricsDataSource, @unchecked Sendable {
        private let byTitle: [String: [LabeledLyricsResult]]
        private let count = OSAllocatedUnfairLock(initialState: 0)

        init(byTitle: [String: [LabeledLyricsResult]] = [:]) { self.byTitle = byTitle }

        var calls: Int { count.withLock { $0 } }

        func get(title: String, artist: String, duration: TimeInterval?) async -> LyricsResult? {
            await getAll(title: title, artist: artist, duration: duration).first?.result
        }
        func getAll(title: String, artist: String, duration: TimeInterval?) async -> [LabeledLyricsResult] {
            count.withLock { $0 += 1 }
            return byTitle[title] ?? []
        }
        func search(query: String) async -> [LyricsResult]? { nil }
        func search(trackName: String) async -> [LyricsResult]? { nil }
    }

    // The live store's observable behaviour for picks (GRDBLyricsChoiceDataStore): a pick
    // is kept whole under the raw title and artist, a second write replaces it, and
    // deleting what is not there is not an error. `failing` makes every write and delete
    // throw, as a full disk or a locked database would.
    final class ChoiceStore: LyricsChoiceDataStore, @unchecked Sendable {
        struct Failure: Error {}
        private let rows: OSAllocatedUnfairLock<[String: LyricsResult]>
        private let failing: Bool

        init(stored: [String: LyricsResult] = [:], failing: Bool = false) {
            rows = OSAllocatedUnfairLock(initialState: stored)
            self.failing = failing
        }

        var all: [String: LyricsResult] { rows.withLock { $0 } }

        func read(title: String, artist: String) async -> LyricsResult? {
            rows.withLock { $0["\(title)|\(artist)"] }
        }
        func write(title: String, artist: String, result: LyricsResult) async throws {
            guard !failing else { throw Failure() }
            rows.withLock { $0["\(title)|\(artist)"] = result }
        }
        func delete(title: String, artist: String) async throws {
            guard !failing else { throw Failure() }
            rows.withLock { _ = $0.removeValue(forKey: "\(title)|\(artist)") }
        }
    }
}
