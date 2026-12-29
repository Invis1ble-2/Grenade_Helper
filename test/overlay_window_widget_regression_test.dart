import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/bootstrap/overlay_process_bootstrap.dart'
    show
        DisplayMonitorInfo,
        OverlayVisibilityCoordinator,
        OverlayWindowApp,
        OverlayWindowAppState,
        bindOverlayClientWhenMounted,
        debugDisplayMonitorsOverride,
        handleOverlayCommandForTesting;
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/overlay_snapshot.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/grenade_detail/video_player_widget.dart';
import 'package:grenade_helper/screens/grenade_preview_screen.dart';
import 'package:grenade_helper/screens/import_preview/import_preview_items.dart';
import 'package:grenade_helper/screens/import_preview_screen.dart';
import 'package:grenade_helper/screens/overlay/overlay_footer.dart';
import 'package:grenade_helper/screens/overlay/overlay_hotkey_helper.dart';
import 'package:grenade_helper/screens/overlay/overlay_media_preview.dart';
import 'package:grenade_helper/screens/overlay/overlay_title_bar.dart';
import 'package:grenade_helper/screens/overlay/overlay_window_shared.dart';
import 'package:grenade_helper/screens/overlay_window.dart';
import 'package:grenade_helper/services/data_service.dart';
import 'package:grenade_helper/services/grenade_cluster_service.dart';
import 'package:grenade_helper/services/media_handle_service.dart';
import 'package:grenade_helper/services/overlay_ipc_client.dart';
import 'package:grenade_helper/services/overlay_ipc_server.dart';
import 'package:grenade_helper/services/overlay_state_service.dart';
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/window_service.dart';
import 'package:grenade_helper/widgets/grenade_type_icon.dart';
import 'package:grenade_helper/widgets/instant_hide_desktop_video_controls.dart';
import 'package:grenade_helper/widgets/map_icon.dart';
import 'package:grenade_helper/widgets/path_image_provider.dart';
import 'package:grenade_helper/widgets/radar/radar_point_layer.dart';
import 'package:grenade_helper/widgets/radar_mini_map.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tray_manager/tray_manager.dart' show MenuItem;
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

Future<void> _initIsarCoreForWidgetTest() async {
  final libraries = <Abi, String>{};
  final packageConfigFile =
      File(p.join(Directory.current.path, '.dart_tool', 'package_config.json'));
  if (await packageConfigFile.exists()) {
    final decoded = jsonDecode(await packageConfigFile.readAsString());
    if (decoded is Map && decoded['packages'] is List) {
      for (final pkg in decoded['packages'] as List) {
        if (pkg is Map && pkg['name'] == 'isar_community_flutter_libs') {
          final rootUri = pkg['rootUri'] as String?;
          if (rootUri != null && rootUri.isNotEmpty) {
            final rootPath = Uri.parse(rootUri).toFilePath();
            final winDll = File(p.join(rootPath, 'windows', 'libisar.dll'));
            if (await winDll.exists()) {
              libraries[Abi.windowsX64] = winDll.path;
            }
          }
          break;
        }
      }
    }
  }
  await Isar.initializeIsarCore(libraries: libraries);
}

Future<Isar> _openWidgetTestIsar(Directory dir, String name) {
  return Isar.open(
    [
      GameMapSchema,
      MapLayerSchema,
      GrenadeSchema,
      GrenadeStepSchema,
      StepMediaSchema,
      ImportHistorySchema,
      ImpactGroupSchema,
      FavoriteFolderSchema,
      TagSchema,
      GrenadeTagSchema,
      MapAreaSchema,
    ],
    directory: dir.path,
    name: name,
  );
}

