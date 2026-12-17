import Combine
import Dependencies
import Domain
import Foundation
import TestSupport
import Testing
import os

@testable import Presenters

// MARK: - Stub

/// A track interactor that answers `lyricsChoices()` from a queue, can hold the first answer
/// until the test lets it go, and records what a person picked.
private final class StubTrackInteractor: TrackInteractor, @unchecked Sendable {
    private struct State {
        var enabled: Bool
        var answers: [LyricsChoices?]
        var asked = 0
    }

    private let state: OSAllocatedUnfairLock<State>
    private let holdFirst: Bool
    let askStarted = Collector<Void>()
    let release = Collector<Void>()
    let selected = Collector<LyricsOption>()
    let resets = Collector<Void>()
    let cancelledAsks = Collector<Void>()
    let updates = PassthroughSubject<TrackUpdate, Never>()

    init(enabled: Bool = true, answers: [LyricsChoices?] = [], holdFirst: Bool = false) {
        state = OSAllocatedUnfairLock(initialState: State(enabled: enabled, answers: answers))
        self.holdFirst = holdFirst
    }

    func setEnabled(_ enabled: Bool) { state.withLock { $0.enabled = enabled } }

    var menuBarStyle: MenuBarStyle { MenuBarStyle(enabled: state.withLock { $0.enabled }) }
    var trackChange: AnyPublisher<TrackUpdate, Never> { updates.eraseToAnyPublisher() }
    var artwork: AnyPublisher<Data?, Never> { Empty().eraseToAnyPublisher() }
    var playbackPosition: AnyPublisher<PlaybackPosition, Never> { Empty().eraseToAnyPublisher() }
    var decodeEffectConfig: DecodeEffect { .init() }
    var textLayout: TextLayout { .init() }
    var artworkStyle: ArtworkStyle { .init() }

    func lyricsChoices() async -> LyricsChoices? {
        let (answer, index) = state.withLock { state -> (LyricsChoices?, Int) in
            state.asked += 1
            return (state.answers.isEmpty ? nil : state.answers.removeFirst(), state.asked)
        }
        guard holdFirst, index == 1 else { return answer }
        askStarted.append(())
        await release.waitForCount(1)
        if Task.isCancelled { cancelledAsks.append(()) }
        return answer
    }

    func select(_ option: LyricsOption, in choices: LyricsChoices) async { selected.append(option) }
    func resetSelection(in choices: LyricsChoices) async { resets.append(()) }
}

/// A config interactor that counts how many times its reload pings are subscribed to.
private final class CountingConfigInteractor: ConfigInteractor, @unchecked Sendable {
    let subscriptions = Collector<Void>()
    var appStyleChanges: AnyPublisher<Void, Never> {
        Empty<Void, Never>(completeImmediately: false)
            .handleEvents(receiveSubscription: { [subscriptions] _ in subscriptions.append(()) })
            .eraseToAnyPublisher()
    }
    var invalidConfig: AnyPublisher<ConfigReloadFailure?, Never> { Just(nil).eraseToAnyPublisher() }
    func start() {}
    func stop() {}
}

private func option(
    _ name: String?, artist: String? = nil, synced: String? = nil, source: LyricsOption.Source = .lrclibExact,
    verification: LyricsOption.Verification = .verified, drift: Bool = false, label: String? = nil,
    album: String? = nil, duration: Double? = nil
) -> LyricsOption {
    LyricsOption(
        result: LyricsResult(
            trackName: name, artistName: artist, albumName: album, duration: duration, plainLyrics: "plain",
            syncedLyrics: synced),
        source: source, verification: verification, timingMayDrift: drift, label: label,
        candidate: Track(title: "Candidate", artist: "Artist"))
}

@MainActor
private func makePresenter(
    _ interactor: StubTrackInteractor, config: FakeConfigInteractor = FakeConfigInteractor()
) -> MenuBarPresenter {
    withDependencies {
        $0.trackInteractor = interactor
        $0.configInteractor = config
    } operation: {
        MenuBarPresenter()
    }
}

// MARK: - Tests

