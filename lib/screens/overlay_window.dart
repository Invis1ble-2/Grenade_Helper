import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../bootstrap/overlay_process_bootstrap.dart'
    show
        currentOverlayWindowDpr,
        enumerateWindowsDisplayMonitors,
        normalizeOverlayPositionForStorage,
        resolveOverlayPlacement;
import '../models.dart';
import '../models/overlay_snapshot.dart';
import '../services/overlay_state_service.dart';
import '../services/settings_service.dart';
import 'grenade_detail_screen.dart' show VideoPlayerWidgetState;
import 'overlay/overlay_footer.dart';
import 'overlay/overlay_hotkey_helper.dart';
import 'overlay/overlay_media_preview.dart';
import 'overlay/overlay_radar_and_prompts.dart';
import 'overlay/overlay_title_bar.dart';

/// 悬浮窗主组件。
class OverlayWindow extends StatefulWidget {
  final Map<HotkeyAction, HotkeyConfig> initialHotkeys;
  final OverlayStateService overlayState;
  final bool isVisible;
  final AsyncCallback onClose;
  final AsyncCallback onMinimize;
  final VoidCallback onStartDrag;
  final ValueChanged<int>? onNavSpeedChanged;
  final bool? interceptLocalKeysOverride;

  const OverlayWindow({
    super.key,
    required this.initialHotkeys,
    required this.overlayState,
    this.isVisible = true,
    required this.onClose,
    required this.onMinimize,
    required this.onStartDrag,
    this.onNavSpeedChanged,
    this.interceptLocalKeysOverride,
  });

  @override
  State<OverlayWindow> createState() => OverlayWindowState();
}

class OverlayWindowState extends State<OverlayWindow> {
  final FocusNode _focusNode = FocusNode();
  late Map<HotkeyAction, HotkeyConfig> _hotkeys;
  final GlobalKey<VideoPlayerWidgetState> _videoPlayerKey = GlobalKey();
  final ScrollController _scrollController = ScrollController();
  bool _isMediaFullscreenPreview = false;
  Future<void>? _fullscreenTransitionFuture;
  Rect? _normalWindowBoundsBeforePreview;
  double? _normalWindowBoundsDprBeforePreview;
  int? _sizeIndexBeforePreview;

  @override
  void initState() {
    super.initState();
    _hotkeys = Map<HotkeyAction, HotkeyConfig>.from(widget.initialHotkeys);
    _focusNode.addListener(_onFocusChanged);
    widget.overlayState.addListener(_onStateChanged);
    widget.overlayState.setVideoTogglePlayPauseCallback(_handleVideoToggle);
  }

