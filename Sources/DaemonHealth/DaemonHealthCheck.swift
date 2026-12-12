import Domain
import Foundation

/// The `Daemon` line of `lyra healthcheck` (#377): whether the running daemon's main loop
/// is answering, read from the heartbeat it keeps in the second line of `lyra.pid` (#412).
///
/// The lateness now is how far the heartbeat is past its next wake-up: the time since it
/// was written, less the sleep's length. A main loop that is blocked right now writes no
/// heartbeat, so this grows until the line fails, at 10 s. From 2 s, either now or within
/// the heartbeat's last 60 s, the line warns. 2 s is the stall threshold of
/// `starvation.log` (#409) on purpose, so a warning here and a line there mean the same
/// lateness. A stall the daemon recovered from passes once it has left that 60 s window, with
/// the count and the worst since start in the detail.
public struct DaemonHealthCheck {
    /// The lateness, now or within the last 60 s, at and above which the line warns.
    let warnFrom = 2.0
    /// The lateness now at and above which the line fails.
    let failFrom = 10.0
    /// The pause between the two clock reads from which a lateness in the detail is marked as
    /// a floor. Under it the figure is off by less than a second, small against the 2 s the
    /// line warns from.
    let heldUpNoticeFrom = 1.0
    /// The contents of `lyra.pid` while a process holds its lock, `nil` while none does.
    private let lockContents: @Sendable () -> String?
    /// The uptime clock the daemon writes its heartbeat on, in seconds.
    private let uptime: @Sendable () -> Double
    private let codec = HeartbeatCodec()

    public init(lockContents: @escaping @Sendable () -> String?) {
        self.init(lockContents: lockContents, uptime: { ProcessInfo.processInfo.systemUptime })
    }

    init(lockContents: @escaping @Sendable () -> String?, uptime: @escaping @Sendable () -> Double) {
        self.lockContents = lockContents
        self.uptime = uptime
    }
}

extension DaemonHealthCheck: HealthCheckable {
    public var serviceName: String { "Daemon" }

    /// The lock file is read between two reads of the clock, so the heartbeat's age when the
    /// file was read lies between the ages the two give. When both give the same verdict, it
    /// holds whenever in between the file was read, so a pause of this process on either side
    /// can neither fail a daemon that answers nor pass one that stopped. When they differ,
    /// this process was held up across a limit, and the check tries once more.
    public func healthCheck() async -> HealthCheckResult {
        guard case .settled(let result) = bracketed else { return secondTry }
        return result
    }

    /// The try after one that straddled a limit: its verdict if this one settles, a skip if
    /// this process was held up across a limit again.
    private var secondTry: HealthCheckResult {
        switch bracketed {
        case .settled(let result): result
        case .straddled(let pid, let heldUp):
            HealthCheckResult(
                status: .skip, detail: "inconclusive, this check was held up \(seconds(heldUp))" + suffix(pid))
        }
    }

    /// One try: the clock, the lock file, and the clock again when there is a heartbeat to
    /// judge.
    private var bracketed: Bracketed {
        let before = uptime()
        return switch settledReading {
        case .notRunning:
            .settled(HealthCheckResult(status: .skip, detail: "not running"))
        case .noHeartbeat(let pid):
            .settled(HealthCheckResult(status: .skip, detail: "no heartbeat yet" + suffix(pid)))
        case .unreadable(let pid):
            .settled(HealthCheckResult(status: .skip, detail: "unreadable heartbeat" + suffix(pid)))
        case .beating(let pid, let heartbeat):
            judged(pid: pid, heartbeat: heartbeat, between: before, and: uptime())
        }
    }

    /// The verdict from the earlier clock read when the later one agrees with it, so the
    /// numbers in the detail never overstate the lateness. The file was read some time after
    /// that clock read, so they can understate it, and the detail says so once the pause
    /// between the reads is long enough to matter.
    private func judged(pid: Int, heartbeat: DaemonHeartbeat, between before: Double, and after: Double)
        -> Bracketed
    {
        let early = verdict(pid: pid, heartbeat: heartbeat, now: before, heldUp: after - before)
        let late = verdict(pid: pid, heartbeat: heartbeat, now: after)
        guard early.status == late.status else { return .straddled(pid: pid, heldUp: after - before) }
        return .settled(early)
    }