@MainActor
@Suite("MenuBarPresenter", .timeLimit(.minutes(1)))
struct MenuBarPresenterTests {
    @Test("the item is visible while the config enables it, and follows a hot reload")
    func visibilityFollowsConfig() async {
        let interactor = StubTrackInteractor(enabled: false)
        let config = FakeConfigInteractor()
        let presenter = makePresenter(interactor, config: config)
        presenter.start()
        defer { presenter.stop() }
        #expect(!presenter.isVisible)

        interactor.setEnabled(true)
        config.fire()
        await settle(presenter.$isVisible) { $0 }

        interactor.setEnabled(false)
        config.fire()
        await settle(presenter.$isVisible) { !$0 }
    }

    @Test("a second start does not subscribe to the config again; a start after stop does")
    func startIsIdempotent() {
        let config = CountingConfigInteractor()
        let presenter = withDependencies {
            $0.trackInteractor = StubTrackInteractor()
            $0.configInteractor = config
        } operation: {
            MenuBarPresenter()
        }
        presenter.start()
        presenter.start()
        #expect(config.subscriptions.count == 1)
        presenter.stop()
        presenter.start()
        #expect(config.subscriptions.count == 2)
        presenter.stop()
    }

    @Test("start is idempotent and stop hides the item and empties the menu")
    func lifecycle() async {
        let interactor = StubTrackInteractor(answers: [LyricsChoices(options: [option("A")], selectedIndex: nil)])
        let presenter = makePresenter(interactor)
        presenter.start()
        presenter.start()
        #expect(presenter.isVisible)
        presenter.menuWillOpen()
        await settle(presenter.$menu) { if case .choices = $0 { true } else { false } }

        presenter.stop()

        #expect(!presenter.isVisible)
        #expect(presenter.menu == .idle)
    }

