import 'dart:async';
import 'dart:io';

import 'package:bike_computer/services/ride_notification.dart';
import 'package:bike_computer/services/ride_recorder.dart';
import 'package:bike_computer/services/ride_repository.dart';
import 'package:bike_computer/services/ride_time_service.dart';
import 'package:bike_computer/services/ride_tracking_channel.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假的前台服务通道：记录命令调用，可手动推送状态。
class _FakeTrackingChannel implements RideTrackingChannel {
  final StreamController<Map<String, dynamic>> _controller =
      StreamController<Map<String, dynamic>>.broadcast();
  final List<String> calls = <String>[];
  bool startResult = true;
  bool pending = false;
  bool restoreResult = true;
  Map<String, dynamic>? finishResult;

  @override
  Future<bool> start() async {
    calls.add('start');
    return startResult;
  }

  @override
  Future<bool> hasPendingRide() async {
    calls.add('hasPending');
    return pending;
  }

  @override
  Future<bool> restore() async {
    calls.add('restore');
    return restoreResult;
  }

  @override
  Future<void> pause() async => calls.add('pause');

  @override
  Future<void> resume() async => calls.add('resume');

  @override
  Future<Map<String, dynamic>?> finish() async {
    calls.add('finish');
    return finishResult;
  }

  @override
  Future<void> discard() async => calls.add('discard');

  @override
  Stream<Map<String, dynamic>> get events => _controller.stream;

  void emit(Map<String, dynamic> event) => _controller.add(event);
}

class _RecordingNotification implements RideNotification {
  final List<String> events = <String>[];

  @override
  Future<void> show(String title, String text) async {
    events.add('show|$title|$text');
  }

  @override
  Future<void> hide() async => events.add('hide');
}

RideRecorder _recorder({
  required RideRepository repo,
  required _FakeTrackingChannel channel,
  RideNotification? notification,
}) =>
    RideRecorder(
      repo,
      trackingChannel: channel,
      notification: notification ?? const NoopRideNotification(),
      locationReady: () async => null,
    );

