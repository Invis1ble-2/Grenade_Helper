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
import 'tag_uuid_service.dart';

export 'area/area_models.dart' show AutoTagSummary, AreaTagSyncSummary;

/// 区域自动打标预览作用域评估结果。
class AreaScopePreviewData {
  final MapLayer? previewLayer;
  final List<MapLayer> availableLayers;
  final List<Grenade> grenades;
  final Map<int, int> grenadeLayerIdById;
  final Set<int> inAreaThrowIds;
  final Set<int> inAreaImpactIds;
  final Set<int> existingTagGrenadeIds;
  final List<List<AreaStrokeData>> previewLayerStrokeGroups;

  const AreaScopePreviewData({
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
  final MapLayer? previewLayer;
  final List<MapLayer> availableLayers;
  final List<Grenade> grenades;
  final Map<int, int> grenadeLayerIdById;
  final List<List<AreaStrokeData>> globalStrokes;
  final Map<int, List<List<AreaStrokeData>>> strokesByLayer;

  const _ScopedAreaContext({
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

class AreaService {
  final Isar isar;

  AreaService(this.isar);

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

  Future<void> ensureAreaTagNameUnique({
    required int mapId,
    required String name,
    int dimension = TagDimension.area,
    int? excludingTagId,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw StateError('区域名称不能为空');
    }
    final targetKey = trimmed.toLowerCase();
    final sameDimensionTags = await isar.tags
        .filter()
        .mapIdEqualTo(mapId)
        .dimensionEqualTo(dimension)
        .findAll();
    final conflict = sameDimensionTags.any((tag) {
      if (excludingTagId != null && tag.id == excludingTagId) return false;
      return tag.name.trim().toLowerCase() == targetKey;
    });
    if (conflict) {
      throw StateError('当前分组下已存在同名标签');
    }
  }

  Future<List<MapArea>> getAreas(int mapId) {
    return isar.mapAreas.filter().mapIdEqualTo(mapId).findAll();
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
        name: name,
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
        oldSystemUuid = tag.tagUuid;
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
      tag.name = name;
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
          sibling.name != name ||
          sibling.colorValue != colorValue) {
        sibling.tagId = effectiveTagId;
        sibling.name = name;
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
    final oldSystemUuid = demotion.oldSystemUuid?.trim();
    final tagMapId = demotion.tagMapId;
    if (oldSystemUuid == null || oldSystemUuid.isEmpty || tagMapId == null) {
      return const <String>{};
    }

    await SystemTagEnsurer(isar).markDeletedSystemTagUuid(
      tagMapId,
      oldSystemUuid,
    );
    final links = await isar.grenadeTags
        .filter()
        .tagIdEqualTo(demotion.effectiveTagId)
        .findAll();
    await _touchGrenadesForTagRelationChanges(links.map((e) => e.grenadeId));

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
    await LanSyncLocalStore().upsertEntityTombstones(tombstones);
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

  Future<MapArea> createArea({
    required String name,
    required int colorValue,
    required String strokes,
    required int mapId,
    int? layerId,
    int? existingTagId,
  }) async {
    final existingTag =
        existingTagId != null ? await isar.tags.get(existingTagId) : null;
    await ensureAreaTagNameUnique(
      mapId: mapId,
      name: name,
      dimension: existingTag?.dimension ?? TagDimension.area,
      excludingTagId: existingTagId,
    );

    final now = DateTime.now();
    late final MapArea area;
    _AreaTagSyncTxnResult? demotion;

    await isar.writeTxn(() async {
      final int resolvedTagId;
      if (existingTagId != null) {
        demotion = await _updateExistingTagAndSyncAreasInTxn(
          tagId: existingTagId,
          mapId: mapId,
          name: name,
          colorValue: colorValue,
          now: now,
        );
        resolvedTagId = demotion!.effectiveTagId;
      } else {
        final tag = Tag(
          tagUuid: TagUuidService.newRandomUuid(),
          name: name,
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
        name: name,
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
    if (demotion != null) {
      await _handleDemotedSystemTagIfNeeded(demotion!);
    }
    await _clearRestoredAreaTombstonesAndBlacklist(
      mapId: mapId,
      tagId: area.tagId,
      layerId: layerId,
    );
    return area;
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

    final tagUuid = tag.tagUuid.trim();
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
      } on MissingPluginException catch (_) {}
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
    final tag = await isar.tags.get(area.tagId);
    final map = await isar.gameMaps.get(area.mapId);
    final layerName = await _resolveAreaLayerName(area.layerId);

    final tombstones = <LanSyncEntityTombstoneEntry>[];
    final tagUuid = tag?.tagUuid.trim() ?? '';
    final mapName = map?.name.trim() ?? '';
    final deletedAt = DateTime.now().millisecondsSinceEpoch;

    var deletedTag = false;
    var hasRemainingOnSameLayer = false;
    final removedLayerGrenadeIds = <int>{};
    await isar.writeTxn(() async {
      final sameTagAreas =
          await isar.mapAreas.filter().tagIdEqualTo(area.tagId).findAll();
      final otherAreas =
          sameTagAreas.where((other) => other.id != area.id).toList();
      hasRemainingOnSameLayer = otherAreas.any(
        (other) => other.mapId == area.mapId && other.layerId == area.layerId,
      );
      if (deleteTag && otherAreas.isEmpty) {
        final links =
            await isar.grenadeTags.filter().tagIdEqualTo(area.tagId).findAll();
        for (final link in links) {
          removedLayerGrenadeIds.add(link.grenadeId);
        }
        await isar.grenadeTags.filter().tagIdEqualTo(area.tagId).deleteAll();
        await isar.tags.delete(area.tagId);
        deletedTag = true;
      } else {
        await _cleanupLeftLayerTagLinksInTxn(
          tagId: area.tagId,
          leftLayerId: area.layerId,
          remainingAreas: otherAreas,
          removedGrenadeIds: removedLayerGrenadeIds,
        );
      }
      await isar.mapAreas.delete(area.id);
    });

    await _touchGrenadesForTagRelationChanges(removedLayerGrenadeIds);
    if (tag?.isSystem == true && tagUuid.isNotEmpty) {
      final ensurer = SystemTagEnsurer(isar);
      if (deletedTag) {
        await ensurer.markDeletedSystemTagUuid(area.mapId, tagUuid);
      }
      if (!hasRemainingOnSameLayer) {
        await ensurer.markDeletedBuiltinAreaKey(
          area.mapId,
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
            tagName: tag?.name ?? area.name,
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
              'tagName': tag?.name ?? area.name,
              'dimension': tag?.dimension ?? TagDimension.area,
              'colorValue': tag?.colorValue ?? area.colorValue,
              'deleteRelatedAreas': true,
            },
          ),
        );
      }
    }

    if (tombstones.isNotEmpty) {
      await LanSyncLocalStore().upsertEntityTombstones(tombstones);
    }
  }

  Future<void> updateArea({
    required MapArea area,
    required String name,
    required int colorValue,
    required String strokes,
    int? layerId,
  }) async {
    final existingTag = await isar.tags.get(area.tagId);
    await ensureAreaTagNameUnique(
      mapId: area.mapId,
      name: name,
      dimension: existingTag?.dimension ?? TagDimension.area,
      excludingTagId: existingTag?.id ?? area.tagId,
    );

    final now = DateTime.now();
    final oldLayerId = area.layerId;
    late _AreaTagSyncTxnResult demotion;
    await isar.writeTxn(() async {
      demotion = await _updateExistingTagAndSyncAreasInTxn(
        tagId: area.tagId,
        mapId: area.mapId,
        name: name,
        colorValue: colorValue,
        now: now,
        excludingAreaId: area.id,
      );

      area.tagId = demotion.effectiveTagId;
      area.updatedAt = now;
      area.name = name;
      area.colorValue = colorValue;
      area.strokes = strokes;
      area.layerId = layerId;
      await isar.mapAreas.put(area);
    });

    final coveredAreaKeys = await _handleDemotedSystemTagIfNeeded(demotion);

    if (oldLayerId != layerId) {
      final tag = await isar.tags.get(area.tagId);
      if (tag != null) {
        final sameMapTagAreas = await isar.mapAreas
            .filter()
            .mapIdEqualTo(area.mapId)
            .and()
            .tagIdEqualTo(tag.id)
            .findAll();
        final hasRemainingInOldLayer =
            sameMapTagAreas.any((item) => item.layerId == oldLayerId);
        if (!hasRemainingInOldLayer) {
          final removedOldLayerGrenadeIds = <int>{};
          await isar.writeTxn(() async {
            await _cleanupLeftLayerTagLinksInTxn(
              tagId: tag.id,
              leftLayerId: oldLayerId,
              remainingAreas: sameMapTagAreas,
              removedGrenadeIds: removedOldLayerGrenadeIds,
            );
          });
          await _touchGrenadesForTagRelationChanges(removedOldLayerGrenadeIds);

          final oldLayerName = await _resolveAreaLayerName(oldLayerId);
          final effectiveOldLayerUuid =
              (demotion.oldSystemUuid ?? tag.tagUuid).trim();
          if ((demotion.oldSystemUuid != null || tag.isSystem) &&
              effectiveOldLayerUuid.isNotEmpty) {
            await SystemTagEnsurer(isar).markDeletedBuiltinAreaKey(
              area.mapId,
              effectiveOldLayerUuid,
              oldLayerName,
            );
          }

          final map = await isar.gameMaps.get(area.mapId);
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
              await LanSyncLocalStore().upsertEntityTombstones([oldLayerEntry]);
            }
          }
        }
      }
    }
    await _clearRestoredAreaTombstonesAndBlacklist(
      mapId: area.mapId,
      tagId: area.tagId,
      layerId: layerId,
    );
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
    final effectiveLayerId = layerId ?? await _resolveGrenadeLayerId(grenade);
    final areas = await getAreasForPoint(
      mapId,
      grenade.xRatio,
      grenade.yRatio,
      layerId: effectiveLayerId,
    );
    final aliveMatchedTagIds =
        await _loadExistingTagIds(areas.map((a) => a.tagId));
    final matchedAreaTagIds =
        areas.map((a) => a.tagId).where(aliveMatchedTagIds.contains).toSet();
    final allAreaTagIds = scopedAreaTagIds ??
        (syncExistingAreaTags ? await _getAreaTagIds(mapId) : const <int>{});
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
    });

    if (changed) {
      await _touchGrenadesForTagRelationChanges([grenade.id]);
    }
  }

  Future<AutoTagSummary> autoTagAllGrenades(
    int mapId, {
    bool useImpactPoint = false,
  }) async {
    final rawAreas = await getAreas(mapId);
    final aliveTagIds = await _loadExistingTagIds(rawAreas.map((a) => a.tagId));
    final areas = rawAreas
        .where((area) => aliveTagIds.contains(area.tagId))
        .toList(growable: false);
    final map = await isar.gameMaps.get(mapId);
    if (map == null) {
      return const AutoTagSummary(
        processedGrenades: 0,
        matchedGrenades: 0,
        addedLinks: 0,
        removedLinks: 0,
        areaMatches: {},
      );
    }

    await map.layers.load();
    final allGrenades = <Grenade>[];
    final grenadesByLayer = <int, List<Grenade>>{};
    for (final layer in map.layers) {
      final grenades = await isar.grenades
          .filter()
          .layer((q) => q.idEqualTo(layer.id))
          .findAll();
      grenadesByLayer[layer.id] = grenades;
      allGrenades.addAll(grenades);
    }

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
    final areaMatches = <String, int>{};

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
      areaMatches[area.name] =
          (areaMatches[area.name] ?? 0) + matchedIds.length;
    }

    int addedLinks = 0;
    int removedLinks = 0;
    final changedGrenadeIds = <int>{};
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
    });
    await _touchGrenadesForTagRelationChanges(changedGrenadeIds);

    return AutoTagSummary(
      processedGrenades: processedGrenades,
      matchedGrenades: matchedGrenadeIds.length,
      addedLinks: addedLinks,
      removedLinks: removedLinks,
      areaMatches: areaMatches,
    );
  }

