@preconcurrency import Combine
import Dependencies
import Domain
import Foundation

/// Implementation of the `TrackInteractor` that manages the reactive track and artwork pipeline.
///
/// It observes now-playing information, resolves metadata and lyrics, and handles
/// artwork state preservation across track updates.
public final class TrackInteractorImpl: @unchecked Sendable {
    private let playbackService: any PlaybackUseCase
    private let lyricsService: any LyricsUseCase
    private let metadataService: any MetadataUseCase
    private let configService: any ConfigUseCase
    @Dependency(\.continuousClock) private var clock
    private let resolution: TrackResolutionState
    /// Every resolved-lyrics update, whether the pipeline fetched it or a person picked it.
    /// They all pass through `TrackResolutionState`, which sends them only while the track
    /// they were computed for is still the one on screen, so they cannot overtake a newer
    /// track or each other.
    private let lyricsUpdates = PassthroughSubject<TrackUpdate, Never>()

    private lazy var shared = nowPlayingPublisher.share()

    /// How long a run of `nil` now-playing events must persist before the
    /// overlay clears. A `nil` means no client reported a title — the source
    /// app quit — while a paused client keeps reporting `rate = 0` info and a
    /// muted one still arrives with its title (#132), so neither pause nor
    /// mute ever produces it. The grace absorbs transient gaps (track-switch
    /// flashes, a MediaRemote hiccup) that would otherwise flicker the
    /// display (#360).
    private static let clearGrace: Duration = .seconds(5)

    /// What one upstream event means for `activeNowPlaying`.
    private enum ScanEvent {
        /// A titled client answered but the report must not change the
        /// display (e.g. mute's artist-dropped report). It still proves the
        /// source is alive, so it cancels a pending clear while emitting
        /// nothing itself.
        case suppressed
        /// The first `nil` of a run — arms the grace task.
        case gone
        /// An ordinary active element.
        case track(NowPlaying)
    }

    /// The active now-playing element, or `nil` once no titled client has
    /// been seen for `clearGrace`. Downstream `nil` is the display's clear
    /// boundary. The scan classifies each upstream event into a `ScanEvent`
    /// (or no event at all for a `nil` repeated inside one run — the armed
    /// grace must not be re-armed on every polling tick or it could never
    /// fire). `.suppressed` reaches `switchToLatest` as an `Empty` publisher,
    /// so a mute-style report cancels a pending clear without producing
    /// output — dropping it earlier would leave a live display to be cleared
    /// by a timer that the client's presence already invalidated (#361
    /// review). Nothing else dedups here: pause (rate → 0) must still reach
    /// `playbackPosition`.
    private lazy var activeNowPlaying: AnyPublisher<NowPlaying?, Never> =
        shared
        .scan(
            (lastTrack: NowPlaying?.none, inNilRun: false, emit: ScanEvent?.none)
        ) { state, incoming in
            guard let incoming else {
                return (
                    lastTrack: state.lastTrack,
                    inNilRun: true,
                    emit: state.inNilRun ? nil : .gone
                )
            }
            // Same title with the artist newly empty (e.g. system volume
            // mute): suppress the report, keeping the previous full report.
            let suppressed =
                state.lastTrack.map { last in
                    incoming.title == last.title
                        && !(last.artist ?? "").isEmpty
                        && (incoming.artist ?? "").isEmpty
                } ?? false
            return (
                lastTrack: incoming,
                inNilRun: false,
                emit: suppressed ? .suppressed : .track(incoming)
            )
        }
        .compactMap { $0.emit }
        .map { [weak self] event -> AnyPublisher<NowPlaying?, Never> in
            guard let self else { return Empty().eraseToAnyPublisher() }
            switch event {
            case .suppressed:
                return Empty().eraseToAnyPublisher()
            case .gone:
                return clearedAfterGrace()
            case .track(let info):
                return Just(info as NowPlaying?).eraseToAnyPublisher()
            }
        }
        .switchToLatest()
        .share()
        .eraseToAnyPublisher()

