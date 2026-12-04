import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_tencent_map/flutter_tencent_map.dart';

import '../models/ride_record.dart';
import 'coordinate_transform.dart';
import 'ride_track_colors.dart';

/// 骑行详情页轨迹地图的纯 Dart 状态层。
///
/// 把「骑行记录 → 原生地图覆盖物」的转换从 widget 里抽出来，便于测试：
///   - WGS-84 → GCJ-02（腾讯底图用 GCJ-02）；
///   - 按速度分色切成多条 Polyline（与本地网格地图共用 [RideTrackColors]）；
///   - 根据轨迹包围盒自动算相机中心与缩放，一进页面就能看到完整轨迹。
///
/// 本身不持有 PlatformView，可在 widget 测试里直接使用。
class RideTrackMapState {
  RideTrackMapState({
    this.maxSegments = 24,
    this.minZoom = 4,
    this.maxZoom = 18,
    this.singlePointZoom = 17,
  });

  /// 分色段数上限。段太多会让原生层反复建折线，反而拖慢首帧。
  final int maxSegments;
  final double minZoom;
  final double maxZoom;

  /// 轨迹只有一个点时的缩放级别。
  final double singlePointZoom;

  /// 轨迹至少要两个点才能画线，否则退回网格视图。
  bool canShow(List<RidePoint> points) => points.length >= 2;

  /// 轨迹折线（GCJ-02），按速度分色。
  Set<Polyline> polylines(List<RidePoint> points) {
    if (points.length < 2) return const <Polyline>{};
    final runs = _runs(points);
    if (runs.isEmpty) {
      // 所有连线都跨在记录段断点上：至少画一条单色线，避免空白。
      return {
        Polyline(
          id: 'ride-seg-0',
          points: [_toLatLng(points.first), _toLatLng(points.last)],
          color: RideTrackColors.steadyColor,
          width: 6,
          borderWidth: 1,
          borderColor: const Color(0xCCFFFFFF),
          lineCap: true,
          zIndex: 1,
        ),
      };
    }
    return {
      for (var i = 0; i < runs.length; i++)
        Polyline(
          id: 'ride-seg-$i',
          points: [
            for (var k = runs[i].start; k <= runs[i].end; k++)
              _toLatLng(points[k]),
          ],
          color: RideTrackColors.colorFor(runs[i].bucket),
          width: 6,
          borderWidth: 1,
          borderColor: const Color(0xCCFFFFFF),
          lineCap: true,
          zIndex: 1,
        ),
    };
  }

  /// 起点 / 终点标记。
  ///
  /// SDK 默认图标是 54×74 的大水滴且无法着色，起终点长得一样、还遮挡地图。
  /// 改用自绘的 16×16 小圆点：绿色空心环=起点、红色实心圆=终点，
  /// 颜色与形状双重区分方向，也与本地网格视图的起终点配色一致。
  static final _startIcon = BitmapDescriptor.fromAsset(
    'assets/markers/ride_start.png',
    width: 16,
    height: 16,
  );
  static final _endIcon = BitmapDescriptor.fromAsset(
    'assets/markers/ride_end.png',
    width: 16,
    height: 16,
  );

  Set<Marker> markers(List<RidePoint> points) {
    if (points.isEmpty) return const <Marker>{};
    // 圆点按中心对齐坐标，不再像水滴那样用底部锚点。
    const anchor = Offset(0.5, 0.5);
    return {
      Marker(
        id: 'ride-start',
        position: _toLatLng(points.first),
        icon: _startIcon,
        anchor: anchor,
        zIndex: 2,
      ),
      if (points.length > 1)
        Marker(
          id: 'ride-end',
          position: _toLatLng(points.last),
          icon: _endIcon,
          anchor: anchor,
          zIndex: 2,
        ),
    };
  }

  /// 自动适配整条轨迹的相机位置。
  ///
  /// [viewport] 是地图实际可见区域尺寸（逻辑像素）。详情页下方有数据面板
  /// 遮挡，调用方传入的是未被遮挡的那部分高度。
  CameraPosition camera(List<RidePoint> points, Size viewport) {
    if (points.isEmpty) {
      return CameraPosition(
        target: const LatLng(39.9087, 116.3975),
        zoom: singlePointZoom,
      );
    }
    var minLat = points.first.lat;
    var maxLat = points.first.lat;
    var minLon = points.first.lon;
    var maxLon = points.first.lon;
    for (final p in points) {
      if (p.lat < minLat) minLat = p.lat;
      if (p.lat > maxLat) maxLat = p.lat;
      if (p.lon < minLon) minLon = p.lon;
      if (p.lon > maxLon) maxLon = p.lon;
    }
    final center = wgs84ToGcj02(
      (minLat + maxLat) / 2,
      (minLon + maxLon) / 2,
    );
    final spanLat = maxLat - minLat;
    final spanLon = maxLon - minLon;
    // 所有点重合时没有范围可适配，直接给一个近距离视野。
    final zoom = spanLat < 1e-7 && spanLon < 1e-7
        ? singlePointZoom
        : _fitZoom(spanLat, spanLon, center.lat, viewport);
    return CameraPosition(
      target: LatLng(center.lat, center.lon),
      zoom: zoom,
    );
  }

