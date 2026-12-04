import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_tencent_map/flutter_tencent_map.dart';

import '../models/ride_record.dart';
import 'coordinate_transform.dart';
import 'tencent_map_signer.dart';

class CyclingDestination {
  const CyclingDestination(this.name, this.address, this.position);

  final String name;
  final String address;
  final LatLng position;
}

enum CyclingTurn { straight, left, right, uTurn }

class CyclingStep {
  const CyclingStep(this.instruction, this.endIndex, this.turn);

  final String instruction;
  final int endIndex;
  final CyclingTurn turn;
}

class CyclingRoute {
  CyclingRoute.fromJson(Map<String, dynamic> json)
      : this._(
          _decodePolyline(json['polyline'] as List<dynamic>),
          (json['distance'] as num).toDouble(),
          (json['duration'] as num).round(),
          [
            for (final step in json['steps'] as List<dynamic>? ?? [])
              CyclingStep(
                step['instruction'] as String,
                (step['polyline_idx'] as List<dynamic>).last as int,
                _turnFor(step['act_desc'] as String? ??
                    step['instruction'] as String),
              ),
          ],
        );

  CyclingRoute._(
      this.points, this._reportedDistance, this.minutes, this.steps) {
    if (points.length < 2) {
      throw const FormatException('Invalid cycling route');
    }
    _cumulative = [0];
    for (var i = 1; i < points.length; i++) {
      _cumulative
          .add(_cumulative.last + distanceBetween(points[i - 1], points[i]));
    }
    if (_cumulative.last <= 0 || distance <= 0) {
      throw const FormatException('Cycling route has no traversable segments');
    }
  }

  final double? _reportedDistance;
  double get distance => _reportedDistance ?? _cumulative.last;
  final int minutes;
  final List<LatLng> points;
  final List<CyclingStep> steps;
  late final List<double> _cumulative;

  /// Preserve track order and plan separate connections across recorded gaps.
  static List<CyclingRoute> segmentsFromRide(RideSession ride) {
    final segments = <CyclingRoute>[];
    var points = <LatLng>[];
    for (final point in ride.points) {
      if (point.gapBefore) {
        if (points.length >= 2) {
          segments.add(
              CyclingRoute._(List.unmodifiable(points), null, 0, const []));
        }
        points = [];
      }
      if (!point.lat.isFinite ||
          !point.lon.isFinite ||
          point.lat.abs() > 90 ||
          point.lon.abs() > 180) {
        continue;
      }
      final converted = wgs84ToGcj02(point.lat, point.lon);
      final location = LatLng(converted.lat, converted.lon);
      if (points.isEmpty || location != points.last) points.add(location);
    }
    if (points.length >= 2) {
      segments
          .add(CyclingRoute._(List.unmodifiable(points), null, 0, const []));
    }
    return segments;
  }

  static CyclingTurn _turnFor(String action) {
    if (action.contains('掉头') || action.contains('调头')) {
      return CyclingTurn.uTurn;
    }
    if (action.contains('左')) return CyclingTurn.left;
    if (action.contains('右')) return CyclingTurn.right;
    return CyclingTurn.straight;
  }

  static List<LatLng> _decodePolyline(List<dynamic> encoded) {
    if (encoded.length.isOdd) throw const FormatException('Invalid polyline');
    final values = encoded.map((value) => (value as num).toDouble()).toList();
    for (var i = 2; i < values.length; i++) {
      values[i] = values[i - 2] + values[i] / 1000000;
    }
    return List.unmodifiable([
      for (var i = 0; i < values.length; i += 2)
        LatLng(values[i], values[i + 1]),
    ]);
  }

  LatLng pointAtOffset(double offset) {
    for (var i = 1; i < points.length; i++) {
      final length = _cumulative[i] - _cumulative[i - 1];
      if (length <= 0 || _cumulative[i] < offset) continue;
      final fraction = ((offset - _cumulative[i - 1]) / length).clamp(0.0, 1.0);
      final start = points[i - 1];
      final end = points[i];
      return LatLng(
        start.latitude + (end.latitude - start.latitude) * fraction,
        start.longitude + (end.longitude - start.longitude) * fraction,
      );
    }
    return points.last;
  }

