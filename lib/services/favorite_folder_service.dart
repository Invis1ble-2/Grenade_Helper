import 'dart:async';

import 'package:isar_community/isar.dart';

import '../models.dart';
import 'lan_sync/lan_sync_local_store.dart';
import 'tag/system_tag_ensurer.dart';

enum FavoriteFolderDeleteStrategy {
  moveToDefault,
  unfavorite,
}

class FolderWithGrenades {
  final FavoriteFolder folder;
  final List<Grenade> grenades;

  const FolderWithGrenades({
    required this.folder,
    required this.grenades,
  });
}

class FavoriteFolderService {
  static const String defaultFolderName = '默认收藏夹';
  static final Map<String, Future<void>> _favQueues = {};
  static final Object _favLockZoneKey = Object();

  final Isar isar;

  const FavoriteFolderService(this.isar);

  static String _buildIsarMapLockKey(Isar isar, int mapId) {
    try {
      return '${isar.name}::${isar.directory ?? ''}::$mapId';
    } catch (_) {
      return '${identityHashCode(isar)}::$mapId';
    }
  }

  static Future<T> _runSerializedForMap<T>(
    Isar isar,
    int mapId,
    Future<T> Function() action,
  ) {
    final key = _buildIsarMapLockKey(isar, mapId);
    if (Zone.current[_favLockZoneKey] == key) {
      return action();
    }
    final previous = _favQueues[key] ?? Future<void>.value();
    final completer = Completer<void>();
    final ownerZone = Zone.current;
    _favQueues[key] = completer.future;

    return (() async {
      try {
        await previous;
      } catch (_) {}
      try {
        return await runZoned(action, zoneValues: {_favLockZoneKey: key});
      } finally {
        if (identical(_favQueues[key], completer.future)) {
          _favQueues.remove(key);
        }
        if (!completer.isCompleted) {
          ownerZone.run(completer.complete);
        }
      }
    })();
  }

  String normalizeFolderName(String value) => value.trim().toLowerCase();

  String _buildFolderEntityKey(String mapName, String nameKey) =>
      '${mapName.trim().toLowerCase()}|${normalizeFolderName(nameKey)}';

  // 按毫秒单调递增解析时间戳，避免时钟回调倒退或同毫秒撞毫导致远端误判
  DateTime _nextMonotonicTimestamp({
    DateTime? candidate,
    Iterable<DateTime?> minDates = const [],
    Iterable<int?> minMs = const [],
    Iterable<DateTime?> strictlyAfterDates = const [],
    Iterable<int?> strictlyAfterMs = const [],
  }) {
    final base = candidate ?? DateTime.now();
    var targetMs = base.millisecondsSinceEpoch;
    DateTime? floorDate;

    for (final ms in minMs) {
      if (ms != null && ms > targetMs) {
        targetMs = ms;
        floorDate = null;
      }
    }
    for (final dt in minDates) {
      if (dt == null) continue;
      final dtMs = dt.millisecondsSinceEpoch;
      if (dtMs > targetMs) {
        targetMs = dtMs;
        floorDate = dt;
      } else if (dtMs == targetMs &&
          (floorDate == null || dt.isAfter(floorDate))) {
        floorDate = dt;
      }
    }
    for (final ms in strictlyAfterMs) {
      if (ms != null && ms + 1 > targetMs) {
        targetMs = ms + 1;
        floorDate = null;
      }
    }
    for (final dt in strictlyAfterDates) {
      if (dt == null) continue;
      final nextMs = dt.millisecondsSinceEpoch + 1;
      if (nextMs > targetMs) {
        targetMs = nextMs;
        floorDate = null;
      }
    }

    if (targetMs > base.millisecondsSinceEpoch) {
      if (floorDate != null && floorDate.millisecondsSinceEpoch == targetMs) {
        return floorDate;
      }
      return DateTime.fromMillisecondsSinceEpoch(
        targetMs,
        isUtc: base.isUtc,
      );
    }
    if (floorDate != null && base.isBefore(floorDate)) {
      return floorDate;
    }
    return base;
  }

