import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:isar_community/isar.dart';

import '../../data/builtin_maps.dart';
import '../../models.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../favorite_folder_service.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../map_management_service.dart';
import '../tag/tag_preset_resolver.dart';
import '../tag_uuid_service.dart';
import 'data_package_models.dart';
import 'lan_sync_package_builder.dart';
import 'package_archive_codec.dart';
import 'package_sync_helpers.dart';

class PackagePreviewParser {
  final Isar isar;
  final LanSyncPackageBuilder lanSyncBuilder;

  PackagePreviewParser(this.isar, this.lanSyncBuilder);

  Future<PackagePreviewResult?> previewPackage(
    String filePath, {
    ImportPackageMode mode = ImportPackageMode.normal,
    bool requireTrustedPackage = false,
  }) async {
    try {
      await MapManagementService.flushRegisteredPendingDeletes(isar);
      if (!filePath.toLowerCase().endsWith('.cs2pkg')) {
        return null;
      }

      final file = File(filePath);
      if (!file.existsSync()) return null;
      if (file.lengthSync() > maxImportPackageSizeBytes) {
        return null;
      }

      return await withOpenedCs2PackageArchive(filePath, (archive) async {
        if (archive == null) return null;
        final archiveFiles =
            archive.where((entry) => entry.isFile).toList(growable: false);

        final archiveFilesByPath = <String, ArchiveFile>{};
        final archiveFilesByLowerPath = <String, ArchiveFile>{};
        var expandedSize = 0;
        for (final archiveFile in archiveFiles) {
          final normalizedPath = normalizePackageArchivePath(archiveFile.name);
          final fileName =
              extractArchiveFileNameFromPackagePath(archiveFile.name);
          if (normalizedPath.isEmpty || fileName.isEmpty) return null;
          if (archiveFilesByPath.containsKey(normalizedPath)) {
            return null;
          }
          if (archiveFile.size < 0 ||
              archiveFile.size > maxImportPackageEntrySizeBytes) {
            return null;
          }
          expandedSize += archiveFile.size;
          if (expandedSize > maxImportPackageExpandedSizeBytes) {
            return null;
          }
          archiveFilesByPath[normalizedPath] = archiveFile;
          archiveFilesByLowerPath.putIfAbsent(
            normalizedPath.toLowerCase(),
            () => archiveFile,
          );
        }
        final importableFileCount = archiveFilesByPath.keys
            .where((name) =>
                name != packageDataFileName && name != packageManifestFileName)
            .length;
        if (importableFileCount > maxImportPackageFileCount) {
          return null;
        }

        List<int>? dataBytes;
        var packageType = packageTypeExport;
        var schemaVersion = 1;
        var isTrustedPackage = false;
        var isLegacyPackage = true;
        final availablePackageFiles = <String>{};
        final packageFileHashes = <String, String>{};
        final packageFileSizes = <String, int>{};

        final manifestArchiveFile =
            archiveFilesByPath[packageManifestFileName] ??
                archiveFilesByLowerPath[packageManifestFileName.toLowerCase()];
        if (manifestArchiveFile != null) {
          final manifestDecoded =
              jsonDecode(utf8.decode(manifestArchiveFile.content));
          if (manifestDecoded is! Map) {
            return null;
          }
          final manifest = PackageManifestData.fromJson(
            Map<String, dynamic>.from(manifestDecoded),
          );
          if (!manifest.isValid) return null;

          final manifestNames = <String>{};
          for (final entry in manifest.files) {
            final entryPath = normalizePackageArchivePath(entry.path);
            final entryFileName =
                extractArchiveFileNameFromPackagePath(entry.path);
            if (entryPath.isEmpty || entryFileName.isEmpty) {
              return null;
            }
            if (!manifestNames.add(entryPath)) {
              return null;
            }
          }
          final actualNames = archiveFilesByPath.keys
              .where((name) => name != packageManifestFileName)
              .toSet();
          if (actualNames.length != manifestNames.length ||
              !actualNames.containsAll(manifestNames) ||
              !manifestNames.containsAll(actualNames)) {
            return null;
          }

          final manifestFilesJson = <Map<String, dynamic>>[];
          for (final entry in manifest.files) {
            final entryPath = normalizePackageArchivePath(entry.path);
            final archiveFile = archiveFilesByPath[entryPath];
            if (archiveFile == null) return null;
            if (archiveFile.size != entry.sizeBytes) {
              return null;
            }
            final contentBytes = archiveFile.content;
            final digest = sha256BytesHex(contentBytes);
            if (digest != entry.sha256) {
              return null;
            }
            manifestFilesJson.add(entry.toJson());
            if (entryPath == packageDataFileName) {
              dataBytes = contentBytes;
            } else {
              availablePackageFiles.add(entryPath);
              packageFileHashes[entryPath] = digest;
              packageFileSizes[entryPath] = entry.sizeBytes;
            }
            archiveFile.clear();
          }

          if (dataBytes == null) {
            return null;
          }

          final expectedHmac = computePackageContentHmac(
            schemaVersion: manifest.schemaVersion,
            packageType: manifest.packageType,
            createdAtMs: manifest.createdAt,
            files: manifestFilesJson,
          );
          if (expectedHmac != manifest.contentHmac) {
            return null;
          }

          schemaVersion = manifest.schemaVersion;
          packageType = manifest.packageType;
          isTrustedPackage = true;
          isLegacyPackage = false;
        } else {
          if (requireTrustedPackage) {
            return null;
          }
          final dataArchiveFile = archiveFilesByPath[packageDataFileName] ??
              archiveFilesByLowerPath[packageDataFileName.toLowerCase()];
          if (dataArchiveFile == null) {
            return null;
          }
          dataBytes = dataArchiveFile.content;
          for (final entry in archiveFilesByPath.entries) {
            if (entry.key.toLowerCase() == packageDataFileName.toLowerCase()) {
              continue;
            }
            if (entry.key.toLowerCase() ==
                packageManifestFileName.toLowerCase()) {
              continue;
            }
            availablePackageFiles.add(entry.key);
            packageFileSizes[entry.key] = entry.value.size;
            final entryBytes = entry.value.content;
            packageFileHashes[entry.key] = sha256BytesHex(entryBytes);
            entry.value.clear();
          }
        }

        if (requireTrustedPackage && !isTrustedPackage) {
          return null;
        }

        List<dynamic> grenadesData = [];
        final tagsByUuid = <String, PackageTagData>{};
        final tagsByScopedKey = <String, PackageTagData>{};
        final areas = <PackageAreaData>[];
        final favoriteFolders = <PackageFavoriteFolderData>[];
        final impactGroups = <PackageImpactGroupData>[];
        final maps = <PackageMapData>[];
        final grenadeTombstones = <PackageGrenadeTombstoneData>[];
        final entityTombstones = <PackageEntityTombstoneData>[];
        final decoded = jsonDecode(utf8.decode(dataBytes));
        if (decoded is Map) {
          final decodedMap = Map<String, dynamic>.from(decoded);
          schemaVersion =
              readOptionalJsonInt(decodedMap['schemaVersion']) ?? schemaVersion;
          final grenadesRaw = decodedMap['grenades'];
          if (grenadesRaw is List) {
            grenadesData = grenadesRaw;
          }
          final tagsRaw = decodedMap['tags'];
          if (tagsRaw is List) {
            for (final raw in tagsRaw) {
              if (raw is! Map) continue;
              final tag =
                  PackageTagData.fromJson(Map<String, dynamic>.from(raw));
              if (tag.tagUuid.isEmpty || tag.name.isEmpty) continue;
              tagsByUuid[tag.tagUuid] = tag;
              final scopedKey = scopedTagUuidKey(tag.mapName, tag.tagUuid);
              final previous = tagsByScopedKey[scopedKey];
              if (previous == null || tag.updatedAt >= previous.updatedAt) {
                tagsByScopedKey[scopedKey] = tag;
              }
            }
          }
          final areasRaw = decodedMap['areas'];
          if (areasRaw is List) {
            for (final raw in areasRaw) {
              if (raw is! Map) continue;
              final area =
                  PackageAreaData.fromJson(Map<String, dynamic>.from(raw));
              if (area.tagUuid.isEmpty) continue;
              areas.add(area);
            }
          }
          final favoriteFoldersRaw = decodedMap['favoriteFolders'];
          if (favoriteFoldersRaw is List) {
            final defaultFolderKey = normalizeFolderNameKey(
              FavoriteFolderService.defaultFolderName,
            );
            for (final raw in favoriteFoldersRaw) {
              if (raw is! Map) continue;
              final folder = PackageFavoriteFolderData.fromJson(
                Map<String, dynamic>.from(raw),
              );
              final folderKey = normalizeFolderNameKey(folder.nameKey);
              if (folder.mapName.isEmpty ||
                  folderKey.isEmpty ||
                  (folderKey != defaultFolderKey &&
                      normalizeFolderNameKey(folder.name) ==
                          defaultFolderKey)) {
                continue;
              }
              favoriteFolders.add(folder);
            }
          }
          final impactGroupsRaw = decodedMap['impactGroups'];
          if (impactGroupsRaw is List) {
            for (final raw in impactGroupsRaw) {
              if (raw is! Map) continue;
              final rawMap = Map<String, dynamic>.from(raw);
              final rawX = readOptionalJsonDouble(rawMap['impactXRatio']);
              final rawY = readOptionalJsonDouble(rawMap['impactYRatio']);
              final rawType = readOptionalJsonInt(rawMap['type']);
              if (rawX == null || rawY == null || rawType == null) continue;
              final group = PackageImpactGroupData.fromJson(rawMap);
              if (!isValidPackageImpactGroup(group)) {
                continue;
              }
              impactGroups.add(group);
            }
          }
          final mapsRaw = decodedMap['maps'];
          if (mapsRaw is List) {
            String resolveMapAssetPath(String rawPath) {
              final normalized = normalizeLegacyBuiltinAssetPath(rawPath);
              if (normalized.isEmpty || isAssetPath(normalized)) {
                return rawPath;
              }
              return resolvePackageArchiveFileKey(
                    normalized,
                    availablePackageFiles,
                  ) ??
                  rawPath;
            }

            final byName = <String, PackageMapData>{};
            for (final raw in mapsRaw) {
              if (raw is! Map) continue;
              final parsed = PackageMapData.fromJson(
                Map<String, dynamic>.from(raw),
              );
              if (parsed.mapName.isEmpty) continue;
              final mapData = PackageMapData(
                mapName: parsed.mapName,
                backgroundPath: resolveMapAssetPath(parsed.backgroundPath),
                iconPath: resolveMapAssetPath(parsed.iconPath),
                layers: parsed.layers
                    .map((layer) => PackageMapLayerData(
                          name: layer.name,
                          assetPath: resolveMapAssetPath(layer.assetPath),
                          sortOrder: layer.sortOrder,
                        ))
                    .toList(growable: false),
              );
              byName[normalizeMapNameKey(mapData.mapName)] = mapData;
            }
            maps.addAll(byName.values);
          }
          final allowTombstonesInPreview =
              mode == ImportPackageMode.lanSync && isTrustedPackage;
          final grenadeTombstonesRaw = decodedMap['grenadeTombstones'];
          if (allowTombstonesInPreview && grenadeTombstonesRaw is List) {
            for (final raw in grenadeTombstonesRaw) {
              if (raw is! Map) continue;
              final tombstone = PackageGrenadeTombstoneData.fromJson(
                Map<String, dynamic>.from(raw),
              );
              if (tombstone.uniqueId.isEmpty || tombstone.mapName.isEmpty) {
                continue;
              }
              grenadeTombstones.add(tombstone);
            }
          }
          final entityTombstonesRaw = decodedMap['entityTombstones'];
          if (allowTombstonesInPreview && entityTombstonesRaw is List) {
            for (final raw in entityTombstonesRaw) {
              if (raw is! Map) continue;
              final tombstone = PackageEntityTombstoneData.fromJson(
                Map<String, dynamic>.from(raw),
              );
              if (!LanSyncEntityTombstoneType.values
                      .contains(tombstone.entityType) ||
                  tombstone.entityKey.isEmpty ||
                  tombstone.mapName.isEmpty) {
                continue;
              }
              entityTombstones.add(tombstone);
            }
          }
        } else if (decoded is List) {
          grenadesData = decoded;
          schemaVersion = 1;
        }

        final tags = tagsByScopedKey.values.toList(growable: false);
        if (grenadesData.isEmpty &&
            tags.isEmpty &&
            tagsByUuid.isEmpty &&
            areas.isEmpty &&
            favoriteFolders.isEmpty &&
            impactGroups.isEmpty &&
            maps.isEmpty &&
            grenadeTombstones.isEmpty &&
            entityTombstones.isEmpty) {
          return null;
        }

        // 过滤本地已有的内置地图，避免预览和同步触碰客户端内置资源
        if (maps.isNotEmpty) {
          final filteredMaps = <PackageMapData>[];
          for (final mapData in maps) {
            final local =
                await findGameMapByNameIgnoreCase(isar, mapData.mapName);
            if (local != null && isBuiltinAssetMap(local)) continue;
            if (local == null &&
                !mapData.layers.any((layer) => layer.name.trim().isNotEmpty)) {
              continue;
            }
            filteredMaps.add(mapData);
          }
          maps
            ..clear()
            ..addAll(filteredMaps);
        }

        final creatableMapNames = <String>{};
        final creatableLayersByMap = <String, Set<String>>{};
        for (final mapData in maps) {
          final normMap = normalizeMapNameKey(mapData.mapName);
          if (normMap.isEmpty) continue;
          creatableMapNames.add(normMap);
          final layerSet =
              creatableLayersByMap.putIfAbsent(normMap, () => <String>{});
          for (final layer in mapData.layers) {
            final lowerLayer = layer.name.trim().toLowerCase();
            if (lowerLayer.isNotEmpty) {
              layerSet.add(lowerLayer);
            }
          }
        }

        final grenadesByMap = <String, List<GrenadePreviewItem>>{};
        final displayMapNameByNorm = <String, String>{};
        final seenPreviewUniqueIds = <String>{};
        final dedupedGrenadesData = <Map<String, dynamic>>[];
        final indexByUniqueId = <String, int>{};
        final updatedAtMsByUniqueId = <String, int>{};

        for (final rawItem in grenadesData) {
          if (rawItem is! Map) continue;
          final item = Map<String, dynamic>.from(rawItem);
          final rawUniqueId = readTrimmedJsonString(item['uniqueId']);
          if (rawUniqueId.isEmpty) {
            dedupedGrenadesData.add(item);
            continue;
          }
          final updatedAtMs = readComparableTimestampMs(item['updatedAt']);
          final prevIdx = indexByUniqueId[rawUniqueId];
          if (prevIdx == null) {
            indexByUniqueId[rawUniqueId] = dedupedGrenadesData.length;
            updatedAtMsByUniqueId[rawUniqueId] = updatedAtMs;
            dedupedGrenadesData.add(item);
          } else if (updatedAtMs >= updatedAtMsByUniqueId[rawUniqueId]!) {
            dedupedGrenadesData[prevIdx] = item;
            updatedAtMsByUniqueId[rawUniqueId] = updatedAtMs;
          }
        }

        for (final item in dedupedGrenadesData) {
          final lookup = parseImportedGrenadeLookupFields(item);
          final requestedMapName = lookup.mapName;
          final layerName = lookup.layerName;
          final title = lookup.title;
          final type = normalizeImportedGrenadeType(
            readOptionalJsonInt(item['type']),
          );
          final author = readOptionalJsonString(item['author']);
          final importedUniqueId = lookup.importedUniqueId;
          final xRatio = lookup.xRatio;
          final yRatio = lookup.yRatio;
          final updatedAtMs = readComparableTimestampMs(item['updatedAt']);
          final importedUpdatedAt =
              DateTime.fromMillisecondsSinceEpoch(updatedAtMs);

          final map = await findGameMapByNameIgnoreCase(isar, requestedMapName);
          final normMapKey = normalizeMapNameKey(requestedMapName);
          final mapName = map != null && map.name.trim().isNotEmpty
              ? map.name.trim()
              : displayMapNameByNorm.putIfAbsent(
                  normMapKey, () => requestedMapName);
          displayMapNameByNorm.putIfAbsent(normMapKey, () => mapName);

          late final String uniqueId;
          if (importedUniqueId != null) {
            uniqueId = importedUniqueId;
            seenPreviewUniqueIds.add(uniqueId);
          } else {
            var candidateId = '${mapName}_${title}_${xRatio}_$yRatio';
            if (!seenPreviewUniqueIds.add(candidateId)) {
              var suffix = 2;
              while (!seenPreviewUniqueIds.add('${candidateId}_$suffix')) {
                suffix++;
              }
              candidateId = '${candidateId}_$suffix';
            }
            uniqueId = candidateId;
          }
          var status = ImportStatus.skip;
          final creatableLayers = creatableLayersByMap[normMapKey];
          final hasCreatableLayers = creatableLayers?.isNotEmpty ?? false;

          if (map == null) {
            if (creatableMapNames.contains(normMapKey) && hasCreatableLayers) {
              status = ImportStatus.newItem;
            }
          } else {
            await map.layers.load();
            final targetLayerLower = layerName.trim().toLowerCase();
            final hasLocalMatchedLayer = map.layers.any(
              (l) => l.name.trim().toLowerCase() == targetLayerLower,
            );
            final isPendingCreatableLayer = !isBuiltinAssetMap(map) &&
                !hasLocalMatchedLayer &&
                (creatableLayers?.contains(targetLayerLower) ?? false);
            Grenade? existing;
            var resolvedForCompare = false;
            if (isPendingCreatableLayer) {
              // 待建自定义楼层尚未入库，禁止回退首层以免跨层误匹配无 uniqueId 道具
              if (importedUniqueId != null) {
                existing =
                    await findExistingGrenadeByUniqueId(isar, importedUniqueId);
              }
              resolvedForCompare = true;
            } else {
              final layer = await resolveTargetLayerForImport(map, layerName);
              if (layer == null) {
                if (!isBuiltinAssetMap(map) && hasCreatableLayers) {
                  status = ImportStatus.newItem;
                }
              } else {
                existing = await findExistingGrenadeForImport(
                  isar,
                  layer,
                  importedUniqueId: importedUniqueId,
                  title: title,
                  xRatio: xRatio,
                  yRatio: yRatio,
                );
                resolvedForCompare = true;
              }
            }
            if (resolvedForCompare) {
              if (existing == null) {
                status = ImportStatus.newItem;
              } else if (await lanSyncBuilder.shouldImportGrenadeOverLocal(
                existing,
                item,
                packageFileHashes,
                availableArchiveFiles: availablePackageFiles,
                mode: mode,
              )) {
                status = ImportStatus.update;
              } else {
                status = ImportStatus.skip;
              }
            }
          }

          final previewItem = GrenadePreviewItem(
            rawData: item,
            uniqueId: uniqueId,
            title: title,
            type: type,
            mapName: mapName,
            layerName: layerName,
            author: author,
            status: status,
            updatedAt: importedUpdatedAt,
          );

          grenadesByMap.putIfAbsent(mapName, () => []);
          grenadesByMap[mapName]!.add(previewItem);
        }

        final metadataPreviewCounts = await _buildMetadataPreviewCounts(
          schemaVersion: schemaVersion,
          tags: tags,
          areas: areas,
          favoriteFolders: favoriteFolders,
          impactGroups: impactGroups,
          maps: maps,
          packageFileHashes: packageFileHashes,
          availablePackageFiles: availablePackageFiles,
          creatableMapNames: creatableMapNames,
          creatableLayersByMap: creatableLayersByMap,
        );

        return PackagePreviewResult(
          grenadesByMap: grenadesByMap,
          filePath: filePath,
          memoryImages: const {},
          schemaVersion: schemaVersion,
          packageType: packageType,
          isTrustedPackage: isTrustedPackage,
          isLegacyPackage: isLegacyPackage,
          packageFileHashes: packageFileHashes,
          packageFileSizes: packageFileSizes,
          availablePackageFiles: availablePackageFiles,
          tagsByUuid: tagsByUuid,
          tags: tags,
          areas: areas,
          favoriteFolders: favoriteFolders,
          impactGroups: impactGroups,
          maps: maps,
          grenadeTombstones: grenadeTombstones,
          entityTombstones: entityTombstones,
          changedTagCount: metadataPreviewCounts.tags,
          changedAreaCount: metadataPreviewCounts.areas,
          changedFavoriteFolderCount: metadataPreviewCounts.favoriteFolders,
          changedImpactGroupCount: metadataPreviewCounts.impactGroups,
          changedMapCount: metadataPreviewCounts.maps,
          metadataChangeCountByMap:
              metadataPreviewCounts.metadataChangeCountByMap,
        );
      });
    } on IsarError {
      if (isar.isOpen) return null;
      rethrow;
    } catch (_) {
      return null;
    }
  }

