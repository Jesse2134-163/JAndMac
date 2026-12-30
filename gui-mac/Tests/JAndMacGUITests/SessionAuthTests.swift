import XCTest
@testable import JAndMacGUI

final class SessionAuthTests: XCTestCase {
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
        let startedResult = started(now: now, hostID: hostID)
        let loaded = startedResult.session.handleStdoutLine("12:00:00.000 TOKEN_LOADED gen=1",
                                                            hostInstanceID: hostID, now: now + 1)
        XCTAssertEqual(loaded, [])
        XCTAssertEqual(startedResult.session.currentState, .awaitingAndroidAck)
        let actions = startedResult.session.handleAndroidAck(sessionID: startedResult.attempt.sessionID,
                                                             generation: startedResult.attempt.generation,
                                                             hostInstanceID: hostID, now: now + 1.1)
        XCTAssertEqual(actions, [.writeControlLine("DELIVERED")])
        XCTAssertEqual(startedResult.session.currentState, .tokenDelivered)
        return startedResult
    }

    // 1 + 2 + frozen constants
    func testTokenGenerationIs32RandomBytesAndNeverReused() throws {
        XCTAssertEqual(GuiAuthTimeouts.frozen.tokenDeliveryTimeout, 10)
        XCTAssertEqual(GuiAuthTimeouts.frozen.tokenTTL, 30)
        XCTAssertEqual(GuiAuthTimeouts.frozen.authTimeout, 5)
        XCTAssertEqual(GuiAuthTimeouts.frozen.maxFailures, 3)

        let session = GuiAuthSession()
        var tokens = Set<String>()
        var sids = Set<String>()
        for i in 0..<64 {
            let attempt = try session.startNewSession(now: Double(i)).get()
            XCTAssertEqual(attempt.token.bytes.count, 32)
            XCTAssertEqual(attempt.token.hex.count, 64)
            XCTAssertTrue(attempt.token.hex.allSatisfy { $0.isHexDigit && !$0.isUppercase })
            XCTAssertEqual(attempt.sessionID.count, 16)
            XCTAssertTrue(tokens.insert(attempt.token.hex).inserted, "Token must never repeat")
            XCTAssertTrue(sids.insert(attempt.sessionID).inserted, "sessionID must never repeat")
        }
    }

    // 3
    func testHostStartedWritesTokenLineOnStdinAndArmsDeliveryTimeout() throws {
        let session = GuiAuthSession()
        let attempt = try session.startNewSession(now: 500).get()
        XCTAssertEqual(session.currentState, .startingHost)
        let actions = session.hostStarted(generation: attempt.generation, hostInstanceID: 3, now: 501)
        XCTAssertEqual(actions, [.writeTokenLine(attempt.token.hex)])
        XCTAssertEqual(session.currentState, .deliveringToken)
    }

    // 4 (M5-007D-02A): TOKEN_LOADED only means Host loaded the Token; it never sends DELIVERED.
    func testValidHostLoadAckWaitsForAndroidAckBeforeDelivered() throws {
        let first = started(now: 10, hostID: 9)
        let acts = first.session.handleStdoutLine("12:34:56.789 TOKEN_LOADED gen=1",
                                                  hostInstanceID: first.hostID, now: 11)
        XCTAssertEqual(acts, [])
        XCTAssertEqual(first.session.currentState, .awaitingAndroidAck)
        let ack = first.session.handleAndroidAck(sessionID: first.attempt.sessionID,
                                                 generation: first.attempt.generation,
                                                 hostInstanceID: first.hostID, now: 11.5)
        XCTAssertEqual(ack, [.writeControlLine("DELIVERED")])
        XCTAssertEqual(first.session.currentState, .tokenDelivered)

        // Bare status line (injected statusLog / tests) is also accepted.
        let session = GuiAuthSession()
        let attempt = try session.startNewSession(now: 1).get()
        _ = session.hostStarted(generation: attempt.generation, hostInstanceID: 4, now: 1)
        XCTAssertEqual(session.handleStdoutLine("TOKEN_LOADED gen=1", hostInstanceID: 4, now: 2), [])
        XCTAssertEqual(session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(session.handleAndroidAck(sessionID: attempt.sessionID,
                                                generation: attempt.generation,
                                                hostInstanceID: 4, now: 3),
                       [.writeControlLine("DELIVERED")])
    }

    // 5 + 6
    func testStdinWriteWithoutAckTimesOutAfter10SecondsAndIsNotDelivered() {
        let result = started(now: 100)
        XCTAssertEqual(result.session.tick(now: 109.999), [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        let actions = result.session.tick(now: 110.0)
        XCTAssertEqual(actions, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("会话凭据交付超时"))
        XCTAssertNil(result.session.currentAttempt)
    }

    // 7
    func testAckWithMismatchedSessionIDIsIgnored() {
        let result = started()
        let wrongSID = result.attempt.sessionID == "0000000000000000" ? "1111111111111111" : "0000000000000000"
        let actions = result.session.handleStdoutLine("TOKEN_LOADED gen=1", generation: result.generation,
                                                      sessionID: wrongSID, now: 101)
        XCTAssertEqual(actions, [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)
    }

    // 8
    func testAckWithMismatchedGenerationIsIgnored() {
        let result = started()
        let actions = result.session.handleStdoutLine("TOKEN_LOADED gen=1", generation: result.generation + 5,
                                                      sessionID: result.attempt.sessionID, now: 101)
        XCTAssertEqual(actions, [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)
    }

    // 9
    func testDuplicateAckIsIdempotent() {
        let result = delivered(now: 100)
        let again = result.session.handleStdoutLine("12:00:00.000 TOKEN_LOADED gen=1",
                                                    hostInstanceID: result.hostID, now: 102)
        XCTAssertEqual(again, [])
        let current = result.session.currentAttempt!
        let againExplicit = result.session.handleStdoutLine("TOKEN_LOADED gen=1",
                                                            generation: current.generation,
                                                            sessionID: current.sessionID, now: 103)
        XCTAssertEqual(againExplicit, [])
        let duplicateAndroidAck = result.session.handleAndroidAck(sessionID: current.sessionID,
                                                                  generation: current.generation,
                                                                  hostInstanceID: result.hostID,
                                                                  now: 103.5)
        XCTAssertEqual(duplicateAndroidAck, [])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
    }

    // 10
    func testOldGenerationAckIsIgnoredAfterRedelivery() {
        let result = delivered(now: 100)
        let fail = result.session.handleStdoutLine("AUTH_FAILED attempts=1/3 gen=1 conn=1",
                                                   hostInstanceID: result.hostID, now: 102)
        XCTAssertEqual(fail.first, .writeControlLine("INVALIDATE"))
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        let newAttempt = result.session.currentAttempt!
        XCTAssertNotEqual(newAttempt.generation, result.generation)

        let stale = result.session.handleStdoutLine("TOKEN_LOADED gen=1", generation: result.generation,
                                                    sessionID: result.attempt.sessionID, now: 103)
        XCTAssertEqual(stale, [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        XCTAssertEqual(result.session.currentGeneration, newAttempt.generation)
    }

    // 11
    func testOldGenerationStdoutCannotChangeNewAttempt() throws {
        let result = delivered(now: 100)
        let fail = result.session.handleStdoutLine("AUTH_FAILED attempts=1/3 gen=1 conn=1",
                                                   hostInstanceID: result.hostID, now: 102)
        XCTAssertEqual(fail.first, .writeControlLine("INVALIDATE"))
        let newGen = result.session.currentGeneration
        XCTAssertNotEqual(newGen, result.generation)

        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=1 conn=1", generation: result.generation,
                                                       sessionID: result.attempt.sessionID, now: 103), [])
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=1 conn=1", generation: result.generation,
                                                       sessionID: result.attempt.sessionID, now: 104), [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        XCTAssertEqual(result.session.currentGeneration, newGen)

        // Old Host instance (new start with a fresh HostProcess ID) cannot touch the new attempt.
        let session2 = GuiAuthSession()
        let a1 = try session2.startNewSession(now: 0).get()
        _ = session2.hostStarted(generation: a1.generation, hostInstanceID: 1, now: 0)
        let a2 = try session2.startNewSession(now: 1).get()
        _ = session2.hostStarted(generation: a2.generation, hostInstanceID: 2, now: 1)
        XCTAssertEqual(session2.handleStdoutLine("AUTH_OK gen=1 conn=1", hostInstanceID: 1, now: 2), [])
        XCTAssertEqual(session2.currentState, .deliveringToken)
    }

    // 12
    func testOldHostTerminationCannotFailNewAttempt() throws {
        let session = GuiAuthSession()
        let old = try session.startNewSession(now: 0).get()
        _ = session.hostStarted(generation: old.generation, hostInstanceID: 11, now: 0)
        let new = try session.startNewSession(now: 1).get()
        _ = session.hostStarted(generation: new.generation, hostInstanceID: 12, now: 1)
        XCTAssertEqual(session.hostExited(hostInstanceID: 11, status: 9, now: 2), [])
        XCTAssertEqual(session.hostStdoutClosed(hostInstanceID: 11, now: 2), [])
        XCTAssertEqual(session.currentState, .deliveringToken)
        XCTAssertEqual(session.currentAttempt?.generation, new.generation)
    }

    // 13
    func testTokenReplacementInvalidatesOldTokenAndBumpsGeneration() {
        let result = delivered(now: 100)
        let actions = result.session.handleStdoutLine("AUTH_FAILED attempts=2/3 gen=1 conn=1",
                                                      hostInstanceID: result.hostID, now: 101)
        XCTAssertEqual(actions.count, 2)
        XCTAssertEqual(actions[0], .writeControlLine("INVALIDATE"))
        guard case .writeTokenLine(let newHex) = actions[1] else {
            return XCTFail("expected new token line")
        }
        let newAttempt = result.session.currentAttempt!
        XCTAssertNotEqual(newAttempt.generation, result.generation)
        XCTAssertNotEqual(newAttempt.sessionID, result.attempt.sessionID)
        XCTAssertNotEqual(newHex, result.attempt.token.hex)
        XCTAssertEqual(newHex, newAttempt.token.hex)
        XCTAssertEqual(result.session.currentState, .deliveringToken)
    }

    // 14
    func testOldInvalidateNotificationDoesNotAffectNewToken() {
        let result = delivered(now: 100)
        _ = result.session.handleStdoutLine("AUTH_TIMEOUT gen=1 conn=1", hostInstanceID: result.hostID, now: 101)
        let newAttempt = result.session.currentAttempt!

        let stale = result.session.handleStdoutLine("TOKEN_INVALIDATED gen=1", generation: result.generation,
                                                    sessionID: result.attempt.sessionID, now: 102)
        XCTAssertEqual(stale, [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        XCTAssertEqual(result.session.currentAttempt, newAttempt)
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=2", hostInstanceID: result.hostID, now: 103), [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: newAttempt.sessionID,
                                                       generation: newAttempt.generation,
                                                       hostInstanceID: result.hostID, now: 104),
                       [.writeControlLine("DELIVERED")])
    }

    // 15
    func testHostEarlyExitBeforeAckFailsDelivery() {
        let result = started(now: 10)
        let actions = result.session.hostExited(hostInstanceID: result.hostID, status: 2, now: 11)
        XCTAssertEqual(actions, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("Host 进程已退出（2）"))
        XCTAssertNil(result.session.currentAttempt)
        XCTAssertEqual(result.session.tick(now: 100), [])
    }

    // 16 (state side; pipe EOF is covered in HostProcessTests)
    func testHostStdoutEOFBeforeSessionFails() {
        let result = started(now: 10)
        let actions = result.session.hostStdoutClosed(hostInstanceID: result.hostID, now: 11)
        XCTAssertEqual(actions, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("Host 输出已关闭"))
    }

    // 18
    func testAuthOKDoesNotEnterRunningAndStopsTTL() {
        let result = delivered(now: 100)
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=1 conn=1", hostInstanceID: result.hostID, now: 105), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        XCTAssertFalse(result.session.currentState.isRunning)
        XCTAssertNotEqual(result.session.currentState, .sessionOnline)
        // Authenticated stops Token TTL; a very late tick does not fail.
        XCTAssertEqual(result.session.tick(now: 10_000), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
    }

    // 18b: AUTH_OK before Token delivery is rejected (no premature state advance)
    func testAuthOKBeforeTokenDeliveredIsIgnored() {
        let result = started(now: 100)
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=1 conn=1", hostInstanceID: result.hostID, now: 101), [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        XCTAssertEqual(result.session.handleStdoutLine("AUTHENTICATING gen=1 conn=1", hostInstanceID: result.hostID, now: 101), [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)
    }

    // 19
    func testOnlySessionOnlineEntersRunningAfterAuthOK() {
        let result = delivered(now: 100)
        // SESSION_ONLINE before AUTH_OK is ignored.
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=1 conn=1", hostInstanceID: result.hostID, now: 101), [])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)

        XCTAssertEqual(result.session.handleStdoutLine("AUTHENTICATING gen=1 conn=1", hostInstanceID: result.hostID, now: 102), [])
        XCTAssertEqual(result.session.currentState, .authenticating)
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=1 conn=1", hostInstanceID: result.hostID, now: 103), [])
        XCTAssertEqual(result.session.currentState, .authenticated)
        XCTAssertFalse(result.session.currentState.isRunning)
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=1 conn=1", hostInstanceID: result.hostID, now: 104), [])
        XCTAssertEqual(result.session.currentState, .sessionOnline)
        XCTAssertTrue(result.session.currentState.isRunning)
    }

    // 20
    func testLateCallbacksAfterStopCannotRestoreRunning() {
        let result = delivered(now: 100)
        _ = result.session.handleStdoutLine("AUTH_OK gen=1 conn=1", hostInstanceID: result.hostID, now: 101)
        let stopActions = result.session.beginStop(now: 102)
        XCTAssertEqual(stopActions, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .stopping)
        result.session.finishStop()
        XCTAssertEqual(result.session.currentState, .stopped)

        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=1 conn=1", generation: result.generation,
                                                       sessionID: result.attempt.sessionID, now: 103), [])
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=1 conn=1", generation: result.generation,
                                                       sessionID: result.attempt.sessionID, now: 104), [])
        XCTAssertEqual(result.session.handleStdoutLine("SESSION_ONLINE gen=1 conn=1", hostInstanceID: result.hostID, now: 105), [])
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_FAILED attempts=1/3 gen=1 conn=1", generation: result.generation,
                                                       sessionID: result.attempt.sessionID, now: 106), [])
        XCTAssertEqual(result.session.hostExited(hostInstanceID: result.hostID, status: 0, now: 107), [])
        XCTAssertEqual(result.session.hostStdoutClosed(hostInstanceID: result.hostID, now: 108), [])
        XCTAssertEqual(result.session.tick(now: 1000), [])
        XCTAssertEqual(result.session.currentState, .stopped)
    }

    // 21
    func testRedeliveryBudgetIsOnePerStartAndNotResetByGenerationUpdate() {
        let result = delivered(now: 100)
        // First failure consumes the per-start budget and creates a new generation.
        let first = result.session.handleStdoutLine("AUTH_FAILED attempts=1/3 gen=1 conn=1",
                                                    hostInstanceID: result.hostID, now: 101)
        XCTAssertEqual(first.count, 2)
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        let gen2 = result.session.currentGeneration
        // Deliver the new token (Host load ACK, then Android read ACK).
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=2", hostInstanceID: result.hostID, now: 102), [])
        let gen2Attempt = result.session.currentAttempt!
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: gen2Attempt.sessionID,
                                                       generation: gen2Attempt.generation,
                                                       hostInstanceID: result.hostID, now: 102.5),
                       [.writeControlLine("DELIVERED")])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
        // Second failure must not redeliver again even though generation changed.
        let second = result.session.handleStdoutLine("AUTH_FAILED attempts=2/3 gen=2 conn=2",
                                                     hostInstanceID: result.hostID, now: 103)
        XCTAssertEqual(second, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("认证失败，且重发次数已用尽"))
        XCTAssertNil(result.session.currentAttempt)
        XCTAssertNotEqual(result.session.currentGeneration, gen2)
    }

    // 22
    func testNewStartResetsBudgetAndStartsNewDeliveryAttempt() throws {
        let result = delivered(now: 100)
        _ = result.session.handleStdoutLine("AUTH_TIMEOUT gen=1 conn=1", hostInstanceID: result.hostID, now: 101)
        _ = result.session.handleStdoutLine("TOKEN_LOADED gen=2", hostInstanceID: result.hostID, now: 102)
        let secondAttempt = result.session.currentAttempt!
        _ = result.session.handleAndroidAck(sessionID: secondAttempt.sessionID,
                                            generation: secondAttempt.generation,
                                            hostInstanceID: result.hostID, now: 102.5)
        let exhausted = result.session.handleStdoutLine("AUTH_TIMEOUT gen=2 conn=2", hostInstanceID: result.hostID, now: 103)
        XCTAssertEqual(exhausted, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        guard case .failed = result.session.currentState else { return XCTFail("expected failed") }

        let newAttempt = try result.session.startNewSession(now: 200).get()
        XCTAssertEqual(result.session.currentState, .startingHost)
        XCTAssertGreaterThan(newAttempt.generation, 0)
        let startActions = result.session.hostStarted(generation: newAttempt.generation,
                                                      hostInstanceID: 21, now: 200)
        XCTAssertEqual(startActions, [.writeTokenLine(newAttempt.token.hex)])
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=1", hostInstanceID: 21, now: 201), [])
        let newStartAttempt = result.session.currentAttempt!
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: newStartAttempt.sessionID,
                                                       generation: newStartAttempt.generation,
                                                       hostInstanceID: 21, now: 201.5),
                       [.writeControlLine("DELIVERED")])
        // Redelivery is available again for the new start().
        let redelivery = result.session.handleStdoutLine("AUTH_FAILED attempts=1/3 gen=1 conn=1",
                                                         hostInstanceID: 21, now: 202)
        XCTAssertEqual(redelivery.count, 2)
        XCTAssertEqual(redelivery[0], .writeControlLine("INVALIDATE"))
        XCTAssertEqual(result.session.currentState, .deliveringToken)
        XCTAssertNotEqual(result.session.currentAttempt?.generation, newAttempt.generation)
    }

    // Extra: AUTH_IN_PROGRESS is log-only and never burns the redelivery budget.
    func testAuthInProgressChangesNothing() {
        let result = delivered(now: 100)
        let actions = result.session.handleStdoutLine("AUTH_IN_PROGRESS gen=1 conn=2",
                                                      hostInstanceID: result.hostID, now: 101)
        XCTAssertEqual(actions, [])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
        XCTAssertEqual(result.session.currentAttempt?.token, result.attempt.token)
        // Budget still available afterwards.
        let fail = result.session.handleStdoutLine("AUTH_FAILED attempts=1/3 gen=1 conn=1",
                                                   hostInstanceID: result.hostID, now: 102)
        XCTAssertEqual(fail.count, 2)
    }

    // Extra: Token TTL 30 s from creation; ACKs/duplicate lines do not extend it.
    func testTokenTTLIs30SecondsFromCreationAndNotExtendedByAck() {
        let result = delivered(now: 100)
        XCTAssertEqual(result.session.tick(now: 129.999), [])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
        let expired = result.session.tick(now: 130.0)
        XCTAssertEqual(expired, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("会话凭据已过期"))
    }

    // Extra: Host AUTH_TOKEN_EXPIRED fails the attempt and requests cleanup.
    func testHostTokenExpiredFailsSession() {
        let result = delivered(now: 100)
        let actions = result.session.handleStdoutLine("AUTH_TOKEN_EXPIRED gen=1",
                                                      hostInstanceID: result.hostID, now: 131)
        XCTAssertEqual(actions, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("会话凭据已过期"))
    }

    // Extra: bounded SESSION_ONLINE wait.
    func testSessionOnlineWaitTimesOut() {
        let result = delivered(now: 100)
        XCTAssertEqual(result.session.handleStdoutLine("AUTH_OK gen=1 conn=1", hostInstanceID: result.hostID, now: 101), [])
        XCTAssertTrue(result.session.armSessionOnlineTimeout(generation: result.session.currentGeneration,
                                                             now: 101, timeout: 30))
        XCTAssertEqual(result.session.tick(now: 130.999), [])
        let actions = result.session.tick(now: 131)
        XCTAssertEqual(result.session.currentState, .failed("等待会话上线超时"))
        XCTAssertEqual(actions, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
    }

    // Extra: stdout parser only matches real status lines with mandatory gen/conn identity.
    func testHostStatusParserMatchesOnlyExactStatusLines() {
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 TOKEN_LOADED gen=1"),
                       .tokenLoaded(generation: 1))
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 TOKEN_DELIVERED gen=1"),
                       .tokenDelivered(generation: 1))
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 TOKEN_INVALID"), .tokenInvalid)
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 TOKEN_INVALIDATED gen=2"),
                       .tokenInvalidated(generation: 2))
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 AUTH_TOKEN_EXPIRED gen=2"),
                       .authTokenExpired(generation: 2))
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 AUTHENTICATING gen=1 conn=2"),
                       .authenticating(generation: 1, connectionID: 2))
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 AUTH_OK gen=1 conn=2"),
                       .authOK(generation: 1, connectionID: 2))
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 AUTH_TIMEOUT gen=1 conn=2"),
                       .authTimeout(generation: 1, connectionID: 2))
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 AUTH_IN_PROGRESS gen=1 conn=3"),
                       .authInProgress(generation: 1, connectionID: 3))
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 AUTH_FAILED attempts=2/3 gen=1 conn=2"),
                       .authFailed(attempts: 2, generation: 1, connectionID: 2))
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 SESSION_ONLINE gen=1 conn=2"),
                       .sessionOnline(generation: 1, connectionID: 2))
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 SESSION_DISCONNECTED gen=1 conn=2"),
                       .sessionDisconnected(generation: 1, connectionID: 2))
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 SESSION_STOPPED gen=1 conn=2"),
                       .sessionStopped(generation: 1, connectionID: 2))
        XCTAssertEqual(HostStatusParser.parse("12:34:56.789 TCP_CONNECTED conn=2"),
                       .tcpConnected(connectionID: 2))

        // Legacy lines without gen/conn are invalid (no fallback to old parsing).
        XCTAssertNil(HostStatusParser.parse("12:34:56.789 TOKEN_LOADED"))
        XCTAssertNil(HostStatusParser.parse("TOKEN_LOADED"))
        XCTAssertNil(HostStatusParser.parse("AUTH_OK"))
        XCTAssertNil(HostStatusParser.parse("AUTH_OK gen=1"))
        XCTAssertNil(HostStatusParser.parse("AUTH_OK conn=1"))
        XCTAssertNil(HostStatusParser.parse("AUTHENTICATING gen=1 conn=1 extra"))
        XCTAssertNil(HostStatusParser.parse("AUTH_FAILED attempts=1/3"))
        XCTAssertNil(HostStatusParser.parse("AUTH_FAILED attempts=1/3 gen=1"))
        XCTAssertNil(HostStatusParser.parse("AUTH_FAILED attempts=4/3 gen=1 conn=1"))
        XCTAssertNil(HostStatusParser.parse("AUTH_FAILED attempts=1/3 conn=1 gen=1"))
        XCTAssertNil(HostStatusParser.parse("AUTH_TOKEN_EXPIRED"))
        // Malformed identity fields.
        XCTAssertNil(HostStatusParser.parse("AUTH_OK gen=0 conn=1"))
        XCTAssertNil(HostStatusParser.parse("AUTH_OK gen=-1 conn=1"))
        XCTAssertNil(HostStatusParser.parse("AUTH_OK gen=abc conn=1"))
        XCTAssertNil(HostStatusParser.parse("AUTH_OK gen=1 conn="))
        XCTAssertNil(HostStatusParser.parse("AUTH_OK gen=1 conn=1 "))
        XCTAssertNil(HostStatusParser.parse("AUTH_OK  gen=1 conn=1"))
        XCTAssertNil(HostStatusParser.parse("12:34:56.789 AUTH_OK extra"))
        XCTAssertNil(HostStatusParser.parse("12:34:56.789 ERROR: TOKEN_LOADED gen=1"))
        XCTAssertNil(HostStatusParser.parse("12:34:56.789 phone authenticated (connection 1)"))
        XCTAssertNil(HostStatusParser.parse("12:34:56.789 waiting for the phone"))
        XCTAssertNil(HostStatusParser.parse("plain text"))
    }

    // MARK: M5-007D-02A Android ACK gate

    // 1: TOKEN_LOADED never sends DELIVERED immediately.
    func testTokenLoadedDoesNotSendDeliveredAndEntersAwaitingAndroidAck() {
        let result = started(now: 100)
        let actions = result.session.handleStdoutLine("TOKEN_LOADED gen=1",
                                                      hostInstanceID: result.hostID, now: 101)
        XCTAssertEqual(actions, [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        XCTAssertTrue(result.session.isActive)
        XCTAssertNotEqual(result.session.currentState, .tokenDelivered)
    }

    // 2 + 3: matching ACK sends DELIVERED exactly once; duplicates are idempotent.
    func testMatchingAndroidAckSendsDeliveredAndDuplicateIsIdempotent() {
        let result = started(now: 100)
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=1",
                                                       hostInstanceID: result.hostID, now: 101), [])
        let first = result.session.handleAndroidAck(sessionID: result.attempt.sessionID,
                                                    generation: result.attempt.generation,
                                                    hostInstanceID: result.hostID, now: 102)
        XCTAssertEqual(first, [.writeControlLine("DELIVERED")])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
        let second = result.session.handleAndroidAck(sessionID: result.attempt.sessionID,
                                                     generation: result.attempt.generation,
                                                     hostInstanceID: result.hostID, now: 103)
        XCTAssertEqual(second, [])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
    }

    // 4: old generation ACK is ignored.
    func testOldGenerationAndroidAckIsIgnored() throws {
        let session = GuiAuthSession()
        let old = try session.startNewSession(now: 0).get()
        _ = session.hostStarted(generation: old.generation, hostInstanceID: 5, now: 0)
        XCTAssertEqual(session.handleStdoutLine("TOKEN_LOADED gen=1", hostInstanceID: 5, now: 1), [])
        let next = try session.startNewSession(now: 2).get()
        _ = session.hostStarted(generation: next.generation, hostInstanceID: 5, now: 2)
        XCTAssertEqual(session.handleStdoutLine("TOKEN_LOADED gen=1", hostInstanceID: 5, now: 3), [])
        let stale = session.handleAndroidAck(sessionID: old.sessionID, generation: old.generation,
                                             hostInstanceID: 5, now: 4)
        XCTAssertEqual(stale, [])
        XCTAssertEqual(session.currentState, .awaitingAndroidAck)
    }

    // 5: wrong sessionID ACK is ignored.
    func testAndroidAckWithWrongSessionIDIsIgnored() {
        let result = started(now: 100)
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=1",
                                                       hostInstanceID: result.hostID, now: 101), [])
        let wrongSID = result.attempt.sessionID == "0000000000000000" ? "1111111111111111" : "0000000000000000"
        let actions = result.session.handleAndroidAck(sessionID: wrongSID,
                                                      generation: result.attempt.generation,
                                                      hostInstanceID: result.hostID, now: 102)
        XCTAssertEqual(actions, [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
    }

    // 6: wrong hostInstanceID ACK is ignored.
    func testAndroidAckWithWrongHostInstanceIDIsIgnored() {
        let result = started(now: 100, hostID: 7)
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=1",
                                                       hostInstanceID: 7, now: 101), [])
        let wrongHost = result.session.handleAndroidAck(sessionID: result.attempt.sessionID,
                                                        generation: result.attempt.generation,
                                                        hostInstanceID: 8, now: 102)
        XCTAssertEqual(wrongHost, [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        let rightHost = result.session.handleAndroidAck(sessionID: result.attempt.sessionID,
                                                        generation: result.attempt.generation,
                                                        hostInstanceID: 7, now: 103)
        XCTAssertEqual(rightHost, [.writeControlLine("DELIVERED")])
    }

    // 7: ACK timeout (10 s) fails the attempt and requests Host invalidation/stop.
    func testAndroidAckTimesOutAfter10Seconds() {
        let result = started(now: 100)
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=1",
                                                       hostInstanceID: result.hostID, now: 101), [])
        XCTAssertTrue(result.session.armAndroidAckTimeout(generation: result.attempt.generation, now: 102))
        XCTAssertEqual(result.session.tick(now: 111.999), [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        let actions = result.session.tick(now: 112.0)
        XCTAssertEqual(actions, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(result.session.currentState, .failed("等待手机端确认会话凭据超时"))
        XCTAssertNil(result.session.currentAttempt)
    }

    // 8: late ACK after stop is ignored.
    func testLateAndroidAckAfterStopIsIgnored() {
        let result = started(now: 100)
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=1",
                                                       hostInstanceID: result.hostID, now: 101), [])
        let stop = result.session.beginStop(now: 102)
        XCTAssertEqual(stop, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        result.session.finishStop()
        let late = result.session.handleAndroidAck(sessionID: result.attempt.sessionID,
                                                   generation: result.attempt.generation,
                                                   hostInstanceID: result.hostID, now: 103)
        XCTAssertEqual(late, [])
        XCTAssertEqual(result.session.currentState, .stopped)
    }

    // 9: after Token redelivery, the old attempt's ACK cannot affect the new attempt.
    func testAndroidAckAfterTokenRedeliveryDoesNotAffectNewAttempt() {
        let result = delivered(now: 100)
        let redelivery = result.session.handleStdoutLine("AUTH_FAILED attempts=1/3 gen=1 conn=1",
                                                         hostInstanceID: result.hostID, now: 102)
        XCTAssertEqual(redelivery.first, .writeControlLine("INVALIDATE"))
        let newAttempt = result.session.currentAttempt!
        XCTAssertNotEqual(newAttempt.generation, result.generation)

        // Old ACK while the new Token is still being delivered to the Host.
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: result.attempt.sessionID,
                                                       generation: result.attempt.generation,
                                                       hostInstanceID: result.hostID, now: 103), [])
        XCTAssertEqual(result.session.currentState, .deliveringToken)

        // New Host load ACK; old ACK must still be ignored while awaiting the new Android ACK.
        XCTAssertEqual(result.session.handleStdoutLine("TOKEN_LOADED gen=2",
                                                       hostInstanceID: result.hostID, now: 104), [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: result.attempt.sessionID,
                                                       generation: result.attempt.generation,
                                                       hostInstanceID: result.hostID, now: 105), [])
        XCTAssertEqual(result.session.currentState, .awaitingAndroidAck)
        // Only the new attempt's ACK sends DELIVERED.
        XCTAssertEqual(result.session.handleAndroidAck(sessionID: newAttempt.sessionID,
                                                       generation: newAttempt.generation,
                                                       hostInstanceID: result.hostID, now: 106),
                       [.writeControlLine("DELIVERED")])
        XCTAssertEqual(result.session.currentState, .tokenDelivered)
    }

    // MARK: M5-007D-02A-R1 deferred Token activation / TTL start

    // Pre-Token preparation (cleanup, permissions, APK install, reverse) may take a long time;
    // it must not generate a Token, start the TTL, or fail on TTL expiry.
    func testPreTokenPreparationDoesNotStartTokenOrTTLUntilActivation() throws {
        let session = GuiAuthSession()
        let generation = session.beginTokenPreparation()
        XCTAssertEqual(session.currentState, .preparing)
        XCTAssertNil(session.currentAttempt, "no Token may exist before activation")
        XCTAssertTrue(session.isActive)
        // Simulate a slow APK install / cleanup far beyond 30 s before the Token exists.
        XCTAssertEqual(session.tick(now: 500), [])
        XCTAssertEqual(session.currentState, .preparing)
        XCTAssertEqual(session.tick(now: 10_000), [])
        XCTAssertEqual(session.currentState, .preparing)

        let activated = try session.activateToken(generation: generation, now: 10_000).get()
        XCTAssertEqual(activated.generation, generation)
        XCTAssertEqual(session.currentState, .startingHost)
        let actions = session.hostStarted(generation: generation, hostInstanceID: 1, now: 10_000)
        XCTAssertEqual(actions, [.writeTokenLine(activated.token.hex)])
        XCTAssertEqual(session.currentState, .deliveringToken)

        // TTL is 30 s from activation (10_000), not from preparation start (0).
        XCTAssertEqual(session.handleStdoutLine("TOKEN_LOADED gen=1", hostInstanceID: 1, now: 10_001), [])
        XCTAssertEqual(session.handleAndroidAck(sessionID: activated.sessionID, generation: generation,
                                                hostInstanceID: 1, now: 10_001),
                       [.writeControlLine("DELIVERED")])
        XCTAssertEqual(session.tick(now: 10_029.999), [])
        XCTAssertEqual(session.currentState, .tokenDelivered)
        let expired = session.tick(now: 10_030)
        XCTAssertEqual(expired, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(session.currentState, .failed("会话凭据已过期"))
        XCTAssertNil(session.currentAttempt)
    }

    // Before activation there is no attempt: ACKs, Host lines and Host-start actions are all
    // ignored, so an old ACK can never be accepted during preparation.
    func testPreparingStateIgnoresAcksAndHostEventsAndCanBeCancelled() throws {
        let session = GuiAuthSession()
        let generation = session.beginTokenPreparation()
        XCTAssertEqual(session.hostStarted(generation: generation, hostInstanceID: 9, now: 1), [])
        XCTAssertEqual(session.handleStdoutLine("TOKEN_LOADED gen=1", hostInstanceID: 9, now: 1), [])
        XCTAssertEqual(session.handleAndroidAck(sessionID: "0123456789abcdef", generation: generation,
                                                hostInstanceID: 9, now: 1), [])
        XCTAssertEqual(session.handleStdoutLine("AUTH_OK gen=1 conn=1", hostInstanceID: 9, now: 1), [])
        XCTAssertEqual(session.currentState, .preparing)
        XCTAssertNil(session.currentAttempt)

        // stop during preparation invalidates the preparation generation without Host actions.
        XCTAssertEqual(session.beginStop(now: 2), [])
        XCTAssertEqual(session.currentState, .stopping)
        session.finishStop()
        XCTAssertEqual(session.currentState, .stopped)
        XCTAssertFalse(session.isCurrent(generation))

        // A stale generation cannot activate a Token after stop/new preparation.
        XCTAssertEqual(session.activateToken(generation: generation, now: 3), .failure(.invalidState))
        let next = session.beginTokenPreparation()
        XCTAssertNotEqual(generation, next)
        XCTAssertEqual(session.activateToken(generation: generation, now: 4), .failure(.invalidState))
        XCTAssertEqual(session.currentState, .preparing)
        XCTAssertNoThrow(try session.activateToken(generation: next, now: 5).get())
    }

    // Host and GUI share the frozen 30 s Token TTL: both start at Token creation/load, and GUI's
    // TTL is anchored at activation (before Host load) so GUI never outlives Host's deadline.
    func testTokenTTLMatchesFrozen30SecondsAtActivation() throws {
        XCTAssertEqual(GuiAuthTimeouts.frozen.tokenTTL, 30)
        let session = GuiAuthSession()
        let generation = session.beginTokenPreparation()
        let attempt = try session.activateToken(generation: generation, now: 100).get()
        _ = session.hostStarted(generation: generation, hostInstanceID: 2, now: 101)
        // Host load ACK clears the 10 s delivery deadline; the Token TTL still applies while
        // awaiting the Android ACK.
        XCTAssertEqual(session.handleStdoutLine("TOKEN_LOADED gen=1", hostInstanceID: 2, now: 101.5), [])
        XCTAssertEqual(session.currentState, .awaitingAndroidAck)
        // Activation is the GUI TTL origin; Host load at 101 starts its own 30 s TTL and can
        // only grant a later (never earlier) deadline than GUI.
        XCTAssertEqual(attempt.generation, generation)
        XCTAssertEqual(session.tick(now: 129.999), [])
        XCTAssertEqual(session.currentState, .awaitingAndroidAck)
        let actions = session.tick(now: 130)
        XCTAssertEqual(actions, [.writeControlLine("INVALIDATE"), .closeStdin, .stopHost])
        XCTAssertEqual(session.currentState, .failed("会话凭据已过期"))
    }
}
