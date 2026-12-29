import 'dart:async';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../models.dart';
import '../models/overlay_snapshot.dart';
import '../screens/overlay_window.dart';
import '../services/media_handle_service.dart';
import '../services/overlay_ipc_client.dart';
import '../services/overlay_state_service.dart';
import '../services/settings_service.dart';
import '../utils/async_serial_locks.dart';
import '../widgets/grenade_type_icon.dart';

// 显示器物理工作区与缩放信息
class DisplayMonitorInfo {
  final Rect monitorRectPx;
  final Rect workRectPx;
  final double devicePixelRatio;
  final bool isPrimary;

  const DisplayMonitorInfo({
    required this.monitorRectPx,
    required this.workRectPx,
    required this.devicePixelRatio,
    required this.isPrimary,
  });
}

// 跨屏悬浮窗坐标解析结果
class ResolvedOverlayPlacement {
  final Offset physicalPosition;
  final Offset normalizedPosition;
  final Size logicalSize;
  final double primaryDpr;
  final double targetDpr;
  final bool wasClamped;

  const ResolvedOverlayPlacement({
    required this.physicalPosition,
    required this.normalizedPosition,
    required this.logicalSize,
    required this.primaryDpr,
    required this.targetDpr,
    required this.wasClamped,
  });
}

@visibleForTesting
List<DisplayMonitorInfo> Function()? debugDisplayMonitorsOverride;

final class _Win32Rect extends Struct {
  @Int32()
  external int left;

  @Int32()
  external int top;

  @Int32()
  external int right;

  @Int32()
  external int bottom;
}

final class _Win32MonitorInfo extends Struct {
  @Uint32()
  external int cbSize;

  external _Win32Rect rcMonitor;
  external _Win32Rect rcWork;

  @Uint32()
  external int dwFlags;
}

typedef _MonitorEnumProcNative = Int32 Function(
  IntPtr hMonitor,
  IntPtr hdcMonitor,
  Pointer<Void> lprcMonitor,
  IntPtr dwData,
);

typedef _EnumDisplayMonitorsNative = Int32 Function(
  IntPtr hdc,
  Pointer<Void> lprcClip,
  Pointer<NativeFunction<_MonitorEnumProcNative>> lpfnEnum,
  IntPtr dwData,
);

typedef _EnumDisplayMonitorsDart = int Function(
  int hdc,
  Pointer<Void> lprcClip,
  Pointer<NativeFunction<_MonitorEnumProcNative>> lpfnEnum,
  int dwData,
);

typedef _GetMonitorInfoWNative = Int32 Function(
  IntPtr hMonitor,
  Pointer<_Win32MonitorInfo> lpmi,
);

typedef _GetMonitorInfoWDart = int Function(
  int hMonitor,
  Pointer<_Win32MonitorInfo> lpmi,
);

typedef _GetDpiForMonitorNative = Int32 Function(
  IntPtr hMonitor,
  Int32 dpiType,
  Pointer<Uint32> dpiX,
  Pointer<Uint32> dpiY,
);

typedef _GetDpiForMonitorDart = int Function(
  int hMonitor,
  int dpiType,
  Pointer<Uint32> dpiX,
  Pointer<Uint32> dpiY,
);

typedef _GetProcessHeapNative = IntPtr Function();
typedef _GetProcessHeapDart = int Function();

typedef _HeapAllocNative = Pointer<Void> Function(
  IntPtr hHeap,
  Uint32 dwFlags,
  IntPtr dwBytes,
);

typedef _HeapAllocDart = Pointer<Void> Function(
  int hHeap,
  int dwFlags,
  int dwBytes,
);

typedef _HeapFreeNative = Int32 Function(
  IntPtr hHeap,
  Uint32 dwFlags,
  Pointer<Void> lpMem,
);

typedef _HeapFreeDart = int Function(
  int hHeap,
  int dwFlags,
  Pointer<Void> lpMem,
);

const int _win32HeapZeroMemory = 0x00000008;
const int _win32MonitorInfoPrimary = 0x00000001;
const int _win32MdtEffectiveDpi = 0;

