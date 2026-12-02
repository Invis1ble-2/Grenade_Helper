import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../models.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import 'data_package_models.dart';
import 'data_sync_and_media_models.dart';
import 'package_archive_codec.dart';
import 'package_export_engine.dart';
import 'package_sync_helpers.dart';

class LanSyncPackageBuilder {
  static int _lanTempSeq = 0;

  final Isar isar;
  final PackageExportEngine exportEngine;

  LanSyncPackageBuilder(this.isar, this.exportEngine);

  Future<Map<String, GameMap>> _resolveScopeMaps(Set<String> mapKeys) async {
    final normalized =
        mapKeys.map(normalizeMapNameKey).where((e) => e.isNotEmpty).toSet();
    if (normalized.isEmpty) return const {};
    final maps = await isar.gameMaps.where().findAll();
    return {
      for (final map in maps)
        if (normalized.contains(normalizeMapNameKey(map.name)))
          map.name.trim(): map,
    };
  }

  Future<List<Grenade>> _loadScopedGrenades(
    Map<String, GameMap> scopedMaps,
  ) async {
    if (scopedMaps.isEmpty) return const [];
    final grenades = <Grenade>[];
    for (final map in scopedMaps.values) {
      await map.layers.load();
      for (final layer in map.layers) {
        await layer.grenades.load();
        grenades.addAll(layer.grenades);
      }
    }
    return grenades;
  }

  bool _isTrackedExistingMediaPath(String rawPath) {
    final path = rawPath.trim();
    if (path.isEmpty) return false;
    final extension = p.extension(path).toLowerCase();
    return trackedMediaExtensions.contains(extension) &&
        File(path).existsSync();
  }

  Future<Set<String>> _collectGrenadeFilesToZip(Grenade grenade) async {
    await grenade.steps.load();
    final files = <String>{};
    for (final step in grenade.steps) {
      await step.medias.load();
      for (final media in step.medias) {
        final path = media.localPath.trim();
        if (_isTrackedExistingMediaPath(path)) {
          files.add(path);
        }
      }
    }
    return files;
  }

  Future<Map<int, String>> _buildLayerNameById(
    Iterable<GameMap> maps,
  ) async {
    final result = <int, String>{};
    for (final map in maps) {
      await map.layers.load();
      for (final layer in map.layers) {
        result[layer.id] = layer.name;
      }
    }
    return result;
  }

  Future<Map<String, LanSyncManifestItem>> _buildGrenadeManifestItems(
    List<Grenade> grenades, {
    PackageArchiveNameAllocator? archiveNameAllocator,
  }) async {
    if (grenades.isEmpty) return const {};
    final syncBundle = await buildLanSyncBundle(
      grenades,
      archiveNameAllocator: archiveNameAllocator,
    );
    final grenadeByUid = <String, Grenade>{
      for (final grenade in grenades)
        if ((grenade.uniqueId ?? '').trim().isNotEmpty)
          grenade.uniqueId!.trim(): grenade,
    };
    final result = <String, LanSyncManifestItem>{};
    for (var i = 0; i < syncBundle.grenades.length; i++) {
      final rawData = Map<String, dynamic>.from(syncBundle.grenades[i]);
      final uniqueId = (rawData['uniqueId'] as String? ?? '').trim();
      final mapName = (rawData['mapName'] as String? ?? '').trim();
      if (uniqueId.isEmpty || mapName.isEmpty) continue;
      final grenade = grenadeByUid[uniqueId];
      if (grenade == null) continue;
      final filesToZip = await _collectGrenadeFilesToZip(grenade);
      final archiveNameBySourcePath = <String, String>{
        for (final filePath in filesToZip)
          if (syncBundle.archiveNameBySourcePath.containsKey(filePath))
            filePath: syncBundle.archiveNameBySourcePath[filePath]!,
      };
      result[uniqueId] = LanSyncManifestItem(
        key: uniqueId,
        mapName: mapName,
        digest: await buildLocalGrenadeDigest(grenade),
        updatedAtMs: grenade.updatedAt.millisecondsSinceEpoch,
        rawData: rawData,
        filesToZip: filesToZip,
        archiveNameBySourcePath: archiveNameBySourcePath,
      );
    }
    return result;
  }