Map<HotkeyAction, HotkeyConfig> _createTestHotkeys({
  LogicalKeyboardKey decreaseSpeedKey = LogicalKeyboardKey.minus,
  LogicalKeyboardKey increaseSpeedKey = LogicalKeyboardKey.equal,
  LogicalKeyboardKey fullscreenKey = LogicalKeyboardKey.enter,
}) {
  return {
    HotkeyAction.toggleOverlay: HotkeyConfig(
      key: LogicalKeyboardKey.keyG,
      modifiers: {LogicalKeyboardKey.alt},
    ),
    HotkeyAction.navigateUp:
        const HotkeyConfig(key: LogicalKeyboardKey.arrowUp),
    HotkeyAction.navigateDown:
        const HotkeyConfig(key: LogicalKeyboardKey.arrowDown),
    HotkeyAction.navigateLeft:
        const HotkeyConfig(key: LogicalKeyboardKey.arrowLeft),
    HotkeyAction.navigateRight:
        const HotkeyConfig(key: LogicalKeyboardKey.arrowRight),
    HotkeyAction.prevGrenade:
        const HotkeyConfig(key: LogicalKeyboardKey.pageUp),
    HotkeyAction.nextGrenade:
        const HotkeyConfig(key: LogicalKeyboardKey.pageDown),
    HotkeyAction.prevStep:
        const HotkeyConfig(key: LogicalKeyboardKey.bracketLeft),
    HotkeyAction.nextStep:
        const HotkeyConfig(key: LogicalKeyboardKey.bracketRight),
    HotkeyAction.toggleSmoke:
        const HotkeyConfig(key: LogicalKeyboardKey.digit7),
    HotkeyAction.toggleFlash:
        const HotkeyConfig(key: LogicalKeyboardKey.digit8),
    HotkeyAction.toggleMolotov:
        const HotkeyConfig(key: LogicalKeyboardKey.digit9),
    HotkeyAction.toggleHE: const HotkeyConfig(key: LogicalKeyboardKey.digit0),
    HotkeyAction.toggleWallbang: HotkeyConfig(
      key: LogicalKeyboardKey.digit0,
      modifiers: {LogicalKeyboardKey.alt},
    ),
    HotkeyAction.hideOverlay:
        const HotkeyConfig(key: LogicalKeyboardKey.escape),
    HotkeyAction.togglePlayPause: HotkeyConfig(
      key: LogicalKeyboardKey.keyP,
      modifiers: {LogicalKeyboardKey.alt},
    ),
    HotkeyAction.toggleMediaFullscreenPreview: HotkeyConfig(
      key: fullscreenKey,
      modifiers: fullscreenKey == LogicalKeyboardKey.enter
          ? {LogicalKeyboardKey.alt}
          : const {},
    ),
    HotkeyAction.increaseNavSpeed: HotkeyConfig(key: increaseSpeedKey),
    HotkeyAction.decreaseNavSpeed: HotkeyConfig(key: decreaseSpeedKey),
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

Widget _wrapOverlayApp({
  Key? overlayKey,
  required OverlayStateService overlayState,
  required Map<HotkeyAction, HotkeyConfig> hotkeys,
  bool isVisible = true,
}) {
  return MaterialApp(
    home: SizedBox(
      width: 900,
      height: 800,
      child: OverlayWindow(
        key: overlayKey,
        initialHotkeys: hotkeys,
        overlayState: overlayState,
        isVisible: isVisible,
        onClose: () async {},
        onMinimize: () async {},
        onStartDrag: () {},
      ),
    ),
  );
}

void main() {
  setUp(() {
    GrenadeTypeIcon.useLegacy = true;
  });

  tearDown(() {
    GrenadeTypeIcon.useLegacy = false;
  });

  testWidgets('OverlayWindow 在不可见态下返回禁用的 TickerMode 并停止渲染内部界面', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = OverlayStateService();
    addTearDown(state.dispose);
    final hotkeys = _createTestHotkeys();

    await tester.pumpWidget(
      _wrapOverlayApp(
        overlayState: state,
        hotkeys: hotkeys,
        isVisible: false,
      ),
    );
    await tester.pump();

    final tickerFinder = find.descendant(
      of: find.byType(OverlayWindow),
      matching: find.byType(TickerMode),
    );
    expect(tickerFinder, findsOneWidget);
    final tickerMode = tester.widget<TickerMode>(tickerFinder);
    expect(tickerMode.enabled, isFalse);
    expect(
      find.descendant(
        of: tickerFinder,
        matching: find.byType(SizedBox),
      ),
      findsOneWidget,
    );
    expect(find.text('请先进入地图'), findsNothing);
    expect(find.text('未选择地图'), findsNothing);

    await tester.pumpWidget(
      _wrapOverlayApp(
        overlayState: state,
        hotkeys: hotkeys,
        isVisible: true,
      ),
    );
    await tester.pump();

    expect(find.text('未选择地图'), findsOneWidget);
    expect(find.text('请先进入地图'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('OverlayWindow 正确渲染无地图与无道具空状态', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = OverlayStateService();
    addTearDown(state.dispose);

    await tester.pumpWidget(
      _wrapOverlayApp(
        overlayState: state,
        hotkeys: _createTestHotkeys(),
      ),
    );
    await tester.pump();

    expect(find.text('未选择地图'), findsOneWidget);
    expect(find.text('请先进入地图'), findsOneWidget);
    expect(find.text('在主界面选择一张地图后\n悬浮窗将显示该地图的道具'), findsOneWidget);

    state.applyMapSnapshot(
      const OverlayMapSnapshot(
        mapId: 1,
        mapName: 'Mirage',
        layerId: 10,
        layerAssetPath: '',
        grenades: [],
      ),
    );
    await tester.pump();

    expect(find.text('Mirage'), findsOneWidget);
    expect(find.text('该地图暂无道具'), findsOneWidget);
    expect(find.text('请先在地图上添加道具点位'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('OverlayWindow 点击类型筛选图标可切换过滤并同步空状态切换', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = OverlayStateService();
    addTearDown(state.dispose);

    state.applyMapSnapshot(
      const OverlayMapSnapshot(
        mapId: 2,
        mapName: 'Inferno',
        layerId: 20,
        layerAssetPath: '',
        grenades: [
          OverlayGrenadeItem(
            id: 101,
            title: '香蕉道瞬爆闪',
            type: GrenadeType.flash,
            xRatio: 0.35,
            yRatio: 0.45,
            steps: [
              OverlayStepItem(
                stepIndex: 0,
                title: '准备站位',
                description: '贴紧木桶左键投掷',
                medias: [],
              ),
            ],
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      _wrapOverlayApp(
        overlayState: state,
        hotkeys: _createTestHotkeys(),
      ),
    );
    await tester.pump();

    expect(find.byType(GrenadeTypeIcon), findsNWidgets(5));
    expect(find.text('Inferno'), findsOneWidget);
    expect(find.text('香蕉道瞬爆闪'), findsOneWidget);
    expect(find.text('贴紧木桶左键投掷'), findsOneWidget);
    expect(find.text('道具 1/1'), findsOneWidget);
    expect(find.text('准备站位 1/1'), findsOneWidget);

    final smokeFilterFinder = find.byWidgetPredicate(
      (widget) => widget is GrenadeTypeIcon && widget.type == GrenadeType.smoke,
    );
    final flashFilterFinder = find.byWidgetPredicate(
      (widget) => widget is GrenadeTypeIcon && widget.type == GrenadeType.flash,
    );
    expect(smokeFilterFinder, findsOneWidget);
    expect(flashFilterFinder, findsOneWidget);

    await tester.tap(smokeFilterFinder);
    await tester.pump();
    expect(state.activeFilters.contains(GrenadeType.smoke), isFalse);
    expect(find.text('贴紧木桶左键投掷'), findsOneWidget);

    await tester.tap(smokeFilterFinder);
    await tester.pump();
    expect(state.activeFilters.contains(GrenadeType.smoke), isTrue);

    await tester.tap(flashFilterFinder);
    await tester.pump();

    expect(state.activeFilters.contains(GrenadeType.flash), isFalse);
    expect(find.text('该地图暂无道具'), findsOneWidget);
    expect(find.text('贴紧木桶左键投掷'), findsNothing);

    await tester.tap(flashFilterFinder);
    await tester.pump();

    expect(state.activeFilters.contains(GrenadeType.flash), isTrue);
    expect(find.text('该地图暂无道具'), findsNothing);
    expect(find.text('道具 1/1'), findsOneWidget);
    expect(find.text('贴紧木桶左键投掷'), findsOneWidget);
    expect(find.text('使用方向键移动准星'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('OverlayWindowState 暴露完整公开契约且 reloadHotkeys 立即更新显示',
      (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final overlayKey = GlobalKey<OverlayWindowState>();
    final state = OverlayStateService();
    addTearDown(state.dispose);

    await tester.pumpWidget(
      _wrapOverlayApp(
        overlayKey: overlayKey,
        overlayState: state,
        hotkeys: _createTestHotkeys(),
      ),
    );
    await tester.pump();

    final overlayWindowState = overlayKey.currentState!;
    expect(overlayWindowState.persistedWindowPosition, isNull);
    expect(overlayWindowState.blocksDirectionalNavigation, isFalse);
    expect(find.text('速度:3/5 (-/=)'), findsOneWidget);
    expect(find.textContaining('Alt + Enter 全屏'), findsOneWidget);

    overlayWindowState.reloadHotkeys(
      _createTestHotkeys(
        decreaseSpeedKey: LogicalKeyboardKey.f9,
        increaseSpeedKey: LogicalKeyboardKey.f10,
        fullscreenKey: LogicalKeyboardKey.f11,
      ),
    );
    await tester.pump();

    expect(find.text('速度:3/5 (F9/F10)'), findsOneWidget);
    expect(find.textContaining('F11 全屏'), findsOneWidget);

    overlayWindowState.scrollContent(100);
    await overlayWindowState.pauseActiveVideoPlayback();
    await overlayWindowState.exitFullscreenPreviewIfNeeded();
    await overlayWindowState.toggleMediaFullscreenPreview();
    expect(overlayWindowState.blocksDirectionalNavigation, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('GrenadePreviewScreen 渲染标题、状态标签与媒体占位保持一致', (tester) async {
    final previewItem = GrenadePreviewItem(
      uniqueId: 'g-1',
      title: 'A1过点烟',
      type: GrenadeType.smoke,
      mapName: 'Mirage',
      layerName: '默认图层',
      author: '测试作者',
      status: ImportStatus.newItem,
      updatedAt: DateTime(2026, 11, 24),
      rawData: const {
        'steps': [
          {
            'title': '站位说明',
            'description': '瞄准天线顶端',
            'medias': [
              {'path': 'demo.mp4', 'type': MediaType.video},
            ],
          },
        ],
      },
    );

    await tester.pumpWidget(
      MaterialApp(
        home: GrenadePreviewScreen(
          grenade: previewItem,
          memoryImages: const {
            'demo.mp4': [1, 2, 3],
          },
        ),
      ),
    );
    await tester.pump();

    expect(find.text('A1过点烟'), findsOneWidget);
    expect(find.text('新增'), findsOneWidget);
    expect(find.text('烟雾弹'), findsOneWidget);
    expect(find.text('Mirage - 默认图层'), findsOneWidget);
    expect(find.text('站位说明'), findsOneWidget);
    expect(find.text('瞄准天线顶端'), findsOneWidget);
    expect(find.text('视频预览（导入后可播放）'), findsOneWidget);
    expect(find.text('作者: 测试作者'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('buildOverlayHotkeySummaryText 包含 toggleWallbang 过滤热键', () {
    final defaultHotkeys = _createTestHotkeys();
    final withFilters = buildOverlayHotkeySummaryText(
      defaultHotkeys,
      includeFilterKeys: true,
    );
    expect(withFilters, contains('Alt + 0'));
    expect(withFilters, contains('7/8/9/0/Alt + 0 过滤'));

    final withoutFilters = buildOverlayHotkeySummaryText(
      defaultHotkeys,
      includeFilterKeys: false,
    );
    expect(withoutFilters, isNot(contains('Alt + 0')));
    expect(withoutFilters, isNot(contains('过滤')));

    final customHotkeys = {
      ...defaultHotkeys,
      HotkeyAction.toggleWallbang: HotkeyConfig(
        key: LogicalKeyboardKey.keyW,
        modifiers: {LogicalKeyboardKey.control, LogicalKeyboardKey.shift},
      ),
    };
    expect(
      buildOverlayHotkeySummaryText(customHotkeys, includeFilterKeys: true),
      contains('Ctrl + Shift + W 过滤'),
    );
  });

  testWidgets('GrenadePreviewScreen 懒加载包内视频步骤显示视频预览占位而非无法加载媒体', (tester) async {
    final lazyPackageItem = GrenadePreviewItem(
      uniqueId: 'g-lazy-vid',
      title: 'B点瞬爆闪',
      type: GrenadeType.flash,
      mapName: 'Inferno',
      layerName: 'Default',
      author: '测试',
      status: ImportStatus.newItem,
      updatedAt: DateTime(2026, 11, 24),
      rawData: const {
        'steps': [
          {
            'title': '视频演示',
            'description': '按住右键',
            'medias': [
              {'path': 'clip.mp4', 'type': MediaType.video},
            ],
          },
        ],
      },
    );

    await tester.pumpWidget(
      MaterialApp(
        home: GrenadePreviewScreen(
          grenade: lazyPackageItem,
          memoryImages: const {},
          packageFilePath: 'demo.cs2pkg',
          packageFileHashes: const {'clip.mp4': 'hash-123'},
          packageFileSizes: const {'clip.mp4': 2048},
        ),
      ),
    );
    await tester.pump();

    expect(find.text('视频预览（导入后可播放）'), findsOneWidget);
    expect(find.text('无法加载媒体'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('GrenadePreviewScreen 归一化带目录前缀视频路径并在显式空媒体包显示无法加载媒体',
      (tester) async {
    GrenadePreviewItem buildItem(String videoPath) => GrenadePreviewItem(
          uniqueId: 'g-prefixed-vid',
          title: '中路视频',
          type: GrenadeType.smoke,
          mapName: 'Mirage',
          layerName: 'Default',
          author: '测试',
          status: ImportStatus.newItem,
          updatedAt: DateTime(2026, 11, 24),
          rawData: {
            'steps': [
              {
                'title': '视频演示',
                'description': '跳投',
                'medias': [
                  {'path': videoPath, 'type': MediaType.video},
                ],
              },
            ],
          },
        );

    for (final rawPath in ['media/demo.mp4', r'media\demo.mp4']) {
      await tester.pumpWidget(
        MaterialApp(
          home: GrenadePreviewScreen(
            grenade: buildItem(rawPath),
            memoryImages: const {},
            packageFilePath: 'demo.cs2pkg',
            packageFileHashes: const {'demo.mp4': 'hash-demo'},
            packageFileSizes: const {'demo.mp4': 4096},
          ),
        ),
      );
      await tester.pump();
      expect(find.text('视频预览（导入后可播放）'), findsOneWidget);
      expect(find.text('无法加载媒体'), findsNothing);
    }

    await tester.pumpWidget(
      MaterialApp(
        home: GrenadePreviewScreen(
          grenade: buildItem('media/demo.mp4'),
          memoryImages: const {},
          packageFilePath: 'demo.cs2pkg',
          packageFileHashes: const {},
          packageFileSizes: const {},
        ),
      ),
    );
    await tester.pump();
    expect(find.text('无法加载媒体'), findsOneWidget);
    expect(find.text('视频预览（导入后可播放）'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ImportPreviewScreen 点击包内不存在的类型筛选芯片后仍保留筛选栏并可切回全部',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    late Directory tempDir;
    late Isar isar;
    late String pkgPath;

    await tester.runAsync(() async {
      await _initIsarCoreForWidgetTest();
      tempDir = await Directory.systemTemp.createTemp('gh_import_filter_');
      isar = await _openWidgetTestIsar(tempDir, 'import_filter_test');
      pkgPath = p.join(tempDir.path, 'smoke_only.cs2pkg');
      final payload = jsonEncode({
        'schemaVersion': 7,
        'grenades': [
          {
            'uniqueId': 'smoke-only-1',
            'mapName': 'Mirage',
            'layerName': 'Default',
            'title': '中路拱门烟',
            'type': GrenadeType.smoke,
            'team': TeamType.t,
            'x': 0.3,
            'y': 0.4,
            'steps': <Map<String, dynamic>>[],
          },
        ],
      });
      final encoder = ZipFileEncoder();
      encoder.create(pkgPath);
      encoder.addArchiveFile(ArchiveFile.string('data.json', payload));
      await encoder.close();
    });

    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: ImportPreviewScreen(filePath: pkgPath),
          ),
        ),
      );
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.text('中路拱门烟').evaluate().isNotEmpty) break;
      }

      expect(find.byType(ImportPreviewTypeFilterBar), findsOneWidget);
      expect(find.text('中路拱门烟'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilterChip, '穿点'));
      await tester.pump();

      expect(find.text('中路拱门烟'), findsNothing);
      expect(find.text('无匹配的道具'), findsOneWidget);
      expect(find.byType(ImportPreviewTypeFilterBar), findsOneWidget);
      expect(find.text('全部'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilterChip, '全部'));
      await tester.pump();

      expect(find.text('中路拱门烟'), findsOneWidget);
      expect(find.text('无匹配的道具'), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
    }
  });

  testWidgets('OverlayWindow 全屏预览延迟尺寸变更并于失配或切空地图时自动退出且解锁', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const channel = MethodChannel('window_manager');
    final methodCalls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      methodCalls.add(call);
      if (call.method == 'getBounds') {
        return <String, dynamic>{
          'x': 120.0,
          'y': 80.0,
          'width': 550.0,
          'height': 850.0,
        };
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final overlayKey = GlobalKey<OverlayWindowState>();
    final state = OverlayStateService();
    addTearDown(state.dispose);

    state.applyMapSnapshot(
      const OverlayMapSnapshot(
        mapId: 1,
        mapName: 'Mirage',
        layerId: 10,
        layerAssetPath: '',
        grenades: [
          OverlayGrenadeItem(
            id: 1,
            title: 'A1烟',
            type: GrenadeType.smoke,
            xRatio: 0.4,
            yRatio: 0.4,
            steps: [
              OverlayStepItem(
                stepIndex: 0,
                title: '瞄点',
                description: '对准屋檐',
                medias: [
                  OverlayMediaItem(
                    localPath: 'missing_preview.png',
                    type: MediaType.image,
                    sortOrder: 0,
                  ),
                ],
              ),
              OverlayStepItem(
                stepIndex: 1,
                title: '无媒体步骤',
                description: '仅文字说明',
                medias: [],
              ),
            ],
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      _wrapOverlayApp(
        overlayKey: overlayKey,
        overlayState: state,
        hotkeys: _createTestHotkeys(),
      ),
    );
    await tester.pump();

    final overlayWindowState = overlayKey.currentState!;
    await overlayWindowState.toggleMediaFullscreenPreview();
    await tester.pump();

    expect(state.isFullscreenPreviewActive, isTrue);
    expect(state.navigationLocked, isTrue);
    expect(overlayWindowState.blocksDirectionalNavigation, isTrue);
    expect(overlayWindowState.persistedWindowPosition, const Offset(120, 80));
    expect(find.byType(OverlayFullscreenPreview), findsOneWidget);

    // 全屏期间修改尺寸仅更新索引而不触发 windowManager.setBounds
    final boundsCallsBeforeResize =
        methodCalls.where((c) => c.method == 'setBounds').length;
    await state.setOverlaySize(2);
    await tester.pump();
    expect(state.overlaySizeIndex, 2);
    expect(
      methodCalls.where((c) => c.method == 'setBounds').length,
      boundsCallsBeforeResize,
    );

    // 切换到无媒体步骤（失配条件）应自动退出全屏、解锁导航并按新尺寸恢复窗口 bounds
    state.nextStep();
    await tester.pump();
    await tester.pump();

    expect(state.isFullscreenPreviewActive, isFalse);
    expect(state.navigationLocked, isFalse);
    expect(overlayWindowState.blocksDirectionalNavigation, isFalse);
    expect(find.byType(OverlayFullscreenPreview), findsNothing);

    final setBoundsAfterExit =
        methodCalls.where((c) => c.method == 'setBounds').toList();
    expect(setBoundsAfterExit, hasLength(1));
    final exitArgs = Map<dynamic, dynamic>.from(
      setBoundsAfterExit.single.arguments as Map,
    );
    expect(exitArgs['x'], 120.0);
    expect(exitArgs['y'], 80.0);
    expect(exitArgs['width'], 600.0);
    expect(exitArgs['height'], 950.0);

    // 切回有媒体步骤再次进入全屏后清空地图，也应自动退出全屏并解锁
    state.prevStep();
    await tester.pump();
    await overlayWindowState.toggleMediaFullscreenPreview();
    await tester.pump();
    expect(state.isFullscreenPreviewActive, isTrue);
    expect(state.navigationLocked, isTrue);

    state.clearMap();
    await tester.pump();
    await tester.pump();

    expect(state.isFullscreenPreviewActive, isFalse);
    expect(state.navigationLocked, isFalse);
    expect(overlayWindowState.blocksDirectionalNavigation, isFalse);
    expect(find.byType(OverlayFullscreenPreview), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('OverlayWindowState.persistedWindowPosition 在全屏进入/退出过渡与全屏态返回备份坐标',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const channel = MethodChannel('window_manager');
    var getBoundsInFullscreen = false;
    Completer<void>? enterGate;
    Completer<void>? exitGate;
    final methodCalls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      methodCalls.add(call);
      if (call.method == 'getBounds') {
        if (getBoundsInFullscreen) {
          return <String, dynamic>{
            'x': 0.0,
            'y': 0.0,
            'width': 1920.0,
            'height': 1080.0,
          };
        }
        return <String, dynamic>{
          'x': 320.0,
          'y': 180.0,
          'width': 550.0,
          'height': 850.0,
        };
      }
      if (call.method == 'setFullScreen') {
        final full = call.arguments == true;
        if (full) {
          getBoundsInFullscreen = true;
          await enterGate?.future;
        } else {
          await exitGate?.future;
          getBoundsInFullscreen = false;
        }
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final overlayKey = GlobalKey<OverlayWindowState>();
    final state = OverlayStateService();
    addTearDown(state.dispose);
    state.applyMapSnapshot(
      const OverlayMapSnapshot(
        mapId: 1,
        mapName: 'Mirage',
        layerId: 10,
        layerAssetPath: '',
        grenades: [
          OverlayGrenadeItem(
            id: 1,
            title: 'A1烟',
            type: GrenadeType.smoke,
            xRatio: 0.4,
            yRatio: 0.4,
            steps: [
              OverlayStepItem(
                stepIndex: 0,
                title: '瞄点',
                description: '对准窗框',
                medias: [
                  OverlayMediaItem(
                    localPath: 'missing_preview.png',
                    type: MediaType.image,
                    sortOrder: 0,
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      _wrapOverlayApp(
        overlayKey: overlayKey,
        overlayState: state,
        hotkeys: _createTestHotkeys(),
      ),
    );
    await tester.pump();

    final overlayWindowState = overlayKey.currentState!;
    expect(overlayWindowState.persistedWindowPosition, isNull);

    // 1) 进入全屏过渡期（setFullScreen 挂起，getBounds 已变更为 (0, 0)）仍应返回备份常规坐标
    enterGate = Completer<void>();
    final enterFuture = overlayWindowState.toggleMediaFullscreenPreview();
    await tester.pump();
    expect(overlayWindowState.persistedWindowPosition, const Offset(320, 180));

    // 2) 进入全屏完成后在全屏态仍应返回备份常规坐标
    enterGate.complete();
    await enterFuture;
    await tester.pump();
    expect(state.isFullscreenPreviewActive, isTrue);
    expect(overlayWindowState.persistedWindowPosition, const Offset(320, 180));

    // 3) 退出全屏过渡期未完成时仍应保持返回备份坐标，防止竞态持久化 (0, 0)
    exitGate = Completer<void>();
    final exitFuture = overlayWindowState.toggleMediaFullscreenPreview();
    await tester.pump();
    expect(overlayWindowState.persistedWindowPosition, const Offset(320, 180));

    // 4) 退出过渡彻底结束后清空备份坐标，恢复常规态空返回值并还原窗口位置
    exitGate.complete();
    await exitFuture;
    await tester.pump();
    expect(state.isFullscreenPreviewActive, isFalse);
    expect(overlayWindowState.persistedWindowPosition, isNull);
    final setBoundsCalls =
        methodCalls.where((c) => c.method == 'setBounds').toList();
    expect(setBoundsCalls, hasLength(1));
    final args = Map<dynamic, dynamic>.from(
      setBoundsCalls.single.arguments as Map,
    );
    expect(args['x'], 320.0);
    expect(args['y'], 180.0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('OverlaySingleMediaItem 传入 allowFullScreen: false 契约与视频兜底安全',
      (tester) async {
    late Directory tempDir;
    late File videoFile;
    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_overlay_vid_');
      videoFile = File(p.join(tempDir.path, 'sample.mp4'))
        ..writeAsBytesSync(const [0, 0, 0, 24, 102, 116, 121, 112]);
    });
    addTearDown(() async {
      await tester.runAsync(() async {
        await MediaHandleService.releaseLocalPaths([videoFile.path]);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
    });

    final videoKey = GlobalKey<VideoPlayerWidgetState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              OverlaySingleMediaItem(
                media: OverlayMediaItem(
                  localPath: videoFile.path,
                  type: MediaType.video,
                  sortOrder: 0,
                ),
                isFullscreenPreview: false,
                videoPlayerKey: videoKey,
              ),
              VideoPlayerWidget(file: videoFile),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    final players = tester
        .widgetList<VideoPlayerWidget>(find.byType(VideoPlayerWidget))
        .toList();
    expect(players, hasLength(2));
    // 悬浮窗内置视频禁用全屏按钮，常规详情默认开启全屏按钮
    expect(players[0].allowFullScreen, isFalse);
    expect(players[1].allowFullScreen, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await MediaHandleService.releaseLocalPaths([videoFile.path]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('OverlayWindow 隐藏态拒绝进全屏且退出全屏失败时不触发无限异步递归', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const channel = MethodChannel('window_manager');
    var enterCalls = 0;
    var exitCalls = 0;
    var throwOnExit = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getBounds') {
        return <String, dynamic>{
          'x': 240.0,
          'y': 140.0,
          'width': 550.0,
          'height': 850.0,
        };
      }
      if (call.method == 'setFullScreen') {
        final args = call.arguments;
        final isFull =
            args is Map ? args['isFullScreen'] == true : args == true;
        if (isFull) {
          enterCalls++;
        } else {
          exitCalls++;
          if (throwOnExit) {
            throw PlatformException(code: 'EXIT_FULLSCREEN_FAIL');
          }
        }
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final overlayKey = GlobalKey<OverlayWindowState>();
    final state = OverlayStateService();
    addTearDown(state.dispose);
    state.applyMapSnapshot(
      const OverlayMapSnapshot(
        mapId: 1,
        mapName: 'Mirage',
        layerId: 10,
        layerAssetPath: '',
        grenades: [
          OverlayGrenadeItem(
            id: 1,
            title: 'A1烟',
            type: GrenadeType.smoke,
            xRatio: 0.4,
            yRatio: 0.4,
            steps: [
              OverlayStepItem(
                stepIndex: 0,
                title: '瞄点',
                description: '对准窗框',
                medias: [
                  OverlayMediaItem(
                    localPath: 'missing_preview.png',
                    type: MediaType.image,
                    sortOrder: 0,
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );

    // 1) isVisible == false 时直接拦截进入全屏，不调原生 setFullScreen(true)
    await tester.pumpWidget(
      _wrapOverlayApp(
        overlayKey: overlayKey,
        overlayState: state,
        hotkeys: _createTestHotkeys(),
        isVisible: false,
      ),
    );
    await tester.pump();
    await overlayKey.currentState!.toggleMediaFullscreenPreview();
    await tester.pump();
    expect(enterCalls, 0);
    expect(state.isFullscreenPreviewActive, isFalse);
    expect(state.navigationLocked, isFalse);

    // 2) 切为可见并进入全屏后，模拟退出全屏抛异常且失配条件触发，验证不陷入无限递归
    await tester.pumpWidget(
      _wrapOverlayApp(
        overlayKey: overlayKey,
        overlayState: state,
        hotkeys: _createTestHotkeys(),
        isVisible: true,
      ),
    );
    await tester.pump();
    await overlayKey.currentState!.toggleMediaFullscreenPreview();
    await tester.pump();
    expect(enterCalls, 1);
    expect(state.isFullscreenPreviewActive, isTrue);

    throwOnExit = true;
    state.clearMap();
    await tester.pump();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(exitCalls, 1);
    expect(state.isFullscreenPreviewActive, isTrue);
    expect(overlayKey.currentState!.persistedWindowPosition,
        const Offset(240, 140));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'OverlaySingleMediaItem 指纹刷新不漏位图，OverlayFullscreenPreview 单媒体长说明可滚动无溢出',
      (tester) async {
    tester.view.physicalSize = const Size(800, 560);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // 1x1 合法 PNG 字节
    const validPng = <int>[
      0x89,
      0x50,
      0x4E,
      0x47,
      0x0D,
      0x0A,
      0x1A,
      0x0A,
      0x00,
      0x00,
      0x00,
      0x0D,
      0x49,
      0x48,
      0x44,
      0x52,
      0x00,
      0x00,
      0x00,
      0x01,
      0x00,
      0x00,
      0x00,
      0x01,
      0x08,
      0x06,
      0x00,
      0x00,
      0x00,
      0x1F,
      0x15,
      0xC4,
      0x89,
      0x00,
      0x00,
      0x00,
      0x0A,
      0x49,
      0x44,
      0x41,
      0x54,
      0x78,
      0x9C,
      0x63,
      0x00,
      0x01,
      0x00,
      0x00,
      0x05,
      0x00,
      0x01,
      0x0D,
      0x0A,
      0x2D,
      0xB4,
      0x00,
      0x00,
      0x00,
      0x00,
      0x49,
      0x45,
      0x4E,
      0x44,
      0xAE,
      0x42,
      0x60,
      0x82,
    ];

    late Directory tempDir;
    late File imageFile;
    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_ovl_single_media_');
      imageFile = File(p.join(tempDir.path, 'step.png'))
        ..writeAsBytesSync(validPng, flush: true);
    });
    addTearDown(() async {
      await tester.runAsync(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
    });

    final longDesc =
        List.generate(24, (i) => '第 ${i + 1} 行长步骤说明内容：对准墙角参考线后跳投').join('\n');
    final state = OverlayStateService();
    addTearDown(state.dispose);
    state.applyMapSnapshot(
      OverlayMapSnapshot(
        mapId: 1,
        mapName: 'Mirage',
        layerId: 10,
        layerAssetPath: '',
        grenades: [
          OverlayGrenadeItem(
            id: 1,
            title: '长说明单媒体烟',
            type: GrenadeType.smoke,
            xRatio: 0.4,
            yRatio: 0.4,
            steps: [
              OverlayStepItem(
                stepIndex: 0,
                title: '瞄点步骤',
                description: longDesc,
                medias: [
                  OverlayMediaItem(
                    localPath: imageFile.path,
                    type: MediaType.image,
                    sortOrder: 0,
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );

    final videoKey = GlobalKey<VideoPlayerWidgetState>();
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    late StateSetter rebuildHost;
    var mediaItem = OverlayMediaItem(
      localPath: imageFile.path,
      type: MediaType.image,
      sortOrder: 0,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, setState) {
              rebuildHost = setState;
              return SizedBox.expand(
                child: OverlayFullscreenPreview(
                  overlayState: state,
                  hotkeys: _createTestHotkeys(),
                  medias: [mediaItem],
                  videoPlayerKey: videoKey,
                  scrollController: scrollController,
                  onToggleFullscreen: () {},
                ),
              );
            },
          ),
        ),
      ),
    );
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      if (find.byType(Image).evaluate().isNotEmpty) break;
    }

    expect(find.byType(SingleChildScrollView), findsOneWidget);
    expect(scrollController.position.maxScrollExtent, greaterThan(0));
    final firstProvider =
        tester.widget<Image>(find.byType(Image)).image as VersionedFileImage;
    expect(firstProvider.fileSize, validPng.length);
    expect(tester.takeException(), isNull);

    // 同路径覆写文件后 rebuild 触发 didUpdateWidget 刷新指纹且不抛异常
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      await imageFile.writeAsBytes([...validPng, 0x00, 0x02], flush: true);
    });
    rebuildHost(() {
      mediaItem = OverlayMediaItem(
        localPath: imageFile.path,
        type: MediaType.image,
        sortOrder: 0,
      );
    });
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    final secondProvider =
        tester.widget<Image>(find.byType(Image)).image as VersionedFileImage;
    expect(secondProvider.fileSize, validPng.length + 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('OverlayStateService 非心跳键盘保活与 KeyRepeatEvent 方向匹配安全执行',
      (tester) async {
    final state = OverlayStateService();
    addTearDown(state.dispose);
    state.applyMapSnapshot(
      const OverlayMapSnapshot(
        mapId: 1,
        mapName: 'Mirage',
        layerId: 10,
        layerAssetPath: '',
        grenades: [
          OverlayGrenadeItem(
            id: 1,
            title: '烟1',
            type: GrenadeType.smoke,
            xRatio: 0.5,
            yRatio: 0.5,
            steps: [],
          ),
        ],
      ),
    );
    final hotkeys = _createTestHotkeys();

    // 验证 KeyRepeatEvent 可被方向导航解析识别且 useHeartbeat: false 下长按超过 80ms 不熄火
    expect(
      resolveOverlayNavigationDirection(
        hotkeys,
        LogicalKeyboardKey.arrowRight,
        hasAlt: false,
        hasCtrl: false,
        hasShift: false,
        hasMeta: false,
      ),
      NavigationDirection.right,
    );
    state.startNavigation(NavigationDirection.right, useHeartbeat: false);
    await tester.pump(const Duration(milliseconds: 140));
    expect(
        state.activeNavigationDirections, contains(NavigationDirection.right));
    state.stopNavigation(NavigationDirection.right);
    expect(state.activeNavigationDirections, isEmpty);

    // 验证 OverlayWindow 接收 KeyRepeatEvent 过程安全无异常
    await tester.pumpWidget(
      _wrapOverlayApp(
        overlayState: state,
        hotkeys: hotkeys,
      ),
    );
    await tester.pump();
    final listener = tester.widget<KeyboardListener>(
      find.descendant(
        of: find.byType(OverlayWindow),
        matching: find.byType(KeyboardListener),
      ),
    );
    listener.onKeyEvent?.call(
      const KeyRepeatEvent(
        physicalKey: PhysicalKeyboardKey.arrowRight,
        logicalKey: LogicalKeyboardKey.arrowRight,
        timeStamp: Duration(milliseconds: 100),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'OverlayWindow 导航运行期间 _focusNode 失焦时自动调用 stopAllNavigation 停止移动计时器',
      (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = OverlayStateService();
    addTearDown(state.dispose);
    state.applyMapSnapshot(
      const OverlayMapSnapshot(
        mapId: 1,
        mapName: 'Mirage',
        layerId: 10,
        layerAssetPath: '',
        grenades: [
          OverlayGrenadeItem(
            id: 1,
            title: '烟1',
            type: GrenadeType.smoke,
            xRatio: 0.5,
            yRatio: 0.5,
            steps: [],
          ),
        ],
      ),
    );
    final externalFocus = FocusNode();
    addTearDown(externalFocus.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            Focus(
              focusNode: externalFocus,
              child: const SizedBox(width: 40, height: 20),
            ),
            SizedBox(
              width: 900,
              height: 750,
              child: OverlayWindow(
                initialHotkeys: _createTestHotkeys(),
                overlayState: state,
                isVisible: true,
                onClose: () async {},
                onMinimize: () async {},
                onStartDrag: () {},
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    final overlayListener = tester.widget<KeyboardListener>(
      find.descendant(
        of: find.byType(OverlayWindow),
        matching: find.byType(KeyboardListener),
      ),
    );
    overlayListener.focusNode.requestFocus();
    await tester.pump();
    expect(overlayListener.focusNode.hasFocus, isTrue);

    state.startNavigation(NavigationDirection.up, useHeartbeat: false);
    expect(state.activeNavigationDirections, contains(NavigationDirection.up));
    final yBeforeBlur = state.crosshairY;

    // 切走焦点至外部控件触发 _onFocusChanged 停止所有导航计时器
    externalFocus.requestFocus();
    await tester.pump();
    expect(overlayListener.focusNode.hasFocus, isFalse);
    expect(state.activeNavigationDirections, isEmpty);

    await tester.pump(const Duration(milliseconds: 120));
    expect(state.activeNavigationDirections, isEmpty);
    expect(state.crosshairY, yBeforeBlur);
    expect(tester.takeException(), isNull);
  });

  testWidgets('OverlayWindow 第1步无媒体第2步有媒体时停第2步进出全屏不退回第1步，无导航失焦不丢步骤索引',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const validPng = <int>[
      0x89,
      0x50,
      0x4E,
      0x47,
      0x0D,
      0x0A,
      0x1A,
      0x0A,
      0x00,
      0x00,
      0x00,
      0x0D,
      0x49,
      0x48,
      0x44,
      0x52,
      0x00,
      0x00,
      0x00,
      0x01,
      0x00,
      0x00,
      0x00,
      0x01,
      0x08,
      0x06,
      0x00,
      0x00,
      0x00,
      0x1F,
      0x15,
      0xC4,
      0x89,
      0x00,
      0x00,
      0x00,
      0x0A,
      0x49,
      0x44,
      0x41,
      0x54,
      0x78,
      0x9C,
      0x63,
      0x00,
      0x01,
      0x00,
      0x00,
      0x05,
      0x00,
      0x01,
      0x0D,
      0x0A,
      0x2D,
      0xB4,
      0x00,
      0x00,
      0x00,
      0x00,
      0x49,
      0x45,
      0x4E,
      0x44,
      0xAE,
      0x42,
      0x60,
      0x82,
    ];
    late Directory tempDir;
    late File step2Image;
    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_ovl_step2_fs_');
      step2Image = File(p.join(tempDir.path, 'step2.png'))
        ..writeAsBytesSync(validPng, flush: true);
    });

    const channel = MethodChannel('window_manager');
    var enterCalls = 0;
    var exitCalls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getBounds') {
        return <String, dynamic>{
          'x': 120.0,
          'y': 100.0,
          'width': 550.0,
          'height': 850.0,
        };
      }
      if (call.method == 'setFullScreen') {
        final args = call.arguments;
        final isFull =
            args is Map ? args['isFullScreen'] == true : args == true;
        if (isFull) {
          enterCalls++;
        } else {
          exitCalls++;
        }
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final state = OverlayStateService();
    addTearDown(state.dispose);
    final externalFocus = FocusNode();
    addTearDown(externalFocus.dispose);

    try {
      state.applyMapSnapshot(
        OverlayMapSnapshot(
          mapId: 1,
          mapName: 'Mirage',
          layerId: 10,
          layerAssetPath: '',
          grenades: [
            OverlayGrenadeItem(
              id: 1,
              title: '双步烟雾',
              type: GrenadeType.smoke,
              xRatio: 0.45,
              yRatio: 0.45,
              steps: [
                const OverlayStepItem(
                  stepIndex: 0,
                  title: '第一步无图',
                  description: '先站位',
                  medias: [],
                ),
                OverlayStepItem(
                  stepIndex: 1,
                  title: '第二步有图',
                  description: '瞄准参考点',
                  medias: [
                    OverlayMediaItem(
                      localPath: step2Image.path,
                      type: MediaType.image,
                      sortOrder: 0,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      );
      state.nextStep();
      expect(state.currentStepIndex, 1);

      final overlayKey = GlobalKey<OverlayWindowState>();
      final hotkeys =
          _createTestHotkeys(fullscreenKey: LogicalKeyboardKey.keyF);

      await tester.pumpWidget(
        MaterialApp(
          home: Column(
            children: [
              Focus(
                focusNode: externalFocus,
                child: const SizedBox(width: 40, height: 20),
              ),
              SizedBox(
                width: 900,
                height: 750,
                child: OverlayWindow(
                  key: overlayKey,
                  initialHotkeys: hotkeys,
                  overlayState: state,
                  isVisible: true,
                  onClose: () async {},
                  onMinimize: () async {},
                  onStartDrag: () {},
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pump();

      final overlayListener = tester.widget<KeyboardListener>(
        find.descendant(
          of: find.byType(OverlayWindow),
          matching: find.byType(KeyboardListener),
        ),
      );
      overlayListener.focusNode.requestFocus();
      await tester.pump();
      expect(overlayListener.focusNode.hasFocus, isTrue);
      expect(state.activeNavigationDirections, isEmpty);

      // 1) 无活跃方向导航时失焦应保留第2步步骤索引
      externalFocus.requestFocus();
      await tester.pump();
      expect(overlayListener.focusNode.hasFocus, isFalse);
      expect(state.currentStepIndex, 1);

      // 2) 重新聚焦并触发全屏预览热键动作，应保持在第2步进入全屏且不闪退回第1步
      overlayListener.focusNode.requestFocus();
      await tester.pump();
      expect(
        resolveOverlayKeyDownAction(
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.keyF,
            logicalKey: LogicalKeyboardKey.keyF,
            timeStamp: Duration(milliseconds: 10),
          ),
          hotkeys,
        ),
        HotkeyAction.toggleMediaFullscreenPreview,
      );
      await overlayKey.currentState!.toggleMediaFullscreenPreview();
      await tester.pump();
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (state.isFullscreenPreviewActive &&
            find.byType(OverlayFullscreenPreview).evaluate().isNotEmpty) {
          break;
        }
      }

      expect(enterCalls, 1);
      expect(state.isFullscreenPreviewActive, isTrue);
      expect(state.currentStepIndex, 1);
      expect(find.byType(OverlayFullscreenPreview), findsOneWidget);
      expect(find.byType(Image), findsOneWidget);

      await overlayKey.currentState!.toggleMediaFullscreenPreview();
      await tester.pump();
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (!state.isFullscreenPreviewActive) break;
      }

      expect(exitCalls, 1);
      expect(state.isFullscreenPreviewActive, isFalse);
      expect(state.currentStepIndex, 1);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      for (var i = 0; i < 16; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      await tester.runAsync(() async {
        for (var i = 0; i < 10; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          try {
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
            break;
          } on FileSystemException {
            if (i == 9) rethrow;
          }
        }
      });
    }
  });

  testWidgets('OverlayWindow 全屏媒体预览退出过渡期双击退出按钮或遮罩幂等退出且不重新拉起全屏', (tester) async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tester.view.physicalSize = const Size(1280, 960);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const validPng = <int>[
      0x89,
      0x50,
      0x4E,
      0x47,
      0x0D,
      0x0A,
      0x1A,
      0x0A,
      0x00,
      0x00,
      0x00,
      0x0D,
      0x49,
      0x48,
      0x44,
      0x52,
      0x00,
      0x00,
      0x00,
      0x01,
      0x00,
      0x00,
      0x00,
      0x01,
      0x08,
      0x06,
      0x00,
      0x00,
      0x00,
      0x1F,
      0x15,
      0xC4,
      0x89,
      0x00,
      0x00,
      0x00,
      0x0A,
      0x49,
      0x44,
      0x41,
      0x54,
      0x78,
      0x9C,
      0x63,
      0x00,
      0x01,
      0x00,
      0x00,
      0x05,
      0x00,
      0x01,
      0x0D,
      0x0A,
      0x2D,
      0xB4,
      0x00,
      0x00,
      0x00,
      0x00,
      0x49,
      0x45,
      0x4E,
      0x44,
      0xAE,
      0x42,
      0x60,
      0x82,
    ];
    late Directory tempDir;
    late File stepImg;
    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_ovl_dbl_exit_');
      stepImg = File(p.join(tempDir.path, 'fs_exit.png'))
        ..writeAsBytesSync(validPng, flush: true);
    });

    const channel = MethodChannel('window_manager');
    var enterCalls = 0;
    var exitCalls = 0;
    Completer<void>? exitGate;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getBounds') {
        return <String, dynamic>{
          'x': 100.0,
          'y': 100.0,
          'width': 550.0,
          'height': 850.0,
        };
      }
      if (call.method == 'setFullScreen') {
        final args = call.arguments;
        final isFull =
            args is Map ? args['isFullScreen'] == true : args == true;
        if (isFull) {
          enterCalls++;
        } else {
          exitCalls++;
          final gate = exitGate;
          if (gate != null && !gate.isCompleted) {
            await gate.future;
          }
        }
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final state = OverlayStateService();
    addTearDown(state.dispose);
    try {
      state.applyMapSnapshot(
        OverlayMapSnapshot(
          mapId: 1,
          mapName: 'Mirage',
          layerId: 10,
          layerAssetPath: '',
          grenades: [
            OverlayGrenadeItem(
              id: 1,
              title: '全屏双击幂等烟',
              type: GrenadeType.smoke,
              xRatio: 0.45,
              yRatio: 0.45,
              steps: [
                OverlayStepItem(
                  stepIndex: 0,
                  title: '第一步',
                  description: '参考图',
                  medias: [
                    OverlayMediaItem(
                      localPath: stepImg.path,
                      type: MediaType.image,
                      sortOrder: 0,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      );

      final overlayKey = GlobalKey<OverlayWindowState>();
      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 900,
            height: 750,
            child: OverlayWindow(
              key: overlayKey,
              initialHotkeys: _createTestHotkeys(),
              overlayState: state,
              isVisible: true,
              onClose: () async {},
              onMinimize: () async {},
              onStartDrag: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      // 1) 进入全屏预览后在延迟退出期内双击退出按钮：仅退出 1 次且不再拉起全屏
      await overlayKey.currentState!.toggleMediaFullscreenPreview();
      await tester.pump();
      for (var i = 0;
          i < 20 && find.byType(OverlayFullscreenPreview).evaluate().isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(enterCalls, 1);
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

      exitGate = Completer<void>();
      await tester.tap(find.byIcon(Icons.fullscreen_exit));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.fullscreen_exit));
      await tester.pump();
      expect(exitCalls, 1);
      expect(enterCalls, 1);

      exitGate.complete();
      for (var i = 0; i < 20 && state.isFullscreenPreviewActive; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(exitCalls, 1);
      expect(enterCalls, 1);
      expect(state.isFullscreenPreviewActive, isFalse);
      expect(find.byType(OverlayFullscreenPreview), findsNothing);

      // 2) 再次进入全屏后在延迟退出期内双击背景遮罩：同样幂等退出不重拉起全屏
      exitGate = null;
      await overlayKey.currentState!.toggleMediaFullscreenPreview();
      await tester.pump();
      for (var i = 0;
          i < 20 && find.byType(OverlayFullscreenPreview).evaluate().isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(enterCalls, 2);

      exitGate = Completer<void>();
      await tester.tapAt(const Offset(5, 5));
      await tester.pump();
      await tester.tapAt(const Offset(5, 5));
      await tester.pump();

      exitGate.complete();
      for (var i = 0; i < 20 && state.isFullscreenPreviewActive; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(exitCalls, 2);
      expect(enterCalls, 2);
      expect(state.isFullscreenPreviewActive, isFalse);
      expect(find.byType(OverlayFullscreenPreview), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      await tester.runAsync(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
    }
  });

  test(
      'OverlayIpcServer 并发启动销毁与客户端升级异常不泄露未捕获异步错误，allowMalformed 解码非 UTF-8 字节流不触发 FormatException',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await _initIsarCoreForWidgetTest();
    SharedPreferences.setMockInitialValues({});
    final tmpDir = await Directory.systemTemp.createTemp('gh_ovl_ipc_pub_');
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
    final isar = await _openWidgetTestIsar(
      tmpDir,
      'ovl_pub_${DateTime.now().microsecondsSinceEpoch}',
    );
    addTearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, null);
      await isar.close(deleteFromDisk: true);
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    final settings = SettingsService();
    await settings.init();
    final zoneErrors = <Object>[];

    await runZonedGuarded(() async {
      // 1) 真实 OverlayIpcServer 并发 ensureRunning / dispose 不泄露端口绑定与异步错误
      final ipcServer = OverlayIpcServer(
        isar: isar,
        settingsService: settings,
      );
      addTearDown(ipcServer.dispose);
      final f1 = ipcServer.ensureRunning().catchError((Object _) {});
      final f2 = ipcServer.ensureRunning().catchError((Object _) {});
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await ipcServer.dispose();
      await Future.wait([f1, f2]).timeout(const Duration(seconds: 4));
      expect(ipcServer.isConnected, isFalse);

      // 2) OverlayIpcClient 并发 WebSocket 升级与非法 HTTP 升级断连异常隔离不泄露
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      WebSocket? activeSocket;
      addTearDown(() async {
        await activeSocket?.close();
      });
      server.listen((request) async {
        if (request.uri.queryParameters['token'] != 'ok-token' ||
            !WebSocketTransformer.isUpgradeRequest(request)) {
          request.response.statusCode = HttpStatus.forbidden;
          await request.response.close();
          return;
        }
        final ws = await WebSocketTransformer.upgrade(request);
        final prev = activeSocket;
        activeSocket = null;
        await prev?.close();
        activeSocket = ws;
        ws.add(jsonEncode({
          'cmd': 'init',
          'args': OverlayInitConfig(
            x: 100,
            y: 100,
            sizeIndex: 1,
            opacity: 0.9,
            navSpeedLevel: 2,
            useLegacyIcons: false,
            hotkeys: const {},
            mapSnapshot: null,
          ).toJson(),
        }));
      });

      final badClient = OverlayIpcClient(port: server.port, token: 'bad');
      addTearDown(badClient.close);
      await expectLater(
        badClient.connectAndAwaitInit(),
        throwsA(isA<Object>()),
      );

      final c1 = OverlayIpcClient(port: server.port, token: 'ok-token');
      final c2 = OverlayIpcClient(port: server.port, token: 'ok-token');
      addTearDown(c1.close);
      addTearDown(c2.close);
      final results = await Future.wait([
        c1.connectAndAwaitInit(),
        c2.connectAndAwaitInit(),
      ]);
      expect(results, hasLength(2));
      await c1.close();
      await c2.close();

      // 3) Debug 非 UTF-8 字节流经 Utf8Decoder(allowMalformed: true) 与 LineSplitter 不抛 FormatException
      final decodedLines = await Stream<List<int>>.fromIterable([
        [0x5B, 0x4F, 0x76, 0x6C, 0x5D, 0x20, 0xFF, 0xFE, 0x0A],
        [0x6E, 0x65, 0x78, 0x74, 0x80, 0x0A],
      ])
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .toList();
      expect(decodedLines, hasLength(2));
      expect(decodedLines.first, startsWith('[Ovl] '));
      expect(decodedLines.last, startsWith('next'));
    }, (error, _) {
      zoneErrors.add(error);
    });

    expect(zoneErrors, isEmpty);
  });

  test('WindowService._performForceExit 在 onExitApp 或托盘销毁抛错时仍关库关窗，关窗抛错后可重试退出',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({'close_to_tray': false});
    final tmpDir = await Directory.systemTemp.createTemp('gh_win_force_exit_');
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    const trayChannel = MethodChannel('tray_manager');
    const winChannel = MethodChannel('window_manager');

    var trayDestroyCalls = 0;
    var winCloseCalls = 0;
    var throwOnWinClose = true;
    final preventCloseCalls = <bool>[];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(trayChannel, (call) async {
      if (call.method == 'destroy') {
        trayDestroyCalls++;
        throw PlatformException(code: 'tray_destroy_fail');
      }
      return true;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(winChannel, (call) async {
      if (call.method == 'setPreventClose') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        preventCloseCalls.add(args?['isPreventClose'] == true);
        return true;
      }
      if (call.method == 'close') {
        winCloseCalls++;
        if (throwOnWinClose) {
          throw PlatformException(code: 'window_close_fail');
        }
        return true;
      }
      return null;
    });

    final settings = SettingsService();
    await settings.init();
    final windowService = WindowService(settings);
    var exitAppCalls = 0;
    var closeDbCalls = 0;
    windowService.onExitApp = () async {
      exitAppCalls++;
      throw StateError('simulated onExitApp error');
    };
    windowService.onCloseDatabase = () async {
      closeDbCalls++;
    };

    addTearDown(() async {
      await windowService.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, null);
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    final zoneErrors = <Object>[];
    Object? bodyError;
    await runZonedGuarded(() async {
      try {
        // 1) 关窗抛错时：onExitApp 与托盘抛错均不阻断关库，且 _exitFuture 被复位允许重试
        windowService.onWindowClose();
        for (var i = 0; i < 30 && winCloseCalls < 1; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));

        // 2) 解除关窗抛错后通过托盘退出菜单重试，可重新完成全链路退出
        throwOnWinClose = false;
        windowService.onTrayMenuItemClick(MenuItem(key: 'exit'));
        for (var i = 0; i < 30 && winCloseCalls < 2; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      } catch (e) {
        bodyError = e;
      }
    }, (error, _) {
      zoneErrors.add(error);
    });

    expect(bodyError, isNull);
    expect(zoneErrors, isEmpty);
    expect(exitAppCalls, 2);
    expect(trayDestroyCalls, 2);
    expect(closeDbCalls, 2);
    expect(winCloseCalls, 2);
    expect(preventCloseCalls, equals([false, false]));
  });

  test(
      'OverlayIpcServer 在 init 后未收 ready 前即绑定监听推数，且静默关闭/替换连接时立即完成 releaseMediaFiles',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await _initIsarCoreForWidgetTest();
    SharedPreferences.setMockInitialValues({});
    final tmpDir = await Directory.systemTemp.createTemp('gh_ovl_ipc_ws_');
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
    final isar = await _openWidgetTestIsar(
      tmpDir,
      'ovl_ipc_ws_${DateTime.now().microsecondsSinceEpoch}',
    );
    addTearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, null);
      if (isar.isOpen) {
        await isar.close(deleteFromDisk: true);
      }
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    final settings = SettingsService();
    await settings.init();
    late GameMap map;
    late MapLayer layer;
    await isar.writeTxn(() async {
      map = GameMap(name: 'Anubis', backgroundPath: '');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      layer.map.value = map;
      await layer.map.save();
      map.layers.add(layer);
      await map.layers.save();
    });

    final ipcServer = OverlayIpcServer(
      isar: isar,
      settingsService: settings,
    );
    addTearDown(ipcServer.dispose);
    ipcServer.setActiveMap(map, layer);

    final zoneErrors = <Object>[];
    Object? bodyError;
    await runZonedGuarded(() async {
      try {
        final info = await ipcServer.startServerForTesting();

        Future<void> waitUntil(
          bool Function() predicate, {
          Duration timeout = const Duration(seconds: 3),
        }) async {
          final deadline = DateTime.now().add(timeout);
          while (!predicate()) {
            if (DateTime.now().isAfter(deadline)) {
              throw TimeoutException('waitUntil timed out', timeout);
            }
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        }

        // 1) 连接并收到 init 后（不发送 ready）写入道具，验证服务端已绑定监听并推送快照
        final ws1 = await WebSocket.connect(
          'ws://127.0.0.1:${info.port}/?token=${info.token}',
        );
        addTearDown(() => ws1.close().catchError((Object _) {}));
        final msgs1 = <Map<String, dynamic>>[];
        final sub1 = ws1.listen((raw) {
          if (raw is String) {
            msgs1.add(jsonDecode(raw) as Map<String, dynamic>);
          }
        });
        addTearDown(sub1.cancel);
        await waitUntil(() => msgs1.any((m) => m['cmd'] == 'init'));

        await isar.writeTxn(() async {
          final grenade = Grenade(
            title: '握手期增量道具',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.3,
            yRatio: 0.4,
          );
          await isar.grenades.put(grenade);
          grenade.layer.value = layer;
          await grenade.layer.save();
        });

        await waitUntil(() => msgs1.any((m) => m['cmd'] == 'set_map_snapshot'));
        final snapshotMsg =
            msgs1.lastWhere((m) => m['cmd'] == 'set_map_snapshot');
        final snapshotJson = snapshotMsg['args'] as Map<String, dynamic>;
        final grenadesJson = snapshotJson['grenades'] as List<dynamic>;
        expect(
          grenadesJson.any((g) => (g as Map)['title'] == '握手期增量道具'),
          isTrue,
        );

        // 2) 未回执 media_released 时调用 closeSocketQuietlyForTesting，releaseMediaFiles 立即结束
        final sw1 = Stopwatch()..start();
        final releaseFuture1 = ipcServer.releaseMediaFiles(['demo/test.mp4']);
        await waitUntil(() => msgs1.any((m) => m['cmd'] == 'release_media'));
        await ipcServer.closeSocketQuietlyForTesting();
        await releaseFuture1.timeout(const Duration(milliseconds: 1000));
        sw1.stop();
        expect(sw1.elapsedMilliseconds, lessThan(1000));
        expect(ipcServer.isConnected, isFalse);

        // 3) 新 WebSocket 升级替换旧连接触发 _closeSocketQuietly，挂起的 releaseMediaFiles 同样立即结束
        final ws2 = await WebSocket.connect(
          'ws://127.0.0.1:${info.port}/?token=${info.token}',
        );
        addTearDown(() => ws2.close().catchError((Object _) {}));
        final msgs2 = <Map<String, dynamic>>[];
        final sub2 = ws2.listen((raw) {
          if (raw is String) {
            msgs2.add(jsonDecode(raw) as Map<String, dynamic>);
          }
        });
        addTearDown(sub2.cancel);
        await waitUntil(() => msgs2.any((m) => m['cmd'] == 'init'));

        final sw2 = Stopwatch()..start();
        final releaseFuture2 = ipcServer.releaseMediaFiles(['demo/test2.mp4']);
        await waitUntil(() => msgs2.any((m) => m['cmd'] == 'release_media'));

        final ws3 = await WebSocket.connect(
          'ws://127.0.0.1:${info.port}/?token=${info.token}',
        );
        addTearDown(() => ws3.close().catchError((Object _) {}));
        final msgs3 = <Map<String, dynamic>>[];
        final sub3 = ws3.listen((raw) {
          if (raw is String) {
            msgs3.add(jsonDecode(raw) as Map<String, dynamic>);
          }
        });
        addTearDown(sub3.cancel);

        await releaseFuture2.timeout(const Duration(milliseconds: 1000));
        sw2.stop();
        expect(sw2.elapsedMilliseconds, lessThan(1000));
        await waitUntil(() => msgs3.any((m) => m['cmd'] == 'init'));
      } catch (e) {
        bodyError = e;
      }
    }, (error, _) {
      zoneErrors.add(error);
    });

    expect(bodyError, isNull);
    expect(zoneErrors, isEmpty);
  });

  testWidgets(
      '悬浮窗隐藏命令后同帧排队 toggle_media_fullscreen_preview 不进入全屏且 navigationLocked 保持 false',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    const winChannel = MethodChannel('window_manager');
    var enterFullscreenCalls = 0;

    late Directory tmpDir;
    late Isar isar;
    late SettingsService settings;
    await tester.runAsync(() async {
      await _initIsarCoreForWidgetTest();
      tmpDir = await Directory.systemTemp.createTemp('gh_ovl_hide_fs_');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async {
        if (call.method == 'setFullScreen') {
          final args = call.arguments;
          final isFull =
              args is Map ? args['isFullScreen'] == true : args == true;
          if (isFull) enterFullscreenCalls++;
        }
        if (call.method == 'getBounds') {
          return <String, dynamic>{
            'x': 200.0,
            'y': 120.0,
            'width': 550.0,
            'height': 850.0,
          };
        }
        return null;
      });

      isar = await _openWidgetTestIsar(
        tmpDir,
        'ovl_hide_fs_${DateTime.now().microsecondsSinceEpoch}',
      );
      settings = SettingsService();
      await settings.init();
    });
    final ipcServer = OverlayIpcServer(
      isar: isar,
      settingsService: settings,
    );
    final overlayAppKey = GlobalKey<OverlayWindowAppState>();
    final overlayState = OverlayStateService();
    final isVisibleNotifier = ValueNotifier<bool>(true);

    overlayState.applyMapSnapshot(
      const OverlayMapSnapshot(
        mapId: 1,
        mapName: 'Mirage',
        layerId: 10,
        layerAssetPath: '',
        grenades: [
          OverlayGrenadeItem(
            id: 1,
            title: 'A1烟',
            type: GrenadeType.smoke,
            xRatio: 0.4,
            yRatio: 0.4,
            steps: [
              OverlayStepItem(
                stepIndex: 0,
                title: '瞄点',
                description: '对准窗框',
                medias: [
                  OverlayMediaItem(
                    localPath: 'missing_preview.png',
                    type: MediaType.image,
                    sortOrder: 0,
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );

    late OverlayIpcClient ipcClient;
    var clientCreated = false;
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: OverlayWindowApp(
            key: overlayAppKey,
            initialHotkeys: _createTestHotkeys(),
            overlayState: overlayState,
            isVisibleListenable: isVisibleNotifier,
            onClose: () async {},
            onMinimize: () async {},
          ),
        ),
      );
      await tester.pump();

      final receivedCmds = <String>[];
      final commandsHandled = <String>[];
      await tester.runAsync(() async {
        var desiredVisible = true;
        var visibilityQueue = Future<void>.value();
        Future<void> enqueueVisibilityOp(Future<void> Function() task) {
          final next = visibilityQueue.then((_) => task());
          visibilityQueue = next.catchError((Object _) {});
          return next;
        }

        final info = await ipcServer.startServerForTesting();
        ipcClient = OverlayIpcClient(port: info.port, token: info.token);
        clientCreated = true;
        await ipcClient.connectAndAwaitInit();
        ipcClient.onCommand = (cmd, _) async {
          receivedCmds.add(cmd);
          if (cmd == 'hide_overlay') {
            desiredVisible = false;
            await enqueueVisibilityOp(() async {
              isVisibleNotifier.value = false;
            });
            commandsHandled.add(cmd);
          } else if (cmd == 'toggle_media_fullscreen_preview') {
            await enqueueVisibilityOp(() async {
              if (!desiredVisible || !isVisibleNotifier.value) {
                commandsHandled.add('toggle_skipped');
                return;
              }
              await overlayAppKey.currentState?.overlayWindowKey.currentState
                  ?.toggleMediaFullscreenPreview();
              commandsHandled.add('toggle_executed');
            });
          }
        };

        ipcServer.sendCommand('hide_overlay');
        ipcServer.sendCommand('toggle_media_fullscreen_preview');
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (commandsHandled.length < 2) {
          if (DateTime.now().isAfter(deadline)) {
            throw TimeoutException(
              'Timed out waiting overlay commands: received=$receivedCmds handled=$commandsHandled',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });

      await tester.pump();
      expect(commandsHandled, equals(['hide_overlay', 'toggle_skipped']));
      expect(isVisibleNotifier.value, isFalse);
      expect(enterFullscreenCalls, 0);
      expect(overlayState.isFullscreenPreviewActive, isFalse);
      expect(overlayState.navigationLocked, isFalse);
      expect(find.byType(OverlayFullscreenPreview), findsNothing);

      await overlayAppKey.currentState!.overlayWindowKey.currentState!
          .toggleMediaFullscreenPreview();
      await tester.pump();
      expect(enterFullscreenCalls, 0);
      expect(overlayState.isFullscreenPreviewActive, isFalse);
      expect(overlayState.navigationLocked, isFalse);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        if (clientCreated) {
          await ipcClient.close();
        }
        await ipcServer.dispose();
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });
      overlayState.dispose();
      isVisibleNotifier.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, null);
    }
  });

  test(
      'OverlayIpcServer 与 OverlayIpcClient 收到畸形 JSON、非数字坐标帧及缺失 args 的 init 时不崩溃且立即拒绝 init',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await _initIsarCoreForWidgetTest();
    SharedPreferences.setMockInitialValues({});
    final tmpDir = await Directory.systemTemp.createTemp('gh_ovl_malformed_');
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
    final isar = await _openWidgetTestIsar(
      tmpDir,
      'ovl_malformed_${DateTime.now().microsecondsSinceEpoch}',
    );
    final settings = SettingsService();
    await settings.init();
    final ipcServer = OverlayIpcServer(
      isar: isar,
      settingsService: settings,
    );

    addTearDown(() async {
      await ipcServer.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, null);
      if (isar.isOpen) {
        await isar.close(deleteFromDisk: true);
      }
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    final zoneErrors = <Object>[];
    Object? bodyError;
    await runZonedGuarded(() async {
      try {
        // 1) 服务端接收畸形 JSON、非数字坐标/速度帧后仍可正常处理后续合法消息
        final info = await ipcServer.startServerForTesting();
        final ws = await WebSocket.connect(
          'ws://127.0.0.1:${info.port}/?token=${info.token}',
        );
        addTearDown(() => ws.close().catchError((Object _) {}));
        final serverMsgs = <String>[];
        final sub = ws.listen((raw) {
          if (raw is String) serverMsgs.add(raw);
        });
        addTearDown(sub.cancel);
        for (var i = 0; i < 100 && serverMsgs.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        ws.add('not-valid-json{');
        ws.add('[]');
        ws.add(jsonEncode({'event': 123, 'args': 'bad'}));
        ws.add(jsonEncode({
          'event': 'bounds_changed',
          'args': {'x': 'abc', 'y': 10},
        }));
        ws.add(jsonEncode({
          'event': 'nav_speed_changed',
          'args': {'speed': 'fast'},
        }));
        ws.add(jsonEncode({
          'event': 'media_released',
          'args': {'requestId': 'nan'},
        }));
        ws.add(jsonEncode({
          'event': 'bounds_changed',
          'args': {'x': 333, 'y': 222},
        }));
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await ipcServer.closeSocketQuietlyForTesting();
        expect(settings.getOverlayX(), 333.0);
        expect(settings.getOverlayY(), 222.0);

        // 2) 客户端对缺失 args 或畸形 JSON 的 init 立即抛错断连，不等 10s 超时
        var mode = 'missing_args';
        final mockServer =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => mockServer.close(force: true));
        WebSocket? serverWs;
        addTearDown(() async => serverWs?.close().catchError((Object _) {}));
        mockServer.listen((req) async {
          final socket = await WebSocketTransformer.upgrade(req);
          unawaited(socket.drain<void>());
          serverWs = socket;
          if (mode == 'missing_args') {
            socket.add(jsonEncode({'cmd': 'init'}));
          } else if (mode == 'bad_json') {
            socket.add('{not-json');
          } else {
            socket.add(jsonEncode({
              'cmd': 'init',
              'args': OverlayInitConfig(
                x: 10,
                y: 20,
                sizeIndex: 1,
                opacity: 0.9,
                navSpeedLevel: 2,
                useLegacyIcons: false,
                hotkeys: const {},
                mapSnapshot: null,
              ).toJson(),
            }));
          }
        });

        final missingArgsClient =
            OverlayIpcClient(port: mockServer.port, token: 't1');
        var disconnectedMissing = false;
        missingArgsClient.onDisconnected = () => disconnectedMissing = true;
        addTearDown(missingArgsClient.close);
        final swMissing = Stopwatch()..start();
        await expectLater(
          missingArgsClient.connectAndAwaitInit(),
          throwsA(isA<StateError>()),
        );
        swMissing.stop();
        expect(swMissing.elapsedMilliseconds, lessThan(1500));
        expect(disconnectedMissing, isTrue);

        mode = 'bad_json';
        final badJsonClient =
            OverlayIpcClient(port: mockServer.port, token: 't2');
        var disconnectedBadJson = false;
        badJsonClient.onDisconnected = () => disconnectedBadJson = true;
        addTearDown(badJsonClient.close);
        final swBad = Stopwatch()..start();
        await expectLater(
          badJsonClient.connectAndAwaitInit(),
          throwsA(isA<FormatException>()),
        );
        swBad.stop();
        expect(swBad.elapsedMilliseconds, lessThan(1500));
        expect(disconnectedBadJson, isTrue);

        mode = 'ok';
        final okClient = OverlayIpcClient(port: mockServer.port, token: 't3');
        addTearDown(okClient.close);
        final receivedCmds = <String>[];
        okClient.onCommand = (cmd, _) => receivedCmds.add(cmd);
        await okClient.connectAndAwaitInit();
        serverWs!.add('{broken-after-init');
        serverWs!.add('[]');
        serverWs!.add(jsonEncode({'cmd': 42}));
        serverWs!.add(jsonEncode({'cmd': 'next_step'}));
        for (var i = 0; i < 40 && receivedCmds.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(receivedCmds, equals(['next_step']));
      } catch (e) {
        bodyError = e;
      }
    }, (error, _) {
      zoneErrors.add(error);
    });

    expect(bodyError, isNull);
    expect(zoneErrors, isEmpty);
  });

  test(
      'OverlayIpcServer.closeSocketQuietlyForTesting 取消防抖器，快速与 50ms 后重连新客户端均不误推过期防抖快照',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await _initIsarCoreForWidgetTest();
    SharedPreferences.setMockInitialValues({});
    final tmpDir = await Directory.systemTemp.createTemp('gh_ovl_debounce_');
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
    final isar = await _openWidgetTestIsar(
      tmpDir,
      'ovl_debounce_${DateTime.now().microsecondsSinceEpoch}',
    );
    final settings = SettingsService();
    await settings.init();
    late GameMap map;
    late MapLayer layer;
    await isar.writeTxn(() async {
      map = GameMap(name: 'Mirage', backgroundPath: '');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      layer.map.value = map;
      await layer.map.save();
      map.layers.add(layer);
      await map.layers.save();
    });

    final ipcServer = OverlayIpcServer(
      isar: isar,
      settingsService: settings,
    );
    ipcServer.setActiveMap(map, layer);

    addTearDown(() async {
      await ipcServer.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, null);
      if (isar.isOpen) {
        await isar.close(deleteFromDisk: true);
      }
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    final info = await ipcServer.startServerForTesting();
    Future<void> waitInit(List<Map<String, dynamic>> msgs) async {
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (!msgs.any((m) => m['cmd'] == 'init')) {
        if (DateTime.now().isAfter(deadline)) {
          throw TimeoutException('Timed out waiting init');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    // 1) 写库触发防抖后立即静默断连，在防抖期内快速重连新客户端不误推过期快照
    final ws1 = await WebSocket.connect(
      'ws://127.0.0.1:${info.port}/?token=${info.token}',
    );
    addTearDown(() => ws1.close().catchError((Object _) {}));
    final msgs1 = <Map<String, dynamic>>[];
    final sub1 = ws1.listen((raw) {
      if (raw is String) msgs1.add(jsonDecode(raw) as Map<String, dynamic>);
    });
    addTearDown(sub1.cancel);
    await waitInit(msgs1);

    await isar.writeTxn(() async {
      final g = Grenade(
        title: '断连防抖道具1',
        type: GrenadeType.smoke,
        team: TeamType.t,
        xRatio: 0.2,
        yRatio: 0.2,
      );
      await isar.grenades.put(g);
      g.layer.value = layer;
      await g.layer.save();
    });
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await ipcServer.closeSocketQuietlyForTesting();

    final ws2 = await WebSocket.connect(
      'ws://127.0.0.1:${info.port}/?token=${info.token}',
    );
    addTearDown(() => ws2.close().catchError((Object _) {}));
    final msgs2 = <Map<String, dynamic>>[];
    final sub2 = ws2.listen((raw) {
      if (raw is String) msgs2.add(jsonDecode(raw) as Map<String, dynamic>);
    });
    addTearDown(sub2.cancel);
    await waitInit(msgs2);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(
      msgs2.where((m) => m['cmd'] == 'set_map_snapshot'),
      isEmpty,
    );

    // 2) 再次触发防抖后静默断连，等待 60ms（超过 50ms 防抖期）后重连同样无过期快照
    await isar.writeTxn(() async {
      final g = Grenade(
        title: '断连防抖道具2',
        type: GrenadeType.flash,
        team: TeamType.ct,
        xRatio: 0.6,
        yRatio: 0.6,
      );
      await isar.grenades.put(g);
      g.layer.value = layer;
      await g.layer.save();
    });
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await ipcServer.closeSocketQuietlyForTesting();
    await Future<void>.delayed(const Duration(milliseconds: 60));

    final ws3 = await WebSocket.connect(
      'ws://127.0.0.1:${info.port}/?token=${info.token}',
    );
    addTearDown(() => ws3.close().catchError((Object _) {}));
    final msgs3 = <Map<String, dynamic>>[];
    final sub3 = ws3.listen((raw) {
      if (raw is String) msgs3.add(jsonDecode(raw) as Map<String, dynamic>);
    });
    addTearDown(sub3.cancel);
    await waitInit(msgs3);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(
      msgs3.where((m) => m['cmd'] == 'set_map_snapshot'),
      isEmpty,
    );
  });

  group('第十三轮悬浮窗命令门禁与全屏尺寸补偿回归', () {
    testWidgets(
        'handleOverlayCommandForTesting 在隐藏态与 closing 态拦截交互指令并按态放行配置与媒体释放',
        (tester) async {
      const winChannel = MethodChannel('window_manager');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async {
        if (call.method == 'setSize') return true;
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
      });

      final tempDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('gh_ov_cmd_gate_'),
      );
      final mediaFile = File(p.join(tempDir!.path, 'gate_step.png'))
        ..writeAsBytesSync(const [1, 2, 3, 4]);
      addTearDown(() async {
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final receivedEvents = <Map<String, dynamic>>[];
      final ipcClient = _RecordingOverlayIpcClient(receivedEvents);
      addTearDown(ipcClient.close);

      final state = OverlayStateService();
      addTearDown(state.dispose);
      final initialSnapshot = OverlayMapSnapshot(
        mapId: 1,
        mapName: 'Mirage',
        layerId: 10,
        layerAssetPath: '',
        grenades: [
          OverlayGrenadeItem(
            id: 1,
            title: 'G1',
            type: GrenadeType.smoke,
            xRatio: 0.5,
            yRatio: 0.5,
            steps: [
              OverlayStepItem(
                stepIndex: 0,
                title: 'Step0',
                description: 'Desc0',
                medias: [
                  OverlayMediaItem(
                    localPath: mediaFile.path,
                    type: MediaType.image,
                    sortOrder: 0,
                  ),
                ],
              ),
              OverlayStepItem(
                stepIndex: 1,
                title: 'Step1',
                description: 'Desc1',
                medias: const [],
              ),
            ],
          ),
          const OverlayGrenadeItem(
            id: 2,
            title: 'G2',
            type: GrenadeType.smoke,
            xRatio: 0.5,
            yRatio: 0.5,
            steps: [
              OverlayStepItem(
                  stepIndex: 0, title: 'S0', description: 'D0', medias: []),
              OverlayStepItem(
                  stepIndex: 1, title: 'S1', description: 'D1', medias: []),
            ],
          ),
        ],
      );
      state.applyMapSnapshot(initialSnapshot);
      state.nextGrenade();
      expect(state.currentClusterIndex, 1);

      var togglePlayCalls = 0;
      state.setVideoTogglePlayPauseCallback(() => togglePlayCalls++);

      final overlayAppKey = GlobalKey<OverlayWindowAppState>();
      final isVisibleNotifier = ValueNotifier<bool>(true);
      addTearDown(isVisibleNotifier.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: OverlayWindowApp(
            key: overlayAppKey,
            initialHotkeys: _createTestHotkeys(),
            overlayState: state,
            isVisibleListenable: isVisibleNotifier,
            onClose: () async {},
            onMinimize: () async {},
          ),
        ),
      );
      await tester.pump();

      var desiredVisible = false;
      var closing = false;
      isVisibleNotifier.value = false;
      await tester.pump();

      Future<void> dispatch(String cmd, [Map<String, dynamic>? args]) {
        return handleOverlayCommandForTesting(
          command: cmd,
          cmdArgs: args,
          client: ipcClient,
          overlayState: state,
          overlayAppKey: overlayAppKey,
          showOverlay: () async {},
          hideOverlay: ({bool notifyMain = false}) async {},
          closeOverlayProcess: () async {},
          enqueueVisibilityOp: (task) => task(),
          blocksDirectionalNavigation: () => false,
          isClosing: () => closing,
          isDesiredVisible: () => desiredVisible,
          isOverlayVisibleNotifier: isVisibleNotifier,
        );
      }

      var releaseHandleCalls = 0;
      MediaHandleService.register('gate-handle', mediaFile.path, () async {
        releaseHandleCalls++;
      });
      addTearDown(() => MediaHandleService.unregister('gate-handle'));

      // 1) 隐藏态下先注入导航方向再发交互指令，验证全部拦截且 start_navigation 清理残留导航
      state.startNavigation(NavigationDirection.left, useHeartbeat: false);
      expect(state.activeNavigationDirections, isNotEmpty);

      await dispatch('prev_grenade');
      await dispatch('next_step');
      await dispatch('toggle_play_pause');
      await dispatch('start_navigation', {'direction': 'up'});
      await dispatch('increase_nav_speed');
      await dispatch('scroll_down');

      expect(state.currentClusterIndex, 1);
      expect(state.currentStepIndex, 0);
      expect(togglePlayCalls, 0);
      expect(state.activeNavigationDirections, isEmpty);
      expect(state.navSpeedLevel, 3);
      expect(receivedEvents.where((e) => e['event'] == 'nav_speed_changed'),
          isEmpty);

      // 隐藏态放行配置同步与媒体释放回执
      const updatedSnapshot = OverlayMapSnapshot(
        mapId: 2,
        mapName: 'Inferno',
        layerId: 20,
        layerAssetPath: '',
        grenades: [],
      );
      await dispatch('set_map_snapshot', updatedSnapshot.toJson());
      await dispatch('update_opacity', {'opacity': 0.45});
      await dispatch('update_size', {'sizeIndex': 2});
      await tester.runAsync(() => dispatch('release_media', {
            'requestId': 101,
            'paths': [mediaFile.path],
          }));
      expect(state.mapName, 'Inferno');
      expect(state.overlayOpacity, closeTo(0.45, 0.001));
      expect(state.overlaySizeIndex, 2);
      expect(releaseHandleCalls, 1);
      expect(
        receivedEvents.any((e) =>
            e['event'] == 'media_released' && e['args']?['requestId'] == 101),
        isTrue,
      );

      // 2) closing 态下交互与配置同步均拦截，仅 release_media 正常回执
      state.applyMapSnapshot(initialSnapshot);
      state.nextGrenade();
      desiredVisible = true;
      isVisibleNotifier.value = true;
      closing = true;
      await tester.pump();
      state.startNavigation(NavigationDirection.right, useHeartbeat: false);

      await dispatch('prev_grenade');
      await dispatch('next_step');
      await dispatch('toggle_play_pause');
      await dispatch('start_navigation', {'direction': 'down'});
      await dispatch('increase_nav_speed');
      await dispatch('scroll_down');
      await dispatch('set_map_snapshot', updatedSnapshot.toJson());
      await dispatch('update_opacity', {'opacity': 0.2});
      await dispatch('update_size', {'sizeIndex': 0});

      expect(state.currentClusterIndex, 1);
      expect(state.currentStepIndex, 0);
      expect(togglePlayCalls, 0);
      expect(state.activeNavigationDirections, isEmpty);
      expect(state.navSpeedLevel, 3);
      expect(state.mapName, 'Mirage');
      expect(state.overlayOpacity, closeTo(0.45, 0.001));
      expect(state.overlaySizeIndex, 2);

      await tester.runAsync(() => dispatch('release_media', {
            'requestId': 202,
            'paths': [mediaFile.path],
          }));
      expect(releaseHandleCalls, 2);
      expect(
        receivedEvents.any((e) =>
            e['event'] == 'media_released' && e['args']?['requestId'] == 202),
        isTrue,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('OverlayWindow 全屏预览退出挂起及入屏失败回滚期间并发 update_size 自动补偿对齐新尺寸',
        (tester) async {
      const winChannel = MethodChannel('window_manager');
      final setSizeCalls = <Size>[];
      var isFullScreen = false;
      var throwOnEnterFullscreen = false;
      Completer<void>? setBoundsGate;
      Completer<void>? setBoundsEntered;
      Completer<void>? enterFullscreenGate;
      Completer<void>? enterFullscreenEntered;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async {
        final args = call.arguments as Map<dynamic, dynamic>?;
        switch (call.method) {
          case 'getBounds':
            return {'x': 100.0, 'y': 100.0, 'width': 320.0, 'height': 480.0};
          case 'isFullScreen':
            return isFullScreen;
          case 'setFullScreen':
            final next = args?['isFullScreen'] == true;
            if (next && enterFullscreenGate != null) {
              final gate = enterFullscreenGate!;
              enterFullscreenGate = null;
              if (enterFullscreenEntered != null &&
                  !enterFullscreenEntered.isCompleted) {
                enterFullscreenEntered.complete();
              }
              await gate.future;
            }
            if (next && throwOnEnterFullscreen) {
              throw PlatformException(code: 'enter_fullscreen_failed');
            }
            isFullScreen = next;
            return true;
          case 'setBounds':
            if (setBoundsGate != null) {
              final gate = setBoundsGate!;
              setBoundsGate = null;
              if (setBoundsEntered != null && !setBoundsEntered.isCompleted) {
                setBoundsEntered.complete();
              }
              await gate.future;
            }
            final bw = (args?['width'] as num?)?.toDouble();
            final bh = (args?['height'] as num?)?.toDouble();
            if (bw != null && bh != null) {
              setSizeCalls.add(Size(bw, bh));
            }
            return true;
          case 'setSize':
            final w = (args?['width'] as num).toDouble();
            final h = (args?['height'] as num).toDouble();
            setSizeCalls.add(Size(w, h));
            return true;
          default:
            return null;
        }
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
      });

      final tempDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('gh_ov_fs_comp_'),
      );
      final imgFile = File(p.join(tempDir!.path, 'fs_preview.png'))
        ..writeAsBytesSync(const [1, 2, 3]);
      addTearDown(() async {
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final state = OverlayStateService();
      addTearDown(state.dispose);
      state.applyMapSnapshot(
        OverlayMapSnapshot(
          mapId: 1,
          mapName: 'Mirage',
          layerId: 10,
          layerAssetPath: '',
          grenades: [
            OverlayGrenadeItem(
              id: 1,
              title: 'G1',
              type: GrenadeType.smoke,
              xRatio: 0.5,
              yRatio: 0.5,
              steps: [
                OverlayStepItem(
                  stepIndex: 0,
                  title: 'Step0',
                  description: 'Desc0',
                  medias: [
                    OverlayMediaItem(
                      localPath: imgFile.path,
                      type: MediaType.image,
                      sortOrder: 0,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      );

      final overlayKey = GlobalKey<OverlayWindowState>();
      await tester.pumpWidget(
        _wrapOverlayApp(
          overlayKey: overlayKey,
          overlayState: state,
          hotkeys: _createTestHotkeys(),
        ),
      );
      await tester.pump();

      // 1) 进入全屏后触发退出，挂起在 setBounds 期间并发 update_size 到索引 2
      await overlayKey.currentState!.toggleMediaFullscreenPreview();
      await tester.pump();
      expect(state.isFullscreenPreviewActive, isTrue);

      final sbGate = Completer<void>();
      setBoundsGate = sbGate;
      setBoundsEntered = Completer<void>();
      setSizeCalls.clear();
      var exitDone = false;
      unawaited(
        overlayKey.currentState!
            .toggleMediaFullscreenPreview()
            .whenComplete(() => exitDone = true),
      );
      for (var i = 0; i < 40 && !setBoundsEntered.isCompleted; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(setBoundsEntered.isCompleted, isTrue);

      await handleOverlayCommandForTesting(
        command: 'update_size',
        cmdArgs: const {'sizeIndex': 2},
        overlayState: state,
        enqueueVisibilityOp: (task) => task(),
        isClosing: () => false,
        isDesiredVisible: () => true,
      );
      sbGate.complete();
      for (var i = 0; i < 40 && !exitDone; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(exitDone, isTrue);

      final expectedSize2 = SettingsService.calculateSizePixels(2);
      expect(setSizeCalls, contains(Size(expectedSize2.$1, expectedSize2.$2)));

      // 2) 进入全屏失败回滚挂起期间并发 update_size 到索引 0，验证失败回滚后自动补偿为索引 0 尺寸
      setBoundsGate = null;
      setBoundsEntered = null;
      setSizeCalls.clear();
      throwOnEnterFullscreen = true;
      final efGate = Completer<void>();
      enterFullscreenGate = efGate;
      enterFullscreenEntered = Completer<void>();

      var failEnterDone = false;
      unawaited(
        overlayKey.currentState!
            .toggleMediaFullscreenPreview()
            .whenComplete(() => failEnterDone = true),
      );
      for (var i = 0; i < 40 && !enterFullscreenEntered.isCompleted; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(enterFullscreenEntered.isCompleted, isTrue);
      await handleOverlayCommandForTesting(
        command: 'update_size',
        cmdArgs: const {'sizeIndex': 0},
        overlayState: state,
        enqueueVisibilityOp: (task) => task(),
        isClosing: () => false,
        isDesiredVisible: () => true,
      );
      efGate.complete();
      for (var i = 0; i < 40 && !failEnterDone; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(failEnterDone, isTrue);

      final expectedSize0 = SettingsService.calculateSizePixels(0);
      expect(setSizeCalls, contains(Size(expectedSize0.$1, expectedSize0.$2)));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'OverlayWindow 在 didUpdateWidget 切换 overlayState 解绑重绑、隐藏退出全屏及异步进屏不可见回退',
        (tester) async {
      const winChannel = MethodChannel('window_manager');
      final setFullScreenCalls = <bool>[];
      Completer<void>? enterFullscreenGate;
      Completer<void>? enterFullscreenEntered;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async {
        final args = call.arguments as Map<dynamic, dynamic>?;
        switch (call.method) {
          case 'getBounds':
            return {'x': 100.0, 'y': 100.0, 'width': 320.0, 'height': 480.0};
          case 'isFullScreen':
            return false;
          case 'setFullScreen':
            final next = args?['isFullScreen'] == true;
            setFullScreenCalls.add(next);
            if (next && enterFullscreenGate != null) {
              final gate = enterFullscreenGate!;
              enterFullscreenGate = null;
              if (enterFullscreenEntered != null &&
                  !enterFullscreenEntered.isCompleted) {
                enterFullscreenEntered.complete();
              }
              await gate.future;
            }
            return true;
          case 'setBounds':
          case 'setSize':
            return true;
          default:
            return null;
        }
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
      });

      final tempDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('gh_ov_rebind_fs_'),
      );
      final imgFile = File(p.join(tempDir!.path, 'rebind_fs.png'))
        ..writeAsBytesSync(const [1, 2, 3]);
      addTearDown(() async {
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final stateA = OverlayStateService();
      final stateB = OverlayStateService();
      addTearDown(() {
        stateA.dispose();
        stateB.dispose();
      });

      OverlayMapSnapshot makeSnap(String title) => OverlayMapSnapshot(
            mapId: 1,
            mapName: 'Mirage',
            layerId: 10,
            layerAssetPath: '',
            grenades: [
              OverlayGrenadeItem(
                id: 1,
                title: title,
                type: GrenadeType.smoke,
                xRatio: 0.5,
                yRatio: 0.5,
                steps: [
                  OverlayStepItem(
                    stepIndex: 0,
                    title: 'Step0',
                    description: 'Desc0',
                    medias: [
                      OverlayMediaItem(
                        localPath: imgFile.path,
                        type: MediaType.image,
                        sortOrder: 0,
                      ),
                    ],
                  ),
                ],
              ),
            ],
          );

      stateA.applyMapSnapshot(makeSnap('道具A'));
      stateB.applyMapSnapshot(makeSnap('道具B'));

      var currentState = stateA;
      var visible = true;
      final overlayKey = GlobalKey<OverlayWindowState>();
      late StateSetter rebuildHost;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) {
                rebuildHost = setState;
                return OverlayWindow(
                  key: overlayKey,
                  initialHotkeys: _createTestHotkeys(),
                  overlayState: currentState,
                  isVisible: visible,
                  onClose: () async {},
                  onMinimize: () async {},
                  onStartDrag: () async {},
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('道具A'), findsOneWidget);

      // 1) didUpdateWidget 切换 overlayState 后解绑 stateA 并重绑 stateB
      rebuildHost(() => currentState = stateB);
      await tester.pump();
      expect(find.text('道具B'), findsOneWidget);

      stateA.applyMapSnapshot(makeSnap('旧状态突变'));
      await tester.pump();
      expect(find.text('旧状态突变'), findsNothing);
      expect(find.text('道具B'), findsOneWidget);

      stateB.applyMapSnapshot(makeSnap('新状态刷新'));
      await tester.pump();
      expect(find.text('新状态刷新'), findsOneWidget);

      // 2) 全屏状态下将 isVisible 切为 false 时主动退出全屏预览
      await overlayKey.currentState!.toggleMediaFullscreenPreview();
      await tester.pump();
      expect(stateB.isFullscreenPreviewActive, isTrue);

      rebuildHost(() => visible = false);
      await tester.pump();
      for (var i = 0; i < 20 && stateB.isFullscreenPreviewActive; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(stateB.isFullscreenPreviewActive, isFalse);

      // 3) 异步等待 setFullScreen(true) 期间 isVisible 变 false 时立即回退 setFullScreen(false)
      rebuildHost(() => visible = true);
      await tester.pump();
      setFullScreenCalls.clear();
      final gate = Completer<void>();
      enterFullscreenGate = gate;
      enterFullscreenEntered = Completer<void>();
      var enterDone = false;
      unawaited(
        overlayKey.currentState!
            .toggleMediaFullscreenPreview()
            .whenComplete(() => enterDone = true),
      );
      for (var i = 0; i < 40 && !enterFullscreenEntered.isCompleted; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(enterFullscreenEntered.isCompleted, isTrue);

      rebuildHost(() => visible = false);
      await tester.pump();
      gate.complete();
      for (var i = 0; i < 40 && !enterDone; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(enterDone, isTrue);
      expect(setFullScreenCalls, [true, false]);
      expect(stateB.isFullscreenPreviewActive, isFalse);
      expect(tester.takeException(), isNull);
    });

    test('OverlayVisibilityCoordinator 重复关闭与 hide 抢占 show 均最终隐藏并精确补发 hidden',
        () async {
      // 路径 A：可见状态下首次 hideOverlay 挂起于 hideNativeOverlay，期间再次 hideOverlay 后仍补发 hidden
      final isVisibleA = ValueNotifier<bool>(true);
      addTearDown(isVisibleA.dispose);
      final hideGate = Completer<void>();
      final hideEntered = Completer<void>();
      var hiddenEventsA = 0;
      late final OverlayVisibilityCoordinator coordA;
      coordA = OverlayVisibilityCoordinator(
        isVisibleNotifier: isVisibleA,
        hideNativeOverlay: () async {
          if (!hideEntered.isCompleted) hideEntered.complete();
          await hideGate.future;
        },
        sendHiddenEvent: () => hiddenEventsA++,
      );

      final firstHide = coordA.hideOverlay(notifyMain: true);
      await hideEntered.future;
      final secondHide = coordA.hideOverlay(notifyMain: true);
      hideGate.complete();
      await Future.wait([firstHide, secondHide]);
      expect(isVisibleA.value, isFalse);
      expect(coordA.desiredVisible, isFalse);
      expect(hiddenEventsA, greaterThanOrEqualTo(1));

      // 路径 B：不可见状态下 showOverlay 入队挂起于前置任务期间被 hideOverlay(notifyMain: true) 抢占，最终隐藏且精确补发 1 次 hidden
      final isVisibleB = ValueNotifier<bool>(false);
      addTearDown(isVisibleB.dispose);
      final queueGate = Completer<void>();
      var showNativeCalls = 0;
      var hiddenEventsB = 0;
      final coordB = OverlayVisibilityCoordinator(
        isVisibleNotifier: isVisibleB,
        showNativeOverlay: () async => showNativeCalls++,
        sendHiddenEvent: () => hiddenEventsB++,
      );
      final blockerTask = coordB.enqueueVisibilityOp(() => queueGate.future);
      final pendingShow = coordB.showOverlay();
      final preemptHide = coordB.hideOverlay(notifyMain: true);
      queueGate.complete();
      await Future.wait([blockerTask, pendingShow, preemptHide]);
      expect(isVisibleB.value, isFalse);
      expect(coordB.desiredVisible, isFalse);
      expect(showNativeCalls, 0);
      expect(hiddenEventsB, 1);
    });

    testWidgets('OverlayFooter 空步骤时显示 0/0 而非 1/0', (tester) async {
      const emptyStepGrenade = OverlayGrenadeItem(
        id: 1,
        title: '无步骤道具',
        type: GrenadeType.smoke,
        xRatio: 0.5,
        yRatio: 0.5,
        steps: [],
      );
      const oneStepGrenade = OverlayGrenadeItem(
        id: 2,
        title: '单步骤道具',
        type: GrenadeType.flash,
        xRatio: 0.5,
        yRatio: 0.5,
        steps: [
          OverlayStepItem(
            stepIndex: 0,
            title: '投掷点',
            description: '站位描述',
            medias: [],
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                OverlayFooter(
                  hasMap: true,
                  currentGrenade: emptyStepGrenade,
                  clusterIndex: 0,
                  clusterTotal: 2,
                  currentStepIndex: 0,
                  hotkeys: _createTestHotkeys(),
                  onPrevGrenade: () {},
                  onNextGrenade: () {},
                  onPrevStep: () {},
                  onNextStep: () {},
                ),
                OverlayFooter(
                  hasMap: true,
                  currentGrenade: oneStepGrenade,
                  clusterIndex: 1,
                  clusterTotal: 2,
                  currentStepIndex: 0,
                  hotkeys: _createTestHotkeys(),
                  onPrevGrenade: () {},
                  onNextGrenade: () {},
                  onPrevStep: () {},
                  onNextStep: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('步骤 0/0'), findsOneWidget);
      expect(find.textContaining('1/0'), findsNothing);
      expect(find.text('投掷点 1/1'), findsOneWidget);
    });

    testWidgets('bindOverlayClientWhenMounted 等待首帧挂载就绪后再绑定指令并发送 ready，早期指令不丢失',
        (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const winChannel = MethodChannel('window_manager');
      final setFullScreenCalls = <bool>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async {
        final args = call.arguments as Map<dynamic, dynamic>?;
        switch (call.method) {
          case 'getBounds':
            return {'x': 100.0, 'y': 100.0, 'width': 320.0, 'height': 480.0};
          case 'isFullScreen':
            return false;
          case 'setFullScreen':
            setFullScreenCalls.add(args?['isFullScreen'] == true);
            return true;
          case 'setBounds':
          case 'setSize':
            return true;
          default:
            return null;
        }
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
      });

      late Directory tmpDir;
      late Isar isar;
      late SettingsService settings;
      late File imgFile;
      await tester.runAsync(() async {
        await _initIsarCoreForWidgetTest();
        tmpDir = await Directory.systemTemp.createTemp('gh_ov_mount_race_');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
        isar = await _openWidgetTestIsar(
          tmpDir,
          'ovl_mount_race_${DateTime.now().microsecondsSinceEpoch}',
        );
        settings = SettingsService();
        await settings.init();
        imgFile = File(p.join(tmpDir.path, 'mount_race.png'))
          ..writeAsBytesSync(const [1, 2, 3]);
      });

      final ipcServer = OverlayIpcServer(
        isar: isar,
        settingsService: settings,
      );
      final overlayAppKey = GlobalKey<OverlayWindowAppState>();
      final overlayState = OverlayStateService();
      final isVisibleNotifier = ValueNotifier<bool>(true);
      final sentEvents = <Map<String, dynamic>>[];
      late _RecordingOverlayIpcClient ipcClient;
      var clientCreated = false;

      overlayState.applyMapSnapshot(
        OverlayMapSnapshot(
          mapId: 1,
          mapName: 'Mirage',
          layerId: 10,
          layerAssetPath: '',
          grenades: [
            OverlayGrenadeItem(
              id: 1,
              title: 'A1烟',
              type: GrenadeType.smoke,
              xRatio: 0.4,
              yRatio: 0.4,
              steps: [
                OverlayStepItem(
                  stepIndex: 0,
                  title: '瞄点',
                  description: '对准窗框',
                  medias: [
                    OverlayMediaItem(
                      localPath: imgFile.path,
                      type: MediaType.image,
                      sortOrder: 0,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      );

      try {
        await tester.runAsync(() async {
          final info = await ipcServer.startServerForTesting();
          ipcClient = _RecordingOverlayIpcClient(
            sentEvents,
            port: info.port,
            token: info.token,
          );
          clientCreated = true;
          await ipcClient.connectAndAwaitInit();
        });

        final handledCommands = <String>[];
        final bindFuture = bindOverlayClientWhenMounted(
          client: ipcClient,
          overlayAppKey: overlayAppKey,
          onCommand: (command, cmdArgs) async {
            handledCommands.add(command);
            await handleOverlayCommandForTesting(
              command: command,
              cmdArgs: cmdArgs,
              client: ipcClient,
              overlayState: overlayState,
              overlayAppKey: overlayAppKey,
              isOverlayVisibleNotifier: isVisibleNotifier,
            );
          },
        );

        final updatedHotkeys = _createTestHotkeys(
          decreaseSpeedKey: LogicalKeyboardKey.f9,
          increaseSpeedKey: LogicalKeyboardKey.f10,
          fullscreenKey: LogicalKeyboardKey.f11,
        );
        final encodedHotkeys = {
          for (final entry in updatedHotkeys.entries)
            entry.key.name: entry.value.toJson(),
        };

        // 在首帧挂载前下发依赖组件树状态的指令，验证其入队等待而不被提前回放丢弃
        await tester.runAsync(() async {
          ipcServer.sendCommand('reload_hotkeys', {'hotkeys': encodedHotkeys});
          ipcServer.sendCommand('scroll_down');
          ipcServer.sendCommand('toggle_media_fullscreen_preview');
          await Future<void>.delayed(const Duration(milliseconds: 60));
        });

        expect(overlayAppKey.currentState, isNull);
        expect(ipcClient.onCommand, isNull);
        expect(sentEvents.where((e) => e['event'] == 'ready'), isEmpty);
        expect(handledCommands, isEmpty);
        expect(overlayState.isFullscreenPreviewActive, isFalse);

        await tester.pumpWidget(
          MaterialApp(
            home: OverlayWindowApp(
              key: overlayAppKey,
              initialHotkeys: _createTestHotkeys(),
              overlayState: overlayState,
              isVisibleListenable: isVisibleNotifier,
              onClose: () async {},
              onMinimize: () async {},
            ),
          ),
        );
        await tester.pump();
        await bindFuture;
        for (var i = 0; i < 20 && handledCommands.length < 3; i++) {
          await tester.pump(const Duration(milliseconds: 10));
        }
        await tester.pump();

        expect(overlayAppKey.currentState?.overlayWindowKey.currentState,
            isNotNull);
        expect(ipcClient.onCommand, isNotNull);
        expect(
          sentEvents.where((e) => e['event'] == 'ready').length,
          1,
        );
        expect(
          handledCommands,
          equals([
            'reload_hotkeys',
            'scroll_down',
            'toggle_media_fullscreen_preview',
          ]),
        );
        expect(overlayState.isFullscreenPreviewActive, isTrue);
        expect(setFullScreenCalls, equals([true]));

        // 退出全屏后校验挂载前到达的 reload_hotkeys 已生效更新界面热键提示
        await overlayAppKey.currentState!.overlayWindowKey.currentState!
            .toggleMediaFullscreenPreview();
        await tester.pump();
        expect(find.text('速度:3/5 (F9/F10)'), findsOneWidget);
        expect(find.textContaining('F11 全屏'), findsOneWidget);

        // 首帧挂载前若已进入关闭态，则中止绑定并跳过发送 ready
        final disposedEvents = <Map<String, dynamic>>[];
        final disposedClient = _RecordingOverlayIpcClient(disposedEvents);
        addTearDown(disposedClient.close);
        final neverMountedKey = GlobalKey<OverlayWindowAppState>();
        var closing = false;
        final abortedBind = bindOverlayClientWhenMounted(
          client: disposedClient,
          overlayAppKey: neverMountedKey,
          onCommand: (_, __) async {},
          isDisposed: () => closing,
        );
        closing = true;
        await tester.pump();
        await abortedBind;
        expect(disposedClient.onCommand, isNull);
        expect(disposedEvents, isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (clientCreated) {
            await ipcClient.close();
          }
          await ipcServer.dispose();
          if (isar.isOpen) {
            await isar.close(deleteFromDisk: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
        overlayState.dispose();
        isVisibleNotifier.dispose();
      }
    });

    testWidgets(
        'framesEnabled 为 false 隐藏态下 bindOverlayClientWhenMounted 仍完成挂载并发送 ready',
        (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final overlayAppKey = GlobalKey<OverlayWindowAppState>();
      final overlayState = OverlayStateService();
      final isVisibleNotifier = ValueNotifier<bool>(true);
      final showAppNotifier = ValueNotifier<bool>(false);
      final sentEvents = <Map<String, dynamic>>[];
      final ipcClient = _RecordingOverlayIpcClient(sentEvents);
      addTearDown(() async {
        await ipcClient.close();
        overlayState.dispose();
        isVisibleNotifier.dispose();
        showAppNotifier.dispose();
      });

      overlayState.applyMapSnapshot(
        const OverlayMapSnapshot(
          mapId: 1,
          mapName: 'Mirage',
          layerId: 10,
          layerAssetPath: '',
          grenades: [
            OverlayGrenadeItem(
              id: 1,
              title: 'A1烟',
              type: GrenadeType.smoke,
              xRatio: 0.4,
              yRatio: 0.4,
              steps: [
                OverlayStepItem(
                  stepIndex: 0,
                  title: '瞄点',
                  description: '对准窗框',
                  medias: [],
                ),
              ],
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ValueListenableBuilder<bool>(
            valueListenable: showAppNotifier,
            builder: (context, showApp, _) {
              if (!showApp) {
                return const SizedBox.shrink();
              }
              return OverlayWindowApp(
                key: overlayAppKey,
                initialHotkeys: _createTestHotkeys(),
                overlayState: overlayState,
                isVisibleListenable: isVisibleNotifier,
                onClose: () async {},
                onMinimize: () async {},
              );
            },
          ),
        ),
      );

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      addTearDown(() {
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      });
      expect(tester.binding.framesEnabled, isFalse);

      var bindCompleted = false;
      final bindFuture = bindOverlayClientWhenMounted(
        client: ipcClient,
        overlayAppKey: overlayAppKey,
        onCommand: (_, __) async {},
      ).then((_) {
        bindCompleted = true;
      });

      // 隐藏态触发重建时需不依赖 scheduleFrame() 即可完成首帧挂载绑定
      showAppNotifier.value = true;
      for (var i = 0; i < 10 && !bindCompleted; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      await bindFuture;

      expect(bindCompleted, isTrue);
      expect(
          overlayAppKey.currentState?.overlayWindowKey.currentState, isNotNull);
      expect(ipcClient.onCommand, isNotNull);
      expect(sentEvents.where((e) => e['event'] == 'ready').length, 1);

      final updatedHotkeys = _createTestHotkeys(
        decreaseSpeedKey: LogicalKeyboardKey.f7,
        increaseSpeedKey: LogicalKeyboardKey.f8,
        fullscreenKey: LogicalKeyboardKey.f12,
      );
      overlayAppKey.currentState!.applyHotkeys(updatedHotkeys);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(tester.binding.framesEnabled, isTrue);
      await tester.pump();
      expect(find.text('速度:3/5 (F7/F8)'), findsOneWidget);
      expect(find.textContaining('F12 全屏'), findsOneWidget);
      isVisibleNotifier.value = false;
      await tester.pump();
      isVisibleNotifier.value = true;
      await tester.pump();
      expect(find.text('速度:3/5 (F7/F8)'), findsOneWidget);
      expect(find.textContaining('F12 全屏'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  group('R5-UI 500px 窄悬浮窗文本防溢出回归测试', () {
    testWidgets('R5-UI-03 OverlayTitleBar 在 500px 窄窗下长地图名与长热键单行截断不溢出',
        (tester) async {
      const longMapName = '这是一个非常非常长的地图名称用于测试窄悬浮窗截断';
      const longGrenadeTitle = '这是一颗超级超级长的投掷物标题用于在窄窗中验证弹性截断';
      final longHotkeys = _createTestHotkeys()
        ..[HotkeyAction.decreaseNavSpeed] = HotkeyConfig(
          key: LogicalKeyboardKey.numpadSubtract,
          modifiers: {
            LogicalKeyboardKey.control,
            LogicalKeyboardKey.alt,
            LogicalKeyboardKey.shift,
            LogicalKeyboardKey.meta,
          },
        )
        ..[HotkeyAction.increaseNavSpeed] = HotkeyConfig(
          key: LogicalKeyboardKey.numpadAdd,
          modifiers: {
            LogicalKeyboardKey.control,
            LogicalKeyboardKey.alt,
            LogicalKeyboardKey.shift,
            LogicalKeyboardKey.meta,
          },
        );
      final decreaseLabel =
          overlayHotkeyLabel(longHotkeys, HotkeyAction.decreaseNavSpeed);
      final increaseLabel =
          overlayHotkeyLabel(longHotkeys, HotkeyAction.increaseNavSpeed);
      final expectedSpeedText = '速度:3/5 ($decreaseLabel/$increaseLabel)';

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 496,
                child: OverlayTitleBar(
                  mapName: longMapName,
                  grenadeTitle: longGrenadeTitle,
                  navSpeedLevel: 3,
                  activeFilters: const {GrenadeType.smoke},
                  hotkeys: longHotkeys,
                  onStartDrag: () {},
                  onClose: () {},
                  onToggleFilter: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      final mapFinder = find.text(longMapName);
      final titleFinder = find.text(longGrenadeTitle);
      final speedFinder = find.text(expectedSpeedText);
      expect(mapFinder, findsOneWidget);
      expect(titleFinder, findsOneWidget);
      expect(speedFinder, findsOneWidget);

      final mapText = tester.widget<Text>(mapFinder);
      final titleText = tester.widget<Text>(titleFinder);
      final speedText = tester.widget<Text>(speedFinder);
      expect(mapText.maxLines, 1);
      expect(mapText.overflow, TextOverflow.ellipsis);
      expect(titleText.maxLines, 1);
      expect(titleText.overflow, TextOverflow.ellipsis);
      expect(speedText.maxLines, 1);
      expect(speedText.overflow, TextOverflow.ellipsis);
      expect(
          tester.getRect(find.byType(OverlayTitleBar)).right <= 496.0, isTrue);

      // 常规短地图名与常规热键在 500px 宽度下应完整显示而不被截断
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 500,
                child: OverlayTitleBar(
                  mapName: 'Mirage',
                  grenadeTitle: 'A1烟',
                  navSpeedLevel: 3,
                  activeFilters: const {GrenadeType.smoke},
                  hotkeys: _createTestHotkeys(),
                  onStartDrag: () {},
                  onClose: () {},
                  onToggleFilter: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('Mirage'), findsOneWidget);
      expect(find.text('速度:3/5 (-/=)'), findsOneWidget);
    });

    testWidgets('R5-UI-02 OverlayFooter 在 500px 窄窗下长步骤名截断不溢出', (tester) async {
      const longStepTitle = '这是一个非常非常非常长的投掷步骤名称用于在500像素窄悬浮窗中验证截断不溢出';
      const longStepGrenade = OverlayGrenadeItem(
        id: 10,
        title: '长步骤测试道具',
        type: GrenadeType.smoke,
        xRatio: 0.5,
        yRatio: 0.5,
        steps: [
          OverlayStepItem(
            stepIndex: 0,
            title: longStepTitle,
            description: '站位描述',
            medias: [],
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 500,
                child: OverlayFooter(
                  hasMap: true,
                  currentGrenade: longStepGrenade,
                  clusterIndex: 0,
                  clusterTotal: 12,
                  currentStepIndex: 0,
                  hotkeys: _createTestHotkeys(),
                  onPrevGrenade: () {},
                  onNextGrenade: () {},
                  onPrevStep: () {},
                  onNextStep: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      final grenadeFinder = find.text('道具 1/12');
      final stepFinder = find.text('$longStepTitle 1/1');
      expect(grenadeFinder, findsOneWidget);
      expect(stepFinder, findsOneWidget);

      final stepText = tester.widget<Text>(stepFinder);
      expect(stepText.maxLines, 1);
      expect(stepText.overflow, TextOverflow.ellipsis);
      expect(
        tester.getTopRight(grenadeFinder).dx <=
            tester.getTopLeft(stepFinder).dx,
        isTrue,
      );
      expect(tester.getRect(find.byType(OverlayFooter)).right <= 500.0, isTrue);
    });
  });

  group('第八轮 OVL-01 start_navigation IPC isRepeat 透传回归', () {
    testWidgets(
        'handleOverlayCommandForTesting 将 start_navigation 的 isRepeat 透传并拦截已被反向键取消的连发心跳',
        (tester) async {
      final state = OverlayStateService();
      addTearDown(state.dispose);
      state.applyMapSnapshot(
        const OverlayMapSnapshot(
          mapId: 1,
          mapName: 'Mirage',
          layerId: 10,
          layerAssetPath: '',
          grenades: [],
        ),
      );

      final isVisibleNotifier = ValueNotifier<bool>(true);
      addTearDown(isVisibleNotifier.dispose);
      final overlayAppKey = GlobalKey<OverlayWindowAppState>();
      final ipcClient = OverlayIpcClient(port: 0, token: 'test');

      Future<void> dispatch(String cmd, [Map<String, dynamic>? args]) {
        return handleOverlayCommandForTesting(
          command: cmd,
          cmdArgs: args,
          client: ipcClient,
          overlayState: state,
          overlayAppKey: overlayAppKey,
          showOverlay: () async {},
          hideOverlay: ({bool notifyMain = false}) async {},
          closeOverlayProcess: () async {},
          enqueueVisibilityOp: (task) => task(),
          blocksDirectionalNavigation: () => false,
          isClosing: () => false,
          isDesiredVisible: () => true,
          isOverlayVisibleNotifier: isVisibleNotifier,
        );
      }

      await dispatch(
          'start_navigation', {'direction': 'left', 'isRepeat': false});
      expect(
          state.activeNavigationDirections, equals({NavigationDirection.left}));

      await dispatch(
          'start_navigation', {'direction': 'right', 'isRepeat': false});
      expect(state.activeNavigationDirections,
          equals({NavigationDirection.right}));

      await dispatch(
          'start_navigation', {'direction': 'left', 'isRepeat': true});
      expect(state.activeNavigationDirections,
          equals({NavigationDirection.right}));

      await dispatch('stop_all_navigation');
      expect(state.activeNavigationDirections, isEmpty);
    });
  });

  group('R43 窄窗标题栏防溢出与透明度收敛回归测试', () {
    testWidgets('OverlayTitleBar 在 300px 极限窄窗下长/短文本零溢出且过滤与关闭按钮可点击',
        (tester) async {
      const longMapName = '这是一个非常非常长的地图名称用于测试300像素极限窄窗截断';
      const longGrenadeTitle = '这是一颗超级超级长的投掷物标题用于在300px极窄悬浮窗中验证截断';
      final longHotkeys = _createTestHotkeys()
        ..[HotkeyAction.decreaseNavSpeed] = HotkeyConfig(
          key: LogicalKeyboardKey.numpadSubtract,
          modifiers: {
            LogicalKeyboardKey.control,
            LogicalKeyboardKey.alt,
            LogicalKeyboardKey.shift,
            LogicalKeyboardKey.meta,
          },
        )
        ..[HotkeyAction.increaseNavSpeed] = HotkeyConfig(
          key: LogicalKeyboardKey.numpadAdd,
          modifiers: {
            LogicalKeyboardKey.control,
            LogicalKeyboardKey.alt,
            LogicalKeyboardKey.shift,
            LogicalKeyboardKey.meta,
          },
        );
      final decreaseLabel =
          overlayHotkeyLabel(longHotkeys, HotkeyAction.decreaseNavSpeed);
      final increaseLabel =
          overlayHotkeyLabel(longHotkeys, HotkeyAction.increaseNavSpeed);
      final expectedSpeedText = '速度:3/5 ($decreaseLabel/$increaseLabel)';

      var closeCount = 0;
      final toggledTypes = <int>[];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 300,
                child: OverlayTitleBar(
                  mapName: longMapName,
                  grenadeTitle: longGrenadeTitle,
                  navSpeedLevel: 3,
                  activeFilters: const {GrenadeType.smoke},
                  hotkeys: longHotkeys,
                  onStartDrag: () {},
                  onClose: () => closeCount++,
                  onToggleFilter: toggledTypes.add,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(
          tester.getRect(find.byType(OverlayTitleBar)).right <= 300.0, isTrue);

      final mapText = tester.widget<Text>(find.text(longMapName));
      final titleText = tester.widget<Text>(find.text(longGrenadeTitle));
      final speedText = tester.widget<Text>(find.text(expectedSpeedText));
      expect(mapText.maxLines, 1);
      expect(mapText.overflow, TextOverflow.ellipsis);
      expect(titleText.maxLines, 1);
      expect(titleText.overflow, TextOverflow.ellipsis);
      expect(speedText.maxLines, 1);
      expect(speedText.overflow, TextOverflow.ellipsis);

      for (final type in const [
        GrenadeType.smoke,
        GrenadeType.flash,
        GrenadeType.molotov,
        GrenadeType.he,
        GrenadeType.wallbang,
      ]) {
        final iconFinder = find.byWidgetPredicate(
          (w) => w is GrenadeTypeIcon && w.type == type,
        );
        expect(iconFinder, findsOneWidget);
        expect(tester.getRect(iconFinder).right <= 300.0, isTrue);
        await tester.tap(iconFinder);
      }
      final closeBtnFinder = find.byType(OverlayWindowButton);
      expect(closeBtnFinder, findsOneWidget);
      expect(tester.getRect(closeBtnFinder).right <= 300.0, isTrue);
      await tester.tap(closeBtnFinder);
      await tester.pump();

      expect(
        toggledTypes,
        equals([
          GrenadeType.smoke,
          GrenadeType.flash,
          GrenadeType.molotov,
          GrenadeType.he,
          GrenadeType.wallbang,
        ]),
      );
      expect(closeCount, 1);
      expect(tester.takeException(), isNull);

      // 300px 下短地图名与常规热键同样不溢出且按钮可点击
      closeCount = 0;
      toggledTypes.clear();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 300,
                child: OverlayTitleBar(
                  mapName: 'Mirage',
                  grenadeTitle: 'A1烟',
                  navSpeedLevel: 3,
                  activeFilters: const {GrenadeType.smoke},
                  hotkeys: _createTestHotkeys(),
                  onStartDrag: () {},
                  onClose: () => closeCount++,
                  onToggleFilter: toggledTypes.add,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('Mirage'), findsOneWidget);
      expect(find.text('速度:3/5 (-/=)'), findsOneWidget);
      expect(
          tester.getRect(find.byType(OverlayTitleBar)).right <= 300.0, isTrue);
      await tester.tap(
        find.byWidgetPredicate(
          (w) => w is GrenadeTypeIcon && w.type == GrenadeType.wallbang,
        ),
      );
      await tester.tap(find.byType(OverlayWindowButton));
      await tester.pump();
      expect(toggledTypes, equals([GrenadeType.wallbang]));
      expect(closeCount, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R23-2 OverlayTitleBar 在 300px 与 316px 窄窗高倍字号下为道具标题保留充足可读宽度',
        (tester) async {
      const longTitle = '这是一颗非常长的投掷物标题用于在窄宽下验证不被挤没';
      final hotkeys = _createTestHotkeys();
      for (final scenario in const [
        (width: 300.0, textScale: 1.0, minTitleWidth: 55.0),
        (width: 316.0, textScale: 3.0, minTitleWidth: 55.0),
        (width: 460.0, textScale: 3.0, minTitleWidth: 75.0),
      ]) {
        var closeCount = 0;
        final toggled = <int>[];
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(scenario.textScale),
              ),
              child: child!,
            ),
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: scenario.width,
                  child: OverlayTitleBar(
                    mapName: 'Overpass',
                    grenadeTitle: longTitle,
                    navSpeedLevel: 3,
                    activeFilters: const {GrenadeType.smoke},
                    hotkeys: hotkeys,
                    onStartDrag: () {},
                    onClose: () => closeCount++,
                    onToggleFilter: toggled.add,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(
          tester.getSize(find.text(longTitle)).width,
          greaterThanOrEqualTo(scenario.minTitleWidth),
        );
        await tester.tap(
          find.byWidgetPredicate(
            (w) => w is GrenadeTypeIcon && w.type == GrenadeType.smoke,
          ),
        );
        await tester.tap(find.byType(OverlayWindowButton));
        await tester.pump();
        expect(toggled, [GrenadeType.smoke]);
        expect(closeCount, 1);
      }
    });

    testWidgets(
        'OverlayStateService、OverlayInitConfig、IPC 与 OverlayWindow 对异常透明度安全收敛',
        (tester) async {
      tester.view.physicalSize = const Size(1000, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final state = OverlayStateService();
      addTearDown(state.dispose);
      final isVisibleNotifier = ValueNotifier<bool>(true);
      addTearDown(isVisibleNotifier.dispose);
      final overlayAppKey = GlobalKey<OverlayWindowAppState>();
      final ipcClient = OverlayIpcClient(port: 0, token: 'test');

      await tester.pumpWidget(
        _wrapOverlayApp(
          overlayState: state,
          hotkeys: _createTestHotkeys(),
        ),
      );
      await tester.pump();

      const cases = <(double input, double expected)>[
        (double.nan, 0.9),
        (double.infinity, 0.9),
        (-0.5, 0.3),
        (0.0, 0.3),
        (1.8, 1.0),
      ];

      for (final (raw, expected) in cases) {
        expect(OverlayStateService.normalizeOpacity(raw), expected);

        final initConfig = OverlayInitConfig.fromJson({'opacity': raw});
        expect(initConfig.opacity, expected);

        state.setOpacity(raw);
        expect(state.overlayOpacity, expected);
        await tester.pump();
        expect(tester.takeException(), isNull);

        final opacityWidget = tester.widget<Opacity>(
          find.descendant(
            of: find.byType(OverlayWindow),
            matching: find.byType(Opacity),
          ),
        );
        expect(opacityWidget.opacity, expected);

        await handleOverlayCommandForTesting(
          command: 'update_opacity',
          cmdArgs: {'opacity': raw},
          client: ipcClient,
          overlayState: state,
          overlayAppKey: overlayAppKey,
          showOverlay: () async {},
          hideOverlay: ({bool notifyMain = false}) async {},
          closeOverlayProcess: () async {},
          enqueueVisibilityOp: (task) => task(),
          blocksDirectionalNavigation: () => false,
          isClosing: () => false,
          isDesiredVisible: () => true,
          isOverlayVisibleNotifier: isVisibleNotifier,
        );
        expect(state.overlayOpacity, expected);
      }
    });
  });

  group('R50 Bug#1 悬浮窗本地按键拦截与禁用焦点抢占回归', () {
    testWidgets(
        'OverlayWindow interceptLocalKeysOverride=true 吞掉按键并返回 handled，false 时保留本地处理',
        (tester) async {
      tester.view.physicalSize = const Size(1000, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final state = OverlayStateService();
      addTearDown(state.dispose);
      state.applyMapSnapshot(
        const OverlayMapSnapshot(
          mapId: 1,
          mapName: 'Mirage',
          layerId: 10,
          layerAssetPath: '',
          grenades: [
            OverlayGrenadeItem(
              id: 1,
              title: 'A1烟',
              type: GrenadeType.smoke,
              xRatio: 0.5,
              yRatio: 0.5,
              steps: [
                OverlayStepItem(
                  stepIndex: 0,
                  title: '步骤1',
                  description: '站位',
                  medias: [],
                ),
                OverlayStepItem(
                  stepIndex: 1,
                  title: '步骤2',
                  description: '瞄点',
                  medias: [],
                ),
              ],
            ),
          ],
        ),
      );

      final parentReceivedKeys = <LogicalKeyboardKey>[];
      final parentFocusNode = FocusNode();
      addTearDown(parentFocusNode.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Focus(
            focusNode: parentFocusNode,
            onKeyEvent: (node, event) {
              parentReceivedKeys.add(event.logicalKey);
              return KeyEventResult.ignored;
            },
            child: SizedBox(
              width: 900,
              height: 800,
              child: OverlayWindow(
                initialHotkeys: _createTestHotkeys(),
                overlayState: state,
                interceptLocalKeysOverride: true,
                onClose: () async {},
                onMinimize: () async {},
                onStartDrag: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await tester.pump();

      expect(parentReceivedKeys, isEmpty);
      expect(state.activeNavigationDirections, isEmpty);
      expect(state.currentStepIndex, 0);

      // 关闭本地按键拦截时，非 Windows 逻辑应正常触发本地按键处理并向上透传 ignored
      await tester.pumpWidget(
        MaterialApp(
          home: Focus(
            focusNode: parentFocusNode,
            onKeyEvent: (node, event) {
              parentReceivedKeys.add(event.logicalKey);
              return KeyEventResult.ignored;
            },
            child: SizedBox(
              width: 900,
              height: 800,
              child: OverlayWindow(
                initialHotkeys: _createTestHotkeys(),
                overlayState: state,
                interceptLocalKeysOverride: false,
                onClose: () async {},
                onMinimize: () async {},
                onStartDrag: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(
        state.activeNavigationDirections,
        contains(NavigationDirection.right),
      );
      expect(parentReceivedKeys, contains(LogicalKeyboardKey.arrowRight));

      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(state.activeNavigationDirections, isEmpty);
    });

    testWidgets(
        'VideoPlayerWidget(enableKeyboardShortcuts: false) 点击不抢焦点且不响应 Space/方向键',
        (tester) async {
      final prevDesktop = SettingsService.debugIsDesktopOverride;
      SettingsService.debugIsDesktopOverride = true;
      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _OverlayFakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        SettingsService.debugIsDesktopOverride = prevDesktop;
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File videoFile;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_ov_vid_keys_');
        videoFile = File(p.join(tempDir.path, 'overlay_clip.mp4'))
          ..writeAsBytesSync(const [0, 0, 0, 24, 102, 116, 121, 112]);
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await MediaHandleService.releaseLocalPaths([videoFile.path]);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final externalFocus = FocusNode();
      addTearDown(externalFocus.dispose);

      // 1) enableKeyboardShortcuts: false 时点击不抢焦点，且 Space/方向键均无效
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                Focus(
                  focusNode: externalFocus,
                  autofocus: true,
                  child: const SizedBox(width: 40, height: 20),
                ),
                SizedBox(
                  width: 400,
                  height: 300,
                  child: VideoPlayerWidget(
                    file: videoFile,
                    allowFullScreen: false,
                    enableKeyboardShortcuts: false,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
        if (find
            .byType(InstantHideDesktopVideoControls)
            .evaluate()
            .isNotEmpty) {
          break;
        }
      }

      final disabledControls = tester.widget<InstantHideDesktopVideoControls>(
        find.byType(InstantHideDesktopVideoControls),
      );
      expect(disabledControls.enableKeyboardShortcuts, isFalse);
      expect(externalFocus.hasFocus, isTrue);

      await tester.tap(find.byType(VideoPlayerWidget));
      await tester.pump();
      expect(externalFocus.hasFocus, isTrue);
      final playCallsAfterTap = fakePlatform.playCalls;
      final pauseCallsAfterTap = fakePlatform.pauseCalls;

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();

      expect(fakePlatform.playCalls, playCallsAfterTap);
      expect(fakePlatform.pauseCalls, pauseCallsAfterTap);
      expect(fakePlatform.seekCalls, 0);

      // 2) OverlaySingleMediaItem 在 Windows 下默认传入 enableKeyboardShortcuts: false
      final overlayPlayerKey = GlobalKey<VideoPlayerWidgetState>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: OverlaySingleMediaItem(
              media: OverlayMediaItem(
                localPath: videoFile.path,
                type: MediaType.video,
                sortOrder: 0,
              ),
              isFullscreenPreview: false,
              videoPlayerKey: overlayPlayerKey,
            ),
          ),
        ),
      );
      await tester.pump();
      final overlayPlayer =
          tester.widget<VideoPlayerWidget>(find.byType(VideoPlayerWidget));
      expect(overlayPlayer.enableKeyboardShortcuts, !Platform.isWindows);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);
    });

    testWidgets('OverlayFooter 与 OverlayWindowButton 点击不抢占焦点且 Space 不误触发',
        (tester) async {
      final externalFocus = FocusNode();
      addTearDown(externalFocus.dispose);
      var nextStepCount = 0;
      var windowButtonTapCount = 0;

      const grenade = OverlayGrenadeItem(
        id: 1,
        title: '测试道具',
        type: GrenadeType.smoke,
        xRatio: 0.5,
        yRatio: 0.5,
        steps: [
          OverlayStepItem(
            stepIndex: 0,
            title: '步骤1',
            description: '站位',
            medias: [],
          ),
          OverlayStepItem(
            stepIndex: 1,
            title: '步骤2',
            description: '瞄点',
            medias: [],
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                Focus(
                  focusNode: externalFocus,
                  autofocus: true,
                  child: const SizedBox(width: 40, height: 20),
                ),
                OverlayWindowButton(
                  icon: Icons.remove,
                  onTap: () => windowButtonTapCount++,
                  color: Colors.grey,
                ),
                OverlayFooter(
                  hasMap: true,
                  currentGrenade: grenade,
                  clusterIndex: 0,
                  clusterTotal: 1,
                  currentStepIndex: 0,
                  hotkeys: _createTestHotkeys(),
                  onPrevGrenade: () {},
                  onNextGrenade: () {},
                  onPrevStep: () {},
                  onNextStep: () => nextStepCount++,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(externalFocus.hasFocus, isTrue);

      await tester.tap(find.byType(OverlayWindowButton));
      await tester.pump();
      expect(windowButtonTapCount, 1);
      if (Platform.isWindows) {
        expect(externalFocus.hasFocus, isTrue);
      }

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(windowButtonTapCount, 1);

      await tester.tap(find.byIcon(Icons.chevron_right).last);
      await tester.pump();
      expect(nextStepCount, 1);
      if (Platform.isWindows) {
        expect(externalFocus.hasFocus, isTrue);
      }

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(nextStepCount, 1);
      expect(tester.takeException(), isNull);
    });
  });

  group('R53 雷达非有限坐标防护与 MapIcon 资源降级回归', () {
    testWidgets(
      'R53-B1: RadarMiniMap 与 buildRadarPointWidgets 拦截 NaN/Infinity 防崩与停表复位',
      (tester) async {
        const validGrenade = OverlayGrenadeItem(
          id: 1,
          title: '正常烟',
          type: GrenadeType.smoke,
          xRatio: 0.5,
          yRatio: 0.5,
          steps: [],
        );
        const nanGrenade = OverlayGrenadeItem(
          id: 2,
          title: 'NaN点位',
          type: GrenadeType.flash,
          xRatio: double.nan,
          yRatio: double.infinity,
          steps: [],
        );

        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: Center(
                child: RadarMiniMap(
                  mapAssetPath: '',
                  currentGrenade: null,
                  allGrenades: [validGrenade, nanGrenade],
                  crosshairX: double.nan,
                  crosshairY: double.infinity,
                  isSnapped: true,
                  width: double.infinity,
                  height: double.nan,
                  zoomLevel: double.negativeInfinity,
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));

        final radarFinder = find.byType(RadarMiniMap);
        expect(radarFinder, findsOneWidget);
        expect(tester.getSize(radarFinder), const Size(400, 150));
        expect(tester.takeException(), isNull);

        // 切至有效目标后再切回非有限目标，校验 Ticker 收敛停表且无溢出异常
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: Center(
                child: RadarMiniMap(
                  mapAssetPath: '',
                  currentGrenade: null,
                  allGrenades: [validGrenade, nanGrenade],
                  crosshairX: 0.25,
                  crosshairY: 0.75,
                  isSnapped: false,
                  width: 240,
                  height: 120,
                  zoomLevel: 1.5,
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: Center(
                child: RadarMiniMap(
                  mapAssetPath: '',
                  currentGrenade: null,
                  allGrenades: [validGrenade, nanGrenade],
                  crosshairX: double.nan,
                  crosshairY: double.nan,
                  isSnapped: false,
                  width: 240,
                  height: 120,
                  zoomLevel: 0,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 直接调用 buildRadarPointWidgets 校验脏锚点与非有限入参过滤
        final widgetsWithDirtyAnchor = buildRadarPointWidgets(
          clusters: const [
            GrenadeCluster([nanGrenade]),
            GrenadeCluster([validGrenade]),
          ],
          currentGrenade: null,
          isSnapped: false,
          centerX: 0.5,
          centerY: 0.5,
          width: 200,
          height: 200,
          zoomLevel: 1.0,
        );
        expect(widgetsWithDirtyAnchor.whereType<Positioned>().length, 1);

        final widgetsWithNanCenter = buildRadarPointWidgets(
          clusters: const [
            GrenadeCluster([validGrenade])
          ],
          currentGrenade: null,
          isSnapped: false,
          centerX: double.nan,
          centerY: 0.5,
          width: 200,
          height: 200,
          zoomLevel: 1.0,
        );
        expect(widgetsWithNanCenter, isEmpty);
      },
    );

    testWidgets(
      'R53-B3: resolveNormalizedAssetPath 拦截空资源前缀且 MapIcon SVG 缺失时安全回退',
      (tester) async {
        expect(resolveNormalizedAssetPath('assets/'), isNull);
        expect(resolveNormalizedAssetPath(r'ASSETS\'), isNull);
        expect(resolveNormalizedAssetPath('  assets/  '), isNull);
        expect(
          resolveNormalizedAssetPath(r'  ASSETS\icons\mirage_icon.svg  '),
          'assets/icons/mirage_icon.svg',
        );

        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: Row(
                children: [
                  MapIcon(path: 'assets/'),
                  MapIcon(path: 'assets/icons/r53_non_existent_icon.svg'),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byIcon(Icons.map_outlined), findsNWidgets(2));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R54 全屏异常回退与状态切换回归', () {
    testWidgets(
      'R54-C1: 全屏进屏途中不可见或卸载时等待回退全屏并恢复原窗口 bounds',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        debugDisplayMonitorsOverride = () => const <DisplayMonitorInfo>[];
        addTearDown(() => debugDisplayMonitorsOverride = null);

        const winChannel = MethodChannel('window_manager');
        final events = <String>[];
        var currentBounds = const Rect.fromLTWH(240, 160, 320, 480);
        Completer<void>? enterFullscreenGate;
        Completer<void>? enterFullscreenEntered;

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, (call) async {
          final args = call.arguments as Map<dynamic, dynamic>?;
          switch (call.method) {
            case 'getBounds':
              return {
                'x': currentBounds.left,
                'y': currentBounds.top,
                'width': currentBounds.width,
                'height': currentBounds.height,
              };
            case 'isFullScreen':
              return false;
            case 'setFullScreen':
              final full = args?['isFullScreen'] == true;
              events.add('setFullScreen:$full');
              if (full) {
                currentBounds = const Rect.fromLTWH(0, 0, 1920, 1080);
                if (enterFullscreenGate != null) {
                  final gate = enterFullscreenGate!;
                  enterFullscreenGate = null;
                  final entered = enterFullscreenEntered;
                  if (entered != null && !entered.isCompleted) {
                    entered.complete();
                  }
                  await gate.future;
                }
              }
              return true;
            case 'setBounds':
              final x = (args?['x'] as num).toDouble();
              final y = (args?['y'] as num).toDouble();
              final w = (args?['width'] as num).toDouble();
              final h = (args?['height'] as num).toDouble();
              currentBounds = Rect.fromLTWH(x, y, w, h);
              events.add('setBounds:$x,$y,$w,$h');
              return true;
            case 'setSize':
              return true;
            default:
              return null;
          }
        });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(winChannel, null);
        });

        final state = OverlayStateService();
        addTearDown(state.dispose);
        state.applyMapSnapshot(
          const OverlayMapSnapshot(
            mapId: 1,
            mapName: 'Mirage',
            layerId: 10,
            layerAssetPath: '',
            grenades: [
              OverlayGrenadeItem(
                id: 1,
                title: 'A1烟',
                type: GrenadeType.smoke,
                xRatio: 0.5,
                yRatio: 0.5,
                steps: [
                  OverlayStepItem(
                    stepIndex: 0,
                    title: 'Step0',
                    description: 'Desc0',
                    medias: [
                      OverlayMediaItem(
                        localPath: 'missing_r54.png',
                        type: MediaType.image,
                        sortOrder: 0,
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        );

        var visible = true;
        var mountedHost = true;
        final overlayKey = GlobalKey<OverlayWindowState>();
        late StateSetter rebuildHost;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (_, setState) {
                  rebuildHost = setState;
                  if (!mountedHost) {
                    return const SizedBox.shrink();
                  }
                  return OverlayWindow(
                    key: overlayKey,
                    initialHotkeys: _createTestHotkeys(),
                    overlayState: state,
                    isVisible: visible,
                    onClose: () async {},
                    onMinimize: () async {},
                    onStartDrag: () async {},
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump();

        // 1) 异步进屏途中不可见时先退出全屏再恢复原 bounds，再清空全屏备份状态
        final gateA = Completer<void>();
        final enteredA = Completer<void>();
        enterFullscreenGate = gateA;
        enterFullscreenEntered = enteredA;
        var enterDoneA = false;
        unawaited(
          overlayKey.currentState!
              .toggleMediaFullscreenPreview()
              .whenComplete(() => enterDoneA = true),
        );
        for (var i = 0; i < 40 && !enteredA.isCompleted; i++) {
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(enteredA.isCompleted, isTrue);

        rebuildHost(() => visible = false);
        await tester.pump();
        gateA.complete();
        for (var i = 0; i < 40 && !enterDoneA; i++) {
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(enterDoneA, isTrue);
        expect(
          events,
          [
            'setFullScreen:true',
            'setFullScreen:false',
            'setBounds:240.0,160.0,320.0,480.0',
          ],
        );
        expect(currentBounds, const Rect.fromLTWH(240, 160, 320, 480));
        expect(state.isFullscreenPreviewActive, isFalse);
        expect(state.navigationLocked, isFalse);
        expect(overlayKey.currentState!.persistedWindowPosition, isNull);

        // 2) 重新显示后可基于已恢复的正常 bounds 再次进入并退出全屏
        events.clear();
        rebuildHost(() => visible = true);
        await tester.pump();
        await overlayKey.currentState!.toggleMediaFullscreenPreview();
        await tester.pump();
        expect(state.isFullscreenPreviewActive, isTrue);
        await overlayKey.currentState!.toggleMediaFullscreenPreview();
        await tester.pump();
        expect(currentBounds, const Rect.fromLTWH(240, 160, 320, 480));

        // 3) 异步进屏途中组件直接卸载时同样等待回退全屏并恢复原窗口 bounds
        events.clear();
        final gateB = Completer<void>();
        final enteredB = Completer<void>();
        enterFullscreenGate = gateB;
        enterFullscreenEntered = enteredB;
        var enterDoneB = false;
        unawaited(
          overlayKey.currentState!
              .toggleMediaFullscreenPreview()
              .whenComplete(() => enterDoneB = true),
        );
        for (var i = 0; i < 40 && !enteredB.isCompleted; i++) {
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(enteredB.isCompleted, isTrue);

        rebuildHost(() => mountedHost = false);
        await tester.pump();
        gateB.complete();
        for (var i = 0; i < 40 && !enterDoneB; i++) {
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(enterDoneB, isTrue);
        expect(
          events,
          [
            'setFullScreen:true',
            'setFullScreen:false',
            'setBounds:240.0,160.0,320.0,480.0',
          ],
        );
        expect(state.isFullscreenPreviewActive, isFalse);
        expect(state.navigationLocked, isFalse);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R54-C2: didUpdateWidget 切换 overlayState 迁移全屏锁并停旧导航，隐藏时立即停导航',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        debugDisplayMonitorsOverride = () => const <DisplayMonitorInfo>[];
        addTearDown(() => debugDisplayMonitorsOverride = null);

        const winChannel = MethodChannel('window_manager');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, (call) async {
          switch (call.method) {
            case 'getBounds':
              return {'x': 120.0, 'y': 140.0, 'width': 320.0, 'height': 480.0};
            case 'isFullScreen':
              return false;
            case 'setFullScreen':
            case 'setBounds':
            case 'setSize':
              return true;
            default:
              return null;
          }
        });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(winChannel, null);
        });

        OverlayMapSnapshot makeSnap(String title) => OverlayMapSnapshot(
              mapId: 1,
              mapName: 'Mirage',
              layerId: 10,
              layerAssetPath: '',
              grenades: [
                OverlayGrenadeItem(
                  id: 1,
                  title: title,
                  type: GrenadeType.smoke,
                  xRatio: 0.5,
                  yRatio: 0.5,
                  steps: const [
                    OverlayStepItem(
                      stepIndex: 0,
                      title: 'Step0',
                      description: 'Desc0',
                      medias: [
                        OverlayMediaItem(
                          localPath: 'missing_r54_c2.png',
                          type: MediaType.image,
                          sortOrder: 0,
                        ),
                      ],
                    ),
                  ],
                ),
              ],
            );

        final stateA = OverlayStateService()..applyMapSnapshot(makeSnap('道具A'));
        final stateB = OverlayStateService()..applyMapSnapshot(makeSnap('道具B'));
        addTearDown(() {
          stateA.dispose();
          stateB.dispose();
        });

        var currentState = stateA;
        var visible = true;
        final overlayKey = GlobalKey<OverlayWindowState>();
        late StateSetter rebuildHost;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (_, setState) {
                  rebuildHost = setState;
                  return OverlayWindow(
                    key: overlayKey,
                    initialHotkeys: _createTestHotkeys(),
                    overlayState: currentState,
                    isVisible: visible,
                    onClose: () async {},
                    onMinimize: () async {},
                    onStartDrag: () async {},
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump();

        // 1) stateA 导航中切换到 stateB 时，旧状态应立即停止导航
        stateA.startNavigation(NavigationDirection.right, useHeartbeat: false);
        expect(stateA.activeNavigationDirections, {NavigationDirection.right});
        rebuildHost(() => currentState = stateB);
        await tester.pump();
        expect(stateA.activeNavigationDirections, isEmpty);

        // 2) stateB 全屏预览态切换回 stateA 时，全屏与导航锁同步迁移到新状态并解锁旧状态
        await overlayKey.currentState!.toggleMediaFullscreenPreview();
        await tester.pump();
        expect(stateB.isFullscreenPreviewActive, isTrue);
        expect(stateB.navigationLocked, isTrue);

        rebuildHost(() => currentState = stateA);
        await tester.pump();
        expect(stateB.isFullscreenPreviewActive, isFalse);
        expect(stateB.navigationLocked, isFalse);
        expect(stateA.isFullscreenPreviewActive, isTrue);
        expect(stateA.navigationLocked, isTrue);

        // 退出全屏后新状态应正常解锁
        await overlayKey.currentState!.toggleMediaFullscreenPreview();
        await tester.pump();
        expect(stateA.isFullscreenPreviewActive, isFalse);
        expect(stateA.navigationLocked, isFalse);

        // 3) isVisible 由 true 切为 false 时立即停止当前状态的方向导航
        stateA.startNavigation(NavigationDirection.up, useHeartbeat: false);
        expect(stateA.activeNavigationDirections, {NavigationDirection.up});
        rebuildHost(() => visible = false);
        await tester.pump();
        expect(stateA.activeNavigationDirections, isEmpty);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R58 OverlayWindow 退场 dispose 与隐藏态尺寸补偿竞态回归', () {
    testWidgets('R58-3 OverlayWindow 退出全屏期间卸载并 dispose 状态后不触发尺寸补偿',
        (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const channel = MethodChannel('window_manager');
      final restoreBoundsStarted = Completer<void>();
      final restoreBoundsGate = Completer<void>();
      var compensateSetSizeCalls = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getBounds') {
          return {'x': 120.0, 'y': 80.0, 'width': 550.0, 'height': 900.0};
        }
        if (call.method == 'setFullScreen') {
          return true;
        }
        if (call.method == 'setBounds') {
          final args = Map<dynamic, dynamic>.from(call.arguments as Map);
          if (args.containsKey('x')) {
            if (!restoreBoundsStarted.isCompleted) {
              restoreBoundsStarted.complete();
            }
            await restoreBoundsGate.future;
          } else {
            compensateSetSizeCalls++;
          }
          return true;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final state = OverlayStateService();
      var stateDisposed = false;
      addTearDown(() {
        if (!stateDisposed) state.dispose();
      });

      state.applyMapSnapshot(
        const OverlayMapSnapshot(
          mapId: 1,
          mapName: 'Mirage',
          layerId: 10,
          layerAssetPath: 'assets/maps/mirage.png',
          grenades: [
            OverlayGrenadeItem(
              id: 1,
              title: 'A 烟',
              type: GrenadeType.smoke,
              xRatio: 0.5,
              yRatio: 0.5,
              steps: [
                OverlayStepItem(
                  stepIndex: 0,
                  title: '步骤',
                  description: '说明',
                  medias: [
                    OverlayMediaItem(
                      localPath: 'missing_r58_dispose.png',
                      type: MediaType.image,
                      sortOrder: 0,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      );

      final overlayKey = GlobalKey<OverlayWindowState>();
      await tester.pumpWidget(
        _wrapOverlayApp(
          overlayKey: overlayKey,
          overlayState: state,
          hotkeys: _createTestHotkeys(),
        ),
      );
      await tester.pump();

      await overlayKey.currentState!.toggleMediaFullscreenPreview();
      await tester.pump();
      expect(state.isFullscreenPreviewActive, isTrue);

      final exitFuture =
          overlayKey.currentState!.toggleMediaFullscreenPreview();
      await restoreBoundsStarted.future.timeout(const Duration(seconds: 2));

      // 恢复窗口 bounds 期间修改尺寸并卸载组件、销毁 OverlayStateService
      await state.setOverlaySize(2);
      await tester.pumpWidget(const SizedBox.shrink());
      stateDisposed = true;
      state.dispose();

      restoreBoundsGate.complete();
      await exitFuture;
      await tester.pump();

      expect(compensateSetSizeCalls, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R58-3 OverlayWindow 仅隐藏（mounted && !isVisible）时仍保留尺寸补偿契约',
        (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const channel = MethodChannel('window_manager');
      final enterFullscreenStarted = Completer<void>();
      final enterFullscreenGate = Completer<void>();
      final recordedSetSizes = <Map<dynamic, dynamic>>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getBounds') {
          return {'x': 120.0, 'y': 80.0, 'width': 550.0, 'height': 900.0};
        }
        if (call.method == 'setFullScreen') {
          final args = call.arguments;
          final isFull =
              args is Map ? args['isFullScreen'] == true : args == true;
          if (isFull) {
            if (!enterFullscreenStarted.isCompleted) {
              enterFullscreenStarted.complete();
            }
            await enterFullscreenGate.future;
          }
          return true;
        }
        if (call.method == 'setBounds') {
          final args = Map<dynamic, dynamic>.from(call.arguments as Map);
          if (!args.containsKey('x')) {
            recordedSetSizes.add(args);
          }
          return true;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final state = OverlayStateService();
      addTearDown(state.dispose);
      state.applyMapSnapshot(
        const OverlayMapSnapshot(
          mapId: 1,
          mapName: 'Mirage',
          layerId: 10,
          layerAssetPath: 'assets/maps/mirage.png',
          grenades: [
            OverlayGrenadeItem(
              id: 1,
              title: 'A 烟',
              type: GrenadeType.smoke,
              xRatio: 0.5,
              yRatio: 0.5,
              steps: [
                OverlayStepItem(
                  stepIndex: 0,
                  title: '步骤',
                  description: '说明',
                  medias: [
                    OverlayMediaItem(
                      localPath: 'missing_r58_hidden.png',
                      type: MediaType.image,
                      sortOrder: 0,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      );

      var isVisible = true;
      final overlayKey = GlobalKey<OverlayWindowState>();
      late StateSetter rebuildHost;

      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 900,
            height: 800,
            child: StatefulBuilder(
              builder: (_, setState) {
                rebuildHost = setState;
                return OverlayWindow(
                  key: overlayKey,
                  initialHotkeys: _createTestHotkeys(),
                  overlayState: state,
                  isVisible: isVisible,
                  onClose: () async {},
                  onMinimize: () async {},
                  onStartDrag: () {},
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      final enterFuture =
          overlayKey.currentState!.toggleMediaFullscreenPreview();
      await enterFullscreenStarted.future.timeout(const Duration(seconds: 2));

      // 保持 mounted 仅将浮窗切为不可见，同时在全屏期间更新尺寸索引
      rebuildHost(() => isVisible = false);
      await tester.pump();
      await state.setOverlaySize(2);

      enterFullscreenGate.complete();
      await enterFuture;
      await tester.pump();

      expect(state.isFullscreenPreviewActive, isFalse);
      expect(recordedSetSizes, hasLength(1));
      expect(recordedSetSizes.single['width'], 600.0);
      expect(recordedSetSizes.single['height'], 950.0);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'R8-4: OverlayFullscreenPreview 在 900x425 与 800x600 @ 3.0x 下提示栏局部滚动且无溢出',
      (tester) async {
        addTearDown(tester.view.reset);

        const validPng = <int>[
          0x89,
          0x50,
          0x4E,
          0x47,
          0x0D,
          0x0A,
          0x1A,
          0x0A,
          0x00,
          0x00,
          0x00,
          0x0D,
          0x49,
          0x48,
          0x44,
          0x52,
          0x00,
          0x00,
          0x00,
          0x01,
          0x00,
          0x00,
          0x00,
          0x01,
          0x08,
          0x06,
          0x00,
          0x00,
          0x00,
          0x1F,
          0x15,
          0xC4,
          0x89,
          0x00,
          0x00,
          0x00,
          0x0A,
          0x49,
          0x44,
          0x41,
          0x54,
          0x78,
          0x9C,
          0x63,
          0x00,
          0x01,
          0x00,
          0x00,
          0x05,
          0x00,
          0x01,
          0x0D,
          0x0A,
          0x2D,
          0xB4,
          0x00,
          0x00,
          0x00,
          0x00,
          0x49,
          0x45,
          0x4E,
          0x44,
          0xAE,
          0x42,
          0x60,
          0x82,
        ];

        late Directory tempDir;
        late File imageFile;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r8_4_ovl_');
          imageFile = File(p.join(tempDir.path, 'step.png'))
            ..writeAsBytesSync(validPng, flush: true);
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            if (await tempDir.exists()) {
              for (var i = 0; i < 10; i++) {
                try {
                  await tempDir.delete(recursive: true);
                  break;
                } catch (_) {
                  await Future<void>.delayed(const Duration(milliseconds: 30));
                }
              }
            }
          });
        });

        final state = OverlayStateService();
        addTearDown(state.dispose);
        state.applyMapSnapshot(
          OverlayMapSnapshot(
            mapId: 1,
            mapName: 'Mirage',
            layerId: 10,
            layerAssetPath: '',
            grenades: [
              OverlayGrenadeItem(
                id: 1,
                title: 'R8极端矮屏全屏预览烟',
                type: GrenadeType.smoke,
                xRatio: 0.4,
                yRatio: 0.4,
                steps: [
                  OverlayStepItem(
                    stepIndex: 0,
                    title: '对准屋檐参考点',
                    description: '长步骤描述文本用于验证矮屏与 3.0x 下媒体与描述、提示栏不溢出',
                    medias: [
                      OverlayMediaItem(
                        localPath: imageFile.path,
                        type: MediaType.image,
                        sortOrder: 0,
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        );

        final videoKey = GlobalKey<VideoPlayerWidgetState>();
        final scrollController = ScrollController();
        addTearDown(scrollController.dispose);
        final mediaItem = OverlayMediaItem(
          localPath: imageFile.path,
          type: MediaType.image,
          sortOrder: 0,
        );

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          for (final viewport in const [Size(900, 425), Size(800, 600)]) {
            tester.view.physicalSize = viewport;
            tester.view.devicePixelRatio = 1.0;
            for (final mediaList in [
              [mediaItem],
              [mediaItem, mediaItem],
            ]) {
              await tester.pumpWidget(
                MaterialApp(
                  builder: (ctx, child) => MediaQuery(
                    data: MediaQuery.of(ctx).copyWith(
                      size: viewport,
                      textScaler: const TextScaler.linear(3.0),
                    ),
                    child: child!,
                  ),
                  home: Scaffold(
                    body: SizedBox.expand(
                      child: OverlayFullscreenPreview(
                        overlayState: state,
                        hotkeys: _createTestHotkeys(),
                        medias: mediaList,
                        videoPlayerKey: videoKey,
                        scrollController: scrollController,
                        onToggleFullscreen: () {},
                      ),
                    ),
                  ),
                ),
              );
              for (var i = 0; i < 20; i++) {
                await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 20)),
                );
                await tester.pump();
                if (find.byType(Image).evaluate().length == mediaList.length) {
                  break;
                }
              }
              await tester.pump(const Duration(milliseconds: 50));
            }
          }
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          PaintingBinding.instance.imageCache.clear();
          PaintingBinding.instance.imageCache.clearLiveImages();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
        }
      },
    );

    testWidgets(
      'R9-1: OverlayFullscreenPreview 在 320x568 与 900x425 @ 3.0x 下长道具标题单行截断且无溢出',
      (tester) async {
        addTearDown(tester.view.reset);

        const validPng = <int>[
          0x89,
          0x50,
          0x4E,
          0x47,
          0x0D,
          0x0A,
          0x1A,
          0x0A,
          0x00,
          0x00,
          0x00,
          0x0D,
          0x49,
          0x48,
          0x44,
          0x52,
          0x00,
          0x00,
          0x00,
          0x01,
          0x00,
          0x00,
          0x00,
          0x01,
          0x08,
          0x06,
          0x00,
          0x00,
          0x00,
          0x1F,
          0x15,
          0xC4,
          0x89,
          0x00,
          0x00,
          0x00,
          0x0A,
          0x49,
          0x44,
          0x41,
          0x54,
          0x78,
          0x9C,
          0x63,
          0x00,
          0x01,
          0x00,
          0x00,
          0x05,
          0x00,
          0x01,
          0x0D,
          0x0A,
          0x2D,
          0xB4,
          0x00,
          0x00,
          0x00,
          0x00,
          0x49,
          0x45,
          0x4E,
          0x44,
          0xAE,
          0x42,
          0x60,
          0x82,
        ];

        late Directory tempDir;
        late File imageFile;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r9_1_ovl_title_');
          imageFile = File(p.join(tempDir.path, 'step.png'))
            ..writeAsBytesSync(validPng, flush: true);
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            if (await tempDir.exists()) {
              for (var i = 0; i < 10; i++) {
                try {
                  await tempDir.delete(recursive: true);
                  break;
                } catch (_) {
                  await Future<void>.delayed(const Duration(milliseconds: 30));
                }
              }
            }
          });
        });

        const longTitle = '中路VIP超长标题一线跳投烟雾弹参考点位测试';
        final state = OverlayStateService();
        addTearDown(state.dispose);
        state.applyMapSnapshot(
          OverlayMapSnapshot(
            mapId: 1,
            mapName: 'Mirage',
            layerId: 10,
            layerAssetPath: '',
            grenades: [
              OverlayGrenadeItem(
                id: 1,
                title: longTitle,
                type: GrenadeType.smoke,
                xRatio: 0.4,
                yRatio: 0.4,
                steps: [
                  OverlayStepItem(
                    stepIndex: 0,
                    title: '对准屋檐参考点',
                    description: '长标题回归验证',
                    medias: [
                      OverlayMediaItem(
                        localPath: imageFile.path,
                        type: MediaType.image,
                        sortOrder: 0,
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        );

        final videoKey = GlobalKey<VideoPlayerWidgetState>();
        final scrollController = ScrollController();
        addTearDown(scrollController.dispose);
        final mediaItem = OverlayMediaItem(
          localPath: imageFile.path,
          type: MediaType.image,
          sortOrder: 0,
        );

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          for (final viewport in const [Size(320, 568), Size(900, 425)]) {
            tester.view.physicalSize = viewport;
            tester.view.devicePixelRatio = 1.0;
            await tester.pumpWidget(
              MaterialApp(
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: viewport,
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: Scaffold(
                  body: SizedBox.expand(
                    child: OverlayFullscreenPreview(
                      overlayState: state,
                      hotkeys: _createTestHotkeys(),
                      medias: [mediaItem],
                      videoPlayerKey: videoKey,
                      scrollController: scrollController,
                      onToggleFullscreen: () {},
                    ),
                  ),
                ),
              ),
            );
            for (var i = 0; i < 20; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)),
              );
              await tester.pump();
              if (find.byType(Image).evaluate().isNotEmpty) break;
            }
            await tester.pump(const Duration(milliseconds: 50));
            final titleWidget =
                tester.widget<Text>(find.textContaining(longTitle).first);
            expect(titleWidget.maxLines, 1);
          }
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          PaintingBinding.instance.imageCache.clear();
          PaintingBinding.instance.imageCache.clearLiveImages();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
        }
      },
    );
  });
}

class _OverlayFakeVideoPlayerPlatform extends VideoPlayerPlatform {
  int _nextId = 1;
  final Map<int, StreamController<VideoEvent>> _streams = {};
  int playCalls = 0;
  int pauseCalls = 0;
  int seekCalls = 0;

  Future<void> closeAll() async {
    for (final ctrl in _streams.values) {
      if (!ctrl.isClosed) {
        await ctrl.close();
      }
    }
    _streams.clear();
  }

  @override
  Future<void> init() async {}

  @override
  Future<void> dispose(int playerId) async {
    final ctrl = _streams.remove(playerId);
    if (ctrl != null && !ctrl.isClosed) {
      await ctrl.close();
    }
  }

  @override
  Future<int?> create(DataSource dataSource) async {
    final id = _nextId++;
    final ctrl = StreamController<VideoEvent>();
    _streams[id] = ctrl;
    ctrl.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: const Duration(seconds: 30),
        size: const Size(640, 360),
      ),
    );
    return id;
  }

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) =>
      create(options.dataSource);

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) =>
      _streams[playerId]?.stream ?? const Stream<VideoEvent>.empty();

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {
    playCalls++;
  }

  @override
  Future<void> pause(int playerId) async {
    pauseCalls++;
  }

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    seekCalls++;
  }

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;

  @override
  Widget buildView(int playerId) => const SizedBox.shrink();

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const SizedBox.shrink();
}

class _RecordingOverlayIpcClient extends OverlayIpcClient {
  final List<Map<String, dynamic>> sentEvents;

  _RecordingOverlayIpcClient(
    this.sentEvents, {
    super.port = 0,
    super.token = 'test',
  });

  @override
  void sendEvent(String event, [Map<String, dynamic>? args]) {
    sentEvents.add({
      'event': event,
      if (args != null) 'args': args,
    });
    Zone.root.run(() => super.sendEvent(event, args));
  }
}
