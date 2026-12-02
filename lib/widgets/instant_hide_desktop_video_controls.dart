// ignore_for_file: implementation_imports

import 'dart:async';

import 'package:chewie/src/chewie_player.dart';
import 'package:chewie/src/helpers/utils.dart';
import 'package:chewie/src/material/widgets/options_dialog.dart';
import 'package:chewie/src/material/widgets/playback_speed_dialog.dart';
import 'package:chewie/src/models/option_item.dart';
import 'package:chewie/src/notifiers/index.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';

import 'video_controls/desktop_video_bottom_bar.dart';
import 'video_controls/desktop_video_overlays.dart';

/// 开始播放时立即隐藏上下控制栏的定制桌面视频控件。
class InstantHideDesktopVideoControls extends StatefulWidget {
  const InstantHideDesktopVideoControls({
    this.showPlayButton = true,
    this.isHostActive,
    this.hostActiveListenable,
    this.isFullScreenTransitioning,
    this.enableKeyboardShortcuts = true,
    super.key,
  });

  final bool showPlayButton;
  final bool Function()? isHostActive;
  final ValueListenable<bool>? hostActiveListenable;
  final bool Function()? isFullScreenTransitioning;
  final bool enableKeyboardShortcuts;

  @override
  State<StatefulWidget> createState() {
    return _InstantHideDesktopVideoControlsState();
  }
}

class _FullScreenTransitionGuard {
  ModalRoute<dynamic>? inlineRoute;
  ModalRoute<dynamic>? activeFullScreenRoute;
  Animation<double>? _trackedAnimation;
  AnimationStatusListener? _animationListener;
  int activeWidgetCount = 0;
  bool isEntering = false;
  bool isExiting = false;
  Timer? _fallbackTimer;

  void _clearFallback() {
    _fallbackTimer?.cancel();
    _fallbackTimer = null;
  }

  void _armFallback(VoidCallback onTimeout) {
    _clearFallback();
    _fallbackTimer = Timer(const Duration(milliseconds: 450), onTimeout);
  }

  void _detachAnimationListener() {
    final listener = _animationListener;
    if (listener != null) {
      _trackedAnimation?.removeStatusListener(listener);
    }
    _animationListener = null;
    _trackedAnimation = null;
  }

  void attachRoute(ChewieController chewie, ModalRoute<dynamic>? route) {
    if (route == null) return;
    if (!chewie.isFullScreen) {
      if (activeFullScreenRoute == null) {
        inlineRoute = route;
      }
      return;
    }
    if (identical(route, inlineRoute) ||
        identical(route, activeFullScreenRoute)) {
      return;
    }

    _detachAnimationListener();
    activeFullScreenRoute = route;
    final anim = route.animation;
    if (anim != null) {
      void onStatusChanged(AnimationStatus status) {
        if (!identical(activeFullScreenRoute, route)) return;
        if (status == AnimationStatus.forward) {
          isEntering = true;
        } else if (status == AnimationStatus.completed) {
          isEntering = false;
          if (!isExiting) _clearFallback();
        } else if (status == AnimationStatus.reverse ||
            status == AnimationStatus.dismissed) {
          isEntering = false;
          isExiting = true;
        }
      }

      _trackedAnimation = anim;
      _animationListener = onStatusChanged;
      anim.addStatusListener(onStatusChanged);
      onStatusChanged(anim.status);
    } else {
      isEntering = false;
      _clearFallback();
    }

    route.completed.whenComplete(() {
      if (identical(activeFullScreenRoute, route)) {
        _detachAnimationListener();
        activeFullScreenRoute = null;
        isEntering = false;
        isExiting = false;
        _clearFallback();
      }
      scheduleMicrotask(() {
        if (activeWidgetCount > 0 &&
            activeFullScreenRoute == null &&
            chewie.isFullScreen) {
          chewie.exitFullScreen();
        }
      });
    });
  }

