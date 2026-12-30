package dev.jandmac

import java.nio.ByteBuffer

/** Wire protocol v2: [u8 type][u32 length][payload], big-endian. */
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

    // Mac → phone
    const val CONFIG = 0x81
    const val FRAME = 0x82
    const val PONG = 0x85
    const val BYE = 0x86
    const val CURSOR = 0x87

    const val CODEC_H264 = 1
    const val CODEC_HEVC = 2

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
