import Dependencies
import Domain
import Foundation
import LyricsUseCase
import Testing
import os

@testable import TrackHandler

@Suite("TrackHandlerImpl")
struct TrackHandlerImplTests {
    // MARK: - No Track Playing

    @Suite("no track playing")
    struct NoTrack {
        @Test("returns empty info when fetchNowPlaying returns nil")
        func nilNowPlaying() async {
            let info = await fetchWith(nowPlaying: nil)
            #expect(info.title == nil)
            #expect(info.artist == nil)
        }

        @Test("returns empty info when title is nil")
        func nilTitle() async {
            let info = await fetchWith(nowPlaying: .stub(title: nil, artist: "Artist"))
            #expect(info.title == nil)
        }

        @Test("returns empty info when artist is nil")
        func nilArtist() async {
            let info = await fetchWith(nowPlaying: .stub(title: "Song", artist: nil))
            #expect(info.title == nil)
        }
    }

    // MARK: - Default Query (no flags)

    @Suite("default query — no resolve, no lyrics")
    struct DefaultQuery {
        @Test("returns raw title and artist")
        func rawData() async {
            let info = await fetchWith(
                nowPlaying: .stub(title: "Raw Title", artist: "Raw Artist")
            )
            #expect(info.title == "Raw Title")
            #expect(info.artist == "Raw Artist")
        }

        @Test("includes duration and elapsed")
        func durationAndElapsed() async {
            let info = await fetchWith(
                nowPlaying: .stub(title: "Song", artist: "Artist", duration: 240, elapsed: 60)
            )
            #expect(info.duration == 240)
            #expect(info.elapsedTime != nil)
        }

        @Test("passes through the now-playing app pid (#23)")
        func pidPassthrough() async {
            let info = await fetchWith(
                nowPlaying: .stub(title: "Song", artist: "Artist", pid: 4242)
            )
            #expect(info.pid == 4242)
        }

        @Test("does not call metadataUseCase")
        func noMetadata() async {
            let called = CallTracker()
            let info = await fetchWith(
                nowPlaying: .stub(title: "Song", artist: "Artist"),
                metadataHandler: { _ in
                    called.call()
                    return []
                }
            )
            #expect(info.title == "Song")
            #expect(!called.wasCalled)
        }
    }

    // MARK: - Resolve Flag

    @Suite("resolve flag")
    struct ResolveFlag {
        @Test("uses resolved metadata when candidates found")
        func resolved() async {
            let info = await fetchWith(
                nowPlaying: .stub(title: "Raw", artist: "Raw"),
                query: TrackQuery(resolve: true),
                metadataHandler: { _ in [Track(title: "Resolved", artist: "Resolved Artist", duration: nil)] }
            )
            #expect(info.title == "Resolved")
            #expect(info.artist == "Resolved Artist")
        }

        @Test("falls back to raw when no candidates")
        func noCandidates() async {
            let info = await fetchWith(
                nowPlaying: .stub(title: "Raw", artist: "Raw"),
                query: TrackQuery(resolve: true),
                metadataHandler: { _ in [] }
            )
            #expect(info.title == "Raw")
            #expect(info.artist == "Raw")
        }
    }

    // MARK: - Lyrics Flag

    @Suite("lyrics flag")
    struct LyricsFlag {
        @Test("lyrics flag implies resolve")
        func impliesResolve() async {
            let called = CallTracker()
            _ = await fetchWith(
                nowPlaying: .stub(title: "Song", artist: "Artist"),
                query: TrackQuery(lyrics: true),
                metadataHandler: { _ in
                    called.call()
                    return []
                }
            )
            #expect(called.wasCalled)
        }

        @Test("includes plain lyrics from result")
        func plainLyrics() async {
            let info = await fetchWith(
                nowPlaying: .stub(title: "Song", artist: "Artist"),
                query: TrackQuery(lyrics: true),
                lyricsHandler: { _ in LyricsResult(plainLyrics: "La la la") }
            )
            #expect(info.lyrics == "La la la")
        }

