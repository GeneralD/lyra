import Dependencies
import Domain
import Files
import Foundation

public struct HomebrewServiceProbeImpl: Sendable {
    // Homebrew names the job `sh.brew.lyra` (`Service#plist_name`); releases before that
    // used `homebrew.mxcl.lyra`, which it still recognizes as `legacy_plist_name`.
    private let labels = ["sh.brew.lyra", "homebrew.mxcl.lyra"]
    let launchAgentsPath: String

    @Dependency(\.processGateway) private var gateway

    public init() {
        self.init(launchAgentsPath: "~/Library/LaunchAgents")
    }

    init(launchAgentsPath: String) {
        self.launchAgentsPath = NSString(string: launchAgentsPath).expandingTildeInPath
    }
}

extension HomebrewServiceProbeImpl: HomebrewServiceProbe {
    /// Looks each label up once: `lazy.compactMap(_:).first` would evaluate the hit twice
    /// and trap if `brew services stop` removed the plist in between.
    public var isRegistered: Bool {
        labels.contains { (try? launchAgentsFolder.file(named: "\($0).plist")) != nil }
    }

    public var loadedLabel: String? {
        labels.first { gateway.isLaunchdJobLoaded(label: $0) }
    }
}

extension HomebrewServiceProbeImpl {
    private var launchAgentsFolder: Folder {
        get throws { try Folder(path: launchAgentsPath) }
    }
}