  CyclingProgress progressAt(LatLng position, {double? previousOffset}) {
    var bestScore = double.infinity;
    var closest = double.infinity;
    var offset = 0.0;
    final scale = math.cos(position.latitude * math.pi / 180);
    for (var i = 1; i < points.length; i++) {
      final start = points[i - 1];
      final end = points[i];
      final x = (end.longitude - start.longitude) * scale;
      final y = end.latitude - start.latitude;
      final px = (position.longitude - start.longitude) * scale;
      final py = position.latitude - start.latitude;
      final lengthSquared = x * x + y * y;
      if (lengthSquared == 0) continue;
      final fraction = ((px * x + py * y) / lengthSquared).clamp(0.0, 1.0);
      final gap = math.sqrt(
              math.pow(px - x * fraction, 2) + math.pow(py - y * fraction, 2)) *
          111195;
      final candidate =
          _cumulative[i - 1] + (_cumulative[i] - _cumulative[i - 1]) * fraction;
      // Prefer nearby progress on route segments that cross or overlap.
      final score = gap +
          (previousOffset == null
              ? 0
              : math.max(0, (candidate - previousOffset).abs() - 80) * 0.15);
      closest = math.min(closest, gap);
      if (score < bestScore) {
        bestScore = score;
        offset = candidate;
      }
    }
    final remaining = _cumulative.last - offset;
    final arrivalRadius = math.min(35, _cumulative.last / 4);
    final arrived = remaining <= arrivalRadius &&
        distanceBetween(position, points.last) <= arrivalRadius;
    for (final step in steps) {
      final end = _cumulative[step.endIndex.clamp(0, points.length - 1)];
      if (end > offset + 8 && step.instruction.isNotEmpty) {
        return CyclingProgress(
            offset, remaining, step.instruction, closest > 60, arrived,
            turn: step.turn, maneuverDistance: end - offset);
      }
    }
    return CyclingProgress(
        offset, remaining, '沿路线骑行至目的地', closest > 60, arrived);
  }

  static double distanceBetween(LatLng a, LatLng b) {
    final x = (a.longitude - b.longitude) *
        math.cos((a.latitude + b.latitude) * math.pi / 360);
    final y = a.latitude - b.latitude;
    return math.sqrt(x * x + y * y) * 111195;
  }
}

class CyclingProgress {
  const CyclingProgress(
    this.offset,
    this.remaining,
    this.instruction,
    this.offRoute,
    this.arrived, {
    this.turn = CyclingTurn.straight,
    this.maneuverDistance,
  });

  final double offset;
  final double remaining;
  final String instruction;
  final bool offRoute;
  final bool arrived;
  final CyclingTurn turn;
  final double? maneuverDistance;
}

class CyclingNavigationException implements Exception {
  const CyclingNavigationException(this.message);

  final String message;
}

class TencentCyclingNavigation {
  const TencentCyclingNavigation();

  static const _key = String.fromEnvironment('RIDE_MAP_TILE_KEY');
  static const _secret = String.fromEnvironment('RIDE_MAP_SECRET_KEY');

  Future<List<CyclingDestination>> search(String keyword, LatLng near) async {
    final response = await _get('/ws/place/v1/search', {
      'keyword': keyword,
      'boundary': 'nearby(${_coordinate(near)},10000,1)',
      'page_size': '20',
    });
    return [
      for (final item in response['data'] as List<dynamic>? ?? [])
        CyclingDestination(
          item['title'] as String,
          item['address'] as String? ?? '',
          LatLng(
            (item['location']['lat'] as num).toDouble(),
            (item['location']['lng'] as num).toDouble(),
          ),
        ),
    ];
  }

  Future<CyclingRoute> route(LatLng from, LatLng to) async {
    final response = await _get('/ws/direction/v1/bicycling/', {
      'from': _coordinate(from),
      'to': _coordinate(to),
    });
    final result = response['result'] as Map<String, dynamic>?;
    final routes = result?['routes'] as List<dynamic>?;
    if (routes == null || routes.isEmpty) {
      throw const CyclingNavigationException('没有找到可用的骑行路线');
    }
    return CyclingRoute.fromJson(routes.first as Map<String, dynamic>);
  }

  static String _coordinate(LatLng point) =>
      '${point.latitude.toStringAsFixed(6)},${point.longitude.toStringAsFixed(6)}';

  Future<Map<String, dynamic>> _get(
    String path,
    Map<String, String> params,
  ) async {
    if (_key.isEmpty) {
      throw const CyclingNavigationException('请配置腾讯地图 WebService Key');
    }
    params['key'] = _key;
    if (_secret.isNotEmpty) {
      params['sig'] = const TencentMapSigner(key: _key, secretKey: _secret)
          .sign(path, params);
    }
    final client = HttpClient();
    try {
      return await (() async {
        final request =
            await client.getUrl(Uri.https('apis.map.qq.com', path, params));
        final response = await request.close();
        if (response.statusCode != HttpStatus.ok) {
          throw const CyclingNavigationException('地图服务暂不可用，请重试');
        }
        final body = await response.transform(utf8.decoder).join();
        final data = jsonDecode(body) as Map<String, dynamic>;
        if (data['status'] != 0) {
          throw CyclingNavigationException(
            '腾讯地图请求失败（${data['status']}），请检查服务配置或重试',
          );
        }
        return data;
      })()
          .timeout(const Duration(seconds: 12));
    } on SocketException {
      throw const CyclingNavigationException('无法连接地图服务，请检查网络后重试');
    } on TimeoutException {
      throw const CyclingNavigationException('地图请求超时，请重试');
    } finally {
      client.close(force: true);
    }
  }
}
