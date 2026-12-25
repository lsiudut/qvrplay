package io.github.lsiudut.qvrplay

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.SystemClock
import android.view.Surface
import androidx.media3.container.NalUnitUtil
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ChannelResult
import kotlinx.coroutines.channels.trySendBlocking
import kotlinx.coroutines.selects.onTimeout
import kotlinx.coroutines.selects.select
import org.json.JSONObject
import java.nio.ByteBuffer
import kotlin.math.abs

object Native {
    init { System.loadLibrary("qvrplay_android") }
    @JvmStatic external fun call(input: String, sink: Consumer?): String
}

fun interface Consumer {
    fun frame(bytes: ByteArray, stamp: Long, hevc: Boolean): Boolean
}

fun request(body: JSONObject, sink: Consumer? = null): JSONObject {
    val result = JSONObject(Native.call(body.toString(), sink))
    if (result.has("error")) error(result.getString("error"))
    return result
}

data class Packet(val bytes: ByteArray, val stamp: Long, val hevc: Boolean)

class VideoConfig(val mime: String, val width: Int, val height: Int, val csd: List<ByteArray>) {
    fun mediaFormat(): MediaFormat {
        require(width in 1..8192 && height in 1..8192)
        return MediaFormat.createVideoFormat(mime, width, height).apply {
            csd.forEachIndexed { index, bytes -> setByteBuffer("csd-$index", ByteBuffer.wrap(bytes)) }
        }
    }
}

// Parameter sets may arrive separately. Keep only the small configuration
// NALs, preserving Annex B start codes for both MediaCodec and MediaMuxer.
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class StreamFormat {
    private val sets = mutableMapOf<Int, ByteArray>()
    var key = false
        private set

    fun inspect(p: Packet): VideoConfig? {
        val b = p.bytes
        key = false
        var start = NalUnitUtil.findNalUnit(b, 0, b.size, BooleanArray(3))
        while (start + 3 < b.size) {
            val header = start + 3
            val type = if (p.hevc) (b[header].toInt() shr 1) and 63 else b[header].toInt() and 31
            if (if (p.hevc) type in 16..21 else type == 5) key = true
            val next = NalUnitUtil.findNalUnit(b, header, b.size, BooleanArray(3))
            if (if (p.hevc) type in 32..34 else type in 7..8) {
                val end = if (next < b.size && b[next - 1].toInt() == 0) next - 1 else next
                require(end - header in 1..65536)
                sets[type] = byteArrayOf(0,0,0,1) + b.copyOfRange(header, end)
            }
            start = next
        }
        if (!key) return null
        val sps = sets[if (p.hevc) 33 else 7] ?: return null
        val pps = sets[if (p.hevc) 34 else 8] ?: return null
        return if (p.hevc) {
            val vps = sets[32] ?: return null
            val info = NalUnitUtil.parseH265SpsNalUnit(sps, 4, sps.size, null)
            VideoConfig("video/hevc", info.width, info.height, listOf(vps + sps + pps))
        } else {
            val info = NalUnitUtil.parseSpsNalUnit(sps, 4, sps.size)
            VideoConfig("video/avc", info.width, info.height, listOf(sps, pps))
        }
    }
}

private class Decoder(val surface: Surface, val from: Long, val show: (Long, Float) -> Unit) {
    private val config = StreamFormat()
    private var codec: MediaCodec? = null
    private var aspect = 16f / 9
    private val info = MediaCodec.BufferInfo()
    private var origin = Long.MIN_VALUE
    private var received = 0
    private var rendered = false

