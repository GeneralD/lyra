import Combine
import ConcurrencyExtras
import CoreGraphics
import Dependencies
import Domain
import TestSupport
import Testing

@testable import Presenters

// MARK: - Stub

/// Two distinct screens used by the wiring tests below to prove `AppPresenter`
/// threads the resolved screen's *identity* through `resolveState`, not just
/// the `wasPaused` boolean (#355).
private let screenA = ScreenInfo(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), visibleFrame: .zero)
private let screenB = ScreenInfo(frame: CGRect(x: 1920, y: 0, width: 1280, height: 720), visibleFrame: .zero)

private struct StubScreenInteractor: ScreenInteractor, @unchecked Sendable {
    var screenSelector: ScreenSelector = .main
    var screenDebounce: Double = 5
    var occlusionPauseEnabled: Bool = false
    var layoutToReturn: ScreenLayout
    var isOccludedToReturn: Bool = false
    var screenChanges: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher()

    func resolveLayout() -> ScreenLayout { layoutToReturn }

    @MainActor
    func resolveState(previousScreen: ScreenInfo?, wasPaused: Bool) async -> ScreenState {
        // Like the live interactor, a disabled occlusion pause never occludes.
        ScreenState(layout: layoutToReturn, isOccluded: occlusionPauseEnabled && isOccludedToReturn)
    }
}

private final class MutableInteractor: ScreenInteractor, @unchecked Sendable {
    var screenSelector: ScreenSelector
    var screenDebounce: Double
    var occlusionPauseEnabled: Bool = false
    var layoutToReturn: ScreenLayout
    var isOccludedToReturn: Bool = false
    /// The screen `resolveState` reports as resolved (#355). Defaults to a
    /// fixed screen so existing tests, which don't care about screen
    /// identity, are unaffected.
    var screenToReturn: ScreenInfo? = screenA
    let changes = PassthroughSubject<Void, Never>()
    /// Records the upstream cancellation `AppPresenter.stop()` triggers via
    /// `cancellables.removeAll()`, so tests can await the teardown itself
    /// instead of guessing how long propagation takes.
    let screenChangesCancellations = Collector<Void>()
    /// Records every `resolveState(previousScreen:wasPaused:)` call, so tests
    /// can prove that `stop()` genuinely halts further evaluation instead of
    /// guessing a duration after which none should have happened. A call is
    /// recorded once its answer is fixed, and the presenter applies that answer
    /// in the same main-actor job, so a test resumed by the record sees it
    /// applied and can change the next answer without racing this one.
    let resolveStateCalls = Collector<Void>()
    /// Records the `previousScreen` argument received on each call, so tests
    /// can prove `AppPresenter` forwards the screen it last resolved rather
    /// than only the `wasPaused` boolean (#355).
    let receivedPreviousScreens = Collector<ScreenInfo?>()
    var screenChanges: AnyPublisher<Void, Never> {
        changes
            .handleEvents(receiveCancel: { [screenChangesCancellations] in
                screenChangesCancellations.append(())
            })
            .eraseToAnyPublisher()
    }

    init(layout: ScreenLayout, selector: ScreenSelector = .main, debounce: Double = 5) {
        layoutToReturn = layout
        screenSelector = selector
        screenDebounce = debounce
    }

    func resolveLayout() -> ScreenLayout { layoutToReturn }

    @MainActor
    func resolveState(previousScreen: ScreenInfo?, wasPaused: Bool) async -> ScreenState {
        // Like the live interactor, a disabled occlusion pause never occludes.
        let state = ScreenState(
            layout: layoutToReturn, isOccluded: occlusionPauseEnabled && isOccludedToReturn, screen: screenToReturn)
        receivedPreviousScreens.append(previousScreen)
        resolveStateCalls.append(())
        return state
    }
}

// MARK: - Tests

@Suite("AppPresenter", .timeLimit(.minutes(1)))
struct AppPresenterTests {

