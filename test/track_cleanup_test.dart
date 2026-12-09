import 'package:bike_computer/models/ride_record.dart';
import 'package:bike_computer/services/track_cleanup.dart';
import 'package:flutter_test/flutter_test.dart';

/// 纬度每 0.0001° 约 11m；漂移点放在经度方向约 38m 外。
RidePoint _p(
  double lat,
  double lon, {
  int second = 0,
  double speed = 18,
  bool gapBefore = false,
}) =>
    RidePoint(
      lat: lat,
      lon: lon,
      alt: 10,
      t: DateTime(2026, 12, 7, 9).add(Duration(seconds: second)),
      speedKmh: speed,
      accuracy: 5,
      gapBefore: gapBefore,
    );

List<RidePoint> _straight(int count, {double lon = 121.47}) => [
      for (var i = 0; i < count; i++)
        _p(31.23 + i * 0.00005, lon, second: i),
    ];

void main() {
  const cleanup = TrackCleanup();

  group('漂移点剔除', () {
    test('单个突然外跳又跳回的点被剔除且断口被补齐', () {
      final points = _straight(20);
      points[8] = _p(points[8].lat, 121.4704, second: 8); // 约 38m 漂移
      final result = cleanup.clean(points);

      expect(result.removedCount, 1);
      // 原位置只剩插值点，不再出现远离基线的坐标。
      for (final p in result.points) {
        expect((p.lon - 121.47).abs(), lessThan(0.0002),
            reason: '漂移点不应留在轨迹里');
      }
      // 插值点把断口补上，最大步长仍接近正常采样间距。
      for (var i = 1; i < result.points.length; i++) {
        expect(TrackCleanup.distanceM(result.points[i - 1], result.points[i]),
            lessThan(20));
      }
    });

    test('连续多个漂移点会被逐轮剥掉', () {
      final points = _straight(24);
      for (var i = 8; i <= 11; i++) {
        points[i] = _p(points[i].lat, 121.4704, second: i);
      }
      final result = cleanup.clean(points);

      expect(result.removedCount, 4);
      expect(
        result.points.every((p) => (p.lon - 121.47).abs() < 0.0002),
        isTrue,
      );
      expect(result.filledCount, greaterThan(0));
    });

    test('路口直角转弯不被误判为漂移，转弯附近的漂移仍被剔除', () {
      // 先向北，再向东，最后再向北；每点约 5~10m。
      final points = <RidePoint>[
        for (var i = 0; i < 12; i++) _p(31.23 + i * 0.000045, 121.47, second: i),
        for (var i = 0; i < 12; i++)
          _p(31.23 + 11 * 0.000045, 121.47 + i * 0.00005, second: 12 + i),
        for (var i = 0; i < 6; i++)
          _p(31.23 + 11 * 0.000045 + i * 0.000045,
              121.47 + 11 * 0.00005, second: 24 + i),
      ];
      // 转弯后一段直道上放一个 ~16m 的东向漂移点。
      points[27] = _p(points[27].lat, 121.47 + 11 * 0.00005 + 0.00016,
          second: 27);
      final result = cleanup.clean(points);

      // 两个路口拐点保留
      for (final idx in [11, 12, 23, 24]) {
        expect(
          result.points.any((p) =>
              (p.lat - points[idx].lat).abs() < 1e-7 &&
              (p.lon - points[idx].lon).abs() < 1e-7),
          isTrue,
          reason: '路口转弯点 $idx 不应被误判为漂移',
        );
      }
      // 漂移点被剔除
      expect(
        result.points.any((p) =>
            (p.lat - points[27].lat).abs() < 1e-7 &&
            (p.lon - points[27].lon).abs() < 1e-7),
        isFalse,
      );
    });

    test('正常轨迹不被改动，重复清洗结果稳定', () {
      final points = _straight(30);
      final first = cleanup.clean(points);
      expect(first.removedCount, 0);
      expect(first.filledCount, 0);
      expect(
        first.points.map((p) => [p.lat, p.lon]),
        points.map((p) => [p.lat, p.lon]),
      );

      final second = cleanup.clean(first.points);
      expect(second.points, hasLength(first.points.length));
    });

    test('采样很稀的轨迹不会因邻点不足被误杀', () {
      // 每点间隔约 111m，超过邻点半径；没有足够邻点就不做漂移判断。
      final points = [
        for (var i = 0; i < 10; i++) _p(31.23 + i * 0.001, 121.47, second: i),
      ];
      final result = cleanup.clean(points);
      expect(result.removedCount, 0);
    });
  });

  group('断口处理', () {
    test('合并骑行的段间断点始终保留，不跨段插值', () {
      final first = _straight(10);
      final second = [
        _p(31.4, 121.6, second: 100, gapBefore: true),
        _p(31.40005, 121.6, second: 101),
        _p(31.4001, 121.6, second: 102),
      ];
      final result = cleanup.clean([...first, ...second]);

      expect(result.points.where((p) => p.gapBefore), hasLength(1));
      expect(result.points.firstWhere((p) => p.gapBefore).lat, 31.4);
      expect(
        result.points.every((p) => p.lat < 31.39 || p.lat >= 31.4),
        isTrue,
        reason: '不应在两段之间生成插值点',
      );
    });

    test('原本稀疏采样的长间隔不被误标为断点', () {
      final points = [
        ..._straight(10),
        _p(31.30, 121.47, second: 100), // 约 380m 外
        _p(31.30005, 121.47, second: 101),
        _p(31.3001, 121.47, second: 102),
      ];
      final result = cleanup.clean(points);
      final marker = result.points.firstWhere((p) => p.lat > 31.29);
      expect(marker.gapBefore, isFalse);
    });

    test('漂移点剔除后留下的大洞标记为断点而不是画假直线', () {
      final points = _straight(24);
      for (var i = 8; i <= 12; i++) {
        points[i] = _p(points[i].lat, 121.4704, second: i);
      }
      // 把填充上限压到 20m，制造一个「剔除后无法补齐」的断口。
      final result = const TrackCleanup(maxFillM: 20).clean(points);
      final after = result.points.firstWhere((p) => p.lat > points[12].lat);
      expect(after.gapBefore, isTrue);
    });

    test('插值点的时间、速度与高程都在两端之间', () {
      final points = _straight(20);
      points[7] = _p(points[7].lat, 121.47, second: 7, speed: 18);
      points[13] = _p(points[13].lat, 121.47, second: 13, speed: 40);
      for (var i = 8; i <= 12; i++) {
        points[i] = _p(points[i].lat, 121.4704, second: i, speed: 60);
      }
      final result = cleanup.clean(points);
      final inserted = result.points
          .where((p) => p.speedKmh > 18.1 && p.speedKmh < 39.9)
          .toList();
      expect(inserted, isNotEmpty);
      for (final p in inserted) {
        expect(p.speedKmh, inInclusiveRange(18, 40));
        expect(p.alt, 10);
        expect(p.t.isAfter(points[7].t), isTrue);
        expect(p.t.isBefore(points[13].t), isTrue);
      }
    });
  });
}
