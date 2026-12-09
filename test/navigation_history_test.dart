import 'package:bike_computer/services/navigation_history.dart';
import 'package:bike_computer/services/tencent_cycling_navigation.dart';
import 'package:flutter_tencent_map/flutter_tencent_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  const history = NavigationHistory.instance;

  CyclingDestination destination(String name, double lat) =>
      CyclingDestination(name, '$name 地址', LatLng(lat, 116.4));

  test('记住目的地后可读出，名称、地址与坐标都保留', () async {
    await history.rememberDestination(
      destination('公司', 39.9),
      usedAt: DateTime(2026, 12, 8, 9),
    );

    final entries = await history.loadDestinations();
    expect(entries, hasLength(1));
    expect(entries.single.name, '公司');
    expect(entries.single.address, '公司 地址');
    expect(entries.single.latitude, closeTo(39.9, 1e-6));
    expect(entries.single.longitude, closeTo(116.4, 1e-6));
    expect(entries.single.usedAt, DateTime(2026, 12, 8, 9));
    expect(
      entries.single.destination.position.latitude,
      closeTo(39.9, 1e-6),
    );
  });

  test('重复选择同一地点会移到最前，不会堆积', () async {
    await history.rememberDestination(
      destination('家', 39.8),
      usedAt: DateTime(2026, 12, 7),
    );
    await history.rememberDestination(
      destination('公司', 39.9),
      usedAt: DateTime(2026, 12, 8),
    );
    await history.rememberDestination(
      destination('家', 39.8),
      usedAt: DateTime(2026, 12, 9),
    );

    final entries = await history.loadDestinations();
    expect(entries.map((entry) => entry.name), ['家', '公司']);
    expect(entries.first.usedAt, DateTime(2026, 12, 9));
  });

  test('历史按上限截断', () async {
    for (var i = 0; i < NavigationHistory.maxEntries + 3; i++) {
      await history.rememberDestination(
        destination('地点$i', 39 + i / 100),
        usedAt: DateTime(2026, 12, 8).add(Duration(minutes: i)),
      );
    }

    final entries = await history.loadDestinations();
    expect(entries, hasLength(NavigationHistory.maxEntries));
    expect(entries.first.name, '地点${NavigationHistory.maxEntries + 2}');
  });

  test('损坏的记录被忽略', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      NavigationHistory.destinationKey: [
        'not json',
        '{}',
        '{"name":"坏坐标","latitude":999,"longitude":116}',
      ],
    });

    expect(await history.loadDestinations(), isEmpty);
  });

  test('删除单条与清空历史', () async {
    await history.rememberDestination(destination('家', 39.8));
    await history.rememberDestination(destination('公司', 39.9));
    var entries = await history.loadDestinations();
    await history.removeDestination(entries.first);
    entries = await history.loadDestinations();
    expect(entries.map((entry) => entry.name), ['家']);

    await history.clearDestinations();
    expect(await history.loadDestinations(), isEmpty);
  });

  test('搜索关键词去重、忽略空白并可清空', () async {
    await history.rememberKeyword('  公园  ');
    await history.rememberKeyword('健身房');
    await history.rememberKeyword('公园');
    await history.rememberKeyword('   ');

    expect(await history.loadKeywords(), ['公园', '健身房']);
    await history.clearKeywords();
    expect(await history.loadKeywords(), isEmpty);
  });
}
