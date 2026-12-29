import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../services/settings_service.dart';
import '../../theme/app_design_system.dart';
import '../../widgets/responsive_scale_box.dart';

double _safeClampDouble(
        double value, double min, double max, double fallback) =>
    value.isFinite ? value.clamp(min, max).toDouble() : fallback;

class _ResponsiveTrailingTile extends StatelessWidget {
  static const double _narrowBreakpoint = 420;

  final Widget title;
  final Widget? subtitle;
  final Widget trailing;
  final Widget? narrowTrailing;
  final bool scaleDownOnNarrow;

  const _ResponsiveTrailingTile({
    required this.title,
    this.subtitle,
    required this.trailing,
    this.narrowTrailing,
    this.scaleDownOnNarrow = false,
  });

  @override
  Widget build(BuildContext context) {
    return EffectiveWidthBuilder(
      builder: (context, constraints, effectiveWidth, _) {
        if (effectiveWidth >= _narrowBreakpoint) {
          return ListTile(
            title: title,
            subtitle: subtitle,
            trailing: trailing,
          );
        }
        Widget below = narrowTrailing ?? trailing;
        if (scaleDownOnNarrow) {
          below = ScaleDownBox(child: below);
        }
        return ListTile(
          title: title,
          subtitle: Padding(
            padding: EdgeInsets.only(top: subtitle == null ? 8 : 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (subtitle != null) ...[
                  subtitle!,
                  const SizedBox(height: 8),
                ],
                below,
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ResponsiveSliderTile extends StatelessWidget {
  final String title;
  final String subtitle;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final String? label;
  final double wideWidth;
  final ValueChanged<double> onChanged;

  const _ResponsiveSliderTile({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    this.label,
    required this.wideWidth,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final slider = Slider(
      value: value,
      min: min,
      max: max,
      divisions: divisions,
      label: label,
      onChanged: onChanged,
    );
    return _ResponsiveTrailingTile(
      title: Text(title),
      subtitle: Text(subtitle),
      trailing: SizedBox(width: wideWidth, child: slider),
      narrowTrailing: slider,
    );
  }
}

/// 通用设置分区卡片容器
class SettingsSectionCard extends StatelessWidget {
  final String iconAsset;
  final String title;
  final String? subtitle;
  final bool danger;
  final List<Widget> children;

  const SettingsSectionCard({
    super.key,
    required this.iconAsset,
    required this.title,
    this.subtitle,
    this.danger = false,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final accentColor = danger
        ? Theme.of(context).colorScheme.error
        : Theme.of(context).colorScheme.primary;

    return Card(
      color: Colors.transparent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  width: 34,
                  height: 34,
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color: accentColor.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: SvgPicture.asset(
                    iconAsset,
                    colorFilter: ColorFilter.mode(accentColor, BlendMode.srcIn),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          color: danger
                              ? Theme.of(context).colorScheme.error
                              : null,
                        ),
                      ),
                      if (subtitle != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 3),
                          child: Text(
                            subtitle!,
                            style: TextStyle(
                              fontSize: 12,
                              color: Colors.grey[500],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          ...children,
        ],
      ),
    );
  }
}

/// 桌面端热键配置分区
class DesktopHotkeySection extends StatelessWidget {
  final Map<HotkeyAction, HotkeyConfig> hotkeys;
  final void Function(HotkeyAction action, String label) onEditHotkey;
  final VoidCallback onResetHotkeys;

  const DesktopHotkeySection({
    super.key,
    required this.hotkeys,
    required this.onEditHotkey,
    required this.onResetHotkeys,
  });

  static const List<List<(HotkeyAction, String)>> _hotkeyGroups = [
    [
      (HotkeyAction.toggleOverlay, '显示/隐藏悬浮窗'),
      (HotkeyAction.hideOverlay, '隐藏悬浮窗'),
      (HotkeyAction.navigateUp, '向上导航点位'),
      (HotkeyAction.navigateDown, '向下导航点位'),
      (HotkeyAction.navigateLeft, '向左导航点位'),
      (HotkeyAction.navigateRight, '向右导航点位'),
    ],
    [
      (HotkeyAction.prevGrenade, '上一个道具'),
      (HotkeyAction.nextGrenade, '下一个道具'),
      (HotkeyAction.prevStep, '上一个步骤'),
      (HotkeyAction.nextStep, '下一个步骤'),
    ],
    [
      (HotkeyAction.toggleSmoke, '烟雾弹过滤开关'),
      (HotkeyAction.toggleFlash, '闪光弹过滤开关'),
      (HotkeyAction.toggleMolotov, '燃烧弹过滤开关'),
      (HotkeyAction.toggleHE, '手雷过滤开关'),
      (HotkeyAction.toggleWallbang, '穿点过滤开关'),
    ],
    [
      (HotkeyAction.togglePlayPause, '悬浮窗播放/暂停视频'),
      (HotkeyAction.toggleMediaFullscreenPreview, '媒体全屏预览'),
    ],
    [
      (HotkeyAction.increaseNavSpeed, '增加导航速度'),
      (HotkeyAction.decreaseNavSpeed, '减少导航速度'),
      (HotkeyAction.scrollUp, '向上滚动'),
      (HotkeyAction.scrollDown, '向下滚动'),
    ],
  ];

  static final Map<HotkeyAction, String> _labelsByAction = {
    for (final group in _hotkeyGroups)
      for (final (action, label) in group) action: label,
  };

  static String labelForAction(HotkeyAction action) =>
      _labelsByAction[action] ?? action.name;

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    for (var groupIndex = 0; groupIndex < _hotkeyGroups.length; groupIndex++) {
      if (groupIndex > 0) {
        children.add(const Divider(height: 1));
      }
      for (final (action, label) in _hotkeyGroups[groupIndex]) {
        children.add(_buildHotkeyTile(context, action, label));
      }
    }
    children.add(const Divider(height: 1));
    children.add(
      Padding(
        padding: const EdgeInsets.all(12),
        child: OutlinedButton.icon(
          onPressed: onResetHotkeys,
          icon: const Icon(Icons.restore, size: 18),
          label: const Text('恢复默认快捷键'),
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.orange,
            side: const BorderSide(color: Colors.orange),
          ),
        ),
      ),
    );

    return SettingsSectionCard(
      iconAsset: 'assets/icons/settings_hotkeys.svg',
      title: '快捷键配置',
      subtitle: '点击可自定义快捷键',
      children: children,
    );
  }

  Widget _buildHotkeyTile(
      BuildContext context, HotkeyAction action, String label) {
    final config = hotkeys[action];
    final displayStr = config?.toDisplayString() ?? '未设置';
    final keyBadge = Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: context.appTheme.subtleBorder),
      ),
      child: Text(
        displayStr,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontFamily: 'monospace',
          fontWeight: FontWeight.w500,
          color: Theme.of(context).colorScheme.primary,
        ),
      ),
    );
    final editButton = IconButton(
      icon: const Icon(Icons.edit, size: 20),
      onPressed: () => onEditHotkey(action, label),
    );

    return EffectiveWidthBuilder(
      builder: (context, constraints, effectiveWidth, _) {
        if (effectiveWidth < _ResponsiveTrailingTile._narrowBreakpoint) {
          return ListTile(
            title: Text(label),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                children: [
                  Flexible(child: keyBadge),
                ],
              ),
            ),
            trailing: editButton,
          );
        }
        return ListTile(
          title: Text(label),
          trailing: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: math.max(0.0, constraints.maxWidth * 0.55),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: keyBadge),
                const SizedBox(width: 8),
                editButton,
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 桌面端悬浮窗设置分区
class DesktopOverlaySection extends StatelessWidget {
  final double overlayOpacity;
  final int overlaySize;
  final int overlayNavSpeed;
  final ValueChanged<double> onOverlayOpacityChanged;
  final ValueChanged<int> onOverlaySizeChanged;
  final ValueChanged<int> onOverlayNavSpeedChanged;

  const DesktopOverlaySection({
    super.key,
    required this.overlayOpacity,
    required this.overlaySize,
    required this.overlayNavSpeed,
    required this.onOverlayOpacityChanged,
    required this.onOverlaySizeChanged,
    required this.onOverlayNavSpeedChanged,
  });

  @override
  Widget build(BuildContext context) {
    final safeOverlayOpacity = _safeClampDouble(overlayOpacity, 0.3, 1.0, 0.9);
    final safeOverlaySize = overlaySize.clamp(0, 2);
    final safeOverlayNavSpeed = overlayNavSpeed.clamp(1, 5);

    final sizeSelector = SegmentedButton<int>(
      segments: const [
        ButtonSegment(value: 0, label: Text('小')),
        ButtonSegment(value: 1, label: Text('中')),
        ButtonSegment(value: 2, label: Text('大')),
      ],
      selected: {safeOverlaySize},
      onSelectionChanged: (value) => onOverlaySizeChanged(value.first),
    );

    return SettingsSectionCard(
      iconAsset: 'assets/icons/settings_overlay.svg',
      title: '悬浮窗设置',
      children: [
        _ResponsiveSliderTile(
          title: '透明度',
          subtitle: '${(safeOverlayOpacity * 100).toInt()}%',
          value: safeOverlayOpacity,
          min: 0.3,
          max: 1.0,
          divisions: 14,
          wideWidth: 200,
          onChanged: onOverlayOpacityChanged,
        ),
        _ResponsiveTrailingTile(
          title: const Text('窗口尺寸'),
          subtitle: Text(
            ['小 (500×800)', '中 (550×850)', '大 (600×950)'][safeOverlaySize],
          ),
          trailing: sizeSelector,
          scaleDownOnNarrow: true,
        ),
        _ResponsiveSliderTile(
          title: '导航速度',
          subtitle: '$safeOverlayNavSpeed 档',
          value: safeOverlayNavSpeed.toDouble(),
          min: 1,
          max: 5,
          divisions: 4,
          label: '$safeOverlayNavSpeed 档',
          wideWidth: 200,
          onChanged: (value) => onOverlayNavSpeedChanged(value.round()),
        ),
      ],
    );
  }
}

/// 通用外观设置分区
class GeneralAppearanceSection extends StatelessWidget {
  final bool isDesktop;
  final int themeMode;
  final bool closeToTray;
  final ValueChanged<int> onThemeModeChanged;
  final ValueChanged<bool> onCloseToTrayChanged;

  const GeneralAppearanceSection({
    super.key,
    required this.isDesktop,
    required this.themeMode,
    required this.closeToTray,
    required this.onThemeModeChanged,
    required this.onCloseToTrayChanged,
  });

  @override
  Widget build(BuildContext context) {
    final safeThemeMode = themeMode.clamp(0, 2);
    return SettingsSectionCard(
      iconAsset: 'assets/icons/settings_general.svg',
      title: isDesktop ? '通用设置' : '外观设置',
      children: [
        _ResponsiveTrailingTile(
          title: const Text('主题模式'),
          trailing: SegmentedButton<int>(
            segments: const [
              ButtonSegment(
                value: 0,
                icon: Icon(Icons.brightness_auto),
                label: Text('自动'),
              ),
              ButtonSegment(
                value: 1,
                icon: Icon(Icons.light_mode),
                label: Text('浅色'),
              ),
              ButtonSegment(
                value: 2,
                icon: Icon(Icons.dark_mode),
                label: Text('深色'),
              ),
            ],
            selected: {safeThemeMode},
            onSelectionChanged: (value) => onThemeModeChanged(value.first),
          ),
          scaleDownOnNarrow: true,
        ),
        if (isDesktop)
          SwitchListTile(
            title: const Text('关闭按钮最小化到托盘'),
            subtitle: const Text('关闭时隐藏到系统托盘，不退出程序'),
            value: closeToTray,
            onChanged: onCloseToTrayChanged,
          ),
      ],
    );
  }
}

/// 地图显示设置分区
class MapDisplaySection extends StatelessWidget {
  final bool isDesktop;
  final int mapLineColor;
  final double mapLineOpacity;
  final double impactAreaOpacity;
  final bool mapMarkerUseEmoji;
  final bool showUpperFloorOnLower;
  final ValueChanged<int> onMapLineColorChanged;
  final ValueChanged<double> onMapLineOpacityChanged;
  final ValueChanged<double> onImpactAreaOpacityChanged;
  final ValueChanged<bool> onMapMarkerUseEmojiChanged;
  final ValueChanged<bool>? onShowUpperFloorOnLowerChanged;

  const MapDisplaySection({
    super.key,
    required this.isDesktop,
    required this.mapLineColor,
    required this.mapLineOpacity,
    required this.impactAreaOpacity,
    required this.mapMarkerUseEmoji,
    this.showUpperFloorOnLower = false,
    required this.onMapLineColorChanged,
    required this.onMapLineOpacityChanged,
    required this.onImpactAreaOpacityChanged,
    required this.onMapMarkerUseEmojiChanged,
    this.onShowUpperFloorOnLowerChanged,
  });

  static const List<int> _presetLineColors = [
    0xFFE040FB,
    0xFF448AFF,
    0xFF18FFFF,
    0xFF69F0AE,
    0xFFFFAB40,
    0xFFFF5252,
    0xFFFFFFFF,
  ];

  @override
  Widget build(BuildContext context) {
    final safeMapLineOpacity = _safeClampDouble(mapLineOpacity, 0.1, 1.0, 0.6);
    final safeImpactAreaOpacity =
        _safeClampDouble(impactAreaOpacity, 0.1, 1.0, 0.4);
    final colorPicker = Wrap(
      spacing: 12,
      runSpacing: 8,
      children: _presetLineColors.map((colorValue) {
        final isSelected = mapLineColor == colorValue;
        return GestureDetector(
          onTap: () => onMapLineColorChanged(colorValue),
          child: Container(
            width: 24,
            height: 24,
            decoration: BoxDecoration(
              color: Color(colorValue),
              shape: BoxShape.circle,
              border: Border.all(
                color: isSelected ? Colors.white : Colors.transparent,
                width: 2,
              ),
              boxShadow: isSelected
                  ? [
                      BoxShadow(
                        color: Color(colorValue).withValues(alpha: 0.5),
                        blurRadius: 6,
                        spreadRadius: 2,
                      ),
                    ]
                  : null,
            ),
            child: isSelected
                ? const Icon(Icons.check, size: 16, color: Colors.black54)
                : null,
          ),
        );
      }).toList(),
    );
    return SettingsSectionCard(
      iconAsset: 'assets/icons/settings_map.svg',
      title: '地图显示',
      children: [
        ListTile(
          title: const Text('连接线颜色'),
          subtitle: isDesktop
              ? Padding(
                  padding: const EdgeInsets.only(top: 8.0),
                  child: colorPicker,
                )
              : colorPicker,
        ),
        _ResponsiveSliderTile(
          title: '连接线透明度',
          subtitle: '${(safeMapLineOpacity * 100).toInt()}%',
          value: safeMapLineOpacity,
          min: 0.1,
          max: 1.0,
          divisions: 9,
          wideWidth: isDesktop ? 200 : 150,
          onChanged: onMapLineOpacityChanged,
        ),
        if (isDesktop)
          _ResponsiveSliderTile(
            title: '爆点区域透明度',
            subtitle: '${(safeImpactAreaOpacity * 100).toInt()}%',
            value: safeImpactAreaOpacity,
            min: 0.1,
            max: 1.0,
            divisions: 9,
            wideWidth: 200,
            onChanged: onImpactAreaOpacityChanged,
          ),
        SwitchListTile(
          title: const Text('使用旧版道具图标'),
          subtitle: const Text('所有界面的道具类型图标统一切换为旧版'),
          value: mapMarkerUseEmoji,
          onChanged: onMapMarkerUseEmojiChanged,
        ),
        SwitchListTile(
          title: const Text('双层地图 F1 同时显示 F2 底图'),
          subtitle: const Text('在双层地图选择 F1 时，于下方叠加显示 F2 层底图作为参照'),
          value: showUpperFloorOnLower,
          onChanged: onShowUpperFloorOnLowerChanged,
        ),
      ],
    );
  }
}

/// 标点操作设置分区
class MarkerOperationSection extends StatelessWidget {
  final bool isDesktop;
  final int grenadeCreateMode;
  final bool showMapGrenadeList;
  final bool highDensityClusterMode;
  final int markerMoveMode;
  final double joystickOpacity;
  final int joystickSpeed;
  final ValueChanged<int> onGrenadeCreateModeChanged;
  final ValueChanged<bool> onShowMapGrenadeListChanged;
  final ValueChanged<bool> onHighDensityClusterModeChanged;
  final ValueChanged<int> onMarkerMoveModeChanged;
  final ValueChanged<double> onJoystickOpacityChanged;
  final ValueChanged<int> onJoystickSpeedChanged;

  const MarkerOperationSection({
    super.key,
    required this.isDesktop,
    required this.grenadeCreateMode,
    required this.showMapGrenadeList,
    required this.highDensityClusterMode,
    required this.markerMoveMode,
    required this.joystickOpacity,
    required this.joystickSpeed,
    required this.onGrenadeCreateModeChanged,
    required this.onShowMapGrenadeListChanged,
    required this.onHighDensityClusterModeChanged,
    required this.onMarkerMoveModeChanged,
    required this.onJoystickOpacityChanged,
    required this.onJoystickSpeedChanged,
  });

  @override
  Widget build(BuildContext context) {
    final safeGrenadeCreateMode = grenadeCreateMode.clamp(0, 1);
    final safeMarkerMoveMode = markerMoveMode.clamp(0, 1);
    final safeJoystickOpacity =
        _safeClampDouble(joystickOpacity, 0.1, 1.0, 0.8);
    final safeJoystickSpeed = joystickSpeed.clamp(1, 5);

    final createModeSelector = SegmentedButton<int>(
      segments: const [
        ButtonSegment(value: 0, label: Text('单点新增')),
        ButtonSegment(value: 1, label: Text('长按新增')),
      ],
      selected: {safeGrenadeCreateMode},
      onSelectionChanged: (value) => onGrenadeCreateModeChanged(value.first),
    );
    final moveModeSelector = SegmentedButton<int>(
      segments: const [
        ButtonSegment(value: 0, label: Text('长按选定')),
        ButtonSegment(value: 1, label: Text('摇杆移动')),
      ],
      selected: {safeMarkerMoveMode},
      onSelectionChanged: (value) => onMarkerMoveModeChanged(value.first),
    );

    return SettingsSectionCard(
      iconAsset: 'assets/icons/settings_marker.svg',
      title: '标点操作',
      children: [
        _ResponsiveTrailingTile(
          title: const Text('新增方式'),
          subtitle: Text(
            safeGrenadeCreateMode == 0
                ? '单点地图立即新增道具'
                : (isDesktop ? '长按地图新增道具（鼠标左键按住）' : '长按地图新增道具'),
          ),
          trailing: createModeSelector,
          scaleDownOnNarrow: true,
        ),
        SwitchListTile(
          title: const Text('地图界面显示道具列表'),
          subtitle: const Text('显示当前地图全部道具列表，便于管理和删除'),
          value: showMapGrenadeList,
          onChanged: onShowMapGrenadeListChanged,
        ),
        SwitchListTile(
          title: const Text('高密度模式/强聚合模式'),
          subtitle: const Text('仅增大地图页聚合范围'),
          value: highDensityClusterMode,
          onChanged: onHighDensityClusterModeChanged,
        ),
        if (!isDesktop) ...[
          _ResponsiveTrailingTile(
            title: const Text('移动模式'),
            subtitle:
                Text(safeMarkerMoveMode == 0 ? '长按选定后点击目标位置' : '长按选定后使用摇杆'),
            trailing: moveModeSelector,
            scaleDownOnNarrow: true,
          ),
          if (safeMarkerMoveMode == 1) ...[
            _ResponsiveSliderTile(
              title: '摇杆透明度',
              subtitle: '${(safeJoystickOpacity * 100).toInt()}%',
              value: safeJoystickOpacity,
              min: 0.1,
              max: 1.0,
              divisions: 9,
              wideWidth: 150,
              onChanged: onJoystickOpacityChanged,
            ),
            _ResponsiveSliderTile(
              title: '移动速度',
              subtitle: '$safeJoystickSpeed 档',
              value: safeJoystickSpeed.toDouble(),
              min: 1,
              max: 5,
              divisions: 4,
              wideWidth: 150,
              onChanged: (value) => onJoystickSpeedChanged(value.toInt()),
            ),
          ],
        ],
      ],
    );
  }
}

/// 桌面端数据存储目录分区
class DesktopDataStorageSection extends StatelessWidget {
  final String currentDataPath;
  final String defaultDataPath;
  final VoidCallback onResetToDefaultPath;
  final VoidCallback onChangeDataDirectory;

  const DesktopDataStorageSection({
    super.key,
    required this.currentDataPath,
    required this.defaultDataPath,
    required this.onResetToDefaultPath,
    required this.onChangeDataDirectory,
  });

  @override
  Widget build(BuildContext context) {
    final showResetButton =
        currentDataPath != defaultDataPath && currentDataPath.isNotEmpty;
    final resetButton = TextButton.icon(
      onPressed: onResetToDefaultPath,
      icon: const Icon(Icons.restore, size: 18),
      label: const Text('恢复默认'),
      style: TextButton.styleFrom(foregroundColor: Colors.grey),
    );
    final changeButton = ElevatedButton.icon(
      onPressed: onChangeDataDirectory,
      icon: const Icon(Icons.folder_open, size: 18),
      label: const Text('更改目录'),
      style: ElevatedButton.styleFrom(
        backgroundColor: Colors.orange,
        foregroundColor: Colors.black,
      ),
    );

    return SettingsSectionCard(
      iconAsset: 'assets/icons/settings_storage.svg',
      title: '数据存储',
      subtitle: '更改数据目录需要重启应用',
      children: [
        _ResponsiveTrailingTile(
          title: const Text('当前数据目录'),
          subtitle: Text(
            currentDataPath.isEmpty ? '加载中...' : currentDataPath,
            style: TextStyle(
              fontSize: 12,
              color: currentDataPath == defaultDataPath
                  ? Colors.grey
                  : Colors.orange,
            ),
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showResetButton) resetButton,
              const SizedBox(width: 8),
              changeButton,
            ],
          ),
          narrowTrailing: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (showResetButton) resetButton,
              changeButton,
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.amber.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.amber.withValues(alpha: 0.3)),
            ),
            child: Row(
              children: [
                Icon(Icons.info_outline, color: Colors.amber[700], size: 20),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    '更改目录后需要手动重启应用。您可以选择自动将现有数据迁移到新目录。\n\n注意：更改目录后卸载应用需要手动删除更改过后数据目录的所有数据。',
                    style: TextStyle(fontSize: 12, color: Colors.amber[700]),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// 数据管理危险操作分区
class DataManagementSection extends StatelessWidget {
  final VoidCallback onInitializeBuiltinAreaMetadata;
  final VoidCallback onDeleteMapGrenades;
  final VoidCallback onDeleteCustomMaps;
  final VoidCallback onBatchSelectDelete;
  final VoidCallback onCleanupOrphanMediaFiles;

  const DataManagementSection({
    super.key,
    required this.onInitializeBuiltinAreaMetadata,
    required this.onDeleteMapGrenades,
    required this.onDeleteCustomMaps,
    required this.onBatchSelectDelete,
    required this.onCleanupOrphanMediaFiles,
  });

  @override
  Widget build(BuildContext context) {
    return SettingsSectionCard(
      iconAsset: 'assets/icons/settings_data.svg',
      title: '危险操作',
      subtitle: '这些操作可能删除或覆盖本地数据',
      danger: true,
      children: [
        ListTile(
          leading: const Icon(Icons.playlist_add_check, color: Colors.teal),
          title: const Text('重导入默认区域标签/数据'),
          subtitle: const Text('一键补齐内置默认区域标签与区域几何数据'),
          trailing: const Icon(Icons.chevron_right),
          onTap: onInitializeBuiltinAreaMetadata,
        ),
        ListTile(
          leading: const Icon(Icons.delete_sweep, color: Colors.redAccent),
          title: const Text('清空地图道具'),
          subtitle: const Text('删除选定地图的所有道具数据'),
          trailing: const Icon(Icons.chevron_right),
          onTap: onDeleteMapGrenades,
        ),
        ListTile(
          leading: const Icon(Icons.delete_forever, color: Colors.red),
          title: const Text('删除自定义地图'),
          subtitle: const Text('支持多选删除自定义地图及其关联数据'),
          trailing: const Icon(Icons.chevron_right),
          onTap: onDeleteCustomMaps,
        ),
        ListTile(
          leading: const Icon(Icons.checklist, color: Colors.orange),
          title: const Text('批量选择删除'),
          subtitle: const Text('精确选择要删除的道具，支持预览'),
          trailing: const Icon(Icons.chevron_right),
          onTap: onBatchSelectDelete,
        ),
        ListTile(
          leading: const Icon(
            Icons.cleaning_services,
            color: Colors.lightBlueAccent,
          ),
          title: const Text('清理孤儿媒体文件'),
          subtitle: const Text('扫描并清理未被道具和自定义地图引用的媒体与残留记录'),
          trailing: const Icon(Icons.chevron_right),
          onTap: onCleanupOrphanMediaFiles,
        ),
      ],
    );
  }
}
