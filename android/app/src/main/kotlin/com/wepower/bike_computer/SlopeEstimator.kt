package com.wepower.bike_computer

import kotlin.math.abs

/**
 * 基于距离窗口的实时坡度估算器，口径与 Dart 端 lib/services/slope_estimator.dart 一致。
 *
 * 相邻两点直接相减会把 GPS 高程噪声放大成 ±100% 的假坡度；这里累计 [windowM]
 * 水平距离后用窗口内高度中值代表地势，超过 [maxGradePercent] 的结果视为无效，
 * 保留上一有效值而不是钳位成荒谬的陡坡。
 */
class SlopeEstimator(
    private val windowM: Double = 25.0,
    private val maxGradePercent: Double = 45.0,
    private val minSamples: Int = 3,
    private val maxSampleM: Double = 100.0,
    private val minSpeedKmh: Double = 3.0,
    private val smoothing: Double = 0.3
) {
    private val altitudes = mutableListOf<Double>()
    private var distance = 0.0
    private var baselineAlt: Double? = null
    private var smoothed: Double? = null

    val value: Double?
        get() = smoothed

    fun add(altitude: Double, horizontalM: Double, speedKmh: Double? = null): Double? {
        if (altitude.isNaN() || altitude.isInfinite()) return smoothed
        if (speedKmh != null && speedKmh < minSpeedKmh) {
            resetWindow()
            return smoothed
        }
        if (horizontalM <= 0.0) return smoothed
        if (horizontalM > maxSampleM) {
            resetWindow()
            return smoothed
        }

        if (baselineAlt == null) baselineAlt = altitude
        altitudes.add(altitude)
        distance += horizontalM
        if (distance < windowM || altitudes.size < minSamples) return smoothed

        val sorted = altitudes.sorted()
        val representative = sorted[sorted.size / 2]
        val grade = (representative - baselineAlt!!) / distance * 100.0
        resetWindow(keepBaseline = true)
        baselineAlt = representative

        if (grade.isNaN() || grade.isInfinite() || abs(grade) > maxGradePercent) {
            return smoothed
        }
        smoothed = if (smoothed == null) {
            grade
        } else {
            smoothed!! * (1.0 - smoothing) + grade * smoothing
        }
        return smoothed
    }

    fun reset() {
        resetWindow()
        smoothed = null
    }

    private fun resetWindow(keepBaseline: Boolean = false) {
        altitudes.clear()
        distance = 0.0
        if (!keepBaseline) baselineAlt = null
    }
}
