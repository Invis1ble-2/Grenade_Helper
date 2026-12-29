part of '../map_screen.dart';

extension _MapScreenPersistence on _MapScreenState {
  void _applyCoordsToGrenade(
    Grenade target,
    double x,
    double y, {
    required bool isImpact,
    required DateTime now,
  }) {
    if (isImpact) {
      applyImpactPointMoveToGrenade(target, x, y, now: now);
    } else {
      _applyThrowPosition(target, x, y, updatedAt: now);
      target.hasLocalEdits = true;
    }
  }

  void _syncGrenadeCoordsInMemory(
    Grenade memory,
    Grenade persisted, {
    required bool isImpact,
  }) {
    if (isImpact) {
      syncPersistedGrenadeImpactFields(memory, persisted);
      return;
    }
    memory.xRatio = persisted.xRatio;
    memory.yRatio = persisted.yRatio;
    if (persisted.type == GrenadeType.wallbang &&
        persisted.impactXRatio == null &&
        persisted.impactYRatio == null) {
      memory.impactXRatio = null;
      memory.impactYRatio = null;
    }
    memory.updatedAt = persisted.updatedAt;
    memory.hasLocalEdits = true;
  }

  ({
    List<ImpactGroup> groupsToUpdate,
    List<int> groupIdsToDelete,
    List<Grenade> updatedGrenades,
    List<MovedImpactGroupSnapshot> movedGroupSnapshots,
    List<ImpactGroup> unmovedGroups,
  }) _resolveMovedImpactGroups({
    required List<ImpactGroup> candidates,
    required List<Grenade> allLayerGrenades,
    required List<({Grenade memory, Grenade persisted})> updatedPairs,
    required double x,
    required double y,
    required DateTime now,
    double? oldX,
    double? oldY,
  }) {
    final movedIds = <int>{
      for (final pair in updatedPairs) pair.persisted.id,
    };
    final referencedGroupIds = <int>{
      for (final pair in updatedPairs)
        if (pair.persisted.impactGroupId != null) pair.persisted.impactGroupId!,
    };
    final unmovedReferencedGroupIds = <int>{};
    var hasUnmovedAtOld = false;
    for (final g in allLayerGrenades) {
      if (movedIds.contains(g.id)) continue;
      if (g.impactGroupId != null) {
        unmovedReferencedGroupIds.add(g.impactGroupId!);
      }
      if (!hasUnmovedAtOld &&
          oldX != null &&
          oldY != null &&
          g.type != GrenadeType.wallbang &&
          g.impactXRatio != null &&
          g.impactYRatio != null &&
          isWithinImpactRadius(g.impactXRatio!, g.impactYRatio!, oldX, oldY)) {
        hasUnmovedAtOld = true;
      }
    }
    final groupById = <int, ImpactGroup>{
      for (final group in candidates) group.id: group,
    };
    final updatedGrenadesById = <int, Grenade>{};
    for (final pair in updatedPairs) {
      final gid = pair.persisted.impactGroupId;
      if (gid == null || !unmovedReferencedGroupIds.contains(gid)) continue;
      final group = groupById[gid];
      if (group == null) continue;
      if (!isWithinImpactGroupRadius(group, x, y)) {
        pair.persisted.impactGroupId = null;
        updatedGrenadesById[pair.persisted.id] = pair.persisted;
      }
    }
    final movingGroups = <ImpactGroup>[];
    final unmovedGroups = <ImpactGroup>[];
    for (final group in candidates) {
      final isProtectedByUnmoved = unmovedReferencedGroupIds.contains(group.id);
      var shouldMove =
          !isProtectedByUnmoved && referencedGroupIds.contains(group.id);
      if (!isProtectedByUnmoved &&
          !shouldMove &&
          !hasUnmovedAtOld &&
          oldX != null &&
          oldY != null) {
        shouldMove = isWithinImpactGroupRadius(group, oldX, oldY);
      }
      if (shouldMove) {
        movingGroups.add(group);
      } else {
        unmovedGroups.add(group);
      }
    }

    final groupsToUpdate = <ImpactGroup>[];
    final groupIdsToDelete = <int>[];
    final movedGroupSnapshots = <MovedImpactGroupSnapshot>[];

    ImpactGroup? findMergeTarget(ImpactGroup source) {
      final sourceNameKey = normalizeImpactGroupName(source.name);
      for (final target in unmovedGroups) {
        if (target.id == source.id ||
            target.layerId != source.layerId ||
            target.type != source.type) {
          continue;
        }
        if (normalizeImpactGroupName(target.name) != sourceNameKey) continue;
        if (isWithinImpactGroupRadius(target, x, y)) {
          return target;
        }
      }
      for (final target in groupsToUpdate) {
        if (target.id == source.id ||
            target.layerId != source.layerId ||
            target.type != source.type) {
          continue;
        }
        if (normalizeImpactGroupName(target.name) == sourceNameKey) {
          return target;
        }
      }
      return null;
    }

    for (final group in movingGroups) {
      final oldUpdatedAtMs = group.updatedAt.millisecondsSinceEpoch;
      final mergeTarget = findMergeTarget(group);
      if (mergeTarget != null) {
        for (final pair in updatedPairs) {
          if (pair.persisted.impactGroupId == group.id) {
            pair.persisted.impactGroupId = mergeTarget.id;
            updatedGrenadesById[pair.persisted.id] = pair.persisted;
          }
        }
        groupIdsToDelete.add(group.id);
        movedGroupSnapshots.add((
          group: group,
          oldX: group.impactXRatio,
          oldY: group.impactYRatio,
          oldUpdatedAtMs: oldUpdatedAtMs,
          deleted: true,
        ));
      } else {
        movedGroupSnapshots.add((
          group: group,
          oldX: group.impactXRatio,
          oldY: group.impactYRatio,
          oldUpdatedAtMs: oldUpdatedAtMs,
          deleted: false,
        ));
        group.impactXRatio = x;
        group.impactYRatio = y;
        group.updatedAt = resolveMonotonicImpactGroupTimestamp(
          candidate: now,
          strictlyAfterMs: [oldUpdatedAtMs],
        );
        groupsToUpdate.add(group);
      }
    }

    return (
      groupsToUpdate: groupsToUpdate,
      groupIdsToDelete: groupIdsToDelete,
      updatedGrenades: updatedGrenadesById.values.toList(growable: false),
      movedGroupSnapshots: movedGroupSnapshots,
      unmovedGroups: unmovedGroups,
    );
  }

