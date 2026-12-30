package dev.jandmac

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class AndroidAuthStateTest {
    private fun readyState(): AndroidAuthState = AndroidAuthState().apply {
        assertTrue(beginAttempt())
    }

    @Test
    fun initialStateIsWaitingAndBeginAttemptEntersAuthenticating() {
        val s = AndroidAuthState()
        assertEquals(AuthState.WAITING, s.state)
        assertEquals(0, s.inProgressCount)
        assertTrue(s.beginAttempt())
        assertEquals(AuthState.AUTHENTICATING, s.state)
        assertFalse("a second concurrent attempt must be rejected", s.beginAttempt())
    }

    @Test
    fun authInProgressFirstAndSecondRetryThirdExhausts() {
        val s = readyState()

        assertSame(AuthDecision.RetryAfter1s, s.onAuthInProgress())
        assertEquals(1, s.inProgressCount)
        assertEquals(AuthState.AUTH_IN_PROGRESS_RETRY, s.state)
        // Socket rebuild: a new attempt is allowed, the counter is not reset.
        assertTrue(s.beginAttempt())
        assertEquals(AuthState.AUTHENTICATING, s.state)
        assertEquals(1, s.inProgressCount)

        assertSame(AuthDecision.RetryAfter1s, s.onAuthInProgress())
        assertEquals(2, s.inProgressCount)
        assertEquals(AuthState.AUTH_IN_PROGRESS_RETRY, s.state)

        assertTrue(s.beginAttempt())
        assertSame(AuthDecision.RetryExhausted, s.onAuthInProgress())
        assertEquals(3, s.inProgressCount)
        assertEquals(AuthState.FAILED, s.state)
        assertFalse("no attempt is allowed after exhaustion", s.beginAttempt())
    }

    @Test
    fun noRetryAfterThirdAuthInProgress() {
        val s = readyState()
        repeat(3) {
            if (s.state == AuthState.AUTH_IN_PROGRESS_RETRY) assertTrue(s.beginAttempt())
            s.onAuthInProgress()
        }
        assertEquals(3, s.inProgressCount)
        assertEquals(AuthState.FAILED, s.state)
        // Further AUTH_IN_PROGRESS can never restart retrying or increment past 3.
        assertSame(AuthDecision.Ignored, s.onAuthInProgress())
        assertEquals(3, s.inProgressCount)
        assertEquals(AuthState.FAILED, s.state)
        assertFalse(s.beginAttempt())
    }

    @Test
    fun authErrorDispatchesOnlyAuthInProgressToRetry() {
        val s = readyState()
        assertSame(AuthDecision.RetryAfter1s, s.onAuthError(Protocol.ErrorCode.AUTH_IN_PROGRESS))
        assertEquals(1, s.inProgressCount)
        assertEquals(AuthState.AUTH_IN_PROGRESS_RETRY, s.state)
    }

    @Test
    fun authFailedTimeoutRequiredAndMalformedClearAndStop() {
        val codes = listOf(
            Protocol.ErrorCode.AUTH_FAILED,
            Protocol.ErrorCode.AUTH_TIMEOUT,
            Protocol.ErrorCode.AUTH_REQUIRED,
            Protocol.ErrorCode.MALFORMED_MESSAGE,
            Protocol.ErrorCode.UNSUPPORTED_VERSION,
            Protocol.ErrorCode.UNEXPECTED_MESSAGE,
            Protocol.ErrorCode.MESSAGE_TOO_LARGE,
            Protocol.ErrorCode.INTERNAL_ERROR,
            0x0099, // unknown code
        )
        for (code in codes) {
            val s = readyState()
            assertSame("code $code", AuthDecision.ClearTokenAndStop, s.onAuthError(code))
            assertEquals(AuthState.FAILED, s.state)
            assertEquals("code $code must not touch the AUTH_IN_PROGRESS counter", 0, s.inProgressCount)
            assertFalse(s.beginAttempt())
        }
    }

    @Test
    fun malformedErrorIsProtocolErrorNotAuthRetry() {
        val s = readyState()
        assertSame(AuthDecision.ClearTokenAndStop, s.onMalformedError())
        assertEquals(AuthState.FAILED, s.state)
        assertEquals(0, s.inProgressCount)
        assertSame(AuthDecision.Ignored, s.onAuthError(Protocol.ErrorCode.AUTH_IN_PROGRESS))
        assertEquals(0, s.inProgressCount)
    }

    @Test
    fun protocolErrorBeforeAuthClearsTokenAndStopsWithoutTouchingRetryCounter() {
        val s = readyState()
        s.onAuthInProgress() // count 1, state AUTH_IN_PROGRESS_RETRY
        assertTrue(s.beginAttempt())
        assertSame(AuthDecision.ClearTokenAndStop, s.onProtocolError())
        assertEquals(AuthState.FAILED, s.state)
        assertEquals("protocol error must not reset or bump the AUTH_IN_PROGRESS counter", 1, s.inProgressCount)
        assertFalse(s.beginAttempt())
        // Terminal: no later event can restart retrying.
        assertSame(AuthDecision.Ignored, s.onAuthInProgress())
        assertSame(AuthDecision.Ignored, s.onAuthError(Protocol.ErrorCode.AUTH_IN_PROGRESS))
    }

    @Test
    fun protocolErrorAfterAuthenticationIsIgnored() {
        val s = readyState()
        s.onAuthenticated()
        assertEquals(AuthState.AUTHENTICATED, s.state)
        assertSame(AuthDecision.Ignored, s.onProtocolError())
        assertEquals(AuthState.AUTHENTICATED, s.state)
    }

    @Test
    fun authenticatedResetsCounterAndRejectsFurtherErrors() {
        val s = readyState()
        s.onAuthInProgress() // count 1
        s.beginAttempt()
        assertSame(AuthDecision.Authenticated, s.onAuthenticated())
        assertEquals(AuthState.AUTHENTICATED, s.state)
        assertEquals(0, s.inProgressCount)
        assertSame(AuthDecision.Ignored, s.onAuthInProgress())
        assertSame(AuthDecision.Ignored, s.onAuthError(Protocol.ErrorCode.AUTH_FAILED))
        assertEquals(0, s.inProgressCount)
        assertFalse(s.beginAttempt())
    }

    @Test
    fun disconnectBeforeAuthKeepsCounterAndRequestsRetry() {
        val s = readyState()
        s.onAuthInProgress() // count 1, state AUTH_IN_PROGRESS_RETRY
        assertTrue(s.beginAttempt())
        assertEquals(1, s.inProgressCount)

        assertSame(AuthDecision.RetryAfter1s, s.onDisconnected())
        assertEquals(AuthState.WAITING, s.state)
        assertEquals("generic disconnect must not reset the counter", 1, s.inProgressCount)
        assertTrue(s.beginAttempt())
        assertSame(AuthDecision.RetryAfter1s, s.onAuthInProgress())
        assertEquals(2, s.inProgressCount)
    }

    @Test
    fun disconnectAfterAuthenticationIsTerminal() {
        val s = readyState()
        s.onAuthenticated()
        assertSame(AuthDecision.TerminalDisconnect, s.onDisconnected())
        assertEquals(AuthState.STOPPED, s.state)
        assertFalse(s.beginAttempt())
    }

    @Test
    fun stopIsTerminalAndIgnoresLaterEvents() {
        val s = readyState()
        assertSame(AuthDecision.Stopped, s.stop())
        assertEquals(AuthState.STOPPED, s.state)
        assertSame(AuthDecision.Ignored, s.stop())
        assertSame(AuthDecision.Ignored, s.onAuthInProgress())
        assertSame(AuthDecision.Ignored, s.onDisconnected())
        assertFalse(s.beginAttempt())
    }

    @Test
    fun resetForNewSessionClearsCounterAndReturnsToWaiting() {
        val s = readyState()
        s.onAuthInProgress()
        s.beginAttempt()
        s.onAuthInProgress()
        assertEquals(2, s.inProgressCount)
        s.resetForNewSession()
        assertEquals(AuthState.WAITING, s.state)
        assertEquals(0, s.inProgressCount)
        assertTrue(s.beginAttempt())
    }
}
