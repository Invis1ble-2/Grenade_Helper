import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../main.dart' show sendOverlayCommand;
import '../models.dart';
import '../models/tag.dart';
import '../providers.dart';
import '../services/data_service.dart';
import '../services/favorite_folder_service.dart';
import '../services/tag_service.dart';
import '../theme/app_design_system.dart';
import '../widgets/grenade_tag_editor.dart';
import 'area_draw_screen.dart';
import 'grenade_detail/detail_badges_and_menus.dart';
import 'grenade_detail/detail_dialogs.dart';
import 'grenade_detail/detail_media_helpers.dart';
import 'grenade_detail/detail_step_widgets.dart';
import 'impact_point_picker_screen.dart';
import 'map/map_impact_dialogs.dart'
    show
        DeletedImpactGroupSnapshot,
        detachAndDeleteEmptyImpactGroupInTxn,
        recordDeletedImpactGroupTombstone,
        translateImpactAreaStrokes;

export 'grenade_detail/video_player_widget.dart'
    show VideoPlayerWidget, VideoPlayerWidgetState;

/// 道具教学详情与编辑页面。
class GrenadeDetailScreen extends ConsumerStatefulWidget {
  final int grenadeId;
  final bool isEditing;
  // 为 true 时表示爆点已固定，改为设置投掷点坐标
  final bool pickThrowPoint;

  const GrenadeDetailScreen({
    super.key,
    required this.grenadeId,
    required this.isEditing,
    this.pickThrowPoint = false,
  });

  @override
  ConsumerState<GrenadeDetailScreen> createState() =>
      _GrenadeDetailScreenState();
}

class _GrenadeDetailScreenState extends ConsumerState<GrenadeDetailScreen> {
  static const String _authorHistoryKey = 'author_history';

  Grenade? grenade;
  bool _isLoading = true;
  bool _isHandlingPop = false;
  bool _isClosingPage = false;
  bool _isDeleteConfirmOpen = false;
  bool _isDeleting = false;
  bool _isAddingStep = false;
  bool _isHandlingFavorite = false;
  bool _isMediaOrRouteBusy = false;
  final Set<int> _busyStepIds = <int>{};
  Completer<void>? _deleteConfirmGate;
  int _inFlightWriteCount = 0;
  Completer<void>? _inFlightWriteDoneGate;
  Future<void> _updateGrenadeQueue = Future<void>.value();
  final _titleController = TextEditingController();
  final _stepScrollController = ScrollController();
  final Map<int, GlobalKey> _stepKeys = <int, GlobalKey>{};
  String? _originalTitle;
  int? _resolvedMapId;
  List<Tag>? _grenadeTags;
  List<String> _authorHistory = [];
  int _loadGeneration = 0;
  int _routeActionEpoch = 0;
  int _focusStepEpoch = 0;
  ({double x, double y})? _wallbangSavedPlaceholderPoint;
  late final Isar _isar = ref.read(isarProvider);
  late final TagService _tagService = TagService(_isar);

  @override
  void initState() {
    super.initState();
    _loadData();
    _loadAuthorHistory();
  }

  @override
  void dispose() {
    if (_deleteConfirmGate != null && !_deleteConfirmGate!.isCompleted) {
      _deleteConfirmGate!.complete();
    }
    if (_inFlightWriteDoneGate != null && !_inFlightWriteDoneGate!.isCompleted) {
      _inFlightWriteDoneGate!.complete();
    }
    _titleController.dispose();
    _stepScrollController.dispose();
    super.dispose();
  }

  List<GrenadeStep> _sortedSteps() {
    final steps = grenade?.steps.toList() ?? <GrenadeStep>[];
    steps.sort((a, b) => a.stepIndex.compareTo(b.stepIndex));
    return steps;
  }

  Future<void> _focusStep(GrenadeStep step) async {
    final epoch = ++_focusStepEpoch;
    final target = _stepKeys[step.id]?.currentContext;
    if (target != null) {
      await Scrollable.ensureVisible(
        target,
        duration: AppMotion.panel,
        curve: AppMotion.enter,
        alignment: 0.08,
      );
      return;
    }
    if (!_stepScrollController.hasClients) return;
    final steps = _sortedSteps();
    final targetIndex = steps.indexWhere((s) => s.id == step.id);
    if (targetIndex < 0) return;

    // 先依据步骤下标比例预跳定位，再分段逼近直至目标卡片进入构建范围
    final initialPos = _stepScrollController.position;
    final ratio = steps.length <= 1 ? 0.0 : targetIndex / (steps.length - 1);
    final estimatedOffset = (initialPos.maxScrollExtent * ratio)
        .clamp(initialPos.minScrollExtent, initialPos.maxScrollExtent);
    if ((estimatedOffset - initialPos.pixels).abs() > 1.0) {
      _stepScrollController.jumpTo(estimatedOffset);
      WidgetsBinding.instance.scheduleFrame();
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || epoch != _focusStepEpoch) return;
    }

