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
class VideoPlayerWidgetState extends State<VideoPlayerWidget> {
  VideoPlayerController? _videoController;
  ChewieController? _chewieController;
  NavigatorState? _rootNavigator;
  Future<void>? _activeDisposeFuture;
  String? _errorMessage;
  int _initGeneration = 0;
  Future<void>? _initFuture;
  bool _released = false;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    MediaHandleService.register(this, widget.file.path, _releaseForDeletion);
    _initFuture = _initVideo(generation: ++_initGeneration);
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
    MediaHandleService.register(this, widget.file.path, _releaseForDeletion);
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

  Future<void> _performDisposeControllersAsync() async {
    final chewie = _chewieController;
    final video = _videoController;
    if (chewie == null && video == null) return;
    if (chewie != null && chewie.isFullScreen) {
      if (mounted && !_disposed) {
        chewie.exitFullScreen();
        // 等待全屏路由 300ms 退场动画完成后再置空并重建，防止渲染访问已销毁控制器
        await Future<void>.delayed(const Duration(milliseconds: 350));
        _chewieController = null;
        _videoController = null;
        if (mounted && !_disposed) setState(() {});
        await _waitForEndOfFrame();
      } else {
        unawaited(video?.pause());
        _chewieController = null;
        _videoController = null;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_rootNavigator?.mounted == true && _rootNavigator!.canPop()) {
            _rootNavigator!.pop();
          }
        });
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }
      chewie.dispose();
      if (video != null) {
        await video.dispose();
      }
      return;
    }
    _chewieController = null;
    _videoController = null;
    if (mounted && !_disposed) setState(() {});
    await _waitForEndOfFrame();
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

  Future<void> _releaseForDeletion() async {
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
        errorBuilder: (context, errorMessage) {
          return Center(
            child: Text(
              errorMessage,
              style: const TextStyle(color: Colors.white),
            ),
          );
        },
      );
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
    unawaited(_disposeControllersAsync());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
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
