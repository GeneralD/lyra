import Foundation

public struct HealthCheckResult {
    public enum Status {
        case pass
        /// Advice: something worth a look that does not break lyra. Exits 0 like `.pass` and `.skip`.
        case warn
        case fail
        case skip
    }

    public let status: Status
    public let detail: String
    public let latency: TimeInterval?

    public init(status: Status, detail: String, latency: TimeInterval? = nil) {
        self.status = status
        self.detail = detail
        self.latency = latency
    }
}

extension HealthCheckResult: Sendable {}
extension HealthCheckResult.Status: Sendable {}
