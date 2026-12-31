import Darwin
import Foundation
import XCTest
@testable import jandmac

final class SpySessionDelegate: ServerDelegate {
    private let lock = NSLock()
    private var authenticatedIDs: [UInt64] = []
    private var authenticatedGenerations: [UInt64: UInt64] = [:]
    private var disconnectedIDs: [UInt64] = []
    private var disconnectedGenerations: [UInt64: UInt64] = [:]
    private var hellos = 0
    private var pings = 0
    private var touches = 0
    private var others = 0
    private(set) var sessionStarts = 0
    private(set) var displayCreateAttempts = 0
    private(set) var encoderCreateAttempts = 0
    private(set) var inputInjectAttempts = 0

    func clientAuthenticated(connectionID: UInt64, tokenGeneration: UInt64) {
        lock.lock()
        authenticatedIDs.append(connectionID)
        authenticatedGenerations[connectionID] = tokenGeneration
        sessionStarts += 1
        let callback = onAuth
        lock.unlock()
        callback?(connectionID)
    }

    /// Optional test hook observed at the exact callback boundary.
    var onAuth: ((UInt64) -> Void)?

    func received(_ message: Incoming, connectionID: UInt64) {
        lock.lock()
        switch message {
        case .hello: hellos += 1
        case .ping: pings += 1
        case .touch:
            touches += 1
            inputInjectAttempts += 1
        case .resize, .keyframeRequest: others += 1
        }
        lock.unlock()
    }

    func clientDisconnected(connectionID: UInt64, tokenGeneration: UInt64) {
        lock.lock()
        disconnectedIDs.append(connectionID)
        disconnectedGenerations[connectionID] = tokenGeneration
        lock.unlock()
    }

    var authCount: Int { lock.lock(); defer { lock.unlock() }; return authenticatedIDs.count }
    var authIDs: [UInt64] { lock.lock(); defer { lock.unlock() }; return authenticatedIDs }
    var disconnectCount: Int { lock.lock(); defer { lock.unlock() }; return disconnectedIDs.count }
    var disconnectIDs: [UInt64] { lock.lock(); defer { lock.unlock() }; return disconnectedIDs }
    func authGeneration(for connectionID: UInt64) -> UInt64? {
        lock.lock(); defer { lock.unlock() }; return authenticatedGenerations[connectionID]
    }
    func disconnectGeneration(for connectionID: UInt64) -> UInt64? {
        lock.lock(); defer { lock.unlock() }; return disconnectedGenerations[connectionID]
    }
    var helloCount: Int { lock.lock(); defer { lock.unlock() }; return hellos }
    var pingCount: Int { lock.lock(); defer { lock.unlock() }; return pings }
    var touchCount: Int { lock.lock(); defer { lock.unlock() }; return touches }
    var otherCount: Int { lock.lock(); defer { lock.unlock() }; return others }
    var totalCallbacks: Int {
        lock.lock(); defer { lock.unlock() }
        return authenticatedIDs.count + disconnectedIDs.count + hellos + pings + touches + others
    }
    var preAuthSideEffects: Int {
        lock.lock(); defer { lock.unlock() }
        return sessionStarts + displayCreateAttempts + encoderCreateAttempts + inputInjectAttempts + hellos + pings + touches + others + authenticatedIDs.count
    }
}

final class AuthServerIntegrationTests: XCTestCase {
    private let tokenA: [UInt8] = (0..<32).map { UInt8($0) }
    private let tokenB: [UInt8] = (64..<96).map { UInt8($0) }
    private let wrongToken: [UInt8] = [UInt8](repeating: 0xAA, count: 32)
    private var servers: [Server] = []
    private var clientFDs: [Int32] = []

    override func tearDown() {
        for server in servers { server.stop() }
        servers.removeAll()
        for fd in clientFDs { Darwin.close(fd) }
        clientFDs.removeAll()
        super.tearDown()
    }

