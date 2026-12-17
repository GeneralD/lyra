@preconcurrency import AVFoundation
import AppKit
import Combine
import Dependencies
import Domain
import SwiftUI
import TestSupport
import Testing
import Views
import os

@testable import AppRouter
@testable import Presenters

private func sameLayout(_ lhs: ScreenLayout?, _ rhs: ScreenLayout) -> Bool {
    guard let lhs else { return false }
    return lhs.windowFrame == rhs.windowFrame
        && lhs.hostingFrame == rhs.hostingFrame
        && lhs.screenOrigin == rhs.screenOrigin
}

private func collectAll(_ stream: AsyncStream<ResolvedWallpaperItem>) async -> [ResolvedWallpaperItem] {
    await stream.reduce(into: [ResolvedWallpaperItem]()) { $0.append($1) }
}

private final class MutableScreenInteractor: ScreenInteractor, @unchecked Sendable {
    var screenSelector: ScreenSelector { .main }
    var screenDebounce: Double { 5 }
    var occlusionPauseEnabled: Bool = false
    var isOccludedToReturn: Bool = false
    private let screenChangesSubject = PassthroughSubject<Void, Never>()
    private var currentLayout: ScreenLayout

    init(layout: ScreenLayout) {
        currentLayout = layout
    }

    func resolveLayout() -> ScreenLayout {
        currentLayout
    }

    func resolveState(previousScreen: ScreenInfo?, wasPaused: Bool) async -> ScreenState {
        ScreenState(layout: currentLayout, isOccluded: isOccludedToReturn)
    }

    var screenChanges: AnyPublisher<Void, Never> {
        screenChangesSubject.eraseToAnyPublisher()
    }

    func updateLayout(_ layout: ScreenLayout) {
        currentLayout = layout
        screenChangesSubject.send(())
    }
}

private struct FixtureWallpaperInteractor: WallpaperInteractor {
    let wallpaperState: WallpaperState
    var rippleConfig: RippleStyle = .init(enabled: false)

    var playbackMode: WallpaperPlaybackMode { wallpaperState.mode }
    var wallpaperSource: WallpaperStyle? { nil }

    func resolvedWallpapers() -> AsyncStream<ResolvedWallpaperItem> {
        let items = wallpaperState.items
        return AsyncStream { continuation in
            for item in items { continuation.yield(item) }
            continuation.finish()
        }
    }

    var systemSleepChanges: AnyPublisher<SleepWakeEvent, Never> {
        Empty().eraseToAnyPublisher()
    }
}

private struct FixtureSpectrumInteractor: SpectrumInteractor {
    let spectrumStyle: SpectrumStyle

    var isCapturing: AnyPublisher<Bool, Never> { Empty().eraseToAnyPublisher() }
    func start() {}
    func stop() {}
    func magnitudes(barCount: Int) -> [Float] { Array(repeating: 0.5, count: barCount) }
}

/// A spectrum fake whose `isCapturing` signal is test-driven, so a router-level
/// test can put `SpectrumPresenter.isAnimating` into an observable "running"
/// state (#355 occlusion-pause wiring coverage).
private final class MutableSpectrumInteractor: SpectrumInteractor, @unchecked Sendable {
    let spectrumStyle: SpectrumStyle
    let capturingSubject = CurrentValueSubject<Bool, Never>(false)

    init(spectrumStyle: SpectrumStyle) {
        self.spectrumStyle = spectrumStyle
    }

    var isCapturing: AnyPublisher<Bool, Never> { capturingSubject.eraseToAnyPublisher() }
    func start() {}
    func stop() {}
    func magnitudes(barCount: Int) -> [Float] { Array(repeating: 0.5, count: barCount) }
}

private final class SpyConfigInteractor: ConfigInteractor, @unchecked Sendable {
    var startCallCount = 0
    var stopCallCount = 0
    private let appStyleSubject = PassthroughSubject<Void, Never>()

    var appStyleChanges: AnyPublisher<Void, Never> { appStyleSubject.eraseToAnyPublisher() }
    var invalidConfig: AnyPublisher<ConfigReloadFailure?, Never> { Just(nil).eraseToAnyPublisher() }

    func start() { startCallCount += 1 }
    func stop() { stopCallCount += 1 }

    func ping() { appStyleSubject.send(()) }
}

/// Wallpaper fake whose source and resolve results can change between config
/// reloads, so router tests can drive the "wallpaper removed by hot reload"
/// transition end-to-end.
private final class MutableSourceWallpaperInteractor: WallpaperInteractor, @unchecked Sendable {
    var source: WallpaperStyle?
    var items: [ResolvedWallpaperItem]

    init(source: WallpaperStyle?, items: [ResolvedWallpaperItem]) {
        self.source = source
        self.items = items
    }

    var wallpaperSource: WallpaperStyle? { source }
    var playbackMode: WallpaperPlaybackMode { .cycle }
    var rippleConfig: RippleStyle { .init(enabled: false) }

    func resolvedWallpapers() -> AsyncStream<ResolvedWallpaperItem> {
        let items = items
        return AsyncStream { continuation in
            for item in items { continuation.yield(item) }
            continuation.finish()
        }
    }

    var systemSleepChanges: AnyPublisher<SleepWakeEvent, Never> { Empty().eraseToAnyPublisher() }
}

private struct FixtureTrackInteractor: TrackInteractor, @unchecked Sendable {
    let title: String
    let artist: String
    let lyrics: [String]

    var trackChange: AnyPublisher<TrackUpdate, Never> {
        Just(
            TrackUpdate(
                title: title,
                artist: artist,
                lyrics: .plain(lyrics),
                lyricsState: .resolved
            )
        ).eraseToAnyPublisher()
    }

    var artwork: AnyPublisher<Data?, Never> {
        Just(nil).eraseToAnyPublisher()
    }

    var playbackPosition: AnyPublisher<PlaybackPosition, Never> {
        Empty().eraseToAnyPublisher()
    }

