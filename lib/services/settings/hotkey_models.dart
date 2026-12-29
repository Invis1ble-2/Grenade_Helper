import 'package:flutter/services.dart';

final Map<int, LogicalKeyboardKey> _canonicalHotkeyPrimaryKeys = {
  LogicalKeyboardKey.numpadEnter.keyId: LogicalKeyboardKey.enter,
  LogicalKeyboardKey.exclamation.keyId: LogicalKeyboardKey.digit1,
  LogicalKeyboardKey.at.keyId: LogicalKeyboardKey.digit2,
  LogicalKeyboardKey.numberSign.keyId: LogicalKeyboardKey.digit3,
  LogicalKeyboardKey.dollar.keyId: LogicalKeyboardKey.digit4,
  LogicalKeyboardKey.percent.keyId: LogicalKeyboardKey.digit5,
  LogicalKeyboardKey.caret.keyId: LogicalKeyboardKey.digit6,
  LogicalKeyboardKey.ampersand.keyId: LogicalKeyboardKey.digit7,
  LogicalKeyboardKey.asterisk.keyId: LogicalKeyboardKey.digit8,
  LogicalKeyboardKey.parenthesisLeft.keyId: LogicalKeyboardKey.digit9,
  LogicalKeyboardKey.parenthesisRight.keyId: LogicalKeyboardKey.digit0,
  LogicalKeyboardKey.tilde.keyId: LogicalKeyboardKey.backquote,
  LogicalKeyboardKey.underscore.keyId: LogicalKeyboardKey.minus,
  LogicalKeyboardKey.add.keyId: LogicalKeyboardKey.equal,
  LogicalKeyboardKey.braceLeft.keyId: LogicalKeyboardKey.bracketLeft,
  LogicalKeyboardKey.braceRight.keyId: LogicalKeyboardKey.bracketRight,
  LogicalKeyboardKey.bar.keyId: LogicalKeyboardKey.backslash,
  LogicalKeyboardKey.colon.keyId: LogicalKeyboardKey.semicolon,
  LogicalKeyboardKey.quote.keyId: LogicalKeyboardKey.quoteSingle,
  LogicalKeyboardKey.less.keyId: LogicalKeyboardKey.comma,
  LogicalKeyboardKey.greater.keyId: LogicalKeyboardKey.period,
  LogicalKeyboardKey.question.keyId: LogicalKeyboardKey.slash,
};

/// 将小键盘回车与移位符号键归一化为等效 Win32 基准主键。
LogicalKeyboardKey normalizeHotkeyPrimaryKey(LogicalKeyboardKey key) {
  return _canonicalHotkeyPrimaryKeys[key.keyId] ?? key;
}

typedef HotkeyModifierFlags = ({bool alt, bool ctrl, bool shift, bool meta});

const List<LogicalKeyboardKey> _ctrlModifierKeys = [
  LogicalKeyboardKey.control,
  LogicalKeyboardKey.controlLeft,
  LogicalKeyboardKey.controlRight,
];
const List<LogicalKeyboardKey> _altModifierKeys = [
  LogicalKeyboardKey.alt,
  LogicalKeyboardKey.altLeft,
  LogicalKeyboardKey.altRight,
];
const List<LogicalKeyboardKey> _shiftModifierKeys = [
  LogicalKeyboardKey.shift,
  LogicalKeyboardKey.shiftLeft,
  LogicalKeyboardKey.shiftRight,
];
const List<LogicalKeyboardKey> _metaModifierKeys = [
  LogicalKeyboardKey.meta,
  LogicalKeyboardKey.metaLeft,
  LogicalKeyboardKey.metaRight,
];

final Set<int> _ctrlModifierKeyIds = {
  for (final k in _ctrlModifierKeys) k.keyId
};
final Set<int> _altModifierKeyIds = {for (final k in _altModifierKeys) k.keyId};
final Set<int> _shiftModifierKeyIds = {
  for (final k in _shiftModifierKeys) k.keyId,
};
final Set<int> _metaModifierKeyIds = {
  for (final k in _metaModifierKeys) k.keyId
};