    const maxScrollAttempts = 40;
    for (var attempt = 0; attempt < maxScrollAttempts; attempt++) {
      final currentTarget = _stepKeys[step.id]?.currentContext;
      if (currentTarget != null && currentTarget.mounted) {
        await Scrollable.ensureVisible(
          currentTarget,
          duration: AppMotion.panel,
          curve: AppMotion.enter,
          alignment: 0.08,
        );
        return;
      }
      if (!_stepScrollController.hasClients) return;
      final currentPos = _stepScrollController.position;
      int? minVisibleIndex;
      for (var i = 0; i < steps.length; i++) {
        if (_stepKeys[steps[i].id]?.currentContext != null) {
          minVisibleIndex = i;
          break;
        }
      }
      final stepDelta = currentPos.viewportDimension * 0.75;
      final moveUp = minVisibleIndex != null && targetIndex < minVisibleIndex;
      final rawNext =
          moveUp ? currentPos.pixels - stepDelta : currentPos.pixels + stepDelta;
      final nextOffset =
          rawNext.clamp(currentPos.minScrollExtent, currentPos.maxScrollExtent);
      if ((nextOffset - currentPos.pixels).abs() <= 0.5) {
        break;
      }
      _stepScrollController.jumpTo(nextOffset);
      WidgetsBinding.instance.scheduleFrame();
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || epoch != _focusStepEpoch) return;
    }

    final finalTarget = _stepKeys[step.id]?.currentContext;
    if (finalTarget != null && finalTarget.mounted) {
      await Scrollable.ensureVisible(
        finalTarget,
        duration: AppMotion.panel,
        curve: AppMotion.enter,
        alignment: 0.08,
      );
    }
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
          if (!mounted || generation != _loadGeneration || !_isar.isOpen) return;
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
    } on IsarError {
      if (_isar.isOpen) rethrow;
    } finally {
      if (mounted && generation == _loadGeneration) {
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _loadAuthorHistory() async {
    final prefs = await SharedPreferences.getInstance();
    _authorHistory = prefs.getStringList(_authorHistoryKey) ?? [];
  }

  Future<void> _saveAuthorToHistory(String author) async {
    if (author.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    _authorHistory.remove(author);
    _authorHistory.insert(0, author);
    if (_authorHistory.length > 10) {
      _authorHistory = _authorHistory.sublist(0, 10);
    }
    await prefs.setStringList(_authorHistoryKey, _authorHistory);
  }

  Future<void> _touchGrenadeInTxn(int grenadeId, DateTime now) async {
    final latest = await _isar.grenades.get(grenadeId);
    if (latest == null) return;
    latest.hasLocalEdits = true;
    latest.updatedAt = now;
    await _isar.grenades.put(latest);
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
      setState(() {});
    }
    sendOverlayCommand('reload_data');
    if (!mounted || !_isar.isOpen) return;
    await _loadData(resetTitle: false);
  }

  Future<void> _markAsLocallyEdited() async {
    if (!mounted || grenade == null || _isDeleting || !_isar.isOpen) return;
    final now = DateTime.now();
    final updated = await _runTrackedWriteTxn<bool>(() async {
      if (!_isar.isOpen) return false;
      await _touchGrenadeInTxn(grenade!.id, now);
      return _isar.isOpen;
    });
    if (updated != true || !mounted || !_isar.isOpen || grenade == null) {
      return;
    }
    grenade!.hasLocalEdits = true;
    grenade!.updatedAt = now;
    setState(() {});
  }

  Future<void> _recordDeletedImpactGroupTombstones(
    List<DeletedImpactGroupSnapshot> snapshots,
    DateTime deletedAt,
  ) async {
    for (final snapshot in snapshots) {
      await recordDeletedImpactGroupTombstone(snapshot, deletedAt: deletedAt);
    }
  }

  Future<List<DeletedImpactGroupSnapshot>> _cleanupImpactGroupsAfterEditInTxn({
    required Grenade target,
    required int? prevGroupId,
    required bool wasNonWallbangImpact,
    required double? oldX,
    required double? oldY,
    required bool checkUnboundNearOld,
  }) async {
    final snapshots = <DeletedImpactGroupSnapshot>[];
    if (!_isar.isOpen) return snapshots;
    final deletedIds = <int>{};
    if (prevGroupId != null && target.impactGroupId == null) {
      final snap =
          await detachAndDeleteEmptyImpactGroupInTxn(_isar, prevGroupId);
      if (!_isar.isOpen) return snapshots;
      if (snap != null) {
        snapshots.add(snap);
        deletedIds.add(prevGroupId);
      }
    }
    if (!checkUnboundNearOld ||
        !wasNonWallbangImpact ||
        oldX == null ||
        oldY == null) {
      return snapshots;
    }
    await target.layer.load();
    if (!_isar.isOpen) return snapshots;
    final layer = target.layer.value;
    if (layer == null) return snapshots;
    await layer.map.load();
    if (!_isar.isOpen) return snapshots;
    final map = layer.map.value;

    final layerGrenades = await _isar.grenades
        .filter()
        .layer((q) => q.idEqualTo(layer.id))
        .findAll();
    if (!_isar.isOpen) return snapshots;
    final boundGroupIds = <int>{};
    final survivingPoints = <({double x, double y})>[];
    for (final g in layerGrenades) {
      if (g.impactGroupId != null) {
        boundGroupIds.add(g.impactGroupId!);
      }
      if (g.type != GrenadeType.wallbang &&
          g.impactXRatio != null &&
          g.impactYRatio != null) {
        survivingPoints.add((x: g.impactXRatio!, y: g.impactYRatio!));
      }
    }

    const thresholdSq = 0.02 * 0.02;
    bool hasSurvivingNear(double px, double py) => survivingPoints.any((pt) {
          final dx = pt.x - px;
          final dy = pt.y - py;
          return dx * dx + dy * dy < thresholdSq;
        });
    if (hasSurvivingNear(oldX, oldY)) return snapshots;

    final layerGroups =
        await _isar.impactGroups.filter().layerIdEqualTo(layer.id).findAll();
    if (!_isar.isOpen) return snapshots;
    final idsToDelete = <int>[];
    for (final group in layerGroups) {
      if (deletedIds.contains(group.id) || boundGroupIds.contains(group.id)) {
        continue;
      }
      final dxOld = group.impactXRatio - oldX;
      final dyOld = group.impactYRatio - oldY;
      if (dxOld * dxOld + dyOld * dyOld >= thresholdSq) continue;
      if (hasSurvivingNear(group.impactXRatio, group.impactYRatio)) continue;
      idsToDelete.add(group.id);
      if (map != null) {
        snapshots.add((
          mapName: map.name,
          layerName: layer.name,
          type: group.type,
          name: group.name,
          impactXRatio: group.impactXRatio,
          impactYRatio: group.impactYRatio,
        ));
      }
    }
    if (idsToDelete.isNotEmpty) {
      await _isar.impactGroups.deleteAll(idsToDelete);
    }
    return snapshots;
  }

  bool _isUpdateAborted(int actionEpoch) =>
      _isDeleting ||
      _isClosingPage ||
      !_isar.isOpen ||
      actionEpoch != _routeActionEpoch ||
      grenade == null;

  Future<T> _enqueueUpdateGrenade<T>(Future<T> Function() task) {
    final completer = Completer<T>();
    _updateGrenadeQueue =
        _updateGrenadeQueue.catchError((_) {}).then((_) async {
      try {
        completer.complete(await task());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  // 事务内读取最新记录再修改目标字段，避免覆盖并行更新的 team 等字段
  Future<bool> _mutateGrenadeFields(
    void Function(Grenade target) updater, {
    bool cleanupOrphanedGroup = false,
    int? actionEpoch,
    VoidCallback? onCommittedInMemory,
  }) async {
    final effectiveEpoch = actionEpoch ?? _routeActionEpoch;
    if (_isUpdateAborted(effectiveEpoch)) {
      return false;
    }
    final targetId = grenade!.id;
    final now = DateTime.now();
    Grenade? persisted;
    var deletedSnapshots = const <DeletedImpactGroupSnapshot>[];
    final committed = await _runTrackedWriteTxn<bool>(() async {
      if (_isUpdateAborted(effectiveEpoch)) return false;
      final latest = await _isar.grenades.get(targetId);
      if (_isUpdateAborted(effectiveEpoch) || latest == null) return false;
      final prevGroupId = latest.impactGroupId;
      final wasNonWallbangImpact = latest.type != GrenadeType.wallbang &&
          latest.impactXRatio != null &&
          latest.impactYRatio != null;
      final oldX = latest.impactXRatio;
      final oldY = latest.impactYRatio;
      updater(latest);
      latest.updatedAt = now;
      latest.hasLocalEdits = true;
      await _isar.grenades.put(latest);
      if (!_isar.isOpen) return false;
      if (cleanupOrphanedGroup) {
        final lostNonWallbangImpact = wasNonWallbangImpact &&
            (latest.type == GrenadeType.wallbang ||
                latest.impactXRatio == null ||
                latest.impactYRatio == null);
        deletedSnapshots = await _cleanupImpactGroupsAfterEditInTxn(
          target: latest,
          prevGroupId: prevGroupId,
          wasNonWallbangImpact: wasNonWallbangImpact,
          oldX: oldX,
          oldY: oldY,
          checkUnboundNearOld: lostNonWallbangImpact,
        );
        if (!_isar.isOpen) return false;
      }
      persisted = latest;
      return true;
    });
    if (committed != true || persisted == null || !_isar.isOpen) return false;
    if (grenade != null) {
      updater(grenade!);
      grenade!.team = persisted!.team;
      grenade!.updatedAt = now;
      grenade!.hasLocalEdits = true;
    }
    onCommittedInMemory?.call();
    await _recordDeletedImpactGroupTombstones(deletedSnapshots, now);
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
    return _enqueueUpdateGrenade(() async {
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
                // 若从零长度占位切入穿点未改点位又切回非穿点，恢复占位坐标防止爆点篡位成投掷点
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
    } on IsarError {
      if (_isar.isOpen) rethrow;
      return null;
    }
    if (!_isar.isOpen) return null;
    final layer = grenade!.layer.value;
    if (layer == null && mounted && !_isPageActionCancelled) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('无法获取楼层信息'),
          duration: Duration(seconds: 1),
        ),
      );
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
    } on IsarError {
      if (_isar.isOpen) rethrow;
      return null;
    }
  }

  int? _resolveMapIdSync() {
    if (grenade == null) return null;
    if (_resolvedMapId != null) return _resolvedMapId;
    if (!_isar.isOpen) return null;
    try {
      grenade!.layer.loadSync();
      final layer = grenade!.layer.value;
      if (layer == null) return null;
      layer.map.loadSync();
      _resolvedMapId = layer.map.value?.id;
      return _resolvedMapId;
    } on IsarError {
      if (_isar.isOpen) rethrow;
      return null;
    }
  }

  bool get _isFavoriteActionAborted {
    if (_isPageActionCancelled || _isHandlingPop) return true;
    final pageRoute = ModalRoute.of(context);
    return pageRoute != null && !pageRoute.isActive;
  }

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
          if (!mounted || _isPageActionCancelled) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('已取消收藏'),
              duration: Duration(seconds: 1),
            ),
          );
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
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('无法识别当前地图'),
              duration: Duration(seconds: 1),
            ),
          );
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
        if (folderId == null ||
            !mounted ||
            _isPageActionCancelled ||
            grenade == null) {
          return;
        }

        await folderService.setFavorite(
          grenade!.id,
          favorite: true,
          folderId: folderId,
        );
        if (!mounted || _isPageActionCancelled) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('已加入收藏夹'),
            duration: Duration(seconds: 1),
          ),
        );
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
    final now = DateTime.now();
    Grenade? persisted;
    var deletedSnapshots = const <DeletedImpactGroupSnapshot>[];
    final committed = await _runTrackedWriteTxn<bool>(() async {
      if (!_isar.isOpen) return false;
      final target = await _isar.grenades.get(grenade!.id);
      if (!_isar.isOpen || target == null) return false;
      final prevGroupId = target.impactGroupId;
      final wasNonWallbangImpact = target.type != GrenadeType.wallbang &&
          target.impactXRatio != null &&
          target.impactYRatio != null;
      final oldX = target.impactXRatio;
      final oldY = target.impactYRatio;
      final movedAway = wasNonWallbangImpact &&
          (oldX! - x) * (oldX - x) + (oldY! - y) * (oldY - y) >= 0.02 * 0.02;
      if (movedAway) {
        target.description = null;
      }
      if (target.type == GrenadeType.wallbang) {
        target.impactAreaStrokes = null;
        target.impactGroupId = null;
      } else {
        final wasUnsetThrow = oldX != null &&
            oldY != null &&
            isZeroLengthPointPair(target.xRatio, target.yRatio, oldX, oldY);
        if (wasUnsetThrow) {
          target.xRatio = x;
          target.yRatio = y;
        }
        if (oldX != null && oldY != null) {
          target.impactAreaStrokes = translateImpactAreaStrokes(
            target.impactAreaStrokes,
            x - oldX,
            y - oldY,
          );
        }
        if (target.impactGroupId != null) {
          final group = await _isar.impactGroups.get(target.impactGroupId!);
          if (!_isar.isOpen) return false;
          if (group == null || group.type != target.type) {
            target.impactGroupId = null;
          } else {
            final dx = group.impactXRatio - x;
            final dy = group.impactYRatio - y;
            if (dx * dx + dy * dy >= 0.02 * 0.02) {
              target.impactGroupId = null;
            }
          }
        }
      }
      target.impactXRatio = x;
      target.impactYRatio = y;
      target.updatedAt = now;
      target.hasLocalEdits = true;
      await _isar.grenades.put(target);
      if (!_isar.isOpen) return false;
      deletedSnapshots = await _cleanupImpactGroupsAfterEditInTxn(
        target: target,
        prevGroupId: prevGroupId,
        wasNonWallbangImpact: wasNonWallbangImpact,
        oldX: oldX,
        oldY: oldY,
        checkUnboundNearOld: movedAway,
      );
      if (!_isar.isOpen) return false;
      persisted = target;
      return true;
    });
    if (committed != true || persisted == null || !_isar.isOpen) {
      if (mounted && !_isDeleting && _isar.isOpen) {
        await _loadData(resetTitle: false);
      }
      return false;
    }
    await _recordDeletedImpactGroupTombstones(deletedSnapshots, now);
    if (grenade != null) {
      if (persisted!.type == GrenadeType.wallbang) {
        _wallbangSavedPlaceholderPoint = null;
      }
      grenade!.xRatio = persisted!.xRatio;
      grenade!.yRatio = persisted!.yRatio;
      grenade!.impactXRatio = persisted!.impactXRatio;
      grenade!.impactYRatio = persisted!.impactYRatio;
      grenade!.impactAreaStrokes = persisted!.impactAreaStrokes;
      grenade!.impactGroupId = persisted!.impactGroupId;
      grenade!.description = persisted!.description;
      grenade!.updatedAt = persisted!.updatedAt;
      grenade!.hasLocalEdits = persisted!.hasLocalEdits;
    }
    if (!mounted || _isDeleting || !_isar.isOpen) return false;
    await _loadData(resetTitle: false);
    sendOverlayCommand('reload_data');
    return mounted && !_isDeleting;
  }

  bool get _isCurrentDetailRoute => ModalRoute.of(context)?.isCurrent ?? true;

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
    } on IsarError {
      if (_isar.isOpen) rethrow;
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

  bool _isRouteActionStale(int actionEpoch) {
    if (_isPageActionCancelled ||
        _isHandlingPop ||
        actionEpoch != _routeActionEpoch ||
        grenade == null) {
      return true;
    }
    final pageRoute = ModalRoute.of(context);
    return pageRoute != null && !pageRoute.isActive;
  }

  bool _canContinuePointOrAreaRoute(int actionEpoch) {
    if (_isRouteActionStale(actionEpoch)) {
      return false;
    }
    return _isCurrentDetailRoute;
  }

  Future<void> _runPointOrAreaRoute(
    Future<void> Function(int actionEpoch) action,
  ) async {
    if (_isAddingStep) return;
    await _runExclusiveMediaOrRouteAction(() => action(_routeActionEpoch));
  }

  Future<void> _viewImpactPoint() {
    return _runPointOrAreaRoute((actionEpoch) async {
      final layer = await _loadGrenadeLayer();
      if (layer == null ||
          !mounted ||
          !_canContinuePointOrAreaRoute(actionEpoch)) {
        return;
      }
      final isWallbang = grenade!.type == GrenadeType.wallbang;
      final hasTargetPoint = isWallbang
          ? hasValidWallbangLine(grenade!)
          : hasValidImpactPoint(grenade!);
      await Navigator.push<void>(
        context,
        MaterialPageRoute(
          builder: (_) => ImpactPointPickerScreen(
            grenadeId: grenade!.id,
            initialX: hasTargetPoint ? grenade!.impactXRatio : null,
            initialY: hasTargetPoint ? grenade!.impactYRatio : null,
            throwX: grenade!.xRatio,
            throwY: grenade!.yRatio,
            layerId: layer.id,
            readOnly: true,
            existingStrokes: isWallbang ? null : grenade!.impactAreaStrokes,
            grenadeType: grenade!.type,
            wallbangLineMode: isWallbang,
          ),
        ),
      );
    });
  }

  Future<void> _pickThrowPoint() {
    if (grenade?.impactXRatio == null || grenade?.impactYRatio == null) {
      return Future<void>.value();
    }
    return _runPointOrAreaRoute((actionEpoch) async {
      final layer = await _loadGrenadeLayer();
      if (layer == null ||
          !mounted ||
          !_canContinuePointOrAreaRoute(actionEpoch)) {
        return;
      }

      final result = await Navigator.push<Offset>(
        context,
        MaterialPageRoute(
          builder: (_) => ImpactPointPickerScreen(
            grenadeId: grenade!.id,
            initialX: grenade!.impactXRatio,
            initialY: grenade!.impactYRatio,
            throwX: grenade!.xRatio,
            throwY: grenade!.yRatio,
            layerId: layer.id,
            grenadeType: grenade!.type,
            pickThrowPoint: true,
          ),
        ),
      );
      if (result == null || _isPageActionCancelled) return;
      if ((result.dx - grenade!.xRatio).abs() <= 1e-9 &&
          (result.dy - grenade!.yRatio).abs() <= 1e-9) {
        return;
      }

      final updated = await _mutateGrenadeFields((target) {
        target.xRatio = result.dx;
        target.yRatio = result.dy;
      });
      if (!updated || _isPageActionCancelled) return;
      await _loadData(resetTitle: false);
      sendOverlayCommand('reload_data');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('✓ 投掷点已设置'),
          backgroundColor: Colors.green,
          duration: Duration(seconds: 1),
        ),
      );
    });
  }

  Future<void> _pickImpactPoint() {
    return _runPointOrAreaRoute((actionEpoch) async {
      final layer = await _loadGrenadeLayer();
      if (layer == null ||
          !mounted ||
          !_canContinuePointOrAreaRoute(actionEpoch)) {
        return;
      }
      final isWallbang = grenade!.type == GrenadeType.wallbang;
      final hasTargetPoint = isWallbang
          ? hasValidWallbangLine(grenade!)
          : hasValidImpactPoint(grenade!);

      final result = await Navigator.push<Offset>(
        context,
        MaterialPageRoute(
          builder: (_) => ImpactPointPickerScreen(
            grenadeId: grenade!.id,
            initialX: hasTargetPoint ? grenade!.impactXRatio : null,
            initialY: hasTargetPoint ? grenade!.impactYRatio : null,
            throwX: grenade!.xRatio,
            throwY: grenade!.yRatio,
            layerId: layer.id,
            grenadeType: grenade!.type,
            wallbangLineMode: isWallbang,
          ),
        ),
      );

      if (result == null || _isPageActionCancelled) return;
      final updated = await _updateImpactPoint(result.dx, result.dy);
      if (!updated || !mounted || _isDeleting) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(isWallbang ? '✓ 穿线方位已设置' : '✓ 爆点已设置'),
          backgroundColor: Colors.green,
          duration: const Duration(seconds: 1),
        ),
      );
    });
  }

  Future<void> _drawImpactArea() {
    return _runPointOrAreaRoute((actionEpoch) async {
      final layer = await _loadGrenadeLayer();
      if (layer == null ||
          !mounted ||
          !_canContinuePointOrAreaRoute(actionEpoch)) {
        return;
      }

      final result = await Navigator.push<Map<String, dynamic>>(
        context,
        MaterialPageRoute(
          builder: (_) => AreaDrawScreen.impactArea(
            layer: layer,
            impactX: grenade!.impactXRatio,
            impactY: grenade!.impactYRatio,
            existingStrokes: grenade!.impactAreaStrokes,
            grenadeType: grenade!.type,
          ),
        ),
      );

      if (result == null ||
          !result.containsKey('strokes') ||
          _isPageActionCancelled) {
        return;
      }
      final newStrokes = result['strokes'] as String?;
      final normalizedNew =
          (newStrokes == null || newStrokes.isEmpty) ? null : newStrokes;
      final normalizedOld = (grenade!.impactAreaStrokes == null ||
              grenade!.impactAreaStrokes!.isEmpty)
          ? null
          : grenade!.impactAreaStrokes;
      if (normalizedNew == normalizedOld) {
        return;
      }
      final updated = await _mutateGrenadeFields((target) {
        target.impactAreaStrokes = newStrokes;
      });
      if (!updated) {
        if (mounted && !_isDeleting && _isar.isOpen) {
          await _loadData(resetTitle: false);
        }
        return;
      }
      if (!mounted || _isDeleting || !_isar.isOpen) return;
      await _loadData(resetTitle: false);
      sendOverlayCommand('reload_data');
      if (!mounted || _isDeleting) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('✓ 爆点区域已保存'),
          backgroundColor: Colors.green,
          duration: Duration(seconds: 1),
        ),
      );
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
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请先设置投掷点位'),
          duration: Duration(seconds: 2),
        ),
      );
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
      if (!updated || !mounted || _isPageActionCancelled) return;
      await _loadData(resetTitle: false);
      if (!mounted || _isPageActionCancelled) return;
      sendOverlayCommand('reload_data');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(isWallbang ? '穿线已清除' : '爆点已清除'),
          duration: const Duration(seconds: 1),
        ),
      );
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
    setState(() => _isDeleteConfirmOpen = true);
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
      setState(() {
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
        if (nav.mounted && pageRoute.isActive) {
          _isClosingPage = true;
          if (pageRoute.isCurrent) {
            nav.pop();
          } else {
            nav.removeRoute(pageRoute);
          }
        }
      } else if (mounted) {
        _isClosingPage = true;
        Navigator.pop(context);
      }
    } catch (e) {
      if (!_isar.isOpen && e is IsarError) return;
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text('删除失败: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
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
        setState(() {});
      }
    }
  }

  Future<void> _startAddStep() async {
    if (_isAddingStep || !_canStartMediaOrRouteAction) return;
    _isAddingStep = true;
    try {
      var title = '';
      var description = '';
      while (true) {
        if (!mounted || !_canStartMediaOrRouteAction) return;
        final actionEpoch = _routeActionEpoch;
        final result = await showAddStepBottomSheet(
          context,
          initialTitle: title,
          initialDescription: description,
        );
        if (result == null ||
            _isRouteActionStale(actionEpoch) ||
            !_canStartMediaOrRouteAction) {
          return;
        }
        title = result.title;
        description = result.description;
        switch (result.action) {
          case AddStepAction.textOnly:
            await _saveStep(title, description, actionEpoch: actionEpoch);
            return;
          case AddStepAction.withImage:
            final saved = await _pickMediaForNewStep(title, description, true);
            if (saved || !_canStartMediaOrRouteAction) return;
          case AddStepAction.withVideo:
            final saved = await _pickMediaForNewStep(title, description, false);
            if (saved || !_canStartMediaOrRouteAction) return;
        }
      }
    } finally {
      _isAddingStep = false;
    }
  }

  Future<void> _saveStep(
    String title,
    String desc, {
    String? mediaPath,
    int? mediaType,
    int? actionEpoch,
  }) async {
    final effectiveEpoch = actionEpoch ?? _routeActionEpoch;
    await _waitForPendingDeleteConfirm();
    final currentGrenade = grenade;
    if (_isRouteActionStale(effectiveEpoch) || currentGrenade == null) {
      if (mediaPath != null) {
        await DataService.deleteMediaFile(mediaPath);
      }
      return;
    }
    final sorted = _sortedSteps();
    final nextStepIndex = sorted.isEmpty ? 0 : sorted.last.stepIndex + 1;
    final step = GrenadeStep(
      title: title,
      description: desc,
      stepIndex: nextStepIndex,
    );
    final now = DateTime.now();

    var saved = false;
    try {
      final committed = await _runTrackedWriteTxn<bool>(() async {
        if (!_isar.isOpen || _isRouteActionStale(effectiveEpoch)) {
          return false;
        }
        final freshGrenade = await _isar.grenades.get(currentGrenade.id);
        if (!_isar.isOpen || freshGrenade == null) return false;
        await _isar.grenadeSteps.put(step);
        if (!_isar.isOpen) return false;
        step.grenade.value = freshGrenade;
        await step.grenade.save();
        if (!_isar.isOpen) return false;

        if (mediaPath != null && mediaType != null) {
          final media = StepMedia(
            localPath: mediaPath,
            type: mediaType,
            sortOrder: 0,
          );
          await _isar.stepMedias.put(media);
          if (!_isar.isOpen) return false;
          media.step.value = step;
          await media.step.save();
          if (!_isar.isOpen) return false;
          step.medias.add(media);
          await step.medias.save();
          if (!_isar.isOpen) return false;
        }

        freshGrenade.steps.add(step);
        await freshGrenade.steps.save();
        if (!_isar.isOpen) return false;
        await _touchGrenadeInTxn(freshGrenade.id, now);
        return _isar.isOpen;
      });
      saved = committed == true;
    } catch (_) {
      if (mediaPath != null) {
        await DataService.deleteMediaFile(mediaPath);
      }
      if (!_isar.isOpen) return;
      rethrow;
    }
    if (!saved) {
      if (mediaPath != null) {
        await DataService.deleteMediaFile(mediaPath);
      }
      return;
    }
    if (_isRouteActionStale(effectiveEpoch) || grenade == null) return;
    await _applyLocalEditAndRefresh(currentGrenade, now);
  }

  Future<bool> _pickMediaForNewStep(
    String title,
    String desc,
    bool isImage,
  ) async {
    final actionEpoch = _routeActionEpoch;
    final result = await _runExclusiveMediaOrRouteAction<bool>(() async {
      final dataPath = _isar.directory ?? '';
      final path = await pickAndProcessDetailMedia(
        context,
        dataPath: dataPath,
        isImage: isImage,
        isCancelled: () => _isRouteActionStale(actionEpoch),
      );
      if (path == null) return false;
      await _waitForPendingDeleteConfirm();
      if (_isRouteActionStale(actionEpoch)) {
        await DataService.deleteMediaFile(path);
        return true;
      }
      await _saveStep(
        title,
        desc,
        mediaPath: path,
        mediaType: isImage ? MediaType.image : MediaType.video,
        actionEpoch: actionEpoch,
      );
      return true;
    });
    return result ?? false;
  }

  Future<void> _appendMediaToStep(GrenadeStep step, bool isImage) async {
    if (_isAddingStep || !_canStartMediaOrRouteAction) return;
    await _runExclusiveMediaOrRouteAction(
      stepId: step.id,
      () async {
        final actionEpoch = _routeActionEpoch;
        final path = await pickAndProcessDetailMedia(
          context,
          dataPath: _isar.directory ?? '',
          isImage: isImage,
          isCancelled: () => _isRouteActionStale(actionEpoch),
        );
        if (path == null) return;
        await _waitForPendingDeleteConfirm();
        final currentGrenade = grenade;
        if (_isRouteActionStale(actionEpoch) || currentGrenade == null) {
          await DataService.deleteMediaFile(path);
          return;
        }

        final maxSortOrder = step.medias.isEmpty
            ? -1
            : step.medias
                .toList()
                .map((m) => m.sortOrder)
                .reduce((a, b) => a > b ? a : b);
        final media = StepMedia(
          localPath: path,
          type: isImage ? MediaType.image : MediaType.video,
          sortOrder: maxSortOrder + 1,
        );
        final now = DateTime.now();
        var saved = false;
        try {
          final committed = await _runTrackedWriteTxn<bool>(() async {
            if (!_isar.isOpen || _isRouteActionStale(actionEpoch)) {
              return false;
            }
            final freshStep = await _isar.grenadeSteps.get(step.id);
            final freshGrenade = await _isar.grenades.get(currentGrenade.id);
            if (!_isar.isOpen || freshStep == null || freshGrenade == null) {
              return false;
            }
            await _isar.stepMedias.put(media);
            if (!_isar.isOpen) return false;
            media.step.value = freshStep;
            await media.step.save();
            if (!_isar.isOpen) return false;
            freshStep.medias.add(media);
            await freshStep.medias.save();
            if (!_isar.isOpen) return false;
            await _touchGrenadeInTxn(freshGrenade.id, now);
            return _isar.isOpen;
          });
          saved = committed == true;
        } catch (_) {
          await DataService.deleteMediaFile(path);
          if (!_isar.isOpen) return;
          rethrow;
        }
        if (!saved) {
          await DataService.deleteMediaFile(path);
          return;
        }
        if (_isRouteActionStale(actionEpoch) || grenade == null) return;
        await _applyLocalEditAndRefresh(currentGrenade, now);
      },
    );
  }

  Future<void> _editStep(GrenadeStep step) async {
    if (_isAddingStep) return;
    await _runExclusiveMediaOrRouteAction(
      stepId: step.id,
      () async {
        final actionEpoch = _routeActionEpoch;
        final result = await showEditStepBottomSheet(
          context,
          initialTitle: step.title,
          initialDescription: step.description,
        );
        if (result == null || _isRouteActionStale(actionEpoch)) return;
        if (result.title == step.title &&
            result.description == step.description) {
          return;
        }
        await _waitForPendingDeleteConfirm();
        if (_isRouteActionStale(actionEpoch)) return;

        final currentGrenade = grenade;
        final now = DateTime.now();
        final committed = await _runTrackedWriteTxn<bool>(() async {
          if (!_isar.isOpen || _isRouteActionStale(actionEpoch)) return false;
          final freshStep = await _isar.grenadeSteps.get(step.id);
          if (!_isar.isOpen || freshStep == null) return false;
          freshStep.title = result.title;
          freshStep.description = result.description;
          await _isar.grenadeSteps.put(freshStep);
          if (!_isar.isOpen) return false;
          if (currentGrenade != null) {
            await _touchGrenadeInTxn(currentGrenade.id, now);
          }
          return _isar.isOpen;
        });
        if (committed != true || _isRouteActionStale(actionEpoch)) return;
        step.title = result.title;
        step.description = result.description;
        await _applyLocalEditAndRefresh(currentGrenade, now);
        if (!mounted || _isPageActionCancelled || _isHandlingPop) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('步骤已更新'),
            duration: Duration(milliseconds: 800),
          ),
        );
      },
    );
  }

  Future<void> _editImage(StepMedia media, {int? stepId}) async {
    if (_isAddingStep) return;
    final targetStepId = stepId ?? media.step.value?.id;
    await _runExclusiveMediaOrRouteAction(
      stepId: targetStepId,
      () async {
        final pageRoute = ModalRoute.of(context);
        bool isCommitAborted() =>
            _isPageActionCancelled || (pageRoute != null && !pageRoute.isActive);
        bool isPrePushAborted() =>
            _isDeleting ||
            !mounted ||
            !_isCurrentDetailRoute ||
            isCommitAborted();
        final updated = await editDetailStepImage(
          context,
          isar: _isar,
          grenade: grenade!,
          media: media,
          isCancelled: isPrePushAborted,
          isCommitCancelled: isCommitAborted,
          onCommitted: () async {
            if (!_isar.isOpen) return;
            await _markAsLocallyEdited();
            sendOverlayCommand('reload_data');
          },
        );
        if (!updated || !mounted || _isDeleting || !_isar.isOpen) return;
        await _loadData(resetTitle: false);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('图片已更新'),
            duration: Duration(milliseconds: 800),
          ),
        );
      },
    );
  }

  Future<void> _confirmDeleteMedia(StepMedia media, {int? stepId}) async {
    if (_isAddingStep) return;
    final targetStepId = stepId ?? media.step.value?.id;
    await _runExclusiveMediaOrRouteAction(
      stepId: targetStepId,
      () async {
        final actionEpoch = _routeActionEpoch;
        final confirm = await showDetailDeleteConfirmDialog(
          context,
          title: '确认删除',
          content: media.type == MediaType.image
              ? '确定要删除这张图片吗？'
              : '确定要删除这个视频吗？',
        );
        if (confirm != true || _isRouteActionStale(actionEpoch)) return;
        if (!_isar.isOpen) return;

        try {
          await DataService(_isar).deleteStepMedia(media);
        } on IsarError {
          if (_isar.isOpen) rethrow;
          return;
        }
        if (_isPageActionCancelled) return;
        await _markAsLocallyEdited();
        if (_isPageActionCancelled) return;
        sendOverlayCommand('reload_data');
        await _loadData(resetTitle: false);
      },
    );
  }

  Future<void> _deleteStep(GrenadeStep step) async {
    if (_isAddingStep) return;
    await _runExclusiveMediaOrRouteAction(
      stepId: step.id,
      () async {
        final actionEpoch = _routeActionEpoch;
        final confirm = await showDetailDeleteConfirmDialog(
          context,
          title: '删除步骤',
          content: '确定要删除这个步骤及其关联媒体文件吗？',
        );
        if (confirm != true || _isRouteActionStale(actionEpoch)) return;
        if (!_isar.isOpen) return;
        try {
          await DataService(_isar).deleteStep(step);
        } on IsarError {
          if (_isar.isOpen) rethrow;
          return;
        }
        if (_isPageActionCancelled) return;
        _stepKeys.remove(step.id);
        await _markAsLocallyEdited();
        if (_isPageActionCancelled) return;
        sendOverlayCommand('reload_data');
        await _loadData(resetTitle: false);
      },
    );
  }

  Future<void> _swapMediaOrder(
    GrenadeStep step,
    int fromIndex,
    int toIndex,
  ) async {
    if (_isDeleting ||
        _isDeleteConfirmOpen ||
        _busyStepIds.contains(step.id) ||
        !_isar.isOpen) {
      return;
    }
    _busyStepIds.add(step.id);
    try {
      final mediaList = step.medias.toList()
        ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));

      if (fromIndex < 0 ||
          fromIndex >= mediaList.length ||
          toIndex < 0 ||
          toIndex >= mediaList.length ||
          fromIndex == toIndex) {
        return;
      }

      // 存在重复或等值 sortOrder 时按当前排序重赋连续索引，保证交换必生效
      final seenOrders = <int>{};
      var hasDuplicateOrder = false;
      for (final media in mediaList) {
        if (!seenOrders.add(media.sortOrder)) {
          hasDuplicateOrder = true;
          break;
        }
      }

      final fromMedia = mediaList[fromIndex];
      final toMedia = mediaList[toIndex];
      final needNormalize =
          hasDuplicateOrder || fromMedia.sortOrder == toMedia.sortOrder;
      final newOrders = needNormalize
          ? List<int>.generate(mediaList.length, (i) => i)
          : mediaList.map((m) => m.sortOrder).toList();
      final tempOrder = newOrders[fromIndex];
      newOrders[fromIndex] = newOrders[toIndex];
      newOrders[toIndex] = tempOrder;

      final updatedEntries = <(StepMedia, int)>[
        if (needNormalize)
          for (int i = 0; i < mediaList.length; i++)
            (mediaList[i], newOrders[i])
        else ...[
          (fromMedia, newOrders[fromIndex]),
          (toMedia, newOrders[toIndex]),
        ],
      ];

      final currentGrenade = grenade;
      final now = DateTime.now();
      final committed = await _runTrackedWriteTxn<bool>(() async {
        if (!_isar.isOpen) return false;
        final freshStep = await _isar.grenadeSteps.get(step.id);
        if (!_isar.isOpen || freshStep == null) return false;
        final freshMedias = await _isar.stepMedias
            .getAll(updatedEntries.map((e) => e.$1.id).toList());
        if (!_isar.isOpen || freshMedias.any((item) => item == null)) {
          return false;
        }

        final toPut = <StepMedia>[];
        for (int i = 0; i < updatedEntries.length; i++) {
          final fresh = freshMedias[i]!;
          fresh.sortOrder = updatedEntries[i].$2;
          toPut.add(fresh);
        }
        await _isar.stepMedias.putAll(toPut);
        if (!_isar.isOpen) return false;
        if (currentGrenade != null) {
          await _touchGrenadeInTxn(currentGrenade.id, now);
        }
        return _isar.isOpen;
      });

      if (committed != true || !_isar.isOpen) {
        if (mounted && _isar.isOpen) {
          await _loadData(resetTitle: false);
        }
        return;
      }
      for (final entry in updatedEntries) {
        entry.$1.sortOrder = entry.$2;
      }
      if (!mounted || !_isar.isOpen) return;
      await _applyLocalEditAndRefresh(currentGrenade, now);
    } finally {
      _busyStepIds.remove(step.id);
    }
  }

  Future<void> _editAuthor() async {
    if (_isAddingStep) return;
    await _runExclusiveMediaOrRouteAction(() async {
      final actionEpoch = _routeActionEpoch;
      final author = await showEditAuthorBottomSheet(
        context,
        initialAuthor: grenade?.author ?? '',
        authorHistory: _authorHistory,
        defaultAuthor: defaultGrenadeAuthor,
      );
      if (author == null || _isRouteActionStale(actionEpoch)) return;
      final updated = await _updateGrenade(author: author);
      if (!updated || !mounted || _isPageActionCancelled) return;
      if (author.isNotEmpty) {
        await _saveAuthorToHistory(author);
      }
      if (!mounted || _isPageActionCancelled) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('作者已更新'),
          duration: Duration(milliseconds: 800),
        ),
      );
    });
  }

  Future<void> _editSource() async {
    if (_isAddingStep) return;
    await _runExclusiveMediaOrRouteAction(() async {
      final actionEpoch = _routeActionEpoch;
      final result = await showEditSourceBottomSheet(
        context,
        initialUrl: grenade?.sourceUrl ?? '',
        initialNote: grenade?.sourceNote ?? '',
      );
      if (result == null || _isRouteActionStale(actionEpoch)) return;
      final updated = await _updateGrenade(
        sourceUrl: result.url,
        sourceNote: result.note,
      );
      if (!updated || !mounted || _isPageActionCancelled) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('出处信息已更新'),
          duration: Duration(milliseconds: 800),
        ),
      );
    });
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
      if (mounted) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('标题不能为空'),
            duration: Duration(seconds: 2),
          ),
        );
      }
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
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('标题已更新'),
          duration: Duration(milliseconds: 500),
        ),
      );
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
      setState(() {});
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
        setState(() {});
        Navigator.of(context).pop();
      }
    } finally {
      if (!popped) {
        _isHandlingPop = false;
        if (mounted) {
          setState(() {});
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (grenade == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('道具详情')),
        body: const Center(child: Text('道具不存在或已被删除')),
      );
    }
    final isEditing = widget.isEditing;
    final steps = _sortedSteps();

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) => _handlePopInvoked(didPop),
      // 删除确认与退场返回确认期间屏蔽页面交互，独立 Dialog 路由不受此子树影响
      child: IgnorePointer(
        ignoring: _isPageInteractionLocked,
        child: Scaffold(
          appBar: AppBar(
            title: isEditing
                ? TextField(
                    enabled: !_isDeleting && !_isDeleteConfirmOpen,
                    controller: _titleController,
                    style: TextStyle(
                      color: Theme.of(context).appBarTheme.foregroundColor,
                      fontSize: 18,
                    ),
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      hintText: '输入标题',
                      hintStyle: TextStyle(color: Theme.of(context).hintColor),
                      suffixIcon: IconButton(
                        icon: const Icon(
                          Icons.check_circle,
                          color: Colors.greenAccent,
                        ),
                        tooltip: '保存标题',
                        onPressed: _isPageInteractionLocked
                            ? null
                            : () {
                                FocusScope.of(context).unfocus();
                                _submitTitle(
                                  _titleController.text,
                                  showSuccessSnackBar: true,
                                );
                              },
                      ),
                    ),
                    onSubmitted: (val) => _submitTitle(val),
                  )
                : Text(grenade!.title),
            actions: [
              IconButton(
                icon: Icon(
                  grenade!.isFavorite ? Icons.star : Icons.star_border,
                  color: Colors.yellowAccent,
                ),
                onPressed: _isPageInteractionLocked ? null : _handleFavoriteAction,
              ),
              if (isEditing)
                IconButton(
                  icon: const Icon(Icons.delete_outline, color: Colors.red),
                  onPressed: _isPageInteractionLocked ? null : _deleteGrenade,
                ),
            ],
          ),
          body: Column(
            children: [
              GrenadeDetailHeader(
                isEditing: isEditing,
                grenadeType: grenade!.type,
                grenadeTeam: grenade!.team,
                stepCount: steps.length,
                onTypeChanged: (value) => _updateGrenade(type: value),
              ),
              Expanded(
                child: GrenadeResponsiveStepLayout(
                  steps: steps,
                  onSelectStep: _focusStep,
                  content: _buildStepList(isEditing, steps),
                ),
              ),
            ],
          ),
          floatingActionButton: isEditing
              ? FloatingActionButton.extended(
                  onPressed: _isPageInteractionLocked ? null : _startAddStep,
                  icon: const Icon(Icons.add),
                  label: const Text('添加步骤'),
                  backgroundColor: Colors.orange,
                )
              : null,
        ),
      ),
    );
  }

  Widget _buildStepList(bool isEditing, List<GrenadeStep> steps) {
    final isWallbang = grenade!.type == GrenadeType.wallbang;
    final hasTargetPoint = isWallbang
        ? hasValidWallbangLine(grenade!)
        : hasValidImpactPoint(grenade!);
    final showImpactCard = isEditing || hasTargetPoint;
    final hasTags = _grenadeTags != null && _grenadeTags!.isNotEmpty;

    if (steps.isEmpty && !showImpactCard && !hasTags) {
      return const Center(
        child: Text('暂无教学步骤', style: TextStyle(color: Colors.grey)),
      );
    }

    final mapId = _resolvedMapId ?? _resolveMapIdSync();

    return ListView(
      controller: _stepScrollController,
      padding: const EdgeInsets.all(16),
      children: [
        if (showImpactCard)
          ImpactPointSectionCard(
            grenade: grenade!,
            isEditing: isEditing,
            pickThrowPoint: widget.pickThrowPoint,
            onViewImpactPoint: _viewImpactPoint,
            onPickThrowPoint: _pickThrowPoint,
            onPickImpactPoint: _pickImpactPoint,
            onClearImpactPoint: _clearImpactPoint,
            onDrawImpactArea: _drawImpactArea,
          ),
        if (mapId != null)
          GrenadeTagSection(
            grenadeId: grenade!.id,
            mapId: mapId,
            tagService: _tagService,
            isEditing: isEditing,
            grenadeTeam: grenade!.team,
            cachedTags: _grenadeTags,
            onTeamChanged: (team) {
              if (_isDeleting) return;
              if (grenade != null && grenade!.team != team) {
                setState(() => grenade!.team = team);
              }
            },
            onTagsChanged: () {
              if (_isDeleting || !_isar.isOpen) return;
              _loadData(resetTitle: false);
              sendOverlayCommand('reload_data');
            },
          ),
        if (steps.isEmpty && !isEditing)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 32),
            child: Center(
              child: Text('暂无教学步骤', style: TextStyle(color: Colors.grey)),
            ),
          ),
        ...steps.map(
          (step) => KeyedSubtree(
            key: _stepKeys.putIfAbsent(step.id, GlobalKey.new),
            child: GrenadeStepCard(
              step: step,
              isEditing: isEditing,
              onEditStep: () => _editStep(step),
              onAddImage: () => _appendMediaToStep(step, true),
              onAddVideo: () => _appendMediaToStep(step, false),
              onDeleteStep: () => _deleteStep(step),
              onSwapMediaOrder: (fromIndex, toIndex) =>
                  _swapMediaOrder(step, fromIndex, toIndex),
              onOpenFullscreenImage: (path) {
                if (_isAddingStep || !_canStartMediaOrRouteAction) return;
                showFullscreenDetailImage(context, path);
              },
              onEditImage: (media) => _editImage(media, stepId: step.id),
              onDeleteMedia: (media) =>
                  _confirmDeleteMedia(media, stepId: step.id),
            ),
          ),
        ),
        GrenadeDetailFooter(
          grenade: grenade!,
          isEditing: isEditing,
          onEditAuthor: _editAuthor,
          onEditSource: _editSource,
        ),
      ],
    );
  }
}
