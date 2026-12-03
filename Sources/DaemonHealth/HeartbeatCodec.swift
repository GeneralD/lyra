import Domain
import Foundation

/// The text form of a `DaemonHeartbeat` in `lyra.pid` (#412): one fixed-width line of 57
/// bytes, newline included.
///
/// ```text
/// v1 <uptime> <interval> <lag> <worst60> <stalls> <worstSinceStart>
/// v1 0000172864.361 02.00 0000.012 0000.250 00003 0021.940
/// ```
///
/// Each field is cut to its width's range (0 to the largest value it can print), so the
/// line never changes length and a value too large to fit reads as the largest. `v1` is
/// the format's version: a reader turns down a version it does not know, and any line that
/// does not parse, rather than guess.
struct HeartbeatCodec {
    private let version = "v1"

    /// The line for `heartbeat`, newline included.
    func encoded(_ heartbeat: DaemonHeartbeat) -> String {
        let fields = [
            version,
            String(format: "%014.3f", clamped(heartbeat.uptime, to: 9_999_999_999.999)),
            String(format: "%05.2f", clamped(heartbeat.interval, to: 99.99)),
            String(format: "%08.3f", clamped(heartbeat.lag, to: 9_999.999)),
            String(format: "%08.3f", clamped(heartbeat.worstRecentLag, to: 9_999.999)),
            String(format: "%05d", min(max(heartbeat.stalls, 0), 99_999)),
            String(format: "%08.3f", clamped(heartbeat.worstLagSinceStart, to: 9_999.999)),
        ]
        return fields.joined(separator: " ") + "\n"
    }

    /// The heartbeat in `line`, with or without its newline, or `nil` when the line is of
    /// another version, misses a field, or holds a value that is not a finite number of
    /// zero or more.
    func decoded(_ line: String) -> DaemonHeartbeat? {
        let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count == 7, fields[0] == version else { return nil }
        let times = [1, 2, 3, 4, 6].compactMap { Double(fields[$0]) }.filter { $0.isFinite && $0 >= 0 }
        guard times.count == 5, let stalls = Int(fields[5]), stalls >= 0 else { return nil }
        return DaemonHeartbeat(
            uptime: times[0], interval: times[1], lag: times[2], worstRecentLag: times[3], stalls: stalls,
            worstLagSinceStart: times[4])
    }

    /// `value` within 0 and `upper`; not a number counts as 0, so the field keeps its width.
    private func clamped(_ value: Double, to upper: Double) -> Double {
        value.isNaN ? 0 : min(max(value, 0), upper)
    }
}
