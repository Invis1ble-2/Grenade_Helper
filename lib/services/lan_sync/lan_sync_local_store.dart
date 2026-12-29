import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../utils/async_serial_locks.dart';
import '../../utils/isar_lifecycle_guards.dart' show resolveMonotonicTimestamp;
import 'store/lan_sync_store_codec.dart';
import 'store/lan_sync_store_models.dart';
import 'store/lan_sync_tombstone_baseline_store.dart';

export 'store/lan_sync_store_models.dart'
    show
        LanSyncAckedMapBaselineEntry,
        LanSyncBaselineDebugMapEntry,
        LanSyncBaselineDebugPeerInfo,
        LanSyncEntityTombstoneEntry,
        LanSyncEntityTombstoneType,
        LanSyncGrenadeTombstoneEntry,
        LanSyncHistoryEntry,
        LanSyncPeerEntry,
        LanSyncTombstoneStats;

/// 局域网同步本地持久化存储门面
class LanSyncLocalStore {
  static const _peersKey = 'lan_sync_peers_v1';
  static const _historyKey = 'lan_sync_history_v1';
  static const _stableNodeIdKey = 'lan_sync_stable_node_id_v1';
  static const _receiveSilentImportEnabledKey =
      'lan_sync_receive_silent_import_enabled_v1';
  static const _historyLimit = 120;
  static final _ioMutex = ZoneAwareMutex();

  final LanSyncTombstoneBaselineStore _tombstoneBaselineStore =
      const LanSyncTombstoneBaselineStore();

  static Future<T> _enqueueIo<T>(Future<T> Function() action) =>
      _ioMutex.run(action);

  static String maxMsLookupKey(String entityType, String entityKey) =>
      '$entityType::${entityKey.trim().toLowerCase()}';

  /// 解析并返回一个严格单调递增的本地时间戳。
  static Future<DateTime> resolveMonotonicDateTime({
    int? candidateMs,
    String mapName = '',
    Iterable<int> strictlyAfterMs = const <int>[],
    Iterable<String> entityTypes = const <String>[],
    Iterable<String> entityKeys = const <String>[],
  }) async {
    final resolvedMs =
        await LanSyncLocalStore().resolveMonotonicEntityTimestampMs(
      candidateMs: candidateMs ?? DateTime.now().millisecondsSinceEpoch,
      mapName: mapName,
      strictlyAfterMs: strictlyAfterMs,
      entityTypes: entityTypes,
      entityKeys: entityKeys,
    );
    return DateTime.fromMillisecondsSinceEpoch(resolvedMs);
  }

