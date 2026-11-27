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

    final systemEnsurer = SystemTagEnsurer(isar);
    final areaColor = dimensionColors[TagDimension.area] ?? 0xFF4CAF50;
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
      final presetNames =
          resolveMapPreset(map, mapAreaPresets) ?? const <String>[];
      final builtinAreaData = resolveMapPreset(map, builtinAreaRegionPresets) ??
          const <String, List<BuiltinAreaPreset>>{};

      final requiredNames = <String>{
        ...presetNames,
        ...builtinAreaData.values.expand((list) => list.map((e) => e.name)),
      };
      if (requiredNames.isEmpty) continue;

      final presetColorByName = <String, int>{};
      for (final list in builtinAreaData.values) {
        for (final preset in list) {
          final key = preset.name.trim().toLowerCase();
          if (key.isNotEmpty) {
            presetColorByName.putIfAbsent(key, () => preset.colorValue);
          }
        }
      }

      if (presetNames.isNotEmpty) mapsWithPresets++;
      if (builtinAreaData.isNotEmpty) mapsWithAreaData++;

      final expectedUuidByName = <String, String>{
        for (final name in requiredNames)
          name: TagUuidService.buildSystemTagUuid(
            mapName: map.name,
            mapIconPath: map.iconPath,
            dimension: TagDimension.area,
            tagName: name,
          ),
      };
      final allMapTags =
          await isar.tags.filter().mapIdEqualTo(map.id).findAll();
      final existingAreaTags = allMapTags
          .where((tag) => tag.dimension == TagDimension.area)
          .toList();
      final customAreaNames = existingAreaTags
          .where((tag) => !tag.isSystem)
          .map((tag) => tag.name.trim().toLowerCase())
          .toSet();
      final restoredTagUuids = <String>{};
      if (forceOverwrite) {
        final uuidsToClear = expectedUuidByName.entries
            .where((e) => !customAreaNames.contains(e.key.trim().toLowerCase()))
            .map((e) => e.value)
            .toList(growable: false);
        restoredTagUuids.addAll(uuidsToClear);
        await systemEnsurer.clearDeletedSystemTagUuids(
          map.id,
          uuidsToClear,
        );
        await systemEnsurer.clearDeletedBuiltinAreaKeysForMap(map.id);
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

      final toCreate = <Tag>[];
      final toUpdate = <Tag>[];
      final colorResetExpectedByTagId = <int, int>{};

      for (final name in requiredNames) {
        final expectedUuid = expectedUuidByName[name]!;
        final normalizedExpectedUuid = normalizeTagUuid(expectedUuid);
        final expectedColor =
            presetColorByName[name.trim().toLowerCase()] ?? areaColor;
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
          toCreate.add(created);
          allMapTags.add(created);
          existingAreaTags.add(created);
          restoredTagUuids.add(created.tagUuid.trim());
          addedTagDetails.add(
            AreaTagSyncDetail(
              mapId: map.id,
              mapName: map.name,
              tagId: null,
              tagName: name,
              oldTagUuid: '',
              newTagUuid: created.tagUuid,
              oldColorValue: 0,
              newColorValue: created.colorValue,
            ),
          );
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
            toUpdate.add(existing);
            updatedTagDetails.add(
              AreaTagSyncDetail(
                mapId: map.id,
                mapName: map.name,
                tagId: existing.id,
                tagName: existing.name,
                oldTagUuid: oldTagUuid,
                newTagUuid: existing.tagUuid,
                oldColorValue: oldColorValue,
                newColorValue: existing.colorValue,
              ),
            );
          }
          restoredTagUuids.add(existing.tagUuid.trim());
        }
      }

      if (toCreate.isNotEmpty || toUpdate.isNotEmpty) {
        await isar.writeTxn(() async {
          for (final tag in toCreate) {
            await isar.tags.put(tag);
          }
          for (final tag in toUpdate) {
            await isar.tags.put(tag);
          }
        });
        addedTags += toCreate.length;
        updatedTags += toUpdate.length;
      }

      final upsertSummary = await _reimportAreaDataForMap(
        map,
        overwriteExisting: forceOverwrite,
      );
      addedAreas += upsertSummary.addedAreas;
      updatedAreas += upsertSummary.updatedAreas;
      removedDuplicateAreas += upsertSummary.removedDuplicateAreas;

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
          await isar.writeTxn(() async {
            await isar.mapAreas.putAll(areasToAlign);
          });
          updatedAreas += areasToAlign.length;
        }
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
          addTombstoneKey(LanSyncEntityTombstoneType.tag, uuid);
        }
        for (final areaKey in upsertSummary.restoredAreaKeys) {
          final uuid = areaKey.tagUuid.trim();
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

    final normalizedName = name.trim().toLowerCase();
    final systemNameMatched = existingAreaTags
        .where(
          (tag) =>
              tag.isSystem && tag.name.trim().toLowerCase() == normalizedName,
        )
        .cast<Tag?>()
        .firstOrNull;
    if (systemNameMatched != null) return systemNameMatched;

    return existingAreaTags
        .where(
          (tag) =>
              !tag.isSystem && tag.name.trim().toLowerCase() == normalizedName,
        )
        .cast<Tag?>()
        .firstOrNull;
  }

  Future<void> importMissingAreasForMap(GameMap map) async {
    await _reimportAreaDataForMap(map, overwriteExisting: false);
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

    await map.layers.load();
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

    final areaTags = await isar.tags
        .filter()
        .mapIdEqualTo(map.id)
        .dimensionEqualTo(TagDimension.area)
        .isSystemEqualTo(true)
        .findAll();
    final tagByName = <String, Tag>{
      for (final tag in areaTags) tag.name.trim().toLowerCase(): tag,
    };
    final deletedBuiltinAreaKeys = overwriteExisting
        ? const <String>{}
        : await SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(map.id);

    final existingAreas =
        await isar.mapAreas.filter().mapIdEqualTo(map.id).findAll();
    final grouped = <String, List<MapArea>>{};
    for (final area in existingAreas) {
      final layerId = area.layerId;
      if (layerId == null) continue;
      final key = '${area.tagId}:$layerId';
      grouped.putIfAbsent(key, () => []).add(area);
    }

    int addedAreas = 0;
    int updatedAreas = 0;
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
      final tag = tagByName[preset.name.trim().toLowerCase()];
      if (tag == null) return;
      if (overwriteExisting) {
        restoredAreaKeys.add((
          tagUuid: tag.tagUuid.trim(),
          layerName: layer.name.trim(),
        ));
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
        addedAreas++;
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
        updatedAreas++;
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

    final writtenAreaIds = <int>{};
    if (toPut.isNotEmpty || deleteIds.isNotEmpty) {
      await isar.writeTxn(() async {
        for (final area in toPut) {
          await isar.mapAreas.put(area);
          writtenAreaIds.add(area.id);
        }
        for (final id in deleteIds) {
          await isar.mapAreas.delete(id);
        }
      });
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
