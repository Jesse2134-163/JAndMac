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

/** What the phone tells the Mac in HELLO. Read fresh on every connect. */
class ScreenInfo(val width: Int, val height: Int, val dpi: Int, val maxFps: Int, val codecMask: Int)

/**
 * Socket to the Mac at 127.0.0.1:port (adb reverse carries it over USB). Reconnects every 1 s.
 * Reader thread parses messages; one writer thread sends everything outgoing.
 */
class Connection(
    private val port: Int,
    private val decoder: VideoDecoder,
    private val screenInfo: () -> ScreenInfo,
    private val onStreamConfig: (StreamConfig) -> Unit,
    private val onCursor: (CursorState) -> Unit,
) {
    @Volatile private var running = true
    @Volatile private var socket: Socket? = null
    @Volatile private var out: OutputStream? = null
    /** True once CONFIG arrived on the current connection; drives the tightened read timeout. */
    @Volatile private var streamStarted = false
    private val writer = Executors.newSingleThreadScheduledExecutor()
    private val reader = Thread(::readLoop, "reader")

    fun start() {
        reader.start()
        writer.scheduleWithFixedDelay({
            if (out != null) write(Protocol.ping(SystemClock.elapsedRealtimeNanos() / 1000))
        }, 1, 1, TimeUnit.SECONDS)
    }

    fun stop() {
        running = false
        closeSocket()
        writer.shutdownNow()
    }

    fun send(message: ByteArray) {
        if (out == null || !running) return
        runCatching { writer.execute { write(message) } } // rejected only while shutting down
    }

    private fun write(message: ByteArray) {
        val o = out ?: return
        try {
            o.write(message)
            o.flush()
        } catch (e: IOException) {
            Log.w(Protocol.TAG, "write failed: ${e.message}")
            closeSocket()
        }
    }

    private fun closeSocket() {
        out = null
        runCatching { socket?.close() }
    }

    private fun readLoop() {
        var waitingLogged = false
        while (running) {
            try {
                val s = Socket()
                s.tcpNoDelay = true
                s.connect(InetSocketAddress("127.0.0.1", port), 1000)
                // Before CONFIG arrives the Mac sends NOTHING on this socket — it is busy
                // registering the virtual display, which can take tens of seconds when
                // WindowServer is slow. A flat 3 s read timeout killed the link long before
                // the Mac was ready: the phone reconnected, the Mac restarted the wait, and
                // the cycle never converged (observed in the field). Give the pre-stream phase
                // a generous grace; handleMessages tightens it back to 3 s at CONFIG.
                s.soTimeout = 30000
                socket = s
                streamStarted = false
                val input = DataInputStream(BufferedInputStream(s.getInputStream(), 1 shl 16))
                out = s.getOutputStream()
                val info = screenInfo()
                send(Protocol.hello(info.width, info.height, info.dpi, info.maxFps, info.codecMask))
                Log.i(Protocol.TAG, "connected; HELLO ${info.width}x${info.height} ${info.dpi}dpi ${info.maxFps}fps codecs=${info.codecMask}")
                waitingLogged = false
                handleMessages(input)
            } catch (e: IOException) {
                if (!waitingLogged) Log.i(Protocol.TAG, "waiting for host (${e.message ?: e.javaClass.simpleName})")
                waitingLogged = true
            } finally {
                closeSocket()
                onCursor(CursorState.HIDDEN)
                decoder.reset()
            }
            if (running) SystemClock.sleep(1000)
        }
    }

    private fun handleMessages(input: DataInputStream) {
        var frames = 0
        var statsStart = SystemClock.elapsedRealtime()
        while (running) {
            val type = input.readUnsignedByte()
            val length = input.readInt()
            if (length < 0 || length > Protocol.MAX_MESSAGE) throw IOException("bad message length $length")
            val payload = ByteArray(length)
            input.readFully(payload)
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
                    decoder.configure(cfg)
                    // The stream is live: back to the tight liveness timeout.
                    streamStarted = true
                    socket?.soTimeout = 3000
                }
                Protocol.FRAME -> {
                    if (length < 10) throw IOException("bad FRAME length $length")
                    val key = payload[0].toInt() and 1 == 1
                    val pts = ByteBuffer.wrap(payload, 1, 8).long
                    // Copy straight into MediaCodec later: pass the payload slice, no extra array copy.
                    decoder.submit(payload, 9, length - 9, pts, key)
                    frames++
                    val now = SystemClock.elapsedRealtime()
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
                    val sent = ByteBuffer.wrap(payload).long
                    val rttMs = (SystemClock.elapsedRealtimeNanos() / 1000 - sent) / 1000.0
                    Log.d(Protocol.TAG, "rtt ${"%.2f".format(rttMs)} ms")
                }
                Protocol.BYE -> throw IOException("host said BYE")
                else -> throw IOException("unknown message type $type")
            }
        }
    }
}
