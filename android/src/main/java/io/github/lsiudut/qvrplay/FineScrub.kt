package io.github.lsiudut.qvrplay

import kotlin.math.abs
import kotlin.math.roundToLong

// Keep fractional seconds between events. Work in dp so a slow 6 dp drag
// moves one second regardless of screen density or pointer sampling rate.
internal class FineScrub(start: Long, private val first: Long, last: Long) {
    private val lastSecond = (last / 1000).coerceAtLeast(first / 1000)
    private var seconds = (start / 1000).coerceIn(first / 1000, lastSecond).toDouble()
    val stamp get() = seconds.roundToLong() * 1000

    fun move(delta: Float, elapsedMs: Long) {
        val speed = abs(delta) * 1000.0 / elapsedMs.coerceAtLeast(1)
        val acceleration = ((speed - 100) / 900).coerceIn(0.0, 1.0)
        val gain = 1.0 + 29.0 * acceleration * acceleration
        seconds = (seconds + delta * gain / 6).coerceIn(first / 1000.0, lastSecond.toDouble())
    }
}
