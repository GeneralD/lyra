import Domain
import Foundation

/// The `System load` line of `lyra healthcheck` (#377): whether the machine is saturated,
/// whether or not the daemon runs. In #373 the AI endpoint timed out because the machine
/// was saturated, and nothing in the output said so.
///
/// The measure is the 5-minute load average per logical core, and the line warns from
/// 6.0. On a 10-core Mac in #373 a healthy machine showed up to 3.2 (load 25 to 32) and a
/// saturated one 11.6 and more (116 to 234); where trouble starts in between was not
/// measured, so 6.0 is close to the geometric mean of the two, with about 1.9x of room on
/// either side. The 5-minute average keeps a spike of a minute or two from tripping the
/// line.
public struct SystemLoadHealthCheck {
    /// The 5-minute load per core at and above which the line warns.
    let limit = 6.0
    private let systemLoad: SystemLoad

    public init() {
        self.init(systemLoad: SystemLoad())
    }

    init(systemLoad: SystemLoad) {
        self.systemLoad = systemLoad
    }
}

extension SystemLoadHealthCheck: HealthCheckable {
    public var serviceName: String { "System load" }

    public func healthCheck() async -> HealthCheckResult {
        let averages = systemLoad.loadAverages()
        guard averages.count == 3, averages.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            return HealthCheckResult(status: .skip, detail: "load average unavailable")
        }
        let cores = systemLoad.coreCount()
        guard cores > 0 else {
            return HealthCheckResult(status: .skip, detail: "core count unavailable")
        }
        let perCore = averages[1] / Double(cores)
        let load = averages.map { String(format: "%.1f", $0) }.joined(separator: "/")
        let measured = "load \(load) on \(cores) cores, \(truncated(perCore)) per core over 5 min"
        guard perCore >= limit else {
            return HealthCheckResult(status: .pass, detail: measured)
        }
        return HealthCheckResult(
            status: .warn,
            detail: "\(measured) (limit \(truncated(limit))): the machine is saturated, which can slow"
                + " lyra and time out the other checks")
    }

    /// One decimal, cut rather than rounded, so a load just under the limit never prints as
    /// the limit itself next to a pass.
    private func truncated(_ value: Double) -> String {
        String(format: "%.1f", (value * 10).rounded(.down) / 10)
    }
}
