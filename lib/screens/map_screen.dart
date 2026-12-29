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
import '../services/tag_service.dart';
import '../spawn_point_data.dart';
import '../theme/app_design_system.dart';
import '../utils/async_serial_locks.dart';
import '../utils/dialog_route_guards.dart';
import '../utils/isar_lifecycle_guards.dart';
import '../utils/map_canvas_geometry.dart';
import '../widgets/app_svg_icon.dart';
import '../widgets/grenade_tag_editor.dart';
import '../widgets/grenade_type_icon.dart';
import '../widgets/joystick_widget.dart';
import '../widgets/path_image_provider.dart';
import '../widgets/responsive_scale_box.dart';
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

part 'map/map_screen_persistence_part.dart';
part 'map/map_screen_interaction_part.dart';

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
  static final Expando<Set<Object>> _activeOwnersByContainer =
      Expando<Set<Object>>('mapScreenActiveOwners');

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
  Offset? _joystickDragOffset;

  GrenadeCluster? _joystickImpactCluster;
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
  final _deleteQueue = SerialActionQueue();
  bool _isOpeningJoystickSheet = false;
  bool _isPushingRoute = false;
  bool _isPersistingCoords = false;
  VoidCallback? _dismissActiveJoystickSheet;
  int _joystickSessionToken = 0;
  final Object _overlayMapOwner = Object();
  late final ProviderContainer _providerContainer;

  bool get _isMapRouteCurrent => mounted && context.isCurrentRoute;
  bool get _isMapRouteActive => mounted && context.isActiveRoute;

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

  void _rebuild([VoidCallback? fn]) => setState(fn ?? () {});

  @override
  void initState() {
    super.initState();
    _providerContainer = ProviderScope.containerOf(context, listen: false);
    final activeOwners =
        _activeOwnersByContainer[_providerContainer] ??= <Object>{};
    final hadOverlappingInstance = activeOwners.isNotEmpty;
    activeOwners.add(_overlayMapOwner);
    _photoViewController = PhotoViewController();
    final isar = _isar;
    _favoriteFolderService = FavoriteFolderService(isar);
    _refreshAllMapGrenadeCache(notify: false);
    _refreshImpactGroupCache(notify: false);
    _subscribeWatchChanges();
    final layers = _loadSortedLayers();
    final defaultIndex = layers.length > 1 ? 1 : 0;
    Future.microtask(() {
      if (!_isMapRouteActive || !_isar.isOpen) return;
      if (hadOverlappingInstance) {
        ref.invalidate(isEditModeProvider);
        ref.invalidate(selectedTagIdsProvider);
        ref.invalidate(teamFilterProvider);
        ref.invalidate(onlyFavoritesProvider);
        ref.invalidate(typeFilterProvider);
        ref.invalidate(showSpawnPointsProvider);
        ref.invalidate(showCasualSpawnPointsProvider);
        ref.invalidate(showHostagePointsProvider);
      }
      ref.read(selectedLayerIndexProvider.notifier).state = defaultIndex;
      _updateOverlayState(defaultIndex);
    });
    Future.microtask(_initializeSystemTagsForCurrentMap);
    Future.microtask(_pruneDeletedSelectedTagIds);
  }

  void _subscribeWatchChanges() {
    _cancelWatchSubscriptions();
    if (!_isar.isOpen) return;
    _grenadeWatchSubscription = watchLazyInRootZone(
      () => _isar.grenades.watchLazy(),
      _refreshAllMapGrenadeCache,
      isAlive: () => mounted && _isar.isOpen,
    );
    _impactGroupWatchSubscription = watchLazyInRootZone(
      () => _isar.impactGroups.watchLazy(),
      _refreshImpactGroupCache,
      isAlive: () => mounted && _isar.isOpen,
    );
  }

  void _cancelWatchSubscriptions() {
    final grenadeSub = _grenadeWatchSubscription;
    final impactGroupSub = _impactGroupWatchSubscription;
    _grenadeWatchSubscription = null;
    _impactGroupWatchSubscription = null;
    cancelSubscriptionsInRootZone([grenadeSub, impactGroupSub]);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _loadGrenadeTypePictures();
  }

  @override
  void dispose() {
    _activeOwnersByContainer[_providerContainer]?.remove(_overlayMapOwner);
    _cancelWatchSubscriptions();
    _allMapListPanelHeightNotifier.dispose();
    _allMapListSearchController.dispose();
    _batchedDragVisualTick.dispose();
    _hoveredSpawnKey.dispose();
    _photoViewController.dispose();
    for (final info in _grenadeTypePictures.values) {
      info.picture.dispose();
    }
    clearOverlayActiveMap(owner: _overlayMapOwner);
    super.dispose();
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
          ? (details) => _startClusterLongPress(
                cluster,
                details.globalPosition,
                isImpact: true,
              )
          : null,
      onLongPressMoveUpdate: isEditMode
          ? (details) => _updateClusterDragOffset(
                details.globalPosition,
                isImpact: true,
              )
          : null,
      onLongPressEnd: isEditMode
          ? (_) {
              if (_impactDragAnchorOffset != null) {
                _finishClusterDrag(isImpact: true);
              }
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
          ? (details) => _startClusterLongPress(
                cluster,
                details.globalPosition,
                isImpact: false,
              )
          : null,
      onLongPressMoveUpdate: isEditMode
          ? (details) => _updateClusterDragOffset(
                details.globalPosition,
                isImpact: false,
              )
          : null,
      onLongPressEnd: isEditMode
          ? (_) {
              if (_dragAnchorOffset != null) {
                _finishClusterDrag(isImpact: false);
              }
            }
          : null,
      onLongPressCancel: isEditMode ? _cancelActiveLongPressDrag : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<bool>(isEditModeProvider, (prev, next) {
      if (!_isMapRouteActive) return;
      if (!next &&
          (_isInteractiveMoveOrPickActive ||
              _isOpeningJoystickSheet ||
              _dismissActiveJoystickSheet != null)) {
        setState(() => _cancelInteractiveMoveOrPick(hideSnackBar: false));
      }
    });
    ref.listen<int>(selectedLayerIndexProvider, (prev, next) {
      if (!_isMapRouteActive) return;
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
      if (!_isMapRouteActive) return;
      if (ref.read(selectedTagIdsProvider).isNotEmpty) {
        _pruneDeletedSelectedTagIds();
      }
    });
    ref.listen<Set<int>>(selectedTagIdsProvider, (prev, next) {
      if (!_isMapRouteActive) return;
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
    final showUpperOnLower = ref.watch(showUpperFloorOnLowerProvider);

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
    final underlayAssetPath = resolveDualFloorUnderlayPath(
      enabled: showUpperOnLower,
      currentLayer: currentLayer,
      knownLayers: layers,
    );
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

    final textScale = context.effectiveTextScale;
    final mobileToolbarHeight = context.scaledSize(54.0, 16.0);
    final desktopToolbarHeight = context.scaledSize(kToolbarHeight, 16.0);
    final editModeBadgeHeight = context.scaledSize(34.0, 14.0);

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
        builder: (context, bodyConstraints) {
          // 矮屏或移动端各字号下为地图画布预留保底高度，避免底部面板挤压裁切悬浮控件
          final double minCanvasHeight = isMobile
              ? math.min(
                  bodyConstraints.maxHeight * 0.68,
                  layers.length > 1
                      ? (textScale > 1.2 ? 320.0 : 276.0)
                      : (textScale > 1.2 ? 256.0 : 176.0),
                )
              : math.min(
                  bodyConstraints.maxHeight * 0.60,
                  math.max(
                    layers.length > 1 ? 176.0 : 164.0,
                    bodyConstraints.maxHeight < 500.0
                        ? bodyConstraints.maxHeight * 0.50
                        : 0.0,
                  ),
                );
          final double bottomPanelMaxHeight =
              math.max(0.0, bodyConstraints.maxHeight - minCanvasHeight);
          return Column(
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
                    resetPhotoViewOnReattach(_photoViewController);
                  }
                  _activePhotoViewLayerId = currentLayer.id;
                  final viewportSize =
                      Size(constraints.maxWidth, constraints.maxHeight);
                  final spawnBottomInset = layers.length > 1 ? 184.0 : 68.0;
                  final mobileSpawnTop = context.scaledSize(104.0, 34.0);
                  final desktopSpawnMaxHeight =
                      (constraints.maxHeight - 62.0 - spawnBottomInset)
                          .clamp(0.0, 340.0);
                  return Stack(
                    children: [
                      Positioned.fill(
                        child: Listener(
                          onPointerSignal: (event) {
                            if (event is PointerScrollEvent) {
                              handlePhotoViewWheelZoom(
                                _photoViewController,
                                event,
                                viewportSize,
                              );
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
                                final Offset position =
                                    controllerValue?.position ??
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
                                List<GrenadeCluster> batchedTapClusters =
                                    const [];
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
                                    selectedImpactGroupId:
                                        _selectedImpactGroupId,
                                    validImpactGroupIds:
                                        _cachedValidImpactGroupIdsByLayer[
                                                currentLayer.id] ??
                                            const <int>{},
                                    draggingCluster: _draggingCluster,
                                    joystickCluster: _joystickCluster,
                                    draggingImpactCluster:
                                        _draggingImpactCluster,
                                    joystickImpactCluster:
                                        _joystickImpactCluster,
                                    isBatchedClusterLongPressDragActive:
                                        _isBatchedClusterLongPressDragActive,
                                    frozenThrowBatchClusters:
                                        _frozenThrowBatchClusters,
                                    frozenImpactBatchClusters:
                                        _frozenImpactBatchClusters,
                                    batchedDragVisualTick:
                                        _batchedDragVisualTick,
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
                                      enableBatchedClusterHitTest =
                                          enableHitTest;
                                      batchedClustersAreImpact =
                                          clustersAreImpact;
                                    },
                                  ),
                                  error: (_, __) => const <Widget>[],
                                  loading: () => const <Widget>[],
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
                                        _startClusterLongPress(
                                          hitCluster,
                                          d.globalPosition,
                                          isImpact: batchedClustersAreImpact,
                                          batchedClustersSnapshot:
                                              batchedClustersAreImpact
                                                  ? batchedTapClusters
                                                  : batchedPaintClusters,
                                        );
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
                                      ContainedLayerImage(
                                        path: currentLayer.assetPath,
                                        underlayPath: underlayAssetPath,
                                        width: constraints.maxWidth,
                                        height: constraints.maxHeight,
                                        fallbackColor: const Color(0xFF616161),
                                      ),
                                      if (showAnyPresetPoints &&
                                          spawnConfig != null)
                                        Positioned.fill(
                                          child: IgnorePointer(
                                            child: RepaintBoundary(
                                              child: CustomPaint(
                                                painter:
                                                    SpawnPointOverlayPainter(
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
                                                  occupiedKeys: spawnPartition
                                                      .occupiedKeys,
                                                  selectedKey: selectedSpawnKey,
                                                  textDirection:
                                                      Directionality.of(
                                                          context),
                                                  hoveredKey: _hoveredSpawnKey,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ...markerOverlayWidgets,
                                      if (_movingSingleImpactGrenade !=
                                          null) ...[
                                        if (_movingSingleImpactGrenade!.type ==
                                            GrenadeType.wallbang) ...[
                                          if (hasValidWallbangLine(
                                              _movingSingleImpactGrenade!))
                                            MapWallbangLine(
                                              grenade:
                                                  _movingSingleImpactGrenade!,
                                              scale: markerScale,
                                              imageBounds: imageBounds,
                                            ),
                                        ] else ...[
                                          MapConnectionLine(
                                            grenade:
                                                _movingSingleImpactGrenade!,
                                            scale: markerScale,
                                            imageBounds: imageBounds,
                                          ),
                                          MapImpactMarker(
                                            grenade:
                                                _movingSingleImpactGrenade!,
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
                                          useLegacyMarkers:
                                              _useLegacyMapMarkers,
                                        ),
                                      if (_draggingCluster != null ||
                                          _joystickCluster != null)
                                        ValueListenableBuilder<int>(
                                          valueListenable:
                                              _batchedDragVisualTick,
                                          builder: (_, __, ___) {
                                            final activeDragOffset =
                                                _draggingCluster != null
                                                    ? _dragOffset
                                                    : _joystickDragOffset;
                                            if (activeDragOffset == null) {
                                              return const SizedBox.shrink();
                                            }
                                            return ScaledMapCanvasPin(
                                              xRatio: activeDragOffset.dx,
                                              yRatio: activeDragOffset.dy,
                                              imageBounds: imageBounds,
                                              markerScale: markerScale,
                                              halfSize: 14.0,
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
                                            );
                                          },
                                        ),
                                      if (_tempTapPosition != null)
                                        ScaledMapCanvasPin(
                                          xRatio: _tempTapPosition!.dx,
                                          yRatio: _tempTapPosition!.dy,
                                          imageBounds: imageBounds,
                                          markerScale: markerScale,
                                          halfSize: 12.0,
                                          child: const Icon(
                                            Icons.add_circle,
                                            color: Colors.greenAccent,
                                            size: 24,
                                          ),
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
                              content: Text(
                                  _isImpactMode ? "已开启爆点浏览模式" : "已切换回标准模式"),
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
                          if (constraints.maxHeight > mobileSpawnTop)
                            Positioned(
                              right: 12,
                              top: mobileSpawnTop,
                              bottom: math.min(
                                spawnBottomInset,
                                constraints.maxHeight - mobileSpawnTop,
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
                              onTabChanged: (tab) => setState(
                                  () => _selectedSpawnSidebarTab = tab),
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
                                if (!_isar.isOpen) return;
                                final layer =
                                    loadGrenadeLayerAndMapSync(g, _isar).layer;
                                if (!_isar.isOpen) return;
                                _switchToLayerById(
                                  layer?.id,
                                  layerName: layer?.name,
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
                            onScopedSelectImpactFilter:
                                _selectClusterImpactFilter,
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
                            maxAvailableHeight: bottomPanelMaxHeight,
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
                                panelHeightNotifier:
                                    _allMapListPanelHeightNotifier,
                                searchController: _allMapListSearchController,
                                searchQuery: _allMapListSearchQuery,
                                onSearchQueryChanged: (value) => setState(
                                    () => _allMapListSearchQuery = value),
                                onToggleCollapsed: () =>
                                    _toggleAllMapListPanelCollapsed(
                                  maxAvailableHeight: bottomPanelMaxHeight,
                                ),
                                onResize: _resizeAllMapListPanel,
                                onSnapHeight: _snapAllMapListPanelHeight,
                                onTapGrenade: (g, layer) {
                                  _switchToLayerById(layer.id,
                                      layerName: layer.name);
                                  _handleGrenadeTap(g, isEditing: isEditMode);
                                },
                                onDeleteGrenade: _deleteGrenadeFromMapList,
                                maxAvailableHeight: bottomPanelMaxHeight,
                                onTapImpactCluster: (cluster, layer) {
                                  final isSameLayer =
                                      currentLayer.id == layer.id;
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
          );
        },
      ),
    );
  }
}
