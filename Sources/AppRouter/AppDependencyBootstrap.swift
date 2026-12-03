@preconcurrency import Combine
import Dependencies
import Domain
import Foundation

#if DEBUG
    struct AppDependencyBootstrap {
        private let applyDependencies: (inout DependencyValues) -> Void

        init(launchEnvironment: AppLaunchEnvironment) {
            self.init { dependencies in
                guard launchEnvironment.isUITestMode else { return }

                let fixture = UITestLyricsFixture(
                    title: launchEnvironment.title,
                    artist: launchEnvironment.artist,
                    lyricsLines: launchEnvironment.lyricsLines
                )
                dependencies.screenInteractor = UITestScreenInteractor()
                dependencies.trackInteractor = UITestTrackInteractor(fixture: fixture)
                dependencies.wallpaperInteractor = UITestWallpaperInteractor()
                // Pin to the live clock so unit tests that exercise this bootstrap
                // don't trip swift-dependencies' unimplemented test value when a
                // presenter (e.g. WallpaperPresenter loading-indicator debounce)
                // touches `continuousClock`. UI tests run as a separate process
                // and would already get the live value.
                dependencies.continuousClock = ContinuousClock()
                // The UI-test host runs in a live context, where these keys resolve to the
                // real, always-on `starvation.log` (#377) and `lyra.pid` heartbeat (#412). A UI
                // test must write to neither, and with both off the main-loop watch stays idle.
                dependencies.mainLoopStallLog = MainLoopStallLogKey.testValue
                dependencies.daemonHeartbeatWriter = DaemonHeartbeatWriterKey.testValue
            }
        }

        init(apply applyDependencies: @escaping (inout DependencyValues) -> Void) {
            self.applyDependencies = applyDependencies
        }

        func apply(to dependencies: inout DependencyValues) {
            applyDependencies(&dependencies)
        }
    }

    struct UITestLyricsFixture: Sendable, Equatable {
        let title: String
        let artist: String
        let lyricsLines: [String]

        var trackUpdate: TrackUpdate {
            TrackUpdate(
                title: title,
                artist: artist,
                lyrics: .plain(lyricsLines),
                lyricsState: .resolved
            )
        }
    }

    private struct UITestScreenInteractor: ScreenInteractor {
        var screenSelector: ScreenSelector { .main }
        var screenDebounce: Double { 5 }
        var occlusionPauseEnabled: Bool { false }
        var screenChanges: AnyPublisher<Void, Never> { Empty().eraseToAnyPublisher() }

        func resolveLayout() -> ScreenLayout {
            .init(
                windowFrame: .init(x: 0, y: 0, width: 1280, height: 720),
                hostingFrame: .init(x: 0, y: 0, width: 1280, height: 720),
                screenOrigin: .zero
            )
        }

        func resolveState(previousScreen: ScreenInfo?, wasPaused: Bool) async -> ScreenState {
            ScreenState(layout: resolveLayout(), isOccluded: false)
        }
    }

    private final class UITestTrackInteractor: TrackInteractor, @unchecked Sendable {
        let trackChange: AnyPublisher<TrackUpdate, Never>
        let artwork: AnyPublisher<Data?, Never>
        let playbackPosition: AnyPublisher<PlaybackPosition, Never>
        let decodeEffectConfig: DecodeEffect
        let textLayout: TextLayout
        let artworkStyle: ArtworkStyle

        init(fixture: UITestLyricsFixture) {
            let decodeEffect = DecodeEffect(duration: 0)
            trackChange = Just(fixture.trackUpdate).eraseToAnyPublisher()
            artwork = Just(nil).eraseToAnyPublisher()
            playbackPosition = Just(PlaybackPosition(rawElapsed: nil, timestamp: nil, playbackRate: 0)).eraseToAnyPublisher()
            decodeEffectConfig = decodeEffect
            textLayout = TextLayout(decodeEffect: decodeEffect)
            artworkStyle = ArtworkStyle(opacity: 0)
        }
    }

    private struct UITestWallpaperInteractor: WallpaperInteractor {
        var playbackMode: WallpaperPlaybackMode { .cycle }
        var wallpaperSource: WallpaperStyle? { nil }
        func resolvedWallpapers() -> AsyncStream<ResolvedWallpaperItem> {
            AsyncStream { $0.finish() }
        }
        var rippleConfig: RippleStyle { .init(enabled: false) }
        var systemSleepChanges: AnyPublisher<SleepWakeEvent, Never> { Empty().eraseToAnyPublisher() }
    }
#else
    struct AppDependencyBootstrap {
        private let applyDependencies: (inout DependencyValues) -> Void

        init(launchEnvironment: AppLaunchEnvironment) {
            self.init(apply: { _ in })
        }

        init(apply applyDependencies: @escaping (inout DependencyValues) -> Void) {
            self.applyDependencies = applyDependencies
        }

        func apply(to dependencies: inout DependencyValues) {
            applyDependencies(&dependencies)
        }
    }
#endif
