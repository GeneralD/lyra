import Combine
import CoreGraphics
import Dependencies
import Domain
import TestSupport
import Testing

@testable import Presenters

private let initialLayout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
private let staleLayout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 1280, height: 720))
private let freshLayout = ScreenLayout(windowFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440))
private let screenA = ScreenInfo(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), visibleFrame: .zero)
private let screenB = ScreenInfo(frame: CGRect(x: 1920, y: 0, width: 1280, height: 720), visibleFrame: .zero)

/// What happened to the `n`th `resolveState` call (from 1), in the order it happened.
private enum GateEvent: Equatable, Sendable {
    case called(Int)
    case returned(Int)
}

/// Holds every `resolveState` answer until the test releases it, the way a
/// window snapshot held up by a saturated WindowServer holds a resolution
/// (#376). Call `n` returns once `releases` holds `n` values, so answers are
/// released in call order.
private final class GatedScreenInteractor: ScreenInteractor, @unchecked Sendable {
    let screenSelector: ScreenSelector = .main
    let screenDebounce: Double = 1
    let occlusionPauseEnabled = true
    /// The answer to each call, in call order; calls past the end repeat the last.
    var states = [ScreenState(layout: initialLayout, isOccluded: false, screen: screenA)]
    let changes = PassthroughSubject<Void, Never>()
    let releases = Collector<Void>()
    let events = Collector<GateEvent>()
    /// The `previousScreen` each call was made with.
    let previousScreens = Collector<ScreenInfo?>()

    var screenChanges: AnyPublisher<Void, Never> { changes.eraseToAnyPublisher() }

    func resolveLayout() -> ScreenLayout { initialLayout }

    @MainActor
    func resolveState(previousScreen: ScreenInfo?, wasPaused: Bool) async -> ScreenState {
        let call = previousScreens.count + 1
        previousScreens.append(previousScreen)
        events.append(.called(call))
        // Like the WindowServer call it stands in for, the wait ignores
        // cancellation: a presenter that stopped meanwhile still gets its
        // answer, only later.
        await Task { [releases] in await releases.waitForCount(call) }.value
        events.append(.returned(call))
        return states[min(call, states.count) - 1]
    }
}

@Suite("AppPresenter resolution queue (#376)", .timeLimit(.minutes(1)))
struct AppPresenterResolutionQueueTests {

    @MainActor
    @Test("triggers that arrive while a resolution waits are answered by one more, which reasserts the layout for a screen change")
    func triggersWaitingTogetherMergeIntoOneResolution() async {
        let interactor = GatedScreenInteractor()
        let clock = RecordingClock(TestClock())
        let presenter = withDependencies {
            $0.screenInteractor = interactor
            $0.continuousClock = clock
        } operation: {
            AppPresenter()
        }
        let notified = Collector<ScreenLayout>()

        // Occlusion pause resolves once at start; that resolution waits for its
        // snapshot.
        presenter.start()
        presenter.onWindowFrameChange { notified.append($0) }
        await interactor.events.waitFor { $0 == .called(1) }

        // While it waits: a screen change, then a poll tick. The tick has been
        // sent once the poll task asks for its next sleep, and the marker queued
        // after both `.receive(on: DispatchQueue.main)` deliveries runs after
        // them, so both triggers are waiting before the first answer is released.
        interactor.changes.send(())
        #expect(await clock.waitForSleeps(of: .seconds(1), count: 1))
        await clock.base.advance(by: clock.elapsing(.seconds(1)))
        #expect(await clock.waitForSleeps(of: .seconds(1), count: 2))
        await flushMainQueue()

        // The start tick's answer repeats the launch layout: no notification.
        // One more resolution answers both waiting triggers, and it reasserts the
        // unchanged layout because one of them was a screen change (#265).
        interactor.releases.append(())
        await interactor.events.waitFor { $0 == .called(2) }
        interactor.releases.append(())
        await notified.waitForCount(1)

        // The second resolution started only after the first had answered, and
        // no third one followed it: a third would have started in the same job
        // that applied the second, before the notification's main-queue hop.
        #expect(interactor.events.values == [.called(1), .returned(1), .called(2), .returned(2)])
        #expect(notified.values == [initialLayout])
        presenter.stop()
    }

    @MainActor
    @Test("a resolution still waiting when stop() runs applies nothing, and the next start() still resolves one at a time")
    func resolutionCancelledByStopAppliesNothing() async {
        let interactor = GatedScreenInteractor()
        interactor.states = [
            ScreenState(layout: staleLayout, isOccluded: true, screen: screenA),
            ScreenState(layout: freshLayout, isOccluded: false, screen: screenB),
        ]
        let presenter = withDependencies {
            $0.screenInteractor = interactor
            // A TestClock left un-advanced sends no tick: start's own resolution
            // and the screen change below are the only triggers.
            $0.continuousClock = TestClock()
        } operation: {
            AppPresenter()
        }
        let layouts = Collector<ScreenLayout>()
        let paused = Collector<Bool>()
        let observations = [
            presenter.$layout.sink { layouts.append($0) },
            presenter.$isRenderingPaused.sink { paused.append($0) },
        ]

        presenter.start()
        await interactor.events.waitFor { $0 == .called(1) }
        presenter.stop()

        // A later start() resolves again while the stopped one's resolution is
        // still waiting; that one's answer arrives only now.
        presenter.start()
        await interactor.events.waitFor { $0 == .called(2) }
        interactor.releases.append(())
        await interactor.events.waitFor { $0 == .returned(1) }

        // A screen change while the new resolution waits must queue behind it,
        // not start a second resolution next to it: the marker runs after the
        // change's main-queue delivery, and after any resolution it started.
        interactor.changes.send(())
        await flushMainQueue()
        interactor.releases.append(())
        await interactor.events.waitFor { $0 == .called(3) }
        interactor.releases.append(())
        await interactor.events.waitFor { $0 == .returned(3) }

        #expect(
            interactor.events.values == [
                .called(1), .called(2), .returned(1), .returned(2), .called(3), .returned(3),
            ])
        #expect(!layouts.contains { $0 == staleLayout })
        #expect(!paused.contains { $0 })
        #expect(interactor.previousScreens.values == [nil, nil, screenB])
        #expect(presenter.layout == freshLayout)
        presenter.stop()
        withExtendedLifetime(observations) {}
    }
}
