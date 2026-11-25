import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../lan_sync/lan_sync_local_store.dart';
import 'data_package_models.dart';
import 'data_sync_and_media_models.dart';
import 'lan_sync_package_builder.dart';
import 'package_sync_helpers.dart';

class PackageConflictCollector {
  final Isar isar;
  final LanSyncPackageBuilder lanSyncBuilder;

  PackageConflictCollector(this.isar, this.lanSyncBuilder);

  Set<String>? _resolvePartialAllowedMaps(
    PackagePreviewResult preview,
    Set<String> selectedUniqueIds,
    ImportPackageMode? mode,
  ) {
    final isNormal = mode == ImportPackageMode.normal ||
        (mode == null && preview.packageType != packageTypeLanSync);
    if (!isNormal) {
      return null;
    }
    if (preview.totalCount > 0 && selectedUniqueIds.isEmpty) {
      return const <String>{};
    }
    final importableIds = collectImportableGrenadeIds(preview);
    final hasExcludedImportable =
        importableIds.any((id) => !selectedUniqueIds.contains(id));
    if (!hasExcludedImportable) {
      return null;
    }
    return collectSelectedMapNames(preview, selectedUniqueIds);
  }

  Future<ImportConflictBundle> collectTagConflicts(
    PackagePreviewResult preview,
    Set<String> selectedUniqueIds, {
    ImportPackageMode? mode,
  }) async {
    final effectiveTags = collectEffectivePreviewTags(preview);
    if (preview.schemaVersion < 2 || effectiveTags.isEmpty) {
      return const ImportConflictBundle(tagConflicts: [], localTagByUuid: {});
    }

    final allowedMapNames =
        _resolvePartialAllowedMaps(preview, selectedUniqueIds, mode);
    final usedUuids = collectImportTagUuids(
      preview,
      selectedUniqueIds,
      allowedMapNames: allowedMapNames,
    );
    final scopedTags = collectScopedImportTags(
      preview,
      usedUuids,
      allowedMapNames: allowedMapNames,
    );
    if (scopedTags.isEmpty) {
      return const ImportConflictBundle(tagConflicts: [], localTagByUuid: {});
    }

    final tagMapNames = scopedTags
        .map((e) => e.mapName.trim())
        .where((e) => e.isNotEmpty)
        .toSet();
    final context = await buildLocalTagContext(isar, tagMapNames);
    final conflicts = <TagConflictItem>[];
    final localTagByUuid = <String, Tag>{};

    for (final shared in scopedTags) {
      final uuid = shared.tagUuid.trim();
      final map = context.mapByName[shared.mapName.trim()];
      if (map == null) continue;
      final localByUuid = context.findByMapAndUuid(map.id, uuid);
      if (localByUuid != null) {
        localTagByUuid[scopedTagUuidKey(shared.mapName, uuid)] = localByUuid;
        localTagByUuid.putIfAbsent(uuid, () => localByUuid);
        final contentDifferent = isTagDifferent(localByUuid, shared);
        if (requiresManualConflictResolution(
          sharedUpdatedAtMs: shared.updatedAt,
          localUpdatedAtMs: localByUuid.updatedAt.millisecondsSinceEpoch,
          contentDifferent: contentDifferent,
        )) {
          conflicts.add(TagConflictItem(
            type: TagConflictType.uuidMismatch,
            sharedTag: shared,
            localTag: localByUuid,
          ));
        }
        continue;
      }

      final semanticKey = semanticTagKey(map.id, shared.dimension, shared.name);
      final semanticTag = context.localBySemantic[semanticKey];
      if (semanticTag != null) {
        final contentDifferent =
            isTagDifferent(semanticTag, shared) || semanticTag.tagUuid != uuid;
        if (requiresManualConflictResolution(
          sharedUpdatedAtMs: shared.updatedAt,
          localUpdatedAtMs: semanticTag.updatedAt.millisecondsSinceEpoch,
          contentDifferent: contentDifferent,
        )) {
          conflicts.add(TagConflictItem(
            type: TagConflictType.semanticMatch,
            sharedTag: shared,
            localTag: semanticTag,
          ));
        }
      }
    }

    return ImportConflictBundle(
      tagConflicts: conflicts,
      localTagByUuid: localTagByUuid,
    );
  }

