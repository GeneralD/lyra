import Foundation
import TestSupport
import Testing

@testable import DarwinGateway

/// The line after the pid in `lyra.pid` (#412): written only through the descriptor that
/// holds the lock, and read only while someone holds it.
@Suite("DarwinGateway lock detail", .serialized, .timeLimit(.minutes(1)))
struct DarwinGatewayLockDetailTests {
    private let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lyra-lock-test-\(ProcessInfo.processInfo.processIdentifier)/detail")
    private let pidLine = "\(ProcessInfo.processInfo.processIdentifier)\n"

    private var lockPath: String { tempDir.appendingPathComponent("lyra.pid").path }
    private var readyPath: String { tempDir.appendingPathComponent("holder-ready").path }

    private func contents() throws -> String { try String(contentsOfFile: lockPath, encoding: .utf8) }

    // MARK: - recordLockDetail

    @Test("the detail goes on the line after the pid, which stays as it was")
    func writesSecondLine() throws {
        let lock = DarwinGateway(lockDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        defer { lock.releaseLock() }
        #expect(lock.acquireLock())

        lock.recordLockDetail("v1 first\n")

        #expect(try contents() == pidLine + "v1 first\n")
    }

    @Test("a shorter detail leaves nothing of the longer one behind")
    func shorterDetailCutsTail() throws {
        let lock = DarwinGateway(lockDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        defer { lock.releaseLock() }
        #expect(lock.acquireLock())

        lock.recordLockDetail("v1 a much longer detail\n")
        lock.recordLockDetail("v1 short\n")

        #expect(try contents() == pidLine + "v1 short\n")
    }

    @Test("a detail of the same length replaces the last one in place")
    func sameLengthReplaces() throws {
        let lock = DarwinGateway(lockDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        defer { lock.releaseLock() }
        #expect(lock.acquireLock())

        lock.recordLockDetail("v1 aaaa\n")
        lock.recordLockDetail("v1 bbbb\n")

        #expect(try contents() == pidLine + "v1 bbbb\n")
    }

    @Test("without the lock, a detail is not written: no file is created")
    func withoutLockWritesNothing() {
        let lock = DarwinGateway(lockDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        lock.recordLockDetail("v1 first\n")

        #expect(!FileManager.default.fileExists(atPath: lockPath))
    }

    @Test("after release, a detail is not written to the emptied file")
    func afterReleaseWritesNothing() throws {
        let lock = DarwinGateway(lockDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        #expect(lock.acquireLock())
        lock.releaseLock()

        lock.recordLockDetail("v1 first\n")

        #expect(try contents().isEmpty)
    }

    @Test("a new acquire starts from the pid line alone, and the next detail follows it")
    func reacquireDropsOldDetail() throws {
        let lock = DarwinGateway(lockDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        defer { lock.releaseLock() }
        #expect(lock.acquireLock())
        lock.recordLockDetail("v1 from the last run\n")
        lock.releaseLock()

        #expect(lock.acquireLock())
        #expect(try contents() == pidLine)

        lock.recordLockDetail("v1 now\n")
        #expect(try contents() == pidLine + "v1 now\n")
    }

    // MARK: - heldLockContents

    @Test("with no lock file there is nothing held to read")
    func nothingWithoutFile() {
        #expect(DarwinGateway(lockDirectory: tempDir).heldLockContents == nil)
    }

    @Test("a file nobody holds reads as nothing, and the probe leaves the lock free")
    func nothingFromUnheldFile() throws {
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // What a daemon that died without releasing would leave behind.
        try "4242\nv1 stale\n".write(toFile: lockPath, atomically: false, encoding: .utf8)
        let lock = DarwinGateway(lockDirectory: tempDir)
        defer { lock.releaseLock() }

        #expect(lock.heldLockContents == nil)
        #expect(lock.acquireLock())
    }

    @Test("while this process holds the lock, the holder and another gateway both read the whole file")
    func readsOwnHolder() {
        let lock = DarwinGateway(lockDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        defer { lock.releaseLock() }
        #expect(lock.acquireLock())
        lock.recordLockDetail("v1 first\n")

        #expect(lock.heldLockContents == pidLine + "v1 first\n")
        #expect(DarwinGateway(lockDirectory: tempDir).heldLockContents == pidLine + "v1 first\n")
    }

    @Test("after release there is nothing held to read")
    func nothingAfterRelease() {
        let lock = DarwinGateway(lockDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        #expect(lock.acquireLock())
        lock.recordLockDetail("v1 first\n")

        lock.releaseLock()

        #expect(lock.heldLockContents == nil)
    }

    @Test("a read stops at 4096 bytes")
    func readIsBounded() throws {
        let lock = DarwinGateway(lockDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        defer { lock.releaseLock() }
        #expect(lock.acquireLock())
        lock.recordLockDetail(String(repeating: "x", count: 5000) + "\n")

        let held = try #require(lock.heldLockContents)

        #expect(held.utf8.count == 4096)
        #expect(held.hasPrefix(pidLine + "xxxx"))
    }

    @Test("while another process holds the lock, its file is read")
    func readsOtherHolder() async throws {
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let holder = try FlockHelper.launchHolder(lockPath: lockPath)
        defer { holder.terminate() }
        let holderLine = "\(holder.processIdentifier)\n"
        try #require(await pollUntil(timeout: .seconds(30)) { lockFile(at: lockPath, reads: holderLine) })

        #expect(DarwinGateway(lockDirectory: tempDir).heldLockContents == holderLine)
    }

    @Test("once the holder is SIGKILL'd, the pid it left behind reads as nothing")
    func nothingAfterHolderKilled() async throws {
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let holder = try FlockHelper.launchHolder(lockPath: lockPath)
        defer { holder.terminate() }
        let holderLine = "\(holder.processIdentifier)\n"
        try #require(await pollUntil(timeout: .seconds(30)) { lockFile(at: lockPath, reads: holderLine) })

        kill(holder.processIdentifier, SIGKILL)
        await holder.waitForExit()

        #expect(try contents() == holderLine)
        #expect(DarwinGateway(lockDirectory: tempDir).heldLockContents == nil)
    }

    @Test("a holder that has written nothing yet reads as an empty file, not as nothing held")
    func emptyFromSilentHolder() async throws {
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let holder = try launchSilentHolder(lockPath: lockPath, readyPath: readyPath)
        defer { holder.terminate() }
        try #require(await pollUntil(timeout: .seconds(30)) { FileManager.default.fileExists(atPath: readyPath) })

        #expect(DarwinGateway(lockDirectory: tempDir).heldLockContents == "")
    }
}

/// Whether the file at `path` holds exactly `expected`: the readiness check for a holder
/// process that writes its pid once it has the lock.
private func lockFile(at path: String, reads expected: String) -> Bool {
    (try? String(contentsOfFile: path, encoding: .utf8)) == expected
}

/// A holder that takes the lock, writes nothing to the lock file, and then creates
/// `readyPath`: the moment a daemon has locked the file but not yet written its pid.
private func launchSilentHolder(lockPath: String, readyPath: String) throws -> LaunchedProcess {
    let script = """
        use Fcntl qw(:flock);
        open(my $fh, ">", $ARGV[0]) or die;
        flock($fh, LOCK_EX) or die;
        open(my $ready, ">", $ARGV[1]) or die;
        close($ready);
        sleep(600);
        """
    return try LaunchedProcess(
        executableURL: URL(fileURLWithPath: "/usr/bin/perl"), arguments: ["-e", script, lockPath, readyPath])
}
