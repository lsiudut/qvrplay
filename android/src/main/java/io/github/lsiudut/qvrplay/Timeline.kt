package io.github.lsiudut.qvrplay

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.background
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.AbsoluteAlignment
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.layout.layout
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.OffsetMapping
import androidx.compose.ui.text.input.TransformedText
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import org.json.JSONArray
import org.json.JSONObject
import java.time.*
import java.time.format.DateTimeFormatter
import kotlin.math.*

fun LocalDate.millis() = atStartOfDay(ZoneId.systemDefault()).toInstant().toEpochMilli()
fun dateAt(stamp: Long) = Instant.ofEpochMilli(stamp).atZone(ZoneId.systemDefault()).toLocalDate()
private val clock = DateTimeFormatter.ofPattern("HH:mm:ss")
fun time(stamp: Long) = clock.format(Instant.ofEpochMilli(stamp).atZone(ZoneId.systemDefault()))

private fun clockText(input: String): String =
    if (input.length <= 6 && input.all { it in '0'..'9' }) input.chunked(2).joinToString(":")
    else input

internal fun parseClock(input: String): LocalTime? =
    runCatching { LocalTime.parse(clockText(input.trim())) }.getOrNull()

// Keep separators out of the editable digits so Backspace always deletes a digit.
internal val clockDisplay = VisualTransformation { input ->
    val display = clockText(input.text)
    if (display == input.text) TransformedText(input, OffsetMapping.Identity)
    else TransformedText(AnnotatedString(display), object : OffsetMapping {
        override fun originalToTransformed(offset: Int) = when {
            offset <= 2 -> offset
            offset <= 4 -> offset + 1
            else -> offset + 2
        }
        override fun transformedToOriginal(offset: Int) = when {
            offset <= 2 -> offset
            offset <= 5 -> offset - 1
            else -> offset - 2
        }
    })
}

fun dates(month: YearMonth): JSONArray {
    val result = JSONArray()
    for (n in month.lengthOfMonth() downTo 1) {
        val day = month.atDay(n)
        if (day > LocalDate.now()) continue
        result.put(JSONObject().put("begin",day.millis())
            .put("end",min(day.plusDays(1).millis(), System.currentTimeMillis())))
    }
    return result
}

@Composable
fun TimeDialog(stamp: Long, month: YearMonth, browse: (YearMonth) -> Unit,
               days: List<JSONObject>, close: () -> Unit, seek: (Long) -> Unit) {
    var chosen by remember { mutableStateOf(dateAt(stamp)) }
    var value by remember { mutableStateOf(time(stamp).replace(":", "")) }
    val start = month.atDay(1)
    val today = LocalDate.now()
    val target = parseClock(value)?.let { chosen.atTime(it)
        .atZone(ZoneId.systemDefault()).toInstant().toEpochMilli() }
    AlertDialog(onDismissRequest = close, text = {
        Column(Modifier.verticalScroll(rememberScrollState())) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                TextButton(onClick = { browse(month.minusMonths(1)) }) { Text("‹") }
                Text(month.format(DateTimeFormatter.ofPattern("MMM yyyy")), Modifier.weight(1f))
                TextButton(enabled = month < YearMonth.from(today), onClick = { browse(month.plusMonths(1)) }) { Text("›") }
            }
            Row { for (label in "MTWTFSS") Box(Modifier.weight(1f), contentAlignment = Alignment.Center) {
                Text(label.toString(), color = Muted)
            } }
            for (week in 0..5) Row {
                for (i in 0..6) {
                    val day = start.plusDays((week*7+i+1-start.dayOfWeek.value).toLong())
                    val meta = days.find { it.optLong("day") == day.millis() }
                    val color = when {
                        meta?.optBoolean("event") == true -> Alarm
                        meta?.optJSONArray("ranges")?.length()?.let { it > 0 } == true -> Mint
                        else -> Muted
                    }
                    Box(Modifier.weight(1f).height(36.dp),contentAlignment = Alignment.Center) {
                        if (YearMonth.from(day) == month) {
                            Surface(onClick = { chosen = day }, enabled = day <= today,
                                shape = MaterialTheme.shapes.small,
                                color = if (chosen == day) Color(0xff374c61) else Color.Transparent) {
                                Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                                    Text(day.dayOfMonth.toString(), color = if (day > today) color.copy(alpha=.28f) else color)
                                }
                            }
                        }
                    }
                }
            }
            Text("Recording", color = Mint)
            Text("Alarm recording", color = Alarm)
            OutlinedTextField(value, { value = it }, singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                visualTransformation = clockDisplay,
                label = { Text("$chosen   ·   HH:mm:ss") })
        }
    },confirmButton = {
        TextButton(enabled = target != null && target in 1..System.currentTimeMillis(),
            onClick = { seek(target!!) }) { Text("Play") }
    },dismissButton = { TextButton(onClick = close) { Text("Cancel") } })
}

