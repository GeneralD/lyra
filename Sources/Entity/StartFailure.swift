public enum StartFailure: Error, Sendable, Equatable {
    case alreadyRunning
    case daemonExitedImmediately
    case spawnFailed(detail: String)
    case stopFailed
    /// The daemon belongs to launchd (a loaded brew services job), and asking launchd to
    /// start it failed (#385).
    case kickstartFailed(LaunchdKickstartFailure)
}
