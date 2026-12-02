import Combine
import CoreGraphics
import Dependencies
import Domain
import Foundation

/// Distinguishes which upstream fired a screen re-resolution, so the merge
/// handler can decide whether an unchanged layout still needs to be
/// reasserted (#355).
///
/// A `screenChange` signal always reasserts the layout: the window server can
/// move the actual window during reconfiguration without our model noticing
/// (#265), so every signal is followed by a reassert regardless of value
/// equality — signals that arrive while a resolution is waiting share the next
/// one, which still starts after the last of them (#376). A config reload
/// reasserts too, since a new selector can pick another display.
/// A poll `tick` (vacant selector or occlusion pause) carries no such healing
/// need, so it only reasserts the layout when the resolved value actually
/// changed — avoiding a periodic `onWindowFrameChange` notification for a
/// tick that changed nothing.
private enum ResolutionTrigger {
    case screenChange
    case tick

    /// The trigger a resolution must honour when this one is still waiting and
    /// `next` arrives (#376): one resolution covers both, and it reasserts the
    /// layout if either of them asked for that.
    func merged(with next: ResolutionTrigger) -> ResolutionTrigger {
        self == .screenChange ? self : next
    }
}

/// The top-level presenter managing the overlay application state and layout lifecycle.
///
/// It coordinates between the `ScreenInteractor` (which resolves geometry) and the
/// various feature presenters (Header, Lyrics, Wallpaper, Ripple).
@MainActor
public final class AppPresenter: ObservableObject {
    /// The current resolved screen layout.
    @Published public private(set) var layout: ScreenLayout = .init()

    /// Whether rendering is currently paused because the selected screen is
    /// occluded by other windows past the configured coverage threshold (#355).
    @Published public private(set) var isRenderingPaused = false

    /// The screen `isRenderingPaused` was last measured against, forwarded to
    /// `resolveState(previousScreen:wasPaused:)` so a screen selector that
    /// re-picks a different screen (`.vacant`) does not leak this screen's
    /// pause state onto the next one (#355).
    private var lastResolvedScreen: ScreenInfo?

    @Dependency(\.screenInteractor) private var screenInteractor
    @Dependency(\.configInteractor) private var configInteractor
    @Dependency(\.continuousClock) private var clock

    private let ticks = PassthroughSubject<Void, Never>()
    private var pollTask: Task<Void, Never>?
    /// Runs the queued resolutions one at a time (#376). `resolveState` waits
    /// for a window snapshot off the main thread, so two resolutions could
    /// otherwise overlap and apply out of order — an older answer, measured
    /// before a screen change, landing after the newer one.
    private var resolveTask: Task<Void, Never>?
    /// The trigger the next resolution answers. Triggers that arrive while a
    /// resolution is waiting merge into this one, so a burst costs one more
    /// snapshot instead of one each.
    private var pendingTrigger: ResolutionTrigger?
    private var cancellables: Set<AnyCancellable> = []

    public init() {}

