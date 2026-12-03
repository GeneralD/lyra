/// One heartbeat of the daemon's main loop (#412): when it was taken and how late the main
/// actor has been waking. The daemon writes one after `lyra.pid`'s pid line on start and at
/// every wake-up of the main-loop watch, so a reader can tell a daemon that runs from one
/// whose main thread is stuck. All times are in seconds.
public struct DaemonHeartbeat: Sendable, Equatable {
    /// `ProcessInfo.systemUptime` when the heartbeat was taken.
    public let uptime: Double
    /// How often a heartbeat is written.
    public let interval: Double
    /// How late this wake-up was; 0 for the heartbeat written on start.
    public let lag: Double
    /// The worst lag of the last 60 seconds.
    public let worstRecentLag: Double
    /// Stalls since the watch started.
    public let stalls: Int
    /// The worst lag since the watch started.
    public let worstLagSinceStart: Double

    public init(
        uptime: Double, interval: Double, lag: Double, worstRecentLag: Double, stalls: Int,
        worstLagSinceStart: Double
    ) {
        self.uptime = uptime
        self.interval = interval
        self.lag = lag
        self.worstRecentLag = worstRecentLag
        self.stalls = stalls
        self.worstLagSinceStart = worstLagSinceStart
    }
}
