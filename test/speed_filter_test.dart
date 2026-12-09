import 'package:bike_computer/services/speed_filter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('手机静止：定位噪声不会让速度跳出 0', () {
    final filter = SpeedFilter();
    // 静止时 GPS 速度常见的抖动范围：0 ~ 3 km/h 反复横跳
    for (final raw in [0.0, 0.4, 1.2, 2.1, 0.7, 2.8, 0.0, 1.5]) {
      expect(filter.update(raw), 0, reason: '静止时喂 $raw km/h 应显示 0');
      expect(filter.isMoving, isFalse);
    }
  });

  test('单点毛刺被挡掉，不显示速度', () {
    final filter = SpeedFilter();
    expect(filter.update(0), 0);
    // 一个 5.4 km/h 的毛刺
    expect(filter.update(5.4), 0, reason: '第一个越过死区的样本要先按住');
    expect(filter.isMoving, isFalse);
    // 下一个样本落回死区，毛刺作废
    expect(filter.update(0.6), 0);
    expect(filter.isMoving, isFalse);
  });

  test('连续越过死区才认定在动，起步不做爬坡', () {
    final filter = SpeedFilter();
    expect(filter.update(12), 0);
    expect(filter.update(12), 12, reason: '确认在动后直接跟上真实速度');
    expect(filter.isMoving, isTrue);
  });

  test('运动中做轻度平滑，读数不跟着噪声跳', () {
    final filter = SpeedFilter();
    filter.update(20);
    filter.update(20);
    final smoothed = filter.update(24);
    expect(smoothed, greaterThan(20));
    expect(smoothed, lessThan(24), reason: '平滑后应落在两次读数之间');
  });

  test('掉回死区立刻归零，不需要确认', () {
    final filter = SpeedFilter();
    filter.update(18);
    filter.update(18);
    expect(filter.value, 18);
    expect(filter.update(1.5), 0, reason: '停车瞬间就该读到 0');
    expect(filter.isMoving, isFalse);
    expect(filter.value, 0);
  });

  test('异常值当静止处理', () {
    final filter = SpeedFilter();
    expect(filter.update(double.nan), 0);
    expect(filter.update(-3), 0);
    expect(filter.update(300), 0);
    expect(filter.isMoving, isFalse);
  });

  test('reset 后回到未起步状态', () {
    final filter = SpeedFilter();
    filter.update(10);
    filter.update(10);
    expect(filter.isMoving, isTrue);
    filter.reset();
    expect(filter.value, 0);
    expect(filter.isMoving, isFalse);
    // 重新起步仍需要两个样本确认
    expect(filter.update(10), 0);
    expect(filter.update(10), 10);
  });
}
