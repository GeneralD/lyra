import Dependencies
import Domain
import Foundation
import Testing

@testable import HomebrewServiceProbe

/// The plist names `brew services` writes: the current `sh.brew.*` and the legacy `homebrew.mxcl.*`.
private let homebrewPlistNames = ["sh.brew.lyra.plist", "homebrew.mxcl.lyra.plist"]

@Suite("HomebrewServiceProbeImpl")
struct HomebrewServiceProbeImplTests {
    // MARK: - isRegistered

    @Suite("isRegistered")
    struct IsRegistered {
        @Test("is true when a brew services plist exists", arguments: homebrewPlistNames)
        func registered(plistName: String) throws {
            let directory = try makeLaunchAgentsDirectory(containing: [plistName])
            defer { try? FileManager.default.removeItem(atPath: directory) }

            #expect(HomebrewServiceProbeImpl(launchAgentsPath: directory).isRegistered)
        }

        @Test("is false when LaunchAgents is empty")
        func empty() throws {
            let directory = try makeLaunchAgentsDirectory(containing: [])
            defer { try? FileManager.default.removeItem(atPath: directory) }

            #expect(!HomebrewServiceProbeImpl(launchAgentsPath: directory).isRegistered)
        }

        @Test("is false when only lyra's own LaunchAgent exists")
        func ownPlistOnly() throws {
            let directory = try makeLaunchAgentsDirectory(containing: ["com.generald.lyra.plist"])
            defer { try? FileManager.default.removeItem(atPath: directory) }

            #expect(!HomebrewServiceProbeImpl(launchAgentsPath: directory).isRegistered)
        }

        @Test("is false when the LaunchAgents directory does not exist")
        func missingDirectory() {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("lyra-brew-probe-missing-\(UUID().uuidString)").path

            #expect(!HomebrewServiceProbeImpl(launchAgentsPath: directory).isRegistered)
        }
    }

    // MARK: - loadedLabel

    @Suite("loadedLabel")
    struct LoadedLabel {
        @Test("returns the current label when only it is loaded")
        func currentOnly() {
            let gateway = LoadedJobsGateway(loaded: ["sh.brew.lyra"])
            #expect(probe(gateway: gateway).loadedLabel == "sh.brew.lyra")
        }

        @Test("returns the legacy label when only it is loaded")
        func legacyOnly() {
            let gateway = LoadedJobsGateway(loaded: ["homebrew.mxcl.lyra"])
            #expect(probe(gateway: gateway).loadedLabel == "homebrew.mxcl.lyra")
            #expect(gateway.queried == ["sh.brew.lyra", "homebrew.mxcl.lyra"])
        }

        @Test("prefers the current label and stops asking once it is found")
        func currentWins() {
            let gateway = LoadedJobsGateway(loaded: ["sh.brew.lyra", "homebrew.mxcl.lyra"])
            #expect(probe(gateway: gateway).loadedLabel == "sh.brew.lyra")
            #expect(gateway.queried == ["sh.brew.lyra"])
        }

        @Test("returns nil when neither is loaded, having asked about both in order")
        func none() {
            let gateway = LoadedJobsGateway(loaded: [])
            #expect(probe(gateway: gateway).loadedLabel == nil)
            #expect(gateway.queried == ["sh.brew.lyra", "homebrew.mxcl.lyra"])
        }

        @Test("ignores a plist on disk: a registered but unloaded job is not loaded")
        func plistIsNotLoaded() throws {
            let directory = try makeLaunchAgentsDirectory(containing: homebrewPlistNames)
            defer { try? FileManager.default.removeItem(atPath: directory) }
            let gateway = LoadedJobsGateway(loaded: [])

            let impl = withDependencies {
                $0.processGateway = gateway
            } operation: {
                HomebrewServiceProbeImpl(launchAgentsPath: directory)
            }
            #expect(impl.isRegistered)
            #expect(impl.loadedLabel == nil)
        }
    }

    // MARK: - init

    @Test("the public init reads the user's LaunchAgents")
    func defaultPath() {
        let expected = NSString(string: "~/Library/LaunchAgents").expandingTildeInPath
        #expect(HomebrewServiceProbeImpl().launchAgentsPath == expected)
    }
}

// MARK: - Helpers

private func probe(gateway: LoadedJobsGateway) -> HomebrewServiceProbeImpl {
    withDependencies {
        $0.processGateway = gateway
    } operation: {
        HomebrewServiceProbeImpl()
    }
}

private func makeLaunchAgentsDirectory(containing plistNames: [String]) throws -> String {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("lyra-brew-probe-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    for name in plistNames {
        guard FileManager.default.createFile(atPath: "\(directory)/\(name)", contents: Data()) else {
            struct FileCreationError: Error {}
            throw FileCreationError()
        }
    }
    return directory
}

/// Answers `isLaunchdJobLoaded` from a fixed set and records each label it was asked about.
/// Only the probe's single-threaded, synchronous queries reach it, so no lock is needed.
private final class LoadedJobsGateway: ProcessGateway, @unchecked Sendable {
    let loaded: Set<String>
    private(set) var queried: [String] = []

    init(loaded: Set<String>) {
        self.loaded = loaded
    }

    func isLaunchdJobLoaded(label: String) -> Bool {
        queried.append(label)
        return loaded.contains(label)
    }

    func kickstartLaunchdJob(label: String, killRunning: Bool) -> Result<Int32, LaunchdKickstartFailure> {
        fatalError("unused")
    }

    var resourceSnapshot: ResourceSnapshot { fatalError("unused") }
    var overlayPIDs: [Int32] { fatalError("unused") }
    func spawnDaemon(executablePath: String) -> Int32? { fatalError("unused") }
    func sendSignal(_ pid: Int32, signal: Int32) -> Bool { fatalError("unused") }
    func isRunning(_ pid: Int32) -> Bool { fatalError("unused") }
    func acquireLock() -> Bool { fatalError("unused") }
    var isLocked: Bool { fatalError("unused") }
    func releaseLock() { fatalError("unused") }
    func runLaunchctl(_ arguments: [String]) -> Int32 { fatalError("unused") }
    func findExecutable(_ name: String) -> String? { fatalError("unused") }
    func run(executable: String, arguments: [String]) -> Int32 { fatalError("unused") }
    func runInteractiveShell(_ command: String) -> Int32 { fatalError("unused") }
    func runCapturingOutput(executable: String, arguments: [String]) -> String? { fatalError("unused") }
    func runStreaming(executable: String, arguments: [String]) -> AsyncStream<String> { fatalError("unused") }
    func runProcess(executable: String, arguments: [String], environment: [String: String]) async throws -> (
        status: Int32, stdout: String, stderr: String
    ) { fatalError("unused") }
}
