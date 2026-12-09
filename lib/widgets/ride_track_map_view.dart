import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tencent_map/flutter_tencent_map.dart';

import '../models/ride_record.dart';
import '../services/ride_track_map_state.dart';
import '../services/track_cleanup.dart';

/// 历史轨迹地图的构建器：测试时注入假实现，避免 widget 测试里创建 PlatformView。
typedef RideTrackMapBuilder = Widget Function({
  Key? key,
  required CameraPosition initialCameraPosition,
  required TencentMapApiKey apiKey,
  required Set<Polyline> polylines,
  required Set<Marker> markers,
  void Function(CameraPosition position)? onCameraMoveEnd,
  MapCreatedCallback? onMapCreated,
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
    this.fitViewport,
  });

  final List<RidePoint> points;
  final RideTrackMapBuilder? mapBuilder;

  /// 相机取景用的视口尺寸（逻辑像素）。
  ///
  /// 详情页的地图高度会随详情面板拖动连续变化，但相机只在面板落到某个
  /// 停靠档位时才重新取景——用这个参数把「取景视口」和「实际视口」解耦：
  /// 实际视口跟着拖动实时变，取景视口停在上一档，拖动过程中相机不动，
  /// 画面就不会被反复拉来拉去。为 null 时按实际布局尺寸取景。
  final Size? fitViewport;

  @override
  State<RideTrackMapView> createState() => _RideTrackMapViewState();
}

class _RideTrackMapViewState extends State<RideTrackMapView> {
  final RideTrackMapState _state = RideTrackMapState();

  late Set<Polyline> _polylines;
  late Set<Marker> _markers;

  /// 当前里程碑间隔（公里）。由缩放决定，看得越远间隔越大。
  double _intervalKm = 2;

  /// 生成当前标签时用的缩放。缩放明显变化时要重排（折返路段的去重结果会变）。
  double? _markerZoom;

  /// 剔除漂移点、补齐断口后的轨迹。历史记录里保存的原始点不动，
  /// 只在展示时清洗，老记录也能立即受益。
  late List<RidePoint> _points;

  /// 取景视口：相机按这个尺寸算缩放和中心。为 null 时用实际布局尺寸。
  Size? _fitViewport;
  CameraPosition? _camera;

  /// 原生地图控制器。可视高度变化后用它重新取景（initialCameraPosition 只在创建时生效）。
  TencentMapController? _controller;

  /// 待推送的相机位置：地图还没创建好时先存着，等 onMapCreated 再补推。
  CameraPosition? _pendingCamera;

  /// Android 平台 Key，通过 --dart-define-from-file=local_config.json 注入。
  static const String _androidKey =
      String.fromEnvironment('TENCENT_MAP_ANDROID_KEY');

  @override
  void initState() {
    super.initState();
    _refreshPoints();
  }

  @override
  void didUpdateWidget(covariant RideTrackMapView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.points, widget.points)) {
      _refreshPoints();
      _camera = null;
      _fitViewport = null;
    }
  }

  void _refreshPoints() {
    _points = const TrackCleanup().clean(widget.points).points;
    _polylines = _state.polylines(_points);
    _markers = _buildMarkers(_points, _intervalKm, _markerZoom);
  }

  Set<Marker> _buildMarkers(
    List<RidePoint> points,
    double intervalKm,
    double? zoom,
  ) =>
      {
        ..._state.markers(points),
        ..._state.kmMarkers(points, intervalKm: intervalKm, zoom: zoom),
      };

  /// 相机只按取景视口算一次：视口没变就复用，避免地图反复移动。
  CameraPosition _cameraFor(Size size) {
    // 取景视口优先用外部传入的停靠档位视口，没有才用实际布局尺寸。
    final fit = widget.fitViewport ?? size;
    final cached = _camera;
    if (cached != null && _fitViewport == fit) return cached;
    // 地图已经建好时，initialCameraPosition 不再生效，只能主动推相机。
    final needsPush = _controller != null;
    _fitViewport = fit;
    final camera = _state.camera(_points, fit);
    _applyInterval(camera);
    _camera = camera;
    // 只有取景视口变了（面板落到新的停靠档位）才推相机，
    // 拖动过程中的中间状态不推，画面不会抖。
    if (needsPush) _pushCamera(camera);
    return camera;
  }

  void _pushCamera(CameraPosition camera) {
    final controller = _controller;
    if (controller == null) {
      // 地图还没创建好，等 onMapCreated 再补推。
      _pendingCamera = camera;
      return;
    }
    // 落位后用动画过渡到新取景：比硬切顺滑，也不会像拖动中那样来回跳。
    unawaited(controller.moveCamera(
      CameraUpdate.newCameraPosition(camera),
      animated: true,
      duration: 280,
    ));
  }

  void _onMapCreated(TencentMapController controller) {
    _controller = controller;
    final pending = _pendingCamera;
    _pendingCamera = null;
    if (pending != null) _pushCamera(pending);
  }

  void _applyInterval(CameraPosition camera) {
    final interval =
        _state.kmIntervalForZoom(camera.zoom, camera.target.latitude);
    // 去重结果跟缩放有关，缩放变化超过半个级别就重排一次；
    // 更小的变化不动，免得手指微调就重建一堆覆盖物。
    final zoomShifted =
        _markerZoom == null || (camera.zoom - _markerZoom!).abs() >= 0.5;
    if (interval == _intervalKm && !zoomShifted) return;
    _intervalKm = interval;
    _markerZoom = camera.zoom;
    _markers = _buildMarkers(_points, interval, camera.zoom);
  }

  /// 用户缩放结束后按新视野重排里程碑；只在密度真正变化时更新覆盖物。
  void _onCameraMoveEnd(CameraPosition position) {
    final beforeInterval = _intervalKm;
    final beforeZoom = _markerZoom;
    _applyInterval(position);
    if (_intervalKm == beforeInterval && _markerZoom == beforeZoom) return;
    setState(() {});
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
          onCameraMoveEnd: _onCameraMoveEnd,
          onMapCreated: _onMapCreated,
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
    void Function(CameraPosition position)? onCameraMoveEnd,
    MapCreatedCallback? onMapCreated,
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
      onCameraMoveEnd: onCameraMoveEnd,
      onMapCreated: onMapCreated,
      gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
    );
  }
}
