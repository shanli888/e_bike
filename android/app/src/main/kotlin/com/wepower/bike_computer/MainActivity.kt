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
import android.net.Uri
import android.os.Build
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
    private val notificationChannelName = "bike_computer/ride_notification"
    private val trackingChannelName = "bike_computer/ride_tracking"
    private val trackingEventChannelName = "bike_computer/ride_tracking_events"
    private val requestOpenGpx = 2001
    private val requestSaveGpx = 2002
    private val requestRideNotification = 3001

    // 骑行状态通知渠道 / ID：与 geolocator 自己的 IMPORTANCE_NONE 后台通知分开，
    // 这一条是用户可见的「距离 · 时长 · 均速 · 状态」。
    private val rideNotificationId = 20261126
    private val rideNotificationChannelId = "ride_tracking"

    /// 通知权限申请结果回调：参数为是否授予。兼容旧通知补发与前台服务启动两条路径。
    private var pendingAfterNotificationPermission: ((Boolean) -> Unit)? = null

    // SAF 的 onActivityResult 回调可能晚于 Dart 调用，暂存未完成的结果。
    private var pendingGpxResult: MethodChannel.Result? = null
    private var pendingGpxMode = 0
    private var pendingGpxName: String? = null
    private var pendingGpxContent: String? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, gpxChannelName)
            .setMethodCallHandler { call, result ->
                if (pendingGpxResult != null) {
                    result.error("BUSY", "上一个文件操作尚未完成", null)
                    return@setMethodCallHandler
                }
                when (call.method) {
                    "pickGpx" -> {
                        pendingGpxResult = result
                        pendingGpxMode = requestOpenGpx
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                        }
                        startActivityForResult(intent, requestOpenGpx)
                    }

                    "saveGpx" -> {
                        val name = call.argument<String>("suggestedName")
                            ?: "ride.gpx"
                        val content = call.argument<String>("content") ?: ""
                        pendingGpxResult = result
                        pendingGpxMode = requestSaveGpx
                        pendingGpxName = name
                        pendingGpxContent = content
                        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "application/gpx+xml"
                            putExtra(Intent.EXTRA_TITLE, name)
                        }
                        startActivityForResult(intent, requestSaveGpx)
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
        if (requestCode != pendingGpxMode) return
        val result = pendingGpxResult ?: return
        pendingGpxResult = null
        pendingGpxMode = 0

        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            // 用户取消：导出返回 false，导入返回 null。
            result.success(if (requestCode == requestSaveGpx) false else null)
            return
        }

        try {
            val uri: Uri = data.data!!
            when (requestCode) {
                requestOpenGpx -> {
                    val name = queryDisplayName(uri) ?: "import.gpx"
                    val content = contentResolver.openInputStream(uri)?.use {
                        it.bufferedReader(Charsets.UTF_8).readText()
                    } ?: throw IllegalStateException("无法读取所选文件")
                    result.success(mapOf("name" to name, "content" to content))
                }

                requestSaveGpx -> {
                    val content = pendingGpxContent.orEmpty()
                    contentResolver.openOutputStream(uri)?.use {
                        it.write(content.toByteArray(Charsets.UTF_8))
                        it.flush()
                    } ?: throw IllegalStateException("无法写入所选位置")
                    result.success(true)
                }
            }
        } catch (e: Exception) {
            Log.e("GpxChannel", "文件操作失败", e)
            result.error("IO_ERROR", e.message ?: "文件操作失败", null)
        } finally {
            pendingGpxName = null
            pendingGpxContent = null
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