    @MainActor
    @Test("start() sets layout from ScreenInteractor")
    func startSetsLayout() async {
        let expected = ScreenLayout(
            windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            hostingFrame: CGRect(x: 0, y: 0, width: 1920, height: 1040),
            screenOrigin: CGPoint(x: 0, y: 40)
        )

        let presenter = withDependencies {
            $0.screenInteractor = StubScreenInteractor(layoutToReturn: expected)
        } operation: {
            AppPresenter()
        }
        presenter.start()

        await settle(presenter.$layout) { $0.windowFrame == expected.windowFrame }

        #expect(presenter.layout.windowFrame == expected.windowFrame)
        #expect(presenter.layout.hostingFrame == expected.hostingFrame)
        #expect(presenter.layout.screenOrigin == expected.screenOrigin)
    }

    @MainActor
    @Test("screenChanges publisher triggers layout refresh")
    func screenChangesUpdates() async {
        let initial = ScreenLayout(
            windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            hostingFrame: CGRect(x: 0, y: 0, width: 1920, height: 1040),
            screenOrigin: CGPoint(x: 0, y: 40)
        )
        let updated = ScreenLayout(
            windowFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            hostingFrame: CGRect(x: 0, y: 0, width: 2560, height: 1400),
            screenOrigin: CGPoint(x: 0, y: 40)
        )

        let interactor = MutableInteractor(layout: initial)

        let presenter = withDependencies {
            $0.screenInteractor = interactor
        } operation: {
            AppPresenter()
        }
        presenter.start()

        // Wait for initial Just(()) to flush
        await settle(presenter.$layout) { $0.windowFrame == initial.windowFrame }
        #expect(presenter.layout.windowFrame == initial.windowFrame)

        interactor.layoutToReturn = updated
        interactor.changes.send(())

        await settle(presenter.$layout) { $0.windowFrame == updated.windowFrame }

        #expect(presenter.layout.windowFrame == updated.windowFrame)
        #expect(presenter.layout.hostingFrame == updated.hostingFrame)
    }

    @MainActor
    @Test("default layout is zero before start()")
    func defaultLayoutBeforeStart() {
        withDependencies {
            $0.screenInteractor = StubScreenInteractor(
                layoutToReturn: ScreenLayout(
                    windowFrame: CGRect(x: 0, y: 0, width: 100, height: 100)
                )
            )
        } operation: {
            let presenter = AppPresenter()

            // Before start(), layout should be the default (.zero)
            #expect(presenter.layout.windowFrame == .zero)
            #expect(presenter.layout.hostingFrame == .zero)
        }
    }