    /// Starts observing screen changes and periodic polling for layout and
    /// occlusion reconciliation.
    public func start() {
        let interactor = screenInteractor
        layout = interactor.resolveLayout()
        interactor.screenChanges
            .map { ResolutionTrigger.screenChange }
            .merge(with: ticks.map { ResolutionTrigger.tick })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] trigger in self?.enqueueResolution(trigger) }
            .store(in: &cancellables)
        configInteractor.appStyleChanges
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.applyConfigChange() }
            .store(in: &cancellables)
        startPollingIfNeeded()
        // Occlusion pause needs a verdict from the moment the daemon starts,
        // not only from the first screenChanges notification or poll tick
        // (up to screenDebounce later, default 5s) — otherwise a screen
        // already covered at launch renders at full rate until one of those
        // arrives (#355). Routed through the same `ticks` trigger rather than
        // calling resolveState() directly here so it rides the existing
        // `.receive(on: DispatchQueue.main)` pipeline: the actual evaluation
        // runs on the next main-queue turn, after `start()` has returned —
        // by which point a caller (AppRouter) has already subscribed via
        // `onRenderingPausedChange`, so an already-paused verdict still
        // reaches its pause side effects instead of being swallowed as the
        // `dropFirst()`-dropped initial value of that subscription.
        if interactor.occlusionPauseEnabled {
            ticks.send(())
        }
    }

    /// Stops all background tasks and subscriptions.
    public func stop() {
        pollTask?.cancel()
        pollTask = nil
        // A resolution still waiting for its snapshot resumes later; the cancel
        // makes it drop that answer instead of applying it to a stopped presenter.
        resolveTask?.cancel()
        resolveTask = nil
        pendingTrigger = nil
        cancellables.removeAll()
        isRenderingPaused = false
        lastResolvedScreen = nil
    }

    /// Push the derived ripple rect to the presenter whenever layout changes.
    /// Keeps Combine wiring inside the Presenter layer so AppWindow stays
    /// a pure AppKit renderer.
    public func bind(ripplePresenter: RipplePresenter) {
        $layout
            .map { CGRect(origin: $0.screenOrigin, size: $0.hostingFrame.size) }
            .removeDuplicates()
            .sink { [weak ripplePresenter] rect in
                ripplePresenter?.updateScreenRect(rect)
            }
            .store(in: &cancellables)
    }

    /// Register a side-effect to run on every resolved layout, so the window
    /// geometry is re-asserted even when the resolved frame is unchanged.
    /// Deduplicating here broke recovery from display hot-plugging (#265):
    /// the window server moves the actual window during reconfiguration, and a
    /// model-value comparison cannot see that drift. The wireframe uses this
    /// to drive `OverlayWindow.applyLayout` (idempotent) without owning the
    /// subscription.
    public func onWindowFrameChange(_ handler: @escaping @MainActor (ScreenLayout) -> Void) {
        $layout
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { layout in handler(layout) }
            .store(in: &cancellables)
    }

    /// Register a side-effect to run whenever the rendering-paused verdict
    /// actually changes (#355). Deduplicated, unlike `onWindowFrameChange`:
    /// there is no window-server drift to heal here, so repeating the same
    /// verdict would just re-trigger pause/resume side effects for nothing.
    public func onRenderingPausedChange(_ handler: @escaping @MainActor (Bool) -> Void) {
        $isRenderingPaused
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { paused in handler(paused) }
            .store(in: &cancellables)
    }

    /// Reacts to a config hot-reload ping. The screen selector, debounce, or
    /// occlusion pause settings may have changed, so re-resolve accordingly
    /// (a new selector can pick a different display; an enabled occlusion
    /// pause needs an immediate verdict rather than waiting for the next
    /// tick, and a disabled one resolves unoccluded, which resumes rendering)
    /// and restart polling to pick up a new selector/debounce/enablement
    /// — all without a daemon restart.
    private func applyConfigChange() {
        enqueueResolution(.screenChange)
        restartPolling()
    }

    /// Queues a resolution for `trigger`, starting the resolve task unless one
    /// is already running — that one picks the trigger up when its current
    /// resolution finishes (#376).
    private func enqueueResolution(_ trigger: ResolutionTrigger) {
        pendingTrigger = pendingTrigger.map { $0.merged(with: trigger) } ?? trigger
        guard resolveTask == nil else { return }
        resolveTask = Task { [weak self] in await self?.resolvePending() }
    }

    /// Resolves the pending trigger until none is left, one at a time, each
    /// reading the state the previous one applied. A task that `stop()`
    /// cancelled leaves everything — including `resolveTask`, which may by then
    /// belong to a later `start()` — untouched, even once its snapshot arrives.
    ///
    /// An answer is applied even when a signal arrived while it waited, though
    /// it was measured against the configuration and screens read before that
    /// signal: the resolution queued behind it replaces it right after. Dropping
    /// it instead could apply nothing at all while snapshots take longer than
    /// the poll interval — the load #376 is about.
    private func resolvePending() async {
        while !Task.isCancelled, let trigger = pendingTrigger {
            pendingTrigger = nil
            let state = await screenInteractor.resolveState(
                previousScreen: lastResolvedScreen, wasPaused: isRenderingPaused)
            guard !Task.isCancelled else { return }
            apply(state, for: trigger)
        }
        guard !Task.isCancelled else { return }
        resolveTask = nil
    }

    private func apply(_ state: ScreenState, for trigger: ResolutionTrigger) {
        switch trigger {
        case .screenChange: layout = state.layout
        case .tick: if state.layout != layout { layout = state.layout }
        }
        isRenderingPaused = state.isOccluded
        lastResolvedScreen = state.screen
    }

    /// Cancel any in-flight poll and re-arm from the live selector/debounce/enablement.
    /// Handles all transitions: became vacant or occlusion-pause-enabled (starts),
    /// neither any more (the guard in `startPollingIfNeeded` leaves it stopped), and a
    /// changed debounce interval (restarts with the new period).
    private func restartPolling() {
        pollTask?.cancel()
        pollTask = nil
        startPollingIfNeeded()
    }

    /// Polls periodically while the selected screen can change without a system
    /// notification (`.vacant`, which re-picks a screen based on window occupancy)
    /// or while occlusion pause is enabled (coverage must be re-measured even
    /// when nothing else changed) (#355).
    private func startPollingIfNeeded() {
        let interactor = screenInteractor
        guard interactor.screenSelector == .vacant || interactor.occlusionPauseEnabled else { return }
        let interval = max(interactor.screenDebounce, 1)
        let subject = ticks
        pollTask = Task { [clock] in
            while !Task.isCancelled {
                try? await clock.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { break }
                subject.send(())
            }
        }
    }
}
