import 'package:bike_computer/models/ride_record.dart';
import 'package:bike_computer/services/ride_track_colors.dart';
import 'package:flutter_test/flutter_test.dart';

RidePoint point(int i, double speed, {bool gap = false}) => RidePoint(
      lat: 31.23 + i * 0.0001,
      lon: 121.47,
      alt: 0,
      t: DateTime(2026, 12, 8).add(Duration(seconds: i * 5)),
      speedKmh: speed,
      gapBefore: gap,
    );

void main() {
  test('色带保留红黄绿语义并提供细腻中间色', () {
    expect(RideTrackColors.colorAt(0), RideTrackColors.palette.first);
    expect(RideTrackColors.colorAt(0.5), RideTrackColors.steadyColor);
    expect(RideTrackColors.colorAt(1), RideTrackColors.palette.last);
    final colors = [
      for (var i = 0; i <= 256; i++) RideTrackColors.colorAt(i / 256)
    ];
    expect(colors.toSet().length, greaterThan(250));
  });

  test('逐渐加速时产生超过五档的连续颜色', () {
    final colors = RideTrackColors.pointColors([
      for (var i = 0; i < 100; i++) point(i, 5 + i / 2),
    ]);
    expect(colors, hasLength(100));
    expect(colors.toSet().length, greaterThan(40));
    expect(colors.first, RideTrackColors.palette.first);
    expect(colors.last, RideTrackColors.palette.last);
  });

  test('匀速与缺少速度时仍使用稳定回退色', () {
    expect(RideTrackColors.pointColors([point(0, 20), point(1, 20.1)]),
        everyElement(RideTrackColors.steadyColor));
    expect(RideTrackColors.pointColors([point(0, 0), point(0, 0)]),
        everyElement(RideTrackColors.unknownColor));
    expect(RideTrackColors.pointColors([]), isEmpty);
    expect(RideTrackColors.pointColors([point(0, 20)]),
        [RideTrackColors.steadyColor]);
  });

  test('断点两侧分别保留慢速红与快速绿，不互相滤波或插值', () {
    final points = [
      point(0, 5),
      point(1, 5),
      point(2, 5),
      point(3, 25, gap: true),
      point(4, 25),
      point(5, 25),
      point(6, 5, gap: true),
      point(7, 5),
      point(8, 15, gap: true),
      point(9, 15),
      point(10, 15),
      point(11, 15),
    ];
    final colors = RideTrackColors.pointColors(points);
    expect(colors[2], RideTrackColors.palette.first);
    expect(colors[3], RideTrackColors.palette.last);
    expect(colors[5], RideTrackColors.palette.last);
    expect(colors[6], RideTrackColors.palette.first);
    expect(RideTrackColors.buckets(points), hasLength(points.length - 1));
  });
}
