import 'dart:async';
import 'dart:convert';

import 'package:isar_community/isar.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/map_area_presets.dart';
import '../../models.dart';
import '../../models/grenade_tag.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../../utils/async_serial_locks.dart';
import '../../utils/isar_lifecycle_guards.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../tag_uuid_service.dart';
import 'tag_preset_resolver.dart';
import 'tag_sync_models.dart';

class SystemTagEnsurer {
  static const String _deletedSystemTagPrefsPrefix =
      'tag_service.deleted_system_tag_uuids.v1';
  static const String _deletedBuiltinAreaPrefsPrefix =
      'tag_service.deleted_builtin_area_keys.v1';
  static const String _customDimensionNamesPrefsKey =
      'tag_service.custom_dimension_names.v1';
  static final _mapLock = KeyedReentrantLock<String>();
  static final _prefsLock = KeyedReentrantLock<String>();

  final Isar isar;

  const SystemTagEnsurer(this.isar);

  // 在根 Zone 执行 Isar 异步操作并透传可重入锁状态，避免 FakeAsync 死锁
  static Future<T> runIsarInRootZone<T>(Future<T> Function() action) =>
      runInRootZonePreservingLocks(action);

  // 在根 Zone 事务内统一提交新增、存活更新/推高与批量删除并统计实质更新数
  static Future<({List<T> liveUpdated, int countedUpdated})>
      commitEntitiesInRootTxn<T>(
    Isar isar,
    IsarCollection<T> collection, {
    List<T> toCreate = const [],
    List<T> toUpdate = const [],
    List<T> toBump = const [],
    Iterable<int> deleteIds = const [],
    required int Function(T item) idOf,
  }) async {
    final allUpdates = <T>[...toUpdate, ...toBump];
    final deleteList = deleteIds.toList(growable: false);
    if (toCreate.isEmpty && allUpdates.isEmpty && deleteList.isEmpty) {
      return (liveUpdated: <T>[], countedUpdated: 0);
    }
    final countedIds = toUpdate.map(idOf).toSet();
    var liveUpdated = <T>[];
    await runInRootZonePreservingLocks(() => isar.writeTxn(() async {
          if (toCreate.isNotEmpty) {
            await collection.putAll(toCreate);
          }
          if (allUpdates.isNotEmpty) {
            liveUpdated =
                await putLiveEntitiesInTxn(collection, allUpdates, idOf);
          }
          if (deleteList.isNotEmpty) {
            await collection.deleteAll(deleteList);
          }
        }));
    final counted =
        liveUpdated.where((item) => countedIds.contains(idOf(item))).length;
    return (liveUpdated: liveUpdated, countedUpdated: counted);
  }

  static Future<T> _runSerializedPrefs<T>(
    String prefsKey,
    Future<T> Function() action,
  ) =>
      _prefsLock.run(prefsKey, action);

  static Future<T> runSerializedForMap<T>(
    Isar isar,
    int mapId,
    Future<T> Function() action,
  ) =>
      _mapLock.run(buildIsarLockKey(isar, mapId), action);

  String _deletedSystemTagPrefsKey(int mapId) =>
      '$_deletedSystemTagPrefsPrefix.$mapId';

  String _deletedBuiltinAreaPrefsKey(int mapId) =>
      '$_deletedBuiltinAreaPrefsPrefix.$mapId';

  static String buildDeletedBuiltinAreaKey(String tagUuid, String layerName) {
    final normalizedUuid = normalizeTagUuid(tagUuid);
    final normalizedLayer = layerName.trim().toLowerCase();
    if (normalizedUuid.isEmpty || normalizedLayer.isEmpty) return '';
    return '$normalizedUuid|$normalizedLayer';
  }

  static String _normalizeBuiltinAreaKeyEntry(String raw) {
    final sep = raw.lastIndexOf('|');
    if (sep <= 0) return '';
    return buildDeletedBuiltinAreaKey(
      raw.substring(0, sep),
      raw.substring(sep + 1),
    );
  }

  static String? _readPrefsString(SharedPreferences prefs, String key) {
    final raw = prefs.get(key);
    return raw is String ? raw : null;
  }

