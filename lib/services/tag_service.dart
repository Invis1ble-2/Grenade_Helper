import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';

import '../models.dart';
import '../models/grenade_tag.dart';
import '../models/map_area.dart';
import '../models/tag.dart';
import 'lan_sync/lan_sync_local_store.dart';
import 'tag/builtin_area_importer.dart';
import 'tag/system_tag_ensurer.dart';
import 'tag/tag_sync_models.dart';
import 'tag_uuid_service.dart';

export 'tag/tag_sync_models.dart'
    show
        DefaultAreaTagReimportSummary,
        AreaTagSyncDetail,
        EnsureSystemTagSummary,
        ObsoleteSystemTagUsageInfo,
        TagUuidMigrationSummary,
        TagUuidMigrationDetail;

class TagService {
  final Isar isar;
  late final SystemTagEnsurer _systemEnsurer = SystemTagEnsurer(isar);
  late final BuiltinAreaImporter _areaImporter = BuiltinAreaImporter(isar);

  TagService(this.isar);

  Future<void> _touchGrenadesForTagRelationChanges(
    Iterable<int> grenadeIds,
  ) async {
    final ids = grenadeIds.toSet().toList(growable: false);
    if (ids.isEmpty) return;
    final grenades = await isar.grenades.getAll(ids);
    final toUpdate = <Grenade>[];
    final now = DateTime.now();
    for (final grenade in grenades) {
      if (grenade == null) continue;
      grenade.updatedAt = now;
      grenade.hasLocalEdits = true;
      toUpdate.add(grenade);
    }
    if (toUpdate.isEmpty) return;
    await isar.writeTxn(() async {
      await isar.grenades.putAll(toUpdate);
    });
  }

  Future<void> _touchGrenadeForTagRelationChange(int grenadeId) {
    return _touchGrenadesForTagRelationChanges([grenadeId]);
  }

  Future<void> saveCustomDimensionName(int dimension, String name) {
    return _systemEnsurer.saveCustomDimensionName(dimension, name);
  }

  Future<void> _ensureUniqueTagName({
    required int mapId,
    required int dimension,
    required String name,
    int? excludingTagId,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw StateError('标签名称不能为空');
    }
    final targetKey = trimmed.toLowerCase();
    final sameDimensionTags = await isar.tags
        .filter()
        .mapIdEqualTo(mapId)
        .dimensionEqualTo(dimension)
        .findAll();
    final conflict = sameDimensionTags.any((item) {
      if (excludingTagId != null && item.id == excludingTagId) return false;
      return item.name.trim().toLowerCase() == targetKey;
    });
    if (conflict) {
      throw StateError('当前分组下已存在同名标签');
    }
  }

  Future<void> clearDeletedSystemTagRecordsForMap(int mapId) {
    return _systemEnsurer.clearDeletedRecordsForMap(mapId);
  }

  /// 初始化地图的系统标签并首次导入内置区域几何数据。
  Future<void> initializeSystemTags(int mapId, String mapName) async {
    await _systemEnsurer.applyPersistedCustomDimensionNames();
    final map = await isar.gameMaps.get(mapId);
    if (map == null) return;

    await _systemEnsurer.ensureForMap(map, mapNameFallback: mapName);
    await _areaImporter.importMissingAreasForMap(map);
  }

  Future<EnsureSystemTagSummary> ensureSystemTagsForAllMaps({
    bool cleanupObsoleteSystemTags = true,
  }) {
    return _systemEnsurer.ensureForAllMaps(
      cleanupObsoleteSystemTags: cleanupObsoleteSystemTags,
    );
  }

  /// 为所有地图补齐内置区域标签与区域几何数据（默认非破坏性）。
  Future<DefaultAreaTagReimportSummary>
      initializeBuiltinAreaMetadataForAllMaps({
    bool forceOverwrite = false,
  }) {
    return _areaImporter.initializeForAllMaps(forceOverwrite: forceOverwrite);
  }

  Future<Map<int, List<Tag>>> getTagsByDimension(int mapId) async {
    final tags = await getAllTags(mapId);
    final grouped = <int, List<Tag>>{};
    for (final tag in tags) {
      grouped.putIfAbsent(tag.dimension, () => []).add(tag);
    }
    return grouped;
  }

  Future<List<Tag>> getAllTags(int mapId) {
    return isar.tags.filter().mapIdEqualTo(mapId).sortBySortOrder().findAll();
  }