  ({
    _CoordPersistOutcome outcome,
    Future<void>? tombstoneTask,
  }) _finalizePersistedGrenadeCoords({
    required Isar isar,
    required bool rejectedByOverlap,
    required bool isImpact,
    required List<({Grenade memory, Grenade persisted})> updatedPairs,
    required List<MovedImpactGroupSnapshot> movedGroupSnapshots,
    required List<ImpactGroup> unmovedLayerGroups,
    required Map<int, String> layerNamesById,
    required String? movedMapName,
    required DateTime now,
  }) {
    if (rejectedByOverlap) {
      if (mounted) {
        _showStatusSnackBar(
          isImpact ? '爆点不能与投掷点重合，请选择其他位置' : '投掷点不能与爆点重合，请选择其他位置',
          Colors.orange,
          duration: const Duration(seconds: 2),
        );
      }
      return (
        outcome: _CoordPersistOutcome.rejectedByOverlap,
        tombstoneTask: null,
      );
    }
    for (final pair in updatedPairs) {
      _syncGrenadeCoordsInMemory(
        pair.memory,
        pair.persisted,
        isImpact: isImpact,
      );
    }
    _invalidateClusterCaches();
    sendOverlayCommand('reload_data');
    final tombstoneTask = movedGroupSnapshots.isNotEmpty &&
            layerNamesById.isNotEmpty &&
            movedMapName != null
        ? recordMovedImpactGroupTombstones(
            isar: isar,
            mapName: movedMapName,
            layerNamesById: layerNamesById,
            movedGroups: movedGroupSnapshots,
            unmovedGroups: unmovedLayerGroups,
            deletedAt: now,
          )
        : null;
    return (
      outcome: _CoordPersistOutcome.saved,
      tombstoneTask: tombstoneTask,
    );
  }

  Set<int> _extractReferencedImpactGroupIds(
    List<({Grenade memory, Grenade persisted})> pairs,
  ) =>
      <int>{
        for (final pair in pairs)
          if (pair.persisted.impactGroupId != null)
            pair.persisted.impactGroupId!,
      };

  Set<int> _collectMovedGroupLayerIds(
    List<MovedImpactGroupSnapshot> movedGroupSnapshots,
    List<ImpactGroup> unmovedLayerGroups,
  ) =>
      <int>{
        for (final m in movedGroupSnapshots) m.group.layerId,
        for (final u in unmovedLayerGroups) u.layerId,
      };