  Future<_ScopedAreaContext?> _buildScopedAreaContext(
    MapArea area, {
    int? previewLayerId,
  }) async {
    final MapLayer? previewLayer;
    final List<MapLayer> availableLayers;
    final grenades = <Grenade>[];
    final grenadeLayerIdById = <int, int>{};

    if (area.layerId != null) {
      previewLayer = await isar.mapLayers.get(area.layerId!);
      if (previewLayer == null) return null;
      availableLayers = <MapLayer>[previewLayer];
      final layerGrenades = await isar.grenades
          .filter()
          .layer((q) => q.idEqualTo(area.layerId!))
          .findAll();
      for (final g in layerGrenades) {
        grenades.add(g);
        grenadeLayerIdById[g.id] = area.layerId!;
      }
    } else {
      final map = await isar.gameMaps.get(area.mapId);
      if (map == null) return null;
      await map.layers.load();
      final layers = map.layers.toList()
        ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
      if (layers.isEmpty) return null;
      availableLayers = layers;
      previewLayer = previewLayerId == null
          ? layers.first
          : (layers.where((l) => l.id == previewLayerId).firstOrNull ??
              layers.first);
      for (final layer in layers) {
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

    final sameTagAreas = await isar.mapAreas
        .filter()
        .mapIdEqualTo(area.mapId)
        .and()
        .tagIdEqualTo(area.tagId)
        .findAll();
    final siblingAreas = <MapArea>[
      area,
      ...sameTagAreas.where((a) => a.id != area.id),
    ];

    final globalStrokes = <List<AreaStrokeData>>[];
    final strokesByLayer = <int, List<List<AreaStrokeData>>>{};
    for (final sibling in siblingAreas) {
      if (area.layerId != null &&
          sibling.layerId != null &&
          sibling.layerId != area.layerId) {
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
      previewLayer: previewLayer,
      availableLayers: availableLayers,
      grenades: grenades,
      grenadeLayerIdById: grenadeLayerIdById,
      globalStrokes: globalStrokes,
      strokesByLayer: strokesByLayer,
    );
  }

  /// 评估区域在当前作用域（含兄弟区域）内的命中和已打标状态。
  Future<AreaScopePreviewData> evaluateAreaScope(
    MapArea area, {
    int? previewLayerId,
  }) async {
    final scoped = await _buildScopedAreaContext(
      area,
      previewLayerId: previewLayerId,
    );
    if (scoped == null) {
      return const AreaScopePreviewData(
        previewLayer: null,
        grenades: <Grenade>[],
        inAreaThrowIds: <int>{},
        inAreaImpactIds: <int>{},
        existingTagGrenadeIds: <int>{},
        previewLayerStrokeGroups: <List<AreaStrokeData>>[],
      );
    }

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

    final existingLinks =
        await isar.grenadeTags.filter().tagIdEqualTo(area.tagId).findAll();
    final existingTagGrenadeIds =
        existingLinks.map((link) => link.grenadeId).toSet();

    return AreaScopePreviewData(
      previewLayer: scoped.previewLayer,
      availableLayers: scoped.availableLayers,
      grenades: scoped.grenades,
      grenadeLayerIdById: scoped.grenadeLayerIdById,
      inAreaThrowIds: inAreaThrowIds,
      inAreaImpactIds: inAreaImpactIds,
      existingTagGrenadeIds: existingTagGrenadeIds,
      previewLayerStrokeGroups: scoped.strokesForLayer(scoped.previewLayer?.id),
    );
  }

  Future<AreaTagSyncSummary> syncAreaTag(
    MapArea area, {
    bool useImpactPoint = false,
  }) async {
    final tag = await isar.tags.get(area.tagId);
    if (tag == null) {
      return const AreaTagSyncSummary(
        processedGrenades: 0,
        matchedGrenades: 0,
        addedLinks: 0,
        removedLinks: 0,
      );
    }

    final scoped = await _buildScopedAreaContext(area);
    if (scoped == null) {
      return const AreaTagSyncSummary(
        processedGrenades: 0,
        matchedGrenades: 0,
        addedLinks: 0,
        removedLinks: 0,
      );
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

    late ({int added, int removed}) counts;
    final changedGrenadeIds = <int>{};
    await isar.writeTxn(() async {
      counts = await _syncTagLinksInTxn(
        tagId: area.tagId,
        targetGrenadeIds: matchedGrenadeIds,
        changedGrenadeIds: changedGrenadeIds,
        evaluatedGrenadeIds: evaluatedGrenadeIds,
      );
    });
    await _touchGrenadesForTagRelationChanges(changedGrenadeIds);

    return AreaTagSyncSummary(
      processedGrenades: candidates.length,
      matchedGrenades: matchedGrenadeIds.length,
      addedLinks: counts.added,
      removedLinks: counts.removed,
    );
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

    for (final grenadeId in targetGrenadeIds) {
      if (!existingIds.contains(grenadeId)) {
        await isar.grenadeTags
            .put(GrenadeTag(grenadeId: grenadeId, tagId: tagId));
        added++;
        changedGrenadeIds.add(grenadeId);
      }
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
