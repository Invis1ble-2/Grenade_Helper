import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:isar_community/isar.dart';

import '../../data/builtin_area_region_presets.dart';
import '../../data/map_area_presets.dart';
import '../../models.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../tag_uuid_service.dart';
import 'system_tag_ensurer.dart';
import 'tag_preset_resolver.dart';
import 'tag_sync_models.dart';

class BuiltinAreaImporter {
  final Isar isar;

  const BuiltinAreaImporter(this.isar);

  /// 为所有地图补齐内置区域标签与区域几何数据；[forceOverwrite] 为 true 时重置预设并清除删除记录。
  Future<DefaultAreaTagReimportSummary> initializeForAllMaps({
    bool forceOverwrite = false,
  }) async {
    final maps = await isar.gameMaps.where().findAll();
    if (maps.isEmpty) {
      return const DefaultAreaTagReimportSummary(
        processedMaps: 0,
        mapsWithPresets: 0,
        addedTags: 0,
        updatedTags: 0,
        mapsWithAreaData: 0,
        addedAreas: 0,
        updatedAreas: 0,
        removedDuplicateAreas: 0,
        addedTagDetails: <AreaTagSyncDetail>[],
        updatedTagDetails: <AreaTagSyncDetail>[],
      );
    }

    int mapsWithPresets = 0;
    int addedTags = 0;
    int updatedTags = 0;
    int mapsWithAreaData = 0;
    int addedAreas = 0;
    int updatedAreas = 0;
    int removedDuplicateAreas = 0;
    final addedTagDetails = <AreaTagSyncDetail>[];
    final updatedTagDetails = <AreaTagSyncDetail>[];

    for (final map in maps) {
      final result = await SystemTagEnsurer.runSerializedForMap(
        isar,
        map.id,
        () => _initializeForSingleMap(map, forceOverwrite: forceOverwrite),
      );
      if (result == null) continue;
      if (result.hasPresets) mapsWithPresets++;
      if (result.hasAreaData) mapsWithAreaData++;
      addedTags += result.addedTags;
      updatedTags += result.updatedTags;
      addedAreas += result.addedAreas;
      updatedAreas += result.updatedAreas;
      removedDuplicateAreas += result.removedDuplicateAreas;
      addedTagDetails.addAll(result.addedTagDetails);
      updatedTagDetails.addAll(result.updatedTagDetails);
    }

    return DefaultAreaTagReimportSummary(
      processedMaps: maps.length,
      mapsWithPresets: mapsWithPresets,
      addedTags: addedTags,
      updatedTags: updatedTags,
      mapsWithAreaData: mapsWithAreaData,
      addedAreas: addedAreas,
      updatedAreas: updatedAreas,
      removedDuplicateAreas: removedDuplicateAreas,
      addedTagDetails: addedTagDetails,
      updatedTagDetails: updatedTagDetails,
    );
  }

