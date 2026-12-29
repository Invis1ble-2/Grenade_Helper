part of '../grenade_detail_screen.dart';

extension _GrenadeDetailPersistence on _GrenadeDetailScreenState {
  void _showSnackBar(
    String message, {
    Color? backgroundColor,
    Duration duration = const Duration(seconds: 1),
    bool hideCurrent = false,
  }) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    if (hideCurrent) messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: backgroundColor,
        duration: duration,
      ),
    );
  }

  List<GrenadeStep> _sortedSteps() {
    final steps = grenade?.steps.toList() ?? <GrenadeStep>[];
    steps.sort((a, b) => a.stepIndex.compareTo(b.stepIndex));
    return steps;
  }

  Future<void> _loadData({bool resetTitle = true}) async {
    if (!mounted) return;
    final generation = ++_loadGeneration;
    try {
      if (!_isar.isOpen) return;
      final loaded = await _isar.grenades.get(widget.grenadeId);
      if (!mounted || generation != _loadGeneration || !_isar.isOpen) return;
      List<Tag>? resolvedTags;
      int? mapId;
      if (loaded != null) {
        loaded.steps.loadSync();
        for (final step in loaded.steps) {
          step.medias.loadSync();
        }
        await loaded.layer.load();
        if (!mounted || generation != _loadGeneration || !_isar.isOpen) return;
        final layer = loaded.layer.value;
        if (layer != null) {
          await layer.map.load();
          if (!mounted || generation != _loadGeneration || !_isar.isOpen) {
            return;
          }
          mapId = layer.map.value?.id;
        }
        final boundTags = await _tagService.getGrenadeTags(loaded.id);
        if (!mounted || generation != _loadGeneration || !_isar.isOpen) return;
        final allMapTags =
            mapId != null ? await _tagService.getAllTags(mapId) : const <Tag>[];
        resolvedTags = resolveDisplayedGrenadeTags(
          allTags: allMapTags,
          boundTags: boundTags,
          grenadeTeam: loaded.team,
        );
      }
      if (!mounted || generation != _loadGeneration || !_isar.isOpen) return;
      grenade = loaded;
      _resolvedMapId = loaded == null ? null : mapId;
      final validStepIds =
          loaded?.steps.map((s) => s.id).toSet() ?? const <int>{};
      _stepKeys.removeWhere((id, _) => !validStepIds.contains(id));
      if (loaded != null) {
        if (resetTitle) {
          _titleController.text = loaded.title;
          _originalTitle = loaded.title;
        }
        _grenadeTags = resolvedTags;
      }
    } on IsarError catch (e) {
      if (!isClosedIsarError(e, _isar)) rethrow;
    } finally {
      if (mounted && generation == _loadGeneration) {
        _rebuild(() => _isLoading = false);
      }
    }
  }

  Future<void> _loadAuthorHistory() async {
    final prefs = await SharedPreferences.getInstance();
    _authorHistory =
        prefs.getStringList(_GrenadeDetailScreenState._authorHistoryKey) ?? [];
  }

  Future<void> _saveAuthorToHistory(String author) async {
    if (author.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    _authorHistory.remove(author);
    _authorHistory.insert(0, author);
    if (_authorHistory.length > 10) {
      _authorHistory = _authorHistory.sublist(0, 10);
    }
    await prefs.setStringList(
        _GrenadeDetailScreenState._authorHistoryKey, _authorHistory);
  }

  Future<DateTime?> _touchGrenadeInTxn(int grenadeId, DateTime now) async {
    final latest = await _isar.grenades.get(grenadeId);
    if (latest == null) return null;
    final nextUpdatedAt = resolveMonotonicImpactGroupTimestamp(
      candidate: now,
      strictlyAfterMs: [latest.updatedAt.millisecondsSinceEpoch],
    );
    latest.hasLocalEdits = true;
    latest.updatedAt = nextUpdatedAt;
    await _isar.grenades.put(latest);
    return nextUpdatedAt;
  }

  Future<void> _applyLocalEditAndRefresh(
    Grenade? target,
    DateTime now,
  ) async {
    if (target != null) {
      target.hasLocalEdits = true;
      target.updatedAt = now;
    }
    if (mounted) {
      _rebuild();
    }
    sendOverlayCommand('reload_data');
    if (!mounted || !_isar.isOpen) return;
    await _loadData(resetTitle: false);
  }

  Future<void> _markAsLocallyEdited() async {
    if (!mounted || grenade == null || _isDeleting || !_isar.isOpen) return;
    final now = DateTime.now();
    final savedAt = await _runTrackedWriteTxn<DateTime?>(() async {
      if (!_isar.isOpen) return null;
      final nextUpdatedAt = await _touchGrenadeInTxn(grenade!.id, now);
      return _isar.isOpen ? nextUpdatedAt : null;
    });
    if (savedAt == null || !mounted || !_isar.isOpen || grenade == null) {
      return;
    }
    grenade!.hasLocalEdits = true;
    grenade!.updatedAt = savedAt;
    _rebuild();
  }

  bool _isUpdateAborted(int actionEpoch) =>
      _isDeleting ||
      _isClosingPage ||
      !_isar.isOpen ||
      actionEpoch != _routeActionEpoch ||
      grenade == null;

  // 事务内读取最新记录再修改目标字段，避免覆盖并行更新的 team 等字段
  Future<bool> _mutateGrenadeFields(
    FutureOr<void> Function(Grenade target) updater, {
    bool cleanupOrphanedGroup = false,
    bool Function({
      required bool wasNonWallbangImpact,
      required double? oldX,
      required double? oldY,
      required Grenade latest,
    })? shouldCheckUnboundNearOld,
    int? actionEpoch,
    bool checkUpdateAborted = true,
    void Function(Grenade persisted)? syncInMemory,
    VoidCallback? onCommittedInMemory,
  }) async {
    final effectiveEpoch = actionEpoch ?? _routeActionEpoch;
    bool isAborted() => checkUpdateAborted
        ? _isUpdateAborted(effectiveEpoch)
        : (!mounted || grenade == null || _isDeleting || !_isar.isOpen);
    if (isAborted()) return false;
    final targetId = grenade!.id;
    final now = DateTime.now();
    Grenade? persisted;
    var deletedSnapshots = const <DeletedImpactGroupSnapshot>[];
    final committed = await _runTrackedWriteTxn<bool>(() async {
      if (checkUpdateAborted
          ? _isUpdateAborted(effectiveEpoch)
          : !_isar.isOpen) {
        return false;
      }
      final latest = await _isar.grenades.get(targetId);
      if ((checkUpdateAborted
              ? _isUpdateAborted(effectiveEpoch)
              : !_isar.isOpen) ||
          latest == null) {
        return false;
      }
      final prevGroupId = latest.impactGroupId;
      final wasNonWallbangImpact = latest.type != GrenadeType.wallbang &&
          latest.impactXRatio != null &&
          latest.impactYRatio != null;
      final oldX = latest.impactXRatio;
      final oldY = latest.impactYRatio;
      await updater(latest);
      if (!_isar.isOpen) return false;
      latest.updatedAt = resolveMonotonicImpactGroupTimestamp(
        candidate: now,
        strictlyAfterMs: [latest.updatedAt.millisecondsSinceEpoch],
      );
      latest.hasLocalEdits = true;
      await _isar.grenades.put(latest);
      if (!_isar.isOpen) return false;
      if (cleanupOrphanedGroup) {
        final checkUnbound = shouldCheckUnboundNearOld != null
            ? shouldCheckUnboundNearOld(
                wasNonWallbangImpact: wasNonWallbangImpact,
                oldX: oldX,
                oldY: oldY,
                latest: latest,
              )
            : (wasNonWallbangImpact &&
                (latest.type == GrenadeType.wallbang ||
                    latest.impactXRatio == null ||
                    latest.impactYRatio == null));
        deletedSnapshots = await cleanupOrphanedImpactGroupsAfterEditInTxn(
          isar: _isar,
          target: latest,
          prevGroupId: prevGroupId,
          wasNonWallbangImpact: wasNonWallbangImpact,
          oldX: oldX,
          oldY: oldY,
          checkUnboundNearOld: checkUnbound,
        );
        if (!_isar.isOpen) return false;
      }
      persisted = latest;
      return true;
    });
    if (committed != true || persisted == null || !_isar.isOpen) return false;
    final saved = persisted!;
    final persistedUpdatedAt = saved.updatedAt;
    if (grenade != null) {
      if (syncInMemory != null) {
        syncInMemory(saved);
      } else {
        await updater(grenade!);
        grenade!.team = saved.team;
      }
      grenade!.updatedAt = persistedUpdatedAt;
      grenade!.hasLocalEdits = true;
    }
    onCommittedInMemory?.call();
    await recordDeletedImpactGroupTombstones(
      deletedSnapshots,
      deletedAt: persistedUpdatedAt,
    );
    return true;
  }

  bool _isUnsetThrowPlaceholder(Grenade target) =>
      target.type != GrenadeType.wallbang &&
      hasValidImpactPoint(target) &&
      isZeroLengthPointPair(
        target.xRatio,
        target.yRatio,
        target.impactXRatio!,
        target.impactYRatio!,
      );

  bool _hasUpdateGrenadeChanges(
    Grenade target, {
    String? title,
    int? type,
    String? author,
    String? sourceUrl,
    String? sourceNote,
  }) {
    if (title != null && target.title != title) return true;
    if (type != null && target.type != type) return true;
    if (author != null) {
      final nextAuthor = author.isEmpty ? null : author;
      if (target.author != nextAuthor) return true;
    }
    if (sourceUrl != null) {
      final nextUrl = sourceUrl.isEmpty ? null : sourceUrl;
      if (target.sourceUrl != nextUrl) return true;
    }
    if (sourceNote != null) {
      final nextNote = sourceNote.isEmpty ? null : sourceNote;
      if (target.sourceNote != nextNote) return true;
    }
    return false;
  }

  Future<bool> _updateGrenade({
    String? title,
    int? type,
    String? author,
    String? sourceUrl,
    String? sourceNote,
  }) {
    final actionEpoch = _routeActionEpoch;
    if (!mounted || _isUpdateAborted(actionEpoch)) {
      return Future<bool>.value(false);
    }
    // 串行排队并在任务开始时读取最新状态，避免连续类型切换读到旧内存态
    return _updateGrenadeLock.run(() async {
      if (_isUpdateAborted(actionEpoch)) {
        return false;
      }
      final current = grenade!;
      if (!_hasUpdateGrenadeChanges(
        current,
        title: title,
        type: type,
        author: author,
        sourceUrl: sourceUrl,
        sourceNote: sourceNote,
      )) {
        return false;
      }
      ({double x, double y})? pendingSavedPlaceholder;
      var clearSavedPlaceholder = false;
      if (type != null) {
        if (current.type != GrenadeType.wallbang &&
            type == GrenadeType.wallbang) {
          pendingSavedPlaceholder = _isUnsetThrowPlaceholder(current)
              ? (x: current.xRatio, y: current.yRatio)
              : null;
          clearSavedPlaceholder = pendingSavedPlaceholder == null;
        } else if (current.type == GrenadeType.wallbang &&
            type != GrenadeType.wallbang) {
          final saved = _wallbangSavedPlaceholderPoint;
          if (saved != null &&
              !hasValidWallbangLine(current) &&
              isZeroLengthPointPair(
                current.xRatio,
                current.yRatio,
                saved.x,
                saved.y,
              )) {
            pendingSavedPlaceholder = saved;
          }
          clearSavedPlaceholder = true;
        }
      }
      final updated = await _mutateGrenadeFields(
        (target) {
          if (title != null) target.title = title;
          if (type != null) {
            final wasNonWallbang = target.type != GrenadeType.wallbang;
            final switchedWallbangBoundary =
                (target.type == GrenadeType.wallbang) !=
                    (type == GrenadeType.wallbang);
            if (target.type != type) {
              target.impactGroupId = null;
            }
            target.type = type;
            if (switchedWallbangBoundary) {
              if (wasNonWallbang && type == GrenadeType.wallbang) {
                target.impactXRatio = null;
                target.impactYRatio = null;
                target.impactAreaStrokes = null;
                target.impactGroupId = null;
                target.description = null;
              } else {
                // 从零长度占位切入穿点未改点位再切回非穿点时恢复占位坐标
                target.impactXRatio = pendingSavedPlaceholder?.x;
                target.impactYRatio = pendingSavedPlaceholder?.y;
                target.impactAreaStrokes = null;
                target.impactGroupId = null;
              }
            } else if (type == GrenadeType.wallbang) {
              target.impactAreaStrokes = null;
              target.impactGroupId = null;
              target.description = null;
              if (target.impactXRatio != null &&
                  target.impactYRatio != null &&
                  isZeroLengthPointPair(
                    target.xRatio,
                    target.yRatio,
                    target.impactXRatio!,
                    target.impactYRatio!,
                  )) {
                target.impactXRatio = null;
                target.impactYRatio = null;
              }
            }
            if (type != GrenadeType.smoke && type != GrenadeType.molotov) {
              target.impactAreaStrokes = null;
            }
          }
          if (author != null) target.author = author.isEmpty ? null : author;
          if (sourceUrl != null) {
            target.sourceUrl = sourceUrl.isEmpty ? null : sourceUrl;
          }
          if (sourceNote != null) {
            target.sourceNote = sourceNote.isEmpty ? null : sourceNote;
          }
        },
        cleanupOrphanedGroup: type != null,
        actionEpoch: actionEpoch,
        onCommittedInMemory: () {
          if (title != null) {
            _originalTitle = title;
          }
          if (clearSavedPlaceholder) {
            _wallbangSavedPlaceholderPoint = null;
          } else if (type == GrenadeType.wallbang &&
              pendingSavedPlaceholder != null) {
            _wallbangSavedPlaceholderPoint = pendingSavedPlaceholder;
          }
        },
      );
      if (!updated) {
        if (mounted && !_isDeleting && !_isClosingPage && _isar.isOpen) {
          await _loadData(resetTitle: false);
        }
        return false;
      }
      if (!_isDeleting) {
        sendOverlayCommand('reload_data');
      }
      if (!mounted || _isDeleting || _isClosingPage || !_isar.isOpen) {
        return false;
      }
      await _loadData(resetTitle: false);
      return mounted && !_isDeleting;
    });
  }

  Future<MapLayer?> _loadGrenadeLayer() async {
    if (grenade == null || !_isar.isOpen) return null;
    try {
      await grenade!.layer.load();
    } on IsarError catch (e) {
      if (!isClosedIsarError(e, _isar)) rethrow;
      return null;
    }
    if (!_isar.isOpen) return null;
    final layer = grenade!.layer.value;
    if (layer == null && !_isPageActionCancelled) {
      _showSnackBar('无法获取楼层信息');
    }
    return layer;
  }

  Future<int?> _resolveMapId() async {
    if (grenade == null || !_isar.isOpen) return null;
    try {
      await grenade!.layer.load();
      if (!_isar.isOpen) return null;
      final layer = grenade!.layer.value;
      if (layer == null) return null;
      await layer.map.load();
      if (!_isar.isOpen) return null;
      _resolvedMapId = layer.map.value?.id;
      return _resolvedMapId;
    } on IsarError catch (e) {
      if (!isClosedIsarError(e, _isar)) rethrow;
      return null;
    }
  }

  int? _resolveMapIdSync() {
    if (grenade == null) return null;
    return _resolvedMapId ??=
        loadGrenadeLayerAndMapSync(grenade!, _isar).map?.id;
  }

  bool get _isFavoriteActionAborted =>
      _isPageActionCancelled || _isHandlingPop || !context.isActiveRoute;

  Future<void> _handleFavoriteAction() async {
    if (_isAddingStep || _isHandlingFavorite || !_canStartMediaOrRouteAction) {
      return;
    }
    _isHandlingFavorite = true;
    try {
      await _runExclusiveMediaOrRouteAction(() async {
        final actionEpoch = _routeActionEpoch;
        final folderService = FavoriteFolderService(_isar);
        final currentGrenade = grenade;
        if (currentGrenade == null) return;

        if (currentGrenade.isFavorite) {
          await folderService.setFavorite(currentGrenade.id, favorite: false);
          if (_isPageActionCancelled) return;
          _showSnackBar('已取消收藏');
          await _loadData(resetTitle: false);
          return;
        }

        final mapId = await _resolveMapId();
        if (!mounted ||
            _isFavoriteActionAborted ||
            !_isCurrentDetailRoute ||
            actionEpoch != _routeActionEpoch ||
            grenade == null) {
          return;
        }
        if (mapId == null) {
          _showSnackBar('无法识别当前地图');
          return;
        }

        // 弹窗打开后自身遮挡会使 _isCurrentDetailRoute 置假，新建收藏夹仅校验路由未失活与未退场
        final folderId = await showFavoriteFolderPickerDialog(
          context,
          folderService: folderService,
          mapId: mapId,
          isCancelled: () =>
              _isFavoriteActionAborted ||
              !_isCurrentDetailRoute ||
              actionEpoch != _routeActionEpoch,
          isDialogCancelled: () =>
              _isFavoriteActionAborted || actionEpoch != _routeActionEpoch,
        );
        if (folderId == null || _isPageActionCancelled || grenade == null) {
          return;
        }

        await folderService.setFavorite(
          grenade!.id,
          favorite: true,
          folderId: folderId,
        );
        if (_isPageActionCancelled) return;
        _showSnackBar('已加入收藏夹');
        await _loadData(resetTitle: false);
      });
    } finally {
      _isHandlingFavorite = false;
    }
  }

  Future<bool> _updateImpactPoint(double x, double y) async {
    if (!mounted || grenade == null || _isDeleting || !_isar.isOpen) {
      return false;
    }
    if (grenade!.impactXRatio != null &&
        grenade!.impactYRatio != null &&
        (grenade!.impactXRatio! - x).abs() <= 1e-9 &&
        (grenade!.impactYRatio! - y).abs() <= 1e-9) {
      return false;
    }
    final committed = await _mutateGrenadeFields(
      (target) async {
        final oldX = target.impactXRatio;
        final oldY = target.impactYRatio;
        final movedAway = target.type != GrenadeType.wallbang &&
            oldX != null &&
            oldY != null &&
            !isWithinImpactRadius(oldX, oldY, x, y);
        if (movedAway) {
          target.description = null;
        }
        applyImpactPointMoveToGrenade(target, x, y);
        if (target.type == GrenadeType.wallbang) {
          target.impactGroupId = null;
        } else if (target.impactGroupId != null) {
          final group = await _isar.impactGroups.get(target.impactGroupId!);
          if (!_isar.isOpen) return;
          if (group == null ||
              group.type != target.type ||
              !isWithinImpactGroupRadius(group, x, y)) {
            target.impactGroupId = null;
          }
        }
      },
      cleanupOrphanedGroup: true,
      checkUpdateAborted: false,
      shouldCheckUnboundNearOld: ({
        required wasNonWallbangImpact,
        required oldX,
        required oldY,
        required latest,
      }) =>
          wasNonWallbangImpact &&
          oldX != null &&
          oldY != null &&
          !isWithinImpactRadius(oldX, oldY, x, y),
      syncInMemory: (persisted) {
        if (persisted.type == GrenadeType.wallbang) {
          _wallbangSavedPlaceholderPoint = null;
        }
        syncPersistedGrenadeImpactFields(
          grenade!,
          persisted,
          syncDescription: true,
        );
      },
    );
    if (!committed) {
      if (mounted && !_isDeleting && _isar.isOpen) {
        await _loadData(resetTitle: false);
      }
      return false;
    }
    if (!mounted || _isDeleting || !_isar.isOpen) return false;
    await _loadData(resetTitle: false);
    sendOverlayCommand('reload_data');
    return mounted && !_isDeleting;
  }

  bool get _isCurrentDetailRoute => mounted && context.isCurrentRoute;

  bool get _isPageActionCancelled =>
      !mounted || _isDeleting || _isClosingPage || !_isar.isOpen;

  bool get _isPageInteractionLocked =>
      _isDeleteConfirmOpen || _isDeleting || _isClosingPage || _isHandlingPop;

  bool get _canStartMediaOrRouteAction =>
      !_isPageActionCancelled &&
      grenade != null &&
      !_isDeleteConfirmOpen &&
      !_isHandlingPop &&
      !_isMediaOrRouteBusy &&
      _isCurrentDetailRoute;

  Future<void> _waitForPendingDeleteConfirm() async {
    final gate = _deleteConfirmGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
  }

  Future<void> _waitForInFlightWrites() async {
    final gate = _inFlightWriteDoneGate;
    if (_inFlightWriteCount > 0 && gate != null && !gate.isCompleted) {
      await gate.future;
    }
  }

  Future<T?> _runTrackedWriteTxn<T>(Future<T> Function() callback) async {
    if (!_isar.isOpen) return null;
    _inFlightWriteCount++;
    _inFlightWriteDoneGate ??= Completer<void>();
    try {
      return await _isar.writeTxn(callback);
    } on IsarError catch (e) {
      if (!isClosedIsarError(e, _isar)) rethrow;
      return null;
    } finally {
      _inFlightWriteCount--;
      if (_inFlightWriteCount == 0) {
        final gate = _inFlightWriteDoneGate;
        _inFlightWriteDoneGate = null;
        if (gate != null && !gate.isCompleted) {
          gate.complete();
        }
      }
    }
  }

  Future<T?> _runExclusiveMediaOrRouteAction<T>(
    Future<T> Function() action, {
    int? stepId,
  }) async {
    if (!_canStartMediaOrRouteAction ||
        (stepId != null && _busyStepIds.contains(stepId))) {
      return null;
    }
    _isMediaOrRouteBusy = true;
    if (stepId != null) {
      _busyStepIds.add(stepId);
    }
    try {
      return await action();
    } finally {
      if (stepId != null) {
        _busyStepIds.remove(stepId);
      }
      _isMediaOrRouteBusy = false;
    }
  }

  bool _isRouteActionStale(int actionEpoch) =>
      _isFavoriteActionAborted ||
      actionEpoch != _routeActionEpoch ||
      grenade == null;

  bool _canContinuePointOrAreaRoute(int actionEpoch) {
    if (_isRouteActionStale(actionEpoch)) {
      return false;
    }
    return _isCurrentDetailRoute;
  }

  Future<void> _runPointOrAreaRoute(
    Future<void> Function(int actionEpoch, MapLayer layer) action,
  ) async {
    if (_isAddingStep) return;
    await _runExclusiveMediaOrRouteAction(() async {
      final actionEpoch = _routeActionEpoch;
      final layer = await _loadGrenadeLayer();
      if (layer == null ||
          !mounted ||
          !_canContinuePointOrAreaRoute(actionEpoch)) {
        return;
      }
      await action(actionEpoch, layer);
    });
  }

  Future<void> _clearImpactPoint() async {
    if (_isAddingStep ||
        _isPageActionCancelled ||
        _isHandlingPop ||
        _isMediaOrRouteBusy ||
        grenade == null) {
      return;
    }
    if (_isUnsetThrowPlaceholder(grenade!)) {
      _showSnackBar('请先设置投掷点位', duration: const Duration(seconds: 2));
      return;
    }
    await _runExclusiveMediaOrRouteAction(() async {
      final actionEpoch = _routeActionEpoch;
      final isWallbang = grenade!.type == GrenadeType.wallbang;
      final confirm = await showClearImpactPointDialog(
        context,
        isWallbang: isWallbang,
      );
      if (confirm != true || _isRouteActionStale(actionEpoch)) return;

      final updated = await _mutateGrenadeFields(
        (target) {
          target.impactXRatio = null;
          target.impactYRatio = null;
          target.impactAreaStrokes = null;
          target.impactGroupId = null;
          target.description = null;
        },
        cleanupOrphanedGroup: true,
        actionEpoch: actionEpoch,
      );
      if (!updated || _isPageActionCancelled) return;
      await _loadData(resetTitle: false);
      if (_isPageActionCancelled) return;
      sendOverlayCommand('reload_data');
      _showSnackBar(isWallbang ? '穿线已清除' : '爆点已清除');
    });
  }

  Future<void> _deleteGrenade() async {
    final targetGrenade = grenade;
    if (targetGrenade == null ||
        _isDeleteConfirmOpen ||
        _isDeleting ||
        _isClosingPage ||
        _isHandlingPop ||
        !_isar.isOpen ||
        !_isCurrentDetailRoute) {
      return;
    }
    final actionEpoch = _routeActionEpoch;
    final pageRoute = ModalRoute.of(context);
    final nav = Navigator.of(context);
    final confirmGate = Completer<void>();
    _deleteConfirmGate = confirmGate;
    _rebuild(() => _isDeleteConfirmOpen = true);
    var deletedSuccessfully = false;
    try {
      final confirm = await showDetailDeleteConfirmDialog(
        context,
        title: '确认删除',
        content: '删除后无法恢复，确定要删除这个道具吗？',
      );
      if (confirm != true ||
          !mounted ||
          !_isar.isOpen ||
          _isClosingPage ||
          _isHandlingPop ||
          actionEpoch != _routeActionEpoch ||
          grenade == null ||
          (pageRoute != null && !pageRoute.isActive)) {
        return;
      }

      // 确认删除后立即切换删除态并递增 epoch，再唤醒挂起的在途流程以防并发写入
      _rebuild(() {
        _isDeleteConfirmOpen = false;
        _isDeleting = true;
      });
      _routeActionEpoch++;
      if (!confirmGate.isCompleted) {
        confirmGate.complete();
      }
      await _waitForInFlightWrites();
      if (!_isar.isOpen) return;

      await DataService(_isar).deleteGrenades([targetGrenade]);
      sendOverlayCommand('reload_data');
      deletedSuccessfully = true;
      if (pageRoute != null) {
        if (dismissRouteSafely(pageRoute, fallbackNavigator: nav)) {
          _isClosingPage = true;
        }
      } else if (mounted) {
        _isClosingPage = true;
        Navigator.pop(context);
      }
    } catch (e) {
      if (isClosedIsarError(e, _isar)) return;
      _showSnackBar('删除失败: $e', backgroundColor: Colors.red);
    } finally {
      if (identical(_deleteConfirmGate, confirmGate)) {
        _deleteConfirmGate = null;
      }
      _isDeleteConfirmOpen = false;
      if (!deletedSuccessfully) {
        _isDeleting = false;
      }
      if (!confirmGate.isCompleted) {
        confirmGate.complete();
      }
      if (mounted && !deletedSuccessfully) {
        _rebuild();
      }
    }
  }

  bool _hasTitleChanges() {
    if (!widget.isEditing || _originalTitle == null) return false;
    return _titleController.text != _originalTitle;
  }

  Future<bool> _submitTitle(
    String rawTitle, {
    bool showSuccessSnackBar = false,
  }) async {
    if (_isDeleting || !_isar.isOpen) return false;
    final trimmed = rawTitle.trim();
    if (trimmed.isEmpty) {
      _showSnackBar(
        '标题不能为空',
        duration: const Duration(seconds: 2),
        hideCurrent: true,
      );
      return false;
    }
    if (_titleController.text != trimmed) {
      _titleController.text = trimmed;
    }
    if (grenade != null && grenade!.title == trimmed) {
      _originalTitle = trimmed;
      return true;
    }
    final updated = await _updateGrenade(title: trimmed);
    if (!mounted || _isDeleting || _isClosingPage) return false;
    if (!updated) {
      if (grenade != null && grenade!.title == trimmed) {
        _originalTitle = trimmed;
        return true;
      }
      return false;
    }
    if (showSuccessSnackBar) {
      _showSnackBar('标题已更新', duration: const Duration(milliseconds: 500));
    }
    return true;
  }

  Future<bool> _onWillPop() async {
    if (!_hasTitleChanges()) return true;
    final result = await showUnsavedTitleDialog(context);
    if (result == 'save') {
      return _submitTitle(_titleController.text);
    }
    return result == 'discard';
  }

  Future<void> _handlePopInvoked(bool didPop) async {
    if (didPop ||
        _isHandlingPop ||
        _isDeleteConfirmOpen ||
        _isDeleting ||
        _isClosingPage) {
      return;
    }
    _isHandlingPop = true;
    _routeActionEpoch++;
    if (mounted) {
      _rebuild();
    }
    final pageRoute = ModalRoute.of(context);
    var popped = false;
    try {
      final shouldPop = await _onWillPop();
      if (shouldPop &&
          mounted &&
          !_isDeleteConfirmOpen &&
          !_isDeleting &&
          !_isClosingPage &&
          pageRoute != null &&
          pageRoute.isActive &&
          pageRoute.isCurrent) {
        _isClosingPage = true;
        popped = true;
        _rebuild();
        Navigator.of(context).pop();
      }
    } finally {
      if (!popped) {
        _isHandlingPop = false;
        if (mounted) {
          _rebuild();
        }
      }
    }
  }
}
