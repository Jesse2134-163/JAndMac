package dev.jandmac

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** Legal vectors 1.1–1.12, illegal vectors N1–N24, trailing bytes and field boundaries. */
class StrictProtocolTest {
    private fun v(hex: String) = VectorHex.bytes(hex)

    private fun assertMalformed(body: () -> Unit) {
        val err = assertThrows(ProtocolException::class.java) { body() }
        assertEquals(Protocol.ErrorCode.MALFORMED_MESSAGE, err.code)
    }

    @Test
    fun legalVectors() {
        val hello = parseClientMessage(0x01, v("00 03 09 60 0D 40 01 A4 90 03 01"))
        assertTrue(hello is ClientMessage.HelloMessage)
        val h = hello as ClientMessage.HelloMessage
        assertEquals(listOf(h.version, h.width, h.height, h.dpi, h.maxFps, h.codecMask, h.capabilities),
            listOf(3, 2400, 3392, 420, 144, 3, 1))

        val resize = parseClientMessage(0x02, v("0D 40 09 60 01 A4")) as ClientMessage.ResizeMessage
        assertEquals(listOf(resize.width, resize.height, resize.dpi), listOf(3392, 2400, 420))

        val touch = parseClientMessage(0x03, v("00 00 01 80 00 40 00")) as ClientMessage.TouchMessage
        assertEquals(listOf(touch.action, touch.pointerId, touch.pointerCount, touch.x, touch.y),
            listOf(0, 0, 1, 0x8000, 0x4000))

        assertEquals(ClientMessage.KeyframeRequestMessage, parseClientMessage(0x04, ByteArray(0)))
        assertEquals(1_000_000L, (parseClientMessage(0x05, v("00 00 00 00 00 0F 42 40")) as ClientMessage.PingMessage).monotonicMicros)

        val cfg = (parseHostMessage(0x81, v("02 09 60 0D 40 3C 03 92 05 0C 00 00 00 01 40 01 0C 01")) as HostMessage.Config).message
        assertEquals(listOf(cfg.codec, cfg.width, cfg.height, cfg.fps, cfg.displayWidthPt, cfg.displayHeightPt),
            listOf(2, 2400, 3392, 60, 914, 1292))
        assertEquals(VectorHex.hex(v("00 00 00 01 40 01 0C 01")), VectorHex.hex(cfg.parameterSets))

        val frame = (parseHostMessage(0x82, v("01 00 00 00 00 00 0F 42 40 00 00 00 01 26 01")) as HostMessage.Frame).message
        assertTrue(frame.keyframe); assertEquals(1_000_000L, frame.ptsMicros)
        assertEquals(VectorHex.hex(v("00 00 00 01 26 01")), VectorHex.hex(frame.accessUnit))

        assertEquals(HostMessage.Bye, parseHostMessage(0x86, ByteArray(0)))
        val cur = (parseHostMessage(0x87, v("01 00 80 00 40 00")) as HostMessage.Cursor).state
        assertEquals(listOf(cur.visible, cur.shape, cur.x, cur.y), listOf(true, 0, 0x8000, 0x4000))
        assertEquals(1_000_000L, (parseHostMessage(0x85, v("00 00 00 00 00 0F 42 40")) as HostMessage.Pong).echoed)

        // 1.2: v1/v2 clients are no longer promised; both must be rejected with UNSUPPORTED_VERSION.
        val e2 = assertThrows(ProtocolException::class.java) {
            parseClientMessage(0x01, v("00 02 09 60 0D 40 01 A4 90 03 01"))
        }
        assertEquals(Protocol.ErrorCode.UNSUPPORTED_VERSION, e2.code)
        val e1 = assertThrows(ProtocolException::class.java) {
            parseClientMessage(0x01, v("00 01 09 60 0D 40 01 A4 90 03"))
        }
        assertEquals(Protocol.ErrorCode.UNSUPPORTED_VERSION, e1.code)

        assertEquals(32, (parseClientMessage(0x06, Protocol.auth(TEST_TOKEN).copyOfRange(5, 40)) as ClientMessage.AuthMessage).payload.token.size)
        val err = parseHostMessage(0x83, v("00 02 00 0B 61 75 74 68 20 66 61 69 6C 65 64")) as HostMessage.Error
        assertEquals("auth failed", err.payload.message)
    }

