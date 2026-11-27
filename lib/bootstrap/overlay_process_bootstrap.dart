import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../models.dart';
import '../models/overlay_snapshot.dart';
import '../screens/overlay_window.dart';
import '../services/media_handle_service.dart';
import '../services/overlay_ipc_client.dart';
import '../services/overlay_state_service.dart';
import '../services/settings_service.dart';
import '../widgets/grenade_type_icon.dart';

NavigationDirection? _parseDirection(String? dirStr) {
  switch (dirStr) {
    case 'up':
      return NavigationDirection.up;
    case 'down':
      return NavigationDirection.down;
    case 'left':
      return NavigationDirection.left;
    case 'right':
      return NavigationDirection.right;
    default:
      return null;
  }
}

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

  Future<void> _visibilityQueue = Future<void>.value();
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
    final next = _visibilityQueue.then((_) => task());
    _visibilityQueue = next.catchError((Object _) {});
    return next;
  }

  Future<void> hideOverlay({bool notifyMain = false}) {
    if (_isClosingProcess) return Future<void>.value();
    final epoch = ++_visibilityEpoch;
    _desiredVisible = false;
    return enqueueVisibilityOp(() async {
      if (_isClosingProcess || epoch != _visibilityEpoch || _desiredVisible) {
        return;
      }
      if (!isVisibleNotifier.value) {
        if (notifyMain &&
            !_isClosingProcess &&
            epoch == _visibilityEpoch &&
            !_desiredVisible) {
          _sendHiddenEvent?.call();
        }
        return;
      }
      await _pauseVideoPlayback?.call();
      await _exitFullscreenPreview?.call();
      if (_isClosingProcess || epoch != _visibilityEpoch || _desiredVisible) {
        return;
      }
      if (isVisibleNotifier.value) {
        await _persistBounds?.call();
      }
      if (_isClosingProcess || epoch != _visibilityEpoch || _desiredVisible) {
        return;
      }
      _stopAllNavigation?.call();
      isVisibleNotifier.value = false;
      await _hideNativeOverlay?.call();
      if (notifyMain &&
          !_isClosingProcess &&
          epoch == _visibilityEpoch &&
          !_desiredVisible) {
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
      await _pauseVideoPlayback?.call();
      await _exitFullscreenPreview?.call();
      if (isVisibleNotifier.value) {
        await _persistBounds?.call();
      }
      _stopAllNavigation?.call();
      isVisibleNotifier.value = false;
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

  await windowManager.waitUntilReadyToShow(windowOptions, () async {
    await windowManager.setSize(Size(size.$1, size.$2));
    await windowManager.setPosition(Offset(initConfig.x, initConfig.y));
  });

  final overlayState = OverlayStateService();
  overlayState.initOverlaySizeIndex(initConfig.sizeIndex);
  overlayState.setOpacity(initConfig.opacity);
  overlayState.setNavSpeedLevel(initConfig.navSpeedLevel);
  if (initConfig.mapSnapshot != null) {
    overlayState.applyMapSnapshot(initConfig.mapSnapshot!);
  }

  final overlayAppKey = GlobalKey<OverlayWindowAppState>();
  final isOverlayVisibleNotifier = ValueNotifier<bool>(false);
  const overlayWindowChannel = MethodChannel('grenade_helper/overlay_window');

  Future<void> showNativeOverlay() async {
    try {
      if (Platform.isWindows) {
        await overlayWindowChannel.invokeMethod<void>('showNoActivate');
      } else {
        await windowManager.show(inactive: true);
      }
    } catch (e) {
      debugPrint('[OverlayProcess] Failed to show native overlay: $e');
    }
  }

  Future<void> hideNativeOverlay() async {
    try {
      if (Platform.isWindows) {
        await overlayWindowChannel.invokeMethod<void>('hide');
      } else {
        await windowManager.hide();
      }
    } catch (e) {
      debugPrint('[OverlayProcess] Failed to hide native overlay: $e');
    }
  }

  Future<void> persistOverlayBounds() async {
    try {
      final preferredPosition = overlayAppKey
          .currentState?.overlayWindowKey.currentState?.persistedWindowPosition;
      final position =
          preferredPosition ?? (await windowManager.getBounds()).topLeft;
      if (!position.dx.isFinite || !position.dy.isFinite) return;
      client.sendEvent('bounds_changed', {
        'x': position.dx,
        'y': position.dy,
      });
    } catch (e) {
      debugPrint('[OverlayProcess] Failed to persist overlay bounds: $e');
    }
  }

  Future<void> pauseOverlayVideoPlayback() async {
    try {
      await overlayAppKey.currentState?.overlayWindowKey.currentState
          ?.pauseActiveVideoPlayback();
    } catch (e) {
      debugPrint('[OverlayProcess] Failed to pause overlay video: $e');
    }
  }

  bool blocksDirectionalNavigation() {
    return overlayAppKey.currentState?.overlayWindowKey.currentState
            ?.blocksDirectionalNavigation ==
        true;
  }

  final visibilityCoordinator = OverlayVisibilityCoordinator(
    isVisibleNotifier: isOverlayVisibleNotifier,
    showNativeOverlay: showNativeOverlay,
    hideNativeOverlay: hideNativeOverlay,
    pauseVideoPlayback: pauseOverlayVideoPlayback,
    exitFullscreenPreview: () async {
      await overlayAppKey.currentState?.overlayWindowKey.currentState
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

  client.onCommand = (command, cmdArgs) async {
    await _handleOverlayCommand(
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
  };

  client.sendEvent('ready');
}

const Set<String> _interactiveOverlayCommands = {
  'prev_grenade',
  'next_grenade',
  'prev_step',
  'next_step',
  'toggle_smoke',
  'toggle_flash',
  'toggle_molotov',
  'toggle_he',
  'toggle_wallbang',
  'navigate_up',
  'navigate_down',
  'navigate_left',
  'navigate_right',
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
  'reload_hotkeys',
};

class _AlwaysTrueListenable implements ValueListenable<bool> {
  const _AlwaysTrueListenable();

  @override
  bool get value => true;

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}

Future<void> _noopAsync() async {}

Future<void> _noopHideOverlay({bool notifyMain = false}) async {}

Future<void> _directVisibilityOp(Future<void> Function() task) => task();

bool _returnFalse() => false;

bool _returnTrue() => true;

// 供单测直接验证真实命令分发与显隐关闭态守卫逻辑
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
}) {
  return _handleOverlayCommand(
    command: command,
    cmdArgs: cmdArgs,
    client: client ?? OverlayIpcClient(port: 0, token: 'test'),
    overlayState: overlayState,
    overlayAppKey: overlayAppKey ?? GlobalKey<OverlayWindowAppState>(),
    showOverlay: showOverlay ?? _noopAsync,
    hideOverlay: hideOverlay ?? _noopHideOverlay,
    closeOverlayProcess: closeOverlayProcess ?? _noopAsync,
    enqueueVisibilityOp: enqueueVisibilityOp ?? _directVisibilityOp,
    blocksDirectionalNavigation: blocksDirectionalNavigation ?? _returnFalse,
    isClosing: isClosing ?? _returnFalse,
    isDesiredVisible: isDesiredVisible ?? _returnTrue,
    isOverlayVisibleNotifier:
        isOverlayVisibleNotifier ?? const _AlwaysTrueListenable(),
  );
}

Future<void> _handleOverlayCommand({
  required String command,
  required Map<String, dynamic>? cmdArgs,
  required OverlayIpcClient client,
  required OverlayStateService overlayState,
  required GlobalKey<OverlayWindowAppState> overlayAppKey,
  required Future<void> Function() showOverlay,
  required Future<void> Function({bool notifyMain}) hideOverlay,
  required Future<void> Function() closeOverlayProcess,
  required Future<void> Function(Future<void> Function() task)
      enqueueVisibilityOp,
  required bool Function() blocksDirectionalNavigation,
  required bool Function() isClosing,
  required bool Function() isDesiredVisible,
  required ValueListenable<bool> isOverlayVisibleNotifier,
}) async {
  bool isInteractiveReady() =>
      !isClosing() && isDesiredVisible() && isOverlayVisibleNotifier.value;
  if (_interactiveOverlayCommands.contains(command) && !isInteractiveReady()) {
    return;
  }
  if (_configSyncOverlayCommands.contains(command) && isClosing()) {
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
      await showOverlay();
      break;
    case 'hide_overlay':
      await hideOverlay();
      break;
    case 'close':
      await closeOverlayProcess();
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
    case 'toggle_smoke':
      overlayState.toggleFilter(GrenadeType.smoke);
      break;
    case 'toggle_flash':
      overlayState.toggleFilter(GrenadeType.flash);
      break;
    case 'toggle_molotov':
      overlayState.toggleFilter(GrenadeType.molotov);
      break;
    case 'toggle_he':
      overlayState.toggleFilter(GrenadeType.he);
      break;
    case 'toggle_wallbang':
      overlayState.toggleFilter(GrenadeType.wallbang);
      break;
    case 'navigate_up':
      if (!blocksDirectionalNavigation()) {
        overlayState.navigateDirection(NavigationDirection.up);
      }
      break;
    case 'navigate_down':
      if (!blocksDirectionalNavigation()) {
        overlayState.navigateDirection(NavigationDirection.down);
      }
      break;
    case 'navigate_left':
      if (!blocksDirectionalNavigation()) {
        overlayState.navigateDirection(NavigationDirection.left);
      }
      break;
    case 'navigate_right':
      if (!blocksDirectionalNavigation()) {
        overlayState.navigateDirection(NavigationDirection.right);
      }
      break;
    case 'start_navigation':
      if (!isInteractiveReady() || blocksDirectionalNavigation()) {
        overlayState.stopAllNavigation();
        return;
      }
      final dir = _parseDirection(cmdArgs?['direction'] as String?);
      if (dir != null) {
        overlayState.startNavigation(dir);
      }
      break;
    case 'stop_navigation':
      final dir = _parseDirection(cmdArgs?['direction'] as String?);
      if (dir != null) overlayState.stopNavigation(dir);
      break;
    case 'stop_all_navigation':
      overlayState.stopAllNavigation();
      break;
    case 'toggle_play_pause':
      overlayState.triggerVideoTogglePlayPause();
      break;
    case 'toggle_media_fullscreen_preview':
      await enqueueVisibilityOp(() async {
        if (isClosing() ||
            !isDesiredVisible() ||
            !isOverlayVisibleNotifier.value) {
          return;
        }
        await overlayAppKey.currentState?.overlayWindowKey.currentState
            ?.toggleMediaFullscreenPreview();
      });
      break;
    case 'update_opacity':
      final opacity = (cmdArgs?['opacity'] as num?)?.toDouble() ?? 0.9;
      overlayState.setOpacity(opacity);
      break;
    case 'update_nav_speed':
      final speed = (cmdArgs?['speed'] as num?)?.round() ?? 3;
      overlayState.setNavSpeedLevel(speed);
      break;
    case 'update_size':
      final sizeIndex = (cmdArgs?['sizeIndex'] as num?)?.toInt() ?? 1;
      await overlayState.setOverlaySize(sizeIndex);
      break;
    case 'increase_nav_speed':
      overlayState.increaseNavSpeed();
      client.sendEvent('nav_speed_changed', {
        'speed': overlayState.navSpeedLevel,
      });
      break;
    case 'decrease_nav_speed':
      overlayState.decreaseNavSpeed();
      client.sendEvent('nav_speed_changed', {
        'speed': overlayState.navSpeedLevel,
      });
      break;
    case 'scroll_up':
      overlayAppKey.currentState?.overlayWindowKey.currentState
          ?.scrollContent(-300);
      break;
    case 'scroll_down':
      overlayAppKey.currentState?.overlayWindowKey.currentState
          ?.scrollContent(300);
      break;
    case 'set_legacy_icons':
      GrenadeTypeIcon.useLegacy = cmdArgs?['value'] == true;
      overlayState.refresh();
      break;
    case 'reload_hotkeys':
      final rawHotkeys = cmdArgs?['hotkeys'];
      if (rawHotkeys is Map) {
        final hotkeys = OverlayInitConfig.decodeHotkeys(rawHotkeys);
        overlayAppKey.currentState?.overlayWindowKey.currentState
            ?.reloadHotkeys(hotkeys);
      }
      break;
    case 'release_media':
      final requestId = (cmdArgs?['requestId'] as num?)?.toInt();
      final rawPaths = (cmdArgs?['paths'] as List?) ?? const [];
      final paths = rawPaths.whereType<String>().toList(growable: false);
      await MediaHandleService.releaseLocalPaths(paths);
      if (requestId != null) {
        client.sendEvent('media_released', {'requestId': requestId});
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: ValueListenableBuilder<bool>(
        valueListenable: widget.isVisibleListenable,
        builder: (context, isVisible, _) {
          return OverlayWindow(
            key: overlayWindowKey,
            initialHotkeys: widget.initialHotkeys,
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
