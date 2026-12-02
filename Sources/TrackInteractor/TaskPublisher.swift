import Combine
import os

/// Publishes what an async operation sends. Each subscription runs the operation once, in a
/// task of its own (#392).
///
/// A `PassthroughSubject` fed by a task that starts on subscription drops whatever the task
/// sends before the subscriber's request for output has reached the subject, and that request
/// arrives one step after the subscription. Here `send` waits for the request instead: the
/// operation starts once the subscriber holds its subscription, and each value is delivered
/// only against demand the subscriber has asked for. A task that gets there first — a timer
/// on a test clock, or any task whose subscriber's thread was held up — loses nothing.
///
/// - The operation returning finishes the publisher.
/// - Cancelling the subscription cancels the operation's task. A `send` waiting for demand
///   then returns at once, and neither a later `send` nor a later return reaches the
///   subscriber. A value or the completion already being handed over when the cancel lands
///   can still arrive after `cancel()` has returned, as with any Combine publisher: a
///   hand-over reads the subscriber under the lock and calls it outside, so that a
///   subscriber may request or cancel from inside `receive` (the lock is not recursive).
///   Only the operation's task hands over, so each value arrives at most once, and nothing
///   follows the completion.
struct TaskPublisher<Output: Sendable> {
    private let operation: @Sendable (Emitter) async -> Void

    init(_ operation: @escaping @Sendable (Emitter) async -> Void) {
        self.operation = operation
    }
}

extension TaskPublisher: Publisher {
    typealias Failure = Never

    func receive<S: Subscriber>(subscriber: S) where S.Input == Output, S.Failure == Never {
        let subscription = Inner(AnySubscriber(subscriber))
        subscriber.receive(subscription: subscription)
        subscription.start(operation)
    }
}

extension TaskPublisher {
    /// The operation's handle on its subscriber.
    struct Emitter: Sendable {
        fileprivate let subscription: Inner

        /// Delivers `value` once the subscriber has asked for it. Returns without delivering
        /// once the subscription has been cancelled.
        func send(_ value: Output) async {
            await subscription.deliver(value)
        }
    }

    /// One subscription: the subscriber, the demand it has asked for and not yet received,
    /// and the operation's task. Only that task delivers, so values reach the subscriber in
    /// the order they were sent.
    final class Inner: @unchecked Sendable {
        private struct State {
            var downstream: AnySubscriber<Output, Never>?
            var demand: Subscribers.Demand = .none
            /// The operation's `send`, parked until the subscriber asks for a value. Resumed
            /// with `true` once demand has been set aside for it, `false` on cancellation.
            var waiter: CheckedContinuation<Bool, Never>?
            var task: Task<Void, Never>?
        }

        private let state: OSAllocatedUnfairLock<State>

        init(_ downstream: AnySubscriber<Output, Never>) {
            state = OSAllocatedUnfairLock(uncheckedState: State(downstream: downstream))
        }

        /// Whether the operation is parked in `send`, waiting for the subscriber to ask for a
        /// value. Nothing in the publisher reads it; it lets a test act at the moment the
        /// operation has provably sent ahead of the request.
        var isAwaitingDemand: Bool {
            state.withLockUnchecked { $0.waiter != nil }
        }

        /// Starts the operation. Called after the subscriber has received the subscription, so
        /// nothing — not even the completion of an operation that sends nothing — can reach it
        /// earlier; a subscriber that cancelled while receiving it starts nothing.
        func start(_ operation: @escaping @Sendable (Emitter) async -> Void) {
            state.withLockUnchecked { state in
                guard state.downstream != nil else { return }
                state.task = Task { [self] in
                    await operation(Emitter(subscription: self))
                    finish()
                }
            }
        }

        fileprivate func deliver(_ value: Output) async {
            guard await demandGranted(), let downstream = state.withLockUnchecked({ $0.downstream }) else {
                return
            }
            let more = downstream.receive(value)
            state.withLockUnchecked { $0.demand += more }
        }

        /// Takes one unit of the subscriber's demand, waiting for it if none is left. `false`
        /// once the subscription has been cancelled.
        private func demandGranted() async -> Bool {
            await withCheckedContinuation { continuation in
                let granted: Bool? = state.withLockUnchecked { state in
                    guard state.downstream != nil else { return false }
                    guard state.demand > .none else {
                        state.waiter = continuation
                        return nil
                    }
                    state.demand -= 1
                    return true
                }
                guard let granted else { return }
                continuation.resume(returning: granted)
            }
        }

        private func finish() {
            let downstream = state.withLockUnchecked { state in
                defer { state = State() }
                return state.downstream
            }
            downstream?.receive(completion: .finished)
        }
    }
}

extension TaskPublisher.Inner: Subscription {
    func request(_ demand: Subscribers.Demand) {
        let waiter = state.withLockUnchecked { state -> CheckedContinuation<Bool, Never>? in
            state.demand += demand
            guard state.demand > .none, let waiter = state.waiter else { return nil }
            state.waiter = nil
            state.demand -= 1
            return waiter
        }
        waiter?.resume(returning: true)
    }

    func cancel() {
        let (task, waiter) = state.withLockUnchecked { state in
            defer { state = State() }
            return (state.task, state.waiter)
        }
        task?.cancel()
        waiter?.resume(returning: false)
    }
}
