import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'settings_service.dart';

typedef HotkeyActionCallback = void Function(HotkeyAction action);

// 通过平台通道同步 Win32 底层热键绑定并分发按压/抬起事件
class WindowsHotkeyPollingService {
  WindowsHotkeyPollingService(
    this._settings, {
    required HotkeyActionCallback onKeyDown,
    HotkeyActionCallback? onKeyUp,
  })  : _onKeyDown = onKeyDown,
        _onKeyUp = onKeyUp;

  static const MethodChannel _channel =
      MethodChannel('grenade_helper/windows_navigation');
  static const Set<HotkeyAction> _coreActions = {
    HotkeyAction.toggleOverlay,
  };
  static const Set<HotkeyAction> _overlayActions = {
    HotkeyAction.hideOverlay,
    HotkeyAction.navigateUp,
    HotkeyAction.navigateDown,
    HotkeyAction.navigateLeft,
    HotkeyAction.navigateRight,
    HotkeyAction.prevGrenade,
    HotkeyAction.nextGrenade,
    HotkeyAction.prevStep,
    HotkeyAction.nextStep,
    HotkeyAction.toggleSmoke,
    HotkeyAction.toggleFlash,
    HotkeyAction.toggleMolotov,
    HotkeyAction.toggleHE,
    HotkeyAction.toggleWallbang,
    HotkeyAction.togglePlayPause,
    HotkeyAction.toggleMediaFullscreenPreview,
    HotkeyAction.increaseNavSpeed,
    HotkeyAction.decreaseNavSpeed,
    HotkeyAction.scrollUp,
    HotkeyAction.scrollDown,
  };
  static final Set<HotkeyAction> _trackedActions = {
    ..._coreActions,
    ..._overlayActions,
  };
  static final Map<String, HotkeyAction> _actionByName = {
    for (final action in _trackedActions) action.name: action,
  };
  static const Set<HotkeyAction> _repeatWhilePressedActions = {
    HotkeyAction.navigateUp,
    HotkeyAction.navigateDown,
    HotkeyAction.navigateLeft,
    HotkeyAction.navigateRight,
  };

