import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../providers.dart';
import '../../utils/dialog_route_guards.dart';
import '../../utils/isar_lifecycle_guards.dart';
import '../../widgets/responsive_scale_box.dart';
import 'map_clustering.dart';
import 'map_impact_dialogs.dart';
import 'map_markers_and_lines.dart';
import 'map_providers.dart';

final _clusterDeleteDialogLock = RouteContextLock();

class MapClusterListPanel extends ConsumerWidget {
  final GrenadeCluster cluster;
  final int layerId;
  final bool isEditMode;
  final bool isImpactMode;
  final bool useLegacyMarkers;
  final double impactClusterThreshold;
  final int? selectedImpactTypeFilter;
  final int? selectedImpactGroupId;
  final int? selectionEpoch;
  final VoidCallback onClosePanel;
  final void Function(GrenadeCluster cluster, int layerId, int? selectionEpoch)?
      onCloseEmptyClusterPanel;
  final void Function(int? groupId, int? typeFilter) onSelectImpactFilter;
  final void Function(
    int? groupId,
    int? typeFilter,
    GrenadeCluster cluster,
    int layerId,
    int? selectionEpoch,
  )? onScopedSelectImpactFilter;
  final void Function(GrenadeCluster cluster) onStartMoveCluster;
  final void Function(GrenadeCluster cluster) onStartMoveImpactCluster;
  final void Function(GrenadeCluster cluster) onCreateGrenadeAtCluster;
  final void Function(Grenade grenade) onTapGrenade;
  final void Function(Grenade grenade) onStartMoveSingleGrenade;
  final void Function(Grenade grenade) onStartMoveSingleGrenadeImpact;
  final Future<void> Function(
    Grenade grenade,
    void Function(void Function()) setPanelState,
  ) onClearWallbangLine;
  final Future<void> Function(Grenade grenade) onOpenImpactAreaDrawing;
  final Future<void> Function(
    ImpactGroup group,
    List<Grenade> grenades,
    void Function(void Function())? setPanelState,
  ) onOpenGroupImpactAreaDrawing;
  final Future<void> Function(List<Grenade> grenades) onDeleteGrenadesInBatch;
  final VoidCallback onParentRefresh;
  final double? maxAvailableHeight;

  const MapClusterListPanel({
    super.key,
    required this.cluster,
    required this.layerId,
    required this.isEditMode,
    required this.isImpactMode,
    required this.useLegacyMarkers,
    this.impactClusterThreshold = 0.02,
    required this.selectedImpactTypeFilter,
    required this.selectedImpactGroupId,
    this.selectionEpoch,
    required this.onClosePanel,
    this.onCloseEmptyClusterPanel,
    required this.onSelectImpactFilter,
    this.onScopedSelectImpactFilter,
    required this.onStartMoveCluster,
    required this.onStartMoveImpactCluster,
    required this.onCreateGrenadeAtCluster,
    required this.onTapGrenade,
    required this.onStartMoveSingleGrenade,
    required this.onStartMoveSingleGrenadeImpact,
    required this.onClearWallbangLine,
    required this.onOpenImpactAreaDrawing,
    required this.onOpenGroupImpactAreaDrawing,
    required this.onDeleteGrenadesInBatch,
    required this.onParentRefresh,
    this.maxAvailableHeight,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final grenadesAsync = ref.watch(mapFilteredGrenadesProvider(layerId));
    return grenadesAsync.when(
      skipLoadingOnReload: true,
      data: (filteredList) {
        final latestById = {for (final g in filteredList) g.id: g};
        final grenades = cluster.grenades
            .map((g) => latestById[g.id])
            .whereType<Grenade>()
            .where((g) => !isImpactMode || hasValidImpactPoint(g))
            .toList();
        // 如果当前点位下所有道具都被筛选掉，仅关闭仍匹配该点位代际的激活面板
        if (grenades.isEmpty) {
          final targetCluster = cluster;
          final targetLayerId = layerId;
          final targetEpoch = selectionEpoch;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!context.mounted) return;
            if (onCloseEmptyClusterPanel != null) {
              onCloseEmptyClusterPanel!(
                  targetCluster, targetLayerId, targetEpoch);
            } else {
              onClosePanel();
            }
          });
          return const SizedBox.shrink();
        }
        final activeCluster = GrenadeCluster(
          xRatio: cluster.xRatio,
          yRatio: cluster.yRatio,
          grenades: grenades,
        );
        return MapClusterListPanelContent(
          grenades: grenades,
          cluster: activeCluster,
          layerId: layerId,
          isEditMode: isEditMode,
          isImpactMode: isImpactMode,
          useLegacyMarkers: useLegacyMarkers,
          isGrenadesReloading: grenadesAsync.isLoading,
          impactClusterThreshold: impactClusterThreshold,
          selectedImpactTypeFilter: selectedImpactTypeFilter,
          selectedImpactGroupId: selectedImpactGroupId,
          selectionEpoch: selectionEpoch,
          onClosePanel: onClosePanel,
          onCloseEmptyClusterPanel: onCloseEmptyClusterPanel,
          onSelectImpactFilter: onSelectImpactFilter,
          onScopedSelectImpactFilter: onScopedSelectImpactFilter,
          onStartMoveCluster: () => onStartMoveCluster(activeCluster),
          onStartMoveImpactCluster: () =>
              onStartMoveImpactCluster(activeCluster),
          onStartMoveImpactSubCluster: onStartMoveImpactCluster,
          onCreateGrenadeAtCluster: () =>
              onCreateGrenadeAtCluster(activeCluster),
          onTapGrenade: onTapGrenade,
          onStartMoveSingleGrenade: onStartMoveSingleGrenade,
          onStartMoveSingleGrenadeImpact: onStartMoveSingleGrenadeImpact,
          onClearWallbangLine: onClearWallbangLine,
          onOpenImpactAreaDrawing: onOpenImpactAreaDrawing,
          onOpenGroupImpactAreaDrawing: onOpenGroupImpactAreaDrawing,
          onDeleteGrenadesInBatch: onDeleteGrenadesInBatch,
          onParentRefresh: onParentRefresh,
          maxAvailableHeight: maxAvailableHeight,
        );
      },
      error: (_, __) => const SizedBox.shrink(),
      loading: () => const SizedBox.shrink(),
    );
  }
}

