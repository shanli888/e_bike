import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:xml/xml.dart';

import '../models/ride_record.dart';
import 'coordinate_transform.dart';
import 'elevation_gain.dart';
import 'track_cleanup.dart';

/// 导入 GPX 时源文件的坐标系。GPX 标准使用 WGS-84，但国内地图导出的
/// 文件常是 GCJ-02；选错会让轨迹在地图上整体偏移几百米。
enum GpxCoordinateMode { wgs84, gcj02 }

/// GPX 解析结果：[rides] 可入库的有效骑行，[skipped] 是被门槛过滤的条数。
/// [timeSynthesized] 表示源文件没有时间戳（如行者导出的路书），时间由距离估算。
class GpxParseResult {
  const GpxParseResult(this.rides, this.skipped, {this.timeSynthesized = false});

  final List<RideSession> rides;
  final int skipped;
  final bool timeSynthesized;

  bool get isEmpty => rides.isEmpty;
}

/// GPX 1.1 导入导出（纯文件，无网络）。
///
/// - 导出：把一次骑行的轨迹点写成标准 `<trk>/<trkseg>/<trkpt>`，含时间、
///   高程和速度扩展，坐标沿用本地存储的 WGS-84。
/// - 导入：兼容 `trkpt` 与 `rtept`、有/无命名空间、有/无速度扩展的文件；
///   汇总指标按与 [RideRecorder] 相同的口径重算，里程不足 1 km 的轨迹不入库。
///   没有 `<time>` 的路书文件按 [synthesizedSpeedKmh] 合成时间，保留点序。
class GpxService {
  /// 路书/无时间戳 GPX 合成时间时假定的骑行速度。
  /// 只用于让记录有时长与均速，不代表真实骑行强度。
  static const double synthesizedSpeedKmh = 18;

  static const gpxNamespace = 'http://www.topografix.com/GPX/1/1';
  static const xsiNamespace = 'http://www.w3.org/2001/XMLSchema-instance';
  static const schemaLocation =
      '$gpxNamespace http://www.topografix.com/GPX/1/1/gpx.xsd';

  /// 导出为 GPX 1.1 文本。
  String export(RideSession ride) {
    final builder = XmlBuilder();
    builder
      ..declaration(encoding: 'UTF-8')
      ..element(
        'gpx',
        namespaceUris: {
          null: gpxNamespace,
          'xsi': xsiNamespace,
        },
        attributes: {
          'version': '1.1',
          'creator': 'Bike Computer',
          'xsi:schemaLocation': schemaLocation,
        },
        nest: () {
          builder.element('metadata', nest: () {
            builder
              ..element('name', nest: () {
                builder.text(ride.name.trim().isEmpty ? '骑行' : ride.name);
              })
              ..element('time', nest: () {
                builder.text(_utc(ride.startTime));
              })
              // 本 App 导出的文件带上汇总字段与原始 id，再导入时原样还原，
              // 既不会产生重复记录，也不会因采样间隔不同重算出口径偏差。
              ..element('extensions', nest: () {
                builder
                  ..element('rideId', nest: () {
                    builder.text(ride.id);
                  })
                  ..element('movingSeconds', nest: () {
                    builder.text('${ride.movingSeconds}');
                  })
                  ..element('distanceKm', nest: () {
                    builder.text(_num(ride.distanceKm));
                  })
                  ..element('maxSpeedKmh', nest: () {
                    builder.text(_num(ride.maxSpeedKmh));
                  })
                  ..element('ascentM', nest: () {
                    builder.text(_num(ride.ascentM));
                  })
                  ..element('descentM', nest: () {
                    builder.text(_num(ride.descentM));
                  })
                  ..element('calories', nest: () {
                    builder.text('${ride.calories}');
                  });
              });
          });
          builder.element('trk', nest: () {
            builder
              ..element('name', nest: () {
                builder.text(ride.name.trim().isEmpty ? '骑行' : ride.name);
              })
              ..element('type', nest: () {
                builder.text('Biking');
              });
            // 合并记录里的断点写成多个 trkseg，主流运动 App 与地图都能识别。
            for (final segment in splitSegments(ride.points)) {
              builder.element('trkseg', nest: () {
                for (final p in segment) {
                  builder.element('trkpt', attributes: {
                    'lat': _num(p.lat),
                    'lon': _num(p.lon),
                  }, nest: () {
                    builder
                      ..element('ele', nest: () {
                        builder.text(_num(p.alt));
                      })
                      ..element('time', nest: () {
                        builder.text(_utc(p.t));
                      });
                    // 标准 GPX 没有速度字段；extensions 是常见做法，导入时也
                    // 能从时间/距离反推，因此旧版文件同样可读。
                    if (p.speedKmh > 0 || p.gapBefore) {
                      builder.element('extensions', nest: () {
                        if (p.gapBefore) {
                          builder.element('gap', nest: () {
                            builder.text('1');
                          });
                        }
                        if (p.speedKmh > 0) {
                          builder.element('speed', nest: () {
                            builder.text(_num(p.speedKmh / 3.6));
                          });
                        }
                      });
                    }
                  });
                }
              });
            }
          });
        },
      );
    return builder.buildDocument().toXmlString(pretty: true);
  }