  Future<Tag> createTag(
    int mapId,
    String name,
    int color, {
    int dimension = TagDimension.custom,
  }) async {
    await _ensureUniqueTagName(
      mapId: mapId,
      dimension: dimension,
      name: name,
    );
    final maxOrder = await isar.tags
        .filter()
        .mapIdEqualTo(mapId)
        .sortBySortOrderDesc()
        .findFirst();
    final now = DateTime.now();
    final tag = Tag(
      tagUuid: TagUuidService.newRandomUuid(),
      name: name,
      colorValue: color,
      dimension: dimension,
      isSystem: false,
      sortOrder: (maxOrder?.sortOrder ?? 0) + 1,
      mapId: mapId,
      updated: now,
    );
    await isar.writeTxn(() async {
      tag.updatedAt = DateTime.now();
      await isar.tags.put(tag);
    });
    return tag;
  }

  Future<Map<int, String>> _loadLayerNameById(
    GameMap? map,
    Iterable<int?> layerIds,
  ) async {
    final result = <int, String>{};
    if (map != null) {
      await map.layers.load();
      for (final layer in map.layers) {
        result[layer.id] = layer.name;
      }
    }
    for (final layerId in layerIds) {
      if (layerId == null || result.containsKey(layerId)) continue;
      final layer = await isar.mapLayers.get(layerId);
      if (layer != null) {
        result[layerId] = layer.name;
      }
    }
    return result;
  }

  LanSyncEntityTombstoneEntry _buildAreaTombstoneEntry({
    required String tagUuid,
    required String tagName,
    required String mapName,
    required String layerName,
    required int deletedAt,
  }) {
    return LanSyncEntityTombstoneEntry(
      entityType: LanSyncEntityTombstoneType.area,
      entityKey: '$tagUuid|${layerName.trim().toLowerCase()}',
      mapName: mapName,
      deletedAt: deletedAt,
      payload: {
        'tagUuid': tagUuid,
        'tagName': tagName,
        'layerName': layerName,
      },
    );
  }

  Future<void> updateTag(Tag tag) async {
    await _ensureUniqueTagName(
      mapId: tag.mapId,
      dimension: tag.dimension,
      name: tag.name,
      excludingTagId: tag.id,
    );
    final original = await isar.tags.get(tag.id);
    String? deletedSystemUuidToMark;
    final now = DateTime.now();
    final dimensionDemotedFromArea = original != null &&
        original.dimension == TagDimension.area &&
        tag.dimension != TagDimension.area;
    if (original != null && original.isSystem) {
      final renamed = original.name.trim() != tag.name.trim();
      final dimensionChanged = original.dimension != tag.dimension;
      // 系统标签一旦改名或换维度则转为自定义标签，并记录原系统 UUID 防复活。
      if (renamed || dimensionChanged) {
        deletedSystemUuidToMark = original.tagUuid;
        tag.isSystem = false;
        tag.tagUuid = TagUuidService.newRandomUuid();
      }
    }

    final linkedAreas =
        await isar.mapAreas.filter().tagIdEqualTo(tag.id).findAll();

    await isar.writeTxn(() async {
      tag.updatedAt = now;
      await isar.tags.put(tag);
      if (linkedAreas.isEmpty) return;

      if (dimensionDemotedFromArea) {
        await isar.mapAreas.filter().tagIdEqualTo(tag.id).deleteAll();
        return;
      }

      final areasToUpdate = <MapArea>[];
      for (final area in linkedAreas) {
        var changed = false;
        if (area.name != tag.name) {
          area.name = tag.name;
          changed = true;
        }
        if (area.colorValue != tag.colorValue) {
          area.colorValue = tag.colorValue;
          changed = true;
        }
        if (changed) {
          area.updatedAt = now;
          areasToUpdate.add(area);
        }
      }
      if (areasToUpdate.isNotEmpty) {
        await isar.mapAreas.putAll(areasToUpdate);
      }
    });

    final tombstones = <LanSyncEntityTombstoneEntry>[];
    final deletedAt = now.millisecondsSinceEpoch;
    final map = (deletedSystemUuidToMark != null ||
            (dimensionDemotedFromArea && linkedAreas.isNotEmpty))
        ? await isar.gameMaps.get(tag.mapId)
        : null;
    final mapName = map?.name.trim() ?? '';
    final layerNameById = linkedAreas.isNotEmpty &&
            (deletedSystemUuidToMark != null || dimensionDemotedFromArea)
        ? await _loadLayerNameById(map, linkedAreas.map((e) => e.layerId))
        : const <int, String>{};

    if (deletedSystemUuidToMark != null) {
      final oldUuid = deletedSystemUuidToMark.trim();
      await _systemEnsurer.markDeletedSystemTagUuid(tag.mapId, oldUuid);
      final links =
          await isar.grenadeTags.filter().tagIdEqualTo(tag.id).findAll();
      await _touchGrenadesForTagRelationChanges(links.map((e) => e.grenadeId));

      if (mapName.isNotEmpty && oldUuid.isNotEmpty) {
        tombstones.add(
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: oldUuid,
            mapName: mapName,
            deletedAt: deletedAt,
            payload: {
              'tagUuid': oldUuid,
              'tagName': original?.name ?? tag.name,
              'dimension': original?.dimension ?? tag.dimension,
              'colorValue': original?.colorValue ?? tag.colorValue,
              'deleteRelatedAreas':
                  dimensionDemotedFromArea && linkedAreas.isNotEmpty,
            },
          ),
        );
      }
    }

