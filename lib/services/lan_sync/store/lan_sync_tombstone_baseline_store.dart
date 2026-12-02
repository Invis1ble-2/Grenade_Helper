import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

import 'lan_sync_store_codec.dart';
import 'lan_sync_store_models.dart';

/// 局域网同步墓碑与地图基线存储委托
class LanSyncTombstoneBaselineStore {
  static const _ackedMapBaselinesKey = 'lan_sync_acked_map_baselines_v1';
  static const _mapBaselineSnapshotsKey = 'lan_sync_map_baseline_snapshots_v1';
  static const _grenadeTombstonesKey = 'lan_sync_grenade_tombstones_v1';
  static const _entityTombstonesKey = 'lan_sync_entity_tombstones_v1';
  static const _maxGrenadeTombstones = 4000;
  static const _maxEntityTombstones = 4000;
  static bool _ioBusy = false;
  static final Queue<({Completer<void> completer, Zone zone})> _ioWaiters =
      Queue<({Completer<void> completer, Zone zone})>();

  const LanSyncTombstoneBaselineStore();

  // 使用显式互斥队列按调用方 Zone 唤醒，避免空闲时残留跨 Zone Future 引用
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

  static Map<String, dynamic> _decodePrefsMap(
    SharedPreferences prefs,
    String key,
  ) {
    return LanSyncStoreCodec.decodeStoredMap(
      LanSyncStoreCodec.readStringOrNull(prefs.get(key)),
    );
  }

