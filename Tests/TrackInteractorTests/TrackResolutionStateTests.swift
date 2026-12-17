import Domain
import TestSupport
import Testing
import os

@testable import TrackInteractor

@Suite("TrackResolutionState", .timeLimit(.minutes(1)))
struct TrackResolutionStateTests {
    private let track = Track(title: "Song", artist: "Artist")

    private func sends(_ state: TrackResolutionState, epoch: Int, expecting version: Int) -> (TrackResolutionState.Publication, Int) {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let publication = state.publish(epoch: epoch, expecting: version) { count.withLock { $0 += 1 } }
        return (publication, count.withLock { $0 })
    }

    @Test("a result for the current track and choice version is sent once")
    func sent() {
        let state = TrackResolutionState()
        let epoch = state.begin()
        #expect(sends(state, epoch: epoch, expecting: state.choiceVersion) == (.sent, 1))
    }

    @Test("a result for a track that has since been replaced is not sent")
    func superseded() {
        let state = TrackResolutionState()
        let epoch = state.begin()
        _ = state.begin()
        #expect(sends(state, epoch: epoch, expecting: state.choiceVersion) == (.superseded, 0))
    }

    @Test("a result fetched before a pick was stored or forgotten is not sent, and is marked to fetch again")
    func outdated() {
        let state = TrackResolutionState()
        let epoch = state.begin()
        let version = state.choiceVersion
        #expect(state.forgetChoice(epoch: epoch))
        #expect(sends(state, epoch: epoch, expecting: version) == (.outdated, 0))
    }

    @Test("a superseded result is reported as superseded even when a pick also landed")
    func supersededWins() {
        let state = TrackResolutionState()
        let epoch = state.begin()
        let version = state.choiceVersion
        _ = state.forgetChoice(epoch: epoch)
        _ = state.begin()
        #expect(sends(state, epoch: epoch, expecting: version).0 == .superseded)
    }

    @Test("a pick is sent and moves the choice version in one step, only for the current track")
    func publishChoice() {
        let state = TrackResolutionState()
        let epoch = state.begin()
        let sent = OSAllocatedUnfairLock(initialState: 0)
        #expect(state.publishChoice(epoch: epoch) { sent.withLock { $0 += 1 } })
        #expect(state.choiceVersion == 1)
        _ = state.begin()
        #expect(!state.publishChoice(epoch: epoch) { sent.withLock { $0 += 1 } })
        #expect(sent.withLock { $0 } == 1)
        #expect(state.choiceVersion == 1)
    }

    @Test("forgetting a pick for a replaced track changes nothing")
    func forgetSuperseded() {
        let state = TrackResolutionState()
        let epoch = state.begin()
        _ = state.begin()
        #expect(!state.forgetChoice(epoch: epoch))
        #expect(state.choiceVersion == 0)
    }

    @Test("the context is attached for the current track only, and a new track clears it")
    func attach() {
        let state = TrackResolutionState()
        let first = state.begin()
        let second = state.begin()
        state.attach(track: track, candidates: [track], epoch: first)
        #expect(state.context == nil)
        state.attach(track: track, candidates: [track], epoch: second)
        #expect(state.context?.epoch == second)
        _ = state.begin()
        #expect(state.context == nil)
    }

    @Test("an operation starts only after the one handed in before it has finished")
    func serializedOrder() async {
        let state = TrackResolutionState()
        let events = Collector<String>()
        let release = Collector<Void>()
        let started = Collector<Void>()

        async let first: Void = state.serialized {
            events.append("first start")
            started.append(())
            await release.waitForCount(1)
            events.append("first end")
        }
        await started.waitForCount(1)
        async let second: Void = state.serialized { events.append("second") }
        release.append(())
        await first
        await second

        #expect(events.values == ["first start", "first end", "second"])
    }
}
