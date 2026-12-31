package dev.jandmac

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * P3-3: Android touch normalization uses the same 0..65535 scale and round-half-up rule as the
 * Host's `CursorTracker.normalizedU16` (vectors mirrored in CursorAndCoordinateTests.swift).
 */
class TouchNormalizationTest {
    @Test
    fun normalizationVectorsMatchHost() {
        // (pixel position, view size) -> expected 16-bit value
        val vectors = listOf(
            Triple(0f, 1000, 0),
            Triple(1f, 1000, 66),      // 65.535 rounds to 66 (truncation would give 65)
            Triple(250f, 1000, 16384), // 16383.75
            Triple(500f, 1000, 32768), // 32767.5 rounds half up
            Triple(999f, 1000, 65469), // 65469.465
            Triple(1000f, 1000, 65535),
            Triple(-10f, 1000, 0),     // clamped
            Triple(1500f, 1000, 65535) // clamped
        )
        for ((position, size, expected) in vectors) {
            assertEquals("position $position / $size", expected, normalizeTouchCoordinate(position, size))
        }
    }

    @Test
    fun thirdsMatchHostFractionVectors() {
        assertEquals(21845, normalizeTouchCoordinate(1f, 3))
        assertEquals(43690, normalizeTouchCoordinate(2f, 3))
        assertEquals(65535, normalizeTouchCoordinate(3f, 3))
    }

    @Test
    fun nonPositiveSizeIsZero() {
        assertEquals(0, normalizeTouchCoordinate(50f, 0))
        assertEquals(0, normalizeTouchCoordinate(50f, -5))
    }
}
