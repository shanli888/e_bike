package com.wepower.bike_computer

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.location.Location
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val channelName = "bike_computer/system_settings"
    private val gpxChannelName = "bike_computer/gpx"
    private val backupChannelName = "bike_computer/backup"
    private val notificationChannelName = "bike_computer/ride_notification"
    private val trackingChannelName = "bike_computer/ride_tracking"
    private val trackingEventChannelName = "bike_computer/ride_tracking_events"
    private val navigationIntentChannelName = "bike_computer/navigation_intent"
    private val requestOpenGpx = 2001
    private val requestSaveGpx = 2002
    private val requestOpenBackup = 2003
    private val requestSaveBackup = 2004
    private val requestRideNotification = 3001

    // 骑行状态通知渠道 / ID：与 geolocator 自己的 IMPORTANCE_NONE 后台通知分开，
    // 这一条是用户可见的「距离 · 时长 · 均速 · 状态」。
    private val rideNotificationId = 20261126
    private val rideNotificationChannelId = "ride_tracking"

    /// 通知权限申请结果回调：参数为是否授予。兼容旧通知补发与前台服务启动两条路径。
    private var pendingAfterNotificationPermission: ((Boolean) -> Unit)? = null

    // SAF 的 onActivityResult 回调可能晚于 Dart 调用，暂存未完成的结果。
    // GPX 与备份共用一套文件操作，避免两套重复逻辑。
    private var pendingFileResult: MethodChannel.Result? = null
    private var pendingFileMode = 0
    private var pendingFileContent: String? = null

    // 微信位置等外部 geo: 调用：冷启动时 Dart 主动 consumePending，
    // 已在前台时通过 onGeoIntent 推送；Dart 确认收到后才清空，避免丢事件。
    private var navigationIntentChannel: MethodChannel? = null
    private var pendingGeoTarget: Map<String, Any>? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        // 必须在 super 之前：FlutterActivity 会在 super.onCreate 里启动 Dart main，
        // 而 main() 会立刻 consumePending，太晚捕获会丢掉冷启动的 geo 目标。
        captureGeoIntent(intent)
        super.onCreate(savedInstanceState)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureGeoIntent(intent)
        val target = pendingGeoTarget ?: return
        navigationIntentChannel?.invokeMethod(
            "onGeoIntent",
            target,
            object : MethodChannel.Result {
                override fun success(result: Any?) { pendingGeoTarget = null }
                override fun error(code: String, message: String?, details: Any?) {}
                override fun notImplemented() {}
            },
        )
    }

    /// 解析 geo:lat,lng / geo:0,0?q=lat,lng(名称) / Intent.EXTRA_LOCATION。
    /// 微信与浏览器分享位置两种写法都会出现，坐标本身即 GCJ-02，不再做坐标转换。
    private fun captureGeoIntent(intent: Intent?) {
        if (intent == null) return
        val uri = intent.data
        val target = if (uri != null && uri.scheme.equals("geo", ignoreCase = true)) {
            parseGeoUri(uri, intent)
        } else {
            parseLocationExtra(intent)
        }
        if (target != null) pendingGeoTarget = target
    }

    private fun parseGeoUri(uri: Uri, intent: Intent): Map<String, Any>? {
        val ssp = uri.schemeSpecificPart ?: return null
        val queryAt = ssp.indexOf('?')
        val path = if (queryAt >= 0) ssp.substring(0, queryAt) else ssp
        val query = if (queryAt >= 0) ssp.substring(queryAt + 1) else ""
        var label = intent.getStringExtra(Intent.EXTRA_TITLE) ?: ""

        var lat: Double? = null
        var lon: Double? = null
        val pair = path.split(",")
        if (pair.size >= 2) {
            lat = pair[0].trim().toDoubleOrNull()
            lon = pair[1].trim().toDoubleOrNull()
        }

        // geo:0,0?q=39.90,116.40(xxx) 是地图类应用最常见的写法。
        val q = query.split("&")
            .firstOrNull { it.startsWith("q=", ignoreCase = true) }
            ?.substring(2)
            ?.let { Uri.decode(it) }
        if (q != null) {
            val qPair = q.split(",")
            if (qPair.size >= 2) {
                val qLat = qPair[0].trim().toDoubleOrNull()
                val rest = qPair[1]
                val paren = rest.indexOf('(')
                val qLon = (if (paren >= 0) rest.substring(0, paren) else rest)
                    .trim().toDoubleOrNull()
                if (lat == null || lon == null || (lat == 0.0 && lon == 0.0)) {
                    lat = qLat
                    lon = qLon
                }
                val close = rest.lastIndexOf(')')
                if (label.isEmpty() && paren >= 0 && close > paren) {
                    label = rest.substring(paren + 1, close)
                }
            }
        }
        return buildGeoTarget(lat, lon, label)
    }

    private fun parseLocationExtra(intent: Intent): Map<String, Any>? {
        val locationExtraKey = "android.intent.extra.LOCATION"
        val location = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(locationExtraKey, Location::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra<Location>(locationExtraKey)
        } ?: return null
        return buildGeoTarget(
            location.latitude,
            location.longitude,
            intent.getStringExtra(Intent.EXTRA_TITLE) ?: "",
        )
    }

    private fun buildGeoTarget(lat: Double?, lon: Double?, label: String): Map<String, Any>? {
        if (lat == null || lon == null) return null
        if (lat !in -90.0..90.0 || lon !in -180.0..180.0) return null
        if (lat == 0.0 && lon == 0.0) return null
        return mapOf("latitude" to lat, "longitude" to lon, "label" to label)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, gpxChannelName)
            .setMethodCallHandler { call, result ->
                if (pendingFileResult != null) {
                    result.error("BUSY", "上一个文件操作尚未完成", null)
                    return@setMethodCallHandler
                }
                when (call.method) {
                    "pickGpx" -> openFile(requestOpenGpx, result)
                    "saveGpx" -> createFile(
                        requestSaveGpx,
                        call.argument<String>("suggestedName") ?: "ride.gpx",
                        call.argument<String>("content") ?: "",
                        "application/gpx+xml",
                        result,
                    )
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, backupChannelName)
            .setMethodCallHandler { call, result ->
                if (pendingFileResult != null) {
                    result.error("BUSY", "上一个文件操作尚未完成", null)
                    return@setMethodCallHandler
                }
                when (call.method) {
                    "pickBackup" -> openFile(requestOpenBackup, result)
                    "saveBackup" -> createFile(
                        requestSaveBackup,
                        call.argument<String>("suggestedName") ?: "ride_backup.json",
                        call.argument<String>("content") ?: "",
                        "application/json",
                        result,
                    )
                    else -> result.notImplemented()
                }
            }

        navigationIntentChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            navigationIntentChannelName,
        )
        navigationIntentChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "consumePending" -> {
                    result.success(pendingGeoTarget)
                    pendingGeoTarget = null
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, notificationChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "show" -> {
                        val title = call.argument<String>("title") ?: "骑行记录中"
                        val text = call.argument<String>("text") ?: ""
                        showRideNotification(title, text)
                        result.success(true)
                    }
                    "hide" -> {
                        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                        nm.cancel(rideNotificationId)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }

        // 骑行前台服务：Dart 下发命令，Service 通过 EventChannel 回推状态。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, trackingChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        withRideNotificationPermission(
                            onGranted = {
                                startRideTracking(RideTrackingService.ACTION_START)
                                result.success(true)
                            },
                            onDenied = { result.success(false) },
                        )
                    }
                    "hasPending" -> result.success(RideTrackingService.hasPendingRide(this))
                    "restore" -> {
                        withRideNotificationPermission(
                            onGranted = {
                                startRideTracking(RideTrackingService.ACTION_RESTORE)
                                result.success(true)
                            },
                            onDenied = { result.success(false) },
                        )
                    }
                    "pause" -> {
                        RideTrackingBridge.service?.pauseTracking()
                        result.success(true)
                    }
                    "resume" -> {
                        RideTrackingBridge.service?.resumeTracking()
                        result.success(true)
                    }
                    "finish" -> result.success(RideTrackingBridge.service?.finish())
                    "discard" -> {
                        RideTrackingBridge.service?.discard()
                        result.success(true)
                    }
                    "getState" -> result.success(RideTrackingBridge.service?.stateMap())
                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, trackingEventChannelName)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    RideTrackingBridge.eventSink = events
                    RideTrackingBridge.service?.stateMap()?.let { events?.success(it) }
                }

                override fun onCancel(arguments: Any?) {
                    RideTrackingBridge.eventSink = null
                }
            })

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // 有些机型（如华为）不允许 App 直接打开蓝牙，
                    // 这时退回到系统蓝牙设置页让用户手动开启
                    "openBluetoothSettings" -> {
                        try {
                            startActivity(
                                Intent(Settings.ACTION_BLUETOOTH_SETTINGS)
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            )
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("UNAVAILABLE", e.message, null)
                        }
                    }

                    else -> result.notImplemented()
                }
            }
    }

    private fun openFile(requestCode: Int, result: MethodChannel.Result) {
        pendingFileResult = result
        pendingFileMode = requestCode
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
        }
        startActivityForResult(intent, requestCode)
    }

    private fun createFile(
        requestCode: Int,
        name: String,
        content: String,
        mimeType: String,
        result: MethodChannel.Result,
    ) {
        pendingFileResult = result
        pendingFileMode = requestCode
        pendingFileContent = content
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mimeType
            putExtra(Intent.EXTRA_TITLE, name)
        }
        startActivityForResult(intent, requestCode)
    }

    /** Android 8+ 启动前台服务必须用 startForegroundService。 */
    private fun startRideTracking(action: String) {
        val intent = Intent(this, RideTrackingService::class.java).apply { this.action = action }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
    }

    /**
     * 通知权限门禁：Android 13+ 首用需要 POST_NOTIFICATIONS；
     * 已授予直接执行，未授予时记下回调，申请结果出来后再继续。
     */
    private fun withRideNotificationPermission(onGranted: () -> Unit, onDenied: () -> Unit) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            pendingAfterNotificationPermission = { granted ->
                if (granted) onGranted() else onDenied()
            }
            requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                requestRideNotification
            )
            return
        }
        onGranted()
    }

    /**
     * 显示 / 更新骑行状态通知。Android 13+ 需要 POST_NOTIFICATIONS 运行时权限，
     * 未授予时先申请，授权回调里补发通知。
     */
    private fun showRideNotification(title: String, text: String) {
        withRideNotificationPermission(
            onGranted = { emitRideNotification(title, text) },
            onDenied = { /* 用户拒绝通知权限：放弃这条通知，不影响记录 */ },
        )
    }

    private fun emitRideNotification(title: String, text: String) {
        val context = applicationContext
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val existing = nm.getNotificationChannel(rideNotificationChannelId)
            // IMPORTANCE_LOW：状态栏可见、不发声、不打扰；已存在则不重复创建。
            if (existing == null) {
                val channel = NotificationChannel(
                    rideNotificationChannelId,
                    "骑行状态",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = "骑行中实时显示距离、时长与速度"
                    setShowBadge(false)
                }
                nm.createNotificationChannel(channel)
            }
        }

        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0
        val contentIntent = launchIntent?.let {
            PendingIntent.getActivity(context, 0, it, flags)
        }

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, rideNotificationChannelId)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(contentIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setAutoCancel(false)
            .setPriority(Notification.PRIORITY_LOW)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            builder.setCategory(Notification.CATEGORY_SERVICE)
        }
        nm.notify(rideNotificationId, builder.build())
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == requestRideNotification) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            val action = pendingAfterNotificationPermission
            pendingAfterNotificationPermission = null
            action?.invoke(granted)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != pendingFileMode) return
        val result = pendingFileResult ?: return
        pendingFileResult = null
        pendingFileMode = 0

        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            // 用户取消：导出返回 false，导入返回 null。
            result.success(if (requestCode == requestSaveGpx || requestCode == requestSaveBackup) false else null)
            pendingFileContent = null
            return
        }

        try {
            val uri: Uri = data.data!!
            when (requestCode) {
                requestOpenGpx, requestOpenBackup -> {
                    val fallback = if (requestCode == requestOpenGpx) "import.gpx" else "backup.json"
                    val name = queryDisplayName(uri) ?: fallback
                    val content = contentResolver.openInputStream(uri)?.use {
                        it.bufferedReader(Charsets.UTF_8).readText()
                    } ?: throw IllegalStateException("无法读取所选文件")
                    result.success(mapOf("name" to name, "content" to content))
                }

                requestSaveGpx, requestSaveBackup -> {
                    val content = pendingFileContent.orEmpty()
                    contentResolver.openOutputStream(uri)?.use {
                        it.write(content.toByteArray(Charsets.UTF_8))
                        it.flush()
                    } ?: throw IllegalStateException("无法写入所选位置")
                    result.success(true)
                }
            }
        } catch (e: Exception) {
            Log.e("FileChannel", "文件操作失败", e)
            result.error("IO_ERROR", e.message ?: "文件操作失败", null)
        } finally {
            pendingFileContent = null
        }
    }

    private fun queryDisplayName(uri: Uri): String? {
        contentResolver.query(uri, null, null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (index >= 0) return cursor.getString(index)
            }
        }
        return null
    }
}
