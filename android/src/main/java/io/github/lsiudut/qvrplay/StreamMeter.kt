package io.github.lsiudut.qvrplay

internal data class StreamStats(val slow: Boolean = false, val bps: Long = 0)

// The elapsed clock measures delivery. Recorder time may have an arbitrary offset.
internal class StreamMeter(start: Long) {
    private var last = start
    private var stamp: Long? = null
    private var window = start
    private var base = 0L
    private var fallingBehind = false
    private var bytes = 0L
    private var sample = start
    private var bps = 0L

    @Synchronized fun received(size: Int) { bytes += size }

    @Synchronized fun presented(now: Long, time: Long) {
        if (stamp == time) return
        if (stamp == null || now - last >= 4000) {
            window = now
            base = time
            fallingBehind = false
        } else if (now - window >= 6000) {
            val progress = time - base
            fallingBehind = progress in 1 until (now - window) * 7 / 10
            window = now
            base = time
        }
        stamp = time
        last = now
    }

    @Synchronized fun stats(now: Long): StreamStats {
        if (now - sample >= 1500) {
            bps = bytes * 8000 / (now - sample)
            bytes = 0
            sample = now
        }
        return StreamStats(fallingBehind || now - last >= (if (stamp == null) 8000 else 4000), bps)
    }
}
