// ignore_for_file: unnecessary_getters_setters

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'hotkey_service.dart';
import 'settings_service.dart';

// 管理系统主窗口、系统托盘与悬浮窗显隐生命周期
class WindowService with TrayListener, WindowListener {
  final SettingsService _settings;
  HotkeyService? _hotkeyService;

  bool _isOverlayVisible = false;
  bool _targetOverlayVisible = false;
  bool _isMainWindowVisible = true;
  bool _isMainWindowFocused = false;
  bool _isExiting = false;
  bool _isDisposed = false;
  int _overlayOpEpoch = 0;
  Future<void> _overlaySyncQueue = Future<void>.value();
  Future<void>? _exitFuture;
  final Set<Future<void> Function()> _beforeCloseDatabaseHooks =
      <Future<void> Function()>{};

  void Function()? onShowMainWindow;
  FutureOr<void> Function()? onShowOverlay;
  FutureOr<void> Function()? onHideOverlay;
  Future<void> Function()? onExitApp;
  Future<void> Function()? onCloseDatabase;

  WindowService(this._settings);

  void addBeforeCloseDatabaseHook(Future<void> Function() hook) {
    if (_isDisposed) return;
    _beforeCloseDatabaseHooks.add(hook);
  }

  void removeBeforeCloseDatabaseHook(Future<void> Function() hook) {
    _beforeCloseDatabaseHooks.remove(hook);
  }

  void setHotkeyService(HotkeyService service) {
    _hotkeyService = service;
    service.setMainWindowFocused(_isMainWindowFocused);
  }

  bool get isOverlayVisible => _isOverlayVisible;
  set isOverlayVisible(bool value) {
    ++_overlayOpEpoch;
    _isOverlayVisible = value;
    _targetOverlayVisible = value;
  }

  bool get isMainWindowVisible => _isMainWindowVisible;
  bool get isMainWindowFocused => _isMainWindowFocused;

  void _setMainWindowFocused(bool focused) {
    if (_isMainWindowFocused == focused) return;
    _isMainWindowFocused = focused;
    _hotkeyService?.setMainWindowFocused(focused);
  }