  Future<MetadataPreviewCounts> _buildMetadataPreviewCounts({
    required int schemaVersion,
    required List<PackageTagData> tags,
    required List<PackageAreaData> areas,
    required List<PackageFavoriteFolderData> favoriteFolders,
    required List<PackageImpactGroupData> impactGroups,
    required List<PackageMapData> maps,
    required Map<String, String> packageFileHashes,
    required Set<String> availablePackageFiles,
    required Set<String> creatableMapNames,
    required Map<String, Set<String>> creatableLayersByMap,
  }) async {
    final tagMapNames = <String>{
      for (final tag in tags)
        if (tag.mapName.trim().isNotEmpty) tag.mapName.trim(),
      for (final area in areas)
        if (area.mapName.trim().isNotEmpty) area.mapName.trim(),
    };
    final previewTagContext = await buildLocalTagContext(isar, tagMapNames);
    final allTags = await isar.tags.where().findAll();
    final indexed = indexLocalTagOwnershipAndRoles(allTags);
    final protectedRoleTagsByMapId = indexed.protectedRoleTagsByMapId;
    final tagMapIdsByUuid = indexed.tagMapIdsByUuid;
    final byMap = <String, int>{};
    var changedTags = 0;
    final creatableTagsByScopedUuid = <String, PackageTagData>{};
    final creatableTagsByMapAndSemantic = <String, PackageTagData>{};
    final resolvedTagDimensionByScopedKey = <String, int>{};
    final claimedLocalTagIds = <int>{};
    final finalDimensionByTagId = <int, int>{};
    final unmatchedTags = <PackageTagData>[];
    final pendingSlotSyncs = <SimulatedTagSlotUpdate>[];
    final matchedFirstPass =
        <({String scopedKey, Tag localByUuid, PackageTagData tag})>[];
    for (final tag in tags) {
      final normMap = normalizeMapNameKey(tag.mapName);
      final uuid = tag.tagUuid.trim();
      if (normMap.isEmpty || uuid.isEmpty) continue;
      final scopedKey = scopedTagUuidKey(normMap, uuid);
      final map = previewTagContext.mapByName[tag.mapName.trim()];
      final localByUuid =
          map == null ? null : previewTagContext.findByMapAndUuid(map.id, uuid);
      if (map == null || localByUuid == null) {
        unmatchedTags.add(tag);
        continue;
      }

      if (localByUuid.id != Isar.autoIncrement) {
        claimedLocalTagIds.add(localByUuid.id);
      }
      final isTamperingProtectedRole =
          isTamperingProtectedBuiltinRoleTag(localByUuid, tag);
      final contentDifferent = isTagDifferent(localByUuid, tag);
      final willApplyShared = !isTamperingProtectedRole &&
          tag.updatedAt > localByUuid.updatedAt.millisecondsSinceEpoch &&
          contentDifferent;
      if (!isTamperingProtectedRole &&
          (requiresManualConflictResolution(
                sharedUpdatedAtMs: tag.updatedAt,
                localUpdatedAtMs: localByUuid.updatedAt.millisecondsSinceEpoch,
                contentDifferent: contentDifferent,
              ) ||
              willApplyShared)) {
        changedTags++;
        _recordMapMetadataChange(byMap, tag.mapName);
      }
      final finalDim = willApplyShared ? tag.dimension : localByUuid.dimension;
      resolvedTagDimensionByScopedKey[scopedKey] = finalDim;
      finalDimensionByTagId[localByUuid.id] = finalDim;
      matchedFirstPass.add((
        scopedKey: scopedKey,
        localByUuid: localByUuid,
        tag: tag,
      ));
      if (willApplyShared) {
        pendingSlotSyncs.add((
          mapId: map.id,
          localByUuid: localByUuid,
          shared: tag,
        ));
        final normalizedName = TagUuidService.normalizeName(tag.name);
        if (tag.dimension == TagDimension.area && normalizedName.isNotEmpty) {
          creatableTagsByMapAndSemantic[
              '$normMap|${tag.dimension}|$normalizedName'] = tag;
        }
      }
    }
    final simResult =
        simulateTagSlotSyncAndMerges(previewTagContext, pendingSlotSyncs);
    for (final matched in matchedFirstPass) {
      final survivor = simResult.effectiveTarget(matched.localByUuid);
      resolvedTagDimensionByScopedKey[matched.scopedKey] =
          finalDimensionByTagId[survivor.id] ?? survivor.dimension;
    }

    for (final tag in unmatchedTags) {
      final normMap = normalizeMapNameKey(tag.mapName);
      final uuid = tag.tagUuid.trim();
      final normUuid = normalizeTagUuid(uuid);
      final scopedKey = scopedTagUuidKey(normMap, uuid);
      final normalizedName = TagUuidService.normalizeName(tag.name);
      final map = previewTagContext.mapByName[tag.mapName.trim()];
      if (map == null) {
        if (!creatableMapNames.contains(normMap)) continue;
        changedTags++;
        _recordMapMetadataChange(byMap, tag.mapName);
        resolvedTagDimensionByScopedKey[scopedKey] = tag.dimension;
        creatableTagsByScopedUuid[scopedKey] = tag;
        if (normalizedName.isNotEmpty) {
          creatableTagsByMapAndSemantic[
              '$normMap|${tag.dimension}|$normalizedName'] = tag;
        }
        continue;
      }

      final semanticTag = previewTagContext
          .localBySemantic[semanticTagKey(map.id, tag.dimension, tag.name)];
      if (semanticTag != null) {
        if (isProtectedBuiltinRoleTag(semanticTag) ||
            claimedLocalTagIds.contains(semanticTag.id)) {
          resolvedTagDimensionByScopedKey[scopedKey] =
              finalDimensionByTagId[semanticTag.id] ?? semanticTag.dimension;
          continue;
        }
        final canAdoptSharedUuid =
            canAdoptIncomingSharedTagUuid(tagMapIdsByUuid, normUuid, map.id);
        final contentDiffForCount = isSemanticTagDifferentOrAdoptable(
          semanticTag,
          tag,
          canAdoptSharedUuid: canAdoptSharedUuid,
        );
        if (requiresManualConflictResolution(
              sharedUpdatedAtMs: tag.updatedAt,
              localUpdatedAtMs: semanticTag.updatedAt.millisecondsSinceEpoch,
              contentDifferent: contentDiffForCount,
            ) ||
            (tag.updatedAt > semanticTag.updatedAt.millisecondsSinceEpoch &&
                contentDiffForCount)) {
          changedTags++;
          _recordMapMetadataChange(byMap, tag.mapName);
        }
        final willApplyShared =
            tag.updatedAt > semanticTag.updatedAt.millisecondsSinceEpoch &&
                isTagDifferent(semanticTag, tag);
        resolvedTagDimensionByScopedKey[scopedKey] = willApplyShared
            ? tag.dimension
            : (finalDimensionByTagId[semanticTag.id] ?? semanticTag.dimension);
        continue;
      }

      final builtinRoleTag = findProtectedBuiltinRoleTagForShared(
        protectedRoleTagsByMapId[map.id] ?? const <Tag>[],
        tag,
      );
      if (builtinRoleTag != null) {
        resolvedTagDimensionByScopedKey[scopedKey] =
            finalDimensionByTagId[builtinRoleTag.id] ??
                builtinRoleTag.dimension;
        continue;
      }

      changedTags++;
      _recordMapMetadataChange(byMap, tag.mapName);
      resolvedTagDimensionByScopedKey[scopedKey] = tag.dimension;
      creatableTagsByScopedUuid[scopedKey] = tag;
      if (normalizedName.isNotEmpty) {
        creatableTagsByMapAndSemantic[
            '$normMap|${tag.dimension}|$normalizedName'] = tag;
      }
    }

    final changedAreas = await _countChangedPreviewAreas(
      areas,
      tags,
      byMap,
      tagContext: previewTagContext,
      simResult: simResult,
      creatableMapNames: creatableMapNames,
      creatableLayersByMap: creatableLayersByMap,
      creatableTagsByScopedUuid: creatableTagsByScopedUuid,
      creatableTagsByMapAndSemantic: creatableTagsByMapAndSemantic,
      resolvedTagDimensionByScopedKey: resolvedTagDimensionByScopedKey,
      finalDimensionByTagId: finalDimensionByTagId,
    );
    final changedFavoriteFolders = schemaVersion < 3
        ? 0
        : await _countChangedPreviewFavoriteFolders(
            favoriteFolders,
            byMap,
            creatableMapNames: creatableMapNames,
          );
    final changedImpactGroups = schemaVersion < 3
        ? 0
        : await _countChangedPreviewImpactGroups(
            impactGroups,
            byMap,
            creatableMapNames: creatableMapNames,
            creatableLayersByMap: creatableLayersByMap,
          );
    final changedMaps = await _countChangedPreviewMaps(
      maps,
      packageFileHashes: packageFileHashes,
      availablePackageFiles: availablePackageFiles,
      byMap: byMap,
    );
    return MetadataPreviewCounts(
      tags: changedTags,
      areas: changedAreas,
      favoriteFolders: changedFavoriteFolders,
      impactGroups: changedImpactGroups,
      maps: changedMaps,
      metadataChangeCountByMap: Map<String, int>.unmodifiable(byMap),
    );
  }