// 枚举当前 Windows 显示器工作区与 DPI 缩放，非 Windows 或异常安全降级空列表
List<DisplayMonitorInfo> enumerateWindowsDisplayMonitors() {
  final override = debugDisplayMonitorsOverride;
  if (override != null) {
    return override();
  }
  if (!Platform.isWindows) {
    return const <DisplayMonitorInfo>[];
  }
  try {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final user32 = DynamicLibrary.open('user32.dll');
    final getProcessHeap =
        kernel32.lookupFunction<_GetProcessHeapNative, _GetProcessHeapDart>(
            'GetProcessHeap');
    final heapAlloc =
        kernel32.lookupFunction<_HeapAllocNative, _HeapAllocDart>('HeapAlloc');
    final heapFree =
        kernel32.lookupFunction<_HeapFreeNative, _HeapFreeDart>('HeapFree');
    final enumDisplayMonitors = user32.lookupFunction<
        _EnumDisplayMonitorsNative,
        _EnumDisplayMonitorsDart>('EnumDisplayMonitors');
    final getMonitorInfoW =
        user32.lookupFunction<_GetMonitorInfoWNative, _GetMonitorInfoWDart>(
            'GetMonitorInfoW');

    _GetDpiForMonitorDart? getDpiForMonitor;
    try {
      final shcore = DynamicLibrary.open('shcore.dll');
      getDpiForMonitor =
          shcore.lookupFunction<_GetDpiForMonitorNative, _GetDpiForMonitorDart>(
              'GetDpiForMonitor');
    } catch (_) {
      getDpiForMonitor = null;
    }

    final heap = getProcessHeap();
    if (heap == 0) return const <DisplayMonitorInfo>[];

    final infoBytes = sizeOf<_Win32MonitorInfo>();
    final uint32Bytes = sizeOf<Uint32>();
    final blockPtr = heapAlloc(
      heap,
      _win32HeapZeroMemory,
      infoBytes + uint32Bytes * 2,
    );
    if (blockPtr == nullptr) {
      return const <DisplayMonitorInfo>[];
    }
    final byteBase = blockPtr.cast<Uint8>();
    final infoPtr = blockPtr.cast<_Win32MonitorInfo>();
    final dpiXPtr = (byteBase + infoBytes).cast<Uint32>();
    final dpiYPtr = (byteBase + infoBytes + uint32Bytes).cast<Uint32>();

    final monitors = <DisplayMonitorInfo>[];
    final callback = NativeCallable<_MonitorEnumProcNative>.isolateLocal(
      (int hMonitor, int hdcMonitor, Pointer<Void> lprcMonitor, int dwData) {
        infoPtr.ref.cbSize = sizeOf<_Win32MonitorInfo>();
        if (getMonitorInfoW(hMonitor, infoPtr) == 0) {
          return 1;
        }
        final rcMonitor = infoPtr.ref.rcMonitor;
        final rcWork = infoPtr.ref.rcWork;
        final monitorRect = Rect.fromLTRB(
          rcMonitor.left.toDouble(),
          rcMonitor.top.toDouble(),
          rcMonitor.right.toDouble(),
          rcMonitor.bottom.toDouble(),
        );
        final workRect = Rect.fromLTRB(
          rcWork.left.toDouble(),
          rcWork.top.toDouble(),
          rcWork.right.toDouble(),
          rcWork.bottom.toDouble(),
        );
        if (workRect.width <= 0 || workRect.height <= 0) {
          return 1;
        }
        var dpr = 1.0;
        if (getDpiForMonitor != null) {
          dpiXPtr.value = 0;
          dpiYPtr.value = 0;
          final hr = getDpiForMonitor(
            hMonitor,
            _win32MdtEffectiveDpi,
            dpiXPtr,
            dpiYPtr,
          );
          if (hr >= 0 && dpiXPtr.value > 0) {
            dpr = dpiXPtr.value / 96.0;
          }
        }
        monitors.add(DisplayMonitorInfo(
          monitorRectPx: monitorRect,
          workRectPx: workRect,
          devicePixelRatio: _sanitizeOverlayDpr(dpr),
          isPrimary: (infoPtr.ref.dwFlags & _win32MonitorInfoPrimary) != 0,
        ));
        return 1;
      },
      exceptionalReturn: 0,
    );

    try {
      final ok = enumDisplayMonitors(0, nullptr, callback.nativeFunction, 0);
      if (ok == 0) return const <DisplayMonitorInfo>[];
      return List<DisplayMonitorInfo>.unmodifiable(monitors);
    } finally {
      callback.close();
      heapFree(heap, 0, blockPtr);
    }
  } catch (_) {
    return const <DisplayMonitorInfo>[];
  }
}

double _sanitizeOverlayDpr(double? dpr, {double fallback = 1.0}) {
  if (dpr == null || !dpr.isFinite || dpr <= 0) return fallback;
  return dpr;
}

double currentOverlayWindowDpr() {
  return _sanitizeOverlayDpr(
    PlatformDispatcher.instance.views.firstOrNull?.devicePixelRatio,
  );
}

@visibleForTesting
DisplayMonitorInfo? selectPrimaryDisplayMonitor(
  List<DisplayMonitorInfo> monitors,
) {
  if (monitors.isEmpty) return null;
  for (final monitor in monitors) {
    if (monitor.isPrimary) return monitor;
  }
  for (final monitor in monitors) {
    if (monitor.workRectPx.contains(Offset.zero) ||
        monitor.monitorRectPx.contains(Offset.zero)) {
      return monitor;
    }
  }
  return monitors.first;
}

