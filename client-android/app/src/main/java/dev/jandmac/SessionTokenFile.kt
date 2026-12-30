package dev.jandmac

import android.content.Context
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption

/**
 * Verified credentials loaded from the GUI-delivered Token file.
 *
 * `token` is a 32-byte secret: never log it, never render it into a String, and call [zeroize]
 * as soon as the credential lifecycle ends (written ACK failure, Activity destroy, or after the
 * AUTH exchange lands in M5-007D-02B).
 */
class SessionCredentials(val sessionID: String, val token: ByteArray) {
    @Synchronized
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

    /**
     * Fixed temporary ACK name in the same directory as the final ACK. It never contains the
     * Token or any secret. The final ACK only appears through an atomic same-directory rename
     * after the temporary file has been fully written, flushed and fsynced.
     */
    const val ACK_TEMP_FILE_NAME = ".jandmac-session.ack.tmp"

    /** Fixed temp name for the retry-exhausted notification (same directory as the final file). */
    const val RETRY_EXHAUSTED_TEMP_FILE_NAME = ".jandmac-session.retry-exhausted.tmp"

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

        // Atomic ACK publication: write/sync a same-directory temp file, then rename it onto the
        // final ACK path so the 250 ms GUI poll can never observe an empty or partial ACK.
        if (!writeAckAtomically(directory, credentials.sessionID)) {
            credentials.zeroize()
            return failure(TokenFileResult.Failure.Reason.ACK_WRITE_FAILED)
        }
        return TokenFileResult.Success(credentials)
    }

    /**
     * Publishes the ACK (`sessionID + "\n"`) atomically inside [directory]:
     *   1. write the complete payload to the fixed temp file (same directory/filesystem),
     *   2. flush + fsync and close it,
     *   3. atomically rename temp -> final ACK (POSIX rename replaces the target in place).
     * Never exposes a partial final ACK. On any failure the temp file is removed and `false` is
     * returned; the caller zeroes the credentials. `rename` is injectable for deterministic tests.
     */
    internal fun writeAckAtomically(
        directory: File,
        sessionID: String,
        rename: (File, File) -> Unit = ::atomicReplace,
    ): Boolean {
        val ackBytes = (sessionID + "\n").toByteArray(Charsets.US_ASCII)
        return writeFixedFileAtomically(
            directory, ACK_TEMP_FILE_NAME, ACK_FILE_NAME, ackBytes, rename,
        )
    }

    /**
     * Publishes the `retry-exhausted` notification atomically:
     * `sessionID + "\n"` (strictly 17 bytes, never contains the Token) in
     * [RETRY_EXHAUSTED_FILE_NAME]. Uses a same-directory temp file, flush + fsync and an atomic
     * rename; on any failure the temp file is removed and `false` is returned. An invalid
     * sessionID is rejected before touching the filesystem.
     */
    fun writeRetryExhausted(
        directory: File,
        sessionID: String,
        rename: (File, File) -> Unit = ::atomicReplace,
    ): Boolean {
        if (!isValidSessionID(sessionID)) return false
        val bytes = (sessionID + "\n").toByteArray(Charsets.US_ASCII)
        return writeFixedFileAtomically(
            directory, RETRY_EXHAUSTED_TEMP_FILE_NAME, RETRY_EXHAUSTED_FILE_NAME, bytes, rename,
        )
    }

    /** True only for a 16-character lowercase hexadecimal sessionID. */
    fun isValidSessionID(sessionID: String): Boolean {
        if (sessionID.length != SESSION_ID_LENGTH) return false
        for (c in sessionID) {
            if (c !in '0'..'9' && c !in 'a'..'f') return false
        }
        return true
    }

    /**
     * Shared atomic fixed-content publication: write complete [bytes] to the same-directory temp
     * file, flush + fsync, then atomically rename onto the final name. The bytes buffer is wiped
     * in every outcome; a failed publish removes any temp file and returns false.
     */
    private fun writeFixedFileAtomically(
        directory: File,
        tempName: String,
        finalName: String,
        bytes: ByteArray,
        rename: (File, File) -> Unit,
    ): Boolean {
        val tempFile = File(directory, tempName)
        val finalFile = File(directory, finalName)
        var published = false
        try {
            // Remove a stale temp file from an interrupted previous attempt, if any.
            if (tempFile.exists() && !tempFile.delete()) return false
            FileOutputStream(tempFile, false).use { out ->
                out.write(bytes)
                out.flush()
                out.fd.sync()
            }
            rename(tempFile, finalFile)
            published = true
            return true
        } catch (e: IOException) {
            return false
        } catch (e: RuntimeException) {
            return false
        } finally {
            bytes.fill(0)
            if (!published && tempFile.exists()) {
                tempFile.delete()
            }
        }
    }

    /**
     * Same-directory atomic replace. `rename(2)` on Android/Linux atomically replaces an existing
     * target file within one filesystem; temp and target always live in the same directory, so
     * cross-filesystem rename is never attempted. Throws if the target cannot be replaced.
     */
    internal fun atomicReplace(source: File, target: File) {
        Files.move(
            source.toPath(),
            target.toPath(),
            StandardCopyOption.ATOMIC_MOVE,
            StandardCopyOption.REPLACE_EXISTING,
        )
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
