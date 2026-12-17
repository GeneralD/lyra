import Domain
import os

// What the interactor knows about the track it is resolving right now, shared between
// the resolution pipeline and the calls a person makes (listing choices, picking one).
//
// Two counters keep a stale task from acting on a decision made before it suspended:
// - `epoch` moves whenever a different track starts resolving (or the display clears),
//   so a result computed for the previous track is dropped instead of landing on this one.
// - `choiceVersion` moves whenever a pick is stored or forgotten, so a lyrics fetch that
//   was already running notices the change and fetches again.
//
// Every result reaches the screen through `publish` or `publishChoice`, which compare the
// counters and send inside one critical section: a check made before a hop to the lock,
// or after the send, leaves the window the counters exist to close.
final class TrackResolutionState: Sendable {
    // The track as the media source reported it, and the candidates resolved for it —
    // the two inputs every lyrics call needs.
    struct Context: Sendable {
        let epoch: Int
        let track: Track
        let candidates: [Track]
    }

    enum Publication: Sendable, Equatable {
        case sent
        // Another track started (or the display cleared) since the result was computed.
        case superseded
        // A pick was stored or forgotten since the fetch began; it should be fetched again.
        case outdated
    }

    private struct State {
        var epoch = 0
        var choiceVersion = 0
        var context: Context?
        var tail: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    // Told each time an operation has joined the queue, before it waits for the ones
    // ahead. Nothing in production listens; a test that must know an operation is queued
    // (and not merely about to be) waits on it instead of guessing how long that takes.
    private let onEnqueue: (@Sendable () -> Void)?

    init(onEnqueue: (@Sendable () -> Void)? = nil) {
        self.onEnqueue = onEnqueue
    }

    // A new track starts resolving: the previous context is gone, and its epoch with it.
    func begin() -> Int {
        state.withLock {
            $0.epoch += 1
            $0.context = nil
            return $0.epoch
        }
    }

    // The candidates are known. Ignored when another track has started since.
    func attach(track: Track, candidates: [Track], epoch: Int) {
        state.withLock {
            guard $0.epoch == epoch else { return }
            $0.context = Context(epoch: epoch, track: track, candidates: candidates)
        }
    }

    var context: Context? { state.withLock { $0.context } }

    var choiceVersion: Int { state.withLock { $0.choiceVersion } }

    func isCurrent(epoch: Int) -> Bool { state.withLock { $0.epoch == epoch } }

    // Sends a result that was fetched while the choice version read `expected`. Nothing is
    // sent when another track has started since, or when a pick was stored or forgotten
    // since: the caller fetches again in that case.
    //
    // `send` runs under the lock, so it must not call back into this object. The sinks it
    // reaches are Combine pipelines whose consumers hop to other executors before doing so.
    func publish(epoch: Int, expecting expected: Int, send: @Sendable () -> Void) -> Publication {
        state.withLock {
            guard $0.epoch == epoch else { return .superseded }
            guard $0.choiceVersion == expected else { return .outdated }
            send()
            return .sent
        }
    }

    // A pick was stored for the context's track: moves the choice version and sends the
    // picked lyrics in the same critical section. `false` when another track has started
    // since, which drops the result.
    func publishChoice(epoch: Int, send: @Sendable () -> Void) -> Bool {
        state.withLock {
            guard $0.epoch == epoch else { return false }
            $0.choiceVersion += 1
            send()
            return true
        }
    }

    // A pick was forgotten for the context's track: moves the choice version so that a
    // fetch already running does not publish the pick that is gone. `false` when another
    // track has started since.
    func forgetChoice(epoch: Int) -> Bool {
        state.withLock {
            guard $0.epoch == epoch else { return false }
            $0.choiceVersion += 1
            return true
        }
    }

    // Runs `operation` after every operation handed in before it has finished. Storing a
    // pick and showing it are two steps; two picks made close together must not
    // interleave them, or the screen shows the one that finished storing first while the
    // store keeps the other.
    func serialized(_ operation: @escaping @Sendable () async -> Void) async {
        let task = state.withLock { state -> Task<Void, Never> in
            let previous = state.tail
            let next = Task {
                await previous?.value
                await operation()
            }
            state.tail = next
            return next
        }
        onEnqueue?()
        await task.value
    }
}
