import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models/ride_record.dart';

/// 轨迹按速度分色的公共逻辑。
///
/// 原生地图与网格地图共用连续色带；静态图保留紧凑分档以控制 URL 长度。
/// 以本次骑行的中位速度为基准、四分位距为尺度，低于中位越多的段越红，
/// 高于越多的段越绿。均速 6 和均速 20 的骑行都能看出内部快慢变化。
class RideTrackColors {
  const RideTrackColors._();

  /// 完全无法推算速度时的回退档（整条最亮绿）。
  static const int unknownBucket = -2;

  /// 速度几乎恒定时的回退档（中间黄），避免 GPS 抖动被放大成红绿跳变。
  static const int steadyBucket = -1;

  /// 相对慢 → 相对快：红 / 橙 / 黄 / 青柠 / 亮绿。
  static const palette = <Color>[
    Color(0xFFF5433A),
    Color(0xFFFF982E),
    Color(0xFFFFD23F),
    Color(0xFF93E521),
    Color(0xFF00F57A),
  ];

  static const steadyColor = Color(0xFFFFD23F);
  static const unknownColor = Color(0xFF00F57A);

  /// 速度跨度不足该值视为匀速（km/h）。
  static const double minSpeedSpread = 0.5;

  /// 在五个基色之间连续插值，不再把速度量化成五档。
  static Color colorAt(double position) {
    final scaled = position.clamp(0.0, 1.0) * (palette.length - 1);
    final lower = scaled.floor();
    final upper = math.min(lower + 1, palette.length - 1);
    return Color.lerp(palette[lower], palette[upper], scaled - lower)!;
  }

  /// 每个轨迹点的颜色。相邻线段共享同一个端点颜色，消除接缝；
  /// 在速度色带上插值，避免直接混合红绿产生暗褐色。
  static List<Color> pointColors(List<RidePoint> points) {
    final levels = _levels(points);
    return [
      for (var i = 0; i < points.length; i++)
        () {
          final before = i > 0 && !points[i].gapBefore ? levels[i - 1] : null;
          final after =
              i < levels.length && !points[i + 1].gapBefore ? levels[i] : null;
          final level = before != null && after != null
              ? (before + after) / 2
              : before ?? after ?? steadyBucket.toDouble();
          if (level == unknownBucket) return unknownColor;
          if (level < 0) return steadyColor;
          return colorAt(level);
        }(),
    ];
  }

  static Color colorFor(int bucket) {
    if (bucket == unknownBucket) return unknownColor;
    if (bucket == steadyBucket) return steadyColor;
    if (bucket < 0 || bucket >= palette.length) return steadyColor;
    return palette[bucket];
  }

  /// 腾讯静态图要求 8 位 0xRRGGBB00：末位必须是 00，
  /// 只传 6 位会被渲染成半透明暗色（亮绿会变成暗橄榄色）。
  static String hexFor(int bucket) =>
      '${(colorFor(bucket).toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}00';

  /// 每条相邻点连线对应的颜色档位，长度 = points.length - 1。
  static List<int> buckets(List<RidePoint> points) {
    return [
      for (final level in _levels(points))
        level < 0 ? level.toInt() : (level * 5).floor().clamp(0, 4),
    ];
  }

  /// 每条有效连线的连续相对速度，取值 0~1；负值为回退颜色。
  static List<double> _levels(List<RidePoint> points) {
    final count = points.length - 1;
    if (count <= 0) return const <double>[];

    // 合并记录里的段间断点不参与分色统计：两次骑行各自的速度分布差别很大，
    // 把那条本就不画出来的连线算进中位数会拖累整条轨迹的颜色。
    final active = <int>[
      for (var i = 0; i < count; i++)
        if (!points[i + 1].gapBefore) i,
    ];
    if (active.isEmpty) {
      return List<double>.filled(count, steadyBucket.toDouble());
    }

    final speeds = <double>[
      for (final i in active) _segmentSpeed(points[i], points[i + 1]),
    ];
    // 三点中值滤波，避免 GPS 抖动把轨迹切成大量碎色段。
    // 只处理有效连线，且滤波窗口不能越过合并记录的断点。
    final smoothed = <double>[
      for (var i = 0; i < active.length; i++) _medianWindow(speeds, active, i),
    ];
    if (smoothed.every((s) => s <= 0)) {
      return List<double>.filled(count, unknownBucket.toDouble());
    }

    // 以中位数为基准、四分位距为尺度。不用 P10/P90 是因为停车点的低速
    // 会把 P10 拉得很低，导致正常巡航段全部落进绿色区间。
    final sorted = List<double>.of(smoothed)..sort();
    final center = _percentile(sorted, 0.50);
    var spread = _percentile(sorted, 0.75) - _percentile(sorted, 0.25);
    if (spread < minSpeedSpread) spread = sorted.last - sorted.first;
    if (spread < minSpeedSpread) {
      return List<double>.filled(count, steadyBucket.toDouble());
    }

    final halfSpread = spread / 2;
    final result = List<double>.filled(count, steadyBucket.toDouble());
    for (var k = 0; k < active.length; k++) {
      final ratio = (smoothed[k] - center) / halfSpread;
      result[active[k]] = ((ratio + 1) / 2).clamp(0.0, 1.0);
    }
    return result;
  }

  /// 取排序后速度序列的第 p 分位（p ∈ [0,1]）。
  static double _percentile(List<double> sorted, double p) {
    final index = (p * (sorted.length - 1)).round();
    return sorted[index.clamp(0, sorted.length - 1).toInt()];
  }

  static double _medianWindow(
      List<double> values, List<int> active, int index) {
    final from =
        index > 0 && active[index - 1] + 1 == active[index] ? index - 1 : index;
    final to =
        index < values.length - 1 && active[index] + 1 == active[index + 1]
            ? index + 1
            : index;
    final window = values.sublist(from, to + 1)..sort();
    return window[window.length ~/ 2];
  }

  static double _segmentSpeed(RidePoint a, RidePoint b) {
    if (a.speedKmh > 0 && b.speedKmh > 0) {
      return (a.speedKmh + b.speedKmh) / 2;
    }
    if (b.speedKmh > 0) return b.speedKmh;
    if (a.speedKmh > 0) return a.speedKmh;
    final seconds = b.t.difference(a.t).inSeconds;
    if (seconds <= 0) return 0;
    final meanLat = (a.lat + b.lat) / 2 * math.pi / 180;
    final dx = (b.lon - a.lon) * 111320 * math.cos(meanLat);
    final dy = (b.lat - a.lat) * 110540;
    return math.sqrt(dx * dx + dy * dy) / seconds * 3.6;
  }
}
