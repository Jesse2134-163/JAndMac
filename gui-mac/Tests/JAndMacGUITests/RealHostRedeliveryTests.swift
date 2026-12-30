import Darwin
import Foundation
import XCTest
@testable import JAndMacGUI

/// Thread-safe holder for all state shared between the test thread and HostProcess callbacks.
/// Every accessor locks; value-type snapshots are returned so callers can never mutate internals.
/// No method performs I/O, waits on expectations or calls back into HostProcess while locked.
private final class RealHostTestState {
    struct Snapshot {
        let stdoutLines: [String]
        let stderrLines: [String]
        let hostPort: UInt16?
        let tokenLoadedCount: Int
        let tokenDeliveredCount: Int
        let authFailedCount: Int
        let authOKCount: Int
        let writeFailures: Int
        let unknownActions: [String]
    }

    struct StatusEvents {
        var listening = false
        var secondTokenLoaded = false
        var firstTokenDelivered = false
        var secondTokenDelivered = false
        var firstAuthFailed = false
        var firstAuthOK = false
    }

    private let lock = NSLock()
    private var stdoutLines: [String] = []
    private var stderrLines: [String] = []
    private var hostPort: UInt16?
    private var tokenLoadedCount = 0
    private var tokenDeliveredCount = 0
    private var authFailedCount = 0
    private var authOKCount = 0
    private var writeFailures = 0
    private var unknownActions: [String] = []
    private var tearingDown = false
    private var exitFulfilled = false

    /// Records the stdout line and returns whether it should drive the auth state machine.
    /// Once teardown has started, lines are still recorded for final assertions but ignored.
    func admitStdout(_ line: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        stdoutLines.append(line)
        return !tearingDown
    }

    func recordStderr(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        stderrLines.append(line)
    }

    /// Updates counters/port from one Host status line and reports one-shot expectation events.
    func noteStatus(_ status: HostStatus?, parsedPort: UInt16?) -> StatusEvents {
        lock.lock(); defer { lock.unlock() }
        var events = StatusEvents()
        if let parsedPort, hostPort == nil {
            hostPort = parsedPort
            events.listening = true
        }
        switch status {
        case .tokenLoaded:
            tokenLoadedCount += 1
            if tokenLoadedCount == 2 { events.secondTokenLoaded = true }
        case .tokenDelivered:
            tokenDeliveredCount += 1
            if tokenDeliveredCount == 1 { events.firstTokenDelivered = true }
            if tokenDeliveredCount == 2 { events.secondTokenDelivered = true }
        case .authFailed:
            authFailedCount += 1
            if authFailedCount == 1 { events.firstAuthFailed = true }
        case .authOK:
            authOKCount += 1
            if authOKCount == 1 { events.firstAuthOK = true }
        default:
            break
        }
        return events
    }

    func recordWriteFailure() {
        lock.lock(); defer { lock.unlock() }
        writeFailures += 1
    }

    func recordUnknownAction(_ action: String) {
        lock.lock(); defer { lock.unlock() }
        unknownActions.append(action)
    }

    func beginTearDown() {
        lock.lock(); defer { lock.unlock() }
        tearingDown = true
    }

