package io.github.lsiudut.qvrplay

import android.content.pm.ActivityInfo
import org.junit.Assert.assertEquals
import org.junit.Test

class NavigationTest {
    @Test fun liveQualityHonorsForcedStreamsAndKeepsAutoDefaults() {
        assertEquals(true, LiveQuality.Auto.useSub(true))
        assertEquals(false, LiveQuality.Auto.useSub(false))
        assertEquals(true, LiveQuality.Sub.useSub(false))
        assertEquals(false, LiveQuality.High.useSub(true))
        assertEquals(true, LiveQuality.Sub.unavailable(1))
        assertEquals(false, LiveQuality.Sub.unavailable(0))
        assertEquals(false, LiveQuality.Sub.unavailable(2))
    }

    @Test fun pullDownNeedsAnUnzoomedVerticalDrag() {
        assertEquals(true, opensPicker(4f, 85f, 60f, 1f))
        assertEquals(false, opensPicker(4f, 85f, 60f, 2f))
        assertEquals(false, opensPicker(4f, -85f, 60f, 1f))
        assertEquals(false, opensPicker(65f, 85f, 60f, 1f))
        assertEquals(false, opensPicker(0f, 30f, 60f, 1f))
    }

    @Test fun switchingFromLiveDoesNotRequireARecording() {
        val frame = 1735012345678L
        assertEquals(CameraPosition(), cameraPosition(true, false, frame))
        assertEquals(CameraPosition(frame, true), cameraPosition(true, true, frame))
    }

    @Test fun switchingKeepsReplayTimeAndPauseState() {
        val frame = 1735012345678L
        assertEquals(CameraPosition(frame), cameraPosition(false, false, frame))
        assertEquals(CameraPosition(frame, true), cameraPosition(false, true, frame))
    }

    @Test fun smallAndDiagonalMovementsDoNotChangeCamera() {
        assertEquals(0, cameraStep(50f, 0f, 60f))
        assertEquals(0, cameraStep(90f, -100f, 60f))
    }

    @Test fun horizontalSwipeLeavesVerticalMotionForPicker() {
        assertEquals(1, cameraStep(-80f, 5f, 60f))
        assertEquals(0, cameraStep(10f, -70f, 60f))
        assertEquals(-1, cameraStep(80f, 5f, 60f))
        assertEquals(0, cameraStep(10f, 70f, 60f))
    }

    @Test fun screenOrientationMatchesTheVideo() {
        assertEquals(ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE, orientation(16f/9))
        assertEquals(ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT, orientation(9f/16))
        assertEquals(ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED, orientation(1f))
        assertEquals(ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED, orientation(0f))
    }
}
