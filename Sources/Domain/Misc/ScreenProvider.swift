import Dependencies

public protocol ScreenProvider: Sendable {
    var screens: [ScreenInfo] { get }
    var mainScreen: ScreenInfo? { get }
    /// Captures other apps' on-screen windows with a single WindowServer call.
    /// The call is synchronous IPC and blocks the calling thread for as long as
    /// WindowServer takes to answer, so take one snapshot per resolution and
    /// measure every screen against it (#376).
    func windowSnapshot() -> WindowSnapshot
    /// The same capture as `windowSnapshot()`, with the WindowServer call made off
    /// the main thread: when the machine is saturated the answer can take
    /// seconds, and the main thread keeps drawing meanwhile (#376).
    @MainActor func windowSnapshotInBackground() async -> WindowSnapshot
    /// How much of `screen`'s `frame` the snapshot's windows cover, summing their
    /// areas (overlapping windows count twice). Drives `.vacant` selection.
    func windowOccupancy(for screen: ScreenInfo, in snapshot: WindowSnapshot) -> Double
    /// How much of `screen`'s `visibleFrame` is covered by the union of the
    /// snapshot's windows (0…1). Unlike `windowOccupancy`, overlapping windows are
    /// not double-counted — used to decide whether rendering should pause because
    /// the screen is occluded (#355).
    func windowCoverage(for screen: ScreenInfo, in snapshot: WindowSnapshot) -> Double
}

public enum ScreenProviderKey: TestDependencyKey {
    public static let testValue: any ScreenProvider = UnimplementedScreenProvider()
}

extension DependencyValues {
    public var screenProvider: any ScreenProvider {
        get { self[ScreenProviderKey.self] }
        set { self[ScreenProviderKey.self] = newValue }
    }
}

private struct UnimplementedScreenProvider: ScreenProvider {
    var screens: [ScreenInfo] { [] }
    var mainScreen: ScreenInfo? { nil }
    func windowSnapshot() -> WindowSnapshot { WindowSnapshot(frames: []) }
    func windowSnapshotInBackground() async -> WindowSnapshot { WindowSnapshot(frames: []) }
    func windowOccupancy(for screen: ScreenInfo, in snapshot: WindowSnapshot) -> Double { 0 }
    func windowCoverage(for screen: ScreenInfo, in snapshot: WindowSnapshot) -> Double { 0 }
}
