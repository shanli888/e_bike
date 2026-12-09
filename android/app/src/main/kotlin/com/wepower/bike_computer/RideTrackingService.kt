package com.wepower.bike_computer

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import io.flutter.plugin.common.EventChannel
import org.json.JSONArray
import org.json.JSONObject
import java.util.Locale
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Dart 与原生骑行服务之间的进程内桥。
 *
 * EventChannel 的 sink 由 MainActivity 在 listen 时挂上；服务在状态变化时
 * 通过 [emit] 推送。服务实例由自身在 onCreate/onDestroy 注册，避免 Activity
 * 持有已销毁的 Service 引用。
 */
object RideTrackingBridge {
    @Volatile
    var service: RideTrackingService? = null

    @Volatile
    var eventSink: EventChannel.EventSink? = null

    fun emit(event: Map<String, Any?>) {
        eventSink?.success(event)
    }
}

/** 一条轨迹点，字段与 Dart 侧 RidePoint / GPX 导出保持一致。 */
data class RideTrackPoint(
    val lat: Double,
    val lon: Double,
    val alt: Double,
    val t: Long,
    val speedKmh: Double,
    val accuracy: Float,
)

/**
 * 骑行记录前台服务。
 *
 * 为什么需要它：Flutter 的 Timer / 定位回调在 App 退到后台后会被冻结，
 * 纯 Dart 方案会出现「时钟不走、轨迹断点」。这里把计时、定位采集和指标
 * 累加全部放在 Android Service 中，配合前台通知 + WakeLock 保证进程存活；
 * Dart 侧只做展示与最终落库。
 */