  static final Map<int, int> _virtualKeyByLogicalId = {
    LogicalKeyboardKey.keyA.keyId: 0x41,
    LogicalKeyboardKey.keyB.keyId: 0x42,
    LogicalKeyboardKey.keyC.keyId: 0x43,
    LogicalKeyboardKey.keyD.keyId: 0x44,
    LogicalKeyboardKey.keyE.keyId: 0x45,
    LogicalKeyboardKey.keyF.keyId: 0x46,
    LogicalKeyboardKey.keyG.keyId: 0x47,
    LogicalKeyboardKey.keyH.keyId: 0x48,
    LogicalKeyboardKey.keyI.keyId: 0x49,
    LogicalKeyboardKey.keyJ.keyId: 0x4A,
    LogicalKeyboardKey.keyK.keyId: 0x4B,
    LogicalKeyboardKey.keyL.keyId: 0x4C,
    LogicalKeyboardKey.keyM.keyId: 0x4D,
    LogicalKeyboardKey.keyN.keyId: 0x4E,
    LogicalKeyboardKey.keyO.keyId: 0x4F,
    LogicalKeyboardKey.keyP.keyId: 0x50,
    LogicalKeyboardKey.keyQ.keyId: 0x51,
    LogicalKeyboardKey.keyR.keyId: 0x52,
    LogicalKeyboardKey.keyS.keyId: 0x53,
    LogicalKeyboardKey.keyT.keyId: 0x54,
    LogicalKeyboardKey.keyU.keyId: 0x55,
    LogicalKeyboardKey.keyV.keyId: 0x56,
    LogicalKeyboardKey.keyW.keyId: 0x57,
    LogicalKeyboardKey.keyX.keyId: 0x58,
    LogicalKeyboardKey.keyY.keyId: 0x59,
    LogicalKeyboardKey.keyZ.keyId: 0x5A,
    LogicalKeyboardKey.digit0.keyId: 0x30,
    LogicalKeyboardKey.digit1.keyId: 0x31,
    LogicalKeyboardKey.digit2.keyId: 0x32,
    LogicalKeyboardKey.digit3.keyId: 0x33,
    LogicalKeyboardKey.digit4.keyId: 0x34,
    LogicalKeyboardKey.digit5.keyId: 0x35,
    LogicalKeyboardKey.digit6.keyId: 0x36,
    LogicalKeyboardKey.digit7.keyId: 0x37,
    LogicalKeyboardKey.digit8.keyId: 0x38,
    LogicalKeyboardKey.digit9.keyId: 0x39,
    LogicalKeyboardKey.escape.keyId: 0x1B,
    LogicalKeyboardKey.enter.keyId: 0x0D,
    LogicalKeyboardKey.numpadEnter.keyId: 0x0D,
    LogicalKeyboardKey.f1.keyId: 0x70,
    LogicalKeyboardKey.f2.keyId: 0x71,
    LogicalKeyboardKey.f3.keyId: 0x72,
    LogicalKeyboardKey.f4.keyId: 0x73,
    LogicalKeyboardKey.f5.keyId: 0x74,
    LogicalKeyboardKey.f6.keyId: 0x75,
    LogicalKeyboardKey.f7.keyId: 0x76,
    LogicalKeyboardKey.f8.keyId: 0x77,
    LogicalKeyboardKey.f9.keyId: 0x78,
    LogicalKeyboardKey.f10.keyId: 0x79,
    LogicalKeyboardKey.f11.keyId: 0x7A,
    LogicalKeyboardKey.f12.keyId: 0x7B,
    LogicalKeyboardKey.pageUp.keyId: 0x21,
    LogicalKeyboardKey.pageDown.keyId: 0x22,
    LogicalKeyboardKey.home.keyId: 0x24,
    LogicalKeyboardKey.end.keyId: 0x23,
    LogicalKeyboardKey.bracketLeft.keyId: 0xDB,
    LogicalKeyboardKey.bracketRight.keyId: 0xDD,
    LogicalKeyboardKey.arrowUp.keyId: 0x26,
    LogicalKeyboardKey.arrowDown.keyId: 0x28,
    LogicalKeyboardKey.arrowLeft.keyId: 0x25,
    LogicalKeyboardKey.arrowRight.keyId: 0x27,
    LogicalKeyboardKey.equal.keyId: 0xBB,
    LogicalKeyboardKey.minus.keyId: 0xBD,
    LogicalKeyboardKey.space.keyId: 0x20,
    LogicalKeyboardKey.tab.keyId: 0x09,
    LogicalKeyboardKey.backspace.keyId: 0x08,
    LogicalKeyboardKey.delete.keyId: 0x2E,
    LogicalKeyboardKey.insert.keyId: 0x2D,
    LogicalKeyboardKey.backquote.keyId: 0xC0,
    LogicalKeyboardKey.backslash.keyId: 0xDC,
    LogicalKeyboardKey.semicolon.keyId: 0xBA,
    LogicalKeyboardKey.quoteSingle.keyId: 0xDE,
    LogicalKeyboardKey.quote.keyId: 0xDE,
    LogicalKeyboardKey.comma.keyId: 0xBC,
    LogicalKeyboardKey.period.keyId: 0xBE,
    LogicalKeyboardKey.slash.keyId: 0xBF,
    // 补全 Shift + 数字与符号键在 Windows 下产生的逻辑字符映射
    LogicalKeyboardKey.exclamation.keyId: 0x31,
    LogicalKeyboardKey.at.keyId: 0x32,
    LogicalKeyboardKey.numberSign.keyId: 0x33,
    LogicalKeyboardKey.dollar.keyId: 0x34,
    LogicalKeyboardKey.percent.keyId: 0x35,
    LogicalKeyboardKey.caret.keyId: 0x36,
    LogicalKeyboardKey.ampersand.keyId: 0x37,
    LogicalKeyboardKey.asterisk.keyId: 0x38,
    LogicalKeyboardKey.parenthesisLeft.keyId: 0x39,
    LogicalKeyboardKey.parenthesisRight.keyId: 0x30,
    LogicalKeyboardKey.tilde.keyId: 0xC0,
    LogicalKeyboardKey.underscore.keyId: 0xBD,
    LogicalKeyboardKey.add.keyId: 0xBB,
    LogicalKeyboardKey.braceLeft.keyId: 0xDB,
    LogicalKeyboardKey.braceRight.keyId: 0xDD,
    LogicalKeyboardKey.bar.keyId: 0xDC,
    LogicalKeyboardKey.colon.keyId: 0xBA,
    LogicalKeyboardKey.less.keyId: 0xBC,
    LogicalKeyboardKey.greater.keyId: 0xBE,
    LogicalKeyboardKey.question.keyId: 0xBF,
    LogicalKeyboardKey.numpad0.keyId: 0x60,
    LogicalKeyboardKey.numpad1.keyId: 0x61,
    LogicalKeyboardKey.numpad2.keyId: 0x62,
    LogicalKeyboardKey.numpad3.keyId: 0x63,
    LogicalKeyboardKey.numpad4.keyId: 0x64,
    LogicalKeyboardKey.numpad5.keyId: 0x65,
    LogicalKeyboardKey.numpad6.keyId: 0x66,
    LogicalKeyboardKey.numpad7.keyId: 0x67,
    LogicalKeyboardKey.numpad8.keyId: 0x68,
    LogicalKeyboardKey.numpad9.keyId: 0x69,
    LogicalKeyboardKey.numpadMultiply.keyId: 0x6A,
    LogicalKeyboardKey.numpadAdd.keyId: 0x6B,
    LogicalKeyboardKey.numpadSubtract.keyId: 0x6D,
    LogicalKeyboardKey.numpadDecimal.keyId: 0x6E,
    LogicalKeyboardKey.numpadDivide.keyId: 0x6F,
  };

