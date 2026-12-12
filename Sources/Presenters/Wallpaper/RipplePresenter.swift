import AppKit
import Combine
import CoreFoundation
import Dependencies
import Domain
import Foundation

@MainActor
public final class RipplePresenter: ObservableObject {
    /// `@Published` because the view tree keys off its presence: the
    /// per-frame `TimelineView` that used to mask structural transitions
    /// (nil → live, hot-reload rebuild) is gone with the full-screen Canvas
    /// (#421), so the assignment itself must invalidate the view. Mutations
    /// *inside* the state (ripple spawn/expiry) reach the view through
    /// `RippleState`'s own `@Observable` tracking instead.
    @Published public private(set) var rippleState: RippleState?
    public var screenOrigin: CGPoint { screenRect.origin }
    private var screenRect: CGRect
    private var mouseInScreen = false
    private var mouseMonitor: Any?
    /// `CACurrentMediaTime()` of the last processed mouse-move event, used to
    /// throttle ripple work to roughly 30 Hz during rapid motion (#271).
    private var lastMouseMoveTime: CFTimeInterval = 0
    /// The ripple config last applied by `applyStyle()`, used to diff against a
    /// hot-reload ping so the monitor and `RippleState` are only reworked on a
    /// meaningful change (#41 PR3).
    private var appliedRipple: RippleStyle?
    /// Set by `AppRouter` while the overlay screen is (near-)fully occluded
    /// (#355). While `true`, `idle()` bails before touching `rippleState`, so
    /// no idle ripple spawns during the pause. Read-only public so tests can
    /// assert the occlusion wiring reached the presenter.
    public private(set) var isOcclusionPaused = false
    private var cancellables: Set<AnyCancellable> = []

    @Dependency(\.wallpaperInteractor) private var interactor
    @Dependency(\.configInteractor) private var configInteractor

    private let addGlobalMonitor: @Sendable (@escaping (NSEvent) -> Void) -> Any?
    private let removeGlobalMonitor: @Sendable (Any) -> Void

