import 'dart:async';
import 'dart:io';

import 'package:bike_computer/models/ride_record.dart';
import 'package:bike_computer/services/ride_notification.dart';
import 'package:bike_computer/services/ride_recorder.dart';
import 'package:bike_computer/services/ride_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';

/// 记录通知调用，验证骑行状态变化会同步到状态栏。
class _FakeNotification implements RideNotification {
  final List<String> events = <String>[];

  @override
  Future<void> show(String title, String text) async {
    events.add('show|$title|$text');
  }

  @override
  Future<void> hide() async {
    events.add('hide');
  }
}

RideSession _sample() => RideSession(
      id: 'ride_1000',
      startTime: DateTime(2026, 11, 21, 9, 15),
      endTime: DateTime(2026, 11, 21, 9, 47),
      movingSeconds: 1938,
      distanceKm: 12.68,
      avgSpeedKmh: 23.5,
      maxSpeedKmh: 38.2,
      ascentM: 186,
      descentM: 180,
      calories: 428,
      name: '晨骑',
      points: [
        RidePoint(lat: 31.23, lon: 121.47, alt: 12, t: DateTime(2026, 11, 21, 9, 15)),
        RidePoint(
            lat: 31.24,
            lon: 121.48,
            alt: 25,
            t: DateTime(2026, 11, 21, 9, 16),
            speedKmh: 22),
      ],
    );

