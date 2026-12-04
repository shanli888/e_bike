package com.wepower.bike_computer

import android.Manifest
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.drawable.Icon
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import java.util.Locale

/**
 * 控制中心（快捷设置）里的骑行磁贴。
 *
 * 点击行为：未开始 → 开始/恢复骑行；记录中 → 暂停；暂停 → 继续。
 * 磁贴副标题实时显示「时长 · 里程」，数据直接读前台服务的内存快照，
 * 避免再开一条 Dart 通道。服务每次 emitState 都会请求本磁贴刷新。
 */
class RideTileService : TileService() {

    companion object {
        /** 服务状态变化时调用，让系统重新绑定并刷新磁贴文案。 */
        fun requestUpdate(context: Context) {
            TileService.requestListeningState(
                context,
                ComponentName(context, RideTileService::class.java),
            )
        }

        private fun formatClock(ms: Long): String {
            val total = (ms / 1000).coerceAtLeast(0)
            val h = total / 3600
            val m = (total % 3600) / 60
            val s = total % 60
            return if (h > 0) {
                String.format(Locale.getDefault(), "%d:%02d:%02d", h, m, s)
            } else {
                String.format(Locale.getDefault(), "%02d:%02d", m, s)
            }
        }
    }

    override fun onTileAdded() {
        super.onTileAdded()
        refreshTile()
    }

    override fun onStartListening() {
        super.onStartListening()
        refreshTile()
    }

    override fun onClick() {
        super.onClick()
        runUnlocked { handleClick() }
    }

    private fun runUnlocked(action: () -> Unit) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            unlockAndRun(action)
        } else {
            // 低版本没有 unlockAndRun；锁屏上的磁贴点击由系统自行处理，
            // 这里直接执行（若系统不允许，点击不会到达这里）。
            action()
        }
    }

    private fun handleClick() {
        if (!canRecord()) {
            openApp()
            refreshTile()
            return
        }

        val service = RideTrackingBridge.service
        val state = service?.stateMap()?.get("state") as? String
            ?: RideTrackingService.STATE_IDLE
        when (state) {
            RideTrackingService.STATE_RECORDING -> service?.pauseTracking()
            RideTrackingService.STATE_PAUSED -> service?.resumeTracking()
            else -> startRide()
        }
        // 服务状态变化会再触发一次刷新；这里先即时反馈。
        refreshTile()
    }

    private fun canRecord(): Boolean {
        val locationOk = checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED
        val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        return locationOk && notificationManager.areNotificationsEnabled()
    }

    private fun startRide() {
        val action = if (RideTrackingService.hasPendingRide(this)) {
            RideTrackingService.ACTION_RESTORE
        } else {
            RideTrackingService.ACTION_START
        }
        val intent = Intent(this, RideTrackingService::class.java).setAction(action)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
    }

    private fun openApp() {
        val intent = Intent(this, MainActivity::class.java).addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
        )
        startActivity(intent)
    }

    private fun refreshTile() {
        val tile = qsTile ?: return
        tile.icon = Icon.createWithResource(this, R.mipmap.ic_launcher)

        if (!canRecord()) {
            tile.state = Tile.STATE_UNAVAILABLE
            tile.label = "骑行记录"
            tile.subtitle = "需定位/通知权限"
            tile.updateTile()
            return
        }

        val snapshot = RideTrackingBridge.service?.stateMap()
        val state = snapshot?.get("state") as? String ?: RideTrackingService.STATE_IDLE
        when (state) {
            RideTrackingService.STATE_RECORDING -> {
                tile.state = Tile.STATE_ACTIVE
                tile.label = "骑行中"
                tile.subtitle = metricText(snapshot)
            }
            RideTrackingService.STATE_PAUSED -> {
                tile.state = Tile.STATE_INACTIVE
                tile.label = "已暂停"
                tile.subtitle = metricText(snapshot)
            }
            else -> {
                tile.state = Tile.STATE_INACTIVE
                tile.label = "开始骑行"
                tile.subtitle = if (RideTrackingService.hasPendingRide(this)) {
                    "点击恢复上次骑行"
                } else {
                    "点击开始记录"
                }
            }
        }
        tile.updateTile()
    }

    private fun metricText(snapshot: Map<String, Any?>?): String {
        val elapsedMs = (snapshot?.get("elapsedMs") as? Number)?.toLong() ?: 0L
        val distanceKm = (snapshot?.get("distanceKm") as? Number)?.toDouble() ?: 0.0
        return "${formatClock(elapsedMs)} · ${String.format(Locale.getDefault(), "%.2f", distanceKm)} km"
    }
}
