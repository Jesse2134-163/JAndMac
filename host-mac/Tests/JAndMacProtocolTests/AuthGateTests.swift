import Foundation
import XCTest
@testable import jandmac

final class StatusLineCollector {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    func contains(_ line: String) -> Bool { lines.contains(line) }
    func count(_ line: String) -> Int { lines.filter { $0 == line }.count }
}

final class AuthGateTests: XCTestCase {
    private let tokenA: [UInt8] = (0..<32).map { UInt8($0) }
    private let tokenB: [UInt8] = (32..<64).map { UInt8($0) }
    private let wrongToken: [UInt8] = [UInt8](repeating: 0xEE, count: 32)

    private func hexLine(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func makeGate(_ timeouts: AuthTimeouts = .frozen) -> (AuthGate, StatusLineCollector) {
        let collector = StatusLineCollector()
        let gate = AuthGate(timeouts: timeouts, emit: { collector.append($0) })
        return (gate, collector)
    }

    private func deliver(_ gate: AuthGate, _ token: [UInt8], now: Double) {
        let expectedGeneration = gate.currentTokenGeneration + 1
        XCTAssertEqual(gate.loadToken(hexLine: hexLine(token), now: now), .loaded(generation: expectedGeneration))
        gate.markDelivered(now: now)
    }

    private func authPayload34() -> Data {
        var p = Data([1])
        p.appendBE(UInt16(31))
        p.append(contentsOf: [UInt8](repeating: 0x11, count: 31))
        return p
    }

    private func forgedAuth(method: UInt8, tokenLength: UInt16, token: [UInt8] = [UInt8](repeating: 0x22, count: 32)) -> Data {
        var p = Data([method])
        p.appendBE(tokenLength)
        p.append(contentsOf: token.prefix(Int(tokenLength)))
        while p.count < 35 { p.append(0) }
        return encodeMessage(.auth, p)
    }

    // MARK: Frozen constants and Token lifecycle

    func testFrozenAuthConstants() {
        XCTAssertEqual(AuthTimeouts.frozen, AuthTimeouts(authTimeout: 5, tokenTTL: 30, tokenDeliveryTimeout: 10, maxFailures: 3))
    }

    func testTokenCreatedRejectsUntilDelivered() {
        let (gate, events) = makeGate()
        XCTAssertEqual(gate.loadToken(hexLine: hexLine(tokenA), now: 100), .loaded(generation: 1))
        XCTAssertEqual(gate.currentState, .created)
        XCTAssertEqual(gate.currentTokenLength, 32)
        XCTAssertTrue(events.contains("TOKEN_LOADED gen=1"))

        let early = gate.acceptConnection(now: 101)
        XCTAssertFalse(early.beginAuth)
        XCTAssertNil(early.rejectError)
        XCTAssertEqual(gate.currentState, .created)

        gate.markDelivered(now: 102)
        XCTAssertEqual(gate.currentState, .delivered)
        XCTAssertTrue(events.contains("TOKEN_DELIVERED gen=1"))
        let accepted = gate.acceptConnection(now: 103)
        XCTAssertTrue(accepted.beginAuth)
        XCTAssertEqual(accepted.deadline!, 108, accuracy: 0.0001)
        XCTAssertEqual(gate.currentState, .authenticating)
    }

    func testTokenHexParsing() {
        XCTAssertEqual(AuthGate.parseHexToken(hexLine(tokenA)), tokenA)
        XCTAssertEqual(AuthGate.parseHexToken(hexLine(tokenA).uppercased() + "\n"), tokenA)
        XCTAssertNil(AuthGate.parseHexToken("abc"))
        XCTAssertNil(AuthGate.parseHexToken(String(repeating: "z", count: 64)))
        XCTAssertNil(AuthGate.parseHexToken(String(repeating: "0", count: 62)))
        let (gate, events) = makeGate()
        XCTAssertEqual(gate.loadToken(hexLine: "not-a-token", now: 0), .invalidFormat)
        XCTAssertEqual(gate.currentState, .none)
        XCTAssertTrue(events.contains("TOKEN_INVALID"))
        XCTAssertFalse(events.lines.joined().contains("not-a-token"))
    }

    func testCorrectTokenAuthenticatesConsumesAndKeepsLeftover() {
        let (gate, events) = makeGate()
        deliver(gate, tokenA, now: 100)
        let accept = gate.acceptConnection(now: 101)
        let helloBytes = encodeMessage(.hello, Data([0, 3, 0x09, 0x60, 0x0D, 0x40, 0x03, 0xE8, 60, 2, 0]))
        let decision = gate.receive(connectionID: accept.connectionID, bytes: authMessage(tokenA) + helloBytes, now: 101.5)
        XCTAssertEqual(decision, .authenticated(connectionID: accept.connectionID, leftover: helloBytes))
        XCTAssertEqual(gate.currentState, .authenticated)
        XCTAssertEqual(gate.currentFailureCount, 0)
        XCTAssertEqual(gate.currentTokenLength, 0)
        XCTAssertEqual(gate.boundConnection, accept.connectionID)
        XCTAssertNil(gate.activeAuthConnection)
        XCTAssertTrue(events.contains("AUTH_OK gen=1 conn=1"))
        XCTAssertFalse(events.lines.joined().contains(hexLine(tokenA)))
    }

    // MARK: Wrong Token / failure budget

    func testWrongTokenAccumulatesAcrossConnectionsAndThirdInvalidates() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 1000)
        gate.markDelivered(now: 1001)
        for attempt in 1...3 {
            let accepted = gate.acceptConnection(now: 1002 + Double(attempt))
            XCTAssertTrue(accepted.beginAuth, "attempt \(attempt) must get the free slot")
            let decision = gate.receive(connectionID: accepted.connectionID, bytes: authMessage(wrongToken), now: 1002.1 + Double(attempt))
            XCTAssertEqual(decision, .errorAndClose(.authFailed, "auth failed"))
            XCTAssertEqual(gate.currentFailureCount, attempt)
            XCTAssertTrue(events.contains("AUTH_FAILED attempts=\(attempt)/3 gen=1 conn=\(attempt)"))
            if attempt < 3 {
                XCTAssertEqual(gate.currentState, .delivered)
                XCTAssertEqual(gate.currentTokenLength, 32)
                XCTAssertNil(gate.activeAuthConnection)
            } else {
                XCTAssertEqual(gate.currentState, .invalidated)
                XCTAssertEqual(gate.currentTokenLength, 0)
                XCTAssertTrue(events.contains("TOKEN_INVALIDATED gen=1"))
            }
        }
        // Reconnect with the correct Token after invalidation is still rejected and not counted.
        let after = gate.acceptConnection(now: 1006)
        XCTAssertFalse(after.beginAuth)
        XCTAssertEqual(after.rejectError, .authFailed)
        XCTAssertEqual(gate.currentFailureCount, 3)
        XCTAssertEqual(gate.currentState, .invalidated)
        XCTAssertFalse(events.lines.joined().contains(hexLine(tokenA)))
        XCTAssertFalse(events.lines.joined().contains(hexLine(wrongToken)))
    }

    func testInterleavedTimeoutAndDisconnectDoNotResetOrIncrementFailureCount() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        // Two legal wrong Tokens -> failureCount = 2.
        for n in 1...2 {
            let t = Double(n)
            let a = gate.acceptConnection(now: t)
            XCTAssertTrue(a.beginAuth)
            XCTAssertEqual(gate.receive(connectionID: a.connectionID, bytes: authMessage(wrongToken), now: t + 0.1),
                           .errorAndClose(.authFailed, "auth failed"))
        }
        XCTAssertEqual(gate.currentFailureCount, 2)
        // AUTH timeout must not add or reset (all within the 30 s Token TTL).
        let timedOut = gate.acceptConnection(now: 3)
        XCTAssertTrue(timedOut.beginAuth)
        XCTAssertEqual(gate.timeout(connectionID: timedOut.connectionID, now: 8), .errorAndClose(.authTimeout, "auth timeout"))
        XCTAssertEqual(gate.currentFailureCount, 2)
        XCTAssertEqual(gate.currentState, .delivered)
        // Disconnect before AUTH must not add or reset.
        let dropped = gate.acceptConnection(now: 9)
        XCTAssertTrue(dropped.beginAuth)
        _ = gate.receive(connectionID: dropped.connectionID, bytes: Data([0x06, 0, 0, 0]), now: 9.1)
        XCTAssertEqual(gate.connectionClosed(connectionID: dropped.connectionID, now: 9.2), .authSlotReleased)
        XCTAssertEqual(gate.currentFailureCount, 2)
        XCTAssertEqual(gate.currentState, .delivered)
        // Third legal wrong Token -> invalidated; subsequent correct Token cannot authenticate.
        let third = gate.acceptConnection(now: 10)
        XCTAssertTrue(third.beginAuth)
        XCTAssertEqual(gate.receive(connectionID: third.connectionID, bytes: authMessage(wrongToken), now: 10.1),
                       .errorAndClose(.authFailed, "auth failed"))
        XCTAssertEqual(gate.currentFailureCount, 3)
        XCTAssertEqual(gate.currentState, .invalidated)
        XCTAssertTrue(events.contains("TOKEN_INVALIDATED gen=1"))
        let retry = gate.acceptConnection(now: 11)
        XCTAssertFalse(retry.beginAuth)
        XCTAssertEqual(retry.rejectError, .authFailed)
    }

    // MARK: Malformed messages

    func testMalformedAuthDoesNotCountAsWrongToken() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let cases: [(Data, ProtocolErrorCode, String)] = [
            (encodeMessage(.auth, authPayload34()), .malformedMessage, "malformed auth"),
            (encodeMessage(.auth, Data([UInt8](repeating: 0, count: 36))), .malformedMessage, "malformed auth"),
            (forgedAuth(method: 2, tokenLength: 32), .malformedMessage, "malformed auth"),
            (forgedAuth(method: 1, tokenLength: 31), .malformedMessage, "malformed auth"),
            (encodeMessage(.hello, Data()), .authRequired, "auth required"),
            (encodeMessage(.touch, Data([UInt8](repeating: 0, count: 7))), .authRequired, "auth required"),
            (encodeMessage(.errorFromClient, Data([0, 0x11, 0, 0])), .authRequired, "auth required"),
            (Data([0x99, 0, 0, 0, 0]), .malformedMessage, "unknown message type"),
        ]
        for (index, c) in cases.enumerated() {
            let t = 2 + Double(index)
            let accepted = gate.acceptConnection(now: t)
            XCTAssertTrue(accepted.beginAuth, "case \(index) should own the free slot")
            let decision = gate.receive(connectionID: accepted.connectionID, bytes: c.0, now: t + 0.1)
            XCTAssertEqual(decision, .errorAndClose(c.1, c.2), "case \(index)")
            XCTAssertEqual(gate.currentFailureCount, 0, "case \(index) must not count failure")
            XCTAssertEqual(gate.currentState, .delivered, "case \(index) token remains usable")
            XCTAssertNil(gate.activeAuthConnection)
            XCTAssertEqual(gate.currentTokenLength, 32)
        }
        // Oversized AUTH header is rejected as MESSAGE_TOO_LARGE without waiting for a payload.
        let big = gate.acceptConnection(now: 20)
        XCTAssertTrue(big.beginAuth)
        let bigHeader = Data([MsgType.auth.rawValue, 0x01, 0x00, 0x00, 0x01]) // 16 MiB + 1
        XCTAssertEqual(gate.receive(connectionID: big.connectionID, bytes: bigHeader, now: 20.1),
                       .errorAndClose(.messageTooLarge, "message too large"))
        XCTAssertEqual(gate.currentFailureCount, 0)
        XCTAssertEqual(gate.currentState, .delivered)
        // A valid Token still succeeds after all malformed attempts.
        let ok = gate.acceptConnection(now: 21)
        XCTAssertTrue(ok.beginAuth)
        XCTAssertEqual(gate.receive(connectionID: ok.connectionID, bytes: authMessage(tokenA), now: 21.1),
                       .authenticated(connectionID: ok.connectionID, leftover: Data()))
        XCTAssertFalse(events.lines.contains { $0.hasPrefix("AUTH_FAILED ") })
    }

    // MARK: Absolute 5 s deadline

    func testFragmentedAuthTimesOutAtAbsoluteDeadline() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let accepted = gate.acceptConnection(now: 10)
        XCTAssertTrue(accepted.beginAuth)
        XCTAssertEqual(accepted.deadline!, 15, accuracy: 0.0001)
        let msg = [UInt8](authMessage(tokenA))
        XCTAssertEqual(gate.receive(connectionID: accepted.connectionID, bytes: Data(msg[0..<5]), now: 14.0), .needMore)
        XCTAssertEqual(gate.receive(connectionID: accepted.connectionID, bytes: Data(msg[5..<25]), now: 14.9), .needMore)
        // Complete payload arrives after the 5 s absolute deadline: must time out, not authenticate.
        XCTAssertEqual(gate.receive(connectionID: accepted.connectionID, bytes: Data(msg[25...]), now: 15.001),
                       .errorAndClose(.authTimeout, "auth timeout"))
        XCTAssertEqual(gate.currentState, .delivered)
        XCTAssertEqual(gate.currentFailureCount, 0)
        XCTAssertNil(gate.activeAuthConnection)
        XCTAssertTrue(events.contains("AUTH_TIMEOUT gen=1 conn=1"))
        // Slot is free and the untouched Token can still authenticate on a new connection.
        let retry = gate.acceptConnection(now: 16)
        XCTAssertTrue(retry.beginAuth)
        XCTAssertEqual(gate.receive(connectionID: retry.connectionID, bytes: authMessage(tokenA), now: 16.1),
                       .authenticated(connectionID: retry.connectionID, leftover: Data()))
        XCTAssertEqual(gate.currentState, .authenticated)
    }

    func testCompleteAuthJustBeforeDeadlineSucceedsAndTimeoutIsNotCounted() {
        let (gate, _) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let accepted = gate.acceptConnection(now: 10)
        // At 14.999 the slot is still alive; incomplete payload needs more bytes.
        XCTAssertEqual(gate.receive(connectionID: accepted.connectionID, bytes: Data([UInt8](authMessage(tokenA)).prefix(39)), now: 14.999), .needMore)
        XCTAssertEqual(gate.timeout(connectionID: accepted.connectionID, now: 14.999), .needMore)
        XCTAssertEqual(gate.receive(connectionID: accepted.connectionID, bytes: Data([UInt8](authMessage(tokenA)).suffix(1)), now: 14.9999),
                       .authenticated(connectionID: accepted.connectionID, leftover: Data()))

        // Second gate: one byte per second, deadline never extends; timeout does not count.
        let (gate2, events2) = makeGate()
        gate2.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate2.markDelivered(now: 1)
        let a2 = gate2.acceptConnection(now: 10)
        let msg = [UInt8](authMessage(tokenA))
        var offset = 0
        for t in stride(from: 11.0, to: 15.0, by: 1.0) {
            let slice = Data(msg[offset..<min(offset + 8, msg.count)])
            offset = min(offset + 8, msg.count)
            XCTAssertEqual(gate2.receive(connectionID: a2.connectionID, bytes: slice, now: t), .needMore)
        }
        XCTAssertEqual(gate2.timeout(connectionID: a2.connectionID, now: 15.0), .errorAndClose(.authTimeout, "auth timeout"))
        XCTAssertEqual(gate2.currentFailureCount, 0)
        XCTAssertEqual(gate2.currentState, .delivered)
        XCTAssertTrue(events2.contains("AUTH_TIMEOUT gen=1 conn=1"))
    }

    func testDisconnectBeforeAuthDoesNotCountAndReleasesSlot() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let accepted = gate.acceptConnection(now: 2)
        XCTAssertTrue(accepted.beginAuth)
        _ = gate.receive(connectionID: accepted.connectionID, bytes: Data([UInt8](authMessage(tokenA)).prefix(10)), now: 2.5)
        XCTAssertEqual(gate.connectionClosed(connectionID: accepted.connectionID, now: 3), .authSlotReleased)
        XCTAssertEqual(gate.currentState, .delivered)
        XCTAssertEqual(gate.currentFailureCount, 0)
        XCTAssertNil(gate.activeAuthConnection)
        XCTAssertFalse(events.lines.contains { $0.hasPrefix("AUTH_TIMEOUT ") })
        // Same Token may retry on a new connection.
        let retry = gate.acceptConnection(now: 4)
        XCTAssertTrue(retry.beginAuth)
        XCTAssertEqual(gate.receive(connectionID: retry.connectionID, bytes: authMessage(tokenA), now: 4.1),
                       .authenticated(connectionID: retry.connectionID, leftover: Data()))
    }

    // MARK: Auth slot / concurrency

    func testAuthInProgressDoesNotCountAndMainSuccessRejectsOthers() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let main = gate.acceptConnection(now: 10)
        XCTAssertTrue(main.beginAuth)
        let concurrent = gate.acceptConnection(now: 10.1)
        XCTAssertFalse(concurrent.beginAuth)
        XCTAssertEqual(concurrent.rejectError, .authInProgress)
        XCTAssertEqual(gate.currentState, .authenticating)
        XCTAssertEqual(gate.currentFailureCount, 0)
        XCTAssertEqual(gate.activeAuthConnection, main.connectionID)
        XCTAssertEqual(events.count("AUTH_IN_PROGRESS gen=1 conn=2"), 1)

        XCTAssertEqual(gate.receive(connectionID: main.connectionID, bytes: authMessage(tokenA), now: 10.2),
                       .authenticated(connectionID: main.connectionID, leftover: Data()))
        // After main succeeded, other connections are rejected with AUTH_FAILED, never IN_PROGRESS.
        let after = gate.acceptConnection(now: 10.3)
        XCTAssertFalse(after.beginAuth)
        XCTAssertEqual(after.rejectError, .authFailed)
        XCTAssertEqual(events.count("AUTH_IN_PROGRESS gen=1 conn=2"), 1)
        XCTAssertEqual(gate.currentState, .authenticated)
        XCTAssertEqual(gate.boundConnection, main.connectionID)
        XCTAssertEqual(gate.currentFailureCount, 0)
    }

    func testMainTimeoutReleasesSlotForCompetingConnection() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let main = gate.acceptConnection(now: 10)
        XCTAssertTrue(main.beginAuth)
        let rejected = gate.acceptConnection(now: 11)
        XCTAssertEqual(rejected.rejectError, .authInProgress)
        XCTAssertEqual(gate.timeout(connectionID: main.connectionID, now: 15), .errorAndClose(.authTimeout, "auth timeout"))
        XCTAssertEqual(gate.currentState, .delivered)
        XCTAssertEqual(gate.currentFailureCount, 0)
        XCTAssertNil(gate.activeAuthConnection)
        let competitor = gate.acceptConnection(now: 16)
        XCTAssertTrue(competitor.beginAuth)
        XCTAssertEqual(gate.receive(connectionID: competitor.connectionID, bytes: authMessage(tokenA), now: 16.5),
                       .authenticated(connectionID: competitor.connectionID, leftover: Data()))
        XCTAssertTrue(events.contains("AUTH_TIMEOUT gen=1 conn=1"))
        XCTAssertEqual(gate.currentFailureCount, 0)
    }

    func testConcurrentAuthenticationIsAtomic() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let iterations = 16
        let lock = NSLock()
        var authenticated = 0
        var rejections: [ProtocolErrorCode] = []
        var failures = 0
        DispatchQueue.concurrentPerform(iterations: iterations) { _ in
            let decision = gate.acceptConnection(now: 2)
            if decision.beginAuth {
                let result = gate.receive(connectionID: decision.connectionID, bytes: authMessage(tokenA), now: 2.1)
                if case .authenticated = result {
                    lock.lock(); authenticated += 1; lock.unlock()
                } else {
                    lock.lock(); failures += 1; lock.unlock()
                }
            } else {
                lock.lock()
                if let e = decision.rejectError { rejections.append(e) } else { failures += 1 }
                lock.unlock()
            }
        }
        XCTAssertEqual(authenticated, 1)
        XCTAssertEqual(failures, 0)
        XCTAssertEqual(rejections.count, iterations - 1)
        XCTAssertTrue(rejections.allSatisfy { $0 == .authInProgress || $0 == .authFailed })
        XCTAssertEqual(gate.currentState, .authenticated)
        XCTAssertEqual(gate.currentFailureCount, 0)
        XCTAssertEqual(events.lines.filter { $0.hasPrefix("AUTH_OK ") }.count, 1)
        XCTAssertEqual(gate.currentTokenLength, 0)
    }

    // MARK: Token reuse / TTL / generations

    func testConsumedTokenCannotBeReused() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let first = gate.acceptConnection(now: 2)
        XCTAssertEqual(gate.receive(connectionID: first.connectionID, bytes: authMessage(tokenA), now: 2.1),
                       .authenticated(connectionID: first.connectionID, leftover: Data()))
        // While bound connection is alive, another connection using the same Token is rejected.
        let replay = gate.acceptConnection(now: 3)
        XCTAssertFalse(replay.beginAuth)
        XCTAssertEqual(replay.rejectError, .authFailed)
        XCTAssertEqual(gate.currentState, .authenticated)
        XCTAssertEqual(gate.boundConnection, first.connectionID)
        XCTAssertEqual(gate.currentFailureCount, 0)

        // Disconnect invalidates the consumed Token.
        XCTAssertEqual(gate.connectionClosed(connectionID: first.connectionID, now: 4), .boundInvalidated)
        XCTAssertEqual(gate.currentState, .invalidated)
        XCTAssertTrue(events.contains("TOKEN_INVALIDATED gen=1"))
        let afterDisconnect = gate.acceptConnection(now: 5)
        XCTAssertFalse(afterDisconnect.beginAuth)
        XCTAssertEqual(afterDisconnect.rejectError, .authFailed)
        XCTAssertEqual(gate.currentFailureCount, 0)
    }

    func testTokenTTLExpiresFromCreationAndDoesNotAffectAuthenticatedSession() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 100)
        XCTAssertTrue(gate.tick(now: 129.999).isEmpty)
        XCTAssertEqual(gate.currentState, .created)
        XCTAssertTrue(gate.tick(now: 130.0).isEmpty)
        XCTAssertEqual(gate.currentState, .invalidated)
        XCTAssertEqual(gate.currentTokenLength, 0)
        XCTAssertTrue(events.contains("AUTH_TOKEN_EXPIRED gen=1"))
        let expired = gate.acceptConnection(now: 130.1)
        XCTAssertFalse(expired.beginAuth)
        XCTAssertEqual(expired.rejectError, .authFailed)

        // TTL is measured from Created, not from DELIVERED.
        let (gate2, events2) = makeGate()
        gate2.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate2.markDelivered(now: 10)
        XCTAssertTrue(gate2.tick(now: 29.999).isEmpty)
        XCTAssertEqual(gate2.currentState, .delivered)
        XCTAssertTrue(gate2.tick(now: 30).isEmpty)
        XCTAssertEqual(gate2.currentState, .invalidated)
        XCTAssertTrue(events2.contains("AUTH_TOKEN_EXPIRED gen=1"))

        // TTL expiry while a main connection is authenticating closes that connection.
        let (gate3, events3) = makeGate()
        gate3.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate3.markDelivered(now: 25)
        let late = gate3.acceptConnection(now: 26)
        XCTAssertTrue(late.beginAuth)
        XCTAssertEqual(gate3.tick(now: 30), [late.connectionID])
        XCTAssertEqual(gate3.currentState, .invalidated)
        XCTAssertEqual(gate3.receive(connectionID: late.connectionID, bytes: authMessage(tokenA), now: 30.1).isErrorAndClose, true)
        XCTAssertTrue(events3.contains("AUTH_TOKEN_EXPIRED gen=1"))

        // Authenticated state stops TTL entirely.
        let (gate4, _) = makeGate()
        gate4.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate4.markDelivered(now: 1)
        let a = gate4.acceptConnection(now: 2)
        XCTAssertEqual(gate4.receive(connectionID: a.connectionID, bytes: authMessage(tokenA), now: 2.1),
                       .authenticated(connectionID: a.connectionID, leftover: Data()))
        XCTAssertTrue(gate4.tick(now: 10_000).isEmpty)
        XCTAssertEqual(gate4.currentState, .authenticated)
        XCTAssertEqual(gate4.boundConnection, a.connectionID)
    }

    func testExplicitInvalidateAndReplaceZeroToken() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        gate.invalidate(now: 2)
        XCTAssertEqual(gate.currentState, .invalidated)
        XCTAssertEqual(gate.currentTokenLength, 0)
        XCTAssertTrue(events.contains("TOKEN_INVALIDATED gen=1"))
        let r = gate.acceptConnection(now: 3)
        XCTAssertEqual(r.rejectError, .authFailed)
    }

    func testOldGenerationEventsCannotAffectNewToken() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let old = gate.acceptConnection(now: 2)
        XCTAssertEqual(gate.receive(connectionID: old.connectionID, bytes: authMessage(tokenA), now: 2.1),
                       .authenticated(connectionID: old.connectionID, leftover: Data()))

        // Replace with a new Token: old Token invalidated, old bound connection queued for close.
        XCTAssertEqual(gate.loadToken(hexLine: hexLine(tokenB), now: 3), .loaded(generation: 2))
        XCTAssertEqual(gate.currentState, .created)
        XCTAssertEqual(gate.currentTokenGeneration, 2)
        XCTAssertEqual(gate.takeConnectionsToClose(), [old.connectionID])
        gate.markDelivered(now: 4)
        let fresh = gate.acceptConnection(now: 5)
        XCTAssertTrue(fresh.beginAuth)
        XCTAssertNotEqual(fresh.connectionID, old.connectionID)

        // Late events from the old connection must not touch the new Token or its slot.
        XCTAssertEqual(gate.connectionClosed(connectionID: old.connectionID, now: 5.5), .none)
        XCTAssertEqual(gate.receive(connectionID: old.connectionID, bytes: authMessage(tokenB), now: 5.6),
                       .errorAndClose(.authFailed, "auth failed"))
        XCTAssertEqual(gate.timeout(connectionID: old.connectionID, now: 100), .needMore)
        XCTAssertEqual(gate.currentState, .authenticating)
        XCTAssertEqual(gate.activeAuthConnection, fresh.connectionID)
        XCTAssertEqual(gate.currentTokenLength, 32)

        // New connection still authenticates with the new Token.
        XCTAssertEqual(gate.receive(connectionID: fresh.connectionID, bytes: authMessage(tokenB), now: 6),
                       .authenticated(connectionID: fresh.connectionID, leftover: Data()))
        XCTAssertEqual(gate.connectionClosed(connectionID: old.connectionID, now: 7), .none)
        XCTAssertEqual(gate.currentState, .authenticated)
        XCTAssertEqual(gate.boundConnection, fresh.connectionID)
        XCTAssertEqual(events.lines.filter { $0.hasPrefix("AUTH_OK ") }.count, 2)
        XCTAssertTrue(events.contains("AUTH_OK gen=1 conn=1"))
        XCTAssertTrue(events.contains("AUTH_OK gen=2 conn=2"))
    }

    func testReportAuthOkDeferredToServerCommitPoint() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let accepted = gate.acceptConnection(now: 2)
        XCTAssertEqual(gate.receive(connectionID: accepted.connectionID, bytes: authMessage(tokenA), now: 2.1, reportAuthOK: false),
                       .authenticated(connectionID: accepted.connectionID, leftover: Data()))
        XCTAssertFalse(events.lines.contains { $0.hasPrefix("AUTH_OK ") },
                       "Server emits AUTH_OK only at the binding commit point")
        XCTAssertEqual(gate.commitBinding(connectionID: accepted.connectionID), 1)
        XCTAssertEqual(events.count("AUTH_OK gen=1 conn=1"), 1)
        XCTAssertEqual(gate.currentState, .authenticated)

        // INVALIDATE before the Server commit: commitBinding must fail and never emit AUTH_OK.
        let (gate2, events2) = makeGate()
        gate2.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate2.markDelivered(now: 1)
        let accepted2 = gate2.acceptConnection(now: 2)
        XCTAssertEqual(gate2.receive(connectionID: accepted2.connectionID, bytes: authMessage(tokenA), now: 2.1, reportAuthOK: false),
                       .authenticated(connectionID: accepted2.connectionID, leftover: Data()))
        gate2.invalidate(now: 2.2)
        XCTAssertNil(gate2.commitBinding(connectionID: accepted2.connectionID))
        XCTAssertFalse(events2.lines.contains { $0.hasPrefix("AUTH_OK ") })
        XCTAssertEqual(gate2.currentState, .invalidated)
        XCTAssertNil(gate2.boundConnection)
    }

    // MARK: Token generation / connection identity on stdout

    func testTokenGenerationIncrementsMonotonicallyAndEventsCarryCorrectGen() {
        let (gate, events) = makeGate()
        XCTAssertEqual(gate.loadToken(hexLine: hexLine(tokenA), now: 0), .loaded(generation: 1))
        gate.markDelivered(now: 1)
        XCTAssertTrue(events.contains("TOKEN_LOADED gen=1"))
        XCTAssertTrue(events.contains("TOKEN_DELIVERED gen=1"))

        XCTAssertEqual(gate.loadToken(hexLine: hexLine(tokenB), now: 2), .loaded(generation: 2))
        gate.markDelivered(now: 3)
        XCTAssertTrue(events.contains("TOKEN_LOADED gen=2"))
        XCTAssertTrue(events.contains("TOKEN_DELIVERED gen=2"))

        XCTAssertEqual(gate.loadToken(hexLine: hexLine(tokenA), now: 4), .loaded(generation: 3))
        gate.markDelivered(now: 5)
        XCTAssertTrue(events.contains("TOKEN_LOADED gen=3"))
        XCTAssertTrue(events.contains("TOKEN_DELIVERED gen=3"))
        XCTAssertEqual(events.count("TOKEN_LOADED gen=1"), 1)
        XCTAssertEqual(events.count("TOKEN_LOADED gen=2"), 1)
        XCTAssertEqual(events.count("TOKEN_LOADED gen=3"), 1)
    }

    func testAuthEventCarriesTokenGenerationAndConnectionID() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let accepted = gate.acceptConnection(now: 2)
        XCTAssertEqual(accepted.connectionID, 1)
        XCTAssertTrue(events.contains("AUTHENTICATING gen=1 conn=1"))
        XCTAssertEqual(gate.receive(connectionID: accepted.connectionID, bytes: authMessage(tokenA),
                                    now: 2.1, reportAuthOK: false),
                       .authenticated(connectionID: accepted.connectionID, leftover: Data()))
        XCTAssertEqual(gate.commitBinding(connectionID: accepted.connectionID), 1)
        XCTAssertTrue(events.contains("AUTH_OK gen=1 conn=1"))
    }

    func testAuthTimeoutAndFailureKeepTheirOriginalGenerationAndConnection() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let first = gate.acceptConnection(now: 2)
        XCTAssertTrue(first.beginAuth)
        XCTAssertEqual(gate.timeout(connectionID: first.connectionID, now: 7),
                       .errorAndClose(.authTimeout, "auth timeout"))
        XCTAssertTrue(events.contains("AUTH_TIMEOUT gen=1 conn=1"))

        // New Token: late events belonging to the old connection/token must not claim gen=2.
        XCTAssertEqual(gate.loadToken(hexLine: hexLine(tokenB), now: 8), .loaded(generation: 2))
        gate.markDelivered(now: 9)
        let second = gate.acceptConnection(now: 10)
        XCTAssertTrue(second.beginAuth)
        XCTAssertEqual(second.connectionID, 2)
        XCTAssertTrue(events.contains("AUTHENTICATING gen=2 conn=2"))
        XCTAssertEqual(gate.receive(connectionID: second.connectionID, bytes: authMessage(wrongToken), now: 10.1),
                       .errorAndClose(.authFailed, "auth failed"))
        XCTAssertTrue(events.contains("AUTH_FAILED attempts=1/3 gen=2 conn=2"))
        XCTAssertEqual(events.count("AUTH_FAILED attempts=1/3 gen=1 conn=1"), 0)
        XCTAssertEqual(gate.timeout(connectionID: first.connectionID, now: 20), .needMore)
    }

    func testAuthTokenExpiredIsBoundToExpiredTokenGeneration() {
        let (gate, events) = makeGate()
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        XCTAssertTrue(gate.tick(now: 30).isEmpty)
        XCTAssertEqual(gate.currentState, .invalidated)
        XCTAssertTrue(events.contains("AUTH_TOKEN_EXPIRED gen=1"))

        gate.loadToken(hexLine: hexLine(tokenB), now: 31)
        gate.markDelivered(now: 32)
        // The old expiration line must not be relabelled as the new generation.
        XCTAssertEqual(events.count("AUTH_TOKEN_EXPIRED gen=1"), 1)
        XCTAssertEqual(events.count("AUTH_TOKEN_EXPIRED gen=2"), 0)
        XCTAssertTrue(events.contains("TOKEN_LOADED gen=2"))
        gate.acceptConnection(now: 33)
        _ = gate.tick(now: 61)
        XCTAssertTrue(events.contains("AUTH_TOKEN_EXPIRED gen=2"))
    }

    func testConcurrentStatusLinesAreCompleteSingleLines() {
        let collector = StatusLineCollector()
        let gate = AuthGate(timeouts: .frozen, emit: { collector.append($0) })
        gate.loadToken(hexLine: hexLine(tokenA), now: 0)
        gate.markDelivered(now: 1)
        let iterations = 64
        DispatchQueue.concurrentPerform(iterations: iterations) { _ in
            _ = gate.acceptConnection(now: 2)
        }
        let lines = collector.lines
        // 2 Token lines + 2 lines (TCP_CONNECTED + AUTHENTICATING/AUTH_IN_PROGRESS) per accept.
        XCTAssertEqual(lines.count, iterations * 2 + 2)
        let allowed = ["TOKEN_LOADED gen=1", "TOKEN_DELIVERED gen=1"]
        for line in lines {
            XCTAssertFalse(line.contains("\n"))
            if allowed.contains(line) { continue }
            let parts = line.split(separator: " ")
            let isConnect = parts.count == 2 && parts[0] == "TCP_CONNECTED" && parts[1].hasPrefix("conn=")
            let isAuthAction = parts.count == 3
                && (parts[0] == "AUTH_IN_PROGRESS" || parts[0] == "AUTHENTICATING")
                && parts[1] == "gen=1" && parts[2].hasPrefix("conn=")
            XCTAssertTrue(isConnect || isAuthAction, "unexpected/incomplete status line: \(line)")
        }
    }

    func testConstantTimeEquals() {
        XCTAssertTrue(constantTimeEquals(tokenA, tokenA))
        XCTAssertFalse(constantTimeEquals(tokenA, wrongToken))
        XCTAssertFalse(constantTimeEquals(tokenA, Array(tokenA.dropLast())))
        XCTAssertFalse(constantTimeEquals([], [0]))
        XCTAssertTrue(constantTimeEquals([], []))
    }
}

private extension AuthReceiveDecision {
    var isErrorAndClose: Bool {
        if case .errorAndClose = self { return true }
        return false
    }
}
