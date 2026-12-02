import 'package:flutter/services.dart' show MissingPluginException;
import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../models/grenade_tag.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../tag/system_tag_ensurer.dart';
import '../tag_uuid_service.dart';
import 'data_package_models.dart';
import 'data_sync_and_media_models.dart';
import 'package_sync_helpers.dart';

class PackageImportEntityUpserter {
  final Isar isar;

  PackageImportEntityUpserter(this.isar);

  Future<Map<String, int>> upsertFavoriteFoldersForImport(
    PackagePreviewResult preview, {
    Set<String>? allowedMapNames,
    Set<String>? selectedUniqueIds,
    void Function(int changedCount)? onChangedCount,
  }) async {
    if (preview.schemaVersion < 3) {
      onChangedCount?.call(0);
      return const {};
    }

    final referencedKeys = <String>{};
    final referencedRefsByKey = <String, PackageFavoriteFolderRef>{};
    final referencedMapNames = <String>{};
    for (final folder in preview.favoriteFolders) {
      final mapName = folder.mapName.trim();
      if (!isMapNameAllowed(allowedMapNames, mapName)) {
        continue;
      }
      final nameKey = folder.nameKey.trim().isEmpty
          ? normalizeFolderNameKey(folder.name)
          : normalizeFolderNameKey(folder.nameKey);
      if (mapName.isEmpty || nameKey.isEmpty) continue;
      referencedMapNames.add(mapName);
      final key = favoriteFolderRefKey(
        mapName: mapName,
        nameKey: nameKey,
      );
      referencedKeys.add(key);
      referencedRefsByKey[key] = PackageFavoriteFolderRef(
        mapName: mapName,
        nameKey: nameKey,
      );
    }
    for (final mapGrenades in preview.grenadesByMap.values) {
      for (final previewItem in mapGrenades) {
        if (selectedUniqueIds != null &&
            !selectedUniqueIds.contains(previewItem.uniqueId)) {
          continue;
        }
        final ref = readFavoriteFolderRef(previewItem.rawData);
        if (ref == null) continue;
        if (!isMapNameAllowed(allowedMapNames, ref.mapName)) {
          continue;
        }
        referencedMapNames.add(ref.mapName);
        final key = favoriteFolderRefKey(
          mapName: ref.mapName,
          nameKey: ref.nameKey,
        );
        referencedKeys.add(key);
        referencedRefsByKey[key] = ref;
      }
    }
    if (referencedKeys.isEmpty) {
      onChangedCount?.call(0);
      return const {};
    }

    final sharedByKey = <String, PackageFavoriteFolderData>{};
    for (final folder in preview.favoriteFolders) {
      final mapName = folder.mapName.trim();
      if (!isMapNameAllowed(allowedMapNames, mapName)) {
        continue;
      }
      final nameKey = folder.nameKey.trim().isEmpty
          ? normalizeFolderNameKey(folder.name)
          : normalizeFolderNameKey(folder.nameKey);
      final key = favoriteFolderRefKey(mapName: mapName, nameKey: nameKey);
      if (!referencedKeys.contains(key)) continue;
      final existing = sharedByKey[key];
      if (existing == null || folder.updatedAt >= existing.updatedAt) {
        sharedByKey[key] = folder;
      }
    }
    final mapNames = <String>{
      ...sharedByKey.values.map((e) => e.mapName),
      ...referencedMapNames,
    };
    final mapByNormName = await buildGameMapByNormalizedName(isar, mapNames);

    final foldersByMapIdAndNameKey = <String, FavoriteFolder>{};
    final seenMapIds = <int>{};
    for (final map in mapByNormName.values) {
      if (!seenMapIds.add(map.id)) continue;
      final folders =
          await isar.favoriteFolders.filter().mapIdEqualTo(map.id).findAll();
      for (final folder in folders) {
        final nameKey = folder.nameKey.trim().isEmpty
            ? normalizeFolderNameKey(folder.name)
            : normalizeFolderNameKey(folder.nameKey);
        foldersByMapIdAndNameKey['${map.id}|$nameKey'] = folder;
      }
    }

    final toCreate = <FavoriteFolder>[];
    final toUpdate = <FavoriteFolder>[];
    final result = <String, int>{};

    for (final entry in sharedByKey.entries) {
      final shared = entry.value;
      final map = mapByNormName[normalizeMapNameKey(shared.mapName)];
      if (map == null) continue;

      final normalizedNameKey = shared.nameKey.trim().isEmpty
          ? normalizeFolderNameKey(shared.name)
          : normalizeFolderNameKey(shared.nameKey);
      final localKey = '${map.id}|$normalizedNameKey';
      final local = foldersByMapIdAndNameKey[localKey];

      if (local == null) {
        final created = FavoriteFolder(
          mapId: map.id,
          name: shared.name.isEmpty ? normalizedNameKey : shared.name,
          nameKey: normalizedNameKey,
          sortOrder: shared.sortOrder,
          created: readSafeDateTimeFromMs(shared.createdAt),
          updated: readSafeDateTimeFromMs(shared.updatedAt),
        );
        toCreate.add(created);
        foldersByMapIdAndNameKey[localKey] = created;
        continue;
      }

      final nextName = shared.name.isEmpty ? local.name : shared.name;
      final contentDifferent = local.name != nextName ||
          local.nameKey != normalizedNameKey ||
          local.sortOrder != shared.sortOrder;
      if (contentDifferent &&
          shouldApplyIncomingUpdate(
            sharedUpdatedAtMs: shared.updatedAt,
            localUpdatedAtMs: local.updatedAt.millisecondsSinceEpoch,
            contentDifferent: true,
          )) {
        local.name = nextName;
        local.nameKey = normalizedNameKey;
        local.sortOrder = shared.sortOrder;
        local.updatedAt = readSafeDateTimeFromMs(shared.updatedAt);
        toUpdate.add(local);
      }
    }

    if (toCreate.isNotEmpty || toUpdate.isNotEmpty) {
      await isar.writeTxn(() async {
        if (toCreate.isNotEmpty) {
          await isar.favoriteFolders.putAll(toCreate);
        }
        if (toUpdate.isNotEmpty) {
          await isar.favoriteFolders.putAll(toUpdate);
        }
      });
    }

    for (final compositeKey in referencedKeys) {
      final ref = referencedRefsByKey[compositeKey];
      if (ref == null) continue;
      final map = mapByNormName[normalizeMapNameKey(ref.mapName)];
      if (map == null) continue;
      final local = foldersByMapIdAndNameKey['${map.id}|${ref.nameKey}'];
      if (local != null) {
        result[compositeKey] = local.id;
      }
    }
    for (final entry in sharedByKey.entries) {
      final shared = entry.value;
      final map = mapByNormName[normalizeMapNameKey(shared.mapName)];
      if (map == null) continue;
      final normalizedNameKey = shared.nameKey.trim().isEmpty
          ? normalizeFolderNameKey(shared.name)
          : normalizeFolderNameKey(shared.nameKey);
      final local = foldersByMapIdAndNameKey['${map.id}|$normalizedNameKey'];
      if (local != null) {
        result[entry.key] = local.id;
      }
    }

    onChangedCount?.call(toCreate.length + toUpdate.length);
    return result;
  }