  bool isTransitioning(ChewieController chewie) {
    if (isEntering || isExiting) return true;
    final route = activeFullScreenRoute;
    if (route == null) return false;
    if (!chewie.isFullScreen) return true;
    final status = route.animation?.status;
    if (status == AnimationStatus.forward ||
        status == AnimationStatus.reverse ||
        status == AnimationStatus.dismissed) {
      return true;
    }
    return route.isActive && !route.isCurrent;
  }

  void beginEnter(ModalRoute<dynamic>? currentRoute) {
    if (currentRoute != null) {
      inlineRoute = currentRoute;
    }
    isEntering = true;
    _armFallback(() {
      isEntering = false;
      _fallbackTimer = null;
    });
  }

  void beginExit(ChewieController chewie, ModalRoute<dynamic>? currentRoute) {
    isEntering = false;
    isExiting = true;
    if (activeFullScreenRoute == null &&
        currentRoute != null &&
        !identical(currentRoute, inlineRoute)) {
      attachRoute(chewie, currentRoute);
    }
    _armFallback(() {
      isExiting = false;
      _fallbackTimer = null;
    });
  }

  void dispose() {
    _clearFallback();
    _detachAnimationListener();
    activeFullScreenRoute = null;
    inlineRoute = null;
    isEntering = false;
    isExiting = false;
  }
}

