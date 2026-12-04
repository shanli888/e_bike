import 'package:bike_computer/models/ride_record.dart';
import 'package:bike_computer/services/coordinate_transform.dart';
import 'package:bike_computer/services/gpx_service.dart';
import 'package:bike_computer/services/ride_merge_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

/// 12 个点、每段约 100m 的 1.1km 骑行，满足 ≥1 km 门槛。
List<RidePoint> _longPoints() => List.generate(12, (i) {
      final t = DateTime.utc(2026, 11, 21, 9, 15).add(Duration(seconds: i * 6));
      return RidePoint(
        lat: 31.23 + i * 0.0009,
        lon: 121.47,
        alt: i == 6 ? 20 : (i == 11 ? 15 : 10),
        t: t,
        speedKmh: 6,
      );
    });

RideSession _ride() {
  final points = _longPoints();
  return RideSession(
    id: 'r1',
    startTime: points.first.t,
    endTime: points.last.t,
    movingSeconds: 220,
    distanceKm: 1.1,
    avgSpeedKmh: 18,
    maxSpeedKmh: 20,
    ascentM: 10,
    descentM: 5,
    calories: 28,
    name: '晨骑 & <测试>',
    points: points,
  );
}

void main() {
  group('GCJ-02 反向转换', () {
    test('WGS-84 → GCJ-02 → WGS-84 往返误差小于 1 米', () {
      const lat = 31.23;
      const lon = 121.47;
      final gcj = wgs84ToGcj02(lat, lon);
      final back = gcj02ToWgs84(gcj.lat, gcj.lon);
      // 1e-5 度纬度约 1.1 米。
      expect(back.lat, closeTo(lat, 1e-5));
      expect(back.lon, closeTo(lon, 1e-5));
    });

    test('境外坐标不做偏移', () {
      final back = gcj02ToWgs84(35.6895, 139.6917);
      expect(back.lat, 35.6895);
      expect(back.lon, 139.6917);
    });
  });

  group('GpxService 导出', () {
    test('生成 GPX 1.1，含元数据、轨迹点、时间与高程，XML 可解析', () {
      final xml = GpxService().export(_ride());
      final doc = XmlDocument.parse(xml);
      expect(doc.rootElement.name.local, 'gpx');
      expect(doc.rootElement.getAttribute('version'), '1.1');
      expect(doc.findAllElements('name').first.innerText, '晨骑 & <测试>');
      final points = doc.findAllElements('trkpt').toList();
      expect(points.length, 12);
      expect(points.first.getAttribute('lat'), '31.230000');
      expect(points.first.getAttribute('lon'), '121.470000');
      expect(points.first.findElements('ele').single.innerText, '10.000000');
      expect(points.first.findElements('time').single.innerText,
          '2026-11-21T09:15:00.000Z');
    });
  });

  group('GpxService 导入', () {
    test('合并记录导出为多个 trkseg，回导仍保留段间断点', () {
      final service = GpxService();
      final second = RideSession(
        id: 'r2',
        startTime: DateTime.utc(2026, 11, 22, 9),
        endTime: DateTime.utc(2026, 11, 22, 9, 5),
        movingSeconds: 220,
        distanceKm: 1.2,
        avgSpeedKmh: 19,
        maxSpeedKmh: 25,
        ascentM: 8,
        descentM: 6,
        calories: 30,
        name: '第二段',
        points: _longPoints()
            .map((p) => p.copyWith(
                  t: p.t.add(const Duration(hours: 20)),
                  lat: p.lat + 0.1,
                ))
            .toList(),
      );
      final merged = const RideMergeService().merge([_ride(), second], id: 'm');
      final gpx = service.export(merged);
      final doc = XmlDocument.parse(gpx);
      expect(doc.findAllElements('trkseg'), hasLength(2));
      expect(doc.findAllElements('gap'), hasLength(1));

      final restored = service.parse(gpx).rides.single;
      expect(restored.id, 'm');
      expect(restored.points, hasLength(24));
      expect(restored.points.where((p) => p.gapBefore), hasLength(1));
      expect(restored.points[12].gapBefore, isTrue);
    });

    test('往返：导出的 GPX 能还原轨迹点、名称与汇总指标', () {
      final service = GpxService();
      final gpx = service.export(_ride());
      final result = service.parse(gpx, fallbackName: 'rides.gpx');
      expect(result.rides.length, 1);
      expect(result.skipped, 0);
      final ride = result.rides.single;
      expect(ride.name, '晨骑 & <测试>');
      expect(ride.points.length, 12);
      expect(ride.points.first.lat, closeTo(31.23, 1e-6));
      // 本 App 导出的文件带原始汇总，回导时原样还原，不因采样间隔重算。
      expect(ride.distanceKm, closeTo(1.1, 1e-5));
      expect(ride.movingSeconds, 220);
      expect(ride.maxSpeedKmh, closeTo(20, 1e-5));
      expect(ride.ascentM, closeTo(10, 1e-6));
      expect(ride.descentM, closeTo(5, 1e-6));
      expect(ride.calories, 28);
      expect(ride.avgSpeedKmh, greaterThan(0));
      expect(ride.isWorthRecording, isTrue);
      expect(result.timeSynthesized, isFalse);
    });

    test('本 App 导出的文件回导时保留原 id 与汇总，不产生重复记录', () {
      final service = GpxService();
      final original = _ride();
      final result = service.parse(service.export(original));
      expect(result.rides.length, 1);
      final restored = result.rides.single;
      expect(restored.id, original.id);
      expect(restored.movingSeconds, original.movingSeconds);
      expect(restored.distanceKm, closeTo(original.distanceKm, 1e-5));
      expect(restored.maxSpeedKmh, closeTo(original.maxSpeedKmh, 1e-5));
      expect(restored.ascentM, closeTo(original.ascentM, 1e-5));
      expect(restored.descentM, closeTo(original.descentM, 1e-5));
      expect(restored.calories, original.calories);
    });

    test('外部 GPX 按 60s 采样窗口重算移动时长', () {
      // 12 个点、每段 12s（超过记录器 10s 窗口但仍在 60s 内），共 132s。
      final points = List.generate(12, (i) {
        final total = i * 12;
        final mm = (total ~/ 60).toString().padLeft(2, '0');
        final ss = (total % 60).toString().padLeft(2, '0');
        return '<trkpt lat="${(31.23 + i * 0.0009).toStringAsFixed(6)}" '
            'lon="121.47"><ele>0</ele>'
            '<time>2026-11-25T09:$mm:$ss</time></trkpt>';
      }).join();
      final gpx = '<gpx version="1.1" creator="other"><trk><trkseg>$points'
          '</trkseg></trk></gpx>';
      final result = GpxService().parse(gpx);
      expect(result.rides.single.movingSeconds, 132);
    });

    test('行者路书 GPX（1.0、无 time、根 name）按距离合成时间并保留点序', () {
      // 12 个点、每段约 100m 的 GPX 1.0 路书：没有 <time>，<Speed> 为空。
      final pts = List.generate(12, (i) {
        return '<trkpt lat="${(31.23 + i * 0.0009).toStringAsFixed(6)}" '
            'lon="121.47"><ele>10</ele><Speed></Speed></trkpt>';
      }).join('\n');
      final gpx = '''<?xml version="1.0" encoding="UTF-8"?>
<gpx xmlns="http://www.topografix.com/GPX/1/0" version="1.0" creator="行者">
  <name>桃林山环线</name>
  <trk><trkseg>$pts</trkseg></trk>
</gpx>''';
      final result = GpxService().parse(gpx, fallbackName: '3496324.gpx');
      expect(result.rides, hasLength(1));
      expect(result.skipped, 0);
      expect(result.timeSynthesized, isTrue);
      final ride = result.rides.single;
      expect(ride.name, '桃林山环线');
      expect(ride.points, hasLength(12));
      expect(ride.points.first.lat, closeTo(31.23, 1e-6));
      expect(ride.points.last.lat, closeTo(31.23 + 11 * 0.0009, 1e-6));
      expect(ride.durationSeconds, greaterThan(60));
      expect(ride.movingSeconds, greaterThan(0));
      expect(ride.distanceKm, greaterThan(1));
      expect(ride.avgSpeedKmh, closeTo(GpxService.synthesizedSpeedKmh, 1));
      expect(ride.isWorthRecording, isTrue);
      for (var i = 1; i < ride.points.length; i++) {
        expect(ride.points[i].t.isAfter(ride.points[i - 1].t), isTrue,
            reason: '合成时间后点序必须严格递增，地图与图表才能正常绘制');
      }
    });

    test('同一文件重复导入 id 一致，不会生成重复记录', () {
      final service = GpxService();
      final gpx = service.export(_ride());
      final a = service.parse(gpx).rides.single;
      final b = service.parse(gpx).rides.single;
      expect(a.id, b.id);
    });

    test('按 GCJ-02 解析时坐标反向偏移回 WGS-84', () {
      final service = GpxService();
      final gcj = wgs84ToGcj02(31.23, 121.47);
      final gpx = service.export(_ride()).replaceFirst(
          'lat="31.230000" lon="121.470000"',
          'lat="${gcj.lat.toStringAsFixed(6)}" '
          'lon="${gcj.lon.toStringAsFixed(6)}"');
      final result = service.parse(gpx, mode: GpxCoordinateMode.gcj02);
      expect(result.rides.single.points.first.lat, closeTo(31.23, 1e-4));
    });

    test('里程不足 1 km 的轨迹被跳过，不进入结果', () {
      final service = GpxService();
      final short = RideSession(
        id: 'short',
        startTime: DateTime.utc(2026, 11, 21, 9),
        endTime: DateTime.utc(2026, 11, 21, 9, 1),
        movingSeconds: 10,
        distanceKm: 0.05,
        avgSpeedKmh: 10,
        maxSpeedKmh: 10,
        ascentM: 0,
        descentM: 0,
        calories: 0,
        name: '短',
        points: [
          RidePoint(
              lat: 31.23, lon: 121.47, alt: 0, t: DateTime.utc(2026, 11, 21, 9)),
          RidePoint(
              lat: 31.2305,
              lon: 121.47,
              alt: 0,
              t: DateTime.utc(2026, 11, 21, 9, 0, 10)),
        ],
      );
      final result = service.parse(service.export(short));
      expect(result.isEmpty, isTrue);
      expect(result.skipped, 1);
    });

    test('兼容无命名空间的 trkpt 与 rtept', () {
      final points = List.generate(
        12,
        (i) =>
            '<rtept lat="${(31.23 + i * 0.0009).toStringAsFixed(6)}" '
            'lon="121.47"><ele>5</ele>'
            '<time>2026-11-21T09:00:'
            '${(i * 6).toString().padLeft(2, '0')}Z</time></rtept>',
      ).join('\n');
      final gpx = '''
<?xml version="1.0"?>
<gpx version="1.1" creator="test">
  <rte>$points</rte>
</gpx>''';
      final result = GpxService().parse(gpx, fallbackName: 'route.gpx');
      expect(result.rides.length, 1);
      expect(result.rides.single.name, 'route');
      expect(result.rides.single.points.length, 12);
    });

    test('非法文件抛出 FormatException', () {
      expect(() => GpxService().parse('not xml'), throwsFormatException);
      expect(() => GpxService().parse('<html></html>'), throwsFormatException);
      expect(
          () => GpxService().parse('<gpx version="1.1"></gpx>'),
          throwsFormatException);
    });

    test('跳点不虚增里程：>200m 的相邻点不计入距离', () {
      // 12 个正常 100m 点 + 一个 10km 跳点：里程应接近 1.1km 而非 11km。
      final points = List.generate(
        12,
        (i) =>
            '<trkpt lat="${(31.23 + i * 0.0009).toStringAsFixed(6)}" '
            'lon="121.47"><ele>0</ele>'
            '<time>2026-11-21T09:00:${(i * 6).toString().padLeft(2, '0')}Z</time></trkpt>',
      ).join('\n');
      final gpx = '''
<gpx version="1.1" creator="test"><trk><trkseg>
$points
<trkpt lat="41.23" lon="121.47"><ele>0</ele><time>2026-11-21T09:13:00Z</time></trkpt>
</trkseg></trk></gpx>''';
      final result = GpxService().parse(gpx);
      expect(result.rides.length, 1);
      expect(result.rides.single.distanceKm, lessThan(1.4));
    });
  });
}
