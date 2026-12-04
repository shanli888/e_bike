import 'package:flutter/services.dart';

/// 骑行前台服务通道：Dart 下发命令，原生服务回推状态。
///
/// 原生侧负责计时、定位与轨迹累加；Dart 侧只消费状态快照并在结束时
/// 取回轨迹点落库。接口抽象出来是为了在单测里替换成假实现。
abstract class RideTrackingChannel {
  const RideTrackingChannel();

  /// 启动服务并开始一次骑行；false 表示权限/系统拒绝。
  Future<bool> start();

  /// 是否有被系统回收后遗留的未完成骑行。
  Future<bool> hasPendingRide();

  /// 从快照恢复未完成的骑行；false 表示权限/系统拒绝。
  Future<bool> restore();

  Future<void> pause();

  Future<void> resume();

  /// 结束骑行并取回完整数据；null 表示服务不在记录中。
  Future<Map<String, dynamic>?> finish();

  /// 放弃本次骑行（不返回数据）。
  Future<void> discard();

  /// 服务每秒 / 每次定位推送的状态快照。
  Stream<Map<String, dynamic>> get events;
}

/// 默认实现：Android MethodChannel + EventChannel。
class PlatformRideTrackingChannel implements RideTrackingChannel {
  const PlatformRideTrackingChannel();

  static const MethodChannel _method =
      MethodChannel('bike_computer/ride_tracking');
  static const EventChannel _events =
      EventChannel('bike_computer/ride_tracking_events');

  @override
  Future<bool> start() async =>
      await _method.invokeMethod<bool>('start') ?? false;

  @override
  Future<bool> hasPendingRide() async =>
      await _method.invokeMethod<bool>('hasPending') ?? false;

  @override
  Future<bool> restore() async =>
      await _method.invokeMethod<bool>('restore') ?? false;

  @override
  Future<void> pause() => _method.invokeMethod<void>('pause');

  @override
  Future<void> resume() => _method.invokeMethod<void>('resume');

  @override
  Future<Map<String, dynamic>?> finish() async {
    final result = await _method.invokeMethod<dynamic>('finish');
    if (result == null) return null;
    return Map<String, dynamic>.from(result as Map);
  }

  @override
  Future<void> discard() => _method.invokeMethod<void>('discard');

  @override
  Stream<Map<String, dynamic>> get events => _events
      .receiveBroadcastStream()
      .map((event) => Map<String, dynamic>.from(event as Map));
}

/// 测试 / 不支持平台通道时的空实现。
class NoopRideTrackingChannel implements RideTrackingChannel {
  const NoopRideTrackingChannel();

  @override
  Future<bool> start() async => false;

  @override
  Future<bool> hasPendingRide() async => false;

  @override
  Future<bool> restore() async => false;

  @override
  Future<void> pause() async {}

  @override
  Future<void> resume() async {}

  @override
  Future<Map<String, dynamic>?> finish() async => null;

  @override
  Future<void> discard() async {}

  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();
}