  Future<void> cleanupLegacySyncState() {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_ackedMapBaselinesKey);
      await prefs.remove(_mapBaselineSnapshotsKey);
    });
  }

  Future<Map<String, String>> loadAckedMapBaselineIds({
    required String peerNodeId,
    required Iterable<String> mapKeys,
  }) async {
    final entries = await loadAckedMapBaselineEntries(
      peerNodeId: peerNodeId,
      mapKeys: mapKeys,
    );
    return {
      for (final entry in entries.entries) entry.key: entry.value.baselineId,
    };
  }

  Future<Map<String, LanSyncAckedMapBaselineEntry>>
      loadAckedMapBaselineEntries({
    required String peerNodeId,
    required Iterable<String> mapKeys,
  }) {
    return _enqueueIo(() async {
      final peerKey = peerNodeId.trim();
      final keys = LanSyncStoreCodec.normalizeNonEmptySet(mapKeys);
      if (peerKey.isEmpty || keys.isEmpty) return const {};

      final prefs = await SharedPreferences.getInstance();
      final all = _decodePrefsMap(prefs, _ackedMapBaselinesKey);
      final peerMap = LanSyncStoreCodec.toStringKeyMap(all[peerKey]);
      if (peerMap.isEmpty) return const {};

      final result = <String, LanSyncAckedMapBaselineEntry>{};
      for (final mapKey in keys) {
        final rawEntry = peerMap[mapKey];
        if (rawEntry is! Map) continue;
        final entry = LanSyncStoreCodec.toStringKeyMap(rawEntry);
        final baselineId =
            LanSyncStoreCodec.readTrimmedString(entry['baselineId']);
        final updatedAtMs =
            LanSyncStoreCodec.readFiniteInt(entry['updatedAtMs'], fallback: 0);
        if (baselineId.isNotEmpty) {
          result[mapKey] = LanSyncAckedMapBaselineEntry(
            baselineId: baselineId,
            updatedAtMs: updatedAtMs,
          );
        }
      }
      return result;
    });
  }

  Future<bool> hasAckedMapBaselines({
    required String peerNodeId,
    required Iterable<String> mapKeys,
  }) async {
    final keys = LanSyncStoreCodec.normalizeNonEmptySet(mapKeys);
    if (keys.isEmpty) return false;
    final map = await loadAckedMapBaselineIds(
      peerNodeId: peerNodeId,
      mapKeys: keys,
    );
    return map.length == keys.length;
  }

  Future<void> upsertAckedMapBaselines({
    required String peerNodeId,
    required Iterable<String> mapKeys,
    String? baselineId,
  }) {
    return _enqueueIo(() async {
      final peerKey = peerNodeId.trim();
      final keys = LanSyncStoreCodec.normalizeNonEmptySet(mapKeys);
      if (peerKey.isEmpty || keys.isEmpty) return;

      final prefs = await SharedPreferences.getInstance();
      final nextBaselineId =
          (baselineId ?? 'bl_${DateTime.now().microsecondsSinceEpoch}').trim();
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      await LanSyncStoreCodec.updatePeerScopedMap(
        prefs,
        storageKey: _ackedMapBaselinesKey,
        peerKey: peerKey,
        update: (peerMap) {
          for (final mapKey in keys) {
            peerMap[mapKey] = {
              'baselineId': nextBaselineId,
              'updatedAtMs': nowMs,
            };
          }
        },
      );
    });
  }

  Future<Map<String, Map<String, String>>> loadMapBaselineSnapshots({
    required String peerNodeId,
    required Iterable<String> mapKeys,
    Map<String, String>? expectedBaselineIds,
  }) {
    return _enqueueIo(() async {
      final peerKey = peerNodeId.trim();
      final keys = LanSyncStoreCodec.normalizeNonEmptySet(mapKeys);
      if (peerKey.isEmpty || keys.isEmpty) return const {};

      final prefs = await SharedPreferences.getInstance();
      final all = _decodePrefsMap(prefs, _mapBaselineSnapshotsKey);
      final peerMap = LanSyncStoreCodec.toStringKeyMap(all[peerKey]);
      if (peerMap.isEmpty) return const {};

      final result = <String, Map<String, String>>{};
      for (final mapKey in keys) {
        final entry = LanSyncStoreCodec.toStringKeyMap(peerMap[mapKey]);
        if (entry.isEmpty) continue;

        final expectedBaselineId = (expectedBaselineIds?[mapKey] ?? '').trim();
        if (expectedBaselineId.isNotEmpty) {
          final currentBaselineId =
              LanSyncStoreCodec.readTrimmedString(entry['baselineId']);
          if (currentBaselineId != expectedBaselineId) continue;
        }

        final digestsRaw = entry['grenadeDigests'];
        if (digestsRaw is! Map) continue;
        final digests = <String, String>{};
        for (final e in LanSyncStoreCodec.toStringKeyMap(digestsRaw).entries) {
          final key = e.key.trim();
          final value = LanSyncStoreCodec.readTrimmedString(e.value);
          if (key.isEmpty || value.isEmpty) continue;
          digests[key] = value;
        }
        result[mapKey] = digests;
      }
      return result;
    });
  }

  Future<void> upsertMapBaselineSnapshots({
    required String peerNodeId,
    required Map<String, Map<String, String>> mapDigests,
    required String baselineId,
  }) {
    return _enqueueIo(() async {
      final peerKey = peerNodeId.trim();
      final nextBaselineId = baselineId.trim();
      if (peerKey.isEmpty || nextBaselineId.isEmpty || mapDigests.isEmpty) {
        return;
      }

      final normalized = <String, Map<String, String>>{};
      for (final entry in mapDigests.entries) {
        final mapKey = entry.key.trim();
        if (mapKey.isEmpty) continue;
        final digests = <String, String>{};
        for (final digestEntry in entry.value.entries) {
          final uid = digestEntry.key.trim();
          final digest = digestEntry.value.trim();
          if (uid.isEmpty || digest.isEmpty) continue;
          digests[uid] = digest;
        }
        normalized[mapKey] = digests;
      }
      if (normalized.isEmpty) return;

      final prefs = await SharedPreferences.getInstance();
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      await LanSyncStoreCodec.updatePeerScopedMap(
        prefs,
        storageKey: _mapBaselineSnapshotsKey,
        peerKey: peerKey,
        update: (peerMap) {
          for (final entry in normalized.entries) {
            peerMap[entry.key] = {
              'baselineId': nextBaselineId,
              'updatedAtMs': nowMs,
              'grenadeDigests': entry.value,
            };
          }
        },
      );
    });
  }

  Future<void> upsertGrenadeTombstones(
    Iterable<LanSyncGrenadeTombstoneEntry> tombstones,
  ) {
    return _enqueueIo(() async {
      final normalized = <String, LanSyncGrenadeTombstoneEntry>{};
      for (final entry in tombstones) {
        final uniqueId = entry.uniqueId.trim();
        final mapName = entry.mapName.trim();
        if (uniqueId.isEmpty || mapName.isEmpty) continue;
        final prev = normalized[uniqueId];
        if (prev != null && prev.deletedAt > entry.deletedAt) continue;
        normalized[uniqueId] = LanSyncGrenadeTombstoneEntry(
          uniqueId: uniqueId,
          mapName: mapName,
          deletedAt: entry.deletedAt,
        );
      }
      if (normalized.isEmpty) return;

      await _upsertTombstoneMap(
        storageKey: _grenadeTombstonesKey,
        entries: {
          for (final entry in normalized.entries)
            entry.key: entry.value.toJson(),
        },
        maxEntries: _maxGrenadeTombstones,
      );
    });
  }

  Future<Map<String, LanSyncGrenadeTombstoneEntry>> loadGrenadeTombstones({
    Iterable<String>? uniqueIds,
    Iterable<String>? mapKeys,
  }) {
    return _enqueueIo(() async {
      final targetIds = uniqueIds == null
          ? null
          : LanSyncStoreCodec.normalizeNonEmptySet(uniqueIds);
      final targetMaps = mapKeys == null
          ? null
          : LanSyncStoreCodec.normalizeNonEmptySet(mapKeys)
              .map((e) => e.toLowerCase())
              .toSet();

      final pruned = await _loadAndPruneTombstoneMap(
        storageKey: _grenadeTombstonesKey,
        maxEntries: _maxGrenadeTombstones,
      );
      if (pruned.isEmpty) return const {};

      final result = <String, LanSyncGrenadeTombstoneEntry>{};
      for (final rawEntry in pruned.entries) {
        if (rawEntry.value is! Map) continue;
        try {
          final entry = LanSyncGrenadeTombstoneEntry.fromJson(
            LanSyncStoreCodec.toStringKeyMap(rawEntry.value),
          );
          if (entry.uniqueId.isEmpty || entry.mapName.isEmpty) continue;
          if (targetIds != null && !targetIds.contains(entry.uniqueId)) {
            continue;
          }
          if (targetMaps != null &&
              !targetMaps.contains(entry.mapName.trim().toLowerCase())) {
            continue;
          }
          result[entry.uniqueId] = entry;
        } catch (_) {}
      }
      return result;
    });
  }

  Future<void> removeGrenadeTombstones(
    Iterable<String> uniqueIds, {
    Map<String, int>? entityUpdatedAtMsById,
    int? maxDeletedAtMs,
  }) {
    return _enqueueIo(() async {
      final targetIds = LanSyncStoreCodec.normalizeNonEmptySet(uniqueIds);
      if (targetIds.isEmpty) return;
      final prefs = await SharedPreferences.getInstance();
      final all = _decodePrefsMap(prefs, _grenadeTombstonesKey);
      if (all.isEmpty) return;

      var changed = false;
      for (final id in targetIds) {
        final raw = all[id];
        if (raw == null) continue;
        final cutoff = entityUpdatedAtMsById?[id] ?? maxDeletedAtMs;
        if (cutoff != null && raw is Map) {
          final deletedAt =
              LanSyncStoreCodec.readFiniteIntOrNull(raw['deletedAt']);
          if (deletedAt != null && deletedAt > cutoff) {
            continue;
          }
        }
        all.remove(id);
        changed = true;
      }
      if (!changed) return;
      await prefs.setString(_grenadeTombstonesKey, jsonEncode(all));
    });
  }

  Future<void> upsertEntityTombstones(
    Iterable<LanSyncEntityTombstoneEntry> tombstones,
  ) {
    return _enqueueIo(() async {
      final incomingList = <LanSyncEntityTombstoneEntry>[];
      for (final entry in tombstones) {
        final entityType = entry.entityType.trim();
        final entityKey = entry.entityKey.trim();
        final mapName = entry.mapName.trim();
        if (!LanSyncEntityTombstoneType.values.contains(entityType) ||
            entityKey.isEmpty ||
            mapName.isEmpty) {
          continue;
        }
        incomingList.add(LanSyncEntityTombstoneEntry(
          entityType: entityType,
          entityKey: entityKey,
          mapName: mapName,
          deletedAt: entry.deletedAt,
          payload: Map<String, dynamic>.from(entry.payload),
        ));
      }
      if (incomingList.isEmpty) return;

      final prefs = await SharedPreferences.getInstance();
      // 反序列化前先裁剪损坏或过期墓碑，防止 fromJson 将坏条目续命为当前时间
      final all = LanSyncStoreCodec.pruneRawTombstoneMap(
        _decodePrefsMap(prefs, _entityTombstonesKey),
        maxEntries: _maxEntityTombstones,
      );

      final parsedByStorageKey = <String, LanSyncEntityTombstoneEntry>{};
      for (final rawEntry in all.entries) {
        if (rawEntry.value is! Map) continue;
        try {
          final parsed = LanSyncEntityTombstoneEntry.fromJson(
            LanSyncStoreCodec.toStringKeyMap(rawEntry.value),
          );
          if (!LanSyncEntityTombstoneType.values.contains(parsed.entityType) ||
              parsed.entityKey.isEmpty ||
              parsed.mapName.isEmpty) {
            continue;
          }
          parsedByStorageKey[rawEntry.key] = parsed;
        } catch (_) {}
      }

      for (final incoming in incomingList) {
        final baseKey = LanSyncStoreCodec.entityTombstoneCompositeKey(
          incoming.entityType,
          incoming.entityKey,
        );
        final incomingMapNorm = incoming.mapName.trim().toLowerCase();
        String? sameMapKey;
        final otherMapEntries =
            <({String storageKey, LanSyncEntityTombstoneEntry entry})>[];
        for (final existing in parsedByStorageKey.entries) {
          if (existing.value.entityType != incoming.entityType ||
              existing.value.entityKey != incoming.entityKey) {
            continue;
          }
          if (existing.value.mapName.trim().toLowerCase() == incomingMapNorm) {
            sameMapKey = existing.key;
          } else {
            otherMapEntries.add((
              storageKey: existing.key,
              entry: existing.value,
            ));
          }
        }

        if (sameMapKey != null) {
          final existingEntry = parsedByStorageKey[sameMapKey]!;
          if (incoming.deletedAt < existingEntry.deletedAt) {
            continue;
          }
          parsedByStorageKey[sameMapKey] = incoming;
          continue;
        }

        if (otherMapEntries.isEmpty) {
          parsedByStorageKey[baseKey] = incoming;
          continue;
        }

        // 跨地图存在同 (entityType, entityKey) 墓碑时统一转为地图作用域存储键并存
        for (final other in otherMapEntries) {
          if (other.storageKey == baseKey) {
            parsedByStorageKey.remove(baseKey);
            final migratedKey =
                LanSyncStoreCodec.scopedEntityTombstoneStorageKey(
              other.entry.entityType,
              other.entry.entityKey,
              other.entry.mapName,
            );
            parsedByStorageKey[migratedKey] = other.entry;
          }
        }
        final scopedKey = LanSyncStoreCodec.scopedEntityTombstoneStorageKey(
          incoming.entityType,
          incoming.entityKey,
          incoming.mapName,
        );
        parsedByStorageKey[scopedKey] = incoming;
      }

      final nextMap = <String, dynamic>{
        for (final entry in parsedByStorageKey.entries)
          entry.key: entry.value.toJson(),
      };
      final pruned = LanSyncStoreCodec.pruneRawTombstoneMap(
        nextMap,
        maxEntries: _maxEntityTombstones,
      );
      await prefs.setString(_entityTombstonesKey, jsonEncode(pruned));
    });
  }

  Future<Map<String, LanSyncEntityTombstoneEntry>> loadEntityTombstones({
    Iterable<String>? entityTypes,
    Iterable<String>? entityKeys,
    Iterable<String>? mapKeys,
  }) {
    return _enqueueIo(() async {
      final targetTypes = entityTypes
          ?.map((e) => e.trim())
          .where((e) => LanSyncEntityTombstoneType.values.contains(e))
          .toSet();
      final targetKeys = entityKeys == null
          ? null
          : LanSyncStoreCodec.normalizeNonEmptySet(entityKeys);
      final targetMaps = mapKeys == null
          ? null
          : LanSyncStoreCodec.normalizeNonEmptySet(mapKeys)
              .map((e) => e.toLowerCase())
              .toSet();

      final pruned = await _loadAndPruneTombstoneMap(
        storageKey: _entityTombstonesKey,
        maxEntries: _maxEntityTombstones,
      );
      if (pruned.isEmpty) return const {};

      final matched = <LanSyncEntityTombstoneEntry>[];
      final countByPair = <String, int>{};
      for (final rawEntry in pruned.entries) {
        if (rawEntry.value is! Map) continue;
        try {
          final entry = LanSyncEntityTombstoneEntry.fromJson(
            LanSyncStoreCodec.toStringKeyMap(rawEntry.value),
          );
          if (!LanSyncEntityTombstoneType.values.contains(entry.entityType) ||
              entry.entityKey.isEmpty ||
              entry.mapName.isEmpty) {
            continue;
          }
          if (targetTypes != null && !targetTypes.contains(entry.entityType)) {
            continue;
          }
          if (targetKeys != null && !targetKeys.contains(entry.entityKey)) {
            continue;
          }
          if (targetMaps != null &&
              !targetMaps.contains(entry.mapName.trim().toLowerCase())) {
            continue;
          }
          matched.add(entry);
          final pairKey = LanSyncStoreCodec.entityTombstoneCompositeKey(
            entry.entityType,
            entry.entityKey,
          );
          countByPair[pairKey] = (countByPair[pairKey] ?? 0) + 1;
        } catch (_) {}
      }

      final result = <String, LanSyncEntityTombstoneEntry>{};
      for (final entry in matched) {
        final pairKey = LanSyncStoreCodec.entityTombstoneCompositeKey(
          entry.entityType,
          entry.entityKey,
        );
        final count = countByPair[pairKey] ?? 0;
        final resultKey = count > 1
            ? LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
                entry.entityType,
                entry.entityKey,
                entry.mapName,
              )
            : pairKey;
        result[resultKey] = entry;
      }
      return result;
    });
  }

  Future<void> removeEntityTombstones(
    Iterable<({String entityType, String entityKey, String mapName})> keys, {
    Map<String, int>? entityUpdatedAtMsByScopedKey,
    int? maxDeletedAtMs,
  }) {
    return _enqueueIo(() async {
      final targets =
          <({String entityType, String entityKey, String mapNameNorm})>[];
      for (final item in keys) {
        final type = item.entityType.trim();
        final entityKey = item.entityKey.trim();
        if (type.isEmpty || entityKey.isEmpty) continue;
        targets.add((
          entityType: type,
          entityKey: entityKey,
          mapNameNorm: item.mapName.trim().toLowerCase(),
        ));
      }
      if (targets.isEmpty) return;

      final prefs = await SharedPreferences.getInstance();
      final rawAll = _decodePrefsMap(prefs, _entityTombstonesKey);
      if (rawAll.isEmpty) return;

      // 反序列化前先裁剪损坏或过期墓碑，防止 fromJson 将坏条目续命为当前时间
      final all = LanSyncStoreCodec.pruneRawTombstoneMap(
        rawAll,
        maxEntries: _maxEntityTombstones,
      );
      final prunedDirty = all.length != rawAll.length;

      final keysToRemove = <String>[];
      for (final rawEntry in all.entries) {
        if (rawEntry.value is! Map) continue;
        try {
          final entry = LanSyncEntityTombstoneEntry.fromJson(
            LanSyncStoreCodec.toStringKeyMap(rawEntry.value),
          );
          final entryMapNorm = entry.mapName.trim().toLowerCase();
          final matched = targets.any(
            (t) =>
                t.entityType == entry.entityType &&
                t.entityKey == entry.entityKey &&
                (t.mapNameNorm.isEmpty || t.mapNameNorm == entryMapNorm),
          );
          if (!matched) continue;

          final disambiguated =
              LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
            entry.entityType,
            entry.entityKey,
            entry.mapName,
          );
          final composite = LanSyncStoreCodec.entityTombstoneCompositeKey(
            entry.entityType,
            entry.entityKey,
          );
          final cutoff = entityUpdatedAtMsByScopedKey?[disambiguated] ??
              entityUpdatedAtMsByScopedKey?[composite] ??
              maxDeletedAtMs;
          if (cutoff != null && entry.deletedAt > cutoff) {
            continue;
          }
          keysToRemove.add(rawEntry.key);
        } catch (_) {}
      }

      if (!prunedDirty && keysToRemove.isEmpty) return;
      for (final k in keysToRemove) {
        all.remove(k);
      }
      await prefs.setString(_entityTombstonesKey, jsonEncode(all));
    });
  }

  Future<void> cleanupSyncTombstones() {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      final prunedGrenade = LanSyncStoreCodec.pruneRawTombstoneMap(
        _decodePrefsMap(prefs, _grenadeTombstonesKey),
        maxEntries: _maxGrenadeTombstones,
      );
      final prunedEntity = LanSyncStoreCodec.pruneRawTombstoneMap(
        _decodePrefsMap(prefs, _entityTombstonesKey),
        maxEntries: _maxEntityTombstones,
      );
      await prefs.setString(_grenadeTombstonesKey, jsonEncode(prunedGrenade));
      await prefs.setString(_entityTombstonesKey, jsonEncode(prunedEntity));
    });
  }

  Future<LanSyncTombstoneStats> loadTombstoneStats() {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      final grenade = LanSyncStoreCodec.pruneRawTombstoneMap(
        _decodePrefsMap(prefs, _grenadeTombstonesKey),
        maxEntries: _maxGrenadeTombstones,
      );
      final entity = LanSyncStoreCodec.pruneRawTombstoneMap(
        _decodePrefsMap(prefs, _entityTombstonesKey),
        maxEntries: _maxEntityTombstones,
      );
      return LanSyncTombstoneStats(
        grenadeCount: grenade.length,
        entityCount: entity.length,
      );
    });
  }

  Future<List<LanSyncBaselineDebugPeerInfo>> loadBaselineDebugPeers() {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      final ackAll = _decodePrefsMap(prefs, _ackedMapBaselinesKey);
      final snapshotAll = _decodePrefsMap(prefs, _mapBaselineSnapshotsKey);

      final peerIds = <String>{
        ...LanSyncStoreCodec.normalizeNonEmptySet(ackAll.keys),
        ...LanSyncStoreCodec.normalizeNonEmptySet(snapshotAll.keys),
      }.toList()
        ..sort();

      final peers = <LanSyncBaselineDebugPeerInfo>[];
      for (final peerId in peerIds) {
        final ackPeer = LanSyncStoreCodec.toStringKeyMap(ackAll[peerId]);
        final snapshotPeer =
            LanSyncStoreCodec.toStringKeyMap(snapshotAll[peerId]);
        final mapKeys = <String>{
          ...LanSyncStoreCodec.normalizeNonEmptySet(ackPeer.keys),
          ...LanSyncStoreCodec.normalizeNonEmptySet(snapshotPeer.keys),
        }.toList()
          ..sort();

        final maps = <LanSyncBaselineDebugMapEntry>[];
        for (final mapKey in mapKeys) {
          final ackEntry = LanSyncStoreCodec.toStringKeyMap(ackPeer[mapKey]);
          final snapshotEntry =
              LanSyncStoreCodec.toStringKeyMap(snapshotPeer[mapKey]);
          final rawBaselineId =
              LanSyncStoreCodec.readStringOrNull(ackEntry['baselineId']) ??
                  LanSyncStoreCodec.readStringOrNull(
                      snapshotEntry['baselineId']) ??
                  '';
          final baselineId = rawBaselineId.trim();
          final updatedAtMs = math.max(
            LanSyncStoreCodec.readFiniteInt(ackEntry['updatedAtMs'],
                fallback: 0),
            LanSyncStoreCodec.readFiniteInt(snapshotEntry['updatedAtMs'],
                fallback: 0),
          );
          final digestsRaw = snapshotEntry['grenadeDigests'];
          maps.add(LanSyncBaselineDebugMapEntry(
            mapKey: mapKey,
            baselineId: baselineId,
            updatedAtMs: updatedAtMs,
            snapshotCount: digestsRaw is Map ? digestsRaw.length : 0,
          ));
        }
        if (maps.isNotEmpty) {
          peers.add(
              LanSyncBaselineDebugPeerInfo(peerNodeId: peerId, maps: maps));
        }
      }
      return peers;
    });
  }

  Future<void> _upsertTombstoneMap({
    required String storageKey,
    required Map<String, Map<String, dynamic>> entries,
    required int maxEntries,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final all = _decodePrefsMap(prefs, storageKey);
    for (final entry in entries.entries) {
      final existingRaw = all[entry.key];
      if (existingRaw is Map) {
        final existingDeletedAt =
            LanSyncStoreCodec.readFiniteIntOrNull(existingRaw['deletedAt']);
        final incomingDeletedAt =
            LanSyncStoreCodec.readFiniteIntOrNull(entry.value['deletedAt']);
        final existingUid =
            LanSyncStoreCodec.readTrimmedString(existingRaw['uniqueId']);
        final existingMap =
            LanSyncStoreCodec.readTrimmedString(existingRaw['mapName']);
        if (existingUid.isNotEmpty &&
            existingMap.isNotEmpty &&
            existingDeletedAt != null &&
            (incomingDeletedAt == null ||
                incomingDeletedAt < existingDeletedAt)) {
          continue;
        }
      }
      all[entry.key] = entry.value;
    }
    final pruned = LanSyncStoreCodec.pruneRawTombstoneMap(
      all,
      maxEntries: maxEntries,
    );
    await prefs.setString(storageKey, jsonEncode(pruned));
  }

  Future<Map<String, dynamic>> _loadAndPruneTombstoneMap({
    required String storageKey,
    required int maxEntries,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final all = _decodePrefsMap(prefs, storageKey);
    if (all.isEmpty) return const {};

    final pruned = LanSyncStoreCodec.pruneRawTombstoneMap(
      all,
      maxEntries: maxEntries,
    );
    // 若读取时发现过期或超出容量限制则就地写回压缩后的映射
    if (pruned.length != all.length) {
      await prefs.setString(storageKey, jsonEncode(pruned));
    }
    return pruned;
  }
}
