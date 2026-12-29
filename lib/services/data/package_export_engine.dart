import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';
import 'package:uuid/uuid.dart';

import '../../models.dart';
import '../../models/grenade_tag.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../../utils/dialog_route_guards.dart';
import '../../utils/isar_lifecycle_guards.dart';
import '../impact_group_helper.dart';
import 'data_package_models.dart';
import 'package_archive_codec.dart';
import 'package_sync_helpers.dart';

enum _MobileExportAction { share, saveToFolder }

class PackageExportEngine {
  final Isar isar;

  PackageExportEngine(this.isar);

  Future<int> _ensureExportTagUuidsForTags(Iterable<Tag> tags) async {
    final toFix = <Tag>[];
    final occupied = <String>{
      for (final tag in tags)
        if (tag.tagUuid.trim().isNotEmpty) tag.tagUuid.trim(),
    };
    const uuid = Uuid();
    for (final tag in tags) {
      if (tag.tagUuid.trim().isNotEmpty) continue;
      String value;
      do {
        value = uuid.v4();
      } while (!occupied.add(value));
      tag.tagUuid = value;
      toFix.add(tag);
    }
    if (toFix.isEmpty) return 0;
    await isar.writeTxn(() async {
      await isar.tags.putAll(toFix);
    });
    return toFix.length;
  }

  Future<PackageMapData?> buildPackageMapData(
    GameMap map, {
    Set<String>? filesToZip,
    PackageArchiveNameAllocator? archiveNameAllocator,
  }) async {
    final mapName = map.name.trim();
    if (mapName.isEmpty) return null;
    await map.layers.load();
    final layers = map.layers.toList(growable: false)
      ..sort((a, b) =>
          compareLayerOrderAndName(a.sortOrder, a.name, b.sortOrder, b.name));
    final allocator = archiveNameAllocator ?? PackageArchiveNameAllocator();
    String resolveMapExportPath(String rawPath) {
      final trimmed = rawPath.trim();
      if (trimmed.isEmpty || isAssetPath(trimmed)) return trimmed;
      if (filesToZip != null) {
        addMapFileToZipIfNeeded(trimmed, filesToZip);
      }
      return allocator.allocate(trimmed);
    }

    final layerPayloads = <PackageMapLayerData>[];
    for (final layer in layers) {
      final layerName = layer.name.trim();
      if (layerName.isEmpty) continue;
      layerPayloads.add(PackageMapLayerData(
        name: layerName,
        assetPath: resolveMapExportPath(layer.assetPath),
        sortOrder: layer.sortOrder,
      ));
    }

    return PackageMapData(
      mapName: mapName,
      backgroundPath: resolveMapExportPath(map.backgroundPath),
      iconPath: resolveMapExportPath(map.iconPath),
      layers: layerPayloads,
    );
  }

  Future<
      ({
        List<Map<String, dynamic>> payloads,
        Map<int, Map<String, dynamic>> refById,
      })> buildFavoriteFoldersAndRefs(
    Iterable<int> folderIds, {
    Map<int, GameMap>? mapCache,
  }) async {
    final mapById = mapCache ?? <int, GameMap>{};
    final payloads = <Map<String, dynamic>>[];
    final refById = <int, Map<String, dynamic>>{};

    for (final folderId in folderIds) {
      final folder = await isar.favoriteFolders.get(folderId);
      if (folder == null) continue;
      final map =
          mapById[folder.mapId] ?? await isar.gameMaps.get(folder.mapId);
      if (map == null) continue;
      mapById[folder.mapId] = map;
      final nameKey = effectiveFolderNameKey(folder.name, folder.nameKey);
      payloads.add(
        PackageFavoriteFolderData.fromEntity(
          folder,
          mapName: map.name,
          nameKey: nameKey,
        ).toJson(),
      );
      refById[folder.id] = {
        'mapName': map.name,
        'nameKey': nameKey,
      };
    }

    return (payloads: payloads, refById: refById);
  }

