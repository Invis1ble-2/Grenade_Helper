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
  final Set<Object> _recordingPauseTokens = {};
  final Object _legacyPauseToken = Object();
  WindowsHotkeyPollingService? _windowsHotkeyPollingService;
  bool _overlayHotkeysRegistered = false;
  bool _targetOverlayHotkeysEnabled = false;
  bool _isDisposed = false;
  Future<void> _syncQueue = Future<void>.value();

  HotkeyService(this._settings);

  bool get _isRecordingPaused => _recordingPauseTokens.isNotEmpty;
  bool get isRecordingPaused => _isRecordingPaused;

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

  /// 获取独立的录制暂停作用域令牌，确保多弹窗退场交错时不提前恢复热键。
  Object acquireRecordingPause() {
    final token = Object();
    if (_isDisposed) return token;
    final wasPaused = _isRecordingPaused;
    _recordingPauseTokens.add(token);
    if (!wasPaused) {
      _onPauseStateChanged(paused: true);
    }
    return token;
  }

  /// 释放指定的录制暂停作用域令牌，仅当全部令牌释放后才恢复热键响应。
  void releaseRecordingPause(Object? token) {
    if (token == null || _isDisposed) return;
    final removed = _recordingPauseTokens.remove(token);
    if (removed && !_isRecordingPaused) {
      _onPauseStateChanged(paused: false);
    }
  }

  /// 兼容旧调用的录制暂停开关，使用独立兼容令牌避免干扰其他作用域。
  void setRecordingPaused(bool paused) {
    if (_isDisposed) return;
    if (paused) {
      final wasPaused = _isRecordingPaused;
      final added = _recordingPauseTokens.add(_legacyPauseToken);
      if (added && !wasPaused) {
        _onPauseStateChanged(paused: true);
      }
    } else {
      final removed = _recordingPauseTokens.remove(_legacyPauseToken);
      if (removed && !_isRecordingPaused) {
        _onPauseStateChanged(paused: false);
      }
    }
  }

  void _onPauseStateChanged({required bool paused}) {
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
    final next = _syncQueue.catchError((Object _) {}).then((_) => task());
    _syncQueue = next;
    return next;
  }

  Future<void> _applyOverlayHotkeyState() async {
    final polling = _windowsHotkeyPollingService;
    if (_isDisposed || polling == null) return;
    final desired = _targetOverlayHotkeysEnabled && !_isRecordingPaused;
    if (_overlayHotkeysRegistered == desired) return;
    await polling.setOverlayHotkeysEnabled(desired);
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
    _recordingPauseTokens.clear();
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