    /// The lock file's reading, taken once more when the first catches the daemon halfway
    /// through a write, so a torn line is never judged as a stall.
    private var settledReading: LockReading {
        let first = reading(lockContents())
        guard case .unreadable = first else { return first }
        return reading(lockContents())
    }

    private func reading(_ contents: String?) -> LockReading {
        guard let contents else { return .notRunning }
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let pid = lines.first.flatMap { Int32($0) }.flatMap { $0 > 0 ? Int($0) : nil }
        guard lines.count > 1, !lines[1].isEmpty else { return .noHeartbeat(pid: pid) }
        guard let pid, let heartbeat = codec.decoded(lines[1]) else { return .unreadable(pid: pid) }
        return .beating(pid: pid, heartbeat)
    }

    /// A heartbeat written after the clock was read is newer than `now`. Its age is negative,
    /// and so is its lateness, which is under every limit, so neither needs a clamp. A
    /// heartbeat that stopped changing ages from the clock all the same, so a blocked main
    /// loop still fails.
    private func verdict(pid: Int, heartbeat: DaemonHeartbeat, now: Double, heldUp: Double = 0)
        -> HealthCheckResult
    {
        let age = now - heartbeat.uptime
        let lateNow = age - heartbeat.interval
        let lateRecently = max(heartbeat.lag, heartbeat.worstRecentLag)
        let overdue = overdueDetail(pid: pid, age: age, late: lateNow, heldUp: heldUp)
        guard lateNow < failFrom else { return HealthCheckResult(status: .fail, detail: overdue) }
        guard lateNow < warnFrom else { return HealthCheckResult(status: .warn, detail: overdue) }
        guard lateRecently < warnFrom else {
            return HealthCheckResult(
                status: .warn, detail: "pid \(pid), main loop was \(seconds(lateRecently)) late in the last 60s")
        }
        return HealthCheckResult(status: .pass, detail: "pid \(pid), main loop on time (\(history(heartbeat)))")
    }

    /// The age and lateness as of the clock read before the lock file was read. Past
    /// `heldUpNoticeFrom` of pause between the two, they are a floor, and the pause is named.
    private func overdueDetail(pid: Int, age: Double, late: Double, heldUp: Double) -> String {
        guard heldUp >= heldUpNoticeFrom else {
            return "pid \(pid), main loop is \(seconds(late)) late (last heartbeat \(seconds(age)) ago)"
        }
        return
            "pid \(pid), main loop is at least \(seconds(late)) late (last heartbeat at least \(seconds(age)) ago), "
            + "this check was held up \(seconds(heldUp))"
    }

    private func history(_ heartbeat: DaemonHeartbeat) -> String {
        switch heartbeat.stalls {
        case 0: "no stalls since start"
        case 1: "1 stall since start, worst \(seconds(heartbeat.worstLagSinceStart))"
        default: "\(heartbeat.stalls) stalls since start, worst \(seconds(heartbeat.worstLagSinceStart))"
        }
    }

    private func suffix(_ pid: Int?) -> String {
        pid.map { " (pid \($0))" } ?? ""
    }

    /// One decimal, cut rather than rounded, so a lateness just under a limit never prints
    /// as the limit itself next to the lower verdict.
    private func seconds(_ value: Double) -> String {
        String(format: "%.1fs", (value * 10).rounded(.down) / 10)
    }
}

/// What `lyra.pid` said: no holder, a holder that has written no heartbeat yet, a heartbeat
/// that does not parse, or one that does.
private enum LockReading {
    case notRunning
    case noHeartbeat(pid: Int?)
    case unreadable(pid: Int?)
    case beating(pid: Int, DaemonHeartbeat)
}

/// One try's outcome: a verdict both clock reads agree on, or a lock read that a pause of
/// this process straddled across a limit.
private enum Bracketed {
    case settled(HealthCheckResult)
    case straddled(pid: Int, heldUp: Double)
}
