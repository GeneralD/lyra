import CoreGraphics
import Dependencies
import Domain
import Presenters
import Views

/// Wireframe: creates Presenters, builds window, manages lifecycle.
@MainActor
public final class AppRouter {
    private let bootstrap: AppDependencyBootstrap
    private let windowFactory:
        @MainActor (
            ScreenLayout, HeaderPresenter, LyricsPresenter, RipplePresenter, SpectrumPresenter, WallpaperPresenter,
            ConfigStatusPresenter?
        )
            -> any OverlayWindow
    private let frameSchedulerFactory: @MainActor (@escaping @MainActor (Double) -> Void) -> any FrameScheduler
    private let menuBarFactory: @MainActor (MenuBarPresenter) -> (any MenuBarHosting)?
    private var appPresenter: AppPresenter?
    private var headerPresenter: HeaderPresenter?
    private var lyricsPresenter: LyricsPresenter?
    private var wallpaperPresenter: WallpaperPresenter?
    private var ripplePresenter: RipplePresenter?
    private var spectrumPresenter: SpectrumPresenter?
    private var configStatusPresenter: ConfigStatusPresenter?
    private var menuBarPresenter: MenuBarPresenter?
    private var menuBarHost: (any MenuBarHosting)?

    private var appWindow: (any OverlayWindow)?
    private var frameScheduler: (any FrameScheduler)?
    private var mainLoopMonitor: MainLoopMonitor?

    static func defaultFrameSchedulerFactory(
        onFrame: @escaping @MainActor (Double) -> Void
    ) -> any FrameScheduler {
        DisplayLinkDriver(onFrame: onFrame)
    }

    static func defaultWindowFactory(
        layout: ScreenLayout,
        headerPresenter: HeaderPresenter,
        lyricsPresenter: LyricsPresenter,
        ripplePresenter: RipplePresenter,
        spectrumPresenter: SpectrumPresenter,
        wallpaperPresenter: WallpaperPresenter,
        configStatusPresenter: ConfigStatusPresenter?
    ) -> any OverlayWindow {
        AppWindow(
            initialLayout: layout,
            headerPresenter: headerPresenter,
            lyricsPresenter: lyricsPresenter,
            ripplePresenter: ripplePresenter,
            spectrumPresenter: spectrumPresenter,
            wallpaperPresenter: wallpaperPresenter,
            configStatusPresenter: configStatusPresenter
        )
    }

    static func defaultMenuBarFactory(presenter: MenuBarPresenter) -> (any MenuBarHosting)? {
        StatusItemController(presenter: presenter)
    }

    public convenience init(launchEnvironment: AppLaunchEnvironment = .current) {
        self.init(
            bootstrap: AppDependencyBootstrap(launchEnvironment: launchEnvironment),
            windowFactory: Self.defaultWindowFactory,
            frameSchedulerFactory: Self.defaultFrameSchedulerFactory,
            menuBarFactory: Self.defaultMenuBarFactory
        )
    }

    convenience init(
        launchEnvironment: AppLaunchEnvironment,
        windowFactory:
            @escaping @MainActor (
                ScreenLayout, HeaderPresenter, LyricsPresenter, RipplePresenter, SpectrumPresenter, WallpaperPresenter,
                ConfigStatusPresenter?
            ) -> any OverlayWindow,
        frameSchedulerFactory: @escaping @MainActor (@escaping @MainActor (Double) -> Void) -> any FrameScheduler,
        menuBarFactory: @escaping @MainActor (MenuBarPresenter) -> (any MenuBarHosting)? = { _ in nil }
    ) {
        self.init(
            bootstrap: AppDependencyBootstrap(launchEnvironment: launchEnvironment),
            windowFactory: windowFactory,
            frameSchedulerFactory: frameSchedulerFactory,
            menuBarFactory: menuBarFactory
        )
    }

    init(
        bootstrap: AppDependencyBootstrap,
        windowFactory:
            @escaping @MainActor (
                ScreenLayout, HeaderPresenter, LyricsPresenter, RipplePresenter, SpectrumPresenter, WallpaperPresenter,
                ConfigStatusPresenter?
            ) -> any OverlayWindow,
        frameSchedulerFactory: @escaping @MainActor (@escaping @MainActor (Double) -> Void) -> any FrameScheduler,
        menuBarFactory: @escaping @MainActor (MenuBarPresenter) -> (any MenuBarHosting)? = { _ in nil }
    ) {
        self.bootstrap = bootstrap
        self.windowFactory = windowFactory
        self.frameSchedulerFactory = frameSchedulerFactory
        self.menuBarFactory = menuBarFactory
    }

