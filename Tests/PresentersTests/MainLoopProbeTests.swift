import Foundation
import Testing

@testable import Presenters

@MainActor
@Suite("MainLoopProbe")
struct MainLoopProbeTests {
    @Test("reads uptime, three load averages, the core count and the pid from the live system")
    func liveSystem() throws {
        let probe = MainLoopProbe()
        let first = probe.uptime()

        #expect(first > 0)
        #expect(probe.uptime() >= first)
        let load = try #require(probe.loadAverages())
        #expect(load.count == 3)
        #expect(load.allSatisfy { $0 >= 0 })
        #expect(probe.coreCount() == ProcessInfo.processInfo.activeProcessorCount)
        #expect(probe.processID() == getpid())
    }

    @Test("reads the main thread's priority, also when asked from another thread")
    func mainThreadPriority() async throws {
        let probe = MainLoopProbe()

        let onMain = try #require(probe.mainThreadPriority())
        let offMain = try #require(await Task.detached { probe.mainThreadPriority() }.value)

        #expect((0...127).contains(onMain))
        #expect(offMain == onMain)
    }
}
