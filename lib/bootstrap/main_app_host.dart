import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../providers.dart';
import '../screens/app_shell.dart';
import '../screens/settings/settings_data_dialogs.dart' show DialogCloseGuard;
import '../services/media_handle_service.dart';
import '../services/settings_service.dart';
import '../services/update_service.dart';
import '../theme/app_design_system.dart';
import '../widgets/grenade_type_icon.dart';
import 'app_globals.dart';

// 解析更新弹窗官方下载地址（优先使用合法的 http/https 更新链接）
String resolveUpdateDownloadUrl(String downloadUrl, String platform) {
  final trimmed = downloadUrl.trim();
  if (trimmed.isNotEmpty) {
    final uri = Uri.tryParse(trimmed);
    if (uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty) {
      return trimmed;
    }
  }
  return DownloadLinks.getOfficialUrl(platform);
}

// 主窗口根组件
class MainApp extends ConsumerStatefulWidget {
  const MainApp({super.key});

  @override
  ConsumerState<MainApp> createState() => _MainAppState();
}

class _MainAppState extends ConsumerState<MainApp> {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  SettingsService? _boundSettingsService;

  @override
  void initState() {
    super.initState();
    _boundSettingsService = globalSettingsService;
    _boundSettingsService?.addListener(_onGlobalSettingsChanged);
    _initDesktopServices();
    // 延迟启动检查链以确保 MaterialApp 已完成挂载且更新与赞助弹窗串行不重叠
    Future.delayed(const Duration(seconds: 1), () async {
      if (!mounted) return;
      final hasUpdate = await _checkForUpdates();
      if (!hasUpdate && mounted) {
        await _checkDonationReminder();
      }
    });
    // 延后到首帧后读取全局设置以避开 build 生命周期修改 provider
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _loadGlobalSettings();
      }
    });
  }

  void _onGlobalSettingsChanged() {
    _syncGlobalVisualSettings();
  }

  void _syncGlobalVisualSettings() {
    final service = _boundSettingsService ?? globalSettingsService;
    if (!mounted || service == null) return;
    GrenadeTypeIcon.useLegacy = service.getMapMarkerUseEmoji();

    void applyProviders() {
      if (!mounted) return;
      final nextTheme = service.getThemeMode();
      if (ref.read(themeModeProvider) != nextTheme) {
        ref.read(themeModeProvider.notifier).state = nextTheme;
      }
      final nextLineColor = service.getMapLineColor();
      if (ref.read(mapLineColorProvider) != nextLineColor) {
        ref.read(mapLineColorProvider.notifier).state = nextLineColor;
      }
      final nextLineOpacity = service.getMapLineOpacity();
      if (ref.read(mapLineOpacityProvider) != nextLineOpacity) {
        ref.read(mapLineOpacityProvider.notifier).state = nextLineOpacity;
      }
      final nextImpactOpacity = service.getImpactAreaOpacity();
      if (ref.read(impactAreaOpacityProvider) != nextImpactOpacity) {
        ref.read(impactAreaOpacityProvider.notifier).state = nextImpactOpacity;
      }
    }

    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => applyProviders());
    } else {
      applyProviders();
    }
  }

  Future<void> _checkDonationReminder() async {
    final settings = _boundSettingsService ?? globalSettingsService;
    if (settings == null) return;

    final launchCount = await settings.incrementLaunchCount();
    if (!mounted || _navigatorKey.currentContext == null) return;
    if (launchCount >= 10 && !settings.isDonationDialogShown()) {
      _showDonationDialog();
      await settings.setDonationDialogShown();
    }
  }

  void _showDonationDialog() {
    final navContext = _navigatorKey.currentContext;
    if (navContext == null) return;

    final closeGuard = DialogCloseGuard();
    showDialog(
      context: navContext,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Row(
          children: [
            Icon(Icons.favorite, color: Colors.pink[400]),
            const SizedBox(width: 8),
            const Flexible(child: Text('支持我们')),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              '感谢你使用 Grenade Helper！',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            Text(
              '如果这个应用对你有帮助，欢迎在爱发电支持我们的开发工作，你的支持是我们持续更新的动力！',
              style: TextStyle(
                fontSize: 14,
                color: Theme.of(context)
                    .colorScheme
                    .onSurface
                    .withValues(alpha: 0.8),
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    Colors.purple.withValues(alpha: 0.1),
                    Colors.pink.withValues(alpha: 0.1),
                  ],
                ),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.volunteer_activism,
                      color: Colors.pink[400], size: 24),
                  const SizedBox(width: 8),
                  const Flexible(
                    child: Text(
                      '爱发电 · 支持作者',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => closeGuard.pop(context),
            child: const Text('下次再说'),
          ),
          ElevatedButton.icon(
            onPressed: () {
              if (!closeGuard.pop(context)) return;
              _launchUrl('https://afdian.com/a/Invis1ble');
            },
            icon: const Icon(Icons.favorite, size: 18),
            label: const Text('前往支持'),
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.pink[400],
              foregroundColor: Colors.white,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _loadGlobalSettings() async {
    _syncGlobalVisualSettings();
  }

  Future<void> _initDesktopServices() async {
    if (!SettingsService.isDesktop) return;

    globalWindowService?.onShowOverlay = _showOverlay;
    globalWindowService?.onHideOverlay = _hideOverlay;
    globalWindowService?.onExitApp = _onExitApp;
    await globalWindowService?.init();
    if (!mounted) return;

    globalHotkeyService?.registerHandler(
      HotkeyAction.toggleOverlay,
      _toggleOverlay,
    );
    await globalHotkeyService?.init();
  }

  Future<void> _toggleOverlay() async {
    await globalWindowService?.toggleOverlay();
  }

  Future<void> _showOverlay() async {
    final server = globalOverlayServer;
    if (server == null) {
      throw StateError('Overlay IPC server is unavailable');
    }
    await server.ensureRunning();
    if (globalWindowService?.isOverlayVisible != true) {
      server.hideOverlay();
      return;
    }
    if (!server.isConnected) {
      throw StateError('Overlay process is not connected');
    }
    if (!server.trySendCommand('show_overlay')) {
      throw StateError('Failed to send show_overlay command');
    }
  }

  void _hideOverlay() {
    globalOverlayServer?.hideOverlay();
  }

  Future<void> _onExitApp() async {
    MediaHandleService.externalReleaser = null;
    await globalOverlayServer?.dispose();
    globalOverlayServer = null;
    await globalHotkeyService?.dispose();
  }

  @override
  void dispose() {
    _boundSettingsService?.removeListener(_onGlobalSettingsChanged);
    _boundSettingsService = null;
    _hideOverlay();
    globalHotkeyService?.dispose();
    globalWindowService?.dispose();
    super.dispose();
  }

  Future<bool> _checkForUpdates() async {
    final updateService = UpdateService();
    final updateInfo = await updateService.checkForUpdate();
    if (updateInfo != null && mounted && _navigatorKey.currentContext != null) {
      _showUpdateDialog(updateInfo, updateService.currentPlatform);
      return true;
    }
    return false;
  }

  void _showUpdateDialog(UpdateInfo updateInfo, String platform) {
    final navContext = _navigatorKey.currentContext;
    if (navContext == null) return;

    final closeGuard = DialogCloseGuard();
    showDialog(
      context: navContext,
      barrierDismissible: !updateInfo.forceUpdate,
      builder: (context) => PopScope(
        canPop: !updateInfo.forceUpdate,
        child: AlertDialog(
          scrollable: true,
          title: Row(
            children: [
              Icon(Icons.system_update,
                  color: Theme.of(context).colorScheme.primary),
              const SizedBox(width: 8),
              const Flexible(child: Text('发现新版本')),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '新版本: ${updateInfo.versionName}',
                style:
                    const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
              ),
              const SizedBox(height: 12),
              const Text('更新内容:',
                  style: TextStyle(fontWeight: FontWeight.w500)),
              const SizedBox(height: 4),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.black26,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  updateInfo.content.isEmpty ? '优化和修复' : updateInfo.content,
                  style: const TextStyle(fontSize: 13),
                ),
              ),
              const SizedBox(height: 16),
              const Text('请选择下载方式:',
                  style: TextStyle(fontSize: 13, color: Colors.grey)),
            ],
          ),
          actions: [
            if (!updateInfo.forceUpdate)
              TextButton(
                onPressed: () => closeGuard.pop(context),
                child: const Text('稍后提醒'),
              ),
            PopupMenuButton<String>(
              onSelected: _launchUrl,
              itemBuilder: (context) => DownloadLinks.panLinks.entries
                  .map((e) => PopupMenuItem(
                        value: e.value,
                        child: Text(e.key),
                      ))
                  .toList(),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: Colors.grey[800],
                  borderRadius: BorderRadius.circular(4),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.cloud_download, size: 18),
                    SizedBox(width: 4),
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('网盘下载'),
                      ),
                    ),
                    Icon(Icons.arrow_drop_down, size: 18),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 4),
            ElevatedButton.icon(
              onPressed: () {
                _launchUrl(
                  resolveUpdateDownloadUrl(updateInfo.downloadUrl, platform),
                );
              },
              icon: const Icon(Icons.download, size: 18),
              label: const Text('官方下载'),
              style: ElevatedButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.primary,
                foregroundColor: Colors.white,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _launchUrl(String url) async {
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(themeModeProvider);

    return ExcludeSemantics(
      excluding: !kIsWeb && Platform.isWindows,
      child: MaterialApp(
        navigatorKey: _navigatorKey,
        title: 'Grenade Helper',
        debugShowCheckedModeBanner: false,
        themeMode: intToThemeMode(themeMode),
        darkTheme: AppTheme.dark(),
        theme: AppTheme.light(),
        home: AppShell(
          settingsService: globalSettingsService,
          onHotkeyChanged: (action, config) async {
            await globalHotkeyService?.updateHotkey(action, config);
          },
          onHotkeysReset: () async {
            await globalHotkeyService?.reloadFromSettings();
          },
        ),
      ),
    );
  }
}
