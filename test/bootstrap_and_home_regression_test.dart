import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/bootstrap/app_globals.dart' as globals;
import 'package:grenade_helper/bootstrap/main_app_host.dart' as host;
import 'package:grenade_helper/bootstrap/main_window_bootstrap.dart';
import 'package:grenade_helper/bootstrap/overlay_process_bootstrap.dart'
    as overlay_boot;
import 'package:grenade_helper/data/builtin_maps.dart';
import 'package:grenade_helper/main.dart' as app_main;
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/about_screen.dart';
import 'package:grenade_helper/screens/app_shell.dart';
import 'package:grenade_helper/screens/grenade_detail_screen.dart';
import 'package:grenade_helper/screens/home/global_search_delegate.dart'
    as home_search;
import 'package:grenade_helper/screens/home/home_map_cards.dart';
import 'package:grenade_helper/screens/home_screen.dart';
import 'package:grenade_helper/screens/map_screen.dart';
import 'package:grenade_helper/screens/settings/settings_data_dialogs.dart';
import 'package:grenade_helper/services/hotkey_service.dart';
import 'package:grenade_helper/services/map_management_service.dart';
import 'package:grenade_helper/services/overlay_ipc_client.dart';
import 'package:grenade_helper/services/overlay_ipc_server.dart';
import 'package:grenade_helper/services/overlay_state_service.dart';
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/update_service.dart';
import 'package:grenade_helper/services/window_service.dart';
import 'package:grenade_helper/theme/app_design_system.dart';
import 'package:grenade_helper/widgets/grenade_type_icon.dart';
import 'package:isar_community/isar.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/link.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