  /// 按段间断点拆开轨迹点；普通记录只有一个段。
  static List<List<RidePoint>> splitSegments(List<RidePoint> points) {
    final segments = <List<RidePoint>>[];
    var current = <RidePoint>[];
    for (final p in points) {
      if (p.gapBefore && current.isNotEmpty) {
        segments.add(current);
        current = <RidePoint>[];
      }
      current.add(p);
    }
    if (current.isNotEmpty) segments.add(current);
    return segments;
  }

  /// 解析 GPX 文本；[fallbackName] 通常是文件名，用于文件里没有 name 的情况。
  /// 抛 [FormatException] 表示不是有效 GPX 或不含任何可用轨迹点。
  GpxParseResult parse(String content,
      {GpxCoordinateMode mode = GpxCoordinateMode.wgs84,
      String? fallbackName,
      bool includeShortTracks = false}) {
    final XmlDocument doc;
    try {
      doc = XmlDocument.parse(content);
    } on XmlParserException catch (e) {
      throw FormatException('不是有效的 GPX 文件（XML 解析失败）: ${e.message}');
    }
    final root = doc.rootElement;
    if (root.name.local != 'gpx') {
      throw const FormatException('不是 GPX 文件（根节点不是 gpx）');
    }

    final tracks = _tracks(doc);
    if (tracks.isEmpty) {
      throw const FormatException('GPX 文件中没有轨迹点');
    }

    // 行者等平台导出的路书只有坐标/高程，没有 <time>。这类文件按合成时间
    // 处理，否则所有点会落在同一时刻，时长为 0，均速也无法计算。
    final hasTimestamps = tracks.any((t) => t.points
        .any((e) => (DateTime.tryParse(_childText(e, 'time') ?? '') != null)));
    final synthesizedBase = DateTime.now();

    final fileTime = DateTime.now();
    final baseName = fallbackName?.replaceFirst(
        RegExp(r'\.(gpx|xml)$', caseSensitive: false), '');
    var skipped = 0;
    final rides = <RideSession>[];

    // 本 App 导出的 GPX 在 metadata/extensions 里带原始汇总，优先还原；
    // 外部 GPX 没有这些字段时再按轨迹点重算。
    final original = _originalSummary(doc);

    for (var index = 0; index < tracks.length; index++) {
      final track = tracks[index];
      final parsed = _points(
        track,
        mode,
        synthesizeTime: !hasTimestamps,
        baseTime: synthesizedBase,
      );
      // 外部 App 导出的 GPX 同样可能带 GPS 漂移，入库前按同一口径清洗。
      final points = const TrackCleanup().clean(parsed).points;
      if (points.length < 2) {
        skipped++;
        continue;
      }
      final s = original ?? _summarize(points);
      final originalId = original?.id;
      final ride = RideSession(
        id: originalId == null
            ? _id(content, index)
            : tracks.length == 1
                ? originalId
                : '${originalId}_$index',
        startTime: points.first.t,
        endTime: points.last.t,
        movingSeconds: s.movingSeconds,
        distanceKm: s.distanceKm,
        avgSpeedKmh:
            s.movingSeconds > 0 ? s.distanceKm / (s.movingSeconds / 3600) : 0,
        maxSpeedKmh: s.maxSpeedKmh,
        ascentM: s.ascentM,
        descentM: s.descentM,
        calories: s.calories,
        name: track.name.isNotEmpty
            ? track.name
            : (baseName ?? '导入骑行_${fileTime.month}${fileTime.day}'),
        points: points,
      );
      if (!includeShortTracks && !ride.isWorthRecording) {
        skipped++;
        continue;
      }
      rides.add(ride);
    }

    if (rides.isEmpty && skipped == 0) {
      throw const FormatException('GPX 文件中没有可用的轨迹点');
    }
    return GpxParseResult(
      rides,
      skipped,
      timeSynthesized: !hasTimestamps && rides.isNotEmpty,
    );
  }