  Future<_SingleMapBuiltinInitResult?> _initializeForSingleMap(
    GameMap map, {
    required bool forceOverwrite,
  }) async {
    final systemEnsurer = SystemTagEnsurer(isar);
    final areaColor = dimensionColors[TagDimension.area] ?? 0xFF4CAF50;
    final presetNames =
        resolveMapPreset(map, mapAreaPresets) ?? const <String>[];
    final builtinAreaData = resolveMapPreset(map, builtinAreaRegionPresets) ??
        const <String, List<BuiltinAreaPreset>>{};

    final requiredNames = <String>[];
    final seenNormalizedNames = <String>{};
    void addRequiredName(String rawName) {
      final trimmed = rawName.trim();
      if (trimmed.isEmpty) return;
      if (seenNormalizedNames.add(normalizeTagName(trimmed))) {
        requiredNames.add(trimmed);
      }
    }

    for (final name in presetNames) {
      addRequiredName(name);
    }
    for (final list in builtinAreaData.values) {
      for (final preset in list) {
        addRequiredName(preset.name);
      }
    }
    if (requiredNames.isEmpty) return null;

    final presetColorByName = <String, int>{};
    for (final list in builtinAreaData.values) {
      for (final preset in list) {
        final key = normalizeTagName(preset.name);
        if (key.isNotEmpty) {
          presetColorByName.putIfAbsent(key, () => preset.colorValue);
        }
      }
    }

    final expectedUuidByName = <String, String>{
      for (final name in requiredNames)
        name: TagUuidService.buildSystemTagUuid(
          mapName: map.name,
          mapIconPath: map.iconPath,
          dimension: TagDimension.area,
          tagName: name,
        ),
    };
    final allMapTags = await SystemTagEnsurer.runIsarInRootZone(
      () => isar.tags.filter().mapIdEqualTo(map.id).findAll(),
    );
    final existingAreaTags = allMapTags
        .where((tag) => tag.dimension == TagDimension.area)
        .toList();
    final customAreaNames = existingAreaTags
        .where((tag) => !tag.isSystem)
        .map((tag) => normalizeTagName(tag.name))
        .toSet();
    final restoredTagUuids = <String>{};
    final uuidsToClear = forceOverwrite
        ? expectedUuidByName.entries
            .where((e) => !customAreaNames.contains(normalizeTagName(e.key)))
            .map((e) => normalizeTagUuid(e.value))
            .toList(growable: false)
        : const <String>[];
    if (forceOverwrite) {
      restoredTagUuids.addAll(uuidsToClear);
    }
    final deletedSystemTagUuids = forceOverwrite
        ? const <String>{}
        : await systemEnsurer.loadDeletedSystemTagUuids(map.id);

    final maxOrderTag = await isar.tags
        .filter()
        .mapIdEqualTo(map.id)
        .sortBySortOrderDesc()
        .findFirst();
    int nextOrder = (maxOrderTag?.sortOrder ?? 0) + 1;

    final toCreate = <({Tag tag, AreaTagSyncDetail detail})>[];
    final toUpdate = <({Tag tag, AreaTagSyncDetail detail})>[];
    final colorResetExpectedByTagId = <int, int>{};

    for (final name in requiredNames) {
      final expectedUuid = expectedUuidByName[name]!;
      final normalizedExpectedUuid = normalizeTagUuid(expectedUuid);
      final expectedColor =
          presetColorByName[normalizeTagName(name)] ?? areaColor;
      final existing = _matchExistingAreaTag(
        existingAreaTags,
        name: name,
        expectedUuid: expectedUuid,
      );
      if (existing == null) {
        if (!forceOverwrite &&
            deletedSystemTagUuids.contains(normalizedExpectedUuid)) {
          continue;
        }
        final uuidOccupied = allMapTags.any(
          (tag) => normalizeTagUuid(tag.tagUuid) == normalizedExpectedUuid,
        );
        if (uuidOccupied) {
          continue;
        }
        final created = Tag(
          tagUuid: expectedUuid,
          name: name,
          colorValue: expectedColor,
          dimension: TagDimension.area,
          isSystem: true,
          sortOrder: nextOrder++,
          mapId: map.id,
        );
        allMapTags.add(created);
        existingAreaTags.add(created);
        restoredTagUuids.add(normalizeTagUuid(created.tagUuid));
        toCreate.add((
          tag: created,
          detail: AreaTagSyncDetail(
            mapId: map.id,
            mapName: map.name,
            tagId: null,
            tagName: name,
            oldTagUuid: '',
            newTagUuid: created.tagUuid,
            oldColorValue: 0,
            newColorValue: created.colorValue,
          ),
        ));
        continue;
      }

      if (existing.isSystem) {
        if (forceOverwrite) {
          colorResetExpectedByTagId[existing.id] = expectedColor;
        }
        final uuidOccupiedByOther = allMapTags.any(
          (tag) =>
              tag.id != existing.id &&
              normalizeTagUuid(tag.tagUuid) == normalizedExpectedUuid,
        );
        final shouldResetColor =
            forceOverwrite && existing.colorValue != expectedColor;
        final shouldFixUuid =
            !uuidOccupiedByOther && existing.tagUuid != expectedUuid;
        if (shouldResetColor || shouldFixUuid) {
          final oldTagUuid = existing.tagUuid;
          final oldColorValue = existing.colorValue;
          if (shouldResetColor) {
            existing.colorValue = expectedColor;
          }
          if (shouldFixUuid) {
            existing.tagUuid = expectedUuid;
          }
          existing.updatedAt = DateTime.now();
          toUpdate.add((
            tag: existing,
            detail: AreaTagSyncDetail(
              mapId: map.id,
              mapName: map.name,
              tagId: existing.id,
              tagName: existing.name,
              oldTagUuid: oldTagUuid,
              newTagUuid: existing.tagUuid,
              oldColorValue: oldColorValue,
              newColorValue: existing.colorValue,
            ),
          ));
        }
        restoredTagUuids.add(normalizeTagUuid(existing.tagUuid));
      }
    }

    final addedTagDetails = <AreaTagSyncDetail>[
      for (final entry in toCreate) entry.detail,
    ];
    final updatedTagDetails = <AreaTagSyncDetail>[
      for (final entry in toUpdate) entry.detail,
    ];
    if (toCreate.isNotEmpty || toUpdate.isNotEmpty) {
      final tagsToCreate = [for (final entry in toCreate) entry.tag];
      final tagsToUpdate = [for (final entry in toUpdate) entry.tag];
      await SystemTagEnsurer.runIsarInRootZone(() => isar.writeTxn(() async {
            if (tagsToCreate.isNotEmpty) {
              await isar.tags.putAll(tagsToCreate);
            }
            if (tagsToUpdate.isNotEmpty) {
              final existingTags = await isar.tags.getAll(
                tagsToUpdate.map((t) => t.id).toList(growable: false),
              );
              final liveIds =
                  existingTags.whereType<Tag>().map((t) => t.id).toSet();
              final liveToUpdate = tagsToUpdate
                  .where((t) => liveIds.contains(t.id))
                  .toList(growable: false);
              if (liveToUpdate.isNotEmpty) {
                await isar.tags.putAll(liveToUpdate);
              }
            }
          }));
    }
    final int addedTags = toCreate.length;
    final int updatedTags = toUpdate.length;

    final upsertSummary = await _reimportAreaDataForMap(
      map,
      overwriteExisting: forceOverwrite,
    );
    int addedAreas = upsertSummary.addedAreas;
    int updatedAreas = upsertSummary.updatedAreas;
    final int removedDuplicateAreas = upsertSummary.removedDuplicateAreas;

    if (forceOverwrite && colorResetExpectedByTagId.isNotEmpty) {
      final areasToAlign = <MapArea>[];
      final now = DateTime.now();
      for (final entry in colorResetExpectedByTagId.entries) {
        final linked =
            await isar.mapAreas.filter().tagIdEqualTo(entry.key).findAll();
        for (final area in linked) {
          if (upsertSummary.writtenAreaIds.contains(area.id)) continue;
          if (area.colorValue != entry.value) {
            area.colorValue = entry.value;
            area.updatedAt = now;
            areasToAlign.add(area);
          }
        }
      }
      if (areasToAlign.isNotEmpty) {
        var alignedCount = 0;
        await SystemTagEnsurer.runIsarInRootZone(() => isar.writeTxn(() async {
              final existingAreas = await isar.mapAreas.getAll(
                areasToAlign.map((a) => a.id).toList(growable: false),
              );
              final liveIds =
                  existingAreas.whereType<MapArea>().map((a) => a.id).toSet();
              final liveAreasToAlign = areasToAlign
                  .where((a) => liveIds.contains(a.id))
                  .toList(growable: false);
              if (liveAreasToAlign.isNotEmpty) {
                await isar.mapAreas.putAll(liveAreasToAlign);
                alignedCount = liveAreasToAlign.length;
              }
            }));
        updatedAreas += alignedCount;
      }
    }

    // 所有写入事务提交成功后才清除删除黑名单，避免写库失败时丢失用户删除保护。
    if (forceOverwrite) {
      await systemEnsurer.clearDeletedSystemTagUuids(
        map.id,
        uuidsToClear,
      );
      await systemEnsurer.clearDeletedBuiltinAreaKeysForMap(map.id);
    }

    if (forceOverwrite && map.name.trim().isNotEmpty) {
      final mapName = map.name.trim();
      final tombstoneKeys =
          <({String entityType, String entityKey, String mapName})>[];
      final seenKeys = <String>{};
      void addTombstoneKey(String entityType, String entityKey) {
        final trimmedKey = entityKey.trim();
        if (trimmedKey.isEmpty) return;
        if (seenKeys.add('$entityType::$trimmedKey')) {
          tombstoneKeys.add((
            entityType: entityType,
            entityKey: trimmedKey,
            mapName: mapName,
          ));
        }
      }

      for (final uuid in restoredTagUuids) {
        addTombstoneKey(
          LanSyncEntityTombstoneType.tag,
          normalizeTagUuid(uuid),
        );
      }
      for (final areaKey in upsertSummary.restoredAreaKeys) {
        final uuid = normalizeTagUuid(areaKey.tagUuid);
        final layer = areaKey.layerName.trim().toLowerCase();
        if (uuid.isNotEmpty && layer.isNotEmpty) {
          addTombstoneKey(LanSyncEntityTombstoneType.area, '$uuid|$layer');
        }
      }
      if (tombstoneKeys.isNotEmpty) {
        try {
          await LanSyncLocalStore().removeEntityTombstones(tombstoneKeys);
        } on MissingPluginException catch (_) {}
      }
    }

    return _SingleMapBuiltinInitResult(
      hasPresets: presetNames.isNotEmpty,
      hasAreaData: builtinAreaData.isNotEmpty,
      addedTags: addedTags,
      updatedTags: updatedTags,
      addedAreas: addedAreas,
      updatedAreas: updatedAreas,
      removedDuplicateAreas: removedDuplicateAreas,
      addedTagDetails: addedTagDetails,
      updatedTagDetails: updatedTagDetails,
    );
  }

