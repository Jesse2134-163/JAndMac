import Darwin
import Foundation
import XCTest
@testable import JAndMacGUI

/// Real-subprocess coverage for GUI -> Host same-pipe Token redelivery.
/// HostProcess talks to the actual `jandmac run` binary over real stdin/stdout pipes;
/// the Host is never mocked and no test hook simulates its TokenInputReader.
final class RealHostRedeliveryTests: XCTestCase {
    private func locateRealHost() throws -> URL {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["JANDMAC_HOST_BINARY"],
           fm.isExecutableFile(atPath: env) {
            return URL(fileURLWithPath: env)
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // JAndMacGUITests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // gui-mac
            .deletingLastPathComponent() // repository root
        let hostRoot = repoRoot.appendingPathComponent("host-mac")
        let candidates = [
            hostRoot.appendingPathComponent(".build/debug/jandmac"),
            hostRoot.appendingPathComponent(".build/out/Products/Debug/jandmac"),
            hostRoot.appendingPathComponent(".build/release/jandmac"),
            hostRoot.appendingPathComponent(".build/out/Products/Release/jandmac"),
            hostRoot.appendingPathComponent("build/JAndMacHost.app/Contents/MacOS/jandmac"),
        ]
        if let found = candidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) {
            return found
        }
        // Fallback: build the real Host on demand so this test can never silently become a mock.
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        build.arguments = ["swift", "build", "--package-path", hostRoot.path, "--disable-sandbox"]
        build.standardOutput = FileHandle.nullDevice
        build.standardError = FileHandle.nullDevice
        try build.run()
        build.waitUntilExit()
        guard build.terminationStatus == 0,
              let built = candidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) else {
            throw NSError(domain: "JAndMacGUITests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "unable to build real jandmac host binary"])
        }
        return built
    }