// Feed owns one window across rotations and both timeline layouts.
internal class TimelineWindow(val day: LocalDate) {
    val begin = day.millis()
    val end = day.plusDays(1).millis()
    var span by mutableLongStateOf(end - begin)
        private set
    var center by mutableLongStateOf((begin + end) / 2)
    val fineSpan get() = span / 2
    val left get() = (center - span/2).coerceIn(begin, end - span)

    // Gestures use fractions of the current axis length. The window itself stays in milliseconds.
    fun transform(focus: Float, pan: Float, zoom: Float) {
        val next = (span / zoom).toLong().coerceIn(60000, end - begin)
        center = (left + ((span - next) * focus - pan * span).toLong())
            .coerceIn(begin, end - next) + next/2
        span = next
    }
}

// Keep clock text upright. Only the time axis and the cross axis swap.
internal enum class TimelineAxis {
    Horizontal, Vertical;

    fun along(point: Offset) = if (this == Vertical) point.y else point.x
    fun length(size: IntSize) = if (this == Vertical) size.height else size.width
    fun fraction(point: Offset, size: IntSize) = along(point) / length(size)
    fun timestamp(point: Offset, size: IntSize, origin: Long, span: Long) =
        origin + (along(point).toDouble() / length(size) * span).toLong()
    fun point(time: Float, cross: Float) = if (this == Vertical) Offset(cross, time) else Offset(time, cross)
    fun extent(time: Float, cross: Float) = if (this == Vertical) Size(cross, time) else Size(time, cross)
}

private val clockWidth = 60.dp
private val preferredTrackWidth = 72.dp

// Use the total spare width, since the fitted picture can shift away from the rail.
internal fun fullscreenTimelineWidth(width: Dp, height: Dp, aspect: Float): Dp =
    (width - height * aspect).coerceIn(36.dp, clockWidth + preferredTrackWidth)

// Only the clock labels turn sideways in tight layouts. Keep time increasing downward.
private fun Modifier.sideways() = layout { measurable, constraints ->
    val clocks = measurable.measure(Constraints.fixed(constraints.maxHeight, constraints.maxWidth))
    layout(clocks.height, clocks.width) {
        clocks.placeWithLayer((clocks.height - clocks.width) / 2, (clocks.width - clocks.height) / 2) {
            rotationZ = 90f
        }
    }
}