  Future<Map<String, LanSyncManifestItem>> _buildTagManifestItems(
    Map<String, GameMap> scopedMaps,
  ) async {
    if (scopedMaps.isEmpty) return const {};
    final perMapItems = <String,
        ({
      String rawKey,
      String scopedKey,
      String mapName,
      String normalizedMapName,
      String digest,
      int updatedAtMs,
      Map<String, dynamic> payload,
    })>{};

    for (final map in scopedMaps.values) {
      final tags = await isar.tags.filter().mapIdEqualTo(map.id).findAll();
      final normalizedMapName = map.name.trim().toLowerCase();
      for (final tag in tags) {
        final tagUuid = tag.tagUuid.trim();
        if (tagUuid.isEmpty) continue;
        final payload = PackageTagData(
          tagUuid: tagUuid,
          mapName: map.name,
          name: tag.name,
          dimension: tag.dimension,
          colorValue: tag.colorValue,
          groupName: tag.groupName,
          isSystem: tag.isSystem,
          updatedAt: tag.updatedAt.millisecondsSinceEpoch,
        ).toJson();
        final scopedKey = scopedTagUuidKey(map.name, tagUuid);
        final updatedAtMs = tag.updatedAt.millisecondsSinceEpoch;
        final current = perMapItems[scopedKey];
        if (current == null || updatedAtMs >= current.updatedAtMs) {
          perMapItems[scopedKey] = (
            rawKey: tagUuid,
            scopedKey: scopedKey,
            mapName: map.name,
            normalizedMapName: normalizedMapName,
            digest: digestJsonValue(normalizePayloadForSyncDigest(payload)),
            updatedAtMs: updatedAtMs,
            payload: payload,
          );
        }
      }
    }

    final mapKeysByRawKey = <String, Set<String>>{};
    for (final item in perMapItems.values) {
      mapKeysByRawKey
          .putIfAbsent(item.rawKey, () => <String>{})
          .add(item.normalizedMapName);
    }

    final result = <String, LanSyncManifestItem>{};
    for (final item in perMapItems.values) {
      final hasCrossMapConflict =
          (mapKeysByRawKey[item.rawKey]?.length ?? 0) > 1;
      final manifestKey = hasCrossMapConflict ? item.scopedKey : item.rawKey;
      result[manifestKey] = LanSyncManifestItem(
        key: manifestKey,
        mapName: item.mapName,
        digest: item.digest,
        updatedAtMs: item.updatedAtMs,
        rawData: item.payload,
      );
    }
    return result;
  }

  Future<Map<String, LanSyncManifestItem>> _buildAreaManifestItems(
    Map<String, GameMap> scopedMaps,
  ) async {
    if (scopedMaps.isEmpty) return const {};
    final tagsById = <int, Tag>{};
    final layerNameById = await _buildLayerNameById(scopedMaps.values);
    final perMapItems = <String,
        ({
      String baseKey,
      String scopedKey,
      String mapName,
      String normalizedMapName,
      String digest,
      int updatedAtMs,
      Map<String, dynamic> payload,
    })>{};
    for (final map in scopedMaps.values) {
      final areas = await isar.mapAreas.filter().mapIdEqualTo(map.id).findAll();
      final normalizedMapName = map.name.trim().toLowerCase();
      for (final area in areas) {
        final tag = tagsById[area.tagId] ?? await isar.tags.get(area.tagId);
        if (tag == null) continue;
        tagsById[area.tagId] = tag;
        if (tag.dimension != TagDimension.area) continue;
        final tagUuid = tag.tagUuid.trim();
        if (tagUuid.isEmpty) continue;
        final layerName = area.layerId == null
            ? 'Default'
            : (layerNameById[area.layerId!] ?? 'Default');
        final payload = PackageAreaData(
          tagUuid: tagUuid,
          mapName: map.name,
          layerName: layerName,
          name: area.name,
          colorValue: area.colorValue,
          strokes: area.strokes,
          createdAt: area.createdAt.millisecondsSinceEpoch,
          updatedAt: area.updatedAt.millisecondsSinceEpoch,
        ).toJson();
        final baseKey =
            buildAreaTombstoneKey(tagUuid: tagUuid, layerName: layerName);
        final scopedKey = '$normalizedMapName|$baseKey';
        final current = perMapItems[scopedKey];
        final updatedAtMs = area.updatedAt.millisecondsSinceEpoch;
        if (current == null || updatedAtMs >= current.updatedAtMs) {
          perMapItems[scopedKey] = (
            baseKey: baseKey,
            scopedKey: scopedKey,
            mapName: map.name,
            normalizedMapName: normalizedMapName,
            digest: digestJsonValue(normalizePayloadForSyncDigest(payload)),
            updatedAtMs: updatedAtMs,
            payload: payload,
          );
        }
      }
    }

    final mapKeysByBaseKey = <String, Set<String>>{};
    for (final item in perMapItems.values) {
      mapKeysByBaseKey
          .putIfAbsent(item.baseKey, () => <String>{})
          .add(item.normalizedMapName);
    }

    final result = <String, LanSyncManifestItem>{};
    for (final item in perMapItems.values) {
      final hasCrossMapConflict =
          (mapKeysByBaseKey[item.baseKey]?.length ?? 0) > 1;
      final manifestKey = hasCrossMapConflict ? item.scopedKey : item.baseKey;
      result[manifestKey] = LanSyncManifestItem(
        key: manifestKey,
        mapName: item.mapName,
        digest: item.digest,
        updatedAtMs: item.updatedAtMs,
        rawData: item.payload,
      );
    }
    return result;
  }

