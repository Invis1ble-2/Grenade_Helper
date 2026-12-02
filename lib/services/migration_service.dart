import 'dart:io';

import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../models.dart';
import 'media_handle_service.dart';
import 'tag_service.dart';

class MigrationService {
  static const String _defaultFolderName = '默认收藏夹';

  final Isar isar;

  const MigrationService(this.isar);

  Future<int> migrateGrenadeUuids() async {
    final allGrenades = await isar.grenades.where().findAll();
    final grenadesNeedingUuid = allGrenades
        .where((g) => g.uniqueId == null || g.uniqueId!.trim().isEmpty)
        .toList();
    if (grenadesNeedingUuid.isEmpty) return 0;

    const uuid = Uuid();
    await isar.writeTxn(() async {
      for (final g in grenadesNeedingUuid) {
        await g.layer.load();
        await g.steps.load();
        g.uniqueId = uuid.v4();
        await isar.grenades.put(g);
        await g.layer.save();
        await g.steps.save();
      }
    });
    return grenadesNeedingUuid.length;
  }

  Future<TagUuidMigrationSummary> migrateTagUuids() {
    return TagService(isar).ensureTagUuids();
  }

  String _normalizeName(String value) => value.trim().toLowerCase();

  Future<int> migrateFavoriteFolders() async {
    final allFolders = await isar.favoriteFolders.where().findAll();
    final folderById = <int, FavoriteFolder>{};
    final defaultFolderByMap = <int, FavoriteFolder>{};
    final foldersToFix = <FavoriteFolder>[];
    final defaultNameKey = _normalizeName(_defaultFolderName);
    final foldersByMapAndKey = <String, List<FavoriteFolder>>{};

    for (final folder in allFolders) {
      final normalized = folder.name.trim().isNotEmpty
          ? _normalizeName(folder.name)
          : _normalizeName(folder.nameKey);
      if (folder.nameKey != normalized) {
        folder.nameKey = normalized;
        folder.updatedAt = DateTime.now();
        foldersToFix.add(folder);
      }
      foldersByMapAndKey
          .putIfAbsent('${folder.mapId}|$normalized', () => <FavoriteFolder>[])
          .add(folder);
    }

    final duplicateWinnerById = <int, int>{};
    final duplicateFolderIdsToDelete = <int>[];
    for (final group in foldersByMapAndKey.values) {
      group.sort((a, b) {
        final orderCmp = a.sortOrder.compareTo(b.sortOrder);
        if (orderCmp != 0) return orderCmp;
        final createdCmp = a.createdAt.compareTo(b.createdAt);
        if (createdCmp != 0) return createdCmp;
        return a.id.compareTo(b.id);
      });
      final winner = group.first;
      folderById[winner.id] = winner;
      if (winner.nameKey == defaultNameKey) {
        defaultFolderByMap[winner.mapId] = winner;
      }
      for (final loser in group.skip(1)) {
        duplicateWinnerById[loser.id] = winner.id;
        duplicateFolderIdsToDelete.add(loser.id);
      }
    }

    if (foldersToFix.isNotEmpty) {
      await isar.writeTxn(() async {
        await isar.favoriteFolders.putAll(foldersToFix);
      });
    }

    Future<int> ensureDefaultFolderId(int mapId) async {
      final cached = defaultFolderByMap[mapId];
      if (cached != null) return cached.id;

      final folders =
          await isar.favoriteFolders.filter().mapIdEqualTo(mapId).findAll();
      FavoriteFolder? folder;
      for (final item in folders) {
        if (!duplicateWinnerById.containsKey(item.id) &&
            _normalizeName(item.name) == defaultNameKey) {
          folder = item;
          break;
        }
      }

      if (folder == null) {
        final sortOrder = folders.isEmpty
            ? 0
            : folders.map((f) => f.sortOrder).reduce((a, b) => a > b ? a : b) +
                1;
        folder = FavoriteFolder(
          mapId: mapId,
          name: _defaultFolderName,
          nameKey: defaultNameKey,
          sortOrder: sortOrder,
        );
        await isar.writeTxn(() async {
          await isar.favoriteFolders.put(folder!);
        });
      }

      defaultFolderByMap[mapId] = folder;
      folderById[folder.id] = folder;
      return folder.id;
    }

    final allGrenades = await isar.grenades.where().findAll();
    final grenadesToFix = <Grenade>[];
    if (allGrenades.isNotEmpty) {
      final layerMapCache = <int, int>{};

      Future<int?> resolveMapId(Grenade grenade) async {
        await grenade.layer.load();
        final layer = grenade.layer.value;
        if (layer == null) return null;

        final cached = layerMapCache[layer.id];
        if (cached != null) return cached;

        await layer.map.load();
        final map = layer.map.value;
        if (map == null) return null;
        layerMapCache[layer.id] = map.id;
        return map.id;
      }

      for (final grenade in allGrenades) {
        var changed = false;
        if (!grenade.isFavorite) {
          if (grenade.favoriteFolderId != null) {
            grenade.favoriteFolderId = null;
            changed = true;
          }
        } else {
          final mapId = await resolveMapId(grenade);
          if (mapId == null) {
            grenade.isFavorite = false;
            grenade.favoriteFolderId = null;
            changed = true;
          } else {
            var folderId = grenade.favoriteFolderId;
            final remappedId =
                folderId == null ? null : duplicateWinnerById[folderId];
            if (remappedId != null && remappedId != folderId) {
              folderId = remappedId;
              grenade.favoriteFolderId = remappedId;
              changed = true;
            }
            final folder = folderId == null ? null : folderById[folderId];
            if (folderId == null || folder == null || folder.mapId != mapId) {
              grenade.favoriteFolderId = await ensureDefaultFolderId(mapId);
              changed = true;
            }
          }
        }

        if (changed) {
          grenade.updatedAt = DateTime.now();
          grenadesToFix.add(grenade);
        }
      }
    }

    if (grenadesToFix.isNotEmpty || duplicateFolderIdsToDelete.isNotEmpty) {
      await isar.writeTxn(() async {
        if (grenadesToFix.isNotEmpty) {
          await isar.grenades.putAll(grenadesToFix);
        }
        if (duplicateFolderIdsToDelete.isNotEmpty) {
          await isar.favoriteFolders.deleteAll(duplicateFolderIdsToDelete);
        }
      });
    }
    return grenadesToFix.length + duplicateFolderIdsToDelete.length;
  }