class RideTrackingService : Service() {
    companion object {
        private const val TAG = "RideTrackingService"
        const val ACTION_START = "com.wepower.bike_computer.RIDE_START"
        const val ACTION_RESTORE = "com.wepower.bike_computer.RIDE_RESTORE"
        const val ACTION_PAUSE = "com.wepower.bike_computer.RIDE_PAUSE"
        const val ACTION_RESUME = "com.wepower.bike_computer.RIDE_RESUME"
        const val ACTION_STOP = "com.wepower.bike_computer.RIDE_STOP"

        const val STATE_IDLE = "idle"
        const val STATE_RECORDING = "recording"
        const val STATE_PAUSED = "paused"

        private const val CHANNEL_ID = "ride_tracking"
        private const val NOTIFICATION_ID = 20261127
        private const val WAKE_LOCK_TAG = "bike_computer:ride_tracking"

        // 快照持久化：进程被划掉/系统回收后，重启时可恢复未结束的骑行
        private const val PREF_SNAPSHOT = "ride_tracking_snapshot"
        private const val KEY_STATE = "state"
        private const val KEY_START_MS = "start_ms"
        private const val KEY_MOVING_MS = "moving_ms"
        private const val KEY_DISTANCE = "distance_km"
        private const val KEY_MAX_SPEED = "max_speed_kmh"
        private const val KEY_ASCENT = "ascent_m"
        private const val KEY_DESCENT = "descent_m"
        private const val KEY_LOW_COUNT = "low_count"
        private const val KEY_LAST_LAT = "last_lat"
        private const val KEY_LAST_LON = "last_lon"
        private const val KEY_LAST_ALT = "last_alt"
        private const val KEY_LAST_POINT_MS = "last_point_ms"
        private const val KEY_POINTS = "points"

        // 与 Dart SpeedAutoPause 一致的迟滞阈值
        private const val PAUSE_BELOW_KMH = 2.5
        private const val RESUME_ABOVE_KMH = 5.0
        private const val PAUSE_AFTER_SAMPLES = 3

        // 测试期临时关闭「低速自动暂停」：停车也持续计时/记点。
        // 需要恢复时改为 true 即可（Dart 侧开关在 RideRecorder 中）。
        private const val AUTO_PAUSE_ENABLED = false

        /** 是否有未结束的骑行快照（Dart 启动时据此决定是否恢复）。 */
        fun hasPendingRide(context: Context): Boolean {
            val raw = context.getSharedPreferences(PREF_SNAPSHOT, Context.MODE_PRIVATE)
                .getString(KEY_STATE, null) ?: return false
            return try {
                val state = JSONObject(raw).optString(KEY_STATE, STATE_IDLE)
                state == STATE_RECORDING || state == STATE_PAUSED
            } catch (e: Exception) {
                Log.e(TAG, "解析骑行快照失败", e)
                false
            }
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private var wakeLock: PowerManager.WakeLock? = null
    private var listening = false

    private var state = STATE_IDLE
    private var startTimeMs = 0L
    private var endTimeMs = 0L
    private var movingMs = 0L
    private var lastTickRealtimeMs = 0L
    private var lastLocation: Location? = null
    private var lastPointTimeMs = 0L

    private var distanceKm = 0.0
    private var maxSpeedKmh = 0.0
    private var ascentM = 0.0
    private var descentM = 0.0
    // 实时坡度：相邻有效点高差/水平距离，EMA 平滑；null 表示暂无有效数据。
    private var slopePercent: Double? = null
    // 高程按 25m 距离窗口取中值，避免逐点差分把 GPS 高程抖动累加成假爬升。
    private val elevationWindow = mutableListOf<Double>()
    private var elevationWindowDistanceM = 0.0
    private var lastWindowAlt: Double? = null
    private var lowSpeedCount = 0
    private var statusText = "未开始"
    private val points = mutableListOf<RideTrackPoint>()

    private val avgSpeedKmh: Double
        get() = if (movingMs > 0) distanceKm / (movingMs / 3_600_000.0) else 0.0

    private val tickRunnable = object : Runnable {
        override fun run() {
            val now = SystemClock.elapsedRealtime()
            val dt = now - lastTickRealtimeMs
            lastTickRealtimeMs = now
            // 系统休眠造成的超长间隔不补算，避免锁屏后时间虚增
            if (state == STATE_RECORDING && dt > 0 && dt < 10_000) {
                movingMs += dt
            }
            // 每秒落一次快照：即使被强制划掉，最多丢 1 秒的时长
            if (state != STATE_IDLE) saveSnapshot()
            refreshNotification()
            emitState()
            handler.postDelayed(this, 1000)
        }
    }

    private val locationListener = object : LocationListener {
        override fun onLocationChanged(location: Location) = handleLocation(location)
        override fun onProviderEnabled(provider: String) {}
        override fun onProviderDisabled(provider: String) {}
        @Suppress("OVERRIDE_DEPRECATION")
        override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}
    }

    override fun onCreate() {
        super.onCreate()
        RideTrackingBridge.service = this
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> startTracking()
            ACTION_RESTORE -> restoreTracking()
            ACTION_PAUSE -> pauseTracking()
            ACTION_RESUME -> resumeTracking()
            ACTION_STOP -> stopTracking()
            else -> Unit
        }
        // 被系统回收后尝试重建；未结束的骑行由快照恢复。
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        handler.removeCallbacks(tickRunnable)
        // 系统回收时兜底保存；finish/discard 已清除快照不会误写
        if (state != STATE_IDLE) saveSnapshot()
        stopLocationUpdates()
        releaseWakeLock()
        if (RideTrackingBridge.service === this) RideTrackingBridge.service = null
        super.onDestroy()
    }

    // ---------- 生命周期动作 ----------

    private fun startTracking() {
        if (state != STATE_IDLE) return
        clearSnapshot()
        resetData()
        state = STATE_RECORDING
        startTimeMs = System.currentTimeMillis()
        endTimeMs = 0L
        lastTickRealtimeMs = SystemClock.elapsedRealtime()
        statusText = "正在等待定位…"

        startForeground(NOTIFICATION_ID, buildNotification())
        acquireWakeLock()
        startLocationUpdates()
        handler.removeCallbacks(tickRunnable)
        handler.post(tickRunnable)
        saveSnapshot()
        emitState()
        Log.i(TAG, "骑行记录已启动")
    }

