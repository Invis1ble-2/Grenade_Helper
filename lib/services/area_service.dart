import 'package:flutter/services.dart';
import 'package:isar_community/isar.dart';

import '../models.dart';
import '../models/grenade_tag.dart';
import '../models/map_area.dart';
import '../models/tag.dart';
import 'area/area_geometry.dart';
import 'area/area_models.dart';
import 'lan_sync/lan_sync_local_store.dart';
import 'tag/system_tag_ensurer.dart';
import 'tag/tag_preset_resolver.dart';
import 'tag_uuid_service.dart';

export 'area/area_models.dart' show AutoTagSummary, AreaTagSyncSummary;

/// 区域自动打标预览作用域评估结果。
class AreaScopePreviewData {
  final MapArea? liveArea;
  final MapLayer? previewLayer;
  final List<MapLayer> availableLayers;
  final List<Grenade> grenades;
  final Map<int, int> grenadeLayerIdById;
  final Set<int> inAreaThrowIds;
  final Set<int> inAreaImpactIds;
  final Set<int> existingTagGrenadeIds;
  final List<List<AreaStrokeData>> previewLayerStrokeGroups;

  const AreaScopePreviewData({
    this.liveArea,
    required this.previewLayer,
    this.availableLayers = const <MapLayer>[],
    required this.grenades,
    this.grenadeLayerIdById = const <int, int>{},
    required this.inAreaThrowIds,
    required this.inAreaImpactIds,
    required this.existingTagGrenadeIds,
    required this.previewLayerStrokeGroups,
  });
}

class _ScopedAreaContext {
  final MapArea area;
  final MapLayer? previewLayer;
  final List<MapLayer> availableLayers;
  final List<Grenade> grenades;
  final Map<int, int> grenadeLayerIdById;
  final List<List<AreaStrokeData>> globalStrokes;
  final Map<int, List<List<AreaStrokeData>>> strokesByLayer;

  const _ScopedAreaContext({
    required this.area,
    required this.previewLayer,
    required this.availableLayers,
    required this.grenades,
    required this.grenadeLayerIdById,
    required this.globalStrokes,
    required this.strokesByLayer,
  });

  bool hits(double x, double y, int? grenadeLayerId) {
    for (final strokes in globalStrokes) {
      if (isPointInParsedStrokes(x, y, strokes)) return true;
    }
    if (grenadeLayerId != null) {
      final layerStrokes = strokesByLayer[grenadeLayerId];
      if (layerStrokes != null) {
        for (final strokes in layerStrokes) {
          if (isPointInParsedStrokes(x, y, strokes)) return true;
        }
      }
    }
    return false;
  }

  List<List<AreaStrokeData>> strokesForLayer(int? layerId) {
    return [
      ...globalStrokes,
      if (layerId != null && strokesByLayer[layerId] != null)
        ...strokesByLayer[layerId]!,
    ];
  }
}

class _AreaTagSyncTxnResult {
  final int effectiveTagId;
  final int? tagMapId;
  final String? oldSystemUuid;
  final String oldTagName;
  final int oldDimension;
  final int oldColorValue;
  final Set<int?> affectedLayerIds;

  const _AreaTagSyncTxnResult({
    required this.effectiveTagId,
    this.tagMapId,
    this.oldSystemUuid,
    this.oldTagName = '',
    this.oldDimension = TagDimension.area,
    this.oldColorValue = 0,
    this.affectedLayerIds = const <int?>{},
  });
}

/// 多楼层区域保存结果。
class MultiLayerAreaSaveResult {
  final int tagId;
  final Map<int, List<MapArea>> areasByLayerId;
  final int savedCount;
  final int deletedCount;

  const MultiLayerAreaSaveResult({
    required this.tagId,
    required this.areasByLayerId,
    required this.savedCount,
    required this.deletedCount,
  });
}

class AreaService {
  final Isar isar;

  AreaService(this.isar);

  Future<void> _touchGrenadesInTxn(
    Iterable<int> grenadeIds,
    DateTime now,
  ) async {
    final ids = grenadeIds.toSet().toList(growable: false);
    if (ids.isEmpty) return;
    final grenades = await isar.grenades.getAll(ids);
    final toUpdate = <Grenade>[];
    for (final grenade in grenades) {
      if (grenade == null) continue;
      grenade.updatedAt = now;
      grenade.hasLocalEdits = true;
      toUpdate.add(grenade);
    }
    if (toUpdate.isNotEmpty) {
      await isar.grenades.putAll(toUpdate);
    }
  }

  Future<void> _upsertTombstonesSafely(
    List<LanSyncEntityTombstoneEntry> tombstones,
  ) async {
    if (tombstones.isEmpty) return;
    try {
      await LanSyncLocalStore().upsertEntityTombstones(tombstones);
    } catch (_) {}
  }

  static int _compareAreasNewestFirst(MapArea a, MapArea b) {
    if (a.updatedAt.isAfter(b.updatedAt)) return -1;
    if (a.updatedAt.isBefore(b.updatedAt)) return 1;
    if (a.createdAt.isAfter(b.createdAt)) return -1;
    if (a.createdAt.isBefore(b.createdAt)) return 1;
    return b.id.compareTo(a.id);
  }

