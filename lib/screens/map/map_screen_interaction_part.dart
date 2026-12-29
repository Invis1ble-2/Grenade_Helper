part of '../map_screen.dart';

extension _MapScreenInteraction on _MapScreenState {
  Future<void> _loadGrenadeTypePictures() async {
    if (_isLoadingGrenadeTypePictures || _grenadeTypePictures.isNotEmpty) {
      return;
    }
    _isLoadingGrenadeTypePictures = true;
    const types = [
      GrenadeType.smoke,
      GrenadeType.flash,
      GrenadeType.molotov,
      GrenadeType.he,
      GrenadeType.wallbang,
    ];
    final loaded = <int, PictureInfo>{};
    try {
      for (final type in types) {
        loaded[type] = await vg.loadPicture(
          SvgAssetLoader(
            GrenadeTypeIcon.assetForType(type),
            colorMapper: SolidSvgColorMapper(mapTypeColor(type)),
          ),
          null,
        );
      }
      if (!mounted) {
        for (final info in loaded.values) {
          info.picture.dispose();
        }
        return;
      }
      _rebuild(() => _grenadeTypePictures.addAll(loaded));
    } catch (error, stackTrace) {
      for (final info in loaded.values) {
        info.picture.dispose();
      }
      debugPrint('Failed to preload grenade type SVGs: $error\n$stackTrace');
    } finally {
      _isLoadingGrenadeTypePictures = false;
    }
  }

  Future<void> _initializeSystemTagsForCurrentMap() async {
    if (!mounted) return;
    await runIsarGuarded<void>(
      _isar,
      () => TagService(_isar)
          .initializeSystemTags(widget.gameMap.id, widget.gameMap.name),
      onClosed: () {},
    );
  }

