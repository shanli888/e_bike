import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import '../models/ride_record.dart';
import 'elevation_gain.dart';
import 'ride_notification.dart';
import 'ride_repository.dart';
import 'ride_tracking_channel.dart';
import 'track_cleanup.dart';

/// 骑行记录状态
enum RideRecordState {
  idle('待记录'),
  recording('记录中'),
  paused('已暂停');

  const RideRecordState(this.label);
  final String label;
}

/// GPS 速度自动暂停判定器（纯逻辑，便于单测）。
///
/// 带迟滞避免红绿灯处反复切换：速度 [pauseBelowKmh] 以下持续
/// [pauseAfterSamples] 个采样点才暂停；速度回到 [resumeAboveKmh] 以上立即继续。
class SpeedAutoPause {
  SpeedAutoPause({
    this.pauseBelowKmh = 2.5,
    this.resumeAboveKmh = 5.0,
    this.pauseAfterSamples = 3,
    this.enabled = true,
  });

  final double pauseBelowKmh;
  final double resumeAboveKmh;
  final int pauseAfterSamples;

  /// 测试期临时关闭：低速不再自动暂停，停车也持续记录。
  final bool enabled;

  int _lowCount = 0;
  int get lowCount => _lowCount;

  void reset() => _lowCount = 0;

  /// 输入一帧速度（km/h），返回建议的状态；null 表示维持现状。
  RideRecordState? feed(double speedKmh) {
    if (!enabled) {
      _lowCount = 0;
      return null;
    }
    if (speedKmh >= resumeAboveKmh) {
      _lowCount = 0;
      return RideRecordState.recording;
    }
    if (speedKmh < pauseBelowKmh) {
      _lowCount++;
      if (_lowCount >= pauseAfterSamples) return RideRecordState.paused;
      return null;
    }
    // 中间速度带：保持当前状态，但清零低速计数（迟滞）。
    _lowCount = 0;
    return null;
  }
}

/// 骑行记录器：一次骑行的开始 / 暂停 / 继续 / 结束状态机。
///
/// 自己管理一条独立的定位流（bestForNavigation, 1s），与 GpsService 的测速流
/// 解耦——这样无论速度来源是蓝牙还是 GPS，只要用户点了「开始骑行」就能记录
/// 轨迹。定位权限在服务内检查，失败通过 [status] 暴露给 UI。
///
/// 暂停/继续由 GPS 速度自动判定（[SpeedAutoPause]），用户只手动开始与结束。
/// 当前测试期已通过 `enabled: false` 临时关闭自动暂停，停车也持续记录。
///
/// 指标口径（与产品文档 §4 一致）：
/// - 距离：相邻有效点的球面距离累加，过滤 >200m 的跳点与精度 >50m 的定位。
/// - 移动时长：仅在速度 >0.5km/h 且未暂停时累加（沿用「有速度才算移动」）。
/// - 均速：距离 / 移动时长；极速：取定位速度最大值。
/// - 爬升/下降：按 25m 距离窗口取高度中值，相邻窗口净高差 >1.5m 才计入，
///   避免 GPS 高程抖动被逐点累加（见 [ElevationGainCalculator]）。
/// - 坡度：相邻有效点高程差 / 水平距离（百分比），EMA 平滑后展示。
/// - 卡路里：MET 模型，骑行 MET=6.0，体重默认 70kg（预留设置）。
class RideRecorder extends ChangeNotifier {
  RideRecorder(
    this._repository, {
    this.defaultWeightKg = 70.0,
    Stream<Position> Function()? positionStream,
    Future<String?> Function()? locationReady,
    DateTime Function()? now,
    RideNotification? notification,
    RideTrackingChannel? trackingChannel,
  })  : _positionStream = positionStream ?? _defaultPositionStream,
        _locationReady = locationReady ?? _defaultLocationReady,
        _now = now ?? DateTime.now,
        _notification = notification ?? const PlatformRideNotification(),
        _trackingChannel = trackingChannel;

