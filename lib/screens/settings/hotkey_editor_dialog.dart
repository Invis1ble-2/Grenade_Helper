import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../main.dart' show globalHotkeyService;
import '../../services/settings/hotkey_models.dart'
    show normalizeHotkeyPrimaryKey;
import '../../services/settings_service.dart';
import '../../services/windows_navigation_polling_service.dart';
import '../../widgets/map_icon.dart';
import 'settings_data_dialogs.dart' show DialogCloseGuard;

/// 地图选项图标与名称标签
class SettingsMapDropdownLabel extends StatelessWidget {
  final String iconPath;
  final String text;

  const SettingsMapDropdownLabel({
    super.key,
    required this.iconPath,
    required this.text,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        MapIcon(path: iconPath, size: 20),
        const SizedBox(width: 10),
        Flexible(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 220),
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ],
    );
  }
}

/// 快捷键录制与编辑对话框
class HotkeyEditorDialog extends StatefulWidget {
  final HotkeyAction action;
  final String label;
  final HotkeyConfig? currentConfig;
  final Future<String?> Function(HotkeyConfig) onSave;
  final ValueChanged<bool>? onListeningChanged;

  const HotkeyEditorDialog({
    super.key,
    required this.action,
    required this.label,
    required this.currentConfig,
    required this.onSave,
    this.onListeningChanged,
  });

  @override
  State<HotkeyEditorDialog> createState() => _HotkeyEditorDialogState();
}

