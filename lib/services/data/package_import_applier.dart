import 'dart:async';

import 'package:archive/archive_io.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../main.dart' show globalWindowService, sendOverlayCommand;
import '../../models.dart';
import '../../models/grenade_tag.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../../widgets/tag_editor/tag_role_helpers.dart';
import '../favorite_folder_service.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../lan_sync/store/lan_sync_store_codec.dart';
import '../map_management_service.dart';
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
  static final Map<String, Future<void>> _importQueues = {};
  static const Object _importLockZoneKey = #packageImportLock;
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

  static String _buildIsarImportLockKey(Isar isar) {
    try {
      return '${isar.name}::${isar.directory ?? ''}';
    } catch (_) {
      return '${identityHashCode(isar)}';
    }
  }

  // 按 Isar 实例串行化导入流程，支持同调用链 Zone 重入且异常不阻塞后续任务
  static Future<T> _runSerializedForIsar<T>(
    Isar isar,
    Future<T> Function() action,
  ) {
    final key = _buildIsarImportLockKey(isar);
    final heldKeys = Zone.current[_importLockZoneKey] as Set<String>?;
    if (heldKeys != null && heldKeys.contains(key)) {
      return action();
    }
    final previous = _importQueues[key] ?? Future<void>.value();
    final completer = Completer<void>();
    _importQueues[key] = completer.future;

    return (() async {
      try {
        await previous;
      } catch (_) {}
      try {
        return await runZoned(
          action,
          zoneValues: {
            _importLockZoneKey: <String>{...?heldKeys, key},
          },
        );
      } finally {
        if (identical(_importQueues[key], completer.future)) {
          _importQueues.remove(key);
        }
        if (!completer.isCompleted) {
          completer.complete();
        }
      }
    })();
  }

  static Future<T> _runWithBeforeCloseDatabaseGuard<T>(
    Future<T> Function() action,
  ) async {
    final completer = Completer<void>();
    final windowService = globalWindowService;
    Future<void> waitBeforeCloseHook() => completer.future;
    windowService?.addBeforeCloseDatabaseHook(waitBeforeCloseHook);
    try {
      return await action();
    } finally {
      if (!completer.isCompleted) {
        completer.complete();
      }
      windowService?.removeBeforeCloseDatabaseHook(waitBeforeCloseHook);
    }
  }

  Future<String> importData() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择要导入的 .cs2pkg 文件',
    );
    if (result == null || result.files.isEmpty) return '取消导入';

    final filePath = result.files.first.path?.trim();
    if (filePath == null || filePath.isEmpty) return '无法获取文件路径';
    return importFromPath(filePath);
  }

  Future<String> importFromPath(String filePath) {
    return _runWithBeforeCloseDatabaseGuard(() async {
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
    return _runWithBeforeCloseDatabaseGuard(() async {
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
    final pendingOldMediaPathsToDelete = <String>{};
    final deferredEntitySideEffects = PendingEntityTombstoneSideEffects();
    var preparedGrenadeTombstones = PreparedGrenadeTombstones.empty;
    final pendingImpactGroupTombstones = <LanSyncEntityTombstoneEntry>[];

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
        if (!isar.isOpen) {
          if (preparedMaps.newlyCreatedMedias.isNotEmpty) {
            await PackageTombstoneAndMapImporter.rollbackMaterializedMedias(
              preparedMaps.newlyCreatedMedias,
              importedMediaPathCache,
            );
          }
          return '数据库已关闭';
        }
        var mapsCommitted = false;
        var hasCommittedUpserts = false;
        var areasCommitted = false;
        try {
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
                outImpactGroupTombstones: pendingImpactGroupTombstones,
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
          if (!mapsCommitted && preparedMaps.newlyCreatedMedias.isNotEmpty) {
            await PackageTombstoneAndMapImporter.rollbackMaterializedMedias(
              preparedMaps.newlyCreatedMedias,
              importedMediaPathCache,
            );
          }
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
            );
          }
          if (e is IsarError && !isar.isOpen) {
            return '数据库已关闭';
          }
          rethrow;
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
      if (pendingImpactGroupTombstones.isNotEmpty) {
        try {
          await LanSyncLocalStore()
              .upsertEntityTombstones(pendingImpactGroupTombstones);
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

  double _clampUnitRatio(double? value, {double fallback = 0.0}) {
    if (value == null || !value.isFinite) {
      return fallback.isFinite ? fallback.clamp(0.0, 1.0).toDouble() : 0.0;
    }
    return value.clamp(0.0, 1.0).toDouble();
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
    g.team = normalizeRoleTeam(g.team);
    g.xRatio = _clampUnitRatio(g.xRatio);
    g.yRatio = _clampUnitRatio(g.yRatio);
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

  Future<void> _cleanupOrphanedImpactGroupsInTxn(
    PackagePreviewResult preview, {
    required Set<int> candidateGroupIds,
    required Map<int, List<({double x, double y})>> oldImpactCoordsByLayer,
    required Set<String>? allowedMapNames,
    required bool ignorePreservedKeys,
    List<LanSyncEntityTombstoneEntry>? outTombstones,
  }) async {
    if (candidateGroupIds.isEmpty && oldImpactCoordsByLayer.isEmpty) return;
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
    final affectedLayerIds = <int>{...oldImpactCoordsByLayer.keys};
    if (candidateGroupIds.isNotEmpty) {
      final referencedGroups =
          await isar.impactGroups.getAll(candidateGroupIds.toList());
      for (final group in referencedGroups) {
        if (group != null) {
          affectedLayerIds.add(group.layerId);
        }
      }
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    for (final layerId in affectedLayerIds) {
      final layer = await isar.mapLayers.get(layerId);
      if (layer == null) continue;
      await layer.map.load();
      final map = layer.map.value;
      final layerGroups =
          await isar.impactGroups.filter().layerIdEqualTo(layerId).findAll();
      if (layerGroups.isEmpty) continue;
      final oldCoords = oldImpactCoordsByLayer[layerId] ?? const [];
      final candidates = layerGroups.where((group) {
        if (map != null && map.name.trim().isNotEmpty) {
          final semanticKey = buildImpactGroupTombstoneKey(
            mapName: map.name,
            layerName: layer.name,
            type: group.type,
            name: group.name,
            impactXRatio: group.impactXRatio,
            impactYRatio: group.impactYRatio,
          );
          if (preservedSemanticKeys.contains(semanticKey)) {
            return false;
          }
        }
        if (candidateGroupIds.contains(group.id)) return true;
        return oldCoords.any(
          (pt) => _isWithinImpactGroupRadius(group, pt.x, pt.y),
        );
      }).toList(growable: false);
      if (candidates.isEmpty) continue;

      final remainingLayerGrenades = await isar.grenades
          .filter()
          .layer((q) => q.idEqualTo(layerId))
          .findAll();
      final groupsToDelete = <ImpactGroup>[];
      for (final group in candidates) {
        final refCount = await isar.grenades
            .filter()
            .impactGroupIdEqualTo(group.id)
            .count();
        if (refCount > 0) continue;
        final hasSurvivingImpactNearby = remainingLayerGrenades.any((g) {
          if (g.type == GrenadeType.wallbang) return false;
          final gx = g.impactXRatio;
          final gy = g.impactYRatio;
          if (gx == null || gy == null) return false;
          return _isWithinImpactGroupRadius(group, gx, gy);
        });
        if (!hasSurvivingImpactNearby) {
          groupsToDelete.add(group);
        }
      }
      if (groupsToDelete.isEmpty) continue;

      final deleteIdSet = groupsToDelete.map((g) => g.id).toSet();
      if (outTombstones != null &&
          map != null &&
          map.name.trim().isNotEmpty) {
        final survivingSemanticKeys = <String>{
          for (final other in layerGroups)
            if (!deleteIdSet.contains(other.id))
              buildImpactGroupTombstoneKey(
                mapName: map.name,
                layerName: layer.name,
                type: other.type,
                name: other.name,
                impactXRatio: other.impactXRatio,
                impactYRatio: other.impactYRatio,
              ),
        };
        for (final group in groupsToDelete) {
          final entityKey = buildImpactGroupTombstoneKey(
            mapName: map.name,
            layerName: layer.name,
            type: group.type,
            name: group.name,
            impactXRatio: group.impactXRatio,
            impactYRatio: group.impactYRatio,
          );
          if (survivingSemanticKeys.contains(entityKey)) continue;
          outTombstones.add(LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.impactGroup,
            entityKey: entityKey,
            mapName: map.name,
            deletedAt: nowMs,
            payload: {
              'name': group.name,
              'layerName': layer.name,
              'type': group.type,
              'impactXRatio': group.impactXRatio,
              'impactYRatio': group.impactYRatio,
            },
          ));
        }
      }
      await isar.impactGroups.deleteAll(deleteIdSet.toList());
    }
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
        grenade.favoriteFolderId =
            (isExisting && grenade.isFavorite && grenade.favoriteFolderId != null)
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
      grenade.impactGroupId = nextImpactGroupId;
    }

    if (grenade.impactGroupId != null) {
      if (grenade.type == GrenadeType.wallbang ||
          grenade.impactXRatio == null ||
          grenade.impactYRatio == null) {
        grenade.impactGroupId = null;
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
      for (final mapGrenades in preview.grenadesByMap.values) {
        for (final previewItem in mapGrenades) {
          if (!selectedUniqueIds.contains(previewItem.uniqueId)) continue;

          final item = previewItem.rawData;
          final rawMapName =
              readJsonString(item['mapName'], fallback: previewItem.mapName)
                  .trim();
          final mapName = rawMapName.isEmpty ? 'Unknown' : rawMapName;
          final rawLayerName = readJsonString(
            item['layerName'],
            fallback: previewItem.layerName,
          ).trim();
          final layerName = rawLayerName.isEmpty ? 'Default' : rawLayerName;

          final map = await findGameMapByNameIgnoreCase(isar, mapName);
          if (map == null) continue;

          final layer = await resolveTargetLayerForImport(map, layerName);
          if (layer == null) continue;

          final rawUniqueId = readTrimmedJsonString(item['uniqueId']);
          final importedUniqueId = rawUniqueId.isEmpty ? null : rawUniqueId;
          final title =
              readJsonString(item['title'], fallback: previewItem.title);
          final xRatio = _clampUnitRatio(readOptionalJsonDouble(item['x']));
          final yRatio = _clampUnitRatio(readOptionalJsonDouble(item['y']));
          final tagUuids = readTagUuids(item);

          final matched = await findExistingGrenadeForImport(
            isar,
            layer,
            importedUniqueId: importedUniqueId,
            title: title,
            xRatio: xRatio,
            yRatio: yRatio,
          );
          final existing =
              (matched != null && pendingDeletedGrenadeIds.contains(matched.id))
                  ? null
                  : matched;

          if (existing != null) {
            if (!await lanSyncBuilder.shouldImportGrenadeOverLocal(
              existing,
              item,
              preview.packageFileHashes,
              availableArchiveFiles: preview.packageFileSizes.keys.toSet(),
              mode: mode,
            )) {
              skippedCount++;
              continue;
            }

            if (existing.impactGroupId != null) {
              candidateOldImpactGroupIds.add(existing.impactGroupId!);
            }
            await existing.layer.load();
            final oldLayerId = existing.layer.value?.id;
            final oldImpactX = existing.impactXRatio;
            final oldImpactY = existing.impactYRatio;
            if (oldLayerId != null &&
                existing.type != GrenadeType.wallbang &&
                oldImpactX != null &&
                oldImpactY != null) {
              oldImpactCoordsByLayer
                  .putIfAbsent(oldLayerId, () => [])
                  .add((x: oldImpactX, y: oldImpactY));
            }
            final layerChanged = existing.layer.value?.id != layer.id;

            final oldStepIds = <int>[];
            final oldMediaIds = <int>[];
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

            final stepsAndMedias = await _prepareGrenadeStepsAndMedias(
              item,
              preview,
              packageArchive,
              dataPath,
              importedMediaPathCache,
              newlyCreatedMedias,
            );

            existing.title =
                readJsonString(item['title'], fallback: existing.title);
            existing.type = readJsonInt(item['type'], fallback: existing.type);
            existing.team = normalizeRoleTeam(
              readJsonInt(item['team'], fallback: existing.team),
            );
            existing.author = readOptionalJsonString(item['author']);
            existing.sourceUrl = readOptionalJsonString(item['sourceUrl']);
            existing.sourceNote = readOptionalJsonString(item['sourceNote']);
            if (item.containsKey('description')) {
              existing.description =
                  readOptionalJsonString(item['description']);
            }
            existing.hasLocalEdits = false;
            existing.isImported = true;
            existing.xRatio = _clampUnitRatio(
              readOptionalJsonDouble(item['x']),
              fallback: existing.xRatio,
            );
            existing.yRatio = _clampUnitRatio(
              readOptionalJsonDouble(item['y']),
              fallback: existing.yRatio,
            );
            existing.impactXRatio = _clampOptionalUnitRatio(
              readOptionalJsonDouble(item['impactX']),
            );
            existing.impactYRatio = _clampOptionalUnitRatio(
              readOptionalJsonDouble(item['impactY']),
            );
            existing.impactAreaStrokes =
                readOptionalJsonString(item['impactAreaStrokes']);
            final updatedAtMs = readOptionalJsonInt(item['updatedAt']);
            existing.updatedAt = readSafeDateTimeFromMs(updatedAtMs);
            existing.isNewImport = true;
            _sanitizeImportedGrenadeFields(existing);
            if (!item.containsKey('impactGroupRef') &&
                existing.impactGroupId != null) {
              final group =
                  await isar.impactGroups.get(existing.impactGroupId!);
              final hasImpact = existing.impactXRatio != null &&
                  existing.impactYRatio != null;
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

            final targetTagIds = await _resolveTargetTagIds(
              mapName: map.name,
              targetMapId: map.id,
              tagUuids: tagUuids,
              tagIdByUuid: tagIdByUuid,
            );
            await _alignRoleTagIdsForMap(
              targetMapId: map.id,
              normalizedTeam: existing.team,
              targetTagIds: targetTagIds,
              roleTagsCache: roleTagsCache,
            );
            final needsDefaultFolder = await _prepareLanSyncRefsOnGrenade(
              existing,
              item,
              targetMapId: map.id,
              targetLayerId: layer.id,
              favoriteFolderIdByRef: favoriteFolderIdByRef,
              impactGroupIdByRef: impactGroupIdByRef,
              mode: mode,
              isExisting: true,
            );

            writes.add(_PreparedGrenadeWrite(
              grenade: existing,
              isExisting: true,
              targetLayer: layer,
              layerChanged: layerChanged,
              oldStepIds: oldStepIds,
              oldMediaIds: oldMediaIds,
              stepsAndMedias: stepsAndMedias,
              targetTagIds: targetTagIds,
              needsDefaultFavoriteFolder: needsDefaultFolder,
              targetMapId: map.id,
            ));
            updatedCount++;
            continue;
          }

          final stepsAndMedias = await _prepareGrenadeStepsAndMedias(
            item,
            preview,
            packageArchive,
            dataPath,
            importedMediaPathCache,
            newlyCreatedMedias,
          );
          final createdAtMs = readOptionalJsonInt(item['createdAt']);
          final updatedAtMs = readOptionalJsonInt(item['updatedAt']);
          final g = Grenade(
            title: readJsonString(item['title']),
            type: readJsonInt(item['type'], fallback: GrenadeType.smoke),
            team: normalizeRoleTeam(
              readJsonInt(item['team'], fallback: TeamType.all),
            ),
            xRatio: _clampUnitRatio(readOptionalJsonDouble(item['x'])),
            yRatio: _clampUnitRatio(readOptionalJsonDouble(item['y'])),
            isNewImport: true,
            hasLocalEdits: false,
            isImported: true,
            uniqueId: (importedUniqueId != null && importedUniqueId.isNotEmpty)
                ? importedUniqueId
                : const Uuid().v4(),
            created: readSafeDateTimeFromMs(createdAtMs),
            updated: readSafeDateTimeFromMs(updatedAtMs),
          );
          g.author = readOptionalJsonString(item['author']);
          g.sourceUrl = readOptionalJsonString(item['sourceUrl']);
          g.sourceNote = readOptionalJsonString(item['sourceNote']);
          if (item.containsKey('description')) {
            g.description = readOptionalJsonString(item['description']);
          }
          g.impactXRatio = _clampOptionalUnitRatio(
            readOptionalJsonDouble(item['impactX']),
          );
          g.impactYRatio = _clampOptionalUnitRatio(
            readOptionalJsonDouble(item['impactY']),
          );
          g.impactAreaStrokes =
              readOptionalJsonString(item['impactAreaStrokes']);
          _sanitizeImportedGrenadeFields(g);

          final targetTagIds = await _resolveTargetTagIds(
            mapName: map.name,
            targetMapId: map.id,
            tagUuids: tagUuids,
            tagIdByUuid: tagIdByUuid,
          );
          await _alignRoleTagIdsForMap(
            targetMapId: map.id,
            normalizedTeam: g.team,
            targetTagIds: targetTagIds,
            roleTagsCache: roleTagsCache,
          );
          final needsDefaultFolder = await _prepareLanSyncRefsOnGrenade(
            g,
            item,
            targetMapId: map.id,
            targetLayerId: layer.id,
            favoriteFolderIdByRef: favoriteFolderIdByRef,
            impactGroupIdByRef: impactGroupIdByRef,
            mode: mode,
            isExisting: false,
          );

          writes.add(_PreparedGrenadeWrite(
            grenade: g,
            isExisting: false,
            targetLayer: layer,
            layerChanged: true,
            oldStepIds: const <int>[],
            oldMediaIds: const <int>[],
            stepsAndMedias: stepsAndMedias,
            targetTagIds: targetTagIds,
            needsDefaultFavoriteFolder: needsDefaultFolder,
            targetMapId: map.id,
          ));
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

  Future<FavoriteFolder> _resolveDefaultFolderInTxn(
    int mapId,
    Map<int, FavoriteFolder> cacheByMapId,
  ) async {
    final cached = cacheByMapId[mapId];
    if (cached != null) return cached;
    final defaultKey =
        normalizeFolderNameKey(FavoriteFolderService.defaultFolderName);
    final folders =
        await isar.favoriteFolders.filter().mapIdEqualTo(mapId).findAll();
    for (final folder in folders) {
      final key = folder.nameKey.trim().isEmpty
          ? normalizeFolderNameKey(folder.name)
          : normalizeFolderNameKey(folder.nameKey);
      if (key == defaultKey) {
        cacheByMapId[mapId] = folder;
        return folder;
      }
    }
    folders.sort((a, b) {
      final byOrder = a.sortOrder.compareTo(b.sortOrder);
      return byOrder != 0 ? byOrder : a.createdAt.compareTo(b.createdAt);
    });
    final now = DateTime.now();
    final created = FavoriteFolder(
      mapId: mapId,
      name: FavoriteFolderService.defaultFolderName,
      nameKey: defaultKey,
      sortOrder: folders.isEmpty ? 0 : folders.last.sortOrder + 1,
      created: now,
      updated: now,
    );
    await isar.favoriteFolders.put(created);
    cacheByMapId[mapId] = created;
    return created;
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
    required List<LanSyncEntityTombstoneEntry> outImpactGroupTombstones,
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
          selectedUniqueIds: selectedUniqueIds,
          outSideEffects: outEntitySideEffects,
        );
      }

      for (final grenade in grenadesToDelete) {
        final persisted = await isar.grenades.get(grenade.id);
        int? layerId;
        final stepIds = <int>{};
        final mediaIds = <int>{};
        final target = persisted ?? grenade;
        await target.layer.load();
        layerId = target.layer.value?.id;
        await target.steps.load(overrideChanges: true);
        for (final step in target.steps) {
          stepIds.add(step.id);
          await step.medias.load(overrideChanges: true);
          for (final media in step.medias) {
            mediaIds.add(media.id);
            final path = media.localPath.trim();
            if (path.isNotEmpty) {
              tombstoneMediaPaths.add(path);
            }
          }
        }
        if (target.impactGroupId != null) {
          tombstoneCandidateGroupIds.add(target.impactGroupId!);
        }
        if (layerId != null &&
            target.type != GrenadeType.wallbang &&
            target.impactXRatio != null &&
            target.impactYRatio != null) {
          tombstoneImpactCoordsByLayer
              .putIfAbsent(layerId, () => [])
              .add((x: target.impactXRatio!, y: target.impactYRatio!));
        }
        if (mediaIds.isNotEmpty) {
          await isar.stepMedias.deleteAll(mediaIds.toList(growable: false));
        }
        if (stepIds.isNotEmpty) {
          await isar.grenadeSteps.deleteAll(stepIds.toList(growable: false));
        }
        await isar.grenadeTags
            .filter()
            .grenadeIdEqualTo(grenade.id)
            .deleteAll();
        if (await isar.grenades.delete(grenade.id)) {
          tombstoneDeletedCount++;
        }
      }

      for (final entry in preparedBatch.writes) {
        final g = entry.grenade;
        if (entry.needsDefaultFavoriteFolder) {
          final defaultFolder =
              await _resolveDefaultFolderInTxn(entry.targetMapId, defaultFolderCache);
          g.favoriteFolderId = defaultFolder.id;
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
        if (entry.targetTagIds.isNotEmpty) {
          await isar.grenadeTags.putAll([
            for (final tagId in entry.targetTagIds)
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
          outTombstones: outImpactGroupTombstones,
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
      if (!isar.isOpen) return null;
      final normMap = normalizeMapNameKey(mapName);
      if (normMap.isEmpty) return null;
      final existing = mapByName[normMap];
      if (existing != null) return existing;
      final map = await findGameMapByNameIgnoreCase(isar, mapName);
      if (!isar.isOpen) return null;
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

    try {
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
        final tagId = scopedId ?? tagIdByUuid[tagUuid];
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
              !selectedTagUuids.contains(tagUuid)) {
            continue;
          }
          final tagId = tagIdByUuid[scopedTagUuidKey(mapName, tagUuid)] ??
              tagIdByUuid[tagUuid];
          if (tagId == null) continue;
          final localTag = localTagById[tagId] ?? await isar.tags.get(tagId);
          if (!isar.isOpen) return;
          final map = await resolveMapWithLayers(mapName);
          if (!isar.isOpen) return;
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
          if (!isar.isOpen) return;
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
      }

      for (final folder in preview.favoriteFolders) {
        if (!isar.isOpen) return;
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
    } on IsarError {
      if (isar.isOpen) rethrow;
      return;
    }

    if (!isar.isOpen) return;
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
