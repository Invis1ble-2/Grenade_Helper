import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../lan_sync/lan_sync_local_store.dart';
import 'data_package_models.dart';
import 'data_sync_and_media_models.dart';
import 'lan_sync_package_builder.dart';
import 'package_sync_helpers.dart';

class PackageConflictCollector {
  final Isar isar;
  final LanSyncPackageBuilder lanSyncBuilder;

  PackageConflictCollector(this.isar, this.lanSyncBuilder);

  Set<String>? _resolvePartialAllowedMaps(
    PackagePreviewResult preview,
    Set<String> selectedUniqueIds,
  ) {
    return resolveImportAllowedMapNames(preview, selectedUniqueIds);
  }

  Future<ImportConflictBundle> collectTagConflicts(
    PackagePreviewResult preview,
    Set<String> selectedUniqueIds, {
    ImportPackageMode? mode,
  }) async {
    final effectiveTags = collectEffectivePreviewTags(preview);
    if (preview.schemaVersion < 2 || effectiveTags.isEmpty) {
      return const ImportConflictBundle(tagConflicts: [], localTagByUuid: {});
    }

    final allowedMapNames =
        _resolvePartialAllowedMaps(preview, selectedUniqueIds);
    final usedUuids = collectImportTagUuids(
      preview,
      selectedUniqueIds,
      allowedMapNames: allowedMapNames,
    );
    final scopedTags = collectScopedImportTags(
      preview,
      usedUuids,
      allowedMapNames: allowedMapNames,
    );
    if (scopedTags.isEmpty) {
      return const ImportConflictBundle(tagConflicts: [], localTagByUuid: {});
    }

    final tagMapNames = scopedTags
        .map((e) => e.mapName.trim())
        .where((e) => e.isNotEmpty)
        .toSet();
    final context = await buildLocalTagContext(isar, tagMapNames);
    final allTags = await isar.tags.where().findAll();
    final tagMapIdsByUuid = <String, Set<int>>{};
    for (final tag in allTags) {
      final uuid = tag.tagUuid.trim();
      if (uuid.isEmpty) continue;
      tagMapIdsByUuid.putIfAbsent(uuid, () => <int>{}).add(tag.mapId);
    }
    final conflicts = <TagConflictItem>[];
    final localTagByUuid = <String, Tag>{};
    final claimedLocalTagIds = <int>{};
    final unmatchedTags = <PackageTagData>[];

    // 先扫描同地图同 UUID 认领并模拟改名释放旧语义槽位，避免异 UUID 误报夺舍冲突
    final pendingSlotSyncs = <SimulatedTagSlotUpdate>[];
    for (final shared in scopedTags) {
      final uuid = shared.tagUuid.trim();
      final map = context.mapByName[shared.mapName.trim()];
      if (map == null) continue;
      final localByUuid = context.findByMapAndUuid(map.id, uuid);
      if (localByUuid == null) {
        unmatchedTags.add(shared);
        continue;
      }
      if (localByUuid.id != Isar.autoIncrement) {
        claimedLocalTagIds.add(localByUuid.id);
      }
      localTagByUuid[scopedTagUuidKey(shared.mapName, uuid)] = localByUuid;
      localTagByUuid.putIfAbsent(uuid, () => localByUuid);
      final contentDifferent = isTagDifferent(localByUuid, shared);
      if (requiresManualConflictResolution(
        sharedUpdatedAtMs: shared.updatedAt,
        localUpdatedAtMs: localByUuid.updatedAt.millisecondsSinceEpoch,
        contentDifferent: contentDifferent,
      )) {
        conflicts.add(TagConflictItem(
          type: TagConflictType.uuidMismatch,
          sharedTag: shared,
          localTag: localByUuid,
        ));
      } else if (shared.updatedAt >
              localByUuid.updatedAt.millisecondsSinceEpoch &&
          contentDifferent) {
        pendingSlotSyncs.add((
          mapId: map.id,
          localByUuid: localByUuid,
          shared: shared,
        ));
      }
    }
    simulateTagSlotSyncAndMerges(context, pendingSlotSyncs);

    for (final shared in unmatchedTags) {
      final uuid = shared.tagUuid.trim();
      final map = context.mapByName[shared.mapName.trim()]!;
      final semanticKey = semanticTagKey(map.id, shared.dimension, shared.name);
      final semanticTag = context.localBySemantic[semanticKey];
      if (semanticTag != null) {
        if (claimedLocalTagIds.contains(semanticTag.id)) continue;
        final owners = tagMapIdsByUuid[uuid];
        final canAdoptSharedUuid =
            !(owners != null && owners.any((id) => id != map.id));
        final contentDifferent = isTagDifferent(semanticTag, shared) ||
            (canAdoptSharedUuid && semanticTag.tagUuid != uuid);
        if (requiresManualConflictResolution(
          sharedUpdatedAtMs: shared.updatedAt,
          localUpdatedAtMs: semanticTag.updatedAt.millisecondsSinceEpoch,
          contentDifferent: contentDifferent,
        )) {
          conflicts.add(TagConflictItem(
            type: TagConflictType.semanticMatch,
            sharedTag: shared,
            localTag: semanticTag,
          ));
        }
      }
    }

    return ImportConflictBundle(
      tagConflicts: conflicts,
      localTagByUuid: localTagByUuid,
    );
  }

