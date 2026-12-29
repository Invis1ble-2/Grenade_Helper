import 'package:flutter/services.dart';
import 'package:isar_community/isar.dart';

import '../models.dart';
import '../models/grenade_tag.dart';
import '../models/map_area.dart';
import '../models/tag.dart';
import '../utils/async_serial_locks.dart';
import '../utils/isar_lifecycle_guards.dart';
import 'area/area_geometry.dart';
import 'area/area_models.dart';
import 'data/package_sync_helpers.dart';
import 'lan_sync/lan_sync_local_store.dart';
import 'tag/system_tag_ensurer.dart';
import 'tag/tag_preset_resolver.dart';
import 'tag_uuid_service.dart';

export 'area/area_models.dart' show AutoTagSummary, AreaTagSyncSummary;

// 按更新时间、创建时间与主键降序排列区域，最新记录排前
int compareMapAreasByRecency(MapArea a, MapArea b) {
  if (a.updatedAt.isAfter(b.updatedAt)) return -1;
  if (a.updatedAt.isBefore(b.updatedAt)) return 1;
  if (a.createdAt.isAfter(b.createdAt)) return -1;
  if (a.createdAt.isBefore(b.createdAt)) return 1;
  return b.id.compareTo(a.id);
}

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
  final int oldTagUpdatedAtMs;
  final int maxAffectedAreaUpdatedAtMs;
  final Set<int?> affectedLayerIds;

  const _AreaTagSyncTxnResult({
    required this.effectiveTagId,
    this.tagMapId,
    this.oldSystemUuid,
    this.oldTagName = '',
    this.oldDimension = TagDimension.area,
    this.oldColorValue = 0,
    this.oldTagUpdatedAtMs = 0,
    this.maxAffectedAreaUpdatedAtMs = 0,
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
      grenade.updatedAt = resolveMonotonicTimestamp(
        candidate: now,
        strictlyAfterMs: [grenade.updatedAt.millisecondsSinceEpoch],
      );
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

  Future<Iterable<int>> _loadTagLinkedGrenadeIdsInTxn(int tagId) async {
    final links = await isar.grenadeTags.filter().tagIdEqualTo(tagId).findAll();
    return links.map((link) => link.grenadeId);
  }

  void _applyAreaMutation(
    MapArea target, {
    required int tagId,
    required String name,
    required int colorValue,
    required String strokes,
    required int? layerId,
    required DateTime updatedAt,
  }) {
    target.tagId = tagId;
    target.name = name;
    target.colorValue = colorValue;
    target.strokes = strokes;
    target.layerId = layerId;
    target.updatedAt = updatedAt;
  }

  List<MapArea> _collectModifiedSiblingAreas(
    Iterable<MapArea> candidates, {
    required int effectiveTagId,
    required bool createdFallbackTag,
    required String trimmedName,
    required int colorValue,
    required DateTime now,
    int? excludingAreaId,
  }) {
    final updated = <MapArea>[];
    for (final sibling in candidates) {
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
        updated.add(sibling);
      }
    }
    return updated;
  }

  Future<int> _resolveMonotonicTimestampMs({
    required String mapName,
    Iterable<int> strictlyAfterMs = const <int>[],
    Iterable<String> entityTypes = const <String>[],
    Iterable<String> entityKeys = const <String>[],
  }) async {
    final resolved = await LanSyncLocalStore.resolveMonotonicDateTime(
      mapName: mapName,
      strictlyAfterMs: strictlyAfterMs,
      entityTypes: entityTypes,
      entityKeys: entityKeys,
    );
    return resolved.millisecondsSinceEpoch;
  }

  Future<DateTime?> _resolveTagAreaMonotonicDateTime({
    required int mapId,
    required Tag? existingTag,
    required int? targetLayerId,
    required String targetLayerName,
    Iterable<int> extraStrictlyAfterMs = const <int>[],
  }) async {
    final existingUuid =
        existingTag == null ? '' : normalizeTagUuid(existingTag.tagUuid);
    final map = await isar.gameMaps.get(mapId);
    if (!isar.isOpen) return null;
    final sameTagAreas = existingTag == null
        ? const <MapArea>[]
        : await isar.mapAreas.filter().tagIdEqualTo(existingTag.id).findAll();
    if (!isar.isOpen) return null;
    final siblingLayerNames = <String>[targetLayerName];
    for (final sibling in sameTagAreas) {
      if (sibling.layerId == targetLayerId) continue;
      siblingLayerNames.add(await _resolveAreaLayerName(sibling.layerId));
      if (!isar.isOpen) return null;
    }
    final resolvedMs = await _resolveMonotonicTimestampMs(
      mapName: map?.name.trim() ?? '',
      strictlyAfterMs: [
        ...extraStrictlyAfterMs,
        if (existingTag != null) existingTag.updatedAt.millisecondsSinceEpoch,
        for (final sibling in sameTagAreas)
          sibling.updatedAt.millisecondsSinceEpoch,
      ],
      entityTypes: const [
        LanSyncEntityTombstoneType.tag,
        LanSyncEntityTombstoneType.area,
      ],
      entityKeys: existingUuid.isEmpty
          ? const <String>[]
          : [
              existingUuid,
              for (final siblingLayerName in siblingLayerNames)
                buildAreaTombstoneKey(
                  tagUuid: existingUuid,
                  layerName: siblingLayerName,
                ),
            ],
    );
    if (!isar.isOpen) return null;
    return DateTime.fromMillisecondsSinceEpoch(resolvedMs);
  }

  Future<void> _recordLeftLayerAreaTombstones({
    required int mapId,
    required String mapName,
    required String effectiveUuid,
    required String tagName,
    required bool wasSystem,
    required Iterable<int?> leftLayerIds,
    required Set<String> activeLayerNamesLower,
    required Set<String> coveredAreaKeys,
    required int maxDeletedAreaUpdatedAtMs,
  }) async {
    final leftLayerNames = <String>[];
    final areaTargetKeys = <String>[];
    for (final layerId in leftLayerIds) {
      final layerName = await _resolveAreaLayerName(layerId);
      if (!isar.isOpen) break;
      // 全局区域迁移到同名 Default 楼层时，目标层仍活跃，不应记录离开墓碑。
      if (activeLayerNamesLower.contains(layerName.trim().toLowerCase())) {
        continue;
      }
      leftLayerNames.add(layerName);
      if (wasSystem && effectiveUuid.isNotEmpty) {
        await SystemTagEnsurer(isar).markDeletedBuiltinAreaKey(
          mapId,
          effectiveUuid,
          layerName,
        );
      }
      if (effectiveUuid.isNotEmpty && mapName.isNotEmpty) {
        final key = buildAreaTombstoneKey(
          tagUuid: effectiveUuid,
          layerName: layerName,
        );
        if (!coveredAreaKeys.contains(key)) {
          areaTargetKeys.add(key);
        }
      }
    }
    if (!isar.isOpen ||
        effectiveUuid.isEmpty ||
        mapName.isEmpty ||
        areaTargetKeys.isEmpty) {
      return;
    }
    final deletedAt = await _resolveMonotonicTimestampMs(
      mapName: mapName,
      strictlyAfterMs: [
        if (maxDeletedAreaUpdatedAtMs > 0) maxDeletedAreaUpdatedAtMs,
      ],
      entityTypes: const [LanSyncEntityTombstoneType.area],
      entityKeys: areaTargetKeys,
    );
    final tombstones = <LanSyncEntityTombstoneEntry>[];
    final handledAreaKeys = <String>{...coveredAreaKeys};
    for (final layerName in leftLayerNames) {
      final entry = buildAreaTombstoneEntry(
        tagUuid: effectiveUuid,
        tagName: tagName,
        mapName: mapName,
        layerName: layerName,
        deletedAtMs: deletedAt,
      );
      if (handledAreaKeys.add(entry.entityKey)) {
        tombstones.add(entry);
      }
    }
    await _upsertTombstonesSafely(tombstones);
  }

  Future<Map<String, int>> _loadTombstoneMaxMsByKeySafely({
    required String mapName,
    required Iterable<String> entityTypes,
    Iterable<String>? entityKeys,
  }) async {
    if (mapName.trim().isEmpty) return const <String, int>{};
    try {
      return await LanSyncLocalStore().loadEntityTombstoneMaxMsByKey(
        entityTypes: entityTypes,
        entityKeys: entityKeys,
        mapName: mapName,
      );
    } catch (_) {
      return const <String, int>{};
    }
  }

  Future<void> ensureAreaTagNameUnique({
    required int mapId,
    required String name,
    int dimension = TagDimension.area,
    int? excludingTagId,
  }) async {
    if (!isar.isOpen) return;
    await runIsarGuarded(
      isar,
      () => ensureUniqueDimensionTagName(
        isar,
        mapId: mapId,
        dimension: dimension,
        name: name,
        excludingTagId: excludingTagId,
        emptyErrorMessage: '区域名称不能为空',
      ),
      onClosed: () {},
    );
  }

  Future<List<MapArea>> getAreas(int mapId) {
    return runIsarGuarded(
      isar,
      () => isar.mapAreas.filter().mapIdEqualTo(mapId).findAll(),
      onClosed: () => <MapArea>[],
    );
  }

  Future<
      ({
        Tag liveTag,
        bool createdFallbackTag,
        _AreaTagSyncTxnResult demotion,
      })> _upsertOrDemoteTagInTxn({
    required int tagId,
    required int mapId,
    required String trimmedName,
    required int colorValue,
    required DateTime now,
    required List<MapArea> allTagAreas,
  }) async {
    final affectedLayerIds = allTagAreas.map((a) => a.layerId).toSet();
    var maxAffectedAreaUpdatedAtMs = 0;
    for (final affected in allTagAreas) {
      final ms = affected.updatedAt.millisecondsSinceEpoch;
      if (ms > maxAffectedAreaUpdatedAtMs) {
        maxAffectedAreaUpdatedAtMs = ms;
      }
    }

    String? oldSystemUuid;
    int? tagMapId;
    var oldTagName = '';
    var oldDimension = TagDimension.area;
    var oldColorValue = colorValue;
    var oldTagUpdatedAtMs = 0;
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
        oldTagUpdatedAtMs = tag.updatedAt.millisecondsSinceEpoch;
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
    return (
      liveTag: tag,
      createdFallbackTag: createdFallbackTag,
      demotion: _AreaTagSyncTxnResult(
        effectiveTagId: tag.id,
        tagMapId: tagMapId,
        oldSystemUuid: oldSystemUuid,
        oldTagName: oldTagName,
        oldDimension: oldDimension,
        oldColorValue: oldColorValue,
        oldTagUpdatedAtMs: oldTagUpdatedAtMs,
        maxAffectedAreaUpdatedAtMs: maxAffectedAreaUpdatedAtMs,
        affectedLayerIds: affectedLayerIds,
      ),
    );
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
    final sameTagAreas =
        await isar.mapAreas.filter().tagIdEqualTo(tagId).findAll();
    final synced = await _upsertOrDemoteTagInTxn(
      tagId: tagId,
      mapId: mapId,
      trimmedName: trimmedName,
      colorValue: colorValue,
      now: now,
      allTagAreas: sameTagAreas,
    );
    final siblingsToUpdate = _collectModifiedSiblingAreas(
      sameTagAreas,
      effectiveTagId: synced.liveTag.id,
      createdFallbackTag: synced.createdFallbackTag,
      trimmedName: trimmedName,
      colorValue: colorValue,
      now: now,
      excludingAreaId: excludingAreaId,
    );
    if (siblingsToUpdate.isNotEmpty) {
      await isar.mapAreas.putAll(siblingsToUpdate);
    }
    return synced.demotion;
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

    final ensurer = SystemTagEnsurer(isar);
    await ensurer.markDeletedSystemTagUuid(tagMapId, oldSystemUuid);

    final layerNames = <String>[];
    final targetKeys = <String>[oldSystemUuid];
    for (final affectedLayerId in demotion.affectedLayerIds) {
      final layerName = await _resolveAreaLayerName(affectedLayerId);
      layerNames.add(layerName);
      targetKeys.add(
        buildAreaTombstoneKey(tagUuid: oldSystemUuid, layerName: layerName),
      );
      await ensurer.markDeletedBuiltinAreaKey(
        tagMapId,
        oldSystemUuid,
        layerName,
      );
    }

    final coveredAreaKeys = <String>{};
    final map = await isar.gameMaps.get(tagMapId);
    final mapName = map?.name.trim() ?? '';
    if (mapName.isEmpty) return coveredAreaKeys;
    final deletedAt = await _resolveMonotonicTimestampMs(
      mapName: mapName,
      strictlyAfterMs: [
        if (demotion.oldTagUpdatedAtMs > 0) demotion.oldTagUpdatedAtMs,
        if (demotion.maxAffectedAreaUpdatedAtMs > 0)
          demotion.maxAffectedAreaUpdatedAtMs,
      ],
      entityTypes: const [
        LanSyncEntityTombstoneType.tag,
        LanSyncEntityTombstoneType.area,
      ],
      entityKeys: targetKeys,
    );
    final tombstones = <LanSyncEntityTombstoneEntry>[
      buildTagTombstoneEntry(
        tagUuid: oldSystemUuid,
        tagName: demotion.oldTagName,
        mapName: mapName,
        dimension: demotion.oldDimension,
        colorValue: demotion.oldColorValue,
        deleteRelatedAreas: demotion.affectedLayerIds.isNotEmpty,
        deletedAtMs: deletedAt,
      ),
    ];
    for (final layerName in layerNames) {
      final areaEntry = buildAreaTombstoneEntry(
        tagUuid: oldSystemUuid,
        tagName: demotion.oldTagName,
        mapName: mapName,
        layerName: layerName,
        deletedAtMs: deletedAt,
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
    MapArea fallbackArea() => _buildUnpersistedArea(
          name: trimmedName,
          colorValue: colorValue,
          strokes: strokes,
          mapId: mapId,
          layerId: layerId,
          existingTagId: existingTagId,
        );
    return _runSerializedMapAction(
      mapId,
      () async {
        if (!isar.isOpen) return fallbackArea();
        final existingTag =
            existingTagId != null ? await isar.tags.get(existingTagId) : null;
        if (!isar.isOpen) return fallbackArea();
        await ensureAreaTagNameUnique(
          mapId: mapId,
          name: trimmedName,
          dimension: existingTag?.dimension ?? TagDimension.area,
          excludingTagId: existingTag?.id,
        );
        if (!isar.isOpen) return fallbackArea();

        DateTime now;
        if (existingTag != null) {
          final layerName = await _resolveAreaLayerName(layerId);
          if (!isar.isOpen) return fallbackArea();
          final resolved = await _resolveTagAreaMonotonicDateTime(
            mapId: mapId,
            existingTag: existingTag,
            targetLayerId: layerId,
            targetLayerName: layerName,
          );
          if (resolved == null) return fallbackArea();
          now = resolved;
        } else {
          now = await LanSyncLocalStore.resolveMonotonicDateTime(mapName: '');
        }
        if (!isar.isOpen) return fallbackArea();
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
              await _touchGrenadesInTxn(
                await _loadTagLinkedGrenadeIdsInTxn(resolvedTagId),
                now,
              );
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
          layerIds: [layerId],
          updatedAtMs: area.updatedAt.millisecondsSinceEpoch,
        );
        return area;
      },
      onClosed: fallbackArea,
    );
  }

  /// 原子创建覆盖多个楼层的自定义区域及其关联标签。
  Future<List<MapArea>> createMultiLayerAreas({
    required String name,
    required int colorValue,
    required int mapId,
    required List<({int layerId, String strokes})> layers,
  }) async {
    if (layers.isEmpty) return <MapArea>[];
    final trimmedName = name.trim();
    return _runSerializedMapAction(
      mapId,
      () async {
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
      },
      onClosed: () => <MapArea>[],
    );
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
    final trimmedName = name.trim();
    return _runSerializedMapAction(
      mapId,
      () async {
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

        final existingUuid =
            existingTag == null ? '' : normalizeTagUuid(existingTag.tagUuid);
        final map = await isar.gameMaps.get(mapId);
        if (!isar.isOpen) return null;
        final mapName = map?.name.trim() ?? '';
        final layerNameById = <int, String>{};
        final activeLayerKeys = <String>[];
        for (final entry in activeLayers) {
          final layerName = await _resolveAreaLayerName(entry.layerId);
          if (!isar.isOpen) return null;
          layerNameById[entry.layerId] = layerName;
          if (existingUuid.isNotEmpty) {
            activeLayerKeys.add(
              buildAreaTombstoneKey(
                tagUuid: existingUuid,
                layerName: layerName,
              ),
            );
          }
        }
        final maxMsByKey = existingUuid.isEmpty
            ? const <String, int>{}
            : await _loadTombstoneMaxMsByKeySafely(
                mapName: mapName,
                entityTypes: const [
                  LanSyncEntityTombstoneType.tag,
                  LanSyncEntityTombstoneType.area,
                ],
                entityKeys: [existingUuid, ...activeLayerKeys],
              );
        if (!isar.isOpen) return null;
        final preExistingAreas =
            await isar.mapAreas.filter().tagIdEqualTo(tagId).findAll();
        if (!isar.isOpen) return null;
        final now = resolveMonotonicTimestamp(
          strictlyAfterMs: [
            existingTag?.updatedAt.millisecondsSinceEpoch,
            for (final existing in preExistingAreas)
              existing.updatedAt.millisecondsSinceEpoch,
            ...maxMsByKey.values,
          ],
        );
        var committed = false;
        var savedCount = 0;
        var deletedCount = 0;
        var effectiveTagIsSystem = false;
        var effectiveTagUuid = '';
        var effectiveTagName = trimmedName;
        late _AreaTagSyncTxnResult demotion;
        var hadGlobalAreas = false;
        var maxDeletedAreaUpdatedAtMs = 0;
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
            list.sort(compareMapAreasByRecency);
          }
          remainingGlobals.sort(compareMapAreasByRecency);

          hadGlobalAreas = remainingGlobals.isNotEmpty;
          final synced = await _upsertOrDemoteTagInTxn(
            tagId: tagId,
            mapId: mapId,
            trimmedName: trimmedName,
            colorValue: colorValue,
            now: now,
            allTagAreas: allTagAreas,
          );
          final liveTag = synced.liveTag;
          final createdFallbackTag = synced.createdFallbackTag;
          final effectiveTagId = liveTag.id;
          effectiveTagIsSystem = liveTag.isSystem;
          effectiveTagUuid = liveTag.tagUuid;
          effectiveTagName = liveTag.name;
          demotion = synced.demotion;

          final deleteAreaIds = <int>[];
          for (final layerId in emptyLayerIds) {
            final existingList = groupedByLayer.remove(layerId);
            if (existingList != null && existingList.isNotEmpty) {
              deletedLayerIds.add(layerId);
              deletedCount++;
              for (final existing in existingList) {
                final ms = existing.updatedAt.millisecondsSinceEpoch;
                if (ms > maxDeletedAreaUpdatedAtMs) {
                  maxDeletedAreaUpdatedAtMs = ms;
                }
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
            final layerName = layerNameById[entry.layerId] ?? '';
            final areaCompositeKey = existingUuid.isEmpty ||
                    layerName.trim().isEmpty
                ? ''
                : '${LanSyncEntityTombstoneType.area}::${buildAreaTombstoneKey(tagUuid: existingUuid, layerName: layerName)}';
            final staleAreaMs =
                areaCompositeKey.isEmpty ? null : maxMsByKey[areaCompositeKey];
            if (changed) {
              _applyAreaMutation(
                primary,
                tagId: effectiveTagId,
                name: trimmedName,
                colorValue: colorValue,
                strokes: entry.strokes,
                layerId: entry.layerId,
                updatedAt: now,
              );
              areasToPut.add(primary);
              savedCount++;
            } else if (staleAreaMs != null &&
                primary.updatedAt.millisecondsSinceEpoch <= staleAreaMs) {
              primary.updatedAt = now;
              areasToPut.add(primary);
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
            final oldMs = migrated.updatedAt.millisecondsSinceEpoch;
            if (oldMs > maxDeletedAreaUpdatedAtMs) {
              maxDeletedAreaUpdatedAtMs = oldMs;
            }
            _applyAreaMutation(
              migrated,
              tagId: effectiveTagId,
              name: trimmedName,
              colorValue: colorValue,
              strokes: entry.strokes,
              layerId: entry.layerId,
              updatedAt: now,
            );
            areasToPut.add(migrated);
            resultAreasByLayerId[entry.layerId] = [migrated];
            savedCount++;
          }

          for (final leftover in remainingGlobals) {
            final ms = leftover.updatedAt.millisecondsSinceEpoch;
            if (ms > maxDeletedAreaUpdatedAtMs) {
              maxDeletedAreaUpdatedAtMs = ms;
            }
            deleteAreaIds.add(leftover.id);
          }
          areasToPut.addAll(
            _collectModifiedSiblingAreas(
              otherMapTagAreas,
              effectiveTagId: effectiveTagId,
              createdFallbackTag: createdFallbackTag,
              trimmedName: trimmedName,
              colorValue: colorValue,
              now: now,
            ),
          );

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
            touchedGrenadeIds
                .addAll(await _loadTagLinkedGrenadeIdsInTxn(effectiveTagId));
          }
          await _touchGrenadesInTxn(touchedGrenadeIds, now);
          committed = true;
        });
        if (!committed || !isar.isOpen) return null;

        MultiLayerAreaSaveResult buildResult() => MultiLayerAreaSaveResult(
              tagId: demotion.effectiveTagId,
              areasByLayerId: resultAreasByLayerId,
              savedCount: savedCount,
              deletedCount: deletedCount,
            );
        final coveredAreaKeys = await _handleDemotedSystemTagIfNeeded(demotion);
        if (!isar.isOpen) return buildResult();

        final leftLayerIds = <int?>[
          ...deletedLayerIds,
          if (hadGlobalAreas) null,
        ];
        if (leftLayerIds.isNotEmpty) {
          final latestMap =
              mapName.isNotEmpty ? map : await isar.gameMaps.get(mapId);
          if (!isar.isOpen) return buildResult();
          await _recordLeftLayerAreaTombstones(
            mapId: mapId,
            mapName: latestMap?.name.trim() ?? '',
            effectiveUuid:
                normalizeTagUuid(demotion.oldSystemUuid ?? effectiveTagUuid),
            tagName: demotion.oldSystemUuid != null
                ? demotion.oldTagName
                : effectiveTagName,
            wasSystem: demotion.oldSystemUuid != null || effectiveTagIsSystem,
            leftLayerIds: leftLayerIds,
            activeLayerNamesLower: {
              for (final name in layerNameById.values)
                if (name.trim().isNotEmpty) name.trim().toLowerCase(),
            },
            coveredAreaKeys: coveredAreaKeys,
            maxDeletedAreaUpdatedAtMs: maxDeletedAreaUpdatedAtMs,
          );
        }

        if (!isar.isOpen || activeLayers.isEmpty) return buildResult();
        await _clearRestoredAreaTombstonesAndBlacklist(
          mapId: mapId,
          tagId: demotion.effectiveTagId,
          layerIds: activeLayers.map((e) => e.layerId),
          updatedAtMs: now.millisecondsSinceEpoch,
        );

        return buildResult();
      },
      onClosed: () => null,
    );
  }

  Future<void> _clearRestoredAreaTombstonesAndBlacklist({
    required int mapId,
    required int tagId,
    required Iterable<int?> layerIds,
    required int updatedAtMs,
  }) async {
    final requestedLayerIds = layerIds.toList(growable: false);
    if (requestedLayerIds.isEmpty) return;
    final nonNullIds =
        requestedLayerIds.whereType<int>().toSet().toList(growable: false);
    final loaded = await Future.wait<Object?>([
      isar.tags.get(tagId),
      isar.gameMaps.get(mapId),
      if (nonNullIds.isNotEmpty) isar.mapLayers.getAll(nonNullIds),
    ]);
    final tag = loaded[0] as Tag?;
    final map = loaded[1] as GameMap?;
    if (tag == null || map == null) return;
    final tagUuid = normalizeTagUuid(tag.tagUuid);
    if (tagUuid.isEmpty) return;

    final layerById = <int, MapLayer>{};
    if (nonNullIds.isNotEmpty) {
      for (final layer
          in (loaded[2]! as List<MapLayer?>).whereType<MapLayer>()) {
        layerById[layer.id] = layer;
      }
    }
    final layerNames = <String>{};
    for (final layerId in requestedLayerIds) {
      if (layerId == null) {
        layerNames.add('Default');
      } else {
        final layer = layerById[layerId];
        if (layer != null && layer.name.trim().isNotEmpty) {
          layerNames.add(layer.name.trim());
        }
      }
    }
    if (layerNames.isEmpty) return;

    final mapName = map.name.trim();
    if (mapName.isNotEmpty) {
      try {
        await LanSyncLocalStore().removeStaleEntityTombstones([
          (
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: tagUuid,
            mapName: mapName,
            updatedAtMs: updatedAtMs,
          ),
          for (final layerName in layerNames)
            (
              entityType: LanSyncEntityTombstoneType.area,
              entityKey:
                  buildAreaTombstoneKey(tagUuid: tagUuid, layerName: layerName),
              mapName: mapName,
              updatedAtMs: updatedAtMs,
            ),
        ]);
      } catch (_) {}
    }

    if (tag.isSystem) {
      try {
        await SystemTagEnsurer(isar).clearDeletedBuiltinAreaKeys(
          map.id,
          [
            for (final layerName in layerNames)
              (tagUuid: tagUuid, layerName: layerName),
          ],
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
      final gLayerId = await _resolveGrenadeLayerId(grenade);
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
  Future<void> deleteArea(MapArea area, {bool deleteTag = true}) {
    return _runSerializedMapAction(
      area.mapId,
      () async {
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
        var areaUpdatedAtMs = liveArea.updatedAt.millisecondsSinceEpoch;
        final tagUpdatedAtMs = tag?.updatedAt.millisecondsSinceEpoch ?? 0;

        var deletedTag = false;
        var hasRemainingOnSameLayer = false;
        var committed = false;
        await isar.writeTxn(() async {
          final currentArea = await isar.mapAreas.get(liveArea.id);
          if (currentArea == null) return;
          if (currentArea.updatedAt.millisecondsSinceEpoch > areaUpdatedAtMs) {
            areaUpdatedAtMs = currentArea.updatedAt.millisecondsSinceEpoch;
          }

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
            removedLayerGrenadeIds.addAll(
              await _loadTagLinkedGrenadeIdsInTxn(currentArea.tagId),
            );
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

        if (tagUuid.isNotEmpty &&
            mapName.isNotEmpty &&
            (!hasRemainingOnSameLayer || deletedTag)) {
          final areaKey = buildAreaTombstoneKey(
            tagUuid: tagUuid,
            layerName: layerName,
          );
          final deletedAt = await _resolveMonotonicTimestampMs(
            mapName: mapName,
            strictlyAfterMs: [
              areaUpdatedAtMs,
              if (deletedTag && tagUpdatedAtMs > 0) tagUpdatedAtMs,
            ],
            entityTypes: [
              if (!hasRemainingOnSameLayer) LanSyncEntityTombstoneType.area,
              if (deletedTag) LanSyncEntityTombstoneType.tag,
            ],
            entityKeys: [
              if (!hasRemainingOnSameLayer) areaKey,
              if (deletedTag) tagUuid,
            ],
          );
          if (!hasRemainingOnSameLayer) {
            tombstones.add(
              buildAreaTombstoneEntry(
                tagUuid: tagUuid,
                tagName: tag?.name ?? liveArea.name,
                mapName: mapName,
                layerName: layerName,
                deletedAtMs: deletedAt,
              ),
            );
          }
          if (deletedTag) {
            tombstones.add(
              buildTagTombstoneEntry(
                tagUuid: tagUuid,
                tagName: tag?.name ?? liveArea.name,
                mapName: mapName,
                dimension: tag?.dimension ?? TagDimension.area,
                colorValue: tag?.colorValue ?? liveArea.colorValue,
                deleteRelatedAreas: true,
                deletedAtMs: deletedAt,
              ),
            );
          }
        }

        if (tombstones.isNotEmpty && isar.isOpen) {
          await _upsertTombstonesSafely(tombstones);
        }
      },
      onClosed: () {},
    );
  }

  Future<void> updateArea({
    required MapArea area,
    required String name,
    required int colorValue,
    required String strokes,
    int? layerId,
  }) {
    final trimmedName = name.trim();
    return _runSerializedMapAction(
      area.mapId,
      () async {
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

        final targetLayerName = await _resolveAreaLayerName(layerId);
        if (!isar.isOpen) return;
        final now = await _resolveTagAreaMonotonicDateTime(
          mapId: preCheckArea.mapId,
          existingTag: existingTag,
          targetLayerId: layerId,
          targetLayerName: targetLayerName,
          extraStrictlyAfterMs: [
            preCheckArea.updatedAt.millisecondsSinceEpoch,
          ],
        );
        if (now == null) return;
        var oldLayerId = preCheckArea.layerId;
        var oldAreaUpdatedAtMs = preCheckArea.updatedAt.millisecondsSinceEpoch;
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
          if (liveArea.updatedAt.millisecondsSinceEpoch > oldAreaUpdatedAtMs) {
            oldAreaUpdatedAtMs = liveArea.updatedAt.millisecondsSinceEpoch;
          }
          demotion = await _updateExistingTagAndSyncAreasInTxn(
            tagId: liveArea.tagId,
            mapId: liveArea.mapId,
            name: trimmedName,
            colorValue: colorValue,
            now: now,
            excludingAreaId: liveArea.id,
          );

          _applyAreaMutation(
            liveArea,
            tagId: demotion.effectiveTagId,
            name: trimmedName,
            colorValue: colorValue,
            strokes: strokes,
            layerId: layerId,
            updatedAt: now,
          );
          await isar.mapAreas.put(liveArea);

          final grenadeIdsToTouch = <int>{};
          if (demotion.oldSystemUuid != null) {
            grenadeIdsToTouch.addAll(
              await _loadTagLinkedGrenadeIdsInTxn(demotion.effectiveTagId),
            );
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
            final map = await isar.gameMaps.get(savedMapId);
            if (!isar.isOpen) return;
            await _recordLeftLayerAreaTombstones(
              mapId: savedMapId,
              mapName: map?.name.trim() ?? '',
              effectiveUuid:
                  normalizeTagUuid(demotion.oldSystemUuid ?? tag.tagUuid),
              tagName: demotion.oldSystemUuid != null
                  ? demotion.oldTagName
                  : tag.name,
              wasSystem: demotion.oldSystemUuid != null || tag.isSystem,
              leftLayerIds: [oldLayerId],
              activeLayerNamesLower: {targetLayerName.trim().toLowerCase()},
              coveredAreaKeys: coveredAreaKeys,
              maxDeletedAreaUpdatedAtMs: oldAreaUpdatedAtMs,
            );
          }
        }
        if (!isar.isOpen) return;
        await _clearRestoredAreaTombstonesAndBlacklist(
          mapId: savedMapId,
          tagId: savedTagId,
          layerIds: [layerId],
          updatedAtMs: savedUpdatedAt.millisecondsSinceEpoch,
        );
      },
      onClosed: () {},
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
  }) {
    return runIsarGuarded(
      isar,
      () async {
        final effectiveLayerId =
            layerId ?? await _resolveGrenadeLayerId(grenade);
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
        final matchedAreaTagIds = areas
            .map((a) => a.tagId)
            .where(aliveMatchedTagIds.contains)
            .toSet();
        final allAreaTagIds = scopedAreaTagIds ??
            (syncExistingAreaTags
                ? await _getAreaTagIds(mapId)
                : const <int>{});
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
      },
      onClosed: () {},
    );
  }

  Future<AutoTagSummary> autoTagAllGrenades(
    int mapId, {
    bool useImpactPoint = false,
  }) {
    const emptySummary = AutoTagSummary(
      processedGrenades: 0,
      matchedGrenades: 0,
      addedLinks: 0,
      removedLinks: 0,
      areaMatches: {},
    );
    return _runSerializedMapAction(
      mapId,
      () async {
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
        final loadedGrenades = await _loadGrenadesByLayers(map.layers);
        if (loadedGrenades == null || !isar.isOpen) return emptySummary;
        final allGrenades = loadedGrenades.allGrenades;
        final grenadesByLayer = loadedGrenades.grenadesByLayer;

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
      },
      onClosed: () => emptySummary,
    );
  }

  Future<_ScopedAreaContext?> _buildScopedAreaContext(
    MapArea area, {
    int? previewLayerId,
  }) {
    return runIsarGuarded(
      isar,
      () async {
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
          final loadedGrenades = await _loadGrenadesByLayers(layers);
          if (loadedGrenades == null) return null;
          grenades.addAll(loadedGrenades.allGrenades);
          for (final entry in loadedGrenades.grenadesByLayer.entries) {
            for (final g in entry.value) {
              grenadeLayerIdById[g.id] = entry.key;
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
      },
      onClosed: () => null,
    );
  }

  /// 评估区域在当前作用域（含兄弟区域）内的命中和已打标状态。
  Future<AreaScopePreviewData> evaluateAreaScope(
    MapArea area, {
    int? previewLayerId,
  }) {
    const emptyPreview = AreaScopePreviewData(
      liveArea: null,
      previewLayer: null,
      grenades: <Grenade>[],
      inAreaThrowIds: <int>{},
      inAreaImpactIds: <int>{},
      existingTagGrenadeIds: <int>{},
      previewLayerStrokeGroups: <List<AreaStrokeData>>[],
    );
    return runIsarGuarded(
      isar,
      () async {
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
      },
      onClosed: () => emptyPreview,
    );
  }

  Future<AreaTagSyncSummary> syncAreaTag(
    MapArea area, {
    bool useImpactPoint = false,
  }) {
    const emptySummary = AreaTagSyncSummary(
      processedGrenades: 0,
      matchedGrenades: 0,
      addedLinks: 0,
      removedLinks: 0,
    );
    return _runSerializedMapAction(
      area.mapId,
      () async {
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
      },
      onClosed: () => emptySummary,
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

  Future<
      ({
        List<Grenade> allGrenades,
        Map<int, List<Grenade>> grenadesByLayer
      })?> _loadGrenadesByLayers(Iterable<MapLayer> layers) async {
    final allGrenades = <Grenade>[];
    final grenadesByLayer = <int, List<Grenade>>{};
    for (final layer in layers) {
      if (!isar.isOpen) return null;
      final layerGrenades = await isar.grenades
          .filter()
          .layer((q) => q.idEqualTo(layer.id))
          .findAll();
      grenadesByLayer[layer.id] = layerGrenades;
      allGrenades.addAll(layerGrenades);
    }
    return (allGrenades: allGrenades, grenadesByLayer: grenadesByLayer);
  }

  Future<Set<int>> _loadExistingTagIds(Iterable<int> tagIds) async {
    final ids = tagIds.toSet().toList(growable: false);
    if (ids.isEmpty) return const <int>{};
    final tags = await isar.tags.getAll(ids);
    return tags.whereType<Tag>().map((t) => t.id).toSet();
  }

  Future<int?> _resolveGrenadeLayerId(Grenade grenade) async {
    if (!grenade.layer.isLoaded) {
      await grenade.layer.load();
    }
    return grenade.layer.value?.id;
  }

  Future<Set<int>> _getAreaTagIds(int mapId) async {
    final areas = await getAreas(mapId);
    return areas.map((a) => a.tagId).toSet();
  }
}
