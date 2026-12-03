import Dependencies

/// A write-only developer/diagnostic sink. A caller builds a human-readable block
/// and hands it here; the live implementation appends it to a file, and does nothing
/// when the sink is disabled. This is a *general* contract (StandardOutput family — an
/// output sink, never a DataStore: nothing reads it back as domain data); each purpose
/// gets its own DI instance rather than one shared log, and that instance decides how
/// it is turned on — a config toggle (`lyricsResolutionLog`) or always on in the daemon
/// (`mainLoopStallLog`).
public protocol DeveloperLog: Sendable {
    /// Whether the sink is turned on. Callers gate the (cheap) trace-string building
    /// on this so a disabled sink costs nothing on the hot path.
    var isEnabled: Bool { get }
    /// Append one block. No-op when disabled.
    func record(_ text: String)
}

/// The lyrics-resolution decision-trace instance (#331). A general `DeveloperLog`,
/// wired to the `[developer] lyrics_resolution` toggle; a future trace (e.g. wallpaper
/// resolution) adds its own key rather than sharing this one.
public enum LyricsResolutionLogKey: TestDependencyKey {
    /// Disabled by default so tests neither build nor emit traces unless they
    /// override `$0.lyricsResolutionLog` explicitly.
    public static let testValue: any DeveloperLog = DisabledDeveloperLog()
}

extension DependencyValues {
    public var lyricsResolutionLog: any DeveloperLog {
        get { self[LyricsResolutionLogKey.self] }
        set { self[LyricsResolutionLogKey.self] = newValue }
    }
}

/// The main-loop stall instance (#377): a line when the daemon's main actor stalls (the
/// first at once, then at most one a minute), written to `starvation.log`. Always on in the daemon, with no config toggle, so the
/// record is there when lyra next stops drawing.
public enum MainLoopStallLogKey: TestDependencyKey {
    /// Disabled by default. With the heartbeat writer's test value, also disabled, it
    /// keeps the main-loop watch from starting in tests that override neither (#412).
    public static let testValue: any DeveloperLog = DisabledDeveloperLog()
}

extension DependencyValues {
    public var mainLoopStallLog: any DeveloperLog {
        get { self[MainLoopStallLogKey.self] }
        set { self[MainLoopStallLogKey.self] = newValue }
    }
}

private struct DisabledDeveloperLog: DeveloperLog {
    var isEnabled: Bool { false }
    func record(_ text: String) {}
}
