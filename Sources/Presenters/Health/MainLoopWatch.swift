/// Decides which wake-ups of the main-loop timer are stalls and which stalls get a
/// line in `starvation.log` (#377). Pure: it is fed `(lag, now)` pairs and knows
/// nothing of clocks, so a test drives it with a table of numbers.
///
/// - A wake-up at least `threshold` seconds late is a stall.
/// - The first stall gets a line at once. After that, a stall gets a line only when
///   `window` seconds have passed since the last line; the stalls in between are
///   counted and reported on the next line, if a later stall writes one, so a long
///   starvation writes about one line a minute instead of one every wake-up.
/// - It also keeps the worst lag of the last `window` seconds and, since start, the
///   number of stalls and the worst lag, for anything that reports the daemon's
///   health later.
struct MainLoopWatch: Sendable {
    /// How late a wake-up must be to count as a stall, in seconds.
    let threshold: Double
    /// How long the line throttle and `worstRecentLag` look back, in seconds.
    let window: Double

    /// Stalls seen since start.
    private(set) var stalls = 0
    /// The worst lag seen since start, stall or not.
    private(set) var worstLagSinceStart = 0.0

    /// Late wake-ups (lag above zero) within the last `window` seconds.
    private var recent: [Sample] = []
    /// When the last line was written, or `nil` before the first.
    private var lastLineAt: Double?
    /// Stalls since the last line that got no line of their own.
    private var suppressed = 0

    init(threshold: Double = 2.0, window: Double = 60) {
        self.threshold = threshold
        self.window = window
    }

    /// The worst lag within the last `window` seconds, as of the latest `observe`.
    var worstRecentLag: Double { recent.map(\.lag).max() ?? 0 }

    /// Takes one wake-up: `lag` seconds late, observed at `now` (seconds on the uptime
    /// clock). Returns the stall to write a line for, or `nil` when there is nothing to
    /// write — not a stall, or a stall the throttle holds back.
    mutating func observe(lag: Double, at now: Double) -> MainLoopStall? {
        recent = recent.filter { $0.at > now - window } + (lag > 0 ? [Sample(at: now, lag: lag)] : [])
        worstLagSinceStart = max(worstLagSinceStart, lag)
        guard lag >= threshold else { return nil }
        stalls += 1
        let due = lastLineAt.map { now - $0 >= window } ?? true
        let stall = due ? MainLoopStall(lag: lag, suppressed: suppressed) : nil
        suppressed = due ? 0 : suppressed + 1
        lastLineAt = due ? now : lastLineAt
        return stall
    }
}

/// A stall that gets a line: how late the wake-up was, and how many stalls since the
/// previous line were held back by the throttle.
struct MainLoopStall: Equatable, Sendable {
    let lag: Double
    let suppressed: Int
}

private struct Sample: Sendable {
    let at: Double
    let lag: Double
}