  static List<String> _readPrefsStringList(
    SharedPreferences prefs,
    String key,
  ) {
    final raw = prefs.get(key);
    if (raw is! List) return const <String>[];
    return raw.whereType<String>().toList(growable: false);
  }

  Future<Set<String>> _loadPrefsSet(
    String prefsKey,
    String Function(String) normalize,
  ) {
    return _runSerializedPrefs(prefsKey, () async {
      final prefs = await SharedPreferences.getInstance();
      return _readPrefsStringList(prefs, prefsKey)
          .map(normalize)
          .where((e) => e.isNotEmpty)
          .toSet();
    });
  }

  Future<void> _addToPrefsSet(
    String prefsKey,
    String entry,
    String Function(String) normalize,
  ) {
    if (entry.isEmpty) return Future<void>.value();
    return _runSerializedPrefs(prefsKey, () async {
      final prefs = await SharedPreferences.getInstance();
      final current = _readPrefsStringList(prefs, prefsKey)
          .map(normalize)
          .where((e) => e.isNotEmpty)
          .toSet();
      if (!current.add(entry)) return;
      await prefs.setStringList(prefsKey, current.toList()..sort());
    });
  }

  Future<void> _removeFromPrefsSet(
    String prefsKey,
    Set<String> targets,
    String Function(String) normalize,
  ) {
    if (targets.isEmpty) return Future<void>.value();
    return _runSerializedPrefs(prefsKey, () async {
      final prefs = await SharedPreferences.getInstance();
      final current = _readPrefsStringList(prefs, prefsKey)
          .map(normalize)
          .where((e) => e.isNotEmpty)
          .toSet();
      final before = current.length;
      current.removeAll(targets);
      if (current.length == before) return;
      if (current.isEmpty) {
        await prefs.remove(prefsKey);
        return;
      }
      await prefs.setStringList(prefsKey, current.toList()..sort());
    });
  }

  Future<Set<String>> loadDeletedBuiltinAreaKeys(int mapId) => _loadPrefsSet(
        _deletedBuiltinAreaPrefsKey(mapId),
        _normalizeBuiltinAreaKeyEntry,
      );

  Future<void> markDeletedBuiltinAreaKey(
    int mapId,
    String tagUuid,
    String layerName,
  ) =>
      _addToPrefsSet(
        _deletedBuiltinAreaPrefsKey(mapId),
        buildDeletedBuiltinAreaKey(tagUuid, layerName),
        _normalizeBuiltinAreaKeyEntry,
      );

  Future<void> clearDeletedBuiltinAreaKeys(
    int mapId,
    Iterable<({String tagUuid, String layerName})> entries,
  ) =>
      _removeFromPrefsSet(
        _deletedBuiltinAreaPrefsKey(mapId),
        entries
            .map((e) => buildDeletedBuiltinAreaKey(e.tagUuid, e.layerName))
            .where((e) => e.isNotEmpty)
            .toSet(),
        _normalizeBuiltinAreaKeyEntry,
      );

