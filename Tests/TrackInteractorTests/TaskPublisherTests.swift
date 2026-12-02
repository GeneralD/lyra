@preconcurrency import Combine
import Foundation
import TestSupport
import Testing

@testable import TrackInteractor

// MARK: - Subscriber

/// Asks for values only when it is told to, and records what reaches it.
///
/// It drops its subscription when it cancels, the way Combine's own subscribers do, and
/// keeps a weak reference to it: once nothing else holds the subscription, the operation's
/// task has ended, so a test can wait for that before it reads an absence.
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

    /// Whether the operation is parked in `send`, waiting for a request. Read through the
    /// weak reference each time, so the test never holds the subscription alive itself.
    var isAwaitingDemand: Bool {
        lock.withLock { observedSubscription as? TaskPublisher<Input>.Inner }?.isAwaitingDemand == true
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

// MARK: - Tests

@Suite("TaskPublisher", .timeLimit(.minutes(1)))
struct TaskPublisherTests {

    @Test("a value sent before the subscriber asks for one reaches it once it does (#392)")
    func valueSentAheadOfTheRequestIsDelivered() async throws {
        let subscriber = ManualSubscriber<Int>()
        TaskPublisher<Int> { await $0.send(1) }.subscribe(subscriber)

        // The operation has sent and is waiting; a `PassthroughSubject` would have dropped it.
        try #require(await pollUntil(timeout: .seconds(50)) { subscriber.isAwaitingDemand })
        #expect(subscriber.values.values.isEmpty)

        subscriber.request(.max(1))
        await subscriber.completions.waitForCount(1)
        #expect(subscriber.values.values == [1])
    }

    @Test("a value beyond the demand waits for the next request, and order is kept")
    func valueBeyondTheDemandWaits() async throws {
        let subscriber = ManualSubscriber<Int>(initialDemand: .max(1))
        TaskPublisher<Int> { emitter in
            await emitter.send(1)
            await emitter.send(2)
        }
        .subscribe(subscriber)

        await subscriber.values.waitForCount(1)
        try #require(await pollUntil(timeout: .seconds(50)) { subscriber.isAwaitingDemand })
        #expect(subscriber.values.values == [1])

        subscriber.request(.max(1))
        await subscriber.completions.waitForCount(1)
        #expect(subscriber.values.values == [1, 2])
    }

    @Test("demand the subscriber returns while receiving a value counts as a request")
    func demandReturnedFromReceiveCounts() async {
        let subscriber = ManualSubscriber<Int>(initialDemand: .max(1), demandPerValue: .max(1))
        TaskPublisher<Int> { emitter in
            await emitter.send(1)
            await emitter.send(2)
            await emitter.send(3)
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

    @Test("cancelling cancels the operation's task, and nothing it sends afterwards arrives")
    func cancelStopsTheOperation() async throws {
        let subscriber = ManualSubscriber<Int>(initialDemand: .unlimited)
        let woken = Collector<Bool>()
        TaskPublisher<Int> { emitter in
            woken.append(await suspendUntilCancelled())
            await emitter.send(1)
        }
        .subscribe(subscriber)

        subscriber.cancel()
        await woken.waitForCount(1)
        #expect(woken.values == [true], "the operation's task was cancelled")

        // Released once the operation's task has ended, after anything it could deliver.
        try #require(await pollUntil(timeout: .seconds(50)) { !subscriber.isSubscriptionAlive })
        #expect(subscriber.values.values.isEmpty)
        #expect(subscriber.completions.values.isEmpty)
    }

    @Test("a send waiting for demand returns at once when the subscription is cancelled")
    func cancelWakesAWaitingSend() async throws {
        let subscriber = ManualSubscriber<Int>()
        let returned = Collector<Void>()
        TaskPublisher<Int> { emitter in
            await emitter.send(1)
            returned.append(())
        }
        .subscribe(subscriber)
        try #require(await pollUntil(timeout: .seconds(50)) { subscriber.isAwaitingDemand })

        subscriber.cancel()
        await returned.waitForCount(1)

        try #require(await pollUntil(timeout: .seconds(50)) { !subscriber.isSubscriptionAlive })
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
