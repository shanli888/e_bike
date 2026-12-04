import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bike_computer/models/map_point.dart';
import 'package:bike_computer/models/ride_record.dart';
import 'package:bike_computer/services/tencent_map_signer.dart';
import 'package:bike_computer/services/tencent_static_map.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('并发加载只请求一次，重新创建缓存实例仍可离线读取', () async {
    final directory = await Directory.systemTemp.createTemp('ride_map_test');
    addTearDown(() => directory.delete(recursive: true));
    final uri = Uri.https('apis.map.qq.com', '/ws/staticmap/v2/', {
      'center': '22.3,114.2',
      'key': 'test',
    });
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC',
    );
    var downloads = 0;
    final cache = TencentStaticMapCache(
      cacheDirectory: () async => directory,
      download: (_) async {
        downloads++;
        return png;
      },
    );
    expect(await Future.wait([cache.load(uri), cache.load(uri)]), [png, png]);
    expect(downloads, 1);

    final offlineCache = TencentStaticMapCache(
      cacheDirectory: () async => directory,
      download: (_) async => throw StateError('Unexpected network request'),
    );
    expect(await offlineCache.load(uri), png);
  });

  test('无效响应不会写入缓存，下一次仍可尝试下载', () async {
    final directory = await Directory.systemTemp.createTemp('ride_map_test');
    addTearDown(() => directory.delete(recursive: true));
    final uri = Uri.https('apis.map.qq.com', '/ws/staticmap/v2/');
    var downloads = 0;
    final cache = TencentStaticMapCache(
      cacheDirectory: () async => directory,
      download: (_) async {
        downloads++;
        return Uint8List.fromList(utf8.encode('{"status": 1}'));
      },
    );

    await expectLater(cache.load(uri), throwsException);
    await expectLater(cache.load(uri), throwsException);
    expect(downloads, 2);
    expect(await directory.list().toList(), isEmpty);
  });

  group('轨迹按速度着色', () {
    RidePoint point(double offset, double speed) => RidePoint(
          lat: 30 + offset,
          lon: 120 + offset,
          alt: 0,
          t: DateTime(2026, 11, 25, 12, 0)
              .add(Duration(seconds: (offset * 1000).round())),
          speedKmh: speed,
        );

    List<String> pathValues(Uri uri) => uri.queryParametersAll.entries
        .where((entry) => entry.key.startsWith('path'))
        .map((entry) => entry.value.join('|'))
        .toList();

    test('慢段为红、快段为亮绿，段间共享端点不留空隙', () {
      final uri = TencentStaticMap.forRide([
        point(0, 1),
        point(0.001, 2),
        point(0.002, 1),
        point(0.003, 38),
        point(0.004, 39),
        point(0.005, 40),
      ], key: 'test');

      final paths = pathValues(uri);
      expect(paths, hasLength(3));
      expect(uri.queryParameters['path'], isNull,
          reason: '多段时应使用 path1/path2 以支持签名校验');
      expect(paths.first, startsWith('color:0xF5433A00|'));
      expect(paths.last, startsWith('color:0x00F57A00|'));
      for (var i = 1; i < paths.length; i++) {
        final previousEnd = paths[i - 1].split('|').last;
        final nextCoords = paths[i].split('|').skip(2).toList();
        expect(nextCoords, contains(previousEnd), reason: '相邻两段必须共享端点');
      }
    });

    List<String> pathColors(Uri uri) => pathValues(uri)
        .map((value) => value.split('|').first.replaceFirst('color:0x', ''))
        .toList();

    test('合并记录的断点拆成独立路径，不画跨段直线', () {
      final second = [
        point(0.5, 10).copyWith(gapBefore: true),
        point(0.501, 12),
        point(0.502, 13),
      ];
      final uri = TencentStaticMap.forRide([
        point(0, 10),
        point(0.001, 12),
        point(0.002, 13),
        ...second,
      ], key: 'test');

      final paths = pathValues(uri);
      expect(paths.length, greaterThanOrEqualTo(2));
      for (final path in paths) {
        final coords = path
            .split('|')
            .skip(2)
            .map((s) => s.split(',').map(double.parse).toList())
            .toList();
        for (var i = 1; i < coords.length; i++) {
          final jump = (coords[i][0] - coords[i - 1][0]).abs() +
              (coords[i][1] - coords[i - 1][1]).abs();
          expect(jump, lessThan(0.1), reason: '同一条折线内不应跨过断点');
        }
      }
    });

    test('相对速度：均速很低但内部有快慢差异时仍能出现红段和绿段', () {
      final uri = TencentStaticMap.forRide([
        point(0, 5),
        point(0.001, 6),
        point(0.002, 5.5),
        point(0.003, 11),
        point(0.004, 12),
        point(0.005, 12.5),
      ], key: 'test');

      final colors = pathColors(uri);
      expect(colors, contains('F5433A00'), reason: '相对慢段应为红色');
      expect(colors, contains('00F57A00'), reason: '相对快段应为亮绿');
    });

    test('相对速度：整体高速但内部有慢段时也能出现红色', () {
      final uri = TencentStaticMap.forRide([
        point(0, 25),
        point(0.001, 26),
        point(0.002, 25.5),
        point(0.003, 38),
        point(0.004, 40),
        point(0.005, 39),
      ], key: 'test');

      final colors = pathColors(uri);
      expect(colors, contains('F5433A00'), reason: '高速骑行中的慢段也应显示为红色');
      expect(colors, contains('00F57A00'), reason: '高速骑行中的快段仍为亮绿');
    });

    test('速度几乎恒定时回退为单段匀速色，不放大 GPS 抖动', () {
      final uri = TencentStaticMap.forRide([
        point(0, 20),
        point(0.001, 20),
        point(0.002, 20.2),
      ], key: 'test');

      expect(pathColors(uri), ['FFD23F00']);
      expect(uri.queryParameters['path'], startsWith('color:0xFFD23F00|'));
    });

    test('完全无法推算速度时回退为单段亮绿轨迹', () {
      final a = point(0, 0);
      final b = RidePoint(
        lat: 30.001,
        lon: 120.001,
        alt: 0,
        t: a.t, // 时间相同、又无速度字段：无法推算
        speedKmh: 0,
      );
      final uri = TencentStaticMap.forRide([a, b], key: 'test');

      expect(pathValues(uri), hasLength(1));
      expect(uri.queryParameters['path'], startsWith('color:0x00F57A00|'));
    });

    test('旧记录无速度字段时按距离/时间推算，速度无变化走匀速色', () {
      final uri = TencentStaticMap.forRide([
        point(0, 0),
        point(0.001, 0),
      ], key: 'test');

      expect(pathColors(uri), ['FFD23F00']);
    });

    test('长且速度抖动大的轨迹仍限制段数与 URL 长度', () {
      final points = [
        for (var i = 0; i < 200; i++) point(i * 0.0001, i.isEven ? 1 : 40),
      ];
      final uri = TencentStaticMap.forRide(points, key: 'test');

      expect(pathValues(uri).length, lessThanOrEqualTo(10));
      expect(uri.toString().length, lessThan(4000));
    });

    test('单点轨迹只设置 center/zoom', () {
      final uri = TencentStaticMap.forRide([point(0, 10)], key: 'test');
      expect(uri.queryParameters['center'], isNotEmpty);
      expect(uri.queryParameters['zoom'], '16');
      expect(pathValues(uri), isEmpty);
    });

    test('颜色必须是末位 alpha=00 的不透明 32 位格式', () {
      final uri = TencentStaticMap.forRide([
        point(0, 1),
        point(0.001, 40),
      ], key: 'test');
      for (final value in pathValues(uri)) {
        final color = value.split('|').first.replaceFirst('color:0x', '');
        expect(color, matches(RegExp(r'^[0-9A-F]{8}$')));
        expect(color.substring(6), '00', reason: '6 位颜色会被渲染成半透明暗色');
      }
    });

    test('多段路径的签名覆盖全部参数', () {
      final uri = TencentStaticMap.forRide([
        point(0, 1),
        point(0.001, 2),
        point(0.002, 35),
        point(0.003, 36),
      ], key: 'TESTKEY', secret: 'TESTSECRET');
      final params = Map<String, String>.of(uri.queryParameters)
        ..remove('sig');
      expect(
        uri.queryParameters['sig'],
        const TencentMapSigner(key: 'TESTKEY', secretKey: 'TESTSECRET')
            .sign('/ws/staticmap/v2/', params),
      );
    });
  });

  group('实时导航静态图 forLive', () {
    MapPoint pt(double lat, double lon) => MapPoint(lat, lon, DateTime(2026));

    test('锁定当前位置为 center 且指定 zoom，轨迹画单色橙线', () {
      final uri = TencentStaticMap.forLive(
        lat: 39.9,
        lon: 116.3,
        trail: [pt(39.9, 116.3), pt(39.901, 116.301)],
        key: 'test',
      );
      expect(uri.queryParameters['center'], isNotEmpty);
      expect(uri.queryParameters['zoom'], '16');
      expect(uri.queryParameters['size'], '640*420');
      expect(uri.queryParameters['path'],
          startsWith('color:0xFFB02000|weight:5|'));
      // 坐标已转 GCJ-02，不会和原始 WGS-84 完全相同。
      expect(uri.queryParameters['path'], isNot(contains('39.9,116.3')));
    });

    test('只有当前点、没有轨迹时不带 path', () {
      final uri = TencentStaticMap.forLive(
        lat: 39.9,
        lon: 116.3,
        trail: const [],
        key: 'test',
      );
      expect(uri.queryParameters['path'], isNull);
      expect(uri.queryParameters['center'], isNotEmpty);
    });

    test('长轨迹均匀采样，URL 可控', () {
      final trail = [
        for (var i = 0; i < 600; i++) pt(39.9 + i * 0.0001, 116.3 + i * 0.0001),
      ];
      final uri = TencentStaticMap.forLive(
        lat: 39.9,
        lon: 116.3,
        trail: trail,
        key: 'test',
      );
      final coords = uri.queryParameters['path']!.split('|').skip(2).toList();
      expect(coords, hasLength(60));
      expect(uri.toString().length, lessThan(4000));
    });

    test('签名覆盖 center/zoom/path 等全部参数', () {
      final uri = TencentStaticMap.forLive(
        lat: 39.9,
        lon: 116.3,
        trail: [pt(39.9, 116.3), pt(39.901, 116.301)],
        key: 'TESTKEY',
        secret: 'TESTSECRET',
      );
      final params = Map<String, String>.of(uri.queryParameters)
        ..remove('sig');
      expect(
        uri.queryParameters['sig'],
        const TencentMapSigner(key: 'TESTKEY', secretKey: 'TESTSECRET')
            .sign('/ws/staticmap/v2/', params),
      );
    });
  });
}