  Future<
      ({
        List<Map<String, dynamic>> payloads,
        Map<int, Map<String, dynamic>> refById,
      })> buildImpactGroupsAndRefs(Iterable<int> groupIds) async {
    final payloads = <Map<String, dynamic>>[];
    final refById = <int, Map<String, dynamic>>{};
    final seenSemanticKeys = <String>{};
    final scopeByLayerId = <int, ({String mapName, String layerName})?>{};

    for (final groupId in groupIds) {
      final group = await isar.impactGroups.get(groupId);
      if (group == null) continue;
      final scope = scopeByLayerId.containsKey(group.layerId)
          ? scopeByLayerId[group.layerId]
          : (scopeByLayerId[group.layerId] =
              await loadImpactGroupLayerScope(isar, group.layerId));
      if (scope == null) continue;
      final payload = PackageImpactGroupData.fromEntity(
        group,
        mapName: scope.mapName,
        layerName: scope.layerName,
      );
      final semanticKey = impactGroupSemanticKey(
        mapName: payload.mapName,
        layerName: payload.layerName,
        type: payload.type,
        name: payload.name,
        impactXRatio: payload.impactXRatio,
        impactYRatio: payload.impactYRatio,
      );
      if (seenSemanticKeys.add(semanticKey)) {
        payloads.add(payload.toJson());
      }
      refById[group.id] = {
        'mapName': payload.mapName,
        'layerName': payload.layerName,
        'name': payload.name,
        'type': payload.type,
        'impactXRatio': payload.impactXRatio,
        'impactYRatio': payload.impactYRatio,
      };
    }

    return (payloads: payloads, refById: refById);
  }

  void applyFolderAndGroupRefsToGrenades(
    List<Grenade> grenades,
    List<Map<String, dynamic>> exportList,
    Map<int, Map<String, dynamic>> folderRefById,
    Map<int, Map<String, dynamic>> impactGroupRefById,
  ) {
    for (var i = 0; i < exportList.length; i++) {
      final item = exportList[i];
      final grenade = grenades[i];
      if (grenade.isFavorite && grenade.favoriteFolderId != null) {
        item['favoriteFolderRef'] = folderRefById[grenade.favoriteFolderId!];
      }
      if (grenade.impactGroupId != null) {
        item['impactGroupRef'] = impactGroupRefById[grenade.impactGroupId!];
      }
    }
  }

