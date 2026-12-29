import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

import '../../../utils/async_serial_locks.dart';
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
  static final _ioMutex = ZoneAwareMutex();

  const LanSyncTombstoneBaselineStore();

  static Future<T> _enqueueIo<T>(Future<T> Function() action) =>
      _ioMutex.run(action);

  static Map<String, dynamic> _decodePrefsMap(
    SharedPreferences prefs,
    String key,
  ) {
    return LanSyncStoreCodec.decodeStoredMap(
      LanSyncStoreCodec.readStringOrNull(prefs.get(key)),
    );
  }

  static String _normalizeScopedEntityLookupKey(String rawKey) {
    final sep = rawKey.indexOf('|');
    if (sep < 0) return rawKey.trim().toLowerCase();
    return '${rawKey.substring(0, sep).trim()}|${rawKey.substring(sep + 1).trim().toLowerCase()}';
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

        final digests = _sanitizeDigestMap(entry['grenadeDigests']);
        if (digests == null) continue;
        result[mapKey] = digests;
      }
      return result;
    });
  }

  static Map<String, String>? _sanitizeDigestMap(Object? raw) {
    if (raw is! Map) return null;
    final digests = <String, String>{};
    for (final e in LanSyncStoreCodec.toStringKeyMap(raw).entries) {
      final key = e.key.trim();
      final value = LanSyncStoreCodec.readTrimmedString(e.value);
      if (key.isNotEmpty && value.isNotEmpty) {
        digests[key] = value;
      }
    }
    return digests;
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
        normalized[mapKey] =
            _sanitizeDigestMap(entry.value) ?? <String, String>{};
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

      final prefs = await SharedPreferences.getInstance();
      final all = _decodePrefsMap(prefs, _grenadeTombstonesKey);
      for (final entry in normalized.entries) {
        final existingRaw = all[entry.key];
        if (existingRaw is Map) {
          final existingDeletedAt =
              LanSyncStoreCodec.readFiniteIntOrNull(existingRaw['deletedAt']);
          final existingUid =
              LanSyncStoreCodec.readTrimmedString(existingRaw['uniqueId']);
          final existingMap =
              LanSyncStoreCodec.readTrimmedString(existingRaw['mapName']);
          if (existingUid.isNotEmpty &&
              existingMap.isNotEmpty &&
              existingDeletedAt != null &&
              entry.value.deletedAt < existingDeletedAt) {
            continue;
          }
        }
        all[entry.key] = entry.value.toJson();
      }
      final pruned = LanSyncStoreCodec.pruneRawTombstoneMap(
        all,
        maxEntries: _maxGrenadeTombstones,
      );
      await prefs.setString(_grenadeTombstonesKey, jsonEncode(pruned));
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
        final parsed = _tryParseValidEntityTombstone(rawEntry.value);
        if (parsed != null) {
          parsedByStorageKey[rawEntry.key] = parsed;
        }
      }

      for (final incoming in incomingList) {
        final baseKey = LanSyncStoreCodec.entityTombstoneCompositeKey(
          incoming.entityType,
          incoming.entityKey,
        );
        final incomingMapNorm = incoming.mapName.trim().toLowerCase();
        final sameMapKeys = <String>[];
        LanSyncEntityTombstoneEntry? bestSameMapEntry;
        final otherMapEntries =
            <({String storageKey, LanSyncEntityTombstoneEntry entry})>[];
        for (final existing in parsedByStorageKey.entries) {
          if (existing.value.entityType != incoming.entityType ||
              existing.value.entityKey.toLowerCase() !=
                  incoming.entityKey.toLowerCase()) {
            continue;
          }
          if (existing.value.mapName.trim().toLowerCase() == incomingMapNorm) {
            sameMapKeys.add(existing.key);
            if (bestSameMapEntry == null ||
                existing.value.deletedAt > bestSameMapEntry.deletedAt) {
              bestSameMapEntry = existing.value;
            }
          } else {
            otherMapEntries.add((
              storageKey: existing.key,
              entry: existing.value,
            ));
          }
        }

        final winner = bestSameMapEntry != null &&
                incoming.deletedAt < bestSameMapEntry.deletedAt
            ? bestSameMapEntry
            : incoming;
        for (final oldKey in sameMapKeys) {
          parsedByStorageKey.remove(oldKey);
        }

        if (otherMapEntries.isEmpty) {
          parsedByStorageKey[baseKey] = winner;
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
          winner.entityType,
          winner.entityKey,
          winner.mapName,
        );
        parsedByStorageKey[scopedKey] = winner;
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
          : LanSyncStoreCodec.normalizeNonEmptySet(entityKeys)
              .map((e) => e.toLowerCase())
              .toSet();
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
      final mapsByPair = <String, Set<String>>{};
      for (final rawEntry in pruned.entries) {
        final entry = _tryParseValidEntityTombstone(rawEntry.value);
        if (entry == null) continue;
        if (targetTypes != null && !targetTypes.contains(entry.entityType)) {
          continue;
        }
        if (targetKeys != null &&
            !targetKeys.contains(entry.entityKey.toLowerCase())) {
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
        mapsByPair
            .putIfAbsent(pairKey, () => <String>{})
            .add(entry.mapName.trim().toLowerCase());
      }

      final result = <String, LanSyncEntityTombstoneEntry>{};
      for (final entry in matched) {
        final pairKey = LanSyncStoreCodec.entityTombstoneCompositeKey(
          entry.entityType,
          entry.entityKey,
        );
        final needsDisambiguation = (mapsByPair[pairKey]?.length ?? 0) > 1;
        final resultKey = needsDisambiguation
            ? LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
                entry.entityType,
                entry.entityKey,
                entry.mapName,
              )
            : pairKey;
        final previous = result[resultKey];
        if (previous == null || entry.deletedAt > previous.deletedAt) {
          result[resultKey] = entry;
        }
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
        final entityKey = item.entityKey.trim().toLowerCase();
        if (type.isEmpty || entityKey.isEmpty) continue;
        targets.add((
          entityType: type,
          entityKey: entityKey,
          mapNameNorm: item.mapName.trim().toLowerCase(),
        ));
      }
      if (targets.isEmpty) return;

      // 标准化调用方传入的作用域键，确保大小写混合键能命中同一实体阈值。
      final normalizedCutoffByKey = entityUpdatedAtMsByScopedKey == null
          ? null
          : <String, int>{
              for (final kv in entityUpdatedAtMsByScopedKey.entries)
                _normalizeScopedEntityLookupKey(kv.key): kv.value,
            };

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
        final entry = _tryParseValidEntityTombstone(rawEntry.value);
        if (entry == null) continue;
        final entryMapNorm = entry.mapName.trim().toLowerCase();
        final matched = targets.any(
          (t) =>
              t.entityType == entry.entityType &&
              t.entityKey == entry.entityKey.trim().toLowerCase() &&
              (t.mapNameNorm.isEmpty || t.mapNameNorm == entryMapNorm),
        );
        if (!matched) continue;

        final disambiguated = LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
          entry.entityType,
          entry.entityKey,
          entry.mapName,
        );
        final composite = LanSyncStoreCodec.entityTombstoneCompositeKey(
          entry.entityType,
          entry.entityKey,
        );
        final cutoff = normalizedCutoffByKey?[disambiguated] ??
            normalizedCutoffByKey?[composite] ??
            maxDeletedAtMs;
        if (cutoff != null && entry.deletedAt > cutoff) {
          continue;
        }
        keysToRemove.add(rawEntry.key);
      }

      if (!prunedDirty && keysToRemove.isEmpty) return;
      for (final k in keysToRemove) {
        all.remove(k);
      }
      await prefs.setString(_entityTombstonesKey, jsonEncode(all));
    });
  }

  LanSyncEntityTombstoneEntry? _tryParseValidEntityTombstone(Object? raw) {
    if (raw is! Map) return null;
    try {
      final parsed = LanSyncEntityTombstoneEntry.fromJson(
        LanSyncStoreCodec.toStringKeyMap(raw),
      );
      if (!LanSyncEntityTombstoneType.values.contains(parsed.entityType) ||
          parsed.entityKey.isEmpty ||
          parsed.mapName.isEmpty) {
        return null;
      }
      return parsed;
    } catch (_) {
      return null;
    }
  }

  ({Map<String, dynamic> grenade, Map<String, dynamic> entity})
      _loadPrunedTombstonePair(SharedPreferences prefs) {
    return (
      grenade: LanSyncStoreCodec.pruneRawTombstoneMap(
        _decodePrefsMap(prefs, _grenadeTombstonesKey),
        maxEntries: _maxGrenadeTombstones,
      ),
      entity: LanSyncStoreCodec.pruneRawTombstoneMap(
        _decodePrefsMap(prefs, _entityTombstonesKey),
        maxEntries: _maxEntityTombstones,
      ),
    );
  }

  Future<void> cleanupSyncTombstones() {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      final pair = _loadPrunedTombstonePair(prefs);
      await prefs.setString(_grenadeTombstonesKey, jsonEncode(pair.grenade));
      await prefs.setString(_entityTombstonesKey, jsonEncode(pair.entity));
    });
  }

  Future<LanSyncTombstoneStats> loadTombstoneStats() {
    return _enqueueIo(() async {
      final prefs = await SharedPreferences.getInstance();
      final pair = _loadPrunedTombstonePair(prefs);
      return LanSyncTombstoneStats(
        grenadeCount: pair.grenade.length,
        entityCount: pair.entity.length,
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
          final rawBaselineId = LanSyncStoreCodec.readStringOrNull(
                  ackEntry['baselineId']) ??
              LanSyncStoreCodec.readStringOrNull(snapshotEntry['baselineId']) ??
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
