import 'package:bike_computer/models/map_point.dart';
import 'package:bike_computer/models/ride_record.dart';
import 'package:bike_computer/services/gpx_service.dart';
import 'package:bike_computer/services/gps_service.dart';
import 'package:bike_computer/services/navigation_map_state.dart';
import 'package:bike_computer/services/tencent_cycling_navigation.dart';
import 'package:bike_computer/widgets/navigation_map_view.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tencent_map/flutter_tencent_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 假 GPS：直接注入当前位置与轨迹点，不触碰真实定位插件。
class _FakeGps extends GpsService {
  Position? _position;
  List<MapPoint> _trail = const [];

  int _samples = 0;

  void setPosition(double lat, double lon,
      {double heading = 0, double speed = 0}) {
    _position = Position(
      latitude: lat,
      longitude: lon,
      timestamp: DateTime(2026).add(Duration(seconds: _samples++)),
      accuracy: 5,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: heading,
      headingAccuracy: speed > 0 ? 5 : 0,
      speed: speed,
      speedAccuracy: 0,
    );
    notifyListeners();
  }

  void setTrail(List<MapPoint> trail) {
    _trail = trail;
    notifyListeners();
  }

  @override
  Position? get lastPosition => _position;

  @override
  List<MapPoint> get mapTrail => _trail;
}

/// 捕获传给原生地图的参数，widget 自身用占位符替代 PlatformView。
class _MapSnapshot {
  CameraPosition? initialCamera;
  TencentMapApiKey? apiKey;
  Set<Polyline> polylines = const {};
  MyLocationStyleOptions? locationStyle;
  MapCreatedCallback? onMapCreated;
  ArgumentCallback<LatLng>? onTap;
  ArgumentCallback<LatLng>? onLongPress;
  ArgumentCallback<CameraPosition>? onCameraMoveStarted;
  ArgumentCallback<CameraPosition>? onCameraMove;
  ArgumentCallback<CameraPosition>? onCameraMoveEnd;
  Set<Factory<OneSequenceGestureRecognizer>> gestureRecognizers = const {};
  int buildCount = 0;
}

class _FakeMapController extends Fake implements TencentMapController {
  CameraUpdate? lastCameraUpdate;
  TencentMapLocation? lastLocation;

  @override
  Future<void> moveCamera(
    CameraUpdate cameraUpdate, {
    bool animated = true,
    int? duration,
  }) async {
    lastCameraUpdate = cameraUpdate;
  }

  @override
  Future<void> updateMyLocation(TencentMapLocation location) async {
    lastLocation = location;
  }
}

class _FakeNavigation extends TencentCyclingNavigation {
  final targets = <LatLng>[];
  @override
  Future<List<CyclingDestination>> search(String keyword, LatLng near) async {
    return [
      CyclingDestination(
        '测试公园',
        '公园路',
        LatLng(near.latitude, near.longitude + 0.002),
      ),
    ];
  }

  @override
  Future<CyclingRoute> route(LatLng from, LatLng to) async {
    targets.add(to);
    return CyclingRoute.fromJson({
      'distance': 200,
      'duration': 2,
      'polyline': [
        from.latitude,
        from.longitude,
        ((to.latitude - from.latitude) * 1e6).round(),
        ((to.longitude - from.longitude) * 1e6).round(),
      ],
      'steps': [
        {
          'instruction': '向东骑行后右转',
          'act_desc': '右转',
          'polyline_idx': [0, 1]
        },
      ],
    });
  }
}

