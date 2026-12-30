package dev.jandmac

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

/** Shared hex helpers for V1 protocol vectors (docs/PROTOCOL-TEST-VECTORS.md). */
object VectorHex {
    fun bytes(hex: String): ByteArray {
        val cleaned = hex.split(Regex("\\s+")).joinToString("").filter { it != '\n' && it != '\r' }
        val out = ByteArray(cleaned.length / 2)
        for (i in out.indices) {
            out[i] = cleaned.substring(i * 2, i * 2 + 2).toInt(16).toByte()
        }
        return out
    }

    fun hex(data: ByteArray) = data.joinToString(" ") { "%02X".format(it.toInt() and 0xFF) }
}

val TEST_TOKEN = ByteArray(32) { it.toByte() }

class AuthErrorVectorTest {
    @Test
    fun authVector1_11ExactBytes() {
        val expected = VectorHex.bytes(
            "06 00 00 00 23 01 00 20 00 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E 0F " +
            "10 11 12 13 14 15 16 17 18 19 1A 1B 1C 1D 1E 1F"
        )
        val actual = Protocol.auth(TEST_TOKEN)
        assertEquals(40, actual.size)
        assertEquals(VectorHex.hex(expected), VectorHex.hex(actual))
        assertArrayEquals(byteArrayOf(0x06, 0x00, 0x00, 0x00, 0x23), actual.copyOfRange(0, 5))

        val parsed = parseAuth(actual.copyOfRange(5, actual.size))
        assertEquals(1, parsed.method)
        assertEquals(32, parsed.tokenLength)
        assertArrayEquals(TEST_TOKEN, parsed.token)
    }

    @Test
    fun errorVector1_12HostToClientExactBytes() {
        val msg = Protocol.error(Protocol.ERROR_TO_CLIENT, Protocol.ErrorCode.AUTH_FAILED, "auth failed")
        assertEquals("83 00 00 00 0F 00 02 00 0B 61 75 74 68 20 66 61 69 6C 65 64", VectorHex.hex(msg))
        val parsed = parseError(Protocol.ERROR_TO_CLIENT, msg.copyOfRange(5, msg.size))
        assertEquals(Protocol.ErrorCode.AUTH_FAILED, parsed.code)
        assertEquals("auth failed", parsed.message)
    }

    @Test
    fun errorVector1_12ClientToHostExactBytes() {
        val msg = Protocol.error(Protocol.ERROR_FROM_CLIENT, Protocol.ErrorCode.DECODER_CONFIGURE_FAILED, "avc configure failed")
        assertEquals(
            "07 00 00 00 18 00 20 00 14 61 76 63 20 63 6F 6E 66 69 67 75 72 65 20 66 61 69 6C 65 64",
            VectorHex.hex(msg)
        )
        val parsed = parseError(Protocol.ERROR_FROM_CLIENT, msg.copyOfRange(5, msg.size))
        assertEquals(Protocol.ErrorCode.DECODER_CONFIGURE_FAILED, parsed.code)
        assertEquals("avc configure failed", parsed.message)
    }

    @Test
    fun authMalformedSizesAndFields() {
        for (n in listOf(0, 1, 3, 34, 36, 40)) {
            val err = assertThrows(ProtocolException::class.java) { parseAuth(ByteArray(n)) }
            assertEquals(Protocol.ErrorCode.MALFORMED_MESSAGE, err.code)
        }
        val badMethod = Protocol.auth(TEST_TOKEN).copyOfRange(5, 40)
        badMethod[0] = 2
        assertThrows(ProtocolException::class.java) { parseAuth(badMethod) }
        val badLen = Protocol.auth(TEST_TOKEN).copyOfRange(5, 40)
        badLen[2] = 31
        assertThrows(ProtocolException::class.java) { parseAuth(badLen) }
    }

    @Test
    fun errorMessageLengthBoundaries() {
        for (size in listOf(0, 1, 512)) {
            val text = "a".repeat(size)
            val msg = Protocol.error(Protocol.ERROR_TO_CLIENT, Protocol.ErrorCode.INTERNAL_ERROR, text)
            assertEquals(5 + 4 + size, msg.size)
            val parsed = parseError(Protocol.ERROR_TO_CLIENT, msg.copyOfRange(5, msg.size))
            assertEquals(text, parsed.message)
        }
        val payload = byteArrayOf(0x00, 0x50, 0x02, 0x01) + ByteArray(513) { 0x61 }
        assertThrows(ProtocolException::class.java) { parseError(Protocol.ERROR_TO_CLIENT, payload) }
        assertThrows(IllegalArgumentException::class.java) {
            Protocol.error(Protocol.ERROR_TO_CLIENT, Protocol.ErrorCode.INTERNAL_ERROR, "a".repeat(513))
        }
    }

    @Test
    fun errorInvalidUTF8() {
        val payload = byteArrayOf(0x00, 0x50, 0x00, 0x02, 0xFF.toByte(), 0xFE.toByte())
        val err = assertThrows(ProtocolException::class.java) { parseError(Protocol.ERROR_TO_CLIENT, payload) }
        assertEquals(Protocol.ErrorCode.MALFORMED_MESSAGE, err.code)
    }

    @Test
    fun errorDirectionAndCodeValidation() {
        assertThrows(ProtocolException::class.java) {
            parseError(Protocol.ERROR_FROM_CLIENT, byteArrayOf(0x00, 0x02, 0x00, 0x00))
        }
        assertThrows(ProtocolException::class.java) {
            parseError(Protocol.ERROR_TO_CLIENT, byteArrayOf(0x00, 0x20, 0x00, 0x00))
        }
        assertThrows(ProtocolException::class.java) {
            parseError(Protocol.ERROR_TO_CLIENT, byteArrayOf(0x00, 0x99.toByte(), 0x00, 0x00))
        }
        assertThrows(ProtocolException::class.java) { parseError(Protocol.HELLO, ByteArray(0)) }
        assertThrows(ProtocolException::class.java) {
            parseError(Protocol.ERROR_TO_CLIENT, byteArrayOf(0x00, 0x50))
        }
        val trailing = Protocol.error(Protocol.ERROR_TO_CLIENT, Protocol.ErrorCode.INTERNAL_ERROR, "x")
        assertThrows(ProtocolException::class.java) {
            parseError(Protocol.ERROR_TO_CLIENT, trailing.copyOfRange(5, trailing.size) + byteArrayOf(0x00))
        }
    }

    @Test
    fun headerEndianness() {
        val msg = Protocol.error(Protocol.ERROR_TO_CLIENT, Protocol.ErrorCode.AUTH_FAILED, "auth failed")
        assertArrayEquals(byteArrayOf(0x00, 0x00, 0x00, 0x0F), msg.copyOfRange(1, 5))
    }
}
