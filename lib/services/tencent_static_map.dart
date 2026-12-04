import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/map_point.dart';
import '../models/ride_record.dart';
import 'coordinate_transform.dart';
import 'ride_track_colors.dart';
import 'tencent_map_signer.dart';

class TencentStaticMap {
  static const _key = String.fromEnvironment('RIDE_MAP_TILE_KEY');
  static const _secret = String.fromEnvironment('RIDE_MAP_SECRET_KEY');
  static const _path = '/ws/staticmap/v2/';
  static const attribution = '© 腾讯地图';

  /// 控制 URL 长度：静态图 path 最多 800 点，这里远低于上限。
  static const _maxSamplePoints = 56;
  static const _maxSegments = 10;

  static Uri forRide(List<RidePoint> points,
      {String key = _key,
      String secret = _secret,
      int width = 640,
      int height = 360}) {
    // 降采样但保留首尾，长距离骑行也能在 URL 中放下完整轨迹。
    final sampled = _sample(points, _maxSamplePoints);
    final track = [
      for (final p in sampled)
        () {
          final c = wgs84ToGcj02(p.lat, p.lon);
          return '${c.lat.toStringAsFixed(5)},${c.lon.toStringAsFixed(5)}';
        }()
    ];

    final parameters = <String, String>{
      'format': 'png',
      'key': key,
      'size': '$width*$height',
      'labels': track.first == track.last
          ? '起|${track.first}'
          : '起|${track.first}|终|${track.last}',
    };

    if (track.length > 1) {
      final segments = _speedSegments(sampled, track);
      // 腾讯静态图多折线：签名校验时须用 path1/path2/... 而非重复 path。
      // 单段沿用 path，保持向后兼容。
      if (segments.length == 1) {
        parameters['path'] = _pathValue(segments.first);
      } else {
        for (var i = 0; i < segments.length; i++) {
          parameters['path${i + 1}'] = _pathValue(segments[i]);
        }
      }
    } else {
      parameters['center'] = track.first;
      parameters['zoom'] = '16';
    }

    if (secret.isNotEmpty) {
      parameters['sig'] =
          TencentMapSigner(key: key, secretKey: secret).sign(_path, parameters);
    }
    return Uri.https('apis.map.qq.com', _path, parameters);
  }

  /// 实时导航页专用的静态图：以当前位置为中心、固定缩放，叠加最近轨迹。
  ///
  /// 与 [forRide] 的区别：历史页让底图自动适配整条轨迹范围，这里必须锁定
  /// 当前位置为视觉中心（导航跟随感），因此显式传 center + zoom。
  /// 腾讯 v2 接口已验证支持两者与 path 同时出现（返回 image/png）。
  ///
  /// 只画单色橙线，不做速度分色：导航页需要的是「我骑过的路」，
  /// 速度分色属于历史复盘语义；同时更短的 path 也利于频繁刷新。
  static const _maxLivePoints = 60;
  static const _liveTrackColor = 'FFB02000'; // DashColors.orange 的 0xRRGGBB00
  static const _liveWeight = 5;

  static Uri forLive({
    required double lat,
    required double lon,
    required List<MapPoint> trail,
    int width = 640,
    int height = 420,
    int zoom = 16,
    String key = _key,
    String secret = _secret,
  }) {
    final center = wgs84ToGcj02(lat, lon);
    final parameters = <String, String>{
      'center': '${center.lat.toStringAsFixed(6)},${center.lon.toStringAsFixed(6)}',
      'zoom': '$zoom',
      'size': '$width*$height',
      'format': 'png',
      'key': key,
    };

    final sampled = _sampleMap(trail, _maxLivePoints);
    if (sampled.length >= 2) {
      final coords = [
        for (final p in sampled)
          () {
            final c = wgs84ToGcj02(p.lat, p.lon);
            return '${c.lat.toStringAsFixed(6)},${c.lon.toStringAsFixed(6)}';
          }()
      ];
      parameters['path'] =
          'color:0x$_liveTrackColor|weight:$_liveWeight|${coords.join('|')}';
    }

    if (secret.isNotEmpty) {
      parameters['sig'] =
          TencentMapSigner(key: key, secretKey: secret).sign(_path, parameters);
    }
    return Uri.https('apis.map.qq.com', _path, parameters);
  }

