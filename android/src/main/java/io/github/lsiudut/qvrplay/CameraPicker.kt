package io.github.lsiudut.qvrplay

import android.graphics.Bitmap
import android.util.LruCache
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay
import org.json.JSONObject

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun CameraPicker(
    session: Long, cameras: List<JSONObject>, current: Int, at: CameraPosition,
    foreground: Boolean, dismiss: () -> Unit, select: (Int) -> Unit
) {
    // Use the same source for previews and the destination stream.
    val live = at.stamp == 0L
    val quality = if (live) LocalPlayback.current.quality else LiveQuality.Auto
    val cache = remember(at, quality) { LruCache<String, Bitmap>(48) }
    val others = remember(cameras, current) { cameras.indices.filter { it != current } }
    val height = LocalWindowInfo.current.containerSize.height
    val maxHeight = with(LocalDensity.current) { height.toDp() * .58f }
    ModalBottomSheet(onDismissRequest = dismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = Panel, scrimColor = Color.Black.copy(alpha = .25f)) {
        Column(Modifier.fillMaxWidth().heightIn(max = maxHeight).padding(horizontal = 16.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text("Switch camera", style = MaterialTheme.typography.titleLarge)
                    Text(if (live) "● Live" else "Paused  ·  " + dateAt(at.stamp) + "  " + time(at.stamp),
                        color = Mint, style = MaterialTheme.typography.labelLarge)
                }
                TextButton(onClick = dismiss) { Text("Cancel") }
            }
            LazyVerticalGrid(
                columns = GridCells.Adaptive(144.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp),
                contentPadding = PaddingValues(vertical = 14.dp)
            ) {
                items(others.size, key = { others[it] }) { slot ->
                    val next = others[slot]
                    val cam = cameras[next]
                    val id = cam.getString("id")
                    val streams = cam.optInt("streams", 0)
                    var image by remember(id, quality) { mutableStateOf(cache.get(id)) }
                    var loaded by remember(id, quality) { mutableStateOf(image != null) }
                    LaunchedEffect(foreground, id, quality) {
                        if (!foreground || loaded) return@LaunchedEffect
                        delay(180)
                        image = preview(session, id, at.stamp, quality, streams)
                        image?.let { cache.put(id, it) }
                        loaded = true
                    }
                    Surface(onClick = { select(next) }, shape = MaterialTheme.shapes.medium,
                        color = MaterialTheme.colorScheme.background) {
                        Column {
                            Box(Modifier.fillMaxWidth().aspectRatio(16f/9).background(Color.Black),
                                contentAlignment = Alignment.Center) {
                                val bitmap = image
                                when {
                                    bitmap != null -> Image(bitmap.asImageBitmap(), null,
                                        Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
                                    quality.unavailable(streams) -> Text("Substream unavailable", color = Alarm)
                                    loaded -> Text("No preview", color = Muted)
                                    else -> CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                                }
                            }
                            Text(cam.getString("name"), Modifier.padding(10.dp), maxLines = 1,
                                overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.titleSmall)
                        }
                    }
                }
            }
        }
    }
}