    var decodeEffectConfig: DecodeEffect { .init(duration: 0) }
    var textLayout: TextLayout { .init(decodeEffect: .init(duration: 0)) }
    var artworkStyle: ArtworkStyle { .init(opacity: 0) }
}

@Suite("AppLaunchEnvironment")
struct AppLaunchEnvironmentTests {
    @Test("parses UI test launch environment and lyrics lines")
    func parsesEnvironment() {
        let environment = AppLaunchEnvironment(
            environment: [
                .uiTestMode: "true",
                .lyricsTitle: "Test Song",
                .lyricsArtist: "Test Artist",
                .lyricsLines: "Line 1\nLine 2\n\nLine 3",
            ]
        )

        #expect(environment.isUITestMode)
        #expect(environment.title == "Test Song")
        #expect(environment.artist == "Test Artist")
        #expect(environment.lyricsLines == ["Line 1", "Line 2", "Line 3"])
    }

    @Test("uses stable defaults when environment is missing")
    func defaults() {
        let environment = AppLaunchEnvironment(environment: [:])

        #expect(!environment.isUITestMode)
        #expect(environment.title == "UI Test Song")
        #expect(environment.artist == "UI Test Artist")
        #expect(environment.lyricsLines == ["First UI test lyric", "Second UI test lyric"])
    }

    @Test("falls back to default lyrics when parsed lines are empty")
    func defaultsForEmptyLyrics() {
        let environment = AppLaunchEnvironment(
            environment: [
                .uiTestMode: "on",
                .lyricsLines: " \n \n",
            ]
        )

        #expect(environment.isUITestMode)
        #expect(environment.lyricsLines == ["First UI test lyric", "Second UI test lyric"])
    }
}

@MainActor
@Suite("AppDependencyBootstrap", .timeLimit(.minutes(1)))
struct AppDependencyBootstrapTests {
    @Test("injects fixture track data for presenters in UI test mode")
    func injectsFixtureTrackData() async {
        let bootstrap = AppDependencyBootstrap(
            launchEnvironment: .init(
                environment: [
                    .uiTestMode: "1",
                    .lyricsTitle: "Bootstrap Song",
                    .lyricsArtist: "Bootstrap Artist",
                    .lyricsLines: "Alpha\nBeta",
                ]
            )
        )

        let headerPresenter = withDependencies {
            bootstrap.apply(to: &$0)
        } operation: {
            HeaderPresenter()
        }
        let lyricsPresenter = withDependencies {
            bootstrap.apply(to: &$0)
        } operation: {
            LyricsPresenter()
        }

        headerPresenter.start()
        lyricsPresenter.start()
        await settle(headerPresenter.$displayTitle) { $0 == "Bootstrap Song" }
        await settle(headerPresenter.$displayArtist) { $0 == "Bootstrap Artist" }
        await settle(lyricsPresenter.$displayLyricLines) { $0 == ["Alpha", "Beta"] }
        await settle(lyricsPresenter.$lyricsState) { $0 == .success(.plain(["Alpha", "Beta"])) }

        #expect(headerPresenter.displayTitle == "Bootstrap Song")
        #expect(headerPresenter.displayArtist == "Bootstrap Artist")
        #expect(lyricsPresenter.displayLyricLines == ["Alpha", "Beta"])
        #expect(lyricsPresenter.lyricsState == .success(.plain(["Alpha", "Beta"])))
    }

    @Test("injects screen and wallpaper fixtures for app bootstrap")
    func injectsLayoutAndWallpaperFixtures() async throws {
        let bootstrap = AppDependencyBootstrap(
            launchEnvironment: .init(
                environment: [
                    .uiTestMode: "true",
                    .lyricsTitle: "Layout Song",
                    .lyricsArtist: "Layout Artist",
                ]
            )
        )

        let screenSelector = withDependencies {
            bootstrap.apply(to: &$0)
        } operation: {
            @Dependency(\.screenInteractor) var screenInteractor
            return screenInteractor.screenSelector
        }

        let layout = withDependencies {
            bootstrap.apply(to: &$0)
        } operation: {
            let presenter = AppPresenter()
            presenter.start()
            return presenter.layout
        }

        let (stream, mode): (AsyncStream<ResolvedWallpaperItem>, WallpaperPlaybackMode) = withDependencies {
            bootstrap.apply(to: &$0)
        } operation: {
            @Dependency(\.wallpaperInteractor) var wallpaperInteractor
            return (wallpaperInteractor.resolvedWallpapers(), wallpaperInteractor.playbackMode)
        }
        let wallpaper = WallpaperState(items: await collectAll(stream), mode: mode)

        let ripplePresenter = withDependencies {
            bootstrap.apply(to: &$0)
            $0.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
        } operation: {
            RipplePresenter()
        }
        ripplePresenter.start()

        #expect(screenSelector == .main)
        #expect(layout.windowFrame == CGRect(x: 0, y: 0, width: 1280, height: 720))
        #expect(layout.hostingFrame == CGRect(x: 0, y: 0, width: 1280, height: 720))
        #expect(layout.screenOrigin == .zero)
        #expect(wallpaper.items.isEmpty)
        #expect(ripplePresenter.isEnabled == false)
        #expect(ripplePresenter.rippleState != nil)
    }

    @Test("exposes stub screenDebounce / screenChanges / systemSleepChanges publishers")
    func exposesStubPublishers() {
        let bootstrap = AppDependencyBootstrap(
            launchEnvironment: .init(environment: [.uiTestMode: "1"])
        )

        let (debounce, screenChanges, sleepChanges) = withDependencies {
            bootstrap.apply(to: &$0)
        } operation: {
            @Dependency(\.screenInteractor) var screen
            @Dependency(\.wallpaperInteractor) var wallpaper
            return (screen.screenDebounce, screen.screenChanges, wallpaper.systemSleepChanges)
        }

        final class Counter: @unchecked Sendable {
            var screen = 0
            var sleep = 0
        }
        let counter = Counter()
        let c1 = screenChanges.sink { counter.screen += 1 }
        let c2 = sleepChanges.sink { _ in counter.sleep += 1 }

        #expect(debounce == 5)
        #expect(counter.screen == 0)  // Empty publisher emits nothing.
        #expect(counter.sleep == 0)
        c1.cancel()
        c2.cancel()
    }

