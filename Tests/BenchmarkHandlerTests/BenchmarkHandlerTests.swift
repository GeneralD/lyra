import Dependencies
import Domain
import Foundation
import TestSupport
import Testing

@testable import BenchmarkHandler

// MARK: - Test Doubles

private final class MockGateway: ProcessGateway, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [ResourceSnapshot]
    private var index = 0

    init(snapshots: [ResourceSnapshot]) {
        self.snapshots = snapshots
    }

    var resourceSnapshot: ResourceSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let snap = snapshots[min(index, snapshots.count - 1)]
        index += 1
        return snap
    }

    // Unused stubs
    var overlayPIDs: [Int32] { [] }
    func spawnDaemon(executablePath: String) -> Int32? { nil }
    func sendSignal(_ pid: Int32, signal: Int32) -> Bool { false }
    func isRunning(_ pid: Int32) -> Bool { false }
    func acquireLock() -> Bool { false }
    var isLocked: Bool { false }
    func releaseLock() {}
    func runLaunchctl(_ arguments: [String]) -> Int32 { 0 }
    func isLaunchdJobLoaded(label: String) -> Bool { false }
    func kickstartLaunchdJob(label: String, killRunning: Bool) -> Result<Int32, LaunchdKickstartFailure> {
        .failure(.exitStatus(113))
    }
    func findExecutable(_ name: String) -> String? { nil }
    func run(executable: String, arguments: [String]) -> Int32 { 0 }
    func runInteractiveShell(_ command: String) -> Int32 { 0 }
    func runCapturingOutput(executable: String, arguments: [String]) -> String? { nil }
    func runProcess(executable: String, arguments: [String], environment: [String: String]) async throws -> (
        status: Int32, stdout: String, stderr: String
    ) { fatalError("unused") }
    func runStreaming(executable: String, arguments: [String]) -> AsyncStream<String> {
        AsyncStream { $0.finish() }
    }
}

/// A handler whose `.cpuSpike` workers park until the scenario ends them instead of each
/// spinning a core (#386). Real rounds fill every cooperative thread, and the sleep that ends
/// the scenario then waits behind them on `ImmediateClock`'s `.background` hops — which
/// stalled every clock-driven test in the process on a 3-core CI runner. Call it inside
/// `withDependencies`, like `BenchmarkHandlerImpl()`.
private func parkedSpikeHandler() -> BenchmarkHandlerImpl {
    BenchmarkHandlerImpl(spikeWorkerCount: 2) { await suspendUntilCancelled() }
}

private let baseline = ResourceSnapshot(cpuUser: 1.0, cpuSystem: 0.5, peakRSS: 1000, currentRSS: 800)
private let afterIdle = ResourceSnapshot(cpuUser: 1.01, cpuSystem: 0.51, peakRSS: 1000, currentRSS: 810)
private let afterSpike = ResourceSnapshot(cpuUser: 5.0, cpuSystem: 1.0, peakRSS: 1200, currentRSS: 900)

// MARK: - measure() tests

@Suite("BenchmarkHandlerImpl measure()", .timeLimit(.minutes(1)))
struct MeasureTests {
    @Test("returns correct CPU delta between baseline and final snapshot")
    func cpuDelta() async throws {
        let gateway = MockGateway(snapshots: [baseline, afterIdle])
        let entries = await withDependencies {
            $0.continuousClock = ImmediateClock()
            $0.processGateway = gateway
        } operation: {
            await BenchmarkHandlerImpl().measure(scenarios: [.idle], duration: 1)
        }

        let entry = try #require(entries.first)
        #expect(entry.scenario == .idle)
        #expect(entry.cpuUserSeconds > 0)
        #expect(entry.cpuSystemSeconds > 0)
    }

    @Test("empty scenarios defaults to all cases")
    func emptyScenariosDefaultsToAll() async {
        let snap = ResourceSnapshot(cpuUser: 0, cpuSystem: 0, peakRSS: 0, currentRSS: 0)
        let gateway = MockGateway(snapshots: [snap])
        let entries = await withDependencies {
            $0.continuousClock = ImmediateClock()
            $0.processGateway = gateway
        } operation: {
            await parkedSpikeHandler().measure(scenarios: [], duration: 1)
        }

        #expect(entries.count == BenchmarkScenario.allCases.count)
    }

    @Test("RSS values come from sampler snapshot")
    func rssFromSampler() async throws {
        let gateway = MockGateway(snapshots: [baseline, afterSpike])
        let entries = await withDependencies {
            $0.continuousClock = ImmediateClock()
            $0.processGateway = gateway
        } operation: {
            await parkedSpikeHandler().measure(scenarios: [.cpuSpike], duration: 1)
        }

        let entry = try #require(entries.first)
        #expect(entry.peakRSSBytes == afterSpike.peakRSS)
        #expect(entry.currentRSSBytes == afterSpike.currentRSS)
    }

