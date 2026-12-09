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
///   - 细分短线模拟连续渐变（与本地网格地图共用 [RideTrackColors]）；
///   - 根据轨迹包围盒自动算相机中心与缩放，一进页面就能看到完整轨迹。
///
/// 本身不持有 PlatformView，可在 widget 测试里直接使用。
class RideTrackMapState {
  RideTrackMapState({
    this.minZoom = 4,
    this.maxZoom = 18,
    this.singlePointZoom = 17,
  });

  final double minZoom;
  final double maxZoom;

  /// 轨迹只有一个点时的缩放级别。
  final double singlePointZoom;

  /// 原生 gradient/segmentColors 在实机出现崩溃和漏画，改用普通短线。
  /// 按距离细分并保留所有转弯点，避免长轨迹创建无限多覆盖物。
  static const maxColorSegments = 1024;

  /// 轨迹至少要两个点才能画线，否则退回网格视图。
  bool canShow(List<RidePoint> points) => points.length >= 2;

  /// 轨迹线宽（逻辑像素）。
  ///
  /// 分色实现把轨迹拆成上百条短线，每条短线两端都是圆头，密集处圆头会互相
  /// 叠加，看起来比整条粗线更臃肿，因此这里取得比导航路线更细。
  static const double trackLineWidth = 3;

  /// 轨迹折线（GCJ-02），按速度分色。
  Set<Polyline> polylines(List<RidePoint> points) {
    if (points.length < 2) return const <Polyline>{};
    final colors = RideTrackColors.pointColors(points);
    final distances = [
      for (var i = 1; i < points.length; i++)
        points[i].gapBefore ? 0.0 : _horizontalMeters(points[i - 1], points[i]),
    ];
    final total = distances.fold(0.0, (sum, d) => sum + d);
    final step = math.max(2.0, total / maxColorSegments);
    final result = <Polyline>{};
    var start = 0;
    for (var end = 1; end <= points.length; end++) {
      if (end < points.length && !points[end].gapBefore) continue;
      if (end - start >= 2) {
        final coords = [for (var i = start; i < end; i++) _toLatLng(points[i])];
        final solid =
            colors.getRange(start, end).every((c) => c == colors[start]);
        if (solid) {
          result.add(Polyline(
            id: 'ride-seg-${result.length}',
            points: coords,
            color: colors[start],
            width: trackLineWidth,
            lineCap: true,
            zIndex: 1,
          ));
        } else {
          _addColorSegments(result, coords, colors.sublist(start, end),
              distances.sublist(start, end - 1), step);
        }
      }
      start = end;
    }
    return result;
  }

