package io.github.lsiudut.qvrplay

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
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

@Composable
fun Timeline(day: LocalDate, stamp: Long, ranges: List<JSONObject>, events: List<JSONObject>, seek: (Long) -> Unit) {
    val begin = day.millis()
    val end = day.plusDays(1).millis()
    var span by remember(day) { mutableLongStateOf(end - begin) }
    var center by remember(day) { mutableLongStateOf((begin + end) / 2) }
    val left = (center - span/2).coerceIn(begin, end - span)
    val latestLeft by rememberUpdatedState(left)
    val latestSeek by rememberUpdatedState(seek)
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp)) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            for (i in 0..2) Text(time(left + span*i/2), color = Muted, style = MaterialTheme.typography.labelSmall)
        }
        Canvas(Modifier.fillMaxWidth().height(48.dp).background(Panel)
            .pointerInput(day) { detectTapGestures { point ->
                latestSeek(min(System.currentTimeMillis(),latestLeft + (point.x / size.width * span).toLong()))
            } }
            .pointerInput(day) { detectTransformGestures { focus, pan, zoom, _ ->
                val next = (span / zoom).toLong().coerceIn(60000,end-begin)
                center = (latestLeft + ((span-next)*focus.x/size.width - pan.x*span/size.width).toLong())
                    .coerceIn(begin, end-next) + next/2
                span = next
            } }) {
            fun x(t: Long) = (t-left).toFloat() / span * size.width
            for (i in 0..24) drawLine(Muted.copy(alpha=.22f), Offset(size.width*i/24,0f),
                Offset(size.width*i/24,size.height))
            val items = ranges + events
            for (alarm in listOf(false,true)) for (r in items) {
                if (r.optBoolean("event") != alarm) continue
                val a = x(r.getLong("start")).coerceAtLeast(0f)
                val b = x(r.optLong("end", r.getLong("start")+1000)).coerceAtMost(size.width)
                if (b < a) continue
                drawRect(if (alarm) Alarm else Mint.copy(alpha=.55f), Offset(a, size.height*.25f),
                    Size(max(3f,b-a),size.height*.5f))
            }
            drawLine(Color.White, Offset(x(stamp),0f), Offset(x(stamp),size.height), 2.dp.toPx())
        }
    }
}