  Future<Map<String, LanSyncManifestItem>> _buildMapManifestItems(
    Map<String, GameMap> scopedMaps, {
    PackageArchiveNameAllocator? archiveNameAllocator,
  }) async {
    if (scopedMaps.isEmpty) return const {};
    final allocator = archiveNameAllocator ?? PackageArchiveNameAllocator();
    final result = <String, LanSyncManifestItem>{};
    for (final map in scopedMaps.values) {
      if (isBuiltinAssetMap(map)) continue;
      final filesToZip = <String>{};
      final packageMap = await exportEngine.buildPackageMapData(
        map,
        filesToZip: filesToZip,
        archiveNameAllocator: allocator,
      );
      if (packageMap == null) continue;
      final mapName = packageMap.mapName.trim();
      if (mapName.isEmpty) continue;
      final payload = packageMap.toJson();
      final digestPayload =
          await _buildMapDigestPayload(map, packageMap.mapName);
      final archiveNameBySourcePath = <String, String>{
        for (final filePath in filesToZip)
          if (allocator.archiveNameBySourcePath.containsKey(filePath))
            filePath: allocator.archiveNameBySourcePath[filePath]!,
      };
      result[mapName] = LanSyncManifestItem(
        key: mapName,
        mapName: mapName,
        digest: digestJsonValue(normalizePayloadForSyncDigest(digestPayload)),
        updatedAtMs: 0,
        rawData: payload,
        filesToZip: filesToZip,
        archiveNameBySourcePath: archiveNameBySourcePath,
        meta: digestPayload,
      );
    }
    return result;
  }

  Future<Map<String, dynamic>> _buildMapDigestPayload(
    GameMap map,
    String mapName,
  ) async {
    await map.layers.load();
    final orderedLayers = map.layers.toList(growable: false)
      ..sort((a, b) {
        final orderCompare = a.sortOrder.compareTo(b.sortOrder);
        if (orderCompare != 0) return orderCompare;
        return a.name.compareTo(b.name);
      });
    final layerDigests = <Map<String, dynamic>>[];
    for (final layer in orderedLayers) {
      final layerName = layer.name.trim();
      if (layerName.isEmpty) continue;
      layerDigests.add({
        'name': layerName,
        'sortOrder': layer.sortOrder,
        'assetDigest': await _buildMapMediaDigestToken(layer.assetPath),
      });
    }
    return {
      'mapName': mapName,
      'backgroundDigest': await _buildMapMediaDigestToken(map.backgroundPath),
      'iconDigest': await _buildMapMediaDigestToken(map.iconPath),
      'layers': layerDigests,
    };
  }

  Future<String> _buildMapMediaDigestToken(String rawPath) async {
    final normalized = rawPath.trim();
    if (normalized.isEmpty) return '';
    if (isAssetPath(normalized)) return 'asset:$normalized';
    final hash = await sha256FileHex(normalized);
    if (hash.isNotEmpty) return 'sha256:$hash';
    final fileName = extractArchiveFileNameFromPackagePath(normalized);
    return fileName.isEmpty ? 'missing' : 'missing:$fileName';
  }

  Future<Map<String, LanSyncManifestItem>> _buildFavoriteFolderManifestItems(
    Map<String, GameMap> scopedMaps,
  ) async {
    if (scopedMaps.isEmpty) return const {};
    final result = <String, LanSyncManifestItem>{};
    for (final map in scopedMaps.values) {
      final folders =
          await isar.favoriteFolders.filter().mapIdEqualTo(map.id).findAll();
      for (final folder in folders) {
        final nameKey = folder.nameKey.trim().isEmpty
            ? normalizeFolderNameKey(folder.name)
            : normalizeFolderNameKey(folder.nameKey);
        if (nameKey.isEmpty) continue;
        final payload = PackageFavoriteFolderData(
          mapName: map.name,
          name: folder.name,
          nameKey: nameKey,
          sortOrder: folder.sortOrder,
          createdAt: folder.createdAt.millisecondsSinceEpoch,
          updatedAt: folder.updatedAt.millisecondsSinceEpoch,
        ).toJson();
        final key = buildFavoriteFolderTombstoneKey(
            mapName: map.name, nameKey: nameKey);
        result[key] = LanSyncManifestItem(
          key: key,
          mapName: map.name,
          digest: digestJsonValue(normalizePayloadForSyncDigest(payload)),
          updatedAtMs: folder.updatedAt.millisecondsSinceEpoch,
          rawData: payload,
        );
      }
    }
    return result;
  }

