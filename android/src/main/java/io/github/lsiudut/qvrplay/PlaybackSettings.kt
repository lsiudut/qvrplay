package io.github.lsiudut.qvrplay

import android.content.Context
import androidx.core.content.edit
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource

internal enum class LiveQuality {
    Auto, High, Sub;

    fun useSub(automatic: Boolean) = this == Sub || (this == Auto && automatic)
    fun unavailable(streams: Int) = this == Sub && streams == 1
}

internal enum class TimelineSide { Left, Right }

internal class PlaybackOptions(context: Context) {
    private val prefs = context.getSharedPreferences("playback", Context.MODE_PRIVATE)
    var quality by mutableStateOf(LiveQuality.entries.firstOrNull {
        it.name == prefs.getString("live_quality", null)
    } ?: LiveQuality.Auto)
    var timelineSide by mutableStateOf(TimelineSide.entries.firstOrNull {
        it.name == prefs.getString("timeline_side", null)
    } ?: TimelineSide.Right)
    var audio by mutableStateOf(prefs.getBoolean("audio", false))
    var timestamp by mutableStateOf(prefs.getBoolean("timestamp", true))
    var bitrate by mutableStateOf(prefs.getBoolean("bitrate", false))

    fun save() {
        prefs.edit {
            putString("live_quality", quality.name)
            putString("timeline_side", timelineSide.name)
            putBoolean("audio", audio)
            putBoolean("timestamp", timestamp)
            putBoolean("bitrate", bitrate)
        }
    }
}

internal val LocalPlayback = staticCompositionLocalOf<PlaybackOptions> { error("Missing playback options") }

@Composable
internal fun PlaybackSettings() {
    val options = LocalPlayback.current
    var open by remember { mutableStateOf(false) }
    IconButton(onClick = { open = true }) {
        Icon(painterResource(R.drawable.settings), contentDescription = "Playback settings")
    }
    if (open) AlertDialog(
        onDismissRequest = { open = false },
        title = { Text("Playback settings") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                PlaybackChoice("Live stream", LiveQuality.entries, options.quality) {
                    options.quality = it
                    options.save()
                }
                PlaybackChoice("Fullscreen timeline", TimelineSide.entries, options.timelineSide) {
                    options.timelineSide = it
                    options.save()
                }
                PlaybackToggle("Camera audio", options.audio) { options.audio = it; options.save() }
                PlaybackToggle("Show time", options.timestamp) { options.timestamp = it; options.save() }
                PlaybackToggle("Show video bitrate", options.bitrate) { options.bitrate = it; options.save() }
            }
        },
        confirmButton = { TextButton(onClick = { open = false }) { Text("Done") } }
    )
}

@Composable
private fun <T : Enum<T>> PlaybackChoice(label: String, choices: List<T>, selected: T, change: (T) -> Unit) {
    Text(label, style = MaterialTheme.typography.labelLarge)
    SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
        choices.forEachIndexed { index, choice ->
            SegmentedButton(
                selected = choice == selected,
                onClick = { change(choice) },
                shape = SegmentedButtonDefaults.itemShape(index, choices.size)
            ) { Text(choice.name) }
        }
    }
}

@Composable
private fun PlaybackToggle(label: String, checked: Boolean, change: (Boolean) -> Unit) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f))
        Switch(checked, onCheckedChange = change)
    }
}