  _CoordPersistOutcome _persistGrenadesCoordsSync(
    Iterable<Grenade> grenades,
    double x,
    double y, {
    required bool isImpact,
    int? layerId,
    double? oldX,
    double? oldY,
  }) {
    final isar = _isar;
    if (!isar.isOpen) return _CoordPersistOutcome.skippedClosed;
    final now = DateTime.now();
    final updatedPairs = <({Grenade memory, Grenade persisted})>[];
    var movedGroupSnapshots = const <MovedImpactGroupSnapshot>[];
    var unmovedLayerGroups = const <ImpactGroup>[];
    final layerNamesById = <int, String>{};
    String? movedMapName;
    var rejectedByOverlap = false;
    isar.writeTxnSync(() {
      if (!isar.isOpen) throw StateError('数据库已关闭');
      final targets = <({Grenade memory, Grenade persisted})>[];
      for (final g in grenades) {
        final target = isar.grenades.getSync(g.id);
        if (target == null) continue;
        if (_hasZeroLengthCollision(target, x, y, isImpact: isImpact)) {
          rejectedByOverlap = true;
          return;
        }
        targets.add((memory: g, persisted: target));
      }
      for (final pair in targets) {
        _applyCoordsToGrenade(
          pair.persisted,
          x,
          y,
          isImpact: isImpact,
          now: now,
        );
        isar.grenades.putSync(pair.persisted);
        updatedPairs.add(pair);
      }
      if (isImpact && updatedPairs.isNotEmpty) {
        var resolvedLayerId = layerId;
        if (resolvedLayerId == null) {
          for (final pair in updatedPairs) {
            pair.persisted.layer.loadSync();
            final id = pair.persisted.layer.value?.id;
            if (id != null) {
              resolvedLayerId = id;
              break;
            }
          }
        }
        final targetLayerId = resolvedLayerId;
        final referencedGroupIds =
            _extractReferencedImpactGroupIds(updatedPairs);
        final allLayerGrenades = targetLayerId != null
            ? isar.grenades
                .filter()
                .layer((q) => q.idEqualTo(targetLayerId))
                .findAllSync()
            : const <Grenade>[];
        final candidates = targetLayerId != null
            ? isar.impactGroups
                .filter()
                .layerIdEqualTo(targetLayerId)
                .findAllSync()
            : isar.impactGroups
                .getAllSync(referencedGroupIds.toList())
                .whereType<ImpactGroup>()
                .toList();
        final resolved = _resolveMovedImpactGroups(
          candidates: candidates,
          allLayerGrenades: allLayerGrenades,
          updatedPairs: updatedPairs,
          x: x,
          y: y,
          now: now,
          oldX: oldX,
          oldY: oldY,
        );
        if (resolved.updatedGrenades.isNotEmpty) {
          isar.grenades.putAllSync(resolved.updatedGrenades);
        }
        if (resolved.groupsToUpdate.isNotEmpty) {
          isar.impactGroups.putAllSync(resolved.groupsToUpdate);
        }
        if (resolved.groupIdsToDelete.isNotEmpty) {
          isar.impactGroups.deleteAllSync(resolved.groupIdsToDelete);
        }
        if (resolved.movedGroupSnapshots.isNotEmpty) {
          movedGroupSnapshots = resolved.movedGroupSnapshots;
          unmovedLayerGroups = resolved.unmovedGroups;
          if (targetLayerId == null) {
            final movedIds =
                resolved.movedGroupSnapshots.map((e) => e.group.id).toSet();
            final movedLayerIds = resolved.movedGroupSnapshots
                .map((e) => e.group.layerId)
                .toSet();
            unmovedLayerGroups = [
              for (final lid in movedLayerIds)
                ...isar.impactGroups
                    .filter()
                    .layerIdEqualTo(lid)
                    .findAllSync()
                    .where((g) => !movedIds.contains(g.id)),
            ];
          }
          for (final lid in _collectMovedGroupLayerIds(
            movedGroupSnapshots,
            unmovedLayerGroups,
          )) {
            if (layerNamesById.containsKey(lid)) continue;
            final layer = isar.mapLayers.getSync(lid);
            if (layer == null) continue;
            layerNamesById[lid] = layer.name;
            if (movedMapName == null) {
              layer.map.loadSync();
              movedMapName = layer.map.value?.name;
            }
          }
          movedMapName ??= widget.gameMap.name;
        }
      }
    });
    final result = _finalizePersistedGrenadeCoords(
      isar: isar,
      rejectedByOverlap: rejectedByOverlap,
      isImpact: isImpact,
      updatedPairs: updatedPairs,
      movedGroupSnapshots: movedGroupSnapshots,
      unmovedLayerGroups: unmovedLayerGroups,
      layerNamesById: layerNamesById,
      movedMapName: movedMapName,
      now: now,
    );
    if (result.tombstoneTask != null) {
      unawaited(result.tombstoneTask);
    }
    return result.outcome;
  }