// 按主显示器 DPR 基准归一化悬浮窗逻辑坐标以便跨屏持久化
Offset normalizeOverlayPositionForStorage({
  required Offset logicalPosition,
  required double currentWindowDpr,
  required List<DisplayMonitorInfo> monitors,
}) {
  final safeWindowDpr = _sanitizeOverlayDpr(currentWindowDpr);
  final primary = selectPrimaryDisplayMonitor(monitors);
  final primaryDpr = _sanitizeOverlayDpr(
    primary?.devicePixelRatio,
    fallback: safeWindowDpr,
  );
  final physX = logicalPosition.dx * safeWindowDpr;
  final physY = logicalPosition.dy * safeWindowDpr;
  return Offset(physX / primaryDpr, physY / primaryDpr);
}

Offset _clampOriginToWorkArea(
  Offset originPx,
  Size windowSizePx,
  Rect workRectPx,
) {
  final maxLeft = workRectPx.right - windowSizePx.width;
  final maxTop = workRectPx.bottom - windowSizePx.height;
  final clampedX = maxLeft < workRectPx.left
      ? workRectPx.left
      : originPx.dx.clamp(workRectPx.left, maxLeft);
  final clampedY = maxTop < workRectPx.top
      ? workRectPx.top
      : originPx.dy.clamp(workRectPx.top, maxTop);
  return Offset(clampedX, clampedY);
}

// 解析悬浮窗物理目标位置并校验最小可见可拖拽阈值与顶部标题条可见性
ResolvedOverlayPlacement resolveOverlayPlacement({
  required Offset normalizedPosition,
  required Size logicalSize,
  required List<DisplayMonitorInfo> monitors,
  double fallbackDpr = 1.0,
}) {
  final safeFallbackDpr = _sanitizeOverlayDpr(fallbackDpr);
  if (monitors.isEmpty) {
    final safePos =
        normalizedPosition.dx.isFinite && normalizedPosition.dy.isFinite
            ? normalizedPosition
            : const Offset(100.0, 100.0);
    return ResolvedOverlayPlacement(
      physicalPosition: Offset(
        safePos.dx * safeFallbackDpr,
        safePos.dy * safeFallbackDpr,
      ),
      normalizedPosition: safePos,
      logicalSize: logicalSize,
      primaryDpr: safeFallbackDpr,
      targetDpr: safeFallbackDpr,
      wasClamped:
          !normalizedPosition.dx.isFinite || !normalizedPosition.dy.isFinite,
    );
  }

  final primary = selectPrimaryDisplayMonitor(monitors)!;
  final primaryDpr = _sanitizeOverlayDpr(
    primary.devicePixelRatio,
    fallback: safeFallbackDpr,
  );
  final primaryWindowSizePx = Size(
    logicalSize.width * primaryDpr,
    logicalSize.height * primaryDpr,
  );

  ResolvedOverlayPlacement clampToPrimary(Offset rawOriginPx) {
    final clampedOriginPx = _clampOriginToWorkArea(
      rawOriginPx,
      primaryWindowSizePx,
      primary.workRectPx,
    );
    return ResolvedOverlayPlacement(
      physicalPosition: clampedOriginPx,
      normalizedPosition: Offset(
        clampedOriginPx.dx / primaryDpr,
        clampedOriginPx.dy / primaryDpr,
      ),
      logicalSize: logicalSize,
      primaryDpr: primaryDpr,
      targetDpr: primaryDpr,
      wasClamped: true,
    );
  }

  if (!normalizedPosition.dx.isFinite || !normalizedPosition.dy.isFinite) {
    return clampToPrimary(
      Offset(
        primary.workRectPx.left + 100.0 * primaryDpr,
        primary.workRectPx.top + 100.0 * primaryDpr,
      ),
    );
  }

  final rawPhysX = normalizedPosition.dx * primaryDpr;
  final rawPhysY = normalizedPosition.dy * primaryDpr;

  const minVisibleLogicalWidth = 60.0;
  const minVisibleLogicalHeight = 40.0;
  const titleBarLogicalHeight = 44.0;
  const minVisibleTitleBarLogicalHeight = 24.0;

  DisplayMonitorInfo? bestMonitor;
  double bestScore = -1.0;

  for (final monitor in monitors) {
    final work = monitor.workRectPx;
    if (work.width <= 0 || work.height <= 0) continue;
    final mDpr = _sanitizeOverlayDpr(
      monitor.devicePixelRatio,
      fallback: primaryDpr,
    );
    final candWidth = logicalSize.width * mDpr;
    final candHeight = logicalSize.height * mDpr;
    final candRect = Rect.fromLTWH(rawPhysX, rawPhysY, candWidth, candHeight);
    final winIntersect = candRect.intersect(work);
    if (winIntersect.width <= 0 || winIntersect.height <= 0) continue;

    final minW = math.min(minVisibleLogicalWidth * mDpr, candWidth);
    final minH = math.min(minVisibleLogicalHeight * mDpr, candHeight);
    if (winIntersect.width < minW || winIntersect.height < minH) continue;

    final titleH = math.min(titleBarLogicalHeight * mDpr, candHeight);
    final titleRect = Rect.fromLTWH(rawPhysX, rawPhysY, candWidth, titleH);
    final titleIntersect = titleRect.intersect(work);
    final minTitleH = math.min(minVisibleTitleBarLogicalHeight * mDpr, titleH);
    if (titleIntersect.width < minW || titleIntersect.height < minTitleH) {
      continue;
    }

    final area = winIntersect.width * winIntersect.height;
    if (area > bestScore) {
      bestScore = area;
      bestMonitor = monitor;
    }
  }

  if (bestMonitor != null) {
    final targetDpr = _sanitizeOverlayDpr(
      bestMonitor.devicePixelRatio,
      fallback: primaryDpr,
    );
    return ResolvedOverlayPlacement(
      physicalPosition: Offset(rawPhysX, rawPhysY),
      normalizedPosition: normalizedPosition,
      logicalSize: logicalSize,
      primaryDpr: primaryDpr,
      targetDpr: targetDpr,
      wasClamped: false,
    );
  }

  return clampToPrimary(Offset(rawPhysX, rawPhysY));
}

