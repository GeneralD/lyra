import Dependencies
import Domain
import Testing

@testable import LyricsRepository

// A person's pick outranks everything automatic resolution knows, and survives the
// sources changing underneath it.
@Suite("LyricsRepository choices")
struct LyricsChoiceTests {
    private static let artist = "Artist"
    private let raw = Track(title: "Raw Title (Official)", artist: "Raw Channel")
    private let candidates = [Track(title: "Song", artist: "Artist", duration: 200)]

    private func repository(
        choices: Fakes.ChoiceStore = .init(),
        cache: any LyricsDataStore = Fakes.Cache(),
        lrclib: Fakes.LRCLib = .init(),
        script: Fakes.Script = .init()
    ) -> LyricsRepositoryImpl {
        withDependencies {
            $0.lyricsChoiceStore = choices
            $0.lyricsCache = cache
            $0.lyricsDataSource = lrclib
            $0.customScriptLyricsDataSource = script
        } operation: {
            LyricsRepositoryImpl()
        }
    }

    private func option(_ result: LyricsResult, source: LyricsOption.Source = .lrclibExact) -> LyricsOption {
        LyricsOption(
            result: result, source: source, verification: .verified, candidate: Track(title: "Song", artist: "Artist"))
    }

    private static let exact = Fakes.row(1, "Song", plain: "exact", duration: 200)
    private static let other = Fakes.row(2, "Song", plain: "other", duration: 200)

    // MARK: - fetchLyrics(for:candidates:)

    @Test("without a pick it is automatic resolution")
    func noPickIsAutomatic() async {
        let repo = repository(lrclib: .init(exact: ["Song": Self.exact]))
        #expect(await repo.fetchLyrics(for: raw, candidates: candidates) == Self.exact)
    }

    @Test("a pick is returned as stored, ahead of every source")
    func pickWins() async {
        let picked = Fakes.row(nil, "Song", plain: "mine", synced: "[00:01.00] mine")
        let store = Fakes.ChoiceStore(stored: ["Raw Title (Official)|Raw Channel": picked])
        let repo = repository(
            choices: store,
            cache: Fakes.Cache(stored: ["Song|Artist": Self.other]),
            lrclib: .init(exact: ["Song": Self.exact]))
        #expect(await repo.fetchLyrics(for: raw, candidates: candidates) == picked)
    }

    @Test("a pick is found by the raw title and artist, not by a candidate's")
    func pickKeyedByRaw() async {
        let picked = Fakes.row(nil, "Song", plain: "mine")
        let store = Fakes.ChoiceStore(stored: ["Song|Artist": picked])
        let repo = repository(choices: store, lrclib: .init(exact: ["Song": Self.exact]))
        #expect(await repo.fetchLyrics(for: raw, candidates: candidates) == Self.exact)
    }

    @Test("a pick needs no network: no source is asked while it stands")
    func pickNeedsNoSource() async {
        let script = Fakes.Script(byTitle: ["Song": [.init(result: Fakes.row(nil, "Song", plain: "s"))]])
        let store = Fakes.ChoiceStore(stored: ["Raw Title (Official)|Raw Channel": Self.other])
        let repo = repository(choices: store, script: script)
        _ = await repo.fetchLyrics(for: raw, candidates: candidates)
        #expect(script.calls == 0)
    }

    // MARK: - lyricsChoices(for:candidates:)

    @Test("without a pick nothing is selected and the options are the automatic ones")
    func choicesWithoutPick() async {
        let repo = repository(lrclib: .init(exact: ["Song": Self.exact]))
        let choices = await repo.lyricsChoices(for: raw, candidates: candidates)
        #expect(choices.selectedIndex == nil)
        #expect(choices.options.map(\.result.id) == [1])
    }

    @Test("the pick is marked where the sources list it")
    func pickMarkedInPlace() async {
        let store = Fakes.ChoiceStore(stored: ["Raw Title (Official)|Raw Channel": Self.other])
        let repo = repository(
            choices: store,
            lrclib: .init(exact: ["Song": Self.exact], structured: ["Song": [Self.other]]))
        let choices = await repo.lyricsChoices(for: raw, candidates: candidates)
        #expect(choices.options.map(\.result.id) == [1, 2])
        #expect(choices.selectedIndex == 1)
    }