  Future<_CoordPersistOutcome> _persistGrenadesCoordsAsync(
    Iterable<Grenade> grenades,
    double x,
    double y, {
    required bool isImpact,
    int? layerId,
    double? oldX,
    double? oldY,
  }) async {
    final isar = _isar;
    if (!isar.isOpen) return _CoordPersistOutcome.skippedClosed;
    final now = DateTime.now();
    final updatedPairs = <({Grenade memory, Grenade persisted})>[];
    var movedGroupSnapshots = const <MovedImpactGroupSnapshot>[];
    var unmovedLayerGroups = const <ImpactGroup>[];
    final layerNamesById = <int, String>{};
    String? movedMapName;
    var rejectedByOverlap = false;
    await isar.writeTxn(() async {
      if (!isar.isOpen) throw StateError('数据库已关闭');
      final targets = <({Grenade memory, Grenade persisted})>[];
      for (final g in grenades) {
        final freshG = await isar.grenades.get(g.id);
        if (freshG == null) continue;
        if (_hasZeroLengthCollision(freshG, x, y, isImpact: isImpact)) {
          rejectedByOverlap = true;
          return;
        }
        targets.add((memory: g, persisted: freshG));
      }
      if (!isar.isOpen) throw StateError('数据库已关闭');
      for (final pair in targets) {
        _applyCoordsToGrenade(
          pair.persisted,
          x,
          y,
          isImpact: isImpact,
          now: now,
        );
        await isar.grenades.put(pair.persisted);
        updatedPairs.add(pair);
      }
      if (isImpact && updatedPairs.isNotEmpty) {
        var resolvedLayerId = layerId;
        if (resolvedLayerId == null) {
          for (final pair in updatedPairs) {
            await pair.persisted.layer.load();
            final id = pair.persisted.layer.value?.id;
            if (id != null) {
              resolvedLayerId = id;
              break;
            }
          }
        }
        if (!isar.isOpen) throw StateError('数据库已关闭');
        final targetLayerId = resolvedLayerId;
        final referencedGroupIds =
            _extractReferencedImpactGroupIds(updatedPairs);
        final allLayerGrenades = targetLayerId != null
            ? await isar.grenades
                .filter()
                .layer((q) => q.idEqualTo(targetLayerId))
                .findAll()
            : const <Grenade>[];
        final candidates = targetLayerId != null
            ? await isar.impactGroups
                .filter()
                .layerIdEqualTo(targetLayerId)
                .findAll()
            : (await isar.impactGroups.getAll(referencedGroupIds.toList()))
                .whereType<ImpactGroup>()
                .toList();
        final resolved = _resolveMovedImpactGroups(
          candidates: candidates,
          allLayerGrenades: allLayerGrenades,
          updatedPairs: updatedPairs,
          x: x,
          y: y,
          now: now,
          oldX: oldX,
          oldY: oldY,
        );
        if (!isar.isOpen) throw StateError('数据库已关闭');
        if (resolved.updatedGrenades.isNotEmpty) {
          await isar.grenades.putAll(resolved.updatedGrenades);
        }
        if (resolved.groupsToUpdate.isNotEmpty) {
          await isar.impactGroups.putAll(resolved.groupsToUpdate);
        }
        if (resolved.groupIdsToDelete.isNotEmpty) {
          await isar.impactGroups.deleteAll(resolved.groupIdsToDelete);
        }
        if (resolved.movedGroupSnapshots.isNotEmpty) {
          movedGroupSnapshots = resolved.movedGroupSnapshots;
          unmovedLayerGroups = resolved.unmovedGroups;
          if (targetLayerId == null) {
            final movedIds =
                resolved.movedGroupSnapshots.map((e) => e.group.id).toSet();
            final movedLayerIds = resolved.movedGroupSnapshots
                .map((e) => e.group.layerId)
                .toSet();
            final nextUnmoved = <ImpactGroup>[];
            for (final lid in movedLayerIds) {
              final sameLayerGroups = await isar.impactGroups
                  .filter()
                  .layerIdEqualTo(lid)
                  .findAll();
              nextUnmoved.addAll(
                sameLayerGroups.where((g) => !movedIds.contains(g.id)),
              );
            }
            unmovedLayerGroups = nextUnmoved;
          }
          for (final lid in _collectMovedGroupLayerIds(
            movedGroupSnapshots,
            unmovedLayerGroups,
          )) {
            if (layerNamesById.containsKey(lid)) continue;
            final layer = await isar.mapLayers.get(lid);
            if (layer == null) continue;
            layerNamesById[lid] = layer.name;
            if (movedMapName == null) {
              await layer.map.load();
              movedMapName = layer.map.value?.name;
            }
          }
          movedMapName ??= widget.gameMap.name;
        }
      }
    });
    final result = _finalizePersistedGrenadeCoords(
      isar: isar,
      rejectedByOverlap: rejectedByOverlap,
      isImpact: isImpact,
      updatedPairs: updatedPairs,
      movedGroupSnapshots: movedGroupSnapshots,
      unmovedLayerGroups: unmovedLayerGroups,
      layerNamesById: layerNamesById,
      movedMapName: movedMapName,
      now: now,
    );
    if (result.tombstoneTask != null) {
      await result.tombstoneTask;
    }
    return result.outcome;
  }

  bool _shouldKeepMoveStateAfterOutcome(
    _CoordPersistOutcome outcome, {
    required String successMessage,
    required Color successColor,
    VoidCallback? onSaved,
  }) {
    if (outcome == _CoordPersistOutcome.rejectedByOverlap) {
      return true;
    }
    if (outcome == _CoordPersistOutcome.skippedClosed) {
      _showSaveFailedSnackBar('数据库已关闭');
      return false;
    }
    if (mounted) {
      _showStatusSnackBar(successMessage, successColor);
      onSaved?.call();
    }
    return false;
  }

  Future<void> _runPersistingCoords(Future<bool> Function() action) async {
    if (_isPersistingCoords) return;
    _isPersistingCoords = true;
    var keepMoveState = false;
    try {
      keepMoveState = await action();
    } catch (e) {
      _showSaveFailedSnackBar(e);
    } finally {
      _isPersistingCoords = false;
      if (!keepMoveState) {
        _clearInteractiveMoveState();
      }
    }
  }

  void _applyThrowPosition(
    Grenade grenade,
    double targetX,
    double targetY, {
    DateTime? updatedAt,
  }) {
    grenade.xRatio = targetX;
    grenade.yRatio = targetY;
    if (grenade.type == GrenadeType.wallbang &&
        grenade.impactXRatio != null &&
        grenade.impactYRatio != null &&
        isZeroLengthPointPair(
            targetX, targetY, grenade.impactXRatio!, grenade.impactYRatio!)) {
      grenade.impactXRatio = null;
      grenade.impactYRatio = null;
    }
    grenade.updatedAt = resolveMonotonicImpactGroupTimestamp(
      candidate: updatedAt ?? DateTime.now(),
      strictlyAfterMs: [grenade.updatedAt.millisecondsSinceEpoch],
    );
  }

  Future<void> _bindDefaultRoleTagInTxn(
    Isar isar,
    int grenadeId,
    int mapId,
  ) async {
    final mapTags = await isar.tags.filter().mapIdEqualTo(mapId).findAll();
    for (final tag in mapTags) {
      if (roleTagToTeamType(tag) == TeamType.all) {
        await isar.grenadeTags.put(
          GrenadeTag(grenadeId: grenadeId, tagId: tag.id),
        );
        break;
      }
    }
  }