// 跨屏移动后若目标显示器 DPR 发生变化则按最新 DPR 执行二次尺寸与位置校准
Future<void> recalibrateOverlayDprIfNeeded({
  required ResolvedOverlayPlacement placement,
  required double initialWindowDpr,
  required Size logicalSize,
  required double Function() readCurrentWindowDpr,
  required Future<void> Function(Size size) setSize,
  required Future<void> Function(Offset position) setPosition,
}) async {
  if ((placement.targetDpr - initialWindowDpr).abs() <= 0.001) return;
  await Future<void>.delayed(Duration.zero);
  final postMoveDpr = _sanitizeOverlayDpr(
    readCurrentWindowDpr(),
    fallback: placement.targetDpr,
  );
  final scaleFactor = placement.targetDpr / postMoveDpr;
  await setSize(Size(
    logicalSize.width * scaleFactor,
    logicalSize.height * scaleFactor,
  ));
  await setPosition(Offset(
    placement.physicalPosition.dx / postMoveDpr,
    placement.physicalPosition.dy / postMoveDpr,
  ));
}

// 下发悬浮窗尺寸与位置并在跨屏 DPR 变化时二次校准
@visibleForTesting
Future<ResolvedOverlayPlacement> applyOverlayWindowPlacement({
  required Offset normalizedPosition,
  required Size logicalSize,
  required List<DisplayMonitorInfo> monitors,
  required double Function() readCurrentWindowDpr,
  required Future<void> Function(Size size) setSize,
  required Future<void> Function(Offset position) setPosition,
}) async {
  final initialWindowDpr = _sanitizeOverlayDpr(readCurrentWindowDpr());
  final placement = resolveOverlayPlacement(
    normalizedPosition: normalizedPosition,
    logicalSize: logicalSize,
    monitors: monitors,
    fallbackDpr: initialWindowDpr,
  );
  await setSize(logicalSize);
  await setPosition(Offset(
    placement.physicalPosition.dx / initialWindowDpr,
    placement.physicalPosition.dy / initialWindowDpr,
  ));
  await recalibrateOverlayDprIfNeeded(
    placement: placement,
    initialWindowDpr: initialWindowDpr,
    logicalSize: logicalSize,
    readCurrentWindowDpr: readCurrentWindowDpr,
    setSize: setSize,
    setPosition: setPosition,
  );
  return placement;
}

const Map<String, NavigationDirection> _directionByName = {
  'up': NavigationDirection.up,
  'down': NavigationDirection.down,
  'left': NavigationDirection.left,
  'right': NavigationDirection.right,
};

const Map<String, int> _filterTypeByCommand = {
  'toggle_smoke': GrenadeType.smoke,
  'toggle_flash': GrenadeType.flash,
  'toggle_molotov': GrenadeType.molotov,
  'toggle_he': GrenadeType.he,
  'toggle_wallbang': GrenadeType.wallbang,
};

const Map<String, NavigationDirection> _navigateDirectionByCommand = {
  'navigate_up': NavigationDirection.up,
  'navigate_down': NavigationDirection.down,
  'navigate_left': NavigationDirection.left,
  'navigate_right': NavigationDirection.right,
};

NavigationDirection? _parseDirection(Object? dirRaw) =>
    dirRaw is String ? _directionByName[dirRaw] : null;

// 悬浮窗显隐串口队列与代次状态协调器
@visibleForTesting
class OverlayVisibilityCoordinator {
  final ValueNotifier<bool> isVisibleNotifier;
  final Future<void> Function()? _showNativeOverlay;
  final Future<void> Function()? _hideNativeOverlay;
  final Future<void> Function()? _pauseVideoPlayback;
  final Future<void> Function()? _exitFullscreenPreview;
  final Future<void> Function()? _persistBounds;
  final VoidCallback? _stopAllNavigation;
  final VoidCallback? _sendHiddenEvent;
  final Future<void> Function()? _onCloseProcess;

  final SerialActionQueue _visibilityQueue = SerialActionQueue();
  int _visibilityEpoch = 0;
  bool _desiredVisible = false;
  bool _isClosingProcess = false;

