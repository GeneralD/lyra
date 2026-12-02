import AppKit
import Combine
import CoreGraphics
import Dependencies
import Domain

/// Implementation of the `ScreenInteractor` that resolves display geometry.
///
/// It supports various screen selection strategies (main, primary, index, smallest, largest, vacant)
/// and emits signals when screen parameters change or the window is moved/resized.
public struct ScreenInteractorImpl {
    @Dependency(\.configUseCase) private var configService
    @Dependency(\.screenProvider) private var screenProvider

    /// The resume side of the pause/resume hysteresis band (#355):
    /// once paused, coverage must drop below `threshold - hysteresis`
    /// before rendering resumes, avoiding flicker around the threshold.
    private static let hysteresis = 0.05

    public init() {}
}

extension ScreenInteractorImpl: ScreenInteractor {
    /// The current screen selection strategy from configuration.
    public var screenSelector: ScreenSelector {
        configService.appStyle.screen
    }

    /// The debounce interval for screen reconciliation polling.
    public var screenDebounce: Double {
        configService.appStyle.screenDebounce
    }

    /// Whether occlusion pause is enabled in configuration (#355).
    public var occlusionPauseEnabled: Bool {
        configService.appStyle.occlusionPause.enabled
    }

    /// Signals that the overlay geometry may need re-resolution. Besides screen
    /// parameter changes, this includes the window being moved or resized —
    /// during display hot-plugging the window server relocates windows behind
    /// the app's back (#265), and the overlay (the process's only window) must
    /// snap back to its resolved layout. The apply side is idempotent, so the
    /// move/resize triggered by re-asserting the layout does not loop.
    public var screenChanges: AnyPublisher<Void, Never> {
        let center = NotificationCenter.default
        return center.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(
                with: center.publisher(for: NSWindow.didMoveNotification),
                center.publisher(for: NSWindow.didResizeNotification)
            )
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    /// Resolves the current screen layout based on the active selection strategy,
    /// on the calling thread. A `.vacant` selection among several screens takes
    /// its window snapshot synchronously here, so this is for the launch-time
    /// layout only; later resolutions go through `resolveState`.
    ///
    /// - Returns: A `ScreenLayout` containing the window frame and hosting view geometry.
    public func resolveLayout() -> ScreenLayout {
        let selector = screenSelector
        let screens = screenProvider.screens
        let snapshot = selectionNeedsSnapshot(selector, among: screens) ? screenProvider.windowSnapshot() : nil
        return layout(for: resolvedScreen(selector, among: screens, mainScreen: screenProvider.mainScreen, snapshot: snapshot))
    }

    /// Resolves the current screen layout and occlusion state from a single
    /// screen resolution, so vacant-screen selection and the occlusion
    /// verdict are guaranteed to observe the same screen (#355).
    ///
    /// Both measure against one window snapshot, taken only when either needs it
    /// and off the main thread (#376). Configuration and screens are read before
    /// it, so a config reload that lands while the snapshot is being taken is
    /// applied by the resolution that reload triggers, not half-applied here.
    ///
    /// - Parameters:
    ///   - previousScreen: The screen `wasPaused` was measured against. A
    ///     re-selection (e.g. `.vacant` picking a different screen between
    ///     calls) must not inherit another screen's pause state, so the
    ///     hysteresis band only applies when this call resolves the same
    ///     screen `wasPaused` came from.
    ///   - wasPaused: Whether rendering is currently paused; applies
    ///     the resume side of the hysteresis band when `true` and the
    ///     resolved screen matches `previousScreen`.
    /// - Returns: The resolved `ScreenState`.
    @MainActor
    public func resolveState(previousScreen: ScreenInfo?, wasPaused: Bool) async -> ScreenState {
        let style = configService.appStyle
        let occlusionPause = style.occlusionPause
        let screens = screenProvider.screens
        let mainScreen = screenProvider.mainScreen
        let needsSnapshot =
            selectionNeedsSnapshot(style.screen, among: screens) || (occlusionPause.enabled && !screens.isEmpty)
        let snapshot = needsSnapshot ? await screenProvider.windowSnapshotInBackground() : nil
        let screen = resolvedScreen(style.screen, among: screens, mainScreen: mainScreen, snapshot: snapshot)
        let coverage = occlusionPause.enabled ? measuredCoverage(of: screen, in: snapshot) : 0
        let occluded = Self.isOccluded(
            enabled: occlusionPause.enabled,
            coverage: coverage,
            threshold: occlusionPause.threshold,
            wasPaused: wasPaused && screen == previousScreen
        )
        return ScreenState(layout: layout(for: screen), isOccluded: occluded, screen: screen)
    }

    /// Pure occlusion verdict, isolated from configuration/provider access so
    /// the hysteresis logic itself is trivially testable and side-effect free.
    private static func isOccluded(enabled: Bool, coverage: Double, threshold: Double, wasPaused: Bool) -> Bool {
        guard enabled else { return false }
        return wasPaused ? coverage >= threshold - hysteresis : coverage >= threshold
    }

    private func layout(for screen: ScreenInfo?) -> ScreenLayout {
        guard let screen else { return .init() }

        let fullFrame = screen.frame
        let visibleFrame = screen.visibleFrame
        let hostingFrame = CGRect(
            x: visibleFrame.minX - fullFrame.minX,
            y: visibleFrame.minY - fullFrame.minY,
            width: visibleFrame.width,
            height: visibleFrame.height
        )
        return ScreenLayout(
            windowFrame: fullFrame,
            hostingFrame: hostingFrame,
            screenOrigin: CGPoint(x: visibleFrame.minX, y: visibleFrame.minY)
        )
    }

    /// Only `.vacant` reads windows to pick a screen, and with a single screen
    /// there is nothing to compare it against (#376).
    private func selectionNeedsSnapshot(_ selector: ScreenSelector, among screens: [ScreenInfo]) -> Bool {
        selector == .vacant && screens.count > 1
    }

    private func measuredCoverage(of screen: ScreenInfo?, in snapshot: WindowSnapshot?) -> Double {
        guard let screen, let snapshot else { return 0 }
        return screenProvider.windowCoverage(for: screen, in: snapshot)
    }

    /// Picks the screen for `selector`. `.vacant` measures every screen against
    /// the same `snapshot`; with a single screen it keeps that one unmeasured,
    /// even when occlusion pause took a snapshot.
    private func resolvedScreen(
        _ selector: ScreenSelector, among screens: [ScreenInfo], mainScreen: ScreenInfo?, snapshot: WindowSnapshot?
    ) -> ScreenInfo? {
        guard let fallback = screens.first else { return nil }
        switch selector {
        case .main:
            return mainScreen ?? fallback
        case .primary:
            return fallback
        case .index(let n):
            return screens.indices.contains(n) ? screens[n] : fallback
        case .smallest:
            return screens.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
                ?? fallback
        case .largest:
            return screens.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
                ?? fallback
        case .vacant:
            guard selectionNeedsSnapshot(selector, among: screens), let snapshot else { return fallback }
            return
                screens
                .map { ($0, screenProvider.windowOccupancy(for: $0, in: snapshot)) }
                .min { $0.1 < $1.1 }
                .map(\.0)
                ?? fallback
        }
    }
}
