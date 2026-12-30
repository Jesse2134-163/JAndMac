package dev.jandmac

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.RectF
import android.view.View
import kotlin.math.roundToInt

/**
 * The Mac pointer, drawn in its own sub-window (see MainActivity). It never intercepts touches and
 * is moved by MainActivity on the vsync tick. The arrow's hotspot is inset from the view's top-left
 * corner by [hotspotInsetXPx]/[hotspotInsetYPx], so MainActivity places the view at (pointer - inset).
 *
 * The arrow is the actual macOS 26 pointer asset: both variants are bitmaps captured from
 * `NSCursor.arrow` (28×40 pt, hotspot (5, 5)) — dark on light backgrounds, light on dark ones,
 * mirroring how macOS adapts the pointer to the content below it. The Host picks the variant
 * (CURSOR shape byte) by sampling frame luminance under the pointer; see CursorTracker.
 */
class CursorView(context: Context) : View(context) {
    private val density = resources.displayMetrics.density

    /** CURSOR shape byte → bitmap. 0 = dark arrow (light background), 1 = light arrow (dark). */
    private val darkArrow = BitmapFactory.decodeResource(resources, R.drawable.cursor_arrow_dark)
    private val lightArrow = BitmapFactory.decodeResource(resources, R.drawable.cursor_arrow_light)
    private var bitmap: Bitmap = darkArrow

    private val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private val dst = RectF()

    /**
     * Device px per Mac point; 0 = unknown, falls back to a fixed 14×21 dp box. With the pt size
     * from CONFIG v3 the arrow is drawn at the same size relative to the desktop as on the Mac
     * (e.g. HiDPI 2× → 56×80 px on a 1:1 video), including the baked-in soft shadow.
     */
    private var ptScale = 0f

    val hotspotInsetXPx: Float get() = preferredWidthPx * (5f / 28f)
    val hotspotInsetYPx: Float get() = preferredHeightPx * (5f / 40f)

    val preferredWidthPx: Int get() = (28 * effectiveScale).roundToInt()
    val preferredHeightPx: Int get() = (40 * effectiveScale).roundToInt()

    private val effectiveScale: Float get() = if (ptScale > 0f) ptScale else density / 2f

    /** Called when the video layout changes; keeps the arrow at the Mac's on-screen proportion. */
    fun setPtScale(scale: Float) {
        val v = if (scale.isFinite() && scale in 0.05f..8f) scale else 0f
        if (v != ptScale) {
            ptScale = v
            requestLayout()
        }
    }

    init {
        isClickable = false
        isFocusable = false
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
    }

    /** Called with the CURSOR shape byte; unknown values fall back to the dark arrow. */
    fun setShape(shape: Int) {
        val next = if (shape == 1) lightArrow else darkArrow
        if (next !== bitmap) {
            bitmap = next
            invalidate()
        }
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        dst.set(0f, 0f, width.toFloat(), height.toFloat())
        canvas.drawBitmap(bitmap, null, dst, paint)
    }
}
