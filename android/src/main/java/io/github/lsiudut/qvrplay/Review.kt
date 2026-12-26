package io.github.lsiudut.qvrplay

import android.graphics.SurfaceTexture
import android.os.SystemClock
import android.view.Surface
import android.view.TextureView
import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.AbsoluteAlignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.text.style.TextOverflow
import java.util.concurrent.atomic.AtomicLong
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.*
import org.json.JSONObject
import java.time.*
import kotlin.math.*

@Composable
internal fun Feed(session: Long, cameras: List<JSONObject>, index: Int, foreground: Boolean,
                  initial: CameraPosition, full: Boolean, portrait: Boolean,
                  toggle: () -> Unit, videoRatio: (Float) -> Unit,
                  switch: (Int, CameraPosition) -> Unit, back: () -> Unit) {
    val camera = cameras[index]
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val id = camera.getString("id")
    fun command(op: String) = JSONObject().put("op",op).put("session",session).put("id",id)
    var surface by remember { mutableStateOf<Surface?>(null) }
    var texture by remember { mutableStateOf<TextureView?>(null) }
    var aspect by remember { mutableFloatStateOf(16f/9) }
    var zoom by remember { mutableFloatStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }
    var stamp by remember { mutableLongStateOf(if (initial.stamp == 0L) System.currentTimeMillis() else initial.stamp) }
    var start by remember { mutableLongStateOf(initial.stamp) }
    var attempt by remember { mutableIntStateOf(0) }
    // The label refreshes at 5 Hz. Switch using the last presented frame instead.
    val frame = remember { AtomicLong(stamp) }
    var picker by remember { mutableStateOf<CameraPosition?>(null) }
    var freezeFirst by remember { mutableStateOf(initial.paused) }
    var paused by remember { mutableStateOf(false) }
    var status by remember { mutableStateOf("Connecting…") }
    val options = LocalPlayback.current
    val quality = options.quality
    var manualSub by remember(quality) { mutableStateOf(false) }
    val sub = start == 0L && quality.useSub(manualSub)
    val noSub = start == 0L && quality.unavailable(camera.optInt("streams", 0))
    var calendar by remember { mutableStateOf(false) }
    var month by remember { mutableStateOf(YearMonth.now()) }
    var days by remember { mutableStateOf(emptyList<JSONObject>()) }
    var events by remember { mutableStateOf(emptyList<JSONObject>()) }
    var page by remember { mutableIntStateOf(0) }
    var nextPage by remember { mutableIntStateOf(0) }
    var more by remember { mutableStateOf(false) }
    var denied by remember { mutableStateOf(false) }
    var intervalsMissing by remember { mutableStateOf(false) }
    var export by remember { mutableStateOf<Job?>(null) }
    val day = dateAt(stamp)
    val timeline = remember(day) { TimelineWindow(day) }
    var capturing by remember { mutableStateOf(false) }
    val ranges = days.find { it.optLong("day") == day.millis() }?.optJSONArray("ranges")?.rows().orEmpty()
    var motion by remember { mutableStateOf(true) }
    val previews = remember { android.util.LruCache<Long,android.graphics.Bitmap>(64) }
    val alarms = remember(denied, ranges, events, motion) {
        when {
            denied -> ranges.filter { it.optBoolean("event") }
            motion -> events.filter { it.optBoolean("motion") }
            else -> events
        }
    }
    val notifications = LocalNotifications.current
    fun toast(notice: Notice) {
        notifications.post(notice)
        Toast.makeText(context, notice.text, Toast.LENGTH_SHORT).show()
    }
    fun capture(copy: Boolean) {
        // Read the displayed surface on tap, before any work is queued.
        val bitmap = runCatching { texture?.bitmap }.getOrNull() ?: return toast(Notice.NoFrame)
        capturing = true
        scope.launch {
            try {
                if (copy) {
                    copyFrame(context, bitmap)
                    if (android.os.Build.VERSION.SDK_INT >= 33) notifications.post(Notice.FrameCopied)
                    else toast(Notice.FrameCopied)
                } else {
                    withContext(Dispatchers.IO) { saveMedia(context, bitmap) }
                    toast(Notice.SnapshotSaved)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                toast(if (copy) Notice.CopyFailed else Notice.SnapshotFailed)
            } finally {
                bitmap.recycle()
                capturing = false
            }
        }
    }
    fun position(at: Long = frame.get()) = cameraPosition(start == 0L, paused || freezeFirst, at)
    fun openPicker() {
        if (cameras.size < 2) return
        // Keep the displayed clock on the last frame. Zero only means live to QVR.
        stamp = frame.get()
        picker = position(stamp)
    }
    fun seek(t: Long) {
        freezeFirst = false
        start = t
        stamp = if (t == 0L) System.currentTimeMillis() else t
        frame.set(stamp)
        paused = false
        attempt++
        calendar = false
    }

    val holdingReplay = picker != null
    var meter by remember { mutableStateOf<StreamMeter?>(null) }
    var stats by remember(meter) { mutableStateOf(StreamStats()) }
    LaunchedEffect(meter, paused, foreground, holdingReplay) {
        val current = meter ?: return@LaunchedEffect
        if (!foreground || paused || holdingReplay) return@LaunchedEffect
        while (isActive) {
            stats = current.stats(SystemClock.elapsedRealtime())
            delay(250)
        }
    }
    LaunchedEffect(surface,attempt,foreground,paused,sub,noSub,holdingReplay,options.audio) {
        meter = null
        val output = surface ?: return@LaunchedEffect
        if (!foreground || paused || holdingReplay) return@LaunchedEffect
        if (noSub) {
            status = "Substream unavailable"
            return@LaunchedEffect
        }
        var position = if (start == 0L) 0L else stamp
        var retries = 0
        while (isActive) {
            status = "Connecting…"
            val body = command("play").put("start",position).put("sub",sub)
                .put("end",min(System.currentTimeMillis(),position+3600000))
            try {
                val current = StreamMeter(SystemClock.elapsedRealtime())
                meter = current
                play(body, output, current, options) { t, ratio ->
                    current.presented(SystemClock.elapsedRealtime(), t)
                    frame.set(t)
                    if (status.isNotEmpty() || abs(t - stamp) >= 200) stamp = t
                    aspect = ratio
                    videoRatio(ratio)
                    status = ""
                    retries = 0
                    if (freezeFirst) {
                        freezeFirst = false
                        paused = true
                        // Stop the decoder before another queued frame can render.
                        this@LaunchedEffect.cancel()
                    }
                }
                meter = null
                if (position != 0L && stamp >= body.getLong("end")-1000 && stamp < System.currentTimeMillis()-2000) {
                    position = stamp + 1
                    continue
                }
                status = "End of recording"
                break
            } catch (e: TimeoutCancellationException) {
                meter = null
                status = Notice.DecoderTimeout.text
                notifications.post(Notice.DecoderTimeout)
                break
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                meter = null
                status = e.message ?: "Could not decode stream"
                // A just-frozen live frame may not be indexed by QVR yet.
                // Retry the same instant, never substitute a current live feed.
                val recent = position != 0L && System.currentTimeMillis() - position in 0L..10000L
                if (recent && retries < 2) {
                    status = "Waiting for recording…"
                    delay(1500L * ++retries)
                    continue
                }
                if (position != 0L || ++retries > 3) {
                    notifications.post(if (position == 0L) Notice.LiveFailed else Notice.ReplayFailed)
                    break
                }
                delay(1500L * retries)
            }
        }
    }

    LaunchedEffect(day, calendar) { if (!calendar) month = YearMonth.from(day) }
    LaunchedEffect(month, foreground) {
        if (!foreground) return@LaunchedEffect
        days = emptyList()
        while (isActive) {
            val result = runCatching { withContext(Dispatchers.IO) {
                request(command("calendar").put("days",dates(month))).getJSONArray("days").rows()
            } }
            ensureActive()
            if (result.isFailure && !intervalsMissing) notifications.post(Notice.Calendar)
            intervalsMissing = result.isFailure
            if (result.isSuccess) days = result.getOrThrow()
            if (month != YearMonth.now() || intervalsMissing) break
            delay(60000)
        }
    }
    LaunchedEffect(day) { page = 0; events = emptyList(); more = false }
    LaunchedEffect(day,page,foreground) {
        if (!foreground) return@LaunchedEffect
        while (isActive) {
            val result = runCatching { withContext(Dispatchers.IO) {
                request(command("alerts").put("begin",day.millis()).put("offset",page)
                    .put("end",min(day.plusDays(1).millis()-1,System.currentTimeMillis())))
            } }
            ensureActive()
            if (result.isFailure && !denied) notifications.post(Notice.Logs)
            denied = result.isFailure
            if (denied) break
            val data = result.getOrThrow()
            val rows = data.getJSONArray("entries").rows()
            events = if (page == 0) rows else (events + rows).distinctBy { it.optString("key") }
            nextPage = data.optInt("next")
            more = data.optBoolean("more") && nextPage > page
            if (day != LocalDate.now() || page != 0) break
            delay(20000)
        }
    }

    Column(Modifier.fillMaxSize()) {
        if (!full) Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            TextButton(onClick = back) { Text("‹  Back") }
            TextButton(onClick = ::openPicker, enabled = cameras.size > 1, modifier = Modifier.weight(1f)) {
                Text(camera.getString("name"), maxLines = 1, overflow = TextOverflow.Ellipsis,
                    style = MaterialTheme.typography.titleMedium, modifier = Modifier.weight(1f, fill = false))
                if (cameras.size > 1) Text("  ▾")
            }
            if (start == 0L && quality == LiveQuality.Auto && camera.optInt("streams",2) >= 2)
                TextButton(onClick = { manualSub = !manualSub }) { Text(if (sub) "Sub" else "Main") }
            PlaybackSettings()
            NotificationBell()
        }
        VideoArea(
            modifier = if (full) Modifier.weight(1f) else Modifier.fillMaxHeight(.32f),
            side = if (full) options.timelineSide else null,
            aspect = aspect,
            timeline = { side, width -> Timeline(timeline, stamp, ranges, alarms, ::seek, side, width) }
        ) {
            val width = min(maxWidth.value,maxHeight.value * aspect).dp
            val height = width / aspect
            AndroidView(modifier = Modifier.size(width,height).graphicsLayer {
                scaleX = zoom; scaleY = zoom; translationX = offset.x; translationY = offset.y
            },factory = { ctx ->
                TextureView(ctx).apply {
                    texture = this
                    surfaceTextureListener = object: TextureView.SurfaceTextureListener {
                        override fun onSurfaceTextureAvailable(t: SurfaceTexture,w:Int,h:Int) { surface = Surface(t) }
                        override fun onSurfaceTextureDestroyed(t: SurfaceTexture): Boolean {
                            surface?.release()
                            surface = null
                            return true
                        }
                        override fun onSurfaceTextureUpdated(t: SurfaceTexture) {}
                        override fun onSurfaceTextureSizeChanged(t: SurfaceTexture,w:Int,h:Int) {}
                    }
                }
            }, update = { it.keepScreenOn = foreground && !paused })
            Box(Modifier.fillMaxSize().pointerInput(width,height,portrait) {
                videoGestures(change = { step ->
                    if (zoom == 1f && cameras.size > 1) switch((index + step + cameras.size) % cameras.size, position())
                }, pullDown = { distance, threshold ->
                    if (portrait && opensPicker(distance.x, distance.y, threshold, zoom)) openPicker()
                }) { focus,pan,scale ->
                    val next = (zoom * scale).coerceIn(1f,8f)
                    val shift = focus - Offset(size.width/2f,size.height/2f)
                    val p = (offset-shift)*(next/zoom) + shift + pan
                    val dx = (next-1)*width.toPx()/2
                    val dy = (next-1)*height.toPx()/2
                    offset = Offset(p.x.coerceIn(-dx,dx),p.y.coerceIn(-dy,dy))
                    zoom = next
                }
            }.pointerInput(Unit) { detectTapGestures(onDoubleTap = {
                zoom = if (zoom == 1f) 2f else 1f; offset = Offset.Zero
            }) })
            if (!paused && status.isNotEmpty())
                Box(Modifier.fillMaxSize().background(Color.Black),contentAlignment = Alignment.Center) {
                    Text(status,Modifier.padding(24.dp),color = Muted)
                }
            val overlay = buildList {
                if (full) add(camera.getString("name"))
                if (options.timestamp) add(time(stamp))
                if (options.bitrate && !paused) add(if (stats.bps < 1000000) "${stats.bps / 1000} kb/s"
                    else "%.2f Mb/s".format(stats.bps / 1000000.0))
            }
            if (overlay.isNotEmpty()) Text(overlay.joinToString("   "),
                Modifier.align(Alignment.TopStart).padding(end = if (full) 48.dp else 0.dp)
                    .background(Color.Black.copy(.55f)).padding(6.dp),
                maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (stats.slow && foreground && !paused && !holdingReplay) {
                Surface(color = Color(0xee281c12), shape = MaterialTheme.shapes.medium) {
                    Column(Modifier.padding(10.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                        Text("Video delayed · Check connection", color = Alarm)
                        if (start == 0L && quality == LiveQuality.Auto && !sub && camera.optInt("streams", 1) > 1)
                            TextButton(onClick = { manualSub = true }) { Text("Switch to substream") }
                    }
                }
            }
            if (full) NotificationBell(Modifier.align(Alignment.TopEnd).background(Color.Black.copy(.55f)))
            TextButton(modifier = Modifier.align(Alignment.BottomEnd).background(Color.Black.copy(.55f)),
                onClick = toggle) { Text(if (full) "Exit" else "Full screen") }
        }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceEvenly) {
            TextButton(modifier = Modifier.weight(1f), contentPadding = PaddingValues(2.dp), onClick = { seek(0) }) { Text(if (start == 0L && !paused) "● Live" else "Live") }
            TextButton(modifier = Modifier.weight(1f), contentPadding = PaddingValues(2.dp), onClick = { seek(stamp-10000) }) { Text("−10") }
            TextButton(modifier = Modifier.weight(1f), contentPadding = PaddingValues(2.dp), onClick = {
                if (paused) seek(frame.get()) else { stamp = frame.get(); paused = true }
            }) { Text(if (paused) "Play" else "Pause") }
            TextButton(modifier = Modifier.weight(1f), contentPadding = PaddingValues(2.dp), onClick = { seek(min(stamp+10000,System.currentTimeMillis())) }) { Text("+10") }
            TextButton(enabled = status.isEmpty() && !capturing, onClick = { capture(false) },
                contentPadding = PaddingValues(2.dp), modifier = Modifier.width(48.dp)) { Text("Snap") }
            TextButton(enabled = status.isEmpty() && !capturing, onClick = { capture(true) },
                contentPadding = PaddingValues(2.dp), modifier = Modifier.width(48.dp)) { Text("Copy") }
        }
        if (!full) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp),verticalAlignment = Alignment.CenterVertically) {
                TextButton(onClick = { calendar = true }) { Text("$day   " + time(stamp) + "  ▾") }
                Spacer(Modifier.weight(1f))
                TextButton(onClick = {
                    if (export != null) { export?.cancel(); return@TextButton }
                    val end = stamp
                    val clip = command("play").put("start",end-30000).put("end",end)
                    export = scope.launch {
                        try {
                            withContext(Dispatchers.IO) { saveMedia(context,clip = clip,active = { isActive }) }
                            toast(Notice.ClipSaved)
                        } catch (_: CancellationException) { }
                        catch (_: Exception) { toast(Notice.ClipFailed) }
                        finally { export = null }
                    }
                }) { Text(if (export == null) "Save last 30s" else "Cancel clip") }
            }
            Timeline(timeline,stamp,ranges,alarms,::seek)
            LazyColumn(Modifier.weight(1f).padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                item {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("Events",Modifier.weight(1f).padding(vertical = 8.dp),style = MaterialTheme.typography.titleMedium)
                        if (!denied) FilterChip(selected = motion, onClick = { motion = !motion },
                            label = { Text(if (motion) "Motion only" else "All events") })
                    }
                    if (intervalsMissing) Text(Notice.Calendar.text,color = Muted)
                    if (denied) Text(Notice.Logs.text,color = Muted)
                    if (alarms.isEmpty()) Text(if (more) "No matching events on this page" else "No matching events", color = Muted)
                }
                items(alarms.size) { i ->
                    val event = alarms[i]
                    val t = event.getLong("start")
                    Surface(onClick = { seek(t-3000) }, shape = MaterialTheme.shapes.medium,color = Panel) {
                        Row(Modifier.fillMaxWidth().padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
                            EventImage(session, id, t, foreground && picker == null, previews)
                            Spacer(Modifier.width(12.dp))
                            Column {
                                Text(time(t), color = Alarm)
                                Text(event.optString("detail","Alarm recording"),maxLines = 3)
                            }
                        }
                    }
                }
                if (more && !denied) item { TextButton(onClick = { page = nextPage }) { Text("Older events") } }
            }
        }
    }
    picker?.let { at ->
        CameraPicker(session, cameras, index, at, foreground, dismiss = { picker = null }) { next ->
            switch(next, at)
        }
    }
    if (calendar) TimeDialog(stamp,month,{ month = it },days,{ calendar = false },::seek)
}

// Keep the TextureView in the same composition slot when switching layouts.
// Fine search can expand over the picture without resizing the decoder surface.
@Composable
private fun VideoArea(
    modifier: Modifier,
    side: TimelineSide?,
    aspect: Float,
    timeline: @Composable (TimelineSide, Dp) -> Unit,
    video: @Composable BoxWithConstraintsScope.() -> Unit
) {
    BoxWithConstraints(modifier.fillMaxWidth().background(Color.Black)) {
        val timelineWidth = fullscreenTimelineWidth(maxWidth, maxHeight, aspect)
        val left = side == TimelineSide.Left
        BoxWithConstraints(
            Modifier.fillMaxSize().absolutePadding(
                left = if (left) timelineWidth else 0.dp,
                right = if (side == TimelineSide.Right) timelineWidth else 0.dp
            ).clipToBounds(),
            contentAlignment = Alignment.Center,
            content = video
        )
        if (side != null) {
            Box(Modifier.align(if (left) AbsoluteAlignment.CenterLeft else AbsoluteAlignment.CenterRight)) {
                timeline(side, timelineWidth)
            }
        }
    }
}