        @Test("uses trackName from lyrics result over raw title")
        func lyricsTrackName() async {
            let info = await fetchWith(
                nowPlaying: .stub(title: "Raw", artist: "Raw"),
                query: TrackQuery(lyrics: true),
                lyricsHandler: { _ in LyricsResult(trackName: "Lyrics Title", artistName: "Lyrics Artist") }
            )
            #expect(info.title == "Lyrics Title")
            #expect(info.artist == "Lyrics Artist")
        }

        @Test("includes synced lyrics lines when available")
        func syncedLyrics() async {
            let synced = "[00:05.00] Line A\n[00:10.00] Line B"
            let info = await fetchWith(
                nowPlaying: .stub(title: "Song", artist: "Artist", elapsed: 7),
                query: TrackQuery(lyrics: true),
                lyricsHandler: { _ in LyricsResult(syncedLyrics: synced) }
            )
            #expect(info.syncedLyrics?.count == 2)
            #expect(info.currentLyric == "Line A")
        }

        @Test("passes through the now-playing app pid on the lyrics path (#23)")
        func pidPassthrough() async {
            let info = await fetchWith(
                nowPlaying: .stub(title: "Song", artist: "Artist", pid: 4242),
                query: TrackQuery(lyrics: true)
            )
            #expect(info.pid == 4242)
        }

        @Test("includes album name from lyrics result")
        func albumName() async {
            let info = await fetchWith(
                nowPlaying: .stub(title: "Song", artist: "Artist"),
                query: TrackQuery(lyrics: true),
                lyricsHandler: { _ in LyricsResult(albumName: "Best Album") }
            )
            #expect(info.album == "Best Album")
        }

        @Test("falls back to raw title/artist, not the unvalidated candidate guess, when lyrics are not found")
        func fallsBackToRawWhenLyricsNotFound() async {
            let info = await fetchWith(
                nowPlaying: .stub(title: "Raw Title", artist: "Raw Artist"),
                query: TrackQuery(lyrics: true),
                metadataHandler: { _ in [Track(title: "Wrong Guess", artist: "Wrong Artist", duration: nil)] },
                lyricsHandler: { _ in LyricsResult() }
            )
            #expect(info.title == "Raw Title")
            #expect(info.artist == "Raw Artist")
        }

        @Test("empty lyrics trackName/artistName fall back to raw title/artist, not blank display")
        func emptyLyricsMetadataFallsBackToRaw() async {
            let info = await fetchWith(
                nowPlaying: .stub(title: "Raw Title", artist: "Raw Artist"),
                query: TrackQuery(lyrics: true),
                lyricsHandler: { _ in LyricsResult(trackName: "", artistName: "", plainLyrics: "La la la") }
            )
            #expect(info.title == "Raw Title")
            #expect(info.artist == "Raw Artist")
            #expect(info.lyrics == "La la la")
        }

        @Test("resolve + lyrics passes resolved candidates to lyrics search")
        func resolveAndLyrics() async {
            let tracker = CandidateTracker()
            let info = await fetchWith(
                nowPlaying: .stub(title: "Raw", artist: "Raw"),
                query: TrackQuery(resolve: true, lyrics: true),
                metadataHandler: { _ in [Track(title: "Resolved", artist: "Resolved", duration: nil)] },
                lyricsHandler: { candidates in
                    tracker.record(candidates)
                    return LyricsResult(plainLyrics: "Found lyrics")
                }
            )
            #expect(info.lyrics == "Found lyrics")
            #expect(tracker.captured?.first?.title == "Resolved")
        }

        @Test("shows the lyrics a person picked for the track as the media source reported it (#423)")
        func pickedLyrics() async {
            let info = await withDependencies {
                $0.playbackUseCase = StubPlaybackUseCase(nowPlaying: .stub(title: "Raw", artist: "Raw Channel"))
                $0.metadataUseCase = StubMetadataUseCase(handler: { _ in [Track(title: "Resolved", artist: "Resolved")] })
                $0.lyricsUseCase = PickedLyricsUseCase(
                    pickedFor: Track(title: "Raw", artist: "Raw Channel"),
                    pick: LyricsResult(trackName: "Picked", plainLyrics: "my pick"))
            } operation: {
                await TrackHandlerImpl().fetchInfo(query: TrackQuery(resolve: true, lyrics: true))
            }
            #expect(info.lyrics == "my pick")
            #expect(info.title == "Picked")
        }
    }
}