    /**
     * 从快照恢复未结束的骑行。
     *
     * 被划掉期间的时间不计入移动时长（无定位数据），只有恢复后新采样的
     * 时间点才继续累加，避免静止时间虚增里程与时长。
     */
    private fun restoreTracking() {
        if (state != STATE_IDLE) return
        if (!loadSnapshot()) {
            Log.w(TAG, "快照损坏，无法恢复骑行")
            clearSnapshot()
            return
        }
        statusText = "已恢复上次骑行，等待定位…"
        // 自动暂停关闭时，旧快照里的暂停态也转为继续记录，方便测试。
        if (!AUTO_PAUSE_ENABLED && state == STATE_PAUSED) {
            state = STATE_RECORDING
            lowSpeedCount = 0
        }
        // 从恢复时刻重新起算 tick 间隔，跨进程的时间不算移动时长
        lastTickRealtimeMs = SystemClock.elapsedRealtime()

        startForeground(NOTIFICATION_ID, buildNotification())
        acquireWakeLock()
        startLocationUpdates()
        handler.removeCallbacks(tickRunnable)
        handler.post(tickRunnable)
        emitState()
        Log.i(TAG, "骑行记录已从快照恢复：${points.size} 点")
    }

    fun pauseTracking() {
        if (state != STATE_RECORDING) return
        state = STATE_PAUSED
        statusText = "已暂停"
        saveSnapshot()
        refreshNotification()
        emitState()
    }

    fun resumeTracking() {
        if (state != STATE_PAUSED) return
        state = STATE_RECORDING
        lastTickRealtimeMs = SystemClock.elapsedRealtime()
        statusText = "正在记录…"
        saveSnapshot()
        refreshNotification()
        emitState()
    }

    /** 结束骑行并取回完整数据；调用方负责落库，随后服务自行停止。 */
    fun finish(): Map<String, Any?> {
        if (state == STATE_IDLE) return stateMap()
        endTimeMs = System.currentTimeMillis()
        commitElevationWindow()
        val result = stateMap().toMutableMap()
        result["startTimeMs"] = startTimeMs
        result["endTimeMs"] = endTimeMs
        result["points"] = points.map { point ->
            mapOf(
                "lat" to point.lat,
                "lon" to point.lon,
                "alt" to point.alt,
                "t" to point.t,
                "speedKmh" to point.speedKmh,
                "accuracy" to point.accuracy.toDouble(),
            )
        }
        state = STATE_IDLE
        clearSnapshot()
        resetData()
        stopTracking()
        return result
    }

    /** 放弃本次骑行：停止服务且不返回数据。 */
    fun discard() {
        state = STATE_IDLE
        clearSnapshot()
        resetData()
        stopTracking()
    }

    private fun stopTracking() {
        handler.removeCallbacks(tickRunnable)
        stopLocationUpdates()
        releaseWakeLock()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf()
        emitState()
    }

    private fun resetData() {
        startTimeMs = 0L
        endTimeMs = 0L
        movingMs = 0L
        lastLocation = null
        lastPointTimeMs = 0L
        distanceKm = 0.0
        maxSpeedKmh = 0.0
        ascentM = 0.0
        descentM = 0.0
        slopePercent = null
        resetElevationWindow()
        lowSpeedCount = 0
        statusText = "未开始"
        points.clear()
    }

    // ---------- 快照持久化 ----------

    /** 将当前骑行状态与轨迹点写入 SharedPreferences；调用方需自行控制频率。 */
    private fun saveSnapshot() {
        if (state == STATE_IDLE) return
        try {
            val pointArray = JSONArray()
            for (p in points) {
                pointArray.put(
                    JSONObject()
                        .put("lat", p.lat)
                        .put("lon", p.lon)
                        .put("alt", p.alt)
                        .put("t", p.t)
                        .put("speedKmh", p.speedKmh)
                        .put("accuracy", p.accuracy.toDouble()),
                )
            }
            val snapshot = JSONObject()
                .put(KEY_STATE, state)
                .put(KEY_START_MS, startTimeMs)
                .put(KEY_MOVING_MS, movingMs)
                .put(KEY_DISTANCE, distanceKm)
                .put(KEY_MAX_SPEED, maxSpeedKmh)
                .put(KEY_ASCENT, ascentM)
                .put(KEY_DESCENT, descentM)
                .put(KEY_LOW_COUNT, lowSpeedCount)
                .put(KEY_LAST_POINT_MS, lastPointTimeMs)
                .put(KEY_LAST_LAT, lastLocation?.latitude ?: 0.0)
                .put(KEY_LAST_LON, lastLocation?.longitude ?: 0.0)
                .put(KEY_LAST_ALT, lastLocation?.altitude ?: 0.0)
                .put(KEY_POINTS, pointArray)

            getSharedPreferences(PREF_SNAPSHOT, Context.MODE_PRIVATE).edit()
                .putString(KEY_STATE, snapshot.toString())
                .apply()
        } catch (e: Exception) {
            Log.e(TAG, "保存骑行快照失败", e)
        }
    }

