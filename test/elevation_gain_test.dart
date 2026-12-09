import 'package:bike_computer/models/ride_record.dart';
import 'package:bike_computer/services/elevation_gain.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ElevationGainCalculator', () {
    test('静止抖动不产生爬升', () {
      final c = ElevationGainCalculator();
      c.seed(12.0);
      for (final alt in <double>[12, 9, 14, 10, 15, 11, 13, 8]) {
        // 停车时水平位移不足 3m，高度再跳也不算。
        c.add(alt, horizontalM: 1.0);
      }
      expect(c.ascentM, 0);
      expect(c.descentM, 0);
    });

    test('GPS 高度噪声不再被逐点累加', () {
      const pattern = <double>[0, 2.5, -1.5, 3, -2, 1.5, -3, 2, 0.5, -2.5];
      final c = ElevationGainCalculator();
      c.seed(10.0);

      var legacy = 0.0;
      var previous = 10.0;
      for (var i = 0; i < 300; i++) {
        final alt = 10 + pattern[i % pattern.length];
        c.add(alt, horizontalM: 5.0);
        final dh = alt - previous;
        if (dh.abs() >= 1) legacy += dh.abs();
        previous = alt;
      }

      expect(legacy, greaterThan(100)); // 旧算法会堆出几百米假爬升
      expect(c.ascentM + c.descentM, lessThan(legacy / 5));
    });

    test('真实缓坡爬升不被死区吃掉', () {
      final c = ElevationGainCalculator();
      c.seed(100.0);
      for (var i = 1; i <= 100; i++) {
        // 每点前进 5m、上升 0.4m：全程 40m 爬升。
        c.add(100 + i * 0.4, horizontalM: 5.0);
      }
      expect(c.ascentM, closeTo(40, 2.5));
      expect(c.descentM, 0);
    });

    test('定位哨兵值只更新基准，不制造假爬升', () {
      final c = ElevationGainCalculator();
      c.seed(50.0);
      c.add(60, horizontalM: 10.0);
      c.add(-9999, horizontalM: 10.0); // 高度丢失
      c.add(61, horizontalM: 10.0);
      expect(c.ascentM, lessThan(15));
      expect(c.descentM, lessThan(15));
    });

    test('按轨迹离线重算，跨段不累计', () {
      DateTime t(int s) => DateTime(2026).add(Duration(seconds: s));
      final points = <RidePoint>[
        RidePoint(lat: 30, lon: 120, alt: 10, t: t(0)),
        RidePoint(lat: 30.0003, lon: 120, alt: 12, t: t(1)),
        RidePoint(lat: 30.0006, lon: 120, alt: 14, t: t(2)),
        RidePoint(lat: 30.0009, lon: 120, alt: 8, t: t(3), gapBefore: true),
        RidePoint(lat: 30.0012, lon: 120, alt: 6, t: t(4)),
      ];
      final result = ElevationGainCalculator.fromPoints(points);
      // 段内短距离起伏被 3 点窗口平滑；跨段的 14→8 不能被当成一次下降。
      expect(result.ascentM, 0);
      expect(result.descentM, 0);
    });

    test('空轨迹返回零', () {
      final result = ElevationGainCalculator.fromPoints(const []);
      expect(result.ascentM, 0);
      expect(result.descentM, 0);
    });
  });
}