class MapClusterListPanelContent extends ConsumerStatefulWidget {
  final List<Grenade> grenades;
  final GrenadeCluster cluster;
  final int layerId;
  final bool isEditMode;
  final bool isImpactMode;
  final bool useLegacyMarkers;
  final bool isGrenadesReloading;
  final double impactClusterThreshold;
  final int? selectedImpactTypeFilter;
  final int? selectedImpactGroupId;
  final int? selectionEpoch;
  final VoidCallback onClosePanel;
  final void Function(GrenadeCluster cluster, int layerId, int? selectionEpoch)?
      onCloseEmptyClusterPanel;
  final void Function(int? groupId, int? typeFilter) onSelectImpactFilter;
  final void Function(
    int? groupId,
    int? typeFilter,
    GrenadeCluster cluster,
    int layerId,
    int? selectionEpoch,
  )? onScopedSelectImpactFilter;
  final VoidCallback onStartMoveCluster;
  final VoidCallback onStartMoveImpactCluster;
  final void Function(GrenadeCluster cluster)? onStartMoveImpactSubCluster;
  final VoidCallback onCreateGrenadeAtCluster;
  final void Function(Grenade grenade) onTapGrenade;
  final void Function(Grenade grenade) onStartMoveSingleGrenade;
  final void Function(Grenade grenade) onStartMoveSingleGrenadeImpact;
  final Future<void> Function(
    Grenade grenade,
    void Function(void Function()) setPanelState,
  ) onClearWallbangLine;
  final Future<void> Function(Grenade grenade) onOpenImpactAreaDrawing;
  final Future<void> Function(
    ImpactGroup group,
    List<Grenade> grenades,
    void Function(void Function())? setPanelState,
  ) onOpenGroupImpactAreaDrawing;
  final Future<void> Function(List<Grenade> grenades) onDeleteGrenadesInBatch;
  final VoidCallback onParentRefresh;
  final double? maxAvailableHeight;

  const MapClusterListPanelContent({
    super.key,
    required this.grenades,
    required this.cluster,
    required this.layerId,
    required this.isEditMode,
    required this.isImpactMode,
    required this.useLegacyMarkers,
    this.isGrenadesReloading = false,
    this.impactClusterThreshold = 0.02,
    required this.selectedImpactTypeFilter,
    required this.selectedImpactGroupId,
    this.selectionEpoch,
    required this.onClosePanel,
    this.onCloseEmptyClusterPanel,
    required this.onSelectImpactFilter,
    this.onScopedSelectImpactFilter,
    required this.onStartMoveCluster,
    required this.onStartMoveImpactCluster,
    this.onStartMoveImpactSubCluster,
    required this.onCreateGrenadeAtCluster,
    required this.onTapGrenade,
    required this.onStartMoveSingleGrenade,
    required this.onStartMoveSingleGrenadeImpact,
    required this.onClearWallbangLine,
    required this.onOpenImpactAreaDrawing,
    required this.onOpenGroupImpactAreaDrawing,
    required this.onDeleteGrenadesInBatch,
    required this.onParentRefresh,
    this.maxAvailableHeight,
  });

  @override
  ConsumerState<MapClusterListPanelContent> createState() =>
      _MapClusterListPanelContentState();
}