    @Test
    fun illegalVectors() {
        assertMalformed { parseClientMessage(0x01, v("00 03 09 60 0D 40 01 A4 90 03 01 FF")) } // N4
        assertMalformed { parseClientMessage(0x99, ByteArray(0)) } // N5
        assertMalformed { parseAuth(ByteArray(0)) } // N6
        assertEquals(Protocol.ErrorCode.UNSUPPORTED_VERSION,
            assertThrows(ProtocolException::class.java) {
                parseClientMessage(0x01, v("00 04 09 60 0D 40 01 A4 90 03 01"))
            }.code) // N7
        assertMalformed { parseClientMessage(0x01, v("00 03 00 00 0D 40 01 A4 90 03 01")) } // N8
        assertMalformed { parseClientMessage(0x01, v("00 03 09 60 0D 40 01 A4 90 00 01")) } // N9
        assertMalformed { parseClientMessage(0x01, v("00 03 09 60 0D 40 01 A4 90 03 03")) } // N10
        assertMalformed { parseClientMessage(0x02, v("0D 40 09 60 00 00")) } // N11
        assertMalformed { parseClientMessage(0x03, v("04 00 01 80 00 40 00")) } // N12
        assertMalformed { parseClientMessage(0x03, v("00 00 00 80 00 40 00")) } // N13
        assertMalformed { parseClientMessage(0x04, v("00")) } // N14
        assertMalformed { parseClientMessage(0x05, v("00 00 00 01")) } // N15
        assertMalformed { parseHostMessage(0x81, v("02 09 60 0D 40 3C 03 92 05 0C")) } // N16
        assertMalformed { parseHostMessage(0x81, v("03 09 60 0D 40 3C 03 92 05 0C 00 00 00 01 40 01 0C 01")) } // N17
        assertMalformed { parseHostMessage(0x82, v("01 00 00 00 00 00 0F 42 40")) } // N18
        assertMalformed { parseHostMessage(0x82, v("02 00 00 00 00 00 0F 42 40 00 00 00 01 26 01")) } // N19
        assertMalformed { parseHostMessage(0x87, v("02 00 80 00 40 00")) } // N20
        assertMalformed { parseHostMessage(0x87, v("01 02 80 00 40 00")) } // N21
        assertMalformed { parseError(0x83, v("00 02 00 05")) } // N22
        assertMalformed { parseError(0x83, v("00 99 00 00")) } // N23
        assertMalformed { parseError(0x07, v("00 20 00 FF 61 62")) } // N24
    }

    @Test
    fun trailingBytesRejected() {
        val clientCases = listOf(
            0x01 to v("00 03 09 60 0D 40 01 A4 90 03 01"),
            0x02 to v("0D 40 09 60 01 A4"),
            0x03 to v("00 00 01 80 00 40 00"),
            0x04 to ByteArray(0),
            0x05 to v("00 00 00 00 00 0F 42 40")
        )
        for ((type, payload) in clientCases) {
            assertMalformed { parseClientMessage(type, payload + byteArrayOf(0xFF.toByte())) }
        }
        val hostCases = listOf(
            0x85 to v("00 00 00 00 00 0F 42 40"),
            0x86 to ByteArray(0),
            0x87 to v("01 00 80 00 40 00"),
            0x83 to v("00 02 00 0B 61 75 74 68 20 66 61 69 6C 65 64")
        )
        for ((type, payload) in hostCases) {
            assertMalformed { parseHostMessage(type, payload + byteArrayOf(0xFF.toByte())) }
        }
        assertMalformed { parseAuth(Protocol.auth(TEST_TOKEN).copyOfRange(5, 40) + byteArrayOf(0xFF.toByte())) }
        assertTrue(parseClientMessage(0x06, Protocol.auth(TEST_TOKEN).copyOfRange(5, 40)) is ClientMessage.AuthMessage)
        assertEquals(Protocol.ErrorCode.UNEXPECTED_MESSAGE,
            assertThrows(ProtocolException::class.java) {
                parseHostMessage(0x06, Protocol.auth(TEST_TOKEN).copyOfRange(5, 40))
            }.code)
    }