  /// 均匀分布采样，保留首尾；轨迹点太多时控制 URL 长度。
  static List<MapPoint> _sampleMap(List<MapPoint> points, int maxCount) {
    if (points.length <= maxCount) return points;
    return [
      for (var i = 0; i < maxCount; i++)
        points[(i * (points.length - 1) / (maxCount - 1)).round()],
    ];
  }

  static String _pathValue(_SpeedSegment segment) =>
      'color:0x${segment.color}|weight:5|${segment.coords.join('|')}';

  static List<RidePoint> _sample(List<RidePoint> points, int maxCount) {
    if (points.length <= maxCount) return points;
    // 断点及其前一点必须保留，否则降采样后相邻两段会被连回一条线。
    // 断点很多时放宽采样上限，宁可 URL 长一点也不能丢断点。
    final mustKeep = <int>{0, points.length - 1};
    for (var i = 1; i < points.length; i++) {
      if (points[i].gapBefore) {
        mustKeep
          ..add(i)
          ..add(i - 1);
      }
    }
    final limit = maxCount < mustKeep.length ? mustKeep.length : maxCount;
    final picked = <int>{
      for (var i = 0; i < limit; i++)
        (i * (points.length - 1) / (limit - 1)).round(),
    }..addAll(mustKeep);
    final extras = picked
        .where((i) => !mustKeep.contains(i))
        .toList()
      ..sort();
    while (picked.length > limit && extras.isNotEmpty) {
      picked.remove(extras.removeLast());
    }
    final ordered = picked.toList()..sort();
    return [for (final i in ordered) points[i]];
  }

  static List<_SpeedSegment> _speedSegments(
      List<RidePoint> points, List<String> track) {
    // 分档逻辑与本地网格地图共用，切换视图时颜色含义保持一致。
    final buckets = RideTrackColors.buckets(points);
    final runs = <_SpeedRun>[];
    var group = 0;
    for (var i = 0; i < buckets.length; i++) {
      if (points[i + 1].gapBefore) {
        // 当前段画到本点为止；跨过断点的那对点根本不画，下一对从新点起笔。
        group++;
        continue;
      }
      if (runs.isNotEmpty &&
          runs.last.group == group &&
          runs.last.bucket == buckets[i] &&
          runs.last.end == i) {
        runs.last.end = i + 1;
      } else {
        runs.add(_SpeedRun(buckets[i], i, i + 1, group));
      }
    }
    // 段数过多会拉长 URL：反复合并同段内最短的色段到更长的相邻段。
    // 不同轨迹段之间不合并，否则会把断点两侧重新画成一条线。
    while (runs.length > _maxSegments) {
      var shortest = -1;
      for (var i = 0; i < runs.length; i++) {
        final leftOk = i > 0 && runs[i - 1].group == runs[i].group;
        final rightOk =
            i < runs.length - 1 && runs[i + 1].group == runs[i].group;
        if (!leftOk && !rightOk) continue;
        final size = runs[i].end - runs[i].start;
        if (shortest < 0 || size < runs[shortest].end - runs[shortest].start) {
          shortest = i;
        }
      }
      if (shortest < 0) break;
      final mergeLeft = shortest > 0 &&
          runs[shortest - 1].group == runs[shortest].group &&
          (shortest == runs.length - 1 ||
              runs[shortest + 1].group != runs[shortest].group ||
              runs[shortest - 1].end - runs[shortest - 1].start >=
                  runs[shortest + 1].end - runs[shortest + 1].start);
      if (mergeLeft) {
        runs[shortest - 1].end = runs[shortest].end;
        runs.removeAt(shortest);
      } else {
        runs[shortest].end = runs[shortest + 1].end;
        runs.removeAt(shortest + 1);
      }
    }

    return [
      for (final run in runs)
        _SpeedSegment(RideTrackColors.hexFor(run.bucket), [
          for (var i = run.start; i <= run.end; i++) track[i],
        ]),
    ];
  }
}

