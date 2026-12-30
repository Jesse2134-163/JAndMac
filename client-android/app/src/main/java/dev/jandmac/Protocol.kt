package dev.jandmac

import java.nio.ByteBuffer

/** Wire protocol v3: [u8 type][u32 length][payload], big-endian.
 *  V1 official baseline: Host v3 <-> Android v3 only; no unauthenticated legacy channel. */
object Protocol {
    const val VERSION = 3
    const val DEFAULT_PORT = 27183
    const val MAX_MESSAGE = 16 * 1024 * 1024
    const val TAG = "JAndMac"

    // HELLO capability bits
    const val CAP_CURSOR_OVERLAY = 1

    // phone → Mac
    const val HELLO = 0x01
    const val RESIZE = 0x02
    const val TOUCH = 0x03
    const val KEYFRAME_REQUEST = 0x04
    const val PING = 0x05
    const val AUTH = 0x06
    const val ERROR_FROM_CLIENT = 0x07

    // Mac → phone
    const val CONFIG = 0x81
    const val FRAME = 0x82
    const val ERROR_TO_CLIENT = 0x83
    const val PONG = 0x85
    const val BYE = 0x86
    const val CURSOR = 0x87

    const val CODEC_H264 = 1
    const val CODEC_HEVC = 2

    const val AUTH_METHOD_BEARER = 1
    const val TOKEN_LENGTH = 32
    const val AUTH_PAYLOAD_LENGTH = 3 + TOKEN_LENGTH // 35; complete AUTH = 40 bytes
    const val ERROR_HEADER_LENGTH = 4
    const val MAX_ERROR_MESSAGE_LENGTH = 512

    /** Frozen V1 error codes (docs/PROTOCOL.md §5.11). Do not renumber or invent codes. */
    object ErrorCode {
        const val AUTH_REQUIRED = 0x0001
        const val AUTH_FAILED = 0x0002
        const val AUTH_TIMEOUT = 0x0003
        const val AUTH_IN_PROGRESS = 0x0004
        const val UNSUPPORTED_VERSION = 0x0010
        const val MALFORMED_MESSAGE = 0x0011
        const val UNEXPECTED_MESSAGE = 0x0012
        const val MESSAGE_TOO_LARGE = 0x0013
        const val DECODER_CONFIGURE_FAILED = 0x0020
        const val DECODER_RUNTIME_FAILED = 0x0021
        const val ENCODER_INIT_FAILED = 0x0030
        const val ENCODER_RUNTIME_FAILED = 0x0031
        const val CAPTURE_FAILED = 0x0040
        const val DISPLAY_TERMINATED = 0x0041
        const val INTERNAL_ERROR = 0x0050

        fun validForHostToClient(code: Int) = when (code) {
            AUTH_REQUIRED, AUTH_FAILED, AUTH_TIMEOUT, AUTH_IN_PROGRESS, UNSUPPORTED_VERSION,
            MALFORMED_MESSAGE, UNEXPECTED_MESSAGE, MESSAGE_TOO_LARGE,
            ENCODER_INIT_FAILED, ENCODER_RUNTIME_FAILED, CAPTURE_FAILED, DISPLAY_TERMINATED,
            INTERNAL_ERROR -> true
            else -> false
        }

        fun validForClientToHost(code: Int) = when (code) {
            MALFORMED_MESSAGE, MESSAGE_TOO_LARGE, DECODER_CONFIGURE_FAILED,
            DECODER_RUNTIME_FAILED, INTERNAL_ERROR -> true
            else -> false
        }
    }

    fun encodeMessage(type: Int, payload: ByteArray = ByteArray(0)): ByteArray {
        require(payload.size <= MAX_MESSAGE) { "payload exceeds 16 MiB" }
        return message(type, payload.size) { it.put(payload) }
    }

    private fun message(type: Int, payloadSize: Int, fill: (ByteBuffer) -> Unit): ByteArray {
        val b = ByteBuffer.allocate(5 + payloadSize) // ByteBuffer is big-endian by default
        b.put(type.toByte()).putInt(payloadSize)
        fill(b)
        return b.array()
    }

    fun hello(width: Int, height: Int, dpi: Int, maxFps: Int, codecMask: Int) = message(HELLO, 11) {
        it.putShort(VERSION.toShort()).putShort(width.toShort()).putShort(height.toShort()).putShort(dpi.toShort())
        it.put(maxFps.toByte()).put(codecMask.toByte()).put(CAP_CURSOR_OVERLAY.toByte())
    }