  /// 从整个文档抽出轨道：优先 `<trk>`，否则退回顶层 `<trkpt>` / `<rtept>`。
  /// 每个 `<trkseg>` 单独保留，合并记录回导时不会把两段重新连成一条线。
  List<_Track> _tracks(XmlDocument doc) {
    final rootName = _documentName(doc);
    final trks = doc.findAllElements('trk', namespaceUri: '*').toList();
    if (trks.isNotEmpty) {
      return [
        for (final trk in trks)
          _Track(
            _childText(trk, 'name') ?? rootName ?? '',
            _segmentsOf(trk),
          ),
      ]
        ..removeWhere((t) => t.points.isEmpty);
    }
    var pts = doc
        .findAllElements('trkpt', namespaceUri: '*')
        .cast<XmlElement>()
        .toList();
    if (pts.isEmpty) {
      pts = doc
          .findAllElements('rtept', namespaceUri: '*')
          .cast<XmlElement>()
          .toList();
    }
    if (pts.isEmpty) return const [];
    return [_Track(rootName ?? '', [pts])];
  }

  /// GPX 1.1 把名称放在 `<metadata><name>`，GPX 1.0（如行者路书导出）
  /// 直接放在根节点下；两处都兼容，避免退回用文件名当记录名。
  String? _documentName(XmlDocument doc) {
    final direct = _childText(doc.rootElement, 'name');
    if (direct != null && direct.isNotEmpty) return direct;
    final meta = doc.rootElement.childElements
        .where((e) => e.name.local == 'metadata')
        .firstOrNull;
    if (meta == null) return null;
    final name = _childText(meta, 'name');
    return name != null && name.isNotEmpty ? name : null;
  }

  List<List<XmlElement>> _segmentsOf(XmlElement trk) {
    final segs = trk.childElements
        .where((e) => e.name.local == 'trkseg')
        .toList();
    if (segs.isEmpty) {
      final direct = trk
          .findAllElements('trkpt', namespaceUri: '*')
          .cast<XmlElement>()
          .toList();
      return direct.isEmpty ? const [] : [direct];
    }
    return [
      for (final seg in segs)
        seg
            .findAllElements('trkpt', namespaceUri: '*')
            .cast<XmlElement>()
            .toList(),
    ]..removeWhere((s) => s.isEmpty);
  }

  List<RidePoint> _points(
    _Track track,
    GpxCoordinateMode mode, {
    bool synthesizeTime = false,
    DateTime? baseTime,
  }) {
    final result = <RidePoint>[];
    var cursor = baseTime ?? DateTime.now();
    for (var segIndex = 0; segIndex < track.segments.length; segIndex++) {
      final elements = track.segments[segIndex];
      for (var i = 0; i < elements.length; i++) {
        final e = elements[i];
        final lat = double.tryParse(e.getAttribute('lat') ?? '');
        final lon = double.tryParse(e.getAttribute('lon') ?? '');
        if (lat == null || lon == null || !lat.isFinite || !lon.isFinite) {
          continue;
        }
        if (lat.abs() > 90 || lon.abs() > 180) continue;
        final pos = mode == GpxCoordinateMode.gcj02
            ? gcj02ToWgs84(lat, lon)
            : null;
        final pointLat = pos?.lat ?? lat;
        final pointLon = pos?.lon ?? lon;
        final alt = double.tryParse(_childText(e, 'ele') ?? '') ?? 0;
        // 速度单位在 GPX 约定中是 m/s；没有扩展时由相邻点距离/时间反推。
        final rawSpeed = double.tryParse(_childText(e, 'speed') ?? '');
        var speedKmh = rawSpeed != null && rawSpeed.isFinite && rawSpeed >= 0
            ? rawSpeed * 3.6
            : 0.0;
        final fromNewSegment = segIndex > 0 && i == 0;

        DateTime time;
        if (synthesizeTime) {
          // 路书没有时间轴：按默认骑行速度由距离推算，保持文件中的点顺序。
          // 这样时长/均速有意义，且合成出来的点天然按时间递增，不需要排序。
          if (result.isNotEmpty) {
            final meters =
                _haversine(result.last.lat, result.last.lon, pointLat, pointLon);
            final seconds = meters >= 1
                ? (meters / (synthesizedSpeedKmh / 3.6)).round()
                : 1;
            cursor = cursor.add(Duration(seconds: seconds < 1 ? 1 : seconds));
          }
          time = cursor;
          if (speedKmh <= 0) speedKmh = synthesizedSpeedKmh;
        } else {
          time = DateTime.tryParse(_childText(e, 'time') ?? '') ??
              (result.isEmpty ? cursor : result.last.t);
        }

        result.add(RidePoint(
          lat: pointLat,
          lon: pointLon,
          alt: alt.isFinite ? alt : 0,
          t: time,
          speedKmh: speedKmh,
          gapBefore: result.isNotEmpty && (fromNewSegment || _hasGapFlag(e)),
        ));
      }
    }
    if (!synthesizeTime) result.sort((a, b) => a.t.compareTo(b.t));
    return result;
  }