  Future<List<AreaConflictGroup>> collectAreaConflicts(
    PackagePreviewResult preview,
    Set<String> selectedUniqueIds, {
    required Map<String, ImportTagConflictResolution> tagResolutions,
    ImportPackageMode? mode,
  }) async {
    final effectiveTags = collectEffectivePreviewTags(preview);
    if (preview.schemaVersion < 2 ||
        preview.areas.isEmpty ||
        effectiveTags.isEmpty) {
      return const [];
    }

    final allowedMapNames =
        _resolvePartialAllowedMaps(preview, selectedUniqueIds, mode);
    final usedUuids = collectImportTagUuids(
      preview,
      selectedUniqueIds,
      allowedMapNames: allowedMapNames,
    );
    final scopedAreaTags = collectScopedImportTags(
      preview,
      usedUuids,
      allowedMapNames: allowedMapNames,
    )
        .where((tag) => tag.dimension == TagDimension.area)
        .toList(growable: false);
    if (scopedAreaTags.isEmpty) return const [];

    final tagMapNames = scopedAreaTags
        .map((e) => e.mapName.trim())
        .where((e) => e.isNotEmpty)
        .toSet();
    final context = await buildLocalTagContext(isar, tagMapNames);

    final groupRecords = <String,
        ({
      String tagUuid,
      String tagName,
      String mapName,
      Set<String> layers,
    })>{};

    for (final sharedTag in scopedAreaTags) {
      final tagUuid = sharedTag.tagUuid.trim();
      final map = context.mapByName[sharedTag.mapName.trim()];
      if (map == null) continue;
      Tag? localTag = context.findByMapAndUuid(map.id, tagUuid);

      if (localTag == null) {
        final semanticKey =
            semanticTagKey(map.id, sharedTag.dimension, sharedTag.name);
        final semanticTag = context.localBySemantic[semanticKey];
        if (semanticTag != null) {
          // 无论是否存在标签冲突决议，语义匹配标签都会在导入时复用，需一并检查区域冲突
          localTag = semanticTag;
        }
      }
      if (localTag == null) continue;

      await map.layers.load();
      final layerIdByName = <String, int>{
        for (final l in map.layers) l.name.trim(): l.id,
      };
      final layerIdByLowerName = <String, int>{
        for (final l in map.layers) l.name.trim().toLowerCase(): l.id,
      };

      final existingAreas = await isar.mapAreas
          .filter()
          .mapIdEqualTo(map.id)
          .tagIdEqualTo(localTag.id)
          .findAll();

      final normalizedMapName = sharedTag.mapName.trim().toLowerCase();
      final tagAreas = preview.areas.where((a) =>
          a.tagUuid.trim() == tagUuid &&
          a.mapName.trim().toLowerCase() == normalizedMapName &&
          a.layerName.isNotEmpty);
      for (final area in tagAreas) {
        final trimmedLayer = area.layerName.trim();
        final layerId = layerIdByName[trimmedLayer] ??
            layerIdByLowerName[trimmedLayer.toLowerCase()];
        if (layerId == null) continue;
        final sameLayerAreas = existingAreas
            .where((a) => a.layerId == layerId)
            .toList(growable: false);
        if (sameLayerAreas.isEmpty) continue;
        final hasEquivalent = sameLayerAreas.any(
          (localArea) => isSharedAreaEquivalent(localArea, area),
        );
        if (hasEquivalent) continue;

        sameLayerAreas.sort((a, b) {
          if (a.updatedAt.isAfter(b.updatedAt)) return -1;
          if (a.updatedAt.isBefore(b.updatedAt)) return 1;
          return b.id.compareTo(a.id);
        });
        final target = sameLayerAreas.first;
        final contentDifferent = !isSharedAreaEquivalent(target, area);
        if (!requiresManualConflictResolution(
          sharedUpdatedAtMs: area.updatedAt,
          localUpdatedAtMs: target.updatedAt.millisecondsSinceEpoch,
          contentDifferent: contentDifferent,
        )) {
          continue;
        }

        final key = scopedTagUuidKey(sharedTag.mapName, tagUuid);
        final group = groupRecords.putIfAbsent(
          key,
          () => (
            tagUuid: tagUuid,
            tagName: sharedTag.name,
            mapName: sharedTag.mapName,
            layers: <String>{},
          ),
        );
        group.layers.add(area.layerName);
      }
    }

    final groups = <AreaConflictGroup>[
      for (final record in groupRecords.values)
        AreaConflictGroup(
          tagUuid: record.tagUuid,
          tagName: record.tagName,
          mapName: record.mapName,
          layers: (record.layers.toList()..sort()),
        ),
    ];
    groups.sort((a, b) {
      final mapCompare = a.mapName.compareTo(b.mapName);
      return mapCompare != 0 ? mapCompare : a.tagName.compareTo(b.tagName);
    });
    return groups;
  }