    fun resize(width: Int, height: Int, dpi: Int) = message(RESIZE, 6) {
        it.putShort(width.toShort()).putShort(height.toShort()).putShort(dpi.toShort())
    }

    fun touch(action: Int, pointerId: Int, pointerCount: Int, x: Int, y: Int) = message(TOUCH, 7) {
        it.put(action.toByte()).put(pointerId.toByte()).put(pointerCount.toByte())
        it.putShort(x.toShort()).putShort(y.toShort())
    }

    fun keyframeRequest() = message(KEYFRAME_REQUEST, 0) {}

    fun ping(monotonicMicros: Long) = message(PING, 8) { it.putLong(monotonicMicros) }

    /** Encodes a complete 40-byte AUTH message (5-byte header + 35-byte payload). */
    fun auth(token: ByteArray): ByteArray {
        require(token.size == TOKEN_LENGTH) { "AUTH token must be $TOKEN_LENGTH bytes" }
        return message(AUTH, AUTH_PAYLOAD_LENGTH) {
            it.put(AUTH_METHOD_BEARER.toByte()).putShort(TOKEN_LENGTH.toShort()).put(token)
        }
    }

    /** Encodes a complete ERROR message. Callers must never put tokens or sensitive content in `text`. */
    fun error(type: Int, code: Int, text: String = ""): ByteArray {
        require(type == ERROR_FROM_CLIENT || type == ERROR_TO_CLIENT) { "ERROR type/direction mismatch" }
        require(if (type == ERROR_TO_CLIENT) ErrorCode.validForHostToClient(code) else ErrorCode.validForClientToHost(code)) {
            "ERROR code/direction mismatch"
        }
        val utf8 = text.toByteArray(Charsets.UTF_8)
        require(utf8.size <= MAX_ERROR_MESSAGE_LENGTH) { "ERROR message too long" }
        return message(type, ERROR_HEADER_LENGTH + utf8.size) {
            it.putShort(code.toShort()).putShort(utf8.size.toShort()).put(utf8)
        }
    }
}

/** Thrown by strict protocol parsing; `code` is a frozen Protocol.ErrorCode value. */
class ProtocolException(val code: Int, message: String) : Exception(message)

data class AuthPayload(val method: Int, val tokenLength: Int, val token: ByteArray)

data class ErrorPayload(val code: Int, val message: String)

/** Reads big-endian fields from a payload with strict bounds checks. */
class PayloadReader(private val data: ByteArray) {
    private var pos = 0
    val remaining: Int get() = data.size - pos

    private fun malformed(what: String) = ProtocolException(Protocol.ErrorCode.MALFORMED_MESSAGE, "malformed $what")
    private fun short(what: String) = ProtocolException(Protocol.ErrorCode.MALFORMED_MESSAGE, "payload too short for $what")

    fun u8(): Int {
        if (pos >= data.size) throw short("u8")
        return data[pos++].toInt() and 0xFF
    }
    fun u16(): Int = (u8() shl 8) or u8()
    fun u32(): Long = (u8().toLong() shl 24) or (u8().toLong() shl 16) or (u8().toLong() shl 8) or u8().toLong()
    fun u64(): Long {
        var v = 0L
        repeat(8) { v = (v shl 8) or u8().toLong() }
        return v
    }
    fun bytes(count: Int): ByteArray {
        if (count < 0 || remaining < count) throw short("$count bytes")
        val out = data.copyOfRange(pos, pos + count)
        pos += count
        return out
    }
    fun requireExactLength(expected: Int, what: String) {
        if (data.size != expected) throw malformed("$what length ${data.size}, expected $expected")
    }
    fun requireMinLength(minimum: Int, what: String) {
        if (data.size < minimum) throw malformed("$what length ${data.size}, minimum $minimum")
    }
    fun requireEmpty() {
        if (remaining != 0) throw malformed("trailing bytes ($remaining)")
    }
    fun require(condition: Boolean, what: String) {
        if (!condition) throw malformed(what)
    }
}

