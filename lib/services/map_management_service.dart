import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;

import '../bootstrap/app_globals.dart' show sendOverlayCommand;
import '../models.dart';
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

  static String _buildIsarKey(Isar isar) {
    try {
      return '${isar.name}::${isar.directory ?? ''}';
    } catch (_) {
      return '${identityHashCode(isar)}';
    }
  }

  /// 按 Isar 实例注册待删地图刷新回调
  static void registerPendingDeleteFlusher(
    Isar isar,
    Future<void> Function() flusher,
  ) {
    final key = _buildIsarKey(isar);
    _pendingDeleteFlushers
        .putIfAbsent(key, () => <Future<void> Function()>{})
        .add(flusher);
  }

  /// 按 Isar 实例与精确回调引用注销待删地图刷新回调
  static void unregisterPendingDeleteFlusher(
    Isar isar,
    Future<void> Function() flusher,
  ) {
    final key = _buildIsarKey(isar);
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
    final key = _buildIsarKey(isar);
    final flushers = _pendingDeleteFlushers[key];
    if (flushers == null || flushers.isEmpty) return;
    for (final flusher in List<Future<void> Function()>.of(flushers)) {
      try {
        await flusher();
      } catch (_) {}
    }
  }

  static bool isCustomMap(GameMap map) => !_isAssetPath(map.backgroundPath);

  static bool _isAssetPath(String path) => sync_helpers.isAssetPath(path);

  Future<int> deleteCustomMaps(List<GameMap> maps) async {
    final targets = maps.where(isCustomMap).toList(growable: false);
    for (final map in targets) {
      await _deleteMapCompletely(map);
    }
    if (targets.isNotEmpty) {
      sendOverlayCommand('reload_data');
    }
    return targets.length;
  }

  Future<void> _deleteMapCompletely(GameMap map) async {
    await map.layers.load();
    final filesToDelete = _collectMapAssetFilesToDelete(map);
    final layerIds = map.layers.map((e) => e.id).toList(growable: false);

    await _dataService.deleteAllGrenadesForMap(map);

    for (final layerId in layerIds) {
      final groups =
          await isar.impactGroups.filter().layerIdEqualTo(layerId).findAll();
      for (final group in groups) {
        await _dataService.deleteImpactGroup(group);
      }
    }

    final tags = await isar.tags.filter().mapIdEqualTo(map.id).findAll();
    final systemTagIds = <int>[];
    for (final tag in tags) {
      if (tag.isSystem) {
        systemTagIds.add(tag.id);
      } else {
        await _tagService.deleteTag(tag.id, deleteRelatedAreas: true);
      }
    }
    if (systemTagIds.isNotEmpty) {
      await isar.writeTxn(() async {
        for (final tagId in systemTagIds) {
          await isar.grenadeTags.filter().tagIdEqualTo(tagId).deleteAll();
          await isar.mapAreas.filter().tagIdEqualTo(tagId).deleteAll();
        }
        await isar.tags.deleteAll(systemTagIds);
      });
    }

    final remainingAreas =
        await isar.mapAreas.filter().mapIdEqualTo(map.id).findAll();
    if (remainingAreas.isNotEmpty) {
      await isar.writeTxn(() async {
        await isar.mapAreas.deleteAll(
          remainingAreas.map((e) => e.id).toList(growable: false),
        );
      });
    }

    final folders = await _favoriteFolderService.getFoldersByMap(map.id);
    for (final folder in folders) {
      await _favoriteFolderService.deleteFolder(
        folder.id,
        FavoriteFolderDeleteStrategy.unfavorite,
      );
    }

    await isar.writeTxn(() async {
      await isar.mapLayers.deleteAll(layerIds);
      await isar.gameMaps.delete(map.id);
    });
    await _tagService.clearDeletedSystemTagRecordsForMap(map.id);

    if (filesToDelete.isNotEmpty) {
      await _dataService.deleteMediaFilesIfUnused(filesToDelete);
    }
  }

  Set<String> _collectMapAssetFilesToDelete(GameMap map) {
    final dataDir = (isar.directory ?? '').trim();
    if (dataDir.isEmpty) return const {};

    final normalizedDataDir = p.normalize(dataDir);
    final files = <String>{};

    void collect(String rawPath) {
      final trimmed = rawPath.trim();
      if (trimmed.isEmpty || _isAssetPath(trimmed)) return;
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
