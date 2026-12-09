import 'dart:math' as math;

import '../models/ride_record.dart';

/// 轨迹清洗结果。
///
/// [points] 为清洗后的轨迹；[removedCount] 是被判为漂移而丢弃的点数；
/// [filledCount] 是为补齐断口插入的插值点数。
class CleanedTrack {
  const CleanedTrack({
    required this.points,
    this.removedCount = 0,
    this.filledCount = 0,
  });

  final List<RidePoint> points;
  final int removedCount;
  final int filledCount;

  bool get changed => removedCount > 0 || filledCount > 0;
}

/// GPS 轨迹离线清洗：剔除局部漂移点，再把短断口平滑补齐。
///
/// 定位漂移的典型形态是「点突然跳到几十米外、停留几秒又跳回来」。用局部
/// 直线拟合判断会在十字路口切弯、误杀正常转弯点，因此改用**尖角（V 字反转）**
/// 判据：对连续三点 A-B-C，正常骑行（直行或路口转弯）走 A→B→C 的长度约等于
/// A→C 直线距离；漂移点绕出去再回来，前两段之和会明显大于直线距离，且
/// A→B 与 B→C 的航向近乎相反。两个条件同时满足才判为漂移，正常 90° 转弯
/// 航向变化只有 90°、绕路长度为 0，不会被误杀。多轮迭代可剥掉连续漂移点。
///
/// 丢点后留下的断口用 Catmull-Rom 曲线插值补齐（默认每 10m 一点），避免
/// 两端直连出一条生硬的直线。因剔除漂移点留下的大洞超过 [maxFillM] 时标记
/// 断点让绘制层断开；原本采样就稀疏的轨迹保持原样，不凭空截断。
///
/// 合并骑行产生的 [RidePoint.gapBefore] 始终保留，跨段绝不插值。
class TrackCleanup {
  const TrackCleanup({
    this.spikeExcessM = 8,
    this.spikeTurnDeg = 110,
    this.spikeSpanM = 70,
    this.maxFillM = 120,
    this.maxFillSeconds = 120,
    this.fillStepM = 10,
    this.maxPasses = 6,
  });

  /// 前后两段之和比直线距离多出该值即视为绕路尖角（米）。
  final double spikeExcessM;

  /// 进入/离开当前点的航向夹角大于该值才算 V 字反转（度）。
  final double spikeTurnDeg;

  /// 尖角两端点的最大距离（米）；更大跨度是正常绕行，不判漂移。
  final double spikeSpanM;

  /// 超过该长度的断口不再插值（米）。
  final double maxFillM;

  /// 超过该时长的断口不再插值（秒）。
  final int maxFillSeconds;

  /// 插值点的目标间距（米）。
  final double fillStepM;

  /// 漂移点剔除的最大迭代轮数。
  final int maxPasses;

  /// 连续三点 A-B-C 的航向反转角（0~180°）。
  static double _turnDeg(RidePoint a, RidePoint b, RidePoint c) {
    final b1 = _bearing(a, b);
    final b2 = _bearing(b, c);
    return ((b2 - b1 + 540) % 360 - 180).abs();
  }

  /// 两点间的地理航向（正北 0°、顺时针增加）。
  static double _bearing(RidePoint a, RidePoint b) {
    const toRad = math.pi / 180;
    final dLon = (b.lon - a.lon) * toRad;
    final lat1 = a.lat * toRad;
    final lat2 = b.lat * toRad;
    final y = math.sin(dLon) * math.cos(lat2);
    final x = math.cos(lat1) * math.sin(lat2) -
        math.sin(lat1) * math.cos(lat2) * math.cos(dLon);
    return (math.atan2(y, x) / toRad + 360) % 360;
  }

  /// 清洗整条轨迹，保持原有时间顺序与段间断点。
  CleanedTrack clean(List<RidePoint> source) {
    if (source.length < 3) {
      return CleanedTrack(points: List<RidePoint>.of(source));
    }

    final result = <RidePoint>[];
    var removed = 0;
    var filled = 0;
    var cursor = 0;
    while (cursor < source.length) {
      var end = cursor + 1;
      while (end < source.length && !source[end].gapBefore) {
        end++;
      }
      final run = _cleanRun(source.sublist(cursor, end));
      if (result.isNotEmpty && run.points.isNotEmpty) {
        // 合并记录的新一段：断点标记必须跟着该段首点。
        run.points[0] = run.points[0].copyWith(gapBefore: true);
      }
      result.addAll(run.points);
      removed += run.removed;
      filled += run.filled;
      cursor = end;
    }
    return CleanedTrack(
      points: result,
      removedCount: removed,
      filledCount: filled,
    );
  }