bool isHotkeyModifierKey(LogicalKeyboardKey key) =>
    HotkeyConfig._allowedModifierKeyIds.contains(key.keyId);

HotkeyModifierFlags extractHotkeyModifierFlags(
  Iterable<LogicalKeyboardKey> modifiers,
) {
  var alt = false;
  var ctrl = false;
  var shift = false;
  var meta = false;
  for (final m in modifiers) {
    final id = m.keyId;
    if (_altModifierKeyIds.contains(id)) {
      alt = true;
    } else if (_ctrlModifierKeyIds.contains(id)) {
      ctrl = true;
    } else if (_shiftModifierKeyIds.contains(id)) {
      shift = true;
    } else if (_metaModifierKeyIds.contains(id)) {
      meta = true;
    }
  }
  return (alt: alt, ctrl: ctrl, shift: shift, meta: meta);
}

bool isModifierKeyInFlags(LogicalKeyboardKey key, HotkeyModifierFlags flags) {
  final id = key.keyId;
  if (_altModifierKeyIds.contains(id)) return flags.alt;
  if (_ctrlModifierKeyIds.contains(id)) return flags.ctrl;
  if (_shiftModifierKeyIds.contains(id)) return flags.shift;
  if (_metaModifierKeyIds.contains(id)) return flags.meta;
  return false;
}

Map<String, dynamic> encodeHotkeyBindings(
  Map<HotkeyAction, HotkeyConfig> hotkeys,
) =>
    {
      for (final entry in hotkeys.entries) entry.key.name: entry.value.toJson(),
    };

Map<HotkeyAction, HotkeyConfig> decodeHotkeyBindings(
  Map<dynamic, dynamic> raw,
) {
  final defaults = defaultHotkeyBindings();
  return {
    for (final action in HotkeyAction.values)
      action: HotkeyConfig.tryFromJson(raw[action.name]) ?? defaults[action]!,
  };
}

/// 在现有热键映射中查找与目标动作新配置冲突的其他动作。
HotkeyAction? findConflictingHotkeyAction(
  Map<HotkeyAction, HotkeyConfig> hotkeys,
  HotkeyAction targetAction,
  HotkeyConfig newConfig,
) {
  for (final entry in hotkeys.entries) {
    if (entry.key == targetAction) continue;
    if (entry.value.conflictsWith(newConfig)) return entry.key;
  }
  return null;
}

class HotkeyConfig {
  final LogicalKeyboardKey key;
  final Set<LogicalKeyboardKey> modifiers;

  static final Map<int, String> _specialKeyLabels = {
    LogicalKeyboardKey.arrowUp.keyId: '↑',
    LogicalKeyboardKey.arrowDown.keyId: '↓',
    LogicalKeyboardKey.arrowLeft.keyId: '←',
    LogicalKeyboardKey.arrowRight.keyId: '→',
    LogicalKeyboardKey.pageUp.keyId: 'PageUp',
    LogicalKeyboardKey.pageDown.keyId: 'PageDown',
    LogicalKeyboardKey.escape.keyId: 'Esc',
    LogicalKeyboardKey.enter.keyId: 'Enter',
    LogicalKeyboardKey.bracketLeft.keyId: '[',
    LogicalKeyboardKey.bracketRight.keyId: ']',
    LogicalKeyboardKey.digit1.keyId: '1',
    LogicalKeyboardKey.digit2.keyId: '2',
    LogicalKeyboardKey.digit3.keyId: '3',
    LogicalKeyboardKey.digit4.keyId: '4',
    LogicalKeyboardKey.equal.keyId: '=',
    LogicalKeyboardKey.minus.keyId: '-',
    LogicalKeyboardKey.space.keyId: 'Space',
  };

