package dev.jandmac

import android.app.Activity
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.media.MediaCodecList
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Choreographer
import android.view.Gravity
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.PopupWindow
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * One full-screen SurfaceView showing the Mac's virtual display. The pointer arrives as small
 * CURSOR messages and is shown in its own sub-window (PopupWindow) above the activity window, so it
 * never passes through capture, encoding, the socket's video path, or the video decoder.
 *
 * Why a separate window: a full-screen SurfaceView punches a hole through the activity window's
 * transparent region, and that region is only recomputed on layout. An overlay View inside the same
 * window stays inside the hole, and SurfaceFlinger keeps treating the whole window layer as
 * transparent and never composites it — the arrow is drawn but never shown. A sub-window has its own
 * layer above the activity window and is immune to this.
 */
/** One-shot result of reading the GUI-delivered Token file in [MainActivity.onCreate]. */
sealed class SessionAuthInput {
    object WaitingForToken : SessionAuthInput()
    class TokenReady(val sessionID: String) : SessionAuthInput()
    class TokenUnavailable(val reason: TokenFileResult.Failure.Reason) : SessionAuthInput()
}

class MainActivity : Activity(), SurfaceHolder.Callback {
    private val ui = Handler(Looper.getMainLooper())
    private var sessionCredentials: SessionCredentials? = null
    private var credentialStore: SessionCredentialStore? = null
    private var sessionInput: SessionAuthInput = SessionAuthInput.WaitingForToken
    @Volatile private var destroyed = false
    private lateinit var root: FrameLayout
    private lateinit var view: SurfaceView
    private lateinit var cursorView: CursorView
    private lateinit var cursorPopup: PopupWindow
    private lateinit var connection: Connection
    private lateinit var decoder: VideoDecoder
    private lateinit var touchSender: TouchSender
    private var started = false
    private var sentSize = 0 to 0
    private var streamSize = 0 to 0
    private var streamFps = 60
    private var displayPtSize = 0 to 0

    // Where the video rectangle sits inside the full-screen root, in pixels.
    private var videoLeft = 0
    private var videoTop = 0
    private var videoWidth = 0
    private var videoHeight = 0

    // Latest cursor state from the reader thread; applied only on the UI thread at the vsync tick.
    private val pendingCursor = AtomicReference(CursorState.HIDDEN)
    private val cursorScheduled = AtomicBoolean(false)
    private var shownCursor = CursorState.HIDDEN
    private val cursorFrameCallback = Choreographer.FrameCallback {
        cursorScheduled.set(false)
        applyCursor(pendingCursor.get())
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.setBackgroundDrawable(ColorDrawable(Color.BLACK))
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        window.attributes = window.attributes.apply {
            layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            // No preferredDisplayModeId here: the display keeps its natural refresh-rate mode.
            // The stream's fps is handed to Surface.setFrameRate instead (avoids forced 120 Hz on a 60 fps stream).
        }
        window.setDecorFitsSystemWindows(false)

        root = FrameLayout(this)
        view = SurfaceView(this)
        root.addView(view, FrameLayout.LayoutParams(-1, -1, Gravity.CENTER))
        setContentView(root)
        view.holder.addCallback(this)

        // The pointer lives in its own tiny sub-window above the activity window (see class doc).
        cursorView = CursorView(this)
        cursorView.visibility = View.INVISIBLE
        cursorPopup = PopupWindow(cursorView, cursorView.preferredWidthPx, cursorView.preferredHeightPx, false).apply {
            setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
            isTouchable = false        // touches go straight through to the SurfaceView below
            isFocusable = false
            isOutsideTouchable = false
            isClippingEnabled = false  // allow the arrow to sit at the screen edges
            elevation = 0f
            animationStyle = 0
        }

        // M5-007D-02A: read/validate/delete the delivered Token file and write the ACK before the
        // connection layer is even constructed.
        loadSessionToken()
        val store = SessionCredentialStore(sessionCredentials)
        credentialStore = store

        val port = intent.getIntExtra("port", Protocol.DEFAULT_PORT)
        decoder = VideoDecoder { connection.send(Protocol.keyframeRequest()) }
        connection = Connection(
            port, decoder, ::screenInfo,
            onStreamConfig = { cfg -> ui.post { onStreamConfig(cfg) } },
            onCursor = { state -> onCursor(state) },
            credentials = store,
            onRetryExhausted = { epoch, sessionID -> onRetryExhausted(epoch, sessionID) },
        )
        touchSender = TouchSender { if (connection.isStreamStarted()) connection.send(it) }
        view.setOnTouchListener(touchSender)
        Log.i(Protocol.TAG, "started, port $port")
    }

