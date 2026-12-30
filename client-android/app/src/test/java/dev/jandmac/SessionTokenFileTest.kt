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
import java.io.IOException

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
    private fun ackTempFile(dir: File) = File(dir, SessionTokenFile.ACK_TEMP_FILE_NAME)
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
        assertFalse("temporary ACK file must not remain after success", ackTempFile(dir).exists())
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
        assertFalse("temporary ACK must be cleaned up when the rename fails", ackTempFile(dir).exists())
        assertTrue("the un-renameable target directory is left untouched", ackFile(dir).isDirectory)
    }

    // ACK atomic publication: the final ACK does not exist until the complete temp file has been
    // written/flushed/fsynced and renamed; no temp file is left afterwards.
    @Test
    fun ackIsPublishedAtomicallyOnlyAfterCompleteTempWrite() {
        val dir = dir()
        writeToken(dir, content())
        var observedTempContent: String? = null
        var tempExistedAtRename = false
        var finalExistedBeforeRename = true
        var observedTempName: String? = null
        var observedFinalName: String? = null

        val ok = SessionTokenFile.writeAckAtomically(dir, sid) { src, dst ->
            observedTempName = src.name
            observedFinalName = dst.name
            tempExistedAtRename = src.isFile
            finalExistedBeforeRename = dst.exists()
            observedTempContent = String(src.readBytes(), Charsets.US_ASCII)
            SessionTokenFile.atomicReplace(src, dst)
        }

        assertTrue("atomic ACK publish must succeed", ok)
        assertEquals(SessionTokenFile.ACK_TEMP_FILE_NAME, observedTempName)
        assertEquals(SessionTokenFile.ACK_FILE_NAME, observedFinalName)
        assertTrue("temp file must exist complete before rename", tempExistedAtRename)
        assertFalse("final ACK must not exist before the atomic rename", finalExistedBeforeRename)
        assertEquals("temp ACK must contain only sessionID + LF", sid + "\n", observedTempContent)
        assertEquals(17, observedTempContent!!.toByteArray(Charsets.US_ASCII).size)
        assertTrue("final ACK exists after rename", ackFile(dir).isFile)
        assertEquals(sid + "\n", String(ackFile(dir).readBytes(), Charsets.US_ASCII))
        assertFalse("no temp ACK may be left behind", ackTempFile(dir).exists())
    }

    // rename failure must not report success, must leave no temp ACK and no final ACK.
    @Test
    fun renameFailureDoesNotReportSuccessAndCleansTemporaryAck() {
        val dir = dir()
        writeToken(dir, content())
        val ok = SessionTokenFile.writeAckAtomically(dir, sid) { _, _ ->
            throw IOException("simulated rename failure")
        }
        assertFalse("rename failure must not report success", ok)
        assertFalse("temporary ACK must be cleaned up after rename failure", ackTempFile(dir).exists())
        assertFalse("final ACK must not exist after rename failure", ackFile(dir).exists())

        // Full loadAndConfirm path: directory at the final ACK path makes rename(2) fail.
        val blocked = this.dir()
        writeToken(blocked, content())
        assertTrue(File(blocked, SessionTokenFile.ACK_FILE_NAME).mkdir())
        val result = SessionTokenFile.loadAndConfirm(blocked)
        assertEquals(TokenFileResult.Failure.Reason.ACK_WRITE_FAILED, failureReason(result))
        assertFalse("temporary ACK must not remain after failed rename", ackTempFile(blocked).exists())
        assertFalse("final ACK must not be a file after failed rename", ackFile(blocked).isFile)
        assertFalse("Token file is deleted before ACK publish", tokenFile(blocked).exists())
    }

    // A stale temp ACK from an interrupted attempt is removed/overwritten and never published.
    @Test
    fun staleTemporaryAckIsReplacedAndFinalAckContainsOnlySessionIdAndLf() {
        val dir = dir()
        writeToken(dir, content())
        ackTempFile(dir).writeBytes("half-written".toByteArray(Charsets.US_ASCII))
        val result = SessionTokenFile.loadAndConfirm(dir)
        assertTrue(result is TokenFileResult.Success)
        val ack = ackFile(dir)
        assertTrue(ack.isFile)
        assertEquals(sid + "\n", String(ack.readBytes(), Charsets.US_ASCII))
        assertEquals(17, ack.length().toInt())
        assertFalse("stale temp ACK must not remain", ackTempFile(dir).exists())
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

    // --- M5-007D-02B-02: retry-exhausted notification ---

    private fun retryFile(dir: File) = File(dir, SessionTokenFile.RETRY_EXHAUSTED_FILE_NAME)
    private fun retryTempFile(dir: File) = File(dir, SessionTokenFile.RETRY_EXHAUSTED_TEMP_FILE_NAME)

    // 27, 28, 29
    @Test
    fun retryExhaustedContainsStrictlySessionIdAndLfWithoutToken() {
        val dir = dir()
        assertTrue("writeRetryExhausted must succeed", SessionTokenFile.writeRetryExhausted(dir, sid))

        val file = retryFile(dir)
        assertTrue("retry-exhausted file must exist", file.isFile)
        val bytes = file.readBytes()
        assertEquals("content must be strictly sessionID + LF", sid + "\n", String(bytes, Charsets.US_ASCII))
        assertEquals("content length must be strictly 17 bytes", 17, bytes.size)
        assertEquals(17L, file.length())
        assertEquals('\n'.code.toByte(), bytes.last())
        val text = String(bytes, Charsets.US_ASCII)
        assertFalse("notification must never contain the Token hex", text.contains(tokenHex))
        assertFalse("temporary file must not remain", retryTempFile(dir).exists())
    }

    // 30
    @Test
    fun retryExhaustedIsPublishedAtomicallyOnlyAfterCompleteTempWrite() {
        val dir = dir()
        var tempName: String? = null
        var finalName: String? = null
        var tempContentAtRename: String? = null
        var tempExistedAtRename = false
        var finalExistedBeforeRename = true

        val ok = SessionTokenFile.writeRetryExhausted(dir, sid) { src, dst ->
            tempName = src.name
            finalName = dst.name
            tempExistedAtRename = src.isFile
            finalExistedBeforeRename = dst.exists()
            tempContentAtRename = String(src.readBytes(), Charsets.US_ASCII)
            SessionTokenFile.atomicReplace(src, dst)
        }

        assertTrue(ok)
        assertEquals(SessionTokenFile.RETRY_EXHAUSTED_TEMP_FILE_NAME, tempName)
        assertEquals(SessionTokenFile.RETRY_EXHAUSTED_FILE_NAME, finalName)
        assertTrue("temp file must be complete before rename", tempExistedAtRename)
        assertFalse("final notification must not exist before the atomic rename", finalExistedBeforeRename)
        assertEquals(sid + "\n", tempContentAtRename)
        assertEquals(17, tempContentAtRename!!.toByteArray(Charsets.US_ASCII).size)
        assertFalse("temp file must not remain after publish", retryTempFile(dir).exists())
        assertTrue(retryFile(dir).isFile)
    }

    // 31
    @Test
    fun retryExhaustedWriteFailureDoesNotReportSuccessOrLeaveTempFile() {
        val dir = dir()
        // A read-only directory makes creating the temp file fail deterministically.
        assertTrue(dir.setWritable(false))
        try {
            val ok = SessionTokenFile.writeRetryExhausted(dir, sid)
            assertFalse("write failure must not report success", ok)
            assertFalse("final notification must not exist on write failure", retryFile(dir).exists())
            assertFalse("temporary file must not remain after write failure", retryTempFile(dir).exists())
        } finally {
            dir.setWritable(true)
        }
    }

    // 32
    @Test
    fun retryExhaustedRenameFailureCleansTempFileAndDoesNotReportSuccess() {
        val dir = dir()
        val ok = SessionTokenFile.writeRetryExhausted(dir, sid) { _, _ ->
            throw IOException("simulated rename failure")
        }
        assertFalse("rename failure must not report success", ok)
        assertFalse("temporary file must be cleaned after rename failure", retryTempFile(dir).exists())
        assertFalse("final notification must not exist after rename failure", retryFile(dir).exists())

        val blocked = this.dir()
        assertTrue(File(blocked, SessionTokenFile.RETRY_EXHAUSTED_FILE_NAME).mkdir())
        assertFalse(SessionTokenFile.writeRetryExhausted(blocked, sid))
        assertFalse(retryTempFile(blocked).exists())
        assertFalse(retryFile(blocked).isFile)
    }

    // 33
    @Test
    fun invalidSessionIdIsRejectedByWriteRetryExhausted() {
        val bad = listOf(
            "",
            "0123456789abcde",
            "0123456789abcdef0",
            "0123456789ABCDEF",
            "0123456789abcdeg",
            "0123456789abcde\n",
        )
        for (sid in bad) {
            val dir = dir()
            assertFalse("sessionID '$sid' must be rejected", SessionTokenFile.writeRetryExhausted(dir, sid))
            assertFalse("no final file for invalid sessionID", retryFile(dir).exists())
            assertFalse("no temp file for invalid sessionID", retryTempFile(dir).exists())
        }
        assertFalse(SessionTokenFile.isValidSessionID("0123456789ABCDEF"))
        assertFalse(SessionTokenFile.isValidSessionID("0123456789abcde"))
        assertTrue(SessionTokenFile.isValidSessionID(sid))
    }

    @Test
    fun staleTemporaryRetryExhaustedIsReplaced() {
        val dir = dir()
        retryTempFile(dir).writeBytes("half-written".toByteArray(Charsets.US_ASCII))
        assertTrue(SessionTokenFile.writeRetryExhausted(dir, sid))
        assertEquals(sid + "\n", String(retryFile(dir).readBytes(), Charsets.US_ASCII))
        assertEquals(17, retryFile(dir).length().toInt())
        assertFalse(retryTempFile(dir).exists())
    }
}
