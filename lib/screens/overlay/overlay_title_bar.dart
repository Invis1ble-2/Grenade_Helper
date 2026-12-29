import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../models.dart';
import '../../services/settings_service.dart';
import '../../theme/app_design_system.dart';
import '../../widgets/grenade_type_icon.dart';
import 'overlay_hotkey_helper.dart';
import 'overlay_window_shared.dart';

/// 悬浮窗顶部标题栏，包含地图标识、道具标题、速度指示、类型过滤与关闭按钮。
class OverlayTitleBar extends StatelessWidget {
  final String mapName;
  final String grenadeTitle;
  final int navSpeedLevel;
  final Set<int> activeFilters;
  final Map<HotkeyAction, HotkeyConfig> hotkeys;
  final VoidCallback onStartDrag;
  final VoidCallback onClose;
  final ValueChanged<int> onToggleFilter;

  const OverlayTitleBar({
    super.key,
    required this.mapName,
    required this.grenadeTitle,
    required this.navSpeedLevel,
    required this.activeFilters,
    required this.hotkeys,
    required this.onStartDrag,
    required this.onClose,
    required this.onToggleFilter,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onPanStart: (_) => onStartDrag(),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isCompact = constraints.maxWidth < 460;
          final horizontalPadding = isCompact ? 8.0 : 16.0;
          final mapToTitleGap = isCompact ? 4.0 : 12.0;
          final titleToSpeedGap = isCompact ? 4.0 : 0.0;
          final speedToFilterGap = isCompact ? 4.0 : 8.0;
          final filterToCloseGap = isCompact ? 6.0 : 12.0;
          final filterIconSize = isCompact ? 15.0 : 18.0;
          final filterItemPadding = isCompact ? 2.0 : 3.0;
          final double mapMaxWidth;
          final double speedMaxWidth;
          if (isCompact) {
            final available = constraints.maxWidth - (16 + 18 + 95 + 28);
            if (available >= 76) {
              mapMaxWidth = (available * 0.28).clamp(32.0, 110.0);
              speedMaxWidth = (available * 0.28).clamp(36.0, 120.0);
            } else {
              final fallbackMaxWidth = math.max(0.0, available * 0.28);
              mapMaxWidth = fallbackMaxWidth;
              speedMaxWidth = fallbackMaxWidth;
            }
          } else {
            final available = constraints.maxWidth - 212;
            mapMaxWidth = (available * 0.30).clamp(64.0, 110.0);
            speedMaxWidth = (available * 0.34).clamp(72.0, 120.0);
          }

          return Container(
            constraints: const BoxConstraints(minHeight: 44),
            padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.4),
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(14)),
            ),
            child: Row(
              children: [
                // 限制非弹性标签最大宽度，避免窄窗挤压崩溃
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: mapMaxWidth),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.orange.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      mapName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.orange,
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ),
                SizedBox(width: mapToTitleGap),
                Expanded(
                  child: Text(
                    grenadeTitle,
                    maxLines: 1,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w500,
                      fontSize: 14,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (titleToSpeedGap > 0) SizedBox(width: titleToSpeedGap),
                _SpeedIndicator(
                  navSpeedLevel: navSpeedLevel,
                  hotkeys: hotkeys,
                  maxWidth: speedMaxWidth,
                ),
                SizedBox(width: speedToFilterGap),
                _FilterButtons(
                  activeFilters: activeFilters,
                  onToggleFilter: onToggleFilter,
                  iconSize: filterIconSize,
                  itemHorizontalPadding: filterItemPadding,
                ),
                SizedBox(width: filterToCloseGap),
                OverlayWindowButton(
                  icon: Icons.remove,
                  onTap: onClose,
                  color: Colors.grey,
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _SpeedIndicator extends StatelessWidget {
  final int navSpeedLevel;
  final Map<HotkeyAction, HotkeyConfig> hotkeys;
  final double maxWidth;

  const _SpeedIndicator({
    required this.navSpeedLevel,
    required this.hotkeys,
    required this.maxWidth,
  });

  @override
  Widget build(BuildContext context) {
    final increaseSpeedKey =
        overlayHotkeyLabel(hotkeys, HotkeyAction.increaseNavSpeed);
    final decreaseSpeedKey =
        overlayHotkeyLabel(hotkeys, HotkeyAction.decreaseNavSpeed);

    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: Colors.orange.withValues(alpha: 0.2),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: Colors.orange.withValues(alpha: 0.5),
            width: 1,
          ),
        ),
        child: Text(
          '速度:$navSpeedLevel/5 ($decreaseSpeedKey/$increaseSpeedKey)',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.orange,
            fontSize: 10,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
  }
}

class _FilterButtons extends StatelessWidget {
  final Set<int> activeFilters;
  final ValueChanged<int> onToggleFilter;
  final double iconSize;
  final double itemHorizontalPadding;

  const _FilterButtons({
    required this.activeFilters,
    required this.onToggleFilter,
    required this.iconSize,
    required this.itemHorizontalPadding,
  });

  static const AppThemeExtension _palette = AppThemeExtension.dark;

  static final List<(int type, Color color)> _filterItems = [
    (GrenadeType.smoke, _palette.smoke),
    (GrenadeType.flash, _palette.flash),
    (GrenadeType.molotov, _palette.molotov),
    (GrenadeType.he, _palette.he),
    (GrenadeType.wallbang, _palette.wallbang),
  ];

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: _filterItems.map((item) {
        final (type, color) = item;
        final isActive = activeFilters.contains(type);
        return GestureDetector(
          onTap: () => onToggleFilter(type),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: itemHorizontalPadding),
            child: GrenadeTypeIcon(
              type: type,
              size: iconSize,
              color: isActive ? color : Colors.grey.withValues(alpha: 0.3),
            ),
          ),
        );
      }).toList(growable: false),
    );
  }
}
