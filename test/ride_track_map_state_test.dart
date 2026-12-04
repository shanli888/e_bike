import 'package:bike_computer/models/ride_record.dart';
import 'package:bike_computer/services/coordinate_transform.dart';
import 'package:bike_computer/services/ride_track_colors.dart';
import 'package:bike_computer/services/ride_track_map_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tencent_map/flutter_tencent_map.dart';
import 'package:flutter_test/flutter_test.dart';

RidePoint _p(
  double lat,
  double lon, {
  double speed = 10,
  bool gapBefore = false,
  int second = 0,
}) =>
    RidePoint(
      lat: lat,
      lon: lon,
      alt: 0,
      t: DateTime(2026, 11, 21, 9).add(Duration(seconds: second)),
      speedKmh: speed,
      gapBefore: gapBefore,
    );

void main() {
  final state = RideTrackMapState();

  group('轨迹可见性', () {
    test('少于两个点画不出折线', () {
      expect(state.canShow(const []), isFalse);
      expect(state.canShow([_p(31.23, 121.47)]), isFalse);
      expect(state.polylines([_p(31.23, 121.47)]), isEmpty);
      expect(state.canShow([_p(31.23, 121.47), _p(31.24, 121.48)]), isTrue);
    });

    test('单点没有标记重复，空轨迹没有标记', () {
      expect(state.markers(const []), isEmpty);
      expect(state.markers([_p(31.23, 121.47)]), hasLength(1));
      expect(
        state.markers([_p(31.23, 121.47), _p(31.24, 121.48)]),
        hasLength(2),
      );
    });

    test('起终点用不同小图标且中心对齐坐标', () {
      final marks = state.markers([_p(31.23, 121.47), _p(31.24, 121.48)]);
      final start = marks.firstWhere((m) => m.id == 'ride-start');
      final end = marks.firstWhere((m) => m.id == 'ride-end');
      // 两张图标不同 → 起点绿环 / 终点红点可区分方向。
      expect(start.icon, isNot(end.icon));
      expect(start.icon, isNot(BitmapDescriptor.defaultMarker));
      // 圆点按中心对齐，不再用默认水滴的底部锚点。
      expect(start.anchor, const Offset(0.5, 0.5));
      expect(end.anchor, const Offset(0.5, 0.5));
    });
  });

  group('分色折线', () {
    test('匀速轨迹合成一条中间色折线', () {
      final lines = state.polylines([
        _p(31.230, 121.470, speed: 20, second: 0),
        _p(31.231, 121.471, speed: 20, second: 10),
        _p(31.232, 121.472, speed: 20, second: 20),
      ]);
      expect(lines, hasLength(1));
      expect(lines.first.points, hasLength(3));
      expect(lines.first.color, RideTrackColors.steadyColor);
    });

    test('快慢差异明显时切成多段不同颜色', () {
      final lines = state.polylines([
        _p(31.230, 121.470, speed: 5, second: 0),
        _p(31.231, 121.471, speed: 6, second: 10),
        _p(31.232, 121.472, speed: 5.5, second: 20),
        _p(31.233, 121.473, speed: 12, second: 30),
        _p(31.234, 121.474, speed: 12.5, second: 40),
        _p(31.235, 121.475, speed: 13, second: 50),
      ]);
      expect(lines.length, greaterThan(1));
      final colors = lines.map((l) => l.color).toSet();
      expect(colors.length, greaterThan(1), reason: '至少两档颜色');
    });

    test('合并记录的段间断裂不会被连成假轨迹', () {
      final lines = state.polylines([
        _p(31.230, 121.470, second: 0),
        _p(31.231, 121.471, second: 10),
        // 中间换了另一段骑行：这里必须断线。
        _p(31.300, 121.500, second: 20, gapBefore: true),
        _p(31.301, 121.501, second: 30),
      ]);
      expect(lines, hasLength(2));
      final segments = lines.toList()
        ..sort((a, b) => a.points.first.latitude
            .compareTo(b.points.first.latitude));
      expect(segments[0].points, hasLength(2));
      expect(segments[1].points, hasLength(2));
      // 跨断点的那条连线（31.231 → 31.300）不应出现在任何折线里。
      for (final line in segments) {
        expect(
          line.points.any((p) => p.latitude > 31.25 && p.latitude < 31.29),
          isFalse,
        );
      }
    });

    test('折线坐标已转成 GCJ-02，和底图对齐', () {
      const lat = 31.230;
      const lon = 121.470;
      final lines = state.polylines([
        _p(lat, lon, second: 0),
        _p(31.231, 121.471, second: 10),
      ]);
      final expected = wgs84ToGcj02(lat, lon);
      expect(lines.first.points.first.latitude, closeTo(expected.lat, 1e-9));
      expect(lines.first.points.first.longitude, closeTo(expected.lon, 1e-9));
      expect(expected.lat, isNot(closeTo(lat, 1e-6)));
    });

    test('色段数量受上限约束', () {
      // 速度在高低之间反复跳变，理论上会切出大量碎段。
      final points = <RidePoint>[
        for (var i = 0; i < 200; i++)
          _p(31.23 + i * 0.0005, 121.47 + i * 0.0005,
              speed: i.isEven ? 4.0 : 18.0, second: i * 5),
      ];
      final lines = RideTrackMapState(maxSegments: 6).polylines(points);
      expect(lines.length, lessThanOrEqualTo(6));
    });
  });

  group('自动取景相机', () {
    const viewport = Size(390, 396);

    test('中心落在包围盒中点并转成 GCJ-02', () {
      final camera = state.camera(
        [_p(31.230, 121.470), _p(31.240, 121.480)],
        viewport,
      );
      final expected = wgs84ToGcj02(31.235, 121.475);
      expect(camera.target.latitude, closeTo(expected.lat, 1e-9));
      expect(camera.target.longitude, closeTo(expected.lon, 1e-9));
    });

    test('轨迹越大缩放越小，且都落在可视级别内', () {
      final tight = state.camera(
        [_p(31.2300, 121.4700), _p(31.2305, 121.4705)],
        viewport,
      );
      final loose = state.camera(
        [_p(31.20, 121.44), _p(31.30, 121.54)],
        viewport,
      );
      expect(tight.zoom, greaterThan(loose.zoom));
      expect(tight.zoom, inInclusiveRange(state.minZoom, state.maxZoom));
      expect(loose.zoom, inInclusiveRange(state.minZoom, state.maxZoom));
    });

    test('单点给默认近距离级别，空轨迹给国内中心', () {
      final one = state.camera([_p(31.23, 121.47)], viewport);
      expect(one.zoom, state.singlePointZoom);
      final none = state.camera(const [], viewport);
      expect(none.zoom, state.singlePointZoom);
      expect(none.target.latitude, closeTo(39.9087, 1e-3));
    });

    test('视口越大，同一轨迹能用更高的缩放级别', () {
      final small = state.camera(
        [_p(31.230, 121.470), _p(31.240, 121.480)],
        const Size(200, 200),
      );
      final large = state.camera(
        [_p(31.230, 121.470), _p(31.240, 121.480)],
        const Size(800, 800),
      );
      expect(large.zoom, greaterThan(small.zoom));
    });
  });
}