  Future<ExportBundle> buildExportBundle(
    List<Grenade> grenades, {
    PackageArchiveNameAllocator? archiveNameAllocator,
    bool includeAllMapFoldersAndGroups = true,
  }) async {
    final liveGrenades = <Grenade>[];
    final mapById = <int, GameMap>{};
    for (final raw in grenades) {
      if (raw.id == Isar.autoIncrement) continue;
      final fresh = isar.grenades.getSync(raw.id);
      if (fresh == null) continue;
      final scope = loadGrenadeLayerAndMapSync(fresh, isar);
      if (scope.layer == null || scope.map == null) continue;
      mapById[scope.map!.id] = scope.map!;
      liveGrenades.add(fresh);
    }

    final exportList = <Map<String, dynamic>>[];
    final filesToZip = <String>{};
    final allocator = archiveNameAllocator ?? PackageArchiveNameAllocator();
    final usedFolderIds = <int>{};
    final usedImpactGroupIds = <int>{};

    for (final g in liveGrenades) {
      g.steps.loadSync();
      final orderedSteps = g.steps.toList(growable: false)
        ..sort(compareGrenadeSteps);

      final stepsData = <Map<String, dynamic>>[];
      for (final s in orderedSteps) {
        s.medias.loadSync();
        final orderedMedias = s.medias.toList(growable: false)
          ..sort(compareStepMedias);
        final mediaData = <Map<String, dynamic>>[];
        for (final m in orderedMedias) {
          final localPath = m.localPath.trim();
          if (!isTrackedExistingMediaPath(localPath)) continue;
          final archivePath = isAssetPath(localPath)
              ? localPath
              : allocator.allocate(localPath);
          mediaData.add({
            'path': archivePath,
            'type': m.type,
            'sortOrder': m.sortOrder,
          });
          filesToZip.add(localPath);
        }
        stepsData.add({
          'title': s.title,
          'description': s.description,
          'index': s.stepIndex,
          'medias': mediaData,
        });
      }

      if (g.isFavorite && g.favoriteFolderId != null) {
        usedFolderIds.add(g.favoriteFolderId!);
      }
      if (g.impactGroupId != null) {
        usedImpactGroupIds.add(g.impactGroupId!);
      }

      exportList.add({
        'uniqueId': g.uniqueId,
        'mapName': g.layer.value?.map.value?.name ?? 'Unknown',
        'layerName': g.layer.value?.name ?? 'Default',
        'title': g.title,
        'type': g.type,
        'team': g.team,
        'author': g.author,
        'sourceUrl': g.sourceUrl,
        'sourceNote': g.sourceNote,
        'description': g.description,
        'x': g.xRatio,
        'y': g.yRatio,
        'impactX': g.impactXRatio,
        'impactY': g.impactYRatio,
        'impactAreaStrokes': g.impactAreaStrokes,
        'tagUuids': <String>[],
        'isFavorite': g.isFavorite,
        'favoriteFolderRef': null,
        'impactGroupRef': null,
        'steps': stepsData,
        'createdAt': g.createdAt.millisecondsSinceEpoch,
        'updatedAt': g.updatedAt.millisecondsSinceEpoch,
      });
    }

    final loadedTags = <Tag>[];
    for (final map in mapById.values) {
      loadedTags.addAll(
        await isar.tags.filter().mapIdEqualTo(map.id).findAll(),
      );
    }
    await _ensureExportTagUuidsForTags(loadedTags);
    final tagById = <int, Tag>{for (final tag in loadedTags) tag.id: tag};

    final grenadeTagIdsByGrenadeId = <int, Set<int>>{};
    for (final g in liveGrenades) {
      final grenadeTags =
          await isar.grenadeTags.filter().grenadeIdEqualTo(g.id).findAll();
      grenadeTagIdsByGrenadeId[g.id] =
          grenadeTags.map((gt) => gt.tagId).toSet();
    }

    for (var i = 0; i < exportList.length; i++) {
      final item = exportList[i];
      final grenade = liveGrenades[i];
      final tagIds = grenadeTagIdsByGrenadeId[grenade.id] ?? const <int>{};
      final uuids = <String>[];
      for (final tagId in tagIds) {
        final tag = tagById[tagId];
        if (tag == null || tag.tagUuid.trim().isEmpty) continue;
        uuids.add(tag.tagUuid.trim());
      }
      final tagUuids = uuids.toSet().toList(growable: false)..sort();
      item['tagUuids'] = tagUuids;
    }

    final tagsData = <Map<String, dynamic>>[];
    final usedTagUuids = <String>{};
    for (final tag in tagById.values) {
      final uuid = tag.tagUuid.trim();
      final mapUuidKey = '${tag.mapId}|$uuid';
      if (uuid.isEmpty || !usedTagUuids.add(mapUuidKey)) continue;
      final mapName = mapById[tag.mapId]?.name ?? '';
      tagsData.add(
        PackageTagData.fromEntity(
          tag,
          mapName: mapName,
          tagUuid: uuid,
        ).toJson(),
      );
    }

    final areasData = <Map<String, dynamic>>[];
    if (mapById.isNotEmpty) {
      final mapLayerNameById = <int, String>{};
      for (final map in mapById.values) {
        await map.layers.load();
        for (final layer in map.layers) {
          mapLayerNameById[layer.id] = layer.name;
        }
      }

      for (final map in mapById.values) {
        final areas =
            await isar.mapAreas.filter().mapIdEqualTo(map.id).findAll();
        for (final area in areas) {
          final tag = tagById[area.tagId];
          if (tag == null || tag.dimension != TagDimension.area) continue;
          final tagUuid = tag.tagUuid.trim();
          if (tagUuid.isEmpty) continue;
          final layerName = area.layerId == null
              ? 'Default'
              : (mapLayerNameById[area.layerId!] ?? 'Default');
          areasData.add(
            PackageAreaData.fromEntity(
              area,
              tagUuid: tagUuid,
              mapName: map.name,
              layerName: layerName,
            ).toJson(),
          );
        }
      }
    }

    final mapsData = <Map<String, dynamic>>[];
    final orderedMaps = mapById.values.toList(growable: false)
      ..sort((a, b) => a.name.compareTo(b.name));
    for (final map in orderedMaps) {
      if (isBuiltinAssetMap(map)) continue;
      final payload = await buildPackageMapData(
        map,
        filesToZip: filesToZip,
        archiveNameAllocator: allocator,
      );
      if (payload == null) continue;
      mapsData.add(payload.toJson());
    }

    final neededFolderIds = <int>{...usedFolderIds};
    if (includeAllMapFoldersAndGroups) {
      for (final map in mapById.values) {
        final folders =
            await isar.favoriteFolders.filter().mapIdEqualTo(map.id).findAll();
        for (final folder in folders) {
          neededFolderIds.add(folder.id);
        }
      }
    }
    final folderBundle =
        await buildFavoriteFoldersAndRefs(neededFolderIds, mapCache: mapById);

    final neededImpactGroupIds = <int>{...usedImpactGroupIds};
    if (includeAllMapFoldersAndGroups) {
      for (final map in mapById.values) {
        await map.layers.load();
        for (final layer in map.layers) {
          final groups = await isar.impactGroups
              .filter()
              .layerIdEqualTo(layer.id)
              .findAll();
          for (final group in groups) {
            neededImpactGroupIds.add(group.id);
          }
        }
      }
    }
    final groupBundle = await buildImpactGroupsAndRefs(neededImpactGroupIds);

    applyFolderAndGroupRefsToGrenades(
      liveGrenades,
      exportList,
      folderBundle.refById,
      groupBundle.refById,
    );

    return ExportBundle(
      grenades: exportList,
      tags: tagsData,
      areas: areasData,
      maps: mapsData,
      favoriteFolders: folderBundle.payloads,
      impactGroups: groupBundle.payloads,
      filesToZip: filesToZip,
      archiveNameBySourcePath: allocator.archiveNameBySourcePath,
    );
  }

