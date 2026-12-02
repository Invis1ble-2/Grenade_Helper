import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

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
  static bool _ioBusy = false;
  static final Queue<({Completer<void> completer, Zone zone})> _ioWaiters =
      Queue<({Completer<void> completer, Zone zone})>();

  final LanSyncTombstoneBaselineStore _tombstoneBaselineStore =
      const LanSyncTombstoneBaselineStore();

  // 按调用方 Zone 串行化本地读写，防止并发读改写覆盖
  static Future<T> _enqueueIo<T>(Future<T> Function() action) async {
    if (_ioBusy) {
      final waiter = (completer: Completer<void>(), zone: Zone.current);
      _ioWaiters.addLast(waiter);
      await waiter.completer.future;
    } else {
      _ioBusy = true;
    }
    try {
      return await action();
    } finally {
      _releaseIoLock();
    }
  }

  static void _releaseIoLock() {
    while (_ioWaiters.isNotEmpty) {
      final next = _ioWaiters.removeFirst();
      if (next.completer.isCompleted) continue;
      try {
        next.zone.run(next.completer.complete);
        return;
      } catch (_) {
        if (!next.completer.isCompleted) {
          next.completer.complete();
          return;
        }
      }
    }
    _ioBusy = false;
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