  Future<Map<String, LanSyncManifestItem>> _buildImpactGroupManifestItems(
    Map<String, GameMap> scopedMaps,
  ) async {
    if (scopedMaps.isEmpty) return const {};
    final layerNameById = await _buildLayerNameById(scopedMaps.values);
    final mapNameByLayerId = <int, String>{};
    for (final map in scopedMaps.values) {
      await map.layers.load();
      for (final layer in map.layers) {
        mapNameByLayerId[layer.id] = map.name;
      }
    }
    final result = <String, LanSyncManifestItem>{};
    for (final entry in mapNameByLayerId.entries) {
      final groups =
          await isar.impactGroups.filter().layerIdEqualTo(entry.key).findAll();
      final mapName = entry.value;
      final layerName = layerNameById[entry.key] ?? 'Default';
      for (final group in groups) {
        final payload = PackageImpactGroupData(
          mapName: mapName,
          layerName: layerName,
          name: group.name,
          type: group.type,
          impactXRatio: group.impactXRatio,
          impactYRatio: group.impactYRatio,
          createdAt: group.createdAt.millisecondsSinceEpoch,
          updatedAt: group.updatedAt.millisecondsSinceEpoch,
        ).toJson();
        final key = buildImpactGroupTombstoneKey(
          mapName: mapName,
          layerName: layerName,
          type: group.type,
          name: group.name,
          impactXRatio: group.impactXRatio,
          impactYRatio: group.impactYRatio,
        );
        result[key] = LanSyncManifestItem(
          key: key,
          mapName: mapName,
          digest: digestJsonValue(normalizePayloadForSyncDigest(payload)),
          updatedAtMs: group.updatedAt.millisecondsSinceEpoch,
          rawData: payload,
        );
      }
    }
    return result;
  }

  Future<LanSyncManifestBundle> buildLanSyncManifest({
    required Set<String> mapKeys,
  }) async {
    final scopedMaps = await _resolveScopeMaps(mapKeys);
    if (scopedMaps.isEmpty) {
      return const LanSyncManifestBundle();
    }
    final archiveNameAllocator = PackageArchiveNameAllocator();
    final grenades = await _loadScopedGrenades(scopedMaps);
    final grenadeItems = await _buildGrenadeManifestItems(
      grenades,
      archiveNameAllocator: archiveNameAllocator,
    );
    final tagItems = await _buildTagManifestItems(scopedMaps);
    final areaItems = await _buildAreaManifestItems(scopedMaps);
    final mapItems = await _buildMapManifestItems(
      scopedMaps,
      archiveNameAllocator: archiveNameAllocator,
    );
    final favoriteFolderItems =
        await _buildFavoriteFolderManifestItems(scopedMaps);
    final impactGroupItems = await _buildImpactGroupManifestItems(scopedMaps);
    return LanSyncManifestBundle(
      grenades: grenadeItems,
      tags: tagItems,
      areas: areaItems,
      maps: mapItems,
      favoriteFolders: favoriteFolderItems,
      impactGroups: impactGroupItems,
    );
  }

  Future<List<Grenade>> _resolveExportGrenades({
    required int scopeType,
    Grenade? singleGrenade,
    GameMap? singleMap,
    List<Grenade>? explicitGrenades,
  }) async {
    if (explicitGrenades != null) return explicitGrenades;

    final grenades = <Grenade>[];
    if (scopeType == 0 && singleGrenade != null) {
      grenades.add(singleGrenade);
    } else if (scopeType == 1 && singleMap != null) {
      singleMap.layers.loadSync();
      for (final layer in singleMap.layers) {
        layer.grenades.loadSync();
        grenades.addAll(layer.grenades);
      }
    } else {
      grenades.addAll(isar.grenades.where().findAllSync());
    }
    return grenades;
  }

