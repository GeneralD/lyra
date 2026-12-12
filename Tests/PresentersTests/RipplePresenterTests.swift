import AppKit
import Combine
import Dependencies
import Domain
import Foundation
import TestSupport
import Testing

@testable import Presenters

// MARK: - Stub

private struct StubWallpaperInteractor: WallpaperInteractor {
    var rippleConfig: RippleStyle = .init()
    var playbackMode: WallpaperPlaybackMode { .cycle }
    var wallpaperSource: WallpaperStyle? { nil }

    func resolvedWallpapers() -> AsyncStream<ResolvedWallpaperItem> { AsyncStream { $0.finish() } }
    var systemSleepChanges: AnyPublisher<SleepWakeEvent, Never> { Empty().eraseToAnyPublisher() }
}

/// Reference-type stub whose `rippleConfig` a test can mutate after injection so
/// the presenter (which reads it live) observes a config change — used to drive
/// the hot-reload `applyStyle()` seam (#41 PR3).
private final class MutableStubWallpaperInteractor: WallpaperInteractor, @unchecked Sendable {
    var rippleConfig: RippleStyle
    init(rippleConfig: RippleStyle) { self.rippleConfig = rippleConfig }
    var playbackMode: WallpaperPlaybackMode { .cycle }
    var wallpaperSource: WallpaperStyle? { nil }
    func resolvedWallpapers() -> AsyncStream<ResolvedWallpaperItem> { AsyncStream { $0.finish() } }
    var systemSleepChanges: AnyPublisher<SleepWakeEvent, Never> { Empty().eraseToAnyPublisher() }
}

// Fixed date used for all tests to make RippleState deterministic.
private let fixedDate = Date(timeIntervalSinceReferenceDate: 0)

// MARK: - Tests

@Suite("RipplePresenter", .timeLimit(.minutes(1)))
struct RipplePresenterTests {