void main() {
  group('RideRecorder 原生前台服务模式', () {
    test('start 走通道，状态与指标由服务事件驱动，不重复发 Dart 通知', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_native_start_');
      final channel = _FakeTrackingChannel();
      final notification = _RecordingNotification();
      final recorder =
          _recorder(repo: RideRepository(dir: tmp), channel: channel, notification: notification);

      expect(await recorder.start(), isTrue);
      expect(channel.calls, contains('start'));
      expect(recorder.isRecording, isTrue);

      channel.emit(<String, dynamic>{
        'state': 'recording',
        'elapsedMs': 65000,
        'distanceKm': 1.8,
        'maxSpeedKmh': 35.0,
        'ascentM': 120.0,
        'descentM': 30.0,
        'slopePercent': 3.5,
        'status': '正在记录（精度 5 m）',
      });
      await pumpEventQueue();

      expect(recorder.elapsed, const Duration(seconds: 65));
      expect(recorder.distanceKm, closeTo(1.8, 1e-6));
      expect(recorder.maxSpeedKmh, 35.0);
      expect(recorder.ascentM, 120.0);
      expect(recorder.slopePercent, closeTo(3.5, 1e-6));
      expect(recorder.status, '正在记录（精度 5 m）');
      // 通知由原生服务维护，Dart 不应再推一条
      expect(notification.events, isEmpty);

      channel.emit(<String, dynamic>{'state': 'paused', 'elapsedMs': 65000});
      await pumpEventQueue();
      expect(recorder.isPaused, isTrue);

      await recorder.discard();
      expect(channel.calls, contains('discard'));
    });

    test('服务启动失败时不进入记录态', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_native_fail_');
      final channel = _FakeTrackingChannel()..startResult = false;
      final recorder = _recorder(repo: RideRepository(dir: tmp), channel: channel);

      expect(await recorder.start(), isFalse);
      expect(recorder.isIdle, isTrue);
      expect(recorder.status, '启动后台记录服务失败');
    });

    test('finish 用服务返回的轨迹点落库', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_native_finish_');
      final repo = RideRepository(dir: tmp);
      final channel = _FakeTrackingChannel();
      final recorder = _recorder(repo: repo, channel: channel);

      expect(await recorder.start(), isTrue);
      final startMs = DateTime(2026, 11, 27, 8).millisecondsSinceEpoch;
      channel.finishResult = <String, dynamic>{
        'state': 'idle',
        'startTimeMs': startMs,
        'endTimeMs': startMs + 300000,
        'elapsedMs': 300000,
        'distanceKm': 2.5,
        'maxSpeedKmh': 30.0,
        'ascentM': 80.0,
        'descentM': 20.0,
        'points': <dynamic>[
          <String, dynamic>{
            'lat': 30.0,
            'lon': 120.0,
            'alt': 10.0,
            't': startMs,
            'speedKmh': 20.0,
            'accuracy': 5.0,
          },
          <String, dynamic>{
            'lat': 30.01,
            'lon': 120.01,
            'alt': 15.0,
            't': startMs + 300000,
            'speedKmh': 22.0,
            'accuracy': 5.0,
          },
        ],
      };

      final ride = await recorder.finish();
      expect(channel.calls, contains('finish'));
      expect(ride, isNotNull);
      expect(ride!.distanceKm, closeTo(2.5, 1e-6));
      expect(ride.maxSpeedKmh, 30.0);
      expect(ride.points.length, 2);
      expect(ride.points.last.lat, closeTo(30.01, 1e-6));

      final saved = await repo.listAll();
      expect(saved.any((r) => r.id == ride.id), isTrue);
    });

    test('finish 按轨迹点重算爬升，不采用服务虚高的汇总值', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_native_gain_');
      final repo = RideRepository(dir: tmp);
      final channel = _FakeTrackingChannel();
      final recorder = _recorder(repo: repo, channel: channel);
      expect(await recorder.start(), isTrue);

      final startMs = DateTime(2026, 12, 6, 15).millisecondsSinceEpoch;
      const noise = <double>[0, 2.5, -1.5, 3, -2, 1.5, -3, 2, 0.5, -2.5];
      final rawPoints = <dynamic>[
        for (var i = 0; i < 60; i++)
          <String, dynamic>{
            'lat': 30.0 + i * 0.00005,
            'lon': 120.0,
            'alt': 10.0 + noise[i % noise.length],
            't': startMs + i * 1000,
            'speedKmh': 20.0,
            'accuracy': 5.0,
          },
      ];
      channel.finishResult = <String, dynamic>{
        'state': 'idle',
        'startTimeMs': startMs,
        'endTimeMs': startMs + 60000,
        'elapsedMs': 60000,
        'distanceKm': 3.0,
        'maxSpeedKmh': 30.0,
        'ascentM': 200.0,
        'descentM': 150.0,
        'points': rawPoints,
      };

      final ride = await recorder.finish();
      expect(ride, isNotNull);
      expect(ride!.ascentM, lessThan(20));
      expect(ride.descentM, lessThan(20));
    });

    test('进程被划掉后从快照恢复：状态与指标由服务推送，不重新 start', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_native_restore_');
      final channel = _FakeTrackingChannel()..pending = true;
      final recorder = _recorder(repo: RideRepository(dir: tmp), channel: channel);

      expect(await recorder.restorePendingRide(), isTrue);
      expect(channel.calls, contains('hasPending'));
      expect(channel.calls, contains('restore'));
      expect(channel.calls, isNot(contains('start')));

      // 恢复瞬间服务会推一次带暂停态的快照
      channel.emit(<String, dynamic>{
        'state': 'paused',
        'elapsedMs': 180000,
        'distanceKm': 3.4,
        'maxSpeedKmh': 28.0,
        'ascentM': 90.0,
        'descentM': 45.0,
        'status': '已恢复上次骑行，等待定位…',
      });
      await pumpEventQueue();

      expect(recorder.isPaused, isTrue);
      expect(recorder.elapsed, const Duration(minutes: 3));
      expect(recorder.distanceKm, closeTo(3.4, 1e-6));
      expect(recorder.status, '已恢复上次骑行，等待定位…');

      // 恢复后仍可正常结束并落库
      channel.finishResult = <String, dynamic>{
        'state': 'idle',
        'startTimeMs': DateTime(2026, 11, 27, 7).millisecondsSinceEpoch,
        'endTimeMs': DateTime(2026, 11, 27, 8).millisecondsSinceEpoch,
        'elapsedMs': 180000,
        'distanceKm': 3.4,
        'maxSpeedKmh': 28.0,
        'ascentM': 90.0,
        'descentM': 45.0,
        'points': <dynamic>[],
      };
      final ride = await recorder.finish();
      expect(ride, isNotNull); // 3.4 km 达到 1 km 门槛，正常落库
      expect(ride!.distanceKm, closeTo(3.4, 1e-6));
    });

    test('没有快照时不恢复', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_native_nopending_');
      final channel = _FakeTrackingChannel()..pending = false;
      final recorder = _recorder(repo: RideRepository(dir: tmp), channel: channel);

      expect(await recorder.restorePendingRide(), isFalse);
      expect(channel.calls, isNot(contains('restore')));
      expect(recorder.isIdle, isTrue);
    });

    test('已在记录中时不重复恢复', () async {
      final tmp = await Directory.systemTemp.createTemp('ride_native_dup_');
      final channel = _FakeTrackingChannel()..pending = true;
      final recorder = _recorder(repo: RideRepository(dir: tmp), channel: channel);

      expect(await recorder.start(), isTrue);
      expect(await recorder.restorePendingRide(), isFalse);
      expect(channel.calls, isNot(contains('restore')));
    });
  });

  group('RideTimeService 使用后台服务时长', () {
    final base = DateTime(2026, 11, 27, 9);

    test('直接显示服务时长，不受本地 Timer 间隔影响', () {
      final s = RideTimeService(
        isConnected: () => false,
        speedKmh: () => 0,
        recordState: () => RideRecordState.recording,
        recorderElapsed: () => const Duration(minutes: 12),
      );
      s.tick(base);
      expect(s.display, '12:00');
      expect(s.running, isTrue);

      // 模拟 App 被挂起 30 分钟后回到前台：本地 dt 超长，但仍显示服务值
      s.tick(base.add(const Duration(minutes: 30)));
      expect(s.display, '12:00');
      s.dispose();
    });

    test('暂停时停走并保留服务时长，结束归零', () {
      var state = RideRecordState.recording;
      final s = RideTimeService(
        isConnected: () => false,
        speedKmh: () => 0,
        recordState: () => state,
        recorderElapsed: () => const Duration(minutes: 5),
      );
      s.tick(base);
      expect(s.display, '05:00');

      state = RideRecordState.paused;
      s.tick(base.add(const Duration(seconds: 1)));
      expect(s.display, '05:00');
      expect(s.running, isFalse);

      state = RideRecordState.idle;
      s.tick(base.add(const Duration(seconds: 2)));
      expect(s.display, '00:00');
      s.dispose();
    });

    test('恢复后直接处于暂停态也显示服务时长', () {
      final s = RideTimeService(
        isConnected: () => false,
        speedKmh: () => 0,
        recordState: () => RideRecordState.paused,
        recorderElapsed: () => const Duration(minutes: 3, seconds: 10),
      );
      s.tick(base);
      expect(s.display, '03:10');
      expect(s.running, isFalse);
      s.dispose();
    });
  });

  test('NoopRideTrackingChannel 可安全使用', () async {
    const channel = NoopRideTrackingChannel();
    expect(await channel.start(), isFalse);
    expect(await channel.hasPendingRide(), isFalse);
    expect(await channel.restore(), isFalse);
    await channel.pause();
    await channel.resume();
    expect(await channel.finish(), isNull);
    await channel.discard();
    expect(await channel.events.isEmpty, isTrue);
  });
}
