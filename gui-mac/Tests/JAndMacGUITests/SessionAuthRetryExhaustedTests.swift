import XCTest
@testable import JAndMacGUI

/// M5-007D-02B-03-02B: GUI SessionAuth consumption of the Android retry-exhausted notice,
/// route-A recovery on the existing Host process, idempotency and race protection.
final class SessionAuthRetryExhaustedTests: XCTestCase {
    private func started(now: Double = 100, hostID: UInt64 = 7)
        -> (session: GuiAuthSession, attempt: TokenAttempt, generation: Int, hostID: UInt64) {
        let session = GuiAuthSession()
        guard case .success(let attempt) = session.startNewSession(now: now) else {
            fatalError("token generation failed")
        }
        let actions = session.hostStarted(generation: attempt.generation, hostInstanceID: hostID, now: now)
        XCTAssertEqual(actions, [.writeTokenLine(attempt.token.hex)])
        return (session, attempt, attempt.generation, hostID)
    }

    private func delivered(now: Double = 100, hostID: UInt64 = 7)
        -> (session: GuiAuthSession, attempt: TokenAttempt, generation: Int, hostID: UInt64) {
        let result = started(now: now, hostID: hostID)
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=1", hostInstanceID: hostID, now: now + 1), [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: result.attempt.sessionID,
                                                       generation: result.attempt.generation,
                                                       hostInstanceID: hostID, now: now + 1.1),
                       [.writeControlLine("DELIVERED")])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
        return result
    }

    private func writeTokenHex(in actions: [AuthAction]) -> String? {
        for action in actions {
            if case .writeTokenLine(let hex) = action { return hex }
        }
        return nil
    }

    private func isLowerHex(_ value: String, length: Int) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == length else { return false }
        return bytes.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    // MARK: A. Notice validation

    func testValidNoticeTriggersRouteARecoveryOnExistingHost() throws {
        let result = delivered(now: 100, hostID: 7)
        let oldAttempt = result.attempt
        let outcome = result.session.handleRetryExhausted(
            sessionID: oldAttempt.sessionID, generation: oldAttempt.generation,
            hostInstanceID: result.hostID, now: 110)

        XCTAssertNil(outcome.failureReason)
        let recovery = try XCTUnwrap(outcome.recovery, "valid notice must trigger route-A recovery")
        XCTAssertEqual(outcome.actions.count, 2)
        XCTAssertEqual(outcome.actions[0], .writeControlLine("INVALIDATE"))
        XCTAssertEqual(outcome.actions.filter { $0 == .writeControlLine("DELIVERED") }, [],
                       "recovery must never send DELIVERED before the new Android ACK")

        let newHex = try XCTUnwrap(writeTokenHex(in: outcome.actions))
        XCTAssertEqual(newHex.count, 64)
        XCTAssertTrue(isLowerHex(newHex, length: 64))

        let newAttempt = try XCTUnwrap(result.session.currentAttempt)
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        XCTAssertEqual(newAttempt.generation, oldAttempt.generation + 1)
        XCTAssertEqual(result.session.currentGeneration, newAttempt.generation)
        XCTAssertEqual(recovery.generation, newAttempt.generation)
        XCTAssertEqual(recovery.sessionID, newAttempt.sessionID)
        XCTAssertEqual(recovery.hostInstanceID, result.hostID)
        XCTAssertEqual(newAttempt.hostInstanceID, result.hostID, "hostInstanceID must stay on the existing Host")

        XCTAssertNotEqual(newAttempt.sessionID, oldAttempt.sessionID)
        XCTAssertTrue(isLowerHex(newAttempt.sessionID, length: 16))
        XCTAssertEqual(newAttempt.token.bytes.count, 32)
        XCTAssertNotEqual(newAttempt.token, oldAttempt.token)
        XCTAssertNotEqual(newAttempt.token.hex, oldAttempt.token.hex)
        XCTAssertEqual(newAttempt.token.hex, newHex)
        XCTAssertEqual(outcome.actions[1], .writeTokenLine(newAttempt.token.hex))
    }

    func testNoticeWithMismatchedSessionIDIsIgnored() {
        let result = delivered(now: 100, hostID: 7)
        let wrongSID = result.attempt.sessionID == "0000000000000000" ? "1111111111111111" : "0000000000000000"
        let outcome = result.session.handleRetryExhausted(
            sessionID: wrongSID, generation: result.attempt.generation,
            hostInstanceID: result.hostID, now: 110)
        XCTAssertEqual(outcome, .ignored)
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
        XCTAssertEqual(result.session.currentGeneration, result.generation)
        XCTAssertEqual(result.session.currentAttempt?.token, result.attempt.token)
    }

    func testNoticeWithStaleGenerationIsIgnored() {
        let result = delivered(now: 100, hostID: 7)
        let outcome = result.session.handleRetryExhausted(
            sessionID: result.attempt.sessionID, generation: result.attempt.generation - 1,
            hostInstanceID: result.hostID, now: 110)
        XCTAssertEqual(outcome, .ignored)
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
        XCTAssertEqual(result.session.currentGeneration, result.generation)
        XCTAssertEqual(result.session.currentAttempt?.token, result.attempt.token)
    }

    func testNoticeWithMismatchedHostInstanceIDIsIgnored() {
        let result = delivered(now: 100, hostID: 7)
        let outcome = result.session.handleRetryExhausted(
            sessionID: result.attempt.sessionID, generation: result.attempt.generation,
            hostInstanceID: 8, now: 110)
        XCTAssertEqual(outcome, .ignored)
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
        XCTAssertEqual(result.session.currentGeneration, result.generation)
        XCTAssertEqual(result.session.currentAttempt?.token, result.attempt.token)
    }

    func testNoticeIgnoredWhenStateDisallowsRecovery() throws {
        // startingHost: Host has not received the Token yet.
        let starting = GuiAuthSession()
        let startingAttempt = try starting.startNewSession(now: 100).get()
        XCTAssertEqual(starting.currentState, .startingHost)
        XCTAssertEqual(starting.handleRetryExhausted(
            sessionID: startingAttempt.sessionID, generation: startingAttempt.generation,
            hostInstanceID: 7, now: 110), .ignored)
        XCTAssertEqual(starting.currentState, .startingHost)

        // deliveringToken: Android has not received a delivered Token yet.
        let delivering = started(now: 100, hostID: 7)
        XCTAssertEqual(delivering.session.handleRetryExhausted(
            sessionID: delivering.attempt.sessionID, generation: delivering.attempt.generation,
            hostInstanceID: 7, now: 110), .ignored)
        XCTAssertEqual(delivering.session.currentState, .deliveringToken)

        // awaitingAndroidAck: DELIVERED has not been sent yet.
        let waitingAck = started(now: 100, hostID: 7)
        XCTAssertEqual(waitingAck.session.handleStdoutLine("TOKEN_LOADED gen=1", hostInstanceID: 7, now: 101), [])
        XCTAssertEqual(waitingAck.session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(waitingAck.session.handleRetryExhausted(
            sessionID: waitingAck.attempt.sessionID, generation: waitingAck.attempt.generation,
            hostInstanceID: 7, now: 110), .ignored)
        XCTAssertEqual(waitingAck.session.currentState, .awaitingAndroidAck)

        // authenticated: AUTH_OK already proves authentication succeeded.
        let authenticated = delivered(now: 100, hostID: 7)
        XCTAssertEqual(authenticated.session.handleStdoutLine("AUTH_OK gen=1 conn=1", hostInstanceID: 7, now: 105), [])
        XCTAssertEqual(authenticated.session.currentState, .authenticated)
        XCTAssertEqual(authenticated.session.handleRetryExhausted(
            sessionID: authenticated.attempt.sessionID, generation: authenticated.attempt.generation,
            hostInstanceID: 7, now: 110), .ignored)
        XCTAssertEqual(authenticated.session.currentState, .authenticated)

        // sessionOnline: already running.
        let online = delivered(now: 100, hostID: 7)
        _ = online.session.handleStdoutLine("AUTH_OK gen=1 conn=1", hostInstanceID: 7, now: 105)
        _ = online.session.handleStdoutLine("SESSION_ONLINE gen=1 conn=1", hostInstanceID: 7, now: 106)
        XCTAssertEqual(online.session.currentState, .sessionOnline)
        XCTAssertEqual(online.session.handleRetryExhausted(
            sessionID: online.attempt.sessionID, generation: online.attempt.generation,
            hostInstanceID: 7, now: 110), .ignored)
        XCTAssertEqual(online.session.currentState, .sessionOnline)

        // failed.
        let failed = delivered(now: 100, hostID: 7)
        _ = failed.session.failCurrent(reason: "测试失败", now: 105)
        XCTAssertNil(failed.session.currentAttempt)
        XCTAssertEqual(failed.session.handleRetryExhausted(
            sessionID: failed.attempt.sessionID, generation: failed.attempt.generation,
            hostInstanceID: 7, now: 110), .ignored)
        XCTAssertEqual(failed.session.currentState, .failed("测试失败"))

        // stopped.
        let stopped = delivered(now: 100, hostID: 7)
        _ = stopped.session.beginStop(now: 105)
        stopped.session.finishStop()
        XCTAssertEqual(stopped.session.currentState, .stopped)
        XCTAssertEqual(stopped.session.handleRetryExhausted(
            sessionID: stopped.attempt.sessionID, generation: stopped.attempt.generation,
            hostInstanceID: 7, now: 110), .ignored)
        XCTAssertEqual(stopped.session.currentState, .stopped)

        // preparing: no Token exists yet.
        let preparing = GuiAuthSession()
        let gen = preparing.beginTokenPreparation()
        XCTAssertEqual(preparing.handleRetryExhausted(
            sessionID: "0123456789abcdef", generation: gen, hostInstanceID: 7, now: 1), .ignored)
        XCTAssertEqual(preparing.currentState, .preparing)
    }

    // MARK: B. Idempotency and races

    func testDuplicateNoticeOnlyGeneratesOneToken() throws {
        let result = delivered(now: 100, hostID: 7)
        let oldAttempt = result.attempt
        let first = result.session.handleRetryExhausted(
            sessionID: oldAttempt.sessionID, generation: oldAttempt.generation,
            hostInstanceID: 7, now: 110)
        let recovery = try XCTUnwrap(first.recovery)
        let attemptAfterFirst = result.session.currentAttempt

        let second = result.session.handleRetryExhausted(
            sessionID: oldAttempt.sessionID, generation: oldAttempt.generation,
            hostInstanceID: 7, now: 110.25)
        XCTAssertEqual(second, .ignored, "duplicate notice with old attempt identity must be ignored")

        let withNewIdentity = result.session.handleRetryExhausted(
            sessionID: recovery.sessionID, generation: recovery.generation,
            hostInstanceID: 7, now: 110.5)
        XCTAssertEqual(withNewIdentity, .ignored, "notice cannot recover again while delivering a Token")
        XCTAssertEqual(result.session.currentGeneration, recovery.generation)
        XCTAssertEqual(result.session.currentAttempt, attemptAfterFirst)
        XCTAssertEqual(result.session.currentState, .deliveringToken)
    }

    func testOldNoticeAfterRecoveryIsIgnored() throws {
        let result = delivered(now: 100, hostID: 7)
        let old = result.attempt
        let first = result.session.handleRetryExhausted(
            sessionID: old.sessionID, generation: old.generation, hostInstanceID: 7, now: 110)
        let recovery = try XCTUnwrap(first.recovery)
        let afterFirst = result.session.currentAttempt

        // Advance the new attempt through Host load and Android ACK.
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=2", hostInstanceID: 7, now: 111), [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: recovery.sessionID,
                                                       generation: recovery.generation,
                                                       hostInstanceID: 7, now: 112),
                       [.writeControlLine("DELIVERED")])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)

        let stale = result.session.handleRetryExhausted(
            sessionID: old.sessionID, generation: old.generation, hostInstanceID: 7, now: 113)
        XCTAssertEqual(stale, .ignored)
        XCTAssertEqual(result.session.currentGeneration, recovery.generation)
        XCTAssertEqual(result.session.currentAttempt, afterFirst)
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
    }

    func testAuthTimeoutFirstWinsAndStaleNoticeCannotRecoverAgain() {
        let result = delivered(now: 100, hostID: 7)
        let old = result.attempt
        let timeout = result.session.handleStdoutLine("AUTH_TIMEOUT gen=1 conn=1", hostInstanceID: 7, now: 105)
        XCTAssertEqual(timeout.count, 2)
        XCTAssertEqual(timeout[0], .writeControlLine("INVALIDATE"))
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        let genAfterTimeout = result.session.currentGeneration
        let attemptAfterTimeout = result.session.currentAttempt

        let notice = result.session.handleRetryExhausted(
            sessionID: old.sessionID, generation: old.generation, hostInstanceID: 7, now: 106)
        XCTAssertEqual(notice, .ignored, "old attempt notice must not trigger a second recovery")
        XCTAssertEqual(result.session.currentGeneration, genAfterTimeout)
        XCTAssertEqual(result.session.currentAttempt, attemptAfterTimeout)
        XCTAssertEqual(result.session.currentState, .deliveringToken)
    }

    func testRetryExhaustedFirstWinsAndStaleAuthTimeoutCannotRecoverAgain() throws {
        let result = delivered(now: 100, hostID: 7)
        let first = result.session.handleRetryExhausted(
            sessionID: result.attempt.sessionID, generation: result.attempt.generation,
            hostInstanceID: 7, now: 105)
        let recovery = try XCTUnwrap(first.recovery)
        let genAfterRecovery = result.session.currentGeneration
        let attemptAfterRecovery = result.session.currentAttempt
        XCTAssertEqual(recovery.generation, genAfterRecovery)
        XCTAssertEqual(result.session.currentAttempt?.sessionID, recovery.sessionID)

        // Stale AUTH_TIMEOUT/AUTH_FAILED while the new Token is still being delivered.
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_TIMEOUT gen=1 conn=1", hostInstanceID: 7, now: 106), [])
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_FAILED attempts=1/3 gen=1 conn=1", hostInstanceID: 7, now: 106.5), [])
        XCTAssertEqual(result.session.currentGeneration, genAfterRecovery)
        XCTAssertEqual(result.session.currentAttempt, attemptAfterRecovery)
        XCTAssertEqual(result.session.currentState, .deliveringToken)

        // Still ignored while waiting for the new Android ACK.
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=2", hostInstanceID: 7, now: 107), [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_TIMEOUT gen=1 conn=1", hostInstanceID: 7, now: 108), [])
        XCTAssertEqual(result.session.currentGeneration, genAfterRecovery)
        XCTAssertEqual(result.session.currentAttempt, attemptAfterRecovery)
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
    }

    func testConcurrentNoticeAndAuthTimeoutTriggerAtMostOneRecovery() {
        for iteration in 0..<60 {
            let result = delivered(now: 100, hostID: 7)
            let old = result.attempt
            let probe = NSLock()
            var recoveries = 0
            var accepted = 0

            DispatchQueue.concurrentPerform(iterations: 2) { index in
                if index == 0 {
                    let outcome = result.session.handleRetryExhausted(
                        sessionID: old.sessionID, generation: old.generation,
                        hostInstanceID: 7, now: 110)
                    probe.lock()
                    if outcome.recovery != nil { recoveries += 1; accepted += 1 }
                    if outcome.failureReason != nil { accepted += 1 }
                    probe.unlock()
                } else {
                    let actions = result.session.handleStdoutLine("AUTH_TIMEOUT gen=1 conn=1", hostInstanceID: 7, now: 110)
                    probe.lock()
                    if !actions.isEmpty { recoveries += 1; accepted += 1 }
                    probe.unlock()
                }
            }

            XCTAssertEqual(recoveries, 1, "iteration \(iteration): exactly one path may trigger recovery")
            XCTAssertEqual(accepted, 1, "iteration \(iteration): the loser must be ignored")
            XCTAssertEqual(result.session.currentState, .deliveringToken)
            XCTAssertEqual(result.session.currentAttempt?.generation, old.generation + 1)
        }
    }

    func testStopWinsAgainstNotice() {
        let result = delivered(now: 100, hostID: 7)
        _ = result.session.beginStop(now: 105)
        XCTAssertEqual(result.session.currentState, .stopping)
        let outcome = result.session.handleRetryExhausted(
            sessionID: result.attempt.sessionID, generation: result.attempt.generation,
            hostInstanceID: 7, now: 106)
        XCTAssertEqual(outcome, .ignored)
        XCTAssertEqual(result.session.currentState, .stopping)
        XCTAssertNil(result.session.currentAttempt)
        result.session.finishStop()
        XCTAssertEqual(result.session.handleRetryExhausted(
            sessionID: result.attempt.sessionID, generation: result.attempt.generation,
            hostInstanceID: 7, now: 107), .ignored)
        XCTAssertEqual(result.session.currentState, .stopped)
    }

    func testFailedSessionCannotRecoverFromNotice() {
        let result = delivered(now: 100, hostID: 7)
        let actions = result.session.failCurrent(reason: "测试失败", now: 105)
        XCTAssertEqual(actions, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("测试失败"))
        let outcome = result.session.handleRetryExhausted(
            sessionID: result.attempt.sessionID, generation: result.attempt.generation,
            hostInstanceID: 7, now: 106)
        XCTAssertEqual(outcome, .ignored)
        XCTAssertEqual(result.session.currentState, .failed("测试失败"))
        XCTAssertNil(result.session.currentAttempt)
    }

    // MARK: C. Lifecycle

    func testRecoveryRequiresNewDeliveryAndAndroidAckBeforeDeliveredAndRunning() throws {
        let result = delivered(now: 100, hostID: 7)
        let old = result.attempt
        let outcome = result.session.handleRetryExhausted(
            sessionID: old.sessionID, generation: old.generation, hostInstanceID: 7, now: 110)
        let recovery = try XCTUnwrap(outcome.recovery)

        // State is deliveringToken; no DELIVERED, not authenticated/running.
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        XCTAssertFalse(result.session.currentState.isRunning)

        // Old attempt ACK cannot produce DELIVERED.
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: old.sessionID,
                                                       generation: old.generation,
                                                       hostInstanceID: 7, now: 110.5), [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)

        // Old attempt stdout context cannot advance the new attempt either.
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=1", generation: old.generation,
                                                       sessionID: old.sessionID, now: 110.6), [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)

        // New attempt must receive Host TOKEN_LOADED then its own Android ACK.
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=2", hostInstanceID: 7, now: 111), [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: old.sessionID,
                                                       generation: old.generation,
                                                       hostInstanceID: 7, now: 111.5), [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: recovery.sessionID,
                                                       generation: recovery.generation,
                                                       hostInstanceID: 7, now: 112),
                       [.writeControlLine("DELIVERED")])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)

        // AUTH_OK only reaches authenticated, never running.
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=2 conn=2", hostInstanceID: 7, now: 113), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        XCTAssertFalse(result.session.currentState.isRunning)
        // SESSION_ONLINE is required for running.
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=2 conn=2", hostInstanceID: 7, now: 114), [])
        XCTAssertEqual(result.session.currentState, .sessionOnline)
        XCTAssertTrue(result.session.currentState.isRunning)
    }

    func testRecoveryBudgetIsSharedWithAuthTimeoutAndNotResetByGeneration() throws {
        let result = delivered(now: 100, hostID: 7)
        let first = result.session.handleRetryExhausted(
            sessionID: result.attempt.sessionID, generation: result.attempt.generation,
            hostInstanceID: 7, now: 110)
        let recovery = try XCTUnwrap(first.recovery)
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=2", hostInstanceID: 7, now: 111), [])
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: recovery.sessionID,
                                                       generation: recovery.generation,
                                                       hostInstanceID: 7, now: 112),
                       [.writeControlLine("DELIVERED")])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)

        // Budget was consumed by recovery; AUTH_TIMEOUT fails instead of redelivering again.
        let timeout = result.session.handleStdoutLine("AUTH_TIMEOUT gen=2 conn=2", hostInstanceID: 7, now: 113)
        XCTAssertEqual(timeout, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("认证超时，且重发次数已用尽"))
        XCTAssertNil(result.session.currentAttempt)
    }

    func testSecondRetryExhaustedAfterRecoveryFailsWithBoundedCleanup() throws {
        let result = delivered(now: 100, hostID: 7)
        let first = result.session.handleRetryExhausted(
            sessionID: result.attempt.sessionID, generation: result.attempt.generation,
            hostInstanceID: 7, now: 110)
        let recovery = try XCTUnwrap(first.recovery)
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=2", hostInstanceID: 7, now: 111), [])
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: recovery.sessionID,
                                                       generation: recovery.generation,
                                                       hostInstanceID: 7, now: 112),
                       [.writeControlLine("DELIVERED")])
        let genBeforeSecond = result.session.currentGeneration

        let second = result.session.handleRetryExhausted(
            sessionID: recovery.sessionID, generation: recovery.generation,
            hostInstanceID: 7, now: 113)
        XCTAssertNil(second.recovery, "budget exhausted must not create another Token")
        XCTAssertEqual(second.failureReason, "手机端认证重试已耗尽，且重发次数已用尽")
        XCTAssertEqual(second.actions, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("手机端认证重试已耗尽，且重发次数已用尽"))
        XCTAssertNil(result.session.currentAttempt)
        XCTAssertGreaterThan(result.session.currentGeneration, genBeforeSecond)
    }

    func testNoticeAcceptedWhileHostIsAuthenticating() throws {
        let result = delivered(now: 100, hostID: 7)
        XCTAssertEqual(result.session.handleStdoutLine("AUTHENTICATING gen=1 conn=1", hostInstanceID: 7, now: 105), [])
        XCTAssertEqual(result.session.currentState, .authenticating)
        let outcome = result.session.handleRetryExhausted(
            sessionID: result.attempt.sessionID, generation: result.attempt.generation,
            hostInstanceID: 7, now: 110)
        let recovery = try XCTUnwrap(outcome.recovery)
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        XCTAssertEqual(result.session.currentAttempt?.generation, recovery.generation)
        XCTAssertEqual(result.session.currentAttempt?.hostInstanceID, 7)
    }

    func testRecoveryRestartsDeliveryTimeoutAndTokenTTL() throws {
        let result = delivered(now: 100, hostID: 7)
        let outcome = result.session.handleRetryExhausted(
            sessionID: result.attempt.sessionID, generation: result.attempt.generation,
            hostInstanceID: 7, now: 120)
        let recovery = try XCTUnwrap(outcome.recovery)
        XCTAssertEqual(result.session.currentAttempt?.generation, recovery.generation)

        // Delivery deadline is 10 s from recovery, independent of the old attempt's deadlines.
        XCTAssertEqual(result.session.tick(now: 129.999), [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        XCTAssertEqual(result.session.tick(now: 130.0),
                       [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("会话凭据交付超时"))
        XCTAssertNil(result.session.currentAttempt)

        // TTL also restarts at recovery time (30 s), not from the old attempt's creation.
        let second = delivered(now: 100, hostID: 7)
        let secondOutcome = second.session.handleRetryExhausted(
            sessionID: second.attempt.sessionID, generation: second.attempt.generation,
            hostInstanceID: 7, now: 120)
        let secondRecovery = try XCTUnwrap(secondOutcome.recovery)
        XCTAssertEqual(second.session.handleStdoutLine("TOKEN_LOADED gen=2", hostInstanceID: 7, now: 121), [])
        XCTAssertEqual(second.session.handleAndroidAck(sessionID: secondRecovery.sessionID,
                                                       generation: secondRecovery.generation,
                                                       hostInstanceID: 7, now: 122),
                       [.writeControlLine("DELIVERED")])
        XCTAssertEqual(second.session.tick(now: 149.999), [])
        XCTAssertEqual(second.session.currentState, .tokenDelivered)
        XCTAssertEqual(second.session.tick(now: 150.0),
                       [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(second.session.currentState, .failed("会话凭据已过期"))
    }

    func testNewStartResetsRecoveryBudgetAfterRetryExhausted() throws {
        let result = delivered(now: 100, hostID: 7)
        let first = result.session.handleRetryExhausted(
            sessionID: result.attempt.sessionID, generation: result.attempt.generation,
            hostInstanceID: 7, now: 110)
        let recovery = try XCTUnwrap(first.recovery)
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=2", hostInstanceID: 7, now: 111), [])
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: recovery.sessionID,
                                                       generation: recovery.generation,
                                                       hostInstanceID: 7, now: 112),
                       [.writeControlLine("DELIVERED")])
        let second = result.session.handleRetryExhausted(
            sessionID: recovery.sessionID, generation: recovery.generation,
            hostInstanceID: 7, now: 113)
        XCTAssertNotNil(second.failureReason)

        // A brand-new start() gets a fresh per-start budget.
        let fresh = try result.session.startNewSession(now: 200).get()
        XCTAssertEqual(result.session.hostStarted(generation: fresh.generation,
                                                  hostInstanceID: 9, now: 200),
                       [.writeTokenLine(fresh.token.hex)])
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=1", hostInstanceID: 9, now: 201), [])
        let freshAttempt = try XCTUnwrap(result.session.currentAttempt)
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: freshAttempt.sessionID,
                                                       generation: freshAttempt.generation,
                                                       hostInstanceID: 9, now: 202),
                       [.writeControlLine("DELIVERED")])
        let recoveredAgain = result.session.handleRetryExhausted(
            sessionID: freshAttempt.sessionID, generation: freshAttempt.generation,
            hostInstanceID: 9, now: 203)
        XCTAssertNotNil(recoveredAgain.recovery)
        XCTAssertEqual(result.session.currentState, .deliveringToken)
    }
}