  Future<List<AreaConflictGroup>> collectAreaConflicts(
    PackagePreviewResult preview,
    Set<String> selectedUniqueIds, {
    required Map<String, ImportTagConflictResolution> tagResolutions,
    ImportPackageMode? mode,
  }) async {
    if (preview.schemaVersion < 2 || preview.areas.isEmpty) {
      return const [];
    }

    final allowedMapNames =
        _resolvePartialAllowedMaps(preview, selectedUniqueIds);
    if (allowedMapNames != null && allowedMapNames.isEmpty) {
      return const [];
    }
    final usedUuids = collectImportTagUuids(
      preview,
      selectedUniqueIds,
      allowedMapNames: allowedMapNames,
    );
    if (usedUuids.isEmpty) {
      return const [];
    }

    final dedupedShared = <String, PackageAreaData>{};
    for (final area in preview.areas) {
      final mapName = area.mapName.trim();
      final tagUuid = area.tagUuid.trim();
      final layerName = area.layerName.trim();
      if (mapName.isEmpty || tagUuid.isEmpty || layerName.isEmpty) continue;
      if (!isMapNameAllowed(allowedMapNames, mapName)) continue;
      if (!usedUuids.contains(tagUuid)) continue;
      final key =
          '${scopedTagUuidKey(mapName, tagUuid)}|${layerName.toLowerCase()}';
      final previous = dedupedShared[key];
      if (previous == null || area.updatedAt >= previous.updatedAt) {
        dedupedShared[key] = area;
      }
    }
    if (dedupedShared.isEmpty) return const [];

    final effectiveTags = collectEffectivePreviewTags(preview);
    final sharedTagByScopedKey = <String, PackageTagData>{
      for (final tag in effectiveTags)
        scopedTagUuidKey(tag.mapName, tag.tagUuid): tag,
    };
    final scopedTags = collectScopedImportTags(
      preview,
      usedUuids,
      allowedMapNames: allowedMapNames,
    );
    final areaMapNames = <String>{
      for (final area in dedupedShared.values)
        if (area.mapName.trim().isNotEmpty) area.mapName.trim(),
      for (final tag in scopedTags)
        if (tag.mapName.trim().isNotEmpty) tag.mapName.trim(),
    };
    final context = await buildLocalTagContext(isar, areaMapNames);
    final finalDimensionByTagId = <int, int>{};
    final pendingSlotSyncs = <SimulatedTagSlotUpdate>[];
    for (final shared in scopedTags) {
      final uuid = shared.tagUuid.trim();
      final map = context.mapByName[shared.mapName.trim()];
      if (uuid.isEmpty || map == null) continue;
      final localByUuid = context.findByMapAndUuid(map.id, uuid);
      if (localByUuid == null) continue;
      final scopedKey = scopedTagUuidKey(shared.mapName, uuid);
      final resolution = tagResolutions[scopedKey] ?? tagResolutions[uuid];
      final contentDifferent = isTagDifferent(localByUuid, shared);
      final shouldApplyShared = resolution ==
              ImportTagConflictResolution.shared ||
          (resolution == null &&
              shared.updatedAt > localByUuid.updatedAt.millisecondsSinceEpoch &&
              contentDifferent);
      final willApply = shouldApplyShared &&
          shouldApplyIncomingUpdate(
            sharedUpdatedAtMs: shared.updatedAt,
            localUpdatedAtMs: localByUuid.updatedAt.millisecondsSinceEpoch,
            contentDifferent: contentDifferent,
          );
      finalDimensionByTagId[localByUuid.id] =
          willApply ? shared.dimension : localByUuid.dimension;
      if (willApply) {
        pendingSlotSyncs.add((
          mapId: map.id,
          localByUuid: localByUuid,
          shared: shared,
        ));
      }
    }
    final simResult = simulateTagSlotSyncAndMerges(context, pendingSlotSyncs);

    final layerIdByMapAndName = <String, int>{};
    final layerIdByNormMapAndLowerName = <String, int>{};
    final seenMapIds = <int>{};
    for (final map in context.mapByName.values) {
      if (!seenMapIds.add(map.id)) continue;
      final normMap = normalizeMapNameKey(map.name);
      await map.layers.load();
      for (final layer in map.layers) {
        layerIdByMapAndName['$normMap|${layer.name.trim()}'] = layer.id;
        layerIdByNormMapAndLowerName[
            '$normMap|${layer.name.trim().toLowerCase()}'] = layer.id;
      }
    }

    final mergedCandidates = <String,
        ({
      PackageAreaData area,
      String scopedKey,
      String mapName,
      String trimmedLayer,
      GameMap map,
      Tag resolvedTag,
      PackageTagData? sharedTag,
      int layerId,
    })>{};
    for (final area in dedupedShared.values) {
      final mapName = area.mapName.trim();
      final tagUuid = area.tagUuid.trim();
      final map = context.mapByName[mapName];
      if (map == null) continue;

      final scopedKey = scopedTagUuidKey(mapName, tagUuid);
      final sharedTag = sharedTagByScopedKey[scopedKey];
      Tag? localTag = context.findByMapAndUuid(map.id, tagUuid);

      if (localTag == null) {
        Tag? semanticTag;
        if (sharedTag != null) {
          semanticTag = context.localBySemantic[
              semanticTagKey(map.id, sharedTag.dimension, sharedTag.name)];
        } else if (area.name.trim().isNotEmpty) {
          semanticTag = context.localBySemantic[
              semanticTagKey(map.id, TagDimension.area, area.name)];
        }
        if (semanticTag != null) {
          // 无论是否存在标签冲突决议覆盖，语义匹配标签都会在导入时复用，需一并检查区域冲突
          localTag = semanticTag;
        }
      }
      if (localTag == null) continue;
      final resolvedTag = simResult.effectiveTarget(localTag);
      final finalDim =
          finalDimensionByTagId[resolvedTag.id] ?? resolvedTag.dimension;
      if (finalDim != TagDimension.area) continue;

      final normMap = normalizeMapNameKey(map.name);
      final trimmedLayer = area.layerName.trim();
      final layerId = layerIdByMapAndName['$normMap|$trimmedLayer'] ??
          layerIdByNormMapAndLowerName[
              '$normMap|${trimmedLayer.toLowerCase()}'];
      if (layerId == null) continue;

      final tripleKey = '${map.id}|${resolvedTag.id}|$layerId';
      final previous = mergedCandidates[tripleKey];
      final shouldReplace = previous == null ||
          area.updatedAt > previous.area.updatedAt ||
          (area.updatedAt == previous.area.updatedAt &&
              tagUuid == resolvedTag.tagUuid.trim() &&
              previous.area.tagUuid.trim() != resolvedTag.tagUuid.trim());
      if (shouldReplace) {
        mergedCandidates[tripleKey] = (
          area: area,
          scopedKey: scopedKey,
          mapName: mapName,
          trimmedLayer: trimmedLayer,
          map: map,
          resolvedTag: resolvedTag,
          sharedTag: sharedTag,
          layerId: layerId,
        );
      }
    }

    final existingAreasByMapAndTag = <String, List<MapArea>>{};
    final groupRecords = <String,
        ({
      String tagUuid,
      String tagName,
      String mapName,
      Set<String> layers,
    })>{};

    for (final candidate in mergedCandidates.values) {
      final area = candidate.area;
      final map = candidate.map;
      final resolvedTag = candidate.resolvedTag;
      final layerId = candidate.layerId;
      final existingAreas = <MapArea>[];
      for (final memberTagId in simResult.mergedGroupIds(resolvedTag.id)) {
        final cacheKey = '${map.id}|$memberTagId';
        final list = existingAreasByMapAndTag[cacheKey] ??
            await isar.mapAreas
                .filter()
                .mapIdEqualTo(map.id)
                .tagIdEqualTo(memberTagId)
                .findAll();
        existingAreasByMapAndTag[cacheKey] = list;
        existingAreas.addAll(list);
      }

      final sameLayerAreas = existingAreas
          .where((a) => a.layerId == layerId)
          .toList(growable: false);
      if (sameLayerAreas.isEmpty) continue;

      sameLayerAreas.sort((a, b) {
        if (a.updatedAt.isAfter(b.updatedAt)) return -1;
        if (a.updatedAt.isBefore(b.updatedAt)) return 1;
        return b.id.compareTo(a.id);
      });
      final target = sameLayerAreas.first;
      if (isSharedAreaEquivalent(target, area)) continue;
      if (!requiresManualConflictResolution(
        sharedUpdatedAtMs: area.updatedAt,
        localUpdatedAtMs: target.updatedAt.millisecondsSinceEpoch,
        contentDifferent: true,
      )) {
        continue;
      }

      final sharedTag = candidate.sharedTag;
      final tagName = (sharedTag != null && sharedTag.name.trim().isNotEmpty)
          ? sharedTag.name
          : (area.name.trim().isNotEmpty ? area.name.trim() : resolvedTag.name);
      final resolvedMapName =
          (sharedTag != null && sharedTag.mapName.trim().isNotEmpty)
              ? sharedTag.mapName
              : candidate.mapName;
      final group = groupRecords.putIfAbsent(
        candidate.scopedKey,
        () => (
          tagUuid: area.tagUuid.trim(),
          tagName: tagName,
          mapName: resolvedMapName,
          layers: <String>{},
        ),
      );
      group.layers.add(candidate.trimmedLayer);
    }

    final groups = <AreaConflictGroup>[
      for (final record in groupRecords.values)
        AreaConflictGroup(
          tagUuid: record.tagUuid,
          tagName: record.tagName,
          mapName: record.mapName,
          layers: (record.layers.toList()..sort()),
        ),
    ];
    groups.sort((a, b) {
      final mapCompare = a.mapName.compareTo(b.mapName);
      return mapCompare != 0 ? mapCompare : a.tagName.compareTo(b.tagName);
    });
    return groups;
  }

