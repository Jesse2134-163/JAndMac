package dev.jandmac

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.view.Choreographer
import android.view.Surface
import java.nio.ByteBuffer
import java.util.ArrayDeque
import java.util.concurrent.CountDownLatch

/**
 * Hardware decoder rendering straight to the SurfaceView.
 *
 * Latest-frame-wins on output: a decoded buffer waits for the next vsync (Choreographer). If a newer
 * frame is decoded before that vsync, the older pending buffer is released without rendering. The
 * codec therefore never builds a queue of stale frames in SurfaceFlinger, and the frame shown at each
 * vsync is the freshest one the codec has produced.
 *
 * Codec lifecycle (create / stop / release) runs only on the decoder HandlerThread, never on the
 * socket reader thread. Callbacks and lifecycle share that looper, so a callback can never block a
 * stop()/release() that is waiting for it.
 */
class VideoDecoder(private val requestKeyframe: () -> Unit) {
    private class Frame(val data: ByteArray, val offset: Int, val length: Int, val ptsUs: Long, val key: Boolean)

    private val thread = HandlerThread("decoder").apply { start() }
    private val handler = Handler(thread.looper)
    private lateinit var choreographer: Choreographer
    private val renderCallback = object : Choreographer.FrameCallback {
        override fun doFrame(frameTimeNanos: Long) = renderTick()
    }

    init {
        // Choreographer must be obtained on the looper thread that will receive its frame callbacks.
        val ready = CountDownLatch(1)
        handler.post {
            choreographer = Choreographer.getInstance()
            ready.countDown()
        }
        ready.await()
    }

    private val lock = Object()
    private var codec: MediaCodec? = null          // all fields below guarded by lock
    private var surface: Surface? = null
    private var config: StreamConfig? = null
    private var lifecycleToken = 0
    private val frames = ArrayDeque<Frame>()
    private val freeInputs = ArrayDeque<Int>()
    private var waitingForKey = true
    private var consuming = false // true once the codec has output its first frame

    // Output pacing (decoder thread only, still guarded by lock for restart/clear)
    private var pendingOutputIndex = -1
    private var renderScheduled = false

    /** New CONFIG from the Mac: (re)create the decoder on the decoder thread. */
    fun configure(cfg: StreamConfig) = synchronized(lock) {
        config = cfg
        restartLocked()
    }

    fun setSurface(s: Surface?) {
        synchronized(lock) {
            surface = s
            restartLocked()
        }
        if (s != null) requestKeyframe()
    }

    /** Drop everything (connection lost). */
    fun reset() = synchronized(lock) {
        config = null
        restartLocked()
    }

    /** Permanently stop the decoder thread (activity destroyed). */
    fun release() {
        val old = synchronized(lock) {
            config = null
            surface = null
            lifecycleToken += 1
            val current = codec
            codec = null
            pendingOutputIndex = -1
            frames.clear()
            freeInputs.clear()
            waitingForKey = true
            consuming = false
            current
        }
        handler.post {
            old?.let { runCatching { it.stop() }; runCatching { it.release() } }
            thread.quitSafely()
        }
    }

    /**
     * Hands over a FRAME payload: data[offset until offset+length] is one Annex B access unit.
     * No copy is made here; the decoder copies straight into a MediaCodec input buffer.
     */
    fun submit(data: ByteArray, offset: Int, length: Int, ptsUs: Long, key: Boolean) = synchronized(lock) {
        if (config == null) return
        if (waitingForKey && !key) return // can't decode until a keyframe arrives
        waitingForKey = false
        // With the host sending one frame at a time this stays tiny. The larger bound before the
        // first output avoids an extra keyframe while a codec is still starting up.
        val limit = if (consuming) 3 else 30
        if (frames.size >= limit) {
            Log.w(Protocol.TAG, "decoder queue full (${frames.size}): dropping until next keyframe")
            frames.clear()
            if (key) {
                frames.add(Frame(data, offset, length, ptsUs, true))
                feed()
            } else {
                waitingForKey = true
                requestKeyframe()
            }
            return
        }
        frames.add(Frame(data, offset, length, ptsUs, key))
        feed()
    }

    /** Called with lock held. Invalidates the current codec and schedules a fresh one on handler. */
    private fun restartLocked() {
        lifecycleToken += 1
        val token = lifecycleToken
        val old = codec
        codec = null
        pendingOutputIndex = -1
        frames.clear()
        freeInputs.clear()
        waitingForKey = true
        consuming = false
        val cfg = config
        val surf = surface
        handler.post { startCodecOnHandler(token, old, cfg, surf) }
    }

    /** Runs on the decoder thread: releases the previous codec, then creates the requested one. */
    private fun startCodecOnHandler(token: Int, old: MediaCodec?, cfg: StreamConfig?, surf: Surface?) {
        old?.let { runCatching { it.stop() }; runCatching { it.release() } }
        if (cfg == null || surf == null) return
        if (!isTokenCurrent(token)) return

        val created = try {
            createConfigured(cfg, surf)
        } catch (e: Exception) {
            Log.e(Protocol.TAG, "decoder setup failed", e)
            null
        } ?: return

        var accepted = false
        synchronized(lock) {
            if (lifecycleToken == token && config === cfg) {
                codec = created
                freeInputs.clear()
                accepted = true
                feed()
            }
        }
        if (!accepted) {
            runCatching { created.stop() }
            runCatching { created.release() }
        }
    }

    private fun isTokenCurrent(token: Int): Boolean = synchronized(lock) { lifecycleToken == token }