  ({List<RidePoint> points, int removed, int filled}) _cleanRun(
    List<RidePoint> input,
  ) {
    var points = List<RidePoint>.of(input);
    var removed = 0;
    // 与 points 对齐：该点之前是否刚有漂移点被剔除（用来区分真断点和稀疏采样）。
    var gapFromRemoval = List<bool>.filled(points.length, false);
    if (points.length < 3) return (points: points, removed: 0, filled: 0);

    for (var pass = 0; pass < maxPasses; pass++) {
      final drop = List<bool>.filled(points.length, false);
      for (var i = 1; i < points.length - 1; i++) {
        final current = points[i];
        // 多尺度检测：±1 抓单点跳出，±2/±3 抓连续几点的整段平移。
        // 每个尺度的绕路阈值按步长放大，避免正常弯道在大尺度下被误判。
        for (var step = 1; step <= 3 && i - step >= 0 && i + step < points.length; step++) {
          final prev = points[i - step];
          final next = points[i + step];
          // 首尾点是轨迹锚点，不动；跨段也不拿段间点做尖角判断。
          if (current.gapBefore || prev.gapBefore || next.gapBefore) continue;
          // 时间窗太长的点可能是后台挂起后的真实位置变化，忽略。
          final dt = current.t.difference(prev.t).inSeconds.abs();
          final dtNext = next.t.difference(current.t).inSeconds.abs();
          if (dt > 90 || dtNext > 90) continue;

          final span = distanceM(prev, next);
          if (span > spikeSpanM) continue;
          // V 字判据：绕路长度 + 近 180° 反转，两者同时满足。
          final excess =
              distanceM(prev, current) + distanceM(current, next) - span;
          if (excess >= spikeExcessM * step &&
              _turnDeg(prev, current, next) >= spikeTurnDeg) {
            drop[i] = true;
            break;
          }
        }
      }

      final count = drop.where((d) => d).length;
      if (count == 0) break;
      final kept = <RidePoint>[];
      final keptFlags = <bool>[];
      var pending = false;
      for (var i = 0; i < points.length; i++) {
        if (drop[i]) {
          pending = true;
          continue;
        }
        kept.add(points[i]);
        keptFlags.add(pending || gapFromRemoval[i]);
        pending = false;
      }
      // 极端情况下宁可保留原始点，也不能把一段轨迹清空。
      if (kept.length < 3) break;
      points = kept;
      gapFromRemoval = keptFlags;
      removed += count;
    }

    final filledPoints = _fillGaps(points, gapFromRemoval);
    return (
      points: filledPoints,
      removed: removed,
      filled: filledPoints.length - points.length,
    );
  }

  /// 对清洗后留下的短断口做曲线插值。
  ///
  /// 只有「因剔除漂移点产生的」大洞才标记为断点；原本采样就稀疏的轨迹
  /// （例如每 30s 一个点的 GPX）保持原样，不能因为间隔大就拦腰截断。
  List<RidePoint> _fillGaps(List<RidePoint> points, List<bool> gapFromRemoval) {
    final sortedSteps = <double>[
      for (var i = 1; i < points.length; i++) distanceM(points[i - 1], points[i]),
    ]..sort();
    final medianStep =
        sortedSteps.isEmpty ? 0.0 : sortedSteps[sortedSteps.length ~/ 2];
    // 正常采样间距（哪怕只有 3m）保持原样，不无谓地加密轨迹；
    // 只有明显大于常规步长的断口才需要补齐。
    final fillFrom = math.max(20.0, medianStep * 2.5);

    final result = <RidePoint>[points.first];
    for (var i = 1; i < points.length; i++) {
      final prev = points[i - 1];
      final cur = points[i];
      final gap = distanceM(prev, cur);
      final seconds = (cur.t.difference(prev.t).inSeconds).abs();
      if (gap >= fillFrom && gap <= maxFillM && seconds <= maxFillSeconds) {
        final steps = math.max(2, (gap / fillStepM).ceil());
        final p0 = points[i >= 2 ? i - 2 : 0];
        final p3 = points[i + 1 < points.length ? i + 1 : points.length - 1];
        for (var s = 1; s < steps; s++) {
          final ratio = s / steps;
          final lat = _catmull(p0.lat, prev.lat, cur.lat, p3.lat, ratio)
              .clamp(math.min(prev.lat, cur.lat), math.max(prev.lat, cur.lat))
              .toDouble();
          final lon = _catmull(p0.lon, prev.lon, cur.lon, p3.lon, ratio)
              .clamp(math.min(prev.lon, cur.lon), math.max(prev.lon, cur.lon))
              .toDouble();
          final timeMs = cur.t.millisecondsSinceEpoch -
              prev.t.millisecondsSinceEpoch;
          final t = timeMs > 0
              ? DateTime.fromMillisecondsSinceEpoch(
                  prev.t.millisecondsSinceEpoch + (timeMs * ratio).round())
              : prev.t.add(Duration(seconds: s));
          result.add(RidePoint(
            lat: lat,
            lon: lon,
            alt: prev.alt + (cur.alt - prev.alt) * ratio,
            t: t,
            speedKmh: prev.speedKmh + (cur.speedKmh - prev.speedKmh) * ratio,
            accuracy: math.min(prev.accuracy, cur.accuracy),
          ));
        }
      } else if (i < gapFromRemoval.length &&
          gapFromRemoval[i] &&
          gap > maxFillM &&
          !cur.gapBefore) {
        // 漂移点被剔除后留下的大洞：宁可断开，也不画一条几十公里的假直线。
        result.add(cur.copyWith(gapBefore: true));
        continue;
      }
      result.add(cur);
    }
    return result;
  }

  /// 两点间的水平距离（米，Haversine）。
  static double distanceM(RidePoint a, RidePoint b) {
    const radius = 6371000.0;
    final dLat = (b.lat - a.lat) * math.pi / 180;
    final dLon = (b.lon - a.lon) * math.pi / 180;
    final lat1 = a.lat * math.pi / 180;
    final lat2 = b.lat * math.pi / 180;
    final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1) * math.cos(lat2) *
            math.sin(dLon / 2) * math.sin(dLon / 2);
    return radius * 2 * math.atan2(math.sqrt(h), math.sqrt(1 - h));
  }

  /// 均匀 Catmull-Rom：过 [p1]、[p2]，用 [p0]、[p3] 控制端点切线。
  static double _catmull(double p0, double p1, double p2, double p3, double t) {
    final t2 = t * t;
    final t3 = t2 * t;
    return 0.5 *
        (2 * p1 +
            (-p0 + p2) * t +
            (2 * p0 - 5 * p1 + 4 * p2 - p3) * t2 +
            (-p0 + 3 * p1 - 3 * p2 + p3) * t3);
  }
}