  final SettingsService _settings;
  final HotkeyActionCallback _onKeyDown;
  final HotkeyActionCallback? _onKeyUp;

  bool _overlayHotkeysEnabled = false;
  bool _isDisposed = false;

  static bool get isSupportedPlatform => Platform.isWindows;

  static bool isSupportedLogicalKey(LogicalKeyboardKey key) =>
      _virtualKeyByLogicalId.containsKey(key.keyId);

  Future<void> init() async {
    if (!isSupportedPlatform || _isDisposed) return;
    _channel.setMethodCallHandler(_handleNativeCall);
    await _syncBindings();
    await _syncOverlayEnabled();
  }

  Future<void> setOverlayHotkeysEnabled(bool enabled) async {
    if (!isSupportedPlatform || _isDisposed) return;
    if (_overlayHotkeysEnabled == enabled) return;

    _overlayHotkeysEnabled = enabled;
    await _syncOverlayEnabled();
  }

  Future<void> reloadBindings() async {
    if (!isSupportedPlatform || _isDisposed) return;
    await _syncBindings();
  }

  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;
    _channel.setMethodCallHandler(null);
    try {
      await _channel.invokeMethod<void>('clearHotkeyBindings');
    } catch (e) {
      debugPrint(
        '[WindowsHotkeyPollingService] Failed to clear hotkey bindings: $e',
      );
    }
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (_isDisposed || call.method != 'onHotkeyEvent') return null;
    final args = call.arguments;
    if (args is! Map) return null;
    final actionName = args['action'] as String?;
    final pressed = args['pressed'] as bool?;
    if (actionName == null || pressed == null) return null;

    final action = _actionByName[actionName];
    if (action == null) return null;

    if (pressed) {
      _onKeyDown(action);
    } else {
      _onKeyUp?.call(action);
    }
    return null;
  }

  Future<void> _syncOverlayEnabled() async {
    try {
      await _channel.invokeMethod<void>(
        'setOverlayHotkeysEnabled',
        _overlayHotkeysEnabled,
      );
    } catch (e) {
      debugPrint(
        '[WindowsHotkeyPollingService] Failed to update overlay hotkey state: $e',
      );
    }
  }

  Future<void> _syncBindings() async {
    final hotkeys = _settings.getHotkeys();
    final bindings = <String, dynamic>{};

    for (final action in _trackedActions) {
      final config = hotkeys[action];
      if (config == null) continue;

      final binding = _toBindingPayload(
        config,
        isCore: _coreActions.contains(action),
        repeat: _repeatWhilePressedActions.contains(action),
      );
      if (binding == null) continue;
      bindings[action.name] = binding;
    }

    try {
      await _channel.invokeMethod<void>('setHotkeyBindings', bindings);
    } catch (e) {
      debugPrint(
        '[WindowsHotkeyPollingService] Failed to set hotkey bindings: $e',
      );
    }
  }

  static Map<String, dynamic>? _toBindingPayload(
    HotkeyConfig config, {
    required bool isCore,
    required bool repeat,
  }) {
    final virtualKey = _virtualKeyByLogicalId[config.key.keyId];
    if (virtualKey == null) return null;

    final modifiers = config.modifiers;
    return {
      'virtualKey': virtualKey,
      'requiresAlt': _hasAnyModifier(modifiers, const [
        LogicalKeyboardKey.alt,
        LogicalKeyboardKey.altLeft,
        LogicalKeyboardKey.altRight,
      ]),
      'requiresCtrl': _hasAnyModifier(modifiers, const [
        LogicalKeyboardKey.control,
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.controlRight,
      ]),
      'requiresShift': _hasAnyModifier(modifiers, const [
        LogicalKeyboardKey.shift,
        LogicalKeyboardKey.shiftLeft,
        LogicalKeyboardKey.shiftRight,
      ]),
      'requiresMeta': _hasAnyModifier(modifiers, const [
        LogicalKeyboardKey.meta,
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.metaRight,
      ]),
      'core': isCore,
      'repeat': repeat,
    };
  }

  static bool _hasAnyModifier(
    Set<LogicalKeyboardKey> modifiers,
    List<LogicalKeyboardKey> candidates,
  ) {
    return candidates.any(modifiers.contains);
  }
}