  static final List<({String label, List<LogicalKeyboardKey> keys})>
      _modifierGroups = [
    (label: 'Ctrl', keys: _ctrlModifierKeys),
    (label: 'Alt', keys: _altModifierKeys),
    (label: 'Shift', keys: _shiftModifierKeys),
    (label: 'Meta', keys: _metaModifierKeys),
  ];

  const HotkeyConfig({required this.key, this.modifiers = const {}});

  String toDisplayString() {
    final parts = <String>[];
    for (final group in _modifierGroups) {
      if (group.keys.any(modifiers.contains)) {
        parts.add(group.label);
      }
    }
    parts.add(_getKeyLabel(key));
    return parts.join(' + ');
  }

  String _getKeyLabel(LogicalKeyboardKey key) {
    final mapped = _specialKeyLabels[key.keyId];
    if (mapped != null) return mapped;
    return key.keyLabel.isNotEmpty
        ? key.keyLabel.toUpperCase()
        : key.debugName ?? 'Unknown';
  }

  Map<String, dynamic> toJson() => {
        'keyId': key.keyId,
        'modifierIds': modifiers.map((m) => m.keyId).toList(),
      };

  static final Set<int> _allowedModifierKeyIds = {
    for (final group in _modifierGroups)
      for (final key in group.keys) key.keyId,
  };

  static int? _tryParseKeyId(Object? raw) {
    if (raw is int) return raw;
    if (raw is num && raw.isFinite && raw == raw.truncateToDouble()) {
      return raw.toInt();
    }
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }

  factory HotkeyConfig.fromJson(Map<String, dynamic> json) {
    final keyId = _tryParseKeyId(json['keyId']);
    final key =
        (keyId != null ? LogicalKeyboardKey.findKeyByKeyId(keyId) : null) ??
            LogicalKeyboardKey.keyG;
    final rawModifiers = json['modifierIds'];
    final modifiers = <LogicalKeyboardKey>{};
    if (rawModifiers is List) {
      for (final item in rawModifiers) {
        final modId = _tryParseKeyId(item);
        if (modId == null || !_allowedModifierKeyIds.contains(modId)) continue;
        final mod = LogicalKeyboardKey.findKeyByKeyId(modId);
        if (mod != null) modifiers.add(mod);
      }
    }
    return HotkeyConfig(key: key, modifiers: modifiers);
  }

  static HotkeyConfig? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final keyIdRaw = raw['keyId'];
    if (keyIdRaw is! int) return null;
    final key = LogicalKeyboardKey.findKeyByKeyId(keyIdRaw);
    if (key == null) return null;

    final rawModifiers = raw['modifierIds'];
    final modifiers = <LogicalKeyboardKey>{};
    if (rawModifiers != null) {
      if (rawModifiers is! List) return null;
      for (final item in rawModifiers) {
        if (item is! int) return null;
        final mod = LogicalKeyboardKey.findKeyByKeyId(item);
        if (mod == null) return null;
        // 仅保留合法修饰键，剔除混入的普通按键
        if (!_allowedModifierKeyIds.contains(item)) continue;
        modifiers.add(mod);
      }
    }
    return HotkeyConfig(key: key, modifiers: modifiers);
  }

  /// 忽略左右侧及等效虚拟主键差异，判断两个热键配置是否冲突。
  bool conflictsWith(HotkeyConfig other) {
    if (normalizeHotkeyPrimaryKey(key).keyId !=
        normalizeHotkeyPrimaryKey(other.key).keyId) {
      return false;
    }
    final currentModifiers = _normalizedModifierIds();
    final otherModifiers = other._normalizedModifierIds();
    return currentModifiers.length == otherModifiers.length &&
        currentModifiers.containsAll(otherModifiers);
  }

  Set<int> _normalizedModifierIds() {
    final result = <int>{};
    for (final group in _modifierGroups) {
      if (group.keys.any(modifiers.contains)) {
        result.add(group.keys.first.keyId);
      }
    }
    return result;
  }
}

