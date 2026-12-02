@preconcurrency import AVFoundation
@preconcurrency import Combine
import Dependencies
import Domain
import Foundation
import TestSupport
import Testing

@testable import Presenters

// MARK: - Stubs

private struct StubWallpaperInteractor: WallpaperInteractor {
    var items: [ResolvedWallpaperItem] = []
    var mode: WallpaperPlaybackMode = .cycle
    var source: WallpaperStyle? = nil
    var rippleConfig: RippleStyle = .init()
    var sleepChangesSubject: PassthroughSubject<SleepWakeEvent, Never>? = nil

    var playbackMode: WallpaperPlaybackMode { mode }
    var wallpaperSource: WallpaperStyle? { source }

    func resolvedWallpapers() -> AsyncStream<ResolvedWallpaperItem> {
        let emitted = items
        return AsyncStream { continuation in
            for item in emitted { continuation.yield(item) }
            continuation.finish()
        }
    }

    var systemSleepChanges: AnyPublisher<SleepWakeEvent, Never> {
        sleepChangesSubject?.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()
    }
}

private final class FakeRandomSource: RandomSource, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int]

    init(_ values: [Int]) { self.values = values }

    func next(below count: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard !values.isEmpty else { return 0 }
        let v = values.removeFirst()
        return ((v % count) + count) % count
    }
}

/// A stub interactor that lets the test drive item arrival over time. Used to
/// simulate late-arriving items in the resolved-wallpaper stream.
private final class LiveStubWallpaperInteractor: WallpaperInteractor, @unchecked Sendable {
    let mode: WallpaperPlaybackMode
    let rippleConfig: RippleStyle = .init()
    private let lock = NSLock()
    private var continuation: AsyncStream<ResolvedWallpaperItem>.Continuation?

    init(mode: WallpaperPlaybackMode = .cycle) {
        self.mode = mode
    }

    var playbackMode: WallpaperPlaybackMode { mode }
    var wallpaperSource: WallpaperStyle? { nil }

    func resolvedWallpapers() -> AsyncStream<ResolvedWallpaperItem> {
        AsyncStream { continuation in
            lock.lock()
            self.continuation?.finish()
            self.continuation = continuation
            lock.unlock()
        }
    }

    var systemSleepChanges: AnyPublisher<SleepWakeEvent, Never> {
        Empty().eraseToAnyPublisher()
    }

    func emit(_ item: ResolvedWallpaperItem) {
        lock.lock()
        let cont = continuation
        lock.unlock()
        cont?.yield(item)
    }

    func finish() {
        lock.lock()
        let cont = continuation
        lock.unlock()
        cont?.finish()
    }
}

/// A stub whose wallpaper source and resolved items can be swapped between a
/// config hot-reload ping, so a test can drive the `applyStyle()` reload seam.
/// `resolvedWallpapers()` yields the current items synchronously and counts its
/// calls, letting a test assert whether a ping actually re-resolved.
private final class MutableWallpaperInteractor: WallpaperInteractor, @unchecked Sendable {
    private let lock = NSLock()
    private var _source: WallpaperStyle?
    private var _items: [ResolvedWallpaperItem]
    private var _mode: WallpaperPlaybackMode
    private var _completes = true
    @Published private(set) var resolveCount = 0

    init(source: WallpaperStyle?, items: [ResolvedWallpaperItem], mode: WallpaperPlaybackMode = .cycle) {
        _source = source
        _items = items
        _mode = mode
    }

    /// `completes: false` yields the items but never finishes the stream,
    /// simulating a slow resolution (remote download, yt-dlp) that stays
    /// in flight for the rest of the test.
    func set(
        source: WallpaperStyle?, items: [ResolvedWallpaperItem],
        mode: WallpaperPlaybackMode = .cycle, completes: Bool = true
    ) {
        lock.lock()
        _source = source
        _items = items
        _mode = mode
        _completes = completes
        lock.unlock()
    }

    var playbackMode: WallpaperPlaybackMode {
        lock.lock()
        defer { lock.unlock() }
        return _mode
    }

    var wallpaperSource: WallpaperStyle? {
        lock.lock()
        defer { lock.unlock() }
        return _source
    }

    var rippleConfig: RippleStyle { .init() }
    var systemSleepChanges: AnyPublisher<SleepWakeEvent, Never> { Empty().eraseToAnyPublisher() }

    func resolvedWallpapers() -> AsyncStream<ResolvedWallpaperItem> {
        lock.lock()
        resolveCount += 1
        let emitted = _items
        let completes = _completes
        lock.unlock()
        return AsyncStream { continuation in
            for item in emitted { continuation.yield(item) }
            if completes { continuation.finish() }
        }
    }
}

// MARK: - Tests

@Suite("WallpaperPresenter")
struct WallpaperPresenterTests {

    @Suite("start", .timeLimit(.minutes(1)))
    struct Resolve {
        @MainActor
        @Test("plays the first emitted item")
        func playsFirstItem() async {
            let url = URL(fileURLWithPath: "/tmp/bg.mp4")
            let item = ResolvedWallpaperItem(url: url, start: 5.0, end: 30.0, scale: 1.25)

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [item])
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == url }