    /** 从快照恢复；返回 false 表示没有快照或数据损坏。 */
    private fun loadSnapshot(): Boolean {
        val raw = getSharedPreferences(PREF_SNAPSHOT, Context.MODE_PRIVATE)
            .getString(KEY_STATE, null) ?: return false
        return try {
            val snapshot = JSONObject(raw)
            val savedState = snapshot.optString(KEY_STATE, STATE_IDLE)
            if (savedState != STATE_RECORDING && savedState != STATE_PAUSED) return false

            state = savedState
            startTimeMs = snapshot.optLong(KEY_START_MS, System.currentTimeMillis())
            movingMs = snapshot.optLong(KEY_MOVING_MS, 0L)
            distanceKm = snapshot.optDouble(KEY_DISTANCE, 0.0)
            maxSpeedKmh = snapshot.optDouble(KEY_MAX_SPEED, 0.0)
            ascentM = snapshot.optDouble(KEY_ASCENT, 0.0)
            descentM = snapshot.optDouble(KEY_DESCENT, 0.0)
            lowSpeedCount = snapshot.optInt(KEY_LOW_COUNT, 0)
            lastPointTimeMs = snapshot.optLong(KEY_LAST_POINT_MS, 0L)

            val lat = snapshot.optDouble(KEY_LAST_LAT, Double.NaN)
            val lon = snapshot.optDouble(KEY_LAST_LON, Double.NaN)
            if (!lat.isNaN() && !lon.isNaN()) {
                lastLocation = Location(LocationManager.GPS_PROVIDER).apply {
                    latitude = lat
                    longitude = lon
                    altitude = snapshot.optDouble(KEY_LAST_ALT, 0.0)
                }
                // 快照没有保存未结算窗口，用恢复点重新起一个窗口。
                resetElevationWindow()
                seedElevation(lastLocation!!)
            }

            points.clear()
            val pointArray = snapshot.optJSONArray(KEY_POINTS)
            if (pointArray != null) {
                for (i in 0 until pointArray.length()) {
                    val p = pointArray.getJSONObject(i)
                    points.add(
                        RideTrackPoint(
                            lat = p.optDouble("lat", 0.0),
                            lon = p.optDouble("lon", 0.0),
                            alt = p.optDouble("alt", 0.0),
                            t = p.optLong("t", 0L),
                            speedKmh = p.optDouble("speedKmh", 0.0),
                            accuracy = p.optDouble("accuracy", 0.0).toFloat(),
                        )
                    )
                }
            }
            true
        } catch (e: Exception) {
            Log.e(TAG, "读取骑行快照失败", e)
            false
        }
    }

    private fun clearSnapshot() {
        getSharedPreferences(PREF_SNAPSHOT, Context.MODE_PRIVATE).edit()
            .remove(KEY_STATE)
            .apply()
    }

    // ---------- 定位与指标 ----------

