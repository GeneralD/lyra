import ConfigDataSource
import Dependencies
import Domain
import Files
import Foundation
import Testing
import os

@testable import LyricsDataSource

@Suite("CustomScriptLyricsDataSourceImpl")
struct CustomScriptLyricsDataSourceImplTests {
    @Test("successful script output returns a LyricsResult with track_name/artist_name/plain_lyrics")
    func successfulOutput() async {
        let dataSource = makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "/path/to/script.py"],
            processRunner: { _, _, _, _ in
                (status: 0, stdout: #"{"track_name": "Song", "artist_name": "Artist", "plain_lyrics": "La la la"}"#, stderr: "")
            }
        )
        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(result?.trackName == "Song")
        #expect(result?.artistName == "Artist")
        #expect(result?.plainLyrics == "La la la")
    }

    @Test("non-zero exit code returns nil")
    func nonZeroExitReturnsNil() async {
        let dataSource = makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "/path/to/script.py"],
            processRunner: { _, _, _, _ in
                (status: 1, stdout: "", stderr: "not found")
            }
        )
        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(result == nil)
    }

    @Test("unparseable JSON returns nil")
    func unparseableJSONReturnsNil() async {
        let dataSource = makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "/path/to/script.py"],
            processRunner: { _, _, _, _ in
                (status: 0, stdout: "not json", stderr: "")
            }
        )
        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(result == nil)
    }

    @Test("missing plain_lyrics returns nil")
    func missingPlainLyricsReturnsNil() async {
        let dataSource = makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "/path/to/script.py"],
            processRunner: { _, _, _, _ in
                (status: 0, stdout: #"{"track_name": "Song", "artist_name": "Artist"}"#, stderr: "")
            }
        )
        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(result == nil)
    }

    @Test("empty plain_lyrics returns nil")
    func emptyPlainLyricsReturnsNil() async {
        let dataSource = makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "/path/to/script.py"],
            processRunner: { _, _, _, _ in
                (status: 0, stdout: #"{"track_name": "Song", "artist_name": "Artist", "plain_lyrics": ""}"#, stderr: "")
            }
        )
        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(result == nil)
    }

    @Test("missing track_name returns nil even with non-empty plain_lyrics")
    func missingTrackNameReturnsNil() async {
        let dataSource = makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "/path/to/script.py"],
            processRunner: { _, _, _, _ in
                (status: 0, stdout: #"{"artist_name": "Artist", "plain_lyrics": "La la la"}"#, stderr: "")
            }
        )
        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(result == nil)
    }

    @Test("empty track_name returns nil even with non-empty plain_lyrics")
    func emptyTrackNameReturnsNil() async {
        let dataSource = makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "/path/to/script.py"],
            processRunner: { _, _, _, _ in
                (status: 0, stdout: #"{"track_name": "", "artist_name": "Artist", "plain_lyrics": "La la la"}"#, stderr: "")
            }
        )
        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(result == nil)
    }

    @Test("non-absolute executable path returns nil without invoking processRunner")
    func relativeExecutablePathReturnsNil() async {
        let dataSource = makeDataSource(
            fallbackCommand: ["python3", "/path/to/script.py"],
            processRunner: { _, _, _, _ in
                Issue.record("processRunner must not be invoked for a non-absolute executable path")
                return (status: 0, stdout: "", stderr: "")
            }
        )
        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(result == nil)
    }

    @Test("empty fallback_command returns nil without invoking processRunner")
    func emptyFallbackCommandReturnsNilWithoutRunning() async {
        let dataSource = makeDataSource(
            fallbackCommand: [],
            processRunner: { _, _, _, _ in
                Issue.record("processRunner must not be invoked when fallback_command is empty")
                return (status: 0, stdout: "", stderr: "")
            }
        )
        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(result == nil)
    }

    @Test("arguments append title and artist after the configured argv, env vars carry config/cache dirs on top of the parent environment")
    func argumentsAndEnvironment() async {
        let captured = CapturedInvocation()
        let dataSource = makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "/path/to/script.py", "--flag"],
            timeoutMs: 1234,
            configDir: "/my/config",
            processRunner: { executable, arguments, environment, timeoutMs in
                await captured.record(executable: executable, arguments: arguments, environment: environment, timeoutMs: timeoutMs)
                return (status: 0, stdout: #"{"plain_lyrics": "x"}"#, stderr: "")
            }
        )
        _ = await dataSource.get(title: "My Title", artist: "My Artist", duration: nil)

        let executable = await captured.executable
        let arguments = await captured.arguments
        let environment = await captured.environment
        let timeoutMs = await captured.timeoutMs
        #expect(executable == "/usr/bin/python3")
        #expect(arguments == ["/path/to/script.py", "--flag", "My Title", "My Artist"])
        #expect(environment?["LYRA_CONFIG_DIR"] == "/my/config")
        #expect(environment?["LYRA_CACHE_DIR"] == CustomScriptLyricsDataSourceImpl.resolvedCacheDir())
        // The lyra-specific keys are merged ON TOP of the full parent environment
        // (not a replacement) — assert a well-known parent var survives alongside them,
        // rather than asserting the dictionary equals exactly the two lyra keys.
        #expect(environment?["PATH"] == ProcessInfo.processInfo.environment["PATH"])
        #expect((environment?.count ?? 0) > 2)
        #expect(timeoutMs == 1234)
    }

    @Test("LYRA_CONFIG_DIR follows the load() result's configDir, not the on-disk candidate (last-good fallback)")
    func configDirFollowsLoadResult() async {
        let captured = CapturedInvocation()
        // load() serves a last-good config that lived under /retained while the
        // current on-disk candidate would resolve to /current — the env var and
        // placeholder expansion must follow the directory the served config
        // actually came from.
        let dataSource = withDependencies {
            $0.configDataSource = StubConfigDataSource(
                fallbackCommand: ["$LYRA_CONFIG_DIR/fetch.sh"],
                configDir: "/current",
                loadedConfigDir: "/retained")
        } operation: {
            CustomScriptLyricsDataSourceImpl(processRunner: { executable, arguments, environment, timeoutMs in
                await captured.record(
                    executable: executable, arguments: arguments, environment: environment, timeoutMs: timeoutMs)
                return (status: 0, stdout: #"{"track_name": "T", "plain_lyrics": "x"}"#, stderr: "")
            })
        }
        _ = await dataSource.get(title: "Song", artist: "Artist", duration: nil)

        #expect(await captured.executable == "/retained/fetch.sh")
        #expect(await captured.environment?["LYRA_CONFIG_DIR"] == "/retained")
    }

    @Test("$LYRA_CONFIG_DIR / ${LYRA_CACHE_DIR} placeholders expand in fallback_command elements")
    func placeholdersExpandInFallbackCommand() async {
        let captured = CapturedInvocation()
        let dataSource = makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "$LYRA_CONFIG_DIR/scripts/fetch.py", "${LYRA_CACHE_DIR}/state"],
            configDir: "/config/lyra",
            processRunner: { executable, arguments, environment, timeoutMs in
                await captured.record(executable: executable, arguments: arguments, environment: environment, timeoutMs: timeoutMs)
                return (status: 0, stdout: #"{"track_name": "Song", "plain_lyrics": "La"}"#, stderr: "")
            }
        )
        _ = await dataSource.get(title: "Song", artist: "Artist", duration: nil)

        let executable = await captured.executable
        let arguments = await captured.arguments
        let cacheDir = CustomScriptLyricsDataSourceImpl.resolvedCacheDir()
        #expect(executable == "/usr/bin/python3")
        #expect(arguments == ["/config/lyra/scripts/fetch.py", "\(cacheDir)/state", "Song", "Artist"])
    }

    @Test("placeholder-led executable expands before the absolute-path guard and runs")
    func placeholderExecutablePassesAbsolutePathGuard() async {
        let captured = CapturedInvocation()
        let dataSource = makeDataSource(
            fallbackCommand: ["$LYRA_CONFIG_DIR/scripts/fetch.sh"],
            configDir: "/config/lyra",
            processRunner: { executable, arguments, environment, timeoutMs in
                await captured.record(executable: executable, arguments: arguments, environment: environment, timeoutMs: timeoutMs)
                return (status: 0, stdout: #"{"track_name": "Song", "plain_lyrics": "La"}"#, stderr: "")
            }
        )
        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(result != nil)
        let executable = await captured.executable
        #expect(executable == "/config/lyra/scripts/fetch.sh")
    }

    @Test("search always returns nil — Tier C has no fuzzy-search endpoint")
    func searchReturnsNil() async {
        let dataSource = makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "/path/to/script.py"],
            processRunner: { _, _, _, _ in (status: 0, stdout: "", stderr: "") }
        )
        let result = await dataSource.search(query: "anything")
        #expect(result == nil)
    }

    // MARK: - Live processRunner wiring
    //
    // The subprocess machinery (real clock, blocking drain, SIGTERM→SIGKILL timeout)
    // moved to `ProcessExecutor` + `DarwinGateway.runProcess` (#340), each tested there
    // deterministically. What remains to verify HERE is that the no-arg init's live
    // `processRunner` closure resolves the config command and hands it to the injected
    // `ProcessExecutor` — proven with a spy, no real subprocess and no timing oracle.

    @Test("the no-argument init wires config's fallback_command/timeout into the injected ProcessExecutor")
    func initWiresConfigIntoProcessExecutor() async throws {
        let spy = SpyProcessExecutor(result: (status: 0, stdout: "not json", stderr: ""))
        let dataSource = withDependencies {
            $0.configDataSource = StubConfigDataSource(fallbackCommand: ["/bin/echo", "unused"], timeoutMs: 5000)
            $0.processExecutor = spy
        } operation: {
            CustomScriptLyricsDataSourceImpl()
        }

        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)

        // echo's non-JSON output fails validation, so get() returns nil …
        #expect(result == nil)
        // … but the spy proves init()/resolvedCacheDir()/the closure resolved the command,
        // appended title+artist, and forwarded the configured timeout.
        #expect(await spy.lastCall?.executable == "/bin/echo")
        #expect(await spy.lastCall?.arguments == ["unused", "Song", "Artist"])
        #expect(await spy.lastCall?.timeoutMs == 5000)
    }

    @Test("search(trackName:) returns nil — the script contract has no search endpoint")
    func searchTrackNameReturnsNil() async {
        let dataSource = CustomScriptLyricsDataSourceImpl(processRunner: { _, _, _, _ in
            (status: 0, stdout: "", stderr: "")
        })
        #expect(await dataSource.search(trackName: "Song") == nil)
    }

    @Test("search(query:) returns nil — the script contract has no search endpoint")
    func searchQueryReturnsNil() async {
        let dataSource = CustomScriptLyricsDataSourceImpl(processRunner: { _, _, _, _ in
            (status: 0, stdout: "", stderr: "")
        })
        #expect(await dataSource.search(query: "Song") == nil)
    }

    // MARK: - Config hot reload (#41)
    //
    // get() must read fallback_command/timeout_ms from configDataSource on EVERY call,
    // never capture them once at init — otherwise an edited [lyrics] section would only
    // take effect after a daemon restart. Proven with a REAL disk-backed ConfigDataSourceImpl
    // (not a stub) so the config file is rewritten between two get() calls on the SAME
    // long-lived DataSource instance.
    @Test("get() re-reads fallback_command/timeout_ms from config on every call, not just at init")
    func reReadsConfigOnEveryCall() async throws {
        let xdgConfig = try Folder.temporary.createSubfolder(named: UUID().uuidString)
        defer { try? xdgConfig.delete() }
        let lyraDir = try xdgConfig.createSubfolder(named: "lyra")
        let configFile = try lyraDir.createFile(named: "config.toml")
        try configFile.write(
            """
            [lyrics]
            fallback_command = ["/usr/bin/scriptA"]
            timeout_ms = 1000
            """)

        let captured = CapturedInvocation()
        let dataSource = withDependencies {
            $0.configDataSource = ConfigDataSourceImpl(configHome: xdgConfig.path)
        } operation: {
            CustomScriptLyricsDataSourceImpl(processRunner: { executable, arguments, environment, timeoutMs in
                await captured.record(executable: executable, arguments: arguments, environment: environment, timeoutMs: timeoutMs)
                return (status: 0, stdout: #"{"track_name": "T", "plain_lyrics": "L"}"#, stderr: "")
            })
        }

        _ = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(await captured.executable == "/usr/bin/scriptA")
        #expect(await captured.timeoutMs == 1000)

        // Rewrite the config on disk — no new DataSource instance, no restart.
        try configFile.write(
            """
            [lyrics]
            fallback_command = ["/usr/bin/scriptB"]
            timeout_ms = 2000
            """)

        _ = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(await captured.executable == "/usr/bin/scriptB")
        #expect(await captured.timeoutMs == 2000)
    }

    // While a rejected edit (broken required structure) sits on disk, `reload()`
    // keeps the previous style — and the per-call config read here must keep the
    // previous [lyrics] values too, not silently disable the Tier C fallback until
    // the user fixes the file (#337 review).
    @Test("get() keeps the last accepted fallback_command while an invalid config sits on disk")
    func keepsFallbackAcrossRejectedEdit() async throws {
        let xdgConfig = try Folder.temporary.createSubfolder(named: UUID().uuidString)
        defer { try? xdgConfig.delete() }
        let lyraDir = try xdgConfig.createSubfolder(named: "lyra")
        let configFile = try lyraDir.createFile(named: "config.toml")
        try configFile.write(
            """
            [lyrics]
            fallback_command = ["/usr/bin/scriptA"]
            """)

        let captured = CapturedInvocation()
        let dataSource = withDependencies {
            $0.configDataSource = ConfigDataSourceImpl(configHome: xdgConfig.path)
        } operation: {
            CustomScriptLyricsDataSourceImpl(processRunner: { executable, arguments, environment, timeoutMs in
                await captured.record(executable: executable, arguments: arguments, environment: environment, timeoutMs: timeoutMs)
                return (status: 0, stdout: #"{"track_name": "T", "plain_lyrics": "L"}"#, stderr: "")
            })
        }

        let primed = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(primed != nil)

        // A broken required structure lands on disk: reload() rejects it and keeps
        // the previous config in effect — the fallback must keep running too.
        try configFile.write("wallpaper = [")

        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(result != nil)
        #expect(await captured.executable == "/usr/bin/scriptA")
    }
}

@Suite("CustomScriptLyricsDataSourceImpl multiple results")
struct CustomScriptMultiResultTests {
    private func all(_ stdout: String, status: Int32 = 0) async -> [LabeledLyricsResult] {
        await makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "/path/to/script.py"],
            processRunner: { _, _, _, _ in (status: status, stdout: stdout, stderr: "") }
        ).getAll(title: "Song", artist: "Artist", duration: nil)
    }

    @Test("a results array yields every entry in the script's own order, with labels")
    func resultsArrayInOrder() async {
        let entries = await all(
            #"{"results": [{"track_name": "Song", "artist_name": "A", "plain_lyrics": "one", "label": "First"}, {"track_name": "Song (Live)", "plain_lyrics": "two", "label": "Second"}]}"#
        )
        #expect(entries.map(\.result.plainLyrics) == ["one", "two"])
        #expect(entries.map(\.label) == ["First", "Second"])
        #expect(entries.map(\.result.trackName) == ["Song", "Song (Live)"])
    }

    @Test("a single result object still works, without a label")
    func singleObjectUnchanged() async {
        let entries = await all(#"{"track_name": "Song", "artist_name": "Artist", "plain_lyrics": "La la"}"#)
        #expect(entries.count == 1)
        #expect(entries.first?.label == nil)
        #expect(entries.first?.result.plainLyrics == "La la")
    }

    @Test("get returns the head of the results array")
    func getReturnsHead() async {
        let dataSource = makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "/path/to/script.py"],
            processRunner: { _, _, _, _ in
                (
                    status: 0,
                    stdout: #"{"results": [{"track_name": "Head", "plain_lyrics": "h"}, {"track_name": "Tail", "plain_lyrics": "t"}]}"#,
                    stderr: ""
                )
            }
        )
        let result = await dataSource.get(title: "Song", artist: "Artist", duration: nil)
        #expect(result?.trackName == "Head")
    }

    @Test("synced_lyrics alone is enough to carry a result")
    func syncedOnlyAccepted() async {
        let entries = await all(#"{"track_name": "Song", "synced_lyrics": "[00:01.00] hi"}"#)
        #expect(entries.first?.result.syncedLyrics == "[00:01.00] hi")
        #expect(entries.first?.result.plainLyrics == nil)
    }

    @Test("an entry with no track_name or no lyrics is dropped without dropping its neighbours")
    func invalidEntriesDropped() async {
        let entries = await all(
            #"{"results": [{"plain_lyrics": "no title"}, {"track_name": "Song"}, {"track_name": "", "plain_lyrics": "blank title"}, {"track_name": "Song", "plain_lyrics": "kept"}]}"#
        )
        #expect(entries.map(\.result.plainLyrics) == ["kept"])
    }

    @Test("an entry whose fields have the wrong types is dropped, not fatal")
    func wrongTypedEntryDropped() async {
        let entries = await all(
            #"{"results": [{"track_name": 42, "plain_lyrics": ["x"]}, {"track_name": "Song", "plain_lyrics": "kept"}]}"#
        )
        #expect(entries.map(\.result.plainLyrics) == ["kept"])
    }

    @Test("an empty label is treated as no label")
    func emptyLabelIsNil() async {
        let entries = await all(#"{"results": [{"track_name": "Song", "plain_lyrics": "x", "label": ""}]}"#)
        #expect(entries.first?.label == nil)
    }

    @Test("a results array is capped so one script cannot flood the menu")
    func resultsCapped() async {
        let many = (0..<30).map { #"{"track_name": "Song", "plain_lyrics": "l\#($0)"}"# }.joined(separator: ",")
        let entries = await all(#"{"results": [\#(many)]}"#)
        #expect(entries.count == CustomScriptLyricsDataSourceImpl.maxResults)
        #expect(entries.first?.result.plainLyrics == "l0")
    }

    @Test("an empty results array, bad JSON, and a non-zero exit all yield nothing")
    func failuresYieldNothing() async {
        #expect(await all(#"{"results": []}"#).isEmpty)
        #expect(await all("not json").isEmpty)
        #expect(await all(#"[1, 2]"#).isEmpty)
        #expect(await all(#"{"results": [{"track_name": "Song", "plain_lyrics": "x"}]}"#, status: 1).isEmpty)
    }

    @Test("one script run answers for every result — a multi-result script is not spawned once per entry")
    func oneSpawnPerLookup() async {
        let spawns = Counter()
        let dataSource = makeDataSource(
            fallbackCommand: ["/usr/bin/python3", "/path/to/script.py"],
            processRunner: { _, _, _, _ in
                spawns.increment()
                return (
                    status: 0,
                    stdout: #"{"results": [{"track_name": "S", "plain_lyrics": "a"}, {"track_name": "S", "plain_lyrics": "b"}]}"#,
                    stderr: ""
                )
            }
        )
        _ = await dataSource.getAll(title: "Song", artist: "Artist", duration: nil)
        #expect(spawns.value == 1)
    }

    @Test(
        "a single-object script keeps working when a field added later has an unexpected type",
        arguments: [
            #"{"track_name":"Song","plain_lyrics":"la","label":1}"#,
            #"{"track_name":"Song","plain_lyrics":"la","synced_lyrics":false}"#,
            #"{"track_name":"Song","plain_lyrics":"la","synced_lyrics":["a"]}"#,
            #"{"track_name":"Song","plain_lyrics":"la","results":"ok"}"#,
            #"{"track_name":"Song","plain_lyrics":"la","results":3}"#,
            #"{"track_name":"Song","plain_lyrics":"la","results":[]}"#,
        ])
    func singleObjectSurvivesStrayFields(stdout: String) async {
        let entries = await all(stdout)
        #expect(entries.map(\.result.plainLyrics) == ["la"])
        #expect(entries.first?.label == nil)
    }

    @Test("a results array with no usable entry leaves the single-object reply in force")
    func unusableResultsKeepTopLevel() async {
        let entries = await all(
            #"{"track_name":"Song","plain_lyrics":"la","results":[{}]}"#)
        #expect(entries.map(\.result.plainLyrics) == ["la"])
    }

    @Test("a results array with one usable entry shows that entry and not the top-level fields")
    func usableNeighbourWins() async {
        let entries = await all(
            #"{"track_name":"Top","plain_lyrics":"top","results":[{}, {"track_name":"Listed","plain_lyrics":"listed"}]}"#
        )
        #expect(entries.map(\.result.trackName) == ["Listed"])
    }

    @Test("a wrongly typed synced_lyrics is ignored, not read as lyrics")
    func wrongTypedSyncedIgnored() async {
        let entries = await all(#"{"track_name":"Song","plain_lyrics":"la","synced_lyrics":["a"]}"#)
        #expect(entries.first?.result.syncedLyrics == nil)
    }

    @Test("a non-absolute executable yields nothing, as it does for get")
    func relativeExecutableYieldsNothing() async {
        let dataSource = makeDataSource(
            fallbackCommand: ["python3", "script.py"],
            processRunner: { _, _, _, _ in (status: 0, stdout: #"{"track_name": "S", "plain_lyrics": "a"}"#, stderr: "") }
        )
        #expect(await dataSource.getAll(title: "Song", artist: "Artist", duration: nil).isEmpty)
    }
}

private final class Counter: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    func increment() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

/// Builds a `CustomScriptLyricsDataSourceImpl` with `[lyrics]` config values supplied via
/// `StubConfigDataSource` (read fresh by `get()` on every call — see #41). Constructing
/// inside `withDependencies` snapshots the override into the struct's `@Dependency`
/// property for its whole lifetime, so `get()` can be called after this function returns.
private func makeDataSource(
    fallbackCommand: [String],
    timeoutMs: Double = 5000,
    configDir: String = "/config",
    processRunner:
        @escaping @Sendable (String, [String], [String: String], Double) async throws -> (
            status: Int32, stdout: String, stderr: String
        )
) -> CustomScriptLyricsDataSourceImpl {
    withDependencies {
        $0.configDataSource = StubConfigDataSource(fallbackCommand: fallbackCommand, timeoutMs: timeoutMs, configDir: configDir)
    } operation: {
        CustomScriptLyricsDataSourceImpl(processRunner: processRunner)
    }
}

private struct StubConfigDataSource: ConfigDataSource {
    var fallbackCommand: [String] = []
    var timeoutMs: Double = 5000
    var configDir: String = "/config"
    /// The configDir carried by `load()`'s result when it should diverge from
    /// the on-disk `configDir` (the last-good fallback scenario: a broken edit
    /// sits at a different candidate path than the served config came from).
    var loadedConfigDir: String?

    // AppConfig's memberwise init is internal to the Entity module (only its
    // Codable `init(from:)` is public), so a cross-module test builds it via JSON
    // decode instead — same approach as LLMMetadataDataSourceResolveTests.makeConfig().
    func load() -> ConfigLoadResult? {
        let json = """
            {"lyrics": {"fallback_command": \(encodedJSONArray(fallbackCommand)), "timeout_ms": \(timeoutMs)}}
            """
        guard let data = json.data(using: .utf8),
            let config = try? JSONDecoder().decode(AppConfig.self, from: data)
        else { return nil }
        return ConfigLoadResult(config: config, configDir: loadedConfigDir ?? configDir)
    }
    func tryDecode(strictOptionalSections: Bool) throws -> String { "" }
    func template(format: ConfigFormat) -> String? { nil }
    func writeTemplate(format: ConfigFormat, force: Bool) throws -> String { "" }
    var existingConfigPath: String? { nil }
}

private func encodedJSONArray(_ strings: [String]) -> String {
    let data = (try? JSONEncoder().encode(strings)) ?? Data("[]".utf8)
    return String(data: data, encoding: .utf8) ?? "[]"
}

private actor CapturedInvocation {
    private(set) var executable: String?
    private(set) var arguments: [String]?
    private(set) var environment: [String: String]?
    private(set) var timeoutMs: Double?

    func record(executable: String, arguments: [String], environment: [String: String], timeoutMs: Double) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.timeoutMs = timeoutMs
    }
}

/// Records the single call the no-arg init's live `processRunner` makes into the
/// injected `ProcessExecutor`, and returns a canned result. Used to prove config →
/// executor wiring without spawning a real subprocess.
private actor SpyProcessExecutor: ProcessExecutor {
    struct Call {
        let executable: String
        let arguments: [String]
        let environment: [String: String]
        let timeoutMs: Double?
    }

    private(set) var lastCall: Call?
    private let result: (status: Int32, stdout: String, stderr: String)

    init(result: (status: Int32, stdout: String, stderr: String)) {
        self.result = result
    }

    func run(
        executable: String, arguments: [String], environment: [String: String], timeoutMs: Double?
    ) async throws -> (status: Int32, stdout: String, stderr: String) {
        lastCall = Call(
            executable: executable, arguments: arguments, environment: environment, timeoutMs: timeoutMs)
        return result
    }
}