  bool _hasGapFlag(XmlElement point) => point
      .findAllElements('gap', namespaceUri: '*')
      .any((e) => e.innerText.trim().isNotEmpty && e.innerText.trim() != '0');

  /// 外部 GPX 没有汇总字段时按轨迹点重算（过滤 >200m 跳点）。
  /// 采样间隔放宽到 60s：很多运动 App 每 10~30s 才记一个点，沿用记录器的
  /// 10s 会把大部分正常骑行误判为「未移动」。
  ({double distanceKm, int movingSeconds, double maxSpeedKmh, double ascentM,
      double descentM, int calories, String? id}) _summarize(
      List<RidePoint> points) {
    var distanceM = 0.0;
    var moving = 0;
    var maxSpeed = 0.0;
    final elevation = ElevationGainCalculator.fromPoints(points);
    for (var i = 1; i < points.length; i++) {
      final prev = points[i - 1];
      final cur = points[i];
      final meters = _distanceM(prev, cur);
      if (meters >= 1 && meters < 200) distanceM += meters;
      final dt = cur.t.difference(prev.t).inMilliseconds;
      if (dt > 0 && dt < 60000) {
        final kmh = (meters / 1000) / (dt / 3600000.0);
        if (kmh > 0.5 && kmh < 120) {
          moving += (dt / 1000).round();
          if (kmh > maxSpeed) maxSpeed = kmh;
        }
      }
      if (cur.speedKmh > maxSpeed && cur.speedKmh < 120) {
        maxSpeed = cur.speedKmh;
      }
    }
    return (
      distanceKm: distanceM / 1000,
      movingSeconds: moving,
      maxSpeedKmh: maxSpeed,
      ascentM: elevation.ascentM,
      descentM: elevation.descentM,
      calories: (6.0 * 70.0 * (moving / 3600)).round(),
      id: null,
    );
  }

  /// 读取本 App 导出文件里的原始汇总，外部文件返回 null。
  ({double distanceKm, int movingSeconds, double maxSpeedKmh, double ascentM,
      double descentM, int calories, String? id})? _originalSummary(
      XmlDocument doc) {
    final meta = doc.rootElement.childElements
        .where((e) => e.name.local == 'metadata')
        .firstOrNull;
    if (meta == null) return null;
    final extensions = meta.childElements
        .where((e) => e.name.local == 'extensions')
        .firstOrNull;
    if (extensions == null) return null;
    String? find(String name) {
      for (final e in extensions.childElements) {
        if (e.name.local == name) return e.innerText.trim();
      }
      return null;
    }

    final moving = int.tryParse(find('movingSeconds') ?? '');
    final distance = double.tryParse(find('distanceKm') ?? '');
    if (moving == null || moving <= 0 || distance == null || distance <= 0) {
      return null;
    }
    return (
      distanceKm: distance,
      movingSeconds: moving,
      maxSpeedKmh: double.tryParse(find('maxSpeedKmh') ?? '') ?? 0,
      ascentM: double.tryParse(find('ascentM') ?? '') ?? 0,
      descentM: double.tryParse(find('descentM') ?? '') ?? 0,
      calories: int.tryParse(find('calories') ?? '') ?? 0,
      id: find('rideId'),
    );
  }

  double _distanceM(RidePoint a, RidePoint b) =>
      _haversine(a.lat, a.lon, b.lat, b.lon);

  double _haversine(double lat1, double lon1, double lat2, double lon2) {
    const radius = 6371000.0;
    final p1 = lat1 * math.pi / 180;
    final p2 = lat2 * math.pi / 180;
    final dLat = (lat2 - lat1) * math.pi / 180;
    final dLon = (lon2 - lon1) * math.pi / 180;
    final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(p1) * math.cos(p2) * math.sin(dLon / 2) * math.sin(dLon / 2);
    return 2 * radius * math.asin(math.sqrt(h).clamp(0.0, 1.0));
  }

  String? _childText(XmlElement parent, String name) {
    for (final child in parent.childElements) {
      if (child.name.local == name) return child.innerText.trim();
    }
    return null;
  }

  /// 内容哈希做 id：同一文件重复导入只会覆盖，不会产生重复记录。
  String _id(String content, int index) {
    final hash = sha1.convert(utf8.encode(content)).toString();
    return 'gpx_${hash.substring(0, 16)}_$index';
  }

  static String _num(double v) => v.toStringAsFixed(6);

  static String _utc(DateTime t) => t.toUtc().toIso8601String();
}

class _Track {
  const _Track(this.name, this.segments);

  final String name;

  /// 按 `<trkseg>` 分组的轨迹点，段与段之间不连线。
  final List<List<XmlElement>> segments;

  List<XmlElement> get points => segments.expand((s) => s).toList();
}