    public func start() {
        guard appWindow == nil, frameScheduler == nil else { return }

        withBootstrap {
            let appPresenter = AppPresenter()
            let headerPresenter = HeaderPresenter()
            let lyricsPresenter = LyricsPresenter()
            let wallpaperPresenter = WallpaperPresenter()
            self.appPresenter = appPresenter
            self.headerPresenter = headerPresenter
            self.lyricsPresenter = lyricsPresenter
            self.wallpaperPresenter = wallpaperPresenter

            appPresenter.start()
            let layout = appPresenter.layout
            let ripplePresenter = RipplePresenter(
                screenRect: CGRect(origin: layout.screenOrigin, size: layout.hostingFrame.size))
            self.ripplePresenter = ripplePresenter
            let spectrumPresenter = SpectrumPresenter()
            self.spectrumPresenter = spectrumPresenter
            let configStatusPresenter = ConfigStatusPresenter()
            self.configStatusPresenter = configStatusPresenter
            let menuBarPresenter = MenuBarPresenter()
            self.menuBarPresenter = menuBarPresenter

            headerPresenter.start()
            lyricsPresenter.start()
            ripplePresenter.start()
            spectrumPresenter.start()
            wallpaperPresenter.start()
            menuBarPresenter.start()
            // ConfigStatusPresenter owns the ConfigInteractor lifecycle (arming the config-file
            // watch). Start it last so all `appStyleChanges` subscribers above are live before
            // any watch-triggered reload event is published.
            configStatusPresenter.start()

            let window = windowFactory(
                layout, headerPresenter, lyricsPresenter, ripplePresenter, spectrumPresenter, wallpaperPresenter,
                configStatusPresenter)
            appWindow = window
            window.show()
            menuBarHost = menuBarFactory(menuBarPresenter)
            menuBarHost?.show()

            appPresenter.bind(ripplePresenter: ripplePresenter)
            appPresenter.onWindowFrameChange { [weak window] layout in
                window?.applyLayout(layout)
            }
            appPresenter.onRenderingPausedChange { [weak self] paused in
                guard let self else { return }
                paused ? self.pauseRenderingForOcclusion() : self.resumeRenderingFromOcclusion()
            }
            wallpaperPresenter.onPlayerAvailable { [weak window, weak wallpaperPresenter] player in
                window?.attachPlayerLayer(for: player)
                window?.applyWallpaperScale(wallpaperPresenter?.wallpaperScale ?? 1.0)
            }
            wallpaperPresenter.onPlayerCleared { [weak window] in
                window?.detachPlayerLayer()
            }
            wallpaperPresenter.onWallpaperScaleChange { [weak window] scale in
                window?.applyWallpaperScale(scale)
            }

            // Ripple and spectrum handlers are always installed so enabling either
            // at runtime resumes its per-frame work without rebuilding the fan-out
            // (#41 PR3). Each bails cheaply while its feature is inactive —
            // `idle()` on an enabled guard, `tick()` on its capturing/residue guard
            // — so a disabled feature still adds no real per-frame cost (#252/#258).
            let frameHandlers: [@MainActor @Sendable (Double) -> Void] = [
                { @MainActor @Sendable [weak self] _ in self?.ripplePresenter?.idle() },
                { @MainActor @Sendable [weak self] interval in
                    self?.spectrumPresenter?.tick(frameInterval: interval)
                },
                { @MainActor @Sendable [weak self] _ in self?.lyricsPresenter?.updateActiveLineTick() },
            ]
            let onFrame: @MainActor @Sendable (Double) -> Void = { interval in
                for handler in frameHandlers { handler(interval) }
            }
            let scheduler = frameSchedulerFactory(onFrame)
            self.frameScheduler = scheduler
            scheduler.start(in: window)

            // Last, so the heavy work of starting up is not counted as the first stall
            // (#377). It starts only when the stall log or the heartbeat writer (#412) is
            // enabled, which neither key's test value is.
            let monitor = MainLoopMonitor()
            mainLoopMonitor = monitor
            monitor.start()
        }
    }

    public func stop() {
        mainLoopMonitor?.stop()
        defer { mainLoopMonitor = nil }

        appPresenter?.stop()
        defer { appPresenter = nil }

        headerPresenter?.stop()
        defer { headerPresenter = nil }

        lyricsPresenter?.stop()
        defer { lyricsPresenter = nil }

        wallpaperPresenter?.stop()
        defer { wallpaperPresenter = nil }

        ripplePresenter?.stop()
        defer { ripplePresenter = nil }

        spectrumPresenter?.stop()
        defer { spectrumPresenter = nil }

        menuBarHost?.close()
        defer { menuBarHost = nil }

        menuBarPresenter?.stop()
        defer { menuBarPresenter = nil }

        // ConfigStatusPresenter owns the ConfigInteractor lifecycle: its
        // stop() disarms the watch. Because the presenter was constructed
        // inside the bootstrap scope in start(), its `@Dependency` resolves the
        // same interactor instance here without a manual `withBootstrap` wrap.
        configStatusPresenter?.stop()
        defer { configStatusPresenter = nil }

        frameScheduler?.stop()
        defer { frameScheduler = nil }

        appWindow?.close()
        appWindow = nil
    }

    private func withBootstrap<T>(_ operation: () -> T) -> T {
        withDependencies {
            bootstrap.apply(to: &$0)
        } operation: {
            operation()
        }
    }

    /// Fans out an occlusion-pause verdict to every per-frame subsystem (#355).
    /// Non-destructive throughout: the display link is merely suspended, the
    /// wallpaper player is paused (not stopped), and Ripple/Spectrum stop
    /// advancing their own state without tearing anything down.
    private func pauseRenderingForOcclusion() {
        frameScheduler?.pause()
        wallpaperPresenter?.pauseForOcclusion()
        ripplePresenter?.setOcclusionPaused(true)
        spectrumPresenter?.setOcclusionPaused(true)
    }

    private func resumeRenderingFromOcclusion() {
        frameScheduler?.resume()
        wallpaperPresenter?.resumeFromOcclusion()
        ripplePresenter?.setOcclusionPaused(false)
        spectrumPresenter?.setOcclusionPaused(false)
    }
}