  Future<ImportConflictNotice> collectImportConflictNotice(
    PackagePreviewResult preview,
    Set<String> selectedUniqueIds, {
    ImportPackageMode mode = ImportPackageMode.normal,
  }) async {
    final allowAppliedTombstones =
        mode == ImportPackageMode.lanSync && preview.canApplyTombstones;
    final newerLocalGrenades = <GrenadePreviewItem>[];
    for (final mapItems in preview.grenadesByMap.values) {
      for (final item in mapItems) {
        if (!selectedUniqueIds.contains(item.uniqueId)) continue;
        if (item.status == ImportStatus.skip) {
          newerLocalGrenades.add(item);
        }
      }
    }

    final newerLocalDeleteConflicts = <GrenadePreviewItem>[];
    if (allowAppliedTombstones && preview.grenadeTombstones.isNotEmpty) {
      final localItems =
          await lanSyncBuilder.loadLocalGrenadePreviewItemsByUniqueIds(
        preview.grenadeTombstones.map((e) => e.uniqueId),
      );
      for (final tombstone in preview.grenadeTombstones) {
        final local = localItems[tombstone.uniqueId];
        if (local == null) continue;
        final deletedAt =
            DateTime.fromMillisecondsSinceEpoch(tombstone.deletedAt);
        if (local.updatedAt.isAfter(deletedAt)) {
          newerLocalDeleteConflicts.add(local);
        }
      }
    }

    final newerLocalFavoriteFolderDeletes = <String>[];
    final favoriteFolderTombstones = allowAppliedTombstones
        ? preview.entityTombstones
            .where((e) =>
                e.entityType == LanSyncEntityTombstoneType.favoriteFolder)
            .toList(growable: false)
        : const <PackageEntityTombstoneData>[];
    if (favoriteFolderTombstones.isNotEmpty) {
      final mapNames = favoriteFolderTombstones.map((e) => e.mapName).toSet();
      final mapByNormName = await buildGameMapByNormalizedName(isar, mapNames);
      for (final tombstone in favoriteFolderTombstones) {
        final map = mapByNormName[normalizeMapNameKey(tombstone.mapName)];
        final nameKey = normalizeFolderNameKey(
            tombstone.payload['nameKey'] as String? ?? '');
        if (map == null || nameKey.isEmpty) continue;
        final folders =
            await isar.favoriteFolders.filter().mapIdEqualTo(map.id).findAll();
        final local = folders.where((folder) {
          final localKey = folder.nameKey.trim().isEmpty
              ? normalizeFolderNameKey(folder.name)
              : normalizeFolderNameKey(folder.nameKey);
          return localKey == nameKey;
        }).firstOrNull;
        if (local == null) continue;
        final deletedAt =
            DateTime.fromMillisecondsSinceEpoch(tombstone.deletedAt);
        if (local.updatedAt.isAfter(deletedAt)) {
          newerLocalFavoriteFolderDeletes
              .add('${tombstone.mapName} / ${local.name}');
        }
      }
    }

    return ImportConflictNotice(
      newerLocalGrenades: newerLocalGrenades,
      newerLocalDeleteConflicts: newerLocalDeleteConflicts,
      newerLocalFavoriteFolderDeletes: newerLocalFavoriteFolderDeletes,
    );
  }
}
