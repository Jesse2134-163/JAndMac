import Darwin
import Foundation
import XCTest
@testable import JAndMacGUI

/// DeviceManager read/remove for the Android retry-exhausted notice file
/// (M5-007D-02B-03-02A). Uses a fake adb shell script so the production adb invocation path runs.
final class RetryExhaustedDeviceManagerTests: XCTestCase {
    private let validSessionID = "0123456789abcdef"

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jandmac-retry-exhausted-test-\(UUID().uuidString)")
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

    // MARK: readRetryExhausted

    func testReadRetryExhaustedReturnsRawContentWithoutTrimming() throws {
        let logDir = try tempDir()
        let log = logDir.appendingPathComponent("args.log")
        // Content deliberately has a trailing space before LF; raw bytes must come back untouched.
        let raw = validSessionID + " \n"
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        if [ "$3" = "shell" ] && [ "$4" = "cat" ] && [ "$5" = "\(DeviceManager.sessionRetryExhaustedPath)" ]; then
            printf '\(raw)'
            exit 0
        fi
        exit 1
        """)
        let content = try DeviceManager.readRetryExhausted(adb: adb, serial: "SERIAL1")
        XCTAssertEqual(content, raw, "raw content must be returned verbatim, never trimmed")
        XCTAssertEqual(content?.utf8.count, 18)
        let lines = logLines(log)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].contains("cat \(DeviceManager.sessionRetryExhaustedPath)"))
    }

    func testReadRetryExhaustedMissingFileReturnsNil() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "cat: \(DeviceManager.sessionRetryExhaustedPath): No such file or directory" >&2
        exit 1
        """)
        XCTAssertNil(try DeviceManager.readRetryExhausted(adb: adb, serial: "SERIAL1"))
    }

    func testReadRetryExhaustedOtherAdbFailureThrows() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "adb: device offline" >&2
        exit 1
        """)
        XCTAssertThrowsError(try DeviceManager.readRetryExhausted(adb: adb, serial: "SERIAL1")) { error in
            guard case DeviceError.retryExhaustedReadFailed = error else {
                return XCTFail("expected retryExhaustedReadFailed, got \(error)")
            }
            XCTAssertTrue(error.localizedDescription.contains("读取手机端认证重试耗尽通知失败"))
            XCTAssertFalse(error.localizedDescription.contains(DeviceManager.sessionRetryExhaustedPath))
        }
    }

    func testReadRetryExhaustedEmptySerialFailsWithoutRunningAdb() throws {
        let logDir = try tempDir()
        let log = logDir.appendingPathComponent("args.log")
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        exit 0
        """)
        XCTAssertThrowsError(try DeviceManager.readRetryExhausted(adb: adb, serial: "")) { error in
            guard case DeviceError.retryExhaustedReadFailed = error else {
                return XCTFail("expected retryExhaustedReadFailed, got \(error)")
            }
        }
        XCTAssertTrue(logLines(log).isEmpty, "no adb call may be made for an empty serial")
    }

    // MARK: removeRetryExhaustedFile

    func testRemoveRetryExhaustedTargetsOnlyRetryExhaustedPath() throws {
        let logDir = try tempDir()
        let log = logDir.appendingPathComponent("args.log")
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        exit 0
        """)
        try DeviceManager.removeRetryExhaustedFile(adb: adb, serial: "SERIAL1")
        let lines = logLines(log)
        XCTAssertEqual(lines.count, 1, "removeRetryExhaustedFile must issue a single adb call")
        let line = lines[0]
        let parts = line.split(separator: " ").map(String.init)
        XCTAssertTrue(line.contains("rm -f"))
        XCTAssertTrue(parts.contains("-s"))
        XCTAssertTrue(parts.contains("SERIAL1"))
        XCTAssertTrue(parts.contains("rm"))
        XCTAssertTrue(parts.contains("-f"))
        // The Token path string is a prefix of the retry-exhausted path, so compare whole args.
        let pathArgs = parts.filter { $0.hasPrefix(DeviceManager.appFilesDir) }
        XCTAssertEqual(pathArgs, [DeviceManager.sessionRetryExhaustedPath],
                       "only the retry-exhausted path may be passed to rm -f")
        XCTAssertFalse(parts.contains(DeviceManager.sessionTokenPath),
                       "must never remove the Token file")
        XCTAssertFalse(parts.contains(DeviceManager.sessionAckPath),
                       "must never remove the ACK file")
    }

    func testRemoveRetryExhaustedLeavesTokenAndAckUntouchedAndIsIdempotent() throws {
        // Stateful fake adb: removes only the requested basename from a local store directory,
        // mirroring `rm -f <path>` semantics.
        let store = try tempDir()
        let tokenFile = store.appendingPathComponent(".jandmac-session")
        let ackFile = store.appendingPathComponent(".jandmac-session.ack")
        let retryFile = store.appendingPathComponent(".jandmac-session.retry-exhausted")
        try "\(validSessionID)\n\(String(repeating: "ab", count: 32))\n"
            .write(to: tokenFile, atomically: true, encoding: .utf8)
        try (validSessionID + "\n").write(to: ackFile, atomically: true, encoding: .utf8)
        try (validSessionID + "\n").write(to: retryFile, atomically: true, encoding: .utf8)

        let adb = try makeFakeAdb("""
        #!/bin/sh
        last=""
        for a in "$@"; do last="$a"; done
        rm -f '\(store.path)'/"$(basename "$last")"
        exit 0
        """)

        try DeviceManager.removeRetryExhaustedFile(adb: adb, serial: "SERIAL1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: retryFile.path),
                       "notice file must be removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tokenFile.path),
                      "Token file must not be touched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ackFile.path),
                      "ACK file must not be touched")

        // Missing notice file: rm -f exits 0, removal is idempotent.
        XCTAssertNoThrow(try DeviceManager.removeRetryExhaustedFile(adb: adb, serial: "SERIAL1"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tokenFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ackFile.path))
    }

    func testRemoveRetryExhaustedFailureThrows() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "rm: Permission denied" >&2
        exit 1
        """)
        XCTAssertThrowsError(try DeviceManager.removeRetryExhaustedFile(adb: adb, serial: "SERIAL1")) { error in
            guard case DeviceError.retryExhaustedRemoveFailed = error else {
                return XCTFail("expected retryExhaustedRemoveFailed, got \(error)")
            }
            XCTAssertTrue(error.localizedDescription.contains("删除手机端认证重试耗尽通知失败"))
        }
    }

    func testRemoveRetryExhaustedEmptySerialFailsWithoutRunningAdb() throws {
        let logDir = try tempDir()
        let log = logDir.appendingPathComponent("args.log")
        let adb = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        exit 0
        """)
        XCTAssertThrowsError(try DeviceManager.removeRetryExhaustedFile(adb: adb, serial: "")) { error in
            guard case DeviceError.retryExhaustedRemoveFailed = error else {
                return XCTFail("expected retryExhaustedRemoveFailed, got \(error)")
            }
        }
        XCTAssertTrue(logLines(log).isEmpty, "no adb call may be made for an empty serial")
    }

    // MARK: R1 error classification (adb transport errors vs explicit missing target file)

    func testReadRetryExhaustedDeviceNotFoundThrowsInsteadOfNil() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "error: device 'SERIAL1' not found" >&2
        exit 1
        """)
        XCTAssertThrowsError(try DeviceManager.readRetryExhausted(adb: adb, serial: "SERIAL1")) { error in
            guard case DeviceError.retryExhaustedReadFailed = error else {
                return XCTFail("expected retryExhaustedReadFailed, got \(error)")
            }
            XCTAssertTrue(error.localizedDescription.contains("not found"))
        }
    }

    func testReadRetryExhaustedDeviceOfflineThrowsInsteadOfNil() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "error: device offline" >&2
        exit 1
        """)
        XCTAssertThrowsError(try DeviceManager.readRetryExhausted(adb: adb, serial: "SERIAL1")) { error in
            guard case DeviceError.retryExhaustedReadFailed = error else {
                return XCTFail("expected retryExhaustedReadFailed, got \(error)")
            }
        }
    }

    func testReadRetryExhaustedOtherCatErrorThrows() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "cat: \(DeviceManager.sessionRetryExhaustedPath): Permission denied" >&2
        exit 1
        """)
        XCTAssertThrowsError(try DeviceManager.readRetryExhausted(adb: adb, serial: "SERIAL1")) { error in
            guard case DeviceError.retryExhaustedReadFailed = error else {
                return XCTFail("expected retryExhaustedReadFailed, got \(error)")
            }
        }
    }

    func testReadRetryExhaustedMissingMessageForDifferentPathThrows() throws {
        // A missing-file message that does not name the exact target path must not be trusted.
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "cat: /sdcard/Android/data/dev.jandmac/files/.other-file: No such file or directory" >&2
        exit 1
        """)
        XCTAssertThrowsError(try DeviceManager.readRetryExhausted(adb: adb, serial: "SERIAL1")) { error in
            guard case DeviceError.retryExhaustedReadFailed = error else {
                return XCTFail("expected retryExhaustedReadFailed, got \(error)")
            }
        }
    }

    func testReadRetryExhaustedCommandLaunchFailureThrowsReadFailed() throws {
        let missingAdb = FileManager.default.temporaryDirectory
            .appendingPathComponent("jandmac-missing-adb-\(UUID().uuidString)")
        XCTAssertThrowsError(try DeviceManager.readRetryExhausted(adb: missingAdb, serial: "SERIAL1")) { error in
            guard case DeviceError.retryExhaustedReadFailed = error else {
                return XCTFail("expected retryExhaustedReadFailed, got \(error)")
            }
        }
    }

    func testRemoveRetryExhaustedDeviceNotFoundThrows() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "error: device 'SERIAL1' not found" >&2
        exit 1
        """)
        XCTAssertThrowsError(try DeviceManager.removeRetryExhaustedFile(adb: adb, serial: "SERIAL1")) { error in
            guard case DeviceError.retryExhaustedRemoveFailed = error else {
                return XCTFail("expected retryExhaustedRemoveFailed, got \(error)")
            }
        }
    }

    func testRemoveRetryExhaustedDeviceOfflineThrows() throws {
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "error: device offline" >&2
        exit 1
        """)
        XCTAssertThrowsError(try DeviceManager.removeRetryExhaustedFile(adb: adb, serial: "SERIAL1")) { error in
            guard case DeviceError.retryExhaustedRemoveFailed = error else {
                return XCTFail("expected retryExhaustedRemoveFailed, got \(error)")
            }
        }
    }

    func testRemoveRetryExhaustedNonZeroWithMissingTextStillThrows() throws {
        // Text-based tolerance is gone: only exit status 0 counts as success.
        let adb = try makeFakeAdb("""
        #!/bin/sh
        echo "rm: \(DeviceManager.sessionRetryExhaustedPath): No such file or directory" >&2
        exit 1
        """)
        XCTAssertThrowsError(try DeviceManager.removeRetryExhaustedFile(adb: adb, serial: "SERIAL1")) { error in
            guard case DeviceError.retryExhaustedRemoveFailed = error else {
                return XCTFail("expected retryExhaustedRemoveFailed, got \(error)")
            }
        }
    }

    func testRemoveRetryExhaustedCommandLaunchFailureThrowsRemoveFailed() throws {
        let missingAdb = FileManager.default.temporaryDirectory
            .appendingPathComponent("jandmac-missing-adb-\(UUID().uuidString)")
        XCTAssertThrowsError(try DeviceManager.removeRetryExhaustedFile(adb: missingAdb, serial: "SERIAL1")) { error in
            guard case DeviceError.retryExhaustedRemoveFailed = error else {
                return XCTFail("expected retryExhaustedRemoveFailed, got \(error)")
            }
        }
    }
}
