package dev.jandmac

/**
 * Thread-safe access to the current session credential (M5-007D-02B-02).
 * [Connection] only sees this interface; the raw Token never lives in [Connection] fields.
 */
interface SessionCredentialSource {
    /** 16-char lowercase hex session id of the current credential, or null once consumed/absent. */
    val sessionID: String?

    /** True while the Token is still present in memory and not zeroized. */
    fun isAvailable(): Boolean

    /**
     * Acquires the exclusive authentication lease for [epoch] and returns a freshly encoded
     * 40-byte AUTH message, or null when no Token is available or another connection epoch is
     * currently authenticating with this Token. The caller must zero the returned array after
     * writing it and call [releaseAuth] when the attempt ends.
     */
    fun acquireAuthMessage(epoch: Long): ByteArray?

    fun releaseAuth(epoch: Long)

    /** Wipes the Token in memory (idempotent). */
    fun zeroize()
}

/**
 * Wraps the one-shot [SessionCredentials] loaded by [MainActivity].
 *
 * Reads and zeroization are guarded by one lock. The authentication lease guarantees two
 * connections can never authenticate with the same Token concurrently; a retry releases the lease
 * for the closed socket before acquiring it again for the new socket epoch.
 */
class SessionCredentialStore(credentials: SessionCredentials?) : SessionCredentialSource {
    private val lock = Any()
    private val credentials: SessionCredentials? = credentials
    private var cleared: Boolean = credentials == null
    private var authEpoch: Long? = null

    override val sessionID: String?
        get() = synchronized(lock) { if (cleared) null else credentials?.sessionID }

    override fun isAvailable(): Boolean = synchronized(lock) { !cleared && credentials != null }

    override fun acquireAuthMessage(epoch: Long): ByteArray? = synchronized(lock) {
        val c = credentials
        if (cleared || c == null) return null
        val owner = authEpoch
        if (owner != null && owner != epoch) return null
        authEpoch = epoch
        Protocol.auth(c.token)
    }

    override fun releaseAuth(epoch: Long) {
        synchronized(lock) {
            if (authEpoch == epoch) authEpoch = null
        }
    }

    override fun zeroize() {
        synchronized(lock) {
            credentials?.zeroize()
            cleared = true
            authEpoch = null
        }
    }
}
