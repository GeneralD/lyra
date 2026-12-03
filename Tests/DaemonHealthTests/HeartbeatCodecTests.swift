import Domain
import Testing

@testable import DaemonHealth

@Suite("HeartbeatCodec")
struct HeartbeatCodecTests {
    private let codec = HeartbeatCodec()
    /// The example in #412.
    private let example = DaemonHeartbeat(
        uptime: 172_864.361, interval: 2, lag: 0.012, worstRecentLag: 0.25, stalls: 3, worstLagSinceStart: 21.94)
    private let exampleLine = "v1 0000172864.361 02.00 0000.012 0000.250 00003 0021.940\n"

    @Test("a heartbeat is written as the fixed-width v1 line of #412")
    func encodesExample() {
        #expect(codec.encoded(example) == exampleLine)
    }

    @Test("the line reads back as the heartbeat it was written from, with or without its newline")
    func roundTrips() {
        #expect(codec.decoded(codec.encoded(example)) == example)
        #expect(codec.decoded(String(exampleLine.dropLast())) == example)
    }

    @Test(
        "every line is 57 bytes, newline included, however large, small or broken the values are",
        arguments: [
            DaemonHeartbeat(uptime: 0, interval: 0, lag: 0, worstRecentLag: 0, stalls: 0, worstLagSinceStart: 0),
            DaemonHeartbeat(
                uptime: 1e15, interval: 1e3, lag: 1e6, worstRecentLag: 1e6, stalls: 10_000_000, worstLagSinceStart: 1e6),
            DaemonHeartbeat(
                uptime: -1, interval: -2, lag: -0.0, worstRecentLag: -.infinity, stalls: -5, worstLagSinceStart: .nan),
            DaemonHeartbeat(
                uptime: 9_999_999_999.9996, interval: 99.996, lag: 9_999.9996, worstRecentLag: .infinity,
                stalls: 99_999, worstLagSinceStart: 9_999.9994),
        ])
    func lineLengthIsFixed(_ heartbeat: DaemonHeartbeat) {
        let line = codec.encoded(heartbeat)
        #expect(line.utf8.count == 57)
        #expect(line.hasSuffix("\n"))
    }

    @Test("a value past its field's width is written as the largest the field holds")
    func clampsAbove() {
        let heartbeat = DaemonHeartbeat(
            uptime: 1e15, interval: 150, lag: .infinity, worstRecentLag: 10_000, stalls: 10_000_000,
            worstLagSinceStart: 9_999.9996)

        #expect(codec.encoded(heartbeat) == "v1 9999999999.999 99.99 9999.999 9999.999 99999 9999.999\n")
    }

    @Test("a negative value or not a number is written as zero")
    func clampsBelow() {
        let heartbeat = DaemonHeartbeat(
            uptime: -1, interval: .nan, lag: -0.0, worstRecentLag: -.infinity, stalls: -5, worstLagSinceStart: -3)

        #expect(codec.encoded(heartbeat) == "v1 0000000000.000 00.00 0000.000 0000.000 00000 0000.000\n")
    }

    @Test(
        "a line of another version, with a field missing or extra, or with a value that is not a finite number of zero or more, reads as nothing",
        arguments: [
            "",
            "v2 0000172864.361 02.00 0000.012 0000.250 00003 0021.940",
            "0000172864.361 02.00 0000.012 0000.250 00003 0021.940",
            "v1 0000172864.361 02.00 0000.012 0000.250 00003",
            "v1 0000172864.361 02.00 0000.012 0000.250 00003 0021.940 0021.940",
            "v1 nan 02.00 0000.012 0000.250 00003 0021.940",
            "v1 0000172864.361 inf 0000.012 0000.250 00003 0021.940",
            "v1 0000172864.361 02.00 -000.012 0000.250 00003 0021.940",
            "v1 0000172864.361 02.00 0000.012 abcd.efg 00003 0021.940",
            "v1 0000172864.361 02.00 0000.012 0000.250 -0003 0021.940",
            "v1 0000172864.361 02.00 0000.012 0000.250 3.000 0021.940",
            "v1 0000172864.361 02.00 0000.012 0000.250 00003 -021.940",
            "4242",
        ])
    func rejectsUnreadable(_ line: String) {
        #expect(codec.decoded(line) == nil)
    }
}