    @MainActor
    @Test("UI-test screen fixture never reports occlusion, regardless of the previous verdict (#355)")
    func uiTestScreenFixtureNeverOccludes() async {
        let bootstrap = AppDependencyBootstrap(
            launchEnvironment: .init(environment: [.uiTestMode: "1"])
        )

        let screen = withDependencies {
            bootstrap.apply(to: &$0)
        } operation: {
            @Dependency(\.screenInteractor) var screen
            return screen
        }
        let enabled = screen.occlusionPauseEnabled
        let layout = screen.resolveLayout()
        let freshState = await screen.resolveState(previousScreen: nil, wasPaused: false)
        let pausedState = await screen.resolveState(previousScreen: nil, wasPaused: true)

        #expect(enabled == false)
        #expect(freshState.isOccluded == false)
        #expect(pausedState.isOccluded == false)
        #expect(freshState.layout == layout)
        #expect(pausedState.layout == layout)
        #expect(freshState.screen == nil)
    }

    @Test("UI-test mode turns the always-on starvation log off (#377)")
    func uiTestModeDisablesStallLog() {
        let bootstrap = AppDependencyBootstrap(
            launchEnvironment: .init(environment: [.uiTestMode: "1"])
        )

        // Start from an enabled log, as the UI-test host's live context would.
        let log = withDependencies {
            $0.mainLoopStallLog = SpyStallLog()
            bootstrap.apply(to: &$0)
        } operation: {
            @Dependency(\.mainLoopStallLog) var log
            return log
        }

        #expect(!log.isEnabled)
    }

    @Test("UI-test mode turns the always-on lyra.pid heartbeat off (#412)")
    func uiTestModeDisablesHeartbeat() {
        let bootstrap = AppDependencyBootstrap(
            launchEnvironment: .init(environment: [.uiTestMode: "1"])
        )

        // Start from an enabled writer, as the UI-test host's live context would.
        let writer = withDependencies {
            $0.daemonHeartbeatWriter = SpyHeartbeatWriter()
            bootstrap.apply(to: &$0)
        } operation: {
            @Dependency(\.daemonHeartbeatWriter) var writer
            return writer
        }

        #expect(!writer.isEnabled)
    }
}

/// An enabled stall log that keeps what it is given.
private final class SpyStallLog: DeveloperLog {
    let lines = Collector<String>()
    var isEnabled: Bool { true }
    func record(_ text: String) { lines.append(text) }
}

/// An enabled heartbeat writer that keeps what it is given.
private struct SpyHeartbeatWriter: DaemonHeartbeatWriter {
    let heartbeats = Collector<DaemonHeartbeat>()
    var isEnabled: Bool { true }
    func publish(_ heartbeat: DaemonHeartbeat) { heartbeats.append(heartbeat) }
}

@MainActor
@Suite("AppRouter", .timeLimit(.minutes(1)))
struct AppRouterTests {
    @Test("public init uses default factories")
    func publicInit() {
        let router = AppRouter()
        #expect(!hasValue(named: "appWindow", from: router))
    }

    @Test("default frame scheduler factory creates DisplayLinkDriver")
    func defaultFactoryCreatesDisplayLinkDriver() {
        let frameScheduler = AppRouter.defaultFrameSchedulerFactory(onFrame: { _ in })

        #expect(frameScheduler is DisplayLinkDriver)
    }

    @Test("default window factory creates AppWindow")
    func defaultFactoryCreatesAppWindow() {
        let bootstrap = AppDependencyBootstrap(
            launchEnvironment: .init(environment: [.uiTestMode: "true"])
        )
        let layout = ScreenLayout(
            windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
            hostingFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
            screenOrigin: .zero
        )

        let window = withDependencies {
            bootstrap.apply(to: &$0)
            $0.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
        } operation: {
            AppRouter.defaultWindowFactory(
                layout: layout,
                headerPresenter: HeaderPresenter(),
                lyricsPresenter: LyricsPresenter(),
                ripplePresenter: RipplePresenter(),
                spectrumPresenter: SpectrumPresenter(),
                wallpaperPresenter: WallpaperPresenter(),
                configStatusPresenter: nil
            )
        }

        #expect(window is AppWindow)

        // Drive the instance-level player wrappers on the real window: the
        // static layer plumbing is covered via SpyOverlayWindowSurface, and
        // this exercises the thin forwarding added for hot reload (#41 PR4).
        window.attachPlayerLayer(for: AVPlayer())
        window.detachPlayerLayer()
    }

    @Test("start builds the menu bar item and shows it once; stop closes it before its presenter stops (#423)")
    func menuBarWiring() {
        let host = SpyMenuBarHost()
        let presenters = OSAllocatedUnfairLock<[MenuBarPresenter]>(initialState: [])
        let router = AppRouter(
            launchEnvironment: .init(environment: [.uiTestMode: "true"]),
            windowFactory: { _, _, _, _, _, _, _ in SpyWindow() },
            frameSchedulerFactory: { _ in SpyFrameScheduler() },
            menuBarFactory: { presenter in
                presenters.withLock { $0.append(presenter) }
                return host
            }
        )

        router.start()
        router.start()
        #expect(presenters.withLock { $0.count } == 1)
        #expect(host.shows == 1)
        #expect(host.closes == 0)

        router.stop()
        #expect(host.closes == 1)
    }

    @Test("the default menu bar factory builds the status item controller")
    func defaultMenuBarFactory() {
        #expect(AppRouter.defaultMenuBarFactory(presenter: MenuBarPresenter()) is StatusItemController)
    }

