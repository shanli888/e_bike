import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/map_point.dart';
import 'speed_filter.dart';

/// 速度来源
enum SpeedSource {
  bluetooth('蓝牙'),
  gps('GPS');

  const SpeedSource(this.label);

  final String label;
}

/// GPS 测速：用手机定位算速度、里程和极速
///
/// 显示对比时可同时启用 GPS；关闭对比且主来源为蓝牙时停止定位。
/// 地图导航页激活时通过 [setMapWatching] 复用同一条定位流取当前位置与轨迹，
/// 不会额外开第二条定位订阅。
class GpsService extends ChangeNotifier {
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  static const String _prefGpsEnabled = 'speed_source_gps';
  static const String _prefCompareEnabled = 'speed_compare_gps';

  bool _comparisonEnabled = false;
  bool get comparisonEnabled => _comparisonEnabled;

  /// 地图导航页是否正在观察定位。为 true 时即使主来源是蓝牙也保持定位流，
  /// 以便画当前位置与轨迹；复用同一条订阅，不额外开流。
  bool _mapWatching = false;
  bool get mapWatching => _mapWatching;

  bool get gpsRequested =>
      _source == SpeedSource.gps || _comparisonEnabled || _mapWatching;

  /// 导航后台保活：为 true 时定位流以前台服务方式运行，App 退到后台继续定位。
  ///
  /// Android 10+ 在应用没有前台服务时会冻结/限流后台定位，导航因此中断。
  bool _navigationForeground = false;
  bool get navigationForeground => _navigationForeground;

  /// 导航开始/结束时调用。前台服务配置只能在启动定位流时下发，
  /// 状态变化时重启一次订阅；保留 [_last] 以免里程与轨迹断档。
  Future<void> setNavigationForeground(bool enabled) async {
    if (_navigationForeground == enabled) return;
    _navigationForeground = enabled;
    if (_sub == null || _disposed) return;
    _startGeneration++;
    await _sub?.cancel();
    _sub = null;
    if (!_disposed && gpsRequested) await _ensureGps();
  }

  /// 定位流设置。导航中带前台服务通知，保证退到后台仍能收到定位回调。
  static AndroidSettings settings({bool navigationForeground = false}) {
    return AndroidSettings(
      accuracy: LocationAccuracy.bestForNavigation,
      distanceFilter: 1,
      intervalDuration: const Duration(seconds: 1),
      foregroundNotificationConfig: navigationForeground
          ? const ForegroundNotificationConfig(
              notificationTitle: '骑行导航中',
              notificationText: '正在持续定位，回到应用可继续导航',
              notificationChannelName: '导航定位',
              setOngoing: true,
            )
          : null,
    );
  }

  /// 当前定位点（地图导航页的「我的位置」）。
  Position? get lastPosition => _last;

  /// 地图导航页的轻量轨迹（最近若干个定位点， oldest → newest）。
  /// 只保留有限点数，避免长时间骑行内存无限增长；仅用于地图页展示，
  /// 完整轨迹仍由 RideRecorder 落库。
  static const int mapTrailLimit = 600;
  final List<MapPoint> _mapTrail = <MapPoint>[];
  List<MapPoint> get mapTrail => List.unmodifiable(_mapTrail);

  /// 地图导航页激活/退出时调用。激活时请求定位（必要时申请权限），
  /// 退出时若没有其它需求（GPS 主来源/对比）则停掉定位。
  Future<bool> setMapWatching(bool active) async {
    if (_mapWatching == active) return true;
    _mapWatching = active;
    if (_disposed) return false;
    bool ok = true;
    if (active) {
      ok = await _ensureGps();
    } else {
      _mapTrail.clear();
      if (!(_source == SpeedSource.gps || _comparisonEnabled)) {
        await _stopGps();
      }
    }
    if (!_disposed) notifyListeners();
    return ok;
  }

  bool _disposed = false;
  int _startGeneration = 0;
  Future<bool>? _starting;

  SpeedSource _source = SpeedSource.bluetooth;
  SpeedSource get source => _source;

  bool get enabled => _source == SpeedSource.gps;

  /// 当前速度 km/h，未定位到之前为 null
  double? _speedKmh;
  double? get speedKmh => _speedKmh;

  double _maxSpeedKmh = 0;
  double get maxSpeedKmh => _maxSpeedKmh;