  Future<Map<String, int>> upsertImpactGroupsForImport(
    PackagePreviewResult preview, {
    Set<String>? allowedMapNames,
    Set<String>? selectedUniqueIds,
    void Function(int changedCount)? onChangedCount,
  }) async {
    if (preview.schemaVersion < 3) {
      onChangedCount?.call(0);
      return const {};
    }

    final referencedKeys = <String>{};
    final referencedRefs = <PackageImpactGroupRef>[];
    for (final group in preview.impactGroups) {
      if (!isMapNameAllowed(allowedMapNames, group.mapName)) {
        continue;
      }
      referencedKeys.add(impactGroupSemanticKey(
        mapName: group.mapName,
        layerName: group.layerName,
        type: group.type,
        name: group.name,
        impactXRatio: group.impactXRatio,
        impactYRatio: group.impactYRatio,
      ));
    }
    for (final mapGrenades in preview.grenadesByMap.values) {
      for (final previewItem in mapGrenades) {
        if (selectedUniqueIds != null &&
            !selectedUniqueIds.contains(previewItem.uniqueId)) {
          continue;
        }
        final ref = readImpactGroupRef(previewItem.rawData);
        if (ref == null) continue;
        if (!isMapNameAllowed(allowedMapNames, ref.mapName)) {
          continue;
        }
        referencedRefs.add(ref);
        referencedKeys.add(impactGroupSemanticKey(
          mapName: ref.mapName,
          layerName: ref.layerName,
          type: ref.type,
          name: ref.name,
          impactXRatio: ref.impactXRatio,
          impactYRatio: ref.impactYRatio,
        ));
      }
    }
    if (referencedKeys.isEmpty) {
      onChangedCount?.call(0);
      return const {};
    }

    final sharedByKey = <String, PackageImpactGroupData>{};
    for (final group in preview.impactGroups) {
      if (!isMapNameAllowed(allowedMapNames, group.mapName)) {
        continue;
      }
      final key = impactGroupSemanticKey(
        mapName: group.mapName,
        layerName: group.layerName,
        type: group.type,
        name: group.name,
        impactXRatio: group.impactXRatio,
        impactYRatio: group.impactYRatio,
      );
      if (!referencedKeys.contains(key)) continue;
      final previous = sharedByKey[key];
      if (previous == null || group.updatedAt >= previous.updatedAt) {
        sharedByKey[key] = group;
      }
    }
    final mapNames = <String>{
      ...sharedByKey.values.map((e) => e.mapName),
      ...referencedRefs.map((r) => r.mapName),
      ...(allowedMapNames ?? preview.grenadesByMap.keys),
    };
    final mapByNormName = await buildGameMapByNormalizedName(isar, mapNames);
    final layerByMapAndName = <String, MapLayer>{};
    final layerByNormMapAndLowerName = <String, MapLayer>{};
    for (final map in mapByNormName.values) {
      final normMap = normalizeMapNameKey(map.name);
      await map.layers.load();
      for (final layer in map.layers) {
        layerByMapAndName['$normMap|${layer.name.trim()}'] = layer;
        layerByNormMapAndLowerName[
            '$normMap|${layer.name.trim().toLowerCase()}'] = layer;
      }
    }

    MapLayer? resolveLayer(String mapName, String layerName) {
      final normMap = normalizeMapNameKey(mapName);
      final trimmedLayer = layerName.trim();
      return layerByMapAndName['$normMap|$trimmedLayer'] ??
          layerByNormMapAndLowerName['$normMap|${trimmedLayer.toLowerCase()}'];
    }

    final localBySemanticKey = <String, ImpactGroup>{};
    final neededLayerIds = <int>{};
    for (final shared in sharedByKey.values) {
      final layer = resolveLayer(shared.mapName, shared.layerName);
      if (layer != null) neededLayerIds.add(layer.id);
    }
    for (final ref in referencedRefs) {
      final layer = resolveLayer(ref.mapName, ref.layerName);
      if (layer != null) neededLayerIds.add(layer.id);
    }
    for (final layerId in neededLayerIds) {
      final groups =
          await isar.impactGroups.filter().layerIdEqualTo(layerId).findAll();
      final layer = await isar.mapLayers.get(layerId);
      if (layer == null) continue;
      await layer.map.load();
      final map = layer.map.value;
      if (map == null) continue;
      for (final group in groups) {
        final key = impactGroupSemanticKey(
          mapName: map.name,
          layerName: layer.name,
          type: group.type,
          name: group.name,
          impactXRatio: group.impactXRatio,
          impactYRatio: group.impactYRatio,
        );
        localBySemanticKey[key] = group;
      }
    }

    final toCreate = <ImpactGroup>[];
    final toUpdate = <ImpactGroup>[];
    for (final entry in sharedByKey.entries) {
      final shared = entry.value;
      final local = localBySemanticKey[entry.key];
      if (local != null) {
        final contentDifferent = local.name != shared.name ||
            local.impactXRatio != shared.impactXRatio ||
            local.impactYRatio != shared.impactYRatio;
        if (contentDifferent &&
            shouldApplyIncomingUpdate(
              sharedUpdatedAtMs: shared.updatedAt,
              localUpdatedAtMs: local.updatedAt.millisecondsSinceEpoch,
              contentDifferent: contentDifferent,
            )) {
          local.name = shared.name;
          local.impactXRatio = shared.impactXRatio;
          local.impactYRatio = shared.impactYRatio;
          local.updatedAt = readSafeDateTimeFromMs(shared.updatedAt);
          toUpdate.add(local);
        }
        continue;
      }
      final layer = resolveLayer(shared.mapName, shared.layerName);
      if (layer == null) continue;
      final created = ImpactGroup(
        name: shared.name,
        type: shared.type,
        impactXRatio: shared.impactXRatio,
        impactYRatio: shared.impactYRatio,
        layerId: layer.id,
        created: readSafeDateTimeFromMs(shared.createdAt),
        updated: readSafeDateTimeFromMs(shared.updatedAt),
      );
      toCreate.add(created);
      localBySemanticKey[entry.key] = created;
    }

    if (toCreate.isNotEmpty || toUpdate.isNotEmpty) {
      await isar.writeTxn(() async {
        if (toCreate.isNotEmpty) {
          await isar.impactGroups.putAll(toCreate);
        }
        if (toUpdate.isNotEmpty) {
          await isar.impactGroups.putAll(toUpdate);
        }
      });
    }

    final result = <String, int>{};
    for (final key in referencedKeys) {
      final local = localBySemanticKey[key];
      if (local != null) {
        result[key] = local.id;
      }
    }
    onChangedCount?.call(toCreate.length + toUpdate.length);
    return result;
  }

  Future<List<({String mapName, String tagUuid})>> _collectAllowedTagRefs(
    PackagePreviewResult preview,
    Set<String> targetUuids, {
    Set<String>? allowedMapNames,
    Set<String>? selectedUniqueIds,
  }) async {
    final seenScoped = <String>{};
    final refs = <({String mapName, String tagUuid})>[];

    void addRef(String rawMapName, String rawUuid) {
      final mapName = rawMapName.trim();
      final uuid = rawUuid.trim();
      if (mapName.isEmpty || uuid.isEmpty) return;
      if (!targetUuids.contains(uuid)) return;
      if (!isMapNameAllowed(allowedMapNames, mapName)) return;
      final scoped = scopedTagUuidKey(mapName, uuid);
      if (seenScoped.add(scoped)) {
        refs.add((mapName: mapName, tagUuid: uuid));
      }
    }

    for (final sharedTag in collectEffectivePreviewTags(preview)) {
      addRef(sharedTag.mapName, sharedTag.tagUuid);
    }
    for (final entry in preview.grenadesByMap.entries) {
      for (final item in entry.value) {
        if (selectedUniqueIds != null &&
            !selectedUniqueIds.contains(item.uniqueId)) {
          continue;
        }
        final rawItemMap = readTrimmedJsonString(item.rawData['mapName']);
        final itemMap = rawItemMap.isNotEmpty
            ? rawItemMap
            : (item.mapName.trim().isNotEmpty
                ? item.mapName.trim()
                : entry.key.trim());
        for (final uuid in readTagUuids(item.rawData)) {
          addRef(itemMap, uuid);
        }
      }
    }
    for (final area in preview.areas) {
      addRef(area.mapName, area.tagUuid);
    }
    return refs;
  }