  Future<ExportPackageEstimate> estimateExportPackage(
    List<Grenade> grenades,
  ) async {
    if (grenades.isEmpty) {
      return const ExportPackageEstimate(
        grenadeCount: 0,
        mediaFileCount: 0,
        mediaBytes: 0,
        dataJsonBytes: 0,
        manifestJsonBytes: 0,
        estimatedPackageBytes: 0,
      );
    }
    final exportBundle = await buildExportBundle(grenades);
    return estimateExportPackageFromBundle(
      exportBundle,
      grenadeCount: exportBundle.grenades.length,
      schemaVersion: exportSchemaVersion,
      packageType: packageTypeExport,
    );
  }

  Future<ExportPackageEstimate> estimateExportPackageFromBundle(
    ExportBundle exportBundle, {
    required int grenadeCount,
    required int schemaVersion,
    required String packageType,
  }) async {
    final dataJson = jsonEncode(exportBundle.toJson());
    final dataJsonBytes = utf8.encode(dataJson).length;
    final manifestFiles = <Map<String, dynamic>>[
      {
        'path': packageDataFileName,
        'kind': 'data',
        'sizeBytes': dataJsonBytes,
        'sha256': placeholderSha256Hex,
      },
    ];

    int mediaBytes = 0;
    int mediaFileCount = 0;
    final addedNamesLower = <String>{
      packageDataFileName.toLowerCase(),
      packageManifestFileName.toLowerCase(),
    };
    for (final filePath in exportBundle.filesToZip) {
      final file = File(filePath);
      if (!await file.exists()) continue;
      final fileName = (exportBundle.archiveNameBySourcePath[filePath] ??
              p.basename(filePath))
          .trim();
      if (fileName.isEmpty || !addedNamesLower.add(fileName.toLowerCase())) {
        continue;
      }
      final sizeBytes = await file.length();
      mediaBytes += sizeBytes;
      mediaFileCount++;
      manifestFiles.add({
        'path': fileName,
        'kind': 'media',
        'sizeBytes': sizeBytes,
        'sha256': placeholderSha256Hex,
      });
    }

    final manifest = PackageManifestData(
      manifestVersion: packageManifestVersion,
      schemaVersion: schemaVersion,
      packageType: packageType,
      createdAt: DateTime.now().millisecondsSinceEpoch,
      files: manifestFiles
          .map((raw) => PackageManifestFileEntry.fromJson(raw))
          .toList(growable: false),
      contentHmac: placeholderSha256Hex,
    );
    final manifestJson =
        jsonEncode(canonicalizePackageJsonValue(manifest.toJson()));
    final manifestJsonBytes = utf8.encode(manifestJson).length;
    final estimatedPackageBytes = mediaBytes +
        dataJsonBytes +
        manifestJsonBytes +
        estimatedArchiveBaseOverheadBytes +
        (manifestFiles.length + 1) * estimatedArchiveEntryOverheadBytes;

    return ExportPackageEstimate(
      grenadeCount: grenadeCount,
      mediaFileCount: mediaFileCount,
      mediaBytes: mediaBytes,
      dataJsonBytes: dataJsonBytes,
      manifestJsonBytes: manifestJsonBytes,
      estimatedPackageBytes: estimatedPackageBytes,
    );
  }

