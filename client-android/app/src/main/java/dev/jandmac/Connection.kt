package dev.jandmac

import android.os.SystemClock
import android.util.Log
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.io.IOException
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/** What the phone tells the Mac in HELLO. Read fresh on every connect. */
class ScreenInfo(val width: Int, val height: Int, val dpi: Int, val maxFps: Int, val codecMask: Int)

/**
 * Socket to the Mac at 127.0.0.1:port (adb reverse carries it over USB).
 *
 * Authentication flow on every socket (M5-007D-02B-02):
 *   connect -> AUTH -> HELLO (serialized, no interleaving) -> PING enabled -> read Host messages.
 * The first valid Host application message confirms authentication (there is no TCP AUTH_OK);
 * the Token is zeroized immediately at that point. AUTH_IN_PROGRESS allows two 1 s retries with
 * the same Token; the third exhausts it. Every other auth error clears the Token and stops.
 * The reader thread parses messages; one writer thread sends everything outgoing.
 */
class Connection(
    private val port: Int,
    private val decoder: VideoDecoder?,
    private val screenInfo: () -> ScreenInfo,
    private val onStreamConfig: (StreamConfig) -> Unit,
    private val onCursor: (CursorState) -> Unit,
    private val credentials: SessionCredentialSource,
    private val onRetryExhausted: (epoch: Long, sessionID: String) -> Unit = { _, _ -> },
    private val nowMicros: () -> Long = { SystemClock.elapsedRealtimeNanos() / 1000 },
    private val nowMillis: () -> Long = { SystemClock.elapsedRealtime() },
    private val sleepMillis: (Long) -> Unit = { ms ->
        try {
            Thread.sleep(ms)
        } catch (_: InterruptedException) {
            // stop() interrupts the reader so a 1 s backoff wakeup happens immediately
        }
    },
) {
    private enum class Outcome { RETRY_AFTER_1S, TERMINAL }

    @Volatile private var running = true
    @Volatile private var socket: Socket? = null
    @Volatile private var out: OutputStream? = null
    /** Epoch of the current socket attempt; 0 when none/stopped. Global so two Connections never share one. */
    @Volatile private var currentEpoch = 0L
    /** Epoch whose AUTH+HELLO has been fully written; PING may only be sent while equal. */
    @Volatile private var pingEpoch = 0L
    /** Epoch confirmed authenticated; normal send() is only allowed while equal. */
    @Volatile private var authenticatedEpoch = 0L
    /** True once CONFIG arrived on the current connection; drives the tightened read timeout. */
    @Volatile private var streamStarted = false
    private val started = AtomicBoolean(false)
    private val writeLock = Any()
    private val authState = AndroidAuthState()
    private val writer = Executors.newSingleThreadScheduledExecutor()
    private val reader = Thread(::readLoop, "reader")

    fun start() {
        if (!started.compareAndSet(false, true)) return
        if (!running) return
        if (!credentials.isAvailable()) {
            Log.w(Protocol.TAG, "no valid session credentials; not connecting")
            running = false
            writer.shutdownNow()
            return
        }
        reader.start()
        writer.scheduleWithFixedDelay({
            val epoch = pingEpoch
            if (running && epoch != 0L) {
                writeLocked(epoch, Protocol.ping(nowMicros()), requirePing = true)
            }
        }, 1, 1, TimeUnit.SECONDS)
    }

    /**
     * Stops the connection and prevents any further reconnect. Waits for the reader thread to
     * terminate so the caller may zeroize the Token afterwards without any concurrent reader.
     */
    fun stop() {
        running = false
        currentEpoch = 0L
        pingEpoch = 0L
        authenticatedEpoch = 0L
        closeSocket()
        writer.shutdownNow()
        if (reader.isAlive && Thread.currentThread() !== reader) {
            reader.interrupt()
            try {
                reader.join(5000)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
    }

    /** Current connection epoch (for callback validation in the Activity). */
    fun currentEpoch(): Long = currentEpoch

    internal fun isEpochCurrent(epoch: Long): Boolean = running && currentEpoch == epoch

    /** True only once the first strictly valid Host message confirmed auth on [epoch]. */
    internal fun isAuthenticatedEpoch(epoch: Long): Boolean = running && authenticatedEpoch == epoch

    internal fun isReaderAlive(): Boolean = reader.isAlive

    /**
     * True while the Host has sent CONFIG for the current stream and no RESIZE tore it down.
     * Touch events are only sent in this state: the Host rejects TOUCH before CONFIG with
     * UNEXPECTED_MESSAGE (PROTOCOL.md §6.2), and a RESIZE restarts the stream on the Host.
     */
    fun isStreamStarted(): Boolean = streamStarted && authenticatedEpoch != 0L

    /** Normal outgoing messages are gated until the first valid Host message proved auth success. */
    fun send(message: ByteArray) {
        if (!running) return
        val epoch = authenticatedEpoch
        if (epoch == 0L) return
        if (message.isNotEmpty() && message[0] == Protocol.RESIZE.toByte()) streamStarted = false
        runCatching {
            writer.execute { writeLocked(epoch, message, requirePing = false) }
        } // rejected only while shutting down
    }

    /**
     * Single serialized write path shared by PING, normal messages and the AUTH+HELLO handshake
     * (the handshake carries [writeLock] while writing both frames). A queued task from an old
     * epoch is discarded here, so it can never land in the next socket.
     */
    private fun writeLocked(epoch: Long, message: ByteArray, requirePing: Boolean): Boolean {
        synchronized(writeLock) {
            if (!running || currentEpoch != epoch) return false
            if (requirePing) {
                if (pingEpoch != epoch) return false
            } else {
                if (authenticatedEpoch != epoch) return false
            }
            val o = out ?: return false
            return try {
                o.write(message)
                o.flush()
                true
            } catch (e: IOException) {
                Log.w(Protocol.TAG, "write failed: ${e.message}")
                closeSocketForEpoch(epoch)
                false
            }
        }
    }

    private fun closeSocketForEpoch(epoch: Long) {
        if (currentEpoch != epoch) return
        out = null
        runCatching { socket?.close() }
    }

    private fun closeSocket() {
        out = null
        val s = socket
        socket = null
        runCatching { s?.close() }
    }

    private fun sleepInterruptibly(ms: Long): Boolean {
        if (!running) return false
        sleepMillis(ms)
        return running
    }

    private fun readLoop() {
        var waitingLogged = false
        while (running) {
            val creds = credentials
            if (!creds.isAvailable()) break
            val epoch = NEXT_EPOCH.incrementAndGet()
            val authMessage = creds.acquireAuthMessage(epoch)
            if (authMessage == null) {
                if (!running || !creds.isAvailable()) break
                // Another connection holds the Token's auth lease: wait and retry, never connect.
                if (!sleepInterruptibly(1000)) break
                continue
            }
            currentEpoch = epoch
            if (!running || !authState.beginAttempt()) {
                authMessage.fill(0)
                creds.releaseAuth(epoch)
                if (currentEpoch == epoch) currentEpoch = 0L
                break
            }
            var terminal = false
            var s: Socket? = null
            try {
                val sock = Socket()
                s = sock
                sock.tcpNoDelay = true
                sock.connect(InetSocketAddress("127.0.0.1", port), 1000)
                if (!running || currentEpoch != epoch) {
                    terminal = true
                } else {
                    socket = sock
                    streamStarted = false
                    val input = DataInputStream(BufferedInputStream(sock.getInputStream(), 1 shl 16))
                    val output = sock.getOutputStream()
                    out = output
                    val info = screenInfo()
                    val hello = Protocol.hello(info.width, info.height, info.dpi, info.maxFps, info.codecMask)
                    val wrote = synchronized(writeLock) {
                        if (!running || currentEpoch != epoch || out !== output) {
                            authMessage.fill(0)
                            false
                        } else {
                            writeMessagePairWipingFirst(output, authMessage, hello)
                        }
                    }
                    if (!wrote) throw IOException("AUTH/HELLO write failed")
                    // AUTH + HELLO are on the wire: PING may start now, without waiting for CONFIG.
                    pingEpoch = epoch
                    waitingLogged = false
                    Log.i(Protocol.TAG, "connected; AUTH sent; HELLO ${info.width}x${info.height} ${info.dpi}dpi ${info.maxFps}fps codecs=${info.codecMask}")
                    val outcome = handleMessages(epoch, input)
                    if (outcome == Outcome.TERMINAL) terminal = true
                }
            } catch (e: IOException) {
                if (!waitingLogged) Log.i(Protocol.TAG, "waiting for host (${e.message ?: e.javaClass.simpleName})")
                waitingLogged = true
                if (authState.state == AuthState.AUTHENTICATED) {
                    // Token already consumed: an authenticated connection must not reconnect.
                    authState.onDisconnected()
                    terminal = true
                } else if (running) {
                    // Ordinary EOF/IO error before auth: keep Token, 1 s rhythm, count untouched.
                    authState.onDisconnected()
                } else {
                    terminal = true
                }
            } catch (e: ProtocolException) {
                // A strict protocol parse failure is NOT an ordinary EOF: it must never be merged
                // with the keep-Token reconnect path. After authentication the Token is already
                // consumed and the connection is terminal; before authentication the Token is
                // cleared and no further reconnect is attempted.
                Log.w(Protocol.TAG, "protocol error during connection: ${e.message}")
                if (authState.state == AuthState.AUTHENTICATED) {
                    authState.onDisconnected()
                    terminal = true
                } else {
                    // Pre-auth protocol error: terminal, Token cleared, no retry.
                    authState.onProtocolError()
                    credentials.zeroize()
                    terminal = true
                }
            } finally {
                pingEpoch = 0L
                authenticatedEpoch = 0L
                authMessage.fill(0)
                if (socket === s) {
                    socket = null
                    out = null
                }
                runCatching { s?.close() }
                creds.releaseAuth(epoch)
                if (currentEpoch == epoch) currentEpoch = 0L
                onCursor(CursorState.HIDDEN)
                decoder?.reset()
            }
            if (!running || terminal) break
            if (!sleepInterruptibly(1000)) break
        }
        running = false
        pingEpoch = 0L
        authenticatedEpoch = 0L
        currentEpoch = 0L
        closeSocket()
        writer.shutdownNow()
    }

    private fun handleMessages(epoch: Long, input: DataInputStream): Outcome {
        var frames = 0
        var statsStart = nowMillis()
        while (running && currentEpoch == epoch) {
            val type = input.readUnsignedByte()
            val length = input.readInt()
            if (length < 0 || length > Protocol.MAX_MESSAGE) {
                throw ProtocolException(Protocol.ErrorCode.MESSAGE_TOO_LARGE, "bad message length $length")
            }
            val payload = ByteArray(length)
            input.readFully(payload)
            if (authenticatedEpoch != epoch) {
                if (type == Protocol.ERROR_TO_CLIENT) {
                    return handleAuthError(epoch, payload)
                }
                // First Host message before auth: full strict v3 validation via the existing
                // parseHostMessage(). Only a completely valid message proves authentication
                // succeeded (there is no AUTH_OK); invalid fields/lengths/trailing bytes throw
                // ProtocolException and are handled as a terminal protocol error, never as auth.
                parseHostMessage(type, payload)
                authState.onAuthenticated()
                credentials.zeroize()
                authenticatedEpoch = epoch
            }
            when (type) {
                Protocol.CONFIG -> {
                    if (length < 11) throw IOException("bad CONFIG length $length")
                    val b = ByteBuffer.wrap(payload)
                    val codec = b.get().toInt() and 0xFF
                    val w = b.short.toInt() and 0xFFFF
                    val h = b.short.toInt() and 0xFFFF
                    val fps = (b.get().toInt() and 0xFF).let { if (it in 1..240) it else 60 }
                    // v3 CONFIG: codec(1) + width(2) + height(2) + fps(1) [+ display pt size(4)] + parameter sets
                    var ptW = 0
                    var ptH = 0
                    var psOffset = 6
                    if (Protocol.VERSION >= 3 && payload.size >= 10) {
                        ptW = b.short.toInt() and 0xFFFF
                        ptH = b.short.toInt() and 0xFFFF
                        psOffset = 10
                    }
                    val cfg = StreamConfig(codec, w, h, fps, ptW, ptH, payload.copyOfRange(psOffset, payload.size))
                    Log.i(Protocol.TAG, "CONFIG ${cfg.mime} ${w}x$h @${fps}fps display ${ptW}x${ptH}pt")
                    onStreamConfig(cfg)
                    decoder?.configure(cfg)
                    // The stream is live: back to the tight liveness timeout.
                    streamStarted = true
                    socket?.soTimeout = 3000
                }
                Protocol.FRAME -> {
                    if (length < 10) throw IOException("bad FRAME length $length")
                    val key = payload[0].toInt() and 1 == 1
                    val pts = ByteBuffer.wrap(payload, 1, 8).long
                    // Copy straight into MediaCodec later: pass the payload slice, no extra array copy.
                    decoder?.submit(payload, 9, length - 9, pts, key)
                    frames++
                    val now = nowMillis()
                    if (now - statsStart >= 5000) {
                        Log.i(Protocol.TAG, "received ${"%.1f".format(frames * 1000.0 / (now - statsStart))} fps")
                        frames = 0
                        statsStart = now
                    }
                }
                Protocol.CURSOR -> {
                    if (length < 6) throw IOException("bad CURSOR length $length")
                    val visible = payload[0].toInt() and 1 != 0
                    val shape = payload[1].toInt() and 0xFF
                    val x = (payload[2].toInt() and 0xFF shl 8) or (payload[3].toInt() and 0xFF)
                    val y = (payload[4].toInt() and 0xFF shl 8) or (payload[5].toInt() and 0xFF)
                    onCursor(CursorState(visible, shape, x, y))
                }
                Protocol.PONG -> {
                    if (length < 8) throw IOException("bad PONG length $length")
                    val sent = ByteBuffer.wrap(payload).long
                    val rttMs = (nowMicros() - sent) / 1000.0
                    Log.d(Protocol.TAG, "rtt ${"%.2f".format(rttMs)} ms")
                }
                Protocol.BYE -> throw IOException("host said BYE")
                Protocol.ERROR_TO_CLIENT -> {
                    val err = try {
                        parseError(Protocol.ERROR_TO_CLIENT, payload)
                    } catch (e: ProtocolException) {
                        throw IOException("malformed host ERROR")
                    }
                    Log.w(Protocol.TAG, "host error code=0x${"%04x".format(err.code)}")
                    throw IOException("host error code ${err.code}")
                }
                else -> throw IOException("unknown message type $type")
            }
        }
        return Outcome.TERMINAL
    }

    private fun handleAuthError(epoch: Long, payload: ByteArray): Outcome {
        val parsed = try {
            parseError(Protocol.ERROR_TO_CLIENT, payload)
        } catch (e: ProtocolException) {
            // Malformed ERROR (including unknown codes rejected by the strict parser) is a
            // protocol error: never an AUTH_IN_PROGRESS retry. Clear the Token and stop.
            Log.w(Protocol.TAG, "malformed ERROR during auth: ${e.message}")
            val decision = authState.onMalformedError()
            if (decision === AuthDecision.ClearTokenAndStop) credentials.zeroize()
            return Outcome.TERMINAL
        }
        val decision = authState.onAuthError(parsed.code)
        return when (decision) {
            is AuthDecision.RetryAfter1s -> {
                Log.i(Protocol.TAG, "auth in progress; retry ${authState.inProgressCount}/2 after 1s")
                Outcome.RETRY_AFTER_1S
            }
            is AuthDecision.RetryExhausted -> {
                Log.w(Protocol.TAG, "auth in progress retries exhausted")
                val sid = credentials.sessionID
                credentials.zeroize()
                if (sid != null && sid.isNotEmpty() && running && currentEpoch == epoch) {
                    runCatching { onRetryExhausted(epoch, sid) }
                        .onFailure { Log.w(Protocol.TAG, "retry-exhausted callback failed: ${it.javaClass.simpleName}") }
                }
                Outcome.TERMINAL
            }
            is AuthDecision.ClearTokenAndStop -> {
                // Non-sensitive: only the numeric error code, never the Token.
                Log.w(Protocol.TAG, "auth failed (code=0x${"%04x".format(parsed.code)}); token cleared")
                credentials.zeroize()
                Outcome.TERMINAL
            }
            else -> {
                Log.w(Protocol.TAG, "unexpected auth decision; token cleared")
                credentials.zeroize()
                Outcome.TERMINAL
            }
        }
    }

    companion object {
        /** Process-wide unique epoch so two Connection instances can never claim the same lease. */
        private val NEXT_EPOCH = AtomicLong(0)
    }
}

/**
 * Writes AUTH then HELLO back-to-back to [output] (flush after each) and always wipes the AUTH
 * message buffer in `finally`, including on failure. Callers serialize this with the connection's
 * single write path so no other message can be interleaved between the two frames.
 */
internal fun writeMessagePairWipingFirst(
    output: OutputStream,
    first: ByteArray,
    second: ByteArray,
): Boolean {
    return try {
        output.write(first)
        output.flush()
        output.write(second)
        output.flush()
        true
    } catch (e: IOException) {
        false
    } finally {
        first.fill(0)
    }
}
