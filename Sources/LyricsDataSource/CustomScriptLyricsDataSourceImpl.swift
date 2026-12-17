import Dependencies
import Domain
import Foundation

public struct CustomScriptLyricsDataSourceImpl: Sendable {
    // Config values (fallback_command, timeout_ms, configDir) are deliberately NOT
    // captured here at init — `configDataSource` is read fresh inside `get()` on every
    // call, mirroring LLMMetadataDataSourceImpl, so an edited [lyrics] section takes
    // effect on the daemon's very next lookup without a restart (#41).
    @Dependency(\.configDataSource) private var configDataSource
    let processRunner:
        @Sendable (String, [String], [String: String], Double) async throws -> (
            status: Int32, stdout: String, stderr: String
        )

    public init() {
        // Resolve the executor from the context active at init (as the daemon's live DI
        // graph provides it) and capture it — a construction-time `withDependencies`
        // override then sticks, mirroring how `configDataSource` is captured.
        @Dependency(\.processExecutor) var processExecutor
        self.init(processRunner: { executable, arguments, environment, timeoutMs in
            try await processExecutor.run(
                executable: executable, arguments: arguments, environment: environment, timeoutMs: timeoutMs)
        })
    }

    // Test seam: inject a processRunner spy/stub. Config values are supplied via
    // `@Dependency(\.configDataSource)` — tests override it with `withDependencies`.
    init(
        processRunner:
            @escaping @Sendable (String, [String], [String: String], Double) async throws -> (
                status: Int32, stdout: String, stderr: String
            )
    ) {
        self.processRunner = processRunner
    }

    // A script is trusted to rank its results, not to bound them: the menu a person
    // chooses from holds at most this many entries from one call.
    static let maxResults = 20

    static func resolvedCacheDir() -> String {
        let base =
            ProcessInfo.processInfo.environment["XDG_CACHE_HOME"]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(NSHomeDirectory())/.cache"
        return "\(base)/lyra"
    }
}

extension CustomScriptLyricsDataSourceImpl: LyricsDataSource {
    // The single-answer form is the head of the multi-answer one: a script that returns
    // several results is read in its own priority order, so its first valid entry is what
    // automatic resolution has always taken from a one-result script.
    public func get(title: String, artist: String, duration: TimeInterval?) async -> LyricsResult? {
        await getAll(title: title, artist: artist, duration: duration).first?.result
    }

    public func getAll(title: String, artist: String, duration: TimeInterval?) async -> [LabeledLyricsResult] {
        // Read config fresh on every call (never captured at init) so an edited
        // fallback_command/timeout_ms takes effect on the daemon's next lookup (#41).
        let loaded = configDataSource.load()
        let lyrics = loaded?.config.lyrics
        let fallbackCommand = lyrics?.fallbackCommand ?? []
        let timeoutMs = lyrics?.timeoutMs.value ?? 5000
        // The configDir must come from the same load result: while a broken edit
        // sits on disk, load() serves the last-good config, whose configDir can
        // differ from the current on-disk candidate's parent — mixing the two
        // would expand $LYRA_CONFIG_DIR against a directory the served config
        // never lived in.
        let configDir = loaded?.configDir ?? configDataSource.configDir
        let cacheDir = Self.resolvedCacheDir()

        // Placeholders expand BEFORE the absolute-path guard so a config can lead with
        // "$LYRA_CONFIG_DIR/..." and still satisfy the absolute-executable contract.
        let command = fallbackCommand.map { Self.expandedPlaceholders($0, configDir: configDir, cacheDir: cacheDir) }
        // The executable must be an absolute path — a launchd-run daemon has a minimal
        // PATH, so relative paths (resolved against the daemon's CWD) would behave
        // unpredictably and diverge from the documented contract. Reject them up front.
        guard let executable = command.first, executable.hasPrefix("/") else { return [] }
        let arguments = Array(command.dropFirst()) + [title, artist]
        // Merge onto the parent environment rather than replacing it — Process.environment
        // REPLACES the child's entire environment when set, and the user's custom script
        // still needs PATH/HOME/LANG/etc. to run like a normal subprocess (#308 review).
        let environment = ProcessInfo.processInfo.environment.merging(
            ["LYRA_CONFIG_DIR": configDir, "LYRA_CACHE_DIR": cacheDir]
        ) { _, new in new }

        // One spawn answers for every result the script returns, so offering a person
        // several choices costs no more process launches than the single answer did.
        guard let (status, stdout, _) = try? await processRunner(executable, arguments, environment, timeoutMs),
            status == 0,
            let data = stdout.data(using: .utf8),
            let payload = try? JSONDecoder().decode(ScriptPayload.self, from: data)
        else { return [] }

        // Entries are judged one by one: a malformed or incomplete entry is dropped
        // without discarding its valid neighbours.
        //
        // Each needs a non-empty track_name: LyricsMatchValidator skips the title-similarity
        // check when the result title is nil/empty, so a script that emits only lyrics (or
        // a generic response) would otherwise slip past validation and reintroduce the
        // unvalidated-cache path Tier C exists to prevent. And it needs lyrics to show —
        // plain or synced.
        return payload.entries.compactMap { entry -> LabeledLyricsResult? in
            guard let trackName = entry.trackName, !trackName.isEmpty else { return nil }
            let plain = entry.plainLyrics.flatMap { $0.isEmpty ? nil : $0 }
            let synced = entry.syncedLyrics.flatMap { $0.isEmpty ? nil : $0 }
            guard plain != nil || synced != nil else { return nil }
            return LabeledLyricsResult(
                result: LyricsResult(
                    trackName: trackName, artistName: entry.artistName,
                    plainLyrics: plain, syncedLyrics: synced),
                label: entry.label.flatMap { $0.isEmpty ? nil : $0 }
            )
        }
        .prefix(Self.maxResults).map { $0 }
    }

