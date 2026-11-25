import 'package:flutter/services.dart';

import '../../services/overlay_state_service.dart';
import '../../services/settings/hotkey_models.dart'
    show normalizeHotkeyPrimaryKey;
import '../../services/settings_service.dart';

const List<(HotkeyAction, NavigationDirection)> _navigationActionDirections = [
  (HotkeyAction.navigateUp, NavigationDirection.up),
  (HotkeyAction.navigateDown, NavigationDirection.down),
  (HotkeyAction.navigateLeft, NavigationDirection.left),
  (HotkeyAction.navigateRight, NavigationDirection.right),
];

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
  for (final (action, direction) in _navigationActionDirections) {
    final config = hotkeys[action];
    if (config != null &&
        matchesOverlayHotkey(
          key,
          mods.alt,
          mods.ctrl,
          mods.shift,
          config,
          hasMeta: mods.meta,
        )) {
      return direction;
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
  final isModifier = isOverlayModifierKey(key);
  final mods = isModifier
      ? _readCurrentModifiers(
          hasAlt: hasAlt,
          hasCtrl: hasCtrl,
          hasShift: hasShift,
          hasMeta: hasMeta,
        )
      : null;
  final result = <NavigationDirection>[];

  for (final (action, direction) in _navigationActionDirections) {
    final config = hotkeys[action];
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
    final req = _requiredModifiers(config);
    final matches = mods!.alt == req.alt &&
        mods.ctrl == req.ctrl &&
        mods.shift == req.shift &&
        mods.meta == req.meta;
    if (activeDirections != null) {
      if (!matches) result.add(direction);
      continue;
    }
    if (_isModifierInGroup(key, req) && !matches) {
      result.add(direction);
    }
  }
  return result;
}

bool isOverlayNavigationAction(HotkeyAction action) {
  return action == HotkeyAction.navigateUp ||
      action == HotkeyAction.navigateDown ||
      action == HotkeyAction.navigateLeft ||
      action == HotkeyAction.navigateRight;
}

bool isOverlayModifierKey(LogicalKeyboardKey key) {
  return key == LogicalKeyboardKey.alt ||
      key == LogicalKeyboardKey.altLeft ||
      key == LogicalKeyboardKey.altRight ||
      key == LogicalKeyboardKey.control ||
      key == LogicalKeyboardKey.controlLeft ||
      key == LogicalKeyboardKey.controlRight ||
      key == LogicalKeyboardKey.shift ||
      key == LogicalKeyboardKey.shiftLeft ||
      key == LogicalKeyboardKey.shiftRight ||
      key == LogicalKeyboardKey.meta ||
      key == LogicalKeyboardKey.metaLeft ||
      key == LogicalKeyboardKey.metaRight;
}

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
  final req = _requiredModifiers(config);
  return hasAlt == req.alt &&
      hasCtrl == req.ctrl &&
      hasShift == req.shift &&
      hasMeta == req.meta;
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

  if (!hotkeys.containsKey(HotkeyAction.togglePlayPause) &&
      mods.alt &&
      !mods.ctrl &&
      !mods.shift &&
      !mods.meta &&
      key == LogicalKeyboardKey.keyP) {
    return HotkeyAction.togglePlayPause;
  }
  if (!hotkeys.containsKey(HotkeyAction.toggleMediaFullscreenPreview) &&
      mods.alt &&
      !mods.ctrl &&
      !mods.shift &&
      !mods.meta &&
      normalizeHotkeyPrimaryKey(key) == LogicalKeyboardKey.enter) {
    return HotkeyAction.toggleMediaFullscreenPreview;
  }
  return null;
}

({bool alt, bool ctrl, bool shift, bool meta}) _requiredModifiers(
  HotkeyConfig config,
) {
  var alt = false;
  var ctrl = false;
  var shift = false;
  var meta = false;
  for (final m in config.modifiers) {
    if (m == LogicalKeyboardKey.alt ||
        m == LogicalKeyboardKey.altLeft ||
        m == LogicalKeyboardKey.altRight) {
      alt = true;
    } else if (m == LogicalKeyboardKey.control ||
        m == LogicalKeyboardKey.controlLeft ||
        m == LogicalKeyboardKey.controlRight) {
      ctrl = true;
    } else if (m == LogicalKeyboardKey.shift ||
        m == LogicalKeyboardKey.shiftLeft ||
        m == LogicalKeyboardKey.shiftRight) {
      shift = true;
    } else if (m == LogicalKeyboardKey.meta ||
        m == LogicalKeyboardKey.metaLeft ||
        m == LogicalKeyboardKey.metaRight) {
      meta = true;
    }
  }
  return (alt: alt, ctrl: ctrl, shift: shift, meta: meta);
}

bool _isModifierInGroup(
  LogicalKeyboardKey key,
  ({bool alt, bool ctrl, bool shift, bool meta}) req,
) {
  if (key == LogicalKeyboardKey.alt ||
      key == LogicalKeyboardKey.altLeft ||
      key == LogicalKeyboardKey.altRight) {
    return req.alt;
  }
  if (key == LogicalKeyboardKey.control ||
      key == LogicalKeyboardKey.controlLeft ||
      key == LogicalKeyboardKey.controlRight) {
    return req.ctrl;
  }
  if (key == LogicalKeyboardKey.shift ||
      key == LogicalKeyboardKey.shiftLeft ||
      key == LogicalKeyboardKey.shiftRight) {
    return req.shift;
  }
  if (key == LogicalKeyboardKey.meta ||
      key == LogicalKeyboardKey.metaLeft ||
      key == LogicalKeyboardKey.metaRight) {
    return req.meta;
  }
  return false;
}

({bool alt, bool ctrl, bool shift, bool meta}) _readCurrentModifiers({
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