/** Parses a 35-byte AUTH payload; rejects any deviation as MALFORMED_MESSAGE. */
fun parseAuth(payload: ByteArray): AuthPayload {
    if (payload.size != Protocol.AUTH_PAYLOAD_LENGTH) {
        throw ProtocolException(Protocol.ErrorCode.MALFORMED_MESSAGE,
            "AUTH length ${payload.size}, expected ${Protocol.AUTH_PAYLOAD_LENGTH}")
    }
    val r = PayloadReader(payload)
    val method = r.u8()
    val tokenLength = r.u16()
    if (method != Protocol.AUTH_METHOD_BEARER || tokenLength != Protocol.TOKEN_LENGTH) {
        throw ProtocolException(Protocol.ErrorCode.MALFORMED_MESSAGE, "AUTH method/tokenLength invalid")
    }
    val token = r.bytes(Protocol.TOKEN_LENGTH)
    r.requireEmpty()
    return AuthPayload(method, tokenLength, token)
}

/** Parses a 4+M byte ERROR payload for the given direction (0x07 A->H, 0x83 H->A). */
fun parseError(type: Int, payload: ByteArray): ErrorPayload {
    if (type != Protocol.ERROR_FROM_CLIENT && type != Protocol.ERROR_TO_CLIENT) {
        throw ProtocolException(Protocol.ErrorCode.MALFORMED_MESSAGE, "not an ERROR type")
    }
    val r = PayloadReader(payload)
    r.requireMinLength(Protocol.ERROR_HEADER_LENGTH, "ERROR")
    val code = r.u16()
    val messageLength = r.u16()
    if (messageLength > Protocol.MAX_ERROR_MESSAGE_LENGTH || messageLength != r.remaining) {
        throw ProtocolException(Protocol.ErrorCode.MALFORMED_MESSAGE, "ERROR messageLength mismatch")
    }
    val valid = if (type == Protocol.ERROR_TO_CLIENT) Protocol.ErrorCode.validForHostToClient(code)
                else Protocol.ErrorCode.validForClientToHost(code)
    if (!valid) {
        throw ProtocolException(Protocol.ErrorCode.MALFORMED_MESSAGE, "ERROR code/direction invalid")
    }
    val bytes = r.bytes(messageLength)
    val decoder = Charsets.UTF_8.newDecoder()
        .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
        .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT)
    val text = try {
        decoder.decode(java.nio.ByteBuffer.wrap(bytes)).toString()
    } catch (e: java.nio.charset.CharacterCodingException) {
        throw ProtocolException(Protocol.ErrorCode.MALFORMED_MESSAGE, "ERROR message is not valid UTF-8")
    }
    r.requireEmpty()
    return ErrorPayload(code, text)
}

sealed class ClientMessage {
    data class HelloMessage(val version: Int, val width: Int, val height: Int, val dpi: Int,
                            val maxFps: Int, val codecMask: Int, val capabilities: Int) : ClientMessage()
    data class ResizeMessage(val width: Int, val height: Int, val dpi: Int) : ClientMessage()
    data class TouchMessage(val action: Int, val pointerId: Int, val pointerCount: Int,
                            val x: Int, val y: Int) : ClientMessage()
    object KeyframeRequestMessage : ClientMessage()
    data class PingMessage(val monotonicMicros: Long) : ClientMessage()
    data class AuthMessage(val payload: AuthPayload) : ClientMessage()
    data class ErrorMessage(val payload: ErrorPayload) : ClientMessage()
}

data class ConfigMessage(val codec: Int, val width: Int, val height: Int, val fps: Int,
                         val displayWidthPt: Int, val displayHeightPt: Int,
                         val parameterSets: ByteArray) {
    val config: StreamConfig
        get() = StreamConfig(codec, width, height, fps, displayWidthPt, displayHeightPt, parameterSets)
}

data class FrameMessage(val keyframe: Boolean, val ptsMicros: Long, val accessUnit: ByteArray)

sealed class HostMessage {
    data class Config(val message: ConfigMessage) : HostMessage()
    data class Frame(val message: FrameMessage) : HostMessage()
    data class Pong(val echoed: Long) : HostMessage()
    object Bye : HostMessage()
    data class Cursor(val state: CursorState) : HostMessage()
    data class Error(val payload: ErrorPayload) : HostMessage()
}

/** True when Annex B bytes begin with a 3- or 4-byte start code. */
fun hasAnnexBStartCode(bytes: ByteArray): Boolean {
    if (bytes.size < 3) return false
    if (bytes[0] == 0.toByte() && bytes[1] == 0.toByte() && bytes[2] == 1.toByte()) return true
    return bytes.size >= 4 && bytes[0] == 0.toByte() && bytes[1] == 0.toByte() &&
        bytes[2] == 0.toByte() && bytes[3] == 1.toByte()
}

