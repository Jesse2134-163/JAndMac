package dev.jandmac

import android.content.Context
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException

/**
 * Verified credentials loaded from the GUI-delivered Token file.
 *
 * `token` is a 32-byte secret: never log it, never render it into a String, and call [zeroize]
 * as soon as the credential lifecycle ends (written ACK failure, Activity destroy, or after the
 * AUTH exchange lands in M5-007D-02B).
 */
class SessionCredentials(val sessionID: String, val token: ByteArray) {
    fun zeroize() {
        token.fill(0)
    }

    override fun toString(): String = "SessionCredentials(sessionID=$sessionID, token=<redacted>)"
}

sealed class TokenFileResult {
    class Success(val credentials: SessionCredentials) : TokenFileResult()

    class Failure(val reason: Reason) : TokenFileResult() {
        enum class Reason {
            NO_DIRECTORY,
            MISSING,
            READ_FAILED,
            TOO_LARGE,
            INVALID_FORMAT,
            DELETE_FAILED,
            ACK_WRITE_FAILED,
        }
    }
}

/**
 * One-shot handoff of the GUI-delivered Token file (M5-007D-02A).
 *
 * File format (strict, LF-only, exactly 82 bytes):
 *   line 1: 16 lowercase hex sessionID + '\n'
 *   line 2: 64 lowercase hex Token + '\n'
 *
 * Ordering guarantees: parse -> immediately delete Token file -> write ACK (`sessionID + "\n"`).
 * The ACK is only written after the Token file has been read, validated and deleted and a valid
 * in-memory Token copy exists. Any failure leaves no ACK and zeroes the token material.
 */
object SessionTokenFile {
    const val TOKEN_FILE_NAME = ".jandmac-session"
    const val ACK_FILE_NAME = ".jandmac-session.ack"
    const val RETRY_EXHAUSTED_FILE_NAME = ".jandmac-session.retry-exhausted"

    const val SESSION_ID_LENGTH = 16
    const val TOKEN_HEX_LENGTH = 64
    const val TOKEN_BYTES = 32
    const val TOKEN_FILE_LENGTH = SESSION_ID_LENGTH + 1 + TOKEN_HEX_LENGTH + 1 // 82

    /** Reads the Token file from the app-specific external directory. */
    fun loadFrom(context: Context): TokenFileResult {
        val dir = context.getExternalFilesDir(null)
            ?: return failure(TokenFileResult.Failure.Reason.NO_DIRECTORY)
        return loadAndConfirm(dir)
    }

    /** Core directory-based implementation (JVM-testable, no Android framework calls). */
    fun loadAndConfirm(directory: File): TokenFileResult {
        if (!directory.isDirectory) return failure(TokenFileResult.Failure.Reason.MISSING)
        val tokenFile = File(directory, TOKEN_FILE_NAME)
        val ackFile = File(directory, ACK_FILE_NAME)
        if (!tokenFile.isFile) return failure(TokenFileResult.Failure.Reason.MISSING)

        // Hard cap: never read more than 83 bytes so a corrupt/huge file cannot exhaust memory.
        val raw = ByteArray(TOKEN_FILE_LENGTH + 1)
        var count = 0
        val readOk = try {
            FileInputStream(tokenFile).use { input ->
                while (count < raw.size) {
                    val n = input.read(raw, count, raw.size - count)
                    if (n < 0) break
                    count += n
                }
            }
            true
        } catch (e: IOException) {
            false
        }
        if (!readOk) {
            raw.fill(0)
            tokenFile.delete()
            return failure(TokenFileResult.Failure.Reason.READ_FAILED)
        }
        if (count > TOKEN_FILE_LENGTH) {
            raw.fill(0)
            tokenFile.delete()
            return failure(TokenFileResult.Failure.Reason.TOO_LARGE)
        }

        val credentials = parseStrict(raw, count)
        raw.fill(0)
        if (credentials == null) {
            // Invalid content is never acknowledged and never handed on.
            tokenFile.delete()
            return failure(TokenFileResult.Failure.Reason.INVALID_FORMAT)
        }

        // Delete the on-device Token file immediately; ACK is only valid once deletion succeeded.
        if (tokenFile.exists() && !tokenFile.delete()) {
            credentials.zeroize()
            return failure(TokenFileResult.Failure.Reason.DELETE_FAILED)
        }
        if (tokenFile.exists()) {
            credentials.zeroize()
            return failure(TokenFileResult.Failure.Reason.DELETE_FAILED)
        }

        val ackBytes = (credentials.sessionID + "\n").toByteArray(Charsets.US_ASCII)
        val ackOk = try {
            FileOutputStream(ackFile, false).use { out ->
                out.write(ackBytes)
                out.flush()
                out.fd.sync()
            }
            true
        } catch (e: IOException) {
            false
        } finally {
            ackBytes.fill(0)
        }
        if (!ackOk) {
            credentials.zeroize()
            ackFile.delete()
            return failure(TokenFileResult.Failure.Reason.ACK_WRITE_FAILED)
        }
        return TokenFileResult.Success(credentials)
    }

    /**
     * Strictly parses the two-line Token file in place and wipes `raw` before returning on both
     * success and failure. Exact format: sessionID(16 lowercase hex) + '\n' +
     * token(64 lowercase hex) + '\n'. CRLF, uppercase hex, empty lines, wrong lengths and extra
     * lines are all rejected.
     */
    internal fun parseStrict(raw: ByteArray, length: Int = raw.size): SessionCredentials? {
        try {
            if (length != TOKEN_FILE_LENGTH) return null
            if (raw[SESSION_ID_LENGTH] != '\n'.code.toByte()) return null
            if (raw[TOKEN_FILE_LENGTH - 1] != '\n'.code.toByte()) return null
            for (i in 0 until SESSION_ID_LENGTH) {
                if (hexValue(raw[i]) < 0) return null
            }
            val tokenStart = SESSION_ID_LENGTH + 1
            for (i in 0 until TOKEN_HEX_LENGTH) {
                if (hexValue(raw[tokenStart + i]) < 0) return null
            }
            val sessionID = String(raw, 0, SESSION_ID_LENGTH, Charsets.US_ASCII)
            val token = ByteArray(TOKEN_BYTES)
            for (i in 0 until TOKEN_BYTES) {
                val hi = hexValue(raw[tokenStart + i * 2])
                val lo = hexValue(raw[tokenStart + i * 2 + 1])
                token[i] = ((hi shl 4) or lo).toByte()
            }
            return SessionCredentials(sessionID, token)
        } finally {
            raw.fill(0)
        }
    }

    private fun hexValue(b: Byte): Int {
        val c = b.toInt() and 0xFF
        return when (c) {
            in '0'.code..'9'.code -> c - '0'.code
            in 'a'.code..'f'.code -> c - 'a'.code + 10
            else -> -1
        }
    }

    private fun failure(reason: TokenFileResult.Failure.Reason) = TokenFileResult.Failure(reason)
}
