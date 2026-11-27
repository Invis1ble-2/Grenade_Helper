import 'package:archive/archive_io.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../main.dart' show sendOverlayCommand;
import '../../models.dart';
import '../../models/grenade_tag.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../favorite_folder_service.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../lan_sync/store/lan_sync_store_codec.dart';
import 'data_package_models.dart';
import 'data_sync_and_media_models.dart';
import 'lan_sync_package_builder.dart';
import 'media_cleanup_delegate.dart';
import 'package_archive_codec.dart';
import 'package_import_entity_upserter.dart';
import 'package_preview_parser.dart';
import 'package_sync_helpers.dart';
import 'package_tombstone_and_map_importer.dart';

class PackageImportApplier {
  static const List<String> _orderedEntityTombstoneTypes = <String>[
    LanSyncEntityTombstoneType.tag,
    LanSyncEntityTombstoneType.area,
    LanSyncEntityTombstoneType.favoriteFolder,
    LanSyncEntityTombstoneType.impactGroup,
  ];

  final Isar isar;
  final MediaCleanupDelegate mediaCleanupDelegate;
  final LanSyncPackageBuilder lanSyncBuilder;
  final PackagePreviewParser previewParser;
  final PackageImportEntityUpserter entityUpserter;
  final PackageTombstoneAndMapImporter tombstoneAndMapImporter;

  PackageImportApplier(
    this.isar, {
    required this.mediaCleanupDelegate,
    required this.lanSyncBuilder,
    required this.previewParser,
    required this.entityUpserter,
    required this.tombstoneAndMapImporter,
  });