/** Strict v3 parsing of client-to-host messages (pure, network-independent). */
fun parseClientMessage(type: Int, payload: ByteArray): ClientMessage {
    val r = PayloadReader(payload)
    return when (type) {
        Protocol.HELLO -> {
            r.requireMinLength(2, "HELLO")
            val version = r.u16()
            if (version != Protocol.VERSION) {
                throw ProtocolException(Protocol.ErrorCode.UNSUPPORTED_VERSION, "unsupported HELLO version $version")
            }
            r.requireExactLength(11, "HELLO")
            val w = r.u16(); val h = r.u16(); val dpi = r.u16()
            val maxFps = r.u8(); val codecMask = r.u8(); val capabilities = r.u8()
            r.require(w in 64..8192, "HELLO.width out of range")
            r.require(h in 64..8192, "HELLO.height out of range")
            r.require(dpi in 72..1000, "HELLO.dpi out of range")
            r.require(maxFps in 1..240, "HELLO.maxFps out of range")
            r.require(codecMask in 1..3, "HELLO.codecMask invalid")
            r.require(capabilities == 0 || capabilities == 1, "HELLO.capabilities invalid")
            r.requireEmpty()
            ClientMessage.HelloMessage(version, w, h, dpi, maxFps, codecMask, capabilities)
        }
        Protocol.RESIZE -> {
            r.requireExactLength(6, "RESIZE")
            val w = r.u16(); val h = r.u16(); val dpi = r.u16()
            r.require(w in 64..8192, "RESIZE.width out of range")
            r.require(h in 64..8192, "RESIZE.height out of range")
            r.require(dpi in 72..1000, "RESIZE.dpi out of range")
            r.requireEmpty()
            ClientMessage.ResizeMessage(w, h, dpi)
        }
        Protocol.TOUCH -> {
            r.requireExactLength(7, "TOUCH")
            val action = r.u8(); val pointerId = r.u8(); val pointerCount = r.u8()
            val x = r.u16(); val y = r.u16()
            r.require(action in 0..3, "TOUCH.action out of range")
            r.require(pointerId in 0..31, "TOUCH.pointerId out of range")
            r.require(pointerCount in 1..10, "TOUCH.pointerCount out of range")
            r.requireEmpty()
            ClientMessage.TouchMessage(action, pointerId, pointerCount, x, y)
        }
        Protocol.KEYFRAME_REQUEST -> {
            r.requireExactLength(0, "KEYFRAME_REQUEST")
            ClientMessage.KeyframeRequestMessage
        }
        Protocol.PING -> {
            r.requireExactLength(8, "PING")
            ClientMessage.PingMessage(r.u64())
        }
        Protocol.AUTH -> ClientMessage.AuthMessage(parseAuth(payload))
        Protocol.ERROR_FROM_CLIENT -> ClientMessage.ErrorMessage(parseError(type, payload))
        else -> throw ProtocolException(Protocol.ErrorCode.MALFORMED_MESSAGE, "unknown message type 0x${"%02X".format(type)}")
    }
}