    /// Returns true exactly once, so the exit expectation can never be over-fulfilled.
    func claimExitFulfillment() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !exitFulfilled else { return false }
        exitFulfilled = true
        return true
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(stdoutLines: stdoutLines, stderrLines: stderrLines, hostPort: hostPort,
                        tokenLoadedCount: tokenLoadedCount, tokenDeliveredCount: tokenDeliveredCount,
                        authFailedCount: authFailedCount, authOKCount: authOKCount,
                        writeFailures: writeFailures, unknownActions: unknownActions)
    }
}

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

        let state = RealHostTestState()
        // Serial event pipeline: every stdout line (auth state machine + stdin writes) and
        // stderr line is processed on this queue, so teardown can use it as a barrier.
        let eventQueue = DispatchQueue(label: "dev.jandmac.realhost.test.events")

        let listening = expectation(description: "host listening")
        let tokenADelivered = expectation(description: "Token A delivered")
        let authFailed = expectation(description: "wrong-token AUTH_FAILED observed")
        let tokenBLoaded = expectation(description: "new TOKEN_LOADED for Token B")
        let tokenBDelivered = expectation(description: "Token B delivered")
        let authOK = expectation(description: "AUTH_OK for Token B")
        let exited = expectation(description: "host exited")

        // Performs HostProcess I/O without holding the state lock; state updates lock internally.
        func apply(_ actions: [AuthAction]) {
            for action in actions {
                switch action {
                case .writeTokenLine(let hex):
                    if !proc.writeLine(hex) { state.recordWriteFailure() }
                case .writeControlLine(let control):
                    if !proc.writeLine(control) { state.recordWriteFailure() }
                case .closeStdin:
                    proc.closeStdin()
                case .stopHost:
                    state.recordUnknownAction("unexpected stopHost during redelivery")
                }
            }
        }

        // Host lines arrive asynchronously; queue them onto `eventQueue` and return immediately.
        // All auth processing, HostProcess writes and expectation fulfills happen serially there,
        // never under the state lock.
        proc.onStdoutLine = { line in
            eventQueue.async {
                guard state.admitStdout(line) else { return }
                let parsedPort: UInt16? = {
                    guard let range = line.range(of: "listening on 127.0.0.1:") else { return nil }
                    let portText = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                    return UInt16(portText)
                }()
                // Only stdout status lines drive the GUI state machine. TOKEN_LOADED only
                // moves to awaitingAndroidAck; this test simulates the Android ACK for the
                // current attempt so the state machine emits DELIVERED to the real Host.
                let status = HostStatusParser.parse(line)
                var actions = auth.handleStdoutLine(line, hostInstanceID: proc.instanceID, now: GuiClock.now())
                if case .tokenLoaded = status, let current = auth.currentAttempt {
                    actions += auth.handleAndroidAck(sessionID: current.sessionID,
                                                     generation: current.generation,
                                                     hostInstanceID: proc.instanceID,
                                                     now: GuiClock.now())
                }
                let events = state.noteStatus(status, parsedPort: parsedPort)
                apply(actions)
                if events.listening { listening.fulfill() }
                if events.secondTokenLoaded { tokenBLoaded.fulfill() }
                if events.firstTokenDelivered { tokenADelivered.fulfill() }
                if events.secondTokenDelivered { tokenBDelivered.fulfill() }
                if events.firstAuthFailed { authFailed.fulfill() }
                if events.firstAuthOK { authOK.fulfill() }
            }
        }
        proc.onStderrLine = { line in
            eventQueue.async { state.recordStderr(line) }
        }

        try proc.start(executable: host, arguments: ["run", "--port", "0", "--no-input"], logURL: nil,
                       onLine: { _ in },
                       onExit: { _ in
                           if state.claimExitFulfillment() { exited.fulfill() }
                       })
        defer {
            // Same barrier as the explicit teardown: wait for any event already being handled,
            // flip tearingDown, then stop the Host. Safe to call twice (flag is idempotent).
            eventQueue.sync { state.beginTearDown() }
            proc.stop(timeout: 3)
        }

        let startActions = auth.hostStarted(generation: attemptA.generation,
                                            hostInstanceID: proc.instanceID, now: GuiClock.now())
        apply(startActions)
        wait(for: [listening, tokenADelivered], timeout: 20)

        let port = try XCTUnwrap(state.snapshot().hostPort,
                                 "Host never reported a listening port. stdout=\(state.snapshot().stdoutLines)")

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

        // Serial barrier on eventQueue: anything already queued finishes first; from this point
        // on, late stdout lines only get recorded and never run auth or HostProcess writes.
        eventQueue.sync { state.beginTearDown() }
        proc.stop(timeout: 3)
        wait(for: [exited], timeout: 10)
        // Drain events enqueued by the Host's final output/exit so the snapshot is stable.
        eventQueue.sync {}

        let final = state.snapshot()
        let out = final.stdoutLines
        let err = final.stderrLines

        XCTAssertTrue(final.unknownActions.isEmpty,
                      "unexpected HostProcess actions: \(final.unknownActions)")
        XCTAssertEqual(final.writeFailures, 0, "stdin writes failed: \(final.unknownActions)")
        XCTAssertEqual(final.tokenLoadedCount, 2, "Token A and Token B must each produce TOKEN_LOADED")
        XCTAssertEqual(final.tokenDeliveredCount, 2, "both DELIVERED control lines must be observed")
        XCTAssertEqual(final.authFailedCount, 1, "exactly one wrong-token AUTH_FAILED expected")
        XCTAssertEqual(final.authOKCount, 1, "exactly one AUTH_OK expected")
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