    /// A publisher that emits `TrackUpdate` events whenever the active track
    /// changes, and one `.idle` update when the source has gone away for
    /// `clearGrace` — presenters treat it as "clear title, artist and
    /// lyrics" (#360).
    public lazy var trackChange: AnyPublisher<TrackUpdate, Never> =
        // A merge finishes only when both sides have, and the subject of lyrics never ends
        // on its own: it ends with the resolution pipeline, so `trackChange` still finishes
        // when the playback source does.
        resolvedTracks
        .handleEvents(receiveCompletion: { [lyricsUpdates] _ in lyricsUpdates.send(completion: .finished) })
        .merge(with: lyricsUpdates)
        .share()
        .eraseToAnyPublisher()

    private lazy var resolvedTracks: AnyPublisher<TrackUpdate, Never> =
        activeNowPlaying
        .removeDuplicates(by: Self.sameOptionalTrack)
        .map { [weak self] info -> AnyPublisher<TrackUpdate, Never> in
            guard let self else { return Empty().eraseToAnyPublisher() }
            guard let info else {
                _ = resolution.begin()
                return Just(TrackUpdate(lyricsState: .idle)).eraseToAnyPublisher()
            }
            return resolveTrack(from: info)
        }
        .switchToLatest()
        .eraseToAnyPublisher()

    /// Keeps the last known artwork while the track is unchanged: system
    /// re-broadcasts (e.g. during display reconfiguration) often omit the
    /// artwork bytes, and a raw `map(\.artworkData)` would blank the artwork
    /// until the next event that happens to carry them (#265). A track change
    /// without artwork still clears it — as does the `nil` clear boundary,
    /// which emits `nil` data (#360).
    public lazy var artwork: AnyPublisher<Data?, Never> =
        activeNowPlaying
        .scan((track: NowPlaying?.none, data: Data?.none)) { state, incoming in
            guard let incoming else { return (track: nil, data: nil) }
            let isSameTrack = state.track.map { $0.title != nil && Self.sameTrack($0, incoming) } ?? false
            return (track: incoming, data: incoming.artworkData ?? (isSameTrack ? state.data : nil))
        }
        .map(\.data)
        .removeDuplicates()
        .eraseToAnyPublisher()

    /// Returns `true` when two `NowPlaying` values represent the same track.
    /// Treats `nil` and empty-string artist as the same value, so transitions
    /// between them (e.g. system volume mute) are not seen as track changes.
    static func sameTrack(_ lhs: NowPlaying, _ rhs: NowPlaying) -> Bool {
        let lhsArtist = lhs.artist ?? ""
        let rhsArtist = rhs.artist ?? ""
        guard !lhsArtist.isEmpty, !rhsArtist.isEmpty else {
            return lhs.title == rhs.title
        }
        return lhs.title == rhs.title && lhsArtist == rhsArtist
    }

    /// Returns `true` when two optional `NowPlaying` values carry the same
    /// track — `nil == nil`, so a source-gone run dedups to one boundary,
    /// while `nil` vs a track is distinct so a resumed track re-resolves.
    static func sameOptionalTrack(_ lhs: NowPlaying?, _ rhs: NowPlaying?) -> Bool {
        switch (lhs, rhs) {
        case (.none, .none): return true
        // A report that names the artist after one that had none is a track that has just
        // become resolvable; the reverse (a mute report) is the same track.
        case (.some(let l), .some(let r)): return sameTrack(l, r) && !(lacksArtist(l) && !lacksArtist(r))
        default: return false
        }
    }

    private static func lacksArtist(_ info: NowPlaying) -> Bool { info.artist?.isEmpty ?? true }

    /// Emits a single `nil` after `clearGrace`, unless a new element supersedes
    /// it first (the enclosing `switchToLatest` cancels this task). Runs on the
    /// injected clock so tests advance it deterministically.
    private func clearedAfterGrace() -> AnyPublisher<NowPlaying?, Never> {
        let clock = self.clock
        return TaskPublisher { emitter in
            try? await clock.sleep(for: Self.clearGrace)
            guard !Task.isCancelled else { return }
            try await emitter.send(nil)
        }
        .eraseToAnyPublisher()
    }

    /// A publisher that emits the current playback position.
    public lazy var playbackPosition: AnyPublisher<PlaybackPosition, Never> =
        activeNowPlaying
        .compactMap { $0 }
        .map { np in
            PlaybackPosition(
                rawElapsed: np.rawElapsed, timestamp: np.timestamp, playbackRate: np.playbackRate)
        }
        .eraseToAnyPublisher()

