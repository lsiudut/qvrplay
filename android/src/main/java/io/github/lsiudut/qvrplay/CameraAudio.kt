package io.github.lsiudut.qvrplay

import android.media.AudioFormat
import android.media.AudioTrack
import java.util.concurrent.ArrayBlockingQueue
import kotlin.math.abs

// Enqueue on the native reader. Only the decoder coroutine touches AudioTrack.
// Drop old sound on congestion and never wait for the output device.
internal class CameraAudio {
    private data class Chunk(val samples: ShortArray, val time: Long, val rate: Int, var offset: Int = 0)
    private val pending = ArrayBlockingQueue<Chunk>(16)
    private var output: AudioTrack? = null
    private var failed = false
    private var current: Chunk? = null

    fun enqueue(samples: ShortArray, time: Long, rate: Int) {
        val chunk = Chunk(samples, time, rate)
        if (!pending.offer(chunk)) {
            pending.poll()
            pending.offer(chunk)
        }
    }

    private fun open(rate: Int): AudioTrack {
        close()
        val format = AudioFormat.Builder().setSampleRate(rate)
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build()
        val minimum = AudioTrack.getMinBufferSize(rate, format.channelMask, format.encoding)
        check(minimum > 0)
        val track = AudioTrack.Builder().setAudioFormat(format)
            .setBufferSizeInBytes(maxOf(rate / 2, minimum)).build()
        output = track
        track.play()
        return track
    }

    fun pump(video: Long, live: Boolean) {
        if (failed) return
        try {
            repeat(8) {
                val chunk = current ?: pending.poll() ?: return
                val delta = chunk.time - video
                // Some live cameras use relative timestamps.
                if (!live || abs(delta) < 86400000) {
                    if (delta < -1000 || delta > 2000) {
                        current = null
                        return@repeat
                    }
                    if (delta > 150) {
                        current = chunk
                        return
                    }
                }
                val track = output?.takeIf { it.sampleRate == chunk.rate } ?: open(chunk.rate)
                val n = track.write(chunk.samples, chunk.offset, chunk.samples.size - chunk.offset,
                    AudioTrack.WRITE_NON_BLOCKING)
                check(n >= 0)
                chunk.offset += n
                current = if (chunk.offset < chunk.samples.size) chunk else null
                if (current != null) return
            }
        } catch (_: RuntimeException) {
            failed = true
            close()
        }
    }

    fun close() {
        output?.release()
        output = null
    }
}
