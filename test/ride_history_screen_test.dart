import 'dart:io';
import 'dart:ui' as ui;

import 'package:bike_computer/models/ride_record.dart';
import 'package:bike_computer/screens/ride_history_screen.dart';
import 'package:bike_computer/services/gpx_file_picker.dart';
import 'package:bike_computer/services/coordinate_transform.dart';
import 'package:bike_computer/services/ride_backup.dart';
import 'package:bike_computer/services/ride_backup_file_picker.dart';
import 'package:bike_computer/services/ride_repository.dart';
import 'package:bike_computer/theme/dashboard_theme.dart';
import 'package:bike_computer/widgets/speed_elevation_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tencent_map/flutter_tencent_map.dart';
import 'package:flutter_test/flutter_test.dart';

/// 记录传给原生地图的参数，并渲染成普通 widget 避免创建 PlatformView。
class _MapCall {
  _MapCall({
    required this.camera,
    required this.polylines,
    required this.markers,
    this.onCameraMoveEnd,
    this.onMapCreated,
  });

  final CameraPosition camera;
  final Set<Polyline> polylines;
  final Set<Marker> markers;
  void Function(CameraPosition)? onCameraMoveEnd;
  MapCreatedCallback? onMapCreated;
}

final List<_MapCall> _mapCalls = <_MapCall>[];

Widget _stubMapBuilder({
  Key? key,
  required CameraPosition initialCameraPosition,
  required TencentMapApiKey apiKey,
  required Set<Polyline> polylines,
  required Set<Marker> markers,
  void Function(CameraPosition)? onCameraMoveEnd,
  MapCreatedCallback? onMapCreated,
}) {
  _mapCalls.add(_MapCall(
    camera: initialCameraPosition,
    polylines: polylines,
    markers: markers,
    onCameraMoveEnd: onCameraMoveEnd,
    onMapCreated: onMapCreated,
  ));
  return SizedBox.expand(key: key);
}

/// 纯内存仓库，避免测试里的文件 IO（那会让 pump 卡住）。
class _FakeRepo extends RideRepository {
  _FakeRepo(RideSession ride, {List<RideSession>? rides})
      : ride = ride,
        rides = rides ?? [ride];

  final RideSession ride;
  final List<RideSession> rides;
  final Set<String> deletedIds = <String>{};
  bool get deleted => deletedIds.isNotEmpty;

  List<RideSession> get visible =>
      rides.where((r) => !deletedIds.contains(r.id)).toList();

  @override
  Future<List<RideSession>> listAll() async => visible;

  @override
  Future<({int count, double distanceKm, double ascentM})> totals() async {
    final items = visible;
    return (
      count: items.length,
      distanceKm: items.fold(0.0, (sum, r) => sum + r.distanceKm),
      ascentM: items.fold(0.0, (sum, r) => sum + r.ascentM),
    );
  }

  @override
  Future<void> delete(String id) async {
    deletedIds.add(id);
  }

  @override
  Future<File> save(RideSession session) async {
    saved.add(session);
    rides.add(session);
    return File('unused.json');
  }

  final List<RideSession> saved = [];
}

class _FakePicker implements GpxFilePicker {
  _FakePicker({this.picked});

  final GpxPickedFile? picked;
  String? savedName;
  String? savedContent;

  @override
  Future<GpxPickedFile?> pickGpx() async => picked;

  @override
  Future<bool> saveGpx(String suggestedName, String content) async {
    savedName = suggestedName;
    savedContent = content;
    return true;
  }
}

class _FakeBackupPicker implements RideBackupFilePicker {
  _FakeBackupPicker({this.picked});

  final RideBackupPickedFile? picked;
  String? savedName;
  String? savedContent;

  @override
  Future<RideBackupPickedFile?> pickBackup() async => picked;

  @override
  Future<bool> saveBackup(String suggestedName, String content) async {
    savedName = suggestedName;
    savedContent = content;
    return true;
  }
}

/// 12 个点、约 1.1km 的有效 GPX，供导入 UI 测试使用。
String _validGpx() {
  final points = List.generate(
    12,
    (i) =>
        '<trkpt lat="${(31.23 + i * 0.0009).toStringAsFixed(6)}" lon="121.47">'
        '<ele>10</ele>'
        '<time>2026-11-25T08:00:${(i * 6).toString().padLeft(2, '0')}Z</time>'
        '</trkpt>',
  ).join();
  return '<gpx version="1.1" creator="test"><trk><name>导入的骑行</name>'
      '<trkseg>$points</trkseg></trk></gpx>';
}