  Future<void> init() async {
    if (!SettingsService.isDesktop || _isDisposed) return;

    await windowManager.ensureInitialized();
    if (_isDisposed) return;
    const windowOptions = WindowOptions(
      size: Size(1200, 800),
      minimumSize: Size(800, 600),
      center: true,
      backgroundColor: Colors.transparent,
      skipTaskbar: false,
      titleBarStyle: TitleBarStyle.normal,
    );

    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.show();
      await windowManager.focus();
    });
    if (_isDisposed) return;

    var focused = true;
    try {
      focused = await windowManager.isFocused();
    } catch (_) {
      focused = true;
    }
    if (_isDisposed) return;
    _setMainWindowFocused(focused);

    // 拦截窗口关闭以支持最小化到托盘
    await windowManager.setPreventClose(true);
    if (_isDisposed) {
      try {
        await windowManager.setPreventClose(false);
      } catch (_) {}
      return;
    }
    windowManager.addListener(this);
    await _initTray();
    if (_isDisposed) {
      _removeListeners();
      try {
        await trayManager.destroy();
      } catch (_) {}
    }
  }

  Future<void> _initTray() async {
    trayManager.addListener(this);
    try {
      await trayManager.setIcon('assets/icons/app_icon.ico');
      await trayManager.setToolTip('Grenade Helper');
      await _updateTrayMenu();
    } catch (e) {
      debugPrint('Failed to initialize tray: $e');
    }
  }

  Future<void> _updateTrayMenu() async {
    final menu = Menu(
      items: [
        MenuItem(key: 'show_main', label: '显示主窗口'),
        MenuItem(
          key: 'show_overlay',
          label: _isOverlayVisible ? '隐藏悬浮窗' : '显示悬浮窗',
        ),
        MenuItem.separator(),
        MenuItem(key: 'exit', label: '退出程序'),
      ],
    );
    try {
      await trayManager.setContextMenu(menu);
    } catch (e) {
      debugPrint('[WindowService] Failed to update tray menu: $e');
    }
  }

  void _guardAsync(Future<void> future, String context) {
    unawaited(
      future.catchError((Object e) {
        debugPrint('[WindowService] $context failed: $e');
      }),
    );
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show_main':
        _guardAsync(showMainWindow(), 'showMainWindow');
      case 'show_overlay':
        _guardAsync(
          _targetOverlayVisible ? hideOverlay() : showOverlay(),
          'toggleOverlayFromTray',
        );
      case 'exit':
        _guardAsync(forceExitApp(), 'forceExitApp');
    }
  }

  @override
  void onTrayIconMouseDown() {
    _guardAsync(showMainWindow(), 'onTrayIconMouseDown');
  }

  @override
  void onTrayIconRightMouseDown() {
    _guardAsync(trayManager.popUpContextMenu(), 'onTrayIconRightMouseDown');
  }

  @override
  void onWindowFocus() {
    _setMainWindowFocused(true);
  }

  @override
  void onWindowBlur() {
    _setMainWindowFocused(false);
  }

  @override
  void onWindowMinimize() {
    _setMainWindowFocused(false);
  }

  @override
  void onWindowClose() {
    _guardAsync(_handleWindowClose(), 'onWindowClose');
  }

  Future<void> _handleWindowClose() async {
    if (_exitFuture != null) return;
    if (_isExiting) {
      await forceExitApp();
      return;
    }
    if (_settings.getCloseToTray()) {
      await windowManager.hide();
      _isMainWindowVisible = false;
      _setMainWindowFocused(false);
    } else {
      await forceExitApp();
    }
  }

  Future<void> showMainWindow() async {
    if (_isExiting || _exitFuture != null) return;
    await windowManager.show();
    await windowManager.focus();
    _isMainWindowVisible = true;
    _setMainWindowFocused(true);
    onShowMainWindow?.call();
  }

  Future<void> hideMainWindow() async {
    await windowManager.hide();
    _isMainWindowVisible = false;
    _setMainWindowFocused(false);
  }

  Future<void> showOverlay() {
    if (_isExiting || _exitFuture != null) return Future<void>.value();
    final epoch = ++_overlayOpEpoch;
    _targetOverlayVisible = true;
    _isOverlayVisible = true;
    return _enqueueOverlayTransition(
      () => _applyOverlayVisibility(expectedVisible: true, epoch: epoch),
    );
  }

  Future<void> hideOverlay() {
    final epoch = ++_overlayOpEpoch;
    _targetOverlayVisible = false;
    _isOverlayVisible = false;
    return _enqueueOverlayTransition(
      () => _applyOverlayVisibility(expectedVisible: false, epoch: epoch),
    );
  }

  Future<void> toggleOverlay() {
    if (_targetOverlayVisible) {
      return hideOverlay();
    }
    return showOverlay();
  }

  Future<void> _enqueueOverlayTransition(Future<void> Function() task) {
    final next = _overlaySyncQueue.then((_) => task());
    _overlaySyncQueue = next.catchError((Object _) {});
    return next;
  }

  Future<void> _applyOverlayVisibility({
    required bool expectedVisible,
    required int epoch,
  }) async {
    // 每次异步节点后重检目标态与代次，防止过期显示/隐藏操作覆盖最新意图
    if (_targetOverlayVisible != expectedVisible || _overlayOpEpoch != epoch) {
      return;
    }
    if (expectedVisible && (_isExiting || _exitFuture != null)) return;
    _isOverlayVisible = expectedVisible;
    await _updateTrayMenu();
    if (_targetOverlayVisible != expectedVisible || _overlayOpEpoch != epoch) {
      return;
    }
    if (expectedVisible) {
      if (_isExiting || _exitFuture != null) return;
      await _hotkeyService?.registerOverlayHotkeys();
      if (_targetOverlayVisible != expectedVisible ||
          _overlayOpEpoch != epoch ||
          _isExiting ||
          _exitFuture != null) {
        if (!_targetOverlayVisible || _isExiting || _exitFuture != null) {
          await _hotkeyService?.unregisterOverlayHotkeys();
          await _updateTrayMenu();
        }
        return;
      }
      try {
        await onShowOverlay?.call();
      } catch (e) {
        debugPrint('[WindowService] Failed to show overlay: $e');
        // 队列内统一回滚状态并注销悬浮窗热键，严禁重入 hideOverlay 引发队列死锁
        if (_overlayOpEpoch == epoch) {
          _targetOverlayVisible = false;
          _isOverlayVisible = false;
          await _hotkeyService?.unregisterOverlayHotkeys();
          await _updateTrayMenu();
        }
      }
    } else {
      await _hotkeyService?.unregisterOverlayHotkeys();
      if (_targetOverlayVisible != expectedVisible ||
          _overlayOpEpoch != epoch) {
        return;
      }
      try {
        await onHideOverlay?.call();
      } catch (e) {
        debugPrint('[WindowService] Failed to hide overlay: $e');
      }
    }
  }

  Future<void> forceExitApp() {
    _isExiting = true;
    final existing = _exitFuture;
    if (existing != null) return existing;
    final future = _performForceExit();
    _exitFuture = future;
    return future;
  }

  Future<void> _performForceExit() async {
    _isExiting = true;
    try {
      await onExitApp?.call();
    } catch (e) {
      debugPrint('[WindowService] Error in onExitApp: $e');
    }
    try {
      await trayManager.destroy();
    } catch (e) {
      debugPrint('[WindowService] Error destroying tray: $e');
    }
    for (final hook
        in List<Future<void> Function()>.of(_beforeCloseDatabaseHooks)) {
      try {
        await hook();
      } catch (e) {
        debugPrint('[WindowService] Error in beforeCloseDatabaseHook: $e');
      }
    }
    try {
      await onCloseDatabase?.call();
      debugPrint('[WindowService] Database closed successfully.');
    } catch (e) {
      debugPrint('[WindowService] Error closing database: $e');
    }
    try {
      await windowManager.setPreventClose(false);
      await windowManager.close();
      _removeListeners();
    } catch (e) {
      _exitFuture = null;
      debugPrint('[WindowService] Error closing window: $e');
    }
  }

  Future<void> dispose() async {
    _isDisposed = true;
    _setMainWindowFocused(false);
    _beforeCloseDatabaseHooks.clear();
    _removeListeners();
  }

  void _removeListeners() {
    trayManager.removeListener(this);
    windowManager.removeListener(this);
  }
}
