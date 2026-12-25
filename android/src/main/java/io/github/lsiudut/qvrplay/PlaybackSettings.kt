package io.github.lsiudut.qvrplay

import android.content.Context
import androidx.core.content.edit
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource

internal class PlaybackOptions(context: Context) {
    private val prefs = context.getSharedPreferences("playback", Context.MODE_PRIVATE)
    var audio by mutableStateOf(prefs.getBoolean("audio", false))
    var timestamp by mutableStateOf(prefs.getBoolean("timestamp", true))
    var bitrate by mutableStateOf(prefs.getBoolean("bitrate", false))

    fun save() {
        prefs.edit {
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
            Column {
                PlaybackToggle("Camera audio", options.audio) { options.audio = it; options.save() }
                PlaybackToggle("Show time", options.timestamp) { options.timestamp = it; options.save() }
                PlaybackToggle("Show video bitrate", options.bitrate) { options.bitrate = it; options.save() }
            }
        },
        confirmButton = { TextButton(onClick = { open = false }) { Text("Done") } }
    )
}

@Composable
private fun PlaybackToggle(label: String, checked: Boolean, change: (Boolean) -> Unit) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f))
        Switch(checked, onCheckedChange = change)
    }
}