    public convenience init() {
        self.init(resolution: TrackResolutionState())
    }

    init(resolution: TrackResolutionState) {
        self.resolution = resolution
        @Dependency(\.playbackUseCase) var playback
        @Dependency(\.lyricsUseCase) var lyrics
        @Dependency(\.metadataUseCase) var metadata
        @Dependency(\.configUseCase) var config
        self.playbackService = playback
        self.lyricsService = lyrics
        self.metadataService = metadata
        self.configService = config
    }
}

extension TrackInteractorImpl: TrackInteractor {
    public var decodeEffectConfig: DecodeEffect {
        configService.appStyle.text.decodeEffect
    }

    public var textLayout: TextLayout {
        configService.appStyle.text
    }

    public var artworkStyle: ArtworkStyle {
        configService.appStyle.artwork
    }

    public var menuBarStyle: MenuBarStyle {
        configService.appStyle.menuBar
    }
}

extension TrackInteractorImpl {
    private var nowPlayingPublisher: AnyPublisher<NowPlaying?, Never> {
        let playback = playbackService
        return TaskPublisher { emitter in
            for await info in playback.observeNowPlaying() {
                guard !Task.isCancelled else { return }
                try await emitter.send(info)
            }
        }
        .eraseToAnyPublisher()
    }

    private func resolveTrack(from info: NowPlaying) -> AnyPublisher<TrackUpdate, Never> {
        let loading = TrackUpdate(
            title: info.title,
            artist: info.artist,
            lyricsState: .loading
        )

        // Every track starts a new epoch, one with no title or artist included: it has
        // nothing to resolve, but the previous track's context must not outlive it.
        let resolution = self.resolution
        let epoch = resolution.begin()

        guard let title = info.title, let artist = info.artist else {
            return Just(loading).eraseToAnyPublisher()
        }

        let rawTrack = Track(title: title, artist: artist, duration: info.duration)
        let metadata = metadataService
        let lyrics = lyricsService
        let updates = lyricsUpdates
        let clock = self.clock
        let aiConfigured = configService.appStyle.ai != nil

        return Just(loading)
            .append(
                TaskPublisher { emitter in
                    try? await clock.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }

                    // AI cache miss with an endpoint configured means
                    // `resolveCandidates` will make a live API call — signal the
                    // header to show its processing indicator for the round-trip (#57).
                    if aiConfigured, await metadata.isAIMetadataCached(track: rawTrack) == false {
                        guard !Task.isCancelled else { return }
                        try await emitter.send(
                            TrackUpdate(
                                title: title,
                                artist: artist,
                                lyricsState: .loading,
                                aiResolving: true
                            ))
                    }

                    let candidates = await metadata.resolveCandidates(track: rawTrack)
                    guard !Task.isCancelled else { return }

                    let resolvedTitle = candidates.first?.title ?? title
                    let resolvedArtist =
                        candidates.first.map(\.artist).flatMap { $0.isEmpty ? nil : $0 }
                        ?? artist

                    try await emitter.send(
                        TrackUpdate(
                            title: resolvedTitle,
                            artist: resolvedArtist,
                            lyricsState: .loading
                        ))

                    // Always go through the candidates path, matching
                    // `TrackHandlerImpl.infoWithLyrics`. Only that path
                    // validates before caching and re-validates on read;
                    // the single-track entry point does neither, so an
                    // empty-candidates fallback into it could store a
                    // loosely-matched LRCLIB row that then poisons every
                    // later play (#326).
                    let lookup = candidates.isEmpty ? [rawTrack] : candidates
                    resolution.attach(track: rawTrack, candidates: lookup, epoch: epoch)
                    await Self.publishSettledLyrics(
                        for: .init(epoch: epoch, track: rawTrack, candidates: lookup),
                        resolution: resolution, lyrics: lyrics, updates: updates)
                }
            )
            .eraseToAnyPublisher()
    }
}

