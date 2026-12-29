import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../bootstrap/app_globals.dart';
import '../data/builtin_maps.dart';
import '../models.dart';
import '../models/map_area.dart';
import '../models/tag.dart';
import '../providers.dart';
import '../services/data_service.dart';
import '../services/map_management_service.dart';
import '../services/tag_service.dart';
import '../services/window_service.dart';
import '../theme/app_design_system.dart';
import '../utils/async_serial_locks.dart';
import '../utils/dialog_route_guards.dart';
import '../utils/isar_lifecycle_guards.dart';
import '../widgets/responsive_scale_box.dart';
import 'home/global_search_delegate.dart';
import 'home/home_map_cards.dart';
import 'map_screen.dart';

export 'home/global_search_delegate.dart' show GlobalSearchDelegate;

// 地图库首页（统筹现役/非现役分组网格与自定义地图管理）
class HomeScreen extends ConsumerStatefulWidget {
  final bool embedded;
  final bool isActiveTab;

  const HomeScreen({
    super.key,
    this.embedded = false,
    this.isActiveTab = true,
  });

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  final Set<int> _pendingDeleteMapIds = <int>{};
  GameMap? _activeUndoMap;
  Timer? _activeUndoTimer;
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>?
      _activeUndoSnackBar;
  int _undoGeneration = 0;
  final SerialActionQueue _deleteFlushQueue = SerialActionQueue();
  bool _inReservePool = false;
  bool _isSubmittingCustomMap = false;
  bool _isAwaitingFlushBeforeAction = false;
  bool _isNavigatingOrShowingDialog = false;
  final Set<GlobalSearchDelegate> _pendingDisposeSearchDelegates =
      <GlobalSearchDelegate>{};
  late final Isar _isar = ref.read(isarProvider);
  WindowService? _boundWindowService;
  StreamSubscription<void>? _mapsWatchSub;
  StreamSubscription<void>? _grenadesWatchSub;

  bool get _isHomeTabActive => !widget.embedded || widget.isActiveTab;

  Future<void> _handleRegisteredPendingDeleteFlush() =>
      _flushPendingDeletes(_isar);

  @override
  void initState() {
    super.initState();
    MapManagementService.registerPendingDeleteFlusher(
      _isar,
      _handleRegisteredPendingDeleteFlush,
    );
    _boundWindowService = globalWindowService;
    _boundWindowService?.addBeforeCloseDatabaseHook(_onBeforeCloseDatabase);
    _subscribeWatchChanges();
  }

  void _subscribeWatchChanges() {
    _cancelWatchSubscriptions();
    if (!_isar.isOpen) return;
    _mapsWatchSub = watchLazyInRootZone(
      () => _isar.gameMaps.watchLazy(),
      () => setState(() {}),
      isAlive: () => mounted && _isar.isOpen,
    );
    _grenadesWatchSub = watchLazyInRootZone(
      () => _isar.grenades.watchLazy(),
      () => setState(() {}),
      isAlive: () => mounted && _isar.isOpen,
    );
  }

  void _cancelWatchSubscriptions() {
    final mapsSub = _mapsWatchSub;
    final grenadesSub = _grenadesWatchSub;
    _mapsWatchSub = null;
    _grenadesWatchSub = null;
    cancelSubscriptionsInRootZone([mapsSub, grenadesSub]);
  }

  void _cancelUndoTimerAndBumpGeneration() {
    _activeUndoTimer?.cancel();
    _activeUndoTimer = null;
    _undoGeneration++;
  }

  Future<void> _onBeforeCloseDatabase() async {
    _cancelUndoTimerAndBumpGeneration();
    _closeActiveUndoSnackBar();
    _cancelWatchSubscriptions();
    if (!_isar.isOpen) return;
    await _flushPendingDeletes(_isar);
    await _deleteFlushQueue.currentTail;
  }

