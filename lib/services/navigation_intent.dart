import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 外部应用（微信位置、浏览器）传入的地图坐标。
///
/// 微信分享的位置坐标在中国大陆是 GCJ-02，与腾讯地图底图一致，无需转换。
class GeoTarget {
  const GeoTarget({
    required this.latitude,
    required this.longitude,
    required this.label,
  });

  final double latitude;
  final double longitude;
  final String label;

  static GeoTarget? fromMap(Map<dynamic, dynamic>? map) {
    if (map == null) return null;
    final latitude = map['latitude'];
    final longitude = map['longitude'];
    if (latitude is! num || longitude is! num) return null;
    if (latitude < -90 || latitude > 90) return null;
    if (longitude < -180 || longitude > 180) return null;
    if (latitude == 0 && longitude == 0) return null;
    final label = map['label'];
    return GeoTarget(
      latitude: latitude.toDouble(),
      longitude: longitude.toDouble(),
      label: label is String ? label : '',
    );
  }
}

/// 接收 Android 侧 geo: VIEW Intent，转成导航目标。
///
/// 冷启动时 Dart 主动取一次 pending；App 已在前台时由原生侧推送 onGeoIntent。
class NavigationIntentService {
  NavigationIntentService._();

  static const MethodChannel _channel =
      MethodChannel('bike_computer/navigation_intent');

  /// 最新一次外部导航请求；消费后由消费方置空。
  static final ValueNotifier<GeoTarget?> incoming = ValueNotifier<GeoTarget?>(null);

  static bool _initialized = false;

  static Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onGeoIntent') {
        final target = GeoTarget.fromMap(call.arguments as Map<dynamic, dynamic>?);
        if (target != null) incoming.value = target;
      }
    });
    try {
      final pending =
          await _channel.invokeMethod<Map<dynamic, dynamic>>('consumePending');
      final target = GeoTarget.fromMap(pending);
      if (target != null) incoming.value = target;
    } on MissingPluginException {
      // 非 Android 或测试环境没有原生通道，忽略。
    }
  }
}