  Future<ImportConflictNotice> collectImportConflictNotice(
    PackagePreviewResult preview,
    Set<String> selectedUniqueIds, {
    ImportPackageMode mode = ImportPackageMode.normal,
  }) async {
    final allowAppliedTombstones =
        mode == ImportPackageMode.lanSync && preview.canApplyTombstones;
    final allowedMapNames =
        _resolvePartialAllowedMaps(preview, selectedUniqueIds);
    final newerLocalGrenades = <GrenadePreviewItem>[];
    for (final mapItems in preview.grenadesByMap.values) {
      for (final item in mapItems) {
        if (!selectedUniqueIds.contains(item.uniqueId)) continue;
        if (item.status == ImportStatus.skip) {
          newerLocalGrenades.add(item);
        }
      }
    }

    final newerLocalDeleteConflicts = <GrenadePreviewItem>[];
    final allowedGrenadeTombstones = allowAppliedTombstones
        ? preview.grenadeTombstones
            .where((t) => isMapNameAllowed(allowedMapNames, t.mapName))
            .toList(growable: false)
        : const <PackageGrenadeTombstoneData>[];
    if (allowedGrenadeTombstones.isNotEmpty) {
      final localItems =
          await lanSyncBuilder.loadLocalGrenadePreviewItemsByUniqueIds(
        allowedGrenadeTombstones.map((e) => e.uniqueId),
      );
      for (final tombstone in allowedGrenadeTombstones) {
        if (!isMapNameAllowed(allowedMapNames, tombstone.mapName)) continue;
        final local = localItems[tombstone.uniqueId];
        if (local == null) continue;
        final deletedAt =
            DateTime.fromMillisecondsSinceEpoch(tombstone.deletedAt);
        if (local.updatedAt.isAfter(deletedAt)) {
          newerLocalDeleteConflicts.add(local);
        }
      }
    }

    final newerLocalFavoriteFolderDeletes = <String>[];
    final favoriteFolderTombstones = allowAppliedTombstones
        ? preview.entityTombstones
            .where((e) =>
                e.entityType == LanSyncEntityTombstoneType.favoriteFolder &&
                isMapNameAllowed(allowedMapNames, e.mapName))
            .toList(growable: false)
        : const <PackageEntityTombstoneData>[];
    if (favoriteFolderTombstones.isNotEmpty) {
      final incomingGrenadeIntentByUid =
          buildIncomingFavoriteIntentByUid(preview, selectedUniqueIds);
      final mapNames = favoriteFolderTombstones.map((e) => e.mapName).toSet();
      final mapByNormName = await buildGameMapByNormalizedName(isar, mapNames);
      final foldersByMapId = <int, List<FavoriteFolder>>{};
      for (final tombstone in favoriteFolderTombstones) {
        if (!isMapNameAllowed(allowedMapNames, tombstone.mapName)) continue;
        final map = mapByNormName[normalizeMapNameKey(tombstone.mapName)];
        final nameKey = normalizeFolderNameKey(
            tombstone.payload['nameKey'] as String? ?? '');
        final renamedToNameKey = normalizeFolderNameKey(
            tombstone.payload['renamedToNameKey'] as String? ?? '');
        if (map == null || nameKey.isEmpty || renamedToNameKey.isNotEmpty) {
          continue;
        }
        final folders = foldersByMapId[map.id] ??=
            await isar.favoriteFolders.filter().mapIdEqualTo(map.id).findAll();
        final local = folders.where((folder) {
          final localKey = folder.nameKey.trim().isEmpty
              ? normalizeFolderNameKey(folder.name)
              : normalizeFolderNameKey(folder.nameKey);
          return localKey == nameKey;
        }).firstOrNull;
        if (local == null) continue;
        final deletedAt =
            DateTime.fromMillisecondsSinceEpoch(tombstone.deletedAt);
        var hasNewerLocalConflict = local.updatedAt.isAfter(deletedAt);
        if (!hasNewerLocalConflict) {
          final currentFolderRefKey = favoriteFolderRefKey(
            mapName: map.name,
            nameKey: nameKey,
          );
          final folderGrenades = await isar.grenades
              .filter()
              .favoriteFolderIdEqualTo(local.id)
              .findAll();
          hasNewerLocalConflict = folderGrenades.any((g) {
            if (!g.isFavorite || !g.updatedAt.isAfter(deletedAt)) {
              return false;
            }
            final uid = (g.uniqueId ?? '').trim();
            final incoming =
                uid.isEmpty ? null : incomingGrenadeIntentByUid[uid];
            final overriddenByPackage = incoming != null &&
                incoming.updatedAtMs >= g.updatedAt.millisecondsSinceEpoch &&
                (!incoming.isFavorite ||
                    incoming.folderRefKey != currentFolderRefKey);
            return !overriddenByPackage;
          });
        }
        if (hasNewerLocalConflict) {
          newerLocalFavoriteFolderDeletes
              .add('${tombstone.mapName} / ${local.name}');
        }
      }
    }

    return ImportConflictNotice(
      newerLocalGrenades: newerLocalGrenades,
      newerLocalDeleteConflicts: newerLocalDeleteConflicts,
      newerLocalFavoriteFolderDeletes: newerLocalFavoriteFolderDeletes,
    );
  }
}