  OverlayVisibilityCoordinator({
    ValueNotifier<bool>? isVisibleNotifier,
    Future<void> Function()? showNativeOverlay,
    Future<void> Function()? hideNativeOverlay,
    Future<void> Function()? pauseVideoPlayback,
    Future<void> Function()? exitFullscreenPreview,
    Future<void> Function()? persistBounds,
    VoidCallback? stopAllNavigation,
    VoidCallback? sendHiddenEvent,
    Future<void> Function()? onCloseProcess,
  })  : isVisibleNotifier = isVisibleNotifier ?? ValueNotifier<bool>(false),
        _showNativeOverlay = showNativeOverlay,
        _hideNativeOverlay = hideNativeOverlay,
        _pauseVideoPlayback = pauseVideoPlayback,
        _exitFullscreenPreview = exitFullscreenPreview,
        _persistBounds = persistBounds,
        _stopAllNavigation = stopAllNavigation,
        _sendHiddenEvent = sendHiddenEvent,
        _onCloseProcess = onCloseProcess;

  bool get isClosingProcess => _isClosingProcess;
  bool get desiredVisible => _desiredVisible;

  Future<void> enqueueVisibilityOp(Future<void> Function() task) {
    return _visibilityQueue.run(task);
  }

  Future<void> _teardownVisibleOverlay({bool Function()? isStale}) async {
    await _pauseVideoPlayback?.call();
    await _exitFullscreenPreview?.call();
    if (isStale?.call() == true) return;
    if (isVisibleNotifier.value) {
      await _persistBounds?.call();
    }
    if (isStale?.call() == true) return;
    _stopAllNavigation?.call();
    isVisibleNotifier.value = false;
  }

  Future<void> hideOverlay({bool notifyMain = false}) {
    if (_isClosingProcess) return Future<void>.value();
    final epoch = ++_visibilityEpoch;
    _desiredVisible = false;
    return enqueueVisibilityOp(() async {
      bool isStale() =>
          _isClosingProcess || epoch != _visibilityEpoch || _desiredVisible;
      if (isStale()) return;
      if (!isVisibleNotifier.value) {
        if (notifyMain && !isStale()) {
          _sendHiddenEvent?.call();
        }
        return;
      }
      await _teardownVisibleOverlay(isStale: isStale);
      if (isStale()) return;
      await _hideNativeOverlay?.call();
      if (notifyMain && !isStale()) {
        _sendHiddenEvent?.call();
      }
    });
  }

  Future<void> showOverlay() {
    if (_isClosingProcess) return Future<void>.value();
    final epoch = ++_visibilityEpoch;
    _desiredVisible = true;
    return enqueueVisibilityOp(() async {
      if (_isClosingProcess || epoch != _visibilityEpoch || !_desiredVisible) {
        return;
      }
      isVisibleNotifier.value = true;
      await _showNativeOverlay?.call();
    });
  }

  Future<void> closeOverlayProcess() {
    _isClosingProcess = true;
    ++_visibilityEpoch;
    _desiredVisible = false;
    return enqueueVisibilityOp(() async {
      await _teardownVisibleOverlay();
      await _onCloseProcess?.call();
    });
  }
}

