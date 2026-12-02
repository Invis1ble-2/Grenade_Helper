import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../providers.dart';
import '../../widgets/grenade_type_icon.dart';
import 'map_clustering.dart';
import 'map_impact_dialogs.dart';
import 'map_markers_and_lines.dart';
import 'map_providers.dart';

// 弹窗同帧闭合防连点守卫
class _ClusterDialogCloseGuard {
  bool isClosing = false;

  bool pop(BuildContext dialogContext, [Object? result]) {
    if (!dialogContext.mounted ||
        isClosing ||
        !(ModalRoute.of(dialogContext)?.isCurrent ?? true)) {
      return false;
    }
    isClosing = true;
    Navigator.pop(dialogContext, result);
    return true;
  }
}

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
  int _deleteActionGeneration = 0;
  final Set<int> _confirmingSwipeDeleteIds = <int>{};
  final Set<int> _pendingSwipeDeleteIds = <int>{};
  final Set<int> _selectedIds = <int>{};

  bool get _isDeleteBusy =>
      _isBatchDeleting ||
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

  void _onImpactGroupsChanged(Zone callerZone) {
    callerZone.run(() {
      if (!mounted || !_isar.isOpen) return;
      setState(_reloadGroups);
    });
  }

  void _subscribeImpactGroupChanges() {
    _cancelImpactGroupWatchSubscription();
    if (!_isar.isOpen) return;
    final callerZone = Zone.current;
    Zone.root.run(() {
      _impactGroupWatchSubscription = _isar.impactGroups
          .watchLazy()
          .listen((_) => _onImpactGroupsChanged(callerZone));
    });
  }

  void _cancelImpactGroupWatchSubscription() {
    final sub = _impactGroupWatchSubscription;
    _impactGroupWatchSubscription = null;
    if (sub == null) return;
    // 在根 Zone 取消监听，避免 FakeAsync 下阻塞 isar.close()
    Zone.root.run(() {
      unawaited(sub.cancel().catchError((_) {}));
    });
  }

  @override
  void dispose() {
    _confirmingSwipeDeleteIds.clear();
    _cancelImpactGroupWatchSubscription();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant MapClusterListPanelContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.layerId != widget.layerId ||
        !isSameCluster(oldWidget.cluster, widget.cluster)) {
      _deleteActionGeneration++;
      _isMultiSelectMode = false;
      _isBatchDeleting = false;
      _confirmingSwipeDeleteIds.clear();
      _pendingSwipeDeleteIds.clear();
      _selectedIds.clear();
      _dismissedIds.clear();
      _dismissRetryEpochs.clear();
      _startLoadGroups(resetGroups: true);
    } else {
      final validIds = widget.grenades.map((g) => g.id).toSet();
      _confirmingSwipeDeleteIds.retainWhere(validIds.contains);
      _dismissedIds.retainWhere(validIds.contains);
      _dismissRetryEpochs.removeWhere((id, _) => !validIds.contains(id));
      if (!widget.isEditMode) {
        _isMultiSelectMode = false;
        _confirmingSwipeDeleteIds.clear();
        _selectedIds.clear();
      } else if (!_isDeleteBusy &&
          (oldWidget.selectedImpactGroupId != widget.selectedImpactGroupId ||
              oldWidget.selectedImpactTypeFilter !=
                  widget.selectedImpactTypeFilter ||
              oldWidget.isImpactMode != widget.isImpactMode)) {
        _isMultiSelectMode = false;
        _selectedIds.clear();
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
                if (hasMissingSelectedGroup || hasEmptyBrowseSubView) {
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
                    if (widget.selectedImpactGroupId != null ||
                        widget.selectedImpactTypeFilter != null) {
                      _isMultiSelectMode = false;
                      _selectedIds.clear();
                      _emitSelectImpactFilter(
                        null,
                        null,
                        cluster: targetCluster,
                        layerId: targetLayerId,
                        selectionEpoch: targetEpoch,
                      );
                    }
                  });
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
                  });
                }
                final hideBackArrow = isSingleGroupAutoSelected &&
                    widget.selectedImpactGroupId == customGroups.first.id;
                final showTypeSelector = widget.isImpactMode &&
                    !isSubView &&
                    (activeGrenades.length > 1 || customGroups.isNotEmpty);
                final headerWidget = Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Row(
                    children: [
                      if ((widget.selectedImpactTypeFilter != null ||
                              widget.selectedImpactGroupId != null) &&
                          widget.isImpactMode &&
                          !hideBackArrow)
                        IconButton(
                          onPressed: _isDeleteBusy
                              ? null
                              : () {
                                  _emitSelectImpactFilter(null, null);
                                  _updatePanelState(() {
                                    _isMultiSelectMode = false;
                                    _selectedIds.clear();
                                  });
                                },
                          icon: const Icon(Icons.arrow_back),
                          color: Colors.grey,
                          iconSize: 18,
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints(minWidth: 32, minHeight: 32),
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
                      else ...[
                        Flexible(
                          child: Text(
                            showTypeSelector
                                ? "该爆点共 ${activeGrenades.length} 个道具"
                                : widget.selectedImpactGroupId != null
                                    ? "${widget.selectedImpactGroupId == -1 ? "未分类" : (customGroups.any((g) => g.id == widget.selectedImpactGroupId) ? customGroups.firstWhere((g) => g.id == widget.selectedImpactGroupId).name : "未知分组")} (${displayGrenades.length})"
                                    : widget.selectedImpactTypeFilter != null
                                        ? "${mapTypeName(widget.selectedImpactTypeFilter!)} (${displayGrenades.length})"
                                        : (widget.isImpactMode &&
                                                activeGrenades.length == 1)
                                            ? (activeGrenades
                                                    .first.description ??
                                                "未命名爆点")
                                            : "该点位共 ${activeGrenades.length} 个道具",
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.bold,
                              color:
                                  Theme.of(context).textTheme.bodyLarge?.color,
                            ),
                          ),
                        ),
                        if (widget.isEditMode &&
                            !showTypeSelector &&
                            ((widget.selectedImpactGroupId != null &&
                                    widget.selectedImpactGroupId != -1) ||
                                (widget.selectedImpactGroupId == null &&
                                    widget.selectedImpactTypeFilter == null &&
                                    widget.isImpactMode &&
                                    activeGrenades.length == 1)))
                          IconButton(
                            icon: const Icon(Icons.edit, size: 16),
                            padding: const EdgeInsets.only(left: 4),
                            constraints: const BoxConstraints(),
                            tooltip: "重命名",
                            color: Colors.grey,
                            onPressed: () {
                              ImpactGroup? group;
                              if (widget.selectedImpactGroupId != null) {
                                try {
                                  group = customGroups.firstWhere((g) =>
                                      g.id == widget.selectedImpactGroupId);
                                } catch (_) {}
                              }
                              showRenameImpactPointDialog(
                                context: context,
                                isar: isar,
                                group: group,
                                grenade:
                                    activeGrenades.length == 1 && group == null
                                        ? activeGrenades.first
                                        : null,
                                onSuccess: () {
                                  _updatePanelState(_reloadGroups);
                                  widget.onParentRefresh();
                                },
                              );
                            },
                          ),
                        const Spacer(),
                      ],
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
                                      final closeGuard =
                                          _ClusterDialogCloseGuard();
                                      final confirm = await showDialog<bool>(
                                        context: context,
                                        builder: (ctx) => AlertDialog(
                                          backgroundColor:
                                              Theme.of(ctx).colorScheme.surface,
                                          scrollable: true,
                                          title: Text("批量删除",
                                              style: TextStyle(
                                                  color: Theme.of(ctx)
                                                      .textTheme
                                                      .bodyLarge
                                                      ?.color)),
                                          content: Text(
                                              "确定要删除选中的 ${visibleSelectedIds.length} 个道具吗？",
                                              style: TextStyle(
                                                  color: Theme.of(ctx)
                                                      .textTheme
                                                      .bodySmall
                                                      ?.color)),
                                          actions: [
                                            TextButton(
                                                onPressed: () =>
                                                    closeGuard.pop(ctx, false),
                                                child: const Text("取消")),
                                            TextButton(
                                                onPressed: () =>
                                                    closeGuard.pop(ctx, true),
                                                child: const Text("删除",
                                                    style: TextStyle(
                                                        color: Colors.red))),
                                          ],
                                        ),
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
                                          .where((g) =>
                                              selectedSet.contains(g.id))
                                          .toList();
                                      if (toDelete.isEmpty) {
                                        _updatePanelState(() {
                                          _isMultiSelectMode = false;
                                          _selectedIds.clear();
                                        });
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
                                            _updatePanelState(() {
                                              _isMultiSelectMode = false;
                                              _selectedIds.clear();
                                            });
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
                        IconButton(
                          onPressed: _isDeleteBusy
                              ? null
                              : () {
                                  _updatePanelState(() {
                                    _isMultiSelectMode = false;
                                    _selectedIds.clear();
                                  });
                                },
                          icon: const Icon(Icons.close),
                          color: Colors.grey,
                          iconSize: 18,
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints(minWidth: 32, minHeight: 32),
                        ),
                      ] else if (widget.isEditMode && !showTypeSelector)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              onPressed: _isDeleteBusy
                                  ? null
                                  : () {
                                      _updatePanelState(() {
                                        _isMultiSelectMode = true;
                                      });
                                    },
                              icon: const Icon(Icons.delete_outline),
                              color: Colors.red,
                              tooltip: "批量删除",
                              iconSize: 18,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                  minWidth: 32, minHeight: 32),
                            ),
                            if (!widget.isImpactMode)
                              IconButton(
                                onPressed: _isDeleteBusy
                                    ? null
                                    : () {
                                        widget.onClosePanel();
                                        widget.onStartMoveCluster();
                                      },
                                icon: const Icon(Icons.open_with),
                                color: Colors.cyan,
                                tooltip: "移动整体",
                                iconSize: 18,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                    minWidth: 32, minHeight: 32),
                              ),
                            if (widget.isImpactMode &&
                                !(isSubView && displayGrenades.isEmpty))
                              IconButton(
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
                                icon: const Icon(Icons.gps_fixed),
                                color: Colors.purpleAccent,
                                tooltip: "移动爆点",
                                iconSize: 18,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                    minWidth: 32, minHeight: 32),
                              ),
                            IconButton(
                              onPressed: _isDeleteBusy
                                  ? null
                                  : () {
                                      // 先触发创建以捕获当前子视图的分组与类型，再关闭面板
                                      widget.onCreateGrenadeAtCluster();
                                      widget.onClosePanel();
                                    },
                              icon: const Icon(Icons.add_circle),
                              color: Colors.orange,
                              tooltip: "添加道具",
                              iconSize: 18,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                  minWidth: 32, minHeight: 32),
                            ),
                          ],
                        ),
                      if (showTypeSelector && widget.isEditMode)
                        IconButton(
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
                          icon: const Icon(Icons.add_circle),
                          color: Colors.purpleAccent,
                          tooltip: "添加爆点分组",
                          iconSize: 18,
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints(minWidth: 32, minHeight: 32),
                        ),
                      IconButton(
                        onPressed: _isDeleteBusy ? null : widget.onClosePanel,
                        icon: const Icon(Icons.close),
                        color: Colors.grey,
                        iconSize: 18,
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints(minWidth: 32, minHeight: 32),
                      ),
                    ],
                  ),
                );
                if (panelHeight < 52.0) {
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
                                  _emitSelectImpactFilter(
                                      groupId, typeFilter),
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
                                          Container(
                                            width: 26,
                                            height: 26,
                                            alignment: Alignment.center,
                                            decoration: BoxDecoration(
                                              color: Colors.black54,
                                              shape: BoxShape.circle,
                                              border: Border.all(
                                                  color: typeColor, width: 2),
                                            ),
                                            child: GrenadeTypeIcon(
                                              type: g.type,
                                              size: widget.useLegacyMarkers
                                                  ? 15
                                                  : 16.5,
                                              color: typeColor,
                                            ),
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
                                                  IconButton(
                                                    onPressed: _isDeleteBusy
                                                        ? null
                                                        : () {
                                                            widget
                                                                .onClosePanel();
                                                            widget
                                                                .onStartMoveSingleGrenadeImpact(
                                                                    g);
                                                          },
                                                    icon: const Icon(Icons
                                                        .north_east_rounded),
                                                    color: Colors.cyanAccent,
                                                    tooltip: hasWallbangLine
                                                        ? '修改穿线'
                                                        : '设置穿线',
                                                    iconSize: 18,
                                                    padding: EdgeInsets.zero,
                                                    constraints:
                                                        const BoxConstraints(
                                                            minWidth: 32,
                                                            minHeight: 32),
                                                  ),
                                                  if (canClearWallbang)
                                                    IconButton(
                                                      onPressed: _isDeleteBusy
                                                          ? null
                                                          : () => widget
                                                              .onClearWallbangLine(
                                                            g,
                                                            _updatePanelState,
                                                          ),
                                                      icon: const Icon(Icons
                                                          .link_off_rounded),
                                                      color: Colors.redAccent,
                                                      tooltip: '清除穿线',
                                                      iconSize: 18,
                                                      padding: EdgeInsets.zero,
                                                      constraints:
                                                          const BoxConstraints(
                                                              minWidth: 32,
                                                              minHeight: 32),
                                                    ),
                                                ] else
                                                  IconButton(
                                                    onPressed: _isDeleteBusy
                                                        ? null
                                                        : () {
                                                            widget
                                                                .onClosePanel();
                                                            widget
                                                                .onStartMoveSingleGrenadeImpact(
                                                                    g);
                                                          },
                                                    icon: const Icon(
                                                        Icons.gps_fixed),
                                                    color: Colors.purpleAccent,
                                                    tooltip: "设置/移动爆点",
                                                    iconSize: 18,
                                                    padding: EdgeInsets.zero,
                                                    constraints:
                                                        const BoxConstraints(
                                                            minWidth: 32,
                                                            minHeight: 32),
                                                  ),
                                                if (widget.isImpactMode &&
                                                    (g.type ==
                                                            GrenadeType.smoke ||
                                                        g.type ==
                                                            GrenadeType
                                                                .molotov))
                                                  IconButton(
                                                    onPressed: _isDeleteBusy
                                                        ? null
                                                        : () {
                                                            widget
                                                                .onClosePanel();
                                                            widget
                                                                .onOpenImpactAreaDrawing(
                                                                    g);
                                                          },
                                                    icon:
                                                        const Icon(Icons.brush),
                                                    color: Colors.amber,
                                                    tooltip: "绘制爆点区域",
                                                    iconSize: 18,
                                                    padding: EdgeInsets.zero,
                                                    constraints:
                                                        const BoxConstraints(
                                                            minWidth: 32,
                                                            minHeight: 32),
                                                  ),
                                                if (!widget.isImpactMode)
                                                  IconButton(
                                                    onPressed: _isDeleteBusy
                                                        ? null
                                                        : () {
                                                            widget
                                                                .onClosePanel();
                                                            widget
                                                                .onStartMoveSingleGrenade(
                                                                    g);
                                                          },
                                                    icon: const Icon(
                                                        Icons.open_with),
                                                    color: Colors.cyan,
                                                    tooltip: "移动投掷点",
                                                    iconSize: 18,
                                                    padding: EdgeInsets.zero,
                                                    constraints:
                                                        const BoxConstraints(
                                                            minWidth: 32,
                                                            minHeight: 32),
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
                                      return Dismissible(
                                        key: ValueKey(
                                          'grenade_${g.id}_${_dismissRetryEpochs[g.id] ?? 0}',
                                        ),
                                        direction: _isBatchDeleting
                                            ? DismissDirection.none
                                            : DismissDirection.endToStart,
                                        background: Container(
                                          alignment: Alignment.centerRight,
                                          padding:
                                              const EdgeInsets.only(right: 16),
                                          color: Colors.red,
                                          child: const Icon(Icons.delete,
                                              color: Colors.white),
                                        ),
                                        confirmDismiss: (_) async {
                                          if (_isBatchDeleting ||
                                              _confirmingSwipeDeleteIds
                                                  .contains(g.id) ||
                                              _pendingSwipeDeleteIds
                                                  .contains(g.id)) {
                                            return false;
                                          }
                                          final originGeneration =
                                              _deleteActionGeneration;
                                          final originLayerId = widget.layerId;
                                          final originCluster = widget.cluster;
                                          final closeGuard =
                                              _ClusterDialogCloseGuard();
                                          final confirmed =
                                              await showDialog<bool>(
                                            context: context,
                                            builder: (ctx) => AlertDialog(
                                              backgroundColor: Theme.of(ctx)
                                                  .colorScheme
                                                  .surface,
                                              scrollable: true,
                                              title: Text("删除道具",
                                                  style: TextStyle(
                                                      color: Theme.of(ctx)
                                                          .textTheme
                                                          .bodyLarge
                                                          ?.color)),
                                              content: Text(
                                                  "确定要删除 \"${g.title}\" 吗？",
                                                  style: TextStyle(
                                                      color: Theme.of(ctx)
                                                          .textTheme
                                                          .bodySmall
                                                          ?.color)),
                                              actions: [
                                                TextButton(
                                                    onPressed: () =>
                                                        closeGuard.pop(
                                                            ctx, false),
                                                    child: const Text("取消")),
                                                TextButton(
                                                    onPressed: () =>
                                                        closeGuard.pop(
                                                            ctx, true),
                                                    child: const Text("删除",
                                                        style: TextStyle(
                                                            color:
                                                                Colors.red))),
                                              ],
                                            ),
                                          );
                                          if (confirmed != true) return false;
                                          if (!mounted ||
                                              !widget.isEditMode ||
                                              _isMultiSelectMode ||
                                              _isBatchDeleting ||
                                              _confirmingSwipeDeleteIds
                                                  .contains(g.id) ||
                                              _pendingSwipeDeleteIds
                                                  .contains(g.id) ||
                                              originGeneration !=
                                                  _deleteActionGeneration ||
                                              widget.layerId != originLayerId ||
                                              !isSameCluster(
                                                  widget.cluster, originCluster)) {
                                            return false;
                                          }
                                          _updatePanelState(() {
                                            _confirmingSwipeDeleteIds.add(g.id);
                                          });
                                          return true;
                                        },
                                        onDismissed: (_) async {
                                          final originLayerId = widget.layerId;
                                          final originCluster = widget.cluster;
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
                                                  originCluster, originLayerId);
                                            }
                                          } catch (e) {
                                            if (!mounted) return;
                                            if (deleteGeneration ==
                                                _deleteActionGeneration) {
                                              _updatePanelState(() {
                                                // 递增重试代际重建 Dismissible，防止恢复展示时触发状态断言
                                                _dismissRetryEpochs[g.id] =
                                                    (_dismissRetryEpochs[
                                                                g.id] ??
                                                            0) +
                                                        1;
                                                _dismissedIds.remove(g.id);
                                              });
                                            }
                                            ScaffoldMessenger.maybeOf(
                                                    this.context)
                                                ?.showSnackBar(
                                              SnackBar(
                                                content: Text('删除失败: $e'),
                                                backgroundColor: Colors.red,
                                              ),
                                            );
                                          } finally {
                                            if (mounted &&
                                                deleteGeneration ==
                                                    _deleteActionGeneration) {
                                              _updatePanelState(() =>
                                                  _pendingSwipeDeleteIds
                                                      .remove(g.id));
                                            }
                                          }
                                        },
                                        child: listItem,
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