  void assertExportEstimateWithinLimit(ExportPackageEstimate estimate) {
    if (!estimate.exceedsLimit) return;
    throw StateError(
      '预计导出包体 ${formatPackageBytes(estimate.estimatedPackageBytes)}，'
      '已超过上限 ${formatPackageBytes(estimate.limitBytes)}，请减少媒体或分批导出',
    );
  }

  Future<void> exportSelectedGrenades(
    BuildContext context,
    List<Grenade> grenades,
  ) async {
    if (grenades.isEmpty) return;
    await _exportGrenadesInternal(context, grenades);
  }

  List<Grenade> resolveGrenadesForScope({
    required int scopeType,
    Grenade? singleGrenade,
    GameMap? singleMap,
    List<Grenade>? explicitGrenades,
  }) {
    if (explicitGrenades != null) return explicitGrenades;
    if (scopeType == 0 && singleGrenade != null) return [singleGrenade];
    if (scopeType == 1 && singleMap != null) {
      final grenades = <Grenade>[];
      singleMap.layers.loadSync();
      for (final layer in singleMap.layers) {
        layer.grenades.loadSync();
        grenades.addAll(layer.grenades);
      }
      return grenades;
    }
    return isar.grenades.where().findAllSync();
  }

  Future<void> _exportGrenadesInternal(
    BuildContext context,
    List<Grenade> grenades,
  ) async {
    final exportBundle = await buildExportBundle(grenades);
    final exportEstimate = await estimateExportPackageFromBundle(
      exportBundle,
      grenadeCount: grenades.length,
      schemaVersion: exportSchemaVersion,
      packageType: packageTypeExport,
    );
    assertExportEstimateWithinLimit(exportEstimate);

    final zipPath = await buildPackageArchiveToTemp(
      bundle: exportBundle,
      schemaVersion: exportSchemaVersion,
      packageType: packageTypeExport,
      tempDirPrefix: 'export_temp',
      zipFilePrefix: 'share_data',
    );

    var handedOff = false;
    try {
      final exportedFile = File(zipPath);
      if (await exportedFile.exists()) {
        final actualSize = await exportedFile.length();
        if (actualSize > maxExportPackageSizeBytes) {
          throw StateError(
            '导出包体 ${formatPackageBytes(actualSize)} 已超过上限 '
            '${formatPackageBytes(maxExportPackageSizeBytes)}，请减少媒体或分批导出',
          );
        }
      }

      if (!context.mounted) return;

      final isDesktop =
          Platform.isWindows || Platform.isMacOS || Platform.isLinux;
      handedOff = true;
      if (isDesktop) {
        await _saveToFolderWithCustomName(context, zipPath);
      } else {
        await _showMobileExportSheet(context, zipPath);
      }
    } finally {
      if (!handedOff) {
        await deleteFileQuietly(zipPath);
      }
    }
  }

  @visibleForTesting
  Future<void> showMobileExportSheetForTest(
    BuildContext context,
    String zipPath,
  ) =>
      _showMobileExportSheet(context, zipPath);

  @visibleForTesting
  Future<String?> showExportFileNameDialogForTest(
    BuildContext context, {
    String defaultFileName = 'test_pack',
  }) =>
      showDialog<String>(
        context: context,
        builder: (_) => _ExportFileNameDialog(
          defaultFileName: defaultFileName,
          sanitizeFileName: sanitizePackageFileStem,
        ),
      );

