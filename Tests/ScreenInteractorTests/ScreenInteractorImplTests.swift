import AppKit
import Combine
import CoreGraphics
import Dependencies
import Domain
import TestSupport
import Testing

@testable import ScreenInteractor

// MARK: - Stubs

private struct StubConfigUseCase: ConfigUseCase, Sendable {
    var style: AppStyle = .init()
    var appStyle: AppStyle { style }
    func reload() -> ConfigReloadOutcome { .updated(appStyle) }
    func template(format: ConfigFormat) -> String? { nil }
    func writeTemplate(format: ConfigFormat, force: Bool) throws -> String { "" }
    var existingConfigPath: String? { nil }
}

/// The snapshot `CountingScreenProvider` hands out, so a test can tell that
/// every measurement used the one snapshot the resolution took (#376).
private let countedSnapshot = WindowSnapshot(frames: [CGRect(x: 1, y: 2, width: 3, height: 4)])

private final class CountingScreenProvider: ScreenProvider, @unchecked Sendable {
    var screens: [ScreenInfo] = []
    var mainScreen: ScreenInfo? = nil
    var occupancyHandler: @Sendable (ScreenInfo) -> Double = { _ in 0 }
    var coverageHandler: @Sendable (ScreenInfo) -> Double = { _ in 0 }
    private(set) var snapshotCallCount = 0
    private(set) var backgroundSnapshotCallCount = 0
    private(set) var occupancyCallCount = 0
    private(set) var coverageCallCount = 0
    /// Every snapshot `windowOccupancy` / `windowCoverage` measured against.
    private(set) var measuredSnapshots: [WindowSnapshot] = []

    /// Each WindowServer call the interactor asked for, on either path.
    var totalSnapshotCount: Int { snapshotCallCount + backgroundSnapshotCallCount }

    func windowSnapshot() -> WindowSnapshot {
        snapshotCallCount += 1
        return countedSnapshot
    }

    func windowSnapshotInBackground() async -> WindowSnapshot {
        backgroundSnapshotCallCount += 1
        return countedSnapshot
    }

    func windowOccupancy(for screen: ScreenInfo, in snapshot: WindowSnapshot) -> Double {
        occupancyCallCount += 1
        measuredSnapshots.append(snapshot)
        return occupancyHandler(screen)
    }

    func windowCoverage(for screen: ScreenInfo, in snapshot: WindowSnapshot) -> Double {
        coverageCallCount += 1
        measuredSnapshots.append(snapshot)
        return coverageHandler(screen)
    }
}

private struct StubScreenProvider: ScreenProvider {
    var screens: [ScreenInfo] = []
    var mainScreen: ScreenInfo? = nil
    var occupancyHandler: @Sendable (ScreenInfo) -> Double = { _ in 0 }
    var coverageHandler: @Sendable (ScreenInfo) -> Double = { _ in 0 }

    func windowSnapshot() -> WindowSnapshot { WindowSnapshot(frames: []) }

    func windowSnapshotInBackground() async -> WindowSnapshot { WindowSnapshot(frames: []) }

    func windowOccupancy(for screen: ScreenInfo, in snapshot: WindowSnapshot) -> Double {
        occupancyHandler(screen)
    }

    func windowCoverage(for screen: ScreenInfo, in snapshot: WindowSnapshot) -> Double {
        coverageHandler(screen)
    }
}

private let largeScreen = ScreenInfo(
    frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
    visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1055)
)
private let smallScreen = ScreenInfo(
    frame: CGRect(x: 1920, y: 0, width: 1280, height: 720),
    visibleFrame: CGRect(x: 1920, y: 25, width: 1280, height: 695)
)
private let twoScreens = [largeScreen, smallScreen]

// MARK: - Tests

@Suite("ScreenInteractor")
struct ScreenInteractorImplTests {

