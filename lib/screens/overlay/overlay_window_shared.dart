import 'dart:io';

import 'package:flutter/material.dart';

import '../../models/overlay_snapshot.dart';
import '../../services/settings_service.dart';
import 'overlay_hotkey_helper.dart';

/// 解析当前道具索引对应的步骤，越界时按需回退到首个步骤。
OverlayStepItem? resolveOverlayCurrentStep(
  OverlayGrenadeItem? grenade,
  int currentStepIndex, {
  bool fallbackToFirst = false,
}) {
  final steps = grenade?.steps;
  if (steps == null || steps.isEmpty) return null;
  if (currentStepIndex >= 0 && currentStepIndex < steps.length) {
    return steps[currentStepIndex];
  }
  return fallbackToFirst ? steps.first : null;
}

/// 格式化当前步骤标题与序号进度文案。
String formatOverlayStepProgress(
  OverlayGrenadeItem? grenade,
  int currentStepIndex,
) {
  final steps = grenade?.steps ?? const <OverlayStepItem>[];
  final title =
      (resolveOverlayCurrentStep(grenade, currentStepIndex)?.title ?? '')
          .trim();
  final label = title.isEmpty ? '步骤' : title;
  final stepNumber = steps.isEmpty ? 0 : currentStepIndex + 1;
  return '$label $stepNumber/${steps.length}';
}

/// 悬浮窗标题栏及全屏预览共享的图标按钮。
class OverlayWindowButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;
  final Color color;

  const OverlayWindowButton({
    super.key,
    required this.icon,
    required this.onTap,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      canRequestFocus: !Platform.isWindows,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.2),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Icon(icon, size: 16, color: color),
      ),
    );
  }
}

/// 生成底部快捷键提示条文案。
String buildOverlayHotkeySummaryText(
  Map<HotkeyAction, HotkeyConfig> hotkeys, {
  required bool includeFilterKeys,
}) {
  String label(HotkeyAction action) => overlayHotkeyLabel(hotkeys, action);
  final navPart =
      '${label(HotkeyAction.navigateUp)}${label(HotkeyAction.navigateLeft)}${label(HotkeyAction.navigateDown)}${label(HotkeyAction.navigateRight)} 导航';
  final filterPart = includeFilterKeys
      ? ' | ${label(HotkeyAction.toggleSmoke)}/${label(HotkeyAction.toggleFlash)}/${label(HotkeyAction.toggleMolotov)}/${label(HotkeyAction.toggleHE)}/${label(HotkeyAction.toggleWallbang)} 过滤'
      : '';
  return '$navPart$filterPart | '
      '${label(HotkeyAction.prevGrenade)}/${label(HotkeyAction.nextGrenade)} 道具 | '
      '${label(HotkeyAction.prevStep)}/${label(HotkeyAction.nextStep)} 步骤 | '
      '${label(HotkeyAction.scrollUp)}/${label(HotkeyAction.scrollDown)} 滚动 | '
      '${label(HotkeyAction.toggleMediaFullscreenPreview)} 全屏';
}