  Future<LanSyncExportBundle> buildLanSyncBundle(
    List<Grenade> grenades, {
    List<PackageGrenadeTombstoneData> grenadeTombstones = const [],
    List<PackageEntityTombstoneData> entityTombstones = const [],
    PackageArchiveNameAllocator? archiveNameAllocator,
    bool restrictMetadataToGrenades = false,
  }) async {
    final liveGrenades = <Grenade>[];
    for (final raw in grenades) {
      if (raw.id == Isar.autoIncrement) continue;
      final fresh = await isar.grenades.get(raw.id);
      if (fresh == null) continue;
      await fresh.layer.load();
      final layer = fresh.layer.value;
      if (layer == null) continue;
      await layer.map.load();
      if (layer.map.value == null) continue;
      liveGrenades.add(fresh);
    }
    final base = await exportEngine.buildExportBundle(
      liveGrenades,
      archiveNameAllocator: archiveNameAllocator,
    );
    final grenadeItems = base.grenades
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
    final alignedGrenades = <Grenade>[];
    if (grenadeItems.length == liveGrenades.length) {
      alignedGrenades.addAll(liveGrenades);
    } else {
      final liveByUid = <String, Grenade>{
        for (final g in liveGrenades)
          if ((g.uniqueId ?? '').trim().isNotEmpty) g.uniqueId!.trim(): g,
      };
      final keptItems = <Map<String, dynamic>>[];
      for (final item in grenadeItems) {
        final uid = (item['uniqueId'] as String? ?? '').trim();
        final matched = uid.isEmpty ? null : liveByUid[uid];
        if (matched != null) {
          alignedGrenades.add(matched);
          keptItems.add(item);
        }
      }
      grenadeItems
        ..clear()
        ..addAll(keptItems);
    }

    final usedFolderIds = <int>{};
    final usedImpactGroupIds = <int>{};

    for (var i = 0; i < alignedGrenades.length; i++) {
      final g = alignedGrenades[i];
      final item = grenadeItems[i];

      item['isFavorite'] = g.isFavorite;
      item['favoriteFolderRef'] = null;
      item['impactGroupRef'] = null;

      if (g.isFavorite && g.favoriteFolderId != null) {
        usedFolderIds.add(g.favoriteFolderId!);
      }
      if (g.impactGroupId != null) {
        usedImpactGroupIds.add(g.impactGroupId!);
      }
    }

    final folderBundle =
        await exportEngine.buildFavoriteFoldersAndRefs(usedFolderIds);
    final groupBundle =
        await exportEngine.buildImpactGroupsAndRefs(usedImpactGroupIds);

    exportEngine.applyFolderAndGroupRefsToGrenades(
      alignedGrenades,
      grenadeItems,
      folderBundle.refById,
      groupBundle.refById,
    );

    var tags = base.tags;
    var areas = base.areas;
    if (restrictMetadataToGrenades) {
      final referencedScopedTagKeys = <String>{};
      for (final item in grenadeItems) {
        final mapName = readJsonString(item['mapName']).trim();
        if (mapName.isEmpty) continue;
        for (final tagUuid in readTagUuids(item)) {
          referencedScopedTagKeys.add(scopedTagUuidKey(mapName, tagUuid));
        }
      }
      tags = base.tags.where((tag) {
        final mapName = readJsonString(tag['mapName']).trim();
        final tagUuid = readTrimmedJsonString(tag['tagUuid']);
        if (mapName.isEmpty || tagUuid.isEmpty) return false;
        return referencedScopedTagKeys
            .contains(scopedTagUuidKey(mapName, tagUuid));
      }).toList(growable: false);
      areas = base.areas.where((area) {
        final mapName = readJsonString(area['mapName']).trim();
        final tagUuid = readTrimmedJsonString(area['tagUuid']);
        if (mapName.isEmpty || tagUuid.isEmpty) return false;
        return referencedScopedTagKeys
            .contains(scopedTagUuidKey(mapName, tagUuid));
      }).toList(growable: false);
    }

    return LanSyncExportBundle(
      grenades: grenadeItems,
      tags: tags,
      areas: areas,
      maps: base.maps,
      favoriteFolders: folderBundle.payloads,
      impactGroups: groupBundle.payloads,
      grenadeTombstones:
          grenadeTombstones.map((e) => e.toJson()).toList(growable: false),
      entityTombstones:
          entityTombstones.map((e) => e.toJson()).toList(growable: false),
      filesToZip: base.filesToZip,
      archiveNameBySourcePath: base.archiveNameBySourcePath,
    );
  }

