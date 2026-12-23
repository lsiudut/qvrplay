package io.github.lsiudut.qvrplay

import android.content.pm.ActivityInfo
import org.junit.Assert.assertEquals
import org.junit.Test

class NavigationTest {
    @Test fun pullDownNeedsAnUnzoomedVerticalDrag() {
        assertEquals(true, opensPicker(4f, 85f, 60f, 1f))
        assertEquals(false, opensPicker(4f, 85f, 60f, 2f))
        assertEquals(false, opensPicker(4f, -85f, 60f, 1f))
        assertEquals(false, opensPicker(65f, 85f, 60f, 1f))
        assertEquals(false, opensPicker(0f, 30f, 60f, 1f))
    }

    @Test fun pickerCapturesLiveFrameWhileQuickSwitchStaysLive() {
        val frame = 1735012345678L
        assertEquals(CameraPosition(frame), cameraPosition(true, false, frame, picker = true))
        assertEquals(CameraPosition(), cameraPosition(true, false, frame, picker = false))
    }

    @Test fun switchingKeepsReplayTimeAndPauseState() {
        val frame = 1735012345678L
        for (picker in listOf(true, false)) {
            assertEquals(CameraPosition(frame), cameraPosition(false, false, frame, picker))
            assertEquals(CameraPosition(frame, true), cameraPosition(false, true, frame, picker))
            assertEquals(CameraPosition(frame, true), cameraPosition(true, true, frame, picker))
        }
    }

    @Test fun smallAndDiagonalMovementsDoNotChangeCamera() {
        assertEquals(0, cameraStep(50f, 0f, 60f))
        assertEquals(0, cameraStep(90f, -100f, 60f))
    }

    @Test fun twoFingerDirections() {
        assertEquals(1, cameraStep(-80f, 5f, 60f))
        assertEquals(1, cameraStep(10f, -70f, 60f))
        assertEquals(-1, cameraStep(80f, 5f, 60f))
        assertEquals(-1, cameraStep(10f, 70f, 60f))
    }

    @Test fun screenOrientationMatchesTheVideo() {
        assertEquals(ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE, orientation(16f/9))
        assertEquals(ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT, orientation(9f/16))
        assertEquals(ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED, orientation(1f))
        assertEquals(ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED, orientation(0f))
    }
}