  Future<String> importData() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择要导入的 .cs2pkg 文件',
    );
    if (result == null || result.files.isEmpty) return '取消导入';

    final filePath = result.files.first.path?.trim();
    if (filePath == null || filePath.isEmpty) return '无法获取文件路径';
    return importFromPath(filePath);
  }

  Future<String> importFromPath(String filePath) async {
    if (!filePath.toLowerCase().endsWith('.cs2pkg')) {
      return '请选择 .cs2pkg 格式的文件';
    }

    final preview = await previewParser.previewPackage(filePath);
    if (preview == null) return '文件格式错误或无数据';

    final selected = collectImportableGrenadeIds(preview);

    return importFromPreview(
      preview,
      selected,
      tagResolutions: const {},
      areaResolutions: const {},
    );
  }

  Future<String> importFromPreview(
    PackagePreviewResult preview,
    Set<String> selectedUniqueIds, {
    Map<String, ImportTagConflictResolution> tagResolutions = const {},
    Map<String, ImportAreaConflictResolution> areaResolutions = const {},
    ImportPackageMode mode = ImportPackageMode.normal,
  }) async {
    final importableIds = collectImportableGrenadeIds(preview);
    final hasImportableGrenades = importableIds.isNotEmpty;
    if (hasImportableGrenades && selectedUniqueIds.isEmpty) {
      return '未选择任何道具';
    }
    final allowAppliedTombstones =
        mode == ImportPackageMode.lanSync && preview.canApplyTombstones;
    final hasGrenadeSelection = selectedUniqueIds.isNotEmpty;
    final hasMetadataChanges = preview.metadataChangeCount > 0;
    final hasTombstones = allowAppliedTombstones &&
        (preview.grenadeTombstones.isNotEmpty ||
            preview.entityTombstones.isNotEmpty);
    if (!hasGrenadeSelection && !hasMetadataChanges && !hasTombstones) {
      if (mode == ImportPackageMode.lanSync) {
        return '同步成功：数据已是最新';
      }
      return '未选择任何道具';
    }

    final importFileName = p.basename(preview.filePath);
    final dataPath = isar.directory ?? '';

    final allowedMapNames =
        resolveImportAllowedMapNames(preview, selectedUniqueIds);
    final scopedSelectionIds =
        allowedMapNames != null ? selectedUniqueIds : null;

    var tombstoneResult = (deletedCount: 0, skippedCount: 0);
    var entityTombstoneResult = const EntityTombstoneApplyResult(
      deletedCount: 0,
      skippedCount: 0,
    );
    final selectedTagUuids = collectImportTagUuids(
      preview,
      selectedUniqueIds,
      allowedMapNames: allowedMapNames,
    );
    var tagIdByUuid = <String, int>{};
    var favoriteFolderIdByRef = <String, int>{};
    var impactGroupIdByRef = <String, int>{};

    int newCount = 0;
    int updatedCount = 0;
    int skippedCount = 0;
    int syncedMapCount = 0;
    int syncedTagCount = 0;
    int syncedAreaCount = 0;
    int syncedFavoriteFolderCount = 0;
    int syncedImpactGroupCount = 0;
    final importedGrenades = <Grenade>[];
    final importedMediaPathCache = <String, String>{};

    Future<String> runImportWithArchive(Archive? packageArchive) async {
      final shouldOpenPackageArchive =
          hasGrenadeSelection || preview.maps.isNotEmpty;
      if (shouldOpenPackageArchive && packageArchive == null) {
        return '文件格式错误或无数据';
      }

      // 归档校验通过后再执行墓碑删除，避免损坏或缺失归档导致半落库
      if (allowAppliedTombstones) {
        tombstoneResult = await tombstoneAndMapImporter.applyGrenadeTombstones(
          preview,
          allowedMapNames: allowedMapNames,
        );
        entityTombstoneResult =
            await tombstoneAndMapImporter.applyEntityTombstones(
          preview,
          allowedMapNames: allowedMapNames,
          selectedUniqueIds: selectedUniqueIds,
        );
      }

      syncedMapCount = await tombstoneAndMapImporter.upsertMapsForImport(
        preview,
        packageArchive: packageArchive,
        dataPath: dataPath,
        importedMediaPathCache: importedMediaPathCache,
        allowedMapNames: allowedMapNames,
      );

      final areaSyncTagIds = <int>{};
      tagIdByUuid = await entityUpserter.upsertTagsForImport(
        preview,
        selectedTagUuids,
        tagResolutions: tagResolutions,
        allowedMapNames: allowedMapNames,
        selectedUniqueIds: scopedSelectionIds,
        outAreaSyncTagIds: areaSyncTagIds,
        onChangedCount: (count) => syncedTagCount = count,
      );
      await entityUpserter.upsertAreasForImport(
        preview,
        selectedTagUuids,
        tagIdByUuid: tagIdByUuid,
        areaResolutions: areaResolutions,
        allowedMapNames: allowedMapNames,
        areaSyncTagIds: areaSyncTagIds,
        onChangedCount: (count) => syncedAreaCount = count,
      );
      favoriteFolderIdByRef =
          await entityUpserter.upsertFavoriteFoldersForImport(
        preview,
        allowedMapNames: allowedMapNames,
        selectedUniqueIds: scopedSelectionIds,
        onChangedCount: (count) => syncedFavoriteFolderCount = count,
      );
      impactGroupIdByRef = await entityUpserter.upsertImpactGroupsForImport(
        preview,
        allowedMapNames: allowedMapNames,
        selectedUniqueIds: scopedSelectionIds,
        onChangedCount: (count) => syncedImpactGroupCount = count,
      );

      if (hasGrenadeSelection) {
        for (final mapGrenades in preview.grenadesByMap.values) {
          for (final previewItem in mapGrenades) {
            if (!selectedUniqueIds.contains(previewItem.uniqueId)) continue;

            final item = previewItem.rawData;
            final rawMapName =
                (item['mapName'] as String? ?? previewItem.mapName).trim();
            final mapName = rawMapName.isEmpty ? 'Unknown' : rawMapName;
            final rawLayerName =
                (item['layerName'] as String? ?? previewItem.layerName).trim();
            final layerName = rawLayerName.isEmpty ? 'Default' : rawLayerName;

            final map = await findGameMapByNameIgnoreCase(isar, mapName);
            if (map == null) continue;

            final layer = await resolveTargetLayerForImport(map, layerName);
            if (layer == null) continue;

            final rawUniqueId = item['uniqueId'] is String
                ? (item['uniqueId'] as String).trim()
                : '';
            final importedUniqueId = rawUniqueId.isEmpty ? null : rawUniqueId;
            final title = item['title'] as String? ?? previewItem.title;
            final xRatio = (item['x'] as num?)?.toDouble() ?? 0.0;
            final yRatio = (item['y'] as num?)?.toDouble() ?? 0.0;
            final tagUuids = readTagUuids(item);

            final existing = await findExistingGrenadeForImport(
              isar,
              layer,
              importedUniqueId: importedUniqueId,
              title: title,
              xRatio: xRatio,
              yRatio: yRatio,
            );

            if (existing != null) {
              if (await lanSyncBuilder.shouldImportGrenadeOverLocal(
                existing,
                item,
                preview.packageFileHashes,
                mode: mode,
              )) {
                await _updateExistingGrenade(
                  existing,
                  item,
                  preview,
                  packageArchive,
                  dataPath,
                  layer,
                  importedMediaPathCache,
                );
                await _replaceGrenadeTags(
                  existing.id,
                  mapName: map.name,
                  targetMapId: map.id,
                  tagUuids: tagUuids,
                  tagIdByUuid: tagIdByUuid,
                );
                await _applyLanSyncRefsToGrenade(
                  existing,
                  item,
                  targetMapId: map.id,
                  targetLayerId: layer.id,
                  favoriteFolderIdByRef: favoriteFolderIdByRef,
                  impactGroupIdByRef: impactGroupIdByRef,
                  mode: mode,
                  isExisting: true,
                );
                importedGrenades.add(existing);
                updatedCount++;
              } else {
                skippedCount++;
              }
            } else {
              final newGrenade = await _createNewGrenade(
                item,
                preview,
                packageArchive,
                dataPath,
                layer,
                importedUniqueId,
                importedMediaPathCache,
              );
              await _replaceGrenadeTags(
                newGrenade.id,
                mapName: map.name,
                targetMapId: map.id,
                tagUuids: tagUuids,
                tagIdByUuid: tagIdByUuid,
              );
              await _applyLanSyncRefsToGrenade(
                newGrenade,
                item,
                targetMapId: map.id,
                targetLayerId: layer.id,
                favoriteFolderIdByRef: favoriteFolderIdByRef,
                impactGroupIdByRef: impactGroupIdByRef,
                mode: mode,
                isExisting: false,
              );
              importedGrenades.add(newGrenade);
              newCount++;
            }
          }
        }
      }
      if (importedGrenades.isNotEmpty) {
        final importedIds = importedGrenades
            .map((e) => e.id)
            .where((id) => id > 0)
            .toList(growable: false);
        await isar.writeTxn(() async {
          final history = ImportHistory(
            fileName: importFileName,
            importedAt: DateTime.now(),
            newCount: newCount,
            updatedCount: updatedCount,
            skippedCount: skippedCount,
          );
          await isar.importHistorys.put(history);
          final savedGrenades = await isar.grenades.getAll(importedIds);
          history.grenades.addAll(savedGrenades.whereType<Grenade>());
          await history.grenades.save();
        });
      }
      return '';
    }

    final shouldOpenPackageArchive =
        hasGrenadeSelection || preview.maps.isNotEmpty;
    final earlyExitMessage = shouldOpenPackageArchive
        ? await withOpenedCs2PackageArchive(
            preview.filePath, runImportWithArchive)
        : await runImportWithArchive(null);
    if (earlyExitMessage.isNotEmpty) {
      return earlyExitMessage;
    }

    await _cleanupStaleTombstonesAfterImport(
      preview,
      importedGrenades: importedGrenades,
      allowedMapNames: allowedMapNames,
      selectedTagUuids: selectedTagUuids,
      tagIdByUuid: tagIdByUuid,
      favoriteFolderIdByRef: favoriteFolderIdByRef,
      impactGroupIdByRef: impactGroupIdByRef,
    );

    final messages = <String>[];
    if (newCount > 0) messages.add('新增 $newCount 个');
    if (updatedCount > 0) messages.add('更新 $updatedCount 个');
    if (tombstoneResult.deletedCount > 0) {
      messages.add('删除 ${tombstoneResult.deletedCount} 个');
    }
    if (tombstoneResult.skippedCount > 0) {
      messages.add('忽略 ${tombstoneResult.skippedCount} 条较新的本地版本');
    }
    if (entityTombstoneResult.deletedByType.isNotEmpty) {
      for (final type in _orderedEntityTombstoneTypes) {
        final count = entityTombstoneResult.deletedByType[type] ?? 0;
        if (count <= 0) continue;
        messages.add('${_entityTypeLabel(type)}删除 $count 条');
      }
    }
    if (entityTombstoneResult.skippedByType.isNotEmpty) {
      for (final type in _orderedEntityTombstoneTypes) {
        final count = entityTombstoneResult.skippedByType[type] ?? 0;
        if (count <= 0) continue;
        messages.add('忽略 $count 条较新的${_entityTypeLabel(type)}删除');
      }
    }
    if (syncedMapCount > 0) {
      messages.add('地图同步 $syncedMapCount 张');
    }
    if (syncedTagCount > 0) {
      messages.add('标签同步 $syncedTagCount 条');
    }
    if (syncedAreaCount > 0) {
      messages.add('区域同步 $syncedAreaCount 条');
    }
    if (syncedFavoriteFolderCount > 0) {
      messages.add('收藏夹同步 $syncedFavoriteFolderCount 条');
    }
    if (syncedImpactGroupCount > 0) {
      messages.add('爆点分组同步 $syncedImpactGroupCount 条');
    }

    if (messages.isEmpty && skippedCount > 0) {
      return mode == ImportPackageMode.lanSync
          ? '同步成功：跳过 $skippedCount 个较旧版本'
          : '未导入：跳过 $skippedCount 个较旧版本';
    }
    if (skippedCount > 0) {
      messages.add('跳过 $skippedCount 个较旧版本');
    }

    if (messages.isEmpty) {
      if (hasImportableGrenades && selectedUniqueIds.isEmpty) {
        return '未选择任何道具';
      }
      return mode == ImportPackageMode.lanSync ? '同步成功：数据已是最新' : '没有可导入的道具';
    }
    sendOverlayCommand('reload_data');
    return '成功导入：${messages.join('，')}';
  }

  void _sanitizeImportedGrenadeFields(Grenade g) {
    if (g.type != GrenadeType.smoke && g.type != GrenadeType.molotov) {
      g.impactAreaStrokes = null;
    }
    if (g.type == GrenadeType.wallbang) {
      g.impactGroupId = null;
      g.description = null;
      if (g.impactXRatio != null &&
          g.impactYRatio != null &&
          isZeroLengthPointPair(
            g.xRatio,
            g.yRatio,
            g.impactXRatio!,
            g.impactYRatio!,
          )) {
        g.impactXRatio = null;
        g.impactYRatio = null;
      }
    }
    if (g.impactXRatio == null || g.impactYRatio == null) {
      g.impactXRatio = null;
      g.impactYRatio = null;
      g.impactAreaStrokes = null;
      g.impactGroupId = null;
      g.description = null;
    }
  }

  String _entityTypeLabel(String type) {
    switch (type) {
      case LanSyncEntityTombstoneType.tag:
        return '标签';
      case LanSyncEntityTombstoneType.area:
        return '区域';
      case LanSyncEntityTombstoneType.favoriteFolder:
        return '收藏夹';
      case LanSyncEntityTombstoneType.impactGroup:
        return '爆点分组';
      default:
        return '对象';
    }
  }

  bool _isWithinImpactGroupRadius(
    ImpactGroup group,
    double impactX,
    double impactY,
  ) {
    final dx = impactX - group.impactXRatio;
    final dy = impactY - group.impactYRatio;
    return dx * dx + dy * dy < 0.02 * 0.02;
  }

  Future<void> _applyLanSyncRefsToGrenade(
    Grenade grenade,
    Map<String, dynamic> item, {
    required int targetMapId,
    required int targetLayerId,
    required Map<String, int> favoriteFolderIdByRef,
    required Map<String, int> impactGroupIdByRef,
    required ImportPackageMode mode,
    required bool isExisting,
  }) async {
    var changed = false;

    final shouldPreserveLocalFavorite = mode == ImportPackageMode.normal &&
        isExisting &&
        item['isFavorite'] != true;
    if (!shouldPreserveLocalFavorite &&
        (item.containsKey('isFavorite') ||
            item.containsKey('favoriteFolderRef'))) {
      final isFavorite = item['isFavorite'] == true;
      int? favoriteFolderId;
      if (isFavorite) {
        final ref = readFavoriteFolderRef(item);
        if (ref != null) {
          final key = favoriteFolderRefKey(
            mapName: ref.mapName,
            nameKey: ref.nameKey,
          );
          favoriteFolderId = favoriteFolderIdByRef[key];
        }
      }

      final nextIsFavorite = isFavorite && favoriteFolderId != null;
      if (grenade.isFavorite != nextIsFavorite) {
        grenade.isFavorite = nextIsFavorite;
        changed = true;
      }
      if (grenade.favoriteFolderId != favoriteFolderId) {
        grenade.favoriteFolderId = favoriteFolderId;
        changed = true;
      }
    }

    if (grenade.isFavorite) {
      final currentFolder = grenade.favoriteFolderId == null
          ? null
          : await isar.favoriteFolders.get(grenade.favoriteFolderId!);
      if (currentFolder == null || currentFolder.mapId != targetMapId) {
        // 跨图更新或原收藏夹缺失时，修正为目标地图默认收藏夹
        final defaultFolder =
            await FavoriteFolderService(isar).getOrCreateDefaultFolder(
          targetMapId,
        );
        if (grenade.favoriteFolderId != defaultFolder.id) {
          grenade.favoriteFolderId = defaultFolder.id;
          changed = true;
        }
      }
    } else if (grenade.favoriteFolderId != null) {
      grenade.favoriteFolderId = null;
      changed = true;
    }

    if (item.containsKey('impactGroupRef')) {
      int? nextImpactGroupId;
      final ref = readImpactGroupRef(item);
      if (ref != null &&
          grenade.type != GrenadeType.wallbang &&
          grenade.impactXRatio != null &&
          grenade.impactYRatio != null &&
          ref.type == grenade.type) {
        final key = impactGroupSemanticKey(
          mapName: ref.mapName,
          layerName: ref.layerName,
          type: ref.type,
          name: ref.name,
          impactXRatio: ref.impactXRatio,
          impactYRatio: ref.impactYRatio,
        );
        nextImpactGroupId = impactGroupIdByRef[key];
      }
      if (grenade.impactGroupId != nextImpactGroupId) {
        grenade.impactGroupId = nextImpactGroupId;
        changed = true;
      }
    }

    if (grenade.impactGroupId != null) {
      if (grenade.type == GrenadeType.wallbang ||
          grenade.impactXRatio == null ||
          grenade.impactYRatio == null) {
        grenade.impactGroupId = null;
        changed = true;
      } else {
        final group = await isar.impactGroups.get(grenade.impactGroupId!);
        final isValidGroup = group != null &&
            group.type == grenade.type &&
            group.layerId == targetLayerId &&
            _isWithinImpactGroupRadius(
              group,
              grenade.impactXRatio!,
              grenade.impactYRatio!,
            );
        if (!isValidGroup) {
          grenade.impactGroupId = null;
          changed = true;
        }
      }
    }

    if (changed) {
      await isar.writeTxn(() async {
        await isar.grenades.put(grenade);
      });
    }
  }

  Future<void> _replaceGrenadeTags(
    int grenadeId, {
    required String mapName,
    required int targetMapId,
    required List<String> tagUuids,
    required Map<String, int> tagIdByUuid,
  }) async {
    final targetTagIds = <int>{};
    for (final uuid in tagUuids) {
      final scopedId = tagIdByUuid[scopedTagUuidKey(mapName, uuid)];
      int? resolvedTagId = scopedId;
      if (resolvedTagId == null) {
        final fallbackId = tagIdByUuid[uuid];
        if (fallbackId != null) {
          // 裸键回退必须核查归属地图，禁止跨图挂标
          final tag = await isar.tags.get(fallbackId);
          if (tag != null && tag.mapId == targetMapId) {
            resolvedTagId = fallbackId;
          }
        }
      }
      if (resolvedTagId != null) {
        targetTagIds.add(resolvedTagId);
      }
    }

    await isar.writeTxn(() async {
      await isar.grenadeTags.filter().grenadeIdEqualTo(grenadeId).deleteAll();
      for (final tagId in targetTagIds) {
        await isar.grenadeTags
            .put(GrenadeTag(grenadeId: grenadeId, tagId: tagId));
      }
    });
  }

  Future<
      ({
        List<({GrenadeStep step, List<StepMedia> medias})> entries,
        List<({String cacheKey, String savePath})> newlyCreatedMedias,
      })> _prepareGrenadeStepsAndMedias(
    Map<String, dynamic> item,
    PackagePreviewResult preview,
    Archive? packageArchive,
    String dataPath,
    Map<String, String> importedMediaPathCache,
  ) async {
    final orderedSteps =
        normalizeOrderedGrenadeSteps((item['steps'] as List?) ?? const []);
    final entries = <({GrenadeStep step, List<StepMedia> medias})>[];
    final newlyCreatedMedias = <({String cacheKey, String savePath})>[];

    try {
      for (var stepIdx = 0; stepIdx < orderedSteps.length; stepIdx++) {
        final sItem = orderedSteps[stepIdx];
        final step = GrenadeStep(
          title: sItem['title'] as String? ?? '',
          description: sItem['description'] as String? ?? '',
          stepIndex: (sItem['index'] as num?)?.toInt() ?? stepIdx,
        );
        final mediasList = normalizeOrderedStepMedias(
          (sItem['medias'] as List?) ?? const [],
        );
        final mediasToCreate = <StepMedia>[];
        for (var mediaIdx = 0; mediaIdx < mediasList.length; mediaIdx++) {
          final mItem = mediasList[mediaIdx];
          final rawPath = mItem['path'] as String? ?? '';
          final fileName = extractArchiveFileNameFromPackagePath(rawPath);
          final cacheKey = fileName.toLowerCase();
          final wasCached = cacheKey.isNotEmpty &&
              importedMediaPathCache.containsKey(cacheKey);
          final savePath =
              await tombstoneAndMapImporter.materializePackageMediaFile(
            preview: preview,
            packageArchive: packageArchive,
            packageMediaPath: rawPath,
            dataPath: dataPath,
            importedMediaPathCache: importedMediaPathCache,
          );
          if (savePath != null) {
            if (!wasCached && cacheKey.isNotEmpty) {
              newlyCreatedMedias.add((cacheKey: cacheKey, savePath: savePath));
            }
            final sortOrder = (mItem['sortOrder'] as num?)?.toInt() ?? mediaIdx;
            mediasToCreate.add(StepMedia(
              localPath: savePath,
              type: (mItem['type'] as num?)?.toInt() ?? MediaType.image,
              sortOrder: sortOrder,
            ));
          }
        }
        entries.add((step: step, medias: mediasToCreate));
      }
      return (entries: entries, newlyCreatedMedias: newlyCreatedMedias);
    } catch (_) {
      await _rollbackNewlyCreatedMedias(
        newlyCreatedMedias,
        importedMediaPathCache,
      );
      rethrow;
    }
  }

  Future<void> _rollbackNewlyCreatedMedias(
    List<({String cacheKey, String savePath})> newlyCreatedMedias,
    Map<String, String> importedMediaPathCache,
  ) async {
    for (final created in newlyCreatedMedias) {
      if (importedMediaPathCache[created.cacheKey] == created.savePath) {
        importedMediaPathCache.remove(created.cacheKey);
      }
      await MediaCleanupDelegate.deleteMediaFile(created.savePath);
    }
  }

  Future<void> _writePreparedStepsAndMediasInTxn(
    Grenade targetGrenade,
    List<({GrenadeStep step, List<StepMedia> medias})> entries,
  ) async {
    for (final entry in entries) {
      final step = entry.step;
      await isar.grenadeSteps.put(step);
      step.grenade.value = targetGrenade;
      await step.grenade.save();
      targetGrenade.steps.add(step);
      for (final media in entry.medias) {
        await isar.stepMedias.put(media);
        media.step.value = step;
        await media.step.save();
        step.medias.add(media);
      }
      await step.medias.save();
    }
    await targetGrenade.steps.save();
  }

  Future<void> _updateExistingGrenade(
    Grenade existing,
    Map<String, dynamic> item,
    PackagePreviewResult preview,
    Archive? packageArchive,
    String dataPath,
    MapLayer layer,
    Map<String, String> importedMediaPathCache,
  ) async {
    final prepared = await _prepareGrenadeStepsAndMedias(
      item,
      preview,
      packageArchive,
      dataPath,
      importedMediaPathCache,
    );

    final oldMediaPaths = <String>{};
    final oldStepIds = <int>[];
    final oldMediaIds = <int>[];
    try {
      await existing.layer.load();
      await existing.steps.load();
      for (final step in existing.steps) {
        oldStepIds.add(step.id);
        await step.medias.load();
        for (final media in step.medias) {
          oldMediaIds.add(media.id);
          final path = media.localPath.trim();
          if (path.isNotEmpty) {
            oldMediaPaths.add(path);
          }
        }
      }

      existing.title = item['title'] as String? ?? existing.title;
      existing.type = (item['type'] as num?)?.toInt() ?? existing.type;
      existing.team = (item['team'] as num?)?.toInt() ?? existing.team;
      existing.author = item['author'] as String?;
      existing.sourceUrl = item['sourceUrl'] as String?;
      existing.sourceNote = item['sourceNote'] as String?;
      if (item.containsKey('description')) {
        existing.description = item['description'] as String?;
      }
      existing.hasLocalEdits = false;
      existing.isImported = true;
      existing.xRatio = (item['x'] as num?)?.toDouble() ?? existing.xRatio;
      existing.yRatio = (item['y'] as num?)?.toDouble() ?? existing.yRatio;
      existing.impactXRatio = (item['impactX'] as num?)?.toDouble();
      existing.impactYRatio = (item['impactY'] as num?)?.toDouble();
      existing.impactAreaStrokes = item['impactAreaStrokes'] as String?;
      final updatedAtMs = (item['updatedAt'] as num?)?.toInt();
      existing.updatedAt = updatedAtMs != null
          ? DateTime.fromMillisecondsSinceEpoch(updatedAtMs)
          : DateTime.now();
      existing.isNewImport = true;
      _sanitizeImportedGrenadeFields(existing);
      if (!item.containsKey('impactGroupRef') &&
          existing.impactGroupId != null) {
        final group = await isar.impactGroups.get(existing.impactGroupId!);
        final hasImpact =
            existing.impactXRatio != null && existing.impactYRatio != null;
        final isDistanceValid = hasImpact &&
            group != null &&
            _isWithinImpactGroupRadius(
              group,
              existing.impactXRatio!,
              existing.impactYRatio!,
            );
        if (group == null ||
            group.type != existing.type ||
            !hasImpact ||
            !isDistanceValid) {
          existing.impactGroupId = null;
        }
      }

      final layerChanged = existing.layer.value?.id != layer.id;
      await isar.writeTxn(() async {
        await isar.grenades.put(existing);
        if (layerChanged) {
          existing.layer.value = layer;
          await existing.layer.save();
        }
        if (oldMediaIds.isNotEmpty) {
          await isar.stepMedias.deleteAll(oldMediaIds);
        }
        if (oldStepIds.isNotEmpty) {
          await isar.grenadeSteps.deleteAll(oldStepIds);
        }
        existing.steps.clear();
        await _writePreparedStepsAndMediasInTxn(existing, prepared.entries);
      });
    } catch (_) {
      await _rollbackNewlyCreatedMedias(
        prepared.newlyCreatedMedias,
        importedMediaPathCache,
      );
      rethrow;
    }

    await mediaCleanupDelegate.deleteMediaFilesIfUnused(oldMediaPaths);
  }

  Future<Grenade> _createNewGrenade(
    Map<String, dynamic> item,
    PackagePreviewResult preview,
    Archive? packageArchive,
    String dataPath,
    MapLayer layer,
    String? uniqueId,
    Map<String, String> importedMediaPathCache,
  ) async {
    final prepared = await _prepareGrenadeStepsAndMedias(
      item,
      preview,
      packageArchive,
      dataPath,
      importedMediaPathCache,
    );

    final createdAtMs = (item['createdAt'] as num?)?.toInt();
    final updatedAtMs = (item['updatedAt'] as num?)?.toInt();
    final g = Grenade(
      title: item['title'] as String? ?? '',
      type: (item['type'] as num?)?.toInt() ?? GrenadeType.smoke,
      team: (item['team'] as num?)?.toInt() ?? TeamType.all,
      xRatio: (item['x'] as num?)?.toDouble() ?? 0.0,
      yRatio: (item['y'] as num?)?.toDouble() ?? 0.0,
      isNewImport: true,
      hasLocalEdits: false,
      isImported: true,
      uniqueId: (uniqueId != null && uniqueId.isNotEmpty)
          ? uniqueId
          : const Uuid().v4(),
      created: createdAtMs != null
          ? DateTime.fromMillisecondsSinceEpoch(createdAtMs)
          : DateTime.now(),
      updated: updatedAtMs != null
          ? DateTime.fromMillisecondsSinceEpoch(updatedAtMs)
          : DateTime.now(),
    );
    g.author = item['author'] as String?;
    g.sourceUrl = item['sourceUrl'] as String?;
    g.sourceNote = item['sourceNote'] as String?;
    if (item.containsKey('description')) {
      g.description = item['description'] as String?;
    }
    g.impactXRatio = (item['impactX'] as num?)?.toDouble();
    g.impactYRatio = (item['impactY'] as num?)?.toDouble();
    g.impactAreaStrokes = item['impactAreaStrokes'] as String?;
    _sanitizeImportedGrenadeFields(g);
    try {
      await isar.writeTxn(() async {
        await isar.grenades.put(g);
        g.layer.value = layer;
        await g.layer.save();
        await _writePreparedStepsAndMediasInTxn(g, prepared.entries);
      });
    } catch (_) {
      await _rollbackNewlyCreatedMedias(
        prepared.newlyCreatedMedias,
        importedMediaPathCache,
      );
      rethrow;
    }

    return g;
  }

  Future<void> _cleanupStaleTombstonesAfterImport(
    PackagePreviewResult preview, {
    required List<Grenade> importedGrenades,
    required Set<String>? allowedMapNames,
    required Set<String> selectedTagUuids,
    required Map<String, int> tagIdByUuid,
    required Map<String, int> favoriteFolderIdByRef,
    required Map<String, int> impactGroupIdByRef,
  }) async {
    final store = LanSyncLocalStore();
    if (importedGrenades.isNotEmpty) {
      final grenadeUpdatedAtById = <String, int>{};
      for (final grenade in importedGrenades) {
        final uid = (grenade.uniqueId ?? '').trim();
        if (uid.isEmpty) continue;
        grenadeUpdatedAtById[uid] = grenade.updatedAt.millisecondsSinceEpoch;
      }
      if (grenadeUpdatedAtById.isNotEmpty) {
        try {
          await store.removeGrenadeTombstones(
            grenadeUpdatedAtById.keys,
            entityUpdatedAtMsById: grenadeUpdatedAtById,
          );
        } on MissingPluginException {
          // 忽略未挂载 SharedPreferences 插件的纯本地测试环境
        }
      }
    }

    final entityKeys =
        <({String entityType, String entityKey, String mapName})>[];
    final updatedAtByScopedKey = <String, int>{};

    void addEntityCleanupKey({
      required String entityType,
      required String entityKey,
      required String mapName,
      required int updatedAtMs,
    }) {
      final normalizedKey = entityKey.trim();
      final normalizedMap = mapName.trim();
      if (normalizedKey.isEmpty || normalizedMap.isEmpty) return;
      final scoped = LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
        entityType,
        normalizedKey,
        normalizedMap,
      );
      if (!updatedAtByScopedKey.containsKey(scoped)) {
        entityKeys.add((
          entityType: entityType,
          entityKey: normalizedKey,
          mapName: normalizedMap,
        ));
        updatedAtByScopedKey[scoped] = updatedAtMs;
      } else if (updatedAtMs > updatedAtByScopedKey[scoped]!) {
        updatedAtByScopedKey[scoped] = updatedAtMs;
      }
    }

    final mapByName = <String, GameMap>{};
    final layerIdByMapAndName = <String, int>{};
    final layerIdByNormMapAndLowerName = <String, int>{};
    Future<GameMap?> resolveMapWithLayers(String mapName) async {
      final normMap = normalizeMapNameKey(mapName);
      if (normMap.isEmpty) return null;
      final existing = mapByName[normMap];
      if (existing != null) return existing;
      final map = await findGameMapByNameIgnoreCase(isar, mapName);
      if (map != null) {
        mapByName[normMap] = map;
        await map.layers.load();
        for (final layer in map.layers) {
          layerIdByMapAndName['$normMap|${layer.name.trim()}'] = layer.id;
          layerIdByNormMapAndLowerName[
              '$normMap|${layer.name.trim().toLowerCase()}'] = layer.id;
        }
      }
      return map;
    }

    final scopedTags = collectScopedImportTags(
      preview,
      selectedTagUuids,
      allowedMapNames: allowedMapNames,
    );
    final localTagById = <int, Tag>{};
    for (final shared in scopedTags) {
      final mapName = shared.mapName.trim();
      final tagUuid = shared.tagUuid.trim();
      final scopedId = tagIdByUuid[scopedTagUuidKey(mapName, tagUuid)];
      final tagId = scopedId ?? tagIdByUuid[tagUuid];
      if (tagId == null) continue;
      final localTag = localTagById[tagId] ?? await isar.tags.get(tagId);
      if (localTag == null) continue;
      if (scopedId == null) {
        final map = await resolveMapWithLayers(mapName);
        if (map == null || localTag.mapId != map.id) continue;
      }
      localTagById[tagId] = localTag;
      final updatedAtMs = localTag.updatedAt.millisecondsSinceEpoch;
      addEntityCleanupKey(
        entityType: LanSyncEntityTombstoneType.tag,
        entityKey: localTag.tagUuid,
        mapName: mapName,
        updatedAtMs: updatedAtMs,
      );
    }

    for (final area in preview.areas) {
      final mapName = area.mapName.trim();
      if (!isMapNameAllowed(allowedMapNames, mapName)) {
        continue;
      }
      final tagUuid = area.tagUuid.trim();
      if (mapName.isEmpty ||
          tagUuid.isEmpty ||
          !selectedTagUuids.contains(tagUuid)) {
        continue;
      }
      final tagId = tagIdByUuid[scopedTagUuidKey(mapName, tagUuid)] ??
          tagIdByUuid[tagUuid];
      if (tagId == null) continue;
      final localTag = localTagById[tagId] ?? await isar.tags.get(tagId);
      final map = await resolveMapWithLayers(mapName);
      final normMap = normalizeMapNameKey(mapName);
      final trimmedLayer = area.layerName.trim();
      final layerId = layerIdByMapAndName['$normMap|$trimmedLayer'] ??
          layerIdByNormMapAndLowerName[
              '$normMap|${trimmedLayer.toLowerCase()}'];
      if (localTag == null ||
          map == null ||
          localTag.mapId != map.id ||
          layerId == null) {
        continue;
      }
      localTagById[tagId] = localTag;
      final sameLayer = await isar.mapAreas
          .filter()
          .mapIdEqualTo(map.id)
          .tagIdEqualTo(localTag.id)
          .and()
          .layerIdEqualTo(layerId)
          .findAll();
      if (sameLayer.isEmpty) continue;
      var maxUpdatedAtMs = sameLayer.first.updatedAt.millisecondsSinceEpoch;
      for (final item in sameLayer.skip(1)) {
        final ms = item.updatedAt.millisecondsSinceEpoch;
        if (ms > maxUpdatedAtMs) maxUpdatedAtMs = ms;
      }
      addEntityCleanupKey(
        entityType: LanSyncEntityTombstoneType.area,
        entityKey: buildAreaTombstoneKey(
          tagUuid: localTag.tagUuid,
          layerName: area.layerName,
        ),
        mapName: mapName,
        updatedAtMs: maxUpdatedAtMs,
      );
    }

    for (final folder in preview.favoriteFolders) {
      final mapName = folder.mapName.trim();
      if (!isMapNameAllowed(allowedMapNames, mapName)) {
        continue;
      }
      final nameKey = folder.nameKey.trim().isEmpty
          ? normalizeFolderNameKey(folder.name)
          : normalizeFolderNameKey(folder.nameKey);
      if (mapName.isEmpty || nameKey.isEmpty) continue;
      final refKey = favoriteFolderRefKey(mapName: mapName, nameKey: nameKey);
      final folderId = favoriteFolderIdByRef[refKey];
      if (folderId == null) continue;
      final localFolder = await isar.favoriteFolders.get(folderId);
      if (localFolder == null) continue;
      addEntityCleanupKey(
        entityType: LanSyncEntityTombstoneType.favoriteFolder,
        entityKey: buildFavoriteFolderTombstoneKey(
          mapName: mapName,
          nameKey: nameKey,
        ),
        mapName: mapName,
        updatedAtMs: localFolder.updatedAt.millisecondsSinceEpoch,
      );
    }

    for (final group in preview.impactGroups) {
      final mapName = group.mapName.trim();
      if (!isMapNameAllowed(allowedMapNames, mapName)) {
        continue;
      }
      final semanticKey = buildImpactGroupTombstoneKey(
        mapName: mapName,
        layerName: group.layerName,
        type: group.type,
        name: group.name,
        impactXRatio: group.impactXRatio,
        impactYRatio: group.impactYRatio,
      );
      final groupId = impactGroupIdByRef[semanticKey];
      if (groupId == null) continue;
      final localGroup = await isar.impactGroups.get(groupId);
      if (localGroup == null) continue;
      addEntityCleanupKey(
        entityType: LanSyncEntityTombstoneType.impactGroup,
        entityKey: semanticKey,
        mapName: mapName,
        updatedAtMs: localGroup.updatedAt.millisecondsSinceEpoch,
      );
    }

    if (entityKeys.isNotEmpty) {
      try {
        await store.removeEntityTombstones(
          entityKeys,
          entityUpdatedAtMsByScopedKey: updatedAtByScopedKey,
        );
      } on MissingPluginException {
        // 忽略未挂载 SharedPreferences 插件的纯本地测试环境
      }
    }
  }
}
