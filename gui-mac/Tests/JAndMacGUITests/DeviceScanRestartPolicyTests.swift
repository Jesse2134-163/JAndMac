import Darwin
import Foundation
import XCTest
@testable import JAndMacGUI

/// Device-polling adb server restart policy.
///
/// Background polling must never `adb kill-server`: the old 1.5 s poll did so on an `adb devices`
/// timeout and cut reverse tunnels of live external sessions while USB video traffic slowed the
/// scan. Only an explicit user refresh may ask for a restart, and only when no Host is listening
/// on the session port and no forward/reverse tunnel is reported. Uses fake adb scripts so the
/// production invocation path runs.
final class DeviceScanRestartPolicyTests: XCTestCase {

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jandmac-scan-policy-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Creates a fake adb shell script; `__LOG__` in the script is replaced with the log path.
    private func makeFakeAdb(_ script: String) throws -> (adb: URL, log: URL) {
        let dir = try tempDir()
        let log = dir.appendingPathComponent("args.log")
        let url = dir.appendingPathComponent("adb")
        try script.replacingOccurrences(of: "__LOG__", with: log.path)
            .write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return (url, log)
    }

    private func logLines(_ url: URL) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.components(separatedBy: .newlines).filter { !$0.isEmpty }
    }

    /// Binds and listens on an ephemeral loopback port; the returned port has a LISTEN socket
    /// until the fd is closed.
    private func makeListener() throws -> (fd: Int32, port: Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "test", code: 1) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else { close(fd); throw NSError(domain: "test", code: 2) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard named == 0 else { close(fd); throw NSError(domain: "test", code: 3) }
        return (fd, Int(UInt16(bigEndian: addr.sin_port)))
    }

    private func freePort() throws -> Int {
        let listener = try makeListener()
        close(listener.fd)
        return listener.port
    }

    private func assertThrows(_ expression: @autoclosure () throws -> Any,
                              contains fragment: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            XCTAssertTrue(error.localizedDescription.contains(fragment),
                          "expected '\(fragment)' in '\(error.localizedDescription)'",
                          file: file, line: line)
        }
    }

    // MARK: Background polling

    func testBackgroundScanNeverRestartsServerOnFailure() throws {
        let (adb, log) = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '__LOG__'
        exit 1
        """)
        let port = try freePort()
        XCTAssertThrowsError(try DeviceManager.scanSerials(adb: adb, serials: ["SERIAL1"], port: port))
        let lines = logLines(log)
        XCTAssertEqual(lines, ["devices", "devices"], "polling retries once and never touches the server")
        XCTAssertFalse(lines.contains { $0.contains("kill-server") })
        XCTAssertFalse(lines.contains { $0.contains("forward") || $0.contains("reverse") })
    }

    func testBackgroundScanThrowsPlainErrorWithoutRestartHint() throws {
        let (adb, log) = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '__LOG__'
        echo "error: device offline" >&2
        exit 1
        """)
        let port = try freePort()
        assertThrows(try DeviceManager.scanSerials(adb: adb, serials: ["SERIAL1"], port: port),
                     contains: "device offline")
        XCTAssertFalse(logLines(log).contains("kill-server"))
    }

    // MARK: Explicit refresh restart guard

    func testExplicitRefreshRestartsServerOnlyWhenIdle() throws {
        let (adb, log) = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '__LOG__'
        case "$*" in
          "forward --list") exit 0 ;;
          "-s SERIAL1 reverse --list") exit 0 ;;
          "devices") exit 1 ;;
          "kill-server") exit 0 ;;
        esac
        exit 0
        """)
        let port = try freePort()
        XCTAssertThrowsError(try DeviceManager.scanSerials(adb: adb, serials: ["SERIAL1"],
                                                          allowServerRestart: true, port: port))
        let lines = logLines(log)
        XCTAssertEqual(lines.filter { $0 == "devices" }.count, 2)
        XCTAssertEqual(lines.filter { $0 == "kill-server" }.count, 1, "idle server may be restarted")
        let killIndex = try XCTUnwrap(lines.firstIndex(of: "kill-server"))
        let secondDevicesIndex = try XCTUnwrap(lines.lastIndex(of: "devices"))
        XCTAssertLessThan(killIndex, secondDevicesIndex, "restart happens between the two scan attempts")
    }

    func testExplicitRefreshSkipsRestartWhenForwardTunnelExists() throws {
        let (adb, log) = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '__LOG__'
        case "$*" in
          "forward --list") echo "SERIAL1 tcp:8080 tcp:8080"; exit 0 ;;
          "devices") exit 1 ;;
          "kill-server") exit 0 ;;
        esac
        exit 0
        """)
        let port = try freePort()
        assertThrows(try DeviceManager.scanSerials(adb: adb, serials: ["SERIAL1"],
                                                   allowServerRestart: true, port: port),
                     contains: "已跳过重启 adb 服务")
        let lines = logLines(log)
        XCTAssertFalse(lines.contains("kill-server"))
        XCTAssertFalse(lines.contains { $0.contains("reverse") }, "forward tunnel already decided")
    }

    func testExplicitRefreshSkipsRestartWhenReverseTunnelExists() throws {
        let (adb, log) = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '__LOG__'
        case "$*" in
          "forward --list") exit 0 ;;
          "-s SERIAL1 reverse --list") echo "SERIAL1 tcp:27183 tcp:27183"; exit 0 ;;
          "devices") exit 1 ;;
          "kill-server") exit 0 ;;
        esac
        exit 0
        """)
        let port = try freePort()
        assertThrows(try DeviceManager.scanSerials(adb: adb, serials: ["SERIAL1"],
                                                   allowServerRestart: true, port: port),
                     contains: "已跳过重启 adb 服务")
        let lines = logLines(log)
        XCTAssertFalse(lines.contains("kill-server"))
    }

    func testExplicitRefreshSkipsRestartWhenTunnelCheckFails() throws {
        let (adb, log) = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '__LOG__'
        case "$*" in
          "forward --list") echo "error: cannot connect to daemon" >&2; exit 1 ;;
          "devices") exit 1 ;;
          "kill-server") exit 0 ;;
        esac
        exit 0
        """)
        let port = try freePort()
        assertThrows(try DeviceManager.scanSerials(adb: adb, serials: ["SERIAL1"],
                                                   allowServerRestart: true, port: port),
                     contains: "无法确认 adb 服务空闲")
        let lines = logLines(log)
        XCTAssertFalse(lines.contains("kill-server"), "unknown state must never allow a restart")
    }

    func testExplicitRefreshSkipsRestartWhenSessionPortIsListening() throws {
        let listener = try makeListener()
        defer { close(listener.fd) }
        XCTAssertTrue(DeviceManager.isLocalPortListening(port: listener.port))
        let (adb, log) = try makeFakeAdb("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '__LOG__'
        case "$*" in
          "devices") exit 1 ;;
          "kill-server") exit 0 ;;
        esac
        exit 0
        """)
        assertThrows(try DeviceManager.scanSerials(adb: adb, serials: ["SERIAL1"],
                                                   allowServerRestart: true, port: listener.port),
                     contains: "已跳过重启 adb 服务")
        let lines = logLines(log)
        XCTAssertEqual(lines, ["devices", "devices"],
                       "a listening Host short-circuits before any adb tunnel query")
        XCTAssertFalse(lines.contains("kill-server"))
    }

    func testIsLocalPortListeningFalseForClosedPort() throws {
        let port = try freePort()
        XCTAssertFalse(DeviceManager.isLocalPortListening(port: port))
    }

    // MARK: serverUse classification

    func testServerUseReportsActiveTunnelAndIdle() throws {
        let port = try freePort()
        let (activeAdb, _) = try makeFakeAdb("""
        #!/bin/sh
        case "$*" in
          "forward --list") exit 0 ;;
          "-s SERIAL1 reverse --list") echo "SERIAL1 tcp:27183 tcp:27183"; exit 0 ;;
        esac
        exit 0
        """)
        let active = DeviceManager.serverUse(adb: activeAdb, serials: ["SERIAL1"], port: port)
        guard case .active(let reason) = active else {
            XCTFail("expected active, got \(active)")
            return
        }
        XCTAssertTrue(reason.contains("reverse"))

        let (idleAdb, _) = try makeFakeAdb("""
        #!/bin/sh
        exit 0
        """)
        XCTAssertEqual(DeviceManager.serverUse(adb: idleAdb, serials: ["SERIAL1"], port: port), .idle)
    }

    func testServerUseWithoutCachedSerialDetectsReverseTunnel() throws {
        let port = try freePort()
        let (adb, _) = try makeFakeAdb("""
        #!/bin/sh
        case "$*" in
          "forward --list") exit 0 ;;
          "reverse --list") echo "SERIAL1 tcp:27183 tcp:27183"; exit 0 ;;
        esac
        exit 0
        """)
        let use = DeviceManager.serverUse(adb: adb, serials: [], port: port)
        guard case .active(let reason) = use else {
            XCTFail("expected active, got \(use)")
            return
        }
        XCTAssertTrue(reason.contains("reverse"))
    }

    func testServerUseWithoutCachedSerialSkipsRestartWhenReverseListFails() throws {
        let port = try freePort()
        let (adb, _) = try makeFakeAdb("""
        #!/bin/sh
        case "$*" in
          "forward --list") exit 0 ;;
          "reverse --list") echo "error: no devices/emulators found" >&2; exit 1 ;;
        esac
        exit 0
        """)
        let use = DeviceManager.serverUse(adb: adb, serials: [], port: port)
        guard case .unknown = use else {
            XCTFail("expected unknown, got \(use)")
            return
        }
    }
}