  @override
  void didUpdateWidget(covariant HomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isActiveTab &&
        !widget.isActiveTab &&
        _pendingDeleteMapIds.isNotEmpty) {
      _cancelUndoTimerAndBumpGeneration();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_flushPendingDeletes(_isar));
      });
    }
  }

  @override
  void dispose() {
    MapManagementService.unregisterPendingDeleteFlusher(
      _isar,
      _handleRegisteredPendingDeleteFlush,
    );
    _boundWindowService?.removeBeforeCloseDatabaseHook(_onBeforeCloseDatabase);
    _boundWindowService = null;
    _cancelUndoTimerAndBumpGeneration();
    _closeActiveUndoSnackBar();
    _cancelWatchSubscriptions();
    for (final delegate
        in _pendingDisposeSearchDelegates.toList(growable: false)) {
      delegate.dispose();
    }
    _pendingDisposeSearchDelegates.clear();
    final pendingUndo = _activeUndoMap;
    _activeUndoMap = null;
    if (pendingUndo != null) {
      _pendingDeleteMapIds.remove(pendingUndo.id);
      unawaited(
        _commitPendingMapDelete(_isar, pendingUndo, showFeedback: false)
            .catchError((_) {}),
      );
    }
    super.dispose();
  }

  void _closeActiveUndoSnackBar() {
    final snackBar = _activeUndoSnackBar;
    _activeUndoSnackBar = null;
    if (snackBar == null) return;
    void closeNow() {
      try {
        snackBar.close();
      } catch (_) {}
    }

    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        closeNow();
      });
      return;
    }
    closeNow();
  }

  Future<void> _commitPendingMapDelete(
    Isar isar,
    GameMap map, {
    required bool showFeedback,
  }) {
    return _deleteFlushQueue.run(() async {
      try {
        await runWithBeforeCloseDatabaseHook(() async {
          if (!isar.isOpen) return;
          final fresh = await isar.gameMaps.get(map.id);
          if (!isar.isOpen || fresh == null) return;
          if (showFeedback && _activeUndoMap == null && mounted) {
            if (!MapManagementService.isCustomMap(fresh)) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('仅支持删除自定义地图')),
              );
              return;
            }
            final deleted =
                await MapManagementService(isar).deleteCustomMaps([fresh]);
            if (deleted > 0 && mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('已删除自定义地图：${fresh.name}')),
              );
            }
          } else {
            await MapManagementService(isar).deleteCustomMaps([fresh]);
          }
        });
      } on IsarError catch (e) {
        if (!isClosedIsarError(e, isar)) rethrow;
      } catch (e) {
        if (showFeedback && _activeUndoMap == null && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('删除失败: $e'), backgroundColor: Colors.red),
          );
        }
      } finally {
        if (mounted) {
          setState(() => _pendingDeleteMapIds.remove(map.id));
        } else {
          _pendingDeleteMapIds.remove(map.id);
        }
      }
    });
  }

  Future<void> _flushPendingDeletes(Isar isar) async {
    _cancelUndoTimerAndBumpGeneration();
    _closeActiveUndoSnackBar();
    final pendingUndo = _activeUndoMap;
    _activeUndoMap = null;
    if (!isar.isOpen) return;
    if (pendingUndo != null) {
      await _commitPendingMapDelete(isar, pendingUndo, showFeedback: false);
    }
    await _deleteFlushQueue.currentTail;
  }

  Future<void> _queueCustomMapDelete(Isar isar, GameMap map) async {
    if (_pendingDeleteMapIds.contains(map.id)) return;
    // 连续删除时立即结算上一张仍在撤销倒计时中的地图
    _activeUndoTimer?.cancel();
    _activeUndoTimer = null;
    final prevUndoMap = _activeUndoMap;
    _activeUndoMap = map;
    final gen = ++_undoGeneration;
    _closeActiveUndoSnackBar();
    setState(() {
      _pendingDeleteMapIds.add(map.id);
    });

    if (prevUndoMap != null) {
      unawaited(
        _commitPendingMapDelete(isar, prevUndoMap, showFeedback: false),
      );
    }

    final messenger = ScaffoldMessenger.of(context);
    late final ScaffoldFeatureController<SnackBar, SnackBarClosedReason>
        controller;
    bool clearActiveUndo() {
      if (!mounted || gen != _undoGeneration || _activeUndoMap?.id != map.id) {
        return false;
      }
      _activeUndoTimer?.cancel();
      _activeUndoTimer = null;
      _activeUndoMap = null;
      if (identical(_activeUndoSnackBar, controller)) {
        _activeUndoSnackBar = null;
      }
      return true;
    }

    controller = messenger.showSnackBar(
      SnackBar(
        content: Text('已移除「${map.name}」'),
        action: SnackBarAction(
          label: '撤销',
          onPressed: () {
            if (!clearActiveUndo()) return;
            setState(() {
              _pendingDeleteMapIds.remove(map.id);
            });
          },
        ),
        duration: const Duration(seconds: 4),
      ),
    );
    _activeUndoSnackBar = controller;
    _activeUndoTimer = Timer(const Duration(seconds: 4), () {
      if (!clearActiveUndo()) return;
      try {
        controller.close();
      } catch (_) {}
      unawaited(_commitPendingMapDelete(isar, map, showFeedback: true));
    });
  }

  Future<String> _copyCustomMapFileToDataDir(
      Isar isar, String sourcePath) async {
    final normalized = sourcePath.trim();
    if (normalized.isEmpty) return '';
    if (normalized.startsWith('assets/')) return normalized;

    final sourceFile = File(normalized);
    if (!await sourceFile.exists()) {
      throw StateError('文件不存在：$normalized');
    }

    final dataPath = (isar.directory ?? '').trim();
    if (dataPath.isEmpty) {
      throw StateError('数据目录不可用');
    }

    final extension = p.extension(sourceFile.path);
    final targetPath = p.join(dataPath, '${const Uuid().v4()}$extension');
    await sourceFile.copy(targetPath);
    return targetPath;
  }

  static const List<String> _defaultAllowedImageExtensions = <String>[
    'jpg',
    'jpeg',
    'png',
    'webp',
    'gif',
  ];

  Future<String?> _pickCustomMapAsset({
    required String dialogTitle,
    List<String> allowedExtensions = _defaultAllowedImageExtensions,
  }) async {
    final FilePickerResult? result;
    try {
      result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: allowedExtensions,
        allowMultiple: false,
        dialogTitle: dialogTitle,
      );
    } catch (_) {
      return null;
    }
    final selectedPath = result?.files.firstOrNull?.path?.trim();
    if (selectedPath == null || selectedPath.isEmpty) return null;
    final ext = p.extension(selectedPath).toLowerCase().replaceFirst('.', '');
    if (!allowedExtensions.map((e) => e.toLowerCase()).contains(ext)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('请选择支持的图片格式：${allowedExtensions.join(', ')}'),
          ),
        );
      }
      return null;
    }
    return selectedPath;
  }

  Widget _buildFilePickerRow({
    required String label,
    required String buttonText,
    required String? selectedPath,
    required VoidCallback onPressed,
  }) {
    final textScale = context.effectiveTextScale;
    final availableWidth =
        math.max(0.0, MediaQuery.sizeOf(context).width - 128.0);
    final isNarrowScaled = availableWidth / textScale < 180.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (isNarrowScaled) ...[
          Text(label),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: availableWidth),
              child: OutlinedButton(
                onPressed: onPressed,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    buttonText,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ),
          ),
        ] else
          Row(
            children: [
              Expanded(child: Text(label)),
              OutlinedButton(
                onPressed: onPressed,
                child: Text(buttonText),
              ),
            ],
          ),
        if (selectedPath != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              p.basename(selectedPath),
              style: const TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ),
      ],
    );
  }

  Future<bool> _submitAddCustomMap({
    required BuildContext parentContext,
    required BuildContext dialogContext,
    required DialogCloseGuard closeGuard,
    required Isar isar,
    required String mapNameInput,
    required String? radarPath,
    required String? backgroundPath,
    required String? iconPath,
  }) async {
    if (_isSubmittingCustomMap) return false;
    _isSubmittingCustomMap = true;
    try {
      final mapName = mapNameInput.trim();
      if (mapName.isEmpty) {
        ScaffoldMessenger.of(parentContext).showSnackBar(
          const SnackBar(content: Text('请输入地图名称')),
        );
        return false;
      }
      if (radarPath == null || radarPath.isEmpty) {
        ScaffoldMessenger.of(parentContext).showSnackBar(
          const SnackBar(content: Text('请先选择雷达图')),
        );
        return false;
      }

      if (_pendingDeleteMapIds.isNotEmpty) {
        await _flushPendingDeletes(isar);
        if (!mounted || !parentContext.mounted || !isar.isOpen) return false;
      }
      if (!isar.isOpen) return false;

      final copiedFiles = <String>[];
      int? newMapId;
      int? newLayerId;
      try {
        final existed = await isar.gameMaps
            .filter()
            .nameEqualTo(mapName, caseSensitive: false)
            .findFirst();
        if (!mounted || !parentContext.mounted || !isar.isOpen) return false;
        if (existed != null) {
          ScaffoldMessenger.of(parentContext).showSnackBar(
            const SnackBar(content: Text('地图名称已存在')),
          );
          return false;
        }

        final tagService = TagService(isar);
        Future<String> copyTracked(String? rawPath,
            {String fallback = ''}) async {
          final trimmed = rawPath?.trim() ?? '';
          if (trimmed.isEmpty) return fallback;
          final copied = await _copyCustomMapFileToDataDir(isar, trimmed);
          if (copied.isNotEmpty && !copied.startsWith('assets/')) {
            copiedFiles.add(copied);
          }
          return copied;
        }

        final copiedRadarPath = await copyTracked(radarPath);
        final copiedBackgroundPath = await copyTracked(
          backgroundPath,
          fallback: copiedRadarPath,
        );
        final copiedIconPath = await copyTracked(iconPath);

        await isar.writeTxn(() async {
          final newMap = GameMap(
            name: mapName,
            backgroundPath: copiedBackgroundPath,
            iconPath: copiedIconPath,
          );
          newMapId = await isar.gameMaps.put(newMap);

          final newLayer = MapLayer(
            name: 'Default',
            assetPath: copiedRadarPath,
            sortOrder: 0,
          );
          newLayerId = await isar.mapLayers.put(newLayer);
          newMap.layers.add(newLayer);
          await newMap.layers.save();
        });
        if (newMapId != null) {
          await tagService.clearDeletedSystemTagRecordsForMap(newMapId!);
          await tagService.initializeSystemTags(newMapId!, mapName);
        }
      } catch (e) {
        if (newMapId != null && _isar.isOpen) {
          final mapIdToRollback = newMapId!;
          try {
            await _isar.writeTxn(() async {
              final map = await _isar.gameMaps.get(mapIdToRollback);
              final layerIdsToDelete = <int>{
                if (newLayerId != null) newLayerId!,
              };
              if (map != null) {
                await map.layers.load();
                layerIdsToDelete.addAll(map.layers.map((l) => l.id));
              }
              await _isar.mapAreas
                  .filter()
                  .mapIdEqualTo(mapIdToRollback)
                  .deleteAll();
              await _isar.tags
                  .filter()
                  .mapIdEqualTo(mapIdToRollback)
                  .deleteAll();
              if (layerIdsToDelete.isNotEmpty) {
                await _isar.mapLayers.deleteAll(layerIdsToDelete.toList());
              }
              if (map != null) {
                await _isar.gameMaps.delete(map.id);
              }
            });
          } catch (_) {}
        }
        for (final copiedPath in copiedFiles) {
          await DataService.deleteMediaFile(copiedPath);
        }
        if (!mounted) return false;
        if (!parentContext.mounted) return false;
        ScaffoldMessenger.of(parentContext).showSnackBar(
          SnackBar(content: Text('添加失败：$e')),
        );
        return false;
      }

      if (!mounted) return false;
      if (!parentContext.mounted) return false;
      final closed = closeGuard.dismissSelf(dialogContext);
      setState(() {});
      ScaffoldMessenger.of(parentContext).showSnackBar(
        SnackBar(content: Text('已添加地图：$mapName')),
      );
      return closed;
    } finally {
      _isSubmittingCustomMap = false;
    }
  }

  Future<void> _runExclusiveHomeAction(
    BuildContext hostContext,
    Isar isar, {
    required bool requireActiveTab,
    required bool awaitFlush,
    bool flushOnlyWhenPending = false,
    required Future<void> Function() action,
  }) async {
    if (_isNavigatingOrShowingDialog ||
        (awaitFlush && _isAwaitingFlushBeforeAction)) {
      return;
    }
    if (!mounted ||
        (requireActiveTab && !_isHomeTabActive) ||
        !hostContext.isCurrentRoute) {
      return;
    }
    if (awaitFlush) {
      if (!flushOnlyWhenPending || _pendingDeleteMapIds.isNotEmpty) {
        _isAwaitingFlushBeforeAction = true;
        try {
          await _flushPendingDeletes(isar);
        } finally {
          _isAwaitingFlushBeforeAction = false;
        }
        if (!mounted ||
            !hostContext.mounted ||
            (requireActiveTab && !_isHomeTabActive) ||
            _isNavigatingOrShowingDialog ||
            !hostContext.isCurrentRoute) {
          return;
        }
      }
    } else if (_pendingDeleteMapIds.isNotEmpty) {
      _cancelUndoTimerAndBumpGeneration();
      unawaited(_flushPendingDeletes(isar));
    }
    _isNavigatingOrShowingDialog = true;
    try {
      await action();
    } finally {
      _isNavigatingOrShowingDialog = false;
    }
  }

  Future<void> _openGlobalSearch(BuildContext context, Isar isar) async {
    GlobalSearchDelegate? delegate;
    try {
      await _runExclusiveHomeAction(
        context,
        isar,
        requireActiveTab: true,
        awaitFlush: true,
        action: () async {
          final excludedIds = Set<int>.of(_pendingDeleteMapIds);
          delegate = GlobalSearchDelegate(
            ref,
            excludedMapIds: excludedIds,
          );
          await showSearch(
            context: context,
            delegate: delegate!,
          );
        },
      );
    } finally {
      if (delegate != null) {
        _disposeSearchDelegateAfterTransition(delegate!);
      }
    }
  }

  void _disposeSearchDelegateAfterTransition(GlobalSearchDelegate delegate) {
    final anim = delegate.transitionAnimation;
    if (anim.status == AnimationStatus.dismissed) {
      delegate.dispose();
      return;
    }
    _pendingDisposeSearchDelegates.add(delegate);
    void onStatusChanged(AnimationStatus status) {
      if (status != AnimationStatus.dismissed) return;
      anim.removeStatusListener(onStatusChanged);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_pendingDisposeSearchDelegates.remove(delegate)) {
          delegate.dispose();
        }
      });
    }

    anim.addStatusListener(onStatusChanged);
  }

  Future<void> _showAddCustomMapDialog(BuildContext parentContext, Isar isar) {
    return _runExclusiveHomeAction(
      parentContext,
      isar,
      requireActiveTab: true,
      awaitFlush: true,
      flushOnlyWhenPending: true,
      action: () async {
        var mapNameInput = '';
        String? radarPath;
        String? backgroundPath;
        String? iconPath;
        var isSubmitting = false;
        var isPickingAsset = false;
        final closeGuard = DialogCloseGuard();

        await showDialog<void>(
          context: parentContext,
          builder: (dialogContext) {
            return StatefulBuilder(
              builder: (context, setDialogState) {
                // 串行化单次选图请求并确保异常或取消关闭弹窗后状态必复位
                Future<void> pickAsset({
                  required String dialogTitle,
                  List<String> allowedExtensions =
                      _defaultAllowedImageExtensions,
                  required void Function(String path) onSelected,
                }) async {
                  if (isSubmitting || isPickingAsset) return;
                  setDialogState(() => isPickingAsset = true);
                  String? selected;
                  try {
                    selected = await _pickCustomMapAsset(
                      dialogTitle: dialogTitle,
                      allowedExtensions: allowedExtensions,
                    );
                  } finally {
                    isPickingAsset = false;
                    if (context.mounted) {
                      setDialogState(() {
                        if (selected != null) onSelected(selected);
                      });
                    }
                  }
                }

                return PopScope(
                  canPop: !isSubmitting,
                  child: AlertDialog(
                    scrollable: true,
                    title: const Text('添加自定义地图'),
                    content: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        TextField(
                          autofocus: true,
                          enabled: !isSubmitting,
                          onChanged: (value) {
                            mapNameInput = value;
                          },
                          decoration: const InputDecoration(
                            labelText: '地图名称',
                            hintText: '例如：Cache',
                          ),
                        ),
                        const SizedBox(height: 16),
                        _buildFilePickerRow(
                          label: '雷达图（必选）',
                          buttonText: '选择图片',
                          selectedPath: radarPath,
                          onPressed: () => pickAsset(
                            dialogTitle: '选择雷达图',
                            onSelected: (path) => radarPath = path,
                          ),
                        ),
                        const SizedBox(height: 12),
                        _buildFilePickerRow(
                          label: '背景图（可选）',
                          buttonText: '选择背景',
                          selectedPath: backgroundPath,
                          onPressed: () => pickAsset(
                            dialogTitle: '选择地图背景图（可选）',
                            onSelected: (path) => backgroundPath = path,
                          ),
                        ),
                        const SizedBox(height: 12),
                        _buildFilePickerRow(
                          label: '地图图标（可选）',
                          buttonText: '选择图标',
                          selectedPath: iconPath,
                          onPressed: () => pickAsset(
                            dialogTitle: '选择地图图标（可选）',
                            allowedExtensions: const [
                              'png',
                              'jpg',
                              'jpeg',
                              'webp',
                              'bmp',
                              'gif',
                              'svg',
                            ],
                            onSelected: (path) => iconPath = path,
                          ),
                        ),
                      ],
                    ),
                    actions: [
                      TextButton(
                        onPressed: isSubmitting
                            ? null
                            : () {
                                if (_isSubmittingCustomMap) return;
                                closeGuard.pop(dialogContext);
                              },
                        child: const Text('取消'),
                      ),
                      FilledButton(
                        onPressed: isSubmitting
                            ? null
                            : () async {
                                if (isSubmitting ||
                                    isPickingAsset ||
                                    _isSubmittingCustomMap ||
                                    !closeGuard.canClose(dialogContext)) {
                                  return;
                                }
                                setDialogState(() => isSubmitting = true);
                                var closed = false;
                                try {
                                  closed = await _submitAddCustomMap(
                                    parentContext: parentContext,
                                    dialogContext: dialogContext,
                                    closeGuard: closeGuard,
                                    isar: isar,
                                    mapNameInput: mapNameInput,
                                    radarPath: radarPath,
                                    backgroundPath: backgroundPath,
                                    iconPath: iconPath,
                                  );
                                } finally {
                                  if (!closed && context.mounted) {
                                    setDialogState(() => isSubmitting = false);
                                  }
                                }
                              },
                        child: const Text('添加'),
                      ),
                    ],
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  int _mapGrenadeCount(GameMap map) {
    if (!_isar.isOpen) return 0;
    try {
      map.layers.loadSync();
      var grenades = 0;
      for (final layer in map.layers) {
        if (!_isar.isOpen) return grenades;
        layer.grenades.loadSync();
        grenades += layer.grenades.length;
      }
      return grenades;
    } on IsarError catch (e) {
      if (isClosedIsarError(e, _isar)) return 0;
      rethrow;
    }
  }

  Widget _buildMapCard(
      BuildContext context, Isar isar, GameMap map, int index) {
    final isCustomMap = MapManagementService.isCustomMap(map);
    final grenadeCount = _mapGrenadeCount(map);

    Widget card = HomeMapCard(
      map: map,
      index: index,
      grenadeCount: grenadeCount,
      isCustomMap: isCustomMap,
      onTap: () {
        if (_pendingDeleteMapIds.contains(map.id)) return;
        _runExclusiveHomeAction(
          context,
          isar,
          requireActiveTab: false,
          awaitFlush: false,
          action: () async {
            await Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => MapScreen(gameMap: map)),
            );
            if (mounted) setState(() {});
          },
        );
      },
    );

    if (isCustomMap) {
      card = Dismissible(
        key: ValueKey('map-${map.id}'),
        direction: DismissDirection.endToStart,
        background: Container(
          decoration: BoxDecoration(
            color: Colors.red.shade700,
            borderRadius: BorderRadius.circular(8),
          ),
          alignment: Alignment.centerRight,
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: const Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Icon(Icons.delete_forever, color: Colors.white),
              SizedBox(width: 8),
              Text(
                '删除地图',
                style:
                    TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
              ),
            ],
          ),
        ),
        confirmDismiss: (_) async => true,
        onDismissed: (_) => _queueCustomMapDelete(isar, map),
        child: card,
      );
    }

    return card;
  }

  Widget _buildMapGrid({
    required Key gridKey,
    required int itemCount,
    required IndexedWidgetBuilder itemBuilder,
  }) {
    return LayoutBuilder(
      key: gridKey,
      builder: (context, constraints) {
        final columns = constraints.maxWidth >= 1280
            ? 3
            : (constraints.maxWidth >= 720 ? 2 : 1);
        final gridPadding = EdgeInsets.fromLTRB(
          AppBreakpoints.isMobile(context) ? 16 : 24,
          8,
          AppBreakpoints.isMobile(context) ? 16 : 24,
          24,
        );
        return GridView.builder(
          padding: AppBreakpoints.isMobile(context)
              ? AppBreakpoints.withMobileBottomBarClearance(
                  context,
                  gridPadding,
                )
              : gridPadding,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisExtent: context.scaledSize(220, 48),
            crossAxisSpacing: 16,
            mainAxisSpacing: 16,
          ),
          itemCount: itemCount,
          itemBuilder: itemBuilder,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final isar = ref.watch(isarProvider);
    if (!isar.isOpen) return const SizedBox.shrink();
    final visibleMaps = isar.gameMaps
        .where()
        .findAllSync()
        .where((map) => !_pendingDeleteMapIds.contains(map.id))
        .toList(growable: false);

    final activeDutyMaps = <GameMap>[];
    final reserveMaps = <GameMap>[];
    final customMaps = <GameMap>[];
    for (final map in visibleMaps) {
      final config = findBuiltinMapConfig(map);
      if (config != null) {
        if (config.isActiveDuty) {
          activeDutyMaps.add(map);
        } else {
          reserveMaps.add(map);
        }
      } else {
        customMaps.add(map);
      }
    }
    activeDutyMaps.sort(
        (a, b) => builtinMapSortOrder(a).compareTo(builtinMapSortOrder(b)));
    reserveMaps.sort(
        (a, b) => builtinMapSortOrder(a).compareTo(builtinMapSortOrder(b)));
    customMaps.sort((a, b) => a.id.compareTo(b.id));

    final showingReserve = _inReservePool && reserveMaps.isNotEmpty;
    final hasReserveFolder = reserveMaps.isNotEmpty;
    final reserveGrenadeCount = (!showingReserve && hasReserveFolder)
        ? reserveMaps.fold<int>(0, (sum, map) => sum + _mapGrenadeCount(map))
        : 0;
    final homeItemCount = activeDutyMaps.length +
        (hasReserveFolder ? 1 : 0) +
        customMaps.length +
        1;

    return PopScope(
      canPop: !widget.isActiveTab || !showingReserve,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && widget.isActiveTab && showingReserve) {
          setState(() => _inReservePool = false);
        }
      },
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          bottom: !widget.embedded,
          child: Column(
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(
                  AppBreakpoints.isMobile(context) ? 16 : 24,
                  20,
                  AppBreakpoints.isMobile(context) ? 16 : 24,
                  14,
                ),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final isMobile = AppBreakpoints.isMobile(context);
                    final baseSearchMaxWidth = isMobile ? 220.0 : 360.0;
                    final leadingWidth = showingReserve ? 52.0 : 0.0;
                    const gapWidth = 16.0;
                    final minTitleWidth = showingReserve ? 132.0 : 112.0;
                    final remainingWidth =
                        constraints.maxWidth - leadingWidth - gapWidth;
                    final searchMaxWidth = remainingWidth <= minTitleWidth
                        ? math.max(0.0, remainingWidth * 0.4)
                        : math.min(
                            baseSearchMaxWidth,
                            remainingWidth - minTitleWidth,
                          );
                    return Row(
                      children: [
                        if (showingReserve) ...[
                          IconButton(
                            tooltip: '返回地图库',
                            onPressed: () =>
                                setState(() => _inReservePool = false),
                            icon: const Icon(Icons.arrow_back_rounded),
                          ),
                          const SizedBox(width: 4),
                        ],
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                showingReserve ? '非现役地图池' : '地图库',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context)
                                    .textTheme
                                    .headlineSmall
                                    ?.copyWith(fontWeight: FontWeight.w800),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                showingReserve
                                    ? '${reserveMaps.length} 张地图 · 含人质图'
                                    : '${visibleMaps.length} 张地图',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(
                                        color: context.appTheme.mutedText),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 16),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: searchMaxWidth),
                          child: TextField(
                            readOnly: true,
                            onTap: () => _openGlobalSearch(context, isar),
                            decoration: const InputDecoration(
                              fillColor: Colors.transparent,
                              prefixIcon: Icon(Icons.search_rounded),
                              hintText: '搜索全部道具',
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
              Expanded(
                child: AnimatedSwitcher(
                  duration: AppMotion.panel,
                  switchInCurve: AppMotion.enter,
                  switchOutCurve: AppMotion.enter,
                  child: showingReserve
                      ? _buildMapGrid(
                          gridKey: const ValueKey('reserve-map-grid'),
                          itemCount: reserveMaps.length,
                          itemBuilder: (ctx, index) => _buildMapCard(
                            context,
                            isar,
                            reserveMaps[index],
                            index,
                          ),
                        )
                      : _buildMapGrid(
                          gridKey: const ValueKey('home-map-grid'),
                          itemCount: homeItemCount,
                          itemBuilder: (ctx, index) {
                            if (index < activeDutyMaps.length) {
                              return _buildMapCard(
                                context,
                                isar,
                                activeDutyMaps[index],
                                index,
                              );
                            }
                            final reserveIndex = activeDutyMaps.length;
                            if (hasReserveFolder && index == reserveIndex) {
                              return ReservePoolFolderCard(
                                maps: reserveMaps,
                                index: index,
                                totalGrenadeCount: reserveGrenadeCount,
                                onTap: () =>
                                    setState(() => _inReservePool = true),
                              );
                            }
                            final customStart =
                                reserveIndex + (hasReserveFolder ? 1 : 0);
                            final customIndex = index - customStart;
                            if (customIndex < customMaps.length) {
                              return _buildMapCard(
                                context,
                                isar,
                                customMaps[customIndex],
                                index,
                              );
                            }
                            return AddCustomMapCard(
                              onTap: () =>
                                  _showAddCustomMapDialog(context, isar),
                            );
                          },
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