    @Test("start applies bootstrap fixture graph and stop tears it down")
    func startAndStop() async throws {
        let window = SpyWindow()
        let driver = SpyFrameScheduler()

        let router = AppRouter(
            launchEnvironment: .init(
                environment: [
                    .uiTestMode: "true",
                    .lyricsTitle: "Router Song",
                    .lyricsArtist: "Router Artist",
                    .lyricsLines: "One\nTwo",
                ]
            ),
            windowFactory: { _, _, _, _, _, _, _ in window },
            frameSchedulerFactory: { onFrame in
                driver.onFrame = onFrame
                return driver
            }
        )

        router.start()
        let headerPresenter = try #require(value(named: "headerPresenter", from: router) as HeaderPresenter?)
        let lyricsPresenter = try #require(value(named: "lyricsPresenter", from: router) as LyricsPresenter?)
        await settle(headerPresenter.$displayTitle) { $0 == "Router Song" }
        await settle(headerPresenter.$displayArtist) { $0 == "Router Artist" }
        await settle(lyricsPresenter.$displayLyricLines) { $0 == ["One", "Two"] }

        let appPresenter: AppPresenter? = value(named: "appPresenter", from: router)
        let wallpaperPresenter: WallpaperPresenter? = value(named: "wallpaperPresenter", from: router)
        let ripplePresenter: RipplePresenter? = value(named: "ripplePresenter", from: router)
        let appWindow: AnyObject? = value(named: "appWindow", from: router)

        #expect(appPresenter?.layout.windowFrame == CGRect(x: 0, y: 0, width: 1280, height: 720))
        #expect(headerPresenter.displayTitle == "Router Song")
        #expect(headerPresenter.displayArtist == "Router Artist")
        #expect(lyricsPresenter.displayLyricLines == ["One", "Two"])
        #expect(wallpaperPresenter != nil)
        #expect(ripplePresenter != nil)
        #expect(appWindow === window)
        #expect(window.showCallCount == 1)
        #expect(driver.startCallCount == 1)

        driver.fire()

        router.stop()

        #expect(!hasValue(named: "appWindow", from: router))
        #expect(window.closeCallCount == 1)
        #expect(driver.stopCallCount == 1)
    }

    @Test("start ignores duplicate calls and stop clears router state")
    func startIsIdempotent() {
        let window = SpyWindow()
        let driver = SpyFrameScheduler()

        let router = AppRouter(
            launchEnvironment: .init(environment: [.uiTestMode: "true"]),
            windowFactory: { _, _, _, _, _, _, _ in window },
            frameSchedulerFactory: { onFrame in
                driver.onFrame = onFrame
                return driver
            }
        )

        router.start()
        router.start()

        #expect(window.showCallCount == 1)
        #expect(driver.startCallCount == 1)
        #expect(value(named: "appPresenter", from: router) as AppPresenter? != nil)

        router.stop()

        #expect(driver.stopCallCount == 1)
        #expect(!hasValue(named: "appPresenter", from: router))
        #expect(!hasValue(named: "headerPresenter", from: router))
        #expect(!hasValue(named: "lyricsPresenter", from: router))
        #expect(!hasValue(named: "wallpaperPresenter", from: router))
        #expect(!hasValue(named: "ripplePresenter", from: router))
        #expect(!hasValue(named: "frameScheduler", from: router))
        #expect(!hasValue(named: "appWindow", from: router))
    }

    @Test("start wires ConfigInteractor/ConfigStatusPresenter and stop tears the presenter down")
    func startAndStopWireConfigHotReload() {
        let window = SpyWindow()
        let driver = SpyFrameScheduler()
        let spy = SpyConfigInteractor()

        let router = AppRouter(
            bootstrap: AppDependencyBootstrap { dependencies in
                dependencies.screenInteractor = MutableScreenInteractor(
                    layout: ScreenLayout(
                        windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                        hostingFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                        screenOrigin: .zero
                    )
                )
                dependencies.trackInteractor = FixtureTrackInteractor(title: "Song", artist: "Artist", lyrics: ["L1"])
                dependencies.wallpaperInteractor = FixtureWallpaperInteractor(wallpaperState: .init(items: []))
                dependencies.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
                dependencies.continuousClock = ImmediateClock()
                dependencies.configInteractor = spy
            },
            windowFactory: { _, _, _, _, _, _, _ in window },
            frameSchedulerFactory: { onFrame in
                driver.onFrame = onFrame
                return driver
            }
        )

        router.start()

        // ConfigStatusPresenter (created inside the bootstrap scope) owns the
        // ConfigInteractor lifecycle now, so its start() arms the injected spy
        // — the wireframe no longer touches the Interactor layer directly.
        #expect(spy.startCallCount == 1)
        #expect(hasValue(named: "configStatusPresenter", from: router))

        router.stop()

        // configStatusPresenter.stop() disarms the same spy: because the
        // presenter captured the interactor in the bootstrap scope at
        // construction, the exact instance that was started is the one stopped.
        #expect(spy.stopCallCount == 1)
        #expect(!hasValue(named: "configStatusPresenter", from: router))
    }

    @Test("start runs the main-loop watch when the stall log is enabled, and stop ends it (#377)")
    func startAndStopRunMainLoopMonitor() async {
        let clock = RecordingClock(TestClock())
        let router = AppRouter(
            bootstrap: AppDependencyBootstrap { dependencies in
                dependencies.screenInteractor = MutableScreenInteractor(
                    layout: ScreenLayout(
                        windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                        hostingFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                        screenOrigin: .zero
                    )
                )
                dependencies.trackInteractor = FixtureTrackInteractor(title: "Song", artist: "Artist", lyrics: ["L1"])
                dependencies.wallpaperInteractor = FixtureWallpaperInteractor(wallpaperState: .init(items: []))
                dependencies.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
                // Never `ImmediateClock` here: with the log enabled, the watch would spin (#400).
                dependencies.continuousClock = clock
                dependencies.mainLoopStallLog = SpyStallLog()
            },
            windowFactory: { _, _, _, _, _, _, _ in SpyWindow() },
            frameSchedulerFactory: { _ in SpyFrameScheduler() }
        )

        router.start()

        // The watch's 2 s sleep is what proves its loop is running.
        #expect(await clock.waitForSleeps(of: .seconds(2), count: 1))
        #expect(hasValue(named: "mainLoopMonitor", from: router))

        router.stop()

        #expect(!hasValue(named: "mainLoopMonitor", from: router))
        #expect(await clock.waitForNoPendingSleeps(of: .seconds(2)))
        #expect(clock.cancelledCount(of: .seconds(2)) == 1)
    }