    private func connectLoopback(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "JAndMacGUITests", code: 2, userInfo: [NSLocalizedDescriptionKey: "socket failed"])
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            close(fd)
            throw NSError(domain: "JAndMacGUITests", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "connect failed: errno \(errno)"])
        }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base + sent, raw.count - sent, 0)
                if n > 0 {
                    sent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    private func readExact(_ fd: Int32, _ count: Int) -> Data? {
        var out = Data(count: count)
        var got = 0
        while got < count {
            let n = out.withUnsafeMutableBytes { raw -> Int in
                recv(fd, raw.baseAddress! + got, count - got, 0)
            }
            if n > 0 {
                got += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return out
    }

    private func authFrame(_ token: [UInt8]) -> Data {
        precondition(token.count == 32)
        var d = Data([0x06, 0x00, 0x00, 0x00, 0x23, 0x01, 0x00, 0x20])
        d.append(contentsOf: token)
        return d
    }

    private func readErrorCode(_ fd: Int32) -> UInt16? {
        guard let header = readExact(fd, 5), header[0] == 0x83 else { return nil }
        let length = Int(header[1]) << 24 | Int(header[2]) << 16 | Int(header[3]) << 8 | Int(header[4])
        guard length >= 2, let payload = readExact(fd, length) else { return nil }
        return UInt16(payload[0]) << 8 | UInt16(payload[1])
    }

    /// GUI HostProcess + GuiAuthSession against the real Host:
    /// Token A is loaded/delivered, a wrong-token AUTH triggers `AUTH_FAILED`,
    /// the GUI redelivers via INVALIDATE + Token B on the SAME stdin pipe
    /// (budget of one per start), the new TOKEN_LOADED is acknowledged with DELIVERED,
    /// and Token B authenticates to AUTH_OK (still not SESSION_ONLINE / running).
    func testRealHostSamePipeTokenRedeliveryThroughHostProcess() throws {
        let host = try locateRealHost()
        let auth = GuiAuthSession()
        let attemptA = try auth.startNewSession(now: GuiClock.now()).get()
        let proc = HostProcess()

        let lock = NSLock()
        var stdoutLines: [String] = []
        var stderrLines: [String] = []
        var hostPort: UInt16?
        var tokenLoadedCount = 0
        var tokenDeliveredCount = 0
        var writeFailures = 0
        var unknownActions: [String] = []
        // Set once the scenario reached AUTH_OK: subsequent Host shutdown lines are still
        // recorded for assertions but must not drive the GUI state machine/cleanup actions.
        var tearingDown = false

        let listening = expectation(description: "host listening")
        let tokenADelivered = expectation(description: "Token A delivered")
        let authFailed = expectation(description: "wrong-token AUTH_FAILED observed")
        let tokenBLoaded = expectation(description: "new TOKEN_LOADED for Token B")
        let tokenBDelivered = expectation(description: "Token B delivered")
        let authOK = expectation(description: "AUTH_OK for Token B")
        let exited = expectation(description: "host exited")

        func apply(_ actions: [AuthAction]) {
            for action in actions {
                switch action {
                case .writeTokenLine(let hex):
                    if !proc.writeLine(hex) { writeFailures += 1 }
                case .writeControlLine(let control):
                    if !proc.writeLine(control) { writeFailures += 1 }
                case .closeStdin:
                    proc.closeStdin()
                case .stopHost:
                    unknownActions.append("unexpected stopHost during redelivery")
                }
            }
        }

        proc.onStdoutLine = { line in
            lock.lock(); stdoutLines.append(line); lock.unlock()
            if tearingDown { return }
            if line.contains("listening on 127.0.0.1:"),
               let range = line.range(of: "listening on 127.0.0.1:") {
                let portText = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if hostPort == nil, let parsed = UInt16(portText) {
                    hostPort = parsed
                    listening.fulfill()
                }
            }
            // Only stdout status lines drive the GUI state machine.
            let actions = auth.handleStdoutLine(line, hostInstanceID: proc.instanceID, now: GuiClock.now())
            apply(actions)
            switch HostStatusParser.parse(line) {
            case .tokenLoaded:
                tokenLoadedCount += 1
                if tokenLoadedCount == 2 { tokenBLoaded.fulfill() }
            case .tokenDelivered:
                tokenDeliveredCount += 1
                if tokenDeliveredCount == 1 { tokenADelivered.fulfill() }
                if tokenDeliveredCount == 2 { tokenBDelivered.fulfill() }
            case .authFailed:
                authFailed.fulfill()
            case .authOK:
                authOK.fulfill()
            default:
                break
            }
        }
        proc.onStderrLine = { line in
            lock.lock(); stderrLines.append(line); lock.unlock()
        }

        try proc.start(executable: host, arguments: ["run", "--port", "0", "--no-input"], logURL: nil,
                       onLine: { _ in }, onExit: { _ in exited.fulfill() })
        defer { proc.stop(timeout: 3) }

        let startActions = auth.hostStarted(generation: attemptA.generation,
                                            hostInstanceID: proc.instanceID, now: GuiClock.now())
        apply(startActions)
        wait(for: [listening, tokenADelivered], timeout: 20)

        let port = try XCTUnwrap(hostPort, "Host never reported a listening port. stdout=\(stdoutLines)")

        // A wrong token makes the Host emit AUTH_FAILED attempts=1/3; the GUI must then
        // send INVALIDATE + Token B over the same stdin pipe (its single per-start redelivery).
        let fdWrong = try connectLoopback(port: port)
        defer { close(fdWrong) }
        let wrongToken = [UInt8](repeating: 0xAA, count: 32)
        XCTAssertTrue(sendAll(fdWrong, authFrame(wrongToken)))
        XCTAssertEqual(readErrorCode(fdWrong), 0x0002)

        wait(for: [authFailed, tokenBLoaded, tokenBDelivered], timeout: 20)
        let attemptB = try XCTUnwrap(auth.currentAttempt)
        XCTAssertNotEqual(attemptB.generation, attemptA.generation)
        XCTAssertNotEqual(attemptB.sessionID, attemptA.sessionID)
        XCTAssertNotEqual(attemptB.token.bytes, attemptA.token.bytes)
        XCTAssertEqual(auth.currentState, .tokenDelivered)
        XCTAssertEqual(auth.currentAttempt?.hostInstanceID, proc.instanceID,
                       "redelivery must stay bound to the same Host instance")

        // Token B on the same Host connection authenticates; AUTH_OK is stdout-only.
        let fdB = try connectLoopback(port: port)
        defer { close(fdB) }
        XCTAssertTrue(sendAll(fdB, authFrame(attemptB.token.bytes)))
        wait(for: [authOK], timeout: 15)
        XCTAssertEqual(auth.currentState, .authenticated)
        XCTAssertNotEqual(auth.currentState, .sessionOnline)
        XCTAssertFalse(auth.currentState.isRunning)

        tearingDown = true
        proc.stop(timeout: 3)
        wait(for: [exited], timeout: 10)

        lock.lock()
        let out = stdoutLines
        let err = stderrLines
        lock.unlock()

        XCTAssertEqual(writeFailures, 0, "stdin writes failed: \(unknownActions)")
        XCTAssertEqual(tokenLoadedCount, 2, "Token A and Token B must each produce TOKEN_LOADED")
        XCTAssertEqual(tokenDeliveredCount, 2, "both DELIVERED control lines must be observed")
        XCTAssertTrue(out.contains(where: { $0.contains("TOKEN_INVALIDATED") }),
                      "INVALIDATE must be processed by the Host before Token B loads")
        XCTAssertTrue(out.contains(where: { $0.contains("AUTH_OK") }))

        // Ordering: Token A loaded -> invalidated -> Token B loaded -> AUTH_OK.
        let joined = out.joined(separator: "\n")
        let firstLoad = try XCTUnwrap(out.firstIndex(where: { $0.contains("TOKEN_LOADED") }))
        let invalidatedIndex = try XCTUnwrap(out.firstIndex(where: { $0.contains("TOKEN_INVALIDATED") }))
        let secondLoad = try XCTUnwrap(out.indices.dropFirst(firstLoad + 1)
            .first(where: { out[$0].contains("TOKEN_LOADED") }))
        let authOKIndex = try XCTUnwrap(out.firstIndex(where: { $0.contains("AUTH_OK") }))
        XCTAssertLessThan(firstLoad, invalidatedIndex)
        XCTAssertLessThan(invalidatedIndex, secondLoad)
        XCTAssertLessThan(secondLoad, authOKIndex)

        // No Token material ever reaches stdout/stderr/log lines.
        let hexA = attemptA.token.hex
        let hexB = attemptB.token.hex
        XCTAssertFalse(joined.contains(hexA), "Token A leaked to stdout")
        XCTAssertFalse(joined.contains(hexB), "Token B leaked to stdout")
        let errJoined = err.joined(separator: "\n")
        XCTAssertFalse(errJoined.contains(hexA), "Token A leaked to stderr")
        XCTAssertFalse(errJoined.contains(hexB), "Token B leaked to stderr")
    }
}
