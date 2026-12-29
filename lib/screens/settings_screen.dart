import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../main.dart' show globalHotkeyService, sendOverlayCommand;
import '../providers.dart';
import '../services/settings/hotkey_models.dart'
    show encodeHotkeyBindings, findConflictingHotkeyAction;
import '../services/settings_service.dart';
import '../theme/app_design_system.dart';
import '../utils/dialog_route_guards.dart';
import '../widgets/grenade_type_icon.dart';
import 'grenade_select_delete_screen.dart';
import 'settings/hotkey_editor_dialog.dart';
import 'settings/lan_sync_debug_section.dart';
import 'settings/settings_data_dialogs.dart';
import 'settings/settings_sections.dart';

/// 应用设置主界面
class SettingsScreen extends ConsumerStatefulWidget {
  final SettingsService? settingsService;
  final Future<void> Function(HotkeyAction, HotkeyConfig)? onHotkeyChanged;
  final Future<void> Function()? onHotkeysReset;
  final bool isActiveTab;

  const SettingsScreen({
    super.key,
    this.settingsService,
    this.onHotkeyChanged,
    this.onHotkeysReset,
    this.isActiveTab = true,
  });

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  int _selectedCategory = 0;

  Map<HotkeyAction, HotkeyConfig> _hotkeys = {};
  double _overlayOpacity = 0.9;
  int _overlaySize = 1;
  bool _closeToTray = true;
  int _overlayNavSpeed = 3;
  int _mapLineColor = 0xFFE040FB;
  double _mapLineOpacity = 0.6;
  double _impactAreaOpacity = 0.4;
  int _markerMoveMode = 0;
  int _grenadeCreateMode = 0;
  bool _showMapGrenadeList = false;
  bool _highDensityClusterMode = true;
  bool _mapMarkerUseEmoji = false;
  bool _showUpperFloorOnLower = false;
  double _joystickOpacity = 0.8;
  int _joystickSpeed = 3;
  String _currentDataPath = '';
  String _defaultDataPath = '';
  int _mutationEpoch = 0;
  int _dataPathEpoch = 0;
  final RouteContextLock _hotkeyDialogLock = RouteContextLock(
    useRouteKey: false,
    requireVisible: true,
  );

  bool get _isDesktop => SettingsService.isDesktop;

  @override
  void initState() {
    super.initState();
    widget.settingsService?.addListener(_handleExternalSettingsChanged);
    _loadSettings();
  }