// MARK: - Helpers

private final class CallTracker: Sendable {
    private let _called = OSAllocatedUnfairLock(initialState: false)
    var wasCalled: Bool { _called.withLock { $0 } }
    func call() { _called.withLock { $0 = true } }
}

private final class CandidateTracker: Sendable {
    private let _captured = OSAllocatedUnfairLock<[Track]?>(initialState: nil)
    var captured: [Track]? { _captured.withLock { $0 } }
    func record(_ candidates: [Track]) { _captured.withLock { $0 = candidates } }
}

private func fetchWith(
    nowPlaying: NowPlaying?,
    query: TrackQuery = TrackQuery(),
    metadataHandler: @escaping @Sendable (Track) async -> [Track] = { _ in [] },
    lyricsHandler: @escaping @Sendable ([Track]) async -> LyricsResult = { _ in LyricsResult() }
) async -> NowPlayingInfo {
    await withDependencies {
        $0.playbackUseCase = StubPlaybackUseCase(nowPlaying: nowPlaying)
        $0.metadataUseCase = StubMetadataUseCase(handler: metadataHandler)
        $0.lyricsUseCase = StubLyricsUseCase(handler: lyricsHandler)
    } operation: {
        await TrackHandlerImpl().fetchInfo(query: query)
    }
}

private struct StubPlaybackUseCase: PlaybackUseCase {
    let nowPlaying: NowPlaying?
    func fetchNowPlaying() async -> NowPlaying? { nowPlaying }
    func observeNowPlaying() -> AsyncStream<NowPlaying?> { AsyncStream { $0.finish() } }
    func elapsedTime(for np: NowPlaying) -> TimeInterval? { np.rawElapsed }
}

private struct StubMetadataUseCase: MetadataUseCase {
    let handler: @Sendable (Track) async -> [Track]
    func resolve(track: Track) async -> Track? { await handler(track).first }
    func resolveCandidates(track: Track) async -> [Track] { await handler(track) }
    func isAIMetadataCached(track: Track) async -> Bool { false }
}

private struct StubLyricsUseCase: LyricsUseCase {
    let handler: @Sendable ([Track]) async -> LyricsResult
    func fetchLyrics(track: Track) async -> LyricsResult { await handler([track]) }
    func fetchLyrics(candidates: [Track]) async -> LyricsResult { await handler(candidates) }
    func parseLyricsContent(from result: LyricsResult?) -> LyricsContent? {
        LyricsUseCaseImpl().parseLyricsContent(from: result)
    }
}

extension NowPlaying {
    fileprivate static func stub(
        title: String? = nil,
        artist: String? = nil,
        duration: TimeInterval? = nil,
        elapsed: TimeInterval? = nil,
        pid: Int? = nil
    ) -> NowPlaying {
        NowPlaying(
            title: title, artist: artist, artworkData: nil,
            duration: duration, rawElapsed: elapsed,
            playbackRate: 1.0, timestamp: nil, pid: pid
        )
    }
}

private struct PickedLyricsUseCase: LyricsUseCase {
    let pickedFor: Track
    let pick: LyricsResult
    func fetchLyrics(track: Track) async -> LyricsResult { .empty }
    func fetchLyrics(candidates: [Track]) async -> LyricsResult { LyricsResult(plainLyrics: "automatic") }
    func fetchLyrics(for track: Track, candidates: [Track]) async -> LyricsResult {
        track == pickedFor ? pick : await fetchLyrics(candidates: candidates)
    }
    func parseLyricsContent(from result: LyricsResult?) -> LyricsContent? { nil }
}