  Future<Map<String, int>> upsertTagsForImport(
    PackagePreviewResult preview,
    Set<String> selectedTagUuids, {
    required Map<String, ImportTagConflictResolution> tagResolutions,
    Set<String>? allowedMapNames,
    Set<String>? selectedUniqueIds,
    Set<int>? outAreaSyncTagIds,
    void Function(int changedCount)? onChangedCount,
  }) async {
    if (selectedTagUuids.isEmpty) {
      onChangedCount?.call(0);
      return const {};
    }
    final allTags = await isar.tags.where().findAll();
    final effectiveTags = collectEffectivePreviewTags(preview);
    final allowedRefs = await _collectAllowedTagRefs(
      preview,
      selectedTagUuids,
      allowedMapNames: allowedMapNames,
      selectedUniqueIds: selectedUniqueIds,
    );
    final areaLatestByScopedKey = <String, ({String name, int updatedAt})>{};
    for (final area in preview.areas) {
      final mapName = area.mapName.trim();
      final tagUuid = area.tagUuid.trim();
      final areaName = area.name.trim();
      if (mapName.isEmpty || tagUuid.isEmpty || areaName.isEmpty) continue;
      if (!isMapNameAllowed(allowedMapNames, mapName)) continue;
      final scopedKey = scopedTagUuidKey(mapName, tagUuid);
      final previous = areaLatestByScopedKey[scopedKey];
      if (previous == null || area.updatedAt >= previous.updatedAt) {
        areaLatestByScopedKey[scopedKey] = (
          name: areaName,
          updatedAt: area.updatedAt,
        );
      }
    }
    final areaNameByScopedKey = <String, String>{
      for (final entry in areaLatestByScopedKey.entries)
        entry.key: entry.value.name,
    };
    final sharedTagScopedKeys = <String>{
      for (final tag in effectiveTags)
        if (tag.mapName.trim().isNotEmpty && tag.tagUuid.trim().isNotEmpty)
          scopedTagUuidKey(tag.mapName, tag.tagUuid),
    };

    if (effectiveTags.isEmpty) {
      final mapNames = allowedRefs.map((e) => e.mapName).toSet();
      final mapByNormName = await buildGameMapByNormalizedName(isar, mapNames);
      final mapNamesByMapIdAndUuid = <String, List<String>>{};
      for (final ref in allowedRefs) {
        final map = mapByNormName[normalizeMapNameKey(ref.mapName)];
        if (map == null) continue;
        mapNamesByMapIdAndUuid
            .putIfAbsent('${map.id}|${ref.tagUuid}', () => <String>[])
            .add(ref.mapName);
      }
      final localTagIdByUuid = <String, int>{};
      final localBySemantic = <String, Tag>{};
      for (final tag in allTags) {
        localBySemantic[semanticTagKey(tag.mapId, tag.dimension, tag.name)] =
            tag;
        final uuid = tag.tagUuid.trim();
        if (uuid.isEmpty || !selectedTagUuids.contains(uuid)) continue;
        final matchedMaps = mapNamesByMapIdAndUuid['${tag.mapId}|$uuid'];
        if (matchedMaps == null || matchedMaps.isEmpty) continue;
        for (final mapName in matchedMaps) {
          localTagIdByUuid[scopedTagUuidKey(mapName, uuid)] = tag.id;
        }
        localTagIdByUuid.putIfAbsent(uuid, () => tag.id);
      }
      for (final ref in allowedRefs) {
        final scopedKey = scopedTagUuidKey(ref.mapName, ref.tagUuid);
        if (localTagIdByUuid.containsKey(scopedKey)) continue;
        if (sharedTagScopedKeys.contains(scopedKey)) continue;
        final map = mapByNormName[normalizeMapNameKey(ref.mapName)];
        if (map == null) continue;
        final areaName = areaNameByScopedKey[scopedKey];
        if (areaName == null || areaName.isEmpty) continue;
        final semanticTag = localBySemantic[
            semanticTagKey(map.id, TagDimension.area, areaName)];
        if (semanticTag != null) {
          localTagIdByUuid[scopedKey] = semanticTag.id;
          localTagIdByUuid.putIfAbsent(ref.tagUuid, () => semanticTag.id);
        }
      }
      onChangedCount?.call(0);
      return localTagIdByUuid;
    }

    final scopedTags = collectScopedImportTags(
      preview,
      selectedTagUuids,
      allowedMapNames: allowedMapNames,
    );
    final tagMapNames = <String>{
      for (final tag in scopedTags)
        if (tag.mapName.trim().isNotEmpty) tag.mapName.trim(),
      for (final ref in allowedRefs) ref.mapName,
    };
    final context = await buildLocalTagContext(isar, tagMapNames);
    final tagsByMapAndUuid = <String, Tag>{};
    final tagMapIdsByUuid = <String, Set<int>>{};
    for (final tag in allTags) {
      final uuid = tag.tagUuid.trim();
      if (uuid.isEmpty) continue;
      tagsByMapAndUuid.putIfAbsent('${tag.mapId}|$uuid', () => tag);
      tagMapIdsByUuid.putIfAbsent(uuid, () => <int>{}).add(tag.mapId);
    }

    bool isOccupiedByOtherMap(String uuid, int targetMapId) {
      final owners = tagMapIdsByUuid[uuid];
      return owners != null && owners.any((id) => id != targetMapId);
    }

    bool isSameTagInstance(Tag? existing, Tag target) =>
        identical(existing, target) ||
        (existing != null &&
            target.id != Isar.autoIncrement &&
            existing.id == target.id);

    void syncMapAndUuidCache(
      int mapId,
      String newUuid,
      Tag tag, {
      String? oldUuid,
    }) {
      final normalizedNew = newUuid.trim();
      final normalizedOld = (oldUuid ?? '').trim();
      if (normalizedOld.isNotEmpty && normalizedOld != normalizedNew) {
        final oldKey = '$mapId|$normalizedOld';
        if (isSameTagInstance(tagsByMapAndUuid[oldKey], tag)) {
          tagsByMapAndUuid.remove(oldKey);
        }
      }
      if (normalizedNew.isNotEmpty) {
        tagsByMapAndUuid['$mapId|$normalizedNew'] = tag;
      }
      try {
        if (normalizedOld.isNotEmpty && normalizedOld != normalizedNew) {
          final oldKey = '$mapId|$normalizedOld';
          if (isSameTagInstance(context.localByMapAndUuid[oldKey], tag)) {
            context.localByMapAndUuid.remove(oldKey);
          }
        }
        if (normalizedNew.isNotEmpty) {
          context.localByMapAndUuid['$mapId|$normalizedNew'] = tag;
        }
      } on UnsupportedError {
        // 忽略不可变映射场景
      }
    }

    void applySharedFieldsAndSyncSemantic(
      Tag target,
      PackageTagData shared,
      int mapId,
    ) {
      final oldSemanticKey =
          semanticTagKey(mapId, target.dimension, target.name);
      target.name = shared.name;
      target.dimension = shared.dimension;
      target.colorValue = shared.colorValue;
      target.groupName = shared.groupName;
      target.isSystem = shared.isSystem;
      target.updatedAt = readSafeDateTimeFromMs(shared.updatedAt);
      final newSemanticKey =
          semanticTagKey(mapId, target.dimension, target.name);
      if (oldSemanticKey != newSemanticKey) {
        if (isSameTagInstance(
            context.localBySemantic[oldSemanticKey], target)) {
          context.localBySemantic.remove(oldSemanticKey);
        }
        context.localBySemantic[newSemanticKey] = target;
      }
    }

    final toPut = <Tag>[];
    final toCreate = <Tag>[];
    final createdMappings = <({String mapName, String sharedUuid, Tag tag})>[];
    final tagsNeedingAreaSync = <Tag>[];
    final demotedAreaTags =
        <({Tag tag, bool wasSystemArea, String prevUuid})>[];
    final originalTagMetaById = <int,
        ({
          String name,
          int dimension,
          int colorValue,
          bool wasArea,
          bool wasSystemArea,
          String prevUuid,
        })>{};
    final demotedSystemTags = <({int mapId, String oldUuid})>[];
    final tagIdByUuid = <String, int>{};

    void recordTagIdMapping(String mapName, String uuid, int tagId) {
      final trimmedUuid = uuid.trim();
      if (trimmedUuid.isEmpty) return;
      tagIdByUuid[scopedTagUuidKey(mapName, trimmedUuid)] = tagId;
      tagIdByUuid.putIfAbsent(trimmedUuid, () => tagId);
    }

    void applySharedToLocalTag({
      required Tag target,
      required PackageTagData shared,
      required int mapId,
      required String prevUuid,
      required bool uuidChanged,
      required bool isPendingCreate,
    }) {
      final wasSystem = target.isSystem;
      final wasArea = target.dimension == TagDimension.area;
      final wasSystemArea = wasSystem && wasArea;
      if (!isPendingCreate && target.id != Isar.autoIncrement) {
        originalTagMetaById.putIfAbsent(
          target.id,
          () => (
            name: target.name,
            dimension: target.dimension,
            colorValue: target.colorValue,
            wasArea: wasArea,
            wasSystemArea: wasSystemArea,
            prevUuid: prevUuid,
          ),
        );
      }
      final nameOrColorChanged =
          target.name != shared.name || target.colorValue != shared.colorValue;
      applySharedFieldsAndSyncSemantic(target, shared, mapId);
      final demotedFromArea = wasArea && target.dimension != TagDimension.area;
      if (!isPendingCreate &&
          wasSystem &&
          (!target.isSystem || uuidChanged) &&
          prevUuid.isNotEmpty) {
        demotedSystemTags.add((mapId: mapId, oldUuid: prevUuid));
      }
      if (!isPendingCreate) {
        toPut.add(target);
        if (demotedFromArea) {
          demotedAreaTags.add((
            tag: target,
            wasSystemArea: wasSystemArea,
            prevUuid: prevUuid,
          ));
        } else if (nameOrColorChanged) {
          tagsNeedingAreaSync.add(target);
        }
      }
    }

    final claimedLocalTagIds = <int>{};
    final unmatchedTags = <PackageTagData>[];
    final firstPassUpdatedTags = <Tag>[];
    final liveTagById = <int, Tag>{
      for (final tag in allTags) tag.id: tag,
    };
    final liveTagIdsByMapId = <int, List<int>>{};
    for (final tag in allTags) {
      liveTagIdsByMapId.putIfAbsent(tag.mapId, () => <int>[]).add(tag.id);
    }

    // 第一遍优先匹配同地图同 UUID 标签并锁定归属，防止第二遍异 UUID 标签按原语义夺舍
    for (final shared in scopedTags) {
      final tagUuid = shared.tagUuid.trim();
      final mapName = shared.mapName.trim();
      if (tagUuid.isEmpty || mapName.isEmpty) continue;
      final sharedUpdatedAt = shared.updatedAt;
      final scopedKey = scopedTagUuidKey(mapName, tagUuid);
      final resolution = tagResolutions[scopedKey] ?? tagResolutions[tagUuid];

      final map = context.mapByName[mapName];
      if (map == null) continue;

      final localByUuid = context.findByMapAndUuid(map.id, tagUuid) ??
          tagsByMapAndUuid['${map.id}|$tagUuid'];
      if (localByUuid == null) {
        unmatchedTags.add(shared);
        continue;
      }

      if (localByUuid.id != Isar.autoIncrement) {
        claimedLocalTagIds.add(localByUuid.id);
        liveTagById[localByUuid.id] = localByUuid;
      }
      final isTamperingProtectedRole =
          isTamperingProtectedBuiltinRoleTag(localByUuid, shared);
      final shouldApplyShared = !isTamperingProtectedRole &&
          (resolution == ImportTagConflictResolution.shared ||
              (resolution == null &&
                  sharedUpdatedAt >
                      localByUuid.updatedAt.millisecondsSinceEpoch &&
                  isTagDifferent(localByUuid, shared)));
      if (shouldApplyShared &&
          shouldApplyIncomingUpdate(
            sharedUpdatedAtMs: sharedUpdatedAt,
            localUpdatedAtMs: localByUuid.updatedAt.millisecondsSinceEpoch,
            contentDifferent: isTagDifferent(localByUuid, shared),
          )) {
        applySharedToLocalTag(
          target: localByUuid,
          shared: shared,
          mapId: map.id,
          prevUuid: localByUuid.tagUuid.trim(),
          uuidChanged: false,
          isPendingCreate: false,
        );
        firstPassUpdatedTags.add(localByUuid);
      }
      recordTagIdMapping(mapName, tagUuid, localByUuid.id);
    }

    final mergedFromIds = <int>{};
    final tagMerges = <({Tag fromTag, Tag toTag})>[];
    final mergedTargetByMapAndOldUuid = <String, Tag>{};
    final mergedTargetByTagId = <int, Tag>{};

    Tag resolveFinalTagTarget(Tag tag) {
      var current = tag;
      final visited = <int>{};
      while (current.id != Isar.autoIncrement && visited.add(current.id)) {
        final next = mergedTargetByTagId[current.id];
        if (next == null || next.id == current.id) break;
        current = next;
      }
      return current;
    }

    void redirectMergedTagReferences({
      required Tag fromTag,
      required Tag toTag,
      required String semanticKey,
    }) {
      mergedTargetByTagId[fromTag.id] = toTag;
      for (final idKey in mergedTargetByTagId.keys.toList(growable: false)) {
        if (mergedTargetByTagId[idKey]?.id == fromTag.id) {
          mergedTargetByTagId[idKey] = toTag;
        }
      }
      toPut.removeWhere((t) => t.id == fromTag.id);
      demotedAreaTags.removeWhere((e) => e.tag.id == fromTag.id);
      final fromHadAreaSync =
          tagsNeedingAreaSync.any((t) => t.id == fromTag.id);
      tagsNeedingAreaSync.removeWhere((t) => t.id == fromTag.id);
      if ((fromHadAreaSync || fromTag.dimension == TagDimension.area) &&
          toTag.dimension == TagDimension.area &&
          !tagsNeedingAreaSync.any((t) => t.id == toTag.id)) {
        tagsNeedingAreaSync.add(toTag);
      }
      context.localBySemantic[semanticKey] = toTag;
      for (final mapKey in tagIdByUuid.keys.toList(growable: false)) {
        if (tagIdByUuid[mapKey] == fromTag.id) {
          tagIdByUuid[mapKey] = toTag.id;
        }
      }
      for (final mapKey
          in mergedTargetByMapAndOldUuid.keys.toList(growable: false)) {
        if (mergedTargetByMapAndOldUuid[mapKey]?.id == fromTag.id) {
          mergedTargetByMapAndOldUuid[mapKey] = toTag;
        }
      }
      final fromUuid = fromTag.tagUuid.trim();
      if (fromUuid.isNotEmpty) {
        mergedTargetByMapAndOldUuid['${fromTag.mapId}|$fromUuid'] = toTag;
        if (fromTag.isSystem) {
          demotedSystemTags.add((mapId: fromTag.mapId, oldUuid: fromUuid));
        }
        final mapUuidKey = '${fromTag.mapId}|$fromUuid';
        if (isSameTagInstance(tagsByMapAndUuid[mapUuidKey], fromTag)) {
          tagsByMapAndUuid.remove(mapUuidKey);
        }
        if (isSameTagInstance(context.localByMapAndUuid[mapUuidKey], fromTag)) {
          try {
            context.localByMapAndUuid.remove(mapUuidKey);
          } on UnsupportedError {
            // 忽略不可变映射场景
          }
        }
        if (isSameTagInstance(context.localByUuid[fromUuid], fromTag)) {
          try {
            context.localByUuid.remove(fromUuid);
          } on UnsupportedError {
            // 忽略不可变映射场景
          }
        }
      }
    }

    if (firstPassUpdatedTags.isNotEmpty) {
      final orderedWinners = List<Tag>.from(firstPassUpdatedTags)
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      for (final winner in orderedWinners) {
        if (mergedFromIds.contains(winner.id)) continue;
        final key = semanticTagKey(winner.mapId, winner.dimension, winner.name);
        final candidateIds = liveTagIdsByMapId[winner.mapId] ?? const <int>[];
        for (final otherId in candidateIds) {
          if (otherId == winner.id || mergedFromIds.contains(otherId)) {
            continue;
          }
          final occupant = liveTagById[otherId];
          if (occupant == null) continue;
          final occKey = semanticTagKey(
            occupant.mapId,
            occupant.dimension,
            occupant.name,
          );
          if (occKey != key) continue;

          final occupantProtected = isProtectedBuiltinRoleTag(occupant);
          final winnerProtected = isProtectedBuiltinRoleTag(winner);
          if ((occupantProtected && !winnerProtected) ||
              (occupantProtected == winnerProtected &&
                  occupant.updatedAt.isAfter(winner.updatedAt))) {
            mergedFromIds.add(winner.id);
            tagMerges.add((fromTag: winner, toTag: occupant));
            redirectMergedTagReferences(
              fromTag: winner,
              toTag: occupant,
              semanticKey: key,
            );
            break;
          }

          mergedFromIds.add(occupant.id);
          tagMerges.add((fromTag: occupant, toTag: winner));
          redirectMergedTagReferences(
            fromTag: occupant,
            toTag: winner,
            semanticKey: key,
          );
        }
      }
    }

    final adoptedUuidReplacements = <({
      Tag target,
      int mapId,
      String oldUuid,
      String oldName,
      int oldDimension,
      int oldColorValue,
      bool wasArea,
    })>[];
    for (final shared in unmatchedTags) {
      final tagUuid = shared.tagUuid.trim();
      final mapName = shared.mapName.trim();
      final sharedUpdatedAt = shared.updatedAt;
      final scopedKey = scopedTagUuidKey(mapName, tagUuid);
      final resolution = tagResolutions[scopedKey] ?? tagResolutions[tagUuid];

      final map = context.mapByName[mapName]!;
      final semanticKey = semanticTagKey(map.id, shared.dimension, shared.name);
      final semanticTag = context.localBySemantic[semanticKey];
      if (semanticTag != null) {
        final isPendingCreate = semanticTag.id == Isar.autoIncrement;
        if (!isPendingCreate && isProtectedBuiltinRoleTag(semanticTag)) {
          recordTagIdMapping(mapName, tagUuid, semanticTag.id);
          continue;
        }
        if (!isPendingCreate && claimedLocalTagIds.contains(semanticTag.id)) {
          recordTagIdMapping(mapName, tagUuid, semanticTag.id);
          continue;
        }
        final canAdoptSharedUuid = !isOccupiedByOtherMap(tagUuid, map.id);
        final contentDifferent = isTagDifferent(semanticTag, shared) ||
            (canAdoptSharedUuid && semanticTag.tagUuid != tagUuid);
        final shouldApplyShared =
            resolution == ImportTagConflictResolution.shared ||
                (resolution == null &&
                    sharedUpdatedAt >
                        semanticTag.updatedAt.millisecondsSinceEpoch &&
                    contentDifferent);
        if (shouldApplyShared &&
            shouldApplyIncomingUpdate(
              sharedUpdatedAtMs: sharedUpdatedAt,
              localUpdatedAtMs: semanticTag.updatedAt.millisecondsSinceEpoch,
              contentDifferent: contentDifferent,
            )) {
          final oldTagUuid = semanticTag.tagUuid.trim();
          final oldName = semanticTag.name;
          final oldDimension = semanticTag.dimension;
          final oldColorValue = semanticTag.colorValue;
          final wasArea = semanticTag.dimension == TagDimension.area;
          var uuidChanged = false;
          if (canAdoptSharedUuid) {
            uuidChanged = oldTagUuid != tagUuid;
            semanticTag.tagUuid = tagUuid;
            tagMapIdsByUuid.putIfAbsent(tagUuid, () => <int>{}).add(map.id);
            context.localByUuid[tagUuid] = semanticTag;
            syncMapAndUuidCache(map.id, tagUuid, semanticTag,
                oldUuid: oldTagUuid);
            if (uuidChanged && oldTagUuid.isNotEmpty) {
              if (!isPendingCreate) {
                adoptedUuidReplacements.add((
                  target: semanticTag,
                  mapId: map.id,
                  oldUuid: oldTagUuid,
                  oldName: oldName,
                  oldDimension: oldDimension,
                  oldColorValue: oldColorValue,
                  wasArea: wasArea,
                ));
              }
              if (!tagsByMapAndUuid.containsKey('${map.id}|$oldTagUuid')) {
                final oldOwners = tagMapIdsByUuid[oldTagUuid];
                if (oldOwners != null) {
                  oldOwners.remove(map.id);
                  if (oldOwners.isEmpty) {
                    tagMapIdsByUuid.remove(oldTagUuid);
                  }
                }
              }
              if (isSameTagInstance(
                  context.localByUuid[oldTagUuid], semanticTag)) {
                context.localByUuid.remove(oldTagUuid);
              }
            }
          }
          applySharedToLocalTag(
            target: semanticTag,
            shared: shared,
            mapId: map.id,
            prevUuid: oldTagUuid,
            uuidChanged: uuidChanged,
            isPendingCreate: isPendingCreate,
          );
        }
        if (isPendingCreate) {
          createdMappings.add(
            (mapName: mapName, sharedUuid: tagUuid, tag: semanticTag),
          );
        } else {
          recordTagIdMapping(mapName, tagUuid, semanticTag.id);
        }
        continue;
      }

      final existingBuiltinRole = findProtectedBuiltinRoleTagForShared(
        (liveTagIdsByMapId[map.id] ?? const <int>[])
            .map((id) => liveTagById[id])
            .whereType<Tag>(),
        shared,
      );
      if (existingBuiltinRole != null) {
        recordTagIdMapping(mapName, tagUuid, existingBuiltinRole.id);
        continue;
      }

      // UUID 被他图占用时分配新的随机 UUID，防止跨图冲突
      var assignedUuid = tagUuid;
      if (isOccupiedByOtherMap(assignedUuid, map.id) ||
          tagsByMapAndUuid.containsKey('${map.id}|$assignedUuid')) {
        do {
          assignedUuid = TagUuidService.newRandomUuid();
        } while (tagMapIdsByUuid.containsKey(assignedUuid));
      }
      tagMapIdsByUuid.putIfAbsent(assignedUuid, () => <int>{}).add(map.id);

      final newTag = Tag(
        tagUuid: assignedUuid,
        name: shared.name,
        colorValue: shared.colorValue,
        dimension: shared.dimension,
        groupName: shared.groupName,
        isSystem: shared.isSystem,
        sortOrder: 0,
        mapId: map.id,
        updated: readSafeDateTimeFromMs(sharedUpdatedAt),
      );
      toCreate.add(newTag);
      createdMappings.add((mapName: mapName, sharedUuid: tagUuid, tag: newTag));
      syncMapAndUuidCache(map.id, assignedUuid, newTag);
      context.localBySemantic[semanticKey] = newTag;
    }

    final demotedAreaTagIds = <int>{};
    final builtinAreaKeysToMark =
        <({int mapId, String uuid, String layerName})>[];
    final hasMergedSystemAreaDrops = tagMerges.any((m) {
      if (m.toTag.dimension == TagDimension.area) return false;
      final orig = originalTagMetaById[m.fromTag.id];
      final wasSystemArea = orig?.wasSystemArea ??
          (m.fromTag.isSystem && m.fromTag.dimension == TagDimension.area);
      final prevUuid = (orig?.prevUuid ?? m.fromTag.tagUuid).trim();
      return wasSystemArea && prevUuid.isNotEmpty;
    });
    final layerNameById = <int, String>{};
    final mapByIdCache = <int, GameMap?>{};
    Future<String> resolveLayerName(int mapId, int? layerId) async {
      if (layerId == null) return 'Default';
      var cached = layerNameById[layerId];
      if (cached == null) {
        final areaMap = mapByIdCache[mapId] ??= await isar.gameMaps.get(mapId);
        if (areaMap != null) {
          await areaMap.layers.load();
          for (final layer in areaMap.layers) {
            layerNameById[layer.id] = layer.name;
          }
        }
        cached = layerNameById[layerId];
        if (cached == null) {
          final layer = await isar.mapLayers.get(layerId);
          if (layer != null) {
            cached = layer.name;
            layerNameById[layer.id] = cached;
          }
        }
      }
      if (cached != null && cached.trim().isNotEmpty) {
        return cached.trim();
      }
      return 'Default';
    }

    Future<List<({int? layerId, String layerName})>> loadPreMergeAreaLayers(
      int tagId,
    ) async {
      if (tagId == Isar.autoIncrement) return const [];
      final linkedAreas =
          await isar.mapAreas.filter().tagIdEqualTo(tagId).findAll();
      final result = <({int? layerId, String layerName})>[];
      for (final area in linkedAreas) {
        final layerName = await resolveLayerName(area.mapId, area.layerId);
        result.add((layerId: area.layerId, layerName: layerName));
      }
      return result;
    }

    if (demotedAreaTags.isNotEmpty || hasMergedSystemAreaDrops) {
      Future<void> collectBuiltinAreaKeys(int tagId, String prevUuid) async {
        final linkedAreas =
            await isar.mapAreas.filter().tagIdEqualTo(tagId).findAll();
        for (final area in linkedAreas) {
          final layerName = await resolveLayerName(area.mapId, area.layerId);
          builtinAreaKeysToMark.add((
            mapId: area.mapId,
            uuid: prevUuid,
            layerName: layerName,
          ));
        }
      }

      for (final entry in demotedAreaTags) {
        final target = entry.tag;
        if (target.id == Isar.autoIncrement ||
            !demotedAreaTagIds.add(target.id)) {
          continue;
        }
        if (!entry.wasSystemArea || entry.prevUuid.isEmpty) continue;
        await collectBuiltinAreaKeys(target.id, entry.prevUuid);
      }
      for (final merge in tagMerges) {
        if (merge.toTag.dimension == TagDimension.area) continue;
        final fromTag = merge.fromTag;
        final orig = originalTagMetaById[fromTag.id];
        final wasSystemArea = orig?.wasSystemArea ??
            (fromTag.isSystem && fromTag.dimension == TagDimension.area);
        if (!wasSystemArea) continue;
        final prevUuid = (orig?.prevUuid ?? fromTag.tagUuid).trim();
        if (prevUuid.isEmpty) continue;
        await collectBuiltinAreaKeys(fromTag.id, prevUuid);
      }
    }

    final preMergeObsoleteRecords = <({
      Tag survivor,
      int mapId,
      String oldUuid,
      String oldName,
      int oldDimension,
      int oldColorValue,
      bool wasArea,
      List<({int? layerId, String layerName})> areas,
    })>[];
    for (final merge in tagMerges) {
      final fromTag = merge.fromTag;
      final orig = originalTagMetaById[fromTag.id];
      final oldUuid = (orig?.prevUuid ?? fromTag.tagUuid).trim();
      final finalSurvivor = resolveFinalTagTarget(merge.toTag);
      if (oldUuid.isEmpty || oldUuid == finalSurvivor.tagUuid.trim()) continue;
      final wasArea = orig?.wasArea ?? (fromTag.dimension == TagDimension.area);
      final preAreas = wasArea
          ? await loadPreMergeAreaLayers(fromTag.id)
          : const <({int? layerId, String layerName})>[];
      preMergeObsoleteRecords.add((
        survivor: finalSurvivor,
        mapId: fromTag.mapId,
        oldUuid: oldUuid,
        oldName: orig?.name ?? fromTag.name,
        oldDimension: orig?.dimension ?? fromTag.dimension,
        oldColorValue: orig?.colorValue ?? fromTag.colorValue,
        wasArea: wasArea,
        areas: preAreas,
      ));
    }
    for (final adopted in adoptedUuidReplacements) {
      final finalSurvivor = resolveFinalTagTarget(adopted.target);
      if (adopted.oldUuid.isEmpty ||
          adopted.oldUuid == finalSurvivor.tagUuid.trim()) {
        continue;
      }
      final preAreas = adopted.wasArea
          ? await loadPreMergeAreaLayers(adopted.target.id)
          : const <({int? layerId, String layerName})>[];
      preMergeObsoleteRecords.add((
        survivor: finalSurvivor,
        mapId: adopted.mapId,
        oldUuid: adopted.oldUuid,
        oldName: adopted.oldName,
        oldDimension: adopted.oldDimension,
        oldColorValue: adopted.oldColorValue,
        wasArea: adopted.wasArea,
        areas: preAreas,
      ));
    }

    if (toPut.isNotEmpty || toCreate.isNotEmpty || tagMerges.isNotEmpty) {
      await isar.writeTxn(() async {
        if (toPut.isNotEmpty) {
          await isar.tags.putAll(toPut);
        }
        for (final tag in toCreate) {
          await isar.tags.put(tag);
        }
        if (demotedAreaTagIds.isNotEmpty) {
          final deleteIds = <int>{};
          for (final tagId in demotedAreaTagIds) {
            final linkedAreas =
                await isar.mapAreas.filter().tagIdEqualTo(tagId).findAll();
            for (final area in linkedAreas) {
              deleteIds.add(area.id);
            }
          }
          if (deleteIds.isNotEmpty) {
            await isar.mapAreas.deleteAll(deleteIds.toList(growable: false));
          }
        }
        for (final merge in tagMerges) {
          final fromTag = merge.fromTag;
          final toTag = merge.toTag;
          final fromLinks = await isar.grenadeTags
              .filter()
              .tagIdEqualTo(fromTag.id)
              .findAll();
          if (fromLinks.isNotEmpty) {
            final toLinks = await isar.grenadeTags
                .filter()
                .tagIdEqualTo(toTag.id)
                .findAll();
            final existingToGrenadeIds =
                toLinks.map((e) => e.grenadeId).toSet();
            final linksToPut = <GrenadeTag>[];
            final linksToDeleteIds = <int>[];
            for (final link in fromLinks) {
              if (existingToGrenadeIds.add(link.grenadeId)) {
                link.tagId = toTag.id;
                linksToPut.add(link);
              } else {
                linksToDeleteIds.add(link.id);
              }
            }
            if (linksToPut.isNotEmpty) {
              await isar.grenadeTags.putAll(linksToPut);
            }
            if (linksToDeleteIds.isNotEmpty) {
              await isar.grenadeTags.deleteAll(linksToDeleteIds);
            }
          }

          if (toTag.dimension == TagDimension.area) {
            final fromAreas =
                await isar.mapAreas.filter().tagIdEqualTo(fromTag.id).findAll();
            final toAreas =
                await isar.mapAreas.filter().tagIdEqualTo(toTag.id).findAll();
            if (fromAreas.isNotEmpty || toAreas.isNotEmpty) {
              bool shouldReplaceArea(MapArea candidate, MapArea existing) {
                if (candidate.updatedAt.isAfter(existing.updatedAt)) return true;
                if (candidate.updatedAt.isAtSameMomentAs(existing.updatedAt)) {
                  return candidate.id > existing.id;
                }
                return false;
              }

              final toAreaByLayerId = <int?, MapArea>{};
              final areaIdsToDelete = <int>{};
              for (final area in toAreas) {
                final existing = toAreaByLayerId[area.layerId];
                if (existing == null) {
                  toAreaByLayerId[area.layerId] = area;
                } else if (shouldReplaceArea(area, existing)) {
                  areaIdsToDelete.add(existing.id);
                  toAreaByLayerId[area.layerId] = area;
                } else {
                  areaIdsToDelete.add(area.id);
                }
              }
              final areasToPut = <MapArea>[];
              for (final fromArea in fromAreas) {
                final existing = toAreaByLayerId[fromArea.layerId];
                if (existing == null) {
                  fromArea.tagId = toTag.id;
                  fromArea.mapId = toTag.mapId;
                  fromArea.name = toTag.name;
                  fromArea.colorValue = toTag.colorValue;
                  toAreaByLayerId[fromArea.layerId] = fromArea;
                  areasToPut.add(fromArea);
                } else if (shouldReplaceArea(fromArea, existing)) {
                  areaIdsToDelete.add(existing.id);
                  areasToPut.removeWhere((a) => a.id == existing.id);
                  fromArea.tagId = toTag.id;
                  fromArea.mapId = toTag.mapId;
                  fromArea.name = toTag.name;
                  fromArea.colorValue = toTag.colorValue;
                  toAreaByLayerId[fromArea.layerId] = fromArea;
                  areasToPut.add(fromArea);
                } else {
                  areaIdsToDelete.add(fromArea.id);
                }
              }
              if (areasToPut.isNotEmpty) {
                await isar.mapAreas.putAll(areasToPut);
              }
              if (areaIdsToDelete.isNotEmpty) {
                await isar.mapAreas
                    .deleteAll(areaIdsToDelete.toList(growable: false));
              }
            }
          } else {
            await isar.mapAreas.filter().tagIdEqualTo(fromTag.id).deleteAll();
          }

          await isar.tags.delete(fromTag.id);
        }
      });
    }

    if (outAreaSyncTagIds != null && tagsNeedingAreaSync.isNotEmpty) {
      for (final tag in tagsNeedingAreaSync) {
        if (demotedAreaTagIds.contains(tag.id)) continue;
        if (tag.dimension == TagDimension.area &&
            tag.id != Isar.autoIncrement) {
          outAreaSyncTagIds.add(tag.id);
        }
      }
    }

    final restoredSystemTagUuidsByMapId = <int, Set<String>>{};
    for (final tag in toPut) {
      if (tag.isSystem && tag.tagUuid.trim().isNotEmpty) {
        restoredSystemTagUuidsByMapId
            .putIfAbsent(tag.mapId, () => <String>{})
            .add(tag.tagUuid.trim());
      }
    }
    for (final tag in toCreate) {
      if (tag.isSystem && tag.tagUuid.trim().isNotEmpty) {
        restoredSystemTagUuidsByMapId
            .putIfAbsent(tag.mapId, () => <String>{})
            .add(tag.tagUuid.trim());
      }
    }

    if (demotedSystemTags.isNotEmpty ||
        builtinAreaKeysToMark.isNotEmpty ||
        restoredSystemTagUuidsByMapId.isNotEmpty) {
      final ensurer = SystemTagEnsurer(isar);
      for (final entry in demotedSystemTags) {
        await ensurer.markDeletedSystemTagUuid(entry.mapId, entry.oldUuid);
      }
      for (final entry in builtinAreaKeysToMark) {
        await ensurer.markDeletedBuiltinAreaKey(
          entry.mapId,
          entry.uuid,
          entry.layerName,
        );
      }
      for (final entry in restoredSystemTagUuidsByMapId.entries) {
        await ensurer.clearDeletedSystemTagUuids(entry.key, entry.value);
      }
    }

    if (preMergeObsoleteRecords.isNotEmpty) {
      final mapNameById = <int, String>{
        for (final map in context.mapByName.values) map.id: map.name.trim(),
      };
      final survivingLayerIdsByTagId = <int, Set<int?>>{};
      final tombstonesByKey = <String, LanSyncEntityTombstoneEntry>{};

      void putObsoleteTombstone(LanSyncEntityTombstoneEntry entry) {
        final dedupeKey =
            '${entry.entityType}|${normalizeMapNameKey(entry.mapName)}|${entry.entityKey}';
        final existing = tombstonesByKey[dedupeKey];
        if (existing == null || entry.deletedAt > existing.deletedAt) {
          tombstonesByKey[dedupeKey] = entry;
        }
      }

      for (final record in preMergeObsoleteRecords) {
        final finalSurvivor = resolveFinalTagTarget(record.survivor);
        if (record.oldUuid == finalSurvivor.tagUuid.trim()) continue;
        var mapName = mapNameById[record.mapId] ?? '';
        if (mapName.isEmpty) {
          final map = mapByIdCache[record.mapId] ??=
              await isar.gameMaps.get(record.mapId);
          mapName = map?.name.trim() ?? '';
          if (mapName.isNotEmpty) {
            mapNameById[record.mapId] = mapName;
          }
        }
        if (mapName.isEmpty) continue;

        final survivingLayerIds = survivingLayerIdsByTagId[finalSurvivor.id] ??
            await () async {
              if (finalSurvivor.dimension != TagDimension.area ||
                  demotedAreaTagIds.contains(finalSurvivor.id) ||
                  finalSurvivor.id == Isar.autoIncrement) {
                return const <int?>{};
              }
              final areas = await isar.mapAreas
                  .filter()
                  .tagIdEqualTo(finalSurvivor.id)
                  .findAll();
              return areas.map((a) => a.layerId).toSet();
            }();
        survivingLayerIdsByTagId[finalSurvivor.id] = survivingLayerIds;

        final deletedAreas = record.areas
            .where((a) => !survivingLayerIds.contains(a.layerId))
            .toList(growable: false);
        final deletedAtMs = finalSurvivor.updatedAt.millisecondsSinceEpoch;
        putObsoleteTombstone(
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: record.oldUuid,
            mapName: mapName,
            deletedAt: deletedAtMs,
            payload: {
              'tagUuid': record.oldUuid,
              'tagName': record.oldName,
              'dimension': record.oldDimension,
              'colorValue': record.oldColorValue,
              'deleteRelatedAreas': deletedAreas.isNotEmpty ||
                  (record.wasArea && survivingLayerIds.isEmpty),
            },
          ),
        );
        for (final area in deletedAreas) {
          putObsoleteTombstone(
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.area,
              entityKey: buildAreaTombstoneKey(
                tagUuid: record.oldUuid,
                layerName: area.layerName,
              ),
              mapName: mapName,
              deletedAt: deletedAtMs,
              payload: {
                'tagUuid': record.oldUuid,
                'tagName': record.oldName,
                'layerName': area.layerName,
              },
            ),
          );
        }
      }