  void _recordMapMetadataChange(Map<String, int> byMap, String mapName) {
    final normKey = normalizeMapNameKey(mapName);
    if (normKey.isEmpty) return;
    byMap[normKey] = (byMap[normKey] ?? 0) + 1;
  }

  Future<int> _countChangedPreviewAreas(
    List<PackageAreaData> areas,
    List<PackageTagData> tags,
    Map<String, int> byMap, {
    required LocalTagContext tagContext,
    required SimulatedTagMergeState simResult,
    required Set<String> creatableMapNames,
    required Map<String, Set<String>> creatableLayersByMap,
    required Map<String, PackageTagData> creatableTagsByScopedUuid,
    required Map<String, PackageTagData> creatableTagsByMapAndSemantic,
    required Map<String, int> resolvedTagDimensionByScopedKey,
    required Map<int, int> finalDimensionByTagId,
  }) async {
    if (areas.isEmpty) return 0;
    final dedupedShared = dedupePackageAreasByScopedLayer(areas);
    final sharedTagByScopedKey = <String, PackageTagData>{
      for (final tag in tags) scopedTagUuidKey(tag.mapName, tag.tagUuid): tag,
    };
    final layerIndex =
        await PackageLayerIndex.build(tagContext.mapByName.values);

    final existingAreasByMapAndTag = <String, List<MapArea>>{};
    final resolvedAreaCandidates = <String,
        ({
      PackageAreaData shared,
      GameMap map,
      Tag resolvedTag,
      int layerId,
    })>{};
    var count = 0;
    for (final shared in dedupedShared.values) {
      final map = tagContext.mapByName[shared.mapName.trim()];
      final scopedKey = scopedTagUuidKey(shared.mapName, shared.tagUuid);
      final sharedTag = sharedTagByScopedKey[scopedKey];
      final localTag =
          resolveLocalTagForSharedArea(tagContext, map, shared, sharedTag);
      final normMap = normalizeMapNameKey(shared.mapName);
      final lowerLayer = shared.layerName.trim().toLowerCase();
      final layerId = layerIndex.resolveId(shared.mapName, shared.layerName);
      if (map == null || localTag == null || layerId == null) {
        final mapAvailable = map != null || creatableMapNames.contains(normMap);
        final layerAvailable = layerId != null ||
            (lowerLayer.isNotEmpty &&
                (creatableLayersByMap[normMap]?.contains(lowerLayer) ?? false));
        final normalizedAreaName = TagUuidService.normalizeName(shared.name);
        final creatableTag = creatableTagsByScopedUuid[scopedKey] ??
            (sharedTag == null && normalizedAreaName.isNotEmpty
                ? creatableTagsByMapAndSemantic[
                    '$normMap|${TagDimension.area}|$normalizedAreaName']
                : null);
        final tagAvailable =
            localTag != null || (mapAvailable && creatableTag != null);
        final finalDim = resolvedTagDimensionByScopedKey[scopedKey] ??
            localTag?.dimension ??
            creatableTag?.dimension;
        if (mapAvailable &&
            layerAvailable &&
            tagAvailable &&
            finalDim == TagDimension.area) {
          count++;
          _recordMapMetadataChange(byMap, shared.mapName);
        }
        continue;
      }
      final resolvedTag = simResult.effectiveTarget(localTag);
      final finalTagDimension = resolvedTagDimensionByScopedKey[scopedKey] ??
          finalDimensionByTagId[resolvedTag.id] ??
          resolvedTag.dimension;
      if (finalTagDimension != TagDimension.area) {
        continue;
      }
      final tripleKey = '${map.id}|${resolvedTag.id}|$layerId';
      final previous = resolvedAreaCandidates[tripleKey];
      if (shouldPreferSharedAreaCandidate(
        candidate: shared,
        previous: previous?.shared,
        targetTagUuid: resolvedTag.tagUuid,
      )) {
        resolvedAreaCandidates[tripleKey] = (
          shared: shared,
          map: map,
          resolvedTag: resolvedTag,
          layerId: layerId,
        );
      }
    }

    for (final candidate in resolvedAreaCandidates.values) {
      final shared = candidate.shared;
      final resolvedTag = candidate.resolvedTag;
      final target = await findLatestLocalMergedAreaOnLayer(
        isar,
        mapId: candidate.map.id,
        layerId: candidate.layerId,
        mergedTagIds: simResult.mergedGroupIds(resolvedTag.id),
        cache: existingAreasByMapAndTag,
      );
      if (target == null) {
        count++;
        _recordMapMetadataChange(byMap, shared.mapName);
        continue;
      }
      if (isSharedAreaGeometryEquivalent(target, shared)) {
        continue;
      }
      if (requiresManualConflictResolution(
            sharedUpdatedAtMs: shared.updatedAt,
            localUpdatedAtMs: target.updatedAt.millisecondsSinceEpoch,
            contentDifferent: true,
          ) ||
          shared.updatedAt > target.updatedAt.millisecondsSinceEpoch) {
        count++;
        _recordMapMetadataChange(byMap, shared.mapName);
      }
    }
    return count;
  }