enum HotkeyAction {
  toggleOverlay,
  navigateUp,
  navigateDown,
  navigateLeft,
  navigateRight,
  prevGrenade,
  nextGrenade,
  prevStep,
  nextStep,
  toggleSmoke,
  toggleFlash,
  toggleMolotov,
  toggleHE,
  toggleWallbang,
  hideOverlay,
  togglePlayPause,
  toggleMediaFullscreenPreview,
  increaseNavSpeed,
  decreaseNavSpeed,
  scrollUp,
  scrollDown,
}

class HotkeyConflictException implements Exception {
  final HotkeyAction action;
  final HotkeyAction conflictingAction;
  final HotkeyConfig config;

  HotkeyConflictException({
    required this.action,
    required this.conflictingAction,
    required this.config,
  });

  @override
  String toString() =>
      'Hotkey conflict: $action conflicts with $conflictingAction (${config.toDisplayString()})';
}

Map<HotkeyAction, HotkeyConfig> defaultHotkeyBindings() {
  return {
    HotkeyAction.toggleOverlay: HotkeyConfig(
      key: LogicalKeyboardKey.keyG,
      modifiers: {LogicalKeyboardKey.alt},
    ),
    HotkeyAction.navigateUp: HotkeyConfig(key: LogicalKeyboardKey.arrowUp),
    HotkeyAction.navigateDown: HotkeyConfig(key: LogicalKeyboardKey.arrowDown),
    HotkeyAction.navigateLeft: HotkeyConfig(key: LogicalKeyboardKey.arrowLeft),
    HotkeyAction.navigateRight:
        HotkeyConfig(key: LogicalKeyboardKey.arrowRight),
    HotkeyAction.prevGrenade: HotkeyConfig(key: LogicalKeyboardKey.pageUp),
    HotkeyAction.nextGrenade: HotkeyConfig(key: LogicalKeyboardKey.pageDown),
    HotkeyAction.prevStep: HotkeyConfig(key: LogicalKeyboardKey.bracketLeft),
    HotkeyAction.nextStep: HotkeyConfig(key: LogicalKeyboardKey.bracketRight),
    HotkeyAction.toggleSmoke: HotkeyConfig(key: LogicalKeyboardKey.digit7),
    HotkeyAction.toggleFlash: HotkeyConfig(key: LogicalKeyboardKey.digit8),
    HotkeyAction.toggleMolotov: HotkeyConfig(key: LogicalKeyboardKey.digit9),
    HotkeyAction.toggleHE: HotkeyConfig(key: LogicalKeyboardKey.digit0),
    HotkeyAction.toggleWallbang: HotkeyConfig(
      key: LogicalKeyboardKey.digit0,
      modifiers: {LogicalKeyboardKey.alt},
    ),
    HotkeyAction.hideOverlay: HotkeyConfig(key: LogicalKeyboardKey.escape),
    HotkeyAction.togglePlayPause: HotkeyConfig(
      key: LogicalKeyboardKey.keyP,
      modifiers: {LogicalKeyboardKey.alt},
    ),
    HotkeyAction.toggleMediaFullscreenPreview: HotkeyConfig(
      key: LogicalKeyboardKey.enter,
      modifiers: {LogicalKeyboardKey.alt},
    ),
    HotkeyAction.increaseNavSpeed: HotkeyConfig(key: LogicalKeyboardKey.equal),
    HotkeyAction.decreaseNavSpeed: HotkeyConfig(key: LogicalKeyboardKey.minus),
    HotkeyAction.scrollUp: HotkeyConfig(
      key: LogicalKeyboardKey.pageUp,
      modifiers: {LogicalKeyboardKey.alt},
    ),
    HotkeyAction.scrollDown: HotkeyConfig(
      key: LogicalKeyboardKey.pageDown,
      modifiers: {LogicalKeyboardKey.alt},
    ),
  };
}
