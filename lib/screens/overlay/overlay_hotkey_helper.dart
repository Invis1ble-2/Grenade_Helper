import 'package:flutter/services.dart';

import '../../services/overlay_state_service.dart';
import '../../services/settings/hotkey_models.dart'
    show
        HotkeyModifierFlags,
        extractHotkeyModifierFlags,
        isHotkeyModifierKey,
        isModifierKeyInFlags,
        normalizeHotkeyPrimaryKey;
import '../../services/settings_service.dart';

const Map<HotkeyAction, NavigationDirection> overlayNavigationActionDirections =
    {
  HotkeyAction.navigateUp: NavigationDirection.up,
  HotkeyAction.navigateDown: NavigationDirection.down,
  HotkeyAction.navigateLeft: NavigationDirection.left,
  HotkeyAction.navigateRight: NavigationDirection.right,
};

/// 返回指定热键动作的展示文本。
String overlayHotkeyLabel(
  Map<HotkeyAction, HotkeyConfig> hotkeys,
  HotkeyAction action,
) {
  return hotkeys[action]?.toDisplayString() ?? '?';
}

/// 根据用户配置的热键与当前修饰键状态解析方向导航动作。
NavigationDirection? resolveOverlayNavigationDirection(
  Map<HotkeyAction, HotkeyConfig> hotkeys,
  LogicalKeyboardKey key, {
  bool? hasAlt,
  bool? hasCtrl,
  bool? hasShift,
  bool? hasMeta,
}) {
  final mods = _readCurrentModifiers(
    hasAlt: hasAlt,
    hasCtrl: hasCtrl,
    hasShift: hasShift,
    hasMeta: hasMeta,
  );
  for (final entry in overlayNavigationActionDirections.entries) {
    final config = hotkeys[entry.key];
    if (config != null &&
        matchesOverlayHotkey(
          key,
          mods.alt,
          mods.ctrl,
          mods.shift,
          config,
          hasMeta: mods.meta,
        )) {
      return entry.value;
    }
  }
  return null;
}

/// 解析按键抬起后应停止的方向导航集合（主键抬起或修饰键失效均停止）。
List<NavigationDirection> resolveOverlayStopNavigationDirections(
  Map<HotkeyAction, HotkeyConfig> hotkeys,
  LogicalKeyboardKey key, {
  Set<NavigationDirection>? activeDirections,
  bool? hasAlt,
  bool? hasCtrl,
  bool? hasShift,
  bool? hasMeta,
}) {
  final isModifier = isHotkeyModifierKey(key);
  final mods = isModifier
      ? _readCurrentModifiers(
          hasAlt: hasAlt,
          hasCtrl: hasCtrl,
          hasShift: hasShift,
          hasMeta: hasMeta,
        )
      : null;
  final result = <NavigationDirection>[];

  for (final entry in overlayNavigationActionDirections.entries) {
    final config = hotkeys[entry.key];
    final direction = entry.value;
    if (config == null) continue;
    if (!isModifier) {
      if (normalizeHotkeyPrimaryKey(key).keyId ==
          normalizeHotkeyPrimaryKey(config.key).keyId) {
        result.add(direction);
      }
      continue;
    }
    if (activeDirections != null && !activeDirections.contains(direction)) {
      continue;
    }
    final req = extractHotkeyModifierFlags(config.modifiers);
    final matches = _sameModifierFlags(mods!, req);
    if (activeDirections != null) {
      if (!matches) result.add(direction);
      continue;
    }
    if (isModifierKeyInFlags(key, req) && !matches) {
      result.add(direction);
    }
  }
  return result;
}

bool _sameModifierFlags(HotkeyModifierFlags a, HotkeyModifierFlags b) =>
    a.alt == b.alt &&
    a.ctrl == b.ctrl &&
    a.shift == b.shift &&
    a.meta == b.meta;

bool _isAltOnly(HotkeyModifierFlags mods) =>
    mods.alt && !mods.ctrl && !mods.shift && !mods.meta;

bool isOverlayNavigationAction(HotkeyAction action) =>
    overlayNavigationActionDirections.containsKey(action);

bool matchesOverlayHotkey(
  LogicalKeyboardKey key,
  bool hasAlt,
  bool hasCtrl,
  bool hasShift,
  HotkeyConfig config, {
  bool hasMeta = false,
}) {
  if (normalizeHotkeyPrimaryKey(key).keyId !=
      normalizeHotkeyPrimaryKey(config.key).keyId) {
    return false;
  }
  return _sameModifierFlags(
    (alt: hasAlt, ctrl: hasCtrl, shift: hasShift, meta: hasMeta),
    extractHotkeyModifierFlags(config.modifiers),
  );
}

/// 解析非方向键按下事件对应的悬浮窗动作（未配置时保留 Alt+P / Alt+Enter 备用组合）。
HotkeyAction? resolveOverlayKeyDownAction(
  KeyDownEvent event,
  Map<HotkeyAction, HotkeyConfig> hotkeys,
) {
  final key = event.logicalKey;
  final mods = _readCurrentModifiers();

  for (final entry in hotkeys.entries) {
    if (isOverlayNavigationAction(entry.key)) continue;
    if (matchesOverlayHotkey(
      key,
      mods.alt,
      mods.ctrl,
      mods.shift,
      entry.value,
      hasMeta: mods.meta,
    )) {
      return entry.key;
    }
  }

  if (_isAltOnly(mods)) {
    if (!hotkeys.containsKey(HotkeyAction.togglePlayPause) &&
        key == LogicalKeyboardKey.keyP) {
      return HotkeyAction.togglePlayPause;
    }
    if (!hotkeys.containsKey(HotkeyAction.toggleMediaFullscreenPreview) &&
        normalizeHotkeyPrimaryKey(key) == LogicalKeyboardKey.enter) {
      return HotkeyAction.toggleMediaFullscreenPreview;
    }
  }
  return null;
}

HotkeyModifierFlags _readCurrentModifiers({
  bool? hasAlt,
  bool? hasCtrl,
  bool? hasShift,
  bool? hasMeta,
}) {
  if (hasAlt != null &&
      hasCtrl != null &&
      hasShift != null &&
      hasMeta != null) {
    return (alt: hasAlt, ctrl: hasCtrl, shift: hasShift, meta: hasMeta);
  }
  var keyboardAlt = false;
  var keyboardCtrl = false;
  var keyboardShift = false;
  var keyboardMeta = false;
  try {
    final keyboard = HardwareKeyboard.instance;
    keyboardAlt = keyboard.isAltPressed;
    keyboardCtrl = keyboard.isControlPressed;
    keyboardShift = keyboard.isShiftPressed;
    keyboardMeta = keyboard.isMetaPressed;
  } catch (_) {}
  return (
    alt: hasAlt ?? keyboardAlt,
    ctrl: hasCtrl ?? keyboardCtrl,
    shift: hasShift ?? keyboardShift,
    meta: hasMeta ?? keyboardMeta,
  );
}
