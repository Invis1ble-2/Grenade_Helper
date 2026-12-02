import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:isar_community/isar.dart';
import 'package:photo_view/photo_view.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../main.dart';
import '../models.dart';
import '../models/grenade_tag.dart';
import '../models/tag.dart';
import '../providers.dart';
import '../services/data/package_sync_helpers.dart';
import '../services/data_service.dart';
import '../services/favorite_folder_service.dart';
import '../services/lan_sync/lan_sync_local_store.dart';
import '../services/tag_service.dart';
import '../spawn_point_data.dart';
import '../theme/app_design_system.dart';
import '../widgets/app_svg_icon.dart';
import '../widgets/grenade_tag_editor.dart';
import '../widgets/grenade_type_icon.dart';
import '../widgets/joystick_widget.dart';
import '../widgets/path_image_provider.dart';
import 'area_draw_screen.dart';
import 'grenade_detail_screen.dart';
import 'map/map_all_grenades_panel.dart';
import 'map/map_canvas_overlays.dart';
import 'map/map_cluster_and_impact_dialogs.dart';
import 'map/map_clustering.dart';
import 'map/map_favorites_and_tags_sheets.dart';
import 'map/map_impact_dialogs.dart';
import 'map/map_markers_and_lines.dart';
import 'map/map_painters.dart';
import 'map/map_providers.dart';
import 'map/map_spawn_widgets.dart';
import 'map/map_toolbars.dart';

export 'map/map_clustering.dart'
    show GrenadeCluster, clusterGrenades, clusterGrenadesByImpact;
export 'map/map_providers.dart'
    show isEditModeProvider, selectedLayerIndexProvider, selectedTagIdsProvider;

enum _CoordPersistOutcome { saved, rejectedByOverlap, skippedClosed }

class MapScreen extends ConsumerStatefulWidget {
  final GameMap gameMap;

  const MapScreen({super.key, required this.gameMap});

