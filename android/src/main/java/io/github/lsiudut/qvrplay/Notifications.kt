package io.github.lsiudut.qvrplay

import android.content.Context
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.dp
import androidx.core.content.edit
import org.json.JSONArray
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter

// Only fixed app messages enter the journal. Keep recorder replies, camera
// names and exception details on their original screen.
internal enum class Notice(val text: String, val error: Boolean = true) {
    SignInFailed("Could not sign in"),
    Credentials("Could not update saved credentials"),
    NoCameras("No cameras are available to this account"),
    LiveFailed("Live stream unavailable after reconnecting"),
    ReplayFailed("Could not play the recording"),
    DecoderTimeout("Decoder timed out"),
    Calendar("Recording intervals unavailable"),
    Logs("Logs unavailable. Showing recorded alarms."),
    NoFrame("No frame available"),
    SnapshotSaved("Saved to Pictures/QVR Play", false),
    FrameCopied("Frame copied", false),
    CopyFailed("Could not copy frame"),
    SnapshotFailed("Snapshot failed"),
    ClipSaved("Saved to Movies/QVR Play", false),
    ClipFailed("Clip unavailable")
}

internal data class Entry(val kind: Notice, val at: Long, val count: Int = 1)

private const val Limit = 100

internal class NotificationCenter(
    initial: List<Entry> = emptyList(),
    newMessages: Boolean = false,
    private val save: (List<Entry>, Boolean) -> Unit = { _, _ -> }
) {
    var entries by mutableStateOf(initial.take(Limit))
        private set
    var unread by mutableStateOf(newMessages && entries.isNotEmpty())
        private set
    var open by mutableStateOf(false)
        private set

    fun post(kind: Notice, at: Long = System.currentTimeMillis()) {
        val last = entries.firstOrNull()
        entries = if (last != null && last.kind == kind && at - last.at in 0L..60_000L)
            listOf(Entry(kind, at, last.count + 1)) + entries.drop(1)
        else listOf(Entry(kind, at)) + entries.take(Limit - 1)
        unread = !open
        save(entries, unread)
    }

    fun show() {
        open = true
        if (unread) {
            unread = false
            save(entries, false)
        }
    }

    fun dismiss() { open = false }

    fun clear() {
        entries = emptyList()
        unread = false
        save(entries, false)
    }
}

private fun loadCenter(context: Context): NotificationCenter {
    val prefs = context.getSharedPreferences("notifications", Context.MODE_PRIVATE)
    val rows = runCatching { JSONArray(prefs.getString("history", "[]")) }.getOrNull()
    val entries = buildList {
        if (rows != null) for (i in 0 until minOf(rows.length(), Limit)) {
            val row = rows.optJSONArray(i) ?: continue
            val kind = Notice.entries.find { it.name == row.optString(0) } ?: continue
            add(Entry(kind, row.optLong(1), row.optInt(2, 1)))
        }
    }
    return NotificationCenter(entries, prefs.getBoolean("unread", false)) { history, unread ->
        val data = JSONArray()
        history.forEach { data.put(JSONArray().put(it.kind.name).put(it.at).put(it.count)) }
        prefs.edit {
            putString("history", data.toString())
            putBoolean("unread", unread)
        }
    }
}

internal val LocalNotifications = staticCompositionLocalOf<NotificationCenter> { error("Missing notification host") }

@Composable
internal fun NotificationHost(content: @Composable () -> Unit) {
    val context = LocalContext.current
    val center = remember { loadCenter(context) }
    CompositionLocalProvider(LocalNotifications provides center) {
        content()
        if (center.open) NotificationSheet(center)
    }
}

@Composable
internal fun NotificationBell(modifier: Modifier = Modifier) {
    val center = LocalNotifications.current
    IconButton(onClick = center::show, modifier = modifier.size(48.dp)) {
        Box {
            Icon(painterResource(R.drawable.bell),
                if (center.unread) "Notifications, unread messages" else "Notifications")
            if (center.unread) Box(Modifier.align(Alignment.TopEnd).offset(2.dp, (-1).dp)
                .size(10.dp).background(Color(0xffff485e), CircleShape))
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun NotificationSheet(center: NotificationCenter) {
    val format = remember { DateTimeFormatter.ofPattern("d MMM yyyy  ·  HH:mm:ss").withZone(ZoneId.systemDefault()) }
    ModalBottomSheet(onDismissRequest = center::dismiss, containerColor = Panel,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp).padding(bottom = 16.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Notifications", Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
                TextButton(onClick = center::dismiss) { Text("Close") }
            }
            if (center.entries.isEmpty()) {
                Text("No notifications yet", Modifier.padding(vertical = 24.dp), color = Muted)
            } else {
                LazyColumn(Modifier.weight(1f, fill = false)) {
                    items(center.entries) { entry ->
                        Row(Modifier.fillMaxWidth().padding(vertical = 12.dp)) {
                            val tint = if (entry.kind.error) Alarm else Mint
                            Column(Modifier.weight(1f)) {
                                Text(entry.kind.text, style = MaterialTheme.typography.bodyLarge)
                                Text((if (entry.kind.error) "Warning" else "Saved") + "  ·  " +
                                    format.format(Instant.ofEpochMilli(entry.at)), color = tint,
                                    style = MaterialTheme.typography.labelMedium)
                            }
                            if (entry.count > 1) Text("×${entry.count}", color = Muted)
                        }
                        HorizontalDivider(color = Muted.copy(alpha = .16f))
                    }
                }
                TextButton(onClick = center::clear, modifier = Modifier.align(Alignment.End)) {
                    Text("Clear history")
                }
            }
        }
    }
}
