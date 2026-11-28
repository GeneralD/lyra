import Darwin
import Domain
import Foundation
import Testing

@testable import DarwinGateway

/// `launchctl print` / `kickstart` as used for the brew services job (#385). The tests that
/// shape the answers run a script standing in for launchctl — a real process, so every
/// branch of the gateway's own plumbing (pipes, exit codes, argument order) is real — and
/// only two touch the real launchctl, for a job no machine has.
@Suite("DarwinGateway launchd jobs", .timeLimit(.minutes(1)))
struct DarwinGatewayLaunchdTests {
    // MARK: - isLaunchdJobLoaded

    @Suite("isLaunchdJobLoaded")
    struct IsLoaded {
        private let gateway = DarwinGateway()
        private let label = "sh.brew.lyra"
        private let uid = getuid()

        @Test("asks the gui domain first and stops there when the job is loaded")
        func guiDomain() throws {
            let launchctl = try FakeLaunchctl(loadedTargets: ["gui/\(uid)/\(label)"])
            defer { launchctl.remove() }

            #expect(gateway.isLaunchdJobLoaded(label: label, launchctl: launchctl.path))
            #expect(launchctl.invocations == ["print gui/\(uid)/\(label)"])
        }

        @Test("falls back to the user domain, where brew loads jobs under SSH or sudo")
        func userDomain() throws {
            let launchctl = try FakeLaunchctl(loadedTargets: ["user/\(uid)/\(label)"])
            defer { launchctl.remove() }

            #expect(gateway.isLaunchdJobLoaded(label: label, launchctl: launchctl.path))
            #expect(launchctl.invocations == ["print gui/\(uid)/\(label)", "print user/\(uid)/\(label)"])
        }

        @Test("is false when neither domain has the job")
        func notLoaded() throws {
            let launchctl = try FakeLaunchctl(loadedTargets: [])
            defer { launchctl.remove() }

            #expect(!gateway.isLaunchdJobLoaded(label: label, launchctl: launchctl.path))
            #expect(launchctl.invocations == ["print gui/\(uid)/\(label)", "print user/\(uid)/\(label)"])
        }

        @Test("is not blocked by the large output a real print writes")
        func largePrintOutput() throws {
            let launchctl = try FakeLaunchctl(loadedTargets: ["gui/\(uid)/\(label)"], printFloodBytes: 300_000)
            defer { launchctl.remove() }

            #expect(gateway.isLaunchdJobLoaded(label: label, launchctl: launchctl.path))
        }

        @Test("is false when launchctl cannot be launched")
        func launchFails() {
            #expect(!gateway.isLaunchdJobLoaded(label: label, launchctl: "/nonexistent/lyra-launchctl"))
        }

        @Test("is false for a job no machine has, asking the real launchctl")
        func realLaunchctl() {
            #expect(!gateway.isLaunchdJobLoaded(label: "lyra.test.absent-\(UUID().uuidString)"))
        }
    }

    // MARK: - kickstartLaunchdJob

    @Suite("kickstartLaunchdJob")
    struct Kickstart {
        private let gateway = DarwinGateway()
        private let label = "sh.brew.lyra"
        private let uid = getuid()

        @Test("kickstarts with -k in the gui domain and returns the PID launchctl prints")
        func killRunning() throws {
            let launchctl = try FakeLaunchctl(loadedTargets: ["gui/\(uid)/\(label)"], kickstartOutput: "4242")
            defer { launchctl.remove() }

            let result = gateway.kickstartLaunchdJob(label: label, killRunning: true, launchctl: launchctl.path)

            #expect(result == .success(4242))
            #expect(
                launchctl.invocations == [
                    "print gui/\(uid)/\(label)",
                    "kickstart -k -p gui/\(uid)/\(label)",
                ])
        }