RideSession _ride() => RideSession(
      id: 'r1',
      startTime: DateTime(2026, 11, 21, 17, 14),
      endTime: DateTime(2026, 11, 21, 18, 14),
      movingSeconds: 1938,
      distanceKm: 12.68,
      avgSpeedKmh: 23.5,
      maxSpeedKmh: 38.2,
      ascentM: 186,
      descentM: 180,
      calories: 428,
      name: '午后骑行',
      points: [
        RidePoint(
            lat: 31.23,
            lon: 121.47,
            alt: 12,
            t: DateTime(2026, 11, 21, 17, 14)),
        RidePoint(
            lat: 31.24,
            lon: 121.48,
            alt: 30,
            t: DateTime(2026, 11, 21, 17, 15),
            speedKmh: 22),
      ],
    );

RideSession _secondRide() => RideSession(
      id: 'r2',
      startTime: DateTime(2026, 11, 22, 8, 0),
      endTime: DateTime(2026, 11, 22, 9, 0),
      movingSeconds: 1200,
      distanceKm: 5.4,
      avgSpeedKmh: 16.2,
      maxSpeedKmh: 30,
      ascentM: 60,
      descentM: 58,
      calories: 180,
      name: '晨骑',
      points: [
        RidePoint(
            lat: 31.3,
            lon: 121.5,
            alt: 5,
            t: DateTime(2026, 11, 22, 8, 0)),
        RidePoint(
            lat: 31.31,
            lon: 121.51,
            alt: 15,
            t: DateTime(2026, 11, 22, 8, 10),
            speedKmh: 16),
      ],
    );

