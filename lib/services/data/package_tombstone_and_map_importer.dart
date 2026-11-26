import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../data/builtin_maps.dart';
import '../../models.dart';
import '../../models/grenade_tag.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../favorite_folder_service.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../lan_sync/store/lan_sync_store_codec.dart';
import '../tag/system_tag_ensurer.dart';
import 'data_package_models.dart';
import 'data_sync_and_media_models.dart';
import 'media_cleanup_delegate.dart';
import 'package_archive_codec.dart';
import 'package_sync_helpers.dart';

class PackageTombstoneAndMapImporter {
  final Isar isar;
  final MediaCleanupDelegate mediaCleanupDelegate;

  PackageTombstoneAndMapImporter(this.isar, this.mediaCleanupDelegate);

  Future<({int deletedCount, int skippedCount})> applyGrenadeTombstones(
    PackagePreviewResult preview, {
    Set<String>? allowedMapNames,
  }) async {
    if (preview.grenadeTombstones.isEmpty) {
      return (deletedCount: 0, skippedCount: 0);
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
        final deletedAt =
            DateTime.fromMillisecondsSinceEpoch(tombstone.deletedAt);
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

    final deletedCount = await mediaCleanupDelegate.deleteGrenades(
      toDelete,
      recordSyncTombstones: false,
    );
    if (pendingByUniqueId.isNotEmpty) {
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
    return (deletedCount: deletedCount, skippedCount: skippedCount);
  }

  Future<EntityTombstoneApplyResult> applyEntityTombstones(
    PackagePreviewResult preview, {
    Set<String>? allowedMapNames,
    Set<String>? selectedUniqueIds,
  }) async {
    if (preview.entityTombstones.isEmpty) {
      return const EntityTombstoneApplyResult(
        deletedCount: 0,
        skippedCount: 0,
      );
    }

    final incomingGrenadeIntentByUid = <String,
        ({
      int updatedAtMs,
      bool isFavorite,
      String? folderRefKey,
    })>{};
    if (selectedUniqueIds != null && selectedUniqueIds.isNotEmpty) {
      for (final mapGrenades in preview.grenadesByMap.values) {
        for (final item in mapGrenades) {
          if (!selectedUniqueIds.contains(item.uniqueId)) continue;
          if (!item.rawData.containsKey('isFavorite') &&
              !item.rawData.containsKey('favoriteFolderRef')) {
            continue;
          }
          final rawUid = (item.rawData['uniqueId'] as String? ?? '').trim();
          final uid = rawUid.isNotEmpty ? rawUid : item.uniqueId.trim();
          if (uid.isEmpty) continue;
          final isFavorite = item.rawData['isFavorite'] == true;
          final ref = isFavorite ? readFavoriteFolderRef(item.rawData) : null;
          final folderRefKey = ref == null
              ? null
              : favoriteFolderRefKey(
                  mapName: ref.mapName,
                  nameKey: ref.nameKey,
                );
          final updatedAtMs = (item.rawData['updatedAt'] as num?)?.toInt() ??
              item.updatedAt.millisecondsSinceEpoch;
          final previous = incomingGrenadeIntentByUid[uid];
          if (previous == null || updatedAtMs >= previous.updatedAtMs) {
            incomingGrenadeIntentByUid[uid] = (
              updatedAtMs: updatedAtMs,
              isFavorite: isFavorite && folderRefKey != null,
              folderRefKey: folderRefKey,
            );
          }
        }
      }
    }

    final deletedByType = <String, int>{};
    final skippedByType = <String, int>{};

    void markDeleted(String type) {
      deletedByType[type] = (deletedByType[type] ?? 0) + 1;
    }

    void markSkipped(String type) {
      skippedByType[type] = (skippedByType[type] ?? 0) + 1;
    }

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

    bool isFavoriteRenameTombstone(PackageEntityTombstoneData item) {
      if (item.entityType.trim() != LanSyncEntityTombstoneType.favoriteFolder) {
        return false;
      }
      final renamedTo = normalizeFolderNameKey(
          item.payload['renamedToNameKey'] as String? ?? '');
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

    final pendingByScopedKey = <String, LanSyncEntityTombstoneEntry>{};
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

      var skipped = false;
      var persistTombstone = true;
      switch (entityType) {
        case LanSyncEntityTombstoneType.tag:
          final tagUuid =
              (tombstone.payload['tagUuid'] as String? ?? '').trim();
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
          final deletedAt =
              DateTime.fromMillisecondsSinceEpoch(tombstone.deletedAt);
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
          await isar.writeTxn(() async {
            await isar.grenadeTags.filter().tagIdEqualTo(tag.id).deleteAll();
            await isar.mapAreas.filter().tagIdEqualTo(tag.id).deleteAll();
            await isar.tags.delete(tag.id);
          });
          if (tag.isSystem) {
            await SystemTagEnsurer(isar)
                .markDeletedSystemTagUuid(tag.mapId, tag.tagUuid);
          }
          markDeleted(entityType);
          break;
        case LanSyncEntityTombstoneType.area:
          final tagUuid =
              (tombstone.payload['tagUuid'] as String? ?? '').trim();
          final layerName =
              (tombstone.payload['layerName'] as String? ?? '').trim();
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
                  .where((item) => item.name.trim().toLowerCase() == layerLower)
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
          final deletedAt =
              DateTime.fromMillisecondsSinceEpoch(tombstone.deletedAt);
          if (matchedAreas.any((item) => item.updatedAt.isAfter(deletedAt))) {
            markSkipped(entityType);
            skipped = true;
            break;
          }
          if (matchedAreas.isNotEmpty) {
            await isar.writeTxn(() async {
              await isar.mapAreas
                  .deleteAll(matchedAreas.map((item) => item.id).toList());
            });
            markDeleted(entityType);
          }
          if (tag.isSystem) {
            // 与默认区域导入器约定固定键协议，防止已删默认区域在重启后复活
            final prefs = await SharedPreferences.getInstance();
            final prefsKey =
                'tag_service.deleted_builtin_area_keys.v1.${map.id}';
            final areaDeleteKey =
                '${tagUuid.trim().toLowerCase()}|${layerName.trim().toLowerCase()}';
            final current = (prefs.getStringList(prefsKey) ?? const <String>[])
                .map((e) => e.trim().toLowerCase())
                .where((e) => e.isNotEmpty)
                .toSet();
            if (current.add(areaDeleteKey)) {
              await prefs.setStringList(prefsKey, current.toList()..sort());
            }
          }
          break;
        case LanSyncEntityTombstoneType.favoriteFolder:
          final nameKey = normalizeFolderNameKey(
              tombstone.payload['nameKey'] as String? ?? '');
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
          final deletedAt =
              DateTime.fromMillisecondsSinceEpoch(tombstone.deletedAt);
          if (folder.updatedAt.isAfter(deletedAt)) {
            markSkipped(entityType);
            skipped = true;
            break;
          }
          final folderService = FavoriteFolderService(isar);
          final renamedToNameKey = normalizeFolderNameKey(
              tombstone.payload['renamedToNameKey'] as String? ?? '');
          if (renamedToNameKey.isNotEmpty && renamedToNameKey != nameKey) {
            final rawRenamedName =
                (tombstone.payload['renamedToName'] as String? ?? '').trim();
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
            await isar.writeTxn(() async {
              if (targetFolder == null) {
                targetFolder = FavoriteFolder(
                  mapId: map.id,
                  name: renamedName,
                  nameKey: renamedToNameKey,
                  sortOrder: folder.sortOrder,
                  created: deletedAt,
                  updated: deletedAt,
                );
                await isar.favoriteFolders.put(targetFolder!);
              }
              for (final grenade in folderGrenades) {
                grenade.isFavorite = true;
                grenade.favoriteFolderId = targetFolder!.id;
              }
              if (folderGrenades.isNotEmpty) {
                await isar.grenades.putAll(folderGrenades);
              }
              if (targetFolder!.id != folder.id) {
                await isar.favoriteFolders.delete(folder.id);
              }
            });
            markDeleted(entityType);
            break;
          }

          final deleteStrategy =
              (tombstone.payload['deleteStrategy'] as String? ?? '').trim();
          if (deleteStrategy ==
                  FavoriteFolderDeleteStrategy.moveToDefault.name &&
              !folderService.isDefaultFolder(folder)) {
            await folderService.deleteFolder(
              folder.id,
              FavoriteFolderDeleteStrategy.moveToDefault,
              recordSyncTombstone: false,
              touchUpdatedAt: false,
            );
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
            await isar.writeTxn(() async {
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
            });
            persistTombstone = false;
            if (olderFavorites.isEmpty) {
              markSkipped(entityType);
            } else {
              markDeleted(entityType);
            }
            break;
          }
          if (newerFavorites.isNotEmpty &&
              !folderService.isDefaultFolder(folder)) {
            final defaultFolder =
                await folderService.getOrCreateDefaultFolder(map.id);
            var latestUpdatedAt = newerFavorites.first.updatedAt;
            for (final grenade in newerFavorites.skip(1)) {
              if (grenade.updatedAt.isAfter(latestUpdatedAt)) {
                latestUpdatedAt = grenade.updatedAt;
              }
            }
            await isar.writeTxn(() async {
              for (final grenade in newerFavorites) {
                grenade.isFavorite = true;
                grenade.favoriteFolderId = defaultFolder.id;
              }
              await isar.grenades.putAll(newerFavorites);
              if (latestUpdatedAt.isAfter(defaultFolder.updatedAt)) {
                defaultFolder.updatedAt = latestUpdatedAt;
                await isar.favoriteFolders.put(defaultFolder);
              }
            });
          }
          await folderService.deleteFolder(
            folder.id,
            FavoriteFolderDeleteStrategy.unfavorite,
            recordSyncTombstone: false,
            touchUpdatedAt: false,
          );
          markDeleted(entityType);
          break;
        case LanSyncEntityTombstoneType.impactGroup:
          final layerName =
              (tombstone.payload['layerName'] as String? ?? '').trim();
          final name = (tombstone.payload['name'] as String? ?? '').trim();
          final type = (tombstone.payload['type'] as num?)?.toInt();
          final impactXRatio =
              (tombstone.payload['impactXRatio'] as num?)?.toDouble();
          final impactYRatio =
              (tombstone.payload['impactYRatio'] as num?)?.toDouble();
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
                  .where((item) => item.name.trim().toLowerCase() == layerLower)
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
          final deletedAt =
              DateTime.fromMillisecondsSinceEpoch(tombstone.deletedAt);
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
          await isar.writeTxn(() async {
            for (final grenade in grenades) {
              grenade.impactGroupId = null;
              await isar.grenades.put(grenade);
            }
            await isar.impactGroups.delete(group.id);
          });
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

    if (pendingByScopedKey.isNotEmpty) {
      final store = LanSyncLocalStore();
      final existing = await store.loadEntityTombstones(
        entityTypes: pendingByScopedKey.values.map((e) => e.entityType).toSet(),
      );
      final existingByScopedKey = <String, LanSyncEntityTombstoneEntry>{
        for (final item in existing.values)
          LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
            item.entityType,
            item.entityKey,
            item.mapName,
          ): item,
      };
      final toPersist = pendingByScopedKey.entries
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

  Future<String?> materializePackageMediaFile({
    required PackagePreviewResult preview,
    required Archive? packageArchive,
    required String packageMediaPath,
    required String dataPath,
    required Map<String, String> importedMediaPathCache,
  }) async {
    final fileName = extractArchiveFileNameFromPackagePath(packageMediaPath);
    if (fileName.isEmpty) return null;
    final cacheKey = fileName.toLowerCase();
    final extension = p.extension(fileName).toLowerCase();
    if (!trackedMediaExtensions.contains(extension)) {
      return null;
    }
    if (!preview.availablePackageFiles.contains(fileName)) {
      return null;
    }

    final cachedPath = importedMediaPathCache[cacheKey];
    if (cachedPath != null && await File(cachedPath).exists()) {
      return cachedPath;
    }

    if (packageArchive == null) {
      return null;
    }

    final archiveFile =
        findArchiveFileByNameOrBasename(packageArchive, fileName);
    if (archiveFile == null || !archiveFile.isFile) {
      return null;
    }
    if (archiveFile.size < 0 ||
        archiveFile.size > maxImportPackageEntrySizeBytes) {
      return null;
    }

    final bytes = archiveFile.content;
    final expectedSize = preview.packageFileSizes[fileName];
    if (expectedSize != null && expectedSize != bytes.length) {
      return null;
    }
    final expectedHash = preview.packageFileHashes[fileName];
    if (expectedHash != null &&
        expectedHash.isNotEmpty &&
        sha256BytesHex(bytes) != expectedHash) {
      return null;
    }

    final savePath = p.join(dataPath, '${const Uuid().v4()}$extension');
    await File(savePath).writeAsBytes(bytes, flush: true);
    importedMediaPathCache[cacheKey] = savePath;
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
  }) async {
    final normalized = normalizeLegacyBuiltinAssetPath(rawPath);
    if (normalized.isEmpty) return '';
    if (isAssetPath(normalized)) return normalized;
    if (await isLocalFileEquivalentToPackagePath(
      localPath: currentLocalPath,
      sharedRawPath: normalized,
      packageFileHashes: preview.packageFileHashes,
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
    );
  }

  Future<int> upsertMapsForImport(
    PackagePreviewResult preview, {
    required Archive? packageArchive,
    required String dataPath,
    required Map<String, String> importedMediaPathCache,
    Set<String>? allowedMapNames,
  }) async {
    if (preview.maps.isEmpty) return 0;
    var changedCount = 0;
    final mapByNormName = <String, GameMap>{};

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
      );
      final nextIconPath = await resolveImportedMapPath(
        preview: preview,
        packageArchive: packageArchive,
        rawPath: shared.iconPath,
        currentLocalPath: existing?.iconPath ?? '',
        dataPath: dataPath,
        importedMediaPathCache: importedMediaPathCache,
      );

      if (existing == null) {
        final created = GameMap(
          name: mapName,
          backgroundPath: nextBackgroundPath ?? '',
          iconPath: nextIconPath ?? '',
        );
        final layersToCreate = <MapLayer>[];
        final sharedLayers = shared.layers.toList(growable: false)
          ..sort((a, b) {
            final orderCompare = a.sortOrder.compareTo(b.sortOrder);
            if (orderCompare != 0) return orderCompare;
            return a.name.compareTo(b.name);
          });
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
          );
          layersToCreate.add(MapLayer(
            name: layerName,
            assetPath: nextAssetPath ?? '',
            sortOrder: sharedLayer.sortOrder,
          ));
        }

        await isar.writeTxn(() async {
          await isar.gameMaps.put(created);
          if (layersToCreate.isNotEmpty) {
            await isar.mapLayers.putAll(layersToCreate);
            created.layers.addAll(layersToCreate);
            await created.layers.save();
          }
        });
        mapByNormName[normMap] = created;
        changedCount++;
        continue;
      }

      mapByNormName[normMap] = existing;
      final replacedMapAssetPaths = <String>{};
      var mapChanged = false;
      if (nextBackgroundPath != null &&
          existing.backgroundPath != nextBackgroundPath) {
        if (existing.backgroundPath.trim().isNotEmpty) {
          replacedMapAssetPaths.add(existing.backgroundPath.trim());
        }
        existing.backgroundPath = nextBackgroundPath;
        mapChanged = true;
      }
      if (nextIconPath != null && existing.iconPath != nextIconPath) {
        if (existing.iconPath.trim().isNotEmpty) {
          replacedMapAssetPaths.add(existing.iconPath.trim());
        }
        existing.iconPath = nextIconPath;
        mapChanged = true;
      }

      await existing.layers.load();
      final layerByName = <String, MapLayer>{
        for (final layer in existing.layers)
          if (layer.name.trim().isNotEmpty) layer.name.trim(): layer,
      };
      final layerByLowerName = <String, MapLayer>{
        for (final layer in existing.layers)
          if (layer.name.trim().isNotEmpty)
            layer.name.trim().toLowerCase(): layer,
      };
      final toCreate = <MapLayer>[];
      final toUpdate = <MapLayer>[];
      final sharedLayers = shared.layers.toList(growable: false)
        ..sort((a, b) {
          final orderCompare = a.sortOrder.compareTo(b.sortOrder);
          if (orderCompare != 0) return orderCompare;
          return a.name.compareTo(b.name);
        });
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
            replacedMapAssetPaths.add(localLayer.assetPath.trim());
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

      await isar.writeTxn(() async {
        if (mapChanged) {
          await isar.gameMaps.put(existing);
        }
        if (toCreate.isNotEmpty) {
          await isar.mapLayers.putAll(toCreate);
          existing.layers.addAll(toCreate);
          await existing.layers.save();
        }
        if (toUpdate.isNotEmpty) {
          await isar.mapLayers.putAll(toUpdate);
        }
      });
      await mediaCleanupDelegate
          .deleteMediaFilesIfUnused(replacedMapAssetPaths);
      changedCount++;
    }

    return changedCount;
  }
}
