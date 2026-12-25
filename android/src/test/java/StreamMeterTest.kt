package io.github.lsiudut.qvrplay

import org.junit.Assert.*
import org.junit.Test

class StreamMeterTest {
    @Test fun startupAndRecovery() {
        val meter = StreamMeter(100)
        assertFalse(meter.stats(8099).slow)
        assertTrue(meter.stats(8100).slow)
        meter.presented(8200, 100000)
        assertFalse(meter.stats(8201).slow)
        assertTrue(meter.stats(12200).slow)
        meter.presented(12210, 104010)
        assertFalse(meter.stats(12211).slow)
    }

    @Test fun sustainedDelayAndBitrate() {
        val meter = StreamMeter(0)
        meter.received(1500000)
        assertEquals(6000000L, meter.stats(2000).bps)
        for (t in 2000L..8000L step 500) meter.presented(t, 90000 + t / 2)
        assertTrue(meter.stats(8000).slow)
        assertEquals(0L, meter.stats(8000).bps)
        for (t in 8500L..14000L step 500) meter.presented(t, 86000 + t)
        assertFalse(meter.stats(14000).slow)
    }
}
