import 'dart:async';

import 'package:archive/archive_io.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../main.dart' show sendOverlayCommand;
import '../../models.dart';
import '../../models/grenade_tag.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../../utils/async_serial_locks.dart';
import '../../utils/isar_lifecycle_guards.dart';
import '../../widgets/tag_editor/tag_role_helpers.dart';
import '../favorite_folder_service.dart';
import '../impact_group_helper.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../map_management_service.dart';
import '../tag/tag_preset_resolver.dart';
import 'data_package_models.dart';
import 'data_sync_and_media_models.dart';
import 'lan_sync_package_builder.dart';
import 'media_cleanup_delegate.dart';
import 'package_archive_codec.dart';
import 'package_import_entity_upserter.dart';
import 'package_preview_parser.dart';
import 'package_sync_helpers.dart';
import 'package_tombstone_and_map_importer.dart';

class _PreparedGrenadeWrite {
  final Grenade grenade;
  final bool isExisting;
  final MapLayer targetLayer;
  final bool layerChanged;
  final List<int> oldStepIds;
  final List<int> oldMediaIds;
  final List<({GrenadeStep step, List<StepMedia> medias})> stepsAndMedias;
  final Set<int> targetTagIds;
  final bool needsDefaultFavoriteFolder;
  final int targetMapId;

  const _PreparedGrenadeWrite({
    required this.grenade,
    required this.isExisting,
    required this.targetLayer,
    required this.layerChanged,
    required this.oldStepIds,
    required this.oldMediaIds,
    required this.stepsAndMedias,
    required this.targetTagIds,
    required this.needsDefaultFavoriteFolder,
    required this.targetMapId,
  });
}

class _PreparedGrenadeBatch {
  final List<_PreparedGrenadeWrite> writes;
  final List<MaterializedMediaRecord> newlyCreatedMedias;
  final Set<String> oldMediaPaths;
  final Set<int> candidateOldImpactGroupIds;
  final Map<int, List<({double x, double y})>> oldImpactCoordsByLayer;
  final int newCount;
  final int updatedCount;
  final int skippedCount;

  const _PreparedGrenadeBatch({
    required this.writes,
    required this.newlyCreatedMedias,
    required this.oldMediaPaths,
    required this.candidateOldImpactGroupIds,
    required this.oldImpactCoordsByLayer,
    required this.newCount,
    required this.updatedCount,
    required this.skippedCount,
  });

  static const empty = _PreparedGrenadeBatch(
    writes: <_PreparedGrenadeWrite>[],
    newlyCreatedMedias: <MaterializedMediaRecord>[],
    oldMediaPaths: <String>{},
    candidateOldImpactGroupIds: <int>{},
    oldImpactCoordsByLayer: <int, List<({double x, double y})>>{},
    newCount: 0,
    updatedCount: 0,
    skippedCount: 0,
  );
}

class PackageImportApplier {
  static final _importLock = KeyedReentrantLock<String>();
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

  static Future<T> _runSerializedForIsar<T>(
    Isar isar,
    Future<T> Function() action,
  ) =>
      _importLock.run(buildIsarLockKey(isar), action);

  Future<String> importFromPath(String filePath) {
    return runWithBeforeCloseDatabaseHook(() async {
      if (!isar.isOpen) return '数据库已关闭';
      await MapManagementService.flushRegisteredPendingDeletes(isar);
      if (!isar.isOpen) return '数据库已关闭';
      if (!filePath.toLowerCase().endsWith('.cs2pkg')) {
        return '请选择 .cs2pkg 格式的文件';
      }

      final PackagePreviewResult? preview;
      try {
        preview = await previewParser.previewPackage(filePath);
      } on IsarError {
        if (!isar.isOpen) return '数据库已关闭';
        rethrow;
      }
      if (!isar.isOpen) return '数据库已关闭';
      if (preview == null) return '文件格式错误或无数据';

      final selected = collectImportableGrenadeIds(preview);

      return importFromPreview(
        preview,
        selected,
        tagResolutions: const {},
        areaResolutions: const {},
      );
    });
  }

  Future<String> importFromPreview(
    PackagePreviewResult preview,
    Set<String> selectedUniqueIds, {
    Map<String, ImportTagConflictResolution> tagResolutions = const {},
    Map<String, ImportAreaConflictResolution> areaResolutions = const {},
    ImportPackageMode mode = ImportPackageMode.normal,
  }) {
    return _runSerializedForIsar(
      isar,
      () => _importFromPreviewInternal(
        preview,
        selectedUniqueIds,
        tagResolutions: tagResolutions,
        areaResolutions: areaResolutions,
        mode: mode,
      ),
    );
  }

