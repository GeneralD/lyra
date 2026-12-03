import Foundation
import Testing

@testable import DaemonHealth

@Suite("SystemLoad")
struct SystemLoadTests {
    @Test("the live values are this machine's three load averages and its core count")
    func liveValues() {
        let load = SystemLoad()

        let averages = load.loadAverages()
        #expect(averages.count == 3)
        #expect(averages.allSatisfy { $0.isFinite && $0 >= 0 })
        #expect(load.coreCount() == ProcessInfo.processInfo.activeProcessorCount)
        #expect(load.coreCount() >= 1)
    }
}