  Tag? _matchExistingAreaTag(
    List<Tag> existingAreaTags, {
    required String name,
    required String expectedUuid,
  }) {
    final normalizedExpectedUuid = normalizeTagUuid(expectedUuid);
    final uuidMatched = existingAreaTags
        .where(
          (tag) =>
              tag.isSystem &&
              normalizeTagUuid(tag.tagUuid) == normalizedExpectedUuid,
        )
        .cast<Tag?>()
        .firstOrNull;
    if (uuidMatched != null) return uuidMatched;

    final normalizedName = normalizeTagName(name);
    final systemNameMatched = existingAreaTags
        .where(
          (tag) => tag.isSystem && normalizeTagName(tag.name) == normalizedName,
        )
        .cast<Tag?>()
        .firstOrNull;
    if (systemNameMatched != null) return systemNameMatched;

    return existingAreaTags
        .where(
          (tag) =>
              !tag.isSystem && normalizeTagName(tag.name) == normalizedName,
        )
        .cast<Tag?>()
        .firstOrNull;
  }

  Future<void> importMissingAreasForMap(GameMap map) {
    return SystemTagEnsurer.runSerializedForMap(
      isar,
      map.id,
      () => _reimportAreaDataForMap(map, overwriteExisting: false),
    );
  }

  Future<_BuiltinAreaUpsertSummary> _reimportAreaDataForMap(
    GameMap map, {
    required bool overwriteExisting,
  }) async {
    final presetByFloor = resolveMapPreset(map, builtinAreaRegionPresets);
    if (presetByFloor == null || presetByFloor.isEmpty) {
      return const _BuiltinAreaUpsertSummary(
        addedAreas: 0,
        updatedAreas: 0,
        removedDuplicateAreas: 0,
      );
    }

    await SystemTagEnsurer.runIsarInRootZone(() => map.layers.load());
    final layers = map.layers.toList();
    if (layers.isEmpty) {
      return const _BuiltinAreaUpsertSummary(
        addedAreas: 0,
        updatedAreas: 0,
        removedDuplicateAreas: 0,
      );
    }

    final layerByFloorKey = <String, MapLayer>{};
    for (final layer in layers) {
      final fileName = extractPathFileName(layer.assetPath).toLowerCase();
      layerByFloorKey[fileName] = layer;
      layerByFloorKey[stripFileExtension(fileName)] = layer;
    }

    final areaTags = await SystemTagEnsurer.runIsarInRootZone(
      () => isar.tags
          .filter()
          .mapIdEqualTo(map.id)
          .dimensionEqualTo(TagDimension.area)
          .isSystemEqualTo(true)
          .findAll(),
    );
    final tagByUuid = <String, Tag>{};
    final tagByName = <String, Tag>{};
    for (final tag in areaTags) {
      final normalizedUuid = normalizeTagUuid(tag.tagUuid);
      if (normalizedUuid.isNotEmpty) {
        tagByUuid.putIfAbsent(normalizedUuid, () => tag);
      }
      final normalizedName = normalizeTagName(tag.name);
      if (normalizedName.isNotEmpty) {
        tagByName.putIfAbsent(normalizedName, () => tag);
      }
    }
    final expectedUuidByPresetName = <String, String>{};
    final deletedBuiltinAreaKeys = overwriteExisting
        ? const <String>{}
        : await SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(map.id);

    final systemTagIds = areaTags.map((tag) => tag.id).toSet();
    final existingAreas = await SystemTagEnsurer.runIsarInRootZone(
      () => isar.mapAreas.filter().mapIdEqualTo(map.id).findAll(),
    );
    final grouped = <String, List<MapArea>>{};
    final globalAreasByTagId = <int, List<MapArea>>{};
    for (final area in existingAreas) {
      final layerId = area.layerId;
      if (layerId == null) {
        if (systemTagIds.contains(area.tagId)) {
          globalAreasByTagId.putIfAbsent(area.tagId, () => []).add(area);
        }
        continue;
      }
      final key = '${area.tagId}:$layerId';
      grouped.putIfAbsent(key, () => []).add(area);
    }

    final deleteIds = <int>{};
    final toPut = <MapArea>[];
    final restoredAreaKeys = <({String tagUuid, String layerName})>[];

    MapLayer? resolveLayer(String rawFloorKey) {
      final lower = rawFloorKey.toLowerCase();
      return layerByFloorKey[lower] ??
          layerByFloorKey[stripFileExtension(lower)];
    }

    void upsertPresetToLayer(
      BuiltinAreaPreset preset,
      MapLayer layer, {
      required String strokesJson,
    }) {
      final normalizedPresetName = normalizeTagName(preset.name);
      if (normalizedPresetName.isEmpty) return;
      final expectedUuid = expectedUuidByPresetName.putIfAbsent(
        normalizedPresetName,
        () => normalizeTagUuid(
          TagUuidService.buildSystemTagUuid(
            mapName: map.name,
            mapIconPath: map.iconPath,
            dimension: TagDimension.area,
            tagName: preset.name,
          ),
        ),
      );
      // 优先按系统 tagUuid 认领自定义改名标签，未命中再按归一化名称兜底。
      final tag = tagByUuid[expectedUuid] ?? tagByName[normalizedPresetName];
      if (tag == null) return;
      final legacyGlobalAreas =
          globalAreasByTagId[tag.id] ?? const <MapArea>[];
      if (overwriteExisting) {
        restoredAreaKeys.add((
          tagUuid: normalizeTagUuid(tag.tagUuid),
          layerName: layer.name.trim(),
        ));
        for (final legacy in legacyGlobalAreas) {
          deleteIds.add(legacy.id);
        }
      }

      final key = '${tag.id}:${layer.id}';
      final currentList = grouped[key] ?? const <MapArea>[];

      MapArea? newest;
      if (currentList.isNotEmpty) {
        newest = currentList.reduce((a, b) => _isAreaNewer(a, b) ? a : b);
        for (final area in currentList) {
          if (area.id != newest.id) {
            deleteIds.add(area.id);
          }
        }
      }

      if (newest == null) {
        if (!overwriteExisting && legacyGlobalAreas.isNotEmpty) {
          return;
        }
        final deletedAreaKey = SystemTagEnsurer.buildDeletedBuiltinAreaKey(
          tag.tagUuid,
          layer.name,
        );
        if (!overwriteExisting &&
            deletedAreaKey.isNotEmpty &&
            deletedBuiltinAreaKeys.contains(deletedAreaKey)) {
          return;
        }
        toPut.add(MapArea(
          name: preset.name,
          colorValue: preset.colorValue,
          strokes: strokesJson,
          mapId: map.id,
          layerId: layer.id,
          tagId: tag.id,
          createdAt: DateTime.now(),
          updated: DateTime.now(),
        ));
        return;
      }

      if (!overwriteExisting) return;

      final changed = newest.name != preset.name ||
          newest.colorValue != preset.colorValue ||
          newest.strokes != strokesJson ||
          newest.layerId != layer.id ||
          newest.tagId != tag.id;

      if (changed) {
        newest.name = preset.name;
        newest.colorValue = preset.colorValue;
        newest.strokes = strokesJson;
        newest.layerId = layer.id;
        newest.tagId = tag.id;
        newest.updatedAt = DateTime.now();
        toPut.add(newest);
      }
    }

    for (final entry in presetByFloor.entries) {
      final floorKey = entry.key.toLowerCase();
      if (floorKey == '_merged') {
        for (final preset in entry.value) {
          final floorStrokeMap =
              _decodeFloorStrokesMap(preset.floorStrokesJson);
          if (floorStrokeMap.isNotEmpty) {
            for (final strokeEntry in floorStrokeMap.entries) {
              final layer = resolveLayer(strokeEntry.key);
              if (layer == null) continue;
              upsertPresetToLayer(preset, layer,
                  strokesJson: strokeEntry.value);
            }
            continue;
          }

          final presetFloorKey = (preset.floorKey ?? '').toLowerCase();
          final presetStrokes = preset.strokesJson;
          if (presetFloorKey.isEmpty || presetStrokes == null) continue;
          final layer = resolveLayer(presetFloorKey);
          if (layer == null) continue;
          upsertPresetToLayer(preset, layer, strokesJson: presetStrokes);
        }
        continue;
      }

      final layer = resolveLayer(floorKey);
      if (layer == null) continue;
      for (final preset in entry.value) {
        final presetStrokes = preset.strokesJson;
        if (presetStrokes == null) continue;
        upsertPresetToLayer(preset, layer, strokesJson: presetStrokes);
      }
    }

    final toCreate = toPut
        .where((area) => area.id == Isar.autoIncrement)
        .toList(growable: false);
    final toUpdate = toPut
        .where((area) => area.id != Isar.autoIncrement)
        .toList(growable: false);
    final addedAreas = toCreate.length;
    var updatedAreas = 0;
    final writtenAreaIds = <int>{};
    if (toCreate.isNotEmpty || toUpdate.isNotEmpty || deleteIds.isNotEmpty) {
      await SystemTagEnsurer.runIsarInRootZone(() => isar.writeTxn(() async {
            if (toCreate.isNotEmpty) {
              await isar.mapAreas.putAll(toCreate);
              for (final area in toCreate) {
                writtenAreaIds.add(area.id);
              }
            }
            if (toUpdate.isNotEmpty) {
              // 复核待更新区域仍在库中，防止并发删除后复活。
              final existing = await isar.mapAreas.getAll(
                toUpdate.map((area) => area.id).toList(growable: false),
              );
              final liveIds =
                  existing.whereType<MapArea>().map((area) => area.id).toSet();
              final liveToUpdate = toUpdate
                  .where((area) => liveIds.contains(area.id))
                  .toList(growable: false);
              if (liveToUpdate.isNotEmpty) {
                await isar.mapAreas.putAll(liveToUpdate);
                updatedAreas = liveToUpdate.length;
                for (final area in liveToUpdate) {
                  writtenAreaIds.add(area.id);
                }
              }
            }
            if (deleteIds.isNotEmpty) {
              await isar.mapAreas.deleteAll(deleteIds.toList(growable: false));
            }
          }));
    }

    return _BuiltinAreaUpsertSummary(
      addedAreas: addedAreas,
      updatedAreas: updatedAreas,
      removedDuplicateAreas: deleteIds.length,
      writtenAreaIds: writtenAreaIds,
      restoredAreaKeys: restoredAreaKeys,
    );
  }