    @Test("with the default stall log and heartbeat writer, start leaves the main-loop watch idle (#377, #412)")
    func defaultStallLogLeavesMonitorIdle() throws {
        let router = AppRouter(
            launchEnvironment: .init(environment: [.uiTestMode: "true"]),
            windowFactory: { _, _, _, _, _, _, _ in SpyWindow() },
            frameSchedulerFactory: { _ in SpyFrameScheduler() }
        )

        router.start()
        defer { router.stop() }

        let monitor = try #require(value(named: "mainLoopMonitor", from: router) as MainLoopMonitor?)
        #expect(!monitor.isRunning)
    }

    @Test("start forwards layout changes and player attachment to the window")
    func startForwardsWindowSideEffects() async {
        let initialLayout = ScreenLayout(
            windowFrame: CGRect(x: 0, y: 0, width: 1280, height: 720),
            hostingFrame: CGRect(x: 0, y: 0, width: 1280, height: 720),
            screenOrigin: .zero
        )
        let updatedLayout = ScreenLayout(
            windowFrame: CGRect(x: 20, y: 10, width: 1440, height: 900),
            hostingFrame: CGRect(x: 24, y: 32, width: 1392, height: 836),
            screenOrigin: CGPoint(x: 20, y: 10)
        )
        let screenInteractor = MutableScreenInteractor(layout: initialLayout)
        let wallpaperInteractor = FixtureWallpaperInteractor(
            wallpaperState: .init(
                items: [.init(url: URL(fileURLWithPath: "/tmp/router-wallpaper.mp4"), scale: 1.4)])
        )
        let window = SpyWindow()
        let driver = SpyFrameScheduler()

        let router = AppRouter(
            bootstrap: AppDependencyBootstrap { dependencies in
                dependencies.screenInteractor = screenInteractor
                dependencies.trackInteractor = FixtureTrackInteractor(
                    title: "Router Song",
                    artist: "Router Artist",
                    lyrics: ["One", "Two"]
                )
                dependencies.wallpaperInteractor = wallpaperInteractor
                dependencies.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
                dependencies.continuousClock = ImmediateClock()
            },
            windowFactory: { _, _, _, _, _, _, _ in window },
            frameSchedulerFactory: { onFrame in
                driver.onFrame = onFrame
                return driver
            }
        )

        router.start()
        defer { router.stop() }

        await settle(window.$attachedPlayers) { $0.count == 1 }
        #expect(window.attachedPlayers.count == 1)
        #expect(window.appliedWallpaperScales.contains(1.4))
        #expect(driver.startedWindow === window)

        screenInteractor.updateLayout(updatedLayout)
        await settle(window.$appliedLayouts) { sameLayout($0.last, updatedLayout) }

        #expect(window.appliedLayouts.count == 1)
        #expect(sameLayout(window.appliedLayouts.last, updatedLayout))
    }

    @Test("config reload that removes the wallpaper detaches the player from the window")
    func wallpaperRemovalDetachesPlayer() async {
        let wallpaperInteractor = MutableSourceWallpaperInteractor(
            source: WallpaperStyle(
                items: [WallpaperItem(location: "/tmp/router-wallpaper.mp4", scale: 1.0)],
                mode: .cycle
            ),
            items: [.init(url: URL(fileURLWithPath: "/tmp/router-wallpaper.mp4"), scale: 1.0)]
        )
        let configInteractor = SpyConfigInteractor()
        let window = SpyWindow()
        let driver = SpyFrameScheduler()

        let router = AppRouter(
            bootstrap: AppDependencyBootstrap { dependencies in
                dependencies.screenInteractor = MutableScreenInteractor(
                    layout: ScreenLayout(
                        windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                        hostingFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                        screenOrigin: .zero
                    )
                )
                dependencies.trackInteractor = FixtureTrackInteractor(title: "Song", artist: "Artist", lyrics: ["L1"])
                dependencies.wallpaperInteractor = wallpaperInteractor
                dependencies.configInteractor = configInteractor
                dependencies.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
                dependencies.continuousClock = ImmediateClock()
            },
            windowFactory: { _, _, _, _, _, _, _ in window },
            frameSchedulerFactory: { onFrame in
                driver.onFrame = onFrame
                return driver
            }
        )

        router.start()
        defer { router.stop() }

        await settle(window.$attachedPlayers) { $0.count == 1 }
        #expect(window.attachedPlayers.count == 1)

        // The reload removed [wallpaper]: the source is now nil and the resolve
        // stream is empty, so the presenter clears the player and the router
        // must forward that to the window as a layer detach.
        wallpaperInteractor.source = nil
        wallpaperInteractor.items = []
        configInteractor.ping()

        await settle(window.$detachCallCount) { $0 == 1 }
        #expect(window.detachCallCount == 1)
    }

    @Test("frame scheduler tick runs through ripple-enabled callback branch (#278)")
    func frameTickWithRippleEnabled() async {
        let window = SpyWindow()
        let driver = SpyFrameScheduler()
        let wallpaperInteractor = FixtureWallpaperInteractor(
            wallpaperState: .init(items: []),
            rippleConfig: .init(enabled: true)
        )

        let router = AppRouter(
            bootstrap: AppDependencyBootstrap { dependencies in
                dependencies.screenInteractor = MutableScreenInteractor(
                    layout: ScreenLayout(
                        windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                        hostingFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                        screenOrigin: .zero
                    )
                )
                dependencies.trackInteractor = FixtureTrackInteractor(
                    title: "Song", artist: "Artist", lyrics: ["L1"]
                )
                dependencies.wallpaperInteractor = wallpaperInteractor
                dependencies.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
                dependencies.continuousClock = ImmediateClock()
            },
            windowFactory: { _, _, _, _, _, _, _ in window },
            frameSchedulerFactory: { onFrame in
                driver.onFrame = onFrame
                return driver
            }
        )

        router.start()
        defer { router.stop() }

        let ripplePresenter: RipplePresenter? = value(named: "ripplePresenter", from: router)
        #expect(ripplePresenter?.isEnabled == true)

        driver.fire()

        #expect(ripplePresenter?.rippleState != nil)
        #expect(driver.startCallCount == 1)
    }

