import 'package:bike_computer/main.dart';
import 'package:bike_computer/screens/ride_navigation_screen.dart';
import 'package:geolocator/geolocator.dart';
import 'package:bike_computer/models/assist_mode.dart';
import 'package:bike_computer/models/bike_data.dart';
import 'package:bike_computer/models/ride_record.dart';
import 'package:bike_computer/services/assist_remote_scheduler.dart';
import 'package:bike_computer/services/assist_step_settings.dart';
import 'package:bike_computer/services/ble_service.dart';
import 'package:bike_computer/services/br80_protocol.dart';
import 'package:bike_computer/services/br80_service.dart';
import 'package:bike_computer/services/demo_mode_settings.dart';
import 'package:bike_computer/services/display_mode_settings.dart';
import 'package:bike_computer/services/gps_service.dart';
import 'package:bike_computer/services/gpx_service.dart';
import 'package:bike_computer/services/ride_recorder.dart';
import 'package:bike_computer/services/ride_repository.dart';
import 'package:bike_computer/services/ride_time_service.dart';
import 'package:bike_computer/theme/dashboard_theme.dart';
import 'package:bike_computer/widgets/navigation_map_view.dart';
import 'package:bike_computer/widgets/remote_glyph.dart';
import 'package:bike_computer/widgets/segment_display.dart';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 只替换连接状态，其余只读数据仍用真实 BleService 的默认值。
class _FakeBle extends ChangeNotifier implements BleService {
  _FakeBle(this.delegate, {required this.connected});

  final BleService delegate;
  final bool connected;

  @override
  bool get isConnected => connected;

  @override
  BluetoothDevice? get connectedDevice => null;

  @override
  BikeData get bikeData => delegate.bikeData;

  @override
  BluetoothAdapterState get adapterState => delegate.adapterState;

  @override
  int get assistLevel => delegate.assistLevel;

  @override
  AssistMode get assistMode => delegate.assistMode;

  @override
  bool get assistModeConfirmed => delegate.assistModeConfirmed;

  @override
  String get assistModeStatus => delegate.assistModeStatus;

  @override
  int get assistPercent => delegate.assistPercent;

  @override
  bool get assistPercentConfirmed => delegate.assistPercentConfirmed;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NavigationGps extends GpsService {
  final mapRequests = <bool>[];
  Position? _sample;

  @override
  Position? get lastPosition => _sample;

  @override
  double? get speedKmh => _sample?.speed == null ? null : _sample!.speed * 3.6;

  void sample(int second, double speed) {
    _sample = Position(
      longitude: 121.47,
      latitude: 31.23,
      timestamp: DateTime(2026, 12, 3, 12, 0, second),
      accuracy: 5,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: speed / 3.6,
      speedAccuracy: 0,
    );
    notifyListeners();
  }

  @override
  Future<bool> setMapWatching(bool active) async {
    mapRequests.add(active);
    return true;
  }
}

class _NavigationRideRepository extends RideRepository {
  final ride = GpxService().parse(
    '<gpx><rte><name>导航测试轨迹</name>'
    '<rtept lat="31.23" lon="121.47"/>'
    '<rtept lat="31.231" lon="121.47"/></rte></gpx>',
    includeShortTracks: true,
  ).rides.single;

  @override
  Future<List<RideSession>> listAll() async => [ride];