  Future<void> _showMobileExportSheet(
    BuildContext context,
    String zipPath,
  ) async {
    var delegatedCleanup = false;
    final closeGuard = DialogCloseGuard();
    try {
      final action = await showModalBottomSheet<_MobileExportAction>(
        context: context,
        isScrollControlled: true,
        builder: (ctx) => Material(
          color: const Color(0xFF2A2D33),
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(ctx).height * 0.85,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('选择导出方式',
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.bold)),
                  const SizedBox(height: 20),
                  ListTile(
                    leading: const Icon(Icons.share, color: Colors.blueAccent),
                    title: const Text('系统分享 (微信/QQ)',
                        style: TextStyle(color: Colors.white)),
                    onTap: () => closeGuard.pop(ctx, _MobileExportAction.share),
                  ),
                  ListTile(
                    leading: const Icon(Icons.folder_open,
                        color: Colors.orangeAccent),
                    title: const Text('保存到文件夹',
                        style: TextStyle(color: Colors.white)),
                    onTap: () =>
                        closeGuard.pop(ctx, _MobileExportAction.saveToFolder),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      if (action == _MobileExportAction.share) {
        await SharePlus.instance.share(
          ShareParams(files: [XFile(zipPath)], text: 'CS2 道具数据分享'),
        );
      } else if (action == _MobileExportAction.saveToFolder &&
          context.mounted) {
        delegatedCleanup = true;
        await _saveToFolderWithCustomName(context, zipPath);
      }
    } finally {
      if (!delegatedCleanup) {
        await deleteFileQuietly(zipPath);
      }
    }
  }

  Future<void> _saveToFolderWithCustomName(
    BuildContext context,
    String sourcePath,
  ) async {
    String? destination;
    try {
      final defaultFileName =
          'cs2_tactics_${DateTime.now().year}${DateTime.now().month.toString().padLeft(2, '0')}${DateTime.now().day.toString().padLeft(2, '0')}';

      final customFileName = await showDialog<String>(
        context: context,
        builder: (_) => _ExportFileNameDialog(
          defaultFileName: defaultFileName,
          sanitizeFileName: sanitizePackageFileStem,
        ),
      );

      final sanitizedName =
          customFileName == null ? '' : sanitizePackageFileStem(customFileName);
      if (sanitizedName.isEmpty) return;
      if (!context.mounted) return;

      final outputDirectory =
          await FilePicker.platform.getDirectoryPath(dialogTitle: '请选择保存位置');
      if (outputDirectory == null) return;

      try {
        final fileName = '$sanitizedName.cs2pkg';
        final targetPath = p.join(outputDirectory, fileName);
        destination = targetPath;

        if (!p.equals(p.normalize(sourcePath), p.normalize(targetPath))) {
          final sourceFile = File(sourcePath);
          await sourceFile.copy(targetPath);
        }

        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('文件已保存至:\n$targetPath'),
            backgroundColor: Colors.green,
            duration: const Duration(seconds: 4),
          ));
        }
      } catch (e) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('保存失败: $e'), backgroundColor: Colors.red));
        }
      }
    } finally {
      final isSameTarget = destination != null &&
          p.equals(p.normalize(sourcePath), p.normalize(destination));
      if (!isSameTarget) {
        await deleteFileQuietly(sourcePath);
      }
    }
  }
}

class _ExportFileNameDialog extends StatefulWidget {
  final String defaultFileName;
  final String Function(String rawName) sanitizeFileName;

  const _ExportFileNameDialog({
    required this.defaultFileName,
    required this.sanitizeFileName,
  });

  @override
  State<_ExportFileNameDialog> createState() => _ExportFileNameDialogState();
}

class _ExportFileNameDialogState extends State<_ExportFileNameDialog> {
  late final TextEditingController _controller;
  final _closeGuard = DialogCloseGuard();
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.defaultFileName);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_closeGuard.canClose(context)) return;
    final sanitized = widget.sanitizeFileName(_controller.text);
    if (sanitized.isEmpty) {
      setState(() => _errorText = '请输入有效的文件名');
      return;
    }
    _closeGuard.pop(context, sanitized);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: const Text('导出文件'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('请输入文件名：'),
          const SizedBox(height: 16),
          TextField(
            controller: _controller,
            decoration: InputDecoration(
              suffixText: '.cs2pkg',
              border: const OutlineInputBorder(),
              errorText: _errorText,
            ),
            autofocus: true,
            onChanged: (_) {
              if (_errorText != null) {
                setState(() => _errorText = null);
              }
            },
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => _closeGuard.pop(context),
          child: const Text('取消'),
        ),
        ElevatedButton(
          onPressed: _submit,
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.green,
            foregroundColor: Colors.white,
          ),
          child: const Text('选择位置'),
        ),
      ],
    );
  }
}
