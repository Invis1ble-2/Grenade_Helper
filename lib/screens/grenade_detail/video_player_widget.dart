import 'dart:async';
import 'dart:io';

import 'package:chewie/chewie.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:video_player/video_player.dart';

import '../../services/media_handle_service.dart';
import '../../services/settings_service.dart';
import '../../widgets/instant_hide_desktop_video_controls.dart';

/// 道具与悬浮窗共用的视频播放组件。
class VideoPlayerWidget extends StatefulWidget {
  final File file;
  final bool allowFullScreen;

  const VideoPlayerWidget({
    super.key,
    required this.file,
    this.allowFullScreen = true,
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
  final ValueNotifier<bool> _closingFullScreenNotifier =
      ValueNotifier<bool>(false);
  int _activeFullScreenShellCount = 0;
  bool _closingNotifierDisposed = false;
  bool _wasControllerFullScreen = false;
  Future<void>? _activeDisposeFuture;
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

  void _registerMediaHandle(String path) {
    MediaHandleService.register(this, path, () => _releaseForDeletion(path));
  }

  void _onChewieControllerChanged() {
    final isFullScreen = _chewieController?.isFullScreen == true;
    if (isFullScreen == _wasControllerFullScreen) return;
    _wasControllerFullScreen = isFullScreen;
    if (mounted && !_disposed) {
      updateKeepAlive();
    }
  }

  void _setClosingFullScreen(bool value) {
    if (_closingNotifierDisposed) return;
    if (_closingFullScreenNotifier.value != value) {
      _closingFullScreenNotifier.value = value;
    }
  }

  void _scheduleClosingFullScreen() {
    if (_closingNotifierDisposed) return;
    // 避开 finalizeTree 锁树阶段同步触发 ValueListenableBuilder.setState
    scheduleMicrotask(() => _setClosingFullScreen(true));
  }

  void _disposeClosingNotifierIfSafe() {
    if (!_disposed || _closingNotifierDisposed) return;
    if (_activeDisposeFuture != null || _activeFullScreenShellCount > 0) {
      return;
    }
    final route = _fullScreenRoute;
    if (route != null && route.isActive) return;
    _closingNotifierDisposed = true;
    _closingFullScreenNotifier.dispose();
  }

  Widget _buildFullScreenRoutePage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    ChewieControllerProvider controllerProvider,
  ) {
    final route = ModalRoute.of(context);
    if (route != null && !identical(_fullScreenRoute, route)) {
      _fullScreenRoute = route;
      route.completed.whenComplete(() {
        if (identical(_fullScreenRoute, route)) {
          _fullScreenRoute = null;
        }
        _disposeClosingNotifierIfSafe();
      });
    }
    return _FullScreenShellGuard(
      onMount: () => _activeFullScreenShellCount++,
      onUnmount: () {
        if (_activeFullScreenShellCount > 0) {
          _activeFullScreenShellCount--;
        }
        scheduleMicrotask(_disposeClosingNotifierIfSafe);
      },
      child: AnimatedBuilder(
        animation: animation,
        builder: (ctx, _) => Scaffold(
          resizeToAvoidBottomInset: false,
          body: ValueListenableBuilder<bool>(
            valueListenable: _closingFullScreenNotifier,
            builder: (_, closing, child) =>
                closing ? const ColoredBox(color: Colors.black) : child!,
            child: Container(
              alignment: Alignment.center,
              color: Colors.black,
              child: controllerProvider,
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
        _setClosingFullScreen(true);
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
      final targetGen = ++_initGeneration;
      final previousInit = _initFuture;
      _initFuture = _switchVideo(previousInit, targetGen);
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
    if (chewie == null && video == null && fullScreenRoute == null) return;

    final isFullScreen =
        (chewie != null && chewie.isFullScreen) || fullScreenRoute != null;
    if (isFullScreen) {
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
        unawaited(video?.pause());
        _scheduleClosingFullScreen();
        _chewieController = null;
        _videoController = null;
        if (fullScreenRoute != null && navigator != null && navigator.mounted) {
          if (fullScreenRoute.isActive) {
            await _popFullScreenRouteOnNextTurn(navigator, fullScreenRoute);
          }
          await _awaitFullScreenRouteExit(fullScreenRoute, navigator);
        }
      }
    }

    chewie?.removeListener(_onChewieControllerChanged);
    _wasControllerFullScreen = false;
    _chewieController = null;
    _videoController = null;
    if (mounted && !_disposed) {
      updateKeepAlive();
      setState(() {});
      await _waitForEndOfFrame();
    } else if (!isFullScreen) {
      await _waitForEndOfFrame();
    }
    chewie?.dispose();
    if (video != null) {
      await video.dispose();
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
      await _disposeControllersAsync();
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
    _setClosingFullScreen(false);
    VideoPlayerController? controller;
    try {
      controller = VideoPlayerController.file(widget.file);
      await controller.initialize();
      if (!mounted || _released || generation != _initGeneration) {
        await controller.dispose();
        return;
      }
      _videoController = controller;
      _chewieController = ChewieController(
        videoPlayerController: controller,
        autoPlay: false,
        looping: true,
        allowMuting: true,
        allowFullScreen: widget.allowFullScreen,
        aspectRatio: controller.value.aspectRatio,
        customControls: SettingsService.isDesktop
            ? const InstantHideDesktopVideoControls()
            : null,
        routePageBuilder: _buildFullScreenRoutePage,
        errorBuilder: (context, errorMessage) {
          return Center(
            child: Text(
              errorMessage,
              style: const TextStyle(color: Colors.white),
            ),
          );
        },
      );
      _wasControllerFullScreen = _chewieController!.isFullScreen;
      _chewieController!.addListener(_onChewieControllerChanged);
      if (mounted && !_disposed) {
        updateKeepAlive();
      }
      setState(() {});
    } catch (e) {
      await controller?.dispose();
      if (!mounted || _released || generation != _initGeneration) return;
      _errorMessage = e.toString();
      setState(() {});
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
    MediaHandleService.unregister(this);
    _initGeneration++;
    if (_fullScreenRoute != null) {
      unawaited(_videoController?.pause());
      _scheduleClosingFullScreen();
    }
    unawaited(
      _disposeControllersAsync().whenComplete(_disposeClosingNotifierIfSafe),
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (_released) {
      return Container(color: Colors.black, height: 200);
    }
    if (_errorMessage != null) {
      return Container(
        color: Colors.black,
        height: 200,
        child: Center(
          child: Text(
            _errorMessage!,
            style: const TextStyle(color: Colors.red),
          ),
        ),
      );
    }
    if (_chewieController == null || _videoController == null) {
      return Container(
        color: Colors.black,
        height: 200,
        child: const Center(child: CircularProgressIndicator()),
      );
    }
    return AspectRatio(
      aspectRatio: _videoController!.value.aspectRatio,
      child: Chewie(controller: _chewieController!),
    );
  }
}

class _FullScreenShellGuard extends StatefulWidget {
  final VoidCallback onMount;
  final VoidCallback onUnmount;
  final Widget child;

  const _FullScreenShellGuard({
    required this.onMount,
    required this.onUnmount,
    required this.child,
  });

  @override
  State<_FullScreenShellGuard> createState() => _FullScreenShellGuardState();
}

class _FullScreenShellGuardState extends State<_FullScreenShellGuard> {
  @override
  void initState() {
    super.initState();
    widget.onMount();
  }

  @override
  void dispose() {
    widget.onUnmount();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