Future<void> _initIsarCoreForTest() async {
  final libraries = <Abi, String>{};
  final packageConfigFile = File(
    p.join(Directory.current.path, '.dart_tool', 'package_config.json'),
  );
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

Future<Isar> _openTestIsar(Directory dir, String name) {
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

void _seedSampleHomeDataSync(Isar isar) {
  isar.writeTxnSync(() {
    final mirage = GameMap(
      name: 'Mirage',
      backgroundPath: 'assets/backgrounds/mirage_bg.webp',
      iconPath: 'assets/icons/mirage_icon.svg',
    );
    isar.gameMaps.putSync(mirage);
    final mirageLayer = MapLayer(
      name: 'Default',
      assetPath: 'assets/maps/mirage.png',
      sortOrder: 0,
    );
    isar.mapLayers.putSync(mirageLayer);
    mirage.layers.add(mirageLayer);
    mirage.layers.saveSync();

    final grenade = Grenade(
      title: 'Mirage A点拱门烟',
      type: GrenadeType.smoke,
      team: TeamType.t,
      xRatio: 0.4,
      yRatio: 0.5,
      created: DateTime(2026, 1, 1),
      updated: DateTime(2026, 1, 1),
    );
    isar.grenades.putSync(grenade);
    mirageLayer.grenades.add(grenade);
    mirageLayer.grenades.saveSync();

    final overpass = GameMap(
      name: 'Overpass',
      backgroundPath: 'assets/backgrounds/overpass_bg.webp',
      iconPath: 'assets/icons/overpass_icon.svg',
    );
    isar.gameMaps.putSync(overpass);
    final overpassLayer = MapLayer(
      name: 'Default',
      assetPath: 'assets/maps/overpass.png',
      sortOrder: 0,
    );
    isar.mapLayers.putSync(overpassLayer);
    overpass.layers.add(overpassLayer);
    overpass.layers.saveSync();

    final customMap = GameMap(
      name: 'Cache Custom',
      backgroundPath: '',
      iconPath: '',
    );
    isar.gameMaps.putSync(customMap);
    final customLayer = MapLayer(
      name: 'Default',
      assetPath: '',
      sortOrder: 0,
    );
    isar.mapLayers.putSync(customLayer);
    customMap.layers.add(customLayer);
    customMap.layers.saveSync();
  });
}

void main() {
  setUpAll(() async {
    await _initIsarCoreForTest();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    app_main.globalSettingsService = null;
    app_main.globalHotkeyService = null;
    app_main.globalWindowService = null;
    app_main.globalOverlayServer = null;
    app_main.globalIsar = null;
  });

  group('main.dart 与 home_screen.dart 导出门面契约', () {
    test('导出全局变量、顶层转发函数与宿主类型保持一致', () {
      expect(identical(app_main.MainApp, host.MainApp), isTrue);
      expect(
        identical(app_main.OverlayWindowApp, overlay_boot.OverlayWindowApp),
        isTrue,
      );
      expect(
        identical(
          app_main.OverlayWindowAppState,
          overlay_boot.OverlayWindowAppState,
        ),
        isTrue,
      );
      expect(
        identical(GlobalSearchDelegate, home_search.GlobalSearchDelegate),
        isTrue,
      );

      expect(app_main.globalSettingsService, isNull);
      expect(app_main.globalHotkeyService, isNull);
      expect(app_main.globalWindowService, isNull);
      expect(app_main.globalOverlayServer, isNull);
      expect(app_main.globalIsar, isNull);
      expect(globals.globalIsar, isNull);

      final dummyMap =
          GameMap(name: 'Mirage', backgroundPath: '', iconPath: '');
      final dummyLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      expect(() => app_main.sendOverlayCommand('reload_data'), returnsNormally);
      expect(
        () => app_main.setOverlayActiveMap(dummyMap, dummyLayer),
        returnsNormally,
      );
      expect(() => app_main.clearOverlayActiveMap(), returnsNormally);
    });

    testWidgets('OverlayWindowApp 公开状态契约保留 overlayWindowKey', (tester) async {
      final appKey = GlobalKey<app_main.OverlayWindowAppState>();
      final overlayState = OverlayStateService();
      final visibleNotifier = ValueNotifier<bool>(false);
      addTearDown(overlayState.dispose);
      addTearDown(visibleNotifier.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: app_main.OverlayWindowApp(
            key: appKey,
            initialHotkeys: const <HotkeyAction, HotkeyConfig>{},
            overlayState: overlayState,
            isVisibleListenable: visibleNotifier,
            onClose: () async {},
            onMinimize: () async {},
          ),
        ),
      );

      expect(appKey.currentState, isNotNull);
      expect(appKey.currentState!.overlayWindowKey.currentState, isNotNull);
    });
  });

  group('主窗口引导预填充与旧路径迁移', () {
    test('ensureBuiltinMaps 首次写入全部官方地图并支持旧背景路径迁移', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('bootstrap_maps_test_');
      final isar = await _openTestIsar(tempDir, 'bootstrap_maps');
      try {
        final added = await ensureBuiltinMaps(isar);
        expect(added, builtinMapsConfig.length);

        final allMaps = await isar.gameMaps.where().findAll();
        expect(allMaps.length, builtinMapsConfig.length);

        final nuke = allMaps.firstWhere((m) => m.name == 'Nuke');
        await nuke.layers.load();
        expect(nuke.layers.length, 2);

        final mirage = allMaps.firstWhere((m) => m.name == 'Mirage');
        await isar.writeTxn(() async {
          mirage.backgroundPath = 'assets/backgrounds/mirage_bg.png';
          await isar.gameMaps.put(mirage);
        });

        final secondAdded = await ensureBuiltinMaps(isar);
        expect(secondAdded, 0);

        final migratedMirage = await isar.gameMaps.get(mirage.id);
        expect(
          migratedMirage?.backgroundPath,
          'assets/backgrounds/mirage_bg.webp',
        );
      } finally {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });
  });

  group('HomeScreen、GlobalSearchDelegate 与 AppShell 渲染与交互', () {
    testWidgets(
      'HomeScreen 渲染现役地图、后备图池切换及全局搜索结果',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('home_screen_test_');
          isar = await _openTestIsar(tempDir, 'home_screen');
          _seedSampleHomeDataSync(isar);
        });

        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.light(),
                home: const HomeScreen(),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 500));

          expect(find.text('地图库'), findsOneWidget);
          expect(find.text('3 张地图'), findsOneWidget);
          expect(find.text('Mirage'), findsOneWidget);
          expect(find.text('非现役地图池'), findsOneWidget);
          expect(find.text('含人质图'), findsOneWidget);
          expect(find.text('Cache Custom'), findsOneWidget);
          expect(find.text('添加自定义地图'), findsOneWidget);

          await tester.tap(find.text('非现役地图池'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();

          expect(find.text('非现役地图池'), findsOneWidget);
          expect(find.text('1 张地图 · 含人质图'), findsOneWidget);
          expect(find.text('Overpass'), findsOneWidget);

          await tester.tap(find.byTooltip('返回地图库'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
          expect(find.text('地图库'), findsOneWidget);

          await tester.tap(find.byType(TextField).first);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.enterText(find.byType(TextField).last, '拱门');
          await tester.pump();

          expect(find.text('Mirage A点拱门烟'), findsOneWidget);
          expect(find.text('Mirage'), findsWidgets);

          await tester.tap(find.byIcon(Icons.clear));
          await tester.pump();
          expect(find.text('Mirage A点拱门烟'), findsNothing);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() async {
            await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        }
      },
    );

    testWidgets(
      'AppShell 桌面侧边导航栏渲染并支持页面切换',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('app_shell_test_');
          isar = await _openTestIsar(tempDir, 'app_shell');
          _seedSampleHomeDataSync(isar);
        });

        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: const AppShell(),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 500));

          expect(find.text('Grenade Helper'), findsOneWidget);
          expect(find.text('数据传输'), findsOneWidget);
          expect(find.text('设置'), findsOneWidget);
          expect(find.byTooltip('关于'), findsOneWidget);

          await tester.tap(find.text('数据传输'));
          await tester.pump(const Duration(milliseconds: 100));

          expect(find.text('导入道具包'), findsOneWidget);
          expect(find.text('导出与分享'), findsOneWidget);
          expect(find.text('局域网同步'), findsOneWidget);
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
      },
    );

    testWidgets(
      'AppShell 移动端液态玻璃底栏渲染并支持切换',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('app_shell_mobile_');
          isar = await _openTestIsar(tempDir, 'app_shell_mobile');
          _seedSampleHomeDataSync(isar);
        });

        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.light(),
                home: const AppShell(),
              ),
            ),
          );
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));

          expect(find.text('传输'), findsOneWidget);
          expect(find.text('设置'), findsOneWidget);

          await tester.tap(find.text('传输'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));

          expect(find.text('导入道具包'), findsOneWidget);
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
      },
    );
  });

  group('第六轮首页待删地图隔离与连续删图结算回归', () {
    testWidgets('GlobalSearchDelegate 通过 excludedMapIds 隔离待删地图且搜索自动 Flush',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap mapKeep;
      late GameMap mapDel;

      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('home_excluded_search_');
        isar = await _openTestIsar(tempDir, 'home_excluded_search');
        mapKeep = GameMap(name: 'CustomKeep', backgroundPath: '');
        mapDel = GameMap(name: 'CustomDel', backgroundPath: '');
        final layerKeep =
            MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final layerDel = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final gKeep = Grenade(
          title: '隔离保留烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        final gDel = Grenade(
          title: '隔离待删烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putAllSync([mapKeep, mapDel]);
          isar.mapLayers.putAllSync([layerKeep, layerDel]);
          layerKeep.map.value = mapKeep;
          layerDel.map.value = mapDel;
          layerKeep.map.saveSync();
          layerDel.map.saveSync();
          mapKeep.layers.add(layerKeep);
          mapDel.layers.add(layerDel);
          mapKeep.layers.saveSync();
          mapDel.layers.saveSync();
          isar.grenades.putAllSync([gKeep, gDel]);
          gKeep.layer.value = layerKeep;
          gDel.layer.value = layerDel;
          gKeep.layer.saveSync();
          gDel.layer.saveSync();
        });
      });

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      try {
        // 1) 直接测试 GlobalSearchDelegate 传入 excludedMapIds 时过滤对应地图道具
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: Consumer(
                builder: (ctx, ref, _) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () => showSearch(
                      context: ctx,
                      delegate: home_search.GlobalSearchDelegate(
                        ref,
                        excludedMapIds: {mapDel.id},
                      ),
                    ),
                    child: const Text('打开隔离搜索'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开隔离搜索'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.enterText(find.byType(TextField).last, '隔离');
        await tester.pump();
        expect(find.text('隔离保留烟'), findsOneWidget);
        expect(find.text('隔离待删烟'), findsNothing);
        Navigator.of(tester.element(find.byType(TextField).last)).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));

        // 2) HomeScreen 右滑待删后点顶部搜索应先 flush 结算待删地图再进入搜索
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));
        await tester.drag(find.text('CustomDel'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('已移除「CustomDel」'), findsOneWidget);

        await tester.tap(find.byType(TextField).first);
        await tester.pump();
        for (var i = 0; i < 120; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (isar.gameMaps.getSync(mapDel.id) == null &&
              find.byIcon(Icons.clear).evaluate().isNotEmpty) {
            break;
          }
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(isar.gameMaps.getSync(mapDel.id), isNull);
        expect(find.byIcon(Icons.clear), findsOneWidget);
        await tester.enterText(find.byType(TextField).last, '隔离');
        await tester.pump();
        expect(find.text('隔离保留烟'), findsOneWidget);
        expect(find.text('隔离待删烟'), findsNothing);
        Navigator.of(tester.element(find.byType(TextField).last)).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });

    testWidgets('HomeScreen 连续删除两张自定义地图立即结算前一张，撤销仅恢复第二张',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap map1;
      late GameMap map2;

      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('home_consecutive_del_');
        isar = await _openTestIsar(tempDir, 'home_consecutive_del');
        map1 = GameMap(name: 'FirstMapDel', backgroundPath: '');
        map2 = GameMap(name: 'SecondMapDel', backgroundPath: '');
        final layer1 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final layer2 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putAllSync([map1, map2]);
          isar.mapLayers.putAllSync([layer1, layer2]);
          layer1.map.value = map1;
          layer2.map.value = map2;
          layer1.map.saveSync();
          layer2.map.saveSync();
          map1.layers.add(layer1);
          map2.layers.add(layer2);
          map1.layers.saveSync();
          map2.layers.saveSync();
        });
      });

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));

        await tester.drag(find.text('FirstMapDel'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('已移除「FirstMapDel」'), findsOneWidget);
        expect(isar.gameMaps.getSync(map1.id), isNotNull);

        // 4 秒撤销倒计时未到即紧接删除第二张，应立即触发第一张的物理删除
        await tester.drag(find.text('SecondMapDel'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        for (var i = 0; i < 160; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (isar.gameMaps.getSync(map1.id) == null &&
              find.text('已移除「SecondMapDel」').evaluate().isNotEmpty &&
              find.text('撤销').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(isar.gameMaps.getSync(map1.id), isNull);
        expect(find.text('已移除「SecondMapDel」'), findsOneWidget);
        expect(isar.gameMaps.getSync(map2.id), isNotNull);

        // 点击「撤销」仅恢复第二张，第一张不复活
        await tester.tap(find.text('撤销'));
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text('SecondMapDel'), findsOneWidget);
        expect(find.text('FirstMapDel'), findsNothing);
        expect(isar.gameMaps.getSync(map2.id), isNotNull);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });

    testWidgets('HomeScreen 切离 Tab 与 dispose 自动结算待删地图，搜索先结算后快照 excludedMapIds',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap mapTab;
      late GameMap mapSearch;
      late GameMap mapDispose;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('home_flush_tab_disp_');
        isar = await _openTestIsar(tempDir, 'home_flush_tab_disp');
        mapTab = GameMap(name: 'TabFlushMap', backgroundPath: '');
        mapSearch = GameMap(name: 'SearchFlushMap', backgroundPath: '');
        mapDispose = GameMap(name: 'DisposeFlushMap', backgroundPath: '');
        final layerTab = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final layerSearch =
            MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final layerDispose =
            MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final gSearch = Grenade(
          title: '待删地图专属道具X',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putAllSync([mapTab, mapSearch, mapDispose]);
          isar.mapLayers.putAllSync([layerTab, layerSearch, layerDispose]);
          layerTab.map.value = mapTab;
          layerSearch.map.value = mapSearch;
          layerDispose.map.value = mapDispose;
          layerTab.map.saveSync();
          layerSearch.map.saveSync();
          layerDispose.map.saveSync();
          mapTab.layers.add(layerTab);
          mapSearch.layers.add(layerSearch);
          mapDispose.layers.add(layerDispose);
          mapTab.layers.saveSync();
          mapSearch.layers.saveSync();
          mapDispose.layers.saveSync();
          isar.grenades.putSync(gSearch);
          gSearch.layer.value = layerSearch;
          gSearch.layer.saveSync();
        });
      });

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      try {
        var isActiveTab = true;
        late StateSetter rebuildHome;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: StatefulBuilder(
                builder: (_, setState) {
                  rebuildHome = setState;
                  return HomeScreen(isActiveTab: isActiveTab);
                },
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));

        // 1) 滑动删除第一张后立即切离 Tab，触发 didUpdateWidget 结算物理删除
        await tester.drag(find.text('TabFlushMap'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('已移除「TabFlushMap」'), findsOneWidget);
        expect(isar.gameMaps.getSync(mapTab.id), isNotNull);

        rebuildHome(() => isActiveTab = false);
        await tester.pump();
        for (var i = 0; i < 200; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (isar.gameMaps.getSync(mapTab.id) == null) break;
        }
        expect(isar.gameMaps.getSync(mapTab.id), isNull);

        rebuildHome(() => isActiveTab = true);
        await tester.pump();

        // 2) 滑动删除第二张并在撤销期直接点搜索，先结算物理删库再进搜索快照
        await tester.drag(find.text('SearchFlushMap'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('已移除「SearchFlushMap」'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.search_rounded));
        await tester.pump();
        for (var i = 0; i < 200; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (isar.gameMaps.getSync(mapSearch.id) == null &&
              find.byType(IconButton).evaluate().isNotEmpty) {
            break;
          }
        }
        expect(isar.gameMaps.getSync(mapSearch.id), isNull);
        await tester.enterText(find.byType(TextField).last, '待删地图专属道具X');
        await tester.pump(const Duration(milliseconds: 200));
        expect(
          find.descendant(
            of: find.byType(ListView),
            matching: find.text('待删地图专属道具X'),
          ),
          findsNothing,
        );

        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        // 3) 滑动删除第三张并在 4s 撤销期内直接销毁 HomeScreen，dispose 应物理清除
        await tester.drag(find.text('DisposeFlushMap'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('已移除「DisposeFlushMap」'), findsOneWidget);
        expect(isar.gameMaps.getSync(mapDispose.id), isNotNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        for (var i = 0; i < 200; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (isar.gameMaps.getSync(mapDispose.id) == null) break;
        }
        expect(isar.gameMaps.getSync(mapDispose.id), isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });

    testWidgets('HomeScreen 左滑删除在 4s 撤销条可见期卸载时关闭全局 SnackBar 不残留僵尸撤销条',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap targetMap;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('home_snack_dispose_');
        isar = await _openTestIsar(tempDir, 'home_snack_dispose');
        targetMap = GameMap(name: 'ZombieSnackMap', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(targetMap);
          isar.mapLayers.putSync(layer);
          layer.map.value = targetMap;
          layer.map.saveSync();
          targetMap.layers.add(layer);
          targetMap.layers.saveSync();
        });
      });

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      try {
        var showHome = true;
        late StateSetter rebuildRoot;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: StatefulBuilder(
                builder: (_, setState) {
                  rebuildRoot = setState;
                  return showHome
                      ? const HomeScreen(isActiveTab: true)
                      : const Scaffold(body: Center(child: Text('已切换页面')));
                },
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));

        await tester.drag(find.text('ZombieSnackMap'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('已移除「ZombieSnackMap」'), findsOneWidget);
        expect(find.byType(SnackBar), findsOneWidget);
        expect(isar.gameMaps.getSync(targetMap.id), isNotNull);

        // 保留顶层 MaterialApp(ScaffoldMessenger) 存活，仅卸载 HomeScreen 触发 dispose
        rebuildRoot(() => showHome = false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('已切换页面'), findsOneWidget);
        expect(find.text('已移除「ZombieSnackMap」'), findsNothing);
        expect(find.byType(SnackBar), findsNothing);

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (isar.gameMaps.getSync(targetMap.id) == null) break;
        }
        expect(isar.gameMaps.getSync(targetMap.id), isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });
  });

  group('第十轮 WindowService 队列容错与首页添加弹窗生命周期回归', () {
    test('WindowService 前驱显隐队列任务抛错后后续入队任务仍照常执行不被吞掉', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await Directory.systemTemp.createTemp('gh_win_q_err_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const trayChannel = MethodChannel('tray_manager');
      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, (call) async => true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async => null);

      final settings = SettingsService();
      await settings.init();
      final hotkeyService = _ThrowingOnceHotkeyService(settings);
      await hotkeyService.init();
      final windowService = WindowService(settings)
        ..setHotkeyService(hotkeyService);
      addTearDown(() async {
        await windowService.dispose();
        await hotkeyService.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      var showCalls = 0;
      var hideCalls = 0;
      windowService.onShowOverlay = () => showCalls++;
      windowService.onHideOverlay = () => hideCalls++;

      hotkeyService.throwNextRegister = true;
      await expectLater(
        windowService.showOverlay(),
        throwsA(isA<StateError>()),
      );

      // 前驱失败后后续入队 hideOverlay / showOverlay 仍必须正常执行完毕
      await windowService.hideOverlay();
      expect(hideCalls, 1);
      await windowService.showOverlay();
      expect(showCalls, 1);
      expect(windowService.isOverlayVisible, isTrue);
    });

    testWidgets(
        'HomeScreen._showAddCustomMapDialog 等待文件选择返回期间关闭弹窗不抛 setState after dispose',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_home_add_dlg_disp_');
        isar = await _openTestIsar(tempDir, 'home_add_dlg_disp');
        _seedSampleHomeDataSync(isar);
      });

      final picker = _DelayedCustomMapFilePicker();
      FilePicker.platform = picker;
      addTearDown(() async {
        FilePicker.platform = FilePickerWindows();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const HomeScreen(isActiveTab: true),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));

      await tester.scrollUntilVisible(
        find.byType(AddCustomMapCard),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byType(AddCustomMapCard));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('添加自定义地图'),
        ),
        findsOneWidget,
      );

      // 1) 雷达图选择挂起期间关闭弹窗再返回文件路径
      final radarGate = Completer<FilePickerResult?>();
      picker.nextGate = radarGate;
      await tester.tap(find.text('选择图片'));
      await tester.pump();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      radarGate.complete(
        FilePickerResult([
          PlatformFile(
            name: 'radar.png',
            path: p.join(tempDir.path, 'radar.png'),
            size: 10,
          ),
        ]),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      // 2) 背景图与地图图标选择挂起期间关闭弹窗再返回文件路径，均不抛异常
      for (final buttonLabel in ['选择背景', '选择图标']) {
        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pumpAndSettle();
        final gate = Completer<FilePickerResult?>();
        picker.nextGate = gate;
        await tester.tap(find.text(buttonLabel));
        await tester.pump();
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        gate.complete(
          FilePickerResult([
            PlatformFile(
              name: 'asset.png',
              path: p.join(tempDir.path, 'asset.png'),
              size: 10,
            ),
          ]),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets(
        'MainApp._showOverlay 在 server.trySendCommand(show_overlay) 返回 false 时抛 StateError 并回滚显隐',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_main_show_fail_');
        isar = await _openTestIsar(tempDir, 'main_show_fail');
      });

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const winChannel = MethodChannel('window_manager');
      const trayChannel = MethodChannel('tray_manager');
      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tempDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async => true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, (call) async => true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async => null);

      final settings = SettingsService();
      await tester.runAsync(() => settings.init());
      final hotkeyService = _NoOpInitHotkeyService(settings);
      final windowService = _NoOpInitWindowService(settings)
        ..setHotkeyService(hotkeyService);
      final failServer = _FailShowCmdOverlayIpcServer(
        isar: isar,
        settingsService: settings,
      );
      app_main.globalIsar = isar;
      app_main.globalSettingsService = settings;
      app_main.globalHotkeyService = hotkeyService;
      app_main.globalWindowService = windowService;
      app_main.globalOverlayServer = failServer;

      addTearDown(() async {
        app_main.globalIsar = null;
        app_main.globalSettingsService = null;
        app_main.globalHotkeyService = null;
        app_main.globalWindowService = null;
        app_main.globalOverlayServer = null;
        await tester.runAsync(() async {
          await failServer.dispose();
          await windowService.dispose();
          await hotkeyService.dispose();
        });
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: const app_main.MainApp(),
        ),
      );
      await tester.pump();
      expect(windowService.onShowOverlay, isNotNull);

      // 设置期望可见态后直接触发 _showOverlay()，验证 trySendCommand 返回 false 抛出 StateError
      windowService.isOverlayVisible = true;
      await expectLater(windowService.onShowOverlay!(), throwsStateError);
      windowService.isOverlayVisible = false;

      // 通过 WindowService.showOverlay() 触发完整回滚路径，确认状态回滚为 false
      await windowService.showOverlay();
      expect(windowService.isOverlayVisible, isFalse);

      // 推进时间排空 MainApp.initState 内部 1s/2s 延时回调再安全卸载，并等待桌面配置 I/O 落盘结束避免跨用例占锁
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      for (var i = 0; i < 12; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      expect(tester.takeException(), isNull);
    });
  });

  group('第十五轮 MainApp 监听串行弹窗与 WindowService/HomeScreen 关库防漏删回归', () {
    testWidgets(
        'MainApp 监听 globalSettingsService 同步视觉 Provider 与图标风格，更新弹窗与赞助提醒串行互斥',
        (tester) async {
      SharedPreferences.setMockInitialValues({
        'app_launch_count': 9,
        'donation_dialog_shown': false,
      });
      PackageInfo.setMockInitialValues(
        appName: 'GrenadeHelper',
        packageName: 'com.example.grenade_helper',
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );
      final prevDesktop = SettingsService.debugIsDesktopOverride;
      SettingsService.debugIsDesktopOverride = false;
      addTearDown(() => SettingsService.debugIsDesktopOverride = prevDesktop);
      final prevLegacy = GrenadeTypeIcon.useLegacy;
      addTearDown(() => GrenadeTypeIcon.useLegacy = prevLegacy);

      late Directory tempDir;
      late Isar isar;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_main_sync_dlg_');
        isar = await _openTestIsar(tempDir, 'main_sync_dlg');
      });

      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      const pkgChannel =
          MethodChannel('dev.fluttercommunity.plus/package_info');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async => null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              pkgChannel,
              (call) async => {
                    'appName': 'GrenadeHelper',
                    'packageName': 'com.example.grenade_helper',
                    'version': '1.0.0',
                    'buildNumber': '1',
                    'buildSignature': '',
                  });

      final settings = SettingsService();
      await tester.runAsync(() => settings.init());
      app_main.globalIsar = isar;
      app_main.globalSettingsService = settings;

      addTearDown(() async {
        app_main.globalIsar = null;
        app_main.globalSettingsService = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pkgChannel, null);
        await tester.runAsync(() async {
          if (isar.isOpen) {
            await isar.writeTxn(() async {});
            await isar.close(deleteFromDisk: true);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      });

      final prevHttpOverrides = HttpOverrides.current;
      addTearDown(() => HttpOverrides.global = prevHttpOverrides);

      final container = ProviderContainer(
        overrides: [isarProvider.overrideWithValue(isar)],
      );
      addTearDown(container.dispose);

      try {
        // 1) 有新版本更新时，仅弹更新弹窗，赞助提醒延后不重叠弹出
        HttpOverrides.global = _MockUpdateHttpOverrides(hasUpdate: true);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const app_main.MainApp(),
          ),
        );
        await tester.pump();
        await settings.setThemeMode(1);
        await settings.setMapLineColor(0xFF00BCD4);
        await settings.setMapLineOpacity(0.35);
        await settings.setImpactAreaOpacity(0.45);
        await settings.setMapMarkerUseEmoji(true);
        await tester.pump();
        expect(container.read(themeModeProvider), 1);
        expect(container.read(mapLineColorProvider), 0xFF00BCD4);
        expect(container.read(mapLineOpacityProvider), closeTo(0.35, 1e-6));
        expect(container.read(impactAreaOpacityProvider), closeTo(0.45, 1e-6));
        expect(GrenadeTypeIcon.useLegacy, isTrue);

        await tester.pump(const Duration(seconds: 2));
        await tester.pump();
        expect(find.textContaining('发现新版本'), findsOneWidget);
        expect(find.text('爱发电 · 支持作者'), findsNothing);
        expect(settings.isDonationDialogShown(), isFalse);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));

        // 2) 无新版本且启动次数达到阈值时，弹出赞助提醒并标记已展示
        HttpOverrides.global = _MockUpdateHttpOverrides(hasUpdate: false);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const app_main.MainApp(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        await tester.pump();
        expect(find.text('爱发电 · 支持作者'), findsOneWidget);
        expect(settings.isDonationDialogShown(), isTrue);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      }
    });

    test(
        'WindowService 关库前执行钩子、关窗异常复位 _exitFuture 允许重试且保持退出锁、代次早退注销热键与 dispose 守卫',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await Directory.systemTemp.createTemp('gh_win_exit_hook_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const winChannel = MethodChannel('window_manager');
      const trayChannel = MethodChannel('tray_manager');
      var throwOnClose = true;
      var windowCloseCalls = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, (call) async => true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async {
        if (call.method == 'close') {
          windowCloseCalls++;
          if (throwOnClose) {
            throwOnClose = false;
            throw PlatformException(code: 'close_failed');
          }
        }
        return true;
      });

      final settings = SettingsService();
      await settings.init();
      final hotkey = _CountingOverlayHotkeyService(settings);
      await hotkey.init();
      var overlayShownCalls = 0;
      final windowService = WindowService(settings)
        ..setHotkeyService(hotkey)
        ..onShowOverlay = () {
          overlayShownCalls++;
        };
      addTearDown(() async {
        await windowService.dispose();
        await hotkey.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, null);
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      // 1) showOverlay 在 registerOverlayHotkeys 期间被 hideOverlay 抢占，代次早退时注销热键
      final regGate = Completer<void>();
      final regEntered = Completer<void>();
      hotkey.registerGate = regGate;
      hotkey.registerEntered = regEntered;
      final showFut = windowService.showOverlay();
      await regEntered.future;
      final hideFut = windowService.hideOverlay();
      regGate.complete();
      await Future.wait([showFut, hideFut]);
      expect(hotkey.unregisterCalls, greaterThanOrEqualTo(1));

      // 2) forceExitApp 在 onCloseDatabase 前执行钩子；若关窗异常仅复位 _exitFuture 保留 _isExiting 拦截后续显屏且允许重试
      final callOrder = <String>[];
      windowService.addBeforeCloseDatabaseHook(() async {
        callOrder.add('hook');
      });
      windowService.onCloseDatabase = () async {
        callOrder.add('closeDb');
      };
      final shownBeforeExit = overlayShownCalls;
      await windowService.forceExitApp();
      expect(callOrder, ['hook', 'closeDb']);
      expect(windowCloseCalls, 1);

      await windowService.showOverlay();
      expect(overlayShownCalls, shownBeforeExit);

      await windowService.forceExitApp();
      expect(windowCloseCalls, 2);

      // 3) dispose 后注册钩子与 init 均被守卫忽略
      await windowService.dispose();
      var afterDisposeHookRan = false;
      windowService.addBeforeCloseDatabaseHook(() async {
        afterDisposeHookRan = true;
      });
      await windowService.init();
      expect(afterDisposeHookRan, isFalse);
    });

    testWidgets(
        'HomeScreen 撤销期内切入子地图前先冲刷待删队列且不跨页弹条，WindowService 关库钩子兜底删除',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      SharedPreferences.setMockInitialValues({});
      late Directory tempDir;
      late Isar isar;
      late GameMap mapDelA;
      late GameMap mapDelB;
      late GameMap mapKeep;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_home_enter_flush_');
        isar = await _openTestIsar(tempDir, 'home_enter_flush');
        mapDelA = GameMap(name: 'SwipeDelMapA', backgroundPath: '');
        mapDelB = GameMap(name: 'SwipeDelMapB', backgroundPath: '');
        mapKeep = GameMap(name: 'KeepEnterMap', backgroundPath: '');
        for (final m in [mapDelA, mapDelB, mapKeep]) {
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          isar.writeTxnSync(() {
            isar.gameMaps.putSync(m);
            isar.mapLayers.putSync(layer);
            layer.map.value = m;
            layer.map.saveSync();
            m.layers.add(layer);
            m.layers.saveSync();
          });
        }
      });

      final settings = SettingsService();
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const winChannel = MethodChannel('window_manager');
      const trayChannel = MethodChannel('tray_manager');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tempDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async => true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, (call) async => true);
      final windowService = _NoOpInitWindowService(settings);
      app_main.globalWindowService = windowService;

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(isActiveTab: true),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));

        // 1) 左滑删除 mapDelA 后在撤销期内直接点入 mapKeep，进入子地图前已先冲刷删库且不跨页残留弹条
        await tester.drag(find.text('SwipeDelMapA'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('已移除「SwipeDelMapA」'), findsOneWidget);
        expect(isar.gameMaps.getSync(mapDelA.id), isNotNull);

        await tester.tap(find.text('KeepEnterMap'));
        await tester.pump();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)));
          await tester.pump(const Duration(milliseconds: 40));
          if (find.byType(MapScreen).evaluate().isNotEmpty &&
              isar.gameMaps.getSync(mapDelA.id) == null) {
            break;
          }
        }
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(find.byType(MapScreen), findsOneWidget);
        expect(isar.gameMaps.getSync(mapDelA.id), isNull);
        expect(find.text('已移除「SwipeDelMapA」'), findsNothing);

        // 返回 HomeScreen 后左滑删除 mapDelB，在撤销期内直接触发 WindowService 关库前钩子冲刷删除
        Navigator.of(tester.element(find.byType(MapScreen))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        for (var i = 0; i < 100; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.text('SwipeDelMapB').evaluate().isNotEmpty) break;
        }
        await tester.drag(find.text('SwipeDelMapB'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(isar.gameMaps.getSync(mapDelB.id), isNotNull);

        var dbClosedInExit = false;
        var deletedBeforeCloseDb = false;
        windowService.onCloseDatabase = () async {
          // 关库前钩子必须已完成物理删库
          deletedBeforeCloseDb = isar.gameMaps.getSync(mapDelB.id) == null;
          dbClosedInExit = true;
        };
        var exitDone = false;
        final exitFut = windowService.forceExitApp().whenComplete(() {
          exitDone = true;
        });
        for (var i = 0; i < 200 && !exitDone; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        expect(exitDone, isTrue);
        await exitFut;
        expect(deletedBeforeCloseDb, isTrue);
        expect(dbClosedInExit, isTrue);
        expect(isar.gameMaps.getSync(mapDelB.id), isNull);
        expect(tester.takeException(), isNull);
      } finally {
        app_main.globalWindowService = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, null);
        await tester.runAsync(() => isar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await tester.runAsync(() async {
          await windowService.dispose();
          await Future<void>.delayed(const Duration(milliseconds: 80));
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });
  });

  group('UI-08 首页全局搜索与添加自定义地图弹窗防重入回归', () {
    testWidgets(
        'HomeScreen 连点全局搜索框与待删期间连点添加自定义地图均只推入单层路由/弹窗',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap mapToDelete;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_ui08_home_');
        isar = await _openTestIsar(tempDir, 'ui08_home');
        _seedSampleHomeDataSync(isar);
        mapToDelete = GameMap(name: 'FlushTargetCustom', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(mapToDelete);
          isar.mapLayers.putSync(layer);
          layer.map.value = mapToDelete;
          layer.map.saveSync();
          mapToDelete.layers.add(layer);
          mapToDelete.layers.saveSync();
        });
      });

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(isActiveTab: true),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));

        // 1) 连点全局搜索框仅推入 1 层搜索页，单次返回即回首页且可再次打开
        final searchFieldFinder = find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.hintText == '搜索全部道具',
        );
        final onSearchTap = tester.widget<TextField>(searchFieldFinder).onTap!;
        unawaited(Future<void>.sync(onSearchTap));
        unawaited(Future<void>.sync(onSearchTap));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (find.byIcon(Icons.arrow_back).evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        expect(find.byIcon(Icons.arrow_back), findsOneWidget);

        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pumpAndSettle();
        expect(find.text('地图库'), findsOneWidget);

        await tester.tap(searchFieldFinder);
        await tester.pumpAndSettle();
        expect(find.byIcon(Icons.arrow_back), findsOneWidget);
        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pumpAndSettle();

        // 2) 待删队列非空时连点“添加自定义地图”，仅弹出 1 个 AlertDialog，关闭后可重开
        await tester.drag(
          find.text('FlushTargetCustom'),
          const Offset(-500, 0),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('已移除「FlushTargetCustom」'), findsOneWidget);

        await tester.scrollUntilVisible(
          find.byType(AddCustomMapCard),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.byType(AddCustomMapCard));
        await tester.tap(find.byType(AddCustomMapCard));
        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (find.byType(AlertDialog).evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);

        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.runAsync(() => isar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });
      }
    });
  });

  group('第二轮 CORE-R2-02/03 待删协调与首页路由防错层回归', () {
    test('MapManagementService 待删刷新回调按 Isar 隔离、支持精确注销且单回调异常不阻塞后续', () async {
      final dirA = await Directory.systemTemp.createTemp('gh_flusher_a_');
      final dirB = await Directory.systemTemp.createTemp('gh_flusher_b_');
      final isarA = await _openTestIsar(dirA, 'flusher_a');
      final isarB = await _openTestIsar(dirB, 'flusher_b');

      var callsA1 = 0;
      var callsA2 = 0;
      var callsB = 0;
      Future<void> cbA1() async {
        callsA1++;
      }

      Future<void> cbAThrow() async {
        throw StateError('simulated flusher failure');
      }

      Future<void> cbA2() async {
        callsA2++;
      }

      Future<void> cbB() async {
        callsB++;
      }

      addTearDown(() async {
        MapManagementService.unregisterPendingDeleteFlusher(isarA, cbA1);
        MapManagementService.unregisterPendingDeleteFlusher(isarA, cbAThrow);
        MapManagementService.unregisterPendingDeleteFlusher(isarA, cbA2);
        MapManagementService.unregisterPendingDeleteFlusher(isarB, cbB);
        if (isarA.isOpen) await isarA.close(deleteFromDisk: true);
        if (isarB.isOpen) await isarB.close(deleteFromDisk: true);
        if (await dirA.exists()) await dirA.delete(recursive: true);
        if (await dirB.exists()) await dirB.delete(recursive: true);
      });

      MapManagementService.registerPendingDeleteFlusher(isarA, cbA1);
      MapManagementService.registerPendingDeleteFlusher(isarA, cbAThrow);
      MapManagementService.registerPendingDeleteFlusher(isarA, cbA2);
      MapManagementService.registerPendingDeleteFlusher(isarB, cbB);

      await MapManagementService.flushRegisteredPendingDeletes(isarA);
      expect(callsA1, 1);
      expect(callsA2, 1);
      expect(callsB, 0);

      MapManagementService.unregisterPendingDeleteFlusher(isarA, cbA1);
      await MapManagementService.flushRegisteredPendingDeletes(isarA);
      expect(callsA1, 1);
      expect(callsA2, 2);
      expect(callsB, 0);
    });

    testWidgets(
        'CORE-R2-03: _openGlobalSearch 与 _showAddCustomMapDialog 待删 flush 期间进图不再错层弹出',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap mapSearchDel;
      late GameMap mapAddDel;
      late GameMap mapKeep;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r203_route_');
        isar = await _openTestIsar(tempDir, 'r203_route');
        mapSearchDel = GameMap(name: 'R203SearchDel', backgroundPath: '');
        mapAddDel = GameMap(name: 'R203AddDel', backgroundPath: '');
        mapKeep = GameMap(name: 'R203KeepMap', backgroundPath: '');
        for (final m in [mapSearchDel, mapAddDel, mapKeep]) {
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          isar.writeTxnSync(() {
            isar.gameMaps.putSync(m);
            isar.mapLayers.putSync(layer);
            layer.map.value = m;
            layer.map.saveSync();
            m.layers.add(layer);
            m.layers.saveSync();
          });
        }
      });

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(isActiveTab: true),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));

        // 1) 待删期触发 _openGlobalSearch 后未等 flush 完成即点入地图，不应再错层弹出搜索页
        await tester.drag(find.text('R203SearchDel'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('已移除「R203SearchDel」'), findsOneWidget);

        final searchFieldFinder = find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.hintText == '搜索全部道具',
        );
        unawaited(
          Future<void>.sync(tester.widget<TextField>(searchFieldFinder).onTap!),
        );
        await tester.tap(find.text('R203KeepMap'));
        await tester.pump();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(MapScreen).evaluate().isNotEmpty &&
              isar.gameMaps.getSync(mapSearchDel.id) == null) {
            break;
          }
        }
        await tester.pumpAndSettle();
        expect(find.byType(MapScreen), findsOneWidget);
        expect(
          ModalRoute.of(tester.element(find.byType(MapScreen)))?.isCurrent,
          isTrue,
        );
        expect(isar.gameMaps.getSync(mapSearchDel.id), isNull);

        Navigator.of(tester.element(find.byType(MapScreen))).pop();
        await tester.pumpAndSettle();

        // 2) 待删期触发 _showAddCustomMapDialog 后立即点入地图，不应在 MapScreen 之上错层弹出建图框
        await tester.drag(find.text('R203AddDel'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('已移除「R203AddDel」'), findsOneWidget);

        await tester.scrollUntilVisible(
          find.byType(AddCustomMapCard),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        final addCard = tester.widget<AddCustomMapCard>(
          find.byType(AddCustomMapCard),
        );
        unawaited(Future<void>.sync(addCard.onTap));
        await tester.tap(find.text('R203KeepMap'));
        await tester.pump();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(MapScreen).evaluate().isNotEmpty &&
              isar.gameMaps.getSync(mapAddDel.id) == null) {
            break;
          }
        }
        await tester.pumpAndSettle();
        expect(find.byType(MapScreen), findsOneWidget);
        expect(
          ModalRoute.of(tester.element(find.byType(MapScreen)))?.isCurrent,
          isTrue,
        );
        expect(find.byType(AlertDialog), findsNothing);
        expect(isar.gameMaps.getSync(mapAddDel.id), isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.runAsync(() => isar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });
      }
    });

    testWidgets(
        'CORE-R2-03: _showAddCustomMapDialog 异步提交期间 PopScope 阻止遮罩与返回键关闭，非提交态仍可关闭',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar isar;
      late File sampleRadarFile;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r203_popscope_');
        isar = await _openTestIsar(tempDir, 'r203_popscope');
        _seedSampleHomeDataSync(isar);
        sampleRadarFile = File(p.join(tempDir.path, 'radar_src.png'));
        await sampleRadarFile.writeAsBytes(const [1, 2, 3, 4], flush: true);
      });

      final picker = _DelayedCustomMapFilePicker();
      FilePicker.platform = picker;
      addTearDown(() async {
        FilePicker.platform = FilePickerWindows();
        await tester.runAsync(() => isar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });
      });

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const HomeScreen(isActiveTab: true),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));

      await tester.scrollUntilVisible(
        find.byType(AddCustomMapCard),
        300,
        scrollable: find.byType(Scrollable).first,
      );

      // 1) 非提交态点返回键仍可正常关闭弹窗
      await tester.tap(find.byType(AddCustomMapCard));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);

      // 2) 填写名称与雷达图后点击“添加”，提交途中点遮罩与系统返回均被 PopScope 拦截
      await tester.tap(find.byType(AddCustomMapCard));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ),
        'AsyncSubmitGuardMap',
      );
      final radarGate = Completer<FilePickerResult?>();
      picker.nextGate = radarGate;
      await tester.tap(find.text('选择图片'));
      await tester.pump();
      radarGate.complete(
        FilePickerResult([
          PlatformFile(
            name: 'radar_src.png',
            path: sampleRadarFile.path,
            size: 4,
          ),
        ]),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('添加'));
      await tester.pump();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(
        tester.widget<TextButton>(find.widgetWithText(TextButton, '取消')).onPressed,
        isNull,
      );

      await tester.tapAt(const Offset(10, 10));
      await tester.pump();
      expect(find.byType(AlertDialog), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.byType(AlertDialog), findsOneWidget);

      for (var i = 0; i < 80; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (find.byType(AlertDialog).evaluate().isEmpty) break;
      }
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      final created = isar.gameMaps
          .filter()
          .nameEqualTo('AsyncSubmitGuardMap')
          .findFirstSync();
      expect(created, isNotNull);
      expect(tester.takeException(), isNull);
    });
  });

  group('第三轮全局搜索结果视图刷新回归', () {
    testWidgets(
        'GlobalSearchDelegate 在 results 视图中点击已删项与从详情修改/删除返回后立即刷新列表',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar isar;
      late Grenade gA;
      late Grenade gB;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('home_search_refresh_');
        isar = await _openTestIsar(tempDir, 'home_search_refresh');
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gA = Grenade(
          title: '搜索刷新道具A',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        gB = Grenade(
          title: '搜索刷新道具B',
          type: GrenadeType.flash,
          xRatio: 0.5,
          yRatio: 0.5,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([gA, gB]);
          for (final g in [gA, gB]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
      });

      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      home_search.GlobalSearchDelegate? delegate;
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: Consumer(
                builder: (ctx, ref, _) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () {
                      delegate = home_search.GlobalSearchDelegate(ref);
                      showSearch(context: ctx, delegate: delegate!);
                    },
                    child: const Text('打开全局搜索'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开全局搜索'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        await tester.enterText(find.byType(TextField).last, '搜索刷新道具');
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text('搜索刷新道具A'), findsOneWidget);
        expect(find.text('搜索刷新道具B'), findsOneWidget);

        // 1) results 视图下道具被外部删除，点击后走 latest == null 分支应立即刷新移出列表
        await tester.runAsync(() async {
          await isar.writeTxn(() async => isar.grenades.delete(gA.id));
        });
        await tester.tap(find.text('搜索刷新道具A'));
        await tester.pump();
        expect(find.text('搜索刷新道具A'), findsNothing);
        expect(find.text('搜索刷新道具B'), findsOneWidget);

        // 2) results 视图下进入 GrenadeDetailScreen 修改标题并返回后应立即刷新列表
        await tester.tap(find.text('搜索刷新道具B'));
        await tester.pump();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty) {
            break;
          }
        }
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);

        await tester.runAsync(() async {
          await isar.writeTxn(() async {
            final latest = await isar.grenades.get(gB.id);
            if (latest != null) {
              latest.title = '搜索刷新道具B-已修改';
              latest.type = GrenadeType.molotov;
              await isar.grenades.put(latest);
            }
          });
        });

        Navigator.of(tester.element(find.byType(GrenadeDetailScreen))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('搜索刷新道具B-已修改'), findsOneWidget);
        expect(find.text('搜索刷新道具B'), findsNothing);

        // 3) 再次进入详情后删除道具并返回，results 视图应立即移除该条目
        await tester.tap(find.text('搜索刷新道具B-已修改'));
        await tester.pump();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty) {
            break;
          }
        }
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);

        await tester.runAsync(() async {
          await isar.writeTxn(() async => isar.grenades.delete(gB.id));
        });
        Navigator.of(tester.element(find.byType(GrenadeDetailScreen))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('搜索刷新道具B-已修改'), findsNothing);
        expect(tester.takeException(), isNull);

        Navigator.of(tester.element(find.byType(TextField).last)).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        delegate?.dispose();
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 8; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });
  });

  group('第四轮 R4-CORE-06 回归', () {
    testWidgets(
      'R4-CORE-06: 添加自定义地图在初始化系统标签失败时回滚已写入地图/楼层/标签/区域并清理拷贝文件',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar realIsar;
        late File radarFile;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r4_map_rollback_');
          realIsar = await _openTestIsar(tempDir, 'r4_map_rollback');
          radarFile = File(p.join(tempDir.path, 'radar_src.png'));
          await radarFile.writeAsBytes(const [
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
          ]);
        });

        FilePicker.platform = _SingleCustomMapImagePicker(radarFile.path);
        final proxyIsar = _FailSecondWriteTxnIsar(realIsar);

        addTearDown(() async {
          FilePicker.platform = FilePickerWindows();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (realIsar.isOpen) await realIsar.close(deleteFromDisk: true);
            if (await tempDir.exists()) await tempDir.delete(recursive: true);
          });
        });

        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.byType(AddCustomMapCard),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pumpAndSettle();

        await tester.enterText(find.byType(TextField).last, 'RollbackCustomMap');
        await tester.tap(find.text('选择图片'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('添加'));
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.textContaining('添加失败').evaluate().isNotEmpty) break;
        }
        expect(find.textContaining('添加失败'), findsOneWidget);

        // 校验 newMap / newLayer / tags / mapAreas 全部回滚，拷贝文件也被删除
        final maps =
            await tester.runAsync(() => realIsar.gameMaps.where().findAll());
        final layers =
            await tester.runAsync(() => realIsar.mapLayers.where().findAll());
        final tags =
            await tester.runAsync(() => realIsar.tags.where().findAll());
        final areas =
            await tester.runAsync(() => realIsar.mapAreas.where().findAll());
        expect(maps, isEmpty);
        expect(layers, isEmpty);
        expect(tags, isEmpty);
        expect(areas, isEmpty);

        final pngFiles = tempDir
            .listSync()
            .whereType<File>()
            .where((f) => p.extension(f.path).toLowerCase() == '.png')
            .toList();
        expect(pngFiles.map((f) => p.basename(f.path)).toList(), ['radar_src.png']);
      },
    );
  });

  group('第八轮 PAGE-02 全局搜索楼层展示与 Delegate 释放回归', () {
    testWidgets(
      'GlobalSearchDelegate 多楼层地图副标题展示楼层名，HomeScreen 搜索关闭后安全释放不异常',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_search_layer_');
          isar = await _openTestIsar(tempDir, 'search_layer');
          final multiMap = GameMap(name: 'Vertigo', backgroundPath: '');
          final upperLayer =
              MapLayer(name: '上层', assetPath: '', sortOrder: 0);
          final lowerLayer =
              MapLayer(name: '下层', assetPath: '', sortOrder: 1);
          final singleMap = GameMap(name: 'Mirage', backgroundPath: '');
          final singleLayer =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final gMulti = Grenade(
            title: '搜索楼层道具A',
            type: GrenadeType.smoke,
            xRatio: 0.4,
            yRatio: 0.4,
          );
          final gSingle = Grenade(
            title: '搜索楼层道具B',
            type: GrenadeType.flash,
            xRatio: 0.5,
            yRatio: 0.5,
          );
          await isar.writeTxn(() async {
            await isar.gameMaps.putAll([multiMap, singleMap]);
            await isar.mapLayers.putAll([upperLayer, lowerLayer, singleLayer]);
            upperLayer.map.value = multiMap;
            lowerLayer.map.value = multiMap;
            singleLayer.map.value = singleMap;
            await upperLayer.map.save();
            await lowerLayer.map.save();
            await singleLayer.map.save();
            multiMap.layers.addAll([upperLayer, lowerLayer]);
            singleMap.layers.add(singleLayer);
            await multiMap.layers.save();
            await singleMap.layers.save();
            await isar.grenades.putAll([gMulti, gSingle]);
            gMulti.layer.value = lowerLayer;
            gSingle.layer.value = singleLayer;
            await gMulti.layer.save();
            await gSingle.layer.save();
          });
        });

        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.light(),
                home: const HomeScreen(),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 500));

          await tester.tap(find.byType(TextField).first);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.enterText(find.byType(TextField).last, '搜索楼层道具');
          await tester.pump();

          expect(find.text('搜索楼层道具A'), findsOneWidget);
          expect(find.text('Vertigo · 下层'), findsOneWidget);
          expect(find.text('搜索楼层道具B'), findsOneWidget);
          expect(find.text('Mirage'), findsWidgets);
          expect(find.text('Mirage · Default'), findsNothing);

          // 关闭全局搜索触发 finally 中的 delegate.dispose()，随后可再次打开搜索无异常
          await tester.tap(find.byIcon(Icons.arrow_back));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));

          await tester.tap(find.byType(TextField).first);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.tap(find.byIcon(Icons.arrow_back));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        }
      },
    );

    testWidgets(
      'HomeScreen 触发关库前钩子并关闭 Isar 后父级重建与卸载不抛 IsarError',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_home_close_guard_');
          isar = await _openTestIsar(tempDir, 'home_close_guard');
          _seedSampleHomeDataSync(isar);
        });

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        const winChannel = MethodChannel('window_manager');
        const trayChannel = MethodChannel('tray_manager');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, (call) async => tempDir.path);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, (call) async => true);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, (call) async => true);

        final settings = SettingsService();
        final windowService = _NoOpInitWindowService(settings);
        app_main.globalWindowService = windowService;
        final activeTabNotifier = ValueNotifier<bool>(true);

        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.light(),
                home: ValueListenableBuilder<bool>(
                  valueListenable: activeTabNotifier,
                  builder: (_, isActive, __) => HomeScreen(
                    isActiveTab: isActive,
                  ),
                ),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 500));
          expect(find.text('Cache Custom'), findsOneWidget);

          // 左滑进入待删倒计时后立即走关库前钩子并关闭 Isar
          await tester.drag(find.text('Cache Custom'), const Offset(-500, 0));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));

          var dbClosedInExit = false;
          windowService.onCloseDatabase = () async {
            if (isar.isOpen) {
              await isar.close(deleteFromDisk: true);
            }
            dbClosedInExit = true;
          };
          var exitDone = false;
          final exitFut = windowService.forceExitApp().whenComplete(() {
            exitDone = true;
          });
          for (var i = 0; i < 200 && !exitDone; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump();
          }
          expect(exitDone, isTrue);
          await exitFut;
          expect(dbClosedInExit, isTrue);
          expect(isar.isOpen, isFalse);

          // 关库后父级触发重建 HomeScreen 与卸载均不得抛出 IsarError
          activeTabNotifier.value = false;
          await tester.pump();
          activeTabNotifier.value = true;
          await tester.pump();
          expect(find.byType(HomeScreen), findsOneWidget);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          expect(tester.takeException(), isNull);
        } finally {
          activeTabNotifier.dispose();
          app_main.globalWindowService = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(winChannel, null);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(trayChannel, null);
          await tester.runAsync(() async {
            await windowService.dispose();
            await Future<void>.delayed(const Duration(milliseconds: 80));
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        }
      },
    );
  });

  group('第十三轮 R13-S7-02 添加自定义地图矮视口滚动回归', () {
    testWidgets(
      'R13-S7-02: _showAddCustomMapDialog 在矮视口下可滚动且无布局溢出',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r13_add_map_');
          isar = await _openTestIsar(tempDir, 'r13_add_map');
        });

        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.physicalSize = const Size(800, 320);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('添加自定义地图'),
          ),
          findsOneWidget,
        );
        final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
        expect(dialog.scrollable, isTrue);

        await tester.ensureVisible(find.text('地图图标（可选）'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
      },
    );
  });

  group('第十四轮 R14-S7-02 主窗口赞助与更新弹窗矮视口滚动回归', () {
    testWidgets(
      'R14-S7-02: _showUpdateDialog(长更新日志) 与 _showDonationDialog 在 640x360 矮视口下可滚动不溢出',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'app_launch_count': 9,
          'donation_dialog_shown': false,
        });
        PackageInfo.setMockInitialValues(
          appName: 'GrenadeHelper',
          packageName: 'com.example.grenade_helper',
          version: '1.0.0',
          buildNumber: '1',
          buildSignature: '',
        );
        final prevDesktop = SettingsService.debugIsDesktopOverride;
        SettingsService.debugIsDesktopOverride = false;
        addTearDown(() => SettingsService.debugIsDesktopOverride = prevDesktop);

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r14_main_dialogs_');
          isar = await _openTestIsar(tempDir, 'r14_main_dialogs');
        });

        const navChannel = MethodChannel('grenade_helper/windows_navigation');
        const pkgChannel =
            MethodChannel('dev.fluttercommunity.plus/package_info');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, (call) async => null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          pkgChannel,
          (call) async => {
            'appName': 'GrenadeHelper',
            'packageName': 'com.example.grenade_helper',
            'version': '1.0.0',
            'buildNumber': '1',
            'buildSignature': '',
          },
        );

        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        app_main.globalIsar = isar;
        app_main.globalSettingsService = settings;

        addTearDown(() async {
          app_main.globalIsar = null;
          app_main.globalSettingsService = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(navChannel, null);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pkgChannel, null);
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.writeTxn(() async {});
              await isar.close(deleteFromDisk: true);
            }
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        });

        final prevHttpOverrides = HttpOverrides.current;
        addTearDown(() => HttpOverrides.global = prevHttpOverrides);

        final container = ProviderContainer(
          overrides: [isarProvider.overrideWithValue(isar)],
        );
        addTearDown(container.dispose);

        tester.view.physicalSize = const Size(640, 360);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final longChangelog = List.generate(
          25,
          (i) => '更新日志第 ${i + 1} 条：修复矮视口滚动溢出并提升桌面端与移动端稳定性',
        ).join('\n');

        try {
          // 1) 长更新日志在 640x360 矮视口下可滚动且不溢出
          HttpOverrides.global = _MockUpdateHttpOverrides(
            hasUpdate: true,
            updateContent: longChangelog,
          );
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: const app_main.MainApp(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(seconds: 2));
          await tester.pump(const Duration(milliseconds: 400));

          expect(tester.takeException(), isNull);
          expect(find.text('发现新版本'), findsOneWidget);
          final updateDialog =
              tester.widget<AlertDialog>(find.byType(AlertDialog));
          expect(updateDialog.scrollable, isTrue);

          final dialogScrollable = find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(Scrollable),
          );
          expect(dialogScrollable, findsOneWidget);
          final scrollState =
              tester.state<ScrollableState>(dialogScrollable);
          expect(scrollState.position.maxScrollExtent, greaterThan(0));

          await tester.ensureVisible(find.text('请选择下载方式:'));
          await tester.pump(const Duration(milliseconds: 400));
          expect(tester.takeException(), isNull);
          expect(scrollState.position.pixels, greaterThan(0));

          await tester.ensureVisible(find.text('稍后提醒'));
          await tester.tap(find.text('稍后提醒'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
          expect(find.byType(AlertDialog), findsNothing);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 2));

          // 2) 赞助提醒弹窗在 640x360 矮视口下可滚动且不溢出
          HttpOverrides.global = _MockUpdateHttpOverrides(hasUpdate: false);
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: const app_main.MainApp(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(seconds: 2));
          await tester.pump(const Duration(milliseconds: 400));

          expect(tester.takeException(), isNull);
          expect(find.text('爱发电 · 支持作者'), findsOneWidget);
          final donationDialog =
              tester.widget<AlertDialog>(find.byType(AlertDialog));
          expect(donationDialog.scrollable, isTrue);

          await tester.ensureVisible(find.text('爱发电 · 支持作者'));
          await tester.pump(const Duration(milliseconds: 400));
          expect(tester.takeException(), isNull);

          await tester.ensureVisible(find.text('下次再说'));
          await tester.tap(find.text('下次再说'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
          expect(find.byType(AlertDialog), findsNothing);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 2));
        }
      },
    );
  });

  group('第十八轮 R18-S7-01 首页建图与主窗口弹窗同帧防连点回归', () {
    testWidgets(
      'R18-S7-01: _showAddCustomMapDialog 同帧连点取消及先取消后添加不穿透 AppShell 且不触发提交',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r18_home_dialog_');
          isar = await _openTestIsar(tempDir, 'r18_home_dialog');
        });

        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: const AppShell(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(AppShell), findsOneWidget);

        // 1) 同帧连点“取消”关闭弹窗且不弹出底层 AppShell
        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('添加自定义地图'),
          ),
          findsOneWidget,
        );

        final cancelBtn1 = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('取消'),
            matching: find.byType(TextButton),
          ),
        );
        cancelBtn1.onPressed!();
        cancelBtn1.onPressed!();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byType(AppShell), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 2) 同帧先点“取消”再点“添加”不触发提交且不穿透 AppShell
        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.enterText(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(TextField),
          ),
          'R18Cache',
        );
        await tester.pump();

        final cancelBtn2 = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('取消'),
            matching: find.byType(TextButton),
          ),
        );
        final addBtn = tester.widget<FilledButton>(
          find.ancestor(
            of: find.text('添加'),
            matching: find.byType(FilledButton),
          ),
        );
        cancelBtn2.onPressed!();
        addBtn.onPressed!();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byType(AppShell), findsOneWidget);
        expect(find.text('请先选择雷达图'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R18-S7-01: _showUpdateDialog 与 _showDonationDialog 同帧连点取消不弹出根路由 AppShell',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'app_launch_count': 9,
          'donation_dialog_shown': false,
        });
        PackageInfo.setMockInitialValues(
          appName: 'GrenadeHelper',
          packageName: 'com.example.grenade_helper',
          version: '1.0.0',
          buildNumber: '1',
          buildSignature: '',
        );
        final prevDesktop = SettingsService.debugIsDesktopOverride;
        SettingsService.debugIsDesktopOverride = false;
        addTearDown(() => SettingsService.debugIsDesktopOverride = prevDesktop);

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r18_main_dialogs_');
          isar = await _openTestIsar(tempDir, 'r18_main_dialogs');
        });

        const navChannel = MethodChannel('grenade_helper/windows_navigation');
        const pkgChannel =
            MethodChannel('dev.fluttercommunity.plus/package_info');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, (call) async => null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          pkgChannel,
          (call) async => {
            'appName': 'GrenadeHelper',
            'packageName': 'com.example.grenade_helper',
            'version': '1.0.0',
            'buildNumber': '1',
            'buildSignature': '',
          },
        );

        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        app_main.globalIsar = isar;
        app_main.globalSettingsService = settings;

        addTearDown(() async {
          app_main.globalIsar = null;
          app_main.globalSettingsService = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(navChannel, null);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pkgChannel, null);
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.writeTxn(() async {});
              await isar.close(deleteFromDisk: true);
            }
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        });

        final prevHttpOverrides = HttpOverrides.current;
        addTearDown(() => HttpOverrides.global = prevHttpOverrides);

        final container = ProviderContainer(
          overrides: [isarProvider.overrideWithValue(isar)],
        );
        addTearDown(container.dispose);

        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        try {
          // 1) 更新弹窗同帧连点“稍后提醒”不弹出根路由 AppShell
          HttpOverrides.global = _MockUpdateHttpOverrides(
            hasUpdate: true,
            updateContent: 'R18 测试更新内容',
          );
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: const app_main.MainApp(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(seconds: 2));
          await tester.pump(const Duration(milliseconds: 400));

          expect(find.text('发现新版本'), findsOneWidget);
          final laterBtn = tester.widget<TextButton>(
            find.ancestor(
              of: find.text('稍后提醒'),
              matching: find.byType(TextButton),
            ),
          );
          laterBtn.onPressed!();
          laterBtn.onPressed!();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();

          expect(find.byType(AlertDialog), findsNothing);
          expect(find.byType(AppShell), findsOneWidget);
          expect(tester.takeException(), isNull);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 2));

          // 2) 赞助弹窗同帧连点“下次再说”不弹出根路由 AppShell
          HttpOverrides.global = _MockUpdateHttpOverrides(hasUpdate: false);
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: const app_main.MainApp(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(seconds: 2));
          await tester.pump(const Duration(milliseconds: 400));

          expect(find.text('爱发电 · 支持作者'), findsOneWidget);
          final skipBtn = tester.widget<TextButton>(
            find.ancestor(
              of: find.text('下次再说'),
              matching: find.byType(TextButton),
            ),
          );
          skipBtn.onPressed!();
          skipBtn.onPressed!();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();

          expect(find.byType(AlertDialog), findsNothing);
          expect(find.byType(AppShell), findsOneWidget);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 2));
        }
      },
    );
  });

  group('R21-S7-01 全局搜索路由防重入与防穿透回归', () {
    testWidgets(
      'R21-S7-01: 搜索页同帧连点返回、子页后误触返回及连点结果项均不崩溃且不穿透底层页面',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r21_s7_search_guard_');
          isar = await _openTestIsar(tempDir, 'r21_s7_search_guard');
          _seedSampleHomeDataSync(isar);
        });

        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        home_search.GlobalSearchDelegate? reusedDelegate;
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.light(),
                home: const AppShell(),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 500));

          expect(find.byType(AppShell), findsOneWidget);
          expect(find.byType(HomeScreen), findsOneWidget);

          // 1) 同帧连续触发两次搜索页返回按钮，不抛 Bad state: No element 且不穿透关闭底层 AppShell/HomeScreen
          await tester.tap(find.byType(TextField).first);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(find.byIcon(Icons.arrow_back), findsOneWidget);

          final backBtn1 = tester.widget<IconButton>(
            find.ancestor(
              of: find.byIcon(Icons.arrow_back),
              matching: find.byType(IconButton),
            ),
          );
          backBtn1.onPressed!();
          backBtn1.onPressed!();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));

          expect(tester.takeException(), isNull);
          expect(find.byIcon(Icons.arrow_back), findsNothing);
          expect(find.byType(AppShell), findsOneWidget);
          expect(find.byType(HomeScreen), findsOneWidget);

          // 2) 先点入子页 GrenadeDetailScreen 后再误触搜索页返回回调，不误弹子页与搜索路由
          await tester.tap(find.byType(TextField).first);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          final backBtn2 = tester.widget<IconButton>(
            find.ancestor(
              of: find.byIcon(Icons.arrow_back),
              matching: find.byType(IconButton),
            ),
          );
          final staleSearchBack = backBtn2.onPressed!;

          await tester.enterText(find.byType(TextField).last, '拱门');
          await tester.pump();
          expect(find.text('Mirage A点拱门烟'), findsOneWidget);

          await tester.tap(find.text('Mirage A点拱门烟'));
          await tester.pump();
          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump();
            if (find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty) {
              break;
            }
          }
          expect(find.byType(GrenadeDetailScreen), findsOneWidget);

          staleSearchBack();
          staleSearchBack();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(tester.takeException(), isNull);
          expect(find.byType(GrenadeDetailScreen), findsOneWidget);

          Navigator.of(tester.element(find.byType(GrenadeDetailScreen))).pop();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(find.byType(GrenadeDetailScreen), findsNothing);
          expect(find.byIcon(Icons.arrow_back), findsOneWidget);

          // 3) 回到搜索页后同帧连点结果项并混触返回，只推入单个详情页且不穿透关闭搜索页
          final resultTile = tester.widget<ListTile>(
            find.ancestor(
              of: find.text('Mirage A点拱门烟'),
              matching: find.byType(ListTile),
            ),
          );
          resultTile.onTap!();
          resultTile.onTap!();
          staleSearchBack();
          await tester.pump();
          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump();
            if (find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty) {
              break;
            }
          }
          expect(tester.takeException(), isNull);
          expect(find.byType(GrenadeDetailScreen), findsOneWidget);

          Navigator.of(tester.element(find.byType(GrenadeDetailScreen))).pop();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(find.byType(GrenadeDetailScreen), findsNothing);
          expect(find.byIcon(Icons.arrow_back), findsOneWidget);

          await tester.tap(find.byIcon(Icons.arrow_back));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(find.byIcon(Icons.arrow_back), findsNothing);
          expect(find.byType(AppShell), findsOneWidget);
          expect(find.byType(HomeScreen), findsOneWidget);

          // 4) 复用同一个 GlobalSearchDelegate 两次打开搜索，新路由仍可正常关闭不被旧闭合锁误锁
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.light(),
                home: Consumer(
                  builder: (ctx, ref, _) => Scaffold(
                    body: ElevatedButton(
                      onPressed: () {
                        reusedDelegate ??=
                            home_search.GlobalSearchDelegate(ref);
                        showSearch(context: ctx, delegate: reusedDelegate!);
                      },
                      child: const Text('复用搜索委托'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          for (var round = 0; round < 2; round++) {
            await tester.tap(find.text('复用搜索委托'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
            expect(find.byIcon(Icons.arrow_back), findsOneWidget);

            final reusedBack = tester.widget<IconButton>(
              find.ancestor(
                of: find.byIcon(Icons.arrow_back),
                matching: find.byType(IconButton),
              ),
            );
            reusedBack.onPressed!();
            reusedBack.onPressed!();
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));

            expect(tester.takeException(), isNull);
            expect(find.byIcon(Icons.arrow_back), findsNothing);
            expect(find.text('复用搜索委托'), findsOneWidget);
          }
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          reusedDelegate?.dispose();
          await tester.pump(const Duration(seconds: 5));
          for (var i = 0; i < 8; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump();
          }
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 80));
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        }
      },
    );
  });

  group('R24-S7-01 全局搜索关库防崩溃回归', () {
    testWidgets(
      'R24-S7-01: 数据库关闭后点击已渲染列表项与重建搜索结果均安全返回不抛 IsarError',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r24_s7_search_closed_');
          isar = await _openTestIsar(tempDir, 'r24_s7_search_closed');
          _seedSampleHomeDataSync(isar);
        });

        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        home_search.GlobalSearchDelegate? delegate;
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.light(),
                home: Consumer(
                  builder: (ctx, ref, _) => Scaffold(
                    body: ElevatedButton(
                      onPressed: () {
                        delegate ??= home_search.GlobalSearchDelegate(ref);
                        showSearch(context: ctx, delegate: delegate!);
                      },
                      child: const Text('打开搜索'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          await tester.tap(find.text('打开搜索'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.enterText(find.byType(TextField).last, '拱门');
          await tester.pump();
          expect(find.text('Mirage A点拱门烟'), findsOneWidget);

          // 1) 关库后直接点击已渲染列表项，onTap 入口守卫安全返回且不推入详情页
          await tester.runAsync(() => isar.close(deleteFromDisk: true));
          expect(isar.isOpen, isFalse);

          await tester.tap(find.text('Mirage A点拱门烟'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(tester.takeException(), isNull);
          expect(find.byType(GrenadeDetailScreen), findsNothing);

          // 2) 关库后修改查询与切到 results 视图重建列表，_buildList 安全返回空
          await tester.enterText(find.byType(TextField).last, '烟');
          await tester.pump();
          expect(tester.takeException(), isNull);
          expect(find.text('Mirage A点拱门烟'), findsNothing);

          await tester.testTextInput.receiveAction(TextInputAction.search);
          await tester.pump();
          expect(tester.takeException(), isNull);
          expect(find.text('Mirage A点拱门烟'), findsNothing);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          delegate?.dispose();
          await tester.pump(const Duration(seconds: 5));
          for (var i = 0; i < 8; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump();
          }
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 80));
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        }
      },
    );

    testWidgets(
      'R24-S7-01: 从详情页返回前数据库已关闭时跳过列表刷新并安全返回不抛 IsarError',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r24_s7_detail_closed_');
          isar = await _openTestIsar(tempDir, 'r24_s7_detail_closed');
          _seedSampleHomeDataSync(isar);
        });

        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        home_search.GlobalSearchDelegate? delegate;
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.light(),
                home: Consumer(
                  builder: (ctx, ref, _) => Scaffold(
                    body: ElevatedButton(
                      onPressed: () {
                        delegate ??= home_search.GlobalSearchDelegate(ref);
                        showSearch(context: ctx, delegate: delegate!);
                      },
                      child: const Text('打开搜索'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          await tester.tap(find.text('打开搜索'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.enterText(find.byType(TextField).last, '拱门');
          await tester.pump();
          expect(find.text('Mirage A点拱门烟'), findsOneWidget);

          await tester.tap(find.text('Mirage A点拱门烟'));
          await tester.pump();
          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump();
            if (find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty) {
              break;
            }
          }
          expect(find.byType(GrenadeDetailScreen), findsOneWidget);

          await tester.runAsync(() => isar.close(deleteFromDisk: true));
          expect(isar.isOpen, isFalse);

          Navigator.of(tester.element(find.byType(GrenadeDetailScreen))).pop();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(tester.takeException(), isNull);
          expect(find.byType(GrenadeDetailScreen), findsNothing);
          expect(find.text('Mirage A点拱门烟'), findsNothing);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          delegate?.dispose();
          await tester.pump(const Duration(seconds: 5));
          for (var i = 0; i < 8; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump();
          }
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 80));
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        }
      },
    );
  });

  group('R35-C7-01 跨屏 DPR 归一化与显示器可见工作区保底', () {
    tearDown(() {
      overlay_boot.debugDisplayMonitorsOverride = null;
    });

    test('Windows 原生显示器枚举在当前环境安全返回且不抛出异常', () {
      final monitors = overlay_boot.enumerateWindowsDisplayMonitors();
      if (Platform.isWindows) {
        expect(monitors, isNotEmpty);
        for (final m in monitors) {
          expect(m.workRectPx.width, greaterThan(0));
          expect(m.workRectPx.height, greaterThan(0));
          expect(m.devicePixelRatio, greaterThan(0));
        }
      } else {
        expect(monitors, isEmpty);
      }
    });

    test('单屏 100% 与 150% 缩放往返归一化与位置恢复完全兼容原坐标', () async {
      const logicalSize = Size(550, 850);
      for (final dpr in [1.0, 1.5]) {
        final monitors = [
          overlay_boot.DisplayMonitorInfo(
            monitorRectPx: Rect.fromLTWH(0, 0, 1920 * dpr, 1080 * dpr),
            workRectPx: Rect.fromLTWH(0, 0, 1920 * dpr, 1040 * dpr),
            devicePixelRatio: dpr,
            isPrimary: true,
          ),
        ];

        const savedLogical = Offset(140, 90);
        final normalized = overlay_boot.normalizeOverlayPositionForStorage(
          logicalPosition: savedLogical,
          currentWindowDpr: dpr,
          monitors: monitors,
        );
        expect(normalized.dx, closeTo(140.0, 1e-6));
        expect(normalized.dy, closeTo(90.0, 1e-6));

        final sizeCalls = <Size>[];
        final posCalls = <Offset>[];
        final placement = await overlay_boot.applyOverlayWindowPlacement(
          normalizedPosition: normalized,
          logicalSize: logicalSize,
          monitors: monitors,
          readCurrentWindowDpr: () => dpr,
          setSize: (s) async => sizeCalls.add(s),
          setPosition: (p) async => posCalls.add(p),
        );

        expect(placement.wasClamped, isFalse);
        expect(placement.targetDpr, dpr);
        expect(sizeCalls, [logicalSize]);
        expect(posCalls, hasLength(1));
        expect(posCalls.single.dx, closeTo(140.0, 1e-6));
        expect(posCalls.single.dy, closeTo(90.0, 1e-6));
      }
    });

    test('主屏 150% 与左负坐标副屏 100% 往返保存恢复精确落入副屏物理矩形', () async {
      const logicalSize = Size(550, 850);
      const monitors = [
        overlay_boot.DisplayMonitorInfo(
          monitorRectPx: Rect.fromLTWH(0, 0, 2560, 1440),
          workRectPx: Rect.fromLTWH(0, 0, 2560, 1400),
          devicePixelRatio: 1.5,
          isPrimary: true,
        ),
        overlay_boot.DisplayMonitorInfo(
          monitorRectPx: Rect.fromLTWH(-1920, 0, 1920, 1080),
          workRectPx: Rect.fromLTWH(-1920, 0, 1920, 1040),
          devicePixelRatio: 1.0,
          isPrimary: false,
        ),
      ];

      // 窗口位于左副屏物理 (-1000, 120)，在 100% 副屏上逻辑坐标即为 (-1000, 120)
      final normalized = overlay_boot.normalizeOverlayPositionForStorage(
        logicalPosition: const Offset(-1000, 120),
        currentWindowDpr: 1.0,
        monitors: monitors,
      );
      expect(normalized.dx, closeTo(-1000.0 / 1.5, 1e-6));
      expect(normalized.dy, closeTo(120.0 / 1.5, 1e-6));

      // 下次启动在主屏 (currentDpr=1.5)，落入左副屏后 WM_DPICHANGED 更新为 1.0
      var currentDpr = 1.5;
      var simulatedPhysRect = Rect.zero;
      final placement = await overlay_boot.applyOverlayWindowPlacement(
        normalizedPosition: normalized,
        logicalSize: logicalSize,
        monitors: monitors,
        readCurrentWindowDpr: () => currentDpr,
        setSize: (s) async {
          simulatedPhysRect = Rect.fromLTWH(
            simulatedPhysRect.left,
            simulatedPhysRect.top,
            s.width * currentDpr,
            s.height * currentDpr,
          );
        },
        setPosition: (p) async {
          final physX = p.dx * currentDpr;
          final physY = p.dy * currentDpr;
          simulatedPhysRect = Rect.fromLTWH(
            physX,
            physY,
            simulatedPhysRect.width,
            simulatedPhysRect.height,
          );
          if (physX < 0) {
            currentDpr = 1.0;
          }
        },
      );

      expect(placement.wasClamped, isFalse);
      expect(placement.primaryDpr, 1.5);
      expect(placement.targetDpr, 1.0);
      expect(simulatedPhysRect.left, closeTo(-1000.0, 1e-6));
      expect(simulatedPhysRect.top, closeTo(120.0, 1e-6));
      expect(simulatedPhysRect.width, closeTo(550.0, 1e-6));
      expect(simulatedPhysRect.height, closeTo(850.0, 1e-6));
    });

    test('主屏 200% 与右副屏 100% 恢复精确落入右副屏且兼容 DPR 延迟更新', () async {
      const logicalSize = Size(550, 850);
      const monitors = [
        overlay_boot.DisplayMonitorInfo(
          monitorRectPx: Rect.fromLTWH(0, 0, 3840, 2160),
          workRectPx: Rect.fromLTWH(0, 0, 3840, 2080),
          devicePixelRatio: 2.0,
          isPrimary: true,
        ),
        overlay_boot.DisplayMonitorInfo(
          monitorRectPx: Rect.fromLTWH(3840, 0, 1920, 1080),
          workRectPx: Rect.fromLTWH(3840, 0, 1920, 1040),
          devicePixelRatio: 1.0,
          isPrimary: false,
        ),
      ];

      final normalized = overlay_boot.normalizeOverlayPositionForStorage(
        logicalPosition: const Offset(4100, 150),
        currentWindowDpr: 1.0,
        monitors: monitors,
      );
      expect(normalized.dx, closeTo(2050.0, 1e-6));
      expect(normalized.dy, closeTo(75.0, 1e-6));

      // 验证即使底层 view DPR 未立刻切换，二次校准仍能算出精确物理矩形
      const fixedDpr = 2.0;
      var simulatedPhysRect = Rect.zero;
      final placement = await overlay_boot.applyOverlayWindowPlacement(
        normalizedPosition: normalized,
        logicalSize: logicalSize,
        monitors: monitors,
        readCurrentWindowDpr: () => fixedDpr,
        setSize: (s) async {
          simulatedPhysRect = Rect.fromLTWH(
            simulatedPhysRect.left,
            simulatedPhysRect.top,
            s.width * fixedDpr,
            s.height * fixedDpr,
          );
        },
        setPosition: (p) async {
          simulatedPhysRect = Rect.fromLTWH(
            p.dx * fixedDpr,
            p.dy * fixedDpr,
            simulatedPhysRect.width,
            simulatedPhysRect.height,
          );
        },
      );

      expect(placement.wasClamped, isFalse);
      expect(placement.targetDpr, 1.0);
      expect(simulatedPhysRect.left, closeTo(4100.0, 1e-6));
      expect(simulatedPhysRect.top, closeTo(150.0, 1e-6));
      expect(simulatedPhysRect.width, closeTo(550.0, 1e-6));
      expect(simulatedPhysRect.height, closeTo(850.0, 1e-6));
    });

    test('外接副屏断开或标题栏越界后自动回退并夹紧到主屏可见工作区', () async {
      const logicalSize = Size(550, 850);
      const primaryOnly = [
        overlay_boot.DisplayMonitorInfo(
          monitorRectPx: Rect.fromLTWH(0, 0, 2560, 1440),
          workRectPx: Rect.fromLTWH(0, 0, 2560, 1400),
          devicePixelRatio: 1.5,
          isPrimary: true,
        ),
      ];

      // 1) 原左负屏归一化坐标在断开左副屏后，靠主屏左侧内对齐
      final leftDisconnected = overlay_boot.resolveOverlayPlacement(
        normalizedPosition: const Offset(-1000 / 1.5, 120 / 1.5),
        logicalSize: logicalSize,
        monitors: primaryOnly,
      );
      expect(leftDisconnected.wasClamped, isTrue);
      expect(leftDisconnected.targetDpr, 1.5);
      expect(leftDisconnected.physicalPosition.dx, 0.0);
      expect(leftDisconnected.physicalPosition.dy, closeTo(120.0, 1e-6));

      // 2) 原右副屏坐标在断开右副屏后，靠主屏右侧内对齐 (2560 - 550*1.5 = 1735)
      final rightDisconnected = overlay_boot.resolveOverlayPlacement(
        normalizedPosition: const Offset(4100 / 1.5, 120 / 1.5),
        logicalSize: logicalSize,
        monitors: primaryOnly,
      );
      expect(rightDisconnected.wasClamped, isTrue);
      expect(rightDisconnected.physicalPosition.dx, closeTo(1735.0, 1e-6));
      expect(rightDisconnected.physicalPosition.dy, closeTo(120.0, 1e-6));

      // 3) 仅露出 30px 宽或标题栏拖出屏幕上方时同样安全夹紧回工作区
      final sliverVisible = overlay_boot.resolveOverlayPlacement(
        normalizedPosition: const Offset(-520, 100),
        logicalSize: logicalSize,
        monitors: primaryOnly,
      );
      expect(sliverVisible.wasClamped, isTrue);
      expect(sliverVisible.physicalPosition.dx, 0.0);

      final hiddenTitleBar = overlay_boot.resolveOverlayPlacement(
        normalizedPosition: const Offset(100, -30),
        logicalSize: logicalSize,
        monitors: primaryOnly,
      );
      expect(hiddenTitleBar.wasClamped, isTrue);
      expect(hiddenTitleBar.physicalPosition.dy, 0.0);

      // 4) 端到端验证 OverlayIpcServer 在外接屏断开时下发夹紧坐标并同步写回配置
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      late Directory tmpDir;
      late Isar isar;
      late SettingsService settings;
      tmpDir = await Directory.systemTemp.createTemp('gh_r35_c7_ipc_');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
      });

      isar = await _openTestIsar(tmpDir, 'r35_c7_ipc');
      settings = SettingsService();
      await settings.init();
      await settings.setOverlaySize(1);
      await settings.setOverlayPosition(4100 / 1.5, 120 / 1.5);

      overlay_boot.debugDisplayMonitorsOverride = () => primaryOnly;
      final ipcServer = OverlayIpcServer(
        isar: isar,
        settingsService: settings,
      );
      addTearDown(() async {
        await ipcServer.dispose();
        await isar.close(deleteFromDisk: true);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final info = await ipcServer.startServerForTesting();
      final client = OverlayIpcClient(port: info.port, token: info.token);
      addTearDown(client.close);

      final initConfig = await client.connectAndAwaitInit();
      expect(initConfig.x, closeTo(1735.0 / 1.5, 1e-6));
      expect(initConfig.y, closeTo(120.0 / 1.5, 1e-6));

      await ipcServer.dispose();
      expect(settings.getOverlayX(), closeTo(1735.0 / 1.5, 1e-6));
      expect(settings.getOverlayY(), closeTo(120.0 / 1.5, 1e-6));
    });
  });

  group('R37-C7 首页、关于入口与自定义建图弹窗防错层回归', () {
    testWidgets(
      'R37-C7-01: _submitAddCustomMap 写入期间顶层弹出新弹窗，成功仅精准关闭自身且失败可复位不锁死',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar realIsar;
        late File radarFile;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r37_c7_01_home_');
          realIsar = await _openTestIsar(tempDir, 'r37_c7_01_home');
          radarFile = File(p.join(tempDir.path, 'radar_c7_01.png'));
          await radarFile.writeAsBytes(const [1, 2, 3, 4], flush: true);
        });

        final writeGate = Completer<void>();
        var writeEntered = false;
        final gatedIsar = _GatedWriteTxnIsar(
          realIsar,
          onWriteTxn: () async {
            writeEntered = true;
            if (!writeGate.isCompleted) {
              await writeGate.future;
            }
          },
        );
        FilePicker.platform = _SingleCustomMapImagePicker(radarFile.path);
        addTearDown(() async {
          FilePicker.platform = FilePickerWindows();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (realIsar.isOpen) await realIsar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(isActiveTab: true),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 400));

        // 1) 提交建图成功期间顶层压入更新弹窗，仅移除自身建图弹窗并保留上层更新弹窗
        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(TextField),
          ),
          'C7SuccessMap',
        );
        await tester.tap(find.text('选择图片'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('添加'));
        for (var i = 0; i < 40 && !writeEntered; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(writeEntered, isTrue);

        final homeNavigator = Navigator.of(tester.element(find.byType(HomeScreen)));
        unawaited(
          showDialog<void>(
            context: homeNavigator.context,
            builder: (ctx) => AlertDialog(
              title: const Text('模拟更新弹窗'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('关闭更新'),
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
        final addDialogTitle = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('添加自定义地图'),
        );
        expect(addDialogTitle, findsOneWidget);
        expect(find.text('模拟更新弹窗'), findsOneWidget);

        writeGate.complete();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (addDialogTitle.evaluate().isEmpty) break;
        }
        await tester.pumpAndSettle();

        expect(addDialogTitle, findsNothing);
        expect(find.text('模拟更新弹窗'), findsOneWidget);
        expect(find.text('C7SuccessMap'), findsOneWidget);

        await tester.tap(find.text('关闭更新'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);

        // 2) 失败路径下若被上层弹窗遮挡，复位 isSubmitting 且关闭上层后仍可取消退出
        final failGate = Completer<void>();
        var failEntered = false;
        final gatedFailIsar = _GatedWriteTxnIsar(
          realIsar,
          onWriteTxn: () async {
            failEntered = true;
            if (!failGate.isCompleted) {
              await failGate.future;
            }
            throw StateError('simulated write failure');
          },
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedFailIsar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(isActiveTab: true),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 400));

        await tester.scrollUntilVisible(
          find.byType(AddCustomMapCard),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(TextField),
          ),
          'C7FailMap',
        );
        await tester.tap(find.text('选择图片'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('添加'));
        for (var i = 0; i < 40 && !failEntered; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(failEntered, isTrue);

        final failNav = Navigator.of(tester.element(find.byType(HomeScreen)));
        unawaited(
          showDialog<void>(
            context: failNav.context,
            builder: (ctx) => AlertDialog(
              title: const Text('模拟赞助弹窗'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('关闭赞助'),
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();

        failGate.complete();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.textContaining('添加失败').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();

        await tester.tap(find.text('关闭赞助'));
        await tester.pumpAndSettle();
        expect(addDialogTitle, findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(addDialogTitle, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R37-C7-02: HomeMapCard 快速双击仅推入单层 MapScreen 且无待删期间与添加地图互不跨层弹出',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r37_c7_02_');
          isar = await _openTestIsar(tempDir, 'r37_c7_02');
          _seedSampleHomeDataSync(isar);
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(isActiveTab: true),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 400));

        await tester.scrollUntilVisible(
          find.byType(AddCustomMapCard),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        final addCard = tester.widget<AddCustomMapCard>(
          find.byType(AddCustomMapCard),
        );
        final mirageCard = tester.widget<HomeMapCard>(
          find.ancestor(
            of: find.text('Mirage'),
            matching: find.byType(HomeMapCard),
          ),
        );

        // 1) 同帧连点两下 HomeMapCard 并紧接着触发添加地图，仅推入 1 层 MapScreen 且不越层弹出建图框
        mirageCard.onTap();
        mirageCard.onTap();
        addCard.onTap();
        await tester.pumpAndSettle();

        expect(find.byType(MapScreen), findsOneWidget);
        expect(find.byType(AlertDialog), findsNothing);

        Navigator.of(tester.element(find.byType(MapScreen))).pop();
        await tester.pumpAndSettle();
        expect(find.byType(MapScreen), findsNothing);
        expect(find.byType(HomeScreen), findsOneWidget);

        // 2) 非 current 路由下直接触发 HomeMapCard 与 AddCustomMapCard 均被拦截止步
        final nav = Navigator.of(tester.element(find.byType(HomeScreen)));
        unawaited(
          showDialog<void>(
            context: nav.context,
            builder: (ctx) => AlertDialog(
              title: const Text('前置遮挡弹窗'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('关闭遮挡'),
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();

        mirageCard.onTap();
        addCard.onTap();
        await tester.pumpAndSettle();
        expect(find.byType(MapScreen), findsNothing);
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('前置遮挡弹窗'), findsOneWidget);

        await tester.tap(find.text('关闭遮挡'));
        await tester.pumpAndSettle();

        // 3) 遮挡结束后恢复可正常弹出添加自定义地图，且在此期间触发卡片不推入 MapScreen
        addCard.onTap();
        mirageCard.onTap();
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.byType(MapScreen), findsNothing);

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R37-C7-03: AppShell 关于按钮同帧连点及非 current 态不重复压入或越层弹出 AboutScreen',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r37_c7_03_about_');
          isar = await _openTestIsar(tempDir, 'r37_c7_03_about');
        });
        const pkgChannel =
            MethodChannel('dev.fluttercommunity.plus/package_info');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          pkgChannel,
          (call) async => {
            'appName': 'GrenadeHelper',
            'packageName': 'com.example.grenade_helper',
            'version': '1.0.0',
            'buildNumber': '1',
            'buildSignature': '',
          },
        );
        addTearDown(() async {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pkgChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        Future<void> pumpShellTransition() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
        }

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: const AppShell(),
            ),
          ),
        );
        await pumpShellTransition();

        final aboutBtn = tester.widget<IconButton>(
          find.ancestor(
            of: find.byIcon(Icons.info_outline_rounded),
            matching: find.byType(IconButton),
          ),
        );
        aboutBtn.onPressed!();
        aboutBtn.onPressed!();
        await pumpShellTransition();

        expect(find.byType(AboutScreen), findsOneWidget);
        Navigator.of(tester.element(find.byType(AboutScreen))).pop();
        await pumpShellTransition();
        expect(find.byType(AboutScreen), findsNothing);

        final shellNav = Navigator.of(tester.element(find.byType(AppShell)));
        unawaited(
          showDialog<void>(
            context: shellNav.context,
            builder: (ctx) => AlertDialog(
              title: const Text('顶层弹窗'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('关闭'),
                ),
              ],
            ),
          ),
        );
        await pumpShellTransition();

        aboutBtn.onPressed!();
        await pumpShellTransition();
        expect(find.byType(AboutScreen), findsNothing);

        await tester.tap(find.text('关闭'));
        await pumpShellTransition();

        aboutBtn.onPressed!();
        await pumpShellTransition();
        expect(find.byType(AboutScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R50 Bug#3 与 Bug#4 数据目录跨库清理及更新下载链接解析回归', () {
    testWidgets(
      'SettingsDataActions 不迁移切目录与重置默认目录清理跨库 prefs 与 TagDimension，迁移模式保留',
      (tester) async {
        late Directory rootDir;
        late Directory dirA;
        late Directory dirB;
        late String defaultPath;
        late Isar isarA;
        await tester.runAsync(() async {
          rootDir = await Directory.systemTemp.createTemp('gh_r50_dir_prefs_');
          dirA = Directory(p.join(rootDir.path, 'dirA'))..createSync();
          dirB = Directory(p.join(rootDir.path, 'dirB'))..createSync();
          defaultPath = p.join(rootDir.path, 'data');
          isarA = await _openTestIsar(dirA, 'default');
        });

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, (call) async => rootDir.path);
        FilePicker prevPicker;
        try {
          prevPicker = FilePicker.platform;
        } catch (_) {
          prevPicker = FilePickerWindows();
        }
        final picker = _BootstrapFakeDirPicker();
        FilePicker.platform = picker;
        addTearDown(() async {
          FilePicker.platform = prevPicker;
          TagDimension.loadFromMap(const {});
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.runAsync(() async {
            if (isarA.isOpen) await isarA.close(deleteFromDisk: true);
            if (await rootDir.exists()) {
              try {
                await rootDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        });

        Future<void> seedCrossDbPrefs() async {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setStringList(
            'tag_service.deleted_system_tag_uuids.v1.1',
            ['sys-1'],
          );
          await prefs.setStringList(
            'tag_service.deleted_system_tag_uuids.v1.2',
            ['sys-2'],
          );
          await prefs.setStringList(
            'tag_service.deleted_builtin_area_keys.v1.1',
            ['area-1|default'],
          );
          await prefs.setString(
            'tag_service.custom_dimension_names.v1',
            '{"0":"自定义角色"}',
          );
          await prefs.setString('lan_sync_grenade_tombstones_v1', '["g1"]');
          await prefs.setString('lan_sync_entity_tombstones_v1', '["e1"]');
          await prefs.setString('lan_sync_acked_map_baselines_v1', '{"m":1}');
          await prefs.setString('lan_sync_map_baseline_snapshots_v1', '{"m":2}');
          await prefs.setString('unrelated_user_pref', 'keep_me');
          TagDimension.loadFromMap({TagDimension.role: '自定义角色'});
        }

        final settings = SettingsService();
        await tester.runAsync(() async {
          await settings.init();
          await settings.setCustomDataPath(dirA.path);
          await seedCrossDbPrefs();
        });

        late BuildContext hostContext;
        late WidgetRef hostRef;
        var currentPath = dirA.path;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isarA)],
            child: MaterialApp(
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) {
                    hostContext = context;
                    hostRef = ref;
                    return const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        );

        // 1) 不迁移直接切换目录应清理跨库 prefs 键并清空 TagDimension，保留无关配置
        picker.nextDir = dirB.path;
        var switchDone = false;
        unawaited(
          SettingsDataActions.changeDataDirectory(
            context: hostContext,
            settingsService: settings,
            currentDataPath: currentPath,
            onPathUpdated: (val) => currentPath = val,
            ref: hostRef,
          ).whenComplete(() => switchDone = true),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('不迁移直接切换').evaluate().isNotEmpty) break;
        }
        await tester.tap(find.text('不迁移直接切换'));
        for (var i = 0; i < 40 && !switchDone; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        await tester.pump();
        expect(find.text('我知道了'), findsOneWidget);
        await tester.tap(find.text('我知道了'));
        await tester.pumpAndSettle();

        expect(currentPath, dirB.path);
        final prefsAfterSwitch = await tester.runAsync(
          () => SharedPreferences.getInstance(),
        );
        expect(
          prefsAfterSwitch!.get('tag_service.deleted_system_tag_uuids.v1.1'),
          isNull,
        );
        expect(
          prefsAfterSwitch.get('tag_service.deleted_system_tag_uuids.v1.2'),
          isNull,
        );
        expect(
          prefsAfterSwitch.get('tag_service.deleted_builtin_area_keys.v1.1'),
          isNull,
        );
        expect(
          prefsAfterSwitch.get('tag_service.custom_dimension_names.v1'),
          isNull,
        );
        expect(prefsAfterSwitch.get('lan_sync_grenade_tombstones_v1'), isNull);
        expect(prefsAfterSwitch.get('lan_sync_entity_tombstones_v1'), isNull);
        expect(
          prefsAfterSwitch.get('lan_sync_acked_map_baselines_v1'),
          isNull,
        );
        expect(
          prefsAfterSwitch.get('lan_sync_map_baseline_snapshots_v1'),
          isNull,
        );
        expect(prefsAfterSwitch.getString('unrelated_user_pref'), 'keep_me');
        expect(TagDimension.getCustomNames(), isEmpty);
        expect(TagDimension.getName(TagDimension.role), '角色');

        // 2) 重置为默认目录且不迁移时同样清理跨库 prefs 与 TagDimension
        await tester.runAsync(seedCrossDbPrefs);
        var resetDone = false;
        unawaited(
          SettingsDataActions.resetToDefaultPath(
            context: hostContext,
            settingsService: settings,
            currentDataPath: currentPath,
            defaultDataPath: defaultPath,
            onPathUpdated: (val) => currentPath = val,
            ref: hostRef,
          ).whenComplete(() => resetDone = true),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('不迁移直接切换').evaluate().isNotEmpty) break;
        }
        await tester.tap(find.text('不迁移直接切换'));
        for (var i = 0; i < 40 && !resetDone; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        await tester.pump();
        expect(find.text('我知道了'), findsOneWidget);
        await tester.tap(find.text('我知道了'));
        await tester.pumpAndSettle();

        expect(currentPath, defaultPath);
        expect(
          prefsAfterSwitch.get('tag_service.deleted_system_tag_uuids.v1.1'),
          isNull,
        );
        expect(
          prefsAfterSwitch.get('tag_service.custom_dimension_names.v1'),
          isNull,
        );
        expect(prefsAfterSwitch.get('lan_sync_entity_tombstones_v1'), isNull);
        expect(TagDimension.getCustomNames(), isEmpty);

        // 3) 选择立即迁移数据切换目录时应保留既有跨库 prefs 与 TagDimension
        await tester.runAsync(seedCrossDbPrefs);
        final dirC = Directory(p.join(rootDir.path, 'dirC'))..createSync();
        picker.nextDir = dirC.path;
        var migrateDone = false;
        unawaited(
          SettingsDataActions.changeDataDirectory(
            context: hostContext,
            settingsService: settings,
            currentDataPath: currentPath,
            onPathUpdated: (val) => currentPath = val,
            ref: hostRef,
          ).whenComplete(() => migrateDone = true),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('立即迁移').evaluate().isNotEmpty) break;
        }
        await tester.tap(find.text('立即迁移'));
        for (var i = 0; i < 60 && !migrateDone; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.pump();
        expect(find.text('我知道了'), findsOneWidget);
        await tester.tap(find.text('我知道了'));
        await tester.pumpAndSettle();

        expect(
          prefsAfterSwitch.getStringList(
            'tag_service.deleted_system_tag_uuids.v1.1',
          ),
          equals(['sys-1']),
        );
        expect(
          prefsAfterSwitch.getString('lan_sync_entity_tombstones_v1'),
          '["e1"]',
        );
        expect(TagDimension.getName(TagDimension.role), '自定义角色');
      },
    );

    test('initMapData 在 isFirstRun 时清理新创建内置地图的首运行删除黑名单', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('r50_first_run_blacklist_');
      final isar = await _openTestIsar(tempDir, 'r50_first_run_blacklist');
      try {
        final prefs = await SharedPreferences.getInstance();
        for (var mapId = 1; mapId <= builtinMapsConfig.length; mapId++) {
          await prefs.setStringList(
            'tag_service.deleted_system_tag_uuids.v1.$mapId',
            ['stale-sys-$mapId'],
          );
          await prefs.setStringList(
            'tag_service.deleted_builtin_area_keys.v1.$mapId',
            ['stale-area-$mapId|default'],
          );
        }

        await initMapData(isar);

        final createdMaps = await isar.gameMaps.where().findAll();
        expect(createdMaps.length, builtinMapsConfig.length);
        for (final map in createdMaps) {
          expect(
            prefs.get('tag_service.deleted_system_tag_uuids.v1.${map.id}'),
            isNull,
          );
          expect(
            prefs.get('tag_service.deleted_builtin_area_keys.v1.${map.id}'),
            isNull,
          );
        }

        // 非首次运行时再次调用 initMapData 不得误清现有黑名单
        final firstMapId = createdMaps.first.id;
        await prefs.setStringList(
          'tag_service.deleted_system_tag_uuids.v1.$firstMapId',
          ['user-deleted-after-init'],
        );
        await initMapData(isar);
        expect(
          prefs.getStringList(
            'tag_service.deleted_system_tag_uuids.v1.$firstMapId',
          ),
          equals(['user-deleted-after-init']),
        );
      } finally {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test('resolveUpdateDownloadUrl 校验 http/https URL 并在无效时回退官网链接', () {
      expect(
        host.resolveUpdateDownloadUrl(
          'https://cdn.example.com/release/app.exe',
          'windows',
        ),
        'https://cdn.example.com/release/app.exe',
      );
      expect(
        host.resolveUpdateDownloadUrl(
          '  http://127.0.0.1:8080/dl.apk  ',
          'android',
        ),
        'http://127.0.0.1:8080/dl.apk',
      );

      for (final invalid in const [
        '',
        '   ',
        'ftp://example.com/app.exe',
        'javascript:alert(1)',
        'https:///missing-host',
        'not a valid url',
      ]) {
        expect(
          host.resolveUpdateDownloadUrl(invalid, 'windows'),
          DownloadLinks.getOfficialUrl('windows'),
        );
      }
    });

    testWidgets(
      '_showUpdateDialog 点击官方下载优先使用有效 UpdateInfo.downloadUrl，无效时回退官方地址',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        PackageInfo.setMockInitialValues(
          appName: 'GrenadeHelper',
          packageName: 'com.example.grenade_helper',
          version: '1.0.0',
          buildNumber: '1',
          buildSignature: '',
        );
        final prevDesktop = SettingsService.debugIsDesktopOverride;
        SettingsService.debugIsDesktopOverride = false;
        addTearDown(() => SettingsService.debugIsDesktopOverride = prevDesktop);

        final prevLauncher = UrlLauncherPlatform.instance;
        final fakeLauncher = _BootstrapFakeUrlLauncherPlatform();
        UrlLauncherPlatform.instance = fakeLauncher;
        addTearDown(() => UrlLauncherPlatform.instance = prevLauncher);

        const navChannel = MethodChannel('grenade_helper/windows_navigation');
        const pkgChannel =
            MethodChannel('dev.fluttercommunity.plus/package_info');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, (call) async => null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          pkgChannel,
          (call) async => {
            'appName': 'GrenadeHelper',
            'packageName': 'com.example.grenade_helper',
            'version': '1.0.0',
            'buildNumber': '1',
            'buildSignature': '',
          },
        );

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r50_update_url_');
          isar = await _openTestIsar(tempDir, 'r50_update_url');
        });
        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        app_main.globalIsar = isar;
        app_main.globalSettingsService = settings;

        addTearDown(() async {
          app_main.globalIsar = null;
          app_main.globalSettingsService = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(navChannel, null);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pkgChannel, null);
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        });

        final prevHttpOverrides = HttpOverrides.current;
        addTearDown(() => HttpOverrides.global = prevHttpOverrides);

        final container = ProviderContainer(
          overrides: [isarProvider.overrideWithValue(isar)],
        );
        addTearDown(container.dispose);

        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        // 1) 合法 downloadUrl 优先使用该自定义下载链接
        HttpOverrides.global = _MockUpdateHttpOverrides(
          hasUpdate: true,
          downloadUrl: 'https://mirror.example.com/custom-setup.exe',
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const app_main.MainApp(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.text('官方下载'), findsOneWidget);
        await tester.tap(find.text('官方下载'));
        await tester.pump();
        expect(
          fakeLauncher.launchedUrls,
          equals(['https://mirror.example.com/custom-setup.exe']),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));

        // 2) 非法 downloadUrl 回退到 DownloadLinks.getOfficialUrl(platform)
        fakeLauncher.launchedUrls.clear();
        HttpOverrides.global = _MockUpdateHttpOverrides(
          hasUpdate: true,
          downloadUrl: 'ftp://invalid.example.com/setup.exe',
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const app_main.MainApp(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.text('官方下载'), findsOneWidget);
        await tester.tap(find.text('官方下载'));
        await tester.pump();
        expect(
          fakeLauncher.launchedUrls,
          equals([
            DownloadLinks.getOfficialUrl(UpdateService().currentPlatform),
          ]),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R53 首页建图异步刷盘关库保护回归', () {
    testWidgets(
      'R53-B4: _submitAddCustomMap 刷盘后若 Isar 已关闭安全退出且不锁死弹窗 PopScope',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar realIsar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r53_b4_');
          realIsar = await _openTestIsar(tempDir, 'r53_b4');
          final customMap = GameMap(
            name: 'R53PendingDeleteMap',
            backgroundPath: 'custom/r53_bg.png',
            iconPath: '',
          );
          final layer = MapLayer(
            name: 'Default',
            assetPath: 'custom/r53_bg.png',
            sortOrder: 0,
          );
          await realIsar.writeTxn(() async {
            await realIsar.gameMaps.put(customMap);
            await realIsar.mapLayers.put(layer);
            customMap.layers.add(layer);
            await customMap.layers.save();
          });
        });

        final radarFile = File(p.join(tempDir.path, 'r53_radar.png'));
        await tester.runAsync(() async {
          await radarFile.writeAsBytes(const <int>[1, 2, 3, 4, 5, 6, 7, 8]);
        });
        late final FilePicker prevPicker;
        try {
          prevPicker = FilePicker.platform;
        } catch (_) {
          prevPicker = FilePickerWindows();
        }
        FilePicker.platform = _SingleCustomMapImagePicker(radarFile.path);
        addTearDown(() async {
          FilePicker.platform = prevPicker;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 5));
          await tester.runAsync(() async {
            if (realIsar.isOpen) await realIsar.close(deleteFromDisk: true);
            if (await tempDir.exists()) await tempDir.delete(recursive: true);
          });
        });

        var throwOnGameMapFilter = false;
        final wrappedIsar = _GatedWriteTxnIsar(
          realIsar,
          onWriteTxn: () async {},
          onCollection: <T>() {
            if (throwOnGameMapFilter && T == GameMap) {
              throw StateError('simulated gameMaps filter failure');
            }
            return realIsar.collection<T>();
          },
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(wrappedIsar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(isActiveTab: true),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 400));

        await tester.scrollUntilVisible(
          find.byType(AddCustomMapCard),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pumpAndSettle();
        final dialogTitle = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('添加自定义地图'),
        );
        expect(dialogTitle, findsOneWidget);

        await tester.enterText(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(TextField),
          ),
          'R53ClosedIsarMap',
        );
        await tester.tap(find.text('选择图片'));
        await tester.pumpAndSettle();

        // 1) gameMaps.filter() 抛异常时被 try/catch/finally 兜底且弹窗 PopScope 未锁死
        throwOnGameMapFilter = true;
        await tester.tap(find.text('添加'));
        await tester.pumpAndSettle();
        expect(find.textContaining('添加失败'), findsOneWidget);
        expect(dialogTitle, findsOneWidget);
        throwOnGameMapFilter = false;

        // 2) 外部关库后点击添加，!isar.isOpen 安全退出且仍可点击取消关闭弹窗
        await tester.runAsync(() => realIsar.close());
        await tester.tap(find.text('添加'));
        await tester.pumpAndSettle();

        expect(dialogTitle, findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(dialogTitle, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R56 首页自定义建图选图并发锁与异常安全回归', () {
    testWidgets(
      'R56-C: 选图挂起时不重入选图与提交、异常与空列表安全兜底且取消按钮随时可用',
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r56_pick_guard_');
          isar = await _openTestIsar(tempDir, 'r56_pick_guard');
          _seedSampleHomeDataSync(isar);
        });

        final radarFile = File(p.join(tempDir.path, 'r56_radar.png'));
        await tester.runAsync(() async {
          await radarFile.writeAsBytes(const <int>[1, 2, 3, 4, 5, 6, 7, 8]);
        });

        late final FilePicker prevPicker;
        try {
          prevPicker = FilePicker.platform;
        } catch (_) {
          prevPicker = FilePickerWindows();
        }
        final picker = _R56CustomMapFilePicker();
        FilePicker.platform = picker;
        addTearDown(() async {
          FilePicker.platform = prevPicker;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(isActiveTab: true),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));

        await tester.scrollUntilVisible(
          find.byType(AddCustomMapCard),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pumpAndSettle();

        final dialogTitle = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('添加自定义地图'),
        );
        expect(dialogTitle, findsOneWidget);

        // 1) 雷达图选图挂起期间，连点其余选图按钮与“添加”均不重入触发 pickFiles 或提交
        final gate1 = Completer<FilePickerResult?>();
        picker.nextGate = gate1;
        await tester.tap(find.text('选择图片'));
        await tester.pump();
        expect(picker.pickCallCount, 1);

        await tester.tap(find.text('选择背景'));
        await tester.tap(find.text('选择图标'));
        await tester.tap(find.text('选择图片'));
        await tester.tap(find.text('添加'));
        await tester.pump();
        expect(picker.pickCallCount, 1);
        expect(find.text('请先选择雷达图'), findsNothing);
        expect(dialogTitle, findsOneWidget);

        // 2) 选图挂起期间“取消”按钮仍可直接关闭弹窗，且随后异步返回不崩溃
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(dialogTitle, findsNothing);
        gate1.complete(
          FilePickerResult([
            PlatformFile(
              name: 'r56_radar.png',
              path: radarFile.path,
              size: 8,
            ),
          ]),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        // 3) 重新打开弹窗：PlatformException 与空列表均安全兜底且选图锁必复位
        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pumpAndSettle();
        expect(dialogTitle, findsOneWidget);

        picker.nextError = PlatformException(
          code: 'already_active',
          message: 'File picker is already active',
        );
        await tester.tap(find.text('选择图片'));
        await tester.pumpAndSettle();
        expect(picker.pickCallCount, 2);
        expect(dialogTitle, findsOneWidget);
        expect(tester.takeException(), isNull);

        picker.nextResult = const FilePickerResult([]);
        await tester.tap(find.text('选择背景'));
        await tester.pumpAndSettle();
        expect(picker.pickCallCount, 3);
        expect(dialogTitle, findsOneWidget);
        expect(tester.takeException(), isNull);

        picker.nextResult = FilePickerResult([
          PlatformFile(
            name: 'r56_radar.png',
            path: radarFile.path,
            size: 8,
          ),
        ]);
        await tester.tap(find.text('选择图片'));
        await tester.pumpAndSettle();
        expect(picker.pickCallCount, 4);
        expect(find.text('r56_radar.png'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R60 首页、自定义地图卡、赞助弹窗与关于页窄视口高倍缩放回归', () {
    testWidgets(
      'R60-01: HomeScreen 窄视口及非现役地图池返回栏动态收窄搜索框且不挤压标题',
      (tester) async {
        final prevDesktop = SettingsService.debugIsDesktopOverride;
        SettingsService.debugIsDesktopOverride = false;
        addTearDown(() => SettingsService.debugIsDesktopOverride = prevDesktop);

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r60_01_home_narrow_');
          isar = await _openTestIsar(tempDir, 'r60_01_home_narrow');
          _seedSampleHomeDataSync(isar);
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.writeTxn(() async {});
              await isar.close(deleteFromDisk: true);
            }
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        });

        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        // 常规手机宽度 412px @ 1.0x 保持搜索框 220px
        tester.view.physicalSize = const Size(412, 800);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: const HomeScreen(),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));
        expect(tester.takeException(), isNull);
        expect(
          tester.getSize(find.byType(TextField).first).width,
          closeTo(220.0, 0.5),
        );
        expect(
          tester.getSize(find.text('地图库')).width,
          greaterThanOrEqualTo(60.0),
        );

        // 320px 窄视口 + 2.5x 缩放：首页与非现役地图池返回栏均不溢出且标题保有空间
        tester.view.physicalSize = const Size(320, 640);
        tester.platformDispatcher.textScaleFactorTestValue = 2.5;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.takeException(), isNull);
        expect(
          tester.getSize(find.byType(TextField).first).width,
          lessThan(220.0),
        );
        expect(
          tester.getSize(find.text('地图库')).width,
          greaterThan(80.0),
        );

        await tester.ensureVisible(find.byType(ReservePoolFolderCard));
        await tester.pump();
        await tester.tap(find.byType(ReservePoolFolderCard));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.takeException(), isNull);
        expect(find.byTooltip('返回地图库'), findsOneWidget);
        expect(
          tester.getSize(find.byType(TextField).first).width,
          lessThan(160.0),
        );
        expect(
          tester.getSize(find.text('非现役地图池').first).width,
          greaterThan(80.0),
        );
      },
    );

    testWidgets(
      'R60-02: AddCustomMapCard 在 mainAxisExtent 220 与 3.0x 缩放下安全缩容不溢出',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        tester.platformDispatcher.textScaleFactorTestValue = 3.0;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        var tapped = 0;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(16),
                child: GridView.builder(
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 1,
                    mainAxisExtent: 220,
                  ),
                  itemCount: 1,
                  itemBuilder: (_, __) => AddCustomMapCard(
                    onTap: () => tapped++,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(
          tester.getSize(find.byType(AddCustomMapCard)).height,
          closeTo(220.0, 0.5),
        );
        expect(find.text('添加自定义地图'), findsOneWidget);
        expect(find.text('导入雷达图并建立自己的点位库'), findsOneWidget);

        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pump();
        expect(tapped, 1);
      },
    );

    testWidgets(
      'R60-03: MainAppHost 赞助弹窗与 AboutScreen 在 320x640 @ 3.0x 下无横向溢出',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'app_launch_count': 9,
          'donation_dialog_shown': false,
        });
        PackageInfo.setMockInitialValues(
          appName: 'GrenadeHelper',
          packageName: 'com.example.grenade_helper',
          version: '1.0.0',
          buildNumber: '1',
          buildSignature: '',
        );
        final prevDesktop = SettingsService.debugIsDesktopOverride;
        SettingsService.debugIsDesktopOverride = false;
        addTearDown(() => SettingsService.debugIsDesktopOverride = prevDesktop);

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r60_03_donation_');
          isar = await _openTestIsar(tempDir, 'r60_03_donation');
        });

        const navChannel = MethodChannel('grenade_helper/windows_navigation');
        const pkgChannel =
            MethodChannel('dev.fluttercommunity.plus/package_info');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, (call) async => null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          pkgChannel,
          (call) async => {
            'appName': 'GrenadeHelper',
            'packageName': 'com.example.grenade_helper',
            'version': '1.0.0',
            'buildNumber': '1',
            'buildSignature': '',
          },
        );

        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        app_main.globalIsar = isar;
        app_main.globalSettingsService = settings;

        final prevHttpOverrides = HttpOverrides.current;
        HttpOverrides.global = _MockUpdateHttpOverrides(hasUpdate: false);
        addTearDown(() async {
          HttpOverrides.global = prevHttpOverrides;
          app_main.globalIsar = null;
          app_main.globalSettingsService = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(navChannel, null);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pkgChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 2));
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.writeTxn(() async {});
              await isar.close(deleteFromDisk: true);
            }
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        });

        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        tester.platformDispatcher.textScaleFactorTestValue = 3.0;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        final container = ProviderContainer(
          overrides: [isarProvider.overrideWithValue(isar)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const app_main.MainApp(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(milliseconds: 400));

        expect(tester.takeException(), isNull);
        expect(find.text('爱发电 · 支持作者'), findsOneWidget);
        await tester.ensureVisible(find.text('下次再说'));
        await tester.tap(find.text('下次再说'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(AlertDialog), findsNothing);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: const AboutScreen(),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        await tester.scrollUntilVisible(
          find.text('Invis1ble'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(find.text('Invis1ble'), findsOneWidget);
        expect(find.text('MaiMing'), findsOneWidget);
        expect(find.text('独立开发者'), findsNWidgets(2));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R61 首页异步刷盘切 Tab 防跨 Tab 弹窗回归', () {
    testWidgets(
      'R61-01: embedded=true 搜索刷盘期间切 Tab 不跨 Tab 弹出搜索，embedded=false 正常弹出',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar realIsar;
        late GameMap delMap;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r61_01_search_');
          realIsar = await _openTestIsar(tempDir, 'r61_01_search');
          delMap = GameMap(name: 'R61SearchDelMap', backgroundPath: '');
          final keepMap = GameMap(name: 'R61SearchKeepMap', backgroundPath: '');
          final delLayer =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final keepLayer =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          realIsar.writeTxnSync(() {
            realIsar.gameMaps.putAllSync([delMap, keepMap]);
            realIsar.mapLayers.putAllSync([delLayer, keepLayer]);
            delLayer.map.value = delMap;
            keepLayer.map.value = keepMap;
            delLayer.map.saveSync();
            keepLayer.map.saveSync();
            delMap.layers.add(delLayer);
            keepMap.layers.add(keepLayer);
            delMap.layers.saveSync();
            keepMap.layers.saveSync();
          });
        });

        var flushGate = Completer<void>();
        var gateEnabled = false;
        var flushEntered = false;
        final gatedIsar = _GatedWriteTxnIsar(
          realIsar,
          onWriteTxn: () async {
            if (!gateEnabled) return;
            flushEntered = true;
            if (!flushGate.isCompleted) {
              await flushGate.future;
            }
          },
        );
        addTearDown(() async {
          gateEnabled = false;
          if (!flushGate.isCompleted) flushGate.complete();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 5));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 80));
            if (realIsar.isOpen) await realIsar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const AppShell(),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));

        await tester.drag(find.text('R61SearchDelMap'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('已移除「R61SearchDelMap」'), findsOneWidget);

        gateEnabled = true;
        await tester.tap(find.byIcon(Icons.search_rounded));
        for (var i = 0; i < 40 && !flushEntered; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(flushEntered, isTrue);

        await tester.tap(
          find.descendant(
            of: find.byType(NavigationRail),
            matching: find.text('数据传输'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('导入道具包'), findsOneWidget);
        expect(find.byIcon(Icons.clear), findsNothing);

        flushGate.complete();
        gateEnabled = false;
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (realIsar.gameMaps.getSync(delMap.id) == null) break;
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(realIsar.gameMaps.getSync(delMap.id), isNull);
        expect(find.byIcon(Icons.clear), findsNothing);
        expect(find.byIcon(Icons.arrow_back), findsNothing);
        expect(find.text('导入道具包'), findsOneWidget);

        // 切回首页后应可正常打开全局搜索
        await tester.tap(
          find.descendant(
            of: find.byType(NavigationRail),
            matching: find.text('地图库'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byType(HomeScreen), findsOneWidget);
        await tester.tap(find.byIcon(Icons.search_rounded));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.byIcon(Icons.clear).evaluate().isNotEmpty) break;
        }
        expect(find.byIcon(Icons.clear), findsOneWidget);
        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        // 独立 HomeScreen(embedded: false) 即使 isActiveTab=false 仍正常弹出搜索
        final standaloneDelMap =
            GameMap(name: 'R61StandaloneSearchDel', backgroundPath: '');
        final standaloneLayer =
            MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await tester.runAsync(() async {
          realIsar.writeTxnSync(() {
            realIsar.gameMaps.putSync(standaloneDelMap);
            realIsar.mapLayers.putSync(standaloneLayer);
            standaloneLayer.map.value = standaloneDelMap;
            standaloneLayer.map.saveSync();
            standaloneDelMap.layers.add(standaloneLayer);
            standaloneDelMap.layers.saveSync();
          });
        });

        var standaloneActive = true;
        late StateSetter rebuildStandalone;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: StatefulBuilder(
                builder: (_, setState) {
                  rebuildStandalone = setState;
                  return HomeScreen(
                    embedded: false,
                    isActiveTab: standaloneActive,
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 400));

        await tester.drag(
          find.text('R61StandaloneSearchDel'),
          const Offset(-500, 0),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 100));

        flushGate = Completer<void>();
        flushEntered = false;
        gateEnabled = true;
        await tester.tap(find.byIcon(Icons.search_rounded));
        for (var i = 0; i < 40 && !flushEntered; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(flushEntered, isTrue);

        rebuildStandalone(() => standaloneActive = false);
        await tester.pump();

        flushGate.complete();
        gateEnabled = false;
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.byIcon(Icons.clear).evaluate().isNotEmpty) break;
        }
        expect(find.byIcon(Icons.clear), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R61-02: embedded=true 添加自定义地图刷盘期间切 Tab 不跨 Tab 弹窗，embedded=false 正常弹窗',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar realIsar;
        late GameMap delMap;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r61_02_add_');
          realIsar = await _openTestIsar(tempDir, 'r61_02_add');
          delMap = GameMap(name: 'R61AddDelMap', backgroundPath: '');
          final delLayer =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          realIsar.writeTxnSync(() {
            realIsar.gameMaps.putSync(delMap);
            realIsar.mapLayers.putSync(delLayer);
            delLayer.map.value = delMap;
            delLayer.map.saveSync();
            delMap.layers.add(delLayer);
            delMap.layers.saveSync();
          });
        });

        var flushGate = Completer<void>();
        var gateEnabled = false;
        var flushEntered = false;
        final gatedIsar = _GatedWriteTxnIsar(
          realIsar,
          onWriteTxn: () async {
            if (!gateEnabled) return;
            flushEntered = true;
            if (!flushGate.isCompleted) {
              await flushGate.future;
            }
          },
        );
        addTearDown(() async {
          gateEnabled = false;
          if (!flushGate.isCompleted) flushGate.complete();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 5));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 80));
            if (realIsar.isOpen) await realIsar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const AppShell(),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));

        await tester.drag(find.text('R61AddDelMap'), const Offset(-500, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('已移除「R61AddDelMap」'), findsOneWidget);

        await tester.scrollUntilVisible(
          find.byType(AddCustomMapCard),
          300,
          scrollable: find
              .descendant(
                of: find.byType(HomeScreen),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        gateEnabled = true;
        await tester.tap(find.byType(AddCustomMapCard));
        for (var i = 0; i < 40 && !flushEntered; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(flushEntered, isTrue);

        await tester.tap(
          find.descendant(
            of: find.byType(NavigationRail),
            matching: find.text('数据传输'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('导入道具包'), findsOneWidget);

        flushGate.complete();
        gateEnabled = false;
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (realIsar.gameMaps.getSync(delMap.id) == null) break;
        }
        final addDialogTitle = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('添加自定义地图'),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(realIsar.gameMaps.getSync(delMap.id), isNull);
        expect(addDialogTitle, findsNothing);
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text('导入道具包'), findsOneWidget);

        // 切回首页后应可正常打开添加自定义地图弹窗
        await tester.tap(
          find.descendant(
            of: find.byType(NavigationRail),
            matching: find.text('地图库'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byType(HomeScreen), findsOneWidget);
        await tester.tap(find.byType(AddCustomMapCard));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (addDialogTitle.evaluate().isNotEmpty) break;
        }
        expect(addDialogTitle, findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(addDialogTitle, findsNothing);

        // 独立 HomeScreen(embedded: false) 即使 isActiveTab=false 仍正常弹出建图弹窗
        final standaloneDelMap =
            GameMap(name: 'R61StandaloneAddDel', backgroundPath: '');
        final standaloneLayer =
            MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await tester.runAsync(() async {
          realIsar.writeTxnSync(() {
            realIsar.gameMaps.putSync(standaloneDelMap);
            realIsar.mapLayers.putSync(standaloneLayer);
            standaloneLayer.map.value = standaloneDelMap;
            standaloneLayer.map.saveSync();
            standaloneDelMap.layers.add(standaloneLayer);
            standaloneDelMap.layers.saveSync();
          });
        });

        var standaloneActive = true;
        late StateSetter rebuildStandalone;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: StatefulBuilder(
                builder: (_, setState) {
                  rebuildStandalone = setState;
                  return HomeScreen(
                    embedded: false,
                    isActiveTab: standaloneActive,
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 400));

        await tester.drag(
          find.text('R61StandaloneAddDel'),
          const Offset(-500, 0),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 100));

        await tester.scrollUntilVisible(
          find.byType(AddCustomMapCard),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        flushGate = Completer<void>();
        flushEntered = false;
        gateEnabled = true;
        await tester.tap(find.byType(AddCustomMapCard));
        for (var i = 0; i < 40 && !flushEntered; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(flushEntered, isTrue);

        rebuildStandalone(() => standaloneActive = false);
        await tester.pump();

        flushGate.complete();
        gateEnabled = false;
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (addDialogTitle.evaluate().isNotEmpty) break;
        }
        expect(addDialogTitle, findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(addDialogTitle, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R62 更新弹窗与添加自定义地图弹窗窄屏高倍缩放回归', () {
    testWidgets(
      'R62-01: MainAppHost 更新弹窗在 320x640 @ 3.0x 下无横向溢出且按钮可点',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        PackageInfo.setMockInitialValues(
          appName: 'GrenadeHelper',
          packageName: 'com.example.grenade_helper',
          version: '1.0.0',
          buildNumber: '1',
          buildSignature: '',
        );
        final prevDesktop = SettingsService.debugIsDesktopOverride;
        SettingsService.debugIsDesktopOverride = false;
        addTearDown(() => SettingsService.debugIsDesktopOverride = prevDesktop);

        final prevLauncher = UrlLauncherPlatform.instance;
        final fakeLauncher = _BootstrapFakeUrlLauncherPlatform();
        UrlLauncherPlatform.instance = fakeLauncher;
        addTearDown(() => UrlLauncherPlatform.instance = prevLauncher);

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r62_01_update_');
          isar = await _openTestIsar(tempDir, 'r62_01_update');
        });

        const navChannel = MethodChannel('grenade_helper/windows_navigation');
        const pkgChannel =
            MethodChannel('dev.fluttercommunity.plus/package_info');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, (call) async => null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          pkgChannel,
          (call) async => {
            'appName': 'GrenadeHelper',
            'packageName': 'com.example.grenade_helper',
            'version': '1.0.0',
            'buildNumber': '1',
            'buildSignature': '',
          },
        );

        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        app_main.globalIsar = isar;
        app_main.globalSettingsService = settings;

        final prevHttpOverrides = HttpOverrides.current;
        HttpOverrides.global = _MockUpdateHttpOverrides(hasUpdate: true);
        addTearDown(() async {
          HttpOverrides.global = prevHttpOverrides;
          app_main.globalIsar = null;
          app_main.globalSettingsService = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(navChannel, null);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pkgChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 2));
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.writeTxn(() async {});
              await isar.close(deleteFromDisk: true);
            }
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        });

        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        tester.platformDispatcher.textScaleFactorTestValue = 3.0;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        final container = ProviderContainer(
          overrides: [isarProvider.overrideWithValue(isar)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const app_main.MainApp(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(milliseconds: 400));

        expect(tester.takeException(), isNull);
        expect(find.text('发现新版本'), findsOneWidget);
        expect(find.text('网盘下载'), findsOneWidget);
        expect(find.text('官方下载'), findsOneWidget);
        expect(find.text('稍后提醒'), findsOneWidget);

        await tester.ensureVisible(find.text('网盘下载'));
        await tester.tap(find.text('网盘下载'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.takeException(), isNull);
        final firstPanKey = DownloadLinks.panLinks.keys.first;
        expect(find.text(firstPanKey), findsOneWidget);
        await tester.tap(find.text(firstPanKey));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(
          fakeLauncher.launchedUrls,
          contains(DownloadLinks.panLinks[firstPanKey]),
        );

        await tester.ensureVisible(find.text('官方下载'));
        await tester.tap(find.text('官方下载'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(fakeLauncher.launchedUrls.length, greaterThanOrEqualTo(2));

        await tester.ensureVisible(find.text('稍后提醒'));
        await tester.tap(find.text('稍后提醒'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(AlertDialog), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R62-02: HomeScreen 添加自定义地图弹窗在 320x640 @ 3.0x 下无溢出且可点，1.0x 保持横向 Row',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        late File fakeRadarFile;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r62_02_add_map_');
          isar = await _openTestIsar(tempDir, 'r62_02_add_map');
          fakeRadarFile = File(p.join(tempDir.path, 'r62_radar.png'));
          await fakeRadarFile.writeAsBytes(const <int>[1, 2, 3, 4]);
        });

        FilePicker? prevPicker;
        try {
          prevPicker = FilePicker.platform;
        } catch (_) {}
        FilePicker.platform = _SingleCustomMapImagePicker(fakeRadarFile.path);
        addTearDown(() {
          if (prevPicker != null) {
            FilePicker.platform = prevPicker;
          }
        });

        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        });

        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        tester.platformDispatcher.textScaleFactorTestValue = 3.0;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const HomeScreen(),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));

        await tester.scrollUntilVisible(
          find.byType(AddCustomMapCard),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('雷达图（必选）'), findsOneWidget);
        expect(find.text('选择图片'), findsOneWidget);
        expect(find.text('选择背景'), findsOneWidget);
        expect(find.text('选择图标'), findsOneWidget);

        final labelRectNarrow = tester.getRect(find.text('雷达图（必选）'));
        final buttonRectNarrow = tester.getRect(find.text('选择图片'));
        expect(
          buttonRectNarrow.top,
          greaterThanOrEqualTo(labelRectNarrow.bottom),
        );

        await tester.ensureVisible(find.text('选择图片'));
        await tester.tap(find.text('选择图片'));
        await tester.pumpAndSettle();
        expect(find.text('r62_radar.png'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.ensureVisible(find.text('取消'));
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(tester.takeException(), isNull);

        tester.view.physicalSize = const Size(1280, 900);
        tester.platformDispatcher.textScaleFactorTestValue = 1.0;
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.byType(AddCustomMapCard),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.byType(AddCustomMapCard));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final labelRectNormal = tester.getRect(find.text('雷达图（必选）'));
        final buttonRectNormal = tester.getRect(find.text('选择图片'));
        expect(
          buttonRectNormal.left,
          greaterThanOrEqualTo(labelRectNormal.right),
        );

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
}

class _NoOpInitWindowService extends WindowService {
  _NoOpInitWindowService(super.settings);

  @override
  Future<void> init() async {}
}

class _NoOpInitHotkeyService extends HotkeyService {
  _NoOpInitHotkeyService(super.settings);

  @override
  Future<void> init() async {}

  @override
  Future<void> registerOverlayHotkeys() async {}

  @override
  Future<void> unregisterOverlayHotkeys() async {}
}

class _FailShowCmdOverlayIpcServer extends OverlayIpcServer {
  _FailShowCmdOverlayIpcServer({
    required super.isar,
    required super.settingsService,
  });

  @override
  bool get isConnected => true;

  @override
  Future<void> ensureRunning() async {}

  @override
  bool trySendCommand(String command, [Map<String, dynamic>? args]) => false;
}

class _DelayedCustomMapFilePicker extends FilePicker {
  Completer<FilePickerResult?>? nextGate;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) {
    return nextGate?.future ?? Future<FilePickerResult?>.value(null);
  }
}

class _ThrowingOnceHotkeyService extends HotkeyService {
  bool throwNextRegister = false;

  _ThrowingOnceHotkeyService(super.settings);

  @override
  Future<void> registerOverlayHotkeys() async {
    if (throwNextRegister) {
      throwNextRegister = false;
      throw StateError('simulated register failure');
    }
    await super.registerOverlayHotkeys();
  }
}

class _CountingOverlayHotkeyService extends HotkeyService {
  Completer<void>? registerGate;
  Completer<void>? registerEntered;
  int unregisterCalls = 0;

  _CountingOverlayHotkeyService(super.settings);

  @override
  Future<void> init() async {}

  @override
  Future<void> registerOverlayHotkeys() async {
    if (registerEntered != null && !registerEntered!.isCompleted) {
      registerEntered!.complete();
    }
    if (registerGate != null) {
      await registerGate!.future;
    }
  }

  @override
  Future<void> unregisterOverlayHotkeys() async {
    unregisterCalls++;
  }
}

class _MockUpdateHttpOverrides extends HttpOverrides {
  final bool hasUpdate;
  final String updateContent;
  final String downloadUrl;

  _MockUpdateHttpOverrides({
    required this.hasUpdate,
    this.updateContent = '第15轮测试更新',
    this.downloadUrl = 'https://example.com/app.zip',
  });

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return _FakeUpdateHttpClient(
      hasUpdate: hasUpdate,
      updateContent: updateContent,
      downloadUrl: downloadUrl,
    );
  }
}

class _FakeUpdateHttpClient implements HttpClient {
  final bool hasUpdate;
  final String updateContent;
  final String downloadUrl;

  _FakeUpdateHttpClient({
    required this.hasUpdate,
    required this.updateContent,
    required this.downloadUrl,
  });

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _FakeUpdateHttpRequest(
        hasUpdate: hasUpdate,
        uri: url,
        updateContent: updateContent,
        downloadUrl: downloadUrl,
      );

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _FakeUpdateHttpRequest(
        hasUpdate: hasUpdate,
        uri: url,
        updateContent: updateContent,
        downloadUrl: downloadUrl,
      );

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUpdateHttpRequest implements HttpClientRequest {
  final bool hasUpdate;
  final String updateContent;
  final String downloadUrl;
  @override
  final Uri uri;
  @override
  final HttpHeaders headers = _FakeHttpHeaders();
  @override
  bool followRedirects = true;
  @override
  int maxRedirects = 5;
  @override
  int contentLength = -1;
  @override
  bool persistentConnection = true;

  _FakeUpdateHttpRequest({
    required this.hasUpdate,
    required this.uri,
    required this.updateContent,
    required this.downloadUrl,
  });

  @override
  void add(List<int> data) {}

  @override
  Future<dynamic> addStream(Stream<List<int>> stream) async {
    await stream.drain<void>();
  }

  @override
  Future<HttpClientResponse> get done async => _FakeUpdateHttpResponse(
        hasUpdate: hasUpdate,
        updateContent: updateContent,
        downloadUrl: downloadUrl,
      );

  @override
  Future<HttpClientResponse> close() async => _FakeUpdateHttpResponse(
        hasUpdate: hasUpdate,
        updateContent: updateContent,
        downloadUrl: downloadUrl,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUpdateHttpResponse extends Stream<List<int>>
    implements HttpClientResponse {
  final bool hasUpdate;
  final String updateContent;
  final String downloadUrl;

  _FakeUpdateHttpResponse({
    required this.hasUpdate,
    required this.updateContent,
    required this.downloadUrl,
  });

  @override
  int get statusCode => hasUpdate ? HttpStatus.ok : HttpStatus.notFound;

  @override
  HttpHeaders get headers => _FakeHttpHeaders();

  @override
  bool get isRedirect => false;

  @override
  bool get persistentConnection => false;

  @override
  String get reasonPhrase => hasUpdate ? 'OK' : 'Not Found';

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  int get contentLength => -1;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final bytes = hasUpdate
        ? utf8.encode(jsonEncode({
            'versionCode': 999,
            'versionName': '99.0.0',
            'content': updateContent,
            'downloadUrl': downloadUrl,
          }))
        : const <int>[];
    return Stream<List<int>>.fromIterable(
      bytes.isEmpty ? const <List<int>>[] : <List<int>>[bytes],
    ).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _values = {};

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    _values.putIfAbsent(name.toLowerCase(), () => []).add(value.toString());
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = [value.toString()];
  }

  @override
  void forEach(void Function(String name, List<String> values) action) {
    _values.forEach(action);
  }

  @override
  String? value(String name) => _values[name.toLowerCase()]?.firstOrNull;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SingleCustomMapImagePicker extends FilePicker {
  final String imagePath;

  _SingleCustomMapImagePicker(this.imagePath);

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    return FilePickerResult([
      PlatformFile(name: p.basename(imagePath), path: imagePath, size: 8),
    ]);
  }
}

class _FailSecondWriteTxnIsar implements Isar {
  final Isar _inner;
  int _writeTxnCount = 0;

  _FailSecondWriteTxnIsar(this._inner);

  @override
  IsarCollection<T> collection<T>() => _inner.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) {
    _writeTxnCount++;
    if (_writeTxnCount == 2) {
      return Future<T>.error(StateError('simulated system tag init failure'));
    }
    return _inner.writeTxn(callback, silent: silent);
  }

  @override
  bool get isOpen => _inner.isOpen;

  @override
  String get name => _inner.name;

  @override
  String? get directory => _inner.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _GatedWriteTxnIsar implements Isar {
  final Isar _inner;
  final Future<void> Function() onWriteTxn;
  final IsarCollection<dynamic> Function<T>()? onCollection;

  _GatedWriteTxnIsar(
    this._inner, {
    required this.onWriteTxn,
    this.onCollection,
  });

  @override
  IsarCollection<T> collection<T>() {
    if (onCollection != null) {
      return onCollection!<T>() as IsarCollection<T>;
    }
    return _inner.collection<T>();
  }

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) async {
    await onWriteTxn();
    return _inner.writeTxn(callback, silent: silent);
  }

  @override
  bool get isOpen => _inner.isOpen;

  @override
  String get name => _inner.name;

  @override
  String? get directory => _inner.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BootstrapFakeDirPicker extends FilePicker {
  String? nextDir;

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    bool lockParentWindow = false,
    String? initialDirectory,
  }) async {
    return nextDir;
  }
}

class _BootstrapFakeUrlLauncherPlatform extends UrlLauncherPlatform {
  final List<String> launchedUrls = <String>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    launchedUrls.add(url);
    return true;
  }

  @override
  Future<bool> supportsMode(PreferredLaunchMode mode) async => true;
}

class _R56CustomMapFilePicker extends FilePicker {
  int pickCallCount = 0;
  Completer<FilePickerResult?>? nextGate;
  Object? nextError;
  FilePickerResult? nextResult;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    pickCallCount++;
    if (nextError != null) {
      final err = nextError!;
      nextError = null;
      throw err;
    }
    if (nextGate != null) {
      final gate = nextGate!;
      nextGate = null;
      return gate.future;
    }
    return nextResult;
  }
}