class _MapClusterListPanelContentState
    extends ConsumerState<MapClusterListPanelContent> {
  bool _isMultiSelectMode = false;
  bool _isBatchDeleting = false;
  bool _isConfirmingDeleteDialog = false;
  int _deleteActionGeneration = 0;
  final Set<int> _confirmingSwipeDeleteIds = <int>{};
  final Set<int> _pendingSwipeDeleteIds = <int>{};
  final Map<int, Object> _activeSwipeGuardTokens = <int, Object>{};
  final Set<int> _selectedIds = <int>{};

  bool get _isDeleteBusy =>
      _isBatchDeleting ||
      _isConfirmingDeleteDialog ||
      _confirmingSwipeDeleteIds.isNotEmpty ||
      _pendingSwipeDeleteIds.isNotEmpty;
  final Set<int> _dismissedIds = <int>{};
  final Map<int, int> _dismissRetryEpochs = <int, int>{};
  late final Isar _isar = ref.read(isarProvider);
  int _groupsLoadGeneration = 0;
  bool _isGroupsLoaded = false;
  List<ImpactGroup> _latestCustomGroups = const <ImpactGroup>[];
  StreamSubscription<void>? _impactGroupWatchSubscription;

  @override
  void initState() {
    super.initState();
    _startLoadGroups(resetGroups: true);
    _subscribeImpactGroupChanges();
  }

  void _subscribeImpactGroupChanges() {
    _cancelImpactGroupWatchSubscription();
    if (!_isar.isOpen) return;
    _impactGroupWatchSubscription = watchLazyInRootZone(
      () => _isar.impactGroups.watchLazy(),
      () => setState(_reloadGroups),
      isAlive: () => mounted && _isar.isOpen,
    );
  }

  void _cancelImpactGroupWatchSubscription() {
    final sub = _impactGroupWatchSubscription;
    _impactGroupWatchSubscription = null;
    cancelSubscriptionsInRootZone([sub]);
  }

  @override
  void dispose() {
    _confirmingSwipeDeleteIds.clear();
    _cancelImpactGroupWatchSubscription();
    super.dispose();
  }

  void _exitMultiSelectMode() {
    _isMultiSelectMode = false;
    _selectedIds.clear();
  }

  void _resetDeleteTrackingState() {
    _deleteActionGeneration++;
    _exitMultiSelectMode();
    _isBatchDeleting = false;
    _confirmingSwipeDeleteIds.clear();
    _pendingSwipeDeleteIds.clear();
  }

  @override
  void didUpdateWidget(covariant MapClusterListPanelContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.layerId != widget.layerId ||
        !isSameCluster(oldWidget.cluster, widget.cluster)) {
      _resetDeleteTrackingState();
      _dismissedIds.clear();
      _dismissRetryEpochs.clear();
      _startLoadGroups(resetGroups: true);
    } else {
      final validIds = widget.grenades.map((g) => g.id).toSet();
      _confirmingSwipeDeleteIds.retainWhere(validIds.contains);
      _dismissedIds.retainWhere(validIds.contains);
      _dismissRetryEpochs.removeWhere((id, _) => !validIds.contains(id));
      if (!widget.isEditMode) {
        _exitMultiSelectMode();
        _confirmingSwipeDeleteIds.clear();
      } else if (!_isDeleteBusy &&
          (oldWidget.selectedImpactGroupId != widget.selectedImpactGroupId ||
              oldWidget.selectedImpactTypeFilter !=
                  widget.selectedImpactTypeFilter ||
              oldWidget.isImpactMode != widget.isImpactMode)) {
        _exitMultiSelectMode();
      } else {
        _selectedIds.removeWhere((id) => !validIds.contains(id));
      }
      if (oldWidget.cluster.xRatio != widget.cluster.xRatio ||
          oldWidget.cluster.yRatio != widget.cluster.yRatio ||
          oldWidget.impactClusterThreshold != widget.impactClusterThreshold ||
          _hasClusterMemberIdsChanged(oldWidget.cluster, widget.cluster)) {
        _reloadGroups();
      }
    }
  }

  bool _hasClusterMemberIdsChanged(GrenadeCluster a, GrenadeCluster b) {
    final aIds = a.grenades.map((g) => g.id).toSet();
    final bIds = b.grenades.map((g) => g.id).toSet();
    return a.grenades.length != b.grenades.length ||
        aIds.length != bIds.length ||
        !aIds.containsAll(bIds);
  }

  List<Grenade> get _activeGrenades => _dismissedIds.isEmpty
      ? widget.grenades
      : widget.grenades
          .where((g) => !_dismissedIds.contains(g.id))
          .toList(growable: false);

  List<Grenade> _computeDisplayGrenades(Set<int> validGroupIds) {
    final activeGrenades = _activeGrenades;
    if (widget.selectedImpactGroupId != null) {
      if (widget.selectedImpactGroupId == -1) {
        return activeGrenades
            .where((g) => isGrenadeUnassignedToGroup(g, validGroupIds))
            .toList();
      }
      return activeGrenades
          .where((g) => g.impactGroupId == widget.selectedImpactGroupId)
          .toList();
    }
    if (widget.selectedImpactTypeFilter != null) {
      return activeGrenades
          .where((g) => g.type == widget.selectedImpactTypeFilter)
          .toList();
    }
    return activeGrenades;
  }

  Set<int> _computeVisibleSelectedIds(List<Grenade> displayGrenades) {
    final visibleIds = displayGrenades.map((g) => g.id).toSet();
    return _selectedIds.where(visibleIds.contains).toSet();
  }

  void _reloadGroups() => _startLoadGroups(resetGroups: false);

  void _startLoadGroups({required bool resetGroups}) {
    final generation = ++_groupsLoadGeneration;
    _isGroupsLoaded = false;
    if (resetGroups) {
      _latestCustomGroups = const <ImpactGroup>[];
    }
    final isar = _isar;
    if (!isar.isOpen) {
      _isGroupsLoaded = true;
      _latestCustomGroups = const <ImpactGroup>[];
      return;
    }
    loadImpactGroups(
      isar,
      widget.cluster,
      widget.layerId,
      threshold: widget.impactClusterThreshold,
    ).then(
      (groups) {
        if (!mounted || generation != _groupsLoadGeneration) return;
        setState(() {
          _isGroupsLoaded = true;
          _latestCustomGroups = groups;
        });
      },
      onError: (_, __) {
        if (!mounted || generation != _groupsLoadGeneration) return;
        setState(() {
          _isGroupsLoaded = true;
          if (resetGroups) {
            _latestCustomGroups = const <ImpactGroup>[];
          }
        });
      },
    );
  }

  void _updatePanelState(VoidCallback fn) {
    if (!mounted) return;
    setState(fn);
  }

  void _emitSelectImpactFilter(
    int? groupId,
    int? typeFilter, {
    GrenadeCluster? cluster,
    int? layerId,
    int? selectionEpoch,
  }) {
    final scoped = widget.onScopedSelectImpactFilter;
    if (scoped != null) {
      scoped(
        groupId,
        typeFilter,
        cluster ?? widget.cluster,
        layerId ?? widget.layerId,
        selectionEpoch ?? widget.selectionEpoch,
      );
      return;
    }
    widget.onSelectImpactFilter(groupId, typeFilter);
  }

  void _closeEmptyClusterPanel(
    GrenadeCluster originCluster,
    int originLayerId,
  ) {
    if (widget.onCloseEmptyClusterPanel != null) {
      widget.onCloseEmptyClusterPanel!(
        originCluster,
        originLayerId,
        widget.selectionEpoch,
      );
    } else {
      widget.onClosePanel();
    }
  }

  Widget _compactActionButton({
    required IconData icon,
    required Color color,
    required VoidCallback? onPressed,
    String? tooltip,
  }) =>
      buildCompactMapActionButton(
        icon: icon,
        color: color,
        onPressed: onPressed,
        tooltip: tooltip,
      );

  Future<bool?> _confirmClusterDelete({
    required String title,
    required String content,
    required bool Function() canShow,
  }) =>
      _clusterDeleteDialogLock.run<bool?>(
        context,
        () async {
          if (!mounted || !canShow()) return false;
          _updatePanelState(() => _isConfirmingDeleteDialog = true);
          try {
            return await showMapDeleteConfirmDialog(
              context,
              title: title,
              content: content,
            );
          } finally {
            if (mounted) {
              _updatePanelState(() => _isConfirmingDeleteDialog = false);
            }
          }
        },
      );

  Map<int, List<Grenade>> _getTypeGroups() {
    final groups = <int, List<Grenade>>{};
    for (final g in _activeGrenades) {
      groups.putIfAbsent(g.type, () => []).add(g);
    }
    return groups;
  }

  @override
  Widget build(BuildContext context) {
    final isar = _isar;
    final mediaSize = MediaQuery.sizeOf(context);
    final mediaPadding = MediaQuery.paddingOf(context);
    final fallbackBodyHeight = math.max(
      0.0,
      mediaSize.height - mediaPadding.vertical - kToolbarHeight,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final boundedHeight = constraints.maxHeight.isFinite
            ? constraints.maxHeight
            : (widget.maxAvailableHeight ?? fallbackBodyHeight);
        final maxAllowedHeight = widget.maxAvailableHeight != null
            ? math.min(boundedHeight, widget.maxAvailableHeight!)
            : boundedHeight;
        final panelHeight = math.max(0.0, math.min(220.0, maxAllowedHeight));
        if (panelHeight < 20.0) {
          return const SizedBox.shrink();
        }

        return Container(
          height: panelHeight,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.3),
                blurRadius: 10,
                offset: const Offset(0, -2),
              ),
            ],
          ),
          child: Material(
            type: MaterialType.transparency,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
            clipBehavior: Clip.antiAlias,
            child: Builder(
              builder: (context) {
                final isDone = _isGroupsLoaded && !widget.isGrenadesReloading;
                final customGroups = _latestCustomGroups;
                final validGroupIds = customGroups.map((g) => g.id).toSet();
                final activeGrenades = _activeGrenades;
                final displayGrenades = _computeDisplayGrenades(validGroupIds);
                final visibleSelectedIds =
                    _computeVisibleSelectedIds(displayGrenades);
                final unassignedGrenades = activeGrenades
                    .where((g) => isGrenadeUnassignedToGroup(g, validGroupIds))
                    .toList();
                final isSubView = widget.selectedImpactGroupId != null ||
                    widget.selectedImpactTypeFilter != null;
                final hasMissingSelectedGroup = isDone &&
                    widget.selectedImpactGroupId != null &&
                    widget.selectedImpactGroupId != -1 &&
                    !validGroupIds.contains(widget.selectedImpactGroupId);
                final hasEmptyBrowseSubView = isDone &&
                    !widget.isEditMode &&
                    isSubView &&
                    displayGrenades.isEmpty &&
                    activeGrenades.isNotEmpty;
                void scheduleForCurrentCluster(
                  void Function(
                    GrenadeCluster targetCluster,
                    int targetLayerId,
                    int? targetEpoch,
                  ) action,
                ) {
                  final targetCluster = widget.cluster;
                  final targetLayerId = widget.layerId;
                  final targetEpoch = widget.selectionEpoch;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (!mounted ||
                        widget.selectionEpoch != targetEpoch ||
                        widget.layerId != targetLayerId ||
                        !isSameCluster(widget.cluster, targetCluster)) {
                      return;
                    }
                    action(targetCluster, targetLayerId, targetEpoch);
                  });
                }

                if (hasMissingSelectedGroup || hasEmptyBrowseSubView) {
                  scheduleForCurrentCluster(
                    (targetCluster, targetLayerId, targetEpoch) {
                      if (widget.selectedImpactGroupId != null ||
                          widget.selectedImpactTypeFilter != null) {
                        _resetDeleteTrackingState();
                        _emitSelectImpactFilter(
                          null,
                          null,
                          cluster: targetCluster,
                          layerId: targetLayerId,
                          selectionEpoch: targetEpoch,
                        );
                      }
                    },
                  );
                }
                // 浏览模式下只有一个分组且无未分类道具时自动选中该分组
                final isSingleGroupAutoSelected = isDone &&
                    !widget.isEditMode &&
                    widget.isImpactMode &&
                    customGroups.length == 1 &&
                    unassignedGrenades.isEmpty &&
                    activeGrenades.isNotEmpty;
                if (isSingleGroupAutoSelected &&
                    widget.selectedImpactGroupId == null &&
                    widget.selectedImpactTypeFilter == null) {
                  scheduleForCurrentCluster(
                    (targetCluster, targetLayerId, targetEpoch) {
                      if (widget.selectedImpactGroupId == null &&
                          widget.selectedImpactTypeFilter == null) {
                        _emitSelectImpactFilter(
                          customGroups.first.id,
                          customGroups.first.type,
                          cluster: targetCluster,
                          layerId: targetLayerId,
                          selectionEpoch: targetEpoch,
                        );
                      }
                    },
                  );
                }
                final hideBackArrow = isSingleGroupAutoSelected &&
                    widget.selectedImpactGroupId == customGroups.first.id;
                final showTypeSelector = widget.isImpactMode &&
                    !isSubView &&
                    (activeGrenades.length > 1 || customGroups.isNotEmpty);
                final selectedGroup = widget.selectedImpactGroupId == null
                    ? null
                    : customGroups
                        .where((g) => g.id == widget.selectedImpactGroupId)
                        .firstOrNull;
                final String headerTitle;
                if (showTypeSelector) {
                  headerTitle = "该爆点共 ${activeGrenades.length} 个道具";
                } else if (widget.selectedImpactGroupId != null) {
                  final groupLabel = widget.selectedImpactGroupId == -1
                      ? "未分类"
                      : (selectedGroup?.name ?? "未知分组");
                  headerTitle = "$groupLabel (${displayGrenades.length})";
                } else if (widget.selectedImpactTypeFilter != null) {
                  headerTitle =
                      "${mapTypeName(widget.selectedImpactTypeFilter!)} (${displayGrenades.length})";
                } else if (widget.isImpactMode && activeGrenades.length == 1) {
                  headerTitle = activeGrenades.first.description ?? "未命名爆点";
                } else {
                  headerTitle = "该点位共 ${activeGrenades.length} 个道具";
                }
                final compactRenameButtonStyle = IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: const Size(24, 32),
                );
                final headerWidget = Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Row(
                    children: [
                      if ((widget.selectedImpactTypeFilter != null ||
                              widget.selectedImpactGroupId != null) &&
                          widget.isImpactMode &&
                          !hideBackArrow)
                        _compactActionButton(
                          onPressed: _isDeleteBusy
                              ? null
                              : () {
                                  _emitSelectImpactFilter(null, null);
                                  _updatePanelState(_exitMultiSelectMode);
                                },
                          icon: Icons.arrow_back,
                          color: Colors.grey,
                        ),
                      if (_isMultiSelectMode)
                        Expanded(
                          child: Text(
                            "已选择 ${visibleSelectedIds.length} 个",
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.bold,
                              color:
                                  Theme.of(context).textTheme.bodyLarge?.color,
                            ),
                          ),
                        )
                      else
                        Expanded(
                          child: Row(
                            children: [
                              Flexible(
                                child: Text(
                                  headerTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.bold,
                                    color: Theme.of(context)
                                        .textTheme
                                        .bodyLarge
                                        ?.color,
                                  ),
                                ),
                              ),
                              if (widget.isEditMode &&
                                  !showTypeSelector &&
                                  ((widget.selectedImpactGroupId != null &&
                                          widget.selectedImpactGroupId != -1) ||
                                      (widget.selectedImpactGroupId == null &&
                                          widget.selectedImpactTypeFilter ==
                                              null &&
                                          widget.isImpactMode &&
                                          activeGrenades.length == 1)))
                                IconButton(
                                  icon: const Icon(Icons.edit, size: 16),
                                  padding: const EdgeInsets.only(left: 4),
                                  visualDensity: VisualDensity.compact,
                                  style: compactRenameButtonStyle,
                                  constraints: const BoxConstraints(),
                                  tooltip: "重命名",
                                  color: Colors.grey,
                                  onPressed: () {
                                    showRenameImpactPointDialog(
                                      context: context,
                                      isar: isar,
                                      group: selectedGroup,
                                      grenade: activeGrenades.length == 1 &&
                                              selectedGroup == null
                                          ? activeGrenades.first
                                          : null,
                                      onSuccess: () {
                                        _updatePanelState(_reloadGroups);
                                        widget.onParentRefresh();
                                      },
                                    );
                                  },
                                ),
                            ],
                          ),
                        ),
                      if (widget.isEditMode &&
                          !showTypeSelector &&
                          _isMultiSelectMode) ...[
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerRight,
                            child: TextButton.icon(
                              onPressed: (_isDeleteBusy ||
                                      visibleSelectedIds.isEmpty)
                                  ? null
                                  : () async {
                                      if (_isDeleteBusy) return;
                                      final deleteGeneration =
                                          _deleteActionGeneration;
                                      final originLayerId = widget.layerId;
                                      final originCluster = widget.cluster;
                                      final originGroupId =
                                          widget.selectedImpactGroupId;
                                      final originTypeFilter =
                                          widget.selectedImpactTypeFilter;
                                      final originIsImpactMode =
                                          widget.isImpactMode;
                                      final confirm =
                                          await _confirmClusterDelete(
                                        title: "批量删除",
                                        content:
                                            "确定要删除选中的 ${visibleSelectedIds.length} 个道具吗？",
                                        canShow: () => !_isDeleteBusy,
                                      );
                                      if (confirm != true) return;
                                      if (!mounted ||
                                          _isDeleteBusy ||
                                          deleteGeneration !=
                                              _deleteActionGeneration ||
                                          widget.layerId != originLayerId ||
                                          !isSameCluster(
                                              widget.cluster, originCluster) ||
                                          widget.selectedImpactGroupId !=
                                              originGroupId ||
                                          widget.selectedImpactTypeFilter !=
                                              originTypeFilter ||
                                          widget.isImpactMode !=
                                              originIsImpactMode) {
                                        return;
                                      }
                                      // 弹窗返回后按最新子视图列表重算有效待删项，防止并发刷新越界删库
                                      final latestValidGroupIds =
                                          _latestCustomGroups
                                              .map((g) => g.id)
                                              .toSet();
                                      final latestDisplayGrenades =
                                          _computeDisplayGrenades(
                                              latestValidGroupIds);
                                      final selectedSet =
                                          _computeVisibleSelectedIds(
                                              latestDisplayGrenades);
                                      final toDelete = latestDisplayGrenades
                                          .where(
                                              (g) => selectedSet.contains(g.id))
                                          .toList();
                                      if (toDelete.isEmpty) {
                                        _updatePanelState(_exitMultiSelectMode);
                                        return;
                                      }
                                      final toDeleteIds =
                                          toDelete.map((g) => g.id).toSet();
                                      _updatePanelState(
                                          () => _isBatchDeleting = true);
                                      try {
                                        await widget
                                            .onDeleteGrenadesInBatch(toDelete);
                                        if (mounted &&
                                            deleteGeneration ==
                                                _deleteActionGeneration &&
                                            widget.layerId == originLayerId &&
                                            isSameCluster(widget.cluster,
                                                originCluster)) {
                                          final remainingGrenades =
                                              _activeGrenades;
                                          if (remainingGrenades.isEmpty ||
                                              remainingGrenades.every((g) =>
                                                  toDeleteIds.contains(g.id))) {
                                            _closeEmptyClusterPanel(
                                                originCluster, originLayerId);
                                          } else {
                                            _updatePanelState(
                                              _exitMultiSelectMode,
                                            );
                                          }
                                        }
                                      } catch (e) {
                                        if (mounted) {
                                          ScaffoldMessenger.maybeOf(
                                                  this.context)
                                              ?.showSnackBar(
                                            SnackBar(
                                              content: Text('批量删除失败: $e'),
                                              backgroundColor: Colors.red,
                                            ),
                                          );
                                        }
                                      } finally {
                                        if (mounted &&
                                            deleteGeneration ==
                                                _deleteActionGeneration) {
                                          _updatePanelState(
                                              () => _isBatchDeleting = false);
                                        }
                                      }
                                    },
                              icon: const Icon(Icons.delete, size: 16),
                              label: Text("删除(${visibleSelectedIds.length})"),
                              style: TextButton.styleFrom(
                                foregroundColor: Colors.red,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                minimumSize: const Size(0, 32),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                            ),
                          ),
                        ),
                        _compactActionButton(
                          onPressed: _isDeleteBusy
                              ? null
                              : () => _updatePanelState(_exitMultiSelectMode),
                          icon: Icons.close,
                          color: Colors.grey,
                        ),
                      ] else if (widget.isEditMode && !showTypeSelector)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _compactActionButton(
                              onPressed: _isDeleteBusy
                                  ? null
                                  : () => _updatePanelState(
                                      () => _isMultiSelectMode = true),
                              icon: Icons.delete_outline,
                              color: Colors.red,
                              tooltip: "批量删除",
                            ),
                            if (!widget.isImpactMode)
                              _compactActionButton(
                                onPressed: _isDeleteBusy
                                    ? null
                                    : () {
                                        widget.onClosePanel();
                                        widget.onStartMoveCluster();
                                      },
                                icon: Icons.open_with,
                                color: Colors.cyan,
                                tooltip: "移动整体",
                              ),
                            if (widget.isImpactMode &&
                                !(isSubView && displayGrenades.isEmpty))
                              _compactActionButton(
                                onPressed: _isDeleteBusy
                                    ? null
                                    : () {
                                        if (isSubView &&
                                            displayGrenades.isEmpty) {
                                          return;
                                        }
                                        widget.onClosePanel();
                                        final isSubset = isSubView &&
                                            displayGrenades.length <
                                                activeGrenades.length;
                                        if (isSubset &&
                                            widget.onStartMoveImpactSubCluster !=
                                                null) {
                                          widget.onStartMoveImpactSubCluster!(
                                            GrenadeCluster(
                                              xRatio: widget.cluster.xRatio,
                                              yRatio: widget.cluster.yRatio,
                                              grenades: displayGrenades,
                                            ),
                                          );
                                        } else {
                                          widget.onStartMoveImpactCluster();
                                        }
                                      },
                                icon: Icons.gps_fixed,
                                color: Colors.purpleAccent,
                                tooltip: "移动爆点",
                              ),
                            _compactActionButton(
                              onPressed: _isDeleteBusy
                                  ? null
                                  : () {
                                      // 先触发创建以捕获当前子视图的分组与类型，再关闭面板
                                      widget.onCreateGrenadeAtCluster();
                                      widget.onClosePanel();
                                    },
                              icon: Icons.add_circle,
                              color: Colors.orange,
                              tooltip: "添加道具",
                            ),
                          ],
                        ),
                      if (showTypeSelector && widget.isEditMode)
                        _compactActionButton(
                          onPressed: () => showAddImpactGroupDialog(
                            context: context,
                            isar: isar,
                            cluster: widget.cluster,
                            layerId: widget.layerId,
                            setPanelState: _updatePanelState,
                            onCreated: () {
                              _updatePanelState(_reloadGroups);
                              widget.onParentRefresh();
                            },
                          ),
                          icon: Icons.add_circle,
                          color: Colors.purpleAccent,
                          tooltip: "添加爆点分组",
                        ),
                      _compactActionButton(
                        onPressed: _isDeleteBusy ? null : widget.onClosePanel,
                        icon: Icons.close,
                        color: Colors.grey,
                      ),
                    ],
                  ),
                );
                if (panelHeight < context.scaledSize(52.0, 20.0)) {
                  return SingleChildScrollView(
                    physics: const NeverScrollableScrollPhysics(),
                    child: headerWidget,
                  );
                }

                return Column(
                  children: [
                    headerWidget,
                    Divider(color: Theme.of(context).dividerColor, height: 1),
                    Expanded(
                      child: showTypeSelector
                          ? MapImpactTypeSelector(
                              typeGroups: _getTypeGroups(),
                              cluster: widget.cluster,
                              layerId: widget.layerId,
                              isEditMode: widget.isEditMode,
                              useLegacyMarkers: widget.useLegacyMarkers,
                              customGroups: customGroups,
                              setPanelState: _updatePanelState,
                              onSelectImpactFilter: (groupId, typeFilter) =>
                                  _emitSelectImpactFilter(groupId, typeFilter),
                              onOpenGroupImpactAreaDrawing:
                                  widget.onOpenGroupImpactAreaDrawing,
                              onParentRefresh: () {
                                _updatePanelState(_reloadGroups);
                                widget.onParentRefresh();
                              },
                            )
                          : displayGrenades.isEmpty
                              ? Center(
                                  child: SingleChildScrollView(
                                    child: Padding(
                                      padding: const EdgeInsets.all(24),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            Icons.inbox_outlined,
                                            size: 36,
                                            color: Colors.grey
                                                .withValues(alpha: 0.6),
                                          ),
                                          const SizedBox(height: 8),
                                          Text(
                                            widget.selectedImpactGroupId !=
                                                        null &&
                                                    widget.selectedImpactGroupId !=
                                                        -1
                                                ? '该分组暂无道具，点击右上角 + 可直接添加'
                                                : '暂无符合条件的道具',
                                            style: TextStyle(
                                              color: Theme.of(context)
                                                  .textTheme
                                                  .bodySmall
                                                  ?.color,
                                              fontSize: 12,
                                            ),
                                            textAlign: TextAlign.center,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                )
                              : ListView.builder(
                                  padding: EdgeInsets.zero,
                                  itemCount: displayGrenades.length,
                                  itemBuilder: (_, index) {
                                    final g = displayGrenades[index];
                                    final typeColor = mapGroupTypeColor(g.type);
                                    final isSelected =
                                        _selectedIds.contains(g.id);
                                    final hasWallbangLine =
                                        hasValidWallbangLine(g);
                                    final canClearWallbang = hasWallbangLine ||
                                        (g.type == GrenadeType.wallbang &&
                                            ((g.impactAreaStrokes != null &&
                                                    g.impactAreaStrokes!
                                                        .isNotEmpty) ||
                                                (g.impactXRatio != null &&
                                                    g.impactYRatio != null)));

                                    Widget listItem = ListTile(
                                      dense: true,
                                      visualDensity: VisualDensity.compact,
                                      leading: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (_isMultiSelectMode)
                                            Checkbox(
                                              value: isSelected,
                                              onChanged: _isDeleteBusy
                                                  ? null
                                                  : (val) {
                                                      _updatePanelState(() {
                                                        if (val == true) {
                                                          _selectedIds
                                                              .add(g.id);
                                                        } else {
                                                          _selectedIds
                                                              .remove(g.id);
                                                        }
                                                      });
                                                    },
                                              activeColor: Colors.red,
                                              visualDensity:
                                                  VisualDensity.compact,
                                            ),
                                          MapGrenadeTypeBadge(
                                            type: g.type,
                                            color: typeColor,
                                            size: 26,
                                            iconSize: widget.useLegacyMarkers
                                                ? 15
                                                : 16.5,
                                            backgroundColor: Colors.black54,
                                          ),
                                        ],
                                      ),
                                      title: Text(
                                        g.title,
                                        style: TextStyle(
                                          color: Theme.of(context)
                                              .textTheme
                                              .bodyLarge
                                              ?.color,
                                          fontWeight: FontWeight.w500,
                                          fontSize: 12,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      subtitle: Text(
                                        "${mapTypeName(g.type)} • ${mapTeamName(g.team)}",
                                        style: TextStyle(
                                          color: Theme.of(context)
                                              .textTheme
                                              .bodySmall
                                              ?.color,
                                          fontSize: 10,
                                        ),
                                      ),
                                      trailing: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (g.isFavorite)
                                            const Icon(Icons.star,
                                                color: Colors.amber, size: 12),
                                          if (g.isNewImport)
                                            Container(
                                              margin: const EdgeInsets.only(
                                                  left: 2),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                      horizontal: 2,
                                                      vertical: 1),
                                              decoration: BoxDecoration(
                                                color: Colors.red,
                                                borderRadius:
                                                    BorderRadius.circular(3),
                                              ),
                                              child: const Text(
                                                "NEW",
                                                style: TextStyle(
                                                    fontSize: 6,
                                                    color: Colors.white),
                                              ),
                                            ),
                                          if (widget.isEditMode &&
                                              !_isMultiSelectMode)
                                            Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                if (g.type ==
                                                    GrenadeType.wallbang) ...[
                                                  _compactActionButton(
                                                    onPressed: _isDeleteBusy
                                                        ? null
                                                        : () {
                                                            widget
                                                                .onClosePanel();
                                                            widget
                                                                .onStartMoveSingleGrenadeImpact(
                                                                    g);
                                                          },
                                                    icon: Icons
                                                        .north_east_rounded,
                                                    color: Colors.cyanAccent,
                                                    tooltip: hasWallbangLine
                                                        ? '修改穿线'
                                                        : '设置穿线',
                                                  ),
                                                  if (canClearWallbang)
                                                    _compactActionButton(
                                                      onPressed: _isDeleteBusy
                                                          ? null
                                                          : () => widget
                                                                  .onClearWallbangLine(
                                                                g,
                                                                _updatePanelState,
                                                              ),
                                                      icon: Icons
                                                          .link_off_rounded,
                                                      color: Colors.redAccent,
                                                      tooltip: '清除穿线',
                                                    ),
                                                ] else
                                                  _compactActionButton(
                                                    onPressed: _isDeleteBusy
                                                        ? null
                                                        : () {
                                                            widget
                                                                .onClosePanel();
                                                            widget
                                                                .onStartMoveSingleGrenadeImpact(
                                                                    g);
                                                          },
                                                    icon: Icons.gps_fixed,
                                                    color: Colors.purpleAccent,
                                                    tooltip: "设置/移动爆点",
                                                  ),
                                                if (widget.isImpactMode &&
                                                    (g.type ==
                                                            GrenadeType.smoke ||
                                                        g.type ==
                                                            GrenadeType
                                                                .molotov))
                                                  _compactActionButton(
                                                    onPressed: _isDeleteBusy
                                                        ? null
                                                        : () {
                                                            widget
                                                                .onClosePanel();
                                                            widget
                                                                .onOpenImpactAreaDrawing(
                                                                    g);
                                                          },
                                                    icon: Icons.brush,
                                                    color: Colors.amber,
                                                    tooltip: "绘制爆点区域",
                                                  ),
                                                if (!widget.isImpactMode)
                                                  _compactActionButton(
                                                    onPressed: _isDeleteBusy
                                                        ? null
                                                        : () {
                                                            widget
                                                                .onClosePanel();
                                                            widget
                                                                .onStartMoveSingleGrenade(
                                                                    g);
                                                          },
                                                    icon: Icons.open_with,
                                                    color: Colors.cyan,
                                                    tooltip: "移动投掷点",
                                                  ),
                                              ],
                                            ),
                                          if (!_isMultiSelectMode)
                                            const Icon(Icons.chevron_right,
                                                color: Colors.grey, size: 16),
                                        ],
                                      ),
                                      onTap: _isMultiSelectMode
                                          ? (_isDeleteBusy
                                              ? null
                                              : () {
                                                  _updatePanelState(() {
                                                    if (isSelected) {
                                                      _selectedIds.remove(g.id);
                                                    } else {
                                                      _selectedIds.add(g.id);
                                                    }
                                                  });
                                                })
                                          : (_isDeleteBusy
                                              ? null
                                              : () {
                                                  widget.onClosePanel();
                                                  widget.onTapGrenade(g);
                                                }),
                                    );

                                    if (widget.isEditMode &&
                                        !_isMultiSelectMode) {
                                      final retryEpoch =
                                          _dismissRetryEpochs[g.id] ?? 0;
                                      return _SwipeDismissLifecycleGuard(
                                        key: ValueKey(
                                          'swipe_guard_${g.id}_$retryEpoch',
                                        ),
                                        onMount: (token) {
                                          _activeSwipeGuardTokens[g.id] = token;
                                        },
                                        onDispose: (token) {
                                          if (identical(
                                            _activeSwipeGuardTokens[g.id],
                                            token,
                                          )) {
                                            _activeSwipeGuardTokens
                                                .remove(g.id);
                                          } else {
                                            return;
                                          }
                                          if (!_confirmingSwipeDeleteIds
                                              .remove(g.id)) {
                                            return;
                                          }
                                          if (mounted) {
                                            WidgetsBinding.instance
                                                .addPostFrameCallback((_) {
                                              if (mounted) setState(() {});
                                            });
                                          }
                                        },
                                        child: Dismissible(
                                          key: ValueKey(
                                            'grenade_${g.id}_$retryEpoch',
                                          ),
                                          direction: _isBatchDeleting
                                              ? DismissDirection.none
                                              : DismissDirection.endToStart,
                                          background: Container(
                                            alignment: Alignment.centerRight,
                                            padding: const EdgeInsets.only(
                                                right: 16),
                                            color: Colors.red,
                                            child: const Icon(Icons.delete,
                                                color: Colors.white),
                                          ),
                                          confirmDismiss: (_) async {
                                            if (_isBatchDeleting ||
                                                _isConfirmingDeleteDialog) {
                                              return false;
                                            }
                                            final guardToken =
                                                _activeSwipeGuardTokens[g.id];
                                            if (guardToken == null) {
                                              return false;
                                            }
                                            final originGeneration =
                                                _deleteActionGeneration;
                                            final originLayerId =
                                                widget.layerId;
                                            final originCluster =
                                                widget.cluster;
                                            final confirmed =
                                                await _confirmClusterDelete(
                                              title: "删除道具",
                                              content:
                                                  "确定要删除 \"${g.title}\" 吗？",
                                              canShow: () =>
                                                  !_isBatchDeleting &&
                                                  !_isConfirmingDeleteDialog &&
                                                  !_isMultiSelectMode,
                                            );
                                            if (confirmed != true) return false;
                                            if (!mounted ||
                                                !widget.isEditMode ||
                                                _isMultiSelectMode ||
                                                _isBatchDeleting ||
                                                _isConfirmingDeleteDialog ||
                                                !identical(
                                                  _activeSwipeGuardTokens[g.id],
                                                  guardToken,
                                                ) ||
                                                originGeneration !=
                                                    _deleteActionGeneration ||
                                                widget.layerId !=
                                                    originLayerId ||
                                                !isSameCluster(widget.cluster,
                                                    originCluster)) {
                                              return false;
                                            }
                                            _updatePanelState(() {
                                              _confirmingSwipeDeleteIds
                                                  .add(g.id);
                                            });
                                            return true;
                                          },
                                          onDismissed: (_) async {
                                            final originLayerId =
                                                widget.layerId;
                                            final originCluster =
                                                widget.cluster;
                                            final deleteGeneration =
                                                _deleteActionGeneration;
                                            // 同步剔除已滑出条目并登记在途滑删锁，避免并发触发多选批删
                                            _updatePanelState(() {
                                              _confirmingSwipeDeleteIds
                                                  .remove(g.id);
                                              _dismissedIds.add(g.id);
                                              _selectedIds.remove(g.id);
                                              _pendingSwipeDeleteIds.add(g.id);
                                            });
                                            try {
                                              await widget
                                                  .onDeleteGrenadesInBatch([g]);
                                              if (mounted &&
                                                  deleteGeneration ==
                                                      _deleteActionGeneration &&
                                                  widget.layerId ==
                                                      originLayerId &&
                                                  isSameCluster(
                                                    widget.cluster,
                                                    originCluster,
                                                  ) &&
                                                  _activeGrenades.isEmpty) {
                                                _closeEmptyClusterPanel(
                                                    originCluster,
                                                    originLayerId);
                                              }
                                            } catch (e) {
                                              if (!mounted) return;
                                              _updatePanelState(() {
                                                // 递增重试代际重建 Dismissible，防止恢复展示时触发状态断言
                                                _dismissRetryEpochs[g.id] =
                                                    (_dismissRetryEpochs[
                                                                g.id] ??
                                                            0) +
                                                        1;
                                                _dismissedIds.remove(g.id);
                                              });
                                              ScaffoldMessenger.maybeOf(
                                                      this.context)
                                                  ?.showSnackBar(
                                                SnackBar(
                                                  content: Text('删除失败: $e'),
                                                  backgroundColor: Colors.red,
                                                ),
                                              );
                                            } finally {
                                              if (mounted) {
                                                _updatePanelState(() =>
                                                    _pendingSwipeDeleteIds
                                                        .remove(g.id));
                                              }
                                            }
                                          },
                                          child: listItem,
                                        ),
                                      );
                                    }

                                    return listItem;
                                  },
                                ),
                    ),
                  ],
                );
              },
            ),
          ),
        );
      },
    );
  }
}

class _SwipeDismissLifecycleGuard extends StatefulWidget {
  final Widget child;
  final void Function(Object token) onMount;
  final void Function(Object token) onDispose;

  const _SwipeDismissLifecycleGuard({
    super.key,
    required this.child,
    required this.onMount,
    required this.onDispose,
  });

  @override
  State<_SwipeDismissLifecycleGuard> createState() =>
      _SwipeDismissLifecycleGuardState();
}

class _SwipeDismissLifecycleGuardState
    extends State<_SwipeDismissLifecycleGuard> {
  final Object _token = Object();

  @override
  void initState() {
    super.initState();
    widget.onMount(_token);
  }

  @override
  void dispose() {
    widget.onDispose(_token);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