    public func search(query: String) async -> [LyricsResult]? { nil }

    // The script contract is a single title+artist lookup; it has no search endpoint.
    public func search(trackName: String) async -> [LyricsResult]? { nil }

    /// Expands `$LYRA_CONFIG_DIR` / `$LYRA_CACHE_DIR` (and their `${…}` forms) in a
    /// fallback_command element, so configs can locate scripts relative to lyra's own
    /// directories instead of hardcoding machine-specific absolute paths.
    private static func expandedPlaceholders(_ element: String, configDir: String, cacheDir: String) -> String {
        [
            ("${LYRA_CONFIG_DIR}", configDir), ("$LYRA_CONFIG_DIR", configDir),
            ("${LYRA_CACHE_DIR}", cacheDir), ("$LYRA_CACHE_DIR", cacheDir),
        ].reduce(element) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }
}

private struct ScriptOutput: Decodable {
    let trackName: String?
    let artistName: String?
    let plainLyrics: String?
    let syncedLyrics: String?
    let label: String?

    enum CodingKeys: String, CodingKey {
        case trackName = "track_name"
        case artistName = "artist_name"
        case plainLyrics = "plain_lyrics"
        case syncedLyrics = "synced_lyrics"
        case label
    }

    // A title to validate against, and lyrics to show — plain or synced.
    var isUsable: Bool {
        guard let trackName, !trackName.isEmpty else { return false }
        return [plainLyrics, syncedLyrics].contains { $0.map { !$0.isEmpty } ?? false }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The three original fields keep their original strictness.
        trackName = try c.decodeIfPresent(String.self, forKey: .trackName)
        artistName = try c.decodeIfPresent(String.self, forKey: .artistName)
        plainLyrics = try c.decodeIfPresent(String.self, forKey: .plainLyrics)
        // These two arrived later. A script written before they existed may already send a
        // field of the same name with another meaning or type, and must not lose its lyrics
        // over it: a value of the wrong type reads as absent.
        syncedLyrics = (try? c.decodeIfPresent(String.self, forKey: .syncedLyrics)).flatMap { $0 }
        label = (try? c.decodeIfPresent(String.self, forKey: .label)).flatMap { $0 }
    }
}

// What a script prints: either one result object (the original form, still accepted) or
// `{"results": [...]}` for several, best first. `results` counts only when it is a list
// with at least one readable entry; anything else leaves the object to be read as the
// single result it has always been, so no script that worked before stops working.
private struct ScriptPayload: Decodable {
    let entries: [ScriptOutput]

    private enum CodingKeys: String, CodingKey { case results }

    // An entry whose fields have the wrong types decodes to `nil` instead of failing the
    // whole array.
    private struct Lenient: Decodable {
        let value: ScriptOutput?
        init(from decoder: Decoder) throws {
            value = try? ScriptOutput(from: decoder)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Only usable entries displace the top-level reply: a script that still answers in
        // the single-object form and happens to carry an unrelated `results` array keeps
        // working, and a list with one usable entry keeps that entry.
        let listed = (try? c.decode([Lenient].self, forKey: .results))?.compactMap(\.value).filter(\.isUsable) ?? []
        entries = listed.isEmpty ? [try ScriptOutput(from: decoder)] : listed
    }
}

// The subprocess plumbing that used to live here (an `executeProcess` static with a
// real clock, blocking pipe drain, and SIGTERM→SIGKILL timeout) moved to
// `ProcessExecutor` + `DarwinGateway.runProcess` (#340) so the timeout oracle is
// abstracted and testable. The no-arg init's live `processRunner` now delegates to
// `@Dependency(\.processExecutor)`.
