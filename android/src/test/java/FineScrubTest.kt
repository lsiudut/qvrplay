package io.github.lsiudut.qvrplay

import org.junit.Assert.*
import org.junit.Test

class FineScrubTest {
    private val begin = 1_800_000_000_000L
    private val start = begin + 60_000
    private val limit = begin + 600_999
    private fun scrub() = FineScrub(start, begin, limit)

    @Test fun slowDragAccumulatesAndReversesByOneSecond() {
        val cursor = scrub()
        repeat(12) { cursor.move(.5f, 10) }
        assertEquals(start + 1000, cursor.stamp)
        cursor.move(-6f, 100)
        assertEquals(start, cursor.stamp)
    }

    @Test fun fastSwipeCoversMoreTimeAndSlowingDownRestoresPrecision() {
        val slow = scrub().apply { move(60f, 1000) }
        val fast = scrub().apply { move(60f, 60) }
        assertEquals(start + 10_000, slow.stamp)
        assertTrue(fast.stamp > slow.stamp)
        val before = fast.stamp
        fast.move(-6f, 100)
        assertEquals(before - 1000, fast.stamp)
    }

    @Test fun sameVelocityAcrossDifferentPointerRates() {
        val single = scrub().apply { move(90f, 200) }
        val frequent = scrub().apply { repeat(20) { move(4.5f, 10) } }
        assertEquals(single.stamp, frequent.stamp)
    }

    @Test fun clampsToDayAndLatestWholeSecondWithoutOverscroll() {
        val cursor = scrub()
        cursor.move(-800f, 0)
        assertEquals(begin, cursor.stamp)
        cursor.move(6f, 100)
        assertEquals(begin + 1000, cursor.stamp)
        cursor.move(800f, 1)
        assertEquals(limit - 999, cursor.stamp)
        cursor.move(-6f, 100)
        assertEquals(limit - 1999, cursor.stamp)
    }
}
