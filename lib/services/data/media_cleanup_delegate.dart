import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;

import '../../models.dart';
import '../../models/grenade_tag.dart';
import '../../utils/isar_lifecycle_guards.dart';
import '../impact_group_helper.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../media_handle_service.dart';
import 'data_sync_and_media_models.dart';
import 'package_archive_codec.dart';
import 'package_sync_helpers.dart';

class MediaCleanupDelegate {
  final Isar isar;

  MediaCleanupDelegate(this.isar);

  static String normalizeMediaPath(String rawPath) {
    return MediaHandleService.normalizePath(rawPath);
  }

  static Future<bool> deleteMediaFile(String localPath) async {
    try {
      final file = File(localPath);
      if (await file.exists()) {
        await file.delete();
      }
      return true;
    } catch (e) {
      debugPrint('删除媒体文件失败: $e');
      return false;
    }
  }

  static Future<void> deleteMediaFiles(List<String> paths) async {
    final targets =
        paths.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    if (targets.isEmpty) return;
    await MediaHandleService.releasePaths(targets);
    for (final path in targets) {
      await deleteMediaFile(path);
    }
  }

  ({
    Set<String> liveReferencedPaths,
    Set<int> liveStepIds,
    Set<int> liveMediaIds,
  }) _collectLiveReferencesSync({
    Set<int> excludingMediaIds = const {},
  }) {
    final liveReferencedPaths = <String>{};
    final liveStepIds = <int>{};
    final liveMediaIds = <int>{};

    void addLocalPath(String rawPath) {
      final trimmed = rawPath.trim();
      if (trimmed.isEmpty || isAssetPath(trimmed)) return;
      final normalized = normalizeMediaPath(trimmed);
      if (normalized.isNotEmpty) {
        liveReferencedPaths.add(normalized);
      }
    }

    final maps = isar.gameMaps.where().findAllSync();
    for (final map in maps) {
      addLocalPath(map.backgroundPath);
      addLocalPath(map.iconPath);
      map.layers.loadSync(overrideChanges: true);
      for (final layer in map.layers) {
        addLocalPath(layer.assetPath);
        layer.grenades.loadSync(overrideChanges: true);
        for (final grenade in layer.grenades) {
          grenade.steps.loadSync(overrideChanges: true);
          for (final step in grenade.steps) {
            liveStepIds.add(step.id);
            step.medias.loadSync(overrideChanges: true);
            for (final media in step.medias) {
              liveMediaIds.add(media.id);
              if (!excludingMediaIds.contains(media.id)) {
                addLocalPath(media.localPath);
              }
            }
          }
        }
      }
    }

    return (
      liveReferencedPaths: liveReferencedPaths,
      liveStepIds: liveStepIds,
      liveMediaIds: liveMediaIds,
    );
  }

  Future<({Set<int> liveStepIds, Set<int> liveMediaIds})>
      _collectLiveIdsInTxn() async {
    final liveStepIds = <int>{};
    final liveMediaIds = <int>{};
    if (!isar.isOpen) {
      return (liveStepIds: liveStepIds, liveMediaIds: liveMediaIds);
    }
    final maps = await isar.gameMaps.where().findAll();
    if (!isar.isOpen) {
      return (liveStepIds: liveStepIds, liveMediaIds: liveMediaIds);
    }
    for (final map in maps) {
      await map.layers.load(overrideChanges: true);
      if (!isar.isOpen) {
        return (liveStepIds: liveStepIds, liveMediaIds: liveMediaIds);
      }
      for (final layer in map.layers) {
        await layer.grenades.load(overrideChanges: true);
        if (!isar.isOpen) {
          return (liveStepIds: liveStepIds, liveMediaIds: liveMediaIds);
        }
        for (final grenade in layer.grenades) {
          await grenade.steps.load(overrideChanges: true);
          if (!isar.isOpen) {
            return (liveStepIds: liveStepIds, liveMediaIds: liveMediaIds);
          }
          for (final step in grenade.steps) {
            liveStepIds.add(step.id);
            await step.medias.load(overrideChanges: true);
            if (!isar.isOpen) {
              return (liveStepIds: liveStepIds, liveMediaIds: liveMediaIds);
            }
            for (final media in step.medias) {
              liveMediaIds.add(media.id);
            }
          }
        }
      }
    }
    return (liveStepIds: liveStepIds, liveMediaIds: liveMediaIds);
  }

