import Combine
import Dependencies
import Domain
import Foundation

/// Display state for the menu bar item that lets a person choose the lyrics of the track
/// on screen (#423).
///
/// The options are listed only when the menu opens: asking costs a probe of every lyrics
/// source, which nobody needs while the menu is closed. A pick takes effect through the
/// interactor, whose update reaches the overlay on the usual track-change path, so this
/// presenter never touches the overlay itself.
@MainActor
public final class MenuBarPresenter: ObservableObject {
    @Published public private(set) var menu: LyricsMenu = .idle
    @Published public private(set) var isVisible = false

    @Dependency(\.trackInteractor) private var interactor
    @Dependency(\.configInteractor) private var configInteractor

    private var cancellables: Set<AnyCancellable> = []
    private var choices: LyricsChoices?
    /// Moves on every open and every stop, so a listing that finishes after the menu was
    /// opened again, or after `stop()`, is dropped instead of replacing what is current.
    private var generation = 0

    public init() {}

    public func start() {
        guard cancellables.isEmpty else { return }
        configInteractor.appStyleChanges
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.applyStyle() }
            .store(in: &cancellables)
        applyStyle()
    }

    public func stop() {
        cancellables.removeAll()
        generation += 1
        choices = nil
        menu = .idle
        isVisible = false
    }

    /// The menu is about to open: list the options for the track that is playing.
    public func menuWillOpen() {
        generation += 1
        let opened = generation
        menu = .loading
        Task { [weak self, interactor] in
            let found = await interactor.lyricsChoices()
            self?.show(found, opened: opened)
        }
    }

    /// The person picked the entry at `index`.
    public func choose(_ index: Int) {
        guard let option = choices?.options[safe: index] else { return }
        Task { [interactor] in await interactor.select(option) }
    }

    /// The person asked for automatic resolution again.
    public func reset() {
        Task { [interactor] in await interactor.resetSelection() }
    }

    private func show(_ found: LyricsChoices?, opened: Int) {
        guard generation == opened else { return }
        choices = found
        menu = found.map(Self.menu(for:)) ?? .idle
    }

    private func applyStyle() {
        let enabled = interactor.menuBarStyle.enabled
        guard isVisible != enabled else { return }
        isVisible = enabled
    }
}

extension MenuBarPresenter {
    private static func menu(for choices: LyricsChoices) -> LyricsMenu {
        .choices(
            choices.options.enumerated().map { index, option in
                LyricsMenuEntry(
                    index: index,
                    title: title(of: option),
                    detail: detail(of: option),
                    isSelected: index == choices.selectedIndex
                )
            },
            canReset: choices.selectedIndex != nil
        )
    }

    /// A script's own label wins; otherwise the song and artist the lyrics are for.
    private static func title(of option: LyricsOption) -> String {
        let named = [option.result.trackName, option.result.artistName]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " – ")
        return option.label.flatMap { $0.isEmpty ? nil : $0 } ?? (named.isEmpty ? option.candidate.title : named)
    }

    private static func detail(of option: LyricsOption) -> String {
        [
            source(of: option.source),
            option.result.syncedLyrics.map { $0.isEmpty ? "plain" : "synced" } ?? "plain",
            option.verification == .unverified ? "unverified" : nil,
            option.timingMayDrift ? "timing may drift" : nil,
        ]
        .compactMap { $0 }
        .joined(separator: " · ")
    }

    private static func source(of source: LyricsOption.Source) -> String {
        switch source {
        case .cache: "cached"
        case .lrclibExact: "LRCLIB"
        case .lrclibSearch: "LRCLIB search"
        case .customScript: "script"
        }
    }
}

extension Array {
    fileprivate subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