    @Test("opening the menu shows loading first, then the options worded for display")
    func listsOptions() async {
        let choices = LyricsChoices(
            options: [
                option("Song", artist: "Artist", synced: "[00:01.00] la"),
                option(
                    "Cover", synced: nil, source: .lrclibSearch, verification: .unverified, drift: true),
            ], selectedIndex: 0)
        let presenter = makePresenter(StubTrackInteractor(answers: [choices]))
        presenter.start()
        defer { presenter.stop() }

        presenter.menuWillOpen()
        #expect(presenter.menu == .loading)
        await settle(presenter.$menu) { $0 != .loading }

        #expect(
            presenter.menu
                == .choices(
                    [
                        LyricsMenuEntry(index: 0, title: "Song – Artist", detail: "LRCLIB · synced", isSelected: true),
                        LyricsMenuEntry(
                            index: 1, title: "Cover", detail: "LRCLIB search · plain · unverified · timing may drift",
                            isSelected: false),
                    ], canReset: true))
    }

    @Test("no pick in force means nothing to reset")
    func noReset() async {
        let choices = LyricsChoices(options: [option("A")], selectedIndex: nil)
        let presenter = makePresenter(StubTrackInteractor(answers: [choices]))
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await settle(presenter.$menu) { $0 != .loading }
        guard case .choices(_, let canReset) = presenter.menu else {
            Issue.record("expected choices")
            return
        }
        #expect(!canReset)
    }

    @Test("a script's label names the row; without any name the candidate's title does")
    func titles() async {
        let choices = LyricsChoices(
            options: [option("Ignored", artist: "Ignored", source: .customScript, label: "My script"), option(nil)],
            selectedIndex: nil)
        let presenter = makePresenter(StubTrackInteractor(answers: [choices]))
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await settle(presenter.$menu) { $0 != .loading }
        guard case .choices(let entries, _) = presenter.menu else {
            Issue.record("expected choices")
            return
        }
        #expect(entries.map(\.title) == ["My script", "Candidate"])
        #expect(entries.first?.detail == "script · plain")
    }

    @Test("rows that read the same are told apart by album and length; a row that is already unique is not")
    func ambiguousRowsShowProvenance() async {
        let choices = LyricsChoices(
            options: [
                option("Song", artist: "A", synced: "[00:01.00] x", album: "Single", duration: 226),
                option("Song", artist: "A", synced: "[00:02.00] y", album: nil, duration: 326.4),
                option("Song", artist: "A", synced: "[00:03.00] z", album: "", duration: .nan),
                option("Song", artist: "A", synced: "[00:04.00] v", album: "Huge", duration: 1e300),
                option("Other", artist: "A", synced: "[00:01.00] x", album: "Ignored", duration: 100),
            ],
            selectedIndex: nil)
        let presenter = makePresenter(StubTrackInteractor(answers: [choices]))
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await settle(presenter.$menu) { $0 != .loading }
        guard case .choices(let entries, _) = presenter.menu else {
            Issue.record("expected choices")
            return
        }
        #expect(
            entries.map(\.detail) == [
                "LRCLIB · synced · Single · 3:46",
                "LRCLIB · synced · 5:26",
                "LRCLIB · synced",
                entries[3].detail,
                "LRCLIB · synced",
            ])
        // A length outside `Int`'s range must not trap the menu; it is formatted, not dropped.
        #expect(entries[3].detail.hasPrefix("LRCLIB · synced · Huge · "))
    }

    @Test("with no track on screen the menu is idle")
    func idleWithoutTrack() async {
        let presenter = makePresenter(StubTrackInteractor(answers: [nil]))
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await settle(presenter.$menu) { $0 != .loading }
        #expect(presenter.menu == .idle)
    }

    @Test("a listing that finishes after the menu was opened again is dropped")
    func staleListingDropped() async {
        let first = LyricsChoices(options: [option("First")], selectedIndex: nil)
        let second = LyricsChoices(options: [option("Second")], selectedIndex: nil)
        let interactor = StubTrackInteractor(answers: [first, second], holdFirst: true)
        let presenter = makePresenter(interactor)
        presenter.start()
        defer { presenter.stop() }

        presenter.menuWillOpen()
        await interactor.askStarted.waitForCount(1)
        let firstListing = presenter.listing
        presenter.menuWillOpen()
        // Held until the second listing's row is on the menu: only then does the first one end.
        await settle(presenter.$menu) {
            if case .choices(let entries, _) = $0 { entries.first?.title == "Second" } else { false }
        }
        interactor.release.append(())
        // The held first listing ends after the second; nothing it found reaches the menu.
        await firstListing?.value

        guard case .choices(let entries, _) = presenter.menu else {
            Issue.record("expected choices")
            return
        }
        #expect(entries.map(\.title) == ["Second"])
    }

    @Test("a listing that finishes after stop is dropped")
    func listingAfterStopDropped() async {
        let choices = LyricsChoices(options: [option("A")], selectedIndex: nil)
        let interactor = StubTrackInteractor(answers: [choices], holdFirst: true)
        let presenter = makePresenter(interactor)
        presenter.start()
        presenter.menuWillOpen()
        await interactor.askStarted.waitForCount(1)

        let listing = presenter.listing
        presenter.stop()
        interactor.release.append(())
        await listing?.value

        // The held ask saw the cancel that stop sent, and nothing it found reached the menu.
        #expect(interactor.cancelledAsks.count == 1)
        #expect(presenter.menu == .idle)
    }

    @Test("choosing a row hands that option to the interactor; an index outside the list does nothing")
    func choose() async {
        let options = [option("A"), option("B")]
        let interactor = StubTrackInteractor(answers: [LyricsChoices(options: options, selectedIndex: nil)])
        let presenter = makePresenter(interactor)
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await settle(presenter.$menu) { $0 != .loading }

        presenter.choose(7)
        presenter.choose(-1)
        presenter.choose(1)
        await interactor.selected.waitForCount(1)

        #expect(interactor.selected.values == [options[1]])
    }

    @Test("choosing or resetting before any listing does nothing")
    func nothingBeforeListing() async {
        let interactor = StubTrackInteractor()
        let presenter = makePresenter(interactor)
        presenter.start()
        defer { presenter.stop() }
        presenter.choose(0)
        presenter.reset()
        await flushMainQueue()
        #expect(interactor.selected.count == 0)
        #expect(interactor.resets.count == 0)
    }

    @Test("resetting asks the interactor to forget the pick, but only while one is in force")
    func reset() async {
        let choices = LyricsChoices(options: [option("A")], selectedIndex: 0)
        let interactor = StubTrackInteractor(answers: [choices])
        let presenter = makePresenter(interactor)
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await settle(presenter.$menu) { $0 != .loading }
        presenter.reset()
        await interactor.resets.waitForCount(1)
        #expect(interactor.resets.count == 1)
    }

    @Test("resetting with no pick in force does nothing")
    func resetWithoutPick() async {
        let choices = LyricsChoices(options: [option("A")], selectedIndex: nil)
        let interactor = StubTrackInteractor(answers: [choices])
        let presenter = makePresenter(interactor)
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await settle(presenter.$menu) { $0 != .loading }
        presenter.reset()
        await flushMainQueue()
        #expect(interactor.resets.count == 0)
    }

    @Test("opening the menu again cancels the listing still running, and stop cancels it too")
    func listingCancelled() async {
        let choices = LyricsChoices(options: [option("A")], selectedIndex: nil)
        let interactor = StubTrackInteractor(answers: [choices, choices], holdFirst: true)
        let presenter = makePresenter(interactor)
        presenter.start()
        presenter.menuWillOpen()
        await interactor.askStarted.waitForCount(1)
        let first = presenter.listing

        presenter.menuWillOpen()
        interactor.release.append(())
        await first?.value
        #expect(interactor.cancelledAsks.count == 1)
        presenter.stop()
        #expect(presenter.listing == nil)
    }

    @Test("closing the menu cancels the listing still running and drops what it finds")
    func closeCancelsListing() async {
        let choices = LyricsChoices(options: [option("A")], selectedIndex: nil)
        let interactor = StubTrackInteractor(answers: [choices], holdFirst: true)
        let presenter = makePresenter(interactor)
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await interactor.askStarted.waitForCount(1)
        let listing = presenter.listing

        presenter.menuDidClose()
        interactor.release.append(())
        await listing?.value

        #expect(presenter.listing == nil)
        #expect(interactor.cancelledAsks.count == 1)
        #expect(presenter.menu == .loading)
    }

    @Test("an update of the track already listed does not list again, and a choice carries the choices it came from")
    func sameTrackUpdateKeepsListing() async {
        let first = LyricsChoices(options: [option("Old")], selectedIndex: nil, resolution: 7)
        let second = LyricsChoices(options: [option("New")], selectedIndex: nil)
        let interactor = StubTrackInteractor(answers: [first, second])
        let presenter = makePresenter(interactor)
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await settle(presenter.$menu) { if case .choices = $0 { true } else { false } }
        let update = TrackUpdate(title: "Next", artist: "B", lyrics: nil, lyricsState: .loading)
        // The first report of a track is a boundary; relisted answers are consumed by it.
        interactor.updates.send(update)
        await settle(presenter.$menu) {
            if case .choices(let entries, _) = $0 { entries.first?.title == "New" } else { false }
        }
        let listing = presenter.listing
        await listing?.value

        // A later update of the same track (its lyrics arriving) lists nothing again.
        interactor.updates.send(TrackUpdate(title: "Next", artist: "B", lyrics: nil, lyricsState: .resolved))
        await flushMainQueue()
        #expect(presenter.listing == listing)

        presenter.choose(0)
        await interactor.selected.waitForCount(1)
        #expect(interactor.selected.values.map(\.result.trackName) == ["New"])
    }

    @Test("an open menu that listed nothing is listed again once the track resolves")
    func openIdleMenuRefreshes() async {
        let choices = LyricsChoices(options: [option("A")], selectedIndex: nil)
        let interactor = StubTrackInteractor(answers: [nil, choices])
        let presenter = makePresenter(interactor)
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await presenter.listing?.value
        #expect(presenter.menu == .idle)

        interactor.updates.send(TrackUpdate(title: "Song", artist: "B", lyrics: nil, lyricsState: .resolved))
        await settle(presenter.$menu) { if case .choices = $0 { true } else { false } }
    }

    @Test("a source-less track shows that nothing was found")
    func emptyOptions() async {
        let presenter = makePresenter(StubTrackInteractor(answers: [LyricsChoices(options: [], selectedIndex: nil)]))
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await settle(presenter.$menu) { $0 != .loading }
        #expect(presenter.menu == .empty)
    }

    @Test("every state without entries has its own line, and entries have none")
    func notes() {
        #expect(LyricsMenu.idle.note == "No track to choose lyrics for")
        #expect(LyricsMenu.loading.note == "Looking for lyrics…")
        #expect(LyricsMenu.empty.note == "No lyrics found")
        #expect(LyricsMenu.choices([], canReset: false).note == nil)
        #expect(LyricsMenu.resetTitle == "Reset to automatic")
    }

    @Test("a track change while the menu is closed drops the options, so a stale row cannot be chosen")
    func trackChangeDropsOptions() async {
        let options = [option("A")]
        let interactor = StubTrackInteractor(answers: [LyricsChoices(options: options, selectedIndex: nil)])
        let presenter = makePresenter(interactor)
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await settle(presenter.$menu) { $0 != .loading }
        presenter.menuDidClose()

        interactor.updates.send(TrackUpdate(title: "Next", artist: "B", lyrics: nil, lyricsState: .loading))
        await settle(presenter.$menu) { $0 == .idle }
        presenter.choose(0)
        presenter.reset()
        await flushMainQueue()

        #expect(interactor.selected.count == 0)
        #expect(interactor.resets.count == 0)
    }

    @Test("a track change while the menu is open lists the options again for the new track")
    func trackChangeRelistsWhenOpen() async {
        let first = LyricsChoices(options: [option("Old")], selectedIndex: nil)
        let second = LyricsChoices(options: [option("New")], selectedIndex: nil)
        let interactor = StubTrackInteractor(answers: [first, second])
        let presenter = makePresenter(interactor)
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await settle(presenter.$menu) { if case .choices = $0 { true } else { false } }

        interactor.updates.send(TrackUpdate(title: "Next", artist: "B", lyrics: nil, lyricsState: .loading))
        await settle(presenter.$menu) {
            if case .choices(let entries, _) = $0 { entries.first?.title == "New" } else { false }
        }
    }

    @Test("a track change with nothing listed changes nothing")
    func trackChangeWhileIdle() async {
        let interactor = StubTrackInteractor()
        let presenter = makePresenter(interactor)
        presenter.start()
        defer { presenter.stop() }
        interactor.updates.send(TrackUpdate(title: "Next", artist: "B", lyrics: nil, lyricsState: .loading))
        await flushMainQueue()
        #expect(presenter.menu == .idle)
        #expect(presenter.listing == nil)
    }

    @Test("wording: cached rows, empty synced text, empty label and empty name fall back as documented")
    func wording() async {
        let choices = LyricsChoices(
            options: [
                option("N", artist: "", synced: "", source: .cache),
                option("", label: ""),
            ], selectedIndex: nil)
        let presenter = makePresenter(StubTrackInteractor(answers: [choices]))
        presenter.start()
        defer { presenter.stop() }
        presenter.menuWillOpen()
        await settle(presenter.$menu) { $0 != .loading }
        guard case .choices(let entries, _) = presenter.menu else {
            Issue.record("expected choices")
            return
        }
        #expect(entries.map(\.title) == ["N", "Candidate"])
        #expect(entries.map(\.detail) == ["cached · plain", "LRCLIB · plain"])
    }

    @Test("choosing after stop does nothing")
    func chooseAfterStop() async {
        let interactor = StubTrackInteractor(answers: [LyricsChoices(options: [option("A")], selectedIndex: nil)])
        let presenter = makePresenter(interactor)
        presenter.start()
        presenter.menuWillOpen()
        await settle(presenter.$menu) { $0 != .loading }
        presenter.stop()
        presenter.choose(0)
        await flushMainQueue()
        #expect(interactor.selected.count == 0)
    }
}