  /// 让跨度 [spanLat]×[spanLon] 完整落在视口内的最大缩放级别。
  double _fitZoom(double spanLat, double spanLon, double lat, Size viewport) {
    const padding = 0.85; // 四周留白，避免轨迹正好贴在边缘
    final w = math.max(1.0, viewport.width * padding);
    final h = math.max(1.0, viewport.height * padding);
    // 每度经度在 zoom z 下占 256*2^z/360 像素；纬度方向按墨卡托再放大
    // 1/cos(lat) 倍，所以同样视口高度能容纳的纬度度数要乘 cos(lat)。
    final cosLat = math.max(0.1, math.cos(lat * math.pi / 180));
    var zoom = maxZoom;
    if (spanLon > 1e-7) {
      zoom = math.min(zoom, _log2(w * 360 / (256 * spanLon)));
    }
    if (spanLat > 1e-7) {
      zoom = math.min(zoom, _log2(h * 360 * cosLat / (256 * spanLat)));
    }
    // 向下取整留出半档余量，宁可稍远一点也不要把轨迹裁掉。
    return zoom.floorToDouble().clamp(minZoom, maxZoom);
  }

  static double _log2(double value) =>
      value <= 0 ? 0 : math.log(value) / math.ln2;

  static LatLng _toLatLng(RidePoint p) {
    final c = wgs84ToGcj02(p.lat, p.lon);
    return LatLng(c.lat, c.lon);
  }

  /// 把相邻点连线按速度档位切成连续色段。
  List<_SpeedRun> _runs(List<RidePoint> points) {
    final buckets = RideTrackColors.buckets(points);
    final runs = <_SpeedRun>[];
    var group = 0;
    for (var i = 0; i < buckets.length; i++) {
      if (points[i + 1].gapBefore) {
        // 跨断点的那条连线本就不该画，颜色统计也已排除。
        group++;
        continue;
      }
      if (runs.isNotEmpty &&
          runs.last.group == group &&
          runs.last.bucket == buckets[i] &&
          runs.last.end == i) {
        runs.last.end = i + 1;
      } else {
        runs.add(_SpeedRun(buckets[i], i, i + 1, group));
      }
    }
    _mergeDown(runs);
    return runs;
  }

  /// 段数超上限时反复合并同段内最短的色段到相邻段。
  /// 不同记录段之间不合并，否则会把断点两侧重新连成一条直线。
  void _mergeDown(List<_SpeedRun> runs) {
    while (runs.length > maxSegments) {
      var shortest = -1;
      for (var i = 0; i < runs.length; i++) {
        final leftOk = i > 0 && runs[i - 1].group == runs[i].group;
        final rightOk =
            i < runs.length - 1 && runs[i + 1].group == runs[i].group;
        if (!leftOk && !rightOk) continue;
        final size = runs[i].end - runs[i].start;
        if (shortest < 0 || size < runs[shortest].end - runs[shortest].start) {
          shortest = i;
        }
      }
      if (shortest < 0) break;
      final mergeLeft = shortest > 0 &&
          runs[shortest - 1].group == runs[shortest].group &&
          (shortest == runs.length - 1 ||
              runs[shortest + 1].group != runs[shortest].group ||
              runs[shortest - 1].end - runs[shortest - 1].start >=
                  runs[shortest + 1].end - runs[shortest + 1].start);
      if (mergeLeft) {
        runs[shortest - 1].end = runs[shortest].end;
        runs.removeAt(shortest);
      } else {
        runs[shortest].end = runs[shortest + 1].end;
        runs.removeAt(shortest + 1);
      }
    }
  }
}

class _SpeedRun {
  _SpeedRun(this.bucket, this.start, this.end, this.group);

  final int bucket;

  /// 属于合并记录里的第几段轨迹，跨段的色段不会被合并。
  final int group;

  /// 覆盖的连线下标 [start, end)，对应坐标点下标 [start, end]。
  int start;
  int end;
}
