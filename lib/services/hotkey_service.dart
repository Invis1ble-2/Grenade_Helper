import 'dart:async';

import 'package:flutter/foundation.dart';

import '../bootstrap/app_globals.dart' show sendOverlayCommand;
import 'settings_service.dart';
import 'windows_navigation_polling_service.dart';

// 协调桌面端全局热键回调注册与悬浮窗热键启停
class HotkeyService {
  final SettingsService _settings;
  final Map<HotkeyAction, void Function()> _handlers = {};
  final Map<HotkeyAction, void Function()> _keyUpHandlers = {};
  WindowsHotkeyPollingService? _windowsHotkeyPollingService;
  bool _overlayHotkeysRegistered = false;
  bool _targetOverlayHotkeysEnabled = false;
  bool _isRecordingPaused = false;
  bool _isDisposed = false;
  Future<void> _syncQueue = Future<void>.value();

  HotkeyService(this._settings);

  Future<void> init() async {
    if (!SettingsService.isDesktop || _isDisposed) return;

    _windowsHotkeyPollingService ??= WindowsHotkeyPollingService(
      _settings,
      onKeyDown: _dispatchKeyDown,
      onKeyUp: _dispatchKeyUp,
    );
    await _windowsHotkeyPollingService!.init();
    await _enqueueSync(() => _applyOverlayHotkeyState());
  }

  void registerHandler(HotkeyAction action, void Function() handler) {
    _handlers[action] = handler;
  }

  void registerKeyUpHandler(HotkeyAction action, void Function() handler) {
    _keyUpHandlers[action] = handler;
  }

  void unregisterHandler(HotkeyAction action) {
    _handlers.remove(action);
    _keyUpHandlers.remove(action);
  }

  /// 录制热键期间暂停或恢复全部热键响应。
  void setRecordingPaused(bool paused) {
    if (_isDisposed || _isRecordingPaused == paused) return;
    _isRecordingPaused = paused;
    if (paused) {
      sendOverlayCommand('stop_all_navigation');
    }
    unawaited(
      _enqueueSync(() async {
        if (!paused) {
          // 恢复响应时重新同步底层按键状态，避免录键残余按压误触发
          await _windowsHotkeyPollingService?.reloadBindings();
        }
        await _applyOverlayHotkeyState();
      }),
    );
  }

  Future<void> registerOverlayHotkeys() {
    if (_isDisposed) return Future<void>.value();
    _targetOverlayHotkeysEnabled = true;
    return _enqueueSync(() => _applyOverlayHotkeyState());
  }

  Future<void> unregisterOverlayHotkeys() {
    if (_isDisposed) return Future<void>.value();
    _targetOverlayHotkeysEnabled = false;
    return _enqueueSync(() => _applyOverlayHotkeyState());
  }

  Future<void> _enqueueSync(Future<void> Function() task) {
    final next = _syncQueue.then((_) => task(), onError: (_) {});
    _syncQueue = next;
    return next;
  }

  Future<void> _applyOverlayHotkeyState() async {
    if (_isDisposed) return;
    final desired = _targetOverlayHotkeysEnabled && !_isRecordingPaused;
    if (_overlayHotkeysRegistered == desired) return;
    await _windowsHotkeyPollingService?.setOverlayHotkeysEnabled(desired);
    if (_isDisposed) return;
    _overlayHotkeysRegistered = desired;
  }

  Future<void> reloadFromSettings() async {
    await _enqueueSync(() =>
        _windowsHotkeyPollingService?.reloadBindings() ?? Future<void>.value());
    sendOverlayCommand('stop_all_navigation');
    debugPrint('[HotkeyService] Hotkeys reloaded from settings');
  }

  Future<void> updateHotkey(HotkeyAction action, HotkeyConfig config) async {
    await _settings.saveHotkey(action, config);
    await _enqueueSync(() =>
        _windowsHotkeyPollingService?.reloadBindings() ?? Future<void>.value());
    sendOverlayCommand('stop_all_navigation');
  }

  Future<void> dispose() async {
    _isDisposed = true;
    _isRecordingPaused = false;
    _targetOverlayHotkeysEnabled = false;
    _overlayHotkeysRegistered = false;
    await _windowsHotkeyPollingService?.dispose();
    _handlers.clear();
    _keyUpHandlers.clear();
  }

  void _dispatchKeyDown(HotkeyAction action) {
    if (_isDisposed || _isRecordingPaused) return;
    _handlers[action]?.call();
  }

  void _dispatchKeyUp(HotkeyAction action) {
    if (_isDisposed || _isRecordingPaused) return;
    _keyUpHandlers[action]?.call();
  }
}