    private func hexLine(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func startServer(timeouts: AuthTimeouts = .frozen,
                             status: StatusLineCollector? = nil) throws -> (Server, SpySessionDelegate, StatusLineCollector) {
        let collector = status ?? StatusLineCollector()
        let server = Server(port: 0, timeouts: timeouts, statusLog: { collector.append($0) })
        let spy = SpySessionDelegate()
        server.delegate = spy
        try server.start()
        servers.append(server)
        return (server, spy, collector)
    }

    private func connect(port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(rc, 0)
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        clientFDs.append(fd)
        return fd
    }

    @discardableResult
    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                if n > 0 { sent += n } else if n < 0 && errno == EINTR { continue } else { return false }
            }
            return true
        }
    }

    private func readExact(_ fd: Int32, _ count: Int) -> Data? {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, count - got, 0) }
            if n > 0 { got += n } else if n < 0 && errno == EINTR { continue } else { return nil }
        }
        out.append(contentsOf: buf[0..<count])
        return out
    }

    private func readFrame(_ fd: Int32) -> (type: UInt8, payload: Data)? {
        guard let header = readExact(fd, 5), header.count == 5 else { return nil }
        let type = header[0]
        let length = Int(header[1]) << 24 | Int(header[2]) << 16 | Int(header[3]) << 8 | Int(header[4])
        guard length <= maxMessagePayload, let payload = length == 0 ? Data() : readExact(fd, length) else { return nil }
        return (type, payload)
    }

    private func readError(_ fd: Int32) -> ErrorPayload? {
        guard let frame = readFrame(fd) else { return nil }
        return try? parseError(type: frame.type, payload: frame.payload)
    }

    /// `allowReset` is for tests that deliberately write to a peer after the server closed the
    /// connection: unread late bytes make the kernel emit RST, so the local `recv` reports
    /// `ECONNRESET` instead of a clean FIN (`0`). Both mean the connection is gone.
    private func waitForEOF(_ fd: Int32, allowReset: Bool = false) -> Bool {
        var b: UInt8 = 0
        let n = recv(fd, &b, 1, 0)
        if n == 0 { return true }
        if n < 0 && errno == EINTR { return waitForEOF(fd, allowReset: allowReset) }
        if n < 0 && allowReset && errno == ECONNRESET { return true }
        return false
    }

    @discardableResult
    private func waitUntil(_ timeout: Double = 2, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(2_000)
        }
        return condition()
    }

    private func helloMessage() -> Data {
        var p = Data()
        p.appendBE(UInt16(3))
        p.appendBE(UInt16(1600))
        p.appendBE(UInt16(2400))
        p.appendBE(UInt16(320))
        p.append(60)
        p.append(3)
        p.append(0)
        precondition(p.count == 11)
        return encodeMessage(.hello, p)
    }

    private func pingMessage(_ value: UInt64) -> Data {
        var p = Data()
        p.appendBE(value)
        return encodeMessage(.ping, p)
    }

    // MARK: 1-5, 16-19: pre-auth isolation and wrong Token over real sockets

    func testNoSessionDisplayEncoderOrInputBeforeAuth() throws {
        let (server, spy, status) = try startServer()
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()
        XCTAssertEqual(server.tokenState, .delivered)

        // Unauthenticated HELLO: must be refused and must not reach Session / display / encoder.
        let helloFD = connect(port: server.boundPort)
        XCTAssertTrue(waitUntil { server.authSlotConnectionID != nil })
        XCTAssertFalse(server.hasClient, "unauthenticated connection must not become clientFD")
        XCTAssertEqual(spy.preAuthSideEffects, 0)
        sendAll(helloFD, helloMessage())
        let helloError = readError(helloFD)
        XCTAssertEqual(helloError?.code, ProtocolErrorCode.authRequired.rawValue)
        XCTAssertTrue(waitForEOF(helloFD))
        XCTAssertEqual(spy.preAuthSideEffects, 0)
        XCTAssertFalse(server.hasClient)
        XCTAssertEqual(server.tokenState, .delivered)
        XCTAssertEqual(server.tokenFailureCount, 0)
        XCTAssertFalse(status.lines.contains { $0.hasPrefix("AUTH_OK ") })
        XCTAssertFalse(status.contains("SESSION_ONLINE gen=1 conn=1"))

        // Unauthenticated TOUCH must not reach InputInjector / Session.
        let touchFD = connect(port: server.boundPort)
        XCTAssertTrue(waitUntil { server.authSlotConnectionID != nil })
        sendAll(touchFD, encodeMessage(.touch, Data([0, 0, 1, 0x80, 0, 0x80, 0])))
        let touchError = readError(touchFD)
        XCTAssertEqual(touchError?.code, ProtocolErrorCode.authRequired.rawValue)
        XCTAssertTrue(waitForEOF(touchFD))
        XCTAssertEqual(spy.inputInjectAttempts, 0)
        XCTAssertEqual(spy.preAuthSideEffects, 0)

        // Malformed AUTH: MALFORMED_MESSAGE, no failure count, no side effects.
        let badFD = connect(port: server.boundPort)
        XCTAssertTrue(waitUntil { server.authSlotConnectionID != nil })
        var badPayload = Data([1])
        badPayload.appendBE(UInt16(31))
        badPayload.append(contentsOf: [UInt8](repeating: 0x33, count: 31))
        sendAll(badFD, encodeMessage(.auth, badPayload))
        let badError = readError(badFD)
        XCTAssertEqual(badError?.code, ProtocolErrorCode.malformedMessage.rawValue)
        XCTAssertTrue(waitForEOF(badFD))
        XCTAssertEqual(server.tokenFailureCount, 0)
        XCTAssertEqual(server.tokenState, .delivered)
        XCTAssertEqual(spy.preAuthSideEffects, 0)
        XCTAssertEqual(spy.displayCreateAttempts, 0)
        XCTAssertEqual(spy.encoderCreateAttempts, 0)
    }

    func testRealSessionPreAuthHasNoDisplayOrEncoderSideEffects() throws {
        var config = Config()
        config.port = 0
        config.input = false // avoid Accessibility prompt in unit tests
        let session = Session(config: config)
        try session.start()
        defer { session.shutdown() }
        XCTAssertFalse(session.hasCreatedDisplay)
        XCTAssertFalse(session.hasEncoder)
        XCTAssertTrue(session.loadToken(line: hexLine(tokenA)))
        session.markTokenDelivered()

        let fd = connect(port: session.boundPort)
        XCTAssertTrue(waitUntil { session.authSlotActive })
        sendAll(fd, helloMessage())
        let err = readError(fd)
        XCTAssertEqual(err?.code, ProtocolErrorCode.authRequired.rawValue)
        XCTAssertTrue(waitForEOF(fd))
        // Session State: still no CGVirtualDisplay, no VideoToolbox encoder before AUTH.
        XCTAssertFalse(session.hasCreatedDisplay)
        XCTAssertFalse(session.hasEncoder)
        XCTAssertEqual(session.tokenFailureCount, 0)
    }

    func testAuthenticatedHelloAndMessagesReachSession() throws {
        let (server, spy, status) = try startServer()
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()
        let fd = connect(port: server.boundPort)
        XCTAssertTrue(waitUntil { server.authSlotConnectionID != nil })
        // Coalesced AUTH + HELLO in one write exercises leftover-buffer handoff.
        XCTAssertTrue(sendAll(fd, authMessage(tokenA) + helloMessage()))
        XCTAssertTrue(waitUntil { spy.authCount == 1 && spy.helloCount == 1 })
        XCTAssertTrue(server.hasClient)
        XCTAssertEqual(server.tokenState, .authenticated)
        XCTAssertTrue(status.lines.contains { $0.hasPrefix("AUTH_OK ") })
        XCTAssertFalse(status.lines.joined().contains(hexLine(tokenA)))
        XCTAssertFalse(status.lines.joined().contains(hexLine(tokenA).uppercased()))
        // AUTH_OK is stdout-only; it must not appear as bytes on the TCP connection.
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&pfd, 1, 50), 0, "AUTH must not produce a network ACK")

        XCTAssertTrue(sendAll(fd, pingMessage(42)))
        XCTAssertTrue(waitUntil { spy.pingCount == 1 })
        // PROTOCOL §6.2: TOUCH is only legal once the Host has sent CONFIG for the stream.
        server.send(configMessage(codec: .h264, width: 1600, height: 2400, fps: 60,
                                  parameterSets: Data([0, 0, 0, 1, 0x67]), protocolVersion: 3,
                                  displayWidthPt: 800, displayHeightPt: 1200))
        XCTAssertEqual(readFrame(fd)?.type, MsgType.config.rawValue)
        XCTAssertTrue(sendAll(fd, encodeMessage(.touch, Data([0, 0, 1, 0x80, 0, 0x80, 0]))))
        XCTAssertTrue(waitUntil { spy.touchCount == 1 })
        XCTAssertEqual(spy.disconnectCount, 0)

        Darwin.close(fd)
        clientFDs.removeAll { $0 == fd }
        XCTAssertTrue(waitUntil { spy.disconnectCount == 1 && !server.hasClient })
        XCTAssertEqual(server.tokenState, .invalidated)
        XCTAssertTrue(status.contains("TOKEN_INVALIDATED gen=1"))
    }

    func testWrongTokenThreeTimesOverSocketInvalidates() throws {
        let (server, spy, status) = try startServer()
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()
        for attempt in 1...3 {
            let fd = connect(port: server.boundPort)
            XCTAssertTrue(sendAll(fd, authMessage(wrongToken)))
            let err = readError(fd)
            XCTAssertEqual(err?.code, ProtocolErrorCode.authFailed.rawValue)
            XCTAssertTrue(waitForEOF(fd))
            XCTAssertEqual(server.tokenFailureCount, attempt)
            XCTAssertTrue(spy.authIDs.isEmpty)
            if attempt < 3 {
                XCTAssertEqual(server.tokenState, .delivered)
            } else {
                XCTAssertEqual(server.tokenState, .invalidated)
                XCTAssertTrue(status.contains("TOKEN_INVALIDATED gen=1"))
            }
        }
        XCTAssertTrue(status.lines.contains { $0.hasPrefix("AUTH_FAILED attempts=1/3 ") })
        XCTAssertTrue(status.lines.contains { $0.hasPrefix("AUTH_FAILED attempts=2/3 ") })
        XCTAssertTrue(status.lines.contains { $0.hasPrefix("AUTH_FAILED attempts=3/3 ") })
        // Correct Token is now rejected without being compared/counted.
        let after = connect(port: server.boundPort)
        let err = readError(after)
        XCTAssertEqual(err?.code, ProtocolErrorCode.authFailed.rawValue)
        XCTAssertTrue(waitForEOF(after))
        XCTAssertEqual(server.tokenFailureCount, 3)
        XCTAssertEqual(server.tokenState, .invalidated)
        XCTAssertFalse(status.lines.joined().contains(hexLine(tokenA)))
    }

    // MARK: 8-10: auth slot, AUTH_IN_PROGRESS and main timeout

    func testAuthInProgressThenMainSuccessRejectsOthers() throws {
        let (server, spy, status) = try startServer()
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()

        let main = connect(port: server.boundPort)
        XCTAssertTrue(waitUntil { server.authSlotConnectionID != nil })
        let concurrent = connect(port: server.boundPort)
        let inProgress = readError(concurrent)
        XCTAssertEqual(inProgress?.code, ProtocolErrorCode.authInProgress.rawValue)
        XCTAssertTrue(waitForEOF(concurrent))
        XCTAssertEqual(server.tokenFailureCount, 0)
        XCTAssertEqual(server.tokenState, .authenticating)
        XCTAssertTrue(spy.authIDs.isEmpty)

        // Main connection succeeds.
        XCTAssertTrue(sendAll(main, authMessage(tokenA) + helloMessage()))
        XCTAssertTrue(waitUntil { spy.authCount == 1 && spy.helloCount == 1 })
        // Subsequent connection must get AUTH_FAILED (never AUTH_IN_PROGRESS).
        let later = connect(port: server.boundPort)
        let lateErr = readError(later)
        XCTAssertEqual(lateErr?.code, ProtocolErrorCode.authFailed.rawValue)
        XCTAssertTrue(waitForEOF(later))
        XCTAssertEqual(status.lines.filter { $0.hasPrefix("AUTH_IN_PROGRESS ") }.count, 1)
        XCTAssertTrue(server.hasClient)
        XCTAssertEqual(server.tokenState, .authenticated)
        // Main connection still works.
        XCTAssertTrue(sendAll(main, pingMessage(7)))
        XCTAssertTrue(waitUntil { spy.pingCount == 1 })
        XCTAssertEqual(spy.disconnectCount, 0)
    }

    func testMainAuthTimeoutReleasesSlotForNextConnection() throws {
        let timeouts = AuthTimeouts(authTimeout: 0.3, tokenTTL: 30, tokenDeliveryTimeout: 10, maxFailures: 3)
        let (server, spy, status) = try startServer(timeouts: timeouts)
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()

        let main = connect(port: server.boundPort)
        XCTAssertTrue(waitUntil { server.authSlotConnectionID != nil })
        let concurrent = connect(port: server.boundPort)
        XCTAssertEqual(readError(concurrent)?.code, ProtocolErrorCode.authInProgress.rawValue)
        XCTAssertTrue(waitForEOF(concurrent))

        let timeoutErr = readError(main)
        XCTAssertEqual(timeoutErr?.code, ProtocolErrorCode.authTimeout.rawValue)
        XCTAssertTrue(waitForEOF(main))
        XCTAssertTrue(waitUntil { server.tokenState == .delivered && server.authSlotConnectionID == nil })
        XCTAssertEqual(server.tokenFailureCount, 0)
        XCTAssertTrue(status.lines.contains { $0.hasPrefix("AUTH_TIMEOUT ") })
        XCTAssertTrue(spy.authIDs.isEmpty)

        let competitor = connect(port: server.boundPort)
        XCTAssertTrue(sendAll(competitor, authMessage(tokenA) + helloMessage()))
        XCTAssertTrue(waitUntil { spy.authCount == 1 && spy.helloCount == 1 })
        XCTAssertEqual(server.tokenFailureCount, 0)
        XCTAssertEqual(server.tokenState, .authenticated)
    }

    func testFragmentedAuthDoesNotExtendDeadlineOverSocket() throws {
        let timeouts = AuthTimeouts(authTimeout: 0.6, tokenTTL: 30, tokenDeliveryTimeout: 10, maxFailures: 3)
        let (server, spy, status) = try startServer(timeouts: timeouts)
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()
        let fd = connect(port: server.boundPort)
        let msg = [UInt8](authMessage(tokenA))
        // Drip-feed partial AUTH bytes; every recv succeeds but total exceeds the absolute deadline.
        XCTAssertTrue(sendAll(fd, Data(msg[0..<5])))
        usleep(150_000)
        XCTAssertTrue(sendAll(fd, Data(msg[5..<15])))
        usleep(150_000)
        XCTAssertTrue(sendAll(fd, Data(msg[15..<30])))
        // Wait past the 0.6 s absolute deadline, then send the remaining bytes; they must not help.
        usleep(300_000)
        _ = sendAll(fd, Data(msg[30...]))
        let err = readError(fd)
        XCTAssertEqual(err?.code, ProtocolErrorCode.authTimeout.rawValue)
        // Trailing bytes were sent after the absolute deadline, so the server may close with
        // unread data and the kernel answers with RST rather than a clean FIN.
        XCTAssertTrue(waitForEOF(fd, allowReset: true))
        XCTAssertTrue(waitUntil { server.tokenState == .delivered && server.authSlotConnectionID == nil })
        XCTAssertEqual(server.tokenFailureCount, 0)
        XCTAssertTrue(status.lines.contains { $0.hasPrefix("AUTH_TIMEOUT ") })
        XCTAssertTrue(spy.authIDs.isEmpty)
    }

    // MARK: 12: TTL over socket

    func testTokenTTLExpiryOverSocket() throws {
        let timeouts = AuthTimeouts(authTimeout: 5, tokenTTL: 0.25, tokenDeliveryTimeout: 10, maxFailures: 3)
        let (server, spy, status) = try startServer(timeouts: timeouts)
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()
        XCTAssertTrue(waitUntil { status.contains("AUTH_TOKEN_EXPIRED gen=1") })
        XCTAssertEqual(server.tokenState, .invalidated)
        let fd = connect(port: server.boundPort)
        let err = readError(fd)
        XCTAssertEqual(err?.code, ProtocolErrorCode.authFailed.rawValue)
        XCTAssertTrue(waitForEOF(fd))
        XCTAssertTrue(spy.authIDs.isEmpty)
    }

    // MARK: 15: generation isolation on the wire

    func testTokenReplacementClosesOldBoundConnectionAndIsolatesNewToken() throws {
        let (server, spy, status) = try startServer()
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()
        let oldFD = connect(port: server.boundPort)
        XCTAssertTrue(sendAll(oldFD, authMessage(tokenA) + helloMessage()))
        XCTAssertTrue(waitUntil { spy.authCount == 1 && spy.helloCount == 1 })
        let oldConnectionID = spy.authIDs[0]

        // Replace Token while old connection is bound.
        XCTAssertTrue(server.loadToken(line: hexLine(tokenB)))
        XCTAssertEqual(server.tokenState, .created)
        XCTAssertEqual(server.tokenGeneration, 2)
        XCTAssertTrue(waitUntil { spy.disconnectCount == 1 })
        XCTAssertFalse(server.hasClient)
        XCTAssertTrue(waitForEOF(oldFD))
        XCTAssertTrue(status.contains("TOKEN_LOADED gen=1"))
        XCTAssertTrue(status.contains("TOKEN_INVALIDATED gen=1"))

        server.markTokenDelivered()
        let newFD = connect(port: server.boundPort)
        XCTAssertTrue(sendAll(newFD, authMessage(tokenB) + helloMessage()))
        XCTAssertTrue(waitUntil { spy.authCount == 2 && spy.helloCount == 2 })
        XCTAssertEqual(spy.authIDs.count, 2)
        XCTAssertNotEqual(spy.authIDs[1], oldConnectionID)
        XCTAssertEqual(server.tokenState, .authenticated)
        XCTAssertTrue(server.hasClient)
        XCTAssertTrue(status.lines.contains { $0.hasPrefix("AUTH_OK ") })
        XCTAssertFalse(status.lines.joined().contains(hexLine(tokenB)))
    }

    // MARK: M5-007B-03 review: atomic auth commit vs Token invalidation

    /// Reproduces the race: AUTH was accepted by AuthGate but the Server had not yet installed
    /// clientFD when INVALIDATE completed. The old connection must not be installed or reach
    /// the Session.
    func testInvalidateAfterAuthDecisionBeforeBindingDoesNotInstallOldConnection() throws {
        let (server, spy, _) = try startServer()
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()

        let atHook = DispatchSemaphore(value: 0)
        let releaseHook = DispatchSemaphore(value: 0)
        server.testHookAfterAuthDecisionBeforeBind = {
            atHook.signal()
            releaseHook.wait()
        }

        let authStateObserved = StatusLineCollector()
        spy.onAuth = { _ in
            authStateObserved.append(server.tokenState.rawValue)
            authStateObserved.append(server.hasClient ? "hasClient=true" : "hasClient=false")
        }

        let fd = connect(port: server.boundPort)
        XCTAssertTrue(sendAll(fd, authMessage(tokenA) + helloMessage()))
        XCTAssertEqual(atHook.wait(timeout: .now() + 2), .success)

        // INVALIDATE completes while AUTH has been accepted but clientFD is not bound yet.
        server.invalidateToken()
        XCTAssertEqual(server.tokenState, .invalidated)
        XCTAssertFalse(server.hasClient)

        releaseHook.signal()
        XCTAssertTrue(waitForEOF(fd), "old socket must be closed")
        XCTAssertEqual(spy.authCount, 0, "clientAuthenticated must not be called after INVALIDATE won")
        XCTAssertEqual(spy.helloCount, 0, "Session must not receive HELLO from the invalidated connection")
        XCTAssertFalse(server.hasClient, "invalidated connection must never become clientFD")
        XCTAssertFalse(authStateObserved.lines.contains("invalidated"),
                       "clientAuthenticated must never run while TokenState is invalidated")
    }

    /// AUTH accepted, then Token replacement completes before binding: old connection must be
    /// aborted without Session callbacks, and the new Token/connection must work normally.
    func testTokenReplacementAfterAuthDecisionBeforeBindingAbortsOldAndAcceptsNewToken() throws {
        let (server, spy, status) = try startServer()
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()

        let atHook = DispatchSemaphore(value: 0)
        let releaseHook = DispatchSemaphore(value: 0)
        server.testHookAfterAuthDecisionBeforeBind = {
            atHook.signal()
            releaseHook.wait()
        }

        let oldFD = connect(port: server.boundPort)
        XCTAssertTrue(sendAll(oldFD, authMessage(tokenA) + helloMessage()))
        XCTAssertEqual(atHook.wait(timeout: .now() + 2), .success)

        // Replacement completes while the old connection is paused between AUTH and binding.
        XCTAssertTrue(server.loadToken(line: hexLine(tokenB)))
        XCTAssertEqual(server.tokenState, .created)
        XCTAssertEqual(server.tokenGeneration, 2)
        XCTAssertFalse(server.hasClient)
        server.markTokenDelivered()
        XCTAssertEqual(server.tokenState, .delivered)

        releaseHook.signal()
        XCTAssertTrue(waitForEOF(oldFD), "old Token connection must be closed")
        XCTAssertEqual(spy.authCount, 0, "old Token connection must not enter Session")
        XCTAssertEqual(spy.helloCount, 0)
        XCTAssertFalse(server.hasClient)
        XCTAssertFalse(status.lines.contains { $0.hasPrefix("AUTH_OK ") }, "no AUTH_OK for an aborted pre-binding connection")
        Darwin.close(oldFD)
        clientFDs.removeAll { $0 == oldFD }

        server.testHookAfterAuthDecisionBeforeBind = nil
        let newFD = connect(port: server.boundPort)
        XCTAssertTrue(sendAll(newFD, authMessage(tokenB) + helloMessage()))
        XCTAssertTrue(waitUntil { spy.authCount == 1 && spy.helloCount == 1 })
        XCTAssertEqual(spy.authIDs, [2], "new Token connection gets its own connectionID")
        XCTAssertEqual(server.tokenState, .authenticated)
        XCTAssertTrue(server.hasClient)
        XCTAssertEqual(status.lines.filter { $0.hasPrefix("AUTH_OK ") }.count, 1)
        XCTAssertTrue(status.contains("TOKEN_INVALIDATED gen=1"))
        let joined = status.lines.joined()
        XCTAssertFalse(joined.contains(hexLine(tokenA)))
        XCTAssertFalse(joined.contains(hexLine(tokenB)))
    }

    /// INVALIDATE starts while the commit already holds the transition lock (after validation,
    /// before clientFD install): binding wins, then INVALIDATE must tear down exactly once.
    func testInvalidateDuringBindingCommitIsOrderedAfterInstallAndDisconnectsOnce() throws {
        let (server, spy, status) = try startServer()
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()

        let atInstall = DispatchSemaphore(value: 0)
        let releaseInstall = DispatchSemaphore(value: 0)
        server.testHookAfterBindingCheckBeforeInstall = {
            atInstall.signal()
            releaseInstall.wait()
        }
        let observed = StatusLineCollector()
        spy.onAuth = { _ in
            observed.append(server.tokenState.rawValue)
            observed.append(server.hasClient ? "hasClient=true" : "hasClient=false")
        }

        let fd = connect(port: server.boundPort)
        XCTAssertTrue(sendAll(fd, authMessage(tokenA) + helloMessage()))
        XCTAssertEqual(atInstall.wait(timeout: .now() + 2), .success)

        let invalidateStarted = DispatchSemaphore(value: 0)
        let invalidateDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            invalidateStarted.signal()
            server.invalidateToken()
            invalidateDone.signal()
        }
        XCTAssertEqual(invalidateStarted.wait(timeout: .now() + 2), .success)
        releaseInstall.signal()
        XCTAssertEqual(invalidateDone.wait(timeout: .now() + 2), .success)

        XCTAssertTrue(waitForEOF(fd))
        XCTAssertTrue(waitUntil { !server.hasClient })
        XCTAssertEqual(spy.authCount, 1, "binding completed before INVALIDATE could run")
        XCTAssertEqual(spy.disconnectCount, 1)
        XCTAssertEqual(spy.disconnectIDs, spy.authIDs)
        XCTAssertEqual(observed.lines, ["authenticated", "hasClient=true"])
        XCTAssertEqual(server.tokenState, .invalidated)
        XCTAssertFalse(server.hasClient)
        XCTAssertTrue(status.lines.contains { $0.hasPrefix("AUTH_OK ") })
    }

    /// INVALIDATE after clientFD is already bound and HELLO reached Session: close the socket,
    /// clear clientFD synchronously and call clientDisconnected exactly once.
    func testInvalidateAfterClientFDBoundClosesConnectionAndDisconnectsOnce() throws {
        let (server, spy, status) = try startServer()
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()
        let fd = connect(port: server.boundPort)
        XCTAssertTrue(sendAll(fd, authMessage(tokenA) + helloMessage()))
        XCTAssertTrue(waitUntil { spy.authCount == 1 && spy.helloCount == 1 && server.hasClient })
        let cid = spy.authIDs[0]

        server.invalidateToken()
        XCTAssertEqual(server.tokenState, .invalidated)
        XCTAssertFalse(server.hasClient, "clientFD must be detached synchronously by INVALIDATE")
        XCTAssertTrue(waitForEOF(fd), "bound socket must be closed")
        XCTAssertTrue(waitUntil { spy.disconnectCount == 1 })
        XCTAssertEqual(spy.disconnectIDs, [cid])
        XCTAssertEqual(spy.authCount, 1)
        XCTAssertEqual(spy.disconnectCount, 1, "clientDisconnected must fire exactly once")
        Darwin.close(fd)
        clientFDs.removeAll { $0 == fd }
        XCTAssertTrue(status.contains("TOKEN_INVALIDATED gen=1"))
    }

    /// Repeatedly races AUTH success against INVALIDATE with a barrier. Both legal outcomes are
    /// accepted; no double fd close, no duplicate disconnect, no generation pollution.
    func testConcurrentAuthAndInvalidateStress() throws {
        let (server, spy, _) = try startServer()
        let iterations = 80
        for i in 0..<iterations {
            XCTAssertTrue(server.loadToken(line: hexLine(tokenA)), "iteration \(i)")
            server.markTokenDelivered()

            let atGap = DispatchSemaphore(value: 0)
            let proceed = DispatchSemaphore(value: 0)
            server.testHookAfterAuthDecisionBeforeBind = {
                atGap.signal()
                proceed.wait()
            }
            let beforeAuth = spy.authCount
            let beforeDisconnect = spy.disconnectCount
            let beforeHello = spy.helloCount

            let fd = connect(port: server.boundPort)
            XCTAssertTrue(sendAll(fd, authMessage(tokenA) + helloMessage()), "iteration \(i)")
            XCTAssertEqual(atGap.wait(timeout: .now() + 2), .success, "iteration \(i)")

            // Release auth and INVALIDATE at the same barrier; either may win transitionLock.
            let startBarrier = DispatchSemaphore(value: 0)
            let invalidateDone = DispatchSemaphore(value: 0)
            let releaseDone = DispatchSemaphore(value: 0)
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global().async {
                startBarrier.wait()
                server.invalidateToken()
                invalidateDone.signal()
                group.leave()
            }
            group.enter()
            DispatchQueue.global().async {
                startBarrier.wait()
                proceed.signal()
                releaseDone.signal()
                group.leave()
            }
            startBarrier.signal()
            startBarrier.signal()

            XCTAssertEqual(invalidateDone.wait(timeout: .now() + 2), .success, "iteration \(i)")
            XCTAssertEqual(releaseDone.wait(timeout: .now() + 2), .success, "iteration \(i)")
            group.wait()
            XCTAssertTrue(waitForEOF(fd), "old socket must close, iteration \(i)")
            XCTAssertTrue(waitUntil { !server.hasClient }, "iteration \(i)")
            XCTAssertEqual(server.tokenState, .invalidated, "iteration \(i)")
            server.testHookAfterAuthDecisionBeforeBind = nil
            Darwin.close(fd)
            clientFDs.removeAll { $0 == fd }

            let authDelta = spy.authCount - beforeAuth
            let disconnectDelta = spy.disconnectCount - beforeDisconnect
            let helloDelta = spy.helloCount - beforeHello
            XCTAssertTrue(authDelta == 0 || authDelta == 1, "iteration \(i): authDelta=\(authDelta)")
            if authDelta == 0 {
                XCTAssertEqual(disconnectDelta, 0, "iteration \(i): no disconnect without auth")
                XCTAssertEqual(helloDelta, 0, "iteration \(i): invalidated-before-bind cannot reach Session")
            } else {
                XCTAssertEqual(disconnectDelta, 1, "iteration \(i): bound connection disconnected exactly once")
                XCTAssertTrue(helloDelta == 0 || helloDelta == 1, "iteration \(i): helloDelta=\(helloDelta)")
            }
        }

        XCTAssertEqual(server.tokenState, .invalidated)
        XCTAssertFalse(server.hasClient)
        let authIDs = spy.authIDs
        let disconnectIDs = spy.disconnectIDs
        XCTAssertEqual(Set(authIDs).count, authIDs.count, "no duplicate clientAuthenticated")
        XCTAssertEqual(Set(disconnectIDs).count, disconnectIDs.count, "no duplicate clientDisconnected")
        XCTAssertTrue(disconnectIDs.allSatisfy { authIDs.contains($0) })
        XCTAssertEqual(authIDs, authIDs.sorted(), "connectionIDs stay monotonic across generations")
    }

    func testConnectionIdentityIsPreservedAcrossTokenReplacementAndDisconnect() throws {
        let (server, spy, status) = try startServer()
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()
        let oldFD = connect(port: server.boundPort)
        XCTAssertTrue(sendAll(oldFD, authMessage(tokenA) + helloMessage()))
        XCTAssertTrue(waitUntil { spy.authCount == 1 && spy.helloCount == 1 })
        let oldID = try XCTUnwrap(spy.authIDs.first)
        XCTAssertEqual(spy.authGeneration(for: oldID), 1)
        XCTAssertTrue(status.lines.contains("AUTH_OK gen=1 conn=\(oldID)"))

        // Replace with Token B (generation 2). The old bound connection is closed; the
        // delegate must receive the old connection's own generation, not the new one.
        XCTAssertTrue(server.loadToken(line: hexLine(tokenB)))
        XCTAssertEqual(server.tokenGeneration, 2)
        XCTAssertTrue(waitUntil { spy.disconnectCount == 1 })
        XCTAssertEqual(spy.disconnectIDs.first, oldID)
        XCTAssertEqual(spy.disconnectGeneration(for: oldID), 1)
        Darwin.close(oldFD)
        clientFDs.removeAll { $0 == oldFD }

        server.markTokenDelivered()
        let newFD = connect(port: server.boundPort)
        XCTAssertTrue(sendAll(newFD, authMessage(tokenB) + helloMessage()))
        XCTAssertTrue(waitUntil { spy.authCount == 2 && spy.helloCount == 2 })
        let newID = spy.authIDs[1]
        XCTAssertGreaterThan(newID, oldID)
        XCTAssertEqual(spy.authGeneration(for: newID), 2)
        XCTAssertTrue(status.lines.contains("AUTH_OK gen=2 conn=\(newID)"))
        XCTAssertFalse(status.lines.contains("AUTH_OK gen=2 conn=\(oldID)"))

        Darwin.close(newFD)
        clientFDs.removeAll { $0 == newFD }
        XCTAssertTrue(waitUntil { spy.disconnectCount == 2 })
        XCTAssertEqual(spy.disconnectGeneration(for: newID), 2)
        XCTAssertEqual(spy.disconnectGeneration(for: oldID), 1)
    }

    // MARK: - PROTOCOL §6.2 message-order matrix (O3 / O4 / O8)

    private func resizeMessage(width: Int = 1200, height: Int = 2400, dpi: Int = 320) -> Data {
        var p = Data()
        p.appendBE(UInt16(width))
        p.appendBE(UInt16(height))
        p.appendBE(UInt16(dpi))
        return encodeMessage(.resize, p)
    }

    private func touchMessage() -> Data {
        encodeMessage(.touch, Data([0, 0, 1, 0x80, 0, 0x80, 0]))
    }

    private func validConfig() -> Data {
        configMessage(codec: .h264, width: 1600, height: 2400, fps: 60,
                      parameterSets: Data([0, 0, 0, 1, 0x67]), protocolVersion: 3,
                      displayWidthPt: 800, displayHeightPt: 1200)
    }

    /// Authenticated, bound, no HELLO yet.
    private func authenticateOnly(_ server: Server, _ spy: SpySessionDelegate) -> Int32 {
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()
        let fd = connect(port: server.boundPort)
        XCTAssertTrue(waitUntil { server.authSlotConnectionID != nil })
        XCTAssertTrue(sendAll(fd, authMessage(tokenA)))
        XCTAssertTrue(waitUntil { spy.authCount == 1 && server.hasClient })
        return fd
    }

    /// AUTH + HELLO in one write; returns the fd with HELLO accepted, no CONFIG sent yet.
    private func authenticateAndHello(_ server: Server, _ spy: SpySessionDelegate) -> Int32 {
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()
        let fd = connect(port: server.boundPort)
        XCTAssertTrue(waitUntil { server.authSlotConnectionID != nil })
        XCTAssertTrue(sendAll(fd, authMessage(tokenA) + helloMessage()))
        XCTAssertTrue(waitUntil { spy.authCount == 1 && spy.helloCount == 1 && server.hasClient })
        return fd
    }

    func testO3ResizeBeforeHelloIsRejectedWithUnexpectedMessage() throws {
        let (server, spy, _) = try startServer()
        let fd = authenticateOnly(server, spy)
        XCTAssertTrue(sendAll(fd, resizeMessage()))
        let err = readError(fd)
        XCTAssertEqual(err?.code, ProtocolErrorCode.unexpectedMessage.rawValue)
        XCTAssertTrue(waitForEOF(fd))
        XCTAssertTrue(waitUntil { spy.disconnectCount == 1 })
        XCTAssertEqual(spy.helloCount, 0)
        XCTAssertEqual(spy.otherCount, 0, "RESIZE before HELLO must never reach the Session")
        XCTAssertEqual(server.tokenState, .invalidated)
    }

    func testO3TouchBeforeHelloIsRejectedWithUnexpectedMessage() throws {
        let (server, spy, _) = try startServer()
        let fd = authenticateOnly(server, spy)
        XCTAssertTrue(sendAll(fd, touchMessage()))
        let err = readError(fd)
        XCTAssertEqual(err?.code, ProtocolErrorCode.unexpectedMessage.rawValue)
        XCTAssertTrue(waitForEOF(fd))
        XCTAssertTrue(waitUntil { spy.disconnectCount == 1 })
        XCTAssertEqual(spy.touchCount, 0, "TOUCH before HELLO must never be injected")
        XCTAssertEqual(spy.inputInjectAttempts, 0)
        XCTAssertEqual(server.tokenState, .invalidated)
    }

    func testO4TouchBeforeConfigIsRejectedWithUnexpectedMessage() throws {
        let (server, spy, _) = try startServer()
        let fd = authenticateAndHello(server, spy)
        XCTAssertTrue(sendAll(fd, touchMessage()))
        let err = readError(fd)
        XCTAssertEqual(err?.code, ProtocolErrorCode.unexpectedMessage.rawValue)
        XCTAssertTrue(waitForEOF(fd))
        XCTAssertTrue(waitUntil { spy.disconnectCount == 1 })
        XCTAssertEqual(spy.touchCount, 0, "TOUCH before CONFIG must never be injected")
        XCTAssertEqual(spy.inputInjectAttempts, 0)
        XCTAssertEqual(spy.helloCount, 1)
        XCTAssertEqual(server.tokenState, .invalidated)
    }

    func testKeyframeRequestBeforeConfigIsRejected() throws {
        let (server, spy, _) = try startServer()
        let fd = authenticateAndHello(server, spy)
        XCTAssertTrue(sendAll(fd, encodeMessage(.keyframeRequest)))
        let err = readError(fd)
        XCTAssertEqual(err?.code, ProtocolErrorCode.unexpectedMessage.rawValue)
        XCTAssertTrue(waitForEOF(fd))
        XCTAssertTrue(waitUntil { spy.disconnectCount == 1 })
        XCTAssertEqual(spy.otherCount, 0)
    }

    func testO8DuplicateHelloAfterStreamEstablishedIsRejected() throws {
        let (server, spy, _) = try startServer()
        let fd = authenticateAndHello(server, spy)
        server.send(validConfig())
        XCTAssertEqual(readFrame(fd)?.type, MsgType.config.rawValue)
        XCTAssertTrue(sendAll(fd, touchMessage()))
        XCTAssertTrue(waitUntil { spy.touchCount == 1 })

        XCTAssertTrue(sendAll(fd, helloMessage()))
        let err = readError(fd)
        XCTAssertEqual(err?.code, ProtocolErrorCode.unexpectedMessage.rawValue)
        XCTAssertTrue(waitForEOF(fd))
        XCTAssertTrue(waitUntil { spy.disconnectCount == 1 })
        XCTAssertEqual(spy.helloCount, 1, "duplicate HELLO must not be re-negotiated or rebuild the display")
        XCTAssertEqual(server.tokenState, .invalidated)
    }

    func testSizeChangingResizeRestartsConfigGateUntilNextConfig() throws {
        let (server, spy, _) = try startServer()
        let fd = authenticateAndHello(server, spy)
        server.send(validConfig())
        XCTAssertEqual(readFrame(fd)?.type, MsgType.config.rawValue)

        // RESIZE is allowed while streaming, but restarts the stream: TOUCH waits for the new CONFIG.
        XCTAssertTrue(sendAll(fd, resizeMessage(width: 2400, height: 1200)))
        XCTAssertTrue(waitUntil { spy.otherCount == 1 })
        XCTAssertTrue(sendAll(fd, touchMessage()))
        let err = readError(fd)
        XCTAssertEqual(err?.code, ProtocolErrorCode.unexpectedMessage.rawValue)
        XCTAssertTrue(waitForEOF(fd))
        XCTAssertTrue(waitUntil { spy.disconnectCount == 1 })
        XCTAssertEqual(spy.touchCount, 0)
    }

    func testSameSizeResizeKeepsStreamEstablished() throws {
        let (server, spy, _) = try startServer()
        let fd = authenticateAndHello(server, spy)
        server.send(validConfig())
        XCTAssertEqual(readFrame(fd)?.type, MsgType.config.rawValue)

        // Same size as HELLO: Session treats it as a no-op, so the stream stays established.
        XCTAssertTrue(sendAll(fd, resizeMessage(width: 1600, height: 2400)))
        XCTAssertTrue(waitUntil { spy.otherCount == 1 })
        XCTAssertTrue(sendAll(fd, touchMessage()))
        XCTAssertTrue(waitUntil { spy.touchCount == 1 })
        XCTAssertEqual(spy.disconnectCount, 0)
    }

    func testDuplicateAuthAfterAuthGetsUnexpectedMessageError() throws {
        let (server, spy, _) = try startServer()
        let fd = authenticateAndHello(server, spy)
        XCTAssertTrue(sendAll(fd, authMessage(tokenA)))
        let err = readError(fd)
        XCTAssertEqual(err?.code, ProtocolErrorCode.unexpectedMessage.rawValue)
        XCTAssertTrue(waitForEOF(fd))
        XCTAssertTrue(waitUntil { spy.disconnectCount == 1 })
        XCTAssertEqual(spy.helloCount, 1)
    }

    // MARK: - T-18: peer reset during ERROR write must not kill the Host (SIGPIPE)

    func testT18PeerResetBeforeErrorWriteKeepsServerAlive() throws {
        let (server, spy, _) = try startServer()
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()
        for i in 0..<10 {
            XCTAssertTrue(waitUntil { server.authSlotConnectionID == nil }, "iteration \(i)")
            let fd = connect(port: server.boundPort)
            XCTAssertTrue(waitUntil { server.authSlotConnectionID != nil }, "iteration \(i)")
            // Unauthenticated TOUCH makes the Host write ERROR(AUTH_REQUIRED); the peer resets
            // without reading it, so that write hits a reset socket (EPIPE, not a process exit).
            XCTAssertTrue(sendAll(fd, touchMessage()), "iteration \(i)")
            var lg = linger(l_onoff: 1, l_linger: 0)
            setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, socklen_t(MemoryLayout<linger>.size))
            Darwin.close(fd)
            clientFDs.removeAll { $0 == fd }
            usleep(60_000)
        }
        // Still alive and fully functional: a normal authed session succeeds afterwards.
        let fd = connect(port: server.boundPort)
        XCTAssertTrue(waitUntil { server.authSlotConnectionID != nil })
        XCTAssertTrue(sendAll(fd, authMessage(tokenA) + helloMessage()))
        XCTAssertTrue(waitUntil { spy.authCount == 1 && spy.helloCount == 1 && server.hasClient })
        XCTAssertTrue(server.hasClient)
        XCTAssertEqual(server.tokenState, .authenticated)
    }
}
