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

    test('快慢差异明显时生成细腻过渡色，避开原生渐变与白色底线', () {
      final lines = state.polylines([
        _p(31.230, 121.470, speed: 5, second: 0),
        _p(31.231, 121.471, speed: 6, second: 10),
        _p(31.232, 121.472, speed: 5.5, second: 20),
        _p(31.233, 121.473, speed: 12, second: 30),
        _p(31.234, 121.474, speed: 12.5, second: 40),
        _p(31.235, 121.475, speed: 13, second: 50),
      ]);
      expect(lines.map((l) => l.color.toARGB32()).toSet().length,
          greaterThan(100));
      for (final line in lines) {
        expect(line.toMap()['gradient'], isFalse);
        expect(line.segmentColors, isNull);
        expect(line.borderWidth, 0);
        expect(line.color, isNot(const Color(0xCCFFFFFF)));
      }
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
        ..sort((a, b) =>
            a.points.first.latitude.compareTo(b.points.first.latitude));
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

    test('长轨迹色段有上限，所有转弯坐标完整保留且接缝连续', () {
      final points = <RidePoint>[
        for (var i = 0; i < 200; i++)
          _p(31.23 + i * 0.0005, 121.47 + i * 0.0005,
              speed: 4.0 + (i % 100) / 2, second: i * 5),
      ];
      final lines = state.polylines(points).toList();
      expect(lines.length,
          lessThanOrEqualTo(RideTrackMapState.maxColorSegments + 1));
      final coords = <LatLng>{};
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (i > 0) {
          expect(line.points.first, lines[i - 1].points.last);
        }
        coords.addAll(line.points);
      }
      expect(lines.map((l) => l.color.toARGB32()).toSet().length,
          greaterThan(100));
      for (final point in points) {
        final transformed = wgs84ToGcj02(point.lat, point.lon);
        expect(coords, contains(LatLng(transformed.lat, transformed.lon)));
      }
    });

    test('全是断点时不画虚假的兜底直线', () {
      expect(
          state.polylines([
            _p(31.23, 121.47),
            _p(31.24, 121.48, gapBefore: true),
            _p(31.25, 121.49, gapBefore: true),
          ]),
          isEmpty);
    });

    test('渐变短段在真实断点处断开，不跨空白补线', () {
      final points = [
        for (var i = 0; i < 30; i++)
          _p(31.23 + i * 0.001, 121.47,
              speed: 4.0 + i % 15, second: i * 5, gapBefore: i == 15),
      ];
      final lines = state.polylines(points);
      final before = wgs84ToGcj02(points[14].lat, points[14].lon);
      final after = wgs84ToGcj02(points[15].lat, points[15].lon);
      for (final line in lines) {
        expect(
            line.points.every((p) => p.latitude <= before.lat) ||
                line.points.every((p) => p.latitude >= after.lat),
            isTrue);
      }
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

  group('公里标记', () {
    test('每隔 2km 在轨迹上插值出一个标记', () {
      final points = <RidePoint>[
        _p(31.23, 121.47),
        for (var i = 1; i <= 60; i++) _p(31.23 + i * 0.001, 121.47),
      ];
      final milestones = state.kmMilestones(points);
      expect(milestones.map((m) => m.km), [2, 4, 6]);

      // 每点约 111m，2km 应在第 18 个线段附近。
      expect(milestones.first.position.latitude,
          closeTo(31.23 + 18 * 0.001, 0.002));
    });

    test('跳点与断点不生成虚假标记', () {
      final points = <RidePoint>[
        _p(31.23, 121.47),
        _p(31.23, 121.471), // 约 100m
        _p(31.23, 121.491, gapBefore: true), // 跨段 2km，不计
      ];
      expect(state.kmMilestones(points), isEmpty);
    });

    test('标记使用预生成的公里标签资源', () {
      final points = <RidePoint>[
        _p(31.23, 121.47),
        for (var i = 1; i <= 60; i++) _p(31.23 + i * 0.001, 121.47),
      ];
      final markers = state.kmMarkers(points);
      expect(markers.map((m) => m.id), containsAll(['ride-km-2', 'ride-km-4']));
      final km2 = markers.firstWhere((m) => m.id == 'ride-km-2');
      expect(km2.icon.toJson(), contains('assets/markers/km/km_2.png'));
    });

    test('放大后里程碑间隔从 2km 切换到 1km', () {
      expect(state.kmIntervalForZoom(13, 30), 2);
      expect(state.kmIntervalForZoom(14, 30), 1);
    });

    test('1km 间隔能生成奇数里程碑并引用对应标签', () {
      final points = <RidePoint>[
        _p(31.23, 121.47),
        for (var i = 1; i <= 60; i++) _p(31.23 + i * 0.001, 121.47),
      ];
      final milestones = state.kmMilestones(points, intervalKm: 1);
      expect(milestones.map((m) => m.km), containsAll([1, 2, 3, 5]));
      final markers = state.kmMarkers(points, intervalKm: 1);
      final km1 = markers.firstWhere((m) => m.id == 'ride-km-1');
      expect(km1.icon.toJson(), contains('assets/markers/km/km_1.png'));
    });

    test('缩放越远间隔越大，一屏内的标签数量不会失控', () {
      final intervals = [
        for (var z = 16.0; z >= 8; z -= 2) state.kmIntervalForZoom(z, 30),
      ];
      for (var i = 1; i < intervals.length; i++) {
        expect(intervals[i], greaterThanOrEqualTo(intervals[i - 1]),
            reason: '看得越远，间隔只能变大不能变小');
      }
      // 近距离按 1km 精细标，缩到省域级别退化为 50km。
      expect(intervals.first, 1);
      expect(intervals.last, 50);
    });

    test('几十公里的轨迹不会每 2km 就插一个标签', () {
      // 直线约 60km：旧逻辑固定 2km 会生成 30 个标签，屏幕上一片压盖。
      // 点距取 0.005 度（约 557m），太大会被当成跳点过滤掉。
      final points = <RidePoint>[
        for (var i = 0; i <= 108; i++)
          _p(31.0 + i * 0.005, 121.47, second: i * 60),
      ];
      // 整条轨迹落在一屏里时缩放约 10~11，间隔应放大到 10km 以上。
      final interval = state.kmIntervalForZoom(10.5, 31.0);
      expect(interval, greaterThanOrEqualTo(10));
      final milestones =
          state.kmMilestones(points, intervalKm: interval, zoom: 10.5);
      expect(milestones.length, lessThanOrEqualTo(8));
      expect(milestones.map((m) => m.km), contains(10));
    });

    test('折返路线上挤在一起的标签只保留一个', () {
      // 去程沿 121.470 北上 5km，回程沿 121.4715（东移约 140m）原路南下。
      // 4km 与 6km 落在几乎同一个点上，只靠里程间隔分不开。
      final points = <RidePoint>[
        for (var i = 0; i <= 45; i++)
          _p(31.23 + i * 0.001, 121.470, second: i),
        for (var i = 45; i >= 0; i--)
          _p(31.23 + i * 0.001, 121.4715, second: 100 + 45 - i),
      ];
      final plain = state.kmMilestones(points, intervalKm: 2);
      expect(plain.map((m) => m.km), [2, 4, 6, 8, 10]);

      final deduped =
          state.kmMilestones(points, intervalKm: 2, zoom: 13);
      expect(deduped.map((m) => m.km), [2, 4, 10],
          reason: '6km 与 4km、8km 与 2km 重叠，应被丢掉；10km 离起点够远保留');
    });

    test('超出标签资源范围的里程碑不再生成', () {
      // 0.005 度约 557m，200 个点约 111km。
      final points = <RidePoint>[
        for (var i = 0; i <= 200; i++)
          _p(31.0 + i * 0.005, 121.47, second: i * 60),
      ];
      final milestones = state.kmMilestones(points, intervalKm: 10);
      expect(milestones.map((m) => m.km), [10, 20, 30, 40, 50, 60, 70, 80]);
      expect(
        milestones.every((m) => m.km <= RideTrackMapState.maxKmLabel),
        isTrue,
        reason: 'km_81.png 之后没有资源，生成了会让原生层找不到图',
      );
    });
  });
}
