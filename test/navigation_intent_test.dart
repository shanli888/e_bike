import 'package:bike_computer/services/navigation_intent.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('解析外部传入的 geo 坐标与地点名', () {
    final target = GeoTarget.fromMap({
      'latitude': 39.9,
      'longitude': 116.4,
      'label': '国家体育场',
    });

    expect(target, isNotNull);
    expect(target!.latitude, 39.9);
    expect(target.longitude, 116.4);
    expect(target.label, '国家体育场');
  });

  test('没有名称时保留空字符串，等待导航页用默认名', () {
    final target = GeoTarget.fromMap({
      'latitude': 31.23,
      'longitude': 121.47,
    });

    expect(target?.label, isEmpty);
  });

  test('缺失、非法或 0,0 的坐标不被接受', () {
    expect(GeoTarget.fromMap(null), isNull);
    expect(GeoTarget.fromMap({'latitude': 39.9}), isNull);
    expect(
      GeoTarget.fromMap({'latitude': 'x', 'longitude': 116.4}),
      isNull,
    );
    expect(
      GeoTarget.fromMap({'latitude': 100, 'longitude': 116.4}),
      isNull,
    );
    expect(
      GeoTarget.fromMap({'latitude': 39.9, 'longitude': 200}),
      isNull,
    );
    expect(GeoTarget.fromMap({'latitude': 0, 'longitude': 0}), isNull);
  });
}