// 运行悬浮窗独立子进程
Future<void> runOverlayProcess(List<String> args) async {
  final ipcArgs = OverlayIpcClient.parseArgs(args);
  if (ipcArgs == null) {
    exit(0);
  }

  final client = OverlayIpcClient(port: ipcArgs.port, token: ipcArgs.token);
  client.onDisconnected = () => exit(0);

  late final OverlayInitConfig initConfig;
  try {
    initConfig = await client.connectAndAwaitInit();
  } catch (_) {
    exit(0);
  }

  GrenadeTypeIcon.useLegacy = initConfig.useLegacyIcons;

  await windowManager.ensureInitialized();
  final size = SettingsService.calculateSizePixels(initConfig.sizeIndex);

  const windowOptions = WindowOptions(
    minimumSize: Size(300, 400),
    center: false,
    backgroundColor: Colors.transparent,
    skipTaskbar: true,
    titleBarStyle: TitleBarStyle.hidden,
    alwaysOnTop: true,
  );

  await windowManager.waitUntilReadyToShow(windowOptions, () {});
  await applyOverlayWindowPlacement(
    normalizedPosition: Offset(initConfig.x, initConfig.y),
    logicalSize: Size(size.$1, size.$2),
    monitors: enumerateWindowsDisplayMonitors(),
    readCurrentWindowDpr: currentOverlayWindowDpr,
    setSize: windowManager.setSize,
    setPosition: windowManager.setPosition,
  );

  final overlayState = OverlayStateService();
  overlayState.initOverlaySizeIndex(initConfig.sizeIndex);
  overlayState.setOpacity(initConfig.opacity);
  overlayState.setShowUpperFloorOnLower(initConfig.showUpperFloorOnLower);
  overlayState.setNavSpeedLevel(initConfig.navSpeedLevel);
  if (initConfig.mapSnapshot != null) {
    overlayState.applyMapSnapshot(initConfig.mapSnapshot!);
  }

  final overlayAppKey = GlobalKey<OverlayWindowAppState>();
  final isOverlayVisibleNotifier = ValueNotifier<bool>(false);
  const overlayWindowChannel = MethodChannel('grenade_helper/overlay_window');

  Future<void> setNativeOverlayVisibility({required bool visible}) async {
    try {
      if (Platform.isWindows) {
        await overlayWindowChannel.invokeMethod<void>(
          visible ? 'showNoActivate' : 'hide',
        );
      } else if (visible) {
        await windowManager.show(inactive: true);
      } else {
        await windowManager.hide();
      }
    } catch (e) {
      debugPrint(
        '[OverlayProcess] Failed to ${visible ? "show" : "hide"} native overlay: $e',
      );
    }
  }

  Future<void> persistOverlayBounds() async {
    try {
      final windowState = overlayAppKey.currentState?.windowState;
      final preferredPosition = windowState?.persistedWindowPosition;
      final position =
          preferredPosition ?? (await windowManager.getBounds()).topLeft;
      if (!position.dx.isFinite || !position.dy.isFinite) return;
      final windowDpr = preferredPosition != null
          ? (windowState?.persistedWindowDpr ?? currentOverlayWindowDpr())
          : currentOverlayWindowDpr();
      final normalized = normalizeOverlayPositionForStorage(
        logicalPosition: position,
        currentWindowDpr: windowDpr,
        monitors: enumerateWindowsDisplayMonitors(),
      );
      if (!normalized.dx.isFinite || !normalized.dy.isFinite) return;
      client.sendEvent('bounds_changed', {
        'x': normalized.dx,
        'y': normalized.dy,
      });
    } catch (e) {
      debugPrint('[OverlayProcess] Failed to persist overlay bounds: $e');
    }
  }

  Future<void> pauseOverlayVideoPlayback() async {
    try {
      await overlayAppKey.currentState?.windowState?.pauseActiveVideoPlayback();
    } catch (e) {
      debugPrint('[OverlayProcess] Failed to pause overlay video: $e');
    }
  }

  bool blocksDirectionalNavigation() =>
      overlayAppKey.currentState?.windowState?.blocksDirectionalNavigation ==
      true;

  final visibilityCoordinator = OverlayVisibilityCoordinator(
    isVisibleNotifier: isOverlayVisibleNotifier,
    showNativeOverlay: () => setNativeOverlayVisibility(visible: true),
    hideNativeOverlay: () => setNativeOverlayVisibility(visible: false),
    pauseVideoPlayback: pauseOverlayVideoPlayback,
    exitFullscreenPreview: () async {
      await overlayAppKey.currentState?.windowState
          ?.exitFullscreenPreviewIfNeeded();
    },
    persistBounds: persistOverlayBounds,
    stopAllNavigation: overlayState.stopAllNavigation,
    sendHiddenEvent: () => client.sendEvent('hidden'),
    onCloseProcess: () async {
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await client.close();
      exit(0);
    },
  );

  runApp(
    ExcludeSemantics(
      excluding: !kIsWeb && Platform.isWindows,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          brightness: Brightness.dark,
          primarySwatch: Colors.orange,
          scaffoldBackgroundColor: Colors.transparent,
          useMaterial3: true,
        ),
        home: OverlayWindowApp(
          key: overlayAppKey,
          initialHotkeys: initConfig.hotkeys,
          overlayState: overlayState,
          isVisibleListenable: visibilityCoordinator.isVisibleNotifier,
          onClose: () => visibilityCoordinator.hideOverlay(notifyMain: true),
          onMinimize: () => visibilityCoordinator.hideOverlay(notifyMain: true),
          onNavSpeedChanged: (speed) => client.sendEvent(
            'nav_speed_changed',
            {'speed': speed},
          ),
        ),
      ),
    ),
  );

  await bindOverlayClientWhenMounted(
    client: client,
    overlayAppKey: overlayAppKey,
    isDisposed: () => visibilityCoordinator.isClosingProcess,
    onCommand: (command, cmdArgs) async {
      await handleOverlayCommandForTesting(
        command: command,
        cmdArgs: cmdArgs,
        client: client,
        overlayState: overlayState,
        overlayAppKey: overlayAppKey,
        showOverlay: visibilityCoordinator.showOverlay,
        hideOverlay: visibilityCoordinator.hideOverlay,
        closeOverlayProcess: visibilityCoordinator.closeOverlayProcess,
        enqueueVisibilityOp: visibilityCoordinator.enqueueVisibilityOp,
        blocksDirectionalNavigation: blocksDirectionalNavigation,
        isClosing: () => visibilityCoordinator.isClosingProcess,
        isDesiredVisible: () => visibilityCoordinator.desiredVisible,
        isOverlayVisibleNotifier: visibilityCoordinator.isVisibleNotifier,
      );
    },
  );
}

