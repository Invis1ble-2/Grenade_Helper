import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/area_auto_tag/area_scope_painter.dart';
import 'package:grenade_helper/screens/area_draw/area_draw_models.dart';
import 'package:grenade_helper/screens/area_draw/area_stroke_painter.dart';
import 'package:grenade_helper/screens/area_draw_screen.dart';
import 'package:grenade_helper/screens/default_area_tag_dev_editor_screen.dart';
import 'package:grenade_helper/screens/tag_manager/tag_manager_dialogs.dart';
import 'package:grenade_helper/services/area/area_geometry.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/tag/system_tag_ensurer.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _initIsarCoreForUiTest() async {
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

Future<void> _closeAndDeleteDir(Directory dir, Isar isar) async {
  if (isar.isOpen) {
    await isar.close();
  }
  // Windows libmdbx 释放 .isar-lck 存在短暂异步延迟
  for (var i = 0; i < 15; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    if (!await dir.exists()) return;
    final hasLock = await dir
        .list(recursive: true, followLinks: false)
        .any((e) => e.path.endsWith('.isar-lck') || e.path.endsWith('.tmp'));
    if (!hasLock) break;
  }
  await Future<void>.delayed(const Duration(milliseconds: 30));
  if (await dir.exists()) {
    await dir.delete(recursive: true);
  }
}

Future<void> _pumpUntilSettledSafely(
  WidgetTester tester, {
  int frames = 20,
  int extraFramesAfterMatch = 14,
  bool Function()? until,
}) async {
  for (var i = 0; i < frames; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 25));
    if (until != null && until()) break;
  }
  for (var i = 0; i < extraFramesAfterMatch; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 25));
  }
}