extension TrackInteractorImpl {
    public func lyricsChoices() async -> LyricsChoices? {
        guard let context = resolution.context else { return nil }
        let listed = await lyricsService.lyricsChoices(for: context.track, candidates: context.candidates)
        // The track may have changed while every source was being probed; the choices
        // are for the one that was on screen when they were asked for.
        return resolution.isCurrent(epoch: context.epoch) ? renderable(listed, resolution: context.epoch) : nil
    }

    // What cannot be shown is not offered: a script's `synced_lyrics` that is not LRC and
    // comes with no plain text decodes fine, then parses to nothing, and picking it would
    // store a result that leaves the screen empty on every later play. An unverified
    // option is still offered; doubt about the match is not a parse failure.
    private func renderable(_ choices: LyricsChoices, resolution: Int) -> LyricsChoices {
        let lyrics = lyricsService
        let kept = choices.options.enumerated().filter { lyrics.parseLyricsContent(from: $0.element.result) != nil }
        return LyricsChoices(
            options: kept.map(\.element),
            selectedIndex: choices.selectedIndex.flatMap { chosen in kept.firstIndex { $0.offset == chosen } },
            resolution: resolution)
    }

    public func select(_ option: LyricsOption, in choices: LyricsChoices) async {
        let (resolution, lyrics, updates) = (self.resolution, lyricsService, lyricsUpdates)
        await resolution.serialized {
            // The menu that offered this option was made for one track; the track on screen
            // by the time this runs may be another, and the pick belongs to the first.
            guard let context = resolution.context, context.epoch == choices.resolution else { return }
            guard lyrics.parseLyricsContent(from: option.result) != nil else { return }
            guard await lyrics.select(option, for: context.track) else { return }
            let update = Self.update(
                for: option.result, title: context.track.title, artist: context.track.artist, lyrics: lyrics)
            _ = resolution.publishChoice(epoch: context.epoch) { updates.send(update) }
        }
    }

    public func resetSelection(in choices: LyricsChoices) async {
        let (resolution, lyrics, updates) = (self.resolution, lyricsService, lyricsUpdates)
        await resolution.serialized {
            guard let context = resolution.context, context.epoch == choices.resolution else { return }
            guard await lyrics.resetSelection(for: context.track) else { return }
            // Moves the version first: a fetch already running for this track resolved
            // against the pick that is gone, and must run again instead of publishing it.
            guard resolution.forgetChoice(epoch: context.epoch) else { return }
            await Self.publishSettledLyrics(for: context, resolution: resolution, lyrics: lyrics, updates: updates)
        }
    }

    /// Fetches the lyrics for the context's track and publishes them, fetching again for
    /// as long as a pick is stored or forgotten while the fetch runs — the pick is
    /// consulted first, so the next run returns it. Publishing compares the epoch and the
    /// choice version in the critical section that sends, so a stale answer never reaches
    /// the screen; a track that has since changed ends the work without publishing.
    private static func publishSettledLyrics(
        for context: TrackResolutionState.Context, resolution: TrackResolutionState, lyrics: any LyricsUseCase,
        updates: PassthroughSubject<TrackUpdate, Never>
    ) async {
        let version = resolution.choiceVersion
        let result = await lyrics.fetchLyrics(for: context.track, candidates: context.candidates)
        guard !Task.isCancelled else { return }
        let update = Self.update(
            for: result, title: context.track.title, artist: context.track.artist, lyrics: lyrics)
        let publication = resolution.publish(epoch: context.epoch, expecting: version) { updates.send(update) }
        guard publication == .outdated else { return }
        await publishSettledLyrics(for: context, resolution: resolution, lyrics: lyrics, updates: updates)
    }

    /// The update a resolved result becomes. The raw title and artist stand in for
    /// whatever the result leaves out.
    private static func update(
        for result: LyricsResult, title: String, artist: String, lyrics: any LyricsUseCase
    ) -> TrackUpdate {
        let content = lyrics.parseLyricsContent(from: result)
        return TrackUpdate(
            title: result.trackName.flatMap { $0.isEmpty ? nil : $0 } ?? title,
            artist: result.artistName.flatMap { $0.isEmpty ? nil : $0 } ?? artist,
            lyrics: content,
            lyricsState: content != nil ? .resolved : .notFound
        )
    }
}
