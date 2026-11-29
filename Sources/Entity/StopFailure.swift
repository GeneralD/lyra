public enum StopFailure: Error, Sendable, Equatable {
    case lockReleaseTimedOut
    /// A brew services job is loaded in launchd. Its `KeepAlive` starts the daemon again the
    /// moment it dies, so stopping it from here cannot hold (#385). Only
    /// `brew services stop lyra` can.
    case managedByHomebrew
}