  @override
  void didUpdateWidget(OverlayWindow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.overlayState != widget.overlayState) {
      final hasActiveFullscreenLock =
          _isMediaFullscreenPreview || _fullscreenTransitionFuture != null;
      final shouldLockNavigation =
          _isMediaFullscreenPreview || oldWidget.overlayState.navigationLocked;
      oldWidget.overlayState.removeListener(_onStateChanged);
      oldWidget.overlayState.setVideoTogglePlayPauseCallback(null);
      // 切换状态实例前停止旧状态导航并迁移全屏预览锁
      oldWidget.overlayState.stopAllNavigation();
      if (hasActiveFullscreenLock) {
        oldWidget.overlayState.setFullscreenPreviewActive(false);
        oldWidget.overlayState.setNavigationLocked(false);
        widget.overlayState.setFullscreenPreviewActive(true);
        if (shouldLockNavigation) {
          widget.overlayState.setNavigationLocked(true);
        }
      }
      widget.overlayState.addListener(_onStateChanged);
      widget.overlayState.setVideoTogglePlayPauseCallback(_handleVideoToggle);
    }
    if (oldWidget.isVisible && !widget.isVisible) {
      // 隐藏浮窗时立即停止方向导航，防止无焦点场景继续空跑
      widget.overlayState.stopAllNavigation();
      if (_isMediaFullscreenPreview || _fullscreenTransitionFuture != null) {
        unawaited(exitFullscreenPreviewIfNeeded());
      }
    }
  }

  void _onFocusChanged() {
    if (!_focusNode.hasFocus &&
        widget.overlayState.activeNavigationDirections.isNotEmpty) {
      widget.overlayState.stopAllNavigation();
    }
  }

  void _handleVideoToggle() {
    _videoPlayerKey.currentState?.togglePlayPause();
  }

  void _onStateChanged() {
    if (_isMediaFullscreenPreview &&
        _fullscreenTransitionFuture == null &&
        !_canShowFullscreenPreview) {
      unawaited(exitFullscreenPreviewIfNeeded());
    }
    if (mounted && widget.isVisible) setState(() {});
  }

  void reloadHotkeys(Map<HotkeyAction, HotkeyConfig> newHotkeys) {
    widget.overlayState.stopAllNavigation();
    setState(() {
      _hotkeys = Map<HotkeyAction, HotkeyConfig>.from(newHotkeys);
    });
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChanged);
    widget.overlayState.setVideoTogglePlayPauseCallback(null);
    widget.overlayState.removeListener(_onStateChanged);
    widget.overlayState.setFullscreenPreviewActive(false);
    widget.overlayState.setNavigationLocked(false);
    _focusNode.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Offset? get persistedWindowPosition {
    if ((_isMediaFullscreenPreview || _fullscreenTransitionFuture != null) &&
        _normalWindowBoundsBeforePreview != null) {
      return _normalWindowBoundsBeforePreview!.topLeft;
    }
    return null;
  }

  double? get persistedWindowDpr {
    if ((_isMediaFullscreenPreview || _fullscreenTransitionFuture != null) &&
        _normalWindowBoundsBeforePreview != null) {
      return _normalWindowBoundsDprBeforePreview;
    }
    return null;
  }

  bool get blocksDirectionalNavigation => _isMediaFullscreenPreview;

  Future<void> pauseActiveVideoPlayback() async {
    await _videoPlayerKey.currentState?.pauseIfPlaying();
  }

  Future<void> exitFullscreenPreviewIfNeeded() async {
    while (_fullscreenTransitionFuture != null) {
      try {
        await _fullscreenTransitionFuture;
      } catch (_) {}
    }
    if (!mounted) return;
    if (_isMediaFullscreenPreview) {
      await toggleMediaFullscreenPreview();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.isVisible) {
      return const TickerMode(enabled: false, child: SizedBox.shrink());
    }
    final state = widget.overlayState;
    final interceptLocalKeys =
        widget.interceptLocalKeysOverride ?? Platform.isWindows;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (node, event) {
        if (interceptLocalKeys) return KeyEventResult.handled;
        return KeyEventResult.ignored;
      },
      child: KeyboardListener(
        focusNode: _focusNode,
        autofocus: true,
        onKeyEvent: (event) {
          if (interceptLocalKeys) return;
          _handleKeyEvent(event);
        },
        child: Material(
        color: Colors.transparent,
        child: _isMediaFullscreenPreview
            ? OverlayFullscreenPreview(
                overlayState: state,
                hotkeys: _hotkeys,
                medias: _getCurrentStepMedias(),
                videoPlayerKey: _videoPlayerKey,
                scrollController: _scrollController,
                onToggleFullscreen: () =>
                    unawaited(exitFullscreenPreviewIfNeeded()),
              )
            : Opacity(
                opacity:
                    OverlayStateService.normalizeOpacity(state.overlayOpacity),
                child: Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF1B1E23),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: Colors.orange.withValues(alpha: 0.5),
                      width: 2,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.5),
                        blurRadius: 30,
                        spreadRadius: 5,
                      ),
                    ],
                  ),
                  child: Column(
                    children: [
                      OverlayTitleBar(
                        mapName: state.mapName ?? '未选择地图',
                        grenadeTitle: state.currentGrenade?.title ?? '',
                        navSpeedLevel: state.navSpeedLevel,
                        activeFilters: state.activeFilters,
                        hotkeys: _hotkeys,
                        onStartDrag: widget.onStartDrag,
                        onClose: () => unawaited(widget.onClose()),
                        onToggleFilter: state.toggleFilter,
                      ),
                      Expanded(child: _buildContent()),
                      OverlayFooter(
                        hasMap: state.hasMap,
                        currentGrenade: state.currentGrenade,
                        clusterIndex: state.currentClusterIndex,
                        clusterTotal: state.currentClusterGrenades.length,
                        currentStepIndex: state.currentStepIndex,
                        hotkeys: _hotkeys,
                        onPrevGrenade: state.prevGrenade,
                        onNextGrenade: state.nextGrenade,
                        onPrevStep: state.prevStep,
                        onNextStep: state.nextStep,
                      ),
                    ],
                  ),
                ),
              ),
        ),
      ),
    );
  }

  Widget _buildContent() {
    final state = widget.overlayState;
    if (!state.hasMap) {
      return const OverlayEmptyPrompt.noMap();
    }
    if (state.filteredGrenades.isEmpty) {
      return const OverlayEmptyPrompt.noGrenade();
    }

    return SingleChildScrollView(
      controller: _scrollController,
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          OverlayRadarMap(overlayState: state),
          const SizedBox(height: 16),
          if (state.isSnapConfirmed && state.currentGrenade != null) ...[
            OverlayMediaArea(
              medias: _getCurrentStepMedias(),
              isFullscreenPreview: _isMediaFullscreenPreview,
              videoPlayerKey: _videoPlayerKey,
            ),
            const SizedBox(height: 12),
            OverlayStepDescription(
              grenade: state.currentGrenade,
              currentStepIndex: state.currentStepIndex,
            ),
          ] else
            const OverlayNavigationHint(),
        ],
      ),
    );
  }

  void _handleKeyEvent(KeyEvent event) {
    final key = event.logicalKey;
    final keyboard = HardwareKeyboard.instance;
    final hasAlt = keyboard.isAltPressed;
    final hasCtrl = keyboard.isControlPressed;
    final hasShift = keyboard.isShiftPressed;
    final hasMeta = keyboard.isMetaPressed;

    if (event is KeyUpEvent) {
      final stopDirections = resolveOverlayStopNavigationDirections(
        _hotkeys,
        key,
        activeDirections: widget.overlayState.activeNavigationDirections,
        hasAlt: hasAlt,
        hasCtrl: hasCtrl,
        hasShift: hasShift,
        hasMeta: hasMeta,
      );
      for (final direction in stopDirections) {
        widget.overlayState.stopNavigation(direction);
      }
      return;
    }

    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return;
    if (isOverlayModifierKey(key)) return;

    final navDirection = resolveOverlayNavigationDirection(
      _hotkeys,
      key,
      hasAlt: hasAlt,
      hasCtrl: hasCtrl,
      hasShift: hasShift,
      hasMeta: hasMeta,
    );
    if (navDirection != null) {
      if (_isMediaFullscreenPreview) return;
      widget.overlayState.startNavigation(
        navDirection,
        useHeartbeat: false,
        isRepeat: event is KeyRepeatEvent,
      );
      return;
    }

    if (event is! KeyDownEvent) return;
    final action = resolveOverlayKeyDownAction(event, _hotkeys);
    if (action != null) {
      _executeAction(action);
    }
  }

  void _executeAction(HotkeyAction action) {
    final state = widget.overlayState;

    switch (action) {
      case HotkeyAction.hideOverlay:
      case HotkeyAction.toggleOverlay:
        unawaited(widget.onClose());
      case HotkeyAction.navigateUp:
        if (!_isMediaFullscreenPreview) {
          state.navigateDirection(NavigationDirection.up);
        }
      case HotkeyAction.navigateDown:
        if (!_isMediaFullscreenPreview) {
          state.navigateDirection(NavigationDirection.down);
        }
      case HotkeyAction.navigateLeft:
        if (!_isMediaFullscreenPreview) {
          state.navigateDirection(NavigationDirection.left);
        }
      case HotkeyAction.navigateRight:
        if (!_isMediaFullscreenPreview) {
          state.navigateDirection(NavigationDirection.right);
        }
      case HotkeyAction.prevGrenade:
        state.prevGrenade();
      case HotkeyAction.nextGrenade:
        state.nextGrenade();
      case HotkeyAction.prevStep:
        state.prevStep();
      case HotkeyAction.nextStep:
        state.nextStep();
      case HotkeyAction.toggleSmoke:
        state.toggleFilter(GrenadeType.smoke);
      case HotkeyAction.toggleFlash:
        state.toggleFilter(GrenadeType.flash);
      case HotkeyAction.toggleMolotov:
        state.toggleFilter(GrenadeType.molotov);
      case HotkeyAction.toggleHE:
        state.toggleFilter(GrenadeType.he);
      case HotkeyAction.toggleWallbang:
        state.toggleFilter(GrenadeType.wallbang);
      case HotkeyAction.togglePlayPause:
        _handleVideoToggle();
      case HotkeyAction.toggleMediaFullscreenPreview:
        unawaited(toggleMediaFullscreenPreview());
      case HotkeyAction.increaseNavSpeed:
        state.increaseNavSpeed();
        widget.onNavSpeedChanged?.call(state.navSpeedLevel);
      case HotkeyAction.decreaseNavSpeed:
        state.decreaseNavSpeed();
        widget.onNavSpeedChanged?.call(state.navSpeedLevel);
      case HotkeyAction.scrollUp:
        scrollContent(-300);
      case HotkeyAction.scrollDown:
        scrollContent(300);
    }
  }

  /// 滚动内容区域（公开方法，供 IPC 调用）。
  void scrollContent(double delta) {
    if (!_scrollController.hasClients) return;
    final newOffset = (_scrollController.offset + delta).clamp(
      0.0,
      _scrollController.position.maxScrollExtent,
    );
    _scrollController.animateTo(
      newOffset,
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
    );
  }

  List<OverlayMediaItem>? _getCurrentStepMedias() {
    final state = widget.overlayState;
    final grenade = state.currentGrenade;
    if (grenade == null) return null;

    final steps = grenade.steps;
    if (steps.isEmpty) return null;

    final currentStep = state.currentStepIndex < steps.length
        ? steps[state.currentStepIndex]
        : steps.first;

    return currentStep.medias;
  }

  bool get _canShowFullscreenPreview {
    final state = widget.overlayState;
    if (!state.hasMap || !state.isSnapConfirmed) return false;
    final medias = _getCurrentStepMedias();
    return medias != null && medias.isNotEmpty;
  }

  Future<void> toggleMediaFullscreenPreview() async {
    while (_fullscreenTransitionFuture != null) {
      try {
        await _fullscreenTransitionFuture;
      } catch (_) {}
    }
    if (!mounted) return;
    if (!_isMediaFullscreenPreview &&
        (!widget.isVisible || !_canShowFullscreenPreview)) {
      return;
    }

    final transition = _performToggleMediaFullscreenPreview();
    _fullscreenTransitionFuture = transition;
    var succeeded = false;
    try {
      succeeded = await transition;
    } finally {
      if (identical(_fullscreenTransitionFuture, transition)) {
        _fullscreenTransitionFuture = null;
      }
    }
    // 仅在切换成功后自检，避免失败时陷入无限异步递归
    if (succeeded &&
        mounted &&
        _isMediaFullscreenPreview &&
        (!widget.isVisible || !_canShowFullscreenPreview)) {
      unawaited(exitFullscreenPreviewIfNeeded());
    }
  }

  Future<bool> _performToggleMediaFullscreenPreview() async {
    if (_isMediaFullscreenPreview) {
      try {
        await windowManager.setFullScreen(false);
      } catch (e) {
        // 退出全屏失败时保留状态并返回 false，由外层中止重复递归
        debugPrint(
          '[OverlayWindow] Failed to exit media fullscreen preview: $e',
        );
        return false;
      }

      final prevBounds = _normalWindowBoundsBeforePreview;
      final prevBoundsDpr = _normalWindowBoundsDprBeforePreview;
      final prevSizeIndex = _sizeIndexBeforePreview;
      final currentSizeIndex = widget.overlayState.overlaySizeIndex;
      var restoreBounds = prevBounds;
      if (prevBounds != null &&
          prevSizeIndex != null &&
          prevSizeIndex != currentSizeIndex) {
        final nextSize = SettingsService.calculateSizePixels(currentSizeIndex);
        restoreBounds = Rect.fromLTWH(
          prevBounds.left,
          prevBounds.top,
          nextSize.$1,
          nextSize.$2,
        );
      }
      if (restoreBounds != null) {
        await _restoreWindowBoundsSafely(restoreBounds, prevBoundsDpr);
      }
      widget.overlayState.setFullscreenPreviewActive(false);
      widget.overlayState.setNavigationLocked(false);
      _normalWindowBoundsBeforePreview = null;
      _normalWindowBoundsDprBeforePreview = null;
      _sizeIndexBeforePreview = null;
      if (mounted) {
        setState(() {
          _isMediaFullscreenPreview = false;
        });
      } else {
        _isMediaFullscreenPreview = false;
      }
      final appliedSizeIndex =
          restoreBounds != null ? currentSizeIndex : prevSizeIndex;
      await _compensateOverlaySizeIfNeeded(appliedSizeIndex);
      return true;
    }

    // 隐藏态直接拦截进入全屏，避免不可见窗口抢占原生全屏状态
    if (!widget.isVisible || !_canShowFullscreenPreview) {
      return false;
    }

    final entrySizeIndex = widget.overlayState.overlaySizeIndex;
    try {
      _sizeIndexBeforePreview = entrySizeIndex;
      widget.overlayState.setFullscreenPreviewActive(true);
      _normalWindowBoundsDprBeforePreview ??= currentOverlayWindowDpr();
      _normalWindowBoundsBeforePreview ??= await windowManager.getBounds();
      if (!mounted || !widget.isVisible) {
        _resetFullscreenPreviewState();
        await _compensateOverlaySizeIfNeeded(entrySizeIndex);
        return false;
      }
      widget.overlayState.setNavigationLocked(true);
      await windowManager.setFullScreen(true);

      if (!mounted || !widget.isVisible) {
        // 异步等待原生全屏期间组件已卸载或不可见，回退全屏并恢复原窗口 bounds
        final savedNormalBounds = _normalWindowBoundsBeforePreview;
        final savedNormalBoundsDpr = _normalWindowBoundsDprBeforePreview;
        try {
          await windowManager.setFullScreen(false);
        } catch (e) {
          debugPrint(
            '[OverlayWindow] Failed to revert media fullscreen preview: $e',
          );
        }
        if (savedNormalBounds != null) {
          await _restoreWindowBoundsSafely(
            savedNormalBounds,
            savedNormalBoundsDpr,
          );
        }
        _resetFullscreenPreviewState();
        await _compensateOverlaySizeIfNeeded(entrySizeIndex);
        return false;
      }
      setState(() {
        _isMediaFullscreenPreview = true;
      });
      return true;
    } catch (e) {
      debugPrint(
        '[OverlayWindow] Failed to enter media fullscreen preview: $e',
      );
      _resetFullscreenPreviewState();
      if (mounted) {
        setState(() {
          _isMediaFullscreenPreview = false;
        });
      }
      await _compensateOverlaySizeIfNeeded(entrySizeIndex);
      return false;
    }
  }

  Future<void> _restoreWindowBoundsSafely(
    Rect restoreBounds,
    double? recordedDpr,
  ) async {
    try {
      final monitors = enumerateWindowsDisplayMonitors();
      if (monitors.isEmpty) {
        await windowManager.setBounds(restoreBounds);
        return;
      }
      final currentDpr = currentOverlayWindowDpr();
      final sourceDpr =
          (recordedDpr != null && recordedDpr.isFinite && recordedDpr > 0)
              ? recordedDpr
              : currentDpr;
      final normalized = normalizeOverlayPositionForStorage(
        logicalPosition: restoreBounds.topLeft,
        currentWindowDpr: sourceDpr,
        monitors: monitors,
      );
      final placement = resolveOverlayPlacement(
        normalizedPosition: normalized,
        logicalSize: restoreBounds.size,
        monitors: monitors,
        fallbackDpr: sourceDpr,
      );
      if (!placement.wasClamped) {
        await windowManager.setBounds(restoreBounds);
        return;
      }
      final safeBounds = Rect.fromLTWH(
        placement.physicalPosition.dx / currentDpr,
        placement.physicalPosition.dy / currentDpr,
        restoreBounds.width,
        restoreBounds.height,
      );
      await windowManager.setBounds(safeBounds);
      if ((placement.targetDpr - currentDpr).abs() > 0.001) {
        await Future<void>.delayed(Duration.zero);
        final postMoveDpr = currentOverlayWindowDpr();
        final scaleFactor = placement.targetDpr / postMoveDpr;
        await windowManager.setSize(Size(
          restoreBounds.width * scaleFactor,
          restoreBounds.height * scaleFactor,
        ));
        await windowManager.setPosition(Offset(
          placement.physicalPosition.dx / postMoveDpr,
          placement.physicalPosition.dy / postMoveDpr,
        ));
      }
    } catch (e) {
      debugPrint('[OverlayWindow] Failed to restore window bounds: $e');
    }
  }

  Future<void> _compensateOverlaySizeIfNeeded(int? expectedSizeIndex) async {
    if (!mounted) return;
    final latestSizeIndex = widget.overlayState.overlaySizeIndex;
    if (expectedSizeIndex != latestSizeIndex) {
      await widget.overlayState.setOverlaySize(latestSizeIndex);
    }
  }

  void _resetFullscreenPreviewState() {
    widget.overlayState.setFullscreenPreviewActive(false);
    widget.overlayState.setNavigationLocked(false);
    _normalWindowBoundsBeforePreview = null;
    _normalWindowBoundsDprBeforePreview = null;
    _sizeIndexBeforePreview = null;
    _isMediaFullscreenPreview = false;
  }
}