  Future<int> _countChangedPreviewFavoriteFolders(
    List<PackageFavoriteFolderData> favoriteFolders,
    Map<String, int> byMap, {
    required Set<String> creatableMapNames,
  }) async {
    if (favoriteFolders.isEmpty) return 0;
    final sharedByKey = <String, PackageFavoriteFolderData>{};
    for (final folder in favoriteFolders) {
      final nameKey = effectiveFolderNameKey(folder.name, folder.nameKey);
      if (folder.mapName.trim().isEmpty || nameKey.isEmpty) continue;
      final key = favoriteFolderRefKey(
        mapName: folder.mapName,
        nameKey: nameKey,
      );
      final previous = sharedByKey[key];
      if (previous == null || folder.updatedAt >= previous.updatedAt) {
        sharedByKey[key] = folder;
      }
    }

    final mapByNormName = await buildGameMapByNormalizedName(
      isar,
      sharedByKey.values.map((e) => e.mapName),
    );
    final localByMapIdAndNameKey = await loadLocalFavoriteFoldersByMapAndKey(
      isar,
      mapByNormName.values,
    );

    var count = 0;
    for (final entry in sharedByKey.entries) {
      final shared = entry.value;
      final normMap = normalizeMapNameKey(shared.mapName);
      final map = mapByNormName[normMap];
      if (map == null) {
        if (creatableMapNames.contains(normMap)) {
          count++;
          _recordMapMetadataChange(byMap, shared.mapName);
        }
        continue;
      }
      final normalizedNameKey =
          effectiveFolderNameKey(shared.name, shared.nameKey);
      final local = localByMapIdAndNameKey['${map.id}|$normalizedNameKey'];
      if (local == null) {
        count++;
        _recordMapMetadataChange(byMap, shared.mapName);
        continue;
      }
      final contentDifferent = isFavoriteFolderContentDifferent(
        local,
        shared,
        normalizedNameKey,
      );
      if (contentDifferent &&
          shouldApplyIncomingUpdate(
            sharedUpdatedAtMs: shared.updatedAt,
            localUpdatedAtMs: local.updatedAt.millisecondsSinceEpoch,
            contentDifferent: true,
          )) {
        count++;
        _recordMapMetadataChange(byMap, shared.mapName);
      }
    }
    return count;
  }