    /** Runs on the decoder thread. Callbacks are registered with this thread's handler. */
    private fun createConfigured(cfg: StreamConfig, s: Surface): MediaCodec {
        val format = MediaFormat.createVideoFormat(cfg.mime, cfg.width, cfg.height)
        if (cfg.codec == Protocol.CODEC_H264) {
            val (sps, pps) = splitH264(cfg.parameterSets)
            format.setByteBuffer("csd-0", ByteBuffer.wrap(sps))
            format.setByteBuffer("csd-1", ByteBuffer.wrap(pps))
        } else {
            format.setByteBuffer("csd-0", ByteBuffer.wrap(cfg.parameterSets))
        }
        var requestedLowLatency = true
        val c = try {
            openDecoder(cfg, format, s, lowLatency = true)
        } catch (first: Exception) {
            Log.w(Protocol.TAG, "low-latency configure failed (${first.message}); retrying standard mode")
            requestedLowLatency = false
            openDecoder(cfg, format, s, lowLatency = false)
        }
        val lowLatencyFeature = runCatching {
            c.codecInfo.getCapabilitiesForType(cfg.mime)
                .isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
        }.getOrDefault(false)
        Log.i(Protocol.TAG, "decoder ${c.name} ${cfg.mime} ${cfg.width}x${cfg.height} @${cfg.fps}fps, " +
            "low-latency requested=$requestedLowLatency feature=$lowLatencyFeature")
        return c
    }

    private fun openDecoder(cfg: StreamConfig, format: MediaFormat, s: Surface, lowLatency: Boolean): MediaCodec {
        val c = createDecoder(cfg.mime)
        try {
            format.setInteger(MediaFormat.KEY_LOW_LATENCY, if (lowLatency) 1 else 0)
            format.setInteger(MediaFormat.KEY_PRIORITY, 0) // realtime
            format.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
            c.setCallback(Callbacks(c), handler)
            c.configure(format, s, null, 0)
            c.start()
            return c
        } catch (e: Exception) {
            runCatching { c.release() }
            throw e
        }
    }

    /** Prefers hardware decoders that advertise low-latency mode, then any hardware decoder. */
    private fun createDecoder(mime: String): MediaCodec {
        val candidates = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { info ->
            !info.isEncoder && info.isHardwareAccelerated && info.supportedTypes.any { it.equals(mime, true) }
        }
        fun lowLatency(info: MediaCodecInfo): Boolean = runCatching {
            info.getCapabilitiesForType(mime)
                .isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
        }.getOrDefault(false)
        val chosen = candidates.firstOrNull { lowLatency(it) } ?: candidates.firstOrNull()
        return if (chosen != null) {
            runCatching { MediaCodec.createByCodecName(chosen.name) }.getOrElse { MediaCodec.createDecoderByType(mime) }
        } else {
            MediaCodec.createDecoderByType(mime)
        }
    }

    /** Moves queued frames into free input buffers. Called with lock held. */
    private fun feed() {
        val c = codec ?: return
        while (freeInputs.isNotEmpty() && frames.isNotEmpty()) {
            val index = freeInputs.poll()!!
            val f = frames.poll()!!
            val buf = c.getInputBuffer(index) ?: continue
            buf.clear()
            buf.put(f.data, f.offset, f.length)
            c.queueInputBuffer(index, 0, f.length, f.ptsUs, if (f.key) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0)
        }
    }

    /** Runs at the next vsync: show the newest decoded buffer, if any. */
    private fun renderTick() = synchronized(lock) {
        renderScheduled = false
        val c = codec
        val index = pendingOutputIndex
        pendingOutputIndex = -1
        if (c != null && index >= 0) runCatching { c.releaseOutputBuffer(index, true) }
    }

    /** One instance per MediaCodec, so late callbacks from a released codec are ignored. */
    private inner class Callbacks(private val owner: MediaCodec) : MediaCodec.Callback() {
        override fun onInputBufferAvailable(mc: MediaCodec, index: Int) = synchronized(lock) {
            if (owner !== codec) return
            freeInputs.add(index)
            feed()
        }

        override fun onOutputBufferAvailable(mc: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            synchronized(lock) {
                if (owner !== codec) return
                consuming = true
                // A newer decoded frame supersedes the one still waiting for vsync: drop the old one.
                val older = pendingOutputIndex
                if (older >= 0) runCatching { mc.releaseOutputBuffer(older, false) }
                pendingOutputIndex = index
                if (!renderScheduled) {
                    renderScheduled = true
                    choreographer.postFrameCallback(renderCallback)
                }
            }
        }

        override fun onError(mc: MediaCodec, e: MediaCodec.CodecException) {
            Log.e(Protocol.TAG, "decoder error, recreating", e)
            synchronized(lock) {
                if (owner !== codec) return
                restartLocked()
            }
            requestKeyframe()
        }

        override fun onOutputFormatChanged(mc: MediaCodec, format: MediaFormat) {
            Log.i(Protocol.TAG, "decoder output format: $format")
        }
    }

    /** H.264 CONFIG is [00 00 00 01 SPS][00 00 00 01 PPS]; MediaCodec wants them as csd-0 / csd-1. */
    private fun splitH264(ps: ByteArray): Pair<ByteArray, ByteArray> {
        for (i in 4 until ps.size - 3) {
            if (ps[i] == 0.toByte() && ps[i + 1] == 0.toByte() && ps[i + 2] == 0.toByte() && ps[i + 3] == 1.toByte()) {
                return ps.copyOfRange(0, i) to ps.copyOfRange(i, ps.size)
            }
        }
        return ps to ByteArray(0)
    }
}
