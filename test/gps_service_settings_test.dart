import 'package:bike_computer/services/gps_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('GpsService 定位流设置', () {
    test('普通测速使用高精度连续定位，不挂前台服务', () {
      final json = GpsService.settings().toJson();
      expect(json['foregroundNotificationConfig'], isNull);
      expect(json['accuracy'], isNotNull);
      expect(json['distanceFilter'], 1);
    });

    test('导航中挂前台服务，App 退到后台仍持续定位', () {
      final json = GpsService.settings(navigationForeground: true).toJson();
      final notification = json['foregroundNotificationConfig'] as Map?;
      expect(notification, isNotNull);
      expect(notification!['notificationTitle'], '骑行导航中');
      expect(notification['setOngoing'], isTrue);
      expect(notification['notificationChannelName'], '导航定位');
      // 只带定位服务，不额外持有 WiFi 锁，省电交回系统。
      expect(notification['enableWifiLock'], isFalse);
    });
  });
}