    @Test("frame scheduler tick runs through spectrum-enabled callback branch (#304)")
    func frameTickWithSpectrumEnabled() async {
        let window = SpyWindow()
        let driver = SpyFrameScheduler()
        let router = AppRouter(
            bootstrap: AppDependencyBootstrap { dependencies in
                dependencies.screenInteractor = MutableScreenInteractor(
                    layout: ScreenLayout(
                        windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                        hostingFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                        screenOrigin: .zero))
                dependencies.trackInteractor = FixtureTrackInteractor(title: "Song", artist: "Artist", lyrics: ["L1"])
                dependencies.wallpaperInteractor = FixtureWallpaperInteractor(wallpaperState: .init(items: []))
                dependencies.spectrumInteractor = FixtureSpectrumInteractor(spectrumStyle: SpectrumStyle(enabled: true))
                dependencies.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
                dependencies.continuousClock = ImmediateClock()
            },
            windowFactory: { _, _, _, _, _, _, _ in window },
            frameSchedulerFactory: { onFrame in
                driver.onFrame = onFrame
                return driver
            }
        )
        router.start()
        defer { router.stop() }

        let spectrumPresenter: SpectrumPresenter? = value(named: "spectrumPresenter", from: router)
        #expect(spectrumPresenter?.isEnabled == true)

        driver.fire(frameInterval: 1.0 / 60.0)

        #expect(driver.startCallCount == 1)
    }

    @Test("occlusion transitions pause and resume the frame scheduler exactly once each (#355)")
    func occlusionPauseWiringPausesAndResumesFrameScheduler() async {
        let window = SpyWindow()
        let driver = SpyFrameScheduler()
        let screenInteractor = MutableScreenInteractor(
            layout: ScreenLayout(
                windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                hostingFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                screenOrigin: .zero
            )
        )
        let router = AppRouter(
            bootstrap: AppDependencyBootstrap { dependencies in
                dependencies.screenInteractor = screenInteractor
                dependencies.trackInteractor = FixtureTrackInteractor(title: "Song", artist: "Artist", lyrics: ["L1"])
                dependencies.wallpaperInteractor = FixtureWallpaperInteractor(wallpaperState: .init(items: []))
                dependencies.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
                dependencies.continuousClock = ImmediateClock()
            },
            windowFactory: { _, _, _, _, _, _, _ in window },
            frameSchedulerFactory: { onFrame in
                driver.onFrame = onFrame
                return driver
            }
        )

        router.start()
        defer { router.stop() }

        let appPresenter: AppPresenter? = value(named: "appPresenter", from: router)

        // Re-resolve with the same layout so only occlusion flips (#265's
        // screenChange trigger reasserts unconditionally, giving an immediate
        // re-evaluation without waiting on a poll tick).
        screenInteractor.isOccludedToReturn = true
        screenInteractor.updateLayout(screenInteractor.resolveLayout())

        await settle(driver.$pauseCallCount) { $0 == 1 }
        #expect(driver.pauseCallCount == 1)
        #expect(driver.resumeCallCount == 0)
        #expect(appPresenter?.isRenderingPaused == true)

        screenInteractor.isOccludedToReturn = false
        screenInteractor.updateLayout(screenInteractor.resolveLayout())

        await settle(driver.$resumeCallCount) { $0 == 1 }
        #expect(driver.resumeCallCount == 1)
        #expect(driver.pauseCallCount == 1)
        #expect(appPresenter?.isRenderingPaused == false)
    }

    @Test("a screen already covered at daemon startup pauses the frame scheduler without waiting for a tick (#355)")
    func occlusionPauseWiringPausesFrameSchedulerWhenAlreadyCoveredAtStartup() async {
        let window = SpyWindow()
        let driver = SpyFrameScheduler()
        let screenInteractor = MutableScreenInteractor(
            layout: ScreenLayout(
                windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                hostingFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                screenOrigin: .zero
            )
        )
        // The screen is already occluded before the daemon even starts —
        // AppPresenter.start() must evaluate this immediately (#355) rather
        // than waiting for the first poll tick or screenChanges signal, AND
        // AppRouter must still learn about it despite subscribing to
        // `onRenderingPausedChange` only after `appPresenter.start()`
        // returns (a naive fix would have that subscription's `dropFirst()`
        // silently swallow this startup verdict).
        screenInteractor.occlusionPauseEnabled = true
        screenInteractor.isOccludedToReturn = true

        let router = AppRouter(
            bootstrap: AppDependencyBootstrap { dependencies in
                dependencies.screenInteractor = screenInteractor
                dependencies.trackInteractor = FixtureTrackInteractor(title: "Song", artist: "Artist", lyrics: ["L1"])
                dependencies.wallpaperInteractor = FixtureWallpaperInteractor(wallpaperState: .init(items: []))
                dependencies.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
                dependencies.continuousClock = ImmediateClock()
            },
            windowFactory: { _, _, _, _, _, _, _ in window },
            frameSchedulerFactory: { onFrame in
                driver.onFrame = onFrame
                return driver
            }
        )

        router.start()
        defer { router.stop() }

        let appPresenter: AppPresenter? = value(named: "appPresenter", from: router)

        await settle(driver.$pauseCallCount) { $0 == 1 }
        #expect(driver.pauseCallCount == 1)
        #expect(driver.resumeCallCount == 0)
        #expect(appPresenter?.isRenderingPaused == true)
    }