  @override
  Future<({int count, double distanceKm, double ascentM})> totals() async =>
      (count: 1, distanceKm: ride.distanceKm, ascentM: ride.ascentM);
}

Widget _app(BleService ble,
        {Br80Service? remote, DemoModeSettings? demo, RideTimeService? rideTime,
        GpsService? gps, RideRepository? repository}) =>
    MultiProvider(
      providers: [
        ChangeNotifierProvider<BleService>.value(value: ble),
        if (remote != null)
          ChangeNotifierProvider<Br80Service>.value(value: remote)
        else
          ChangeNotifierProvider<Br80Service>(
              create: (_) => Br80Service(onAssistStep: (direction) async {})),
        ChangeNotifierProvider<AssistRemoteScheduler>(
            create: (_) => AssistRemoteScheduler(
                ble: ble, stepOf: () => 5, onResult: (_) {})),
        ChangeNotifierProvider<GpsService>.value(value: gps ?? GpsService()),
        ChangeNotifierProvider<AssistStepSettings>(
            create: (_) => AssistStepSettings()),
        if (demo != null)
          ChangeNotifierProvider<DemoModeSettings>.value(value: demo)
        else
          ChangeNotifierProvider<DemoModeSettings>(
              create: (_) => DemoModeSettings()),
        if (rideTime != null)
          ChangeNotifierProvider<RideTimeService>.value(value: rideTime)
        else
          ChangeNotifierProvider<RideTimeService>(
              create: (ctx) =>
                  RideTimeService.fromServices(ble, ctx.read<GpsService>())),
        ChangeNotifierProvider<DisplayModeSettings>(
            create: (_) => DisplayModeSettings()),
        Provider<RideRepository>(create: (_) => repository ?? RideRepository()),
        ChangeNotifierProvider<RideRecorder>(
            create: (ctx) => RideRecorder(ctx.read<RideRepository>())),
      ],
      child: const BikeComputerApp(),
    );

/// 状态栏里闪控图标的绘制颜色（新设计稿为纯色双态，无独立 LED 点）。
Color _remoteGlyphColor(WidgetTester tester) {
  final paint = tester.widget<CustomPaint>(find.descendant(
      of: find.byKey(const ValueKey('remote-glyph')),
      matching: find.byType(CustomPaint)));
  return (paint.painter! as RemoteGlyphPainter).color;
}

/// 状态栏里的骑行时间（数码管）。
SegmentClock _appBarClock(WidgetTester tester) => tester
    .widget<SegmentClock>(find.byKey(const ValueKey('appbar-ride-time')));

void main() {
  testWidgets('导航页显示速度，只在开始导航后连续检测到移动时记录一次', (tester) async {
    final gps = _NavigationGps();
    addTearDown(gps.dispose);
    final recorder = RideRecorder(RideRepository());
    addTearDown(recorder.dispose);
    final ble = _FakeBle(BleService(), connected: false);
    addTearDown(ble.dispose);
    var starts = 0;
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<GpsService>.value(value: gps),
        ChangeNotifierProvider<BleService>.value(value: ble),
        ChangeNotifierProvider<RideRecorder>.value(value: recorder),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: RideNavigationScreen(
            active: true,
            onStartRide: () async { starts++; },
            mapBuilder: ({
              key,
              required initialCameraPosition,
              required apiKey,
              required polylines,
              required myLocationStyleOptions,
              required gestureRecognizers,
              onMapCreated,
              onTap,
              onLongPress,
              onCameraMoveStarted,
              onCameraMove,
              onCameraMoveEnd,
              onMapLoaded,
            }) => const SizedBox.expand(),
          ),
        ),
      ),
    ));

    gps.sample(0, 12);
    await tester.pump();
    expect(find.byKey(const ValueKey('navigation-speed')), findsNothing,
        reason: '没有导航也没有骑行时，左下角不显示速度浮窗');
    gps.sample(1, 12);
    expect(starts, 0);

    final map = tester.widget<NavigationMapView>(find.byType(NavigationMapView));
    map.onGuidanceChanged!(true);
    await tester.pump();
    final speed = tester.widget<Text>(find.byKey(const ValueKey('navigation-speed')));
    expect(speed.textSpan?.toPlainText(), '12 km/h');
    gps.sample(2, 12);
    gps.sample(2, 12);
    expect(starts, 0);
    gps.sample(3, 0);
    gps.sample(4, 12);
    expect(starts, 0);
    gps.sample(5, 12);
    gps.sample(6, 12);
    expect(starts, 1);

    map.onGuidanceChanged!(true);
    map.onGuidanceChanged!(false);
    await tester.pump();
    expect(find.byKey(const ValueKey('navigation-speed')), findsNothing,
        reason: '退出导航且没有在骑行时重新隐藏');
    gps.sample(7, 12);
    gps.sample(8, 12);
    expect(starts, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('底部导航页独立于码表，进出时分别开始和停止地图定位', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gps = _NavigationGps();
    addTearDown(gps.dispose);
    await tester.pumpWidget(_app(_FakeBle(BleService(), connected: false), gps: gps));
    await tester.pumpAndSettle();

    expect(find.byType(NavigationDestination), findsNWidgets(4));
    expect(find.byType(NavigationMapView), findsNothing);
    expect(gps.mapRequests, isEmpty);
    await tester.tap(find.text('导航'));
    await tester.pumpAndSettle();

    expect(find.text('骑行导航'), findsOneWidget);
    expect(find.byTooltip('骑行历史与 GPX 路书'), findsOneWidget);
    expect(find.byKey(const ValueKey('nav-map-empty')), findsOneWidget);
    expect(find.byKey(const ValueKey('speed-gauge-page')), findsNothing);
    final navigationState = tester.state(find.byType(NavigationMapView));
    expect(gps.mapRequests, [true]);

    await tester.tap(find.text('码表'));
    await tester.pumpAndSettle();
    expect(find.byType(NavigationMapView), findsNothing);
    expect(find.byKey(const ValueKey('speed-gauge-page')), findsOneWidget);
    expect(gps.mapRequests, [true, false]);

    await tester.tap(find.text('导航'));
    await tester.pumpAndSettle();
    expect(tester.state(find.byType(NavigationMapView)), same(navigationState));
    expect(gps.mapRequests, [true, false, true]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('码表显示转向悬浮提示，点击返回导航', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gps = _NavigationGps();
    addTearDown(gps.dispose);
    await tester.pumpWidget(_app(_FakeBle(BleService(), connected: false), gps: gps));
    await tester.pumpAndSettle();
    final card = find.byKey(const ValueKey('dashboard-navigation-cue'));
    expect(card, findsNothing);
    final gauge = find.byKey(const ValueKey('speed-gauge-page'));
    final initialGaugeRect = tester.getRect(gauge);

    await tester.tap(find.text('导航'));
    await tester.pumpAndSettle();
    final map = tester.widget<NavigationMapView>(find.byType(NavigationMapView));
    map.onGuidanceChanged!(true);
    map.onCueChanged!((icon: Icons.turn_right, message: '94米'));
    await tester.tap(find.text('码表'));
    await tester.pumpAndSettle();

    // 导航中切到码表页仍继续观察定位；重复的相同请求会被去重，只保留一次。
    expect(gps.mapRequests, [true]);
    expect(find.descendant(of: card, matching: find.byIcon(Icons.turn_right)), findsOneWidget);
    expect(find.text('94米'), findsOneWidget);
    expect(tester.getRect(gauge), initialGaugeRect);
    expect(tester.getRect(card).top, tester.getRect(gauge).top);
    final arrow = find.descendant(of: card, matching: find.byIcon(Icons.turn_right));
    expect(tester.widget<Icon>(arrow).size, 32);
    final label = find.byKey(const ValueKey('dashboard-navigation-label'));
    expect(tester.getRect(label).top, tester.getRect(card).top);
    expect(tester.getRect(arrow).right, lessThan(tester.getRect(find.text('94米')).left));
    final number = find.byKey(const ValueKey('speed-number-page'));
    final numberRect = tester.getRect(number);
    map.onCueChanged!(null);
    await tester.pump();
    expect(tester.getRect(number), numberRect);
    map.onCueChanged!((icon: Icons.turn_right, message: '94米'));
    await tester.pump();
    expect(tester.getSize(card).width, lessThanOrEqualTo(168));
    await tester.tap(card);
    await tester.pumpAndSettle();
    expect(find.text('骑行导航'), findsOneWidget);

    map.onGuidanceChanged!(false);
    map.onCueChanged!(null);
    await tester.tap(find.text('码表'));
    await tester.pumpAndSettle();
    expect(card, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('从首页历史选择轨迹后切换到独立导航页', (tester) async {
    final gps = _NavigationGps();
    addTearDown(gps.dispose);
    final repository = _NavigationRideRepository();
    await tester.pumpWidget(_app(
      _FakeBle(BleService(), connected: false),
      gps: gps,
      repository: repository,
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('骑行历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('ride-card-${repository.ride.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('navigate-track-button')));
    await tester.pumpAndSettle();
    expect(find.text('骑行导航'), findsOneWidget);
    expect(find.byKey(const ValueKey('nav-map-empty')), findsOneWidget);
    expect(gps.mapRequests, [true]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('连接控制器时信号变绿、蓝牙图标统一蓝色，且不显示状态标签', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final delegate = BleService();
    delegate.bikeData.rssi = -62;
    final ble = _FakeBle(delegate, connected: true);
    await tester.pumpWidget(_app(ble));
    await tester.pump();

    expect(find.text('已连接'), findsNothing);
    expect(find.text('未连接'), findsNothing);
    // 连接设备的名称标签已去掉。
    expect(find.text('未连接设备'), findsNothing);
    expect(find.text('蓝牙设备'), findsNothing);

    final appBar = find.byType(AppBar);
    // 连接成功时蓝牙图标换成 bluetooth_connected。
    final bluetooth = tester.widget<Icon>(find.descendant(
        of: appBar, matching: find.byIcon(Icons.bluetooth_connected)));
    expect(bluetooth.color, DashColors.sourceBluetooth);
    expect(
        find.descendant(of: appBar, matching: find.byIcon(Icons.bluetooth)),
        findsNothing);
    // 信号图标紧挨蓝牙图标，连接时转绿；dBm 数值已删除。
    final signal = tester.widget<Icon>(
        find.descendant(
            of: appBar, matching: find.byIcon(Icons.signal_cellular_alt)));
    expect(signal.color, DashColors.green);
    expect(find.textContaining('dBm'), findsNothing);
    // 右上角没有实际功能的电源按钮已移除。
    expect(find.byIcon(Icons.power_settings_new), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('未连接时状态图标保持灰色，同样不显示状态标签', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final delegate = BleService();
    final ble = _FakeBle(delegate, connected: false);
    await tester.pumpWidget(_app(ble));
    await tester.pump();

    expect(find.text('已连接'), findsNothing);
    expect(find.text('未连接'), findsNothing);
    // 未连接时也不再显示设备名称标签。
    expect(find.text('未连接设备'), findsNothing);
    expect(find.text('蓝牙设备'), findsNothing);

    final appBar = find.byType(AppBar);
    final bluetooth = tester.widget<Icon>(
        find.descendant(of: appBar, matching: find.byIcon(Icons.bluetooth)));
    // 未连接用普通蓝牙图标，颜色与信号图标一样置灰。
    expect(bluetooth.color, DashColors.muted);
    expect(
        find.descendant(
            of: appBar, matching: find.byIcon(Icons.bluetooth_connected)),
        findsNothing);
    final signal = tester.widget<Icon>(
        find.descendant(
            of: appBar, matching: find.byIcon(Icons.signal_cellular_alt)));
    expect(signal.color, DashColors.muted);
    expect(find.textContaining('dBm'), findsNothing);
    expect(find.byIcon(Icons.power_settings_new), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('状态栏显示骑行时间数码管，字号比首页那一行小一号',
      (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ble = _FakeBle(BleService(), connected: true);
    await tester.pumpWidget(_app(ble));
    await tester.pump();

    final clock = _appBarClock(tester);
    expect(clock.text, '00:00');
    expect(clock.height, 18, reason: '状态栏里的骑行时间比首页小一号');
    expect(find.byIcon(Icons.timer_outlined), findsOneWidget);
    // 首页不再重复显示骑行时间。
    expect(find.byKey(const ValueKey('ride-time')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('计时服务按速度启停，状态栏骑行时间随之更新', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var speed = 20.0;
    final rideTime =
        RideTimeService(isConnected: () => false, speedKmh: () => speed);
    final ble = _FakeBle(BleService(), connected: true);
    await tester.pumpWidget(_app(ble, rideTime: rideTime));
    await tester.pump();
    expect(_appBarClock(tester).text, '00:00');

    final t0 = DateTime(2026, 11, 16, 10);
    rideTime.tick(t0);
    rideTime.tick(t0.add(const Duration(seconds: 1)));
    await tester.pump();
    expect(_appBarClock(tester).colonLit, isTrue);
    rideTime.tick(t0.add(const Duration(seconds: 2)));
    await tester.pump();
    expect(_appBarClock(tester).text, '00:02');
    expect(_appBarClock(tester).colonLit, isFalse);
    for (var i = 3; i <= 66; i++) {
      rideTime.tick(t0.add(Duration(seconds: i)));
    }
    await tester.pump();
    expect(_appBarClock(tester).text, '01:06');
    expect(_appBarClock(tester).colonLit, isFalse);

    // 速度归零后自动暂停
    speed = 0;
    for (var i = 67; i <= 130; i++) {
      rideTime.tick(t0.add(Duration(seconds: i)));
    }
    await tester.pump();
    expect(_appBarClock(tester).text, '01:06');
    expect(_appBarClock(tester).colonLit, isTrue);

    rideTime.dispose();
  });

  testWidgets('演示模式下状态栏显示绿色连接信号，但蓝牙图标按未连接置灰', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final demo = DemoModeSettings();
    await demo.setEnabled(true);
    final ble = _FakeBle(BleService(), connected: false);
    await tester.pumpWidget(_app(ble, demo: demo));
    await tester.pump();

    // 设备名称标签已去掉，演示态也不再显示「演示设备」。
    expect(find.text('演示设备'), findsNothing);
    expect(find.text('未连接设备'), findsNothing);
    final appBar = find.byType(AppBar);
    // 设备实际未连接：蓝牙图标保持普通形态并置灰，避免误以为已连接。
    final bluetooth = tester.widget<Icon>(find.descendant(
        of: appBar, matching: find.byIcon(Icons.bluetooth)));
    expect(bluetooth.color, DashColors.muted);
    expect(
        find.descendant(
            of: appBar, matching: find.byIcon(Icons.bluetooth_connected)),
        findsNothing);
    final signal = tester.widget<Icon>(find.byIcon(Icons.signal_cellular_alt));
    expect(signal.color, DashColors.green, reason: '演示模式也显示连接信号');
    // 演示时显示固定的演示时长。
    expect(_appBarClock(tester).text, '01:24');
    expect(tester.takeException(), isNull);
  });

  testWidgets('闪控连接状态灯显示在状态栏', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ble = _FakeBle(BleService(), connected: true);
    await tester.pumpWidget(_app(ble));
    await tester.pump();
    expect(_remoteGlyphColor(tester), RemoteGlyph.disconnectedColor);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(_app(ble,
        remote: _FakeRemote(connected: true)));
    await tester.pump();
    expect(_remoteGlyphColor(tester), RemoteGlyph.connectedColor);
    expect(tester.takeException(), isNull);
  });

  testWidgets('闪控图标靠状态栏左侧，排在骑行时间与设置按钮之前', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ble = _FakeBle(BleService(), connected: false);
    await tester.pumpWidget(_app(ble));
    await tester.pump();

    final appBar = find.byType(AppBar);
    final bluetooth = find.descendant(
        of: appBar, matching: find.byIcon(Icons.bluetooth));
    final glyph = find.byKey(const ValueKey('remote-glyph'));
    final clock = find.byKey(const ValueKey('appbar-ride-time'));
    final settings = find.descendant(
        of: appBar, matching: find.byIcon(Icons.settings_outlined));
    expect(bluetooth, findsOneWidget);
    expect(glyph, findsOneWidget);
    expect(clock, findsOneWidget);
    expect(settings, findsOneWidget);
    expect(tester.getCenter(bluetooth).dx, lessThan(tester.getCenter(glyph).dx));
    expect(tester.getCenter(glyph).dx, lessThan(tester.getCenter(clock).dx));
    expect(tester.getCenter(clock).dx, lessThan(tester.getCenter(settings).dx));
    expect(tester.takeException(), isNull);
  });
}

/// 只控制连接状态的闪控服务。
class _FakeRemote extends ChangeNotifier implements Br80Service {
  _FakeRemote({required this.connected});

  final bool connected;

  @override
  bool get isConnected => connected;

  @override
  String? get message => null;

  @override
  Br80KeyEvent? get lastPressedKey => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