    @Test
    fun fieldBoundaries() {
        for (mask in listOf(1, 2, 3)) {
            for (cap in listOf(0, 1)) {
                val p = v("00 03 00 40 20 00 00 48") + byteArrayOf(1, mask.toByte(), cap.toByte())
                assertTrue(parseClientMessage(0x01, p) is ClientMessage.HelloMessage)
            }
        }
        val helloMax = v("00 03 20 00 00 40 03 E8 F0 03 01")
        assertTrue(parseClientMessage(0x01, helloMax) is ClientMessage.HelloMessage)
        for (bad in listOf(
            v("00 03 00 3F 00 40 00 48 01 01 00"),
            v("00 03 00 40 20 01 00 48 01 01 00"),
            v("00 03 00 40 00 40 00 47 01 01 00"),
            v("00 03 00 40 00 40 00 48 00 01 00"),
            v("00 03 00 40 00 40 00 48 01 01 F1"),
            v("00 03 00 40 00 40 00 48 01 04 00"),
            v("00 03 00 40 00 40 00 48 01 01 02")
        )) assertMalformed { parseClientMessage(0x01, bad) }

        val rOk = v("00 40 20 00 03 E8")
        assertTrue(parseClientMessage(0x02, rOk) is ClientMessage.ResizeMessage)
        assertMalformed { parseClientMessage(0x02, v("20 01 00 40 00 48")) }
        assertMalformed { parseClientMessage(0x02, v("00 40 00 40 00 00")) }

        val t = parseClientMessage(0x03, v("03 1F 0A FF FF 00 00")) as ClientMessage.TouchMessage
        assertEquals(listOf(t.action, t.pointerId, t.pointerCount, t.x, t.y), listOf(3, 31, 10, 65535, 0))
        assertMalformed { parseClientMessage(0x03, v("00 20 01 00 00 00 00")) }
        assertMalformed { parseClientMessage(0x03, v("00 00 0B 00 00 00 00")) }
        assertMalformed { parseClientMessage(0x03, v("04 00 01 00 00 00 00")) }

        assertEquals(-1L, (parseClientMessage(0x05, ByteArray(8) { 0xFF.toByte() }) as ClientMessage.PingMessage).monotonicMicros)
        assertEquals(-1L, (parseHostMessage(0x85, ByteArray(8) { 0xFF.toByte() }) as HostMessage.Pong).echoed)

        for (fps in listOf(1, 240)) {
            val c = v("01 00 40 20 00") + byteArrayOf(fps.toByte()) + v("00 00 20 00 00 00 00 01 67")
            val cfg = (parseHostMessage(0x81, c) as HostMessage.Config).message
            assertEquals(fps, cfg.fps); assertEquals(0, cfg.displayWidthPt); assertEquals(8192, cfg.displayHeightPt)
        }
        val cBad = v("01 00 40 00 40 F1 00 00 00 00 00 00 01 67")
        assertMalformed { parseHostMessage(0x81, cBad) }
        val cNoStart = v("01 00 40 00 40 3C 00 00 00 00 67 42")
        assertMalformed { parseHostMessage(0x81, cNoStart) }
        val cBadPt = v("01 00 40 00 40 3C 20 01 00 00 00 00 01 67")
        assertMalformed { parseHostMessage(0x81, cBadPt) }

        val f = v("00") + ByteArray(8) { 0xFF.toByte() } + v("00 00 01 68")
        val fm = (parseHostMessage(0x82, f) as HostMessage.Frame).message
        assertFalse(fm.keyframe); assertEquals(-1L, fm.ptsMicros)
        f[0] = 2
        assertMalformed { parseHostMessage(0x82, f) }
        val cur = (parseHostMessage(0x87, v("01 01 FF FF 00 00")) as HostMessage.Cursor).state
        assertEquals(listOf(cur.visible, cur.shape, cur.x, cur.y), listOf(true, 1, 65535, 0))
        assertMalformed { parseHostMessage(0x87, v("00 02 00 00 00 00")) }
    }
}