    public convenience init(screenRect: CGRect = .zero) {
        self.init(
            screenRect: screenRect,
            addGlobalMonitor: { handler in
                NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: handler)
            },
            removeGlobalMonitor: { NSEvent.removeMonitor($0) })
    }

    init(
        screenRect: CGRect = .zero,
        addGlobalMonitor: @escaping @Sendable (@escaping (NSEvent) -> Void) -> Any?,
        removeGlobalMonitor: @escaping @Sendable (Any) -> Void
    ) {
        self.screenRect = screenRect
        self.addGlobalMonitor = addGlobalMonitor
        self.removeGlobalMonitor = removeGlobalMonitor
    }

    public var isEnabled: Bool { interactor.rippleConfig.enabled }
    public var rippleConfig: RippleStyle { interactor.rippleConfig }

    // MARK: - Mouse handling

    public func handleMouseLocation(_ point: CGPoint) {
        // Mirrors idle()'s guard (#355): the global mouse monitor keeps firing
        // while occluded (it is not detached — see attachMouseMonitor), so
        // without this bail a 40pt+ cursor move would spawn a ripple during
        // the pause.
        guard !isOcclusionPaused else { return }
        guard screenRect.width > 0, screenRect.height > 0, screenRect.contains(point) else {
            mouseInScreen = false
            return
        }
        mouseInScreen = true
        rippleState?.update(screenPoint: point)
    }

    public func updateScreenRect(_ rect: CGRect) {
        screenRect = rect
    }

    // MARK: - Ripple view models

    /// One ripple's immutable rendering input: where the ring sits in overlay
    /// coordinates, what color and shape it strokes, how wide it grows, and how
    /// long its expansion runs. The view animates `scaleEffect`/`opacity` over
    /// `duration`, so after the insertion commit the tween lives entirely in
    /// the render server — no per-frame work in-process (#421).
    public struct RippleViewModel: Identifiable, Equatable {
        public let id: UUID
        public let position: CGPoint
        public let color: ColorConfig
        public let shape: RippleShape
        public let radius: Double
        public let duration: Double
    }

    /// Maps the live ripples to view models. The y-axis flip from screen
    /// coordinates (bottom-left origin) to overlay coordinates (top-left
    /// origin) happens here once — the view only positions what it is given.
    /// Color and radius read the *live* config so a hot reload recolors rings
    /// already on screen without rebuilding `RippleState` (#41 PR3).
    public func rippleViewModels(canvasHeight: Double) -> [RippleViewModel] {
        guard let rippleState else { return [] }
        let config = rippleConfig
        let baseHSB: (hue: Double, saturation: Double, brightness: Double) =
            switch config.color {
            case .solid(let c): c.hsb
            case .gradient(let cs): (cs.first ?? .white).hsb
            }
        return rippleState.ripples.map { ripple in
            let x = ripple.position.x - screenOrigin.x
            let y = canvasHeight - (ripple.position.y - screenOrigin.y)
            return RippleViewModel(
                id: ripple.id,
                position: CGPoint(x: x, y: y),
                color: ColorConfig(
                    hue: (baseHSB.hue + ripple.hueShift).truncatingRemainder(dividingBy: 1),
                    saturation: baseHSB.saturation,
                    brightness: baseHSB.brightness),
                shape: config.shape,
                radius: config.radius,
                duration: rippleState.visibleWindow(for: ripple)
            )
        }
    }

    public func start() {
        // Idempotent: a second start() without an intervening stop() must not
        // stack duplicate subscriptions on the shared publisher.
        guard cancellables.isEmpty else { return }
        applyStyle()

        // Subscribe once at startup. Each config change emits a Void ping and calls
        // applyStyle() without ever replacing this subscription (#41 PR3).
        configInteractor.appStyleChanges
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.applyStyle() }
            .store(in: &cancellables)
    }

    /// Idempotently reflects the live ripple config. Called once at startup and for
    /// each `appStyleChanges` ping. `RippleState` freezes enabled/idle/duration at
    /// construction, so it is rebuilt only when one of those changes — never on an
    /// unrelated edit, which would wipe live ripples (color/radius/shape are read
    /// live in `rippleViewModels`). A change confined to those live-read fields
    /// rebuilds nothing but still republishes via `objectWillChange`: each ring is
    /// now a static layer (#421), so nothing else re-reads the view models and the
    /// rings already on screen would keep the old style until the next spawn. The
    /// global mouse monitor is attached/detached
    /// only when `enabled` flips, so a disabled ripple installs none and a re-enable
    /// never double-registers.
    private func applyStyle() {
        let config = interactor.rippleConfig
        let previous = appliedRipple
        appliedRipple = config

        let framesDiffer =
            previous == nil
            || previous!.enabled != config.enabled
            || previous!.idle != config.idle
            || previous!.duration != config.duration
        if framesDiffer {
            // applyStyle() also runs from the appStyleChanges sink, outside the
            // dependency scope the presenter was built in — rebuild the state
            // under the presenter's own context or its clock/date lookups fall
            // back to the default dependencies.
            rippleState = withDependencies(from: self) { RippleState(config: config) }
            // The fresh state's cursor position starts at `.zero`, so clear the
            // hover flag too: otherwise, with the cursor still inside the overlay,
            // the per-frame `idle()` would spawn idle ripples at the screen origin
            // until a new mouse move re-establishes the position (#41 PR3 review,
            // F3). A real mouse move re-sets both together.
            mouseInScreen = false
        } else if previous != nil,
            previous!.color != config.color
                || previous!.radius != config.radius
                || previous!.shape != config.shape
        {
            // Live-read fields changed: RippleState stays, but `RippleView` must
            // re-render the rings already on screen with the new view models.
            objectWillChange.send()
        }

        guard previous?.enabled != config.enabled else { return }
        if config.enabled {
            attachMouseMonitor()
        } else {
            detachMouseMonitor()
        }
    }

    private func attachMouseMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = addGlobalMonitor { [weak self] _ in
            self?.handleGlobalMouseMove()
        }
    }

    private func detachMouseMonitor() {
        mouseMonitor.map(removeGlobalMonitor)
        mouseMonitor = nil
    }

    /// Bridges a global mouse-move callback onto the MainActor and forwards it
    /// to the throttled handler. Global-monitor callbacks are delivered on the
    /// main thread, so `assumeIsolated` runs synchronously instead of hopping
    /// through a `Task` per event; off-screen and throttled samples bail out
    /// inside `processMouseMove` without further work, capping per-event cost
    /// during rapid motion (#271). Split out from the monitor closure so the
    /// main-actor hop is unit-testable — the global monitor itself cannot be
    /// fired from a test.
    nonisolated func handleGlobalMouseMove() {
        MainActor.assumeIsolated { processMouseMove() }
    }

    /// Applies the screen-exclusion filter and the ~30 Hz throttle to one
    /// mouse-move sample before forwarding it to `handleMouseLocation` (#271).
    /// The defaults read the live cursor/clock for the global monitor; tests
    /// inject deterministic values, since real samples cannot be simulated.
    func processMouseMove(at location: CGPoint = NSEvent.mouseLocation, time: CFTimeInterval = CACurrentMediaTime()) {
        // Movement outside the overlay screen never spawns a ripple — reset the
        // hover flag and bail before touching ripple state.
        guard screenRect.contains(location) else {
            mouseInScreen = false
            return
        }
        // Cap ripple processing to ~30 Hz so rapid in-screen motion does not
        // spawn more ripples than the eye can tell apart.
        guard time - lastMouseMoveTime >= 0.033 else { return }
        lastMouseMoveTime = time
        handleMouseLocation(location)
    }

    public func stop() {
        cancellables.removeAll()
        detachMouseMonitor()
        // Clear the applied-config sentinel so a restart re-attaches from
        // scratch: retained, an unchanged enabled config would diff as "no
        // change" and never re-attach the monitor this stop() just detached.
        appliedRipple = nil
        isOcclusionPaused = false
    }

    /// Toggles the occlusion-pause hold (#355). While paused, every `idle()` or
    /// mouse sample bails before it can spawn, so no new ripple work starts
    /// until the pause lifts.
    public func setOcclusionPaused(_ paused: Bool) {
        isOcclusionPaused = paused
    }

    /// Called from DisplayLink at frame rate. The handler is always installed now
    /// (#41 PR3), so a disabled ripple bails on the first guard and pays no
    /// per-frame cost — enabling it at runtime resumes idle spawning immediately.
    public func idle() {
        guard !isOcclusionPaused else { return }
        guard isEnabled else { return }
        spawnIdleRippleWhileHovering()
    }

    private func spawnIdleRippleWhileHovering() {
        guard mouseInScreen else { return }
        rippleState?.idle()
    }
}
