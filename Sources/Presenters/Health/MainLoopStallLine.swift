import Foundation

/// One line of `starvation.log` (#377). Facts only, no guessed cause:
///
/// ```text
/// 2026-12-03T04:12:55+09:00 main loop was 21.9s late (limit 2.0s) | load 134.2/129.8/101.1 on 10 cores | main-thread priority 31 | pid 1637 | 3 suppressed since last line
/// ```
///
/// The last part appears only when the throttle held stalls back. Numbers are
/// written with `String(format:)`, which ignores the user's locale, so the decimal
/// separator is always a dot and a script can read the file on any machine.
struct MainLoopStallLine: Sendable {
    let date: Date
    let timeZone: TimeZone
    let stall: MainLoopStall
    let limit: Double
    let loadAverages: [Double]?
    let coreCount: Int
    let mainThreadPriority: Int?
    let processID: Int32

    var text: String {
        let facts = [
            "\(timestamp) main loop was \(seconds(stall.lag)) late (limit \(seconds(limit)))",
            "load \(load) on \(coreCount) cores",
            "main-thread priority \(mainThreadPriority.map(String.init) ?? "unknown")",
            "pid \(processID)",
        ]
        let throttled = stall.suppressed > 0 ? ["\(stall.suppressed) suppressed since last line"] : []
        return (facts + throttled).joined(separator: " | ")
    }

    private var timestamp: String {
        date.formatted(Date.ISO8601FormatStyle(timeSeparator: .colon, timeZoneSeparator: .colon, timeZone: timeZone))
    }

    private var load: String {
        loadAverages.map { $0.map { String(format: "%.1f", $0) }.joined(separator: "/") } ?? "unknown"
    }

    private func seconds(_ value: Double) -> String {
        String(format: "%.1fs", value)
    }
}