  Future<MediaReferenceSnapshot> collectMediaReferenceSnapshot({
    Set<int> excludingMediaIds = const {},
  }) {
    const emptySnapshot = MediaReferenceSnapshot(
      liveReferencedPaths: <String>{},
      liveStepIds: <int>{},
      liveMediaIds: <int>{},
      orphanStepIds: <int>[],
      orphanMediaIds: <int>[],
    );
    return runIsarGuarded(
      isar,
      () async {
        // 在单次同步执行切片内完成全量采集，避免 await 间隙并发写导致撕裂读
        final live = _collectLiveReferencesSync(
          excludingMediaIds: excludingMediaIds,
        );
        final allSteps = isar.grenadeSteps.where().findAllSync();
        final orphanStepIds = <int>[
          for (final step in allSteps)
            if (!live.liveStepIds.contains(step.id)) step.id,
        ];

        final allMedias = isar.stepMedias.where().findAllSync();
        final orphanMediaIds = <int>[
          for (final media in allMedias)
            if (!live.liveMediaIds.contains(media.id)) media.id,
        ];

        return MediaReferenceSnapshot(
          liveReferencedPaths: live.liveReferencedPaths,
          liveStepIds: live.liveStepIds,
          liveMediaIds: live.liveMediaIds,
          orphanStepIds: orphanStepIds,
          orphanMediaIds: orphanMediaIds,
        );
      },
      onClosed: () => emptySnapshot,
    );
  }