  Future<String> _importFromPreviewInternal(
    PackagePreviewResult preview,
    Set<String> selectedUniqueIds, {
    Map<String, ImportTagConflictResolution> tagResolutions = const {},
    Map<String, ImportAreaConflictResolution> areaResolutions = const {},
    ImportPackageMode mode = ImportPackageMode.normal,
  }) {
    return runWithBeforeCloseDatabaseHook(() async {
      if (!isar.isOpen) return '数据库已关闭';
      await MapManagementService.flushRegisteredPendingDeletes(isar);
      if (!isar.isOpen) return '数据库已关闭';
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
      final hasLanSyncMetadataCalibration = mode == ImportPackageMode.lanSync &&
          preview.packageType == packageTypeLanSync &&
          (preview.tags.isNotEmpty ||
              preview.tagsByUuid.isNotEmpty ||
              preview.areas.isNotEmpty ||
              preview.favoriteFolders.isNotEmpty ||
              preview.impactGroups.isNotEmpty);
      if (!hasGrenadeSelection &&
          !hasMetadataChanges &&
          !hasTombstones &&
          !hasLanSyncMetadataCalibration) {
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
      final pendingOldMediaPathsToDelete = <String>{};
      final deferredEntitySideEffects = PendingEntityTombstoneSideEffects();
      var preparedGrenadeTombstones = PreparedGrenadeTombstones.empty;
      final pendingImpactGroupSnapshots = <DeletedImpactGroupSnapshot>[];
      final touchedDefaultFolders = <({String mapName, int updatedAtMs})>[];
      final localDefaultFolderTombstoneMsByMapNorm =
          await PackageTombstoneAndMapImporter
              .loadLocalDefaultFolderTombstoneMs();

      Future<String> runImportWithArchive(Archive? packageArchive) async {
        final shouldOpenPackageArchive =
            hasGrenadeSelection || preview.maps.isNotEmpty;
        if (shouldOpenPackageArchive && packageArchive == null) {
          return '文件格式错误或无数据';
        }
        if (!isar.isOpen) return '数据库已关闭';

        // 先验证并物化地图媒体并只读准备道具墓碑，避免归档损坏导致半落库
        final PreparedMapUpsertBatch preparedMaps;
        try {
          preparedMaps = await tombstoneAndMapImporter.prepareMapsForImport(
            preview,
            packageArchive: packageArchive,
            dataPath: dataPath,
            importedMediaPathCache: importedMediaPathCache,
            allowedMapNames: allowedMapNames,
          );
        } on IsarError {
          if (!isar.isOpen) return '数据库已关闭';
          rethrow;
        }
        var mapsCommitted = false;
        var hasCommittedUpserts = false;
        var areasCommitted = false;
        try {
          if (!isar.isOpen) return '数据库已关闭';
          var deferredEntityTombstones = const <PackageEntityTombstoneData>[];
          if (allowAppliedTombstones) {
            if (!isar.isOpen) return '数据库已关闭';
            preparedGrenadeTombstones =
                await tombstoneAndMapImporter.prepareGrenadeTombstones(
              preview,
              allowedMapNames: allowedMapNames,
            );
            if (!isar.isOpen) return '数据库已关闭';
            final validEntityTombstones =
                tombstoneAndMapImporter.prepareValidEntityTombstones(
              preview,
              allowedMapNames: allowedMapNames,
            );
            if (validEntityTombstones.isNotEmpty) {
              if (_needsPreUpsertEntityTombstones(
                preview,
                validEntityTombstones,
                selectedUniqueIds: selectedUniqueIds,
                selectedTagUuids: selectedTagUuids,
                hasGrenadeSelection: hasGrenadeSelection,
              )) {
                if (!isar.isOpen) return '数据库已关闭';
                // 前置墓碑独立提交事务后必须立即落盘黑名单与墓碑，避免后续中止导致状态分裂
                entityTombstoneResult =
                    await tombstoneAndMapImporter.applyEntityTombstones(
                  preview,
                  allowedMapNames: allowedMapNames,
                  selectedUniqueIds: selectedUniqueIds,
                );
                if (!isar.isOpen) return '数据库已关闭';
              } else {
                deferredEntityTombstones = validEntityTombstones;
              }
            }
          }

          if (!isar.isOpen) return '数据库已关闭';
          syncedMapCount = await tombstoneAndMapImporter.commitPreparedMaps(
            preparedMaps,
            deferredOldMediaPaths: pendingOldMediaPathsToDelete,
          );
          mapsCommitted = true;
          if (!isar.isOpen) return '数据库已关闭';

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
          hasCommittedUpserts = true;
          if (!isar.isOpen) return '数据库已关闭';

          await entityUpserter.upsertAreasForImport(
            preview,
            selectedTagUuids,
            tagIdByUuid: tagIdByUuid,
            areaResolutions: areaResolutions,
            allowedMapNames: allowedMapNames,
            areaSyncTagIds: areaSyncTagIds,
            onChangedCount: (count) => syncedAreaCount = count,
          );
          areasCommitted = true;
          if (!isar.isOpen) return '数据库已关闭';

          favoriteFolderIdByRef =
              await entityUpserter.upsertFavoriteFoldersForImport(
            preview,
            allowedMapNames: allowedMapNames,
            selectedUniqueIds: scopedSelectionIds,
            onChangedCount: (count) => syncedFavoriteFolderCount = count,
          );
          if (!isar.isOpen) return '数据库已关闭';

          impactGroupIdByRef = await entityUpserter.upsertImpactGroupsForImport(
            preview,
            allowedMapNames: allowedMapNames,
            selectedUniqueIds: scopedSelectionIds,
            onChangedCount: (count) => syncedImpactGroupCount = count,
          );
          if (!isar.isOpen) return '数据库已关闭';

          final preparedBatch = hasGrenadeSelection
              ? await _prepareGrenadeWrites(
                  preview,
                  selectedUniqueIds: selectedUniqueIds,
                  pendingDeletedGrenadeIds:
                      preparedGrenadeTombstones.deletedGrenadeIds,
                  packageArchive: packageArchive,
                  dataPath: dataPath,
                  importedMediaPathCache: importedMediaPathCache,
                  tagIdByUuid: tagIdByUuid,
                  favoriteFolderIdByRef: favoriteFolderIdByRef,
                  impactGroupIdByRef: impactGroupIdByRef,
                  mode: mode,
                )
              : _PreparedGrenadeBatch.empty;
          if (!isar.isOpen) {
            await PackageTombstoneAndMapImporter.rollbackMaterializedMedias(
              preparedBatch.newlyCreatedMedias,
              importedMediaPathCache,
            );
            return '数据库已关闭';
          }

          newCount = preparedBatch.newCount;
          updatedCount = preparedBatch.updatedCount;
          skippedCount = preparedBatch.skippedCount;

          final hasAtomicGrenadeWork =
              preparedGrenadeTombstones.grenadesToDelete.isNotEmpty ||
                  deferredEntityTombstones.isNotEmpty ||
                  preparedBatch.writes.isNotEmpty;
          if (hasAtomicGrenadeWork) {
            try {
              final commitResult = await _commitGrenadesAndTombstonesInTxn(
                preview,
                importFileName: importFileName,
                preparedBatch: preparedBatch,
                grenadesToDelete: preparedGrenadeTombstones.grenadesToDelete,
                deferredEntityTombstones: deferredEntityTombstones,
                selectedUniqueIds: selectedUniqueIds,
                allowedMapNames: allowedMapNames,
                outImportedGrenades: importedGrenades,
                outOldMediaPaths: pendingOldMediaPathsToDelete,
                outEntitySideEffects: deferredEntitySideEffects,
                outImpactGroupSnapshots: pendingImpactGroupSnapshots,
                localDefaultFolderTombstoneMsByMapNorm:
                    localDefaultFolderTombstoneMsByMapNorm,
                outTouchedDefaultFolders: touchedDefaultFolders,
              );
              tombstoneResult = (
                deletedCount: commitResult.grenadeTombstoneDeletedCount,
                skippedCount: preparedGrenadeTombstones.skippedCount,
              );
              if (deferredEntityTombstones.isNotEmpty) {
                entityTombstoneResult = commitResult.entityTombstoneResult;
              }
              pendingOldMediaPathsToDelete.addAll(preparedBatch.oldMediaPaths);
            } catch (_) {
              await PackageTombstoneAndMapImporter.rollbackMaterializedMedias(
                preparedBatch.newlyCreatedMedias,
                importedMediaPathCache,
              );
              rethrow;
            }
          } else {
            tombstoneResult = (
              deletedCount: 0,
              skippedCount: preparedGrenadeTombstones.skippedCount,
            );
          }
        } catch (e) {
          if (isar.isOpen &&
              mapsCommitted &&
              pendingOldMediaPathsToDelete.isNotEmpty) {
            await mediaCleanupDelegate
                .deleteMediaFilesIfUnused(pendingOldMediaPathsToDelete);
          }
          if (isar.isOpen && hasCommittedUpserts) {
            await _cleanupStaleTombstonesAfterImport(
              preview,
              importedGrenades: importedGrenades,
              allowedMapNames: allowedMapNames,
              selectedTagUuids: selectedTagUuids,
              tagIdByUuid: tagIdByUuid,
              favoriteFolderIdByRef: favoriteFolderIdByRef,
              impactGroupIdByRef: impactGroupIdByRef,
              cleanupAreas: areasCommitted,
              touchedDefaultFolders: touchedDefaultFolders,
            );
          }
          if (e is IsarError && !isar.isOpen) {
            return '数据库已关闭';
          }
          rethrow;
        } finally {
          if (!mapsCommitted && preparedMaps.newlyCreatedMedias.isNotEmpty) {
            await PackageTombstoneAndMapImporter.rollbackMaterializedMedias(
              preparedMaps.newlyCreatedMedias,
              importedMediaPathCache,
            );
          }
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
      if (!isar.isOpen) return '数据库已关闭';

      // 仅在全部数据库事务提交成功后，集中安全清理旧媒体并持久化外部墓碑状态
      if (pendingOldMediaPathsToDelete.isNotEmpty) {
        await mediaCleanupDelegate
            .deleteMediaFilesIfUnused(pendingOldMediaPathsToDelete);
      }
      if (!isar.isOpen) return '数据库已关闭';
      try {
        await tombstoneAndMapImporter
            .commitEntityTombstoneSideEffects(deferredEntitySideEffects);
        if (!isar.isOpen) return '数据库已关闭';
        await tombstoneAndMapImporter.persistPreparedGrenadeTombstones(
          preparedGrenadeTombstones.pendingByUniqueId,
        );
      } on IsarError {
        if (!isar.isOpen) return '数据库已关闭';
        rethrow;
      }
      if (!isar.isOpen) return '数据库已关闭';
      if (pendingImpactGroupSnapshots.isNotEmpty) {
        try {
          await recordDeletedImpactGroupTombstones(pendingImpactGroupSnapshots);
        } on MissingPluginException {
          // 忽略未挂载存储插件的纯本地测试环境
        }
      }

      await _cleanupStaleTombstonesAfterImport(
        preview,
        importedGrenades: importedGrenades,
        allowedMapNames: allowedMapNames,
        selectedTagUuids: selectedTagUuids,
        tagIdByUuid: tagIdByUuid,
        favoriteFolderIdByRef: favoriteFolderIdByRef,
        impactGroupIdByRef: impactGroupIdByRef,
        touchedDefaultFolders: touchedDefaultFolders,
      );
      if (!isar.isOpen) return '数据库已关闭';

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
    });
  }

  double? _clampOptionalUnitRatio(double? value) {
    if (value == null || !value.isFinite) return null;
    return value.clamp(0.0, 1.0).toDouble();
  }

  int _resolveImportedMediaType(Object? rawType, String savePath) {
    if (rawType is int &&
        (rawType == MediaType.image || rawType == MediaType.video)) {
      return rawType;
    }
    final ext = p.extension(savePath).toLowerCase();
    return trackedVideoExtensions.contains(ext)
        ? MediaType.video
        : MediaType.image;
  }

  void _sanitizeImportedGrenadeFields(Grenade g) {
    g.type = normalizeImportedGrenadeType(g.type);
    g.team = normalizeRoleTeam(g.team);
    g.xRatio = clampUnitRatio(g.xRatio);
    g.yRatio = clampUnitRatio(g.yRatio);
    g.impactXRatio = _clampOptionalUnitRatio(g.impactXRatio);
    g.impactYRatio = _clampOptionalUnitRatio(g.impactYRatio);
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

  String _entityTypeLabel(String type) => switch (type) {
        LanSyncEntityTombstoneType.tag => '标签',
        LanSyncEntityTombstoneType.area => '区域',
        LanSyncEntityTombstoneType.favoriteFolder => '收藏夹',
        LanSyncEntityTombstoneType.impactGroup => '爆点分组',
        _ => '对象',
      };

  Future<void> _cleanupOrphanedImpactGroupsInTxn(
    PackagePreviewResult preview, {
    required Set<int> candidateGroupIds,
    required Map<int, List<({double x, double y})>> oldImpactCoordsByLayer,
    required Set<String>? allowedMapNames,
    required bool ignorePreservedKeys,
    List<DeletedImpactGroupSnapshot>? outSnapshots,
  }) {
    if (candidateGroupIds.isEmpty && oldImpactCoordsByLayer.isEmpty) {
      return Future<void>.value();
    }
    final preservedSemanticKeys = ignorePreservedKeys
        ? const <String>{}
        : <String>{
            for (final group in preview.impactGroups)
              if (isMapNameAllowed(allowedMapNames, group.mapName))
                buildImpactGroupTombstoneKey(
                  mapName: group.mapName,
                  layerName: group.layerName,
                  type: group.type,
                  name: group.name,
                  impactXRatio: group.impactXRatio,
                  impactYRatio: group.impactYRatio,
                ),
          };
    return cleanupOrphanedImpactGroupsByCandidatesInTxn(
      isar: isar,
      candidateGroupIds: candidateGroupIds,
      oldImpactCoordsByLayer: oldImpactCoordsByLayer,
      preservedSemanticKeys: preservedSemanticKeys,
      outSnapshots: outSnapshots,
    );
  }

  Future<bool> _prepareLanSyncRefsOnGrenade(
    Grenade grenade,
    Map<String, dynamic> item, {
    required int targetMapId,
    required int targetLayerId,
    required Map<String, int> favoriteFolderIdByRef,
    required Map<String, int> impactGroupIdByRef,
    required ImportPackageMode mode,
    required bool isExisting,
  }) async {
    var needsDefaultFolder = false;

    final shouldPreserveLocalFavorite = mode == ImportPackageMode.normal &&
        isExisting &&
        item['isFavorite'] != true;
    if (!shouldPreserveLocalFavorite &&
        (item.containsKey('isFavorite') ||
            item.containsKey('favoriteFolderRef'))) {
      final isFavorite = item['isFavorite'] == true;
      final hasExplicitNonNullFolderRef =
          item.containsKey('favoriteFolderRef') &&
              item['favoriteFolderRef'] != null;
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

      if (mode == ImportPackageMode.normal &&
          isFavorite &&
          !hasExplicitNonNullFolderRef) {
        grenade.isFavorite = true;
        grenade.favoriteFolderId = (isExisting &&
                grenade.isFavorite &&
                grenade.favoriteFolderId != null)
            ? grenade.favoriteFolderId
            : null;
      } else {
        grenade.isFavorite = isFavorite && favoriteFolderId != null;
        grenade.favoriteFolderId = favoriteFolderId;
      }
    }

    if (grenade.isFavorite) {
      final currentFolder = grenade.favoriteFolderId == null
          ? null
          : await isar.favoriteFolders.get(grenade.favoriteFolderId!);
      if (currentFolder == null || currentFolder.mapId != targetMapId) {
        // 跨图更新或原收藏夹缺失时，延后至事务内归入目标地图默认收藏夹
        needsDefaultFolder = true;
      }
    } else if (grenade.favoriteFolderId != null) {
      grenade.favoriteFolderId = null;
    }

    if (item.containsKey('impactGroupRef')) {
      int? nextImpactGroupId;
      final ref = readImpactGroupRef(item);
      if (ref != null &&
          hasValidImpactPoint(grenade) &&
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
      grenade.impactGroupId = nextImpactGroupId;
    }

    if (grenade.impactGroupId != null) {
      if (!hasValidImpactPoint(grenade)) {
        grenade.impactGroupId = null;
      } else {
        final group = await isar.impactGroups.get(grenade.impactGroupId!);
        final isValidGroup = group != null &&
            group.type == grenade.type &&
            group.layerId == targetLayerId &&
            isWithinImpactGroupRadius(
              group,
              grenade.impactXRatio!,
              grenade.impactYRatio!,
            );
        if (!isValidGroup) {
          grenade.impactGroupId = null;
        }
      }
    }

    return needsDefaultFolder;
  }

  Future<Set<int>> _resolveTargetTagIds({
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
        final fallbackId =
            tagIdByUuid[uuid.trim().toLowerCase()] ?? tagIdByUuid[uuid];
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
    return targetTagIds;
  }

  Future<void> _alignRoleTagIdsForMap({
    required int targetMapId,
    required int normalizedTeam,
    required Set<int> targetTagIds,
    required Map<int, List<Tag>> roleTagsCache,
  }) async {
    var roleTags = roleTagsCache[targetMapId];
    if (roleTags == null) {
      final candidates = await isar.tags
          .filter()
          .mapIdEqualTo(targetMapId)
          .and()
          .dimensionEqualTo(TagDimension.role)
          .findAll();
      roleTags = candidates.where(isRoleTeamTag).toList()
        ..sort((a, b) {
          if (a.isSystem != b.isSystem) return a.isSystem ? -1 : 1;
          return a.id.compareTo(b.id);
        });
      roleTagsCache[targetMapId] = roleTags;
    }
    if (roleTags.isEmpty) return;
    final roleIds = {for (final tag in roleTags) tag.id};
    targetTagIds.removeWhere(roleIds.contains);
    final targetRoleTag = findRoleTagByTeam(roleTags, normalizedTeam);
    if (targetRoleTag != null) {
      targetTagIds.add(targetRoleTag.id);
    }
  }

  Future<List<({GrenadeStep step, List<StepMedia> medias})>>
      _prepareGrenadeStepsAndMedias(
    Map<String, dynamic> item,
    PackagePreviewResult preview,
    Archive? packageArchive,
    String dataPath,
    Map<String, String> importedMediaPathCache,
    List<MaterializedMediaRecord> createdMediasTracker,
  ) async {
    final orderedSteps =
        normalizeOrderedGrenadeSteps(readJsonList(item['steps']));
    final entries = <({GrenadeStep step, List<StepMedia> medias})>[];

    for (var stepIdx = 0; stepIdx < orderedSteps.length; stepIdx++) {
      final sItem = orderedSteps[stepIdx];
      final step = GrenadeStep(
        title: readJsonString(sItem['title']),
        description: readJsonString(sItem['description']),
        stepIndex: readJsonInt(sItem['index'], fallback: stepIdx),
      );
      final mediasList = normalizeOrderedStepMedias(
        readJsonList(sItem['medias']),
      );
      final mediasToCreate = <StepMedia>[];
      for (var mediaIdx = 0; mediaIdx < mediasList.length; mediaIdx++) {
        final mItem = mediasList[mediaIdx];
        final rawPath = readJsonString(mItem['path']);
        final savePath =
            await tombstoneAndMapImporter.materializePackageMediaFile(
          preview: preview,
          packageArchive: packageArchive,
          packageMediaPath: rawPath,
          dataPath: dataPath,
          importedMediaPathCache: importedMediaPathCache,
          createdMediasTracker: createdMediasTracker,
        );
        if (savePath != null) {
          final sortOrder = readJsonInt(mItem['sortOrder'], fallback: mediaIdx);
          mediasToCreate.add(StepMedia(
            localPath: savePath,
            type: _resolveImportedMediaType(mItem['type'], savePath),
            sortOrder: sortOrder,
          ));
        }
      }
      entries.add((step: step, medias: mediasToCreate));
    }
    return entries;
  }

  Future<_PreparedGrenadeBatch> _prepareGrenadeWrites(
    PackagePreviewResult preview, {
    required Set<String> selectedUniqueIds,
    required Set<int> pendingDeletedGrenadeIds,
    required Archive? packageArchive,
    required String dataPath,
    required Map<String, String> importedMediaPathCache,
    required Map<String, int> tagIdByUuid,
    required Map<String, int> favoriteFolderIdByRef,
    required Map<String, int> impactGroupIdByRef,
    required ImportPackageMode mode,
  }) async {
    final writes = <_PreparedGrenadeWrite>[];
    final newlyCreatedMedias = <MaterializedMediaRecord>[];
    final oldMediaPaths = <String>{};
    final candidateOldImpactGroupIds = <int>{};
    final oldImpactCoordsByLayer = <int, List<({double x, double y})>>{};
    final roleTagsCache = <int, List<Tag>>{};
    var newCount = 0;
    var updatedCount = 0;
    var skippedCount = 0;

    try {
      final candidates = <({
        Map<String, dynamic> item,
        GameMap map,
        MapLayer layer,
        String? importedUniqueId,
        List<String> tagUuids,
        Grenade? existing,
        int updatedAtMs,
      })>[];
      final candidateIndexByKey = <String, int>{};

      for (final mapGrenades in preview.grenadesByMap.values) {
        for (final previewItem in mapGrenades) {
          if (!selectedUniqueIds.contains(previewItem.uniqueId)) continue;

          final item = previewItem.rawData;
          final lookup = parseImportedGrenadeLookupFields(
            item,
            fallbackMapName: previewItem.mapName,
            fallbackLayerName: previewItem.layerName,
            fallbackTitle: previewItem.title,
          );

          final map = await findGameMapByNameIgnoreCase(isar, lookup.mapName);
          if (map == null) continue;

          final layer =
              await resolveTargetLayerForImport(map, lookup.layerName);
          if (layer == null) continue;

          final importedUniqueId = lookup.importedUniqueId;
          final tagUuids = readTagUuids(item);

          final matched = await findExistingGrenadeForImport(
            isar,
            layer,
            importedUniqueId: importedUniqueId,
            title: lookup.title,
            xRatio: lookup.xRatio,
            yRatio: lookup.yRatio,
          );
          final existing =
              (matched != null && pendingDeletedGrenadeIds.contains(matched.id))
                  ? null
                  : matched;

          if (existing != null &&
              !await lanSyncBuilder.shouldImportGrenadeOverLocal(
                existing,
                item,
                preview.packageFileHashes,
                availableArchiveFiles: preview.packageFileSizes.keys.toSet(),
                mode: mode,
              )) {
            skippedCount++;
            continue;
          }

          final updatedAtMs = readComparableTimestampMs(item['updatedAt']);
          final candidate = (
            item: item,
            map: map,
            layer: layer,
            importedUniqueId: importedUniqueId,
            tagUuids: tagUuids,
            existing: existing,
            updatedAtMs: updatedAtMs,
          );
          final dedupKey = existing != null
              ? 'e:${existing.id}'
              : (importedUniqueId != null ? 'n:$importedUniqueId' : null);
          if (dedupKey != null && candidateIndexByKey.containsKey(dedupKey)) {
            skippedCount++;
            final prevIdx = candidateIndexByKey[dedupKey]!;
            if (updatedAtMs >= candidates[prevIdx].updatedAtMs) {
              candidates[prevIdx] = candidate;
            }
            continue;
          }
          if (dedupKey != null) {
            candidateIndexByKey[dedupKey] = candidates.length;
          }
          candidates.add(candidate);
        }
      }

      for (final candidate in candidates) {
        final item = candidate.item;
        final map = candidate.map;
        final layer = candidate.layer;
        final importedUniqueId = candidate.importedUniqueId;
        final tagUuids = candidate.tagUuids;
        final existing = candidate.existing;
        final isExisting = existing != null;

        var layerChanged = true;
        var oldStepIds = const <int>[];
        var oldMediaIds = const <int>[];
        if (isExisting) {
          if (existing.impactGroupId != null) {
            candidateOldImpactGroupIds.add(existing.impactGroupId!);
          }
          await existing.layer.load();
          final oldLayerId = existing.layer.value?.id;
          if (oldLayerId != null && hasValidImpactPoint(existing)) {
            oldImpactCoordsByLayer.putIfAbsent(oldLayerId, () => []).add((
              x: existing.impactXRatio!,
              y: existing.impactYRatio!,
            ));
          }
          layerChanged = oldLayerId != layer.id;

          final collectedStepIds = <int>[];
          final collectedMediaIds = <int>[];
          await existing.steps.load();
          for (final step in existing.steps) {
            collectedStepIds.add(step.id);
            await step.medias.load();
            for (final media in step.medias) {
              collectedMediaIds.add(media.id);
              final path = media.localPath.trim();
              if (path.isNotEmpty) {
                oldMediaPaths.add(path);
              }
            }
          }
          oldStepIds = collectedStepIds;
          oldMediaIds = collectedMediaIds;
        }

        final stepsAndMedias = await _prepareGrenadeStepsAndMedias(
          item,
          preview,
          packageArchive,
          dataPath,
          importedMediaPathCache,
          newlyCreatedMedias,
        );

        final Grenade grenade;
        if (isExisting) {
          existing.title =
              readJsonString(item['title'], fallback: existing.title);
          existing.type = normalizeImportedGrenadeType(
            readOptionalJsonInt(item['type']),
            fallback: existing.type,
          );
          existing.team = normalizeRoleTeam(
            readJsonInt(item['team'], fallback: existing.team),
          );
          existing.hasLocalEdits = false;
          existing.isImported = true;
          existing.xRatio = clampUnitRatio(
            readOptionalJsonDouble(item['x']),
            fallback: existing.xRatio,
          );
          existing.yRatio = clampUnitRatio(
            readOptionalJsonDouble(item['y']),
            fallback: existing.yRatio,
          );
          final updatedAtMs = readComparableTimestampMs(item['updatedAt']);
          existing.updatedAt = DateTime.fromMillisecondsSinceEpoch(updatedAtMs);
          existing.isNewImport = true;
          grenade = existing;
        } else {
          final createdAtMs = readComparableTimestampMs(item['createdAt']);
          final updatedAtMs = item['updatedAt'] == null
              ? createdAtMs
              : readComparableTimestampMs(item['updatedAt']);
          grenade = Grenade(
            title: readJsonString(item['title']),
            type:
                normalizeImportedGrenadeType(readOptionalJsonInt(item['type'])),
            team: normalizeRoleTeam(
              readJsonInt(item['team'], fallback: TeamType.all),
            ),
            xRatio: clampUnitRatio(readOptionalJsonDouble(item['x'])),
            yRatio: clampUnitRatio(readOptionalJsonDouble(item['y'])),
            isNewImport: true,
            hasLocalEdits: false,
            isImported: true,
            uniqueId: (importedUniqueId != null && importedUniqueId.isNotEmpty)
                ? importedUniqueId
                : const Uuid().v4(),
            created: DateTime.fromMillisecondsSinceEpoch(createdAtMs),
            updated: DateTime.fromMillisecondsSinceEpoch(updatedAtMs),
          );
        }

        grenade.author = readOptionalJsonString(item['author']);
        grenade.sourceUrl = readOptionalJsonString(item['sourceUrl']);
        grenade.sourceNote = readOptionalJsonString(item['sourceNote']);
        if (item.containsKey('description')) {
          grenade.description = readOptionalJsonString(item['description']);
        }
        grenade.impactXRatio = _clampOptionalUnitRatio(
          readOptionalJsonDouble(item['impactX']),
        );
        grenade.impactYRatio = _clampOptionalUnitRatio(
          readOptionalJsonDouble(item['impactY']),
        );
        grenade.impactAreaStrokes =
            readOptionalJsonString(item['impactAreaStrokes']);
        _sanitizeImportedGrenadeFields(grenade);

        final targetTagIds = await _resolveTargetTagIds(
          mapName: map.name,
          targetMapId: map.id,
          tagUuids: tagUuids,
          tagIdByUuid: tagIdByUuid,
        );
        await _alignRoleTagIdsForMap(
          targetMapId: map.id,
          normalizedTeam: grenade.team,
          targetTagIds: targetTagIds,
          roleTagsCache: roleTagsCache,
        );
        final needsDefaultFolder = await _prepareLanSyncRefsOnGrenade(
          grenade,
          item,
          targetMapId: map.id,
          targetLayerId: layer.id,
          favoriteFolderIdByRef: favoriteFolderIdByRef,
          impactGroupIdByRef: impactGroupIdByRef,
          mode: mode,
          isExisting: isExisting,
        );

        writes.add(_PreparedGrenadeWrite(
          grenade: grenade,
          isExisting: isExisting,
          targetLayer: layer,
          layerChanged: layerChanged,
          oldStepIds: oldStepIds,
          oldMediaIds: oldMediaIds,
          stepsAndMedias: stepsAndMedias,
          targetTagIds: targetTagIds,
          needsDefaultFavoriteFolder: needsDefaultFolder,
          targetMapId: map.id,
        ));
        if (isExisting) {
          updatedCount++;
        } else {
          newCount++;
        }
      }
      return _PreparedGrenadeBatch(
        writes: writes,
        newlyCreatedMedias: newlyCreatedMedias,
        oldMediaPaths: oldMediaPaths,
        candidateOldImpactGroupIds: candidateOldImpactGroupIds,
        oldImpactCoordsByLayer: oldImpactCoordsByLayer,
        newCount: newCount,
        updatedCount: updatedCount,
        skippedCount: skippedCount,
      );
    } catch (_) {
      await PackageTombstoneAndMapImporter.rollbackMaterializedMedias(
        newlyCreatedMedias,
        importedMediaPathCache,
      );
      rethrow;
    }
  }

  bool _needsPreUpsertEntityTombstones(
    PackagePreviewResult preview,
    List<PackageEntityTombstoneData> validTombstones, {
    required Set<String> selectedUniqueIds,
    required Set<String> selectedTagUuids,
    required bool hasGrenadeSelection,
  }) {
    if (preview.tags.isNotEmpty ||
        preview.tagsByUuid.isNotEmpty ||
        preview.areas.isNotEmpty ||
        preview.favoriteFolders.isNotEmpty ||
        preview.impactGroups.isNotEmpty) {
      return true;
    }
    var hasFavoriteFolderTombstone = false;
    for (final tomb in validTombstones) {
      final type = tomb.entityType.trim();
      if (type == LanSyncEntityTombstoneType.tag ||
          type == LanSyncEntityTombstoneType.area) {
        final tagUuid = readTrimmedJsonString(tomb.payload['tagUuid']);
        if (tagUuid.isNotEmpty && selectedTagUuids.contains(tagUuid)) {
          return true;
        }
      } else if (type == LanSyncEntityTombstoneType.favoriteFolder) {
        hasFavoriteFolderTombstone = true;
      }
    }
    if (!hasGrenadeSelection) return false;
    for (final mapItems in preview.grenadesByMap.values) {
      for (final item in mapItems) {
        if (!selectedUniqueIds.contains(item.uniqueId)) continue;
        if (preview.schemaVersion >= 3 &&
            (readFavoriteFolderRef(item.rawData) != null ||
                readImpactGroupRef(item.rawData) != null)) {
          return true;
        }
        if (hasFavoriteFolderTombstone && item.rawData['isFavorite'] == true) {
          return true;
        }
      }
    }
    return false;
  }

  Future<
      ({
        int grenadeTombstoneDeletedCount,
        EntityTombstoneApplyResult entityTombstoneResult,
      })> _commitGrenadesAndTombstonesInTxn(
    PackagePreviewResult preview, {
    required String importFileName,
    required _PreparedGrenadeBatch preparedBatch,
    required List<Grenade> grenadesToDelete,
    required List<PackageEntityTombstoneData> deferredEntityTombstones,
    required Set<String> selectedUniqueIds,
    required Set<String>? allowedMapNames,
    required List<Grenade> outImportedGrenades,
    required Set<String> outOldMediaPaths,
    required PendingEntityTombstoneSideEffects outEntitySideEffects,
    required List<DeletedImpactGroupSnapshot> outImpactGroupSnapshots,
    Map<String, int> localDefaultFolderTombstoneMsByMapNorm = const {},
    List<({String mapName, int updatedAtMs})>? outTouchedDefaultFolders,
  }) async {
    var tombstoneDeletedCount = 0;
    var entityTombstoneResult = const EntityTombstoneApplyResult(
      deletedCount: 0,
      skippedCount: 0,
    );
    final tombstoneMediaPaths = <String>{};
    final tombstoneCandidateGroupIds = <int>{};
    final tombstoneImpactCoordsByLayer = <int, List<({double x, double y})>>{};
    final defaultFolderCache = <int, FavoriteFolder>{};
    final committedGrenades = <Grenade>[];

    await isar.writeTxn(() async {
      if (deferredEntityTombstones.isNotEmpty) {
        entityTombstoneResult =
            await tombstoneAndMapImporter.applyEntityTombstonesInTxn(
          preview,
          deferredEntityTombstones,
          allowedMapNames: allowedMapNames,
          selectedUniqueIds: selectedUniqueIds,
          localDefaultFolderTombstoneMsByMapNorm:
              localDefaultFolderTombstoneMsByMapNorm,
          outSideEffects: outEntitySideEffects,
        );
      }

      for (final grenade in grenadesToDelete) {
        if (await mediaCleanupDelegate.deleteGrenadeCascadeInTxn(
          grenade,
          outMediaPaths: tombstoneMediaPaths,
          outCandidateGroupIds: tombstoneCandidateGroupIds,
          outImpactCoordsByLayer: tombstoneImpactCoordsByLayer,
        )) {
          tombstoneDeletedCount++;
        }
      }

      for (final entry in preparedBatch.writes) {
        final g = entry.grenade;
        if (entry.needsDefaultFavoriteFolder) {
          final targetMap = await isar.gameMaps.get(entry.targetMapId);
          final minAfterMs = targetMap == null
              ? null
              : localDefaultFolderTombstoneMsByMapNorm[
                  normalizeMapNameKey(targetMap.name)];
          final defaultFolder = await getOrCreateDefaultFolderInTxn(
            isar,
            entry.targetMapId,
            cacheByMapId: defaultFolderCache,
            minStrictlyAfterMs: minAfterMs,
          );
          g.favoriteFolderId = defaultFolder.id;
          if (targetMap != null) {
            outTouchedDefaultFolders?.add((
              mapName: targetMap.name,
              updatedAtMs: defaultFolder.updatedAt.millisecondsSinceEpoch,
            ));
          }
        }
        if (deferredEntityTombstones.isNotEmpty) {
          if (g.impactGroupId != null &&
              await isar.impactGroups.get(g.impactGroupId!) == null) {
            g.impactGroupId = null;
          }
          if (!entry.needsDefaultFavoriteFolder &&
              g.favoriteFolderId != null &&
              await isar.favoriteFolders.get(g.favoriteFolderId!) == null) {
            final persisted =
                entry.isExisting ? await isar.grenades.get(g.id) : null;
            if (persisted != null &&
                persisted.isFavorite &&
                persisted.favoriteFolderId != null &&
                await isar.favoriteFolders.get(persisted.favoriteFolderId!) !=
                    null) {
              g.isFavorite = true;
              g.favoriteFolderId = persisted.favoriteFolderId;
            } else {
              g.isFavorite = false;
              g.favoriteFolderId = null;
            }
          }
        }
        await isar.grenades.put(g);
        if (!entry.isExisting || entry.layerChanged) {
          g.layer.value = entry.targetLayer;
          await g.layer.save();
        }
        if (entry.isExisting) {
          if (entry.oldMediaIds.isNotEmpty) {
            await isar.stepMedias.deleteAll(entry.oldMediaIds);
          }
          if (entry.oldStepIds.isNotEmpty) {
            await isar.grenadeSteps.deleteAll(entry.oldStepIds);
          }
          g.steps.clear();
          await isar.grenadeTags.filter().grenadeIdEqualTo(g.id).deleteAll();
        }
        await _writePreparedStepsAndMediasInTxn(g, entry.stepsAndMedias);
        var aliveTagIds = entry.targetTagIds;
        if (deferredEntityTombstones.isNotEmpty && aliveTagIds.isNotEmpty) {
          aliveTagIds = {
            for (final tagId in aliveTagIds)
              if (await isar.tags.get(tagId) != null) tagId,
          };
        }
        if (aliveTagIds.isNotEmpty) {
          await isar.grenadeTags.putAll([
            for (final tagId in aliveTagIds)
              GrenadeTag(grenadeId: g.id, tagId: tagId),
          ]);
        }
        committedGrenades.add(g);
      }

      if (tombstoneCandidateGroupIds.isNotEmpty ||
          tombstoneImpactCoordsByLayer.isNotEmpty) {
        await _cleanupOrphanedImpactGroupsInTxn(
          preview,
          candidateGroupIds: tombstoneCandidateGroupIds,
          oldImpactCoordsByLayer: tombstoneImpactCoordsByLayer,
          allowedMapNames: allowedMapNames,
          ignorePreservedKeys: true,
        );
      }

      if (preparedBatch.candidateOldImpactGroupIds.isNotEmpty ||
          preparedBatch.oldImpactCoordsByLayer.isNotEmpty) {
        await _cleanupOrphanedImpactGroupsInTxn(
          preview,
          candidateGroupIds: preparedBatch.candidateOldImpactGroupIds,
          oldImpactCoordsByLayer: preparedBatch.oldImpactCoordsByLayer,
          allowedMapNames: allowedMapNames,
          ignorePreservedKeys: false,
          outSnapshots: outImpactGroupSnapshots,
        );
      }

      if (committedGrenades.isNotEmpty) {
        final importedIds = committedGrenades
            .map((e) => e.id)
            .where((id) => id > 0)
            .toList(growable: false);
        final history = ImportHistory(
          fileName: importFileName,
          importedAt: DateTime.now(),
          newCount: preparedBatch.newCount,
          updatedCount: preparedBatch.updatedCount,
          skippedCount: preparedBatch.skippedCount,
        );
        await isar.importHistorys.put(history);
        final savedGrenades = await isar.grenades.getAll(importedIds);
        history.grenades.addAll(savedGrenades.whereType<Grenade>());
        await history.grenades.save();
      }
    });

    outOldMediaPaths.addAll(tombstoneMediaPaths);
    outImportedGrenades.addAll(committedGrenades);
    return (
      grenadeTombstoneDeletedCount: tombstoneDeletedCount,
      entityTombstoneResult: entityTombstoneResult,
    );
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

  Future<void> _cleanupStaleTombstonesAfterImport(
    PackagePreviewResult preview, {
    required List<Grenade> importedGrenades,
    required Set<String>? allowedMapNames,
    required Set<String> selectedTagUuids,
    required Map<String, int> tagIdByUuid,
    required Map<String, int> favoriteFolderIdByRef,
    required Map<String, int> impactGroupIdByRef,
    bool cleanupAreas = true,
    Iterable<({String mapName, int updatedAtMs})> touchedDefaultFolders =
        const [],
  }) async {
    if (!isar.isOpen) return;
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

    if (!isar.isOpen) return;
    final staleTargets = <({
      String entityType,
      String entityKey,
      String mapName,
      int updatedAtMs,
    })>[];

    void addEntityCleanupKey({
      required String entityType,
      required String entityKey,
      required String mapName,
      required int updatedAtMs,
    }) {
      staleTargets.add((
        entityType: entityType,
        entityKey: entityKey,
        mapName: mapName,
        updatedAtMs: updatedAtMs,
      ));
    }

    final mapByName = <String, GameMap>{};
    final layerIndexByNormMap = <String, PackageLayerIndex>{};
    Future<GameMap?> resolveMapWithLayers(String mapName) async {
      if (!isar.isOpen) return null;
      final normMap = normalizeMapNameKey(mapName);
      if (normMap.isEmpty) return null;
      final existing = mapByName[normMap];
      if (existing != null) return existing;
      final map = await findGameMapByNameIgnoreCase(isar, mapName);
      if (!isar.isOpen) return null;
      if (map != null) {
        mapByName[normMap] = map;
        layerIndexByNormMap[normMap] = await PackageLayerIndex.build([map]);
      }
      return map;
    }

    try {
      final normalizedSelectedTagUuids = selectedTagUuids
          .map(normalizeTagUuid)
          .where((e) => e.isNotEmpty)
          .toSet();
      final scopedTags = collectScopedImportTags(
        preview,
        selectedTagUuids,
        allowedMapNames: allowedMapNames,
      );
      final localTagById = <int, Tag>{};
      for (final shared in scopedTags) {
        if (!isar.isOpen) return;
        final mapName = shared.mapName.trim();
        final tagUuid = shared.tagUuid.trim();
        final scopedId = tagIdByUuid[scopedTagUuidKey(mapName, tagUuid)];
        final tagId =
            scopedId ?? lookupScopedTagMapValue(tagIdByUuid, mapName, tagUuid);
        if (tagId == null) continue;
        final localTag = localTagById[tagId] ?? await isar.tags.get(tagId);
        if (!isar.isOpen) return;
        if (localTag == null) continue;
        if (scopedId == null) {
          final map = await resolveMapWithLayers(mapName);
          if (!isar.isOpen) return;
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

      if (cleanupAreas) {
        for (final area in preview.areas) {
          if (!isar.isOpen) return;
          final mapName = area.mapName.trim();
          if (!isMapNameAllowed(allowedMapNames, mapName)) {
            continue;
          }
          final tagUuid = area.tagUuid.trim();
          if (mapName.isEmpty ||
              tagUuid.isEmpty ||
              !normalizedSelectedTagUuids.contains(normalizeTagUuid(tagUuid))) {
            continue;
          }
          final tagId = lookupScopedTagMapValue(tagIdByUuid, mapName, tagUuid);
          if (tagId == null) continue;
          final localTag = localTagById[tagId] ?? await isar.tags.get(tagId);
          if (!isar.isOpen) return;
          final map = await resolveMapWithLayers(mapName);
          if (!isar.isOpen) return;
          final layerId = layerIndexByNormMap[normalizeMapNameKey(mapName)]
              ?.resolveId(mapName, area.layerName);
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
          if (!isar.isOpen) return;
          if (sameLayer.isEmpty) continue;
          final maxUpdatedAtMs =
              selectLatestMapArea(sameLayer).updatedAt.millisecondsSinceEpoch;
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
      }

      for (final folder in preview.favoriteFolders) {
        if (!isar.isOpen) return;
        final mapName = folder.mapName.trim();
        if (!isMapNameAllowed(allowedMapNames, mapName)) {
          continue;
        }
        final nameKey = effectiveFolderNameKey(folder.name, folder.nameKey);
        if (mapName.isEmpty || nameKey.isEmpty) continue;
        final refKey = favoriteFolderRefKey(mapName: mapName, nameKey: nameKey);
        final folderId = favoriteFolderIdByRef[refKey];
        if (folderId == null) continue;
        final localFolder = await isar.favoriteFolders.get(folderId);
        if (!isar.isOpen) return;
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

      final defaultFolderKey =
          normalizeFolderNameKey(FavoriteFolderService.defaultFolderName);
      for (final touched in touchedDefaultFolders) {
        final trimmedMap = touched.mapName.trim();
        if (trimmedMap.isEmpty) continue;
        addEntityCleanupKey(
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          entityKey: buildFavoriteFolderTombstoneKey(
            mapName: trimmedMap,
            nameKey: defaultFolderKey,
          ),
          mapName: trimmedMap,
          updatedAtMs: touched.updatedAtMs,
        );
      }

      for (final group in preview.impactGroups) {
        if (!isar.isOpen) return;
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
        if (!isar.isOpen) return;
        if (localGroup == null) continue;
        addEntityCleanupKey(
          entityType: LanSyncEntityTombstoneType.impactGroup,
          entityKey: semanticKey,
          mapName: mapName,
          updatedAtMs: localGroup.updatedAt.millisecondsSinceEpoch,
        );
      }
    } on IsarError catch (e) {
      if (!isClosedIsarError(e, isar)) rethrow;
      return;
    }

    if (!isar.isOpen) return;
    if (staleTargets.isNotEmpty) {
      try {
        await store.removeStaleEntityTombstones(staleTargets);
      } on MissingPluginException {
        // 忽略未挂载 SharedPreferences 插件的纯本地测试环境
      }
    }
  }
}