    private fun handleLocation(location: Location) {
        if (state == STATE_IDLE) return
        val accuracy = location.accuracy
        if (accuracy > 100f) {
            statusText = "定位精度差（${accuracy.toInt()} m）"
            emitState()
            return
        }

        val now = System.currentTimeMillis()
        val speedKmh = if (location.hasSpeed() && location.speed >= 0) {
            location.speed * 3.6
        } else {
            0.0
        }

        // GPS 速度自动暂停 / 继续，带迟滞；测试期关闭，停车也持续记录。
        lowSpeedCount = 0
        if (AUTO_PAUSE_ENABLED) {
            if (speedKmh >= RESUME_ABOVE_KMH) {
                if (state == STATE_PAUSED) {
                    state = STATE_RECORDING
                    lastTickRealtimeMs = SystemClock.elapsedRealtime()
                }
            } else if (speedKmh < PAUSE_BELOW_KMH) {
                lowSpeedCount++
                if (lowSpeedCount >= PAUSE_AFTER_SAMPLES && state == STATE_RECORDING) {
                    state = STATE_PAUSED
                }
            }
        }

        val prev = lastLocation
        if (prev == null) {
            seedElevation(location)
        } else if (accuracy <= 50f) {
            val meters = distanceBetween(prev, location)
            // 实时坡度：高差/水平距离，与 Dart 端同口径（3~200m、±100%、EMA 0.7/0.3）。
            if (meters >= 3 && meters <= 200 &&
                location.hasAltitude() && prev.hasAltitude()) {
                val raw = ((location.altitude - prev.altitude) / meters * 100.0)
                    .coerceIn(-100.0, 100.0)
                if (raw.isFinite()) {
                    slopePercent = if (slopePercent == null) raw
                    else slopePercent!! * 0.7 + raw * 0.3
                }
            }
            if (meters >= 1 && meters < 200) {
                distanceKm += meters / 1000.0
                updateElevation(location, meters)
            }
        }
        if (speedKmh > maxSpeedKmh && speedKmh < 120) maxSpeedKmh = speedKmh

        // 至少移动 3m 记一点；停顿超过 10s 强制记点保留停靠信息
        val moved = prev == null || distanceBetween(prev, location) >= 3
        if (moved || now - lastPointTimeMs > 10_000) {
            points.add(
                RideTrackPoint(
                    lat = location.latitude,
                    lon = location.longitude,
                    alt = location.altitude,
                    t = now,
                    speedKmh = speedKmh,
                    accuracy = accuracy,
                )
            )
            lastPointTimeMs = now
        }

        lastLocation = location
        statusText = if (state == STATE_RECORDING) {
            "正在记录（精度 ${accuracy.toInt()} m）"
        } else {
            "低速自动暂停（精度 ${accuracy.toInt()} m）"
        }
        refreshNotification()
        emitState()
    }

    private fun distanceBetween(a: Location, b: Location): Double {
        val r = 6_371_000.0
        val dLat = Math.toRadians(b.latitude - a.latitude)
        val dLon = Math.toRadians(b.longitude - a.longitude)
        val s = sin(dLat / 2) * sin(dLat / 2) +
            cos(Math.toRadians(a.latitude)) * cos(Math.toRadians(b.latitude)) *
            sin(dLon / 2) * sin(dLon / 2)
        return r * 2 * atan2(sqrt(s), sqrt(1 - s))
    }

    // ---------- 高程累计 ----------

    private fun seedElevation(location: Location) {
        if (location.hasAltitude()) elevationWindow.add(location.altitude)
    }

    private fun updateElevation(location: Location, horizontalM: Double) {
        if (!location.hasAltitude()) return
        val alt = location.altitude
        if (!alt.isFinite() || horizontalM < 3.0) return
        elevationWindow.add(alt)
        elevationWindowDistanceM += horizontalM
        // 稀采样时窗口至少攒 3 点，否则中值滤波退化成单点、噪声挡不住。
        if (elevationWindowDistanceM >= 25.0 && elevationWindow.size >= 3) {
            commitElevationWindow()
        }
    }

    /** 结算当前窗口：取高度中值，只有相邻窗口净高差超过 1.5m 才计入。 */
    private fun commitElevationWindow() {
        if (elevationWindow.isEmpty()) return
        val sorted = elevationWindow.sorted()
        val representative = sorted[sorted.size / 2]
        val previous = lastWindowAlt
        if (previous == null) {
            lastWindowAlt = representative
        } else {
            val dh = representative - previous
            // 哨兵值造成的巨幅跳变：既不累计，也不更新基准。
            if (abs(dh) <= 25.0) {
                if (dh > 1.5) ascentM += dh else if (dh < -1.5) descentM -= dh
                lastWindowAlt = representative
            }
        }
        elevationWindow.clear()
        elevationWindowDistanceM = 0.0
    }

