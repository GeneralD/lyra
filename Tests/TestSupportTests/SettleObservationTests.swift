import Observation
import TestSupport
import Testing

@MainActor @Observable
private final class Box {
    var value = 0
}

@Suite("settle(until:) over @Observable state", .timeLimit(.minutes(1)))
struct SettleObservationTests {
    @MainActor
    @Test("returns at once when the condition already holds")
    func alreadyTrue() async {
        let box = Box()
        box.value = 1
        await settle { box.value == 1 }
        #expect(box.value == 1)
    }

    @MainActor
    @Test("resumes on the observed write made after the wait started")
    func resumesOnWrite() async {
        let box = Box()
        let wait = Task { @MainActor in
            await settle { box.value == 1 }
        }
        // The write must land after the wait is installed: the writer is the
        // same main actor, so by the time this task can run, `settle` has
        // already checked once and armed its observation.
        Task { @MainActor in box.value = 1 }
        await wait.value
        #expect(box.value == 1)
    }
}
