import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;

import '../../models.dart';
import '../../models/grenade_tag.dart';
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
  }) async {
    if (!isar.isOpen) {
      return const MediaReferenceSnapshot(
        liveReferencedPaths: <String>{},
        liveStepIds: <int>{},
        liveMediaIds: <int>{},
        orphanStepIds: <int>[],
        orphanMediaIds: <int>[],
      );
    }

    try {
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
    } on IsarError {
      if (isar.isOpen) rethrow;
      return const MediaReferenceSnapshot(
        liveReferencedPaths: <String>{},
        liveStepIds: <int>{},
        liveMediaIds: <int>{},
        orphanStepIds: <int>[],
        orphanMediaIds: <int>[],
      );
    }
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

  Future<bool> deleteStepMedia(StepMedia media) async {
    if (!isar.isOpen) return false;
    final oldPath = media.localPath.trim();
    try {
      if (media.step.value == null) {
        await media.step.load();
        if (!isar.isOpen) return false;
      }
      final step = media.step.value;
      if (step != null && step.grenade.value == null) {
        await step.grenade.load();
        if (!isar.isOpen) return false;
      }
      final grenade = step?.grenade.value;
      if (!isar.isOpen) return false;

      DateTime? committedUpdatedAt;
      await isar.writeTxn(() async {
        if (!isar.isOpen) return;
        await isar.stepMedias.delete(media.id);
        if (!isar.isOpen) return;
        final freshGrenade =
            grenade == null ? null : await isar.grenades.get(grenade.id);
        if (!isar.isOpen) return;
        if (freshGrenade != null) {
          final now = DateTime.now();
          freshGrenade.hasLocalEdits = true;
          freshGrenade.updatedAt = now;
          await isar.grenades.put(freshGrenade);
          committedUpdatedAt = now;
        }
      });
      final updatedAt = committedUpdatedAt;
      if (updatedAt != null && grenade != null) {
        grenade.hasLocalEdits = true;
        grenade.updatedAt = updatedAt;
      }
      if (!isar.isOpen) return false;
    } on IsarError {
      if (isar.isOpen) rethrow;
      return false;
    }

    if (oldPath.isEmpty) return true;
    return deleteMediaFileIfUnused(oldPath);
  }

  Future<List<String>> deleteStep(GrenadeStep step) async {
    if (!isar.isOpen) return const <String>[];
    var mediaPaths = const <String>{};
    try {
      await step.medias.load();
      if (!isar.isOpen) return const <String>[];
      if (step.grenade.value == null) {
        await step.grenade.load();
        if (!isar.isOpen) return const <String>[];
      }
      final grenade = step.grenade.value;
      final mediaIds = step.medias.map((m) => m.id).toList(growable: false);
      mediaPaths = <String>{
        for (final media in step.medias)
          if (media.localPath.trim().isNotEmpty) media.localPath.trim(),
      };
      if (!isar.isOpen) return mediaPaths.toList(growable: false);

      DateTime? committedUpdatedAt;
      await isar.writeTxn(() async {
        if (!isar.isOpen) return;
        if (mediaIds.isNotEmpty) {
          await isar.stepMedias.deleteAll(mediaIds);
          if (!isar.isOpen) return;
        }
        await isar.grenadeSteps.delete(step.id);
        if (!isar.isOpen) return;
        if (grenade != null) {
          final freshGrenade = await isar.grenades.get(grenade.id);
          // 道具已并发删除时跳过重排与回写，避免将内存对象复活入库
          if (!isar.isOpen || freshGrenade == null) return;
          await freshGrenade.steps.load(overrideChanges: true);
          if (!isar.isOpen) return;
          final remainingSteps = freshGrenade.steps
              .where((item) => item.id != step.id)
              .toList(growable: false)
            ..sort((a, b) {
              final indexCompare = a.stepIndex.compareTo(b.stepIndex);
              return indexCompare != 0 ? indexCompare : a.id.compareTo(b.id);
            });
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
          final now = DateTime.now();
          freshGrenade.hasLocalEdits = true;
          freshGrenade.updatedAt = now;
          await isar.grenades.put(freshGrenade);
          committedUpdatedAt = now;
        }
      });
      final updatedAt = committedUpdatedAt;
      if (updatedAt != null && grenade != null) {
        grenade.hasLocalEdits = true;
        grenade.updatedAt = updatedAt;
      }
      if (!isar.isOpen) return mediaPaths.toList(growable: false);
    } on IsarError {
      if (isar.isOpen) rethrow;
      return mediaPaths.toList(growable: false);
    }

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
      if (!isar.isOpen) {
        return const OrphanMediaCleanupResult(
          deletedFiles: [],
          failedFiles: [],
        );
      }
      final candidateStepIds = orphanStepIds.toSet();
      final candidateMediaIds = orphanMediaIds.toSet();
      try {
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
      } on IsarError {
        if (isar.isOpen) rethrow;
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
      } on IsarError {
        if (isar.isOpen) rethrow;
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

    final tombstones = <LanSyncGrenadeTombstoneEntry>[];
    final mediaPathsToCleanup = <String>{};
    var deletedCount = 0;
    final impactGroupTombstones = <LanSyncEntityTombstoneEntry>[];
    try {
      for (final grenade in grenades) {
        await grenade.steps.load();
        if (!isar.isOpen) return 0;
        for (final step in grenade.steps) {
          await step.medias.load();
          if (!isar.isOpen) return 0;
        }
        await grenade.layer.load();
        if (!isar.isOpen) return 0;
        final layer = grenade.layer.value;
        if (layer == null) continue;
        await layer.map.load();
        if (!isar.isOpen) return 0;
        final map = layer.map.value;
        final uniqueId = (grenade.uniqueId ?? '').trim();
        final mapName = map?.name.trim() ?? '';
        if (recordSyncTombstones && uniqueId.isNotEmpty && mapName.isNotEmpty) {
          tombstones.add(LanSyncGrenadeTombstoneEntry(
            uniqueId: uniqueId,
            mapName: mapName,
            deletedAt: DateTime.now().millisecondsSinceEpoch,
          ));
        }
      }

      for (final grenade in grenades) {
        for (final step in grenade.steps) {
          for (final media in step.medias) {
            final path = media.localPath.trim();
            if (path.isNotEmpty) {
              mediaPathsToCleanup.add(path);
            }
          }
        }
      }

      if (!isar.isOpen) return 0;
      await isar.writeTxn(() async {
        if (!isar.isOpen) return;
        final candidateGroupIds = <int>{};
        final deletedImpactCoordsByLayer = <int, List<({double x, double y})>>{};

        for (final grenade in grenades) {
          if (!isar.isOpen) return;
          final persisted = await isar.grenades.get(grenade.id);
          if (!isar.isOpen) return;
          int? layerId = grenade.layer.value?.id;
          final stepIds = <int>{
            for (final step in grenade.steps) step.id,
          };
          final mediaIds = <int>{
            for (final step in grenade.steps)
              for (final media in step.medias) media.id,
          };
          if (persisted != null) {
            await persisted.layer.load();
            if (!isar.isOpen) return;
            layerId = persisted.layer.value?.id ?? layerId;
            // 重新加载持久化步骤与媒体，防止删除遗漏并发写入的关联记录
            await persisted.steps.load(overrideChanges: true);
            if (!isar.isOpen) return;
            for (final step in persisted.steps) {
              stepIds.add(step.id);
              await step.medias.load(overrideChanges: true);
              if (!isar.isOpen) return;
              for (final media in step.medias) {
                mediaIds.add(media.id);
                final path = media.localPath.trim();
                if (path.isNotEmpty) {
                  mediaPathsToCleanup.add(path);
                }
              }
            }
          }
          final source = persisted ?? grenade;
          if (source.impactGroupId != null) {
            candidateGroupIds.add(source.impactGroupId!);
          }
          if (layerId != null &&
              source.type != GrenadeType.wallbang &&
              source.impactXRatio != null &&
              source.impactYRatio != null) {
            deletedImpactCoordsByLayer
                .putIfAbsent(layerId, () => [])
                .add((x: source.impactXRatio!, y: source.impactYRatio!));
          }

          if (mediaIds.isNotEmpty) {
            await isar.stepMedias.deleteAll(mediaIds.toList(growable: false));
            if (!isar.isOpen) return;
          }
          if (stepIds.isNotEmpty) {
            await isar.grenadeSteps.deleteAll(stepIds.toList(growable: false));
            if (!isar.isOpen) return;
          }
          await isar.grenadeTags
              .filter()
              .grenadeIdEqualTo(grenade.id)
              .deleteAll();
          if (!isar.isOpen) return;
          if (await isar.grenades.delete(grenade.id)) {
            deletedCount++;
          }
        }

        if (!isar.isOpen) return;
        if (candidateGroupIds.isNotEmpty ||
            deletedImpactCoordsByLayer.isNotEmpty) {
          final affectedLayerIds = <int>{...deletedImpactCoordsByLayer.keys};
          if (candidateGroupIds.isNotEmpty) {
            final referencedGroups =
                await isar.impactGroups.getAll(candidateGroupIds.toList());
            if (!isar.isOpen) return;
            for (final group in referencedGroups) {
              if (group != null) {
                affectedLayerIds.add(group.layerId);
              }
            }
          }

          for (final layerId in affectedLayerIds) {
            if (!isar.isOpen) return;
            final layerGroups = await isar.impactGroups
                .filter()
                .layerIdEqualTo(layerId)
                .findAll();
            if (!isar.isOpen) return;
            if (layerGroups.isEmpty) continue;

            final deletedCoords =
                deletedImpactCoordsByLayer[layerId] ?? const [];
            final candidates = layerGroups.where((group) {
              if (candidateGroupIds.contains(group.id)) return true;
              return deletedCoords.any((pt) {
                final dx = group.impactXRatio - pt.x;
                final dy = group.impactYRatio - pt.y;
                return dx * dx + dy * dy < 0.02 * 0.02;
              });
            }).toList(growable: false);
            if (candidates.isEmpty) continue;

            final remainingLayerGrenades = await isar.grenades
                .filter()
                .layer((q) => q.idEqualTo(layerId))
                .findAll();
            if (!isar.isOpen) return;
            final groupsToDelete = <ImpactGroup>[];
            for (final group in candidates) {
              final refCount = await isar.grenades
                  .filter()
                  .impactGroupIdEqualTo(group.id)
                  .count();
              if (!isar.isOpen) return;
              if (refCount > 0) continue;

              final hasSurvivingImpactNearby = remainingLayerGrenades.any((g) {
                if (g.type == GrenadeType.wallbang) return false;
                final gx = g.impactXRatio;
                final gy = g.impactYRatio;
                if (gx == null || gy == null) return false;
                final dx = gx - group.impactXRatio;
                final dy = gy - group.impactYRatio;
                return dx * dx + dy * dy < 0.02 * 0.02;
              });
              if (!hasSurvivingImpactNearby) {
                groupsToDelete.add(group);
              }
            }
            if (groupsToDelete.isEmpty) continue;

            final deleteIdSet = groupsToDelete.map((g) => g.id).toSet();
            if (recordSyncTombstones) {
              final layer = await isar.mapLayers.get(layerId);
              if (!isar.isOpen) return;
              GameMap? map;
              if (layer != null) {
                await layer.map.load();
                if (!isar.isOpen) return;
                map = layer.map.value;
              }
              if (map != null && layer != null && map.name.trim().isNotEmpty) {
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
                final nowMs = DateTime.now().millisecondsSinceEpoch;
                for (final group in groupsToDelete) {
                  final entry = _buildImpactGroupTombstoneEntry(
                    map: map,
                    layer: layer,
                    group: group,
                    deletedAtMs: nowMs,
                  );
                  if (survivingSemanticKeys.contains(entry.entityKey)) continue;
                  impactGroupTombstones.add(entry);
                }
              }
            }
            await isar.impactGroups.deleteAll(deleteIdSet.toList());
          }
        }
      });
      if (!isar.isOpen) return deletedCount;
    } on IsarError {
      if (isar.isOpen) rethrow;
      return 0;
    }

    await deleteMediaFilesIfUnused(mediaPathsToCleanup);

    if (recordSyncTombstones && tombstones.isNotEmpty) {
      await LanSyncLocalStore().upsertGrenadeTombstones(tombstones);
    }
    if (recordSyncTombstones && impactGroupTombstones.isNotEmpty) {
      await LanSyncLocalStore().upsertEntityTombstones(impactGroupTombstones);
    }
    return deletedCount;
  }

  LanSyncEntityTombstoneEntry _buildImpactGroupTombstoneEntry({
    required GameMap map,
    required MapLayer layer,
    required ImpactGroup group,
    required int deletedAtMs,
  }) {
    final entityKey = buildImpactGroupTombstoneKey(
      mapName: map.name,
      layerName: layer.name,
      type: group.type,
      name: group.name,
      impactXRatio: group.impactXRatio,
      impactYRatio: group.impactYRatio,
    );
    return LanSyncEntityTombstoneEntry(
      entityType: LanSyncEntityTombstoneType.impactGroup,
      entityKey: entityKey,
      mapName: map.name,
      deletedAt: deletedAtMs,
      payload: {
        'name': group.name,
        'layerName': layer.name,
        'type': group.type,
        'impactXRatio': group.impactXRatio,
        'impactYRatio': group.impactYRatio,
      },
    );
  }

  Future<int> deleteAllGrenadesForMap(GameMap map) async {
    if (!isar.isOpen) return 0;
    var deletedCount = 0;
    try {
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
        final remainingGroups =
            await isar.impactGroups.filter().layerIdEqualTo(layer.id).findAll();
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
    } on IsarError {
      if (isar.isOpen) rethrow;
      return deletedCount;
    }
  }

  Future<void> deleteImpactGroup(
    ImpactGroup group, {
    bool recordSyncTombstone = true,
  }) async {
    if (!isar.isOpen) return;
    MapLayer? targetLayer;
    GameMap? targetMap;
    final now = DateTime.now();
    var shouldWriteTombstone = false;
    try {
      targetLayer =
          recordSyncTombstone ? await isar.mapLayers.get(group.layerId) : null;
      if (!isar.isOpen) return;
      if (targetLayer != null) {
        await targetLayer.map.load();
        if (!isar.isOpen) return;
        targetMap = targetLayer.map.value;
      }

      final grenades =
          await isar.grenades.filter().impactGroupIdEqualTo(group.id).findAll();
      if (!isar.isOpen) return;
      await isar.writeTxn(() async {
        if (!isar.isOpen) return;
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
          fresh.hasLocalEdits = true;
          fresh.updatedAt = now;
          await isar.grenades.put(fresh);
        }
        if (!isar.isOpen) return;
        final deleted = await isar.impactGroups.delete(group.id);
        if (!isar.isOpen) return;
        final resolvedMap = targetMap;
        final resolvedLayer = targetLayer;
        if (deleted &&
            recordSyncTombstone &&
            resolvedMap != null &&
            resolvedLayer != null &&
            resolvedMap.name.trim().isNotEmpty) {
          final sameLayerGroups = await isar.impactGroups
              .filter()
              .layerIdEqualTo(group.layerId)
              .findAll();
          if (!isar.isOpen) return;
          final targetKey = buildImpactGroupTombstoneKey(
            mapName: resolvedMap.name,
            layerName: resolvedLayer.name,
            type: group.type,
            name: group.name,
            impactXRatio: group.impactXRatio,
            impactYRatio: group.impactYRatio,
          );
          final hasSurvivingSameKey = sameLayerGroups.any((other) {
            final otherKey = buildImpactGroupTombstoneKey(
              mapName: resolvedMap.name,
              layerName: resolvedLayer.name,
              type: other.type,
              name: other.name,
              impactXRatio: other.impactXRatio,
              impactYRatio: other.impactYRatio,
            );
            return otherKey == targetKey;
          });
          shouldWriteTombstone = !hasSurvivingSameKey;
        }
      });
      if (!isar.isOpen) return;
    } on IsarError {
      if (isar.isOpen) rethrow;
      return;
    }

    if (shouldWriteTombstone && targetMap != null && targetLayer != null) {
      await LanSyncLocalStore().upsertEntityTombstones([
        _buildImpactGroupTombstoneEntry(
          map: targetMap,
          layer: targetLayer,
          group: group,
          deletedAtMs: now.millisecondsSinceEpoch,
        ),
      ]);
    }
  }
}