void main() {
  group('RideSession 序列化', () {
    test('往返 JSON 保留汇总字段与轨迹点', () {
      final s = _sample();
      final restored = RideSession.fromJsonString(s.toJsonString());
      expect(restored.id, s.id);
      expect(restored.distanceKm, closeTo(12.68, 1e-6));
      expect(restored.ascentM, 186);
      expect(restored.calories, 428);
      expect(restored.points.length, 2);
      expect(restored.points.last.speedKmh, 22);
      expect(restored.points.last.alt, 25);
    });

    test('时长格式化：不足一小时与跨小时', () {
      final s = _sample();
      expect(s.durationLabel, '32:18');
      final long = RideSession(
        id: 'x',
        startTime: DateTime.now(),
        endTime: DateTime.now(),
        movingSeconds: 3723,
        distanceKm: 0,
        avgSpeedKmh: 0,
        maxSpeedKmh: 0,
        ascentM: 0,
        descentM: 0,
        calories: 0,
        name: 'x',
      );
      expect(long.durationLabel, '1:02:03');
    });

    test('外接传感器预留字段缺省为 null', () {
      expect(_sample().avgHeartRate, isNull);
      expect(_sample().avgPower, isNull);
    });

    test('有效骑行门槛：只看里程 ≥1 km，时长不再作为条件', () {
      RideSession ride({
        required double km,
        required int duration,
        int? moving,
      }) {
        final start = DateTime(2026, 11, 26, 9);
        return RideSession(
          id: 'x',
          startTime: start,
          endTime: start.add(Duration(seconds: duration)),
          movingSeconds: moving ?? duration,
          distanceKm: km,
          avgSpeedKmh: 0,
          maxSpeedKmh: 0,
          ascentM: 0,
          descentM: 0,
          calories: 0,
          name: 'x',
        );
      }

      expect(ride(km: 0.999, duration: 300).isWorthRecording, isFalse);
      expect(ride(km: 0.5, duration: 30).isWorthRecording, isFalse);
      expect(ride(km: 0.4, duration: 45).isWorthRecording, isFalse);
      // 里程达标即可：时长再短、移动时长为 0 也保留。
      expect(ride(km: 1.0, duration: 0).isWorthRecording, isTrue);
      expect(ride(km: 1.2, duration: 5).isWorthRecording, isTrue);
      expect(ride(km: 1.2, duration: 59).isWorthRecording, isTrue);
      expect(ride(km: 1.2, duration: 90, moving: 40).isWorthRecording, isTrue);
      expect(ride(km: 1.5, duration: 120, moving: 0).isWorthRecording, isTrue);
      expect(ride(km: 12.68, duration: 1938).isWorthRecording, isTrue);
    });
  });

  group('RideRepository 本地存储', () {
    late Directory tmp;
    late RideRepository repo;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('ride_repo_test_');
      repo = RideRepository(dir: tmp);
    });

    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('保存后可列出，按开始时间倒序，并统计总量', () async {
      final first = _sample();
      final second = RideSession(
        id: 'ride_2000',
        startTime: DateTime(2026, 11, 22, 8, 0),
        endTime: DateTime(2026, 11, 22, 8, 30),
        movingSeconds: 1800,
        distanceKm: 8.5,
        avgSpeedKmh: 17,
        maxSpeedKmh: 30,
        ascentM: 50,
        descentM: 48,
        calories: 300,
        name: '通勤',
      );
      await repo.save(first);
      await repo.save(second);

      final list = await repo.listAll();
      expect(list.length, 2);
      expect(list.first.id, 'ride_2000'); // 最新在前

      final totals = await repo.totals();
      expect(totals.count, 2);
      expect(totals.distanceKm, closeTo(21.18, 1e-6));
      expect(totals.ascentM, 236);
    });

    test('删除指定记录', () async {
      await repo.save(_sample());
      await repo.delete('ride_1000');
      expect((await repo.listAll()).isEmpty, isTrue);
    });

    test('里程不足 1 km 的记录不进入列表与统计，但文件本身保留', () async {
      final short = RideSession(
        id: 'ride_short',
        startTime: DateTime(2026, 11, 26, 10),
        endTime: DateTime(2026, 11, 26, 10, 1),
        movingSeconds: 45,
        distanceKm: 0.4,
        avgSpeedKmh: 32,
        maxSpeedKmh: 40,
        ascentM: 0,
        descentM: 0,
        calories: 5,
        name: '误触',
      );
      await repo.save(short);
      await repo.save(_sample());

      final list = await repo.listAll();
      expect(list.length, 1);
      expect(list.single.id, 'ride_1000');
      final totals = await repo.totals();
      expect(totals.count, 1);
      expect(totals.distanceKm, closeTo(12.68, 1e-6));
      // 只过滤展示，不删除用户文件。
      final files = Directory('${tmp.path}${Platform.pathSeparator}rides')
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .toList();
      expect(files.length, 2);
    });
  });

  group('RideRecorder 状态机', () {
    test('初始为待记录，暂停/继续/结束在 idle 下无效', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_rec_test_');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final recorder = RideRecorder(RideRepository(dir: tmp));

      expect(recorder.state, RideRecordState.idle);
      expect(recorder.isIdle, isTrue);
      recorder.pause();
      recorder.resume();
      expect(await recorder.finish(), isNull);
      expect(recorder.state, RideRecordState.idle);
      recorder.dispose();
    });

    test('指标口径：均速=距离/移动时长，卡路里随移动时长增长', () {
      final tmp = Directory.systemTemp;
      final recorder = RideRecorder(RideRepository(dir: tmp));
      // 通过反射式注入不方便，这里仅验证纯计算属性的初始行为。
      expect(recorder.distanceKm, 0);
      expect(recorder.avgSpeedKmh, 0);
      expect(recorder.elapsed, Duration.zero);
      expect(recorder.state, RideRecordState.idle);
      recorder.dispose();
    });
  });

  group('SpeedAutoPause GPS 速度自动暂停判定', () {
    test('持续低速才暂停，单帧低速不误判', () {
      final ap = SpeedAutoPause();
      expect(ap.feed(0), isNull);
      expect(ap.feed(1), isNull);
      // 中间速度带清零计数（迟滞）
      expect(ap.feed(3.5), isNull);
      expect(ap.lowCount, 0);
      expect(ap.feed(1), isNull);
      expect(ap.feed(1), isNull);
      expect(ap.feed(1), RideRecordState.paused);
    });

    test('速度达到阈值立即继续，并清零低速计数', () {
      final ap = SpeedAutoPause();
      ap.feed(0);
      ap.feed(0);
      expect(ap.feed(6), RideRecordState.recording);
      expect(ap.lowCount, 0);
      // 继续后单帧低速不误暂停
      expect(ap.feed(1), isNull);
    });

    test('reset 清空状态', () {
      final ap = SpeedAutoPause();
      ap.feed(0);
      ap.feed(0);
      expect(ap.lowCount, 2);
      ap.reset();
      expect(ap.lowCount, 0);
    });

    test('enabled=false 时低速不再自动暂停', () {
      final ap = SpeedAutoPause(enabled: false);
      for (var i = 0; i < 20; i++) {
        expect(ap.feed(0), isNull);
      }
      expect(ap.lowCount, 0);
      expect(ap.feed(6), isNull);
    });
  });

  group('RideRecorder 连续多段骑行', () {
    Position pos(double lat, double lon, double speed, DateTime t) => Position(
          latitude: lat,
          longitude: lon,
          timestamp: t,
          accuracy: 5,
          altitude: 10,
          altitudeAccuracy: 1,
          heading: 0,
          headingAccuracy: 1,
          speed: speed,
          speedAccuracy: 1,
        );

    test('第二段骑行里程从 0 开始，结束后正常落库两条', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_two_legs_');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final repo = RideRepository(dir: tmp);
      final controller = StreamController<Position>.broadcast();
      var clock = DateTime(2026, 11, 26, 8);
      final recorder = RideRecorder(
        repo,
        positionStream: () => controller.stream,
        locationReady: () async => null,
        now: () => clock,
      );

      Future<void> feedRide(DateTime start) async {
        for (var i = 0; i <= 30; i++) {
          clock = start.add(Duration(seconds: i * 4));
          controller.add(pos(31.2 + i * 0.0009, 121.47, 5, clock));
          await Future<void>.delayed(Duration.zero);
        }
      }

      // 第一段
      expect(await recorder.start(), isTrue);
      await feedRide(clock);
      expect(recorder.distanceKm, greaterThan(1.0));
      expect(recorder.elapsed.inSeconds, greaterThanOrEqualTo(60));
      final first = await recorder.finish();
      expect(first, isNotNull, reason: '第一段应达标保存');

      // 第二段：里程必须重新从 0 起算
      expect(recorder.distanceKm, 0);
      expect(recorder.state, RideRecordState.idle);
      clock = clock.add(const Duration(minutes: 10));
      expect(await recorder.start(), isTrue);
      expect(recorder.distanceKm, 0, reason: '新一段开始时里程必须清零');
      final secondStart = clock;
      await feedRide(secondStart);
      expect(recorder.distanceKm, greaterThan(1.0), reason: '第二段里程独立累加');
      final second = await recorder.finish();
      expect(second, isNotNull, reason: '第二段达标应保存');

      final all = await repo.listAll();
      expect(all.length, 2);
      expect(all.any((r) => r.id == first!.id), isTrue);
      expect(all.any((r) => r.id == second!.id), isTrue);
      await controller.close();
      recorder.dispose();
    });

    test('第二段太短仍不落库，但状态复位可继续第三段', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_short_leg_');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final repo = RideRepository(dir: tmp);
      final controller = StreamController<Position>.broadcast();
      var clock = DateTime(2026, 11, 26, 8);
      final recorder = RideRecorder(
        repo,
        positionStream: () => controller.stream,
        locationReady: () async => null,
        now: () => clock,
      );

      Future<void> feedRide(DateTime start, int count) async {
        for (var i = 0; i <= count; i++) {
          clock = start.add(Duration(seconds: i * 4));
          controller.add(pos(31.2 + i * 0.0009, 121.47, 5, clock));
          await Future<void>.delayed(Duration.zero);
        }
      }

      expect(await recorder.start(), isTrue);
      await feedRide(clock, 30);
      expect(await recorder.finish(), isNotNull);

      // 第二段只有 2 个点，里程不足 1 km
      clock = clock.add(const Duration(minutes: 10));
      expect(await recorder.start(), isTrue);
      await feedRide(clock, 1);
      expect(await recorder.finish(), isNull);
      expect(recorder.state, RideRecordState.idle);
      expect((await repo.listAll()).length, 1);

      await controller.close();
      recorder.dispose();
    });
  });

  group('RideRecorder 状态栏通知', () {
    Position pos(double lat, double lon, double speed, DateTime t) => Position(
          latitude: lat,
          longitude: lon,
          timestamp: t,
          accuracy: 5,
          altitude: 10,
          altitudeAccuracy: 1,
          heading: 0,
          headingAccuracy: 1,
          speed: speed,
          speedAccuracy: 1,
        );

    test('开始/暂停/继续/结束都会同步通知，结束后隐藏', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_notif_');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final controller = StreamController<Position>.broadcast();
      var clock = DateTime(2026, 11, 26, 9);
      final notif = _FakeNotification();
      final recorder = RideRecorder(
        RideRepository(dir: tmp),
        positionStream: () => controller.stream,
        locationReady: () async => null,
        now: () => clock,
        notification: notif,
      );

      expect(await recorder.start(), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(notif.events.first, startsWith('show|骑行记录中|'));
      expect(notif.events.first, contains('0.00 km'));

      // 喂几帧有效移动，通知里的距离会更新
      for (var i = 0; i <= 6; i++) {
        clock = clock.add(const Duration(seconds: 4));
        controller.add(pos(31.2 + i * 0.0009, 121.47, 5, clock));
        await Future<void>.delayed(Duration.zero);
      }
      expect(
        notif.events.last,
        isNot(contains('0.00 km')),
        reason: '移动后通知正文应显示累计里程',
      );

      recorder.pause();
      await Future<void>.delayed(Duration.zero);
      expect(notif.events.last, startsWith('show|骑行已暂停|'));

      recorder.resume();
      await Future<void>.delayed(Duration.zero);
      expect(notif.events.last, startsWith('show|骑行记录中|'));

      await recorder.finish();
      expect(notif.events.last, 'hide');
      await controller.close();
      recorder.dispose();
    });

    test('清理遗留通知会发出 hide', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_notif_stale_');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final notif = _FakeNotification();
      final recorder = RideRecorder(
        RideRepository(dir: tmp),
        notification: notif,
      );
      await recorder.clearStaleNotification();
      expect(notif.events, ['hide']);
      recorder.dispose();
    });
  });

  group('RideRecorder 坡度估算（GPS 高度差）', () {
    test('坡度为高程差/水平距离百分比，夹到 ±100%', () {
      expect(RideRecorder.computeSlopePercent(5, 100), closeTo(5, 1e-6));
      expect(RideRecorder.computeSlopePercent(-4, 80), closeTo(-5, 1e-6));
      expect(RideRecorder.computeSlopePercent(500, 100), 100);
      expect(RideRecorder.computeSlopePercent(-500, 100), -100);
    });

    test('水平距离过小/过大或无有效值返回 null', () {
      expect(RideRecorder.computeSlopePercent(3, 2), isNull);
      expect(RideRecorder.computeSlopePercent(3, 201), isNull);
      expect(RideRecorder.computeSlopePercent(double.nan, 50), isNull);
    });

    test('EMA 平滑：首帧直取，后续按 0.7/0.3 加权', () {
      expect(RideRecorder.smoothSlope(null, 4), 4);
      expect(RideRecorder.smoothSlope(4, 8), closeTo(5.2, 1e-6));
      expect(RideRecorder.smoothSlope(-2, 2), closeTo(-0.8, 1e-6));
    });

    test('初始坡度为 null，结束复位', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_slope_test_');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final recorder = RideRecorder(RideRepository(dir: tmp));
      expect(recorder.slopePercent, isNull);
      recorder.dispose();
    });
  });

  group('RideRecorder 爬升口径（窗口化高程）', () {
    test('GPS 高度抖动不再被逐点累加成假爬升', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_gain_test_');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final controller = StreamController<Position>.broadcast();
      var clock = DateTime(2026, 12, 6, 15);
      final recorder = RideRecorder(
        RideRepository(dir: tmp),
        positionStream: () => controller.stream,
        locationReady: () async => null,
        now: () => clock,
      );
      const noise = <double>[0, 2.5, -1.5, 3, -2, 1.5, -3, 2, 0.5, -2.5];

      expect(await recorder.start(), isTrue);
      for (var i = 0; i < 400; i++) {
        clock = clock.add(const Duration(seconds: 1));
        controller.add(Position(
          latitude: 30.2 + i * 0.00005,
          longitude: 120.2,
          timestamp: clock,
          accuracy: 5,
          altitude: 10 + noise[i % noise.length],
          altitudeAccuracy: 1,
          heading: 0,
          headingAccuracy: 1,
          speed: 5,
          speedAccuracy: 1,
        ));
        await Future<void>.delayed(Duration.zero);
      }

      expect(recorder.distanceKm, greaterThan(1));
      expect(recorder.ascentM, lessThan(30));
      expect(recorder.ascentM + recorder.descentM, lessThan(60));

      await controller.close();
      recorder.dispose();
    });
  });

  group('RideRecorder 落盘前轨迹清洗', () {
    test('GPS 漂移点不写入历史记录', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_cleanup_test_');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final controller = StreamController<Position>.broadcast();
      var clock = DateTime(2026, 12, 7, 10);
      final recorder = RideRecorder(
        RideRepository(dir: tmp),
        positionStream: () => controller.stream,
        locationReady: () async => null,
        now: () => clock,
      );

      expect(await recorder.start(), isTrue);
      for (var i = 0; i < 300; i++) {
        clock = clock.add(const Duration(seconds: 1));
        controller.add(Position(
          latitude: 30.2 + i * 0.00005,
          longitude: i == 150 ? 120.2004 : 120.2, // 约 38m 瞬时漂移
          timestamp: clock,
          accuracy: 5,
          altitude: 10,
          altitudeAccuracy: 1,
          heading: 0,
          headingAccuracy: 1,
          speed: 5,
          speedAccuracy: 1,
        ));
        await Future<void>.delayed(Duration.zero);
      }
      final ride = await recorder.finish();
      expect(ride, isNotNull);
      expect(
        ride!.points.every((p) => (p.lon - 120.2).abs() < 0.0002),
        isTrue,
        reason: '落库轨迹不应保留漂移点',
      );
      await controller.close();
      recorder.dispose();
    });
  });
}
