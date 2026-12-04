import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tencent_map/flutter_tencent_map.dart';

import '../models/ride_record.dart';
import '../services/ride_track_map_state.dart';

/// 历史轨迹地图的构建器：测试时注入假实现，避免 widget 测试里创建 PlatformView。
typedef RideTrackMapBuilder = Widget Function({
  Key? key,
  required CameraPosition initialCameraPosition,
  required TencentMapApiKey apiKey,
  required Set<Polyline> polylines,
  required Set<Marker> markers,
});

/// 骑行详情页的轨迹地图（腾讯地图原生 SDK）。
///
/// 与导航页不同，这里只做只读复盘：
///   - 相机按轨迹包围盒自动取景，一进页面就能看到整条轨迹；
///   - 轨迹按速度分色，颜色含义与本地网格视图一致；
///   - 起终点各放一个标记；
///   - 不启用定位图层，也不做跟随。
///
/// [mapBuilder] 为测试注入点；默认构建真实的 [TencentMap]。
class RideTrackMapView extends StatefulWidget {
  const RideTrackMapView({
    super.key,
    required this.points,
    this.mapBuilder,
  });

  final List<RidePoint> points;
  final RideTrackMapBuilder? mapBuilder;

  @override
  State<RideTrackMapView> createState() => _RideTrackMapViewState();
}

class _RideTrackMapViewState extends State<RideTrackMapView> {
  final RideTrackMapState _state = RideTrackMapState();

  late Set<Polyline> _polylines;
  late Set<Marker> _markers;

  Size? _viewport;
  CameraPosition? _camera;

  /// Android 平台 Key，通过 --dart-define-from-file=local_config.json 注入。
  static const String _androidKey =
      String.fromEnvironment('TENCENT_MAP_ANDROID_KEY');

  @override
  void initState() {
    super.initState();
    _polylines = _state.polylines(widget.points);
    _markers = _state.markers(widget.points);
  }

  @override
  void didUpdateWidget(covariant RideTrackMapView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.points, widget.points)) {
      _polylines = _state.polylines(widget.points);
      _markers = _state.markers(widget.points);
      _camera = null;
      _viewport = null;
    }
  }

  /// 相机只按尺寸算一次：每次 build 重新生成会让地图反复移动。
  CameraPosition _cameraFor(Size size) {
    final cached = _camera;
    if (cached != null && _viewport == size) return cached;
    _viewport = size;
    return _camera = _state.camera(widget.points, size);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        final builder = widget.mapBuilder ?? _buildRealMap;
        return builder(
          key: const ValueKey('ride-sdk-map'),
          initialCameraPosition: _cameraFor(size),
          apiKey: const TencentMapApiKey(androidKey: _androidKey),
          polylines: _polylines,
          markers: _markers,
        );
      },
    );
  }

  Widget _buildRealMap({
    Key? key,
    required CameraPosition initialCameraPosition,
    required TencentMapApiKey apiKey,
    required Set<Polyline> polylines,
    required Set<Marker> markers,
  }) {
    return TencentMap(
      key: key,
      initialCameraPosition: initialCameraPosition,
      apiKey: apiKey,
      polylines: polylines,
      markers: markers,
      mapType: MapType.normal,
      compassEnabled: false,
      rotateGesturesEnabled: false,
      tiltGesturesEnabled: false,
      scrollGesturesEnabled: true,
      zoomGesturesEnabled: true,
      minMaxZoomPreference: MinMaxZoomPreference(
        _state.minZoom,
        _state.maxZoom,
      ),
      gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
    );
  }
}
