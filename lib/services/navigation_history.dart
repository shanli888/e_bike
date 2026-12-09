import 'dart:convert';

import 'package:flutter_tencent_map/flutter_tencent_map.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'tencent_cycling_navigation.dart';

/// 一条历史导航目的地。
///
/// 只保存地点本身，不保存规划路线：路线会随实时路况变化，重新搜索一次即可。
class NavigationHistoryEntry {
  const NavigationHistoryEntry({
    required this.name,
    required this.address,
    required this.latitude,
    required this.longitude,
    required this.usedAt,
  });

  final String name;
  final String address;
  final double latitude;
  final double longitude;
  final DateTime usedAt;

  CyclingDestination get destination => CyclingDestination(
        name,
        address,
        LatLng(latitude, longitude),
      );

  Map<String, dynamic> toJson() => {
        'name': name,
        'address': address,
        'latitude': latitude,
        'longitude': longitude,
        'usedAt': usedAt.toIso8601String(),
      };

  static NavigationHistoryEntry? fromJson(Map<String, dynamic> json) {
    final name = json['name'];
    final latitude = json['latitude'];
    final longitude = json['longitude'];
    if (name is! String || name.trim().isEmpty) return null;
    if (latitude is! num || longitude is! num) return null;
    if (latitude < -90 || latitude > 90 || longitude < -180 || longitude > 180) {
      return null;
    }
    final address = json['address'];
    final usedAt = DateTime.tryParse(json['usedAt'] as String? ?? '');
    return NavigationHistoryEntry(
      name: name,
      address: address is String ? address : '',
      latitude: latitude.toDouble(),
      longitude: longitude.toDouble(),
      usedAt: usedAt ?? DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}

/// 导航搜索面板的本地历史：最近选择过的目的地 + 最近输入过的关键词。
///
/// 数据存在 SharedPreferences，无登录、纯离线；所有读写都吞掉异常，
/// 存储不可用时搜索面板仍然正常工作，只是没有历史。
class NavigationHistory {
  const NavigationHistory._();

  static const NavigationHistory instance = NavigationHistory._();

  static const String destinationKey = 'navigation_destination_history_v1';
  static const String keywordKey = 'navigation_keyword_history_v1';
  static const int maxEntries = 8;

  /// 同一地点：名称/地址一致且坐标差小于约 1 米。
  static bool _samePlace(NavigationHistoryEntry a, NavigationHistoryEntry b) =>
      a.name == b.name &&
      a.address == b.address &&
      (a.latitude - b.latitude).abs() < 0.00001 &&
      (a.longitude - b.longitude).abs() < 0.00001;

  Future<List<NavigationHistoryEntry>> loadDestinations() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final entries = <NavigationHistoryEntry>[];
      for (final raw in prefs.getStringList(destinationKey) ?? const []) {
        final decoded = jsonDecode(raw);
        if (decoded is! Map<String, dynamic>) continue;
        final entry = NavigationHistoryEntry.fromJson(decoded);
        if (entry != null) entries.add(entry);
      }
      entries.sort((a, b) => b.usedAt.compareTo(a.usedAt));
      return entries.take(maxEntries).toList();
    } catch (_) {
      return const <NavigationHistoryEntry>[];
    }
  }

  Future<List<String>> loadKeywords() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return (prefs.getStringList(keywordKey) ?? const [])
          .map((keyword) => keyword.trim())
          .where((keyword) => keyword.isNotEmpty)
          .take(maxEntries)
          .toList();
    } catch (_) {
      return const <String>[];
    }
  }

  /// 记住一次目的地选择；同名同址同坐标的旧记录会移到最前，不去重堆积。
  Future<void> rememberDestination(
    CyclingDestination destination, {
    DateTime? usedAt,
  }) async {
    try {
      final name = destination.name.trim();
      if (name.isEmpty) return;
      final prefs = await SharedPreferences.getInstance();
      final entries = await loadDestinations();
      final fresh = NavigationHistoryEntry(
        name: name,
        address: destination.address.trim(),
        latitude: destination.position.latitude,
        longitude: destination.position.longitude,
        usedAt: usedAt ?? DateTime.now(),
      );
      final kept = entries.where((entry) => !_samePlace(entry, fresh)).toList();
      kept.insert(0, fresh);
      await prefs.setStringList(
        destinationKey,
        kept
            .take(maxEntries)
            .map((entry) => jsonEncode(entry.toJson()))
            .toList(),
      );
    } catch (_) {
      // 存储失败不影响导航。
    }
  }

  Future<void> rememberKeyword(String keyword) async {
    try {
      final trimmed = keyword.trim();
      if (trimmed.isEmpty) return;
      final prefs = await SharedPreferences.getInstance();
      final keywords = await loadKeywords();
      final kept = keywords
          .where((item) => item.toLowerCase() != trimmed.toLowerCase())
          .toList();
      kept.insert(0, trimmed);
      await prefs.setStringList(keywordKey, kept.take(maxEntries).toList());
    } catch (_) {
      // 存储失败不影响搜索。
    }
  }

  Future<void> removeDestination(NavigationHistoryEntry entry) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final entries = await loadDestinations();
      final kept = entries
          .where((item) => !_samePlace(item, entry))
          .map((item) => jsonEncode(item.toJson()))
          .toList();
      await prefs.setStringList(destinationKey, kept);
    } catch (_) {
      // 存储失败不影响搜索。
    }
  }

  Future<void> clearDestinations() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(destinationKey);
    } catch (_) {
      // 存储失败不影响搜索。
    }
  }

  Future<void> clearKeywords() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(keywordKey);
    } catch (_) {
      // 存储失败不影响搜索。
    }
  }
}
