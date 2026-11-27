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
import 'package:grenade_helper/screens/app_shell.dart';
import 'package:grenade_helper/screens/home/global_search_delegate.dart'
    as home_search;
import 'package:grenade_helper/screens/home/home_map_cards.dart';
import 'package:grenade_helper/screens/home_screen.dart';
import 'package:grenade_helper/screens/map_screen.dart';
import 'package:grenade_helper/services/hotkey_service.dart';
import 'package:grenade_helper/services/overlay_ipc_server.dart';
import 'package:grenade_helper/services/overlay_state_service.dart';
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/window_service.dart';
import 'package:grenade_helper/theme/app_design_system.dart';
import 'package:grenade_helper/widgets/grenade_type_icon.dart';
import 'package:isar_community/isar.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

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

    testWidgets('HomeScreen 撤销期内切入子地图前先冲刷待删队列且不跨页弹条，WindowService 关库钩子兜底删除',
        (tester) async {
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
        for (var i = 0; i < 15; i++) {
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
        final exitFut = windowService.forceExitApp();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (dbClosedInExit) break;
        }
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

  _MockUpdateHttpOverrides({required this.hasUpdate});

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return _FakeUpdateHttpClient(hasUpdate: hasUpdate);
  }
}

class _FakeUpdateHttpClient implements HttpClient {
  final bool hasUpdate;

  _FakeUpdateHttpClient({required this.hasUpdate});

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeUpdateHttpRequest(hasUpdate: hasUpdate, uri: url);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _FakeUpdateHttpRequest(hasUpdate: hasUpdate, uri: url);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUpdateHttpRequest implements HttpClientRequest {
  final bool hasUpdate;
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

  _FakeUpdateHttpRequest({required this.hasUpdate, required this.uri});

  @override
  void add(List<int> data) {}

  @override
  Future<dynamic> addStream(Stream<List<int>> stream) async {
    await stream.drain<void>();
  }

  @override
  Future<HttpClientResponse> get done async =>
      _FakeUpdateHttpResponse(hasUpdate: hasUpdate);

  @override
  Future<HttpClientResponse> close() async =>
      _FakeUpdateHttpResponse(hasUpdate: hasUpdate);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUpdateHttpResponse extends Stream<List<int>>
    implements HttpClientResponse {
  final bool hasUpdate;

  _FakeUpdateHttpResponse({required this.hasUpdate});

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
            'content': '第15轮测试更新',
            'downloadUrl': 'https://example.com/app.zip',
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