  void _showStatusSnackBar(
    String message,
    Color backgroundColor, {
    Duration duration = const Duration(seconds: 1),
    bool hideCurrent = true,
    SnackBarAction? action,
  }) {
    final messenger = ScaffoldMessenger.of(context);
    if (hideCurrent) messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(
      content: Text(message),
      backgroundColor: backgroundColor,
      duration: duration,
      action: action,
    ));
  }

  void _showSaveFailedSnackBar(Object error) {
    if (!mounted) return;
    _showStatusSnackBar(
      '保存失败: $error',
      Colors.red,
      duration: const Duration(seconds: 2),
    );
  }

  double _getAdaptiveClusterThreshold({
    required double scale,
    required int grenadeCount,
  }) {
    final highDensityClusterMode =
        globalSettingsService?.getHighDensityClusterMode() ?? true;
    return computeAdaptiveClusterThreshold(
      scale: scale,
      grenadeCount: grenadeCount,
      highDensityClusterMode: highDensityClusterMode,
    );
  }

  List<MapLayer> _loadSortedLayers() {
    if (!_isar.isOpen) return const <MapLayer>[];
    widget.gameMap.layers.loadSync();
    final layers = widget.gameMap.layers.toList();
    layers.sort((a, b) {
      final orderCompare = a.sortOrder.compareTo(b.sortOrder);
      return orderCompare != 0 ? orderCompare : a.id.compareTo(b.id);
    });
    return layers;
  }

  void _refreshAllMapGrenadeCache({bool notify = true}) {
    final isar = _isar;
    if (!isar.isOpen) return;
    final layers = _loadSortedLayers();

    final grenades = <Grenade>[];
    final entries = <({Grenade grenade, MapLayer layer})>[];

    for (final layer in layers) {
      final layerGrenades = isar.grenades
          .filter()
          .layer((q) => q.idEqualTo(layer.id))
          .findAllSync();
      grenades.addAll(layerGrenades);
      for (final grenade in layerGrenades) {
        entries.add((grenade: grenade, layer: layer));
      }
    }

    void applyCache() {
      _invalidateClusterCaches();
      _cachedAllMapGrenades = grenades;
      _cachedAllMapGrenadeEntries = entries;
    }

    if (notify && mounted) {
      _rebuild(applyCache);
    } else {
      applyCache();
    }
  }

  void _refreshImpactGroupCache({bool notify = true}) {
    if (!mounted || !_isar.isOpen) return;
    final isar = _isar;
    final layerIds = _loadSortedLayers().map((l) => l.id).toSet();
    final nextByLayer = <int, Set<int>>{
      for (final layerId in layerIds) layerId: <int>{},
    };
    for (final group in isar.impactGroups.where().findAllSync()) {
      if (layerIds.contains(group.layerId)) {
        nextByLayer[group.layerId]!.add(group.id);
      }
    }
    void applyCache() {
      _cachedValidImpactGroupIdsByLayer = nextByLayer;
    }

    if (notify && mounted) {
      _rebuild(applyCache);
    } else {
      applyCache();
    }
  }

  Future<void> _pruneDeletedSelectedTagIds() async {
    if (!_isMapRouteActive) return;
    final targetIds = ref.read(selectedTagIdsProvider);
    if (targetIds.isEmpty) return;
    await runIsarGuarded<void>(
      _isar,
      () async {
        final existingIds = await loadValidTagIds(
          _isar,
          targetIds,
          mapId: widget.gameMap.id,
        );
        if (!_isMapRouteActive || !_isar.isOpen) return;
        final deletedIds = targetIds.difference(existingIds);
        if (deletedIds.isEmpty) return;
        final currentSelected = ref.read(selectedTagIdsProvider);
        final pruned = currentSelected.difference(deletedIds);
        if (pruned.length != currentSelected.length) {
          ref.read(selectedTagIdsProvider.notifier).state = pruned;
        }
      },
      onClosed: () {},
    );
  }

  void _invalidateClusterCaches() {
    _throwClusterCacheSource = null;
    _throwClusterCacheThreshold = null;
    _throwClusterCache = const [];
    _impactClusterCacheSource = null;
    _impactClusterCacheThreshold = null;
    _impactClusterCache = const [];
  }

  int? _resolveCurrentLayerId() {
    final layers = _loadSortedLayers();
    if (layers.isEmpty) return null;
    final layerIndex = ref.read(selectedLayerIndexProvider);
    final layer = (layerIndex >= 0 && layerIndex < layers.length)
        ? layers[layerIndex]
        : layers.last;
    return layer.id;
  }

  void _showFloatingHint(
    String message, {
    Duration duration = const Duration(seconds: 1),
  }) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      behavior: SnackBarBehavior.floating,
      duration: duration,
    ));
  }

  void _showMoveModePrompt(String message, Color backgroundColor) {
    _showStatusSnackBar(
      message,
      backgroundColor,
      duration: const Duration(seconds: 10),
      hideCurrent: false,
      action: SnackBarAction(
        label: "取消",
        textColor: Colors.white,
        onPressed: _cancelMoveInteraction,
      ),
    );
  }

  void _resetMoveAndDragFields() {
    _isMovingCluster = false;
    _isMovingImpactCluster = false;
    _draggingCluster = null;
    _dragOffset = null;
    _dragAnchorOffset = null;
    _draggingImpactCluster = null;
    _impactDragOffset = null;
    _impactDragAnchorOffset = null;
    _movingSingleGrenade = null;
    _movingSingleImpactGrenade = null;
    _isBatchedClusterLongPressDragActive = false;
    _frozenThrowBatchClusters = null;
    _frozenImpactBatchClusters = null;
  }

  void _cancelInteractiveMoveOrPick({bool hideSnackBar = true}) {
    _clusterSelectionEpoch++;
    _joystickSessionToken++;
    _resetMoveAndDragFields();
    _joystickCluster = null;
    _joystickDragOffset = null;
    _joystickImpactCluster = null;
    _impactJoystickDragOffset = null;
    final dismissJoystick = _dismissActiveJoystickSheet;
    _dismissActiveJoystickSheet = null;
    dismissJoystick?.call();
    if (hideSnackBar && mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
    }
  }

  bool _hasMissingMoveTarget(Set<int> visibleIds) {
    if (_movingSingleGrenade != null &&
        !visibleIds.contains(_movingSingleGrenade!.id)) {
      return true;
    }
    if (_movingSingleImpactGrenade != null &&
        !visibleIds.contains(_movingSingleImpactGrenade!.id)) {
      return true;
    }
    bool isClusterMissing(GrenadeCluster? cluster) =>
        cluster != null &&
        !cluster.grenades.any((g) => visibleIds.contains(g.id));
    return isClusterMissing(_draggingCluster) ||
        isClusterMissing(_joystickCluster) ||
        isClusterMissing(_draggingImpactCluster) ||
        isClusterMissing(_joystickImpactCluster);
  }

  bool _isMovingSelfSingleCluster(
    GrenadeCluster cluster, {
    required bool isImpactCluster,
  }) {
    if (cluster.grenades.length != 1) return false;
    final id = cluster.grenades.first.id;
    if (!isImpactCluster && _movingSingleGrenade != null) {
      return _movingSingleGrenade!.id == id;
    }
    if (isImpactCluster &&
        _movingSingleImpactGrenade != null &&
        !_isPickingWallbangLine) {
      return _movingSingleImpactGrenade!.id == id;
    }
    return false;
  }

  bool _hasZeroLengthCollision(
    Grenade g,
    double targetX,
    double targetY, {
    required bool isImpact,
  }) {
    if (g.type == GrenadeType.wallbang) return false;
    final ix = g.impactXRatio;
    final iy = g.impactYRatio;
    if (ix == null || iy == null) return false;
    final wasUnsetThrow = isZeroLengthPointPair(g.xRatio, g.yRatio, ix, iy);
    if (wasUnsetThrow) return false;
    if (isImpact) {
      return isZeroLengthPointPair(g.xRatio, g.yRatio, targetX, targetY);
    }
    return isZeroLengthPointPair(targetX, targetY, ix, iy);
  }

  void _cancelActiveLongPressDrag() {
    final hasDragLock = _isBatchedClusterLongPressDragActive ||
        _dragAnchorOffset != null ||
        _impactDragAnchorOffset != null ||
        _frozenThrowBatchClusters != null ||
        _frozenImpactBatchClusters != null;
    if (!hasDragLock) return;
    _rebuild(() {
      _clusterSelectionEpoch++;
      _isBatchedClusterLongPressDragActive = false;
      _frozenThrowBatchClusters = null;
      _frozenImpactBatchClusters = null;
      if (_dragAnchorOffset != null) {
        _draggingCluster = null;
        _dragOffset = null;
        _dragAnchorOffset = null;
      }
      if (_impactDragAnchorOffset != null) {
        _draggingImpactCluster = null;
        _impactDragOffset = null;
        _impactDragAnchorOffset = null;
      }
    });
  }

  List<GrenadeCluster> _getThrowClusters(
    List<Grenade> grenades, {
    required double threshold,
  }) {
    if (!identical(_throwClusterCacheSource, grenades) ||
        _throwClusterCacheThreshold != threshold) {
      _throwClusterCacheSource = grenades;
      _throwClusterCacheThreshold = threshold;
      _throwClusterCache = clusterGrenades(grenades, threshold: threshold);
    }
    return _throwClusterCache;
  }

  List<GrenadeCluster> _getImpactClusters(
    List<Grenade> grenades, {
    required double threshold,
  }) {
    if (!identical(_impactClusterCacheSource, grenades) ||
        _impactClusterCacheThreshold != threshold) {
      _impactClusterCacheSource = grenades;
      _impactClusterCacheThreshold = threshold;
      _impactClusterCache = clusterGrenadesByImpact(
        grenades,
        threshold: threshold,
      );
    }
    return _impactClusterCache;
  }

  GrenadeCluster? _hitTestClusterAtGlobalPosition(
    Offset globalPosition, {
    required List<GrenadeCluster> clusters,
    required double photoScale,
    required MapImageBounds imageBounds,
  }) {
    if (clusters.isEmpty) return null;
    final RenderBox? box =
        _stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return null;

    final local = box.globalToLocal(globalPosition);
    final safeScale = photoScale <= 0 ? 1.0 : photoScale;
    final hitRadius = 16.0 / safeScale;
    final hitRadiusSq = hitRadius * hitRadius;

    GrenadeCluster? nearest;
    var nearestDistSq = double.infinity;

    for (final cluster in clusters) {
      final center = resolveFiniteSquareCanvasPoint(
        cluster.xRatio,
        cluster.yRatio,
        imageBounds,
      );
      if (center == null) continue;
      final dx = local.dx - center.dx;
      final dy = local.dy - center.dy;
      final distSq = dx * dx + dy * dy;
      if (distSq <= hitRadiusSq && distSq < nearestDistSq) {
        nearestDistSq = distSq;
        nearest = cluster;
      }
    }

    return nearest;
  }

  bool _shouldUseJoystickMoveOnMobile() {
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return false;
    }
    return (globalSettingsService?.getMarkerMoveMode() ?? 0) == 1;
  }

  void _startClusterLongPress(
    GrenadeCluster cluster,
    Offset globalPosition, {
    required bool isImpact,
    List<GrenadeCluster>? batchedClustersSnapshot,
  }) {
    if (_shouldUseJoystickMoveOnMobile()) {
      if (batchedClustersSnapshot != null) {
        _isBatchedClusterLongPressDragActive = false;
        if (isImpact) {
          _frozenImpactBatchClusters = null;
        } else {
          _frozenThrowBatchClusters = null;
        }
      }
      _showJoystickSheet(cluster, isImpact: isImpact);
      return;
    }

    if (!cluster.xRatio.isFinite || !cluster.yRatio.isFinite) return;
    final touchRatio = _getLocalPosition(globalPosition);
    if (touchRatio == null) return;

    final frozenBatch = batchedClustersSnapshot
        ?.where((c) => !isSameCluster(c, cluster))
        .toList(growable: false);
    final origin = Offset(cluster.xRatio, cluster.yRatio);
    final anchor = touchRatio - origin;

    _rebuild(() {
      _clusterSelectionEpoch++;
      if (frozenBatch != null) {
        _isBatchedClusterLongPressDragActive = true;
        _frozenImpactBatchClusters = isImpact ? frozenBatch : null;
        _frozenThrowBatchClusters = isImpact ? null : frozenBatch;
      }
      if (isImpact) {
        _draggingImpactCluster = cluster;
        _impactDragAnchorOffset = anchor;
        _impactDragOffset = origin;
      } else {
        _draggingCluster = cluster;
        _dragAnchorOffset = anchor;
        _dragOffset = origin;
      }
    });
  }

  void _updateClusterDragOffset(
    Offset globalPosition, {
    required bool isImpact,
    bool useVisualTick = false,
  }) {
    final anchor = isImpact ? _impactDragAnchorOffset : _dragAnchorOffset;
    if (anchor == null) return;
    final touchRatio = _getLocalPosition(globalPosition);
    if (touchRatio == null) return;
    final newPos = touchRatio - anchor;
    final clamped =
        Offset(newPos.dx.clamp(0.0, 1.0), newPos.dy.clamp(0.0, 1.0));
    void assign() {
      if (isImpact) {
        _impactDragOffset = clamped;
      } else {
        _dragOffset = clamped;
      }
    }

    if (useVisualTick) {
      assign();
      _batchedDragVisualTick.value++;
    } else {
      _rebuild(assign);
    }
  }

  void _handleBatchedClusterLongPressMoveUpdate(Offset globalPosition) {
    if (_impactDragAnchorOffset != null) {
      _updateClusterDragOffset(
        globalPosition,
        isImpact: true,
        useVisualTick: true,
      );
      return;
    }
    if (_dragAnchorOffset != null) {
      _updateClusterDragOffset(
        globalPosition,
        isImpact: false,
        useVisualTick: true,
      );
    }
  }

  void _handleBatchedClusterLongPressEnd() {
    _isBatchedClusterLongPressDragActive = false;
    _frozenThrowBatchClusters = null;
    _frozenImpactBatchClusters = null;
    if (_impactDragAnchorOffset != null || _draggingImpactCluster != null) {
      _finishClusterDrag(isImpact: true);
      return;
    }
    if (_dragAnchorOffset != null || _draggingCluster != null) {
      _finishClusterDrag(isImpact: false);
    }
  }

  Offset? _getLocalPosition(Offset globalPosition) =>
      globalPositionToSquareRatio(_stackKey, globalPosition);

  void _updateOverlayState(int layerIndex) {
    if (!_supportsOverlayWindow || !_isar.isOpen) return;
    final layers = _loadSortedLayers();
    if (layerIndex >= 0 && layerIndex < layers.length) {
      setOverlayActiveMap(
        widget.gameMap,
        layers[layerIndex],
        owner: _overlayMapOwner,
      );
    }
  }

  int _getGrenadeCreateMode() {
    return globalSettingsService?.getGrenadeCreateMode() ??
        _MapScreenState._grenadeCreateModeTap;
  }

  void _showGrenadeCreateModeHint(bool isEditMode) {
    if (!mounted) return;
    final createModeText =
        _getGrenadeCreateMode() == _MapScreenState._grenadeCreateModeLongPress
            ? '长按地图新增道具'
            : '单点地图新增道具';
    final detailText =
        isEditMode ? '当前为编辑模式 · 新增方式：$createModeText' : '当前为查看模式';
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const AppSvgIcon(
              asset: 'assets/icons/ui_hint.svg',
              size: 20,
              color: Colors.white,
              semanticsLabel: '提示',
            ),
            const SizedBox(width: 10),
            Expanded(child: Text(detailText)),
          ],
        ),
        backgroundColor: Colors.blueAccent,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
      ),
    );
  }

  void _toggleAllMapListPanelCollapsed({double? maxAvailableHeight}) {
    if (maxAvailableHeight != null) {
      final bounds = MapAllGrenadesPanel.resolveHeightBounds(
        context,
        availableHeight: maxAvailableHeight,
      );
      if (bounds.maxPanelHeight <= 0) return;
      final clamped = (_allMapListPanelHeightNotifier.value as num)
          .clamp(bounds.minPanelHeight, bounds.maxPanelHeight)
          .toDouble();
      final isExpanded = clamped >= bounds.effectiveMinExpandedHeight;
      if (isExpanded) {
        _allMapListPanelHeightNotifier.value =
            MapAllGrenadesPanel.collapsedHeight;
      } else if (bounds.effectiveMinExpandedHeight.isFinite) {
        _allMapListPanelHeightNotifier.value =
            MapAllGrenadesPanel.defaultHeight;
      }
      return;
    }
    final current = _allMapListPanelHeightNotifier.value;
    final shouldExpand = current < MapAllGrenadesPanel.minExpandedHeight;
    _allMapListPanelHeightNotifier.value = shouldExpand
        ? MapAllGrenadesPanel.defaultHeight
        : MapAllGrenadesPanel.collapsedHeight;
  }

  void _resizeAllMapListPanel(double deltaDy, double maxHeight) {
    final bounds = MapAllGrenadesPanel.resolveHeightBounds(
      context,
      availableHeight: maxHeight,
    );
    if (bounds.maxPanelHeight <= 0) return;
    final clampedCurrent = (_allMapListPanelHeightNotifier.value as num)
        .clamp(bounds.minPanelHeight, bounds.maxPanelHeight)
        .toDouble();
    final next = (clampedCurrent - deltaDy)
        .clamp(bounds.minPanelHeight, bounds.maxPanelHeight);
    _allMapListPanelHeightNotifier.value = (next as num).toDouble();
  }

  void _snapAllMapListPanelHeight(double maxHeight) {
    final bounds = MapAllGrenadesPanel.resolveHeightBounds(
      context,
      availableHeight: maxHeight,
    );
    if (bounds.maxPanelHeight <= 0) return;
    if (!bounds.effectiveMinExpandedHeight.isFinite) {
      _allMapListPanelHeightNotifier.value =
          MapAllGrenadesPanel.collapsedHeight;
      return;
    }
    final current = (_allMapListPanelHeightNotifier.value as num)
        .clamp(bounds.minPanelHeight, bounds.maxPanelHeight)
        .toDouble();
    if (current <
        (bounds.minPanelHeight + bounds.effectiveMinExpandedHeight) / 2) {
      _allMapListPanelHeightNotifier.value =
          MapAllGrenadesPanel.collapsedHeight;
      return;
    }
    if (current < bounds.effectiveMinExpandedHeight) {
      _allMapListPanelHeightNotifier.value = bounds.effectiveMinExpandedHeight;
      return;
    }
    _allMapListPanelHeightNotifier.value = current;
  }

  void _tryCreateGrenadeAtGlobalPosition(Offset globalPosition, int layerId) {
    if (_isInteractiveMoveOrPickActive ||
        _isOpeningJoystickSheet ||
        _isPushingRoute) {
      return;
    }

    final isEditMode = ref.read(isEditModeProvider);
    if (!isEditMode || _selectedClusterForImpact != null) return;

    final localRatio = _getLocalPosition(globalPosition);
    if (localRatio == null) return;
    if (localRatio.dx < 0 ||
        localRatio.dx > 1 ||
        localRatio.dy < 0 ||
        localRatio.dy > 1) {
      return;
    }

    _rebuild(() {
      _tempTapPosition = Offset(localRatio.dx, localRatio.dy);
    });
    _createGrenade(layerId);
  }

  GrenadeCluster? _findClusterByGrenadeId(
    Iterable<GrenadeCluster> clusters,
    int targetId,
  ) {
    for (final cluster in clusters) {
      if (cluster.grenades.any((g) => g.id == targetId)) return cluster;
    }
    return null;
  }

  void _reselectClusterAfterMove(
    int targetId,
    int layerId, {
    bool requireStillSelected = false,
  }) {
    final expectedEpoch = _clusterSelectionEpoch;
    final expectedImpactMode = _isImpactMode;
    Future.delayed(const Duration(milliseconds: 50), () {
      if (!mounted ||
          _resolveCurrentLayerId() != layerId ||
          _clusterSelectionEpoch != expectedEpoch ||
          _isImpactMode != expectedImpactMode ||
          _isInteractiveMoveOrPickActive ||
          _joystickCluster != null ||
          _joystickImpactCluster != null ||
          (requireStillSelected && _selectedClusterForImpact == null)) {
        return;
      }
      final grenades =
          ref.read(mapFilteredGrenadesProvider(layerId)).asData?.value;
      if (grenades == null) return;
      final clusterThreshold = _getAdaptiveClusterThreshold(
        scale: _photoViewController.scale ?? 1.0,
        grenadeCount: grenades.length,
      );
      GrenadeCluster? cluster;
      if (_isImpactMode) {
        cluster = _findClusterByGrenadeId(
          _getImpactClusters(grenades, threshold: clusterThreshold),
          targetId,
        );
      } else {
        final showSpawnPoints = ref.read(showSpawnPointsProvider);
        final showCasualSpawnPoints = ref.read(showCasualSpawnPointsProvider);
        final spawnConfig = spawnPointData[widget.gameMap.name.toLowerCase()];
        if (showSpawnPoints && spawnConfig != null) {
          final partition = partitionSpawnGrenades(
            spawnConfig,
            grenades,
            includeCasual: showCasualSpawnPoints && spawnConfig.hasCasualSpawns,
          );
          cluster = _findClusterByGrenadeId(
                partition.spawnEntries.map((e) => e.cluster),
                targetId,
              ) ??
              _findClusterByGrenadeId(
                _getThrowClusters(
                  partition.regularGrenades,
                  threshold: clusterThreshold,
                ),
                targetId,
              );
        } else {
          cluster = _findClusterByGrenadeId(
            _getThrowClusters(grenades, threshold: clusterThreshold),
            targetId,
          );
        }
      }
      if (cluster == null) return;
      _rebuild(() {
        _selectedClusterForImpact = cluster;
      });
    });
  }

  void _handleTap(TapUpDetails details, int layerId) async {
    if (_isPersistingCoords) return;
    if (_isInteractiveMoveOrPickActive) {
      if (!ref.read(isEditModeProvider)) {
        _rebuild(() => _cancelInteractiveMoveOrPick());
        return;
      }
      final localRatio = _getLocalPosition(details.globalPosition);
      if (localRatio == null) return;

      final targetX = localRatio.dx;
      final targetY = localRatio.dy;
      if (targetX < 0 || targetX > 1 || targetY < 0 || targetY > 1) {
        return;
      }

      if (_movingSingleGrenade != null) {
        await _runPersistingCoords(() async {
          final movingGrenade = _movingSingleGrenade;
          if (movingGrenade == null) return false;
          final targetId = movingGrenade.id;
          final outcome = await _persistGrenadesCoordsAsync(
            [movingGrenade],
            targetX,
            targetY,
            isImpact: false,
          );
          return _shouldKeepMoveStateAfterOutcome(
            outcome,
            successMessage: "✓ 道具位置已更新",
            successColor: Colors.cyan,
            onSaved: () => _reselectClusterAfterMove(targetId, layerId),
          );
        });
        return;
      }

      if (_movingSingleImpactGrenade != null) {
        await _runPersistingCoords(() async {
          final movingImpact = _movingSingleImpactGrenade;
          if (movingImpact == null) return false;
          return _saveSingleImpactPosition(
            movingImpact,
            targetX,
            targetY,
            layerId: layerId,
          );
        });
        return;
      }

      if (_isMovingImpactCluster && _draggingImpactCluster != null) {
        await _persistMovingClusterTo(
          _draggingImpactCluster!,
          targetX,
          targetY,
          isImpact: true,
          layerId: layerId,
          successMessage: "✓ 爆点已移动",
          successColor: Colors.purpleAccent,
        );
        return;
      }

      if (_isMovingCluster && _draggingCluster != null) {
        await _persistMovingClusterTo(
          _draggingCluster!,
          targetX,
          targetY,
          isImpact: false,
          successMessage: "✓ 点位已移动",
          successColor: Colors.green,
        );
        return;
      }
      return;
    }

    final isEditMode = ref.read(isEditModeProvider);
    if (!isEditMode) return;
    if (_getGrenadeCreateMode() != _MapScreenState._grenadeCreateModeTap) {
      return;
    }
    _tryCreateGrenadeAtGlobalPosition(details.globalPosition, layerId);
  }

  Future<void> _persistMovingClusterTo(
    GrenadeCluster draggingCluster,
    double targetX,
    double targetY, {
    required bool isImpact,
    int? layerId,
    required String successMessage,
    required Color successColor,
  }) =>
      _runPersistingCoords(() async {
        final outcome = await _persistGrenadesCoordsAsync(
          draggingCluster.grenades,
          targetX,
          targetY,
          isImpact: isImpact,
          layerId: isImpact ? layerId : null,
          oldX: isImpact ? draggingCluster.xRatio : null,
          oldY: isImpact ? draggingCluster.yRatio : null,
        );
        return _shouldKeepMoveStateAfterOutcome(
          outcome,
          successMessage: successMessage,
          successColor: successColor,
        );
      });

  Future<bool> _clearNewImportFlags(Iterable<Grenade> grenades) async {
    final targets = grenades.where((g) => g.isNewImport).toList();
    if (targets.isEmpty || !_isar.isOpen) return false;
    try {
      final clearedIds = <int>{};
      await _isar.writeTxn(() async {
        if (!_isar.isOpen) throw StateError('数据库已关闭');
        for (final g in targets) {
          final fresh = await _isar.grenades.get(g.id);
          if (fresh != null && fresh.isNewImport) {
            fresh.isNewImport = false;
            await _isar.grenades.put(fresh);
          }
          clearedIds.add(g.id);
        }
      });
      for (final g in targets) {
        if (clearedIds.contains(g.id)) {
          g.isNewImport = false;
        }
      }
      return clearedIds.isNotEmpty;
    } catch (e, st) {
      debugPrint('清除新导入标记失败: $e\n$st');
      return false;
    }
  }

  void _switchToLayerById(int? targetLayerId, {String? layerName}) {
    if (targetLayerId == null) return;
    final layers = _loadSortedLayers();
    final targetIndex = layers.indexWhere((l) => l.id == targetLayerId);
    if (targetIndex != -1 &&
        targetIndex != ref.read(selectedLayerIndexProvider)) {
      ref.read(selectedLayerIndexProvider.notifier).state = targetIndex;
      _showFloatingHint(
        "已跳转至 ${layerName ?? layers[targetIndex].name}",
        duration: const Duration(milliseconds: 800),
      );
    }
  }

  void _onSearchResultSelected(Grenade g) {
    if (!_isar.isOpen) return;
    final layer = loadGrenadeLayerAndMapSync(g, _isar).layer;
    if (!_isar.isOpen) return;
    _closeClusterPanel();
    _switchToLayerById(layer?.id, layerName: layer?.name);
    _handleGrenadeTap(g, isEditing: ref.read(isEditModeProvider));
  }

  Future<void> _handleGrenadeTap(Grenade g, {required bool isEditing}) async {
    if (_isPushingRoute || !_isMapRouteCurrent) return;
    final isar = _isar;
    if (!isar.isOpen) return;
    _isPushingRoute = true;
    try {
      if (_isInteractiveMoveOrPickActive ||
          _isOpeningJoystickSheet ||
          _dismissActiveJoystickSheet != null) {
        _rebuild(() => _cancelInteractiveMoveOrPick());
      }
      await _clearNewImportFlags([g]);
      if (!mounted || !_isMapRouteCurrent || !isar.isOpen) return;
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => GrenadeDetailScreen(
            grenadeId: g.id,
            isEditing: isEditing,
            pickThrowPoint: _isImpactMode,
          ),
        ),
      );
    } finally {
      _isPushingRoute = false;
    }
  }

  void _handleClusterTap(
    GrenadeCluster cluster,
    int layerId, {
    TapUpDetails? tapDetails,
  }) async {
    if (_isPersistingCoords) return;
    if (_isInteractiveMoveOrPickActive && !ref.read(isEditModeProvider)) {
      _rebuild(() => _cancelInteractiveMoveOrPick());
      return;
    }

    if (_movingSingleGrenade != null) {
      if (tapDetails != null &&
          _isMovingSelfSingleCluster(cluster, isImpactCluster: false)) {
        _handleTap(tapDetails, layerId);
        return;
      }
      if (cluster.grenades.any((g) => g.id == _movingSingleGrenade!.id)) {
        _showFloatingHint("不能合并到自己所在的点位");
        return;
      }

      await _runPersistingCoords(() async {
        final movingGrenade = _movingSingleGrenade;
        if (movingGrenade == null) return false;
        final outcome = await _persistGrenadesCoordsAsync(
          [movingGrenade],
          cluster.grenades.first.xRatio,
          cluster.grenades.first.yRatio,
          isImpact: false,
        );
        return _shouldKeepMoveStateAfterOutcome(
          outcome,
          successMessage: "✓ 已合并到既有点位",
          successColor: Colors.blue,
        );
      });
      return;
    }

    // 处理单个爆点移动
    if (_movingSingleImpactGrenade != null && !_isPickingWallbangLine) {
      if (tapDetails != null &&
          _isMovingSelfSingleCluster(cluster, isImpactCluster: true)) {
        _handleTap(tapDetails, layerId);
        return;
      }
      await _runPersistingCoords(() async {
        final movingImpact = _movingSingleImpactGrenade;
        if (movingImpact == null) return false;
        return _saveSingleImpactPosition(
          movingImpact,
          cluster.xRatio,
          cluster.yRatio,
          layerId: layerId,
        );
      });
      return;
    }

    if (_isMovingImpactCluster && _draggingImpactCluster != null) {
      final dragging = _draggingImpactCluster!;
      if (_clustersShareGrenade(dragging, cluster)) {
        _showFloatingHint("不能合并到自己所在的爆点");
        return;
      }
      await _persistMovingClusterTo(
        dragging,
        cluster.xRatio,
        cluster.yRatio,
        isImpact: true,
        layerId: layerId,
        successMessage: "✓ 爆点已合并",
        successColor: Colors.purpleAccent,
      );
      return;
    }

    if (_isMovingCluster && _draggingCluster != null) {
      final dragging = _draggingCluster!;
      if (_clustersShareGrenade(dragging, cluster)) {
        _showFloatingHint("不能合并到自己所在的点位");
        return;
      }
      await _persistMovingClusterTo(
        dragging,
        cluster.grenades.first.xRatio,
        cluster.grenades.first.yRatio,
        isImpact: false,
        successMessage: "✓ 点位已合并",
        successColor: Colors.blue,
      );
      return;
    }

    _showClusterBottomSheet(cluster, layerId);
  }

  bool _clustersShareGrenade(GrenadeCluster a, GrenadeCluster b) {
    final idsA = a.grenades.map((g) => g.id).toSet();
    return b.grenades.any((g) => idsA.contains(g.id));
  }

  void _showClusterBottomSheet(GrenadeCluster cluster, int layerId) async {
    _rebuild(() {
      if (_isInteractiveMoveOrPickActive ||
          _isOpeningJoystickSheet ||
          _dismissActiveJoystickSheet != null) {
        _cancelInteractiveMoveOrPick();
      }
      if (!isSameCluster(_selectedClusterForImpact, cluster)) {
        _clusterSelectionEpoch++;
        _selectedImpactGroupId = null;
        _selectedImpactTypeFilter = null;
      }
      _selectedClusterForImpact = cluster;
    });

    if (await _clearNewImportFlags(cluster.grenades) && mounted) {
      _rebuild();
    }
  }

  void _closeClusterPanel() {
    _rebuild(() {
      _clusterSelectionEpoch++;
      _selectedClusterForImpact = null;
      _selectedImpactTypeFilter = null;
      _selectedImpactGroupId = null;
    });
  }

  void _closeEmptyClusterPanel(
    GrenadeCluster cluster,
    int layerId,
    int? selectionEpoch,
  ) {
    if (!mounted || _selectedClusterForImpact == null) return;
    if (selectionEpoch != null && selectionEpoch != _clusterSelectionEpoch) {
      return;
    }
    if (_resolveCurrentLayerId() != layerId ||
        !isSameCluster(_selectedClusterForImpact, cluster)) {
      return;
    }
    _closeClusterPanel();
  }

  void _selectClusterImpactFilter(
    int? groupId,
    int? typeFilter,
    GrenadeCluster cluster,
    int layerId,
    int? selectionEpoch,
  ) {
    if (!mounted || _selectedClusterForImpact == null) return;
    if (selectionEpoch != null && selectionEpoch != _clusterSelectionEpoch) {
      return;
    }
    if (_resolveCurrentLayerId() != layerId ||
        !isSameCluster(_selectedClusterForImpact, cluster)) {
      return;
    }
    _rebuild(() {
      _selectedImpactGroupId = groupId;
      _selectedImpactTypeFilter = typeFilter;
    });
  }

  GrenadeCluster? _pickNearestCluster(
    List<GrenadeCluster> clusters,
    double refX,
    double refY, {
    double? maxDistance,
  }) {
    if (clusters.isEmpty) return null;
    var best = clusters.first;
    var bestDistSq = (best.xRatio - refX) * (best.xRatio - refX) +
        (best.yRatio - refY) * (best.yRatio - refY);
    for (var i = 1; i < clusters.length; i++) {
      final c = clusters[i];
      final dx = c.xRatio - refX;
      final dy = c.yRatio - refY;
      final distSq = dx * dx + dy * dy;
      if (distSq < bestDistSq) {
        bestDistSq = distSq;
        best = c;
      }
    }
    if (maxDistance != null && bestDistSq > maxDistance * maxDistance) {
      return null;
    }
    return best;
  }

  void _cancelMoveInteraction() =>
      _rebuild(() => _cancelInteractiveMoveOrPick());

  void _startMoveCluster(GrenadeCluster cluster) {
    _rebuild(() {
      _clusterSelectionEpoch++;
      _isMovingCluster = true;
      _draggingCluster = cluster;
      _dragOffset = Offset(cluster.xRatio, cluster.yRatio);
    });
    _showMoveModePrompt("点击地图新位置以移动点位，或点击取消", Colors.cyan);
  }

  GrenadeCluster _expandClusterWithImpactGroupMembers(
    GrenadeCluster cluster, {
    int? impactGroupId,
    int? layerId,
  }) {
    final targetGroupId = impactGroupId ?? _selectedImpactGroupId;
    final targetLayerId = layerId ?? _resolveCurrentLayerId();
    if (targetGroupId == null || targetGroupId <= 0 || targetLayerId == null) {
      return cluster;
    }
    final isar = _isar;
    if (!isar.isOpen) return cluster;
    final groupMembers = isar.grenades
        .filter()
        .layer((q) => q.idEqualTo(targetLayerId))
        .impactGroupIdEqualTo(targetGroupId)
        .findAllSync();
    if (groupMembers.isEmpty) return cluster;
    final merged = <Grenade>[...cluster.grenades];
    final seenIds = <int>{
      for (final g in merged)
        if (g.id != 0 && g.id != Isar.autoIncrement) g.id,
    };
    for (final member in groupMembers) {
      if (seenIds.add(member.id)) {
        merged.add(member);
      }
    }
    if (merged.length == cluster.grenades.length) return cluster;
    return GrenadeCluster(
      xRatio: cluster.xRatio,
      yRatio: cluster.yRatio,
      grenades: merged,
    );
  }

  void _startMoveImpactCluster(
    GrenadeCluster cluster, {
    int? impactGroupId,
    int? layerId,
  }) {
    final effectiveCluster = _expandClusterWithImpactGroupMembers(
      cluster,
      impactGroupId: impactGroupId,
      layerId: layerId,
    );
    _rebuild(() {
      _clusterSelectionEpoch++;
      _isMovingImpactCluster = true;
      _draggingImpactCluster = effectiveCluster;
      _impactDragOffset =
          Offset(effectiveCluster.xRatio, effectiveCluster.yRatio);
    });
    _showMoveModePrompt("点击地图新位置以移动爆点，或点击取消", Colors.purpleAccent);
  }

  void _startMoveSingleGrenade(Grenade grenade) {
    _rebuild(() {
      _clusterSelectionEpoch++;
      _movingSingleGrenade = grenade;
    });
    _showMoveModePrompt('点击地图移动道具「${grenade.title}」', Colors.cyan);
  }

  void _startMoveSingleGrenadeImpact(Grenade grenade) {
    final isWallbang = grenade.type == GrenadeType.wallbang;
    _rebuild(() {
      _clusterSelectionEpoch++;
      _movingSingleImpactGrenade = grenade;
    });
    _showMoveModePrompt(
      isWallbang
          ? '点击地图设置穿线方位「${grenade.title}」'
          : '点击地图移动爆点「${grenade.title}」',
      isWallbang ? Colors.cyan : Colors.purpleAccent,
    );
  }

  void _refreshSelectedClusterIfMoved(
    GrenadeCluster movedCluster, {
    double? targetX,
    double? targetY,
    bool? isImpact,
  }) {
    final selected = _selectedClusterForImpact;
    if (selected == null || selected.grenades.isEmpty) return;
    final layerId = _resolveCurrentLayerId();
    if (layerId == null) return;
    final isSameMoved = isSameCluster(selected, movedCluster) &&
        movedCluster.grenades.isNotEmpty;
    var mergedIntoSelected = false;
    if (!isSameMoved &&
        targetX != null &&
        targetY != null &&
        (isImpact == null || _isImpactMode == isImpact)) {
      final grenades =
          ref.read(mapFilteredGrenadesProvider(layerId)).asData?.value;
      final threshold = _getAdaptiveClusterThreshold(
        scale: _photoViewController.scale ?? 1.0,
        grenadeCount: grenades?.length ?? selected.grenades.length,
      );
      final dx = targetX - selected.xRatio;
      final dy = targetY - selected.yRatio;
      mergedIntoSelected = dx * dx + dy * dy < threshold * threshold;
    }
    if (isSameMoved || mergedIntoSelected) {
      final targetId = isSameMoved
          ? movedCluster.grenades.first.id
          : selected.grenades.first.id;
      _reselectClusterAfterMove(
        targetId,
        layerId,
        requireStillSelected: true,
      );
    }
  }

  void _resetInteractiveState(VoidCallback clearState) {
    if (mounted) {
      _rebuild(clearState);
    } else {
      clearState();
    }
  }

  void _clearInteractiveMoveState() =>
      _resetInteractiveState(_resetMoveAndDragFields);

  void _commitSyncClusterMove({
    required GrenadeCluster movedCluster,
    required Offset dragOffset,
    required bool isImpact,
    required int? layerId,
    required VoidCallback clearState,
    bool showSuccessSnackBar = false,
  }) {
    final targetX = dragOffset.dx.clamp(0.0, 1.0);
    final targetY = dragOffset.dy.clamp(0.0, 1.0);
    var outcome = _CoordPersistOutcome.skippedClosed;
    try {
      outcome = _persistGrenadesCoordsSync(
        movedCluster.grenades,
        targetX,
        targetY,
        isImpact: isImpact,
        layerId: isImpact ? layerId : null,
        oldX: isImpact ? movedCluster.xRatio : null,
        oldY: isImpact ? movedCluster.yRatio : null,
      );
      if (outcome == _CoordPersistOutcome.skippedClosed) {
        _showSaveFailedSnackBar('数据库已关闭');
      }
    } catch (e) {
      _showSaveFailedSnackBar(e);
    } finally {
      clearState();
    }
    if (outcome == _CoordPersistOutcome.saved) {
      if (showSuccessSnackBar) {
        _showStatusSnackBar(
          isImpact ? "✓ 爆点已移动" : "✓ 点位已移动",
          isImpact ? Colors.purpleAccent : Colors.green,
          hideCurrent: false,
        );
      }
      _refreshSelectedClusterIfMoved(
        movedCluster,
        targetX: targetX,
        targetY: targetY,
        isImpact: isImpact,
      );
    }
  }

  void _finishClusterDrag({required bool isImpact}) {
    final movedCluster = isImpact ? _draggingImpactCluster : _draggingCluster;
    final dragOffset = isImpact ? _impactDragOffset : _dragOffset;
    if (movedCluster == null || dragOffset == null) {
      _clearInteractiveMoveState();
      return;
    }
    _commitSyncClusterMove(
      movedCluster: movedCluster,
      dragOffset: dragOffset,
      isImpact: isImpact,
      layerId: _resolveCurrentLayerId(),
      clearState: _clearInteractiveMoveState,
    );
  }

  bool _canOpenJoystickSheet({
    required int initialToken,
    required int expectedSelectionEpoch,
    required GrenadeCluster? initialSelectedCluster,
    required int? sourceLayerId,
    required bool expectedImpactMode,
    required GrenadeCluster cluster,
  }) {
    final latestVisible = sourceLayerId == null
        ? null
        : ref.read(mapFilteredGrenadesProvider(sourceLayerId)).asData?.value;
    final isTargetStillVisible = latestVisible == null ||
        cluster.grenades.any((g) => latestVisible.any((v) => v.id == g.id));
    final hasConsistentPanelState = initialSelectedCluster == null
        ? _selectedClusterForImpact == null
        : isSameCluster(_selectedClusterForImpact, initialSelectedCluster) &&
            _clusterSelectionEpoch == expectedSelectionEpoch;
    return _isMapRouteCurrent &&
        _joystickSessionToken == initialToken &&
        ref.read(isEditModeProvider) &&
        _isImpactMode == expectedImpactMode &&
        _resolveCurrentLayerId() == sourceLayerId &&
        isTargetStillVisible &&
        !_isInteractiveMoveOrPickActive &&
        hasConsistentPanelState &&
        !_isPushingRoute;
  }

  Future<void> _showJoystickSheet(
    GrenadeCluster cluster, {
    required bool isImpact,
  }) async {
    if (_isOpeningJoystickSheet ||
        _joystickCluster != null ||
        _joystickImpactCluster != null) {
      return;
    }
    _isOpeningJoystickSheet = true;
    final expectedSelectionEpoch = _clusterSelectionEpoch;
    final initialSelectedCluster = _selectedClusterForImpact;
    final initialToken = _joystickSessionToken;
    final sourceLayerId = _resolveCurrentLayerId();
    final expectedImpactMode = _isImpactMode;
    late final double opacity;
    late final int speed;
    late final int sessionToken;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      opacity = prefs.getDouble('joystick_opacity') ?? 0.8;
      speed = prefs.getInt('joystick_speed') ?? 3;
      if (!_canOpenJoystickSheet(
        initialToken: initialToken,
        expectedSelectionEpoch: expectedSelectionEpoch,
        initialSelectedCluster: initialSelectedCluster,
        sourceLayerId: sourceLayerId,
        expectedImpactMode: expectedImpactMode,
        cluster: cluster,
      )) {
        return;
      }

      sessionToken = ++_joystickSessionToken;
      final origin = Offset(cluster.xRatio, cluster.yRatio);
      _rebuild(() {
        _clusterSelectionEpoch++;
        if (isImpact) {
          _joystickImpactCluster = cluster;
          _impactJoystickDragOffset = origin;
        } else {
          _joystickCluster = cluster;
          _joystickDragOffset = origin;
        }
      });
    } finally {
      _isOpeningJoystickSheet = false;
    }
    if (!mounted) return;

    final firstTitle =
        cluster.grenades.isNotEmpty ? cluster.grenades.first.title : null;
    try {
      await showJoystickBottomSheet(
        context: context,
        barrierColor: Colors.transparent,
        opacity: opacity,
        speedLevel: speed,
        clusterName: isImpact
            ? (firstTitle != null ? '爆点: $firstTitle' : '爆点')
            : firstTitle,
        onMove: (direction) =>
            _handleJoystickMove(direction, speed, isImpact: isImpact),
        onConfirm: () => _confirmJoystickMove(
          isImpact: isImpact,
          sourceLayerId: sourceLayerId,
        ),
        onCancel: () => _cancelJoystickMove(isImpact: isImpact),
        onDismissReady: (dismiss) {
          final activeCluster =
              isImpact ? _joystickImpactCluster : _joystickCluster;
          if (_joystickSessionToken == sessionToken &&
              mounted &&
              ref.read(isEditModeProvider) &&
              _isImpactMode == expectedImpactMode &&
              _resolveCurrentLayerId() == sourceLayerId &&
              activeCluster != null &&
              !_isPushingRoute) {
            _dismissActiveJoystickSheet = dismiss;
          } else {
            Timer.run(dismiss);
          }
        },
      );
    } finally {
      if (_joystickSessionToken == sessionToken) {
        _dismissActiveJoystickSheet = null;
      }
    }
    final remainingCluster =
        isImpact ? _joystickImpactCluster : _joystickCluster;
    if (mounted &&
        _joystickSessionToken == sessionToken &&
        remainingCluster != null) {
      _cancelJoystickMove(isImpact: isImpact);
    }
  }

  void _handleJoystickMove(
    Offset direction,
    int speedLevel, {
    required bool isImpact,
  }) {
    final activeCluster = isImpact ? _joystickImpactCluster : _joystickCluster;
    final activeOffset =
        isImpact ? _impactJoystickDragOffset : _joystickDragOffset;
    if (activeCluster == null || activeOffset == null) return;

    // 速度档位步长：1档=0.0005，5档=0.0025
    final step = 0.0005 + (speedLevel - 1) * 0.0005;
    final newX = (activeOffset.dx + direction.dx * step).clamp(0.0, 1.0);
    final newY = (activeOffset.dy + direction.dy * step).clamp(0.0, 1.0);

    _rebuild(() {
      if (isImpact) {
        _impactJoystickDragOffset = Offset(newX, newY);
      } else {
        _joystickDragOffset = Offset(newX, newY);
      }
    });
    _centerMapOnPoint(newX, newY);
  }

  void _centerMapOnPoint(double xRatio, double yRatio) {
    if (!xRatio.isFinite || !yRatio.isFinite) return;
    final safeX = xRatio.clamp(0.0, 1.0);
    final safeY = yRatio.clamp(0.0, 1.0);
    final RenderBox? renderBox =
        _stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (renderBox == null) return;

    final size = renderBox.size;
    if (!size.width.isFinite ||
        !size.height.isFinite ||
        size.width <= 0 ||
        size.height <= 0) {
      return;
    }
    final rawScale = _photoViewController.scale ?? 1.0;
    final scale = (rawScale.isFinite && rawScale > 0) ? rawScale : 1.0;
    final bounds = computeMapImageBounds(size.width, size.height);
    if (!isValidSquareImageBounds(bounds)) return;
    final pointX = bounds.offsetX + safeX * bounds.width;
    final pointY = bounds.offsetY + safeY * bounds.height;
    final viewportCenterX = size.width / 2;
    final viewportCenterY = size.height / 2;

    final targetPositionX = (viewportCenterX - pointX) * scale;
    final targetPositionY = (viewportCenterY - pointY) * scale;
    if (!targetPositionX.isFinite || !targetPositionY.isFinite) return;

    _photoViewController.position = Offset(targetPositionX, targetPositionY);
  }

  void _confirmJoystickMove({
    required bool isImpact,
    int? sourceLayerId,
  }) {
    final movedCluster = isImpact ? _joystickImpactCluster : _joystickCluster;
    final dragOffset =
        isImpact ? _impactJoystickDragOffset : _joystickDragOffset;
    if (movedCluster == null || dragOffset == null) {
      _cancelJoystickMove(isImpact: isImpact);
      return;
    }
    _commitSyncClusterMove(
      movedCluster: movedCluster,
      dragOffset: dragOffset,
      isImpact: isImpact,
      layerId: sourceLayerId ?? _resolveCurrentLayerId(),
      clearState: () => _resetInteractiveState(() {
        if (isImpact) {
          _joystickImpactCluster = null;
          _impactJoystickDragOffset = null;
        } else {
          _joystickCluster = null;
          _joystickDragOffset = null;
        }
      }),
      showSuccessSnackBar: true,
    );
  }

  void _cancelJoystickMove({required bool isImpact}) {
    _rebuild(() {
      _clusterSelectionEpoch++;
      if (isImpact) {
        _joystickImpactCluster = null;
        _impactJoystickDragOffset = null;
      } else {
        _joystickCluster = null;
        _joystickDragOffset = null;
      }
    });
  }
}
