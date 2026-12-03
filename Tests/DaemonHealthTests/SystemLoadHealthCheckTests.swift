import Domain
import Testing

@testable import DaemonHealth

/// The load and the core count come from the test, so every verdict and detail is fixed.
@Suite("SystemLoadHealthCheck")
struct SystemLoadHealthCheckTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let averages: [Double]
        let cores: Int
        let status: HealthCheckResult.Status
        var testDescription: String { "\(averages) on \(cores) cores → \(status)" }
    }

    @Test(
        "the 5-minute load per core decides the verdict, warning from 6.0",
        arguments: [
            Case(averages: [25.0, 28.0, 30.0], cores: 10, status: .pass),
            Case(averages: [50.0, 59.99, 70.0], cores: 10, status: .pass),
            Case(averages: [50.0, 60.0, 70.0], cores: 10, status: .warn),
            Case(averages: [134.2, 129.8, 101.1], cores: 10, status: .warn),
            Case(averages: [234.0, 180.0, 120.0], cores: 10, status: .warn),
            // Only the 5-minute average counts: a short spike in the 1-minute one passes,
            // and a 5-minute peak between quieter 1- and 15-minute values warns.
            Case(averages: [90.0, 30.0, 20.0], cores: 10, status: .pass),
            Case(averages: [10.0, 60.0, 10.0], cores: 10, status: .warn),
            // The load is divided by the cores this machine has, not by a fixed count.
            Case(averages: [17.9, 17.9, 17.9], cores: 3, status: .pass),
            Case(averages: [18.0, 18.0, 18.0], cores: 3, status: .warn),
        ])
    func verdict(_ test: Case) async {
        let result = await check(test.averages, cores: test.cores).healthCheck()

        #expect(result.status == test.status)
    }

    @Test("a pass names the load, the cores and the load per core")
    func passDetail() async {
        let result = await check([25.0, 28.0, 30.0], cores: 10).healthCheck()

        #expect(result.detail == "load 25.0/28.0/30.0 on 10 cores, 2.8 per core over 5 min")
        #expect(result.latency == nil)
    }

    @Test("a warning adds the limit and says what a saturated machine does")
    func warnDetail() async {
        let result = await check([134.2, 129.8, 101.1], cores: 10).healthCheck()

        #expect(
            result.detail
                == "load 134.2/129.8/101.1 on 10 cores, 12.9 per core over 5 min (limit 6.0):"
                + " the machine is saturated, which can slow lyra and time out the other checks")
    }

    @Test("a per-core load just under the limit prints below it, never as the limit itself")
    func justUnderLimitPrintsBelow() async {
        let result = await check([50.0, 59.99, 70.0], cores: 10).healthCheck()

        #expect(result.status == .pass)
        #expect(result.detail.hasSuffix(", 5.9 per core over 5 min"))
    }

    @Test(
        "a load that cannot be read is skipped",
        arguments: [
            [],
            [1.0, 2.0],
            [Double.nan, 1.0, 1.0],
            [1.0, -1.0, 1.0],
            [1.0, Double.infinity, 1.0],
        ])
    func unreadableLoadIsSkipped(_ averages: [Double]) async {
        let result = await check(averages, cores: 10).healthCheck()

        #expect(result.status == .skip)
        #expect(result.detail == "load average unavailable")
    }

    @Test("no cores to divide by is skipped", arguments: [0, -1])
    func noCoresIsSkipped(_ cores: Int) async {
        let result = await check([25.0, 28.0, 30.0], cores: cores).healthCheck()

        #expect(result.status == .skip)
        #expect(result.detail == "core count unavailable")
    }

    @Test("the line is named System load")
    func serviceName() {
        #expect(check([], cores: 1).serviceName == "System load")
    }

    @Test("the live check reads this machine and gives a verdict, not a skip")
    func liveCheck() async {
        let result = await SystemLoadHealthCheck().healthCheck()

        #expect(result.status == .pass || result.status == .warn)
        #expect(result.detail.hasPrefix("load "))
    }

    private func check(_ averages: [Double], cores: Int) -> SystemLoadHealthCheck {
        SystemLoadHealthCheck(systemLoad: SystemLoad(loadAverages: { averages }, coreCount: { cores }))
    }
}
