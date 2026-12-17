import Dependencies
import Domain
import Foundation
import Testing
import os

@testable import LyricsRepository

// `lyricsOptions(candidates:)` offers a person every result automatic resolution knew
// about. Its one hard promise is that the head is the automatic pick, so most of these
// tests state a scenario once and check both answers against the same fakes.
@Suite("LyricsRepository lyricsOptions")
struct LyricsOptionsTests {
    private static let artist = "Artist"

    private func repository(
        cache: any LyricsDataStore = Fakes.Cache(),
        lrclib: Fakes.LRCLib = .init(),
        script: Fakes.Script = .init()
    ) -> LyricsRepositoryImpl {
        withDependencies {
            $0.lyricsCache = cache
            $0.lyricsDataSource = lrclib
            $0.customScriptLyricsDataSource = script
        } operation: {
            LyricsRepositoryImpl()
        }
    }

    // The automatic pick as the caller of `fetchLyrics` sees it, against the option the
    // menu would put first, with the one allowed difference applied: automatic
    // resolution strips synced timings that may drift, a chosen option keeps them.
    private func expectHeadIsAutomaticPick(
        _ repo: LyricsRepositoryImpl, candidates: [Track], sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let automatic = await repo.fetchLyrics(candidates: candidates)
        let head = await repo.lyricsOptions(candidates: candidates).first
        let headAsAutomatic = head.map { $0.timingMayDrift ? $0.result.withoutSyncedLyrics() : $0.result }
        #expect(headAsAutomatic == automatic, sourceLocation: sourceLocation)
    }

    // MARK: - Shape

    @Test("no candidates, no options")
    func emptyCandidates() async {
        #expect(await repository().lyricsOptions(candidates: []).isEmpty)
    }