  double _avgSpeedKmh = 0;
  double get avgSpeedKmh => _avgSpeedKmh;

  /// 本次里程 km
  double _tripKm = 0;
  double get tripKm => _tripKm;

  /// 给界面看的状态文案
  String _status = '未开启';
  String get status => _status;

  bool get hasFix => _speedKmh != null;

  StreamSubscription<Position>? _sub;
  Position? _last;
  DateTime? _lastTime;
  double _speedWeight = 0;
  double _speedSum = 0;

  /// 速度过滤：把静止时的 GPS 噪声压成 0，运动中做轻度平滑。
  final SpeedFilter _speedFilter = SpeedFilter();

  /// 启动时读取上次选择
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool(_prefGpsEnabled) ?? false;
      _comparisonEnabled = prefs.getBool(_prefCompareEnabled) ?? false;
      _source = saved ? SpeedSource.gps : SpeedSource.bluetooth;
      if (_disposed) return;
      notifyListeners();
      if (gpsRequested) await _ensureGps();
      if (!_disposed) notifyListeners();
    } catch (e) {
      debugPrint('读取速度来源设置失败: $e');
    }
  }

  /// 切换速度来源
  Future<bool> setSource(SpeedSource source) async {
    if (_source == source) return true;

    _source = source;
    var started = true;
    if (gpsRequested) {
      started = await _ensureGps();
    } else {
      await _stopGps();
    }
    if (_disposed) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      final ok = await prefs.setBool(_prefGpsEnabled, source == SpeedSource.gps);
      debugPrint('保存速度来源: gps=${source == SpeedSource.gps} ok=$ok');
    } catch (e) {
      debugPrint('保存速度来源设置失败: $e');
    }
    notifyListeners();
    return started;
  }

  /// 开启副速度对比会请求定位权限并增加耗电；关闭后保留主速度设置。
  Future<bool> setComparisonEnabled(bool enabled) async {
    if (_comparisonEnabled == enabled) return true;
    _comparisonEnabled = enabled;
    var ok = true;
    if (gpsRequested) {
      ok = await _ensureGps();
    } else {
      await _stopGps();
    }
    if (_disposed) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefCompareEnabled, enabled);
    } catch (e) {
      debugPrint('保存速度对比设置失败: $e');
    }
    if (!_disposed) notifyListeners();
    return ok;
  }

  /// 重新请求定位（用户打开定位服务后可重试）。
  Future<bool> retry() async {
    if (!gpsRequested) return false;
    final ok = await _ensureGps();
    if (!_disposed) notifyListeners();
    return ok;
  }

  /// 强制重建定位订阅：App 从后台回到前台时调用。
  ///
  /// 后台期间订阅可能被系统静默停掉但对象仍在，`_ensureGps` 会误判为
  /// 正在运行，所以这里先取消旧订阅再重新拉起。
  Future<bool> restart() async {
    if (_disposed || !gpsRequested) return false;
    _startGeneration++;
    await _sub?.cancel();
    _sub = null;
    if (_disposed || !gpsRequested) return false;
    final ok = await _ensureGps();
    if (!_disposed) notifyListeners();
    return ok;
  }

  Future<bool> _ensureGps() async {
    if (_disposed || !gpsRequested) return false;
    if (_sub != null) return true;
    final current = _starting;
    if (current != null) {
      final ok = await current;
      if (ok || _disposed || !gpsRequested) return ok;
      if (identical(_starting, current)) _starting = null;
    }
    final operation = _startGps();
    _starting = operation;
    try {
      return await operation;
    } finally {
      if (identical(_starting, operation)) _starting = null;
    }
  }

  void resetTrip() {
    _tripKm = 0;
    _maxSpeedKmh = 0;
    _speedSum = 0;
    _speedWeight = 0;
    _avgSpeedKmh = 0;
    _speedFilter.reset();
    notifyListeners();
  }

  Future<bool> _startGps() async {
    if (_sub != null) return true;
    final generation = ++_startGeneration;
    bool active() => !_disposed && generation == _startGeneration && gpsRequested;

    _status = '检查定位服务…';
    notifyListeners();

    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!active()) return false;
    if (!serviceEnabled) {
      _status = '请先打开手机定位（GPS）';
      return false;
    }

    var permission = await Geolocator.checkPermission();
    if (!active()) return false;
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (!active()) return false;
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      _status = '未授予定位权限';
      return false;
    }

    _status = '正在等待定位…';
    notifyListeners();

    final settings = GpsService.settings(
      navigationForeground: _navigationForeground,
    );

    _sub = Geolocator.getPositionStream(locationSettings: settings).listen(
      _onPosition,
      onError: (Object e) {
        _status = '定位异常：$e';
        notifyListeners();
      },
    );
    return true;
  }

  Future<void> _stopGps() async {
    _startGeneration++;
    await _sub?.cancel();
    _sub = null;
    _last = null;
    _lastTime = null;
    _speedKmh = null;
    _speedFilter.reset();
    _status = '已切换为蓝牙测速';
    notifyListeners();
  }

  void _onPosition(Position position) {
    if (_disposed || !gpsRequested) return;
    // 定位精度太差（室内/地下车库）时不更新数值，避免速度乱跳
    if (position.accuracy > 100) {
      _status = '定位精度差（${position.accuracy.toStringAsFixed(0)} m），等待信号…';
      notifyListeners();
      return;
    }

    final now = DateTime.now();
    final dt = _lastTime == null ? 0.0 : now.difference(_lastTime!).inMilliseconds / 1000.0;

    // 相对上一次定位的实际位移：速度兜底和里程累加都要用。
    final movedMeters = _last == null
        ? null
        : Geolocator.distanceBetween(
            _last!.latitude,
            _last!.longitude,
            position.latitude,
            position.longitude,
          );

    // 1) 优先用系统给的速度（m/s）
    double? rawKmh;
    if (position.speedAccuracy >= 0 && position.speed >= 0) {
      rawKmh = position.speed * 3.6;
    }

    // 2) 系统没给速度才用位移/时间。基线太短时静止抖动会被放大成好几公里
    //    的速度（1 秒漂 2 米就是 7.2 km/h），所以至少要 3 秒的基线。
    if (rawKmh == null && movedMeters != null && dt >= 3.0) {
      rawKmh = movedMeters / dt * 3.6;
    }

    // 3) 静止判定：死区 + 起跳确认，手机放着不动时稳定输出 0。
    final kmh = _speedFilter.update(rawKmh ?? 0);
    _speedKmh = kmh;
    if (kmh > _maxSpeedKmh) _maxSpeedKmh = kmh;
    if (kmh > 0 && dt > 0 && dt < 10) {
      _speedSum += kmh * dt;
      _speedWeight += dt;
      if (_speedWeight > 0) _avgSpeedKmh = _speedSum / _speedWeight;
    }

    // 里程累加（过滤掉定位跳点）。静止时的位移都是噪声，不计入里程，
    // 否则手机放桌上一晚上"本次里程"能自己涨出几公里。
    if (movedMeters != null &&
        position.accuracy <= 50 &&
        _speedFilter.isMoving &&
        movedMeters > 1.0 &&
        movedMeters < 200) {
      _tripKm += movedMeters / 1000.0;
    }

    _last = position;
    _lastTime = now;

    // 地图导航轨迹：相邻点位移 ≥3m 才记，避免静止抖动刷屏；超出上限丢最旧点。
    if (_mapWatching) {
      final last = _mapTrail.isEmpty ? null : _mapTrail.last;
      final farEnough = last == null ||
          distanceMeters(last.lat, last.lon, position.latitude, position.longitude) >= 3;
      if (farEnough) {
        _mapTrail.add(MapPoint(position.latitude, position.longitude, now));
        if (_mapTrail.length > mapTrailLimit) {
          _mapTrail.removeRange(0, _mapTrail.length - mapTrailLimit);
        }
      }
    }

    _status = '定位中（精度 ${position.accuracy.toStringAsFixed(0)} m）';
    notifyListeners();
  }

  /// 两点间距离（米），暴露给需要的地方
  static double distanceMeters(double lat1, double lon1, double lat2, double lon2) {
    const r = 6371000.0;
    final dLat = _rad(lat2 - lat1);
    final dLon = _rad(lon2 - lon1);
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(_rad(lat1)) * math.cos(_rad(lat2)) * math.sin(dLon / 2) * math.sin(dLon / 2);
    return r * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
  }

  static double _rad(double deg) => deg * math.pi / 180.0;

  @override
  void dispose() {
    _disposed = true;
    _startGeneration++;
    _sub?.cancel();
    super.dispose();
  }
}