  @override
  ConsumerState<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends ConsumerState<MapScreen> {
  static const int _grenadeCreateModeTap = 0;
  static const int _grenadeCreateModeLongPress = 1;

  Offset? _tempTapPosition;
  GrenadeCluster? _draggingCluster;
  Offset? _dragOffset;
  Offset? _dragAnchorOffset;
  bool _isMovingCluster = false;
  Grenade? _movingSingleGrenade;
  late final PhotoViewController _photoViewController;
  bool _photoViewDetached = false;
  int? _activePhotoViewLayerId;
  final GlobalKey _stackKey = GlobalKey();
  bool _isSpawnSidebarExpanded = true;
  String _selectedSpawnSidebarTab = 'T';
  final ValueNotifier<String?> _hoveredSpawnKey = ValueNotifier<String?>(null);
  bool _isImpactMode = false;

  GrenadeCluster? _joystickCluster;
  Offset? _joystickOriginalOffset;
  Offset? _joystickDragOffset;

  GrenadeCluster? _joystickImpactCluster;
  Offset? _joystickImpactOriginalOffset;
  Offset? _impactJoystickDragOffset;

  GrenadeCluster? _selectedClusterForImpact;

  GrenadeCluster? _draggingImpactCluster;
  Offset? _impactDragOffset;
  Offset? _impactDragAnchorOffset;
  bool _isMovingImpactCluster = false;
  bool _isBatchedClusterLongPressDragActive = false;
  Grenade? _movingSingleImpactGrenade;
  int? _selectedImpactTypeFilter;
  int? _selectedImpactGroupId;
  final ValueNotifier<double> _allMapListPanelHeightNotifier =
      ValueNotifier(MapAllGrenadesPanel.defaultHeight);
  final TextEditingController _allMapListSearchController =
      TextEditingController();
  String _allMapListSearchQuery = '';
  late final FavoriteFolderService _favoriteFolderService;
  StreamSubscription<void>? _grenadeWatchSubscription;
  StreamSubscription<void>? _impactGroupWatchSubscription;
  Map<int, Set<int>> _cachedValidImpactGroupIdsByLayer = {};
  List<Grenade> _cachedAllMapGrenades = [];
  List<({Grenade grenade, MapLayer layer})> _cachedAllMapGrenadeEntries = [];
  List<Grenade>? _throwClusterCacheSource;
  double? _throwClusterCacheThreshold;
  List<GrenadeCluster> _throwClusterCache = const [];
  List<Grenade>? _impactClusterCacheSource;
  double? _impactClusterCacheThreshold;
  List<GrenadeCluster> _impactClusterCache = const [];
  List<GrenadeCluster>? _frozenThrowBatchClusters;
  List<GrenadeCluster>? _frozenImpactBatchClusters;
  final ValueNotifier<int> _batchedDragVisualTick = ValueNotifier<int>(0);
  final Map<int, PictureInfo> _grenadeTypePictures = {};
  bool _isLoadingGrenadeTypePictures = false;
  late final Isar _isar = ref.read(isarProvider);
  int _clusterSelectionEpoch = 0;
  Future<void> _deleteQueueTail = Future<void>.value();
  bool _isOpeningJoystickSheet = false;
  bool _isPushingRoute = false;
  bool _isPersistingCoords = false;
  VoidCallback? _dismissActiveJoystickSheet;
  int _joystickSessionToken = 0;

  bool get _isMapRouteCurrent =>
      mounted && (ModalRoute.of(context)?.isCurrent ?? true);

  bool get _useLegacyMapMarkers => GrenadeTypeIcon.useLegacy;
  bool get _isPickingWallbangLine =>
      _movingSingleImpactGrenade?.type == GrenadeType.wallbang;
  bool get _shouldIgnoreThrowClusterPointers =>
      _isPickingWallbangLine ||
      (!_isImpactMode && _movingSingleImpactGrenade != null);
  bool get _isInteractiveMoveOrPickActive =>
      _isMovingCluster ||
      _isMovingImpactCluster ||
      _movingSingleGrenade != null ||
      _movingSingleImpactGrenade != null ||
      _draggingCluster != null ||
      _draggingImpactCluster != null ||
      _isBatchedClusterLongPressDragActive ||
      _joystickCluster != null ||
      _joystickImpactCluster != null;

  bool get _supportsOverlayWindow =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  @override
  void initState() {
    super.initState();
    _photoViewController = PhotoViewController();
    final isar = _isar;
    _favoriteFolderService = FavoriteFolderService(isar);
    _refreshAllMapGrenadeCache(notify: false);
    _refreshImpactGroupCache(notify: false);
    _subscribeWatchChanges();
    final layers = _loadSortedLayers();
    final defaultIndex = layers.length > 1 ? 1 : 0;
    Future.microtask(() {
      if (!mounted || !_isar.isOpen) return;
      ref.read(selectedLayerIndexProvider.notifier).state = defaultIndex;
      _updateOverlayState(defaultIndex);
    });
    Future.microtask(_initializeSystemTagsForCurrentMap);
    Future.microtask(_pruneDeletedSelectedTagIds);
  }

  void _onGrenadesChanged(Zone callerZone) {
    callerZone.run(() {
      if (!mounted || !_isar.isOpen) return;
      _refreshAllMapGrenadeCache();
    });
  }

  void _onImpactGroupsChanged(Zone callerZone) {
    callerZone.run(() {
      if (!mounted || !_isar.isOpen) return;
      _refreshImpactGroupCache();
    });
  }

  void _subscribeWatchChanges() {
    _cancelWatchSubscriptions();
    if (!_isar.isOpen) return;
    final callerZone = Zone.current;
    Zone.root.run(() {
      _grenadeWatchSubscription = _isar.grenades
          .watchLazy()
          .listen((_) => _onGrenadesChanged(callerZone));
      _impactGroupWatchSubscription = _isar.impactGroups
          .watchLazy()
          .listen((_) => _onImpactGroupsChanged(callerZone));
    });
  }

  void _cancelWatchSubscriptions() {
    final grenadeSub = _grenadeWatchSubscription;
    final impactGroupSub = _impactGroupWatchSubscription;
    _grenadeWatchSubscription = null;
    _impactGroupWatchSubscription = null;
    if (grenadeSub == null && impactGroupSub == null) return;
    // 在根 Zone 取消监听，避免 FakeAsync 下阻塞 isar.close()
    Zone.root.run(() {
      if (grenadeSub != null) {
        unawaited(grenadeSub.cancel().catchError((_) {}));
      }
      if (impactGroupSub != null) {
        unawaited(impactGroupSub.cancel().catchError((_) {}));
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _loadGrenadeTypePictures();
  }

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
      setState(() => _grenadeTypePictures.addAll(loaded));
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
    if (!mounted || !_isar.isOpen) return;
    try {
      await TagService(_isar)
          .initializeSystemTags(widget.gameMap.id, widget.gameMap.name);
    } on IsarError {
      if (_isar.isOpen) rethrow;
    }
  }

  @override
  void dispose() {
    _cancelWatchSubscriptions();
    _allMapListPanelHeightNotifier.dispose();
    _allMapListSearchController.dispose();
    _batchedDragVisualTick.dispose();
    _hoveredSpawnKey.dispose();
    _photoViewController.dispose();
    for (final info in _grenadeTypePictures.values) {
      info.picture.dispose();
    }
    clearOverlayActiveMap();
    super.dispose();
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
      setState(applyCache);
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
      setState(applyCache);
    } else {
      applyCache();
    }
  }

  Future<void> _pruneDeletedSelectedTagIds() async {
    if (!mounted || !_isar.isOpen) return;
    final targetIds = ref.read(selectedTagIdsProvider);
    if (targetIds.isEmpty) return;
    try {
      final existingIds = await loadValidTagIds(_isar, targetIds);
      if (!mounted || !_isar.isOpen) return;
      final deletedIds = targetIds.difference(existingIds);
      if (deletedIds.isEmpty) return;
      final currentSelected = ref.read(selectedTagIdsProvider);
      final pruned = currentSelected.difference(deletedIds);
      if (pruned.length != currentSelected.length) {
        ref.read(selectedTagIdsProvider.notifier).state = pruned;
      }
    } on IsarError {
      if (_isar.isOpen) rethrow;
    }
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

  void _cancelInteractiveMoveOrPick({bool hideSnackBar = true}) {
    _clusterSelectionEpoch++;
    _joystickSessionToken++;
    _isMovingCluster = false;
    _isMovingImpactCluster = false;
    _draggingCluster = null;
    _dragOffset = null;
    _dragAnchorOffset = null;
    _joystickCluster = null;
    _joystickOriginalOffset = null;
    _joystickDragOffset = null;
    _draggingImpactCluster = null;
    _impactDragOffset = null;
    _impactDragAnchorOffset = null;
    _joystickImpactCluster = null;
    _joystickImpactOriginalOffset = null;
    _impactJoystickDragOffset = null;
    _movingSingleGrenade = null;
    _movingSingleImpactGrenade = null;
    _isBatchedClusterLongPressDragActive = false;
    _frozenThrowBatchClusters = null;
    _frozenImpactBatchClusters = null;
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
    setState(() {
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
      final center = resolveFiniteMapCanvasPoint(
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

  void _startThrowClusterLongPress(
    GrenadeCluster cluster,
    Offset globalPosition, {
    List<GrenadeCluster>? batchedClustersSnapshot,
  }) {
    if (_shouldUseJoystickMoveOnMobile()) {
      if (batchedClustersSnapshot != null) {
        _isBatchedClusterLongPressDragActive = false;
        _frozenThrowBatchClusters = null;
      }
      _showJoystickSheet(cluster);
      return;
    }

    if (!cluster.xRatio.isFinite || !cluster.yRatio.isFinite) return;
    final touchRatio = _getLocalPosition(globalPosition);
    if (touchRatio == null) return;

    final frozenBatch = batchedClustersSnapshot
        ?.where((c) => !isSameCluster(c, cluster))
        .toList(growable: false);

    setState(() {
      _clusterSelectionEpoch++;
      if (frozenBatch != null) {
        _isBatchedClusterLongPressDragActive = true;
        _frozenThrowBatchClusters = frozenBatch;
        _frozenImpactBatchClusters = null;
      }
      _draggingCluster = cluster;
      _dragAnchorOffset = touchRatio - Offset(cluster.xRatio, cluster.yRatio);
      _dragOffset = Offset(cluster.xRatio, cluster.yRatio);
    });
  }

  void _startImpactClusterLongPress(
    GrenadeCluster cluster,
    Offset globalPosition, {
    List<GrenadeCluster>? batchedClustersSnapshot,
  }) {
    if (_shouldUseJoystickMoveOnMobile()) {
      if (batchedClustersSnapshot != null) {
        _isBatchedClusterLongPressDragActive = false;
        _frozenImpactBatchClusters = null;
      }
      _showJoystickSheetForImpact(cluster);
      return;
    }

    if (!cluster.xRatio.isFinite || !cluster.yRatio.isFinite) return;
    final touchRatio = _getLocalPosition(globalPosition);
    if (touchRatio == null) return;

    final frozenBatch = batchedClustersSnapshot
        ?.where((c) => !isSameCluster(c, cluster))
        .toList(growable: false);

    setState(() {
      _clusterSelectionEpoch++;
      if (frozenBatch != null) {
        _isBatchedClusterLongPressDragActive = true;
        _frozenImpactBatchClusters = frozenBatch;
        _frozenThrowBatchClusters = null;
      }
      _draggingImpactCluster = cluster;
      _impactDragAnchorOffset =
          touchRatio - Offset(cluster.xRatio, cluster.yRatio);
      _impactDragOffset = Offset(cluster.xRatio, cluster.yRatio);
    });
  }

  void _handleBatchedClusterLongPressMoveUpdate(Offset globalPosition) {
    if (_impactDragAnchorOffset != null) {
      final touchRatio = _getLocalPosition(globalPosition);
      if (touchRatio == null) return;
      final newPos = touchRatio - _impactDragAnchorOffset!;
      _impactDragOffset = Offset(
        newPos.dx.clamp(0.0, 1.0),
        newPos.dy.clamp(0.0, 1.0),
      );
      _batchedDragVisualTick.value++;
      return;
    }

    if (_dragAnchorOffset != null) {
      final touchRatio = _getLocalPosition(globalPosition);
      if (touchRatio == null) return;
      final newPos = touchRatio - _dragAnchorOffset!;
      _dragOffset = Offset(
        newPos.dx.clamp(0.0, 1.0),
        newPos.dy.clamp(0.0, 1.0),
      );
      _batchedDragVisualTick.value++;
    }
  }

  void _handleBatchedClusterLongPressEnd() {
    _isBatchedClusterLongPressDragActive = false;
    _frozenThrowBatchClusters = null;
    _frozenImpactBatchClusters = null;
    if (_impactDragAnchorOffset != null || _draggingImpactCluster != null) {
      _onImpactClusterDragEnd();
      return;
    }
    if (_dragAnchorOffset != null || _draggingCluster != null) {
      _onClusterDragEnd();
    }
  }

  Offset? _getLocalPosition(Offset globalPosition) {
    final RenderBox? box =
        _stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return null;

    final localPosition = box.globalToLocal(globalPosition);
    final size = box.size;
    final bounds = computeMapImageBounds(size.width, size.height);
    if (bounds.width <= 0 || bounds.height <= 0) return null;
    final tapX = localPosition.dx - bounds.offsetX;
    final tapY = localPosition.dy - bounds.offsetY;
    return Offset(tapX / bounds.width, tapY / bounds.height);
  }

  void _updateOverlayState(int layerIndex) {
    if (!_supportsOverlayWindow || !_isar.isOpen) return;
    final layers = _loadSortedLayers();
    if (layerIndex >= 0 && layerIndex < layers.length) {
      setOverlayActiveMap(widget.gameMap, layers[layerIndex]);
    }
  }

  int _getGrenadeCreateMode() {
    return globalSettingsService?.getGrenadeCreateMode() ??
        _grenadeCreateModeTap;
  }

  void _showGrenadeCreateModeHint(bool isEditMode) {
    if (!mounted) return;
    final createModeText =
        _getGrenadeCreateMode() == _grenadeCreateModeLongPress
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

  void _toggleAllMapListPanelCollapsed() {
    final current = _allMapListPanelHeightNotifier.value;
    final shouldExpand = current < MapAllGrenadesPanel.minExpandedHeight;
    _allMapListPanelHeightNotifier.value = shouldExpand
        ? MapAllGrenadesPanel.defaultHeight
        : MapAllGrenadesPanel.collapsedHeight;
  }

  void _resizeAllMapListPanel(double deltaDy, double maxHeight) {
    final minHeight =
        math.min(MapAllGrenadesPanel.collapsedHeight, maxHeight);
    final next =
        (_allMapListPanelHeightNotifier.value - deltaDy).clamp(minHeight, maxHeight);
    _allMapListPanelHeightNotifier.value = (next as num).toDouble();
  }

  void _snapAllMapListPanelHeight(double maxHeight) {
    final minHeight =
        math.min(MapAllGrenadesPanel.collapsedHeight, maxHeight);
    final expandedThreshold = maxHeight < 136.0
        ? maxHeight
        : math.min(MapAllGrenadesPanel.minExpandedHeight, maxHeight);
    final current = _allMapListPanelHeightNotifier.value;
    if (current < (minHeight + expandedThreshold) / 2) {
      _allMapListPanelHeightNotifier.value = minHeight;
      return;
    }
    if (current < expandedThreshold) {
      _allMapListPanelHeightNotifier.value = expandedThreshold;
      return;
    }
    if (current > maxHeight) {
      _allMapListPanelHeightNotifier.value = maxHeight;
    }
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

    setState(() {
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
      setState(() {
        _selectedClusterForImpact = cluster;
      });
    });
  }

  void _applyCoordsToGrenade(
    Grenade target,
    double x,
    double y, {
    required bool isImpact,
    required DateTime now,
  }) {
    if (isImpact) {
      final oldX = target.impactXRatio;
      final oldY = target.impactYRatio;
      final wasUnsetThrow = target.type != GrenadeType.wallbang &&
          oldX != null &&
          oldY != null &&
          isZeroLengthPointPair(target.xRatio, target.yRatio, oldX, oldY);
      if (target.type != GrenadeType.wallbang && oldX != null && oldY != null) {
        target.impactAreaStrokes = translateImpactAreaStrokes(
          target.impactAreaStrokes,
          x - oldX,
          y - oldY,
        );
      }
      if (wasUnsetThrow) {
        target.xRatio = x;
        target.yRatio = y;
      }
      target.impactXRatio = x;
      target.impactYRatio = y;
      target.updatedAt = now;
    } else {
      _applyThrowPosition(target, x, y, updatedAt: now);
    }
    target.hasLocalEdits = true;
  }

  void _syncGrenadeCoordsInMemory(
    Grenade memory,
    Grenade persisted, {
    required bool isImpact,
  }) {
    if (isImpact) {
      memory.xRatio = persisted.xRatio;
      memory.yRatio = persisted.yRatio;
      memory.impactXRatio = persisted.impactXRatio;
      memory.impactYRatio = persisted.impactYRatio;
      memory.impactAreaStrokes = persisted.impactAreaStrokes;
      memory.impactGroupId = persisted.impactGroupId;
    } else {
      memory.xRatio = persisted.xRatio;
      memory.yRatio = persisted.yRatio;
      if (persisted.type == GrenadeType.wallbang &&
          persisted.impactXRatio == null &&
          persisted.impactYRatio == null) {
        memory.impactXRatio = null;
        memory.impactYRatio = null;
      }
    }
    memory.updatedAt = persisted.updatedAt;
    memory.hasLocalEdits = true;
  }

  bool _isWithinClusterRadius(double ax, double ay, double bx, double by) {
    final dx = ax - bx;
    final dy = ay - by;
    return dx * dx + dy * dy < 0.02 * 0.02;
  }

  ({
    List<ImpactGroup> groupsToUpdate,
    List<int> groupIdsToDelete,
    List<Grenade> updatedGrenades,
    List<
        ({
          ImpactGroup group,
          double oldX,
          double oldY,
          bool deleted
        })> movedGroupSnapshots,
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
          _isWithinClusterRadius(
              g.impactXRatio!, g.impactYRatio!, oldX, oldY)) {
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
      if (!_isWithinClusterRadius(
          x, y, group.impactXRatio, group.impactYRatio)) {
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
        shouldMove = _isWithinClusterRadius(
          group.impactXRatio,
          group.impactYRatio,
          oldX,
          oldY,
        );
      }
      if (shouldMove) {
        movingGroups.add(group);
      } else {
        unmovedGroups.add(group);
      }
    }

    final groupsToUpdate = <ImpactGroup>[];
    final groupIdsToDelete = <int>[];
    final movedGroupSnapshots =
        <({ImpactGroup group, double oldX, double oldY, bool deleted})>[];

    ImpactGroup? findMergeTarget(ImpactGroup source) {
      final sourceNameKey = normalizeImpactGroupName(source.name);
      for (final target in unmovedGroups) {
        if (target.id == source.id ||
            target.layerId != source.layerId ||
            target.type != source.type) {
          continue;
        }
        if (normalizeImpactGroupName(target.name) != sourceNameKey) continue;
        if (_isWithinClusterRadius(
            target.impactXRatio, target.impactYRatio, x, y)) {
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
          deleted: true,
        ));
      } else {
        movedGroupSnapshots.add((
          group: group,
          oldX: group.impactXRatio,
          oldY: group.impactYRatio,
          deleted: false,
        ));
        group.impactXRatio = x;
        group.impactYRatio = y;
        group.updatedAt = now;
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

  Future<void> _recordMovedImpactGroupTombstones({
    required String mapName,
    required Map<int, String> layerNamesById,
    required List<({ImpactGroup group, double oldX, double oldY, bool deleted})>
        movedGroups,
    required List<ImpactGroup> unmovedGroups,
    required DateTime deletedAt,
  }) async {
    if (movedGroups.isEmpty) return;
    final occupiedKeys = <String>{};
    void addOccupiedGroup(ImpactGroup other) {
      final otherLayerName = layerNamesById[other.layerId];
      if (otherLayerName == null || otherLayerName.isEmpty) return;
      occupiedKeys.add(
        buildImpactGroupTombstoneKey(
          mapName: mapName,
          layerName: otherLayerName,
          type: other.type,
          name: other.name,
          impactXRatio: other.impactXRatio,
          impactYRatio: other.impactYRatio,
        ),
      );
    }

    for (final other in unmovedGroups) {
      addOccupiedGroup(other);
    }
    for (final moved in movedGroups) {
      if (!moved.deleted) {
        addOccupiedGroup(moved.group);
      }
    }

    final deletedAtMs = deletedAt.millisecondsSinceEpoch;
    final entries = <LanSyncEntityTombstoneEntry>[];
    final revivedTargets =
        <({ImpactGroup group, String layerName, String newKey})>[];
    for (final moved in movedGroups) {
      final group = moved.group;
      final layerName = layerNamesById[group.layerId];
      if (layerName == null || layerName.isEmpty) continue;
      final oldKey = buildImpactGroupTombstoneKey(
        mapName: mapName,
        layerName: layerName,
        type: group.type,
        name: group.name,
        impactXRatio: moved.oldX,
        impactYRatio: moved.oldY,
      );
      var skipOldKey = false;
      if (!moved.deleted) {
        final newKey = buildImpactGroupTombstoneKey(
          mapName: mapName,
          layerName: layerName,
          type: group.type,
          name: group.name,
          impactXRatio: group.impactXRatio,
          impactYRatio: group.impactYRatio,
        );
        revivedTargets.add((
          group: group,
          layerName: layerName,
          newKey: newKey,
        ));
        skipOldKey = oldKey == newKey;
      }
      if (skipOldKey || occupiedKeys.contains(oldKey)) continue;
      entries.add(
        buildImpactGroupTombstoneEntry(
          mapName: mapName,
          layerName: layerName,
          type: group.type,
          name: group.name,
          impactXRatio: moved.oldX,
          impactYRatio: moved.oldY,
          deletedAtMs: deletedAtMs,
        ),
      );
    }
    if (entries.isNotEmpty) {
      try {
        await LanSyncLocalStore().upsertEntityTombstones(entries);
      } catch (e, st) {
        debugPrint('记录爆点分组墓碑失败: $e\n$st');
      }
    }
    if (revivedTargets.isEmpty) return;

    final existingTombstones = await loadExistingImpactGroupTombstoneDeletedAtMs(
      mapName: mapName,
      entityKeys: revivedTargets.map((t) => t.newKey),
    );
    final needsBump = <({
      ImpactGroup group,
      String layerName,
      String newKey,
      int nextUpdatedAtMs,
    })>[];
    final cleanupMaxMsByKey = <String, int>{};
    for (final target in revivedTargets) {
      final currentMs = target.group.updatedAt.millisecondsSinceEpoch;
      final staleMs = existingTombstones[target.newKey];
      final prevCleanup = cleanupMaxMsByKey[target.newKey];
      if (prevCleanup == null || currentMs > prevCleanup) {
        cleanupMaxMsByKey[target.newKey] = currentMs;
      }
      if (staleMs != null && staleMs >= currentMs) {
        needsBump.add((
          group: target.group,
          layerName: target.layerName,
          newKey: target.newKey,
          nextUpdatedAtMs: staleMs + 1,
        ));
      }
    }
    if (needsBump.isNotEmpty && _isar.isOpen) {
      try {
        await _isar.writeTxn(() async {
          if (!_isar.isOpen) return;
          for (final item in needsBump) {
            final fresh = await _isar.impactGroups.get(item.group.id);
            if (fresh == null) continue;
            final freshKey = buildImpactGroupTombstoneKey(
              mapName: mapName,
              layerName: item.layerName,
              type: fresh.type,
              name: fresh.name,
              impactXRatio: fresh.impactXRatio,
              impactYRatio: fresh.impactYRatio,
            );
            if (freshKey != item.newKey) continue;
            var persistedMs = fresh.updatedAt.millisecondsSinceEpoch;
            if (persistedMs < item.nextUpdatedAtMs) {
              final bumpedAt = DateTime.fromMillisecondsSinceEpoch(
                item.nextUpdatedAtMs,
                isUtc: fresh.updatedAt.isUtc,
              );
              fresh.updatedAt = bumpedAt;
              await _isar.impactGroups.put(fresh);
              item.group.updatedAt = bumpedAt;
              persistedMs = item.nextUpdatedAtMs;
            }
            final prevCleanup = cleanupMaxMsByKey[item.newKey];
            if (prevCleanup == null || persistedMs > prevCleanup) {
              cleanupMaxMsByKey[item.newKey] = persistedMs;
            }
          }
        });
      } on IsarError catch (e, st) {
        debugPrint('补推移动爆点分组时间戳失败: $e\n$st');
      } catch (e, st) {
        debugPrint('补推移动爆点分组时间戳异常: $e\n$st');
      }
    }
    await clearStaleImpactGroupTombstones(
      mapName: mapName,
      targets: [
        for (final entry in cleanupMaxMsByKey.entries)
          (entityKey: entry.key, maxDeletedAtMs: entry.value),
      ],
    );
  }

  _CoordPersistOutcome _persistGrenadesCoordsSync(
    Iterable<Grenade> grenades,
    double x,
    double y, {
    required bool isImpact,
    bool reloadFromDb = false,
    int? layerId,
    double? oldX,
    double? oldY,
  }) {
    final isar = _isar;
    if (!isar.isOpen) return _CoordPersistOutcome.skippedClosed;
    final now = DateTime.now();
    final updatedPairs = <({Grenade memory, Grenade persisted})>[];
    var movedGroupSnapshots =
        const <({ImpactGroup group, double oldX, double oldY, bool deleted})>[];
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
        final referencedGroupIds = <int>{
          for (final pair in updatedPairs)
            if (pair.persisted.impactGroupId != null)
              pair.persisted.impactGroupId!,
        };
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
          final layerIdsToResolve = <int>{
            for (final m in movedGroupSnapshots) m.group.layerId,
            for (final u in unmovedLayerGroups) u.layerId,
          };
          for (final lid in layerIdsToResolve) {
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
    if (rejectedByOverlap) {
      if (mounted) {
        _showStatusSnackBar(
          isImpact ? '爆点不能与投掷点重合，请选择其他位置' : '投掷点不能与爆点重合，请选择其他位置',
          Colors.orange,
          duration: const Duration(seconds: 2),
        );
      }
      return _CoordPersistOutcome.rejectedByOverlap;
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
    if (movedGroupSnapshots.isNotEmpty &&
        layerNamesById.isNotEmpty &&
        movedMapName != null) {
      unawaited(
        _recordMovedImpactGroupTombstones(
          mapName: movedMapName!,
          layerNamesById: layerNamesById,
          movedGroups: movedGroupSnapshots,
          unmovedGroups: unmovedLayerGroups,
          deletedAt: now,
        ),
      );
    }
    return _CoordPersistOutcome.saved;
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
    var movedGroupSnapshots =
        const <({ImpactGroup group, double oldX, double oldY, bool deleted})>[];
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
        final referencedGroupIds = <int>{
          for (final pair in updatedPairs)
            if (pair.persisted.impactGroupId != null)
              pair.persisted.impactGroupId!,
        };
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
          final layerIdsToResolve = <int>{
            for (final m in movedGroupSnapshots) m.group.layerId,
            for (final u in unmovedLayerGroups) u.layerId,
          };
          for (final lid in layerIdsToResolve) {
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
    if (rejectedByOverlap) {
      if (mounted) {
        _showStatusSnackBar(
          isImpact ? '爆点不能与投掷点重合，请选择其他位置' : '投掷点不能与爆点重合，请选择其他位置',
          Colors.orange,
          duration: const Duration(seconds: 2),
        );
      }
      return _CoordPersistOutcome.rejectedByOverlap;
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
    if (movedGroupSnapshots.isNotEmpty &&
        layerNamesById.isNotEmpty &&
        movedMapName != null) {
      await _recordMovedImpactGroupTombstones(
        mapName: movedMapName!,
        layerNamesById: layerNamesById,
        movedGroups: movedGroupSnapshots,
        unmovedGroups: unmovedLayerGroups,
        deletedAt: now,
      );
    }
    return _CoordPersistOutcome.saved;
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

  void _handleTap(TapUpDetails details, int layerId) async {
    if (_isPersistingCoords) return;
    if (_isInteractiveMoveOrPickActive) {
      if (!ref.read(isEditModeProvider)) {
        setState(() => _cancelInteractiveMoveOrPick());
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
        await _runPersistingCoords(() async {
          final draggingCluster = _draggingImpactCluster;
          if (draggingCluster == null) return false;
          final outcome = await _persistGrenadesCoordsAsync(
            draggingCluster.grenades,
            targetX,
            targetY,
            isImpact: true,
            layerId: layerId,
            oldX: draggingCluster.xRatio,
            oldY: draggingCluster.yRatio,
          );
          return _shouldKeepMoveStateAfterOutcome(
            outcome,
            successMessage: "✓ 爆点已移动",
            successColor: Colors.purpleAccent,
          );
        });
        return;
      }

      if (_isMovingCluster && _draggingCluster != null) {
        await _runPersistingCoords(() async {
          final draggingCluster = _draggingCluster;
          if (draggingCluster == null) return false;
          final outcome = _persistGrenadesCoordsSync(
            draggingCluster.grenades,
            targetX,
            targetY,
            isImpact: false,
            reloadFromDb: true,
          );
          return _shouldKeepMoveStateAfterOutcome(
            outcome,
            successMessage: "✓ 点位已移动",
            successColor: Colors.green,
          );
        });
        return;
      }
      return;
    }

    final isEditMode = ref.read(isEditModeProvider);
    if (!isEditMode) return;
    if (_getGrenadeCreateMode() != _grenadeCreateModeTap) return;
    _tryCreateGrenadeAtGlobalPosition(details.globalPosition, layerId);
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
    grenade.updatedAt = updatedAt ?? DateTime.now();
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

  Future<void> _createGrenade(int layerId,
      {bool forceThrowMode = false}) async {
    if (_isPushingRoute || !_isMapRouteCurrent) return;
    final tapPos = _tempTapPosition;
    if (tapPos == null) return;
    final isar = _isar;
    if (!isar.isOpen) return;
    _isPushingRoute = true;
    try {
      final impactMode = !forceThrowMode && _isImpactMode;
      final layer = await isar.mapLayers.get(layerId);
      if (layer == null || !_isMapRouteCurrent || !isar.isOpen) return;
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
      int id = 0;
      await isar.writeTxn(() async {
        id = await isar.grenades.put(grenade);
        grenade.layer.value = layer;
        await grenade.layer.save();
        await _bindDefaultRoleTagInTxn(isar, id, widget.gameMap.id);
      });
      sendOverlayCommand('reload_data');
      if (!mounted || !_isMapRouteCurrent) return;
      setState(() {
        _tempTapPosition = null;
      });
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
      if (mounted && _tempTapPosition != null) {
        setState(() {
          _tempTapPosition = null;
        });
      }
    }
  }

  void _switchToLayerById(int? targetLayerId, {String? layerName}) {
    if (targetLayerId == null) return;
    final layers = _loadSortedLayers();
    final targetIndex = layers.indexWhere((l) => l.id == targetLayerId);
    if (targetIndex != -1 &&
        targetIndex != ref.read(selectedLayerIndexProvider)) {
      ref.read(selectedLayerIndexProvider.notifier).state = targetIndex;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text("已跳转至 ${layerName ?? layers[targetIndex].name}"),
        duration: const Duration(milliseconds: 800),
        behavior: SnackBarBehavior.floating,
      ));
    }
  }

  bool _ensureGrenadeLayerLoaded(Grenade grenade) {
    if (!_isar.isOpen) return false;
    if (!grenade.layer.isLoaded) {
      try {
        grenade.layer.loadSync();
      } on IsarError {
        if (_isar.isOpen) rethrow;
        return false;
      }
    }
    return _isar.isOpen;
  }

  void _onSearchResultSelected(Grenade g) {
    if (!_ensureGrenadeLayerLoaded(g)) return;
    _closeClusterPanel();
    _switchToLayerById(g.layer.value?.id, layerName: g.layer.value?.name);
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
        setState(() => _cancelInteractiveMoveOrPick());
      }
      if (g.isNewImport) {
        try {
          if (!isar.isOpen) return;
          await isar.writeTxn(() async {
            if (!isar.isOpen) throw StateError('数据库已关闭');
            final fresh = await isar.grenades.get(g.id);
            if (fresh != null && fresh.isNewImport) {
              fresh.isNewImport = false;
              await isar.grenades.put(fresh);
            }
          });
          g.isNewImport = false;
        } catch (e, st) {
          debugPrint('清除新导入标记失败: $e\n$st');
        }
      }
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
      setState(() => _cancelInteractiveMoveOrPick());
      return;
    }

    if (_movingSingleGrenade != null) {
      if (tapDetails != null &&
          _isMovingSelfSingleCluster(cluster, isImpactCluster: false)) {
        _handleTap(tapDetails, layerId);
        return;
      }
      if (cluster.grenades.any((g) => g.id == _movingSingleGrenade!.id)) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text("不能合并到自己所在的点位"),
          behavior: SnackBarBehavior.floating,
          duration: Duration(seconds: 1),
        ));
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
      final draggingIds =
          _draggingImpactCluster!.grenades.map((g) => g.id).toSet();
      final targetIds = cluster.grenades.map((g) => g.id).toSet();
      if (draggingIds.intersection(targetIds).isNotEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text("不能合并到自己所在的爆点"),
          behavior: SnackBarBehavior.floating,
          duration: Duration(seconds: 1),
        ));
        return;
      }

      await _runPersistingCoords(() async {
        final draggingCluster = _draggingImpactCluster;
        if (draggingCluster == null) return false;
        final outcome = await _persistGrenadesCoordsAsync(
          draggingCluster.grenades,
          cluster.xRatio,
          cluster.yRatio,
          isImpact: true,
          layerId: layerId,
          oldX: draggingCluster.xRatio,
          oldY: draggingCluster.yRatio,
        );
        return _shouldKeepMoveStateAfterOutcome(
          outcome,
          successMessage: "✓ 爆点已合并",
          successColor: Colors.purpleAccent,
        );
      });
      return;
    }

    if (_isMovingCluster && _draggingCluster != null) {
      final draggingIds = _draggingCluster!.grenades.map((g) => g.id).toSet();
      final targetIds = cluster.grenades.map((g) => g.id).toSet();
      if (draggingIds.intersection(targetIds).isNotEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text("不能合并到自己所在的点位"),
          behavior: SnackBarBehavior.floating,
          duration: Duration(seconds: 1),
        ));
        return;
      }

      await _runPersistingCoords(() async {
        final draggingCluster = _draggingCluster;
        if (draggingCluster == null) return false;
        final outcome = await _persistGrenadesCoordsAsync(
          draggingCluster.grenades,
          cluster.grenades.first.xRatio,
          cluster.grenades.first.yRatio,
          isImpact: false,
        );
        return _shouldKeepMoveStateAfterOutcome(
          outcome,
          successMessage: "✓ 点位已合并",
          successColor: Colors.blue,
        );
      });
      return;
    }

    _showClusterBottomSheet(cluster, layerId);
  }

  Future<void> _deleteGrenadeFromMapList(Grenade g) async {
    final confirmed = await confirmDeleteGrenadeFromMapList(context, g);
    if (!mounted || !confirmed) return;
    try {
      await _deleteGrenadesInBatch([g]);
      if (!mounted) return;
      setState(() {});
      _showStatusSnackBar("✓ 道具已删除", Colors.redAccent, hideCurrent: false);
    } catch (e) {
      if (!mounted) return;
      _showStatusSnackBar('删除失败: $e', Colors.red, hideCurrent: false);
    }
  }

  void _showClusterBottomSheet(GrenadeCluster cluster, int layerId) async {
    setState(() {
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

    final newImportGrenades =
        cluster.grenades.where((g) => g.isNewImport).toList();
    if (newImportGrenades.isNotEmpty) {
      final isar = _isar;
      if (!isar.isOpen) return;
      try {
        final clearedIds = <int>{};
        await isar.writeTxn(() async {
          if (!isar.isOpen) throw StateError('数据库已关闭');
          for (final g in newImportGrenades) {
            final fresh = await isar.grenades.get(g.id);
            if (fresh != null && fresh.isNewImport) {
              fresh.isNewImport = false;
              await isar.grenades.put(fresh);
            }
            clearedIds.add(g.id);
          }
        });
        for (final g in newImportGrenades) {
          if (clearedIds.contains(g.id)) {
            g.isNewImport = false;
          }
        }
        if (mounted) {
          setState(() {});
        }
      } catch (e, st) {
        debugPrint('清除新导入标记失败: $e\n$st');
      }
    }
  }

  void _closeClusterPanel() {
    setState(() {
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
    setState(() {
      _selectedImpactGroupId = groupId;
      _selectedImpactTypeFilter = typeFilter;
    });
  }

  Future<void> _createGrenadeAtCluster(
    GrenadeCluster cluster,
    int layerId, {
    int? impactGroupId,
    int? impactTypeFilter,
  }) async {
    if (_isPushingRoute || !_isMapRouteCurrent) return;
    final isar = _isar;
    if (!isar.isOpen) return;
    _isPushingRoute = true;
    try {
      final impactMode = _isImpactMode;
      final selectedGroupId = impactGroupId ?? _selectedImpactGroupId;
      final selectedTypeFilter = impactTypeFilter ?? _selectedImpactTypeFilter;
      final layer = await isar.mapLayers.get(layerId);
      if (layer == null || !_isMapRouteCurrent || !isar.isOpen) return;
      int? inheritedGroupId;
      int inheritedType = GrenadeType.smoke;
      var impactX = cluster.xRatio;
      var impactY = cluster.yRatio;
      if (impactMode) {
        if (selectedGroupId != null && selectedGroupId > 0) {
          final group = await isar.impactGroups.get(selectedGroupId);
          if (!_isMapRouteCurrent || !isar.isOpen) return;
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
      int id = 0;
      await isar.writeTxn(() async {
        id = await isar.grenades.put(grenade);
        grenade.layer.value = layer;
        await grenade.layer.save();
        await _bindDefaultRoleTagInTxn(isar, id, widget.gameMap.id);
      });
      sendOverlayCommand('reload_data');
      if (!mounted || !_isMapRouteCurrent) return;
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
    }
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

  Future<void> _deleteGrenadesInBatch(List<Grenade> grenades) {
    if (grenades.isEmpty) return Future<void>.value();
    final entrySelectionEpoch = _clusterSelectionEpoch;
    final entryLayerId = _resolveCurrentLayerId();
    // 串行化删除操作，防止并发删库交错覆盖选簇状态
    final previous = _deleteQueueTail.catchError((_) {});
    final current = previous.then(
      (_) => _performDeleteGrenadesInBatch(
        grenades,
        entrySelectionEpoch: entrySelectionEpoch,
        entryLayerId: entryLayerId,
      ),
    );
    _deleteQueueTail = current.catchError((_) {});
    return current;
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
                !nextGrenades
                    .any((g) => g.type == _selectedImpactTypeFilter)) {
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
                if (!nextGrenades.any(
                    (g) => isGrenadeUnassignedToGroup(g, validGroupIds))) {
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

    setState(() {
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

  void _startMoveCluster(GrenadeCluster cluster) {
    setState(() {
      _clusterSelectionEpoch++;
      _isMovingCluster = true;
      _draggingCluster = cluster;
      _dragOffset = Offset(cluster.xRatio, cluster.yRatio);
    });
    _showStatusSnackBar(
      "点击地图新位置以移动点位，或点击取消",
      Colors.cyan,
      duration: const Duration(seconds: 10),
      hideCurrent: false,
      action: SnackBarAction(
          label: "取消", textColor: Colors.white, onPressed: _cancelMoveCluster),
    );
  }

  void _cancelMoveCluster() {
    setState(() => _cancelInteractiveMoveOrPick());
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
    setState(() {
      _clusterSelectionEpoch++;
      _isMovingImpactCluster = true;
      _draggingImpactCluster = effectiveCluster;
      _impactDragOffset =
          Offset(effectiveCluster.xRatio, effectiveCluster.yRatio);
    });
    _showStatusSnackBar(
      "点击地图新位置以移动爆点，或点击取消",
      Colors.purpleAccent,
      duration: const Duration(seconds: 10),
      hideCurrent: false,
      action: SnackBarAction(
        label: "取消",
        textColor: Colors.white,
        onPressed: _cancelMoveImpactCluster,
      ),
    );
  }

  void _cancelMoveImpactCluster() {
    setState(() => _cancelInteractiveMoveOrPick());
  }

  void _startMoveSingleGrenade(Grenade grenade) {
    setState(() {
      _clusterSelectionEpoch++;
      _movingSingleGrenade = grenade;
    });
    _showStatusSnackBar(
      '点击地图移动道具「${grenade.title}」',
      Colors.cyan,
      duration: const Duration(seconds: 10),
      hideCurrent: false,
      action: SnackBarAction(
        label: "取消",
        textColor: Colors.white,
        onPressed: _cancelMoveSingleGrenade,
      ),
    );
  }

  void _startMoveSingleGrenadeImpact(Grenade grenade) {
    final isWallbang = grenade.type == GrenadeType.wallbang;
    setState(() {
      _clusterSelectionEpoch++;
      _movingSingleImpactGrenade = grenade;
    });
    _showStatusSnackBar(
      isWallbang
          ? '点击地图设置穿线方位「${grenade.title}」'
          : '点击地图移动爆点「${grenade.title}」',
      isWallbang ? Colors.cyan : Colors.purpleAccent,
      duration: const Duration(seconds: 10),
      hideCurrent: false,
      action: SnackBarAction(
        label: "取消",
        textColor: Colors.white,
        onPressed: _cancelMoveSingleGrenadeImpact,
      ),
    );
  }

  void _cancelMoveSingleGrenadeImpact() {
    setState(() => _cancelInteractiveMoveOrPick());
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
    var clearedImpactGroup = false;
    final deletedGroupSnapshots = <DeletedImpactGroupSnapshot>[];
    var updatedAreaStrokes = grenade.impactAreaStrokes;
    var updatedXRatio = grenade.xRatio;
    var updatedYRatio = grenade.yRatio;
    var updatedDescription = grenade.description;
    await isar.writeTxn(() async {
      if (!isar.isOpen) throw StateError('数据库已关闭');
      final g = await isar.grenades.get(grenade.id);
      if (g != null) {
        final prevGroupId = g.impactGroupId;
        final oldX = g.impactXRatio;
        final oldY = g.impactYRatio;
        final movedAway = x != null &&
            y != null &&
            oldX != null &&
            oldY != null &&
            (oldX - x) * (oldX - x) + (oldY - y) * (oldY - y) >= 0.02 * 0.02;
        if (x == null || y == null || movedAway) {
          g.description = null;
        }
        updatedDescription = g.description;
        await g.layer.load();
        if (!isar.isOpen) throw StateError('数据库已关闭');
        final layerId = g.layer.value?.id;
        if (shouldClearStrokes || g.type == GrenadeType.wallbang) {
          g.impactAreaStrokes = null;
        } else if (x != null && y != null && oldX != null && oldY != null) {
          g.impactAreaStrokes = translateImpactAreaStrokes(
            g.impactAreaStrokes,
            x - oldX,
            y - oldY,
          );
        }
        updatedAreaStrokes = g.impactAreaStrokes;
        if (x != null && y != null && g.type != GrenadeType.wallbang) {
          final wasUnsetThrow = oldX != null &&
              oldY != null &&
              isZeroLengthPointPair(g.xRatio, g.yRatio, oldX, oldY);
          if (wasUnsetThrow) {
            g.xRatio = x;
            g.yRatio = y;
          }
        }
        updatedXRatio = g.xRatio;
        updatedYRatio = g.yRatio;
        g.impactXRatio = x;
        g.impactYRatio = y;
        if (x == null || y == null || g.type == GrenadeType.wallbang) {
          g.impactGroupId = null;
        } else if (g.impactGroupId != null) {
          final group = await isar.impactGroups.get(g.impactGroupId!);
          if (group == null || group.type != g.type) {
            g.impactGroupId = null;
          } else {
            final dx = group.impactXRatio - x;
            final dy = group.impactYRatio - y;
            if (dx * dx + dy * dy >= 0.02 * 0.02) {
              g.impactGroupId = null;
            }
          }
        }
        clearedImpactGroup = g.impactGroupId == null;
        g.hasLocalEdits = true;
        g.updatedAt = now;
        await isar.grenades.put(g);
        final candidateGroupIds = <int>{};
        if (prevGroupId != null && g.impactGroupId == null) {
          candidateGroupIds.add(prevGroupId);
        }
        if (layerId != null && oldX != null && oldY != null) {
          final layerGroups = await isar.impactGroups
              .filter()
              .layerIdEqualTo(layerId)
              .findAll();
          for (final group in layerGroups) {
            if (_isWithinClusterRadius(
                group.impactXRatio, group.impactYRatio, oldX, oldY)) {
              candidateGroupIds.add(group.id);
            }
          }
        }
        for (final gid in candidateGroupIds) {
          final snapshot =
              await detachAndDeleteEmptyImpactGroupInTxn(isar, gid);
          if (snapshot != null) {
            deletedGroupSnapshots.add(snapshot);
          }
        }
      }
    });
    grenade.xRatio = updatedXRatio;
    grenade.yRatio = updatedYRatio;
    grenade.impactXRatio = x;
    grenade.impactYRatio = y;
    grenade.impactAreaStrokes = shouldClearStrokes ? null : updatedAreaStrokes;
    grenade.description = updatedDescription;
    if (clearedImpactGroup ||
        x == null ||
        y == null ||
        grenade.type == GrenadeType.wallbang) {
      grenade.impactGroupId = null;
    }
    grenade.hasLocalEdits = true;
    grenade.updatedAt = now;
    _invalidateClusterCaches();
    sendOverlayCommand('reload_data');
    if (deletedGroupSnapshots.isNotEmpty) {
      try {
        final deletedAtMs = now.millisecondsSinceEpoch;
        await LanSyncLocalStore().upsertEntityTombstones([
          for (final s in deletedGroupSnapshots)
            buildImpactGroupTombstoneEntry(
              mapName: s.mapName,
              layerName: s.layerName,
              type: s.type,
              name: s.name,
              impactXRatio: s.impactXRatio,
              impactYRatio: s.impactYRatio,
              deletedAtMs: deletedAtMs,
            ),
        ]);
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
    var keepMoveState = false;
    try {
      final isWallbang = grenade.type == GrenadeType.wallbang;
      if (isWallbang &&
          isZeroLengthPointPair(
              grenade.xRatio, grenade.yRatio, targetX, targetY)) {
        if (mounted) {
          _showStatusSnackBar(
            '穿线终点不能与穿点重合，请选择其他方位',
            Colors.orange,
            duration: const Duration(seconds: 2),
          );
        }
        keepMoveState = true;
        return true;
      }
      final wasUnsetThrow = !isWallbang &&
          grenade.impactXRatio != null &&
          grenade.impactYRatio != null &&
          isZeroLengthPointPair(
            grenade.xRatio,
            grenade.yRatio,
            grenade.impactXRatio!,
            grenade.impactYRatio!,
          );
      if (!isWallbang &&
          !wasUnsetThrow &&
          isZeroLengthPointPair(
              grenade.xRatio, grenade.yRatio, targetX, targetY)) {
        if (mounted) {
          _showStatusSnackBar(
            '爆点不能与投掷点重合，请选择其他位置',
            Colors.orange,
            duration: const Duration(seconds: 2),
          );
        }
        keepMoveState = true;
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
    } catch (e) {
      _showSaveFailedSnackBar(e);
      return false;
    } finally {
      if (!keepMoveState) {
        _clearInteractiveMoveState();
      }
    }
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

  Future<void> _openImpactAreaDrawing(Grenade grenade, int layerId) async {
    if (_isPushingRoute || !_isMapRouteCurrent) return;
    final isar = _isar;
    if (!isar.isOpen) return;
    _isPushingRoute = true;
    var shouldRefreshOnFinally = false;
    try {
      if (!hasValidImpactPoint(grenade)) {
        _showStatusSnackBar(
          '请先设置爆点位置',
          Colors.orange,
          duration: const Duration(seconds: 2),
          hideCurrent: false,
        );
        return;
      }
      if (!_isMapRouteCurrent) return;

      final result = await Navigator.push<Map<String, dynamic>>(
        context,
        MaterialPageRoute(
          builder: (_) => AreaDrawScreen.impactArea(
            layerId: layerId,
            impactX: grenade.impactXRatio,
            impactY: grenade.impactYRatio,
            existingStrokes: grenade.impactAreaStrokes,
            grenadeType: grenade.type,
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
        final newStrokes = result['strokes'] as String?;
        final now = DateTime.now();
        var updated = false;
        await isar.writeTxn(() async {
          if (!isar.isOpen) throw StateError('数据库已关闭');
          final g = await isar.grenades.get(grenade.id);
          if (g != null) {
            g.impactAreaStrokes = newStrokes;
            g.hasLocalEdits = true;
            g.updatedAt = now;
            await isar.grenades.put(g);
            updated = true;
          }
        });
        if (!updated) return;
        grenade.impactAreaStrokes = newStrokes;
        grenade.hasLocalEdits = true;
        grenade.updatedAt = now;
        sendOverlayCommand('reload_data');
        if (!mounted) return;
        setState(() {});
        _showStatusSnackBar('✓ 爆点区域已保存', Colors.green, hideCurrent: false);
      }
    } catch (e) {
      shouldRefreshOnFinally = true;
      _showSaveFailedSnackBar(e);
    } finally {
      _isPushingRoute = false;
      if (shouldRefreshOnFinally || _isInteractiveMoveOrPickActive) {
        _clearInteractiveMoveState();
      }
    }
  }

  Future<void> _openGroupImpactAreaDrawing(
    ImpactGroup group,
    List<Grenade> grenades,
    int layerId,
    void Function(void Function())? setPanelState,
  ) async {
    if (_isPushingRoute || !_isMapRouteCurrent) return;
    final isar = _isar;
    if (!isar.isOpen) return;
    _isPushingRoute = true;
    var shouldRefreshOnFinally = false;
    try {
      final dbGroupGrenades =
          await isar.grenades.filter().impactGroupIdEqualTo(group.id).findAll();
      if (!_isMapRouteCurrent || !isar.isOpen) return;
      final allGroupGrenades =
          dbGroupGrenades.isNotEmpty ? dbGroupGrenades : grenades;
      if (allGroupGrenades.isEmpty) return;

      final referenceGrenade = allGroupGrenades.firstWhere(
        hasValidImpactPoint,
        orElse: () => allGroupGrenades.first,
      );
      String? existingStrokes;
      for (final g in allGroupGrenades) {
        if (g.impactAreaStrokes != null && g.impactAreaStrokes!.isNotEmpty) {
          existingStrokes = g.impactAreaStrokes;
          break;
        }
      }

      if (!hasValidImpactPoint(referenceGrenade)) {
        _showStatusSnackBar(
          '分组内道具未设置爆点位置',
          Colors.orange,
          duration: const Duration(seconds: 2),
          hideCurrent: false,
        );
        return;
      }
      if (!mounted || !_isMapRouteCurrent) return;

      final result = await Navigator.push<Map<String, dynamic>>(
        context,
        MaterialPageRoute(
          builder: (_) => AreaDrawScreen.impactArea(
            layerId: layerId,
            impactX: referenceGrenade.impactXRatio,
            impactY: referenceGrenade.impactYRatio,
            existingStrokes: existingStrokes,
            grenadeType: group.type == GrenadeType.molotov
                ? GrenadeType.molotov
                : GrenadeType.smoke,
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
        final newStrokes = result['strokes'] as String?;
        final now = DateTime.now();
        final updatedIds = <int>{};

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
              freshGrenade.impactAreaStrokes = newStrokes;
              freshGrenade.hasLocalEdits = true;
              freshGrenade.updatedAt = now;
              await isar.grenades.put(freshGrenade);
              updatedIds.add(freshGrenade.id);
            }
          }
        });

        for (final g in allGroupGrenades) {
          if (!updatedIds.contains(g.id)) continue;
          g.impactAreaStrokes = newStrokes;
          g.hasLocalEdits = true;
          g.updatedAt = now;
        }
        for (final g in grenades) {
          if (!updatedIds.contains(g.id)) continue;
          g.impactAreaStrokes = newStrokes;
          g.hasLocalEdits = true;
          g.updatedAt = now;
        }

        sendOverlayCommand('reload_data');
        if (!mounted) return;
        setState(() {});
        setPanelState?.call(() {});

        _showStatusSnackBar(
          '✓ 已同步更新分组内 ${updatedIds.length} 个道具的爆点区域',
          Colors.green,
          hideCurrent: false,
        );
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

  void _cancelMoveSingleGrenade() {
    setState(() => _cancelInteractiveMoveOrPick());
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
      setState(clearState);
    } else {
      clearState();
    }
  }

  void _clearInteractiveMoveState() {
    _resetInteractiveState(() {
      _isMovingCluster = false;
      _draggingCluster = null;
      _dragOffset = null;
      _dragAnchorOffset = null;
      _isMovingImpactCluster = false;
      _draggingImpactCluster = null;
      _impactDragOffset = null;
      _impactDragAnchorOffset = null;
      _movingSingleGrenade = null;
      _movingSingleImpactGrenade = null;
      _isBatchedClusterLongPressDragActive = false;
      _frozenThrowBatchClusters = null;
      _frozenImpactBatchClusters = null;
    });
  }

  void _onClusterDragEnd() {
    if (_draggingCluster == null || _dragOffset == null) {
      _clearInteractiveMoveState();
      return;
    }
    final movedCluster = _draggingCluster!;
    final targetX = _dragOffset!.dx.clamp(0.0, 1.0);
    final targetY = _dragOffset!.dy.clamp(0.0, 1.0);
    var outcome = _CoordPersistOutcome.skippedClosed;
    try {
      outcome = _persistGrenadesCoordsSync(
        movedCluster.grenades,
        targetX,
        targetY,
        isImpact: false,
        reloadFromDb: true,
      );
      if (outcome == _CoordPersistOutcome.skippedClosed) {
        _showSaveFailedSnackBar('数据库已关闭');
      }
    } catch (e) {
      _showSaveFailedSnackBar(e);
    } finally {
      _clearInteractiveMoveState();
    }
    if (outcome == _CoordPersistOutcome.saved) {
      _refreshSelectedClusterIfMoved(
        movedCluster,
        targetX: targetX,
        targetY: targetY,
        isImpact: false,
      );
    }
  }

  void _onImpactClusterDragEnd() {
    if (_draggingImpactCluster == null || _impactDragOffset == null) {
      _clearInteractiveMoveState();
      return;
    }
    final movedCluster = _draggingImpactCluster!;
    final targetX = _impactDragOffset!.dx.clamp(0.0, 1.0);
    final targetY = _impactDragOffset!.dy.clamp(0.0, 1.0);
    var outcome = _CoordPersistOutcome.skippedClosed;
    try {
      outcome = _persistGrenadesCoordsSync(
        movedCluster.grenades,
        targetX,
        targetY,
        isImpact: true,
        layerId: _resolveCurrentLayerId(),
        oldX: movedCluster.xRatio,
        oldY: movedCluster.yRatio,
      );
      if (outcome == _CoordPersistOutcome.skippedClosed) {
        _showSaveFailedSnackBar('数据库已关闭');
      }
    } catch (e) {
      _showSaveFailedSnackBar(e);
    } finally {
      _clearInteractiveMoveState();
    }
    if (outcome == _CoordPersistOutcome.saved) {
      _refreshSelectedClusterIfMoved(
        movedCluster,
        targetX: targetX,
        targetY: targetY,
        isImpact: true,
      );
    }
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
    return mounted &&
        _joystickSessionToken == initialToken &&
        ref.read(isEditModeProvider) &&
        _isImpactMode == expectedImpactMode &&
        _resolveCurrentLayerId() == sourceLayerId &&
        isTargetStillVisible &&
        !_isInteractiveMoveOrPickActive &&
        _draggingCluster == null &&
        hasConsistentPanelState &&
        !_isPushingRoute &&
        ModalRoute.of(context)?.isCurrent == true;
  }

  Future<void> _showJoystickSheet(GrenadeCluster cluster) async {
    if (_isOpeningJoystickSheet ||
        _joystickCluster != null ||
        _joystickImpactCluster != null) {
      return;
    }
    _isOpeningJoystickSheet = true;
    final expectedSelectionEpoch = ++_clusterSelectionEpoch;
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
      setState(() {
        _joystickCluster = cluster;
        _joystickOriginalOffset = Offset(cluster.xRatio, cluster.yRatio);
        _joystickDragOffset = Offset(cluster.xRatio, cluster.yRatio);
      });
    } finally {
      _isOpeningJoystickSheet = false;
    }
    if (!mounted) return;

    try {
      await showJoystickBottomSheet(
        context: context,
        barrierColor: Colors.transparent,
        opacity: opacity,
        speedLevel: speed,
        clusterName:
            cluster.grenades.isNotEmpty ? cluster.grenades.first.title : null,
        onMove: (direction) => _handleJoystickMove(direction, speed),
        onConfirm: _confirmJoystickMove,
        onCancel: _cancelJoystickMove,
        onDismissReady: (dismiss) {
          if (_joystickSessionToken == sessionToken &&
              mounted &&
              ref.read(isEditModeProvider) &&
              _isImpactMode == expectedImpactMode &&
              _resolveCurrentLayerId() == sourceLayerId &&
              _joystickCluster != null &&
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
    if (mounted &&
        _joystickSessionToken == sessionToken &&
        _joystickCluster != null) {
      _cancelJoystickMove();
    }
  }

  void _handleJoystickMove(Offset direction, int speedLevel) {
    if (_joystickCluster == null || _joystickDragOffset == null) return;

    // 速度档位步长：1档=0.0005，5档=0.0025
    final step = 0.0005 + (speedLevel - 1) * 0.0005;
    final newX =
        (_joystickDragOffset!.dx + direction.dx * step).clamp(0.0, 1.0);
    final newY =
        (_joystickDragOffset!.dy + direction.dy * step).clamp(0.0, 1.0);

    setState(() {
      _joystickDragOffset = Offset(newX, newY);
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
    if (!isValidMapImageBounds(bounds)) return;
    final pointX = bounds.offsetX + safeX * bounds.width;
    final pointY = bounds.offsetY + safeY * bounds.height;
    final viewportCenterX = size.width / 2;
    final viewportCenterY = size.height / 2;

    final targetPositionX = (viewportCenterX - pointX) * scale;
    final targetPositionY = (viewportCenterY - pointY) * scale;
    if (!targetPositionX.isFinite || !targetPositionY.isFinite) return;

    _photoViewController.position = Offset(targetPositionX, targetPositionY);
  }

  void _confirmJoystickMove() {
    if (_joystickCluster == null || _joystickDragOffset == null) {
      _cancelJoystickMove();
      return;
    }

    final movedCluster = _joystickCluster!;
    final targetX = _joystickDragOffset!.dx;
    final targetY = _joystickDragOffset!.dy;
    var outcome = _CoordPersistOutcome.skippedClosed;
    try {
      outcome = _persistGrenadesCoordsSync(
        movedCluster.grenades,
        targetX,
        targetY,
        isImpact: false,
        reloadFromDb: true,
      );
      if (outcome == _CoordPersistOutcome.skippedClosed) {
        _showSaveFailedSnackBar('数据库已关闭');
      }
    } catch (e) {
      _showSaveFailedSnackBar(e);
    } finally {
      _resetInteractiveState(() {
        _joystickCluster = null;
        _joystickOriginalOffset = null;
        _joystickDragOffset = null;
      });
    }
    if (outcome == _CoordPersistOutcome.saved) {
      _showStatusSnackBar("✓ 点位已移动", Colors.green, hideCurrent: false);
      _refreshSelectedClusterIfMoved(
        movedCluster,
        targetX: targetX,
        targetY: targetY,
        isImpact: false,
      );
    }
  }

  void _cancelJoystickMove() {
    setState(() {
      _clusterSelectionEpoch++;
      _joystickDragOffset = _joystickOriginalOffset;
      _joystickCluster = null;
      _joystickOriginalOffset = null;
      _joystickDragOffset = null;
    });
  }

  Future<void> _showJoystickSheetForImpact(GrenadeCluster cluster) async {
    if (_isOpeningJoystickSheet ||
        _joystickCluster != null ||
        _joystickImpactCluster != null) {
      return;
    }
    _isOpeningJoystickSheet = true;
    final expectedSelectionEpoch = ++_clusterSelectionEpoch;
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
      setState(() {
        _joystickImpactCluster = cluster;
        _joystickImpactOriginalOffset = Offset(cluster.xRatio, cluster.yRatio);
        _impactJoystickDragOffset = Offset(cluster.xRatio, cluster.yRatio);
      });
    } finally {
      _isOpeningJoystickSheet = false;
    }
    if (!mounted) return;

    try {
      await showJoystickBottomSheet(
        context: context,
        barrierColor: Colors.transparent,
        opacity: opacity,
        speedLevel: speed,
        clusterName: cluster.grenades.isNotEmpty
            ? '爆点: ${cluster.grenades.first.title}'
            : '爆点',
        onMove: (direction) => _handleJoystickMoveForImpact(direction, speed),
        onConfirm: () =>
            _confirmJoystickMoveForImpact(sourceLayerId: sourceLayerId),
        onCancel: _cancelJoystickMoveForImpact,
        onDismissReady: (dismiss) {
          if (_joystickSessionToken == sessionToken &&
              mounted &&
              ref.read(isEditModeProvider) &&
              _isImpactMode == expectedImpactMode &&
              _resolveCurrentLayerId() == sourceLayerId &&
              _joystickImpactCluster != null &&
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
    if (mounted &&
        _joystickSessionToken == sessionToken &&
        _joystickImpactCluster != null) {
      _cancelJoystickMoveForImpact();
    }
  }

  void _handleJoystickMoveForImpact(Offset direction, int speedLevel) {
    if (_joystickImpactCluster == null || _impactJoystickDragOffset == null) {
      return;
    }

    final step = 0.0005 + (speedLevel - 1) * 0.0005;
    final newX =
        (_impactJoystickDragOffset!.dx + direction.dx * step).clamp(0.0, 1.0);
    final newY =
        (_impactJoystickDragOffset!.dy + direction.dy * step).clamp(0.0, 1.0);

    setState(() {
      _impactJoystickDragOffset = Offset(newX, newY);
    });
    _centerMapOnPoint(newX, newY);
  }

  void _confirmJoystickMoveForImpact({int? sourceLayerId}) {
    if (_joystickImpactCluster == null || _impactJoystickDragOffset == null) {
      _cancelJoystickMoveForImpact();
      return;
    }

    final movedCluster = _joystickImpactCluster!;
    final targetX = _impactJoystickDragOffset!.dx.clamp(0.0, 1.0);
    final targetY = _impactJoystickDragOffset!.dy.clamp(0.0, 1.0);
    var outcome = _CoordPersistOutcome.skippedClosed;
    try {
      outcome = _persistGrenadesCoordsSync(
        movedCluster.grenades,
        targetX,
        targetY,
        isImpact: true,
        layerId: sourceLayerId ?? _resolveCurrentLayerId(),
        oldX: movedCluster.xRatio,
        oldY: movedCluster.yRatio,
      );
      if (outcome == _CoordPersistOutcome.skippedClosed) {
        _showSaveFailedSnackBar('数据库已关闭');
      }
    } catch (e) {
      _showSaveFailedSnackBar(e);
    } finally {
      _resetInteractiveState(() {
        _joystickImpactCluster = null;
        _joystickImpactOriginalOffset = null;
        _impactJoystickDragOffset = null;
      });
    }
    if (outcome == _CoordPersistOutcome.saved) {
      _showStatusSnackBar("✓ 爆点已移动", Colors.purpleAccent, hideCurrent: false);
      _refreshSelectedClusterIfMoved(
        movedCluster,
        targetX: targetX,
        targetY: targetY,
        isImpact: true,
      );
    }
  }

  void _cancelJoystickMoveForImpact() {
    setState(() {
      _clusterSelectionEpoch++;
      _impactJoystickDragOffset = _joystickImpactOriginalOffset;
      _joystickImpactCluster = null;
      _joystickImpactOriginalOffset = null;
      _impactJoystickDragOffset = null;
    });
  }

  // 以鼠标指针为中心计算缩放补偿偏移
  void _handleMouseWheelZoom(PointerScrollEvent event, Size viewportSize) {
    final double scrollDelta = event.scrollDelta.dy;
    if (scrollDelta == 0) return;

    final double zoomFactor = scrollDelta > 0 ? 0.9 : 1.1;
    final double currentScale = _photoViewController.scale ?? 1.0;
    final Offset currentPosition = _photoViewController.position;

    const minScale = 0.8;
    const maxScale = 5.0;
    final double newScale =
        (currentScale * zoomFactor).clamp(minScale, maxScale);

    if ((newScale - currentScale).abs() < 0.0001) return;

    final Offset viewportCenter = viewportSize.center(Offset.zero);
    final Offset cursorPosition = event.localPosition - viewportCenter;
    final double scaleRatio = newScale / currentScale;
    final Offset newPosition =
        cursorPosition * (1 - scaleRatio) + currentPosition * scaleRatio;

    _photoViewController.updateMultiple(
      scale: newScale,
      position: newPosition,
    );
  }

  Widget _buildImpactClusterWidget({
    required GrenadeCluster cluster,
    required bool isEditMode,
    required int layerId,
    required double markerScale,
    required MapImageBounds imageBounds,
    required bool denseStyle,
  }) {
    final isDragging = isSameCluster(_draggingImpactCluster, cluster);
    final isJoystickMoving = isSameCluster(_joystickImpactCluster, cluster);
    double? overrideX;
    double? overrideY;
    if (isDragging && _impactDragOffset != null) {
      overrideX = _impactDragOffset!.dx;
      overrideY = _impactDragOffset!.dy;
    }
    if (isJoystickMoving && _impactJoystickDragOffset != null) {
      overrideX = _impactJoystickDragOffset!.dx;
      overrideY = _impactJoystickDragOffset!.dy;
    }

    final isMovingSelf = (_isMovingImpactCluster && isDragging) ||
        _isMovingSelfSingleCluster(cluster, isImpactCluster: true);

    return MapImpactClusterMarker(
      cluster: cluster,
      markerScale: markerScale,
      imageBounds: imageBounds,
      denseStyle: denseStyle,
      useLegacyMarkers: _useLegacyMapMarkers,
      overrideX: overrideX,
      overrideY: overrideY,
      isSelected: isSameCluster(_selectedClusterForImpact, cluster),
      isDragging: isDragging,
      isJoystickMoving: isJoystickMoving,
      ignorePointer: _isPickingWallbangLine || isMovingSelf,
      onTap: () => _handleClusterTap(cluster, layerId),
      onLongPressStart: (isEditMode &&
              !_isInteractiveMoveOrPickActive &&
              !_isOpeningJoystickSheet)
          ? (details) =>
              _startImpactClusterLongPress(cluster, details.globalPosition)
          : null,
      onLongPressMoveUpdate: isEditMode
          ? (details) {
              if (_impactDragAnchorOffset == null) return;
              final touchRatio = _getLocalPosition(details.globalPosition);
              if (touchRatio == null) return;
              setState(() {
                final newPos = touchRatio - _impactDragAnchorOffset!;
                _impactDragOffset = Offset(
                  newPos.dx.clamp(0.0, 1.0),
                  newPos.dy.clamp(0.0, 1.0),
                );
              });
            }
          : null,
      onLongPressEnd: isEditMode
          ? (_) {
              if (_impactDragAnchorOffset != null) _onImpactClusterDragEnd();
            }
          : null,
      onLongPressCancel: isEditMode ? _cancelActiveLongPressDrag : null,
    );
  }

  Widget _buildThrowClusterWidget({
    required GrenadeCluster cluster,
    required bool isEditMode,
    required int layerId,
    required double markerScale,
    required MapImageBounds imageBounds,
    required bool denseStyle,
  }) {
    double? overrideX;
    double? overrideY;
    if (isSameCluster(_draggingCluster, cluster) && _dragOffset != null) {
      overrideX = _dragOffset!.dx;
      overrideY = _dragOffset!.dy;
    }
    if (isSameCluster(_joystickCluster, cluster) &&
        _joystickDragOffset != null) {
      overrideX = _joystickDragOffset!.dx;
      overrideY = _joystickDragOffset!.dy;
    }

    final isMovingSelf =
        (_isMovingCluster && isSameCluster(_draggingCluster, cluster)) ||
            _isMovingSelfSingleCluster(cluster, isImpactCluster: false);

    return MapThrowClusterMarker(
      cluster: cluster,
      markerScale: markerScale,
      imageBounds: imageBounds,
      denseStyle: denseStyle,
      useLegacyMarkers: _useLegacyMapMarkers,
      overrideX: overrideX,
      overrideY: overrideY,
      ignorePointer: _shouldIgnoreThrowClusterPointers || isMovingSelf,
      onTap: () => _handleClusterTap(cluster, layerId),
      onLongPressStart: (isEditMode &&
              !_isInteractiveMoveOrPickActive &&
              !_isOpeningJoystickSheet)
          ? (details) =>
              _startThrowClusterLongPress(cluster, details.globalPosition)
          : null,
      onLongPressMoveUpdate: isEditMode
          ? (details) {
              if (_dragAnchorOffset == null) return;
              final touchRatio = _getLocalPosition(details.globalPosition);
              if (touchRatio == null) return;
              setState(() {
                final newPos = touchRatio - _dragAnchorOffset!;
                _dragOffset = Offset(
                  newPos.dx.clamp(0.0, 1.0),
                  newPos.dy.clamp(0.0, 1.0),
                );
              });
            }
          : null,
      onLongPressEnd: isEditMode
          ? (_) {
              if (_dragAnchorOffset != null) _onClusterDragEnd();
            }
          : null,
      onLongPressCancel: isEditMode ? _cancelActiveLongPressDrag : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<bool>(isEditModeProvider, (prev, next) {
      if (!next &&
          (_isInteractiveMoveOrPickActive ||
              _isOpeningJoystickSheet ||
              _dismissActiveJoystickSheet != null)) {
        setState(() => _cancelInteractiveMoveOrPick(hideSnackBar: false));
      }
    });
    ref.listen<int>(selectedLayerIndexProvider, (prev, next) {
      if (prev != null && prev != next) {
        setState(() {
          _photoViewDetached = true;
          _clusterSelectionEpoch++;
          _cancelInteractiveMoveOrPick();
          _selectedClusterForImpact = null;
          _selectedImpactTypeFilter = null;
          _selectedImpactGroupId = null;
        });
        _updateOverlayState(next);
      }
    });
    ref.listen<AsyncValue<int>>(grenadeTagRevisionProvider, (prev, next) {
      if (ref.read(selectedTagIdsProvider).isNotEmpty) {
        _pruneDeletedSelectedTagIds();
      }
    });
    ref.listen<Set<int>>(selectedTagIdsProvider, (prev, next) {
      if (next.isNotEmpty) {
        _pruneDeletedSelectedTagIds();
      }
    });

    final isEditMode = ref.watch(isEditModeProvider);
    final layerIndex = ref.watch(selectedLayerIndexProvider);
    final teamFilter = ref.watch(teamFilterProvider);
    final onlyFav = ref.watch(onlyFavoritesProvider);
    final selectedTypes = ref.watch(typeFilterProvider);
    final showSpawnPoints = ref.watch(showSpawnPointsProvider);
    final showCasualSpawnPoints = ref.watch(showCasualSpawnPointsProvider);
    final showHostagePoints = ref.watch(showHostagePointsProvider);

    final mapName = widget.gameMap.name.toLowerCase();
    final spawnConfig = spawnPointData[mapName];
    final hasCasualSpawns = spawnConfig?.hasCasualSpawns ?? false;
    final hasHostageSpawns = spawnConfig?.hasHostageSpawns ?? false;
    final effectiveShowHostages = showHostagePoints && hasHostageSpawns;
    final showAnyPresetPoints = showSpawnPoints || effectiveShowHostages;

    final layers = _loadSortedLayers();
    final currentLayer =
        (layers.isNotEmpty && layerIndex >= 0 && layerIndex < layers.length)
            ? layers[layerIndex]
            : (layers.isNotEmpty ? layers.last : null);
    if (currentLayer == null) {
      _photoViewDetached = true;
      return const Scaffold(body: Center(child: Text("数据错误：无楼层信息")));
    }
    ref.listen<AsyncValue<List<Grenade>>>(
      mapFilteredGrenadesProvider(currentLayer.id),
      (prev, next) {
        if (next is! AsyncData<List<Grenade>>) return;
        if (!_isInteractiveMoveOrPickActive &&
            !_isOpeningJoystickSheet &&
            _dismissActiveJoystickSheet == null) {
          return;
        }
        final visibleIds = next.value.map((g) => g.id).toSet();
        if (!_hasMissingMoveTarget(visibleIds)) return;
        setState(() => _cancelInteractiveMoveOrPick());
      },
    );
    final layerImageProvider = imageProviderFromPath(currentLayer.assetPath);

    final grenadesAsync =
        ref.watch(mapFilteredGrenadesProvider(currentLayer.id));
    final filteredGrenades = grenadesAsync.value ?? const <Grenade>[];
    final spawnPartition = (showSpawnPoints && spawnConfig != null)
        ? partitionSpawnGrenades(
            spawnConfig,
            filteredGrenades,
            includeCasual: showCasualSpawnPoints && hasCasualSpawns,
          )
        : (
            occupiedKeys: const <String>{},
            regularGrenades: filteredGrenades,
            spawnEntries: const <({String key, GrenadeCluster cluster})>[],
          );
    String? selectedSpawnKey;
    if (_selectedClusterForImpact != null && !_isImpactMode) {
      for (final entry in spawnPartition.spawnEntries) {
        if (isSameCluster(entry.cluster, _selectedClusterForImpact)) {
          selectedSpawnKey = entry.key;
          break;
        }
      }
    }
    final selectedTagIds = ref.watch(selectedTagIdsProvider);
    Set<int>? tagMatchedIds;
    if (selectedTagIds.isNotEmpty) {
      final tagMatchedAsync = ref.watch(tagMatchedGrenadeIdsProvider);
      tagMatchedIds = tagMatchedAsync.when(
        data: (ids) => ids,
        loading: () =>
            tagMatchedAsync.hasValue ? tagMatchedAsync.value : const <int>{},
        error: (_, __) => null,
      );
    }
    final showMapGrenadeListPanel =
        globalSettingsService?.getShowMapGrenadeList() ?? false;
    final showFavoritesBar = !isEditMode && _selectedClusterForImpact == null;
    final isMobile = AppBreakpoints.isMobile(context);

    final folderService = _favoriteFolderService;
    final allMapGrenades = _cachedAllMapGrenades;
    final allMapGrenadeEntries = _cachedAllMapGrenadeEntries;
    final isar = _isar;
    final activeImpactGroupId = _selectedImpactGroupId;
    final activeImpactTypeFilter = _selectedImpactTypeFilter;
    final panelCluster = _selectedClusterForImpact;
    final panelLayerId = currentLayer.id;
    final panelEpoch = _clusterSelectionEpoch;

    void onSpawnPointTap(SpawnPoint spawn, bool isCT, bool isCasual) {
      if (_isInteractiveMoveOrPickActive ||
          _isOpeningJoystickSheet ||
          _dismissActiveJoystickSheet != null) {
        setState(() => _cancelInteractiveMoveOrPick());
      }
      showSpawnPointBottomSheet(
        context: context,
        ref: ref,
        spawn: spawn,
        isCT: isCT,
        layerId: currentLayer.id,
        isCasual: isCasual,
        onCreateAtSpawn: (ratioPosition, targetLayerId) {
          if (_isPushingRoute) return;
          setState(() {
            _tempTapPosition = ratioPosition;
          });
          _createGrenade(targetLayerId, forceThrowMode: true);
        },
      );
    }

    final textScale =
        math.max(1.0, MediaQuery.textScalerOf(context).scale(1.0));
    final mobileToolbarHeight =
        textScale <= 1.0 ? 54.0 : 54.0 + (textScale - 1.0) * 16.0;
    final desktopToolbarHeight = textScale <= 1.0
        ? kToolbarHeight
        : kToolbarHeight + (textScale - 1.0) * 16.0;
    final editModeBadgeHeight =
        textScale <= 1.0 ? 34.0 : 34.0 + (textScale - 1.0) * 14.0;

    return Scaffold(
      resizeToAvoidBottomInset: false,
      appBar: AppBar(
        toolbarHeight: isMobile ? mobileToolbarHeight : desktopToolbarHeight,
        backgroundColor: Theme.of(context).colorScheme.surface,
        surfaceTintColor: Colors.transparent,
        titleSpacing: 0,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Container(
            height: 1,
            color: context.appTheme.subtleBorder,
          ),
        ),
        title: MapAppBarTitle(
          gameMap: widget.gameMap,
          isMobile: isMobile,
          allMapGrenades: allMapGrenades,
          isar: isar,
          onSearchResultSelected: _onSearchResultSelected,
        ),
        actions: [
          if (isMobile)
            Padding(
              padding: EdgeInsets.only(
                left: textScale <= 1.0 ? 8 : 6,
                right: textScale <= 1.0 ? 12 : 10,
              ),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  final value = !isEditMode;
                  ref.read(isEditModeProvider.notifier).state = value;
                  _showGrenadeCreateModeHint(value);
                },
                child: AnimatedContainer(
                  duration: AppMotion.quick,
                  height: editModeBadgeHeight,
                  padding: EdgeInsets.symmetric(
                    horizontal: textScale <= 1.0 ? 10 : 8,
                  ),
                  decoration: BoxDecoration(
                    color: isEditMode
                        ? Theme.of(context)
                            .colorScheme
                            .primary
                            .withValues(alpha: 0.18)
                        : Theme.of(context)
                            .colorScheme
                            .surfaceContainerHighest
                            .withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        isEditMode
                            ? Icons.edit_rounded
                            : Icons.visibility_outlined,
                        size: 16,
                        color: isEditMode
                            ? Theme.of(context).colorScheme.primary
                            : Theme.of(context).iconTheme.color,
                      ),
                      const SizedBox(width: 4),
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: textScale <= 1.0 ? double.infinity : 52,
                        ),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            isEditMode ? '编辑' : '浏览',
                            maxLines: 1,
                            softWrap: false,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: isEditMode
                                  ? Theme.of(context).colorScheme.primary
                                  : Theme.of(context)
                                      .textTheme
                                      .bodyMedium
                                      ?.color,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                      value: false,
                      icon: Icon(Icons.visibility_outlined, size: 16),
                      label: Text('浏览')),
                  ButtonSegment(
                      value: true,
                      icon: Icon(Icons.edit_outlined, size: 16),
                      label: Text('编辑')),
                ],
                selected: {isEditMode},
                onSelectionChanged: (selection) {
                  final value = selection.first;
                  ref.read(isEditModeProvider.notifier).state = value;
                  _showGrenadeCreateModeHint(value);
                },
              ),
            ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, bodyConstraints) => Column(
          children: [
            Expanded(
              child: LayoutBuilder(builder: (context, constraints) {
              if (constraints.maxWidth <= 0 || constraints.maxHeight <= 0) {
                _photoViewDetached = true;
                return const ColoredBox(color: Colors.black);
              }
              if (_photoViewDetached ||
                  (_activePhotoViewLayerId != null &&
                      _activePhotoViewLayerId != currentLayer.id)) {
                _photoViewDetached = false;
                // 重挂或切层前复位控制器并同步 prevValue，避免首帧沿用旧缩放
                _photoViewController.reset();
                _photoViewController.prevValue = _photoViewController.value;
              }
              _activePhotoViewLayerId = currentLayer.id;
              final viewportSize =
                  Size(constraints.maxWidth, constraints.maxHeight);
              final spawnBottomInset = layers.length > 1 ? 184.0 : 68.0;
              final desktopSpawnMaxHeight =
                  (constraints.maxHeight - 62.0 - spawnBottomInset)
                      .clamp(0.0, 340.0);
              return Stack(
                children: [
                  Positioned.fill(
                    child: Listener(
                      onPointerSignal: (event) {
                        if (event is PointerScrollEvent) {
                          _handleMouseWheelZoom(event, viewportSize);
                        }
                      },
                      onPointerMove: (event) {
                        if (!_isBatchedClusterLongPressDragActive) return;
                        _handleBatchedClusterLongPressMoveUpdate(
                            event.position);
                      },
                      onPointerCancel: (_) => _cancelActiveLongPressDrag(),
                      child: PhotoView.customChild(
                        key: ValueKey(currentLayer.id),
                        controller: _photoViewController,
                        initialScale: PhotoViewComputedScale.covered,
                        minScale: PhotoViewComputedScale.contained * 0.8,
                        maxScale: PhotoViewComputedScale.covered * 5.0,
                        child: StreamBuilder<PhotoViewControllerValue>(
                          stream: _photoViewController.outputStateStream,
                          initialData: _photoViewController.value,
                          builder: (context, snapshot) {
                            final controllerValue = snapshot.data;
                            final rawScale = controllerValue?.scale ?? 1.0;
                            final double scale =
                                (rawScale.isFinite && rawScale > 0)
                                    ? rawScale
                                    : 1.0;
                            final Offset position = controllerValue?.position ??
                                _photoViewController.position;
                            final double markerScale = 1.0 / scale;

                            final imageBounds = computeMapImageBounds(
                              constraints.maxWidth,
                              constraints.maxHeight,
                            );
                            final visibleRatioRect =
                                computeVisibleImageRatioRect(
                              constraints: constraints,
                              scale: scale,
                              position: position,
                              imageBounds: imageBounds,
                            );
                            final pointCullMarginX = imageBounds.width > 0
                                ? 28 / imageBounds.width
                                : 0.0;
                            final pointCullMarginY = imageBounds.height > 0
                                ? 28 / imageBounds.height
                                : 0.0;
                            final lineCullMarginX = imageBounds.width > 0
                                ? 40 / imageBounds.width
                                : 0.0;
                            final lineCullMarginY = imageBounds.height > 0
                                ? 40 / imageBounds.height
                                : 0.0;
                            List<GrenadeCluster> batchedTapClusters = const [];
                            List<GrenadeCluster> batchedPaintClusters =
                                const [];
                            var enableBatchedClusterHitTest = false;
                            var batchedClustersAreImpact = false;

                            final markerOverlayWidgets = grenadesAsync.when(
                              skipLoadingOnReload: true,
                              data: (list) => buildMapMarkerOverlayWidgets(
                                context: context,
                                list: list,
                                constraints: constraints,
                                scale: scale,
                                markerScale: markerScale,
                                imageBounds: imageBounds,
                                visibleRatioRect: visibleRatioRect,
                                pointCullMarginX: pointCullMarginX,
                                pointCullMarginY: pointCullMarginY,
                                lineCullMarginX: lineCullMarginX,
                                lineCullMarginY: lineCullMarginY,
                                isEditMode: isEditMode,
                                isImpactMode: _isImpactMode,
                                useLegacyMarkers: _useLegacyMapMarkers,
                                currentLayerId: currentLayer.id,
                                spawnPartition: spawnPartition,
                                selectedClusterForImpact:
                                    _selectedClusterForImpact,
                                selectedImpactTypeFilter:
                                    _selectedImpactTypeFilter,
                                selectedImpactGroupId: _selectedImpactGroupId,
                                validImpactGroupIds:
                                    _cachedValidImpactGroupIdsByLayer[
                                            currentLayer.id] ??
                                        const <int>{},
                                draggingCluster: _draggingCluster,
                                joystickCluster: _joystickCluster,
                                draggingImpactCluster: _draggingImpactCluster,
                                joystickImpactCluster: _joystickImpactCluster,
                                isBatchedClusterLongPressDragActive:
                                    _isBatchedClusterLongPressDragActive,
                                frozenThrowBatchClusters:
                                    _frozenThrowBatchClusters,
                                frozenImpactBatchClusters:
                                    _frozenImpactBatchClusters,
                                batchedDragVisualTick: _batchedDragVisualTick,
                                grenadeTypePictures: _grenadeTypePictures,
                                adaptiveClusterThreshold:
                                    _getAdaptiveClusterThreshold(
                                  scale: scale,
                                  grenadeCount: list.length,
                                ),
                                getThrowClusters: _getThrowClusters,
                                getImpactClusters: _getImpactClusters,
                                buildImpactClusterWidget:
                                    (cluster, denseStyle) =>
                                        _buildImpactClusterWidget(
                                  cluster: cluster,
                                  isEditMode: isEditMode,
                                  layerId: currentLayer.id,
                                  markerScale: markerScale,
                                  imageBounds: imageBounds,
                                  denseStyle: denseStyle,
                                ),
                                buildThrowClusterWidget:
                                    (cluster, denseStyle) =>
                                        _buildThrowClusterWidget(
                                  cluster: cluster,
                                  isEditMode: isEditMode,
                                  layerId: currentLayer.id,
                                  markerScale: markerScale,
                                  imageBounds: imageBounds,
                                  denseStyle: denseStyle,
                                ),
                                setBatchState: ({
                                  required tapClusters,
                                  required paintClusters,
                                  required enableHitTest,
                                  required clustersAreImpact,
                                }) {
                                  batchedTapClusters = tapClusters;
                                  batchedPaintClusters = paintClusters;
                                  enableBatchedClusterHitTest = enableHitTest;
                                  batchedClustersAreImpact = clustersAreImpact;
                                },
                              ),
                              error: (_, __) => const <Widget>[],
                              loading: () => const <Widget>[],
                            );

                            final fallback = Container(
                              width: constraints.maxWidth,
                              height: constraints.maxHeight,
                              color: const Color(0xFF616161),
                            );

                            return GestureDetector(
                              onTapUp: (d) {
                                if (enableBatchedClusterHitTest &&
                                    !_isPickingWallbangLine &&
                                    (batchedClustersAreImpact ||
                                        !_shouldIgnoreThrowClusterPointers)) {
                                  final hitCluster =
                                      _hitTestClusterAtGlobalPosition(
                                    d.globalPosition,
                                    clusters: batchedTapClusters,
                                    photoScale: scale,
                                    imageBounds: imageBounds,
                                  );
                                  if (hitCluster != null &&
                                      !_isMovingSelfSingleCluster(
                                        hitCluster,
                                        isImpactCluster:
                                            batchedClustersAreImpact,
                                      )) {
                                    _handleClusterTap(
                                      hitCluster,
                                      currentLayer.id,
                                      tapDetails: d,
                                    );
                                    return;
                                  }
                                }
                                _handleTap(d, currentLayer.id);
                              },
                              onLongPressStart: (d) {
                                if (_isOpeningJoystickSheet) return;
                                if (isEditMode &&
                                    enableBatchedClusterHitTest &&
                                    !_isInteractiveMoveOrPickActive) {
                                  final hitCluster =
                                      _hitTestClusterAtGlobalPosition(
                                    d.globalPosition,
                                    clusters: batchedTapClusters,
                                    photoScale: scale,
                                    imageBounds: imageBounds,
                                  );
                                  if (hitCluster != null) {
                                    if (batchedClustersAreImpact) {
                                      _startImpactClusterLongPress(
                                        hitCluster,
                                        d.globalPosition,
                                        batchedClustersSnapshot:
                                            batchedTapClusters,
                                      );
                                    } else {
                                      _startThrowClusterLongPress(
                                        hitCluster,
                                        d.globalPosition,
                                        batchedClustersSnapshot:
                                            batchedPaintClusters,
                                      );
                                    }
                                    return;
                                  }
                                }
                                if (_getGrenadeCreateMode() !=
                                    _grenadeCreateModeLongPress) {
                                  return;
                                }
                                _tryCreateGrenadeAtGlobalPosition(
                                    d.globalPosition, currentLayer.id);
                              },
                              onLongPressMoveUpdate: (d) {
                                if (!isEditMode ||
                                    !_isBatchedClusterLongPressDragActive) {
                                  return;
                                }
                              },
                              onLongPressEnd: (d) {
                                if (!isEditMode ||
                                    !_isBatchedClusterLongPressDragActive) {
                                  return;
                                }
                                _handleBatchedClusterLongPressEnd();
                              },
                              onLongPressCancel: isEditMode
                                  ? _cancelActiveLongPressDrag
                                  : null,
                              child: Stack(
                                key: _stackKey,
                                children: [
                                  layerImageProvider == null
                                      ? fallback
                                      : Image(
                                          image: layerImageProvider,
                                          width: constraints.maxWidth,
                                          height: constraints.maxHeight,
                                          fit: BoxFit.contain,
                                          errorBuilder: (_, __, ___) =>
                                              fallback,
                                        ),
                                  if (showAnyPresetPoints &&
                                      spawnConfig != null)
                                    Positioned.fill(
                                      child: IgnorePointer(
                                        child: RepaintBoundary(
                                          child: CustomPaint(
                                            painter: SpawnPointOverlayPainter(
                                              config: spawnConfig,
                                              imageBounds: imageBounds,
                                              photoScale: scale,
                                              markerScale: markerScale,
                                              showSpawns: showSpawnPoints,
                                              showCasual: showSpawnPoints &&
                                                  showCasualSpawnPoints &&
                                                  hasCasualSpawns,
                                              showHostages:
                                                  effectiveShowHostages,
                                              occupiedKeys:
                                                  spawnPartition.occupiedKeys,
                                              selectedKey: selectedSpawnKey,
                                              textDirection:
                                                  Directionality.of(context),
                                              hoveredKey: _hoveredSpawnKey,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ...markerOverlayWidgets,
                                  if (_movingSingleImpactGrenade != null) ...[
                                    if (_movingSingleImpactGrenade!.type ==
                                        GrenadeType.wallbang) ...[
                                      if (hasValidWallbangLine(
                                          _movingSingleImpactGrenade!))
                                        MapWallbangLine(
                                          grenade: _movingSingleImpactGrenade!,
                                          scale: markerScale,
                                          imageBounds: imageBounds,
                                        ),
                                    ] else ...[
                                      MapConnectionLine(
                                        grenade: _movingSingleImpactGrenade!,
                                        scale: markerScale,
                                        imageBounds: imageBounds,
                                      ),
                                      MapImpactMarker(
                                        grenade: _movingSingleImpactGrenade!,
                                        markerScale: markerScale,
                                        imageBounds: imageBounds,
                                      ),
                                    ],
                                  ],
                                  if (_isImpactMode &&
                                      _movingSingleGrenade != null)
                                    MapThrowPointMarker(
                                      grenade: _movingSingleGrenade!,
                                      markerScale: markerScale,
                                      imageBounds: imageBounds,
                                      useLegacyMarkers: _useLegacyMapMarkers,
                                    ),
                                  if (_draggingCluster != null ||
                                      _joystickCluster != null)
                                    ValueListenableBuilder<int>(
                                      valueListenable: _batchedDragVisualTick,
                                      builder: (_, __, ___) {
                                        final activeDragOffset =
                                            _draggingCluster != null
                                                ? _dragOffset
                                                : (_joystickCluster != null
                                                    ? _joystickDragOffset
                                                    : null);
                                        if (activeDragOffset == null) {
                                          return const SizedBox.shrink();
                                        }
                                        final dragPoint =
                                            resolveFiniteMapCanvasPoint(
                                          activeDragOffset.dx,
                                          activeDragOffset.dy,
                                          imageBounds,
                                        );
                                        if (dragPoint == null) {
                                          return const SizedBox.shrink();
                                        }
                                        return Positioned(
                                          left: dragPoint.dx - 14.0,
                                          top: dragPoint.dy - 14.0,
                                          child: IgnorePointer(
                                            child: Transform.scale(
                                              scale: markerScale,
                                              alignment: Alignment.center,
                                              child: Container(
                                                width: 28,
                                                height: 28,
                                                decoration: BoxDecoration(
                                                  color: Colors.cyan
                                                      .withValues(alpha: 0.6),
                                                  shape: BoxShape.circle,
                                                  border: Border.all(
                                                    color: Colors.cyan,
                                                    width: 2,
                                                  ),
                                                ),
                                                child: const Icon(
                                                  Icons.open_with,
                                                  size: 14,
                                                  color: Colors.white,
                                                ),
                                              ),
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  if (_tempTapPosition != null)
                                    Builder(
                                      builder: (_) {
                                        final tapPoint =
                                            resolveFiniteMapCanvasPoint(
                                          _tempTapPosition!.dx,
                                          _tempTapPosition!.dy,
                                          imageBounds,
                                        );
                                        if (tapPoint == null) {
                                          return const SizedBox.shrink();
                                        }
                                        return Positioned(
                                          left: tapPoint.dx - 12.0,
                                          top: tapPoint.dy - 12.0,
                                          child: IgnorePointer(
                                            child: Transform.scale(
                                              scale: markerScale,
                                              child: const Icon(
                                                Icons.add_circle,
                                                color: Colors.greenAccent,
                                                size: 24,
                                              ),
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 10,
                    left: 16,
                    right: 16,
                    child: Center(
                      child: MapTopFilterBar(
                        isMobile: isMobile,
                        useLegacyMarkers: _useLegacyMapMarkers,
                        hasHostageSpawns: hasHostageSpawns,
                        onBeforeToggleSpawns: () =>
                            _hoveredSpawnKey.value = null,
                      ),
                    ),
                  ),
                  Positioned(
                    right: 12,
                    bottom: 16,
                    child: MapCornerToolCapsules(
                      isMobile: isMobile,
                      layerCount: layers.length,
                      layerIndex: layerIndex,
                      isImpactMode: _isImpactMode,
                      hasSelectedTags: selectedTagIds.isNotEmpty,
                      onToggleImpactMode: () {
                        setState(() {
                          _clusterSelectionEpoch++;
                          _isImpactMode = !_isImpactMode;
                          _selectedClusterForImpact = null;
                          _selectedImpactTypeFilter = null;
                          _selectedImpactGroupId = null;
                          _cancelInteractiveMoveOrPick(hideSnackBar: false);
                        });
                        ScaffoldMessenger.of(context).hideCurrentSnackBar();
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                          content:
                              Text(_isImpactMode ? "已开启爆点浏览模式" : "已切换回标准模式"),
                          duration: const Duration(seconds: 2),
                          behavior: SnackBarBehavior.floating,
                        ));
                      },
                      onOpenTagFilter: () => showTagFilterSheet(
                        hostContext: context,
                        ref: ref,
                        gameMap: widget.gameMap,
                        layerId: currentLayer.id,
                      ),
                    ),
                  ),
                  if (showSpawnPoints &&
                      spawnConfig != null &&
                      _selectedClusterForImpact == null)
                    if (isMobile) ...[
                      if (constraints.maxHeight > 62)
                        Positioned(
                          right: 12,
                          top: 62,
                          bottom: math.min(
                            spawnBottomInset,
                            constraints.maxHeight - 62.0,
                          ),
                          child: MobileSpawnPointSidebar(
                            config: spawnConfig,
                            layerId: currentLayer.id,
                            isEditMode: isEditMode,
                            showCasual: showCasualSpawnPoints,
                            isExpanded: _isSpawnSidebarExpanded,
                            onExpandedChanged: (expanded) => setState(
                                () => _isSpawnSidebarExpanded = expanded),
                            onSelectSpawn: onSpawnPointTap,
                          ),
                        ),
                    ] else if (desktopSpawnMaxHeight >= 70.0)
                      Positioned(
                        right: 12,
                        top: 62,
                        child: DesktopSpawnPointCard(
                          config: spawnConfig,
                          layerId: currentLayer.id,
                          showCasual: showCasualSpawnPoints,
                          maxHeight: desktopSpawnMaxHeight,
                          isExpanded: _isSpawnSidebarExpanded,
                          selectedTab: _selectedSpawnSidebarTab,
                          hoveredSpawnKey: _hoveredSpawnKey,
                          onExpandedChanged: (expanded) => setState(
                              () => _isSpawnSidebarExpanded = expanded),
                          onTabChanged: (tab) =>
                              setState(() => _selectedSpawnSidebarTab = tab),
                          onSelectSpawn: onSpawnPointTap,
                        ),
                      ),
                  if (showFavoritesBar)
                    Positioned(
                      left: 12,
                      right: 112,
                      bottom: 16,
                      child: Align(
                        alignment: Alignment.bottomLeft,
                        child: MapFavoritesBar(
                          gameMap: widget.gameMap,
                          folderService: folderService,
                          onGrenadeTap: (g) {
                            if (!_ensureGrenadeLayerLoaded(g)) return;
                            _switchToLayerById(
                              g.layer.value?.id,
                              layerName: g.layer.value?.name,
                            );
                            _handleGrenadeTap(g, isEditing: false);
                          },
                        ),
                      ),
                    ),
                ],
              );
            }),
          ),
          SizedBox(
            width: double.infinity,
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 280),
              reverseDuration: const Duration(milliseconds: 200),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              layoutBuilder: (current, previous) => Stack(
                alignment: Alignment.bottomCenter,
                children: [
                  for (final child in previous)
                    IgnorePointer(
                      key: child.key,
                      ignoring: true,
                      child: child,
                    ),
                  if (current != null)
                    IgnorePointer(
                      key: current.key,
                      ignoring: false,
                      child: current,
                    ),
                ],
              ),
              transitionBuilder: (child, animation) => ClipRect(
                child: SizeTransition(
                  sizeFactor: animation,
                  alignment: const Alignment(-1.0, 1.0),
                  child: child,
                ),
              ),
              child: panelCluster != null
                  ? KeyedSubtree(
                      key: const ValueKey('clusterPanel'),
                      child: MapClusterListPanel(
                        cluster: panelCluster,
                        layerId: panelLayerId,
                        isEditMode: isEditMode,
                        isImpactMode: _isImpactMode,
                        useLegacyMarkers: _useLegacyMapMarkers,
                        impactClusterThreshold: _isImpactMode
                            ? _getAdaptiveClusterThreshold(
                                scale: _photoViewController.scale ?? 1.0,
                                grenadeCount: filteredGrenades.length,
                              )
                            : 0.02,
                        selectedImpactTypeFilter: activeImpactTypeFilter,
                        selectedImpactGroupId: activeImpactGroupId,
                        selectionEpoch: panelEpoch,
                        onClosePanel: _closeClusterPanel,
                        onCloseEmptyClusterPanel: _closeEmptyClusterPanel,
                        onScopedSelectImpactFilter: _selectClusterImpactFilter,
                        onSelectImpactFilter: (groupId, typeFilter) =>
                            _selectClusterImpactFilter(
                          groupId,
                          typeFilter,
                          panelCluster,
                          panelLayerId,
                          panelEpoch,
                        ),
                        onStartMoveCluster: _startMoveCluster,
                        onStartMoveImpactCluster: (targetCluster) =>
                            _startMoveImpactCluster(
                          targetCluster,
                          impactGroupId: activeImpactGroupId,
                          layerId: panelLayerId,
                        ),
                        onCreateGrenadeAtCluster: (targetCluster) =>
                            _createGrenadeAtCluster(
                          targetCluster,
                          currentLayer.id,
                          impactGroupId: activeImpactGroupId,
                          impactTypeFilter: activeImpactTypeFilter,
                        ),
                        onTapGrenade: (g) =>
                            _handleGrenadeTap(g, isEditing: isEditMode),
                        onStartMoveSingleGrenade: _startMoveSingleGrenade,
                        onStartMoveSingleGrenadeImpact:
                            _startMoveSingleGrenadeImpact,
                        onClearWallbangLine: _clearWallbangLine,
                        onOpenImpactAreaDrawing: (g) =>
                            _openImpactAreaDrawing(g, currentLayer.id),
                        onOpenGroupImpactAreaDrawing:
                            (group, grenades, setPanelState) =>
                                _openGroupImpactAreaDrawing(
                          group,
                          grenades,
                          currentLayer.id,
                          setPanelState,
                        ),
                        onDeleteGrenadesInBatch: _deleteGrenadesInBatch,
                        onParentRefresh: _refreshImpactGroupCache,
                        maxAvailableHeight: bodyConstraints.maxHeight,
                      ),
                    )
                  : showMapGrenadeListPanel
                      ? KeyedSubtree(
                          key: const ValueKey('allMapPanel'),
                          child: MapAllGrenadesPanel(
                            isar: isar,
                            entries: allMapGrenadeEntries
                                .where((e) => passesGrenadeFilter(
                                    e.grenade,
                                    selectedTypes,
                                    teamFilter,
                                    onlyFav,
                                    tagMatchedIds))
                                .toList(),
                            isEditMode: isEditMode,
                            currentLayerId: currentLayer.id,
                            isImpactMode: _isImpactMode,
                            useLegacyMarkers: _useLegacyMapMarkers,
                            panelHeightNotifier: _allMapListPanelHeightNotifier,
                            searchController: _allMapListSearchController,
                            searchQuery: _allMapListSearchQuery,
                            onSearchQueryChanged: (value) =>
                                setState(() => _allMapListSearchQuery = value),
                            onToggleCollapsed: _toggleAllMapListPanelCollapsed,
                            onResize: _resizeAllMapListPanel,
                            onSnapHeight: _snapAllMapListPanelHeight,
                            onTapGrenade: (g, layer) {
                              _switchToLayerById(layer.id,
                                  layerName: layer.name);
                              _handleGrenadeTap(g, isEditing: isEditMode);
                            },
                            onDeleteGrenade: _deleteGrenadeFromMapList,
                            maxAvailableHeight: bodyConstraints.maxHeight,
                            onTapImpactCluster: (cluster, layer) {
                              final isSameLayer = currentLayer.id == layer.id;
                              _switchToLayerById(layer.id,
                                  layerName: layer.name);
                              _showClusterBottomSheet(cluster, layer.id);
                              if (isSameLayer) {
                                _centerMapOnPoint(
                                    cluster.xRatio, cluster.yRatio);
                              } else {
                                WidgetsBinding.instance
                                    .addPostFrameCallback((_) {
                                  if (!mounted) return;
                                  _centerMapOnPoint(
                                      cluster.xRatio, cluster.yRatio);
                                });
                              }
                            },
                          ),
                        )
                      : null,
            ),
          ),
        ],
      ),
      ),
    );
  }
}