  /// 每个短段保留途经坐标，按沿线距离对颜色取平均；相邻段共享端点。
  /// 不使用单独白色底线，避免底层 SDK 漏画时暴露出长条白线。
  static void _addColorSegments(Set<Polyline> result, List<LatLng> coords,
      List<Color> colors, List<double> distances, double step) {
    var vertices = <LatLng>[coords.first];
    var length = 0.0;
    var red = 0.0;
    var green = 0.0;
    var blue = 0.0;
    void flush() {
      if (vertices.length < 2 || length <= 0) return;
      result.add(Polyline(
        id: 'ride-seg-${result.length}',
        points: vertices,
        color: Color.from(
            alpha: 1,
            red: red / length,
            green: green / length,
            blue: blue / length),
        width: trackLineWidth,
        lineCap: true,
        zIndex: 1,
      ));
      vertices = [vertices.last];
      length = red = green = blue = 0;
    }

    for (var i = 0; i < distances.length; i++) {
      final distance = distances[i];
      if (distance <= 0) {
        vertices.add(coords[i + 1]);
        continue;
      }
      var traveled = 0.0;
      while (traveled < distance) {
        final take = math.min(step - length, distance - traveled);
        final from = traveled / distance;
        traveled += take;
        final to = (traveled / distance).clamp(0.0, 1.0);
        final color = Color.lerp(colors[i], colors[i + 1], (from + to) / 2)!;
        red += color.r * take;
        green += color.g * take;
        blue += color.b * take;
        length += take;
        vertices.add(to >= 1
            ? coords[i + 1]
            : LatLng(
                coords[i].latitude +
                    (coords[i + 1].latitude - coords[i].latitude) * to,
                coords[i].longitude +
                    (coords[i + 1].longitude - coords[i].longitude) * to,
              ));
        if (length >= step - 1e-6) flush();
      }
    }
    flush();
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

  /// 相邻里程标签在屏幕上的目标间距（逻辑像素）。
  ///
  /// 标签本身约 44×20，太近了会连成一串；太远又只剩两三个参照点。
  /// 90 在手机竖屏上大致是「一屏看得下五六个标签」的密度。
  static const double kmLabelTargetPixels = 90;

  /// 里程碑间隔的候选档位（公里）。
  ///
  /// 只走整档，标签才不会出现 3、7 这类零碎值；档位之间留倍数关系，
  /// 缩放时密度过渡不会忽密忽疏。
  static const List<double> kmIntervalSteps = [1, 2, 5, 10, 20, 50];

  /// 预生成的公里标签资源只有 1~80，超出范围的里程碑不再生成，
  /// 否则会引用不存在的图片导致原生层报错。
  static const int maxKmLabel = 80;

  /// 根据当前缩放选里程间隔：让相邻标签在屏幕上至少隔开
  /// [kmLabelTargetPixels]，从 [kmIntervalSteps] 里挑第一个够大的档位。
  ///
  /// 缩放越小（看得越远）间隔越大，一屏里的标签数量基本恒定；
  /// 之前固定 2km 的做法在几十公里的轨迹上会挤成一片。
  double kmIntervalForZoom(double zoom, double latitude) {
    final metersPerPixel =
        156543.03392 * math.cos(latitude * math.pi / 180) / math.pow(2, zoom);
    final neededKm = kmLabelTargetPixels * metersPerPixel / 1000;
    for (final step in kmIntervalSteps) {
      if (neededKm <= step) return step;
    }
    return kmIntervalSteps.last;
  }

  /// 经纬度 → Web 墨卡托世界像素坐标，只用来比较屏幕距离。
  static ({double x, double y}) _worldPixel(
    double lat,
    double lon,
    double zoom,
  ) {
    final scale = 256.0 * math.pow(2, zoom);
    final sinLat = math.sin(lat * math.pi / 180);
    final x = (lon + 180) / 360 * scale;
    final y =
        (0.5 - math.log((1 + sinLat) / (1 - sinLat)) / (4 * math.pi)) * scale;
    return (x: x, y: y);
  }

  /// 每隔 [intervalKm] 公里在轨迹上取一个标记点，位置按线段内距离插值。
  ///
  /// 跨记录段（[RidePoint.gapBefore]）与 >1km 的跳点不参与，避免在断点两侧
  /// 凭空生成里程碑。最多 [maxMilestones] 个，防止超长轨迹塞爆原生层；
  /// 调用方在 1km 密度下会放宽到 80 个。
  ///
  /// 传入 [zoom] 时按屏幕像素去重：折返路线上两个里程碑可能落在同一块地方
  /// （比如 30km 与 60km 都在这条街上），只靠里程间隔解决不了，这里把与已
  /// 放置标签像素距离小于 [labelGap] 的候选点直接丢掉。
  List<({int km, LatLng position})> kmMilestones(
    List<RidePoint> points, {
    double intervalKm = 2,
    int maxMilestones = 40,
    double? zoom,
    Size labelGap = const Size(56, 30),
  }) {
    if (points.length < 2 || intervalKm <= 0) return const [];
    final result = <({int km, LatLng position})>[];
    final placed = <({double x, double y})>[];
    var traveledM = 0.0;
    var nextKm = intervalKm;
    for (var i = 1; i < points.length; i++) {
      final prev = points[i - 1];
      final cur = points[i];
      if (cur.gapBefore) continue;
      final meters = _horizontalMeters(prev, cur);
      if (meters <= 0 || meters >= 1000) continue;
      final segmentStart = traveledM;
      traveledM += meters;
      while (nextKm * 1000 > segmentStart &&
          nextKm * 1000 <= traveledM &&
          result.length < maxMilestones) {
        final atKm = nextKm;
        nextKm += intervalKm;
        final km = atKm.round();
        // 里程单调递增，一旦越过标签资源范围后面都不会再合法。
        if (km > maxKmLabel) return result;
        final ratio = (atKm * 1000 - segmentStart) / meters;
        final lat = prev.lat + (cur.lat - prev.lat) * ratio;
        final lon = prev.lon + (cur.lon - prev.lon) * ratio;
        final c = wgs84ToGcj02(lat, lon);
        if (zoom != null) {
          final px = _worldPixel(c.lat, c.lon, zoom);
          final overlaps = placed.any((p) =>
              (p.x - px.x).abs() < labelGap.width &&
              (p.y - px.y).abs() < labelGap.height);
          if (overlaps) continue;
          placed.add(px);
        }
        result.add((km: km, position: LatLng(c.lat, c.lon)));
      }
    }
    return result;
  }

  /// 把里程标记合成原生 Marker，图标取自预生成的 km_N.png 资源。
  Set<Marker> kmMarkers(
    List<RidePoint> points, {
    double intervalKm = 2,
    double? zoom,
  }) {
    return {
      for (final milestone in kmMilestones(
        points,
        intervalKm: intervalKm,
        maxMilestones: intervalKm <= 1 ? 80 : 40,
        zoom: zoom,
      ))
        Marker(
          id: 'ride-km-${milestone.km}',
          position: milestone.position,
          icon: BitmapDescriptor.fromAsset(
            'assets/markers/km/km_${milestone.km}.png',
            width: 44,
            height: 20,
          ),
          anchor: const Offset(0.5, 0.5),
          zIndex: 1,
        ),
    };
  }

  static double _horizontalMeters(RidePoint a, RidePoint b) {
    const radius = 6371000.0;
    final dLat = (b.lat - a.lat) * math.pi / 180;
    final dLon = (b.lon - a.lon) * math.pi / 180;
    final lat1 = a.lat * math.pi / 180;
    final lat2 = b.lat * math.pi / 180;
    final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1) *
            math.cos(lat2) *
            math.sin(dLon / 2) *
            math.sin(dLon / 2);
    return radius * 2 * math.atan2(math.sqrt(h), math.sqrt(1 - h));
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
}