  // 构建局域网同步专用包（schemaVersion=7），与普通导出流隔离
  Future<String> buildLanSyncPackageToTemp({
    required int scopeType,
    Grenade? singleGrenade,
    GameMap? singleMap,
    List<Grenade>? explicitGrenades,
    List<Map<String, dynamic>> explicitGrenadePayloads = const [],
    List<Map<String, dynamic>> explicitTagPayloads = const [],
    List<Map<String, dynamic>> explicitAreaPayloads = const [],
    List<Map<String, dynamic>> explicitMapPayloads = const [],
    List<Map<String, dynamic>> explicitFavoriteFolderPayloads = const [],
    List<Map<String, dynamic>> explicitImpactGroupPayloads = const [],
    Set<String> explicitFilesToZip = const <String>{},
    Map<String, String> explicitArchiveNameBySourcePath = const {},
    List<PackageGrenadeTombstoneData> grenadeTombstones = const [],
    List<PackageEntityTombstoneData> entityTombstones = const [],
  }) async {
    final hasExplicitPayloads = explicitGrenadePayloads.isNotEmpty ||
        explicitTagPayloads.isNotEmpty ||
        explicitAreaPayloads.isNotEmpty ||
        explicitMapPayloads.isNotEmpty ||
        explicitFavoriteFolderPayloads.isNotEmpty ||
        explicitImpactGroupPayloads.isNotEmpty ||
        grenadeTombstones.isNotEmpty ||
        entityTombstones.isNotEmpty;
    final List<Grenade> grenades = hasExplicitPayloads
        ? const []
        : await _resolveExportGrenades(
            scopeType: scopeType,
            singleGrenade: singleGrenade,
            singleMap: singleMap,
            explicitGrenades: explicitGrenades,
          );
    if (!hasExplicitPayloads &&
        grenades.isEmpty &&
        grenadeTombstones.isEmpty &&
        entityTombstones.isEmpty) {
      throw StateError('没有可同步的道具');
    }

    final syncBundle = hasExplicitPayloads
        ? LanSyncExportBundle(
            grenades: explicitGrenadePayloads,
            tags: explicitTagPayloads,
            areas: explicitAreaPayloads,
            maps: explicitMapPayloads,
            favoriteFolders: explicitFavoriteFolderPayloads,
            impactGroups: explicitImpactGroupPayloads,
            grenadeTombstones: grenadeTombstones
                .map((e) => e.toJson())
                .toList(growable: false),
            entityTombstones:
                entityTombstones.map((e) => e.toJson()).toList(growable: false),
            filesToZip: explicitFilesToZip,
            archiveNameBySourcePath: explicitArchiveNameBySourcePath,
          )
        : await buildLanSyncBundle(
            grenades,
            grenadeTombstones: grenadeTombstones,
            entityTombstones: entityTombstones,
            restrictMetadataToGrenades:
                scopeType == 0 || explicitGrenades != null,
          );
    if (syncBundle.grenades.isEmpty &&
        syncBundle.tags.isEmpty &&
        syncBundle.areas.isEmpty &&
        syncBundle.maps.isEmpty &&
        syncBundle.favoriteFolders.isEmpty &&
        syncBundle.impactGroups.isEmpty &&
        grenadeTombstones.isEmpty &&
        entityTombstones.isEmpty) {
      throw StateError('当前范围没有可同步的增量变更');
    }
    final tempDir = await getTemporaryDirectory();
    final tempToken =
        '${DateTime.now().microsecondsSinceEpoch}_${++_lanTempSeq}';
    final exportDirPath =
        p.join(tempDir.path, 'lan_sync_export_temp_$tempToken');
    final zipPath = p.join(tempDir.path, 'lan_sync_data_$tempToken.cs2pkg');

    try {
      await compute(
        packageFilesInIsolate,
        PackageParams(
          exportDirPath: exportDirPath,
          zipPath: zipPath,
          jsonData: jsonEncode(syncBundle.toJson()),
          filesToCopy: syncBundle.filesToZip.toList(),
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
          archiveNameBySourcePath: syncBundle.archiveNameBySourcePath,
        ),
      );
      return zipPath;
    } catch (_) {
      final zipFile = File(zipPath);
      try {
        if (await zipFile.exists()) {
          await zipFile.delete();
        }
      } catch (_) {}
      rethrow;
    } finally {
      await cleanupPackageExportDir(exportDirPath);
    }
  }

  Future<List<Grenade>> loadGrenadesByUniqueIds(
    Iterable<String> uniqueIds,
  ) async {
    final normalized =
        uniqueIds.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    if (normalized.isEmpty) return const [];
    final all = await isar.grenades.where().findAll();
    return all
        .where((g) => normalized.contains((g.uniqueId ?? '').trim()))
        .toList(growable: false);
  }