/** Strict v3 parsing of host-to-client messages (pure, network-independent). */
fun parseHostMessage(type: Int, payload: ByteArray): HostMessage {
    val r = PayloadReader(payload)
    return when (type) {
        Protocol.CONFIG -> {
            r.requireMinLength(11, "CONFIG")
            val codec = r.u8()
            val w = r.u16(); val h = r.u16(); val fps = r.u8()
            val ptW = r.u16(); val ptH = r.u16()
            r.require(codec == 1 || codec == 2, "CONFIG.codec invalid")
            r.require(w in 64..8192, "CONFIG.width out of range")
            r.require(h in 64..8192, "CONFIG.height out of range")
            r.require(fps in 1..240, "CONFIG.fps out of range")
            r.require(ptW in 0..8192, "CONFIG.displayWidthPt out of range")
            r.require(ptH in 0..8192, "CONFIG.displayHeightPt out of range")
            val parameterSets = r.bytes(r.remaining)
            r.require(parameterSets.isNotEmpty() && hasAnnexBStartCode(parameterSets), "CONFIG parameter sets invalid")
            HostMessage.Config(ConfigMessage(codec, w, h, fps, ptW, ptH, parameterSets))
        }
        Protocol.FRAME -> {
            r.requireMinLength(10, "FRAME")
            val flag = r.u8()
            r.require(flag == 0 || flag == 1, "FRAME.keyframe invalid")
            val pts = r.u64()
            val au = r.bytes(r.remaining)
            r.require(hasAnnexBStartCode(au), "FRAME access unit invalid")
            HostMessage.Frame(FrameMessage(flag == 1, pts, au))
        }
        Protocol.CURSOR -> {
            r.requireExactLength(6, "CURSOR")
            val visible = r.u8(); val shape = r.u8()
            r.require(visible == 0 || visible == 1, "CURSOR.visible invalid")
            r.require(shape == 0 || shape == 1, "CURSOR.shape invalid")
            val x = r.u16(); val y = r.u16()
            r.requireEmpty()
            HostMessage.Cursor(CursorState(visible == 1, shape, x, y))
        }
        Protocol.PONG -> {
            r.requireExactLength(8, "PONG")
            HostMessage.Pong(r.u64())
        }
        Protocol.BYE -> {
            r.requireExactLength(0, "BYE")
            HostMessage.Bye
        }
        Protocol.ERROR_TO_CLIENT -> HostMessage.Error(parseError(type, payload))
        else -> throw ProtocolException(Protocol.ErrorCode.UNEXPECTED_MESSAGE,
            "unexpected host-to-client type 0x${"%02X".format(type)}")
    }
}

/** Strict 5-byte header + Length framed reader over a TCP byte stream (pure, socket-independent). */
class MessageFramer {
    private val buffer = java.io.ByteArrayOutputStream()
    val bufferedBytes: Int get() = buffer.size()

    fun append(bytes: ByteArray) { buffer.write(bytes) }
    fun reset() { buffer.reset() }

    /** Returns null while more bytes are needed. Throws MESSAGE_TOO_LARGE before any payload allocation. */
    fun nextMessage(): Pair<Int, ByteArray>? {
        val data = buffer.toByteArray()
        if (data.size < 5) return null
        val type = data[0].toInt() and 0xFF
        val length = ((data[1].toInt() and 0xFF) shl 24) or ((data[2].toInt() and 0xFF) shl 16) or
            ((data[3].toInt() and 0xFF) shl 8) or (data[4].toInt() and 0xFF)
        // u32 with the high bit set becomes negative as a signed Int: reject before any bounds arithmetic.
        if (length < 0 || length > Protocol.MAX_MESSAGE) {
            throw ProtocolException(Protocol.ErrorCode.MESSAGE_TOO_LARGE,
                "message too large (${Integer.toUnsignedString(length)} bytes)")
        }
        if (data.size < 5 + length) return null
        val payload = data.copyOfRange(5, 5 + length)
        val remaining = data.copyOfRange(5 + length, data.size)
        buffer.reset()
        buffer.write(remaining)
        return type to payload
    }

    /** Call at EOF: any leftover bytes are an incomplete message. */
    fun finish() {
        if (buffer.size() != 0) {
            throw ProtocolException(Protocol.ErrorCode.MALFORMED_MESSAGE, "truncated message (${buffer.size()} bytes)")
        }
    }
}

/** CONFIG payload (v3): [u8 codec][u16 width][u16 height][u8 fps][v3: u16 displayW pt][u16 displayH pt][Annex B parameter sets].
 *  The display pt size lets the phone draw the cursor overlay at the same size (relative to the
 *  desktop) as macOS does. v1/v2 hosts omit the pt fields. */
class StreamConfig(val codec: Int, val width: Int, val height: Int, val fps: Int,
                   val displayWidthPt: Int = 0, val displayHeightPt: Int = 0,
                   val parameterSets: ByteArray) {
    val mime get() = if (codec == Protocol.CODEC_HEVC) "video/hevc" else "video/avc"
}

/** CURSOR payload: [u8 visible][u8 shape][u16 x][u16 y]; x/y normalized 0..65535 inside the video.
 *  shape: 0 = dark arrow (light content), 1 = light arrow (dark content) — mirrors macOS's adaptive pointer. */
data class CursorState(val visible: Boolean, val shape: Int, val x: Int, val y: Int) {
    companion object {
        val HIDDEN = CursorState(false, 0, 0, 0)
        const val SHAPE_ARROW = 0
    }
}
