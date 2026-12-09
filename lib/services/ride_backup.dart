import 'dart:convert';

import '../models/ride_record.dart';

/// 一次骑行备份文件的内容与恢复决策。
///
/// 备份文件是单个 JSON 文件：带格式标识、版本号和每条骑行的原始 JSON。
/// 恢复时不直接覆盖本地数据；相同轨迹（相同 id 或同一段骑行的指纹）
/// 会交给用户逐条选择「重命名后恢复」或「跳过」。
class RideBackup {
  static const String format = 'bike_computer_ride_backup';
  static const int version = 1;
  static const String renameSuffix = '（恢复）';

  /// 把多条骑行序列化成一个备份文件。
  String export(Iterable<RideSession> rides) => jsonEncode(<String, Object>{
        'format': format,
        'version': version,
        'exportedAt': DateTime.now().millisecondsSinceEpoch,
        'count': rides.length,
        'rides': rides.map((r) => r.toJson()).toList(),
      });

  /// 解析备份文件；格式/版本不符或某条记录损坏时抛出 [RideBackupException]。
  List<RideSession> parse(String content) {
    final Object? decoded;
    try {
      decoded = jsonDecode(content);
    } catch (_) {
      throw const RideBackupException('备份文件不是有效的 JSON');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const RideBackupException('备份文件格式不正确');
    }
    if (decoded['format'] != format) {
      throw const RideBackupException('这不是本 App 生成的骑行备份文件');
    }
    final Object? versionValue = decoded['version'];
    if (versionValue is! int || versionValue < 1) {
      throw const RideBackupException('备份文件缺少有效版本号');
    }
    if (versionValue > version) {
      throw const RideBackupException('备份文件版本较新，请升级 App 后重试');
    }
    final Object? ridesValue = decoded['rides'];
    if (ridesValue is! List) {
      throw const RideBackupException('备份文件中没有骑行记录');
    }
    final rides = <RideSession>[];
    for (var i = 0; i < ridesValue.length; i++) {
      final item = ridesValue[i];
      if (item is! Map<String, dynamic>) {
        throw RideBackupException('第 ${i + 1} 条记录已损坏');
      }
      try {
        rides.add(RideSession.fromJson(item));
      } catch (_) {
        throw RideBackupException('第 ${i + 1} 条记录已损坏');
      }
    }
    return rides;
  }

  /// 计算本机已有记录与待恢复记录的差异。
  RideRestorePlan plan(
    Iterable<RideSession> local,
    Iterable<RideSession> incoming,
  ) {
    final byId = <String, RideSession>{};
    final byFingerprint = <String, RideSession>{};
    for (final ride in local) {
      byId[ride.id] = ride;
      byFingerprint.putIfAbsent(fingerprint(ride), () => ride);
    }

    final restorable = <RideSession>[];
    final conflicts = <RideRestoreConflict>[];
    for (final ride in incoming) {
      final existing = byId[ride.id] ?? byFingerprint[fingerprint(ride)];
      if (existing != null) {
        conflicts.add(RideRestoreConflict(incoming: ride, existing: existing));
        continue;
      }
      restorable.add(ride);
      // 备份内部的重复项也要互相识别，避免一次恢复写出两条一模一样的数据。
      byId[ride.id] = ride;
      byFingerprint.putIfAbsent(fingerprint(ride), () => ride);
    }
    return RideRestorePlan(
      restorable: restorable,
      conflicts: conflicts,
    );
  }

  /// 按用户选择生成最终要落库的记录。索引与 [RideRestorePlan.conflicts] 对应。
  List<RideSession> apply(
    RideRestorePlan plan,
    Map<int, RideRestoreChoice> choices,
  ) {
    final usedIds = <String>{
      ...plan.restorable.map((r) => r.id),
      ...plan.conflicts.map((c) => c.existing.id),
    };
    final result = <RideSession>[...plan.restorable];
    for (var i = 0; i < plan.conflicts.length; i++) {
      if (choices[i] != RideRestoreChoice.rename) continue;
      final incoming = plan.conflicts[i].incoming;
      final id = _uniqueId(incoming.id, usedIds, i);
      usedIds.add(id);
      result.add(RideSession(
        id: id,
        startTime: incoming.startTime,
        endTime: incoming.endTime,
        movingSeconds: incoming.movingSeconds,
        distanceKm: incoming.distanceKm,
        avgSpeedKmh: incoming.avgSpeedKmh,
        maxSpeedKmh: incoming.maxSpeedKmh,
        ascentM: incoming.ascentM,
        descentM: incoming.descentM,
        calories: incoming.calories,
        name: '${incoming.name}$renameSuffix',
        points: incoming.points,
        avgHeartRate: incoming.avgHeartRate,
        avgCadence: incoming.avgCadence,
        avgPower: incoming.avgPower,
      ));
    }
    return result;
  }

  /// 忽略 id 和名称，用骑行时间、里程、爬升与首末点判断是不是同一段轨迹。
  /// 同一份备份重复恢复、或换手机后 id 变化，都能被识别出来。
  static String fingerprint(RideSession ride) {
    final first = ride.points.isEmpty ? null : ride.points.first;
    final last = ride.points.isEmpty ? null : ride.points.last;
    return jsonEncode(<Object?>[
      ride.startTime.millisecondsSinceEpoch,
      ride.endTime.millisecondsSinceEpoch,
      ride.distanceKm.toStringAsFixed(3),
      ride.ascentM.toStringAsFixed(1),
      ride.points.length,
      first == null
          ? null
          : <String>[
              first.lat.toStringAsFixed(5),
              first.lon.toStringAsFixed(5),
            ],
      last == null
          ? null
          : <String>[
              last.lat.toStringAsFixed(5),
              last.lon.toStringAsFixed(5),
            ],
    ]);
  }

  static String _uniqueId(String base, Set<String> used, int index) {
    final prefix = '${base}_restore';
    var candidate = '${prefix}_${DateTime.now().microsecondsSinceEpoch}_$index';
    while (used.contains(candidate)) {
      candidate = '${candidate}_';
    }
    return candidate;
  }
}

enum RideRestoreChoice { rename, skip }

class RideRestoreConflict {
  const RideRestoreConflict({
    required this.incoming,
    required this.existing,
  });

  final RideSession incoming;
  final RideSession existing;

  String get reason => incoming.id == existing.id ? '相同编号' : '相同轨迹';
}

class RideRestorePlan {
  const RideRestorePlan({
    required this.restorable,
    required this.conflicts,
  });

  /// 无冲突、可直接恢复的记录。
  final List<RideSession> restorable;

  /// 需要用户选择的冲突记录。
  final List<RideRestoreConflict> conflicts;
}

class RideBackupException implements Exception {
  const RideBackupException(this.message);

  final String message;

  @override
  String toString() => message;
}
