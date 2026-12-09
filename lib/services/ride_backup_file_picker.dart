import 'package:flutter/services.dart';

/// 用户选中的备份文件内容（由平台层读出，避免 Android URI 在 Dart 侧失效）。
class RideBackupPickedFile {
  const RideBackupPickedFile({required this.name, required this.content});

  final String name;
  final String content;
}

/// 备份文件选择抽象，便于测试注入假实现。
abstract class RideBackupFilePicker {
  Future<RideBackupPickedFile?> pickBackup();
  Future<bool> saveBackup(String suggestedName, String content);
}

/// 通过 Android Storage Access Framework 选择/保存备份，不需要存储权限。
class RideBackupPlatformFilePicker implements RideBackupFilePicker {
  const RideBackupPlatformFilePicker();

  static const channel = MethodChannel('bike_computer/backup');

  @override
  Future<RideBackupPickedFile?> pickBackup() async {
    try {
      final result = await channel.invokeMapMethod<String, Object>('pickBackup');
      if (result == null) return null; // 用户取消
      return RideBackupPickedFile(
        name: result['name'] as String? ?? 'backup.json',
        content: result['content'] as String? ?? '',
      );
    } on PlatformException catch (e) {
      throw RideBackupFileException(e.message ?? '读取备份文件失败');
    } on MissingPluginException {
      throw const RideBackupFileException('当前平台不支持备份文件选择');
    }
  }

  @override
  Future<bool> saveBackup(String suggestedName, String content) async {
    try {
      final saved = await channel.invokeMethod<bool>('saveBackup', {
        'suggestedName': suggestedName,
        'content': content,
      });
      return saved ?? false;
    } on PlatformException catch (e) {
      throw RideBackupFileException(e.message ?? '保存备份文件失败');
    } on MissingPluginException {
      throw const RideBackupFileException('当前平台不支持备份文件保存');
    }
  }
}

class RideBackupFileException implements Exception {
  const RideBackupFileException(this.message);

  final String message;

  @override
  String toString() => message;
}
