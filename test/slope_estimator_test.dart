import 'package:bike_computer/services/slope_estimator.dart';
import 'package:flutter_test/flutter_test.dart';

double? _feed(
  SlopeEstimator estimator,
  List<double> altitudes, {
  double stepM = 5,
  double speedKmh = 15,
}) {
  double? value;
  for (final alt in altitudes) {
    value = estimator.add(
      altitude: alt,
      horizontalM: stepM,
      speedKmh: speedKmh,
    );
  }
  return value;
}

void main() {
  group('SlopeEstimator 窗口坡度', () {
    test('按 25m 窗口高差/距离算坡度，而不是相邻两点', () {
      final estimator = SlopeEstimator();
      final value = _feed(estimator, <double>[100, 98.5, 97, 95.5, 94]);
      // 中值 97，起点 100，距离 25m → -12%
      expect(value, closeTo(-12, 1e-6));
    });

    test('窗口内中值挡住单个高程跳点', () {
      final estimator = SlopeEstimator();
      final value = _feed(estimator, <double>[100, 120, 99, 98, 97]);
      // 120 是毛刺，中值仍为 99 → -4%
      expect(value, closeTo(-4, 1e-6));
    });

    test('超出合理范围的坡度不钳成 ±100%，保留上一有效值', () {
      final estimator = SlopeEstimator();
      expect(_feed(estimator, <double>[100, 98.5, 97, 95.5, 94]),
          closeTo(-12, 1e-6));
      final value = _feed(estimator, <double>[96, 90, 80, 70, 60]);
      // -68% 超过 45% 上限，被判为无效；显示值仍为 -12%
      expect(value, closeTo(-12, 1e-6));
    });

    test('低速静止时不更新，也不累积窗口', () {
      final estimator = SlopeEstimator();
      final still = _feed(
        estimator,
        <double>[100, 103, 98, 106, 95],
        speedKmh: 0,
      );
      expect(still, isNull);
      expect(_feed(estimator, <double>[100, 98.5, 97, 95.5, 94]),
          closeTo(-12, 1e-6));
    });

    test('水平跳点丢弃并重置窗口，已显示值保留', () {
      final estimator = SlopeEstimator();
      expect(_feed(estimator, <double>[100, 98.5, 97, 95.5, 94]),
          closeTo(-12, 1e-6));
      final retained = estimator.add(
        altitude: 50,
        horizontalM: 200,
        speedKmh: 15,
      );
      expect(retained, closeTo(-12, 1e-6));
      // 新窗口以 50 为基准，中值 48 → -8%，EMA 0.7/0.3
      final value = _feed(estimator, <double>[50, 49, 48, 47, 46]);
      expect(value, closeTo(-12 * 0.7 + -8 * 0.3, 1e-6));
    });

    test('reset 清空显示值', () {
      final estimator = SlopeEstimator();
      _feed(estimator, <double>[100, 98.5, 97, 95.5, 94]);
      estimator.reset();
      expect(estimator.value, isNull);
    });
  });
}