    @Test("cpuSpike keeps every worker in its round until the duration ends, then stops them all")
    func spikeWorkersRunForTheDuration() async {
        let rounds = Collector<Void>()
        let clock = RecordingClock(TestClock())
        let gateway = MockGateway(snapshots: [baseline, afterSpike])
        let handler = withDependencies {
            $0.continuousClock = clock
            $0.processGateway = gateway
        } operation: {
            BenchmarkHandlerImpl(spikeWorkerCount: 3) {
                rounds.append(())
                await suspendUntilCancelled()
            }
        }

        async let entries = handler.measure(scenarios: [.cpuSpike], duration: 1)
        // Every worker is inside its round and the scenario's own sleep is on the clock, so
        // the advance is what ends the scenario — not a race with workers still starting.
        await rounds.waitForCount(3)
        #expect(await clock.waitForSleeps(of: .seconds(1), count: 1))
        await clock.base.advance(by: clock.elapsing(.seconds(1)))

        #expect(await entries.map(\.scenario) == [.cpuSpike])
        // One round per worker: the cancel that ended each round also ended its loop.
        #expect(rounds.count == 3)
    }

    @Test("a live cpuSpike round returns on its own, so a worker sees its cancellation between rounds")
    func liveSpikeRoundReturns() async {
        await cpuSpikeRound()
    }
}

// MARK: - run() stream tests

/// A handler whose every sleep — the scenario's and the live updater's 250 ms — waits for the
/// test to move `clock`. On `ImmediateClock` neither suspends once CI sets
/// `TASK_MEGA_YIELD_COUNT=0`, so the updater spun on a cooperative thread until something
/// cancelled it, and the reader of its unbounded stream spun behind it. On a 3-core runner
/// nothing was left to cancel them, and every other test waited out its time limit (#400).
private func clockedHandler(_ clock: RecordingClock<TestClock<Duration>>, gateway: MockGateway) -> BenchmarkHandlerImpl {
    withDependencies {
        $0.continuousClock = clock
        $0.processGateway = gateway
    } operation: {
        parkedSpikeHandler()
    }
}

/// Reads `stream` to its end into `updates`, so the test can move the clock while updates
/// arrive and wait for the ones each move produces.
private func drain(_ stream: AsyncStream<BenchmarkUpdate>, into updates: Collector<BenchmarkUpdate>) async {
    for await update in stream { updates.append(update) }
}

extension BenchmarkUpdate {
    fileprivate var liveEntry: BenchmarkEntry? {
        guard case .live(let entry) = self else { return nil }
        return entry
    }

    fileprivate var completedEntry: BenchmarkEntry? {
        guard case .completed(let entry) = self else { return nil }
        return entry
    }
}

private func liveCount(_ updates: [BenchmarkUpdate]) -> Int {
    updates.compactMap(\.liveEntry).count
}

private let zeroSnapshot = ResourceSnapshot(cpuUser: 0, cpuSystem: 0, peakRSS: 0, currentRSS: 0)

@Suite("BenchmarkHandlerImpl run()", .timeLimit(.minutes(1)))
struct RunTests {
    @Test("emits header first, and ending the stream cancels the scenario in flight")
    func headerFirst() async {
        let clock = RecordingClock(TestClock())
        let handler = clockedHandler(clock, gateway: MockGateway(snapshots: [zeroSnapshot]))

        let first: BenchmarkUpdate?
        do {
            let stream = handler.run(scenarios: [.idle], duration: 1)
            // The scenario is already on the clock, and the header still comes first.
            #expect(await clock.waitForSleeps(of: .seconds(1), count: 1))
            first = await stream.first { _ in true }
        }  // Releasing the stream runs its onTermination, which cancels the run's task.

        guard case .header? = first else {
            Issue.record("Expected .header as first update")
            return
        }
        #expect(await clock.waitForNoPendingSleeps(of: .seconds(1)))
        #expect(clock.cancelledCount(of: .seconds(1)) == 1)
        #expect(clock.elapsedCount(of: .seconds(1)) == 0)
    }

    @Test("emits completed for each scenario")
    func completedPerScenario() async {
        let clock = RecordingClock(TestClock())
        let updates = Collector<BenchmarkUpdate>()
        let handler = clockedHandler(clock, gateway: MockGateway(snapshots: [zeroSnapshot]))

        async let drained: Void = drain(handler.run(scenarios: [.idle, .cpuSpike], duration: 1), into: updates)
        // One 1 s sleep per scenario: wait for the n-th to register, then move past it.
        for scenario in 1...2 {
            #expect(await clock.waitForSleeps(of: .seconds(1), count: scenario))
            await clock.base.advance(by: clock.elapsing(.seconds(1)))
        }
        await drained

        #expect(updates.values.compactMap(\.completedEntry).map(\.scenario) == [.idle, .cpuSpike])
    }

