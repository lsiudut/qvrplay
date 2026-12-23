package io.github.lsiudut.qvrplay

import android.content.pm.ActivityInfo
import android.content.res.Configuration
import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.gestures.*
import androidx.compose.runtime.*
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.unit.dp
import org.json.JSONObject
import kotlin.math.*

internal fun cameraStep(x: Float, y: Float, threshold: Float): Int {
    val major = if (abs(x) > abs(y)) x else y
    if (abs(major) < threshold || min(abs(x), abs(y)) > .7f * abs(major)) return 0
    return if (major < 0) 1 else -1
}

// Zero is the live stream. A paused live frame is a recording position.
internal data class CameraPosition(val stamp: Long = 0, val paused: Boolean = false)

internal fun cameraPosition(live: Boolean, paused: Boolean, frame: Long, picker: Boolean): CameraPosition =
    if (live && !paused && !picker) CameraPosition() else CameraPosition(frame, paused)

internal fun opensPicker(x: Float, y: Float, threshold: Float, zoom: Float): Boolean =
    zoom == 1f && y >= threshold && abs(x) < y * .6f

internal fun orientation(ratio: Float) = when {
    ratio > 1f -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
    ratio > 0f && ratio < 1f -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
    else -> ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
}

@Composable
fun Review(account: JSONObject, selected: JSONObject, foreground: Boolean, back: () -> Unit) {
    val cameras = remember(account) { account.getJSONArray("cams").rows() }
    var index by remember { mutableIntStateOf(cameras.indexOfFirst { it.getString("id") == selected.getString("id") }) }
    var position by remember { mutableStateOf(CameraPosition()) }
    val activity = LocalActivity.current
    val landscape = LocalConfiguration.current.orientation == Configuration.ORIENTATION_LANDSCAPE
    // Physical rotation may enter fullscreen without locking the sensor.
    // The explicit button follows the decoded stream until the user exits.
    var explicit by remember { mutableStateOf(false) }
    var automatic by remember(landscape) { mutableStateOf(landscape) }
    val full = explicit || automatic
    var ratio by remember { mutableFloatStateOf(0f) }
    fun toggle() {
        explicit = !full
        automatic = false
    }
    BackHandler { if (full) toggle() else back() }
    if (explicit && activity != null) {
        DisposableEffect(activity) {
            val previous = activity.requestedOrientation
            onDispose { activity.requestedOrientation = previous }
        }
        LaunchedEffect(ratio) {
            val requested = orientation(ratio)
            if (requested != ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED)
                activity.requestedOrientation = requested
        }
    }
    key(index) {
        Feed(account.getLong("session"), cameras, index, foreground, position, full, !landscape,
            toggle = ::toggle, videoRatio = { ratio = it },
            switch = { next, at ->
                position = at
                index = next
            }, back = back)
    }
}

// Commit a camera change only once, on release. Once a gesture becomes
// a pinch it cannot switch cameras, even if the fingers close again.
suspend fun PointerInputScope.videoGestures(
    change: (Int) -> Unit, pullDown: (Offset, Float) -> Unit,
    transform: (Offset, Offset, Float) -> Unit
) {
    val threshold = 60.dp.toPx()
    awaitEachGesture {
        awaitFirstDown(requireUnconsumed = false)
        var two = false
        var pinch = false
        var scale = 1f
        var travel = Offset.Zero
        var pull = Offset.Zero
        var invalid = false
        do {
            val e = awaitPointerEvent()
            val n = e.changes.count { it.pressed }
            if (n > 2) invalid = true
            val pan = e.calculatePan()
            val focus = e.calculateCentroid(useCurrent = false)
            if (n == 2) {
                two = true
                val factor = e.calculateZoom()
                scale *= factor
                travel += pan
                if (!pinch && abs(scale - 1f) > .10f) {
                    pinch = true
                    transform(focus,pan,scale)
                } else if (pinch) transform(focus, pan, factor)
                e.changes.forEach { it.consume() }
            } else if (!two && n == 1 && pan != Offset.Zero) {
                pull += pan
                transform(focus,pan,1f)
            }
        } while (n > 0)
        if (!two && !invalid) pullDown(pull, threshold)
        if (two && !pinch && !invalid) {
            val step = cameraStep(travel.x,travel.y,threshold)
            if (step != 0) change(step)
        }
    }
}