    if ((dimensionDemotedFromArea || deletedSystemUuidToMark != null) &&
        linkedAreas.isNotEmpty) {
      final areaTombstoneUuid = (deletedSystemUuidToMark ?? tag.tagUuid).trim();
      final seenAreaKeys = <String>{};
      for (final area in linkedAreas) {
        final layerName = area.layerId == null
            ? 'Default'
            : (layerNameById[area.layerId!] ?? 'Default');
        if (mapName.isNotEmpty && areaTombstoneUuid.isNotEmpty) {
          final entry = _buildAreaTombstoneEntry(
            tagUuid: areaTombstoneUuid,
            tagName: original?.name ?? tag.name,
            mapName: mapName,
            layerName: layerName,
            deletedAt: deletedAt,
          );
          if (seenAreaKeys.add(entry.entityKey)) {
            tombstones.add(entry);
          }
        }
        if (dimensionDemotedFromArea &&
            original.isSystem &&
            areaTombstoneUuid.isNotEmpty) {
          await _systemEnsurer.markDeletedBuiltinAreaKey(
            area.mapId,
            areaTombstoneUuid,
            layerName,
          );
        }
      }
    }

    if (tombstones.isNotEmpty) {
      await LanSyncLocalStore().upsertEntityTombstones(tombstones);
    }
  }

  Future<TagUuidMigrationSummary> ensureTagUuids() {
    return _systemEnsurer.ensureTagUuids();
  }

  Future<void> deleteTag(int tagId, {bool deleteRelatedAreas = false}) async {
    final tag = await isar.tags.get(tagId);
    final linkedAreas =
        await isar.mapAreas.filter().tagIdEqualTo(tagId).findAll();
    // 存在关联区域时强制清理，避免留下指向不存在 tagId 的悬空外键。
    final shouldDeleteRelatedAreas =
        deleteRelatedAreas || linkedAreas.isNotEmpty;
    final tombstones = <LanSyncEntityTombstoneEntry>[];
    final builtinAreaKeysToMark = <({int mapId, String uuid, String layer})>[];
    if (tag != null) {
      final map = await isar.gameMaps.get(tag.mapId);
      final mapName = map?.name.trim() ?? '';
      final tagUuid = tag.tagUuid.trim();
      final deletedAt = DateTime.now().millisecondsSinceEpoch;
      if (mapName.isNotEmpty && tagUuid.isNotEmpty) {
        tombstones.add(
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: tagUuid,
            mapName: mapName,
            deletedAt: deletedAt,
            payload: {
              'tagUuid': tagUuid,
              'tagName': tag.name,
              'dimension': tag.dimension,
              'colorValue': tag.colorValue,
              'deleteRelatedAreas': shouldDeleteRelatedAreas,
            },
          ),
        );
      }
      if (shouldDeleteRelatedAreas && linkedAreas.isNotEmpty) {
        final layerNameById = await _loadLayerNameById(
          map,
          linkedAreas.map((e) => e.layerId),
        );
        final seenAreaKeys = <String>{};
        for (final area in linkedAreas) {
          final layerName = area.layerId == null
              ? 'Default'
              : (layerNameById[area.layerId!] ?? 'Default');
          if (mapName.isNotEmpty && tagUuid.isNotEmpty) {
            final entry = _buildAreaTombstoneEntry(
              tagUuid: tagUuid,
              tagName: tag.name,
              mapName: mapName,
              layerName: layerName,
              deletedAt: deletedAt,
            );
            if (seenAreaKeys.add(entry.entityKey)) {
              tombstones.add(entry);
            }
          }
          if (tag.isSystem && tagUuid.isNotEmpty) {
            builtinAreaKeysToMark.add((
              mapId: area.mapId,
              uuid: tagUuid,
              layer: layerName,
            ));
          }
        }
      }
    }

    final affectedGrenadeIds = <int>{};
    await isar.writeTxn(() async {
      final links =
          await isar.grenadeTags.filter().tagIdEqualTo(tagId).findAll();
      for (final link in links) {
        affectedGrenadeIds.add(link.grenadeId);
      }
      if (links.isNotEmpty) {
        await isar.grenadeTags.deleteAll(
          links.map((link) => link.id).toList(growable: false),
        );
      }
      if (shouldDeleteRelatedAreas) {
        await isar.mapAreas.filter().tagIdEqualTo(tagId).deleteAll();
      }
      await isar.tags.delete(tagId);
    });
    await _touchGrenadesForTagRelationChanges(affectedGrenadeIds);

    if (tombstones.isNotEmpty) {
      await LanSyncLocalStore().upsertEntityTombstones(tombstones);
    }
    if (tag != null && tag.isSystem) {
      await _systemEnsurer.markDeletedSystemTagUuid(tag.mapId, tag.tagUuid);
      for (final item in builtinAreaKeysToMark) {
        await _systemEnsurer.markDeletedBuiltinAreaKey(
          item.mapId,
          item.uuid,
          item.layer,
        );
      }
    }
  }

  Future<void> addTagToGrenade(int grenadeId, int tagId) async {
    final exists = await isar.grenadeTags
        .filter()
        .grenadeIdEqualTo(grenadeId)
        .and()
        .tagIdEqualTo(tagId)
        .findFirst();
    if (exists != null) return;
    await isar.writeTxn(() async {
      await isar.grenadeTags
          .put(GrenadeTag(grenadeId: grenadeId, tagId: tagId));
    });
    await _touchGrenadeForTagRelationChange(grenadeId);
  }

  Future<void> removeTagFromGrenade(int grenadeId, int tagId) async {
    var changed = false;
    await isar.writeTxn(() async {
      final removed = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(grenadeId)
          .and()
          .tagIdEqualTo(tagId)
          .deleteAll();
      changed = removed > 0;
    });
    if (changed) {
      await _touchGrenadeForTagRelationChange(grenadeId);
    }
  }

  Future<Set<int>> getGrenadeTagIds(int grenadeId) async {
    final grenadeTags =
        await isar.grenadeTags.filter().grenadeIdEqualTo(grenadeId).findAll();
    return grenadeTags.map((gt) => gt.tagId).toSet();
  }

  Future<List<Tag>> getGrenadeTags(int grenadeId) async {
    final tagIds = await getGrenadeTagIds(grenadeId);
    if (tagIds.isEmpty) return [];
    final tags = await isar.tags.getAll(tagIds.toList(growable: false));
    return tags.whereType<Tag>().toList();
  }

  /// 按选中标签并集筛选道具。
  Future<List<Grenade>> filterByTags(
    List<Grenade> grenades,
    Set<int> selectedTagIds,
  ) async {
    if (selectedTagIds.isEmpty) return grenades;
    final result = <Grenade>[];
    for (final grenade in grenades) {
      final grenadeTags = await getGrenadeTagIds(grenade.id);
      if (selectedTagIds.any(grenadeTags.contains)) {
        result.add(grenade);
      }
    }
    return result;
  }

  Future<Map<String, List<Grenade>>> getTacticalPackages(
    List<Grenade> grenades,
  ) async {
    final packages = <String, List<Grenade>>{};
    for (final grenade in grenades) {
      final tagIds = await getGrenadeTagIds(grenade.id);
      if (tagIds.isEmpty) continue;
      final key = (tagIds.toList()..sort()).join(',');
      packages.putIfAbsent(key, () => []).add(grenade);
    }
    return packages;
  }

  Future<void> setGrenadeTags(int grenadeId, Set<int> tagIds) async {
    final existingLinks =
        await isar.grenadeTags.filter().grenadeIdEqualTo(grenadeId).findAll();
    final existingTagIds = existingLinks.map((e) => e.tagId).toSet();
    final normalizedTagIds = Set<int>.from(tagIds);
    if (setEquals(existingTagIds, normalizedTagIds)) {
      return;
    }
    await isar.writeTxn(() async {
      await isar.grenadeTags.filter().grenadeIdEqualTo(grenadeId).deleteAll();
      for (final tagId in normalizedTagIds) {
        await isar.grenadeTags
            .put(GrenadeTag(grenadeId: grenadeId, tagId: tagId));
      }
    });
    await _touchGrenadeForTagRelationChange(grenadeId);
  }
}
