import Darwin
import Foundation
import XCTest
@testable import JAndMacGUI

/// Coverage for M5-007D-02A GUI -> ADB -> Android Token file delivery and ACK gating
/// (DeviceManager file operations, strict ACK validation, polling, 0600 temp file lifecycle).
final class SessionTokenDeliveryTests: XCTestCase {
    private let validSessionID = "0123456789abcdef"
    private let shell = "/bin/sh"

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jandmac-token-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeFakeAdb(_ script: String) throws -> URL {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("adb")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func logLines(_ url: URL) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.components(separatedBy: .newlines).filter { !$0.isEmpty }
    }

    // MARK: pushTokenFile

    func testPushTokenFileSuccessUsesFixedRemotePathAndChecksExitCode() throws {
        let dir = try tempDir()
        let log = dir.appendingPathComponent("args.log")
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        if [ "$3" = "push" ]; then
            echo "1 file pushed"
            exit 0
        fi
        exit 0
        """)
        let local = dir.appendingPathComponent("local-token")
        try "placeholder".write(to: local, atomically: true, encoding: .utf8)

        try DeviceManager.pushTokenFile(adb: adb, serial: "SERIAL1", localPath: local.path)

        let lines = logLines(log)
        XCTAssertTrue(lines.contains { $0.contains("push") && $0.contains(local.path)
            && $0.contains(DeviceManager.sessionTokenPath) })
        XCTAssertTrue(lines.contains { $0.contains("mkdir") && $0.contains(DeviceManager.appFilesDir) })
    }

    func testPushTokenFileNonZeroExitThrowsTokenPushFailed() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        if [ "$3" = "push" ]; then
            echo "adb: error: failed to push" >&2
            exit 1
        fi
        exit 0
        """)
        let dir = try tempDir()
        let local = dir.appendingPathComponent("local-token")
        try "placeholder".write(to: local, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try DeviceManager.pushTokenFile(adb: adb, serial: "SERIAL1", localPath: local.path)) { error in
            guard case DeviceError.tokenPushFailed = error else {
                return XCTFail("expected tokenPushFailed, got \(error)")
            }
            XCTAssertTrue(error.localizedDescription.contains("推送会话凭据失败"))
        }
    }

    func testPushTokenFileMissingLocalFileFailsBeforeAdb() throws {
        let adb = try makeFakeAdb("#!/bin/sh\nexit 0\n")
        XCTAssertThrowsError(try DeviceManager.pushTokenFile(
            adb: adb, serial: "SERIAL1",
            localPath: "/tmp/does-not-exist-\(UUID().uuidString)")) { error in
            guard case DeviceError.tokenPushFailed = error else {
                return XCTFail("expected tokenPushFailed, got \(error)")
            }
        }
    }

    // MARK: readSessionAck / removeSessionFiles

    func testReadSessionAckReturnsRawContent() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        if [ "$3" = "shell" ] && [ "$4" = "cat" ] && [ "$5" = "\(DeviceManager.sessionAckPath)" ]; then
            printf '\(validSessionID)\\n'
            exit 0
        fi
        exit 1
        """)
        let raw = try DeviceManager.readSessionAck(adb: adb, serial: "SERIAL1")
        XCTAssertEqual(raw, validSessionID + "\n")
    }

    func testReadSessionAckMissingFileReturnsNil() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "cat: \(DeviceManager.sessionAckPath): No such file or directory" >&2
        exit 1
        """)
        XCTAssertNil(try DeviceManager.readSessionAck(adb: adb, serial: "SERIAL1"))
    }

    func testReadSessionAckAdbFailureThrows() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "adb: device offline" >&2
        exit 1
        """)
        XCTAssertThrowsError(try DeviceManager.readSessionAck(adb: adb, serial: "SERIAL1")) { error in
            guard case DeviceError.sessionAckFailed = error else {
                return XCTFail("expected sessionAckFailed, got \(error)")
            }
        }
    }

    func testRemoveSessionFilesUsesFixedPathsAndChecksExitCode() throws {
        let dir = try tempDir()
        let log = dir.appendingPathComponent("args.log")
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        exit 0
        """)
        try DeviceManager.removeSessionFiles(adb: adb, serial: "SERIAL1")
        let lines = logLines(log)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].contains("rm -f"))
        XCTAssertTrue(lines[0].contains(DeviceManager.sessionTokenPath))
        XCTAssertTrue(lines[0].contains(DeviceManager.sessionAckPath))

        let failingAdb = try makeFakeAdb("""
        #!/bin/sh
        echo "rm: permission denied" >&2
        exit 1
        """)
        XCTAssertThrowsError(try DeviceManager.removeSessionFiles(adb: failingAdb, serial: "SERIAL1")) { error in
            guard case DeviceError.sessionCleanupFailed = error else {
                return XCTFail("expected sessionCleanupFailed, got \(error)")
            }
        }
    }

    func testCleanupRemovesSessionFilesAndReportsFailure() throws {
        let dir = try tempDir()
        let log = dir.appendingPathComponent("args.log")
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        exit 0
        """)
        let warning = DeviceManager.cleanup(adb: adb, serial: "SERIAL1")
        XCTAssertNil(warning)
        let lines = logLines(log)
        XCTAssertTrue(lines.contains { $0.contains("rm -f") && $0.contains(DeviceManager.sessionTokenPath) })
        XCTAssertTrue(lines.contains { $0.contains("force-stop") })
        XCTAssertTrue(lines.contains { $0.contains("reverse --remove") })

        let failingAdb = try makeFakeAdb("""
        #!/bin/sh
        case "$*" in
            *" shell rm "*) echo "rm: denied" >&2; exit 1;;
            *) exit 0;;
        esac
        """)
        let failed = DeviceManager.cleanup(adb: failingAdb, serial: "SERIAL1")
        XCTAssertNotNil(failed, "cleanup failure must be reported, not silently ignored")
        XCTAssertTrue(failed?.contains("清理手机端会话文件失败") == true)
    }

    // MARK: Strict ACK validation

    func testSessionAckValidatorRequiresExactSessionIDAndNewline() {
        XCTAssertTrue(SessionAckValidator.matches(validSessionID + "\n", sessionID: validSessionID))
        XCTAssertFalse(SessionAckValidator.matches("0000000000000000\n", sessionID: validSessionID))
        XCTAssertFalse(SessionAckValidator.matches(validSessionID, sessionID: validSessionID))
        XCTAssertFalse(SessionAckValidator.matches(validSessionID + "\n\n", sessionID: validSessionID))
        XCTAssertFalse(SessionAckValidator.matches(" " + validSessionID + "\n", sessionID: validSessionID))
        XCTAssertFalse(SessionAckValidator.matches(validSessionID + "\r\n", sessionID: validSessionID))
        XCTAssertFalse(SessionAckValidator.matches(validSessionID + "\n", sessionID: "not-a-session-id"))
    }

    // MARK: ACK polling (250 ms / 10 s)

    func testSessionAckPollerFrozenIntervalAndTimeout() {
        XCTAssertEqual(SessionAckPoller.interval, 0.25)
        XCTAssertEqual(SessionAckPoller.timeout, 10)
        XCTAssertEqual(GuiAuthTimeouts.frozen.tokenDeliveryTimeout, 10)
    }

    func testSessionAckPollerConfirmsMatchingAck() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf '\(validSessionID)\\n'
        exit 0
        """)
        let result = SessionAckPoller.wait(adb: adb, serial: "SERIAL1", sessionID: validSessionID)
        XCTAssertEqual(result, .confirmed)
    }

    func testSessionAckPollerRetriesUntilAckAppears() throws {
        let dir = try tempDir()
        let counter = dir.appendingPathComponent("count")
        let log = dir.appendingPathComponent("args.log")
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        n=$(cat '\(counter.path)' 2>/dev/null || echo 0)
        n=$((n + 1))
        echo "$n" > '\(counter.path)'
        if [ "$n" -ge 2 ]; then
            printf '\(validSessionID)\\n'
            exit 0
        fi
        echo "cat: \(DeviceManager.sessionAckPath): No such file or directory" >&2
        exit 1
        """)
        let result = SessionAckPoller.wait(adb: adb, serial: "SERIAL1", sessionID: validSessionID,
                                           timeout: 2, interval: 0.03)
        XCTAssertEqual(result, .confirmed)
        XCTAssertGreaterThanOrEqual(logLines(log).count, 2)
    }

    func testSessionAckPollerMismatchFailsImmediately() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf 'ffffffffffffffff\\n'
        exit 0
        """)
        let result = SessionAckPoller.wait(adb: adb, serial: "SERIAL1", sessionID: validSessionID,
                                           timeout: 1, interval: 0.03)
        XCTAssertEqual(result, .mismatch)
    }

    func testSessionAckPollerReadFailureFailsImmediately() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "adb: device offline" >&2
        exit 1
        """)
        let result = SessionAckPoller.wait(adb: adb, serial: "SERIAL1", sessionID: validSessionID,
                                           timeout: 1, interval: 0.03)
        guard case .readFailed(let detail) = result else {
            return XCTFail("expected readFailed, got \(result)")
        }
        XCTAssertTrue(detail.contains("读取手机端确认失败"))
    }

    func testSessionAckPollerTimesOutWhenAckNeverAppears() throws {
        let dir = try tempDir()
        let log = dir.appendingPathComponent("args.log")
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        echo "cat: \(DeviceManager.sessionAckPath): No such file or directory" >&2
        exit 1
        """)
        let start = GuiClock.now()
        // Same code path as the 10 s production timeout, with a shortened timeout to keep tests fast.
        let result = SessionAckPoller.wait(adb: adb, serial: "SERIAL1", sessionID: validSessionID,
                                           timeout: 1.2, interval: 0.02)
        let elapsed = GuiClock.now() - start
        XCTAssertEqual(result, .timeout)
        XCTAssertGreaterThanOrEqual(elapsed, 1.0)
        XCTAssertLessThan(elapsed, 5.0)
        XCTAssertGreaterThanOrEqual(logLines(log).count, 2, "poller must poll repeatedly up to the deadline")
    }

    func testSessionAckPollerHonoursCancellation() throws {
        let dir = try tempDir()
        let log = dir.appendingPathComponent("args.log")
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        exit 1
        """)
        let result = SessionAckPoller.wait(adb: adb, serial: "SERIAL1", sessionID: validSessionID,
                                           timeout: 0.5, interval: 0.05,
                                           isCancelled: { true })
        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(logLines(log).isEmpty)
    }

    // MARK: Local 0600 temporary Token file

    func testLocalTokenFileHas0600PermissionsAndStrictTwoLineContent() throws {
        let token = try SessionToken.csprng(count: 32)
        let url = try TokenFileTransfer.createLocalTokenFile(sessionID: validSessionID, token: token)
        defer { try? TokenFileTransfer.removeLocalTokenFile(url) }

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.uint16Value
        XCTAssertEqual(permissions, 0o600, "local Token temp file must be 0600")

        let content = try Data(contentsOf: url)
        let expected = Data((validSessionID + "\n" + token.hex + "\n").utf8)
        XCTAssertEqual(content, expected)
        XCTAssertEqual(content.count, 82)
    }

    func testLocalTokenFileRejectsInvalidSessionID() throws {
        let token = try SessionToken.csprng(count: 32)
        XCTAssertThrowsError(try TokenFileTransfer.createLocalTokenFile(sessionID: "abc", token: token))
        XCTAssertThrowsError(try TokenFileTransfer.createLocalTokenFile(sessionID: "0123456789ABCDEF", token: token))
    }

    func testLocalTokenFileIsDeletedOnSuccessPath() throws {
        let token = try SessionToken.csprng(count: 32)
        var capturedPath: String?
        let value = try TokenFileTransfer.withLocalTokenFile(sessionID: validSessionID, token: token) { url in
            capturedPath = url.path
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            return 42
        }
        XCTAssertEqual(value, 42)
        let path = try XCTUnwrap(capturedPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "local Token file must be deleted on success")
    }

    func testLocalTokenFileIsDeletedOnFailurePath() throws {
        let token = try SessionToken.csprng(count: 32)
        var capturedPath: String?
        struct SimulatedPushFailure: Error {}
        XCTAssertThrowsError(try TokenFileTransfer.withLocalTokenFile(sessionID: validSessionID, token: token) { url in
            capturedPath = url.path
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            throw SimulatedPushFailure()
        }) { error in
            XCTAssertTrue(error is SimulatedPushFailure)
        }
        let path = try XCTUnwrap(capturedPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "local Token file must be deleted on failure")
    }

    func testRemoveLocalTokenFileIsNoOpWhenAlreadyGone() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("jandmac-missing-\(UUID().uuidString)")
        XCTAssertNoThrow(try TokenFileTransfer.removeLocalTokenFile(missing))
    }

    // MARK: M5-007D-02A-R1 strict pre-Token remote cleanup gate

    func testOldAckCleanupFailureBlocksNewSessionBeforeTokenOrHostStart() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "rm: permission denied" >&2
        exit 1
        """)
        let session = GuiAuthSession()
        let generation = session.beginTokenPreparation()

        let outcome = PreTokenPreparation.cleanRemoteSessionFiles(adb: adb, serial: "SERIAL1")
        guard case .cleanupFailed(let message) = outcome else {
            return XCTFail("cleanup failure must block start, got \(outcome)")
        }
        XCTAssertTrue(message.contains("清理手机端旧会话文件失败"))
        XCTAssertEqual(session.currentState, .preparing, "no Token lifecycle may start on cleanup failure")
        XCTAssertNil(session.currentAttempt, "no Token may be generated when old ACK cleanup failed")
        XCTAssertEqual(session.hostStarted(generation: generation, hostInstanceID: 1, now: 2), [],
                       "Host must not receive a Token when cleanup failed")
        // The caller must not run activation / Host start / push / launch after a cleanup failure.
        var subsequentSteps = 0
        if case .ready = outcome { subsequentSteps += 1 }
        XCTAssertEqual(subsequentSteps, 0)
    }

    func testRemoteCleanupSuccessAllowsActivationAndOldAckCannotMatchNewSession() throws {
        let dir = try tempDir()
        let log = dir.appendingPathComponent("args.log")
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\n' "$*" >> '\(log.path)'
        exit 0
        """)
        let session = GuiAuthSession()
        let generation = session.beginTokenPreparation()

        var cleanupCompleted = false
        let outcome = PreTokenPreparation.cleanRemoteSessionFiles(
            adb: adb, serial: "SERIAL1",
            remove: { adb, serial in
                XCTAssertNil(session.currentAttempt, "cleanup runs before any Token exists")
                try DeviceManager.removeSessionFiles(adb: adb, serial: serial)
                cleanupCompleted = true
            })
        XCTAssertEqual(outcome, .ready)
        XCTAssertTrue(cleanupCompleted)
        XCTAssertTrue(logLines(log).contains { $0.contains("rm -f") && $0.contains(DeviceManager.sessionAckPath) })

        // Only after cleanup succeeds is the Token generated and handed to the Host.
        let attempt = try session.activateToken(generation: generation, now: 10).get()
        XCTAssertEqual(session.hostStarted(generation: generation, hostInstanceID: 4, now: 11),
                       [.writeTokenLine(attempt.token.hex)])
        XCTAssertEqual(session.handleStdoutLine("TOKEN_LOADED gen=1", hostInstanceID: 4, now: 12), [])
        XCTAssertEqual(session.currentState, .awaitingAndroidAck)

        // An old ACK (previous sessionID) must not be accepted for the new session.
        let oldSessionID = "0123456789abcdef"
        XCTAssertFalse(SessionAckValidator.matches(oldSessionID + "\n", sessionID: attempt.sessionID))
        XCTAssertEqual(session.handleAndroidAck(sessionID: oldSessionID, generation: generation,
                                                hostInstanceID: 4, now: 13), [])
        XCTAssertEqual(session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(session.handleAndroidAck(sessionID: attempt.sessionID, generation: generation,
                                                hostInstanceID: 4, now: 14),
                       [.writeControlLine("DELIVERED")])
    }

    // MARK: M5-007D-02A-R1 local temp Token file cleanup failures

    func testLocalTokenFileCleanupFailureOnSuccessPathIsReported() throws {
        let dir = try tempDir()
        let token = try SessionToken.csprng(count: 32)
        var leaked: URL?
        defer {
            _ = chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        XCTAssertThrowsError(try TokenFileTransfer.withLocalTokenFile(
            sessionID: validSessionID, token: token, directory: dir
        ) { url in
            leaked = url
            _ = chmod(dir.path, 0o500)
        }) { error in
            guard case TokenFileTransferError.localCleanupFailed = error else {
                return XCTFail("expected localCleanupFailed, got \(error)")
            }
            XCTAssertTrue(error.localizedDescription.contains("无法删除本地会话凭据文件"))
            XCTAssertFalse(error.localizedDescription.contains(token.hex))
        }
        let url = try XCTUnwrap(leaked)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "file really could not be deleted")
    }

    func testLocalTokenFileBodyAndCleanupFailureReportsBothErrors() throws {
        let dir = try tempDir()
        let token = try SessionToken.csprng(count: 32)
        struct SimulatedPushFailure: LocalizedError {
            let token: String
            var errorDescription: String? { "推送会话凭据失败：adb: error: failed to push" }
        }
        defer {
            _ = chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        XCTAssertThrowsError(try TokenFileTransfer.withLocalTokenFile(
            sessionID: validSessionID, token: token, directory: dir
        ) { url in
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            _ = chmod(dir.path, 0o500)
            throw SimulatedPushFailure(token: token.hex)
        }) { error in
            guard case TokenFileTransferError.operationAndCleanupFailed(let operation, let cleanup) = error else {
                return XCTFail("expected operationAndCleanupFailed, got \(error)")
            }
            XCTAssertTrue(operation.contains("推送会话凭据失败"), "original push error must be preserved")
            XCTAssertTrue(operation.contains("adb: error: failed to push"))
            XCTAssertTrue(cleanup.contains("无法删除本地会话凭据文件") || !cleanup.isEmpty)
            let description = error.localizedDescription
            XCTAssertTrue(description.contains("adb: error: failed to push"), "both failures must be expressed")
            XCTAssertTrue(description.contains("无法删除本地会话凭据文件"))
            XCTAssertFalse(description.contains(token.hex), "error must never contain Token material")
        }
    }
}