    private fun resetElevationWindow() {
        elevationWindow.clear()
        elevationWindowDistanceM = 0.0
        lastWindowAlt = null
    }

    private fun startLocationUpdates() {
        if (listening) return
        if (checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
            statusText = "未授予定位权限"
            emitState()
            return
        }
        val lm = getSystemService(Context.LOCATION_SERVICE) as LocationManager
        try {
            lm.requestLocationUpdates(
                LocationManager.GPS_PROVIDER,
                1000L,
                1f,
                locationListener,
                Looper.getMainLooper(),
            )
            if (lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER)) {
                lm.requestLocationUpdates(
                    LocationManager.NETWORK_PROVIDER,
                    1000L,
                    1f,
                    locationListener,
                    Looper.getMainLooper(),
                )
            }
            listening = true
        } catch (e: SecurityException) {
            Log.e(TAG, "注册定位监听失败", e)
            statusText = "定位权限异常"
            emitState()
        }
    }

    private fun stopLocationUpdates() {
        if (!listening) return
        val lm = getSystemService(Context.LOCATION_SERVICE) as LocationManager
        try {
            lm.removeUpdates(locationListener)
        } catch (_: SecurityException) {
            // 忽略：权限被撤销时系统已自动停止监听
        }
        listening = false
    }

    // ---------- 保活与通知 ----------

    private fun acquireWakeLock() {
        if (wakeLock != null) return
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, WAKE_LOCK_TAG).apply {
            setReferenceCounted(false)
            // 12 小时超时兜底，防止异常退出后 CPU 一直被唤醒
            acquire(12 * 60 * 60 * 1000L)
        }
    }

    private fun releaseWakeLock() {
        wakeLock?.let {
            if (it.isHeld) it.release()
        }
        wakeLock = null
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (nm.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "骑行记录",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "后台持续记录骑行轨迹与计时"
            setShowBadge(false)
        }
        nm.createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0
        val contentIntent = launchIntent?.let { PendingIntent.getActivity(this, 0, it, flags) }

        val title = if (state == STATE_PAUSED) "骑行已暂停" else "骑行记录中"
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(notificationText())
            .setContentIntent(contentIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setAutoCancel(false)
            .setCategory(Notification.CATEGORY_SERVICE)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        return builder.build()
    }

    private fun notificationText(): String {
        val seconds = (movingMs / 1000).toInt()
        val hours = seconds / 3600
        val minutes = (seconds % 3600) / 60
        val secs = seconds % 60
        val clock = if (hours > 0) {
            String.format(Locale.getDefault(), "%d:%02d:%02d", hours, minutes, secs)
        } else {
            String.format(Locale.getDefault(), "%02d:%02d", minutes, secs)
        }
        return String.format(
            Locale.getDefault(),
            "%.2f km · %s · 均速 %.1f km/h",
            distanceKm,
            clock,
            avgSpeedKmh,
        )
    }

    private fun refreshNotification() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(NOTIFICATION_ID, buildNotification())
    }

    /** 供 MethodChannel / EventChannel 读取当前快照。 */
    fun stateMap(): Map<String, Any?> = mapOf(
        "state" to state,
        "elapsedMs" to movingMs,
        "distanceKm" to distanceKm,
        "avgSpeedKmh" to avgSpeedKmh,
        "maxSpeedKmh" to maxSpeedKmh,
        "ascentM" to ascentM,
        "descentM" to descentM,
        "slopePercent" to slopePercent,
        "status" to statusText,
        "startTimeMs" to startTimeMs,
        "pointsCount" to points.size,
    )

    private fun emitState() {
        val event = stateMap()
        // EventSink 与快捷设置磁贴都必须在主线程调用
        if (Looper.myLooper() == Looper.getMainLooper()) {
            RideTrackingBridge.emit(event)
            RideTileService.requestUpdate(this)
        } else {
            handler.post {
                RideTrackingBridge.emit(event)
                RideTileService.requestUpdate(this@RideTrackingService)
            }
        }
    }
}