  Future<int?> _loadExistingFolderTombstoneDeletedAtMs({
    required String? mapName,
    required String nameKey,
  }) async {
    final trimmedMap = (mapName ?? '').trim();
    final normalizedKey = normalizeFolderName(nameKey);
    if (trimmedMap.isEmpty || normalizedKey.isEmpty) return null;
    final entityKey = _buildFolderEntityKey(trimmedMap, normalizedKey);
    try {
      final tombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.favoriteFolder],
        entityKeys: [entityKey],
        mapKeys: [trimmedMap],
      );
      int? latestDeletedAt;
      for (final entry in tombstones.values) {
        if (latestDeletedAt == null || entry.deletedAt > latestDeletedAt) {
          latestDeletedAt = entry.deletedAt;
        }
      }
      return latestDeletedAt;
    } catch (_) {
      return null;
    }
  }

  Future<void> _clearFolderTombstone({
    required String? mapName,
    required String nameKey,
    int? maxDeletedAtMs,
  }) async {
    final trimmedMap = (mapName ?? '').trim();
    final normalizedKey = normalizeFolderName(nameKey);
    if (trimmedMap.isEmpty || normalizedKey.isEmpty) return;
    final entityKey = _buildFolderEntityKey(trimmedMap, normalizedKey);
    try {
      await LanSyncLocalStore().removeEntityTombstones(
        [
          (
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey: entityKey,
            mapName: trimmedMap,
          ),
        ],
        maxDeletedAtMs: maxDeletedAtMs,
      );
    } catch (_) {}
  }

  bool isDefaultFolder(FavoriteFolder folder) =>
      normalizeFolderName(folder.name) ==
      normalizeFolderName(defaultFolderName);

  FavoriteFolder _buildUnpersistedFolder(
    int mapId,
    String name, {
    DateTime? timestamp,
  }) {
    final trimmed = name.trim();
    return FavoriteFolder(
      mapId: mapId,
      name: trimmed,
      nameKey: normalizeFolderName(trimmed),
      sortOrder: 0,
      created: timestamp,
      updated: timestamp,
    );
  }

  Future<List<FavoriteFolder>> getFoldersByMap(int mapId) async {
    if (!isar.isOpen) return <FavoriteFolder>[];
    try {
      final folders = await SystemTagEnsurer.runIsarInRootZone(
        () => isar.isOpen
            ? isar.favoriteFolders.filter().mapIdEqualTo(mapId).findAll()
            : Future.value(<FavoriteFolder>[]),
      );
      folders.sort((a, b) {
        final byOrder = a.sortOrder.compareTo(b.sortOrder);
        return byOrder != 0 ? byOrder : a.createdAt.compareTo(b.createdAt);
      });
      return folders;
    } on IsarError {
      if (isar.isOpen) rethrow;
      return <FavoriteFolder>[];
    }
  }

  Future<FavoriteFolder?> _findByNameKeyInTxn(int mapId, String nameKey) async {
    final normalizedTarget = normalizeFolderName(nameKey);
    final folders =
        await isar.favoriteFolders.filter().mapIdEqualTo(mapId).findAll();
    for (final folder in folders) {
      final effectiveKey = folder.nameKey.trim().isEmpty
          ? normalizeFolderName(folder.name)
          : normalizeFolderName(folder.nameKey);
      if (effectiveKey == normalizedTarget) return folder;
    }
    return null;
  }

  Future<FavoriteFolder?> _findByNameKey(int mapId, String nameKey) {
    if (!isar.isOpen) return Future.value(null);
    return SystemTagEnsurer.runIsarInRootZone(
      () => isar.isOpen
          ? _findByNameKeyInTxn(mapId, nameKey)
          : Future.value(null),
    );
  }

  Future<FavoriteFolder?> getFolderById(int folderId) async {
    if (!isar.isOpen) return null;
    try {
      return await SystemTagEnsurer.runIsarInRootZone(
        () => isar.isOpen
            ? isar.favoriteFolders.get(folderId)
            : Future.value(null),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
      return null;
    }
  }

  Future<FavoriteFolder> getOrCreateDefaultFolder(
    int mapId, {
    DateTime? timestamp,
  }) async {
    if (!isar.isOpen) {
      return _buildUnpersistedFolder(
        mapId,
        defaultFolderName,
        timestamp: timestamp,
      );
    }
    try {
      return await _runSerializedForMap(isar, mapId, () async {
        if (!isar.isOpen) {
          return _buildUnpersistedFolder(
            mapId,
            defaultFolderName,
            timestamp: timestamp,
          );
        }
        final defaultKey = normalizeFolderName(defaultFolderName);
        final existing = await _findByNameKey(mapId, defaultKey);
        if (existing != null) return existing;
        if (!isar.isOpen) {
          return _buildUnpersistedFolder(
            mapId,
            defaultFolderName,
            timestamp: timestamp,
          );
        }
        return createFolder(mapId, defaultFolderName, timestamp: timestamp);
      });
    } on IsarError {
      if (isar.isOpen) rethrow;
      return _buildUnpersistedFolder(
        mapId,
        defaultFolderName,
        timestamp: timestamp,
      );
    }
  }

  ({String displayName, String nameKey}) _validateFolderName(String rawName) {
    final displayName = rawName.trim();
    if (displayName.isEmpty) {
      throw StateError('收藏夹名称不能为空');
    }
    return (
      displayName: displayName,
      nameKey: normalizeFolderName(displayName),
    );
  }

  Future<void> _ensureUniqueNameKeyInTxn(
    int mapId,
    String nameKey, {
    int? excludeFolderId,
  }) async {
    final duplicated = await _findByNameKeyInTxn(mapId, nameKey);
    if (duplicated != null && duplicated.id != excludeFolderId) {
      throw StateError('收藏夹名称已存在');
    }
  }

  Future<FavoriteFolder> createFolder(
    int mapId,
    String name, {
    DateTime? timestamp,
  }) async {
    if (!isar.isOpen) {
      return _buildUnpersistedFolder(mapId, name, timestamp: timestamp);
    }
    final parsed = _validateFolderName(name);
    try {
      return await _runSerializedForMap(isar, mapId, () async {
        if (!isar.isOpen) {
          return _buildUnpersistedFolder(mapId, name, timestamp: timestamp);
        }
        String? mapName;
        await SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          mapName = (await isar.gameMaps.get(mapId))?.name;
        });
        if (!isar.isOpen) {
          return _buildUnpersistedFolder(mapId, name, timestamp: timestamp);
        }
        final staleTombstoneDeletedAtMs =
            await _loadExistingFolderTombstoneDeletedAtMs(
          mapName: mapName,
          nameKey: parsed.nameKey,
        );
        if (!isar.isOpen) {
          return _buildUnpersistedFolder(mapId, name, timestamp: timestamp);
        }
        final now = _nextMonotonicTimestamp(
          candidate: timestamp,
          strictlyAfterMs: [staleTombstoneDeletedAtMs],
        );
        FavoriteFolder? created;
        await SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          await isar.writeTxn(() async {
            await _ensureUniqueNameKeyInTxn(mapId, parsed.nameKey);
            final existing = await isar.favoriteFolders
                .filter()
                .mapIdEqualTo(mapId)
                .findAll();
            existing.sort((a, b) {
              final byOrder = a.sortOrder.compareTo(b.sortOrder);
              return byOrder != 0
                  ? byOrder
                  : a.createdAt.compareTo(b.createdAt);
            });
            final sortOrder = existing.isEmpty ? 0 : existing.last.sortOrder + 1;
            final folder = FavoriteFolder(
              mapId: mapId,
              name: parsed.displayName,
              nameKey: parsed.nameKey,
              sortOrder: sortOrder,
              created: now,
              updated: now,
            );
            await isar.favoriteFolders.put(folder);
            created = folder;
          });
        });
        if (created != null && isar.isOpen) {
          await _clearFolderTombstone(
            mapName: mapName,
            nameKey: parsed.nameKey,
            maxDeletedAtMs: created!.updatedAt.millisecondsSinceEpoch,
          );
        }
        return created ??
            _buildUnpersistedFolder(mapId, name, timestamp: timestamp);
      });
    } on IsarError {
      if (isar.isOpen) rethrow;
      return _buildUnpersistedFolder(mapId, name, timestamp: timestamp);
    }
  }

  Future<void> renameFolder(int folderId, String newName) async {
    if (!isar.isOpen) return;
    try {
      final initial = await getFolderById(folderId);
      if (initial == null || !isar.isOpen) return;
      final parsed = _validateFolderName(newName);

      await _runSerializedForMap(isar, initial.mapId, () async {
        if (!isar.isOpen) return;
        String? initialMapName;
        String? initialOldNameKey;
        var shouldProceed = false;
        await SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          final current = await isar.favoriteFolders.get(folderId);
          if (current == null) return;
          if (current.name == parsed.displayName &&
              current.nameKey == parsed.nameKey) {
            return;
          }
          shouldProceed = true;
          initialOldNameKey = current.nameKey.trim().isEmpty
              ? normalizeFolderName(current.name)
              : normalizeFolderName(current.nameKey);
          initialMapName = (await isar.gameMaps.get(current.mapId))?.name;
        });
        if (!shouldProceed || !isar.isOpen) return;

        final isInitialCrossKey = initialOldNameKey != null &&
            initialOldNameKey!.isNotEmpty &&
            initialOldNameKey != parsed.nameKey;
        final oldKeyTombstoneDeletedAtMs = isInitialCrossKey
            ? await _loadExistingFolderTombstoneDeletedAtMs(
                mapName: initialMapName,
                nameKey: initialOldNameKey!,
              )
            : null;
        final targetStaleTombstoneDeletedAtMs = isInitialCrossKey
            ? await _loadExistingFolderTombstoneDeletedAtMs(
                mapName: initialMapName,
                nameKey: parsed.nameKey,
              )
            : null;
        if (!isar.isOpen) return;

        final now = DateTime.now();
        String? tombstoneMapName;
        String? oldName;
        String? oldNameKey;
        int? tombstoneDeletedAtMs;
        int? nextFolderUpdatedAtMs;
        var updated = false;

        await SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          await isar.writeTxn(() async {
            final folder = await isar.favoriteFolders.get(folderId);
            if (folder == null) return;
            if (folder.name == parsed.displayName &&
                folder.nameKey == parsed.nameKey) {
              return;
            }
            await _ensureUniqueNameKeyInTxn(
              folder.mapId,
              parsed.nameKey,
              excludeFolderId: folder.id,
            );

            oldName = folder.name;
            oldNameKey = folder.nameKey.trim().isEmpty
                ? normalizeFolderName(folder.name)
                : normalizeFolderName(folder.nameKey);
            final map = await isar.gameMaps.get(folder.mapId);
            tombstoneMapName = map?.name;
            final isCrossKeyRename = oldNameKey != null &&
                oldNameKey!.isNotEmpty &&
                oldNameKey != parsed.nameKey;
            final tombstoneTime = isCrossKeyRename
                ? _nextMonotonicTimestamp(
                    candidate: now,
                    strictlyAfterDates: [folder.updatedAt],
                    strictlyAfterMs: [oldKeyTombstoneDeletedAtMs],
                  )
                : null;
            final nextFolderUpdatedAt = _nextMonotonicTimestamp(
              candidate: now,
              strictlyAfterDates: [folder.updatedAt, tombstoneTime],
              strictlyAfterMs: [
                if (isCrossKeyRename) targetStaleTombstoneDeletedAtMs,
              ],
            );
            tombstoneDeletedAtMs = tombstoneTime?.millisecondsSinceEpoch;
            nextFolderUpdatedAtMs = nextFolderUpdatedAt.millisecondsSinceEpoch;

            final grenades = await isar.grenades
                .filter()
                .favoriteFolderIdEqualTo(folder.id)
                .findAll();

            folder.name = parsed.displayName;
            folder.nameKey = parsed.nameKey;
            folder.updatedAt = nextFolderUpdatedAt;
            for (final grenade in grenades) {
              grenade.updatedAt = _nextMonotonicTimestamp(
                candidate: nextFolderUpdatedAt,
                strictlyAfterDates: [grenade.updatedAt],
              );
              grenade.hasLocalEdits = true;
            }

            await isar.favoriteFolders.put(folder);
            if (grenades.isNotEmpty) {
              await isar.grenades.putAll(grenades);
            }
            updated = true;
          });
        });

        if (updated &&
            tombstoneMapName != null &&
            oldNameKey != null &&
            oldNameKey!.isNotEmpty &&
            oldNameKey != parsed.nameKey) {
          final entityKey =
              _buildFolderEntityKey(tombstoneMapName!, oldNameKey!);
          await LanSyncLocalStore().upsertEntityTombstones([
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: entityKey,
              mapName: tombstoneMapName!,
              deletedAt: tombstoneDeletedAtMs!,
              payload: {
                'name': oldName!,
                'nameKey': oldNameKey!,
                'renamedToName': parsed.displayName,
                'renamedToNameKey': parsed.nameKey,
              },
            ),
          ]);
          await _clearFolderTombstone(
            mapName: tombstoneMapName,
            nameKey: parsed.nameKey,
            maxDeletedAtMs: nextFolderUpdatedAtMs,
          );
        }
      });
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<List<Grenade>> _getFavoriteGrenadesInFolder(int folderId) async {
    if (!isar.isOpen) return <Grenade>[];
    return SystemTagEnsurer.runIsarInRootZone(
      () => isar.isOpen
          ? isar.grenades.filter().favoriteFolderIdEqualTo(folderId).findAll()
          : Future.value(<Grenade>[]),
    );
  }

  Future<int> _resolveGrenadeMapId(Grenade grenade) async {
    await grenade.layer.load();
    final layer = grenade.layer.value;
    if (layer == null) {
      throw StateError('道具未关联楼层');
    }
    await layer.map.load();
    final map = layer.map.value;
    if (map == null) {
      throw StateError('楼层未关联地图');
    }
    return map.id;
  }

  Future<int?> _tryResolveGrenadeMapId(Grenade grenade) async {
    if (!isar.isOpen) return null;
    await grenade.layer.load();
    final layer = grenade.layer.value;
    if (layer == null || !isar.isOpen) return null;
    await layer.map.load();
    return layer.map.value?.id;
  }

  Future<List<Grenade>> getMapFavoriteGrenades(int mapId) async {
    if (!isar.isOpen) return <Grenade>[];
    try {
      return await SystemTagEnsurer.runIsarInRootZone(
        () => isar.isOpen
            ? isar.grenades
                .filter()
                .isFavoriteEqualTo(true)
                .layer((q) => q.map((m) => m.idEqualTo(mapId)))
                .findAll()
            : Future.value(<Grenade>[]),
      );
    } on IsarError {
      if (isar.isOpen) rethrow;
      return <Grenade>[];
    }
  }

  Future<List<FolderWithGrenades>> loadMapFavorites(int mapId) async {
    if (!isar.isOpen) return <FolderWithGrenades>[];
    try {
      final folders = await getFoldersByMap(mapId);
      if (!isar.isOpen) return <FolderWithGrenades>[];
      final favorites = await getMapFavoriteGrenades(mapId);
      if (!isar.isOpen) return <FolderWithGrenades>[];
      final grouped = <int, List<Grenade>>{};

      for (final grenade in favorites) {
        final folderId = grenade.favoriteFolderId;
        if (folderId == null) continue;
        grouped.putIfAbsent(folderId, () => <Grenade>[]).add(grenade);
      }

      for (final list in grouped.values) {
        list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      }

      return folders
          .map(
            (f) => FolderWithGrenades(
              folder: f,
              grenades: grouped[f.id] ?? const [],
            ),
          )
          .toList();
    } on IsarError {
      if (isar.isOpen) rethrow;
      return <FolderWithGrenades>[];
    }
  }

  Stream<List<FolderWithGrenades>> watchMapFavorites(int mapId) {
    late final StreamController<List<FolderWithGrenades>> controller;
    StreamSubscription<void>? folderSub;
    StreamSubscription<void>? grenadeSub;
    var generation = 0;
    var isCancelled = false;

    Future<void> emitSnapshot() async {
      if (isCancelled || !isar.isOpen || controller.isClosed) return;
      final myGen = ++generation;
      try {
        final data = await loadMapFavorites(mapId);
        if (isCancelled ||
            !isar.isOpen ||
            controller.isClosed ||
            myGen != generation) {
          return;
        }
        controller.add(data);
      } catch (e, st) {
        if (isCancelled ||
            !isar.isOpen ||
            controller.isClosed ||
            myGen != generation) {
          return;
        }
        controller.addError(e, st);
      }
    }

    controller = StreamController<List<FolderWithGrenades>>(
      onListen: () {
        if (isCancelled || !isar.isOpen || controller.isClosed) return;
        final callerZone = Zone.current;
        void onDbChanged(void _) {
          callerZone.run(() {
            if (isCancelled || !isar.isOpen || controller.isClosed) return;
            unawaited(emitSnapshot());
          });
        }

        Zone.root.run(() {
          if (isCancelled || !isar.isOpen || controller.isClosed) return;
          try {
            folderSub = isar.favoriteFolders
                .filter()
                .mapIdEqualTo(mapId)
                .watchLazy(fireImmediately: false)
                .listen(onDbChanged);
            grenadeSub = isar.grenades
                .filter()
                .layer((q) => q.map((m) => m.idEqualTo(mapId)))
                .watchLazy(fireImmediately: false)
                .listen(onDbChanged);
          } on IsarError catch (e, st) {
            if (isar.isOpen && !controller.isClosed) {
              callerZone.run(() => controller.addError(e, st));
            }
          }
        });
        unawaited(emitSnapshot());
      },
      onCancel: () async {
        isCancelled = true;
        final fSub = folderSub;
        final gSub = grenadeSub;
        folderSub = null;
        grenadeSub = null;
        await Zone.root.run(() async {
          await fSub?.cancel().catchError((_) {});
          await gSub?.cancel().catchError((_) {});
        });
        if (!controller.isClosed) {
          await controller.close();
        }
      },
    );

    return controller.stream;
  }

  Future<FavoriteFolder> _requireFolderForMap({
    required int targetFolderId,
    required int mapId,
    required String mismatchMessage,
  }) async {
    final target = await getFolderById(targetFolderId);
    if (target == null) {
      throw StateError('目标收藏夹不存在');
    }
    if (target.mapId != mapId) {
      throw StateError(mismatchMessage);
    }
    return target;
  }

  Future<void> _updateGrenadesFavoriteInTxn(
    Iterable<Grenade> grenades, {
    required bool favorite,
    required int? folderId,
    bool touchUpdatedAt = true,
  }) async {
    final now = DateTime.now();
    for (final grenade in grenades) {
      grenade.isFavorite = favorite;
      grenade.favoriteFolderId = folderId;
      if (touchUpdatedAt) {
        grenade.updatedAt = _nextMonotonicTimestamp(
          candidate: now,
          strictlyAfterDates: [grenade.updatedAt],
        );
      }
      await isar.grenades.put(grenade);
    }
  }

  Future<void> setFavorite(
    int grenadeId, {
    required bool favorite,
    int? folderId,
  }) async {
    if (!isar.isOpen) return;
    try {
      final initialGrenade = await SystemTagEnsurer.runIsarInRootZone(
        () => isar.isOpen ? isar.grenades.get(grenadeId) : Future.value(null),
      );
      if (initialGrenade == null || !isar.isOpen) return;

      if (!favorite) {
        final mapId = await SystemTagEnsurer.runIsarInRootZone(
          () => _tryResolveGrenadeMapId(initialGrenade),
        );
        if (!isar.isOpen) return;
        Future<void> runUnfavorite() => SystemTagEnsurer.runIsarInRootZone(() async {
              if (!isar.isOpen) return;
              await isar.writeTxn(() async {
                final grenade = await isar.grenades.get(grenadeId);
                if (grenade == null) return;
                await _updateGrenadesFavoriteInTxn(
                  [grenade],
                  favorite: false,
                  folderId: null,
                );
              });
            });
        if (mapId != null) {
          await _runSerializedForMap(isar, mapId, runUnfavorite);
        } else {
          await runUnfavorite();
        }
        return;
      }

      final mapId = await SystemTagEnsurer.runIsarInRootZone(
        () => _resolveGrenadeMapId(initialGrenade),
      );
      if (!isar.isOpen) return;
      await _runSerializedForMap(isar, mapId, () async {
        if (!isar.isOpen) return;
        final latestGrenade = await SystemTagEnsurer.runIsarInRootZone(
          () => isar.isOpen ? isar.grenades.get(grenadeId) : Future.value(null),
        );
        if (latestGrenade == null || !isar.isOpen) return;

        final folder = folderId != null
            ? await _requireFolderForMap(
                targetFolderId: folderId,
                mapId: mapId,
                mismatchMessage: '不能跨地图收藏到其他收藏夹',
              )
            : await getOrCreateDefaultFolder(mapId);
        if (!isar.isOpen) return;

        await SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          await isar.writeTxn(() async {
            final grenadeInTxn = await isar.grenades.get(grenadeId);
            if (grenadeInTxn == null) return;
            final grenadeMapId = await _resolveGrenadeMapId(grenadeInTxn);
            final folderInTxn = await isar.favoriteFolders.get(folder.id);
            if (folderInTxn == null) {
              throw StateError('目标收藏夹不存在');
            }
            if (folderInTxn.mapId != grenadeMapId) {
              throw StateError('不能跨地图收藏到其他收藏夹');
            }
            await _updateGrenadesFavoriteInTxn(
              [grenadeInTxn],
              favorite: true,
              folderId: folderInTxn.id,
            );
          });
        });
      });
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<void> moveFavorite(int grenadeId, int targetFolderId) async {
    if (!isar.isOpen) return;
    try {
      final initialGrenade = await SystemTagEnsurer.runIsarInRootZone(
        () => isar.isOpen ? isar.grenades.get(grenadeId) : Future.value(null),
      );
      if (initialGrenade == null || !isar.isOpen) return;

      final initialTarget = await getFolderById(targetFolderId);
      if (!isar.isOpen) return;
      if (initialTarget == null) {
        throw StateError('目标收藏夹不存在');
      }

      final initialMapId = await SystemTagEnsurer.runIsarInRootZone(
        () => _resolveGrenadeMapId(initialGrenade),
      );
      if (!isar.isOpen) return;
      if (initialMapId != initialTarget.mapId) {
        throw StateError('不能移动到其他地图收藏夹');
      }

      await _runSerializedForMap(isar, initialMapId, () async {
        if (!isar.isOpen) return;
        await SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          await isar.writeTxn(() async {
            final grenade = await isar.grenades.get(grenadeId);
            if (grenade == null) return;
            final targetFolder = await isar.favoriteFolders.get(targetFolderId);
            if (targetFolder == null) {
              throw StateError('目标收藏夹不存在');
            }
            final grenadeMapId = await _resolveGrenadeMapId(grenade);
            if (grenadeMapId != targetFolder.mapId) {
              throw StateError('不能移动到其他地图收藏夹');
            }
            await _updateGrenadesFavoriteInTxn(
              [grenade],
              favorite: true,
              folderId: targetFolder.id,
            );
          });
        });
      });
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<void> deleteFolder(
    int folderId,
    FavoriteFolderDeleteStrategy strategy, {
    bool recordSyncTombstone = true,
    bool touchUpdatedAt = true,
  }) async {
    if (!isar.isOpen) return;
    try {
      final initialFolder = await getFolderById(folderId);
      if (initialFolder == null || !isar.isOpen) return;

      await _runSerializedForMap(isar, initialFolder.mapId, () async {
        if (!isar.isOpen) return;
        final currentFolder = await getFolderById(folderId);
        if (currentFolder == null || !isar.isOpen) return;

        final currentGrenades =
            await _getFavoriteGrenadesInFolder(currentFolder.id);
        if (!isar.isOpen) return;
        FavoriteFolder? moveTarget;
        if (currentGrenades.isNotEmpty &&
            strategy == FavoriteFolderDeleteStrategy.moveToDefault) {
          if (isDefaultFolder(currentFolder)) {
            throw StateError('默认收藏夹不可使用“迁移到默认收藏夹”删除');
          }
          moveTarget = await getOrCreateDefaultFolder(currentFolder.mapId);
          if (!isar.isOpen) return;
        }

        String? mapNameForTombstone;
        if (recordSyncTombstone ||
            strategy == FavoriteFolderDeleteStrategy.moveToDefault) {
          await SystemTagEnsurer.runIsarInRootZone(() async {
            if (!isar.isOpen) return;
            mapNameForTombstone =
                (await isar.gameMaps.get(currentFolder.mapId))?.name;
          });
          if (!isar.isOpen) return;
        }

        final currentNameKey = currentFolder.nameKey.trim().isEmpty
            ? normalizeFolderName(currentFolder.name)
            : normalizeFolderName(currentFolder.nameKey);
        final existingTombstoneDeletedAtMs = recordSyncTombstone
            ? await _loadExistingFolderTombstoneDeletedAtMs(
                mapName: mapNameForTombstone,
                nameKey: currentNameKey,
              )
            : null;
        final defaultKey = normalizeFolderName(defaultFolderName);
        final defaultTombstoneDeletedAtMs =
            strategy == FavoriteFolderDeleteStrategy.moveToDefault &&
                    moveTarget == null
                ? await _loadExistingFolderTombstoneDeletedAtMs(
                    mapName: mapNameForTombstone,
                    nameKey: defaultKey,
                  )
                : null;
        if (!isar.isOpen) return;

        final shouldTouchUpdatedAt = touchUpdatedAt && recordSyncTombstone;
        ({
          String entityKey,
          String mapName,
          int deletedAt,
          Map<String, dynamic> payload,
        })? tombstoneData;
        String? fallbackDefaultMapName;
        int? createdFallbackDefaultUpdatedAtMs;
        var deleted = false;

        await SystemTagEnsurer.runIsarInRootZone(() async {
          if (!isar.isOpen) return;
          await isar.writeTxn(() async {
            final folder = await isar.favoriteFolders.get(folderId);
            if (folder == null) return;

            final folderGrenades = await isar.grenades
                .filter()
                .favoriteFolderIdEqualTo(folder.id)
                .findAll();

            if (folderGrenades.isNotEmpty) {
              if (strategy == FavoriteFolderDeleteStrategy.unfavorite) {
                await _updateGrenadesFavoriteInTxn(
                  folderGrenades,
                  favorite: false,
                  folderId: null,
                  touchUpdatedAt: shouldTouchUpdatedAt,
                );
              } else {
                if (isDefaultFolder(folder)) {
                  throw StateError('默认收藏夹不可使用“迁移到默认收藏夹”删除');
                }
                FavoriteFolder? verifiedTarget = moveTarget != null
                    ? await isar.favoriteFolders.get(moveTarget.id)
                    : null;
                if (verifiedTarget == null) {
                  verifiedTarget =
                      await _findByNameKeyInTxn(folder.mapId, defaultKey);
                  if (verifiedTarget == null) {
                    final siblings = await isar.favoriteFolders
                        .filter()
                        .mapIdEqualTo(folder.mapId)
                        .findAll();
                    siblings.sort((a, b) {
                      final byOrder = a.sortOrder.compareTo(b.sortOrder);
                      return byOrder != 0
                          ? byOrder
                          : a.createdAt.compareTo(b.createdAt);
                    });
                    final now = _nextMonotonicTimestamp(
                      strictlyAfterMs: [defaultTombstoneDeletedAtMs],
                    );
                    verifiedTarget = FavoriteFolder(
                      mapId: folder.mapId,
                      name: defaultFolderName,
                      nameKey: defaultKey,
                      sortOrder:
                          siblings.isEmpty ? 0 : siblings.last.sortOrder + 1,
                      created: now,
                      updated: now,
                    );
                    await isar.favoriteFolders.put(verifiedTarget);
                    createdFallbackDefaultUpdatedAtMs =
                        now.millisecondsSinceEpoch;
                  }
                }
                await _updateGrenadesFavoriteInTxn(
                  folderGrenades,
                  favorite: true,
                  folderId: verifiedTarget.id,
                  touchUpdatedAt: shouldTouchUpdatedAt,
                );
              }
            }

            final needMap = recordSyncTombstone ||
                createdFallbackDefaultUpdatedAtMs != null;
            final map =
                needMap ? await isar.gameMaps.get(folder.mapId) : null;
            fallbackDefaultMapName = map?.name;
            deleted = await isar.favoriteFolders.delete(folder.id);
            if (deleted && recordSyncTombstone && map != null) {
              final nameKey = folder.nameKey.trim().isEmpty
                  ? normalizeFolderName(folder.name)
                  : normalizeFolderName(folder.nameKey);
              final deletedAtMs = _nextMonotonicTimestamp(
                strictlyAfterDates: [folder.updatedAt],
                strictlyAfterMs: [existingTombstoneDeletedAtMs],
              ).millisecondsSinceEpoch;
              tombstoneData = (
                entityKey: _buildFolderEntityKey(map.name, nameKey),
                mapName: map.name,
                deletedAt: deletedAtMs,
                payload: {
                  'name': folder.name,
                  'nameKey': nameKey,
                  'deleteStrategy': strategy.name,
                },
              );
            }
          });
        });

        if (createdFallbackDefaultUpdatedAtMs != null && isar.isOpen) {
          await _clearFolderTombstone(
            mapName: fallbackDefaultMapName,
            nameKey: defaultKey,
            maxDeletedAtMs: createdFallbackDefaultUpdatedAtMs,
          );
        }
        if (deleted && tombstoneData != null && isar.isOpen) {
          await LanSyncLocalStore().upsertEntityTombstones([
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: tombstoneData!.entityKey,
              mapName: tombstoneData!.mapName,
              deletedAt: tombstoneData!.deletedAt,
              payload: tombstoneData!.payload,
            ),
          ]);
        }
      });
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }
}
