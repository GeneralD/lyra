import Dependencies
import DeveloperLog
import Domain

extension MainLoopStallLogKey: DependencyKey {
    /// The main-loop stall instance (#377): the general `FileDeveloperLog`, always on,
    /// writing `${XDG_CACHE_HOME:-~/.cache}/lyra/starvation.log`. There is no config
    /// toggle: a stall is rare (a healthy daemon writes nothing) and the record is only
    /// useful if it was already on when the stall happened.
    public static let liveValue: any Domain.DeveloperLog = FileDeveloperLog(
        enabled: true,
        path: FileDeveloperLog.resolvedPath(configured: nil, defaultFilename: "starvation.log"))
}