  @override
  void didUpdateWidget(SettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.settingsService != widget.settingsService) {
      oldWidget.settingsService?.removeListener(_handleExternalSettingsChanged);
      widget.settingsService?.addListener(_handleExternalSettingsChanged);
    }
    if (oldWidget.settingsService != widget.settingsService ||
        (!oldWidget.isActiveTab && widget.isActiveTab)) {
      _loadSettings();
    }
  }

  @override
  void dispose() {
    widget.settingsService?.removeListener(_handleExternalSettingsChanged);
    super.dispose();
  }

  void _handleExternalSettingsChanged() {
    final service = widget.settingsService;
    if (!mounted || service == null) return;
    setState(() {
      _applyServiceValues(service);
    });
    _syncVisualProviders(service);
    if (_isDesktop) {
      unawaited(_loadDataPath());
    }
  }

  void _syncVisualProviders(SettingsService service) =>
      syncVisualSettingsToProviders(
        ref: ref,
        service: service,
        isMounted: () => mounted,
      );

  Future<void> _updateAndPersistSetting(
    VoidCallback applyState,
    Future<void>? saveFuture, {
    VoidCallback? afterState,
    VoidCallback? onSuccess,
  }) async {
    _mutationEpoch++;
    setState(applyState);
    afterState?.call();
    await _persistSetting(saveFuture, onSuccess: onSuccess);
  }

  Future<void> _persistSetting(
    Future<void>? saveFuture, {
    VoidCallback? onSuccess,
  }) async {
    if (saveFuture == null) return;
    try {
      await saveFuture;
      onSuccess?.call();
    } catch (e) {
      debugPrint('[Settings] Failed to save setting: $e');
      final service = widget.settingsService;
      if (mounted && service != null) {
        setState(() => _applyServiceValues(service));
        _syncVisualProviders(service);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('保存设置失败，请重试'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  void _updateDataPath(String path) {
    if (!mounted) return;
    _dataPathEpoch++;
    setState(() => _currentDataPath = path);
    if (_defaultDataPath.isEmpty && _isDesktop) {
      unawaited(_fillDefaultDataPathIfNeeded());
    }
  }

  Future<void> _fillDefaultDataPathIfNeeded() async {
    final service = widget.settingsService;
    try {
      final defaultPath = await SettingsService.getDefaultDataPath();
      if (!mounted ||
          widget.settingsService != service ||
          _defaultDataPath.isNotEmpty) {
        return;
      }
      setState(() => _defaultDataPath = defaultPath);
    } catch (e) {
      debugPrint('[Settings] Failed to load default data path: $e');
    }
  }

  void _applyServiceValues(SettingsService service) {
    _hotkeys = service.getHotkeys();
    _overlayOpacity = service.getOverlayOpacity();
    _overlaySize = service.getOverlaySize();
    _closeToTray = service.getCloseToTray();
    _overlayNavSpeed = service.getOverlayNavSpeed();
    _mapLineColor = service.getMapLineColor();
    _mapLineOpacity = service.getMapLineOpacity();
    _impactAreaOpacity = service.getImpactAreaOpacity();
    _markerMoveMode = service.getMarkerMoveMode();
    _grenadeCreateMode = service.getGrenadeCreateMode();
    _showMapGrenadeList = service.getShowMapGrenadeList();
    _highDensityClusterMode = service.getHighDensityClusterMode();
    _mapMarkerUseEmoji = service.getMapMarkerUseEmoji();
    _showUpperFloorOnLower = service.getShowUpperFloorOnLower();
    _joystickOpacity = service.getJoystickOpacity();
    _joystickSpeed = service.getJoystickSpeed();
  }

  void _loadSettings() {
    final service = widget.settingsService;
    if (service == null) return;
    _applyServiceValues(service);
    unawaited(_reloadSettingsFromService(service));
  }

  Future<void> _reloadSettingsFromService(SettingsService service) async {
    final epoch = _mutationEpoch;
    await service.reload();
    if (!mounted || widget.settingsService != service) {
      return;
    }
    if (epoch == _mutationEpoch) {
      setState(() {
        _applyServiceValues(service);
      });
      _syncVisualProviders(service);
    }
    if (_isDesktop) {
      await _loadDataPath();
    }
  }

  Future<void> _loadDataPath() async {
    final service = widget.settingsService;
    if (service == null) return;
    final epoch = ++_dataPathEpoch;
    try {
      final effectivePath = await service.getEffectiveDataPath();
      final defaultPath = await SettingsService.getDefaultDataPath();
      if (!mounted ||
          widget.settingsService != service ||
          epoch != _dataPathEpoch) {
        return;
      }
      setState(() {
        _currentDataPath = effectivePath;
        _defaultDataPath = defaultPath;
      });
    } catch (e) {
      debugPrint('[Settings] Failed to load data path: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: const Text('设置'),
      ),
      body: _buildSettingsContent(),
    );
  }

  Widget _buildSettingsContent() {
    if (_isDesktop && widget.settingsService == null) {
      return const Center(child: Text('设置服务未初始化'));
    }
    final themeMode = ref.watch(themeModeProvider);
    final categories = _buildCategories(themeMode);

    if (AppBreakpoints.isMobile(context)) {
      final bottomContentPadding = AppBreakpoints.withMobileBottomBarClearance(
        context,
        const EdgeInsets.all(16),
      );
      return ListView.separated(
        padding: bottomContentPadding,
        itemCount: categories.length,
        separatorBuilder: (_, __) => const SizedBox(height: 10),
        itemBuilder: (context, index) {
          final category = categories[index];
          return Card(
            color: Colors.transparent,
            child: ExpansionTile(
              initiallyExpanded: index == 0,
              leading: Icon(
                category.icon,
                color: Theme.of(context).colorScheme.primary,
              ),
              title: Text(
                category.label,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              childrenPadding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
              children: _spacedSettingsSections(category.content),
            ),
          );
        },
      );
    }

    final safeIndex = _selectedCategory.clamp(0, categories.length - 1);
    final selected = categories[safeIndex];
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          width: 224,
          padding: const EdgeInsets.all(12),
          child: CustomScrollView(
            primary: false,
            slivers: [
              SliverFillRemaining(
                hasScrollBody: false,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(10, 10, 10, 14),
                      child: Text(
                        '设置分类',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelLarge?.copyWith(
                              color: context.appTheme.mutedText,
                            ),
                      ),
                    ),
                    for (var index = 0; index < categories.length; index++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: ListTile(
                          selected: safeIndex == index,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(6),
                          ),
                          leading: Icon(categories[index].icon, size: 21),
                          title: Text(
                            categories[index].label,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () =>
                              setState(() => _selectedCategory = index),
                        ),
                      ),
                    const Spacer(),
                    Padding(
                      padding: const EdgeInsets.all(10),
                      child: Text(
                        'Grenade Helper',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(color: context.appTheme.mutedText),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        VerticalDivider(width: 1, color: context.appTheme.subtleBorder),
        Expanded(
          child: AnimatedSwitcher(
            duration: AppMotion.content,
            switchInCurve: AppMotion.enter,
            switchOutCurve: AppMotion.exit,
            transitionBuilder: (child, animation) => FadeTransition(
              opacity: animation,
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: const Offset(0.025, 0),
                  end: Offset.zero,
                ).animate(animation),
                child: child,
              ),
            ),
            child: ListView(
              key: ValueKey(safeIndex),
              padding: const EdgeInsets.all(24),
              children: [
                Text(
                  selected.label,
                  style: Theme.of(context)
                      .textTheme
                      .headlineSmall
                      ?.copyWith(fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 18),
                ..._spacedSettingsSections(selected.content),
              ],
            ),
          ),
        ),
      ],
    );
  }

  List<({String label, IconData icon, List<Widget> content})> _buildCategories(
    int themeMode,
  ) {
    return <({String label, IconData icon, List<Widget> content})>[
      (
        label: '外观与地图',
        icon: Icons.palette_outlined,
        content: [
          GeneralAppearanceSection(
            isDesktop: _isDesktop,
            themeMode: themeMode,
            closeToTray: _closeToTray,
            onThemeModeChanged: (value) async {
              _mutationEpoch++;
              ref.read(themeModeProvider.notifier).state = value;
              await _persistSetting(
                  widget.settingsService?.setThemeMode(value));
            },
            onCloseToTrayChanged: (value) => _updateAndPersistSetting(
              () => _closeToTray = value,
              widget.settingsService?.setCloseToTray(value),
            ),
          ),
          MapDisplaySection(
            isDesktop: _isDesktop,
            mapLineColor: _mapLineColor,
            mapLineOpacity: _mapLineOpacity,
            impactAreaOpacity: _impactAreaOpacity,
            mapMarkerUseEmoji: _mapMarkerUseEmoji,
            showUpperFloorOnLower: _showUpperFloorOnLower,
            onMapLineColorChanged: (colorValue) => _updateAndPersistSetting(
              () => _mapLineColor = colorValue,
              widget.settingsService?.setMapLineColor(colorValue),
              afterState: () =>
                  ref.read(mapLineColorProvider.notifier).state = colorValue,
            ),
            onMapLineOpacityChanged: (value) => _updateAndPersistSetting(
              () => _mapLineOpacity = value,
              widget.settingsService?.setMapLineOpacity(value),
              afterState: () =>
                  ref.read(mapLineOpacityProvider.notifier).state = value,
            ),
            onImpactAreaOpacityChanged: (value) => _updateAndPersistSetting(
              () => _impactAreaOpacity = value,
              widget.settingsService?.setImpactAreaOpacity(value),
              afterState: () =>
                  ref.read(impactAreaOpacityProvider.notifier).state = value,
            ),
            onMapMarkerUseEmojiChanged: (value) => _updateAndPersistSetting(
              () => _mapMarkerUseEmoji = value,
              widget.settingsService?.setMapMarkerUseEmoji(value),
              afterState: () => GrenadeTypeIcon.useLegacy = value,
              onSuccess: () =>
                  sendOverlayCommand('set_legacy_icons', {'value': value}),
            ),
            onShowUpperFloorOnLowerChanged: (value) => _updateAndPersistSetting(
              () => _showUpperFloorOnLower = value,
              widget.settingsService?.setShowUpperFloorOnLower(value),
              afterState: () => ref
                  .read(showUpperFloorOnLowerProvider.notifier)
                  .state = value,
              onSuccess: () => sendOverlayCommand(
                'set_show_upper_on_lower',
                {'value': value},
              ),
            ),
          ),
          MarkerOperationSection(
            isDesktop: _isDesktop,
            grenadeCreateMode: _grenadeCreateMode,
            showMapGrenadeList: _showMapGrenadeList,
            highDensityClusterMode: _highDensityClusterMode,
            markerMoveMode: _markerMoveMode,
            joystickOpacity: _joystickOpacity,
            joystickSpeed: _joystickSpeed,
            onGrenadeCreateModeChanged: (value) => _updateAndPersistSetting(
              () => _grenadeCreateMode = value,
              widget.settingsService?.setGrenadeCreateMode(value),
            ),
            onShowMapGrenadeListChanged: (value) => _updateAndPersistSetting(
              () => _showMapGrenadeList = value,
              widget.settingsService?.setShowMapGrenadeList(value),
            ),
            onHighDensityClusterModeChanged: (value) =>
                _updateAndPersistSetting(
              () => _highDensityClusterMode = value,
              widget.settingsService?.setHighDensityClusterMode(value),
            ),
            onMarkerMoveModeChanged: (value) => _updateAndPersistSetting(
              () => _markerMoveMode = value,
              widget.settingsService?.setMarkerMoveMode(value),
            ),
            onJoystickOpacityChanged: (value) => _updateAndPersistSetting(
              () => _joystickOpacity = value,
              widget.settingsService?.setJoystickOpacity(value),
            ),
            onJoystickSpeedChanged: (value) => _updateAndPersistSetting(
              () => _joystickSpeed = value,
              widget.settingsService?.setJoystickSpeed(value),
            ),
          ),
        ],
      ),
      if (_isDesktop)
        (
          label: '快捷键与悬浮窗',
          icon: Icons.keyboard_alt_outlined,
          content: [
            DesktopHotkeySection(
              hotkeys: _hotkeys,
              onEditHotkey: _showHotkeyEditor,
              onResetHotkeys: _resetHotkeysToDefault,
            ),
            DesktopOverlaySection(
              overlayOpacity: _overlayOpacity,
              overlaySize: _overlaySize,
              overlayNavSpeed: _overlayNavSpeed,
              onOverlayOpacityChanged: (value) => _updateAndPersistSetting(
                () => _overlayOpacity = value,
                widget.settingsService?.setOverlayOpacity(value),
                onSuccess: () =>
                    sendOverlayCommand('update_opacity', {'opacity': value}),
              ),
              onOverlaySizeChanged: (newSize) => _updateAndPersistSetting(
                () => _overlaySize = newSize,
                widget.settingsService?.setOverlaySize(newSize),
                onSuccess: () =>
                    sendOverlayCommand('update_size', {'sizeIndex': newSize}),
              ),
              onOverlayNavSpeedChanged: (speedLevel) =>
                  _updateAndPersistSetting(
                () => _overlayNavSpeed = speedLevel,
                widget.settingsService?.setOverlayNavSpeed(speedLevel),
                onSuccess: () => sendOverlayCommand(
                  'update_nav_speed',
                  {'speed': speedLevel},
                ),
              ),
            ),
          ],
        ),
      (
        label: '数据管理',
        icon: Icons.storage_outlined,
        content: [
          if (_isDesktop)
            DesktopDataStorageSection(
              currentDataPath: _currentDataPath,
              defaultDataPath: _defaultDataPath,
              onResetToDefaultPath: () =>
                  SettingsDataActions.resetToDefaultPath(
                context: context,
                settingsService: widget.settingsService!,
                currentDataPath: _currentDataPath,
                defaultDataPath: _defaultDataPath,
                onPathUpdated: _updateDataPath,
                ref: ref,
              ),
              onChangeDataDirectory: () =>
                  SettingsDataActions.changeDataDirectory(
                context: context,
                settingsService: widget.settingsService!,
                currentDataPath: _currentDataPath,
                onPathUpdated: _updateDataPath,
                ref: ref,
              ),
            ),
          DataManagementSection(
            onInitializeBuiltinAreaMetadata: () =>
                SettingsDataActions.initializeBuiltinAreaMetadataForAllMaps(
              context: context,
              ref: ref,
            ),
            onDeleteMapGrenades: () =>
                SettingsDataActions.showDeleteMapGrenadesDialog(
              context: context,
              ref: ref,
            ),
            onDeleteCustomMaps: () =>
                SettingsDataActions.showDeleteCustomMapsDialog(
              context: context,
              ref: ref,
            ),
            onBatchSelectDelete: () => SettingsDataActions.runGuarded(
              context,
              () => Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => const GrenadeSelectDeleteScreen(),
                ),
              ),
            ),
            onCleanupOrphanMediaFiles: () =>
                SettingsDataActions.scanAndCleanupOrphanMediaFiles(
              context: context,
              ref: ref,
            ),
          ),
        ],
      ),
      if (kDebugMode)
        (
          label: '调试',
          icon: Icons.bug_report_outlined,
          content: const [LanSyncDebugSection()],
        ),
    ];
  }

  List<Widget> _spacedSettingsSections(List<Widget> sections) {
    final result = <Widget>[];
    for (var index = 0; index < sections.length; index++) {
      if (index > 0) result.add(const SizedBox(height: 14));
      result.add(sections[index]);
    }
    return result;
  }

  Future<void> _resetHotkeysToDefault() {
    return _hotkeyDialogLock.run(context, () async {
      final closeGuard = DialogCloseGuard();
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('恢复默认快捷键？'),
          content: const Text('这将重置所有快捷键为默认配置，确定继续吗？'),
          actions: [
            TextButton(
              onPressed: () => closeGuard.pop(ctx, false),
              child: const Text('取消'),
            ),
            ElevatedButton(
              onPressed: () => closeGuard.pop(ctx, true),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.orange,
                foregroundColor: Colors.black,
              ),
              child: const Text('确定'),
            ),
          ],
        ),
      );

      if (confirmed == true && widget.settingsService != null) {
        try {
          _mutationEpoch++;
          await widget.settingsService!.resetHotkeys();
          final hotkeys = widget.settingsService!.getHotkeys();
          if (mounted) {
            setState(() {
              _hotkeys = hotkeys;
            });
          } else {
            _hotkeys = hotkeys;
          }
          await widget.onHotkeysReset?.call();
          _notifyOverlayReloadHotkeys(_hotkeys);
          debugPrint('[Settings] Hotkeys reset, notified overlay to reload');

          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('快捷键已恢复默认')),
            );
          }
        } catch (e) {
          debugPrint('[Settings] Failed to reset hotkeys: $e');
          if (mounted) {
            final hotkeys = widget.settingsService!.getHotkeys();
            setState(() => _hotkeys = hotkeys);
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('重置快捷键失败，请重试'),
                backgroundColor: Colors.red,
              ),
            );
          }
        }
      }
    });
  }

  Future<void> _showHotkeyEditor(HotkeyAction action, String label) {
    return _hotkeyDialogLock.run(context, () async {
      final pauseToken = globalHotkeyService?.acquireRecordingPause();
      try {
        await showDialog<void>(
          context: context,
          builder: (_) => HotkeyEditorDialog(
            action: action,
            label: label,
            currentConfig: _hotkeys[action],
            onSave: (newConfig) async {
              final conflictAction =
                  findConflictingHotkeyAction(_hotkeys, action, newConfig);
              if (conflictAction != null) {
                final conflictLabel = _hotkeyLabel(conflictAction);
                final conflictConfig = _hotkeys[conflictAction];
                final display = conflictConfig?.toDisplayString() ?? '';
                return display.isNotEmpty
                    ? '与“$conflictLabel”（$display）冲突，请更换按键'
                    : '与“$conflictLabel”冲突，请更换按键';
              }

              try {
                _mutationEpoch++;
                await widget.settingsService!.saveHotkey(action, newConfig);
                final hotkeys = widget.settingsService!.getHotkeys();

                if (mounted) {
                  setState(() => _hotkeys = hotkeys);
                } else {
                  _hotkeys = hotkeys;
                }

                if (widget.onHotkeyChanged != null) {
                  await widget.onHotkeyChanged!(action, newConfig);
                }

                _notifyOverlayReloadHotkeys(hotkeys);
                debugPrint(
                    '[Settings] Hotkey changed, notified overlay to reload');
                return null;
              } on HotkeyConflictException catch (e) {
                return '与“${_hotkeyLabel(e.conflictingAction)}”冲突，请更换按键';
              } catch (e) {
                debugPrint('[Settings] Failed to save hotkey: $e');
                return '保存失败，请重试';
              }
            },
          ),
        );
      } finally {
        globalHotkeyService?.releaseRecordingPause(pauseToken);
      }
    });
  }

  void _notifyOverlayReloadHotkeys(Map<HotkeyAction, HotkeyConfig> hotkeys) {
    sendOverlayCommand(
      'reload_hotkeys',
      {'hotkeys': encodeHotkeyBindings(hotkeys)},
    );
  }

  String _hotkeyLabel(HotkeyAction action) =>
      DesktopHotkeySection.labelForAction(action);
}