  Future<void> _removePrefsKey(String key) {
    return _runSerializedPrefs(key, () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(key);
    });
  }

  Future<void> clearDeletedBuiltinAreaKeysForMap(int mapId) =>
      _removePrefsKey(_deletedBuiltinAreaPrefsKey(mapId));

  Future<Map<int, String>> loadCustomDimensionNames() {
    return _runSerializedPrefs(_customDimensionNamesPrefsKey, () async {
      final prefs = await SharedPreferences.getInstance();
      final raw = _readPrefsString(prefs, _customDimensionNamesPrefsKey);
      if (raw == null || raw.trim().isEmpty) return const <int, String>{};
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map) return const <int, String>{};
        final result = <int, String>{};
        for (final entry in decoded.entries) {
          final dim = int.tryParse(entry.key.toString());
          final name = entry.value?.toString().trim() ?? '';
          if (dim != null && name.isNotEmpty) {
            result[dim] = name;
          }
        }
        return result;
      } catch (_) {
        return const <int, String>{};
      }
    });
  }

  Future<void> applyPersistedCustomDimensionNames() async {
    final names = await loadCustomDimensionNames();
    TagDimension.loadFromMap(names);
  }

  Future<void> saveCustomDimensionName(int dimension, String name) {
    return _runSerializedPrefs(_customDimensionNamesPrefsKey, () async {
      final current = Map<int, String>.from(await loadCustomDimensionNames());
      final trimmed = name.trim();
      if (trimmed.isEmpty) {
        current.remove(dimension);
      } else {
        current[dimension] = trimmed;
      }
      final prefs = await SharedPreferences.getInstance();
      final saved = current.isEmpty
          ? await prefs.remove(_customDimensionNamesPrefsKey)
          : await prefs.setString(
              _customDimensionNamesPrefsKey,
              jsonEncode({
                for (final entry in current.entries)
                  entry.key.toString(): entry.value,
              }),
            );
      if (!saved) {
        throw StateError('保存自定义分组名称失败');
      }
      // 持久化确认成功后再更新全局内存映射，避免写入失败污染 UI。
      TagDimension.setName(dimension, trimmed);
    });
  }

  Future<Set<String>> loadDeletedSystemTagUuids(int mapId) =>
      _loadPrefsSet(_deletedSystemTagPrefsKey(mapId), normalizeTagUuid);

  Future<void> markDeletedSystemTagUuid(int mapId, String tagUuid) =>
      _addToPrefsSet(
        _deletedSystemTagPrefsKey(mapId),
        normalizeTagUuid(tagUuid),
        normalizeTagUuid,
      );

  Future<void> clearDeletedSystemTagUuids(
    int mapId,
    Iterable<String> tagUuids,
  ) =>
      _removeFromPrefsSet(
        _deletedSystemTagPrefsKey(mapId),
        tagUuids.map(normalizeTagUuid).where((e) => e.isNotEmpty).toSet(),
        normalizeTagUuid,
      );

  Future<void> clearDeletedRecordsForMap(int mapId) async {
    await _removePrefsKey(_deletedSystemTagPrefsKey(mapId));
    await _removePrefsKey(_deletedBuiltinAreaPrefsKey(mapId));
  }

  Future<EnsureSystemTagSummary> ensureForAllMaps({
    bool cleanupObsoleteSystemTags = true,
  }) async {
    await applyPersistedCustomDimensionNames();
    final maps = await isar.gameMaps.where().findAll();
    if (maps.isEmpty) {
      return const EnsureSystemTagSummary(
        processedMaps: 0,
        addedTags: 0,
        updatedTags: 0,
        removedObsoleteTags: 0,
        keptObsoleteTagsInUse: 0,
        keptObsoleteTagDetails: <ObsoleteSystemTagUsageInfo>[],
      );
    }

    int added = 0;
    int updated = 0;
    int removed = 0;
    int keptInUse = 0;
    final keptDetails = <ObsoleteSystemTagUsageInfo>[];
    for (final map in maps) {
      final result = await runSerializedForMap(
        isar,
        map.id,
        () => _ensureForMap(
          map,
          cleanupObsoleteSystemTags: cleanupObsoleteSystemTags,
        ),
      );
      added += result.addedTags;
      updated += result.updatedTags;
      removed += result.removedObsoleteTags;
      keptInUse += result.keptObsoleteTagsInUse;
      keptDetails.addAll(result.keptObsoleteTagDetails);
    }
    return EnsureSystemTagSummary(
      processedMaps: maps.length,
      addedTags: added,
      updatedTags: updated,
      removedObsoleteTags: removed,
      keptObsoleteTagsInUse: keptInUse,
      keptObsoleteTagDetails: keptDetails,
    );
  }

  Future<void> ensureForMap(
    GameMap map, {
    String? mapNameFallback,
  }) async {
    await applyPersistedCustomDimensionNames();
    await runSerializedForMap(
      isar,
      map.id,
      () => _ensureForMap(map, mapNameFallback: mapNameFallback),
    );
  }

  Future<_EnsureSystemTagForMapResult> _ensureForMap(
    GameMap map, {
    String? mapNameFallback,
    bool cleanupObsoleteSystemTags = false,
  }) async {
    final mapName = map.name.trim().isNotEmpty
        ? map.name
        : (mapNameFallback?.trim().isNotEmpty == true
            ? mapNameFallback!.trim()
            : 'unknown');
    final required = _buildRequiredSystemTagDefs(map);
    if (required.isEmpty) {
      return const _EnsureSystemTagForMapResult(
        addedTags: 0,
        updatedTags: 0,
        removedObsoleteTags: 0,
        keptObsoleteTagsInUse: 0,
      );
    }

    final existingTags = await runIsarInRootZone(
      () => isar.tags.filter().mapIdEqualTo(map.id).findAll(),
    );
    final byAnyKey = <String, Tag>{};
    final bySystemKey = <String, Tag>{};
    final bySystemUuid = <String, Tag>{};
    final tagByNormalizedUuid = <String, Tag>{};
    int nextOrder = 0;
    for (final tag in existingTags) {
      final key = buildSystemTagKey(tag.dimension, tag.name);
      byAnyKey.putIfAbsent(key, () => tag);
      final normalizedUuid = normalizeTagUuid(tag.tagUuid);
      if (normalizedUuid.isNotEmpty) {
        tagByNormalizedUuid.putIfAbsent(normalizedUuid, () => tag);
      }
      if (tag.isSystem) {
        bySystemKey.putIfAbsent(key, () => tag);
        if (normalizedUuid.isNotEmpty) {
          bySystemUuid.putIfAbsent(normalizedUuid, () => tag);
        }
      }
      if (tag.sortOrder >= nextOrder) {
        nextOrder = tag.sortOrder + 1;
      }
    }

    final toCreate = <Tag>[];
    final toUpdate = <Tag>[];
    final tagsToBump = <Tag>[];
    final requiredUuids = <String>{};
    final requiredKeys =
        required.map((e) => buildSystemTagKey(e.dimension, e.name)).toSet();
    final deletedSystemTagUuids = await loadDeletedSystemTagUuids(map.id);
    final tombstoneMaxMsByKey = mapName.trim().isNotEmpty
        ? await LanSyncLocalStore().loadEntityTombstoneMaxMsByKey(
            entityTypes: const [LanSyncEntityTombstoneType.tag],
            mapName: mapName,
          )
        : const <String, int>{};

    int resolveMonotonicTagMs({
      required String expectedUuid,
      int? oldUpdatedAtMs,
      String? oldUuid,
    }) =>
        resolveMonotonicTimestamp(
          strictlyAfterMs: [
            oldUpdatedAtMs,
            tombstoneMaxMsByKey[LanSyncLocalStore.maxMsLookupKey(
              LanSyncEntityTombstoneType.tag,
              expectedUuid,
            )],
            if (oldUuid != null && oldUuid.isNotEmpty)
              tombstoneMaxMsByKey[LanSyncLocalStore.maxMsLookupKey(
                LanSyncEntityTombstoneType.tag,
                oldUuid,
              )],
          ],
        ).millisecondsSinceEpoch;

    for (final def in required) {
      final key = buildSystemTagKey(def.dimension, def.name);
      final expectedUuid = TagUuidService.buildSystemTagUuid(
        mapName: mapName,
        mapIconPath: map.iconPath,
        dimension: def.dimension,
        tagName: def.name,
      );
      final normalizedExpectedUuid = normalizeTagUuid(expectedUuid);
      requiredUuids.add(normalizedExpectedUuid);

      final uuidMatched = bySystemUuid[normalizedExpectedUuid];
      final keyMatched = bySystemKey[key] ?? byAnyKey[key];
      final existing = uuidMatched ?? keyMatched;

      // 尊重用户手动删除的系统标签记录，避免启动时自动复活。
      if (uuidMatched == null &&
          deletedSystemTagUuids.contains(normalizedExpectedUuid)) {
        continue;
      }

      if (existing == null) {
        if (tagByNormalizedUuid.containsKey(normalizedExpectedUuid)) {
          continue;
        }
        final createdMs = resolveMonotonicTagMs(expectedUuid: expectedUuid);
        final created = Tag(
          tagUuid: expectedUuid,
          name: def.name,
          colorValue: def.colorValue,
          dimension: def.dimension,
          isSystem: true,
          sortOrder: nextOrder++,
          mapId: map.id,
          updated: DateTime.fromMillisecondsSinceEpoch(createdMs),
        );
        toCreate.add(created);
        byAnyKey[key] = created;
        bySystemKey[key] = created;
        bySystemUuid[normalizedExpectedUuid] = created;
        tagByNormalizedUuid[normalizedExpectedUuid] = created;
        continue;
      }

      // 保护区域及已有有效 UUID 的用户自定义标签不被系统化篡改。
      if (!existing.isSystem &&
          (def.dimension == TagDimension.area ||
              existing.tagUuid.trim().isNotEmpty)) {
        continue;
      }

      final origUuid = existing.tagUuid;
      final origUpdatedAtMs = existing.updatedAt.millisecondsSinceEpoch;
      var changed = false;
      if (!existing.isSystem) {
        existing.isSystem = true;
        changed = true;
      }
      final preserveUserOverrides = uuidMatched != null &&
          buildSystemTagKey(existing.dimension, existing.name) != key;
      final occupant = tagByNormalizedUuid[normalizedExpectedUuid];
      final uuidOccupiedByOther = occupant != null &&
          !identical(occupant, existing) &&
          (occupant.id == Isar.autoIncrement ||
              existing.id == Isar.autoIncrement ||
              occupant.id != existing.id);
      if (!preserveUserOverrides &&
          !uuidOccupiedByOther &&
          existing.tagUuid.trim() != expectedUuid) {
        final oldNormalizedUuid = normalizeTagUuid(existing.tagUuid);
        if (oldNormalizedUuid.isNotEmpty &&
            identical(tagByNormalizedUuid[oldNormalizedUuid], existing)) {
          tagByNormalizedUuid.remove(oldNormalizedUuid);
        }
        existing.tagUuid = expectedUuid;
        tagByNormalizedUuid[normalizedExpectedUuid] = existing;
        bySystemUuid[normalizedExpectedUuid] = existing;
        changed = true;
      }
      final staleKey =
          '${LanSyncEntityTombstoneType.tag}::${normalizeTagUuid(existing.tagUuid)}';
      final staleMs = tombstoneMaxMsByKey[staleKey];
      if (changed) {
        final updatedMs = resolveMonotonicTagMs(
          expectedUuid: existing.tagUuid,
          oldUpdatedAtMs: origUpdatedAtMs,
          oldUuid: origUuid,
        );
        existing.updatedAt = DateTime.fromMillisecondsSinceEpoch(updatedMs);
        toUpdate.add(existing);
      } else if (staleMs != null && origUpdatedAtMs <= staleMs) {
        final bumpedMs = resolveMonotonicTagMs(
          expectedUuid: existing.tagUuid,
          oldUpdatedAtMs: origUpdatedAtMs,
        );
        existing.updatedAt = DateTime.fromMillisecondsSinceEpoch(bumpedMs);
        tagsToBump.add(existing);
      }

      await clearDeletedSystemTagUuids(map.id, [expectedUuid]);
    }

    final staleDeleteIds = <int>{};
    int keptStaleInUse = 0;
    final keptStaleDetails = <ObsoleteSystemTagUsageInfo>[];
    if (cleanupObsoleteSystemTags) {
      final staleSystemTags = existingTags.where((tag) {
        if (!tag.isSystem) return false;
        final key = buildSystemTagKey(tag.dimension, tag.name);
        final normalizedUuid = normalizeTagUuid(tag.tagUuid);
        return !requiredKeys.contains(key) &&
            !requiredUuids.contains(normalizedUuid);
      });

      Map<int, String>? layerNameById;
      for (final stale in staleSystemTags) {
        final grenadeBindings =
            await isar.grenadeTags.filter().tagIdEqualTo(stale.id).findAll();
        final areas =
            await isar.mapAreas.filter().tagIdEqualTo(stale.id).findAll();
        if (grenadeBindings.isNotEmpty || areas.isNotEmpty) {
          keptStaleInUse++;
          if (areas.isNotEmpty && layerNameById == null) {
            await map.layers.load();
            layerNameById = {
              for (final layer in map.layers) layer.id: layer.name,
            };
          }
          keptStaleDetails.add(
            await _buildObsoleteSystemTagUsageInfo(
              map: map,
              tag: stale,
              grenadeBindings: grenadeBindings,
              areas: areas,
              layerNameById: layerNameById ?? const <int, String>{},
            ),
          );
          continue;
        }
        staleDeleteIds.add(stale.id);
      }
    }

    if (toCreate.isEmpty &&
        toUpdate.isEmpty &&
        tagsToBump.isEmpty &&
        staleDeleteIds.isEmpty) {
      return _EnsureSystemTagForMapResult(
        addedTags: 0,
        updatedTags: 0,
        removedObsoleteTags: 0,
        keptObsoleteTagsInUse: keptStaleInUse,
        keptObsoleteTagDetails: keptStaleDetails,
      );
    }

    final committed = await commitEntitiesInRootTxn(
      isar,
      isar.tags,
      toCreate: toCreate,
      toUpdate: toUpdate,
      toBump: tagsToBump,
      deleteIds: staleDeleteIds,
      idOf: (t) => t.id,
    );
    final actualUpdatedTags = committed.countedUpdated;
    final persistedTags = <Tag>[...toCreate, ...committed.liveUpdated];

    if (persistedTags.isNotEmpty && mapName.trim().isNotEmpty) {
      try {
        await LanSyncLocalStore().removeStaleEntityTombstones([
          for (final tag in persistedTags)
            if (normalizeTagUuid(tag.tagUuid).isNotEmpty)
              (
                entityType: LanSyncEntityTombstoneType.tag,
                entityKey: normalizeTagUuid(tag.tagUuid),
                mapName: mapName,
                updatedAtMs: tag.updatedAt.millisecondsSinceEpoch,
              ),
        ]);
      } catch (_) {}
    }

    return _EnsureSystemTagForMapResult(
      addedTags: toCreate.length,
      updatedTags: actualUpdatedTags,
      removedObsoleteTags: staleDeleteIds.length,
      keptObsoleteTagsInUse: keptStaleInUse,
      keptObsoleteTagDetails: keptStaleDetails,
    );
  }

  /// 为历史标签补齐或去重规范化 UUID。
  Future<TagUuidMigrationSummary> ensureTagUuids() async {
    final tags = await isar.tags.where().findAll();
    if (tags.isEmpty) {
      return const TagUuidMigrationSummary(migratedCount: 0);
    }

    final mapIds = tags.map((e) => e.mapId).toSet().toList(growable: false);
    final loadedMaps = await isar.gameMaps.getAll(mapIds);
    final mapById = <int, GameMap>{
      for (final map in loadedMaps.whereType<GameMap>()) map.id: map,
    };

    final ordered = tags.toList()
      ..sort((a, b) {
        if (a.isSystem != b.isSystem) {
          return a.isSystem ? -1 : 1;
        }
        return a.id.compareTo(b.id);
      });

    final occupiedByMap = <int, Set<String>>{};
    final toFix = <Tag>[];
    final details = <TagUuidMigrationDetail>[];
    for (final tag in ordered) {
      final mapOccupied =
          occupiedByMap.putIfAbsent(tag.mapId, () => <String>{});
      final current = tag.tagUuid.trim();
      final normalizedCurrent = normalizeTagUuid(current);
      var candidate = current;
      var normalizedCandidate = normalizedCurrent;
      String? reason;

      if (tag.isSystem &&
          (normalizedCurrent.isEmpty ||
              mapOccupied.contains(normalizedCurrent))) {
        final map = mapById[tag.mapId];
        if (map != null) {
          candidate = TagUuidService.buildSystemTagUuid(
            mapName: map.name,
            mapIconPath: map.iconPath,
            dimension: tag.dimension,
            tagName: tag.name,
          );
          normalizedCandidate = normalizeTagUuid(candidate);
          reason = normalizedCurrent.isEmpty ? '系统标签UUID为空' : '系统标签UUID冲突';
        }
      }

      if (normalizedCandidate.isEmpty ||
          mapOccupied.contains(normalizedCandidate)) {
        final previousEmpty = normalizedCandidate.isEmpty;
        do {
          candidate = TagUuidService.newRandomUuid();
          normalizedCandidate = normalizeTagUuid(candidate);
        } while (mapOccupied.contains(normalizedCandidate));
        reason = previousEmpty ? 'UUID为空' : 'UUID冲突';
      }

      mapOccupied.add(normalizedCandidate);
      if (candidate != current) {
        tag.tagUuid = candidate;
        tag.updatedAt = DateTime.now();
        toFix.add(tag);
        final map = mapById[tag.mapId];
        details.add(
          TagUuidMigrationDetail(
            tagId: tag.id,
            mapId: tag.mapId,
            mapName: map?.name ?? 'unknown',
            tagName: tag.name,
            dimension: tag.dimension,
            isSystem: tag.isSystem,
            oldUuid: current,
            newUuid: candidate,
            reason: reason ?? (current.isEmpty ? 'UUID为空' : 'UUID冲突'),
          ),
        );
      }
    }

    if (toFix.isEmpty) {
      return const TagUuidMigrationSummary(migratedCount: 0);
    }
    await isar.writeTxn(() async {
      await isar.tags.putAll(toFix);
    });
    return TagUuidMigrationSummary(
      migratedCount: toFix.length,
      details: details,
    );
  }

  Future<ObsoleteSystemTagUsageInfo> _buildObsoleteSystemTagUsageInfo({
    required GameMap map,
    required Tag tag,
    required List<GrenadeTag> grenadeBindings,
    required List<MapArea> areas,
    required Map<int, String> layerNameById,
  }) async {
    final loadedGrenades = await isar.grenades.getAll(
      grenadeBindings.map((b) => b.grenadeId).toList(growable: false),
    );
    final grenadeRefs = <String>[
      for (final grenade in loadedGrenades.whereType<Grenade>())
        '${grenade.title}#${grenade.id}',
    ]..sort();

    final areaRefs = areas.map((area) {
      final layerName = area.layerId == null
          ? 'Default'
          : (layerNameById[area.layerId!] ?? '未知楼层');
      return '${area.name}@$layerName#${area.id}';
    }).toList()
      ..sort();

    return ObsoleteSystemTagUsageInfo(
      mapId: map.id,
      mapName: map.name,
      tagId: tag.id,
      tagName: tag.name,
      tagUuid: tag.tagUuid,
      dimension: tag.dimension,
      grenadeRefs: grenadeRefs,
      areaRefs: areaRefs,
    );
  }

  List<_SystemTagDef> _buildRequiredSystemTagDefs(GameMap map) {
    final result = <_SystemTagDef>[];
    final seenKeys = <String>{};

    void addDef(int dimension, String name, int colorValue) {
      final key = buildSystemTagKey(dimension, name);
      if (!seenKeys.add(key)) return;
      result.add(_SystemTagDef(
        dimension: dimension,
        name: name,
        colorValue: colorValue,
      ));
    }

    for (final entry in commonSystemTags.entries) {
      final color = dimensionColors[entry.key] ?? 0xFF607D8B;
      for (final name in entry.value) {
        addDef(entry.key, name, color);
      }
    }

    final areaNames = resolveMapPreset(map, mapAreaPresets) ?? const <String>[];
    final areaColor = dimensionColors[TagDimension.area] ?? 0xFF4CAF50;
    for (final name in areaNames) {
      addDef(TagDimension.area, name, areaColor);
    }

    return result;
  }
}

class _EnsureSystemTagForMapResult {
  final int addedTags;
  final int updatedTags;
  final int removedObsoleteTags;
  final int keptObsoleteTagsInUse;
  final List<ObsoleteSystemTagUsageInfo> keptObsoleteTagDetails;

  const _EnsureSystemTagForMapResult({
    required this.addedTags,
    required this.updatedTags,
    required this.removedObsoleteTags,
    required this.keptObsoleteTagsInUse,
    this.keptObsoleteTagDetails = const <ObsoleteSystemTagUsageInfo>[],
  });
}

class _SystemTagDef {
  final int dimension;
  final String name;
  final int colorValue;

  const _SystemTagDef({
    required this.dimension,
    required this.name,
    required this.colorValue,
  });
}