    @Test("a pick stored from a row that was merged into an identical one still marks that entry")
    func pickOfMergedRowMarksSurvivor() async {
        func row(_ id: Int, _ album: String) -> LyricsResult {
            LyricsResult(
                id: id, trackName: "Song", artistName: "Artist", albumName: album, duration: 200,
                plainLyrics: "words", syncedLyrics: "[00:01.00] same")
        }
        let store = Fakes.ChoiceStore(stored: ["Raw Title (Official)|Raw Channel": row(2, "Album")])
        let repo = repository(choices: store, lrclib: .init(structured: ["Song": [row(1, "Single"), row(2, "Album")]]))
        let choices = await repo.lyricsChoices(for: raw, candidates: candidates)
        #expect(choices.options.map(\.result.id) == [1])
        #expect(choices.selectedIndex == 0)
    }

    @Test("a pick that no source returns any more is listed first, so what is on screen is always a choice")
    func vanishedPickListed() async {
        let picked = Fakes.row(nil, "Song", plain: "from a script that has since changed")
        let store = Fakes.ChoiceStore(stored: ["Raw Title (Official)|Raw Channel": picked])
        let repo = repository(choices: store, lrclib: .init(exact: ["Song": Self.exact]))
        let choices = await repo.lyricsChoices(for: raw, candidates: candidates)
        #expect(choices.options.map(\.result) == [picked, Self.exact])
        #expect(choices.selectedIndex == 0)
        #expect(choices.options.first?.candidate == candidates.first)
    }

    @Test("a vanished pick is still listed when there are no candidates to attribute it to")
    func vanishedPickWithoutCandidates() async {
        let store = Fakes.ChoiceStore(stored: ["Raw Title (Official)|Raw Channel": Self.other])
        let choices = await repository(choices: store).lyricsChoices(for: raw, candidates: [])
        #expect(choices.options.map(\.result) == [Self.other])
        #expect(choices.options.first?.candidate == raw)
    }

    @Test("a script result the cache has since stored under a synthetic id is still the same pick")
    func scriptPickMatchesAfterCaching() async {
        let scripted = Fakes.row(nil, "Song", plain: "scripted")
        let store = Fakes.ChoiceStore(stored: ["Raw Title (Official)|Raw Channel": scripted])
        let repo = repository(
            choices: store, cache: Fakes.StoringCache(),
            script: .init(byTitle: ["Song": [.init(result: scripted)]]))
        _ = await repo.fetchLyrics(candidates: candidates)
        let choices = await repo.lyricsChoices(for: raw, candidates: candidates)
        #expect(choices.options.count == 1)
        #expect(choices.selectedIndex == 0)
    }

    // MARK: - select / resetSelection

    @Test("selecting stores the option's result under the raw track and reports it")
    func selectStores() async {
        let store = Fakes.ChoiceStore()
        let repo = repository(choices: store)
        let picked = option(Self.other)
        #expect(await repo.select(picked, for: raw))
        #expect(store.all == ["Raw Title (Official)|Raw Channel": Self.other])
    }

    @Test("a selected option's drifting timings are kept, because the person chose it")
    func selectKeepsTimings() async {
        let store = Fakes.ChoiceStore()
        let drifting = Fakes.row(1, "Song", plain: "w", synced: "[00:01.00] w", duration: 230)
        _ = await repository(choices: store).select(option(drifting), for: raw)
        #expect(store.all.values.first?.syncedLyrics == "[00:01.00] w")
    }

    @Test("selecting after selecting replaces the pick")
    func selectReplaces() async {
        let store = Fakes.ChoiceStore()
        let repo = repository(choices: store)
        _ = await repo.select(option(Self.exact), for: raw)
        _ = await repo.select(option(Self.other), for: raw)
        #expect(store.all.values.map(\.id) == [2])
    }

    @Test("a pick that cannot be stored is reported, not pretended")
    func selectFailureReported() async {
        let repo = repository(choices: Fakes.ChoiceStore(failing: true))
        #expect(await !repo.select(option(Self.other), for: raw))
    }

    @Test("resetting forgets the pick and automatic resolution decides again")
    func resetForgets() async {
        let store = Fakes.ChoiceStore(stored: ["Raw Title (Official)|Raw Channel": Self.other])
        let repo = repository(choices: store, lrclib: .init(exact: ["Song": Self.exact]))
        #expect(await repo.resetSelection(for: raw))
        #expect(store.all.isEmpty)
        #expect(await repo.fetchLyrics(for: raw, candidates: candidates) == Self.exact)
    }

    @Test("resetting a track with no pick succeeds and changes nothing")
    func resetNothing() async {
        let other = ["Another|Track": Self.other]
        let store = Fakes.ChoiceStore(stored: other)
        #expect(await repository(choices: store).resetSelection(for: raw))
        #expect(store.all == other)
    }

    @Test("a pick that cannot be removed is reported, not pretended")
    func resetFailureReported() async {
        let repo = repository(choices: Fakes.ChoiceStore(failing: true))
        #expect(await !repo.resetSelection(for: raw))
    }
}
