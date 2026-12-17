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
    /// The listing in flight. Opening the menu again or stopping cancels it, so the probes of
    /// the sources that nobody waits for any more do not pile up.
    private(set) var listing: Task<Void, Never>?
    private var isOpen = false
    /// Title and artist of the last update, to tell a new track from a later update of the
    /// same one.
    private var lastTrack: TrackKey?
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
        // A new track leaves the options on the menu describing a track that is gone. The
        // interactor refuses a click on one, and the menu is made for the new track so the
        // person is not left looking at the old one.
        interactor.trackChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.trackChanged(to: TrackKey(title: $0.title, artist: $0.artist)) }
            .store(in: &cancellables)
        applyStyle()
    }

    public func stop() {
        cancellables.removeAll()
        listing?.cancel()
        listing = nil
        isOpen = false
        lastTrack = nil
        generation += 1
        choices = nil
        menu = .idle
        isVisible = false
    }

    /// The menu is about to open: list the options for the track that is playing.
    public func menuWillOpen() {
        isOpen = true
        list()
    }

    /// The menu closed. Nobody waits for the listing any more, so it stops; the options stay,
    /// because AppKit may close the menu before it sends the click that chose one.
    public func menuDidClose() {
        isOpen = false
        listing?.cancel()
        listing = nil
        generation += 1
    }

    /// The person picked the entry at `index`.
    public func choose(_ index: Int) {
        guard let choices, let option = choices.options[safe: index] else { return }
        Task { [interactor] in await interactor.select(option, in: choices) }
    }

    /// The person asked for automatic resolution again.
    public func reset() {
        guard case .choices(_, canReset: true) = menu, let choices else { return }
        Task { [interactor] in await interactor.resetSelection(in: choices) }
    }

    private func list() {
        listing?.cancel()
        generation += 1
        let opened = generation
        menu = .loading
        listing = Task { [weak self, interactor] in
            let found = await interactor.lyricsChoices()
            self?.show(found, opened: opened)
        }
    }

    private func show(_ found: LyricsChoices?, opened: Int) {
        guard generation == opened else { return }
        choices = found
        menu = found.map(Self.menu(for:)) ?? .idle
    }

    /// A different track makes an open menu list again and a closed one forget the old
    /// track's options. An update of the same track changes neither, except for an open
    /// menu with nothing listed: the track may only now have been resolved, and asking
    /// before that costs no probe.
    private func trackChanged(to track: TrackKey) {
        let isNew = track != lastTrack
        lastTrack = track
        guard isOpen else {
            guard isNew, menu != .idle else { return }
            listing?.cancel()
            listing = nil
            generation += 1
            choices = nil
            menu = .idle
            return
        }
        guard isNew || menu == .idle else { return }
        list()
    }

    private func applyStyle() {
        let enabled = interactor.menuBarStyle.enabled
        guard isVisible != enabled else { return }
        isVisible = enabled
    }
}

extension MenuBarPresenter {
    private static func menu(for choices: LyricsChoices) -> LyricsMenu {
        guard !choices.options.isEmpty else { return .empty }
        // Rows that read the same are told apart by the album and the length, which is
        // what separates one catalog row from another; a row that is already unique keeps
        // the short form.
        let rows = choices.options.map { (title: title(of: $0), detail: detail(of: $0)) }
        return .choices(
            choices.options.enumerated().map { index, option in
                let row = rows[index]
                let isAmbiguous = rows.filter { $0 == row }.count > 1
                return LyricsMenuEntry(
                    index: index,
                    title: row.title,
                    detail: isAmbiguous ? ([row.detail] + provenance(of: option)).joined(separator: " · ") : row.detail,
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

    // The album and the length of the row the lyrics came from, where it said.
    private static func provenance(of option: LyricsOption) -> [String] {
        [
            option.result.albumName.flatMap { $0.isEmpty ? nil : $0 },
            option.result.duration.flatMap { $0.isFinite && $0 >= 0 ? length(of: $0) : nil },
        ].compactMap { $0 }
    }

    private static func length(of seconds: Double) -> String {
        // Kept in `Double`: a length is external data, and `Int(_:)` traps on a finite
        // value outside its range.
        let whole = seconds.rounded()
        let minutes = (whole / 60).rounded(.down)
        let rest = whole.truncatingRemainder(dividingBy: 60)
        return String(format: "%.0f:%02.0f", minutes, rest)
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

private struct TrackKey: Equatable {
    let title: String?
    let artist: String?
}
