package io.github.lsiudut.qvrplay

import org.junit.Assert.*
import org.junit.Test
import java.time.LocalDate

class TimelineWindowTest {
    @Test fun changingDisplayWidthKeepsTheSameTimeRange() {
        val window = TimelineWindow(LocalDate.of(2026, 1, 1))
        window.transform(.5f, 0f, 4f)
        window.transform(.5f, -.25f, 1f)
        val shown = window.left
        val span = window.span
        assertEquals((window.end - window.begin) / 4, span)
        assertEquals(window.begin + span * 7 / 4, shown)
        window.transform(.1f, 0f, 1f)
        assertEquals(shown, window.left)
        assertEquals(span, window.span)
        window.transform(.5f, -100f, 1f)
        assertEquals(window.end, window.left + window.span)
    }
}
