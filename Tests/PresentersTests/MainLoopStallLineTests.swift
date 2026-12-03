import Foundation
import Testing

@testable import Presenters

@Suite("MainLoopStallLine")
struct MainLoopStallLineTests {
    private let tokyo = TimeZone(secondsFromGMT: 9 * 3600)!

    private func line(
        lag: Double = 21.9, suppressed: Int = 0, timeZone: TimeZone? = nil,
        loadAverages: [Double]? = [134.2, 129.8, 101.1], mainThreadPriority: Int? = 31
    ) throws -> String {
        MainLoopStallLine(
            date: try Date("2026-12-02T19:12:55Z", strategy: .iso8601),
            timeZone: timeZone ?? tokyo,
            stall: MainLoopStall(lag: lag, suppressed: suppressed),
            limit: 2,
            loadAverages: loadAverages,
            coreCount: 10,
            mainThreadPriority: mainThreadPriority,
            processID: 1637
        ).text
    }

    @Test("writes the local time with its offset, the lateness, load, priority and pid")
    func facts() throws {
        #expect(
            try line()
                == "2026-12-03T04:12:55+09:00 main loop was 21.9s late (limit 2.0s)"
                + " | load 134.2/129.8/101.1 on 10 cores | main-thread priority 31 | pid 1637")
    }

    @Test("adds the stalls the throttle held back, only when there are some")
    func suppressed() throws {
        #expect(try line(suppressed: 3).hasSuffix(" | pid 1637 | 3 suppressed since last line"))
        #expect(try line(suppressed: 0).hasSuffix(" | pid 1637"))
    }

    @Test("says unknown for a load or a priority that could not be read")
    func unknown() throws {
        let text = try line(loadAverages: nil, mainThreadPriority: nil)

        #expect(text.contains(" | load unknown on 10 cores | main-thread priority unknown | "))
    }

    @Test("rounds seconds to one decimal place", arguments: [(21.94, "21.9s"), (21.96, "22.0s"), (2, "2.0s")])
    func rounding(lag: Double, written: String) throws {
        #expect(try line(lag: lag).contains(" main loop was \(written) late "))
    }

    @Test("writes UTC with a Z")
    func utc() throws {
        #expect(try line(timeZone: TimeZone(secondsFromGMT: 0)!).hasPrefix("2026-12-02T19:12:55Z main loop"))
    }
}
