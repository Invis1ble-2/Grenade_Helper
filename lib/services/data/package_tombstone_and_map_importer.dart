import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../data/builtin_maps.dart';
import '../../models.dart';
import '../../models/grenade_tag.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../../widgets/tag_editor/tag_role_helpers.dart';
import '../favorite_folder_service.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../lan_sync/store/lan_sync_store_codec.dart';
import '../tag/system_tag_ensurer.dart';
import 'data_package_models.dart';
import 'data_sync_and_media_models.dart';
import 'media_cleanup_delegate.dart';
import 'package_archive_codec.dart';
import 'package_sync_helpers.dart';

typedef MaterializedMediaRecord = ({
  String cacheKey,
  String savePath,
  bool hadPreviousCacheEntry,
  String? previousCachePath,
});

class PreparedGrenadeTombstones {
  final List<Grenade> grenadesToDelete;
  final Set<int> deletedGrenadeIds;
  final Map<String, LanSyncGrenadeTombstoneEntry> pendingByUniqueId;
  final int skippedCount;

  const PreparedGrenadeTombstones({
    required this.grenadesToDelete,
    required this.deletedGrenadeIds,
    required this.pendingByUniqueId,
    required this.skippedCount,
  });

  static const empty = PreparedGrenadeTombstones(
    grenadesToDelete: <Grenade>[],
    deletedGrenadeIds: <int>{},
    pendingByUniqueId: <String, LanSyncGrenadeTombstoneEntry>{},
    skippedCount: 0,
  );
}

class PendingEntityTombstoneSideEffects {
  final List<LanSyncEntityTombstoneEntry> entityTombstones =
      <LanSyncEntityTombstoneEntry>[];
  final List<({int mapId, String tagUuid})> deletedSystemTags =
      <({int mapId, String tagUuid})>[];
  final List<({int mapId, String tagUuid, String layerName})>
      deletedBuiltinAreas =
      <({int mapId, String tagUuid, String layerName})>[];

  bool get isEmpty =>
      entityTombstones.isEmpty &&
      deletedSystemTags.isEmpty &&
      deletedBuiltinAreas.isEmpty;
}

class _PlannedMapWrite {
  final GameMap map;
  final bool saveMap;
  final List<MapLayer> layersToCreate;
  final List<MapLayer> layersToUpdate;

  const _PlannedMapWrite({
    required this.map,
    required this.saveMap,
    required this.layersToCreate,
    required this.layersToUpdate,
  });
}

class PreparedMapUpsertBatch {
  final List<_PlannedMapWrite> _writes;
  final List<MaterializedMediaRecord> newlyCreatedMedias;
  final Set<String> replacedAssetPaths;
  final Map<String, String> importedMediaPathCache;

  const PreparedMapUpsertBatch._({
    required List<_PlannedMapWrite> writes,
    required this.newlyCreatedMedias,
    required this.replacedAssetPaths,
    required this.importedMediaPathCache,
  }) : _writes = writes;

  static final empty = PreparedMapUpsertBatch._(
    writes: const <_PlannedMapWrite>[],
    newlyCreatedMedias: const <MaterializedMediaRecord>[],
    replacedAssetPaths: const <String>{},
    importedMediaPathCache: const <String, String>{},
  );

  bool get hasWrites => _writes.isNotEmpty;
}

class PackageTombstoneAndMapImporter {
  final Isar isar;
  final MediaCleanupDelegate mediaCleanupDelegate;

  PackageTombstoneAndMapImporter(this.isar, this.mediaCleanupDelegate);

  static Future<void> rollbackMaterializedMedias(
    List<MaterializedMediaRecord> records,
    Map<String, String> importedMediaPathCache,
  ) async {
    for (final record in records.reversed) {
      if (record.cacheKey.isNotEmpty &&
          importedMediaPathCache[record.cacheKey] == record.savePath) {
        if (record.hadPreviousCacheEntry && record.previousCachePath != null) {
          importedMediaPathCache[record.cacheKey] = record.previousCachePath!;
        } else {
          importedMediaPathCache.remove(record.cacheKey);
        }
      }
      await MediaCleanupDelegate.deleteMediaFile(record.savePath);
    }
  }

  Future<PreparedGrenadeTombstones> prepareGrenadeTombstones(
    PackagePreviewResult preview, {
    Set<String>? allowedMapNames,
  }) async {
    if (preview.grenadeTombstones.isEmpty) {
      return PreparedGrenadeTombstones.empty;
    }

    final allGrenades = await isar.grenades.where().findAll();
    final grenadeByUniqueId = <String, Grenade>{};
    for (final grenade in allGrenades) {
      final uniqueId = (grenade.uniqueId ?? '').trim();
      if (uniqueId.isNotEmpty) {
        grenadeByUniqueId[uniqueId] = grenade;
      }
    }

    final toDelete = <Grenade>[];
    final seenDeleteIds = <int>{};
    final pendingByUniqueId = <String, LanSyncGrenadeTombstoneEntry>{};
    var skippedCount = 0;
    for (final tombstone in preview.grenadeTombstones) {
      final uniqueId = tombstone.uniqueId.trim();
      final mapName = tombstone.mapName.trim();
      if (!isMapNameAllowed(allowedMapNames, mapName)) continue;
      final grenade = uniqueId.isEmpty ? null : grenadeByUniqueId[uniqueId];
      if (grenade != null) {
        final deletedAt = readSafeDateTimeFromMs(tombstone.deletedAt);
        if (grenade.updatedAt.isAfter(deletedAt)) {
          skippedCount++;
          continue;
        }
        if (seenDeleteIds.add(grenade.id)) {
          toDelete.add(grenade);
        }
      }
      if (uniqueId.isNotEmpty && mapName.isNotEmpty) {
        final previous = pendingByUniqueId[uniqueId];
        if (previous == null || tombstone.deletedAt > previous.deletedAt) {
          pendingByUniqueId[uniqueId] = LanSyncGrenadeTombstoneEntry(
            uniqueId: uniqueId,
            mapName: mapName,
            deletedAt: tombstone.deletedAt,
          );
        }
      }
    }

    return PreparedGrenadeTombstones(
      grenadesToDelete: toDelete,
      deletedGrenadeIds: seenDeleteIds,
      pendingByUniqueId: pendingByUniqueId,
      skippedCount: skippedCount,
    );
  }

