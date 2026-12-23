package io.github.lsiudut.qvrplay

import org.junit.Assert.*
import org.junit.Test
import java.io.File

class StreamFormatTest {
    @Test fun h264() {
        val frame = Packet(File("../assets/demo.h264").readBytes(), 0, false)
        val f = checkNotNull(StreamFormat().inspect(frame))
        assertEquals("video/avc", f.mime)
        assertEquals(480, f.width)
        assertEquals(270, f.height)
        assertEquals(2, f.csd.size)
    }

    @Test fun hevc() {
        val frame = Packet(File("../tests/sample.hevc").readBytes(), 0, true)
        val f = checkNotNull(StreamFormat().inspect(frame))
        assertEquals("video/hevc", f.mime)
        assertEquals(96, f.width)
        assertEquals(64, f.height)
        assertEquals(1, f.csd.size)
    }

    @Test fun waitForKeyframe() {
        assertNull(StreamFormat().inspect(Packet(byteArrayOf(0,0,1,1,1,1), 0, false)))
    }
}
