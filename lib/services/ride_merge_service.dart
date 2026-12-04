import '../models/ride_record.dart';

/// 把多段骑行合并成一条新记录（纯逻辑，便于单测）。
///
/// 汇总口径与原记录保持一致：距离 / 移动时长 / 爬升 / 下降 / 卡路里直接相加，
/// 均速用「合计距离 ÷ 合计移动时长」重算，极速取各段最大值。这样合并前后
/// 生涯统计完全守恒，不会因为重新按点计算而产生里程漂移。
///
/// 轨迹按开始时间首尾相接；每段的第一点（第一段除外）会被标记为
/// [RidePoint.gapBefore]，地图绘制与 GPX 导出据此断开，不会把两次骑行
/// 之间的空间距离画成一条假的骑行线。原记录不会被这里修改或删除。
class RideMergeService {
  const RideMergeService();

  /// 合并 [selected]，返回一条尚未入库的新记录。
  ///
  /// [name] 为 null/空白时使用「合并骑行（N 段）」；
  /// [id] 与 [now] 可注入，便于测试得到确定结果。
  /// 少于两段（去重后）抛出 [ArgumentError]。
  RideSession merge(
    Iterable<RideSession> selected, {
    String? name,
    String? id,
    DateTime Function()? now,
  }) {
    final seenIds = <String>{};
    final rides = selected.where((r) => seenIds.add(r.id)).toList()
      ..sort((a, b) {
        final byStart = a.startTime.compareTo(b.startTime);
        return byStart != 0 ? byStart : a.id.compareTo(b.id);
      });
    if (rides.length < 2) {
      throw ArgumentError('至少需要选择两段骑行记录');
    }

    final points = <RidePoint>[];
    for (final ride in rides) {
      for (var i = 0; i < ride.points.length; i++) {
        final p = ride.points[i];
        // 第一段的起点、以及任何记录里原本就带断点标记的点都保持原样；
        // 后续段的第一点才补上断点标记。
        final needsGap = i == 0 && points.isNotEmpty;
        points.add(needsGap ? p.copyWith(gapBefore: true) : p);
      }
    }

    var distanceKm = 0.0;
    var movingSeconds = 0;
    var maxSpeedKmh = 0.0;
    var ascentM = 0.0;
    var descentM = 0.0;
    var calories = 0;
    var start = rides.first.startTime;
    var end = rides.first.endTime;
    for (final r in rides) {
      distanceKm += r.distanceKm;
      movingSeconds += r.movingSeconds;
      if (r.maxSpeedKmh > maxSpeedKmh) maxSpeedKmh = r.maxSpeedKmh;
      ascentM += r.ascentM;
      descentM += r.descentM;
      calories += r.calories;
      if (r.startTime.isBefore(start)) start = r.startTime;
      if (r.endTime.isAfter(end)) end = r.endTime;
    }

    return RideSession(
      id: id ?? _newId((now ?? DateTime.now)()),
      startTime: start,
      endTime: end,
      movingSeconds: movingSeconds,
      distanceKm: distanceKm,
      avgSpeedKmh:
          movingSeconds > 0 ? distanceKm / (movingSeconds / 3600) : 0,
      maxSpeedKmh: maxSpeedKmh,
      ascentM: ascentM,
      descentM: descentM,
      calories: calories,
      name: (name ?? '').trim().isEmpty
          ? '合并骑行（${rides.length} 段）'
          : name!.trim(),
      points: points,
      avgHeartRate: _weightedAverage(rides, (r) => r.avgHeartRate, movingSeconds),
      avgCadence: _weightedAverage(rides, (r) => r.avgCadence, movingSeconds),
      avgPower: _weightedAverage(rides, (r) => r.avgPower, movingSeconds),
    );
  }

  /// 外接传感器字段目前恒为 null；若将来有值，按移动时长加权平均。
  static double? _weightedAverage(
    List<RideSession> rides,
    double? Function(RideSession) read,
    int totalMovingSeconds,
  ) {
    if (totalMovingSeconds <= 0) return null;
    var sum = 0.0;
    var weight = 0;
    for (final r in rides) {
      final value = read(r);
      if (value == null) continue;
      final w = r.movingSeconds > 0 ? r.movingSeconds : 1;
      sum += value * w;
      weight += w;
    }
    return weight > 0 ? sum / weight : null;
  }

  static String _newId(DateTime now) => 'merge_${now.microsecondsSinceEpoch}';
}