  Future<void> persistPreparedGrenadeTombstones(
    Map<String, LanSyncGrenadeTombstoneEntry> pendingByUniqueId,
  ) async {
    if (pendingByUniqueId.isEmpty) return;
    final store = LanSyncLocalStore();
    final existing = await store.loadGrenadeTombstones(
      uniqueIds: pendingByUniqueId.keys,
    );
    final toPersist = pendingByUniqueId.values.where((entry) {
      final local = existing[entry.uniqueId];
      return local == null || entry.deletedAt > local.deletedAt;
    }).toList(growable: false);
    if (toPersist.isNotEmpty) {
      await store.upsertGrenadeTombstones(toPersist);
    }
  }

  Future<({int deletedCount, int skippedCount})> applyGrenadeTombstones(
    PackagePreviewResult preview, {
    Set<String>? allowedMapNames,
  }) async {
    final prepared = await prepareGrenadeTombstones(
      preview,
      allowedMapNames: allowedMapNames,
    );
    if (prepared.grenadesToDelete.isEmpty &&
        prepared.pendingByUniqueId.isEmpty) {
      return (deletedCount: 0, skippedCount: prepared.skippedCount);
    }

    final deletedCount = await mediaCleanupDelegate.deleteGrenades(
      prepared.grenadesToDelete,
      recordSyncTombstones: false,
    );
    await persistPreparedGrenadeTombstones(prepared.pendingByUniqueId);
    return (deletedCount: deletedCount, skippedCount: prepared.skippedCount);
  }

  Future<FavoriteFolder> _getOrCreateDefaultFolderInTxn(
    int mapId, {
    DateTime? timestamp,
  }) async {
    final defaultKey =
        normalizeFolderNameKey(FavoriteFolderService.defaultFolderName);
    final folders =
        await isar.favoriteFolders.filter().mapIdEqualTo(mapId).findAll();
    for (final folder in folders) {
      final key = folder.nameKey.trim().isEmpty
          ? normalizeFolderNameKey(folder.name)
          : normalizeFolderNameKey(folder.nameKey);
      if (key == defaultKey) return folder;
    }
    folders.sort((a, b) {
      final byOrder = a.sortOrder.compareTo(b.sortOrder);
      return byOrder != 0 ? byOrder : a.createdAt.compareTo(b.createdAt);
    });
    final now = timestamp ?? DateTime.now();
    final created = FavoriteFolder(
      mapId: mapId,
      name: FavoriteFolderService.defaultFolderName,
      nameKey: defaultKey,
      sortOrder: folders.isEmpty ? 0 : folders.last.sortOrder + 1,
      created: now,
      updated: now,
    );
    await isar.favoriteFolders.put(created);
    return created;
  }