  Future<void> ensureAreaTagNameUnique({
    required int mapId,
    required String name,
    int dimension = TagDimension.area,
    int? excludingTagId,
  }) async {
    if (!isar.isOpen) return;
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw StateError('区域名称不能为空');
    }
    final targetKey = normalizeTagName(trimmed);
    try {
      final sameDimensionTags = await isar.tags
          .filter()
          .mapIdEqualTo(mapId)
          .dimensionEqualTo(dimension)
          .findAll();
      final conflict = sameDimensionTags.any((tag) {
        if (excludingTagId != null && tag.id == excludingTagId) return false;
        return normalizeTagName(tag.name) == targetKey;
      });
      if (conflict) {
        throw StateError('当前分组下已存在同名标签');
      }
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<List<MapArea>> getAreas(int mapId) async {
    if (!isar.isOpen) return <MapArea>[];
    try {
      return await isar.mapAreas.filter().mapIdEqualTo(mapId).findAll();
    } on IsarError {
      if (isar.isOpen) rethrow;
      return <MapArea>[];
    }
  }

  Future<_AreaTagSyncTxnResult> _updateExistingTagAndSyncAreasInTxn({
    required int tagId,
    required int mapId,
    required String name,
    required int colorValue,
    required DateTime now,
    int? excludingAreaId,
  }) async {
    final trimmedName = name.trim();
    String? oldSystemUuid;
    int? tagMapId;
    var oldTagName = '';
    var oldDimension = TagDimension.area;
    var oldColorValue = colorValue;

    final sameTagAreas =
        await isar.mapAreas.filter().tagIdEqualTo(tagId).findAll();
    final affectedLayerIds = sameTagAreas.map((a) => a.layerId).toSet();

    var tag = await isar.tags.get(tagId);
    var createdFallbackTag = false;
    if (tag == null) {
      // 悬空外键双保险：原标签不存在时自动补建区域标签。
      tag = Tag(
        tagUuid: TagUuidService.newRandomUuid(),
        name: trimmedName,
        colorValue: colorValue,
        dimension: TagDimension.area,
        isSystem: false,
        sortOrder: 0,
        mapId: mapId,
        updated: now,
      );
      await isar.tags.put(tag);
      createdFallbackTag = true;
    } else {
      if (tag.isSystem && tag.name.trim() != trimmedName) {
        oldSystemUuid = normalizeTagUuid(tag.tagUuid);
        tagMapId = tag.mapId;
        oldTagName = tag.name;
        oldDimension = tag.dimension;
        oldColorValue = tag.colorValue;
        tag.isSystem = false;
        tag.tagUuid = TagUuidService.newRandomUuid();
      } else if (tag.tagUuid.trim().isEmpty) {
        tag.tagUuid = TagUuidService.newRandomUuid();
      }
      tag.updatedAt = now;
      tag.name = trimmedName;
      tag.colorValue = colorValue;
      await isar.tags.put(tag);
    }

    final effectiveTagId = tag.id;
    final siblingsToUpdate = <MapArea>[];
    for (final sibling in sameTagAreas) {
      if (excludingAreaId != null && sibling.id == excludingAreaId) continue;
      final needSyncTagId =
          createdFallbackTag && sibling.tagId != effectiveTagId;
      if (needSyncTagId ||
          sibling.name != trimmedName ||
          sibling.colorValue != colorValue) {
        sibling.tagId = effectiveTagId;
        sibling.name = trimmedName;
        sibling.colorValue = colorValue;
        sibling.updatedAt = now;
        siblingsToUpdate.add(sibling);
      }
    }
    if (siblingsToUpdate.isNotEmpty) {
      await isar.mapAreas.putAll(siblingsToUpdate);
    }
    return _AreaTagSyncTxnResult(
      effectiveTagId: effectiveTagId,
      tagMapId: tagMapId,
      oldSystemUuid: oldSystemUuid,
      oldTagName: oldTagName,
      oldDimension: oldDimension,
      oldColorValue: oldColorValue,
      affectedLayerIds: affectedLayerIds,
    );
  }

  Future<Set<String>> _handleDemotedSystemTagIfNeeded(
    _AreaTagSyncTxnResult demotion,
  ) async {
    final rawOldSystemUuid = demotion.oldSystemUuid;
    final oldSystemUuid =
        rawOldSystemUuid == null ? '' : normalizeTagUuid(rawOldSystemUuid);
    final tagMapId = demotion.tagMapId;
    if (oldSystemUuid.isEmpty || tagMapId == null) {
      return const <String>{};
    }

    await SystemTagEnsurer(isar).markDeletedSystemTagUuid(
      tagMapId,
      oldSystemUuid,
    );

    final coveredAreaKeys = <String>{};
    final map = await isar.gameMaps.get(tagMapId);
    final mapName = map?.name.trim() ?? '';
    if (mapName.isEmpty) return coveredAreaKeys;

    final deletedAt = DateTime.now().millisecondsSinceEpoch;
    final tombstones = <LanSyncEntityTombstoneEntry>[
      LanSyncEntityTombstoneEntry(
        entityType: LanSyncEntityTombstoneType.tag,
        entityKey: oldSystemUuid,
        mapName: mapName,
        deletedAt: deletedAt,
        payload: {
          'tagUuid': oldSystemUuid,
          'tagName': demotion.oldTagName,
          'dimension': demotion.oldDimension,
          'colorValue': demotion.oldColorValue,
          'deleteRelatedAreas': demotion.affectedLayerIds.isNotEmpty,
        },
      ),
    ];
    for (final affectedLayerId in demotion.affectedLayerIds) {
      final layerName = await _resolveAreaLayerName(affectedLayerId);
      final areaEntry = _buildAreaTombstoneEntry(
        tagUuid: oldSystemUuid,
        tagName: demotion.oldTagName,
        mapName: mapName,
        layerName: layerName,
        deletedAt: deletedAt,
      );
      if (coveredAreaKeys.add(areaEntry.entityKey)) {
        tombstones.add(areaEntry);
      }
    }
    await _upsertTombstonesSafely(tombstones);
    return coveredAreaKeys;
  }

  Future<String> _resolveAreaLayerName(int? layerId) async {
    if (layerId == null) return 'Default';
    final layer = await isar.mapLayers.get(layerId);
    if (layer != null && layer.name.trim().isNotEmpty) {
      return layer.name;
    }
    return 'Default';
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

  Future<void> _removeLayerGrenadeTagLinksInTxn({
    required int tagId,
    required int layerId,
    required Set<int> removedGrenadeIds,
  }) async {
    final layerGrenades = await isar.grenades
        .filter()
        .layer((q) => q.idEqualTo(layerId))
        .findAll();
    if (layerGrenades.isEmpty) return;

    final layerGrenadeIds = layerGrenades.map((g) => g.id).toSet();
    final links = await isar.grenadeTags.filter().tagIdEqualTo(tagId).findAll();
    final deleteLinkIds = <int>[];
    for (final link in links) {
      if (layerGrenadeIds.contains(link.grenadeId)) {
        deleteLinkIds.add(link.id);
        removedGrenadeIds.add(link.grenadeId);
      }
    }
    if (deleteLinkIds.isNotEmpty) {
      await isar.grenadeTags.deleteAll(deleteLinkIds);
    }
  }

  MapArea _buildUnpersistedArea({
    required String name,
    required int colorValue,
    required String strokes,
    required int mapId,
    int? layerId,
    int? existingTagId,
  }) {
    final now = DateTime.now();
    return MapArea(
      name: name,
      colorValue: colorValue,
      strokes: strokes,
      mapId: mapId,
      layerId: layerId,
      tagId: existingTagId ?? 0,
      createdAt: now,
      updated: now,
    );
  }

  Future<MapArea> createArea({
    required String name,
    required int colorValue,
    required String strokes,
    required int mapId,
    int? layerId,
    int? existingTagId,
  }) async {
    final trimmedName = name.trim();
    if (!isar.isOpen) {
      return _buildUnpersistedArea(
        name: trimmedName,
        colorValue: colorValue,
        strokes: strokes,
        mapId: mapId,
        layerId: layerId,
        existingTagId: existingTagId,
      );
    }
    try {
      return await SystemTagEnsurer.runSerializedForMap(
        isar,
        mapId,
        () => SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) {
            return _buildUnpersistedArea(
              name: trimmedName,
              colorValue: colorValue,
              strokes: strokes,
              mapId: mapId,
              layerId: layerId,
              existingTagId: existingTagId,
            );
          }
          final existingTag =
              existingTagId != null ? await isar.tags.get(existingTagId) : null;
          if (!isar.isOpen) {
            return _buildUnpersistedArea(
              name: trimmedName,
              colorValue: colorValue,
              strokes: strokes,
              mapId: mapId,
              layerId: layerId,
              existingTagId: existingTagId,
            );
          }
          await ensureAreaTagNameUnique(
            mapId: mapId,
            name: trimmedName,
            dimension: existingTag?.dimension ?? TagDimension.area,
            excludingTagId: existingTag?.id,
          );
          if (!isar.isOpen) {
            return _buildUnpersistedArea(
              name: trimmedName,
              colorValue: colorValue,
              strokes: strokes,
              mapId: mapId,
              layerId: layerId,
              existingTagId: existingTagId,
            );
          }

          final now = DateTime.now();
          late final MapArea area;
          _AreaTagSyncTxnResult? demotion;

          await isar.writeTxn(() async {
            final int resolvedTagId;
            if (existingTagId != null) {
              demotion = await _updateExistingTagAndSyncAreasInTxn(
                tagId: existingTagId,
                mapId: mapId,
                name: trimmedName,
                colorValue: colorValue,
                now: now,
              );
              resolvedTagId = demotion!.effectiveTagId;
              if (demotion!.oldSystemUuid != null) {
                final links = await isar.grenadeTags
                    .filter()
                    .tagIdEqualTo(resolvedTagId)
                    .findAll();
                await _touchGrenadesInTxn(links.map((e) => e.grenadeId), now);
              }
            } else {
              final tag = Tag(
                tagUuid: TagUuidService.newRandomUuid(),
                name: trimmedName,
                colorValue: colorValue,
                dimension: TagDimension.area,
                isSystem: false,
                sortOrder: 0,
                mapId: mapId,
                updated: now,
              );
              await isar.tags.put(tag);
              resolvedTagId = tag.id;
            }
            area = MapArea(
              name: trimmedName,
              colorValue: colorValue,
              strokes: strokes,
              mapId: mapId,
              layerId: layerId,
              tagId: resolvedTagId,
              createdAt: now,
              updated: now,
            );
            await isar.mapAreas.put(area);
          });
          if (!isar.isOpen) return area;
          if (demotion != null) {
            await _handleDemotedSystemTagIfNeeded(demotion!);
            if (!isar.isOpen) return area;
          }
          await _clearRestoredAreaTombstonesAndBlacklist(
            mapId: mapId,
            tagId: area.tagId,
            layerId: layerId,
          );
          return area;
        }),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
      return _buildUnpersistedArea(
        name: trimmedName,
        colorValue: colorValue,
        strokes: strokes,
        mapId: mapId,
        layerId: layerId,
        existingTagId: existingTagId,
      );
    }
  }