@Composable
internal fun Timeline(window: TimelineWindow, stamp: Long, ranges: List<JSONObject>,
                      events: List<JSONObject>, seek: (Long) -> Unit, side: TimelineSide? = null,
                      timelineWidth: Dp = 0.dp) {
    val vertical = side != null
    val axis = if (vertical) TimelineAxis.Vertical else TimelineAxis.Horizontal
    val day = window.day
    val begin = window.begin
    val end = window.end
    val left = window.left
    val latestSeek by rememberUpdatedState(seek)
    val latestStamp by rememberUpdatedState(stamp)
    val haptic = LocalHapticFeedback.current
    var preview by remember(day) { mutableStateOf<Long?>(null) }
    val expansion by animateDpAsState(if (preview == null) 0.dp else 24.dp, tween(150), label = "Fine search")
    val visibleSpan = if (preview == null) window.span else window.fineSpan
    val visibleLeft = preview?.let { it - visibleSpan / 2 } ?: left
    val gestures = Modifier
        .pointerInput(window, axis) {
            awaitEachGesture {
                val down = awaitFirstDown()
                val length = axis.length(size).toFloat()
                val origin = window.left
                val span = window.span
                val limit = min(System.currentTimeMillis(), end - 1).coerceAtLeast(begin)
                fun at(point: Offset) = axis.timestamp(point, size, origin, span).coerceIn(begin, limit)
                // Until timeout, leave movement and multi-touch to the normal pan/pinch detector.
                val finished = withTimeoutOrNull(viewConfiguration.longPressTimeoutMillis) {
                    while (true) {
                        val change = awaitPointerEvent().changes.singleOrNull() ?: break
                        if (change.isConsumed || (change.position - down.position).getDistance() > viewConfiguration.touchSlop) break
                        if (!change.pressed) {
                            change.consume()
                            latestSeek(at(change.position))
                            break
                        }
                    }
                    true
                }
                if (finished != null) return@awaitEachGesture

                val playhead = (latestStamp - origin).toFloat() / span * length
                val start = if (playhead in 0f..length && abs(playhead - axis.along(down.position)) <= 8.dp.toPx())
                    latestStamp else at(down.position)
                val scrub = FineScrub(start, begin, limit)
                preview = scrub.stamp
                try {
                    haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                    while (true) {
                        // Claim the drag before the transform detector sees it.
                        val event = awaitPointerEvent(PointerEventPass.Initial)
                        val change = event.changes.singleOrNull()
                        if (change == null || change.isConsumed || change.id != down.id) {
                            event.changes.forEach { it.consume() }
                            break
                        }
                        change.consume()
                        val delta = axis.along(change.position - change.previousPosition) / density
                        scrub.move(delta, change.uptimeMillis - change.previousUptimeMillis)
                        preview = scrub.stamp
                        if (!change.pressed) {
                            if (scrub.stamp !in origin..(origin + span)) window.center = scrub.stamp
                            latestSeek(scrub.stamp)
                            break
                        }
                    }
                } finally {
                    preview = null
                }
            }
        }
        .pointerInput(window, axis) {
            detectTransformGestures { focus, pan, zoom, _ ->
                window.transform(axis.fraction(focus, size), axis.fraction(pan, size), zoom)
            }
        }

    @Composable
    fun BoxScope.Labels(stacked: Boolean = false) {
        for (i in 0..2) {
            val tick = visibleLeft + visibleSpan*i/2
            if (preview != null && tick !in begin until end) continue
            val selected = preview != null && i == 1
            val alignment = when (i) {
                0 -> if (stacked) Alignment.TopCenter else AbsoluteAlignment.CenterLeft
                1 -> Alignment.Center
                else -> if (stacked) Alignment.BottomCenter else AbsoluteAlignment.CenterRight
            }
            Text(time(tick), Modifier.align(alignment), maxLines = 1, overflow = TextOverflow.Ellipsis,
                color = if (selected) Mint else Muted,
                style = if (selected && !vertical) MaterialTheme.typography.titleMedium
                        else MaterialTheme.typography.labelSmall)
        }
    }

    @Composable
    fun Track(modifier: Modifier) {
        Canvas(modifier.clipToBounds().background(Panel)) {
            val length = if (vertical) size.height else size.width
            val depth = if (vertical) size.width else size.height
            fun position(t: Long) = (t-visibleLeft).toFloat() / visibleSpan * length
            val divisions = if (preview == null) 24 else 60
            for (i in 0..divisions) {
                val tick = length*i/divisions
                val major = preview != null && i % 5 == 0
                drawLine(Muted.copy(alpha = if (major) .55f else .22f),
                    axis.point(tick, if (preview != null && !major) depth*.75f else 0f), axis.point(tick, depth))
            }
            val items = ranges + events
            for (alarm in listOf(false,true)) for (r in items) {
                if (r.optBoolean("event") != alarm) continue
                val a = position(r.getLong("start")).coerceAtLeast(0f)
                val b = position(r.optLong("end", r.getLong("start")+1000)).coerceAtMost(length)
                if (b < a) continue
                drawRect(if (alarm) Alarm else Mint.copy(alpha=.55f), axis.point(a, depth*.25f),
                    axis.extent(max(3f,b-a), depth*.5f))
            }
            val cursor = position(preview ?: stamp)
            drawLine(Color.White, axis.point(cursor, 0f), axis.point(cursor, depth), 2.dp.toPx())
        }
    }

    if (vertical) {
        // Both the clock labels and the track accept touches, including two-finger zoom.
        Box(Modifier.fillMaxHeight().width(timelineWidth + expansion).background(Color.Black).then(gestures)) {
            val onLeft = side == TimelineSide.Left
            val compact = timelineWidth < clockWidth + 48.dp
            val labelsWidth = if (compact) 20.dp else clockWidth
            Box(Modifier.fillMaxHeight().width(labelsWidth)
                .align(if (onLeft) AbsoluteAlignment.CenterRight else AbsoluteAlignment.CenterLeft)
                .then(if (compact) Modifier.sideways() else Modifier)) { Labels(stacked = !compact) }
            Track(Modifier.fillMaxHeight().width(timelineWidth - labelsWidth + expansion)
                .align(if (onLeft) AbsoluteAlignment.CenterLeft else AbsoluteAlignment.CenterRight))
        }
    } else {
        Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp)) {
            Box(Modifier.fillMaxWidth()) { Labels() }
            Track(Modifier.fillMaxWidth().height(48.dp + expansion).then(gestures))
        }
    }
}