// 等待首帧悬浮窗组件树挂载就绪后再绑定指令处理器并上报 ready
@visibleForTesting
Future<void> bindOverlayClientWhenMounted({
  required OverlayIpcClient client,
  required GlobalKey<OverlayWindowAppState> overlayAppKey,
  required OverlayCommandHandler onCommand,
  WidgetsBinding? binding,
  bool Function()? isDisposed,
}) async {
  final activeBinding = binding ?? WidgetsBinding.instance;
  bool isMountedReady() => overlayAppKey.currentState?.windowState != null;
  var attempts = 0;
  while (!isMountedReady() && attempts < 20) {
    if (isDisposed?.call() == true) return;
    attempts++;
    final frameCompleter = Completer<void>();
    activeBinding.addPostFrameCallback((_) {
      if (!frameCompleter.isCompleted) {
        frameCompleter.complete();
      }
    });
    if (activeBinding.framesEnabled) {
      activeBinding.scheduleFrame();
    } else if (activeBinding.schedulerPhase == SchedulerPhase.idle) {
      // 隐藏子进程 framesEnabled 为 false 时先让出事件循环，必要时触发 warm-up frame
      await Future<void>.delayed(Duration.zero);
      if (isDisposed?.call() == true) return;
      if (!frameCompleter.isCompleted &&
          activeBinding.schedulerPhase == SchedulerPhase.idle) {
        activeBinding.scheduleWarmUpFrame();
      }
    }
    await frameCompleter.future.timeout(
      const Duration(milliseconds: 100),
      onTimeout: () {},
    );
  }
  if (isDisposed?.call() == true) return;
  client.onCommand = onCommand;
  client.sendEvent('ready');
}

final Set<String> _interactiveOverlayCommands = {
  ..._filterTypeByCommand.keys,
  ..._navigateDirectionByCommand.keys,
  'prev_grenade',
  'next_grenade',
  'prev_step',
  'next_step',
  'toggle_play_pause',
  'increase_nav_speed',
  'decrease_nav_speed',
  'scroll_up',
  'scroll_down',
};

const Set<String> _configSyncOverlayCommands = {
  'set_map_snapshot',
  'clear_map',
  'update_opacity',
  'update_nav_speed',
  'update_size',
  'set_legacy_icons',
  'set_show_upper_on_lower',
  'reload_hotkeys',
};

