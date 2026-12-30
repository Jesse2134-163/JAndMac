package dev.jandmac

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class FramingBoundaryTest {
    private fun v(hex: String) = VectorHex.bytes(hex)

    @Test
    fun shortHeaderThenPayload() {
        val f = MessageFramer()
        f.append(v("01 00"))
        assertNull(f.nextMessage())
        f.append(v("00 00 0B"))
        assertNull(f.nextMessage())
        f.append(v("00 03 09 60 0D 40 01 A4 90 03 01"))
        val msg = f.nextMessage()!!
        assertEquals(0x01, msg.first)
        assertEquals(11, msg.second.size)
        f.finish()
    }

    @Test
    fun shortPayloadOneByteAtATime() {
        val frame = v("01 00 00 00 0B 00 03 09 60 0D 40 01 A4 90 03 01")
        val f = MessageFramer()
        for (i in 0 until frame.size - 1) {
            f.append(byteArrayOf(frame[i]))
            assertNull(f.nextMessage())
        }
        f.append(byteArrayOf(frame[frame.size - 1]))
        assertEquals(0x01, f.nextMessage()!!.first)
        f.finish()
    }

    @Test
    fun stickyPackets() {
        val hello = v("01 00 00 00 0B 00 03 09 60 0D 40 01 A4 90 03 01")
        val resize = v("02 00 00 00 06 0D 40 09 60 01 A4")
        val f = MessageFramer()
        f.append(hello + resize)
        val first = f.nextMessage()!!
        val second = f.nextMessage()!!
        assertEquals(0x01, first.first); assertEquals(VectorHex.hex(hello.copyOfRange(5, hello.size)), VectorHex.hex(first.second))
        assertEquals(0x02, second.first); assertEquals(VectorHex.hex(resize.copyOfRange(5, resize.size)), VectorHex.hex(second.second))
        assertNull(f.nextMessage())
        f.finish()
    }

    @Test
    fun crossPacket() {
        val touch = v("03 00 00 00 07 00 00 01 80 00 40 00")
        val f = MessageFramer()
        f.append(touch.copyOfRange(0, 5))
        assertNull(f.nextMessage())
        f.append(touch.copyOfRange(5, 7))
        assertNull(f.nextMessage())
        f.append(touch.copyOfRange(7, touch.size))
        val msg = f.nextMessage()!!
        assertEquals(0x03, msg.first)
        assertEquals(VectorHex.hex(v("00 00 01 80 00 40 00")), VectorHex.hex(msg.second))
        f.finish()
    }

    @Test
    fun zeroLengthBackToBack() {
        val f = MessageFramer()
        f.append(v("04 00 00 00 00 86 00 00 00 00 04 00 00 00 00"))
        assertEquals(0x04, f.nextMessage()!!.first)
        assertEquals(0x86, f.nextMessage()!!.first)
        assertEquals(0x04, f.nextMessage()!!.first)
        assertNull(f.nextMessage())
        f.finish()
    }

    @Test
    fun sixteenMiBBoundaryAndOverflow() {
        val f = MessageFramer()
        f.append(v("06 01 00 00 00"))
        assertNull(f.nextMessage())
        assertEquals(5, f.bufferedBytes)

        val g = MessageFramer()
        g.append(v("01 01 00 00 01"))
        val err = assertThrows(ProtocolException::class.java) { g.nextMessage() }
        assertEquals(Protocol.ErrorCode.MESSAGE_TOO_LARGE, err.code)
    }

    @Test
    fun u32HighBitAndOverflowLengths() {
        // 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0x01000001 are all illegal u32 lengths.
        for (header in listOf("01 7F FF FF FF", "01 80 00 00 00", "01 FF FF FF FF", "01 01 00 00 01")) {
            val f = MessageFramer()
            f.append(v(header))
            val err = assertThrows(ProtocolException::class.java) { f.nextMessage() }
            assertEquals(Protocol.ErrorCode.MESSAGE_TOO_LARGE, err.code)
        }

        // 0x01000000 is the legal 16 MiB boundary: header only (incomplete payload) returns null, never throws.
        val boundary = MessageFramer()
        boundary.append(v("01 01 00 00 00"))
        assertNull(boundary.nextMessage())
        assertEquals(5, boundary.bufferedBytes)
    }

    @Test
    fun eofAndTruncatedMessage() {
        val f = MessageFramer()
        f.append(v("01 00 00"))
        val err = assertThrows(ProtocolException::class.java) { f.finish() }
        assertEquals(Protocol.ErrorCode.MALFORMED_MESSAGE, err.code)
        val g = MessageFramer()
        g.append(v("03 00 00 00 07 00 00 01 80 00 40"))
        assertNull(g.nextMessage())
        assertThrows(ProtocolException::class.java) { g.finish() }
    }

    @Test
    fun headerSizeAndEndianness() {
        val frame = Protocol.auth(TEST_TOKEN)
        assertEquals(40, frame.size)
        assertEquals(VectorHex.hex(v("06 00 00 00 23")), VectorHex.hex(frame.copyOfRange(0, 5)))
        assertEquals(VectorHex.hex(v("86 00 00 00 00")), VectorHex.hex(Protocol.encodeMessage(Protocol.BYE)))
        assertEquals(VectorHex.hex(v("04 00 00 00 00")), VectorHex.hex(Protocol.keyframeRequest()))
    }
}
