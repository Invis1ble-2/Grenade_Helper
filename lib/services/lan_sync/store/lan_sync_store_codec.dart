import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 本地同步存储的 JSON 编解码与墓碑裁剪纯辅助工具
abstract final class LanSyncStoreCodec {
  static const int syncTombstoneRetentionDays = 90;

  static String entityTombstoneCompositeKey(
    String entityType,
    String entityKey,
  ) {
    return '${entityType.trim()}|${entityKey.trim().toLowerCase()}';
  }

  static String disambiguatedEntityTombstoneKey(
    String entityType,
    String entityKey,
    String mapName,
  ) {
    return '${entityType.trim()}|${mapName.trim().toLowerCase()}|${entityKey.trim().toLowerCase()}';
  }

  static String scopedEntityTombstoneStorageKey(
    String entityType,
    String entityKey,
    String mapName,
  ) {
    return 'scoped:${disambiguatedEntityTombstoneKey(entityType, entityKey, mapName)}';
  }

  static int tombstoneCutoffMs() {
    return DateTime.now()
        .subtract(const Duration(days: syncTombstoneRetentionDays))
        .millisecondsSinceEpoch;
  }

  static String? readStringOrNull(Object? raw) {
    return raw is String ? raw : null;
  }

  static String readTrimmedString(Object? raw, {String fallback = ''}) {
    return raw is String ? raw.trim() : fallback;
  }

  static int? readFiniteIntOrNull(Object? raw) {
    if (raw is int) return raw;
    if (raw is num && raw.isFinite) return raw.toInt();
    return null;
  }

  static int readFiniteInt(Object? raw, {required int fallback}) {
    return readFiniteIntOrNull(raw) ?? fallback;
  }

  static bool readBool(Object? raw, {required bool fallback}) {
    return raw is bool ? raw : fallback;
  }

  static Map<String, dynamic> toStringKeyMap(Object? raw) {
    if (raw is! Map) return <String, dynamic>{};
    return {
      for (final entry in raw.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
  }

  static Set<String> normalizeNonEmptySet(Iterable<String>? values) {
    if (values == null) return const {};
    return values.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
  }

  static Map<String, dynamic> decodeStoredMap(String? raw) {
    if (raw == null || raw.trim().isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(raw);
      return toStringKeyMap(decoded);
    } catch (_) {}
    return <String, dynamic>{};
  }

  static List<Map<String, dynamic>> decodeStoredObjectList(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map(toStringKeyMap)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  static Map<String, dynamic> pruneRawTombstoneMap(
    Map<String, dynamic> source, {
    required int maxEntries,
  }) {
    if (maxEntries <= 0) return <String, dynamic>{};
    final cutoffMs = tombstoneCutoffMs();
    final entries =
        <({String key, Map<String, dynamic> value, int deletedAt})>[];
    for (final rawEntry in source.entries) {
      if (rawEntry.value is! Map) continue;
      final value = toStringKeyMap(rawEntry.value);
      final deletedAt = readFiniteIntOrNull(value['deletedAt']);
      if (deletedAt == null || deletedAt < cutoffMs) continue;
      value['deletedAt'] = deletedAt;
      entries.add((key: rawEntry.key, value: value, deletedAt: deletedAt));
    }
    entries.sort((a, b) => b.deletedAt.compareTo(a.deletedAt));
    if (entries.length > maxEntries) {
      entries.removeRange(maxEntries, entries.length);
    }
    return {
      for (final entry in entries) entry.key: entry.value,
    };
  }

  static Future<void> updatePeerScopedMap(
    SharedPreferences prefs, {
    required String storageKey,
    required String peerKey,
    required void Function(Map<String, dynamic> peerMap) update,
  }) async {
    final all = decodeStoredMap(readStringOrNull(prefs.get(storageKey)));
    final peerMap = toStringKeyMap(all[peerKey]);
    update(peerMap);
    all[peerKey] = peerMap;
    await prefs.setString(storageKey, jsonEncode(all));
  }
}
