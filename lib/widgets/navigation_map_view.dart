import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tencent_map/flutter_tencent_map.dart';
import 'package:geolocator/geolocator.dart' show Position;

import '../models/ride_record.dart';
import '../services/gps_service.dart';
import '../services/navigation_history.dart';
import '../services/navigation_map_state.dart';
import '../services/tencent_cycling_navigation.dart';
import '../theme/dashboard_theme.dart';
import 'destination_search_sheet.dart';

typedef NavigationCue = ({IconData icon, String message});

/// 地图构建器：测试时注入假实现，避免 widget 测试里创建 PlatformView。
typedef NavigationMapBuilder = Widget Function({
  Key? key,
  required CameraPosition initialCameraPosition,
  required TencentMapApiKey apiKey,
  required Set<Polyline> polylines,
  required MyLocationStyleOptions myLocationStyleOptions,
  required Set<Factory<OneSequenceGestureRecognizer>> gestureRecognizers,
  MapCreatedCallback? onMapCreated,
  ArgumentCallback<LatLng>? onTap,
  ArgumentCallback<LatLng>? onLongPress,
  ArgumentCallback<CameraPosition>? onCameraMoveStarted,
  ArgumentCallback<CameraPosition>? onCameraMove,
  ArgumentCallback<CameraPosition>? onCameraMoveEnd,
  VoidCallback? onMapLoaded,
});

/// 骑行导航页的腾讯地图原生视图。
///
/// 与旧的静态图方案不同，这里用官方 Flutter 插件渲染原生矢量地图：
///   - 平移/缩放走 SDK 原生手势，丝滑且按设备分辨率渲染，不会发虚；
///   - 当前位置用原生定位图层蓝点（GCJ-02），轨迹用声明式 Polyline；
///   - 跟随开启时定位更新驱动相机移动，用户手动拖动后自动退出跟随；
///   - [active] 为 false 时不挂载地图，省电省流量。
///
/// [mapBuilder] 为测试注入点；默认构建真实的 [TencentMap]。
class NavigationMapView extends StatefulWidget {
  const NavigationMapView({
    super.key,
    required this.gps,
    required this.active,
    this.scale = 1.0,
    this.mapBuilder,
    this.trackToNavigate,
    this.destinationToNavigate,
    this.onGuidanceChanged,
    this.onCueChanged,
    this.navigation = const TencentCyclingNavigation(),
  });

  final GpsService gps;
  final bool active;
  final double scale;
  final NavigationMapBuilder? mapBuilder;
  final RideSession? trackToNavigate;

  /// 微信位置等外部调起的导航目标；设置后自动规划并开始导航。
  final CyclingDestination? destinationToNavigate;
  final ValueChanged<bool>? onGuidanceChanged;
  final ValueChanged<NavigationCue?>? onCueChanged;
  final TencentCyclingNavigation navigation;

  @override
  State<NavigationMapView> createState() => _NavigationMapViewState();
}

