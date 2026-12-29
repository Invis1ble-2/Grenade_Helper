import 'package:isar_community/isar.dart';

import '../models.dart';
import '../models/grenade_tag.dart';
import '../models/map_area.dart';
import '../models/tag.dart';
import '../utils/async_serial_locks.dart';
import '../utils/isar_lifecycle_guards.dart';
import '../widgets/tag_editor/tag_role_helpers.dart';
import 'data/package_sync_helpers.dart';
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

  static DateTime _nextMonotonicUpdatedAt(
    DateTime baseline,
    DateTime existing,
  ) =>
      resolveMonotonicTimestamp(
        candidate: baseline,
        strictlyAfterMs: [existing.millisecondsSinceEpoch],
      );

  Future<T> _runSerializedMapAction<T>(
    int mapId,
    Future<T> Function() action, {
    required T Function() onClosed,
  }) {
    return runIsarGuarded(
      isar,
      () => SystemTagEnsurer.runSerializedForMap(
        isar,
        mapId,
        () => runInRootZonePreservingLocks(action),
      ),
      onClosed: onClosed,
    );
  }

  Future<DateTime?> _resolveGrenadeBaselineNow(int grenadeId) async {
    final grenade = await isar.grenades.get(grenadeId);
    if (grenade == null || !isar.isOpen) return null;
    return LanSyncLocalStore.resolveMonotonicDateTime(
      strictlyAfterMs: [grenade.updatedAt.millisecondsSinceEpoch],
    );
  }

  Future<Set<int>> _loadMapRoleTagIdsInTxn(int mapId) async {
    final roleTags = await isar.tags
        .filter()
        .mapIdEqualTo(mapId)
        .dimensionEqualTo(TagDimension.role)
        .findAll();
    return roleTags.where(isRoleTeamTag).map((t) => t.id).toSet();
  }

  Future<int> _resolveRemainingRoleTeamInTxn(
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
    if (remainingRoleIds.isEmpty) return TeamType.all;
    final tags = await isar.tags.getAll(remainingRoleIds);
    for (final tag in tags) {
      if (tag == null) continue;
      final team = roleTagToTeamType(tag);
      if (team != null) return team;
    }
    return TeamType.all;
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
          final nextTeam =
              await _resolveRemainingRoleTeamInTxn(grenade.id, mapRoleTagIds);
          if (grenade.team != nextTeam) {
            grenade.team = nextTeam;
            changed = true;
          }
        }
      }
      if (shouldTouchCustomUpdatedAt || changed) {
        grenade.updatedAt = _nextMonotonicUpdatedAt(now, grenade.updatedAt);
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
    final now = await LanSyncLocalStore.resolveMonotonicDateTime(
      strictlyAfterMs: [
        for (final grenade in grenades)
          if (grenade != null) grenade.updatedAt.millisecondsSinceEpoch,
      ],
    );
    if (!isar.isOpen) return;
    final toUpdate = <Grenade>[];
    for (final grenade in grenades) {
      if (grenade == null) continue;
      grenade.updatedAt = _nextMonotonicUpdatedAt(now, grenade.updatedAt);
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
  }) =>
      ensureUniqueDimensionTagName(
        isar,
        mapId: mapId,
        dimension: dimension,
        name: name,
        excludingTagId: excludingTagId,
        emptyErrorMessage: '标签名称不能为空',
      );

  Future<void> clearDeletedSystemTagRecordsForMap(int mapId) {
    return _systemEnsurer.clearDeletedRecordsForMap(mapId);
  }

  static String _resolveAreaLayerName(
    MapArea area,
    Map<int, String> layerNameById,
  ) =>
      area.layerId == null
          ? 'Default'
          : (layerNameById[area.layerId!] ?? 'Default');

  /// 初始化地图的系统标签并首次导入内置区域几何数据。
  Future<void> initializeSystemTags(int mapId, String mapName) =>
      _runSerializedMapAction(
        mapId,
        () async {
          if (!isar.isOpen) return;
          final map = await isar.gameMaps.get(mapId);
          if (map == null || !isar.isOpen) return;

          await _systemEnsurer.ensureForMap(map, mapNameFallback: mapName);
          if (!isar.isOpen) return;
          await _areaImporter.importMissingAreasForMap(map);
        },
        onClosed: () {},
      );

  Future<EnsureSystemTagSummary> ensureSystemTagsForAllMaps({
    bool cleanupObsoleteSystemTags = true,
  }) {
    const emptySummary = EnsureSystemTagSummary(
      processedMaps: 0,
      addedTags: 0,
      updatedTags: 0,
      removedObsoleteTags: 0,
      keptObsoleteTagsInUse: 0,
      keptObsoleteTagDetails: <ObsoleteSystemTagUsageInfo>[],
    );
    return runIsarGuarded(
      isar,
      () => _systemEnsurer.ensureForAllMaps(
        cleanupObsoleteSystemTags: cleanupObsoleteSystemTags,
      ),
      onClosed: () => emptySummary,
    );
  }

  /// 为所有地图补齐内置区域标签与区域几何数据（默认非破坏性）。
  Future<DefaultAreaTagReimportSummary>
      initializeBuiltinAreaMetadataForAllMaps({
    bool forceOverwrite = false,
  }) {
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
    return runIsarGuarded(
      isar,
      () => _areaImporter.initializeForAllMaps(
        forceOverwrite: forceOverwrite,
      ),
      onClosed: () => emptySummary,
    );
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

  Future<List<Tag>> getAllTags(int mapId) => runIsarGuarded(
        isar,
        () =>
            isar.tags.filter().mapIdEqualTo(mapId).sortBySortOrder().findAll(),
        onClosed: () => <Tag>[],
      );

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
  }) {
    final trimmedName = name.trim();
    Tag fallbackTag() =>
        _buildUnpersistedTag(mapId, trimmedName, color, dimension);
    return _runSerializedMapAction(
      mapId,
      () async {
        if (!isar.isOpen) return fallbackTag();
        await _ensureUniqueTagName(
          mapId: mapId,
          dimension: dimension,
          name: trimmedName,
        );
        if (!isar.isOpen) return fallbackTag();
        final maxOrder = await isar.tags
            .filter()
            .mapIdEqualTo(mapId)
            .sortBySortOrderDesc()
            .findFirst();
        if (!isar.isOpen) return fallbackTag();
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
          tag.updatedAt = now;
          await isar.tags.put(tag);
        });
        return tag;
      },
      onClosed: fallbackTag,
    );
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

  Future<void> updateTag(Tag tag) => _runSerializedMapAction(
        tag.mapId,
        () async {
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
          final map = await isar.gameMaps.get(tag.mapId);
          if (!isar.isOpen) return;
          final mapName = map?.name.trim() ?? '';
          final layerNameById = linkedAreas.isNotEmpty
              ? await _loadLayerNameById(
                  map,
                  linkedAreas.map((e) => e.layerId),
                )
              : const <int, String>{};
          if (!isar.isOpen) return;
          final oldUuid = deletedSystemUuidToMark == null
              ? ''
              : normalizeTagUuid(deletedSystemUuidToMark);
          final areaTombstoneUuid =
              (dimensionDemotedFromArea || deletedSystemUuidToMark != null) &&
                      linkedAreas.isNotEmpty
                  ? normalizeTagUuid(deletedSystemUuidToMark ?? tag.tagUuid)
                  : '';
          final normNextUuid = normalizeTagUuid(nextTagUuid);
          final monotonicTypes = <String>{
            if (oldUuid.isNotEmpty || normNextUuid.isNotEmpty)
              LanSyncEntityTombstoneType.tag,
            if (linkedAreas.isNotEmpty) LanSyncEntityTombstoneType.area,
          };
          final monotonicKeys = <String>{
            if (oldUuid.isNotEmpty) oldUuid,
            if (normNextUuid.isNotEmpty) normNextUuid,
            if (linkedAreas.isNotEmpty)
              for (final area in linkedAreas) ...[
                if (areaTombstoneUuid.isNotEmpty)
                  buildAreaTombstoneKey(
                    tagUuid: areaTombstoneUuid,
                    layerName: _resolveAreaLayerName(area, layerNameById),
                  ),
                if (normNextUuid.isNotEmpty)
                  buildAreaTombstoneKey(
                    tagUuid: normNextUuid,
                    layerName: _resolveAreaLayerName(area, layerNameById),
                  ),
              ],
          };
          final now = await LanSyncLocalStore.resolveMonotonicDateTime(
            mapName: mapName,
            strictlyAfterMs: [
              original.updatedAt.millisecondsSinceEpoch,
              for (final area in linkedAreas)
                area.updatedAt.millisecondsSinceEpoch,
            ],
            entityTypes: monotonicTypes,
            entityKeys: monotonicKeys,
          );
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
              shouldTouchCustomUpdatedAt: !original.isSystem && metadataChanged,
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

          final built = await _buildTagAndAreaTombstones(
            tag: original,
            tagUuid: oldUuid,
            areaUuid: areaTombstoneUuid,
            mapName: mapName,
            linkedAreas: linkedAreas,
            layerNameById: layerNameById,
            candidateMs: now.millisecondsSinceEpoch,
            includeTagTombstone: deletedSystemUuidToMark != null,
            deleteRelatedAreasFlag:
                dimensionDemotedFromArea && linkedAreas.isNotEmpty,
            includeAreaTombstones: areaTombstoneUuid.isNotEmpty,
            collectBuiltinAreaKeys:
                (dimensionDemotedFromArea || deletedSystemUuidToMark != null) &&
                    original.isSystem,
          );
          if (!isar.isOpen) return;

          if (deletedSystemUuidToMark != null) {
            await _systemEnsurer.markDeletedSystemTagUuid(tag.mapId, oldUuid);
            if (!isar.isOpen) return;
            final links =
                await isar.grenadeTags.filter().tagIdEqualTo(tag.id).findAll();
            await _touchGrenadesForTagRelationChanges(
              links.map((e) => e.grenadeId),
            );
          }
          for (final item in built.builtinAreaKeysToMark) {
            await _systemEnsurer.markDeletedBuiltinAreaKey(
              item.mapId,
              item.uuid,
              item.layer,
            );
          }

          if (built.tombstones.isNotEmpty && isar.isOpen) {
            await LanSyncLocalStore().upsertEntityTombstones(built.tombstones);
          }
          if (deletedSystemUuidToMark == null &&
              mapName.isNotEmpty &&
              normNextUuid.isNotEmpty &&
              isar.isOpen) {
            final nowMs = now.millisecondsSinceEpoch;
            await LanSyncLocalStore().removeStaleEntityTombstones([
              (
                entityType: LanSyncEntityTombstoneType.tag,
                entityKey: normNextUuid,
                mapName: mapName,
                updatedAtMs: nowMs,
              ),
              if (!dimensionDemotedFromArea)
                for (final area in linkedAreas)
                  (
                    entityType: LanSyncEntityTombstoneType.area,
                    entityKey: buildAreaTombstoneKey(
                      tagUuid: normNextUuid,
                      layerName: _resolveAreaLayerName(area, layerNameById),
                    ),
                    mapName: mapName,
                    updatedAtMs: nowMs,
                  ),
            ]);
          }
        },
        onClosed: () {},
      );

  Future<TagUuidMigrationSummary> ensureTagUuids() => runIsarGuarded(
        isar,
        _systemEnsurer.ensureTagUuids,
        onClosed: () => const TagUuidMigrationSummary(migratedCount: 0),
      );

  Future<void> deleteTag(int tagId, {bool deleteRelatedAreas = false}) =>
      runIsarGuarded(
        isar,
        () async {
          final preCheckTag = await runInRootZonePreservingLocks(
            () => isar.isOpen ? isar.tags.get(tagId) : Future.value(null),
          );
          if (!isar.isOpen) return;
          var mapId = preCheckTag?.mapId;
          if (mapId == null) {
            final orphanArea = await runInRootZonePreservingLocks(
              () => isar.isOpen
                  ? isar.mapAreas.filter().tagIdEqualTo(tagId).findFirst()
                  : Future.value(null),
            );
            if (!isar.isOpen) return;
            mapId = orphanArea?.mapId;
          }
          if (mapId == null) {
            await runInRootZonePreservingLocks(() async {
              if (!isar.isOpen) return;
              final affectedGrenadeIds = <int>{};
              await isar.writeTxn(() async {
                final links = await isar.grenadeTags
                    .filter()
                    .tagIdEqualTo(tagId)
                    .findAll();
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
            () => runInRootZonePreservingLocks(() async {
              if (!isar.isOpen) return;
              final tag = await isar.tags.get(tagId);
              if (!isar.isOpen) return;
              final linkedAreas =
                  await isar.mapAreas.filter().tagIdEqualTo(tagId).findAll();
              if (!isar.isOpen) return;
              // 存在关联区域时强制清理，避免留下指向不存在 tagId 的悬空外键。
              final shouldDeleteRelatedAreas =
                  deleteRelatedAreas || linkedAreas.isNotEmpty;
              var tombstones = const <LanSyncEntityTombstoneEntry>[];
              var builtinAreaKeysToMark =
                  const <({int mapId, String uuid, String layer})>[];
              if (tag != null) {
                final map = await isar.gameMaps.get(tag.mapId);
                if (!isar.isOpen) return;
                final mapName = map?.name.trim() ?? '';
                final tagUuid = normalizeTagUuid(tag.tagUuid);
                final layerNameById =
                    shouldDeleteRelatedAreas && linkedAreas.isNotEmpty
                        ? await _loadLayerNameById(
                            map,
                            linkedAreas.map((e) => e.layerId),
                          )
                        : const <int, String>{};
                if (!isar.isOpen) return;
                final built = await _buildTagAndAreaTombstones(
                  tag: tag,
                  tagUuid: tagUuid,
                  areaUuid: shouldDeleteRelatedAreas ? tagUuid : '',
                  mapName: mapName,
                  linkedAreas: linkedAreas,
                  layerNameById: layerNameById,
                  candidateMs: DateTime.now().millisecondsSinceEpoch,
                  includeTagTombstone: true,
                  deleteRelatedAreasFlag: shouldDeleteRelatedAreas,
                  includeAreaTombstones:
                      shouldDeleteRelatedAreas && linkedAreas.isNotEmpty,
                  collectBuiltinAreaKeys: shouldDeleteRelatedAreas &&
                      linkedAreas.isNotEmpty &&
                      tag.isSystem &&
                      tagUuid.isNotEmpty,
                );
                if (!isar.isOpen) return;
                tombstones = built.tombstones;
                builtinAreaKeysToMark = built.builtinAreaKeysToMark;
              }

              if (!isar.isOpen) return;
              final isDeletedRoleTag = tag != null && isRoleTeamTag(tag);
              final affectedGrenadeIds = <int>{};
              await isar.writeTxn(() async {
                final links = await isar.grenadeTags
                    .filter()
                    .tagIdEqualTo(tagId)
                    .findAll();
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
                  final mapRoleTagIds =
                      await _loadMapRoleTagIdsInTxn(tag.mapId);
                  final grenades = await isar.grenades
                      .getAll(affectedGrenadeIds.toList(growable: false));
                  final grenadesToReset = <Grenade>[];
                  for (final grenade in grenades) {
                    if (grenade == null) continue;
                    final nextTeam = await _resolveRemainingRoleTeamInTxn(
                      grenade.id,
                      mapRoleTagIds,
                    );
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
        },
        onClosed: () {},
      );

  Future<
      ({
        List<LanSyncEntityTombstoneEntry> tombstones,
        List<({int mapId, String uuid, String layer})> builtinAreaKeysToMark,
      })> _buildTagAndAreaTombstones({
    required Tag tag,
    required String tagUuid,
    required String areaUuid,
    required String mapName,
    required List<MapArea> linkedAreas,
    required Map<int, String> layerNameById,
    required int candidateMs,
    required bool includeTagTombstone,
    required bool deleteRelatedAreasFlag,
    required bool includeAreaTombstones,
    required bool collectBuiltinAreaKeys,
  }) async {
    final typesToResolve = <String>{
      if (tagUuid.isNotEmpty) LanSyncEntityTombstoneType.tag,
      if (includeAreaTombstones && areaUuid.isNotEmpty)
        LanSyncEntityTombstoneType.area,
    };
    final keysToResolve = <String>{
      if (tagUuid.isNotEmpty) tagUuid,
      if (includeAreaTombstones && areaUuid.isNotEmpty)
        for (final area in linkedAreas)
          buildAreaTombstoneKey(
            tagUuid: areaUuid,
            layerName: _resolveAreaLayerName(area, layerNameById),
          ),
    };
    final deletedAt = mapName.isEmpty || keysToResolve.isEmpty
        ? candidateMs
        : await LanSyncLocalStore().resolveMonotonicEntityTimestampMs(
            candidateMs: candidateMs,
            mapName: mapName,
            strictlyAfterMs: [
              tag.updatedAt.millisecondsSinceEpoch,
              if (includeAreaTombstones || deleteRelatedAreasFlag)
                for (final area in linkedAreas)
                  area.updatedAt.millisecondsSinceEpoch,
            ],
            entityTypes: typesToResolve,
            entityKeys: keysToResolve,
          );
    final tombstones = <LanSyncEntityTombstoneEntry>[];
    final builtinAreaKeysToMark = <({int mapId, String uuid, String layer})>[];
    if (includeTagTombstone && mapName.isNotEmpty && tagUuid.isNotEmpty) {
      tombstones.add(
        buildTagTombstoneEntry(
          tagUuid: tagUuid,
          tagName: tag.name,
          mapName: mapName,
          dimension: tag.dimension,
          colorValue: tag.colorValue,
          deleteRelatedAreas: deleteRelatedAreasFlag,
          deletedAtMs: deletedAt,
        ),
      );
    }
    if (includeAreaTombstones && areaUuid.isNotEmpty) {
      final seenAreaKeys = <String>{};
      for (final area in linkedAreas) {
        final layerName = _resolveAreaLayerName(area, layerNameById);
        if (mapName.isNotEmpty) {
          final entry = buildAreaTombstoneEntry(
            tagUuid: areaUuid,
            tagName: tag.name,
            mapName: mapName,
            layerName: layerName,
            deletedAtMs: deletedAt,
          );
          if (seenAreaKeys.add(entry.entityKey)) {
            tombstones.add(entry);
          }
        }
        if (collectBuiltinAreaKeys) {
          builtinAreaKeysToMark.add((
            mapId: area.mapId,
            uuid: areaUuid,
            layer: layerName,
          ));
        }
      }
    }
    return (
      tombstones: tombstones,
      builtinAreaKeysToMark: builtinAreaKeysToMark,
    );
  }

  Future<({Grenade grenade, int mapId})?> _resolveLiveGrenadeWithMapInTxn(
    int grenadeId,
  ) async {
    final liveGrenade =
        await reloadLiveGrenadeWithMap(isar, grenadeId, requireMap: true);
    final liveMapId = liveGrenade?.layer.value?.map.value?.id;
    if (liveGrenade == null || liveMapId == null) return null;
    return (grenade: liveGrenade, mapId: liveMapId);
  }

  Future<void> _saveTouchedGrenadeInTxn(
    Grenade liveGrenade,
    DateTime baselineNow,
  ) {
    liveGrenade.updatedAt =
        _nextMonotonicUpdatedAt(baselineNow, liveGrenade.updatedAt);
    liveGrenade.hasLocalEdits = true;
    return isar.grenades.put(liveGrenade);
  }

  Future<int?> _resolveGrenadeMapId(int grenadeId) async {
    final grenade =
        await reloadLiveGrenadeWithMap(isar, grenadeId, requireMap: true);
    return grenade?.layer.value?.map.value?.id;
  }

  Future<void> addTagToGrenade(int grenadeId, int tagId) => runIsarGuarded(
        isar,
        () async {
          final mapId = await runInRootZonePreservingLocks(
            () => _resolveGrenadeMapId(grenadeId),
          );
          if (mapId == null || !isar.isOpen) return;
          await _runSerializedMapAction(
            mapId,
            () async {
              if (!isar.isOpen) return;
              final baselineNow = await _resolveGrenadeBaselineNow(grenadeId);
              if (baselineNow == null || !isar.isOpen) return;
              await isar.writeTxn(() async {
                final resolved =
                    await _resolveLiveGrenadeWithMapInTxn(grenadeId);
                if (resolved == null) return;
                final liveGrenade = resolved.grenade;
                final liveMapId = resolved.mapId;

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
                  await _saveTouchedGrenadeInTxn(liveGrenade, baselineNow);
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
                await _saveTouchedGrenadeInTxn(liveGrenade, baselineNow);
              });
            },
            onClosed: () {},
          );
        },
        onClosed: () {},
      );

  Future<void> removeTagFromGrenade(int grenadeId, int tagId) => runIsarGuarded(
        isar,
        () async {
          final mapId = await runInRootZonePreservingLocks(() async {
            if (!isar.isOpen) return null;
            final resolvedFromGrenade = await _resolveGrenadeMapId(grenadeId);
            if (resolvedFromGrenade != null || !isar.isOpen) {
              return resolvedFromGrenade;
            }
            final tag = await isar.tags.get(tagId);
            return tag?.mapId;
          });
          if (!isar.isOpen) return;

          Future<void> runRemove() => runInRootZonePreservingLocks(() async {
                if (!isar.isOpen) return;
                final baselineNow = await _resolveGrenadeBaselineNow(grenadeId);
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
                    liveGrenade.team = await _resolveRemainingRoleTeamInTxn(
                      grenadeId,
                      mapRoleTagIds,
                    );
                  }
                  await _saveTouchedGrenadeInTxn(
                    liveGrenade,
                    baselineNow ?? DateTime.now(),
                  );
                });
              });

          if (mapId != null) {
            await SystemTagEnsurer.runSerializedForMap(isar, mapId, runRemove);
          } else {
            await runRemove();
          }
        },
        onClosed: () {},
      );

  Future<Set<int>> getGrenadeTagIds(int grenadeId) => runIsarGuarded(
        isar,
        () async {
          final grenadeTags = await isar.grenadeTags
              .filter()
              .grenadeIdEqualTo(grenadeId)
              .findAll();
          return grenadeTags.map((gt) => gt.tagId).toSet();
        },
        onClosed: () => <int>{},
      );

  Future<List<Tag>> getGrenadeTags(int grenadeId) async {
    if (!isar.isOpen) return <Tag>[];
    final tagIds = await getGrenadeTagIds(grenadeId);
    if (tagIds.isEmpty) return <Tag>[];
    return runIsarGuarded(
      isar,
      () async {
        final tags = await isar.tags.getAll(tagIds.toList(growable: false));
        return tags.whereType<Tag>().toList();
      },
      onClosed: () => <Tag>[],
    );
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

  Future<void> setGrenadeTags(int grenadeId, Set<int> tagIds) => runIsarGuarded(
        isar,
        () async {
          final mapId = await runInRootZonePreservingLocks(
            () => _resolveGrenadeMapId(grenadeId),
          );
          if (mapId == null || !isar.isOpen) return;
          await _runSerializedMapAction(
            mapId,
            () async {
              if (!isar.isOpen) return;
              final baselineNow = await _resolveGrenadeBaselineNow(grenadeId);
              if (baselineNow == null || !isar.isOpen) return;
              await isar.writeTxn(() async {
                final resolved =
                    await _resolveLiveGrenadeWithMapInTxn(grenadeId);
                if (resolved == null) return;
                final liveGrenade = resolved.grenade;
                final liveMapId = resolved.mapId;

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
                  final deletedTags = await isar.tags
                      .getAll(deletedTagIds.toList(growable: false));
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
                await _saveTouchedGrenadeInTxn(liveGrenade, baselineNow);
              });
            },
            onClosed: () {},
          );
        },
        onClosed: () {},
      );
}
