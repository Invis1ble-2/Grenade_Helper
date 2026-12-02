import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../bootstrap/app_globals.dart' show sendOverlayCommand;
import 'settings_service.dart';
import 'windows_navigation_polling_service.dart';

// 协调桌面端全局热键回调注册与悬浮窗热键启停
class HotkeyService {
  static final Set<LogicalKeyboardKey> _suppressionBypassModifiers = {
    LogicalKeyboardKey.alt,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.control,
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.meta,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
  };

  static final Set<int> _functionKeyIds = {
    LogicalKeyboardKey.f1.keyId,
    LogicalKeyboardKey.f2.keyId,
    LogicalKeyboardKey.f3.keyId,
    LogicalKeyboardKey.f4.keyId,
    LogicalKeyboardKey.f5.keyId,
    LogicalKeyboardKey.f6.keyId,
    LogicalKeyboardKey.f7.keyId,
    LogicalKeyboardKey.f8.keyId,
    LogicalKeyboardKey.f9.keyId,
    LogicalKeyboardKey.f10.keyId,
    LogicalKeyboardKey.f11.keyId,
    LogicalKeyboardKey.f12.keyId,
    LogicalKeyboardKey.f13.keyId,
    LogicalKeyboardKey.f14.keyId,
    LogicalKeyboardKey.f15.keyId,
    LogicalKeyboardKey.f16.keyId,
    LogicalKeyboardKey.f17.keyId,
    LogicalKeyboardKey.f18.keyId,
    LogicalKeyboardKey.f19.keyId,
    LogicalKeyboardKey.f20.keyId,
    LogicalKeyboardKey.f21.keyId,
    LogicalKeyboardKey.f22.keyId,
    LogicalKeyboardKey.f23.keyId,
    LogicalKeyboardKey.f24.keyId,
  };

  final SettingsService _settings;
  final Map<HotkeyAction, void Function()> _handlers = {};
  final Map<HotkeyAction, void Function(bool isRepeat)> _repeatAwareHandlers =
      {};
  final Map<HotkeyAction, void Function()> _keyUpHandlers = {};
  final Set<Object> _recordingPauseTokens = {};
  final Object _legacyPauseToken = Object();
  WindowsHotkeyPollingService? _windowsHotkeyPollingService;
  bool _overlayHotkeysRegistered = false;
  bool _targetOverlayHotkeysEnabled = false;
  bool _isMainWindowFocused = false;
  bool _isEditableTextFocused = false;
  bool _focusListenerAttached = false;
  bool _isDisposed = false;
  Future<void> _syncQueue = Future<void>.value();

  HotkeyService(this._settings);

  bool get _isRecordingPaused => _recordingPauseTokens.isNotEmpty;
  bool get isRecordingPaused => _isRecordingPaused;
  bool get isTextInputSuppressed =>
      _isMainWindowFocused && _isEditableTextFocused;

  Future<void> init() async {
    if (!SettingsService.isDesktop || _isDisposed) return;

    _windowsHotkeyPollingService ??= WindowsHotkeyPollingService(
      _settings,
      onKeyDown: _dispatchKeyDown,
      onKeyDownWithRepeat: _dispatchKeyDown,
      onKeyUp: _dispatchKeyUp,
    );
    await _windowsHotkeyPollingService!.init();
    if (_isDisposed) return;
    final focusManager = _tryGetFocusManager();
    if (focusManager != null && !_focusListenerAttached) {
      focusManager.addListener(_handleFocusManagerChange);
      _focusListenerAttached = true;
    }
    _isEditableTextFocused = _hasFocusedEditableText();
    await _enqueueSync(() => _applyOverlayHotkeyState());
  }

  FocusManager? _tryGetFocusManager() {
    try {
      return WidgetsBinding.instance.focusManager;
    } catch (_) {
      return null;
    }
  }