    @Test("completed entry has correct CPU delta from sampler")
    func completedCpuDelta() async throws {
        let clock = RecordingClock(TestClock())
        let updates = Collector<BenchmarkUpdate>()
        // The gateway repeats its last snapshot, so `.completed` reads `afterIdle` however
        // many `.live` updates the advance lets through.
        let handler = clockedHandler(clock, gateway: MockGateway(snapshots: [baseline, afterIdle]))

        async let drained: Void = drain(handler.run(scenarios: [.idle], duration: 1), into: updates)
        #expect(await clock.waitForSleeps(of: .seconds(1), count: 1))
        await clock.base.advance(by: clock.elapsing(.seconds(1)))
        await drained

        let entry = try #require(updates.values.compactMap(\.completedEntry).first)
        #expect(entry.scenario == .idle)
        #expect(entry.cpuUserSeconds == afterIdle.cpuUser - baseline.cpuUser)
    }

    @Test("each 250 ms the clock moves yields one .live; the scenario ending yields .completed and no more")
    func liveEveryQuarterSecond() async throws {
        let tick = Duration.milliseconds(250)
        // The gateway is read for the baseline, once per `.live`, and once for `.completed`.
        let liveSnapshots = (1...3).map {
            ResourceSnapshot(cpuUser: 1.0 + Double($0), cpuSystem: 0.5, peakRSS: 1000, currentRSS: 800 + Int64($0))
        }
        let gateway = MockGateway(snapshots: [baseline] + liveSnapshots + [afterIdle])
        let clock = RecordingClock(TestClock())
        let start = clock.now
        let updates = Collector<BenchmarkUpdate>()
        let handler = clockedHandler(clock, gateway: gateway)

        async let drained: Void = drain(handler.run(scenarios: [.idle], duration: 0.9), into: updates)

        // Both the scenario's 900 ms and the updater's first 250 ms are on the clock before it
        // first moves, so their deadlines are start + 900 ms and start + 250 ms.
        #expect(await clock.waitForSleeps(of: .seconds(0.9), count: 1))
        for step in 1...3 {
            #expect(await clock.waitForSleeps(of: tick, count: step))
            await clock.base.advance(by: clock.elapsing(tick))
            await updates.settle { liveCount($0) >= step }
            // Nothing else falls due before the next move, so the count is final here.
            #expect(liveCount(updates.values) == step)
        }

        // Each updater sleep is due 250 ms after the previous one woke. `advance` moves `now`
        // to each deadline it passes before reaching its target, so a wake lands anywhere from
        // that deadline to the target: the third sleep is due by start + 752 ms, and the fourth
        // no earlier than start + 1 s. Moving to start + 901 ms ends the scenario between the
        // two and leaves the fourth pending.
        #expect(await clock.waitForSleeps(of: tick, count: 4))
        await clock.base.advance(to: start.advanced(by: clock.elapsing(.seconds(0.9))))
        await drained

        let received = updates.values
        guard case .header? = received.first else {
            Issue.record("Expected .header as first update")
            return
        }
        let lives = received.compactMap(\.liveEntry)
        #expect(lives.map(\.durationSeconds) == [0.25, 0.5, 0.75])
        #expect(lives.map(\.cpuUserSeconds) == [1, 2, 3])
        // `.completed` is last: no `.live` follows the end of the scenario.
        let completed = try #require(received.last?.completedEntry)
        #expect(completed.scenario == .idle)
        #expect(completed.cpuUserSeconds == afterIdle.cpuUser - baseline.cpuUser)
        #expect(received.count == 5)
        // Three updater sleeps ran out; the fourth ended because the scenario did.
        #expect(clock.elapsedCount(of: tick) == 3)
        #expect(clock.cancelledCount(of: tick) == 1)
    }
}

// MARK: - BenchmarkEntry encoding

@Suite("BenchmarkEntry")
struct EntryTests {
    @Test("encodes to JSON with scenario rawValue")
    func entryEncodesToJson() throws {
        let entry = BenchmarkEntry(
            scenario: .idle,
            durationSeconds: 1.0,
            cpuUserSeconds: 0.5,
            cpuSystemSeconds: 0.1,
            peakRSSBytes: 1024,
            currentRSSBytes: 512
        )
        let data = try JSONEncoder().encode(entry)
        let decoded = try JSONDecoder().decode(BenchmarkEntry.self, from: data)
        #expect(decoded.scenario == .idle)
        #expect(decoded.durationSeconds == 1.0)
    }
}