      if (tombstonesByKey.isNotEmpty) {
        try {
          await LanSyncLocalStore()
              .upsertEntityTombstones(tombstonesByKey.values);
        } on MissingPluginException {
          // 忽略未挂载存储插件的纯本地测试环境
        }
      }
    }

    for (final entry in createdMappings) {
      recordTagIdMapping(entry.mapName, entry.sharedUuid, entry.tag.id);
    }

    // 对未按作用域命中的引用兜底按地图查 UUID 或无对应标签的区域语义，杜绝跨图误挂与区域孤立
    for (final ref in allowedRefs) {
      final scopedKey = scopedTagUuidKey(ref.mapName, ref.tagUuid);
      if (tagIdByUuid.containsKey(scopedKey)) continue;
      final map = context.mapByName[ref.mapName];
      if (map == null) continue;
      var local = context.findByMapAndUuid(map.id, ref.tagUuid) ??
          tagsByMapAndUuid['${map.id}|${ref.tagUuid}'] ??
          mergedTargetByMapAndOldUuid['${map.id}|${ref.tagUuid}'];
      if (local == null && !sharedTagScopedKeys.contains(scopedKey)) {
        final areaName = areaNameByScopedKey[scopedKey];
        if (areaName != null && areaName.isNotEmpty) {
          local = context.localBySemantic[
              semanticTagKey(map.id, TagDimension.area, areaName)];
        }
      }
      if (local != null) {
        recordTagIdMapping(ref.mapName, ref.tagUuid, local.id);
      }
    }

    final changedTagIds = <int>{
      ...toPut.map((e) => e.id),
      for (final merge in tagMerges) merge.fromTag.id,
    };
    onChangedCount?.call(changedTagIds.length + toCreate.length);
    return tagIdByUuid;
  }

  Future<void> upsertAreasForImport(
    PackagePreviewResult preview,
    Set<String> selectedTagUuids, {
    required Map<String, int> tagIdByUuid,
    required Map<String, ImportAreaConflictResolution> areaResolutions,
    Set<String>? allowedMapNames,
    Set<int>? areaSyncTagIds,
    void Function(int changedCount)? onChangedCount,
  }) async {
    final hasIncomingAreas =
        preview.areas.isNotEmpty && selectedTagUuids.isNotEmpty;
    final hasTagSyncIds = areaSyncTagIds != null && areaSyncTagIds.isNotEmpty;
    if (!hasIncomingAreas && !hasTagSyncIds) {
      onChangedCount?.call(0);
      return;
    }

    final changedAreaIds = <int>{};
    final phase1WrittenAreaIds = <int>{};
    final deleteAreaIds = <int>{};
    var extraNewCount = 0;

    if (hasIncomingAreas) {
      final mapNames = <String>{};
      for (final area in preview.areas) {
        final mapName = area.mapName.trim();
        if (!isMapNameAllowed(allowedMapNames, mapName)) {
          continue;
        }
        if (selectedTagUuids.contains(area.tagUuid.trim()) &&
            mapName.isNotEmpty) {
          mapNames.add(mapName);
        }
      }
      if (mapNames.isNotEmpty) {
        final mapByNormName =
            await buildGameMapByNormalizedName(isar, mapNames);
        final putAreas = <MapArea>[];
        final phase1Entries =
            <({MapArea area, bool isNew, bool countAsChange})>[];
        final restoredBuiltinAreasByMapId =
            <int, List<({String tagUuid, String layerName})>>{};
        final tagById = <int, Tag>{};

        void recordRestoredBuiltinArea(int mapId, Tag tag, MapLayer layer) {
          if (!tag.isSystem) return;
          final tagUuid = tag.tagUuid.trim();
          final layerName = layer.name.trim();
          if (tagUuid.isEmpty || layerName.isEmpty) return;
          restoredBuiltinAreasByMapId
              .putIfAbsent(
                  mapId, () => <({String tagUuid, String layerName})>[])
              .add((tagUuid: tagUuid, layerName: layerName));
        }

        final dedupedShared = <String, PackageAreaData>{};
        for (final area in preview.areas) {
          final mapName = area.mapName.trim();
          if (!isMapNameAllowed(allowedMapNames, mapName)) {
            continue;
          }
          if (!selectedTagUuids.contains(area.tagUuid.trim())) continue;
          final key =
              '${scopedTagUuidKey(area.mapName, area.tagUuid)}|${area.layerName.trim().toLowerCase()}';
          final previous = dedupedShared[key];
          if (previous == null || area.updatedAt >= previous.updatedAt) {
            dedupedShared[key] = area;
          }
        }

        final mergedCandidates = <String,
            ({
          PackageAreaData shared,
          String scopedKey,
          GameMap map,
          Tag finalTag,
          MapLayer layer,
          bool hasResolution,
        })>{};
        for (final shared in dedupedShared.values) {
          final scopedKey = scopedTagUuidKey(shared.mapName, shared.tagUuid);
          final tagId = tagIdByUuid[scopedKey] ?? tagIdByUuid[shared.tagUuid];
          if (tagId == null) continue;
          final map = mapByNormName[normalizeMapNameKey(shared.mapName)];
          if (map == null) continue;
          final finalTag = tagById[tagId] ?? await isar.tags.get(tagId);
          if (finalTag == null ||
              finalTag.mapId != map.id ||
              finalTag.dimension != TagDimension.area) {
            continue;
          }
          tagById[tagId] = finalTag;
          final layer =
              await resolveTargetLayerForImport(map, shared.layerName);
          if (layer == null ||
              (layer.name.trim().toLowerCase() !=
                      shared.layerName.trim().toLowerCase() &&
                  layer.name.trim() != shared.layerName.trim())) {
            continue;
          }
          // 归并同地图同标签同层候选，防止不同源 UUID 映射至同一标签时重复插库
          final tripleKey = '${map.id}|$tagId|${layer.id}';
          final hasResolution =
              (areaResolutions[scopedKey] ?? areaResolutions[shared.tagUuid]) !=
                  null;
          final previous = mergedCandidates[tripleKey];
          final shouldReplace = previous == null ||
              shared.updatedAt > previous.shared.updatedAt ||
              (shared.updatedAt == previous.shared.updatedAt &&
                  !previous.hasResolution);
          if (shouldReplace) {
            mergedCandidates[tripleKey] = (
              shared: shared,
              scopedKey: scopedKey,
              map: map,
              finalTag: finalTag,
              layer: layer,
              hasResolution: hasResolution,
            );
          }
        }

        for (final candidate in mergedCandidates.values) {
          final shared = candidate.shared;
          final scopedKey = candidate.scopedKey;
          final map = candidate.map;
          final finalTag = candidate.finalTag;
          final tagId = finalTag.id;
          final layer = candidate.layer;

          final existing = await isar.mapAreas
              .filter()
              .mapIdEqualTo(map.id)
              .tagIdEqualTo(tagId)
              .findAll();
          final layerId = layer.id;
          final sameLayer = existing
              .where((a) => a.layerId == layerId)
              .toList(growable: false);
          if (sameLayer.isEmpty) {
            final created = MapArea(
              name: finalTag.name,
              colorValue: finalTag.colorValue,
              strokes: shared.strokes,
              mapId: map.id,
              layerId: layerId,
              tagId: tagId,
              createdAt: readSafeDateTimeFromMs(shared.createdAt),
              updated: readSafeDateTimeFromMs(shared.updatedAt),
            );
            putAreas.add(created);
            phase1Entries
                .add((area: created, isNew: true, countAsChange: true));
            recordRestoredBuiltinArea(map.id, finalTag, layer);
            continue;
          }

          sameLayer.sort((a, b) {
            if (a.updatedAt.isAfter(b.updatedAt)) return -1;
            if (a.updatedAt.isBefore(b.updatedAt)) return 1;
            return b.id.compareTo(a.id);
          });
          final target = sameLayer.first;
          final resolution =
              areaResolutions[scopedKey] ?? areaResolutions[shared.tagUuid];
          final isEquivalent = isSharedAreaGeometryEquivalent(target, shared);
          if (isEquivalent) {
            if (resolution != ImportAreaConflictResolution.keepLocal &&
                shared.updatedAt > target.updatedAt.millisecondsSinceEpoch) {
              target.updatedAt = readSafeDateTimeFromMs(shared.updatedAt);
              putAreas.add(target);
              phase1Entries.add((
                area: target,
                isNew: false,
                countAsChange: sameLayer.length > 1,
              ));
              recordRestoredBuiltinArea(map.id, finalTag, layer);
              for (final duplicate in sameLayer.skip(1)) {
                deleteAreaIds.add(duplicate.id);
              }
            }
            continue;
          }
          const contentDifferent = true;
          final shouldApplyShared = resolution ==
                  ImportAreaConflictResolution.overwriteShared ||
              (resolution == null &&
                  shared.updatedAt > target.updatedAt.millisecondsSinceEpoch);
          if (!shouldApplyShared) {
            continue;
          }
          if (!shouldApplyIncomingUpdate(
            sharedUpdatedAtMs: shared.updatedAt,
            localUpdatedAtMs: target.updatedAt.millisecondsSinceEpoch,
            contentDifferent: contentDifferent,
          )) {
            continue;
          }
          target.name = finalTag.name;
          target.colorValue = finalTag.colorValue;
          target.strokes = shared.strokes;
          target.updatedAt = readSafeDateTimeFromMs(shared.updatedAt);
          putAreas.add(target);
          phase1Entries.add((area: target, isNew: false, countAsChange: true));
          recordRestoredBuiltinArea(map.id, finalTag, layer);
          for (final duplicate in sameLayer.skip(1)) {
            deleteAreaIds.add(duplicate.id);
          }
        }

        if (putAreas.isNotEmpty || deleteAreaIds.isNotEmpty) {
          await isar.writeTxn(() async {
            if (putAreas.isNotEmpty) {
              await isar.mapAreas.putAll(putAreas);
            }
            for (final id in deleteAreaIds) {
              await isar.mapAreas.delete(id);
            }
          });
          for (final entry in phase1Entries) {
            final id = entry.area.id;
            if (id != Isar.autoIncrement) {
              phase1WrittenAreaIds.add(id);
              if (entry.countAsChange) {
                changedAreaIds.add(id);
              }
            } else if (entry.isNew) {
              extraNewCount++;
            }
          }
          if (restoredBuiltinAreasByMapId.isNotEmpty) {
            final ensurer = SystemTagEnsurer(isar);
            for (final entry in restoredBuiltinAreasByMapId.entries) {
              await ensurer.clearDeletedBuiltinAreaKeys(entry.key, entry.value);
            }
          }
        }
      }
    }

    // 延后到区域冲突决议与几何落库之后再同步标签名/色，避免提前拉升 target.updatedAt 干扰第一阶段判定
    if (hasTagSyncIds) {
      final phase2PutAreas = <MapArea>[];
      final seenPhase2AreaIds = <int>{};
      for (final tagId in areaSyncTagIds) {
        if (tagId == Isar.autoIncrement) continue;
        final tag = await isar.tags.get(tagId);
        if (tag == null || tag.dimension != TagDimension.area) continue;
        final linkedAreas =
            await isar.mapAreas.filter().tagIdEqualTo(tagId).findAll();
        for (final area in linkedAreas) {
          if (deleteAreaIds.contains(area.id)) continue;
          final needsFieldSync =
              area.name != tag.name || area.colorValue != tag.colorValue;
          final needsTimestampCatchUp =
              phase1WrittenAreaIds.contains(area.id) &&
                  tag.updatedAt.isAfter(area.updatedAt);
          if (!needsFieldSync && !needsTimestampCatchUp) continue;
          if (needsFieldSync) {
            area.name = tag.name;
            area.colorValue = tag.colorValue;
          }
          if (tag.updatedAt.isAfter(area.updatedAt)) {
            area.updatedAt = tag.updatedAt;
          }
          if (seenPhase2AreaIds.add(area.id)) {
            phase2PutAreas.add(area);
          }
        }
      }
      if (phase2PutAreas.isNotEmpty) {
        await isar.writeTxn(() async {
          await isar.mapAreas.putAll(phase2PutAreas);
        });
        for (final area in phase2PutAreas) {
          if (area.id != Isar.autoIncrement) {
            changedAreaIds.add(area.id);
          }
        }
      }
    }

    onChangedCount?.call(changedAreaIds.length + extraNewCount);
  }
}