  Future<void> commitEntityTombstoneSideEffects(
    PendingEntityTombstoneSideEffects effects,
  ) async {
    if (effects.isEmpty) return;
    final ensurer = SystemTagEnsurer(isar);
    for (final entry in effects.deletedSystemTags) {
      await ensurer.markDeletedSystemTagUuid(entry.mapId, entry.tagUuid);
    }
    for (final entry in effects.deletedBuiltinAreas) {
      await ensurer.markDeletedBuiltinAreaKey(
        entry.mapId,
        entry.tagUuid,
        entry.layerName,
      );
    }
    if (effects.entityTombstones.isNotEmpty) {
      final store = LanSyncLocalStore();
      final existing = await store.loadEntityTombstones(
        entityTypes:
            effects.entityTombstones.map((e) => e.entityType).toSet(),
      );
      final existingByScopedKey = <String, LanSyncEntityTombstoneEntry>{
        for (final item in existing.values)
          LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
            item.entityType,
            item.entityKey,
            item.mapName,
          ): item,
      };
      final dedupedByScopedKey = <String, LanSyncEntityTombstoneEntry>{};
      for (final item in effects.entityTombstones) {
        final scopedKey = LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
          item.entityType,
          item.entityKey,
          item.mapName,
        );
        final prev = dedupedByScopedKey[scopedKey];
        if (prev == null || item.deletedAt > prev.deletedAt) {
          dedupedByScopedKey[scopedKey] = item;
        }
      }
      final toPersist = dedupedByScopedKey.entries
          .where((entry) {
            final local = existingByScopedKey[entry.key];
            return local == null || entry.value.deletedAt > local.deletedAt;
          })
          .map((entry) => entry.value)
          .toList(growable: false);
      if (toPersist.isNotEmpty) {
        await store.upsertEntityTombstones(toPersist);
      }
    }
  }

  List<PackageEntityTombstoneData> prepareValidEntityTombstones(
    PackagePreviewResult preview, {
    Set<String>? allowedMapNames,
  }) {
    if (preview.entityTombstones.isEmpty) {
      return const <PackageEntityTombstoneData>[];
    }

    bool isFavoriteRenameTombstone(PackageEntityTombstoneData item) {
      if (item.entityType.trim() != LanSyncEntityTombstoneType.favoriteFolder) {
        return false;
      }
      final renamedTo = normalizeFolderNameKey(
          readJsonString(item.payload['renamedToNameKey']));
      return renamedTo.isNotEmpty;
    }

    // 按时间升序执行且同毫秒改名优先于纯删除，保障收藏夹链式操作顺序一致
    final orderedTombstones =
        List<PackageEntityTombstoneData>.from(preview.entityTombstones)
          ..sort((a, b) {
            final timeCmp = a.deletedAt.compareTo(b.deletedAt);
            if (timeCmp != 0) return timeCmp;
            final aRename = isFavoriteRenameTombstone(a);
            final bRename = isFavoriteRenameTombstone(b);
            if (aRename == bRename) return 0;
            return aRename ? -1 : 1;
          });

    final validTombstones = <PackageEntityTombstoneData>[];
    for (final tombstone in orderedTombstones) {
      final entityType = tombstone.entityType.trim();
      final entityKey = tombstone.entityKey.trim();
      final mapName = tombstone.mapName.trim();
      if (!LanSyncEntityTombstoneType.values.contains(entityType) ||
          entityKey.isEmpty ||
          mapName.isEmpty) {
        continue;
      }
      if (!isMapNameAllowed(allowedMapNames, mapName)) continue;
      validTombstones.add(tombstone);
    }
    return validTombstones;
  }

  Future<EntityTombstoneApplyResult> applyEntityTombstonesInTxn(
    PackagePreviewResult preview,
    List<PackageEntityTombstoneData> validTombstones, {
    Set<String>? selectedUniqueIds,
    required PendingEntityTombstoneSideEffects outSideEffects,
  }) async {
    if (validTombstones.isEmpty) {
      return const EntityTombstoneApplyResult(
        deletedCount: 0,
        skippedCount: 0,
      );
    }

    final incomingGrenadeIntentByUid =
        buildIncomingFavoriteIntentByUid(preview, selectedUniqueIds);

    final deletedByType = <String, int>{};
    final skippedByType = <String, int>{};

    void markDeleted(String type) {
      deletedByType[type] = (deletedByType[type] ?? 0) + 1;
    }

    void markSkipped(String type) {
      skippedByType[type] = (skippedByType[type] ?? 0) + 1;
    }

    final folderService = FavoriteFolderService(isar);
    final pendingByScopedKey = <String, LanSyncEntityTombstoneEntry>{};
    final mapByName = <String, GameMap>{};
    Future<GameMap?> resolveMap(String mapName) async {
      final key = normalizeMapNameKey(mapName);
      if (key.isEmpty) return null;
      final existing = mapByName[key];
      if (existing != null) return existing;
      final map = await findGameMapByNameIgnoreCase(isar, mapName);
      if (map != null) {
        mapByName[key] = map;
      }
      return map;
    }

    for (final tombstone in validTombstones) {
        final entityType = tombstone.entityType.trim();
        final entityKey = tombstone.entityKey.trim();
        final mapName = tombstone.mapName.trim();

        var skipped = false;
        var persistTombstone = true;
        switch (entityType) {
          case LanSyncEntityTombstoneType.tag:
            final tagUuid = readTrimmedJsonString(tombstone.payload['tagUuid']);
            if (tagUuid.isEmpty) continue;
            final map = await resolveMap(mapName);
            if (map == null) break;
            final tag = await isar.tags
                .filter()
                .mapIdEqualTo(map.id)
                .and()
                .tagUuidEqualTo(tagUuid)
                .findFirst();
            if (tag == null || tag.mapId != map.id) break;
            final deletedAt = readSafeDateTimeFromMs(tombstone.deletedAt);
            if (tag.updatedAt.isAfter(deletedAt)) {
              markSkipped(entityType);
              skipped = true;
              break;
            }
            final relatedAreas =
                await isar.mapAreas.filter().tagIdEqualTo(tag.id).findAll();
            if (relatedAreas.any((area) => area.updatedAt.isAfter(deletedAt))) {
              markSkipped(entityType);
              skipped = true;
              break;
            }
            final isDeletedRoleTag = isRoleTeamTag(tag);
            final affectedGrenadeIds = isDeletedRoleTag
                ? (await isar.grenadeTags
                        .filter()
                        .tagIdEqualTo(tag.id)
                        .findAll())
                    .map((link) => link.grenadeId)
                    .toSet()
                : const <int>{};
            await isar.grenadeTags.filter().tagIdEqualTo(tag.id).deleteAll();
            await isar.mapAreas.filter().tagIdEqualTo(tag.id).deleteAll();
            await isar.tags.delete(tag.id);
            if (isDeletedRoleTag && affectedGrenadeIds.isNotEmpty) {
              final remainingRoleTagIds = (await isar.tags
                      .filter()
                      .mapIdEqualTo(map.id)
                      .findAll())
                  .where(isRoleTeamTag)
                  .map((item) => item.id)
                  .toSet();
              for (final grenadeId in affectedGrenadeIds) {
                final remainingLinks = await isar.grenadeTags
                    .filter()
                    .grenadeIdEqualTo(grenadeId)
                    .findAll();
                final hasRemainingRole = remainingLinks
                    .any((link) => remainingRoleTagIds.contains(link.tagId));
                if (!hasRemainingRole) {
                  final grenade = await isar.grenades.get(grenadeId);
                  if (grenade != null && grenade.team != TeamType.all) {
                    grenade.team = TeamType.all;
                    await isar.grenades.put(grenade);
                  }
                }
              }
            }
            if (tag.isSystem) {
              outSideEffects.deletedSystemTags
                  .add((mapId: tag.mapId, tagUuid: tag.tagUuid));
            }
            markDeleted(entityType);
            break;
          case LanSyncEntityTombstoneType.area:
            final tagUuid = readTrimmedJsonString(tombstone.payload['tagUuid']);
            final layerName =
                readTrimmedJsonString(tombstone.payload['layerName']);
            if (tagUuid.isEmpty || layerName.isEmpty) continue;
            final map = await resolveMap(mapName);
            if (map == null) break;
            final tag = await isar.tags
                .filter()
                .mapIdEqualTo(map.id)
                .and()
                .tagUuidEqualTo(tagUuid)
                .findFirst();
            if (tag == null || tag.mapId != map.id) break;
            await map.layers.load();
            final layerLower = layerName.toLowerCase();
            final layer = map.layers
                    .where((item) => item.name.trim() == layerName)
                    .firstOrNull ??
                map.layers
                    .where(
                        (item) => item.name.trim().toLowerCase() == layerLower)
                    .firstOrNull;
            final List<MapArea> matchedAreas;
            if (layer != null) {
              matchedAreas = await isar.mapAreas
                  .filter()
                  .mapIdEqualTo(map.id)
                  .tagIdEqualTo(tag.id)
                  .and()
                  .layerIdEqualTo(layer.id)
                  .findAll();
            } else if (layerLower == 'default') {
              matchedAreas = await isar.mapAreas
                  .filter()
                  .mapIdEqualTo(map.id)
                  .tagIdEqualTo(tag.id)
                  .and()
                  .layerIdIsNull()
                  .findAll();
            } else {
              break;
            }
            final deletedAt = readSafeDateTimeFromMs(tombstone.deletedAt);
            if (matchedAreas.any((item) => item.updatedAt.isAfter(deletedAt))) {
              markSkipped(entityType);
              skipped = true;
              break;
            }
            if (matchedAreas.isNotEmpty) {
              await isar.mapAreas
                  .deleteAll(matchedAreas.map((item) => item.id).toList());
              markDeleted(entityType);
              final remainingAreas = await isar.mapAreas
                  .filter()
                  .mapIdEqualTo(map.id)
                  .and()
                  .tagIdEqualTo(tag.id)
                  .findAll();
              if (!remainingAreas.any((item) => item.layerId == null)) {
                final remainingLayerIds = remainingAreas
                    .map((item) => item.layerId)
                    .whereType<int>()
                    .toSet();
                final links = await isar.grenadeTags
                    .filter()
                    .tagIdEqualTo(tag.id)
                    .findAll();
                final deleteLinkIds = <int>[];
                if (layer != null) {
                  if (!remainingLayerIds.contains(layer.id)) {
                    for (final link in links) {
                      final grenade = await isar.grenades.get(link.grenadeId);
                      if (grenade == null) {
                        deleteLinkIds.add(link.id);
                        continue;
                      }
                      await grenade.layer.load();
                      if (grenade.layer.value?.id == layer.id) {
                        deleteLinkIds.add(link.id);
                      }
                    }
                  }
                } else {
                  for (final link in links) {
                    final grenade = await isar.grenades.get(link.grenadeId);
                    if (grenade == null) {
                      deleteLinkIds.add(link.id);
                      continue;
                    }
                    await grenade.layer.load();
                    final grenadeLayer = grenade.layer.value;
                    if (grenadeLayer == null) {
                      deleteLinkIds.add(link.id);
                      continue;
                    }
                    await grenadeLayer.map.load();
                    if (grenadeLayer.map.value?.id == map.id &&
                        !remainingLayerIds.contains(grenadeLayer.id)) {
                      deleteLinkIds.add(link.id);
                    }
                  }
                }
                if (deleteLinkIds.isNotEmpty) {
                  await isar.grenadeTags.deleteAll(deleteLinkIds);
                }
              }
            }
            if (tag.isSystem) {
              outSideEffects.deletedBuiltinAreas.add((
                mapId: map.id,
                tagUuid: tagUuid,
                layerName: layerName,
              ));
            }
            break;
          case LanSyncEntityTombstoneType.favoriteFolder:
            final nameKey = normalizeFolderNameKey(
                readJsonString(tombstone.payload['nameKey']));
            if (nameKey.isEmpty) continue;
            final map = await resolveMap(mapName);
            if (map == null) break;
            final folders = await isar.favoriteFolders
                .filter()
                .mapIdEqualTo(map.id)
                .findAll();
            final folder = folders.where((item) {
              final localKey = item.nameKey.trim().isEmpty
                  ? normalizeFolderNameKey(item.name)
                  : normalizeFolderNameKey(item.nameKey);
              return localKey == nameKey;
            }).firstOrNull;
            if (folder == null) break;
            final deletedAt = readSafeDateTimeFromMs(tombstone.deletedAt);
            if (folder.updatedAt.isAfter(deletedAt)) {
              markSkipped(entityType);
              skipped = true;
              break;
            }
            final renamedToNameKey = normalizeFolderNameKey(
                readJsonString(tombstone.payload['renamedToNameKey']));
            if (renamedToNameKey.isNotEmpty && renamedToNameKey != nameKey) {
              final rawRenamedName =
                  readTrimmedJsonString(tombstone.payload['renamedToName']);
              final renamedName =
                  rawRenamedName.isEmpty ? renamedToNameKey : rawRenamedName;
              var targetFolder = folders.where((item) {
                final localKey = item.nameKey.trim().isEmpty
                    ? normalizeFolderNameKey(item.name)
                    : normalizeFolderNameKey(item.nameKey);
                return localKey == renamedToNameKey;
              }).firstOrNull;
              final folderGrenades = await isar.grenades
                  .filter()
                  .favoriteFolderIdEqualTo(folder.id)
                  .findAll();
              if (targetFolder == null) {
                targetFolder = FavoriteFolder(
                  mapId: map.id,
                  name: renamedName,
                  nameKey: renamedToNameKey,
                  sortOrder: folder.sortOrder,
                  created: deletedAt,
                  updated: deletedAt,
                );
                await isar.favoriteFolders.put(targetFolder);
              }
              for (final grenade in folderGrenades) {
                grenade.isFavorite = true;
                grenade.favoriteFolderId = targetFolder.id;
              }
              if (folderGrenades.isNotEmpty) {
                await isar.grenades.putAll(folderGrenades);
              }
              if (targetFolder.id != folder.id) {
                await isar.favoriteFolders.delete(folder.id);
              }
              markDeleted(entityType);
              break;
            }

            final folderGrenades = await isar.grenades
                .filter()
                .favoriteFolderIdEqualTo(folder.id)
                .findAll();
            final currentFolderRefKey = favoriteFolderRefKey(
              mapName: map.name,
              nameKey: nameKey,
            );
            final deleteStrategy =
                readTrimmedJsonString(tombstone.payload['deleteStrategy']);
            if (deleteStrategy ==
                    FavoriteFolderDeleteStrategy.moveToDefault.name &&
                !folderService.isDefaultFolder(folder)) {
              final grenadesToMove = folderGrenades.where((g) {
                if (!g.isFavorite) return false;
                final uid = (g.uniqueId ?? '').trim();
                final incoming =
                    uid.isEmpty ? null : incomingGrenadeIntentByUid[uid];
                if (incoming != null &&
                    incoming.updatedAtMs >= g.updatedAt.millisecondsSinceEpoch &&
                    (!incoming.isFavorite ||
                        incoming.folderRefKey != currentFolderRefKey)) {
                  return false;
                }
                return true;
              }).toList(growable: false);
              final moveIds = grenadesToMove.map((g) => g.id).toSet();
              final defaultFolder = grenadesToMove.isNotEmpty
                  ? await _getOrCreateDefaultFolderInTxn(
                      map.id,
                      timestamp: deletedAt,
                    )
                  : null;
              final updatedGrenades = <Grenade>[];
              if (defaultFolder != null) {
                for (final grenade in grenadesToMove) {
                  grenade.isFavorite = true;
                  grenade.favoriteFolderId = defaultFolder.id;
                  updatedGrenades.add(grenade);
                }
              }
              for (final grenade in folderGrenades) {
                if (moveIds.contains(grenade.id)) continue;
                grenade.isFavorite = false;
                grenade.favoriteFolderId = null;
                updatedGrenades.add(grenade);
              }
              if (updatedGrenades.isNotEmpty) {
                await isar.grenades.putAll(updatedGrenades);
              }
              await isar.favoriteFolders.delete(folder.id);
              markDeleted(entityType);
              break;
            }

            final newerFavorites = folderGrenades.where((g) {
              if (!g.isFavorite || !g.updatedAt.isAfter(deletedAt)) {
                return false;
              }
              final uid = (g.uniqueId ?? '').trim();
              final incoming =
                  uid.isEmpty ? null : incomingGrenadeIntentByUid[uid];
              if (incoming != null &&
                  incoming.updatedAtMs >= g.updatedAt.millisecondsSinceEpoch &&
                  (!incoming.isFavorite ||
                      incoming.folderRefKey != currentFolderRefKey)) {
                return false;
              }
              return true;
            }).toList(growable: false);
            if (folderService.isDefaultFolder(folder) &&
                newerFavorites.isNotEmpty) {
              final olderFavorites = folderGrenades
                  .where((g) => !g.updatedAt.isAfter(deletedAt))
                  .toList(growable: false);
              var latestUpdatedAt = newerFavorites.first.updatedAt;
              for (final grenade in newerFavorites.skip(1)) {
                if (grenade.updatedAt.isAfter(latestUpdatedAt)) {
                  latestUpdatedAt = grenade.updatedAt;
                }
              }
              // 默认收藏夹存在较新收藏时保留该夹并推进时间戳，同时禁止持久化幽灵墓碑
              if (olderFavorites.isNotEmpty) {
                for (final grenade in olderFavorites) {
                  grenade.isFavorite = false;
                  grenade.favoriteFolderId = null;
                }
                await isar.grenades.putAll(olderFavorites);
              }
              if (latestUpdatedAt.isAfter(folder.updatedAt)) {
                folder.updatedAt = latestUpdatedAt;
                await isar.favoriteFolders.put(folder);
              }
              persistTombstone = false;
              if (olderFavorites.isEmpty) {
                markSkipped(entityType);
              } else {
                markDeleted(entityType);
              }
              break;
            }
            final movedIds = <int>{};
            if (newerFavorites.isNotEmpty &&
                !folderService.isDefaultFolder(folder)) {
              var latestUpdatedAt = newerFavorites.first.updatedAt;
              for (final grenade in newerFavorites.skip(1)) {
                if (grenade.updatedAt.isAfter(latestUpdatedAt)) {
                  latestUpdatedAt = grenade.updatedAt;
                }
              }
              final defaultFolder = await _getOrCreateDefaultFolderInTxn(
                map.id,
                timestamp: latestUpdatedAt,
              );
              for (final grenade in newerFavorites) {
                grenade.isFavorite = true;
                grenade.favoriteFolderId = defaultFolder.id;
                movedIds.add(grenade.id);
              }
              await isar.grenades.putAll(newerFavorites);
              if (latestUpdatedAt.isAfter(defaultFolder.updatedAt)) {
                defaultFolder.updatedAt = latestUpdatedAt;
                await isar.favoriteFolders.put(defaultFolder);
              }
            }
            final unfavorited = <Grenade>[];
            for (final grenade in folderGrenades) {
              if (movedIds.contains(grenade.id)) continue;
              grenade.isFavorite = false;
              grenade.favoriteFolderId = null;
              unfavorited.add(grenade);
            }
            if (unfavorited.isNotEmpty) {
              await isar.grenades.putAll(unfavorited);
            }
            await isar.favoriteFolders.delete(folder.id);
            markDeleted(entityType);
            break;
          case LanSyncEntityTombstoneType.impactGroup:
            final layerName =
                readTrimmedJsonString(tombstone.payload['layerName']);
            final name = readTrimmedJsonString(tombstone.payload['name']);
            final type = readOptionalJsonInt(tombstone.payload['type']);
            final impactXRatio =
                readOptionalJsonDouble(tombstone.payload['impactXRatio']);
            final impactYRatio =
                readOptionalJsonDouble(tombstone.payload['impactYRatio']);
            if (layerName.isEmpty ||
                name.isEmpty ||
                type == null ||
                impactXRatio == null ||
                impactYRatio == null ||
                !impactXRatio.isFinite ||
                !impactYRatio.isFinite) {
              continue;
            }
            final map = await resolveMap(mapName);
            if (map == null) break;
            await map.layers.load();
            final layerLower = layerName.toLowerCase();
            final layer = map.layers
                    .where((item) => item.name.trim() == layerName)
                    .firstOrNull ??
                map.layers
                    .where(
                        (item) => item.name.trim().toLowerCase() == layerLower)
                    .firstOrNull;
            if (layer == null) break;
            final groups = await isar.impactGroups
                .filter()
                .layerIdEqualTo(layer.id)
                .findAll();
            final targetKey = buildImpactGroupTombstoneKey(
              mapName: map.name,
              layerName: layer.name,
              type: type,
              name: name,
              impactXRatio: impactXRatio,
              impactYRatio: impactYRatio,
            );
            final group = groups.where((item) {
              final currentKey = buildImpactGroupTombstoneKey(
                mapName: map.name,
                layerName: layer.name,
                type: item.type,
                name: item.name,
                impactXRatio: item.impactXRatio,
                impactYRatio: item.impactYRatio,
              );
              return currentKey == targetKey;
            }).firstOrNull;
            if (group == null) break;
            final deletedAt = readSafeDateTimeFromMs(tombstone.deletedAt);
            if (group.updatedAt.isAfter(deletedAt)) {
              markSkipped(entityType);
              skipped = true;
              break;
            }
            // 远端墓碑仅解绑关联引用，保持道具原 updatedAt 避免同包更新被判定为较旧而跳过
            final grenades = await isar.grenades
                .filter()
                .impactGroupIdEqualTo(group.id)
                .findAll();
            for (final grenade in grenades) {
              grenade.impactGroupId = null;
              await isar.grenades.put(grenade);
            }
            await isar.impactGroups.delete(group.id);
            markDeleted(entityType);
            break;
        }

      if (!skipped && persistTombstone) {
        final scopedKey = LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
          entityType,
          entityKey,
          mapName,
        );
        final previous = pendingByScopedKey[scopedKey];
        if (previous == null || tombstone.deletedAt > previous.deletedAt) {
          pendingByScopedKey[scopedKey] = LanSyncEntityTombstoneEntry(
            entityType: entityType,
            entityKey: entityKey,
            mapName: mapName,
            deletedAt: tombstone.deletedAt,
            payload: Map<String, dynamic>.from(tombstone.payload),
          );
        }
      }
    }

    outSideEffects.entityTombstones.addAll(pendingByScopedKey.values);
    final deletedCount =
        deletedByType.values.fold(0, (sum, item) => sum + item);
    final skippedCount =
        skippedByType.values.fold(0, (sum, item) => sum + item);
    return EntityTombstoneApplyResult(
      deletedCount: deletedCount,
      skippedCount: skippedCount,
      deletedByType: deletedByType,
      skippedByType: skippedByType,
    );
  }

  Future<EntityTombstoneApplyResult> applyEntityTombstones(
    PackagePreviewResult preview, {
    Set<String>? allowedMapNames,
    Set<String>? selectedUniqueIds,
    PendingEntityTombstoneSideEffects? deferredSideEffects,
  }) async {
    final validTombstones = prepareValidEntityTombstones(
      preview,
      allowedMapNames: allowedMapNames,
    );
    if (validTombstones.isEmpty) {
      return const EntityTombstoneApplyResult(
        deletedCount: 0,
        skippedCount: 0,
      );
    }

    final localEffects = PendingEntityTombstoneSideEffects();
    late final EntityTombstoneApplyResult result;
    await isar.writeTxn(() async {
      result = await applyEntityTombstonesInTxn(
        preview,
        validTombstones,
        selectedUniqueIds: selectedUniqueIds,
        outSideEffects: localEffects,
      );
    });

    if (deferredSideEffects != null) {
      deferredSideEffects.deletedSystemTags.addAll(localEffects.deletedSystemTags);
      deferredSideEffects.deletedBuiltinAreas
          .addAll(localEffects.deletedBuiltinAreas);
      deferredSideEffects.entityTombstones.addAll(localEffects.entityTombstones);
    } else {
      await commitEntityTombstoneSideEffects(localEffects);
    }
    return result;
  }

  Future<String?> materializePackageMediaFile({
    required PackagePreviewResult preview,
    required Archive? packageArchive,
    required String packageMediaPath,
    required String dataPath,
    required Map<String, String> importedMediaPathCache,
    List<MaterializedMediaRecord>? createdMediasTracker,
  }) async {
    final fileName = extractArchiveFileNameFromPackagePath(packageMediaPath);
    if (fileName.isEmpty) return null;
    final extension = p.extension(fileName).toLowerCase();
    if (!trackedMediaExtensions.contains(extension)) {
      return null;
    }
    final resolvedFileName = resolvePackageArchiveFileKey(
      packageMediaPath,
      preview.availablePackageFiles,
    );
    if (resolvedFileName == null) {
      return null;
    }
    final cacheKey = buildImportedMediaCacheKey(
      resolvedFileName,
      preview.packageFileHashes,
    );

    final hadPreviousCacheEntry =
        cacheKey.isNotEmpty && importedMediaPathCache.containsKey(cacheKey);
    final previousCachePath =
        hadPreviousCacheEntry ? importedMediaPathCache[cacheKey] : null;
    final cachedPath = previousCachePath;
    if (cachedPath != null && await File(cachedPath).exists()) {
      return cachedPath;
    }

    if (packageArchive == null) {
      return null;
    }

    final archiveFile =
        findArchiveFileByNameOrBasename(packageArchive, resolvedFileName);
    if (archiveFile == null || !archiveFile.isFile) {
      return null;
    }
    if (archiveFile.size < 0 ||
        archiveFile.size > maxImportPackageEntrySizeBytes) {
      return null;
    }

    final bytes = archiveFile.content;
    final expectedSize = resolvePackageArchiveFileEntry(
      resolvedFileName,
      preview.packageFileSizes,
    )?.value;
    if (expectedSize != null && expectedSize != bytes.length) {
      return null;
    }
    final expectedHash = resolvePackageArchiveFileEntry(
      resolvedFileName,
      preview.packageFileHashes,
    )?.value;
    if (expectedHash != null &&
        expectedHash.isNotEmpty &&
        sha256BytesHex(bytes) != expectedHash) {
      return null;
    }

    final savePath = p.join(dataPath, '${const Uuid().v4()}$extension');
    try {
      await File(savePath).writeAsBytes(bytes, flush: true);
    } catch (_) {
      await MediaCleanupDelegate.deleteMediaFile(savePath);
      rethrow;
    }
    importedMediaPathCache[cacheKey] = savePath;
    createdMediasTracker?.add((
      cacheKey: cacheKey,
      savePath: savePath,
      hadPreviousCacheEntry: hadPreviousCacheEntry,
      previousCachePath: previousCachePath,
    ));
    archiveFile.clear();
    return savePath;
  }

  Future<String?> resolveImportedMapPath({
    required PackagePreviewResult preview,
    required Archive? packageArchive,
    required String rawPath,
    String currentLocalPath = '',
    required String dataPath,
    required Map<String, String> importedMediaPathCache,
    bool allowAssetPath = true,
    List<MaterializedMediaRecord>? createdMediasTracker,
  }) async {
    final normalized = normalizeLegacyBuiltinAssetPath(rawPath);
    if (normalized.isEmpty) return '';
    if (isAssetPath(normalized)) {
      return allowAssetPath ? normalized : null;
    }
    if (await isLocalFileEquivalentToPackagePath(
      localPath: currentLocalPath,
      sharedRawPath: normalized,
      packageFileHashes: preview.packageFileHashes,
      availablePackageFiles: preview.availablePackageFiles,
    )) {
      return currentLocalPath.trim();
    }
    if (dataPath.trim().isEmpty) return null;
    return materializePackageMediaFile(
      preview: preview,
      packageArchive: packageArchive,
      packageMediaPath: normalized,
      dataPath: dataPath,
      importedMediaPathCache: importedMediaPathCache,
      createdMediasTracker: createdMediasTracker,
    );
  }

  Future<PreparedMapUpsertBatch> prepareMapsForImport(
    PackagePreviewResult preview, {
    required Archive? packageArchive,
    required String dataPath,
    required Map<String, String> importedMediaPathCache,
    Set<String>? allowedMapNames,
  }) async {
    if (preview.maps.isEmpty) return PreparedMapUpsertBatch.empty;

    final mapByNormName = <String, GameMap>{};
    final layersByNormName = <String, List<MapLayer>>{};
    final newlyCreatedMedias = <MaterializedMediaRecord>[];
    final replacedMapAssetPaths = <String>{};
    final plannedWrites = <_PlannedMapWrite>[];

    try {
      for (final shared in preview.maps) {
        final mapName = shared.mapName.trim();
        if (mapName.isEmpty) continue;
        if (!isMapNameAllowed(allowedMapNames, mapName)) {
          continue;
        }
        final normMap = normalizeMapNameKey(mapName);
        final existing = mapByNormName[normMap] ??
            await findGameMapByNameIgnoreCase(isar, mapName);
        if (existing != null && isBuiltinAssetMap(existing)) {
          mapByNormName[normMap] = existing;
          continue;
        }

        final nextBackgroundPath = await resolveImportedMapPath(
          preview: preview,
          packageArchive: packageArchive,
          rawPath: shared.backgroundPath,
          currentLocalPath: existing?.backgroundPath ?? '',
          dataPath: dataPath,
          importedMediaPathCache: importedMediaPathCache,
          allowAssetPath: false,
          createdMediasTracker: newlyCreatedMedias,
        );
        final nextIconPath = await resolveImportedMapPath(
          preview: preview,
          packageArchive: packageArchive,
          rawPath: shared.iconPath,
          currentLocalPath: existing?.iconPath ?? '',
          dataPath: dataPath,
          importedMediaPathCache: importedMediaPathCache,
          createdMediasTracker: newlyCreatedMedias,
        );

        final sharedLayers = shared.layers.toList(growable: false)
          ..sort((a, b) {
            final orderCompare = a.sortOrder.compareTo(b.sortOrder);
            if (orderCompare != 0) return orderCompare;
            return a.name.compareTo(b.name);
          });

        if (existing == null) {
          final created = GameMap(
            name: mapName,
            backgroundPath: nextBackgroundPath ?? '',
            iconPath: nextIconPath ?? '',
          );
          final layersToCreate = <MapLayer>[];
          final seenLayerNames = <String>{};
          for (final sharedLayer in sharedLayers) {
            final layerName = sharedLayer.name.trim();
            if (layerName.isEmpty ||
                !seenLayerNames.add(layerName.toLowerCase())) {
              continue;
            }
            final nextAssetPath = await resolveImportedMapPath(
              preview: preview,
              packageArchive: packageArchive,
              rawPath: sharedLayer.assetPath,
              currentLocalPath: '',
              dataPath: dataPath,
              importedMediaPathCache: importedMediaPathCache,
              createdMediasTracker: newlyCreatedMedias,
            );
            layersToCreate.add(MapLayer(
              name: layerName,
              assetPath: nextAssetPath ?? '',
              sortOrder: sharedLayer.sortOrder,
            ));
          }

          mapByNormName[normMap] = created;
          layersByNormName[normMap] = List<MapLayer>.from(layersToCreate);
          plannedWrites.add(_PlannedMapWrite(
            map: created,
            saveMap: true,
            layersToCreate: layersToCreate,
            layersToUpdate: const <MapLayer>[],
          ));
          continue;
        }

        mapByNormName[normMap] = existing;
        var currentLayers = layersByNormName[normMap];
        if (currentLayers == null) {
          await existing.layers.load();
          currentLayers = existing.layers.toList();
          layersByNormName[normMap] = currentLayers;
        }

        final localReplaced = <String>{};
        var mapChanged = false;
        if (nextBackgroundPath != null &&
            existing.backgroundPath != nextBackgroundPath) {
          if (existing.backgroundPath.trim().isNotEmpty) {
            localReplaced.add(existing.backgroundPath.trim());
          }
          existing.backgroundPath = nextBackgroundPath;
          mapChanged = true;
        }
        if (nextIconPath != null && existing.iconPath != nextIconPath) {
          if (existing.iconPath.trim().isNotEmpty) {
            localReplaced.add(existing.iconPath.trim());
          }
          existing.iconPath = nextIconPath;
          mapChanged = true;
        }

        final layerByName = <String, MapLayer>{
          for (final layer in currentLayers)
            if (layer.name.trim().isNotEmpty) layer.name.trim(): layer,
        };
        final layerByLowerName = <String, MapLayer>{
          for (final layer in currentLayers)
            if (layer.name.trim().isNotEmpty)
              layer.name.trim().toLowerCase(): layer,
        };
        final toCreate = <MapLayer>[];
        final toUpdate = <MapLayer>[];
        final seenLayerNames = <String>{};
        for (final sharedLayer in sharedLayers) {
          final layerName = sharedLayer.name.trim();
          if (layerName.isEmpty || !seenLayerNames.add(layerName.toLowerCase())) {
            continue;
          }
          final localLayer =
              layerByName[layerName] ?? layerByLowerName[layerName.toLowerCase()];
          final nextAssetPath = await resolveImportedMapPath(
            preview: preview,
            packageArchive: packageArchive,
            rawPath: sharedLayer.assetPath,
            currentLocalPath: localLayer?.assetPath ?? '',
            dataPath: dataPath,
            importedMediaPathCache: importedMediaPathCache,
            createdMediasTracker: newlyCreatedMedias,
          );
          if (localLayer == null) {
            toCreate.add(MapLayer(
              name: layerName,
              assetPath: nextAssetPath ?? '',
              sortOrder: sharedLayer.sortOrder,
            ));
            continue;
          }
          var layerChanged = false;
          if (nextAssetPath != null && localLayer.assetPath != nextAssetPath) {
            if (localLayer.assetPath.trim().isNotEmpty) {
              localReplaced.add(localLayer.assetPath.trim());
            }
            localLayer.assetPath = nextAssetPath;
            layerChanged = true;
          }
          if (localLayer.sortOrder != sharedLayer.sortOrder) {
            localLayer.sortOrder = sharedLayer.sortOrder;
            layerChanged = true;
          }
          if (layerChanged) {
            toUpdate.add(localLayer);
          }
        }

        if (!mapChanged && toCreate.isEmpty && toUpdate.isEmpty) {
          continue;
        }

        replacedMapAssetPaths.addAll(localReplaced);
        currentLayers.addAll(toCreate);
        plannedWrites.add(_PlannedMapWrite(
          map: existing,
          saveMap: mapChanged,
          layersToCreate: toCreate,
          layersToUpdate: toUpdate,
        ));
      }

      if (plannedWrites.isEmpty) {
        await rollbackMaterializedMedias(
          newlyCreatedMedias,
          importedMediaPathCache,
        );
        return PreparedMapUpsertBatch.empty;
      }

      return PreparedMapUpsertBatch._(
        writes: plannedWrites,
        newlyCreatedMedias: newlyCreatedMedias,
        replacedAssetPaths: replacedMapAssetPaths,
        importedMediaPathCache: importedMediaPathCache,
      );
    } catch (_) {
      await rollbackMaterializedMedias(
        newlyCreatedMedias,
        importedMediaPathCache,
      );
      rethrow;
    }
  }

  Future<int> commitPreparedMaps(
    PreparedMapUpsertBatch batch, {
    Set<String>? deferredOldMediaPaths,
  }) async {
    if (!batch.hasWrites) {
      if (batch.newlyCreatedMedias.isNotEmpty) {
        await rollbackMaterializedMedias(
          batch.newlyCreatedMedias,
          batch.importedMediaPathCache,
        );
      }
      return 0;
    }

    try {
      await isar.writeTxn(() async {
        for (final write in batch._writes) {
          if (write.saveMap) {
            await isar.gameMaps.put(write.map);
          }
          if (write.layersToCreate.isNotEmpty) {
            await isar.mapLayers.putAll(write.layersToCreate);
            write.map.layers.addAll(write.layersToCreate);
            await write.map.layers.save();
          }
          if (write.layersToUpdate.isNotEmpty) {
            await isar.mapLayers.putAll(write.layersToUpdate);
          }
        }
      });
    } catch (_) {
      await rollbackMaterializedMedias(
        batch.newlyCreatedMedias,
        batch.importedMediaPathCache,
      );
      rethrow;
    }

    if (batch.replacedAssetPaths.isNotEmpty) {
      if (deferredOldMediaPaths != null) {
        deferredOldMediaPaths.addAll(batch.replacedAssetPaths);
      } else {
        await mediaCleanupDelegate
            .deleteMediaFilesIfUnused(batch.replacedAssetPaths);
      }
    }
    return batch._writes.length;
  }

  Future<int> upsertMapsForImport(
    PackagePreviewResult preview, {
    required Archive? packageArchive,
    required String dataPath,
    required Map<String, String> importedMediaPathCache,
    Set<String>? allowedMapNames,
    Set<String>? deferredOldMediaPaths,
  }) async {
    final prepared = await prepareMapsForImport(
      preview,
      packageArchive: packageArchive,
      dataPath: dataPath,
      importedMediaPathCache: importedMediaPathCache,
      allowedMapNames: allowedMapNames,
    );
    return commitPreparedMaps(
      prepared,
      deferredOldMediaPaths: deferredOldMediaPaths,
    );
  }
}
