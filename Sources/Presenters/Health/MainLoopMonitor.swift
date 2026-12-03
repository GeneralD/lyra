import Dependencies
import Domain
import Foundation

/// Watches the daemon's main actor for starvation (#377). A loop on the main actor
/// sleeps 2 s at a time; how late it wakes is how long the main actor could not run.
/// A stall (2 s or more late) gets a line in `mainLoopStallLog` (`starvation.log`),
/// throttled by `MainLoopWatch`. On start and at every wake-up, the monitor also publishes
/// a heartbeat to `daemonHeartbeatWriter` (#412), which the live writer puts in `lyra.pid`.
/// It runs while either output is on, and feeds only the ones that are.
///
/// Two clocks, on purpose: the sleep runs on the injected `continuousClock`, and the
/// lateness is measured on `probe.uptime`. A `TestClock` ends a sleep exactly at its
/// deadline, so wrapping the sleep in `clock.measure` would always return 2 s and a test
/// could never make a wake-up late; with uptime as a separate seam, it can. Uptime does
/// not count system sleep, so waking the Mac is not a stall.
///
/// The display link is not read: it stops by design under occlusion pause (#355) and
/// when the screen sleeps, which looks the same as starvation. This loop keeps waking at
/// 0.5 Hz through both.
///
/// Tests inject `RecordingClock(TestClock())` and move it one sleep at a time. An
/// `ImmediateClock` would turn this loop into a spin on the main actor (#400).
@MainActor
public final class MainLoopMonitor {
    @Dependency(\.continuousClock) private var clock
    @Dependency(\.mainLoopStallLog) private var stallLog
    @Dependency(\.daemonHeartbeatWriter) private var heartbeatWriter
    @Dependency(\.date) private var date
    private let probe: MainLoopProbe
    private let timeZone: TimeZone
    /// How long each sleep is, in seconds.
    private let period = 2.0
    private var watch = MainLoopWatch()
    private var task: Task<Void, Never>?

    public convenience init() {
        // Autoupdating, so a daemon that stays up while the Mac changes time zone writes
        // the new local time instead of the one it started with.
        self.init(probe: MainLoopProbe(), timeZone: .autoupdatingCurrent)
    }

    init(probe: MainLoopProbe, timeZone: TimeZone) {
        self.probe = probe
        self.timeZone = timeZone
    }

    /// Whether the watch loop is running.
    var isRunning: Bool { task != nil }

    /// Starts the watch and publishes the first heartbeat, unless the watch is already
    /// running or both the stall log and the heartbeat writer are disabled. Both keys'
    /// test values are disabled, so with the default dependencies nothing starts.
    public func start() {
        guard task == nil, stallLog.isEnabled || heartbeatWriter.isEnabled else { return }
        // The first baseline is read here, not in the task: a main actor blocked between
        // this return and the task's first turn is a stall too, and a baseline read on
        // that turn would start after it.
        let started = probe.uptime()
        // A reader finds a heartbeat from the start, not only after the first 2 s.
        publish(lag: 0, at: started)
        task = Task { @MainActor [weak self, clock, probe, period] in
            // Carried from one wake-up to the next; read again after each observation, so
            // the time spent writing a line is not counted against the next wake-up.
            var before = started
            while !Task.isCancelled {
                guard (try? await clock.sleep(for: .seconds(period))) != nil, !Task.isCancelled else { return }
                let now = probe.uptime()
                guard let self else { return }
                self.observe(lag: max(0, now - before - period), at: now)
                before = probe.uptime()
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }

    private func observe(lag: Double, at now: Double) {
        let stall = watch.observe(lag: lag, at: now)
        publish(lag: lag, at: now)
        // The line's context is read only for a log that writes it.
        guard let stall, stallLog.isEnabled else { return }
        let line = MainLoopStallLine(
            date: date.now,
            timeZone: timeZone,
            stall: stall,
            limit: watch.threshold,
            loadAverages: probe.loadAverages(),
            coreCount: probe.coreCount(),
            mainThreadPriority: probe.mainThreadPriority(),
            processID: probe.processID())
        stallLog.record(line.text)
    }

    /// Hands the writer this wake-up and the watch's figures so far.
    private func publish(lag: Double, at uptime: Double) {
        guard heartbeatWriter.isEnabled else { return }
        heartbeatWriter.publish(
            DaemonHeartbeat(
                uptime: uptime, interval: period, lag: lag, worstRecentLag: watch.worstRecentLag, stalls: watch.stalls,
                worstLagSinceStart: watch.worstLagSinceStart))
    }
}