  final RideRepository _repository;
  final double defaultWeightKg;
  static const double _metCycling = 6.0;

  /// 定位流 / 权限检查可注入，便于测试连续多段骑行。默认走真实 GPS。
  final Stream<Position> Function() _positionStream;
  final Future<String?> Function() _locationReady;
  final DateTime Function() _now;

  /// 状态栏通知：骑行中实时显示距离 / 时长 / 均速，退到后台也能看到状态。
  /// 原生前台服务模式下通知由服务自己维护，这里不再重复推送。
  final RideNotification _notification;

  /// 原生前台服务通道。提供后由服务负责计时与轨迹累加，Dart 只消费状态。
  final RideTrackingChannel? _trackingChannel;
  bool get _useNative => _trackingChannel != null;
  StreamSubscription<Map<String, dynamic>>? _eventSub;

  /// 通知内容节流：仅在秒数或状态变化时更新，避免每个 GPS 点都跨平台调用。
  String? _lastNotificationKey;

  static Stream<Position> _defaultPositionStream() =>
      Geolocator.getPositionStream(
        locationSettings: AndroidSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          distanceFilter: 1,
          intervalDuration: const Duration(seconds: 1),
          foregroundNotificationConfig: const ForegroundNotificationConfig(
            notificationTitle: '骑行记录中',
            notificationText: '正在后台记录你的骑行轨迹',
            enableWakeLock: true,
          ),
        ),
      );

  /// 返回 null 表示可以开始；否则返回给界面展示的错误提示。
  static Future<String?> _defaultLocationReady() async {
    final serviceOn = await Geolocator.isLocationServiceEnabled();
    if (!serviceOn) return '请先打开手机定位（GPS）';
    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      return '未授予定位权限';
    }
    return null;
  }

  /// GPS 速度自动暂停判定器；引擎无法单测私有方法，故直接内联到定位回调。
  final SpeedAutoPause _autoPause = SpeedAutoPause(enabled: false);

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  bool _disposed = false;
  RideRecordState _state = RideRecordState.idle;
  RideRecordState get state => _state;
  bool get isIdle => _state == RideRecordState.idle;
  bool get isRecording => _state == RideRecordState.recording;
  bool get isPaused => _state == RideRecordState.paused;
  bool get isActive => _state != RideRecordState.idle;

  String _status = '未开始';
  String get status => _status;

  DateTime? _startTime;
  DateTime? _endTime;
  DateTime? _lastTick;
  Duration _moving = Duration.zero;
  double _distanceKm = 0;
  double _maxSpeedKmh = 0;
  double _ascentM = 0;
  double _descentM = 0;
  final ElevationGainCalculator _elevation = ElevationGainCalculator();

  /// 实时坡度（百分比，上坡为正）。由相邻 GPS 点高程差 / 水平距离估算，
  /// EMA 平滑以抑制 GPS 高程抖动；null 表示暂无有效数据。
  double? _slopePercent;

  /// 由相邻两点的高程差与水平距离估算坡度百分比。
  /// 水平距离 <3m 或 >200m 时返回 null（噪声 / 跳点），结果夹到 ±100%。
  static double? computeSlopePercent(double deltaAltM, double horizontalM) {
    if (horizontalM < 3 || horizontalM > 200) return null;
    final value = deltaAltM / horizontalM * 100;
    if (!value.isFinite) return null;
    return value.clamp(-100.0, 100.0);
  }

  /// 用新采样值对旧坡度做 EMA 平滑；首次直接用采样值。
  static double smoothSlope(double? old, double raw) =>
      old == null ? raw : old * 0.7 + raw * 0.3;

  final List<RidePoint> _points = <RidePoint>[];
  List<RidePoint> get points => List.unmodifiable(_points);

  StreamSubscription<Position>? _sub;
  Position? _last;

  /// 实时展示用：时长 / 距离 / 均速 / 爬升 / 卡路里
  Duration get elapsed => _moving;
  double get distanceKm => _distanceKm;
  double get avgSpeedKmh =>
      _moving.inSeconds > 0 ? _distanceKm / (_moving.inSeconds / 3600) : 0;
  double get maxSpeedKmh => _maxSpeedKmh;
  double get ascentM => _ascentM;
  double get descentM => _descentM;
  double? get slopePercent => _slopePercent;
  double get calories => (_metCycling * defaultWeightKg *
          (_moving.inSeconds / 3600))
      .round()
      .toDouble();

  /// 状态栏通知文案：标题显示状态，正文显示距离 · 时长 · 均速。
  void _syncNotification({bool force = false}) {
    if (!isActive) return;
    final title = _state == RideRecordState.paused ? '骑行已暂停' : '骑行记录中';
    final seconds = _moving.inSeconds;
    final text = '${_distanceKm.toStringAsFixed(2)} km · '
        '${_formatClock(seconds)} · 均速 ${avgSpeedKmh.toStringAsFixed(1)} km/h';
    final key = '$title|$text';
    if (!force && key == _lastNotificationKey) return;
    _lastNotificationKey = key;
    // 通知更新是尽力而为，不能让失败影响记录主流程。
    _notification.show(title, text).catchError((Object _) {});
  }

  /// 与 RideSession.durationLabel 一致的时长展示（mm:ss / h:mm:ss）。
  static String _formatClock(int seconds) {
    final h = seconds ~/ 3600;
    final m = (seconds % 3600) ~/ 60;
    final s = seconds % 60;
    String two(int v) => v.toString().padLeft(2, '0');
    return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
  }

  Future<void> _hideNotification() async {
    _lastNotificationKey = null;
    try {
      await _notification.hide();
    } catch (_) {
      // 忽略：通知移除失败不应影响落库。
    }
  }

  /// App 启动时清理上次进程遗留的通知（若曾被系统杀掉）。
  Future<void> clearStaleNotification() => _hideNotification();

  /// 开始新骑行；若已在记录中则忽略。返回是否成功启动定位 / 后台服务。
  Future<bool> start() async {
    if (!isIdle || _starting) return false;
    _starting = true;
    try {
      return await _startRecording();
    } finally {
      _starting = false;
    }
  }

  bool _starting = false;

  Future<bool> _startRecording() async {

    // 权限与服务检查（原生服务同样需要定位权限）
    final problem = await _locationReady();
    if (problem != null) {
      _status = problem;
      notifyListeners();
      return false;
    }

    // 重置本次数据
    _resetData();
    _startTime = _now();
    _state = RideRecordState.recording;
    _status = '正在等待定位…';
    notifyListeners();

    if (_useNative) {
      final ok = await _trackingChannel!.start();
      if (!ok) {
        _state = RideRecordState.idle;
        _status = '启动后台记录服务失败';
        notifyListeners();
        return false;
      }
      await _eventSub?.cancel();
      _eventSub = _trackingChannel!.events.listen(_onNativeState);
      return true;
    }

    await _sub?.cancel();
    _sub = _positionStream().listen(
      _onPosition,
      onError: (Object e) {
        _status = '定位异常：$e';
        _syncNotification(force: true);
        notifyListeners();
      },
    );
    _syncNotification(force: true);
    return true;
  }

  void pause() {
    if (_state != RideRecordState.recording) return;
    if (_useNative) {
      unawaited(_trackingChannel!.pause());
      return; // 状态由服务事件回推
    }
    _state = RideRecordState.paused;
    _lastTick = null;
    _status = '已暂停';
    _syncNotification(force: true);
    notifyListeners();
  }

  void resume() {
    if (_state != RideRecordState.paused) return;
    if (_useNative) {
      unawaited(_trackingChannel!.resume());
      return;
    }
    _state = RideRecordState.recording;
    _lastTick = null;
    _status = '正在记录…';
    _syncNotification(force: true);
    notifyListeners();
  }

  /// 进程被划掉后重新打开 App 时调用：若存在未结束的骑行快照，
  /// 让后台服务从快照恢复并继续采集。返回是否成功恢复。
  ///
  /// 恢复后的状态/指标全部由服务事件推送，Dart 侧不做本地重建，
  /// 保证两端口径一致；用户手动开始的新骑行不受影响。
  Future<bool> restorePendingRide() async {
    if (!_useNative || isActive) return false;
    if (!await _trackingChannel!.hasPendingRide()) return false;
    final ok = await _trackingChannel!.restore();
    if (!ok) return false;
    await _eventSub?.cancel();
    _eventSub = _trackingChannel!.events.listen(_onNativeState);
    return true;
  }

  /// 接收原生前台服务推送的状态快照。
  ///
  /// 原生模式下时长与距离由服务累加，即使 Dart isolate 被冻结也不会丢；
  /// 这里只做 UI 同步，通知由服务自己维护，避免重复。
  void _onNativeState(Map<String, dynamic> event) {
    final serviceState = event['state'] as String?;
    if (serviceState == 'idle') return; // 结束由 finish() 统一处理
    if (serviceState == 'paused') {
      _state = RideRecordState.paused;
    } else if (serviceState == 'recording') {
      _state = RideRecordState.recording;
    }

    _moving = Duration(
        milliseconds: (event['elapsedMs'] as num?)?.toInt() ?? _moving.inMilliseconds);
    _distanceKm = (event['distanceKm'] as num?)?.toDouble() ?? _distanceKm;
    _maxSpeedKmh = (event['maxSpeedKmh'] as num?)?.toDouble() ?? _maxSpeedKmh;
    _ascentM = (event['ascentM'] as num?)?.toDouble() ?? _ascentM;
    _descentM = (event['descentM'] as num?)?.toDouble() ?? _descentM;
    // 原生模式没有 Dart 定位流，实时坡度由原生服务算好后随状态推送。
    if (event.containsKey('slopePercent')) {
      _slopePercent = (event['slopePercent'] as num?)?.toDouble();
    }
    final status = event['status'] as String?;
    if (status != null) _status = status;
    notifyListeners();
  }

  /// 结束并落库，返回保存的骑行（里程不足或失败返回 null，不足时不落库）。
  Future<RideSession?> finish() async {
    if (!isActive) return null;
    await _eventSub?.cancel();
    _eventSub = null;
    await _sub?.cancel();
    _sub = null;

    Map<String, dynamic>? nativeData;
    if (_useNative) {
      nativeData = await _trackingChannel!.finish();
    } else {
      await _hideNotification();
    }
    _endTime = _now();
    if (nativeData != null) _applyNativeResult(nativeData);

    // 落盘前剔除 GPS 漂移点、补齐短断口。汇总指标沿用采集端口径，
    // 不与骑行中实时展示的数字互相打架；历史展示层再清洗一次是幂等的。
    final cleaned = const TrackCleanup().clean(_points);
    _points
      ..clear()
      ..addAll(cleaned.points);

    final start = _startTime ?? _endTime!;
    final end = _endTime!;
    final session = RideSession(
      id: 'ride_${start.millisecondsSinceEpoch}',
      startTime: start,
      endTime: end,
      movingSeconds: _moving.inSeconds,
      distanceKm: _distanceKm,
      avgSpeedKmh: avgSpeedKmh,
      maxSpeedKmh: _maxSpeedKmh,
      ascentM: _ascentM,
      descentM: _descentM,
      calories: calories.round(),
      name: _autoName(start),
      points: List<RidePoint>.from(_points),
    );
    if (!session.isWorthRecording) {
      _resetToIdle();
      // 明确告诉用户差在哪，避免误以为「骑了却没记录」。
      _status = '骑行未保存：${session.distanceKm.toStringAsFixed(2)} km / '
          '${session.durationLabel}（需 ≥1 km）';
      notifyListeners();
      return null;
    }
    try {
      await _repository.save(session);
    } catch (e) {
      _resetToIdle();
      _status = '保存失败：$e';
      notifyListeners();
      return null;
    }
    _resetToIdle();
    _status = '已保存';
    notifyListeners();
    return session;
  }

  /// 放弃本次骑行（不落库）
  Future<void> discard() async {
    await _eventSub?.cancel();
    _eventSub = null;
    await _sub?.cancel();
    _sub = null;
    if (_useNative) {
      await _trackingChannel!.discard();
    } else {
      await _hideNotification();
    }
    _resetToIdle();
  }

  /// 清空本次数据但保留状态（start 复用）
  void _resetData() {
    _startTime = null;
    _endTime = null;
    _lastTick = null;
    _moving = Duration.zero;
    _distanceKm = 0;
    _maxSpeedKmh = 0;
    _ascentM = 0;
    _descentM = 0;
    _elevation.resetAll();
    _slopePercent = null;
    _autoPause.reset();
    _points.clear();
    _last = null;
    _lastNotificationKey = null;
  }

  void _resetToIdle() {
    _state = RideRecordState.idle;
    _resetData();
    _status = '未开始';
    notifyListeners();
  }

  /// 用原生服务返回的完整数据覆盖本次指标与轨迹点。
  void _applyNativeResult(Map<String, dynamic> data) {
    final startTimeMs = (data['startTimeMs'] as num?)?.toInt();
    if (startTimeMs != null) {
      _startTime = DateTime.fromMillisecondsSinceEpoch(startTimeMs);
    }
    final endTimeMs = (data['endTimeMs'] as num?)?.toInt();
    if (endTimeMs != null) {
      _endTime = DateTime.fromMillisecondsSinceEpoch(endTimeMs);
    }
    _moving = Duration(
      milliseconds:
          (data['elapsedMs'] as num?)?.toInt() ?? _moving.inMilliseconds,
    );
    _distanceKm = (data['distanceKm'] as num?)?.toDouble() ?? _distanceKm;
    _maxSpeedKmh = (data['maxSpeedKmh'] as num?)?.toDouble() ?? _maxSpeedKmh;
    _ascentM = (data['ascentM'] as num?)?.toDouble() ?? _ascentM;
    _descentM = (data['descentM'] as num?)?.toDouble() ?? _descentM;

    final rawPoints = data['points'] as List<dynamic>?;
    if (rawPoints != null) {
      _points.clear();
      for (final raw in rawPoints) {
        if (raw is! Map) continue;
        final p = Map<String, dynamic>.from(raw);
        _points.add(RidePoint(
          lat: (p['lat'] as num?)?.toDouble() ?? 0,
          lon: (p['lon'] as num?)?.toDouble() ?? 0,
          alt: (p['alt'] as num?)?.toDouble() ?? 0,
          t: DateTime.fromMillisecondsSinceEpoch((p['t'] as num?)?.toInt() ?? 0),
          speedKmh: (p['speedKmh'] as num?)?.toDouble() ?? 0,
          accuracy: (p['accuracy'] as num?)?.toDouble() ?? 0,
        ));
      }
    }
    // 原生服务的逐点高程累加会把 GPS 抖动放大成假爬升，落盘前按完整轨迹重算。
    // 点数太少时不覆盖（快照异常等情况），保留服务汇总值。
    if (_points.length >= 10) {
      final elevation = ElevationGainCalculator.fromPoints(_points);
      _ascentM = elevation.ascentM;
      _descentM = elevation.descentM;
    }
  }

  String _autoName(DateTime t) {
    final hour = t.hour;
    if (hour < 6) return '夜骑';
    if (hour < 11) return '晨骑';
    if (hour < 14) return '午间骑行';
    if (hour < 18) return '下午骑行';
    return '夜骑';
  }

  void _onPosition(Position p) {
    if (!isActive) return;
    if (p.accuracy > 100) {
      _status = '定位精度差（${p.accuracy.toStringAsFixed(0)} m）';
      notifyListeners();
      return;
    }

    final now = _now();
    final speedKmh = p.speed > 0 ? p.speed * 3.6 : 0.0;

    // ① GPS 速度自动暂停/继续：带迟滞，红灯短暂停车不会立刻打断，
    //    重新起步达阈值即自动续记。当前测试期已关闭，停车也持续记录。
    final auto = _autoPause.feed(speedKmh);
    if (auto == RideRecordState.paused && _state == RideRecordState.recording) {
      _state = RideRecordState.paused;
      _lastTick = null;
    } else if (auto == RideRecordState.recording && _state == RideRecordState.paused) {
      _state = RideRecordState.recording;
      _lastTick = null;
    }

    // ② 实时坡度：相邻有效点的高程差 / 水平距离（百分比），EMA 平滑抑抖。
    final prevForSlope = _last;
    if (prevForSlope != null && p.accuracy <= 50) {
      final meters = Geolocator.distanceBetween(
        prevForSlope.latitude,
        prevForSlope.longitude,
        p.latitude,
        p.longitude,
      );
      final raw = computeSlopePercent(p.altitude - prevForSlope.altitude, meters);
      if (raw != null) {
        _slopePercent = smoothSlope(_slopePercent, raw);
      }
    }

    // 采样点：暂停时也记录轨迹，但不累加移动指标（减速带/红灯不虚增里程）
    final shouldRecord = _shouldAddPoint(p);
    if (shouldRecord) {
      _points.add(RidePoint(
        lat: p.latitude,
        lon: p.longitude,
        alt: p.altitude,
        t: now,
        speedKmh: speedKmh,
        accuracy: p.accuracy,
      ));
    }

    if (_state == RideRecordState.recording) {
      // 移动时长：有速度才累计。原来只认 <10s 的采样间隔，GPS 采样一慢
      // （真机常见 10~13s）整段时长会被漏掉，放宽到 60s 与后台挂起区分。
      final dt = _lastTick == null ? Duration.zero : now.difference(_lastTick!);
      if (dt > Duration.zero && dt < const Duration(seconds: 60)) {
        if (speedKmh > 0.5) _moving += dt;
      }
      _lastTick = now;

      // 距离 + 爬升只基于有效相邻点；高程交给窗口化计算器抑噪。
      final prev = _last;
      if (prev == null) {
        _elevation.seed(p.altitude);
      } else if (p.accuracy <= 50) {
        final meters = Geolocator.distanceBetween(
          prev.latitude,
          prev.longitude,
          p.latitude,
          p.longitude,
        );
        if (meters >= 1 && meters < 200) {
          _distanceKm += meters / 1000;
          _elevation.add(p.altitude, horizontalM: meters);
          _ascentM = _elevation.ascentM;
          _descentM = _elevation.descentM;
        }
      }
      if (speedKmh > _maxSpeedKmh && speedKmh < 120) _maxSpeedKmh = speedKmh;
    }

    _last = p;
    _status = _state == RideRecordState.recording
        ? '正在记录（精度 ${p.accuracy.toStringAsFixed(0)} m）'
        : '低速自动暂停（精度 ${p.accuracy.toStringAsFixed(0)} m）';
    _syncNotification();
    notifyListeners();
  }

  bool _shouldAddPoint(Position p) {
    final prev = _last;
    if (prev == null) return true;
    final meters = Geolocator.distanceBetween(
      prev.latitude,
      prev.longitude,
      p.latitude,
      p.longitude,
    );
    // 至少移动 3m 才记一个点，控制文件大小；停顿超过 10s 强制记点保留停靠信息
    if (meters >= 3) return true;
    final gap = _now().difference(
        _points.isEmpty ? prev.timestamp : _points.last.t);
    return gap > const Duration(seconds: 10);
  }

  @override
  void dispose() {
    _disposed = true;
    _eventSub?.cancel();
    _sub?.cancel();
    super.dispose();
  }
}
