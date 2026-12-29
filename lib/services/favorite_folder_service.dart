import 'dart:async';

import 'package:isar_community/isar.dart';

import '../models.dart';
import '../utils/async_serial_locks.dart';
import '../utils/isar_lifecycle_guards.dart';
import 'data/package_sync_helpers.dart';
import 'lan_sync/lan_sync_local_store.dart';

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
  static const String defaultFolderName = kDefaultFavoriteFolderName;
  static final _favLock = KeyedReentrantLock<String>();

  final Isar isar;

  const FavoriteFolderService(this.isar);

  static Future<T> _runSerializedForMap<T>(
    Isar isar,
    int mapId,
    Future<T> Function() action,
  ) =>
      _favLock.run(buildIsarLockKey(isar, mapId), action);

  Future<T> _runRootZoneGuarded<T>(
    Future<T> Function() action, {
    required T Function() onClosed,
  }) {
    return runIsarGuarded(
      isar,
      () => runInRootZonePreservingLocks(
        () => isar.isOpen ? action() : Future.value(onClosed()),
      ),
      onClosed: onClosed,
    );
  }

  Future<T?> _readRootZoneOrNull<T>(Future<T?> Function() action) =>
      !isar.isOpen
          ? Future<T?>.value(null)
          : runInRootZonePreservingLocks(
              () => isar.isOpen ? action() : Future<T?>.value(null),
            );

  Future<void> _writeTxnInRootZone(Future<void> Function() txn) =>
      runInRootZonePreservingLocks(() async {
        if (!isar.isOpen) return;
        await isar.writeTxn(txn);
      });

  Future<T> _runSerializedMapGuarded<T>(
    int mapId,
    Future<T> Function() action, {
    required T Function() onClosed,
  }) {
    return runIsarGuarded(
      isar,
      () => _runSerializedForMap(
        isar,
        mapId,
        () => isar.isOpen ? action() : Future.value(onClosed()),
      ),
      onClosed: onClosed,
    );
  }

  String normalizeFolderName(String value) => normalizeFolderNameKey(value);

  static int _compareFolders(FavoriteFolder a, FavoriteFolder b) {
    final byOrder = a.sortOrder.compareTo(b.sortOrder);
    return byOrder != 0 ? byOrder : a.createdAt.compareTo(b.createdAt);
  }

  // 按毫秒单调递增解析时间戳，避免时钟回调倒退或同毫秒撞毫导致远端误判
  DateTime _nextMonotonicTimestamp({
    DateTime? candidate,
    Iterable<DateTime?> strictlyAfterDates = const [],
    Iterable<int?> strictlyAfterMs = const [],
  }) =>
      resolveMonotonicTimestamp(
        candidate: candidate,
        strictlyAfterMs: [
          ...strictlyAfterMs,
          for (final dt in strictlyAfterDates) dt?.millisecondsSinceEpoch,
        ],
      );

  Future<int?> _loadExistingFolderTombstoneDeletedAtMs({
    required String? mapName,
    required String nameKey,
  }) async {
    final trimmedMap = (mapName ?? '').trim();
    final normalizedKey = normalizeFolderName(nameKey);
    if (trimmedMap.isEmpty || normalizedKey.isEmpty) return null;
    final entityKey = favoriteFolderRefKey(
      mapName: trimmedMap,
      nameKey: normalizedKey,
    );
    final maxByKey = await LanSyncLocalStore().loadEntityTombstoneMaxMsByKey(
      mapName: trimmedMap,
      entityTypes: const [LanSyncEntityTombstoneType.favoriteFolder],
      entityKeys: [entityKey],
    );
    return maxByKey[
        '${LanSyncEntityTombstoneType.favoriteFolder}::${entityKey.toLowerCase()}'];
  }

  Future<void> _clearFolderTombstone({
    required String? mapName,
    required String nameKey,
    int? maxDeletedAtMs,
  }) async {
    final trimmedMap = (mapName ?? '').trim();
    final normalizedKey = normalizeFolderName(nameKey);
    if (trimmedMap.isEmpty || normalizedKey.isEmpty) return;
    final entityKey = favoriteFolderRefKey(
      mapName: trimmedMap,
      nameKey: normalizedKey,
    );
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

  bool isDefaultFolder(FavoriteFolder folder) {
    final defaultKey = normalizeFolderName(defaultFolderName);
    return effectiveFolderNameKey(folder.name, folder.nameKey) == defaultKey ||
        normalizeFolderName(folder.name) == defaultKey;
  }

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

  Future<List<FavoriteFolder>> getFoldersByMap(int mapId) {
    return _runRootZoneGuarded(
      () async {
        final folders =
            await isar.favoriteFolders.filter().mapIdEqualTo(mapId).findAll();
        folders.sort(_compareFolders);
        return folders;
      },
      onClosed: () => <FavoriteFolder>[],
    );
  }

  Future<FavoriteFolder?> _findByNameKeyInTxn(int mapId, String nameKey) async {
    final normalizedTarget = normalizeFolderName(nameKey);
    final folders =
        await isar.favoriteFolders.filter().mapIdEqualTo(mapId).findAll();
    for (final folder in folders) {
      if (effectiveFolderNameKey(folder.name, folder.nameKey) ==
          normalizedTarget) {
        return folder;
      }
    }
    return null;
  }

  Future<FavoriteFolder?> _findByNameKey(int mapId, String nameKey) =>
      _readRootZoneOrNull(() => _findByNameKeyInTxn(mapId, nameKey));

  Future<FavoriteFolder?> getFolderById(int folderId) {
    return _runRootZoneGuarded(
      () => isar.favoriteFolders.get(folderId),
      onClosed: () => null,
    );
  }

  Future<FavoriteFolder> getOrCreateDefaultFolder(
    int mapId, {
    DateTime? timestamp,
  }) {
    FavoriteFolder fallback() =>
        _buildUnpersistedFolder(mapId, defaultFolderName, timestamp: timestamp);
    return _runSerializedMapGuarded(
      mapId,
      () async {
        final defaultKey = normalizeFolderName(defaultFolderName);
        final existing = await _findByNameKey(mapId, defaultKey);
        if (existing != null) return existing;
        if (!isar.isOpen) return fallback();
        return createFolder(mapId, defaultFolderName, timestamp: timestamp);
      },
      onClosed: fallback,
    );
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
    FavoriteFolder fallback() =>
        _buildUnpersistedFolder(mapId, name, timestamp: timestamp);
    if (!isar.isOpen) return fallback();
    final parsed = _validateFolderName(name);
    return _runSerializedMapGuarded(
      mapId,
      () async {
        final mapName = await _readRootZoneOrNull(
            () async => (await isar.gameMaps.get(mapId))?.name);
        if (!isar.isOpen) return fallback();
        final staleTombstoneDeletedAtMs =
            await _loadExistingFolderTombstoneDeletedAtMs(
          mapName: mapName,
          nameKey: parsed.nameKey,
        );
        if (!isar.isOpen) return fallback();
        final now = _nextMonotonicTimestamp(
          candidate: timestamp,
          strictlyAfterMs: [staleTombstoneDeletedAtMs],
        );
        FavoriteFolder? created;
        await _writeTxnInRootZone(() async {
          await _ensureUniqueNameKeyInTxn(mapId, parsed.nameKey);
          final existing =
              await isar.favoriteFolders.filter().mapIdEqualTo(mapId).findAll();
          existing.sort(_compareFolders);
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
        if (created != null && isar.isOpen) {
          await _clearFolderTombstone(
            mapName: mapName,
            nameKey: parsed.nameKey,
            maxDeletedAtMs: created!.updatedAt.millisecondsSinceEpoch,
          );
        }
        return created ?? fallback();
      },
      onClosed: fallback,
    );
  }

  Future<void> renameFolder(int folderId, String newName) {
    return runIsarGuarded(
      isar,
      () async {
        final initial = await getFolderById(folderId);
        if (initial == null || !isar.isOpen) return;
        final parsed = _validateFolderName(newName);

        await _runSerializedForMap(isar, initial.mapId, () async {
          if (!isar.isOpen) return;
          String? initialMapName;
          String? initialOldNameKey;
          var shouldProceed = false;
          await _readRootZoneOrNull(() async {
            final current = await isar.favoriteFolders.get(folderId);
            if (current == null ||
                (current.name == parsed.displayName &&
                    current.nameKey == parsed.nameKey)) {
              return null;
            }
            shouldProceed = true;
            initialOldNameKey =
                effectiveFolderNameKey(current.name, current.nameKey);
            initialMapName = (await isar.gameMaps.get(current.mapId))?.name;
            return null;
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

          await _writeTxnInRootZone(() async {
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
            oldNameKey = effectiveFolderNameKey(folder.name, folder.nameKey);
            final map = await isar.gameMaps.get(folder.mapId);
            tombstoneMapName = map?.name;
            final isCrossKeyRename = oldNameKey != null &&
                oldNameKey!.isNotEmpty &&
                oldNameKey != parsed.nameKey;
            final tombstoneTime = isCrossKeyRename
                ? _nextMonotonicTimestamp(
                    candidate: now,
                    strictlyAfterDates: [folder.updatedAt],
                    strictlyAfterMs: [
                      oldKeyTombstoneDeletedAtMs,
                      targetStaleTombstoneDeletedAtMs,
                    ],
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

          if (updated &&
              tombstoneMapName != null &&
              oldNameKey != null &&
              oldNameKey!.isNotEmpty &&
              oldNameKey != parsed.nameKey) {
            final entityKey = favoriteFolderRefKey(
              mapName: tombstoneMapName!,
              nameKey: oldNameKey!,
            );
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
      },
      onClosed: () {},
    );
  }

  Future<List<Grenade>> _getFavoriteGrenadesInFolder(int folderId) =>
      _runRootZoneGuarded(
        () =>
            isar.grenades.filter().favoriteFolderIdEqualTo(folderId).findAll(),
        onClosed: () => <Grenade>[],
      );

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

  Future<List<Grenade>> getMapFavoriteGrenades(int mapId) {
    return _runRootZoneGuarded(
      () => isar.grenades
          .filter()
          .isFavoriteEqualTo(true)
          .layer((q) => q.map((m) => m.idEqualTo(mapId)))
          .findAll(),
      onClosed: () => <Grenade>[],
    );
  }

  Future<List<FolderWithGrenades>> loadMapFavorites(int mapId) {
    return runIsarGuarded(
      isar,
      () async {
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
      },
      onClosed: () => <FolderWithGrenades>[],
    );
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
        bool isAlive() => !isCancelled && isar.isOpen && !controller.isClosed;
        void onDbChanged() => unawaited(emitSnapshot());
        try {
          folderSub = watchLazyInRootZone(
            () => isar.favoriteFolders
                .filter()
                .mapIdEqualTo(mapId)
                .watchLazy(fireImmediately: false),
            onDbChanged,
            isAlive: isAlive,
          );
          grenadeSub = watchLazyInRootZone(
            () => isar.grenades
                .filter()
                .layer((q) => q.map((m) => m.idEqualTo(mapId)))
                .watchLazy(fireImmediately: false),
            onDbChanged,
            isAlive: isAlive,
          );
        } on IsarError catch (e, st) {
          if (isar.isOpen && !controller.isClosed) {
            controller.addError(e, st);
          }
        }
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

  Future<void> _assignFavoriteFolderInTxn(
    int grenadeId,
    int targetFolderId, {
    required String mismatchMessage,
  }) =>
      _writeTxnInRootZone(() async {
        final grenade = await isar.grenades.get(grenadeId);
        if (grenade == null) return;
        final targetFolder = await isar.favoriteFolders.get(targetFolderId);
        if (targetFolder == null) {
          throw StateError('目标收藏夹不存在');
        }
        final grenadeMapId = await _resolveGrenadeMapId(grenade);
        if (grenadeMapId != targetFolder.mapId) {
          throw StateError(mismatchMessage);
        }
        await _updateGrenadesFavoriteInTxn(
          [grenade],
          favorite: true,
          folderId: targetFolder.id,
        );
      });

  Future<void> _bindGrenadeToFolder(
    Grenade initialGrenade, {
    required int? folderId,
    required String mismatchMessage,
    bool verifyFolderBeforeLock = false,
  }) async {
    int? preCheckedFolderMapId;
    if (verifyFolderBeforeLock && folderId != null) {
      final initialTarget = await getFolderById(folderId);
      if (!isar.isOpen) return;
      if (initialTarget == null) {
        throw StateError('目标收藏夹不存在');
      }
      preCheckedFolderMapId = initialTarget.mapId;
    }

    final mapId = await runInRootZonePreservingLocks(
      () => _resolveGrenadeMapId(initialGrenade),
    );
    if (!isar.isOpen) return;
    if (preCheckedFolderMapId != null && mapId != preCheckedFolderMapId) {
      throw StateError(mismatchMessage);
    }

    await _runSerializedForMap(isar, mapId, () async {
      if (!isar.isOpen) return;
      int resolvedFolderId;
      if (verifyFolderBeforeLock && folderId != null) {
        resolvedFolderId = folderId;
      } else {
        final latest = await _readRootZoneOrNull(
            () => isar.grenades.get(initialGrenade.id));
        if (latest == null || !isar.isOpen) return;
        final folder = folderId != null
            ? await _requireFolderForMap(
                targetFolderId: folderId,
                mapId: mapId,
                mismatchMessage: mismatchMessage,
              )
            : await getOrCreateDefaultFolder(mapId);
        if (!isar.isOpen) return;
        resolvedFolderId = folder.id;
      }
      await _assignFavoriteFolderInTxn(
        initialGrenade.id,
        resolvedFolderId,
        mismatchMessage: mismatchMessage,
      );
    });
  }

  Future<void> setFavorite(
    int grenadeId, {
    required bool favorite,
    int? folderId,
  }) {
    return runIsarGuarded(
      isar,
      () async {
        final initialGrenade =
            await _readRootZoneOrNull(() => isar.grenades.get(grenadeId));
        if (initialGrenade == null || !isar.isOpen) return;

        if (!favorite) {
          final mapId = await runInRootZonePreservingLocks(
            () => _tryResolveGrenadeMapId(initialGrenade),
          );
          if (!isar.isOpen) return;
          Future<void> runUnfavorite() => _writeTxnInRootZone(() async {
                final grenade = await isar.grenades.get(grenadeId);
                if (grenade == null) return;
                await _updateGrenadesFavoriteInTxn(
                  [grenade],
                  favorite: false,
                  folderId: null,
                );
              });
          if (mapId != null) {
            await _runSerializedForMap(isar, mapId, runUnfavorite);
          } else {
            await runUnfavorite();
          }
          return;
        }

        await _bindGrenadeToFolder(
          initialGrenade,
          folderId: folderId,
          mismatchMessage: '不能跨地图收藏到其他收藏夹',
        );
      },
      onClosed: () {},
    );
  }

  Future<void> moveFavorite(int grenadeId, int targetFolderId) {
    return runIsarGuarded(
      isar,
      () async {
        final initialGrenade =
            await _readRootZoneOrNull(() => isar.grenades.get(grenadeId));
        if (initialGrenade == null || !isar.isOpen) return;
        await _bindGrenadeToFolder(
          initialGrenade,
          folderId: targetFolderId,
          mismatchMessage: '不能移动到其他地图收藏夹',
          verifyFolderBeforeLock: true,
        );
      },
      onClosed: () {},
    );
  }

  Future<void> deleteFolder(
    int folderId,
    FavoriteFolderDeleteStrategy strategy, {
    bool recordSyncTombstone = true,
    bool touchUpdatedAt = true,
  }) {
    return runIsarGuarded(
      isar,
      () async {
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
            mapNameForTombstone = await _readRootZoneOrNull(
              () async => (await isar.gameMaps.get(currentFolder.mapId))?.name,
            );
            if (!isar.isOpen) return;
          }

          final currentNameKey =
              effectiveFolderNameKey(currentFolder.name, currentFolder.nameKey);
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

          await _writeTxnInRootZone(() async {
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
                    verifiedTarget = await getOrCreateDefaultFolderInTxn(
                      isar,
                      folder.mapId,
                      minStrictlyAfterMs: defaultTombstoneDeletedAtMs,
                    );
                    createdFallbackDefaultUpdatedAtMs =
                        verifiedTarget.updatedAt.millisecondsSinceEpoch;
                  }
                }
                if (verifiedTarget.id == folder.id) {
                  throw StateError('默认收藏夹不可使用“迁移到默认收藏夹”删除');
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
            final map = needMap ? await isar.gameMaps.get(folder.mapId) : null;
            fallbackDefaultMapName = map?.name;
            deleted = await isar.favoriteFolders.delete(folder.id);
            if (deleted && recordSyncTombstone && map != null) {
              final nameKey =
                  effectiveFolderNameKey(folder.name, folder.nameKey);
              final deletedAtMs = _nextMonotonicTimestamp(
                strictlyAfterDates: [folder.updatedAt],
                strictlyAfterMs: [existingTombstoneDeletedAtMs],
              ).millisecondsSinceEpoch;
              tombstoneData = (
                entityKey: favoriteFolderRefKey(
                  mapName: map.name,
                  nameKey: nameKey,
                ),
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
      },
      onClosed: () {},
    );
  }
}