    @Suite("isEnabled")
    struct IsEnabled {
        @MainActor
        @Test("reflects interactor config when enabled")
        func enabledReflectsConfig() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                #expect(presenter.isEnabled == true)
            }
        }

        @MainActor
        @Test("reflects interactor config when disabled")
        func disabledReflectsConfig() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: false))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                #expect(presenter.isEnabled == false)
            }
        }
    }

    @Suite("start")
    struct Start {
        @MainActor
        @Test("creates rippleState with interactor config")
        func createsRippleState() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true, idle: 2.5))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                #expect(presenter.rippleState == nil)
                presenter.start()
                #expect(presenter.rippleState != nil)
            }
        }

        @MainActor
        @Test("creates rippleState but skips mouse monitor when disabled")
        func createsStateWhenDisabled() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: false))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()
                #expect(presenter.rippleState != nil)
                // stop should not crash even without mouse monitor
                presenter.stop()
            }
        }

        @MainActor
        @Test("stop then start rebuilds RippleState — the applied-config sentinel does not survive teardown")
        func restartAfterStopRebuildsState() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()
                let firstState = presenter.rippleState
                #expect(firstState != nil)

                presenter.stop()
                // The enabled config is unchanged across the restart: applyStyle
                // must treat it as a fresh apply (rebuilding state and re-attaching
                // the monitor), not diff it against the pre-stop sentinel.
                presenter.start()
                #expect(presenter.rippleState != nil)
                #expect(presenter.rippleState !== firstState)
                presenter.stop()
            }
        }
    }

    @Suite("idle")
    struct Idle {
        @MainActor
        @Test("delegates to rippleState")
        func idleDelegatesToState() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true, idle: 0.05))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()
                presenter.rippleState?.update(screenPoint: .zero)

                // Idle ticks delegated to rippleState
                presenter.idle()
                presenter.idle()
                presenter.idle()
                presenter.idle()

                // After enough ticks, rippleState should have processed idle
                // (RippleState's internal behavior is tested separately)
            }
        }
    }

    @Suite("config access")
    struct ConfigAccess {
        @MainActor
        @Test("rippleConfig returns interactor config")
        func rippleConfigAccess() {
            let config = RippleStyle(enabled: true, duration: 2.0, idle: 5.0)
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: config)
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                #expect(presenter.rippleConfig.enabled == true)
                #expect(presenter.rippleConfig.idle == 5.0)
                #expect(presenter.rippleConfig.duration == 2.0)
            }
        }

        @MainActor
        @Test("isEnabled reflects ripple config")
        func isEnabledReflectsConfig() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: false))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                #expect(presenter.isEnabled == false)
            }
        }
    }

    @Suite("stop")
    struct Stop {
        @MainActor
        @Test("cleans up mouse monitor")
        func stopCleansUp() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()
                presenter.stop()
                // No crash = success (mouse monitor removed)
            }
        }
    }

    @Suite("rippleViewModels")
    struct ViewModels {
        @MainActor
        @Test("returns empty when rippleState is nil")
        func emptyWithoutState() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor()
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                let models = presenter.rippleViewModels(canvasHeight: 300)
                #expect(models.isEmpty)
            }
        }

        @MainActor
        @Test("returns models for active ripples")
        func modelsForActiveRipples() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true, duration: 2.0))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()

                presenter.rippleState?.update(screenPoint: CGPoint(x: 0, y: 0))
                presenter.rippleState?.update(screenPoint: CGPoint(x: 100, y: 100))

                let models = presenter.rippleViewModels(canvasHeight: 300)
                #expect(!models.isEmpty, "Should have view models for active ripples")
                #expect(models.first!.radius == 60)
                // A pointer ripple's animation runs exactly its visible window —
                // the ring must finish expanding in the same instant the expiry
                // task removes it (#421).
                #expect(models.first!.duration == 2.0)
            }
        }

        @MainActor
        @Test("model duration matches the normalized visible window for a capped idle ripple (#421)")
        func cappedIdleModelDuration() throws {
            let clock = MutableClock(now: fixedDate)
            try withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(
                    rippleConfig: .init(enabled: true, duration: 30_000, idle: 0.01))
                $0.date = .init { clock.now }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()
                defer { presenter.stop() }

                // duration * 3 = 90_000 exceeds the one-day cap: the model's
                // animation length must be the normalized window, or the ring
                // vanishes mid-expansion while the layer is still tweening.
                presenter.rippleState?.idle()
                clock.now = fixedDate.addingTimeInterval(0.02)
                presenter.rippleState?.idle()

                let state = presenter.rippleState
                let ripple = try #require(state?.ripples.first { $0.idle })
                let model = presenter.rippleViewModels(canvasHeight: 300).first { $0.id == ripple.id }
                #expect(model?.duration == 86_400)
                #expect(model?.duration == state?.visibleWindow(for: ripple))
            }
        }

        @MainActor
        @Test("gradient color uses first color for HSB base")
        func gradientColorBase() {
            let config = RippleStyle(enabled: true, color: .gradient(["#FF0000", "#00FF00"]), duration: 2.0)
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: config)
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()

                presenter.rippleState?.update(screenPoint: CGPoint(x: 0, y: 0))
                presenter.rippleState?.update(screenPoint: CGPoint(x: 100, y: 100))

                let models = presenter.rippleViewModels(canvasHeight: 300)
                #expect(!models.isEmpty)
                // The hue-shifted red base stays in the red third of the wheel:
                // hueShift jitters by at most 0.15 either way.
                let hsb = models.first!.color.hsb
                #expect(hsb.hue < 0.2 || hsb.hue > 0.8)
            }
        }

        @MainActor
        @Test("screen origin offsets and the y-flip are applied to positions")
        func screenOriginOffset() {
            let screenRect = CGRect(x: 100, y: 200, width: 1920, height: 1080)
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true, duration: 2.0))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter(screenRect: screenRect)
                presenter.start()

                presenter.rippleState?.update(screenPoint: CGPoint(x: 0, y: 0))
                presenter.rippleState?.update(screenPoint: CGPoint(x: 200, y: 300))

                let models = presenter.rippleViewModels(canvasHeight: 400)
                guard let model = models.first else {
                    #expect(Bool(false), "Should have at least one view model")
                    return
                }
                // x = 200 - 100 = 100, y = 400 - (300 - 200) = 300
                #expect(abs(model.position.x - 100) < 1)
                #expect(abs(model.position.y - 300) < 1)
            }
        }

        @MainActor
        @Test("circle shape is propagated to the view model")
        func circleShapePropagated() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(
                    rippleConfig: .init(enabled: true, duration: 2.0, shape: .circle))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()
                presenter.rippleState?.update(screenPoint: CGPoint(x: 0, y: 0))
                presenter.rippleState?.update(screenPoint: CGPoint(x: 100, y: 100))
                let models = presenter.rippleViewModels(canvasHeight: 300)
                #expect(models.first?.shape == .circle)
            }
        }

        @MainActor
        @Test("polygon shape is propagated to the view model")
        func polygonShapePropagated() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(
                    rippleConfig: .init(
                        enabled: true, duration: 2.0,
                        shape: .polygon(sides: 6, angle: 15)))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()
                presenter.rippleState?.update(screenPoint: CGPoint(x: 0, y: 0))
                presenter.rippleState?.update(screenPoint: CGPoint(x: 100, y: 100))
                let models = presenter.rippleViewModels(canvasHeight: 300)
                #expect(models.first?.shape == .polygon(sides: 6, angle: 15))
            }
        }
    }

    @Suite("processMouseMove")
    struct ProcessMouseMove {
        private static let screenRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)

        @MainActor
        @Test("rejects point outside screenRect and clears mouseInScreen (#271)")
        func rejectsOutsidePoint() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true, duration: 2.0))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter(screenRect: Self.screenRect)
                presenter.start()
                // An in-screen sample sets mouseInScreen = true and spawns a ripple.
                presenter.processMouseMove(at: CGPoint(x: 960, y: 540), time: 1.0)
                let spawned = presenter.rippleState?.ripples.count ?? 0
                #expect(spawned > 0)
                // An off-screen sample clears the hover flag without further work,
                // so a following idle tick spawns no idle ripple.
                presenter.processMouseMove(at: CGPoint(x: 5000, y: 5000), time: 2.0)
                let before = presenter.rippleState?.ripples.count ?? 0
                presenter.idle()
                #expect((presenter.rippleState?.ripples.count ?? 0) == before)
            }
        }

        @MainActor
        @Test("accepts point inside screenRect and spawns ripple (#271)")
        func acceptsInsidePoint() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true, duration: 2.0))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter(screenRect: Self.screenRect)
                presenter.start()
                presenter.processMouseMove(at: CGPoint(x: 960, y: 540), time: 1.0)
                #expect((presenter.rippleState?.ripples.count ?? 0) > 0)
            }
        }

        @MainActor
        @Test("throttles samples arriving within 33 ms (#271)")
        func throttlesRapidSamples() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true, duration: 2.0))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter(screenRect: Self.screenRect)
                presenter.start()
                presenter.processMouseMove(at: CGPoint(x: 100, y: 100), time: 1.0)
                let afterFirst = presenter.rippleState?.ripples.count ?? 0
                // Second sample only 10 ms later is dropped by the throttle.
                presenter.processMouseMove(at: CGPoint(x: 800, y: 800), time: 1.010)
                #expect((presenter.rippleState?.ripples.count ?? 0) == afterFirst)
                // A sample past the 33 ms window is processed again.
                presenter.processMouseMove(at: CGPoint(x: 800, y: 800), time: 1.050)
                #expect((presenter.rippleState?.ripples.count ?? 0) > afterFirst)
            }
        }
    }

    @Suite("handleGlobalMouseMove")
    struct HandleGlobalMouseMove {
        @MainActor
        @Test("hops onto the main actor and applies screen exclusion (#271)")
        func bridgesMonitorCallback() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true, duration: 2.0))
                $0.date = .init { fixedDate }
            } operation: {
                // A zero screenRect can never contain the live cursor, so the
                // bridged call must run synchronously on the main actor and exit
                // via the exclusion guard without spawning a ripple.
                let presenter = RipplePresenter(screenRect: .zero)
                presenter.start()
                presenter.handleGlobalMouseMove()
                #expect(presenter.rippleState?.ripples.isEmpty == true)
            }
        }
    }

    @Suite("hot reload toggle (#41 PR3)")
    struct HotReloadToggle {
        @MainActor
        @Test("a config ping that enables ripple rebuilds RippleState")
        func enableViaConfigPingRebuildsState() async {
            let interactor = MutableStubWallpaperInteractor(rippleConfig: .init(enabled: false))
            let config = FakeConfigInteractor()
            // start() inside the scope so the RippleState it builds captures the
            // injected date (RippleState reads `@Dependency(\.date)` internally).
            let presenter = withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()
                return presenter
            }

            let disabledState = presenter.rippleState
            #expect(disabledState != nil)
            #expect(!presenter.isEnabled)

            // Enable the ripple through config: the ping rebuilds RippleState to a
            // fresh (enabled) instance and arms the mouse monitor.
            interactor.rippleConfig = .init(enabled: true)
            config.fire()
            await flushMainQueue()

            #expect(presenter.rippleState !== disabledState)
            #expect(presenter.isEnabled)
            presenter.stop()
        }

        @MainActor
        @Test("a config ping that changes only a live-read field keeps RippleState")
        func unrelatedConfigPingKeepsState() async {
            let interactor = MutableStubWallpaperInteractor(
                rippleConfig: .init(enabled: true, duration: 2.0))
            let config = FakeConfigInteractor()
            let presenter = withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()
                return presenter
            }

            let state = presenter.rippleState
            #expect(state != nil)

            // Change only the color — a field read live in rippleViewModels, never
            // frozen into RippleState. applyStyle must not rebuild, so the same
            // RippleState instance (and any live ripples it holds) survives the edit.
            interactor.rippleConfig = .init(enabled: true, color: .solid("#123456"), duration: 2.0)
            config.fire()
            await flushMainQueue()

            #expect(presenter.rippleState === state)
            presenter.stop()
        }

        @MainActor
        @Test("a config ping that changes only a live-read field republishes without rebuilding RippleState (#421)")
        func liveFieldPingRepublishes() async {
            let interactor = MutableStubWallpaperInteractor(
                rippleConfig: .init(enabled: true, duration: 2.0))
            let config = FakeConfigInteractor()
            // The whole exercise stays inside the scope: spawning a ripple reads
            // \.continuousClock at access time for its expiry task (#421).
            await withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()
                defer { presenter.stop() }

                presenter.rippleState?.update(screenPoint: CGPoint(x: 0, y: 0))
                presenter.rippleState?.update(screenPoint: CGPoint(x: 100, y: 100))
                let state = presenter.rippleState
                let idsBefore = presenter.rippleViewModels(canvasHeight: 300).map(\.id)
                let colorBefore = presenter.rippleViewModels(canvasHeight: 300).first?.color

                let republished = Collector<Void>()
                let cancellable = presenter.objectWillChange.sink { republished.append(()) }
                defer { cancellable.cancel() }

                // A live-only edit keeps the same RippleState, but the rings it
                // already holds must still be repainted — the per-frame TimelineView
                // repaint that used to cover this is gone (#421).
                interactor.rippleConfig = .init(enabled: true, color: .solid("#123456"), duration: 2.0)
                config.fire()
                await republished.waitForCount(1)

                #expect(presenter.rippleState === state)
                #expect(presenter.rippleViewModels(canvasHeight: 300).map(\.id) == idsBefore)
                #expect(presenter.rippleViewModels(canvasHeight: 300).first?.color != colorBefore)
            }
        }

        @MainActor
        @Test("a config ping with an identical style republishes nothing")
        func identicalConfigPingStaysQuiet() async {
            let interactor = MutableStubWallpaperInteractor(
                rippleConfig: .init(enabled: true, duration: 2.0))
            let config = FakeConfigInteractor()
            let presenter = withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()
                return presenter
            }
            defer { presenter.stop() }

            let republished = Collector<Void>()
            let cancellable = presenter.objectWillChange.sink { republished.append(()) }
            defer { cancellable.cancel() }

            config.fire()
            await flushMainQueue()

            #expect(republished.count == 0)
        }

        @MainActor
        @Test("a rebuilt RippleState expires ripples on the injected clock, not the default one (#421)")
        func rebuiltStateKeepsDependencyContext() async {
            let clock = RecordingClock(TestClock())
            let interactor = MutableStubWallpaperInteractor(
                rippleConfig: .init(enabled: true, duration: 2.0))
            let config = FakeConfigInteractor()
            // Construction and start() stay inside the scope so the presenter is
            // built with these dependencies; the rebuild below deliberately runs
            // outside it, like the live appStyleChanges sink does.
            let presenter = withDependencies {
                $0.continuousClock = clock
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter()
                presenter.start()
                return presenter
            }
            defer { presenter.stop() }

            let stateBefore = presenter.rippleState
            interactor.rippleConfig = .init(enabled: true, duration: 3.0)
            config.fire()
            await flushMainQueue()
            #expect(presenter.rippleState !== stateBefore)

            presenter.rippleState?.update(screenPoint: CGPoint(x: 0, y: 0))
            presenter.rippleState?.update(screenPoint: CGPoint(x: 100, y: 100))

            // The rebuilt state's expiry must sleep on the injected RecordingClock —
            // under the process default the RecordingClock never sees this sleep
            // (and the unimplemented test clock fails instead).
            #expect(await clock.waitForSleeps(of: .milliseconds(3000), count: 1))
        }

        @MainActor
        @Test("a rebuild ping clears the hover flag so idle ripples don't spawn at the origin (#41 PR3 review, F3)")
        func rebuildPingClearsHoverState() async {
            let clock = MutableClock(now: fixedDate)
            let interactor = MutableStubWallpaperInteractor(
                rippleConfig: .init(enabled: true, duration: 2.0, idle: 1.0))
            let config = FakeConfigInteractor()
            // The whole exercise — not just construction — stays inside the
            // dependency scope: spawning a ripple arms its clock-driven expiry
            // by reading \.continuousClock at access time (#421), which would
            // hit the unimplemented test clock outside the scope.
            await withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.date = .init { clock.now }
            } operation: {
                let presenter = RipplePresenter()
                presenter.updateScreenRect(CGRect(x: 0, y: 0, width: 200, height: 200))
                presenter.start()
                defer { presenter.stop() }

                // Cursor moves inside the overlay: hover is active on the old state.
                presenter.handleMouseLocation(CGPoint(x: 100, y: 100))

                // A rebuild-triggering edit (duration change) replaces RippleState with
                // a fresh instance whose cursor position starts at .zero. The hover flag
                // must be cleared too, or idle() would spawn idle ripples at the screen
                // origin until a real mouse move re-establishes the position.
                interactor.rippleConfig = .init(enabled: true, duration: 3.0, idle: 1.0)
                config.fire()
                await flushMainQueue()

                // Advance well past the idle interval and tick idle: with the hover flag
                // cleared, nothing spawns. Without the F3 fix, an idle ripple would
                // appear at the origin here.
                presenter.idle()
                clock.now = fixedDate.addingTimeInterval(5)
                presenter.idle()

                #expect(presenter.rippleState?.ripples.isEmpty == true)
            }
        }
    }

    @Suite("setOcclusionPaused (#355)")
    struct SetOcclusionPaused {
        @MainActor
        @Test("idle() while paused spawns nothing")
        func idleWhilePausedStaysInert() {
            let clock = MutableClock(now: fixedDate)
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true, duration: 2.0, idle: 0.5))
                $0.date = .init { clock.now }
            } operation: {
                let presenter = RipplePresenter(screenRect: CGRect(x: 0, y: 0, width: 1920, height: 1080))
                presenter.start()
                presenter.handleMouseLocation(CGPoint(x: 100, y: 100))
                let countBefore = presenter.rippleState?.ripples.count ?? 0

                presenter.setOcclusionPaused(true)
                clock.now = fixedDate.addingTimeInterval(10)
                presenter.idle()
                presenter.idle()
                #expect((presenter.rippleState?.ripples.count ?? 0) == countBefore)
            }
        }

        @MainActor
        @Test("resuming lets idle() spawn again")
        func resumingRestoresIdleSpawns() {
            let clock = MutableClock(now: fixedDate)
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true, duration: 2.0, idle: 0.5))
                $0.date = .init { clock.now }
            } operation: {
                let presenter = RipplePresenter(screenRect: CGRect(x: 0, y: 0, width: 1920, height: 1080))
                presenter.start()
                presenter.handleMouseLocation(CGPoint(x: 100, y: 100))
                let countBefore = presenter.rippleState?.ripples.count ?? 0

                presenter.setOcclusionPaused(true)
                clock.now = fixedDate.addingTimeInterval(10)
                presenter.idle()
                #expect((presenter.rippleState?.ripples.count ?? 0) == countBefore)

                presenter.setOcclusionPaused(false)
                presenter.idle()
                #expect((presenter.rippleState?.ripples.count ?? 0) > countBefore)
            }
        }

        @MainActor
        @Test("handleMouseLocation while paused spawns nothing")
        func handleMouseLocationWhilePausedStaysInert() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true, duration: 2.0))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter(screenRect: CGRect(x: 0, y: 0, width: 1920, height: 1080))
                presenter.start()
                presenter.handleMouseLocation(CGPoint(x: 100, y: 100))
                let spawnedBeforePause = presenter.rippleState?.ripples.count ?? 0

                presenter.setOcclusionPaused(true)

                // The global mouse monitor is never detached on pause (#355), so
                // a 40pt+ move that would normally spawn a ripple must instead
                // be rejected outright while occluded.
                presenter.handleMouseLocation(CGPoint(x: 900, y: 900))
                #expect((presenter.rippleState?.ripples.count ?? 0) == spawnedBeforePause)
            }
        }

        @MainActor
        @Test("processMouseMove while paused spawns nothing")
        func processMouseMoveWhilePausedStaysInert() {
            withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true, duration: 2.0))
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter(screenRect: CGRect(x: 0, y: 0, width: 1920, height: 1080))
                presenter.start()
                presenter.processMouseMove(at: CGPoint(x: 100, y: 100), time: 1.0)
                let spawnedBeforePause = presenter.rippleState?.ripples.count ?? 0
                #expect(spawnedBeforePause > 0)

                presenter.setOcclusionPaused(true)

                // Past the ~30 Hz throttle window so the sample is not dropped
                // for timing reasons — it must be rejected because of the pause,
                // reproducing the handleGlobalMouseMove → processMouseMove →
                // handleMouseLocation path the global monitor actually drives.
                presenter.processMouseMove(at: CGPoint(x: 900, y: 900), time: 2.0)
                #expect((presenter.rippleState?.ripples.count ?? 0) == spawnedBeforePause)
            }
        }
    }

    @Suite("mouse monitor")
    struct MouseMonitor {
        // The monitor registration is injected so the test can fire the exact
        // callback NSEvent would deliver — the real global monitor cannot be
        // triggered from a test, and its dispatch line is the only uncovered hop
        // between OS delivery and `handleGlobalMouseMove`.
        @MainActor
        @Test("attaches when enabled, fires the callback into handleGlobalMouseMove, and removes the same token on stop")
        func monitorLifecycle() async {
            // The handler type NSEvent delivers is non-Sendable, so it cannot
            // live in a Collector — a plain box records it instead.
            final class HandlerBox: @unchecked Sendable {
                var handler: ((NSEvent) -> Void)?
            }
            final class TokenBox: @unchecked Sendable {}
            let handlerBox = HandlerBox()
            let attached = Collector<Void>()
            let removed = Collector<ObjectIdentifier>()
            let token = TokenBox()
            // The whole exercise — not just construction — must stay inside the
            // dependency scope: firing the handler reads \.date through
            // RippleState, which would fall back to the live generator outside
            // it and record an issue.
            await withDependencies {
                $0.continuousClock = TestClock()
                $0.wallpaperInteractor = StubWallpaperInteractor(rippleConfig: .init(enabled: true))
                $0.configInteractor = FakeConfigInteractor()
                $0.date = .init { fixedDate }
            } operation: {
                let presenter = RipplePresenter(
                    screenRect: CGRect(x: -10_000, y: -10_000, width: 20_000, height: 20_000),
                    addGlobalMonitor: { handler in
                        handlerBox.handler = handler
                        attached.append(())
                        return token
                    },
                    removeGlobalMonitor: { removed.append(ObjectIdentifier($0 as AnyObject)) })

                presenter.start()
                await attached.waitForCount(1)

                // Fires the monitor callback — dispatches into
                // handleGlobalMouseMove, which runs its assumeIsolated hop on
                // this test's main actor.
                handlerBox.handler?(NSEvent())

                presenter.stop()
                await removed.waitForCount(1)
            }
            #expect(removed.contains { $0 == ObjectIdentifier(token) })
        }
    }
}

/// Mutable date source for advancing `\.date` within one `@MainActor` test.
/// The unchecked Sendable conformance is safe because tests mutate it only on
/// that actor.
private final class MutableClock: @unchecked Sendable {
    var now: Date
    init(now: Date) { self.now = now }
}