    @Test("stop() while occlusion-paused does not crash or hang; a later start() begins un-paused (#355)")
    func stopWhileOcclusionPausedThenRestart() async {
        let window = SpyWindow()
        let driver = SpyFrameScheduler()
        let screenInteractor = MutableScreenInteractor(
            layout: ScreenLayout(
                windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                hostingFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                screenOrigin: .zero
            )
        )
        let router = AppRouter(
            bootstrap: AppDependencyBootstrap { dependencies in
                dependencies.screenInteractor = screenInteractor
                dependencies.trackInteractor = FixtureTrackInteractor(title: "Song", artist: "Artist", lyrics: ["L1"])
                dependencies.wallpaperInteractor = FixtureWallpaperInteractor(wallpaperState: .init(items: []))
                dependencies.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
                dependencies.continuousClock = ImmediateClock()
            },
            windowFactory: { _, _, _, _, _, _, _ in window },
            frameSchedulerFactory: { onFrame in
                driver.onFrame = onFrame
                return driver
            }
        )

        router.start()

        screenInteractor.isOccludedToReturn = true
        screenInteractor.updateLayout(screenInteractor.resolveLayout())
        await settle(driver.$pauseCallCount) { $0 == 1 }

        router.stop()

        router.start()
        defer { router.stop() }

        let appPresenter: AppPresenter? = value(named: "appPresenter", from: router)
        #expect(appPresenter?.isRenderingPaused == false)
    }

    @Test(
        "occlusion pause fans out past the frame scheduler to the wallpaper player, ripple, and spectrum presenters (#355)"
    )
    func occlusionPauseWiringFansOutToWallpaperRippleAndSpectrum() async throws {
        let window = SpyWindow()
        let driver = SpyFrameScheduler()
        let screenInteractor = MutableScreenInteractor(
            layout: ScreenLayout(
                windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                hostingFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                screenOrigin: .zero
            )
        )
        let spectrumInteractor = MutableSpectrumInteractor(spectrumStyle: SpectrumStyle(enabled: true))
        let wallpaperItem = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/occlusion-wiring.mp4"))

        let router = AppRouter(
            bootstrap: AppDependencyBootstrap { dependencies in
                dependencies.screenInteractor = screenInteractor
                dependencies.trackInteractor = FixtureTrackInteractor(title: "Song", artist: "Artist", lyrics: ["L1"])
                dependencies.wallpaperInteractor = FixtureWallpaperInteractor(
                    wallpaperState: .init(items: [wallpaperItem]),
                    rippleConfig: .init(enabled: true)
                )
                dependencies.spectrumInteractor = spectrumInteractor
                dependencies.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
                dependencies.continuousClock = ImmediateClock()
            },
            windowFactory: { _, _, _, _, _, _, _ in window },
            frameSchedulerFactory: { onFrame in
                driver.onFrame = onFrame
                return driver
            }
        )

        router.start()
        defer { router.stop() }

        let wallpaperPresenter: WallpaperPresenter? = value(named: "wallpaperPresenter", from: router)
        let ripplePresenter: RipplePresenter? = value(named: "ripplePresenter", from: router)
        let spectrumPresenter: SpectrumPresenter? = value(named: "spectrumPresenter", from: router)

        await settle(wallpaperPresenter!.$player) { $0 != nil }
        let player = try #require(wallpaperPresenter?.player)
        let rates = Collector<Float>()
        let rateCancellable = player.publisher(for: \.rate).sink { rates.append($0) }

        // Establish an observable "running" baseline for each fan-out target
        // before occluding, so the assertions below prove AppRouter actively
        // suspended them rather than observing state that was never live.
        await rates.settle { ($0.last ?? 0) > 0 }
        ripplePresenter?.handleMouseLocation(CGPoint(x: 100, y: 100))
        // The ripple rework (#421) removed the per-frame `isAnimating` flag:
        // rings animate as composited layers, so the observable wiring surface
        // is the occlusion hold itself. Baseline: not held.
        #expect(ripplePresenter?.isOcclusionPaused == false)
        // The spectrum animates only while it has bars to draw (#375), and the
        // bar count comes from the length the View reports once it lays out.
        // No View lays out here, so the test reports one in its place.
        spectrumPresenter?.updateBarTrackLength(40)
        spectrumInteractor.capturingSubject.send(true)
        #expect(await tickUntil(tick: { driver.fire() }, until: { spectrumPresenter?.isAnimating == true }))

        screenInteractor.isOccludedToReturn = true
        screenInteractor.updateLayout(screenInteractor.resolveLayout())
        await settle(driver.$pauseCallCount) { $0 == 1 }
        await rates.settle { $0.last == 0 }

        #expect(player.rate == 0)
        #expect(ripplePresenter?.isOcclusionPaused == true)
        #expect(spectrumPresenter?.isAnimating == false)

        // While still occluded, neither presenter's own per-frame input can
        // lift the hold — proving it is actively enforced by AppRouter's
        // wiring, not merely a one-shot side effect of the transition above.
        // For the ripple the proof is behavioral: a mouse move that would
        // normally spawn a ring must spawn nothing while occluded.
        let ripplesWhileOccluded = ripplePresenter?.rippleState?.ripples.count ?? 0
        ripplePresenter?.handleMouseLocation(CGPoint(x: 600, y: 400))
        #expect((ripplePresenter?.rippleState?.ripples.count ?? 0) == ripplesWhileOccluded)
        driver.fire()
        #expect(spectrumPresenter?.isAnimating == false)

        screenInteractor.isOccludedToReturn = false
        screenInteractor.updateLayout(screenInteractor.resolveLayout())
        await settle(driver.$resumeCallCount) { $0 == 1 }
        await rates.settle { ($0.last ?? 0) > 0 }

        #expect((player.rate) > 0)
        ripplePresenter?.handleMouseLocation(CGPoint(x: 600, y: 400))
        #expect(ripplePresenter?.isOcclusionPaused == false)
        #expect(await tickUntil(tick: { driver.fire() }, until: { spectrumPresenter?.isAnimating == true }))

        withExtendedLifetime(rateCancellable) {}
    }

