package dev.jandmac

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class SessionTokenFileTest {
    @get:Rule
    val temp = TemporaryFolder()

    private val sid = "0123456789abcdef"
    private val tokenHex = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
    private val expectedToken = ByteArray(32) { it.toByte() }

    private fun dir(): File = temp.newFolder()

    private fun writeToken(dir: File, content: ByteArray) {
        File(dir, SessionTokenFile.TOKEN_FILE_NAME).writeBytes(content)
    }

    private fun content(
        sessionID: String = sid,
        token: String = tokenHex,
        newline: String = "\n",
    ): ByteArray = (sessionID + newline + token + newline).toByteArray(Charsets.US_ASCII)

    private fun ackFile(dir: File) = File(dir, SessionTokenFile.ACK_FILE_NAME)
    private fun tokenFile(dir: File) = File(dir, SessionTokenFile.TOKEN_FILE_NAME)

    private fun failureReason(result: TokenFileResult): TokenFileResult.Failure.Reason? =
        (result as? TokenFileResult.Failure)?.reason

    // 1 + 8 + 9
    @Test
    fun validTokenFileIsParsedTokenFileDeletedAndAckContainsOnlySessionId() {
        val dir = dir()
        writeToken(dir, content())

        val result = SessionTokenFile.loadAndConfirm(dir)

        val success = result as? TokenFileResult.Success
        assertNotNull("valid Token file must load", success)
        assertEquals(sid, success!!.credentials.sessionID)
        assertArrayEquals(expectedToken, success.credentials.token)
        assertFalse("Token file must be deleted after reading", tokenFile(dir).exists())
        val ack = ackFile(dir)
        assertTrue("ACK file must exist", ack.isFile)
        assertEquals(sid + "\n", String(ack.readBytes(), Charsets.US_ASCII))
        assertEquals(17, ack.length().toInt())
        assertFalse("credentials.toString must not leak the token", success.credentials.toString().contains(tokenHex))
    }

    // 2
    @Test
    fun wrongSessionIdLengthIsRejectedWithoutAck() {
        for (bad in listOf("0123456789abcde", "0123456789abcdef0")) {
            val dir = dir()
            writeToken(dir, content(sessionID = bad))
            val result = SessionTokenFile.loadAndConfirm(dir)
            assertTrue("wrong sessionID length must be rejected", result is TokenFileResult.Failure)
            assertFalse("no ACK on parse failure", ackFile(dir).exists())
        }
    }

    // 3
    @Test
    fun wrongTokenLengthIsRejectedWithoutAck() {
        for (bad in listOf(tokenHex.dropLast(1), tokenHex + "0")) {
            val dir = dir()
            writeToken(dir, content(token = bad))
            val result = SessionTokenFile.loadAndConfirm(dir)
            assertTrue("wrong token length must be rejected", result is TokenFileResult.Failure)
            assertFalse(ackFile(dir).exists())
        }
    }

    // 4
    @Test
    fun nonHexCharactersAreRejectedWithoutAck() {
        val badTokens = listOf(
            tokenHex.replaceRange(0, 1, "G"), // not hex at all
            tokenHex.replaceRange(0, 1, "A"), // uppercase hex rejected (lowercase only)
            tokenHex.replaceRange(63, 64, "Z"),
        )
        for (bad in badTokens) {
            val dir = dir()
            writeToken(dir, content(token = bad))
            val result = SessionTokenFile.loadAndConfirm(dir)
            assertEquals(TokenFileResult.Failure.Reason.INVALID_FORMAT, failureReason(result))
            assertFalse(ackFile(dir).exists())
        }
        val upperSid = dir()
        writeToken(upperSid, content(sessionID = sid.uppercase()))
        assertEquals(TokenFileResult.Failure.Reason.INVALID_FORMAT,
            failureReason(SessionTokenFile.loadAndConfirm(upperSid)))
        assertFalse(ackFile(upperSid).exists())
    }

    // 5
    @Test
    fun emptyLineIsRejectedWithoutAck() {
        val dir = dir()
        writeToken(dir, ("\n" + tokenHex + "\n").toByteArray(Charsets.US_ASCII))
        assertEquals(TokenFileResult.Failure.Reason.INVALID_FORMAT,
            failureReason(SessionTokenFile.loadAndConfirm(dir)))
        assertFalse(ackFile(dir).exists())
    }

    // 6
    @Test
    fun extraLineIsRejectedWithoutAck() {
        val dir = dir()
        writeToken(dir, (sid + "\n" + tokenHex + "\nextra\n").toByteArray(Charsets.US_ASCII))
        // Any extra line grows the file past the strict 82-byte format and is rejected.
        assertTrue(SessionTokenFile.loadAndConfirm(dir) is TokenFileResult.Failure)
        assertFalse(ackFile(dir).exists())

        val overlong = dir()
        writeToken(overlong, ByteArray(83) { 'a'.code.toByte() })
        assertEquals(TokenFileResult.Failure.Reason.TOO_LARGE,
            failureReason(SessionTokenFile.loadAndConfirm(overlong)))
        assertFalse(ackFile(overlong).exists())
    }

    // 7
    @Test
    fun crlfLineEndingsAreRejectedByStrictLfFormat() {
        val dir = dir()
        writeToken(dir, (sid + "\r\n" + tokenHex + "\r\n").toByteArray(Charsets.US_ASCII))
        assertTrue("CRLF must be rejected under the strict LF format",
            SessionTokenFile.loadAndConfirm(dir) is TokenFileResult.Failure)
        assertFalse(ackFile(dir).exists())
    }

    // 10
    @Test
    fun ackWriteFailureDoesNotReportSuccess() {
        val dir = dir()
        writeToken(dir, content())
        // A directory at the ACK path makes the ACK write fail deterministically.
        assertTrue(File(dir, SessionTokenFile.ACK_FILE_NAME).mkdir())

        val result = SessionTokenFile.loadAndConfirm(dir)

        assertEquals(TokenFileResult.Failure.Reason.ACK_WRITE_FAILED, failureReason(result))
        assertFalse("Token file is still deleted before the ACK attempt", tokenFile(dir).exists())
    }

    // 11
    @Test
    fun parseFailureDoesNotCreateAck() {
        val dir = dir()
        writeToken(dir, content(token = "not-a-token"))
        val result = SessionTokenFile.loadAndConfirm(dir)
        assertEquals(TokenFileResult.Failure.Reason.INVALID_FORMAT, failureReason(result))
        assertFalse(ackFile(dir).exists())
        assertFalse(tokenFile(dir).exists())
    }

    // 12
    @Test
    fun intermediateBufferIsWipedOnSuccessAndFailure() {
        val rawOk = content()
        val parsed = SessionTokenFile.parseStrict(rawOk)
        assertNotNull(parsed)
        assertArrayEquals(expectedToken, parsed!!.token)
        assertArrayEquals("parser must wipe its input buffer", ByteArray(rawOk.size), rawOk)

        val rawBad = content(token = "z".repeat(64))
        assertNull(SessionTokenFile.parseStrict(rawBad))
        assertArrayEquals("parser must wipe its input buffer on failure", ByteArray(rawBad.size), rawBad)
    }

    @Test
    fun missingTokenFileFailsWithoutAck() {
        val dir = dir()
        assertEquals(TokenFileResult.Failure.Reason.MISSING,
            failureReason(SessionTokenFile.loadAndConfirm(dir)))
        assertFalse(ackFile(dir).exists())
    }

    @Test
    fun credentialsZeroizeClearsTokenBytes() {
        val raw = content()
        val creds = SessionTokenFile.parseStrict(raw)!!
        creds.zeroize()
        assertArrayEquals(ByteArray(32), creds.token)
    }
}