  Future<Map<String, GrenadePreviewItem>>
      loadLocalGrenadePreviewItemsByUniqueIds(
    Iterable<String> uniqueIds,
  ) async {
    final normalized =
        uniqueIds.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    if (normalized.isEmpty) return const {};

    final all = await isar.grenades.where().findAll();
    final matched = all
        .where((g) => normalized.contains((g.uniqueId ?? '').trim()))
        .toList(growable: false);
    if (matched.isEmpty) return const {};

    final result = <String, GrenadePreviewItem>{};
    for (final grenade in matched) {
      final uniqueId = (grenade.uniqueId ?? '').trim();
      if (uniqueId.isEmpty) continue;

      await grenade.layer.load();
      final layer = grenade.layer.value;
      await layer?.map.load();
      final map = layer?.map.value;
      await grenade.steps.load();
      final orderedSteps = grenade.steps.toList(growable: false)
        ..sort((a, b) {
          final indexCompare = a.stepIndex.compareTo(b.stepIndex);
          return indexCompare != 0 ? indexCompare : a.id.compareTo(b.id);
        });

      final stepsData = <Map<String, dynamic>>[];
      for (final step in orderedSteps) {
        await step.medias.load();
        final orderedMedias = step.medias.toList(growable: false)
          ..sort((a, b) {
            final orderCompare = a.sortOrder.compareTo(b.sortOrder);
            return orderCompare != 0 ? orderCompare : a.id.compareTo(b.id);
          });
        final mediaData = <Map<String, dynamic>>[];
        for (final media in orderedMedias) {
          mediaData.add({
            'path': media.localPath,
            'type': media.type,
            'sortOrder': media.sortOrder,
          });
        }
        stepsData.add({
          'title': step.title,
          'description': step.description,
          'index': step.stepIndex,
          'medias': mediaData,
        });
      }

      final rawData = <String, dynamic>{
        'uniqueId': uniqueId,
        'mapName': map?.name ?? '',
        'layerName': layer?.name ?? '',
        'title': grenade.title,
        'type': grenade.type,
        'team': grenade.team,
        'author': grenade.author,
        'sourceUrl': grenade.sourceUrl,
        'sourceNote': grenade.sourceNote,
        'description': grenade.description,
        'hasLocalEdits': grenade.hasLocalEdits,
        'x': grenade.xRatio,
        'y': grenade.yRatio,
        'impactX': grenade.impactXRatio,
        'impactY': grenade.impactYRatio,
        'impactAreaStrokes': grenade.impactAreaStrokes,
        'steps': stepsData,
        'createdAt': grenade.createdAt.millisecondsSinceEpoch,
        'updatedAt': grenade.updatedAt.millisecondsSinceEpoch,
      };

      result[uniqueId] = GrenadePreviewItem(
        rawData: rawData,
        uniqueId: uniqueId,
        title: grenade.title,
        type: grenade.type,
        mapName: map?.name ?? '',
        layerName: layer?.name ?? '',
        author: grenade.author,
        status: ImportStatus.skip,
        updatedAt: grenade.updatedAt,
      );
    }

    return result;
  }

  Future<Map<String, Map<String, String>>> buildGrenadeDigestByMap({
    required Set<String> mapKeys,
  }) async {
    final requestedKeyByNorm = <String, String>{};
    for (final raw in mapKeys) {
      final trimmed = raw.trim();
      final norm = normalizeMapNameKey(trimmed);
      if (norm.isNotEmpty) {
        requestedKeyByNorm.putIfAbsent(norm, () => trimmed);
      }
    }
    if (requestedKeyByNorm.isEmpty) return const {};

    final result = <String, Map<String, String>>{
      for (final mapKey in requestedKeyByNorm.values)
        mapKey: <String, String>{},
    };

    final allMaps = await isar.gameMaps.where().findAll();
    final scopedGrenades = <Grenade>[];
    for (final map in allMaps) {
      if (!requestedKeyByNorm.containsKey(normalizeMapNameKey(map.name))) {
        continue;
      }
      await map.layers.load();
      for (final layer in map.layers) {
        await layer.grenades.load();
        scopedGrenades.addAll(layer.grenades);
      }
    }
    if (scopedGrenades.isEmpty) return result;

    final exportBundle = await exportEngine.buildExportBundle(scopedGrenades);
    for (final raw in exportBundle.grenades) {
      final item = Map<String, dynamic>.from(raw);
      final mapName = (item['mapName'] as String? ?? '').trim();
      final requestedKey = requestedKeyByNorm[normalizeMapNameKey(mapName)];
      if (requestedKey == null) continue;
      final uniqueId = (item['uniqueId'] as String? ?? '').trim();
      if (uniqueId.isEmpty) continue;
      result.putIfAbsent(requestedKey, () => <String, String>{});
      result[requestedKey]![uniqueId] = digestJsonValue(item);
    }

    return result;
  }

