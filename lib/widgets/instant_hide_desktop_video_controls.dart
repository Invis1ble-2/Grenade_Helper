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
    super.key,
  });

  final bool showPlayButton;
  final bool Function()? isHostActive;
  final ValueListenable<bool>? hostActiveListenable;

  @override
  State<StatefulWidget> createState() {
    return _InstantHideDesktopVideoControlsState();
  }
}

class _InstantHideDesktopVideoControlsState
    extends State<InstantHideDesktopVideoControls>
    with SingleTickerProviderStateMixin {
  static const double _barHeight = 48.0 * 1.5;
  static const double _marginSize = 5.0;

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
    _focusNode = FocusNode();
    notifier = Provider.of<PlayerNotifier>(context, listen: false);
    widget.hostActiveListenable?.addListener(_handleHostActiveChanged);
  }

  @override
  void didUpdateWidget(covariant InstantHideDesktopVideoControls oldWidget) {
    super.didUpdateWidget(oldWidget);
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
      oldController?.videoPlayerController.removeListener(_updateState);
      _cancelTimers();
      _chewieController = newChewieController;
      _controller = newChewieController.videoPlayerController;
      _initialize();
    }

    super.didChangeDependencies();
  }

  @override
  void dispose() {
    widget.hostActiveListenable?.removeListener(_handleHostActiveChanged);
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
    _controller?.removeListener(_updateState);
    _cancelTimers();
  }

  void _handleKeyPress(KeyEvent event) {
    if (!_canMutateNotifier || event is! KeyDownEvent) return;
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
      return chewieController.errorBuilder?.call(
            context,
            chewieController.videoPlayerController.value.errorDescription ??
                '视频播放出错',
          ) ??
          const Center(child: Icon(Icons.error, color: Colors.white, size: 42));
    }

    final hideStuff = notifier.hideStuff;
    final isFinished = _latestValue.position >= _latestValue.duration &&
        _latestValue.duration.inSeconds > 0;
    final showPlayButton = widget.showPlayButton && !_dragging && !hideStuff;

    return KeyboardListener(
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
            _focusNode.requestFocus();
            final wasPlaying = controller.value.isPlaying;
            _playPause();
            if (wasPlaying) {
              _cancelAndRestartTimer();
            }
          },
          child: AbsorbPointer(
            absorbing: hideStuff,
            child: Stack(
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
                      _focusNode.requestFocus();
                      _playPause();
                    },
                  ),
                Column(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: <Widget>[
                    if (_subtitleOn)
                      Transform.translate(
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
                    DesktopVideoBottomBar(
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
                            controller.value.isPlaying ||
                                _pausedBeforePossibleDrag;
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
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _onHitAreaTap() {
    if (!_canMutateNotifier || _dragging) return;
    _focusNode.requestFocus();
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
    if (!_canMutateNotifier) return;
    _cancelAndRestartTimer();
    if (_latestValue.volume == 0) {
      controller.setVolume(_latestVolume ?? 0.5);
    } else {
      _latestVolume = controller.value.volume;
      controller.setVolume(0.0);
    }
  }

  void _onSubtitleTap() {
    if (!_canMutateNotifier) return;
    setState(() => _subtitleOn = !_subtitleOn);
  }

  Future<void> _onOpenOptions() async {
    if (!_canMutateNotifier) return;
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
    _latestValue = controller.value;
    _subtitlesPosition = controller.value.position;
    _syncBufferingIndicator(getIsBuffering(controller));
    if (!_canMutateNotifier) return;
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
        if (shouldRequestFocus && targetChewie.isFullScreen) {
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
    if (!_canMutateNotifier) return;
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
  }

  void _seekRelative(Duration relativeSeek) {
    if (!_canMutateNotifier) return;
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