  Future<void> _createAndOpenGrenade(
    int layerId, {
    required bool impactMode,
    required Future<Grenade?> Function(Isar isar, MapLayer layer) buildGrenade,
    bool clearTempTap = false,
  }) async {
    if (_isPushingRoute || !_isMapRouteCurrent) return;
    final isar = _isar;
    if (!isar.isOpen) return;
    _isPushingRoute = true;
    try {
      final layer = await isar.mapLayers.get(layerId);
      if (layer == null || !_isMapRouteCurrent || !isar.isOpen) return;
      final grenade = await buildGrenade(isar, layer);
      if (grenade == null || !_isMapRouteCurrent || !isar.isOpen) return;
      var id = 0;
      await isar.writeTxn(() async {
        id = await isar.grenades.put(grenade);
        grenade.layer.value = layer;
        await grenade.layer.save();
        await _bindDefaultRoleTagInTxn(isar, id, widget.gameMap.id);
      });
      sendOverlayCommand('reload_data');
      if (!mounted || !_isMapRouteCurrent) return;
      if (clearTempTap) {
        _rebuild(() => _tempTapPosition = null);
      }
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => GrenadeDetailScreen(
            grenadeId: id,
            isEditing: true,
            pickThrowPoint: impactMode,
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text('创建道具失败: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      _isPushingRoute = false;
      if (clearTempTap && mounted && _tempTapPosition != null) {
        _rebuild(() => _tempTapPosition = null);
      }
    }
  }

  Future<void> _createGrenade(int layerId,
      {bool forceThrowMode = false}) async {
    final tapPos = _tempTapPosition;
    if (tapPos == null) return;
    final impactMode = !forceThrowMode && _isImpactMode;
    await _createAndOpenGrenade(
      layerId,
      impactMode: impactMode,
      clearTempTap: true,
      buildGrenade: (_, __) async {
        final grenade = Grenade(
          title: "新道具",
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: tapPos.dx,
          yRatio: tapPos.dy,
          isNewImport: false,
          uniqueId: const Uuid().v4(),
        );
        if (impactMode) {
          grenade.impactXRatio = tapPos.dx;
          grenade.impactYRatio = tapPos.dy;
        }
        return grenade;
      },
    );
  }

  Future<void> _deleteGrenadeFromMapList(Grenade g) async {
    if (_isPushingRoute || !_isMapRouteCurrent) return;
    final confirmed = await confirmDeleteGrenadeFromMapList(context, g);
    if (!mounted || !confirmed || !_isar.isOpen) return;
    try {
      await _deleteGrenadesInBatch([g]);
      if (!mounted) return;
      _rebuild();
      _showStatusSnackBar("✓ 道具已删除", Colors.redAccent, hideCurrent: false);
    } catch (e) {
      if (!mounted) return;
      _showStatusSnackBar('删除失败: $e', Colors.red, hideCurrent: false);
    }
  }

  Future<void> _createGrenadeAtCluster(
    GrenadeCluster cluster,
    int layerId, {
    int? impactGroupId,
    int? impactTypeFilter,
  }) async {
    final impactMode = _isImpactMode;
    final selectedGroupId = impactGroupId ?? _selectedImpactGroupId;
    final selectedTypeFilter = impactTypeFilter ?? _selectedImpactTypeFilter;
    await _createAndOpenGrenade(
      layerId,
      impactMode: impactMode,
      buildGrenade: (isar, _) async {
        int? inheritedGroupId;
        var inheritedType = GrenadeType.smoke;
        var impactX = cluster.xRatio;
        var impactY = cluster.yRatio;
        if (impactMode) {
          if (selectedGroupId != null && selectedGroupId > 0) {
            final group = await isar.impactGroups.get(selectedGroupId);
            if (!_isMapRouteCurrent || !isar.isOpen) return null;
            if (group != null && group.layerId == layerId) {
              inheritedGroupId = group.id;
              inheritedType = group.type;
              impactX = group.impactXRatio;
              impactY = group.impactYRatio;
            } else if (selectedTypeFilter != null) {
              inheritedType = selectedTypeFilter;
            }
          } else if (selectedTypeFilter != null) {
            inheritedType = selectedTypeFilter;
          }
        }
        // 爆点模式下先用爆点暂代投掷点坐标，再跳转详情页拾取真实投掷点
        final grenade = Grenade(
          title: "新道具",
          type: inheritedType,
          team: TeamType.all,
          xRatio: impactMode ? impactX : cluster.xRatio,
          yRatio: impactMode ? impactY : cluster.yRatio,
          isNewImport: false,
          uniqueId: const Uuid().v4(),
        );
        if (impactMode) {
          grenade.impactXRatio = impactX;
          grenade.impactYRatio = impactY;
          grenade.impactGroupId = inheritedGroupId;
        }
        return grenade;
      },
    );
  }

  Future<void> _deleteGrenadesInBatch(List<Grenade> grenades) {
    if (grenades.isEmpty) return Future<void>.value();
    final entrySelectionEpoch = _clusterSelectionEpoch;
    final entryLayerId = _resolveCurrentLayerId();
    // 串行化删除操作，防止并发删库交错覆盖选簇状态
    return _deleteQueue.run(
      () => _performDeleteGrenadesInBatch(
        grenades,
        entrySelectionEpoch: entrySelectionEpoch,
        entryLayerId: entryLayerId,
      ),
    );
  }

  Future<void> _performDeleteGrenadesInBatch(
    List<Grenade> grenades, {
    required int entrySelectionEpoch,
    required int? entryLayerId,
  }) async {
    final deletedIds = grenades.map((g) => g.id).toSet();
    final isar = _isar;
    final selected = _selectedClusterForImpact;
    final canRefreshSelected = selected != null &&
        _clusterSelectionEpoch == entrySelectionEpoch &&
        _resolveCurrentLayerId() == entryLayerId;

    await DataService(isar).deleteGrenades(grenades);
    sendOverlayCommand('reload_data');
    if (!mounted) return;

    GrenadeCluster? updatedSelected;
    var clearTypeFilter = false;
    var clearGroupFilter = false;
    final shouldComputeSelection = canRefreshSelected &&
        _selectedClusterForImpact != null &&
        _clusterSelectionEpoch == entrySelectionEpoch &&
        _resolveCurrentLayerId() == entryLayerId;

    if (shouldComputeSelection) {
      final candidateIds = selected.grenades
          .map((g) => g.id)
          .where((id) => !deletedIds.contains(id))
          .toList();
      final aliveGrenades = candidateIds.isEmpty || !isar.isOpen
          ? <Grenade>[]
          : (await isar.grenades.getAll(candidateIds))
              .whereType<Grenade>()
              .toList();
      if (!mounted) return;
      if (_clusterSelectionEpoch == entrySelectionEpoch &&
          _resolveCurrentLayerId() == entryLayerId) {
        if (aliveGrenades.isEmpty) {
          clearTypeFilter = true;
          clearGroupFilter = true;
        } else if (aliveGrenades.length != selected.grenades.length) {
          final filteredLayerGrenades = entryLayerId == null
              ? null
              : ref
                  .read(mapFilteredGrenadesProvider(entryLayerId))
                  .asData
                  ?.value;
          final threshold = _getAdaptiveClusterThreshold(
            scale: _photoViewController.scale ?? 1.0,
            grenadeCount: filteredLayerGrenades?.length ?? aliveGrenades.length,
          );
          final reclustered = _isImpactMode
              ? clusterGrenadesByImpact(aliveGrenades, threshold: threshold)
              : clusterGrenades(aliveGrenades, threshold: threshold);
          updatedSelected = _pickNearestCluster(
            reclustered,
            selected.xRatio,
            selected.yRatio,
            maxDistance: threshold * 2.0,
          );
          if (updatedSelected == null) {
            clearTypeFilter = true;
            clearGroupFilter = true;
          } else {
            final nextGrenades = updatedSelected.grenades;
            if (_selectedImpactTypeFilter != null &&
                !nextGrenades.any((g) => g.type == _selectedImpactTypeFilter)) {
              clearTypeFilter = true;
            }
            if (_selectedImpactGroupId != null) {
              if (_selectedImpactGroupId == -1) {
                final groups = await loadImpactGroups(
                  isar,
                  updatedSelected,
                  entryLayerId,
                  threshold: _isImpactMode ? threshold : 0.02,
                );
                if (!mounted) return;
                final validGroupIds = groups.map((g) => g.id).toSet();
                if (!nextGrenades
                    .any((g) => isGrenadeUnassignedToGroup(g, validGroupIds))) {
                  clearGroupFilter = true;
                  clearTypeFilter = true;
                }
              } else if (!nextGrenades
                  .any((g) => g.impactGroupId == _selectedImpactGroupId)) {
                clearGroupFilter = true;
                clearTypeFilter = true;
              }
            }
          }
        } else {
          updatedSelected = selected;
        }
      }
    }

    _rebuild(() {
      final hasConflictingMove = (_movingSingleGrenade != null &&
              deletedIds.contains(_movingSingleGrenade!.id)) ||
          (_movingSingleImpactGrenade != null &&
              deletedIds.contains(_movingSingleImpactGrenade!.id)) ||
          (_draggingCluster != null &&
              _draggingCluster!.grenades
                  .any((g) => deletedIds.contains(g.id))) ||
          (_draggingImpactCluster != null &&
              _draggingImpactCluster!.grenades
                  .any((g) => deletedIds.contains(g.id)));
      if (hasConflictingMove) {
        _cancelInteractiveMoveOrPick();
      }
      if (shouldComputeSelection &&
          _selectedClusterForImpact != null &&
          _clusterSelectionEpoch == entrySelectionEpoch &&
          _resolveCurrentLayerId() == entryLayerId) {
        _selectedClusterForImpact = updatedSelected;
        if (updatedSelected == null) {
          _clusterSelectionEpoch++;
        }
        if (clearTypeFilter) {
          _selectedImpactTypeFilter = null;
        }
        if (clearGroupFilter) {
          _selectedImpactGroupId = null;
        }
      }
    });
  }

  Future<bool> _updateGrenadeImpactPoint(
    Grenade grenade, {
    double? x,
    double? y,
    bool clearImpactAreaStrokes = false,
  }) async {
    final isar = _isar;
    if (!isar.isOpen) return false;
    final now = DateTime.now();
    final shouldClearStrokes =
        clearImpactAreaStrokes || grenade.type == GrenadeType.wallbang;
    final deletedGroupSnapshots = <DeletedImpactGroupSnapshot>[];
    Grenade? persisted;
    await isar.writeTxn(() async {
      if (!isar.isOpen) throw StateError('数据库已关闭');
      final g = await isar.grenades.get(grenade.id);
      if (g == null) return;
      final prevGroupId = g.impactGroupId;
      final oldX = g.impactXRatio;
      final oldY = g.impactYRatio;
      final movedAway = x != null &&
          y != null &&
          oldX != null &&
          oldY != null &&
          !isWithinImpactRadius(oldX, oldY, x, y);
      if (x == null || y == null || movedAway) {
        g.description = null;
      }
      applyImpactPointMoveToGrenade(
        g,
        x,
        y,
        clearStrokes: shouldClearStrokes,
        now: now,
      );
      if (x == null || y == null || g.type == GrenadeType.wallbang) {
        g.impactGroupId = null;
      } else if (g.impactGroupId != null) {
        final group = await isar.impactGroups.get(g.impactGroupId!);
        if (group == null ||
            group.type != g.type ||
            !isWithinImpactGroupRadius(group, x, y)) {
          g.impactGroupId = null;
        }
      }
      await isar.grenades.put(g);
      persisted = g;
      deletedGroupSnapshots.addAll(
        await cleanupOrphanedImpactGroupsAfterEditInTxn(
          isar: isar,
          target: g,
          prevGroupId: prevGroupId,
          wasNonWallbangImpact: g.type != GrenadeType.wallbang,
          oldX: oldX,
          oldY: oldY,
          checkUnboundNearOld: true,
        ),
      );
    });
    if (persisted != null) {
      syncPersistedGrenadeImpactFields(
        grenade,
        persisted!,
        syncDescription: true,
      );
    }
    _invalidateClusterCaches();
    sendOverlayCommand('reload_data');
    if (deletedGroupSnapshots.isNotEmpty) {
      try {
        await recordDeletedImpactGroupTombstones(
          deletedGroupSnapshots,
          deletedAt: persisted?.updatedAt ?? now,
        );
      } catch (e, st) {
        debugPrint('记录爆点分组墓碑失败: $e\n$st');
      }
    }
    return true;
  }

  Future<bool> _saveSingleImpactPosition(
    Grenade grenade,
    double targetX,
    double targetY, {
    required int layerId,
  }) async {
    if (!_isar.isOpen) {
      _showSaveFailedSnackBar('数据库已关闭');
      return false;
    }
    final fresh = await _isar.grenades.get(grenade.id);
    if (fresh == null) {
      _showSaveFailedSnackBar('道具不存在或已被删除');
      return false;
    }
    final isWallbang = fresh.type == GrenadeType.wallbang;
    if (_hasZeroLengthCollision(fresh, targetX, targetY, isImpact: true)) {
      if (mounted) {
        _showStatusSnackBar(
          '爆点不能与投掷点重合，请选择其他位置',
          Colors.orange,
          duration: const Duration(seconds: 2),
        );
      }
      return true;
    }
    final saved = await _updateGrenadeImpactPoint(
      grenade,
      x: targetX,
      y: targetY,
      clearImpactAreaStrokes: isWallbang,
    );
    if (!saved) {
      _showSaveFailedSnackBar('数据库已关闭');
      return false;
    }
    if (!mounted) return false;
    _showStatusSnackBar(
      isWallbang ? '✓ 穿线方位已更新' : '✓ 爆点位置已更新',
      isWallbang ? Colors.cyan : Colors.purpleAccent,
    );
    _reselectClusterAfterMove(grenade.id, layerId);
    return false;
  }

  Future<void> _clearWallbangLine(
    Grenade grenade,
    void Function(void Function()) setPanelState,
  ) async {
    try {
      final saved = await _updateGrenadeImpactPoint(
        grenade,
        x: null,
        y: null,
        clearImpactAreaStrokes: true,
      );
      if (!saved) {
        _showSaveFailedSnackBar('数据库已关闭');
        return;
      }
      if (!mounted) return;
      _showStatusSnackBar('穿线已清除', Colors.cyan);
    } catch (e) {
      _showSaveFailedSnackBar(e);
    } finally {
      _clearInteractiveMoveState();
      if (mounted) {
        setPanelState(() {});
      }
    }
  }

  Future<void> _runImpactAreaDrawFlow({
    required Future<
                ({
                  double? impactX,
                  double? impactY,
                  String? existingStrokes,
                  int grenadeType,
                  Future<String?> Function(String? newStrokes) onSave,
                })?>
            Function(Isar isar)
        prepare,
    required int layerId,
    void Function(void Function())? setPanelState,
  }) async {
    if (_isPushingRoute || !_isMapRouteCurrent) return;
    final isar = _isar;
    if (!isar.isOpen) return;
    _isPushingRoute = true;
    var shouldRefreshOnFinally = false;
    try {
      final setup = await prepare(isar);
      if (setup == null || !mounted || !_isMapRouteCurrent) return;

      final result = await Navigator.push<Map<String, dynamic>>(
        context,
        MaterialPageRoute(
          builder: (_) => AreaDrawScreen.impactArea(
            layerId: layerId,
            impactX: setup.impactX,
            impactY: setup.impactY,
            existingStrokes: setup.existingStrokes,
            grenadeType: setup.grenadeType,
          ),
        ),
      );
      if (!mounted) return;

      if (result != null && result.containsKey('strokes')) {
        shouldRefreshOnFinally = true;
        if (!isar.isOpen) {
          _showSaveFailedSnackBar('数据库已关闭');
          return;
        }
        final successMessage = await setup.onSave(result['strokes'] as String?);
        if (successMessage == null) return;
        sendOverlayCommand('reload_data');
        if (!mounted) return;
        _rebuild();
        setPanelState?.call(() {});
        _showStatusSnackBar(successMessage, Colors.green, hideCurrent: false);
      }
    } catch (e) {
      shouldRefreshOnFinally = true;
      _showSaveFailedSnackBar(e);
    } finally {
      _isPushingRoute = false;
      if (shouldRefreshOnFinally || _isInteractiveMoveOrPickActive) {
        _clearInteractiveMoveState();
        if (mounted) {
          setPanelState?.call(() {});
        }
      }
    }
  }

  DateTime _applyImpactAreaStrokes(
    Grenade target,
    String? newStrokes,
    DateTime now,
  ) {
    target.impactAreaStrokes = newStrokes;
    target.hasLocalEdits = true;
    final nextUpdatedAt = resolveMonotonicImpactGroupTimestamp(
      candidate: now,
      strictlyAfterMs: [target.updatedAt.millisecondsSinceEpoch],
    );
    target.updatedAt = nextUpdatedAt;
    return nextUpdatedAt;
  }

  Future<void> _openImpactAreaDrawing(Grenade grenade, int layerId) {
    return _runImpactAreaDrawFlow(
      layerId: layerId,
      prepare: (isar) async {
        if (!hasValidImpactPoint(grenade)) {
          _showStatusSnackBar(
            '请先设置爆点位置',
            Colors.orange,
            duration: const Duration(seconds: 2),
            hideCurrent: false,
          );
          return null;
        }
        return (
          impactX: grenade.impactXRatio,
          impactY: grenade.impactYRatio,
          existingStrokes: grenade.impactAreaStrokes,
          grenadeType: grenade.type,
          onSave: (newStrokes) async {
            final now = DateTime.now();
            DateTime? savedUpdatedAt;
            var updated = false;
            await isar.writeTxn(() async {
              if (!isar.isOpen) throw StateError('数据库已关闭');
              final g = await isar.grenades.get(grenade.id);
              if (g != null) {
                savedUpdatedAt = _applyImpactAreaStrokes(g, newStrokes, now);
                await isar.grenades.put(g);
                updated = true;
              }
            });
            if (!updated) return null;
            grenade.impactAreaStrokes = newStrokes;
            grenade.hasLocalEdits = true;
            grenade.updatedAt = savedUpdatedAt ?? now;
            return '✓ 爆点区域已保存';
          },
        );
      },
    );
  }

  Future<void> _openGroupImpactAreaDrawing(
    ImpactGroup group,
    List<Grenade> grenades,
    int layerId,
    void Function(void Function())? setPanelState,
  ) {
    return _runImpactAreaDrawFlow(
      layerId: layerId,
      setPanelState: setPanelState,
      prepare: (isar) async {
        final dbGroupGrenades = await isar.grenades
            .filter()
            .impactGroupIdEqualTo(group.id)
            .findAll();
        if (!_isMapRouteCurrent || !isar.isOpen) return null;
        final allGroupGrenades =
            dbGroupGrenades.isNotEmpty ? dbGroupGrenades : grenades;
        if (allGroupGrenades.isEmpty) return null;

        final referenceGrenade = allGroupGrenades.firstWhere(
          hasValidImpactPoint,
          orElse: () => allGroupGrenades.first,
        );
        if (!hasValidImpactPoint(referenceGrenade)) {
          _showStatusSnackBar(
            '分组内道具未设置爆点位置',
            Colors.orange,
            duration: const Duration(seconds: 2),
            hideCurrent: false,
          );
          return null;
        }
        String? existingStrokes;
        for (final g in allGroupGrenades) {
          if (g.impactAreaStrokes != null && g.impactAreaStrokes!.isNotEmpty) {
            existingStrokes = g.impactAreaStrokes;
            break;
          }
        }
        return (
          impactX: referenceGrenade.impactXRatio,
          impactY: referenceGrenade.impactYRatio,
          existingStrokes: existingStrokes,
          grenadeType: group.type == GrenadeType.molotov
              ? GrenadeType.molotov
              : GrenadeType.smoke,
          onSave: (newStrokes) async {
            final now = DateTime.now();
            final updatedAtById = <int, DateTime>{};
            await isar.writeTxn(() async {
              if (!isar.isOpen) throw StateError('数据库已关闭');
              final latestMembers = await isar.grenades
                  .filter()
                  .impactGroupIdEqualTo(group.id)
                  .findAll();
              final targets =
                  latestMembers.isNotEmpty ? latestMembers : allGroupGrenades;
              for (final g in targets) {
                final freshGrenade = await isar.grenades.get(g.id);
                if (freshGrenade != null) {
                  updatedAtById[freshGrenade.id] =
                      _applyImpactAreaStrokes(freshGrenade, newStrokes, now);
                  await isar.grenades.put(freshGrenade);
                }
              }
            });
            for (final g in [...allGroupGrenades, ...grenades]) {
              final savedAt = updatedAtById[g.id];
              if (savedAt == null) continue;
              g.impactAreaStrokes = newStrokes;
              g.hasLocalEdits = true;
              g.updatedAt = savedAt;
            }
            return '✓ 已同步更新分组内 ${updatedAtById.length} 个道具的爆点区域';
          },
        );
      },
    );
  }
}