    @Suite("screenSelector")
    struct ScreenSelectorTests {
        @Test("default screenSelector is .main")
        func defaultIsMain() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase()
                $0.screenProvider = StubScreenProvider()
            } operation: {
                ScreenInteractorImpl()
            }
            #expect(interactor.screenSelector == .main)
        }

        @Test("screenSelector reflects config value")
        func reflectsConfig() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .largest))
                $0.screenProvider = StubScreenProvider()
            } operation: {
                ScreenInteractorImpl()
            }
            #expect(interactor.screenSelector == .largest)
        }
    }

    @Suite("resolveLayout")
    struct ResolveLayoutTests {
        @Test("empty screens returns zero layout")
        func emptyScreens() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase()
                $0.screenProvider = StubScreenProvider(screens: [])
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.windowFrame == .zero)
        }

        @Test(".main selector uses mainScreen")
        func mainSelector() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .main))
                $0.screenProvider = StubScreenProvider(screens: twoScreens, mainScreen: smallScreen)
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.windowFrame == smallScreen.frame)
        }

        @Test(".main falls back to first screen when mainScreen is nil")
        func mainFallback() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .main))
                $0.screenProvider = StubScreenProvider(screens: twoScreens, mainScreen: nil)
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.windowFrame == largeScreen.frame)
        }

        @Test(".primary selector uses first screen")
        func primarySelector() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .primary))
                $0.screenProvider = StubScreenProvider(screens: twoScreens)
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.windowFrame == largeScreen.frame)
        }

        @Test(".index selects correct screen")
        func indexSelector() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .index(1)))
                $0.screenProvider = StubScreenProvider(screens: twoScreens)
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.windowFrame == smallScreen.frame)
        }

        @Test(".index out of range falls back to first screen")
        func indexOutOfRange() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .index(999)))
                $0.screenProvider = StubScreenProvider(screens: twoScreens)
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.windowFrame == largeScreen.frame)
        }

        @Test(".index negative falls back to first screen")
        func indexNegative() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .index(-1)))
                $0.screenProvider = StubScreenProvider(screens: twoScreens)
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.windowFrame == largeScreen.frame)
        }

        @Test(".smallest selector picks smallest by area")
        func smallestSelector() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .smallest))
                $0.screenProvider = StubScreenProvider(screens: twoScreens)
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.windowFrame == smallScreen.frame)
        }

        @Test(".largest selector picks largest by area")
        func largestSelector() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .largest))
                $0.screenProvider = StubScreenProvider(screens: twoScreens)
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.windowFrame == largeScreen.frame)
        }

        @Test("hostingFrame is computed from visible frame offset")
        func hostingFrameComputed() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .primary))
                $0.screenProvider = StubScreenProvider(screens: [largeScreen])
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.hostingFrame.origin.x == 0)
            #expect(layout.hostingFrame.origin.y == 25)
            #expect(layout.hostingFrame.width == 1920)
            #expect(layout.hostingFrame.height == 1055)
        }

        @Test("screenOrigin reflects visible frame origin")
        func screenOriginFromVisibleFrame() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .index(1)))
                $0.screenProvider = StubScreenProvider(screens: twoScreens)
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.screenOrigin.x == 1920)
            #expect(layout.screenOrigin.y == 25)
        }

        @Test(".vacant selector picks screen with least window coverage")
        func vacantSelector() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .vacant))
                $0.screenProvider = StubScreenProvider(
                    screens: twoScreens,
                    occupancyHandler: { $0.frame == largeScreen.frame ? 0.7 : 0.1 }
                )
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.windowFrame == smallScreen.frame)
        }

        @Test(".vacant prefers first when all screens equally occupied")
        func vacantEqualOccupancy() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .vacant))
                $0.screenProvider = StubScreenProvider(screens: twoScreens)
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.windowFrame == largeScreen.frame)
        }

        @Test(".vacant with single screen returns that screen")
        func vacantSingleScreen() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .vacant))
                $0.screenProvider = StubScreenProvider(
                    screens: [smallScreen],
                    occupancyHandler: { _ in 0.8 }
                )
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()
            #expect(layout.windowFrame == smallScreen.frame)
        }

        @Test(".vacant measures each of N screens once, against one window snapshot (regression: #279, #376)")
        func vacantOccupancyCallCount() {
            let provider = CountingScreenProvider()
            provider.screens = twoScreens
            provider.occupancyHandler = { $0.frame == largeScreen.frame ? 0.7 : 0.1 }

            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .vacant))
                $0.screenProvider = provider
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()

            // Occupancy is measured exactly N times (once per screen), not 2(N-1)
            // times as with Array.min(by:) calling the comparator twice per
            // comparison (#279), and all N against a single WindowServer call (#376).
            #expect(provider.occupancyCallCount == twoScreens.count)
            #expect(provider.snapshotCallCount == 1)
            #expect(provider.backgroundSnapshotCallCount == 0)
            #expect(provider.measuredSnapshots == Array(repeating: countedSnapshot, count: twoScreens.count))
            #expect(layout.windowFrame == smallScreen.frame)
        }

        @Test(".vacant with a single screen takes no window snapshot (#376)")
        func vacantSingleScreenSkipsSnapshot() {
            let provider = CountingScreenProvider()
            provider.screens = [smallScreen]

            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screen: .vacant))
                $0.screenProvider = provider
            } operation: {
                ScreenInteractorImpl()
            }
            let layout = interactor.resolveLayout()

            #expect(provider.totalSnapshotCount == 0)
            #expect(provider.occupancyCallCount == 0)
            #expect(layout.windowFrame == smallScreen.frame)
        }

        @Test("resolveLayout takes no window snapshot for occlusion pause, which it does not judge (#376)")
        func resolveLayoutIgnoresOcclusion() {
            let provider = CountingScreenProvider()
            provider.screens = twoScreens

            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .main, occlusionPause: OcclusionPauseStyle(enabled: true, threshold: 0.9))
                )
                $0.screenProvider = provider
            } operation: {
                ScreenInteractorImpl()
            }
            _ = interactor.resolveLayout()

            #expect(provider.totalSnapshotCount == 0)
        }

        @Test("screenDebounce reflects config value")
        func screenDebounceFromConfig() {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(style: AppStyle(screenDebounce: 10))
                $0.screenProvider = StubScreenProvider()
            } operation: {
                ScreenInteractorImpl()
            }
            #expect(interactor.screenDebounce == 10)
        }
    }

    @Suite("screenChanges", .timeLimit(.minutes(1)))
    struct ScreenChangesTests {
        @Test("emits when screen parameters change notification fires")
        func emitsOnNotification() async {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase()
                $0.screenProvider = StubScreenProvider()
            } operation: {
                ScreenInteractorImpl()
            }

            let counter = Collector<Void>()
            let cancellable = interactor.screenChanges.sink { counter.append(()) }

            NotificationCenter.default.post(
                name: NSApplication.didChangeScreenParametersNotification, object: nil)

            await counter.waitForCount(1)

            #expect(counter.count >= 1)
            cancellable.cancel()
        }

        @Test(
            "emits when the window is moved or resized by the system (regression: #265)",
            arguments: [NSWindow.didMoveNotification, NSWindow.didResizeNotification]
        )
        func emitsOnWindowNotification(name: Notification.Name) async {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase()
                $0.screenProvider = StubScreenProvider()
            } operation: {
                ScreenInteractorImpl()
            }

            let counter = Collector<Void>()
            let cancellable = interactor.screenChanges.sink { counter.append(()) }

            NotificationCenter.default.post(name: name, object: nil)

            await counter.waitForCount(1)

            #expect(counter.count >= 1)
            cancellable.cancel()
        }
    }

    @Suite("occlusionPauseEnabled")
    struct OcclusionPauseEnabledTests {
        @Test("reflects config value", arguments: [true, false])
        func reflectsConfig(enabled: Bool) {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(occlusionPause: OcclusionPauseStyle(enabled: enabled))
                )
                $0.screenProvider = StubScreenProvider()
            } operation: {
                ScreenInteractorImpl()
            }
            #expect(interactor.occlusionPauseEnabled == enabled)
        }
    }

    @Suite("resolveState")
    struct ResolveStateTests {
        @MainActor
        @Test("disabled occlusion pause never occludes, regardless of coverage")
        func disabledNeverOccludes() async {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .primary, occlusionPause: OcclusionPauseStyle(enabled: false, threshold: 0.5))
                )
                $0.screenProvider = StubScreenProvider(screens: [largeScreen], coverageHandler: { _ in 1.0 })
            } operation: {
                ScreenInteractorImpl()
            }
            let state = await interactor.resolveState(previousScreen: nil, wasPaused: false)
            #expect(state.isOccluded == false)
        }

        @MainActor
        @Test("enabled, not paused, coverage at or above threshold occludes")
        func enabledNotPausedAboveThreshold() async {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .primary, occlusionPause: OcclusionPauseStyle(enabled: true, threshold: 0.9))
                )
                $0.screenProvider = StubScreenProvider(screens: [largeScreen], coverageHandler: { _ in 0.9 })
            } operation: {
                ScreenInteractorImpl()
            }
            let state = await interactor.resolveState(previousScreen: nil, wasPaused: false)
            #expect(state.isOccluded == true)
        }

        @MainActor
        @Test("enabled, not paused, coverage below threshold does not occlude")
        func enabledNotPausedBelowThreshold() async {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .primary, occlusionPause: OcclusionPauseStyle(enabled: true, threshold: 0.9))
                )
                $0.screenProvider = StubScreenProvider(screens: [largeScreen], coverageHandler: { _ in 0.89 })
            } operation: {
                ScreenInteractorImpl()
            }
            let state = await interactor.resolveState(previousScreen: nil, wasPaused: false)
            #expect(state.isOccluded == false)
        }

        @MainActor
        @Test("while paused, coverage within the hysteresis band keeps occluding")
        func pausedWithinHysteresisStaysOccluded() async {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .primary, occlusionPause: OcclusionPauseStyle(enabled: true, threshold: 0.9))
                )
                $0.screenProvider = StubScreenProvider(screens: [largeScreen], coverageHandler: { _ in 0.85 })
            } operation: {
                ScreenInteractorImpl()
            }
            let state = await interactor.resolveState(previousScreen: largeScreen, wasPaused: true)
            #expect(state.isOccluded == true)
        }

        @MainActor
        @Test("while paused, coverage below the hysteresis band resumes")
        func pausedBelowHysteresisResumes() async {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .primary, occlusionPause: OcclusionPauseStyle(enabled: true, threshold: 0.9))
                )
                $0.screenProvider = StubScreenProvider(screens: [largeScreen], coverageHandler: { _ in 0.84 })
            } operation: {
                ScreenInteractorImpl()
            }
            let state = await interactor.resolveState(previousScreen: largeScreen, wasPaused: true)
            #expect(state.isOccluded == false)
        }

        @MainActor
        @Test("resolveState's layout matches resolveLayout()")
        func layoutMatchesResolveLayout() async {
            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .index(1), occlusionPause: OcclusionPauseStyle(enabled: true, threshold: 0.9))
                )
                $0.screenProvider = StubScreenProvider(screens: twoScreens, coverageHandler: { _ in 0.5 })
            } operation: {
                ScreenInteractorImpl()
            }
            let state = await interactor.resolveState(previousScreen: nil, wasPaused: false)
            let layout = interactor.resolveLayout()
            #expect(state.layout == layout)
        }

        @MainActor
        @Test(
            ".vacant + enabled measures occupancy once per screen and coverage exactly once, against one background snapshot (#355, #376)"
        )
        func vacantEnabledCallCounts() async {
            let provider = CountingScreenProvider()
            provider.screens = twoScreens
            provider.occupancyHandler = { $0.frame == largeScreen.frame ? 0.7 : 0.1 }
            provider.coverageHandler = { _ in 0.95 }

            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .vacant, occlusionPause: OcclusionPauseStyle(enabled: true, threshold: 0.9))
                )
                $0.screenProvider = provider
            } operation: {
                ScreenInteractorImpl()
            }
            let state = await interactor.resolveState(previousScreen: nil, wasPaused: false)

            // A single screen resolution: occupancy is measured once per screen
            // (vacant selection, mirroring the #279 regression test), and
            // coverage exactly once, for the resolved screen only — all of them
            // against one WindowServer call, taken off the main thread (#376).
            #expect(provider.occupancyCallCount == twoScreens.count)
            #expect(provider.coverageCallCount == 1)
            #expect(provider.backgroundSnapshotCallCount == 1)
            #expect(provider.snapshotCallCount == 0)
            #expect(provider.measuredSnapshots == Array(repeating: countedSnapshot, count: twoScreens.count + 1))
            #expect(state.screen == smallScreen)
            #expect(state.isOccluded == true)
        }

        @MainActor
        @Test(
            "takes no window snapshot when neither selection nor occlusion needs one (#376)",
            arguments: [
                (ScreenSelector.vacant, [smallScreen]),
                (.main, twoScreens),
                (.largest, twoScreens),
            ]
        )
        func skipsSnapshotWhenUnneeded(selector: ScreenSelector, screens: [ScreenInfo]) async {
            let provider = CountingScreenProvider()
            provider.screens = screens
            provider.mainScreen = screens.last

            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: selector, occlusionPause: OcclusionPauseStyle(enabled: false, threshold: 0.9))
                )
                $0.screenProvider = provider
            } operation: {
                ScreenInteractorImpl()
            }
            let state = await interactor.resolveState(previousScreen: nil, wasPaused: false)

            #expect(provider.totalSnapshotCount == 0)
            #expect(state.isOccluded == false)
            #expect(state.layout == interactor.resolveLayout())
        }

        @MainActor
        @Test("occlusion pause on a single screen takes exactly one background snapshot for its coverage (#376)")
        func occlusionOnSingleScreenTakesOneSnapshot() async {
            let provider = CountingScreenProvider()
            provider.screens = [largeScreen]
            provider.coverageHandler = { _ in 0.95 }

            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .vacant, occlusionPause: OcclusionPauseStyle(enabled: true, threshold: 0.9))
                )
                $0.screenProvider = provider
            } operation: {
                ScreenInteractorImpl()
            }
            let state = await interactor.resolveState(previousScreen: nil, wasPaused: false)

            #expect(provider.backgroundSnapshotCallCount == 1)
            #expect(provider.snapshotCallCount == 0)
            #expect(provider.occupancyCallCount == 0)
            #expect(provider.measuredSnapshots == [countedSnapshot])
            #expect(state.screen == largeScreen)
            #expect(state.isOccluded == true)
        }

        @MainActor
        @Test("occlusion pause with no screen takes no window snapshot and does not occlude (#376)")
        func occlusionWithoutScreensSkipsSnapshot() async {
            let provider = CountingScreenProvider()
            provider.coverageHandler = { _ in 1 }

            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .main, occlusionPause: OcclusionPauseStyle(enabled: true, threshold: 0.9))
                )
                $0.screenProvider = provider
            } operation: {
                ScreenInteractorImpl()
            }
            let state = await interactor.resolveState(previousScreen: nil, wasPaused: false)

            #expect(provider.totalSnapshotCount == 0)
            #expect(state.screen == nil)
            #expect(state.isOccluded == false)
            #expect(state.layout == ScreenLayout())
        }

        @MainActor
        @Test(".vacant + disabled never calls windowCoverage")
        func vacantDisabledSkipsCoverage() async {
            let provider = CountingScreenProvider()
            provider.screens = twoScreens
            provider.occupancyHandler = { $0.frame == largeScreen.frame ? 0.7 : 0.1 }

            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .vacant, occlusionPause: OcclusionPauseStyle(enabled: false, threshold: 0.9))
                )
                $0.screenProvider = provider
            } operation: {
                ScreenInteractorImpl()
            }
            let state = await interactor.resolveState(previousScreen: nil, wasPaused: false)

            #expect(provider.coverageCallCount == 0)
            #expect(provider.backgroundSnapshotCallCount == 1)
            #expect(provider.snapshotCallCount == 0)
            #expect(state.screen == smallScreen)
            #expect(state.isOccluded == false)
        }

        @MainActor
        @Test(
            ".vacant re-selecting a different screen does not inherit the previous screen's resume hysteresis (regression: #355)"
        )
        func vacantScreenSwitchDoesNotLeakHysteresis() async {
            let provider = CountingScreenProvider()
            provider.screens = twoScreens
            // Tick 1: smallScreen is least occupied, so .vacant selects it.
            provider.occupancyHandler = { $0.frame == largeScreen.frame ? 0.9 : 0.1 }
            provider.coverageHandler = { _ in 0.95 }

            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .vacant, occlusionPause: OcclusionPauseStyle(enabled: true, threshold: 0.9))
                )
                $0.screenProvider = provider
            } operation: {
                ScreenInteractorImpl()
            }

            let first = await interactor.resolveState(previousScreen: nil, wasPaused: false)
            #expect(first.isOccluded == true)
            #expect(first.screen == smallScreen)

            // Tick 2: occupancy flips, so .vacant now selects largeScreen instead —
            // a screen resolveState never measured coverage on before. Its coverage
            // (0.87) is below the plain threshold (0.9) but within the *resume* side
            // hysteresis band (threshold - 0.05 = 0.85) that only means something for
            // the screen that earned it (smallScreen). Passing the previous screen
            // must stop that hysteresis from leaking onto largeScreen.
            provider.occupancyHandler = { $0.frame == largeScreen.frame ? 0.1 : 0.9 }
            provider.coverageHandler = { _ in 0.87 }

            let second = await interactor.resolveState(previousScreen: first.screen, wasPaused: first.isOccluded)
            #expect(second.screen == largeScreen)
            #expect(second.isOccluded == false)
        }

        @MainActor
        @Test(".vacant re-selecting the SAME screen still applies the resume hysteresis (regression: #355)")
        func vacantSameScreenStillAppliesHysteresis() async {
            let provider = CountingScreenProvider()
            provider.screens = twoScreens
            // .vacant selects smallScreen on both ticks — occupancy never flips.
            provider.occupancyHandler = { $0.frame == largeScreen.frame ? 0.9 : 0.1 }
            provider.coverageHandler = { _ in 0.95 }

            let interactor = withDependencies {
                $0.configUseCase = StubConfigUseCase(
                    style: AppStyle(screen: .vacant, occlusionPause: OcclusionPauseStyle(enabled: true, threshold: 0.9))
                )
                $0.screenProvider = provider
            } operation: {
                ScreenInteractorImpl()
            }

            let first = await interactor.resolveState(previousScreen: nil, wasPaused: false)
            #expect(first.isOccluded == true)
            #expect(first.screen == smallScreen)

            // Same screen resolved again; coverage (0.87) sits within the resume
            // hysteresis band (>= 0.85), so it must still be reported as occluded.
            provider.coverageHandler = { _ in 0.87 }
            let second = await interactor.resolveState(previousScreen: first.screen, wasPaused: first.isOccluded)
            #expect(second.screen == smallScreen)
            #expect(second.isOccluded == true)
        }
    }
}
