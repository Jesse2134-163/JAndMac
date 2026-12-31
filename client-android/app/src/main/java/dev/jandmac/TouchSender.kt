package dev.jandmac

import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import kotlin.math.roundToInt

/**
 * Sends raw touches; the Mac decides tap / drag / scroll / right-click.
 * x/y are normalised 0..65535 across the view. With 2+ fingers the midpoint is sent,
 * so scrolling follows the centre of the fingers.
 *
 * MOVE messages are coalesced ([MoveCoalescer], P2-3): at most one MOVE per 8 ms leaves the
 * phone, but the latest coordinates are never dropped — they are held and flushed on a trailing
 * timer, and flushed before POINTER_DOWN/POINTER_UP/UP/CANCEL. Thus a tap or short drag whose
 * last MOVE arrived <8 ms before UP still delivers its final trajectory point before the UP.
 */
class TouchSender(
    private val handler: Handler = Handler(Looper.getMainLooper()),
    private val coalescer: MoveCoalescer = MoveCoalescer(),
    private val send: (ByteArray) -> Unit,
) : View.OnTouchListener {

    private val flushRunnable: Runnable = Runnable {
        val (message, retryMs) = coalescer.due(SystemClock.uptimeMillis())
        if (message != null) send(message)
        if (retryMs > 0) handler.postDelayed(flushRunnable, retryMs)
    }

    override fun onTouch(v: View, e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                cancelFlush()
                coalescer.reset()
                buildTouch(e, v, 0)?.let(send)
            }
            MotionEvent.ACTION_MOVE -> {
                val message = buildTouch(e, v, 1) ?: return true
                val delay = coalescer.offer(SystemClock.uptimeMillis(), message)
                cancelFlush()
                if (delay <= 0) send(message) else handler.postDelayed(flushRunnable, delay)
            }
            MotionEvent.ACTION_POINTER_DOWN, MotionEvent.ACTION_POINTER_UP -> {
                // A finger landing/lifting changes the pointer count: deliver the held midpoint
                // first, then this transition immediately (never delayed).
                flushPending()
                val message = buildTouch(e, v, 1) ?: return true
                coalescer.noteSent(SystemClock.uptimeMillis())
                send(message)
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                // Trailing MOVE before UP/CANCEL so the last segment of the gesture reaches the Mac.
                flushPending()
                val action = if (e.actionMasked == MotionEvent.ACTION_UP) 2 else 3
                buildTouch(e, v, action)?.let(send)
                coalescer.reset()
            }
            else -> return true
        }
        return true
    }

    /** Cancels a scheduled trailing flush (activity destroyed / surface torn down). */
    fun release() {
        cancelFlush()
        coalescer.reset()
    }

    private fun cancelFlush() {
        handler.removeCallbacks(flushRunnable)
    }

    private fun flushPending() {
        cancelFlush()
        coalescer.drain()?.let(send)
    }

    /** Normalises the still-down fingers' midpoint into a TOUCH message, or null if none remain. */
    private fun buildTouch(e: MotionEvent, v: View, action: Int): ByteArray? {
        // Pointers still down after this event (a lifting finger no longer counts).
        val lifting = if (e.actionMasked == MotionEvent.ACTION_POINTER_UP) e.actionIndex else -1
        var sumX = 0f
        var sumY = 0f
        var count = 0
        for (i in 0 until e.pointerCount) {
            if (i == lifting) continue
            sumX += e.getX(i); sumY += e.getY(i); count++
        }
        if (count == 0) return null
        val x = normalizeTouchCoordinate(sumX / count, v.width)
        val y = normalizeTouchCoordinate(sumY / count, v.height)
        return Protocol.touch(action, e.getPointerId(0), count, x, y)
    }
}

/**
 * Pure MOVE coalescing state machine (P2-3). At most one MOVE message is released per
 * [intervalMs]; inside a window only the latest message is kept as `pending` and must be
 * delivered by a trailing timer ([due]) or drained before the next gesture transition ([drain]).
 * No Android dependencies so the timing rules are unit-testable with a synthetic clock.
 */
class MoveCoalescer(private val intervalMs: Long = DEFAULT_INTERVAL_MS) {
    private var sentAtMs = 0L
    private var hasSent = false
    private var pending: ByteArray? = null

    /** New gesture: forget any held MOVE and start a fresh window. */
    fun reset() {
        hasSent = false
        pending = null
    }

    /**
     * Offers a MOVE at [nowMs]. Returns 0 when the caller must send [message] right now
     * (window elapsed); otherwise holds [message] as the latest pending MOVE and returns the
     * delay in milliseconds until it is due for the trailing flush.
     */
    fun offer(nowMs: Long, message: ByteArray): Long {
        if (!hasSent || nowMs - sentAtMs >= intervalMs) {
            hasSent = true
            sentAtMs = nowMs
            pending = null
            return 0
        }
        pending = message
        return sentAtMs + intervalMs - nowMs
    }

    /** Records an unthrottled MOVE-class message (pointer transition) sent at [nowMs]. */
    fun noteSent(nowMs: Long) {
        hasSent = true
        sentAtMs = nowMs
    }

    /**
     * Trailing timer fired at [nowMs]. Returns the message due now (cleared from pending) and a
     * retry delay of -1, or `(null, retryMs)` when it is not due yet, or `(null, -1)` if nothing
     * is pending.
     */
    fun due(nowMs: Long): Pair<ByteArray?, Long> {
        val message = pending ?: return null to -1
        if (!hasSent || nowMs - sentAtMs >= intervalMs) {
            pending = null
            hasSent = true
            sentAtMs = nowMs
            return message to -1
        }
        return null to (sentAtMs + intervalMs - nowMs)
    }

    /** UP/CANCEL/pointer transition: removes and returns a held trailing MOVE, if any. */
    fun drain(): ByteArray? {
        val message = pending
        pending = null
        return message
    }

    companion object {
        const val DEFAULT_INTERVAL_MS = 8L
    }
}

/**
 * Normalizes a pixel coordinate inside [size] to 0..65535 with round-half-up, clamped (P3-3).
 * Mirrors the Host's `CursorTracker.normalizedU16` (same scale, same rounding) so both ends map
 * a fraction to the same 16-bit value; vector-tested on both sides.
 */
internal fun normalizeTouchCoordinate(position: Float, size: Int): Int {
    if (size <= 0) return 0
    return (position.toDouble() / size * 65535.0).roundToInt().coerceIn(0, 65535)
}
