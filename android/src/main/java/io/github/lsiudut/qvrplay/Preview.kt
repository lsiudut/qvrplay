package io.github.lsiudut.qvrplay

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.Image
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.SystemClock
import androidx.compose.foundation.Image as Picture
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import org.json.JSONObject
import kotlin.math.max
import kotlin.math.roundToInt

// Shared across navigation, including in-flight blocking reads from a previous screen.
private val slots = Semaphore(2)
private const val WIDTH = 224

internal suspend fun preview(session: Long, id: String, stamp: Long,
                             quality: LiveQuality = LiveQuality.Auto, streams: Int = 0): Bitmap? {
    if (stamp == 0L && quality.unavailable(streams)) return null
    return slots.withPermit {
        withContext(Dispatchers.IO) {
            ensureActive()
            val body = JSONObject().put("op", "preview").put("session", session)
                .put("id", id).put("stamp", stamp).put("sub", quality.useSub(streams > 1))
                .put("forceStream", quality != LiveQuality.Auto)
            val decoder = PreviewDecoder(stamp)
            try {
                request(body) { bytes, t, hevc ->
                    if (!isActive) false
                    else if (t == -1L) {
                        decoder.image = smallJpeg(bytes)
                        decoder.image == null
                    } else decoder.accept(Packet(bytes, t, hevc))
                }
                if (isActive && decoder.image == null) decoder.finish()
                decoder.image
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                null
            } finally {
                decoder.close()
            }
        }
    }
}

private fun smallJpeg(bytes: ByteArray): Bitmap? {
    val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
    val size = max(opts.outWidth, opts.outHeight)
    if (size !in 1..16384) return null
    opts.inJustDecodeBounds = false
    opts.inSampleSize = Integer.highestOneBit(max(1, size / WIDTH))
    val source = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts) ?: return null
    val scale = WIDTH.toDouble() / max(source.width, source.height)
    return if (scale >= 1) source else Bitmap.createScaledBitmap(source,
        max(1, (source.width * scale).roundToInt()), max(1, (source.height * scale).roundToInt()), true)
}

// A recorder can grant playback but deny historical snapshots. Decode just
// through the requested moment, sampling only thumbnail pixels from YUV.
private class PreviewDecoder(private val target: Long) {
    var image: Bitmap? = null
    private val config = StreamFormat()
    private var codec: MediaCodec? = null
    private val info = MediaCodec.BufferInfo()

    fun accept(packet: Packet): Boolean {
        if (codec == null) {
            val video = config.inspect(packet) ?: return true
            val format = video.mediaFormat()
            format.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
            val decoder = MediaCodec.createDecoderByType(video.mime)
            codec = decoder
            decoder.configure(format, null, null, 0)
            decoder.start()
        }
        queue(packet)
        return image == null
    }

    private fun queue(packet: Packet?) {
        val c = codec ?: return
        val deadline = SystemClock.elapsedRealtime() + 500
        while (image == null && SystemClock.elapsedRealtime() < deadline) {
            if (read(0)) return
            val i = c.dequeueInputBuffer(10000)
            if (i < 0) continue
            if (packet == null) {
                c.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
            } else {
                c.getInputBuffer(i)!!.put(packet.bytes)
                c.queueInputBuffer(i, 0, packet.bytes.size, packet.stamp * 1000, 0)
                read(5000)
            }
            return
        }
        check(image != null)
    }

    private fun read(wait: Long): Boolean {
        val c = codec ?: return true
        val i = c.dequeueOutputBuffer(info, wait)
        if (i < 0) return false
        try {
            if (info.size > 0 && info.presentationTimeUs / 1000 >= target)
                image = c.getOutputImage(i)?.use { sample(it) }
        } finally { c.releaseOutputBuffer(i, false) }
        return image != null || info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
    }

    fun finish() {
        if (codec == null) return
        queue(null)
        repeat(30) { if (image != null || read(10000)) return }
    }
    fun close() { codec?.release() }
}

private fun sample(frame: Image): Bitmap {
    val crop = frame.cropRect
    val scale = WIDTH.toDouble() / max(crop.width(), crop.height())
    val w = max(1, (crop.width() * scale).roundToInt())
    val h = max(1, (crop.height() * scale).roundToInt())
    val planes = frame.planes
    val buffers = planes.map { it.buffer }
    fun value(n: Int, x: Int, y: Int): Int {
        val b = buffers[n]
        return b.get(b.position() + y * planes[n].rowStride + x * planes[n].pixelStride).toInt() and 255
    }
    fun rgb(v: Int) = ((v + 128) shr 8).coerceIn(0,255)
    val pixels = IntArray(w*h) { i ->
        val x = crop.left + (i % w) * crop.width() / w
        val y = crop.top + (i / w) * crop.height() / h
        val l = 298 * (value(0,x,y) - 16)
        val u = value(1,x/2,y/2) - 128
        val v = value(2,x/2,y/2) - 128
        android.graphics.Color.rgb(rgb(l + 409*v), rgb(l - 100*u - 208*v), rgb(l + 516*u))
    }
    return Bitmap.createBitmap(pixels,w,h,Bitmap.Config.ARGB_8888)
}

@Composable
fun PreviewImage(bitmap: Bitmap?) {
    Box(Modifier.size(92.dp, 56.dp).clip(MaterialTheme.shapes.small).background(Muted.copy(alpha=.09f)),
        contentAlignment = Alignment.Center) {
        if (bitmap == null) Text("—", color = Muted)
        else Picture(bitmap.asImageBitmap(), null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
    }
}

@Composable
fun EventImage(session: Long, id: String, stamp: Long, foreground: Boolean,
               cache: android.util.LruCache<Long, Bitmap>) {
    var image by remember(stamp) { mutableStateOf(cache.get(stamp)) }
    LaunchedEffect(stamp, foreground) {
        if (foreground && image == null) {
            delay(300)
            preview(session,id,stamp)?.let {
                cache.put(stamp,it)
                image = it
            }
        }
    }
    PreviewImage(image)
}
