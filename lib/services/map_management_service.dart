import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;

import '../bootstrap/app_globals.dart' show sendOverlayCommand;
import '../models.dart';
import '../models/grenade_tag.dart';
import '../models/map_area.dart';
import '../models/tag.dart';
import '../utils/async_serial_locks.dart';
import '../utils/isar_lifecycle_guards.dart';
import 'data/package_sync_helpers.dart' as sync_helpers;
import 'data_service.dart';
import 'favorite_folder_service.dart';
import 'tag_service.dart';

/// 自定义地图级联删除与资源清理服务
class MapManagementService {
  static final Map<String, Set<Future<void> Function()>>
      _pendingDeleteFlushers = <String, Set<Future<void> Function()>>{};

  final Isar isar;
  final DataService _dataService;
  final TagService _tagService;
  final FavoriteFolderService _favoriteFolderService;

  MapManagementService(this.isar)
      : _dataService = DataService(isar),
        _tagService = TagService(isar),
        _favoriteFolderService = FavoriteFolderService(isar);

  /// 按 Isar 实例注册待删地图刷新回调
  static void registerPendingDeleteFlusher(
    Isar isar,
    Future<void> Function() flusher,
  ) {
    final key = buildIsarLockKey(isar);
    _pendingDeleteFlushers
        .putIfAbsent(key, () => <Future<void> Function()>{})
        .add(flusher);
  }

  /// 按 Isar 实例与精确回调引用注销待删地图刷新回调
  static void unregisterPendingDeleteFlusher(
    Isar isar,
    Future<void> Function() flusher,
  ) {
    final key = buildIsarLockKey(isar);
    final flushers = _pendingDeleteFlushers[key];
    if (flushers != null && flushers.remove(flusher)) {
      if (flushers.isEmpty) {
        _pendingDeleteFlushers.remove(key);
      }
      return;
    }
    // Isar 关闭后键名可能退化，按回调引用兜底移除防泄漏
    _pendingDeleteFlushers.removeWhere((_, registered) {
      registered.remove(flusher);
      return registered.isEmpty;
    });
  }

  /// 等待指定 Isar 实例已注册的待删刷新回调全部完成，异常不阻塞后续
  static Future<void> flushRegisteredPendingDeletes(Isar isar) async {
    final key = buildIsarLockKey(isar);
    final flushers = _pendingDeleteFlushers[key];
    if (flushers == null || flushers.isEmpty) return;
    for (final flusher in List<Future<void> Function()>.of(flushers)) {
      try {
        await flusher();
      } catch (_) {}
    }
  }

  static bool isCustomMap(GameMap map) =>
      !sync_helpers.isAssetPath(map.backgroundPath);

  Future<int> deleteCustomMaps(List<GameMap> maps) async {
    if (!isar.isOpen) return 0;
    final targets = maps.where(isCustomMap).toList(growable: false);
    var deletedCount = 0;
    try {
      for (final map in targets) {
        if (!isar.isOpen) break;
        if (await _deleteMapCompletely(map)) {
          deletedCount++;
        }
      }
    } on IsarError catch (e) {
      if (!isClosedIsarError(e, isar)) rethrow;
    }
    if (deletedCount > 0 && isar.isOpen) {
      sendOverlayCommand('reload_data');
    }
    return deletedCount;
  }

  Future<bool> _deleteMapCompletely(GameMap map) {
    return runIsarGuarded(
      isar,
      () async {
        final liveMap = await isar.gameMaps.get(map.id);
        if (liveMap == null || !isar.isOpen) return false;
        await liveMap.layers.load();
        if (!isar.isOpen) return false;
        final filesToDelete = _collectMapAssetFilesToDelete(liveMap);
        final layerIds =
            liveMap.layers.map((e) => e.id).toList(growable: false);

        await _dataService.deleteAllGrenadesForMap(liveMap);
        if (!isar.isOpen) return false;

        for (final layerId in layerIds) {
          if (!isar.isOpen) return false;
          final groups = await isar.impactGroups
              .filter()
              .layerIdEqualTo(layerId)
              .findAll();
          if (!isar.isOpen) return false;
          for (final group in groups) {
            if (!isar.isOpen) return false;
            await _dataService.deleteImpactGroup(group);
          }
        }
        if (!isar.isOpen) return false;

        final tags =
            await isar.tags.filter().mapIdEqualTo(liveMap.id).findAll();
        if (!isar.isOpen) return false;
        final systemTagIds = <int>[];
        for (final tag in tags) {
          if (!isar.isOpen) return false;
          if (tag.isSystem) {
            systemTagIds.add(tag.id);
          } else {
            await _tagService.deleteTag(tag.id, deleteRelatedAreas: true);
          }
        }
        if (!isar.isOpen) return false;
        if (systemTagIds.isNotEmpty) {
          await isar.writeTxn(() async {
            if (!isar.isOpen) return;
            for (final tagId in systemTagIds) {
              await isar.grenadeTags.filter().tagIdEqualTo(tagId).deleteAll();
              await isar.mapAreas.filter().tagIdEqualTo(tagId).deleteAll();
            }
            await isar.tags.deleteAll(systemTagIds);
          });
        }
        if (!isar.isOpen) return false;

        final remainingAreas =
            await isar.mapAreas.filter().mapIdEqualTo(liveMap.id).findAll();
        if (!isar.isOpen) return false;
        if (remainingAreas.isNotEmpty) {
          await isar.writeTxn(() async {
            if (!isar.isOpen) return;
            await isar.mapAreas.deleteAll(
              remainingAreas.map((e) => e.id).toList(growable: false),
            );
          });
        }
        if (!isar.isOpen) return false;

        final folders =
            await _favoriteFolderService.getFoldersByMap(liveMap.id);
        if (!isar.isOpen) return false;
        for (final folder in folders) {
          if (!isar.isOpen) return false;
          await _favoriteFolderService.deleteFolder(
            folder.id,
            FavoriteFolderDeleteStrategy.unfavorite,
          );
        }
        if (!isar.isOpen) return false;

        var deletedMap = false;
        await isar.writeTxn(() async {
          if (!isar.isOpen) return;
          await isar.mapLayers.deleteAll(layerIds);
          deletedMap = await isar.gameMaps.delete(liveMap.id);
        });
        if (!isar.isOpen) return deletedMap;
        await _tagService.clearDeletedSystemTagRecordsForMap(liveMap.id);
        if (!isar.isOpen) return deletedMap;

        if (filesToDelete.isNotEmpty) {
          await _dataService.deleteMediaFilesIfUnused(filesToDelete);
        }
        return deletedMap;
      },
      onClosed: () => false,
    );
  }

  Set<String> _collectMapAssetFilesToDelete(GameMap map) {
    final dataDir = (isar.directory ?? '').trim();
    if (dataDir.isEmpty) return const {};

    final normalizedDataDir = p.normalize(dataDir);
    final files = <String>{};

    void collect(String rawPath) {
      final trimmed = rawPath.trim();
      if (trimmed.isEmpty || sync_helpers.isAssetPath(trimmed)) return;
      final normalizedPath = p.normalize(trimmed);
      if (p.equals(normalizedPath, normalizedDataDir) ||
          p.isWithin(normalizedDataDir, normalizedPath)) {
        files.add(normalizedPath);
      }
    }

    collect(map.backgroundPath);
    collect(map.iconPath);
    for (final layer in map.layers) {
      collect(layer.assetPath);
    }
    return files;
  }
}
