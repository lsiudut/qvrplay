package io.github.lsiudut.qvrplay

import androidx.compose.ui.text.AnnotatedString
import org.junit.Assert.*
import org.junit.Test
import java.time.LocalTime

class ClockInputTest {
    @Test fun compactAndSeparatedTimesMatch() {
        assertEquals(LocalTime.of(14, 5, 20), parseClock("140520"))
        assertEquals(parseClock("14:05:20"), parseClock("140520"))
        assertEquals(LocalTime.of(14, 5), parseClock("1405"))
        assertEquals(parseClock("14:05"), parseClock("1405"))
        assertEquals(LocalTime.MIDNIGHT, parseClock("000000"))
        assertEquals(LocalTime.of(23, 59, 59), parseClock("235959"))
    }

    @Test fun invalidInputCannotSeek() {
        for (text in listOf("", "14", "140", "14052", "240000", "146000", "140560", "1234567", "aa:bb"))
            assertNull(text, parseClock(text))
    }

    @Test fun cursorPositionsSurviveAutomaticSeparators() {
        for ((digits, display) in listOf("", "1", "14", "14:0", "14:05", "14:05:2", "14:05:20").withIndex()) {
            val result = clockDisplay.filter(AnnotatedString("140520".take(digits)))
            assertEquals(display, result.text.text)
            val offsets = result.offsetMapping
            for (i in 0..digits) {
                val shown = offsets.originalToTransformed(i)
                assertTrue(shown in 0..display.length)
                assertEquals(i, offsets.transformedToOriginal(shown))
            }
            for (i in 0..display.length)
                assertTrue(offsets.transformedToOriginal(i) in 0..digits)
        }
    }
}