  bool _hasFocusedEditableText() {
    final context = _tryGetFocusManager()?.primaryFocus?.context;
    if (context == null || !context.mounted) return false;
    return context.widget is EditableText ||
        context.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  // 同步主窗口前台焦点并在输入抑制态翻转时更新底层热键状态
  void setMainWindowFocused(bool focused) {
    if (_isDisposed) return;
    final wasSuppressed = isTextInputSuppressed;
    _isMainWindowFocused = focused;
    if (focused) {
      _isEditableTextFocused = _hasFocusedEditableText();
    }
    final suppressed = isTextInputSuppressed;
    if (suppressed != wasSuppressed) {
      _onTextInputSuppressionChanged(suppressed: suppressed);
    }
  }

  void _handleFocusManagerChange() {
    if (_isDisposed) return;
    final wasSuppressed = isTextInputSuppressed;
    _isEditableTextFocused = _hasFocusedEditableText();
    final suppressed = isTextInputSuppressed;
    if (suppressed != wasSuppressed) {
      _onTextInputSuppressionChanged(suppressed: suppressed);
    }
  }

  void _onTextInputSuppressionChanged({required bool suppressed}) {
    if (suppressed) {
      sendOverlayCommand('stop_all_navigation');
    }
    unawaited(_enqueueSync(() => _applyOverlayHotkeyState()));
  }

  void registerHandler(HotkeyAction action, void Function() handler) {
    _handlers[action] = handler;
  }

  void registerHandlerWithRepeat(
    HotkeyAction action,
    void Function(bool isRepeat) handler,
  ) {
    _repeatAwareHandlers[action] = handler;
  }

  void registerKeyUpHandler(HotkeyAction action, void Function() handler) {
    _keyUpHandlers[action] = handler;
  }

  void unregisterHandler(HotkeyAction action) {
    _handlers.remove(action);
    _repeatAwareHandlers.remove(action);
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
    final next = _syncQueue.then((_) => task());
    _syncQueue = next.catchError((Object _) {});
    return next;
  }

  Future<void> _applyOverlayHotkeyState() async {
    final polling = _windowsHotkeyPollingService;
    if (_isDisposed || polling == null) return;
    final desired = _targetOverlayHotkeysEnabled &&
        !_isRecordingPaused &&
        !isTextInputSuppressed;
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
    if (_focusListenerAttached) {
      _tryGetFocusManager()?.removeListener(_handleFocusManagerChange);
      _focusListenerAttached = false;
    }
    _isMainWindowFocused = false;
    _isEditableTextFocused = false;
    _recordingPauseTokens.clear();
    _targetOverlayHotkeysEnabled = false;
    _overlayHotkeysRegistered = false;
    await _windowsHotkeyPollingService?.dispose();
    _handlers.clear();
    _repeatAwareHandlers.clear();
    _keyUpHandlers.clear();
  }

  bool _isToggleOverlayAllowedDuringTextInput() {
    final binding = _settings.getHotkeys()[HotkeyAction.toggleOverlay];
    if (binding == null) return false;
    if (binding.modifiers.any(_suppressionBypassModifiers.contains)) {
      return true;
    }
    return _functionKeyIds.contains(binding.key.keyId);
  }

  void _dispatchKeyDown(HotkeyAction action, {bool isRepeat = false}) {
    if (_isDisposed || _isRecordingPaused) return;
    if (isTextInputSuppressed &&
        (action != HotkeyAction.toggleOverlay ||
            !_isToggleOverlayAllowedDuringTextInput())) {
      return;
    }
    final repeatAware = _repeatAwareHandlers[action];
    if (repeatAware != null) {
      repeatAware(isRepeat);
      return;
    }
    _handlers[action]?.call();
  }

  void _dispatchKeyUp(HotkeyAction action) {
    if (_isDisposed || _isRecordingPaused || isTextInputSuppressed) return;
    _keyUpHandlers[action]?.call();
  }
}
