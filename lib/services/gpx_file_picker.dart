import 'package:flutter/services.dart';

/// 用户选中的 GPX 文件内容（由平台层读出，避免 Android URI 在 Dart 侧失效）。
class GpxPickedFile {
  const GpxPickedFile({required this.name, required this.content});

  final String name;
  final String content;
}

/// 文件选择抽象，便于测试注入假实现。
abstract class GpxFilePicker {
  Future<GpxPickedFile?> pickGpx();
  Future<bool> saveGpx(String suggestedName, String content);
}

/// 通过 Android Storage Access Framework 选择/保存 GPX，不需要存储权限。
class GpxPlatformFilePicker implements GpxFilePicker {
  const GpxPlatformFilePicker();

  static const channel = MethodChannel('bike_computer/gpx');

  @override
  Future<GpxPickedFile?> pickGpx() async {
    try {
      final result = await channel.invokeMapMethod<String, Object>('pickGpx');
      if (result == null) return null; // 用户取消
      final name = result['name'] as String? ?? 'import.gpx';
      final content = result['content'] as String? ?? '';
      return GpxPickedFile(name: name, content: content);
    } on PlatformException catch (e) {
      throw GpxFileException(e.message ?? '读取文件失败');
    } on MissingPluginException {
      throw const GpxFileException('当前平台不支持 GPX 文件选择');
    }
  }

  @override
  Future<bool> saveGpx(String suggestedName, String content) async {
    try {
      final saved = await channel.invokeMethod<bool>('saveGpx', {
        'suggestedName': suggestedName,
        'content': content,
      });
      return saved ?? false;
    } on PlatformException catch (e) {
      throw GpxFileException(e.message ?? '保存文件失败');
    } on MissingPluginException {
      throw const GpxFileException('当前平台不支持 GPX 文件保存');
    }
  }
}

class GpxFileException implements Exception {
  const GpxFileException(this.message);

  final String message;

  @override
  String toString() => message;
}
