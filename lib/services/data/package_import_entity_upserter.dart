import 'package:flutter/services.dart' show MissingPluginException;
import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../models/grenade_tag.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../favorite_folder_service.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../lan_sync/store/lan_sync_store_codec.dart';
import '../tag/system_tag_ensurer.dart';
import '../tag/tag_preset_resolver.dart';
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

    final defaultFolderKey =
        normalizeFolderNameKey(FavoriteFolderService.defaultFolderName);
    final referencedKeys = <String>{};
    final referencedRefsByKey = <String, PackageFavoriteFolderRef>{};
    final referencedMapNames = <String>{};
    final sharedByKey = <String, PackageFavoriteFolderData>{};
    for (final folder in preview.favoriteFolders) {
      final mapName = folder.mapName.trim();
      if (!isMapNameAllowed(allowedMapNames, mapName)) {
        continue;
      }
      final nameKey = effectiveFolderNameKey(folder.name, folder.nameKey);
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
      if (nameKey != defaultFolderKey &&
          normalizeFolderNameKey(folder.name) == defaultFolderKey) {
        continue;
      }
      final existing = sharedByKey[key];
      if (existing == null || folder.updatedAt >= existing.updatedAt) {
        sharedByKey[key] = folder;
      }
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

    final mapNames = <String>{
      ...sharedByKey.values.map((e) => e.mapName),
      ...referencedMapNames,
    };
    final mapByNormName = await buildGameMapByNormalizedName(isar, mapNames);
    final foldersByMapIdAndNameKey = await loadLocalFavoriteFoldersByMapAndKey(
      isar,
      mapByNormName.values,
    );

    final toCreate = <FavoriteFolder>[];
    final toUpdate = <FavoriteFolder>[];
    var changedUpdateCount = 0;
    final result = <String, int>{};

    for (final entry in sharedByKey.entries) {
      final shared = entry.value;
      final map = mapByNormName[normalizeMapNameKey(shared.mapName)];
      if (map == null) continue;

      final normalizedNameKey =
          effectiveFolderNameKey(shared.name, shared.nameKey);
      final localKey = '${map.id}|$normalizedNameKey';
      final local = foldersByMapIdAndNameKey[localKey];

      if (local == null) {
        final createdName = resolveImportedFavoriteFolderName(
          shared,
          normalizedNameKey,
        );
        final created = FavoriteFolder(
          mapId: map.id,
          name: createdName,
          nameKey: normalizedNameKey,
          sortOrder: shared.sortOrder,
          created: readSafeDateTimeFromMs(shared.createdAt),
          updated: readSafeDateTimeFromMs(shared.updatedAt),
        );
        toCreate.add(created);
        foldersByMapIdAndNameKey[localKey] = created;
        continue;
      }

      final nextName = resolveImportedFavoriteFolderName(
        shared,
        normalizedNameKey,
        fallbackName: local.name,
      );
      final contentDifferent = isFavoriteFolderContentDifferent(
        local,
        shared,
        normalizedNameKey,
      );
      if (contentDifferent) {
        if (shouldApplyIncomingUpdate(
          sharedUpdatedAtMs: shared.updatedAt,
          localUpdatedAtMs: local.updatedAt.millisecondsSinceEpoch,
          contentDifferent: true,
        )) {
          local.name = nextName;
          local.nameKey = normalizedNameKey;
          local.sortOrder = shared.sortOrder;
          local.updatedAt = readSafeDateTimeFromMs(shared.updatedAt);
          toUpdate.add(local);
          changedUpdateCount++;
        }
      } else if (preview.packageType == packageTypeLanSync &&
          shared.updatedAt > local.updatedAt.millisecondsSinceEpoch) {
        local.updatedAt = readSafeDateTimeFromMs(shared.updatedAt);
        toUpdate.add(local);
      }
    }

    if (toCreate.isNotEmpty || toUpdate.isNotEmpty) {
      await isar.writeTxn(() async {
        await isar.favoriteFolders.putAll([...toCreate, ...toUpdate]);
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

    onChangedCount?.call(toCreate.length + changedUpdateCount);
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
    final sharedByKey = <String, PackageImpactGroupData>{};
    for (final group in preview.impactGroups) {
      if (!isValidPackageImpactGroup(group)) continue;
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
      referencedKeys.add(key);
      final previous = sharedByKey[key];
      if (previous == null || group.updatedAt >= previous.updatedAt) {
        sharedByKey[key] = group;
      }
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

    final mapNames = <String>{
      ...sharedByKey.values.map((e) => e.mapName),
      ...referencedRefs.map((r) => r.mapName),
      ...(allowedMapNames ?? preview.grenadesByMap.keys),
    };
    final mapByNormName = await buildGameMapByNormalizedName(isar, mapNames);
    final layerIndex = await PackageLayerIndex.build(mapByNormName.values);
    final neededLayerIds = <int>{
      for (final shared in sharedByKey.values)
        if (layerIndex.resolveId(shared.mapName, shared.layerName)
            case final layerId?)
          layerId,
      for (final ref in referencedRefs)
        if (layerIndex.resolveId(ref.mapName, ref.layerName)
            case final layerId?)
          layerId,
    };
    final localBySemanticKey = await loadLocalImpactGroupsBySemanticKey(
      isar,
      neededLayerIds,
    );

    final toCreate = <ImpactGroup>[];
    final toUpdate = <ImpactGroup>[];
    var changedUpdateCount = 0;
    for (final entry in sharedByKey.entries) {
      final shared = entry.value;
      final local = localBySemanticKey[entry.key];
      if (local != null) {
        final contentDifferent = isImpactGroupContentDifferent(local, shared);
        if (contentDifferent) {
          if (shouldApplyIncomingUpdate(
            sharedUpdatedAtMs: shared.updatedAt,
            localUpdatedAtMs: local.updatedAt.millisecondsSinceEpoch,
            contentDifferent: contentDifferent,
          )) {
            local.name = shared.name;
            local.impactXRatio = shared.impactXRatio;
            local.impactYRatio = shared.impactYRatio;
            local.updatedAt = readSafeDateTimeFromMs(shared.updatedAt);
            toUpdate.add(local);
            changedUpdateCount++;
          }
        } else if (preview.packageType == packageTypeLanSync &&
            shared.updatedAt > local.updatedAt.millisecondsSinceEpoch) {
          local.updatedAt = readSafeDateTimeFromMs(shared.updatedAt);
          toUpdate.add(local);
        }
        continue;
      }
      final layer = layerIndex.resolve(shared.mapName, shared.layerName);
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
        await isar.impactGroups.putAll([...toCreate, ...toUpdate]);
      });
    }

    final result = <String, int>{};
    for (final key in referencedKeys) {
      final local = localBySemanticKey[key];
      if (local != null) {
        result[key] = local.id;
      }
    }
    onChangedCount?.call(toCreate.length + changedUpdateCount);
    return result;
  }

  Future<List<({String mapName, String tagUuid})>> _collectAllowedTagRefs(
    PackagePreviewResult preview,
    Set<String> targetUuids, {
    Set<String>? allowedMapNames,
    Set<String>? selectedUniqueIds,
  }) async {
    final normalizedTargets =
        targetUuids.map(normalizeTagUuid).where((e) => e.isNotEmpty).toSet();
    final seenScoped = <String>{};
    final refs = <({String mapName, String tagUuid})>[];

    void addRef(String rawMapName, String rawUuid) {
      final mapName = rawMapName.trim();
      final uuid = rawUuid.trim();
      if (mapName.isEmpty || uuid.isEmpty) return;
      if (!normalizedTargets.contains(normalizeTagUuid(uuid))) return;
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
    final tagMapIdsByUuid =
        indexLocalTagOwnershipAndRoles(allTags).tagMapIdsByUuid;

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
      final normalizedNew = normalizeTagUuid(newUuid);
      final normalizedOld = normalizeTagUuid(oldUuid ?? '');
      if (normalizedOld.isNotEmpty && normalizedOld != normalizedNew) {
        final oldKey = '$mapId|$normalizedOld';
        if (isSameTagInstance(context.localByMapAndUuid[oldKey], tag)) {
          context.localByMapAndUuid.remove(oldKey);
        }
      }
      if (normalizedNew.isNotEmpty) {
        context.localByMapAndUuid['$mapId|$normalizedNew'] = tag;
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
    final timestampOnlyTagIds = <int>{};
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
      int updatedAtMs,
      bool wasArea,
      bool wasSystemArea,
      String prevUuid,
    })>{};
    final demotedSystemTags = <({int mapId, String oldUuid})>[];
    final tagIdByUuid = <String, int>{};

    void recordTagIdMapping(String mapName, String uuid, int tagId) =>
        registerScopedTagMapValue(tagIdByUuid, mapName, uuid, tagId);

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
            updatedAtMs: target.updatedAt.millisecondsSinceEpoch,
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
        timestampOnlyTagIds.remove(target.id);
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
      final normTagUuid = normalizeTagUuid(tagUuid);
      final mapName = shared.mapName.trim();
      if (normTagUuid.isEmpty || mapName.isEmpty) continue;
      final sharedUpdatedAt = shared.updatedAt;
      final resolution =
          lookupScopedTagMapValue(tagResolutions, mapName, tagUuid);

      final map = context.mapByName[mapName];
      if (map == null) continue;

      final localByUuid = context.findByMapAndUuid(map.id, normTagUuid);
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
      final tagDifferent = isTagDifferent(localByUuid, shared);
      final shouldApplyShared = !isTamperingProtectedRole &&
          (resolution == ImportTagConflictResolution.shared ||
              (resolution == null &&
                  sharedUpdatedAt >
                      localByUuid.updatedAt.millisecondsSinceEpoch &&
                  tagDifferent));
      if (shouldApplyShared &&
          shouldApplyIncomingUpdate(
            sharedUpdatedAtMs: sharedUpdatedAt,
            localUpdatedAtMs: localByUuid.updatedAt.millisecondsSinceEpoch,
            contentDifferent: tagDifferent,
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
      } else if (!isTamperingProtectedRole &&
          preview.packageType == packageTypeLanSync &&
          !tagDifferent &&
          resolution != ImportTagConflictResolution.local &&
          sharedUpdatedAt > localByUuid.updatedAt.millisecondsSinceEpoch) {
        localByUuid.updatedAt = readSafeDateTimeFromMs(sharedUpdatedAt);
        toPut.add(localByUuid);
        if (localByUuid.id != Isar.autoIncrement) {
          timestampOnlyTagIds.add(localByUuid.id);
        }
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
      final fromUuid = normalizeTagUuid(fromTag.tagUuid);
      if (fromUuid.isNotEmpty) {
        mergedTargetByMapAndOldUuid['${fromTag.mapId}|$fromUuid'] = toTag;
        if (fromTag.isSystem) {
          demotedSystemTags.add((mapId: fromTag.mapId, oldUuid: fromUuid));
        }
        final mapUuidKey = '${fromTag.mapId}|$fromUuid';
        if (isSameTagInstance(context.localByMapAndUuid[mapUuidKey], fromTag)) {
          context.localByMapAndUuid.remove(mapUuidKey);
        }
        if (isSameTagInstance(context.localByUuid[fromUuid], fromTag)) {
          context.localByUuid.remove(fromUuid);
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
      int oldUpdatedAtMs,
      bool wasArea,
    })>[];
    for (final shared in unmatchedTags) {
      final tagUuid = shared.tagUuid.trim();
      final normTagUuid = normalizeTagUuid(tagUuid);
      final mapName = shared.mapName.trim();
      final sharedUpdatedAt = shared.updatedAt;
      final resolution =
          lookupScopedTagMapValue(tagResolutions, mapName, tagUuid);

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
        final canAdoptSharedUuid =
            canAdoptIncomingSharedTagUuid(tagMapIdsByUuid, normTagUuid, map.id);
        final normOldTagUuid = normalizeTagUuid(semanticTag.tagUuid);
        final contentDifferent = isSemanticTagDifferentOrAdoptable(
          semanticTag,
          shared,
          canAdoptSharedUuid: canAdoptSharedUuid,
        );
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
          final oldUpdatedAtMs = semanticTag.updatedAt.millisecondsSinceEpoch;
          final wasArea = semanticTag.dimension == TagDimension.area;
          var uuidChanged = false;
          if (canAdoptSharedUuid) {
            uuidChanged = normOldTagUuid != normTagUuid;
            semanticTag.tagUuid = tagUuid;
            tagMapIdsByUuid.putIfAbsent(normTagUuid, () => <int>{}).add(map.id);
            context.localByUuid[normTagUuid] = semanticTag;
            syncMapAndUuidCache(map.id, normTagUuid, semanticTag,
                oldUuid: normOldTagUuid);
            if (uuidChanged && oldTagUuid.isNotEmpty) {
              if (!isPendingCreate) {
                adoptedUuidReplacements.add((
                  target: semanticTag,
                  mapId: map.id,
                  oldUuid: oldTagUuid,
                  oldName: oldName,
                  oldDimension: oldDimension,
                  oldColorValue: oldColorValue,
                  oldUpdatedAtMs: oldUpdatedAtMs,
                  wasArea: wasArea,
                ));
              }
              if (!context.localByMapAndUuid
                  .containsKey('${map.id}|$normOldTagUuid')) {
                final oldOwners = tagMapIdsByUuid[normOldTagUuid];
                if (oldOwners != null) {
                  oldOwners.remove(map.id);
                  if (oldOwners.isEmpty) {
                    tagMapIdsByUuid.remove(normOldTagUuid);
                  }
                }
              }
              if (isSameTagInstance(
                  context.localByUuid[normOldTagUuid], semanticTag)) {
                context.localByUuid.remove(normOldTagUuid);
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

      // UUID 被他图或同图其他标签占用时分配新的随机 UUID，防止冲突
      var assignedUuid = tagUuid;
      var normAssignedUuid = normTagUuid;
      if (!canAdoptIncomingSharedTagUuid(
              tagMapIdsByUuid, normAssignedUuid, map.id) ||
          context.localByMapAndUuid
              .containsKey('${map.id}|$normAssignedUuid')) {
        do {
          assignedUuid = TagUuidService.newRandomUuid();
          normAssignedUuid = normalizeTagUuid(assignedUuid);
        } while (tagMapIdsByUuid.containsKey(normAssignedUuid));
      }
      tagMapIdsByUuid.putIfAbsent(normAssignedUuid, () => <int>{}).add(map.id);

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

    Future<List<({int? layerId, String layerName, int updatedAtMs})>>
        loadPreMergeAreaLayers(
      int tagId,
    ) async {
      if (tagId == Isar.autoIncrement) return const [];
      final linkedAreas =
          await isar.mapAreas.filter().tagIdEqualTo(tagId).findAll();
      final result = <({int? layerId, String layerName, int updatedAtMs})>[];
      for (final area in linkedAreas) {
        final layerName = await resolveLayerName(area.mapId, area.layerId);
        result.add((
          layerId: area.layerId,
          layerName: layerName,
          updatedAtMs: area.updatedAt.millisecondsSinceEpoch,
        ));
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
      int oldUpdatedAtMs,
      bool wasArea,
      List<({int? layerId, String layerName, int updatedAtMs})> areas,
    })>[];
    for (final merge in tagMerges) {
      final fromTag = merge.fromTag;
      final orig = originalTagMetaById[fromTag.id];
      final oldUuid = (orig?.prevUuid ?? fromTag.tagUuid).trim();
      final finalSurvivor = resolveFinalTagTarget(merge.toTag);
      if (oldUuid.isEmpty ||
          normalizeTagUuid(oldUuid) ==
              normalizeTagUuid(finalSurvivor.tagUuid)) {
        continue;
      }
      final wasArea = orig?.wasArea ?? (fromTag.dimension == TagDimension.area);
      final preAreas = wasArea
          ? await loadPreMergeAreaLayers(fromTag.id)
          : const <({int? layerId, String layerName, int updatedAtMs})>[];
      preMergeObsoleteRecords.add((
        survivor: finalSurvivor,
        mapId: fromTag.mapId,
        oldUuid: oldUuid,
        oldName: orig?.name ?? fromTag.name,
        oldDimension: orig?.dimension ?? fromTag.dimension,
        oldColorValue: orig?.colorValue ?? fromTag.colorValue,
        oldUpdatedAtMs:
            orig?.updatedAtMs ?? fromTag.updatedAt.millisecondsSinceEpoch,
        wasArea: wasArea,
        areas: preAreas,
      ));
    }
    for (final adopted in adoptedUuidReplacements) {
      final finalSurvivor = resolveFinalTagTarget(adopted.target);
      if (adopted.oldUuid.isEmpty ||
          normalizeTagUuid(adopted.oldUuid) ==
              normalizeTagUuid(finalSurvivor.tagUuid)) {
        continue;
      }
      final preAreas = adopted.wasArea
          ? await loadPreMergeAreaLayers(adopted.target.id)
          : const <({int? layerId, String layerName, int updatedAtMs})>[];
      preMergeObsoleteRecords.add((
        survivor: finalSurvivor,
        mapId: adopted.mapId,
        oldUuid: adopted.oldUuid,
        oldName: adopted.oldName,
        oldDimension: adopted.oldDimension,
        oldColorValue: adopted.oldColorValue,
        oldUpdatedAtMs: adopted.oldUpdatedAtMs,
        wasArea: adopted.wasArea,
        areas: preAreas,
      ));
    }

    if (toPut.isNotEmpty || toCreate.isNotEmpty || tagMerges.isNotEmpty) {
      await isar.writeTxn(() async {
        if (toPut.isNotEmpty || toCreate.isNotEmpty) {
          await isar.tags.putAll([...toPut, ...toCreate]);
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
              final areasByLayerId = <int?, List<MapArea>>{};
              for (final area in [...toAreas, ...fromAreas]) {
                areasByLayerId
                    .putIfAbsent(area.layerId, () => <MapArea>[])
                    .add(area);
              }
              final areasToPut = <MapArea>[];
              final areaIdsToDelete = <int>[];
              for (final layerAreas in areasByLayerId.values) {
                final winner = selectLatestMapArea(layerAreas);
                for (final area in layerAreas) {
                  if (area.id != winner.id) {
                    areaIdsToDelete.add(area.id);
                  }
                }
                if (winner.tagId != toTag.id) {
                  winner.tagId = toTag.id;
                  winner.mapId = toTag.mapId;
                  winner.name = toTag.name;
                  winner.colorValue = toTag.colorValue;
                  areasToPut.add(winner);
                }
              }
              if (areasToPut.isNotEmpty) {
                await isar.mapAreas.putAll(areasToPut);
              }
              if (areaIdsToDelete.isNotEmpty) {
                await isar.mapAreas.deleteAll(areaIdsToDelete);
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
    for (final tag in [...toPut, ...toCreate]) {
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
        final dedupeKey = LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
          entry.entityType,
          entry.entityKey,
          entry.mapName,
        );
        final existing = tombstonesByKey[dedupeKey];
        if (existing == null || entry.deletedAt > existing.deletedAt) {
          tombstonesByKey[dedupeKey] = entry;
        }
      }

      for (final record in preMergeObsoleteRecords) {
        final finalSurvivor = resolveFinalTagTarget(record.survivor);
        if (normalizeTagUuid(record.oldUuid) ==
            normalizeTagUuid(finalSurvivor.tagUuid)) {
          continue;
        }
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
        final areaTargetKeys = <String>[
          for (final area in deletedAreas)
            buildAreaTombstoneKey(
              tagUuid: record.oldUuid,
              layerName: area.layerName,
            ),
        ];
        final strictlyAfterMs = <int>[
          finalSurvivor.updatedAt.millisecondsSinceEpoch,
          if (record.oldUpdatedAtMs > 0) record.oldUpdatedAtMs,
          for (final area in record.areas)
            if (area.updatedAtMs > 0) area.updatedAtMs,
          if (tombstonesByKey[LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
            LanSyncEntityTombstoneType.tag,
            record.oldUuid,
            mapName,
          )]
              case final existingTagEntry?)
            existingTagEntry.deletedAt,
          for (final areaKey in areaTargetKeys)
            if (tombstonesByKey[
                    LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
              LanSyncEntityTombstoneType.area,
              areaKey,
              mapName,
            )]
                case final existingAreaEntry?)
              existingAreaEntry.deletedAt,
        ];
        final deletedAtMs =
            await LanSyncLocalStore().resolveMonotonicEntityTimestampMs(
          candidateMs: DateTime.now().millisecondsSinceEpoch,
          mapName: mapName,
          strictlyAfterMs: strictlyAfterMs,
          entityTypes: [
            LanSyncEntityTombstoneType.tag,
            if (areaTargetKeys.isNotEmpty) LanSyncEntityTombstoneType.area,
          ],
          entityKeys: [record.oldUuid, ...areaTargetKeys],
        );
        putObsoleteTombstone(
          buildTagTombstoneEntry(
            tagUuid: record.oldUuid,
            tagName: record.oldName,
            mapName: mapName,
            dimension: record.oldDimension,
            colorValue: record.oldColorValue,
            deleteRelatedAreas: deletedAreas.isNotEmpty ||
                (record.wasArea && survivingLayerIds.isEmpty),
            deletedAtMs: deletedAtMs,
          ),
        );
        for (final area in deletedAreas) {
          putObsoleteTombstone(
            buildAreaTombstoneEntry(
              tagUuid: record.oldUuid,
              tagName: record.oldName,
              mapName: mapName,
              layerName: area.layerName,
              deletedAtMs: deletedAtMs,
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
      final normRefUuid = normalizeTagUuid(ref.tagUuid);
      var local = context.findByMapAndUuid(map.id, normRefUuid) ??
          mergedTargetByMapAndOldUuid['${map.id}|$normRefUuid'];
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
      for (final tag in toPut)
        if (!timestampOnlyTagIds.contains(tag.id)) tag.id,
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

    final normalizedSelectedTagUuids = selectedTagUuids
        .map(normalizeTagUuid)
        .where((e) => e.isNotEmpty)
        .toSet();
    if (hasIncomingAreas) {
      final mapNames = <String>{};
      for (final area in preview.areas) {
        final mapName = area.mapName.trim();
        if (!isMapNameAllowed(allowedMapNames, mapName)) {
          continue;
        }
        if (normalizedSelectedTagUuids
                .contains(normalizeTagUuid(area.tagUuid)) &&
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

        final dedupedShared = dedupePackageAreasByScopedLayer(
          preview.areas,
          allowedMapNames: allowedMapNames,
          normalizedUsedUuids: normalizedSelectedTagUuids,
        );

        final mergedCandidates = <String,
            ({
          PackageAreaData shared,
          GameMap map,
          Tag finalTag,
          MapLayer layer,
          bool hasResolution,
        })>{};
        for (final shared in dedupedShared.values) {
          final tagId = lookupScopedTagMapValue(
              tagIdByUuid, shared.mapName, shared.tagUuid);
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
          final hasResolution = lookupScopedTagMapValue(
                areaResolutions,
                shared.mapName,
                shared.tagUuid,
              ) !=
              null;
          final previous = mergedCandidates[tripleKey];
          if (shouldPreferSharedAreaCandidate(
            candidate: shared,
            previous: previous?.shared,
            targetTagUuid: finalTag.tagUuid,
            candidateHasResolution: hasResolution,
            previousHasResolution: previous?.hasResolution ?? false,
          )) {
            mergedCandidates[tripleKey] = (
              shared: shared,
              map: map,
              finalTag: finalTag,
              layer: layer,
              hasResolution: hasResolution,
            );
          }
        }

        for (final candidate in mergedCandidates.values) {
          final shared = candidate.shared;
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

          final target = selectLatestMapArea(sameLayer);
          final resolution = lookupScopedTagMapValue(
            areaResolutions,
            shared.mapName,
            shared.tagUuid,
          );
          final isEquivalent = isSharedAreaGeometryEquivalent(target, shared);
          if (isEquivalent) {
            if (preview.packageType == packageTypeLanSync &&
                resolution != ImportAreaConflictResolution.keepLocal &&
                shared.updatedAt > target.updatedAt.millisecondsSinceEpoch) {
              target.updatedAt = readSafeDateTimeFromMs(shared.updatedAt);
              putAreas.add(target);
              phase1Entries.add((
                area: target,
                isNew: false,
                countAsChange: sameLayer.length > 1,
              ));
              recordRestoredBuiltinArea(map.id, finalTag, layer);
              for (final duplicate in sameLayer) {
                if (duplicate.id != target.id) deleteAreaIds.add(duplicate.id);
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
          for (final duplicate in sameLayer) {
            if (duplicate.id != target.id) deleteAreaIds.add(duplicate.id);
          }
        }

        if (putAreas.isNotEmpty || deleteAreaIds.isNotEmpty) {
          await isar.writeTxn(() async {
            if (putAreas.isNotEmpty) {
              await isar.mapAreas.putAll(putAreas);
            }
            if (deleteAreaIds.isNotEmpty) {
              await isar.mapAreas
                  .deleteAll(deleteAreaIds.toList(growable: false));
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