  Future<int> _countChangedPreviewImpactGroups(
    List<PackageImpactGroupData> impactGroups,
    Map<String, int> byMap, {
    required Set<String> creatableMapNames,
    required Map<String, Set<String>> creatableLayersByMap,
  }) async {
    if (impactGroups.isEmpty) return 0;
    final sharedByKey = <String, PackageImpactGroupData>{};
    for (final group in impactGroups) {
      final key = impactGroupSemanticKey(
        mapName: group.mapName,
        layerName: group.layerName,
        type: group.type,
        name: group.name,
        impactXRatio: group.impactXRatio,
        impactYRatio: group.impactYRatio,
      );
      final previous = sharedByKey[key];
      if (previous == null || group.updatedAt >= previous.updatedAt) {
        sharedByKey[key] = group;
      }
    }

    final mapByNormName = await buildGameMapByNormalizedName(
      isar,
      sharedByKey.values.map((e) => e.mapName),
    );
    final layerIndex = await PackageLayerIndex.build(mapByNormName.values);
    final neededLayerIds = <int>{
      for (final shared in sharedByKey.values)
        if (layerIndex.resolveId(shared.mapName, shared.layerName)
            case final layerId?)
          layerId,
    };
    final localBySemanticKey = await loadLocalImpactGroupsBySemanticKey(
      isar,
      neededLayerIds,
    );

    var count = 0;
    for (final entry in sharedByKey.entries) {
      final layer =
          layerIndex.resolve(entry.value.mapName, entry.value.layerName);
      if (layer == null) {
        final normMap = normalizeMapNameKey(entry.value.mapName);
        final lowerLayerName = entry.value.layerName.trim().toLowerCase();
        final mapExists = mapByNormName.containsKey(normMap);
        final hasCreatableLayer = lowerLayerName.isNotEmpty &&
            (creatableLayersByMap[normMap]?.contains(lowerLayerName) ?? false);
        final canCreate = mapExists
            ? hasCreatableLayer
            : (creatableMapNames.contains(normMap) && hasCreatableLayer);
        if (canCreate) {
          count++;
          _recordMapMetadataChange(byMap, entry.value.mapName);
        }
        continue;
      }
      final local = localBySemanticKey[entry.key];
      if (local == null) {
        count++;
        _recordMapMetadataChange(byMap, entry.value.mapName);
        continue;
      }
      final shared = entry.value;
      final contentDifferent = isImpactGroupContentDifferent(local, shared);
      if (contentDifferent &&
          shouldApplyIncomingUpdate(
            sharedUpdatedAtMs: shared.updatedAt,
            localUpdatedAtMs: local.updatedAt.millisecondsSinceEpoch,
            contentDifferent: contentDifferent,
          )) {
        count++;
        _recordMapMetadataChange(byMap, shared.mapName);
      }
    }
    return count;
  }

  Future<int> _countChangedPreviewMaps(
    List<PackageMapData> maps, {
    required Map<String, String> packageFileHashes,
    required Set<String> availablePackageFiles,
    required Map<String, int> byMap,
  }) async {
    if (maps.isEmpty) return 0;
    var count = 0;
    for (final shared in maps) {
      final local = await findGameMapByNameIgnoreCase(isar, shared.mapName);
      if (local != null && isBuiltinAssetMap(local)) continue;
      if (local == null ||
          !await isSharedMapEquivalentToLocal(
            shared,
            local,
            packageFileHashes: packageFileHashes,
            availablePackageFiles: availablePackageFiles,
            treatMissingPackageFileAsNoop: true,
          )) {
        count++;
        _recordMapMetadataChange(byMap, shared.mapName);
      }
    }
    return count;
  }
}