    override fun onResume() {
        super.onResume()
        window.insetsController?.let {
            it.hide(WindowInsets.Type.systemBars())
            it.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        destroyed = true
        if (::cursorPopup.isInitialized && cursorPopup.isShowing) cursorPopup.dismiss()
        // stop() joins the reader thread: no connection thread can read the Token afterwards.
        if (::touchSender.isInitialized) touchSender.release()
        if (::connection.isInitialized) connection.stop()
        if (::decoder.isInitialized) decoder.release()
        credentialStore?.zeroize()
        sessionCredentials?.zeroize()
        sessionCredentials = null
        if (sessionInput is SessionAuthInput.TokenReady) {
            // Non-sensitive lifecycle marker: proves the in-memory Token was cleared on destroy.
            Log.i(Protocol.TAG, "session token cleared")
        }
    }

    /**
     * Writes the retry-exhausted notification on behalf of the Connection (which has no Activity
     * Context). Validated against the current Connection/epoch/session so a late callback from an
     * old Activity or an old connection epoch can never pollute a new session.
     */
    private fun onRetryExhausted(epoch: Long, sessionID: String) {
        if (destroyed) return
        if (!::connection.isInitialized || connection.currentEpoch() != epoch) return
        if (sessionCredentials?.sessionID != sessionID) return
        val dir = getExternalFilesDir(null)
        if (dir == null) {
            Log.w(Protocol.TAG, "retry-exhausted not written: no files directory")
            return
        }
        // Non-sensitive outcome only; the Token is already zeroized and never logged.
        if (SessionTokenFile.writeRetryExhausted(dir, sessionID)) {
            Log.i(Protocol.TAG, "retry-exhausted written, sessionID=$sessionID")
        } else {
            Log.w(Protocol.TAG, "retry-exhausted write failed")
        }
    }

    /**
     * Reads the Token file once per Activity creation. Success stores the verified credentials
     * (the ACK has already been written by [SessionTokenFile]); failure keeps any invalid Token
     * away from the connection layer and leaves a recognizable waiting/error state.
     */
    private fun loadSessionToken() {
        when (val result = SessionTokenFile.loadFrom(this)) {
            is TokenFileResult.Success -> {
                sessionCredentials = result.credentials
                sessionInput = SessionAuthInput.TokenReady(result.credentials.sessionID)
                // sessionID is non-secret metadata; the Token bytes are never logged.
                Log.i(Protocol.TAG, "session token ready, sessionID=${result.credentials.sessionID}")
            }
            is TokenFileResult.Failure -> {
                sessionCredentials?.zeroize()
                sessionCredentials = null
                sessionInput = SessionAuthInput.TokenUnavailable(result.reason)
                Log.w(Protocol.TAG, "session token unavailable: ${result.reason}")
            }
        }
    }

    /**
     * Explicit hand-off for M5-007D-02B: Connection will take these verified credentials to send
     * AUTH before HELLO. Returns null when no verified Token is loaded, so an invalid Token can
     * never reach the connection layer.
     */
    internal fun verifiedSessionCredentials(): SessionCredentials? = sessionCredentials

    /** Current Token-load state (diagnostics / next-phase gating). */
    internal fun sessionAuthInput(): SessionAuthInput = sessionInput

    // Surface lifecycle: decoder renders into it; connection survives surface loss.
    override fun surfaceCreated(holder: SurfaceHolder) {
        decoder.setSurface(holder.surface)
        applySurfaceFrameRate()
        if (!started) {
            started = true
            sentSize = currentSize()
            // TokenUnavailable: never open a TCP connection without a verified session Token.
            if (sessionCredentials != null && credentialStore?.isAvailable() == true) {
                connection.start()
            } else {
                Log.w(Protocol.TAG, "session token unavailable; connection not started")
            }
        }
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = scheduleResize()

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        decoder.setSurface(null)
        hideCursorNow()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        scheduleResize()
    }

    /** Folding/rotating fires several events; send one RESIZE 300 ms after they settle. */
    private val resizeCheck = Runnable {
        val size = currentSize()
        if (size != sentSize) {
            sentSize = size
            val info = screenInfo()
            Log.i(Protocol.TAG, "RESIZE ${info.width}x${info.height}")
            connection.send(Protocol.resize(info.width, info.height, info.dpi))
        }
        layoutVideo()
    }

    private fun scheduleResize() {
        ui.removeCallbacks(resizeCheck)
        ui.postDelayed(resizeCheck, 300)
    }

    private fun currentSize(): Pair<Int, Int> =
        windowManager.currentWindowMetrics.bounds.let { it.width() to it.height() }

    /** New CONFIG: stream size/fps are known, rebuild letterbox and decoder, re-place the pointer. */
    private fun onStreamConfig(cfg: StreamConfig) {
        streamSize = cfg.width to cfg.height
        streamFps = cfg.fps
        displayPtSize = cfg.displayWidthPt to cfg.displayHeightPt
        // Keep pendingCursor: the Mac pushes a fresh CURSOR with each new stream, and dropping it
        // here would hide the pointer until the mouse moves again. layoutVideo re-applies it.
        layoutVideo()
        applySurfaceFrameRate()
    }

    private fun applySurfaceFrameRate() {
        if (streamFps <= 0) return
        runCatching {
            view.holder.surface?.setFrameRate(streamFps.toFloat(), Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)
        }.onFailure { Log.d(Protocol.TAG, "setFrameRate($streamFps) not supported: ${it.message}") }
    }

    /** Sizes the cursor overlay so the arrow matches the Mac's, relative to the desktop content. */
    private fun updateCursorScale() {
        val (wPt, hPt) = displayPtSize
        if (wPt > 0 && hPt > 0 && videoWidth > 0) {
            cursorView.setPtScale(videoWidth.toFloat() / wPt)
        }
    }

    /** Fits the video into the window keeping its aspect ratio (letterbox during a resize). */
    private fun layoutVideo() {
        val (sw, sh) = streamSize
        val (ww, wh) = currentSize()
        if (sw <= 0 || sh <= 0 || ww <= 0 || wh <= 0) {
            videoLeft = 0; videoTop = 0; videoWidth = 0; videoHeight = 0
            return
        }
        val scale = min(ww.toFloat() / sw, wh.toFloat() / sh)
        val w = (sw * scale).roundToInt().coerceAtLeast(1)
        val h = (sh * scale).roundToInt().coerceAtLeast(1)
        val left = ((ww - w) / 2).coerceAtLeast(0)
        val top = ((wh - h) / 2).coerceAtLeast(0)
        videoLeft = left; videoTop = top; videoWidth = w; videoHeight = h
        updateCursorScale()
        val lp = view.layoutParams as FrameLayout.LayoutParams
        if (lp.width != w || lp.height != h || lp.leftMargin != left || lp.topMargin != top) {
            view.layoutParams = FrameLayout.LayoutParams(w, h, Gravity.TOP or Gravity.START).apply {
                leftMargin = left
                topMargin = top
            }
        }
        // Re-place the pointer if its latest message arrived before the layout was known.
        applyCursor(pendingCursor.get())
    }

    // MARK: client-drawn pointer

    /** Called on the reader thread for every CURSOR message. Only the newest position is kept. */
    private fun onCursor(state: CursorState) {
        pendingCursor.set(state)
        if (cursorScheduled.compareAndSet(false, true)) {
            ui.post { Choreographer.getInstance().postFrameCallback(cursorFrameCallback) }
        }
    }

    private fun applyCursor(state: CursorState) {
        shownCursor = state
        if (!state.visible || videoWidth <= 0 || videoHeight <= 0) {
            hideCursorView()
            return
        }
        // Normalized coordinates are relative to the video rectangle, not the letterboxed window.
        cursorView.setShape(state.shape)
        val px = videoLeft + state.x / 65535f * videoWidth
        val py = videoTop + state.y / 65535f * videoHeight
        val x = (px - cursorView.hotspotInsetXPx).roundToInt()
        val y = (py - cursorView.hotspotInsetYPx).roundToInt()
        cursorView.visibility = View.VISIBLE
        if (!cursorPopup.isShowing) {
            // Coordinates are relative to the activity window (full screen, bars hidden).
            cursorPopup.showAtLocation(root, Gravity.TOP or Gravity.START, x, y)
        } else {
            // Resize the popup when the video layout changed the arrow's device size.
            val pw = cursorView.preferredWidthPx
            val ph = cursorView.preferredHeightPx
            if (cursorPopup.width != pw || cursorPopup.height != ph) {
                cursorPopup.update(x, y, pw, ph)
            } else {
                cursorPopup.update(x, y, -1, -1) // -1 keeps the popup's size
            }
        }
    }

    /**
     * Hides the pointer and tears down its PopupWindow (P3-2) so no invisible overlay window
     * outlives the visible state; [applyCursor] re-shows the window on the next visible CURSOR.
     * After a Surface rebuild the Host re-sends the current CURSOR in response to the keyframe
     * request, so a static pointer becomes visible again without mouse movement (P1-5).
     */
    private fun hideCursorView() {
        cursorView.visibility = View.INVISIBLE
        if (cursorPopup.isShowing) cursorPopup.dismiss()
    }

    private fun hideCursorNow() {
        pendingCursor.set(CursorState.HIDDEN)
        shownCursor = CursorState.HIDDEN
        hideCursorView()
    }

    private fun screenInfo(): ScreenInfo {
        val (w, h) = currentSize()
        val metrics = resources.displayMetrics
        val dpi = ((metrics.xdpi + metrics.ydpi) / 2).roundToInt() // physical, for the Mac's mm size
        val fps = (display?.refreshRate ?: 60f).roundToInt().coerceIn(1, 255)
        return ScreenInfo(w, h, dpi, fps, hardwareCodecs())
    }

    /** bit0 = H.264, bit1 = HEVC; hardware decoders only. */
    private fun hardwareCodecs(): Int {
        var mask = 0
        for (info in MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos) {
            if (info.isEncoder || !info.isHardwareAccelerated) continue
            for (type in info.supportedTypes) {
                if (type.equals("video/avc", true)) mask = mask or 1
                if (type.equals("video/hevc", true)) mask = mask or 2
            }
        }
        return mask
    }
}