class _HotkeyEditorDialogState extends State<HotkeyEditorDialog> {
  HotkeyConfig? _newConfig;
  final FocusNode _focusNode = FocusNode();
  Object? _pauseToken;
  LogicalKeyboardKey? _consumedKeyPendingUp;
  bool _isListening = false;
  bool _isSaving = false;
  final DialogCloseGuard _closeGuard = DialogCloseGuard();
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _newConfig = widget.currentConfig;
    _pauseToken = globalHotkeyService?.acquireRecordingPause();
  }

  @override
  void dispose() {
    if (_isListening) {
      widget.onListeningChanged?.call(false);
    }
    globalHotkeyService?.releaseRecordingPause(_pauseToken);
    _pauseToken = null;
    _focusNode.dispose();
    super.dispose();
  }

  void _setListening(bool listening) {
    if (listening) {
      _consumedKeyPendingUp = null;
    }
    if (_isListening == listening) return;
    _isListening = listening;
    if (listening && _pauseToken == null) {
      _pauseToken = globalHotkeyService?.acquireRecordingPause();
    }
    widget.onListeningChanged?.call(listening);
  }

  bool _matchesConsumedKey(LogicalKeyboardKey key) {
    final pending = _consumedKeyPendingUp;
    if (pending == null) return false;
    return key == pending ||
        normalizeHotkeyPrimaryKey(key) == normalizeHotkeyPrimaryKey(pending);
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (_consumedKeyPendingUp != null) {
      if (event is KeyUpEvent && _matchesConsumedKey(event.logicalKey)) {
        _consumedKeyPendingUp = null;
        return KeyEventResult.handled;
      }
      if (event is KeyRepeatEvent && _matchesConsumedKey(event.logicalKey)) {
        return KeyEventResult.handled;
      }
      if (event is KeyDownEvent) {
        _consumedKeyPendingUp = null;
      }
    }
    if (_isSaving) {
      return KeyEventResult.handled;
    }
    if (!_isListening) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent) {
      // 监听态消费包括修饰键与 Tab/Esc 在内的所有事件，避免误关弹窗或移走焦点
      if (_isModifierKey(event.logicalKey)) {
        return KeyEventResult.handled;
      }
      if (Platform.isWindows &&
          !WindowsHotkeyPollingService.isSupportedLogicalKey(
            event.logicalKey,
          )) {
        setState(() {
          _errorText = '当前平台暂不支持该按键，请更换按键';
        });
        return KeyEventResult.handled;
      }

      final modifiers = <LogicalKeyboardKey>{};
      if (HardwareKeyboard.instance.isAltPressed) {
        modifiers.add(LogicalKeyboardKey.alt);
      }
      if (HardwareKeyboard.instance.isControlPressed) {
        modifiers.add(LogicalKeyboardKey.control);
      }
      if (HardwareKeyboard.instance.isShiftPressed) {
        modifiers.add(LogicalKeyboardKey.shift);
      }
      if (HardwareKeyboard.instance.isMetaPressed) {
        modifiers.add(LogicalKeyboardKey.meta);
      }

      final normalizedKey = normalizeHotkeyPrimaryKey(event.logicalKey);
      setState(() {
        _newConfig = HotkeyConfig(
          key: normalizedKey,
          modifiers: modifiers,
        );
        _setListening(false);
        _consumedKeyPendingUp = event.logicalKey;
        _errorText = null;
      });
      return KeyEventResult.handled;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_isSaving,
      child: AlertDialog(
        scrollable: true,
        title: Text('设置快捷键: ${widget.label}'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '当前: ${widget.currentConfig?.toDisplayString() ?? "未设置"}',
              style: TextStyle(color: Colors.grey[500]),
            ),
            const SizedBox(height: 24),
            Focus(
              focusNode: _focusNode,
              autofocus: true,
              onFocusChange: (hasFocus) {
                if (hasFocus) return;
                _consumedKeyPendingUp = null;
                if (!_isListening) return;
                // 失焦时退出监听态，退场卸载期避免调用 setState
                if (mounted) {
                  setState(() => _setListening(false));
                } else {
                  _setListening(false);
                }
              },
              onKeyEvent: _handleKeyEvent,
              child: GestureDetector(
                onTap: _isSaving
                    ? null
                    : () {
                        setState(() {
                          _setListening(true);
                          _errorText = null;
                        });
                        _focusNode.requestFocus();
                      },
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(24),
                  decoration: BoxDecoration(
                    color: _isListening
                        ? Theme.of(context)
                            .colorScheme
                            .primary
                            .withValues(alpha: 0.1)
                        : Colors.grey.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: _isListening
                          ? Theme.of(context).colorScheme.primary
                          : Colors.grey,
                      width: 2,
                    ),
                  ),
                  child: Column(
                    children: [
                      Icon(
                        _isListening ? Icons.keyboard : Icons.touch_app,
                        size: 40,
                        color: _isListening
                            ? Theme.of(context).colorScheme.primary
                            : Colors.grey,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        _isListening
                            ? '请按下新的快捷键组合...'
                            : _newConfig?.toDisplayString() ?? '点击此处开始设置',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w500,
                          color: _isListening
                              ? Theme.of(context).colorScheme.primary
                              : null,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (_errorText != null) ...[
              const SizedBox(height: 12),
              Text(
                _errorText!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: _isSaving ? null : () => _closeGuard.pop(context),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: _newConfig != null && !_isSaving
                ? () async {
                    if (_isSaving || !_closeGuard.canClose(context)) return;
                    setState(() {
                      _setListening(false);
                      _isSaving = true;
                      _errorText = null;
                    });

                    var saveCompleted = false;
                    try {
                      final error = await widget.onSave(_newConfig!);
                      saveCompleted = true;
                      if (!mounted || !context.mounted) return;

                      if (error == null) {
                        final closed = _closeGuard.dismissSelf(context);
                        if (!closed && mounted) {
                          setState(() => _isSaving = false);
                        }
                        return;
                      }

                      setState(() {
                        _isSaving = false;
                        _errorText = error;
                      });
                    } finally {
                      if (!saveCompleted && mounted) {
                        setState(() => _isSaving = false);
                      }
                    }
                  }
                : null,
            child: _isSaving
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('保存'),
          ),
        ],
      ),
    );
  }

  bool _isModifierKey(LogicalKeyboardKey key) {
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
}