  Future<String> loadOrCreateStableNodeId() {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      final existing =
          LanSyncStoreCodec.readTrimmedString(prefs.get(_stableNodeIdKey));
      if (existing.isNotEmpty) return existing;
      final created = 'node_${const Uuid().v4()}';
      await prefs.setString(_stableNodeIdKey, created);
      return created;
    });
  }

  Future<void> cleanupLegacySyncState() =>
      _tombstoneBaselineStore.cleanupLegacySyncState();

  Future<Map<String, String>> loadAckedMapBaselineIds({
    required String peerNodeId,
    required Iterable<String> mapKeys,
  }) =>
      _tombstoneBaselineStore.loadAckedMapBaselineIds(
        peerNodeId: peerNodeId,
        mapKeys: mapKeys,
      );

  Future<Map<String, LanSyncAckedMapBaselineEntry>>
      loadAckedMapBaselineEntries({
    required String peerNodeId,
    required Iterable<String> mapKeys,
  }) =>
          _tombstoneBaselineStore.loadAckedMapBaselineEntries(
            peerNodeId: peerNodeId,
            mapKeys: mapKeys,
          );

  Future<bool> hasAckedMapBaselines({
    required String peerNodeId,
    required Iterable<String> mapKeys,
  }) =>
      _tombstoneBaselineStore.hasAckedMapBaselines(
        peerNodeId: peerNodeId,
        mapKeys: mapKeys,
      );

  Future<void> upsertAckedMapBaselines({
    required String peerNodeId,
    required Iterable<String> mapKeys,
    String? baselineId,
  }) =>
      _tombstoneBaselineStore.upsertAckedMapBaselines(
        peerNodeId: peerNodeId,
        mapKeys: mapKeys,
        baselineId: baselineId,
      );

  Future<Map<String, Map<String, String>>> loadMapBaselineSnapshots({
    required String peerNodeId,
    required Iterable<String> mapKeys,
    Map<String, String>? expectedBaselineIds,
  }) =>
      _tombstoneBaselineStore.loadMapBaselineSnapshots(
        peerNodeId: peerNodeId,
        mapKeys: mapKeys,
        expectedBaselineIds: expectedBaselineIds,
      );

  Future<void> upsertMapBaselineSnapshots({
    required String peerNodeId,
    required Map<String, Map<String, String>> mapDigests,
    required String baselineId,
  }) =>
      _tombstoneBaselineStore.upsertMapBaselineSnapshots(
        peerNodeId: peerNodeId,
        mapDigests: mapDigests,
        baselineId: baselineId,
      );

  Future<void> upsertGrenadeTombstones(
    Iterable<LanSyncGrenadeTombstoneEntry> tombstones,
  ) =>
      _tombstoneBaselineStore.upsertGrenadeTombstones(tombstones);

  Future<Map<String, LanSyncGrenadeTombstoneEntry>> loadGrenadeTombstones({
    Iterable<String>? uniqueIds,
    Iterable<String>? mapKeys,
  }) =>
      _tombstoneBaselineStore.loadGrenadeTombstones(
        uniqueIds: uniqueIds,
        mapKeys: mapKeys,
      );

  Future<void> removeGrenadeTombstones(
    Iterable<String> uniqueIds, {
    Map<String, int>? entityUpdatedAtMsById,
    int? maxDeletedAtMs,
  }) =>
      _tombstoneBaselineStore.removeGrenadeTombstones(
        uniqueIds,
        entityUpdatedAtMsById: entityUpdatedAtMsById,
        maxDeletedAtMs: maxDeletedAtMs,
      );

  Future<void> upsertEntityTombstones(
    Iterable<LanSyncEntityTombstoneEntry> tombstones,
  ) =>
      _tombstoneBaselineStore.upsertEntityTombstones(tombstones);

  Future<Map<String, LanSyncEntityTombstoneEntry>> loadEntityTombstones({
    Iterable<String>? entityTypes,
    Iterable<String>? entityKeys,
    Iterable<String>? mapKeys,
  }) =>
      _tombstoneBaselineStore.loadEntityTombstones(
        entityTypes: entityTypes,
        entityKeys: entityKeys,
        mapKeys: mapKeys,
      );

  Future<void> removeEntityTombstones(
    Iterable<({String entityType, String entityKey, String mapName})> keys, {
    Map<String, int>? entityUpdatedAtMsByScopedKey,
    int? maxDeletedAtMs,
  }) =>
      _tombstoneBaselineStore.removeEntityTombstones(
        keys,
        entityUpdatedAtMsByScopedKey: entityUpdatedAtMsByScopedKey,
        maxDeletedAtMs: maxDeletedAtMs,
      );

  // 批量按实体最大更新时间清理已过期墓碑，统一去重作用域键
  Future<void> removeStaleEntityTombstones(
    Iterable<
            ({
              String entityType,
              String entityKey,
              String mapName,
              int updatedAtMs,
            })>
        targets,
  ) async {
    final removeTargets =
        <({String entityType, String entityKey, String mapName})>[];
    final maxMsByScopedKey = <String, int>{};
    for (final item in targets) {
      final key = item.entityKey.trim();
      final mapName = item.mapName.trim();
      if (key.isEmpty || mapName.isEmpty) continue;
      final scopedKey = LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
        item.entityType,
        key,
        mapName,
      );
      final prev = maxMsByScopedKey[scopedKey];
      if (prev == null) {
        removeTargets.add((
          entityType: item.entityType,
          entityKey: key,
          mapName: mapName,
        ));
        maxMsByScopedKey[scopedKey] = item.updatedAtMs;
      } else if (item.updatedAtMs > prev) {
        maxMsByScopedKey[scopedKey] = item.updatedAtMs;
      }
    }
    if (removeTargets.isEmpty) return;
    await removeEntityTombstones(
      removeTargets,
      entityUpdatedAtMsByScopedKey: maxMsByScopedKey,
    );
  }

  // 查询指定地图下各实体的最新删除墓碑时间戳（键为 entityType::entityKey）
  Future<Map<String, int>> loadEntityTombstoneMaxMsByKey({
    required String mapName,
    required Iterable<String> entityTypes,
    Iterable<String>? entityKeys,
  }) async {
    final trimmedMap = mapName.trim();
    if (trimmedMap.isEmpty) return const {};
    final types = entityTypes.toSet();
    if (types.isEmpty) return const {};
    final normalizedKeys =
        entityKeys?.map((k) => k.trim()).where((k) => k.isNotEmpty).toSet();
    if (entityKeys != null &&
        (normalizedKeys == null || normalizedKeys.isEmpty)) {
      return const {};
    }
    try {
      final tombstones = await loadEntityTombstones(
        entityTypes: types,
        entityKeys: normalizedKeys,
        mapKeys: [trimmedMap],
      );
      final result = <String, int>{};
      for (final entry in tombstones.values) {
        final key = maxMsLookupKey(entry.entityType, entry.entityKey);
        final prev = result[key];
        if (prev == null || entry.deletedAt > prev) {
          result[key] = entry.deletedAt;
        }
      }
      return result;
    } catch (_) {
      return const {};
    }
  }

  // 解析严格晚于实体原更新时间与既有墓碑的单调时间戳
  Future<int> resolveMonotonicEntityTimestampMs({
    required int candidateMs,
    required String mapName,
    Iterable<int> strictlyAfterMs = const [],
    Iterable<String> entityTypes = const [],
    Iterable<String> entityKeys = const [],
  }) async {
    final existingMaxMs = await loadEntityTombstoneMaxMsByKey(
      mapName: mapName,
      entityTypes: entityTypes,
      entityKeys: entityKeys,
    );
    return resolveMonotonicTimestamp(
      candidate: DateTime.fromMillisecondsSinceEpoch(candidateMs),
      strictlyAfterMs: [...strictlyAfterMs, ...existingMaxMs.values],
    ).millisecondsSinceEpoch;
  }

  Future<void> cleanupSyncTombstones() =>
      _tombstoneBaselineStore.cleanupSyncTombstones();

  Future<LanSyncTombstoneStats> loadTombstoneStats() =>
      _tombstoneBaselineStore.loadTombstoneStats();

  Future<List<LanSyncBaselineDebugPeerInfo>> loadBaselineDebugPeers() =>
      _tombstoneBaselineStore.loadBaselineDebugPeers();

  static List<T> _decodeValidEntries<T>(
    SharedPreferences prefs,
    String key,
    T Function(Map<String, dynamic> json) fromJson,
    bool Function(T entry) isValid,
  ) {
    final result = <T>[];
    final raw = LanSyncStoreCodec.readStringOrNull(prefs.get(key));
    for (final item in LanSyncStoreCodec.decodeStoredObjectList(raw)) {
      try {
        final entry = fromJson(item);
        if (isValid(entry)) {
          result.add(entry);
        }
      } catch (_) {}
    }
    return result;
  }

  Future<List<LanSyncPeerEntry>> loadPeers() {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      final peers = _decodeValidEntries(
        prefs,
        _peersKey,
        LanSyncPeerEntry.fromJson,
        (e) => e.id.isNotEmpty && e.host.isNotEmpty,
      );
      peers.sort((a, b) {
        final aUsed = a.lastUsedAt ?? a.updatedAt;
        final bUsed = b.lastUsedAt ?? b.updatedAt;
        return bUsed.compareTo(aUsed);
      });
      return peers;
    });
  }

  Future<void> savePeers(List<LanSyncPeerEntry> peers) {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _peersKey,
        jsonEncode(peers.map((e) => e.toJson()).toList(growable: false)),
      );
    });
  }

  List<LanSyncHistoryEntry> _loadHistoryUnlocked(SharedPreferences prefs) {
    final logs = _decodeValidEntries(
      prefs,
      _historyKey,
      LanSyncHistoryEntry.fromJson,
      (e) => e.id.isNotEmpty,
    );
    logs.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return logs;
  }

  Future<List<LanSyncHistoryEntry>> loadHistory() {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      return _loadHistoryUnlocked(prefs);
    });
  }

  Future<List<LanSyncHistoryEntry>> appendHistory(
    LanSyncHistoryEntry entry,
  ) {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      final current = _loadHistoryUnlocked(prefs);
      final next = [entry, ...current];
      if (next.length > _historyLimit) {
        next.removeRange(_historyLimit, next.length);
      }
      await prefs.setString(
        _historyKey,
        jsonEncode(next.map((e) => e.toJson()).toList(growable: false)),
      );
      return next;
    });
  }

  Future<void> clearHistory() {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_historyKey);
    });
  }

  Future<bool> loadReceiveSilentImportEnabled() {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      return LanSyncStoreCodec.readBool(
        prefs.get(_receiveSilentImportEnabledKey),
        fallback: false,
      );
    });
  }

  Future<void> saveReceiveSilentImportEnabled(bool enabled) {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_receiveSilentImportEnabledKey, enabled);
    });
  }
}
