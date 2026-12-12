import Observation

/// Suspends until `condition` holds on `@Observable` state.
///
/// The `@Observable` counterpart of `settle(_:until:)`: the wait is on the
/// observed write itself — the mutation a subject performs when the work
/// lands — not on time and not on a publisher the state does not have. The
/// check and the `withObservationTracking` install run synchronously on the
/// main actor, and the writer is main-actor too, so a write cannot slip
/// between the check and the tracking install; a condition that already
/// holds returns at once.
///
/// A value that never arrives is a hang, not a flake — every suite that waits
/// this way carries `.timeLimit` so a regression is reported, not waited on.
@MainActor
public func settle(until condition: @escaping @MainActor () -> Bool) async {
    while !condition() {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            withObservationTracking {
                _ = condition()
            } onChange: {
                continuation.resume()
            }
        }
    }
}
