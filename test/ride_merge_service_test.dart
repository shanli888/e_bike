import 'package:bike_computer/models/ride_record.dart';
import 'package:bike_computer/services/ride_merge_service.dart';
import 'package:flutter_test/flutter_test.dart';

RideSession _ride(
  String id,
  DateTime start, {
  double distance = 2,
  int moving = 600,
  double maxSpeed = 20,
  double ascent = 30,
  double descent = 25,
  int calories = 40,
  double? heartRate,
}) {
  final points = List.generate(4, (i) {
    return RidePoint(
      lat: 31.23 + i * 0.001 + (id == 'b' ? 0.1 : 0),
      lon: 121.47 + i * 0.001,
      alt: 10 + i.toDouble(),
      t: start.add(Duration(minutes: i)),
      speedKmh: 15 + i.toDouble(),
    );
  });
  return RideSession(
    id: id,
    startTime: start,
    endTime: start.add(const Duration(minutes: 12)),
    movingSeconds: moving,
    distanceKm: distance,
    avgSpeedKmh: distance / (moving / 3600),
    maxSpeedKmh: maxSpeed,
    ascentM: ascent,
    descentM: descent,
    calories: calories,
    name: '第$id段',
    points: points,
    avgHeartRate: heartRate,
  );
}

void main() {
  const service = RideMergeService();
  final a = _ride('a', DateTime(2026, 11, 25, 9));
  final b = _ride('b', DateTime(2026, 11, 25, 10),
      distance: 3, moving: 900, maxSpeed: 32, ascent: 45, descent: 40,
      calories: 60, heartRate: 140);

  test('汇总指标相加，均速按合计距离/合计移动时长重算', () {
    final merged = service.merge([a, b], id: 'merged');
    expect(merged.id, 'merged');
    expect(merged.startTime, a.startTime);
    expect(merged.endTime, b.endTime);
    expect(merged.distanceKm, closeTo(5, 1e-9));
    expect(merged.movingSeconds, 1500);
    expect(merged.avgSpeedKmh, closeTo(5 / (1500 / 3600), 1e-9));
    expect(merged.maxSpeedKmh, 32);
    expect(merged.ascentM, closeTo(75, 1e-9));
    expect(merged.descentM, closeTo(65, 1e-9));
    expect(merged.calories, 100);
  });

  test('无论传入顺序，轨迹按开始时间拼接并标记段间断点', () {
    final merged = service.merge([b, a], id: 'merged');
    expect(merged.points.length, 8);
    expect(merged.points.take(4).map((p) => p.lat), a.points.map((p) => p.lat));
    expect(merged.points.skip(4).map((p) => p.lat), b.points.map((p) => p.lat));
    expect(
        merged.points.where((p) => p.gapBefore).map((p) => p.t).toList(), [b.points.first.t]);
    // 原记录不受影响。
    expect(a.points.any((p) => p.gapBefore), isFalse);
  });

  test('断点标记可随 JSON 落盘/读取，老记录仍兼容', () {
    final merged = service.merge([a, b], id: 'merged');
    final restored = RideSession.fromJsonString(merged.toJsonString());
    expect(restored.points.where((p) => p.gapBefore), hasLength(1));
    expect(RidePoint.fromJson({'lat': 1.0, 'lon': 2.0, 'alt': 0, 't': 0}).gapBefore,
        isFalse);
  });

  test('默认名称带段数，可指定名称；少于两段或重复 id 报错', () {
    expect(service.merge([a, b]).name, '合并骑行（2 段）');
    expect(service.merge([a, b], name: '  周末骑行  ').name, '周末骑行');
    expect(() => service.merge([a]), throwsArgumentError);
    expect(() => service.merge([a, a]), throwsArgumentError,
        reason: '重复 id 去重后只剩一段，不允许合并');
  });

  test('传感器预留字段按移动时长加权平均', () {
    final merged = service.merge([a, b], id: 'merged');
    // a 无心率，只有 b 有值。
    expect(merged.avgHeartRate, closeTo(140, 1e-9));
    expect(merged.avgCadence, isNull);
  });
}