    suspend fun put(p: Packet) {
        if (codec == null) {
            check(++received <= 250) { "No decodable keyframe" }
            val format = config.inspect(p)?.mediaFormat() ?: return
            val w = format.getInteger(MediaFormat.KEY_WIDTH)
            val h = format.getInteger(MediaFormat.KEY_HEIGHT)
            require(w in 1..8192 && h in 1..8192)
            aspect = w.toFloat() / h
            val decoder = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
            codec = decoder
            decoder.configure(format, surface, null, 0)
            decoder.start()
        }
        val c = codec!!
        while (true) {
            currentCoroutineContext().ensureActive()
            drain()
            val index = c.dequeueInputBuffer(10000)
            if (index >= 0) {
                val input = c.getInputBuffer(index)!!
                check(input.remaining() >= p.bytes.size) { "Video frame exceeds decoder capacity" }
                input.put(p.bytes)
                c.queueInputBuffer(index, 0, p.bytes.size, p.stamp * 1000, 0)
                return
            }
        }
    }

    suspend fun drain(waitUs: Long = 0): Boolean {
        val c = codec ?: return false
        while (true) {
            currentCoroutineContext().ensureActive()
            val i = c.dequeueOutputBuffer(info, waitUs)
            if (i == MediaCodec.INFO_TRY_AGAIN_LATER) return false
            if (i < 0) continue
            val stamp = info.presentationTimeUs / 1000
            val display = info.size > 0 && (from == 0L || stamp >= from)
            if (display && from != 0L) {
                val now = SystemClock.elapsedRealtime()
                if (origin == Long.MIN_VALUE || abs(origin + stamp - now) > 2000) origin = now - stamp
                delay((origin + stamp - now).coerceAtLeast(0))
            }
            c.releaseOutputBuffer(i, display)
            if (display) {
                rendered = true
                show(if (from == 0L && abs(stamp - System.currentTimeMillis()) > 86400000)
                    System.currentTimeMillis() else stamp, aspect)
            }
            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return true
        }
    }

    suspend fun finish() {
        val c = codec ?: error("No video at this time")
        withTimeout(3000) {
            while (true) {
                drain()
                val i = c.dequeueInputBuffer(10000)
                if (i >= 0) {
                    c.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                    break
                }
            }
            while (!drain(10000)) currentCoroutineContext().ensureActive()
        }
        check(rendered) { "No video at this time" }
    }
    fun close() { codec?.release() }
}

// A bounded compressed queue lets the decoder drain even during network stalls.
// The native reader may still be waiting on HTTPS when its surface disappears.
@OptIn(ExperimentalCoroutinesApi::class)
internal suspend fun play(body: JSONObject, surface: Surface, meter: StreamMeter, options: PlaybackOptions, show: (Long, Float) -> Unit) = coroutineScope {
    val packets = Channel<Packet>(4)
    val sound = CameraAudio()
    val from = body.getLong("start")
    val reader = launch(Dispatchers.IO) {
        try {
            request(body.put("audio", options.audio), object : Consumer {
                override fun frame(bytes: ByteArray, stamp: Long, hevc: Boolean): Boolean {
                    meter.received(bytes.size)
                    return isActive && packets.trySendBlocking(Packet(bytes, stamp, hevc)).isSuccess
                }

                // Called by the native QVR packet reader for playback only.
                @Suppress("unused")
                fun audio(samples: ShortArray, stamp: Long, rate: Int) {
                    if (isActive) sound.enqueue(samples, stamp, rate)
                }
            })
            packets.close()
        } catch (e: Exception) { packets.close(e) }
    }
    var presented: Long? = null
    val decoder = Decoder(surface, from) { time, ratio ->
        presented = time
        show(time, ratio)
    }
    try {
        withContext(Dispatchers.IO) {
            while (isActive) {
                decoder.drain()
                presented?.let { sound.pump(it, from == 0L) }
                val next = select<ChannelResult<Packet>?> {
                    packets.onReceiveCatching { it }
                    onTimeout(25) { null }
                } ?: continue
                if (next.isClosed) {
                    next.exceptionOrNull()?.let { throw it }
                    decoder.finish()
                    break
                }
                decoder.put(next.getOrThrow())
            }
        }
    } finally {
        packets.cancel()
        reader.cancel()
        sound.close()
        decoder.close()
    }
}