// 分发悬浮窗 IPC 指令并执行显隐与关闭态守卫（同时供单测直调）
@visibleForTesting
Future<void> handleOverlayCommandForTesting({
  required String command,
  Map<String, dynamic>? cmdArgs,
  OverlayIpcClient? client,
  required OverlayStateService overlayState,
  GlobalKey<OverlayWindowAppState>? overlayAppKey,
  Future<void> Function()? showOverlay,
  Future<void> Function({bool notifyMain})? hideOverlay,
  Future<void> Function()? closeOverlayProcess,
  Future<void> Function(Future<void> Function() task)? enqueueVisibilityOp,
  bool Function()? blocksDirectionalNavigation,
  bool Function()? isClosing,
  bool Function()? isDesiredVisible,
  ValueListenable<bool>? isOverlayVisibleNotifier,
}) async {
  bool closing() => isClosing?.call() == true;
  bool blocked() => blocksDirectionalNavigation?.call() == true;
  bool isInteractiveReady() =>
      !closing() &&
      (isDesiredVisible?.call() ?? true) &&
      (isOverlayVisibleNotifier?.value ?? true);
  if (_interactiveOverlayCommands.contains(command) && !isInteractiveReady()) {
    return;
  }
  if (_configSyncOverlayCommands.contains(command) && closing()) {
    return;
  }

  final filterType = _filterTypeByCommand[command];
  if (filterType != null) {
    overlayState.toggleFilter(filterType);
    return;
  }
  final navDir = _navigateDirectionByCommand[command];
  if (navDir != null) {
    if (!blocked()) {
      overlayState.navigateDirection(navDir);
    }
    return;
  }

  switch (command) {
    case 'set_map_snapshot':
      if (cmdArgs != null) {
        overlayState.applyMapSnapshot(OverlayMapSnapshot.fromJson(cmdArgs));
      }
      break;
    case 'clear_map':
      overlayState.clearMap();
      break;
    case 'show_overlay':
      await showOverlay?.call();
      break;
    case 'hide_overlay':
      await hideOverlay?.call();
      break;
    case 'close':
      await closeOverlayProcess?.call();
      break;
    case 'prev_grenade':
      overlayState.prevGrenade();
      break;
    case 'next_grenade':
      overlayState.nextGrenade();
      break;
    case 'prev_step':
      overlayState.prevStep();
      break;
    case 'next_step':
      overlayState.nextStep();
      break;
    case 'start_navigation':
      if (!isInteractiveReady() || blocked()) {
        overlayState.stopAllNavigation();
        return;
      }
      final dir = _parseDirection(cmdArgs?['direction']);
      if (dir != null) {
        overlayState.startNavigation(
          dir,
          isRepeat: cmdArgs?['isRepeat'] == true,
        );
      }
      break;
    case 'stop_navigation':
      final dir = _parseDirection(cmdArgs?['direction']);
      if (dir != null) overlayState.stopNavigation(dir);
      break;
    case 'stop_all_navigation':
      overlayState.stopAllNavigation();
      break;
    case 'toggle_play_pause':
      overlayState.triggerVideoTogglePlayPause();
      break;
    case 'toggle_media_fullscreen_preview':
      Future<void> togglePreview() async {
        if (!isInteractiveReady()) return;
        await overlayAppKey?.currentState?.windowState
            ?.toggleMediaFullscreenPreview();
      }
      if (enqueueVisibilityOp != null) {
        await enqueueVisibilityOp(togglePreview);
      } else {
        await togglePreview();
      }
      break;
    case 'update_opacity':
      final opacity = normalizeOverlayOpacity(
        readOverlayFiniteDouble(cmdArgs?['opacity'], 0.9),
      );
      overlayState.setOpacity(opacity);
      break;
    case 'update_nav_speed':
      final speed =
          (tryReadOverlayInt(cmdArgs?['speed'], round: true) ?? 3).clamp(1, 5);
      overlayState.setNavSpeedLevel(speed);
      break;
    case 'update_size':
      final sizeIndex =
          (tryReadOverlayInt(cmdArgs?['sizeIndex']) ?? 1).clamp(0, 2);
      await overlayState.setOverlaySize(sizeIndex);
      break;
    case 'increase_nav_speed':
    case 'decrease_nav_speed':
      if (command == 'increase_nav_speed') {
        overlayState.increaseNavSpeed();
      } else {
        overlayState.decreaseNavSpeed();
      }
      client?.sendEvent('nav_speed_changed', {
        'speed': overlayState.navSpeedLevel,
      });
      break;
    case 'scroll_up':
    case 'scroll_down':
      overlayAppKey?.currentState?.windowState
          ?.scrollContent(command == 'scroll_up' ? -300 : 300);
      break;
    case 'set_legacy_icons':
      GrenadeTypeIcon.useLegacy = cmdArgs?['value'] == true;
      overlayState.refresh();
      break;
    case 'set_show_upper_on_lower':
      overlayState.setShowUpperFloorOnLower(cmdArgs?['value'] == true);
      break;
    case 'reload_hotkeys':
      final rawHotkeys = cmdArgs?['hotkeys'];
      if (rawHotkeys is Map) {
        final hotkeys = OverlayInitConfig.decodeHotkeys(rawHotkeys);
        overlayAppKey?.currentState?.applyHotkeys(hotkeys);
      }
      break;
    case 'release_media':
      final requestId = tryReadOverlayInt(cmdArgs?['requestId']);
      final rawPaths = cmdArgs?['paths'];
      final paths = rawPaths is List
          ? rawPaths.whereType<String>().toList(growable: false)
          : const <String>[];
      await MediaHandleService.releaseLocalPaths(paths);
      if (requestId != null) {
        client?.sendEvent('media_released', {'requestId': requestId});
      }
      break;
  }
}

// 悬浮窗独立窗口宿主组件
class OverlayWindowApp extends StatefulWidget {
  final Map<HotkeyAction, HotkeyConfig> initialHotkeys;
  final OverlayStateService overlayState;
  final ValueListenable<bool> isVisibleListenable;
  final AsyncCallback onClose;
  final AsyncCallback onMinimize;
  final ValueChanged<int>? onNavSpeedChanged;

  const OverlayWindowApp({
    super.key,
    required this.initialHotkeys,
    required this.overlayState,
    required this.isVisibleListenable,
    required this.onClose,
    required this.onMinimize,
    this.onNavSpeedChanged,
  });

  @override
  State<OverlayWindowApp> createState() => OverlayWindowAppState();
}

class OverlayWindowAppState extends State<OverlayWindowApp> {
  final GlobalKey<OverlayWindowState> overlayWindowKey = GlobalKey();
  late Map<HotkeyAction, HotkeyConfig> _latestHotkeys =
      Map<HotkeyAction, HotkeyConfig>.from(widget.initialHotkeys);

  OverlayWindowState? get windowState => overlayWindowKey.currentState;

  void applyHotkeys(Map<HotkeyAction, HotkeyConfig> hotkeys) {
    _latestHotkeys = Map<HotkeyAction, HotkeyConfig>.from(hotkeys);
    windowState?.reloadHotkeys(_latestHotkeys);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: ValueListenableBuilder<bool>(
        valueListenable: widget.isVisibleListenable,
        builder: (context, isVisible, _) {
          return OverlayWindow(
            key: overlayWindowKey,
            initialHotkeys: _latestHotkeys,
            overlayState: widget.overlayState,
            isVisible: isVisible,
            onClose: widget.onClose,
            onMinimize: widget.onMinimize,
            onNavSpeedChanged: widget.onNavSpeedChanged,
            onStartDrag: () async {
              await windowManager.startDragging();
            },
          );
        },
      ),
    );
  }
}