  bool _isAreaNewer(MapArea a, MapArea b) {
    if (a.updatedAt.isAfter(b.updatedAt)) return true;
    if (a.updatedAt.isBefore(b.updatedAt)) return false;
    if (a.createdAt.isAfter(b.createdAt)) return true;
    if (a.createdAt.isBefore(b.createdAt)) return false;
    return a.id > b.id;
  }

  Map<String, String> _decodeFloorStrokesMap(String? floorStrokesJson) {
    if (floorStrokesJson == null || floorStrokesJson.trim().isEmpty) {
      return const <String, String>{};
    }
    try {
      final decoded = jsonDecode(floorStrokesJson);
      if (decoded is! Map) return const <String, String>{};

      final result = <String, String>{};
      for (final entry in decoded.entries) {
        final key = entry.key;
        if (key is! String || key.trim().isEmpty) continue;
        final value = entry.value;
        result[key] = value is String ? value : jsonEncode(value);
      }
      return result;
    } catch (_) {
      return const <String, String>{};
    }
  }
}

class _SingleMapBuiltinInitResult {
  final bool hasPresets;
  final bool hasAreaData;
  final int addedTags;
  final int updatedTags;
  final int addedAreas;
  final int updatedAreas;
  final int removedDuplicateAreas;
  final List<AreaTagSyncDetail> addedTagDetails;
  final List<AreaTagSyncDetail> updatedTagDetails;

  const _SingleMapBuiltinInitResult({
    required this.hasPresets,
    required this.hasAreaData,
    required this.addedTags,
    required this.updatedTags,
    required this.addedAreas,
    required this.updatedAreas,
    required this.removedDuplicateAreas,
    required this.addedTagDetails,
    required this.updatedTagDetails,
  });
}

class _BuiltinAreaUpsertSummary {
  final int addedAreas;
  final int updatedAreas;
  final int removedDuplicateAreas;
  final Set<int> writtenAreaIds;
  final List<({String tagUuid, String layerName})> restoredAreaKeys;

  const _BuiltinAreaUpsertSummary({
    required this.addedAreas,
    required this.updatedAreas,
    required this.removedDuplicateAreas,
    this.writtenAreaIds = const <int>{},
    this.restoredAreaKeys = const <({String tagUuid, String layerName})>[],
  });
}