    @MainActor
    final class SpyMenuBarHost: MenuBarHosting {
        private(set) var shows = 0
        private(set) var closes = 0
        func show() { shows += 1 }
        func close() { closes += 1 }
    }

    final class SpyWindow: OverlayWindow {
        var showCallCount = 0
        var closeCallCount = 0
        @Published var detachCallCount = 0
        @Published var appliedLayouts: [ScreenLayout] = []
        @Published var attachedPlayers: [AVPlayer] = []
        var appliedWallpaperScales: [Double] = []

        func show() {
            showCallCount += 1
        }

        func applyLayout(_ layout: ScreenLayout) {
            appliedLayouts.append(layout)
        }

        func attachPlayerLayer(for player: AVPlayer) {
            attachedPlayers.append(player)
        }

        func detachPlayerLayer() {
            detachCallCount += 1
        }

        func applyWallpaperScale(_ scale: Double) {
            appliedWallpaperScales.append(scale)
        }

        func close() {
            closeCallCount += 1
        }
    }

    final class SpyFrameScheduler: FrameScheduler {
        var startCallCount = 0
        var stopCallCount = 0
        @Published var pauseCallCount = 0
        @Published var resumeCallCount = 0
        var startedWindow: AnyObject?
        var onFrame: (@MainActor (Double) -> Void)?

        func start(in window: any OverlayWindow) {
            startCallCount += 1
            startedWindow = window
        }

        func stop() {
            stopCallCount += 1
        }

        func pause() {
            pauseCallCount += 1
        }

        func resume() {
            resumeCallCount += 1
        }

        func fire(frameInterval: Double = 1.0 / 60.0) {
            onFrame?(frameInterval)
        }
    }

    private func value<T>(named name: String, from object: Any) -> T? {
        guard
            let storedValue = Mirror(reflecting: object).children
                .first(where: { $0.label == name })?
                .value
        else { return nil }

        return unwrap(storedValue) as? T
    }

    private func unwrap(_ value: Any) -> Any? {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .optional else { return value }
        return mirror.children.first?.value
    }

    private func hasValue(named name: String, from object: Any) -> Bool {
        guard
            let storedValue = Mirror(reflecting: object).children
                .first(where: { $0.label == name })?
                .value
        else { return false }

        let mirror = Mirror(reflecting: storedValue)
        guard mirror.displayStyle == .optional else { return true }
        return mirror.children.first != nil
    }
}

@MainActor
@Suite("Accessibility hooks", .timeLimit(.minutes(1)))
struct AccessibilityHooksTests {
    private struct EnabledRippleWallpaperInteractor: WallpaperInteractor {
        var rippleConfig: RippleStyle { .init(enabled: true) }
        var playbackMode: WallpaperPlaybackMode { .cycle }
        var wallpaperSource: WallpaperStyle? { nil }
        func resolvedWallpapers() -> AsyncStream<ResolvedWallpaperItem> { AsyncStream { $0.finish() } }
        var systemSleepChanges: AnyPublisher<SleepWakeEvent, Never> { Empty().eraseToAnyPublisher() }
    }

    @Test("renders header, lyrics, overlay, and ripple test surfaces")
    func rendersViews() async {
        let bootstrap = AppDependencyBootstrap(
            launchEnvironment: .init(
                environment: [
                    .uiTestMode: "true",
                    .lyricsTitle: "Accessible Song",
                    .lyricsArtist: "Accessible Artist",
                    .lyricsLines: "First\nSecond",
                ]
            )
        )

        let headerPresenter = withDependencies {
            bootstrap.apply(to: &$0)
        } operation: {
            HeaderPresenter()
        }
        let lyricsPresenter = withDependencies {
            bootstrap.apply(to: &$0)
        } operation: {
            LyricsPresenter()
        }
        let overlayRipplePresenter = withDependencies {
            bootstrap.apply(to: &$0)
            $0.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
        } operation: {
            RipplePresenter()
        }
        let ripplePresenter = withDependencies {
            $0.wallpaperInteractor = EnabledRippleWallpaperInteractor()
            $0.date = .init { Date(timeIntervalSinceReferenceDate: 0) }
        } operation: {
            RipplePresenter()
        }
        let wallpaperPresenter = withDependencies {
            $0.wallpaperInteractor = EnabledRippleWallpaperInteractor()
        } operation: {
            WallpaperPresenter()
        }

        headerPresenter.start()
        lyricsPresenter.start()
        overlayRipplePresenter.start()
        ripplePresenter.start()
        defer {
            ripplePresenter.stop()
            overlayRipplePresenter.stop()
            lyricsPresenter.stop()
            headerPresenter.stop()
        }
        await settle(headerPresenter.$displayTitle) { $0 == "Accessible Song" }
        await settle(lyricsPresenter.$displayLyricLines) { $0 == ["First", "Second"] }

        render(HeaderView(presenter: headerPresenter), size: CGSize(width: 600, height: 120))
        render(LyricsColumnView(presenter: lyricsPresenter), size: CGSize(width: 600, height: 300))
        render(
            OverlayContentView(
                headerPresenter: headerPresenter,
                lyricsPresenter: lyricsPresenter,
                ripplePresenter: overlayRipplePresenter,
                spectrumPresenter: SpectrumPresenter(),
                wallpaperPresenter: wallpaperPresenter
            ),
            size: CGSize(width: 800, height: 500)
        )
        render(RippleView(presenter: ripplePresenter), size: CGSize(width: 400, height: 300))

        #expect(headerPresenter.displayTitle == "Accessible Song")
        #expect(lyricsPresenter.displayLyricLines == ["First", "Second"])
        #expect(ripplePresenter.rippleState != nil)
    }

    private func render<Content: View>(_ view: Content, size: CGSize) {
        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = CGRect(origin: .zero, size: size)
        hostingView.layoutSubtreeIfNeeded()
        _ = hostingView.fittingSize
    }
}
