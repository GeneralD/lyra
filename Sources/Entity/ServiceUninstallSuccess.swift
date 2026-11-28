public enum ServiceUninstallSuccess: Sendable, Equatable {
    case uninstalled
    /// lyra's own registration was removed, but `brew services` still owns lyra's job: its plist
    /// is registered or launchd has it loaded (#382, #385).
    case uninstalledKeepingHomebrew
}