class _InstantHideDesktopVideoControlsState
    extends State<InstantHideDesktopVideoControls>
    with SingleTickerProviderStateMixin {
  static const double _barHeight = 48.0 * 1.5;
  static const double _marginSize = 5.0;
  static final Expando<_FullScreenTransitionGuard> _fullScreenGuards =
      Expando<_FullScreenTransitionGuard>();

  static _FullScreenTransitionGuard _guardFor(ChewieController controller) {
    return _fullScreenGuards[controller] ??= _FullScreenTransitionGuard();
  }

  late PlayerNotifier notifier;
  late VideoPlayerValue _latestValue;
  double? _latestVolume;
  Timer? _hideTimer;
  Timer? _initTimer;
  Duration _subtitlesPosition = Duration.zero;
  bool _subtitleOn = false;
  Timer? _showAfterExpandCollapseTimer;
  bool _dragging = false;
  bool _displayTapped = false;
  Timer? _bufferingDisplayTimer;
  bool _displayBufferingIndicator = false;
  bool _wasPlaying = false;
  bool _wasFullScreen = false;
  bool _suppressInstantHideOnResume = false;
  bool _pausedBeforePossibleDrag = false;

  VideoPlayerController? _controller;
  ChewieController? _chewieController;
  late final FocusNode _focusNode;
  final Set<ModalRoute<dynamic>> _activeModalRoutes = <ModalRoute<dynamic>>{};

  VideoPlayerController get controller => _controller!;
  ChewieController get chewieController => _chewieController!;
  bool get _canMutateNotifier =>
      mounted &&
      (widget.hostActiveListenable?.value ?? true) &&
      (widget.isHostActive?.call() ?? true);

  bool get _isOnCurrentRoute {
    final route = ModalRoute.of(context);
    return route == null || (route.isActive && route.isCurrent);
  }

  void _setHideStuff(bool value) {
    if (!_canMutateNotifier) return;
    notifier.hideStuff = value;
  }

  void _trackModalRoute(BuildContext sheetContext) {
    final route = ModalRoute.of(sheetContext);
    if (route == null || !_activeModalRoutes.add(route)) return;
    route.completed.whenComplete(() => _activeModalRoutes.remove(route));
  }

  void _dismissActiveModalRoutes({required bool defer}) {
    if (_activeModalRoutes.isEmpty) return;
    final routes = _activeModalRoutes.toList(growable: false);
    void dismiss() {
      for (final route in routes.reversed) {
        if (!route.isActive) continue;
        final navigator = route.navigator;
        if (navigator == null || !navigator.mounted) continue;
        if (route.isCurrent) {
          navigator.pop();
        } else {
          navigator.removeRoute(route);
        }
      }
    }

    if (defer) {
      Timer.run(dismiss);
    } else {
      dismiss();
    }
  }

  void _handleHostActiveChanged() {
    if (_canMutateNotifier) return;
    _cancelTimers();
    final isLockedPhase = SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks;
    _dismissActiveModalRoutes(defer: isLockedPhase);
    if (!mounted) return;
    if (isLockedPhase) {
      scheduleMicrotask(() {
        if (mounted) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode(
      canRequestFocus: widget.enableKeyboardShortcuts,
      skipTraversal: !widget.enableKeyboardShortcuts,
    );
    notifier = Provider.of<PlayerNotifier>(context, listen: false);
    widget.hostActiveListenable?.addListener(_handleHostActiveChanged);
  }

  @override
  void didUpdateWidget(covariant InstantHideDesktopVideoControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enableKeyboardShortcuts != widget.enableKeyboardShortcuts) {
      _focusNode.canRequestFocus = widget.enableKeyboardShortcuts;
      _focusNode.skipTraversal = !widget.enableKeyboardShortcuts;
      if (!widget.enableKeyboardShortcuts && _focusNode.hasFocus) {
        _focusNode.unfocus();
      }
    }
    if (oldWidget.hostActiveListenable != widget.hostActiveListenable) {
      oldWidget.hostActiveListenable?.removeListener(_handleHostActiveChanged);
      widget.hostActiveListenable?.addListener(_handleHostActiveChanged);
      _handleHostActiveChanged();
    }
  }

  @override
  void didChangeDependencies() {
    final oldController = _chewieController;
    final newChewieController = ChewieController.of(context);

    if (oldController != newChewieController) {
      _releaseGuardWidget(oldController);
      oldController?.removeListener(_handleChewieChanged);
      oldController?.videoPlayerController.removeListener(_updateState);
      _cancelTimers();
      _chewieController = newChewieController;
      _controller = newChewieController.videoPlayerController;
      _guardFor(newChewieController).activeWidgetCount++;
      _initialize();
    }
    _guardFor(newChewieController).attachRoute(
      newChewieController,
      ModalRoute.of(context),
    );

    super.didChangeDependencies();
  }

  void _releaseGuardWidget(ChewieController? controller) {
    if (controller == null) return;
    final guard = _fullScreenGuards[controller];
    if (guard == null) return;
    if (guard.activeWidgetCount > 0) {
      guard.activeWidgetCount--;
    }
    if (guard.activeWidgetCount <= 0) {
      guard.dispose();
    }
  }

  @override
  void dispose() {
    widget.hostActiveListenable?.removeListener(_handleHostActiveChanged);
    _releaseGuardWidget(_chewieController);
    _dispose();
    _dismissActiveModalRoutes(defer: true);
    _focusNode.dispose();
    super.dispose();
  }

  void _cancelTimers() {
    _hideTimer?.cancel();
    _hideTimer = null;
    _initTimer?.cancel();
    _initTimer = null;
    _showAfterExpandCollapseTimer?.cancel();
    _showAfterExpandCollapseTimer = null;
    _bufferingDisplayTimer?.cancel();
    _bufferingDisplayTimer = null;
  }

  void _dispose() {
    _chewieController?.removeListener(_handleChewieChanged);
    _controller?.removeListener(_updateState);
    _cancelTimers();
  }

  void _handleChewieChanged() {
    if (!_canMutateNotifier || _chewieController == null) return;
    final isFullScreen = _chewieController!.isFullScreen;
    if (isFullScreen == _wasFullScreen) return;
    _wasFullScreen = isFullScreen;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      scheduleMicrotask(() {
        if (mounted && _canMutateNotifier) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  void _handleKeyPress(KeyEvent event) {
    if (!widget.enableKeyboardShortcuts ||
        !_canMutateNotifier ||
        event is! KeyDownEvent) {
      return;
    }
    if (_latestValue.hasError) {
      if (event.logicalKey == LogicalKeyboardKey.escape &&
          chewieController.isFullScreen) {
        _onExpandCollapse();
      }
      return;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.space:
        _playPause();
      case LogicalKeyboardKey.arrowRight:
        _seekRelative(const Duration(seconds: 10));
      case LogicalKeyboardKey.arrowLeft:
        _seekRelative(const Duration(seconds: -10));
      case LogicalKeyboardKey.escape:
        if (chewieController.isFullScreen) {
          _onExpandCollapse();
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    // 宿主失活后立即卸载控件与进度条手势子树，不再触碰已销毁控制器或共享 Notifier
    if (!_canMutateNotifier) {
      return const SizedBox.shrink();
    }

    if (_latestValue.hasError) {
      final errorControls = _buildErrorControls(context);
      return widget.enableKeyboardShortcuts
          ? errorControls
          : ExcludeFocus(child: errorControls);
    }

    final hideStuff = notifier.hideStuff;
    final isFinished = _latestValue.position >= _latestValue.duration &&
        _latestValue.duration.inSeconds > 0;
    final showPlayButton = widget.showPlayButton && !_dragging && !hideStuff;

    final controls = KeyboardListener(
      focusNode: _focusNode,
      onKeyEvent: _handleKeyPress,
      child: MouseRegion(
        onHover: (_) {
          if (!_canMutateNotifier) return;
          _cancelAndRestartTimer();
        },
        child: GestureDetector(
          onTap: () {
            if (!_canMutateNotifier) return;
            if (widget.enableKeyboardShortcuts) {
              _focusNode.requestFocus();
            }
            final wasPlaying = controller.value.isPlaying;
            _playPause();
            if (wasPlaying) {
              _cancelAndRestartTimer();
            }
          },
          child: AbsorbPointer(
            absorbing: hideStuff,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final maxWidth = constraints.maxWidth;
                final maxHeight = constraints.maxHeight;
                final targetBarHeight =
                    _barHeight + (chewieController.isFullScreen ? 20.0 : 0.0);
                final isConstrained = (maxWidth.isFinite && maxWidth < 280) ||
                    (maxHeight.isFinite && maxHeight < targetBarHeight);
                if (!isConstrained) {
                  return _buildStandardControlsStack(
                    context,
                    hideStuff: hideStuff,
                    isFinished: isFinished,
                    showPlayButton: showPlayButton,
                  );
                }
                if ((maxWidth.isFinite && maxWidth <= 0) ||
                    (maxHeight.isFinite && maxHeight <= 0)) {
                  return const SizedBox.shrink();
                }
                return _buildConstrainedControlsStack(
                  context,
                  maxWidth: maxWidth,
                  maxHeight: maxHeight,
                  targetBarHeight: targetBarHeight,
                  hideStuff: hideStuff,
                  isFinished: isFinished,
                  showPlayButton: showPlayButton,
                );
              },
            ),
          ),
        ),
      ),
    );
    return widget.enableKeyboardShortcuts
        ? controls
        : ExcludeFocus(child: controls);
  }

  Widget _buildErrorControls(BuildContext context) {
    return KeyboardListener(
      focusNode: _focusNode,
      onKeyEvent: _handleKeyPress,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) {
          if (widget.enableKeyboardShortcuts &&
              _canMutateNotifier &&
              !_focusNode.hasFocus) {
            _focusNode.requestFocus();
          }
        },
        child: LayoutBuilder(
          builder: (context, constraints) {
            final maxWidth = constraints.maxWidth;
            final maxHeight = constraints.maxHeight;
            if ((maxWidth.isFinite && maxWidth <= 0) ||
                (maxHeight.isFinite && maxHeight <= 0)) {
              return const SizedBox.shrink();
            }
            final errorWidget = chewieController.errorBuilder?.call(
                  context,
                  chewieController
                          .videoPlayerController.value.errorDescription ??
                      '视频播放出错',
                ) ??
                const Center(
                  child: Icon(Icons.error, color: Colors.white, size: 42),
                );
            final showFullScreenExitBar =
                chewieController.isFullScreen && chewieController.allowFullScreen;
            if (!showFullScreenExitBar) {
              return errorWidget;
            }
            const targetBarHeight = _barHeight + 20.0;
            final bottomBar = ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: maxHeight.isFinite ? maxHeight : targetBarHeight,
              ),
              child: _buildBottomBar(false),
            );
            if (maxHeight.isFinite && maxHeight < targetBarHeight + 48) {
              return Stack(
                children: [
                  Positioned.fill(child: Center(child: errorWidget)),
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: bottomBar,
                  ),
                ],
              );
            }
            return Column(
              children: [
                Expanded(child: errorWidget),
                bottomBar,
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildStandardControlsStack(
    BuildContext context, {
    required bool hideStuff,
    required bool isFinished,
    required bool showPlayButton,
  }) {
    return Stack(
      children: [
        if (_displayBufferingIndicator)
          _chewieController?.bufferingBuilder?.call(context) ??
              const Center(child: CircularProgressIndicator())
        else
          DesktopVideoHitArea(
            isPlaying: controller.value.isPlaying,
            isFinished: isFinished,
            showPlayButton: showPlayButton,
            onTap: _onHitAreaTap,
            onPressed: () {
              if (!_canMutateNotifier) return;
              if (widget.enableKeyboardShortcuts) {
                _focusNode.requestFocus();
              }
              _playPause();
            },
          ),
        Column(
          mainAxisAlignment: MainAxisAlignment.end,
          children: <Widget>[
            if (_subtitleOn)
              Flexible(
                child: Transform.translate(
                  offset: Offset(
                    0.0,
                    hideStuff ? _barHeight * 0.8 : 0.0,
                  ),
                  child: DesktopVideoSubtitleOverlay(
                    subtitles: chewieController.subtitle!,
                    position: _subtitlesPosition,
                    marginSize: _marginSize,
                    subtitleBuilder: chewieController.subtitleBuilder,
                  ),
                ),
              ),
            _buildBottomBar(hideStuff),
          ],
        ),
      ],
    );
  }

  Widget _buildConstrainedControlsStack(
    BuildContext context, {
    required double maxWidth,
    required double maxHeight,
    required double targetBarHeight,
    required bool hideStuff,
    required bool isFinished,
    required bool showPlayButton,
  }) {
    final centerOverlay = _displayBufferingIndicator
        ? (_chewieController?.bufferingBuilder?.call(context) ??
            const Center(child: CircularProgressIndicator()))
        : DesktopVideoHitArea(
            isPlaying: controller.value.isPlaying,
            isFinished: isFinished,
            showPlayButton: showPlayButton,
            onTap: _onHitAreaTap,
            onPressed: () {
              if (!_canMutateNotifier) return;
              if (widget.enableKeyboardShortcuts) {
                _focusNode.requestFocus();
              }
              _playPause();
            },
          );
    final needsScaleHitArea = (maxWidth.isFinite && maxWidth < 56) ||
        (maxHeight.isFinite && maxHeight < 56);
    final showSubtitle =
        _subtitleOn && (!maxHeight.isFinite || maxHeight >= targetBarHeight);

    return ClipRect(
      child: SizedBox(
        width: maxWidth.isFinite ? maxWidth : null,
        height: maxHeight.isFinite ? maxHeight : null,
        child: Stack(
          children: [
            if (needsScaleHitArea)
              Positioned.fill(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: SizedBox(width: 56, height: 56, child: centerOverlay),
                ),
              )
            else
              centerOverlay,
            Column(
              mainAxisAlignment: MainAxisAlignment.end,
              children: <Widget>[
                if (showSubtitle)
                  Flexible(
                    child: Transform.translate(
                      offset: Offset(
                        0.0,
                        hideStuff ? _barHeight * 0.8 : 0.0,
                      ),
                      child: DesktopVideoSubtitleOverlay(
                        subtitles: chewieController.subtitle!,
                        position: _subtitlesPosition,
                        marginSize: _marginSize,
                        subtitleBuilder: chewieController.subtitleBuilder,
                      ),
                    ),
                  ),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: maxHeight.isFinite ? maxHeight : targetBarHeight,
                  ),
                  child: _buildBottomBar(hideStuff),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBottomBar(bool hideStuff) {
    return DesktopVideoBottomBar(
      barHeight: _barHeight,
      hideStuff: hideStuff,
      chewieController: chewieController,
      controller: controller,
      latestValue: _latestValue,
      subtitleOn: _subtitleOn,
      onPlayPause: _playPause,
      onToggleMute: _onToggleMute,
      onToggleSubtitle: _onSubtitleTap,
      onOpenOptions: _onOpenOptions,
      onExpandCollapse: _onExpandCollapse,
      onDragStart: () {
        if (!_canMutateNotifier) return;
        final wasPlayingBeforeDrag =
            controller.value.isPlaying || _pausedBeforePossibleDrag;
        _pausedBeforePossibleDrag = false;
        setState(() {
          _dragging = true;
          _suppressInstantHideOnResume = wasPlayingBeforeDrag;
        });
        _hideTimer?.cancel();
      },
      onDragUpdate: () => _hideTimer?.cancel(),
      onDragEnd: () {
        if (!_canMutateNotifier) return;
        setState(() => _dragging = false);
        _startHideTimer();
      },
      onDragCancel: () {
        if (!_canMutateNotifier ||
            (!_dragging && !_suppressInstantHideOnResume)) {
          return;
        }
        setState(() {
          _dragging = false;
          _suppressInstantHideOnResume = false;
        });
        _startHideTimer();
      },
    );
  }

  void _onHitAreaTap() {
    if (!_canMutateNotifier || _dragging) return;
    if (widget.enableKeyboardShortcuts) {
      _focusNode.requestFocus();
    }
    if (!_latestValue.isPlaying) {
      _playPause();
      if (_canMutateNotifier) {
        setState(() => _setHideStuff(true));
      }
      return;
    }
    if (_chewieController?.pauseOnBackgroundTap ?? false) {
      _playPause();
      _cancelAndRestartTimer();
      return;
    }
    if (_displayTapped) {
      _suppressInstantHideOnResume = false;
      setState(() => _setHideStuff(true));
    } else {
      _cancelAndRestartTimer();
    }
  }

  void _onToggleMute() {
    if (!_canMutateNotifier || _latestValue.hasError) return;
    _cancelAndRestartTimer();
    if (_latestValue.volume == 0) {
      controller.setVolume(_latestVolume ?? 0.5);
    } else {
      _latestVolume = controller.value.volume;
      controller.setVolume(0.0);
    }
  }

  void _onSubtitleTap() {
    if (!_canMutateNotifier || _latestValue.hasError) return;
    setState(() => _subtitleOn = !_subtitleOn);
  }

  Future<void> _onOpenOptions() async {
    if (!_canMutateNotifier || _latestValue.hasError) return;
    final options = <OptionItem>[
      OptionItem(
        onTap: (sheetContext) async {
          if (!_canMutateNotifier) return;
          final route = ModalRoute.of(sheetContext);
          if (route != null && (!route.isActive || !route.isCurrent)) return;
          Navigator.pop(sheetContext);
          if (!_canMutateNotifier) return;
          _onSpeedButtonTap();
        },
        iconData: Icons.speed,
        title: chewieController.optionsTranslation?.playbackSpeedButtonText ??
            'Playback speed',
      ),
    ];

    final extraOptions = chewieController.additionalOptions?.call(context);
    if (extraOptions != null && extraOptions.isNotEmpty) {
      options.addAll(extraOptions);
    }

    _hideTimer?.cancel();
    if (chewieController.optionsBuilder != null) {
      await chewieController.optionsBuilder!(context, options);
    } else {
      await showModalBottomSheet<OptionItem>(
        context: context,
        isScrollControlled: true,
        useRootNavigator: chewieController.useRootNavigator,
        builder: (sheetContext) {
          _trackModalRoute(sheetContext);
          if (!_canMutateNotifier) {
            _dismissActiveModalRoutes(defer: true);
            return const SizedBox.shrink();
          }
          return OptionsDialog(
            options: options,
            cancelButtonText:
                chewieController.optionsTranslation?.cancelButtonText,
          );
        },
      );
    }

    if (!_canMutateNotifier) return;
    if (controller.value.isPlaying && !_dragging) {
      _startHideTimer();
    }
  }

  Future<void> _onSpeedButtonTap() async {
    if (!_canMutateNotifier) return;
    _hideTimer?.cancel();

    final chosenSpeed = await showModalBottomSheet<double>(
      context: context,
      isScrollControlled: true,
      useRootNavigator: chewieController.useRootNavigator,
      builder: (sheetContext) {
        _trackModalRoute(sheetContext);
        if (!_canMutateNotifier) {
          _dismissActiveModalRoutes(defer: true);
          return const SizedBox.shrink();
        }
        return PlaybackSpeedDialog(
          speeds: chewieController.playbackSpeeds,
          selected: _latestValue.playbackSpeed,
        );
      },
    );

    if (!_canMutateNotifier) return;
    if (chosenSpeed != null) {
      controller.setPlaybackSpeed(chosenSpeed);
    }

    if (controller.value.isPlaying && !_dragging) {
      _startHideTimer();
    }
  }

  void _cancelAndRestartTimer() {
    if (!_canMutateNotifier) return;
    _hideTimer?.cancel();
    _startHideTimer();

    setState(() {
      _setHideStuff(false);
      _displayTapped = true;
    });
  }

  void _syncBufferingIndicator(bool buffering) {
    if (chewieController.progressIndicatorDelay != null) {
      if (buffering) {
        _bufferingDisplayTimer ??= Timer(
          chewieController.progressIndicatorDelay!,
          _bufferingTimerTimeout,
        );
      } else {
        _bufferingDisplayTimer?.cancel();
        _bufferingDisplayTimer = null;
        _displayBufferingIndicator = false;
      }
    } else {
      _displayBufferingIndicator = buffering;
    }
  }

  void _initialize() {
    _subtitleOn = chewieController.showSubtitles &&
        (chewieController.subtitle?.isNotEmpty ?? false);
    _wasPlaying = controller.value.isPlaying;
    _wasFullScreen = chewieController.isFullScreen;
    _latestValue = controller.value;
    _subtitlesPosition = controller.value.position;
    _syncBufferingIndicator(getIsBuffering(controller));
    if (!_canMutateNotifier) return;
    chewieController.addListener(_handleChewieChanged);
    controller.addListener(_updateState);

    final shouldHide = controller.value.isPlaying || chewieController.autoPlay;
    final shouldRequestFocus = chewieController.isFullScreen;
    if (shouldHide) {
      _hideTimer?.cancel();
    }
    if (shouldRequestFocus || shouldHide) {
      final targetChewie = chewieController;
      final targetController = controller;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_canMutateNotifier ||
            _chewieController != targetChewie ||
            _controller != targetController) {
          return;
        }
        if (widget.enableKeyboardShortcuts &&
            shouldRequestFocus &&
            targetChewie.isFullScreen &&
            _isOnCurrentRoute) {
          _focusNode.requestFocus();
        }
        if (shouldHide &&
            (targetController.value.isPlaying || targetChewie.autoPlay)) {
          const target = true;
          if (notifier.hideStuff != target) {
            setState(() => _setHideStuff(target));
          }
        }
      });
    }

    if (chewieController.showControlsOnInitialize) {
      _initTimer?.cancel();
      _initTimer = Timer(const Duration(milliseconds: 200), () {
        if (!_canMutateNotifier) return;
        if (controller.value.isPlaying) return;
        setState(() => _setHideStuff(false));
      });
    }
  }

  void _onExpandCollapse() {
    if (!_canMutateNotifier) return;
    final currentRoute = ModalRoute.of(context);
    if (currentRoute != null &&
        (!currentRoute.isActive || !currentRoute.isCurrent)) {
      return;
    }
    final guard = _guardFor(chewieController);
    guard.attachRoute(chewieController, currentRoute);
    if ((widget.isFullScreenTransitioning?.call() ?? false) ||
        guard.isTransitioning(chewieController)) {
      return;
    }
    if (chewieController.isFullScreen) {
      guard.beginExit(chewieController, currentRoute);
    } else {
      guard.beginEnter(currentRoute);
    }
    setState(() => _setHideStuff(true));
    chewieController.toggleFullScreen();

    _showAfterExpandCollapseTimer?.cancel();
    _showAfterExpandCollapseTimer = Timer(
      const Duration(milliseconds: 300),
      () {
        if (!_canMutateNotifier) return;
        _cancelAndRestartTimer();
      },
    );
  }

  void _playPause() {
    if (!_canMutateNotifier || _latestValue.hasError) return;
    if (controller.value.isPlaying) {
      _suppressInstantHideOnResume = false;
      setState(() => _setHideStuff(false));
      _hideTimer?.cancel();
      controller.pause();
      return;
    }

    _hideTimer?.cancel();
    _suppressInstantHideOnResume = false;
    setState(() {
      _setHideStuff(true);
      _displayTapped = false;
    });

    if (!controller.value.isInitialized) {
      controller.initialize().then((_) {
        if (!_canMutateNotifier) return;
        controller.play();
      });
    } else {
      controller.play();
    }
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    if (!_canMutateNotifier || _dragging || !controller.value.isPlaying) {
      return;
    }
    final hideControlsTimer = chewieController.hideControlsTimer.isNegative
        ? ChewieController.defaultHideControlsTimer
        : chewieController.hideControlsTimer;
    _hideTimer = Timer(hideControlsTimer, () {
      if (!_canMutateNotifier || _dragging || !controller.value.isPlaying) {
        return;
      }
      setState(() => _setHideStuff(true));
    });
  }

  void _bufferingTimerTimeout() {
    if (!_canMutateNotifier) return;
    _displayBufferingIndicator = true;
    setState(() {});
  }

  void _updateState() {
    if (!_canMutateNotifier) return;

    final buffering = getIsBuffering(controller);
    final isPlaying = controller.value.isPlaying;
    final startedPlaying = !_wasPlaying && isPlaying;
    final stoppedPlaying = _wasPlaying && !isPlaying;

    if (stoppedPlaying) {
      _hideTimer?.cancel();
      _pausedBeforePossibleDrag = true;
      scheduleMicrotask(() => _pausedBeforePossibleDrag = false);
    } else if (isPlaying) {
      _pausedBeforePossibleDrag = false;
    }

    _syncBufferingIndicator(buffering);

    _wasPlaying = isPlaying;

    var shouldStartHideTimer = false;
    setState(() {
      _latestValue = controller.value;
      _subtitlesPosition = controller.value.position;
      if (stoppedPlaying) {
        _setHideStuff(false);
      }
      // 刚起播时立即隐藏，拖拽进度条恢复播放时保持显示并交由延时器隐藏
      if (startedPlaying) {
        if (_dragging || _suppressInstantHideOnResume) {
          _suppressInstantHideOnResume = false;
          shouldStartHideTimer = !_dragging;
        } else {
          _setHideStuff(true);
        }
      }
    });
    if (shouldStartHideTimer) {
      _startHideTimer();
    }
    if (controller.value.hasError && chewieController.isFullScreen) {
      final targetChewie = chewieController;
      final targetController = controller;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (widget.enableKeyboardShortcuts &&
            _canMutateNotifier &&
            _chewieController == targetChewie &&
            _controller == targetController &&
            targetChewie.isFullScreen &&
            _isOnCurrentRoute &&
            !_focusNode.hasFocus) {
          _focusNode.requestFocus();
        }
      });
    }
  }

  void _seekRelative(Duration relativeSeek) {
    if (!_canMutateNotifier || _latestValue.hasError) return;
    _cancelAndRestartTimer();
    final position = _latestValue.position + relativeSeek;
    final duration = _latestValue.duration;

    if (position < Duration.zero) {
      controller.seekTo(Duration.zero);
    } else if (position > duration) {
      controller.seekTo(duration);
    } else {
      controller.seekTo(position);
    }
  }
}
