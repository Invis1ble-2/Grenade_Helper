// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:io';

import 'package:chewie/chewie.dart';
import 'package:chewie/src/material/widgets/playback_speed_dialog.dart';
import 'package:chewie/src/notifiers/index.dart';
import 'package:chewie/src/player_with_controls.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';

import '../../services/media_handle_service.dart';
import '../../services/settings_service.dart';
import '../../widgets/instant_hide_desktop_video_controls.dart';

/// 道具与悬浮窗共用的视频播放组件。
class VideoPlayerWidget extends StatefulWidget {
  final File file;
  final bool allowFullScreen;
  final bool enableKeyboardShortcuts;

  const VideoPlayerWidget({
    super.key,
    required this.file,
    this.allowFullScreen = true,
    this.enableKeyboardShortcuts = true,
  });

  @override
  State<VideoPlayerWidget> createState() => VideoPlayerWidgetState();
}

/// 视频播放组件状态，向外部暴露播放控制并接入文件句柄释放服务。
class VideoPlayerWidgetState extends State<VideoPlayerWidget>
    with AutomaticKeepAliveClientMixin<VideoPlayerWidget> {
  VideoPlayerController? _videoController;
  ChewieController? _chewieController;
  NavigatorState? _rootNavigator;
  ModalRoute<dynamic>? _fullScreenRoute;
  final Set<ModalRoute<dynamic>> _activeFullScreenRoutes =
      <ModalRoute<dynamic>>{};
  final Map<ModalRoute<dynamic>, AnimationStatusListener>
      _fullScreenAnimListeners = {};
  bool _isFullScreenTransitioning = false;
  final Map<ModalRoute<dynamic>, ValueNotifier<bool>>
      _fullScreenClosingNotifiers = {};
  final Map<ValueNotifier<bool>, int> _closingNotifierRefCounts = {};
  final Set<ModalRoute<dynamic>> _pendingAutoPopRoutes = {};
  final Set<ModalRoute<dynamic>> _activeOptionRoutes = {};
  final Expando<bool> _disposedActiveNotifiers = Expando<bool>();
  ValueNotifier<bool>? _controllerActiveNotifier;
  final Object _pendingMediaHandleToken = Object();
  String? _inflightInitPath;
  Future<void>? _inflightInitFuture;
  String? _activeControllerPath;
  String? _disposingControllerPath;
  bool _wasControllerFullScreen = false;
  Future<void>? _activeDisposeFuture;
  Future<void>? _activeRetryFuture;
  String? _errorMessage;
  int _initGeneration = 0;
  Future<void>? _initFuture;
  bool _released = false;
  bool _disposed = false;

  @override
  bool get wantKeepAlive => _chewieController?.isFullScreen == true;

  @override
  void initState() {
    super.initState();
    _registerMediaHandle(widget.file.path);
    _initFuture = _initVideo(generation: ++_initGeneration);
  }

  void _registerMediaHandle(String path, {Object? token}) {
    MediaHandleService.register(
      token ?? this,
      path,
      () => _releaseForDeletion(path),
    );
  }

  void _onChewieControllerChanged() {
    final isFullScreen = _chewieController?.isFullScreen == true;
    if (isFullScreen == _wasControllerFullScreen) return;
    _wasControllerFullScreen = isFullScreen;
    if (mounted && !_disposed) {
      updateKeepAlive();
    }
  }

  bool get _isFullScreenTransitionLocked {
    if (_isFullScreenTransitioning) return true;
    if (_activeFullScreenRoutes.length > 1) return true;
    final route = _fullScreenRoute;
    if (route == null) return _activeFullScreenRoutes.isNotEmpty;
    if (_chewieController?.isFullScreen != true) return true;
    final status = route.animation?.status;
    if (status == AnimationStatus.forward ||
        status == AnimationStatus.reverse ||
        status == AnimationStatus.dismissed) {
      return true;
    }
    return route.isActive && !route.isCurrent;
  }

  void _trackFullScreenRoute(ModalRoute<dynamic> route) {
    final isNewRoute = _activeFullScreenRoutes.add(route);
    _fullScreenRoute ??= route;
    if (!isNewRoute) return;

    final anim = route.animation;
    if (anim != null) {
      void onStatusChanged(AnimationStatus status) {
        if (!_activeFullScreenRoutes.contains(route)) return;
        if (status == AnimationStatus.forward ||
            status == AnimationStatus.reverse ||
            status == AnimationStatus.dismissed) {
          _isFullScreenTransitioning = true;
        } else if (status == AnimationStatus.completed) {
          _isFullScreenTransitioning = _activeFullScreenRoutes.any(
            (r) =>
                !identical(r, route) &&
                r.animation?.status != AnimationStatus.completed,
          );
        }
      }

      _fullScreenAnimListeners[route] = onStatusChanged;
      anim.addStatusListener(onStatusChanged);
      onStatusChanged(anim.status);
    }

    route.completed.whenComplete(() {
      final listener = _fullScreenAnimListeners.remove(route);
      if (listener != null) {
        route.animation?.removeStatusListener(listener);
      }
      _activeFullScreenRoutes.remove(route);
      if (identical(_fullScreenRoute, route)) {
        _fullScreenRoute = _activeFullScreenRoutes.isEmpty
            ? null
            : _activeFullScreenRoutes.first;
      }
      if (_activeFullScreenRoutes.isEmpty) {
        _isFullScreenTransitioning = false;
      }
      scheduleMicrotask(() {
        if (_disposed || _activeDisposeFuture != null) return;
        final chewie = _chewieController;
        if (chewie != null &&
            _activeFullScreenRoutes.isEmpty &&
            chewie.isFullScreen) {
          chewie.exitFullScreen();
        }
      });
    });
  }

  void _acquireClosingNotifier(ValueNotifier<bool> notifier) {
    _closingNotifierRefCounts[notifier] =
        (_closingNotifierRefCounts[notifier] ?? 0) + 1;
  }

  void _releaseClosingNotifier(
    ModalRoute<dynamic>? route,
    ValueNotifier<bool> notifier,
  ) {
    final remaining = (_closingNotifierRefCounts[notifier] ?? 1) - 1;
    if (remaining > 0) {
      _closingNotifierRefCounts[notifier] = remaining;
      return;
    }
    _closingNotifierRefCounts.remove(notifier);
    if (route != null &&
        identical(_fullScreenClosingNotifiers[route], notifier)) {
      _fullScreenClosingNotifiers.remove(route);
    }
    notifier.dispose();
  }

  void _markRouteClosing(
    ModalRoute<dynamic>? route, {
    required bool deferMicrotask,
  }) {
    if (route == null) return;
    final closingNotifier = _fullScreenClosingNotifiers[route];
    if (closingNotifier == null) return;
    void apply() {
      if (!identical(_fullScreenClosingNotifiers[route], closingNotifier)) {
        return;
      }
      if (!closingNotifier.value) {
        closingNotifier.value = true;
      }
    }

    if (deferMicrotask) {
      // 避开 finalizeTree 锁树阶段同步触发 ValueListenableBuilder.setState
      scheduleMicrotask(apply);
    } else {
      apply();
    }
  }

  Widget _wrapWithNonZeroMediaQuery(BuildContext context, Widget child) {
    final mq = MediaQuery.of(context);
    if (mq.size.width > 0 && mq.size.height > 0) return child;
    // 窗口最小化时视口尺寸归零，回退 1x1 避免 Chewie 比例计算 NaN
    return MediaQuery(
      data: mq.copyWith(size: const Size(1, 1)),
      child: child,
    );
  }

  Widget _buildFullScreenRoutePage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    ChewieControllerProvider controllerProvider,
  ) {
    final route = ModalRoute.of(context);
    final hasAnotherActiveFullScreenRoute = route != null &&
        _fullScreenRoute != null &&
        !identical(_fullScreenRoute, route);
    if (_disposed ||
        _chewieController == null ||
        _videoController == null ||
        _activeDisposeFuture != null ||
        hasAnotherActiveFullScreenRoute) {
      if (route != null) {
        if (!hasAnotherActiveFullScreenRoute) {
          _trackFullScreenRoute(route);
        }
        if (route.isActive && _pendingAutoPopRoutes.add(route)) {
          Timer.run(() {
            try {
              final navigator = route.navigator ?? _rootNavigator;
              if (navigator != null && navigator.mounted && route.isActive) {
                if (hasAnotherActiveFullScreenRoute) {
                  navigator.removeRoute(route);
                } else {
                  navigator.popUntil((r) => identical(r, route));
                  if (route.isActive) {
                    navigator.pop();
                  }
                }
              }
            } finally {
              _pendingAutoPopRoutes.remove(route);
            }
          });
        }
      }
      return const Scaffold(
        resizeToAvoidBottomInset: false,
        body: ColoredBox(color: Colors.black),
      );
    }
    if (route != null) {
      _trackFullScreenRoute(route);
    }
    final closingNotifier = route == null
        ? ValueNotifier<bool>(false)
        : _fullScreenClosingNotifiers.putIfAbsent(
            route,
            () => ValueNotifier<bool>(false),
          );
    return _FullScreenShellGuard(
      notifier: closingNotifier,
      onAcquire: () => _acquireClosingNotifier(closingNotifier),
      onRelease: () => _releaseClosingNotifier(route, closingNotifier),
      child: AnimatedBuilder(
        animation: animation,
        builder: (ctx, _) => _wrapWithNonZeroMediaQuery(
          ctx,
          Scaffold(
            resizeToAvoidBottomInset: false,
            body: ValueListenableBuilder<bool>(
              valueListenable: closingNotifier,
              builder: (_, closing, child) =>
                  closing ? const ColoredBox(color: Colors.black) : child!,
              child: Container(
                alignment: Alignment.center,
                color: Colors.black,
                child: ChewieControllerProvider(
                  controller: controllerProvider.controller,
                  child: ChangeNotifierProvider<PlayerNotifier>(
                    create: (_) => PlayerNotifier.init(),
                    child: const PlayerWithControls(),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _popFullScreenRouteOnNextTurn(
    NavigatorState navigator,
    ModalRoute<dynamic> fullScreenRoute,
  ) {
    final completer = Completer<void>();
    // 使用 Timer.run 而非帧回调，防止桌面窗口最小化不出帧时挂起
    Timer.run(() {
      try {
        _markRouteClosing(fullScreenRoute, deferMicrotask: false);
        if (navigator.mounted && fullScreenRoute.isActive) {
          navigator.popUntil((r) => identical(r, fullScreenRoute));
          if (fullScreenRoute.isActive) {
            navigator.pop();
          }
        }
      } finally {
        if (!completer.isCompleted) {
          completer.complete();
        }
      }
    });
    return completer.future;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _rootNavigator = Navigator.maybeOf(context, rootNavigator: true);
  }

  @override
  void didUpdateWidget(covariant VideoPlayerWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file.path != widget.file.path) {
      _released = false;
      _errorMessage = null;
      _activeRetryFuture = null;
      _registerMediaHandle(widget.file.path, token: _pendingMediaHandleToken);
      final targetGen = ++_initGeneration;
      final previousInit = _initFuture;
      _initFuture = _switchVideo(previousInit, targetGen);
    }
  }

  void _retryVideo() {
    if (!mounted || _disposed || _released || _activeRetryFuture != null) {
      return;
    }
    _errorMessage = null;
    final targetGen = ++_initGeneration;
    final previousInit = _initFuture;
    setState(() {});
    late final Future<void> retryFuture;
    retryFuture = _performRetryVideo(previousInit, targetGen, () {
      if (identical(_activeRetryFuture, retryFuture)) {
        _activeRetryFuture = null;
      }
    });
    _activeRetryFuture = retryFuture;
    _initFuture = retryFuture;
  }

  Future<void> _performRetryVideo(
    Future<void>? previousInit,
    int targetGen,
    VoidCallback onClearRetry,
  ) async {
    try {
      if (previousInit != null) {
        try {
          await previousInit;
        } catch (_) {}
      }
      if (!mounted || _disposed || _released || targetGen != _initGeneration) {
        return;
      }
      await _disposeControllersAsync();
      if (!mounted || _disposed || _released || targetGen != _initGeneration) {
        return;
      }
      await _initVideo(generation: targetGen);
    } finally {
      onClearRetry();
    }
  }

  Future<void> _switchVideo(Future<void>? previousInit, int targetGen) async {
    if (previousInit != null) {
      try {
        await previousInit;
      } catch (_) {}
    }
    if (!mounted || _released || targetGen != _initGeneration) return;
    await _disposeControllersAsync();
    if (!mounted || _released || targetGen != _initGeneration) return;
    // 旧控制器彻底释放后再注册新路径，确保切换前删除旧文件仍可触发句柄释放。
    _registerMediaHandle(widget.file.path);
    MediaHandleService.unregister(_pendingMediaHandleToken);
    await _initVideo(generation: targetGen);
  }

  Future<void> _disposeControllersAsync() async {
    final active = _activeDisposeFuture;
    if (active != null) {
      await active;
      return;
    }
    final future = _performDisposeControllersAsync();
    _activeDisposeFuture = future;
    try {
      await future;
    } finally {
      if (identical(_activeDisposeFuture, future)) {
        _activeDisposeFuture = null;
      }
    }
  }

  Future<void> _awaitFullScreenRouteExit(
    ModalRoute<dynamic> fullScreenRoute,
    NavigatorState? navigator,
  ) async {
    await fullScreenRoute.completed.timeout(
      const Duration(milliseconds: 400),
      onTimeout: () {
        if (navigator != null &&
            navigator.mounted &&
            fullScreenRoute.isActive) {
          navigator.removeRoute(fullScreenRoute);
        }
      },
    );
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> _performDisposeControllersAsync() async {
    final chewie = _chewieController;
    final video = _videoController;
    final fullScreenRoute = _fullScreenRoute;
    final activeNotifier = _controllerActiveNotifier;
    _controllerActiveNotifier = null;
    final shouldDeferUiUpdates = !mounted ||
        _disposed ||
        SchedulerBinding.instance.schedulerPhase ==
            SchedulerPhase.persistentCallbacks;
    if (activeNotifier != null && activeNotifier.value) {
      if (shouldDeferUiUpdates) {
        scheduleMicrotask(() {
          if (_disposedActiveNotifiers[activeNotifier] != true &&
              activeNotifier.value) {
            activeNotifier.value = false;
          }
        });
      } else {
        activeNotifier.value = false;
      }
    }
    _dismissActiveOptionRoutes(defer: shouldDeferUiUpdates);
    if (chewie == null && video == null && fullScreenRoute == null) {
      if (activeNotifier != null) {
        if (shouldDeferUiUpdates) {
          scheduleMicrotask(() => _disposeActiveNotifier(activeNotifier));
        } else {
          _disposeActiveNotifier(activeNotifier);
        }
      }
      return;
    }

    try {
      final isFullScreen =
          (chewie != null && chewie.isFullScreen) || fullScreenRoute != null;
      if (isFullScreen) {
        _markRouteClosing(
          fullScreenRoute,
          deferMicrotask: !mounted || _disposed,
        );
        final navigator = fullScreenRoute?.navigator ?? _rootNavigator;
        if (mounted && !_disposed) {
          if (fullScreenRoute != null &&
              fullScreenRoute.isActive &&
              navigator != null &&
              navigator.mounted) {
            navigator.popUntil((r) => identical(r, fullScreenRoute));
          }
          if (chewie != null && chewie.isFullScreen) {
            chewie.exitFullScreen();
          }
          if (fullScreenRoute != null) {
            await _awaitFullScreenRouteExit(fullScreenRoute, navigator);
          } else {
            // 未记录到全屏路由引用时沿用退场动画缓冲等待
            await Future<void>.delayed(const Duration(milliseconds: 350));
          }
        } else {
          chewie?.removeListener(_onChewieControllerChanged);
          _wasControllerFullScreen = false;
          if (video != null) {
            scheduleMicrotask(() {
              unawaited(video.pause().catchError((Object _) {}));
            });
          }
          _chewieController = null;
          _videoController = null;
          _disposingControllerPath ??= _activeControllerPath;
          _activeControllerPath = null;
          if (fullScreenRoute != null &&
              navigator != null &&
              navigator.mounted) {
            if (fullScreenRoute.isActive) {
              await _popFullScreenRouteOnNextTurn(navigator, fullScreenRoute);
            }
            await _awaitFullScreenRouteExit(fullScreenRoute, navigator);
          } else if (fullScreenRoute == null) {
            // 首帧未 build 前卸载时先等本帧构建拦截并弹出刚推入的全屏路由
            await _waitForEndOfFrame();
            final spawnedRoute = _fullScreenRoute;
            final spawnedNav = spawnedRoute?.navigator ?? navigator;
            if (spawnedRoute != null &&
                spawnedNav != null &&
                spawnedNav.mounted) {
              if (spawnedRoute.isActive) {
                await _popFullScreenRouteOnNextTurn(spawnedNav, spawnedRoute);
              }
              await _awaitFullScreenRouteExit(spawnedRoute, spawnedNav);
            }
          } else {
            await _waitForEndOfFrame();
          }
        }
      }

      chewie?.removeListener(_onChewieControllerChanged);
      _wasControllerFullScreen = false;
      _chewieController = null;
      _videoController = null;
      _disposingControllerPath ??= _activeControllerPath;
      _activeControllerPath = null;
      if (mounted && !_disposed) {
        updateKeepAlive();
        setState(() {});
        await _waitForEndOfFrame();
      } else if (!isFullScreen) {
        await _waitForEndOfFrame();
      }
      chewie?.dispose();
      _disposeActiveNotifier(activeNotifier);
      if (video != null) {
        await video.dispose();
      }
    } finally {
      _disposeActiveNotifier(activeNotifier);
      _disposingControllerPath = null;
    }
  }

  void _disposeActiveNotifier(ValueNotifier<bool>? notifier) {
    if (notifier == null || _disposedActiveNotifiers[notifier] == true) {
      return;
    }
    _disposedActiveNotifiers[notifier] = true;
    if (notifier.value) {
      notifier.value = false;
    }
    notifier.dispose();
  }

  void _trackOptionRoute(BuildContext sheetContext) {
    final route = ModalRoute.of(sheetContext);
    if (route == null || !_activeOptionRoutes.add(route)) return;
    route.completed.whenComplete(() => _activeOptionRoutes.remove(route));
  }

  void _dismissActiveOptionRoutes({required bool defer}) {
    if (_activeOptionRoutes.isEmpty) return;
    final routes = _activeOptionRoutes.toList(growable: false);
    void dismiss() {
      for (final route in routes.reversed) {
        if (!route.isActive) continue;
        final navigator = route.navigator ?? _rootNavigator;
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

  Future<void> _showMobileOptionsSheet(
    BuildContext sheetParentContext,
    ChewieController chewie,
    VideoPlayerController controller,
  ) async {
    bool isHostStillActive() =>
        mounted &&
        !_disposed &&
        _activeDisposeFuture == null &&
        identical(_chewieController, chewie) &&
        identical(_videoController, controller);

    if (!isHostStillActive()) {
      await Completer<void>().future;
      return;
    }

    final chosenSpeed = await showModalBottomSheet<double>(
      context: sheetParentContext,
      isScrollControlled: true,
      useRootNavigator: chewie.useRootNavigator,
      builder: (sheetCtx) {
        _trackOptionRoute(sheetCtx);
        if (!isHostStillActive()) {
          _dismissActiveOptionRoutes(defer: true);
          return const SizedBox.shrink();
        }
        return PlaybackSpeedDialog(
          speeds: chewie.playbackSpeeds,
          selected: controller.value.playbackSpeed,
        );
      },
    );

    if (!isHostStillActive()) {
      // 宿主已失活时保持挂起，阻止原生 MaterialControls 恢复后重建 3 秒隐藏定时器
      await Completer<void>().future;
      return;
    }
    if (chosenSpeed != null) {
      await controller.setPlaybackSpeed(chosenSpeed);
      if (!isHostStillActive()) {
        await Completer<void>().future;
        return;
      }
    }
  }

  Future<void> _waitForEndOfFrame() async {
    // 等待当前帧绘制完成后再释放底层播放器，避免渲染期访问已销毁控制器
    SchedulerBinding.instance.ensureVisualUpdate();
    final frameGate = Completer<void>();
    final fallbackTimer = Timer(const Duration(milliseconds: 50), () {
      if (!frameGate.isCompleted) frameGate.complete();
    });
    unawaited(
      SchedulerBinding.instance.endOfFrame.whenComplete(() {
        if (!frameGate.isCompleted) frameGate.complete();
      }),
    );
    await frameGate.future;
    fallbackTimer.cancel();
  }

  Future<void> _releaseForDeletion(String targetPath) async {
    final currentPath = MediaHandleService.normalizePath(widget.file.path);
    final releasePath = MediaHandleService.normalizePath(targetPath);
    if (currentPath != releasePath) {
      if (_inflightInitPath == releasePath && _inflightInitFuture != null) {
        try {
          await _inflightInitFuture;
        } catch (_) {}
      }
      if (_activeDisposeFuture != null ||
          _activeControllerPath == releasePath ||
          _disposingControllerPath == releasePath ||
          (_fullScreenRoute != null && _activeControllerPath == null)) {
        await _disposeControllersAsync();
      }
      return;
    }
    _released = true;
    _initGeneration++;
    final pendingInit = _initFuture;
    if (pendingInit != null) {
      try {
        await pendingInit;
      } catch (_) {}
    }
    await _disposeControllersAsync();
    if (mounted && !_disposed) setState(() {});
  }

  Future<void> _initVideo({required int generation}) async {
    if (!mounted || _released || generation != _initGeneration) return;
    final targetFile = widget.file;
    final normalizedPath = MediaHandleService.normalizePath(targetFile.path);
    final initAttempt = Completer<void>();
    _inflightInitPath = normalizedPath;
    _inflightInitFuture = initAttempt.future;
    VideoPlayerController? controller;
    ValueNotifier<bool>? createdActiveNotifier;
    try {
      controller = VideoPlayerController.file(targetFile);
      await controller.initialize();
      if (!mounted || _released || generation != _initGeneration) {
        await controller.dispose();
        return;
      }
      final videoController = controller;
      final activeNotifier = ValueNotifier<bool>(true);
      createdActiveNotifier = activeNotifier;
      _disposeActiveNotifier(_controllerActiveNotifier);
      _controllerActiveNotifier = activeNotifier;
      final duration = videoController.value.duration;
      final isLive = duration <= Duration.zero || duration.inHours > 87600;
      late final ChewieController chewie;
      chewie = ChewieController(
        videoPlayerController: videoController,
        autoPlay: false,
        looping: true,
        isLive: isLive,
        allowMuting: true,
        allowFullScreen: widget.allowFullScreen,
        allowPlaybackSpeedChanging: SettingsService.isDesktop,
        aspectRatio: videoController.value.aspectRatio,
        customControls: SettingsService.isDesktop
            ? InstantHideDesktopVideoControls(
                hostActiveListenable: activeNotifier,
                enableKeyboardShortcuts: widget.enableKeyboardShortcuts,
                isHostActive: () =>
                    mounted &&
                    !_disposed &&
                    _activeDisposeFuture == null &&
                    identical(_chewieController, chewie),
                isFullScreenTransitioning: () => _isFullScreenTransitionLocked,
              )
            // iOS 与 Android 统一使用受生命周期保护的 MaterialControls
            : const MaterialControls(),
        optionsBuilder: SettingsService.isDesktop
            ? null
            : (ctx, extraOptions) =>
                _showMobileOptionsSheet(ctx, chewie, videoController),
        routePageBuilder: _buildFullScreenRoutePage,
        errorBuilder: (context, errorMessage) =>
            _buildErrorPlaceholder(errorMessage),
      );
      _videoController = videoController;
      _activeControllerPath = normalizedPath;
      _chewieController = chewie;
      _wasControllerFullScreen = chewie.isFullScreen;
      chewie.addListener(_onChewieControllerChanged);
      if (mounted && !_disposed) {
        updateKeepAlive();
      }
      setState(() {});
    } catch (e) {
      if (createdActiveNotifier != null &&
          identical(_controllerActiveNotifier, createdActiveNotifier)) {
        _controllerActiveNotifier = null;
        _disposeActiveNotifier(createdActiveNotifier);
      }
      if (controller != null) {
        if (controller.value.hasError || controller.value.isInitialized) {
          await controller.dispose();
        } else {
          // create 阶段抛错时 _creatingCompleter 不会完成，避免 await dispose 永久挂起
          unawaited(controller.dispose().catchError((Object _) {}));
        }
      }
      if (!mounted || _released || generation != _initGeneration) return;
      _errorMessage = e.toString();
      setState(() {});
    } finally {
      if (!initAttempt.isCompleted) {
        initAttempt.complete();
      }
      if (identical(_inflightInitFuture, initAttempt.future)) {
        _inflightInitFuture = null;
        _inflightInitPath = null;
      }
    }
  }

  /// 切换视频播放或暂停状态。
  void togglePlayPause() {
    if (_videoController == null || !_videoController!.value.isInitialized) {
      return;
    }
    if (_videoController!.value.isPlaying) {
      _videoController!.pause();
    } else {
      _videoController!.play();
    }
  }

  /// 若视频正在播放则暂停。
  Future<void> pauseIfPlaying() async {
    if (_videoController == null || !_videoController!.value.isInitialized) {
      return;
    }
    if (_videoController!.value.isPlaying) {
      await _videoController!.pause();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    final activeNotifierOnDispose = _controllerActiveNotifier;
    if (activeNotifierOnDispose != null && activeNotifierOnDispose.value) {
      scheduleMicrotask(() {
        if (_disposedActiveNotifiers[activeNotifierOnDispose] != true &&
            activeNotifierOnDispose.value) {
          activeNotifierOnDispose.value = false;
        }
      });
    }
    _dismissActiveOptionRoutes(defer: true);
    final closingPaths = <String>{
      if (_activeControllerPath != null && _activeControllerPath!.isNotEmpty)
        _activeControllerPath!,
      if (_disposingControllerPath != null &&
          _disposingControllerPath!.isNotEmpty)
        _disposingControllerPath!,
      if (_inflightInitPath != null && _inflightInitPath!.isNotEmpty)
        _inflightInitPath!,
    };
    final inflight = _inflightInitFuture;
    final hasActiveHandle = _videoController != null ||
        inflight != null ||
        _activeDisposeFuture != null;
    if (hasActiveHandle) {
      final currentPath = MediaHandleService.normalizePath(widget.file.path);
      if (currentPath.isNotEmpty) {
        closingPaths.add(currentPath);
      }
    }
    final videoToPause = _videoController;
    final isFullScreen =
        _fullScreenRoute != null || _chewieController?.isFullScreen == true;

    MediaHandleService.unregister(this);
    MediaHandleService.unregister(_pendingMediaHandleToken);
    _initGeneration++;
    if (isFullScreen) {
      _markRouteClosing(_fullScreenRoute, deferMicrotask: true);
      if (videoToPause != null && _activeDisposeFuture != null) {
        // 避免在 finalizeTree 锁树阶段同步触发 pause() 通知全屏路由子树
        scheduleMicrotask(() {
          unawaited(videoToPause.pause().catchError((Object _) {}));
        });
      }
    }
    final disposeFuture = _disposeControllersAsync();
    if (hasActiveHandle && closingPaths.isNotEmpty) {
      final cleanupFuture = Future.wait<void>([
        if (inflight != null) inflight.catchError((Object _) {}),
        disposeFuture.catchError((Object _) {}),
      ]).then((_) {});
      final closingTokens = <Object>[];
      for (final path in closingPaths) {
        final token = Object();
        closingTokens.add(token);
        MediaHandleService.register(token, path, () => cleanupFuture);
      }
      unawaited(
        cleanupFuture.whenComplete(() {
          for (final token in closingTokens) {
            MediaHandleService.unregister(token);
          }
        }),
      );
    }
    super.dispose();
  }

  Widget _buildErrorPlaceholder(
    String message, {
    Color textColor = Colors.white,
  }) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              message,
              style: TextStyle(color: textColor),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: _retryVideo,
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('重试'),
              style: TextButton.styleFrom(foregroundColor: Colors.white),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    late final Widget content;
    if (_released) {
      content = Container(color: Colors.black, height: 200);
    } else if (_errorMessage != null) {
      content = Container(
        color: Colors.black,
        height: 200,
        child: _buildErrorPlaceholder(
          _errorMessage!,
          textColor: Colors.red,
        ),
      );
    } else if (_chewieController == null || _videoController == null) {
      content = Container(
        color: Colors.black,
        height: 200,
        child: const Center(child: CircularProgressIndicator()),
      );
    } else {
      content = _wrapWithNonZeroMediaQuery(
        context,
        AspectRatio(
          aspectRatio: _videoController!.value.aspectRatio,
          child: Chewie(controller: _chewieController!),
        ),
      );
    }
    return widget.enableKeyboardShortcuts
        ? content
        : ExcludeFocus(child: content);
  }
}

class _FullScreenShellGuard extends StatefulWidget {
  final ValueNotifier<bool> notifier;
  final VoidCallback onAcquire;
  final VoidCallback onRelease;
  final Widget child;

  const _FullScreenShellGuard({
    required this.notifier,
    required this.onAcquire,
    required this.onRelease,
    required this.child,
  });

  @override
  State<_FullScreenShellGuard> createState() => _FullScreenShellGuardState();
}

class _FullScreenShellGuardState extends State<_FullScreenShellGuard> {
  @override
  void initState() {
    super.initState();
    widget.onAcquire();
  }

  @override
  void didUpdateWidget(covariant _FullScreenShellGuard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.notifier, widget.notifier)) {
      widget.onAcquire();
      scheduleMicrotask(oldWidget.onRelease);
    }
  }

  @override
  void dispose() {
    super.dispose();
    widget.onRelease();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