  /// 原子创建覆盖多个楼层的自定义区域及其关联标签。
  Future<List<MapArea>> createMultiLayerAreas({
    required String name,
    required int colorValue,
    required int mapId,
    required List<({int layerId, String strokes})> layers,
  }) async {
    if (!isar.isOpen || layers.isEmpty) return <MapArea>[];
    final trimmedName = name.trim();
    try {
      return await SystemTagEnsurer.runSerializedForMap(
        isar,
        mapId,
        () => SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return <MapArea>[];
          await ensureAreaTagNameUnique(
            mapId: mapId,
            name: trimmedName,
            dimension: TagDimension.area,
          );
          if (!isar.isOpen) return <MapArea>[];

          final now = DateTime.now();
          final createdAreas = <MapArea>[];
          var committed = false;
          await isar.writeTxn(() async {
            if (!isar.isOpen) return;
            final tag = Tag(
              tagUuid: TagUuidService.newRandomUuid(),
              name: trimmedName,
              colorValue: colorValue,
              dimension: TagDimension.area,
              isSystem: false,
              sortOrder: 0,
              mapId: mapId,
              updated: now,
            );
            await isar.tags.put(tag);
            for (final entry in layers) {
              createdAreas.add(
                MapArea(
                  name: trimmedName,
                  colorValue: colorValue,
                  strokes: entry.strokes,
                  mapId: mapId,
                  layerId: entry.layerId,
                  tagId: tag.id,
                  createdAt: now,
                  updated: now,
                ),
              );
            }
            await isar.mapAreas.putAll(createdAreas);
            committed = true;
          });
          if (!committed || !isar.isOpen) return <MapArea>[];
          return createdAreas;
        }),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
      return <MapArea>[];
    }
  }

  /// 原子保存绑定同一标签的多楼层区域配置。
  Future<MultiLayerAreaSaveResult?> saveTagBoundMultiLayerAreas({
    required int mapId,
    required int tagId,
    required String name,
    required int colorValue,
    required List<int> emptyLayerIds,
    required List<({int layerId, String strokes})> activeLayers,
  }) async {
    if (!isar.isOpen) return null;
    final trimmedName = name.trim();
    try {
      return await SystemTagEnsurer.runSerializedForMap(
        isar,
        mapId,
        () => SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return null;
          final existingTag = await isar.tags.get(tagId);
          if (!isar.isOpen) return null;
          await ensureAreaTagNameUnique(
            mapId: mapId,
            name: trimmedName,
            dimension: existingTag?.dimension ?? TagDimension.area,
            excludingTagId: tagId,
          );
          if (!isar.isOpen) return null;

          final now = DateTime.now();
          var committed = false;
          var savedCount = 0;
          var deletedCount = 0;
          var effectiveTagIsSystem = false;
          var effectiveTagUuid = '';
          var effectiveTagName = trimmedName;
          late _AreaTagSyncTxnResult demotion;
          var hadGlobalAreas = false;
          final deletedLayerIds = <int>[];
          final resultAreasByLayerId = <int, List<MapArea>>{};

          await isar.writeTxn(() async {
            if (!isar.isOpen) return;
            final allTagAreas =
                await isar.mapAreas.filter().tagIdEqualTo(tagId).findAll();
            final mapTagAreas = <MapArea>[];
            final otherMapTagAreas = <MapArea>[];
            for (final area in allTagAreas) {
              if (area.mapId == mapId) {
                mapTagAreas.add(area);
              } else {
                otherMapTagAreas.add(area);
              }
            }

            final groupedByLayer = <int, List<MapArea>>{};
            final remainingGlobals = <MapArea>[];
            for (final area in mapTagAreas) {
              if (area.layerId == null) {
                remainingGlobals.add(area);
              } else {
                groupedByLayer.putIfAbsent(area.layerId!, () => []).add(area);
              }
            }
            for (final list in groupedByLayer.values) {
              list.sort(_compareAreasNewestFirst);
            }
            remainingGlobals.sort(_compareAreasNewestFirst);

            hadGlobalAreas = remainingGlobals.isNotEmpty;
            final affectedLayerIds =
                allTagAreas.map((a) => a.layerId).toSet();
            String? oldSystemUuid;
            int? tagMapId;
            var oldTagName = '';
            var oldDimension = TagDimension.area;
            var oldColorValue = colorValue;
            var liveTag = await isar.tags.get(tagId);
            var createdFallbackTag = false;
            if (liveTag == null) {
              liveTag = Tag(
                tagUuid: TagUuidService.newRandomUuid(),
                name: trimmedName,
                colorValue: colorValue,
                dimension: TagDimension.area,
                isSystem: false,
                sortOrder: 0,
                mapId: mapId,
                updated: now,
              );
              await isar.tags.put(liveTag);
              createdFallbackTag = true;
            } else {
              if (liveTag.isSystem && liveTag.name.trim() != trimmedName) {
                oldSystemUuid = normalizeTagUuid(liveTag.tagUuid);
                tagMapId = liveTag.mapId;
                oldTagName = liveTag.name;
                oldDimension = liveTag.dimension;
                oldColorValue = liveTag.colorValue;
                liveTag.isSystem = false;
                liveTag.tagUuid = TagUuidService.newRandomUuid();
              } else if (liveTag.tagUuid.trim().isEmpty) {
                liveTag.tagUuid = TagUuidService.newRandomUuid();
              }
              liveTag.updatedAt = now;
              liveTag.name = trimmedName;
              liveTag.colorValue = colorValue;
              await isar.tags.put(liveTag);
            }

            final effectiveTagId = liveTag.id;
            effectiveTagIsSystem = liveTag.isSystem;
            effectiveTagUuid = liveTag.tagUuid;
            effectiveTagName = liveTag.name;
            demotion = _AreaTagSyncTxnResult(
              effectiveTagId: effectiveTagId,
              tagMapId: tagMapId,
              oldSystemUuid: oldSystemUuid,
              oldTagName: oldTagName,
              oldDimension: oldDimension,
              oldColorValue: oldColorValue,
              affectedLayerIds: affectedLayerIds,
            );

            final deleteAreaIds = <int>[];
            for (final layerId in emptyLayerIds) {
              final existingList = groupedByLayer.remove(layerId);
              if (existingList != null && existingList.isNotEmpty) {
                deletedLayerIds.add(layerId);
                deletedCount++;
                for (final existing in existingList) {
                  deleteAreaIds.add(existing.id);
                }
              }
            }

            final existingEntries = <({int layerId, String strokes})>[];
            final newEntries = <({int layerId, String strokes})>[];
            for (final entry in activeLayers) {
              final existingList = groupedByLayer[entry.layerId];
              if (existingList == null || existingList.isEmpty) {
                newEntries.add(entry);
              } else {
                existingEntries.add(entry);
              }
            }

            final migrateCount =
                (remainingGlobals.isNotEmpty && newEntries.isNotEmpty) ? 1 : 0;
            final entriesToMigrate = newEntries.take(migrateCount).toList();
            final entriesToCreate = newEntries.skip(migrateCount).toList();
            final areasToPut = <MapArea>[];

            for (final entry in existingEntries) {
              final existingList = groupedByLayer[entry.layerId]!;
              final primary = existingList.first;
              for (final duplicate in existingList.skip(1)) {
                deleteAreaIds.add(duplicate.id);
              }
              final changed = primary.name != trimmedName ||
                  primary.colorValue != colorValue ||
                  primary.strokes != entry.strokes ||
                  primary.layerId != entry.layerId ||
                  primary.tagId != effectiveTagId;
              if (changed) {
                primary.tagId = effectiveTagId;
                primary.name = trimmedName;
                primary.colorValue = colorValue;
                primary.strokes = entry.strokes;
                primary.layerId = entry.layerId;
                primary.updatedAt = now;
                areasToPut.add(primary);
                savedCount++;
              }
              resultAreasByLayerId[entry.layerId] = [primary];
            }

            for (final entry in entriesToCreate) {
              final created = MapArea(
                name: trimmedName,
                colorValue: colorValue,
                strokes: entry.strokes,
                mapId: mapId,
                layerId: entry.layerId,
                tagId: effectiveTagId,
                createdAt: now,
                updated: now,
              );
              areasToPut.add(created);
              resultAreasByLayerId[entry.layerId] = [created];
              savedCount++;
            }

            for (final entry in entriesToMigrate) {
              final migrated = remainingGlobals.removeAt(0);
              migrated.tagId = effectiveTagId;
              migrated.name = trimmedName;
              migrated.colorValue = colorValue;
              migrated.strokes = entry.strokes;
              migrated.layerId = entry.layerId;
              migrated.updatedAt = now;
              areasToPut.add(migrated);
              resultAreasByLayerId[entry.layerId] = [migrated];
              savedCount++;
            }

            for (final leftover in remainingGlobals) {
              deleteAreaIds.add(leftover.id);
            }
            for (final sibling in otherMapTagAreas) {
              final needSyncTagId =
                  createdFallbackTag && sibling.tagId != effectiveTagId;
              if (needSyncTagId ||
                  sibling.name != trimmedName ||
                  sibling.colorValue != colorValue) {
                sibling.tagId = effectiveTagId;
                sibling.name = trimmedName;
                sibling.colorValue = colorValue;
                sibling.updatedAt = now;
                areasToPut.add(sibling);
              }
            }

            if (deleteAreaIds.isNotEmpty) {
              await isar.mapAreas.deleteAll(deleteAreaIds);
            }
            if (areasToPut.isNotEmpty) {
              await isar.mapAreas.putAll(areasToPut);
            }

            final touchedGrenadeIds = <int>{};
            final remainingMapAreas = resultAreasByLayerId.values
                .expand((list) => list)
                .toList(growable: false);
            if (hadGlobalAreas) {
              await _cleanupLeftLayerTagLinksInTxn(
                tagId: effectiveTagId,
                leftLayerId: null,
                remainingAreas: remainingMapAreas,
                removedGrenadeIds: touchedGrenadeIds,
              );
            } else {
              for (final leftLayerId in deletedLayerIds) {
                await _cleanupLeftLayerTagLinksInTxn(
                  tagId: effectiveTagId,
                  leftLayerId: leftLayerId,
                  remainingAreas: remainingMapAreas,
                  removedGrenadeIds: touchedGrenadeIds,
                );
              }
            }

            if (demotion.oldSystemUuid != null) {
              final remainingLinks = await isar.grenadeTags
                  .filter()
                  .tagIdEqualTo(effectiveTagId)
                  .findAll();
              for (final link in remainingLinks) {
                touchedGrenadeIds.add(link.grenadeId);
              }
            }
            await _touchGrenadesInTxn(touchedGrenadeIds, now);
            committed = true;
          });
          if (!committed || !isar.isOpen) return null;

          final coveredAreaKeys =
              await _handleDemotedSystemTagIfNeeded(demotion);
          if (!isar.isOpen) {
            return MultiLayerAreaSaveResult(
              tagId: demotion.effectiveTagId,
              areasByLayerId: resultAreasByLayerId,
              savedCount: savedCount,
              deletedCount: deletedCount,
            );
          }

          final leftLayerIds = <int?>[
            ...deletedLayerIds,
            if (hadGlobalAreas) null,
          ];
          if (leftLayerIds.isNotEmpty) {
            final effectiveUuid = normalizeTagUuid(
              demotion.oldSystemUuid ?? effectiveTagUuid,
            );
            final wasSystem =
                demotion.oldSystemUuid != null || effectiveTagIsSystem;
            final map = await isar.gameMaps.get(mapId);
            if (!isar.isOpen) {
              return MultiLayerAreaSaveResult(
                tagId: demotion.effectiveTagId,
                areasByLayerId: resultAreasByLayerId,
                savedCount: savedCount,
                deletedCount: deletedCount,
              );
            }
            final mapName = map?.name.trim() ?? '';
            final deletedTagName = demotion.oldSystemUuid != null
                ? demotion.oldTagName
                : effectiveTagName;
            final deletedAt = DateTime.now().millisecondsSinceEpoch;
            final tombstones = <LanSyncEntityTombstoneEntry>[];
            final handledAreaKeys = <String>{...coveredAreaKeys};
            for (final layerId in leftLayerIds) {
              final layerName = await _resolveAreaLayerName(layerId);
              if (!isar.isOpen) break;
              if (wasSystem && effectiveUuid.isNotEmpty) {
                await SystemTagEnsurer(isar).markDeletedBuiltinAreaKey(
                  mapId,
                  effectiveUuid,
                  layerName,
                );
              }
              if (effectiveUuid.isNotEmpty && mapName.isNotEmpty) {
                final entry = _buildAreaTombstoneEntry(
                  tagUuid: effectiveUuid,
                  tagName: deletedTagName,
                  mapName: mapName,
                  layerName: layerName,
                  deletedAt: deletedAt,
                );
                if (handledAreaKeys.add(entry.entityKey)) {
                  tombstones.add(entry);
                }
              }
            }
            await _upsertTombstonesSafely(tombstones);
          }

          if (!isar.isOpen) {
            return MultiLayerAreaSaveResult(
              tagId: demotion.effectiveTagId,
              areasByLayerId: resultAreasByLayerId,
              savedCount: savedCount,
              deletedCount: deletedCount,
            );
          }
          for (final entry in activeLayers) {
            await _clearRestoredAreaTombstonesAndBlacklist(
              mapId: mapId,
              tagId: demotion.effectiveTagId,
              layerId: entry.layerId,
            );
            if (!isar.isOpen) break;
          }

          return MultiLayerAreaSaveResult(
            tagId: demotion.effectiveTagId,
            areasByLayerId: resultAreasByLayerId,
            savedCount: savedCount,
            deletedCount: deletedCount,
          );
        }),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
      return null;
    }
  }

  Future<void> _clearRestoredAreaTombstonesAndBlacklist({
    required int mapId,
    required int tagId,
    required int? layerId,
  }) async {
    if (layerId == null) return;
    final loaded = await Future.wait([
      isar.tags.get(tagId),
      isar.gameMaps.get(mapId),
      isar.mapLayers.get(layerId),
    ]);
    final tag = loaded[0] as Tag?;
    final map = loaded[1] as GameMap?;
    final layer = loaded[2] as MapLayer?;
    if (tag == null || map == null || layer == null) return;

    final tagUuid = normalizeTagUuid(tag.tagUuid);
    if (tagUuid.isEmpty) return;

    final mapName = map.name.trim();
    final layerName = layer.name.trim();
    if (mapName.isNotEmpty) {
      final keys = <({String entityType, String entityKey, String mapName})>[
        (
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: tagUuid,
          mapName: mapName,
        ),
        if (layerName.isNotEmpty)
          (
            entityType: LanSyncEntityTombstoneType.area,
            entityKey: '$tagUuid|${layerName.toLowerCase()}',
            mapName: mapName,
          ),
      ];
      try {
        await LanSyncLocalStore().removeEntityTombstones(keys);
      } catch (_) {}
    }

    if (tag.isSystem && layerName.isNotEmpty) {
      try {
        await SystemTagEnsurer(isar).clearDeletedBuiltinAreaKeys(
          map.id,
          [(tagUuid: tagUuid, layerName: layerName)],
        );
      } on MissingPluginException catch (_) {}
    }
  }

  Future<void> _cleanupLeftLayerTagLinksInTxn({
    required int tagId,
    required int? leftLayerId,
    required List<MapArea> remainingAreas,
    required Set<int> removedGrenadeIds,
  }) async {
    if (remainingAreas.any((other) => other.layerId == null)) return;
    if (leftLayerId != null) {
      if (!remainingAreas.any((other) => other.layerId == leftLayerId)) {
        await _removeLayerGrenadeTagLinksInTxn(
          tagId: tagId,
          layerId: leftLayerId,
          removedGrenadeIds: removedGrenadeIds,
        );
      }
      return;
    }
    // 离开全局区域且无其余全局区域时，清理已无区域覆盖楼层的绑定
    final remainingLayerIds =
        remainingAreas.map((e) => e.layerId).whereType<int>().toSet();
    final links = await isar.grenadeTags.filter().tagIdEqualTo(tagId).findAll();
    final deleteLinkIds = <int>[];
    for (final link in links) {
      final grenade = await isar.grenades.get(link.grenadeId);
      if (grenade == null) {
        deleteLinkIds.add(link.id);
        continue;
      }
      await grenade.layer.load();
      final gLayerId = grenade.layer.value?.id;
      if (gLayerId == null || !remainingLayerIds.contains(gLayerId)) {
        deleteLinkIds.add(link.id);
        removedGrenadeIds.add(link.grenadeId);
      }
    }
    if (deleteLinkIds.isNotEmpty) {
      await isar.grenadeTags.deleteAll(deleteLinkIds);
    }
  }

  /// 删除区域；[deleteTag] 为 true 时连带删除对应区域标签与关联。
  Future<void> deleteArea(MapArea area, {bool deleteTag = true}) async {
    if (!isar.isOpen) return;
    try {
      await SystemTagEnsurer.runSerializedForMap(
        isar,
        area.mapId,
        () => SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          final liveArea = await isar.mapAreas.get(area.id);
          if (liveArea == null || !isar.isOpen) return;

          final tag = await isar.tags.get(liveArea.tagId);
          if (!isar.isOpen) return;
          final map = await isar.gameMaps.get(liveArea.mapId);
          if (!isar.isOpen) return;
          final layerName = await _resolveAreaLayerName(liveArea.layerId);
          if (!isar.isOpen) return;

          final tombstones = <LanSyncEntityTombstoneEntry>[];
          final tagUuid = tag == null ? '' : normalizeTagUuid(tag.tagUuid);
          final mapName = map?.name.trim() ?? '';
          final now = DateTime.now();
          final deletedAt = now.millisecondsSinceEpoch;

          var deletedTag = false;
          var hasRemainingOnSameLayer = false;
          var committed = false;
          await isar.writeTxn(() async {
            final currentArea = await isar.mapAreas.get(liveArea.id);
            if (currentArea == null) return;

            final sameTagAreas = await isar.mapAreas
                .filter()
                .tagIdEqualTo(currentArea.tagId)
                .findAll();
            final otherAreas = sameTagAreas
                .where((other) => other.id != currentArea.id)
                .toList();
            hasRemainingOnSameLayer = otherAreas.any(
              (other) =>
                  other.mapId == currentArea.mapId &&
                  other.layerId == currentArea.layerId,
            );
            final removedLayerGrenadeIds = <int>{};
            if (deleteTag && otherAreas.isEmpty) {
              final links = await isar.grenadeTags
                  .filter()
                  .tagIdEqualTo(currentArea.tagId)
                  .findAll();
              for (final link in links) {
                removedLayerGrenadeIds.add(link.grenadeId);
              }
              await isar.grenadeTags
                  .filter()
                  .tagIdEqualTo(currentArea.tagId)
                  .deleteAll();
              await isar.tags.delete(currentArea.tagId);
              deletedTag = true;
            } else {
              await _cleanupLeftLayerTagLinksInTxn(
                tagId: currentArea.tagId,
                leftLayerId: currentArea.layerId,
                remainingAreas: otherAreas,
                removedGrenadeIds: removedLayerGrenadeIds,
              );
            }
            await isar.mapAreas.delete(currentArea.id);
            await _touchGrenadesInTxn(removedLayerGrenadeIds, now);
            committed = true;
          });
          if (!committed || !isar.isOpen) return;

          if (tag?.isSystem == true && tagUuid.isNotEmpty) {
            final ensurer = SystemTagEnsurer(isar);
            if (deletedTag) {
              await ensurer.markDeletedSystemTagUuid(liveArea.mapId, tagUuid);
            }
            if (!hasRemainingOnSameLayer) {
              await ensurer.markDeletedBuiltinAreaKey(
                liveArea.mapId,
                tagUuid,
                layerName,
              );
            }
          }

          if (tagUuid.isNotEmpty && mapName.isNotEmpty) {
            if (!hasRemainingOnSameLayer) {
              tombstones.add(
                _buildAreaTombstoneEntry(
                  tagUuid: tagUuid,
                  tagName: tag?.name ?? liveArea.name,
                  mapName: mapName,
                  layerName: layerName,
                  deletedAt: deletedAt,
                ),
              );
            }
            if (deletedTag) {
              tombstones.add(
                LanSyncEntityTombstoneEntry(
                  entityType: LanSyncEntityTombstoneType.tag,
                  entityKey: tagUuid,
                  mapName: mapName,
                  deletedAt: deletedAt,
                  payload: {
                    'tagUuid': tagUuid,
                    'tagName': tag?.name ?? liveArea.name,
                    'dimension': tag?.dimension ?? TagDimension.area,
                    'colorValue': tag?.colorValue ?? liveArea.colorValue,
                    'deleteRelatedAreas': true,
                  },
                ),
              );
            }
          }

          if (tombstones.isNotEmpty && isar.isOpen) {
            await _upsertTombstonesSafely(tombstones);
          }
        }),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<void> updateArea({
    required MapArea area,
    required String name,
    required int colorValue,
    required String strokes,
    int? layerId,
  }) async {
    if (!isar.isOpen) return;
    final trimmedName = name.trim();
    try {
      await SystemTagEnsurer.runSerializedForMap(
        isar,
        area.mapId,
        () => SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          final preCheckArea = await isar.mapAreas.get(area.id);
          if (preCheckArea == null || !isar.isOpen) return;

          final existingTag = await isar.tags.get(preCheckArea.tagId);
          if (!isar.isOpen) return;
          await ensureAreaTagNameUnique(
            mapId: preCheckArea.mapId,
            name: trimmedName,
            dimension: existingTag?.dimension ?? TagDimension.area,
            excludingTagId: existingTag?.id ?? preCheckArea.tagId,
          );
          if (!isar.isOpen) return;

          final now = DateTime.now();
          var oldLayerId = preCheckArea.layerId;
          var committed = false;
          var leftOldLayerWithoutRemaining = false;
          late _AreaTagSyncTxnResult demotion;
          late int savedMapId;
          late int savedTagId;
          late DateTime savedUpdatedAt;
          late String savedName;
          late int savedColorValue;
          late String savedStrokes;
          int? savedLayerId;

          await isar.writeTxn(() async {
            final liveArea = await isar.mapAreas.get(area.id);
            if (liveArea == null) return;
            oldLayerId = liveArea.layerId;
            demotion = await _updateExistingTagAndSyncAreasInTxn(
              tagId: liveArea.tagId,
              mapId: liveArea.mapId,
              name: trimmedName,
              colorValue: colorValue,
              now: now,
              excludingAreaId: liveArea.id,
            );

            liveArea.tagId = demotion.effectiveTagId;
            liveArea.updatedAt = now;
            liveArea.name = trimmedName;
            liveArea.colorValue = colorValue;
            liveArea.strokes = strokes;
            liveArea.layerId = layerId;
            await isar.mapAreas.put(liveArea);

            final grenadeIdsToTouch = <int>{};
            if (demotion.oldSystemUuid != null) {
              final links = await isar.grenadeTags
                  .filter()
                  .tagIdEqualTo(demotion.effectiveTagId)
                  .findAll();
              for (final link in links) {
                grenadeIdsToTouch.add(link.grenadeId);
              }
            }

            if (oldLayerId != layerId) {
              final sameMapTagAreas = await isar.mapAreas
                  .filter()
                  .mapIdEqualTo(liveArea.mapId)
                  .and()
                  .tagIdEqualTo(demotion.effectiveTagId)
                  .findAll();
              final hasRemainingInOldLayer =
                  sameMapTagAreas.any((item) => item.layerId == oldLayerId);
              if (!hasRemainingInOldLayer) {
                leftOldLayerWithoutRemaining = true;
                await _cleanupLeftLayerTagLinksInTxn(
                  tagId: demotion.effectiveTagId,
                  leftLayerId: oldLayerId,
                  remainingAreas: sameMapTagAreas,
                  removedGrenadeIds: grenadeIdsToTouch,
                );
              }
            }

            await _touchGrenadesInTxn(grenadeIdsToTouch, now);

            savedMapId = liveArea.mapId;
            savedTagId = liveArea.tagId;
            savedUpdatedAt = liveArea.updatedAt;
            savedName = liveArea.name;
            savedColorValue = liveArea.colorValue;
            savedStrokes = liveArea.strokes;
            savedLayerId = liveArea.layerId;
            committed = true;
          });
          if (!committed) return;

          // 事务提交成功后再同步内存模型，避免事务失败或回滚污染调用方状态。
          area.tagId = savedTagId;
          area.updatedAt = savedUpdatedAt;
          area.name = savedName;
          area.colorValue = savedColorValue;
          area.strokes = savedStrokes;
          area.layerId = savedLayerId;
          if (!isar.isOpen) return;

          final coveredAreaKeys = await _handleDemotedSystemTagIfNeeded(demotion);
          if (!isar.isOpen) return;

          if (leftOldLayerWithoutRemaining) {
            final tag = await isar.tags.get(savedTagId);
            if (!isar.isOpen) return;
            if (tag != null) {
              final oldLayerName = await _resolveAreaLayerName(oldLayerId);
              if (!isar.isOpen) return;
              final effectiveOldLayerUuid = normalizeTagUuid(
                demotion.oldSystemUuid ?? tag.tagUuid,
              );
              if ((demotion.oldSystemUuid != null || tag.isSystem) &&
                  effectiveOldLayerUuid.isNotEmpty) {
                await SystemTagEnsurer(isar).markDeletedBuiltinAreaKey(
                  savedMapId,
                  effectiveOldLayerUuid,
                  oldLayerName,
                );
              }

              if (!isar.isOpen) return;
              final map = await isar.gameMaps.get(savedMapId);
              if (!isar.isOpen) return;
              final mapName = map?.name.trim() ?? '';
              if (effectiveOldLayerUuid.isNotEmpty && mapName.isNotEmpty) {
                final oldLayerEntry = _buildAreaTombstoneEntry(
                  tagUuid: effectiveOldLayerUuid,
                  tagName: demotion.oldSystemUuid != null
                      ? demotion.oldTagName
                      : tag.name,
                  mapName: mapName,
                  layerName: oldLayerName,
                  deletedAt: DateTime.now().millisecondsSinceEpoch,
                );
                if (!coveredAreaKeys.contains(oldLayerEntry.entityKey)) {
                  await _upsertTombstonesSafely([oldLayerEntry]);
                }
              }
            }
          }
          if (!isar.isOpen) return;
          await _clearRestoredAreaTombstonesAndBlacklist(
            mapId: savedMapId,
            tagId: savedTagId,
            layerId: layerId,
          );
        }),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  bool isPointInArea(double x, double y, MapArea area) {
    return isPointInAreaJson(x, y, area.strokes);
  }

  Future<List<MapArea>> getAreasForPoint(
    int mapId,
    double x,
    double y, {
    int? layerId,
  }) async {
    if (!isar.isOpen) return <MapArea>[];
    final areas = await getAreas(mapId);
    return areas.where((area) {
      // 指定楼层时严格按楼层过滤，防止旧数据 layerId 为 null 引起跨层误标。
      if (layerId != null && area.layerId != layerId) {
        return false;
      }
      return isPointInArea(x, y, area);
    }).toList();
  }

  Future<void> autoTagGrenade(
    Grenade grenade,
    int mapId, {
    int? layerId,
    bool syncExistingAreaTags = false,
    Set<int>? scopedAreaTagIds,
  }) async {
    if (!isar.isOpen) return;
    try {
      final effectiveLayerId = layerId ?? await _resolveGrenadeLayerId(grenade);
      if (!isar.isOpen) return;
      final areas = await getAreasForPoint(
        mapId,
        grenade.xRatio,
        grenade.yRatio,
        layerId: effectiveLayerId,
      );
      if (!isar.isOpen) return;
      final aliveMatchedTagIds =
          await _loadExistingTagIds(areas.map((a) => a.tagId));
      if (!isar.isOpen) return;
      final matchedAreaTagIds =
          areas.map((a) => a.tagId).where(aliveMatchedTagIds.contains).toSet();
      final allAreaTagIds = scopedAreaTagIds ??
          (syncExistingAreaTags ? await _getAreaTagIds(mapId) : const <int>{});
      if (!isar.isOpen) return;
      var changed = false;

      await isar.writeTxn(() async {
        if (syncExistingAreaTags && allAreaTagIds.isNotEmpty) {
          final existingLinks = await isar.grenadeTags
              .filter()
              .grenadeIdEqualTo(grenade.id)
              .findAll();
          for (final link in existingLinks) {
            if (allAreaTagIds.contains(link.tagId) &&
                !matchedAreaTagIds.contains(link.tagId)) {
              await isar.grenadeTags.delete(link.id);
              changed = true;
            }
          }
        }

        for (final tagId in matchedAreaTagIds) {
          final existing = await isar.grenadeTags
              .filter()
              .grenadeIdEqualTo(grenade.id)
              .and()
              .tagIdEqualTo(tagId)
              .findFirst();
          if (existing == null) {
            await isar.grenadeTags
                .put(GrenadeTag(grenadeId: grenade.id, tagId: tagId));
            changed = true;
          }
        }

        if (changed) {
          await _touchGrenadesInTxn([grenade.id], DateTime.now());
        }
      });
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<AutoTagSummary> autoTagAllGrenades(
    int mapId, {
    bool useImpactPoint = false,
  }) async {
    const emptySummary = AutoTagSummary(
      processedGrenades: 0,
      matchedGrenades: 0,
      addedLinks: 0,
      removedLinks: 0,
      areaMatches: {},
    );
    if (!isar.isOpen) return emptySummary;
    try {
      return await SystemTagEnsurer.runSerializedForMap(
        isar,
        mapId,
        () => SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return emptySummary;
          final rawAreas = await getAreas(mapId);
          if (!isar.isOpen) return emptySummary;
          final aliveTagIds =
              await _loadExistingTagIds(rawAreas.map((a) => a.tagId));
          if (!isar.isOpen) return emptySummary;
          final areas = rawAreas
              .where((area) => aliveTagIds.contains(area.tagId))
              .toList(growable: false);
          final map = await isar.gameMaps.get(mapId);
          if (map == null || !isar.isOpen) return emptySummary;

          await map.layers.load();
          if (!isar.isOpen) return emptySummary;
          final allGrenades = <Grenade>[];
          final grenadesByLayer = <int, List<Grenade>>{};
          for (final layer in map.layers) {
            if (!isar.isOpen) return emptySummary;
            final grenades = await isar.grenades
                .filter()
                .layer((q) => q.idEqualTo(layer.id))
                .findAll();
            grenadesByLayer[layer.id] = grenades;
            allGrenades.addAll(grenades);
          }
          if (!isar.isOpen) return emptySummary;

          final processedGrenades = useImpactPoint
              ? allGrenades.where(hasValidImpactPoint).length
              : allGrenades.length;

          if (areas.isEmpty || allGrenades.isEmpty || processedGrenades == 0) {
            return AutoTagSummary(
              processedGrenades: processedGrenades,
              matchedGrenades: 0,
              addedLinks: 0,
              removedLinks: 0,
              areaMatches: const {},
            );
          }

          final areaToGrenadeIds = <int, Set<int>>{
            for (final area in areas) area.tagId: <int>{},
          };
          final evaluatedGrenadeIds = _filterByCoordinateMode(
            allGrenades,
            useImpactPoint: useImpactPoint,
          ).map((g) => g.id).toSet();
          final matchedGrenadeIds = <int>{};
          final areaMatchedGrenadeIds = <String, Set<int>>{};

          for (final area in areas) {
            final candidatesRaw = area.layerId == null
                ? allGrenades
                : (grenadesByLayer[area.layerId!] ?? const <Grenade>[]);
            final candidates = _filterByCoordinateMode(
              candidatesRaw,
              useImpactPoint: useImpactPoint,
            );
            final parsedStrokes = parseAreaStrokes(area.strokes);
            final matchedIds = <int>{};
            for (final grenade in candidates) {
              final x = useImpactPoint ? grenade.impactXRatio! : grenade.xRatio;
              final y = useImpactPoint ? grenade.impactYRatio! : grenade.yRatio;
              if (isPointInParsedStrokes(x, y, parsedStrokes)) {
                matchedIds.add(grenade.id);
                matchedGrenadeIds.add(grenade.id);
              }
            }
            areaToGrenadeIds
                .putIfAbsent(area.tagId, () => <int>{})
                .addAll(matchedIds);
            areaMatchedGrenadeIds
                .putIfAbsent(area.name, () => <int>{})
                .addAll(matchedIds);
          }

          final areaMatches = <String, int>{
            for (final entry in areaMatchedGrenadeIds.entries)
              entry.key: entry.value.length,
          };

          if (!isar.isOpen) return emptySummary;
          int addedLinks = 0;
          int removedLinks = 0;
          final changedGrenadeIds = <int>{};
          final now = DateTime.now();
          await isar.writeTxn(() async {
            for (final entry in areaToGrenadeIds.entries) {
              final counts = await _syncTagLinksInTxn(
                tagId: entry.key,
                targetGrenadeIds: entry.value,
                changedGrenadeIds: changedGrenadeIds,
                evaluatedGrenadeIds: evaluatedGrenadeIds,
              );
              addedLinks += counts.added;
              removedLinks += counts.removed;
            }
            await _touchGrenadesInTxn(changedGrenadeIds, now);
          });
          if (!isar.isOpen) return emptySummary;

          return AutoTagSummary(
            processedGrenades: processedGrenades,
            matchedGrenades: matchedGrenadeIds.length,
            addedLinks: addedLinks,
            removedLinks: removedLinks,
            areaMatches: areaMatches,
          );
        }),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
      return emptySummary;
    }
  }

  Future<_ScopedAreaContext?> _buildScopedAreaContext(
    MapArea area, {
    int? previewLayerId,
  }) async {
    if (!isar.isOpen) return null;
    try {
      final effectiveArea = area.id == Isar.autoIncrement
          ? area
          : isar.mapAreas.getSync(area.id);
      if (effectiveArea == null || !isar.isOpen) return null;

      final MapLayer? previewLayer;
      final List<MapLayer> availableLayers;
      final grenades = <Grenade>[];
      final grenadeLayerIdById = <int, int>{};

      if (effectiveArea.layerId != null) {
        previewLayer = await isar.mapLayers.get(effectiveArea.layerId!);
        if (previewLayer == null || !isar.isOpen) return null;
        availableLayers = <MapLayer>[previewLayer];
        final layerGrenades = await isar.grenades
            .filter()
            .layer((q) => q.idEqualTo(effectiveArea.layerId!))
            .findAll();
        if (!isar.isOpen) return null;
        for (final g in layerGrenades) {
          grenades.add(g);
          grenadeLayerIdById[g.id] = effectiveArea.layerId!;
        }
      } else {
        final map = await isar.gameMaps.get(effectiveArea.mapId);
        if (map == null || !isar.isOpen) return null;
        await map.layers.load();
        if (!isar.isOpen) return null;
        final layers = map.layers.toList()
          ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
        if (layers.isEmpty) return null;
        availableLayers = layers;
        previewLayer = previewLayerId == null
            ? layers.first
            : (layers.where((l) => l.id == previewLayerId).firstOrNull ??
                layers.first);
        for (final layer in layers) {
          if (!isar.isOpen) return null;
          final layerGrenades = await isar.grenades
              .filter()
              .layer((q) => q.idEqualTo(layer.id))
              .findAll();
          for (final g in layerGrenades) {
            grenades.add(g);
            grenadeLayerIdById[g.id] = layer.id;
          }
        }
      }

      if (!isar.isOpen) return null;
      final sameTagAreas = await isar.mapAreas
          .filter()
          .mapIdEqualTo(effectiveArea.mapId)
          .and()
          .tagIdEqualTo(effectiveArea.tagId)
          .findAll();
      final siblingAreas = <MapArea>[
        effectiveArea,
        ...sameTagAreas.where((a) => a.id != effectiveArea.id),
      ];

      final globalStrokes = <List<AreaStrokeData>>[];
      final strokesByLayer = <int, List<List<AreaStrokeData>>>{};
      for (final sibling in siblingAreas) {
        if (effectiveArea.layerId != null &&
            sibling.layerId != null &&
            sibling.layerId != effectiveArea.layerId) {
          continue;
        }
        final parsed = parseAreaStrokes(sibling.strokes);
        if (parsed.isEmpty) continue;
        if (sibling.layerId == null) {
          globalStrokes.add(parsed);
        } else {
          strokesByLayer.putIfAbsent(sibling.layerId!, () => []).add(parsed);
        }
      }

      return _ScopedAreaContext(
        area: effectiveArea,
        previewLayer: previewLayer,
        availableLayers: availableLayers,
        grenades: grenades,
        grenadeLayerIdById: grenadeLayerIdById,
        globalStrokes: globalStrokes,
        strokesByLayer: strokesByLayer,
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
      return null;
    }
  }

  /// 评估区域在当前作用域（含兄弟区域）内的命中和已打标状态。
  Future<AreaScopePreviewData> evaluateAreaScope(
    MapArea area, {
    int? previewLayerId,
  }) async {
    const emptyPreview = AreaScopePreviewData(
      liveArea: null,
      previewLayer: null,
      grenades: <Grenade>[],
      inAreaThrowIds: <int>{},
      inAreaImpactIds: <int>{},
      existingTagGrenadeIds: <int>{},
      previewLayerStrokeGroups: <List<AreaStrokeData>>[],
    );
    if (!isar.isOpen) return emptyPreview;
    try {
      final scoped = await _buildScopedAreaContext(
        area,
        previewLayerId: previewLayerId,
      );
      if (scoped == null || !isar.isOpen) return emptyPreview;

      final inAreaThrowIds = <int>{};
      final inAreaImpactIds = <int>{};
      for (final g in scoped.grenades) {
        final grenadeLayerId = scoped.grenadeLayerIdById[g.id];
        if (scoped.hits(g.xRatio, g.yRatio, grenadeLayerId)) {
          inAreaThrowIds.add(g.id);
        }
        if (hasValidImpactPoint(g) &&
            scoped.hits(g.impactXRatio!, g.impactYRatio!, grenadeLayerId)) {
          inAreaImpactIds.add(g.id);
        }
      }

      final loaded = await Future.wait<Object?>([
        isar.tags.get(scoped.area.tagId),
        isar.grenadeTags.filter().tagIdEqualTo(scoped.area.tagId).findAll(),
      ]);
      if (!isar.isOpen) return emptyPreview;
      final tag = loaded[0] as Tag?;
      if (tag == null) {
        throw StateError('区域关联标签不存在');
      }
      final existingLinks = loaded[1]! as List<GrenadeTag>;
      final existingTagGrenadeIds =
          existingLinks.map((link) => link.grenadeId).toSet();

      return AreaScopePreviewData(
        liveArea: scoped.area,
        previewLayer: scoped.previewLayer,
        availableLayers: scoped.availableLayers,
        grenades: scoped.grenades,
        grenadeLayerIdById: scoped.grenadeLayerIdById,
        inAreaThrowIds: inAreaThrowIds,
        inAreaImpactIds: inAreaImpactIds,
        existingTagGrenadeIds: existingTagGrenadeIds,
        previewLayerStrokeGroups:
            scoped.strokesForLayer(scoped.previewLayer?.id),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
      return emptyPreview;
    }
  }

  Future<AreaTagSyncSummary> syncAreaTag(
    MapArea area, {
    bool useImpactPoint = false,
  }) async {
    const emptySummary = AreaTagSyncSummary(
      processedGrenades: 0,
      matchedGrenades: 0,
      addedLinks: 0,
      removedLinks: 0,
    );
    if (!isar.isOpen) return emptySummary;
    try {
      return await SystemTagEnsurer.runSerializedForMap(
        isar,
        area.mapId,
        () => SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return emptySummary;
          final liveArea = area.id == Isar.autoIncrement
              ? area
              : await isar.mapAreas.get(area.id);
          if (!isar.isOpen) return emptySummary;
          if (liveArea == null) {
            throw StateError('区域不存在或已被删除');
          }
          final tag = await isar.tags.get(liveArea.tagId);
          if (!isar.isOpen) return emptySummary;
          if (tag == null) {
            throw StateError('区域关联标签不存在');
          }

          final scoped = await _buildScopedAreaContext(liveArea);
          if (!isar.isOpen) return emptySummary;
          if (scoped == null) {
            throw StateError('区域关联楼层或地图不存在');
          }

          final candidates = _filterByCoordinateMode(
            scoped.grenades,
            useImpactPoint: useImpactPoint,
          );
          final evaluatedGrenadeIds = candidates.map((g) => g.id).toSet();
          final matchedGrenadeIds = <int>{};
          for (final grenade in candidates) {
            final x = useImpactPoint ? grenade.impactXRatio! : grenade.xRatio;
            final y = useImpactPoint ? grenade.impactYRatio! : grenade.yRatio;
            final grenadeLayerId = scoped.grenadeLayerIdById[grenade.id];
            if (scoped.hits(x, y, grenadeLayerId)) {
              matchedGrenadeIds.add(grenade.id);
            }
          }

          if (!isar.isOpen) return emptySummary;
          late ({int added, int removed}) counts;
          final changedGrenadeIds = <int>{};
          final now = DateTime.now();
          await isar.writeTxn(() async {
            if (!isar.isOpen) return;
            if (liveArea.id != Isar.autoIncrement &&
                await isar.mapAreas.get(liveArea.id) == null) {
              throw StateError('区域不存在或已被删除');
            }
            if (await isar.tags.get(scoped.area.tagId) == null) {
              throw StateError('区域关联标签不存在');
            }
            counts = await _syncTagLinksInTxn(
              tagId: scoped.area.tagId,
              targetGrenadeIds: matchedGrenadeIds,
              changedGrenadeIds: changedGrenadeIds,
              evaluatedGrenadeIds: evaluatedGrenadeIds,
            );
            await _touchGrenadesInTxn(changedGrenadeIds, now);
          });
          if (!isar.isOpen) return emptySummary;

          return AreaTagSyncSummary(
            processedGrenades: candidates.length,
            matchedGrenades: matchedGrenadeIds.length,
            addedLinks: counts.added,
            removedLinks: counts.removed,
          );
        }),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
      return emptySummary;
    }
  }

  List<Grenade> _filterByCoordinateMode(
    List<Grenade> grenades, {
    required bool useImpactPoint,
  }) {
    if (!useImpactPoint) return grenades;
    return grenades.where(hasValidImpactPoint).toList();
  }

  Future<({int added, int removed})> _syncTagLinksInTxn({
    required int tagId,
    required Set<int> targetGrenadeIds,
    required Set<int> changedGrenadeIds,
    Set<int>? evaluatedGrenadeIds,
  }) async {
    final existingLinks =
        await isar.grenadeTags.filter().tagIdEqualTo(tagId).findAll();
    final existingIds = <int>{};
    final seen = <int>{};
    int added = 0;
    int removed = 0;

    for (final link in existingLinks) {
      final isDuplicate = !seen.add(link.grenadeId);
      final isOutdated = (evaluatedGrenadeIds == null ||
              evaluatedGrenadeIds.contains(link.grenadeId)) &&
          !targetGrenadeIds.contains(link.grenadeId);
      final isDeadGrenade = !isDuplicate &&
          !isOutdated &&
          await isar.grenades.get(link.grenadeId) == null;
      if (isDuplicate || isOutdated || isDeadGrenade) {
        await isar.grenadeTags.delete(link.id);
        removed++;
        if (!isDeadGrenade) {
          changedGrenadeIds.add(link.grenadeId);
        }
      } else {
        existingIds.add(link.grenadeId);
      }
    }

    // 写入新关联前复核标签与目标道具仍存在，防止产生孤儿 GrenadeTag。
    if (await isar.tags.get(tagId) == null) {
      return (added: added, removed: removed);
    }
    final candidateIds = targetGrenadeIds
        .where((id) => !existingIds.contains(id))
        .toList(growable: false);
    if (candidateIds.isEmpty) {
      return (added: added, removed: removed);
    }
    final liveGrenades = await isar.grenades.getAll(candidateIds);
    for (var i = 0; i < candidateIds.length; i++) {
      if (liveGrenades[i] == null) continue;
      final grenadeId = candidateIds[i];
      await isar.grenadeTags
          .put(GrenadeTag(grenadeId: grenadeId, tagId: tagId));
      added++;
      changedGrenadeIds.add(grenadeId);
    }

    return (added: added, removed: removed);
  }

  Future<Set<int>> _loadExistingTagIds(Iterable<int> tagIds) async {
    final ids = tagIds.toSet().toList(growable: false);
    if (ids.isEmpty) return const <int>{};
    final tags = await isar.tags.getAll(ids);
    return tags.whereType<Tag>().map((t) => t.id).toSet();
  }

  Future<int?> _resolveGrenadeLayerId(Grenade grenade) async {
    if (grenade.layer.value != null) {
      return grenade.layer.value!.id;
    }
    await grenade.layer.load();
    return grenade.layer.value?.id;
  }

  Future<Set<int>> _getAreaTagIds(int mapId) async {
    final areas = await getAreas(mapId);
    return areas.map((a) => a.tagId).toSet();
  }
}
