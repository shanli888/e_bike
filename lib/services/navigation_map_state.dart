import 'package:flutter/material.dart';
import 'package:flutter_tencent_map/flutter_tencent_map.dart';

import '../models/map_point.dart';
import 'coordinate_transform.dart';
import 'gps_service.dart';

/// 导航页的纯 Dart 状态层。
///
/// 把「GPS 数据 → 原生地图覆盖物」的转换逻辑从 widget 里抽出来，便于测试：
///   - WGS-84 → GCJ-02（腾讯底图用 GCJ-02）；
///   - 轨迹点降采样，防止长距离骑行时向原生层推成千上万个点；
///   - 跟随/缩放状态与相机目标计算。
///
/// 本身不持有 PlatformView，可在 widget 测试里直接使用。
class NavigationMapState {
  NavigationMapState({
    this.minZoom = 12,
    this.maxZoom = 18,
    this.defaultZoom = 16,
    this.maxTrailPoints = 200,
  });

  final double minZoom;
  final double maxZoom;
  final double defaultZoom;
  final int maxTrailPoints;

  double _zoom = 16;
  bool _follow = true;
  LatLng? _center;
  bool _userPanned = false;

  double get zoom => _zoom;
  bool get follow => _follow;
  LatLng? get center => _center;
  bool get userPanned => _userPanned;

  /// 当前位置（GCJ-02），供原生定位图层蓝点使用。
  LatLng? locationOnMap(GpsService gps) {
    final pos = gps.lastPosition;
    if (pos == null) return null;
    final c = wgs84ToGcj02(pos.latitude, pos.longitude);
    return LatLng(c.lat, c.lon);
  }

  /// 轨迹折线（GCJ-02）。腾讯 Polyline 要求至少 2 个点。
  Set<Polyline> polylines(GpsService gps) {
    final trail = gps.mapTrail;
    if (trail.length < 2) return const <Polyline>{};
    final sampled = _sample(trail, maxTrailPoints);
    final points = <LatLng>[
      for (final p in sampled)
        () {
          final c = wgs84ToGcj02(p.lat, p.lon);
          return LatLng(c.lat, c.lon);
        }(),
    ];
    return {
      Polyline(
        id: 'ride-trail',
        points: points,
        color: const Color(0xFFF5A623),
        width: 6,
        borderWidth: 1,
        borderColor: const Color(0xCCFFFFFF),
        lineCap: true,
        zIndex: 1,
      ),
    };
  }

  /// 定位更新后推进状态，返回是否需要把相机移到当前位置。
  ///
  /// 跟随开启时：中心与蓝点都跟到当前位置。
  /// 跟随关闭时：只更新蓝点，中心保持用户拖到的位置。
  bool updateFrom(GpsService gps) {
    final pos = gps.lastPosition;
    if (pos == null) return false;
    if (_follow) {
      final c = wgs84ToGcj02(pos.latitude, pos.longitude);
      _center = LatLng(c.lat, c.lon);
      _userPanned = false;
      return true;
    }
    return false;
  }

  /// 用户手动拖动地图 → 退出跟随，中心交由原生地图自行维护。
  void markUserPanned() {
    _follow = false;
    _userPanned = true;
  }

  /// 点击定位按钮 → 回到当前位置并恢复跟随。
  bool recenter(GpsService gps) {
    _follow = true;
    _userPanned = false;
    return updateFrom(gps);
  }

  /// 切换跟随开关。
  bool toggleFollow(GpsService gps) {
    if (_follow) {
      _follow = false;
      return false;
    }
    return recenter(gps);
  }

  /// 缩放按钮：返回新的 zoom，越界时返回 null（不触发重建）。
  double? changeZoom(int delta) {
    final next = (_zoom + delta).clamp(minZoom, maxZoom).toDouble();
    if (next == _zoom) return null;
    _zoom = next;
    return next;
  }

  /// 地图初始相机位置。无定位时给一个国内中心，避免原生地图空转。
  CameraPosition initialCamera(GpsService gps) {
    final center = locationOnMap(gps) ?? const LatLng(39.9087, 116.3975);
    return CameraPosition(target: center, zoom: _zoom);
  }

  /// 保留首尾的等间隔降采样，长轨迹也不会拖慢原生层。
  List<MapPoint> _sample(List<MapPoint> points, int maxCount) {
    if (points.length <= maxCount) return List<MapPoint>.unmodifiable(points);
    final result = <MapPoint>[points.first];
    final step = (points.length - 1) / (maxCount - 1);
    for (var i = 1; i < maxCount - 1; i++) {
      result.add(points[(i * step).round()]);
    }
    result.add(points.last);
    return result;
  }
}
