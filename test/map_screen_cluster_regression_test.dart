import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/map/map_canvas_overlays.dart';
import 'package:grenade_helper/screens/map/map_cluster_and_impact_dialogs.dart';
import 'package:grenade_helper/screens/map/map_clustering.dart';
import 'package:grenade_helper/screens/map/map_markers_and_lines.dart';
import 'package:grenade_helper/screens/map/map_painters.dart';
import 'package:grenade_helper/screens/map_screen.dart';
import 'package:grenade_helper/theme/app_design_system.dart';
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

      Offset ratioToMapGlobal(double xRatio, double yRatio) {
        final stackBox = tester.renderObject<RenderBox>(
          find.descendant(
            of: find.byType(PhotoView),
            matching:
                find.byWidgetPredicate((w) => w is Stack && w.key is GlobalKey),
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

        await tester.tapAt(ratioToMapGlobal(0.30, 0.40));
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
        final cluster2Pos = ratioToMapGlobal(0.70, 0.45);
        final dragTargetPos = ratioToMapGlobal(0.85, 0.65);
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
  });
}