  /// 将迁出当前数据目录的本地媒体路径重定向回当前目录对应文件。
  Future<int> migrateMediaPathsToCurrentDirectory() async {
    final dataDir = (isar.directory ?? '').trim();
    if (dataDir.isEmpty) return 0;

    final normalizedDataDir = MediaHandleService.normalizePath(dataDir);
    if (normalizedDataDir.isEmpty) return 0;

    final filesByBaseName = <String, List<String>>{};
    final relativeSegmentsByFile = <String, List<String>>{};
    final rootDir = Directory(dataDir);
    if (rootDir.existsSync()) {
      final pendingDirs = <Directory>[rootDir];
      while (pendingDirs.isNotEmpty) {
        final dir = pendingDirs.removeLast();
        List<FileSystemEntity> entities;
        try {
          entities = dir.listSync(recursive: false, followLinks: false);
        } on FileSystemException {
          continue;
        }
        for (final entity in entities) {
          if (entity is Directory) {
            if (p.basename(entity.path).toLowerCase() == 'flutter_assets') {
              continue;
            }
            pendingDirs.add(entity);
            continue;
          }
          if (entity is! File) continue;
          final rel = p.relative(entity.path, from: dataDir);
          final segments = p
              .split(rel)
              .where((s) => s.isNotEmpty && s != '.')
              .toList(growable: false);
          if (segments.isEmpty) continue;
          if (segments.any((s) => s.toLowerCase() == 'flutter_assets')) {
            continue;
          }
          final baseName = p.basename(entity.path);
          final baseKey =
              Platform.isWindows ? baseName.toLowerCase() : baseName;
          filesByBaseName
              .putIfAbsent(baseKey, () => <String>[])
              .add(entity.path);
          relativeSegmentsByFile[entity.path] = Platform.isWindows
              ? segments.map((s) => s.toLowerCase()).toList(growable: false)
              : segments;
        }
      }
    }

    List<String> splitOldSegments(String rawPath) {
      final parts = rawPath
          .trim()
          .replaceAll('\\', '/')
          .split('/')
          .where((s) => s.isNotEmpty && s != '.')
          .toList();
      if (parts.isNotEmpty && RegExp(r'^[A-Za-z]:$').hasMatch(parts.first)) {
        parts.removeAt(0);
      }
      return Platform.isWindows
          ? parts.map((s) => s.toLowerCase()).toList(growable: false)
          : parts;
    }

    bool listEquals(List<String> a, List<String> b) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) return false;
      }
      return true;
    }

    bool endsWithSegments(List<String> full, List<String> suffix) {
      if (full.length < suffix.length) return false;
      final offset = full.length - suffix.length;
      for (var i = 0; i < suffix.length; i++) {
        if (full[offset + i] != suffix[i]) return false;
      }
      return true;
    }

    String? relocateIfNeeded(String rawPath) {
      final trimmed = rawPath.trim();
      if (trimmed.isEmpty ||
          trimmed.replaceAll('\\', '/').toLowerCase().startsWith('assets/')) {
        return null;
      }
      final isAbs = p.isAbsolute(trimmed);
      if (!isAbs) {
        final underDataDir = p.normalize(p.join(dataDir, trimmed));
        final normUnder = MediaHandleService.normalizePath(underDataDir);
        if (normUnder.isNotEmpty &&
            p.isWithin(normalizedDataDir, normUnder) &&
            File(underDataDir).existsSync()) {
          return underDataDir;
        }
      }
      final normalized = MediaHandleService.normalizePath(trimmed);
      if (isAbs &&
          (normalized.isEmpty || p.isWithin(normalizedDataDir, normalized))) {
        return null;
      }
      final fileName = p.posix.basename(trimmed.replaceAll('\\', '/')).trim();
      if (fileName.isEmpty) {
        return !isAbs && File(trimmed).existsSync()
            ? p.normalize(File(trimmed).absolute.path)
            : null;
      }
      final baseKey = Platform.isWindows ? fileName.toLowerCase() : fileName;
      final candidates = filesByBaseName[baseKey];
      if (candidates == null || candidates.isEmpty) {
        return !isAbs && File(trimmed).existsSync()
            ? p.normalize(File(trimmed).absolute.path)
            : null;
      }

      // 多候选时优先按多级子路径消歧，再回退顶层或唯一同名文件
      if (candidates.length > 1) {
        final oldSegments = splitOldSegments(trimmed);
        for (var len = oldSegments.length; len >= 2; len--) {
          final suffix = oldSegments.sublist(oldSegments.length - len);
          final exactMatches = <String>[];
          final suffixMatches = <String>[];
          for (final path in candidates) {
            final relSegments = relativeSegmentsByFile[path] ?? const [];
            if (listEquals(relSegments, suffix)) {
              exactMatches.add(path);
            } else if (endsWithSegments(relSegments, suffix)) {
              suffixMatches.add(path);
            }
          }
          if (exactMatches.length == 1) return exactMatches.single;
          if (suffixMatches.length == 1) return suffixMatches.single;
        }
        final directCandidate = p.join(dataDir, fileName);
        if (File(directCandidate).existsSync()) return directCandidate;
        return !isAbs && File(trimmed).existsSync()
            ? p.normalize(File(trimmed).absolute.path)
            : null;
      }

      return candidates.single;
    }

    final mediasToUpdate = <StepMedia>[];
    for (final media in await isar.stepMedias.where().findAll()) {
      final relocated = relocateIfNeeded(media.localPath);
      if (relocated != null) {
        media.localPath = relocated;
        mediasToUpdate.add(media);
      }
    }

    final mapsToUpdate = <GameMap>[];
    for (final map in await isar.gameMaps.where().findAll()) {
      var changed = false;
      final nextBg = relocateIfNeeded(map.backgroundPath);
      if (nextBg != null) {
        map.backgroundPath = nextBg;
        changed = true;
      }
      final nextIcon = relocateIfNeeded(map.iconPath);
      if (nextIcon != null) {
        map.iconPath = nextIcon;
        changed = true;
      }
      if (changed) mapsToUpdate.add(map);
    }

    final layersToUpdate = <MapLayer>[];
    for (final layer in await isar.mapLayers.where().findAll()) {
      final nextAsset = relocateIfNeeded(layer.assetPath);
      if (nextAsset != null) {
        layer.assetPath = nextAsset;
        layersToUpdate.add(layer);
      }
    }

    final total =
        mediasToUpdate.length + mapsToUpdate.length + layersToUpdate.length;
    if (total == 0) return 0;

    await isar.writeTxn(() async {
      if (mediasToUpdate.isNotEmpty) {
        await isar.stepMedias.putAll(mediasToUpdate);
      }
      if (mapsToUpdate.isNotEmpty) {
        await isar.gameMaps.putAll(mapsToUpdate);
      }
      if (layersToUpdate.isNotEmpty) {
        await isar.mapLayers.putAll(layersToUpdate);
      }
    });
    return total;
  }
}
