import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../tag/tag_preset_resolver.dart';
import 'data_package_models.dart';
import 'data_sync_and_media_models.dart';
import 'lan_sync_package_builder.dart';
import 'package_sync_helpers.dart';

class PackageConflictCollector {
  final Isar isar;
  final LanSyncPackageBuilder lanSyncBuilder;

  PackageConflictCollector(this.isar, this.lanSyncBuilder);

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
        resolveImportAllowedMapNames(preview, selectedUniqueIds);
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
    final indexed = indexLocalTagOwnershipAndRoles(allTags);
    final tagMapIdsByUuid = indexed.tagMapIdsByUuid;
    final protectedRoleTagsByMapId = indexed.protectedRoleTagsByMapId;
    final conflicts = <TagConflictItem>[];
    final localTagByUuid = <String, Tag>{};
    final claimedLocalTagIds = <int>{};
    final unmatchedTags = <PackageTagData>[];

    // 先扫描同地图同 UUID 认领并模拟改名释放旧语义槽位，避免异 UUID 误报夺舍冲突
    final pendingSlotSyncs = <SimulatedTagSlotUpdate>[];
    for (final shared in scopedTags) {
      final uuid = shared.tagUuid.trim();
      final normUuid = normalizeTagUuid(uuid);
      final map = context.mapByName[shared.mapName.trim()];
      if (map == null) continue;
      final localByUuid = context.findByMapAndUuid(map.id, normUuid);
      if (localByUuid == null) {
        unmatchedTags.add(shared);
        continue;
      }
      if (localByUuid.id != Isar.autoIncrement) {
        claimedLocalTagIds.add(localByUuid.id);
      }
      registerScopedTagMapValue(
          localTagByUuid, shared.mapName, uuid, localByUuid);
      if (isTamperingProtectedBuiltinRoleTag(localByUuid, shared)) {
        continue;
      }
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
      final normUuid = normalizeTagUuid(uuid);
      final map = context.mapByName[shared.mapName.trim()]!;
      final semanticKey = semanticTagKey(map.id, shared.dimension, shared.name);
      final semanticTag = context.localBySemantic[semanticKey];
      if (semanticTag != null) {
        if (isProtectedBuiltinRoleTag(semanticTag)) {
          registerScopedTagMapValue(
            localTagByUuid,
            shared.mapName,
            uuid,
            semanticTag,
          );
          continue;
        }
        if (claimedLocalTagIds.contains(semanticTag.id)) continue;
        final canAdoptSharedUuid =
            canAdoptIncomingSharedTagUuid(tagMapIdsByUuid, normUuid, map.id);
        final contentDifferent = isSemanticTagDifferentOrAdoptable(
          semanticTag,
          shared,
          canAdoptSharedUuid: canAdoptSharedUuid,
        );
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
        continue;
      }
      final builtinRoleTag = findProtectedBuiltinRoleTagForShared(
        protectedRoleTagsByMapId[map.id] ?? const <Tag>[],
        shared,
      );
      if (builtinRoleTag != null) {
        registerScopedTagMapValue(
          localTagByUuid,
          shared.mapName,
          uuid,
          builtinRoleTag,
        );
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
        resolveImportAllowedMapNames(preview, selectedUniqueIds);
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

    final normalizedUsedUuids =
        usedUuids.map(normalizeTagUuid).where((e) => e.isNotEmpty).toSet();
    final dedupedShared = dedupePackageAreasByScopedLayer(
      preview.areas,
      allowedMapNames: allowedMapNames,
      normalizedUsedUuids: normalizedUsedUuids,
      requireNonEmptyFields: true,
    );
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
      final resolution =
          lookupScopedTagMapValue(tagResolutions, shared.mapName, uuid);
      final contentDifferent = isTagDifferent(localByUuid, shared);
      final isTamperingProtectedRole =
          isTamperingProtectedBuiltinRoleTag(localByUuid, shared);
      final shouldApplyShared = !isTamperingProtectedRole &&
          (resolution == ImportTagConflictResolution.shared ||
              (resolution == null &&
                  shared.updatedAt >
                      localByUuid.updatedAt.millisecondsSinceEpoch &&
                  contentDifferent));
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
    final layerIndex = await PackageLayerIndex.build(context.mapByName.values);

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
      final localTag =
          resolveLocalTagForSharedArea(context, map, area, sharedTag);
      if (localTag == null) continue;
      final resolvedTag = simResult.effectiveTarget(localTag);
      final finalDim =
          finalDimensionByTagId[resolvedTag.id] ?? resolvedTag.dimension;
      if (finalDim != TagDimension.area) continue;

      final trimmedLayer = area.layerName.trim();
      final layerId = layerIndex.resolveId(map.name, trimmedLayer);
      if (layerId == null) continue;

      final tripleKey = '${map.id}|${resolvedTag.id}|$layerId';
      final previous = mergedCandidates[tripleKey];
      if (shouldPreferSharedAreaCandidate(
        candidate: area,
        previous: previous?.area,
        targetTagUuid: resolvedTag.tagUuid,
      )) {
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
      final resolvedTag = candidate.resolvedTag;
      final target = await findLatestLocalMergedAreaOnLayer(
        isar,
        mapId: candidate.map.id,
        layerId: candidate.layerId,
        mergedTagIds: simResult.mergedGroupIds(resolvedTag.id),
        cache: existingAreasByMapAndTag,
      );
      if (target == null || isSharedAreaGeometryEquivalent(target, area)) {
        continue;
      }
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
        resolveImportAllowedMapNames(preview, selectedUniqueIds);
    final newerLocalGrenades = <GrenadePreviewItem>[];
    final skipItems = <GrenadePreviewItem>[];
    for (final mapItems in preview.grenadesByMap.values) {
      for (final item in mapItems) {
        if (!selectedUniqueIds.contains(item.uniqueId)) continue;
        if (item.status == ImportStatus.skip) {
          skipItems.add(item);
        }
      }
    }
    if (skipItems.isNotEmpty) {
      final skipRealUids = skipItems
          .map((e) => readTrimmedJsonString(e.rawData['uniqueId']))
          .where((e) => e.isNotEmpty)
          .toSet();
      final localByUid = skipRealUids.isEmpty
          ? const <String, GrenadePreviewItem>{}
          : await lanSyncBuilder
              .loadLocalGrenadePreviewItemsByUniqueIds(skipRealUids);
      final mapByNormName = <String, GameMap?>{};
      for (final item in skipItems) {
        final lookup = parseImportedGrenadeLookupFields(
          item.rawData,
          fallbackMapName: item.mapName,
          fallbackLayerName: item.layerName,
          fallbackTitle: item.title,
        );
        if (lookup.importedUniqueId != null) {
          final local = localByUid[lookup.importedUniqueId!];
          if (local != null && local.updatedAt.isAfter(item.updatedAt)) {
            newerLocalGrenades.add(item);
          }
          continue;
        }
        final rawMapName = readJsonString(
          item.rawData['mapName'],
          fallback: item.mapName,
        ).trim();
        final normMap = normalizeMapNameKey(rawMapName);
        if (normMap.isEmpty) continue;
        final map = mapByNormName.containsKey(normMap)
            ? mapByNormName[normMap]
            : (mapByNormName[normMap] =
                await findGameMapByNameIgnoreCase(isar, rawMapName));
        if (map == null) continue;
        final layer = await resolveTargetLayerForImport(map, lookup.layerName);
        if (layer == null) continue;
        final local = await findExistingGrenadeForImport(
          isar,
          layer,
          importedUniqueId: null,
          title: lookup.title,
          xRatio: lookup.xRatio,
          yRatio: lookup.yRatio,
        );
        if (local != null && local.updatedAt.isAfter(item.updatedAt)) {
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
        final local = localItems[tombstone.uniqueId];
        if (local == null) continue;
        final deletedAt = readSafeDateTimeFromMs(tombstone.deletedAt);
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
      final incomingGrenadeIntentByUid = buildIncomingFavoriteIntentByUid(
        preview,
        selectedUniqueIds,
        includeGrenadeTombstones: true,
        allowedMapNames: allowedMapNames,
      );
      final mapNames = favoriteFolderTombstones.map((e) => e.mapName).toSet();
      final mapByNormName = await buildGameMapByNormalizedName(isar, mapNames);
      final foldersByMapId = <int, List<FavoriteFolder>>{};
      for (final tombstone in favoriteFolderTombstones) {
        final map = mapByNormName[normalizeMapNameKey(tombstone.mapName)];
        final nameKey = normalizeFolderNameKey(
            readJsonString(tombstone.payload['nameKey']));
        final renamedToNameKey = normalizeFolderNameKey(
            readJsonString(tombstone.payload['renamedToNameKey']));
        if (map == null || nameKey.isEmpty || renamedToNameKey.isNotEmpty) {
          continue;
        }
        final folders = foldersByMapId[map.id] ??=
            await isar.favoriteFolders.filter().mapIdEqualTo(map.id).findAll();
        final local = folders
            .where(
              (folder) =>
                  effectiveFolderNameKey(folder.name, folder.nameKey) ==
                  nameKey,
            )
            .firstOrNull;
        if (local == null) continue;
        final deletedAt = readSafeDateTimeFromMs(tombstone.deletedAt);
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
            return !isGrenadeFavoriteOverriddenByIncoming(
              g,
              incomingIntentByUid: incomingGrenadeIntentByUid,
              currentFolderRefKey: currentFolderRefKey,
            );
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