    @Test("nothing found anywhere is an empty list, not an error")
    func nothingFound() async {
        let options = await repository().lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist)])
        #expect(options.isEmpty)
    }

    // MARK: - The head is the automatic pick

    @Test("an exact LRCLIB match is both the automatic pick and the first option")
    func exactMatchHead() async {
        let candidates = [Track(title: "Song", artist: Self.artist, duration: 200)]
        let repo = repository(
            lrclib: .init(exact: ["Song": Fakes.row(1, "Song", plain: "exact", duration: 200)]))
        await expectHeadIsAutomaticPick(repo, candidates: candidates)
        #expect(await repo.lyricsOptions(candidates: candidates).first?.source == .lrclibExact)
    }

    @Test("with no exact match, the Tier B answer heads the list")
    func searchHead() async {
        let candidates = [Track(title: "Song", artist: Self.artist, duration: 200)]
        let repo = repository(
            lrclib: .init(structured: ["Song": [Fakes.row(2, "Song", plain: "found", duration: 200)]]))
        await expectHeadIsAutomaticPick(repo, candidates: candidates)
        #expect(await repo.lyricsOptions(candidates: candidates).first?.source == .lrclibSearch)
    }

    @Test("with nothing from LRCLIB, the script's answer heads the list")
    func scriptHead() async {
        let candidates = [Track(title: "Song", artist: Self.artist)]
        let repo = repository(
            script: .init(byTitle: ["Song": [.init(result: Fakes.row(nil, "Song", plain: "scripted"), label: "Mine")]]))
        await expectHeadIsAutomaticPick(repo, candidates: candidates)
        let head = await repo.lyricsOptions(candidates: candidates).first
        #expect(head?.source == .customScript)
        #expect(head?.label == "Mine")
    }

    @Test("a cached result heads the list and is the automatic pick")
    func cacheHead() async {
        let candidates = [Track(title: "Song", artist: Self.artist)]
        let repo = repository(
            cache: Fakes.Cache(stored: ["Song|Artist": Fakes.row(9, "Song", plain: "cached")]),
            lrclib: .init(exact: ["Song": Fakes.row(1, "Song", plain: "exact")]))
        await expectHeadIsAutomaticPick(repo, candidates: candidates)
        let options = await repo.lyricsOptions(candidates: candidates)
        #expect(options.first?.source == .cache)
        #expect(options.map(\.result.id) == [9, 1])
    }

    @Test("a cache row that no longer validates is not offered")
    func poisonedCacheSkipped() async {
        let candidates = [Track(title: "Song", artist: Self.artist)]
        let repo = repository(cache: Fakes.Cache(stored: ["Song|Artist": Fakes.row(9, "Totally Different Title", plain: "x")]))
        #expect(await repo.lyricsOptions(candidates: candidates).isEmpty)
    }

    @Test("the head matches on the free-text index too, when it names the performer the structured one does not")
    func arbitrationMatchesAutomatic() async {
        let candidates = [Track(title: "Song", artist: Self.artist, duration: 200)]
        let repo = repository(
            lrclib: .init(
                structured: ["Song": [Fakes.row(3, "Song", artist: "Someone Else", plain: "wrong band", duration: 200)]],
                free: ["Song Artist": [Fakes.row(4, "Song", artist: Self.artist, plain: "right band", duration: 200)]]))
        await expectHeadIsAutomaticPick(repo, candidates: candidates)
        #expect(await repo.lyricsOptions(candidates: candidates).first?.result.id == 4)
    }

    @Test("an artist-agreeing structured answer keeps the head even when the free-text index also agrees")
    func structuredAgreementKeepsHead() async {
        let candidates = [Track(title: "Song", artist: Self.artist, duration: 200)]
        let repo = repository(
            lrclib: .init(
                structured: ["Song": [Fakes.row(3, "Song", artist: Self.artist, plain: "structured", duration: 200)]],
                free: ["Song Artist": [Fakes.row(4, "Song", artist: Self.artist, plain: "free", duration: 200)]]))
        await expectHeadIsAutomaticPick(repo, candidates: candidates)
        #expect(await repo.lyricsOptions(candidates: candidates).map(\.result.id) == [3, 4])
    }

    @Test("a script that ranks a rejected entry first still heads with its first valid entry, as automatic does")
    func scriptFirstValidEntry() async {
        let candidates = [Track(title: "Song", artist: Self.artist)]
        let repo = repository(
            script: .init(byTitle: [
                "Song": [
                    .init(result: Fakes.row(nil, "Completely Other Song", plain: "wrong"), label: "Bad"),
                    .init(result: Fakes.row(nil, "Song", plain: "right"), label: "Good"),
                ]
            ]))
        await expectHeadIsAutomaticPick(repo, candidates: candidates)
        let options = await repo.lyricsOptions(candidates: candidates)
        #expect(options.map(\.label) == ["Good", "Bad"])
        #expect(options.map(\.verification) == [.verified, .unverified])
    }

    // MARK: - Everything else the resolution dropped

    @Test("every tier's verified results are listed in resolution order: A, then B, then C")
    func tierOrder() async {
        let candidates = [Track(title: "Song", artist: Self.artist, duration: 200)]
        let repo = repository(
            lrclib: .init(
                exact: ["Song": Fakes.row(1, "Song", plain: "a", duration: 200)],
                structured: ["Song": [Fakes.row(2, "Song", plain: "b", duration: 200)]]),
            script: .init(byTitle: ["Song": [.init(result: Fakes.row(nil, "Song", plain: "c"))]]))
        let options = await repo.lyricsOptions(candidates: candidates)
        #expect(options.map(\.source) == [.lrclibExact, .lrclibSearch, .customScript])
    }

    @Test("the same LRCLIB row found by two tiers is listed once, under the first")
    func duplicatesCollapse() async {
        let row = Fakes.row(1, "Song", plain: "same", duration: 200)
        let repo = repository(lrclib: .init(exact: ["Song": row], structured: ["Song": [row]], free: ["Song Artist": [row]]))
        let options = await repo.lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist, duration: 200)])
        #expect(options.map(\.source) == [.lrclibExact])
    }

    @Test("script results with no id are the same result when they say the same thing")
    func scriptDuplicatesCollapse() async {
        let entry = LabeledLyricsResult(result: Fakes.row(nil, "Song", plain: "same"))
        let repo = repository(script: .init(byTitle: ["Song": [entry, entry]]))
        #expect(await repo.lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist)]).count == 1)
    }

    @Test("a result the validator rejected is still offered, marked unverified, after every verified one")
    func unverifiedOffered() async {
        let repo = repository(
            lrclib: .init(
                exact: ["Song": Fakes.row(1, "Another Title Altogether", plain: "rejected")],
                structured: ["Song": [Fakes.row(2, "Song", plain: "valid", duration: 200)]]))
        let options = await repo.lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist, duration: 200)])
        #expect(options.map(\.result.id) == [2, 1])
        #expect(options.map(\.verification) == [.verified, .unverified])
    }

    @Test("a result found as unverified by one candidate and verified by another is listed as verified")
    func verifiedSightingWins() async {
        let shared = Fakes.row(7, "Song", plain: "shared", duration: 200)
        let candidates = [
            Track(title: "Totally Unrelated", artist: Self.artist, duration: 200),
            Track(title: "Song", artist: Self.artist, duration: 200),
        ]
        let repo = repository(
            lrclib: .init(exact: ["Totally Unrelated": shared, "Song": shared]))
        let options = await repo.lyricsOptions(candidates: candidates)
        #expect(options.count == 1)
        #expect(options.first?.verification == .verified)
    }

    @Test("rejected results are capped so a long LRCLIB tail does not bury the menu")
    func unverifiedCapped() async {
        func junk(_ ids: Range<Int>) -> [LyricsResult] {
            ids.map { Fakes.row($0, "Unrelated \($0)", plain: "j\($0)", duration: 200) }
        }
        let repo = repository(lrclib: .init(structured: ["Song": junk(10..<30)], free: ["Song Artist": junk(30..<50)]))
        let options = await repo.lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist, duration: 200)])
        #expect(options.count == 5)
        #expect(options.allSatisfy { $0.verification == .unverified })
    }

    @Test("search rows with no lyrics at all are not offered")
    func lyriclessRowsIgnored() async {
        let repo = repository(lrclib: .init(structured: ["Song": [LyricsResult(id: 5, trackName: "Song", instrumental: true)]]))
        #expect(await repo.lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist)]).isEmpty)
    }

    // MARK: - Timing

    @Test("timings that may drift are kept on the option and flagged, while automatic resolution strips them")
    func driftingTimingsFlagged() async {
        let candidates = [Track(title: "Song", artist: Self.artist, duration: 200)]
        // 30 s off clears the relaxed tolerance (exact title + agreeing artist) but not
        // the strict ±5 s that decides whether timings are trusted.
        let row = Fakes.row(1, "Song", artist: Self.artist, plain: "words", synced: "[00:01.00] words", duration: 230)
        let repo = repository(lrclib: .init(exact: ["Song": row]))

        let automatic = await repo.fetchLyrics(candidates: candidates)
        #expect(automatic?.syncedLyrics == nil)

        let head = await repo.lyricsOptions(candidates: candidates).first
        #expect(head?.timingMayDrift == true)
        #expect(head?.result.syncedLyrics == "[00:01.00] words")
        await expectHeadIsAutomaticPick(repo, candidates: candidates)
    }

    @Test("timings within tolerance are not flagged")
    func trustworthyTimingsUnflagged() async {
        let repo = repository(
            lrclib: .init(exact: ["Song": Fakes.row(1, "Song", plain: "w", synced: "[00:01.00] w", duration: 201)]))
        let head = await repo.lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist, duration: 200)]).first
        #expect(head?.timingMayDrift == false)
    }

    // MARK: - Candidates

    @Test("every candidate is probed, past the first wave, with no early exit")
    func allCandidatesProbed() async {
        let candidates = (0..<9).map { Track(title: "Song \($0)", artist: Self.artist, duration: 200) }
        let exact = Dictionary(
            uniqueKeysWithValues: candidates.enumerated().map {
                ($1.title, Fakes.row($0 + 1, $1.title, plain: "l\($0)", duration: 200))
            })
        let options = await repository(lrclib: .init(exact: exact)).lyricsOptions(candidates: candidates)
        #expect(options.map(\.result.id) == Array(1...9))
    }

    @Test("results come back in candidate priority order whichever request answers first")
    func candidateOrderKept() async {
        let candidates = [
            Track(title: "Slow", artist: Self.artist, duration: 200),
            Track(title: "Fast", artist: Self.artist, duration: 200),
        ]
        let lrclib = Fakes.LRCLib(
            exact: [
                "Slow": Fakes.row(1, "Slow", plain: "s", duration: 200),
                "Fast": Fakes.row(2, "Fast", plain: "f", duration: 200),
            ],
            slowTitles: ["Slow"])
        let options = await repository(lrclib: lrclib).lyricsOptions(candidates: candidates)
        #expect(options.map(\.result.id) == [1, 2])
    }

    @Test("a candidate that is not a song skips LRCLIB but still reaches the user's script")
    func notASongStillReachesScript() async {
        let broadcast = Track(title: "11:55-12:00 | ニュース", artist: Self.artist)
        let lrclib = Fakes.LRCLib(
            exact: [broadcast.title: Fakes.row(1, broadcast.title, plain: "should never be asked")])
        let script = Fakes.Script(byTitle: [broadcast.title: [.init(result: Fakes.row(nil, broadcast.title, plain: "scripted"))]])
        let options = await repository(lrclib: lrclib, script: script).lyricsOptions(candidates: [broadcast])
        #expect(options.map(\.source) == [.customScript])
    }

    @Test("candidates with no artist are not sent to the exact lookup or the script")
    func artistlessCandidatesSkipExactAndScript() async {
        let candidate = Track(title: "Song", artist: "")
        let repo = repository(
            lrclib: .init(exact: ["Song": Fakes.row(1, "Song", plain: "x")]),
            script: .init(byTitle: ["Song": [.init(result: Fakes.row(nil, "Song", plain: "y"))]]))
        #expect(await repo.lyricsOptions(candidates: [candidate]).isEmpty)
    }

    @Test("the option carries the normalized candidate it was found for, with display names filled in")
    func optionCarriesCandidate() async {
        let candidate = Track(title: "Song 歌ってみた", artist: Self.artist)
        let repo = repository(
            script: .init(byTitle: ["Song": [.init(result: LyricsResult(trackName: "Song", plainLyrics: "x"))]]))
        let head = await repo.lyricsOptions(candidates: [candidate]).first
        #expect(head?.candidate.title == "Song")
        #expect(head?.result.artistName == Self.artist)
    }

    // MARK: - After the cache has seen the track (what a playing track always is)

    // These run `fetchLyrics` first, so the cache holds what the live store would hold
    // (rows saved, id-less script results under a synthetic negative id) before the menu
    // is asked for.

    @Test("a script result already cached is not listed a second time")
    func cachedScriptResultNotDuplicated() async {
        let candidates = [Track(title: "Song", artist: Self.artist)]
        let repo = repository(
            cache: Fakes.StoringCache(),
            script: .init(byTitle: ["Song": [.init(result: Fakes.row(nil, "Song", plain: "words"))]]))
        _ = await repo.fetchLyrics(candidates: candidates)
        let options = await repo.lyricsOptions(candidates: candidates)
        #expect(options.map(\.source) == [.cache])
    }

    @Test("a cached row demoted of its drifting timings does not hide the live row that still has them")
    func cachedRowDoesNotHideSyncedTimings() async {
        let candidates = [Track(title: "Song", artist: Self.artist, duration: 200)]
        let row = Fakes.row(1, "Song", artist: Self.artist, plain: "w", synced: "[00:01.00] w", duration: 230)
        let repo = repository(cache: Fakes.StoringCache(), lrclib: .init(exact: ["Song": row]))
        _ = await repo.fetchLyrics(candidates: candidates)
        let options = await repo.lyricsOptions(candidates: candidates)
        #expect(options.count == 1)
        #expect(options.first?.result.syncedLyrics == "[00:01.00] w")
        #expect(options.first?.timingMayDrift == true)
    }

    @Test("script results that differ only in their timings are two choices; an exact repeat is one")
    func scriptTimingVariants() async {
        let candidates = [Track(title: "Song", artist: Self.artist)]
        let plain = Fakes.row(nil, "Song", plain: "words")
        let timed = Fakes.row(nil, "Song", plain: "words", synced: "[00:01.00] words")
        let repo = repository(
            script: .init(byTitle: [
                "Song": [
                    .init(result: plain, label: "Plain"),
                    .init(result: timed, label: "Timed"),
                    .init(result: timed, label: "Timed again"),
                ]
            ]))
        let options = await repo.lyricsOptions(candidates: candidates)
        #expect(options.map(\.label) == ["Plain", "Timed"])
        #expect(options.map(\.result.syncedLyrics) == [nil, "[00:01.00] words"])
    }

    @Test("a label the first sighting lacks is taken from a later one")
    func labelMerged() async {
        let candidates = [Track(title: "Song", artist: Self.artist)]
        let result = Fakes.row(nil, "Song", plain: "words")
        let repo = repository(script: .init(byTitle: ["Song": [.init(result: result), .init(result: result, label: "Named")]]))
        #expect(await repo.lyricsOptions(candidates: candidates).map(\.label) == ["Named"])
    }

    @Test("a cached script result that lost its timings takes them, and the label, from the live result")
    func cachedScriptResultEnriched() async {
        let candidates = [Track(title: "Song", artist: Self.artist)]
        let cached = Fakes.row(-5, "Song", plain: "words")
        let live = Fakes.row(nil, "Song", plain: "words", synced: "[00:01.00] words")
        let repo = repository(
            cache: Fakes.Cache(stored: ["Song|Artist": cached]),
            script: .init(byTitle: ["Song": [.init(result: live, label: "Mine")]]))
        let options = await repo.lyricsOptions(candidates: candidates)
        #expect(options.map(\.source) == [.cache])
        #expect(options.first?.result.syncedLyrics == "[00:01.00] words")
        #expect(options.first?.label == "Mine")
        #expect(options.first?.timingMayDrift == false)
    }

    // MARK: - One catalog, several rows

    private static func catalogRow(_ id: Int, album: String, synced: String?, plain: String = "words") -> LyricsResult {
        LyricsResult(
            id: id, trackName: "Song", artistName: Self.artist, albumName: album, duration: 200,
            plainLyrics: plain, syncedLyrics: synced)
    }

    @Test("LRCLIB rows with identical synced text are one choice, whatever album they sit on")
    func identicalRowsCollapse() async {
        let rows = [
            Self.catalogRow(1, album: "Single", synced: "[00:01.00] same"),
            Self.catalogRow(2, album: "Album", synced: "[00:01.00] same"),
            Self.catalogRow(3, album: "Live", synced: "[00:02.00] other"),
        ]
        let repo = repository(lrclib: .init(structured: ["Song": rows]))
        let options = await repo.lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist, duration: 200)])
        #expect(options.map(\.result.id) == [1, 3])
    }

    @Test("the merge does not depend on the order the catalog lists rows in, even over a cached copy that lost its timings")
    func mergeIsOrderIndependent() async {
        let candidates = [Track(title: "Song", artist: Self.artist, duration: 200)]
        let synced = "[00:01.00] w"
        let first = Fakes.row(1, "Song", artist: Self.artist, plain: "w", synced: synced, duration: 230)
        let second = Fakes.row(2, "Song", artist: Self.artist, plain: "w", synced: synced, duration: 230)
        let cache = Fakes.StoringCache()
        _ = await repository(cache: cache, lrclib: .init(exact: ["Song": first])).fetchLyrics(candidates: candidates)
        for rows in [[second, first], [first, second]] {
            let options = await repository(cache: cache, lrclib: .init(structured: ["Song": rows]))
                .lyricsOptions(candidates: candidates)
            #expect(options.count == 1)
        }
    }

    @Test("equal synced text is not enough when the plain text differs, because that is what shows if the timings do not parse")
    func differentPlainTextStaysApart() async {
        let rows = [
            Self.catalogRow(1, album: "A", synced: "not lrc", plain: "one"),
            Self.catalogRow(2, album: "B", synced: "not lrc", plain: "two"),
            Self.catalogRow(3, album: "C", synced: "not lrc", plain: "one"),
        ]
        let repo = repository(lrclib: .init(structured: ["Song": rows]))
        let options = await repo.lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist, duration: 200)])
        #expect(options.map(\.result.id) == [1, 2])
    }

    @Test("rows that carry no synced text are never merged by their plain text alone")
    func plainOnlyRowsStayApart() async {
        let rows = [
            Self.catalogRow(1, album: "Single", synced: nil),
            Self.catalogRow(2, album: "Album", synced: nil),
        ]
        let repo = repository(lrclib: .init(structured: ["Song": rows]))
        let options = await repo.lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist, duration: 200)])
        #expect(options.map(\.result.id) == [1, 2])
    }

    // MARK: - Flags and caps

    @Test("a result with no synced timings is never flagged as having drifting ones")
    func plainOnlyNeverDrifts() async {
        let repo = repository(lrclib: .init(exact: ["Song": Fakes.row(1, "Song", artist: Self.artist, plain: "w", duration: 230)]))
        let head = await repo.lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist, duration: 200)]).first
        #expect(head?.timingMayDrift == false)
    }

    @Test("a long LRCLIB tail of rejects does not crowd the script's own results out of the list")
    func scriptEntriesSurviveLRCLIBRejects() async {
        func junk(_ ids: Range<Int>) -> [LyricsResult] {
            ids.map { Fakes.row($0, "Unrelated \($0)", plain: "j\($0)", duration: 200) }
        }
        let repo = repository(
            lrclib: .init(structured: ["Song": junk(10..<20)], free: ["Song Artist": junk(30..<40)]),
            script: .init(byTitle: ["Song": [.init(result: Fakes.row(nil, "Lyrics Of Another Name", plain: "s"), label: "Genius")]]))
        let options = await repo.lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist, duration: 200)])
        #expect(options.contains { $0.label == "Genius" })
    }

    // MARK: - Side effects

    @Test("listing options writes nothing to the cache, whatever it finds")
    func noCacheWrites() async {
        let cache = Fakes.Cache()
        let repo = repository(
            cache: cache,
            lrclib: .init(exact: ["Song": Fakes.row(1, "Song", plain: "x", duration: 200)]),
            script: .init(byTitle: ["Song": [.init(result: Fakes.row(nil, "Song", plain: "y"))]]))
        _ = await repo.lyricsOptions(candidates: [Track(title: "Song", artist: Self.artist, duration: 200)])
        #expect(cache.writes == 0)
    }

    @Test("automatic resolution does not start asking the script for more than one lookup per candidate")
    func automaticSpawnsOncePerCandidate() async {
        let script = Fakes.Script(
            byTitle: [
                "Song": [
                    .init(result: Fakes.row(nil, "Song", plain: "a")),
                    .init(result: Fakes.row(nil, "Song", plain: "b")),
                ]
            ])
        _ = await repository(script: script).fetchLyrics(candidates: [Track(title: "Song", artist: Self.artist)])
        #expect(script.calls == 1)
    }
}
