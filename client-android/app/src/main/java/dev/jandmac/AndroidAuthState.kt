package dev.jandmac

/**
 * Pure Android AUTH state (M5-007D-02B-02).
 *
 * No Android Context, no socket, no clock/threads and no Token material: [Connection] feeds it
 * explicit events and acts on the returned [AuthDecision]. The AUTH_IN_PROGRESS counter belongs to
 * the current Token session: it survives socket rebuilds/reconnects and is only reset when a new
 * session starts or authentication succeeds.
 */
enum class AuthState {
    WAITING,
    AUTHENTICATING,
    AUTH_IN_PROGRESS_RETRY,
    AUTHENTICATED,
    FAILED,
    STOPPED,
}

/** What the connection should do after an auth event. */
sealed class AuthDecision {
    object Ignored : AuthDecision()
    /** Keep the Token, close the current socket, wait 1 s and retry the handshake. */
    object RetryAfter1s : AuthDecision()
    /** Third AUTH_IN_PROGRESS: zeroize the Token, publish retry-exhausted, stop reconnecting. */
    object RetryExhausted : AuthDecision()
    /** Auth failure/protocol error: zeroize the Token, stop reconnecting. */
    object ClearTokenAndStop : AuthDecision()
    /** First valid Host application message confirmed authentication. */
    object Authenticated : AuthDecision()
    /** Authenticated connection ended: never reconnect with the consumed Token. */
    object TerminalDisconnect : AuthDecision()
    object Stopped : AuthDecision()
}

class AndroidAuthState {
    var state: AuthState = AuthState.WAITING
        private set

    /** Number of AUTH_IN_PROGRESS responses received for the current Token session. */
    var inProgressCount: Int = 0
        private set

    /** Starts one connection attempt. Only allowed before a terminal state or after a 1 s backoff. */
    fun beginAttempt(): Boolean {
        if (state == AuthState.WAITING || state == AuthState.AUTH_IN_PROGRESS_RETRY) {
            state = AuthState.AUTHENTICATING
            return true
        }
        return false
    }

    /**
     * Processes an AUTH_IN_PROGRESS response.
     * 1st and 2nd responses keep the Token and ask for a 1 s retry; the 3rd (and any further one
     * that could somehow reach this method) exhausts the retries. The counter is never reset by a
     * socket rebuild.
     */
    fun onAuthInProgress(): AuthDecision {
        if (state != AuthState.AUTHENTICATING) return AuthDecision.Ignored
        inProgressCount += 1
        return when {
            inProgressCount <= 2 -> {
                state = AuthState.AUTH_IN_PROGRESS_RETRY
                AuthDecision.RetryAfter1s
            }
            else -> {
                state = AuthState.FAILED
                AuthDecision.RetryExhausted
            }
        }
    }

    /**
     * Processes a parsed ERROR_TO_CLIENT during authentication. Only the frozen
     * AUTH_IN_PROGRESS code enters the retry path; every other code (AUTH_FAILED, AUTH_TIMEOUT,
     * AUTH_REQUIRED, MALFORMED_MESSAGE, unknown codes, ...) clears the Token and stops.
     */
    fun onAuthError(code: Int): AuthDecision {
        if (state != AuthState.AUTHENTICATING) return AuthDecision.Ignored
        if (code == Protocol.ErrorCode.AUTH_IN_PROGRESS) return onAuthInProgress()
        state = AuthState.FAILED
        return AuthDecision.ClearTokenAndStop
    }

    /**
     * An ERROR_TO_CLIENT that cannot be parsed is a protocol error, never an AUTH_IN_PROGRESS
     * retry: clear the Token and stop without any retry.
     */
    fun onMalformedError(): AuthDecision {
        if (state != AuthState.AUTHENTICATING) return AuthDecision.Ignored
        state = AuthState.FAILED
        return AuthDecision.ClearTokenAndStop
    }

    /**
     * A strict protocol parse failure before authentication. Unlike an ordinary EOF/IO error this
     * is a terminal protocol error: clear the Token and stop reconnecting (the
     * AUTH_IN_PROGRESS counter is left untouched). After authentication the Token is already
     * consumed, so the event is ignored here and handled by the connection's terminal path.
     */
    fun onProtocolError(): AuthDecision = when (state) {
        AuthState.AUTHENTICATING, AuthState.AUTH_IN_PROGRESS_RETRY -> {
            state = AuthState.FAILED
            AuthDecision.ClearTokenAndStop
        }
        else -> AuthDecision.Ignored
    }

    /** The first valid Host application message proves authentication succeeded. */
    fun onAuthenticated(): AuthDecision {
        if (state != AuthState.AUTHENTICATING) return AuthDecision.Ignored
        state = AuthState.AUTHENTICATED
        inProgressCount = 0
        return AuthDecision.Authenticated
    }

    /**
     * Socket EOF/IO error. Before authentication the Token is kept and the original 1 s reconnect
     * rhythm applies (the AUTH_IN_PROGRESS counter is not touched). After authentication the Token
     * was already consumed, so the connection is terminal and must not reconnect.
     */
    fun onDisconnected(): AuthDecision = when (state) {
        AuthState.AUTHENTICATING, AuthState.AUTH_IN_PROGRESS_RETRY -> {
            state = AuthState.WAITING
            AuthDecision.RetryAfter1s
        }
        AuthState.AUTHENTICATED -> {
            state = AuthState.STOPPED
            AuthDecision.TerminalDisconnect
        }
        else -> AuthDecision.Ignored
    }

    fun stop(): AuthDecision {
        if (state == AuthState.STOPPED) return AuthDecision.Ignored
        state = AuthState.STOPPED
        return AuthDecision.Stopped
    }

    /** Only a brand new session resets the AUTH_IN_PROGRESS counter. */
    fun resetForNewSession() {
        state = AuthState.WAITING
        inProgressCount = 0
    }
}
