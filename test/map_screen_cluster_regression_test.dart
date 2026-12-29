import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/bootstrap/app_globals.dart'
    show globalOverlayServer, globalSettingsService;
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/area_draw/area_draw_models.dart';
import 'package:grenade_helper/screens/area_draw/area_draw_toolbar.dart';
import 'package:grenade_helper/screens/area_draw_screen.dart';
import 'package:grenade_helper/screens/export_select/export_select_views.dart';
import 'package:grenade_helper/screens/grenade_detail_screen.dart';
import 'package:grenade_helper/screens/grenade_select_delete_screen.dart';
import 'package:grenade_helper/screens/impact_picker/impact_picker_painters.dart'
    as impact_picker;
import 'package:grenade_helper/screens/impact_picker/impact_picker_widgets.dart'
    as impact_picker_widgets;
import 'package:grenade_helper/screens/impact_point_picker_screen.dart';
import 'package:grenade_helper/screens/map/map_all_grenades_panel.dart';
import 'package:grenade_helper/screens/map/map_canvas_overlays.dart';
import 'package:grenade_helper/screens/map/map_cluster_and_impact_dialogs.dart';
import 'package:grenade_helper/screens/map/map_clustering.dart';
import 'package:grenade_helper/screens/map/map_favorites_and_tags_sheets.dart';
import 'package:grenade_helper/screens/map/map_impact_dialogs.dart';
import 'package:grenade_helper/screens/map/map_markers_and_lines.dart';
import 'package:grenade_helper/screens/map/map_painters.dart';
import 'package:grenade_helper/screens/map/map_providers.dart';
import 'package:grenade_helper/screens/map/map_spawn_widgets.dart';
import 'package:grenade_helper/screens/map/map_toolbars.dart';
import 'package:grenade_helper/screens/map_screen.dart';
import 'package:grenade_helper/screens/tag_manager_screen.dart';
import 'package:grenade_helper/services/area/area_geometry.dart';
import 'package:grenade_helper/services/area_service.dart';
import 'package:grenade_helper/services/data/package_sync_helpers.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/media_handle_service.dart';
import 'package:grenade_helper/services/overlay_ipc_server.dart';
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:grenade_helper/spawn_point_data.dart';
import 'package:grenade_helper/theme/app_design_system.dart';
import 'package:grenade_helper/widgets/grenade_type_icon.dart';
import 'package:grenade_helper/widgets/joystick/joystick_pad.dart';
import 'package:grenade_helper/widgets/joystick_widget.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:photo_view/photo_view.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/types.dart';

Future<void> _initIsarCoreForTest() async {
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
            final candidates = <(Abi, List<String>)>[
              (Abi.windowsX64, ['windows', 'libisar.dll']),
              (Abi.linuxX64, ['linux', 'libisar.so']),
              (Abi.macosX64, ['macos', 'libisar.dylib']),
              (Abi.macosArm64, ['macos', 'libisar.dylib']),
            ];
            for (final (abi, segments) in candidates) {
              final libFile = File(p.joinAll([rootPath, ...segments]));
              if (await libFile.exists()) {
                libraries[abi] = libFile.path;
              }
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

Future<void> _pumpUntil(WidgetTester tester, bool Function() condition) async {
  for (var i = 0; i < 160; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump();
    if (condition()) return;
  }
}

Future<void> _closeTestIsarSafely(
  WidgetTester tester,
  Isar isar,
  Directory tempDir,
) async {
  await tester.pumpWidget(const SizedBox.shrink());
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump();
  }
  await tester.runAsync(() async {
    await isar.close(deleteFromDisk: true);
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });
}

Offset _ratioToMapGlobal(WidgetTester tester, double xRatio, double yRatio) {
  final stackBox = tester.renderObject<RenderBox>(
    find.descendant(
      of: find.byType(PhotoView),
      matching: find.byWidgetPredicate((w) => w is Stack && w.key is GlobalKey),
    ),
  );
  final bounds =
      computeMapImageBounds(stackBox.size.width, stackBox.size.height);
  return stackBox.localToGlobal(
    Offset(
      bounds.offsetX + xRatio * bounds.width,
      bounds.offsetY + yRatio * bounds.height,
    ),
  );
}

Future<void> _waitForMapReady(WidgetTester tester, {Isar? isar}) async {
  await _pumpUntil(
    tester,
    () =>
        find.text('编辑').evaluate().isNotEmpty &&
        find.byType(PhotoView).evaluate().isNotEmpty &&
        find
            .byWidgetPredicate(
              (w) => w is CustomPaint && w.painter is ClusterBatchPainter,
            )
            .evaluate()
            .isNotEmpty,
  );
  await tester.runAsync(() async {
    await Future<void>.delayed(const Duration(milliseconds: 80));
    if (isar != null) {
      await isar.writeTxn(() async {});
    }
  });
  await tester.pump();
}

Future<void> _dismissShortSnackBar(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump(const Duration(seconds: 3));
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 200));
    if (find.byType(SnackBar).evaluate().isEmpty) break;
  }
}

Future<void> _tapMapAtRatio(
  WidgetTester tester,
  double xRatio,
  double yRatio,
) async {
  await tester.tapAt(_ratioToMapGlobal(tester, xRatio, yRatio));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _tapMapAndOpenPanel(
  WidgetTester tester,
  double xRatio,
  double yRatio,
  bool Function() readyCondition,
) async {
  await _tapMapAtRatio(tester, xRatio, yRatio);
  await _pumpUntil(tester, readyCondition);
  await tester.pump(const Duration(milliseconds: 350));
}

Grenade _makeGrenade({
  required int id,
  required double xRatio,
  required double yRatio,
  int type = GrenadeType.smoke,
  int team = TeamType.all,
  bool isFavorite = false,
  bool isNewImport = false,
  double? impactXRatio,
  double? impactYRatio,
}) {
  return Grenade(
    title: 'Grenade $id',
    type: type,
    team: team,
    isFavorite: isFavorite,
    isNewImport: isNewImport,
    xRatio: xRatio,
    yRatio: yRatio,
  )
    ..id = id
    ..impactXRatio = impactXRatio
    ..impactYRatio = impactYRatio;
}

void main() {
  setUpAll(() async {
    await _initIsarCoreForTest();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('map_screen 公开导出契约与聚类回归测试', () {
    test('map_screen 导出三个地图状态 Provider 且默认值正确', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      expect(container.read(isEditModeProvider), isFalse);
      expect(container.read(selectedLayerIndexProvider), 0);
      expect(container.read(selectedTagIdsProvider), isEmpty);

      container.read(isEditModeProvider.notifier).state = true;
      container.read(selectedLayerIndexProvider.notifier).state = 2;
      container.read(selectedTagIdsProvider.notifier).state = {10, 20};

      expect(container.read(isEditModeProvider), isTrue);
      expect(container.read(selectedLayerIndexProvider), 2);
      expect(container.read(selectedTagIdsProvider), equals({10, 20}));
    });

    test('clusterGrenades 与 clusterGrenadesByImpact 处理空列表均返回空集合', () {
      expect(clusterGrenades(const []), isEmpty);
      expect(clusterGrenades(const [], threshold: 0.05), isEmpty);
      expect(clusterGrenadesByImpact(const []), isEmpty);
      expect(clusterGrenadesByImpact(const [], threshold: 0.05), isEmpty);
    });

    test('threshold <= 0 时禁用合并并保持各自独立成簇', () {
      final g1 = _makeGrenade(
        id: 1,
        xRatio: 0.2,
        yRatio: 0.3,
        impactXRatio: 0.4,
        impactYRatio: 0.5,
      );
      final g2 = _makeGrenade(
        id: 2,
        xRatio: 0.2,
        yRatio: 0.3,
        type: GrenadeType.flash,
        impactXRatio: 0.4,
        impactYRatio: 0.5,
      );
      final gNoImpact = _makeGrenade(
        id: 3,
        xRatio: 0.2,
        yRatio: 0.3,
      );
      final gWallbang = _makeGrenade(
        id: 4,
        xRatio: 0.2,
        yRatio: 0.3,
        type: GrenadeType.wallbang,
        impactXRatio: 0.4,
        impactYRatio: 0.5,
      );

      for (final threshold in [0.0, -0.02]) {
        final throwClusters = clusterGrenades([g1, g2, gNoImpact, gWallbang],
            threshold: threshold);
        expect(throwClusters, hasLength(4));
        expect(throwClusters.every((c) => c.grenades.length == 1), isTrue);

        final impactClusters = clusterGrenadesByImpact(
            [g1, g2, gNoImpact, gWallbang],
            threshold: threshold);
        expect(impactClusters, hasLength(2));
        expect(
          impactClusters.expand((c) => c.grenades).map((g) => g.id).toList(),
          equals([1, 2]),
        );
      }
    });

    test('9 宫格跨网格边界邻近点正确合并并计算质心均值', () {
      // 阈值 0.05 下，(0.049, 0.049) 与 (0.051, 0.051)、(0.052, 0.048) 落在不同网格但邻接
      final a = _makeGrenade(
        id: 1,
        xRatio: 0.049,
        yRatio: 0.049,
        impactXRatio: 0.149,
        impactYRatio: 0.149,
      );
      final b = _makeGrenade(
        id: 2,
        xRatio: 0.051,
        yRatio: 0.051,
        impactXRatio: 0.151,
        impactYRatio: 0.151,
      );
      final c = _makeGrenade(
        id: 3,
        xRatio: 0.052,
        yRatio: 0.048,
        impactXRatio: 0.152,
        impactYRatio: 0.148,
      );

      final throwClusters = clusterGrenades([a, b, c], threshold: 0.05);
      expect(throwClusters, hasLength(1));
      expect(throwClusters.first.grenades.map((g) => g.id), equals([1, 2, 3]));
      expect(
        throwClusters.first.xRatio,
        closeTo((0.049 + 0.051 + 0.052) / 3, 1e-9),
      );
      expect(
        throwClusters.first.yRatio,
        closeTo((0.049 + 0.051 + 0.048) / 3, 1e-9),
      );

      final impactClusters =
          clusterGrenadesByImpact([a, b, c], threshold: 0.05);
      expect(impactClusters, hasLength(1));
      expect(impactClusters.first.grenades.map((g) => g.id), equals([1, 2, 3]));
      expect(
        impactClusters.first.xRatio,
        closeTo((0.149 + 0.151 + 0.152) / 3, 1e-9),
      );
      expect(
        impactClusters.first.yRatio,
        closeTo((0.149 + 0.151 + 0.148) / 3, 1e-9),
      );
    });

    test('远距点与刚好达到阈值边界的点保持分离', () {
      final origin = _makeGrenade(
        id: 1,
        xRatio: 0.25,
        yRatio: 0.25,
        impactXRatio: 0.35,
        impactYRatio: 0.25,
      );
      final exactBoundary = _makeGrenade(
        id: 2,
        xRatio: 0.375,
        yRatio: 0.25,
        impactXRatio: 0.475,
        impactYRatio: 0.25,
      );
      final farAway = _makeGrenade(
        id: 3,
        xRatio: 0.75,
        yRatio: 0.75,
        impactXRatio: 0.85,
        impactYRatio: 0.75,
      );

      final throwClusters =
          clusterGrenades([origin, exactBoundary, farAway], threshold: 0.125);
      expect(throwClusters, hasLength(3));

      final impactClusters = clusterGrenadesByImpact(
          [origin, exactBoundary, farAway],
          threshold: 0.125);
      expect(impactClusters, hasLength(3));
    });

    test('GrenadeCluster 正确推导 primaryType、primaryTeam 与状态标记', () {
      final ctSmoke = _makeGrenade(
        id: 1,
        xRatio: 0.1,
        yRatio: 0.1,
        type: GrenadeType.smoke,
        team: TeamType.ct,
      );
      final tFlash = _makeGrenade(
        id: 2,
        xRatio: 0.1,
        yRatio: 0.1,
        type: GrenadeType.flash,
        team: TeamType.t,
        isFavorite: true,
      );
      final allHe = _makeGrenade(
        id: 3,
        xRatio: 0.1,
        yRatio: 0.1,
        type: GrenadeType.he,
        team: TeamType.all,
        isNewImport: true,
      );
      final ctSmokePlain = _makeGrenade(
        id: 4,
        xRatio: 0.1,
        yRatio: 0.1,
        type: GrenadeType.smoke,
        team: TeamType.ct,
      );

      final singleCluster = GrenadeCluster(
        xRatio: 0.1,
        yRatio: 0.1,
        grenades: [ctSmoke],
      );
      expect(singleCluster.primaryType, GrenadeType.smoke);
      expect(singleCluster.primaryTeam, TeamType.ct);
      expect(singleCluster.hasMultipleTypes, isFalse);
      expect(singleCluster.hasFavorite, isFalse);
      expect(singleCluster.hasNewImport, isFalse);

      final sameTypeCtWithAll = GrenadeCluster(
        xRatio: 0.1,
        yRatio: 0.1,
        grenades: [ctSmoke, ctSmokePlain],
      );
      expect(sameTypeCtWithAll.primaryType, GrenadeType.smoke);
      expect(sameTypeCtWithAll.primaryTeam, TeamType.ct);
      expect(sameTypeCtWithAll.hasMultipleTypes, isFalse);

      final mixedCluster = GrenadeCluster(
        xRatio: 0.1,
        yRatio: 0.1,
        grenades: [ctSmoke, tFlash, allHe],
      );
      expect(mixedCluster.primaryType, GrenadeType.smoke);
      expect(mixedCluster.primaryTeam, TeamType.all);
      expect(mixedCluster.hasMultipleTypes, isTrue);
      expect(mixedCluster.hasFavorite, isTrue);
      expect(mixedCluster.hasNewImport, isTrue);

      final tOnlyCluster = GrenadeCluster(
        xRatio: 0.1,
        yRatio: 0.1,
        grenades: [tFlash],
      );
      expect(tOnlyCluster.primaryTeam, TeamType.t);
      expect(tOnlyCluster.hasFavorite, isTrue);
      expect(tOnlyCluster.hasNewImport, isFalse);

      final allOnlyCluster = GrenadeCluster(
        xRatio: 0.1,
        yRatio: 0.1,
        grenades: [allHe],
      );
      expect(allOnlyCluster.primaryTeam, TeamType.all);
      expect(allOnlyCluster.hasNewImport, isTrue);
    });
  });

  group('map_screen 面板状态、遮罩渲染与穿线交互回归测试', () {
    testWidgets(
        'MapClusterListPanelContent 刷新同一 cluster 时保持多选并剔除失效 ID，切换 cluster 时重置',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar isar;
      late MapLayer layer;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_panel_multi_');
        isar = await _openTestIsar(tempDir, 'panel_multi_test');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.mapLayers.putSync(layer);
        });
      });

      final g1 = _makeGrenade(id: 1, xRatio: 0.2, yRatio: 0.2);
      final g2 = _makeGrenade(
        id: 2,
        xRatio: 0.2,
        yRatio: 0.2,
        type: GrenadeType.flash,
      );
      final g3 = _makeGrenade(
        id: 3,
        xRatio: 0.2,
        yRatio: 0.2,
        type: GrenadeType.he,
      );
      final g4 = _makeGrenade(id: 4, xRatio: 0.8, yRatio: 0.8);
      final g5 = _makeGrenade(
        id: 5,
        xRatio: 0.8,
        yRatio: 0.8,
        type: GrenadeType.molotov,
      );

      Widget buildPanel({
        required List<Grenade> grenades,
        required GrenadeCluster cluster,
        bool isEditMode = true,
      }) {
        return ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: MapClusterListPanelContent(
                  grenades: grenades,
                  cluster: cluster,
                  layerId: layer.id,
                  isEditMode: isEditMode,
                  isImpactMode: false,
                  useLegacyMarkers: false,
                  selectedImpactTypeFilter: null,
                  selectedImpactGroupId: null,
                  onClosePanel: () {},
                  onSelectImpactFilter: (_, __) {},
                  onStartMoveCluster: () {},
                  onStartMoveImpactCluster: () {},
                  onCreateGrenadeAtCluster: () {},
                  onTapGrenade: (_) {},
                  onStartMoveSingleGrenade: (_) {},
                  onStartMoveSingleGrenadeImpact: (_) {},
                  onClearWallbangLine: (_, __) async {},
                  onOpenImpactAreaDrawing: (_) async {},
                  onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                  onDeleteGrenadesInBatch: (_) async {},
                  onParentRefresh: () {},
                ),
              ),
            ),
          ),
        );
      }

      try {
        final cluster1 = GrenadeCluster(
          xRatio: 0.2,
          yRatio: 0.2,
          grenades: [g1, g2, g3],
        );
        await tester.pumpWidget(
          buildPanel(grenades: [g1, g2, g3], cluster: cluster1),
        );
        await _pumpUntil(
          tester,
          () => find.text('该点位共 3 个道具').evaluate().isNotEmpty,
        );

        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();

        expect(find.text('已选择 0 个'), findsOneWidget);
        expect(find.text('删除(0)'), findsOneWidget);
        expect(find.byType(Checkbox), findsNWidgets(3));

        await tester.tap(find.text('Grenade 1'));
        await tester.pump();
        await tester.tap(find.text('Grenade 2'));
        await tester.pump();

        expect(find.text('已选择 2 个'), findsOneWidget);
        expect(find.text('删除(2)'), findsOneWidget);
        expect(
          tester
              .widgetList<Checkbox>(find.byType(Checkbox))
              .map((c) => c.value)
              .toList(),
          equals([true, true, false]),
        );

        // 重建同一 cluster 实例与道具对象时应保留多选模式与已选集合
        final g1Copy = _makeGrenade(id: 1, xRatio: 0.2, yRatio: 0.2);
        final g2Copy = _makeGrenade(
          id: 2,
          xRatio: 0.2,
          yRatio: 0.2,
          type: GrenadeType.flash,
        );
        final g3Copy = _makeGrenade(
          id: 3,
          xRatio: 0.2,
          yRatio: 0.2,
          type: GrenadeType.he,
        );
        final cluster1Rebuilt = GrenadeCluster(
          xRatio: 0.2,
          yRatio: 0.2,
          grenades: [g1Copy, g2Copy, g3Copy],
        );
        await tester.pumpWidget(
          buildPanel(
            grenades: [g1Copy, g2Copy, g3Copy],
            cluster: cluster1Rebuilt,
          ),
        );
        await tester.pump();

        expect(find.text('已选择 2 个'), findsOneWidget);
        expect(find.text('删除(2)'), findsOneWidget);
        expect(
          tester
              .widgetList<Checkbox>(find.byType(Checkbox))
              .map((c) => c.value)
              .toList(),
          equals([true, true, false]),
        );

        // 筛选移除 Grenade 2 后应自动剔除对应勾选 ID 且保持多选模式
        final cluster1Filtered = GrenadeCluster(
          xRatio: 0.2,
          yRatio: 0.2,
          grenades: [g1Copy, g3Copy],
        );
        await tester.pumpWidget(
          buildPanel(
            grenades: [g1Copy, g3Copy],
            cluster: cluster1Filtered,
          ),
        );
        await tester.pump();

        expect(find.text('已选择 1 个'), findsOneWidget);
        expect(find.text('删除(1)'), findsOneWidget);
        expect(
          tester
              .widgetList<Checkbox>(find.byType(Checkbox))
              .map((c) => c.value)
              .toList(),
          equals([true, false]),
        );

        await tester.pumpWidget(
          buildPanel(
            grenades: [g1Copy, g2Copy, g3Copy],
            cluster: cluster1Rebuilt,
          ),
        );
        await tester.pump();

        expect(find.text('已选择 1 个'), findsOneWidget);
        expect(
          tester
              .widgetList<Checkbox>(find.byType(Checkbox))
              .map((c) => c.value)
              .toList(),
          equals([true, false, false]),
        );

        // 切换至另一 cluster 时应退出多选模式并清空已选集合
        final cluster2 = GrenadeCluster(
          xRatio: 0.8,
          yRatio: 0.8,
          grenades: [g4, g5],
        );
        await tester.pumpWidget(
          buildPanel(grenades: [g4, g5], cluster: cluster2),
        );
        await _pumpUntil(
          tester,
          () => find.text('该点位共 2 个道具').evaluate().isNotEmpty,
        );

        expect(find.byType(Checkbox), findsNothing);
        expect(find.text('已选择 1 个'), findsNothing);
        expect(find.byTooltip('批量删除'), findsOneWidget);

        await tester.pumpWidget(
          buildPanel(grenades: [g1Copy, g2Copy, g3Copy], cluster: cluster1),
        );
        await _pumpUntil(
          tester,
          () => find.text('该点位共 3 个道具').evaluate().isNotEmpty,
        );
        expect(find.byType(Checkbox), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('MapImpactAreaOverlay 仅渲染烟雾弹与燃烧弹且聚类标记 ignorePointer 透传指针事件',
        (tester) async {
      const strokesJson =
          '[{"points":[[0.4,0.4],[0.6,0.6]],"widthRatio":0.05}]';
      const constraints = BoxConstraints.tightFor(width: 400, height: 400);

      for (final entry in <(int, bool)>[
        (GrenadeType.smoke, true),
        (GrenadeType.molotov, true),
        (GrenadeType.flash, false),
        (GrenadeType.he, false),
        (GrenadeType.wallbang, false),
      ]) {
        final (type, shouldPaint) = entry;
        final grenade = _makeGrenade(
          id: type + 10,
          xRatio: 0.3,
          yRatio: 0.3,
          type: type,
          impactXRatio: 0.5,
          impactYRatio: 0.5,
        )..impactAreaStrokes = strokesJson;

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: SizedBox(
                  width: 400,
                  height: 400,
                  child: Stack(
                    children: [
                      MapImpactAreaOverlay(
                        grenade: grenade,
                        constraints: constraints,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final paintFinder = find.descendant(
          of: find.byType(MapImpactAreaOverlay),
          matching: find.byType(CustomPaint),
        );
        if (shouldPaint) {
          expect(paintFinder, findsOneWidget);
          final customPaint = tester.widget<CustomPaint>(paintFinder);
          expect(customPaint.painter, isA<ImpactAreaPainter>());
        } else {
          expect(paintFinder, findsNothing);
        }
      }

      // buildMapMarkerOverlayWidgets 也应过滤非烟火类型的残留涂鸦
      final smoke = _makeGrenade(
        id: 21,
        xRatio: 0.5,
        yRatio: 0.5,
        type: GrenadeType.smoke,
        impactXRatio: 0.6,
        impactYRatio: 0.6,
      )..impactAreaStrokes = '[{"points":[[0.6,0.6]],"widthRatio":0.05}]';
      final flashResidual = _makeGrenade(
        id: 22,
        xRatio: 0.5,
        yRatio: 0.5,
        type: GrenadeType.flash,
        impactXRatio: 0.6,
        impactYRatio: 0.6,
      )..impactAreaStrokes = '[{"points":[[0.61,0.61]],"widthRatio":0.05}]';
      final heResidual = _makeGrenade(
        id: 23,
        xRatio: 0.5,
        yRatio: 0.5,
        type: GrenadeType.he,
        impactXRatio: 0.6,
        impactYRatio: 0.6,
      )..impactAreaStrokes = '[{"points":[[0.62,0.62]],"widthRatio":0.05}]';
      final wallbangResidual = _makeGrenade(
        id: 24,
        xRatio: 0.5,
        yRatio: 0.5,
        type: GrenadeType.wallbang,
        impactXRatio: 0.6,
        impactYRatio: 0.6,
      )..impactAreaStrokes = '[{"points":[[0.63,0.63]],"widthRatio":0.05}]';
      final cluster = GrenadeCluster(
        xRatio: 0.5,
        yRatio: 0.5,
        grenades: [smoke, flashResidual, heResidual, wallbangResidual],
      );
      final imageBounds = computeMapImageBounds(400, 400);
      final visibleRect = (left: 0.0, top: 0.0, right: 1.0, bottom: 1.0);
      final tick = ValueNotifier<int>(0);
      addTearDown(tick.dispose);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 400,
                child: Builder(
                  builder: (context) => Stack(
                    children: buildMapMarkerOverlayWidgets(
                      context: context,
                      list: [
                        smoke,
                        flashResidual,
                        heResidual,
                        wallbangResidual
                      ],
                      constraints: constraints,
                      scale: 1.0,
                      markerScale: 1.0,
                      imageBounds: imageBounds,
                      visibleRatioRect: visibleRect,
                      pointCullMarginX: 0.1,
                      pointCullMarginY: 0.1,
                      lineCullMarginX: 0.1,
                      lineCullMarginY: 0.1,
                      isEditMode: true,
                      isImpactMode: false,
                      useLegacyMarkers: false,
                      currentLayerId: 1,
                      spawnPartition: (
                        occupiedKeys: const <String>{},
                        regularGrenades: [
                          smoke,
                          flashResidual,
                          heResidual,
                          wallbangResidual,
                        ],
                        spawnEntries: const <({
                          String key,
                          GrenadeCluster cluster
                        })>[],
                      ),
                      selectedClusterForImpact: cluster,
                      selectedImpactTypeFilter: null,
                      selectedImpactGroupId: null,
                      draggingCluster: null,
                      joystickCluster: null,
                      draggingImpactCluster: null,
                      joystickImpactCluster: null,
                      isBatchedClusterLongPressDragActive: false,
                      frozenThrowBatchClusters: null,
                      frozenImpactBatchClusters: null,
                      batchedDragVisualTick: tick,
                      grenadeTypePictures: const {},
                      adaptiveClusterThreshold: 0.02,
                      getThrowClusters: (g, {required threshold}) =>
                          clusterGrenades(g, threshold: threshold),
                      getImpactClusters: (g, {required threshold}) =>
                          clusterGrenadesByImpact(g, threshold: threshold),
                      buildImpactClusterWidget: (c, _) =>
                          const SizedBox.shrink(),
                      buildThrowClusterWidget: (c, _) =>
                          const SizedBox.shrink(),
                      setBatchState: ({
                        required tapClusters,
                        required paintClusters,
                        required enableHitTest,
                        required clustersAreImpact,
                      }) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(MapImpactAreaOverlay), findsOneWidget);
      final renderedOverlay = tester.widget<MapImpactAreaOverlay>(
        find.byType(MapImpactAreaOverlay),
      );
      expect(renderedOverlay.grenade.type, GrenadeType.smoke);

      // 聚类标记在 ignorePointer 为 true 时不拦截点击和长按，透传给父级画布
      var throwTapCount = 0;
      var throwLongPressCount = 0;
      var impactTapCount = 0;
      var impactLongPressCount = 0;
      var parentTapCount = 0;
      var parentLongPressCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 300,
              height: 300,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => parentTapCount++,
                onLongPressStart: (_) => parentLongPressCount++,
                child: Stack(
                  children: [
                    MapThrowClusterMarker(
                      cluster: GrenadeCluster(
                        xRatio: 0.3,
                        yRatio: 0.3,
                        grenades: [smoke],
                      ),
                      markerScale: 1.0,
                      imageBounds: computeMapImageBounds(300, 300),
                      denseStyle: false,
                      useLegacyMarkers: false,
                      ignorePointer: true,
                      onTap: () => throwTapCount++,
                      onLongPressStart: (_) => throwLongPressCount++,
                    ),
                    MapImpactClusterMarker(
                      cluster: GrenadeCluster(
                        xRatio: 0.7,
                        yRatio: 0.7,
                        grenades: [smoke],
                      ),
                      markerScale: 1.0,
                      imageBounds: computeMapImageBounds(300, 300),
                      denseStyle: false,
                      isSelected: false,
                      isDragging: false,
                      isJoystickMoving: false,
                      ignorePointer: true,
                      onTap: () => impactTapCount++,
                      onLongPressStart: (_) => impactLongPressCount++,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final throwIgnore = tester.widget<IgnorePointer>(
        find.descendant(
          of: find.byType(MapThrowClusterMarker),
          matching: find.byType(IgnorePointer),
        ),
      );
      final impactIgnore = tester.widget<IgnorePointer>(
        find.descendant(
          of: find.byType(MapImpactClusterMarker),
          matching: find.byType(IgnorePointer),
        ),
      );
      expect(throwIgnore.ignoring, isTrue);
      expect(impactIgnore.ignoring, isTrue);

      await tester.tap(find.byType(MapThrowClusterMarker), warnIfMissed: false);
      await tester.pump();
      await tester.longPress(
        find.byType(MapImpactClusterMarker),
        warnIfMissed: false,
      );
      await tester.pump();

      expect(throwTapCount, 0);
      expect(throwLongPressCount, 0);
      expect(impactTapCount, 0);
      expect(impactLongPressCount, 0);
      expect(parentTapCount, 1);
      expect(parentLongPressCount, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('MapScreen 端到端：从面板设置穿线时禁用聚类并行长按拖拽并可点击已有聚类坐标完成落穿线',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade smokeInCluster1;
      late Grenade wallbangInCluster1;
      late Grenade targetSmokeCluster2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_map_wallbang_e2e_');
        isar = await _openTestIsar(tempDir, 'map_wallbang_e2e_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        smokeInCluster1 = Grenade(
          title: 'A点烟雾',
          type: GrenadeType.smoke,
          team: TeamType.ct,
          xRatio: 0.30,
          yRatio: 0.40,
          hasLocalEdits: false,
        );
        wallbangInCluster1 = Grenade(
          title: '木门穿点',
          type: GrenadeType.wallbang,
          team: TeamType.ct,
          xRatio: 0.30,
          yRatio: 0.40,
          hasLocalEdits: false,
        );
        targetSmokeCluster2 = Grenade(
          title: '目标烟雾点位',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.70,
          yRatio: 0.45,
          hasLocalEdits: false,
        );

        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([
            smokeInCluster1,
            wallbangInCluster1,
            targetSmokeCluster2,
          ]);
          for (final g in [
            smokeInCluster1,
            wallbangInCluster1,
            targetSmokeCluster2,
          ]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () =>
              find.text('编辑').evaluate().isNotEmpty &&
              find.byType(PhotoView).evaluate().isNotEmpty,
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pump();

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();

        await tester.tapAt(_ratioToMapGlobal(tester, 0.30, 0.40));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _pumpUntil(
          tester,
          () =>
              find.text('该点位共 2 个道具').evaluate().isNotEmpty &&
              find.byTooltip('设置穿线').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.byTooltip('设置穿线'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图设置穿线方位「木门穿点」').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));

        // 穿线选点中长按并拖拽另一聚类，不应触发并行拖拽移动
        final cluster2Pos = _ratioToMapGlobal(tester, 0.70, 0.45);
        final dragTargetPos = _ratioToMapGlobal(tester, 0.85, 0.65);
        final gesture = await tester.startGesture(cluster2Pos);
        await tester.pump(const Duration(milliseconds: 600));
        await gesture.moveTo(dragTargetPos);
        await tester.pump(const Duration(milliseconds: 100));
        await gesture.up();
        await tester.pump(const Duration(milliseconds: 100));

        final afterLongPressTarget =
            isar.grenades.getSync(targetSmokeCluster2.id)!;
        expect(afterLongPressTarget.xRatio, closeTo(0.70, 1e-6));
        expect(afterLongPressTarget.yRatio, closeTo(0.45, 1e-6));
        expect(afterLongPressTarget.hasLocalEdits, isFalse);

        // 点击已有聚类坐标应跳过聚类弹窗直接完成穿线设置并标记 hasLocalEdits
        await tester.tapAt(cluster2Pos);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _pumpUntil(
          tester,
          () =>
              isar.grenades.getSync(wallbangInCluster1.id)?.impactXRatio !=
              null,
        );
        await _pumpUntil(
          tester,
          () => find.text('该点位共 2 个道具').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));

        final updatedWallbang = isar.grenades.getSync(wallbangInCluster1.id)!;
        expect(updatedWallbang.impactXRatio, closeTo(0.70, 0.01));
        expect(updatedWallbang.impactYRatio, closeTo(0.45, 0.01));
        expect(updatedWallbang.hasLocalEdits, isTrue);
        expect(find.byType(MapWallbangLine), findsOneWidget);

        final untouchedTarget = isar.grenades.getSync(targetSmokeCluster2.id)!;
        expect(untouchedTarget.xRatio, closeTo(0.70, 1e-6));
        expect(untouchedTarget.yRatio, closeTo(0.45, 1e-6));
        expect(untouchedTarget.hasLocalEdits, isFalse);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('装饰覆盖标记均在 Positioned 内含 IgnorePointer 且透传指针事件', (tester) async {
      final grenade = _makeGrenade(
        id: 77,
        xRatio: 0.25,
        yRatio: 0.35,
        type: GrenadeType.smoke,
        impactXRatio: 0.65,
        impactYRatio: 0.55,
      );
      final cluster = GrenadeCluster(
        xRatio: 0.25,
        yRatio: 0.35,
        grenades: [
          grenade,
          _makeGrenade(
            id: 78,
            xRatio: 0.25,
            yRatio: 0.35,
            type: GrenadeType.flash,
          ),
        ],
      );
      final bounds = computeMapImageBounds(320, 320);
      var parentTapCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 320,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => parentTapCount++,
                child: Stack(
                  children: [
                    MapSelectedClusterMarker(
                      cluster: cluster,
                      markerScale: 1.0,
                      imageBounds: bounds,
                      useLegacyMarkers: false,
                    ),
                    MapSelectedThrowPointMarker(
                      grenade: _makeGrenade(
                        id: 79,
                        xRatio: 0.5,
                        yRatio: 0.3,
                      ),
                      markerScale: 1.0,
                      imageBounds: bounds,
                      useLegacyMarkers: false,
                    ),
                    MapThrowPointMarker(
                      grenade: _makeGrenade(
                        id: 80,
                        xRatio: 0.3,
                        yRatio: 0.7,
                      ),
                      markerScale: 1.0,
                      imageBounds: bounds,
                      useLegacyMarkers: false,
                    ),
                    MapImpactMarker(
                      grenade: grenade,
                      markerScale: 1.0,
                      imageBounds: bounds,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      for (final markerType in [
        MapSelectedClusterMarker,
        MapSelectedThrowPointMarker,
        MapThrowPointMarker,
        MapImpactMarker,
      ]) {
        final markerFinder = find.byType(markerType);
        final positionedFinder = find.descendant(
          of: markerFinder,
          matching: find.byType(Positioned),
        );
        expect(positionedFinder, findsWidgets);
        final ignoreFinder = find.descendant(
          of: positionedFinder.first,
          matching: find.byType(IgnorePointer),
        );
        expect(ignoreFinder, findsWidgets);
        expect(
            tester.widget<IgnorePointer>(ignoreFinder.first).ignoring, isTrue);

        final beforeTaps = parentTapCount;
        await tester.tap(markerFinder, warnIfMissed: false);
        await tester.pump();
        expect(parentTapCount, beforeTaps + 1);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('点位面板点击移动整体、移动爆点、添加道具正常进入交互流且不抛空指针',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade smokeA;
      late Grenade smokeB;

      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_panel_actions_e2e_');
        isar = await _openTestIsar(tempDir, 'panel_actions_e2e_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        smokeA = Grenade(
          title: '烟雾A',
          type: GrenadeType.smoke,
          team: TeamType.ct,
          xRatio: 0.30,
          yRatio: 0.40,
        )
          ..impactXRatio = 0.65
          ..impactYRatio = 0.55;
        smokeB = Grenade(
          title: '烟雾B',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.30,
          yRatio: 0.40,
        )
          ..impactXRatio = 0.65
          ..impactYRatio = 0.55;

        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([smokeA, smokeB]);
          for (final g in [smokeA, smokeB]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 点击聚类打开面板并触发「移动整体」
        await _tapMapAndOpenPanel(
          tester,
          0.30,
          0.40,
          () =>
              find.text('该点位共 2 个道具').evaluate().isNotEmpty &&
              find.byTooltip('移动整体').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动整体'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动点位，或点击取消').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('该点位共 2 个道具'), findsNothing);
        expect(tester.takeException(), isNull);

        await _tapMapAtRatio(tester, 0.22, 0.28);
        await _pumpUntil(
          tester,
          () =>
              (isar.grenades.getSync(smokeA.id)?.xRatio ?? 0) < 0.25 &&
              find.text('✓ 点位已移动').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 再次点击移动后聚类并触发「添加道具」
        await _tapMapAndOpenPanel(
          tester,
          0.22,
          0.28,
          () =>
              find.text('该点位共 2 个道具').evaluate().isNotEmpty &&
              find.byTooltip('添加道具').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('添加道具'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
              find.byTooltip('保存标题').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        expect(isar.grenades.countSync(), 3);
        expect(tester.takeException(), isNull);

        await tester.pageBack();
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isEmpty &&
              find.byType(MapScreen).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 200));

        // 切到爆点浏览模式后点击「移动爆点」
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.65,
          0.55,
          () => find.text('未分类').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('未分类'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await _pumpUntil(
          tester,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byTooltip('移动爆点'), findsNothing);
        expect(tester.takeException(), isNull);

        await _tapMapAtRatio(tester, 0.75, 0.62);
        await _pumpUntil(
          tester,
          () =>
              (isar.grenades.getSync(smokeA.id)?.impactXRatio ?? 0) > 0.70 &&
              find.text('✓ 爆点已移动').evaluate().isNotEmpty,
        );
        expect(isar.grenades.getSync(smokeB.id)?.impactYRatio,
            closeTo(0.62, 0.02));
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('编辑态开启设置穿线或移动点位后切回浏览模式自动清理交互态且可正常点击点位',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade wallbang;
      late Grenade smoke;

      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_exit_edit_cleanup_');
        isar = await _openTestIsar(tempDir, 'exit_edit_cleanup_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        wallbang = Grenade(
          title: '中门穿点',
          type: GrenadeType.wallbang,
          team: TeamType.ct,
          xRatio: 0.30,
          yRatio: 0.40,
          hasLocalEdits: false,
        );
        smoke = Grenade(
          title: 'VIP烟雾',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.70,
          yRatio: 0.45,
          hasLocalEdits: false,
        );

        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([wallbang, smoke]);
          for (final g in [wallbang, smoke]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester);

        // 场景 A：开启「设置穿线」后切回浏览模式
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.30,
          0.40,
          () => find.byTooltip('设置穿线').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('设置穿线'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图设置穿线方位「中门穿点」').evaluate().isNotEmpty,
        );
        expect(find.text('点击地图设置穿线方位「中门穿点」'), findsOneWidget);

        await tester.tap(find.text('浏览'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('当前为查看模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tapAt(_ratioToMapGlobal(tester, 0.55, 0.60));
        await tester.pump(const Duration(milliseconds: 200));
        final wallbangAfterBlankTap = isar.grenades.getSync(wallbang.id)!;
        expect(wallbangAfterBlankTap.impactXRatio, isNull);
        expect(wallbangAfterBlankTap.impactYRatio, isNull);
        expect(wallbangAfterBlankTap.hasLocalEdits, isFalse);

        await _tapMapAndOpenPanel(
          tester,
          0.70,
          0.45,
          () => find.text('VIP烟雾').evaluate().isNotEmpty,
        );
        expect(find.text('VIP烟雾'), findsOneWidget);

        // 场景 B：开启「移动整体」后切回浏览模式
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.textContaining('当前为编辑模式').evaluate().isNotEmpty &&
              find.byTooltip('移动整体').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('移动整体'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动点位，或点击取消').evaluate().isNotEmpty,
        );
        expect(find.text('点击地图新位置以移动点位，或点击取消'), findsOneWidget);

        await tester.tap(find.text('浏览'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('当前为查看模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tapAt(_ratioToMapGlobal(tester, 0.50, 0.25));
        await tester.pump(const Duration(milliseconds: 200));
        final smokeAfterBlankTap = isar.grenades.getSync(smoke.id)!;
        expect(smokeAfterBlankTap.xRatio, closeTo(0.70, 1e-6));
        expect(smokeAfterBlankTap.yRatio, closeTo(0.45, 1e-6));
        expect(smokeAfterBlankTap.hasLocalEdits, isFalse);

        await _tapMapAndOpenPanel(
          tester,
          0.30,
          0.40,
          () => find.text('中门穿点').evaluate().isNotEmpty,
        );
        expect(find.text('中门穿点'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('整体移动爆点簇同步更新 ImpactGroup 坐标，单道具爆点移出范围或清空后自动清空 impactGroupId',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup group;
      late Grenade g1;
      late Grenade g2;

      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_impact_group_sync_');
        isar = await _openTestIsar(tempDir, 'impact_group_sync_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          group = ImpactGroup(
            name: 'A包点烟',
            type: GrenadeType.smoke,
            impactXRatio: 0.60,
            impactYRatio: 0.50,
            layerId: layer.id,
          );
          isar.impactGroups.putSync(group);
          g1 = Grenade(
            title: '一号烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.25,
            yRatio: 0.30,
          )
            ..impactXRatio = 0.60
            ..impactYRatio = 0.50
            ..impactGroupId = group.id;
          g2 = Grenade(
            title: '二号烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.25,
            yRatio: 0.70,
          )
            ..impactXRatio = 0.60
            ..impactYRatio = 0.50
            ..impactGroupId = group.id;
          isar.grenades.putAllSync([g1, g2]);
          for (final g in [g1, g2]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 整体移动爆点簇
        await _tapMapAndOpenPanel(
          tester,
          0.60,
          0.50,
          () => find.text('A包点烟').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('A包点烟'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await _pumpUntil(
          tester,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));

        await _tapMapAtRatio(tester, 0.72, 0.42);
        await _pumpUntil(
          tester,
          () =>
              (isar.impactGroups.getSync(group.id)?.impactXRatio ?? 0) > 0.70 &&
              find.text('✓ 爆点已移动').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        final movedGroup = isar.impactGroups.getSync(group.id)!;
        final g1AfterGroupMove = isar.grenades.getSync(g1.id)!;
        final g2AfterGroupMove = isar.grenades.getSync(g2.id)!;
        expect(movedGroup.impactXRatio, closeTo(0.72, 0.02));
        expect(movedGroup.impactYRatio, closeTo(0.42, 0.02));
        expect(g1AfterGroupMove.impactGroupId, group.id);
        expect(g2AfterGroupMove.impactGroupId, group.id);

        // 单道具爆点移出分组半径外自动清空 impactGroupId
        await _tapMapAndOpenPanel(
          tester,
          movedGroup.impactXRatio,
          movedGroup.impactYRatio,
          () => find.text('A包点烟').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('A包点烟'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await _pumpUntil(
          tester,
          () => find.byTooltip('设置/移动爆点').evaluate().length == 2,
        );
        final g1Tile = find.ancestor(
          of: find.text('一号烟'),
          matching: find.byType(ListTile),
        );
        await tester.tap(
          find.descendant(
            of: g1Tile,
            matching: find.byTooltip('设置/移动爆点'),
          ),
        );
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图移动爆点「一号烟」').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));

        await _tapMapAtRatio(tester, 0.35, 0.65);
        await _pumpUntil(
          tester,
          () =>
              isar.grenades.getSync(g1.id)?.impactGroupId == null &&
              find.text('✓ 爆点位置已更新').evaluate().isNotEmpty,
        );
        expect(isar.grenades.getSync(g1.id)!.impactXRatio, closeTo(0.35, 0.02));
        expect(isar.grenades.getSync(g2.id)!.impactGroupId, group.id);
        await _dismissShortSnackBar(tester);

        // 关闭自动重选面板后进入二号烟详情页清空爆点并验证清空 impactGroupId
        final panelCloseFinder = find.descendant(
          of: find.byType(MapClusterListPanel),
          matching: find.byIcon(Icons.close),
        );
        for (var i = 0;
            i < 160 && panelCloseFinder.evaluate().isEmpty;
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(panelCloseFinder, findsOneWidget);
        await tester.tap(panelCloseFinder);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await _tapMapAndOpenPanel(
          tester,
          movedGroup.impactXRatio,
          movedGroup.impactYRatio,
          () =>
              find.text('A包点烟').evaluate().isNotEmpty &&
              find.byTooltip('添加爆点分组').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('A包点烟'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('二号烟').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('二号烟'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
              find.text('清除爆点').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));

        await tester.tap(find.text('清除爆点'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await _pumpUntil(
          tester,
          () => find.byType(AlertDialog).evaluate().isNotEmpty,
        );
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('清除'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await _pumpUntil(
          tester,
          () =>
              isar.grenades.getSync(g2.id)?.impactXRatio == null &&
              find.text('爆点已清除').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        final g2Cleared = isar.grenades.getSync(g2.id)!;
        expect(g2Cleared.impactXRatio, isNull);
        expect(g2Cleared.impactYRatio, isNull);
        expect(g2Cleared.impactGroupId, isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('地图页清空爆点涂鸦保存后将 impactAreaStrokes 清为 null 且不再绘制遮罩',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade smoke;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_map_clear_area_');
        isar = await _openTestIsar(tempDir, 'map_clear_area_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        smoke = Grenade(
          title: '待清空爆点烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.25,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.60
          ..impactYRatio = 0.50
          ..impactAreaStrokes =
              '[{"points":[[0.55,0.45],[0.65,0.55]],"widthRatio":0.05}]';
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(smoke);
          smoke.layer.value = layer;
          smoke.layer.saveSync();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.60,
          0.50,
          () => find.byTooltip('绘制爆点区域').evaluate().isNotEmpty,
        );
        expect(
          find.descendant(
            of: find.byType(MapImpactAreaOverlay),
            matching: find.byType(CustomPaint),
          ),
          findsOneWidget,
        );

        await tester.tap(find.byTooltip('绘制爆点区域'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.byType(AreaDrawScreen).evaluate().isNotEmpty &&
              find.byTooltip('清除').evaluate().isNotEmpty,
        );
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        await tester.tap(find.byTooltip('清除'));
        await tester.pump();
        await tester.tap(find.text('保存'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.byType(AreaDrawScreen).evaluate().isEmpty &&
              isar.grenades.getSync(smoke.id)?.impactAreaStrokes == null &&
              find.text('✓ 爆点区域已保存').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        expect(isar.grenades.getSync(smoke.id)?.impactAreaStrokes, isNull);
        expect(
          find.descendant(
            of: find.byType(MapImpactAreaOverlay),
            matching: find.byType(CustomPaint),
          ),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('筛选态批量移动部分可见爆点簇不误移留守与异类分组并解绑移远成员',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup groupMoved;
      late ImpactGroup groupStay;
      late ImpactGroup groupMolotov;
      late ImpactGroup groupEmptyMolotov;
      late Grenade smokeTMoved;
      late Grenade smokeTStay;
      late Grenade smokeCtStay;
      late Grenade molotovT;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_filtered_move_');
        isar = await _openTestIsar(tempDir, 'filtered_move_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();

          groupMoved = ImpactGroup(
            name: '专属移动烟分组',
            type: GrenadeType.smoke,
            impactXRatio: 0.60,
            impactYRatio: 0.50,
            layerId: layer.id,
          );
          groupStay = ImpactGroup(
            name: '共享留守烟分组',
            type: GrenadeType.smoke,
            impactXRatio: 0.60,
            impactYRatio: 0.50,
            layerId: layer.id,
          );
          groupMolotov = ImpactGroup(
            name: '异类燃烧分组',
            type: GrenadeType.molotov,
            impactXRatio: 0.60,
            impactYRatio: 0.50,
            layerId: layer.id,
          );
          groupEmptyMolotov = ImpactGroup(
            name: '异类空分组',
            type: GrenadeType.molotov,
            impactXRatio: 0.60,
            impactYRatio: 0.50,
            layerId: layer.id,
          );
          isar.impactGroups.putAllSync([
            groupMoved,
            groupStay,
            groupMolotov,
            groupEmptyMolotov,
          ]);

          smokeTMoved = Grenade(
            title: 'T方移动烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.20,
            yRatio: 0.20,
          )
            ..impactXRatio = 0.60
            ..impactYRatio = 0.50
            ..impactGroupId = groupMoved.id;
          smokeTStay = Grenade(
            title: 'T方共享烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.20,
            yRatio: 0.40,
          )
            ..impactXRatio = 0.60
            ..impactYRatio = 0.50
            ..impactGroupId = groupStay.id;
          smokeCtStay = Grenade(
            title: 'CT方留守烟',
            type: GrenadeType.smoke,
            team: TeamType.ct,
            xRatio: 0.20,
            yRatio: 0.60,
          )
            ..impactXRatio = 0.60
            ..impactYRatio = 0.50
            ..impactGroupId = groupStay.id;
          molotovT = Grenade(
            title: 'T方隐藏火',
            type: GrenadeType.molotov,
            team: TeamType.t,
            xRatio: 0.20,
            yRatio: 0.80,
          )
            ..impactXRatio = 0.60
            ..impactYRatio = 0.50
            ..impactGroupId = groupMolotov.id;
          isar.grenades.putAllSync([
            smokeTMoved,
            smokeTStay,
            smokeCtStay,
            molotovT,
          ]);
          for (final g in [smokeTMoved, smokeTStay, smokeCtStay, molotovT]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 仅保留 T 方烟雾弹可见，留守 CT 烟与 T 方燃烧弹留在原坐标
        await tester.tap(find.text('T'));
        await tester.pump();
        await tester.tap(find.text('火'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () {
            final painters = tester
                .widgetList<CustomPaint>(
                  find.byWidgetPredicate(
                    (w) =>
                        w is CustomPaint &&
                        w.painter is ImpactClusterBatchPainter,
                  ),
                )
                .toList();
            if (painters.isEmpty) return false;
            final batch = painters.first.painter as ImpactClusterBatchPainter;
            return batch.clusters.length == 1 &&
                batch.clusters.first.grenades.length == 2;
          },
        );
        await tester.pump();

        final dragGesture =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.60, 0.50));
        await tester.pump(const Duration(milliseconds: 650));
        await dragGesture.moveTo(_ratioToMapGlobal(tester, 0.76, 0.42));
        await tester.pump(const Duration(milliseconds: 80));
        await dragGesture.up();
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              (isar.grenades.getSync(smokeTMoved.id)?.impactXRatio ?? 0) >
                  0.70 &&
              (isar.grenades.getSync(smokeTStay.id)?.impactXRatio ?? 0) > 0.70,
        );

        final movedGroup = isar.impactGroups.getSync(groupMoved.id)!;
        final stayGroup = isar.impactGroups.getSync(groupStay.id)!;
        final molotovGroup = isar.impactGroups.getSync(groupMolotov.id)!;
        final emptyMolotovGroup =
            isar.impactGroups.getSync(groupEmptyMolotov.id)!;
        expect(movedGroup.impactXRatio, closeTo(0.76, 0.02));
        expect(movedGroup.impactYRatio, closeTo(0.42, 0.02));
        expect(stayGroup.impactXRatio, closeTo(0.60, 1e-6));
        expect(stayGroup.impactYRatio, closeTo(0.50, 1e-6));
        expect(molotovGroup.impactXRatio, closeTo(0.60, 1e-6));
        expect(molotovGroup.impactYRatio, closeTo(0.50, 1e-6));
        expect(emptyMolotovGroup.impactXRatio, closeTo(0.60, 1e-6));
        expect(emptyMolotovGroup.impactYRatio, closeTo(0.50, 1e-6));

        expect(isar.grenades.getSync(smokeTMoved.id)?.impactGroupId,
            groupMoved.id);
        expect(isar.grenades.getSync(smokeTStay.id)?.impactGroupId, isNull);
        expect(
            isar.grenades.getSync(smokeCtStay.id)?.impactGroupId, groupStay.id);
        expect(
            isar.grenades.getSync(molotovT.id)?.impactGroupId, groupMolotov.id);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    test('tagMatchedGrenadeIdsProvider 在所选标签已删除时返回 null 不把全图过滤为空', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_deleted_tag_filter_');
      final isar = await _openTestIsar(tempDir, 'deleted_tag_filter_test');
      final container = ProviderContainer(
        overrides: [isarProvider.overrideWithValue(isar)],
      );
      addTearDown(() async {
        container.dispose();
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final g1 = Grenade(
        title: '带标签烟',
        type: GrenadeType.smoke,
        xRatio: 0.2,
        yRatio: 0.2,
      );
      final g2 = Grenade(
        title: '未绑定烟',
        type: GrenadeType.smoke,
        xRatio: 0.4,
        yRatio: 0.4,
      );
      late Tag customTag;

      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();

        customTag = Tag(
          name: '待删标签',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          mapId: map.id,
        );
        await isar.tags.put(customTag);
        await isar.grenades.putAll([g1, g2]);
        for (final g in [g1, g2]) {
          g.layer.value = layer;
          await g.layer.save();
        }
        await isar.grenadeTags
            .put(GrenadeTag(grenadeId: g1.id, tagId: customTag.id));
      });

      final sub = container.listen(tagMatchedGrenadeIdsProvider, (_, __) {});
      addTearDown(sub.close);
      final filteredSub =
          container.listen(mapFilteredGrenadesProvider(layer.id), (_, __) {});
      addTearDown(filteredSub.close);

      container.read(selectedTagIdsProvider.notifier).state = {customTag.id};
      expect(
        await container.read(tagMatchedGrenadeIdsProvider.future),
        equals({g1.id}),
      );

      await TagService(isar).deleteTag(customTag.id);
      Set<int>? resolvedAfterDelete = const {-1};
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final asyncState = container.read(tagMatchedGrenadeIdsProvider);
        if (asyncState is AsyncData<Set<int>?> && asyncState.value == null) {
          resolvedAfterDelete = asyncState.value;
          break;
        }
      }
      expect(resolvedAfterDelete, isNull);
      final filteredAll =
          await container.read(mapFilteredGrenadesProvider(layer.id).future);
      expect(filteredAll.map((g) => g.id).toSet(), equals({g1.id, g2.id}));
    });

    testWidgets('ExportSelectAllBar 半选状态底层 Checkbox.value 为 null',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Column(
              children: [
                ExportSelectAllBar(
                  value: null,
                  tristate: true,
                  label: '全选',
                  onToggle: () {},
                ),
                ExportSelectAllBar(
                  value: true,
                  tristate: false,
                  label: '已全选',
                  onToggle: () {},
                ),
              ],
            ),
          ),
        ),
      );

      final checkboxes =
          tester.widgetList<Checkbox>(find.byType(Checkbox)).toList();
      expect(checkboxes.length, 2);
      expect(checkboxes[0].tristate, isTrue);
      expect(checkboxes[0].value, isNull);
      expect(checkboxes[1].tristate, isFalse);
      expect(checkboxes[1].value, isTrue);
    });

    testWidgets('默认收藏夹删除非空弹窗不显示迁移到默认夹按钮', (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late FavoriteFolderService folderService;
      late FavoriteFolder defaultFolder;
      late FavoriteFolder customFolder;
      late Grenade favInDefault;
      late Grenade favInCustom;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_del_fav_dialog_');
        isar = await _openTestIsar(tempDir, 'del_fav_dialog_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
        });
        folderService = FavoriteFolderService(isar);
        defaultFolder = await folderService.getOrCreateDefaultFolder(map.id);
        customFolder = await folderService.createFolder(map.id, '战术夹');
        favInDefault = Grenade(
          title: '默认夹烟',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
          isFavorite: true,
          favoriteFolderId: defaultFolder.id,
        );
        favInCustom = Grenade(
          title: '普通夹烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
          isFavorite: true,
          favoriteFolderId: customFolder.id,
        );
        isar.writeTxnSync(() {
          isar.grenades.putAllSync([favInDefault, favInCustom]);
        });
      });

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Column(
                  children: [
                    ElevatedButton(
                      onPressed: () => showDeleteFavoriteFolderDialog(
                        hostContext: ctx,
                        folderService: folderService,
                        folderData: FolderWithGrenades(
                          folder: defaultFolder,
                          grenades: [favInDefault],
                        ),
                      ),
                      child: const Text('删默认夹'),
                    ),
                    ElevatedButton(
                      onPressed: () => showDeleteFavoriteFolderDialog(
                        hostContext: ctx,
                        folderService: folderService,
                        folderData: FolderWithGrenades(
                          folder: customFolder,
                          grenades: [favInCustom],
                        ),
                      ),
                      child: const Text('删普通夹'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('删默认夹'));
        await tester.pumpAndSettle();
        expect(find.text('删除非空收藏夹'), findsOneWidget);
        expect(find.text('取消收藏'), findsOneWidget);
        expect(find.text('迁移到默认夹'), findsNothing);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('删普通夹'));
        await tester.pumpAndSettle();
        expect(find.text('删除非空收藏夹'), findsOneWidget);
        expect(find.text('迁移到默认夹'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('JoystickPad 在手势取消 onPanCancel 时停止漂移并归零', (tester) async {
      final moves = <Offset>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: JoystickPad(onMove: moves.add),
            ),
          ),
        ),
      );

      final center = tester.getCenter(find.byType(JoystickPad));
      final gesture = await tester.startGesture(center);
      await gesture.moveBy(const Offset(30, 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      expect(moves, isNotEmpty);
      final movedTransform = tester.widget<Transform>(
        find.descendant(
          of: find.byType(JoystickPad),
          matching: find.byType(Transform),
        ),
      );
      expect(movedTransform.transform.getTranslation().x, greaterThan(0));

      await gesture.cancel();
      await tester.pump();

      final resetTransform = tester.widget<Transform>(
        find.descendant(
          of: find.byType(JoystickPad),
          matching: find.byType(Transform),
        ),
      );
      final translation = resetTransform.transform.getTranslation();
      expect(translation.x, 0.0);
      expect(translation.y, 0.0);

      final countAtCancel = moves.length;
      await tester.pump(const Duration(milliseconds: 120));
      expect(moves.length, countAtCancel);
    });

    testWidgets('MapClusterListPanelContent 处于空爆点子视图时不渲染移动爆点按钮也不触发回调',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar isar;
      late MapLayer layer;
      late ImpactGroup emptyGroup;
      late ImpactGroup activeGroup;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_empty_subview_');
        isar = await _openTestIsar(tempDir, 'empty_subview_test');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        emptyGroup = ImpactGroup(
          name: '空分组',
          type: GrenadeType.smoke,
          impactXRatio: 0.4,
          impactYRatio: 0.4,
          layerId: layer.id,
        );
        activeGroup = ImpactGroup(
          name: '有道具分组',
          type: GrenadeType.smoke,
          impactXRatio: 0.4,
          impactYRatio: 0.4,
          layerId: layer.id,
        );
        isar.writeTxnSync(() {
          isar.mapLayers.putSync(layer);
          emptyGroup.layerId = layer.id;
          activeGroup.layerId = layer.id;
          isar.impactGroups.putAllSync([emptyGroup, activeGroup]);
        });
      });

      final g1 = _makeGrenade(
        id: 1,
        xRatio: 0.1,
        yRatio: 0.1,
        impactXRatio: 0.4,
        impactYRatio: 0.4,
      )..impactGroupId = activeGroup.id;
      final g2 = _makeGrenade(
        id: 2,
        xRatio: 0.2,
        yRatio: 0.2,
        impactXRatio: 0.4,
        impactYRatio: 0.4,
      )..impactGroupId = activeGroup.id;
      final cluster = GrenadeCluster(
        xRatio: 0.4,
        yRatio: 0.4,
        grenades: [g1, g2],
      );

      var moveClusterCalls = 0;
      var moveSubClusterCalls = 0;

      Widget buildPanel({
        int? selectedGroupId,
        int? selectedTypeFilter,
      }) {
        return ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: MapClusterListPanelContent(
                  grenades: [g1, g2],
                  cluster: cluster,
                  layerId: layer.id,
                  isEditMode: true,
                  isImpactMode: true,
                  useLegacyMarkers: false,
                  selectedImpactTypeFilter: selectedTypeFilter,
                  selectedImpactGroupId: selectedGroupId,
                  onClosePanel: () {},
                  onSelectImpactFilter: (_, __) {},
                  onStartMoveCluster: () {},
                  onStartMoveImpactCluster: () => moveClusterCalls++,
                  onStartMoveImpactSubCluster: (_) => moveSubClusterCalls++,
                  onCreateGrenadeAtCluster: () {},
                  onTapGrenade: (_) {},
                  onStartMoveSingleGrenade: (_) {},
                  onStartMoveSingleGrenadeImpact: (_) {},
                  onClearWallbangLine: (_, __) async {},
                  onOpenImpactAreaDrawing: (_) async {},
                  onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                  onDeleteGrenadesInBatch: (_) async {},
                  onParentRefresh: () {},
                ),
              ),
            ),
          ),
        );
      }

      try {
        await tester.pumpWidget(buildPanel(selectedGroupId: emptyGroup.id));
        await _pumpUntil(
          tester,
          () => find.text('空分组 (0)').evaluate().isNotEmpty,
        );

        expect(find.byTooltip('移动爆点'), findsNothing);
        expect(moveClusterCalls, 0);
        expect(moveSubClusterCalls, 0);

        await tester.pumpWidget(
          buildPanel(selectedTypeFilter: GrenadeType.he),
        );
        await tester.pump();
        expect(find.text('手雷 (0)'), findsOneWidget);
        expect(find.byTooltip('移动爆点'), findsNothing);

        // 切到全簇全量道具子视图时重新渲染移动爆点按钮并可正常触发
        await tester.pumpWidget(buildPanel(selectedGroupId: activeGroup.id));
        await _pumpUntil(
          tester,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        expect(moveClusterCalls, 1);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('showRenameImpactPointDialog 校验空输入与同爆点同类型重名，合法改名同步关联道具并写入墓碑',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup groupA;
      late ImpactGroup groupB;
      late ImpactGroup farSameNameGroup;
      late ImpactGroup samePointFlashGroup;
      late Grenade linkedGrenade;
      late Grenade unrelatedGrenade;
      final oldTime = DateTime(2026, 1, 1);

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_rename_group_');
        isar = await _openTestIsar(tempDir, 'rename_group_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
        });
        groupA = ImpactGroup(
          name: 'A门烟',
          type: GrenadeType.smoke,
          impactXRatio: 0.35,
          impactYRatio: 0.45,
          layerId: layer.id,
          created: oldTime,
          updated: oldTime,
        );
        groupB = ImpactGroup(
          name: 'VIP烟',
          type: GrenadeType.smoke,
          impactXRatio: 0.355,
          impactYRatio: 0.455,
          layerId: layer.id,
          created: oldTime,
          updated: oldTime,
        );
        farSameNameGroup = ImpactGroup(
          name: '远点烟',
          type: GrenadeType.smoke,
          impactXRatio: 0.80,
          impactYRatio: 0.80,
          layerId: layer.id,
          created: oldTime,
          updated: oldTime,
        );
        samePointFlashGroup = ImpactGroup(
          name: '同点不同类',
          type: GrenadeType.flash,
          impactXRatio: 0.35,
          impactYRatio: 0.45,
          layerId: layer.id,
          created: oldTime,
          updated: oldTime,
        );
        isar.writeTxnSync(() {
          isar.impactGroups.putAllSync([
            groupA,
            groupB,
            farSameNameGroup,
            samePointFlashGroup,
          ]);
        });
        linkedGrenade = Grenade(
          title: '关联A门烟',
          type: GrenadeType.smoke,
          xRatio: 0.1,
          yRatio: 0.1,
          created: oldTime,
          updated: oldTime,
          hasLocalEdits: false,
        )
          ..impactGroupId = groupA.id
          ..impactXRatio = 0.35
          ..impactYRatio = 0.45;
        unrelatedGrenade = Grenade(
          title: '其他组道具',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
          created: oldTime,
          updated: oldTime,
          hasLocalEdits: false,
        )
          ..impactGroupId = groupB.id
          ..impactXRatio = 0.355
          ..impactYRatio = 0.455;
        isar.writeTxnSync(() {
          isar.grenades.putAllSync([linkedGrenade, unrelatedGrenade]);
        });
      });

      var onSuccessCount = 0;

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showRenameImpactPointDialog(
                    context: ctx,
                    isar: isar,
                    group: groupA,
                    onSuccess: () => onSuccessCount++,
                  ),
                  child: const Text('重命名分组'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('重命名分组'));
        await tester.pumpAndSettle();
        expect(find.text('重命名分组'), findsNWidgets(2));

        // 拦截纯空白输入
        await tester.enterText(find.byType(TextField), '   ');
        await tester.tap(find.text('保存'));
        await tester.pump();
        expect(find.text('分组名称不能为空'), findsOneWidget);
        expect(onSuccessCount, 0);

        // 拦截同爆点同类型（距离 < 0.02）重名（不区分大小写与前后空白）
        await tester.enterText(find.byType(TextField), ' vip烟 ');
        await tester.tap(find.text('保存'));
        await _pumpUntil(
          tester,
          () => find.text('同一爆点下已存在同名分组').evaluate().isNotEmpty,
        );
        expect(find.text('同一爆点下已存在同名分组'), findsOneWidget);
        expect(onSuccessCount, 0);

        // 远距离同类型同名允许合法改名，并同步关联道具与写入旧语义键墓碑
        await tester.enterText(find.byType(TextField), '远点烟');
        await tester.tap(find.text('保存'));
        await _pumpUntil(tester, () => onSuccessCount == 1);
        await tester.pumpAndSettle();

        expect(find.text('保存'), findsNothing);
        expect(groupA.name, '远点烟');

        final savedGroup =
            await tester.runAsync(() => isar.impactGroups.get(groupA.id));
        expect(savedGroup?.name, '远点烟');
        expect(savedGroup!.updatedAt.isAfter(oldTime), isTrue);

        final savedLinked =
            await tester.runAsync(() => isar.grenades.get(linkedGrenade.id));
        final savedUnrelated =
            await tester.runAsync(() => isar.grenades.get(unrelatedGrenade.id));
        expect(savedLinked?.hasLocalEdits, isTrue);
        expect(savedLinked!.updatedAt.isAfter(oldTime), isTrue);
        expect(savedUnrelated?.hasLocalEdits, isFalse);
        expect(savedUnrelated?.updatedAt, oldTime);

        final tombstones = await tester.runAsync(
          () => LanSyncLocalStore().loadEntityTombstones(
            entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
          ),
        );
        final expectedKey = buildEntityTombstoneKey(
          entityType: LanSyncEntityTombstoneType.impactGroup,
          entityKey: buildImpactGroupTombstoneKey(
            mapName: 'Mirage',
            layerName: 'Default',
            type: GrenadeType.smoke,
            name: 'A门烟',
            impactXRatio: 0.35,
            impactYRatio: 0.45,
          ),
        );
        expect(tombstones!.keys, equals([expectedKey]));
        expect(tombstones[expectedKey]!.payload['name'], 'A门烟');
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('buildMapMarkerOverlayWidgets 在未分类筛选(-1)保留未归属与已删分组的投掷点、连线与烟火范围',
        (tester) async {
      final unassignedSmoke = Grenade(
        title: '未归属烟',
        type: GrenadeType.smoke,
        xRatio: 0.15,
        yRatio: 0.20,
      )
        ..id = 101
        ..impactXRatio = 0.55
        ..impactYRatio = 0.55
        ..impactGroupId = null
        ..impactAreaStrokes =
            '[{"points":[{"x":0.53,"y":0.53},{"x":0.57,"y":0.57}],"widthRatio":0.04}]';
      final orphanedGroupMolotov = Grenade(
        title: '已删分组火',
        type: GrenadeType.molotov,
        xRatio: 0.25,
        yRatio: 0.30,
      )
        ..id = 102
        ..impactXRatio = 0.56
        ..impactYRatio = 0.56
        ..impactGroupId = 999
        ..impactAreaStrokes =
            '[{"points":[{"x":0.54,"y":0.54},{"x":0.58,"y":0.58}],"widthRatio":0.04}]';
      final validGroupSmoke = Grenade(
        title: '有效分组烟',
        type: GrenadeType.smoke,
        xRatio: 0.35,
        yRatio: 0.40,
      )
        ..id = 103
        ..impactXRatio = 0.55
        ..impactYRatio = 0.55
        ..impactGroupId = 50
        ..impactAreaStrokes =
            '[{"points":[{"x":0.60,"y":0.60},{"x":0.64,"y":0.64}],"widthRatio":0.04}]';

      final grenades = [
        unassignedSmoke,
        orphanedGroupMolotov,
        validGroupSmoke,
      ];
      final selectedImpactCluster = GrenadeCluster(
        xRatio: 0.55,
        yRatio: 0.55,
        grenades: grenades,
      );

      late List<Widget> builtWithValidIds;
      late List<Widget> builtWithoutValidIds;
      final batchedTick = ValueNotifier<int>(0);
      addTearDown(batchedTick.dispose);

      List<Widget> buildForTest(BuildContext context, Set<int>? validIds) {
        return buildMapMarkerOverlayWidgets(
          context: context,
          list: grenades,
          constraints: const BoxConstraints(maxWidth: 600, maxHeight: 600),
          scale: 1.0,
          markerScale: 1.0,
          imageBounds: (width: 600, height: 600, offsetX: 0, offsetY: 0),
          visibleRatioRect: (left: 0, top: 0, right: 1, bottom: 1),
          pointCullMarginX: 0.1,
          pointCullMarginY: 0.1,
          lineCullMarginX: 0.1,
          lineCullMarginY: 0.1,
          isEditMode: false,
          isImpactMode: true,
          useLegacyMarkers: false,
          currentLayerId: 1,
          spawnPartition: (
            occupiedKeys: const <String>{},
            regularGrenades: grenades,
            spawnEntries: const [],
          ),
          selectedClusterForImpact: selectedImpactCluster,
          selectedImpactTypeFilter: null,
          selectedImpactGroupId: -1,
          validImpactGroupIds: validIds,
          draggingCluster: null,
          joystickCluster: null,
          draggingImpactCluster: null,
          joystickImpactCluster: null,
          isBatchedClusterLongPressDragActive: false,
          frozenThrowBatchClusters: null,
          frozenImpactBatchClusters: null,
          batchedDragVisualTick: batchedTick,
          grenadeTypePictures: const {},
          adaptiveClusterThreshold: 0.02,
          getThrowClusters: (items, {required threshold}) => const [],
          getImpactClusters: (items, {required threshold}) =>
              [selectedImpactCluster],
          buildImpactClusterWidget: (cluster, _) => const SizedBox.shrink(),
          buildThrowClusterWidget: (cluster, _) => const SizedBox.shrink(),
          setBatchState: ({
            required tapClusters,
            required paintClusters,
            required enableHitTest,
            required clustersAreImpact,
          }) {},
        );
      }

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) {
                  builtWithValidIds = buildForTest(ctx, {50});
                  builtWithoutValidIds = buildForTest(ctx, null);
                  return SizedBox(
                    width: 600,
                    height: 600,
                    child: Stack(children: builtWithValidIds),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final renderedAreaIds = builtWithValidIds
          .whereType<MapImpactAreaOverlay>()
          .map((w) => w.grenade.id)
          .toList();
      final renderedLineIds = builtWithValidIds
          .whereType<MapConnectionLine>()
          .map((w) => w.grenade.id)
          .toList();
      final renderedThrowIds = builtWithValidIds
          .whereType<MapThrowPointMarker>()
          .map((w) => w.grenade.id)
          .toList();

      expect(renderedAreaIds, equals([101, 102]));
      expect(renderedLineIds, equals([101, 102]));
      expect(renderedThrowIds, equals([101, 102]));
      expect(find.byType(MapImpactAreaOverlay), findsNWidgets(2));
      expect(find.byType(MapConnectionLine), findsNWidgets(2));
      expect(find.byType(MapThrowPointMarker), findsNWidgets(2));

      // 未传 validImpactGroupIds 时仅保留 impactGroupId == null 的纯未归属道具
      expect(
        builtWithoutValidIds
            .whereType<MapThrowPointMarker>()
            .map((w) => w.grenade.id)
            .toList(),
        equals([101]),
      );
      expect(tester.takeException(), isNull);
    });

    test('isSameCluster 在乱序或隐去首道具后凭任一相同非零 ID 判定相等，并兼容临时 id==0 回退', () {
      Grenade makeGrenade(int id, double x, double y) => Grenade(
            title: 'G$id',
            type: GrenadeType.smoke,
            xRatio: x,
            yRatio: y,
          )..id = id;

      final g10 = makeGrenade(10, 0.2, 0.2);
      final g20 = makeGrenade(20, 0.21, 0.21);
      final g30 = makeGrenade(30, 0.8, 0.8);

      final origin = GrenadeCluster(
        xRatio: 0.2,
        yRatio: 0.2,
        grenades: [g10, g20],
      );
      final reordered = GrenadeCluster(
        xRatio: 0.205,
        yRatio: 0.205,
        grenades: [makeGrenade(20, 0.21, 0.21), makeGrenade(10, 0.2, 0.2)],
      );
      final droppedFirst = GrenadeCluster(
        xRatio: 0.21,
        yRatio: 0.21,
        grenades: [makeGrenade(20, 0.21, 0.21)],
      );
      final disjoint = GrenadeCluster(
        xRatio: 0.2,
        yRatio: 0.2,
        grenades: [g30],
      );

      expect(isSameCluster(origin, reordered), isTrue);
      expect(isSameCluster(origin, droppedFirst), isTrue);
      expect(isSameCluster(origin, disjoint), isFalse);
      expect(isSameCluster(origin, null), isFalse);

      // 临时 id==0 或 autoIncrement 场景下按实例相等或极近坐标回退判定
      final tempSameRef = makeGrenade(0, 0.4, 0.4);
      final tempA = GrenadeCluster(
        xRatio: 0.4,
        yRatio: 0.4,
        grenades: [tempSameRef],
      );
      final tempB = GrenadeCluster(
        xRatio: 0.45,
        yRatio: 0.45,
        grenades: [tempSameRef],
      );
      final tempNearCoord = GrenadeCluster(
        xRatio: 0.4,
        yRatio: 0.4,
        grenades: [makeGrenade(Isar.autoIncrement, 0.4, 0.4)],
      );
      final tempFarCoord = GrenadeCluster(
        xRatio: 0.6,
        yRatio: 0.6,
        grenades: [makeGrenade(0, 0.6, 0.6)],
      );

      expect(isSameCluster(tempA, tempB), isTrue);
      expect(isSameCluster(tempA, tempNearCoord), isTrue);
      expect(isSameCluster(tempA, tempFarCoord), isFalse);
    });

    testWidgets('showAddImpactGroupDialog 拦截同类型忽略大小写重名、允许不同类型同名并防双击连退',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late MapLayer layer;
      late GrenadeCluster cluster;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_add_impact_group_');
        isar = await _openTestIsar(tempDir, 'add_impact_group_test');
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: 'A1烟',
          type: GrenadeType.smoke,
          xRatio: 0.1,
          yRatio: 0.1,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        final existingSmoke = ImpactGroup(
          name: 'A1 Smoke',
          type: GrenadeType.smoke,
          impactXRatio: 0.5,
          impactYRatio: 0.5,
          layerId: 0,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(g);
          g.layer.value = layer;
          g.layer.saveSync();
          existingSmoke.layerId = layer.id;
          isar.impactGroups.putSync(existingSmoke);
        });
        cluster = GrenadeCluster(xRatio: 0.5, yRatio: 0.5, grenades: [g]);
      });

      var onCreatedCount = 0;

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (rootCtx) => ElevatedButton(
                  onPressed: () {
                    Navigator.of(rootCtx).push(
                      MaterialPageRoute<void>(
                        builder: (subCtx) => Scaffold(
                          appBar: AppBar(title: const Text('子页面保留标识')),
                          body: ElevatedButton(
                            onPressed: () => showAddImpactGroupDialog(
                              context: subCtx,
                              isar: isar,
                              cluster: cluster,
                              layerId: layer.id,
                              setPanelState: (_) {},
                              onCreated: () => onCreatedCount++,
                            ),
                            child: const Text('打开创建弹窗'),
                          ),
                        ),
                      ),
                    );
                  },
                  child: const Text('进入子页'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('进入子页'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开创建弹窗'));
        await tester.pumpAndSettle();

        // 同类型忽略大小写与前后空白拦截重名
        await tester.enterText(find.byType(TextField), '  a1 smoke  ');
        await tester.tap(find.text('创建'));
        await _pumpUntil(
          tester,
          () => find.text('该爆点下分组名称已存在').evaluate().isNotEmpty,
        );
        expect(find.text('该爆点下分组名称已存在'), findsOneWidget);
        expect(onCreatedCount, 0);

        // 切换为闪光类型后允许同名，且快速连续双击创建只落库 1 条且不连退子页面
        await tester.tap(find.text('闪光'));
        await tester.pump();
        expect(find.text('该爆点下分组名称已存在'), findsNothing);

        final createButton = find.text('创建');
        await tester.tap(createButton);
        await tester.tap(createButton);
        await _pumpUntil(tester, () => onCreatedCount == 1);
        await tester.pumpAndSettle();

        expect(onCreatedCount, 1);
        expect(find.text('子页面保留标识'), findsOneWidget);
        final allGroups = await tester.runAsync(
          () => isar.impactGroups.where().findAll(),
        );
        expect(allGroups, hasLength(2));
        expect(
          allGroups!
              .where((g) => g.type == GrenadeType.flash && g.name == 'a1 smoke')
              .length,
          1,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    test(
        '删除无关联道具的标签后 grenadeTagRevisionProvider 递增且 tagMatchedGrenadeIdsProvider 重算',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_tag_revision_prune_');
      final isar = await _openTestIsar(tempDir, 'tag_revision_prune');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final g1 = Grenade(
        title: '保留标签道具',
        type: GrenadeType.smoke,
        xRatio: 0.3,
        yRatio: 0.3,
      );
      final tagKeep = Tag(
        tagUuid: 'rev-keep',
        name: '保留标签',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.purpose,
        mapId: 1,
      );
      final tagEmpty = Tag(
        tagUuid: 'rev-empty',
        name: '无道具标签',
        colorValue: 0xFFFF9800,
        dimension: TagDimension.custom,
        mapId: 1,
      );
      await isar.writeTxn(() async {
        await isar.grenades.put(g1);
        await isar.tags.putAll([tagKeep, tagEmpty]);
        await isar.grenadeTags
            .put(GrenadeTag(grenadeId: g1.id, tagId: tagKeep.id));
      });

      final container = ProviderContainer(
        overrides: [isarProvider.overrideWithValue(isar)],
      );
      addTearDown(container.dispose);

      final revisions = <int>[];
      final revSub = container.listen<AsyncValue<int>>(
        grenadeTagRevisionProvider,
        (_, next) {
          final val = next.value;
          if (val != null) revisions.add(val);
        },
        fireImmediately: true,
      );
      addTearDown(revSub.close);
      final matchSub =
          container.listen(tagMatchedGrenadeIdsProvider, (_, __) {});
      addTearDown(matchSub.close);

      // 先仅选中关联道具已清空的标签 tagEmpty，匹配集合为空集
      container.read(selectedTagIdsProvider.notifier).state = {tagEmpty.id};
      final beforeDelete =
          await container.read(tagMatchedGrenadeIdsProvider.future);
      expect(beforeDelete, isEmpty);
      final initialMaxRevision = revisions.isEmpty ? 0 : revisions.last;

      // 删除已清空关联道具的标签后应触发修订版本号变化，且全部选中均已失效时回退为 null
      await TagService(isar).deleteTag(tagEmpty.id);
      Set<int>? afterDeleteEmptyOnly = const {-1};
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final state = container.read(tagMatchedGrenadeIdsProvider);
        if (revisions.any((r) => r > initialMaxRevision) &&
            state is AsyncData<Set<int>?> &&
            state.value == null) {
          afterDeleteEmptyOnly = state.value;
          break;
        }
      }
      expect(revisions.any((r) => r > initialMaxRevision), isTrue);
      expect(afterDeleteEmptyOnly, isNull);

      // 混合选中存在标签与已删标签时重算结果仅包含存活标签命中的道具
      container.read(selectedTagIdsProvider.notifier).state = {
        tagKeep.id,
        tagEmpty.id,
      };
      final mixedResult =
          await container.read(tagMatchedGrenadeIdsProvider.future);
      expect(mixedResult, equals({g1.id}));
    });
  });

  group('第六轮爆点模式创建、区域同步、批删与防误触回归', () {
    test(
        'translateImpactAreaStrokes 平移与 clamp，detachAndDeleteEmptyImpactGroupInTxn 删空分组写墓碑',
        () async {
      // 1) translateImpactAreaStrokes 对多边形点与中心点平移并 clamp 至 [0, 1]，零位移原样返回
      final sampleJson = AreaDrawCodec.encodeStrokes([
        DrawStroke(
          points: const [Offset(0.1, 0.2), Offset(0.9, 0.85)],
          widthRatio: 0.05,
          isEraser: false,
          isShape: true,
          shapeType: 1,
          center: const Offset(0.85, 0.15),
        ),
      ]);
      expect(translateImpactAreaStrokes(null, 0.1, 0.1), isNull);
      expect(translateImpactAreaStrokes(sampleJson, 0, 0), sampleJson);
      final shiftedJson = translateImpactAreaStrokes(sampleJson, 0.25, -0.3)!;
      final decoded = AreaDrawCodec.decodeStrokes(shiftedJson);
      expect(decoded, hasLength(1));
      expect(decoded.first.points[0].dx, closeTo(0.35, 1e-6));
      expect(decoded.first.points[0].dy, closeTo(0.0, 1e-6));
      expect(decoded.first.points[1].dx, closeTo(1.0, 1e-6));
      expect(decoded.first.points[1].dy, closeTo(0.55, 1e-6));
      expect(decoded.first.center!.dx, closeTo(1.0, 1e-6));
      expect(decoded.first.center!.dy, closeTo(0.0, 1e-6));

      // 2) detachAndDeleteEmptyImpactGroupInTxn：原处仍有同位置爆点时不删；原处无任何爆点时删空分组并写墓碑
      SharedPreferences.setMockInitialValues({});
      final tempDir =
          await Directory.systemTemp.createTemp('gh_detach_empty_group_');
      final isar = await _openTestIsar(
        tempDir,
        'detach_empty_group_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      late ImpactGroup groupKeep;
      late ImpactGroup groupDelete;
      late Grenade gKeepStay;
      late Grenade gMovedAway;

      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();

        groupKeep = ImpactGroup(
          name: '保留分组',
          type: GrenadeType.smoke,
          impactXRatio: 0.3,
          impactYRatio: 0.3,
          layerId: layer.id,
        );
        groupDelete = ImpactGroup(
          name: '孤立空分组',
          type: GrenadeType.smoke,
          impactXRatio: 0.7,
          impactYRatio: 0.7,
          layerId: layer.id,
        );
        await isar.impactGroups.putAll([groupKeep, groupDelete]);

        // gKeepStay 脱组后仍留在 (0.3, 0.3) 原处未组，阻断删除 groupKeep
        gKeepStay = Grenade(
          title: '原处保留烟',
          type: GrenadeType.smoke,
          xRatio: 0.1,
          yRatio: 0.1,
        )
          ..impactXRatio = 0.305
          ..impactYRatio = 0.305;
        // gMovedAway 已移走且无其他点位留在 (0.7, 0.7)，应删掉 groupDelete 并返回墓碑快照
        gMovedAway = Grenade(
          title: '移走孤立烟',
          type: GrenadeType.smoke,
          xRatio: 0.1,
          yRatio: 0.2,
        )
          ..impactXRatio = 0.9
          ..impactYRatio = 0.9;
        await isar.grenades.putAll([gKeepStay, gMovedAway]);
        for (final g in [gKeepStay, gMovedAway]) {
          g.layer.value = layer;
          await g.layer.save();
        }
      });

      DeletedImpactGroupSnapshot? snapKeep;
      DeletedImpactGroupSnapshot? snapDelete;
      await isar.writeTxn(() async {
        snapKeep =
            await detachAndDeleteEmptyImpactGroupInTxn(isar, groupKeep.id);
        snapDelete =
            await detachAndDeleteEmptyImpactGroupInTxn(isar, groupDelete.id);
      });
      expect(snapKeep, isNull);
      expect(await isar.impactGroups.get(groupKeep.id), isNotNull);
      expect(snapDelete, isNotNull);
      expect(snapDelete!.name, '孤立空分组');
      expect(await isar.impactGroups.get(groupDelete.id), isNull);

      await recordDeletedImpactGroupTombstone(snapDelete!);
      final tombstones = await LanSyncLocalStore().loadEntityTombstones();
      expect(
        tombstones.values.any(
          (e) =>
              e.entityType == LanSyncEntityTombstoneType.impactGroup &&
              e.payload['name'] == '孤立空分组',
        ),
        isTrue,
      );
    });

    testWidgets('爆点模式新建写入爆点坐标与 pickThrowPoint，分组内新建继承 impactGroupId 与类型',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup moloGroup;
      late Grenade g1;
      late Grenade g2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_impact_create_');
        isar = await _openTestIsar(tempDir, 'impact_create_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          moloGroup = ImpactGroup(
            name: 'A包火分组',
            type: GrenadeType.molotov,
            impactXRatio: 0.60,
            impactYRatio: 0.50,
            layerId: layer.id,
          );
          isar.impactGroups.putSync(moloGroup);
          g1 = Grenade(
            title: '原有火1',
            type: GrenadeType.molotov,
            team: TeamType.t,
            xRatio: 0.15,
            yRatio: 0.20,
          )
            ..impactXRatio = 0.60
            ..impactYRatio = 0.50
            ..impactGroupId = moloGroup.id;
          g2 = Grenade(
            title: '未归组烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.18,
            yRatio: 0.25,
          )
            ..impactXRatio = 0.60
            ..impactYRatio = 0.50;
          isar.grenades.putAllSync([g1, g2]);
          for (final g in [g1, g2]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 1) 空白点击创建道具应同时写 impactXRatio/impactYRatio 并打开拾取投掷点详情页
        await _tapMapAtRatio(tester, 0.35, 0.45);
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
              find.byTooltip('保存标题').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));
        final createdDirect = isar.grenades
            .where()
            .findAllSync()
            .where((g) => g.id != g1.id && g.id != g2.id)
            .single;
        expect(createdDirect.impactXRatio, closeTo(0.35, 0.03));
        expect(createdDirect.impactYRatio, closeTo(0.45, 0.03));
        final directDetail = tester.widget<GrenadeDetailScreen>(
          find.byType(GrenadeDetailScreen),
        );
        expect(directDetail.pickThrowPoint, isTrue);

        await tester.pageBack();
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isEmpty &&
              find.byType(MapScreen).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));

        // 2) 进入分组子视图内点「添加道具」应继承 impactGroupId 与分组类型(molotov)
        await _tapMapAndOpenPanel(
          tester,
          0.60,
          0.50,
          () => find.text('A包火分组').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('A包火分组'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.byTooltip('添加道具').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('添加道具'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
              find.byTooltip('保存标题').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));

        final createdInGroup = isar.grenades
            .where()
            .findAllSync()
            .where((g) =>
                g.id != g1.id && g.id != g2.id && g.id != createdDirect.id)
            .single;
        expect(createdInGroup.impactGroupId, moloGroup.id);
        expect(createdInGroup.type, GrenadeType.molotov);
        expect(createdInGroup.impactXRatio, closeTo(0.60, 1e-6));
        expect(createdInGroup.impactYRatio, closeTo(0.50, 1e-6));
        final groupDetail = tester.widget<GrenadeDetailScreen>(
          find.byType(GrenadeDetailScreen),
        );
        expect(groupDetail.pickThrowPoint, isTrue);
        await tester.pageBack();
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isEmpty &&
              find.byType(MapScreen).evaluate().isNotEmpty,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('删空分组子视图清类型筛选、删光聚簇超阈值关闭面板及空分组画笔提示',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup smokeGroup;
      late ImpactGroup moloGroup;
      late ImpactGroup emptySmokeGroup;
      late Grenade gSmoke;
      late Grenade gMolo;
      late Grenade gFar;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_empty_subview_');
        isar = await _openTestIsar(tempDir, 'empty_subview_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          smokeGroup = ImpactGroup(
            name: '烟分组',
            type: GrenadeType.smoke,
            impactXRatio: 0.65,
            impactYRatio: 0.50,
            layerId: layer.id,
          );
          moloGroup = ImpactGroup(
            name: '火分组',
            type: GrenadeType.molotov,
            impactXRatio: 0.65,
            impactYRatio: 0.50,
            layerId: layer.id,
          );
          emptySmokeGroup = ImpactGroup(
            name: '空画笔烟分组',
            type: GrenadeType.smoke,
            impactXRatio: 0.65,
            impactYRatio: 0.50,
            layerId: layer.id,
          );
          isar.impactGroups
              .putAllSync([smokeGroup, moloGroup, emptySmokeGroup]);
          gSmoke = Grenade(
            title: '待删组烟',
            type: GrenadeType.smoke,
            xRatio: 0.20,
            yRatio: 0.20,
          )
            ..impactXRatio = 0.65
            ..impactYRatio = 0.50
            ..impactGroupId = smokeGroup.id;
          gMolo = Grenade(
            title: '留守异类火',
            type: GrenadeType.molotov,
            xRatio: 0.20,
            yRatio: 0.40,
          )
            ..impactXRatio = 0.65
            ..impactYRatio = 0.50
            ..impactGroupId = moloGroup.id;
          gFar = Grenade(
            title: '远处点位',
            type: GrenadeType.smoke,
            xRatio: 0.15,
            yRatio: 0.80,
          )
            ..impactXRatio = 0.15
            ..impactYRatio = 0.15;
          isar.grenades.putAllSync([gSmoke, gMolo, gFar]);
          for (final g in [gSmoke, gMolo, gFar]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 1) 点击空分组画笔按钮弹出友好提示而不跳转 AreaDrawScreen
        await _tapMapAndOpenPanel(
          tester,
          0.65,
          0.50,
          () => find.text('烟分组').evaluate().isNotEmpty,
        );
        final panelScrollable = find.descendant(
          of: find.byType(MapClusterListPanel),
          matching: find.byType(Scrollable),
        );
        await tester.scrollUntilVisible(
          find.text('空画笔烟分组'),
          80,
          scrollable: panelScrollable,
        );
        await tester.pump();
        final emptyGroupTile = find.ancestor(
          of: find.text('空画笔烟分组'),
          matching: find.byType(ListTile),
        );
        await tester.tap(
          find.descendant(
            of: emptyGroupTile,
            matching: find.byTooltip('绘制分组爆点范围'),
          ),
        );
        await tester.pump();
        expect(find.text('该分组暂无道具，请先往分组分配道具后再绘制爆点区域'), findsOneWidget);
        expect(find.byType(AreaDrawScreen), findsNothing);
        await _dismissShortSnackBar(tester);

        // 2) 进入烟分组子视图后批量删除「待删组烟」，清类型与分组筛选后仍留在同爆点且可见「留守异类火」
        await tester.scrollUntilVisible(
          find.text('烟分组'),
          -80,
          scrollable: panelScrollable,
        );
        await tester.pump();
        await tester.tap(find.text('烟分组'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.byTooltip('批量删除').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        await tester.tap(find.byType(Checkbox).first);
        await tester.pump();
        await tester.tap(find.text('删除(1)'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await _pumpUntil(
          tester,
          () =>
              isar.grenades.getSync(gSmoke.id) == null &&
              find.text('火分组').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(MapClusterListPanel), findsOneWidget);
        expect(find.text('火分组'), findsOneWidget);

        await tester.tap(find.text('火分组'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.text('留守异类火').evaluate().isNotEmpty &&
              find.byTooltip('批量删除').evaluate().isNotEmpty,
        );
        expect(find.text('留守异类火'), findsOneWidget);
        expect(find.byTooltip('批量删除'), findsOneWidget);

        // 3) 继续删空最后一个「留守异类火」后，远处点位超出 maxDistance，自动关闭聚合面板
        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        await tester.tap(find.byType(Checkbox).first);
        await tester.pump();
        await tester.tap(find.text('删除(1)'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await _pumpUntil(
          tester,
          () => isar.grenades.getSync(gMolo.id) == null,
        );
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.byType(MapClusterListPanel).evaluate().isEmpty) break;
        }
        expect(find.byType(MapClusterListPanel), findsNothing);
        expect(find.text('远处点位'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets(
        'MapImpactClusterMarker 单道具对齐 GrenadeTypeIcon，MapScreen 长按取消清理拖拽锁',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // 1) 单道具爆点 useLegacyMarkers 尺寸对齐，多道具爆点渲染 Icons.close
      final singleCluster = GrenadeCluster(
        xRatio: 0.5,
        yRatio: 0.5,
        grenades: [_makeGrenade(id: 1, xRatio: 0.1, yRatio: 0.1)],
      );
      final multiCluster = GrenadeCluster(
        xRatio: 0.6,
        yRatio: 0.6,
        grenades: [
          _makeGrenade(id: 2, xRatio: 0.1, yRatio: 0.1),
          _makeGrenade(id: 3, xRatio: 0.2, yRatio: 0.2),
        ],
      );
      final bounds = computeMapImageBounds(500, 500);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                MapImpactClusterMarker(
                  cluster: singleCluster,
                  markerScale: 1.0,
                  imageBounds: bounds,
                  denseStyle: false,
                  useLegacyMarkers: true,
                  isSelected: false,
                  isDragging: false,
                  isJoystickMoving: false,
                  onTap: () {},
                ),
                MapImpactClusterMarker(
                  cluster: singleCluster,
                  markerScale: 1.0,
                  imageBounds: bounds,
                  denseStyle: false,
                  useLegacyMarkers: false,
                  isSelected: false,
                  isDragging: false,
                  isJoystickMoving: false,
                  onTap: () {},
                ),
                MapImpactClusterMarker(
                  cluster: multiCluster,
                  markerScale: 1.0,
                  imageBounds: bounds,
                  denseStyle: false,
                  isSelected: false,
                  isDragging: false,
                  isJoystickMoving: false,
                  onTap: () {},
                ),
              ],
            ),
          ),
        ),
      );
      final typeIcons = tester
          .widgetList<GrenadeTypeIcon>(find.byType(GrenadeTypeIcon))
          .toList();
      expect(typeIcons, hasLength(2));
      expect(typeIcons[0].size, 11);
      expect(typeIcons[1].size, 12.5);
      expect(find.byIcon(Icons.close), findsOneWidget);

      // 2) MapScreen 长按触发拖拽锁后 pointer cancel 清理状态，后续点击点位仍能打开面板
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late Grenade smoke;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_drag_cancel_lock_');
        isar = await _openTestIsar(tempDir, 'drag_cancel_lock_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        smoke = Grenade(
          title: '取消拖拽烟',
          type: GrenadeType.smoke,
          xRatio: 0.45,
          yRatio: 0.45,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(smoke);
          smoke.layer.value = layer;
          smoke.layer.saveSync();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        final gesture =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.45, 0.45));
        await tester.pump(const Duration(milliseconds: 650));
        await gesture.moveTo(_ratioToMapGlobal(tester, 0.55, 0.55));
        await tester.pump();
        await gesture.cancel();
        await tester.pump();

        // 拖拽取消后原坐标应保持不变且点击可打开点位面板
        expect(isar.grenades.getSync(smoke.id)!.xRatio, closeTo(0.45, 1e-6));
        await _tapMapAndOpenPanel(
          tester,
          0.45,
          0.45,
          () => find.text('取消拖拽烟').evaluate().isNotEmpty,
        );
        expect(find.text('取消拖拽烟'), findsOneWidget);
        await tester.tap(find.byIcon(Icons.close).last);
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 25; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('GrenadeSelectDeleteScreen 非切图刷新保留有效勾选且进度弹窗使用 PopScope',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap mapA;
      late GameMap mapB;
      late Grenade gA;
      late Grenade gB;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_sel_delete_keep_');
        isar = await _openTestIsar(tempDir, 'sel_delete_keep_test');
        mapA = GameMap(name: 'Mirage', backgroundPath: '');
        mapB = GameMap(name: 'Dust2', backgroundPath: '');
        final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gA = Grenade(
          title: '保留勾选A',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        gB = Grenade(
          title: '失效勾选B',
          type: GrenadeType.flash,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putAllSync([mapA, mapB]);
          isar.mapLayers.putAllSync([layerA, layerB]);
          layerA.map.value = mapA;
          layerB.map.value = mapB;
          layerA.map.saveSync();
          layerB.map.saveSync();
          mapA.layers.add(layerA);
          mapB.layers.add(layerB);
          mapA.layers.saveSync();
          mapB.layers.saveSync();
          isar.grenades.putAllSync([gA, gB]);
          gA.layer.value = layerA;
          gB.layer.value = layerA;
          gA.layer.saveSync();
          gB.layer.saveSync();
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: const GrenadeSelectDeleteScreen(),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('Mirage').evaluate().isNotEmpty,
        );

        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Mirage').last);
        await _pumpUntil(
          tester,
          () => find.text('保留勾选A').evaluate().isNotEmpty,
        );

        await tester.tap(find.text('全选'));
        await tester.pump();
        expect(find.text('删除选中 (2)'), findsOneWidget);

        // 从预览返回时同步删掉库内 gB，非切图重载应保留 gA 有效勾选并剔除失效 gB
        await tester.tap(find.byTooltip('预览').first);
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));
        isar.writeTxnSync(() => isar.grenades.deleteSync(gB.id));
        await tester.pageBack();
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isEmpty &&
              find.text('删除选中 (1)').evaluate().isNotEmpty,
        );
        expect(find.text('删除选中 (1)'), findsOneWidget);

        // 切图到 Dust2 清空勾选，切回 Mirage 重选后确认删除弹出 PopScope(canPop: false) 进度框
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Dust2').last);
        await _pumpUntil(
          tester,
          () => find.text('该地图暂无道具').evaluate().isNotEmpty,
        );
        expect(find.textContaining('删除选中'), findsNothing);

        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Mirage').last);
        await _pumpUntil(
          tester,
          () => find.text('保留勾选A').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('保留勾选A'));
        await tester.pump();
        await tester.tap(find.text('删除选中 (1)'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await tester.pump();
        final popScopeFinder = find.ancestor(
          of: find.text('正在删除...'),
          matching: find.byType(PopScope),
        );
        if (popScopeFinder.evaluate().isNotEmpty) {
          expect(tester.widget<PopScope>(popScopeFinder).canPop, isFalse);
        }
        await _pumpUntil(
          tester,
          () =>
              isar.grenades.getSync(gA.id) == null &&
              find.text('正在删除...').evaluate().isEmpty,
        );
        expect(isar.grenades.getSync(gA.id), isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets(
        '爆点模式出生点创建写投掷点且 pickThrowPoint 为 false，overlay 跳过零长重合假投掷点，MapScreen 按 sortOrder 排层',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layerHigh;
      late MapLayer layerLow;
      late MapLayer layerMid;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_spawn_sort_');
        isar = await _openTestIsar(tempDir, 'spawn_sort_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        // 故意按 sortOrder 乱序写入 3 个楼层，验证按 sortOrder 升序排列与默认选中第 2 层
        layerHigh = MapLayer(name: '高层', assetPath: '', sortOrder: 30);
        layerLow = MapLayer(name: '底层', assetPath: '', sortOrder: 10);
        layerMid = MapLayer(name: '中层', assetPath: '', sortOrder: 20);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putAllSync([layerHigh, layerLow, layerMid]);
          map.layers.addAll([layerHigh, layerLow, layerMid]);
          map.layers.saveSync();
          for (final entry in [
            (layer: layerLow, title: '底层标烟', x: 0.25, y: 0.25),
            (layer: layerMid, title: '中层标烟', x: 0.45, y: 0.45),
            (layer: layerHigh, title: '高层标烟', x: 0.65, y: 0.65),
          ]) {
            final g = Grenade(
              title: entry.title,
              type: GrenadeType.smoke,
              xRatio: entry.x,
              yRatio: entry.y,
            );
            isar.grenades.putSync(g);
            g.layer.value = entry.layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        // 1) buildMapMarkerOverlayWidgets 对零长重合假投掷点不渲染 MapThrowPointMarker 与 MapSelectedThrowPointMarker
        final zeroPairGrenade = Grenade(
          title: '零长重合',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        )
          ..id = 777
          ..impactXRatio = 0.4
          ..impactYRatio = 0.4;
        final zeroCluster = GrenadeCluster(
          xRatio: 0.4,
          yRatio: 0.4,
          grenades: [zeroPairGrenade],
        );
        final batchedTick = ValueNotifier<int>(0);
        addTearDown(batchedTick.dispose);
        late List<Widget> builtOverlayWidgets;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: Scaffold(
                body: Builder(
                  builder: (ctx) {
                    builtOverlayWidgets = buildMapMarkerOverlayWidgets(
                      context: ctx,
                      list: [zeroPairGrenade],
                      constraints:
                          const BoxConstraints(maxWidth: 600, maxHeight: 600),
                      scale: 1.0,
                      markerScale: 1.0,
                      imageBounds: (
                        width: 600,
                        height: 600,
                        offsetX: 0,
                        offsetY: 0
                      ),
                      visibleRatioRect: (left: 0, top: 0, right: 1, bottom: 1),
                      pointCullMarginX: 0.1,
                      pointCullMarginY: 0.1,
                      lineCullMarginX: 0.1,
                      lineCullMarginY: 0.1,
                      isEditMode: false,
                      isImpactMode: true,
                      useLegacyMarkers: false,
                      currentLayerId: 1,
                      spawnPartition: (
                        occupiedKeys: const <String>{},
                        regularGrenades: [zeroPairGrenade],
                        spawnEntries: const [],
                      ),
                      selectedClusterForImpact: zeroCluster,
                      selectedImpactTypeFilter: null,
                      selectedImpactGroupId: null,
                      validImpactGroupIds: const <int>{},
                      draggingCluster: null,
                      joystickCluster: null,
                      draggingImpactCluster: null,
                      joystickImpactCluster: null,
                      isBatchedClusterLongPressDragActive: false,
                      frozenThrowBatchClusters: null,
                      frozenImpactBatchClusters: null,
                      batchedDragVisualTick: batchedTick,
                      grenadeTypePictures: const {},
                      adaptiveClusterThreshold: 0.02,
                      getThrowClusters: (items, {required threshold}) =>
                          const [],
                      getImpactClusters: (items, {required threshold}) =>
                          [zeroCluster],
                      buildImpactClusterWidget: (_, __) =>
                          const SizedBox.shrink(),
                      buildThrowClusterWidget: (_, __) =>
                          const SizedBox.shrink(),
                      setBatchState: ({
                        required tapClusters,
                        required paintClusters,
                        required enableHitTest,
                        required clustersAreImpact,
                      }) {},
                    );
                    return const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        );
        expect(
          builtOverlayWidgets.whereType<MapThrowPointMarker>(),
          isEmpty,
        );
        expect(
          builtOverlayWidgets.whereType<MapSelectedThrowPointMarker>(),
          isEmpty,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        // 2) MapScreen 按 sortOrder 升序加载楼层，及爆点模式出生点创建走投掷点且 pickThrowPoint=false
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);
        expect(find.text('F2'), findsOneWidget);

        // 切至 F1（layerLow sortOrder=10）等待层数据就绪后确认点击对应「底层标烟」，验证顺序正确
        await tester.tap(find.byTooltip('下一层'));
        await tester.pump();
        expect(find.text('F1'), findsOneWidget);
        await _waitForMapReady(tester, isar: isar);
        await _tapMapAndOpenPanel(
          tester,
          0.25,
          0.25,
          () => find.text('底层标烟').evaluate().isNotEmpty,
        );
        expect(find.text('底层标烟'), findsOneWidget);
        await tester.tap(
          find.descendant(
            of: find.byType(MapClusterListPanel),
            matching: find.byIcon(Icons.close),
          ),
        );
        await tester.pump();

        // 切至 F3（layerHigh sortOrder=30）再回 F1
        await tester.tap(find.byTooltip('上一层'));
        await tester.pump();
        await tester.tap(find.byTooltip('上一层'));
        await tester.pump();
        expect(find.text('F3'), findsOneWidget);

        // 进入编辑模式+爆点模式后打开出生点侧栏创建道具，验证落为投掷点而非爆点
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('显示出生点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('出生点').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('1').first);
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('在此位置创建道具').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 400));
        await tester.ensureVisible(find.text('在此位置创建道具'));
        await tester.tap(find.text('在此位置创建道具'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty,
        );

        expect(find.text('爆点位置'), findsOneWidget);
        expect(find.text('设置爆点'), findsOneWidget);
        expect(find.text('设置投掷点'), findsNothing);
        final createdFromSpawn =
            isar.grenades.filter().titleEqualTo('新道具').findFirstSync()!;
        expect(createdFromSpawn.impactXRatio, isNull);
        expect(createdFromSpawn.impactYRatio, isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('整簇移动携带无留守空分组与目标同名既有分组合并写旧墓碑，浏览唯一分组隐藏返回箭头并支持删组退回',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup movingEmptyGroup;
      late ImpactGroup targetSameNameGroup;
      late ImpactGroup soloOnlyGroup;
      late Grenade movedSmoke;
      late Grenade stationaryTargetFlash;
      late Grenade soloGrenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_move_merge_');
        isar = await _openTestIsar(tempDir, 'move_merge_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();

          movingEmptyGroup = ImpactGroup(
            name: 'A包烟',
            type: GrenadeType.smoke,
            impactXRatio: 0.30,
            impactYRatio: 0.30,
            layerId: layer.id,
          );
          targetSameNameGroup = ImpactGroup(
            name: 'a包烟',
            type: GrenadeType.smoke,
            impactXRatio: 0.70,
            impactYRatio: 0.70,
            layerId: layer.id,
          );
          soloOnlyGroup = ImpactGroup(
            name: '唯一分组',
            type: GrenadeType.smoke,
            impactXRatio: 0.50,
            impactYRatio: 0.25,
            layerId: layer.id,
          );
          isar.impactGroups.putAllSync(
            [movingEmptyGroup, targetSameNameGroup, soloOnlyGroup],
          );

          // movedSmoke 置空分组以模拟同爆点无留守关联的空分组整簇携带合并
          movedSmoke = Grenade(
            title: '移动烟1',
            type: GrenadeType.smoke,
            xRatio: 0.12,
            yRatio: 0.12,
          )
            ..impactXRatio = 0.30
            ..impactYRatio = 0.30;
          stationaryTargetFlash = Grenade(
            title: '目标点闪光',
            type: GrenadeType.flash,
            xRatio: 0.85,
            yRatio: 0.85,
          )
            ..impactXRatio = 0.70
            ..impactYRatio = 0.70;
          soloGrenade = Grenade(
            title: '唯一组内烟',
            type: GrenadeType.smoke,
            xRatio: 0.20,
            yRatio: 0.20,
          )
            ..impactXRatio = 0.50
            ..impactYRatio = 0.25
            ..impactGroupId = soloOnlyGroup.id;
          isar.grenades
              .putAllSync([movedSmoke, stationaryTargetFlash, soloGrenade]);
          for (final g in [movedSmoke, stationaryTargetFlash, soloGrenade]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        // 1) 独立验证 MapClusterListPanelContent 浏览模式下筛空或所属分组消失自动回调退出子视图
        final soloCluster = GrenadeCluster(
          xRatio: 0.50,
          yRatio: 0.25,
          grenades: [soloGrenade],
        );
        int? activeGroupId = soloOnlyGroup.id;
        int? activeTypeFilter = GrenadeType.smoke;
        var currentGrenades = [soloGrenade];
        late StateSetter rebuildPanel;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildPanel = setState;
                    return MapClusterListPanelContent(
                      cluster: soloCluster,
                      grenades: currentGrenades,
                      layerId: layer.id,
                      isEditMode: false,
                      isImpactMode: true,
                      useLegacyMarkers: false,
                      selectedImpactTypeFilter: activeTypeFilter,
                      selectedImpactGroupId: activeGroupId,
                      onSelectImpactFilter: (gid, tFilter) {
                        setState(() {
                          activeGroupId = gid;
                          activeTypeFilter = tFilter;
                        });
                      },
                      onTapGrenade: (_) {},
                      onStartMoveSingleGrenade: (_) {},
                      onStartMoveSingleGrenadeImpact: (_) {},
                      onClearWallbangLine: (_, __) async {},
                      onOpenImpactAreaDrawing: (_) async {},
                      onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                      onParentRefresh: () {},
                      onDeleteGrenadesInBatch: (_) async {},
                      onStartMoveCluster: () {},
                      onStartMoveImpactCluster: () {},
                      onCreateGrenadeAtCluster: () {},
                      onClosePanel: () {},
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('唯一分组 (1)').evaluate().isNotEmpty,
        );
        expect(find.byIcon(Icons.arrow_back), findsNothing);

        // 筛选变空（模拟仅剩火属性道具时选中烟分组子视图）触发自动退回分类视图
        rebuildPanel(() {
          currentGrenades = [stationaryTargetFlash];
        });
        await tester.pump();
        await _pumpUntil(tester, () => activeGroupId == null);
        expect(activeGroupId, isNull);
        expect(activeTypeFilter, isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        // 2) MapScreen 浏览态唯一分组不显示返回箭头，以及编辑态整簇携带空分组合并同名既有分组
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.50,
          0.25,
          () => find.text('唯一组内烟').evaluate().isNotEmpty,
        );
        await _pumpUntil(
          tester,
          () => find.text('唯一分组 (1)').evaluate().isNotEmpty,
        );
        expect(find.text('唯一分组 (1)'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(MapClusterListPanel),
            matching: find.byIcon(Icons.arrow_back),
          ),
          findsNothing,
        );
        await tester.tap(
          find.descendant(
            of: find.byType(MapClusterListPanel),
            matching: find.byIcon(Icons.close),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // 切编辑态将 0.30,0.30 的 movedSmoke 整个爆点簇移动到目标同名既有分组 0.70,0.70
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.30,
          0.30,
          () =>
              find.text('移动烟1').evaluate().isNotEmpty &&
              find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.70, 0.70);
        await _pumpUntil(
          tester,
          () => isar.impactGroups.getSync(movingEmptyGroup.id) == null,
        );

        expect(isar.impactGroups.getSync(targetSameNameGroup.id), isNotNull);
        final oldTombstoneKey = buildImpactGroupTombstoneKey(
          mapName: 'Mirage',
          layerName: 'Default',
          type: GrenadeType.smoke,
          name: 'A包烟',
          impactXRatio: 0.30,
          impactYRatio: 0.30,
        );
        final tombstones = await LanSyncLocalStore().loadEntityTombstones(
          entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
        );
        expect(
          tombstones.values.any((e) => e.entityKey == oldTombstoneKey),
          isTrue,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });
  });

  group('第八轮爆点平移防固化、单道具分类页与批删防重入回归', () {
    testWidgets('爆点模式下未设投掷点道具执行整簇移动爆点与单道具移动爆点同步平移 xRatio/yRatio 不固化旧点',
        timeout: const Timeout(Duration(seconds: 40)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late Grenade gUnset;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_unset_throw_move_');
        isar = await _openTestIsar(tempDir, 'unset_throw_move');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          gUnset = Grenade(
            title: '未设投掷点烟',
            type: GrenadeType.smoke,
            xRatio: 0.40,
            yRatio: 0.40,
          )
            ..impactXRatio = 0.40
            ..impactYRatio = 0.40;
          isar.grenades.putSync(gUnset);
          gUnset.layer.value = layer;
          gUnset.layer.saveSync();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 1) 通过面板「移动爆点」移动坐标至 (0.65, 0.55)
        await _tapMapAndOpenPanel(
          tester,
          0.40,
          0.40,
          () =>
              find.text('未设投掷点烟').evaluate().isNotEmpty &&
              find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.65, 0.55);
        await _pumpUntil(
          tester,
          () => (isar.grenades.getSync(gUnset.id)?.impactXRatio ?? 0) > 0.60,
        );
        await _dismissShortSnackBar(tester);

        final afterGroupMove = isar.grenades.getSync(gUnset.id)!;
        expect(afterGroupMove.impactXRatio, closeTo(0.65, 0.02));
        expect(afterGroupMove.impactYRatio, closeTo(0.55, 0.02));
        expect(afterGroupMove.xRatio, closeTo(0.65, 0.02));
        expect(afterGroupMove.yRatio, closeTo(0.55, 0.02));
        expect(
          isZeroLengthPointPair(
            afterGroupMove.xRatio,
            afterGroupMove.yRatio,
            afterGroupMove.impactXRatio!,
            afterGroupMove.impactYRatio!,
          ),
          isTrue,
        );

        // 2) 通过单道具「设置/移动爆点」再移至 (0.30, 0.70)，依然同步平移占位坐标
        await _tapMapAndOpenPanel(
          tester,
          afterGroupMove.impactXRatio!,
          afterGroupMove.impactYRatio!,
          () => find.byTooltip('设置/移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('设置/移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图移动爆点「未设投掷点烟」').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.30, 0.70);
        await _pumpUntil(
          tester,
          () => (isar.grenades.getSync(gUnset.id)?.impactXRatio ?? 1) < 0.35,
        );
        await _dismissShortSnackBar(tester);

        final afterSingleMove = isar.grenades.getSync(gUnset.id)!;
        expect(afterSingleMove.impactXRatio, closeTo(0.30, 0.02));
        expect(afterSingleMove.impactYRatio, closeTo(0.70, 0.02));
        expect(afterSingleMove.xRatio, closeTo(0.30, 0.02));
        expect(afterSingleMove.yRatio, closeTo(0.70, 0.02));
        expect(
          isZeroLengthPointPair(
            afterSingleMove.xRatio,
            afterSingleMove.yRatio,
            afterSingleMove.impactXRatio!,
            afterSingleMove.impactYRatio!,
          ),
          isTrue,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('MapClusterListPanel 单道具含自定义分组在编辑模式未进子视图与退回后展示分类页与添加爆点分组入口',
        timeout: const Timeout(Duration(seconds: 35)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup soloGroup;
      late Grenade gSolo;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_solo_cat_edit_');
        isar = await _openTestIsar(tempDir, 'solo_cat_edit');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          soloGroup = ImpactGroup(
            name: '单烟分组',
            type: GrenadeType.smoke,
            impactXRatio: 0.50,
            impactYRatio: 0.50,
            layerId: layer.id,
          );
          isar.impactGroups.putSync(soloGroup);
          gSolo = Grenade(
            title: '单烟成员',
            type: GrenadeType.smoke,
            xRatio: 0.20,
            yRatio: 0.20,
          )
            ..impactXRatio = 0.50
            ..impactYRatio = 0.50
            ..impactGroupId = soloGroup.id;
          isar.grenades.putSync(gSolo);
          gSolo.layer.value = layer;
          gSolo.layer.saveSync();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        int? selectedGroupId;
        int? selectedTypeFilter;
        late StateSetter rebuildPanel;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildPanel = setState;
                    return MapClusterListPanelContent(
                      cluster: GrenadeCluster(
                        xRatio: 0.50,
                        yRatio: 0.50,
                        grenades: [gSolo],
                      ),
                      grenades: [gSolo],
                      layerId: layer.id,
                      isEditMode: true,
                      isImpactMode: true,
                      useLegacyMarkers: false,
                      selectedImpactTypeFilter: selectedTypeFilter,
                      selectedImpactGroupId: selectedGroupId,
                      onSelectImpactFilter: (gid, tFilter) {
                        rebuildPanel(() {
                          selectedGroupId = gid;
                          selectedTypeFilter = tFilter;
                        });
                      },
                      onTapGrenade: (_) {},
                      onStartMoveSingleGrenade: (_) {},
                      onStartMoveSingleGrenadeImpact: (_) {},
                      onClearWallbangLine: (_, __) async {},
                      onOpenImpactAreaDrawing: (_) async {},
                      onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                      onParentRefresh: () {},
                      onDeleteGrenadesInBatch: (_) async {},
                      onStartMoveCluster: () {},
                      onStartMoveImpactCluster: () {},
                      onCreateGrenadeAtCluster: () {},
                      onClosePanel: () {},
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () =>
              find.text('单烟分组').evaluate().isNotEmpty &&
              find.byTooltip('添加爆点分组').evaluate().isNotEmpty,
        );
        expect(find.text('该爆点共 1 个道具'), findsOneWidget);
        expect(find.text('单烟分组'), findsOneWidget);
        expect(find.byTooltip('添加爆点分组'), findsOneWidget);

        // 进入分组子视图后再点击返回，应退回分类页而非卡在单道具直达视图
        await tester.tap(find.text('单烟分组'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.byIcon(Icons.arrow_back).evaluate().isNotEmpty,
        );
        expect(find.text('单烟成员'), findsOneWidget);
        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.text('单烟分组').evaluate().isNotEmpty &&
              find.byTooltip('添加爆点分组').evaluate().isNotEmpty,
        );
        expect(find.text('该爆点共 1 个道具'), findsOneWidget);
        expect(find.text('单烟分组'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('GrenadeSelectDeleteScreen 快速双击删除按钮仅弹出单个确认弹窗不叠加',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_sel_del_dbl_');
        isar = await _openTestIsar(tempDir, 'sel_del_dbl');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          title: '双击批删烟',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(g1);
          g1.layer.value = layer;
          g1.layer.saveSync();
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: const GrenadeSelectDeleteScreen(),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('Mirage').evaluate().isNotEmpty,
        );
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Mirage').last);
        await _pumpUntil(
          tester,
          () => find.text('双击批删烟').evaluate().isNotEmpty,
        );

        await tester.tap(find.text('双击批删烟'));
        await tester.pump();
        final delBtnFinder = find.text('删除选中 (1)');
        expect(delBtnFinder, findsOneWidget);

        // 快速连续两次点击删除按钮，只应弹出单个确认弹窗
        await tester.tap(delBtnFinder);
        await tester.tap(delBtnFinder, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);

        // 取消弹窗释放 _isDeleting 锁后再次点击删除仍正常弹出单个弹窗
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);

        await tester.tap(delBtnFinder);
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets(
        'MapScreen 保持底部爆点面板打开期间长按拖拽保存后刷新 _selectedClusterForImpact 且自定义分组不消失',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup group;
      late Grenade g1;
      late Grenade g2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_panel_keep_drag_');
        isar = await _openTestIsar(tempDir, 'panel_keep_drag_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          group = ImpactGroup(
            name: 'A点烟组',
            type: GrenadeType.smoke,
            impactXRatio: 0.35,
            impactYRatio: 0.30,
            layerId: layer.id,
          );
          isar.impactGroups.putSync(group);
          g1 = Grenade(
            title: '一号分组烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.15,
            yRatio: 0.20,
          )
            ..impactXRatio = 0.35
            ..impactYRatio = 0.30
            ..impactGroupId = group.id;
          g2 = Grenade(
            title: '二号同点烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.20,
            yRatio: 0.25,
          )
            ..impactXRatio = 0.35
            ..impactYRatio = 0.30;
          isar.grenades.putAllSync([g1, g2]);
          for (final g in [g1, g2]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.35,
          0.30,
          () => find.text('A点烟组').evaluate().isNotEmpty,
        );
        expect(find.byType(MapClusterListPanel), findsOneWidget);
        expect(find.text('A点烟组'), findsOneWidget);

        // 保持底部面板打开期间直接长按上方地图标记拖拽到 (0.65, 0.30) 保存
        final dragGesture =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.35, 0.30));
        await tester.pump(const Duration(milliseconds: 650));
        await dragGesture.moveTo(_ratioToMapGlobal(tester, 0.65, 0.30));
        await tester.pump();
        await dragGesture.up();
        await tester.pump();
        await _pumpUntil(
          tester,
          () => (isar.impactGroups.getSync(group.id)?.impactXRatio ?? 0) > 0.55,
        );
        await tester.pump(const Duration(milliseconds: 100));
        await _pumpUntil(
          tester,
          () => find.text('A点烟组').evaluate().isNotEmpty,
        );

        // 面板保持打开、自定义分组不消失，且面板内新建爆点分组写入刷新后的新坐标
        expect(find.byType(MapClusterListPanel), findsOneWidget);
        expect(find.text('A点烟组'), findsOneWidget);
        await tester.tap(find.byTooltip('添加爆点分组'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '新坐标分组');
        await tester.tap(find.text('创建'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              isar.impactGroups.filter().nameEqualTo('新坐标分组').findFirstSync() !=
                  null &&
              find.text('添加爆点分组').evaluate().isEmpty &&
              find.text('创建').evaluate().isEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));

        final createdGroup =
            isar.impactGroups.filter().nameEqualTo('新坐标分组').findFirstSync()!;
        expect(createdGroup.impactXRatio, closeTo(0.65, 0.03));
        expect(createdGroup.impactYRatio, closeTo(0.30, 0.03));
        expect(find.text('A点烟组'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('新坐标分组'),
          80,
          scrollable: find.descendant(
            of: find.byType(MapClusterListPanel),
            matching: find.byType(Scrollable),
          ),
        );
        expect(find.text('新坐标分组'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 25; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets(
        'showRenameImpactPointDialog 单道具爆点清空输入保存写入 null 而非空串，面板回退显示未命名爆点',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gSolo;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_rename_solo_null_');
        isar = await _openTestIsar(tempDir, 'rename_solo_null');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gSolo = Grenade(
          title: '单爆点测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
          hasLocalEdits: false,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5
          ..description = '原单爆点说明';
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(gSolo);
          gSolo.layer.value = layer;
          gSolo.layer.saveSync();
        });
      });

      try {
        var renameDone = false;
        late StateSetter rebuildPanel;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (ctx, setState) {
                    rebuildPanel = setState;
                    return Column(
                      children: [
                        ElevatedButton(
                          onPressed: () => showRenameImpactPointDialog(
                            context: ctx,
                            isar: isar,
                            grenade: gSolo,
                            onSuccess: () {
                              renameDone = true;
                              if (ctx.mounted) {
                                rebuildPanel(() {});
                              }
                            },
                          ),
                          child: const Text('触发单爆点重命名'),
                        ),
                        Expanded(
                          child: MapClusterListPanelContent(
                            cluster: GrenadeCluster(
                              xRatio: 0.5,
                              yRatio: 0.5,
                              grenades: [gSolo],
                            ),
                            grenades: [gSolo],
                            layerId: layer.id,
                            isEditMode: true,
                            isImpactMode: true,
                            useLegacyMarkers: false,
                            selectedImpactTypeFilter: null,
                            selectedImpactGroupId: null,
                            onSelectImpactFilter: (_, __) {},
                            onTapGrenade: (_) {},
                            onStartMoveSingleGrenade: (_) {},
                            onStartMoveSingleGrenadeImpact: (_) {},
                            onClearWallbangLine: (_, __) async {},
                            onOpenImpactAreaDrawing: (_) async {},
                            onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                            onParentRefresh: () {},
                            onDeleteGrenadesInBatch: (_) async {},
                            onStartMoveCluster: () {},
                            onStartMoveImpactCluster: () {},
                            onCreateGrenadeAtCluster: () {},
                            onClosePanel: () {},
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('原单爆点说明'), findsOneWidget);

        await tester.tap(find.text('触发单爆点重命名'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '   ');
        await tester.tap(find.text('保存'));
        await _pumpUntil(
          tester,
          () =>
              renameDone &&
              isar.grenades.getSync(gSolo.id)?.description == null,
        );
        await tester.pump();

        final saved = isar.grenades.getSync(gSolo.id)!;
        expect(saved.description, isNull);
        expect(saved.hasLocalEdits, isTrue);
        expect(gSolo.description, isNull);
        expect(find.text('未命名爆点'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets(
        '移动端投掷点摇杆模式 打开面板长按弹出摇杆并松手触发 onLongPressEnd 不清空 _joystickDragOffset 且可移动保存',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prevSettings = globalSettingsService;
      globalSettingsService = _JoystickMoveSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);
      SharedPreferences.setMockInitialValues({
        'joystick_opacity': 0.8,
        'joystick_speed': 5,
      });
      addTearDown(() => SharedPreferences.setMockInitialValues({}));

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade g1;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_mobile_joystick_');
        isar = await _openTestIsar(tempDir, 'mobile_joystick');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: '摇杆移动烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.35,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.70
          ..impactYRatio = 0.70;
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(g1);
          g1.layer.value = layer;
          g1.layer.saveSync();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.35,
          0.30,
          () => find.text('摇杆移动烟').evaluate().isNotEmpty,
        );
        expect(find.byType(MapClusterListPanel), findsOneWidget);

        // 保持底部面板打开期间长按投掷点触发摇杆弹窗，再松手触发 onLongPressEnd
        final longPress =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.35, 0.30));
        await tester.pump(const Duration(milliseconds: 650));
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));

        await longPress.up();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.byType(JoystickBottomSheet), findsOneWidget);
        expect(find.byType(JoystickPad), findsOneWidget);
        final markerAfterRelease = tester.widget<MapThrowClusterMarker>(
          find.byType(MapThrowClusterMarker).first,
        );
        expect(markerAfterRelease.overrideX, closeTo(0.35, 0.001));
        expect(markerAfterRelease.overrideY, closeTo(0.30, 0.001));

        // 拖动摇杆向右移动并验证 _joystickDragOffset 驱动标记实时更新
        final padCenter = tester.getCenter(find.byType(JoystickPad));
        final joyDrag = await tester.startGesture(padCenter);
        await tester.pump();
        await joyDrag.moveBy(const Offset(30, 0));
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 32));
        }
        await joyDrag.up();
        await tester.pump();

        final markerAfterMove = tester.widget<MapThrowClusterMarker>(
          find.byType(MapThrowClusterMarker).first,
        );
        expect(markerAfterMove.overrideX, isNotNull);
        expect(markerAfterMove.overrideX!, greaterThan(0.37));

        await tester.tap(find.text('确认'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              isar.grenades.getSync(g1.id)!.xRatio > 0.37 &&
              find.byType(JoystickBottomSheet).evaluate().isEmpty,
        );
        await tester.pump(const Duration(milliseconds: 100));

        final saved = isar.grenades.getSync(g1.id)!;
        expect(saved.xRatio, greaterThan(0.37));
        expect(saved.yRatio, closeTo(0.30, 0.01));
        expect(saved.hasLocalEdits, isTrue);
        final refreshedPanel = tester.widget<MapClusterListPanel>(
          find.byType(MapClusterListPanel),
        );
        expect(refreshedPanel.cluster.xRatio, greaterThan(0.37));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 25; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });
  });

  group('第十轮地图重选防覆写、视口裁剪豁免、首帧卸载与摇杆防跨层回归', () {
    testWidgets('MapScreen 摇杆移动保存后 50ms 内关闭面板、切爆点模式或选中另一新簇，50ms 到期不复活或覆写新选簇',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prevSettings = globalSettingsService;
      globalSettingsService = _DragMoveSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade g1;
      late Grenade g2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_map_epoch_guard_');
        isar = await _openTestIsar(tempDir, 'map_epoch_guard');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: '左区一号烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.25,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.40
          ..impactYRatio = 0.40;
        g2 = Grenade(
          title: '右区二号闪',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.75,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.80
          ..impactYRatio = 0.45;
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([g1, g2]);
          g1.layer.value = layer;
          g2.layer.value = layer;
          g1.layer.saveSync();
          g2.layer.saveSync();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      Future<void> dragG1(double fromX, double fromY, double toX) async {
        final drag =
            await tester.startGesture(_ratioToMapGlobal(tester, fromX, fromY));
        await tester.pump(const Duration(milliseconds: 650));
        await drag.moveTo(_ratioToMapGlobal(tester, toX, fromY));
        await tester.pump();
        await drag.up();
        await tester.pump();
      }

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 1) 拖拽保存后 50ms 内关闭底部面板，50ms 到期后不复活已关面板
        await _tapMapAndOpenPanel(
          tester,
          0.25,
          0.30,
          () => find.text('左区一号烟').evaluate().isNotEmpty,
        );
        await dragG1(0.25, 0.30, 0.32);
        await tester.pump(const Duration(milliseconds: 10));
        await tester.tap(
          find
              .descendant(
                of: find.byType(MapClusterListPanel),
                matching: find.byIcon(Icons.close),
              )
              .first,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byType(MapClusterListPanel), findsNothing);
        await _dismissShortSnackBar(tester);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pump();

        // 2) 拖拽保存后 50ms 内切换至爆点模式，50ms 到期后不切回投掷点面板
        final curG1A = isar.grenades.getSync(g1.id)!;
        expect(curG1A.xRatio, greaterThan(0.28));
        await _tapMapAndOpenPanel(
          tester,
          curG1A.xRatio,
          curG1A.yRatio,
          () => find.text('左区一号烟').evaluate().isNotEmpty,
        );
        await dragG1(curG1A.xRatio, curG1A.yRatio, 0.39);
        await tester.pump(const Duration(milliseconds: 10));
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        expect(find.byTooltip('切换回投掷点模式'), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byTooltip('切换回投掷点模式'), findsOneWidget);
        expect(find.byType(MapClusterListPanel), findsNothing);

        // 3) 爆点面板打开期间拖拽保存后 50ms 内选中另一新簇 g2，50ms 到期后不覆写为 g1
        await _dismissShortSnackBar(tester);
        await _tapMapAndOpenPanel(
          tester,
          0.40,
          0.40,
          () => find.text('左区一号烟').evaluate().isNotEmpty,
        );
        await dragG1(0.40, 0.40, 0.50);
        await tester.pump(const Duration(milliseconds: 10));
        await tester.tapAt(_ratioToMapGlobal(tester, 0.80, 0.45));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _pumpUntil(
          tester,
          () => find.text('右区二号闪').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 100));
        final panel = tester.widget<MapClusterListPanel>(
          find.byType(MapClusterListPanel),
        );
        expect(panel.cluster.grenades.single.id, g2.id);
        expect(find.text('右区二号闪'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 25; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('打开底部面板期间使用摇杆将选中投掷点与爆点移出原始视口外，正中微调标记仍保留渲染不被裁剪且无静态重影',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prevSettings = globalSettingsService;
      globalSettingsService = _JoystickMoveSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);
      SharedPreferences.setMockInitialValues({
        'joystick_opacity': 0.8,
        'joystick_speed': 5,
      });
      addTearDown(() => SharedPreferences.setMockInitialValues({}));

      // 1) 精确视口裁剪边界验证：原坐标在 visibleRatioRect 外时，活跃摇杆标记保留且不绘静态选中标记
      final gUnit = _makeGrenade(
        id: 11,
        xRatio: 0.15,
        yRatio: 0.15,
        impactXRatio: 0.18,
        impactYRatio: 0.18,
      );
      final throwCluster = GrenadeCluster(
        xRatio: 0.15,
        yRatio: 0.15,
        grenades: [gUnit],
      );
      final impactCluster = GrenadeCluster(
        xRatio: 0.18,
        yRatio: 0.18,
        grenades: [gUnit],
      );
      const offscreenViewport = (
        left: 0.55,
        top: 0.55,
        right: 0.95,
        bottom: 0.95,
      );
      final tick = ValueNotifier<int>(0);
      addTearDown(tick.dispose);

      var builtThrowCount = 0;
      var builtImpactCount = 0;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 400,
                child: Builder(
                  builder: (ctx) {
                    final throwWidgets = buildMapMarkerOverlayWidgets(
                      context: ctx,
                      list: [gUnit],
                      constraints: const BoxConstraints.tightFor(
                        width: 400,
                        height: 400,
                      ),
                      scale: 4.0,
                      markerScale: 0.25,
                      imageBounds: computeMapImageBounds(400, 400),
                      visibleRatioRect: offscreenViewport,
                      pointCullMarginX: 0.05,
                      pointCullMarginY: 0.05,
                      lineCullMarginX: 0.05,
                      lineCullMarginY: 0.05,
                      isEditMode: true,
                      isImpactMode: false,
                      useLegacyMarkers: false,
                      currentLayerId: 1,
                      spawnPartition: (
                        occupiedKeys: const <String>{},
                        regularGrenades: [gUnit],
                        spawnEntries: const <({
                          String key,
                          GrenadeCluster cluster
                        })>[],
                      ),
                      selectedClusterForImpact: throwCluster,
                      selectedImpactTypeFilter: null,
                      selectedImpactGroupId: null,
                      draggingCluster: null,
                      joystickCluster: throwCluster,
                      draggingImpactCluster: null,
                      joystickImpactCluster: null,
                      isBatchedClusterLongPressDragActive: false,
                      frozenThrowBatchClusters: null,
                      frozenImpactBatchClusters: null,
                      batchedDragVisualTick: tick,
                      grenadeTypePictures: const {},
                      adaptiveClusterThreshold: 0.02,
                      getThrowClusters: (g, {required threshold}) =>
                          clusterGrenades(g, threshold: threshold),
                      getImpactClusters: (g, {required threshold}) =>
                          clusterGrenadesByImpact(g, threshold: threshold),
                      buildImpactClusterWidget: (_, __) =>
                          const SizedBox.shrink(),
                      buildThrowClusterWidget: (_, __) {
                        builtThrowCount++;
                        return const SizedBox(key: ValueKey('active_throw'));
                      },
                      setBatchState: ({
                        required tapClusters,
                        required paintClusters,
                        required enableHitTest,
                        required clustersAreImpact,
                      }) {},
                    );
                    final impactWidgets = buildMapMarkerOverlayWidgets(
                      context: ctx,
                      list: [gUnit],
                      constraints: const BoxConstraints.tightFor(
                        width: 400,
                        height: 400,
                      ),
                      scale: 4.0,
                      markerScale: 0.25,
                      imageBounds: computeMapImageBounds(400, 400),
                      visibleRatioRect: offscreenViewport,
                      pointCullMarginX: 0.05,
                      pointCullMarginY: 0.05,
                      lineCullMarginX: 0.05,
                      lineCullMarginY: 0.05,
                      isEditMode: true,
                      isImpactMode: true,
                      useLegacyMarkers: false,
                      currentLayerId: 1,
                      spawnPartition: (
                        occupiedKeys: const <String>{},
                        regularGrenades: [gUnit],
                        spawnEntries: const <({
                          String key,
                          GrenadeCluster cluster
                        })>[],
                      ),
                      selectedClusterForImpact: impactCluster,
                      selectedImpactTypeFilter: null,
                      selectedImpactGroupId: null,
                      draggingCluster: null,
                      joystickCluster: null,
                      draggingImpactCluster: null,
                      joystickImpactCluster: impactCluster,
                      isBatchedClusterLongPressDragActive: false,
                      frozenThrowBatchClusters: null,
                      frozenImpactBatchClusters: null,
                      batchedDragVisualTick: tick,
                      grenadeTypePictures: const {},
                      adaptiveClusterThreshold: 0.02,
                      getThrowClusters: (g, {required threshold}) =>
                          clusterGrenades(g, threshold: threshold),
                      getImpactClusters: (g, {required threshold}) =>
                          clusterGrenadesByImpact(g, threshold: threshold),
                      buildImpactClusterWidget: (_, __) {
                        builtImpactCount++;
                        return const SizedBox(key: ValueKey('active_impact'));
                      },
                      buildThrowClusterWidget: (_, __) =>
                          const SizedBox.shrink(),
                      setBatchState: ({
                        required tapClusters,
                        required paintClusters,
                        required enableHitTest,
                        required clustersAreImpact,
                      }) {},
                    );
                    return Stack(
                      children: [...throwWidgets, ...impactWidgets],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(builtThrowCount, 1);
      expect(builtImpactCount, 1);
      expect(find.byKey(const ValueKey('active_throw')), findsOneWidget);
      expect(find.byKey(const ValueKey('active_impact')), findsOneWidget);
      expect(find.byType(MapSelectedClusterMarker), findsNothing);
      expect(find.byType(MapSelectedThrowPointMarker), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      // 2) 真实 MapScreen 滚轮放大后打开面板摇杆移出原始视口，微调标记与指示圆点保持渲染
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gReal;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_map_joy_cull_');
        isar = await _openTestIsar(tempDir, 'map_joy_cull');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gReal = Grenade(
          title: '视口裁剪测试烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.20,
          yRatio: 0.25,
        )
          ..impactXRatio = 0.70
          ..impactYRatio = 0.70;
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(gReal);
          gReal.layer.value = layer;
          gReal.layer.saveSync();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.20,
          0.25,
          () => find.text('视口裁剪测试烟').evaluate().isNotEmpty,
        );
        final markerGlobal = tester.getCenter(
          find.byType(MapSelectedThrowPointMarker).first,
        );
        final pointer = TestPointer(1, PointerDeviceKind.mouse);
        await tester.sendEventToBinding(pointer.hover(markerGlobal));
        for (var i = 0; i < 18; i++) {
          await tester.sendEventToBinding(
            pointer.scroll(const Offset(0, -120)),
          );
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 50));

        final zoomedMarkerCenter = tester.getCenter(
          find.byType(MapSelectedThrowPointMarker).first,
        );
        final longPress = await tester.startGesture(zoomedMarkerCenter);
        await tester.pump(const Duration(milliseconds: 650));
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        await longPress.up();
        await tester.pump();

        final padCenter = tester.getCenter(find.byType(JoystickPad));
        final joyDrag = await tester.startGesture(padCenter);
        await tester.pump();
        await joyDrag.moveBy(const Offset(35, 25));
        for (var i = 0; i < 65; i++) {
          await tester.pump(const Duration(milliseconds: 32));
        }
        await joyDrag.up();
        await tester.pump();

        expect(find.byType(MapThrowClusterMarker), findsOneWidget);
        expect(
          find.byWidgetPredicate(
            (w) => w is Icon && w.icon == Icons.open_with && w.size == 14,
          ),
          findsOneWidget,
        );
        expect(find.byType(MapSelectedThrowPointMarker), findsNothing);
        final movedMarker = tester.widget<MapThrowClusterMarker>(
          find.byType(MapThrowClusterMarker).first,
        );
        expect(movedMarker.overrideX!, greaterThan(0.32));

        await tester.tap(find.text('取消'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 25; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('MapScreen 首帧挂载后立刻卸载未等 microtask 完成不抛 ref.read StateError',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late Tag tag;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_map_first_disp_');
        isar = await _openTestIsar(tempDir, 'map_first_disp');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        tag = Tag(
          tagUuid: 'first-frame-tag-uuid',
          name: '首帧筛选标',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          mapId: 1,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          tag.mapId = map.id;
          isar.tags.putSync(tag);
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              isarProvider.overrideWithValue(isar),
              selectedTagIdsProvider.overrideWith((_) => {tag.id}),
            ],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        // 首帧构建后不等 Future.microtask 与异步查询完成直接卸载 MapScreen
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 15; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 25; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('摇杆弹窗打开期间切换楼层或退出编辑模式自动关闭弹窗且不跨层保存错位爆点分组',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prevSettings = globalSettingsService;
      globalSettingsService = _JoystickMoveSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);
      SharedPreferences.setMockInitialValues({
        'joystick_opacity': 0.8,
        'joystick_speed': 5,
      });
      addTearDown(() => SharedPreferences.setMockInitialValues({}));

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer upperLayer;
      late MapLayer lowerLayer;
      late Grenade gUpper;
      late ImpactGroup upperGroup;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_map_joy_layer_');
        isar = await _openTestIsar(tempDir, 'map_joy_layer');
        map = GameMap(name: 'Nuke', backgroundPath: '');
        upperLayer = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        lowerLayer = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        gUpper = Grenade(
          title: '上层爆点烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.25,
          yRatio: 0.25,
        )
          ..impactXRatio = 0.50
          ..impactYRatio = 0.50;
        upperGroup = ImpactGroup(
          name: '上层分组A',
          type: GrenadeType.smoke,
          impactXRatio: 0.50,
          impactYRatio: 0.50,
          layerId: 0,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putAllSync([upperLayer, lowerLayer]);
          upperLayer.map.value = map;
          lowerLayer.map.value = map;
          upperLayer.map.saveSync();
          lowerLayer.map.saveSync();
          map.layers.addAll([upperLayer, lowerLayer]);
          map.layers.saveSync();

          upperGroup.layerId = upperLayer.id;
          isar.impactGroups.putSync(upperGroup);
          gUpper.impactGroupId = upperGroup.id;
          isar.grenades.putSync(gUpper);
          gUpper.layer.value = upperLayer;
          gUpper.layer.saveSync();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      late ProviderContainer rootContainer;
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: Consumer(
              builder: (ctx, _, __) {
                rootContainer = ProviderScope.containerOf(ctx);
                return MaterialApp(
                  theme: AppTheme.dark(),
                  home: MapScreen(gameMap: map),
                );
              },
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 1) 切至第 0 层并在投掷点摇杆打开期间切换楼层：弹窗自动关闭
        rootContainer.read(selectedLayerIndexProvider.notifier).state = 0;
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find
              .byWidgetPredicate(
                (w) => w is CustomPaint && w.painter is ClusterBatchPainter,
              )
              .evaluate()
              .isNotEmpty,
        );
        final throwLp =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.25, 0.25));
        await tester.pump(const Duration(milliseconds: 650));
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await throwLp.up();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(JoystickBottomSheet), findsOneWidget);

        rootContainer.read(selectedLayerIndexProvider.notifier).state = 1;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(JoystickBottomSheet), findsNothing);

        // 2) 切回第 0 层并打开爆点摇杆后退出编辑模式：弹窗自动关闭且不跨层写分组
        rootContainer.read(selectedLayerIndexProvider.notifier).state = 0;
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find
              .byWidgetPredicate(
                (w) => w is CustomPaint && w.painter is ClusterBatchPainter,
              )
              .evaluate()
              .isNotEmpty,
        );
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        final impactLp =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.50, 0.50));
        await tester.pump(const Duration(milliseconds: 650));
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await impactLp.up();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(JoystickBottomSheet), findsOneWidget);

        rootContainer.read(isEditModeProvider.notifier).state = false;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(JoystickBottomSheet), findsNothing);

        // 3) 模拟 SharedPreferences 异步重新加载间隙切换楼层，拦截弹窗与错位分组保存
        rootContainer.read(isEditModeProvider.notifier).state = true;
        await tester.pump();
        SharedPreferences.setMockInitialValues({
          'joystick_opacity': 0.8,
          'joystick_speed': 5,
        });
        final raceLp =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.50, 0.50));
        await tester.pump(const Duration(milliseconds: 499));
        Timer(
          const Duration(milliseconds: 1),
          () =>
              rootContainer.read(selectedLayerIndexProvider.notifier).state = 1,
        );
        await tester.pump(const Duration(milliseconds: 10));
        await raceLp.up();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(JoystickBottomSheet), findsNothing);

        final lowerGroups = isar.impactGroups
            .filter()
            .layerIdEqualTo(lowerLayer.id)
            .findAllSync();
        expect(lowerGroups, isEmpty);
        final savedUpperGroup = isar.impactGroups.getSync(upperGroup.id)!;
        expect(savedUpperGroup.layerId, upperLayer.id);
        expect(savedUpperGroup.impactXRatio, closeTo(0.50, 0.001));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 25; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });
  });

  group('第十一轮点位面板左滑、出生点交互、爆点涂鸦与批量删除路由回归', () {
    testWidgets(
        'MapClusterListPanelContent 左滑删除未完成期间父组件用旧列表重建不抛 Dismissible 树异常',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade g1;
      late Grenade g2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_dismiss_rebuild_');
        isar = await _openTestIsar(tempDir, 'dismiss_rebuild_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: '左滑删道具一',
          type: GrenadeType.smoke,
          xRatio: 0.5,
          yRatio: 0.5,
        );
        g2 = Grenade(
          title: '保留道具二',
          type: GrenadeType.flash,
          xRatio: 0.5,
          yRatio: 0.5,
        )..description = '保留说明';
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([g1, g2]);
          g1.layer.value = layer;
          g2.layer.value = layer;
          g1.layer.saveSync();
          g2.layer.saveSync();
        });
      });

      final deleteCompleter = Completer<void>();
      addTearDown(() {
        if (!deleteCompleter.isCompleted) deleteCompleter.complete();
      });

      try {
        late StateSetter rebuildHost;
        var closePanelCalls = 0;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (ctx, setState) {
                    rebuildHost = setState;
                    return MapClusterListPanelContent(
                      cluster: GrenadeCluster(
                        xRatio: 0.5,
                        yRatio: 0.5,
                        grenades: [g1, g2],
                      ),
                      grenades: [g1, g2],
                      layerId: layer.id,
                      isEditMode: true,
                      isImpactMode: false,
                      useLegacyMarkers: false,
                      selectedImpactTypeFilter: null,
                      selectedImpactGroupId: null,
                      onSelectImpactFilter: (_, __) {},
                      onTapGrenade: (_) {},
                      onStartMoveSingleGrenade: (_) {},
                      onStartMoveSingleGrenadeImpact: (_) {},
                      onClearWallbangLine: (_, __) async {},
                      onOpenImpactAreaDrawing: (_) async {},
                      onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                      onParentRefresh: () {},
                      onDeleteGrenadesInBatch: (_) => deleteCompleter.future,
                      onStartMoveCluster: () {},
                      onStartMoveImpactCluster: () {},
                      onCreateGrenadeAtCluster: () {},
                      onClosePanel: () => closePanelCalls++,
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('左滑删道具一'), findsOneWidget);
        expect(find.text('保留道具二'), findsOneWidget);

        await tester.drag(find.text('左滑删道具一'), const Offset(-450, 0));
        await tester.pumpAndSettle();
        expect(find.text('删除道具'), findsOneWidget);

        await tester.tap(find.text('删除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        // 异步删除尚未返回时用包含 g1/g2 的旧列表触发父级重建，不得抛出 Dismissible 残留异常
        rebuildHost(() {});
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('左滑删道具一'), findsNothing);
        expect(find.text('保留道具二'), findsOneWidget);
        expect(find.text('该点位共 1 个道具'), findsOneWidget);
        expect(find.text('保留说明'), findsNothing);
        expect(find.byIcon(Icons.edit), findsNothing);

        deleteCompleter.complete();
        await tester.pump();
        expect(closePanelCalls, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets(
        'buildMapMarkerOverlayWidgets 选中 spawnEntries 出生点簇时仍挂载可长按的 MapThrowClusterMarker',
        (tester) async {
      final spawnGrenade = _makeGrenade(
        id: 301,
        xRatio: 0.25,
        yRatio: 0.25,
        type: GrenadeType.smoke,
      );
      final spawnCluster = GrenadeCluster(
        xRatio: 0.25,
        yRatio: 0.25,
        grenades: [spawnGrenade],
      );
      final imageBounds = computeMapImageBounds(400, 400);
      final visibleRect = (left: 0.0, top: 0.0, right: 1.0, bottom: 1.0);
      final tick = ValueNotifier<int>(0);
      addTearDown(tick.dispose);

      var longPressed = false;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 400,
                child: Builder(
                  builder: (context) => Stack(
                    children: buildMapMarkerOverlayWidgets(
                      context: context,
                      list: [spawnGrenade],
                      constraints: const BoxConstraints.tightFor(
                        width: 400,
                        height: 400,
                      ),
                      scale: 1.0,
                      markerScale: 1.0,
                      imageBounds: imageBounds,
                      visibleRatioRect: visibleRect,
                      pointCullMarginX: 0.1,
                      pointCullMarginY: 0.1,
                      lineCullMarginX: 0.1,
                      lineCullMarginY: 0.1,
                      isEditMode: true,
                      isImpactMode: false,
                      useLegacyMarkers: false,
                      currentLayerId: 1,
                      spawnPartition: (
                        occupiedKeys: const {'0.25|0.25'},
                        regularGrenades: const <Grenade>[],
                        spawnEntries: [
                          (key: '0.25|0.25', cluster: spawnCluster),
                        ],
                      ),
                      selectedClusterForImpact: spawnCluster,
                      selectedImpactTypeFilter: null,
                      selectedImpactGroupId: null,
                      draggingCluster: null,
                      joystickCluster: null,
                      draggingImpactCluster: null,
                      joystickImpactCluster: null,
                      isBatchedClusterLongPressDragActive: false,
                      frozenThrowBatchClusters: null,
                      frozenImpactBatchClusters: null,
                      batchedDragVisualTick: tick,
                      grenadeTypePictures: const {},
                      adaptiveClusterThreshold: 0.02,
                      getThrowClusters: (g, {required threshold}) =>
                          clusterGrenades(g, threshold: threshold),
                      getImpactClusters: (g, {required threshold}) =>
                          clusterGrenadesByImpact(g, threshold: threshold),
                      buildImpactClusterWidget: (c, _) =>
                          const SizedBox.shrink(),
                      buildThrowClusterWidget: (c, denseStyle) =>
                          MapThrowClusterMarker(
                        cluster: c,
                        markerScale: 1.0,
                        imageBounds: imageBounds,
                        denseStyle: denseStyle,
                        useLegacyMarkers: false,
                        onTap: () {},
                        onLongPressStart: (_) => longPressed = true,
                      ),
                      setBatchState: ({
                        required tapClusters,
                        required paintClusters,
                        required enableHitTest,
                        required clustersAreImpact,
                      }) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(MapThrowClusterMarker), findsOneWidget);
      await tester.longPress(find.byType(MapThrowClusterMarker));
      await tester.pump();
      expect(longPressed, isTrue);
      expect(tester.takeException(), isNull);
    });

    test(
        'parseImpactStrokes 与地图/选点侧 ImpactAreaPainter 兼容数值标记与紧凑键且 paint 不抛 TypeError',
        () {
      const jsonStr = '[{"q":[125,125,125,125],"w":0.05,"e":1,"b":1},'
          '{"points":[[0.3,0.3],[0.4,0.4],[0.5,0.4]],"widthRatio":0.06,"isEraser":1,"isShape":1},'
          '{"p":[[0.6,0.6],[0.7,0.7]],"w":0.04,"s":1}]';
      final strokes = parseImpactStrokes(jsonStr);
      expect(strokes, hasLength(3));
      expect(strokes[0].isEraser, isTrue);
      expect(strokes[0].isSquare, isTrue);
      expect(
        strokes[0].points,
        equals([const Offset(0.125, 0.125), const Offset(0.25, 0.25)]),
      );
      expect(strokes[1].isEraser, isTrue);
      expect(strokes[1].isShape, isTrue);
      expect(strokes[2].isShape, isTrue);

      final mapBounds = computeMapImageBounds(400, 400);
      final mapPainter = ImpactAreaPainter(
        strokes: strokes,
        currentStroke: const [],
        currentStrokeWidth: 12,
        isCurrentEraser: false,
        color: Colors.red,
        imageBounds: mapBounds,
        opacity: 0.4,
      );
      final pickerBounds = impact_picker.computePickerImageBounds(400, 400);
      final pickerPainter = impact_picker.ImpactAreaPainter(
        strokes: strokes,
        color: Colors.red,
        imageBounds: pickerBounds,
        opacity: 0.4,
      );

      final rec1 = ui.PictureRecorder();
      final canvas1 = Canvas(rec1);
      mapPainter.paint(canvas1, const Size(400, 400));
      rec1.endRecording().dispose();

      final rec2 = ui.PictureRecorder();
      final canvas2 = Canvas(rec2);
      pickerPainter.paint(canvas2, const Size(400, 400));
      rec2.endRecording().dispose();
    });

    testWidgets('GrenadeSelectDeleteScreen 批量删除等待期顶层压入新弹窗时精确移除自身进度框且不锁死',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar isar;
      late File mediaFile;
      final holdCompleter = Completer<void>();
      final holdToken = Object();
      addTearDown(() {
        MediaHandleService.unregister(holdToken);
        if (!holdCompleter.isCompleted) holdCompleter.complete();
      });

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_sel_del_route_');
        isar = await _openTestIsar(tempDir, 'sel_del_route_test');
        mediaFile = File(p.join(tempDir.path, 'hold_media.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        MediaHandleService.register(
          holdToken,
          mediaFile.path,
          () => holdCompleter.future,
        );

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          title: '待删媒体烟',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        final step = GrenadeStep(description: '步骤', stepIndex: 0);
        final media = StepMedia(
          localPath: mediaFile.path,
          type: MediaType.video,
          sortOrder: 0,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(g1);
          isar.grenadeSteps.putSync(step);
          isar.stepMedias.putSync(media);
          step.medias.add(media);
          step.medias.saveSync();
          g1.steps.add(step);
          g1.steps.saveSync();
          g1.layer.value = layer;
          g1.layer.saveSync();
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: const GrenadeSelectDeleteScreen(),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('Mirage').evaluate().isNotEmpty,
        );
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Mirage').last);
        await _pumpUntil(
          tester,
          () => find.text('待删媒体烟').evaluate().isNotEmpty,
        );

        await tester.tap(find.text('待删媒体烟'));
        await tester.pump();
        await tester.tap(find.text('删除选中 (1)'));
        await tester.pumpAndSettle();
        expect(find.text('确认删除'), findsOneWidget);

        await tester.tap(find.text('删除'));
        await tester.pump();
        expect(find.text('正在删除...'), findsOneWidget);

        // 等待删除期间在 rootNavigator 压入外部顶层弹窗
        final screenCtx =
            tester.element(find.byType(GrenadeSelectDeleteScreen));
        unawaited(
          showDialog<void>(
            context: screenCtx,
            useRootNavigator: true,
            builder: (_) => const AlertDialog(content: Text('顶层并发弹窗')),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('顶层并发弹窗'), findsOneWidget);

        // 放行批量删除，必须精确关闭“正在删除...”且保留“顶层并发弹窗”
        holdCompleter.complete();
        await _pumpUntil(
          tester,
          () => find.text('正在删除...').evaluate().isEmpty,
        );
        expect(find.text('正在删除...'), findsNothing);
        expect(find.text('顶层并发弹窗'), findsOneWidget);

        Navigator.of(screenCtx, rootNavigator: true).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await _pumpUntil(
          tester,
          () => find.text('已删除 1 个道具').evaluate().isNotEmpty,
        );
        expect(find.text('顶层并发弹窗'), findsNothing);
        expect(find.text('已删除 1 个道具'), findsOneWidget);
        expect(isar.grenades.countSync(), 0);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('GrenadeSelectDeleteScreen 极快删除无媒体道具时立即关闭进度框且不锁死页面',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar isar;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_sel_fast_del_');
        isar = await _openTestIsar(tempDir, 'sel_fast_del_test');
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          title: '无媒体极速删除烟',
          type: GrenadeType.smoke,
          xRatio: 0.25,
          yRatio: 0.25,
        );
        final g2 = Grenade(
          title: '保留无媒体闪',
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
          isar.grenades.putAllSync([g1, g2]);
          g1.layer.value = layer;
          g2.layer.value = layer;
          g1.layer.saveSync();
          g2.layer.saveSync();
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: const GrenadeSelectDeleteScreen(),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('Mirage').evaluate().isNotEmpty,
        );
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Mirage').last);
        await _pumpUntil(
          tester,
          () => find.text('无媒体极速删除烟').evaluate().isNotEmpty,
        );

        await tester.tap(find.text('无媒体极速删除烟'));
        await tester.pump();
        await tester.tap(find.text('删除选中 (1)'));
        await tester.pumpAndSettle();
        expect(find.text('确认删除'), findsOneWidget);

        await tester.tap(find.text('删除'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.text('已删除 1 个道具').evaluate().isNotEmpty &&
              find.text('保留无媒体闪').evaluate().isNotEmpty &&
              find.text('正在删除...').evaluate().isEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));

        expect(find.text('正在删除...'), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('已删除 1 个道具'), findsOneWidget);
        expect(isar.grenades.countSync(), 1);
        expect(find.text('保留无媒体闪'), findsOneWidget);

        // 验证路由清理干净后界面仍可响应交互
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        expect(find.text('Mirage'), findsAtLeastNWidgets(2));
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('MapClusterListPanelContent 左滑删除同步或微任务抛错不崩溃、弹 SnackBar 并恢复可重滑',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade g1;
      late Grenade g2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_dismiss_err_rec_');
        isar = await _openTestIsar(tempDir, 'dismiss_err_rec_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: '左滑报错烟一',
          type: GrenadeType.smoke,
          xRatio: 0.5,
          yRatio: 0.5,
        );
        g2 = Grenade(
          title: '同簇保留闪二',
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
          isar.grenades.putAllSync([g1, g2]);
          g1.layer.value = layer;
          g2.layer.value = layer;
          g1.layer.saveSync();
          g2.layer.saveSync();
        });
      });

      try {
        var attempt = 0;
        var closePanelCalls = 0;
        var currentGrenades = [g1, g2];
        late StateSetter rebuildHost;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return MapClusterListPanelContent(
                      cluster: GrenadeCluster(
                        xRatio: 0.5,
                        yRatio: 0.5,
                        grenades: currentGrenades,
                      ),
                      grenades: currentGrenades,
                      layerId: layer.id,
                      isEditMode: true,
                      isImpactMode: false,
                      useLegacyMarkers: false,
                      selectedImpactTypeFilter: null,
                      selectedImpactGroupId: null,
                      onSelectImpactFilter: (_, __) {},
                      onTapGrenade: (_) {},
                      onStartMoveSingleGrenade: (_) {},
                      onStartMoveSingleGrenadeImpact: (_) {},
                      onClearWallbangLine: (_, __) async {},
                      onOpenImpactAreaDrawing: (_) async {},
                      onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                      onParentRefresh: () {},
                      onDeleteGrenadesInBatch: (_) {
                        attempt++;
                        if (attempt == 1) {
                          return Future<void>.error(StateError('微任务删库失败'));
                        }
                        if (attempt == 2) {
                          throw StateError('同步删库失败');
                        }
                        rebuildHost(() {
                          currentGrenades = [g2];
                        });
                        return Future<void>.value();
                      },
                      onStartMoveCluster: () {},
                      onStartMoveImpactCluster: () {},
                      onCreateGrenadeAtCluster: () {},
                      onClosePanel: () => closePanelCalls++,
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        Future<void> swipeAndConfirm(String title) async {
          await tester.drag(find.text(title), const Offset(-450, 0));
          await tester.pumpAndSettle();
          await tester.tap(find.text('删除'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
        }

        // 1) 微任务立即抛错：恢复显示、弹红框 SnackBar 且无 Dismissible 断言崩溃
        await swipeAndConfirm('左滑报错烟一');
        expect(tester.takeException(), isNull);
        expect(find.text('左滑报错烟一'), findsOneWidget);
        expect(find.textContaining('微任务删库失败'), findsOneWidget);

        ScaffoldMessenger.of(tester.element(find.byType(Scaffold)))
            .clearSnackBars();
        await tester.pump();

        // 2) 同步抛错：再次恢复显示且可重滑
        await swipeAndConfirm('左滑报错烟一');
        expect(tester.takeException(), isNull);
        expect(find.text('左滑报错烟一'), findsOneWidget);
        expect(find.textContaining('同步删库失败'), findsOneWidget);

        // 3) 第三次重试成功删除
        await swipeAndConfirm('左滑报错烟一');
        expect(tester.takeException(), isNull);
        expect(find.text('左滑报错烟一'), findsNothing);
        expect(find.text('同簇保留闪二'), findsOneWidget);
        expect(closePanelCalls, 0);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('MapClusterListPanelContent 异步删末条期间切簇不误关新面板，同簇连滑因质心变化不复活 B',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gA;
      late Grenade gB;
      late Grenade gC;
      late Grenade gOther;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_dismiss_cluster_');
        isar = await _openTestIsar(tempDir, 'dismiss_cluster_test');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gA = Grenade(
          title: '连滑条目A',
          type: GrenadeType.smoke,
          xRatio: 0.48,
          yRatio: 0.48,
        );
        gB = Grenade(
          title: '连滑条目B',
          type: GrenadeType.flash,
          xRatio: 0.50,
          yRatio: 0.50,
        );
        gC = Grenade(
          title: '保留条目C',
          type: GrenadeType.molotov,
          xRatio: 0.52,
          yRatio: 0.52,
        );
        gOther = Grenade(
          title: '另一点位簇道具',
          type: GrenadeType.he,
          xRatio: 0.85,
          yRatio: 0.85,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([gA, gB, gC, gOther]);
          for (final g in [gA, gB, gC, gOther]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
      });

      final deleteCompleters = <int, Completer<void>>{};
      addTearDown(() {
        for (final c in deleteCompleters.values) {
          if (!c.isCompleted) c.complete();
        }
      });

      try {
        var closePanelCalls = 0;
        var activeCluster = GrenadeCluster(
          xRatio: 0.50,
          yRatio: 0.50,
          grenades: [gA, gB, gC],
        );
        var activeGrenades = [gA, gB, gC];
        late StateSetter rebuildHost;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return MapClusterListPanelContent(
                      cluster: activeCluster,
                      grenades: activeGrenades,
                      layerId: layer.id,
                      isEditMode: true,
                      isImpactMode: false,
                      useLegacyMarkers: false,
                      selectedImpactTypeFilter: null,
                      selectedImpactGroupId: null,
                      onSelectImpactFilter: (_, __) {},
                      onTapGrenade: (_) {},
                      onStartMoveSingleGrenade: (_) {},
                      onStartMoveSingleGrenadeImpact: (_) {},
                      onClearWallbangLine: (_, __) async {},
                      onOpenImpactAreaDrawing: (_) async {},
                      onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                      onParentRefresh: () {},
                      onDeleteGrenadesInBatch: (items) {
                        final c = Completer<void>();
                        deleteCompleters[items.single.id] = c;
                        return c.future;
                      },
                      onStartMoveCluster: () {},
                      onStartMoveImpactCluster: () {},
                      onCreateGrenadeAtCluster: () {},
                      onClosePanel: () => closePanelCalls++,
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        Future<void> swipeConfirm(String title) async {
          await tester.drag(find.text(title), const Offset(-450, 0));
          await tester.pumpAndSettle();
          await tester.tap(find.text('删除'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
        }

        // 1) 同簇 3 点位连滑 A、B；A 完成后质心变为 (0.51, 0.51)，B 不得复活闪现
        await swipeConfirm('连滑条目A');
        await swipeConfirm('连滑条目B');
        expect(find.text('连滑条目A'), findsNothing);
        expect(find.text('连滑条目B'), findsNothing);
        expect(find.text('保留条目C'), findsOneWidget);

        deleteCompleters[gA.id]!.complete();
        await tester.pump();
        rebuildHost(() {
          activeCluster = GrenadeCluster(
            xRatio: 0.51,
            yRatio: 0.51,
            grenades: [gB, gC],
          );
          activeGrenades = [gB, gC];
        });
        await tester.pump();
        expect(find.text('连滑条目B'), findsNothing);
        expect(find.text('保留条目C'), findsOneWidget);
        expect(closePanelCalls, 0);

        deleteCompleters[gB.id]!.complete();
        await tester.pump();
        rebuildHost(() {
          activeCluster = GrenadeCluster(
            xRatio: 0.52,
            yRatio: 0.52,
            grenades: [gC],
          );
          activeGrenades = [gC];
        });
        await tester.pump();

        // 2) 异步删除末条 C 期间外部切换至另一点位簇 gOther，C 完成后不误关新簇面板
        await swipeConfirm('保留条目C');
        expect(find.text('保留条目C'), findsNothing);

        rebuildHost(() {
          activeCluster = GrenadeCluster(
            xRatio: 0.85,
            yRatio: 0.85,
            grenades: [gOther],
          );
          activeGrenades = [gOther];
        });
        await tester.pump();
        expect(find.text('另一点位簇道具'), findsOneWidget);

        deleteCompleters[gC.id]!.complete();
        await tester.pump();
        expect(closePanelCalls, 0);
        expect(find.text('另一点位簇道具'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    test('ImpactAreaPainter 闭合多边形橡皮擦彻底清除内部填充且退化点安全，shouldRepaint 覆盖关键参数',
        () async {
      final baseFill = DrawStroke(
        points: const [
          Offset(0.1, 0.1),
          Offset(0.9, 0.1),
          Offset(0.9, 0.9),
          Offset(0.1, 0.9),
        ],
        widthRatio: 0.04,
        isEraser: false,
        isShape: true,
      );
      final shapeEraser = DrawStroke(
        points: const [
          Offset(0.3, 0.3),
          Offset(0.7, 0.3),
          Offset(0.7, 0.7),
          Offset(0.3, 0.7),
        ],
        widthRatio: 0.04,
        isEraser: true,
        isShape: true,
      );
      final degenerateEraser = DrawStroke(
        points: const [Offset(0.15, 0.15), Offset(0.20, 0.20)],
        widthRatio: 0.04,
        isEraser: true,
        isShape: true,
      );
      final strokes = [baseFill, shapeEraser, degenerateEraser];

      Future<void> verifyClearedCenter(CustomPainter painter) async {
        final rec = ui.PictureRecorder();
        final canvas = Canvas(rec);
        painter.paint(canvas, const Size(100, 100));
        final picture = rec.endRecording();
        final image = await picture.toImage(100, 100);
        try {
          final byteData =
              await image.toByteData(format: ui.ImageByteFormat.rawRgba);
          expect(byteData, isNotNull);
          int alphaAt(int x, int y) =>
              byteData!.getUint8((y * 100 + x) * 4 + 3);
          // 未被擦除底色及退化点位置仍保留绘制透明度，闭合橡皮擦中心内部被完全擦空
          expect(alphaAt(20, 20), greaterThan(0));
          expect(alphaAt(15, 15), greaterThan(0));
          expect(alphaAt(50, 50), 0);
        } finally {
          image.dispose();
          picture.dispose();
        }
      }

      final mapBounds1 = computeMapImageBounds(100, 100);
      final mapPainter = ImpactAreaPainter(
        strokes: strokes,
        currentStroke: const [],
        currentStrokeWidth: 8,
        isCurrentEraser: false,
        color: Colors.red,
        imageBounds: mapBounds1,
        opacity: 1.0,
      );
      await verifyClearedCenter(mapPainter);

      final pickerBounds = impact_picker.computePickerImageBounds(100, 100);
      final pickerPainter = impact_picker.ImpactAreaPainter(
        strokes: strokes,
        color: Colors.red,
        imageBounds: pickerBounds,
        opacity: 1.0,
      );
      await verifyClearedCenter(pickerPainter);

      final samePainter = ImpactAreaPainter(
        strokes: strokes,
        currentStroke: mapPainter.currentStroke,
        currentStrokeWidth: 8,
        isCurrentEraser: false,
        color: Colors.red,
        imageBounds: mapBounds1,
        opacity: 1.0,
      );
      expect(mapPainter.shouldRepaint(samePainter), isFalse);

      final changedBoundsPainter = ImpactAreaPainter(
        strokes: strokes,
        currentStroke: mapPainter.currentStroke,
        currentStrokeWidth: 8,
        isCurrentEraser: false,
        color: Colors.red,
        imageBounds: computeMapImageBounds(200, 100),
        opacity: 1.0,
      );
      expect(mapPainter.shouldRepaint(changedBoundsPainter), isTrue);

      final changedWidthPainter = ImpactAreaPainter(
        strokes: strokes,
        currentStroke: mapPainter.currentStroke,
        currentStrokeWidth: 16,
        isCurrentEraser: false,
        color: Colors.red,
        imageBounds: mapBounds1,
        opacity: 1.0,
      );
      expect(mapPainter.shouldRepaint(changedWidthPainter), isTrue);

      final changedEraserPainter = ImpactAreaPainter(
        strokes: strokes,
        currentStroke: mapPainter.currentStroke,
        currentStrokeWidth: 8,
        isCurrentEraser: true,
        color: Colors.red,
        imageBounds: mapBounds1,
        opacity: 1.0,
      );
      expect(mapPainter.shouldRepaint(changedEraserPainter), isTrue);
    });
  });

  group('第十三轮点位面板批删、未分类重查、快速创建与弹窗报错回归', () {
    testWidgets('MapClusterListPanelContent 批删挂起切簇不清空新簇多选态不误关面板，防重入且失败弹错误反馈',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar isar;
      late MapLayer layer;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_panel_del_switch_');
        isar = await _openTestIsar(
          tempDir,
          'panel_del_switch_${DateTime.now().microsecondsSinceEpoch}',
        );
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.mapLayers.putSync(layer);
        });
      });

      final g1 = _makeGrenade(id: 1, xRatio: 0.2, yRatio: 0.2)..title = 'C1道具甲';
      final g2 = _makeGrenade(id: 2, xRatio: 0.2, yRatio: 0.2)..title = 'C1道具乙';
      final g3 = _makeGrenade(id: 3, xRatio: 0.8, yRatio: 0.8)..title = 'C2道具甲';
      final g4 = _makeGrenade(id: 4, xRatio: 0.8, yRatio: 0.8)..title = 'C2道具乙';
      final c1 = GrenadeCluster(xRatio: 0.2, yRatio: 0.2, grenades: [g1, g2]);
      final c2 = GrenadeCluster(xRatio: 0.8, yRatio: 0.8, grenades: [g3, g4]);

      var currentCluster = c1;
      List<Grenade> currentGrenades = [g1, g2];
      var closePanelCalls = 0;
      var deleteCalls = 0;
      var throwOnDelete = false;
      var deleteGate = Completer<void>();
      var deleteEntered = Completer<void>();
      late StateSetter panelHostSetState;

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (_, setState) {
                    panelHostSetState = setState;
                    return Align(
                      alignment: Alignment.bottomCenter,
                      child: MapClusterListPanelContent(
                        grenades: currentGrenades,
                        cluster: currentCluster,
                        layerId: layer.id,
                        isEditMode: true,
                        isImpactMode: false,
                        useLegacyMarkers: false,
                        selectedImpactTypeFilter: null,
                        selectedImpactGroupId: null,
                        onClosePanel: () => closePanelCalls++,
                        onSelectImpactFilter: (_, __) {},
                        onStartMoveCluster: () {},
                        onStartMoveImpactCluster: () {},
                        onCreateGrenadeAtCluster: () {},
                        onTapGrenade: (_) {},
                        onStartMoveSingleGrenade: (_) {},
                        onStartMoveSingleGrenadeImpact: (_) {},
                        onClearWallbangLine: (_, __) async {},
                        onOpenImpactAreaDrawing: (_) async {},
                        onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                        onDeleteGrenadesInBatch: (_) async {
                          deleteCalls++;
                          if (!deleteEntered.isCompleted) {
                            deleteEntered.complete();
                          }
                          await deleteGate.future;
                          if (throwOnDelete) {
                            throw StateError('simulated batch delete err');
                          }
                        },
                        onParentRefresh: () {},
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // 1) 在 C1 开启多选并全选后触发批量删除，挂起于 deleteGate
        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        final checks1 = find.byType(Checkbox);
        await tester.tap(checks1.at(0));
        await tester.tap(checks1.at(1));
        await tester.pump();
        await tester.tap(find.text('删除(2)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await tester.pump();
        expect(deleteEntered.isCompleted, isTrue);
        expect(deleteCalls, 1);

        // 验证删除期间按钮禁用防重入
        final delBtnWidget = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('删除(2)'),
            matching: find.byType(TextButton),
          ),
        );
        expect(delBtnWidget.onPressed, isNull);

        // 2) 删库未返回期间切换至 C2 并开启多选勾选 C2 道具
        panelHostSetState(() {
          currentCluster = c2;
          currentGrenades = [g3, g4];
        });
        await tester.pump();
        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        await tester.tap(find.byType(Checkbox).first);
        await tester.pump();
        expect(find.text('已选择 1 个'), findsOneWidget);

        // 3) 放行旧删除返回，不应关闭 C2 面板也不应清空 C2 多选态
        deleteGate.complete();
        await tester.pump();
        expect(closePanelCalls, 0);
        expect(find.text('已选择 1 个'), findsOneWidget);
        expect(find.text('C2道具甲'), findsOneWidget);

        // 4) 在 C2 触发失败批删，验证弹出错误 SnackBar 且恢复非删除中状态
        deleteGate = Completer<void>();
        deleteEntered = Completer<void>();
        throwOnDelete = true;
        await tester.tap(find.text('删除(1)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await tester.pump();
        expect(deleteEntered.isCompleted, isTrue);
        deleteGate.complete();
        await tester.pump();
        expect(find.textContaining('批量删除失败:'), findsOneWidget);
        final delBtnRecovered = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('删除(1)'),
            matching: find.byType(TextButton),
          ),
        );
        expect(delBtnRecovered.onPressed, isNotNull);
        expect(tester.takeException(), isNull);
      } finally {
        if (!deleteGate.isCompleted) deleteGate.complete();
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets(
        'MapScreen 在爆点未分类子视图删除进入 loadImpactGroups 二次查询挂起期间切至新簇，返回后不覆写新簇选中态',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gDelete;
      late Grenade gStayUnassigned;
      late Grenade gGrouped;
      late Grenade gNewCluster;
      late ImpactGroup group1;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_map_uncat_del_');
        realIsar = await _openTestIsar(
          tempDir,
          'map_uncat_del_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        group1 = ImpactGroup(
          name: 'C1已分组',
          type: GrenadeType.smoke,
          impactXRatio: 0.25,
          impactYRatio: 0.30,
          layerId: 1,
        );
        gDelete = Grenade(
          title: '未分类待删烟',
          type: GrenadeType.smoke,
          xRatio: 0.20,
          yRatio: 0.20,
        )
          ..impactXRatio = 0.25
          ..impactYRatio = 0.30;
        gStayUnassigned = Grenade(
          title: '未分类留守烟',
          type: GrenadeType.smoke,
          xRatio: 0.22,
          yRatio: 0.22,
        )
          ..impactXRatio = 0.25
          ..impactYRatio = 0.30;
        gGrouped = Grenade(
          title: '同簇分组烟',
          type: GrenadeType.smoke,
          xRatio: 0.24,
          yRatio: 0.24,
        )
          ..impactXRatio = 0.25
          ..impactYRatio = 0.30;
        gNewCluster = Grenade(
          title: 'C2新簇闪',
          type: GrenadeType.flash,
          xRatio: 0.72,
          yRatio: 0.65,
        )
          ..impactXRatio = 0.75
          ..impactYRatio = 0.70;
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          group1.layerId = layer.id;
          await realIsar.impactGroups.put(group1);
          gGrouped.impactGroupId = group1.id;
          await realIsar.grenades.putAll(
            [gDelete, gStayUnassigned, gGrouped, gNewCluster],
          );
          for (final g in [gDelete, gStayUnassigned, gGrouped, gNewCluster]) {
            g.layer.value = layer;
            await g.layer.save();
          }
        });
      });

      var gateImpactQuery = false;
      final impactQueryGate = Completer<void>();
      final impactQueryEntered = Completer<void>();
      final proxyIsar = _MapActionGateIsar(
        realIsar,
        onImpactGroupsFindAll: () async {
          if (!gateImpactQuery) return;
          if (!impactQueryEntered.isCompleted) impactQueryEntered.complete();
          await impactQueryGate.future;
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 打开 C1 面板并进入「未分类」子视图
        await _tapMapAndOpenPanel(
          tester,
          0.25,
          0.30,
          () => find.text('未分类').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('未分类'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.byTooltip('批量删除').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        await tester.tap(find.text('未分类待删烟'));
        await tester.pump();
        await tester.tap(find.text('删除(1)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // 仅在确认删除这一刻开启 loadImpactGroups 门闩，精确拦截删除后的二次查组
        gateImpactQuery = true;
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await _pumpUntil(tester, () => impactQueryEntered.isCompleted);
        expect(impactQueryEntered.isCompleted, isTrue);

        // 挂起期间在地图点击切换至新爆点簇 C2
        gateImpactQuery = false;
        await _tapMapAndOpenPanel(
          tester,
          0.75,
          0.70,
          () => find.text('C2新簇闪').evaluate().isNotEmpty,
        );
        expect(find.text('C2新簇闪'), findsOneWidget);

        // 放行旧查询返回，验证 C2 面板与选中状态不被覆写回 C1
        impactQueryGate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('C2新簇闪'), findsOneWidget);
        expect(find.text('未分类留守烟'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        if (!impactQueryGate.isCompleted) impactQueryGate.complete();
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('MapScreen 快速连续两次点击创建仅写入 1 条道具，创建失败或缺层早退均清除临时点击标记',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_map_create_guard_');
        realIsar = await _openTestIsar(
          tempDir,
          'map_create_guard_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
        });
      });

      var gateCreate = false;
      var throwOnCreate = false;
      var returnNullLayer = false;
      var createGate = Completer<void>();
      var createEntered = Completer<void>();
      final proxyIsar = _MapActionGateIsar(
        realIsar,
        onWriteTxn: () async {
          if (throwOnCreate) {
            throw StateError('simulated create grenade fail');
          }
          if (!gateCreate) return;
          if (!createEntered.isCompleted) createEntered.complete();
          await createGate.future;
        },
        shouldReturnNullLayer: () => returnNullLayer,
      );

      Finder findTempTapMarker() => find.byWidgetPredicate(
            (w) =>
                w is Icon &&
                w.icon == Icons.add_circle &&
                w.color == Colors.greenAccent,
          );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 1) 第一次点击触发创建并在 writeTxn 挂起期间立即连击第二点，应仅入库 1 条
        gateCreate = true;
        await _tapMapAtRatio(tester, 0.40, 0.40);
        await _pumpUntil(tester, () => createEntered.isCompleted);
        expect(findTempTapMarker(), findsOneWidget);

        await _tapMapAtRatio(tester, 0.65, 0.65);
        await tester.pump();
        expect(realIsar.grenades.countSync(), 0);

        gateCreate = false;
        createGate.complete();
        await _pumpUntil(
          tester,
          () => find.byType(GrenadeDetailScreen).evaluate().isNotEmpty,
        );
        expect(realIsar.grenades.countSync(), 1);
        expect(findTempTapMarker(), findsNothing);

        // 返回地图页测试写库失败分支
        await tester.binding.handlePopRoute();
        await _pumpUntil(
          tester,
          () => find.byType(GrenadeDetailScreen).evaluate().isEmpty,
        );
        await tester.pump(const Duration(milliseconds: 200));

        // 2) 创建失败时弹出错误提示且不残留临时点击标记
        throwOnCreate = true;
        await _tapMapAtRatio(tester, 0.30, 0.60);
        await _pumpUntil(
          tester,
          () => find.textContaining('创建道具失败:').evaluate().isNotEmpty,
        );
        expect(findTempTapMarker(), findsNothing);
        expect(realIsar.grenades.countSync(), 1);
        await _dismissShortSnackBar(tester);

        // 3) 楼层缺失早退时同样清除临时点击标记
        throwOnCreate = false;
        returnNullLayer = true;
        await _tapMapAtRatio(tester, 0.55, 0.30);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();
        expect(findTempTapMarker(), findsNothing);
        expect(realIsar.grenades.countSync(), 1);
        expect(tester.takeException(), isNull);
      } finally {
        if (!createGate.isCompleted) createGate.complete();
        throwOnCreate = false;
        returnNullLayer = false;
        // 先冲刷未决异步事务并推进销毁动画帧，再关闭 Isar 并清理临时目录
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.runAsync(() async {
          await realIsar.close(deleteFromDisk: false);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });

    testWidgets(
        'MapImpactDialogs 全弹窗及 showDeleteFavoriteFolderDialog 空夹分支写库抛错无未捕获异常并展示错误反馈',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup group;
      late Grenade gSmoke;
      late FavoriteFolder emptyFolder;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_dialogs_err_');
        realIsar = await _openTestIsar(
          tempDir,
          'dialogs_err_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        group = ImpactGroup(
          name: '测试烟组',
          type: GrenadeType.smoke,
          impactXRatio: 0.4,
          impactYRatio: 0.4,
          layerId: 1,
        );
        gSmoke = _makeGrenade(
          id: 0,
          xRatio: 0.3,
          yRatio: 0.3,
          impactXRatio: 0.4,
          impactYRatio: 0.4,
        )..title = '待分配烟';
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          group.layerId = layer.id;
          await realIsar.impactGroups.put(group);
          await realIsar.grenades.put(gSmoke);
          gSmoke.layer.value = layer;
          await gSmoke.layer.save();
        });
        emptyFolder = FavoriteFolder(
          mapId: map.id,
          name: '待删空夹',
          nameKey: '待删空夹',
          sortOrder: 1,
        );
        await realIsar.writeTxn(() async {
          await realIsar.favoriteFolders.put(emptyFolder);
        });
      });

      final throwingIsar = _MapActionGateIsar(
        realIsar,
        onWriteTxn: () async =>
            throw StateError('simulated storage write error'),
      );
      final throwingFavService = _ThrowingDeleteFavoriteFolderService(realIsar);
      final cluster = GrenadeCluster(
        xRatio: 0.4,
        yRatio: 0.4,
        grenades: [gSmoke],
      );

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Column(
                  children: [
                    TextButton(
                      onPressed: () => showAddImpactGroupDialog(
                        context: ctx,
                        isar: throwingIsar,
                        cluster: cluster,
                        layerId: layer.id,
                        setPanelState: (_) {},
                        onCreated: () {},
                      ),
                      child: const Text('新增分组'),
                    ),
                    TextButton(
                      onPressed: () => showAssignGrenadesToGroupDialog(
                        context: ctx,
                        isar: throwingIsar,
                        group: group,
                        allGrenades: [gSmoke],
                        useLegacyMarkers: false,
                        setPanelState: (_) {},
                        onSaved: () {},
                      ),
                      child: const Text('分配投掷点'),
                    ),
                    TextButton(
                      onPressed: () => showRenameImpactPointDialog(
                        context: ctx,
                        isar: throwingIsar,
                        group: group,
                        onSuccess: () {},
                      ),
                      child: const Text('重命名分组'),
                    ),
                    TextButton(
                      onPressed: () => deleteImpactGroup(
                        context: ctx,
                        isar: throwingIsar,
                        group: group,
                        setPanelState: (_) {},
                        onDeleted: () {},
                      ),
                      child: const Text('删除分组'),
                    ),
                    TextButton(
                      onPressed: () => showDeleteFavoriteFolderDialog(
                        hostContext: ctx,
                        folderService: throwingFavService,
                        folderData: FolderWithGrenades(
                          folder: emptyFolder,
                          grenades: const [],
                        ),
                      ),
                      child: const Text('删除空收藏夹'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // 1) 新增爆点分组写库抛错
        await tester.tap(find.text('新增分组'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '异常新组');
        await tester.tap(find.text('创建'));
        await _pumpUntil(
          tester,
          () => find.textContaining('创建失败:').evaluate().isNotEmpty,
        );
        expect(find.textContaining('创建失败:'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 2) 分配投掷点到分组写库抛错
        await tester.tap(find.text('分配投掷点'));
        await tester.pumpAndSettle();
        await tester.tap(find.byType(Checkbox).first);
        await tester.pump();
        await tester.tap(find.text('确定'));
        await _pumpUntil(
          tester,
          () => find.textContaining('保存失败:').evaluate().isNotEmpty,
        );
        expect(find.textContaining('保存失败:'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        ScaffoldMessenger.of(tester.element(find.text('新增分组')))
            .clearSnackBars();
        await tester.pump();

        // 3) 重命名爆点分组写库抛错
        await tester.tap(find.text('重命名分组'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '新组名');
        await tester.tap(find.text('保存'));
        await _pumpUntil(
          tester,
          () => find.textContaining('保存失败:').evaluate().isNotEmpty,
        );
        expect(find.textContaining('保存失败:'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 4) 删除爆点分组写库抛错
        await tester.tap(find.text('删除分组'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.textContaining('删除失败:').evaluate().isNotEmpty,
        );
        expect(find.textContaining('删除失败:'), findsOneWidget);
        ScaffoldMessenger.of(tester.element(find.text('新增分组')))
            .clearSnackBars();
        await tester.pump();

        // 5) showDeleteFavoriteFolderDialog count == 0 分支抛错
        await tester.tap(find.text('删除空收藏夹'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.textContaining('删除失败：').evaluate().isNotEmpty,
        );
        expect(find.textContaining('删除失败：'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    test(
        'computePickerImageBounds、computeMapImageBounds 与 computeVisibleImageRatioRect 零视口边界不产出 NaN',
        () {
      for (final size in const [
        Size(400, 0),
        Size(0, 400),
        Size(0, 0),
        Size(-10, 50),
      ]) {
        final pickerBounds =
            impact_picker.computePickerImageBounds(size.width, size.height);
        expect(pickerBounds.width, 0.0);
        expect(pickerBounds.height, 0.0);
        expect(pickerBounds.offsetX, 0.0);
        expect(pickerBounds.offsetY, 0.0);

        final mapBounds = computeMapImageBounds(size.width, size.height);
        expect(mapBounds.width, 0.0);
        expect(mapBounds.height, 0.0);
        expect(mapBounds.offsetX, 0.0);
        expect(mapBounds.offsetY, 0.0);

        final visibleRect = computeVisibleImageRatioRect(
          constraints: BoxConstraints.tight(size),
          scale: 0.0,
          position: Offset.zero,
          imageBounds: mapBounds,
        );
        expect(visibleRect.left, 0.0);
        expect(visibleRect.top, 0.0);
        expect(visibleRect.right, 1.0);
        expect(visibleRect.bottom, 1.0);
      }
    });

    testWidgets(
        'ImpactPointPickerScreen 与 MapScreen 在零视口与压缩视口约束下正常渲染且不抛 ArgumentError(NaN)',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_map_zero_vp_');
        realIsar = await _openTestIsar(
          tempDir,
          'map_zero_vp_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'MirageZero', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: 'ZeroVpSmoke',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.4,
          yRatio: 0.5,
          isNewImport: false,
          uniqueId: 'zero-vp-grenade',
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          await realIsar.grenades.put(grenade);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          grenade.layer.value = layer;
          await grenade.layer.save();
        });
      });

      try {
        for (final constraint in const [Size(400, 0), Size(400, 120)]) {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(realIsar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: constraint.width,
                    height: constraint.height,
                    child: ImpactPointPickerScreen(
                      grenadeId: grenade.id,
                      throwX: 0.4,
                      throwY: 0.5,
                      layerId: layer.id,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump();
          expect(find.byType(ImpactPointPickerScreen), findsOneWidget);
          expect(find.byType(PhotoView), findsNothing);
          expect(tester.takeException(), isNull);

          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(realIsar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: constraint.width,
                    height: constraint.height,
                    child: constraint.height == 0
                        ? MapScreen(gameMap: map)
                        : Scaffold(
                            appBar: AppBar(),
                            body: Column(
                              children: [
                                const SizedBox(height: 64),
                                Expanded(child: MapScreen(gameMap: map)),
                              ],
                            ),
                          ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump();
          expect(find.byType(MapScreen), findsOneWidget);
          expect(find.byType(PhotoView), findsNothing);
          expect(tester.takeException(), isNull);
        }

        // MapScreen 直接处于极窄 400x120 约束时同样不抛 ArgumentError(NaN)
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 400,
                  height: 120,
                  child: MapScreen(gameMap: map),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
        expect(find.byType(MapScreen), findsOneWidget);
        while (true) {
          final err = tester.takeException();
          if (err == null) break;
          expect(err, isNot(isA<ArgumentError>()));
          expect(err.toString(), contains('A RenderFlex overflowed'));
        }
      } finally {
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.runAsync(() async {
          await realIsar.close(deleteFromDisk: false);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });
  });

  group('第十四轮点位面板隔离、单道具标题、列表删错、交互取消与零视口重挂回归', () {
    testWidgets(
        'MapClusterListPanelContent 跨子视图切换清空多选并按子视图隔离统计删除，批删禁用返回箭头且标准单道具固定标题隐藏编辑',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup smokeGroup;
      late Grenade gSmokeInGroup;
      late Grenade gSmokeUnassigned;
      late Grenade gFlashHidden;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_panel_subview_');
        isar = await _openTestIsar(
          tempDir,
          'panel_subview_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
        });
        smokeGroup = ImpactGroup(
          name: 'A区过点烟组',
          type: GrenadeType.smoke,
          impactXRatio: 0.5,
          impactYRatio: 0.5,
          layerId: layer.id,
        );
        isar.writeTxnSync(() {
          isar.impactGroups.putSync(smokeGroup);
        });
        gSmokeInGroup = _makeGrenade(
          id: 1,
          xRatio: 0.2,
          yRatio: 0.2,
          type: GrenadeType.smoke,
        )
          ..title = '分组烟道具'
          ..description = '单道具爆点描述'
          ..impactGroupId = smokeGroup.id;
        gSmokeUnassigned = _makeGrenade(
          id: 2,
          xRatio: 0.2,
          yRatio: 0.2,
          type: GrenadeType.smoke,
        )..title = '未分类烟道具';
        gFlashHidden = _makeGrenade(
          id: 3,
          xRatio: 0.2,
          yRatio: 0.2,
          type: GrenadeType.flash,
        )..title = '隐藏闪光道具';
      });

      final batchDeleteGate = Completer<void>();
      addTearDown(() {
        if (!batchDeleteGate.isCompleted) batchDeleteGate.complete();
      });

      try {
        var isImpactMode = false;
        int? selectedGroupId;
        int? selectedTypeFilter;
        var grenades = <Grenade>[gSmokeInGroup];
        List<int> deletedIds = [];
        late StateSetter rebuildPanel;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildPanel = setState;
                    return Align(
                      alignment: Alignment.bottomCenter,
                      child: MapClusterListPanelContent(
                        grenades: grenades,
                        cluster: GrenadeCluster(
                          xRatio: 0.2,
                          yRatio: 0.2,
                          grenades: grenades,
                        ),
                        layerId: layer.id,
                        isEditMode: true,
                        isImpactMode: isImpactMode,
                        useLegacyMarkers: false,
                        selectedImpactTypeFilter: selectedTypeFilter,
                        selectedImpactGroupId: selectedGroupId,
                        onClosePanel: () {},
                        onSelectImpactFilter: (gid, type) {
                          setState(() {
                            selectedGroupId = gid;
                            selectedTypeFilter = type;
                          });
                        },
                        onStartMoveCluster: () {},
                        onStartMoveImpactCluster: () {},
                        onCreateGrenadeAtCluster: () {},
                        onTapGrenade: (_) {},
                        onStartMoveSingleGrenade: (_) {},
                        onStartMoveSingleGrenadeImpact: (_) {},
                        onClearWallbangLine: (_, __) async {},
                        onOpenImpactAreaDrawing: (_) async {},
                        onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                        onDeleteGrenadesInBatch: (list) async {
                          deletedIds = list.map((e) => e.id).toList();
                          await batchDeleteGate.future;
                        },
                        onParentRefresh: () {},
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();

        // 1) 缺陷13：isImpactMode=false 单道具固定显示 '该点位共 1 个道具' 且隐藏重命名铅笔图标
        expect(find.text('该点位共 1 个道具'), findsOneWidget);
        expect(find.text('单道具爆点描述'), findsNothing);
        expect(find.byIcon(Icons.edit), findsNothing);

        // 切到 isImpactMode=true 单道具时才展示爆点描述与重命名铅笔按钮
        rebuildPanel(() => isImpactMode = true);
        await tester.pump();
        expect(find.text('单道具爆点描述'), findsOneWidget);
        expect(find.byIcon(Icons.edit), findsOneWidget);

        // 2) 缺陷11：切换到烟雾子视图多选，再切分组/模式时自动清空勾选
        rebuildPanel(() {
          grenades = [gSmokeInGroup, gSmokeUnassigned, gFlashHidden];
          selectedGroupId = smokeGroup.id;
          selectedTypeFilter = GrenadeType.smoke;
        });
        await tester.pump();
        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        await tester.tap(find.byType(Checkbox).first);
        await tester.pump();
        expect(find.text('已选择 1 个'), findsOneWidget);
        expect(find.text('删除(1)'), findsOneWidget);

        // 切换 selectedImpactGroupId 至 -1（未分类），清空多选并退出多选态
        rebuildPanel(() => selectedGroupId = -1);
        await tester.pump();
        expect(find.text('已选择 1 个'), findsNothing);
        expect(find.text('删除(1)'), findsNothing);

        // 切至仅按烟雾类型过滤子视图（仅含 gSmokeInGroup 与 gSmokeUnassigned，排除 gFlashHidden）
        rebuildPanel(() {
          selectedGroupId = null;
          selectedTypeFilter = GrenadeType.smoke;
        });
        await tester.pump();
        expect(find.text('隐藏闪光道具'), findsNothing);
        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        final visibleChecks = find.byType(Checkbox);
        expect(visibleChecks, findsNWidgets(2));
        await tester.tap(visibleChecks.at(0));
        await tester.tap(visibleChecks.at(1));
        await tester.pump();
        expect(find.text('已选择 2 个'), findsOneWidget);
        expect(find.text('删除(2)'), findsOneWidget);

        // 点击删除并在批删异步挂起期间校验左上角返回箭头被禁用且待删列表仅含当前子视图道具
        await tester.tap(find.text('删除(2)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await tester.pump();

        final backBtn = tester.widget<IconButton>(
          find.ancestor(
            of: find.byIcon(Icons.arrow_back),
            matching: find.byType(IconButton),
          ),
        );
        expect(backBtn.onPressed, isNull);
        expect(deletedIds, equals([gSmokeInGroup.id, gSmokeUnassigned.id]));

        batchDeleteGate.complete();
        await tester.pump();
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('MapScreen 列表删除抛异常展示红色错误 SnackBar，移动态从列表点开爆点自动取消移动状态并清除提示',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;

      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_map_list_err_move_');
        realIsar = await _openTestIsar(
          tempDir,
          'map_list_err_move_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          title: '列表删错烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.3,
          yRatio: 0.4,
          uniqueId: 'list-err-1',
        )
          ..description = '爆点甲描述'
          ..impactXRatio = 0.7
          ..impactYRatio = 0.5;
        final g2 = Grenade(
          title: '列表切点烟',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.5,
          yRatio: 0.6,
          uniqueId: 'list-err-2',
        )
          ..description = '爆点乙描述'
          ..impactXRatio = 0.8
          ..impactYRatio = 0.7;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putAllSync([g1, g2]);
          for (final g in [g1, g2]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      final prevSettings = globalSettingsService;
      globalSettingsService = _ShowMapListSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);

      var throwOnNextWriteTxn = false;
      final gateIsar = _MapActionGateIsar(
        realIsar,
        onWriteTxn: () async {
          if (throwOnNextWriteTxn) {
            throwOnNextWriteTxn = false;
            throw StateError('simulated map list delete error');
          }
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        expect(find.byType(MapAllGrenadesPanel), findsOneWidget);

        // 1) 缺陷14：在编辑模式点击 MapAllGrenadesPanel 列表删除并确认，写库抛错后捕获并弹出红色错误 SnackBar
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        final delBtnInList = find.descendant(
          of: find.byType(MapAllGrenadesPanel),
          matching: find.byIcon(Icons.delete_outline),
        );
        expect(delBtnInList, findsNWidgets(2));
        await tester.tap(delBtnInList.first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('删除道具'), findsOneWidget);

        throwOnNextWriteTxn = true;
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.textContaining('删除失败:').evaluate().isNotEmpty,
        );
        final errSnack = tester.widget<SnackBar>(find.byType(SnackBar));
        expect(errSnack.backgroundColor, Colors.red);
        expect(find.textContaining('simulated map list delete error'),
            findsOneWidget);
        expect(realIsar.grenades.countSync(), 2);
        ScaffoldMessenger.of(tester.element(find.byType(MapScreen)))
            .clearSnackBars();
        await tester.pump();

        // 2) 缺陷12：切到爆点模式并在底部列表进入某爆点开启「移动爆点」，再从列表点另一爆点自动取消移动态
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(
          find.descendant(
            of: find.byType(MapAllGrenadesPanel),
            matching: find.text('爆点甲描述'),
          ),
        );
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );

        // 保持交互移动激活状态下，直接点击列表另一爆点入口触发 _showClusterBottomSheet
        await tester.tap(
          find.descendant(
            of: find.byType(MapAllGrenadesPanel),
            matching: find.text('爆点乙描述'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await _pumpUntil(
          tester,
          () =>
              find.text('爆点乙描述').evaluate().length >= 2 &&
              find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isEmpty,
        );
        expect(find.text('点击地图新位置以移动爆点，或点击取消'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.runAsync(() async {
          await realIsar.close(deleteFromDisk: false);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });

    testWidgets('GrenadeSelectDeleteScreen 切换地图异步加载期间清空旧列表与勾选并隐藏全选按钮',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap mapA;
      late GameMap mapB;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_sel_del_switch_');
        realIsar = await _openTestIsar(
          tempDir,
          'sel_del_switch_${DateTime.now().microsecondsSinceEpoch}',
        );
        mapA = GameMap(name: 'Mirage', backgroundPath: '');
        mapB = GameMap(name: 'Dust2', backgroundPath: '');
        final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final gA = Grenade(
          title: 'Mirage旧烟',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        final gB = Grenade(
          title: 'Dust2新闪',
          type: GrenadeType.flash,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putAllSync([mapA, mapB]);
          realIsar.mapLayers.putAllSync([layerA, layerB]);
          layerA.map.value = mapA;
          layerB.map.value = mapB;
          layerA.map.saveSync();
          layerB.map.saveSync();
          mapA.layers.add(layerA);
          mapB.layers.add(layerB);
          mapA.layers.saveSync();
          mapB.layers.saveSync();
          realIsar.grenades.putAllSync([gA, gB]);
          gA.layer.value = layerA;
          gB.layer.value = layerB;
          gA.layer.saveSync();
          gB.layer.saveSync();
        });
      });

      Completer<void>? dustLoadGate;
      var dustLoadEntered = false;
      final gateIsar = _SelectDeleteDelayedIsar(
        realIsar,
        onMapLayersLoad: (map) async {
          if (map.name == 'Dust2' && dustLoadGate != null) {
            dustLoadEntered = true;
            await dustLoadGate.future;
          }
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: const GrenadeSelectDeleteScreen(),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('Mirage').evaluate().isNotEmpty,
        );

        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Mirage').last);
        await _pumpUntil(
          tester,
          () => find.text('Mirage旧烟').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('全选'));
        await tester.pump();
        expect(find.text('取消全选'), findsOneWidget);
        expect(find.text('删除选中 (1)'), findsOneWidget);

        // 切图到 Dust2 并挂起异步加载：此时必须立即清空旧 _grenades 与选中项，且隐藏全选按钮
        final gate = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        dustLoadGate = gate;
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Dust2').last);
        await tester.pump();
        await _pumpUntil(tester, () => dustLoadEntered);

        expect(find.text('Mirage旧烟'), findsNothing);
        expect(find.text('删除选中 (1)'), findsNothing);
        expect(find.text('全选'), findsNothing);
        expect(find.text('取消全选'), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);

        // 放行 Dust2 异步加载后展示新图道具与全选按钮
        gate.complete();
        await _pumpUntil(
          tester,
          () => find.text('Dust2新闪').evaluate().isNotEmpty,
        );
        expect(find.text('全选'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'MapScreen 与 ImpactPointPickerScreen 零宽高视口卸载重挂后复位 PhotoViewController 且首帧正常渲染',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_map_picker_reset_');
        realIsar = await _openTestIsar(
          tempDir,
          'map_picker_reset_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'MirageReset', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '复位测试烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.4,
          yRatio: 0.5,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          realIsar.grenades.putSync(grenade);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          grenade.layer.value = layer;
          grenade.layer.saveSync();
        });
      });

      try {
        // 1) MapScreen：放大偏移 -> 零宽高卸载 -> 恢复正常视口首帧即复位
        var viewport = const Size(900, 700);
        late StateSetter rebuildHost;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Align(
                alignment: Alignment.topLeft,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return SizedBox(
                      width: viewport.width,
                      height: viewport.height,
                      child: MapScreen(gameMap: map),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        final mapController = tester
            .widget<PhotoView>(find.byType(PhotoView))
            .controller! as PhotoViewController;
        mapController.scale = 1.6;
        mapController.position = const Offset(25, -20);
        await tester.pump();
        expect(mapController.scale!, greaterThan(1.3));
        expect(mapController.position, isNot(Offset.zero));

        rebuildHost(() => viewport = const Size(400, 0));
        await tester.pump();
        expect(find.byType(PhotoView), findsNothing);

        rebuildHost(() => viewport = const Size(900, 700));
        await tester.pump();
        expect(find.byType(PhotoView), findsOneWidget);
        expect(
          find.byWidgetPredicate(
            (w) => w is CustomPaint && w.painter is ClusterBatchPainter,
          ),
          findsOneWidget,
        );
        expect(mapController.scale ?? 1.0, closeTo(1.0, 1e-4));
        expect(mapController.position, Offset.zero);
        expect(tester.takeException(), isNull);

        // 2) ImpactPointPickerScreen：放大偏移 -> 零宽高卸载 -> 恢复正常视口首帧即复位
        viewport = const Size(900, 700);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Align(
                alignment: Alignment.topLeft,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return SizedBox(
                      width: viewport.width,
                      height: viewport.height,
                      child: ImpactPointPickerScreen(
                        grenadeId: grenade.id,
                        throwX: 0.4,
                        throwY: 0.5,
                        layerId: layer.id,
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.byType(PhotoView).evaluate().isNotEmpty,
        );

        final pickerController = tester
            .widget<PhotoView>(find.byType(PhotoView))
            .controller! as PhotoViewController;
        pickerController.scale = 1.6;
        pickerController.position = const Offset(25, -20);
        await tester.pump();
        expect(pickerController.scale!, greaterThan(1.3));
        expect(pickerController.position, isNot(Offset.zero));

        rebuildHost(() => viewport = const Size(400, 0));
        await tester.pump();
        expect(find.byType(PhotoView), findsNothing);

        rebuildHost(() => viewport = const Size(900, 700));
        await tester.pump();
        expect(find.byType(PhotoView), findsOneWidget);
        expect(pickerController.scale ?? 1.0, closeTo(1.0, 1e-4));
        expect(pickerController.position, Offset.zero);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.runAsync(() async {
          await realIsar.close(deleteFromDisk: false);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });
  });

  group('第十五轮 爆点分组优先级与同步、全组成员绘制及面板交互防误触回归', () {
    testWidgets(
        'loadImpactGroups 在大阈值下保留成员已绑分组并排除他簇占用，MapClusterListPanelContent 监听变更自动刷新',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late MapLayer layer;
      late ImpactGroup gRef;
      late ImpactGroup gOther;
      late ImpactGroup gFreeNear;
      late Grenade gCluster;
      late Grenade gOtherCluster;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_grp_prio_watch_');
        realIsar = await _openTestIsar(
          tempDir,
          'grp_prio_watch_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gRef = ImpactGroup(
          name: '已绑远距组',
          type: GrenadeType.smoke,
          layerId: 1,
          impactXRatio: 0.85,
          impactYRatio: 0.85,
        );
        gOther = ImpactGroup(
          name: '他簇近邻组',
          type: GrenadeType.smoke,
          layerId: 1,
          impactXRatio: 0.34,
          impactYRatio: 0.30,
        );
        gFreeNear = ImpactGroup(
          name: '空闲近邻组',
          type: GrenadeType.smoke,
          layerId: 1,
          impactXRatio: 0.32,
          impactYRatio: 0.30,
        );
        gCluster = Grenade(
          title: '本簇烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.30,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.30
          ..impactYRatio = 0.30;
        gOtherCluster = Grenade(
          title: '他簇烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.70,
          yRatio: 0.70,
        )
          ..impactXRatio = 0.70
          ..impactYRatio = 0.70;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          gRef.layerId = layer.id;
          gOther.layerId = layer.id;
          gFreeNear.layerId = layer.id;
          realIsar.impactGroups.putAllSync([gRef, gOther, gFreeNear]);
          gCluster.impactGroupId = gRef.id;
          gOtherCluster.impactGroupId = gOther.id;
          realIsar.grenades.putAllSync([gCluster, gOtherCluster]);
          for (final g in [gCluster, gOtherCluster]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
      });

      final cluster = GrenadeCluster(
        xRatio: 0.30,
        yRatio: 0.30,
        grenades: [gCluster],
      );

      final loaded = await tester.runAsync(
        () => loadImpactGroups(realIsar, cluster, layer.id, threshold: 0.25),
      );
      expect(loaded!.map((e) => e.name), containsAll(['已绑远距组', '空闲近邻组']));
      expect(loaded.map((e) => e.name), isNot(contains('他簇近邻组')));

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: MapClusterListPanelContent(
                  grenades: [gCluster],
                  cluster: cluster,
                  layerId: layer.id,
                  isEditMode: true,
                  isImpactMode: true,
                  useLegacyMarkers: false,
                  impactClusterThreshold: 0.25,
                  selectedImpactTypeFilter: null,
                  selectedImpactGroupId: null,
                  onClosePanel: () {},
                  onSelectImpactFilter: (_, __) {},
                  onStartMoveCluster: () {},
                  onStartMoveImpactCluster: () {},
                  onCreateGrenadeAtCluster: () {},
                  onTapGrenade: (_) {},
                  onStartMoveSingleGrenade: (_) {},
                  onStartMoveSingleGrenadeImpact: (_) {},
                  onClearWallbangLine: (_, __) async {},
                  onOpenImpactAreaDrawing: (_) async {},
                  onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                  onDeleteGrenadesInBatch: (_) async {},
                  onParentRefresh: () {},
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('已绑远距组').evaluate().isNotEmpty,
        );
        expect(find.text('空闲近邻组'), findsOneWidget);
        expect(find.text('他簇近邻组'), findsNothing);

        // 外部直接改名 ImpactGroup，面板通过 impactGroups.watchLazy 自动刷新到最新名称
        realIsar.writeTxnSync(() {
          gRef.name = '监听同步改名组';
          realIsar.impactGroups.putSync(gRef);
        });
        await _pumpUntil(
          tester,
          () => find.text('监听同步改名组').evaluate().isNotEmpty,
        );
        expect(find.text('监听同步改名组'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('MapScreen 全组绘制同步更新隐藏筛选成员爆点范围，且拖入他簇并入选中簇时刷新保留面板',
        timeout: const Timeout(Duration(seconds: 45)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prevSettings = globalSettingsService;
      globalSettingsService = _DragMoveSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup grp;
      late Grenade gCtVisible;
      late Grenade gTHidden;
      late Grenade gMoveThrow;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_map_grp_merge_');
        realIsar = await _openTestIsar(
          tempDir,
          'map_grp_merge_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grp = ImpactGroup(
          name: '全组烟区',
          type: GrenadeType.smoke,
          layerId: 1,
          impactXRatio: 0.45,
          impactYRatio: 0.30,
        );
        gCtVisible = Grenade(
          title: '可见CT烟',
          type: GrenadeType.smoke,
          team: TeamType.ct,
          xRatio: 0.45,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.45
          ..impactYRatio = 0.30;
        gTHidden = Grenade(
          title: '隐藏T烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.45,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.45
          ..impactYRatio = 0.30;
        gMoveThrow = Grenade(
          title: '拖入同簇烟',
          type: GrenadeType.smoke,
          team: TeamType.ct,
          xRatio: 0.25,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.25
          ..impactYRatio = 0.30;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          grp.layerId = layer.id;
          realIsar.impactGroups.putSync(grp);
          gCtVisible.impactGroupId = grp.id;
          gTHidden.impactGroupId = grp.id;
          realIsar.grenades.putAllSync([gCtVisible, gTHidden, gMoveThrow]);
          for (final g in [gCtVisible, gTHidden, gMoveThrow]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        // 1) 筛选 CT 隐藏 T 阵营成员后，进入爆点模式 + 编辑模式，为全组烟区绘制爆点范围
        await tester.tap(find.text('CT'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.byType(MapThrowClusterMarker).evaluate().length == 2,
        );
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.45,
          0.30,
          () =>
              find.text('全组烟区').evaluate().isNotEmpty &&
              find
                  .text('${mapTypeName(GrenadeType.smoke)} · 1 个投掷点')
                  .evaluate()
                  .isNotEmpty,
        );
        expect(
          find.text('${mapTypeName(GrenadeType.smoke)} · 1 个投掷点'),
          findsOneWidget,
        );

        await tester.tap(find.byTooltip('绘制分组爆点范围'));
        await _pumpUntil(
          tester,
          () => find.text('画笔').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('画笔'));
        await tester.pump();
        final drawCenter = tester.getCenter(
          find.descendant(
            of: find.byType(AreaDrawScreen),
            matching: find.byType(PhotoView),
          ),
        );
        final strokeGesture = await tester.startGesture(drawCenter);
        await strokeGesture.moveBy(const Offset(45, 0));
        await tester.pump();
        await strokeGesture.moveBy(const Offset(45, 0));
        await tester.pump();
        await strokeGesture.up();
        await tester.pump();
        await tester.tap(find.text('保存'));
        await _pumpUntil(
          tester,
          () =>
              find.byType(AreaDrawScreen).evaluate().isEmpty &&
              find.byType(PhotoView).evaluate().length == 1,
        );
        await tester.pump(const Duration(milliseconds: 400));
        await _pumpUntil(
          tester,
          () =>
              (realIsar.grenades.getSync(gTHidden.id)?.impactAreaStrokes ?? '')
                  .isNotEmpty,
        );
        final savedCt = realIsar.grenades.getSync(gCtVisible.id)!;
        final savedHiddenT = realIsar.grenades.getSync(gTHidden.id)!;
        expect(savedCt.impactAreaStrokes, isNotNull);
        expect(savedHiddenT.impactAreaStrokes, savedCt.impactAreaStrokes);

        // 2) 进入自定义分组子视图后，将左侧 (0.25, 0.30) 爆点簇拖入并入选中簇，面板应保持在子视图不踢回主列表并能看到新成员
        await _dismissShortSnackBar(tester);
        expect(find.byType(MapClusterListPanelContent), findsOneWidget);
        await tester.tap(find.text('全组烟区'));
        await _pumpUntil(
          tester,
          () => find.text('可见CT烟').evaluate().isNotEmpty,
        );
        expect(find.byType(MapImpactTypeSelector), findsNothing);

        final markers = tester
            .widgetList<MapImpactClusterMarker>(
                find.byType(MapImpactClusterMarker))
            .toList()
          ..sort((a, b) => a.cluster.xRatio.compareTo(b.cluster.xRatio));
        expect(markers.length, 2);
        final srcPos = tester.getCenter(find.byWidget(markers.first));
        final dstPos = tester.getCenter(find.byWidget(markers.last));
        final drag = await tester.startGesture(srcPos);
        await tester.pump(const Duration(milliseconds: 650));
        await drag.moveTo(dstPos);
        await tester.pump();
        await drag.up();
        await tester.pump(const Duration(milliseconds: 120));
        await _pumpUntil(
          tester,
          () =>
              (realIsar.grenades.getSync(gMoveThrow.id)?.impactXRatio ?? 0.25) >
              0.40,
        );
        await tester.pump(const Duration(milliseconds: 150));
        expect(find.byType(MapClusterListPanelContent), findsOneWidget);
        expect(find.byType(MapImpactTypeSelector), findsNothing);
        expect(find.text('可见CT烟'), findsOneWidget);

        await tester.tap(
          find.descendant(
            of: find.byType(MapClusterListPanelContent),
            matching: find.byIcon(Icons.arrow_back),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('未分类').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('未分类'));
        await _pumpUntil(
          tester,
          () => find.text('拖入同簇烟').evaluate().isNotEmpty,
        );
        expect(find.text('拖入同簇烟'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 25; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'MapAllGrenadesPanel 爆点点击居中画布且无 Material 异常，showTagFilterSheet 排除角色维度',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_map_panel_role_');
        realIsar = await _openTestIsar(
          tempDir,
          'map_panel_role_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '全部列表测试烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.35,
          yRatio: 0.50,
        )
          ..impactXRatio = 0.75
          ..impactYRatio = 0.40;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
        });
        final tagSvc = TagService(realIsar);
        await tagSvc.initializeSystemTags(map.id, map.name);
        // 删除全部非角色系统标签并保留 role 维度标签，验证筛选面板排除 role 后展示空态引导
        final seededTags =
            realIsar.tags.filter().mapIdEqualTo(map.id).findAllSync();
        for (final t in seededTags) {
          if (t.dimension != TagDimension.role) {
            await tagSvc.deleteTag(t.id, deleteRelatedAreas: true);
          }
        }
        realIsar.writeTxnSync(() {
          realIsar.tags.putSync(
            Tag(
              name: '纯道具类型角色标',
              colorValue: 0xFF9C27B0,
              dimension: TagDimension.role,
              mapId: map.id,
              tagUuid: 'role_only_filter_uuid',
            ),
          );
        });
      });

      try {
        // 1) MapAllGrenadesPanel 独立在无外层 Material 下渲染爆点列表无异常且点击触发 onTapImpactCluster
        final panelHeight = ValueNotifier<double>(260);
        final searchCtrl = TextEditingController();
        addTearDown(() {
          panelHeight.dispose();
          searchCtrl.dispose();
        });
        GrenadeCluster? tappedCluster;
        MapLayer? tappedLayer;

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: MapAllGrenadesPanel(
                  isar: realIsar,
                  entries: [(grenade: grenade, layer: layer)],
                  isEditMode: false,
                  currentLayerId: layer.id,
                  isImpactMode: true,
                  useLegacyMarkers: false,
                  panelHeightNotifier: panelHeight,
                  searchController: searchCtrl,
                  searchQuery: '',
                  onSearchQueryChanged: (_) {},
                  onToggleCollapsed: () {},
                  onResize: (_, __) {},
                  onSnapHeight: (_) {},
                  onTapGrenade: (_, __) {},
                  onDeleteGrenade: (_) async {},
                  onTapImpactCluster: (c, l) {
                    tappedCluster = c;
                    tappedLayer = l;
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.textContaining('Default • 1 个道具'), findsOneWidget);
        await tester.tap(find.textContaining('Default • 1 个道具').first);
        await tester.pump();
        expect(tappedCluster, isNotNull);
        expect(tappedLayer?.id, layer.id);
        expect(tester.takeException(), isNull);

        // 2) showTagFilterSheet 排除 TagDimension.role 且无已绘制 MapArea 时展示空态引导文案
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Consumer(
                builder: (ctx, ref, _) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () => showTagFilterSheet(
                      hostContext: ctx,
                      ref: ref,
                      gameMap: map,
                      layerId: layer.id,
                    ),
                    child: const Text('打开标签筛选'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开标签筛选'));
        await _pumpUntil(
          tester,
          () => find.text('暂无标签，点击右上角管理').evaluate().isNotEmpty,
        );
        expect(find.text('暂无标签，点击右上角管理'), findsOneWidget);
        expect(find.text('纯道具类型角色标'), findsNothing);

        Navigator.of(tester.element(find.text('暂无标签，点击右上角管理'))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 300));
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });

    testWidgets('MapScreen 编辑模式长按拖拽点位不被轻点拦截，直接移动且不打开簇面板',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prevSettings = globalSettingsService;
      globalSettingsService = _DragMoveSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_map_longpress_drag_');
        realIsar = await _openTestIsar(
          tempDir,
          'map_longpress_drag_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '长按防误触烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.35,
          yRatio: 0.50,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        final src = _ratioToMapGlobal(tester, 0.35, 0.50);
        final dst = _ratioToMapGlobal(tester, 0.55, 0.50);
        final gesture = await tester.startGesture(src);
        await tester.pump(const Duration(milliseconds: 650));
        await gesture.moveTo(dst);
        await tester.pump();
        await gesture.up();
        await tester.pump();
        await _pumpUntil(
          tester,
          () => (realIsar.grenades.getSync(grenade.id)?.xRatio ?? 0.35) > 0.48,
        );
        expect(find.byType(MapClusterListPanelContent), findsNothing);
        expect(
          realIsar.grenades.getSync(grenade.id)!.xRatio,
          closeTo(0.55, 0.04),
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 25; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('UI-01~UI-03 弹窗筛选、移动防重入与缩放上限一致性回归', () {
    testWidgets(
        'UI-01 MapClusterListPanel 传入过滤后 activeCluster 并在成员 ID 变化时重载分组，消除 0 个投掷点幽灵分组',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup visibleGroup;
      late ImpactGroup hiddenGroup;
      late Grenade gVisible;
      late Grenade gHidden;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_ui01_filter_');
        realIsar = await _openTestIsar(
          tempDir,
          'ui01_filter_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          visibleGroup = ImpactGroup(
            name: '保留分组',
            type: GrenadeType.smoke,
            impactXRatio: 0.45,
            impactYRatio: 0.45,
            layerId: layer.id,
          );
          hiddenGroup = ImpactGroup(
            name: '被筛掉分组',
            type: GrenadeType.smoke,
            impactXRatio: 0.45,
            impactYRatio: 0.45,
            layerId: layer.id,
          );
          await realIsar.impactGroups.putAll([visibleGroup, hiddenGroup]);
          gVisible = Grenade(
            title: '收藏保留烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            isFavorite: true,
            xRatio: 0.25,
            yRatio: 0.25,
          )
            ..impactXRatio = 0.45
            ..impactYRatio = 0.45
            ..impactGroupId = visibleGroup.id;
          gHidden = Grenade(
            title: '非收藏隐藏烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            isFavorite: false,
            xRatio: 0.30,
            yRatio: 0.30,
          )
            ..impactXRatio = 0.45
            ..impactYRatio = 0.45
            ..impactGroupId = hiddenGroup.id;
          await realIsar.grenades.putAll([gVisible, gHidden]);
          for (final g in [gVisible, gHidden]) {
            g.layer.value = layer;
            await g.layer.save();
          }
        });
      });

      try {
        final rawCluster = GrenadeCluster(
          xRatio: 0.45,
          yRatio: 0.45,
          grenades: [gVisible, gHidden],
        );
        int? selectedGroupId;
        int? selectedTypeFilter;
        late StateSetter rebuildHost;
        late BuildContext scopeContext;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) {
                    scopeContext = ctx;
                    return StatefulBuilder(
                      builder: (_, setState) {
                        rebuildHost = setState;
                        return MapClusterListPanel(
                          cluster: rawCluster,
                          layerId: layer.id,
                          isEditMode: false,
                          isImpactMode: true,
                          useLegacyMarkers: false,
                          selectedImpactTypeFilter: selectedTypeFilter,
                          selectedImpactGroupId: selectedGroupId,
                          onClosePanel: () {},
                          onSelectImpactFilter: (gid, tFilter) {
                            setState(() {
                              selectedGroupId = gid;
                              selectedTypeFilter = tFilter;
                            });
                          },
                          onStartMoveCluster: (_) {},
                          onStartMoveImpactCluster: (_) {},
                          onCreateGrenadeAtCluster: (_) {},
                          onTapGrenade: (_) {},
                          onStartMoveSingleGrenade: (_) {},
                          onStartMoveSingleGrenadeImpact: (_) {},
                          onClearWallbangLine: (_, __) async {},
                          onOpenImpactAreaDrawing: (_) async {},
                          onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                          onDeleteGrenadesInBatch: (_) async {},
                          onParentRefresh: () {},
                        );
                      },
                    );
                  },
                ),
              ),
            ),
          ),
        );

        await _pumpUntil(
          tester,
          () =>
              find.text('保留分组').evaluate().isNotEmpty &&
              find.text('被筛掉分组').evaluate().isNotEmpty,
        );
        expect(find.text('保留分组'), findsOneWidget);
        expect(find.text('被筛掉分组'), findsOneWidget);

        // 开启仅看收藏筛选后，rawCluster 质心不变但可见成员缩减为仅 gVisible
        final container = ProviderScope.containerOf(scopeContext);
        container.read(onlyFavoritesProvider.notifier).state = true;
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              selectedGroupId == visibleGroup.id &&
              find.text('收藏保留烟').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('被筛掉分组'), findsNothing);
        expect(find.textContaining('0 个投掷点'), findsNothing);
        expect(find.text('收藏保留烟'), findsOneWidget);
        expect(selectedGroupId, visibleGroup.id);

        // 取消筛选恢复全部成员，应触发重载并重新展示被筛掉分组
        rebuildHost(() {
          selectedGroupId = null;
          selectedTypeFilter = null;
        });
        container.read(onlyFavoritesProvider.notifier).state = false;
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('被筛掉分组').evaluate().isNotEmpty,
        );
        expect(find.text('保留分组'), findsOneWidget);
        expect(find.text('被筛掉分组'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('UI-02 地图移动爆点簇异步持久化期间连击空白处与其他簇均被重入锁忽略且解锁后恢复可用',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup group1;
      late Grenade g1;
      late Grenade g2;
      late Grenade gOther;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_ui02_reentry_');
        realIsar = await _openTestIsar(
          tempDir,
          'ui02_reentry_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          group1 = ImpactGroup(
            name: '移动目标组',
            type: GrenadeType.smoke,
            impactXRatio: 0.30,
            impactYRatio: 0.40,
            layerId: layer.id,
          );
          await realIsar.impactGroups.put(group1);
          g1 = Grenade(
            title: '移动烟1',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.15,
            yRatio: 0.25,
          )
            ..impactXRatio = 0.30
            ..impactYRatio = 0.40
            ..impactGroupId = group1.id;
          g2 = Grenade(
            title: '移动烟2',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.18,
            yRatio: 0.28,
          )
            ..impactXRatio = 0.30
            ..impactYRatio = 0.40
            ..impactGroupId = group1.id;
          gOther = Grenade(
            title: '远处参考闪',
            type: GrenadeType.flash,
            team: TeamType.ct,
            xRatio: 0.78,
            yRatio: 0.78,
          )
            ..impactXRatio = 0.80
            ..impactYRatio = 0.80;
          await realIsar.grenades.putAll([g1, g2, gOther]);
          for (final g in [g1, g2, gOther]) {
            g.layer.value = layer;
            await g.layer.save();
          }
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      var gateWriteTxn = false;
      var gatedWriteCount = 0;
      final writeTxnEntered = Completer<void>();
      final writeTxnGate = Completer<void>();
      final proxyIsar = _MapActionGateIsar(
        realIsar,
        onWriteTxn: () async {
          if (!gateWriteTxn) return;
          gatedWriteCount++;
          if (!writeTxnEntered.isCompleted) writeTxnEntered.complete();
          await writeTxnGate.future;
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.30,
          0.40,
          () => find.text('移动目标组').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('移动目标组'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));

        // 拦截移动爆点写入事务，模拟持久化尚未落盘期间的快速连击
        gateWriteTxn = true;
        await _tapMapAtRatio(tester, 0.50, 0.45);
        await _pumpUntil(tester, () => writeTxnEntered.isCompleted);
        expect(gatedWriteCount, 1);

        // 事务挂起期间先后连击另一空白位置与远处爆点簇，均应被防重入锁忽略
        await _tapMapAtRatio(tester, 0.20, 0.80);
        await _tapMapAtRatio(tester, 0.80, 0.80);
        expect(gatedWriteCount, 1);

        writeTxnGate.complete();
        gateWriteTxn = false;
        await _pumpUntil(
          tester,
          () =>
              (realIsar.grenades.getSync(g1.id)?.impactXRatio ?? 0.30) > 0.45 &&
              find.text('✓ 爆点已移动').evaluate().isNotEmpty,
        );

        final savedG1 = realIsar.grenades.getSync(g1.id)!;
        final savedGroup = realIsar.impactGroups.getSync(group1.id)!;
        expect(savedG1.impactXRatio, closeTo(0.50, 0.03));
        expect(savedG1.impactYRatio, closeTo(0.45, 0.03));
        expect(savedGroup.impactXRatio, closeTo(0.50, 0.03));
        expect(savedGroup.impactYRatio, closeTo(0.45, 0.03));
        await _dismissShortSnackBar(tester);

        // 解锁后点击远处爆点簇应能正常打开其底部面板，验证锁已复位
        await _tapMapAndOpenPanel(
          tester,
          0.80,
          0.80,
          () => find.text('远处参考闪').evaluate().isNotEmpty,
        );
        expect(find.text('远处参考闪'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        if (!writeTxnGate.isCompleted) writeTxnGate.complete();
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'UI-03 ImpactPointPickerScreen 滚轮放大超过 3.0 后拖拽松手不回弹跳回 3.0 且上限统一为 5.0',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_ui03_zoom_');
        realIsar = await _openTestIsar(
          tempDir,
          'ui03_zoom_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '滚轮缩放测试烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.4,
          yRatio: 0.5,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.put(grenade);
          grenade.layer.value = layer;
          await grenade.layer.save();
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: SizedBox(
                width: 900,
                height: 700,
                child: ImpactPointPickerScreen(
                  grenadeId: grenade.id,
                  throwX: 0.4,
                  throwY: 0.5,
                  layerId: layer.id,
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.byType(PhotoView).evaluate().isNotEmpty,
        );

        final photoView = tester.widget<PhotoView>(find.byType(PhotoView));
        expect(photoView.maxScale, PhotoViewComputedScale.covered * 5.0);
        final controller = photoView.controller! as PhotoViewController;
        final pickerCenter = tester.getCenter(find.byType(PhotoView));

        // 连续向上滚动鼠标滚轮，将缩放比例推升至 3.0 以上并验证上限收敛到 5.0
        for (var i = 0; i < 20; i++) {
          await tester.sendEventToBinding(
            PointerScrollEvent(
              position: pickerCenter,
              scrollDelta: const Offset(0, -120),
            ),
          );
        }
        await tester.pump();
        final zoomedScale = controller.scale!;
        expect(zoomedScale, greaterThan(3.5));
        expect(zoomedScale, closeTo(5.0, 0.01));

        // 放大后执行拖拽并松手，验证缩放不会回弹跳回 3.0
        await tester.drag(find.byType(PhotoView), const Offset(60, 40));
        await tester.pumpAndSettle();
        expect(controller.scale!, greaterThan(3.5));
        expect(controller.scale!, closeTo(zoomedScale, 0.05));
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R4-UI-02 底图加载失败兜底回归测试', () {
    testWidgets('R4-UI-02 ImpactPointPickerScreen 底图解码失败时渲染黑色兜底 Container',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r4_ui02_picker_');
        realIsar = await _openTestIsar(
          tempDir,
          'r4_ui02_picker_${DateTime.now().microsecondsSinceEpoch}',
        );
        final brokenPath = p.join(tempDir.path, 'broken_picker_layer.png');
        await File(brokenPath).writeAsString('not-an-image', flush: true);

        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: brokenPath, sortOrder: 0);
        grenade = Grenade(
          title: '底图损坏选点测试烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.4,
          yRatio: 0.5,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.put(grenade);
          grenade.layer.value = layer;
          await grenade.layer.save();
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: SizedBox(
                width: 900,
                height: 700,
                child: ImpactPointPickerScreen(
                  grenadeId: grenade.id,
                  throwX: 0.4,
                  throwY: 0.5,
                  layerId: layer.id,
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.byType(Image).evaluate().isNotEmpty,
        );

        final imageWidget = tester.widget<Image>(find.byType(Image).first);
        expect(imageWidget.errorBuilder, isNotNull);

        final fallbackFinder = find.descendant(
          of: find.byType(Image).first,
          matching: find.byWidgetPredicate(
            (w) => w is Container && w.color == Colors.black,
          ),
        );
        await _pumpUntil(
          tester,
          () => fallbackFinder.evaluate().isNotEmpty,
        );
        expect(fallbackFinder, findsOneWidget);
        expect(tester.getSize(fallbackFinder).width, greaterThan(0));
        expect(tester.getSize(fallbackFinder).height, greaterThan(0));
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R4-UI-02 MapScreen 底图解码失败时渲染灰色兜底 Container',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r4_ui02_map_');
        realIsar = await _openTestIsar(
          tempDir,
          'r4_ui02_map_${DateTime.now().microsecondsSinceEpoch}',
        );
        final brokenPath = p.join(tempDir.path, 'broken_map_layer.png');
        await File(brokenPath).writeAsString('not-an-image', flush: true);

        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: brokenPath, sortOrder: 0);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        final layerImageFinder = find.descendant(
          of: find.byType(PhotoView),
          matching: find.byType(Image),
        );
        expect(layerImageFinder, findsOneWidget);
        final imageWidget = tester.widget<Image>(layerImageFinder);
        expect(imageWidget.errorBuilder, isNotNull);

        final fallbackFinder = find.descendant(
          of: layerImageFinder,
          matching: find.byWidgetPredicate(
            (w) => w is Container && w.color == const Color(0xFF616161),
          ),
        );
        await _pumpUntil(
          tester,
          () => fallbackFinder.evaluate().isNotEmpty,
        );
        expect(fallbackFinder, findsOneWidget);
        expect(tester.getSize(fallbackFinder).width, greaterThan(0));
        expect(tester.getSize(fallbackFinder).height, greaterThan(0));
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('UI-R2-01~UI-R2-02 第二轮修复回归测试', () {
    testWidgets('UI-R2-01 showAddImpactGroupDialog 在筛选隐藏其他分组时仍拦截同语义键新建',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late MapLayer layer;
      late GrenadeCluster filteredCluster;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_ui_r2_01_');
        realIsar = await _openTestIsar(
          tempDir,
          'ui_r2_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        late ImpactGroup visibleGroup;
        late ImpactGroup hiddenGroup;
        late Grenade gVisible;
        late Grenade gHidden;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          visibleGroup = ImpactGroup(
            name: '可见分组',
            type: GrenadeType.smoke,
            impactXRatio: 0.45,
            impactYRatio: 0.45,
            layerId: layer.id,
          );
          hiddenGroup = ImpactGroup(
            name: 'A门烟',
            type: GrenadeType.smoke,
            impactXRatio: 0.45,
            impactYRatio: 0.45,
            layerId: layer.id,
          );
          realIsar.impactGroups.putAllSync([visibleGroup, hiddenGroup]);
          gVisible = Grenade(
            title: '收藏烟',
            type: GrenadeType.smoke,
            isFavorite: true,
            xRatio: 0.25,
            yRatio: 0.25,
          )
            ..impactXRatio = 0.45
            ..impactYRatio = 0.45
            ..impactGroupId = visibleGroup.id;
          gHidden = Grenade(
            title: '被筛掉烟',
            type: GrenadeType.smoke,
            isFavorite: false,
            xRatio: 0.30,
            yRatio: 0.30,
          )
            ..impactXRatio = 0.45
            ..impactYRatio = 0.45
            ..impactGroupId = hiddenGroup.id;
          realIsar.grenades.putAllSync([gVisible, gHidden]);
          for (final g in [gVisible, gHidden]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        // 仅传入通过筛选的成员模拟 activeCluster，确保 hiddenGroup 被 loadImpactGroups 排除
        filteredCluster = GrenadeCluster(
          xRatio: 0.45,
          yRatio: 0.45,
          grenades: [gVisible],
        );
      });

      var onCreatedCount = 0;

      try {
        final loadGroupsResult = await tester.runAsync(
          () => loadImpactGroups(realIsar, filteredCluster, layer.id),
        );
        expect(loadGroupsResult!.map((g) => g.name), ['可见分组']);

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showAddImpactGroupDialog(
                    context: ctx,
                    isar: realIsar,
                    cluster: filteredCluster,
                    layerId: layer.id,
                    setPanelState: (_) {},
                    onCreated: () => onCreatedCount++,
                  ),
                  child: const Text('打开创建分组弹窗'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开创建分组弹窗'));
        await tester.pumpAndSettle();

        await tester.enterText(find.byType(TextField), '  a门烟  ');
        await tester.tap(find.text('创建'));
        await _pumpUntil(
          tester,
          () => find.text('该爆点下分组名称已存在').evaluate().isNotEmpty,
        );
        expect(find.text('该爆点下分组名称已存在'), findsOneWidget);
        expect(onCreatedCount, 0);

        final groupsAfterReject = await tester.runAsync(
          () => realIsar.impactGroups.where().findAll(),
        );
        expect(groupsAfterReject, hasLength(2));

        // 切换不同道具类型后允许创建同名分组
        await tester.tap(find.text('闪光'));
        await tester.pump();
        await tester.tap(find.text('创建'));
        await _pumpUntil(tester, () => onCreatedCount == 1);
        await tester.pumpAndSettle();

        final groupsAfterCreate = await tester.runAsync(
          () => realIsar.impactGroups.where().findAll(),
        );
        expect(groupsAfterCreate, hasLength(3));
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('UI-R2-02 showTagFilterSheet 防双击重弹抽屉且宿主卸载后抽屉操作不抛异常',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Tag customTag;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_ui_r2_02_');
        realIsar = await _openTestIsar(
          tempDir,
          'ui_r2_02_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        customTag = Tag(
          name: 'UI-R2-02测试标签',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.purpose,
          mapId: 0,
          tagUuid: 'ui_r2_02_test_tag',
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          customTag.mapId = map.id;
          realIsar.tags.putSync(customTag);
        });
      });

      final gateCompleter = Completer<void>();
      var gateEnabled = true;
      final gatedIsar = _TagSheetGateIsar(
        realIsar,
        onMapAreasFindAll: () async {
          if (gateEnabled && !gateCompleter.isCompleted) {
            await gateCompleter.future;
          }
        },
      );

      var showHost = true;
      late StateSetter setHostState;
      late BuildContext rootContext;

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Builder(
                builder: (ctx) {
                  rootContext = ctx;
                  return StatefulBuilder(
                    builder: (_, setState) {
                      setHostState = setState;
                      if (!showHost) return const SizedBox.shrink();
                      return Consumer(
                        builder: (hostCtx, ref, _) => Scaffold(
                          body: ElevatedButton(
                            onPressed: () => showTagFilterSheet(
                              hostContext: hostCtx,
                              ref: ref,
                              gameMap: map,
                              layerId: layer.id,
                            ),
                            child: const Text('打开标签筛选'),
                          ),
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          ),
        );

        // 1) 异步查库期间连续双击，仅允许弹出 1 个抽屉
        await tester.tap(find.text('打开标签筛选'));
        await tester.tap(find.text('打开标签筛选'));
        await tester.pump();
        gateCompleter.complete();
        await _pumpUntil(
          tester,
          () => find.text('UI-R2-02测试标签').evaluate().isNotEmpty,
        );
        expect(find.text('标签筛选'), findsOneWidget);

        Navigator.of(tester.element(find.text('标签筛选'))).pop();
        await tester.pumpAndSettle();
        expect(find.text('标签筛选'), findsNothing);

        // 2) 抽屉开启期间宿主卸载后，点击标签/清除/管理区域/管理标签均安全收起且不抛异常
        gateEnabled = false;
        final container = ProviderScope.containerOf(rootContext);
        final tagFilterSub =
            container.listen(selectedTagIdsProvider, (_, __) {});
        addTearDown(tagFilterSub.close);

        Future<void> openSheetAndUnmountHost() async {
          container.read(selectedTagIdsProvider.notifier).state = {
            customTag.id,
          };
          await tester.tap(find.text('打开标签筛选'));
          await _pumpUntil(
            tester,
            () => find.text('UI-R2-02测试标签').evaluate().isNotEmpty,
          );
          await tester.pumpAndSettle();
          setHostState(() => showHost = false);
          await tester.pump();
        }

        Future<void> remountHost() async {
          setHostState(() => showHost = true);
          await tester.pumpAndSettle();
        }

        // 点击标签勾选
        await openSheetAndUnmountHost();
        await tester.ensureVisible(find.text('UI-R2-02测试标签'));
        await tester.pump();
        await tester.tap(find.text('UI-R2-02测试标签'));
        await tester.pumpAndSettle();
        expect(find.text('标签筛选'), findsNothing);
        expect(container.read(selectedTagIdsProvider), {customTag.id});
        expect(tester.takeException(), isNull);

        // 点击清除
        await remountHost();
        await openSheetAndUnmountHost();
        await tester.tap(find.text('清除'));
        await tester.pumpAndSettle();
        expect(find.text('标签筛选'), findsNothing);
        expect(container.read(selectedTagIdsProvider), {customTag.id});
        expect(tester.takeException(), isNull);

        // 点击管理区域
        await remountHost();
        await openSheetAndUnmountHost();
        await tester.tap(find.byTooltip('管理区域'));
        await tester.pumpAndSettle();
        expect(find.text('标签筛选'), findsNothing);
        expect(tester.takeException(), isNull);

        // 点击管理标签
        await remountHost();
        await openSheetAndUnmountHost();
        await tester.tap(find.byTooltip('管理标签'));
        await tester.pumpAndSettle();
        expect(find.text('标签筛选'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        if (!gateCompleter.isCompleted) {
          gateCompleter.complete();
        }
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('第三轮地图标签同步与面板布局回归', () {
    testWidgets(
        'AreaService.deleteArea(deleteTag: false) 删光区域后同步剔除 selectedTagIdsProvider 并失效 tagMatchedGrenadeIdsProvider',
        timeout: const Timeout(Duration(seconds: 45)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gIn;
      late Grenade gOut;
      late Tag areaTag;
      late MapArea area;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r3_area_tag_prune_');
        realIsar = await _openTestIsar(tempDir, 'r3_area_tag_prune');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gIn = Grenade(
          title: '区域内烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        gOut = Grenade(
          title: '区域外闪',
          type: GrenadeType.flash,
          xRatio: 0.6,
          yRatio: 0.6,
        );
        areaTag = Tag(
          name: '默认A区',
          colorValue: 0xFFE53935,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: 0,
          tagUuid: 'default_a_area_uuid',
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putAllSync([gIn, gOut]);
          for (final g in [gIn, gOut]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
          areaTag.mapId = map.id;
          realIsar.tags.putSync(areaTag);
          realIsar.grenadeTags.putSync(
            GrenadeTag(grenadeId: gIn.id, tagId: areaTag.id),
          );
          area = MapArea(
            name: areaTag.name,
            colorValue: areaTag.colorValue,
            strokes: '[]',
            mapId: map.id,
            layerId: layer.id,
            tagId: areaTag.id,
            createdAt: DateTime(2026, 1, 1),
          );
          realIsar.mapAreas.putSync(area);
        });
      });

      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      try {
        // 1) 验证 grenadeTagRevisionProvider 与 tagMatchedGrenadeIdsProvider 联动
        late WidgetRef probeRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: Consumer(
              builder: (_, ref, __) {
                probeRef = ref;
                ref.watch(tagMatchedGrenadeIdsProvider);
                return const SizedBox.shrink();
              },
            ),
          ),
        );
        await tester.pump();

        probeRef.read(selectedTagIdsProvider.notifier).state = {areaTag.id};
        await _pumpUntil(
          tester,
          () =>
              probeRef.read(tagMatchedGrenadeIdsProvider).value?.contains(
                    gIn.id,
                  ) ==
              true,
        );
        expect(probeRef.read(tagMatchedGrenadeIdsProvider).value, {gIn.id});

        await tester.runAsync(
          () => AreaService(realIsar).deleteArea(area, deleteTag: false),
        );
        await _pumpUntil(tester, () {
          final v = probeRef.read(tagMatchedGrenadeIdsProvider);
          return v.hasValue && v.value == null;
        });
        expect(probeRef.read(tagMatchedGrenadeIdsProvider).value, isNull);
        expect(realIsar.tags.getSync(areaTag.id), isNotNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        // 2) 重建区域并在 MapScreen 中验证删除后自动剔除 selectedTagIdsProvider
        late MapArea area2;
        await tester.runAsync(() async {
          area2 = MapArea(
            name: areaTag.name,
            colorValue: areaTag.colorValue,
            strokes: '[]',
            mapId: map.id,
            layerId: layer.id,
            tagId: areaTag.id,
            createdAt: DateTime(2026, 1, 2),
          );
          await realIsar.writeTxn(() async => realIsar.mapAreas.put(area2));
        });

        late WidgetRef screenRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Consumer(
                builder: (_, ref, __) {
                  screenRef = ref;
                  return MapScreen(gameMap: map);
                },
              ),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        screenRef.read(selectedTagIdsProvider.notifier).state = {areaTag.id};
        await _pumpUntil(
          tester,
          () => screenRef.read(tagMatchedGrenadeIdsProvider).value?.length == 1,
        );
        expect(screenRef.read(selectedTagIdsProvider), {areaTag.id});

        await tester.runAsync(
          () => AreaService(realIsar).deleteArea(area2, deleteTag: false),
        );
        await _pumpUntil(
          tester,
          () => screenRef.read(selectedTagIdsProvider).isEmpty,
        );
        expect(screenRef.read(selectedTagIdsProvider), isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 25; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('MapAllGrenadesPanel 从折叠态点击展开至默认高度与折回过程动画逐帧零溢出',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late MapLayer layer;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r3_panel_anim_');
        realIsar = await _openTestIsar(tempDir, 'r3_panel_anim');
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '展开动画测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
        });
      });

      final panelHeight =
          ValueNotifier<double>(MapAllGrenadesPanel.collapsedHeight);
      final searchCtrl = TextEditingController();
      addTearDown(() {
        panelHeight.dispose();
        searchCtrl.dispose();
      });

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: MapAllGrenadesPanel(
                  isar: realIsar,
                  entries: [(grenade: grenade, layer: layer)],
                  isEditMode: false,
                  currentLayerId: layer.id,
                  isImpactMode: false,
                  useLegacyMarkers: false,
                  panelHeightNotifier: panelHeight,
                  searchController: searchCtrl,
                  searchQuery: '',
                  onSearchQueryChanged: (_) {},
                  onToggleCollapsed: () {
                    panelHeight.value = panelHeight.value <
                            MapAllGrenadesPanel.minExpandedHeight
                        ? MapAllGrenadesPanel.defaultHeight
                        : MapAllGrenadesPanel.collapsedHeight;
                  },
                  onResize: (_, __) {},
                  onSnapHeight: (_) {},
                  onTapGrenade: (_, __) {},
                  onDeleteGrenade: (_) async {},
                  onTapImpactCluster: (_, __) {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(TextField), findsNothing);

        // 点击展开按钮并在 160ms 动画全过程逐帧校验无 RenderFlex overflow
        await tester.tap(find.byTooltip('展开列表'));
        for (var i = 0; i < 15; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          expect(tester.takeException(), isNull);
        }

        expect(find.byType(TextField), findsOneWidget);
        expect(find.text('展开动画测试烟'), findsOneWidget);
        expect(
          tester.getSize(find.byType(MapAllGrenadesPanel)).height,
          closeTo(MapAllGrenadesPanel.defaultHeight, 0.5),
        );

        // 再次点击折叠并逐帧校验无异常
        await tester.tap(find.byTooltip('折叠列表'));
        for (var i = 0; i < 15; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          expect(tester.takeException(), isNull);
        }
        expect(find.byType(TextField), findsNothing);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('MapClusterListPanelContent 窄屏编辑态下超长分组名与单爆点描述标题省略且零溢出',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late MapLayer layer;
      late ImpactGroup longGroup;
      late Grenade gInGroup;
      late Grenade gSingleLong;

      const longGroupName = '这是一个非常非常长用于验证窄屏编辑态不会发生右侧溢出的爆点分组名称_1234567890';
      const longSingleDesc = '这是一个非常非常长用于验证窄屏编辑态下单个爆点描述标题优雅省略且绝不右侧溢出的文案';

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r3_cluster_title_');
        realIsar = await _openTestIsar(tempDir, 'r3_cluster_title');
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        longGroup = ImpactGroup(
          name: longGroupName,
          type: GrenadeType.smoke,
          layerId: 1,
          impactXRatio: 0.4,
          impactYRatio: 0.4,
        );
        gInGroup = Grenade(
          title: '组内烟雾',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
        )
          ..impactXRatio = 0.4
          ..impactYRatio = 0.4;
        gSingleLong = Grenade(
          title: '单爆点烟雾',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        )
          ..description = longSingleDesc
          ..impactXRatio = 0.7
          ..impactYRatio = 0.7;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          longGroup.layerId = layer.id;
          realIsar.impactGroups.putSync(longGroup);
          gInGroup.impactGroupId = longGroup.id;
          realIsar.grenades.putAllSync([gInGroup, gSingleLong]);
          for (final g in [gInGroup, gSingleLong]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
      });

      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      try {
        // 1) 自定义分组超长名称 + 编辑模式窄屏
        final groupCluster = GrenadeCluster(
          xRatio: 0.4,
          yRatio: 0.4,
          grenades: [gInGroup],
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: MapClusterListPanelContent(
                    grenades: [gInGroup],
                    cluster: groupCluster,
                    layerId: layer.id,
                    isEditMode: true,
                    isImpactMode: true,
                    useLegacyMarkers: false,
                    impactClusterThreshold: 0.25,
                    selectedImpactGroupId: longGroup.id,
                    selectedImpactTypeFilter: null,
                    onSelectImpactFilter: (_, __) {},
                    onClosePanel: () {},
                    onParentRefresh: () {},
                    onDeleteGrenadesInBatch: (_) async {},
                    onStartMoveCluster: () {},
                    onStartMoveImpactCluster: () {},
                    onStartMoveSingleGrenade: (_) {},
                    onStartMoveSingleGrenadeImpact: (_) {},
                    onCreateGrenadeAtCluster: () {},
                    onTapGrenade: (_) {},
                    onClearWallbangLine: (_, __) async {},
                    onOpenImpactAreaDrawing: (_) async {},
                    onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                  ),
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('$longGroupName (1)').evaluate().isNotEmpty,
        );
        expect(tester.takeException(), isNull);
        final groupTitleWidget =
            tester.widget<Text>(find.text('$longGroupName (1)'));
        expect(groupTitleWidget.maxLines, 1);
        expect(groupTitleWidget.overflow, TextOverflow.ellipsis);
        expect(find.byTooltip('重命名'), findsOneWidget);

        // 2) 单爆点超长描述 + 编辑模式窄屏
        final singleCluster = GrenadeCluster(
          xRatio: 0.7,
          yRatio: 0.7,
          grenades: [gSingleLong],
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: MapClusterListPanelContent(
                    grenades: [gSingleLong],
                    cluster: singleCluster,
                    layerId: layer.id,
                    isEditMode: true,
                    isImpactMode: true,
                    useLegacyMarkers: false,
                    impactClusterThreshold: 0.25,
                    selectedImpactGroupId: null,
                    selectedImpactTypeFilter: null,
                    onSelectImpactFilter: (_, __) {},
                    onClosePanel: () {},
                    onParentRefresh: () {},
                    onDeleteGrenadesInBatch: (_) async {},
                    onStartMoveCluster: () {},
                    onStartMoveImpactCluster: () {},
                    onStartMoveSingleGrenade: (_) {},
                    onStartMoveSingleGrenadeImpact: (_) {},
                    onCreateGrenadeAtCluster: () {},
                    onTapGrenade: (_) {},
                    onClearWallbangLine: (_, __) async {},
                    onOpenImpactAreaDrawing: (_) async {},
                    onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                  ),
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text(longSingleDesc).evaluate().isNotEmpty,
        );
        expect(tester.takeException(), isNull);
        final singleTitleWidget =
            tester.widget<Text>(find.text(longSingleDesc));
        expect(singleTitleWidget.maxLines, 1);
        expect(singleTitleWidget.overflow, TextOverflow.ellipsis);
        expect(find.byTooltip('重命名'), findsOneWidget);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R6-UI-01 MapAppBarTitle 长地图名布局回归测试', () {
    testWidgets('移动端 360px 与桌面端 380px 下超长地图名省略截断且搜索框保留可点击宽度', (tester) async {
      final tempDir = await tester
          .runAsync(() => Directory.systemTemp.createTemp('r6ui01_long_'));
      final isar = await tester.runAsync(
        () => _openTestIsar(tempDir!, 'r6_ui_01_long_${tempDir.path.hashCode}'),
      );
      try {
        const longMapName =
            'SuperLongCustomCommunityWorkshopMapName_ForOverflowRegressionCheck_0123456789';
        final gameMap = GameMap(
          name: longMapName,
          backgroundPath: '',
          iconPath: '',
        )..id = 1;

        Future<void> verifyViewport({
          required Size surfaceSize,
          required bool isMobile,
          required String queryText,
        }) async {
          tester.view.physicalSize = surfaceSize;
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                appBar: AppBar(
                  leading: isMobile ? const BackButton() : null,
                  titleSpacing: 0,
                  title: MapAppBarTitle(
                    gameMap: gameMap,
                    isMobile: isMobile,
                    allMapGrenades: const [],
                    isar: isar!,
                    onSearchResultSelected: (_) {},
                  ),
                  actions: isMobile ? const [SizedBox(width: 84)] : null,
                ),
                body: const SizedBox.shrink(),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);

          final titleFinder = find.text(longMapName);
          expect(titleFinder, findsOneWidget);
          final titleWidget = tester.widget<Text>(titleFinder);
          expect(titleWidget.maxLines, 1);
          expect(titleWidget.overflow, TextOverflow.ellipsis);

          final titleSize = tester.getSize(titleFinder);
          expect(titleSize.width, lessThanOrEqualTo(isMobile ? 110.0 : 160.0));

          final fieldFinder = find.byType(TextField);
          expect(fieldFinder, findsOneWidget);
          final fieldSize = tester.getSize(fieldFinder);
          expect(fieldSize.width, greaterThanOrEqualTo(48.0));

          if (!isMobile) {
            final capsuleFinder = find.descendant(
              of: find.byType(MapAppBarTitle),
              matching: find.byWidgetPredicate(
                (w) => w is Container && w.decoration is BoxDecoration,
              ),
            );
            expect(tester.getSize(capsuleFinder).width, 380.0);
          }

          await tester.tap(fieldFinder);
          await tester.enterText(fieldFinder, queryText);
          await tester.pump();
          expect(tester.takeException(), isNull);
          expect(
            tester.widget<TextField>(fieldFinder).controller?.text,
            queryText,
          );
        }

        addTearDown(tester.view.reset);
        await verifyViewport(
          surfaceSize: const Size(360, 800),
          isMobile: true,
          queryText: 'A烟',
        );
        await verifyViewport(
          surfaceSize: const Size(800, 600),
          isMobile: false,
          queryText: 'B闪',
        );
      } finally {
        await _closeTestIsarSafely(tester, isar!, tempDir!);
      }
    });

    testWidgets('常规短地图名下搜索框占用全部剩余宽度而非半幅退化', (tester) async {
      final tempDir = await tester
          .runAsync(() => Directory.systemTemp.createTemp('r6ui01_short_'));
      final isar = await tester.runAsync(
        () =>
            _openTestIsar(tempDir!, 'r6_ui_01_short_${tempDir.path.hashCode}'),
      );
      try {
        Future<void> verifyShortName({
          required String mapName,
          required Size surfaceSize,
          required bool isMobile,
          bool withAppBarChrome = true,
        }) async {
          tester.view.physicalSize = surfaceSize;
          tester.view.devicePixelRatio = 1.0;

          final gameMap = GameMap(
            name: mapName,
            backgroundPath: '',
            iconPath: '',
          )..id = 2;

          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                appBar: AppBar(
                  automaticallyImplyLeading: withAppBarChrome && isMobile,
                  leading:
                      withAppBarChrome && isMobile ? const BackButton() : null,
                  titleSpacing: 0,
                  title: MapAppBarTitle(
                    gameMap: gameMap,
                    isMobile: isMobile,
                    allMapGrenades: const [],
                    isar: isar!,
                    onSearchResultSelected: (_) {},
                  ),
                  actions: withAppBarChrome && isMobile
                      ? const [SizedBox(width: 84)]
                      : null,
                ),
                body: const SizedBox.shrink(),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);

          final capsuleFinder = find.descendant(
            of: find.byType(MapAppBarTitle),
            matching: find.byWidgetPredicate(
              (w) => w is Container && w.decoration is BoxDecoration,
            ),
          );
          final capsuleWidth = tester.getSize(capsuleFinder).width;
          // 扣除胶囊左右 padding(22) 与固定元素(39)共 61px，验证搜索框占用全部剩余宽度
          final titleWidth = tester.getSize(find.text(mapName)).width;
          final fieldWidth = tester.getSize(find.byType(TextField)).width;
          final expectedFieldWidth = capsuleWidth - 61.0 - titleWidth;
          expect(fieldWidth, closeTo(expectedFieldWidth, 0.5));
          expect(fieldWidth, greaterThan((capsuleWidth - 61.0) * 0.5));
        }

        addTearDown(tester.view.reset);
        await verifyShortName(
          mapName: 'Nuke',
          surfaceSize: const Size(360, 800),
          isMobile: true,
        );
        await verifyShortName(
          mapName: 'Mirage',
          surfaceSize: const Size(360, 800),
          isMobile: true,
          withAppBarChrome: false,
        );
        await verifyShortName(
          mapName: 'Mirage',
          surfaceSize: const Size(800, 600),
          isMobile: false,
        );
      } finally {
        await _closeTestIsarSafely(tester, isar!, tempDir!);
      }
    });
  });

  group('R8 MAP-01..06 地图状态机与爆点分组弹窗回归测试', () {
    testWidgets('MAP-01 筛选条件使正在移动的单颗道具或摇杆微调簇不可见时立即取消移动态并关闭摇杆面板',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prevSettings = globalSettingsService;
      globalSettingsService = _LongPressCreateJoystickSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);
      SharedPreferences.setMockInitialValues({
        'joystick_opacity': 0.8,
        'joystick_speed': 3,
      });
      addTearDown(() => SharedPreferences.setMockInitialValues({}));

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gSmokeT;
      late Grenade gFlashCt;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r8_map01_');
        isar =
            await _openTestIsar(tempDir, 'r8_map01_${tempDir.path.hashCode}');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gSmokeT = Grenade(
          title: 'T方烟雾',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.30,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.70
          ..impactYRatio = 0.70;
        gFlashCt = Grenade(
          title: 'CT方闪光',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.80,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.85
          ..impactYRatio = 0.75;
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([gSmokeT, gFlashCt]);
          for (final g in [gSmokeT, gFlashCt]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 1) 单颗投掷点移动态下筛选过滤掉当前道具，自动退出移动态
        await _tapMapAndOpenPanel(
          tester,
          0.30,
          0.30,
          () => find.text('T方烟雾').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动投掷点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图移动道具「T方烟雾」').evaluate().isNotEmpty,
        );

        await tester.tap(find.text('CT'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图移动道具「T方烟雾」').evaluate().isEmpty,
        );

        await _tapMapAtRatio(tester, 0.50, 0.50);
        await tester.pump(const Duration(milliseconds: 200));
        expect(isar.grenades.getSync(gSmokeT.id)!.xRatio, closeTo(0.30, 1e-6));

        // 2) 摇杆微调态下筛选过滤掉目标簇，自动关闭摇杆面板且不改坐标
        await tester.tap(find.text('全部'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.byType(CustomPaint).evaluate().isNotEmpty,
        );

        final longPress =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.30, 0.30));
        await tester.pump(const Duration(milliseconds: 650));
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await longPress.up();
        await tester.pump(const Duration(milliseconds: 100));

        final container = ProviderScope.containerOf(
          tester.element(find.byType(MapScreen)),
        );
        container.read(teamFilterProvider.notifier).state = TeamType.ct;
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isEmpty,
        );
        await tester.pump(const Duration(milliseconds: 150));
        expect(isar.grenades.getSync(gSmokeT.id)!.xRatio, closeTo(0.30, 1e-6));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('MAP-02 移动爆点子簇仅隐藏子簇成员，且整簇与单人原簇点击穿透更新坐标',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      // 1) buildMapMarkerOverlayWidgets 移动子簇时保留同坐标未移动成员
      final gSubMoving = _makeGrenade(
        id: 201,
        xRatio: 0.20,
        yRatio: 0.20,
        type: GrenadeType.smoke,
        impactXRatio: 0.50,
        impactYRatio: 0.50,
      );
      final gStayUnmoved = _makeGrenade(
        id: 202,
        xRatio: 0.25,
        yRatio: 0.25,
        type: GrenadeType.flash,
        impactXRatio: 0.50,
        impactYRatio: 0.50,
      );
      final batchedTick = ValueNotifier<int>(0);
      addTearDown(batchedTick.dispose);
      List<GrenadeCluster> capturedBatchClusters = const [];

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) {
                  final widgets = buildMapMarkerOverlayWidgets(
                    context: ctx,
                    list: [gSubMoving, gStayUnmoved],
                    constraints:
                        const BoxConstraints(maxWidth: 600, maxHeight: 600),
                    scale: 1.0,
                    markerScale: 1.0,
                    imageBounds: (
                      width: 600,
                      height: 600,
                      offsetX: 0,
                      offsetY: 0
                    ),
                    visibleRatioRect: (left: 0, top: 0, right: 1, bottom: 1),
                    pointCullMarginX: 0.1,
                    pointCullMarginY: 0.1,
                    lineCullMarginX: 0.1,
                    lineCullMarginY: 0.1,
                    isEditMode: true,
                    isImpactMode: true,
                    useLegacyMarkers: false,
                    currentLayerId: 1,
                    spawnPartition: (
                      occupiedKeys: const <String>{},
                      regularGrenades: [gSubMoving, gStayUnmoved],
                      spawnEntries: const [],
                    ),
                    selectedClusterForImpact: null,
                    selectedImpactTypeFilter: null,
                    selectedImpactGroupId: null,
                    draggingCluster: null,
                    joystickCluster: null,
                    draggingImpactCluster: GrenadeCluster(
                      xRatio: 0.50,
                      yRatio: 0.50,
                      grenades: [gSubMoving],
                    ),
                    joystickImpactCluster: null,
                    isBatchedClusterLongPressDragActive: false,
                    frozenThrowBatchClusters: null,
                    frozenImpactBatchClusters: null,
                    batchedDragVisualTick: batchedTick,
                    grenadeTypePictures: const {},
                    adaptiveClusterThreshold: 0.02,
                    getThrowClusters: (items, {required threshold}) => const [],
                    getImpactClusters: (items, {required threshold}) =>
                        clusterGrenadesByImpact(items, threshold: threshold),
                    buildImpactClusterWidget: (cluster, _) =>
                        const SizedBox.shrink(),
                    buildThrowClusterWidget: (cluster, _) =>
                        const SizedBox.shrink(),
                    setBatchState: ({
                      required tapClusters,
                      required paintClusters,
                      required enableHitTest,
                      required clustersAreImpact,
                    }) {
                      capturedBatchClusters = tapClusters;
                    },
                  );
                  return Stack(children: widgets);
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(capturedBatchClusters, hasLength(1));
      expect(
        capturedBatchClusters.first.grenades.map((g) => g.id).toList(),
        equals([gStayUnmoved.id]),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      // 2) MapScreen 端到端：整簇/单人原簇点击原命中圈内按点击坐标更新，多成员簇仍拦合并
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final prevSettings = globalSettingsService;
      globalSettingsService = _LongPressCreateDragSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gSolo;
      late Grenade gPair1;
      late Grenade gPair2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r8_map02_');
        isar =
            await _openTestIsar(tempDir, 'r8_map02_${tempDir.path.hashCode}');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gSolo = Grenade(
          title: '单人微调烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.30,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.70
          ..impactYRatio = 0.70;
        gPair1 = Grenade(
          title: '双人甲',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.80,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.85
          ..impactYRatio = 0.75;
        gPair2 = Grenade(
          title: '双人乙',
          type: GrenadeType.he,
          team: TeamType.ct,
          xRatio: 0.80,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.85
          ..impactYRatio = 0.75;
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([gSolo, gPair1, gPair2]);
          for (final g in [gSolo, gPair1, gPair2]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 单颗投掷点移动点击单人原簇命中圈内微调坐标，直接按点击坐标更新
        await _tapMapAndOpenPanel(
          tester,
          0.30,
          0.30,
          () => find.text('单人微调烟').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动投掷点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图移动道具「单人微调烟」').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.306, 0.304);
        await _pumpUntil(
          tester,
          () =>
              (isar.grenades.getSync(gSolo.id)?.xRatio ?? 0) > 0.304 &&
              find.text('✓ 道具位置已更新').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);
        expect(find.text('不能合并到自己所在的点位'), findsNothing);
        expect(isar.grenades.getSync(gSolo.id)!.xRatio, closeTo(0.306, 0.002));

        // 整簇移动整体时点击自身簇坐标可透传更新
        await _pumpUntil(
          tester,
          () => find.byTooltip('移动整体').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动整体'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动点位，或点击取消').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.312, 0.308);
        await _pumpUntil(
          tester,
          () =>
              (isar.grenades.getSync(gSolo.id)?.xRatio ?? 0) > 0.310 &&
              find.text('✓ 点位已移动').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 双人簇中单颗移动点击自己所属的多人原簇仍提示不能合并到自己所在点位
        await _tapMapAndOpenPanel(
          tester,
          0.80,
          0.30,
          () => find.text('双人甲').evaluate().isNotEmpty,
        );
        final pair1Tile = find.ancestor(
          of: find.text('双人甲'),
          matching: find.byType(ListTile),
        );
        await tester.tap(
          find.descendant(
            of: pair1Tile,
            matching: find.byTooltip('移动投掷点'),
          ),
        );
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图移动道具「双人甲」').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));
        ScaffoldMessenger.of(tester.element(find.byType(MapScreen)))
            .hideCurrentSnackBar();
        await tester.pump(const Duration(milliseconds: 300));
        await _tapMapAtRatio(tester, 0.80, 0.30);
        await _pumpUntil(
          tester,
          () => find.text('不能合并到自己所在的点位').evaluate().isNotEmpty,
        );
        expect(find.text('不能合并到自己所在的点位'), findsOneWidget);
        await _dismissShortSnackBar(tester);

        // 切至爆点模式验证单颗爆点移动点击单人原爆点簇微调与整爆点移动穿透
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.70,
          0.70,
          () => find.byTooltip('设置/移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('设置/移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图移动爆点「单人微调烟」').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.706, 0.704);
        await _pumpUntil(
          tester,
          () =>
              (isar.grenades.getSync(gSolo.id)?.impactXRatio ?? 0) > 0.704 &&
              find.text('✓ 爆点位置已更新').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);
        expect(
          isar.grenades.getSync(gSolo.id)!.impactXRatio,
          closeTo(0.706, 0.002),
        );

        await _pumpUntil(
          tester,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.712, 0.708);
        await _pumpUntil(
          tester,
          () =>
              (isar.grenades.getSync(gSolo.id)?.impactXRatio ?? 0) > 0.710 &&
              find.text('✓ 爆点已移动').evaluate().isNotEmpty,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('MAP-03 投掷点与爆点簇移动落盘前校验零距离重合拒存并弹出提示',
        timeout: const Timeout(Duration(seconds: 45)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final prevSettings = globalSettingsService;
      globalSettingsService = _LongPressCreateDragSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gTarget;
      late Grenade gMergeHost;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r8_map03_');
        isar =
            await _openTestIsar(tempDir, 'r8_map03_${tempDir.path.hashCode}');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gTarget = Grenade(
          title: '拒存目标烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.30,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.60
          ..impactYRatio = 0.60;
        gMergeHost = Grenade(
          title: '宿主流星闪',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.60,
          yRatio: 0.60,
        )
          ..impactXRatio = 0.85
          ..impactYRatio = 0.85;
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([gTarget, gMergeHost]);
          for (final g in [gTarget, gMergeHost]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 1) 点击合并投掷点至自身爆点所在的宿主簇，拒绝保存
        await _tapMapAndOpenPanel(
          tester,
          0.30,
          0.30,
          () => find.text('拒存目标烟').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动整体'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动点位，或点击取消').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.60, 0.60);
        await _pumpUntil(
          tester,
          () => find.text('投掷点不能与爆点重合，请选择其他位置').evaluate().isNotEmpty,
        );
        expect(isar.grenades.getSync(gTarget.id)!.xRatio, closeTo(0.30, 1e-6));
        await _dismissShortSnackBar(tester);

        // 2) 长按拖拽投掷点簇至自身爆点坐标，拒绝保存并回弹
        final dragThrow =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.30, 0.30));
        await tester.pump(const Duration(milliseconds: 650));
        await dragThrow.moveTo(_ratioToMapGlobal(tester, 0.60, 0.60));
        await tester.pump(const Duration(milliseconds: 100));
        await dragThrow.up();
        await _pumpUntil(
          tester,
          () => find.text('投掷点不能与爆点重合，请选择其他位置').evaluate().isNotEmpty,
        );
        expect(isar.grenades.getSync(gTarget.id)!.xRatio, closeTo(0.30, 1e-6));
        await _dismissShortSnackBar(tester);

        // 3) 爆点模式下点击移动爆点簇至自身投掷点坐标，拒绝保存
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.60,
          0.60,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.30, 0.30);
        await _pumpUntil(
          tester,
          () => find.text('爆点不能与投掷点重合，请选择其他位置').evaluate().isNotEmpty,
        );
        expect(
          isar.grenades.getSync(gTarget.id)!.impactXRatio,
          closeTo(0.60, 1e-6),
        );
        await _dismissShortSnackBar(tester);

        // 4) 长按拖拽爆点簇至自身投掷点坐标，拒绝保存
        final dragImpact =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.60, 0.60));
        await tester.pump(const Duration(milliseconds: 650));
        await dragImpact.moveTo(_ratioToMapGlobal(tester, 0.30, 0.30));
        await tester.pump(const Duration(milliseconds: 100));
        await dragImpact.up();
        await _pumpUntil(
          tester,
          () => find.text('爆点不能与投掷点重合，请选择其他位置').evaluate().isNotEmpty,
        );
        expect(
          isar.grenades.getSync(gTarget.id)!.impactXRatio,
          closeTo(0.60, 1e-6),
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('MAP-03 摇杆微调投掷点与爆点簇确认时零距离重合拒存并弹出提示',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prevSettings = globalSettingsService;
      globalSettingsService = _LongPressCreateJoystickSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);
      SharedPreferences.setMockInitialValues({
        'joystick_opacity': 0.8,
        'joystick_speed': 5,
      });
      addTearDown(() => SharedPreferences.setMockInitialValues({}));

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gClose;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r8_map03_joy_');
        isar = await _openTestIsar(
            tempDir, 'r8_map03_joy_${tempDir.path.hashCode}');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        // 投掷点距爆点极近，单步摇杆右移即可落在对端坐标上触发拒存校验
        gClose = Grenade(
          title: '摇杆重合烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.4975,
          yRatio: 0.50,
        )
          ..impactXRatio = 0.50
          ..impactYRatio = 0.50;
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(gClose);
          gClose.layer.value = layer;
          gClose.layer.saveSync();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 1) 摇杆移动投掷点向右 1 步（0.0025）重合爆点 (0.50, 0.50)
        final joyThrow =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.4975, 0.50));
        await tester.pump(const Duration(milliseconds: 650));
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await joyThrow.up();
        await tester.pump(const Duration(milliseconds: 350));

        final padWidget = tester.widget<JoystickPad>(find.byType(JoystickPad));
        padWidget.onMove(const Offset(1, 0));
        await tester.pump();

        await tester.tap(find.text('确认'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.byType(JoystickBottomSheet).evaluate().isEmpty &&
              find.text('投掷点不能与爆点重合，请选择其他位置').evaluate().isNotEmpty,
        );
        expect(isar.grenades.getSync(gClose.id)!.xRatio, closeTo(0.4975, 1e-6));
        await _dismissShortSnackBar(tester);
        await tester.pump(const Duration(milliseconds: 300));

        // 2) 切到爆点模式，摇杆移动爆点向左 1 步（-0.0025）重合投掷点 (0.4975, 0.50)
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        final joyImpact =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.50, 0.50));
        await tester.pump(const Duration(milliseconds: 650));
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await joyImpact.up();
        await tester.pump(const Duration(milliseconds: 350));

        final impactPad = tester.widget<JoystickPad>(find.byType(JoystickPad));
        impactPad.onMove(const Offset(-1, 0));
        await tester.pump();

        await tester.tap(find.text('确认'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('爆点不能与投掷点重合，请选择其他位置').evaluate().isNotEmpty,
        );
        expect(
          isar.grenades.getSync(gClose.id)!.impactXRatio,
          closeTo(0.50, 1e-6),
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('MAP-04 MapAppBarTitle 搜索命中非同簇道具清理选中态并传递编辑态，且缓存列表视图选项',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gLeft;
      late Grenade gRight;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r8_map04_');
        isar =
            await _openTestIsar(tempDir, 'r8_map04_${tempDir.path.hashCode}');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gLeft = Grenade(
          title: '左区烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.25,
          yRatio: 0.35,
        );
        gRight = Grenade(
          title: '右区目标闪',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.75,
          yRatio: 0.65,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([gLeft, gRight]);
          for (final g in [gLeft, gRight]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 先选中左区烟打开底部面板
        await _tapMapAndOpenPanel(
          tester,
          0.25,
          0.35,
          () => find.text('左区烟').evaluate().isNotEmpty,
        );
        expect(find.byType(MapClusterListPanel), findsOneWidget);

        // 在顶栏搜索右区目标闪并点击结果
        final searchField = find.descendant(
          of: find.byType(MapAppBarTitle),
          matching: find.byType(TextField),
        );
        await tester.tap(searchField);
        await tester.pump();
        await tester.enterText(searchField, '右区目标闪');
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find
              .descendant(
                of: find.byType(ListTile),
                matching: find.text('右区目标闪'),
              )
              .evaluate()
              .isNotEmpty,
        );
        await tester.tap(
          find.descendant(
            of: find.byType(ListTile),
            matching: find.text('右区目标闪'),
          ),
        );
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
              find.byTooltip('保存标题').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));

        final detailScreen = tester.widget<GrenadeDetailScreen>(
          find.byType(GrenadeDetailScreen),
        );
        expect(detailScreen.grenadeId, gRight.id);
        expect(detailScreen.isEditing, isTrue);

        // 返回地图页后非同簇的左区面板已被清理
        await tester.pageBack();
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isEmpty &&
              find.byType(MapScreen).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(MapClusterListPanel), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('MAP-05 与 MAP-06 移走爆点清理同坐标空组并写墓碑，分类弹窗平移爆点清理旧组，重命名事务重读防覆盖复活',
        timeout: const Timeout(Duration(seconds: 45)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final prevSettings = globalSettingsService;
      globalSettingsService = _LongPressCreateDragSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup emptyGhostGroup;
      late ImpactGroup targetGroupA;
      late ImpactGroup oldGroupB;
      late Grenade gSoloMove;
      late Grenade gAssignWithStrokes;
      late Grenade gAssignUnsetThrow;
      late Grenade gDeletedBeforeAssign;
      late Grenade gRenameAlive;
      late Grenade gRenameDeleted;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r8_map05_06_');
        isar =
            await _openTestIsar(tempDir, 'r8_map0506_${tempDir.path.hashCode}');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final oldTime = DateTime(2025, 1, 1);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          emptyGhostGroup = ImpactGroup(
            name: '遗留空组',
            type: GrenadeType.smoke,
            impactXRatio: 0.60,
            impactYRatio: 0.50,
            layerId: layer.id,
          );
          targetGroupA = ImpactGroup(
            name: '目标组A',
            type: GrenadeType.smoke,
            impactXRatio: 0.20,
            impactYRatio: 0.20,
            layerId: layer.id,
          );
          oldGroupB = ImpactGroup(
            name: '旧组B',
            type: GrenadeType.smoke,
            impactXRatio: 0.80,
            impactYRatio: 0.80,
            layerId: layer.id,
          );
          isar.impactGroups.putAllSync(
            [emptyGhostGroup, targetGroupA, oldGroupB],
          );

          gSoloMove = Grenade(
            title: '移走单爆点',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.15,
            yRatio: 0.15,
          )
            ..impactXRatio = 0.60
            ..impactYRatio = 0.50
            ..impactGroupId = null;

          final strokesJson = AreaDrawCodec.encodeStrokes([
            const DrawStroke(
              points: [Offset(0.78, 0.78), Offset(0.82, 0.82)],
              widthRatio: 0.04,
              isEraser: false,
            ),
          ]);
          gAssignWithStrokes = Grenade(
            title: '带涂鸦改绑烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.10,
            yRatio: 0.80,
          )
            ..impactXRatio = 0.80
            ..impactYRatio = 0.80
            ..impactGroupId = oldGroupB.id
            ..impactAreaStrokes = strokesJson;

          gAssignUnsetThrow = Grenade(
            title: '未设投掷点改绑烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.80,
            yRatio: 0.80,
          )
            ..impactXRatio = 0.80
            ..impactYRatio = 0.80
            ..impactGroupId = oldGroupB.id;

          gDeletedBeforeAssign = Grenade(
            title: '并发删除烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.40,
            yRatio: 0.80,
          )
            ..impactXRatio = 0.80
            ..impactYRatio = 0.80;

          gRenameAlive = Grenade(
            title: '重命名存活成员',
            type: GrenadeType.smoke,
            team: TeamType.ct,
            xRatio: 0.25,
            yRatio: 0.25,
            updated: oldTime,
          )
            ..impactXRatio = 0.20
            ..impactYRatio = 0.20
            ..impactGroupId = targetGroupA.id
            ..hasLocalEdits = false;

          gRenameDeleted = Grenade(
            title: '重命名并发删成员',
            type: GrenadeType.smoke,
            team: TeamType.ct,
            xRatio: 0.28,
            yRatio: 0.28,
            updated: oldTime,
          )
            ..impactXRatio = 0.20
            ..impactYRatio = 0.20
            ..impactGroupId = targetGroupA.id
            ..hasLocalEdits = false;

          isar.grenades.putAllSync([
            gSoloMove,
            gAssignWithStrokes,
            gAssignUnsetThrow,
            gDeletedBeforeAssign,
            gRenameAlive,
            gRenameDeleted,
          ]);
          for (final g in [
            gSoloMove,
            gAssignWithStrokes,
            gAssignUnsetThrow,
            gDeletedBeforeAssign,
            gRenameAlive,
            gRenameDeleted,
          ]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        // 1) MAP-05: 移走孤立爆点后自动清理同坐标遗留空分组并写墓碑
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.60,
          0.50,
          () => find.text('遗留空组').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('未分类'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.byTooltip('设置/移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('设置/移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图移动爆点「移走单爆点」').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.35, 0.70);
        await _pumpUntil(
          tester,
          () => isar.impactGroups.getSync(emptyGhostGroup.id) == null,
        );
        expect(isar.impactGroups.getSync(emptyGhostGroup.id), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));

        // 2) MAP-06a: showAssignGrenadesToGroupDialog 平移坐标/涂鸦、清理变空旧组并防复活
        var assignSaved = false;
        var renameSaved = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Column(
                  children: [
                    ElevatedButton(
                      onPressed: () => showAssignGrenadesToGroupDialog(
                        context: ctx,
                        isar: isar,
                        group: targetGroupA,
                        allGrenades: [
                          gAssignWithStrokes,
                          gAssignUnsetThrow,
                          gDeletedBeforeAssign,
                        ],
                        useLegacyMarkers: false,
                        setPanelState: (_) {},
                        onSaved: () => assignSaved = true,
                      ),
                      child: const Text('打开分类弹窗'),
                    ),
                    ElevatedButton(
                      onPressed: () => showRenameImpactPointDialog(
                        context: ctx,
                        isar: isar,
                        group: targetGroupA,
                        onSuccess: () => renameSaved = true,
                      ),
                      child: const Text('打开重命名弹窗'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.tap(find.text('打开分类弹窗'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('带涂鸦改绑烟'));
        await tester.tap(find.text('未设投掷点改绑烟'));
        await tester.tap(find.text('并发删除烟'));
        await tester.pump();

        // 确定前并发删除 gDeletedBeforeAssign
        await tester.runAsync(() async {
          await isar.writeTxn(() async {
            await isar.grenades.delete(gDeletedBeforeAssign.id);
          });
        });

        await tester.tap(find.text('确定'));
        await _pumpUntil(tester, () => assignSaved);

        final savedAssigned = isar.grenades.getSync(gAssignWithStrokes.id)!;
        final savedUnset = isar.grenades.getSync(gAssignUnsetThrow.id)!;
        expect(savedAssigned.impactGroupId, targetGroupA.id);
        expect(savedAssigned.impactXRatio, closeTo(0.20, 1e-6));
        expect(savedAssigned.impactYRatio, closeTo(0.20, 1e-6));
        expect(savedAssigned.xRatio, closeTo(0.10, 1e-6));
        final shiftedStrokes =
            AreaDrawCodec.decodeStrokes(savedAssigned.impactAreaStrokes!);
        expect(shiftedStrokes.first.points.first.dx, closeTo(0.18, 1e-6));
        expect(shiftedStrokes.first.points.first.dy, closeTo(0.18, 1e-6));

        expect(savedUnset.impactGroupId, targetGroupA.id);
        expect(savedUnset.impactXRatio, closeTo(0.20, 1e-6));
        expect(savedUnset.xRatio, closeTo(0.20, 1e-6));
        expect(savedUnset.yRatio, closeTo(0.20, 1e-6));

        expect(isar.grenades.getSync(gDeletedBeforeAssign.id), isNull);
        expect(isar.impactGroups.getSync(oldGroupB.id), isNull);

        // 验证空组与改绑旧组墓碑均已记录
        final tombstones = await tester.runAsync(
          () => LanSyncLocalStore().loadEntityTombstones(
            entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
          ),
        );
        final ghostKey = buildEntityTombstoneKey(
          entityType: LanSyncEntityTombstoneType.impactGroup,
          entityKey: buildImpactGroupTombstoneKey(
            mapName: 'Mirage',
            layerName: 'Default',
            type: GrenadeType.smoke,
            name: '遗留空组',
            impactXRatio: 0.60,
            impactYRatio: 0.50,
          ),
        );
        final oldGroupKey = buildEntityTombstoneKey(
          entityType: LanSyncEntityTombstoneType.impactGroup,
          entityKey: buildImpactGroupTombstoneKey(
            mapName: 'Mirage',
            layerName: 'Default',
            type: GrenadeType.smoke,
            name: '旧组B',
            impactXRatio: 0.80,
            impactYRatio: 0.80,
          ),
        );
        expect(tombstones!.containsKey(ghostKey), isTrue);
        expect(tombstones.containsKey(oldGroupKey), isTrue);

        // 3) MAP-06b: _RenameImpactPointDialog._submit 事务内按 ID 重读存活 Grenade
        await tester.tap(find.text('打开重命名弹窗'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '目标组A-改名');

        await tester.runAsync(() async {
          await isar.writeTxn(() async {
            final freshAlive = await isar.grenades.get(gRenameAlive.id);
            if (freshAlive != null) {
              freshAlive.title = '并发修改后的标题';
              await isar.grenades.put(freshAlive);
            }
            await isar.grenades.delete(gRenameDeleted.id);
          });
        });

        await tester.tap(find.text('保存'));
        await _pumpUntil(tester, () => renameSaved);

        final finalAlive = isar.grenades.getSync(gRenameAlive.id)!;
        expect(finalAlive.title, '并发修改后的标题');
        expect(finalAlive.hasLocalEdits, isTrue);
        expect(isar.grenades.getSync(gRenameDeleted.id), isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('R11-S4-01a 搜索同簇道具进详情清除爆点或远距改坐标返回后不残留幽灵爆点面板',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gSameCluster;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r11_s4_01a_');
        isar =
            await _openTestIsar(tempDir, 'r11_s4_01a_${tempDir.path.hashCode}');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gSameCluster = Grenade(
          title: '同簇测试烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.25,
          yRatio: 0.35,
        )
          ..impactXRatio = 0.65
          ..impactYRatio = 0.55;
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(gSameCluster);
          gSameCluster.layer.value = layer;
          gSameCluster.layer.saveSync();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 先点击爆点打开同簇面板，再从顶栏搜索同一道具进入详情
        await _tapMapAndOpenPanel(
          tester,
          0.65,
          0.55,
          () => find.text('同簇测试烟').evaluate().isNotEmpty,
        );
        expect(find.byType(MapClusterListPanel), findsOneWidget);

        final searchField = find.descendant(
          of: find.byType(MapAppBarTitle),
          matching: find.byType(TextField),
        );
        await tester.tap(searchField);
        await tester.pump();
        await tester.enterText(searchField, '同簇测试烟');
        await tester.pump();
        final searchResultTile = find.ancestor(
          of: find.text('Default • 烟雾'),
          matching: find.byType(ListTile),
        );
        await _pumpUntil(
          tester,
          () => searchResultTile.evaluate().isNotEmpty,
        );
        await tester.tap(searchResultTile);
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
              find.byTooltip('保存标题').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));

        final detailScreen = tester.widget<GrenadeDetailScreen>(
          find.byType(GrenadeDetailScreen),
        );
        expect(detailScreen.grenadeId, gSameCluster.id);
        expect(detailScreen.isEditing, isTrue);

        // 模拟详情内清除爆点后返回地图页，不应残留旧爆点面板
        await tester.runAsync(() async {
          await isar.writeTxn(() async {
            final fresh = await isar.grenades.get(gSameCluster.id);
            if (fresh != null) {
              fresh.impactXRatio = null;
              fresh.impactYRatio = null;
              await isar.grenades.put(fresh);
            }
          });
        });

        await tester.pageBack();
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _pumpUntil(
          tester,
          () =>
              find.byType(GrenadeDetailScreen).evaluate().isEmpty &&
              find.byType(MapScreen).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(MapClusterListPanel), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('R11-S4-01b MapClusterListPanel 在爆点模式下实时过滤无爆点与穿点幽灵成员并在全空时关闭',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gKeep;
      late Grenade gCleared;
      late Grenade gWallbang;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r11_s4_01b_');
        realIsar = await _openTestIsar(
          tempDir,
          'r11_s4_01b_${tempDir.path.hashCode}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gKeep = Grenade(
          title: '保留爆点烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.3,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        gCleared = Grenade(
          title: '待清爆点烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.22,
          yRatio: 0.32,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        gWallbang = Grenade(
          title: '待切穿点烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.24,
          yRatio: 0.34,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.putAll([gKeep, gCleared, gWallbang]);
          for (final g in [gKeep, gCleared, gWallbang]) {
            g.layer.value = layer;
            await g.layer.save();
          }
        });
      });

      try {
        final rawCluster = GrenadeCluster(
          xRatio: 0.5,
          yRatio: 0.5,
          grenades: [gKeep, gCleared, gWallbang],
        );
        var closeCount = 0;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: MapClusterListPanel(
                  cluster: rawCluster,
                  layerId: layer.id,
                  isEditMode: false,
                  isImpactMode: true,
                  useLegacyMarkers: false,
                  selectedImpactTypeFilter: GrenadeType.smoke,
                  selectedImpactGroupId: null,
                  onClosePanel: () => closeCount++,
                  onSelectImpactFilter: (_, __) {},
                  onStartMoveCluster: (_) {},
                  onStartMoveImpactCluster: (_) {},
                  onCreateGrenadeAtCluster: (_) {},
                  onTapGrenade: (_) {},
                  onStartMoveSingleGrenade: (_) {},
                  onStartMoveSingleGrenadeImpact: (_) {},
                  onClearWallbangLine: (_, __) async {},
                  onOpenImpactAreaDrawing: (_) async {},
                  onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                  onDeleteGrenadesInBatch: (_) async {},
                  onParentRefresh: () {},
                ),
              ),
            ),
          ),
        );

        await _pumpUntil(
          tester,
          () =>
              find.text('保留爆点烟').evaluate().isNotEmpty &&
              find.text('待清爆点烟').evaluate().isNotEmpty &&
              find.text('待切穿点烟').evaluate().isNotEmpty,
        );
        expect(closeCount, 0);

        // 外部清除爆点及转为穿点类型后，面板应即时剔除这两个幽灵成员
        await tester.runAsync(() async {
          await realIsar.writeTxn(() async {
            final cleared = await realIsar.grenades.get(gCleared.id);
            if (cleared != null) {
              cleared.impactXRatio = null;
              cleared.impactYRatio = null;
              await realIsar.grenades.put(cleared);
            }
            final wallbang = await realIsar.grenades.get(gWallbang.id);
            if (wallbang != null) {
              wallbang.type = GrenadeType.wallbang;
              await realIsar.grenades.put(wallbang);
            }
          });
        });
        await _pumpUntil(
          tester,
          () =>
              find.text('待清爆点烟').evaluate().isEmpty &&
              find.text('待切穿点烟').evaluate().isEmpty,
        );
        expect(find.text('保留爆点烟'), findsOneWidget);
        expect(closeCount, 0);

        // 最后一个有效成员也清除爆点后，面板应触发自动关闭
        await tester.runAsync(() async {
          await realIsar.writeTxn(() async {
            final kept = await realIsar.grenades.get(gKeep.id);
            if (kept != null) {
              kept.impactXRatio = null;
              kept.impactYRatio = null;
              await realIsar.grenades.put(kept);
            }
          });
        });
        await _pumpUntil(tester, () => closeCount > 0);
        expect(find.text('保留爆点烟'), findsNothing);
        expect(closeCount, greaterThanOrEqualTo(1));
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R13-S4 稳定性与自适应布局回归测试', () {
    testWidgets(
        'R13-S4-01 MapScreen 与 MapClusterListPanelContent 关库后重构及微任务不抛 IsarError',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r13_s4_01_');
        realIsar = await _openTestIsar(tempDir, 'r13_s4_01');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '关库安全测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        )
          ..impactXRatio = 0.6
          ..impactYRatio = 0.6;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
        });
      });

      final prevSettings = globalSettingsService;
      globalSettingsService = _ShowMapListSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);

      var isarClosed = false;
      try {
        final container = ProviderContainer(
          overrides: [isarProvider.overrideWithValue(realIsar)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        // 在组件仍挂载时关闭数据库并触发状态更新与微任务
        await tester.runAsync(() async {
          await realIsar.close(deleteFromDisk: true);
          isarClosed = true;
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        container.read(selectedTagIdsProvider.notifier).state = {101};
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        expect(find.text('数据错误：无楼层信息'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 关库状态下挂载并更新 MapClusterListPanelContent 不应抛 IsarError
        final cluster = GrenadeCluster(
          xRatio: 0.4,
          yRatio: 0.4,
          grenades: [grenade],
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: MapClusterListPanelContent(
                  grenades: [grenade],
                  cluster: cluster,
                  layerId: layer.id,
                  isEditMode: true,
                  isImpactMode: true,
                  useLegacyMarkers: false,
                  selectedImpactTypeFilter: null,
                  selectedImpactGroupId: null,
                  onClosePanel: () {},
                  onSelectImpactFilter: (_, __) {},
                  onStartMoveCluster: () {},
                  onStartMoveImpactCluster: () {},
                  onCreateGrenadeAtCluster: () {},
                  onTapGrenade: (_) {},
                  onStartMoveSingleGrenade: (_) {},
                  onStartMoveSingleGrenadeImpact: (_) {},
                  onClearWallbangLine: (_, __) async {},
                  onOpenImpactAreaDrawing: (_) async {},
                  onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                  onDeleteGrenadesInBatch: (_) async {},
                  onParentRefresh: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(tester.takeException(), isNull);
      } finally {
        if (!isarClosed) {
          await _closeTestIsarSafely(tester, realIsar, tempDir);
        }
      }
    });

    testWidgets(
        'R13-S4-02 _handleGrenadeTap 与 _openGroupImpactAreaDrawing 连点只 push 一次且异常/返回后可解锁',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup group;
      late Grenade gNewImport;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r13_s4_02_');
        realIsar = await _openTestIsar(tempDir, 'r13_s4_02');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        group = ImpactGroup(
          name: 'A点爆点组',
          type: GrenadeType.smoke,
          layerId: 1,
          impactXRatio: 0.5,
          impactYRatio: 0.5,
        );
        gNewImport = Grenade(
          title: '防重入测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
          isNewImport: true,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          group.layerId = layer.id;
          realIsar.impactGroups.putSync(group);
          gNewImport.impactGroupId = group.id;
          realIsar.grenades.putSync(gNewImport);
          gNewImport.layer.value = layer;
          gNewImport.layer.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      final prevSettings = globalSettingsService;
      globalSettingsService = _ShowMapListSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);

      Completer<void>? writeTxnGate;
      Completer<void>? grenadeFindAllGate;
      final gateIsar = _MapActionGateIsar(
        realIsar,
        onWriteTxn: () async {
          await writeTxnGate?.future;
        },
        onGrenadesFindAll: () async {
          await grenadeFindAllGate?.future;
        },
      );
      final observer = _PushCountingObserver();

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              navigatorObservers: [observer],
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        // 1) 连点 _handleGrenadeTap 入口（列表项）期间暂停 writeTxn，仅 push 一次详情页
        writeTxnGate = Completer<void>();
        final listTileFinder = find.descendant(
          of: find.byType(MapAllGrenadesPanel),
          matching: find.text('防重入测试烟'),
        );
        await tester.tap(listTileFinder);
        await tester.pump();
        await tester.tap(listTileFinder);
        await tester.pump();

        writeTxnGate.complete();
        writeTxnGate = null;
        await _pumpUntil(tester, () => observer.pushCount == 1);
        await tester.pump(const Duration(milliseconds: 300));
        expect(observer.pushCount, 1);

        // 返回地图页后再次点击应正常解锁并 push 第 2 次
        observer.navigator?.pop();
        await _pumpUntil(
          tester,
          () => find.byType(GrenadeDetailScreen).evaluate().isEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(listTileFinder);
        await _pumpUntil(tester, () => observer.pushCount == 2);
        await tester.pump(const Duration(milliseconds: 300));
        observer.navigator?.pop();
        await _pumpUntil(
          tester,
          () => find.byType(GrenadeDetailScreen).evaluate().isEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));

        // 2) 进入编辑+爆点模式并连点“绘制分组爆点范围”，期间暂停查库，仅 push 一次绘图页
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.5,
          0.5,
          () => find.byTooltip('绘制分组爆点范围').evaluate().isNotEmpty,
        );
        grenadeFindAllGate = Completer<void>();
        final drawGroupBtn = find.byTooltip('绘制分组爆点范围');
        await tester.tap(drawGroupBtn);
        await tester.pump();
        await tester.tap(drawGroupBtn);
        await tester.pump();

        grenadeFindAllGate.complete();
        grenadeFindAllGate = null;
        await _pumpUntil(tester, () => observer.pushCount == 3);
        await tester.pump(const Duration(milliseconds: 300));
        expect(observer.pushCount, 3);
        expect(tester.takeException(), isNull);
      } finally {
        if (writeTxnGate != null && !writeTxnGate.isCompleted) {
          writeTxnGate.complete();
        }
        if (grenadeFindAllGate != null && !grenadeFindAllGate.isCompleted) {
          grenadeFindAllGate.complete();
        }
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'R13-S4-03/04/05 极矮屏与挤压下出生点侧边栏、底部面板与爆点弹窗自适应且零溢出（常规 800x600 保持 260/220）',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup group;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r13_s4_layout_');
        realIsar = await _openTestIsar(tempDir, 'r13_s4_layout');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        group = ImpactGroup(
          name: '矮屏测试分组',
          type: GrenadeType.smoke,
          layerId: 1,
          impactXRatio: 0.5,
          impactYRatio: 0.5,
        );
        grenade = Grenade(
          title: '矮屏测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          group.layerId = layer.id;
          realIsar.impactGroups.putSync(group);
          grenade.impactGroupId = group.id;
          realIsar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
        });
      });

      final prevPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = prevPlatform);
      addTearDown(tester.view.reset);

      final panelHeight =
          ValueNotifier<double>(MapAllGrenadesPanel.defaultHeight);
      final searchCtrl = TextEditingController();
      addTearDown(() {
        panelHeight.dispose();
        searchCtrl.dispose();
      });

      try {
        // 1) 800x600 常规视口保持 MapAllGrenadesPanel 默认高度 260 与 MapClusterListPanelContent 220
        tester.view.physicalSize = const Size(800, 600);
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: MapAllGrenadesPanel(
                  isar: realIsar,
                  entries: [(grenade: grenade, layer: layer)],
                  isEditMode: false,
                  currentLayerId: layer.id,
                  isImpactMode: false,
                  useLegacyMarkers: false,
                  panelHeightNotifier: panelHeight,
                  searchController: searchCtrl,
                  searchQuery: '',
                  onSearchQueryChanged: (_) {},
                  onToggleCollapsed: () {},
                  onResize: (_, __) {},
                  onSnapHeight: (_) {},
                  onTapGrenade: (_, __) {},
                  onDeleteGrenade: (_) async {},
                  onTapImpactCluster: (_, __) {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(
          tester.getSize(find.byType(MapAllGrenadesPanel)).height,
          closeTo(260.0, 0.5),
        );
        expect(tester.takeException(), isNull);

        final cluster = GrenadeCluster(
          xRatio: 0.5,
          yRatio: 0.5,
          grenades: [grenade],
        );
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: MapClusterListPanelContent(
                    grenades: [grenade],
                    cluster: cluster,
                    layerId: layer.id,
                    isEditMode: false,
                    isImpactMode: false,
                    useLegacyMarkers: false,
                    selectedImpactTypeFilter: null,
                    selectedImpactGroupId: null,
                    onClosePanel: () {},
                    onSelectImpactFilter: (_, __) {},
                    onStartMoveCluster: () {},
                    onStartMoveImpactCluster: () {},
                    onCreateGrenadeAtCluster: () {},
                    onTapGrenade: (_) {},
                    onStartMoveSingleGrenade: (_) {},
                    onStartMoveSingleGrenadeImpact: (_) {},
                    onClearWallbangLine: (_, __) async {},
                    onOpenImpactAreaDrawing: (_) async {},
                    onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                    onDeleteGrenadesInBatch: (_) async {},
                    onParentRefresh: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('该点位共 1 个道具').evaluate().isNotEmpty,
        );
        expect(
          tester.getSize(find.byType(MapClusterListPanelContent)).height,
          closeTo(220.0, 0.5),
        );
        expect(tester.takeException(), isNull);

        // 2) MobileSpawnPointSidebar 在极矮及挤压高度下自动折叠/滚动兜底，零溢出
        final mirageSpawns = spawnPointData['mirage']!;
        for (final h in [18.0, 36.0, 64.0, 96.0, 260.0]) {
          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: Scaffold(
                  body: Align(
                    alignment: Alignment.topRight,
                    child: SizedBox(
                      height: h,
                      child: MobileSpawnPointSidebar(
                        config: mirageSpawns,
                        layerId: layer.id,
                        isEditMode: true,
                        showCasual: true,
                        isExpanded: true,
                        onExpandedChanged: (_) {},
                        onSelectSpawn: (_, __, ___) {},
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
          if (h < 76.0) {
            expect(find.text('出生点'), findsNothing);
          } else {
            expect(find.text('出生点'), findsOneWidget);
          }
        }

        // 3) 极矮屏 360x220 下 MapAllGrenadesPanel 与 MapClusterListPanelContent 均收窄且零溢出
        tester.view.physicalSize = const Size(360, 220);
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              appBar: AppBar(title: const Text('矮屏')),
              body: Column(
                children: [
                  const Expanded(child: SizedBox.shrink()),
                  MapAllGrenadesPanel(
                    isar: realIsar,
                    entries: [(grenade: grenade, layer: layer)],
                    isEditMode: false,
                    currentLayerId: layer.id,
                    isImpactMode: false,
                    useLegacyMarkers: false,
                    panelHeightNotifier: panelHeight,
                    searchController: searchCtrl,
                    searchQuery: '',
                    onSearchQueryChanged: (_) {},
                    onToggleCollapsed: () {},
                    onResize: (_, __) {},
                    onSnapHeight: (_) {},
                    onTapGrenade: (_, __) {},
                    onDeleteGrenade: (_) async {},
                    onTapImpactCluster: (_, __) {},
                    maxAvailableHeight: 164,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(
          tester.getSize(find.byType(MapAllGrenadesPanel)).height,
          lessThanOrEqualTo(164.0),
        );
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: SizedBox(
                  height: 110,
                  child: MapClusterListPanelContent(
                    grenades: const [],
                    cluster: cluster,
                    layerId: layer.id,
                    isEditMode: false,
                    isImpactMode: false,
                    useLegacyMarkers: false,
                    selectedImpactTypeFilter: null,
                    selectedImpactGroupId: null,
                    onClosePanel: () {},
                    onSelectImpactFilter: (_, __) {},
                    onStartMoveCluster: () {},
                    onStartMoveImpactCluster: () {},
                    onCreateGrenadeAtCluster: () {},
                    onTapGrenade: (_) {},
                    onStartMoveSingleGrenade: (_) {},
                    onStartMoveSingleGrenadeImpact: (_) {},
                    onClearWallbangLine: (_, __) async {},
                    onOpenImpactAreaDrawing: (_) async {},
                    onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                    onDeleteGrenadesInBatch: (_) async {},
                    onParentRefresh: () {},
                    maxAvailableHeight: 110,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(
          tester.getSize(find.byType(MapClusterListPanelContent)).height,
          closeTo(110.0, 0.5),
        );
        expect(tester.takeException(), isNull);

        // 4) 极矮屏 360x260 下新增爆点分组弹窗与分类投掷点弹窗可滚动/限高且零溢出
        tester.view.physicalSize = const Size(360, 260);
        tester.view.devicePixelRatio = 1.0;

        final manySmokes = List.generate(
          8,
          (i) => _makeGrenade(
            id: 100 + i,
            xRatio: 0.2,
            yRatio: 0.2,
            type: GrenadeType.smoke,
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Column(
                  children: [
                    TextButton(
                      onPressed: () => showAddImpactGroupDialog(
                        context: ctx,
                        isar: realIsar,
                        cluster: cluster,
                        layerId: layer.id,
                        setPanelState: (_) {},
                        onCreated: () {},
                      ),
                      child: const Text('开新增组'),
                    ),
                    TextButton(
                      onPressed: () => showAssignGrenadesToGroupDialog(
                        context: ctx,
                        isar: realIsar,
                        group: group,
                        allGrenades: manySmokes,
                        useLegacyMarkers: false,
                        setPanelState: (_) {},
                        onSaved: () {},
                      ),
                      child: const Text('开分类组'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.tap(find.text('开新增组'));
        await tester.pumpAndSettle();
        expect(find.text('添加爆点分组'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('开分类组'));
        await tester.pumpAndSettle();
        expect(find.byType(CheckboxListTile), findsWidgets);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R14-S4-01 showTagFilterSheet 在极矮窄视口零溢出且关库/异步关库时安全早退',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late GameMap emptyMap;
      late MapLayer layer;
      late Tag customTag;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r14_s4_01_');
        realIsar = await _openTestIsar(tempDir, 'r14_s4_01');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        emptyMap = GameMap(name: 'EmptyCustomMap', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        customTag = Tag(
          name: 'S4-01标签',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.purpose,
          mapId: 0,
          tagUuid: 'r14_s4_01_tag',
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putAllSync([map, emptyMap]);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          customTag.mapId = map.id;
          realIsar.tags.putSync(customTag);
        });
      });

      final gateCompleter = Completer<void>();
      var gateEnabled = false;
      final gatedIsar = _TagSheetGateIsar(
        realIsar,
        onMapAreasFindAll: () async {
          if (gateEnabled && !gateCompleter.isCompleted) {
            await gateCompleter.future;
          }
        },
      );
      var isarClosed = false;
      addTearDown(tester.view.reset);

      try {
        for (final size in const [Size(360, 260), Size(360, 320)]) {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [isarProvider.overrideWithValue(gatedIsar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: Consumer(
                  builder: (ctx, ref, _) => Scaffold(
                    body: ElevatedButton(
                      onPressed: () => showTagFilterSheet(
                        hostContext: ctx,
                        ref: ref,
                        gameMap: map,
                        layerId: layer.id,
                      ),
                      child: const Text('打开筛选'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          final container = ProviderScope.containerOf(
            tester.element(find.text('打开筛选')),
          );
          container.read(selectedTagIdsProvider.notifier).state = {
            customTag.id
          };

          await tester.tap(find.text('打开筛选'));
          await _pumpUntil(
            tester,
            () => find.text('标签筛选').evaluate().isNotEmpty,
          );
          await tester.pumpAndSettle();

          expect(
            find.ancestor(
              of: find.text('标签筛选'),
              matching: find.byType(Flexible),
            ),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);

          await tester.ensureVisible(find.text('确定'));
          await tester.tap(find.text('确定'));
          await tester.pumpAndSettle();
        }

        // 删除无区域地图的全部非角色标签，确保 showTagFilterSheet 命中 tags.isEmpty 空态
        await tester.runAsync(() async {
          final tagSvc = TagService(realIsar);
          await tagSvc.initializeSystemTags(emptyMap.id, emptyMap.name);
          final seededTags =
              realIsar.tags.filter().mapIdEqualTo(emptyMap.id).findAllSync();
          for (final t in seededTags) {
            if (t.dimension != TagDimension.role) {
              await tagSvc.deleteTag(t.id, deleteRelatedAreas: true);
            }
          }
        });
        tester.view.physicalSize = const Size(360, 260);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Consumer(
                builder: (ctx, ref, _) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () => showTagFilterSheet(
                      hostContext: ctx,
                      ref: ref,
                      gameMap: emptyMap,
                      layerId: layer.id,
                    ),
                    child: const Text('打开筛选'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.text('打开筛选'));
        await _pumpUntil(
          tester,
          () => find.text('暂无标签，点击右上角管理').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.text('暂无标签，点击右上角管理'), findsOneWidget);
        expect(
          find.ancestor(
            of: find.text('暂无标签，点击右上角管理'),
            matching: find.byType(SingleChildScrollView),
          ),
          findsWidgets,
        );
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.text('确定'));
        await tester.tap(find.text('确定'));
        await tester.pumpAndSettle();

        // 异步查库挂起期间关闭 Isar 不抛未捕获 IsarError
        gateEnabled = true;
        await tester.tap(find.text('打开筛选'));
        await tester.pump();
        await tester.runAsync(() async {
          await realIsar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
          isarClosed = true;
        });
        gateCompleter.complete();
        await tester.pumpAndSettle();
        expect(find.text('标签筛选'), findsNothing);
        expect(tester.takeException(), isNull);

        // 已关闭状态下再次调用直接安全早退
        await tester.tap(find.text('打开筛选'));
        await tester.pumpAndSettle();
        expect(find.text('标签筛选'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        if (!gateCompleter.isCompleted) {
          gateCompleter.complete();
        }
        if (!isarClosed) {
          await _closeTestIsarSafely(tester, realIsar, tempDir);
        }
      }
    });

    testWidgets('R14-S4-02 收藏夹增删改弹窗与重命名爆点/分组弹窗在 360x260 下可滚动且零溢出',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(360, 260);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late FavoriteFolder emptyFolder;
      late FavoriteFolder nonEmptyFolder;
      late ImpactGroup group;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r14_s4_02_');
        realIsar = await _openTestIsar(tempDir, 'r14_s4_02');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        emptyFolder = FavoriteFolder(
          mapId: 1,
          name: '空收藏夹',
          nameKey: '空收藏夹',
          sortOrder: 0,
        );
        nonEmptyFolder = FavoriteFolder(
          mapId: 1,
          name: '非空收藏夹',
          nameKey: '非空收藏夹',
          sortOrder: 1,
        );
        group = ImpactGroup(
          name: '测试分组',
          type: GrenadeType.smoke,
          layerId: 1,
          impactXRatio: 0.5,
          impactYRatio: 0.5,
        );
        grenade = Grenade(
          title: '测试道具',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          emptyFolder.mapId = map.id;
          nonEmptyFolder.mapId = map.id;
          realIsar.favoriteFolders.putAllSync([emptyFolder, nonEmptyFolder]);
          group.layerId = layer.id;
          realIsar.impactGroups.putSync(group);
          grenade.impactGroupId = group.id;
          realIsar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
        });
      });

      final folderService = FavoriteFolderService(realIsar);

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Wrap(
                  children: [
                    TextButton(
                      onPressed: () => showCreateFavoriteFolderDialog(
                        hostContext: ctx,
                        gameMap: map,
                        folderService: folderService,
                      ),
                      child: const Text('新建夹'),
                    ),
                    TextButton(
                      onPressed: () => showRenameFavoriteFolderDialog(
                        hostContext: ctx,
                        folderService: folderService,
                        folder: emptyFolder,
                      ),
                      child: const Text('重命名夹'),
                    ),
                    TextButton(
                      onPressed: () => showDeleteFavoriteFolderDialog(
                        hostContext: ctx,
                        folderService: folderService,
                        folderData: FolderWithGrenades(
                          folder: emptyFolder,
                          grenades: const [],
                        ),
                      ),
                      child: const Text('删空夹'),
                    ),
                    TextButton(
                      onPressed: () => showDeleteFavoriteFolderDialog(
                        hostContext: ctx,
                        folderService: folderService,
                        folderData: FolderWithGrenades(
                          folder: nonEmptyFolder,
                          grenades: [grenade],
                        ),
                      ),
                      child: const Text('删非空夹'),
                    ),
                    TextButton(
                      onPressed: () => showRenameImpactPointDialog(
                        context: ctx,
                        isar: realIsar,
                        group: group,
                        onSuccess: () {},
                      ),
                      child: const Text('重命名组'),
                    ),
                    TextButton(
                      onPressed: () => showRenameImpactPointDialog(
                        context: ctx,
                        isar: realIsar,
                        grenade: grenade,
                        onSuccess: () {},
                      ),
                      child: const Text('重命名点'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        for (final pair in const [
          ('新建夹', '新建收藏夹'),
          ('重命名夹', '重命名收藏夹'),
          ('删空夹', '删除收藏夹'),
          ('删非空夹', '删除非空收藏夹'),
          ('重命名组', '重命名分组'),
          ('重命名点', '重命名爆点'),
        ]) {
          await tester.tap(find.text(pair.$1));
          await tester.pumpAndSettle();
          expect(find.text(pair.$2), findsOneWidget);
          final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
          expect(dialog.scrollable, isTrue);
          expect(tester.takeException(), isNull);
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
        }
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R14-S4-03 多楼层移动端与矮窗口桌面端出生点控件不遮挡角落胶囊且桌面常规高度不变',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer0;
      late MapLayer layer1;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r14_s4_03_');
        realIsar = await _openTestIsar(tempDir, 'r14_s4_03');
        map = GameMap(name: 'Nuke', backgroundPath: '');
        layer0 = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        layer1 = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putAllSync([layer0, layer1]);
          layer0.map.value = map;
          layer1.map.value = map;
          layer0.map.saveSync();
          layer1.map.saveSync();
          map.layers.addAll([layer0, layer1]);
          map.layers.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      Future<void> pumpMapWithSize(Size size) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [
              isarProvider.overrideWithValue(realIsar),
              showSpawnPointsProvider.overrideWith((ref) => true),
            ],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
      }

      try {
        // 1) 移动端多楼层出生点侧边栏预留 184px 底部间距，不与角落胶囊重叠
        await pumpMapWithSize(const Size(390, 844));
        final sidebarRect =
            tester.getRect(find.byType(MobileSpawnPointSidebar));
        final mobileCapsulesRect =
            tester.getRect(find.byType(MapCornerToolCapsules));
        expect(sidebarRect.bottom, lessThanOrEqualTo(mobileCapsulesRect.top));
        final sidebarPositioned = tester.widget<Positioned>(
          find.ancestor(
            of: find.byType(MobileSpawnPointSidebar),
            matching: find.byType(Positioned),
          ),
        );
        expect(sidebarPositioned.bottom, 184.0);
        expect(tester.takeException(), isNull);

        // 2) 桌面端受限高度 (900x400) 下不再强制 160 下限且不遮挡角落胶囊
        await pumpMapWithSize(const Size(900, 400));
        final shortCard = tester.widget<DesktopSpawnPointCard>(
          find.byType(DesktopSpawnPointCard),
        );
        expect(shortCard.maxHeight, lessThan(160.0));
        final shortCardRect =
            tester.getRect(find.byType(DesktopSpawnPointCard));
        final shortCapsulesRect =
            tester.getRect(find.byType(MapCornerToolCapsules));
        expect(shortCardRect.bottom, lessThanOrEqualTo(shortCapsulesRect.top));
        expect(tester.takeException(), isNull);

        // 3) 桌面端常规高度 (1280x900) 维持 340.0 上限
        await pumpMapWithSize(const Size(1280, 900));
        final normalCard = tester.widget<DesktopSpawnPointCard>(
          find.byType(DesktopSpawnPointCard),
        );
        expect(normalCard.maxHeight, 340.0);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R14-S4-04 摇杆异步开启与激活态拦截长按创建且点位/簇/详情跳转取消摇杆会话',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prevSettings = globalSettingsService;
      globalSettingsService = _LongPressCreateJoystickSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);
      SharedPreferences.setMockInitialValues({
        'joystick_opacity': 0.8,
        'joystick_speed': 3,
      });
      addTearDown(() => SharedPreferences.setMockInitialValues({}));

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gTarget;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r14_s4_04_');
        realIsar = await _openTestIsar(tempDir, 'r14_s4_04');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gTarget = Grenade(
          title: '摇杆竞态测试烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.30,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.65
          ..impactYRatio = 0.65;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putSync(gTarget);
          gTarget.layer.value = layer;
          gTarget.layer.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      final observer = _PushCountingObserver();

      final basePrefsStore = SharedPreferencesStorePlatform.instance;
      addTearDown(
          () => SharedPreferencesStorePlatform.instance = basePrefsStore);

      Completer<void> armJoystickPrefsGate() {
        final gate = Completer<void>();
        SharedPreferences.setMockInitialValues({
          'joystick_opacity': 0.8,
          'joystick_speed': 3,
        });
        final gatedStore = _GatedInMemorySharedPreferencesStore({
          'flutter.joystick_opacity': 0.8,
          'flutter.joystick_speed': 3,
        })
          ..onGetAll = () => gate.future;
        SharedPreferencesStorePlatform.instance = gatedStore;
        return gate;
      }

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              isarProvider.overrideWithValue(realIsar),
              showSpawnPointsProvider.overrideWith((ref) => true),
            ],
            child: MaterialApp(
              theme: AppTheme.dark(),
              navigatorObservers: [observer],
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        final throwPos = _ratioToMapGlobal(tester, 0.30, 0.30);
        final blankPos = _ratioToMapGlobal(tester, 0.50, 0.50);
        final impactPos = _ratioToMapGlobal(tester, 0.65, 0.65);

        // 1) _showJoystickSheet 挂起在 SharedPreferences 时长按空白区被拦截，不创建道具
        final gate1 = armJoystickPrefsGate();
        final raceCreateLp = await tester.startGesture(throwPos);
        await tester.pump(const Duration(milliseconds: 600));
        await raceCreateLp.up();
        final blankLp = await tester.startGesture(blankPos);
        await tester.pump(const Duration(milliseconds: 600));
        await blankLp.up();
        expect(realIsar.grenades.countSync(), 1);
        expect(observer.pushCount, 0);

        gate1.complete();
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 2) _showJoystickSheet 挂起在 SharedPreferences 时轻点同簇打开底部面板并取消摇杆弹出
        final gate2 = armJoystickPrefsGate();
        final raceClusterLp = await tester.startGesture(throwPos);
        await tester.pump(const Duration(milliseconds: 600));
        await raceClusterLp.up();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(JoystickBottomSheet), findsNothing);
        await _tapMapAtRatio(tester, 0.30, 0.30);
        await tester.pumpAndSettle();
        expect(find.byType(MapClusterListPanel), findsOneWidget);

        gate2.complete();
        await tester.pumpAndSettle();
        expect(find.byType(JoystickBottomSheet), findsNothing);
        await tester.tap(
          find.descendant(
            of: find.byType(MapClusterListPanel),
            matching: find.byIcon(Icons.close),
          ),
        );
        await tester.pumpAndSettle();

        // 3) 激活摇杆弹窗时触发出生点选择回调应自动关闭摇杆并打开出生点底栏
        final openJoystickLp = await tester.startGesture(throwPos);
        await tester.pump(const Duration(milliseconds: 650));
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await openJoystickLp.up();
        await tester.pumpAndSettle();
        expect(find.byType(JoystickBottomSheet), findsOneWidget);

        final spawnCard = tester.widget<DesktopSpawnPointCard>(
          find.byType(DesktopSpawnPointCard),
        );
        spawnCard.onSelectSpawn(
            spawnPointData['mirage']!.tSpawns.first, false, false);
        await tester.pumpAndSettle();
        expect(find.byType(JoystickBottomSheet), findsNothing);
        expect(find.textContaining('出生点 #1'), findsOneWidget);

        Navigator.of(tester.element(find.textContaining('出生点 #1'))).pop();
        await tester.pumpAndSettle();

        // 4) 爆点模式下 _showJoystickSheetForImpact 挂起期间点开面板同样取消摇杆弹出
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        final gate3 = armJoystickPrefsGate();
        final impactRaceLp = await tester.startGesture(impactPos);
        await tester.pump(const Duration(milliseconds: 600));
        await impactRaceLp.up();
        await tester.pump(const Duration(milliseconds: 350));
        await _tapMapAtRatio(tester, 0.65, 0.65);
        await tester.pumpAndSettle();
        expect(find.byType(MapClusterListPanel), findsOneWidget);

        gate3.complete();
        await tester.pumpAndSettle();
        expect(find.byType(JoystickBottomSheet), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'R14-S4-05 ImpactPointPickerScreen、MapAppBarTitle 与 MapScreen 在 Isar 关闭后安全早退',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gNewImport;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r14_s4_05_');
        realIsar = await _openTestIsar(tempDir, 'r14_s4_05');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gNewImport = Grenade(
          title: '闭库保护烟',
          type: GrenadeType.smoke,
          xRatio: 0.35,
          yRatio: 0.35,
          isNewImport: true,
        )
          ..impactXRatio = 0.60
          ..impactYRatio = 0.60;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putSync(gNewImport);
          gNewImport.layer.value = layer;
          gNewImport.layer.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      final layerGetGate = Completer<void>();
      var forceClosed = false;
      var writeTxnCount = 0;
      final controlledIsar = _ControllableOpenIsar(
        realIsar,
        isOpenOverride: () => forceClosed ? false : realIsar.isOpen,
        onWriteTxnCalled: () => writeTxnCount++,
      );
      var isarClosed = false;

      try {
        // 1) MapScreen 在模拟关库后点击含 isNewImport 簇与绘图返回前均安全跳过 writeTxn
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        final clusterPos = _ratioToMapGlobal(tester, 0.35, 0.35);
        forceClosed = true;
        await tester.tapAt(clusterPos);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(writeTxnCount, 0);
        expect(tester.takeException(), isNull);

        // 恢复 open 后进入编辑模式打开绘图页，再置为闭库并带 strokes 返回
        forceClosed = false;
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.60,
          0.60,
          () => find.byTooltip('绘制爆点区域').evaluate().isNotEmpty,
        );
        writeTxnCount = 0;
        await tester.tap(find.byTooltip('绘制爆点区域'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.byType(AreaDrawScreen).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));

        forceClosed = true;
        Navigator.of(tester.element(find.byType(AreaDrawScreen)))
            .pop(<String, dynamic>{'strokes': '[]'});
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(writeTxnCount, 0);
        expect(tester.takeException(), isNull);

        // 先卸载 MapScreen 并安全关闭 realIsar，再测试 ImpactPointPickerScreen 与 MapAppBarTitle
        await _closeTestIsarSafely(tester, realIsar, tempDir);
        isarClosed = true;

        // 2) ImpactPointPickerScreen 查层期间关闭 Isar 捕获 IsarError
        late Directory tempDir2;
        late Isar realIsar2;
        late MapLayer layer2;
        await tester.runAsync(() async {
          tempDir2 = await Directory.systemTemp.createTemp('r14_s4_05_picker_');
          realIsar2 = await _openTestIsar(tempDir2, 'r14_s4_05_picker');
          final map2 = GameMap(name: 'Mirage', backgroundPath: '');
          layer2 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          realIsar2.writeTxnSync(() {
            realIsar2.gameMaps.putSync(map2);
            realIsar2.mapLayers.putSync(layer2);
            layer2.map.value = map2;
            layer2.map.saveSync();
            map2.layers.add(layer2);
            map2.layers.saveSync();
          });
        });
        final gatedLayerIsar2 = _GatedLayerIsar(
          realIsar2,
          onMapLayerGet: () => layerGetGate.future,
        );
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(gatedLayerIsar2)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: ImpactPointPickerScreen(
                grenadeId: gNewImport.id,
                throwX: 0.35,
                throwY: 0.35,
                layerId: layer2.id,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.runAsync(() async {
          await realIsar2.close(deleteFromDisk: true);
          if (await tempDir2.exists()) {
            await tempDir2.delete(recursive: true);
          }
        });
        layerGetGate.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(tester.takeException(), isNull);

        // 3) MapAppBarTitle 在 Isar 关闭后执行 Autocomplete 搜索不抛 IsarError
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              appBar: AppBar(
                title: MapAppBarTitle(
                  gameMap: map,
                  isMobile: false,
                  allMapGrenades: [gNewImport],
                  isar: realIsar,
                  onSearchResultSelected: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.enterText(find.byType(TextField), '闭库');
        await tester.pumpAndSettle();
        expect(find.text('闭库保护烟'), findsWidgets);
        await tester.enterText(find.byType(TextField), '不存在的标签');
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      } finally {
        if (!layerGetGate.isCompleted) {
          layerGetGate.complete();
        }
        if (!isarClosed) {
          await _closeTestIsarSafely(tester, realIsar, tempDir);
        }
      }
    });

    testWidgets('R15-S4-01 showSpawnPointBottomSheet 在 360x320 矮视口与长标题下可滚动且零溢出',
        (tester) async {
      addTearDown(tester.view.reset);

      const longSpawn = SpawnPoint(922337203685477580, 0.25, 0.75);
      const expectedLongTitle = 'CT 休闲出生点 C922337203685477580';

      Widget buildHost({required bool isEditMode, double textScale = 1.0}) {
        return ProviderScope(
          key: UniqueKey(),
          overrides: [
            isEditModeProvider.overrideWith((ref) => isEditMode),
          ],
          child: MaterialApp(
            theme: AppTheme.dark(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(textScale),
              ),
              child: child!,
            ),
            home: Scaffold(
              body: Consumer(
                builder: (ctx, ref, _) => Center(
                  child: TextButton(
                    onPressed: () => showSpawnPointBottomSheet(
                      context: ctx,
                      ref: ref,
                      spawn: longSpawn,
                      isCT: true,
                      layerId: 1,
                      isCasual: true,
                      onCreateAtSpawn: (_, __) {},
                    ),
                    child: const Text('打开出生点弹窗'),
                  ),
                ),
              ),
            ),
          ),
        );
      }

      tester.view.physicalSize = const Size(360, 320);
      tester.view.devicePixelRatio = 1.0;

      for (final isEditMode in const [false, true]) {
        await tester.pumpWidget(
          buildHost(isEditMode: isEditMode, textScale: 1.8),
        );
        await tester.pump();
        await tester.tap(find.text('打开出生点弹窗'));
        await tester.pumpAndSettle();

        expect(find.text(expectedLongTitle), findsOneWidget);
        final titleText = tester.widget<Text>(find.text(expectedLongTitle));
        expect(titleText.maxLines, 2);
        expect(titleText.overflow, TextOverflow.ellipsis);
        expect(
          find.ancestor(
            of: find.text(expectedLongTitle),
            matching: find.byType(Flexible),
          ),
          findsOneWidget,
        );
        final sheetScroll = find.descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(SingleChildScrollView),
        );
        expect(sheetScroll, findsOneWidget);
        final safeArea = tester.widget<SafeArea>(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.byType(SafeArea),
          ),
        );
        expect(safeArea.top, isFalse);
        expect(tester.takeException(), isNull);

        Navigator.of(tester.element(find.text(expectedLongTitle))).pop();
        await tester.pumpAndSettle();
      }

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpWidget(buildHost(isEditMode: true));
      await tester.pump();
      await tester.tap(find.text('打开出生点弹窗'));
      await tester.pumpAndSettle();
      expect(find.text(expectedLongTitle), findsOneWidget);
      expect(find.text('在此位置创建道具'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R15-S4-02 删除确认弹窗与分组分配弹窗在 360x320 长名称下可滚动且零溢出',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(360, 320);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late MapLayer layer;
      late ImpactGroup longGroup;
      late ImpactGroup emptyFlashGroup;
      late Grenade longGrenade;
      final longName = '超长名称_' * 30;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r15_s4_02_');
        realIsar = await _openTestIsar(tempDir, 'r15_s4_02');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        longGroup = ImpactGroup(
          name: longName,
          type: GrenadeType.smoke,
          layerId: 1,
          impactXRatio: 0.5,
          impactYRatio: 0.5,
        );
        emptyFlashGroup = ImpactGroup(
          name: '空_$longName',
          type: GrenadeType.flash,
          layerId: 1,
          impactXRatio: 0.5,
          impactYRatio: 0.5,
        );
        longGrenade = Grenade(
          title: longName,
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        realIsar.writeTxnSync(() {
          realIsar.mapLayers.putSync(layer);
          longGroup.layerId = layer.id;
          emptyFlashGroup.layerId = layer.id;
          realIsar.impactGroups.putAllSync([longGroup, emptyFlashGroup]);
          longGrenade.impactGroupId = longGroup.id;
          realIsar.grenades.putSync(longGrenade);
          longGrenade.layer.value = layer;
          longGrenade.layer.saveSync();
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Column(
                    children: [
                      Wrap(
                        children: [
                          TextButton(
                            onPressed: () => deleteImpactGroup(
                              context: ctx,
                              isar: realIsar,
                              group: longGroup,
                              setPanelState: (_) {},
                              onDeleted: () {},
                            ),
                            child: const Text('触发删组'),
                          ),
                          TextButton(
                            onPressed: () => confirmDeleteGrenadeFromMapList(
                              ctx,
                              longGrenade,
                            ),
                            child: const Text('触发列表删'),
                          ),
                          TextButton(
                            onPressed: () => showAssignGrenadesToGroupDialog(
                              context: ctx,
                              isar: realIsar,
                              group: longGroup,
                              allGrenades: [longGrenade],
                              useLegacyMarkers: false,
                              setPanelState: (_) {},
                              onSaved: () {},
                            ),
                            child: const Text('触发分组分配'),
                          ),
                          TextButton(
                            onPressed: () => showAssignGrenadesToGroupDialog(
                              context: ctx,
                              isar: realIsar,
                              group: emptyFlashGroup,
                              allGrenades: [longGrenade],
                              useLegacyMarkers: false,
                              setPanelState: (_) {},
                              onSaved: () {},
                            ),
                            child: const Text('触发空分配'),
                          ),
                        ],
                      ),
                      Expanded(
                        child: Align(
                          alignment: Alignment.bottomCenter,
                          child: MapClusterListPanelContent(
                            grenades: [longGrenade],
                            cluster: GrenadeCluster(
                              xRatio: 0.3,
                              yRatio: 0.3,
                              grenades: [longGrenade],
                            ),
                            layerId: layer.id,
                            isEditMode: true,
                            isImpactMode: false,
                            useLegacyMarkers: false,
                            selectedImpactTypeFilter: null,
                            selectedImpactGroupId: null,
                            onClosePanel: () {},
                            onSelectImpactFilter: (_, __) {},
                            onStartMoveCluster: () {},
                            onStartMoveImpactCluster: () {},
                            onCreateGrenadeAtCluster: () {},
                            onTapGrenade: (_) {},
                            onStartMoveSingleGrenade: (_) {},
                            onStartMoveSingleGrenadeImpact: (_) {},
                            onClearWallbangLine: (_, __) async {},
                            onOpenImpactAreaDrawing: (_) async {},
                            onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                            onDeleteGrenadesInBatch: (_) async {},
                            onParentRefresh: () {},
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        for (final entry in const [
          ('触发删组', '删除分组', true),
          ('触发列表删', '删除道具', true),
          ('触发分组分配', '分类投掷点到', false),
          ('触发空分配', '没有 闪光 类型的投掷点', false),
        ]) {
          await tester.tap(find.text(entry.$1));
          await tester.pumpAndSettle();
          final dialogFinder = find.byType(AlertDialog);
          expect(dialogFinder, findsOneWidget);
          expect(
            find.descendant(
              of: dialogFinder,
              matching: find.textContaining(entry.$2),
            ),
            findsWidgets,
          );
          final dialog = tester.widget<AlertDialog>(dialogFinder);
          expect(dialog.scrollable, entry.$3);
          expect(tester.takeException(), isNull);
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
        }

        // 左滑长名称道具触发单个删除确认弹窗
        final itemFinder = find.descendant(
          of: find.byType(Dismissible),
          matching: find.text(longName),
        );
        await tester.drag(itemFinder, const Offset(-450, 0));
        await tester.pumpAndSettle();
        expect(find.text('删除道具'), findsOneWidget);
        final dismissDialog =
            tester.widget<AlertDialog>(find.byType(AlertDialog));
        expect(dismissDialog.scrollable, isTrue);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 勾选长名称道具并触发批量删除确认弹窗
        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        await tester.tap(find.text(longName));
        await tester.pump();
        await tester.tap(find.text('删除(1)'));
        await tester.pumpAndSettle();
        expect(find.text('批量删除'), findsOneWidget);
        final batchDialog =
            tester.widget<AlertDialog>(find.byType(AlertDialog));
        expect(batchDialog.scrollable, isTrue);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R19 弹窗与选点页闭合防连点及提交期防穿透回归测试', () {
    testWidgets('R19-S4-01 ImpactPointPickerScreen 校验失败不锁死且确认/关闭/缺层返回连点不穿透底层页',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late MapLayer layer;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r19_s4_01_');
        realIsar = await _openTestIsar(tempDir, 'r19_s4_01');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        realIsar.writeTxnSync(() {
          realIsar.mapLayers.putSync(layer);
        });
      });

      try {
        Offset? pickedResult;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (hostCtx) => Column(
                    children: [
                      const Text('底层哨兵页'),
                      TextButton(
                        onPressed: () async {
                          pickedResult = await Navigator.push<Offset>(
                            hostCtx,
                            MaterialPageRoute(
                              builder: (_) => ImpactPointPickerScreen(
                                grenadeId: 1,
                                throwX: 0.2,
                                throwY: 0.2,
                                layerId: layer.id,
                              ),
                            ),
                          );
                        },
                        child: const Text('打开选点页'),
                      ),
                      TextButton(
                        onPressed: () {
                          Navigator.push<void>(
                            hostCtx,
                            MaterialPageRoute(
                              builder: (_) => const ImpactPointPickerScreen(
                                grenadeId: 2,
                                throwX: 0.2,
                                throwY: 0.2,
                                layerId: 99999,
                              ),
                            ),
                          );
                        },
                        child: const Text('打开缺层页'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1) 未选点确认仅提示不锁死，选点后同帧连点确认只退栈一次
        await tester.tap(find.text('打开选点页'));
        await _pumpUntil(
          tester,
          () => find.text('确认').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认'));
        await tester.pump();
        expect(find.text('请先点击地图选择爆点位置'), findsOneWidget);
        expect(find.byType(ImpactPointPickerScreen), findsOneWidget);
        await _dismissShortSnackBar(tester);

        final imageCenter = tester.getCenter(find.byType(PhotoView));
        await tester.tapAt(imageCenter);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pumpAndSettle();
        final confirmBtn = find.text('确认');
        await tester.tap(confirmBtn);
        await tester.tap(confirmBtn, warnIfMissed: false);
        await tester.pump(const Duration(milliseconds: 16));
        final appBarClose = find.descendant(
          of: find.byType(AppBar),
          matching: find.byIcon(Icons.close),
        );
        await tester.tap(appBarClose, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(pickedResult, isNotNull);
        expect(find.text('底层哨兵页'), findsOneWidget);
        expect(find.byType(ImpactPointPickerScreen), findsNothing);

        // 2) AppBar 关闭按钮同帧连点不穿透底层页
        await tester.tap(find.text('打开选点页'));
        await _pumpUntil(
          tester,
          () => appBarClose.evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await tester.tap(appBarClose);
        await tester.tap(appBarClose, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(find.text('底层哨兵页'), findsOneWidget);
        expect(find.byType(ImpactPointPickerScreen), findsNothing);

        // 3) 关联楼层不存在时 BackButton 连点不穿透底层页
        await tester.tap(find.text('打开缺层页'));
        await _pumpUntil(
          tester,
          () => find.text('关联楼层不存在').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        final backBtn = find.byType(BackButton);
        await tester.tap(backBtn);
        await tester.tap(backBtn, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(find.text('底层哨兵页'), findsOneWidget);
        expect(find.byType(ImpactPointPickerScreen), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'R19-S4-02 map_impact_dialogs 提交期防返回遮罩关闭、外部已关后异步恢复不穿透 MapScreen',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late MapLayer layer;
      late ImpactGroup group;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r19_s4_02_');
        realIsar = await _openTestIsar(tempDir, 'r19_s4_02');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        group = ImpactGroup(
          name: '原始组',
          type: GrenadeType.smoke,
          layerId: 1,
          impactXRatio: 0.5,
          impactYRatio: 0.5,
        );
        grenade = Grenade(
          title: '烟雾1',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        realIsar.writeTxnSync(() {
          realIsar.mapLayers.putSync(layer);
          group.layerId = layer.id;
          realIsar.impactGroups.putSync(group);
          realIsar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
        });
      });

      var writeGate = Completer<void>()..complete();
      final gatedIsar = _MapActionGateIsar(
        realIsar,
        onWriteTxn: () => writeGate.future,
      );
      final cluster = GrenadeCluster(
        xRatio: 0.5,
        yRatio: 0.5,
        grenades: [grenade],
      );
      var deleteCallCount = 0;

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (rootCtx) => Center(
                    child: TextButton(
                      onPressed: () {
                        Navigator.push<void>(
                          rootCtx,
                          MaterialPageRoute(
                            builder: (_) => Scaffold(
                              body: Builder(
                                builder: (mapCtx) => Wrap(
                                  children: [
                                    const Text('MapScreen宿主'),
                                    TextButton(
                                      onPressed: () => showAddImpactGroupDialog(
                                        context: mapCtx,
                                        isar: gatedIsar,
                                        cluster: cluster,
                                        layerId: layer.id,
                                        setPanelState: (_) {},
                                        onCreated: () {},
                                      ),
                                      child: const Text('新增组弹窗'),
                                    ),
                                    TextButton(
                                      onPressed: () =>
                                          showAssignGrenadesToGroupDialog(
                                        context: mapCtx,
                                        isar: gatedIsar,
                                        group: group,
                                        allGrenades: [grenade],
                                        useLegacyMarkers: false,
                                        setPanelState: (_) {},
                                        onSaved: () {},
                                      ),
                                      child: const Text('分配组弹窗'),
                                    ),
                                    TextButton(
                                      onPressed: () =>
                                          showRenameImpactPointDialog(
                                        context: mapCtx,
                                        isar: gatedIsar,
                                        group: group,
                                        onSuccess: () {},
                                      ),
                                      child: const Text('重命名组弹窗'),
                                    ),
                                    TextButton(
                                      onPressed: () => deleteImpactGroup(
                                        context: mapCtx,
                                        isar: realIsar,
                                        group: group,
                                        setPanelState: (_) {},
                                        onDeleted: () => deleteCallCount++,
                                      ),
                                      child: const Text('删除组弹窗'),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                      child: const Text('进入地图宿主'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('进入地图宿主'));
        await tester.pumpAndSettle();
        expect(find.text('MapScreen宿主'), findsOneWidget);

        // 1) showAddImpactGroupDialog 提交期防遮罩/maybePop，外部关闭后异步恢复不穿透
        writeGate = Completer<void>();
        await tester.tap(find.text('新增组弹窗'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '挂起新建组');
        await tester.tap(find.text('创建'));
        await tester.pump();
        await tester.tapAt(const Offset(5, 5));
        await tester.pump();
        expect(find.byType(AlertDialog), findsOneWidget);
        final addDialogElem = tester.element(find.byType(AlertDialog));
        await Navigator.maybePop(addDialogElem);
        await tester.pump();
        expect(find.byType(AlertDialog), findsOneWidget);
        Navigator.of(addDialogElem).pop();
        await tester.pumpAndSettle();
        writeGate.complete();
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pumpAndSettle();
        expect(find.text('MapScreen宿主'), findsOneWidget);

        // 2) showAssignGrenadesToGroupDialog 提交期防遮罩关闭，外部关闭后异步恢复不穿透
        writeGate = Completer<void>();
        await tester.tap(find.text('分配组弹窗'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确定'));
        await tester.pump();
        await tester.tapAt(const Offset(5, 5));
        await tester.pump();
        expect(find.byType(AlertDialog), findsOneWidget);
        final assignDialogElem = tester.element(find.byType(AlertDialog));
        await Navigator.maybePop(assignDialogElem);
        await tester.pump();
        expect(find.byType(AlertDialog), findsOneWidget);
        Navigator.of(assignDialogElem).pop();
        await tester.pumpAndSettle();
        writeGate.complete();
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pumpAndSettle();
        expect(find.text('MapScreen宿主'), findsOneWidget);

        // 3) showRenameImpactPointDialog 提交期防返回，外部关闭后异步恢复不穿透，无变更分支连点不穿透
        writeGate = Completer<void>();
        await tester.tap(find.text('重命名组弹窗'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '改名挂起组');
        await tester.tap(find.text('保存'));
        await tester.pump();
        final renameDialogElem = tester.element(find.byType(AlertDialog));
        await Navigator.maybePop(renameDialogElem);
        await tester.pump();
        expect(find.byType(AlertDialog), findsOneWidget);
        Navigator.of(renameDialogElem).pop();
        await tester.pumpAndSettle();
        writeGate.complete();
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pumpAndSettle();
        expect(find.text('MapScreen宿主'), findsOneWidget);

        await tester.tap(find.text('重命名组弹窗'));
        await tester.pumpAndSettle();
        final saveBtn = find.text('保存');
        await tester.tap(saveBtn);
        await tester.tap(saveBtn, warnIfMissed: false);
        await _pumpUntil(
          tester,
          () => find.byType(AlertDialog).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.text('MapScreen宿主'), findsOneWidget);

        // 4) deleteImpactGroup 同帧连点取消与删除均不穿透 MapScreen 宿主
        await tester.tap(find.text('删除组弹窗'));
        await tester.pumpAndSettle();
        final cancelDeleteBtn = find.text('取消');
        await tester.tap(cancelDeleteBtn);
        await tester.tap(cancelDeleteBtn, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(deleteCallCount, 0);
        expect(find.text('MapScreen宿主'), findsOneWidget);

        await tester.tap(find.text('删除组弹窗'));
        await tester.pumpAndSettle();
        final confirmDeleteBtn = find.text('删除');
        await tester.tap(confirmDeleteBtn);
        await tester.tap(confirmDeleteBtn, warnIfMissed: false);
        await _pumpUntil(tester, () => deleteCallCount == 1);
        await tester.pumpAndSettle();
        expect(deleteCallCount, 1);
        expect(find.text('MapScreen宿主'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        if (!writeGate.isCompleted) {
          writeGate.complete();
        }
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R19-S4-03 map_favorites_and_tags_sheets 跳页/条目防连点及异步建夹改名提交期防穿透',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap gameMap;
      late MapLayer layer;
      late Grenade favGrenade;
      late FavoriteFolder defaultFolder;
      late FavoriteFolder customFolder;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r19_s4_03_');
        realIsar = await _openTestIsar(tempDir, 'r19_s4_03');
        gameMap = GameMap(name: 'Inferno', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        favGrenade = Grenade(
          title: '香蕉道火',
          type: GrenadeType.molotov,
          xRatio: 0.3,
          yRatio: 0.3,
          isFavorite: true,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(gameMap);
          realIsar.mapLayers.putSync(layer);
          gameMap.layers.add(layer);
          gameMap.layers.saveSync();
          realIsar.grenades.putSync(favGrenade);
          favGrenade.layer.value = layer;
          favGrenade.layer.saveSync();
        });
        final baseService = FavoriteFolderService(realIsar);
        defaultFolder = await baseService.getOrCreateDefaultFolder(gameMap.id);
        customFolder = await baseService.createFolder(gameMap.id, '常用战术');
        await baseService.setFavorite(
          favGrenade.id,
          favorite: true,
          folderId: customFolder.id,
        );
      });

      final pushObserver = _PushCountingObserver();
      var createGate = Completer<void>()..complete();
      var renameGate = Completer<void>()..complete();
      final gatedFolderService = _GatedFavoriteFolderService(
        realIsar,
        onCreateGate: () => createGate.future,
        onRenameGate: () => renameGate.future,
      );
      var tappedGrenadeCount = 0;

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              navigatorObservers: [pushObserver],
              home: Scaffold(
                body: Builder(
                  builder: (rootCtx) => Center(
                    child: TextButton(
                      onPressed: () {
                        Navigator.push<void>(
                          rootCtx,
                          MaterialPageRoute(
                            builder: (_) => Scaffold(
                              body: Consumer(
                                builder: (mapCtx, ref, _) => Wrap(
                                  children: [
                                    const Text('MapScreen宿主'),
                                    TextButton(
                                      onPressed: () => showTagFilterSheet(
                                        hostContext: mapCtx,
                                        ref: ref,
                                        gameMap: gameMap,
                                        layerId: layer.id,
                                      ),
                                      child: const Text('标签抽屉'),
                                    ),
                                    TextButton(
                                      onPressed: () =>
                                          showFavoriteFolderManager(
                                        hostContext: mapCtx,
                                        gameMap: gameMap,
                                        folderService: gatedFolderService,
                                        onGrenadeTap: (_) =>
                                            tappedGrenadeCount++,
                                      ),
                                      child: const Text('收藏管理'),
                                    ),
                                    TextButton(
                                      onPressed: () =>
                                          showFavoriteFolderItemsSheet(
                                        hostContext: mapCtx,
                                        gameMap: gameMap,
                                        folderService: gatedFolderService,
                                        folderId: customFolder.id,
                                        onGrenadeTap: (_) =>
                                            tappedGrenadeCount++,
                                      ),
                                      child: const Text('收藏条目'),
                                    ),
                                    TextButton(
                                      onPressed: () =>
                                          showCreateFavoriteFolderDialog(
                                        hostContext: mapCtx,
                                        gameMap: gameMap,
                                        folderService: gatedFolderService,
                                      ),
                                      child: const Text('异步建夹'),
                                    ),
                                    TextButton(
                                      onPressed: () =>
                                          showRenameFavoriteFolderDialog(
                                        hostContext: mapCtx,
                                        folderService: gatedFolderService,
                                        folder: customFolder,
                                      ),
                                      child: const Text('异步改名'),
                                    ),
                                    TextButton(
                                      onPressed: () => showMoveFavoriteDialog(
                                        hostContext: mapCtx,
                                        gameMap: gameMap,
                                        folderService: gatedFolderService,
                                        grenade: favGrenade,
                                        currentFolderId: customFolder.id,
                                      ),
                                      child: const Text('移夹弹窗'),
                                    ),
                                    TextButton(
                                      onPressed: () =>
                                          showDeleteFavoriteFolderDialog(
                                        hostContext: mapCtx,
                                        folderService: gatedFolderService,
                                        folderData: FolderWithGrenades(
                                          folder: defaultFolder,
                                          grenades: const [],
                                        ),
                                      ),
                                      child: const Text('删空夹弹窗'),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                      child: const Text('进入地图宿主'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('进入地图宿主'));
        await tester.pumpAndSettle();

        // 1) showTagFilterSheet 管理标签按钮同帧连点只 push 一次且不穿透
        await tester.tap(find.text('标签抽屉'));
        await _pumpUntil(
          tester,
          () => find.byTooltip('管理标签').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        final pushBefore = pushObserver.pushCount;
        final tagManageBtn = find.byTooltip('管理标签');
        await tester.tap(tagManageBtn);
        await tester.tap(tagManageBtn, warnIfMissed: false);
        await _pumpUntil(
          tester,
          () => find.byType(TagManagerScreen).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        expect(pushObserver.pushCount - pushBefore, 1);
        Navigator.of(tester.element(find.byType(TagManagerScreen))).pop();
        await tester.pumpAndSettle();
        expect(find.text('MapScreen宿主'), findsOneWidget);

        // 2) showFavoriteFolderManager 同帧连点文件夹仅打开一个 ItemsSheet
        await tester.tap(find.text('收藏管理'));
        await _pumpUntil(
          tester,
          () => find.text('常用战术').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        final pushBeforeManagerTap = pushObserver.pushCount;
        final folderTile = find.text('常用战术');
        await tester.tap(folderTile);
        await tester.tap(folderTile, warnIfMissed: false);
        await _pumpUntil(
          tester,
          () => find.text('香蕉道火').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(pushObserver.pushCount - pushBeforeManagerTap, 1);
        Navigator.of(tester.element(find.text('香蕉道火'))).pop();
        await tester.pumpAndSettle();
        expect(find.text('MapScreen宿主'), findsOneWidget);

        // 3) showFavoriteFolderItemsSheet 同帧连点道具仅回调一次且不穿透
        await tester.tap(find.text('收藏条目'));
        await _pumpUntil(
          tester,
          () => find.text('香蕉道火').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        final itemTile = find.text('香蕉道火');
        await tester.tap(itemTile);
        await tester.tap(itemTile, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(tappedGrenadeCount, 1);
        expect(find.text('MapScreen宿主'), findsOneWidget);

        // 4) showCreateFavoriteFolderDialog 提交期防返回/外部关后恢复不穿透
        createGate = Completer<void>();
        await tester.tap(find.text('异步建夹'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '新建挂起夹');
        await tester.tap(find.text('创建'));
        await tester.pump();
        final createDlgElem = tester.element(find.byType(AlertDialog));
        await tester.tapAt(const Offset(5, 5));
        await tester.pump();
        expect(find.byType(AlertDialog), findsOneWidget);
        await Navigator.maybePop(createDlgElem);
        await tester.pump();
        expect(find.byType(AlertDialog), findsOneWidget);
        Navigator.of(createDlgElem).pop();
        await tester.pumpAndSettle();
        createGate.complete();
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pumpAndSettle();
        expect(find.text('MapScreen宿主'), findsOneWidget);

        // 5) showRenameFavoriteFolderDialog 提交期防返回/外部关后恢复不穿透，无变更连点不穿透
        renameGate = Completer<void>();
        await tester.tap(find.text('异步改名'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '常用战术_改');
        await tester.tap(find.text('保存'));
        await tester.pump();
        final renameDlgElem = tester.element(find.byType(AlertDialog));
        await tester.tapAt(const Offset(5, 5));
        await tester.pump();
        expect(find.byType(AlertDialog), findsOneWidget);
        await Navigator.maybePop(renameDlgElem);
        await tester.pump();
        expect(find.byType(AlertDialog), findsOneWidget);
        Navigator.of(renameDlgElem).pop();
        await tester.pumpAndSettle();
        renameGate.complete();
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pumpAndSettle();
        expect(find.text('MapScreen宿主'), findsOneWidget);

        await tester.tap(find.text('异步改名'));
        await tester.pumpAndSettle();
        final saveRenameBtn = find.text('保存');
        await tester.tap(saveRenameBtn);
        await tester.tap(saveRenameBtn, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(find.text('MapScreen宿主'), findsOneWidget);

        // 6) showMoveFavoriteDialog 与 showDeleteFavoriteFolderDialog 同帧连点不穿透
        await tester.tap(find.text('移夹弹窗'));
        await _pumpUntil(
          tester,
          () => find.text('移动到收藏夹').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        final moveCancel = find.text('取消');
        await tester.tap(moveCancel);
        await tester.tap(moveCancel, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(find.text('MapScreen宿主'), findsOneWidget);

        await tester.tap(find.text('删空夹弹窗'));
        await tester.pumpAndSettle();
        final delCancel = find.text('取消');
        await tester.tap(delCancel);
        await tester.tap(delCancel, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(find.text('MapScreen宿主'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        if (!createGate.isCompleted) createGate.complete();
        if (!renameGate.isCompleted) renameGate.complete();
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R19-S4-04 showSpawnPointBottomSheet 与列表/聚类删除确认弹窗同帧连点不穿透底层页',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late MapLayer layer;
      late Grenade g1;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r19_s4_04_');
        realIsar = await _openTestIsar(tempDir, 'r19_s4_04');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: '中路过点烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        realIsar.writeTxnSync(() {
          realIsar.mapLayers.putSync(layer);
          realIsar.grenades.putSync(g1);
          g1.layer.value = layer;
          g1.layer.saveSync();
        });
      });

      var spawnCreateCount = 0;
      bool? listDeleteConfirmed;
      var batchDeleteCalls = 0;

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              isarProvider.overrideWithValue(realIsar),
              isEditModeProvider.overrideWith((ref) => true),
            ],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (rootCtx) => Center(
                    child: TextButton(
                      onPressed: () {
                        Navigator.push<void>(
                          rootCtx,
                          MaterialPageRoute(
                            builder: (_) => Scaffold(
                              body: Consumer(
                                builder: (mapCtx, ref, _) => Column(
                                  children: [
                                    const Text('MapScreen宿主'),
                                    Wrap(
                                      children: [
                                        TextButton(
                                          onPressed: () =>
                                              showSpawnPointBottomSheet(
                                            context: mapCtx,
                                            ref: ref,
                                            spawn:
                                                const SpawnPoint(1, 0.2, 0.3),
                                            isCT: true,
                                            layerId: layer.id,
                                            onCreateAtSpawn: (_, __) =>
                                                spawnCreateCount++,
                                          ),
                                          child: const Text('出生点抽屉'),
                                        ),
                                        TextButton(
                                          onPressed: () async {
                                            listDeleteConfirmed =
                                                await confirmDeleteGrenadeFromMapList(
                                              mapCtx,
                                              g1,
                                            );
                                          },
                                          child: const Text('列表删确认'),
                                        ),
                                      ],
                                    ),
                                    Expanded(
                                      child: Align(
                                        alignment: Alignment.bottomCenter,
                                        child: MapClusterListPanelContent(
                                          grenades: [g1],
                                          cluster: GrenadeCluster(
                                            xRatio: 0.4,
                                            yRatio: 0.4,
                                            grenades: [g1],
                                          ),
                                          layerId: layer.id,
                                          isEditMode: true,
                                          isImpactMode: false,
                                          useLegacyMarkers: false,
                                          selectedImpactTypeFilter: null,
                                          selectedImpactGroupId: null,
                                          onClosePanel: () {},
                                          onSelectImpactFilter: (_, __) {},
                                          onStartMoveCluster: () {},
                                          onStartMoveImpactCluster: () {},
                                          onCreateGrenadeAtCluster: () {},
                                          onTapGrenade: (_) {},
                                          onStartMoveSingleGrenade: (_) {},
                                          onStartMoveSingleGrenadeImpact:
                                              (_) {},
                                          onClearWallbangLine: (_, __) async {},
                                          onOpenImpactAreaDrawing: (_) async {},
                                          onOpenGroupImpactAreaDrawing:
                                              (_, __, ___) async {},
                                          onDeleteGrenadesInBatch: (_) async {
                                            batchDeleteCalls++;
                                          },
                                          onParentRefresh: () {},
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                      child: const Text('进入地图宿主'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('进入地图宿主'));
        await tester.pumpAndSettle();

        // 1) showSpawnPointBottomSheet 同帧连点只回调一次且不穿透
        await tester.tap(find.text('出生点抽屉'));
        await tester.pumpAndSettle();
        final createAtSpawnBtn = find.text('在此位置创建道具');
        await tester.tap(createAtSpawnBtn);
        await tester.tap(createAtSpawnBtn, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(spawnCreateCount, 1);
        expect(find.text('MapScreen宿主'), findsOneWidget);

        // 2) confirmDeleteGrenadeFromMapList 同帧连点删除不穿透
        await tester.tap(find.text('列表删确认'));
        await tester.pumpAndSettle();
        final listDelBtn = find.text('删除');
        await tester.tap(listDelBtn);
        await tester.tap(listDelBtn, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(listDeleteConfirmed, isTrue);
        expect(find.text('MapScreen宿主'), findsOneWidget);

        // 3) MapClusterListPanelContent 批量删除弹窗同帧连点不穿透
        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        await tester.tap(find.text('中路过点烟'));
        await tester.pump();
        await tester.tap(find.text('删除(1)'));
        await tester.pumpAndSettle();
        final batchCancelBtn = find.text('取消');
        await tester.tap(batchCancelBtn);
        await tester.tap(batchCancelBtn, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(batchDeleteCalls, 0);
        expect(find.text('MapScreen宿主'), findsOneWidget);

        // 4) 左滑删除确认弹窗同帧连点删除只触发一次且不穿透
        await tester.tap(find.byIcon(Icons.close).first);
        await tester.pump();
        final itemFinder = find.descendant(
          of: find.byType(Dismissible),
          matching: find.text('中路过点烟'),
        );
        await tester.drag(itemFinder, const Offset(-450, 0));
        await tester.pumpAndSettle();
        final swipeDelBtn = find.text('删除');
        await tester.tap(swipeDelBtn);
        await tester.tap(swipeDelBtn, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(batchDeleteCalls, 1);
        expect(find.text('MapScreen宿主'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R24-S4 爆点分组异步查库关库竞态回归测试', () {
    testWidgets(
        'R24-S4-01 loadImpactGroups 异步查库间隙关库安全返回空列表且 _reloadGroups 不触发未捕获异步异常',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir1;
      late Isar realIsar1;
      late MapLayer layer1;
      late Grenade grenade1;

      await tester.runAsync(() async {
        tempDir1 = await Directory.systemTemp.createTemp('r24_s4_01_a_');
        realIsar1 = await _openTestIsar(tempDir1, 'r24_s4_01_a');
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        layer1 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade1 = Grenade(
          title: 'A大过点烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        realIsar1.writeTxnSync(() {
          realIsar1.gameMaps.putSync(map);
          realIsar1.mapLayers.putSync(layer1);
          layer1.map.value = map;
          layer1.map.saveSync();
          map.layers.add(layer1);
          map.layers.saveSync();
          final group = ImpactGroup(
            name: 'A大烟分组',
            type: GrenadeType.smoke,
            impactXRatio: 0.5,
            impactYRatio: 0.5,
            layerId: layer1.id,
          );
          realIsar1.impactGroups.putSync(group);
          grenade1.impactGroupId = group.id;
          realIsar1.grenades.putSync(grenade1);
          grenade1.layer.value = layer1;
          grenade1.layer.saveSync();
        });
      });

      var isar1Closed = false;
      try {
        final grenadesEntered = Completer<void>();
        final grenadesGate = Completer<void>();
        final gateIsar1 = _MapActionGateIsar(
          realIsar1,
          onGrenadesFindAll: () async {
            if (!grenadesEntered.isCompleted) grenadesEntered.complete();
            await grenadesGate.future;
          },
        );
        final cluster1 = GrenadeCluster(
          xRatio: 0.5,
          yRatio: 0.5,
          grenades: [grenade1],
        );

        // 1) 在 impactGroups 查询完成后的 grenade 查询间隙关闭 Isar，loadImpactGroups 应安全返回空列表
        List<ImpactGroup>? loaded;
        var future1Done = false;
        unawaited(
          loadImpactGroups(gateIsar1, cluster1, layer1.id).then((v) {
            loaded = v;
            future1Done = true;
          }),
        );
        await _pumpUntil(tester, () => grenadesEntered.isCompleted);
        expect(grenadesEntered.isCompleted, isTrue);
        await tester.runAsync(() async {
          await realIsar1.close(deleteFromDisk: true);
          isar1Closed = true;
          if (await tempDir1.exists()) {
            await tempDir1.delete(recursive: true);
          }
        });
        grenadesGate.complete();
        await _pumpUntil(tester, () => future1Done);
        expect(future1Done, isTrue);
        expect(loaded, isEmpty);
      } finally {
        if (!isar1Closed) {
          await _closeTestIsarSafely(tester, realIsar1, tempDir1);
        }
      }

      late Directory tempDir2;
      late Isar realIsar2;
      late MapLayer layer2;
      late Grenade grenade2;

      await tester.runAsync(() async {
        tempDir2 = await Directory.systemTemp.createTemp('r24_s4_01_b_');
        realIsar2 = await _openTestIsar(tempDir2, 'r24_s4_01_b');
        final map = GameMap(name: 'Inferno', backgroundPath: '');
        layer2 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade2 = Grenade(
          title: '香蕉道烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        realIsar2.writeTxnSync(() {
          realIsar2.gameMaps.putSync(map);
          realIsar2.mapLayers.putSync(layer2);
          layer2.map.value = map;
          layer2.map.saveSync();
          map.layers.add(layer2);
          map.layers.saveSync();
          final group = ImpactGroup(
            name: '香蕉道分组',
            type: GrenadeType.smoke,
            impactXRatio: 0.5,
            impactYRatio: 0.5,
            layerId: layer2.id,
          );
          realIsar2.impactGroups.putSync(group);
          grenade2.impactGroupId = group.id;
          realIsar2.grenades.putSync(grenade2);
          grenade2.layer.value = layer2;
          grenade2.layer.saveSync();
        });
      });

      var isar2Closed = false;
      try {
        final panelEntered = Completer<void>();
        final panelGate = Completer<void>();
        final gateIsar2 = _MapActionGateIsar(
          realIsar2,
          onGrenadesFindAll: () async {
            if (!panelEntered.isCompleted) panelEntered.complete();
            await panelGate.future;
          },
        );
        final cluster2 = GrenadeCluster(
          xRatio: 0.5,
          yRatio: 0.5,
          grenades: [grenade2],
        );

        // 2) _reloadGroups 异步查库挂起期间关闭 Isar，释放门闩后不触发未捕获异步异常
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar2)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: MapClusterListPanelContent(
                  grenades: [grenade2],
                  cluster: cluster2,
                  layerId: layer2.id,
                  isEditMode: true,
                  isImpactMode: true,
                  useLegacyMarkers: false,
                  selectedImpactTypeFilter: null,
                  selectedImpactGroupId: null,
                  onClosePanel: () {},
                  onSelectImpactFilter: (_, __) {},
                  onStartMoveCluster: () {},
                  onStartMoveImpactCluster: () {},
                  onCreateGrenadeAtCluster: () {},
                  onTapGrenade: (_) {},
                  onStartMoveSingleGrenade: (_) {},
                  onStartMoveSingleGrenadeImpact: (_) {},
                  onClearWallbangLine: (_, __) async {},
                  onOpenImpactAreaDrawing: (_) async {},
                  onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                  onDeleteGrenadesInBatch: (_) async {},
                  onParentRefresh: () {},
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(tester, () => panelEntered.isCompleted);
        expect(panelEntered.isCompleted, isTrue);
        await tester.runAsync(() async {
          await realIsar2.close(deleteFromDisk: true);
          isar2Closed = true;
          if (await tempDir2.exists()) {
            await tempDir2.delete(recursive: true);
          }
        });
        panelGate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(tester.takeException(), isNull);
      } finally {
        if (!isar2Closed) {
          await _closeTestIsarSafely(tester, realIsar2, tempDir2);
        }
      }

      late Directory tempDir3;
      late Isar realIsar3;
      late MapLayer layer3;
      late Grenade grenade3;

      await tester.runAsync(() async {
        tempDir3 = await Directory.systemTemp.createTemp('r24_s4_01_c_');
        realIsar3 = await _openTestIsar(tempDir3, 'r24_s4_01_c');
        final map = GameMap(name: 'Dust2', backgroundPath: '');
        layer3 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade3 = Grenade(
          title: '中门烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        realIsar3.writeTxnSync(() {
          realIsar3.gameMaps.putSync(map);
          realIsar3.mapLayers.putSync(layer3);
          layer3.map.value = map;
          layer3.map.saveSync();
          map.layers.add(layer3);
          map.layers.saveSync();
          final group = ImpactGroup(
            name: '中门分组',
            type: GrenadeType.smoke,
            impactXRatio: 0.5,
            impactYRatio: 0.5,
            layerId: layer3.id,
          );
          realIsar3.impactGroups.putSync(group);
          grenade3.impactGroupId = group.id;
          realIsar3.grenades.putSync(grenade3);
          grenade3.layer.value = layer3;
          grenade3.layer.saveSync();
        });
      });

      try {
        var throwGateCalled = false;
        final throwGateIsar = _MapActionGateIsar(
          realIsar3,
          onGrenadesFindAll: () async {
            throwGateCalled = true;
            throw IsarError('simulated isar error while open');
          },
        );
        final cluster3 = GrenadeCluster(
          xRatio: 0.5,
          yRatio: 0.5,
          grenades: [grenade3],
        );

        // 3) 库仍开启时若抛出 IsarError 并被重抛，_reloadGroups 派生 Future 也不触发未捕获异常
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(throwGateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: MapClusterListPanelContent(
                  grenades: [grenade3],
                  cluster: cluster3,
                  layerId: layer3.id,
                  isEditMode: true,
                  isImpactMode: true,
                  useLegacyMarkers: false,
                  selectedImpactTypeFilter: null,
                  selectedImpactGroupId: null,
                  onClosePanel: () {},
                  onSelectImpactFilter: (_, __) {},
                  onStartMoveCluster: () {},
                  onStartMoveImpactCluster: () {},
                  onCreateGrenadeAtCluster: () {},
                  onTapGrenade: (_) {},
                  onStartMoveSingleGrenade: (_) {},
                  onStartMoveSingleGrenadeImpact: (_) {},
                  onClearWallbangLine: (_, __) async {},
                  onOpenImpactAreaDrawing: (_) async {},
                  onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                  onDeleteGrenadesInBatch: (_) async {},
                  onParentRefresh: () {},
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(tester, () => throwGateCalled);
        expect(throwGateCalled, isTrue);
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar3, tempDir3);
      }
    });
  });

  group('R25-02/R25-03/R25-04 关库保护、拖拽摇杆锁复位与爆点区绘制防重入回归测试', () {
    testWidgets('R25-02 收藏夹建改删移与取消收藏在关库态不假成功且层链接安全渲染',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap gameMap;
      late MapLayer layer;
      late FavoriteFolder customFolder;
      late FavoriteFolder targetFolder;
      late Grenade favGrenade;
      late Grenade unloadedGrenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r25_02_fav_');
        realIsar = await _openTestIsar(tempDir, 'r25_02_fav');
        gameMap = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'A点层', assetPath: '', sortOrder: 0);
        favGrenade = Grenade(
          title: 'R25收藏烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(gameMap);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = gameMap;
          layer.map.saveSync();
          gameMap.layers.add(layer);
          gameMap.layers.saveSync();
          realIsar.grenades.putSync(favGrenade);
          favGrenade.layer.value = layer;
          favGrenade.layer.saveSync();
        });
        final realSvc = FavoriteFolderService(realIsar);
        customFolder = await realSvc.createFolder(gameMap.id, '战术夹A');
        targetFolder = await realSvc.createFolder(gameMap.id, '战术夹B');
        await realSvc.setFavorite(
          favGrenade.id,
          favorite: true,
          folderId: customFolder.id,
        );
        unloadedGrenade = realIsar.grenades.getSync(favGrenade.id)!;
      });

      var forceClosed = false;
      var isarClosed = false;
      final controlledIsar = _ControllableOpenIsar(
        realIsar,
        isOpenOverride: () => forceClosed ? false : realIsar.isOpen,
        onWriteTxnCalled: () {},
      );
      Completer<void>? createGate;
      Completer<void>? renameGate;
      Completer<void>? deleteGate;
      Completer<void>? moveGate;
      Completer<void>? setFavoriteGate;
      var useSyntheticItemsStream = false;
      late final StreamController<List<FolderWithGrenades>> syntheticController;
      syntheticController =
          StreamController<List<FolderWithGrenades>>.broadcast();

      final gatedService = _R25FavoriteFolderService(
        controlledIsar,
        onCreateGate: () => createGate?.future ?? Future.value(),
        onRenameGate: () => renameGate?.future ?? Future.value(),
        onDeleteGate: () => deleteGate?.future ?? Future.value(),
        onMoveGate: () => moveGate?.future ?? Future.value(),
        onSetFavoriteGate: () => setFavoriteGate?.future ?? Future.value(),
        watchOverride: (mapId) {
          if (useSyntheticItemsStream) {
            return syntheticController.stream;
          }
          return null;
        },
      );

      Future<void> clearSnackBars() async {
        ScaffoldMessenger.of(tester.element(find.text('R25宿主')))
            .clearSnackBars();
        await tester.pump();
      }

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (hostCtx) => Column(
                    children: [
                      const Text('R25宿主'),
                      TextButton(
                        onPressed: () => showCreateFavoriteFolderDialog(
                          hostContext: hostCtx,
                          gameMap: gameMap,
                          folderService: gatedService,
                        ),
                        child: const Text('打开新建夹'),
                      ),
                      TextButton(
                        onPressed: () => showRenameFavoriteFolderDialog(
                          hostContext: hostCtx,
                          folderService: gatedService,
                          folder: customFolder,
                        ),
                        child: const Text('打开重命名夹'),
                      ),
                      TextButton(
                        onPressed: () => showDeleteFavoriteFolderDialog(
                          hostContext: hostCtx,
                          folderService: gatedService,
                          folderData: FolderWithGrenades(
                            folder: targetFolder,
                            grenades: const [],
                          ),
                        ),
                        child: const Text('打开删除夹'),
                      ),
                      TextButton(
                        onPressed: () => showMoveFavoriteDialog(
                          hostContext: hostCtx,
                          gameMap: gameMap,
                          folderService: gatedService,
                          grenade: unloadedGrenade,
                          currentFolderId: customFolder.id,
                        ),
                        child: const Text('打开移动夹'),
                      ),
                      TextButton(
                        onPressed: () => showFavoriteFolderItemsSheet(
                          hostContext: hostCtx,
                          gameMap: gameMap,
                          folderService: gatedService,
                          folderId: customFolder.id,
                          onGrenadeTap: (_) {},
                        ),
                        child: const Text('打开条目抽屉'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1) 新建收藏夹：挂起写库期间关库不 pop(true) 也不提示收藏夹已创建
        createGate = Completer<void>();
        await tester.tap(find.text('打开新建夹'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '挂起关库夹');
        await tester.tap(find.text('创建'));
        await tester.pump();
        forceClosed = true;
        createGate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('收藏夹已创建'), findsNothing);
        expect(find.text('数据库已关闭，操作未执行'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 2) 新建收藏夹：预关库直接点创建不假成功
        await tester.tap(find.text('打开新建夹'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '预关库夹');
        await tester.tap(find.text('创建'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('收藏夹已创建'), findsNothing);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 3) 重命名收藏夹：预关库点击保存不误跳过校验也不假成功
        await tester.tap(find.text('打开重命名夹'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '战术夹A_改1');
        await tester.tap(find.text('保存'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('收藏夹已重命名'), findsNothing);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 4) 重命名收藏夹：开库查重后在 renameFolder 挂起期间关库，不 pop(true) 且不弹成功
        forceClosed = false;
        renameGate = Completer<void>();
        await tester.tap(find.text('打开重命名夹'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '战术夹A_改2');
        await tester.tap(find.text('保存'));
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        forceClosed = true;
        renameGate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('收藏夹已重命名'), findsNothing);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 5) 删除收藏夹：写库挂起期间关库不提示收藏夹已删除
        forceClosed = false;
        deleteGate = Completer<void>();
        await tester.tap(find.text('打开删除夹'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除'));
        await tester.pump();
        forceClosed = true;
        deleteGate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();
        expect(find.text('收藏夹已删除'), findsNothing);
        expect(find.text('数据库已关闭，操作未执行'), findsOneWidget);
        await clearSnackBars();

        // 6) 移动收藏夹：写库挂起期间关库不提示已移动收藏夹
        forceClosed = false;
        moveGate = Completer<void>();
        await tester.tap(find.text('打开移动夹'));
        await _pumpUntil(
          tester,
          () => find.text('移动到收藏夹').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('确定'));
        await tester.pump();
        forceClosed = true;
        moveGate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();
        expect(find.text('已移动收藏夹'), findsNothing);
        expect(find.text('数据库已关闭，操作未执行'), findsOneWidget);
        await clearSnackBars();

        // 7) 收藏夹条目抽屉：预关库与挂起期间关库点击取消收藏不假成功
        forceClosed = false;
        await tester.tap(find.text('打开条目抽屉'));
        await _pumpUntil(
          tester,
          () => find.text('R25收藏烟').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        forceClosed = true;
        await tester.tap(find.byType(PopupMenuButton<String>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('取消收藏'));
        await tester.pumpAndSettle();
        expect(find.text('已取消收藏'), findsNothing);
        expect(find.text('数据库已关闭，操作未执行'), findsOneWidget);
        await clearSnackBars();

        // 8) 取消收藏写库挂起期间关库也不提示已取消收藏
        forceClosed = false;
        setFavoriteGate = Completer<void>();
        await tester.tap(find.byType(PopupMenuButton<String>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('取消收藏'));
        await tester.pump();
        forceClosed = true;
        setFavoriteGate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();
        expect(find.text('已取消收藏'), findsNothing);
        expect(find.text('数据库已关闭，操作未执行'), findsOneWidget);
        await clearSnackBars();
        Navigator.of(tester.element(find.text('R25收藏烟'))).pop();
        await tester.pumpAndSettle();

        // 9) 真实关库后重绘未加载 layer 的收藏条目不抛 IsarError，安全降级为未知楼层
        final freshUnloaded = realIsar.grenades.getSync(favGrenade.id)!;
        await _closeTestIsarSafely(tester, realIsar, tempDir);
        isarClosed = true;
        useSyntheticItemsStream = true;
        expect(freshUnloaded.layer.isLoaded, isFalse);
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (hostCtx) => TextButton(
                    onPressed: () => showFavoriteFolderItemsSheet(
                      hostContext: hostCtx,
                      gameMap: gameMap,
                      folderService: gatedService,
                      folderId: customFolder.id,
                      onGrenadeTap: (_) {},
                    ),
                    child: const Text('关库打开条目抽屉'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('关库打开条目抽屉'));
        await tester.pumpAndSettle();
        syntheticController.add([
          FolderWithGrenades(
            folder: customFolder,
            grenades: [freshUnloaded],
          ),
        ]);
        await tester.pumpAndSettle();
        expect(find.text('R25收藏烟'), findsOneWidget);
        expect(find.textContaining('未知楼层'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        if (createGate != null && !createGate.isCompleted) {
          createGate.complete();
        }
        if (renameGate != null && !renameGate.isCompleted) {
          renameGate.complete();
        }
        if (deleteGate != null && !deleteGate.isCompleted) {
          deleteGate.complete();
        }
        if (moveGate != null && !moveGate.isCompleted) {
          moveGate.complete();
        }
        if (setFavoriteGate != null && !setFavoriteGate.isCompleted) {
          setFavoriteGate.complete();
        }
        await syntheticController.close();
        if (!isarClosed) {
          await _closeTestIsarSafely(tester, realIsar, tempDir);
        }
      }
    });

    testWidgets('R25-03 摇杆与拖拽关库跳过或异常后交互锁正常复位，搜索与收藏栏关库安全早退',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prevSettings = globalSettingsService;
      globalSettingsService = _JoystickMoveSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);
      SharedPreferences.setMockInitialValues({
        'joystick_opacity': 0.8,
        'joystick_speed': 5,
      });
      addTearDown(() => SharedPreferences.setMockInitialValues({}));

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade g1;
      late Grenade g2;
      late FavoriteFolder folder;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r25_03_map_');
        realIsar = await _openTestIsar(tempDir, 'r25_03_map');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: 'R25闭库摇杆烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.30,
          yRatio: 0.35,
        )
          ..impactXRatio = 0.65
          ..impactYRatio = 0.35;
        g2 = Grenade(
          title: 'R25备用对比闪',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.70,
          yRatio: 0.65,
        )
          ..impactXRatio = 0.25
          ..impactYRatio = 0.65;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putAllSync([g1, g2]);
          g1.layer.value = layer;
          g1.layer.saveSync();
          g2.layer.value = layer;
          g2.layer.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
        final favSvc = FavoriteFolderService(realIsar);
        folder = await favSvc.createFolder(map.id, 'R25收藏夹');
        await favSvc.setFavorite(g1.id, favorite: true, folderId: folder.id);
      });

      var forceClosed = false;
      var writeTxnSyncCount = 0;
      var throwOnWriteTxnSync = false;
      final controlledIsar = _ControllableOpenIsar(
        realIsar,
        isOpenOverride: () => forceClosed ? false : realIsar.isOpen,
        onWriteTxnCalled: () {},
        onWriteTxnSyncCalled: () {
          writeTxnSyncCount++;
          if (throwOnWriteTxnSync) {
            throw StateError('simulated writeTxnSync error');
          }
        },
      );

      try {
        // 1) 摇杆移动投掷点与爆点：验证抛错时 try...finally 复位交互锁，以及关库时安全跳过写库
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        final longPressThrowErr =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.30, 0.35));
        await tester.pump(const Duration(milliseconds: 650));
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        await longPressThrowErr.up();
        await tester.pump();
        throwOnWriteTxnSync = true;
        await tester.tap(find.text('确认'));
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.textContaining('保存失败:'), findsOneWidget);
        throwOnWriteTxnSync = false;
        await tester.pumpAndSettle();
        await _dismissShortSnackBar(tester);
        await _tapMapAndOpenPanel(
          tester,
          0.70,
          0.65,
          () => find.text('R25备用对比闪').evaluate().isNotEmpty,
        );
        await tester.tap(find.byIcon(Icons.close).last);
        await tester.pumpAndSettle();

        final longPressThrowClosed =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.30, 0.35));
        await tester.pump(const Duration(milliseconds: 650));
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        await longPressThrowClosed.up();
        await tester.pump();
        writeTxnSyncCount = 0;
        forceClosed = true;
        await tester.tap(find.text('确认'));
        await tester.pumpAndSettle();
        expect(writeTxnSyncCount, 0);
        expect(find.byType(JoystickBottomSheet), findsNothing);
        expect(find.text('✓ 点位已移动'), findsNothing);

        forceClosed = false;
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        final longPressImpactErr =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.65, 0.35));
        await tester.pump(const Duration(milliseconds: 650));
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        await longPressImpactErr.up();
        await tester.pump();
        throwOnWriteTxnSync = true;
        await tester.tap(find.text('确认'));
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.textContaining('保存失败:'), findsOneWidget);
        throwOnWriteTxnSync = false;
        await tester.pumpAndSettle();
        await _dismissShortSnackBar(tester);
        await _tapMapAndOpenPanel(
          tester,
          0.25,
          0.65,
          () => find.text('R25备用对比闪').evaluate().isNotEmpty,
        );
        await tester.tap(find.byIcon(Icons.close).last);
        await tester.pumpAndSettle();

        final longPressImpactClosed =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.65, 0.35));
        await tester.pump(const Duration(milliseconds: 650));
        await _pumpUntil(
          tester,
          () => find.byType(JoystickBottomSheet).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        await longPressImpactClosed.up();
        await tester.pump();
        writeTxnSyncCount = 0;
        forceClosed = true;
        await tester.tap(find.text('确认'));
        await tester.pumpAndSettle();
        expect(writeTxnSyncCount, 0);
        expect(find.byType(JoystickBottomSheet), findsNothing);
        expect(find.text('✓ 爆点已移动'), findsNothing);

        // 2) 切到拖拽模式：验证投掷簇/爆点簇拖拽松手时关库跳过及抛错后 try...finally 复位锁
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        forceClosed = false;
        globalSettingsService = _DragMoveSettingsService();
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        // 投掷簇拖拽结束时 writeTxnSync 抛错：try...finally 复位拖拽状态，恢复后可继续打开面板
        throwOnWriteTxnSync = true;
        final dragThrowErr =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.30, 0.35));
        await tester.pump(const Duration(milliseconds: 650));
        await dragThrowErr.moveBy(const Offset(40, 0));
        await tester.pump();
        await dragThrowErr.up();
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.textContaining('保存失败:'), findsOneWidget);
        throwOnWriteTxnSync = false;
        await _dismissShortSnackBar(tester);
        await _tapMapAndOpenPanel(
          tester,
          0.70,
          0.65,
          () => find.text('R25备用对比闪').evaluate().isNotEmpty,
        );
        await tester.tap(find.byIcon(Icons.close).last);
        await tester.pumpAndSettle();

        // 爆点簇拖拽结束时 writeTxnSync 抛错：try...finally 复位拖拽状态，恢复后可继续打开面板
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _dismissShortSnackBar(tester);
        throwOnWriteTxnSync = true;
        final dragImpactErr =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.65, 0.35));
        await tester.pump(const Duration(milliseconds: 650));
        await dragImpactErr.moveBy(const Offset(40, 0));
        await tester.pump();
        await dragImpactErr.up();
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.textContaining('保存失败:'), findsOneWidget);
        throwOnWriteTxnSync = false;
        await _dismissShortSnackBar(tester);
        await _tapMapAndOpenPanel(
          tester,
          0.25,
          0.65,
          () => find.text('R25备用对比闪').evaluate().isNotEmpty,
        );
        await tester.tap(find.byIcon(Icons.close).last);
        await tester.pumpAndSettle();

        // 爆点簇拖拽结束时关库：不触发 writeTxnSync
        final dragImpactClosed =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.65, 0.35));
        await tester.pump(const Duration(milliseconds: 650));
        await dragImpactClosed.moveBy(const Offset(40, 0));
        await tester.pump();
        writeTxnSyncCount = 0;
        forceClosed = true;
        await dragImpactClosed.up();
        await tester.pumpAndSettle();
        expect(writeTxnSyncCount, 0);

        // 3) 退出编辑态验证搜索结果选中与收藏栏点击在关库态安全早退不抛 IsarError
        forceClosed = false;
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        await tester.enterText(find.byType(TextField).first, 'R25闭库摇杆烟');
        await tester.pumpAndSettle();
        forceClosed = true;
        await tester.tap(find.text('R25闭库摇杆烟').last);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        forceClosed = false;
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        await _pumpUntil(
          tester,
          () => find.textContaining('R25收藏夹').evaluate().isNotEmpty,
        );
        await tester.tap(find.textContaining('R25收藏夹'));
        await _pumpUntil(
          tester,
          () => find.text('R25闭库摇杆烟').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        forceClosed = true;
        await tester.tap(find.text('R25闭库摇杆烟').last);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'R25-04 单道具 _openImpactAreaDrawing 同帧连点防重入且关库守卫不压入 AreaDrawScreen',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade g1;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r25_04_draw_');
        realIsar = await _openTestIsar(tempDir, 'r25_04_draw');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: 'R25单点爆区烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.35,
          yRatio: 0.35,
        )
          ..impactXRatio = 0.60
          ..impactYRatio = 0.60;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putSync(g1);
          g1.layer.value = layer;
          g1.layer.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      var forceClosed = false;
      final controlledIsar = _ControllableOpenIsar(
        realIsar,
        isOpenOverride: () => forceClosed ? false : realIsar.isOpen,
        onWriteTxnCalled: () {},
      );
      final pushObserver = _PushCountingObserver();

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              navigatorObservers: [pushObserver],
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.60,
          0.60,
          () => find.byTooltip('绘制爆点区域').evaluate().isNotEmpty,
        );

        final pushBefore = pushObserver.pushCount;
        final drawBtn = find.byTooltip('绘制爆点区域');
        await tester.tap(drawBtn);
        await tester.tap(drawBtn, warnIfMissed: false);
        await _pumpUntil(
          tester,
          () => find.byType(AreaDrawScreen).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        expect(pushObserver.pushCount - pushBefore, 1);
        expect(find.byType(AreaDrawScreen), findsOneWidget);

        Navigator.of(tester.element(find.byType(AreaDrawScreen))).pop();
        await tester.pumpAndSettle();

        // 返回后重新点开面板并验证防重入锁已复位，关库态下不再打开
        await _tapMapAndOpenPanel(
          tester,
          0.60,
          0.60,
          () => find.byTooltip('绘制爆点区域').evaluate().isNotEmpty,
        );
        final pushBeforeSecond = pushObserver.pushCount;
        await tester.tap(find.byTooltip('绘制爆点区域'));
        await _pumpUntil(
          tester,
          () => find.byType(AreaDrawScreen).evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        expect(pushObserver.pushCount - pushBeforeSecond, 1);
        Navigator.of(tester.element(find.byType(AreaDrawScreen))).pop();
        await tester.pumpAndSettle();

        await _tapMapAndOpenPanel(
          tester,
          0.60,
          0.60,
          () => find.byTooltip('绘制爆点区域').evaluate().isNotEmpty,
        );
        final pushBeforeClosed = pushObserver.pushCount;
        forceClosed = true;
        await tester.tap(find.byTooltip('绘制爆点区域'));
        await tester.pump(const Duration(milliseconds: 200));
        expect(pushObserver.pushCount - pushBeforeClosed, 0);
        expect(find.byType(AreaDrawScreen), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R31-01/R31-02 删除并发互斥、选簇防覆写与退场隔离回归测试', () {
    testWidgets('R31-01 滑删期间互斥多选与其余滑删，且切点位后旧删除完成不误解锁新点位删除锁', (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade a1;
      late Grenade a2;
      late Grenade b1;
      late Grenade b2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r31_lock_');
        isar = await _openTestIsar(
          tempDir,
          'r31_lock_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        a1 = Grenade(
          title: 'A点道具1',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        a2 = Grenade(
          title: 'A点道具2',
          type: GrenadeType.flash,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        b1 = Grenade(
          title: 'B点道具1',
          type: GrenadeType.smoke,
          xRatio: 0.7,
          yRatio: 0.7,
        );
        b2 = Grenade(
          title: 'B点道具2',
          type: GrenadeType.he,
          xRatio: 0.7,
          yRatio: 0.7,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([a1, a2, b1, b2]);
          for (final g in [a1, a2, b1, b2]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
      });

      final deleteCompleterA = Completer<void>();
      final deleteCompleterB = Completer<void>();
      addTearDown(() {
        if (!deleteCompleterA.isCompleted) deleteCompleterA.complete();
        if (!deleteCompleterB.isCompleted) deleteCompleterB.complete();
      });

      try {
        var currentGrenades = <Grenade>[a1, a2];
        var currentCluster = GrenadeCluster(
          xRatio: 0.2,
          yRatio: 0.2,
          grenades: currentGrenades,
        );
        late StateSetter rebuildPanel;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildPanel = setState;
                    return Align(
                      alignment: Alignment.bottomCenter,
                      child: MapClusterListPanelContent(
                        grenades: currentGrenades,
                        cluster: currentCluster,
                        layerId: layer.id,
                        isEditMode: true,
                        isImpactMode: false,
                        useLegacyMarkers: false,
                        selectedImpactTypeFilter: null,
                        selectedImpactGroupId: null,
                        onClosePanel: () {},
                        onSelectImpactFilter: (_, __) {},
                        onStartMoveCluster: () {},
                        onStartMoveImpactCluster: () {},
                        onCreateGrenadeAtCluster: () {},
                        onTapGrenade: (_) {},
                        onStartMoveSingleGrenade: (_) {},
                        onStartMoveSingleGrenadeImpact: (_) {},
                        onClearWallbangLine: (_, __) async {},
                        onOpenImpactAreaDrawing: (_) async {},
                        onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                        onDeleteGrenadesInBatch: (items) {
                          final ids = items.map((e) => e.id).toSet();
                          if (ids.contains(a1.id) || ids.contains(a2.id)) {
                            return deleteCompleterA.future;
                          }
                          return deleteCompleterB.future;
                        },
                        onParentRefresh: () {},
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // 1) A点位左滑删除 a1 并挂起，验证禁用多选入口与移动/添加按钮，同时保留同簇 Dismissible 契约
        await tester.drag(find.text('A点道具1'), const Offset(-450, 0));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        final multiSelectBtn = tester.widget<IconButton>(
          find.ancestor(
            of: find.byIcon(Icons.delete_outline),
            matching: find.byType(IconButton),
          ),
        );
        expect(multiSelectBtn.onPressed, isNull);
        final moveClusterBtn = tester.widget<IconButton>(
          find
              .ancestor(
                of: find.byIcon(Icons.open_with),
                matching: find.byType(IconButton),
              )
              .first,
        );
        expect(moveClusterBtn.onPressed, isNull);
        final addGrenadeBtn = tester.widget<IconButton>(
          find.ancestor(
            of: find.byIcon(Icons.add_circle),
            matching: find.byType(IconButton),
          ),
        );
        expect(addGrenadeBtn.onPressed, isNull);

        // 2) 切换到B点位，开启B点位批量删除并挂起
        rebuildPanel(() {
          currentGrenades = <Grenade>[b1, b2];
          currentCluster = GrenadeCluster(
            xRatio: 0.7,
            yRatio: 0.7,
            grenades: currentGrenades,
          );
        });
        await tester.pump();

        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        await tester.tap(find.byType(Checkbox).first);
        await tester.pump();
        expect(find.text('删除(1)'), findsOneWidget);

        await tester.tap(find.text('删除(1)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await tester.pump();

        expect(
          tester.widget<Checkbox>(find.byType(Checkbox).first).onChanged,
          isNull,
        );

        // 3) 旧点位 A 删除异步完成，绝不能误解锁新点位 B 的删除忙锁
        deleteCompleterA.complete();
        await tester.pump();
        expect(
          tester.widget<Checkbox>(find.byType(Checkbox).first).onChanged,
          isNull,
        );
        final cancelMultiBtn = tester.widget<IconButton>(
          find
              .ancestor(
                of: find.byIcon(Icons.close),
                matching: find.byType(IconButton),
              )
              .first,
        );
        expect(cancelMultiBtn.onPressed, isNull);

        // 4) 放行新点位 B 删除后忙锁正常释放
        deleteCompleterB.complete();
        await tester.pump();
        expect(find.byTooltip('批量删除'), findsOneWidget);
        expect(
          tester
              .widget<IconButton>(
                find.ancestor(
                  of: find.byIcon(Icons.delete_outline),
                  matching: find.byType(IconButton),
                ),
              )
              .onPressed,
          isNotNull,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('R31-01 MapScreen 并发批量删库按库内存活结果串行刷新且切点位后不被旧删除覆写',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade a1;
      late Grenade a2;
      late Grenade a3;
      late Grenade b1;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r31_batch_');
        realIsar = await _openTestIsar(
          tempDir,
          'r31_batch_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        a1 = Grenade(
          title: '并发A1',
          type: GrenadeType.smoke,
          xRatio: 0.25,
          yRatio: 0.25,
        );
        a2 = Grenade(
          title: '并发A2',
          type: GrenadeType.flash,
          xRatio: 0.25,
          yRatio: 0.25,
        );
        a3 = Grenade(
          title: '留守A3',
          type: GrenadeType.he,
          xRatio: 0.25,
          yRatio: 0.25,
        );
        b1 = Grenade(
          title: '目标B1',
          type: GrenadeType.smoke,
          xRatio: 0.75,
          yRatio: 0.25,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putAllSync([a1, a2, a3, b1]);
          for (final g in [a1, a2, a3, b1]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      var gateDeleteTxn = false;
      final deleteTxnEntered = Completer<void>();
      final deleteTxnRelease = Completer<void>();
      addTearDown(() {
        if (!deleteTxnEntered.isCompleted) deleteTxnEntered.complete();
        if (!deleteTxnRelease.isCompleted) deleteTxnRelease.complete();
      });

      final gatedIsar = _MapActionGateIsar(
        realIsar,
        onWriteTxn: () async {
          if (!gateDeleteTxn) return;
          gateDeleteTxn = false;
          if (!deleteTxnEntered.isCompleted) {
            deleteTxnEntered.complete();
          }
          await deleteTxnRelease.future;
        },
      );

      Future<void>? a3DeleteFuture;
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        // 1) 点开 A 点位，并发发起删除 A1 与删除 A2，校验不恢复已删 A1 且保留 A3
        await _tapMapAndOpenPanel(
          tester,
          0.25,
          0.25,
          () => find.text('并发A1').evaluate().isNotEmpty,
        );
        expect(find.text('该点位共 3 个道具'), findsOneWidget);

        final panelA = tester.widget<MapClusterListPanel>(
          find.byType(MapClusterListPanel),
        );
        await tester.runAsync(() async {
          await Future.wait([
            panelA.onDeleteGrenadesInBatch([a1]),
            panelA.onDeleteGrenadesInBatch([a2]),
          ]).timeout(const Duration(seconds: 10));
        });
        await _pumpUntil(
          tester,
          () => find.text('该点位共 1 个道具').evaluate().isNotEmpty,
        );
        expect(find.text('并发A1'), findsNothing);
        expect(find.text('并发A2'), findsNothing);
        expect(find.text('留守A3'), findsOneWidget);

        // 2) 挂起删除 A3 写库期间切到 B 点位，A3 删库完成后绝不覆写 B 点位面板
        gateDeleteTxn = true;
        var a3DeleteFinished = false;
        a3DeleteFuture = panelA.onDeleteGrenadesInBatch([a3]).whenComplete(() {
          a3DeleteFinished = true;
        });
        await _pumpUntil(tester, () => deleteTxnEntered.isCompleted);
        expect(deleteTxnEntered.isCompleted, isTrue);

        // 先关闭 A 面板释放地图其余点位点击，再在删库挂起期间点开 B 点位
        await tester.tap(
          find.descendant(
            of: find.byType(MapClusterListPanel),
            matching: find.byIcon(Icons.close),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await _tapMapAndOpenPanel(
          tester,
          0.75,
          0.25,
          () => find.text('目标B1').evaluate().isNotEmpty,
        );

        deleteTxnRelease.complete();
        await _pumpUntil(tester, () => a3DeleteFinished);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(find.text('目标B1'), findsOneWidget);
        expect(find.text('该点位共 1 个道具'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        if (!deleteTxnRelease.isCompleted) deleteTxnRelease.complete();
        if (a3DeleteFuture != null) {
          await tester.runAsync(() => a3DeleteFuture!.catchError((_) {}));
        }
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R31-02 退场期内旧面板屏蔽指针交互且空回调携带点位代际不误关新点位面板', (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gA;
      late Grenade gB;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r31_exit_');
        realIsar = await _openTestIsar(
          tempDir,
          'r31_exit_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gA = Grenade(
          title: '退场点位A道具',
          type: GrenadeType.smoke,
          xRatio: 0.25,
          yRatio: 0.25,
        );
        gB = Grenade(
          title: '新点位B道具',
          type: GrenadeType.flash,
          xRatio: 0.75,
          yRatio: 0.75,
          isNewImport: true,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putAllSync([gA, gB]);
          for (final g in [gA, gB]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      final pushObserver = _PushCountingObserver();
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              navigatorObservers: [pushObserver],
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        // 1) 点开 A 面板并记录其点位与代际
        await _tapMapAndOpenPanel(
          tester,
          0.25,
          0.25,
          () => find.text('退场点位A道具').evaluate().isNotEmpty,
        );
        final panelA = tester.widget<MapClusterListPanel>(
          find.byType(MapClusterListPanel),
        );

        // 2) 关闭 A 面板进入 200ms 退场期，验证旧面板被 IgnorePointer(ignoring: true) 屏蔽交互
        final closeBtn = find.descendant(
          of: find.byType(MapClusterListPanel),
          matching: find.byIcon(Icons.close),
        );
        await tester.tap(closeBtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byType(MapClusterListPanel), findsOneWidget);
        final ignoringWrapper = find.ancestor(
          of: find.byType(MapClusterListPanel),
          matching: find.byWidgetPredicate(
            (w) => w is IgnorePointer && w.ignoring,
          ),
        );
        expect(ignoringWrapper, findsOneWidget);

        final pushBeforeTapExiting = pushObserver.pushCount;
        await tester.tap(find.text('退场点位A道具'), warnIfMissed: false);
        await tester.pump(const Duration(milliseconds: 50));
        expect(pushObserver.pushCount, pushBeforeTapExiting);

        // 3) 退场期内点开新点位 B，且并发删空 A 并触发旧点位 A 空回调，新面板 B 不被误关闭
        await tester.runAsync(() async {
          await realIsar.writeTxn(() async {
            await realIsar.grenades.delete(gA.id);
          });
        });
        await _tapMapAndOpenPanel(
          tester,
          0.75,
          0.75,
          () => find.text('新点位B道具').evaluate().isNotEmpty,
        );

        panelA.onCloseEmptyClusterPanel?.call(
          panelA.cluster,
          panelA.layerId,
          panelA.selectionEpoch,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(find.text('新点位B道具'), findsOneWidget);
        expect(find.byType(MapClusterListPanel), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R33-C1 事务提交顺序、墓碑容错与异常移动态恢复回归测试', () {
    testWidgets(
        'R33-C1-01 showAssignGrenadesToGroupDialog 与重命名弹窗提交锁、回滚不污染内存且墓碑失败容错',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      final basePrefsStore = SharedPreferencesStorePlatform.instance;
      final prefsStore = _ThrowingSetPrefsStore({});
      SharedPreferencesStorePlatform.instance = prefsStore;
      addTearDown(
          () => SharedPreferencesStorePlatform.instance = basePrefsStore);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap gameMap;
      late MapLayer layer;
      late ImpactGroup oldGroup;
      late ImpactGroup targetGroup;
      late Grenade g1;
      late Grenade g2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r33_c1_01_');
        realIsar = await _openTestIsar(tempDir, 'r33_c1_01');
        gameMap = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        oldGroup = ImpactGroup(
          name: '旧分组',
          type: GrenadeType.smoke,
          impactXRatio: 0.25,
          impactYRatio: 0.25,
          layerId: 1,
        );
        targetGroup = ImpactGroup(
          name: '目标分组',
          type: GrenadeType.smoke,
          impactXRatio: 0.65,
          impactYRatio: 0.65,
          layerId: 1,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(gameMap);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = gameMap;
          layer.map.saveSync();
          gameMap.layers.add(layer);
          gameMap.layers.saveSync();
          oldGroup.layerId = layer.id;
          targetGroup.layerId = layer.id;
          realIsar.impactGroups.putAllSync([oldGroup, targetGroup]);
          g1 = Grenade(
            title: 'C1待分配烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.20,
            yRatio: 0.20,
          )
            ..impactXRatio = 0.25
            ..impactYRatio = 0.25
            ..impactGroupId = oldGroup.id
            ..description = '原单点描述';
          g2 = Grenade(
            title: 'C1未勾选烟',
            type: GrenadeType.smoke,
            team: TeamType.ct,
            xRatio: 0.30,
            yRatio: 0.30,
          )
            ..impactXRatio = 0.70
            ..impactYRatio = 0.70;
          realIsar.grenades.putAllSync([g1, g2]);
          g1.layer.value = layer;
          g1.layer.saveSync();
          g2.layer.value = layer;
          g2.layer.saveSync();
        });
      });

      Completer<void>? writeGate;
      var throwOnWriteTxn = false;
      final controlledIsar = _ControllableOpenIsar(
        realIsar,
        isOpenOverride: () => realIsar.isOpen,
        onWriteTxnCalled: () {},
        onBeforeWriteTxn: () async {
          if (writeGate != null) {
            await writeGate.future;
          }
          if (throwOnWriteTxn) {
            throw StateError('simulated writeTxn failure');
          }
        },
      );

      var panelSetStateCalls = 0;
      var assignSavedCalls = 0;
      var renameSuccessCalls = 0;

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Column(
                    children: [
                      const Text('C1_01宿主'),
                      TextButton(
                        onPressed: () => showAssignGrenadesToGroupDialog(
                          context: ctx,
                          isar: controlledIsar,
                          group: targetGroup,
                          allGrenades: [g1, g2],
                          useLegacyMarkers: false,
                          setPanelState: (_) => panelSetStateCalls++,
                          onSaved: () => assignSavedCalls++,
                        ),
                        child: const Text('打开分配弹窗'),
                      ),
                      TextButton(
                        onPressed: () => showRenameImpactPointDialog(
                          context: ctx,
                          isar: controlledIsar,
                          group: targetGroup,
                          onSuccess: () => renameSuccessCalls++,
                        ),
                        child: const Text('打开重命名分组'),
                      ),
                      TextButton(
                        onPressed: () => showRenameImpactPointDialog(
                          context: ctx,
                          isar: controlledIsar,
                          grenade: g1,
                          onSuccess: () => renameSuccessCalls++,
                        ),
                        child: const Text('打开重命名单点'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1) 提交期间禁用 CheckboxListTile，writeTxn 失败时不污染内存 g1 字段
        await tester.tap(find.text('打开分配弹窗'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('C1待分配烟'));
        await tester.pump();
        writeGate = Completer<void>();
        throwOnWriteTxn = true;
        await tester.tap(find.text('确定'));
        await tester.pump();

        final checkboxDuringSubmit = tester.widget<CheckboxListTile>(
          find.widgetWithText(CheckboxListTile, 'C1未勾选烟'),
        );
        expect(checkboxDuringSubmit.onChanged, isNull);
        await tester.tap(find.text('C1未勾选烟'));
        await tester.pump();
        expect(
          tester
              .widget<CheckboxListTile>(
                find.widgetWithText(CheckboxListTile, 'C1未勾选烟'),
              )
              .value,
          isFalse,
        );

        writeGate.complete();
        writeGate = null;
        await _pumpUntil(
          tester,
          () => find.textContaining('保存失败:').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('保存失败:'), findsOneWidget);
        expect(g1.impactGroupId, oldGroup.id);
        expect(g1.impactXRatio, closeTo(0.25, 1e-6));
        expect(g1.hasLocalEdits, isFalse);
        ScaffoldMessenger.of(tester.element(find.text('C1_01宿主')))
            .clearSnackBars();
        await tester.pump();

        // 2) 墓碑存储失败时不假报错误，且同步内存、关闭弹窗并触发回调
        throwOnWriteTxn = false;
        prefsStore.throwOnSetValue = true;
        await tester.tap(find.text('确定'));
        await _pumpUntil(
          tester,
          () => find.byType(AlertDialog).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.textContaining('保存失败:'), findsNothing);
        expect(g1.impactGroupId, targetGroup.id);
        expect(g1.impactXRatio, closeTo(0.65, 1e-6));
        expect(g1.hasLocalEdits, isTrue);
        expect(panelSetStateCalls, 1);
        expect(assignSavedCalls, 1);

        // 3) 分组重命名失败不污染内存 group，墓碑失败不阻断 onSuccess 与 pop
        final prevUpdatedAt = targetGroup.updatedAt;
        throwOnWriteTxn = true;
        await tester.tap(find.text('打开重命名分组'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '新目标分组');
        await tester.tap(find.text('保存'));
        await _pumpUntil(
          tester,
          () => find.textContaining('保存失败:').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('保存失败:'), findsOneWidget);
        expect(targetGroup.name, '目标分组');
        expect(targetGroup.updatedAt, prevUpdatedAt);

        throwOnWriteTxn = false;
        await tester.tap(find.text('保存'));
        await _pumpUntil(
          tester,
          () => find.byType(AlertDialog).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(targetGroup.name, '新目标分组');
        expect(renameSuccessCalls, 1);

        // 4) 单点描述重命名事务失败不污染内存 grenade.description
        throwOnWriteTxn = true;
        await tester.tap(find.text('打开重命名单点'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '错误改名');
        await tester.tap(find.text('保存'));
        await _pumpUntil(
          tester,
          () => find.textContaining('保存失败:').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('保存失败:'), findsOneWidget);
        expect(g1.description, '原单点描述');
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      } finally {
        if (writeGate != null && !writeGate.isCompleted) {
          writeGate.complete();
        }
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R33-C1-02a 坐标持久化、清穿线与爆点墓碑在关库/异常/墓碑失败时正确提示并退出移动态',
        timeout: const Timeout(Duration(seconds: 45)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final basePrefsStore = SharedPreferencesStorePlatform.instance;
      final prefsStore = _ThrowingSetPrefsStore({});
      SharedPreferencesStorePlatform.instance = prefsStore;
      addTearDown(
          () => SharedPreferencesStorePlatform.instance = basePrefsStore);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gSmoke;
      late Grenade gWallbang;
      late Grenade gOther;
      late ImpactGroup smokeGroup;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r33_c1_02a_');
        realIsar = await _openTestIsar(tempDir, 'r33_c1_02a');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          smokeGroup = ImpactGroup(
            name: 'A点烟',
            type: GrenadeType.smoke,
            impactXRatio: 0.65,
            impactYRatio: 0.35,
            layerId: layer.id,
          );
          realIsar.impactGroups.putSync(smokeGroup);
          gSmoke = Grenade(
            title: 'C1移动烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.30,
            yRatio: 0.35,
          )
            ..impactXRatio = 0.65
            ..impactYRatio = 0.35
            ..impactGroupId = smokeGroup.id;
          gWallbang = Grenade(
            title: 'C1穿墙雷',
            type: GrenadeType.wallbang,
            team: TeamType.ct,
            xRatio: 0.30,
            yRatio: 0.70,
          )
            ..impactXRatio = 0.45
            ..impactYRatio = 0.70;
          gOther = Grenade(
            title: 'C1参照闪',
            type: GrenadeType.flash,
            team: TeamType.all,
            xRatio: 0.75,
            yRatio: 0.75,
          )
            ..impactXRatio = 0.25
            ..impactYRatio = 0.75;
          realIsar.grenades.putAllSync([gSmoke, gWallbang, gOther]);
          for (final g in [gSmoke, gWallbang, gOther]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      var forceClosed = false;
      var throwOnWriteTxn = false;
      var writeTxnCalls = 0;
      final controlledIsar = _ControllableOpenIsar(
        realIsar,
        isOpenOverride: () => forceClosed ? false : realIsar.isOpen,
        onWriteTxnCalled: () => writeTxnCalls++,
        onBeforeWriteTxn: () async {
          if (throwOnWriteTxn) {
            throw StateError('simulated async coord error');
          }
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        // 1) 单点投掷点移动 writeTxn 抛错：提示保存失败并完整退出移动态
        await _tapMapAndOpenPanel(
          tester,
          0.30,
          0.35,
          () => find.text('C1移动烟').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动投掷点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('点击地图移动道具').evaluate().isNotEmpty,
        );
        throwOnWriteTxn = true;
        await _tapMapAtRatio(tester, 0.50, 0.35);
        await _pumpUntil(
          tester,
          () => find.textContaining('保存失败:').evaluate().isNotEmpty,
        );
        throwOnWriteTxn = false;
        expect(
            realIsar.grenades.getSync(gSmoke.id)!.xRatio, closeTo(0.30, 1e-6));
        await _dismissShortSnackBar(tester);

        // 验证已退出移动态：点击参照闪不会触发移动，而是正常打开参照闪面板
        await _tapMapAndOpenPanel(
          tester,
          0.75,
          0.75,
          () => find.text('C1参照闪').evaluate().isNotEmpty,
        );
        await tester.tap(find.byIcon(Icons.close).last);
        await tester.pumpAndSettle();

        // 2) 清除穿线（_clearWallbangLine）在 writeTxn 抛错时提示保存失败并保持原穿线
        await _tapMapAndOpenPanel(
          tester,
          0.30,
          0.70,
          () => find.byTooltip('清除穿线').evaluate().isNotEmpty,
        );
        throwOnWriteTxn = true;
        await tester.tap(find.byTooltip('清除穿线'));
        await _pumpUntil(
          tester,
          () => find.textContaining('保存失败:').evaluate().isNotEmpty,
        );
        throwOnWriteTxn = false;
        expect(realIsar.grenades.getSync(gWallbang.id)!.impactXRatio,
            closeTo(0.45, 1e-6));
        await _dismissShortSnackBar(tester);
        await tester.tap(find.byIcon(Icons.close).last);
        await tester.pumpAndSettle();

        // 3) 爆点模式下移动爆点簇且墓碑写入失败：坐标成功更新并正常退出移动态，不假报保存失败
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _dismissShortSnackBar(tester);
        await _tapMapAndOpenPanel(
          tester,
          0.65,
          0.35,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        prefsStore.throwOnSetValue = true;
        await _tapMapAtRatio(tester, 0.55, 0.45);
        await _pumpUntil(
          tester,
          () => find.text('✓ 爆点已移动').evaluate().isNotEmpty,
        );
        expect(find.textContaining('保存失败:'), findsNothing);
        expect(
          realIsar.grenades.getSync(gSmoke.id)!.impactXRatio,
          closeTo(0.55, 0.05),
        );
        await _dismissShortSnackBar(tester);

        // 4) 单个爆点移动遇到 !isar.isOpen：不调用 writeTxn、提示保存失败并退出移动态
        await _tapMapAndOpenPanel(
          tester,
          0.55,
          0.45,
          () => find.byTooltip('设置/移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('设置/移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('点击地图移动爆点').evaluate().isNotEmpty,
        );
        writeTxnCalls = 0;
        forceClosed = true;
        await _tapMapAtRatio(tester, 0.50, 0.50);
        await _pumpUntil(
          tester,
          () => find.textContaining('保存失败:').evaluate().isNotEmpty,
        );
        expect(writeTxnCalls, 0);
        expect(
          realIsar.grenades.getSync(gSmoke.id)!.impactXRatio,
          closeTo(0.55, 0.05),
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R33-C1-02b 爆点区域绘制与新导入标记清理在异常或关库时不污染内存、提示失败且不卡死',
        timeout: const Timeout(Duration(seconds: 45)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gNew;
      late ImpactGroup group;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r33_c1_02b_');
        realIsar = await _openTestIsar(tempDir, 'r33_c1_02b');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          group = ImpactGroup(
            name: 'C1绘图组',
            type: GrenadeType.smoke,
            impactXRatio: 0.60,
            impactYRatio: 0.40,
            layerId: layer.id,
          );
          realIsar.impactGroups.putSync(group);
          gNew = Grenade(
            title: 'C1新导入烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.35,
            yRatio: 0.40,
            isNewImport: true,
          )
            ..impactXRatio = 0.60
            ..impactYRatio = 0.40
            ..impactGroupId = group.id;
          realIsar.grenades.putSync(gNew);
          gNew.layer.value = layer;
          gNew.layer.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      var forceClosed = false;
      var throwOnWriteTxn = false;
      final controlledIsar = _ControllableOpenIsar(
        realIsar,
        isOpenOverride: () => forceClosed ? false : realIsar.isOpen,
        onWriteTxnCalled: () {},
        onBeforeWriteTxn: () async {
          if (throwOnWriteTxn) {
            throw StateError('simulated writeTxn error');
          }
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(controlledIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        // 1) _showClusterBottomSheet 清 isNewImport 写库抛错时，不污染内存且无未捕获异常
        throwOnWriteTxn = true;
        await _tapMapAndOpenPanel(
          tester,
          0.35,
          0.40,
          () => find.text('C1新导入烟').evaluate().isNotEmpty,
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
        final panelOnErr = tester.widget<MapClusterListPanel>(
          find.byType(MapClusterListPanel),
        );
        expect(panelOnErr.cluster.grenades.first.isNewImport, isTrue);
        expect(realIsar.grenades.getSync(gNew.id)!.isNewImport, isTrue);

        // 2) _handleGrenadeTap 清 isNewImport 写库抛错时，不污染内存且不卡死，恢复后可二次点击清标记
        await tester.tap(find.text('C1新导入烟'));
        await _pumpUntil(
          tester,
          () => find.byType(GrenadeDetailScreen).evaluate().isNotEmpty,
        );
        expect(panelOnErr.cluster.grenades.first.isNewImport, isTrue);
        Navigator.of(tester.element(find.byType(GrenadeDetailScreen))).pop();
        await tester.pumpAndSettle();

        throwOnWriteTxn = false;
        await tester.enterText(find.byType(TextField).first, 'C1新导入烟');
        await tester.pumpAndSettle();
        await tester.tap(find.text('C1新导入烟').last);
        await _pumpUntil(
          tester,
          () => find.byType(GrenadeDetailScreen).evaluate().isNotEmpty,
        );
        expect(realIsar.grenades.getSync(gNew.id)!.isNewImport, isFalse);
        Navigator.of(tester.element(find.byType(GrenadeDetailScreen))).pop();
        await tester.pumpAndSettle();

        // 3) 切编辑态与爆点模式验证 _openImpactAreaDrawing 与 _openGroupImpactAreaDrawing 关库返回提示失败
        await tester.enterText(find.byType(TextField).first, '');
        await tester.pumpAndSettle();
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.60,
          0.40,
          () => find.byTooltip('绘制分组爆点范围').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('绘制分组爆点范围'));
        await _pumpUntil(
          tester,
          () => find.byType(AreaDrawScreen).evaluate().isNotEmpty,
        );
        throwOnWriteTxn = true;
        Navigator.of(
          tester.element(find.byType(AreaDrawScreen)),
        ).pop({'strokes': '[{"points":[]}]'});
        await _pumpUntil(
          tester,
          () => find.textContaining('保存失败:').evaluate().isNotEmpty,
        );
        throwOnWriteTxn = false;
        expect(realIsar.grenades.getSync(gNew.id)!.impactAreaStrokes, isNull);
        await _dismissShortSnackBar(tester);

        // 单点爆点区域绘制在返回后 !isar.isOpen 时提示失败并保持 strokes 不被污染
        await tester.tap(find.text('C1绘图组'));
        await _pumpUntil(
          tester,
          () => find.byTooltip('绘制爆点区域').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('绘制爆点区域'));
        await _pumpUntil(
          tester,
          () => find.byType(AreaDrawScreen).evaluate().isNotEmpty,
        );
        forceClosed = true;
        Navigator.of(
          tester.element(find.byType(AreaDrawScreen)),
        ).pop({'strokes': '[{"points":[]}]'});
        await _pumpUntil(
          tester,
          () => find.textContaining('保存失败:').evaluate().isNotEmpty,
        );
        expect(realIsar.grenades.getSync(gNew.id)!.impactAreaStrokes, isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R34-02/R34-03 切簇异步分组防串台与重载保留面板回归测试', () {
    testWidgets('R34-02 切簇或切层复用 State 等待异步加载分组期间不残留旧簇分组且丢弃过期加载结果',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;
      late ImpactGroup groupA1;
      late ImpactGroup groupA2;
      late ImpactGroup groupC1;
      late ImpactGroup groupC2;
      late Grenade a1;
      late Grenade a2;
      late Grenade b1;
      late Grenade c1;
      late Grenade c2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r34_02_');
        realIsar = await _openTestIsar(
          tempDir,
          'r34_02_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer1 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: 'Underground', assetPath: '', sortOrder: 1);
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putAllSync([layer1, layer2]);
          for (final l in [layer1, layer2]) {
            l.map.value = map;
            l.map.saveSync();
            map.layers.add(l);
          }
          map.layers.saveSync();
        });

        groupA1 = ImpactGroup(
          name: 'A组烟',
          type: GrenadeType.smoke,
          layerId: layer1.id,
          impactXRatio: 0.2,
          impactYRatio: 0.2,
        );
        groupA2 = ImpactGroup(
          name: 'A组闪',
          type: GrenadeType.flash,
          layerId: layer1.id,
          impactXRatio: 0.2,
          impactYRatio: 0.2,
        );
        groupC1 = ImpactGroup(
          name: '二层C组',
          type: GrenadeType.smoke,
          layerId: layer2.id,
          impactXRatio: 0.3,
          impactYRatio: 0.3,
        );
        groupC2 = ImpactGroup(
          name: '二层C火',
          type: GrenadeType.molotov,
          layerId: layer2.id,
          impactXRatio: 0.3,
          impactYRatio: 0.3,
        );
        realIsar.writeTxnSync(() {
          realIsar.impactGroups
              .putAllSync([groupA1, groupA2, groupC1, groupC2]);
        });

        a1 = Grenade(
          title: 'A点烟1',
          type: GrenadeType.smoke,
          xRatio: 0.1,
          yRatio: 0.1,
        )
          ..impactXRatio = 0.2
          ..impactYRatio = 0.2
          ..impactGroupId = groupA1.id;
        a2 = Grenade(
          title: 'A点闪2',
          type: GrenadeType.flash,
          xRatio: 0.12,
          yRatio: 0.1,
        )
          ..impactXRatio = 0.2
          ..impactYRatio = 0.2
          ..impactGroupId = groupA2.id;
        b1 = Grenade(
          title: 'B点单道具',
          type: GrenadeType.smoke,
          xRatio: 0.8,
          yRatio: 0.8,
        )
          ..description = 'B单点爆点'
          ..impactXRatio = 0.8
          ..impactYRatio = 0.8;
        c1 = Grenade(
          title: '二层C1',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        )
          ..impactXRatio = 0.3
          ..impactYRatio = 0.3
          ..impactGroupId = groupC1.id;
        c2 = Grenade(
          title: '二层C2',
          type: GrenadeType.molotov,
          xRatio: 0.32,
          yRatio: 0.3,
        )
          ..impactXRatio = 0.3
          ..impactYRatio = 0.3
          ..impactGroupId = groupC2.id;
        realIsar.writeTxnSync(() {
          realIsar.grenades.putAllSync([a1, a2, b1, c1, c2]);
          for (final g in [a1, a2, b1]) {
            g.layer.value = layer1;
            g.layer.saveSync();
          }
          for (final g in [c1, c2]) {
            g.layer.value = layer2;
            g.layer.saveSync();
          }
        });
      });

      final pendingGroupFinds = <Completer<void>>[];
      var shouldGateGroupFind = false;
      addTearDown(() {
        for (final c in pendingGroupFinds) {
          if (!c.isCompleted) c.complete();
        }
      });

      final gatedIsar = _MapActionGateIsar(
        realIsar,
        onImpactGroupsFindAll: () async {
          if (!shouldGateGroupFind) return;
          final gate = Completer<void>();
          pendingGroupFinds.add(gate);
          await gate.future;
        },
      );

      try {
        var currentLayerId = layer1.id;
        var currentGrenades = <Grenade>[a1, a2];
        var currentCluster = GrenadeCluster(
          xRatio: 0.2,
          yRatio: 0.2,
          grenades: currentGrenades,
        );
        late StateSetter rebuildPanel;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildPanel = setState;
                    return Align(
                      alignment: Alignment.bottomCenter,
                      child: MapClusterListPanelContent(
                        grenades: currentGrenades,
                        cluster: currentCluster,
                        layerId: currentLayerId,
                        isEditMode: true,
                        isImpactMode: true,
                        useLegacyMarkers: false,
                        selectedImpactTypeFilter: null,
                        selectedImpactGroupId: null,
                        onClosePanel: () {},
                        onSelectImpactFilter: (_, __) {},
                        onStartMoveCluster: () {},
                        onStartMoveImpactCluster: () {},
                        onCreateGrenadeAtCluster: () {},
                        onTapGrenade: (_) {},
                        onStartMoveSingleGrenade: (_) {},
                        onStartMoveSingleGrenadeImpact: (_) {},
                        onClearWallbangLine: (_, __) async {},
                        onOpenImpactAreaDrawing: (_) async {},
                        onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                        onDeleteGrenadesInBatch: (_) async {},
                        onParentRefresh: () {},
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );

        await _pumpUntil(
          tester,
          () =>
              find.byType(MapImpactTypeSelector).evaluate().isNotEmpty &&
              find.text('A组烟').evaluate().isNotEmpty,
        );
        expect(find.text('A组闪'), findsOneWidget);

        // 1) 挂起 B 簇异步加载并从 A 簇切到单道具 B 簇，加载期不得显示旧簇 MapImpactTypeSelector
        shouldGateGroupFind = true;
        rebuildPanel(() {
          currentGrenades = <Grenade>[b1];
          currentCluster = GrenadeCluster(
            xRatio: 0.8,
            yRatio: 0.8,
            grenades: currentGrenades,
          );
        });
        await _pumpUntil(tester, () => pendingGroupFinds.length == 1);

        expect(find.byType(MapImpactTypeSelector), findsNothing);
        expect(find.text('A组烟'), findsNothing);
        expect(find.text('A组闪'), findsNothing);
        expect(find.text('B点单道具'), findsOneWidget);

        pendingGroupFinds[0].complete();
        await _pumpUntil(
            tester, () => find.text('B点单道具').evaluate().isNotEmpty);
        expect(find.byType(MapImpactTypeSelector), findsNothing);
        expect(find.text('A组烟'), findsNothing);

        // 2) 先切回 A 簇发起加载，未完成前立即切层到 C 簇，再让 A 簇先完成也不得串台到 C 簇
        rebuildPanel(() {
          currentLayerId = layer1.id;
          currentGrenades = <Grenade>[a1, a2];
          currentCluster = GrenadeCluster(
            xRatio: 0.2,
            yRatio: 0.2,
            grenades: currentGrenades,
          );
        });
        await _pumpUntil(tester, () => pendingGroupFinds.length == 2);

        rebuildPanel(() {
          currentLayerId = layer2.id;
          currentGrenades = <Grenade>[c1, c2];
          currentCluster = GrenadeCluster(
            xRatio: 0.3,
            yRatio: 0.3,
            grenades: currentGrenades,
          );
        });
        await _pumpUntil(tester, () => pendingGroupFinds.length == 3);

        pendingGroupFinds[1].complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
        expect(find.byType(MapImpactTypeSelector), findsOneWidget);
        expect(find.text('A组烟'), findsNothing);
        expect(find.text('A组闪'), findsNothing);

        pendingGroupFinds[2].complete();
        await _pumpUntil(
          tester,
          () => find.text('二层C组').evaluate().isNotEmpty,
        );
        expect(find.text('二层C火'), findsOneWidget);
        expect(find.text('A组烟'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R34-03 带标签筛选触发 AsyncLoading 重载期间保留地图标记、面板多选态与批删失败提示',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade g1;
      late Grenade g2;
      late Grenade g3;
      late Tag customTag;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r34_03_');
        realIsar = await _openTestIsar(
          tempDir,
          'r34_03_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: '标签主点1',
          type: GrenadeType.smoke,
          team: TeamType.ct,
          xRatio: 0.25,
          yRatio: 0.25,
        );
        g2 = Grenade(
          title: '标签主点2',
          type: GrenadeType.flash,
          team: TeamType.t,
          xRatio: 0.25,
          yRatio: 0.25,
        );
        g3 = Grenade(
          title: '旁路删道具',
          type: GrenadeType.he,
          team: TeamType.ct,
          xRatio: 0.75,
          yRatio: 0.75,
        );
        customTag = Tag(
          name: '默认套路',
          colorValue: Colors.orange.toARGB32(),
          dimension: TagDimension.custom,
          mapId: 1,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putAllSync([g1, g2, g3]);
          for (final g in [g1, g2, g3]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
          customTag.mapId = map.id;
          realIsar.tags.putSync(customTag);
          realIsar.grenadeTags.putAllSync([
            GrenadeTag(grenadeId: g1.id, tagId: customTag.id),
            GrenadeTag(grenadeId: g2.id, tagId: customTag.id),
            GrenadeTag(grenadeId: g3.id, tagId: customTag.id),
          ]);
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      var gateTagReload = false;
      var throwOnWriteTxn = false;
      final tagReloadEntered = Completer<void>();
      final tagReloadRelease = Completer<void>();
      addTearDown(() {
        if (!tagReloadEntered.isCompleted) tagReloadEntered.complete();
        if (!tagReloadRelease.isCompleted) tagReloadRelease.complete();
      });

      final gatedIsar = _MapActionGateIsar(
        realIsar,
        onGrenadeTagsFindAll: () async {
          if (!gateTagReload) return;
          gateTagReload = false;
          if (!tagReloadEntered.isCompleted) tagReloadEntered.complete();
          await tagReloadRelease.future;
        },
        onWriteTxn: () async {
          if (throwOnWriteTxn) {
            throw StateError('simulated delete failure');
          }
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        final container = ProviderScope.containerOf(
          tester.element(find.byType(MapScreen)),
        );
        container.read(selectedTagIdsProvider.notifier).state = {customTag.id};
        await _pumpUntil(
          tester,
          () =>
              container
                  .read(tagMatchedGrenadeIdsProvider)
                  .value
                  ?.contains(g1.id) ??
              false,
        );

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.25,
          0.25,
          () => find.text('标签主点1').evaluate().isNotEmpty,
        );
        final initialContentState =
            tester.state(find.byType(MapClusterListPanelContent));

        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        await tester.tap(find.byType(Checkbox).first);
        await tester.pump();
        expect(find.text('已选择 1 个'), findsOneWidget);

        // 删除旁路道具的标签链接并挂起 tagMatchedGrenadeIdsProvider 重算，使流维持 AsyncLoading(isReloading: true)
        gateTagReload = true;
        await tester.runAsync(() async {
          await realIsar.writeTxn(() async {
            await realIsar.grenadeTags
                .filter()
                .grenadeIdEqualTo(g3.id)
                .deleteAll();
            await realIsar.grenades.delete(g3.id);
          });
        });
        await _pumpUntil(tester, () => tagReloadEntered.isCompleted);
        await tester.pump();

        expect(
          container.read(mapFilteredGrenadesProvider(layer.id)).isLoading,
          isTrue,
        );
        expect(find.byType(MapClusterListPanelContent), findsOneWidget);
        expect(
          identical(
            tester.state(find.byType(MapClusterListPanelContent)),
            initialContentState,
          ),
          isTrue,
        );
        expect(find.text('已选择 1 个'), findsOneWidget);
        expect(
          find.byType(MapThrowClusterMarker),
          findsOneWidget,
        );

        // 重载加载期发起批量删除并在写库时抛错，验证确认弹窗与失败回调均完整保留
        throwOnWriteTxn = true;
        await tester.tap(find.text('删除(1)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(AlertDialog), findsOneWidget);

        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.textContaining('批量删除失败:').evaluate().isNotEmpty,
        );

        throwOnWriteTxn = false;
        tagReloadRelease.complete();
        await _pumpUntil(
          tester,
          () =>
              !container.read(mapFilteredGrenadesProvider(layer.id)).isLoading,
        );
        expect(find.byType(MapClusterListPanelContent), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        if (!tagReloadRelease.isCompleted) tagReloadRelease.complete();
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R36-S4-01/02/03 聚类极值、虚线死循环、非有限渲染与位移几何防御回归测试', () {
    test('R36-S4-01: 聚类跳过 NaN/Infinity 且极值坐标与轻微越界不抛 UnsupportedError', () {
      final nanThrow = _makeGrenade(
        id: 1,
        xRatio: double.nan,
        yRatio: 0.5,
        impactXRatio: 0.4,
        impactYRatio: double.infinity,
      );
      final infThrow = _makeGrenade(
        id: 2,
        xRatio: double.negativeInfinity,
        yRatio: double.infinity,
        impactXRatio: double.nan,
        impactYRatio: double.nan,
      );
      final extremeA = _makeGrenade(
        id: 3,
        xRatio: 1e308,
        yRatio: 1e308,
        impactXRatio: 1e308,
        impactYRatio: -1e308,
      );
      final extremeB = _makeGrenade(
        id: 4,
        xRatio: 1e308,
        yRatio: 1e308,
        impactXRatio: -1e308,
        impactYRatio: 1e308,
      );
      final slightOutA = _makeGrenade(
        id: 5,
        xRatio: -0.05,
        yRatio: 1.05,
        impactXRatio: -0.04,
        impactYRatio: 1.04,
      );
      final slightOutB = _makeGrenade(
        id: 6,
        xRatio: -0.045,
        yRatio: 1.052,
        impactXRatio: -0.035,
        impactYRatio: 1.045,
      );

      final items = [
        nanThrow,
        infThrow,
        extremeA,
        extremeB,
        slightOutA,
        slightOutB,
      ];

      for (final threshold in [0.02, 0.0, double.nan]) {
        final throwClusters = clusterGrenades(items, threshold: threshold);
        expect(
            throwClusters.every((c) => c.xRatio.isFinite && c.yRatio.isFinite),
            isTrue);
        expect(
          throwClusters.expand((c) => c.grenades).map((g) => g.id).toSet(),
          equals({3, 4, 5, 6}),
        );

        final impactClusters =
            clusterGrenadesByImpact(items, threshold: threshold);
        expect(
            impactClusters.every((c) => c.xRatio.isFinite && c.yRatio.isFinite),
            isTrue);
        expect(
          impactClusters.expand((c) => c.grenades).map((g) => g.id).toSet(),
          equals({3, 4, 5, 6}),
        );
      }

      // 轻微越界在聚类中仍保留原始相对均值
      final slightOnly =
          clusterGrenades([slightOutA, slightOutB], threshold: 0.02);
      expect(slightOnly, hasLength(1));
      expect(slightOnly.first.xRatio, closeTo(-0.0475, 1e-9));
      expect(slightOnly.first.yRatio, closeTo(1.051, 1e-9));
    });

    test('R36-S4-02: DashedLinePainter 对无限长、NaN、非正步长立即返回且不死循环', () {
      void paintLine(DashedLinePainter painter) {
        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder);
        painter.paint(canvas, const Size(400, 400));
        recorder.endRecording().dispose();
      }

      paintLine(const DashedLinePainter(
        start: Offset(double.nan, 10),
        end: Offset(100, 100),
        color: Colors.white,
      ));
      paintLine(const DashedLinePainter(
        start: Offset(0, 0),
        end: Offset(double.infinity, 100),
        color: Colors.white,
      ));
      paintLine(const DashedLinePainter(
        start: Offset(-1e308, -1e308),
        end: Offset(1e308, 1e308),
        color: Colors.white,
        showArrow: true,
      ));
      paintLine(const DashedLinePainter(
        start: Offset(10, 10),
        end: Offset(100, 100),
        color: Colors.white,
        dashLength: 0,
        gapLength: 0,
      ));
      paintLine(const DashedLinePainter(
        start: Offset(10, 10),
        end: Offset(100, 100),
        color: Colors.white,
        strokeWidth: double.nan,
        arrowLength: double.infinity,
        showArrow: true,
      ));
    });

    test('R36-S4-02: 批量与单点 ImpactAreaPainter 对含非有限点的笔画跳过脏点并安全绘制', () {
      const mapBounds =
          (width: 400.0, height: 400.0, offsetX: 0.0, offsetY: 0.0);
      const pickerBounds =
          (width: 400.0, height: 400.0, offsetX: 0.0, offsetY: 0.0);
      final dirtyStrokes = [
        const DrawStroke(
          points: [
            Offset(double.nan, 0.2),
            Offset(double.infinity, double.negativeInfinity),
          ],
          widthRatio: 0.02,
          isEraser: false,
        ),
        const DrawStroke(
          points: [
            Offset(0.1, 0.1),
            Offset(double.nan, 0.5),
            Offset(1e308, -1e308),
          ],
          widthRatio: 0.02,
          isEraser: false,
          isSquare: true,
        ),
        const DrawStroke(
          points: [
            Offset(0.2, 0.2),
            Offset(0.4, 0.2),
            Offset(double.infinity, 0.4),
          ],
          widthRatio: 0.02,
          isEraser: false,
          isShape: true,
        ),
      ];

      final mapRecorder = ui.PictureRecorder();
      ImpactAreaPainter(
        strokes: dirtyStrokes,
        currentStroke: const [Offset(double.nan, 0.1), Offset(0.5, 0.5)],
        currentStrokeWidth: 10.0,
        isCurrentEraser: false,
        color: Colors.white,
        imageBounds: mapBounds,
        opacity: 0.5,
      ).paint(Canvas(mapRecorder), const Size(400, 400));
      mapRecorder.endRecording().dispose();

      final pickerRecorder = ui.PictureRecorder();
      impact_picker.ImpactAreaPainter(
        strokes: dirtyStrokes,
        color: Colors.white,
        imageBounds: pickerBounds,
        opacity: 0.5,
      ).paint(Canvas(pickerRecorder), const Size(400, 400));
      pickerRecorder.endRecording().dispose();

      final dirtyClusters = [
        GrenadeCluster(
          xRatio: double.nan,
          yRatio: 0.5,
          grenades: [_makeGrenade(id: 1, xRatio: 0.5, yRatio: 0.5)],
        ),
        GrenadeCluster(
          xRatio: 1e308,
          yRatio: -1e308,
          grenades: [_makeGrenade(id: 2, xRatio: 0.5, yRatio: 0.5)],
        ),
      ];

      final batchRecorder = ui.PictureRecorder();
      ClusterBatchPainter(
        clusters: dirtyClusters,
        imageBounds: mapBounds,
        markerScale: 1.0,
        denseStyle: false,
        textDirection: TextDirection.ltr,
        typePictures: const {},
        useLegacy: true,
      ).paint(Canvas(batchRecorder), const Size(400, 400));
      batchRecorder.endRecording().dispose();

      final impactBatchRecorder = ui.PictureRecorder();
      ImpactClusterBatchPainter(
        clusters: dirtyClusters,
        imageBounds: mapBounds,
        markerScale: 1.0,
        denseStyle: false,
        textDirection: TextDirection.ltr,
        typePictures: const {},
        useLegacy: true,
      ).paint(Canvas(impactBatchRecorder), const Size(400, 400));
      impactBatchRecorder.endRecording().dispose();
    });

    testWidgets('R36-S4-02: 各 Positioned 标点与连线遇到非有限或极值坐标不抛异常', (tester) async {
      const mapBounds =
          (width: 400.0, height: 400.0, offsetX: 0.0, offsetY: 0.0);
      const pickerBounds =
          (width: 400.0, height: 400.0, offsetX: 0.0, offsetY: 0.0);
      final dirtyGrenade = _makeGrenade(
        id: 101,
        xRatio: double.nan,
        yRatio: double.infinity,
        impactXRatio: 1e308,
        impactYRatio: double.negativeInfinity,
      );
      final dirtyCluster = GrenadeCluster(
        xRatio: double.nan,
        yRatio: double.infinity,
        grenades: [dirtyGrenade],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 400,
              child: Stack(
                children: [
                  MapImpactClusterMarker(
                    cluster: dirtyCluster,
                    markerScale: 1.0,
                    imageBounds: mapBounds,
                    denseStyle: false,
                    isSelected: false,
                    isDragging: false,
                    isJoystickMoving: false,
                    onTap: () {},
                  ),
                  MapThrowClusterMarker(
                    cluster: dirtyCluster,
                    markerScale: 1.0,
                    imageBounds: mapBounds,
                    denseStyle: false,
                    useLegacyMarkers: true,
                    onTap: () {},
                  ),
                  MapThrowPointMarker(
                    grenade: dirtyGrenade,
                    markerScale: 1.0,
                    imageBounds: mapBounds,
                    useLegacyMarkers: true,
                  ),
                  MapSelectedThrowPointMarker(
                    grenade: dirtyGrenade,
                    markerScale: 1.0,
                    imageBounds: mapBounds,
                    useLegacyMarkers: true,
                  ),
                  MapSelectedClusterMarker(
                    cluster: dirtyCluster,
                    markerScale: 1.0,
                    imageBounds: mapBounds,
                    useLegacyMarkers: true,
                  ),
                  MapImpactMarker(
                    grenade: dirtyGrenade,
                    markerScale: 1.0,
                    imageBounds: mapBounds,
                  ),
                  MapDashedSegmentLine(
                    grenade: dirtyGrenade,
                    imageBounds: mapBounds,
                    color: Colors.white,
                    strokeWidth: 2,
                    dashLength: 5,
                    gapLength: 5,
                  ),
                  impact_picker_widgets.ImpactPointMarker.impact(
                    imageBounds: pickerBounds,
                    markerScale: 1.0,
                    point: const Offset(double.nan, double.infinity),
                  ),
                  const ImpactReferenceMarker(
                    imageBounds: (
                      width: 400.0,
                      height: 400.0,
                      offsetX: 0.0,
                      offsetY: 0.0,
                    ),
                    markerScale: 1.0,
                    impactX: double.nan,
                    impactY: 1e308,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    test('R36-S4-03: translateImpactAreaStrokes 防御非有限位移且极值位移可合法编码', () {
      final sampleJson = AreaDrawCodec.encodeStrokes([
        const DrawStroke(
          points: [Offset(0.2, 0.3), Offset(0.6, 0.7)],
          widthRatio: 0.04,
          isEraser: false,
          center: Offset(0.4, 0.5),
        ),
      ]);

      expect(
          translateImpactAreaStrokes(sampleJson, double.nan, 0.1), sampleJson);
      expect(
        translateImpactAreaStrokes(sampleJson, 0.1, double.infinity),
        sampleJson,
      );
      expect(
        translateImpactAreaStrokes(sampleJson, double.negativeInfinity, 0.1),
        sampleJson,
      );

      final extremeShifted =
          translateImpactAreaStrokes(sampleJson, 1e308, -1e308)!;
      final decoded = AreaDrawCodec.decodeStrokes(extremeShifted);
      expect(decoded, hasLength(1));
      expect(decoded.first.points[0].dx, closeTo(1.0, 1e-6));
      expect(decoded.first.points[0].dy, closeTo(0.0, 1e-6));
      expect(decoded.first.center!.dx, closeTo(1.0, 1e-6));
      expect(decoded.first.center!.dy, closeTo(0.0, 1e-6));
    });

    test(
        'R36-S4-02: area_geometry hasEffectiveAreaStrokes 对极值与非有限坐标不抛 UnsupportedError',
        () {
      const eraser = AreaStrokeData(
        points: [Offset(0.0, 0.0)],
        widthRatio: 0.02,
        isEraser: true,
      );

      // 全非有限点应返回 false 而非抛异常
      expect(
        hasEffectiveAreaStrokes(const [
          AreaStrokeData(
            points: [
              Offset(double.nan, double.infinity),
              Offset(double.negativeInfinity, 0.5),
              Offset(0.2, double.nan),
            ],
            widthRatio: 0.02,
            isEraser: false,
            isShape: true,
          ),
          eraser,
        ]),
        isFalse,
      );

      // 极大坐标多边形与画笔路径叠加后置橡皮擦不应在 .ceil() 抛出 UnsupportedError
      expect(
        () => hasEffectiveAreaStrokes(const [
          AreaStrokeData(
            points: [
              Offset(-1e308, -1e308),
              Offset(1e308, -1e308),
              Offset(1e308, 1e308),
            ],
            widthRatio: 0.02,
            isEraser: false,
            isShape: true,
          ),
          AreaStrokeData(
            points: [
              Offset(-1e308, 0.5),
              Offset(1e308, 0.5),
            ],
            widthRatio: 0.02,
            isEraser: false,
          ),
          eraser,
        ]),
        returnsNormally,
      );
    });
  });

  group('R37-C1-01..06 弹窗抽屉路由守卫、导航互锁、左滑收缩锁与楼层钳位回归测试', () {
    testWidgets(
        'R37-C1-01/05 showMoveFavoriteDialog 与 showFavoriteFolderManager 防异步穿透与并发重入',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap gameMap;
      late MapLayer layer;
      late Grenade favGrenade;
      late FavoriteFolder customFolder;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r37_c1_01_');
        realIsar = await _openTestIsar(tempDir, 'r37_c1_01');
        gameMap = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        favGrenade = Grenade(
          title: 'VIP烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
          isFavorite: true,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(gameMap);
          realIsar.mapLayers.putSync(layer);
          gameMap.layers.add(layer);
          gameMap.layers.saveSync();
          realIsar.grenades.putSync(favGrenade);
          favGrenade.layer.value = layer;
          favGrenade.layer.saveSync();
        });
        final baseService = FavoriteFolderService(realIsar);
        await baseService.getOrCreateDefaultFolder(gameMap.id);
        customFolder = await baseService.createFolder(gameMap.id, '战术烟');
        await baseService.setFavorite(
          favGrenade.id,
          favorite: true,
          folderId: customFolder.id,
        );
      });

      var getFoldersGate = Completer<void>()..complete();
      var getFoldersEntered = Completer<void>();
      var gateFoldersByMap = false;
      final gatedService = _R25FavoriteFolderService(
        realIsar,
        onGetFoldersByMapGate: () async {
          if (!gateFoldersByMap) return;
          if (!getFoldersEntered.isCompleted) getFoldersEntered.complete();
          await getFoldersGate.future;
        },
      );
      final pushObserver = _PushCountingObserver();

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              navigatorObservers: [pushObserver],
              home: Scaffold(
                body: Builder(
                  builder: (hostCtx) => Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ElevatedButton(
                          onPressed: () => showFavoriteFolderItemsSheet(
                            hostContext: hostCtx,
                            gameMap: gameMap,
                            folderService: gatedService,
                            folderId: customFolder.id,
                            onGrenadeTap: (_) {
                              Navigator.of(hostCtx).push(
                                MaterialPageRoute<void>(
                                  builder: (_) => const Scaffold(
                                    body: Center(child: Text('道具详情页')),
                                  ),
                                ),
                              );
                            },
                          ),
                          child: const Text('打开收藏条目'),
                        ),
                        ElevatedButton(
                          onPressed: () => showFavoriteFolderManager(
                            hostContext: hostCtx,
                            gameMap: gameMap,
                            folderService: gatedService,
                            onGrenadeTap: (_) {},
                          ),
                          child: const Text('打开收藏管理'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1) C1-01: 移动收藏夹弹窗等待 getFoldersByMap 期间点击道具进详情页，放行后绝不穿透弹在详情页之上
        await tester.tap(find.text('打开收藏条目'));
        await _pumpUntil(
          tester,
          () => find.text('VIP烟').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byType(PopupMenuButton<String>));
        await tester.pumpAndSettle();
        getFoldersGate = Completer<void>();
        getFoldersEntered = Completer<void>();
        gateFoldersByMap = true;
        await tester.tap(find.text('移动到其他收藏夹'));
        await _pumpUntil(tester, () => getFoldersEntered.isCompleted);

        await tester.tap(find.text('VIP烟'));
        await _pumpUntil(
          tester,
          () => find.text('道具详情页').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        gateFoldersByMap = false;
        getFoldersGate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();

        expect(find.text('道具详情页'), findsOneWidget);
        expect(find.text('移动到收藏夹'), findsNothing);
        Navigator.of(tester.element(find.text('道具详情页'))).pop();
        await tester.pumpAndSettle();

        // 2) C1-05: 管理抽屉点击条目关闭同帧连点新建/重命名/删除不穿透，且弹窗防并发重入
        await tester.tap(find.text('打开收藏管理'));
        await _pumpUntil(
          tester,
          () => find.text('战术烟').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        final pushBeforeAdd = pushObserver.pushCount;
        await tester.tap(find.byTooltip('新建收藏夹'));
        await tester.tap(find.byTooltip('新建收藏夹'), warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(pushObserver.pushCount - pushBeforeAdd, 1);
        expect(find.text('新建收藏夹'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        final pushBeforeDelete = pushObserver.pushCount;
        await tester.tap(find.byIcon(Icons.delete_outline).first);
        await tester.tap(
          find.byIcon(Icons.delete_outline).first,
          warnIfMissed: false,
        );
        await tester.pumpAndSettle();
        expect(pushObserver.pushCount - pushBeforeDelete, 1);
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        final pushBeforeCloseAndNew = pushObserver.pushCount;
        await tester.tap(find.text('战术烟'));
        await tester.tap(find.byTooltip('新建收藏夹'), warnIfMissed: false);
        await _pumpUntil(
          tester,
          () => find.text('VIP烟').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(pushObserver.pushCount - pushBeforeCloseAndNew, 1);
        expect(find.text('新建收藏夹'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        if (!getFoldersGate.isCompleted) getFoldersGate.complete();
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R37-C1-02 showTagFilterSheet 在异步查库期间路由离开后绝不穿透弹在新页面之上',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r37_c1_02_');
        realIsar = await _openTestIsar(tempDir, 'r37_c1_02');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
        });
      });

      var gateCompleter = Completer<void>();
      var gateEntered = Completer<void>();
      var gateEnabled = true;
      final gatedIsar = _TagSheetGateIsar(
        realIsar,
        onMapAreasFindAll: () async {
          if (!gateEnabled) return;
          if (!gateEntered.isCompleted) gateEntered.complete();
          await gateCompleter.future;
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Consumer(
                builder: (hostCtx, ref, _) => Scaffold(
                  body: Column(
                    children: [
                      ElevatedButton(
                        onPressed: () => showTagFilterSheet(
                          hostContext: hostCtx,
                          ref: ref,
                          gameMap: map,
                          layerId: layer.id,
                        ),
                        child: const Text('打开标签筛选'),
                      ),
                      ElevatedButton(
                        onPressed: () => Navigator.of(hostCtx).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const Scaffold(
                              body: Center(child: Text('阻挡详情页')),
                            ),
                          ),
                        ),
                        child: const Text('进入详情页'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.tap(find.text('打开标签筛选'));
        await _pumpUntil(tester, () => gateEntered.isCompleted);

        await tester.tap(find.text('进入详情页'));
        await _pumpUntil(
          tester,
          () => find.text('阻挡详情页').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        gateCompleter.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();

        expect(find.text('阻挡详情页'), findsOneWidget);
        expect(find.text('标签筛选'), findsNothing);

        Navigator.of(tester.element(find.text('阻挡详情页'))).pop();
        await tester.pumpAndSettle();

        gateEnabled = false;
        await tester.tap(find.text('打开标签筛选'));
        await _pumpUntil(
          tester,
          () => find.text('标签筛选').evaluate().isNotEmpty,
        );
        expect(find.text('标签筛选'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        if (!gateCompleter.isCompleted) gateCompleter.complete();
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R37-C1-03 MapScreen 异步导航统一互锁不叠压多路由且不产生孤儿新道具',
        timeout: const Timeout(Duration(seconds: 45)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade existing;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r37_c1_03_');
        realIsar = await _openTestIsar(tempDir, 'r37_c1_03');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        existing = Grenade(
          title: '已有烟',
          type: GrenadeType.smoke,
          xRatio: 0.25,
          yRatio: 0.25,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putSync(existing);
          existing.layer.value = layer;
          existing.layer.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      var layerGate = Completer<void>()..complete();
      var layerEntered = Completer<void>();
      var gateEnabled = false;
      final gatedIsar = _GatedLayerIsar(
        realIsar,
        onMapLayerGet: () async {
          if (!gateEnabled) return;
          if (!layerEntered.isCompleted) layerEntered.complete();
          await layerGate.future;
        },
      );
      final pushObserver = _PushCountingObserver();

      final prevSettings = globalSettingsService;
      globalSettingsService = _DragMoveSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              isarProvider.overrideWithValue(gatedIsar),
            ],
            child: MaterialApp(
              theme: AppTheme.dark(),
              navigatorObservers: [pushObserver],
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        // 1) 编辑态空白点击创建期间：另一个路由已推入时，getLayer 返回后不写入孤儿“新道具”且不叠压路由
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        layerGate = Completer<void>();
        layerEntered = Completer<void>();
        gateEnabled = true;
        await _tapMapAtRatio(tester, 0.70, 0.70);
        await _pumpUntil(tester, () => layerEntered.isCompleted);

        final mapStateContext = tester.element(find.byType(Scaffold).last);
        final pushBeforeOverlay = pushObserver.pushCount;
        unawaited(
          Navigator.of(mapStateContext).push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(
                body: Center(child: Text('外部路由')),
              ),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('外部路由').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        layerGate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pumpAndSettle();

        expect(realIsar.grenades.countSync(), 1);
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        expect(pushObserver.pushCount - pushBeforeOverlay, 1);

        Navigator.of(tester.element(find.text('外部路由'))).pop();
        await tester.pumpAndSettle();

        // 2) 创建成功后详情页未返回前 _isPushingRoute 持续锁住，返回后恢复可再次创建
        gateEnabled = false;
        final pushBeforeCreate = pushObserver.pushCount;
        await _tapMapAtRatio(tester, 0.60, 0.60);
        await _pumpUntil(
          tester,
          () => find.byType(GrenadeDetailScreen).evaluate().isNotEmpty,
        );
        expect(pushObserver.pushCount - pushBeforeCreate, 1);
        expect(realIsar.grenades.countSync(), 2);

        Navigator.of(tester.element(find.byType(GrenadeDetailScreen))).pop();
        await tester.pumpAndSettle();

        await _tapMapAtRatio(tester, 0.80, 0.30);
        await _pumpUntil(
          tester,
          () => find.byType(GrenadeDetailScreen).evaluate().isNotEmpty,
        );
        expect(realIsar.grenades.countSync(), 3);
        expect(tester.takeException(), isNull);
      } finally {
        if (!layerGate.isCompleted) layerGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'R37-C1-04 Dismissible 确认删除后 300ms 收缩期即锁定关面板/切批量/移动/绘制/进详情并完成删除',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade g1;
      late Grenade g2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r37_c1_04_');
        realIsar = await _openTestIsar(tempDir, 'r37_c1_04');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: '收缩期烟1',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        g2 = Grenade(
          title: '留守烟2',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putAllSync([g1, g2]);
          for (final g in [g1, g2]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
      });

      var closeCount = 0;
      var tappedCount = 0;
      final deletedIds = <int>[];
      final deleteCompleter = Completer<void>();
      addTearDown(() {
        if (!deleteCompleter.isCompleted) deleteCompleter.complete();
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: MapClusterListPanelContent(
                    grenades: [g1, g2],
                    cluster: GrenadeCluster(
                      xRatio: 0.3,
                      yRatio: 0.3,
                      grenades: [g1, g2],
                    ),
                    layerId: layer.id,
                    isEditMode: true,
                    isImpactMode: true,
                    useLegacyMarkers: false,
                    selectedImpactTypeFilter: GrenadeType.smoke,
                    selectedImpactGroupId: null,
                    onClosePanel: () => closeCount++,
                    onSelectImpactFilter: (_, __) {},
                    onStartMoveCluster: () {},
                    onStartMoveImpactCluster: () {},
                    onCreateGrenadeAtCluster: () {},
                    onTapGrenade: (_) => tappedCount++,
                    onStartMoveSingleGrenade: (_) {},
                    onStartMoveSingleGrenadeImpact: (_) {},
                    onClearWallbangLine: (_, __) async {},
                    onOpenImpactAreaDrawing: (_) async {},
                    onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                    onDeleteGrenadesInBatch: (items) {
                      deletedIds.addAll(items.map((e) => e.id));
                      return deleteCompleter.future;
                    },
                    onParentRefresh: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // 左滑 g1 并点击弹窗确认删除，立即推进 50ms 停留在 300ms 收缩动画期间
        await tester.drag(find.text('收缩期烟1'), const Offset(-450, 0));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // 此时 onDismissed 尚未触发，但 _confirmingSwipeDeleteIds 已激活 _isDeleteBusy
        expect(deletedIds, isEmpty);
        final closeBtn = tester.widget<IconButton>(
          find
              .ancestor(
                of: find.byIcon(Icons.close),
                matching: find.byType(IconButton),
              )
              .last,
        );
        expect(closeBtn.onPressed, isNull);
        final batchBtn = tester.widget<IconButton>(
          find.ancestor(
            of: find.byIcon(Icons.delete_outline),
            matching: find.byType(IconButton),
          ),
        );
        expect(batchBtn.onPressed, isNull);
        final drawBtn = tester.widget<IconButton>(
          find
              .ancestor(
                of: find.byIcon(Icons.brush),
                matching: find.byType(IconButton),
              )
              .last,
        );
        expect(drawBtn.onPressed, isNull);
        final moveImpactBtn = tester.widget<IconButton>(
          find
              .ancestor(
                of: find.byIcon(Icons.gps_fixed),
                matching: find.byType(IconButton),
              )
              .last,
        );
        expect(moveImpactBtn.onPressed, isNull);
        final g2Tile = tester.widget<ListTile>(
          find.ancestor(
            of: find.text('留守烟2'),
            matching: find.byType(ListTile),
          ),
        );
        expect(g2Tile.onTap, isNull);

        await tester.tap(find.byIcon(Icons.close).last, warnIfMissed: false);
        await tester.tap(find.text('留守烟2'), warnIfMissed: false);
        expect(closeCount, 0);
        expect(tappedCount, 0);

        // 等待收缩动画结束触发 onDismissed，然后放行删库完成解锁
        await tester.pump(const Duration(milliseconds: 350));
        expect(deletedIds, [g1.id]);

        deleteCompleter.complete();
        await tester.pump();
        final closeBtnAfter = tester.widget<IconButton>(
          find
              .ancestor(
                of: find.byIcon(Icons.close),
                matching: find.byType(IconButton),
              )
              .last,
        );
        expect(closeBtnAfter.onPressed, isNotNull);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R37-C1-06 MapCornerToolCapsules 同一 build 内连点上下层钳位在合法区间不越界 F0',
        (tester) async {
      late ProviderContainer container;

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) {
                  container = ProviderScope.containerOf(context);
                  final idx = ref.watch(selectedLayerIndexProvider);
                  return MapCornerToolCapsules(
                    isMobile: false,
                    layerCount: 2,
                    layerIndex: idx,
                    isImpactMode: false,
                    hasSelectedTags: false,
                    onToggleImpactMode: () {},
                    onOpenTagFilter: () {},
                  );
                },
              ),
            ),
          ),
        ),
      );

      // 1) layerIndex=1 时不 pump 重建，直接连续调用两次下一层回调，严格钳位为 0（F1）而非 -1（F0）
      container.read(selectedLayerIndexProvider.notifier).state = 1;
      await tester.pump();
      expect(find.text('F2'), findsOneWidget);

      final downBtn = tester.widget<IconButton>(
        find.ancestor(
          of: find.byIcon(Icons.keyboard_arrow_down_rounded),
          matching: find.byType(IconButton),
        ),
      );
      downBtn.onPressed!();
      downBtn.onPressed!();
      await tester.pump();
      expect(container.read(selectedLayerIndexProvider), 0);
      expect(find.text('F1'), findsOneWidget);
      expect(find.text('F0'), findsNothing);

      // 2) layerIndex=0 时不 pump 重建，直接连续调用两次上一层回调，严格钳位为 1（F2）而非 2
      final upBtn = tester.widget<IconButton>(
        find.ancestor(
          of: find.byIcon(Icons.keyboard_arrow_up_rounded),
          matching: find.byType(IconButton),
        ),
      );
      upBtn.onPressed!();
      upBtn.onPressed!();
      await tester.pump();
      expect(container.read(selectedLayerIndexProvider), 1);
      expect(find.text('F2'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('R46 退场期 addPostFrameCallback 爆点筛选代际隔离回归测试', () {
    testWidgets('R46-01 爆点退场期内打开新簇并选中分组，旧簇迟到单分组自动选中回调不覆写新簇筛选态',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup groupA;
      late ImpactGroup groupB1;
      late ImpactGroup groupB2;
      late Grenade gA;
      late Grenade gB1;
      late Grenade gB2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r46_auto_');
        realIsar = await _openTestIsar(
          tempDir,
          'r46_auto_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        groupA = ImpactGroup(
          name: '簇A唯一分组',
          type: GrenadeType.smoke,
          impactXRatio: 0.25,
          impactYRatio: 0.30,
          layerId: 1,
        );
        groupB1 = ImpactGroup(
          name: '簇B闪光分组',
          type: GrenadeType.flash,
          impactXRatio: 0.75,
          impactYRatio: 0.70,
          layerId: 1,
        );
        groupB2 = ImpactGroup(
          name: '簇B手雷分组',
          type: GrenadeType.he,
          impactXRatio: 0.75,
          impactYRatio: 0.70,
          layerId: 1,
        );
        gA = Grenade(
          title: '簇A烟',
          type: GrenadeType.smoke,
          xRatio: 0.20,
          yRatio: 0.20,
        )
          ..impactXRatio = 0.25
          ..impactYRatio = 0.30;
        gB1 = Grenade(
          title: '簇B闪',
          type: GrenadeType.flash,
          xRatio: 0.70,
          yRatio: 0.65,
        )
          ..impactXRatio = 0.75
          ..impactYRatio = 0.70;
        gB2 = Grenade(
          title: '簇B雷',
          type: GrenadeType.he,
          xRatio: 0.72,
          yRatio: 0.68,
        )
          ..impactXRatio = 0.75
          ..impactYRatio = 0.70;
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          groupA.layerId = layer.id;
          groupB1.layerId = layer.id;
          groupB2.layerId = layer.id;
          await realIsar.impactGroups.putAll([groupA, groupB1, groupB2]);
          gA.impactGroupId = groupA.id;
          gB1.impactGroupId = groupB1.id;
          gB2.impactGroupId = groupB2.id;
          await realIsar.grenades.putAll([gA, gB1, gB2]);
          for (final g in [gA, gB1, gB2]) {
            g.layer.value = layer;
            await g.layer.save();
          }
        });
      });

      var gateClusterAQuery = false;
      final clusterAQueryEntered = Completer<void>();
      final clusterAQueryGate = Completer<void>();
      final proxyIsar = _MapActionGateIsar(
        realIsar,
        onImpactGroupsFindAll: () async {
          if (!gateClusterAQuery) return;
          if (!clusterAQueryEntered.isCompleted) {
            clusterAQueryEntered.complete();
          }
          await clusterAQueryGate.future;
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 打开簇 A 并挂起其 loadImpactGroups 查询
        gateClusterAQuery = true;
        await _tapMapAndOpenPanel(
          tester,
          0.25,
          0.30,
          () => find.text('簇A烟').evaluate().isNotEmpty,
        );
        await _pumpUntil(tester, () => clusterAQueryEntered.isCompleted);
        expect(find.byType(MapClusterListPanel), findsOneWidget);
        expect(find.text('簇A烟'), findsOneWidget);
        final panelA = tester.widget<MapClusterListPanel>(
          find.byType(MapClusterListPanel),
        );

        // 关闭簇 A 进入 200ms 退场期并在退场期内放行旧查询触发 addPostFrameCallback
        gateClusterAQuery = false;
        await tester.tap(
          find.descendant(
            of: find.byType(MapClusterListPanel),
            matching: find.byIcon(Icons.close),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        expect(find.byType(MapClusterListPanel), findsOneWidget);

        clusterAQueryGate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
        await tester.pump();

        // 打开簇 B 并选中手雷分组，再重放簇 A 退场期作用域回调验证不被覆写
        await _tapMapAndOpenPanel(
          tester,
          0.75,
          0.70,
          () => find.text('簇B手雷分组').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('簇B手雷分组'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('簇B雷').evaluate().isNotEmpty,
        );
        expect(find.text('簇B闪'), findsNothing);

        panelA.onScopedSelectImpactFilter?.call(
          groupA.id,
          groupA.type,
          panelA.cluster,
          panelA.layerId,
          panelA.selectionEpoch,
        );
        panelA.onSelectImpactFilter(groupA.id, groupA.type);
        await tester.pump();

        final activePanel = tester
            .widgetList<MapClusterListPanel>(find.byType(MapClusterListPanel))
            .last;
        expect(activePanel.selectedImpactGroupId, groupB2.id);
        expect(activePanel.selectedImpactTypeFilter, GrenadeType.he);
        expect(find.text('簇B雷'), findsOneWidget);
        expect(find.text('簇B闪'), findsNothing);

        // 在 AnimatedSwitcher 200ms 退场窗口内双面板共存时，验证簇 A 迟到自动选中不覆写簇 B
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        final exitGateA = Completer<void>();
        final exitQueryEnteredA = Completer<void>();
        var gateExitA = true;
        final exitProxyIsar = _MapActionGateIsar(
          realIsar,
          onImpactGroupsFindAll: () async {
            if (!gateExitA) return;
            if (!exitQueryEnteredA.isCompleted) exitQueryEnteredA.complete();
            await exitGateA.future;
          },
        );
        final clusterAObj = GrenadeCluster(
          xRatio: 0.25,
          yRatio: 0.30,
          grenades: [gA],
        );
        final clusterBObj = GrenadeCluster(
          xRatio: 0.75,
          yRatio: 0.70,
          grenades: [gB1, gB2],
        );
        GrenadeCluster? selectedCluster = clusterAObj;
        int selectionEpoch = 1;
        int? selectedGroupId;
        int? selectedTypeFilter;
        late StateSetter setHostState;

        void handleScopedFilter(
          int? gid,
          int? tFilter,
          GrenadeCluster cluster,
          int layerIdArg,
          int? epoch,
        ) {
          if (selectedCluster == null) return;
          if (epoch != null && epoch != selectionEpoch) return;
          if (layerIdArg != layer.id ||
              !isSameCluster(selectedCluster, cluster)) {
            return;
          }
          setHostState(() {
            selectedGroupId = gid;
            selectedTypeFilter = tFilter;
          });
        }

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              isarProvider.overrideWithValue(exitProxyIsar),
              mapFilteredGrenadesProvider(layer.id)
                  .overrideWith((_) => Stream.value([gA, gB1, gB2])),
            ],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (_, setState) {
                    setHostState = setState;
                    return AnimatedSwitcher(
                      duration: const Duration(milliseconds: 280),
                      reverseDuration: const Duration(milliseconds: 200),
                      child: selectedCluster != null
                          ? KeyedSubtree(
                              key: ValueKey('panel_$selectionEpoch'),
                              child: MapClusterListPanel(
                                cluster: selectedCluster!,
                                layerId: layer.id,
                                isEditMode: false,
                                isImpactMode: true,
                                useLegacyMarkers: false,
                                selectedImpactTypeFilter: selectedTypeFilter,
                                selectedImpactGroupId: selectedGroupId,
                                selectionEpoch: selectionEpoch,
                                onClosePanel: () {},
                                onScopedSelectImpactFilter: handleScopedFilter,
                                onSelectImpactFilter: (gid, tf) =>
                                    handleScopedFilter(
                                  gid,
                                  tf,
                                  selectedCluster!,
                                  layer.id,
                                  selectionEpoch,
                                ),
                                onStartMoveCluster: (_) {},
                                onStartMoveImpactCluster: (_) {},
                                onCreateGrenadeAtCluster: (_) {},
                                onTapGrenade: (_) {},
                                onStartMoveSingleGrenade: (_) {},
                                onStartMoveSingleGrenadeImpact: (_) {},
                                onClearWallbangLine: (_, __) async {},
                                onOpenImpactAreaDrawing: (_) async {},
                                onOpenGroupImpactAreaDrawing:
                                    (_, __, ___) async {},
                                onDeleteGrenadesInBatch: (_) async {},
                                onParentRefresh: () {},
                              ),
                            )
                          : const SizedBox.shrink(),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(tester, () => exitQueryEnteredA.isCompleted);

        // 先切空触发簇 A 200ms 退场，20ms 后立即打开簇 B 并选中手雷分组，再放行簇 A 查询
        gateExitA = false;
        setHostState(() {
          selectionEpoch++;
          selectedCluster = null;
          selectedGroupId = null;
          selectedTypeFilter = null;
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));

        setHostState(() {
          selectionEpoch++;
          selectedCluster = clusterBObj;
          selectedGroupId = groupB2.id;
          selectedTypeFilter = GrenadeType.he;
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        expect(find.byType(MapClusterListPanel), findsNWidgets(2));

        exitGateA.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(selectedGroupId, groupB2.id);
        expect(selectedTypeFilter, GrenadeType.he);
        expect(tester.takeException(), isNull);
      } finally {
        if (!clusterAQueryGate.isCompleted) clusterAQueryGate.complete();
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R46-02 爆点退场期空子视图清空回调不覆写新楼层筛选态，并验证回退双参兼容路径',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;
      late ImpactGroup groupA;
      late ImpactGroup groupB;
      late Grenade gA1;
      late Grenade gA2;
      late Grenade gB1;
      late Grenade gB2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r46_empty_');
        realIsar = await _openTestIsar(
          tempDir,
          'r46_empty_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Nuke', backgroundPath: '');
        layer1 = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        groupA = ImpactGroup(
          name: '一层烟分组',
          type: GrenadeType.smoke,
          impactXRatio: 0.25,
          impactYRatio: 0.30,
          layerId: 1,
        );
        groupB = ImpactGroup(
          name: '二层火分组',
          type: GrenadeType.molotov,
          impactXRatio: 0.75,
          impactYRatio: 0.70,
          layerId: 2,
        );
        gA1 = Grenade(
          title: '一层组内烟',
          type: GrenadeType.smoke,
          xRatio: 0.20,
          yRatio: 0.20,
        )
          ..impactXRatio = 0.25
          ..impactYRatio = 0.30;
        gA2 = Grenade(
          title: '一层未分类闪',
          type: GrenadeType.flash,
          xRatio: 0.22,
          yRatio: 0.22,
        )
          ..impactXRatio = 0.25
          ..impactYRatio = 0.30;
        gB1 = Grenade(
          title: '二层组内火',
          type: GrenadeType.molotov,
          xRatio: 0.70,
          yRatio: 0.65,
        )
          ..impactXRatio = 0.75
          ..impactYRatio = 0.70;
        gB2 = Grenade(
          title: '二层未分类烟',
          type: GrenadeType.smoke,
          xRatio: 0.72,
          yRatio: 0.68,
        )
          ..impactXRatio = 0.75
          ..impactYRatio = 0.70;
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          for (final l in [layer1, layer2]) {
            l.map.value = map;
            await l.map.save();
            map.layers.add(l);
          }
          await map.layers.save();
          groupA.layerId = layer1.id;
          groupB.layerId = layer2.id;
          await realIsar.impactGroups.putAll([groupA, groupB]);
          gA1.impactGroupId = groupA.id;
          gB1.impactGroupId = groupB.id;
          await realIsar.grenades.putAll([gA1, gA2, gB1, gB2]);
          for (final g in [gA1, gA2]) {
            g.layer.value = layer1;
            await g.layer.save();
          }
          for (final g in [gB1, gB2]) {
            g.layer.value = layer2;
            await g.layer.save();
          }
        });
      });

      var gateLayer1Reload = false;
      final layer1ReloadEntered = Completer<void>();
      final layer1ReloadGate = Completer<void>();
      final proxyIsar = _MapActionGateIsar(
        realIsar,
        onImpactGroupsFindAll: () async {
          if (!gateLayer1Reload) return;
          if (!layer1ReloadEntered.isCompleted) {
            layer1ReloadEntered.complete();
          }
          await layer1ReloadGate.future;
        },
      );

      try {
        late ProviderContainer rootContainer;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Builder(
                builder: (context) {
                  rootContainer = ProviderScope.containerOf(context);
                  return MapScreen(gameMap: map);
                },
              ),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        rootContainer.read(selectedLayerIndexProvider.notifier).state = 0;
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find
              .byWidgetPredicate(
                (w) => w is CustomPaint && w.painter is ClusterBatchPainter,
              )
              .evaluate()
              .isNotEmpty,
        );

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 一层打开簇 A 并进入 groupA 子视图
        await _tapMapAndOpenPanel(
          tester,
          0.25,
          0.30,
          () => find.text('一层烟分组').evaluate().isNotEmpty,
        );
        final panelA = tester.widget<MapClusterListPanel>(
          find.byType(MapClusterListPanel),
        );
        await tester.tap(find.text('一层烟分组'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('一层组内烟').evaluate().isNotEmpty,
        );

        // 挂起二次查组并删除 groupA，使退场面板重载时满足缺失分组清空条件
        gateLayer1Reload = true;
        await tester.runAsync(() async {
          await realIsar.writeTxn(() async {
            await realIsar.impactGroups.delete(groupA.id);
          });
        });
        await _pumpUntil(tester, () => layer1ReloadEntered.isCompleted);

        // 退场期内关闭簇 A、切换至二层，并在 20ms 退场窗口内放行一层查组触发清空回调
        gateLayer1Reload = false;
        await tester.tap(
          find.descendant(
            of: find.byType(MapClusterListPanel),
            matching: find.byIcon(Icons.close),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));

        rootContainer.read(selectedLayerIndexProvider.notifier).state = 1;
        await tester.pump();
        layer1ReloadGate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
        await tester.pump();

        // 在二层打开簇 B 并进入 groupB 子视图，再重放一层清空回调验证不被清零
        await _pumpUntil(
          tester,
          () => find
              .byWidgetPredicate(
                (w) => w is CustomPaint && w.painter is ClusterBatchPainter,
              )
              .evaluate()
              .isNotEmpty,
        );
        await _tapMapAndOpenPanel(
          tester,
          0.75,
          0.70,
          () => find.text('二层火分组').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('二层火分组'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('二层组内火').evaluate().isNotEmpty,
        );
        expect(find.text('二层未分类烟'), findsNothing);

        panelA.onScopedSelectImpactFilter?.call(
          null,
          null,
          panelA.cluster,
          panelA.layerId,
          panelA.selectionEpoch,
        );
        panelA.onSelectImpactFilter(null, null);
        await tester.pump();

        final activePanel = tester
            .widgetList<MapClusterListPanel>(find.byType(MapClusterListPanel))
            .last;
        expect(activePanel.layerId, layer2.id);
        expect(activePanel.selectedImpactGroupId, groupB.id);
        expect(activePanel.selectedImpactTypeFilter, GrenadeType.molotov);
        expect(find.text('二层组内火'), findsOneWidget);
        expect(find.text('二层未分类烟'), findsNothing);

        // 双面板共存退场测试：二层簇 B 子视图激活期间，一层簇 A 退场空子视图清空不覆写簇 B
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        final exitEmptyGate = Completer<void>();
        final exitEmptyEntered = Completer<void>();
        var gateEmptyA = false;
        final exitEmptyIsar = _MapActionGateIsar(
          realIsar,
          onImpactGroupsFindAll: () async {
            if (!gateEmptyA) return;
            if (!exitEmptyEntered.isCompleted) exitEmptyEntered.complete();
            await exitEmptyGate.future;
          },
        );
        final clusterAObj = GrenadeCluster(
          xRatio: 0.25,
          yRatio: 0.30,
          grenades: [gA1, gA2],
        );
        final clusterBObj = GrenadeCluster(
          xRatio: 0.75,
          yRatio: 0.70,
          grenades: [gB1, gB2],
        );
        GrenadeCluster? activeCluster = clusterAObj;
        int activeLayerId = layer1.id;
        int activeEpoch = 1;
        int? activeGroupId = 9999;
        int? activeTypeFilter = GrenadeType.smoke;
        List<Grenade> activeGrenadesList = [gA1, gA2];
        late StateSetter setHostState;

        void handleScopedEmptyFilter(
          int? gid,
          int? tFilter,
          GrenadeCluster cluster,
          int layerIdArg,
          int? epoch,
        ) {
          if (activeCluster == null) return;
          if (epoch != null && epoch != activeEpoch) return;
          if (layerIdArg != activeLayerId ||
              !isSameCluster(activeCluster, cluster)) {
            return;
          }
          setHostState(() {
            activeGroupId = gid;
            activeTypeFilter = tFilter;
          });
        }

        gateEmptyA = true;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              isarProvider.overrideWithValue(exitEmptyIsar),
              mapFilteredGrenadesProvider(layer1.id)
                  .overrideWith((_) => Stream.value([gA1, gA2])),
              mapFilteredGrenadesProvider(layer2.id)
                  .overrideWith((_) => Stream.value([gB1, gB2])),
            ],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (_, setState) {
                    setHostState = setState;
                    return AnimatedSwitcher(
                      duration: const Duration(milliseconds: 280),
                      reverseDuration: const Duration(milliseconds: 200),
                      child: activeCluster != null
                          ? KeyedSubtree(
                              key: ValueKey('empty_panel_$activeEpoch'),
                              child: MapClusterListPanel(
                                cluster: activeCluster!,
                                layerId: activeLayerId,
                                isEditMode: false,
                                isImpactMode: true,
                                useLegacyMarkers: false,
                                selectedImpactTypeFilter: activeTypeFilter,
                                selectedImpactGroupId: activeGroupId,
                                selectionEpoch: activeEpoch,
                                onClosePanel: () {},
                                onScopedSelectImpactFilter:
                                    handleScopedEmptyFilter,
                                onSelectImpactFilter: (gid, tf) =>
                                    handleScopedEmptyFilter(
                                  gid,
                                  tf,
                                  activeCluster!,
                                  activeLayerId,
                                  activeEpoch,
                                ),
                                onStartMoveCluster: (_) {},
                                onStartMoveImpactCluster: (_) {},
                                onCreateGrenadeAtCluster: (_) {},
                                onTapGrenade: (_) {},
                                onStartMoveSingleGrenade: (_) {},
                                onStartMoveSingleGrenadeImpact: (_) {},
                                onClearWallbangLine: (_, __) async {},
                                onOpenImpactAreaDrawing: (_) async {},
                                onOpenGroupImpactAreaDrawing:
                                    (_, __, ___) async {},
                                onDeleteGrenadesInBatch: (_) async {},
                                onParentRefresh: () {},
                              ),
                            )
                          : const SizedBox.shrink(),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(tester, () => exitEmptyEntered.isCompleted);

        gateEmptyA = false;
        setHostState(() {
          activeEpoch++;
          activeCluster = null;
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));

        setHostState(() {
          activeEpoch++;
          activeCluster = clusterBObj;
          activeLayerId = layer2.id;
          activeGrenadesList = [gB1, gB2];
          activeGroupId = groupB.id;
          activeTypeFilter = GrenadeType.molotov;
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        expect(find.byType(MapClusterListPanel), findsNWidgets(2));
        expect(activeGrenadesList, hasLength(2));

        exitEmptyGate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(activeGroupId, groupB.id);
        expect(activeTypeFilter, GrenadeType.molotov);

        // 验证未传 onScopedSelectImpactFilter 时仍兼容回退到双参 onSelectImpactFilter
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        final fallbackCalls = <(int?, int?)>[];
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: MapClusterListPanelContent(
                  grenades: [gB1, gB2],
                  cluster: clusterBObj,
                  layerId: layer2.id,
                  isEditMode: false,
                  isImpactMode: true,
                  useLegacyMarkers: false,
                  selectedImpactTypeFilter: GrenadeType.molotov,
                  selectedImpactGroupId: groupB.id,
                  selectionEpoch: 9,
                  onClosePanel: () {},
                  onSelectImpactFilter: (gid, tf) =>
                      fallbackCalls.add((gid, tf)),
                  onStartMoveCluster: () {},
                  onStartMoveImpactCluster: () {},
                  onCreateGrenadeAtCluster: () {},
                  onTapGrenade: (_) {},
                  onStartMoveSingleGrenade: (_) {},
                  onStartMoveSingleGrenadeImpact: (_) {},
                  onClearWallbangLine: (_, __) async {},
                  onOpenImpactAreaDrawing: (_) async {},
                  onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                  onDeleteGrenadesInBatch: (_) async {},
                  onParentRefresh: () {},
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('二层组内火').evaluate().isNotEmpty,
        );
        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pump();
        expect(fallbackCalls, [(null, null)]);
        expect(tester.takeException(), isNull);
      } finally {
        if (!layer1ReloadGate.isCompleted) layer1ReloadGate.complete();
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R50 占位过滤、移动剥离、爆点清理与分组/区域筛选回归测试', () {
    test('Bug #6: clusterGrenades 与 partitionSpawnGrenades 跳过未设投掷点占位且爆点模式保留',
        () {
      final config = spawnPointData['mirage']!;
      final ctSpawn = config.ctSpawns.first;
      final unsetAtSpawn = _makeGrenade(
        id: 1,
        xRatio: ctSpawn.x,
        yRatio: ctSpawn.y,
        impactXRatio: ctSpawn.x,
        impactYRatio: ctSpawn.y,
      );
      final unsetRegular = _makeGrenade(
        id: 2,
        xRatio: 0.42,
        yRatio: 0.48,
        impactXRatio: 0.42,
        impactYRatio: 0.48,
      );
      final realAtSpawn = _makeGrenade(
        id: 3,
        xRatio: ctSpawn.x,
        yRatio: ctSpawn.y,
        impactXRatio: 0.60,
        impactYRatio: 0.60,
      );
      final realRegular = _makeGrenade(
        id: 4,
        xRatio: 0.25,
        yRatio: 0.30,
        impactXRatio: 0.70,
        impactYRatio: 0.70,
      );
      final wallbangZero = _makeGrenade(
        id: 5,
        xRatio: 0.80,
        yRatio: 0.20,
        type: GrenadeType.wallbang,
        impactXRatio: 0.80,
        impactYRatio: 0.20,
      );

      expect(isUnsetThrowImpactPlaceholder(unsetAtSpawn), isTrue);
      expect(isUnsetThrowImpactPlaceholder(unsetRegular), isTrue);
      expect(isUnsetThrowImpactPlaceholder(realAtSpawn), isFalse);
      expect(isUnsetThrowImpactPlaceholder(realRegular), isFalse);
      expect(isUnsetThrowImpactPlaceholder(wallbangZero), isFalse);

      final throwClusters = clusterGrenades(
        [unsetAtSpawn, unsetRegular, realAtSpawn, realRegular, wallbangZero],
        threshold: 0.02,
      );
      expect(
        throwClusters.expand((c) => c.grenades).map((g) => g.id).toSet(),
        equals({3, 4, 5}),
      );

      final unsetOnlyPartition = partitionSpawnGrenades(
        config,
        [unsetAtSpawn, unsetRegular],
        includeCasual: false,
      );
      expect(unsetOnlyPartition.occupiedKeys, isEmpty);
      expect(unsetOnlyPartition.spawnEntries, isEmpty);
      expect(unsetOnlyPartition.regularGrenades, isEmpty);

      final mixedPartition = partitionSpawnGrenades(
        config,
        [unsetAtSpawn, unsetRegular, realAtSpawn, realRegular],
        includeCasual: false,
      );
      expect(mixedPartition.occupiedKeys, equals({'ct-${ctSpawn.id}'}));
      expect(
        mixedPartition.spawnEntries.single.cluster.grenades.map((g) => g.id),
        equals([3]),
      );
      expect(
        mixedPartition.regularGrenades.map((g) => g.id).toList(),
        equals([4]),
      );

      final impactClusters = clusterGrenadesByImpact(
        [unsetAtSpawn, unsetRegular, realAtSpawn, realRegular],
        threshold: 0.02,
      );
      expect(
        impactClusters.expand((c) => c.grenades).map((g) => g.id).toSet(),
        equals({1, 2, 3, 4}),
      );
    });

    testWidgets('Bug #9: 标准模式移动子簇合并邻近静止点位时剥离移动成员并重算质心保留静止簇', (tester) async {
      final movingG = _makeGrenade(
        id: 101,
        xRatio: 0.30,
        yRatio: 0.30,
        impactXRatio: 0.60,
        impactYRatio: 0.60,
      );
      final stillRegularG = _makeGrenade(
        id: 102,
        xRatio: 0.31,
        yRatio: 0.31,
        impactXRatio: 0.70,
        impactYRatio: 0.70,
      );
      final movingSpawnG = _makeGrenade(
        id: 103,
        xRatio: 0.80,
        yRatio: 0.80,
        impactXRatio: 0.20,
        impactYRatio: 0.20,
      );
      final stillSpawnG = _makeGrenade(
        id: 104,
        xRatio: 0.802,
        yRatio: 0.801,
        impactXRatio: 0.25,
        impactYRatio: 0.25,
      );
      final movingSubCluster = GrenadeCluster(
        xRatio: 0.30,
        yRatio: 0.30,
        grenades: [movingG, movingSpawnG],
      );
      final spawnCluster = GrenadeCluster(
        xRatio: 0.80,
        yRatio: 0.80,
        grenades: [movingSpawnG, stillSpawnG],
      );
      final tick = ValueNotifier<int>(0);
      addTearDown(tick.dispose);

      var capturedPaint = <GrenadeCluster>[];
      var capturedTap = <GrenadeCluster>[];
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 400,
                child: Builder(
                  builder: (ctx) => Stack(
                    children: buildMapMarkerOverlayWidgets(
                      context: ctx,
                      list: [movingG, stillRegularG, movingSpawnG, stillSpawnG],
                      constraints: const BoxConstraints.tightFor(
                        width: 400,
                        height: 400,
                      ),
                      scale: 1.0,
                      markerScale: 1.0,
                      imageBounds: computeMapImageBounds(400, 400),
                      visibleRatioRect: (
                        left: 0.0,
                        top: 0.0,
                        right: 1.0,
                        bottom: 1.0,
                      ),
                      pointCullMarginX: 0.1,
                      pointCullMarginY: 0.1,
                      lineCullMarginX: 0.1,
                      lineCullMarginY: 0.1,
                      isEditMode: true,
                      isImpactMode: false,
                      useLegacyMarkers: false,
                      currentLayerId: 1,
                      spawnPartition: (
                        occupiedKeys: const {'ct-1'},
                        regularGrenades: [movingG, stillRegularG],
                        spawnEntries: [(key: 'ct-1', cluster: spawnCluster)],
                      ),
                      selectedClusterForImpact: null,
                      selectedImpactTypeFilter: null,
                      selectedImpactGroupId: null,
                      draggingCluster: movingSubCluster,
                      joystickCluster: null,
                      draggingImpactCluster: null,
                      joystickImpactCluster: null,
                      isBatchedClusterLongPressDragActive: false,
                      frozenThrowBatchClusters: null,
                      frozenImpactBatchClusters: null,
                      batchedDragVisualTick: tick,
                      grenadeTypePictures: const {},
                      adaptiveClusterThreshold: 0.05,
                      getThrowClusters: (g, {required threshold}) =>
                          clusterGrenades(g, threshold: threshold),
                      getImpactClusters: (g, {required threshold}) =>
                          clusterGrenadesByImpact(g, threshold: threshold),
                      buildImpactClusterWidget: (_, __) =>
                          const SizedBox.shrink(),
                      buildThrowClusterWidget: (_, __) =>
                          const SizedBox.shrink(),
                      setBatchState: ({
                        required tapClusters,
                        required paintClusters,
                        required enableHitTest,
                        required clustersAreImpact,
                      }) {
                        capturedTap = tapClusters;
                        capturedPaint = paintClusters;
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(capturedPaint, hasLength(1));
      expect(capturedPaint.single.grenades.map((g) => g.id), equals([102]));
      expect(capturedPaint.single.xRatio, closeTo(0.31, 1e-9));
      expect(capturedPaint.single.yRatio, closeTo(0.31, 1e-9));

      expect(capturedTap, hasLength(2));
      expect(capturedTap[1].grenades.map((g) => g.id), equals([104]));
      expect(capturedTap[1].xRatio, closeTo(0.802, 1e-9));
      expect(capturedTap[1].yRatio, closeTo(0.801, 1e-9));
    });

    testWidgets('Bug #10-1: 地图单移爆点距离 >= 0.02 或清空爆点时同步清理 description',
        timeout: const Timeout(Duration(seconds: 40)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late Grenade gSmoke;
      late Grenade gWallbang;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_bug10_desc_');
        isar = await _openTestIsar(tempDir, 'bug10_desc');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          gSmoke = Grenade(
            title: '单移清理描述烟',
            type: GrenadeType.smoke,
            xRatio: 0.20,
            yRatio: 0.20,
          )
            ..impactXRatio = 0.40
            ..impactYRatio = 0.40
            ..description = '旧A包点烟';
          gWallbang = Grenade(
            title: '清穿线描述点',
            type: GrenadeType.wallbang,
            xRatio: 0.70,
            yRatio: 0.25,
          )
            ..impactXRatio = 0.85
            ..impactYRatio = 0.25
            ..description = '残留穿线爆点名';
          isar.grenades.putAllSync([gSmoke, gWallbang]);
          for (final g in [gSmoke, gWallbang]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 1) 标准模式下清空穿线（x == null || y == null）时同步清空 description
        await _tapMapAndOpenPanel(
          tester,
          0.70,
          0.25,
          () => find.byTooltip('清除穿线').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('清除穿线'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () =>
              isar.grenades.getSync(gWallbang.id)?.impactXRatio == null &&
              find.text('穿线已清除').evaluate().isNotEmpty,
        );
        expect(isar.grenades.getSync(gWallbang.id)!.description, isNull);
        await _dismissShortSnackBar(tester);

        // 2) 爆点模式下先微移（< 0.02）保留 description，再移远（>= 0.02）清空 description
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.40,
          0.40,
          () => find.byTooltip('设置/移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('设置/移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图移动爆点「单移清理描述烟」').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.405, 0.405);
        await _pumpUntil(
          tester,
          () =>
              ((isar.grenades.getSync(gSmoke.id)?.impactXRatio ?? 0) - 0.405)
                      .abs() <
                  0.004 &&
              find.text('✓ 爆点位置已更新').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);
        expect(isar.grenades.getSync(gSmoke.id)!.description, '旧A包点烟');

        await _tapMapAndOpenPanel(
          tester,
          0.405,
          0.405,
          () => find.byTooltip('设置/移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('设置/移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图移动爆点「单移清理描述烟」').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.55, 0.55);
        await _pumpUntil(
          tester,
          () =>
              (isar.grenades.getSync(gSmoke.id)?.impactXRatio ?? 0) > 0.50 &&
              find.text('✓ 爆点位置已更新').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);
        expect(isar.grenades.getSync(gSmoke.id)!.description, isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets(
        'Bug #10-2: showAssignGrenadesToGroupDialog 拦截独立投掷点与目标分组爆点零长度重合',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late ImpactGroup targetGroup;
      late Grenade gConflict;
      late Grenade gSafe;
      var savedCalls = 0;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_bug10_assign_');
        isar = await _openTestIsar(tempDir, 'bug10_assign');
        final map = GameMap(name: 'Dust2', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          targetGroup = ImpactGroup(
            name: '中门烟',
            type: GrenadeType.smoke,
            layerId: layer.id,
            impactXRatio: 0.50,
            impactYRatio: 0.50,
          );
          isar.impactGroups.putSync(targetGroup);
          gConflict = Grenade(
            title: '重合冲突烟',
            type: GrenadeType.smoke,
            xRatio: 0.50,
            yRatio: 0.50,
          )
            ..impactXRatio = 0.20
            ..impactYRatio = 0.20;
          gSafe = Grenade(
            title: '安全可归组烟',
            type: GrenadeType.smoke,
            xRatio: 0.15,
            yRatio: 0.15,
          )
            ..impactXRatio = 0.20
            ..impactYRatio = 0.20;
          isar.grenades.putAllSync([gConflict, gSafe]);
          for (final g in [gConflict, gSafe]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
      });

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showAssignGrenadesToGroupDialog(
                    context: ctx,
                    isar: isar,
                    group: targetGroup,
                    allGrenades: [gConflict, gSafe],
                    useLegacyMarkers: false,
                    setPanelState: null,
                    onSaved: () => savedCalls++,
                  ),
                  child: const Text('打开归组'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开归组'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('安全可归组烟'));
        await tester.tap(find.text('重合冲突烟'));
        await tester.pump();
        await tester.tap(find.text('确定'));
        await tester.pumpAndSettle();

        expect(find.textContaining('重合'), findsOneWidget);
        expect(find.text('确定'), findsOneWidget);
        expect(savedCalls, 0);
        // 拦截回滚原子性：安全烟与冲突烟均未写入脏分组或退化坐标
        final conflictInDb = isar.grenades.getSync(gConflict.id)!;
        final safeInDb = isar.grenades.getSync(gSafe.id)!;
        expect(conflictInDb.impactGroupId, isNull);
        expect(conflictInDb.impactXRatio, closeTo(0.20, 1e-6));
        expect(safeInDb.impactGroupId, isNull);
        expect(safeInDb.impactXRatio, closeTo(0.20, 1e-6));
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('Bug #11: 顶部筛选激活时在自定义分组子视图移动爆点协同平移隐藏同组成员',
        timeout: const Timeout(Duration(seconds: 40)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late ImpactGroup group;
      late Grenade gCt;
      late Grenade gT;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_bug11_group_');
        isar = await _openTestIsar(tempDir, 'bug11_group');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          group = ImpactGroup(
            name: '拱门联合烟',
            type: GrenadeType.smoke,
            layerId: layer.id,
            impactXRatio: 0.40,
            impactYRatio: 0.40,
          );
          isar.impactGroups.putSync(group);
          gCt = Grenade(
            title: 'CT拱门烟',
            type: GrenadeType.smoke,
            team: TeamType.ct,
            xRatio: 0.15,
            yRatio: 0.25,
          )
            ..impactXRatio = 0.40
            ..impactYRatio = 0.40
            ..impactGroupId = group.id;
          gT = Grenade(
            title: 'T拱门烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.75,
            yRatio: 0.75,
          )
            ..impactXRatio = 0.40
            ..impactYRatio = 0.40
            ..impactGroupId = group.id;
          isar.grenades.putAllSync([gCt, gT]);
          for (final g in [gCt, gT]) {
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: isar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        // 顶部阵营筛选切为 CT，隐藏同组内的 T 烟雾弹
        await tester.tap(find.text('CT'));
        await tester.pump();

        await _tapMapAndOpenPanel(
          tester,
          0.40,
          0.40,
          () => find.text('拱门联合烟').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('拱门联合烟'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );

        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.70, 0.60);
        await _pumpUntil(
          tester,
          () => (isar.impactGroups.getSync(group.id)?.impactXRatio ?? 0) > 0.65,
        );

        final updatedGroup = isar.impactGroups.getSync(group.id)!;
        final updatedCt = isar.grenades.getSync(gCt.id)!;
        final updatedT = isar.grenades.getSync(gT.id)!;
        expect(updatedGroup.impactXRatio, closeTo(0.70, 0.02));
        expect(updatedGroup.impactYRatio, closeTo(0.60, 0.02));
        expect(updatedCt.impactGroupId, group.id);
        expect(updatedCt.impactXRatio, closeTo(0.70, 0.02));
        expect(updatedCt.impactYRatio, closeTo(0.60, 0.02));
        expect(updatedT.impactGroupId, group.id);
        expect(updatedT.impactXRatio, closeTo(0.70, 0.02));
        expect(updatedT.impactYRatio, closeTo(0.60, 0.02));
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets(
        'Bug #13: 已绑道具但未画几何的区域标签保留在 loadValidTagIds 与 showTagFilterSheet 中',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Tag areaBoundOnly;
      late Tag areaUnboundEmpty;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_bug13_area_tag_');
        isar = await _openTestIsar(tempDir, 'bug13_area_tag');
        map = GameMap(name: 'Inferno', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);
        areaBoundOnly = Tag(
          name: '香蕉道未画几何区',
          dimension: TagDimension.area,
          colorValue: 0xFF4CAF50,
          mapId: map.id,
        );
        areaUnboundEmpty = Tag(
          name: '孤立空区域标签',
          dimension: TagDimension.area,
          colorValue: 0xFF9C27B0,
          mapId: map.id,
        );
        final grenade = Grenade(
          title: '绑定无几何区域烟',
          type: GrenadeType.smoke,
          xRatio: 0.30,
          yRatio: 0.30,
        );
        isar.writeTxnSync(() {
          isar.tags.putAllSync([areaBoundOnly, areaUnboundEmpty]);
          isar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
          isar.grenadeTags.putSync(
            GrenadeTag(grenadeId: grenade.id, tagId: areaBoundOnly.id),
          );
        });
      });

      try {
        final validIds = await tester.runAsync(
          () => loadValidTagIds(isar, [areaBoundOnly.id, areaUnboundEmpty.id]),
        );
        expect(validIds, equals({areaBoundOnly.id}));

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Consumer(
                  builder: (ctx, ref, _) => ElevatedButton(
                    onPressed: () => showTagFilterSheet(
                      hostContext: ctx,
                      ref: ref,
                      gameMap: map,
                      layerId: layer.id,
                    ),
                    child: const Text('打开标签筛选'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开标签筛选'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('香蕉道未画几何区').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.text('香蕉道未画几何区'), findsOneWidget);
        expect(find.text('孤立空区域标签'), findsNothing);
        await tester.tap(find.text('香蕉道未画几何区'));
        await tester.pump();
        expect(find.text('已选 1 个标签'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('R58-B3-03: 地图页 6 个弹窗与底部面板非栈顶拦截、防重入锁释放及收藏夹管理同步跳转不误拦',
        timeout: const Timeout(Duration(seconds: 40)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap gameMap;
      late MapLayer layer;
      late ImpactGroup group;
      late Grenade favGrenade;
      late FavoriteFolder customFolder;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r58_b3_03_');
        realIsar = await _openTestIsar(tempDir, 'r58_b3_03');
        gameMap = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(gameMap);
          realIsar.mapLayers.putSync(layer);
          gameMap.layers.add(layer);
          gameMap.layers.saveSync();
          group = ImpactGroup(
            name: 'R58测试组',
            type: GrenadeType.smoke,
            layerId: layer.id,
            impactXRatio: 0.4,
            impactYRatio: 0.4,
          );
          realIsar.impactGroups.putSync(group);
          favGrenade = Grenade(
            title: 'R58收藏烟',
            type: GrenadeType.smoke,
            xRatio: 0.2,
            yRatio: 0.2,
            isFavorite: true,
          )
            ..impactXRatio = 0.4
            ..impactYRatio = 0.4;
          realIsar.grenades.putSync(favGrenade);
          favGrenade.layer.value = layer;
          favGrenade.layer.saveSync();
        });
        final folderSvc = FavoriteFolderService(realIsar);
        customFolder = await folderSvc.createFolder(gameMap.id, 'R58常用夹');
        await folderSvc.setFavorite(
          favGrenade.id,
          favorite: true,
          folderId: customFolder.id,
        );
      });

      final folderService = FavoriteFolderService(realIsar);
      final cluster = GrenadeCluster(
        xRatio: 0.4,
        yRatio: 0.4,
        grenades: [favGrenade],
      );
      var deletedCallbacks = 0;
      late BuildContext hostCtx;
      late WidgetRef hostRef;

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              isarProvider.overrideWithValue(realIsar),
              isEditModeProvider.overrideWith((ref) => true),
            ],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Consumer(
                  builder: (ctx, ref, _) {
                    hostCtx = ctx;
                    hostRef = ref;
                    return const Center(child: Text('R58地图宿主'));
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1) 压入覆盖页模拟非栈顶时，6 个入口全部被拦截
        unawaited(
          Navigator.of(hostCtx).push<void>(
            MaterialPageRoute<void>(
              builder: (_) =>
                  const Scaffold(body: Center(child: Text('顶层遮挡页'))),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('顶层遮挡页'), findsOneWidget);

        unawaited(
          showFavoriteFolderItemsSheet(
            hostContext: hostCtx,
            gameMap: gameMap,
            folderService: folderService,
            folderId: customFolder.id,
            onGrenadeTap: (_) {},
          ),
        );
        unawaited(
          showSpawnPointBottomSheet(
            context: hostCtx,
            ref: hostRef,
            spawn: const SpawnPoint(1, 0.2, 0.3),
            isCT: true,
            layerId: layer.id,
            onCreateAtSpawn: (_, __) {},
          ),
        );
        unawaited(
          showAddImpactGroupDialog(
            context: hostCtx,
            isar: realIsar,
            cluster: cluster,
            layerId: layer.id,
            setPanelState: (_) {},
            onCreated: () {},
          ),
        );
        unawaited(
          showAssignGrenadesToGroupDialog(
            context: hostCtx,
            isar: realIsar,
            group: group,
            allGrenades: [favGrenade],
            useLegacyMarkers: false,
            setPanelState: null,
            onSaved: () {},
          ),
        );
        unawaited(
          showRenameImpactPointDialog(
            context: hostCtx,
            isar: realIsar,
            group: group,
            onSuccess: () {},
          ),
        );
        unawaited(
          deleteImpactGroup(
            context: hostCtx,
            isar: realIsar,
            group: group,
            setPanelState: null,
            onDeleted: () => deletedCallbacks++,
          ),
        );
        await tester.pump();
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text('R58收藏烟'), findsNothing);
        expect(find.text('CT 出生点 #1'), findsNothing);

        Navigator.of(tester.element(find.text('顶层遮挡页'))).pop();
        await tester.pumpAndSettle();

        // 2) showFavoriteFolderItemsSheet 连点互斥，关闭后可重开，且 Manager 同步跳转不误拦
        unawaited(
          showFavoriteFolderItemsSheet(
            hostContext: hostCtx,
            gameMap: gameMap,
            folderService: folderService,
            folderId: customFolder.id,
            onGrenadeTap: (_) {},
          ),
        );
        unawaited(
          showFavoriteFolderItemsSheet(
            hostContext: hostCtx,
            gameMap: gameMap,
            folderService: folderService,
            folderId: customFolder.id,
            onGrenadeTap: (_) {},
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('R58收藏烟').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.text('R58收藏烟'), findsOneWidget);
        Navigator.of(tester.element(find.text('R58收藏烟'))).pop();
        await tester.pumpAndSettle();
        expect(find.text('R58收藏烟'), findsNothing);

        unawaited(
          showFavoriteFolderManager(
            hostContext: hostCtx,
            gameMap: gameMap,
            folderService: folderService,
            onGrenadeTap: (_) {},
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('R58常用夹').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('R58常用夹'));
        await _pumpUntil(
          tester,
          () => find.text('R58收藏烟').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.text('R58收藏烟'), findsOneWidget);
        Navigator.of(tester.element(find.text('R58收藏烟'))).pop();
        await tester.pumpAndSettle();

        // 3) showSpawnPointBottomSheet 连点互斥且关闭后可重开
        unawaited(
          showSpawnPointBottomSheet(
            context: hostCtx,
            ref: hostRef,
            spawn: const SpawnPoint(2, 0.2, 0.3),
            isCT: true,
            layerId: layer.id,
            onCreateAtSpawn: (_, __) {},
          ),
        );
        unawaited(
          showSpawnPointBottomSheet(
            context: hostCtx,
            ref: hostRef,
            spawn: const SpawnPoint(3, 0.2, 0.3),
            isCT: false,
            layerId: layer.id,
            onCreateAtSpawn: (_, __) {},
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('CT 出生点 #2'), findsOneWidget);
        expect(find.text('T 出生点 #3'), findsNothing);
        Navigator.of(tester.element(find.text('CT 出生点 #2'))).pop();
        await tester.pumpAndSettle();

        unawaited(
          showSpawnPointBottomSheet(
            context: hostCtx,
            ref: hostRef,
            spawn: const SpawnPoint(3, 0.2, 0.3),
            isCT: false,
            layerId: layer.id,
            onCreateAtSpawn: (_, __) {},
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('T 出生点 #3'), findsOneWidget);
        Navigator.of(tester.element(find.text('T 出生点 #3'))).pop();
        await tester.pumpAndSettle();

        // 4) 爆点组 4 个弹窗互斥防重入与关闭后可再开
        unawaited(
          showAddImpactGroupDialog(
            context: hostCtx,
            isar: realIsar,
            cluster: cluster,
            layerId: layer.id,
            setPanelState: (_) {},
            onCreated: () {},
          ),
        );
        unawaited(
          showAddImpactGroupDialog(
            context: hostCtx,
            isar: realIsar,
            cluster: cluster,
            layerId: layer.id,
            setPanelState: (_) {},
            onCreated: () {},
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        unawaited(
          showAssignGrenadesToGroupDialog(
            context: hostCtx,
            isar: realIsar,
            group: group,
            allGrenades: [favGrenade],
            useLegacyMarkers: false,
            setPanelState: null,
            onSaved: () {},
          ),
        );
        unawaited(
          showRenameImpactPointDialog(
            context: hostCtx,
            isar: realIsar,
            group: group,
            onSuccess: () {},
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.textContaining('分类投掷点到'), findsOneWidget);
        expect(find.text('重命名分组'), findsNothing);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        unawaited(
          showRenameImpactPointDialog(
            context: hostCtx,
            isar: realIsar,
            group: group,
            onSuccess: () {},
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('重命名分组'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 5) deleteImpactGroup 确认期间宿主退场（!mounted / 非栈顶）与关库复核均安全拦截
        final proxyIsar = _R58MapCloseProxyIsar(realIsar);
        unawaited(
          deleteImpactGroup(
            context: hostCtx,
            isar: proxyIsar,
            group: group,
            setPanelState: null,
            onDeleted: () => deletedCallbacks++,
          ),
        );
        unawaited(
          deleteImpactGroup(
            context: hostCtx,
            isar: proxyIsar,
            group: group,
            setPanelState: null,
            onDeleted: () => deletedCallbacks++,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('删除分组'), findsOneWidget);
        proxyIsar.forceClosed = true;
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        expect(deletedCallbacks, 0);
        expect(realIsar.impactGroups.getSync(group.id), isNotNull);

        proxyIsar.forceClosed = false;
        unawaited(
          deleteImpactGroup(
            context: hostCtx,
            isar: proxyIsar,
            group: group,
            setPanelState: null,
            onDeleted: () => deletedCallbacks++,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('删除分组'), findsOneWidget);
        final hostRoute = ModalRoute.of(hostCtx)!;
        Navigator.of(hostCtx).removeRoute(hostRoute);
        await tester.pump();
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        expect(deletedCallbacks, 0);
        expect(realIsar.impactGroups.getSync(group.id), isNotNull);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R59 爆点分组新建/重命名/移动单调时间戳推进与旧墓碑清理回归测试', () {
    testWidgets('R59-01 新建同语义键爆点分组时单调推进 updatedAt 且精确清理目标旧墓碑',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      final basePrefsStore = SharedPreferencesStorePlatform.instance;
      final prefsStore = _ThrowingSetPrefsStore({});
      SharedPreferencesStorePlatform.instance = prefsStore;
      addTearDown(
          () => SharedPreferencesStorePlatform.instance = basePrefsStore);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late Grenade gSmoke;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r59_add_group_');
        isar = await _openTestIsar(tempDir, 'r59_add_group');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          gSmoke = Grenade(
            title: 'A包烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.20,
            yRatio: 0.20,
          )
            ..impactXRatio = 0.40
            ..impactYRatio = 0.40;
          isar.grenades.putSync(gSmoke);
          gSmoke.layer.value = layer;
          gSmoke.layer.saveSync();
        });
      });

      final futureDeletedAtMs = DateTime.now().millisecondsSinceEpoch + 120000;
      final targetKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.smoke,
        name: 'A包烟',
        impactXRatio: 0.40,
        impactYRatio: 0.40,
      );
      final unrelatedKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.flash,
        name: '无关闪',
        impactXRatio: 0.80,
        impactYRatio: 0.80,
      );
      await tester.runAsync(() async {
        await LanSyncLocalStore().upsertEntityTombstones([
          buildImpactGroupTombstoneEntry(
            mapName: 'Mirage',
            layerName: 'Default',
            type: GrenadeType.smoke,
            name: 'A包烟',
            impactXRatio: 0.40,
            impactYRatio: 0.40,
            deletedAtMs: futureDeletedAtMs,
          ),
          buildImpactGroupTombstoneEntry(
            mapName: 'Mirage',
            layerName: 'Default',
            type: GrenadeType.flash,
            name: '无关闪',
            impactXRatio: 0.80,
            impactYRatio: 0.80,
            deletedAtMs: futureDeletedAtMs,
          ),
        ]);
      });

      final cluster = GrenadeCluster(
        xRatio: 0.40,
        yRatio: 0.40,
        grenades: [gSmoke],
      );
      var createdCallbacks = 0;

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Column(
                  children: [
                    ElevatedButton(
                      onPressed: () => showAddImpactGroupDialog(
                        context: ctx,
                        isar: isar,
                        cluster: cluster,
                        layerId: layer.id,
                        setPanelState: (fn) => fn(),
                        onCreated: () => createdCallbacks++,
                      ),
                      child: const Text('打开新建分组'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开新建分组'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, 'A包烟');
        await tester.tap(find.text('创建'));
        await _pumpUntil(tester, () => createdCallbacks == 1);

        final createdGroup =
            isar.impactGroups.filter().nameEqualTo('A包烟').findFirstSync()!;
        expect(
          createdGroup.updatedAt.millisecondsSinceEpoch,
          greaterThan(futureDeletedAtMs),
        );
        final remaining = await tester.runAsync(
          () => LanSyncLocalStore().loadEntityTombstones(
            entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
          ),
        );
        expect(remaining!.values.any((e) => e.entityKey == targetKey), isFalse);
        expect(
            remaining.values.any((e) => e.entityKey == unrelatedKey), isTrue);

        // 验证墓碑存储写入失败时不阻断同弹窗建组保存流程
        prefsStore.throwOnSetValue = true;
        await tester.tap(find.text('打开新建分组'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, 'A包备用烟');
        await tester.tap(find.text('创建'));
        await _pumpUntil(tester, () => createdCallbacks == 2);
        expect(
          isar.impactGroups.filter().nameEqualTo('A包备用烟').findFirstSync(),
          isNotNull,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('R59-02 跨名称重命名恢复旧名称时同时单调推进新旧键时间戳并清理目标旧墓碑',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      final basePrefsStore = SharedPreferencesStorePlatform.instance;
      final prefsStore = _ThrowingSetPrefsStore({});
      SharedPreferencesStorePlatform.instance = prefsStore;
      addTearDown(
          () => SharedPreferencesStorePlatform.instance = basePrefsStore);

      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup group;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r59_rename_group_');
        isar = await _openTestIsar(tempDir, 'r59_rename_group');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          group = ImpactGroup(
            name: '临时烟名',
            type: GrenadeType.smoke,
            impactXRatio: 0.45,
            impactYRatio: 0.45,
            layerId: layer.id,
          );
          isar.impactGroups.putSync(group);
        });
      });

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final targetOldTombstoneMs = nowMs + 80000;
      final currentKeyTombstoneMs = nowMs + 110000;
      final targetNewKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.smoke,
        name: '旧烟名',
        impactXRatio: 0.45,
        impactYRatio: 0.45,
      );
      final oldNameKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.smoke,
        name: '临时烟名',
        impactXRatio: 0.45,
        impactYRatio: 0.45,
      );
      final unrelatedKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.flash,
        name: '保留闪',
        impactXRatio: 0.70,
        impactYRatio: 0.70,
      );
      await tester.runAsync(() async {
        await LanSyncLocalStore().upsertEntityTombstones([
          buildImpactGroupTombstoneEntry(
            mapName: 'Mirage',
            layerName: 'Default',
            type: GrenadeType.smoke,
            name: '旧烟名',
            impactXRatio: 0.45,
            impactYRatio: 0.45,
            deletedAtMs: targetOldTombstoneMs,
          ),
          buildImpactGroupTombstoneEntry(
            mapName: 'Mirage',
            layerName: 'Default',
            type: GrenadeType.smoke,
            name: '临时烟名',
            impactXRatio: 0.45,
            impactYRatio: 0.45,
            deletedAtMs: currentKeyTombstoneMs,
          ),
          buildImpactGroupTombstoneEntry(
            mapName: 'Mirage',
            layerName: 'Default',
            type: GrenadeType.flash,
            name: '保留闪',
            impactXRatio: 0.70,
            impactYRatio: 0.70,
            deletedAtMs: nowMs + 50000,
          ),
        ]);
      });

      var renameSuccessCalls = 0;
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showRenameImpactPointDialog(
                    context: ctx,
                    isar: isar,
                    group: group,
                    onSuccess: () => renameSuccessCalls++,
                  ),
                  child: const Text('打开重命名'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开重命名'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '旧烟名');
        await tester.tap(find.text('保存'));
        await _pumpUntil(tester, () => renameSuccessCalls == 1);

        final saved = isar.impactGroups.getSync(group.id)!;
        expect(saved.name, '旧烟名');
        expect(
          saved.updatedAt.millisecondsSinceEpoch,
          greaterThan(currentKeyTombstoneMs),
        );
        final tombstones = await tester.runAsync(
          () => LanSyncLocalStore().loadEntityTombstones(
            entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
          ),
        );
        final byKey = {
          for (final entry in tombstones!.values) entry.entityKey: entry,
        };
        expect(byKey.containsKey(targetNewKey), isFalse);
        expect(byKey.containsKey(unrelatedKey), isTrue);
        expect(byKey[oldNameKey]?.deletedAt,
            saved.updatedAt.millisecondsSinceEpoch);

        // 验证墓碑存储写入失败时不阻断重命名提交
        prefsStore.throwOnSetValue = true;
        await tester.tap(find.text('打开重命名'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '最终烟名');
        await tester.tap(find.text('保存'));
        await _pumpUntil(tester, () => renameSuccessCalls == 2);
        expect(isar.impactGroups.getSync(group.id)!.name, '最终烟名');
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });

    testWidgets('R59-03 移动爆点恢复至曾删除坐标时同步与异步路径均补推 updatedAt 并清理目标旧墓碑',
        timeout: const Timeout(Duration(seconds: 60)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevSettings = globalSettingsService;
      globalSettingsService = _DragMoveSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);

      final basePrefsStore = SharedPreferencesStorePlatform.instance;
      final prefsStore = _ThrowingSetPrefsStore({});
      SharedPreferencesStorePlatform.instance = prefsStore;
      addTearDown(
          () => SharedPreferencesStorePlatform.instance = basePrefsStore);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup group;
      late Grenade gSmoke;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r59_move_group_');
        realIsar = await _openTestIsar(tempDir, 'r59_move_group');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          group = ImpactGroup(
            name: 'A包移动烟',
            type: GrenadeType.smoke,
            impactXRatio: 0.30,
            impactYRatio: 0.30,
            layerId: layer.id,
          );
          realIsar.impactGroups.putSync(group);
          gSmoke = Grenade(
            title: 'R59移动烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.15,
            yRatio: 0.25,
          )
            ..impactXRatio = 0.30
            ..impactYRatio = 0.30
            ..impactGroupId = group.id;
          realIsar.grenades.putSync(gSmoke);
          gSmoke.layer.value = layer;
          gSmoke.layer.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      final unrelatedKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.flash,
        name: '无关组',
        impactXRatio: 0.85,
        impactYRatio: 0.85,
      );
      final futureBaseMs = DateTime.now().millisecondsSinceEpoch + 120000;
      await tester.runAsync(() async {
        await LanSyncLocalStore().upsertEntityTombstones([
          buildImpactGroupTombstoneEntry(
            mapName: 'Mirage',
            layerName: 'Default',
            type: GrenadeType.flash,
            name: '无关组',
            impactXRatio: 0.85,
            impactYRatio: 0.85,
            deletedAtMs: futureBaseMs,
          ),
        ]);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _dismissShortSnackBar(tester);
        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _dismissShortSnackBar(tester);

        // 1) 同步拖拽路径：先拖到目标处获取真实落库坐标，再拖回原点使目标处留下墓碑并升级为未来时间戳，最后拖回目标处验证补推与清理
        final dragOut =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.30, 0.30));
        await tester.pump(const Duration(milliseconds: 650));
        await dragOut.moveTo(_ratioToMapGlobal(tester, 0.65, 0.35));
        await tester.pump();
        await dragOut.up();
        await _pumpUntil(
          tester,
          () =>
              (realIsar.impactGroups.getSync(group.id)?.impactXRatio ?? 0) >
              0.55,
        );
        await _dismissShortSnackBar(tester);

        final syncTargetGroup = realIsar.impactGroups.getSync(group.id)!;
        final syncTargetX = syncTargetGroup.impactXRatio;
        final syncTargetY = syncTargetGroup.impactYRatio;
        final syncTargetKey = buildImpactGroupTombstoneKey(
          mapName: 'Mirage',
          layerName: 'Default',
          type: GrenadeType.smoke,
          name: 'A包移动烟',
          impactXRatio: syncTargetX,
          impactYRatio: syncTargetY,
        );

        final dragBack = await tester.startGesture(
          _ratioToMapGlobal(tester, syncTargetX, syncTargetY),
        );
        await tester.pump(const Duration(milliseconds: 650));
        await dragBack.moveTo(_ratioToMapGlobal(tester, 0.30, 0.30));
        await tester.pump();
        await dragBack.up();
        await _pumpUntil(
          tester,
          () =>
              (realIsar.impactGroups.getSync(group.id)?.impactXRatio ?? 1) <
              0.40,
        );
        await _dismissShortSnackBar(tester);

        final backGroup = realIsar.impactGroups.getSync(group.id)!;
        final backX = backGroup.impactXRatio;
        final backY = backGroup.impactYRatio;
        final backKey = buildImpactGroupTombstoneKey(
          mapName: 'Mirage',
          layerName: 'Default',
          type: GrenadeType.smoke,
          name: 'A包移动烟',
          impactXRatio: backX,
          impactYRatio: backY,
        );

        final syncFutureTombstoneMs = futureBaseMs + 20000;
        await tester.runAsync(() async {
          await LanSyncLocalStore().upsertEntityTombstones([
            buildImpactGroupTombstoneEntry(
              mapName: 'Mirage',
              layerName: 'Default',
              type: GrenadeType.smoke,
              name: 'A包移动烟',
              impactXRatio: syncTargetX,
              impactYRatio: syncTargetY,
              deletedAtMs: syncFutureTombstoneMs,
            ),
          ]);
        });

        final dragRevive =
            await tester.startGesture(_ratioToMapGlobal(tester, backX, backY));
        await tester.pump(const Duration(milliseconds: 650));
        await dragRevive.moveTo(
          _ratioToMapGlobal(tester, syncTargetX, syncTargetY),
        );
        await tester.pump();
        await dragRevive.up();
        await _pumpUntil(
          tester,
          () =>
              (realIsar.impactGroups
                      .getSync(group.id)
                      ?.updatedAt
                      .millisecondsSinceEpoch ??
                  0) >
              syncFutureTombstoneMs,
        );

        Map<String, LanSyncEntityTombstoneEntry> syncTombstones = const {};
        await _pumpUntil(tester, () => true);
        await tester.runAsync(() async {
          for (var i = 0; i < 20; i++) {
            syncTombstones = await LanSyncLocalStore().loadEntityTombstones(
              entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
            );
            final hasSyncTarget =
                syncTombstones.values.any((e) => e.entityKey == syncTargetKey);
            final hasBackOld =
                syncTombstones.values.any((e) => e.entityKey == backKey);
            if (!hasSyncTarget && hasBackOld) break;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
        expect(
          syncTombstones.values.any((e) => e.entityKey == syncTargetKey),
          isFalse,
        );
        expect(
          syncTombstones.values.any((e) => e.entityKey == backKey),
          isTrue,
        );
        expect(
          syncTombstones.values.any((e) => e.entityKey == unrelatedKey),
          isTrue,
        );
        await _dismissShortSnackBar(tester);

        // 2) 异步点击移动路径：从当前坐标通过工具栏“移动爆点”移至新目标，再升墓碑后移回验证异步补推与清理，以及 Prefs 失败不阻断
        await _tapMapAndOpenPanel(
          tester,
          syncTargetX,
          syncTargetY,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.55, 0.65);
        await _pumpUntil(
          tester,
          () => find.text('✓ 爆点已移动').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        final asyncMidGroup = realIsar.impactGroups.getSync(group.id)!;
        final asyncMidX = asyncMidGroup.impactXRatio;
        final asyncMidY = asyncMidGroup.impactYRatio;
        final asyncMidKey = buildImpactGroupTombstoneKey(
          mapName: 'Mirage',
          layerName: 'Default',
          type: GrenadeType.smoke,
          name: 'A包移动烟',
          impactXRatio: asyncMidX,
          impactYRatio: asyncMidY,
        );

        await _tapMapAndOpenPanel(
          tester,
          asyncMidX,
          asyncMidY,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.30, 0.30);
        await _pumpUntil(
          tester,
          () => find.text('✓ 爆点已移动').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        final asyncOriginGroup = realIsar.impactGroups.getSync(group.id)!;
        final asyncOriginX = asyncOriginGroup.impactXRatio;
        final asyncOriginY = asyncOriginGroup.impactYRatio;
        final asyncFutureMs = syncFutureTombstoneMs + 50000;
        await tester.runAsync(() async {
          await LanSyncLocalStore().upsertEntityTombstones([
            buildImpactGroupTombstoneEntry(
              mapName: 'Mirage',
              layerName: 'Default',
              type: GrenadeType.smoke,
              name: 'A包移动烟',
              impactXRatio: asyncMidX,
              impactYRatio: asyncMidY,
              deletedAtMs: asyncFutureMs,
            ),
          ]);
        });

        await _tapMapAndOpenPanel(
          tester,
          asyncOriginX,
          asyncOriginY,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.55, 0.65);
        await _pumpUntil(
          tester,
          () => find.text('✓ 爆点已移动').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        final revivedAsyncGroup = realIsar.impactGroups.getSync(group.id)!;
        expect(
          revivedAsyncGroup.updatedAt.millisecondsSinceEpoch,
          greaterThan(asyncFutureMs),
        );
        final afterAsyncTombstones = await tester.runAsync(
          () => LanSyncLocalStore().loadEntityTombstones(
            entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
          ),
        );
        expect(
          afterAsyncTombstones!.values.any((e) => e.entityKey == asyncMidKey),
          isFalse,
        );

        // Prefs 写入异常时仍正常完成移动并提示成功，不阻断操作
        prefsStore.throwOnSetValue = true;
        await _tapMapAndOpenPanel(
          tester,
          revivedAsyncGroup.impactXRatio,
          revivedAsyncGroup.impactYRatio,
          () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('移动爆点'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
        );
        await _tapMapAtRatio(tester, 0.30, 0.30);
        await _pumpUntil(
          tester,
          () => find.text('✓ 爆点已移动').evaluate().isNotEmpty,
        );
        expect(find.textContaining('保存失败:'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R60 地图标签筛选芯片与出生点侧边栏高倍缩放回归测试', () {
    testWidgets('R60-01 showTagFilterSheet 标签筛选芯片在超长标签与高倍缩放下零溢出且短标签不变',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Tag shortTag;
      late Tag longTag;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r60_tag_chip_');
        realIsar = await _openTestIsar(tempDir, 'r60_tag_chip');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        shortTag = Tag(
          name: '烟雾',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.purpose,
          mapId: 0,
          tagUuid: 'r60_short_tag',
        );
        longTag = Tag(
          name: '超长战术标签_A点默认一线爆弹配合进点投掷物集合_ABCDEFGHIJKLMN',
          colorValue: 0xFFFF9800,
          dimension: TagDimension.purpose,
          mapId: 0,
          tagUuid: 'r60_long_tag',
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          shortTag.mapId = map.id;
          longTag.mapId = map.id;
          realIsar.tags.putAllSync([shortTag, longTag]);
        });
      });

      addTearDown(tester.view.reset);

      try {
        for (final scale in const [1.0, 2.2]) {
          tester.view.physicalSize = const Size(320, 480);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [isarProvider.overrideWithValue(realIsar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: TextScaler.linear(scale),
                  ),
                  child: child!,
                ),
                home: Consumer(
                  builder: (ctx, ref, _) => Scaffold(
                    body: ElevatedButton(
                      onPressed: () => showTagFilterSheet(
                        hostContext: ctx,
                        ref: ref,
                        gameMap: map,
                        layerId: layer.id,
                      ),
                      child: const Text('打开R60筛选'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          final container = ProviderScope.containerOf(
            tester.element(find.text('打开R60筛选')),
          );
          container.read(selectedTagIdsProvider.notifier).state = {longTag.id};

          await tester.tap(find.text('打开R60筛选'));
          await _pumpUntil(
            tester,
            () => find.text('烟雾').evaluate().isNotEmpty,
          );
          await tester.pumpAndSettle();

          final shortTextFinder = find.text('烟雾');
          final longTextFinder = find.text(longTag.name);
          expect(shortTextFinder, findsOneWidget);
          expect(longTextFinder, findsOneWidget);
          expect(
            find.ancestor(
              of: longTextFinder,
              matching: find.byType(Flexible),
            ),
            findsWidgets,
          );
          final longTextWidget = tester.widget<Text>(longTextFinder);
          expect(longTextWidget.maxLines, 1);
          expect(longTextWidget.overflow, TextOverflow.ellipsis);
          expect(tester.takeException(), isNull);

          await tester.ensureVisible(find.text('确定'));
          await tester.tap(find.text('确定'));
          await tester.pumpAndSettle();
        }
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'R60-02 MobileSpawnPointSidebar 固定76px宽度在高倍缩放下标题与休闲按钮零溢出且保留原文本断言',
        (tester) async {
      final mirageSpawns = spawnPointData['mirage']!;
      addTearDown(tester.view.reset);

      for (final scale in const [1.0, 2.2, 3.0]) {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            child: MaterialApp(
              theme: AppTheme.dark(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: TextScaler.linear(scale),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topRight,
                  child: SizedBox(
                    height: 360,
                    child: MobileSpawnPointSidebar(
                      config: mirageSpawns,
                      layerId: 1,
                      isEditMode: true,
                      showCasual: true,
                      isExpanded: true,
                      onExpandedChanged: (_) {},
                      onSelectSpawn: (_, __, ___) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(tester.takeException(), isNull);
        final titleFinder = find.text('出生点');
        final casualFinder = find.text('休闲');
        expect(titleFinder, findsOneWidget);
        expect(casualFinder, findsOneWidget);
        expect(
          find.ancestor(of: titleFinder, matching: find.byType(FittedBox)),
          findsOneWidget,
        );
        expect(
          find.ancestor(of: casualFinder, matching: find.byType(FittedBox)),
          findsOneWidget,
        );
        final sidebarWidthBox = tester.widgetList<SizedBox>(
          find.descendant(
            of: find.byType(MobileSpawnPointSidebar),
            matching: find.byWidgetPredicate(
              (w) => w is SizedBox && w.width == 76,
            ),
          ),
        );
        expect(sidebarWidthBox, hasLength(1));
      }
    });

    testWidgets(
        'R63-01 MapAllGrenadesPanel 在 320x640 @ 3.0x 折叠态、展开态与动画过程零溢出且保留 1.0x 契约',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late MapLayer layer;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r63_panel_scale_');
        realIsar = await _openTestIsar(tempDir, 'r63_panel_scale');
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '高倍缩放测试烟雾弹',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        )
          ..impactXRatio = 0.6
          ..impactYRatio = 0.6;
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
        });
      });

      addTearDown(tester.view.reset);

      try {
        for (final scale in const [1.0, 3.0]) {
          tester.view.physicalSize = const Size(320, 640);
          tester.view.devicePixelRatio = 1.0;

          final panelHeight =
              ValueNotifier<double>(MapAllGrenadesPanel.collapsedHeight);
          final searchCtrl = TextEditingController();

          await tester.pumpWidget(
            MaterialApp(
              key: UniqueKey(),
              theme: AppTheme.dark(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: TextScaler.linear(scale),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: MapAllGrenadesPanel(
                    isar: realIsar,
                    entries: [(grenade: grenade, layer: layer)],
                    isEditMode: true,
                    currentLayerId: layer.id,
                    isImpactMode: false,
                    useLegacyMarkers: false,
                    panelHeightNotifier: panelHeight,
                    searchController: searchCtrl,
                    searchQuery: '',
                    onSearchQueryChanged: (_) {},
                    onToggleCollapsed: () {
                      panelHeight.value = panelHeight.value <
                              MapAllGrenadesPanel.minExpandedHeight
                          ? MapAllGrenadesPanel.defaultHeight
                          : MapAllGrenadesPanel.collapsedHeight;
                    },
                    onResize: (_, __) {},
                    onSnapHeight: (_) {},
                    onTapGrenade: (_, __) {},
                    onDeleteGrenade: (_) async {},
                    onTapImpactCluster: (_, __) {},
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
          expect(find.byType(TextField), findsNothing);
          if (scale == 1.0) {
            expect(
              tester.getSize(find.byType(MapAllGrenadesPanel)).height,
              closeTo(MapAllGrenadesPanel.collapsedHeight, 0.5),
            );
          }

          await tester.tap(find.byTooltip('展开列表'));
          for (var i = 0; i < 15; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            expect(tester.takeException(), isNull);
          }
          expect(find.byType(TextField), findsOneWidget);
          final editHintFinder = find.text('点击编辑，右侧可删');
          expect(editHintFinder, findsOneWidget);
          expect(
            find.ancestor(
              of: editHintFinder,
              matching: find.byType(Flexible),
            ),
            findsWidgets,
          );
          final editHintText = tester.widget<Text>(editHintFinder);
          expect(editHintText.maxLines, 1);
          expect(editHintText.overflow, TextOverflow.ellipsis);
          if (scale == 1.0) {
            expect(
              tester.getSize(find.byType(MapAllGrenadesPanel)).height,
              closeTo(MapAllGrenadesPanel.defaultHeight, 0.5),
            );
          }

          await tester.tap(find.byTooltip('折叠列表'));
          for (var i = 0; i < 15; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            expect(tester.takeException(), isNull);
          }
          expect(find.byType(TextField), findsNothing);
          panelHeight.dispose();
          searchCtrl.dispose();
        }
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'R63-02 MapClusterListPanelContent 在 320x640 @ 3.0x 爆点子视图多选删除态零溢出且保留回调',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late MapLayer layer;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r63_cluster_scale_');
        realIsar = await _openTestIsar(tempDir, 'r63_cluster_scale');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        realIsar.writeTxnSync(() {
          realIsar.mapLayers.putSync(layer);
        });
      });

      final g1 = _makeGrenade(
        id: 101,
        xRatio: 0.2,
        yRatio: 0.2,
        impactXRatio: 0.5,
        impactYRatio: 0.5,
      )..title = '爆点烟1';
      final g2 = _makeGrenade(
        id: 102,
        xRatio: 0.3,
        yRatio: 0.3,
        impactXRatio: 0.5,
        impactYRatio: 0.5,
      )..title = '爆点烟2';
      final cluster = GrenadeCluster(
        xRatio: 0.5,
        yRatio: 0.5,
        grenades: [g1, g2],
      );
      List<Grenade> deletedBatch = const [];

      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(3.0),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: MapClusterListPanelContent(
                    grenades: [g1, g2],
                    cluster: cluster,
                    layerId: layer.id,
                    isEditMode: true,
                    isImpactMode: true,
                    useLegacyMarkers: false,
                    selectedImpactTypeFilter: GrenadeType.smoke,
                    selectedImpactGroupId: null,
                    onClosePanel: () {},
                    onSelectImpactFilter: (_, __) {},
                    onStartMoveCluster: () {},
                    onStartMoveImpactCluster: () {},
                    onCreateGrenadeAtCluster: () {},
                    onTapGrenade: (_) {},
                    onStartMoveSingleGrenade: (_) {},
                    onStartMoveSingleGrenadeImpact: (_) {},
                    onClearWallbangLine: (_, __) async {},
                    onOpenImpactAreaDrawing: (_) async {},
                    onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                    onDeleteGrenadesInBatch: (items) async {
                      deletedBatch = items;
                    },
                    onParentRefresh: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byIcon(Icons.arrow_back), findsOneWidget);

        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('删除(0)'), findsOneWidget);
        expect(
          find.ancestor(
            of: find.text('删除(0)'),
            matching: find.byType(TextButton),
          ),
          findsOneWidget,
        );
        expect(
          find.ancestor(
            of: find.text('删除(0)'),
            matching: find.byType(FittedBox),
          ),
          findsOneWidget,
        );

        await tester.tap(find.byType(Checkbox).first);
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('删除(1)'), findsOneWidget);

        await tester.tap(find.text('删除(1)'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('批量删除'), findsOneWidget);

        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('删除'),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(deletedBatch.map((g) => g.id).toList(), equals([101]));
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'R63-03 GrenadeSelectDeleteScreen 批量删除进度弹窗在 320x640 @ 3.0x 下零溢出',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar isar;
      late File mediaFile;
      final holdCompleter = Completer<void>();
      final holdToken = Object();
      addTearDown(() {
        MediaHandleService.unregister(holdToken);
        if (!holdCompleter.isCompleted) holdCompleter.complete();
      });

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r63_sel_del_scale_');
        isar = await _openTestIsar(tempDir, 'r63_sel_del_scale');
        mediaFile = File(p.join(tempDir.path, 'hold_media.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        MediaHandleService.register(
          holdToken,
          mediaFile.path,
          () => holdCompleter.future,
        );

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          title: '高倍删除测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        final step = GrenadeStep(description: '步骤', stepIndex: 0);
        final media = StepMedia(
          localPath: mediaFile.path,
          type: MediaType.video,
          sortOrder: 0,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(g1);
          isar.grenadeSteps.putSync(step);
          isar.stepMedias.putSync(media);
          step.medias.add(media);
          step.medias.saveSync();
          g1.steps.add(step);
          g1.steps.saveSync();
          g1.layer.value = layer;
          g1.layer.saveSync();
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(3.0),
                ),
                child: child!,
              ),
              home: const GrenadeSelectDeleteScreen(),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.text('Mirage').evaluate().isNotEmpty,
        );
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('Mirage').last);
        await _pumpUntil(
          tester,
          () => find.text('高倍删除测试烟').evaluate().isNotEmpty,
        );

        await tester.tap(find.text('高倍删除测试烟'));
        await tester.pump();
        await tester.ensureVisible(find.text('删除选中 (1)'));
        await tester.tap(find.text('删除选中 (1)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('确认删除'), findsOneWidget);

        await tester.ensureVisible(find.text('删除'));
        await tester.tap(find.text('删除'));
        await tester.pump();
        expect(tester.takeException(), isNull);
        final progressTextFinder = find.text('正在删除...');
        expect(progressTextFinder, findsOneWidget);
        expect(
          find.descendant(
            of: find.ancestor(
              of: progressTextFinder,
              matching: find.byType(Row),
            ),
            matching: find.byType(Flexible),
          ),
          findsOneWidget,
        );
        final dialog = tester.widget<AlertDialog>(
          find.ancestor(
            of: progressTextFinder,
            matching: find.byType(AlertDialog),
          ),
        );
        expect(dialog.scrollable, isTrue);

        holdCompleter.complete();
        await _pumpUntil(
          tester,
          () => find.text('正在删除...').evaluate().isEmpty,
        );
        await _pumpUntil(
          tester,
          () => find.text('已删除 1 个道具').evaluate().isNotEmpty,
        );
        expect(tester.takeException(), isNull);
        expect(isar.grenades.countSync(), 0);
      } finally {
        MediaHandleService.unregister(holdToken);
        if (!holdCompleter.isCompleted) holdCompleter.complete();
        await _closeTestIsarSafely(tester, isar, tempDir);
      }
    });
  });

  group('R65 高倍字号固定高度裁剪与出生点号牌缩放回归测试', () {
    testWidgets(
        'R65-01 MapFavoritesBar 在 1.0x 保持 42px 契约并在 320x640 @ 3.0x 空态与标签芯片下零溢出不裁剪',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade grenade;
      late FavoriteFolderService folderService;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('r65_fav_bar_');
        realIsar = await _openTestIsar(tempDir, 'r65_fav_bar');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '收藏测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
        });
        folderService = FavoriteFolderService(realIsar);
      });

      addTearDown(tester.view.reset);

      Future<void> pumpFavBar(double scale) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: TextScaler.linear(scale),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: Stack(
                  children: [
                    Positioned(
                      left: 12,
                      right: 112,
                      bottom: 16,
                      child: Align(
                        alignment: Alignment.bottomLeft,
                        child: MapFavoritesBar(
                          gameMap: map,
                          folderService: folderService,
                          onGrenadeTap: (_) {},
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      try {
        // 空态验证：1.0x 保持 42px 高度，3.0x 抬升高度且零溢出不裁剪
        await pumpFavBar(1.0);
        expect(tester.takeException(), isNull);
        expect(find.text('收藏夹'), findsOneWidget);
        expect(tester.getSize(find.byType(MapFavoritesBar)).height, 42.0);

        await pumpFavBar(3.0);
        expect(tester.takeException(), isNull);
        final emptyLabelFinder = find.text('收藏夹');
        expect(emptyLabelFinder, findsOneWidget);
        expect(
          find.ancestor(
            of: emptyLabelFinder,
            matching: find.byType(FittedBox),
          ),
          findsOneWidget,
        );
        final emptyBarSize = tester.getSize(find.byType(MapFavoritesBar));
        expect(emptyBarSize.height, greaterThan(42.0));
        expect(emptyBarSize.height, lessThanOrEqualTo(640 * 0.25));
        expect(emptyBarSize.height, greaterThanOrEqualTo(12.0 * 3.0 + 16.0));

        // 有标签芯片态：添加收藏夹与道具并验证 1.0x 与 3.0x 渲染
        await tester.runAsync(() async {
          final folder = await folderService.createFolder(map.id, '战术夹');
          await folderService.setFavorite(
            grenade.id,
            favorite: true,
            folderId: folder.id,
          );
        });

        await pumpFavBar(1.0);
        await _pumpUntil(
          tester,
          () => find.text('战术夹 (1)').evaluate().isNotEmpty,
        );
        expect(tester.takeException(), isNull);
        expect(tester.getSize(find.byType(MapFavoritesBar)).height, 42.0);

        await pumpFavBar(3.0);
        await _pumpUntil(
          tester,
          () => find.text('战术夹 (1)').evaluate().isNotEmpty,
        );
        expect(tester.takeException(), isNull);
        final chipFinder = find.text('战术夹 (1)');
        final chipText = tester.widget<Text>(chipFinder);
        expect(chipText.maxLines, 1);
        expect(chipText.softWrap, isFalse);
        expect(
          find.ancestor(of: chipFinder, matching: find.byType(FittedBox)),
          findsOneWidget,
        );
        final chipBarSize = tester.getSize(find.byType(MapFavoritesBar));
        expect(chipBarSize.height, greaterThan(42.0));
        expect(chipBarSize.height, lessThanOrEqualTo(640 * 0.25));
        final chipBoxSize = tester.getSize(
          find.ancestor(of: chipFinder, matching: find.byType(Container)).first,
        );
        expect(chipBoxSize.height, greaterThanOrEqualTo(12.0 * 3.0 + 8.0));
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'R65-02 DesktopSpawnPointCard 与 MobileSpawnPointSidebar 出生点号牌在 1.0x 与 3.0x 下保持固定宽高且 FittedBox 等比缩容零裁剪',
        (tester) async {
      final mirageSpawns = spawnPointData['mirage']!;
      addTearDown(tester.view.reset);

      for (final scale in const [1.0, 3.0]) {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            child: MaterialApp(
              theme: AppTheme.dark(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: TextScaler.linear(scale),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topRight,
                  child: SizedBox(
                    height: 520,
                    child: MobileSpawnPointSidebar(
                      config: mirageSpawns,
                      layerId: 1,
                      isEditMode: false,
                      showCasual: true,
                      isExpanded: true,
                      onExpandedChanged: (_) {},
                      onSelectSpawn: (_, __, ___) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        for (final pair in const [
          (label: '10', width: 34.0),
          (label: 'C10', width: 40.0),
        ]) {
          final labelFinder = find.text(pair.label);
          expect(labelFinder, findsWidgets);
          final textWidget = tester.widget<Text>(labelFinder.first);
          expect(textWidget.maxLines, 1);
          expect(textWidget.softWrap, isFalse);
          expect(
            find.ancestor(
              of: labelFinder.first,
              matching: find.byType(FittedBox),
            ),
            findsOneWidget,
          );
          final cellContainer = tester.getSize(
            find
                .ancestor(
                  of: labelFinder.first,
                  matching: find.byType(DecoratedBox),
                )
                .first,
          );
          expect(cellContainer.width, pair.width);
          expect(cellContainer.height, 24.0);
        }

        for (final tabCheck in const [
          (tab: 'CT', labels: ['5', 'C10']),
          (tab: 'T', labels: ['10', 'C11']),
        ]) {
          tester.view.physicalSize = const Size(1200, 800);
          tester.view.devicePixelRatio = 1.0;
          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              child: MaterialApp(
                theme: AppTheme.dark(),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: TextScaler.linear(scale),
                  ),
                  child: child!,
                ),
                home: Scaffold(
                  body: Align(
                    alignment: Alignment.topRight,
                    child: DesktopSpawnPointCard(
                      config: mirageSpawns,
                      layerId: 1,
                      showCasual: true,
                      maxHeight: 600,
                      isExpanded: true,
                      selectedTab: tabCheck.tab,
                      hoveredSpawnKey: ValueNotifier<String?>(null),
                      onExpandedChanged: (_) {},
                      onTabChanged: (_) {},
                      onSelectSpawn: (_, __, ___) {},
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);

          for (final label in tabCheck.labels) {
            final labelFinder = find.text(label);
            expect(labelFinder, findsOneWidget);
            final textWidget = tester.widget<Text>(labelFinder);
            expect(textWidget.maxLines, 1);
            expect(textWidget.softWrap, isFalse);
            expect(
              find.ancestor(of: labelFinder, matching: find.byType(FittedBox)),
              findsOneWidget,
            );
            final cellSize = tester.getSize(
              find
                  .ancestor(of: labelFinder, matching: find.byType(Container))
                  .first,
            );
            expect(cellSize.height, 24.0);
          }
        }
      }
    });

    testWidgets(
        'R65-03 MapAppBarTitle 与 MapScreen 移动端 AppBar 在 320x640 @ 3.0x 下零溢出不裁剪且保持 1.0x 原契约',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;

      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        tempDir = await Directory.systemTemp.createTemp('r65_map_appbar_');
        realIsar = await _openTestIsar(tempDir, 'r65_map_appbar');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: 'A1烟雾',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      addTearDown(tester.view.reset);

      try {
        for (final scale in const [1.0, 3.0]) {
          tester.view.physicalSize = const Size(320, 640);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [isarProvider.overrideWithValue(realIsar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: TextScaler.linear(scale),
                  ),
                  child: child!,
                ),
                home: MapScreen(gameMap: map),
              ),
            ),
          );
          await _waitForMapReady(tester, isar: realIsar);
          expect(tester.takeException(), isNull);

          final appBarFinder = find.byType(AppBar);
          final appBarRect = tester.getRect(appBarFinder);
          final titleCapsuleFinder = find.descendant(
            of: find.byType(MapAppBarTitle),
            matching: find.byWidgetPredicate(
              (w) => w is Container && w.decoration is BoxDecoration,
            ),
          );
          final titleCapsuleRect = tester.getRect(titleCapsuleFinder);

          final modeBadgeFinder = find.ancestor(
            of: find.text('浏览'),
            matching: find.byType(AnimatedContainer),
          );
          final modeBadgeRect = tester.getRect(modeBadgeFinder);

          if (scale == 1.0) {
            expect(appBarRect.height, closeTo(55.0, 0.5));
            expect(titleCapsuleRect.height, 36.0);
            expect(modeBadgeRect.height, 34.0);
          } else {
            expect(appBarRect.height, greaterThan(55.0));
            expect(titleCapsuleRect.height, greaterThan(36.0));
            // AppBar 会将 title 子树的 textScaler 限制到 1.34，核实胶囊按有效倍率充分抬升且不溢出
            final effectiveTitleScale = MediaQuery.textScalerOf(
              tester.element(titleCapsuleFinder),
            ).scale(1.0);
            expect(
              titleCapsuleRect.height,
              greaterThanOrEqualTo(13.5 * effectiveTitleScale * 1.5),
            );
            expect(
                titleCapsuleRect.bottom, lessThanOrEqualTo(appBarRect.bottom));
            expect(modeBadgeRect.height, greaterThan(34.0));
            expect(modeBadgeRect.height,
                greaterThanOrEqualTo(12.0 * scale + 12.0));
            expect(modeBadgeRect.bottom, lessThanOrEqualTo(appBarRect.bottom));

            final fieldFinder = find.descendant(
              of: find.byType(MapAppBarTitle),
              matching: find.byType(TextField),
            );
            expect(fieldFinder, findsOneWidget);
            expect(
              tester.getSize(fieldFinder).height,
              lessThanOrEqualTo(titleCapsuleRect.height),
            );
            await tester.tap(fieldFinder);
            await tester.enterText(fieldFinder, '烟雾');
            await tester.pump();
            expect(tester.takeException(), isNull);
            expect(
                tester.widget<TextField>(fieldFinder).controller?.text, '烟雾');

            await tester.tap(find.text('浏览'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 220));
            expect(tester.takeException(), isNull);
            expect(find.text('编辑'), findsOneWidget);
            await _dismissShortSnackBar(tester);
          }
        }

        // 独立验证不受 AppBar clamp 的完整 3.0x 下 MapAppBarTitle 高度自适应抬升且零溢出
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(3.0),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topCenter,
                  child: SizedBox(
                    height: 86,
                    child: MapAppBarTitle(
                      gameMap: map,
                      isMobile: true,
                      allMapGrenades: const [],
                      isar: realIsar,
                      onSearchResultSelected: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        final standaloneCapsuleFinder = find.descendant(
          of: find.byType(MapAppBarTitle),
          matching: find.byWidgetPredicate(
            (w) => w is Container && w.decoration is BoxDecoration,
          ),
        );
        final standaloneHeight = tester.getSize(standaloneCapsuleFinder).height;
        expect(standaloneHeight, greaterThanOrEqualTo(13.5 * 3.0 * 1.5));
        expect(standaloneHeight, lessThanOrEqualTo(86.0));
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('R66 DesktopSpawnPointCard 受限视口及高倍字号溢出回归测试', () {
    testWidgets(
        'R66-01 DesktopSpawnPointCard 折叠态在 70.0 受限高度及 1.0x/3.0x 字号下零溢出且可点击展开',
        (tester) async {
      final mirageSpawns = spawnPointData['mirage']!;
      addTearDown(tester.view.reset);

      for (final scale in const [1.0, 3.0]) {
        for (final maxHeight in const [70.0, 77.0, 340.0]) {
          tester.view.physicalSize = const Size(900, 600);
          tester.view.devicePixelRatio = 1.0;
          var expandedCallbackValue = false;
          final hovered = ValueNotifier<String?>(null);

          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              child: MaterialApp(
                theme: AppTheme.dark(),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: TextScaler.linear(scale),
                  ),
                  child: child!,
                ),
                home: Scaffold(
                  body: Align(
                    alignment: Alignment.topRight,
                    child: DesktopSpawnPointCard(
                      config: mirageSpawns,
                      layerId: 1,
                      showCasual: true,
                      maxHeight: maxHeight,
                      isExpanded: false,
                      selectedTab: 'CT',
                      hoveredSpawnKey: hovered,
                      onExpandedChanged: (v) => expandedCallbackValue = v,
                      onTabChanged: (_) {},
                      onSelectSpawn: (_, __, ___) {},
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);

          final cardFinder = find.byType(DesktopSpawnPointCard);
          final cardSize = tester.getSize(cardFinder);
          expect(cardSize.height, lessThanOrEqualTo(maxHeight + 0.01));
          if (scale == 1.0 && maxHeight == 340.0) {
            expect(cardSize.height, closeTo(79.0, 1.5));
          }

          await tester.tap(cardFinder);
          await tester.pump();
          expect(expandedCallbackValue, isTrue);
          expect(tester.takeException(), isNull);
          hovered.dispose();
        }
      }
    });

    testWidgets(
        'R66-02 DesktopSpawnPointCard 展开态 85.0 @ 3.0x 与 MapScreen 800x600 双层开面板 @ 3.0x 零溢出',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      final mirageSpawns = spawnPointData['mirage']!;
      addTearDown(tester.view.reset);

      // 1) 独立组件校验：展开态 maxHeight=85.0 @ 3.0x 与 340.0 @ 1.0x 均零溢出且交互正常
      for (final scenario in const [
        (scale: 3.0, maxHeight: 85.0),
        (scale: 3.0, maxHeight: 97.0),
        (scale: 1.0, maxHeight: 340.0),
      ]) {
        tester.view.physicalSize = const Size(900, 600);
        tester.view.devicePixelRatio = 1.0;
        var selectedTab = 'CT';
        var expanded = true;
        final hovered = ValueNotifier<String?>(null);

        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            child: MaterialApp(
              theme: AppTheme.dark(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: TextScaler.linear(scenario.scale),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topRight,
                  child: StatefulBuilder(
                    builder: (context, setState) => DesktopSpawnPointCard(
                      config: mirageSpawns,
                      layerId: 1,
                      showCasual: true,
                      maxHeight: scenario.maxHeight,
                      isExpanded: expanded,
                      selectedTab: selectedTab,
                      hoveredSpawnKey: hovered,
                      onExpandedChanged: (v) => setState(() => expanded = v),
                      onTabChanged: (t) => setState(() => selectedTab = t),
                      onSelectSpawn: (_, __, ___) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        final cardSize = tester.getSize(find.byType(DesktopSpawnPointCard));
        expect(cardSize.height, lessThanOrEqualTo(scenario.maxHeight + 0.01));

        await tester.ensureVisible(find.text('T'));
        await tester.pump();
        await tester.tap(find.text('T'));
        await tester.pump();
        expect(selectedTab, 'T');
        expect(tester.takeException(), isNull);

        await tester.tap(find.byIcon(Icons.chevron_right_rounded));
        await tester.pump();
        expect(expanded, isFalse);
        expect(tester.takeException(), isNull);
        hovered.dispose();
      }

      // 2) MapScreen 800x600 最小桌面窗口双层开启 MapAllGrenadesPanel 与 900x400 @ 3.0x 场景零溢出
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      final prevSettings = globalSettingsService;
      addTearDown(() => globalSettingsService = prevSettings);

      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        tempDir = await Directory.systemTemp.createTemp('r66_02_map_');
        realIsar = await _openTestIsar(tempDir, 'r66_02_map');
        map = GameMap(name: 'Nuke', backgroundPath: '');
        final layer0 = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        final layer1 = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        final grenade = Grenade(
          title: 'R66 测试烟雾',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putAllSync([layer0, layer1]);
          layer0.map.value = map;
          layer1.map.value = map;
          layer0.map.saveSync();
          layer1.map.saveSync();
          map.layers.addAll([layer0, layer1]);
          map.layers.saveSync();
          realIsar.grenades.putSync(grenade);
          grenade.layer.value = layer0;
          grenade.layer.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      Future<void> verifySpawnCardToggleAndBounds() async {
        expect(find.byType(DesktopSpawnPointCard), findsOneWidget);
        final cardFinder = find.byType(DesktopSpawnPointCard);
        final cardWidget = tester.widget<DesktopSpawnPointCard>(cardFinder);
        final cardRect = tester.getRect(cardFinder);
        expect(cardRect.height, lessThanOrEqualTo(cardWidget.maxHeight + 0.01));

        final collapseIcon = find.descendant(
          of: cardFinder,
          matching: find.byIcon(Icons.chevron_right_rounded),
        );
        if (collapseIcon.evaluate().isNotEmpty) {
          await tester.tap(collapseIcon);
          await tester.pump();
          expect(tester.takeException(), isNull);
          await tester.tap(cardFinder);
          await tester.pump();
          expect(tester.takeException(), isNull);
        } else {
          await tester.tap(cardFinder);
          await tester.pump();
          expect(tester.takeException(), isNull);
          await tester.tap(
            find.descendant(
              of: cardFinder,
              matching: find.byIcon(Icons.chevron_right_rounded),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
        }
      }

      try {
        // 2a) 800x600 最小窗口开启 MapAllGrenadesPanel 并降至最小展开态，验证与 DesktopSpawnPointCard 同屏 @ 3.0x 零溢出
        globalSettingsService = _ShowMapListSettingsService();
        tester.view.physicalSize = const Size(800, 600);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [
              isarProvider.overrideWithValue(realIsar),
              showSpawnPointsProvider.overrideWith((ref) => true),
              showCasualSpawnPointsProvider.overrideWith((ref) => true),
            ],
            child: MaterialApp(
              theme: AppTheme.dark(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(3.0),
                ),
                child: child!,
              ),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);
        expect(tester.takeException(), isNull);
        expect(find.byType(MapAllGrenadesPanel), findsOneWidget);

        final panelRect = tester.getRect(find.byType(MapAllGrenadesPanel));
        await tester.dragFrom(
          Offset(panelRect.center.dx, panelRect.top + 8),
          const Offset(0, 80),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await verifySpawnCardToggleAndBounds();

        await tester.tap(find.byTooltip('折叠列表'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await verifySpawnCardToggleAndBounds();

        // 2b) 900x400 与 900x425 矮窗口双层地图 @ 3.0x 场景零溢出且挂载时切换正常
        globalSettingsService = prevSettings;
        for (final shortViewport in const [Size(900, 400), Size(900, 425)]) {
          tester.view.physicalSize = shortViewport;
          tester.view.devicePixelRatio = 1.0;
          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [
                isarProvider.overrideWithValue(realIsar),
                showSpawnPointsProvider.overrideWith((ref) => true),
                showCasualSpawnPointsProvider.overrideWith((ref) => true),
              ],
              child: MaterialApp(
                theme: AppTheme.dark(),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: MapScreen(gameMap: map),
              ),
            ),
          );
          await _waitForMapReady(tester, isar: realIsar);
          expect(tester.takeException(), isNull);
          if (shortViewport.height >= 425) {
            await verifySpawnCardToggleAndBounds();
          } else if (find.byType(DesktopSpawnPointCard).evaluate().isNotEmpty) {
            await verifySpawnCardToggleAndBounds();
          }
        }
      } finally {
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('Goal R1 地图弹窗守卫与摇杆代际一致性回归', () {
    testWidgets('R1-3: 新建收藏夹弹窗提交期间被上层弹窗遮挡时安全移出自身且不锁死外层锁', (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      final createGate = Completer<void>();
      addTearDown(() {
        if (!createGate.isCompleted) createGate.complete();
      });

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r1_fav_dismiss_');
        realIsar = await _openTestIsar(tempDir, 'r1_fav_dismiss');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
        });
      });

      final folderService = _R25FavoriteFolderService(
        realIsar,
        onCreateGate: () => createGate.future,
      );

      try {
        late BuildContext hostCtx;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) {
                  hostCtx = ctx;
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        );
        await tester.pump();

        unawaited(
          showCreateFavoriteFolderDialog(
            hostContext: hostCtx,
            folderService: folderService,
            gameMap: map,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('新建收藏夹'), findsOneWidget);

        await tester.enterText(find.byType(TextField), 'R1夹');
        await tester.tap(find.text('创建'));
        await tester.pump();

        unawaited(
          showDialog<void>(
            context: hostCtx,
            builder: (_) => const AlertDialog(content: Text('上层并发弹窗')),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('上层并发弹窗'), findsOneWidget);

        createGate.complete();
        await _pumpUntil(
          tester,
          () => find.text('新建收藏夹').evaluate().isEmpty,
        );
        expect(find.text('上层并发弹窗'), findsOneWidget);

        Navigator.of(hostCtx).pop();
        await tester.pumpAndSettle();
        expect(find.text('上层并发弹窗'), findsNothing);

        // 验证外层 _favoriteFolderDialogLock 已释放，可再次打开新建收藏夹弹窗
        unawaited(
          showCreateFavoriteFolderDialog(
            hostContext: hostCtx,
            folderService: folderService,
            gameMap: map,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('新建收藏夹'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R1-4: confirmDeleteGrenadeFromMapList 并发调用仅弹出一个确认框',
        (tester) async {
      final grenade = Grenade(
        title: '重复弹窗测试烟',
        type: GrenadeType.smoke,
        xRatio: 0.2,
        yRatio: 0.2,
      );
      late BuildContext hostCtx;
      final results = <bool>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                hostCtx = ctx;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      await tester.pump();

      final f1 =
          confirmDeleteGrenadeFromMapList(hostCtx, grenade).then(results.add);
      final f2 =
          confirmDeleteGrenadeFromMapList(hostCtx, grenade).then(results.add);
      await tester.pumpAndSettle();

      expect(find.text('删除道具'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await Future.wait([f1, f2]);
      expect(results, everyElement(isFalse));
      expect(find.text('删除道具'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R1-5: 摇杆入口异步校验未通过时不递增 _clusterSelectionEpoch，原有爆点簇面板筛选仍正常响应',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prevSettings = globalSettingsService;
      globalSettingsService = _JoystickMoveSettingsService();
      addTearDown(() => globalSettingsService = prevSettings);

      final prevPrefs = SharedPreferencesStorePlatform.instance;
      SharedPreferences.setMockInitialValues({
        'joystick_opacity': 0.8,
        'joystick_speed': 5,
      });
      addTearDown(() {
        SharedPreferencesStorePlatform.instance = prevPrefs;
        SharedPreferences.setMockInitialValues({});
      });

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade g1;

      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_r1_joystick_epoch_');
        realIsar = await _openTestIsar(tempDir, 'r1_joystick_epoch');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: 'R1摇杆爆点烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.35,
          yRatio: 0.30,
        )
          ..impactXRatio = 0.70
          ..impactYRatio = 0.70;
        final group = ImpactGroup(
          name: 'A包点烟位',
          type: GrenadeType.smoke,
          impactXRatio: 0.70,
          impactYRatio: 0.70,
          layerId: 0,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          group.layerId = layer.id;
          realIsar.impactGroups.putSync(group);
          g1.impactGroupId = group.id;
          realIsar.grenades.putSync(g1);
          g1.layer.value = layer;
          g1.layer.saveSync();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: MapScreen(gameMap: map),
            ),
          ),
        );
        await _waitForMapReady(tester, isar: realIsar);

        await tester.tap(find.text('编辑'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.textContaining('当前为编辑模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await tester.tap(find.byTooltip('开启爆点浏览模式'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
        );
        await _dismissShortSnackBar(tester);

        await _tapMapAndOpenPanel(
          tester,
          0.70,
          0.70,
          () => find.text('A包点烟位').evaluate().isNotEmpty,
        );
        expect(find.byType(MapClusterListPanel), findsOneWidget);

        // 挂起 SharedPreferences 读取，并在放行前打开外部弹窗使 _canOpenJoystickSheet 返回 false
        final gate = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        SharedPreferences.setMockInitialValues({
          'joystick_opacity': 0.8,
          'joystick_speed': 5,
        });
        final gatePrefsStore = _GatedInMemorySharedPreferencesStore({
          'flutter.joystick_opacity': 0.8,
          'flutter.joystick_speed': 5,
        })
          ..onGetAll = () => gate.future;
        SharedPreferencesStorePlatform.instance = gatePrefsStore;

        final longPress =
            await tester.startGesture(_ratioToMapGlobal(tester, 0.70, 0.70));
        await tester.pump(const Duration(milliseconds: 650));
        await longPress.up();
        await tester.pump();

        final mapCtx = tester.element(find.byType(MapScreen));
        unawaited(
          showDialog<void>(
            context: mapCtx,
            builder: (_) => const AlertDialog(content: Text('阻断摇杆弹窗')),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('阻断摇杆弹窗'), findsOneWidget);

        gate.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byType(JoystickBottomSheet), findsNothing);

        Navigator.of(mapCtx).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('阻断摇杆弹窗'), findsNothing);

        // 校验 _clusterSelectionEpoch 未漂移：仍可点击进入自定义分组子视图
        await tester.tap(find.text('A包点烟位'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('R1摇杆爆点烟'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('Goal R2 重命名早退锁、面板删除防重入与抽屉流缓存回归', () {
    testWidgets('R2-5: showRenameImpactPointDialog 未修改分组名称点保存同步关闭且不锁定状态',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late ImpactGroup group;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r2_rename_noop_');
        realIsar = await _openTestIsar(tempDir, 'r2_rename_noop');
        group = ImpactGroup(
          name: 'A包点原名',
          type: GrenadeType.smoke,
          impactXRatio: 0.4,
          impactYRatio: 0.4,
          layerId: 1,
        );
        realIsar.writeTxnSync(() {
          realIsar.impactGroups.putSync(group);
        });
      });

      try {
        late BuildContext hostCtx;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) {
                  hostCtx = ctx;
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        );
        await tester.pump();

        var successCalls = 0;
        unawaited(
          showRenameImpactPointDialog(
            context: hostCtx,
            isar: realIsar,
            group: group,
            onSuccess: () => successCalls++,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('重命名分组'), findsOneWidget);

        await tester.tap(find.text('保存'));
        await tester.pumpAndSettle();
        expect(find.text('重命名分组'), findsNothing);
        expect(successCalls, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets('R2-6: MapClusterListPanelContent 批量删除快速连点仅弹出单个确认框',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade g1;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r2_batch_lock_');
        realIsar = await _openTestIsar(tempDir, 'r2_batch_lock');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: 'R2批删防重烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          realIsar.grenades.putSync(g1);
          g1.layer.value = layer;
          g1.layer.saveSync();
        });
      });

      try {
        final cluster = GrenadeCluster(
          xRatio: 0.3,
          yRatio: 0.3,
          grenades: [g1],
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: MapClusterListPanelContent(
                    grenades: [g1],
                    cluster: cluster,
                    layerId: layer.id,
                    isEditMode: true,
                    isImpactMode: false,
                    useLegacyMarkers: false,
                    selectedImpactTypeFilter: null,
                    selectedImpactGroupId: null,
                    onClosePanel: () {},
                    onSelectImpactFilter: (_, __) {},
                    onStartMoveCluster: () {},
                    onStartMoveImpactCluster: () {},
                    onCreateGrenadeAtCluster: () {},
                    onTapGrenade: (_) {},
                    onStartMoveSingleGrenade: (_) {},
                    onStartMoveSingleGrenadeImpact: (_) {},
                    onClearWallbangLine: (_, __) async {},
                    onOpenImpactAreaDrawing: (_) async {},
                    onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                    onDeleteGrenadesInBatch: (_) async {},
                    onParentRefresh: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('批量删除'));
        await tester.pump();
        await tester.tap(find.text('R2批删防重烟'));
        await tester.pump();

        final deleteBtn = find.text('删除(1)');
        expect(deleteBtn, findsOneWidget);
        final textButton = tester.widget<TextButton>(
          find.ancestor(of: deleteBtn, matching: find.byType(TextButton)).first,
        );
        textButton.onPressed!();
        textButton.onPressed!();
        await tester.pumpAndSettle();

        expect(find.text('批量删除'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.text('批量删除'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });

    testWidgets(
        'R2-9: showFavoriteFolderItemsSheet 在 MediaQuery 尺寸变化重建时不重复调用 watchMapFavorites',
        (tester) async {
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late FavoriteFolder folder;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r2_sheet_stream_');
        realIsar = await _openTestIsar(tempDir, 'r2_sheet_stream');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        folder = FavoriteFolder(
          mapId: 1,
          name: '默认收藏夹',
          nameKey: normalizeFolderNameKey('默认收藏夹'),
          sortOrder: 0,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          folder.mapId = map.id;
          realIsar.favoriteFolders.putSync(folder);
        });
      });

      var watchCalls = 0;
      final controller = StreamController<List<FolderWithGrenades>>.broadcast();
      addTearDown(controller.close);
      final folderService = _R25FavoriteFolderService(
        realIsar,
        watchOverride: (_) {
          watchCalls++;
          return controller.stream;
        },
      );

      try {
        late BuildContext hostCtx;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) {
                  hostCtx = ctx;
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        );
        await tester.pump();

        unawaited(
          showFavoriteFolderItemsSheet(
            hostContext: hostCtx,
            gameMap: map,
            folderService: folderService,
            folderId: folder.id,
            onGrenadeTap: (_) {},
          ),
        );
        await tester.pump();
        controller
            .add([FolderWithGrenades(folder: folder, grenades: const [])]);
        await tester.pumpAndSettle();

        expect(watchCalls, 1);
        tester.view.physicalSize = const Size(900, 820);
        await tester.pumpAndSettle();
        expect(watchCalls, 1);

        Navigator.of(hostCtx).pop();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await _closeTestIsarSafely(tester, realIsar, tempDir);
      }
    });
  });

  group('Goal R3 爆点分组删除与移动旧位置墓碑单调递增回归', () {
    test('R3-6: 爆点分组拥有未来 updatedAt 或更晚旧墓碑时，删除与移动旧位置均生成严格更大时间戳墓碑', () async {
      SharedPreferences.setMockInitialValues({});
      late Directory dir;
      late Isar isar;
      await _initIsarCoreForTest();
      dir = await Directory.systemTemp.createTemp('gh_r3_group_mono_');
      isar = await _openTestIsar(
        dir,
        'r3_group_mono_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final futureUpdatedAt = DateTime.now().add(const Duration(seconds: 80));
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup emptyGroup;
      late ImpactGroup moveGroup;

      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();

        emptyGroup = ImpactGroup(
          name: '未来删除空组',
          type: GrenadeType.smoke,
          impactXRatio: 0.25,
          impactYRatio: 0.25,
          layerId: layer.id,
          updated: futureUpdatedAt,
        );
        moveGroup = ImpactGroup(
          name: '未来移动组',
          type: GrenadeType.flash,
          impactXRatio: 0.65,
          impactYRatio: 0.65,
          layerId: layer.id,
          updated: futureUpdatedAt,
        );
        await isar.impactGroups.putAll([emptyGroup, moveGroup]);
      });

      // 1) 删除未来时间空组，验证写入墓碑 deletedAt > futureUpdatedAt
      late DeletedImpactGroupSnapshot? snap;
      await isar.writeTxn(() async {
        snap = await detachAndDeleteEmptyImpactGroupInTxn(isar, emptyGroup.id);
      });
      expect(snap, isNotNull);
      await recordDeletedImpactGroupTombstone(
        snap!,
        deletedAt: DateTime.now(),
      );

      final delKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.smoke,
        name: '未来删除空组',
        impactXRatio: 0.25,
        impactYRatio: 0.25,
      );
      final afterDel = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
        entityKeys: [delKey],
        mapKeys: const ['Mirage'],
      );
      expect(
        afterDel.values.single.deletedAt,
        greaterThan(futureUpdatedAt.millisecondsSinceEpoch),
      );

      // 2) 移动未来时间分组到旧有更晚墓碑之后的位置，验证旧位置墓碑 > oldUpdatedAtMs 且 > oldStaleMs
      final oldKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.flash,
        name: '未来移动组',
        impactXRatio: 0.45,
        impactYRatio: 0.45,
      );
      final staleOldMs = futureUpdatedAt.millisecondsSinceEpoch + 9000;
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.impactGroup,
          entityKey: oldKey,
          mapName: 'Mirage',
          deletedAt: staleOldMs,
        ),
      ]);

      await recordMovedImpactGroupTombstones(
        isar: isar,
        mapName: 'Mirage',
        layerNamesById: {layer.id: 'Default'},
        movedGroups: [
          (
            group: moveGroup,
            oldX: 0.45,
            oldY: 0.45,
            oldUpdatedAtMs: futureUpdatedAt.millisecondsSinceEpoch,
            deleted: false,
          ),
        ],
        unmovedGroups: const [],
        deletedAt: DateTime.now(),
      );

      final afterMove = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
        entityKeys: [oldKey],
        mapKeys: const ['Mirage'],
      );
      expect(afterMove.values.single.deletedAt, greaterThan(staleOldMs));
    });
  });

  group('Goal R4 爆点弹窗、左滑锁定与收藏夹布局回归', () {
    testWidgets(
      'R4-4: showAssignGrenadesToGroupDialog 清空未来分组写递增墓碑且空/非空弹窗在 3.0x 下无溢出',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory dir;
        late Isar isar;
        final futureUpdatedAt = DateTime.now().add(const Duration(seconds: 90));
        late GameMap map;
        late MapLayer layer;
        late ImpactGroup emptySmokeGroup;
        late ImpactGroup emptyFlashGroup;
        late Grenade gSmoke;

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          dir = await Directory.systemTemp.createTemp('gh_r4_4_13_assign_');
          isar = await _openTestIsar(
            dir,
            'r4_4_13_${DateTime.now().microsecondsSinceEpoch}',
          );
          await isar.writeTxn(() async {
            map = GameMap(name: 'Mirage', backgroundPath: '');
            layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            map.layers.add(layer);
            await map.layers.save();
            layer.map.value = map;
            await layer.map.save();

            emptySmokeGroup = ImpactGroup(
              name: '未来可清空烟组',
              type: GrenadeType.smoke,
              impactXRatio: 0.3,
              impactYRatio: 0.3,
              layerId: layer.id,
              updated: futureUpdatedAt,
            );
            emptyFlashGroup = ImpactGroup(
              name: '无对应点位闪组',
              type: GrenadeType.flash,
              impactXRatio: 0.6,
              impactYRatio: 0.6,
              layerId: layer.id,
              updated: futureUpdatedAt,
            );
            await isar.impactGroups.putAll([emptySmokeGroup, emptyFlashGroup]);

            gSmoke = Grenade(
              title: 'A1烟',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.2,
              yRatio: 0.2,
              uniqueId: 'r4-4-g1',
            )..impactGroupId = emptySmokeGroup.id;
            await isar.grenades.put(gSmoke);
            gSmoke.layer.value = layer;
            await gSmoke.layer.save();
          });
        });
        addTearDown(() async {
          await _closeTestIsarSafely(tester, isar, dir);
        });

        // 1) 空类型分配弹窗保持 scrollable: false 且在 3.0x 窄高下不溢出
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(340, 380),
              textScaler: TextScaler.linear(3.0),
            ),
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => TextButton(
                    onPressed: () => showAssignGrenadesToGroupDialog(
                      context: ctx,
                      isar: isar,
                      group: emptyFlashGroup,
                      allGrenades: [gSmoke],
                      useLegacyMarkers: false,
                      setPanelState: null,
                      onSaved: () {},
                    ),
                    child: const Text('打开空分类弹窗'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开空分类弹窗'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(
          tester.widget<AlertDialog>(find.byType(AlertDialog)).scrollable,
          isFalse,
        );
        expect(find.byType(SingleChildScrollView), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('取消'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        // 2) 非空分配弹窗保持 ListView + scrollable: false 在 3.0x 下无异常，取消勾选后删空分组写入递增墓碑
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 420),
              textScaler: TextScaler.linear(3.0),
            ),
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => TextButton(
                    onPressed: () => showAssignGrenadesToGroupDialog(
                      context: ctx,
                      isar: isar,
                      group: emptySmokeGroup,
                      allGrenades: [gSmoke],
                      useLegacyMarkers: false,
                      setPanelState: null,
                      onSaved: () {},
                    ),
                    child: const Text('打开清空弹窗'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开清空弹窗'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.text('A1烟'));
        await tester.tap(find.text('A1烟'));
        await tester.pump();
        await tester.ensureVisible(find.text('确定'));
        await tester.tap(find.text('确定'));
        await tester.pump();
        final deletedKey = buildImpactGroupTombstoneKey(
          mapName: 'Mirage',
          layerName: 'Default',
          type: GrenadeType.smoke,
          name: '未来可清空烟组',
          impactXRatio: 0.3,
          impactYRatio: 0.3,
        );
        var tombs = const <String, LanSyncEntityTombstoneEntry>{};
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 25));
            tombs = await LanSyncLocalStore().loadEntityTombstones(
              entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
              entityKeys: [deletedKey],
              mapKeys: const ['Mirage'],
            );
          });
          await tester.pump(const Duration(milliseconds: 30));
          if (tombs.isNotEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 250));
        expect(
          tombs.values.single.deletedAt,
          greaterThan(futureUpdatedAt.millisecondsSinceEpoch),
        );
      },
    );

    testWidgets(
      'R4-9: MapClusterListPanelContent 左滑确认期间条目卸载自动释放锁定不卡死后续操作',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory dir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer;
        late Grenade g1;
        late Grenade g2;
        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          dir = await Directory.systemTemp.createTemp('gh_r4_9_swipe_lock_');
          isar = await _openTestIsar(
            dir,
            'r4_9_${DateTime.now().microsecondsSinceEpoch}',
          );
          await isar.writeTxn(() async {
            map = GameMap(name: 'Mirage', backgroundPath: '');
            layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            map.layers.add(layer);
            await map.layers.save();
            layer.map.value = map;
            await layer.map.save();
            g1 = Grenade(
              title: '左滑待卸载烟一',
              type: GrenadeType.smoke,
              xRatio: 0.5,
              yRatio: 0.5,
            );
            g2 = Grenade(
              title: '同簇存活flash二',
              type: GrenadeType.flash,
              xRatio: 0.5,
              yRatio: 0.5,
            );
            await isar.grenades.putAll([g1, g2]);
            g1.layer.value = layer;
            g2.layer.value = layer;
            await g1.layer.save();
            await g2.layer.save();
          });
        });
        addTearDown(() async {
          await _closeTestIsarSafely(tester, isar, dir);
        });

        var currentGrenades = [g1, g2];
        int deleteBatchCalls = 0;
        late StateSetter rebuildHost;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (ctx, setState) {
                    rebuildHost = setState;
                    return MapClusterListPanelContent(
                      cluster: GrenadeCluster(
                        xRatio: 0.5,
                        yRatio: 0.5,
                        grenades: currentGrenades,
                      ),
                      grenades: currentGrenades,
                      layerId: layer.id,
                      isEditMode: true,
                      isImpactMode: false,
                      useLegacyMarkers: false,
                      selectedImpactTypeFilter: null,
                      selectedImpactGroupId: null,
                      onSelectImpactFilter: (_, __) {},
                      onTapGrenade: (_) {},
                      onStartMoveSingleGrenade: (_) {},
                      onStartMoveSingleGrenadeImpact: (_) {},
                      onClearWallbangLine: (_, __) async {},
                      onOpenImpactAreaDrawing: (_) async {},
                      onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                      onParentRefresh: () {},
                      onDeleteGrenadesInBatch: (_) async {
                        deleteBatchCalls++;
                      },
                      onStartMoveCluster: () {},
                      onStartMoveImpactCluster: () {},
                      onCreateGrenadeAtCluster: () {},
                      onClosePanel: () {},
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // 左滑 g1 弹出删除确认，此时 _confirmingSwipeDeleteIds 包含 g1.id
        await tester.drag(find.text('左滑待卸载烟一'), const Offset(-450, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('删除道具'), findsOneWidget);

        // 外部更新列表卸载掉 g1，随后取消关闭弹窗；_SwipeDismissLifecycleGuard 必须清理 g1.id
        rebuildHost(() => currentGrenades = [g2]);
        await tester.pump();
        await tester.tap(find.text('取消'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // 验证 g2 依然可以正常左滑并触发确认，不会被误认为处于 delete busy
        await tester.drag(find.text('同簇存活flash二'), const Offset(-450, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('删除道具'), findsOneWidget);
        await tester.tap(find.text('删除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));
        expect(deleteBatchCalls, 1);
      },
    );

    testWidgets(
      'R4-14a: showFavoriteFolderManager 与 showFavoriteFolderItemsSheet 采用 CustomScrollView 在极矮视口 3.0x 字号无溢出',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory dir;
        late Isar isar;
        late GameMap map;
        late FavoriteFolder folder;
        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          dir = await Directory.systemTemp.createTemp('gh_r4_14a_fav_');
          isar = await _openTestIsar(
            dir,
            'r4_14a_${DateTime.now().microsecondsSinceEpoch}',
          );
          await isar.writeTxn(() async {
            map = GameMap(name: 'Mirage', backgroundPath: '');
            await isar.gameMaps.put(map);
            folder = FavoriteFolder(
              mapId: map.id,
              name: '常用投掷收藏夹较长名称用于测高倍字号换行无溢出',
              nameKey: '常用投掷收藏夹较长名称用于测高倍字号换行无溢出',
            );
            await isar.favoriteFolders.put(folder);
          });
        });
        addTearDown(() async {
          await _closeTestIsarSafely(tester, isar, dir);
        });
        final folderService = FavoriteFolderService(isar);

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 260),
              textScaler: TextScaler.linear(3.0),
            ),
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => TextButton(
                    onPressed: () => showFavoriteFolderManager(
                      hostContext: ctx,
                      gameMap: map,
                      folderService: folderService,
                      onGrenadeTap: (_) {},
                    ),
                    child: const Text('打开收藏夹管理'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开收藏夹管理'));
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(CustomScrollView), findsOneWidget);
        expect(tester.takeException(), isNull);
        Navigator.of(tester.element(find.text('收藏夹管理'))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 260),
              textScaler: TextScaler.linear(3.0),
            ),
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => TextButton(
                    onPressed: () => showFavoriteFolderItemsSheet(
                      hostContext: ctx,
                      gameMap: map,
                      folderService: folderService,
                      folderId: folder.id,
                      onGrenadeTap: (_) {},
                    ),
                    child: const Text('打开收藏夹详情'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开收藏夹详情'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(CustomScrollView).evaluate().isNotEmpty) break;
        }
        expect(find.byType(CustomScrollView), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Goal R5 簇列表面板批量删除与滑删弹窗竞态回归', () {
    testWidgets(
      'R5-5: 批量删除挂起期间触发空子视图退场后重置 _isBatchDeleting，滑删失败跨越代际仍能恢复展示',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 1800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        SharedPreferences.setMockInitialValues({});

        late Directory tempDir;
        late Isar realIsar;
        late GameMap map;
        late MapLayer layer;
        late ImpactGroup group1;
        late Grenade gInGroup;
        late Grenade gFallback;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r5_5_cluster_');
          realIsar = await _openTestIsar(
            tempDir,
            'r5_5_cluster_${DateTime.now().microsecondsSinceEpoch}',
          );
          map = GameMap(name: 'Mirage', backgroundPath: '');
          layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          group1 = ImpactGroup(
            name: '组A',
            type: GrenadeType.smoke,
            impactXRatio: 0.5,
            impactYRatio: 0.5,
            layerId: 1,
          );
          gInGroup = Grenade(
            title: 'R5组内烟雾',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.3,
          )
            ..impactXRatio = 0.5
            ..impactYRatio = 0.5;
          gFallback = Grenade(
            title: 'R5总览保留烟雾',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.25,
            yRatio: 0.35,
          )
            ..impactXRatio = 0.5
            ..impactYRatio = 0.5;

          await realIsar.writeTxn(() async {
            await realIsar.gameMaps.put(map);
            await realIsar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            group1.layerId = layer.id;
            await realIsar.impactGroups.put(group1);
            gInGroup.impactGroupId = group1.id;
            await realIsar.grenades.putAll([gInGroup, gFallback]);
            gInGroup.layer.value = layer;
            gFallback.layer.value = layer;
            await gInGroup.layer.save();
            await gFallback.layer.save();
          });
        });
        try {
          Completer<void>? deleteCompleter;
          var currentGrenades = [gInGroup];
          int? selectedGroupId = group1.id;
          int? selectedTypeFilter;
          late StateSetter hostSetState;

          Widget buildHost() => ProviderScope(
                overrides: [isarProvider.overrideWithValue(realIsar)],
                child: MaterialApp(
                  theme: AppTheme.dark(),
                  home: StatefulBuilder(
                    builder: (ctx, setState) {
                      hostSetState = setState;
                      final rawCluster = GrenadeCluster(
                        xRatio: 0.5,
                        yRatio: 0.5,
                        grenades: currentGrenades,
                      );
                      return Scaffold(
                        body: SizedBox(
                          width: 420,
                          height: 600,
                          child: MapClusterListPanel(
                            cluster: rawCluster,
                            layerId: layer.id,
                            isEditMode: true,
                            isImpactMode: true,
                            useLegacyMarkers: false,
                            selectedImpactTypeFilter: selectedTypeFilter,
                            selectedImpactGroupId: selectedGroupId,
                            onClosePanel: () {},
                            onSelectImpactFilter: (gid, tFilter) {
                              setState(() {
                                selectedGroupId = gid;
                                selectedTypeFilter = tFilter;
                              });
                            },
                            onStartMoveCluster: (_) {},
                            onStartMoveImpactCluster: (_) {},
                            onCreateGrenadeAtCluster: (_) {},
                            onTapGrenade: (_) {},
                            onStartMoveSingleGrenade: (_) {},
                            onStartMoveSingleGrenadeImpact: (_) {},
                            onClearWallbangLine: (_, __) async {},
                            onOpenImpactAreaDrawing: (_) async {},
                            onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                            onDeleteGrenadesInBatch: (_) =>
                                (deleteCompleter ?? Completer<void>()).future,
                            onParentRefresh: () {},
                          ),
                        ),
                      );
                    },
                  ),
                ),
              );

          // 1) 批量删除挂起期间触发缺失分组退场回调，应重置 _isBatchDeleting 而不锁死批量删除按钮
          await tester.pumpWidget(buildHost());
          await _pumpUntil(
            tester,
            () => find.text('R5组内烟雾').evaluate().isNotEmpty,
          );

          await tester.tap(find.byTooltip('批量删除'));
          await tester.pump();
          await tester.tap(find.text('R5组内烟雾'));
          await tester.pump();

          deleteCompleter = Completer<void>();
          await tester.tap(find.text('删除(1)'));
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(TextButton, '删除'));
          await tester.pump();

          // 挂起期间删除数据库分组触发 _deleteActionGeneration++ 与退场重置
          await tester.runAsync(() async {
            await realIsar.writeTxn(() async {
              gInGroup.impactGroupId = null;
              await realIsar.grenades.put(gInGroup);
              await realIsar.impactGroups.delete(group1.id);
            });
          });
          await _pumpUntil(tester, () => selectedGroupId == null);
          await _pumpUntil(
            tester,
            () => find.byTooltip('批量删除').evaluate().isNotEmpty,
          );

          // 退回后批量删除按钮必须在 deleteCompleter 完成前即刻恢复可用（_isBatchDeleting 已复位）
          final batchBtn = tester.widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.delete_outline),
          );
          expect(batchBtn.onPressed, isNotNull);
          deleteCompleter.complete();
          await tester.pump();

          // 2) 重新创建分组后测试左滑删除挂起期间触发退场，再抛错时条目仍能恢复展示
          late ImpactGroup group2;
          await tester.runAsync(() async {
            group2 = ImpactGroup(
              name: '组B',
              type: GrenadeType.smoke,
              impactXRatio: 0.5,
              impactYRatio: 0.5,
              layerId: layer.id,
            );
            await realIsar.writeTxn(() async {
              await realIsar.impactGroups.put(group2);
              gInGroup.impactGroupId = group2.id;
              await realIsar.grenades.put(gInGroup);
            });
          });
          hostSetState(() {
            currentGrenades = [gInGroup, gFallback];
            selectedGroupId = group2.id;
          });
          await _pumpUntil(
            tester,
            () =>
                find.text('R5组内烟雾').evaluate().isNotEmpty &&
                find.text('R5总览保留烟雾').evaluate().isEmpty,
          );

          deleteCompleter = Completer<void>();
          await tester.drag(
            find.byType(Dismissible).first,
            const Offset(-500, 0),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(TextButton, '删除'));
          await tester.pumpAndSettle();

          // 滑出完成进入 _pendingSwipeDeleteIds 后，移除 group2 触发 _deleteActionGeneration++
          await tester.runAsync(() async {
            await realIsar.writeTxn(() async {
              gInGroup.impactGroupId = null;
              await realIsar.grenades.put(gInGroup);
              await realIsar.impactGroups.delete(group2.id);
            });
          });
          await _pumpUntil(tester, () => selectedGroupId == null);

          deleteCompleter.completeError(StateError('simulated delete fail'));
          await _pumpUntil(
            tester,
            () => find.text('该爆点共 2 个道具').evaluate().isNotEmpty,
          );
          // 切入列表子视图核实失败条目已恢复展示且未遗留锁死状态
          hostSetState(() => selectedTypeFilter = GrenadeType.smoke);
          await _pumpUntil(
            tester,
            () =>
                find.text('R5组内烟雾').evaluate().isNotEmpty &&
                find.text('R5总览保留烟雾').evaluate().isNotEmpty,
          );
          expect(find.text('R5组内烟雾'), findsOneWidget);
          expect(
            tester
                .widget<IconButton>(
                  find.widgetWithIcon(IconButton, Icons.delete_outline),
                )
                .onPressed,
            isNotNull,
          );
        } finally {
          await _closeTestIsarSafely(tester, realIsar, tempDir);
        }
      },
    );

    testWidgets(
      'R5-6: 左滑确认弹窗挂起期间条目被卸载后再确认删除，不会向 _confirmingSwipeDeleteIds 残留死锁',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 1800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        SharedPreferences.setMockInitialValues({});

        late Directory tempDir;
        late Isar realIsar;
        late GameMap map;
        late MapLayer layer;
        late Grenade gFirst;
        late Grenade gSecond;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r5_6_swipe_');
          realIsar = await _openTestIsar(
            tempDir,
            'r5_6_swipe_${DateTime.now().microsecondsSinceEpoch}',
          );
          map = GameMap(name: 'Mirage', backgroundPath: '');
          layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          gFirst = Grenade(
            title: 'R5_Swipe_G1',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.3,
          );
          gSecond = Grenade(
            title: 'R5_Swipe_G2',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.21,
            yRatio: 0.31,
          );
          await realIsar.writeTxn(() async {
            await realIsar.gameMaps.put(map);
            await realIsar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            await realIsar.grenades.putAll([gFirst, gSecond]);
            gFirst.layer.value = layer;
            gSecond.layer.value = layer;
            await gFirst.layer.save();
            await gSecond.layer.save();
          });
        });
        try {
          var currentGrenades = [gFirst, gSecond];
          late StateSetter hostSetState;

          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(realIsar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: StatefulBuilder(
                  builder: (ctx, setState) {
                    hostSetState = setState;
                    return Scaffold(
                      body: SizedBox(
                        width: 420,
                        height: 600,
                        child: MapClusterListPanel(
                          cluster: GrenadeCluster(
                            xRatio: 0.2,
                            yRatio: 0.3,
                            grenades: currentGrenades,
                          ),
                          layerId: layer.id,
                          isEditMode: true,
                          isImpactMode: false,
                          useLegacyMarkers: false,
                          selectedImpactTypeFilter: null,
                          selectedImpactGroupId: null,
                          onClosePanel: () {},
                          onSelectImpactFilter: (_, __) {},
                          onStartMoveCluster: (_) {},
                          onStartMoveImpactCluster: (_) {},
                          onCreateGrenadeAtCluster: (_) {},
                          onTapGrenade: (_) {},
                          onStartMoveSingleGrenade: (_) {},
                          onStartMoveSingleGrenadeImpact: (_) {},
                          onClearWallbangLine: (_, __) async {},
                          onOpenImpactAreaDrawing: (_) async {},
                          onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                          onDeleteGrenadesInBatch: (_) async {},
                          onParentRefresh: () {},
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          );

          await _pumpUntil(
            tester,
            () => find.text('R5_Swipe_G1').evaluate().isNotEmpty,
          );

          // 左滑 G1 弹出确认弹窗并保持开启
          await tester.drag(
            find.byType(Dismissible).first,
            const Offset(-500, 0),
          );
          await tester.pumpAndSettle();
          expect(find.text('删除道具'), findsOneWidget);

          // 弹窗挂起期间，外部刷新将 G1 卸载（只剩 G2）
          hostSetState(() {
            currentGrenades = [gSecond];
          });
          await tester.pump();
          expect(find.text('R5_Swipe_G1'), findsNothing);

          // 再点击弹窗确认删除：由于原条目守卫 token 已失效，应安全返回 false，不写入 _confirmingSwipeDeleteIds
          await tester.tap(find.widgetWithText(TextButton, '删除'));
          await tester.pumpAndSettle();

          // 验证剩余条目 G2 的批量删除按钮仍可用，未发生永久锁死
          final batchBtn = tester.widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.delete_outline),
          );
          expect(batchBtn.onPressed, isNotNull);
          await tester.tap(
            find.widgetWithIcon(IconButton, Icons.delete_outline),
          );
          await tester.pump();
          expect(find.text('删除(0)'), findsOneWidget);
        } finally {
          await _closeTestIsarSafely(tester, realIsar, tempDir);
        }
      },
    );

    testWidgets(
      'R6-8: MapClusterListPanel 在 68px 高度与 3.0x 字号下自动切入防溢出滚动分支',
      (tester) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        SharedPreferences.setMockInitialValues({});

        late Directory tempDir;
        late Isar realIsar;
        late MapLayer layer;
        late Grenade g1;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r6_8_cluster_');
          realIsar = await _openTestIsar(
            tempDir,
            'r6_8_cluster_${DateTime.now().microsecondsSinceEpoch}',
          );
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          g1 = Grenade(
            title: 'R6_矮面板道具',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.3,
          );
          await realIsar.writeTxn(() async {
            await realIsar.gameMaps.put(map);
            await realIsar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            await realIsar.grenades.put(g1);
            g1.layer.value = layer;
            await g1.layer.save();
          });
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(realIsar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(320, 568),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: Scaffold(
                  body: SizedBox(
                    width: 300,
                    height: 68,
                    child: MapClusterListPanel(
                      cluster: GrenadeCluster(
                        xRatio: 0.2,
                        yRatio: 0.3,
                        grenades: [g1],
                      ),
                      layerId: layer.id,
                      isEditMode: false,
                      isImpactMode: false,
                      useLegacyMarkers: false,
                      selectedImpactTypeFilter: null,
                      selectedImpactGroupId: null,
                      onClosePanel: () {},
                      onSelectImpactFilter: (_, __) {},
                      onStartMoveCluster: (_) {},
                      onStartMoveImpactCluster: (_) {},
                      onCreateGrenadeAtCluster: (_) {},
                      onTapGrenade: (_) {},
                      onStartMoveSingleGrenade: (_) {},
                      onStartMoveSingleGrenadeImpact: (_) {},
                      onClearWallbangLine: (_, __) async {},
                      onOpenImpactAreaDrawing: (_) async {},
                      onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                      onDeleteGrenadesInBatch: (_) async {},
                      onParentRefresh: () {},
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
          await _closeTestIsarSafely(tester, realIsar, tempDir);
        }
      },
    );

    testWidgets(
      'R6-9: ImpactPickerFooter 在 320px 宽与 3.0x 字号下穿线模式与常规模式均无横向溢出',
      (tester) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          for (final wallbang in const [false, true]) {
            await tester.pumpWidget(
              MaterialApp(
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(320, 568),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: Scaffold(
                  body: const SizedBox.shrink(),
                  bottomNavigationBar: impact_picker_widgets.ImpactPickerFooter(
                    wallbangLineMode: wallbang,
                    hasSelection: false,
                    targetName: 'Mirage',
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
          }
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
        }
      },
    );

    testWidgets(
      'R7-3: 移动端 320x568 在 1.0x 与 3.0x 字号下 MobileSpawnPointSidebar 严格位于 MapTopFilterBar 下方且不遮挡',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar realIsar;
        late GameMap map;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r7_3_spawn_');
          realIsar = await _openTestIsar(
            tempDir,
            'r7_3_spawn_${DateTime.now().microsecondsSinceEpoch}',
          );
          map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          realIsar.writeTxnSync(() {
            realIsar.gameMaps.putSync(map);
            realIsar.mapLayers.putSync(layer);
            layer.map.value = map;
            layer.map.saveSync();
            map.layers.add(layer);
            map.layers.saveSync();
          });
          await TagService(realIsar).initializeSystemTags(map.id, map.name);
        });

        try {
          for (final scale in const [1.0, 3.0]) {
            tester.view.physicalSize = const Size(320, 568);
            tester.view.devicePixelRatio = 1.0;

            final flutterErrors = <FlutterErrorDetails>[];
            final prevOnError = FlutterError.onError;
            FlutterError.onError = (details) {
              flutterErrors.add(details);
            };
            try {
              await tester.pumpWidget(
                ProviderScope(
                  key: UniqueKey(),
                  overrides: [
                    isarProvider.overrideWithValue(realIsar),
                    showSpawnPointsProvider.overrideWith((ref) => true),
                  ],
                  child: MaterialApp(
                    theme: AppTheme.dark(),
                    builder: (ctx, child) => MediaQuery(
                      data: MediaQuery.of(ctx).copyWith(
                        size: const Size(320, 568),
                        textScaler: TextScaler.linear(scale),
                      ),
                      child: child!,
                    ),
                    home: MapScreen(gameMap: map),
                  ),
                ),
              );
              await _waitForMapReady(tester, isar: realIsar);
              expect(find.byType(MobileSpawnPointSidebar), findsOneWidget);
              expect(find.byType(MapTopFilterBar), findsOneWidget);
              final sidebarRect =
                  tester.getRect(find.byType(MobileSpawnPointSidebar));
              final filterRect = tester.getRect(find.byType(MapTopFilterBar));
              expect(
                sidebarRect.top,
                greaterThanOrEqualTo(filterRect.bottom),
              );
              expect(flutterErrors, isEmpty);
              expect(tester.takeException(), isNull);
            } finally {
              FlutterError.onError = prevOnError;
            }
          }
        } finally {
          await _closeTestIsarSafely(tester, realIsar, tempDir);
        }
      },
    );

    testWidgets(
      'R8-3: 移动端 padded 点击热区 + 3.0x 字号多层地图下 MapCornerToolCapsules 不被 MobileSpawnPointSidebar 遮挡且可切换楼层',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar realIsar;
        late GameMap map;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r8_3_layers_');
          realIsar = await _openTestIsar(
            tempDir,
            'r8_3_layers_${DateTime.now().microsecondsSinceEpoch}',
          );
          map = GameMap(name: 'Nuke', backgroundPath: '');
          final layer0 = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
          final layer1 = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
          realIsar.writeTxnSync(() {
            realIsar.gameMaps.putSync(map);
            realIsar.mapLayers.putAllSync([layer0, layer1]);
            layer0.map.value = map;
            layer1.map.value = map;
            layer0.map.saveSync();
            layer1.map.saveSync();
            map.layers.addAll([layer0, layer1]);
            map.layers.saveSync();
          });
          await TagService(realIsar).initializeSystemTags(map.id, map.name);
        });

        try {
          tester.view.physicalSize = const Size(320, 568);
          tester.view.devicePixelRatio = 1.0;

          final flutterErrors = <FlutterErrorDetails>[];
          final prevOnError = FlutterError.onError;
          FlutterError.onError = (details) {
            flutterErrors.add(details);
          };
          try {
            await tester.pumpWidget(
              ProviderScope(
                overrides: [
                  isarProvider.overrideWithValue(realIsar),
                  showSpawnPointsProvider.overrideWith((ref) => true),
                ],
                child: MaterialApp(
                  theme: AppTheme.dark().copyWith(
                    materialTapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  builder: (ctx, child) => MediaQuery(
                    data: MediaQuery.of(ctx).copyWith(
                      size: const Size(320, 568),
                      textScaler: const TextScaler.linear(3.0),
                    ),
                    child: child!,
                  ),
                  home: MapScreen(gameMap: map),
                ),
              ),
            );
            await _waitForMapReady(tester, isar: realIsar);

            expect(find.byType(MobileSpawnPointSidebar), findsOneWidget);
            expect(find.byType(MapCornerToolCapsules), findsOneWidget);
            final sidebarRect =
                tester.getRect(find.byType(MobileSpawnPointSidebar));
            final capsulesRect =
                tester.getRect(find.byType(MapCornerToolCapsules));
            expect(sidebarRect.bottom, lessThanOrEqualTo(capsulesRect.top));

            // 先从默认 F2 切至 F1，再点击最靠近侧边栏的上一层按钮切回 F2
            expect(find.text('F2'), findsOneWidget);
            await tester.tap(find.byTooltip('下一层'));
            await tester.pump();
            expect(find.text('F1'), findsOneWidget);
            await tester.tap(find.byTooltip('上一层'));
            await tester.pump();
            expect(find.text('F2'), findsOneWidget);

            expect(flutterErrors, isEmpty);
            expect(tester.takeException(), isNull);
          } finally {
            FlutterError.onError = prevOnError;
          }
        } finally {
          await _closeTestIsarSafely(tester, realIsar, tempDir);
        }
      },
    );

    testWidgets(
      'R9-2: showAssignGrenadesToGroupDialog 在 320x568 与 900x425 @ 3.0x 下超长分组名标题单行截断且无溢出',
      (tester) async {
        addTearDown(tester.view.reset);

        late Directory dir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer;
        late ImpactGroup longNameGroup;
        late Grenade g1;
        late Grenade g2;
        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          dir = await Directory.systemTemp.createTemp('gh_r9_2_assign_');
          isar = await _openTestIsar(
            dir,
            'r9_2_assign_${DateTime.now().microsecondsSinceEpoch}',
          );
          await isar.writeTxn(() async {
            map = GameMap(name: 'Mirage', backgroundPath: '');
            layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            map.layers.add(layer);
            await map.layers.save();
            layer.map.value = map;
            await layer.map.save();

            longNameGroup = ImpactGroup(
              name: '超长爆点分组名称测试用于验证高倍字号标题单行截断不溢出',
              type: GrenadeType.smoke,
              impactXRatio: 0.4,
              impactYRatio: 0.4,
              layerId: layer.id,
            );
            await isar.impactGroups.put(longNameGroup);

            g1 = Grenade(
              title: 'R9候选烟雾弹1',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.2,
              yRatio: 0.2,
              uniqueId: 'r9-2-g1',
            );
            g2 = Grenade(
              title: 'R9候选烟雾弹2',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.25,
              yRatio: 0.25,
              uniqueId: 'r9-2-g2',
            );
            await isar.grenades.putAll([g1, g2]);
            g1.layer.value = layer;
            g2.layer.value = layer;
            await g1.layer.save();
            await g2.layer.save();
          });
        });

        try {
          for (final viewport in const [Size(320, 568), Size(900, 425)]) {
            tester.view.physicalSize = viewport;
            tester.view.devicePixelRatio = 1.0;

            final flutterErrors = <FlutterErrorDetails>[];
            final prevOnError = FlutterError.onError;
            FlutterError.onError = (details) {
              flutterErrors.add(details);
            };
            try {
              await tester.pumpWidget(
                MediaQuery(
                  data: MediaQueryData(
                    size: viewport,
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: MaterialApp(
                    theme: AppTheme.dark(),
                    home: Scaffold(
                      body: Builder(
                        builder: (ctx) => TextButton(
                          onPressed: () => showAssignGrenadesToGroupDialog(
                            context: ctx,
                            isar: isar,
                            group: longNameGroup,
                            allGrenades: [g1, g2],
                            useLegacyMarkers: false,
                            setPanelState: null,
                            onSaved: () {},
                          ),
                          child: const Text('打开超长组弹窗'),
                        ),
                      ),
                    ),
                  ),
                ),
              );
              await tester.tap(find.text('打开超长组弹窗'));
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 250));

              final dialog =
                  tester.widget<AlertDialog>(find.byType(AlertDialog));
              expect(dialog.scrollable, isFalse);
              final titleText = tester.widget<Text>(
                find.textContaining('分类投掷点到'),
              );
              expect(titleText.maxLines, 1);
              expect(flutterErrors, isEmpty);
              expect(tester.takeException(), isNull);

              await tester.tap(find.text('取消'));
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 250));
            } finally {
              FlutterError.onError = prevOnError;
            }
          }
        } finally {
          await _closeTestIsarSafely(tester, isar, dir);
        }
      },
    );

    testWidgets(
      'R11-1b 快速退出地图 A 并在退场动画内进入地图 B 时，旧 MapScreen.dispose 不会清空地图 B 悬浮窗状态',
      (tester) async {
        addTearDown(tester.view.reset);
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;

        late Directory tempDir;
        late Isar realIsar;
        late GameMap mapA;
        late GameMap mapB;
        late SettingsService settings;
        late OverlayIpcServer ipcServer;
        WebSocket? ws;
        StreamSubscription<dynamic>? wsSub;
        final prevOverlayServer = globalOverlayServer;
        final prevSettings = globalSettingsService;
        final events = <Map<String, dynamic>>[];
        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          SettingsService.debugIsDesktopOverride = true;
          tempDir = await Directory.systemTemp.createTemp('gh_r11_1b_');
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
            pathChannel,
            (call) async => tempDir.path,
          );
          realIsar = await _openTestIsar(
            tempDir,
            'r11_1b_${DateTime.now().microsecondsSinceEpoch}',
          );
          settings = SettingsService();
          await settings.init();
          ipcServer = OverlayIpcServer(
            isar: realIsar,
            settingsService: settings,
          );
          final info = await ipcServer.startServerForTesting();
          ws = await WebSocket.connect(
            'ws://127.0.0.1:${info.port}/?token=${info.token}',
          );
          wsSub = ws!.listen((raw) {
            if (raw is! String) return;
            final decoded = jsonDecode(raw);
            if (decoded is Map<String, dynamic>) {
              events.add(decoded);
            }
          });
          final deadline = DateTime.now().add(const Duration(seconds: 2));
          while (!events.any((e) => e['cmd'] == 'init')) {
            if (DateTime.now().isAfter(deadline)) break;
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }

          await realIsar.writeTxn(() async {
            mapA = GameMap(name: 'Mirage', backgroundPath: '');
            final layerA =
                MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            mapB = GameMap(name: 'Inferno', backgroundPath: '');
            final layerB =
                MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await realIsar.gameMaps.putAll([mapA, mapB]);
            await realIsar.mapLayers.putAll([layerA, layerB]);
            layerA.map.value = mapA;
            layerB.map.value = mapB;
            await layerA.map.save();
            await layerB.map.save();
            mapA.layers.add(layerA);
            mapB.layers.add(layerB);
            await mapA.layers.save();
            await mapB.layers.save();
          });
          await TagService(realIsar).initializeSystemTags(mapA.id, mapA.name);
          await TagService(realIsar).initializeSystemTags(mapB.id, mapB.name);
        });

        globalOverlayServer = ipcServer;
        globalSettingsService = settings;
        addTearDown(() {
          globalOverlayServer = prevOverlayServer;
          globalSettingsService = prevSettings;
          SettingsService.debugIsDesktopOverride = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
        });

        Future<void> pumpAndSyncEvents(
          bool Function() predicate, {
          String reason = '等待悬浮窗事件超时',
        }) async {
          for (var i = 0; i < 60 && !predicate(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 15));
          }
          expect(predicate(), isTrue, reason: reason);
        }

        try {
          late NavigatorState navigator;
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(realIsar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: Builder(
                  builder: (ctx) {
                    navigator = Navigator.of(ctx);
                    return const Scaffold(body: Text('HomePlaceholder'));
                  },
                ),
              ),
            ),
          );
          await tester.pump();

          navigator.push(
            MaterialPageRoute<void>(
              builder: (_) => MapScreen(gameMap: mapA),
            ),
          );
          await tester.pump();
          await tester.pumpAndSettle();
          await pumpAndSyncEvents(
            () => events.any(
              (e) =>
                  e['cmd'] == 'set_map_snapshot' &&
                  (e['args'] as Map?)?['mapName'] == 'Mirage',
            ),
            reason: '应先同步地图 A 快照',
          );

          // 退场动画进行到 100ms 时尚未 dispose MapScreen(A)，立即进入地图 B
          navigator.pop();
          await tester.pump(const Duration(milliseconds: 100));
          navigator.push(
            MaterialPageRoute<void>(
              builder: (_) => MapScreen(gameMap: mapB),
            ),
          );
          await tester.pump();
          await tester.pumpAndSettle();

          await pumpAndSyncEvents(
            () => events.any(
              (e) =>
                  e['cmd'] == 'set_map_snapshot' &&
                  (e['args'] as Map?)?['mapName'] == 'Inferno',
            ),
            reason: '应同步切换至地图 B 快照',
          );
          // 等到旧 MapScreen(A) 完整退场 dispose 后，绝不可发出 clear_map
          expect(events.where((e) => e['cmd'] == 'clear_map'), isEmpty);
          final snapshots =
              events.where((e) => e['cmd'] == 'set_map_snapshot').toList();
          expect((snapshots.last['args'] as Map?)?['mapName'], 'Inferno');

          // 真正离开地图 B 后再由其自身 owner 清空悬浮窗激活地图
          navigator.pop();
          await tester.pumpAndSettle();
          await pumpAndSyncEvents(
            () => events.where((e) => e['cmd'] == 'clear_map').length == 1,
            reason: '离开最后一个地图页后应清空悬浮窗激活地图',
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.runAsync(() async {
            await wsSub?.cancel();
            await ws?.close().catchError((Object _) {});
            await ipcServer.dispose();
          });
          await _closeTestIsarSafely(tester, realIsar, tempDir);
        }
      },
    );

    testWidgets(
      'R12-1 路由退场动画期间跨地图切换隔离全局筛选 Provider、校验标签 mapId 归属并屏蔽退场监听污染悬浮窗',
      (tester) async {
        addTearDown(tester.view.reset);
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;

        late Directory tempDir;
        late Isar realIsar;
        late GameMap mapA;
        late GameMap mapB;
        late MapLayer layerB;
        late Tag tagA;
        late Grenade gB;
        late SettingsService settings;
        late OverlayIpcServer ipcServer;
        WebSocket? ws;
        StreamSubscription<dynamic>? wsSub;
        final prevOverlayServer = globalOverlayServer;
        final prevSettings = globalSettingsService;
        final events = <Map<String, dynamic>>[];
        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          SettingsService.debugIsDesktopOverride = true;
          tempDir = await Directory.systemTemp.createTemp('gh_r12_1_');
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
            pathChannel,
            (call) async => tempDir.path,
          );
          realIsar = await _openTestIsar(
            tempDir,
            'r12_1_${DateTime.now().microsecondsSinceEpoch}',
          );
          settings = SettingsService();
          await settings.init();
          ipcServer = OverlayIpcServer(
            isar: realIsar,
            settingsService: settings,
          );
          final info = await ipcServer.startServerForTesting();
          ws = await WebSocket.connect(
            'ws://127.0.0.1:${info.port}/?token=${info.token}',
          );
          wsSub = ws!.listen((raw) {
            if (raw is! String) return;
            final decoded = jsonDecode(raw);
            if (decoded is Map<String, dynamic>) {
              events.add(decoded);
            }
          });
          final deadline = DateTime.now().add(const Duration(seconds: 2));
          while (!events.any((e) => e['cmd'] == 'init')) {
            if (DateTime.now().isAfter(deadline)) break;
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }

          await realIsar.writeTxn(() async {
            mapA = GameMap(name: 'Nuke', backgroundPath: '');
            final layerA0 = MapLayer(name: 'B1', assetPath: '', sortOrder: 0);
            final layerA1 = MapLayer(name: 'F2', assetPath: '', sortOrder: 1);
            mapB = GameMap(name: 'Mirage', backgroundPath: '');
            layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await realIsar.gameMaps.putAll([mapA, mapB]);
            await realIsar.mapLayers.putAll([layerA0, layerA1, layerB]);
            layerA0.map.value = mapA;
            layerA1.map.value = mapA;
            layerB.map.value = mapB;
            await layerA0.map.save();
            await layerA1.map.save();
            await layerB.map.save();
            mapA.layers.addAll([layerA0, layerA1]);
            mapB.layers.add(layerB);
            await mapA.layers.save();
            await mapB.layers.save();

            tagA = Tag(
              name: 'Nuke专属标签',
              colorValue: 0xFFFF9800,
              dimension: TagDimension.custom,
              mapId: mapA.id,
              tagUuid: 'r12-1-tag-a',
            );
            await realIsar.tags.put(tagA);

            final gA = Grenade(
              title: 'Nuke内场烟',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.4,
              yRatio: 0.4,
            );
            gB = Grenade(
              title: 'Mirage过点烟',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.5,
              yRatio: 0.5,
            );
            await realIsar.grenades.putAll([gA, gB]);
            gA.layer.value = layerA1;
            gB.layer.value = layerB;
            await gA.layer.save();
            await gB.layer.save();
            await realIsar.grenadeTags.put(
              GrenadeTag(grenadeId: gA.id, tagId: tagA.id),
            );
          });
          await TagService(realIsar).initializeSystemTags(mapA.id, mapA.name);
          await TagService(realIsar).initializeSystemTags(mapB.id, mapB.name);
        });

        globalOverlayServer = ipcServer;
        globalSettingsService = settings;
        addTearDown(() {
          globalOverlayServer = prevOverlayServer;
          globalSettingsService = prevSettings;
          SettingsService.debugIsDesktopOverride = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
        });

        Future<void> pumpAndSyncEvents(
          bool Function() predicate, {
          String reason = '等待悬浮窗事件超时',
        }) async {
          for (var i = 0; i < 60 && !predicate(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 15));
          }
          expect(predicate(), isTrue, reason: reason);
        }

        try {
          // 校验 loadValidTagIds 对 mapId 归属的精确过滤
          expect(
            await tester.runAsync(
              () => loadValidTagIds(realIsar, {tagA.id}, mapId: mapA.id),
            ),
            {tagA.id},
          );
          expect(
            await tester.runAsync(
              () => loadValidTagIds(realIsar, {tagA.id}, mapId: mapB.id),
            ),
            isEmpty,
          );

          late NavigatorState navigator;
          late WidgetRef rootRef;
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(realIsar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: Consumer(
                  builder: (ctx, ref, _) {
                    rootRef = ref;
                    navigator = Navigator.of(ctx);
                    return const Scaffold(body: Text('HomePlaceholder'));
                  },
                ),
              ),
            ),
          );
          await tester.pump();

          navigator.push(
            MaterialPageRoute<void>(
              builder: (_) => MapScreen(gameMap: mapA),
            ),
          );
          await tester.pump();
          await tester.pumpAndSettle();
          await pumpAndSyncEvents(
            () => events.any(
              (e) =>
                  e['cmd'] == 'set_map_snapshot' &&
                  (e['args'] as Map?)?['mapName'] == 'Nuke',
            ),
          );

          // 在地图 A 激活编辑模式、旧标签与多类过滤条件，并确认双层地图初始处于楼层 1
          expect(rootRef.read(selectedLayerIndexProvider), 1);
          rootRef.read(isEditModeProvider.notifier).state = true;
          rootRef.read(selectedTagIdsProvider.notifier).state = {tagA.id};
          rootRef.read(teamFilterProvider.notifier).state = TeamType.t;
          rootRef.read(onlyFavoritesProvider.notifier).state = true;
          rootRef.read(showSpawnPointsProvider.notifier).state = true;
          await tester.pump();

          // 在退场动画尚未完成时立刻切入单层地图 B
          navigator.pop();
          await tester.pump(const Duration(milliseconds: 100));
          navigator.push(
            MaterialPageRoute<void>(
              builder: (_) => MapScreen(gameMap: mapB),
            ),
          );
          await tester.pump();
          await tester.pumpAndSettle();

          await pumpAndSyncEvents(
            () => events.any(
              (e) =>
                  e['cmd'] == 'set_map_snapshot' &&
                  (e['args'] as Map?)?['mapName'] == 'Mirage',
            ),
          );

          expect(rootRef.read(selectedLayerIndexProvider), 0);
          expect(rootRef.read(isEditModeProvider), isFalse);
          expect(rootRef.read(selectedTagIdsProvider), isEmpty);
          expect(rootRef.read(teamFilterProvider), TeamType.all);
          expect(rootRef.read(onlyFavoritesProvider), isFalse);
          expect(rootRef.read(showSpawnPointsProvider), isFalse);

          // 确认新地图道具可见，且悬浮窗未被退场中的 Nuke 监听覆写
          expect(events.where((e) => e['cmd'] == 'clear_map'), isEmpty);
          final snapshots = events
              .where((e) => e['cmd'] == 'set_map_snapshot')
              .toList(growable: false);
          expect((snapshots.last['args'] as Map?)?['mapName'], 'Mirage');

          final filteredB = await tester.runAsync(
            () => rootRef.read(mapFilteredGrenadesProvider(layerB.id).future),
          );
          expect(filteredB?.map((g) => g.title), contains(gB.title));
          expect(tester.takeException(), isNull);
        } finally {
          await tester.runAsync(() async {
            await wsSub?.cancel();
            await ws?.close().catchError((Object _) {});
            await ipcServer.dispose();
          });
          await _closeTestIsarSafely(tester, realIsar, tempDir);
        }
      },
    );

    testWidgets(
      'R12-3 MapClusterListPanelContent 标题栏在 320x568 padded 1.0x 与 3.0x 下 6 按钮共存时不将分组标题挤成 0 宽',
      (tester) async {
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late MapLayer layer;
        late ImpactGroup group;
        late Grenade grenade;

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          tempDir = await Directory.systemTemp.createTemp('gh_r12_3_');
          isar = await _openTestIsar(
            tempDir,
            'r12_3_${DateTime.now().microsecondsSinceEpoch}',
          );
          await isar.writeTxn(() async {
            final map = GameMap(name: 'Mirage', backgroundPath: '');
            layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();

            group = ImpactGroup(
              name: 'A点高闪',
              type: GrenadeType.flash,
              impactXRatio: 0.5,
              impactYRatio: 0.5,
              layerId: layer.id,
            );
            await isar.impactGroups.put(group);

            grenade = Grenade(
              title: 'A1高闪',
              type: GrenadeType.flash,
              team: TeamType.t,
              xRatio: 0.3,
              yRatio: 0.3,
            )
              ..impactXRatio = 0.5
              ..impactYRatio = 0.5
              ..impactGroupId = group.id;
            await isar.grenades.put(grenade);
            grenade.layer.value = layer;
            await grenade.layer.save();
          });
        });

        try {
          for (final scale in const [1.0, 3.0]) {
            tester.view.physicalSize = const Size(320, 568);
            tester.view.devicePixelRatio = 1.0;

            final flutterErrors = <FlutterErrorDetails>[];
            final prevOnError = FlutterError.onError;
            FlutterError.onError = (details) {
              flutterErrors.add(details);
            };
            try {
              await tester.pumpWidget(
                ProviderScope(
                  overrides: [isarProvider.overrideWithValue(isar)],
                  child: MaterialApp(
                    theme: AppTheme.dark().copyWith(
                      materialTapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    builder: (ctx, child) => MediaQuery(
                      data: MediaQuery.of(ctx).copyWith(
                        size: const Size(320, 568),
                        textScaler: TextScaler.linear(scale),
                      ),
                      child: child!,
                    ),
                    home: Scaffold(
                      body: SizedBox(
                        width: double.infinity,
                        child: MapClusterListPanelContent(
                          cluster: GrenadeCluster(
                            xRatio: 0.5,
                            yRatio: 0.5,
                            grenades: [grenade],
                          ),
                          grenades: [grenade],
                          layerId: layer.id,
                          isEditMode: true,
                          isImpactMode: true,
                          useLegacyMarkers: false,
                          selectedImpactTypeFilter: null,
                          selectedImpactGroupId: group.id,
                          onSelectImpactFilter: (_, __) {},
                          onTapGrenade: (_) {},
                          onStartMoveSingleGrenade: (_) {},
                          onStartMoveSingleGrenadeImpact: (_) {},
                          onClearWallbangLine: (_, __) async {},
                          onOpenImpactAreaDrawing: (_) async {},
                          onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                          onParentRefresh: () {},
                          onDeleteGrenadesInBatch: (_) async {},
                          onStartMoveCluster: () {},
                          onStartMoveImpactCluster: () {},
                          onCreateGrenadeAtCluster: () {},
                          onClosePanel: () {},
                        ),
                      ),
                    ),
                  ),
                ),
              );
              for (var i = 0; i < 20; i++) {
                await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 15)),
                );
                await tester.pump(const Duration(milliseconds: 20));
                if (find.text('A点高闪 (1)').evaluate().isNotEmpty) break;
              }

              expect(find.byIcon(Icons.arrow_back), findsOneWidget);
              expect(find.byTooltip('重命名'), findsOneWidget);
              expect(find.byTooltip('批量删除'), findsOneWidget);
              expect(find.byTooltip('移动爆点'), findsOneWidget);
              expect(find.byTooltip('添加道具'), findsOneWidget);
              expect(find.byIcon(Icons.close), findsOneWidget);

              final titleFinder = find.text('A点高闪 (1)');
              expect(titleFinder, findsOneWidget);
              final titleRect = tester.getRect(titleFinder);
              expect(
                titleRect.width,
                greaterThanOrEqualTo(60.0),
                reason: '${scale}x 下标题栏分组名不应被 6 个按钮挤成 0 宽',
              );
              expect(flutterErrors, isEmpty);
              expect(tester.takeException(), isNull);
            } finally {
              FlutterError.onError = prevOnError;
            }
          }
        } finally {
          await _closeTestIsarSafely(tester, isar, tempDir);
        }
      },
    );

    testWidgets(
      'R13-3 MapImpactTypeSelector 在 320x568 padded 1.0x 与 3.0x 下自定义烟雾分组行标题宽度充足',
      (tester) async {
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late MapLayer layer;
        late ImpactGroup group;
        late Grenade grenade;

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          tempDir = await Directory.systemTemp.createTemp('gh_r13_3_');
          isar = await _openTestIsar(
            tempDir,
            'r13_3_${DateTime.now().microsecondsSinceEpoch}',
          );
          await isar.writeTxn(() async {
            final map = GameMap(name: 'Mirage', backgroundPath: '');
            layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();

            group = ImpactGroup(
              name: 'VIP过点烟分组',
              type: GrenadeType.smoke,
              impactXRatio: 0.5,
              impactYRatio: 0.5,
              layerId: layer.id,
            );
            await isar.impactGroups.put(group);

            grenade = Grenade(
              title: 'B小投掷烟',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.2,
              yRatio: 0.2,
            )
              ..impactXRatio = 0.5
              ..impactYRatio = 0.5
              ..impactGroupId = group.id;
            await isar.grenades.put(grenade);
            grenade.layer.value = layer;
            await grenade.layer.save();
          });
        });

        try {
          for (final scale in const [1.0, 3.0]) {
            tester.view.physicalSize = const Size(320, 568);
            tester.view.devicePixelRatio = 1.0;

            final flutterErrors = <FlutterErrorDetails>[];
            final prevOnError = FlutterError.onError;
            FlutterError.onError = (details) {
              flutterErrors.add(details);
            };
            try {
              await tester.pumpWidget(
                ProviderScope(
                  overrides: [isarProvider.overrideWithValue(isar)],
                  child: MaterialApp(
                    theme: AppTheme.dark().copyWith(
                      materialTapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    builder: (ctx, child) => MediaQuery(
                      data: MediaQuery.of(ctx).copyWith(
                        size: const Size(320, 568),
                        textScaler: TextScaler.linear(scale),
                      ),
                      child: child!,
                    ),
                    home: Scaffold(
                      body: SizedBox(
                        width: double.infinity,
                        height: 220,
                        child: MapImpactTypeSelector(
                          typeGroups: {
                            GrenadeType.smoke: [grenade],
                          },
                          cluster: GrenadeCluster(
                            xRatio: 0.5,
                            yRatio: 0.5,
                            grenades: [grenade],
                          ),
                          layerId: layer.id,
                          isEditMode: true,
                          useLegacyMarkers: false,
                          customGroups: [group],
                          setPanelState: null,
                          onSelectImpactFilter: (_, __) {},
                          onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                          onParentRefresh: () {},
                        ),
                      ),
                    ),
                  ),
                ),
              );
              await tester.pump();

              expect(find.byTooltip('绘制分组爆点范围'), findsOneWidget);
              expect(find.byTooltip('分类投掷点'), findsOneWidget);
              expect(find.byTooltip('删除分组'), findsOneWidget);

              final titleRect = tester.getRect(find.text('VIP过点烟分组'));
              expect(
                titleRect.width,
                greaterThanOrEqualTo(72.0),
                reason: '${scale}x 下自定义分组名称不应被 3 个 padded 按钮挤压至 40px',
              );
              expect(flutterErrors, isEmpty);
              expect(tester.takeException(), isNull);
            } finally {
              FlutterError.onError = prevOnError;
            }
          }
        } finally {
          await _closeTestIsarSafely(tester, isar, tempDir);
        }
      },
    );

    testWidgets(
      'R13-4 MapClusterListPanelContent 列表项尾部在 320x568 padded 3.0x 下穿点道具标题不被挤没',
      (tester) async {
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late MapLayer layer;
        late Grenade wallbang;

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          tempDir = await Directory.systemTemp.createTemp('gh_r13_4_');
          isar = await _openTestIsar(
            tempDir,
            'r13_4_${DateTime.now().microsecondsSinceEpoch}',
          );
          await isar.writeTxn(() async {
            final map = GameMap(name: 'Mirage', backgroundPath: '');
            layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();

            wallbang = Grenade(
              title: 'VIP木门穿点',
              type: GrenadeType.wallbang,
              team: TeamType.t,
              isFavorite: true,
              isNewImport: true,
              xRatio: 0.3,
              yRatio: 0.3,
            )
              ..impactXRatio = 0.45
              ..impactYRatio = 0.45;
            await isar.grenades.put(wallbang);
            wallbang.layer.value = layer;
            await wallbang.layer.save();
          });
        });

        try {
          tester.view.physicalSize = const Size(320, 568);
          tester.view.devicePixelRatio = 1.0;

          final flutterErrors = <FlutterErrorDetails>[];
          final prevOnError = FlutterError.onError;
          FlutterError.onError = (details) {
            flutterErrors.add(details);
          };
          try {
            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isar)],
                child: MaterialApp(
                  theme: AppTheme.dark().copyWith(
                    materialTapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  builder: (ctx, child) => MediaQuery(
                    data: MediaQuery.of(ctx).copyWith(
                      size: const Size(320, 568),
                      textScaler: const TextScaler.linear(3.0),
                    ),
                    child: child!,
                  ),
                  home: Scaffold(
                    body: SizedBox(
                      width: double.infinity,
                      child: MapClusterListPanelContent(
                        cluster: GrenadeCluster(
                          xRatio: 0.3,
                          yRatio: 0.3,
                          grenades: [wallbang],
                        ),
                        grenades: [wallbang],
                        layerId: layer.id,
                        isEditMode: true,
                        isImpactMode: false,
                        useLegacyMarkers: false,
                        selectedImpactTypeFilter: null,
                        selectedImpactGroupId: null,
                        onSelectImpactFilter: (_, __) {},
                        onTapGrenade: (_) {},
                        onStartMoveSingleGrenade: (_) {},
                        onStartMoveSingleGrenadeImpact: (_) {},
                        onClearWallbangLine: (_, __) async {},
                        onOpenImpactAreaDrawing: (_) async {},
                        onOpenGroupImpactAreaDrawing: (_, __, ___) async {},
                        onParentRefresh: () {},
                        onDeleteGrenadesInBatch: (_) async {},
                        onStartMoveCluster: () {},
                        onStartMoveImpactCluster: () {},
                        onCreateGrenadeAtCluster: () {},
                        onClosePanel: () {},
                      ),
                    ),
                  ),
                ),
              ),
            );
            for (var i = 0; i < 20; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 15)),
              );
              await tester.pump(const Duration(milliseconds: 20));
              if (find.text('VIP木门穿点').evaluate().isNotEmpty) break;
            }

            expect(find.byTooltip('修改穿线'), findsOneWidget);
            expect(find.byTooltip('清除穿线'), findsOneWidget);
            expect(find.byTooltip('移动投掷点'), findsOneWidget);

            final itemTitleRect = tester.getRect(find.text('VIP木门穿点'));
            expect(
              itemTitleRect.width,
              greaterThanOrEqualTo(44.0),
              reason: '3.0x padded 下穿点道具列表标题不应被尾部按钮压至 0~8px',
            );
            expect(flutterErrors, isEmpty);
            expect(tester.takeException(), isNull);
          } finally {
            FlutterError.onError = prevOnError;
          }
        } finally {
          await _closeTestIsarSafely(tester, isar, tempDir);
        }
      },
    );

    testWidgets(
      'R14-1 爆点分组重命名、成员调整、爆点描述修改与坐标移动对未来 updatedAt 道具均严格单调递增',
      (tester) async {
        addTearDown(tester.view.reset);
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;

        late Directory tempDir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer;
        late ImpactGroup group;
        late Grenade gGroup;
        late Grenade gSingle;
        final futureBase = DateTime.now().add(const Duration(seconds: 30));

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          tempDir = await Directory.systemTemp.createTemp('gh_r14_1_');
          isar = await _openTestIsar(
            tempDir,
            'r14_1_${DateTime.now().microsecondsSinceEpoch}',
          );
          await isar.writeTxn(() async {
            map = GameMap(name: 'Mirage', backgroundPath: '');
            layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();

            group = ImpactGroup(
              name: '旧分组名',
              type: GrenadeType.smoke,
              impactXRatio: 0.4,
              impactYRatio: 0.4,
              layerId: layer.id,
            );
            await isar.impactGroups.put(group);

            gGroup = Grenade(
              title: '分组烟雾道具',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.2,
              yRatio: 0.2,
              uniqueId: 'r14-1-group',
              updated: futureBase,
            )
              ..impactXRatio = 0.4
              ..impactYRatio = 0.4
              ..impactGroupId = group.id;
            gSingle = Grenade(
              title: '单点移动烟雾',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.65,
              yRatio: 0.65,
              uniqueId: 'r14-1-single',
              updated: futureBase,
            )
              ..description = '旧描述'
              ..impactXRatio = 0.75
              ..impactYRatio = 0.75;
            await isar.grenades.putAll([gGroup, gSingle]);
            gGroup.layer.value = layer;
            gSingle.layer.value = layer;
            await gGroup.layer.save();
            await gSingle.layer.save();
          });
          await TagService(isar).initializeSystemTags(map.id, map.name);
        });

        try {
          // 1) 重命名分组、移出分组成员、重命名单爆点描述均须保持 updatedAt 严格单调递增
          await tester.pumpWidget(
            MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Column(
                    children: [
                      TextButton(
                        onPressed: () => showRenameImpactPointDialog(
                          context: ctx,
                          isar: isar,
                          group: group,
                          onSuccess: () {},
                        ),
                        child: const Text('触发分组改名'),
                      ),
                      TextButton(
                        onPressed: () => showAssignGrenadesToGroupDialog(
                          context: ctx,
                          isar: isar,
                          group: group,
                          allGrenades: [gGroup],
                          useLegacyMarkers: false,
                          setPanelState: null,
                          onSaved: () {},
                        ),
                        child: const Text('触发成员移出'),
                      ),
                      TextButton(
                        onPressed: () => showRenameImpactPointDialog(
                          context: ctx,
                          isar: isar,
                          grenade: gSingle,
                          onSuccess: () {},
                        ),
                        child: const Text('触发单点改名'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );

          await tester.tap(find.text('触发分组改名'));
          await tester.pumpAndSettle();
          await tester.enterText(find.byType(TextField), '新分组名');
          await tester.tap(find.text('保存'));
          await tester.pump();
          for (var i = 0;
              i < 40 && find.byType(AlertDialog).evaluate().isNotEmpty;
              i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 20));
          }
          final afterRename = isar.grenades.getSync(gGroup.id)!;
          expect(
            afterRename.updatedAt.millisecondsSinceEpoch,
            greaterThan(futureBase.millisecondsSinceEpoch),
          );

          await tester.tap(find.text('触发成员移出'));
          await tester.pumpAndSettle();
          await tester.tap(find.byType(CheckboxListTile));
          await tester.pump();
          await tester.tap(find.text('确定'));
          await tester.pump();
          for (var i = 0;
              i < 40 && find.byType(AlertDialog).evaluate().isNotEmpty;
              i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 20));
          }
          final afterAssign = isar.grenades.getSync(gGroup.id)!;
          expect(afterAssign.impactGroupId, isNull);
          expect(
            afterAssign.updatedAt.millisecondsSinceEpoch,
            greaterThan(afterRename.updatedAt.millisecondsSinceEpoch),
          );
          expect(gGroup.updatedAt, afterAssign.updatedAt);

          await tester.tap(find.text('触发单点改名'));
          await tester.pumpAndSettle();
          await tester.enterText(find.byType(TextField), '新单点描述');
          await tester.tap(find.text('保存'));
          await tester.pump();
          for (var i = 0;
              i < 40 && find.byType(AlertDialog).evaluate().isNotEmpty;
              i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 20));
          }
          final afterDesc = isar.grenades.getSync(gSingle.id)!;
          expect(afterDesc.description, '新单点描述');
          expect(
            afterDesc.updatedAt.millisecondsSinceEpoch,
            greaterThan(futureBase.millisecondsSinceEpoch),
          );
          expect(gSingle.updatedAt, afterDesc.updatedAt);

          // 2) 在 MapScreen 编辑模式下移动投掷点，updatedAt 同样严格单调递增
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                isarProvider.overrideWithValue(isar),
                isEditModeProvider.overrideWith((ref) => true),
              ],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: MapScreen(gameMap: map),
              ),
            ),
          );
          await _waitForMapReady(tester, isar: isar);
          await _tapMapAndOpenPanel(
            tester,
            0.65,
            0.65,
            () => find.text('单点移动烟雾').evaluate().isNotEmpty,
          );
          await tester.tap(find.byTooltip('移动投掷点'));
          await tester.pump();
          await _pumpUntil(
            tester,
            () => find.text('点击地图移动道具「单点移动烟雾」').evaluate().isNotEmpty,
          );
          await _tapMapAtRatio(tester, 0.50, 0.50);
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            final current = isar.grenades.getSync(gSingle.id)!;
            if ((current.xRatio - 0.50).abs() < 0.05) break;
          }
          final afterMove = isar.grenades.getSync(gSingle.id)!;
          expect(afterMove.xRatio, closeTo(0.50, 0.05));
          expect(
            afterMove.updatedAt.millisecondsSinceEpoch,
            greaterThan(afterDesc.updatedAt.millisecondsSinceEpoch),
          );
          await tester.pump(const Duration(milliseconds: 100));
          expect(tester.takeException(), isNull);
        } finally {
          await _closeTestIsarSafely(tester, isar, tempDir);
        }
      },
    );

    testWidgets(
      'R15-2 地图页 _updateGrenadeImpactPoint（清除穿线）对未来 updatedAt 道具保持严格单调递增',
      (tester) async {
        addTearDown(tester.view.reset);
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;

        late Directory tempDir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer;
        late Grenade wallbang;
        final futureBase = DateTime.now().add(const Duration(seconds: 30));

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          tempDir = await Directory.systemTemp.createTemp('gh_r15_2_');
          isar = await _openTestIsar(
            tempDir,
            'r15_2_${DateTime.now().microsecondsSinceEpoch}',
          );
          await isar.writeTxn(() async {
            map = GameMap(name: 'Mirage', backgroundPath: '');
            layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();

            wallbang = Grenade(
              title: 'R15穿点测试',
              type: GrenadeType.wallbang,
              team: TeamType.t,
              xRatio: 0.4,
              yRatio: 0.4,
              uniqueId: 'r15-2-wb',
              updated: futureBase,
            )
              ..impactXRatio = 0.55
              ..impactYRatio = 0.55;
            await isar.grenades.put(wallbang);
            wallbang.layer.value = layer;
            await wallbang.layer.save();
          });
          await TagService(isar).initializeSystemTags(map.id, map.name);
        });

        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                isarProvider.overrideWithValue(isar),
                isEditModeProvider.overrideWith((ref) => true),
              ],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: MapScreen(gameMap: map),
              ),
            ),
          );
          await _waitForMapReady(tester, isar: isar);
          await _tapMapAndOpenPanel(
            tester,
            0.4,
            0.4,
            () => find.text('R15穿点测试').evaluate().isNotEmpty,
          );
          await tester.tap(find.byTooltip('清除穿线'));
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            final current = isar.grenades.getSync(wallbang.id)!;
            if (current.impactXRatio == null) break;
          }
          final afterClear = isar.grenades.getSync(wallbang.id)!;
          expect(afterClear.impactXRatio, isNull);
          expect(afterClear.impactYRatio, isNull);
          expect(
            afterClear.updatedAt.millisecondsSinceEpoch,
            greaterThan(futureBase.millisecondsSinceEpoch),
          );
          expect(tester.takeException(), isNull);
        } finally {
          await _closeTestIsarSafely(tester, isar, tempDir);
        }
      },
    );

    testWidgets(
      'R16-1 爆点簇移动时未来 updatedAt 的 ImpactGroup 与组内道具均严格单调递增',
      (tester) async {
        addTearDown(tester.view.reset);
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;

        late Directory tempDir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer;
        late ImpactGroup group;
        late Grenade grenade;
        final futureBase = DateTime.now().add(const Duration(seconds: 30));

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          tempDir = await Directory.systemTemp.createTemp('gh_r16_1_');
          isar = await _openTestIsar(
            tempDir,
            'r16_1_${DateTime.now().microsecondsSinceEpoch}',
          );
          await isar.writeTxn(() async {
            map = GameMap(name: 'Mirage', backgroundPath: '');
            layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();

            group = ImpactGroup(
              name: 'R16包点烟',
              type: GrenadeType.smoke,
              impactXRatio: 0.60,
              impactYRatio: 0.50,
              layerId: layer.id,
              updated: futureBase,
            );
            await isar.impactGroups.put(group);

            grenade = Grenade(
              title: 'R16烟雾测试',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.30,
              yRatio: 0.30,
              uniqueId: 'r16-1-smoke',
              updated: futureBase,
            )
              ..impactXRatio = 0.60
              ..impactYRatio = 0.50
              ..impactGroupId = group.id;
            await isar.grenades.put(grenade);
            grenade.layer.value = layer;
            await grenade.layer.save();
          });
          await TagService(isar).initializeSystemTags(map.id, map.name);
        });

        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                isarProvider.overrideWithValue(isar),
                isEditModeProvider.overrideWith((ref) => true),
              ],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: MapScreen(gameMap: map),
              ),
            ),
          );
          await _waitForMapReady(tester, isar: isar);

          await tester.tap(find.byTooltip('开启爆点浏览模式'));
          await tester.pump();
          await _pumpUntil(
            tester,
            () => find.text('已开启爆点浏览模式').evaluate().isNotEmpty,
          );
          await _dismissShortSnackBar(tester);

          await _tapMapAndOpenPanel(
            tester,
            0.60,
            0.50,
            () => find.text('R16包点烟').evaluate().isNotEmpty,
          );
          await tester.tap(find.text('R16包点烟'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await _pumpUntil(
            tester,
            () => find.byTooltip('移动爆点').evaluate().isNotEmpty,
          );
          await tester.tap(find.byTooltip('移动爆点'));
          await tester.pump();
          await _pumpUntil(
            tester,
            () => find.text('点击地图新位置以移动爆点，或点击取消').evaluate().isNotEmpty,
          );
          await tester.pump(const Duration(milliseconds: 300));

          await _tapMapAtRatio(tester, 0.68, 0.48);
          await _pumpUntil(
            tester,
            () =>
                (isar.impactGroups.getSync(group.id)?.impactXRatio ?? 0) >
                    0.65 &&
                find.text('✓ 爆点已移动').evaluate().isNotEmpty,
          );

          final movedGroup = isar.impactGroups.getSync(group.id)!;
          final movedGrenade = isar.grenades.getSync(grenade.id)!;
          expect(movedGroup.impactXRatio, closeTo(0.68, 0.02));
          expect(movedGroup.impactYRatio, closeTo(0.48, 0.02));
          expect(
            movedGroup.updatedAt.millisecondsSinceEpoch,
            greaterThan(futureBase.millisecondsSinceEpoch),
          );
          expect(
            movedGrenade.updatedAt.millisecondsSinceEpoch,
            greaterThan(futureBase.millisecondsSinceEpoch),
          );
          expect(tester.takeException(), isNull);
        } finally {
          await _closeTestIsarSafely(tester, isar, tempDir);
        }
      },
    );

    testWidgets(
      'R22-3 MapScreen 非中心滚轮缩小后改变窗口尺寸不被重置回 1.0x',
      (tester) async {
        addTearDown(tester.view.reset);
        tester.view.physicalSize = const Size(900, 520);
        tester.view.devicePixelRatio = 1.0;

        late Directory tempDir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer;

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          tempDir = await Directory.systemTemp.createTemp('gh_r22_3_');
          isar = await _openTestIsar(
            tempDir,
            'r22_3_${DateTime.now().microsecondsSinceEpoch}',
          );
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
          await TagService(isar).initializeSystemTags(map.id, map.name);
        });

        final sizeNotifier = ValueNotifier<Size>(const Size(900, 520));
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                isarProvider.overrideWithValue(isar),
                isEditModeProvider.overrideWith((ref) => false),
              ],
              child: ValueListenableBuilder<Size>(
                valueListenable: sizeNotifier,
                builder: (context, viewportSize, child) => MaterialApp(
                  theme: AppTheme.dark(),
                  builder: (ctx, appChild) => MediaQuery(
                    data: MediaQuery.of(ctx).copyWith(
                      size: viewportSize,
                      textScaler: const TextScaler.linear(1.0),
                    ),
                    child: appChild!,
                  ),
                  home: child,
                ),
                child: MapScreen(gameMap: map),
              ),
            ),
          );
          await _waitForMapReady(tester, isar: isar);

          final photoView = tester.widget<PhotoView>(find.byType(PhotoView));
          final controller = photoView.controller! as PhotoViewController;
          final rect = tester.getRect(find.byType(PhotoView));
          final offCenterAnchor =
              rect.topLeft + Offset(rect.width * 0.25, rect.height * 0.25);

          await tester.sendEventToBinding(
            PointerScrollEvent(
              position: offCenterAnchor,
              scrollDelta: const Offset(0, 120),
            ),
          );
          await tester.pump();
          expect(controller.scale!, lessThan(0.95));

          // 缩小窗口触发边界重算，缩放倍率仍应保持缩小状态而不重置回 1.0
          tester.view.physicalSize = const Size(820, 440);
          sizeNotifier.value = const Size(820, 440);
          await tester.pump();
          expect(controller.scale!, lessThan(0.95));
          expect(tester.takeException(), isNull);
        } finally {
          sizeNotifier.dispose();
          await _closeTestIsarSafely(tester, isar, tempDir);
        }
      },
    );

    testWidgets(
      'R23-3 MapScreen 矮屏与移动端 3.0x 字号展开底部面板时预留足够画布避免裁切或重叠悬浮控件',
      (tester) async {
        addTearDown(tester.view.reset);
        final prevSettings = globalSettingsService;
        addTearDown(() => globalSettingsService = prevSettings);

        late Directory tempDir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer1;
        late MapLayer layer2;

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          tempDir = await Directory.systemTemp.createTemp('gh_r23_3_');
          isar = await _openTestIsar(
            tempDir,
            'r23_3_${DateTime.now().microsecondsSinceEpoch}',
          );
          await isar.writeTxn(() async {
            map = GameMap(name: 'Nuke', backgroundPath: '');
            layer1 = MapLayer(name: '二层', assetPath: '', sortOrder: 0);
            layer2 = MapLayer(name: '一层', assetPath: '', sortOrder: 1);
            await isar.gameMaps.put(map);
            await isar.mapLayers.putAll([layer1, layer2]);
            for (final l in [layer1, layer2]) {
              l.map.value = map;
              await l.map.save();
              map.layers.add(l);
            }
            await map.layers.save();
            final grenade = Grenade(
              title: 'R23测试烟',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.60,
              yRatio: 0.50,
              uniqueId: 'r23-3-smoke',
            );
            await isar.grenades.put(grenade);
            grenade.layer.value = layer1;
            await grenade.layer.save();
          });
          await TagService(isar).initializeSystemTags(map.id, map.name);
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = flutterErrors.add;
        try {
          Future<void> pumpViewport(
            Size viewport,
            double textScale, {
            required bool withAllListPanel,
          }) async {
            tester.view.physicalSize = viewport;
            tester.view.devicePixelRatio = 1.0;
            globalSettingsService =
                withAllListPanel ? _ShowMapListSettingsService() : prevSettings;
            await tester.pumpWidget(
              ProviderScope(
                key: UniqueKey(),
                overrides: [
                  isarProvider.overrideWithValue(isar),
                  isEditModeProvider.overrideWith((ref) => false),
                ],
                child: MaterialApp(
                  theme: AppTheme.dark(),
                  builder: (context, child) => MediaQuery(
                    data: MediaQuery.of(context).copyWith(
                      size: viewport,
                      textScaler: TextScaler.linear(textScale),
                    ),
                    child: child!,
                  ),
                  home: MapScreen(gameMap: map),
                ),
              ),
            );
            await _waitForMapReady(tester, isar: isar);
          }

          void verifyOverlayBounds({required bool assertNoVerticalOverlap}) {
            final photoRect = tester.getRect(find.byType(PhotoView));
            final capsulesRect =
                tester.getRect(find.byType(MapCornerToolCapsules));
            final filterRect = tester.getRect(find.byType(MapTopFilterBar));
            expect(capsulesRect.top, greaterThanOrEqualTo(photoRect.top - 0.5));
            expect(
                filterRect.bottom, lessThanOrEqualTo(photoRect.bottom + 0.5));
            if (assertNoVerticalOverlap) {
              expect(
                filterRect.bottom,
                lessThanOrEqualTo(capsulesRect.top + 0.5),
              );
            }
          }

          // 1) 展开 MapAllGrenadesPanel 验证 900x425 @ 1.0x/3.0x 与 320x568 @ 3.0x
          for (final caseItem in const [
            (size: Size(900, 425), scale: 1.0, checkNoOverlap: false),
            (size: Size(900, 425), scale: 3.0, checkNoOverlap: false),
            (size: Size(320, 568), scale: 3.0, checkNoOverlap: true),
          ]) {
            await pumpViewport(
              caseItem.size,
              caseItem.scale,
              withAllListPanel: true,
            );
            expect(find.byType(MapAllGrenadesPanel), findsOneWidget);
            verifyOverlayBounds(
              assertNoVerticalOverlap: caseItem.checkNoOverlap,
            );
          }

          // 2) 点开 MapClusterListPanel 验证 900x425 @ 3.0x 与 320x568 @ 3.0x
          for (final caseItem in const [
            (size: Size(900, 425), scale: 3.0, checkNoOverlap: false),
            (size: Size(320, 568), scale: 3.0, checkNoOverlap: true),
          ]) {
            await pumpViewport(
              caseItem.size,
              caseItem.scale,
              withAllListPanel: false,
            );
            await _tapMapAndOpenPanel(
              tester,
              0.60,
              0.50,
              () => find.byType(MapClusterListPanel).evaluate().isNotEmpty,
            );
            verifyOverlayBounds(
              assertNoVerticalOverlap: caseItem.checkNoOverlap,
            );
          }

          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
          await _closeTestIsarSafely(tester, isar, tempDir);
        }
      },
    );

    testWidgets(
      'R24-1 MapAllGrenadesPanel 受限高度拖拽后一次点击即折叠，移动端 320x568 多层地图 1.0x/1.2x 零重叠',
      (tester) async {
        addTearDown(tester.view.reset);
        final prevSettings = globalSettingsService;
        addTearDown(() => globalSettingsService = prevSettings);

        late Directory tempDir;
        late Isar isar;
        late GameMap singleMap;
        late GameMap multiMap;

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          tempDir = await Directory.systemTemp.createTemp('gh_r24_1_');
          isar = await _openTestIsar(
            tempDir,
            'r24_1_${DateTime.now().microsecondsSinceEpoch}',
          );
          await isar.writeTxn(() async {
            singleMap = GameMap(name: 'Mirage', backgroundPath: '');
            final sLayer =
                MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await isar.gameMaps.put(singleMap);
            await isar.mapLayers.put(sLayer);
            sLayer.map.value = singleMap;
            await sLayer.map.save();
            singleMap.layers.add(sLayer);
            await singleMap.layers.save();
            final sg = Grenade(
              title: 'R24单层烟',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.4,
              yRatio: 0.4,
              uniqueId: 'r24-1-single',
            );
            await isar.grenades.put(sg);
            sg.layer.value = sLayer;
            await sg.layer.save();

            multiMap = GameMap(name: 'Nuke', backgroundPath: '');
            final l1 = MapLayer(name: '二层', assetPath: '', sortOrder: 0);
            final l2 = MapLayer(name: '一层', assetPath: '', sortOrder: 1);
            await isar.gameMaps.put(multiMap);
            await isar.mapLayers.putAll([l1, l2]);
            for (final l in [l1, l2]) {
              l.map.value = multiMap;
              await l.map.save();
              multiMap.layers.add(l);
            }
            await multiMap.layers.save();
            final mg = Grenade(
              title: 'R24双层烟',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.5,
              yRatio: 0.5,
              uniqueId: 'r24-1-multi',
            );
            await isar.grenades.put(mg);
            mg.layer.value = l1;
            await mg.layer.save();
          });
          await TagService(isar)
              .initializeSystemTags(singleMap.id, singleMap.name);
          await TagService(isar)
              .initializeSystemTags(multiMap.id, multiMap.name);
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = flutterErrors.add;
        try {
          globalSettingsService = _ShowMapListSettingsService();

          // 场景 A：900x400 @ 1.0x 单层受限高度（约 171.5px）拖拽后点击一次「折叠列表」即折叠
          tester.view.physicalSize = const Size(900, 400);
          tester.view.devicePixelRatio = 1.0;
          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [
                isarProvider.overrideWithValue(isar),
                isEditModeProvider.overrideWith((ref) => false),
              ],
              child: MaterialApp(
                theme: AppTheme.dark(),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    size: const Size(900, 400),
                    textScaler: const TextScaler.linear(1.0),
                  ),
                  child: child!,
                ),
                home: MapScreen(gameMap: singleMap),
              ),
            ),
          );
          await _waitForMapReady(tester, isar: isar);
          final panelSearchField = find.descendant(
            of: find.byType(MapAllGrenadesPanel),
            matching: find.byType(TextField),
          );
          expect(find.byType(MapAllGrenadesPanel), findsOneWidget);
          expect(panelSearchField, findsOneWidget);

          final panelRectA = tester.getRect(find.byType(MapAllGrenadesPanel));
          await tester.dragFrom(
            Offset(panelRectA.center.dx, panelRectA.top + 8),
            const Offset(0, -10),
          );
          await tester.pumpAndSettle();
          expect(find.byTooltip('折叠列表'), findsOneWidget);

          await tester.tap(find.byTooltip('折叠列表'));
          await tester.pumpAndSettle();
          expect(panelSearchField, findsNothing);
          expect(find.byTooltip('展开列表'), findsOneWidget);

          await tester.tap(find.byTooltip('展开列表'));
          await tester.pumpAndSettle();
          expect(panelSearchField, findsOneWidget);

          // 场景 B：320x568 @ 1.0x（padded）与 1.2x 多层地图默认展开与拉满高度均不重叠
          for (final textScale in const [1.0, 1.2]) {
            tester.view.physicalSize = const Size(320, 568);
            tester.view.devicePixelRatio = 1.0;
            await tester.pumpWidget(
              ProviderScope(
                key: UniqueKey(),
                overrides: [
                  isarProvider.overrideWithValue(isar),
                  isEditModeProvider.overrideWith((ref) => false),
                ],
                child: MaterialApp(
                  theme: AppTheme.dark().copyWith(
                    materialTapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  builder: (context, child) => MediaQuery(
                    data: MediaQuery.of(context).copyWith(
                      size: const Size(320, 568),
                      textScaler: TextScaler.linear(textScale),
                    ),
                    child: child!,
                  ),
                  home: MapScreen(gameMap: multiMap),
                ),
              ),
            );
            await _waitForMapReady(tester, isar: isar);

            void assertBounds() {
              final photoRect = tester.getRect(find.byType(PhotoView));
              final capsulesRect =
                  tester.getRect(find.byType(MapCornerToolCapsules));
              final filterRect = tester.getRect(find.byType(MapTopFilterBar));
              expect(
                capsulesRect.top,
                greaterThanOrEqualTo(photoRect.top - 0.5),
              );
              expect(
                filterRect.bottom,
                lessThanOrEqualTo(capsulesRect.top + 0.5),
              );
            }

            assertBounds();
            final panelRectB = tester.getRect(find.byType(MapAllGrenadesPanel));
            await tester.dragFrom(
              Offset(panelRectB.center.dx, panelRectB.top + 8),
              const Offset(0, -120),
            );
            await tester.pumpAndSettle();
            assertBounds();
          }

          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
          await _closeTestIsarSafely(tester, isar, tempDir);
        }
      },
    );
  });
}

class _R58MapCloseProxyIsar implements Isar {
  final Isar _real;
  bool forceClosed = false;

  _R58MapCloseProxyIsar(this._real);

  @override
  IsarCollection<T> collection<T>() => _real.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) =>
      _real.writeTxn(callback, silent: silent);

  @override
  bool get isOpen => !forceClosed && _real.isOpen;

  @override
  String get name => _real.name;

  @override
  String? get directory => _real.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SelectDeleteDelayedIsar implements Isar {
  final Isar _real;
  final Future<void> Function(GameMap map) onMapLayersLoad;

  _SelectDeleteDelayedIsar(this._real, {required this.onMapLayersLoad});

  @override
  IsarCollection<T> collection<T>() {
    final base = _real.collection<T>();
    if (T == GameMap) {
      return _DelayedGameMapCollection(
        base as IsarCollection<GameMap>,
        onMapLayersLoad: onMapLayersLoad,
      ) as IsarCollection<T>;
    }
    return base;
  }

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) =>
      _real.writeTxn(callback, silent: silent);

  @override
  T writeTxnSync<T>(T Function() callback, {bool silent = false}) =>
      _real.writeTxnSync(callback, silent: silent);

  @override
  bool get isOpen => _real.isOpen;

  @override
  String get name => _real.name;

  @override
  String? get directory => _real.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DelayedGameMapCollection extends IsarCollection<GameMap> {
  final IsarCollection<GameMap> _real;
  final Future<void> Function(GameMap map) onMapLayersLoad;

  _DelayedGameMapCollection(this._real, {required this.onMapLayersLoad});

  @override
  Isar get isar => _real.isar;

  @override
  CollectionSchema<GameMap> get schema => _real.schema;

  @override
  Query<R> buildQuery<R>({
    List<WhereClause> whereClauses = const [],
    bool whereDistinct = false,
    Sort whereSort = Sort.asc,
    FilterOperation? filter,
    List<SortProperty> sortBy = const [],
    List<DistinctProperty> distinctBy = const [],
    int? offset,
    int? limit,
    String? property,
  }) {
    // ignore: experimental_member_use
    final query = _real.buildQuery<R>(
      whereClauses: whereClauses,
      whereDistinct: whereDistinct,
      whereSort: whereSort,
      filter: filter,
      sortBy: sortBy,
      distinctBy: distinctBy,
      offset: offset,
      limit: limit,
      property: property,
    );
    return _DelayedGameMapQuery<R>(query, onMapLayersLoad: onMapLayersLoad);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DelayedGameMapQuery<T> implements Query<T> {
  final Query<T> _real;
  final Future<void> Function(GameMap map) onMapLayersLoad;

  _DelayedGameMapQuery(this._real, {required this.onMapLayersLoad});

  @override
  Isar get isar => _real.isar;

  @override
  Future<List<T>> findAll() async {
    final items = await _real.findAll();
    if (T == GameMap) {
      return items
          .map(
            (e) => _DelayedGameMap(
              e as GameMap,
              onLayersLoad: () => onMapLayersLoad(e),
            ) as T,
          )
          .toList(growable: false);
    }
    return items;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DelayedGameMap implements GameMap {
  final GameMap _real;
  final Future<void> Function() onLayersLoad;
  late final _DelayedMapLayerLinks _delayedLayers =
      _DelayedMapLayerLinks(_real.layers, onLoad: onLayersLoad);

  _DelayedGameMap(this._real, {required this.onLayersLoad});

  @override
  Id get id => _real.id;

  @override
  set id(Id value) => _real.id = value;

  @override
  String get name => _real.name;

  @override
  set name(String value) => _real.name = value;

  @override
  String get backgroundPath => _real.backgroundPath;

  @override
  set backgroundPath(String value) => _real.backgroundPath = value;

  @override
  String get iconPath => _real.iconPath;

  @override
  set iconPath(String value) => _real.iconPath = value;

  @override
  IsarLinks<MapLayer> get layers => _delayedLayers;
}

// ignore: subtype_of_sealed_class
class _DelayedMapLayerLinks implements IsarLinks<MapLayer> {
  final IsarLinks<MapLayer> _real;
  final Future<void> Function() onLoad;

  _DelayedMapLayerLinks(this._real, {required this.onLoad});

  @override
  Future<void> load({bool overrideChanges = true}) async {
    await onLoad();
    await _real.load(overrideChanges: overrideChanges);
  }

  @override
  Iterator<MapLayer> get iterator => _real.iterator;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MapActionGateIsar implements Isar {
  final Isar _real;
  final Future<void> Function()? onWriteTxn;
  final Future<void> Function()? onImpactGroupsFindAll;
  final Future<void> Function()? onGrenadesFindAll;
  final Future<void> Function()? onGrenadeTagsFindAll;
  final bool Function()? shouldReturnNullLayer;

  _MapActionGateIsar(
    this._real, {
    this.onWriteTxn,
    this.onImpactGroupsFindAll,
    this.onGrenadesFindAll,
    this.onGrenadeTagsFindAll,
    this.shouldReturnNullLayer,
  });

  @override
  IsarCollection<T> collection<T>() {
    final base = _real.collection<T>();
    if (T == ImpactGroup && onImpactGroupsFindAll != null) {
      return _GateQueryCollection<T>(base, onFindAll: onImpactGroupsFindAll!);
    }
    if (T == Grenade && onGrenadesFindAll != null) {
      return _GateQueryCollection<T>(base, onFindAll: onGrenadesFindAll!);
    }
    if (T == GrenadeTag && onGrenadeTagsFindAll != null) {
      return _GateQueryCollection<T>(base, onFindAll: onGrenadeTagsFindAll!);
    }
    if (T == MapLayer && shouldReturnNullLayer != null) {
      return _NullableLayerCollection(
        base as IsarCollection<MapLayer>,
        shouldReturnNull: shouldReturnNullLayer!,
      ) as IsarCollection<T>;
    }
    return base;
  }

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) async {
    if (onWriteTxn != null) {
      await onWriteTxn!();
    }
    return _real.writeTxn(callback, silent: silent);
  }

  @override
  T writeTxnSync<T>(T Function() callback, {bool silent = false}) =>
      _real.writeTxnSync(callback, silent: silent);

  @override
  Future<bool> close({bool deleteFromDisk = false}) =>
      _real.close(deleteFromDisk: deleteFromDisk);

  @override
  bool get isOpen => _real.isOpen;

  @override
  String get name => _real.name;

  @override
  String? get directory => _real.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _GateQueryCollection<T> extends IsarCollection<T> {
  final IsarCollection<T> _real;
  final Future<void> Function() onFindAll;

  _GateQueryCollection(this._real, {required this.onFindAll});

  @override
  Isar get isar => _real.isar;

  @override
  CollectionSchema<T> get schema => _real.schema;

  @override
  Query<R> buildQuery<R>({
    List<WhereClause> whereClauses = const [],
    bool whereDistinct = false,
    Sort whereSort = Sort.asc,
    FilterOperation? filter,
    List<SortProperty> sortBy = const [],
    List<DistinctProperty> distinctBy = const [],
    int? offset,
    int? limit,
    String? property,
  }) {
    // ignore: experimental_member_use
    final query = _real.buildQuery<R>(
      whereClauses: whereClauses,
      whereDistinct: whereDistinct,
      whereSort: whereSort,
      filter: filter,
      sortBy: sortBy,
      distinctBy: distinctBy,
      offset: offset,
      limit: limit,
      property: property,
    );
    return _GateQuery<R>(query, onFindAll: onFindAll);
  }

  @override
  Future<T?> get(Id id) => _real.get(id);

  @override
  T? getSync(Id id) => _real.getSync(id);

  @override
  Future<Id> put(T object) => _real.put(object);

  @override
  Id putSync(T object, {bool saveLinks = true}) =>
      _real.putSync(object, saveLinks: saveLinks);

  @override
  Future<bool> delete(Id id) => _real.delete(id);

  @override
  bool deleteSync(Id id) => _real.deleteSync(id);

  @override
  Stream<void> watchLazy({bool fireImmediately = false}) =>
      _real.watchLazy(fireImmediately: fireImmediately);

  @override
  Stream<T?> watchObject(Id id, {bool fireImmediately = false}) =>
      _real.watchObject(id, fireImmediately: fireImmediately);

  @override
  Stream<void> watchObjectLazy(Id id, {bool fireImmediately = false}) =>
      _real.watchObjectLazy(id, fireImmediately: fireImmediately);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _GateQuery<T> implements Query<T> {
  final Query<T> _real;
  final Future<void> Function() onFindAll;

  _GateQuery(this._real, {required this.onFindAll});

  @override
  Isar get isar => _real.isar;

  @override
  Future<List<T>> findAll() async {
    await onFindAll();
    return _real.findAll();
  }

  @override
  List<T> findAllSync() => _real.findAllSync();

  @override
  Future<T?> findFirst() => _real.findFirst();

  @override
  T? findFirstSync() => _real.findFirstSync();

  @override
  Future<int> count() => _real.count();

  @override
  int countSync() => _real.countSync();

  @override
  Future<int> deleteAll() => _real.deleteAll();

  @override
  int deleteAllSync() => _real.deleteAllSync();

  @override
  Stream<List<T>> watch({bool fireImmediately = false}) =>
      _real.watch(fireImmediately: fireImmediately);

  @override
  Stream<void> watchLazy({bool fireImmediately = false}) =>
      _real.watchLazy(fireImmediately: fireImmediately);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NullableLayerCollection extends IsarCollection<MapLayer> {
  final IsarCollection<MapLayer> _real;
  final bool Function() shouldReturnNull;

  _NullableLayerCollection(this._real, {required this.shouldReturnNull});

  @override
  Isar get isar => _real.isar;

  @override
  CollectionSchema<MapLayer> get schema => _real.schema;

  @override
  Future<MapLayer?> get(Id id) async {
    if (shouldReturnNull()) return null;
    return _real.get(id);
  }

  @override
  MapLayer? getSync(Id id) {
    if (shouldReturnNull()) return null;
    return _real.getSync(id);
  }

  @override
  Query<R> buildQuery<R>({
    List<WhereClause> whereClauses = const [],
    bool whereDistinct = false,
    Sort whereSort = Sort.asc,
    FilterOperation? filter,
    List<SortProperty> sortBy = const [],
    List<DistinctProperty> distinctBy = const [],
    int? offset,
    int? limit,
    String? property,
  }) {
    // ignore: experimental_member_use
    return _real.buildQuery<R>(
      whereClauses: whereClauses,
      whereDistinct: whereDistinct,
      whereSort: whereSort,
      filter: filter,
      sortBy: sortBy,
      distinctBy: distinctBy,
      offset: offset,
      limit: limit,
      property: property,
    );
  }

  @override
  Stream<void> watchLazy({bool fireImmediately = false}) =>
      _real.watchLazy(fireImmediately: fireImmediately);

  @override
  Stream<MapLayer?> watchObject(Id id, {bool fireImmediately = false}) =>
      _real.watchObject(id, fireImmediately: fireImmediately);

  @override
  Stream<void> watchObjectLazy(Id id, {bool fireImmediately = false}) =>
      _real.watchObjectLazy(id, fireImmediately: fireImmediately);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ThrowingDeleteFavoriteFolderService extends FavoriteFolderService {
  _ThrowingDeleteFavoriteFolderService(super.isar);

  @override
  Future<void> deleteFolder(
    int folderId,
    FavoriteFolderDeleteStrategy strategy, {
    bool recordSyncTombstone = true,
    bool touchUpdatedAt = true,
  }) async {
    throw StateError('simulated favorite folder delete error');
  }
}

class _JoystickMoveSettingsService extends SettingsService {
  @override
  int getMarkerMoveMode() => 1;
}

class _DragMoveSettingsService extends SettingsService {
  @override
  int getMarkerMoveMode() => 0;
}

class _LongPressCreateJoystickSettingsService extends SettingsService {
  @override
  int getMarkerMoveMode() => 1;

  @override
  int getGrenadeCreateMode() => 1;
}

class _LongPressCreateDragSettingsService extends SettingsService {
  @override
  int getMarkerMoveMode() => 0;

  @override
  int getGrenadeCreateMode() => 1;
}

class _ShowMapListSettingsService extends SettingsService {
  @override
  bool getShowMapGrenadeList() => true;
}

class _TagSheetGateIsar implements Isar {
  final Isar _real;
  final Future<void> Function() onMapAreasFindAll;

  _TagSheetGateIsar(this._real, {required this.onMapAreasFindAll});

  @override
  IsarCollection<T> collection<T>() {
    final base = _real.collection<T>();
    if (T == MapArea) {
      return _GateQueryCollection<T>(base, onFindAll: onMapAreasFindAll);
    }
    return base;
  }

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) =>
      _real.writeTxn(callback, silent: silent);

  @override
  T writeTxnSync<T>(T Function() callback, {bool silent = false}) =>
      _real.writeTxnSync(callback, silent: silent);

  @override
  Future<bool> close({bool deleteFromDisk = false}) =>
      _real.close(deleteFromDisk: deleteFromDisk);

  @override
  bool get isOpen => _real.isOpen;

  @override
  String get name => _real.name;

  @override
  String? get directory => _real.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PushCountingObserver extends NavigatorObserver {
  int pushCount = 0;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    if (previousRoute != null) {
      pushCount++;
    }
  }
}

class _GatedLayerIsar implements Isar {
  final Isar _real;
  final Future<void> Function() onMapLayerGet;

  _GatedLayerIsar(this._real, {required this.onMapLayerGet});

  @override
  IsarCollection<T> collection<T>() {
    final base = _real.collection<T>();
    if (T == MapLayer) {
      return _GatedLayerCollection(
        base as IsarCollection<MapLayer>,
        onGet: onMapLayerGet,
      ) as IsarCollection<T>;
    }
    return base;
  }

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) =>
      _real.writeTxn(callback, silent: silent);

  @override
  T writeTxnSync<T>(T Function() callback, {bool silent = false}) =>
      _real.writeTxnSync(callback, silent: silent);

  @override
  bool get isOpen => _real.isOpen;

  @override
  String get name => _real.name;

  @override
  String? get directory => _real.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _GatedLayerCollection extends IsarCollection<MapLayer> {
  final IsarCollection<MapLayer> _real;
  final Future<void> Function() onGet;

  _GatedLayerCollection(this._real, {required this.onGet});

  @override
  Isar get isar => _real.isar;

  @override
  CollectionSchema<MapLayer> get schema => _real.schema;

  @override
  Future<MapLayer?> get(Id id) async {
    await onGet();
    return _real.get(id);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _GatedInMemorySharedPreferencesStore
    extends InMemorySharedPreferencesStore {
  Future<void> Function()? onGetAll;

  _GatedInMemorySharedPreferencesStore(super.data) : super.withData();

  @override
  Future<Map<String, Object>> getAllWithParameters(
    GetAllParameters parameters,
  ) async {
    await onGetAll?.call();
    return super.getAllWithParameters(parameters);
  }
}

class _ControllableOpenIsar implements Isar {
  final Isar _real;
  final bool Function() isOpenOverride;
  final VoidCallback onWriteTxnCalled;
  final VoidCallback? onWriteTxnSyncCalled;
  final Future<void> Function()? onBeforeWriteTxn;

  _ControllableOpenIsar(
    this._real, {
    required this.isOpenOverride,
    required this.onWriteTxnCalled,
    this.onWriteTxnSyncCalled,
    this.onBeforeWriteTxn,
  });

  @override
  IsarCollection<T> collection<T>() => _real.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) async {
    onWriteTxnCalled();
    if (onBeforeWriteTxn != null) {
      await onBeforeWriteTxn!();
    }
    return _real.writeTxn(callback, silent: silent);
  }

  @override
  T writeTxnSync<T>(T Function() callback, {bool silent = false}) {
    onWriteTxnSyncCalled?.call();
    return _real.writeTxnSync(callback, silent: silent);
  }

  @override
  bool get isOpen => isOpenOverride();

  @override
  String get name => _real.name;

  @override
  String? get directory => _real.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _GatedFavoriteFolderService extends FavoriteFolderService {
  final Future<void> Function()? onCreateGate;
  final Future<void> Function()? onRenameGate;

  _GatedFavoriteFolderService(
    super.isar, {
    this.onCreateGate,
    this.onRenameGate,
  });

  @override
  Future<FavoriteFolder> createFolder(
    int mapId,
    String name, {
    DateTime? timestamp,
  }) async {
    await onCreateGate?.call();
    return super.createFolder(mapId, name, timestamp: timestamp);
  }

  @override
  Future<void> renameFolder(int folderId, String newName) async {
    await onRenameGate?.call();
    return super.renameFolder(folderId, newName);
  }
}

class _R25FavoriteFolderService extends FavoriteFolderService {
  final Future<void> Function()? onCreateGate;
  final Future<void> Function()? onRenameGate;
  final Future<void> Function()? onDeleteGate;
  final Future<void> Function()? onMoveGate;
  final Future<void> Function()? onSetFavoriteGate;
  final Future<void> Function()? onGetFoldersByMapGate;
  final Stream<List<FolderWithGrenades>>? Function(int mapId)? watchOverride;

  _R25FavoriteFolderService(
    super.isar, {
    this.onCreateGate,
    this.onRenameGate,
    this.onDeleteGate,
    this.onMoveGate,
    this.onSetFavoriteGate,
    this.onGetFoldersByMapGate,
    this.watchOverride,
  });

  @override
  Future<List<FavoriteFolder>> getFoldersByMap(int mapId) async {
    await onGetFoldersByMapGate?.call();
    return super.getFoldersByMap(mapId);
  }

  @override
  Stream<List<FolderWithGrenades>> watchMapFavorites(int mapId) {
    final override = watchOverride?.call(mapId);
    if (override != null) return override;
    return super.watchMapFavorites(mapId);
  }

  @override
  Future<FavoriteFolder> createFolder(
    int mapId,
    String name, {
    DateTime? timestamp,
  }) async {
    await onCreateGate?.call();
    return super.createFolder(mapId, name, timestamp: timestamp);
  }

  @override
  Future<void> renameFolder(int folderId, String newName) async {
    await onRenameGate?.call();
    return super.renameFolder(folderId, newName);
  }

  @override
  Future<void> deleteFolder(
    int folderId,
    FavoriteFolderDeleteStrategy strategy, {
    bool recordSyncTombstone = true,
    bool touchUpdatedAt = true,
  }) async {
    await onDeleteGate?.call();
    return super.deleteFolder(
      folderId,
      strategy,
      recordSyncTombstone: recordSyncTombstone,
      touchUpdatedAt: touchUpdatedAt,
    );
  }

  @override
  Future<void> moveFavorite(int grenadeId, int targetFolderId) async {
    await onMoveGate?.call();
    return super.moveFavorite(grenadeId, targetFolderId);
  }

  @override
  Future<void> setFavorite(
    int grenadeId, {
    required bool favorite,
    int? folderId,
  }) async {
    await onSetFavoriteGate?.call();
    return super.setFavorite(
      grenadeId,
      favorite: favorite,
      folderId: folderId,
    );
  }
}

class _ThrowingSetPrefsStore extends InMemorySharedPreferencesStore {
  bool throwOnSetValue = false;

  _ThrowingSetPrefsStore(super.data) : super.withData();

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (throwOnSetValue) {
      throw StateError('simulated prefs setValue error');
    }
    return super.setValue(valueType, key, value);
  }
}