class _SpeedSegment {
  const _SpeedSegment(this.color, this.coords);

  final String color;
  final List<String> coords;
}

class _SpeedRun {
  _SpeedRun(this.bucket, this.start, this.end, this.group);

  final int bucket;

  /// 属于合并记录里的第几段轨迹，跨段的色段不会被合并。
  final int group;

  /// 覆盖的速度段下标 [start, end)，对应坐标点下标 [start, end]。
  int start;
  int end;
}

class TencentStaticMapCache {
  TencentStaticMapCache({
    Future<Directory> Function()? cacheDirectory,
    Future<Uint8List> Function(Uri)? download,
  })  : _cacheDirectory = cacheDirectory ?? getApplicationCacheDirectory,
        _download = download ?? _downloadImage;

  static final shared = TencentStaticMapCache();

  /// 导航页即时下载：不读盘也不写盘，每次 URI 都不同，缓存只会堆积无用文件。
  /// 网络/解码失败会直接抛错，由调用方展示错误态。
  static Future<Uint8List> downloadLive(Uri uri) async {
    final bytes = await _downloadImage(uri);
    await _validateImage(bytes);
    return bytes;
  }

  final Future<Directory> Function() _cacheDirectory;
  final Future<Uint8List> Function(Uri) _download;
  final _pending = <String, Future<Uint8List>>{};

  Future<Uint8List> load(Uri uri) {
    final parameters = Map.of(uri.queryParameters)
      ..remove('key')
      ..remove('sig');
    final imageUri = uri.replace(queryParameters: parameters);
    // v5：相对分色改以中位速度为基准，旧的相对速度缓存必须失效。
    final cacheKey =
        sha256.convert(utf8.encode('v5|${imageUri.toString()}')).toString();
    return _pending.putIfAbsent(
      cacheKey,
      () => _load(uri, cacheKey).whenComplete(() {
        _pending.remove(cacheKey);
      }),
    );
  }

  Future<Uint8List> _load(Uri uri, String cacheKey) async {
    File? file;
    try {
      final base = await _cacheDirectory();
      final separator = Platform.pathSeparator;
      file = File('${base.path}${separator}ride_maps$separator$cacheKey.png');
      final bytes = await file.readAsBytes();
      await _validateImage(bytes);
      return bytes;
    } on Exception {
      // A missing or damaged entry can be replaced by a fresh image.
    }

    final bytes = await _download(uri);
    await _validateImage(bytes);
    if (file != null) {
      try {
        await file.parent.create(recursive: true);
        final temporary = File('${file.path}.tmp');
        await temporary.writeAsBytes(bytes, flush: true);
        await temporary.rename(file.path);
      } on FileSystemException {
        // A cache write failure should not prevent displaying the image.
      }
    }
    return bytes;
  }

  static Future<void> _validateImage(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      final frame = await codec.getNextFrame();
      frame.image.dispose();
    } finally {
      codec.dispose();
    }
  }

  static Future<Uint8List> _downloadImage(Uri uri) async {
    final client = HttpClient();
    try {
      return await (() async {
        final request = await client.getUrl(uri);
        final response = await request.close();
        if (response.statusCode != HttpStatus.ok) {
          throw HttpException('Map request returned ${response.statusCode}');
        }
        return consolidateHttpClientResponseBytes(response);
      })()
          .timeout(const Duration(seconds: 12));
    } finally {
      client.close(force: true);
    }
  }
}
