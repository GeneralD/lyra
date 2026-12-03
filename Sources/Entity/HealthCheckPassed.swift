public struct HealthCheckPassed: Sendable {
    public let entries: [HealthReportEntry]
    public var warningCount: Int { entries.count { $0.result.status == .warn } }
    public init(entries: [HealthReportEntry]) { self.entries = entries }
}
