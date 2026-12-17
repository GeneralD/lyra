import Combine
import Dependencies
import Foundation

public protocol TrackInteractor: Sendable {
    /// Emits once per track change, after metadata + lyrics resolution.
    var trackChange: AnyPublisher<TrackUpdate, Never> { get }
    /// Emits when artwork data changes.
    var artwork: AnyPublisher<Data?, Never> { get }
    /// Emits continuously for playback position updates.
    var playbackPosition: AnyPublisher<PlaybackPosition, Never> { get }
    var decodeEffectConfig: DecodeEffect { get }
    var textLayout: TextLayout { get }
    var artworkStyle: ArtworkStyle { get }
    /// Whether the menu bar item for choosing lyrics is shown. Follows the config live.
    var menuBarStyle: MenuBarStyle { get }

    /// What a person can pick between for the track on screen, and which they picked;
    /// `nil` while no track is resolved yet. Costs a full probe of every lyrics source,
    /// so call it when a person asks, not on every track change.
    func lyricsChoices() async -> LyricsChoices?
    /// Makes `option`, one of `choices`, the lyrics of the track those choices were listed
    /// for, now and on every later play of it. The new lyrics arrive through
    /// `trackChange`. Does nothing once another track is on screen.
    func select(_ option: LyricsOption, in choices: LyricsChoices) async
    /// Forgets the pick for the track `choices` were listed for so automatic resolution
    /// decides again. The lyrics that result arrive through `trackChange`. Does nothing
    /// once another track is on screen.
    func resetSelection(in choices: LyricsChoices) async
}

extension TrackInteractor {
    /// An interactor that does not read the config shows no menu bar item.
    public var menuBarStyle: MenuBarStyle { .init(enabled: false) }
    public func lyricsChoices() async -> LyricsChoices? { nil }
    public func select(_ option: LyricsOption, in choices: LyricsChoices) async {}
    public func resetSelection(in choices: LyricsChoices) async {}
}

public enum TrackInteractorKey: TestDependencyKey {
    public static let testValue: any TrackInteractor = UnimplementedTrackInteractor()
}

extension DependencyValues {
    public var trackInteractor: any TrackInteractor {
        get { self[TrackInteractorKey.self] }
        set { self[TrackInteractorKey.self] = newValue }
    }
}

private struct UnimplementedTrackInteractor: TrackInteractor {
    var trackChange: AnyPublisher<TrackUpdate, Never> { Empty().eraseToAnyPublisher() }
    var artwork: AnyPublisher<Data?, Never> { Empty().eraseToAnyPublisher() }
    var playbackPosition: AnyPublisher<PlaybackPosition, Never> { Empty().eraseToAnyPublisher() }
    var decodeEffectConfig: DecodeEffect { .init() }
    var textLayout: TextLayout { .init() }
    var artworkStyle: ArtworkStyle { .init() }
}
