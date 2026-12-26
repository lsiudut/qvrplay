package io.github.lsiudut.qvrplay

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import java.time.LocalDate
import org.junit.Assert.*
import org.junit.Test

class TimelineAxisTest {
    private val horizontal = TimelineAxis.Horizontal
    private val vertical = TimelineAxis.Vertical
    private val wide = IntSize(800, 48)
    private val tall = IntSize(84, 400)

    @Test fun fullscreenTimelineSpendsOnlySpareWidthUntilTheMinimum() {
        val aspect = 16f / 9
        // At this height the fitted video is 640 dp wide.
        assertEquals(132.dp, fullscreenTimelineWidth(840.dp, 360.dp, aspect))
        assertEquals(120.dp, fullscreenTimelineWidth(760.dp, 360.dp, aspect))
        assertEquals(64.dp, fullscreenTimelineWidth(704.dp, 360.dp, aspect))
        assertEquals(36.dp, fullscreenTimelineWidth(640.dp, 360.dp, aspect))
        assertEquals(36.dp, fullscreenTimelineWidth(360.dp, 800.dp, 9f / 16))
    }

    @Test fun verticalTapAndPaintAgreeAcrossTheWholeWidth() {
        val origin = 1_800_000_000_000L
        val span = 60_000L
        for (x in listOf(4f, 42f, 80f)) {
            val point = vertical.point(100f, x)
            assertEquals(Offset(x, 100f), point)
            assertEquals(origin + 15_000, vertical.timestamp(point, tall, origin, span))
            assertEquals(horizontal.timestamp(Offset(200f, 10f), wide, origin, span),
                vertical.timestamp(point, tall, origin, span))
        }
        assertEquals(Size(12f, 30f), vertical.extent(30f, 12f))
        assertEquals(origin, vertical.timestamp(Offset.Zero, tall, origin, span))
        assertEquals(origin + span, vertical.timestamp(Offset(42f, 400f), tall, origin, span))
    }

    @Test fun pinchAndPanUseTheSameTimeFractionsAfterRotation() {
        val day = LocalDate.of(2026, 1, 1)
        val a = TimelineWindow(day)
        val b = TimelineWindow(day)
        a.transform(horizontal.fraction(Offset(600f, 0f), wide), horizontal.fraction(Offset(80f, 8f), wide), 4f)
        b.transform(vertical.fraction(Offset(80f, 300f), tall), vertical.fraction(Offset(-20f, 40f), tall), 4f)
        assertEquals(a.left, b.left)
        assertEquals(a.span, b.span)
    }

    @Test fun fineSearchIgnoresSidewaysDriftAndWidthExpansion() {
        val cursor = FineScrub(30000, 0, 60000)
        cursor.move(vertical.along(Offset(-24f, 6f)), 100)
        assertEquals(31000L, cursor.stamp)
        cursor.move(vertical.along(Offset(18f, -12f)), 200)
        assertEquals(29000L, cursor.stamp)
    }
}