  Future<List<String>> deleteMediaFilesIfUnused(
    Iterable<String> localPaths, {
    Set<int> excludingMediaIds = const {},
  }) async {
    // 关库后快照会退化为空，必须直接中止以免误删存活媒体
    if (!isar.isOpen) return localPaths.toList(growable: false);

    final uniqueByNormalized = <String, String>{};
    for (final raw in localPaths) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty || isAssetPath(trimmed)) continue;
      final normalized = normalizeMediaPath(trimmed);
      if (normalized.isNotEmpty) {
        uniqueByNormalized.putIfAbsent(normalized, () => trimmed);
      }
    }
    if (uniqueByNormalized.isEmpty) return const [];

    final snapshot = await collectMediaReferenceSnapshot(
      excludingMediaIds: excludingMediaIds,
    );
    if (!isar.isOpen) return uniqueByNormalized.values.toList(growable: false);
    final pathsToDelete = <String>[
      for (final entry in uniqueByNormalized.entries)
        if (!snapshot.liveReferencedPaths.contains(entry.key)) entry.value,
    ];
    if (pathsToDelete.isEmpty) return const [];

    await MediaHandleService.releasePaths(pathsToDelete);
    if (!isar.isOpen) return pathsToDelete;
    final failedPaths = <String>[];
    for (var i = 0; i < pathsToDelete.length; i++) {
      if (!isar.isOpen) {
        failedPaths.addAll(pathsToDelete.sublist(i));
        break;
      }
      final path = pathsToDelete[i];
      final ok = await deleteMediaFile(path);
      if (!ok) {
        failedPaths.add(path);
      }
    }
    return failedPaths;
  }

  Future<bool> deleteMediaFileIfUnused(
    String localPath, {
    int? excludingMediaId,
  }) async {
    if (!isar.isOpen) return false;
    final trimmed = localPath.trim();
    if (trimmed.isEmpty || isAssetPath(trimmed)) return false;

    final normalized = normalizeMediaPath(trimmed);
    if (normalized.isEmpty) return false;

    final snapshot = await collectMediaReferenceSnapshot(
      excludingMediaIds:
          excludingMediaId == null ? const {} : {excludingMediaId},
    );
    if (!isar.isOpen) return false;
    if (snapshot.liveReferencedPaths.contains(normalized)) return false;

    await MediaHandleService.releasePaths([trimmed]);
    if (!isar.isOpen) return false;
    return deleteMediaFile(trimmed);
  }

  Future<DateTime> _touchFreshGrenadeInTxn(
    Grenade freshGrenade,
    DateTime? baselineNow,
  ) async {
    final now = resolveMonotonicTimestamp(
      candidate: baselineNow,
      strictlyAfterMs: [freshGrenade.updatedAt.millisecondsSinceEpoch],
    );
    freshGrenade.hasLocalEdits = true;
    freshGrenade.updatedAt = now;
    await isar.grenades.put(freshGrenade);
    return now;
  }

  Future<bool> deleteGrenadeCascadeInTxn(
    Grenade grenade, {
    bool includeInMemoryLinks = false,
    required Set<String> outMediaPaths,
    required Set<int> outCandidateGroupIds,
    required Map<int, List<({double x, double y})>> outImpactCoordsByLayer,
    Map<int, String>? layerMapNameCache,
    void Function(Grenade source, int? layerId)? onDeleted,
  }) async {
    if (!isar.isOpen) return false;
    final persisted = await isar.grenades.get(grenade.id);
    if (!isar.isOpen) return false;
    int? layerId = includeInMemoryLinks ? grenade.layer.value?.id : null;
    final stepIds = <int>{
      if (includeInMemoryLinks)
        for (final step in grenade.steps) step.id,
    };
    final mediaIds = <int>{
      if (includeInMemoryLinks)
        for (final step in grenade.steps)
          for (final media in step.medias) media.id,
    };
    final target = includeInMemoryLinks ? persisted : (persisted ?? grenade);
    if (target != null) {
      await target.layer.load();
      if (!isar.isOpen) return false;
      final loadedLayer = target.layer.value;
      if (loadedLayer != null) {
        layerId = loadedLayer.id;
        if (layerMapNameCache != null &&
            !layerMapNameCache.containsKey(loadedLayer.id)) {
          await loadedLayer.map.load();
          if (!isar.isOpen) return false;
          final persistedMapName = loadedLayer.map.value?.name.trim() ?? '';
          if (persistedMapName.isNotEmpty) {
            layerMapNameCache[loadedLayer.id] = persistedMapName;
          }
        }
      }
      // 重新加载持久化步骤与媒体，防止删除遗漏并发写入的关联记录
      await target.steps.load(overrideChanges: true);
      if (!isar.isOpen) return false;
      for (final step in target.steps) {
        stepIds.add(step.id);
        await step.medias.load(overrideChanges: true);
        if (!isar.isOpen) return false;
        for (final media in step.medias) {
          mediaIds.add(media.id);
          final path = media.localPath.trim();
          if (path.isNotEmpty) {
            outMediaPaths.add(path);
          }
        }
      }
    }
    final source = persisted ?? grenade;
    if (source.impactGroupId != null) {
      outCandidateGroupIds.add(source.impactGroupId!);
    }
    if (layerId != null && hasValidImpactPoint(source)) {
      outImpactCoordsByLayer
          .putIfAbsent(layerId, () => [])
          .add((x: source.impactXRatio!, y: source.impactYRatio!));
    }

    if (mediaIds.isNotEmpty) {
      await isar.stepMedias.deleteAll(mediaIds.toList(growable: false));
      if (!isar.isOpen) return false;
    }
    if (stepIds.isNotEmpty) {
      await isar.grenadeSteps.deleteAll(stepIds.toList(growable: false));
      if (!isar.isOpen) return false;
    }
    await isar.grenadeTags.filter().grenadeIdEqualTo(grenade.id).deleteAll();
    if (!isar.isOpen) return false;
    final deleted = await isar.grenades.delete(grenade.id);
    if (deleted) {
      onDeleted?.call(source, layerId);
    }
    return deleted;
  }

  Future<bool> _mutateStepAndTouchGrenade({
    required Future<Grenade?> Function() prepareAndResolveGrenade,
    required Future<void> Function(
      Grenade? freshGrenade,
      DateTime? baselineNow,
      void Function(DateTime updatedAt) onTouched,
    ) mutateInTxn,
  }) =>
      runIsarGuarded<bool>(
        isar,
        () async {
          final grenade = await prepareAndResolveGrenade();
          if (!isar.isOpen) return false;
          final baselineNow = grenade == null
              ? null
              : await LanSyncLocalStore.resolveMonotonicDateTime(
                  strictlyAfterMs: [grenade.updatedAt.millisecondsSinceEpoch],
                );
          if (!isar.isOpen) return false;

          DateTime? committedUpdatedAt;
          await isar.writeTxn(() async {
            if (!isar.isOpen) return;
            final freshGrenade =
                grenade == null ? null : await isar.grenades.get(grenade.id);
            await mutateInTxn(
              freshGrenade,
              baselineNow,
              (updatedAt) => committedUpdatedAt = updatedAt,
            );
          });
          if (committedUpdatedAt != null && grenade != null) {
            grenade.hasLocalEdits = true;
            grenade.updatedAt = committedUpdatedAt!;
          }
          return isar.isOpen;
        },
        onClosed: () => false,
      );

  Future<bool> deleteStepMedia(StepMedia media) async {
    final oldPath = media.localPath.trim();
    final committed = await _mutateStepAndTouchGrenade(
      prepareAndResolveGrenade: () async {
        if (media.step.value == null) {
          await media.step.load();
          if (!isar.isOpen) return null;
        }
        final step = media.step.value;
        if (step != null && step.grenade.value == null) {
          await step.grenade.load();
          if (!isar.isOpen) return null;
        }
        return step?.grenade.value;
      },
      mutateInTxn: (freshGrenade, baselineNow, onTouched) async {
        await isar.stepMedias.delete(media.id);
        if (!isar.isOpen || freshGrenade == null) return;
        onTouched(await _touchFreshGrenadeInTxn(freshGrenade, baselineNow));
      },
    );
    if (!committed) return false;
    if (oldPath.isEmpty) return true;
    return deleteMediaFileIfUnused(oldPath);
  }

  Future<List<String>> deleteStep(GrenadeStep step) async {
    var mediaPaths = const <String>{};
    var mediaIds = const <int>[];
    final committed = await _mutateStepAndTouchGrenade(
      prepareAndResolveGrenade: () async {
        await step.medias.load();
        if (!isar.isOpen) return null;
        if (step.grenade.value == null) {
          await step.grenade.load();
          if (!isar.isOpen) return null;
        }
        mediaIds = step.medias.map((m) => m.id).toList(growable: false);
        mediaPaths = <String>{
          for (final media in step.medias)
            if (media.localPath.trim().isNotEmpty) media.localPath.trim(),
        };
        return step.grenade.value;
      },
      mutateInTxn: (freshGrenade, baselineNow, onTouched) async {
        if (mediaIds.isNotEmpty) {
          await isar.stepMedias.deleteAll(mediaIds);
          if (!isar.isOpen) return;
        }
        await isar.grenadeSteps.delete(step.id);
        // 道具已并发删除时跳过重排与回写，避免将内存对象复活入库
        if (!isar.isOpen || freshGrenade == null) return;
        await freshGrenade.steps.load(overrideChanges: true);
        if (!isar.isOpen) return;
        final remainingSteps = freshGrenade.steps
            .where((item) => item.id != step.id)
            .toList(growable: false)
          ..sort(compareGrenadeSteps);
        final reindexedSteps = <GrenadeStep>[];
        for (var i = 0; i < remainingSteps.length; i++) {
          final item = remainingSteps[i];
          if (item.stepIndex != i) {
            item.stepIndex = i;
            reindexedSteps.add(item);
          }
        }
        if (reindexedSteps.isNotEmpty) {
          await isar.grenadeSteps.putAll(reindexedSteps);
          if (!isar.isOpen) return;
        }
        onTouched(await _touchFreshGrenadeInTxn(freshGrenade, baselineNow));
      },
    );
    if (!committed) return mediaPaths.toList(growable: false);
    return deleteMediaFilesIfUnused(mediaPaths);
  }

  Future<OrphanMediaScanResult> scanOrphanMediaFiles() async {
    if (!isar.isOpen) {
      return const OrphanMediaScanResult(orphanFiles: []);
    }
    final dataPath = (isar.directory ?? '').trim();
    if (dataPath.isEmpty) {
      return const OrphanMediaScanResult(orphanFiles: []);
    }

    final dataDir = Directory(dataPath);
    if (!await dataDir.exists()) {
      return const OrphanMediaScanResult(orphanFiles: []);
    }
    if (!isar.isOpen) {
      return const OrphanMediaScanResult(orphanFiles: []);
    }

    final snapshot = await collectMediaReferenceSnapshot();
    if (!isar.isOpen) {
      return const OrphanMediaScanResult(orphanFiles: []);
    }
    final flutterAssetsDir =
        normalizeMediaPath(p.join(dataDir.path, 'flutter_assets'));

    final orphanFiles = <OrphanMediaFileEntry>[];
    await for (final entity
        in dataDir.list(recursive: false, followLinks: false)) {
      if (entity is! File) continue;
      final extension = p.extension(entity.path).toLowerCase();
      if (!trackedMediaExtensions.contains(extension)) continue;

      final normalized = normalizeMediaPath(entity.path);
      if (normalized.isEmpty) continue;
      if (normalized == flutterAssetsDir ||
          p.isWithin(flutterAssetsDir, normalized)) {
        continue;
      }
      if (snapshot.liveReferencedPaths.contains(normalized)) continue;

      int sizeBytes = 0;
      try {
        sizeBytes = await entity.length();
      } catch (_) {}

      orphanFiles.add(
        OrphanMediaFileEntry(
          path: entity.path,
          sizeBytes: sizeBytes,
        ),
      );
    }

    orphanFiles.sort((a, b) => a.path.compareTo(b.path));
    return OrphanMediaScanResult(
      orphanFiles: orphanFiles,
      orphanStepIds: snapshot.orphanStepIds,
      orphanMediaIds: snapshot.orphanMediaIds,
    );
  }

  Future<OrphanMediaCleanupResult> cleanupOrphanMediaFiles(
    Iterable<OrphanMediaFileEntry> files, {
    List<int> orphanStepIds = const [],
    List<int> orphanMediaIds = const [],
  }) async {
    if (!isar.isOpen) {
      return const OrphanMediaCleanupResult(
        deletedFiles: [],
        failedFiles: [],
      );
    }

    var deletedStepRecords = 0;
    var deletedMediaRecords = 0;
    if (orphanStepIds.isNotEmpty || orphanMediaIds.isNotEmpty) {
      final candidateStepIds = orphanStepIds.toSet();
      final candidateMediaIds = orphanMediaIds.toSet();
      final dbOk = await runIsarGuarded<bool>(
        isar,
        () async {
          await isar.writeTxn(() async {
            if (!isar.isOpen) return;
            // 弹窗确认期间可能产生新关联，写事务内重新核对仅删除仍为孤儿的记录
            final live = await _collectLiveIdsInTxn();
            if (!isar.isOpen) return;
            final confirmedMediaIds = <int>[
              for (final id in candidateMediaIds)
                if (!live.liveMediaIds.contains(id)) id,
            ];
            final confirmedStepIds = <int>[
              for (final id in candidateStepIds)
                if (!live.liveStepIds.contains(id)) id,
            ];
            if (confirmedMediaIds.isNotEmpty) {
              deletedMediaRecords =
                  await isar.stepMedias.deleteAll(confirmedMediaIds);
              if (!isar.isOpen) return;
            }
            if (confirmedStepIds.isNotEmpty) {
              deletedStepRecords =
                  await isar.grenadeSteps.deleteAll(confirmedStepIds);
            }
          });
          return true;
        },
        onClosed: () => false,
      );
      if (!dbOk) {
        return const OrphanMediaCleanupResult(
          deletedFiles: [],
          failedFiles: [],
        );
      }
    }

    if (!isar.isOpen) {
      return OrphanMediaCleanupResult(
        deletedFiles: const [],
        failedFiles: const [],
        deletedStepRecords: deletedStepRecords,
        deletedMediaRecords: deletedMediaRecords,
      );
    }

    final fileList = files.toList(growable: false);
    final deletedFiles = <OrphanMediaFileEntry>[];
    final failedFiles = <OrphanMediaFileEntry>[];

    bool isPathReferencedNow(String rawPath) {
      if (!isar.isOpen) return true;
      final normalized = normalizeMediaPath(rawPath);
      if (normalized.isEmpty) return false;
      try {
        return _collectLiveReferencesSync()
            .liveReferencedPaths
            .contains(normalized);
      } on IsarError catch (e) {
        if (!isClosedIsarError(e, isar)) rethrow;
        return true;
      }
    }

    for (final item in fileList) {
      if (!isar.isOpen) break;
      if (isPathReferencedNow(item.path)) continue;
      await MediaHandleService.releasePaths([item.path]);
      if (!isar.isOpen || isPathReferencedNow(item.path)) continue;
      final ok = await deleteMediaFile(item.path);
      if (ok) {
        deletedFiles.add(item);
      } else {
        failedFiles.add(item);
      }
    }

    return OrphanMediaCleanupResult(
      deletedFiles: deletedFiles,
      failedFiles: failedFiles,
      deletedStepRecords: deletedStepRecords,
      deletedMediaRecords: deletedMediaRecords,
    );
  }

  Future<int> deleteGrenades(
    List<Grenade> grenades, {
    bool recordSyncTombstones = true,
  }) async {
    if (grenades.isEmpty || !isar.isOpen) return 0;

    final deletedGrenadeRefs =
        <({String uniqueId, String mapName, int updatedAtMs})>[];
    final mediaPathsToCleanup = <String>{};
    var deletedCount = 0;
    final deletedGroupSnapshots = <DeletedImpactGroupSnapshot>[];
    final now = DateTime.now();
    final layerMapNameCache = <int, String>{};
    final dbCommitted = await runIsarGuarded<bool>(
      isar,
      () async {
        for (final grenade in grenades) {
          await grenade.steps.load();
          if (!isar.isOpen) return false;
          for (final step in grenade.steps) {
            await step.medias.load();
            if (!isar.isOpen) return false;
            for (final media in step.medias) {
              final path = media.localPath.trim();
              if (path.isNotEmpty) {
                mediaPathsToCleanup.add(path);
              }
            }
          }
          await grenade.layer.load();
          if (!isar.isOpen) return false;
          final layer = grenade.layer.value;
          if (layer == null) continue;
          await layer.map.load();
          if (!isar.isOpen) return false;
          final mapName = layer.map.value?.name.trim() ?? '';
          if (mapName.isNotEmpty) {
            layerMapNameCache[layer.id] = mapName;
          }
        }

        if (!isar.isOpen) return false;
        await isar.writeTxn(() async {
          if (!isar.isOpen) return;
          final candidateGroupIds = <int>{};
          final deletedImpactCoordsByLayer =
              <int, List<({double x, double y})>>{};

          for (final grenade in grenades) {
            if (!isar.isOpen) return;
            await deleteGrenadeCascadeInTxn(
              grenade,
              includeInMemoryLinks: true,
              outMediaPaths: mediaPathsToCleanup,
              outCandidateGroupIds: candidateGroupIds,
              outImpactCoordsByLayer: deletedImpactCoordsByLayer,
              layerMapNameCache: layerMapNameCache,
              onDeleted: (source, layerId) {
                deletedCount++;
                final uniqueId = (source.uniqueId ?? '').trim();
                final mapName =
                    layerId == null ? '' : (layerMapNameCache[layerId] ?? '');
                if (recordSyncTombstones &&
                    uniqueId.isNotEmpty &&
                    mapName.isNotEmpty) {
                  deletedGrenadeRefs.add((
                    uniqueId: uniqueId,
                    mapName: mapName,
                    updatedAtMs: source.updatedAt.millisecondsSinceEpoch,
                  ));
                }
              },
            );
          }

          if (!isar.isOpen) return;
          await cleanupOrphanedImpactGroupsByCandidatesInTxn(
            isar: isar,
            candidateGroupIds: candidateGroupIds,
            oldImpactCoordsByLayer: deletedImpactCoordsByLayer,
            outSnapshots: recordSyncTombstones ? deletedGroupSnapshots : null,
          );
        });
        return isar.isOpen;
      },
      onClosed: () => false,
    );
    if (!dbCommitted) return isar.isOpen ? 0 : deletedCount;

    await deleteMediaFilesIfUnused(mediaPathsToCleanup);

    if (recordSyncTombstones && deletedGrenadeRefs.isNotEmpty) {
      Map<String, LanSyncGrenadeTombstoneEntry> existingGrenadeTombs = const {};
      try {
        existingGrenadeTombs = await LanSyncLocalStore().loadGrenadeTombstones(
          uniqueIds: deletedGrenadeRefs.map((e) => e.uniqueId),
        );
      } catch (_) {}
      final nowMs = now.millisecondsSinceEpoch;
      final tombstones = <LanSyncGrenadeTombstoneEntry>[
        for (final ref in deletedGrenadeRefs)
          LanSyncGrenadeTombstoneEntry(
            uniqueId: ref.uniqueId,
            mapName: ref.mapName,
            deletedAt: resolveMonotonicTimestamp(
              candidate: DateTime.fromMillisecondsSinceEpoch(nowMs),
              strictlyAfterMs: [
                ref.updatedAtMs,
                existingGrenadeTombs[ref.uniqueId]?.deletedAt,
              ],
            ).millisecondsSinceEpoch,
          ),
      ];
      await LanSyncLocalStore().upsertGrenadeTombstones(tombstones);
    }
    if (recordSyncTombstones && deletedGroupSnapshots.isNotEmpty) {
      await recordDeletedImpactGroupTombstones(
        deletedGroupSnapshots,
        deletedAt: now,
      );
    }
    return deletedCount;
  }

  Future<int> deleteAllGrenadesForMap(GameMap map) {
    var deletedCount = 0;
    return runIsarGuarded(
      isar,
      () async {
        await map.layers.load();
        if (!isar.isOpen) return 0;
        final grenades = <Grenade>[];
        for (final layer in map.layers) {
          await layer.grenades.load();
          if (!isar.isOpen) return 0;
          grenades.addAll(layer.grenades.toList());
        }
        deletedCount = await deleteGrenades(grenades);
        if (!isar.isOpen) return deletedCount;
        for (final layer in map.layers) {
          if (!isar.isOpen) return deletedCount;
          final remainingGroups = await isar.impactGroups
              .filter()
              .layerIdEqualTo(layer.id)
              .findAll();
          if (!isar.isOpen) return deletedCount;
          for (final group in remainingGroups) {
            if (!isar.isOpen) return deletedCount;
            final refCount = await isar.grenades
                .filter()
                .impactGroupIdEqualTo(group.id)
                .count();
            if (!isar.isOpen) return deletedCount;
            if (refCount == 0) {
              await deleteImpactGroup(group);
            }
          }
        }
        return deletedCount;
      },
      onClosed: () => deletedCount,
    );
  }

  Future<void> deleteImpactGroup(
    ImpactGroup group, {
    bool recordSyncTombstone = true,
  }) async {
    final now = DateTime.now();
    DeletedImpactGroupSnapshot? deletedSnapshot;
    final dbOk = await runIsarGuarded<bool>(
      isar,
      () async {
        final scope = recordSyncTombstone
            ? await loadImpactGroupLayerScope(isar, group.layerId)
            : null;
        if (!isar.isOpen) return false;
        final grenades = await isar.grenades
            .filter()
            .impactGroupIdEqualTo(group.id)
            .findAll();
        if (!isar.isOpen) return false;
        final baselineNow = await LanSyncLocalStore.resolveMonotonicDateTime(
          mapName: scope?.mapName.trim() ?? '',
          strictlyAfterMs: [
            now.millisecondsSinceEpoch,
            for (final g in grenades) g.updatedAt.millisecondsSinceEpoch,
          ],
        );
        if (!isar.isOpen) return false;
        await isar.writeTxn(() async {
          if (!isar.isOpen) return;
          final liveGroup = await isar.impactGroups.get(group.id);
          final effectiveGroup = liveGroup ?? group;
          final liveGrenades = await isar.grenades
              .filter()
              .impactGroupIdEqualTo(group.id)
              .findAll();
          if (!isar.isOpen) return;
          final candidateIds = <int>{
            for (final g in grenades) g.id,
            for (final g in liveGrenades) g.id,
          };
          for (final id in candidateIds) {
            if (!isar.isOpen) return;
            final fresh = await isar.grenades.get(id);
            if (!isar.isOpen) return;
            if (fresh == null || fresh.impactGroupId != group.id) continue;
            fresh.impactGroupId = null;
            await _touchFreshGrenadeInTxn(fresh, baselineNow);
          }
          if (!isar.isOpen) return;
          final deleted = await isar.impactGroups.delete(group.id);
          if (!isar.isOpen) return;
          if (deleted &&
              recordSyncTombstone &&
              scope != null &&
              scope.mapName.trim().isNotEmpty) {
            final sameLayerGroups = await isar.impactGroups
                .filter()
                .layerIdEqualTo(group.layerId)
                .findAll();
            if (!isar.isOpen) return;
            final targetKey = buildImpactGroupTombstoneKey(
              mapName: scope.mapName,
              layerName: scope.layerName,
              type: effectiveGroup.type,
              name: effectiveGroup.name,
              impactXRatio: effectiveGroup.impactXRatio,
              impactYRatio: effectiveGroup.impactYRatio,
            );
            final hasSurvivingSameKey = sameLayerGroups.any((other) {
              final otherKey = buildImpactGroupTombstoneKey(
                mapName: scope.mapName,
                layerName: scope.layerName,
                type: other.type,
                name: other.name,
                impactXRatio: other.impactXRatio,
                impactYRatio: other.impactYRatio,
              );
              return otherKey == targetKey;
            });
            if (!hasSurvivingSameKey) {
              deletedSnapshot = (
                mapName: scope.mapName,
                layerName: scope.layerName,
                type: effectiveGroup.type,
                name: effectiveGroup.name,
                impactXRatio: effectiveGroup.impactXRatio,
                impactYRatio: effectiveGroup.impactYRatio,
                updatedAtMs: effectiveGroup.updatedAt.millisecondsSinceEpoch,
              );
            }
          }
        });
        return isar.isOpen;
      },
      onClosed: () => false,
    );
    if (!dbOk) return;
    if (deletedSnapshot != null) {
      await recordDeletedImpactGroupTombstone(
        deletedSnapshot!,
        deletedAt: now,
      );
    }
  }
}