class _NavigationMapViewState extends State<NavigationMapView>
    with WidgetsBindingObserver {
  final NavigationMapState _state = NavigationMapState();
  TencentMapController? _controller;
  Position? _shownPosition;
  int _offRouteSamples = 0;
  DateTime? _lastOffRouteFix;
  DateTime? _lastReroute;
  bool _rerouteQueued = false;
  double _lastOnTrackOffset = 0;
  double? _rejoinOffset;
  /// 平滑后的行进方向，驱动地图旋转；避免原始航向抖动让画面左右晃。
  double _displayHeading = 0;
  bool _hasHeading = false;
  Position? _bearingAnchor;
  LatLng? _previousCameraTarget;
  LatLng? _cameraTarget;
  CyclingDestination? _destination;
  CyclingRoute? _route;
  CyclingProgress? _progress;
  bool _guiding = false;
  bool _confirmingMapPoint = false;
  LatLng? _selectedMapPoint;
  bool _planning = false;
  String? _routeError;
  List<CyclingRoute> _trackSegments = const [];
  int _trackSegmentIndex = 0;
  bool _followingTrack = false;
  bool _trackApproachQueued = false;
  bool _canRetryRoute = true;

  /// 外部调起的目标，定位就绪后才会开始规划（导航页刚激活时还没有定位）。
  CyclingDestination? _pendingExternalDestination;

  double get _trackStartRadius => math.min(35, _trackSegment.distance / 4);

  /// 行进方向（正北 0°、顺时针增加），用于定位图层箭头与相机旋转。
  ///
  /// 相机按它旋转后，蓝点箭头在屏幕上始终朝上（车头向上视角）。
  double get _locationHeading => _hasHeading ? _displayHeading : 0;

  bool get _hasTrack => _trackSegments.isNotEmpty;
  CyclingRoute get _trackSegment => _trackSegments[_trackSegmentIndex];

  void _loadTrack(RideSession ride) {
    _resetRoute();
    _trackSegments = CyclingRoute.segmentsFromRide(ride);
    final name = ride.name.trim();
    if (!_hasTrack) {
      _routeError = '这条记录没有可导航的轨迹';
      _canRetryRoute = false;
      _destination = CyclingDestination(
        name.isEmpty ? '骑行轨迹' : name,
        '',
        const LatLng(0, 0),
      );
      return;
    }
    _destination = CyclingDestination(
      name.isEmpty ? '骑行轨迹' : name,
      '',
      _trackSegment.points.first,
    );
    _queueTrackApproach();
  }

  void _queueTrackApproach() {
    final destination = _destination;
    if (!_hasTrack ||
        destination == null ||
        _route != null ||
        _planning ||
        _routeError != null ||
        _trackApproachQueued ||
        (!widget.active && !_guiding) ||
        widget.gps.lastPosition == null) {
      return;
    }
    _trackApproachQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _trackApproachQueued = false;
      if (!identical(_destination, destination)) {
        _queueTrackApproach();
        return;
      }
      if (!widget.active && !_guiding) return;
      unawaited(_planRoute(destination));
    });
  }

  void _beginTrackSegment(LatLng position) {
    _followingTrack = true;
    _route = _trackSegment;
    _lastOnTrackOffset = _rejoinOffset ?? 0;
    _rejoinOffset = null;
    _offRouteSamples = 0;
    _progress = _guiding
        ? _trackSegment.progressAt(position, previousOffset: _lastOnTrackOffset)
        : null;
  }

  void _queueExternalDestination(CyclingDestination? destination) {
    if (destination == null) return;
    _pendingExternalDestination = destination;
    _tryExternalDestination();
  }

  /// 刚从微信跳进来时导航页可能还没有定位，等定位到位再规划。
  /// 目标在入队时就捕获，之后 MainScreen 清空 widget 参数也不会取消。
  void _tryExternalDestination() {
    final destination = _pendingExternalDestination;
    if (destination == null || _planning) return;
    if (_state.locationOnMap(widget.gps) == null) return;
    _pendingExternalDestination = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _clearRoute();
      unawaited(_planRoute(destination, startOnSuccess: true));
    });
  }

  Future<void> _chooseDestination() async {
    final origin = _state.locationOnMap(widget.gps);
    if (origin == null) return;
    final destination = await showModalBottomSheet<CyclingDestination>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => DestinationSearchSheet(
        origin: origin,
        navigation: widget.navigation,
      ),
    );
    if (mounted && destination != null) await _planRoute(destination);
  }

  Future<void> _confirmMapDestination(LatLng position) async {
    if (!widget.active || _planning || _confirmingMapPoint) return;
    setState(() {
      _confirmingMapPoint = true;
      _selectedMapPoint = position;
    });
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('导航到这里？'),
        content: Text(_guiding ? '将从当前位置规划到选点，替换当前导航路线。' : '将从当前位置规划骑行路线。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('开始导航'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    setState(() {
      _confirmingMapPoint = false;
      _selectedMapPoint = null;
    });
    if (confirmed != true || !widget.active || widget.gps.lastPosition == null) {
      return;
    }
    _clearRoute();
    final destination = CyclingDestination('地图选点', '', position);
    unawaited(NavigationHistory.instance.rememberDestination(destination));
    await _planRoute(destination, startOnSuccess: true);
  }

  Future<void> _planRoute(
    CyclingDestination destination, {
    bool startOnSuccess = false,
  }) async {
    final origin = _state.locationOnMap(widget.gps);
    if (_planning || origin == null) return;
    if (_hasTrack &&
        CyclingRoute.distanceBetween(origin, destination.position) <=
            _trackStartRadius) {
      setState(() {
        _routeError = null;
        _beginTrackSegment(origin);
        if (!_guiding) _state.markUserPanned();
      });
      if (!_guiding) _previewRoute();
      return;
    }
    final resume = _guiding;
    setState(() {
      _destination = destination;
      _planning = true;
      _routeError = null;
    });
    try {
      final route = await widget.navigation.route(origin, destination.position);
      if (!mounted || !identical(_destination, destination)) return;
      setState(() {
        _route = route;
        _progress = null;
        if (resume) {
          _updateProgress();
        } else {
          _state.markUserPanned();
        }
      });
      if (startOnSuccess) {
        _startGuidance();
      } else if (resume) {
        _state.recenter(widget.gps);
        _moveToCurrent(suppressCheck: true);
      } else {
        _previewRoute();
      }
    } on CyclingNavigationException catch (error) {
      if (mounted && identical(_destination, destination)) {
        setState(() => _routeError = error.message);
      }
    } catch (_) {
      if (mounted && identical(_destination, destination)) {
        setState(() => _routeError = '骑行路线规划失败，请重试');
      }
    } finally {
      if (mounted && identical(_destination, destination)) {
        setState(() => _planning = false);
      }
    }
  }

  void _previewRoute() {
    final route = _route;
    final controller = _controller;
    if (route == null || controller == null) return;
    var south = route.points.first.latitude;
    var north = south;
    var west = route.points.first.longitude;
    var east = west;
    final previewPoints = [
      ...route.points,
      for (final segment in _trackSegments)
        if (!identical(segment, route)) ...segment.points,
    ];
    for (final point in previewPoints) {
      south = math.min(south, point.latitude);
      north = math.max(north, point.latitude);
      west = math.min(west, point.longitude);
      east = math.max(east, point.longitude);
    }
    unawaited(controller.moveCamera(CameraUpdate.newLatLngBounds(
      LatLngBounds(
        southwest: LatLng(south - 0.0001, west - 0.0001),
        northeast: LatLng(north + 0.0001, east + 0.0001),
      ),
      const EdgeInsets.all(56),
    )));
  }

  void _updateProgress() {
    final position = _state.locationOnMap(widget.gps);
    final destination = _destination;
    if (!_guiding ||
        position == null ||
        destination == null ||
        _route == null) {
      return;
    }
    if (_hasTrack &&
        !_followingTrack &&
        CyclingRoute.distanceBetween(position, destination.position) <=
            _trackStartRadius) {
      _beginTrackSegment(position);
      return;
    }
    if (_progress?.arrived == true) return;
    _progress = _route?.progressAt(
      position,
      previousOffset: _progress?.offset ?? (_followingTrack ? 0 : null),
    );
    if (_followingTrack &&
        _progress?.arrived == true &&
        _trackSegmentIndex + 1 < _trackSegments.length) {
      _trackSegmentIndex++;
      _followingTrack = false;
      _route = null;
      _progress = null;
      _routeError = null;
      _destination = CyclingDestination(
        destination.name,
        '',
        _trackSegment.points.first,
      );
    }
  }

  void _checkForReroute(Position fix) {
    final progress = _progress;
    if (_followingTrack && progress != null && !progress.offRoute) {
      _lastOnTrackOffset = progress.offset;
    }
    if (!_guiding ||
        _planning ||
        _routeError != null ||
        progress == null ||
        !progress.offRoute ||
        progress.arrived ||
        !(fix.accuracy > 0 && fix.accuracy <= 35)) {
      _offRouteSamples = 0;
      return;
    }
    final previousFix = _lastOffRouteFix;
    if (previousFix != null && !fix.timestamp.isAfter(previousFix)) return;
    if (previousFix != null &&
        fix.timestamp.difference(previousFix) > const Duration(seconds: 10)) {
      _offRouteSamples = 0;
    }
    _lastOffRouteFix = fix.timestamp;
    if (++_offRouteSamples < 2 || _rerouteQueued) return;
    final lastReroute = _lastReroute;
    if (lastReroute != null &&
        fix.timestamp.difference(lastReroute) < const Duration(seconds: 15)) {
      return;
    }
    final destination = _destination;
    if (destination == null) return;
    _rerouteQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _rerouteQueued = false;
      if (!_guiding ||
          _planning ||
          !identical(_destination, destination) ||
          _progress?.offRoute != true) {
        return;
      }
      _lastReroute = fix.timestamp;
      _offRouteSamples = 0;
      if (_followingTrack) {
        final rejoin = CyclingDestination(
          destination.name,
          '',
          _trackSegment.pointAtOffset(_lastOnTrackOffset),
        );
        setState(() {
          _rejoinOffset = _lastOnTrackOffset;
          _followingTrack = false;
          _destination = rejoin;
          _route = null;
          _progress = null;
        });
        unawaited(_planRoute(rejoin));
      } else {
        unawaited(_planRoute(destination));
      }
    });
  }

  void _updateBearing(Position fix) {
    final previous = _bearingAnchor;
    _bearingAnchor ??= fix;
    if (fix.speed >= 1.4 &&
        fix.heading.isFinite &&
        fix.heading >= 0 &&
        fix.heading <= 360 &&
        fix.headingAccuracy > 0 &&
        fix.headingAccuracy <= 45) {
      _setBearing(fix.heading);
      _bearingAnchor = fix;
      return;
    }
    if (previous == null ||
        fix.accuracy > 35 ||
        GpsService.distanceMeters(previous.latitude, previous.longitude,
                fix.latitude, fix.longitude) <
            math.max(5, fix.accuracy)) {
      return;
    }
    final from = previous.latitude * math.pi / 180;
    final to = fix.latitude * math.pi / 180;
    final longitude = (fix.longitude - previous.longitude) * math.pi / 180;
    final y = math.sin(longitude) * math.cos(to);
    final x = math.cos(from) * math.sin(to) -
        math.sin(from) * math.cos(to) * math.cos(longitude);
    _setBearing(math.atan2(y, x) * 180 / math.pi);
    _bearingAnchor = fix;
  }

  /// 记录原始航向并更新平滑后的朝向。
  ///
  /// 首帧与大幅转向（≥60°，如掉头/转弯）直接对齐，其余按最短弧做低通滤波，
  /// 滤掉 GPS 航向的几度抖动，地图不会一直左右晃。
  void _setBearing(double raw) {
    final normalized = raw % 360;
    if (!_hasHeading) {
      _displayHeading = normalized;
      _hasHeading = true;
      return;
    }
    final delta = ((normalized - _displayHeading + 540) % 360) - 180;
    _displayHeading = delta.abs() >= 60
        ? normalized
        : NavigationMapState.smoothHeading(_displayHeading, normalized);
  }

  void _startGuidance() {
    setState(() {
      _guiding = true;
      if (widget.gps.lastPosition case final fix?) _updateBearing(fix);
      _updateProgress();
      _state.recenter(widget.gps);
    });
    widget.onGuidanceChanged
        ?.call(_progress?.arrived != true || !_followingTrack && _hasTrack);
    _queueTrackApproach();
    _moveToCurrent(suppressCheck: true);
  }

  void _clearRoute() {
    final follow = _state.follow;
    setState(_resetRoute);
    widget.onGuidanceChanged?.call(false);
    // 退出导航后恢复正北朝上；用户自己拖过地图时不强行拉回中心。
    if (follow) _moveToCurrent(suppressCheck: true);
  }

  void _resetRoute() {
    _destination = null;
    _route = null;
    _routeError = null;
    _progress = null;
    _guiding = false;
    _planning = false;
    _trackSegments = const [];
    _trackSegmentIndex = 0;
    _followingTrack = false;
    _canRetryRoute = true;
    _offRouteSamples = 0;
    _lastReroute = null;
    _lastOffRouteFix = null;
    _lastOnTrackOffset = 0;
    _rejoinOffset = null;
    _displayHeading = 0;
    _hasHeading = false;
    _bearingAnchor = null;
  }

  String _distanceLabel(double meters) => meters >= 1000
      ? '${(meters / 1000).toStringAsFixed(1)} 公里'
      : '${meters.round()} 米';

  IconData get _turnIcon => switch (_progress?.turn) {
        CyclingTurn.left => Icons.turn_left,
        CyclingTurn.right => Icons.turn_right,
        CyclingTurn.uTurn => Icons.u_turn_left,
        _ => Icons.straight,
      };

  String get _navigationStatus {
    final route = _route;
    final progress = _progress;
    final arrived = progress?.arrived == true;
    final offRoute = progress?.offRoute == true;
    final String status;
    if (_planning || (_hasTrack && route == null && _routeError == null)) {
      status = _guiding ? '正在重新规划骑行路线…' : '正在规划骑行路线…';
    } else if (_routeError case final error?) {
      status = error;
    } else if (arrived) {
      status = !_hasTrack
          ? '已到达目的地'
          : _followingTrack
              ? '已完成轨迹'
              : '请继续前往地图标记的位置';
    } else if (offRoute) {
      status = _followingTrack ? '已偏离轨迹' : '已偏离路线';
    } else if (progress != null) {
      final remaining = '剩余 ${_distanceLabel(progress.remaining)}';
      status =
          _followingTrack ? remaining : '${progress.instruction} · $remaining';
    } else if (_followingTrack) {
      status = '当前已在起点附近 · ${_distanceLabel(route!.distance)}';
    } else {
      status = '${_distanceLabel(route!.distance)} · 约 ${route.minutes} 分钟';
    }

    return status;
  }

  String _compactCueMessage(CyclingProgress? progress) {
    if (_planning || (progress == null && _routeError == null)) return '规划路线中';
    if (_routeError != null) return '规划失败';
    if (progress == null) return '继续导航';
    if (progress.offRoute) return _followingTrack ? '已偏离轨迹' : '已偏离路线';
    if (progress.arrived) return '前往轨迹接入点';
    if (_followingTrack) return '沿轨迹骑行';

    // 首页浮窗只留距离，转向由图标表达，文字尽量短。
    final distance = progress.maneuverDistance;
    if (distance == null) return '沿路线骑行';
    return '${distance.round()}米';
  }

  NavigationCue? _publishedCue;
  bool _cuePublicationQueued = false;

  void _publishCue() {
    if (widget.onCueChanged == null || _cuePublicationQueued) return;
    _cuePublicationQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _cuePublicationQueued = false;
      final progress = _progress;
      final completed =
          progress?.arrived == true && (!_hasTrack || _followingTrack);
      final NavigationCue? cue = !_guiding || completed || _destination == null
          ? null
          : (
              icon: _planning ||
                      _routeError != null ||
                      progress == null ||
                      progress.offRoute ||
                      progress.arrived ||
                      progress.maneuverDistance == null ||
                      _followingTrack
                  ? Icons.route
                  : _turnIcon,
              message: _compactCueMessage(progress),
            );
      if (cue == _publishedCue) return;
      _publishedCue = cue;
      widget.onCueChanged?.call(cue);
    });
  }

  Widget _navigationControls() {
    final destination = _destination;
    if (destination == null) {
      // 高德风格长条搜索框：整条可点，展开搜索面板；地图长按即可直接选点。
      return Material(
        key: const ValueKey('navigation-search-bar'),
        borderRadius: BorderRadius.circular(12),
        elevation: 3,
        color: Colors.white,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: _planning ? null : _chooseDestination,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            child: Row(
              children: [
                const Icon(Icons.search, color: DashColors.muted, size: 22),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    '搜索目的地，或长按地图选点',
                    style: TextStyle(color: DashColors.muted, fontSize: 15),
                  ),
                ),
                Icon(Icons.place_outlined,
                    color: DashColors.blue.withValues(alpha: 0.7), size: 20),
              ],
            ),
          ),
        ),
      );
    }
    final route = _route;
    final progress = _progress;
    final arrived = progress?.arrived == true;
    final offRoute = progress?.offRoute == true;
    final trackStage = _followingTrack
        ? '沿轨迹骑行'
        : _rejoinOffset != null
            ? '返回原轨迹'
            : _trackSegmentIndex == 0
                ? '前往轨迹起点'
                : '前往下一段起点';
    final status = _navigationStatus;

    return Material(
      key: const ValueKey('navigation-guidance-banner'),
      color: DashColors.card.withValues(alpha: 0.82),
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (_guiding &&
                    !_planning &&
                    !arrived &&
                    !offRoute &&
                    progress != null) ...[
                  Icon(
                    _turnIcon,
                    key: const ValueKey('navigation-turn-arrow'),
                    size: 52,
                    color: DashColors.txt,
                  ),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_hasTrack && !(_followingTrack && arrived))
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            _trackSegments.length > 1
                                ? '$trackStage · 第 ${_trackSegmentIndex + 1}/${_trackSegments.length} 段'
                                : trackStage,
                            style: const TextStyle(
                              color: DashColors.txt,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      Text(
                        status,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: DashColors.txt),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: _guiding ? '结束导航' : '取消路线',
                  onPressed: _clearRoute,
                  color: DashColors.txt,
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            if (!_planning &&
                !_followingTrack &&
                ((offRoute || (arrived && _hasTrack)) ||
                    (_routeError != null && _canRetryRoute)))
              TextButton(
                onPressed: () => _planRoute(destination),
                child: const Text('重新规划'),
              )
            else if (!_planning &&
                !_guiding &&
                route != null &&
                _routeError == null)
              TextButton(
                onPressed: _startGuidance,
                child: const Text('开始导航'),
              ),
          ],
        ),
      ),
    );
  }

  /// 程序化 moveCamera 后的抑制窗口：SDK 会在移动过程中/结束后异步回调
  /// onCameraMove，期间相机位置可能远离目标，必须忽略，否则回中操作会被
  /// 误判为用户拖动而立刻退出跟随。
  bool _suppressCameraCheck = false;
  Timer? _suppressTimer;

  /// Android 平台 Key，通过 --dart-define-from-file=local_config.json 注入。
  /// 不写入源码；缺失时地图会提示鉴权失败（见腾讯控制台配置）。
  static const String _androidKey =
      String.fromEnvironment('TENCENT_MAP_ANDROID_KEY');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _state.updateFrom(widget.gps);
    if (widget.trackToNavigate case final ride?) _loadTrack(ride);
    if (widget.destinationToNavigate case final destination?) {
      _queueExternalDestination(destination);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _suppressTimer?.cancel();
    super.dispose();
  }

  /// App 回到前台时补一次跟随与旋转：后台期间系统可能暂停了定位回调，
  /// 相机停在旧位置/旧角度，回来时立刻对齐到当前行进方向。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (!widget.active || _controller == null) return;
    if (!_guiding) {
      if (_state.follow) _moveToCurrent(suppressCheck: true);
      return;
    }
    final fix = widget.gps.lastPosition;
    if (fix != null) _updateBearing(fix);
    _state.recenter(widget.gps);
    _moveToCurrent(suppressCheck: true);
  }

  @override
  void didUpdateWidget(covariant NavigationMapView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.trackToNavigate case final ride?
        when !identical(ride, oldWidget.trackToNavigate)) {
      widget.onGuidanceChanged?.call(false);
      _loadTrack(ride);
    }
    if (!identical(
      widget.destinationToNavigate,
      oldWidget.destinationToNavigate,
    )) {
      _queueExternalDestination(widget.destinationToNavigate);
    }
    _tryExternalDestination();
    if (!widget.active) {
      _controller = null;
      if (!_guiding) return;
    }
    if (widget.active && !oldWidget.active && _guiding) {
      // 导航页刚从隐藏状态恢复，补一次定位与视角，避免停在上一次相机位置。
      _state.recenter(widget.gps);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _guiding) _moveToCurrent(suppressCheck: true);
      });
    }
    final wasArrived = _progress?.arrived == true;
    _updateProgress();
    if (!wasArrived &&
        _progress?.arrived == true &&
        (!_hasTrack || _followingTrack)) {
      widget.onGuidanceChanged?.call(false);
    }
    _queueTrackApproach();
    final position = _state.locationOnMap(widget.gps);
    final fix = widget.gps.lastPosition;
    if (position == null || fix == null || identical(fix, _shownPosition)) {
      return;
    }
    _shownPosition = fix;
    if (_guiding) {
      _updateBearing(fix);
      _checkForReroute(fix);
    }
    unawaited(
        _controller?.updateMyLocation(TencentMapLocation(latLng: position, bearing: _locationHeading)));
    if (_state.updateFrom(widget.gps)) _moveToCurrent();
  }

  void _onMapCreated(TencentMapController controller) {
    _controller = controller;
    final pos = _state.locationOnMap(widget.gps);
    if (pos != null) {
      unawaited(controller.updateMyLocation(TencentMapLocation(latLng: pos, bearing: _locationHeading)));
    }
    if (_route != null && !_guiding) {
      _previewRoute();
    } else {
      // 导航中重建地图（页面切回 / 从后台回来）时，立即回到车头向上视角。
      if (_guiding) _state.recenter(widget.gps);
      if (_state.follow) _moveToCurrent(suppressCheck: true);
    }
  }

  void _moveTo({
    required LatLng pos,
    bool animated = false,
    bool suppressCheck = false,
  }) {
    final controller = _controller;
    if (controller == null) return;
    // 用户主动回中时抑制相机漂移判断 1 秒（覆盖 SDK 异步回调）；
    // GPS 自动跟随不抑制，否则持续续期会让跟随中无法退出。
    if (suppressCheck) {
      _suppressCameraCheck = true;
      _suppressTimer?.cancel();
      _suppressTimer = Timer(const Duration(seconds: 1), () {
        if (mounted) _suppressCameraCheck = false;
      });
    }
    _previousCameraTarget = _cameraTarget;
    _cameraTarget = pos;
    unawaited(controller.moveCamera(
      CameraUpdate.newCameraPosition(CameraPosition(
        target: pos,
        zoom: _state.zoom,
        bearing: _guiding
            ? NavigationMapState.navigationBearing(_locationHeading)
            : 0,
      )),
      animated: animated,
    ));
  }

  void _moveToCurrent({bool suppressCheck = false}) {
    final pos = _state.locationOnMap(widget.gps);
    if (pos != null) {
      _moveTo(pos: pos, suppressCheck: suppressCheck);
    }
  }

  /// 相机移动过程中判断是否用户手动拖走。
  ///
  /// 跟随状态下程序用 animated:false 把相机瞬间移到当前位置，没有中间帧；
  /// 用户拖动时相机中心会明显偏离当前位置，用高频的 onCameraMove 立即捕获。
  /// 不用 onCameraMoveEnd：跟随的 GPS 刷新会在拖动后把相机拉回，结束回调时
  /// 位置已复原，判断不出用户拖过。
  void _onCameraMove(CameraPosition position) {
    if (!_state.follow || !mounted || _suppressCameraCheck) return;
    const double threshold = 0.0004; // 约 40 米，大于 GPS 抖动
    final pos = _state.locationOnMap(widget.gps);
    if (pos == null || position.target == _previousCameraTarget) return;
    final drift = (position.target.latitude - pos.latitude).abs() +
        (position.target.longitude - pos.longitude).abs();
    if (drift > threshold) {
      setState(() => _state.markUserPanned());
    }
  }

  void _changeZoom(int delta) {
    final zoom = _state.changeZoom(delta);
    if (zoom == null) return;
    setState(() {});
    final controller = _controller;
    if (controller != null) {
      unawaited(controller.moveCamera(
        delta > 0 ? CameraUpdate.zoomIn() : CameraUpdate.zoomOut(),
      ));
    }
  }

  void _toggleFollow() {
    final shouldMove = _state.toggleFollow(widget.gps);
    setState(() {});
    if (shouldMove) _moveToCurrent(suppressCheck: true);
  }

  Widget _buildEmpty(double s) => Positioned.fill(
        child: Container(
          color: DashColors.card.withValues(alpha: 0.92),
          alignment: Alignment.center,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.map_outlined, size: 40 * s, color: DashColors.muted),
              SizedBox(height: 8 * s),
              Text(
                '等待定位…',
                key: const ValueKey('nav-map-empty'),
                style: TextStyle(color: DashColors.txt, fontSize: 14 * s),
              ),
              SizedBox(height: 4 * s),
              Text(
                '打开手机定位后即可显示地图与轨迹',
                style: TextStyle(color: DashColors.muted, fontSize: 11 * s),
              ),
            ],
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    _publishCue();
    final s = widget.scale;
    final hasPosition = widget.gps.lastPosition != null;

    return Stack(
      fit: StackFit.expand,
      children: [
        if (widget.active && hasPosition)
          Positioned.fill(
            child: _buildNativeMap(),
          ),
        if (!hasPosition) _buildEmpty(s),
        if (widget.active && hasPosition)
          Positioned(
            left: 8,
            right: 8,
            top: 8,
            child: _navigationControls(),
          ),
        // 缩放与定位控件：原生地图支持双指缩放，按钮是单手操作的补充。
        if (widget.active && hasPosition)
          Positioned(
            right: 8 * s,
            bottom: 28 * s,
            child: Column(
              key: const ValueKey('navigation-map-buttons'),
              mainAxisSize: MainAxisSize.min,
              children: [
                _roundButton(
                  s: s,
                  icon: Icons.add,
                  label: '放大地图',
                  onTap: () => _changeZoom(1),
                ),
                SizedBox(height: 5 * s),
                Semantics(
                  button: true,
                  label: _state.follow ? '停止跟随当前位置' : '回到当前位置',
                  child: GestureDetector(
                    onTap: _toggleFollow,
                    child: Container(
                      width: 34 * s,
                      height: 34 * s,
                      decoration: BoxDecoration(
                        color: _state.follow
                            ? DashColors.blue.withValues(alpha: 0.9)
                            : Colors.black54,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        _state.follow
                            ? Icons.my_location
                            : Icons.location_searching,
                        size: 18 * s,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
                SizedBox(height: 5 * s),
                _roundButton(
                  s: s,
                  icon: Icons.remove,
                  label: '缩小地图',
                  onTap: () => _changeZoom(-1),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildNativeMap() {
    final builder = widget.mapBuilder ?? _buildRealMap;
    // 禁用旋转/倾斜：骑行导航只需要平移缩放，减少误操作。
    // 手势识别器保持默认：EagerGestureRecognizer 会抢走上层按钮的点击，
    // 导致定位/缩放按钮失效。
    const recognizers = <Factory<OneSequenceGestureRecognizer>>{};
    return builder(
      key: const ValueKey('nav-native-map'),
      initialCameraPosition: _state.initialCamera(widget.gps),
      apiKey: const TencentMapApiKey(androidKey: _androidKey),
      polylines: {
        ..._state.polylines(widget.gps),
        for (var index = 0; index < _trackSegments.length; index++)
          Polyline(
            id: 'recorded-track-$index',
            points: _trackSegments[index].points,
            color: const Color(0xFF007E63),
            width: 7,
            borderWidth: 1,
            borderColor: Colors.white,
            lineCap: true,
            zIndex: 2,
          ),
        if (!_followingTrack && _route != null)
          Polyline(
            id: 'cycling-route',
            points: _route!.points,
            color: const Color(0xFF1765E0),
            width: 7,
            borderWidth: 1,
            borderColor: Colors.white,
            lineCap: true,
            zIndex: 2,
          ),
      },
      myLocationStyleOptions: MyLocationStyleOptions(
        true,
        circleFillColor: const Color(0x2200A3FF),
        circleStrokeColor: const Color(0x6600A3FF),
        circleStrokeWidth: 1,
      ),
      gestureRecognizers: recognizers,
      onMapCreated: _onMapCreated,
      onLongPress: (position) => unawaited(_confirmMapDestination(position)),
      onCameraMove: _onCameraMove,
    );
  }

  Widget _buildRealMap({
    Key? key,
    required CameraPosition initialCameraPosition,
    required TencentMapApiKey apiKey,
    required Set<Polyline> polylines,
    required MyLocationStyleOptions myLocationStyleOptions,
    required Set<Factory<OneSequenceGestureRecognizer>> gestureRecognizers,
    MapCreatedCallback? onMapCreated,
    ArgumentCallback<LatLng>? onTap,
    ArgumentCallback<LatLng>? onLongPress,
    ArgumentCallback<CameraPosition>? onCameraMoveStarted,
    ArgumentCallback<CameraPosition>? onCameraMove,
    ArgumentCallback<CameraPosition>? onCameraMoveEnd,
    VoidCallback? onMapLoaded,
  }) {
    return TencentMap(
      key: key,
      initialCameraPosition: initialCameraPosition,
      apiKey: apiKey,
      polylines: polylines,
      markers: {
        if (_selectedMapPoint case final position?)
          Marker(id: 'map-point-preview', position: position),
        if (_canRetryRoute && _destination != null)
          Marker(
            id: 'cycling-destination',
            position: _followingTrack
                ? _trackSegment.points.last
                : _destination!.position,
          ),
      },
      myLocationStyleOptions: myLocationStyleOptions,
      gestureRecognizers: gestureRecognizers,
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
      onMapCreated: onMapCreated,
      onTap: onTap,
      onLongPress: onLongPress,
      onCameraMoveStarted: onCameraMoveStarted,
      onCameraMove: onCameraMove,
      onCameraMoveEnd: onCameraMoveEnd,
      onMapLoaded: onMapLoaded,
    );
  }

  Widget _roundButton({
    required double s,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          width: 34 * s,
          height: 34 * s,
          decoration: const BoxDecoration(
            color: Colors.black54,
            shape: BoxShape.circle,
          ),
          child: Icon(icon, size: 18 * s, color: Colors.white),
        ),
      ),
    );
  }
}
