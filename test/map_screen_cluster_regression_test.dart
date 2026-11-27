import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/bootstrap/app_globals.dart'
    show globalSettingsService;
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/area_draw/area_draw_models.dart';
import 'package:grenade_helper/screens/area_draw_screen.dart';
import 'package:grenade_helper/screens/export_select/export_select_views.dart';
import 'package:grenade_helper/screens/grenade_detail_screen.dart';
import 'package:grenade_helper/screens/grenade_select_delete_screen.dart';
import 'package:grenade_helper/screens/impact_picker/impact_picker_painters.dart'
    as impact_picker;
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
import 'package:grenade_helper/screens/map_screen.dart';
import 'package:grenade_helper/services/data/package_sync_helpers.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/media_handle_service.dart';
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:grenade_helper/theme/app_design_system.dart';
import 'package:grenade_helper/widgets/grenade_type_icon.dart';
import 'package:grenade_helper/widgets/joystick/joystick_pad.dart';
import 'package:grenade_helper/widgets/joystick_widget.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:photo_view/photo_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
  for (var i = 0; i < 60; i++) {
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
        impactXRatio: 0.25,
        impactYRatio: 0.25,
      );
      final exactBoundary = _makeGrenade(
        id: 2,
        xRatio: 0.375,
        yRatio: 0.25,
        impactXRatio: 0.375,
        impactYRatio: 0.25,
      );
      final farAway = _makeGrenade(
        id: 3,
        xRatio: 0.75,
        yRatio: 0.75,
        impactXRatio: 0.75,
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
          () => isar.grenades.getSync(g1.id)?.impactGroupId == null,
        );
        expect(isar.grenades.getSync(g1.id)!.impactXRatio, closeTo(0.35, 0.02));
        expect(isar.grenades.getSync(g2.id)!.impactGroupId, group.id);
        await _dismissShortSnackBar(tester);

        // 关闭自动重选面板后进入二号烟详情页清空爆点并验证清空 impactGroupId
        await _pumpUntil(
          tester,
          () => find.byType(MapClusterListPanel).evaluate().isNotEmpty,
        );
        await tester.tap(
          find.descendant(
            of: find.byType(MapClusterListPanel),
            matching: find.byIcon(Icons.close),
          ),
        );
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
  final bool Function()? shouldReturnNullLayer;

  _MapActionGateIsar(
    this._real, {
    this.onWriteTxn,
    this.onImpactGroupsFindAll,
    this.shouldReturnNullLayer,
  });

  @override
  IsarCollection<T> collection<T>() {
    final base = _real.collection<T>();
    if (T == ImpactGroup && onImpactGroupsFindAll != null) {
      return _GateQueryCollection<T>(base, onFindAll: onImpactGroupsFindAll!);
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

class _ShowMapListSettingsService extends SettingsService {
  @override
  bool getShowMapGrenadeList() => true;
}
