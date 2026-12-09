import 'package:bike_computer/models/ride_record.dart';
import 'package:bike_computer/services/ride_backup.dart';
import 'package:flutter_test/flutter_test.dart';

RideSession _ride({
  String id = 'r1',
  String name = '午后骑行',
  DateTime? start,
  double distanceKm = 12.68,
  double ascentM = 186,
}) {
  final startTime = start ?? DateTime(2026, 11, 21, 17, 14);
  return RideSession(
    id: id,
    startTime: startTime,
    endTime: startTime.add(const Duration(hours: 1)),
    movingSeconds: 1938,
    distanceKm: distanceKm,
    avgSpeedKmh: 23.5,
    maxSpeedKmh: 38.2,
    ascentM: ascentM,
    descentM: 180,
    calories: 428,
    name: name,
    points: [
      RidePoint(
          lat: 31.23,
          lon: 121.47,
          alt: 12,
          t: startTime,
          speedKmh: 18),
      RidePoint(
          lat: 31.24,
          lon: 121.48,
          alt: 30,
          t: startTime.add(const Duration(minutes: 1)),
          speedKmh: 22),
    ],
    avgHeartRate: 142,
    avgCadence: 88,
    avgPower: 210,
  );
}

void main() {
  group('RideBackup 备份文件', () {
    test('导出后解析能还原全部字段与轨迹点', () {
      final backup = RideBackup();
      final ride = _ride();
      final parsed = backup.parse(backup.export([ride]));

      expect(parsed, hasLength(1));
      final restored = parsed.single;
      expect(restored.id, ride.id);
      expect(restored.name, ride.name);
      expect(restored.startTime, ride.startTime);
      expect(restored.distanceKm, ride.distanceKm);
      expect(restored.ascentM, ride.ascentM);
      expect(restored.points, hasLength(2));
      expect(restored.points.last.speedKmh, 22);
      expect(restored.avgHeartRate, 142);
      expect(restored.avgCadence, 88);
      expect(restored.avgPower, 210);
    });

    test('拒绝非备份文件、较新版本和损坏记录', () {
      final backup = RideBackup();
      expect(() => backup.parse('not json'), throwsA(isA<RideBackupException>()));
      expect(
        () => backup.parse('{"format":"other","version":1,"rides":[]}'),
        throwsA(isA<RideBackupException>()),
      );
      expect(
        () => backup.parse(
            '{"format":"${RideBackup.format}","version":99,"rides":[]}'),
        throwsA(isA<RideBackupException>()),
      );
      expect(
        () => backup.parse(
            '{"format":"${RideBackup.format}","version":1,"rides":[{"id":"x"}]}'),
        throwsA(isA<RideBackupException>()),
      );
    });
  });

  group('RideBackup 冲突判定与恢复', () {
    test('相同 id 判为冲突，未冲突记录直接恢复', () {
      final backup = RideBackup();
      final local = _ride(id: 'same', name: '原名');
      final sameId = _ride(id: 'same', name: '备份里的名字');
      final fresh = _ride(id: 'new', name: '新骑行', distanceKm: 5.4);

      final plan = backup.plan([local], [sameId, fresh]);

      expect(plan.conflicts, hasLength(1));
      expect(plan.conflicts.single.reason, '相同编号');
      expect(plan.restorable.map((r) => r.id), ['new']);
      expect(backup.apply(plan, const {}).map((r) => r.id), ['new']);
    });

    test('id 不同但时间与轨迹相同也判为冲突', () {
      final backup = RideBackup();
      final local = _ride(id: 'local-id', name: '本机名字');
      final incoming = _ride(id: 'backup-id', name: '备份名字');

      final plan = backup.plan([local], [incoming]);

      expect(plan.restorable, isEmpty);
      expect(plan.conflicts, hasLength(1));
      expect(plan.conflicts.single.reason, '相同轨迹');
    });

    test('跳过冲突不写入；重命名保留数据并生成唯一 id 与名称', () {
      final backup = RideBackup();
      final local = _ride(id: 'local-id', name: '本机名字');
      final incoming = _ride(id: 'backup-id', name: '备份名字');
      final plan = backup.plan([local], [incoming]);

      final skipped = backup.apply(plan, {0: RideRestoreChoice.skip});
      expect(skipped, isEmpty);

      final renamed = backup.apply(plan, {0: RideRestoreChoice.rename}).single;
      expect(renamed.id, isNot(incoming.id));
      expect(renamed.id, isNot(local.id));
      expect(renamed.name, '备份名字${RideBackup.renameSuffix}');
      expect(renamed.distanceKm, incoming.distanceKm);
      expect(renamed.points, hasLength(incoming.points.length));
      expect(renamed.avgPower, 210);
    });

    test('重命名后再次恢复仍识别为冲突，可继续跳过', () {
      final backup = RideBackup();
      final local = _ride(id: 'local-id');
      final incoming = _ride(id: 'backup-id');
      final firstPlan = backup.plan([local], [incoming]);
      final renamed = backup
          .apply(firstPlan, {0: RideRestoreChoice.rename})
          .single;

      final secondPlan = backup.plan([local, renamed], [incoming]);
      expect(secondPlan.restorable, isEmpty);
      expect(secondPlan.conflicts, hasLength(1));
      expect(backup.apply(secondPlan, {0: RideRestoreChoice.skip}), isEmpty);
    });

    test('重复的备份记录不会在一次恢复中写出两条', () {
      final backup = RideBackup();
      final ride = _ride(id: 'r1');
      final plan = backup.plan([], [ride, ride]);

      expect(plan.restorable, hasLength(1));
      expect(plan.conflicts, hasLength(1));
      final renamed = backup.apply(plan, {0: RideRestoreChoice.rename});
      expect(renamed, hasLength(2));
      expect(renamed.map((r) => r.id).toSet(), hasLength(2));
    });
  });
}