  Future<String> buildLocalGrenadeDigest(
    Grenade grenade, {
    bool includeLanSyncRefs = true,
    bool? includeIsFavorite,
    bool? includeFavoriteFolderRef,
    bool? includeImpactGroupRef,
    bool ignoreFavoriteFields = false,
  }) async {
    final bundle = await buildLanSyncBundle([grenade]);
    if (bundle.grenades.isEmpty) return '';
    final raw = bundle.grenades.first;
    final normalized = normalizeGrenadePayloadForSync(raw);
    final keepIsFavorite =
        !ignoreFavoriteFields && (includeIsFavorite ?? includeLanSyncRefs);
    final keepFavoriteFolderRef = !ignoreFavoriteFields &&
        (includeFavoriteFolderRef ?? includeLanSyncRefs);
    final keepImpactGroupRef = includeImpactGroupRef ?? includeLanSyncRefs;
    if (!keepIsFavorite) {
      normalized.remove('isFavorite');
    }
    if (!keepFavoriteFolderRef) {
      normalized.remove('favoriteFolderRef');
    }
    if (!keepImpactGroupRef) {
      normalized.remove('impactGroupRef');
    }
    await grenade.steps.load();
    final localSteps = grenade.steps.toList(growable: false)
      ..sort((a, b) {
        final indexCompare = a.stepIndex.compareTo(b.stepIndex);
        return indexCompare != 0 ? indexCompare : a.id.compareTo(b.id);
      });
    final sharedSteps = ((normalized['steps'] as List?) ?? const [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList(growable: false);
    for (var i = 0; i < sharedSteps.length; i++) {
      final medias =
          ((sharedSteps[i]['medias'] as List?) ?? const []).cast<dynamic>();
      if (i >= localSteps.length) continue;
      final localStep = localSteps[i];
      await localStep.medias.load();
      final localMedias = localStep.medias
          .where((m) => _isTrackedExistingMediaPath(m.localPath))
          .toList(growable: false)
        ..sort((a, b) {
          final orderCompare = a.sortOrder.compareTo(b.sortOrder);
          return orderCompare != 0 ? orderCompare : a.id.compareTo(b.id);
        });
      final normalizedMedias = <Map<String, dynamic>>[];
      for (var j = 0; j < medias.length; j++) {
        final mediaMap = Map<String, dynamic>.from(medias[j] as Map);
        final mediaHash = j < localMedias.length
            ? await sha256FileHex(localMedias[j].localPath)
            : '';
        normalizedMedias.add({
          'type': mediaMap['type'],
          'sortOrder': readJsonInt(mediaMap['sortOrder'], fallback: j),
          'contentHash': mediaHash,
        });
      }
      sharedSteps[i]['medias'] = normalizedMedias;
    }
    normalized['steps'] = sharedSteps;
    return digestJsonValue(normalized);
  }

  Future<bool> shouldImportGrenadeOverLocal(
    Grenade local,
    Map<String, dynamic> shared,
    Map<String, String> packageFileHashes, {
    Set<String>? availableArchiveFiles,
    ImportPackageMode mode = ImportPackageMode.normal,
  }) async {
    final sharedUpdatedAtMs = readJsonInt(shared['updatedAt']);
    final localUpdatedAtMs = local.updatedAt.millisecondsSinceEpoch;
    if (sharedUpdatedAtMs > localUpdatedAtMs) return true;
    if (sharedUpdatedAtMs < localUpdatedAtMs) return false;
    final ignoreFavoriteFields =
        mode == ImportPackageMode.normal && shared['isFavorite'] != true;
    final localDigest = await buildLocalGrenadeDigest(
      local,
      includeIsFavorite: shared.containsKey('isFavorite'),
      includeFavoriteFolderRef: shared.containsKey('favoriteFolderRef'),
      includeImpactGroupRef: shared.containsKey('impactGroupRef'),
      ignoreFavoriteFields: ignoreFavoriteFields,
    );
    final sharedDigest = buildSharedGrenadeDigest(
      shared,
      packageFileHashes,
      availableArchiveFiles: availableArchiveFiles,
      ignoreFavoriteFields: ignoreFavoriteFields,
    );
    return localDigest != sharedDigest;
  }
}