void main() {
  testWidgets('历史骑行详情返回选中的导航轨迹', (tester) async {
    final ride = _ride();
    RideSession? selected;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) => Scaffold(
        body: TextButton(
          child: const Text('打开历史'),
          onPressed: () async {
            selected = await Navigator.of(context).push<RideSession>(
              MaterialPageRoute(
                builder: (_) => RideHistoryScreen(
                  repository: _FakeRepo(ride),
                  enableNavigation: true,
                ),
              ),
            );
          },
        ),
      )),
    ));
    await tester.tap(find.text('打开历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ride-card-r1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('navigate-track-button')));
    await tester.pumpAndSettle();
    expect(selected, same(ride));
    expect(find.text('打开历史'), findsOneWidget);
  });

  testWidgets('短 GPX 可直接导航且无需写入骑行历史', (tester) async {
    final repo = _FakeRepo(_ride());
    final picker = _FakePicker(picked: const GpxPickedFile(
      name: 'short.gpx',
      content: '<gpx><rte><rtept lat="31.23" lon="121.47"/>'
          '<rtept lat="31.231" lon="121.47"/></rte></gpx>',
    ));
    RideSession? selected;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) {
      return Scaffold(body: TextButton(
        onPressed: () async {
          selected = await Navigator.of(context).push<RideSession>(
            MaterialPageRoute(builder: (_) => RideHistoryScreen(
              repository: repo,
              gpxPicker: picker,
              enableNavigation: true,
            )),
          );
        },
        child: const Text('打开历史'),
      ));
    })));
    await tester.tap(find.text('打开历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('导入 GPX'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('导航路书'));
    await tester.pumpAndSettle();
    expect(selected?.points, hasLength(2));
    expect(repo.saved, isEmpty);
  });

  testWidgets('历史列表数值与单位使用不同字体，数字完整不截断', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: RideHistoryScreen(repository: _FakeRepo(_ride())),
    ));
    await tester.pump();

    // 纯数值用 DSEG7 显示，单位用普通字体放在标签行，避免数字字体渲染字母变形。
    expect(find.text('12.68'), findsOneWidget);
    expect(find.text('km'), findsOneWidget);
    // 186 同时出现在汇总条（总爬升）与列表卡片，共两处。
    expect(find.text('186'), findsNWidgets(2));
    expect(find.text('m'), findsOneWidget);
    expect(find.text('23.5'), findsOneWidget);
    // 不再有把单位混进数字字体的整串。
    expect(find.text('12.68 km'), findsNothing);
    expect(find.text('186 m'), findsNothing);

    // 数字字体与单位字体确实不同族。
    final numberStyle = tester.widget<Text>(find.text('12.68')).style!;
    final unitStyle = tester.widget<Text>(find.text('km')).style!;
    expect(numberStyle.fontFamily, DashFonts.segClassic);
    expect(unitStyle.fontFamily, isNot(DashFonts.segClassic));

    expect(tester.takeException(), isNull);
  });

  testWidgets('历史卡片四列的数值、单位、标签分别同高对齐', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: RideHistoryScreen(repository: _FakeRepo(_ride())),
    ));
    await tester.pump();

    // 时长/均速没有单位，不能让它们的标签比距离/爬升高一行。
    final labels = ['距离', '时长', '均速', '爬升']
        .map((text) => tester.getCenter(find.text(text)).dy)
        .toList();
    for (final dy in labels.skip(1)) {
      expect(dy, closeTo(labels.first, 0.5), reason: '四个标签必须在同一水平线');
    }

    final values = [
      tester.getCenter(find.text('12.68')).dy,
      tester.getCenter(find.text(_ride().durationLabel)).dy,
      tester.getCenter(find.text('23.5')).dy,
      tester.getCenter(find.text('186').last).dy,
    ];
    for (final dy in values.skip(1)) {
      expect(dy, closeTo(values.first, 0.5), reason: '四个数值必须在同一水平线');
    }

    expect(tester.getCenter(find.text('km')).dy,
        closeTo(tester.getCenter(find.text('m')).dy, 0.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史卡片保持紧凑：日期与标题同行、单位为标签后缀', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: RideHistoryScreen(repository: _FakeRepo(_ride())),
    ));
    await tester.pump();

    // 日期已并入标题行，不再单独占一行；卡片整体高度控制在紧凑范围。
    final title = tester.getCenter(find.text('午后骑行'));
    final date = tester.getCenter(find.text('11/21 17:14'));
    expect(date.dy, closeTo(title.dy, 2), reason: '日期应与标题在同一行');

    final cardHeight =
        tester.getSize(find.byKey(const ValueKey('ride-card-r1'))).height;
    expect(cardHeight, lessThan(88), reason: '单张卡片不应超过 88 逻辑像素');

    // 单位仍与普通标签共用一行，不额外占用数值行的高度。
    expect(find.text('km'), findsOneWidget);
    expect(tester.getCenter(find.text('km')).dy,
        closeTo(tester.getCenter(find.text('距离')).dy, 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('骑行数据卡片默认贴住地图，向上拖动展开', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(MaterialApp(
      home: RideDetailScreen(
        ride: _ride(),
        mapBuilder: _stubMapBuilder,
      ),
    ));

    final map = find.byKey(const ValueKey('ride-track-map'));
    final sheet = find.byKey(const ValueKey('ride-detail-sheet'));
    final scroll = find.byKey(const ValueKey('ride-detail-scroll'));
    final chart = find.byType(SpeedElevationChart);
    expect(tester.getSize(map), const Size(390, 844));
    expect(tester.getSize(sheet).height, closeTo(844 * 0.53, 0.1));
    expect(find.byKey(const ValueKey('ride-sdk-map')), findsOneWidget);
    expect(find.text('午后骑行').hitTestable(), findsOneWidget);
    expect(find.text('12.68 km').hitTestable(), findsOneWidget);
    expect(chart.hitTestable(), findsNothing);

    await tester.drag(scroll, const Offset(0, -330));
    await tester.pumpAndSettle();

    expect(tester.getSize(sheet).height, greaterThan(700));
    expect(chart.hitTestable(), findsOneWidget);
    expect(tester.getSize(map), const Size(390, 844));
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情页把轨迹交给原生地图：相机按范围取景，起终点各一个标记',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(480, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    _mapCalls.clear();

    await tester.pumpWidget(MaterialApp(
      home: RideDetailScreen(
        ride: _ride(),
        mapBuilder: _stubMapBuilder,
      ),
    ));
    await tester.pumpAndSettle();

    final call = _mapCalls.single;
    // 两个点跨 0.01° 经纬度，视野应落在 14~17 级之间（整条轨迹在画面内）。
    expect(call.camera.zoom, inInclusiveRange(13, 17));
    // 中心取轨迹包围盒中点并转成 GCJ-02（腾讯底图坐标系）。
    final expectedCenter = wgs84ToGcj02(31.235, 121.475);
    expect(call.camera.target.latitude, closeTo(expectedCenter.lat, 1e-9));
    expect(call.camera.target.longitude, closeTo(expectedCenter.lon, 1e-9));
    expect(expectedCenter.lat, isNot(closeTo(31.235, 1e-6)),
        reason: '必须做过 WGS-84 → GCJ-02 偏移，否则会与底图错位');
    expect(call.polylines, hasLength(1));
    expect(call.polylines.first.points, hasLength(2));
    expect(call.markers, hasLength(2), reason: '起点与终点各一个标记');
    expect(find.byKey(const ValueKey('ride-sdk-map')), findsOneWidget);
    expect(find.byKey(const ValueKey('ride-track-grid')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情页在轨迹上叠加公里标记', (tester) async {
    await tester.binding.setSurfaceSize(const Size(480, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    _mapCalls.clear();
    final start = DateTime(2026, 12, 6, 15);
    final longRide = RideSession(
      id: 'long',
      startTime: start,
      endTime: start.add(const Duration(hours: 1)),
      movingSeconds: 3600,
      distanceKm: 6.6,
      avgSpeedKmh: 6.6,
      maxSpeedKmh: 30,
      ascentM: 60,
      descentM: 59,
      calories: 300,
      name: '长骑行',
      points: [
        RidePoint(lat: 31.23, lon: 121.47, alt: 10, t: start),
        for (var i = 1; i <= 60; i++)
          RidePoint(
            lat: 31.23 + i * 0.001,
            lon: 121.47,
            alt: 10,
            t: start.add(Duration(seconds: i * 5)),
          ),
      ],
    );

    await tester.pumpWidget(MaterialApp(
      home: RideDetailScreen(
        ride: longRide,
        mapBuilder: _stubMapBuilder,
      ),
    ));
    await tester.pumpAndSettle();

    final call = _mapCalls.last;
    expect(
      call.markers.map((m) => m.id),
      containsAll(['ride-km-2', 'ride-km-4', 'ride-km-6']),
    );

    // 放大后地图回调按新视野重排里程碑，1km 一个标签。
    call.onCameraMoveEnd!(
      const CameraPosition(target: LatLng(31.23, 121.47), zoom: 15),
    );
    await tester.pumpAndSettle();
    expect(
      _mapCalls.last.markers.map((m) => m.id),
      containsAll(['ride-km-1', 'ride-km-3', 'ride-km-5']),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('网格轨迹不再显示非导航地图说明文字', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(MaterialApp(
      home: RideDetailScreen(
        ride: _ride(),
        mapBuilder: _stubMapBuilder,
      ),
    ));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('map-layer-toggle')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('ride-track-grid')), findsOneWidget);
    expect(find.text('简略网格轨迹 · 非导航地图'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('地图只铺满可见区域，图层按钮仍在右上角', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(MaterialApp(
      home: RideDetailScreen(
        ride: _ride(),
        mapBuilder: _stubMapBuilder,
      ),
    ));
    await tester.pumpAndSettle();

    final map = find.byKey(const ValueKey('ride-sdk-map'));
    expect(map, findsOneWidget);
    // 详情面板盖住下半屏，地图只渲染露出来的那部分，轨迹不会被压住。
    expect(tester.getSize(map).height, closeTo(844 * 0.47, 1));

    final toggle =
        tester.getCenter(find.byKey(const ValueKey('map-layer-toggle')));
    expect(toggle.dx, greaterThan(280), reason: '切换按钮仍在右上角');
    expect(toggle.dy, lessThan(100));
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情面板下拉后吸附到底部档，落位后地图才按新视野重新取景',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    _mapCalls.clear();

    // 竖向轨迹：视口高度才是缩放瓶颈，地图变大后相机才需要放大。
    final ride = RideSession(
      id: 'tall',
      startTime: DateTime(2026, 12, 8, 9),
      endTime: DateTime(2026, 12, 8, 10),
      movingSeconds: 3600,
      distanceKm: 12.0,
      avgSpeedKmh: 12,
      maxSpeedKmh: 20,
      ascentM: 100,
      descentM: 100,
      calories: 300,
      name: '纵向骑行',
      points: [
        RidePoint(
            lat: 31.00,
            lon: 121.4700,
            alt: 10,
            t: DateTime(2026, 12, 8, 9)),
        RidePoint(
            lat: 31.10,
            lon: 121.4750,
            alt: 20,
            t: DateTime(2026, 12, 8, 9, 30)),
      ],
    );

    await tester.pumpWidget(MaterialApp(
      home: RideDetailScreen(
        ride: ride,
        mapBuilder: _stubMapBuilder,
      ),
    ));
    await tester.pumpAndSettle();

    final map = find.byKey(const ValueKey('ride-sdk-map'));
    final scroll = find.byKey(const ValueKey('ride-detail-scroll'));

    final restHeight = tester.getSize(map).height;
    expect(restHeight, closeTo(844 * 0.47, 1), reason: '静止时地图露出 47%');
    final restZoom = _mapCalls.last.camera.zoom;
    expect(_mapCalls.last.onMapCreated, isNotNull,
        reason: '原生地图建好后才有控制器重新取景');

    // 抓住数据卡片往下拖：拖动过程中相机保持不动，画面不会抖。
    await tester.drag(scroll, const Offset(0, 200));
    await tester.pump();
    expect(tester.getSize(map).height, greaterThan(restHeight),
        reason: '拖动过程中地图可见高度实时变化');
    expect(_mapCalls.last.camera.zoom, restZoom,
        reason: '拖动过程中不应重新取景，相机动了就会抖');

    // 松手后面板吸附到最下面一档（地图露出最多）。
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    final grown = tester.getSize(map).height;
    expect(grown, closeTo(844 * (1 - detailMinExtent), 1),
        reason: '下拉后应吸附到底部档，地图露出最多');
    expect(_mapCalls.last.camera.zoom, greaterThan(restZoom),
        reason: '落位后按新视野重新取景，轨迹不会被裁掉');

    expect(tester.takeException(), isNull);
  });

  testWidgets('面板松手后只停在三档之一，不会停在半路', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(MaterialApp(
      home: RideDetailScreen(
        ride: _ride(),
        mapBuilder: _stubMapBuilder,
      ),
    ));
    await tester.pumpAndSettle();

    final map = find.byKey(const ValueKey('ride-sdk-map'));
    final scroll = find.byKey(const ValueKey('ride-detail-scroll'));

    // 半屏与底部之间松手：吸附到最近的一档，不会停在中间。
    await tester.drag(scroll, const Offset(0, 120));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    final height = tester.getSize(map).height;
    final snaps = <double>[
      844 * (1 - detailMinExtent),
      844 * (1 - detailRestingExtent),
      64.0, // 顶部档：测试环境没有状态栏 inset，只留 64px 给顶部按钮
    ];
    expect(snaps.any((h) => (h - height).abs() < 1.5), isTrue,
        reason: '面板应停在三档之一，实际地图高度 $height');
    expect(tester.takeException(), isNull);
  });

  testWidgets('面板上推吸附到顶部档，地图只剩顶部一条', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(MaterialApp(
      home: RideDetailScreen(
        ride: _ride(),
        mapBuilder: _stubMapBuilder,
      ),
    ));
    await tester.pumpAndSettle();

    final map = find.byKey(const ValueKey('ride-sdk-map'));
    final scroll = find.byKey(const ValueKey('ride-detail-scroll'));

    await tester.drag(scroll, const Offset(0, -600));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    expect(tester.getSize(map).height, closeTo(64, 1),
        reason: '顶部档只留一条地图给顶部按钮');
    expect(tester.takeException(), isNull);
  });

  testWidgets('页面重建不会把面板弹到别的档位', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(MaterialApp(
      home: RideDetailScreen(
        ride: _ride(),
        mapBuilder: _stubMapBuilder,
      ),
    ));
    await tester.pumpAndSettle();

    final sheet = find.byKey(const ValueKey('ride-detail-sheet'));
    final scroll = find.byKey(const ValueKey('ride-detail-scroll'));

    // 拖到底部档停稳。
    await tester.drag(scroll, const Offset(0, 300));
    await tester.pumpAndSettle();
    final docked = tester.getSize(sheet).height;
    expect(docked, closeTo(844 * detailMinExtent, 1.5));

    // 切图层会触发整页重建（MediaQuery / 系统栏变化也走这条路）。
    // 曾经用内置 snap 时，重建会按 snapSizes 重新吸附一次，真机上直接把
    // 面板弹到最小档；这里锁住「重建不改档位」。
    await tester.tap(find.byKey(const ValueKey('map-layer-toggle')));
    await tester.pumpAndSettle();
    expect(tester.getSize(sheet).height, closeTo(docked, 1.5),
        reason: '重建后应保持原来的停靠档位');

    await tester.tap(find.byKey(const ValueKey('map-layer-toggle')));
    await tester.pumpAndSettle();
    expect(tester.getSize(sheet).height, closeTo(docked, 1.5),
        reason: '来回重建也不该漂移');
    expect(tester.takeException(), isNull);
  });

  testWidgets('左滑露出删除按钮，点击删除并二次确认后刷新为空态', (tester) async {
    final repo = _FakeRepo(_ride());
    await tester.pumpWidget(MaterialApp(
      home: RideHistoryScreen(repository: repo),
    ));
    await tester.pump();

    final card = find.byKey(const ValueKey('ride-card-r1'));
    final delete = find.byKey(const ValueKey('delete-r1'));
    expect(delete, findsOneWidget);
    expect(delete.hitTestable(), findsNothing, reason: '默认状态删除按钮被卡片挡住');
    expect(find.text('午后骑行').hitTestable(), findsOneWidget);

    // 左滑卡片，右侧露出删除按钮
    await tester.drag(card, const Offset(-100, 0));
    await tester.pumpAndSettle();
    expect(delete.hitTestable(), findsOneWidget, reason: '左滑后删除按钮可点击');
    expect(repo.deleted, isFalse);

    // 展开状态下点卡片只收起，不进详情
    await tester.tap(card);
    await tester.pumpAndSettle();
    expect(delete.hitTestable(), findsNothing, reason: '再次点卡片应收起按钮');
    expect(find.byKey(const ValueKey('ride-detail-sheet')), findsNothing);

    // 再次左滑，点删除按钮弹出确认框
    await tester.drag(card, const Offset(-100, 0));
    await tester.pumpAndSettle();
    await tester.tap(delete);
    await tester.pump();
    expect(find.text('删除骑行记录'), findsOneWidget);
    expect(repo.deleted, isFalse, reason: '确认前不应删除');

    // 取消：不删除，按钮保持展开
    await tester.tap(find.byKey(const ValueKey('delete-cancel')));
    await tester.pumpAndSettle();
    expect(repo.deleted, isFalse);
    expect(delete.hitTestable(), findsOneWidget, reason: '取消后按钮应保持展开');

    // 点删除并确认
    await tester.tap(delete);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('delete-confirm')));
    await tester.pump();
    await tester.pump();

    expect(repo.deleted, isTrue);
    expect(find.text('还没有骑行记录'), findsOneWidget, reason: '删除后刷新为空态');
    expect(find.byKey(const ValueKey('delete-r1')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('多选两段骑行合并：新记录落库，原记录保留并刷新列表', (tester) async {
    final repo = _FakeRepo(_ride(), rides: [_ride(), _secondRide()]);
    await tester.pumpWidget(MaterialApp(
      home: RideHistoryScreen(repository: repo),
    ));
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('merge-entry')));
    await tester.pumpAndSettle();
    expect(find.text('已选择 0 段'), findsOneWidget);
    final confirmButton =
        tester.widget<IconButton>(find.byKey(const ValueKey('merge-confirm')));
    expect(confirmButton.onPressed, isNull, reason: '少于两段不能合并');

    await tester.tap(find.byKey(const ValueKey('merge-select-r1')));
    await tester.tap(find.byKey(const ValueKey('merge-select-r2')));
    await tester.pumpAndSettle();
    expect(find.text('已选择 2 段'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('merge-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('合并骑行记录'), findsOneWidget);
    expect(find.text('合计 18.08 km · 52:18'), findsOneWidget);
    expect(find.text('原来的 2 段记录会保留，不会删除。'), findsOneWidget);
    expect(repo.saved, isEmpty, reason: '确认前不应写入');
    expect(repo.deletedIds, isEmpty);

    await tester.enterText(
        find.byKey(const ValueKey('merge-name-field')), '两段合并骑行');
    await tester.tap(find.byKey(const ValueKey('merge-dialog-confirm')));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(repo.saved, hasLength(1));
    final merged = repo.saved.single;
    expect(merged.name, '两段合并骑行');
    expect(merged.distanceKm, closeTo(18.08, 1e-9));
    expect(merged.points, hasLength(4));
    expect(merged.points.where((p) => p.gapBefore), hasLength(1));
    expect(repo.deletedIds, isEmpty, reason: '合并不能删除原记录');
    expect(find.text('已生成合并记录，原记录已保留'), findsOneWidget);
    expect(find.byKey(const ValueKey('merge-entry')), findsOneWidget,
        reason: '合并后应退出选择模式');
    expect(find.byKey(const ValueKey('ride-card-r1')), findsOneWidget,
        reason: '原记录 r1 应仍在列表');
    expect(find.byKey(const ValueKey('ride-card-r2')), findsOneWidget,
        reason: '原记录 r2 应仍在列表');
    expect(find.byKey(ValueKey('ride-card-${merged.id}')), findsOneWidget,
        reason: '新合并记录应与原记录同时存在');
    expect(tester.takeException(), isNull);
  });

  testWidgets('合并取消不改动记录；全选可一次勾选全部', (tester) async {
    final repo = _FakeRepo(_ride(), rides: [_ride(), _secondRide()]);
    await tester.pumpWidget(MaterialApp(
      home: RideHistoryScreen(repository: repo),
    ));
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('merge-entry')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('merge-select-all')));
    await tester.pumpAndSettle();
    expect(find.text('已选择 2 段'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('merge-confirm')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('merge-cancel')));
    await tester.pumpAndSettle();

    expect(repo.saved, isEmpty);
    expect(repo.deletedIds, isEmpty);
    expect(find.text('已选择 2 段'), findsOneWidget,
        reason: '取消后仍在选择模式，方便重新选择');
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情页导出 GPX：点击后保存文件并提示', (tester) async {
    final picker = _FakePicker();
    await tester.pumpWidget(MaterialApp(
      home: RideDetailScreen(
        ride: _ride(),
        mapBuilder: _stubMapBuilder,
        gpxPicker: picker,
      ),
    ));
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('gpx-export-button')));
    await tester.pumpAndSettle();

    expect(picker.savedName, contains('午后骑行_20261121_1714.gpx'));
    expect(picker.savedContent, contains('<gpx'));
    expect(picker.savedContent, contains('31.230000'));
    expect(find.text('GPX 已导出：${picker.savedName}'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('列表页导入 GPX：确认后入库并刷新', (tester) async {
    final repo = _FakeRepo(_ride());
    final picker = _FakePicker(
        picked: GpxPickedFile(name: 'track.gpx', content: _validGpx()));
    await tester.pumpWidget(MaterialApp(
      home: RideHistoryScreen(repository: repo, gpxPicker: picker),
    ));
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('gpx-import-button')));
    await tester.pumpAndSettle();
    expect(find.text('导入 GPX'), findsOneWidget);
    expect(find.text('可导入 1 条骑行'), findsOneWidget);
    expect(repo.saved, isEmpty, reason: '确认前不应入库');

    await tester.tap(find.byKey(const ValueKey('gpx-import-confirm')));
    await tester.pumpAndSettle();

    expect(repo.saved.length, 1);
    expect(repo.saved.single.name, '导入的骑行');
    expect(repo.saved.single.points.length, 12);
    expect(find.text('已导入 1 条骑行记录'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('导入取消时保持列表不变', (tester) async {
    final repo = _FakeRepo(_ride());
    final picker = _FakePicker(
        picked: GpxPickedFile(name: 'x.gpx', content: _validGpx()));
    await tester.pumpWidget(MaterialApp(
      home: RideHistoryScreen(repository: repo, gpxPicker: picker),
    ));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('gpx-import-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('gpx-import-cancel')));
    await tester.pumpAndSettle();
    expect(repo.saved, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('图层图标一键切换地图详情与网格', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(MaterialApp(
      home: RideDetailScreen(
        ride: _ride(),
        mapBuilder: _stubMapBuilder,
      ),
    ));
    await tester.pumpAndSettle();

    final toggle = find.byKey(const ValueKey('map-layer-toggle'));
    expect(toggle, findsOneWidget);
    expect(find.byIcon(Icons.layers), findsOneWidget);
    expect(find.byTooltip('切换到简化网格轨迹'), findsOneWidget);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ride-track-grid')), findsOneWidget);
    expect(find.byKey(const ValueKey('ride-sdk-map')), findsNothing);
    expect(find.byIcon(Icons.layers_outlined), findsOneWidget);
    expect(find.byTooltip('显示腾讯地图底图'), findsOneWidget);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ride-sdk-map')), findsOneWidget);
    expect(find.byKey(const ValueKey('ride-track-grid')), findsNothing);
    expect(find.byIcon(Icons.layers), findsOneWidget);
    expect(find.byTooltip('切换到简化网格轨迹'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('网格地图轨迹与腾讯地图一样按相对速度显示红绿分段', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    RidePoint point(double offset, double speed) => RidePoint(
          lat: 31.23 + offset,
          lon: 121.47 + offset,
          alt: 0,
          t: DateTime(2026, 11, 25, 12)
              .add(Duration(seconds: (offset * 100000).round())),
          speedKmh: speed,
        );
    final ride = RideSession(
      id: 'r-speed',
      startTime: DateTime(2026, 11, 25, 12),
      endTime: DateTime(2026, 11, 25, 13),
      movingSeconds: 3600,
      distanceKm: 1,
      avgSpeedKmh: 10,
      maxSpeedKmh: 40,
      ascentM: 0,
      descentM: 0,
      calories: 100,
      name: '变速骑行',
      points: [
        point(0, 5),
        point(0.001, 6),
        point(0.002, 5.5),
        point(0.003, 11),
        point(0.004, 12),
        point(0.005, 12.5),
      ],
    );

    await tester.pumpWidget(MaterialApp(
      home: RideDetailScreen(
        ride: ride,
        mapBuilder: _stubMapBuilder,
      ),
    ));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('map-layer-toggle')));
    await tester.pumpAndSettle();

    final finder = find.byKey(const ValueKey('ride-track-grid'));
    final size = tester.getSize(finder);
    final painter = tester.widget<CustomPaint>(finder).painter!;
    // 光栅化由引擎在真实异步区完成，必须放在 runAsync 里，
    // 否则 testWidgets 的 fake async 永远等不到 Future 完成。
    final pixels = await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      painter.paint(Canvas(recorder), size);
      final image = await recorder.endRecording().toImage(
            size.width.round(),
            size.height.round(),
          );
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      image.dispose();
      return data;
    });
    expect(pixels, isNotNull);
    final bytes = pixels!;

    int pixelCount(Color target) {
      final tr = (target.r * 255).round();
      final tg = (target.g * 255).round();
      final tb = (target.b * 255).round();
      var count = 0;
      for (var i = 0; i < bytes.lengthInBytes; i += 4) {
        if ((bytes.getUint8(i) - tr).abs() < 24 &&
            (bytes.getUint8(i + 1) - tg).abs() < 24 &&
            (bytes.getUint8(i + 2) - tb).abs() < 24 &&
            bytes.getUint8(i + 3) == 255) {
          count++;
        }
      }
      return count;
    }

    expect(pixelCount(const Color(0xFFF5433A)), greaterThan(20),
        reason: '相对慢段应绘制红色');
    expect(pixelCount(const Color(0xFF00F57A)), greaterThan(20),
        reason: '相对快段应绘制亮绿色');
    expect(tester.takeException(), isNull);
  });

  testWidgets('备份入口把全部骑行写入单个 JSON 文件', (tester) async {
    final repo = _FakeRepo(_ride(), rides: [_ride(), _secondRide()]);
    final picker = _FakeBackupPicker();
    await tester.pumpWidget(MaterialApp(
      home: RideHistoryScreen(repository: repo, backupPicker: picker),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('backup-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('backup-export')));
    await tester.pumpAndSettle();

    expect(picker.savedName, contains('骑行轨迹备份_'));
    final rides = RideBackup().parse(picker.savedContent!);
    expect(rides.map((r) => r.id), ['r1', 'r2']);
    expect(find.text('已备份 2 条骑行'), findsOneWidget);
  });

  testWidgets('恢复冲突可选择跳过，仅写入无冲突记录', (tester) async {
    final local = _ride();
    final repo = _FakeRepo(local);
    final conflict = local.toJson()..['id'] = 'backup-r1';
    final picker = _FakeBackupPicker(
      picked: RideBackupPickedFile(
        name: 'backup.json',
        content: RideBackup().export([
          RideSession.fromJson(conflict),
          _secondRide(),
        ]),
      ),
    );
    await tester.pumpWidget(MaterialApp(
      home: RideHistoryScreen(repository: repo, backupPicker: picker),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('backup-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('backup-restore')));
    await tester.pumpAndSettle();

    expect(find.text('发现相同轨迹'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('backup-conflict-0-skip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('backup-conflict-confirm')));
    await tester.pumpAndSettle();

    expect(repo.saved.map((r) => r.id), ['r2']);
    expect(find.text('已恢复 1 条骑行，跳过 1 条'), findsOneWidget);
  });

  testWidgets('恢复冲突可选择重命名，保留数据并生成新 id', (tester) async {
    final local = _ride();
    final repo = _FakeRepo(local);
    final conflict = local.toJson()..['id'] = 'backup-r1';
    final picker = _FakeBackupPicker(
      picked: RideBackupPickedFile(
        name: 'backup.json',
        content: RideBackup().export([RideSession.fromJson(conflict)]),
      ),
    );
    await tester.pumpWidget(MaterialApp(
      home: RideHistoryScreen(repository: repo, backupPicker: picker),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('backup-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('backup-restore')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('backup-conflict-0-rename')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('backup-conflict-confirm')));
    await tester.pumpAndSettle();

    expect(repo.saved, hasLength(1));
    final renamed = repo.saved.single;
    expect(renamed.id, isNot('backup-r1'));
    expect(renamed.id, isNot('r1'));
    expect(renamed.name, '午后骑行${RideBackup.renameSuffix}');
    expect(renamed.distanceKm, local.distanceKm);
    expect(find.text('已恢复 1 条骑行'), findsOneWidget);
  });
}
