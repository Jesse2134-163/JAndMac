import XCTest
@testable import JAndMacGUI

/// M5-007D-02B-03-02C-A: GUI validation of Host Token generation + connection identity.
/// Ensures old generation/connection events from a previous Token attempt or an old TCP
/// connection can never authenticate, go online, redeliver, fail or zeroize a new attempt.
final class SessionAuthIdentityTests: XCTestCase {
    private func started(now: Double = 100, hostID: UInt64 = 7,
                         tokenLoadedGeneration tokenGen: UInt64 = 1)
        -> (session: GuiAuthSession, attempt: TokenAttempt, hostID: UInt64) {
        let session = GuiAuthSession()
        guard case .success(let attempt) = session.startNewSession(now: now) else {
            fatalError("token generation failed")
        }
        let actions = session.hostStarted(generation: attempt.generation, hostInstanceID: hostID, now: now)
        XCTAssertEqual(actions, [.writeTokenLine(attempt.token.hex)])
        if tokenGen > 0 {
            XCTAssertEqual(session.handleStdoutLine("TOKEN_LOADED gen=\(tokenGen)",
                                                    hostInstanceID: hostID, now: now + 1), [])
        }
        return (session, attempt, hostID)
    }

    private func delivered(now: Double = 100, hostID: UInt64 = 7)
        -> (session: GuiAuthSession, attempt: TokenAttempt, hostID: UInt64) {
        let result = started(now: now, hostID: hostID)
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: result.attempt.sessionID,
                                                       generation: result.attempt.generation,
                                                       hostInstanceID: hostID, now: now + 1.1),
                       [.writeControlLine("DELIVERED")])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
        return result
    }

    private func recoverWithRouteA(_ result: (session: GuiAuthSession, attempt: TokenAttempt, hostID: UInt64),
                                   now: Double = 110) -> AndroidRedeliveryRequest {
        let outcome = result.session.handleRetryExhausted(
            sessionID: result.attempt.sessionID, generation: result.attempt.generation,
            hostInstanceID: result.hostID, now: now)
        guard let recovery = outcome.recovery else {
            fatalError("expected route-A recovery, got \(outcome)")
        }
        return recovery
    }

    private func deliverRecoveredAttempt(_ result: (session: GuiAuthSession, attempt: TokenAttempt, hostID: UInt64),
                                         recovery: AndroidRedeliveryRequest,
                                         hostGeneration: UInt64 = 2,
                                         now: Double = 111) {
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=\(hostGeneration)",
                                                       hostInstanceID: result.hostID, now: now), [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: recovery.sessionID,
                                                       generation: recovery.generation,
                                                       hostInstanceID: result.hostID, now: now + 1),
                       [.writeControlLine("DELIVERED")])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
    }

    // MARK: TOKEN_LOADED binding

    func testCurrentGenerationTokenLoadedBindsAndOlderGenerationDoesNot() {
        let result = delivered(now: 100, hostID: 7)
        XCTAssertEqual(result.session.currentHostTokenGeneration, 1)

        let recovery = recoverWithRouteA(result)
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        XCTAssertNil(result.session.currentHostTokenGeneration)

        // A delayed TOKEN_LOADED from the previous Host generation must not bind.
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=1",
                                                       hostInstanceID: 7, now: 111), [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        XCTAssertNil(result.session.currentHostTokenGeneration)

        // Only a newer generation binds to the new attempt.
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=2",
                                                       hostInstanceID: 7, now: 112), [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(result.session.currentHostTokenGeneration, 2)
        XCTAssertEqual(recovery.generation, result.session.currentGeneration)
    }

    func testHostTokenGenerationIsIndependentOfGuiGeneration() {
        // Host generation can be any positive number; GUI generation starts at 1. They are never
        // compared numerically.
        let result = started(now: 100, hostID: 7, tokenLoadedGeneration: 7)
        XCTAssertEqual(result.session.currentHostTokenGeneration, 7)
        XCTAssertEqual(result.session.currentGeneration, 1)
        XCTAssertNotEqual(result.session.currentHostTokenGeneration, UInt64(result.session.currentGeneration))
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: result.attempt.sessionID,
                                                       generation: result.attempt.generation,
                                                       hostInstanceID: 7, now: 102),
                       [.writeControlLine("DELIVERED")])
        XCTAssertEqual(result.session.handleStdoutLine("AUTHENTICATING gen=7 conn=4",
                                                       hostInstanceID: 7, now: 103), [])
        XCTAssertEqual(result.session.currentAcceptedConnectionID, 4)
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=7 conn=4",
                                                       hostInstanceID: 7, now: 104), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=7 conn=4",
                                                       hostInstanceID: 7, now: 105), [])
        XCTAssertEqual(result.session.currentState, .sessionOnline)
        XCTAssertTrue(result.session.currentState.isRunning)
    }

    // MARK: Old generation auth/session events

    func testOldGenerationAuthOKCannotAuthenticateNewAttempt() {
        let result = delivered(now: 100, hostID: 7)
        let recovery = recoverWithRouteA(result)
        deliverRecoveredAttempt(result, recovery: recovery)
        XCTAssertNil(result.session.currentAcceptedConnectionID)

        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=1 conn=1",
                                                       hostInstanceID: 7, now: 113), [])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
        XCTAssertNil(result.session.currentAcceptedConnectionID)

        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=2 conn=2",
                                                       hostInstanceID: 7, now: 114), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        XCTAssertEqual(result.session.currentAcceptedConnectionID, 2)
    }

    func testOldGenerationAuthTokenExpiredDoesNotTerminateNewAttempt() {
        let result = delivered(now: 100, hostID: 7)
        let recovery = recoverWithRouteA(result)
        // While the new attempt is still delivering, an old expiration line is harmless.
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_TOKEN_EXPIRED gen=1",
                                                       hostInstanceID: 7, now: 111), [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)

        deliverRecoveredAttempt(result, recovery: recovery)
        // Old-generation expiry must not fail the new attempt.
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_TOKEN_EXPIRED gen=1",
                                                       hostInstanceID: 7, now: 113), [])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
        XCTAssertNotNil(result.session.currentAttempt)

        // The new generation's expiry still fails it.
        let expired = result.session.handleStdoutLine("AUTH_TOKEN_EXPIRED gen=2",
                                                      hostInstanceID: 7, now: 131)
        XCTAssertEqual(expired, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("会话凭据已过期"))
        XCTAssertNil(result.session.currentAttempt)
    }

    func testOldGenerationSessionOnlineCannotMakeNewAttemptRunning() {
        let result = delivered(now: 100, hostID: 7)
        let recovery = recoverWithRouteA(result)
        deliverRecoveredAttempt(result, recovery: recovery)
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=2 conn=2",
                                                       hostInstanceID: 7, now: 113), [])
        XCTAssertEqual(result.session.currentState, .authenticated)

        // Old generation and old connection SESSION_ONLINE lines are ignored.
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=1 conn=1",
                                                       hostInstanceID: 7, now: 114), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=2 conn=1",
                                                       hostInstanceID: 7, now: 115), [])
        XCTAssertEqual(result.session.currentState, .authenticated)

        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=2 conn=2",
                                                       hostInstanceID: 7, now: 116), [])
        XCTAssertEqual(result.session.currentState, .sessionOnline)
        XCTAssertTrue(result.session.currentState.isRunning)
    }

    func testOldGenerationSessionDisconnectedDoesNotTriggerRedelivery() throws {
        let result = delivered(now: 100, hostID: 7)
        let recovery = recoverWithRouteA(result)
        deliverRecoveredAttempt(result, recovery: recovery)
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=2 conn=2",
                                                       hostInstanceID: 7, now: 113), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        let attemptBefore = try XCTUnwrap(result.session.currentAttempt)

        XCTAssertEqual(result.session.handleStdoutLine("SESSION_DISCONNECTED gen=1 conn=1",
                                                       hostInstanceID: 7, now: 114), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        XCTAssertEqual(result.session.currentAttempt, attemptBefore)
        XCTAssertEqual(result.session.currentGeneration, recovery.generation)
        XCTAssertEqual(result.session.currentHostTokenGeneration, 2)
        XCTAssertEqual(result.session.currentAcceptedConnectionID, 2)

        // The current attempt's disconnect still follows the bounded redelivery path.
        let actions = result.session.handleStdoutLine("SESSION_DISCONNECTED gen=2 conn=2",
                                                      hostInstanceID: 7, now: 115)
        XCTAssertEqual(actions, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("会话已断开，且重发次数已用尽"))
    }

    func testOldConnectionIDEventsCannotAdvanceNewConnectionState() {
        let result = delivered(now: 100, hostID: 7)
        XCTAssertEqual(result.session.handleStdoutLine("AUTHENTICATING gen=1 conn=1",
                                                       hostInstanceID: 7, now: 102), [])
        XCTAssertEqual(result.session.currentState, .authenticating)
        XCTAssertEqual(result.session.currentAcceptedConnectionID, 1)

        // Same generation but an old/different connection cannot authenticate the attempt.
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=1 conn=2",
                                                       hostInstanceID: 7, now: 103), [])
        XCTAssertEqual(result.session.currentState, .authenticating)
        XCTAssertEqual(result.session.currentAcceptedConnectionID, 1)

        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=1 conn=1",
                                                       hostInstanceID: 7, now: 104), [])
        XCTAssertEqual(result.session.currentState, .authenticated)

        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=1 conn=2",
                                                       hostInstanceID: 7, now: 105), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=1 conn=1",
                                                       hostInstanceID: 7, now: 106), [])
        XCTAssertEqual(result.session.currentState, .sessionOnline)
    }

    func testOldConnectionFailedEventAfterNewConnectionAcceptedIsIgnored() {
        let result = delivered(now: 100, hostID: 7)
        XCTAssertEqual(result.session.handleStdoutLine("AUTHENTICATING gen=1 conn=1",
                                                       hostInstanceID: 7, now: 102), [])
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=1 conn=1",
                                                       hostInstanceID: 7, now: 103), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        // A timeout line claiming a different connection id cannot affect the accepted attempt.
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_TIMEOUT gen=1 conn=2",
                                                       hostInstanceID: 7, now: 104), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
    }

    func testMissingGenerationOrConnectionLinesHaveNoEffect() {
        let result = delivered(now: 100, hostID: 7)
        for line in ["TOKEN_LOADED", "AUTHENTICATING", "AUTH_OK", "AUTH_TIMEOUT",
                     "AUTH_FAILED attempts=1/3", "AUTH_TOKEN_EXPIRED", "SESSION_ONLINE"] {
            XCTAssertEqual(result.session.handleStdoutLine(line, hostInstanceID: 7, now: 105), [],
                           "line without gen/conn must be invalid: \(line)")
        }
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
        XCTAssertEqual(result.session.currentAttempt?.sessionID, result.attempt.sessionID)
        XCTAssertEqual(result.session.currentGeneration, result.attempt.generation)
        // Only a valid current-generation line still advances it.
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=1 conn=1",
                                                       hostInstanceID: 7, now: 106), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
    }

    // MARK: Loopback integration: delayed old Session events vs new attempt

    /// Simulates the full event stream of one Host process: old attempt authenticates on
    /// connection 1 (its Session work is delayed), retry-exhausted triggers route-A recovery,
    /// Host loads Token generation 2 and a new connection authenticates, then the delayed old
    /// SESSION_ONLINE / SESSION_DISCONNECTED lines arrive. Only the new generation may advance the
    /// new attempt to running.
    func testLoopbackDelayedOldSessionEventsCannotAdvanceNewAttempt() {
        let result = delivered(now: 100, hostID: 7)
        XCTAssertEqual(result.session.handleStdoutLine("AUTHENTICATING gen=1 conn=1",
                                                       hostInstanceID: 7, now: 102), [])
        XCTAssertEqual(result.session.currentState, .authenticating)

        let recovery = recoverWithRouteA(result)
        deliverRecoveredAttempt(result, recovery: recovery, hostGeneration: 2, now: 111)

        XCTAssertEqual(result.session.handleStdoutLine("AUTHENTICATING gen=2 conn=2",
                                                       hostInstanceID: 7, now: 113), [])
        XCTAssertEqual(result.session.currentState, .authenticating)
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=2 conn=2",
                                                       hostInstanceID: 7, now: 114), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        XCTAssertFalse(result.session.currentState.isRunning)

        // Delayed old Session events (old generation, old connection) are ignored:
        // neither running, nor disconnected/redelivery, nor failure.
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=1 conn=1",
                                                       hostInstanceID: 7, now: 115), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_DISCONNECTED gen=1 conn=1",
                                                       hostInstanceID: 7, now: 116), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        XCTAssertNotNil(result.session.currentAttempt)
        XCTAssertEqual(result.session.currentHostTokenGeneration, 2)
        XCTAssertEqual(result.session.currentAcceptedConnectionID, 2)

        // New generation/connection sequence reaches running only through SESSION_ONLINE.
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=2 conn=2",
                                                       hostInstanceID: 7, now: 117), [])
        XCTAssertEqual(result.session.currentState, .sessionOnline)
        XCTAssertTrue(result.session.currentState.isRunning)
    }
}