    @MainActor
    @Test("vacant mode triggers periodic recalculation")
    func vacantPolling() async {
        let initial = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let updated = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440))

        let interactor = MutableInteractor(layout: initial, selector: .vacant, debounce: 1)
        let clock = RecordingClock(TestClock())
        let presenter = withDependencies {
            $0.screenInteractor = interactor
            $0.continuousClock = clock
        } operation: {
            AppPresenter()
        }

        presenter.start()
        #expect(presenter.layout.windowFrame == initial.windowFrame)

        interactor.layoutToReturn = updated

        // Advance only once the polling task's sleep is on record (#386).
        #expect(await clock.waitForSleeps(of: .seconds(1), count: 1))
        await clock.base.advance(by: clock.elapsing(.seconds(1)))

        await settle(presenter.$layout) { $0.windowFrame == updated.windowFrame }

        #expect(presenter.layout.windowFrame == updated.windowFrame)
        presenter.stop()
    }

    @MainActor
    @Test("stop() cancels vacant polling")
    func stopCancelsPolling() async {
        let layout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let presenter = withDependencies {
            $0.screenInteractor = StubScreenInteractor(
                screenSelector: .vacant,
                layoutToReturn: layout
            )
            $0.continuousClock = TestClock()
        } operation: {
            AppPresenter()
        }

        presenter.start()
        presenter.stop()
        // No crash or infinite loop — polling task is cancelled
    }

    @MainActor
    @Test("bind(ripplePresenter:) pushes current rippleRect on subscription")
    func bindRippleInitial() async {
        let layout = ScreenLayout(
            windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            hostingFrame: CGRect(x: 0, y: 0, width: 1920, height: 1040),
            screenOrigin: CGPoint(x: 100, y: 40)
        )

        let interactor = MutableInteractor(layout: layout)
        let (presenter, ripple) = withDependencies {
            $0.screenInteractor = interactor
        } operation: {
            (AppPresenter(), RipplePresenter())
        }

        presenter.bind(ripplePresenter: ripple)
        presenter.start()

        // ripple.screenOrigin isn't @Published; bind() subscribes to $layout
        // synchronously, so settling on it also proves the ripple was updated.
        await settle(presenter.$layout) { $0.screenOrigin == CGPoint(x: 100, y: 40) }
        #expect(ripple.screenOrigin == CGPoint(x: 100, y: 40))
    }

    @MainActor
    @Test("bind(ripplePresenter:) forwards subsequent layout changes")
    func bindRippleForwardsUpdates() async {
        let initial = ScreenLayout(
            windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            hostingFrame: CGRect(x: 0, y: 0, width: 1920, height: 1040),
            screenOrigin: CGPoint(x: 0, y: 40)
        )
        let updated = ScreenLayout(
            windowFrame: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
            hostingFrame: CGRect(x: 0, y: 0, width: 1920, height: 1040),
            screenOrigin: CGPoint(x: 1920, y: 40)
        )

        let interactor = MutableInteractor(layout: initial)
        let (presenter, ripple) = withDependencies {
            $0.screenInteractor = interactor
        } operation: {
            (AppPresenter(), RipplePresenter())
        }

        presenter.bind(ripplePresenter: ripple)
        presenter.start()
        // ripple.screenOrigin isn't @Published; settle on the $layout it derives from.
        await settle(presenter.$layout) { $0.screenOrigin == CGPoint(x: 0, y: 40) }
        #expect(ripple.screenOrigin == CGPoint(x: 0, y: 40))

        interactor.layoutToReturn = updated
        interactor.changes.send(())

        await settle(presenter.$layout) { $0.screenOrigin == CGPoint(x: 1920, y: 40) }
        #expect(ripple.screenOrigin == CGPoint(x: 1920, y: 40))
    }

    @MainActor
    @Test("onWindowFrameChange fires after every screen-change signal, even when the resolved frame is unchanged (regression: #265)")
    func onWindowFrameChangeReassertsUnchangedFrame() async {
        let first = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let sameFrame = ScreenLayout(
            windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            hostingFrame: CGRect(x: 0, y: 0, width: 1920, height: 1040)
        )
        let different = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440))

        let interactor = MutableInteractor(layout: first)
        let presenter = withDependencies {
            $0.screenInteractor = interactor
        } operation: {
            AppPresenter()
        }

        final class Counter: @unchecked Sendable {
            @Published var count = 0
        }
        let counter = Counter()

        presenter.start()
        // Wait for initial layout to flush
        await settle(presenter.$layout) { $0.windowFrame == first.windowFrame }
        // Subscribe after start so the current layout is dropped.
        presenter.onWindowFrameChange { _ in counter.count += 1 }

        // Each signal is sent once the previous one has been answered: signals
        // that arrive while a resolution is still waiting are answered together
        // by the next one (#376), which reasserts the layout once for all of them.

        // Same windowFrame (different hostingFrame) → still fires so the window
        // can heal from system-side moves during display reconfiguration.
        interactor.layoutToReturn = sameFrame
        interactor.changes.send(())
        await settle(counter.$count) { $0 >= 1 }

        // Identical layout → still fires for the same reason.
        interactor.changes.send(())
        await settle(counter.$count) { $0 >= 2 }

        // Different windowFrame → fires.
        interactor.layoutToReturn = different
        interactor.changes.send(())
        await settle(counter.$count) { $0 >= 3 }

        #expect(counter.count == 3)
    }

    @MainActor
    @Test("stop() unsubscribes from screenChanges")
    func stopUnsubscribesScreenChanges() async {
        let initial = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let updated = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440))

        let interactor = MutableInteractor(layout: initial)
        let presenter = withDependencies {
            $0.screenInteractor = interactor
        } operation: {
            AppPresenter()
        }

        presenter.start()
        await settle(presenter.$layout) { $0.windowFrame == initial.windowFrame }
        presenter.stop()

        // Wait for the actual unsubscription (cancellables.removeAll() cancelling
        // the screenChanges pipeline), not a guessed propagation delay. Once the
        // publisher has observed its subscriber cancel, a later send(_:) has no
        // subscriber left and is a synchronous no-op.
        await interactor.screenChangesCancellations.waitForCount(1)

        interactor.layoutToReturn = updated
        interactor.changes.send(())

        #expect(presenter.layout.windowFrame == initial.windowFrame)
    }

    @MainActor
    @Test("stop() releases bindings")
    func stopReleasesBindings() async {
        let layout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let (presenter, ripple) = withDependencies {
            $0.screenInteractor = StubScreenInteractor(layoutToReturn: layout)
        } operation: {
            (AppPresenter(), RipplePresenter())
        }

        presenter.bind(ripplePresenter: ripple)
        presenter.start()
        presenter.stop()
        // No assertion — exercises the cancellables.removeAll() branch.
    }

    @MainActor
    @Test("config ping re-resolves the layout (screen re-selection hot-reload)")
    func configPingReResolvesLayout() async {
        let initial = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let updated = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 3840, height: 2160))

        let screen = MutableInteractor(layout: initial)
        let config = FakeConfigInteractor()

        let presenter = withDependencies {
            $0.screenInteractor = screen
            $0.configInteractor = config
        } operation: {
            AppPresenter()
        }

        presenter.start()
        await settle(presenter.$layout) { $0.windowFrame == initial.windowFrame }

        // A config reload changed the screen selector — the interactor now resolves
        // a different display. The ping must re-resolve without a restart.
        screen.layoutToReturn = updated
        config.fire()
        await settle(presenter.$layout) { $0.windowFrame == updated.windowFrame }

        #expect(presenter.layout.windowFrame == updated.windowFrame)
        presenter.stop()
    }

    @MainActor
    @Test("config ping that switches selector to vacant starts polling")
    func configPingStartsVacantPolling() async {
        let initial = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let polled = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440))

        // Starts in .main (no polling). A config reload switches to .vacant.
        let screen = MutableInteractor(layout: initial, selector: .main, debounce: 1)
        let config = FakeConfigInteractor()
        let clock = RecordingClock(TestClock())

        let presenter = withDependencies {
            $0.screenInteractor = screen
            $0.configInteractor = config
            $0.continuousClock = clock
        } operation: {
            AppPresenter()
        }

        presenter.start()
        await settle(presenter.$layout) { $0.windowFrame == initial.windowFrame }

        // Switch to vacant via reload. layoutToReturn is still `initial`, so the
        // immediate re-resolve does not change the layout — only polling can.
        // `.main` with occlusion off neither polls nor resolves at start, so the
        // first `resolveState` call is the reload's own; once it is recorded its
        // answer is fixed, and changing the next one below cannot leak into it.
        screen.screenSelector = .vacant
        config.fire()
        await screen.resolveStateCalls.waitForCount(1)
        #expect(presenter.layout.windowFrame == initial.windowFrame)

        // Polling is now armed: a later layout change is picked up on the next tick.
        screen.layoutToReturn = polled
        #expect(await clock.waitForSleeps(of: .seconds(1), count: 1))
        await clock.base.advance(by: clock.elapsing(.seconds(1)))
        await settle(presenter.$layout) { $0.windowFrame == polled.windowFrame }

        #expect(presenter.layout.windowFrame == polled.windowFrame)
        presenter.stop()
    }

    // MARK: - Occlusion pause (#355)

    @MainActor
    @Test("occlusion pause enabled and covered pauses rendering")
    func occlusionPausesWhenCovered() async {
        let layout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let interactor = MutableInteractor(layout: layout, selector: .main, debounce: 1)
        interactor.occlusionPauseEnabled = true
        interactor.isOccludedToReturn = true
        let testClock = TestClock()

        let presenter = withDependencies {
            $0.screenInteractor = interactor
            $0.continuousClock = testClock
        } operation: {
            AppPresenter()
        }

        presenter.start()

        // A screen already covered at daemon startup must not wait for the
        // first poll tick (up to screenDebounce later, default 5s) or a
        // screenChanges notification before pausing — a synthetic tick
        // evaluates it right after start() instead (#355), so no
        // testClock.advance() is needed here.
        await settle(presenter.$isRenderingPaused) { $0 }

        #expect(presenter.isRenderingPaused)
        presenter.stop()
    }

    @MainActor
    @Test("occlusion pause resumes rendering once uncovered")
    func occlusionResumesWhenUncovered() async {
        let layout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let interactor = MutableInteractor(layout: layout, selector: .main, debounce: 1)
        interactor.occlusionPauseEnabled = true
        interactor.isOccludedToReturn = true
        let clock = RecordingClock(TestClock())

        let presenter = withDependencies {
            $0.screenInteractor = interactor
            $0.continuousClock = clock
        } operation: {
            AppPresenter()
        }

        presenter.start()
        // The verdict at start pauses (#355); the poll tick below has to resume.
        await settle(presenter.$isRenderingPaused) { $0 }

        interactor.isOccludedToReturn = false
        #expect(await clock.waitForSleeps(of: .seconds(1), count: 1))
        await clock.base.advance(by: clock.elapsing(.seconds(1)))
        await settle(presenter.$isRenderingPaused) { !$0 }

        #expect(!presenter.isRenderingPaused)
        presenter.stop()
    }

    @MainActor
    @Test("screenChanges re-evaluates occlusion immediately, without waiting for a poll tick")
    func screenChangesReevaluatesOcclusionImmediately() async {
        let layout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        // A large debounce means a poll tick could not plausibly fire during
        // this test — proving the transition below came from screenChanges.
        let interactor = MutableInteractor(layout: layout, selector: .main, debounce: 60)
        interactor.occlusionPauseEnabled = true
        interactor.isOccludedToReturn = false

        let presenter = withDependencies {
            $0.screenInteractor = interactor
            // occlusionPauseEnabled arms polling in start(); a TestClock left
            // un-advanced keeps its sleep parked so only screenChanges below
            // can plausibly drive the transition.
            $0.continuousClock = TestClock()
        } operation: {
            AppPresenter()
        }

        presenter.start()

        interactor.isOccludedToReturn = true
        interactor.changes.send(())

        await settle(presenter.$isRenderingPaused) { $0 }

        #expect(presenter.isRenderingPaused)
        presenter.stop()
    }

    @MainActor
    @Test("config ping disabling occlusion pause resumes rendering immediately")
    func configPingDisablingResumesImmediately() async {
        let layout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let interactor = MutableInteractor(layout: layout, selector: .main, debounce: 60)
        interactor.occlusionPauseEnabled = true
        interactor.isOccludedToReturn = true
        let config = FakeConfigInteractor()

        let presenter = withDependencies {
            $0.screenInteractor = interactor
            $0.configInteractor = config
            // occlusionPauseEnabled arms polling in start(); a TestClock left
            // un-advanced keeps its sleep parked for the duration of this test.
            $0.continuousClock = TestClock()
        } operation: {
            AppPresenter()
        }

        presenter.start()
        interactor.changes.send(())
        await settle(presenter.$isRenderingPaused) { $0 }

        interactor.occlusionPauseEnabled = false
        config.fire()
        // A TestClock left un-advanced sends no tick, so only the reload's own
        // resolution can resume rendering.
        await settle(presenter.$isRenderingPaused) { !$0 }

        #expect(!presenter.isRenderingPaused)
        presenter.stop()
    }

    @MainActor
    @Test("config ping enabling occlusion pause evaluates immediately")
    func configPingEnablingEvaluatesImmediately() async {
        let layout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let interactor = MutableInteractor(layout: layout, selector: .main, debounce: 60)
        interactor.occlusionPauseEnabled = false
        interactor.isOccludedToReturn = true
        let config = FakeConfigInteractor()

        let presenter = withDependencies {
            $0.screenInteractor = interactor
            $0.configInteractor = config
            // The config ping below flips occlusionPauseEnabled to true, which
            // arms polling via restartPolling(); a TestClock left un-advanced
            // keeps its sleep parked for the duration of this test.
            $0.continuousClock = TestClock()
        } operation: {
            AppPresenter()
        }

        presenter.start()
        #expect(!presenter.isRenderingPaused)

        interactor.occlusionPauseEnabled = true
        config.fire()
        // A TestClock left un-advanced sends no tick, so only the reload's own
        // resolution can pause rendering.
        await settle(presenter.$isRenderingPaused) { $0 }

        #expect(presenter.isRenderingPaused)
        presenter.stop()
    }

    @MainActor
    @Test("stop() resets the pause state and halts further occlusion evaluation")
    func stopResetsAndHaltsPolling() async {
        let layout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let interactor = MutableInteractor(layout: layout, selector: .main, debounce: 1)
        interactor.occlusionPauseEnabled = true
        interactor.isOccludedToReturn = true
        let clock = RecordingClock(TestClock())

        let presenter = withDependencies {
            $0.screenInteractor = interactor
            $0.continuousClock = clock
        } operation: {
            AppPresenter()
        }

        presenter.start()
        await settle(presenter.$isRenderingPaused) { $0 }
        // The poll task is in its sleep: the timer `stop()` has to drop.
        #expect(await clock.waitForSleeps(of: .seconds(1), count: 1))

        presenter.stop()
        #expect(!presenter.isRenderingPaused)

        // Wait for the actual teardown of the merge pipeline (mirrors
        // `stopUnsubscribesScreenChanges` above): a tick sent after it reaches
        // no `resolveState` call.
        await interactor.screenChangesCancellations.waitForCount(1)
        let callsAfterStop = interactor.resolveStateCalls.count

        // And no tick is sent: the poll task's sleep ends cancelled instead of
        // staying pending until the clock moves (#386).
        #expect(await clock.waitForNoPendingSleeps(of: .seconds(1)))
        #expect(clock.cancelledCount(of: .seconds(1)) == 1)
        #expect(clock.elapsedCount(of: .seconds(1)) == 0)

        #expect(interactor.resolveStateCalls.count == callsAfterStop)
    }

    @MainActor
    @Test("occlusion pause enabled without a vacant selector still polls")
    func pollsWhenOcclusionEnabledEvenWithoutVacantSelector() async {
        let initial = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let updated = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440))
        let interactor = MutableInteractor(layout: initial, selector: .main, debounce: 1)
        interactor.occlusionPauseEnabled = true
        let clock = RecordingClock(TestClock())

        let presenter = withDependencies {
            $0.screenInteractor = interactor
            $0.continuousClock = clock
        } operation: {
            AppPresenter()
        }

        presenter.start()
        #expect(presenter.layout.windowFrame == initial.windowFrame)
        // The verdict at start (#355) resolves first. Changing the layout only
        // after it means a poll tick is the one thing that can pick it up.
        await interactor.resolveStateCalls.waitForCount(1)

        interactor.layoutToReturn = updated
        #expect(await clock.waitForSleeps(of: .seconds(1), count: 1))
        await clock.base.advance(by: clock.elapsing(.seconds(1)))

        await settle(presenter.$layout) { $0.windowFrame == updated.windowFrame }

        #expect(presenter.layout.windowFrame == updated.windowFrame)
        presenter.stop()
    }

    @MainActor
    @Test("onWindowFrameChange is not called for a poll tick whose layout is unchanged")
    func onWindowFrameChangeSkipsUnchangedTick() async {
        let layout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let interactor = MutableInteractor(layout: layout, selector: .vacant, debounce: 1)
        let clock = RecordingClock(TestClock())

        let presenter = withDependencies {
            $0.screenInteractor = interactor
            $0.continuousClock = clock
        } operation: {
            AppPresenter()
        }

        let notified = Collector<ScreenLayout>()

        presenter.start()
        await settle(presenter.$layout) { $0.windowFrame == layout.windowFrame }
        presenter.onWindowFrameChange { notified.append($0) }

        // The tick resolves the same layout — no notification expected. Wait
        // for the tick's own `resolveState` call: the presenter applies its
        // answer in the same main-actor job, so the change below cannot reach
        // this tick.
        #expect(await clock.waitForSleeps(of: .seconds(1), count: 1))
        await clock.base.advance(by: clock.elapsing(.seconds(1)))
        await interactor.resolveStateCalls.waitForCount(1)

        // Sentinel: a genuine screenChanges signal always notifies (#265), with a
        // layout only it can produce. Notifications arrive in order on one
        // pipeline, so a notification from the tick would sit before it.
        let sentinel = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 3840, height: 2160))
        interactor.layoutToReturn = sentinel
        interactor.changes.send(())
        await notified.waitFor { $0 == sentinel }

        #expect(notified.values == [sentinel])
        presenter.stop()
    }

    @MainActor
    @Test("onRenderingPausedChange is not called for a duplicate value")
    func onRenderingPausedChangeSkipsDuplicates() async {
        let layout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let interactor = MutableInteractor(layout: layout, selector: .vacant, debounce: 1)
        interactor.occlusionPauseEnabled = true
        interactor.isOccludedToReturn = true
        let clock = RecordingClock(TestClock())

        let presenter = withDependencies {
            $0.screenInteractor = interactor
            $0.continuousClock = clock
        } operation: {
            AppPresenter()
        }

        let pausedValues = Collector<Bool>()

        presenter.start()
        presenter.onRenderingPausedChange { paused in pausedValues.append(paused) }

        // The verdict at start (#355): false → true, one notification.
        await pausedValues.waitForCount(1)

        // A poll tick with the same occlusion verdict must not notify again.
        // Wait for its own `resolveState` call — the second, after the start
        // verdict's — recorded once its answer is fixed, so the mutation below
        // can't race ahead of this tick reading the verdict it's meant to repeat.
        #expect(await clock.waitForSleeps(of: .seconds(1), count: 1))
        await clock.base.advance(by: clock.elapsing(.seconds(1)))
        await interactor.resolveStateCalls.waitForCount(2)

        #expect(pausedValues.count == 1)

        // Sentinel: a real transition now lands the total at exactly 2 (not
        // 3), proving the repeated `true` tick above contributed nothing.
        interactor.isOccludedToReturn = false
        interactor.changes.send(())
        await pausedValues.waitForCount(2)

        #expect(pausedValues.values == [true, false])
        presenter.stop()
    }

    @MainActor
    @Test("resolveState is called with the last resolved screen, not just wasPaused, so hysteresis can be scoped per screen (#355)")
    func forwardsLastResolvedScreen() async {
        let layout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let interactor = MutableInteractor(layout: layout, selector: .main, debounce: 60)
        interactor.occlusionPauseEnabled = true
        interactor.screenToReturn = screenA

        let presenter = withDependencies {
            $0.screenInteractor = interactor
            // occlusionPauseEnabled arms polling; a TestClock left un-advanced
            // keeps its sleep parked so only screenChanges below drives evaluation.
            $0.continuousClock = TestClock()
        } operation: {
            AppPresenter()
        }

        presenter.start()

        // First evaluation: the synthetic startup tick (#355) runs before
        // screenChanges ever fires, so it is the one with no previous screen.
        await interactor.receivedPreviousScreens.waitForCount(1)
        #expect(interactor.receivedPreviousScreens.values[0] == nil)

        // Second evaluation: AppPresenter must forward the screen the FIRST call
        // resolved (screenA) — not merely repeat the `wasPaused` boolean it
        // returned, which alone cannot tell the interactor whether the screen
        // about to be resolved is the same one.
        interactor.screenToReturn = screenB
        interactor.changes.send(())
        await interactor.receivedPreviousScreens.waitForCount(2)
        #expect(interactor.receivedPreviousScreens.values[1] == screenA)

        presenter.stop()
    }

    @MainActor
    @Test("stop() clears the tracked resolved screen so a later start() does not inherit it (#355)")
    func stopClearsLastResolvedScreen() async {
        let layout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let interactor = MutableInteractor(layout: layout, selector: .main, debounce: 60)
        interactor.occlusionPauseEnabled = true
        interactor.screenToReturn = screenA

        let presenter = withDependencies {
            $0.screenInteractor = interactor
            $0.continuousClock = TestClock()
        } operation: {
            AppPresenter()
        }

        // occlusionPauseEnabled means start() itself fires a synthetic
        // evaluation tick (#355), so no explicit screenChanges send is
        // needed to observe the previousScreen each start() forwards.
        presenter.start()
        await interactor.receivedPreviousScreens.waitForCount(1)
        presenter.stop()

        presenter.start()
        await interactor.receivedPreviousScreens.waitForCount(2)

        #expect(interactor.receivedPreviousScreens.values[1] == nil)
        presenter.stop()
    }
}
