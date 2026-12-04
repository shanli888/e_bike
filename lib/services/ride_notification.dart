import 'package:flutter/services.dart';

/// 骑行状态栏通知：把「距离 / 时长 / 均速 / 状态」实时显示在系统通知栏，
/// 让退到后台后无需打开 App 也能看到当前骑行进度。
///
/// 用可注入接口封装平台通道，便于在单元测试中替换成假实现。
abstract class RideNotification {
  const RideNotification();

  /// 显示或更新通知（同一个 id，重复调用只更新内容）。
  Future<void> show(String title, String text);

  /// 移除通知（骑行结束 / 放弃时调用）。
  Future<void> hide();
}

/// 默认实现：走 Android 原生 MethodChannel。
class PlatformRideNotification implements RideNotification {
  const PlatformRideNotification();

  static const MethodChannel _channel = MethodChannel('bike_computer/ride_notification');

  @override
  Future<void> show(String title, String text) =>
      _channel.invokeMethod<void>('show', {'title': title, 'text': text});

  @override
  Future<void> hide() => _channel.invokeMethod<void>('hide');
}

/// 测试 / 不支持平台通道时使用的空实现。
class NoopRideNotification implements RideNotification {
  const NoopRideNotification();

  @override
  Future<void> show(String title, String text) async {}

  @override
  Future<void> hide() async {}
}