                #expect(presenter.wallpaperURL == url)
                #expect(presenter.startTime == 5.0)
                #expect(presenter.endTime == 30.0)
                #expect(presenter.wallpaperScale == 1.25)
                #expect(presenter.isLoading == false)
            }
        }

        @MainActor
        @Test("remains idle when the stream emits no items")
        func emptyStream() async {
            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor()
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$isLoading) { !$0 }

                #expect(presenter.wallpaperURL == nil)
                #expect(presenter.startTime == nil)
                #expect(presenter.endTime == nil)
                #expect(presenter.wallpaperScale == 1.0)
                #expect(presenter.isLoading == false)
                #expect(presenter.player == nil)
            }
        }

        @MainActor
        @Test("stop clears player state")
        func stopClearsPlayer() async {
            let url = URL(fileURLWithPath: "/tmp/bg.mp4")
            let item = ResolvedWallpaperItem(url: url, start: 5.0, end: 30.0)

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [item])
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == url }
                #expect(presenter.wallpaperURL == url)

                presenter.stop()
                #expect(presenter.player == nil)
            }
        }

        @MainActor
        @Test("start with only start time, no end time")
        func startTimeOnly() async {
            let url = URL(fileURLWithPath: "/tmp/bg.mp4")
            let item = ResolvedWallpaperItem(url: url, start: 10.0)

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [item])
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == url }

                #expect(presenter.wallpaperURL == url)
                #expect(presenter.startTime == 10.0)
                #expect(presenter.endTime == nil)
            }
        }
    }

    @Suite("onPlayerAvailable", .timeLimit(.minutes(1)))
    struct OnPlayerAvailable {
        @MainActor
        @Test("fires once when player becomes available")
        func firesOnceOnPlayerReady() async {
            let url = URL(fileURLWithPath: "/tmp/bg.mp4")
            let item = ResolvedWallpaperItem(url: url)

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [item])
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()

                final class Counter: @unchecked Sendable {
                    @Published var count = 0
                    var player: AVPlayer?
                }
                let counter = Counter()

                presenter.onPlayerAvailable { player in
                    counter.count += 1
                    counter.player = player
                }

                presenter.start()
                await settle(counter.$count) { $0 >= 1 }

                #expect(counter.count == 1)
                #expect(counter.player === presenter.player)
            }
        }

        @MainActor
        @Test("never fires when stream is empty")
        func doesNotFireWhenNoPlayer() async {
            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor()
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                final class Counter: @unchecked Sendable { var count = 0 }
                let counter = Counter()

                presenter.onPlayerAvailable { _ in counter.count += 1 }
                presenter.start()
                await settle(presenter.$isLoading) { !$0 }

                #expect(counter.count == 0)
                #expect(presenter.player == nil)
            }
        }

        @MainActor
        @Test("does not fire again when items advance (stable player instance)")
        func staysAttachedAcrossAdvances() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [a, b], mode: .cycle)
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()

                final class Recorder: @unchecked Sendable {
                    @Published var players: [AVPlayer] = []
                }
                let recorder = Recorder()

                presenter.onPlayerAvailable { player in
                    recorder.players.append(player)
                }

                presenter.start()
                await settle(presenter.$items) { $0.count == 2 }

                await settle(recorder.$players) { $0.count >= 1 }
                #expect(recorder.players.count == 1)
                let firstPlayer = recorder.players.first

                presenter.controller.handleItemEnd()
                await settle(presenter.$wallpaperURL) { $0 == b.url }

                #expect(recorder.players.count == 1)
                #expect(presenter.player === firstPlayer)
            }
        }

        @MainActor
        @Test("stop clears onPlayerAvailable subscription")
        func stopClearsSubscription() async {
            let url = URL(fileURLWithPath: "/tmp/bg.mp4")
            let item = ResolvedWallpaperItem(url: url)

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [item])
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.onPlayerAvailable { _ in }
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == url }
                presenter.stop()
                // Exercises cancellables.removeAll() branch — no crash expected.
            }
        }
    }

    @Suite("onWallpaperScaleChange", .timeLimit(.minutes(1)))
    struct OnWallpaperScaleChange {
        @MainActor
        @Test("fires current and subsequent item scales")
        func firesScaleChanges() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"), scale: 1.2)
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"), scale: 1.6)

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [a, b], mode: .cycle)
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()

                final class Recorder: @unchecked Sendable {
                    @Published var scales: [Double] = []
                }
                let recorder = Recorder()

                presenter.onWallpaperScaleChange { scale in
                    recorder.scales.append(scale)
                }
                presenter.start()

                await settle(recorder.$scales) { $0.contains(1.2) }
                #expect(presenter.wallpaperScale == 1.2)

                presenter.controller.handleItemEnd()
                await settle(recorder.$scales) { $0.contains(1.6) }
                #expect(presenter.wallpaperScale == 1.6)
            }
        }
    }

    @Suite("multi-item advancement", .timeLimit(.minutes(1)))
    struct MultiItem {
        @MainActor
        @Test("cycle mode advances items in configured order on item completion")
        func cycleAdvancesInOrder() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"), scale: 1.0)
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"), scale: 1.3)
            let c = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/c.mp4"), scale: 1.6)

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [a, b, c], mode: .cycle)
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$items) { $0.count == 3 }
                #expect(presenter.wallpaperURL == a.url)
                #expect(presenter.wallpaperScale == 1.0)

                presenter.controller.handleItemEnd()
                await settle(presenter.$wallpaperURL) { $0 == b.url }
                #expect(presenter.wallpaperScale == 1.3)

                presenter.controller.handleItemEnd()
                await settle(presenter.$wallpaperURL) { $0 == c.url }
                #expect(presenter.wallpaperScale == 1.6)

                presenter.controller.handleItemEnd()
                await settle(presenter.$wallpaperURL) { $0 == a.url }
                #expect(presenter.wallpaperURL == a.url)  // wraps around
                #expect(presenter.wallpaperScale == 1.0)
            }
        }

        @MainActor
        @Test("shuffle mode picks next item via RandomSource, excluding current")
        func shuffleUsesRandomSource() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
            let c = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/c.mp4"))

            // After index 0 (a), candidates = [1, 2]. RandomSource picks index 1 → c.
            // After index 2 (c), candidates = [0, 1]. RandomSource picks index 0 → a.
            let fake = FakeRandomSource([1, 0])

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [a, b, c], mode: .shuffle)
                $0.continuousClock = ImmediateClock()
                $0.randomSource = fake
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$items) { $0.count == 3 }
                #expect(presenter.wallpaperURL == a.url)

                presenter.controller.handleItemEnd()
                await settle(presenter.$wallpaperURL) { $0 == c.url }

                presenter.controller.handleItemEnd()
                await settle(presenter.$wallpaperURL) { $0 == a.url }
                #expect(presenter.wallpaperURL == a.url)
            }
        }

        @MainActor
        @Test("controller.handleItemEnd on single item loops via controller, not advance")
        func singleItemLoopsRatherThanAdvance() async throws {
            let item = ResolvedWallpaperItem(
                url: URL(fileURLWithPath: "/tmp/solo.mp4"),
                start: 1.0,
                end: 3.0
            )

            try await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [item])
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == item.url }
                let urlBefore = presenter.wallpaperURL

                // On a single-item stream, `handleItemEnd()` takes the loop branch
                // (`WallpaperPlaybackController.loopCurrent()`), which re-seeks and
                // re-plays the SAME player instead of advancing — no
                // presenter-level `@Published` state changes on that branch, so the
                // player's `rate` KVO (re-fired by `loopCurrent()`'s `play()`) is
                // the only observable proof the branch ran.
                let player = try #require(presenter.player)
                let rates = Collector<Float>()
                let cancellable = player.publisher(for: \.rate).sink { rates.append($0) }
                let baseline = rates.count

                presenter.controller.handleItemEnd()
                await rates.settle { $0.count > baseline }
                withExtendedLifetime(cancellable) {}

                #expect(presenter.wallpaperURL == urlBefore)
            }
        }

        @MainActor
        @Test("controller.handleItemEnd on multiple items advances to next item")
        func multiItemCompletionAdvances() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [a, b], mode: .cycle)
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$items) { $0.count == 2 }
                #expect(presenter.wallpaperURL == a.url)

                presenter.controller.handleItemEnd()

                await settle(presenter.$wallpaperURL) { $0 == b.url }
                #expect(presenter.wallpaperURL == b.url)
            }
        }

        @MainActor
        @Test("controller.handleBoundary on multiple items advances")
        func multiItemLoopBoundaryAdvances() async {
            let a = ResolvedWallpaperItem(
                url: URL(fileURLWithPath: "/tmp/a.mp4"), start: 1.0, end: 5.0)
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
            let seekEnd = CMTime(seconds: 5, preferredTimescale: 600)

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [a, b], mode: .cycle)
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$items) { $0.count == 2 }
                #expect(presenter.wallpaperURL == a.url)

                presenter.controller.handleBoundary(at: seekEnd)

                await settle(presenter.$wallpaperURL) { $0 == b.url }
                #expect(presenter.wallpaperURL == b.url)
            }
        }

        @MainActor
        @Test("repeated handleBoundary firings advance only once (no double-advance race)")
        func repeatedLoopBoundaryAdvancesOnce() async {
            let a = ResolvedWallpaperItem(
                url: URL(fileURLWithPath: "/tmp/a.mp4"), start: 1.0, end: 5.0)
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
            let c = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/c.mp4"))
            let seekEnd = CMTime(seconds: 5, preferredTimescale: 600)

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [a, b, c], mode: .cycle)
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$items) { $0.count == 3 }
                #expect(presenter.wallpaperURL == a.url)

                // Simulate periodic time observer firing several times before the
                // first advance Task gets to run on the actor.
                presenter.controller.handleBoundary(at: seekEnd)
                presenter.controller.handleBoundary(at: seekEnd)
                presenter.controller.handleBoundary(at: seekEnd)

                await settle(presenter.$wallpaperURL) { $0 == b.url }
                // Should land on b (one advance from a), not skip to c.
                #expect(presenter.wallpaperURL == b.url)
            }
        }
    }

    @Suite("late-arriving items", .timeLimit(.minutes(1)))
    struct LateArrival {
        @MainActor
        @Test("items emitted after playback starts are picked up on next advance")
        func lateArrivalAdvancesToNewItem() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
            let interactor = LiveStubWallpaperInteractor(mode: .cycle)

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()

                interactor.emit(a)
                await settle(presenter.$wallpaperURL) { $0 == a.url }
                #expect(presenter.wallpaperURL == a.url)

                // Late arrival — second item shows up after playback has begun.
                interactor.emit(b)
                interactor.finish()
                await settle(presenter.$items) { $0.count == 2 }

                presenter.controller.handleItemEnd()
                await settle(presenter.$wallpaperURL) { $0 == b.url }
                #expect(presenter.wallpaperURL == b.url)
            }
        }

        @MainActor
        @Test("single-item stream remains in loop mode until a second item arrives")
        func lateArrivalUnlocksAdvancement() async throws {
            let a = ResolvedWallpaperItem(
                url: URL(fileURLWithPath: "/tmp/a.mp4"), end: 5.0)
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
            let interactor = LiveStubWallpaperInteractor(mode: .cycle)

            try await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()

                interactor.emit(a)
                await settle(presenter.$wallpaperURL) { $0 == a.url }

                // Boundary fires while only one item is loaded — should loop, not
                // advance. Same reasoning as `singleItemLoopsRatherThanAdvance`
                // above: the loop branch only surfaces via the player's `rate`
                // KVO firing again, so spy on that instead of guessing a delay.
                let player = try #require(presenter.player)
                let rates = Collector<Float>()
                let cancellable = player.publisher(for: \.rate).sink { rates.append($0) }
                let baseline = rates.count

                presenter.controller.handleBoundary(
                    at: CMTime(seconds: 5, preferredTimescale: 600))
                await rates.settle { $0.count > baseline }
                withExtendedLifetime(cancellable) {}
                #expect(presenter.wallpaperURL == a.url)

                interactor.emit(b)
                interactor.finish()
                await settle(presenter.$items) { $0.count == 2 }

                // Now that two items exist, boundary should advance.
                presenter.controller.handleBoundary(
                    at: CMTime(seconds: 5, preferredTimescale: 600))
                await settle(presenter.$wallpaperURL) { $0 == b.url }
                #expect(presenter.wallpaperURL == b.url)
            }
        }
    }

    @Suite("shuffle determinism", .timeLimit(.minutes(1)))
    struct ShuffleDeterminism {
        @MainActor
        @Test("shuffle visits every item over many advances given a covering sequence")
        func visitsAllItems() async {
            let items = (0..<5).map {
                ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/\($0).mp4"))
            }
            // Advance 20 times; pick deterministic indices that cycle through candidates.
            let fake = FakeRandomSource(Array(repeating: [0, 1, 2, 3], count: 5).flatMap { $0 })

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: items, mode: .shuffle)
                $0.continuousClock = ImmediateClock()
                $0.randomSource = fake
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$items) { $0.count == items.count }

                var visited = Set<URL>([presenter.wallpaperURL].compactMap { $0 })
                for _ in 0..<20 {
                    let prev = presenter.wallpaperURL
                    presenter.controller.handleItemEnd()
                    await settle(presenter.$wallpaperURL) { $0 != prev }
                    if let url = presenter.wallpaperURL { visited.insert(url) }
                }

                #expect(visited.count == items.count)
            }
        }
    }

    @Suite("double-fire guard", .timeLimit(.minutes(1)))
    struct DoubleFireGuard {
        @MainActor
        @Test("handleBoundary then handleItemEnd advances only once")
        func boundaryThenItemEndAdvancesOnce() async {
            let a = ResolvedWallpaperItem(
                url: URL(fileURLWithPath: "/tmp/a.mp4"), end: 5.0)
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
            let c = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/c.mp4"))

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(
                    items: [a, b, c], mode: .cycle)
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$items) { $0.count == 3 }
                #expect(presenter.wallpaperURL == a.url)

                presenter.controller.handleBoundary(
                    at: CMTime(seconds: 5, preferredTimescale: 600))
                presenter.controller.handleItemEnd()

                await settle(presenter.$wallpaperURL) { $0 == b.url }
                #expect(presenter.wallpaperURL == b.url)
            }
        }
    }

    @Suite("loading indicator debounce", .timeLimit(.minutes(1)))
    struct LoadingIndicatorDebounce {
        @MainActor
        @Test("indicator stays hidden when load resolves before the debounce threshold")
        func fastLoadKeepsIndicatorHidden() async {
            let item = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/fast.mp4"))
            let interactor = LiveStubWallpaperInteractor(mode: .cycle)
            let clock = RecordingClock(TestClock())
            let delay = WallpaperPresenter.loadingIndicatorDelay

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.continuousClock = clock
            } operation: {
                let presenter = WallpaperPresenter()
                defer { presenter.stop() }
                presenter.start()
                #expect(presenter.isLoading)
                #expect(!presenter.showLoadingIndicator)
                // The debounce timer is armed: its sleep is on record.
                #expect(await clock.waitForSleeps(of: delay, count: 1))

                // Resolve before the 300ms threshold elapses.
                interactor.emit(item)
                interactor.finish()
                await settle(presenter.$isLoading) { !$0 }
                #expect(!presenter.showLoadingIndicator)

                // The debounce task was cancelled when isLoading went false: its
                // sleep ends cancelled instead of running out later and flipping
                // the indicator (#386).
                #expect(await clock.waitForNoPendingSleeps(of: delay))
                #expect(clock.cancelledCount(of: delay) == 1)
                #expect(!presenter.showLoadingIndicator)
            }
        }

        @MainActor
        @Test("indicator becomes visible after the debounce threshold while still loading")
        func slowLoadRevealsIndicator() async {
            let interactor = LiveStubWallpaperInteractor(mode: .cycle)
            let clock = RecordingClock(TestClock())
            let delay = WallpaperPresenter.loadingIndicatorDelay

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.continuousClock = clock
            } operation: {
                let presenter = WallpaperPresenter()
                defer { presenter.stop() }
                presenter.start()
                #expect(presenter.isLoading)
                #expect(!presenter.showLoadingIndicator)

                // Advance only once the indicator task's sleep is on record: a
                // sleep that registers after the advance counts from the new
                // `now`, and no later advance wakes it (#386).
                #expect(await clock.waitForSleeps(of: delay, count: 1))
                await clock.base.advance(by: clock.elapsing(delay))
                await settle(presenter.$showLoadingIndicator) { $0 }
                #expect(presenter.showLoadingIndicator)
                #expect(presenter.isLoading)

                // When the load finally resolves, the indicator should hide again.
                interactor.emit(ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/slow.mp4")))
                interactor.finish()
                await settle(presenter.$showLoadingIndicator) { !$0 }
                #expect(!presenter.showLoadingIndicator)
                #expect(!presenter.isLoading)
            }
        }

        @MainActor
        @Test("stop cancels the debounce task before the threshold")
        func stopCancelsDebounceTask() async {
            let interactor = LiveStubWallpaperInteractor(mode: .cycle)
            let clock = RecordingClock(TestClock())
            let delay = WallpaperPresenter.loadingIndicatorDelay

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.continuousClock = clock
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                #expect(presenter.isLoading)
                #expect(await clock.waitForSleeps(of: delay, count: 1))

                presenter.stop()
                #expect(!presenter.isLoading)
                #expect(!presenter.showLoadingIndicator)

                // stop() cancelled the debounce task: its sleep ends cancelled
                // instead of running out later and flipping the indicator (#386).
                #expect(await clock.waitForNoPendingSleeps(of: delay))
                #expect(clock.cancelledCount(of: delay) == 1)
                #expect(!presenter.showLoadingIndicator)
            }
        }

        @MainActor
        @Test("empty stream resets the indicator without revealing it")
        func emptyStreamDoesNotReveal() async {
            // A stream the test ends, so the debounce timer is on record before
            // the empty resolve drops it.
            let interactor = LiveStubWallpaperInteractor(mode: .cycle)
            let clock = RecordingClock(TestClock())
            let delay = WallpaperPresenter.loadingIndicatorDelay

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.continuousClock = clock
            } operation: {
                let presenter = WallpaperPresenter()
                defer { presenter.stop() }
                presenter.start()
                #expect(await clock.waitForSleeps(of: delay, count: 1))

                interactor.finish()
                await settle(presenter.$isLoading) { !$0 }
                #expect(!presenter.showLoadingIndicator)

                // The empty resolve cancelled the debounce task: its sleep ends
                // cancelled instead of running out and revealing the indicator.
                #expect(await clock.waitForNoPendingSleeps(of: delay))
                #expect(clock.cancelledCount(of: delay) == 1)
                #expect(!presenter.showLoadingIndicator)
            }
        }
    }

    @Suite("sleep / wake observation", .timeLimit(.minutes(1)))
    struct SleepWake {
        @MainActor
        @Test(".willSleep pauses the player")
        func willSleepPauses() async throws {
            let url = URL(fileURLWithPath: "/tmp/bg.mp4")
            let item = ResolvedWallpaperItem(url: url)
            let subject = PassthroughSubject<SleepWakeEvent, Never>()

            try await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(
                    items: [item], sleepChangesSubject: subject)
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$player) { $0 != nil }

                // `.willSleep` pauses the player off the `@Published` chain
                // (`observeSleepWake()`'s sink calls `player.pause()` directly), so
                // there is no presenter state to `settle` on — record the KVO
                // `rate` publishes instead and wait for it to reach 0.
                let player = try #require(presenter.player)
                let rates = Collector<Float>()
                let cancellable = player.publisher(for: \.rate).sink { rates.append($0) }

                subject.send(.willSleep)

                await rates.settle { $0.last == 0 }
                withExtendedLifetime(cancellable) {}
                #expect(presenter.player?.rate == 0)
            }
        }

        @MainActor
        @Test(".didWake resumes the player")
        func didWakeResumes() async {
            let url = URL(fileURLWithPath: "/tmp/bg.mp4")
            let item = ResolvedWallpaperItem(url: url)
            let subject = PassthroughSubject<SleepWakeEvent, Never>()

            await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(
                    items: [item], sleepChangesSubject: subject)
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$player) { $0 != nil }

                subject.send(.willSleep)
                subject.send(.didWake)
                // Exercising the .didWake branch of observeSleepWake sink.
            }
        }
    }

    @Suite("occlusion pause", .timeLimit(.minutes(1)))
    struct OcclusionPause {
        @MainActor
        @Test("pauseForOcclusion pauses the player")
        func pauseForOcclusionPauses() async throws {
            let url = URL(fileURLWithPath: "/tmp/bg.mp4")
            let item = ResolvedWallpaperItem(url: url)

            try await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [item])
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$player) { $0 != nil }

                let player = try #require(presenter.player)
                let rates = Collector<Float>()
                let cancellable = player.publisher(for: \.rate).sink { rates.append($0) }

                presenter.pauseForOcclusion()

                await rates.settle { $0.last == 0 }
                withExtendedLifetime(cancellable) {}
                #expect(presenter.player?.rate == 0)
            }
        }

        @MainActor
        @Test("occlusion pause persists across willSleep then didWake")
        func occlusionPersistsAcrossSleepWake() async throws {
            let url = URL(fileURLWithPath: "/tmp/bg.mp4")
            let item = ResolvedWallpaperItem(url: url)
            let subject = PassthroughSubject<SleepWakeEvent, Never>()

            try await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(
                    items: [item], sleepChangesSubject: subject)
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$player) { $0 != nil }

                let player = try #require(presenter.player)
                let rates = Collector<Float>()
                let cancellable = player.publisher(for: \.rate).sink { rates.append($0) }

                presenter.pauseForOcclusion()
                await rates.settle { $0.last == 0 }

                // Sleep/wake must not override an occlusion hold still in
                // effect: `.didWake` only clears the `.sleep` suspension, and
                // `reconcilePlayback()` keeps the player paused as long as
                // `.occlusion` remains in the set.
                subject.send(.willSleep)
                subject.send(.didWake)
                await flushMainQueue()

                withExtendedLifetime(cancellable) {}
                #expect(presenter.player?.rate == 0)
            }
        }

        @MainActor
        @Test("resumeFromOcclusion resumes the player")
        func resumeFromOcclusionResumes() async throws {
            let url = URL(fileURLWithPath: "/tmp/bg.mp4")
            let item = ResolvedWallpaperItem(url: url)

            try await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [item])
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$player) { $0 != nil }

                let player = try #require(presenter.player)
                let rates = Collector<Float>()
                let cancellable = player.publisher(for: \.rate).sink { rates.append($0) }

                presenter.pauseForOcclusion()
                await rates.settle { $0.last == 0 }

                presenter.resumeFromOcclusion()
                await rates.settle { ($0.last ?? -1) > 0 }

                withExtendedLifetime(cancellable) {}
                #expect((presenter.player?.rate ?? 0) > 0)
            }
        }

        @MainActor
        @Test("resumeFromOcclusion during sleep keeps the player paused until didWake")
        func resumeDuringSleepStaysPausedUntilWake() async throws {
            let url = URL(fileURLWithPath: "/tmp/bg.mp4")
            let item = ResolvedWallpaperItem(url: url)
            let subject = PassthroughSubject<SleepWakeEvent, Never>()

            try await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(
                    items: [item], sleepChangesSubject: subject)
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$player) { $0 != nil }

                let player = try #require(presenter.player)
                let rates = Collector<Float>()
                let cancellable = player.publisher(for: \.rate).sink { rates.append($0) }

                presenter.pauseForOcclusion()
                await rates.settle { $0.last == 0 }

                subject.send(.willSleep)
                await flushMainQueue()

                // Clearing the occlusion hold while `.sleep` is still in the
                // set must not resume playback — `reconcilePlayback()` is
                // synchronous, so the player's rate is checkable immediately.
                presenter.resumeFromOcclusion()
                #expect(presenter.player?.rate == 0)

                subject.send(.didWake)
                await rates.settle { ($0.last ?? -1) > 0 }

                withExtendedLifetime(cancellable) {}
                #expect((presenter.player?.rate ?? 0) > 0)
            }
        }

        @MainActor
        @Test("applying a new item while occluded keeps the player paused")
        func newItemWhileOccludedStaysPaused() async throws {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))

            try await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [a, b], mode: .cycle)
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$items) { $0.count == 2 }

                let player = try #require(presenter.player)
                let rates = Collector<Float>()
                let cancellable = player.publisher(for: \.rate).sink { rates.append($0) }

                presenter.pauseForOcclusion()
                await rates.settle { $0.last == 0 }

                // Advance the playlist to a brand-new item while still
                // occluded — `activateCurrentItem()` must run
                // `reconcilePlayback()` after `controller.play(item:)`, or the
                // new item's unconditional `play()` would leak through.
                let baseline = rates.count
                presenter.controller.handleItemEnd()
                await settle(presenter.$wallpaperURL) { $0 == b.url }
                await rates.settle { $0.count > baseline }

                withExtendedLifetime(cancellable) {}
                #expect(rates.last == 0)
                #expect(presenter.player?.rate == 0)
            }
        }

        @MainActor
        @Test("single-item loop replay while occluded keeps the player paused")
        func singleItemLoopWhileOccludedStaysPaused() async throws {
            let item = ResolvedWallpaperItem(
                url: URL(fileURLWithPath: "/tmp/solo.mp4"),
                start: 1.0,
                end: 3.0
            )

            try await withDependencies {
                $0.wallpaperInteractor = StubWallpaperInteractor(items: [item])
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == item.url }

                let player = try #require(presenter.player)
                let rates = Collector<Float>()
                let cancellable = player.publisher(for: \.rate).sink { rates.append($0) }

                presenter.pauseForOcclusion()
                await rates.settle { $0.last == 0 }

                // On a single-item stream, `handleItemEnd()` takes the loop
                // branch (`WallpaperPlaybackController.loopCurrent()`), which
                // unconditionally `play()`s before `handleAdvanceRequest()`'s
                // follow-up `reconcilePlayback()` re-applies the occlusion
                // hold. Without that follow-up call, the unconditional
                // `play()` would leak through while still occluded (#355).
                let baseline = rates.count
                presenter.controller.handleItemEnd()
                await rates.settle { $0.count > baseline }

                withExtendedLifetime(cancellable) {}
                #expect(rates.last == 0)
                #expect(presenter.player?.rate == 0)
            }
        }
    }

    @Suite("hot reload", .timeLimit(.minutes(1)))
    struct HotReload {
        @MainActor
        @Test("config ping with a new source swaps the item, keeping the same player (no blackout)")
        func newSourceSwapsItemKeepingPlayer() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
            let interactor = MutableWallpaperInteractor(
                source: WallpaperStyle(location: "a.mp4"), items: [a])
            let config = FakeConfigInteractor()

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == a.url }
                let player = presenter.player
                #expect(player != nil)

                interactor.set(source: WallpaperStyle(location: "b.mp4"), items: [b])
                config.fire()
                await flushMainQueue()
                await settle(presenter.$wallpaperURL) { $0 == b.url }

                #expect(presenter.wallpaperURL == b.url)
                // Same AVPlayer instance across the swap — the attached layer stays valid.
                #expect(presenter.player === player)
            }
        }

        @MainActor
        @Test("config ping with an unchanged source does not re-resolve")
        func unchangedSourceDoesNotReload() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let interactor = MutableWallpaperInteractor(
                source: WallpaperStyle(location: "a.mp4"), items: [a])
            let config = FakeConfigInteractor()

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == a.url }
                #expect(interactor.resolveCount == 1)

                config.fire()
                await flushMainQueue()

                #expect(interactor.resolveCount == 1)
                #expect(presenter.wallpaperURL == a.url)
            }
        }

        @MainActor
        @Test("config ping that removes all items clears the video and tears down the player")
        func removingSourceTearsDownPlayer() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let interactor = MutableWallpaperInteractor(
                source: WallpaperStyle(location: "a.mp4"), items: [a])
            let config = FakeConfigInteractor()

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == a.url }
                #expect(presenter.player != nil)

                interactor.set(source: nil, items: [])
                config.fire()
                await flushMainQueue()
                await settle(presenter.$wallpaperURL) { $0 == nil }

                #expect(presenter.wallpaperURL == nil)
                // The player is torn down so the wireframe can detach the layer and
                // restore the transparent no-wallpaper backing (#41 PR4 review, F7).
                await settle(presenter.$player) { $0 == nil }
                #expect(presenter.player == nil)
            }
        }

        @MainActor
        @Test("onPlayerCleared fires when a hot-reload removes all wallpaper")
        func onPlayerClearedFiresOnRemoval() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let interactor = MutableWallpaperInteractor(
                source: WallpaperStyle(location: "a.mp4"), items: [a])
            let config = FakeConfigInteractor()

            final class Counter: @unchecked Sendable { @Published var count = 0 }
            let counter = Counter()

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.onPlayerCleared { counter.count += 1 }
                presenter.start()
                await settle(presenter.$player) { $0 != nil }
                #expect(counter.count == 0)

                interactor.set(source: nil, items: [])
                config.fire()
                await flushMainQueue()
                await settle(counter.$count) { $0 == 1 }

                #expect(counter.count == 1)
            }
        }

        @MainActor
        @Test("re-adding a source after removal builds a fresh player and re-attaches")
        func reAddingSourceReAttachesPlayer() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
            let interactor = MutableWallpaperInteractor(
                source: WallpaperStyle(location: "a.mp4"), items: [a])
            let config = FakeConfigInteractor()

            final class Counter: @unchecked Sendable { @Published var count = 0 }
            let attachCount = Counter()

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.onPlayerAvailable { _ in attachCount.count += 1 }
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == a.url }
                await settle(attachCount.$count) { $0 == 1 }

                // Remove all wallpaper: player torn down.
                interactor.set(source: nil, items: [])
                config.fire()
                await flushMainQueue()
                await settle(presenter.$player) { $0 == nil }

                // Re-add a source: a fresh player is built and re-attaches.
                interactor.set(source: WallpaperStyle(location: "b.mp4"), items: [b])
                config.fire()
                await flushMainQueue()
                await settle(presenter.$wallpaperURL) { $0 == b.url }
                await settle(attachCount.$count) { $0 == 2 }

                #expect(presenter.player != nil)
            }
        }

        @MainActor
        @Test("repeated config pings during an in-flight slow load do not restart resolution")
        func pingsDuringInFlightLoadDoNotRestart() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let interactor = MutableWallpaperInteractor(
                source: WallpaperStyle(location: "a.mp4"), items: [a])
            let config = FakeConfigInteractor()

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                defer { presenter.stop() }
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == a.url }
                #expect(interactor.resolveCount == 1)

                // Switch to a slow source whose resolution stays in flight.
                interactor.set(
                    source: WallpaperStyle(location: "slow.mp4"), items: [], completes: false)
                config.fire()
                await flushMainQueue()
                #expect(interactor.resolveCount == 2)

                // Unrelated config edits ping again while the load is in flight:
                // the pending source is unchanged, so the download must survive
                // instead of being cancelled and restarted on every save.
                config.fire()
                await flushMainQueue()
                config.fire()
                await flushMainQueue()
                #expect(interactor.resolveCount == 2)
            }
        }

        @MainActor
        @Test("the old playlist keeps playing (and advancing) until the replacement resolves")
        func oldPlaylistStaysLiveDuringInFlightLoad() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"), scale: 1.25)
            let a2 = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a2.mp4"), scale: 1.5)
            let interactor = MutableWallpaperInteractor(
                source: WallpaperStyle(location: "a.mp4"), items: [a, a2])
            let config = FakeConfigInteractor()

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                defer { presenter.stop() }
                presenter.start()
                await settle(presenter.$items) { $0.count == 2 }
                #expect(presenter.wallpaperScale == 1.25)

                interactor.set(
                    source: WallpaperStyle(location: "slow.mp4"), items: [], completes: false)
                config.fire()
                await flushMainQueue()

                // The still-visible old wallpaper keeps its state (no eager
                // reset snapping the scale to 1.0 or emptying the playlist)...
                #expect(presenter.wallpaperURL == a.url)
                #expect(presenter.wallpaperScale == 1.25)
                #expect(presenter.items.count == 2)

                // ...and can still advance through its own playlist.
                presenter.controller.handleItemEnd()
                await settle(presenter.$wallpaperURL) { $0 == a2.url }
                #expect(presenter.wallpaperScale == 1.5)
            }
        }

        @MainActor
        @Test("an empty resolve after an interrupted swap rolls back to the VISIBLE source — a re-save is not swallowed")
        func rollbackAfterInterruptedSwapTracksVisibleSource() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
            let interactor = MutableWallpaperInteractor(
                source: WallpaperStyle(location: "a.mp4"), items: [a])
            let config = FakeConfigInteractor()

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                defer { presenter.stop() }
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == a.url }

                // B's first item becomes visible while its stream is still in flight.
                interactor.set(source: WallpaperStyle(location: "b.mp4"), items: [b], completes: false)
                config.fire()
                await flushMainQueue()
                await settle(presenter.$wallpaperURL) { $0 == b.url }

                // C cancels B's in-flight load and resolves empty. The rollback must
                // target the VISIBLE wallpaper (B) — the applied source committed at
                // B's first-item activation — not the stale pre-swap A.
                interactor.set(source: WallpaperStyle(location: "c.mp4"), items: [])
                config.fire()
                await settle(interactor.$resolveCount) { $0 == 3 }
                await settle(presenter.$isLoading) { !$0 }

                // Re-saving A — genuinely different from the visible B — must reload
                // instead of being swallowed by the diff guard against a stale target.
                interactor.set(source: WallpaperStyle(location: "a.mp4"), items: [a])
                config.fire()
                await flushMainQueue()
                await settle(presenter.$wallpaperURL) { $0 == a.url }
                #expect(presenter.wallpaperURL == a.url)
            }
        }

        @MainActor
        @Test("an empty resolve leaves the old playlist advancing under its OLD playback mode")
        func emptyResolveKeepsOldPlaybackMode() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
            let c = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/c.mp4"))
            let interactor = MutableWallpaperInteractor(
                source: WallpaperStyle(location: "a.mp4"), items: [a, b, c], mode: .cycle)
            let config = FakeConfigInteractor()

            // Under a leaked shuffle mode, candidates after `a` are [b, c] and this
            // fake would pick index 1 → c; cycle order advances to b. The two modes
            // are therefore distinguishable by the item the advance lands on.
            let fake = FakeRandomSource([1])

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.continuousClock = ImmediateClock()
                $0.randomSource = fake
            } operation: {
                let presenter = WallpaperPresenter()
                defer { presenter.stop() }
                presenter.start()
                await settle(presenter.$items) { $0.count == 3 }
                #expect(presenter.wallpaperURL == a.url)

                // A shuffle-mode source that resolves empty: the mode must NOT be
                // committed eagerly — the old playlist keeps advancing in cycle order.
                interactor.set(source: WallpaperStyle(location: "x.mp4"), items: [], mode: .shuffle)
                config.fire()
                await settle(interactor.$resolveCount) { $0 == 2 }
                await settle(presenter.$isLoading) { !$0 }

                presenter.controller.handleItemEnd()
                await settle(presenter.$wallpaperURL) { $0 == b.url }
                #expect(presenter.wallpaperURL == b.url)
            }
        }

        @MainActor
        @Test("a configured source that resolves empty keeps the old wallpaper and retries on re-save")
        func emptyResolveKeepsOldWallpaperAndRetries() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"), scale: 1.25)
            let b = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
            let interactor = MutableWallpaperInteractor(
                source: WallpaperStyle(location: "a.mp4"), items: [a])
            let config = FakeConfigInteractor()

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == a.url }

                // The new source resolves to zero items (transient failure).
                interactor.set(source: WallpaperStyle(location: "b.mp4"), items: [])
                config.fire()
                await flushMainQueue()
                await settle(presenter.$isLoading) { !$0 }

                // The old wallpaper stays fully intact — playlist and scale included.
                #expect(presenter.wallpaperURL == a.url)
                #expect(presenter.wallpaperScale == 1.25)
                #expect(presenter.items.count == 1)

                // Re-saving the same source retries resolution instead of being
                // swallowed by the diff guard (#41 PR4 review, F8).
                interactor.set(source: WallpaperStyle(location: "b.mp4"), items: [b])
                config.fire()
                await flushMainQueue()
                await settle(presenter.$wallpaperURL) { $0 == b.url }
                #expect(presenter.wallpaperURL == b.url)
            }
        }

        @MainActor
        @Test("reverting to the applied source mid-load cancels the pending swap and reloads it")
        func revertDuringInFlightLoadReloadsAppliedSource() async {
            let a = ResolvedWallpaperItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
            let interactor = MutableWallpaperInteractor(
                source: WallpaperStyle(location: "a.mp4"), items: [a])
            let config = FakeConfigInteractor()

            await withDependencies {
                $0.wallpaperInteractor = interactor
                $0.configInteractor = config
                $0.continuousClock = ImmediateClock()
            } operation: {
                let presenter = WallpaperPresenter()
                defer { presenter.stop() }
                presenter.start()
                await settle(presenter.$wallpaperURL) { $0 == a.url }

                interactor.set(
                    source: WallpaperStyle(location: "slow.mp4"), items: [], completes: false)
                config.fire()
                await flushMainQueue()
                #expect(interactor.resolveCount == 2)

                // Reverting the config back to the already-applied source must
                // not be swallowed just because it equals `appliedSource` — the
                // pending target differs, so the stale swap has to be cancelled.
                interactor.set(source: WallpaperStyle(location: "a.mp4"), items: [a])
                config.fire()
                await flushMainQueue()
                #expect(interactor.resolveCount == 3)
                await settle(presenter.$isLoading) { !$0 }
                #expect(presenter.wallpaperURL == a.url)
            }
        }
    }
}