Widget _harness(
  GpsService gps,
  _MapSnapshot snapshot, {
  bool active = true,
  RideSession? trackToNavigate,
  CyclingDestination? destinationToNavigate,
  ValueChanged<NavigationCue?>? onCueChanged,
  TencentCyclingNavigation navigation = const TencentCyclingNavigation(),
}) {
  return MaterialApp(
    home: Scaffold(
      body: SizedBox(
        width: 390,
        height: 320,
        child: ListenableBuilder(
          listenable: gps,
          builder: (_, __) => NavigationMapView(
            gps: gps,
            active: active,
            navigation: navigation,
            trackToNavigate: trackToNavigate,
            destinationToNavigate: destinationToNavigate,
            onCueChanged: onCueChanged,
            mapBuilder: ({
              Key? key,
              required CameraPosition initialCameraPosition,
              required TencentMapApiKey apiKey,
              required Set<Polyline> polylines,
              required MyLocationStyleOptions myLocationStyleOptions,
              required Set<Factory<OneSequenceGestureRecognizer>>
                  gestureRecognizers,
              MapCreatedCallback? onMapCreated,
              ArgumentCallback<LatLng>? onTap,
              ArgumentCallback<LatLng>? onLongPress,
              ArgumentCallback<CameraPosition>? onCameraMoveStarted,
              ArgumentCallback<CameraPosition>? onCameraMove,
              ArgumentCallback<CameraPosition>? onCameraMoveEnd,
              VoidCallback? onMapLoaded,
            }) {
              snapshot.buildCount = snapshot.buildCount + 1;
              snapshot.initialCamera = initialCameraPosition;
              snapshot.apiKey = apiKey;
              snapshot.polylines = polylines;
              snapshot.locationStyle = myLocationStyleOptions;
              snapshot.onMapCreated = onMapCreated;
              snapshot.onTap = onTap;
              snapshot.onLongPress = onLongPress;
              snapshot.onCameraMoveStarted = onCameraMoveStarted;
              snapshot.onCameraMove = onCameraMove;
              snapshot.onCameraMoveEnd = onCameraMoveEnd;
              snapshot.gestureRecognizers = gestureRecognizers;
              return SizedBox(key: key);
            },
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('搜索目的地、预览、导航、偏航、到达和结束', (tester) async {
    final gps = _FakeGps()..setPosition(39.90, 116.40);
    addTearDown(gps.dispose);
    final snapshot = _MapSnapshot();
    final navigation = _FakeNavigation();
    final cues = <NavigationCue?>[];
    await tester.pumpWidget(_harness(
      gps,
      snapshot,
      navigation: navigation,
      onCueChanged: cues.add,
    ));

    final controller = _FakeMapController();
    snapshot.onMapCreated!(controller);
    final initialCameraUpdate = controller.lastCameraUpdate;

    await tester.tap(find.text('搜索目的地，或长按地图选点'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '公园');
    await tester.tap(find.byTooltip('搜索'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试公园'));
    await tester.pumpAndSettle();
    expect(snapshot.polylines.single.id, 'cycling-route');
    expect(find.text('200 米 · 约 2 分钟'), findsOneWidget);
    expect(find.text('测试公园'), findsNothing);
    final map = tester.getRect(find.byType(NavigationMapView));
    final banner = find.byKey(const ValueKey('navigation-guidance-banner'));
    expect(tester.getRect(banner).width, map.width - 16);
    expect(tester.widget<Material>(banner).color!.a, lessThan(1));
    final buttons = tester.getRect(
      find.byKey(const ValueKey('navigation-map-buttons')),
    );
    expect(buttons.right, map.right - 8);
    expect(buttons.bottom, map.bottom - 28);

    expect(controller.lastCameraUpdate, isNot(same(initialCameraUpdate)));

    await tester.tap(find.text('开始导航'));
    await tester.pump();
    expect(find.textContaining('向东骑行'), findsOneWidget);
    final arrow = tester.widget<Icon>(
      find.byKey(const ValueKey('navigation-turn-arrow')),
    );
    expect(arrow.icon, Icons.turn_right);
    expect(arrow.size, 52);
    expect(cues.last?.icon, Icons.turn_right);
    expect(cues.last?.message, matches(RegExp(r'^\d+米$')));
    gps.setPosition(39.902, 116.401);
    await tester.pump();
    expect(find.text('已偏离路线'), findsOneWidget);
    expect(find.text('重新规划'), findsOneWidget);
    expect(navigation.targets, hasLength(1));
    gps.setPosition(39.903, 116.401, heading: 90, speed: 4);
    await tester.pumpAndSettle();
    expect(navigation.targets, hasLength(2));
    expect(navigation.targets.last, navigation.targets.first);
    final camera = controller.lastCameraUpdate!.toJson() as List<dynamic>;
    expect(camera.first, 'newCameraPosition');
    // 朝东（heading=90）时地图上方应朝东：腾讯 SDK 的 bearing 是地图自身
    // 顺时针旋转角，需取 360 - 90 = 270。
    expect(camera[1]['bearing'], 270);
    // 蓝点箭头拿到的方向角是地理航向，不是相机旋转角。
    expect(controller.lastLocation!.bearing, 90);
    await tester.pumpWidget(_harness(
      gps,
      snapshot,
      active: false,
      navigation: navigation,
      onCueChanged: cues.add,
    ));
    gps.setPosition(39.90, 116.402);
    await tester.pump();
    expect(cues.last, isNull);
    await tester.pumpWidget(_harness(gps, snapshot, navigation: navigation));
    await tester.pump();
    expect(find.text('已到达目的地'), findsOneWidget);

    await tester.tap(find.byTooltip('结束导航'));
    await tester.pump();
    expect(snapshot.polylines, isEmpty);
    expect(find.text('搜索目的地，或长按地图选点'), findsOneWidget);
  });

  testWidgets('搜索面板空态显示历史，选择过的地点与关键词会保留', (tester) async {
    final gps = _FakeGps()..setPosition(39.90, 116.40);
    addTearDown(gps.dispose);
    final snapshot = _MapSnapshot();
    final navigation = _FakeNavigation();
    await tester.pumpWidget(_harness(gps, snapshot, navigation: navigation));
    snapshot.onMapCreated!(_FakeMapController());

    final searchBar = find.byKey(const ValueKey('navigation-search-bar'));
    expect(tester.getRect(searchBar).height, greaterThanOrEqualTo(42));

    await tester.tap(searchBar);
    await tester.pumpAndSettle();
    expect(find.text('暂无历史记录'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '公园');
    await tester.tap(find.byTooltip('搜索'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试公园'));
    await tester.pumpAndSettle();
    expect(snapshot.polylines.single.id, 'cycling-route');

    await tester.tap(find.byTooltip('取消路线'));
    await tester.pump();
    await tester.tap(searchBar);
    await tester.pumpAndSettle();
    expect(find.text('历史导航'), findsOneWidget);
    expect(find.text('搜索记录'), findsOneWidget);
    expect(find.text('测试公园'), findsOneWidget);
    expect(find.text('公园'), findsOneWidget);

    await tester.tap(find.text('测试公园'));
    await tester.pumpAndSettle();
    expect(snapshot.polylines.single.id, 'cycling-route');

    await tester.tap(find.byTooltip('取消路线'));
    await tester.pump();
    await tester.tap(searchBar);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除 测试公园'));
    await tester.pumpAndSettle();
    expect(find.text('历史导航'), findsNothing);
    expect(find.text('搜索记录'), findsOneWidget);
  });

  testWidgets('外部位置调起在定位就绪后自动规划并开始导航', (tester) async {
    final gps = _FakeGps();
    addTearDown(gps.dispose);
    final snapshot = _MapSnapshot();
    final navigation = _FakeNavigation();
    const destination = CyclingDestination(
      '微信位置',
      '',
      LatLng(39.91, 116.41),
    );
    await tester.pumpWidget(_harness(
      gps,
      snapshot,
      navigation: navigation,
      destinationToNavigate: destination,
    ));
    await tester.pumpAndSettle();
    // 还没有定位时先不规划，等 GPS 到位。
    expect(navigation.targets, isEmpty);
    expect(snapshot.polylines, isEmpty);

    gps.setPosition(39.90, 116.40);
    await tester.pumpAndSettle();
    expect(snapshot.polylines.single.id, 'cycling-route');
    expect(navigation.targets, hasLength(1));
    expect(navigation.targets.single, same(destination.position));
    expect(find.byTooltip('结束导航'), findsOneWidget);
  });

  testWidgets('长按地图选点可直接导航，取消长按保留现有路线', (tester) async {
    final gps = _FakeGps()..setPosition(39.90, 116.40);
    addTearDown(gps.dispose);
    final navigation = _FakeNavigation();
    final snapshot = _MapSnapshot();
    await tester.pumpWidget(_harness(gps, snapshot, navigation: navigation));
    const point = LatLng(39.90, 116.42);

    // 长按任意地图点直接弹确认并开始导航，不再需要「地图选点」按钮。
    snapshot.onLongPress!(point);
    await tester.pumpAndSettle();
    expect(find.text('导航到这里？'), findsOneWidget);
    await tester.tap(find.text('开始导航'));
    await tester.pumpAndSettle();
    expect(navigation.targets, [point]);
    expect(find.byTooltip('结束导航'), findsOneWidget);
    expect(find.byKey(const ValueKey('navigation-turn-arrow')), findsOneWidget);

    // 导航中再次长按只弹确认；取消后保留当前路线。
    snapshot.onLongPress!(const LatLng(39.91, 116.43));
    await tester.pumpAndSettle();
    expect(find.text('导航到这里？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(navigation.targets, [point]);
    expect(find.byTooltip('结束导航'), findsOneWidget);
  });

  final roadbook = GpxService()
      .parse(
        '<gpx><trk><name>周末路书</name>'
        '<trkseg><trkpt lat="39.90" lon="116.40"/>'
        '<trkpt lat="39.90" lon="116.402"/></trkseg>'
        '<trkseg><trkpt lat="39.90" lon="116.405"/>'
        '<trkpt lat="39.90" lon="116.407"/></trkseg></trk></gpx>',
        includeShortTracks: true,
      )
      .rides
      .single;

  testWidgets('到起点后沿原轨迹骑行，并单独规划段间连接', (tester) async {
    final gps = _FakeGps();
    addTearDown(gps.dispose);
    final snapshot = _MapSnapshot();
    final navigation = _FakeNavigation();
    await tester.pumpWidget(_harness(
      gps,
      snapshot,
      navigation: navigation,
      trackToNavigate: roadbook,
    ));
    await tester.pumpAndSettle();
    expect(navigation.targets, isEmpty);

    gps.setPosition(39.90, 116.397);
    await tester.pumpAndSettle();
    expect(navigation.targets, hasLength(1));
    expect(find.text('前往轨迹起点 · 第 1/2 段'), findsOneWidget);
    expect(
        snapshot.polylines.map((line) => line.id),
        containsAll([
          'recorded-track-0',
          'recorded-track-1',
          'cycling-route',
        ]));
    expect(
        navigation.targets.first,
        snapshot.polylines
            .firstWhere((p) => p.id == 'recorded-track-0')
            .points
            .first);

    await tester.tap(find.text('开始导航'));
    await tester.pumpAndSettle();
    gps.setPosition(39.90, 116.40);
    await tester.pumpAndSettle();
    expect(find.text('沿轨迹骑行 · 第 1/2 段'), findsOneWidget);
    expect(snapshot.polylines.map((line) => line.id),
        isNot(contains('cycling-route')));
    expect(navigation.targets, hasLength(1));

    gps.setPosition(39.902, 116.401);
    await tester.pumpAndSettle();
    expect(find.textContaining('已偏离轨迹'), findsOneWidget);
    expect(find.text('重新规划'), findsNothing);
    gps.setPosition(39.903, 116.401);
    await tester.pumpAndSettle();
    expect(navigation.targets, hasLength(2));
    expect(find.text('返回原轨迹 · 第 1/2 段'), findsOneWidget);
    expect(navigation.targets.last, navigation.targets.first);

    gps.setPosition(39.90, 116.40);
    await tester.pumpAndSettle();
    expect(find.text('沿轨迹骑行 · 第 1/2 段'), findsOneWidget);
    gps.setPosition(39.90, 116.402);
    await tester.pumpAndSettle();
    expect(navigation.targets, hasLength(3));
    expect(find.text('前往下一段起点 · 第 2/2 段'), findsOneWidget);
    gps.setPosition(39.90, 116.405);
    await tester.pumpAndSettle();
    expect(find.text('沿轨迹骑行 · 第 2/2 段'), findsOneWidget);
    gps.setPosition(39.90, 116.407);
    await tester.pumpAndSettle();
    expect(find.text('已完成轨迹'), findsOneWidget);
  });

  testWidgets('已经在起点时直接预览原轨迹', (tester) async {
    final gps = _FakeGps()..setPosition(39.90, 116.40);
    addTearDown(gps.dispose);
    final navigation = _FakeNavigation();
    await tester.pumpWidget(_harness(
      gps,
      _MapSnapshot(),
      navigation: navigation,
      trackToNavigate: roadbook,
    ));
    await tester.pumpAndSettle();
    expect(navigation.targets, isEmpty);
    expect(find.textContaining('当前已在起点附近'), findsOneWidget);
    expect(find.text('开始导航'), findsOneWidget);
  });

  testWidgets('导航中箭头朝上、地图随行进方向旋转，抖动被平滑', (tester) async {
    final gps = _FakeGps()..setPosition(39.90, 116.40);
    addTearDown(gps.dispose);
    final snapshot = _MapSnapshot();
    await tester.pumpWidget(_harness(
      gps,
      snapshot,
      navigation: _FakeNavigation(),
      trackToNavigate: roadbook,
    ));
    await tester.pumpAndSettle();
    final controller = _FakeMapController();
    snapshot.onMapCreated!(controller);
    await tester.tap(find.text('开始导航'));
    await tester.pumpAndSettle();

    gps.setPosition(39.90, 116.4002, heading: 90, speed: 4);
    await tester.pumpAndSettle();
    var camera = controller.lastCameraUpdate!.toJson() as List<dynamic>;
    expect(camera.first, 'newCameraPosition');
    // 朝东：地图顺时针转 270°，屏幕上方朝东，蓝点箭头也朝东 → 屏幕朝上。
    expect(camera[1]['bearing'], closeTo(270, 0.001));
    expect(controller.lastLocation!.bearing, closeTo(90, 0.001));

    // 航向摆动 5° 时先平滑，不立刻把地图转到新角度。
    gps.setPosition(39.90, 116.4004, heading: 95, speed: 4);
    await tester.pumpAndSettle();
    camera = controller.lastCameraUpdate!.toJson() as List<dynamic>;
    expect(camera[1]['bearing'], closeTo(268.25, 0.01));
    expect(controller.lastLocation!.bearing, closeTo(91.75, 0.01));

    // 掉头属于真实转向，直接对齐不拖沓。
    gps.setPosition(39.90, 116.4006, heading: 260, speed: 4);
    await tester.pumpAndSettle();
    camera = controller.lastCameraUpdate!.toJson() as List<dynamic>;
    expect(camera[1]['bearing'], closeTo(100, 0.01));
    expect(controller.lastLocation!.bearing, closeTo(260, 0.01));

    // 退出导航回到正北朝上。
    await tester.tap(find.byTooltip('结束导航'));
    await tester.pumpAndSettle();
    camera = controller.lastCameraUpdate!.toJson() as List<dynamic>;
    expect(camera[1]['bearing'], 0);
  });

  group('NavigationMapState 纯逻辑', () {
    test('GPS 航向换算为腾讯地图相机旋转角', () {
      expect(NavigationMapState.cameraBearingFromHeading(0), 0);
      expect(NavigationMapState.cameraBearingFromHeading(90), 270);
      expect(NavigationMapState.cameraBearingFromHeading(180), 180);
      expect(NavigationMapState.cameraBearingFromHeading(270), 90);
      expect(NavigationMapState.cameraBearingFromHeading(360), 0);
      expect(NavigationMapState.cameraBearingFromHeading(45.5), 314.5);
    });

    test('车头向上视角的相机角与航向换算一致', () {
      expect(NavigationMapState.navigationBearing(0), 0);
      expect(NavigationMapState.navigationBearing(90), 270);
      expect(NavigationMapState.navigationBearing(300), 60);
    });

    test('航向平滑按最短弧插值，跨 0° 不回绕', () {
      // 359° → 2°：从北侧转 3°，不能绕 357°。
      expect(NavigationMapState.smoothHeading(359, 2, factor: 0.5),
          closeTo(0.5, 0.001));
      expect(NavigationMapState.smoothHeading(10, 30, factor: 0.5),
          closeTo(20, 0.001));
      expect(NavigationMapState.smoothHeading(90, 90), closeTo(90, 1e-9));
    });

    test('无定位时相机使用国内默认中心', () {
      final state = NavigationMapState();
      final pos = state.initialCamera(_FakeGps()).target;
      expect(pos.latitude, closeTo(39.9087, 0.0001));
      expect(pos.longitude, closeTo(116.3975, 0.0001));
    });

    test('定位点转换为 GCJ-02 后再交给地图', () {
      final gps = _FakeGps()..setPosition(39.984104, 116.307503);
      final state = NavigationMapState();
      final pos = state.locationOnMap(gps)!;
      // WGS-84 与 GCJ-02 在北京有数百米量级偏移，不能相等。
      expect(pos.latitude, isNot(closeTo(39.984104, 0.0001)));
      expect(pos.longitude, isNot(closeTo(116.307503, 0.0001)));
    });

    test('少于两个轨迹点不生成折线', () {
      final gps = _FakeGps()
        ..setPosition(39.984104, 116.307503)
        ..setTrail([MapPoint(39.984, 116.307, DateTime(2026))]);
      expect(NavigationMapState().polylines(gps), isEmpty);
    });

    test('轨迹生成单条橙色 Polyline 并保留首尾', () {
      final gps = _FakeGps()
        ..setPosition(39.984104, 116.307503)
        ..setTrail([
          MapPoint(39.984, 116.307, DateTime(2026)),
          MapPoint(39.985, 116.308, DateTime(2026)),
          MapPoint(39.986, 116.309, DateTime(2026)),
        ]);
      final lines = NavigationMapState().polylines(gps);
      expect(lines, hasLength(1));
      final line = lines.first;
      expect(line.id, 'ride-trail');
      expect(line.points, hasLength(3));
      expect(line.color, const Color(0xFFF5A623));
    });

    test('长轨迹降采样到上限且保留首尾', () {
      final trail = List<MapPoint>.generate(
        1000,
        (i) =>
            MapPoint(39.98 + i * 0.00001, 116.30 + i * 0.00001, DateTime(2026)),
      );
      final gps = _FakeGps()
        ..setPosition(39.984104, 116.307503)
        ..setTrail(trail);
      final line = NavigationMapState().polylines(gps).first;
      expect(line.points.length, lessThanOrEqualTo(200));
      expect(line.points.first.latitude, isNot(39.984104)); // 已转 GCJ-02
      expect(line.points.length, greaterThan(2));
    });

    test('跟随开启时定位更新移动相机，关闭后不动', () {
      final gps = _FakeGps()..setPosition(39.984104, 116.307503);
      final state = NavigationMapState();
      expect(state.updateFrom(gps), isTrue);
      final first = state.center!;

      state.markUserPanned();
      gps.setPosition(40.0, 117.0);
      expect(state.updateFrom(gps), isFalse);
      expect(state.center, same(first));

      expect(state.recenter(gps), isTrue);
      expect(state.center!.latitude, isNot(first.latitude));
      expect(state.follow, isTrue);
    });

    test('缩放按钮在范围内改变 zoom，越界不变', () {
      final state = NavigationMapState();
      expect(state.changeZoom(1), 17.0);
      for (var i = 0; i < 10; i++) {
        state.changeZoom(1);
      }
      expect(state.zoom, lessThanOrEqualTo(18));
      expect(state.changeZoom(1), isNull);
    });
  });

  group('NavigationMapView widget', () {
    testWidgets('无定位时显示等待定位空态，不构建地图', (tester) async {
      final gps = _FakeGps();
      final snapshot = _MapSnapshot();
      await tester.pumpWidget(_harness(gps, snapshot));
      await tester.pump();

      expect(find.byKey(const ValueKey('nav-map-empty')), findsOneWidget);
      expect(find.text('等待定位…'), findsOneWidget);
      expect(find.byKey(const ValueKey('nav-native-map')), findsNothing);
      expect(snapshot.buildCount, 0);
    });

    testWidgets('有定位时构建原生地图，蓝点图层开启', (tester) async {
      final gps = _FakeGps()..setPosition(39.984104, 116.307503);
      final snapshot = _MapSnapshot();
      await tester.pumpWidget(_harness(gps, snapshot));
      await tester.pump();

      expect(find.byKey(const ValueKey('nav-map-empty')), findsNothing);
      expect(find.byKey(const ValueKey('nav-native-map')), findsOneWidget);
      expect(snapshot.buildCount, greaterThan(0));
      expect(snapshot.initialCamera, isNotNull);
      expect(snapshot.locationStyle!.enabled, isTrue);
      expect(find.bySemanticsLabel('停止跟随当前位置'), findsOneWidget);
    });

    testWidgets('非激活页不挂载地图，省电', (tester) async {
      final gps = _FakeGps()..setPosition(39.984104, 116.307503);
      final snapshot = _MapSnapshot();
      await tester.pumpWidget(_harness(gps, snapshot, active: false));
      await tester.pump();

      expect(find.byKey(const ValueKey('nav-native-map')), findsNothing);
      expect(snapshot.buildCount, 0);
    });

    testWidgets('点击定位按钮回到当前位置并恢复跟随', (tester) async {
      final gps = _FakeGps()..setPosition(39.984104, 116.307503);
      final snapshot = _MapSnapshot();
      await tester.pumpWidget(_harness(gps, snapshot));
      await tester.pump();

      await tester.tap(find.bySemanticsLabel('停止跟随当前位置'));
      await tester.pump();
      expect(find.bySemanticsLabel('回到当前位置'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('回到当前位置'));
      await tester.pump();
      expect(find.bySemanticsLabel('停止跟随当前位置'), findsOneWidget);
    });

    testWidgets('缩放按钮触发地图重建并更新 zoom', (tester) async {
      final gps = _FakeGps()..setPosition(39.984104, 116.307503);
      final snapshot = _MapSnapshot();
      await tester.pumpWidget(_harness(gps, snapshot));
      await tester.pump();
      final before = snapshot.initialCamera!.zoom;

      await tester.tap(find.bySemanticsLabel('放大地图'));
      await tester.pump();

      expect(snapshot.initialCamera!.zoom, greaterThan(before));
    });

    testWidgets('轨迹变化时原生地图收到新的 Polyline', (tester) async {
      final gps = _FakeGps()..setPosition(39.984104, 116.307503);
      final snapshot = _MapSnapshot();
      await tester.pumpWidget(_harness(gps, snapshot));
      await tester.pump();
      expect(snapshot.polylines, isEmpty);

      gps.setTrail([
        MapPoint(39.984, 116.307, DateTime(2026)),
        MapPoint(39.985, 116.308, DateTime(2026)),
      ]);
      await tester.pump();

      expect(snapshot.polylines, hasLength(1));
      expect(snapshot.polylines.first.points, hasLength(2));
    });

    testWidgets('用户拖动地图后相机偏离当前位置，退出跟随', (tester) async {
      final gps = _FakeGps()..setPosition(39.984104, 116.307503);
      final snapshot = _MapSnapshot();
      await tester.pumpWidget(_harness(gps, snapshot));
      await tester.pump();

      expect(find.bySemanticsLabel('停止跟随当前位置'), findsOneWidget);
      // 用户拖动地图，相机中心偏离当前位置，SDK 高频回调 onCameraMove。
      snapshot.onCameraMove!(const CameraPosition(
        target: LatLng(40.0, 117.0),
        zoom: 16,
      ));
      await tester.pump();
      expect(find.bySemanticsLabel('回到当前位置'), findsOneWidget);
    });

    testWidgets('程序化移到当前位置不误判为用户拖动', (tester) async {
      final gps = _FakeGps()..setPosition(39.984104, 116.307503);
      final snapshot = _MapSnapshot();
      await tester.pumpWidget(_harness(gps, snapshot));
      await tester.pump();

      final current = snapshot.initialCamera!.target;
      snapshot.onCameraMove!(CameraPosition(target: current, zoom: 16));
      await tester.pump();
      expect(find.bySemanticsLabel('停止跟随当前位置'), findsOneWidget);
    });
  });
}
