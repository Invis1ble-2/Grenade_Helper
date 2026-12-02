import 'package:isar_community/isar.dart';

import '../models.dart';
import '../models/grenade_tag.dart';
import '../models/map_area.dart';
import '../models/tag.dart';
import '../widgets/tag_editor/tag_role_helpers.dart';
import 'lan_sync/lan_sync_local_store.dart';
import 'tag/builtin_area_importer.dart';
import 'tag/system_tag_ensurer.dart';
import 'tag/tag_preset_resolver.dart';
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

  Future<Set<int>> _loadMapRoleTagIdsInTxn(int mapId) async {
    final roleTags = await isar.tags
        .filter()
        .mapIdEqualTo(mapId)
        .dimensionEqualTo(TagDimension.role)
        .findAll();
    return roleTags.where(isRoleTeamTag).map((t) => t.id).toSet();
  }

  Future<int?> _resolveRemainingRoleTeamInTxn(
    int grenadeId,
    Set<int> mapRoleTagIds,
  ) async {
    final links =
        await isar.grenadeTags.filter().grenadeIdEqualTo(grenadeId).findAll();
    final remainingRoleIds = links
        .map((l) => l.tagId)
        .where(mapRoleTagIds.contains)
        .toSet()
        .toList(growable: false);
    if (remainingRoleIds.isEmpty) return null;
    final tags = await isar.tags.getAll(remainingRoleIds);
    for (final tag in tags) {
      if (tag == null) continue;
      final team = roleTagToTeamType(tag);
      if (team != null) return team;
    }
    return null;
  }

  Future<void> _syncGrenadesAfterTagUpdateInTxn({
    required Tag liveTag,
    required int? oldRoleTeam,
    required bool shouldTouchCustomUpdatedAt,
    required DateTime now,
  }) async {
    final newRoleTeam = roleTagToTeamType(liveTag);
    final roleMappingChanged = oldRoleTeam != newRoleTeam;
    if (!roleMappingChanged && !shouldTouchCustomUpdatedAt) return;

    final links =
        await isar.grenadeTags.filter().tagIdEqualTo(liveTag.id).findAll();
    final boundIds =
        links.map((l) => l.grenadeId).toSet().toList(growable: false);
    if (boundIds.isEmpty) return;

    final grenades = await isar.grenades.getAll(boundIds);
    final mapRoleTagIds = roleMappingChanged
        ? await _loadMapRoleTagIdsInTxn(liveTag.mapId)
        : const <int>{};
    final grenadesToSave = <Grenade>[];

    for (final grenade in grenades) {
      if (grenade == null) continue;
      var changed = false;
      if (roleMappingChanged) {
        if (newRoleTeam != null) {
          final gLinks = await isar.grenadeTags
              .filter()
              .grenadeIdEqualTo(grenade.id)
              .findAll();
          final conflictIds = gLinks
              .where(
                (l) => l.tagId != liveTag.id && mapRoleTagIds.contains(l.tagId),
              )
              .map((l) => l.id)
              .toList(growable: false);
          if (conflictIds.isNotEmpty) {
            await isar.grenadeTags.deleteAll(conflictIds);
          }
          if (grenade.team != newRoleTeam) {
            grenade.team = newRoleTeam;
            changed = true;
          }
        } else {
          final remainingTeam =
              await _resolveRemainingRoleTeamInTxn(grenade.id, mapRoleTagIds);
          final nextTeam = remainingTeam ?? TeamType.all;
          if (grenade.team != nextTeam) {
            grenade.team = nextTeam;
            changed = true;
          }
        }
      }
      if (shouldTouchCustomUpdatedAt || changed) {
        grenade.updatedAt = now;
        changed = true;
      }
      if (changed) {
        grenadesToSave.add(grenade);
      }
    }

    if (grenadesToSave.isNotEmpty) {
      await isar.grenades.putAll(grenadesToSave);
    }
  }

  Future<void> _touchGrenadesForTagRelationChanges(
    Iterable<int> grenadeIds,
  ) async {
    final ids = grenadeIds.toSet().toList(growable: false);
    if (ids.isEmpty || !isar.isOpen) return;
    final grenades = await isar.grenades.getAll(ids);
    if (!isar.isOpen) return;
    final toUpdate = <Grenade>[];
    final now = DateTime.now();
    for (final grenade in grenades) {
      if (grenade == null) continue;
      grenade.updatedAt = now;
      grenade.hasLocalEdits = true;
      toUpdate.add(grenade);
    }
    if (toUpdate.isEmpty || !isar.isOpen) return;
    await isar.writeTxn(() async {
      await isar.grenades.putAll(toUpdate);
    });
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
    if (!isar.isOpen) return;
    final targetKey = normalizeTagName(trimmed);
    final sameDimensionTags = await isar.tags
        .filter()
        .mapIdEqualTo(mapId)
        .dimensionEqualTo(dimension)
        .findAll();
    final conflict = sameDimensionTags.any((item) {
      if (excludingTagId != null && item.id == excludingTagId) return false;
      return normalizeTagName(item.name) == targetKey;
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
    if (!isar.isOpen) return;
    try {
      await SystemTagEnsurer.runSerializedForMap(
        isar,
        mapId,
        () async {
          if (!isar.isOpen) return;
          final map = await SystemTagEnsurer.runIsarInRootZone(
            () => isar.isOpen ? isar.gameMaps.get(mapId) : Future.value(null),
          );
          if (map == null || !isar.isOpen) return;

          await _systemEnsurer.ensureForMap(map, mapNameFallback: mapName);
          if (!isar.isOpen) return;
          await _areaImporter.importMissingAreasForMap(map);
        },
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<EnsureSystemTagSummary> ensureSystemTagsForAllMaps({
    bool cleanupObsoleteSystemTags = true,
  }) async {
    const emptySummary = EnsureSystemTagSummary(
      processedMaps: 0,
      addedTags: 0,
      updatedTags: 0,
      removedObsoleteTags: 0,
      keptObsoleteTagsInUse: 0,
      keptObsoleteTagDetails: <ObsoleteSystemTagUsageInfo>[],
    );
    if (!isar.isOpen) return emptySummary;
    try {
      return await _systemEnsurer.ensureForAllMaps(
        cleanupObsoleteSystemTags: cleanupObsoleteSystemTags,
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
      return emptySummary;
    }
  }

  /// 为所有地图补齐内置区域标签与区域几何数据（默认非破坏性）。
  Future<DefaultAreaTagReimportSummary>
      initializeBuiltinAreaMetadataForAllMaps({
    bool forceOverwrite = false,
  }) async {
    const emptySummary = DefaultAreaTagReimportSummary(
      processedMaps: 0,
      mapsWithPresets: 0,
      addedTags: 0,
      updatedTags: 0,
      mapsWithAreaData: 0,
      addedAreas: 0,
      updatedAreas: 0,
      removedDuplicateAreas: 0,
    );
    if (!isar.isOpen) return emptySummary;
    try {
      return await _areaImporter.initializeForAllMaps(
        forceOverwrite: forceOverwrite,
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
      return emptySummary;
    }
  }

  Future<Map<int, List<Tag>>> getTagsByDimension(int mapId) async {
    if (!isar.isOpen) return <int, List<Tag>>{};
    final tags = await getAllTags(mapId);
    final grouped = <int, List<Tag>>{};
    for (final tag in tags) {
      grouped.putIfAbsent(tag.dimension, () => []).add(tag);
    }
    return grouped;
  }

  Future<List<Tag>> getAllTags(int mapId) async {
    if (!isar.isOpen) return <Tag>[];
    try {
      return await isar.tags
          .filter()
          .mapIdEqualTo(mapId)
          .sortBySortOrder()
          .findAll();
    } on IsarError {
      if (isar.isOpen) rethrow;
      return <Tag>[];
    }
  }

  Tag _buildUnpersistedTag(
    int mapId,
    String name,
    int color,
    int dimension,
  ) {
    return Tag(
      tagUuid: '',
      name: name,
      colorValue: color,
      dimension: dimension,
      isSystem: false,
      sortOrder: 0,
      mapId: mapId,
    );
  }

  Future<Tag> createTag(
    int mapId,
    String name,
    int color, {
    int dimension = TagDimension.custom,
  }) async {
    final trimmedName = name.trim();
    if (!isar.isOpen) {
      return _buildUnpersistedTag(mapId, trimmedName, color, dimension);
    }
    try {
      return await SystemTagEnsurer.runSerializedForMap(
        isar,
        mapId,
        () => SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) {
            return _buildUnpersistedTag(mapId, trimmedName, color, dimension);
          }
          await _ensureUniqueTagName(
            mapId: mapId,
            dimension: dimension,
            name: trimmedName,
          );
          if (!isar.isOpen) {
            return _buildUnpersistedTag(mapId, trimmedName, color, dimension);
          }
          final maxOrder = await isar.tags
              .filter()
              .mapIdEqualTo(mapId)
              .sortBySortOrderDesc()
              .findFirst();
          if (!isar.isOpen) {
            return _buildUnpersistedTag(mapId, trimmedName, color, dimension);
          }
          final now = DateTime.now();
          final tag = Tag(
            tagUuid: TagUuidService.newRandomUuid(),
            name: trimmedName,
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
        }),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
      return _buildUnpersistedTag(mapId, trimmedName, color, dimension);
    }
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
    final normalizedUuid = normalizeTagUuid(tagUuid);
    return LanSyncEntityTombstoneEntry(
      entityType: LanSyncEntityTombstoneType.area,
      entityKey: '$normalizedUuid|${layerName.trim().toLowerCase()}',
      mapName: mapName,
      deletedAt: deletedAt,
      payload: {
        'tagUuid': normalizedUuid,
        'tagName': tagName,
        'layerName': layerName,
      },
    );
  }

  Future<void> updateTag(Tag tag) async {
    if (!isar.isOpen) return;
    try {
      await SystemTagEnsurer.runSerializedForMap(
        isar,
        tag.mapId,
        () => SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          final original = await isar.tags.get(tag.id);
          if (original == null || !isar.isOpen) return;

          final trimmedName = tag.name.trim();
          await _ensureUniqueTagName(
            mapId: tag.mapId,
            dimension: tag.dimension,
            name: trimmedName,
            excludingTagId: tag.id,
          );
          if (!isar.isOpen) return;
          String? deletedSystemUuidToMark;
          final now = DateTime.now();
          final oldRoleTeam = roleTagToTeamType(original);
          final metadataChanged = original.name != trimmedName ||
              original.colorValue != tag.colorValue ||
              original.dimension != tag.dimension;
          final dimensionDemotedFromArea =
              original.dimension == TagDimension.area &&
                  tag.dimension != TagDimension.area;
          var nextIsSystem = tag.isSystem;
          var nextTagUuid = tag.tagUuid;
          if (original.isSystem) {
            final renamed = original.name.trim() != trimmedName;
            final dimensionChanged = original.dimension != tag.dimension;
            // 系统标签一旦改名或换维度则转为自定义标签，并记录原系统 UUID 防复活。
            if (renamed || dimensionChanged) {
              deletedSystemUuidToMark = normalizeTagUuid(original.tagUuid);
              nextIsSystem = false;
              nextTagUuid = TagUuidService.newRandomUuid();
            }
          }

          final linkedAreas =
              await isar.mapAreas.filter().tagIdEqualTo(tag.id).findAll();
          if (!isar.isOpen) return;

          var committed = false;
          await isar.writeTxn(() async {
            final liveTag = await isar.tags.get(tag.id);
            if (liveTag == null) return;
            liveTag
              ..name = trimmedName
              ..colorValue = tag.colorValue
              ..dimension = tag.dimension
              ..groupName = tag.groupName
              ..isSystem = nextIsSystem
              ..sortOrder = tag.sortOrder
              ..mapId = tag.mapId
              ..tagUuid = nextTagUuid
              ..updatedAt = now;
            await isar.tags.put(liveTag);
            committed = true;

            await _syncGrenadesAfterTagUpdateInTxn(
              liveTag: liveTag,
              oldRoleTeam: oldRoleTeam,
              shouldTouchCustomUpdatedAt:
                  !original.isSystem && metadataChanged,
              now: now,
            );

            final liveLinkedAreas =
                await isar.mapAreas.filter().tagIdEqualTo(tag.id).findAll();
            if (liveLinkedAreas.isEmpty) return;

            if (dimensionDemotedFromArea) {
              await isar.mapAreas.filter().tagIdEqualTo(tag.id).deleteAll();
              return;
            }

            final areasToUpdate = <MapArea>[];
            for (final area in liveLinkedAreas) {
              var changed = false;
              if (area.name != liveTag.name) {
                area.name = liveTag.name;
                changed = true;
              }
              if (area.colorValue != liveTag.colorValue) {
                area.colorValue = liveTag.colorValue;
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
          if (!committed || !isar.isOpen) return;
          tag
            ..name = trimmedName
            ..isSystem = nextIsSystem
            ..tagUuid = nextTagUuid
            ..updatedAt = now;

          final tombstones = <LanSyncEntityTombstoneEntry>[];
          final deletedAt = now.millisecondsSinceEpoch;
          final map = (deletedSystemUuidToMark != null ||
                  (dimensionDemotedFromArea && linkedAreas.isNotEmpty))
              ? await isar.gameMaps.get(tag.mapId)
              : null;
          if (!isar.isOpen) return;
          final mapName = map?.name.trim() ?? '';
          final layerNameById = linkedAreas.isNotEmpty &&
                  (deletedSystemUuidToMark != null || dimensionDemotedFromArea)
              ? await _loadLayerNameById(map, linkedAreas.map((e) => e.layerId))
              : const <int, String>{};
          if (!isar.isOpen) return;

          if (deletedSystemUuidToMark != null) {
            final oldUuid = normalizeTagUuid(deletedSystemUuidToMark);
            await _systemEnsurer.markDeletedSystemTagUuid(tag.mapId, oldUuid);
            if (!isar.isOpen) return;
            final links =
                await isar.grenadeTags.filter().tagIdEqualTo(tag.id).findAll();
            await _touchGrenadesForTagRelationChanges(
              links.map((e) => e.grenadeId),
            );

            if (mapName.isNotEmpty && oldUuid.isNotEmpty) {
              tombstones.add(
                LanSyncEntityTombstoneEntry(
                  entityType: LanSyncEntityTombstoneType.tag,
                  entityKey: oldUuid,
                  mapName: mapName,
                  deletedAt: deletedAt,
                  payload: {
                    'tagUuid': oldUuid,
                    'tagName': original.name,
                    'dimension': original.dimension,
                    'colorValue': original.colorValue,
                    'deleteRelatedAreas':
                        dimensionDemotedFromArea && linkedAreas.isNotEmpty,
                  },
                ),
              );
            }
          }

          if ((dimensionDemotedFromArea || deletedSystemUuidToMark != null) &&
              linkedAreas.isNotEmpty) {
            final areaTombstoneUuid =
                normalizeTagUuid(deletedSystemUuidToMark ?? tag.tagUuid);
            final seenAreaKeys = <String>{};
            for (final area in linkedAreas) {
              final layerName = area.layerId == null
                  ? 'Default'
                  : (layerNameById[area.layerId!] ?? 'Default');
              if (mapName.isNotEmpty && areaTombstoneUuid.isNotEmpty) {
                final entry = _buildAreaTombstoneEntry(
                  tagUuid: areaTombstoneUuid,
                  tagName: original.name,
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

          if (tombstones.isNotEmpty && isar.isOpen) {
            await LanSyncLocalStore().upsertEntityTombstones(tombstones);
          }
        }),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<TagUuidMigrationSummary> ensureTagUuids() async {
    if (!isar.isOpen) return const TagUuidMigrationSummary(migratedCount: 0);
    try {
      return await _systemEnsurer.ensureTagUuids();
    } on IsarError {
      if (isar.isOpen) rethrow;
      return const TagUuidMigrationSummary(migratedCount: 0);
    }
  }

  Future<void> deleteTag(int tagId, {bool deleteRelatedAreas = false}) async {
    if (!isar.isOpen) return;
    try {
      final preCheckTag = await SystemTagEnsurer.runIsarInRootZone(
        () => isar.isOpen ? isar.tags.get(tagId) : Future.value(null),
      );
      if (!isar.isOpen) return;
      var mapId = preCheckTag?.mapId;
      if (mapId == null) {
        final orphanArea = await SystemTagEnsurer.runIsarInRootZone(
          () => isar.isOpen
              ? isar.mapAreas.filter().tagIdEqualTo(tagId).findFirst()
              : Future.value(null),
        );
        if (!isar.isOpen) return;
        mapId = orphanArea?.mapId;
      }
      if (mapId == null) {
        await SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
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
          });
          await _touchGrenadesForTagRelationChanges(affectedGrenadeIds);
        });
        return;
      }

      await SystemTagEnsurer.runSerializedForMap(
        isar,
        mapId,
        () => SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          final tag = await isar.tags.get(tagId);
          if (!isar.isOpen) return;
          final linkedAreas =
              await isar.mapAreas.filter().tagIdEqualTo(tagId).findAll();
          if (!isar.isOpen) return;
          // 存在关联区域时强制清理，避免留下指向不存在 tagId 的悬空外键。
          final shouldDeleteRelatedAreas =
              deleteRelatedAreas || linkedAreas.isNotEmpty;
          final tombstones = <LanSyncEntityTombstoneEntry>[];
          final builtinAreaKeysToMark =
              <({int mapId, String uuid, String layer})>[];
          if (tag != null) {
            final map = await isar.gameMaps.get(tag.mapId);
            if (!isar.isOpen) return;
            final mapName = map?.name.trim() ?? '';
            final tagUuid = normalizeTagUuid(tag.tagUuid);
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
              if (!isar.isOpen) return;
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

          if (!isar.isOpen) return;
          final isDeletedRoleTag = tag != null && isRoleTeamTag(tag);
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
            if (isDeletedRoleTag && affectedGrenadeIds.isNotEmpty) {
              final mapRoleTagIds = await _loadMapRoleTagIdsInTxn(tag.mapId);
              final grenades = await isar.grenades
                  .getAll(affectedGrenadeIds.toList(growable: false));
              final grenadesToReset = <Grenade>[];
              for (final grenade in grenades) {
                if (grenade == null) continue;
                final remainingTeam = await _resolveRemainingRoleTeamInTxn(
                  grenade.id,
                  mapRoleTagIds,
                );
                final nextTeam = remainingTeam ?? TeamType.all;
                if (grenade.team != nextTeam) {
                  grenade.team = nextTeam;
                  grenadesToReset.add(grenade);
                }
              }
              if (grenadesToReset.isNotEmpty) {
                await isar.grenades.putAll(grenadesToReset);
              }
            }
          });
          // 删除提交后优先落盘防复活黑名单，再处理关联触摸与独立容错的墓碑同步。
          if (tag != null && tag.isSystem) {
            await _systemEnsurer.markDeletedSystemTagUuid(
              tag.mapId,
              normalizeTagUuid(tag.tagUuid),
            );
            for (final item in builtinAreaKeysToMark) {
              await _systemEnsurer.markDeletedBuiltinAreaKey(
                item.mapId,
                normalizeTagUuid(item.uuid),
                item.layer,
              );
            }
          }
          if (!isar.isOpen) return;
          await _touchGrenadesForTagRelationChanges(affectedGrenadeIds);

          if (!isar.isOpen) return;
          if (tombstones.isNotEmpty) {
            try {
              await LanSyncLocalStore().upsertEntityTombstones(tombstones);
            } catch (_) {}
          }
        }),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<int?> _resolveGrenadeMapId(int grenadeId) async {
    if (!isar.isOpen) return null;
    final grenade = await isar.grenades.get(grenadeId);
    if (grenade == null || !isar.isOpen) return null;
    await grenade.layer.load();
    final layer = grenade.layer.value;
    if (layer == null || !isar.isOpen) return null;
    await layer.map.load();
    return layer.map.value?.id;
  }

  Future<void> addTagToGrenade(int grenadeId, int tagId) async {
    if (!isar.isOpen) return;
    try {
      final mapId = await SystemTagEnsurer.runIsarInRootZone(
        () => isar.isOpen ? _resolveGrenadeMapId(grenadeId) : Future.value(null),
      );
      if (mapId == null || !isar.isOpen) return;
      await SystemTagEnsurer.runSerializedForMap(
        isar,
        mapId,
        () => SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          await isar.writeTxn(() async {
            final liveGrenade = await isar.grenades.get(grenadeId);
            if (liveGrenade == null) return;
            await liveGrenade.layer.load();
            final layer = liveGrenade.layer.value;
            if (layer == null) return;
            await layer.map.load();
            final liveMapId = layer.map.value?.id;
            if (liveMapId == null) return;

            final liveTag = await isar.tags.get(tagId);
            if (liveTag == null || liveTag.mapId != liveMapId) return;

            final mappedTeam = roleTagToTeamType(liveTag);
            final existingLinks = await isar.grenadeTags
                .filter()
                .grenadeIdEqualTo(grenadeId)
                .findAll();
            if (mappedTeam == null) {
              if (existingLinks.any((link) => link.tagId == tagId)) return;
              await isar.grenadeTags
                  .put(GrenadeTag(grenadeId: grenadeId, tagId: tagId));
              liveGrenade.updatedAt = DateTime.now();
              liveGrenade.hasLocalEdits = true;
              await isar.grenades.put(liveGrenade);
              return;
            }

            final mapRoleTagIds = await _loadMapRoleTagIdsInTxn(liveMapId);
            var hasTargetLink = false;
            final deleteIds = <int>[];
            for (final link in existingLinks) {
              if (link.tagId == tagId && !hasTargetLink) {
                hasTargetLink = true;
              } else if (link.tagId == tagId ||
                  mapRoleTagIds.contains(link.tagId)) {
                deleteIds.add(link.id);
              }
            }
            var changed = false;
            if (deleteIds.isNotEmpty) {
              await isar.grenadeTags.deleteAll(deleteIds);
              changed = true;
            }
            if (!hasTargetLink) {
              await isar.grenadeTags
                  .put(GrenadeTag(grenadeId: grenadeId, tagId: tagId));
              changed = true;
            }
            if (liveGrenade.team != mappedTeam) {
              liveGrenade.team = mappedTeam;
              changed = true;
            }
            if (!changed) return;
            liveGrenade.updatedAt = DateTime.now();
            liveGrenade.hasLocalEdits = true;
            await isar.grenades.put(liveGrenade);
          });
        }),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<void> removeTagFromGrenade(int grenadeId, int tagId) async {
    if (!isar.isOpen) return;
    try {
      final mapId = await SystemTagEnsurer.runIsarInRootZone(() async {
        if (!isar.isOpen) return null;
        final resolvedFromGrenade = await _resolveGrenadeMapId(grenadeId);
        if (resolvedFromGrenade != null || !isar.isOpen) {
          return resolvedFromGrenade;
        }
        final tag = await isar.tags.get(tagId);
        return tag?.mapId;
      });
      if (!isar.isOpen) return;

      Future<void> runRemove() => SystemTagEnsurer.runIsarInRootZone(() async {
            if (!isar.isOpen) return;
            await isar.writeTxn(() async {
              final removed = await isar.grenadeTags
                  .filter()
                  .grenadeIdEqualTo(grenadeId)
                  .and()
                  .tagIdEqualTo(tagId)
                  .deleteAll();
              if (removed <= 0) return;
              final liveGrenade = await isar.grenades.get(grenadeId);
              if (liveGrenade == null) return;
              final removedTag = await isar.tags.get(tagId);
              if (removedTag != null && isRoleTeamTag(removedTag)) {
                final mapRoleTagIds =
                    await _loadMapRoleTagIdsInTxn(removedTag.mapId);
                final remainingTeam = await _resolveRemainingRoleTeamInTxn(
                  grenadeId,
                  mapRoleTagIds,
                );
                liveGrenade.team = remainingTeam ?? TeamType.all;
              }
              liveGrenade.updatedAt = DateTime.now();
              liveGrenade.hasLocalEdits = true;
              await isar.grenades.put(liveGrenade);
            });
          });

      if (mapId != null) {
        await SystemTagEnsurer.runSerializedForMap(isar, mapId, runRemove);
      } else {
        await runRemove();
      }
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<Set<int>> getGrenadeTagIds(int grenadeId) async {
    if (!isar.isOpen) return <int>{};
    try {
      final grenadeTags = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(grenadeId)
          .findAll();
      return grenadeTags.map((gt) => gt.tagId).toSet();
    } on IsarError {
      if (isar.isOpen) rethrow;
      return <int>{};
    }
  }

  Future<List<Tag>> getGrenadeTags(int grenadeId) async {
    if (!isar.isOpen) return <Tag>[];
    final tagIds = await getGrenadeTagIds(grenadeId);
    if (tagIds.isEmpty || !isar.isOpen) return <Tag>[];
    try {
      final tags = await isar.tags.getAll(tagIds.toList(growable: false));
      return tags.whereType<Tag>().toList();
    } on IsarError {
      if (isar.isOpen) rethrow;
      return <Tag>[];
    }
  }

  /// 按选中标签并集筛选道具。
  Future<List<Grenade>> filterByTags(
    List<Grenade> grenades,
    Set<int> selectedTagIds,
  ) async {
    if (selectedTagIds.isEmpty) return grenades;
    if (!isar.isOpen) return <Grenade>[];
    final result = <Grenade>[];
    for (final grenade in grenades) {
      if (!isar.isOpen) return <Grenade>[];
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
    if (!isar.isOpen) return <String, List<Grenade>>{};
    final packages = <String, List<Grenade>>{};
    for (final grenade in grenades) {
      if (!isar.isOpen) return <String, List<Grenade>>{};
      final tagIds = await getGrenadeTagIds(grenade.id);
      if (tagIds.isEmpty) continue;
      final key = (tagIds.toList()..sort()).join(',');
      packages.putIfAbsent(key, () => []).add(grenade);
    }
    return packages;
  }

  Future<void> setGrenadeTags(int grenadeId, Set<int> tagIds) async {
    if (!isar.isOpen) return;
    try {
      final mapId = await SystemTagEnsurer.runIsarInRootZone(
        () => isar.isOpen ? _resolveGrenadeMapId(grenadeId) : Future.value(null),
      );
      if (mapId == null || !isar.isOpen) return;
      await SystemTagEnsurer.runSerializedForMap(
        isar,
        mapId,
        () => SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          await isar.writeTxn(() async {
            final liveGrenade = await isar.grenades.get(grenadeId);
            if (liveGrenade == null) return;
            await liveGrenade.layer.load();
            final layer = liveGrenade.layer.value;
            if (layer == null) return;
            await layer.map.load();
            final liveMapId = layer.map.value?.id;
            if (liveMapId == null) return;

            final requestedIds = tagIds.toList(growable: false);
            final validTagIds = <int>{};
            int? selectedRoleTagId;
            int? selectedRoleTeam;
            if (requestedIds.isNotEmpty) {
              final fetchedTags = await isar.tags.getAll(requestedIds);
              for (final tag in fetchedTags) {
                if (tag == null || tag.mapId != liveMapId) continue;
                final roleTeam = roleTagToTeamType(tag);
                if (roleTeam != null) {
                  if (selectedRoleTagId != null) {
                    validTagIds.remove(selectedRoleTagId);
                  }
                  selectedRoleTagId = tag.id;
                  selectedRoleTeam = roleTeam;
                }
                validTagIds.add(tag.id);
              }
            }

            final existingLinks = await isar.grenadeTags
                .filter()
                .grenadeIdEqualTo(grenadeId)
                .findAll();
            final seenExisting = <int>{};
            final deleteIds = <int>[];
            final deletedTagIds = <int>{};
            for (final link in existingLinks) {
              final keep = validTagIds.contains(link.tagId) &&
                  seenExisting.add(link.tagId);
              if (!keep) {
                deleteIds.add(link.id);
                deletedTagIds.add(link.tagId);
              }
            }
            final toAdd = validTagIds.difference(seenExisting);

            var removedAnyRoleTag = false;
            if (deletedTagIds.isNotEmpty) {
              final deletedTags =
                  await isar.tags.getAll(deletedTagIds.toList(growable: false));
              removedAnyRoleTag =
                  deletedTags.whereType<Tag>().any(isRoleTeamTag);
            }

            var teamChanged = false;
            if (selectedRoleTeam != null) {
              if (liveGrenade.team != selectedRoleTeam) {
                liveGrenade.team = selectedRoleTeam;
                teamChanged = true;
              }
            } else if (removedAnyRoleTag ||
                liveGrenade.team != normalizeRoleTeam(liveGrenade.team)) {
              if (liveGrenade.team != TeamType.all) {
                liveGrenade.team = TeamType.all;
                teamChanged = true;
              }
            }

            if (deleteIds.isEmpty && toAdd.isEmpty && !teamChanged) return;

            if (deleteIds.isNotEmpty) {
              await isar.grenadeTags.deleteAll(deleteIds);
            }
            for (final tagId in toAdd) {
              await isar.grenadeTags
                  .put(GrenadeTag(grenadeId: grenadeId, tagId: tagId));
            }
            liveGrenade.updatedAt = DateTime.now();
            liveGrenade.hasLocalEdits = true;
            await isar.grenades.put(liveGrenade);
          });
        }),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }
}