        @Test("kickstarts without -k and trims the PID's surrounding whitespace")
        func keepRunning() throws {
            let launchctl = try FakeLaunchctl(loadedTargets: ["gui/\(uid)/\(label)"], kickstartOutput: "  4243  ")
            defer { launchctl.remove() }

            let result = gateway.kickstartLaunchdJob(label: label, killRunning: false, launchctl: launchctl.path)

            #expect(result == .success(4243))
            #expect(
                launchctl.invocations == [
                    "print gui/\(uid)/\(label)",
                    "kickstart -p gui/\(uid)/\(label)",
                ])
        }

        @Test("aims at the user domain when that is where the job is loaded")
        func userDomain() throws {
            let launchctl = try FakeLaunchctl(loadedTargets: ["user/\(uid)/\(label)"], kickstartOutput: "4244")
            defer { launchctl.remove() }

            let result = gateway.kickstartLaunchdJob(label: label, killRunning: false, launchctl: launchctl.path)

            #expect(result == .success(4244))
            #expect(
                launchctl.invocations == [
                    "print gui/\(uid)/\(label)",
                    "print user/\(uid)/\(label)",
                    "kickstart -p user/\(uid)/\(label)",
                ])
        }

        @Test("aims at the gui domain when the job is loaded nowhere, so launchctl reports it")
        func notLoaded() throws {
            let launchctl = try FakeLaunchctl(loadedTargets: [], kickstartStatus: 113)
            defer { launchctl.remove() }

            let result = gateway.kickstartLaunchdJob(label: label, killRunning: true, launchctl: launchctl.path)

            #expect(result == .failure(.exitStatus(113)))
            #expect(
                launchctl.invocations == [
                    "print gui/\(uid)/\(label)",
                    "print user/\(uid)/\(label)",
                    "kickstart -k -p gui/\(uid)/\(label)",
                ])
        }

        @Test("reports launchctl's exit status, whatever it printed")
        func nonZeroStatus() throws {
            let launchctl = try FakeLaunchctl(
                loadedTargets: ["gui/\(uid)/\(label)"], kickstartStatus: 5, kickstartOutput: "4245")
            defer { launchctl.remove() }

            let result = gateway.kickstartLaunchdJob(label: label, killRunning: false, launchctl: launchctl.path)

            #expect(result == .failure(.exitStatus(5)))
        }

        @Test("reports missingPID when launchctl succeeds but prints nothing")
        func emptyOutput() throws {
            let launchctl = try FakeLaunchctl(loadedTargets: ["gui/\(uid)/\(label)"])
            defer { launchctl.remove() }

            let result = gateway.kickstartLaunchdJob(label: label, killRunning: false, launchctl: launchctl.path)

            #expect(result == .failure(.missingPID))
        }

        @Test("reports missingPID when the output is not a PID")
        func notAPID() throws {
            let launchctl = try FakeLaunchctl(loadedTargets: ["gui/\(uid)/\(label)"], kickstartOutput: "not-a-pid")
            defer { launchctl.remove() }

            let result = gateway.kickstartLaunchdJob(label: label, killRunning: false, launchctl: launchctl.path)

            #expect(result == .failure(.missingPID))
        }

        @Test("drains output larger than a pipe buffer before waiting, so the child can exit")
        func largeOutput() throws {
            let launchctl = try FakeLaunchctl(
                loadedTargets: ["gui/\(uid)/\(label)"], kickstartFloodBytes: 300_000)
            defer { launchctl.remove() }

            let result = gateway.kickstartLaunchdJob(label: label, killRunning: false, launchctl: launchctl.path)

            #expect(result == .failure(.missingPID))
        }

        @Test("reports exit status -1 when launchctl cannot be launched")
        func launchFails() {
            let result = gateway.kickstartLaunchdJob(
                label: label, killRunning: false, launchctl: "/nonexistent/lyra-launchctl")

            #expect(result == .failure(.exitStatus(-1)))
        }

        @Test("reports 113 for a job no machine has, asking the real launchctl")
        func realLaunchctl() {
            let result = gateway.kickstartLaunchdJob(
                label: "lyra.test.absent-\(UUID().uuidString)", killRunning: false)

            #expect(result == .failure(.exitStatus(113)))
        }
    }
}

// MARK: - Fake launchctl

/// A shell script that answers `print` and `kickstart` like launchctl and records each
/// invocation's arguments, one line per call, so a test sees which targets were asked in
/// which order. Its behavior is baked into the script text: the test process's environment
/// is not touched.
private struct FakeLaunchctl {
    private let directory: URL
    private let log: URL
    let path: String

    /// - Parameters:
    ///   - loadedTargets: the `print` targets that exit 0; any other exits 113.
    ///   - printFloodBytes: bytes a successful `print` writes to stdout, as a real one writes
    ///     more than a pipe buffer holds.
    ///   - kickstartStatus: the exit status of `kickstart`.
    ///   - kickstartOutput: the line `kickstart` prints, if any.
    ///   - kickstartFloodBytes: bytes `kickstart` writes to stdout with no newline.
    init(
        loadedTargets: [String],
        printFloodBytes: Int = 0,
        kickstartStatus: Int32 = 0,
        kickstartOutput: String? = nil,
        kickstartFloodBytes: Int = 0
    ) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lyra-fake-launchctl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("invocations.log")
        let script = directory.appendingPathComponent("launchctl")

        let loaded = loadedTargets.map { "'\($0)'" }.joined(separator: "|")
        let printCase =
            loadedTargets.isEmpty
            ? "" : "    \(loaded)) head -c \(printFloodBytes) /dev/zero | tr '\\0' x; echo noise >&2; exit 0;;\n"
        let body = """
            #!/bin/sh
            printf '%s\\n' "$*" >> '\(log.path)'
            case "$1" in
              print)
                case "$2" in
            \(printCase)    esac
                exit 113;;
              kickstart)
                head -c \(kickstartFloodBytes) /dev/zero | tr '\\0' x
                \(kickstartOutput.map { "printf '%s\\n' '\($0)'" } ?? ":")
                echo noise >&2
                exit \(kickstartStatus);;
            esac
            exit 64
            """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        self.directory = directory
        self.log = log
        self.path = script.path
    }

    /// The arguments of each call, in order, joined by spaces.
    var invocations: [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
            .split(separator: "\n")
            .map(String.init)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}