void main() {
  setUpAll(() async {
    await _initIsarCoreForUiTest();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('showDeleteTagConfirmDialog 移除复选框并保持返回 Map 契约', (tester) async {
    final tag = Tag(
      tagUuid: 'dlg-tag-uuid-1',
      name: '中路区域',
      colorValue: 0xFF4CAF50,
      dimension: TagDimension.area,
      mapId: 1,
    );
    Map<String, dynamic>? resultWithAreas;
    Map<String, dynamic>? resultNoAreas;

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Column(
              children: [
                ElevatedButton(
                  onPressed: () async {
                    resultWithAreas =
                        await showDeleteTagConfirmDialog(context, tag, 2);
                  },
                  child: const Text('删有关联'),
                ),
                ElevatedButton(
                  onPressed: () async {
                    resultNoAreas =
                        await showDeleteTagConfirmDialog(context, tag, 0);
                  },
                  child: const Text('删无关联'),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('删有关联'));
    await tester.pumpAndSettle();
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(find.textContaining('关联的 2 条区域数据也将一并删除'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(
      resultWithAreas,
      equals({'confirm': true, 'deleteRelatedAreas': true}),
    );

    await tester.tap(find.text('删无关联'));
    await tester.pumpAndSettle();
    expect(find.byType(CheckboxListTile), findsNothing);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(
      resultNoAreas,
      equals({'confirm': true, 'deleteRelatedAreas': false}),
    );
  });

  testWidgets('DefaultAreaTagDevEditorScreen 空层提示保护且进入绘制传 lockName: true',
      (tester) async {
    tester.view.physicalSize = const Size(1800, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    late Directory dir;
    late Isar isar;
    late GameMap emptyMap;
    late GameMap normalMap;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('gh_dev_editor_ui_');
      isar = await _openTestIsar(
        dir,
        'dev_editor_ui_${DateTime.now().microsecondsSinceEpoch}',
      );
      emptyMap = GameMap(name: 'EmptyLayerMap', backgroundPath: '');
      normalMap = GameMap(name: 'CustomLayerMap', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.writeTxn(() async {
        await isar.gameMaps.putAll([emptyMap, normalMap]);
        await isar.mapLayers.put(layer);
        layer.map.value = normalMap;
        await layer.map.save();
        normalMap.layers.add(layer);
        await normalMap.layers.save();
        await isar.tags.put(
          Tag(
            tagUuid: 'dev-editor-sys-area-1',
            name: '预设区A',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            isSystem: true,
            mapId: normalMap.id,
          ),
        );
      });
    });
    addTearDown(() async {
      await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
    });

    // 1) 无楼层地图显示安全空层保护提示
    await tester.pumpWidget(
      ProviderScope(
        overrides: [isarProvider.overrideWithValue(isar)],
        child: MaterialApp(
          home: DefaultAreaTagDevEditorScreen(gameMap: emptyMap),
        ),
      ),
    );
    await _pumpUntilSettledSafely(
      tester,
      until: () => find.text('当前地图没有楼层数据，无法编辑').evaluate().isNotEmpty,
    );
    expect(find.text('当前地图没有楼层数据，无法编辑'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    // 2) 正常楼层打开绘制页应锁定标签名（传 lockName: true）
    await tester.pumpWidget(
      ProviderScope(
        overrides: [isarProvider.overrideWithValue(isar)],
        child: MaterialApp(
          home: DefaultAreaTagDevEditorScreen(
            key: const ValueKey('dev-editor-normal'),
            gameMap: normalMap,
          ),
        ),
      ),
    );
    await _pumpUntilSettledSafely(
      tester,
      until: () => find.text('预设区A').evaluate().isNotEmpty,
    );
    expect(find.text('预设区A'), findsOneWidget);

    await tester.tap(find.byTooltip('新建区域数据').first);
    await _pumpUntilSettledSafely(
      tester,
      until: () => find.text('绑定标签：预设区A').evaluate().isNotEmpty,
    );
    expect(find.byType(AreaDrawScreen), findsOneWidget);
    expect(find.text('绑定标签：预设区A'), findsOneWidget);
    expect(find.widgetWithText(TextField, '区域名称'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('AreaDrawScreen 排除纯橡皮擦无效笔画（爆点模式返回 null，区域模式提示绘制）',
      (tester) async {
    tester.view.physicalSize = const Size(1800, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    late Directory dir;
    late Isar isar;
    late GameMap map;
    late MapLayer layer;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('gh_draw_eraser_');
      isar = await _openTestIsar(
        dir,
        'draw_eraser_${DateTime.now().microsecondsSinceEpoch}',
      );
      map = GameMap(name: 'Mirage', backgroundPath: '');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();
      });
    });
    addTearDown(() async {
      await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
    });

    // 1) 爆点模式：只画纯橡皮擦笔画后保存应返回 {'strokes': null}
    Map<String, dynamic>? impactResult;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [isarProvider.overrideWithValue(isar)],
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  impactResult = await Navigator.push<Map<String, dynamic>>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => AreaDrawScreen.impactArea(layer: layer),
                    ),
                  );
                },
                child: const Text('打开爆点绘制'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开爆点绘制'));
    await _pumpUntilSettledSafely(
      tester,
      until: () => find.text('橡皮').evaluate().isNotEmpty,
    );
    await tester.tap(find.text('橡皮'));
    await tester.pump();
    await tester.dragFrom(const Offset(500, 350), const Offset(80, 60));
    await tester.pump();
    await tester.ensureVisible(find.text('保存'));
    await tester.pump();
    await tester.tap(find.text('保存'));
    await _pumpUntilSettledSafely(
      tester,
      until: () => impactResult != null,
    );
    expect(impactResult, isNotNull);
    expect(impactResult!.containsKey('strokes'), isTrue);
    expect(impactResult!['strokes'], isNull);

    // 2) 区域模式：输入区域名称但仅用橡皮擦绘制，保存应提示请绘制区域范围且不写库
    await tester.pumpWidget(
      ProviderScope(
        overrides: [isarProvider.overrideWithValue(isar)],
        child: MaterialApp(
          home: AreaDrawScreen(gameMap: map, layer: layer),
        ),
      ),
    );
    await _pumpUntilSettledSafely(
      tester,
      until: () => find.text('橡皮').evaluate().isNotEmpty,
    );
    await tester.enterText(find.byType(TextField).first, '纯橡皮擦区');
    await tester.tap(find.text('橡皮'));
    await tester.pump();
    await tester.dragFrom(const Offset(500, 350), const Offset(80, 60));
    await tester.pump();
    await tester.ensureVisible(find.text('保存'));
    await tester.pump();
    await tester.tap(find.text('保存'));
    await _pumpUntilSettledSafely(
      tester,
      until: () => find.text('请绘制区域范围').evaluate().isNotEmpty,
    );
    expect(find.text('请绘制区域范围'), findsOneWidget);
    expect(isar.mapAreas.where().findAllSync(), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await _pumpUntilSettledSafely(tester, frames: 4, extraFramesAfterMatch: 2);
  });

  testWidgets('AreaDrawScreen 多楼层先删清空旧层并记原系统 UUID 墓碑，再降级复用新 tagId 更新其余楼层',
      (tester) async {
    tester.view.physicalSize = const Size(1800, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    late Directory dir;
    late Isar isar;
    late GameMap map;
    late MapLayer layerUp;
    late MapLayer layerDown;
    late Tag sysTag;
    late MapArea areaUp;
    late MapArea areaDown;
    const oldSysUuid = 'multi-layer-sys-uuid-1';

    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('gh_draw_multi_order_');
      isar = await _openTestIsar(
        dir,
        'draw_multi_order_${DateTime.now().microsecondsSinceEpoch}',
      );
      final now = DateTime(2026, 11, 25, 10);
      map = GameMap(name: 'Vertigo', backgroundPath: '');
      layerUp = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
      layerDown = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([layerUp, layerDown]);
        layerUp.map.value = map;
        layerDown.map.value = map;
        await layerUp.map.save();
        await layerDown.map.save();
        map.layers.addAll([layerUp, layerDown]);
        await map.layers.save();
        sysTag = Tag(
          tagUuid: oldSysUuid,
          name: '多楼层预设区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
          updated: now,
        );
        await isar.tags.put(sysTag);
        areaUp = MapArea(
          name: '多楼层预设区',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":false,"points":[{"x":0.3,"y":0.3}],"brushSize":0.05}]',
          mapId: map.id,
          layerId: layerUp.id,
          tagId: sysTag.id,
          createdAt: now,
          updated: now,
        );
        areaDown = MapArea(
          name: '多楼层预设区',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":false,"points":[{"x":0.6,"y":0.6}],"brushSize":0.05}]',
          mapId: map.id,
          layerId: layerDown.id,
          tagId: sysTag.id,
          createdAt: now,
          updated: now,
        );
        await isar.mapAreas.putAll([areaUp, areaDown]);
      });
    });
    addTearDown(() async {
      await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
    });

    var saveFinished = false;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [isarProvider.overrideWithValue(isar)],
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  final ok = await Navigator.push<bool>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => AreaDrawScreen(
                        gameMap: map,
                        layer: layerUp,
                        area: areaUp,
                        existingTagId: sysTag.id,
                      ),
                    ),
                  );
                  saveFinished = ok == true;
                },
                child: const Text('打开编辑'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开编辑'));
    await _pumpUntilSettledSafely(
      tester,
      until: () => find.byTooltip('清除').evaluate().isNotEmpty,
    );

    // 清空 Upper 楼层笔画并修改名称触发系统标签降级
    await tester.tap(find.byTooltip('清除'));
    await tester.pump();
    await tester.enterText(find.byType(TextField).first, '改名降级多楼层区');
    await tester.pump();
    await tester.ensureVisible(find.text('保存'));
    await tester.pump();
    await tester.tap(find.text('保存'));
    for (var i = 0; i < 60 && !saveFinished; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 25));
    }
    expect(saveFinished, isTrue);
    await _pumpUntilSettledSafely(tester, frames: 4, extraFramesAfterMatch: 10);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    expect(isar.mapAreas.getSync(areaUp.id), isNull);
    final remainingAreaDown = isar.mapAreas.getSync(areaDown.id);
    expect(remainingAreaDown, isNotNull);
    expect(remainingAreaDown!.name, '改名降级多楼层区');

    final updatedTag = isar.tags.getSync(remainingAreaDown.tagId);
    expect(updatedTag, isNotNull);
    expect(updatedTag!.isSystem, isFalse);
    expect(updatedTag.tagUuid, isNot(oldSysUuid));
    expect(updatedTag.name, '改名降级多楼层区');

    // 先删 Upper 旧层须用原系统 UUID 记录删除黑名单与区域墓碑
    final deletedKeys = await tester.runAsync(
      () => SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(map.id),
    );
    expect(deletedKeys, contains('$oldSysUuid|upper'));
    final tombstones = await tester.runAsync(
      () => LanSyncLocalStore().loadEntityTombstones(),
    );
    expect(
      tombstones!.values.any(
        (e) =>
            e.entityType == LanSyncEntityTombstoneType.area &&
            e.entityKey == '$oldSysUuid|upper',
      ),
      isTrue,
    );
  });

  test('AreaStrokePainter 与 AreaScopePainter 不渲染小于 3 点 isShape 退化多边形',
      () async {
    Future<bool> hasPaintedPixels(CustomPainter painter) async {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      painter.paint(canvas, const Size(64, 64));
      final picture = recorder.endRecording();
      final image = await picture.toImage(64, 64);
      try {
        final bytes =
            await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (bytes == null) return false;
        final data = bytes.buffer.asUint8List();
        for (final v in data) {
          if (v != 0) return true;
        }
        return false;
      } finally {
        image.dispose();
        picture.dispose();
      }
    }

    const drawBounds = (width: 64.0, height: 64.0, offsetX: 0.0, offsetY: 0.0);
    const scopeBounds = (width: 64.0, height: 64.0, offsetX: 0.0, offsetY: 0.0);

    // 1) AreaStrokePainter 对 1 点和 2 点 isShape 多边形零像素输出，3 点正常绘制
    final degenerateStrokePainter = AreaStrokePainter(
      strokes: const [
        DrawStroke(
          points: [Offset(0.5, 0.5)],
          widthRatio: 0.02,
          isEraser: false,
          isShape: true,
        ),
        DrawStroke(
          points: [Offset(0.2, 0.2), Offset(0.8, 0.8)],
          widthRatio: 0.02,
          isEraser: false,
          isShape: true,
        ),
      ],
      currentStroke: const [],
      currentStrokeWidthRatio: 0.02,
      currentIsEraser: false,
      currentIsSquare: false,
      penPoints: const [],
      color: Colors.green,
      opacity: 0.5,
      imageBounds: drawBounds,
      markerScale: 1.0,
    );
    expect(await hasPaintedPixels(degenerateStrokePainter), isFalse);

    final validStrokePainter = AreaStrokePainter(
      strokes: const [
        DrawStroke(
          points: [Offset(0.2, 0.2), Offset(0.8, 0.2), Offset(0.5, 0.8)],
          widthRatio: 0.02,
          isEraser: false,
          isShape: true,
        ),
      ],
      currentStroke: const [],
      currentStrokeWidthRatio: 0.02,
      currentIsEraser: false,
      currentIsSquare: false,
      penPoints: const [],
      color: Colors.green,
      opacity: 0.5,
      imageBounds: drawBounds,
      markerScale: 1.0,
    );
    expect(await hasPaintedPixels(validStrokePainter), isTrue);

    // 2) AreaScopePainter 对小于 3 点 isShape 多边形零像素输出，3 点正常绘制
    const degenerateScopePainter = AreaScopePainter(
      strokes: [
        AreaStrokeData(
          points: [Offset(0.5, 0.5)],
          widthRatio: 0.02,
          isEraser: false,
          isShape: true,
        ),
        AreaStrokeData(
          points: [Offset(0.2, 0.2), Offset(0.8, 0.8)],
          widthRatio: 0.02,
          isEraser: false,
          isShape: true,
        ),
      ],
      color: Colors.blue,
      imageBounds: scopeBounds,
    );
    expect(await hasPaintedPixels(degenerateScopePainter), isFalse);

    const validScopePainter = AreaScopePainter(
      strokes: [
        AreaStrokeData(
          points: [Offset(0.2, 0.2), Offset(0.8, 0.2), Offset(0.5, 0.8)],
          widthRatio: 0.02,
          isEraser: false,
          isShape: true,
        ),
      ],
      color: Colors.blue,
      imageBounds: scopeBounds,
    );
    expect(await hasPaintedPixels(validScopePainter), isTrue);
  });

  testWidgets(
      'AreaDrawScreen 名称输入框聚焦 Ctrl+Z 不误撤销画布，layerId == null 全局草稿加载迁移与清理',
      (tester) async {
    tester.view.physicalSize = const Size(1800, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    late Directory dir;
    late Isar isar;
    late GameMap map;
    late MapLayer layerUp;
    late MapLayer layerDown;
    late Tag areaTag;
    late MapArea globalNewest;
    late MapArea globalOlder;

    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('gh_area_global_undo_');
      isar = await _openTestIsar(
        dir,
        'area_global_undo_${DateTime.now().microsecondsSinceEpoch}',
      );
      final now = DateTime.utc(2026, 1, 1);
      map = GameMap(name: 'Mirage', backgroundPath: '');
      layerUp = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
      layerDown = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([layerUp, layerDown]);
        layerUp.map.value = map;
        layerDown.map.value = map;
        await layerUp.map.save();
        await layerDown.map.save();
        map.layers.addAll([layerUp, layerDown]);
        await map.layers.save();

        areaTag = Tag(
          tagUuid: 'custom-global-area-uuid',
          name: '旧全局区域',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: false,
          mapId: map.id,
          updated: now,
        );
        await isar.tags.put(areaTag);

        globalOlder = MapArea(
          name: '旧全局区域',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":false,"points":[{"x":0.1,"y":0.1}],"brushSize":0.04}]',
          mapId: map.id,
          layerId: null,
          tagId: areaTag.id,
          createdAt: now.subtract(const Duration(hours: 2)),
          updated: now.subtract(const Duration(hours: 1)),
        );
        globalNewest = MapArea(
          name: '旧全局区域',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]',
          mapId: map.id,
          layerId: null,
          tagId: areaTag.id,
          createdAt: now.subtract(const Duration(hours: 2)),
          updated: now,
        );
        await isar.mapAreas.putAll([globalOlder, globalNewest]);
      });
    });
    addTearDown(() async {
      await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
    });

    int currentStrokeCount() {
      final paintWidget = tester.widget<CustomPaint>(
        find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is AreaStrokePainter,
        ),
      );
      return (paintWidget.painter! as AreaStrokePainter).strokes.length;
    }

    Future<void> sendCtrlZ() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }

    var saveFinished = false;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [isarProvider.overrideWithValue(isar)],
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  final ok = await Navigator.push<bool>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => AreaDrawScreen(
                        gameMap: map,
                        layer: layerUp,
                        existingTagId: areaTag.id,
                        initialName: '旧全局区域',
                        lockName: false,
                      ),
                    ),
                  );
                  saveFinished = ok == true;
                },
                child: const Text('进入绘制'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('进入绘制'));
    await _pumpUntilSettledSafely(
      tester,
      until: () =>
          find.byTooltip('撤销 (Ctrl+Z)').evaluate().isNotEmpty &&
          find.text('画笔').evaluate().isNotEmpty,
    );

    // 验证 layerId == null 最新全局草稿已加载到当前楼层画布
    expect(currentStrokeCount(), 1);

    // 切换画笔并在画布拖绘 1 笔，使笔画数变为 2
    await tester.tap(find.text('画笔'));
    await tester.pump();
    final canvasFinder = find.byWidgetPredicate(
      (w) => w is CustomPaint && w.painter is AreaStrokePainter,
    );
    final canvasCenter = tester.getCenter(canvasFinder);
    await tester.dragFrom(
      canvasCenter - const Offset(30, 30),
      const Offset(60, 60),
    );
    await tester.pump();
    expect(currentStrokeCount(), 2);

    // 聚焦名称输入框后按 Ctrl+Z，不应误撤销画布笔画
    await tester.tap(find.byType(TextField).first);
    await tester.pump();
    await sendCtrlZ();
    expect(currentStrokeCount(), 2);

    // 切回移动工具并点击画布重获焦点后按 Ctrl+Z，应正常撤销刚才的画布笔画
    await tester.tap(find.text('移动'));
    await tester.pump();
    await tester.tapAt(canvasCenter);
    await tester.pump();
    await sendCtrlZ();
    expect(currentStrokeCount(), 1);

    // 重画一笔并保存，校验最新全局记录迁移到当前楼层且冗余全局记录被彻底清理
    await tester.tap(find.text('画笔'));
    await tester.pump();
    await tester.dragFrom(
      canvasCenter - const Offset(30, 30),
      const Offset(60, 60),
    );
    await tester.pump();
    expect(currentStrokeCount(), 2);

    await tester.ensureVisible(find.text('保存'));
    await tester.pump();
    await tester.tap(find.text('保存'));
    for (var i = 0; i < 60 && !saveFinished; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 25));
    }
    expect(saveFinished, isTrue);
    await _pumpUntilSettledSafely(tester, frames: 4, extraFramesAfterMatch: 10);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    expect(
      isar.mapAreas
          .filter()
          .tagIdEqualTo(areaTag.id)
          .layerIdIsNull()
          .findAllSync(),
      isEmpty,
    );
    expect(isar.mapAreas.getSync(globalOlder.id), isNull);
    final migrated = isar.mapAreas.getSync(globalNewest.id);
    expect(migrated, isNotNull);
    expect(migrated!.layerId, isNotNull);
    expect(
      AreaDrawCodec.decodeStrokes(migrated.strokes),
      hasLength(2),
    );
  });
}
