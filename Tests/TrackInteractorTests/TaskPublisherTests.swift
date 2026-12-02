@preconcurrency import Combine
import Foundation
import TestSupport
import Testing

@testable import TrackInteractor

// MARK: - Subscriber

/// Asks for values only when it is told to, and records what reaches it.
///
/// It drops its subscription when it cancels, the way Combine's own subscribers do, and
/// keeps a weak reference to it, so a test can check that nothing else holds it.
private final class ManualSubscriber<Input: Sendable>: @unchecked Sendable {
    let values = Collector<Input>()
    let completions = Collector<Void>()
    private let initialDemand: Subscribers.Demand?
    private let demandPerValue: Subscribers.Demand
    private let cancelsOnSubscription: Bool
    private let lock = NSLock()
    private var subscription: (any Subscription)?
    private weak var observedSubscription: AnyObject?

    init(
        initialDemand: Subscribers.Demand? = nil, demandPerValue: Subscribers.Demand = .none,
        cancelsOnSubscription: Bool = false
    ) {
        self.initialDemand = initialDemand
        self.demandPerValue = demandPerValue
        self.cancelsOnSubscription = cancelsOnSubscription
    }

    var isSubscriptionAlive: Bool { lock.withLock { observedSubscription != nil } }

    func request(_ demand: Subscribers.Demand) {
        lock.withLock { subscription }?.request(demand)
    }

    func cancel() {
        let subscription = lock.withLock {
            defer { self.subscription = nil }
            return self.subscription
        }
        subscription?.cancel()
    }
}

extension ManualSubscriber: Subscriber {
    typealias Failure = Never

    func receive(subscription: any Subscription) {
        lock.withLock {
            self.subscription = subscription
            observedSubscription = subscription as AnyObject
        }
        guard !cancelsOnSubscription else { return cancel() }
        guard let initialDemand else { return }
        subscription.request(initialDemand)
    }

    func receive(_ input: Input) -> Subscribers.Demand {
        values.append(input)
        return demandPerValue
    }

    func receive(completion: Subscribers.Completion<Never>) {
        completions.append(())
    }
}

// MARK: - Probe

/// Records its own release. An operation that captures one — and nothing else holds it —
/// lets it go only once the operation's task has ended, after the operation and the
/// publisher's own `finish()` have both run. That is the moment a test can read an absence
/// at: anything the task was going to deliver has been delivered by then.
private final class ReleaseProbe: Sendable {
    private let released: Collector<Void>

    init(_ released: Collector<Void>) { self.released = released }

    deinit { released.append(()) }
}

// MARK: - Tests

@Suite("TaskPublisher", .timeLimit(.minutes(1)))
struct TaskPublisherTests {

    @Test("a value sent before the subscriber asks for one reaches it once it does (#392)")
    func valueSentAheadOfTheRequestIsDelivered() async {
        let subscriber = ManualSubscriber<Int>()
        let parked = Collector<Void>()
        TaskPublisher<Int>(onAwaitingDemand: { parked.append(()) }) { try await $0.send(1) }
            .subscribe(subscriber)

        // The operation has sent and is waiting; a `PassthroughSubject` would have dropped it.
        await parked.waitForCount(1)
        #expect(subscriber.values.values.isEmpty)

        subscriber.request(.max(1))
        await subscriber.completions.waitForCount(1)
        #expect(subscriber.values.values == [1])
    }

    @Test("a value beyond the demand waits for the next request, and order is kept")
    func valueBeyondTheDemandWaits() async {
        let subscriber = ManualSubscriber<Int>(initialDemand: .max(1))
        let parked = Collector<Void>()
        TaskPublisher<Int>(onAwaitingDemand: { parked.append(()) }) { emitter in
            try await emitter.send(1)
            try await emitter.send(2)
        }
        .subscribe(subscriber)

        // The first value went out against the initial demand; the second is waiting.
        await parked.waitForCount(1)
        #expect(subscriber.values.values == [1])

        subscriber.request(.max(1))
        await subscriber.completions.waitForCount(1)
        #expect(subscriber.values.values == [1, 2])
    }

    @Test("demand the subscriber returns while receiving a value counts as a request")
    func demandReturnedFromReceiveCounts() async {
        let subscriber = ManualSubscriber<Int>(initialDemand: .max(1), demandPerValue: .max(1))
        TaskPublisher<Int> { emitter in
            try await emitter.send(1)
            try await emitter.send(2)
            try await emitter.send(3)
        }
        .subscribe(subscriber)

        await subscriber.completions.waitForCount(1)
        #expect(subscriber.values.values == [1, 2, 3])
    }

    @Test("the operation returning finishes the publisher, with or without demand")
    func returningFinishes() async {
        let subscriber = ManualSubscriber<Int>()
        TaskPublisher<Int> { _ in }.subscribe(subscriber)

        await subscriber.completions.waitForCount(1)
        #expect(subscriber.values.values.isEmpty)
    }

    @Test("cancelling cancels the operation's task, and a send afterwards throws without delivering")
    func cancelStopsTheOperation() async {
        let subscriber = ManualSubscriber<Int>(initialDemand: .unlimited)
        let woken = Collector<Bool>()
        let thrown = Collector<Void>()
        let released = Collector<Void>()
        TaskPublisher<Int> { [probe = ReleaseProbe(released)] emitter in
            _ = probe
            woken.append(await suspendUntilCancelled())
            do { try await emitter.send(1) } catch { thrown.append(()) }
        }
        .subscribe(subscriber)

        subscriber.cancel()
        await woken.waitForCount(1)
        #expect(woken.values == [true], "the operation's task was cancelled")

        await released.waitForCount(1)
        #expect(thrown.count == 1, "the send after the cancel threw")
        #expect(subscriber.values.values.isEmpty)
        #expect(subscriber.completions.values.isEmpty)
    }

    @Test("a send waiting for demand throws at once when the subscription is cancelled")
    func cancelWakesAWaitingSend() async {
        let subscriber = ManualSubscriber<Int>()
        let parked = Collector<Void>()
        let thrown = Collector<Void>()
        let released = Collector<Void>()
        TaskPublisher<Int>(onAwaitingDemand: { parked.append(()) }) { [probe = ReleaseProbe(released)] emitter in
            _ = probe
            do { try await emitter.send(1) } catch { thrown.append(()) }
        }
        .subscribe(subscriber)
        await parked.waitForCount(1)

        subscriber.cancel()
        await thrown.waitForCount(1)

        await released.waitForCount(1)
        #expect(subscriber.values.values.isEmpty)
        #expect(subscriber.completions.values.isEmpty)
    }

    @Test("a subscriber that cancels while receiving its subscription starts no operation")
    func cancelOnSubscriptionStartsNothing() {
        let subscriber = ManualSubscriber<Int>(initialDemand: .unlimited, cancelsOnSubscription: true)
        TaskPublisher<Int> { _ in Issue.record("the operation must not start") }.subscribe(subscriber)

        // No task holds the subscription, so nothing keeps it alive past `subscribe`.
        #expect(!subscriber.isSubscriptionAlive)
        #expect(subscriber.completions.values.isEmpty)
    }
}
