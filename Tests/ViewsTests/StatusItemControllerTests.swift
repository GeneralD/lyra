import AppKit
import Combine
import Dependencies
import Domain
import Foundation
import TestSupport
import Testing
import os

@testable import Presenters
@testable import Views

// MARK: - Doubles

@MainActor
private final class SpySurface: StatusBarSurface {
    private(set) var installedMenus: [NSMenu] = []
    private(set) var removals = 0
    func install(menu: NSMenu) { installedMenus.append(menu) }
    func remove() { removals += 1 }
}

private final class StubTrackInteractor: TrackInteractor, @unchecked Sendable {
    let enabled: Bool
    let choices: LyricsChoices?
    let selected = Collector<LyricsOption>()
    let resets = Collector<Void>()

    init(enabled: Bool = true, choices: LyricsChoices? = nil) {
        self.enabled = enabled
        self.choices = choices
    }

    var menuBarStyle: MenuBarStyle { MenuBarStyle(enabled: enabled) }
    var trackChange: AnyPublisher<TrackUpdate, Never> { Empty().eraseToAnyPublisher() }
    var artwork: AnyPublisher<Data?, Never> { Empty().eraseToAnyPublisher() }
    var playbackPosition: AnyPublisher<PlaybackPosition, Never> { Empty().eraseToAnyPublisher() }
    var decodeEffectConfig: DecodeEffect { .init() }
    var textLayout: TextLayout { .init() }
    var artworkStyle: ArtworkStyle { .init() }
    func lyricsChoices() async -> LyricsChoices? { choices }
    func select(_ option: LyricsOption, in choices: LyricsChoices) async { selected.append(option) }
    func resetSelection(in choices: LyricsChoices) async { resets.append(()) }
}

private func option(_ name: String) -> LyricsOption {
    LyricsOption(
        result: LyricsResult(trackName: name, syncedLyrics: "[00:01.00] la"), source: .lrclibExact,
        verification: .verified, candidate: Track(title: "T", artist: "A"))
}

@MainActor
private func make(_ interactor: StubTrackInteractor, surface: SpySurface = SpySurface()) -> (
    StatusItemController, MenuBarPresenter, SpySurface
) {
    let presenter = withDependencies {
        $0.trackInteractor = interactor
        $0.configInteractor = NoConfigInteractor()
    } operation: {
        MenuBarPresenter()
    }
    return (StatusItemController(presenter: presenter, surface: surface), presenter, surface)
}

private struct NoConfigInteractor: ConfigInteractor {
    var appStyleChanges: AnyPublisher<Void, Never> { Empty().eraseToAnyPublisher() }
    var invalidConfig: AnyPublisher<ConfigReloadFailure?, Never> { Just(nil).eraseToAnyPublisher() }
    func start() {}
    func stop() {}
}

// MARK: - Tests

@MainActor
@Suite("StatusItemController", .timeLimit(.minutes(1)))
struct StatusItemControllerTests {
    @Test("the item is installed while the presenter shows it and removed when it stops")
    func installAndRemove() {
        let (controller, presenter, surface) = make(StubTrackInteractor())
        presenter.start()
        controller.show()
        controller.show()
        #expect(surface.installedMenus.count == 1)
        #expect(surface.installedMenus.first === controller.menu)

        controller.close()
        #expect(surface.removals == 1)
        presenter.stop()
    }

    @Test("nothing is installed while the config disables the item")
    func disabled() {
        let (controller, presenter, surface) = make(StubTrackInteractor(enabled: false))
        presenter.start()
        controller.show()
        #expect(surface.installedMenus.isEmpty)
        controller.close()
        presenter.stop()
    }

    @Test("the menu says what the presenter says in each state without entries")
    func notes() async {
        let (controller, presenter, _) = make(StubTrackInteractor(choices: LyricsChoices(options: [], selectedIndex: nil)))
        presenter.start()
        controller.show()
        defer { presenter.stop() }
        #expect(controller.menu.items.map(\.title) == ["No track to choose lyrics for"])
        #expect(controller.menu.items.allSatisfy { !$0.isEnabled })

        controller.menuNeedsUpdate(controller.menu)
        #expect(controller.menu.items.map(\.title) == ["Looking for lyrics…"])
        await settle(presenter.$menu) { $0 == .empty }
        #expect(controller.menu.items.map(\.title) == ["No lyrics found"])
    }

    @Test("each option is a row with its detail line and check mark, and a click chooses it")
    func rowsAndChoose() async {
        let options = [option("One"), option("Two")]
        let interactor = StubTrackInteractor(choices: LyricsChoices(options: options, selectedIndex: 1))
        let (controller, presenter, _) = make(interactor)
        presenter.start()
        controller.show()
        defer { presenter.stop() }

        controller.menuNeedsUpdate(controller.menu)
        await settle(presenter.$menu) { if case .choices = $0 { true } else { false } }

        let rows = controller.menu.items.prefix(2)
        #expect(rows.map(\.title) == ["One\nLRCLIB · synced", "Two\nLRCLIB · synced"])
        #expect(rows.map(\.state) == [.off, .on])
        #expect(rows.first?.attributedTitle?.string == "One\nLRCLIB · synced")
        let second = controller.menu.items[1]
        _ = second.target?.perform(second.action, with: second)
        await interactor.selected.waitForCount(1)
        #expect(interactor.selected.values == [options[1]])
    }

    @Test("a pick in force adds a reset row after a separator, and clicking it resets")
    func reset() async {
        let interactor = StubTrackInteractor(choices: LyricsChoices(options: [option("One")], selectedIndex: 0))
        let (controller, presenter, _) = make(interactor)
        presenter.start()
        controller.show()
        defer { presenter.stop() }
        controller.menuNeedsUpdate(controller.menu)
        await settle(presenter.$menu) { if case .choices = $0 { true } else { false } }

        let items = controller.menu.items
        #expect(items.count == 3)
        #expect(items[1].isSeparatorItem)
        #expect(items[2].title == "Reset to automatic")
        _ = items[2].target?.perform(items[2].action, with: items[2])
        await interactor.resets.waitForCount(1)
    }

    @Test("with no pick in force there is no reset row")
    func noResetRow() async {
        let interactor = StubTrackInteractor(choices: LyricsChoices(options: [option("One")], selectedIndex: nil))
        let (controller, presenter, _) = make(interactor)
        presenter.start()
        controller.show()
        defer { presenter.stop() }
        controller.menuNeedsUpdate(controller.menu)
        await settle(presenter.$menu) { if case .choices = $0 { true } else { false } }
        #expect(controller.menu.items.count == 1)
        controller.menuDidClose(controller.menu)
    }

    @Test("the live initializer builds a controller on the system status bar surface")
    func liveInit() {
        let presenter = MenuBarPresenter()
        _ = StatusItemController(presenter: presenter)
    }
}
