package dev.jandmac

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** P2-3: MOVE coalescing window + trailing flush semantics, tested with a synthetic clock. */
class TouchCoalescingTest {

    private fun move(v: Int) = byteArrayOf(1, v.toByte())

    @Test
    fun firstMoveIsSentImmediately() {
        val c = MoveCoalescer(8)
        assertEquals(0L, c.offer(100, move(1)))
        assertNull(c.drain())
    }

    @Test
    fun movesInsideWindowKeepOnlyTheLatest() {
        val c = MoveCoalescer(8)
        assertEquals(0L, c.offer(100, move(1)))
        assertEquals(5L, c.offer(103, move(2)))
        assertEquals(3L, c.offer(105, move(3)))
        val (msg, retry) = c.due(108)
        assertEquals(-1L, retry)
        assertArrayEquals(move(3), msg)
    }

    @Test
    fun dueBeforeDeadlineReturnsRemainingDelayAndKeepsPending() {
        val c = MoveCoalescer(8)
        assertEquals(0L, c.offer(100, move(1)))
        assertEquals(6L, c.offer(102, move(2)))
        val (early, retry) = c.due(104)
        assertNull(early)
        assertEquals(4L, retry)
        val (msg, done) = c.due(108)
        assertEquals(-1L, done)
        assertArrayEquals(move(2), msg)
        // Nothing left once delivered.
        assertNull(c.due(120).first)
    }

    @Test
    fun moveAtOrAfterWindowIsSentImmediately() {
        val c = MoveCoalescer(8)
        assertEquals(0L, c.offer(100, move(1)))
        assertEquals(0L, c.offer(108, move(2)))
        assertEquals(7L, c.offer(109, move(3))) // new window started at 108
        assertEquals(0L, c.offer(116, move(4)))
        assertNull(c.due(130).first)
    }

    @Test
    fun highRateBurstRespectsWindowAndDeliversFinalPoint() {
        val c = MoveCoalescer(8)
        val sent = mutableListOf<ByteArray>()
        val first = 1000L
        // 240 Hz touch events for ~33 ms: one every ~4.17 ms.
        val times = (0 until 8).map { first + it * 1000L / 240 }
        var timerAt = Long.MAX_VALUE
        for ((i, t) in times.withIndex()) {
            if (t >= timerAt) {
                val (due, retry) = c.due(timerAt)
                due?.let { sent += it }
                timerAt = if (retry > 0) timerAt + retry else Long.MAX_VALUE
                if (t >= timerAt) {
                    val (d2, r2) = c.due(t)
                    d2?.let { sent += it }
                    timerAt = if (r2 > 0) t + r2 else Long.MAX_VALUE
                }
            }
            val msg = move(i)
            val delay = c.offer(t, msg)
            if (delay == 0L) sent += msg else if (timerAt == Long.MAX_VALUE) timerAt = t + delay
        }
        // Flush whatever is still held at the end of the burst.
        if (timerAt != Long.MAX_VALUE) {
            val (due, _) = c.due(timerAt)
            due?.let { sent += it }
        }
        // Eight events at 4.17 ms span ~29 ms -> at most ceil(29/8)+1 = 5 sends, never 8.
        assertTrue("too many sends: ${sent.size}", sent.size <= 5)
        assertArrayEquals(move(times.lastIndex), sent.last())
    }

    @Test
    fun drainReturnsTrailingMoveBeforeUpOrCancel() {
        val c = MoveCoalescer(8)
        c.offer(100, move(1))
        c.offer(102, move(2))
        c.offer(104, move(3))
        assertArrayEquals(move(3), c.drain())
        assertNull(c.drain())
        // After drain the next gesture starts clean.
        c.reset()
        assertEquals(0L, c.offer(106, move(4)))
    }

    @Test
    fun resetDropsPendingAndRestartsWindow() {
        val c = MoveCoalescer(8)
        c.offer(100, move(1))
        c.offer(101, move(2))
        c.reset()
        assertNull(c.drain())
        assertEquals(0L, c.offer(102, move(3)))
    }

    @Test
    fun pointerTransitionRestartsWindow() {
        val c = MoveCoalescer(8)
        assertEquals(0L, c.offer(100, move(1)))
        c.noteSent(102) // pointer down/up message sent unthrottled at 102
        assertEquals(8L, c.offer(102, move(2)))
        assertEquals(0L, c.offer(110, move(3)))
        val (msg, _) = c.due(200)
        assertNull(msg)
    }
}
