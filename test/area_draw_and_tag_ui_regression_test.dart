import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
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
import 'package:grenade_helper/screens/area_auto_tag_preview_screen.dart';
import 'package:grenade_helper/screens/area_draw/area_draw_models.dart';
import 'package:grenade_helper/screens/area_draw/area_stroke_painter.dart';
import 'package:grenade_helper/screens/area_draw_screen.dart';
import 'package:grenade_helper/screens/area_manager_screen.dart';
import 'package:grenade_helper/screens/default_area_tag_dev_editor_screen.dart';
import 'package:grenade_helper/screens/tag_manager/tag_manager_dialogs.dart';
import 'package:grenade_helper/screens/tag_manager_screen.dart';
import 'package:grenade_helper/services/area/area_geometry.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/tag/system_tag_ensurer.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:photo_view/photo_view.dart';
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

  group('第八轮多边形擦除采样、快捷键焦点与多楼层全局迁移回归', () {
    test('hasEffectiveAreaStrokes 对局部擦除留下的 0.08x0.08 有效块、凹多边形与狭长多边形均判定为 true',
        () {
      // 1) 0.8x0.8 大矩形局部擦除后仅在避开 8x8 网格点(0.2,0.3,...)处保留 0.08x0.08 区块 [0.10,0.18)
      final targetedErased = <AreaStrokeData>[
        const AreaStrokeData(
          points: [
            Offset(0.10, 0.10),
            Offset(0.90, 0.10),
            Offset(0.90, 0.90),
            Offset(0.10, 0.90),
          ],
          widthRatio: 0.02,
          isEraser: false,
          isShape: true,
        ),
        const AreaStrokeData(
          points: [Offset(0.55, 0.50)],
          widthRatio: 0.74,
          isEraser: true,
          isSquare: true,
        ),
        const AreaStrokeData(
          points: [Offset(0.20, 0.55)],
          widthRatio: 0.74,
          isEraser: true,
          isSquare: true,
        ),
      ];
      expect(hasEffectiveAreaStrokes(targetedErased), isTrue);
      expect(isPointInParsedStrokes(0.14, 0.14, targetedErased), isTrue);

      // 2) 凹多边形局部擦除一臂后剩余凹臂依然命中
      final concaveL = <AreaStrokeData>[
        const AreaStrokeData(
          points: [
            Offset(0.10, 0.10),
            Offset(0.85, 0.10),
            Offset(0.85, 0.18),
            Offset(0.18, 0.18),
            Offset(0.18, 0.85),
            Offset(0.10, 0.85),
          ],
          widthRatio: 0.02,
          isEraser: false,
          isShape: true,
        ),
        const AreaStrokeData(
          points: [Offset(0.14, 0.52)],
          widthRatio: 0.70,
          isEraser: true,
          isSquare: true,
        ),
      ];
      expect(hasEffectiveAreaStrokes(concaveL), isTrue);

      // 3) 极细斜长多边形（避开正交 8x8 网格节点）判定为有效
      final thinSlantedPoly = <AreaStrokeData>[
        const AreaStrokeData(
          points: [
            Offset(0.103, 0.100),
            Offset(0.803, 0.800),
            Offset(0.797, 0.806),
            Offset(0.097, 0.106),
          ],
          widthRatio: 0.02,
          isEraser: false,
          isShape: true,
        ),
      ];
      expect(hasEffectiveAreaStrokes(thinSlantedPoly), isTrue);
    });

    testWidgets(
        'AreaDrawScreen 操作 AppBar 按钮或 Slider 后 Ctrl+Z/Ctrl+Y 仍生效，聚焦名称框 Ctrl+Z 仅撤文本',
        (tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_area_focus_hk_');
        isar = await _openTestIsar(
          dir,
          'area_focus_hk_${DateTime.now().microsecondsSinceEpoch}',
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

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: AreaDrawScreen(
              gameMap: map,
              layer: layer,
              initialName: '初始区域',
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('画笔').evaluate().isNotEmpty,
      );

      int currentStrokeCount() {
        final paintWidget = tester.widget<CustomPaint>(
          find.byWidgetPredicate(
            (w) => w is CustomPaint && w.painter is AreaStrokePainter,
          ),
        );
        return (paintWidget.painter! as AreaStrokePainter).strokes.length;
      }

      Future<void> sendCtrlKey(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(key);
        await tester.sendKeyUpEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
      }

      await tester.tap(find.text('画笔'));
      await tester.pump();
      final canvasFinder = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      );
      final center = tester.getCenter(canvasFinder);
      await tester.dragFrom(center - const Offset(30, 20), const Offset(50, 0));
      await tester.pump();
      await tester.dragFrom(center + const Offset(0, 20), const Offset(50, 0));
      await tester.pump();
      expect(currentStrokeCount(), 2);

      // 1) 拖动工具栏 Slider 使焦点离开画布后，Ctrl+Z / Ctrl+Y 仍撤销/重做画布笔画
      final sliderFinder = find.byType(Slider);
      expect(sliderFinder, findsWidgets);
      await tester.drag(sliderFinder.first, const Offset(20, 0));
      await tester.pump();
      await sendCtrlKey(LogicalKeyboardKey.keyZ);
      expect(currentStrokeCount(), 1);
      await sendCtrlKey(LogicalKeyboardKey.keyY);
      expect(currentStrokeCount(), 2);

      // 2) 聚焦名称输入框输入文本后按 Ctrl+Z 仅撤输入框文本，画布笔画不变
      final nameFieldFinder = find.byType(TextField).first;
      await tester.tap(nameFieldFinder);
      await tester.pump(const Duration(seconds: 1));
      await tester.enterText(nameFieldFinder, '修改后的区域名称');
      await tester.pump(const Duration(seconds: 1));
      await sendCtrlKey(LogicalKeyboardKey.keyZ);
      expect(currentStrokeCount(), 2);

      // 3) 切换移动工具并点击画布把焦点移出输入框后按 Ctrl+Z，画布笔画正常撤销
      await tester.tap(find.text('移动'));
      await tester.pump();
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 500));
      await sendCtrlKey(LogicalKeyboardKey.keyZ);
      expect(currentStrokeCount(), 1);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
    });

    testWidgets('AreaDrawScreen 多楼层保存将旧全局区域迁移至双层地图时保留第 2 层已有道具的区域标签绑定',
        (tester) async {
      tester.view.physicalSize = const Size(1800, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;
      late Tag areaTag;
      late MapArea globalArea;
      late Grenade gOnLayer2;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_area_layer2_keep_');
        isar = await _openTestIsar(
          dir,
          'area_layer2_keep_${DateTime.now().microsecondsSinceEpoch}',
        );
        final now = DateTime.utc(2026, 2, 1);
        map = GameMap(name: 'Nuke', backgroundPath: '');
        layer1 = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        gOnLayer2 = Grenade(
          title: 'B点下层道具',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();

          await isar.grenades.put(gOnLayer2);
          gOnLayer2.layer.value = layer2;
          await gOnLayer2.layer.save();

          areaTag = Tag(
            tagUuid: 'global-migrate-nuke-tag',
            name: '跨层全局区',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            isSystem: false,
            mapId: map.id,
            updated: now,
          );
          await isar.tags.put(areaTag);

          await isar.grenadeTags.put(
            GrenadeTag(grenadeId: gOnLayer2.id, tagId: areaTag.id),
          );

          globalArea = MapArea(
            name: '跨层全局区',
            colorValue: 0xFF4CAF50,
            strokes:
                '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]',
            mapId: map.id,
            layerId: null,
            tagId: areaTag.id,
            createdAt: now,
            updated: now,
          );
          await isar.mapAreas.put(globalArea);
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
                          layer: layer1,
                          existingTagId: areaTag.id,
                          initialName: '跨层全局区',
                          lockName: false,
                        ),
                      ),
                    );
                    saveFinished = ok == true;
                  },
                  child: const Text('进入多楼层编辑'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('进入多楼层编辑'));
      await _pumpUntilSettledSafely(
        tester,
        until: () =>
            find.byTooltip('切换所属楼层').evaluate().isNotEmpty &&
            find.text('画笔').evaluate().isNotEmpty,
      );

      // 切换至第 2 层并在第 2 层绘制一笔有效区域，使两层同时在保存时落地并迁移旧全局记录
      await tester.tap(find.byTooltip('切换所属楼层'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lower'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('画笔'));
      await tester.pump();
      final canvasFinder = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      );
      final center = tester.getCenter(canvasFinder);
      await tester.dragFrom(center - const Offset(30, 30), const Offset(60, 0));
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
      await _pumpUntilSettledSafely(tester,
          frames: 4, extraFramesAfterMatch: 10);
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
      final savedLayerAreas =
          isar.mapAreas.filter().tagIdEqualTo(areaTag.id).findAllSync();
      expect(savedLayerAreas.map((a) => a.layerId).toSet(),
          equals({layer1.id, layer2.id}));
      // 验证第 2 层已有道具与该区域标签的绑定关系未在迁移首层时被误清
      final remainingBindings = isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(gOnLayer2.id)
          .and()
          .tagIdEqualTo(areaTag.id)
          .findAllSync();
      expect(remainingBindings, hasLength(1));
    });

    testWidgets(
        'AreaManagerScreen 存在 layerId == null 历史全楼层区域时点编辑可选择楼层并进入 AreaDrawScreen',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_area_mgr_null_layer_');
        isar = await _openTestIsar(
          dir,
          'area_mgr_null_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Nuke', backgroundPath: '');
        layer1 = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        final areaTag = Tag(
          tagUuid: 'legacy-global-area-tag',
          name: '历史全层区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: false,
          mapId: 1,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();

          areaTag.mapId = map.id;
          await isar.tags.put(areaTag);
          await isar.mapAreas.put(
            MapArea(
              name: '历史全层区',
              colorValue: 0xFF4CAF50,
              strokes:
                  '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]',
              mapId: map.id,
              layerId: null,
              tagId: areaTag.id,
              createdAt: DateTime(2026, 1, 1),
            ),
          );
        });
      });
      addTearDown(() async {
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(home: AreaManagerScreen(gameMap: map)),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('历史全层区').evaluate().isNotEmpty,
      );

      await tester.tap(find.byIcon(Icons.edit_outlined).first);
      await tester.pump();
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('选择楼层').evaluate().isNotEmpty,
      );

      expect(find.text('该区域未关联楼层，无法编辑'), findsNothing);
      expect(find.text('选择楼层'), findsOneWidget);
      expect(find.text('Upper'), findsOneWidget);
      expect(find.text('Lower'), findsOneWidget);

      await tester.tap(find.text('Lower'));
      await tester.pump();
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(AreaDrawScreen).evaluate().isNotEmpty,
      );
      expect(find.byType(AreaDrawScreen), findsOneWidget);
      final drawScreen =
          tester.widget<AreaDrawScreen>(find.byType(AreaDrawScreen));
      expect(drawScreen.layer?.id, layer2.id);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);
    });
  });

  group('第十轮区域与标签管理页面卸载生命周期回归', () {
    testWidgets('AreaManagerScreen 删除区域确认后与新建返回前卸载页面均不抛 ref.read StateError',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer1;
      late MapArea area;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_area_mgr_dispose_');
        isar = await _openTestIsar(
          dir,
          'area_mgr_dispose_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer1 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final tag = Tag(
          tagUuid: 'area-del-dispose-tag',
          name: '待删卸载区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: false,
          mapId: 1,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer1);
          layer1.map.value = map;
          await layer1.map.save();
          map.layers.add(layer1);
          await map.layers.save();

          tag.mapId = map.id;
          await isar.tags.put(tag);
          area = MapArea(
            name: '待删卸载区',
            colorValue: 0xFF4CAF50,
            strokes:
                '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]',
            mapId: map.id,
            layerId: layer1.id,
            tagId: tag.id,
            createdAt: DateTime(2026, 1, 1),
          );
          await isar.mapAreas.put(area);
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      // ① 确认删除区域后不等异步删库完成立即卸载页面
      var showAreaMgr = true;
      late StateSetter rebuildHost;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: StatefulBuilder(
              builder: (_, setState) {
                rebuildHost = setState;
                return showAreaMgr
                    ? AreaManagerScreen(gameMap: map)
                    : const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('待删卸载区').evaluate().isNotEmpty,
      );

      await tester.tap(find.byIcon(Icons.delete_outline).first);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('删除'));
      rebuildHost(() => showAreaMgr = false);
      await tester.pump();
      await _pumpUntilSettledSafely(
        tester,
        frames: 40,
        extraFramesAfterMatch: 6,
        until: () => isar.mapAreas.getSync(area.id) == null,
      );
      expect(tester.takeException(), isNull);
      expect(isar.mapAreas.getSync(area.id), isNull);

      // ② 进入新建区域页后在返回结果前移除底层 AreaManagerScreen 路由，再 pop(true) 不抛 ref.read StateError
      final navKey = GlobalKey<NavigatorState>();
      Route<dynamic>? areaMgrRoute;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            navigatorKey: navKey,
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    areaMgrRoute = MaterialPageRoute<void>(
                      builder: (_) => AreaManagerScreen(gameMap: map),
                    );
                    Navigator.push(ctx, areaMgrRoute!);
                  },
                  child: const Text('打开区域管理'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开区域管理'));
      await tester.pump();
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('新建区域').evaluate().isNotEmpty,
      );

      await tester.tap(find.text('新建区域'));
      await tester.pump();
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(AreaDrawScreen).evaluate().isNotEmpty,
      );

      navKey.currentState!.removeRoute(areaMgrRoute!);
      await tester.pump();
      final drawContext = tester.element(find.byType(AreaDrawScreen));
      Navigator.pop(drawContext, true);
      await _pumpUntilSettledSafely(tester,
          frames: 6, extraFramesAfterMatch: 6);
      expect(tester.takeException(), isNull);
    });

    testWidgets('TagManagerScreen 多楼层打开绘制区域选层弹窗前卸载页面不抛失活 showDialog 异常',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_tag_mgr_dispose_');
        isar = await _openTestIsar(
          dir,
          'tag_mgr_dispose_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Nuke', backgroundPath: '');
        layer1 = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
        });
        await SystemTagEnsurer(isar)
            .ensureForMap(map, mapNameFallback: map.name);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      var showTagMgr = true;
      late StateSetter rebuildHost;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: StatefulBuilder(
              builder: (_, setState) {
                rebuildHost = setState;
                return showTagMgr
                    ? TagManagerScreen(mapId: map.id, mapName: map.name)
                    : const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byTooltip('新建标签').evaluate().isNotEmpty,
      );

      await tester.tap(find.byTooltip('新建标签'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('标签名称').evaluate().isNotEmpty,
      );

      await tester.enterText(find.byType(TextField).first, '多楼层测试区域标');
      await tester.tap(find.text(TagDimension.getName(TagDimension.custom)));
      await tester.pumpAndSettle();
      await tester.tap(find.text(TagDimension.getName(TagDimension.area)).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅创建标签（稍后配置）'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('立即绘制区域').last);
      await tester.pumpAndSettle();

      // 点击创建后在标签落库与打开选层弹窗之间的异步窗口期卸载 TagManagerScreen
      await tester.tap(find.text('创建'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)),
        );
        if (isar.tags
            .filter()
            .nameEqualTo('多楼层测试区域标')
            .findAllSync()
            .isNotEmpty) {
          break;
        }
      }
      rebuildHost(() => showTagMgr = false);
      await tester.pump();
      await _pumpUntilSettledSafely(tester,
          frames: 8, extraFramesAfterMatch: 6);

      expect(find.text('选择楼层'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('第十一轮区域预览乱序竞态、同步失败恢复与非对称画布滚轮锚定回归', () {
    testWidgets('AreaAutoTagPreviewScreen 快速切换预览楼层时不倒退覆盖且同步失败后弹出提示并恢复可点击',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;
      late MapLayer layer3;
      late MapArea area;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_area_preview_r11_');
        isar = await _openTestIsar(
          dir,
          'area_preview_r11_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Vertigo', backgroundPath: '');
        layer1 = MapLayer(name: '1楼', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '2楼', assetPath: '', sortOrder: 1);
        layer3 = MapLayer(name: '3楼', assetPath: '', sortOrder: 2);
        final g1 = Grenade(
          title: 'L1命中',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        final g2a = Grenade(
          title: 'L2点A',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.85,
          yRatio: 0.85,
        );
        final g2b = Grenade(
          title: 'L2点B',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.88,
          yRatio: 0.88,
        );
        final g3a = Grenade(
          title: 'L3点A',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.9,
          yRatio: 0.9,
        );
        final g3b = Grenade(
          title: 'L3点B',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.92,
          yRatio: 0.92,
        );
        final g3c = Grenade(
          title: 'L3点C',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.94,
          yRatio: 0.94,
        );
        final strokes = AreaDrawCodec.encodeStrokes([
          DrawStroke(
            points: const [
              Offset(0.1, 0.1),
              Offset(0.3, 0.1),
              Offset(0.3, 0.3),
              Offset(0.1, 0.3),
              Offset(0.1, 0.1),
            ],
            widthRatio: 0.04,
            isEraser: false,
            isShape: true,
          ),
        ]);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.putAll([layer1, layer2, layer3]);
          for (final l in [layer1, layer2, layer3]) {
            l.map.value = map;
            await l.map.save();
          }
          map.layers.addAll([layer1, layer2, layer3]);
          await map.layers.save();
          final tag = Tag(
            tagUuid: 'tag-uuid-preview-r11',
            name: 'A包点',
            colorValue: Colors.teal.toARGB32(),
            dimension: TagDimension.area,
            mapId: map.id,
          );
          await isar.tags.put(tag);
          await isar.grenades.putAll([g1, g2a, g2b, g3a, g3b, g3c]);
          g1.layer.value = layer1;
          g2a.layer.value = layer2;
          g2b.layer.value = layer2;
          g3a.layer.value = layer3;
          g3b.layer.value = layer3;
          g3c.layer.value = layer3;
          for (final g in [g1, g2a, g2b, g3a, g3b, g3c]) {
            await g.layer.save();
          }
          area = MapArea(
            name: 'A包点',
            colorValue: Colors.teal.toARGB32(),
            strokes: strokes,
            mapId: map.id,
            layerId: null,
            tagId: tag.id,
            createdAt: DateTime(2026, 1, 1),
          );
          await isar.mapAreas.put(area);
        });
      });
      addTearDown(() async {
        if (isar.isOpen) {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        }
      });

      Completer<void>? nextGetMapGate;
      var failNextGetMap = false;
      var getMapCalls = 0;
      final interceptIsar = _AreaPreviewInterceptIsar(
        isar,
        onGetMap: (fetch) async {
          getMapCalls++;
          if (failNextGetMap) {
            failNextGetMap = false;
            throw StateError('模拟同步写库失败');
          }
          final gate = nextGetMapGate;
          if (gate != null) {
            nextGetMapGate = null;
            await gate.future;
          }
          return fetch();
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(interceptIsar)],
          child: MaterialApp(
            home: AreaAutoTagPreviewScreen(gameMap: map, area: area),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('1楼').evaluate().isNotEmpty,
      );
      expect(find.byIcon(Icons.place), findsOneWidget);

      // 先稳定切到 3 楼，确保 1 楼与 2 楼均处于未选中态以测试 1 -> 2 乱序切换
      await tester.tap(find.widgetWithText(ChoiceChip, '3楼'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '3楼'))
            .selected,
      );
      expect(find.byIcon(Icons.place), findsNWidgets(3));

      final slowLayer1Gate = Completer<void>();
      addTearDown(() {
        if (!slowLayer1Gate.isCompleted) slowLayer1Gate.complete();
      });
      nextGetMapGate = slowLayer1Gate;
      await tester.tap(find.widgetWithText(ChoiceChip, '1楼'));
      await tester.pump();

      await tester.tap(find.widgetWithText(ChoiceChip, '2楼'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '2楼'))
            .selected,
      );
      expect(find.byIcon(Icons.place), findsNWidgets(2));

      slowLayer1Gate.complete();
      await _pumpUntilSettledSafely(tester,
          frames: 8, extraFramesAfterMatch: 4);
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '2楼'))
            .selected,
        isTrue,
      );
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '1楼'))
            .selected,
        isFalse,
      );
      expect(find.byIcon(Icons.place), findsNWidgets(2));

      // 再点击 1 楼仍能发出请求并切换成功，证明 _selectedPreviewLayerId 未被慢返回污染
      final callsBeforeRetry = getMapCalls;
      await tester.tap(find.widgetWithText(ChoiceChip, '1楼'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '1楼'))
            .selected,
      );
      expect(getMapCalls, greaterThan(callsBeforeRetry));
      expect(find.byIcon(Icons.place), findsOneWidget);

      // 触发同步异常后必须弹出错误提示并复位 _isSyncing，再次点击可恢复同步成功（独立 Isar 隔离验证）
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() => _closeAndDeleteDir(dir, isar));

      late Directory dir2;
      late Isar isar2;
      late GameMap map2;
      late MapArea area2;
      await tester.runAsync(() async {
        dir2 = await Directory.systemTemp.createTemp('gh_area_sync_retry_');
        isar2 = await _openTestIsar(
          dir2,
          'area_sync_retry_${DateTime.now().microsecondsSinceEpoch}',
        );
        map2 = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: 'A1烟雾',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        await isar2.writeTxn(() async {
          await isar2.gameMaps.put(map2);
          await isar2.mapLayers.put(layer);
          layer.map.value = map2;
          await layer.map.save();
          map2.layers.add(layer);
          await map2.layers.save();
          final tag = Tag(
            tagUuid: 'tag-uuid-sync-retry-r11',
            name: 'A1烟',
            colorValue: Colors.teal.toARGB32(),
            dimension: TagDimension.area,
            mapId: map2.id,
          );
          await isar2.tags.put(tag);
          await isar2.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
          area2 = MapArea(
            name: 'A1烟',
            colorValue: Colors.teal.toARGB32(),
            strokes: AreaDrawCodec.encodeStrokes([
              DrawStroke(
                points: const [
                  Offset(0.1, 0.1),
                  Offset(0.3, 0.1),
                  Offset(0.3, 0.3),
                  Offset(0.1, 0.3),
                  Offset(0.1, 0.1),
                ],
                widthRatio: 0.04,
                isEraser: false,
                isShape: true,
              ),
            ]),
            mapId: map2.id,
            layerId: null,
            tagId: tag.id,
            createdAt: DateTime(2026, 1, 1),
          );
          await isar2.mapAreas.put(area2);
        });
      });
      addTearDown(() async {
        if (isar2.isOpen) {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(dir2, isar2));
        }
      });

      var failNextSync = true;
      var syncGetMapCalls = 0;
      final syncInterceptIsar = _AreaPreviewInterceptIsar(
        isar2,
        onGetMap: (fetch) async {
          syncGetMapCalls++;
          if (failNextSync && syncGetMapCalls == 2) {
            failNextSync = false;
            throw StateError('模拟同步写库失败');
          }
          return fetch();
        },
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(syncInterceptIsar)],
          child: MaterialApp(
            home: AreaAutoTagPreviewScreen(gameMap: map2, area: area2),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('同步该区域标签').evaluate().isNotEmpty,
      );

      await tester.tap(find.text('同步该区域标签'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.textContaining('同步区域标签失败:').evaluate().isNotEmpty,
      );
      expect(find.textContaining('同步区域标签失败:'), findsOneWidget);
      final syncBtnAfterFail = tester.widget<ElevatedButton>(
        find.ancestor(
          of: find.text('同步该区域标签'),
          matching: find.byWidgetPredicate((w) => w is ElevatedButton),
        ),
      );
      expect(syncBtnAfterFail.onPressed, isNotNull);
      ScaffoldMessenger.of(
        tester.element(find.byType(AreaAutoTagPreviewScreen)),
      ).clearSnackBars();
      for (var i = 0; i < 16; i++) {
        await tester.pump(const Duration(milliseconds: 25));
      }

      await tester.tap(find.text('同步该区域标签'));
      await _pumpUntilSettledSafely(
        tester,
        frames: 30,
        extraFramesAfterMatch: 15,
        until: () => find.textContaining('按站位同步：处理').evaluate().isNotEmpty,
      );
      expect(find.textContaining('按站位同步：处理'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() => _closeAndDeleteDir(dir2, isar2));
    });

    testWidgets('AreaDrawScreen 桌面非对称顶底栏布局中按画布中心锚定滚轮缩放且无垂直漂移', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_draw_wheel_anchor_');
        isar = await _openTestIsar(
          dir,
          'draw_wheel_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Dust2', backgroundPath: '');
        layer = MapLayer(name: 'Main', assetPath: '', sortOrder: 0);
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
        if (isar.isOpen) {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        }
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: AreaDrawScreen(
              gameMap: map,
              layer: layer,
              initialName: '中路',
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(PhotoView).evaluate().isNotEmpty,
      );

      final canvasRect = tester.getRect(find.byType(PhotoView));
      final topMargin = canvasRect.top;
      final bottomMargin = 900.0 - canvasRect.bottom;
      expect((topMargin - bottomMargin).abs(), greaterThan(10.0));

      final controller = tester
          .widget<PhotoView>(find.byType(PhotoView))
          .controller! as PhotoViewController;
      expect(controller.scale ?? 1.0, closeTo(1.0, 1e-4));
      expect(controller.position, Offset.zero);

      // ① 在画布几何中心滚轮放大时，position 必须保持原点零垂直漂移
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: canvasRect.center,
          scrollDelta: const Offset(0, -120),
        ),
      );
      await tester.pump();
      expect(controller.scale, closeTo(1.1, 1e-4));
      expect(controller.position.dx, closeTo(0.0, 1e-4));
      expect(controller.position.dy, closeTo(0.0, 1e-4));

      // ② 在画布内指定非中心偏移滚轮放大时，缩放后位置应严格匹配画布中心锚定公式
      const localOffset = Offset(180, 120);
      final prevScale = controller.scale!;
      final prevPosition = controller.position;
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: canvasRect.topLeft + localOffset,
          scrollDelta: const Offset(0, -120),
        ),
      );
      await tester.pump();

      final newScale = prevScale * 1.1;
      final ratio = newScale / prevScale;
      final viewportCenter =
          Offset(canvasRect.width / 2, canvasRect.height / 2);
      final cursor = localOffset - viewportCenter;
      final expectedPos = cursor * (1 - ratio) + prevPosition * ratio;
      expect(controller.scale, closeTo(newScale, 1e-4));
      expect(controller.position.dx, closeTo(expectedPos.dx, 1e-4));
      expect(controller.position.dy, closeTo(expectedPos.dy, 1e-4));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'AreaAutoTagPreviewScreen 切楼层抛错不泄露 Zone 异常且回滚选层可重试，同步期间禁切模式与重算且尾刷新失败仍报成功恢复可点',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1280, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapArea area;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_area_err_retry_');
        isar = await _openTestIsar(
          dir,
          'area_err_retry_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer1 = MapLayer(name: '1楼', assetPath: '', sortOrder: 0);
        final layer2 = MapLayer(name: '2楼', assetPath: '', sortOrder: 1);
        final g1 = Grenade(
          title: '1楼点位',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        final g2a = Grenade(
          title: '2楼点位A',
          type: GrenadeType.flash,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        final g2b = Grenade(
          title: '2楼点位B',
          type: GrenadeType.flash,
          team: TeamType.t,
          xRatio: 0.22,
          yRatio: 0.22,
        );
        final strokes = AreaDrawCodec.encodeStrokes([
          DrawStroke(
            points: const [
              Offset(0.1, 0.1),
              Offset(0.3, 0.1),
              Offset(0.3, 0.3),
              Offset(0.1, 0.3),
              Offset(0.1, 0.1),
            ],
            widthRatio: 0.04,
            isEraser: false,
            isShape: true,
          ),
        ]);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.putAll([layer1, layer2]);
          for (final l in [layer1, layer2]) {
            l.map.value = map;
            await l.map.save();
          }
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
          final tag = Tag(
            tagUuid: 'tag-uuid-preview-r12',
            name: 'A1烟',
            colorValue: Colors.teal.toARGB32(),
            dimension: TagDimension.area,
            mapId: map.id,
          );
          await isar.tags.put(tag);
          await isar.grenades.putAll([g1, g2a, g2b]);
          g1.layer.value = layer1;
          g2a.layer.value = layer2;
          g2b.layer.value = layer2;
          for (final g in [g1, g2a, g2b]) {
            await g.layer.save();
          }
          area = MapArea(
            name: 'A1烟',
            colorValue: Colors.teal.toARGB32(),
            strokes: strokes,
            mapId: map.id,
            layerId: null,
            tagId: tag.id,
            createdAt: DateTime(2026, 1, 1),
          );
          await isar.mapAreas.put(area);
        });
      });
      addTearDown(() async {
        if (isar.isOpen) {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        }
      });

      var throwOnNextGetMap = false;
      var enteredWriteTxn = false;
      Completer<void>? syncWriteGate;
      final interceptIsar = _AreaPreviewInterceptIsar(
        isar,
        onGetMap: (fetch) async {
          if (throwOnNextGetMap) {
            throwOnNextGetMap = false;
            throw StateError('楼层或刷新查询失败');
          }
          return fetch();
        },
        onWriteTxn: <T>(Future<T> Function() run) async {
          final gate = syncWriteGate;
          if (gate != null) {
            syncWriteGate = null;
            enteredWriteTxn = true;
            await gate.future;
          }
          return run();
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(interceptIsar)],
          child: MaterialApp(
            home: AreaAutoTagPreviewScreen(gameMap: map, area: area),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('1楼').evaluate().isNotEmpty,
      );
      expect(find.byIcon(Icons.place), findsOneWidget);

      // 1) 切 2 楼抛错：不逃逸 Zone 异常，弹出错误提示，且回滚 _selectedPreviewLayerId 允许再次点击重试
      throwOnNextGetMap = true;
      await tester.tap(find.widgetWithText(ChoiceChip, '2楼'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.textContaining('加载区域预览失败:').evaluate().isNotEmpty,
      );
      expect(tester.takeException(), isNull);
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '1楼'))
            .selected,
        isTrue,
      );
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '2楼'))
            .selected,
        isFalse,
      );

      ScaffoldMessenger.of(
        tester.element(find.byType(AreaAutoTagPreviewScreen)),
      ).clearSnackBars();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.widgetWithText(ChoiceChip, '2楼'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '2楼'))
            .selected,
      );
      expect(find.byIcon(Icons.place), findsNWidgets(2));

      // 2) 点击同步期间禁止切模式、重算、刷新与切层；放行写库后若尾刷新失败仍保留同步成功并恢复按钮可点
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      syncWriteGate = gate;
      enteredWriteTxn = false;
      await tester.tap(find.text('同步该区域标签'));
      await tester.pump();
      await _pumpUntilSettledSafely(
        tester,
        frames: 30,
        extraFramesAfterMatch: 0,
        until: () => enteredWriteTxn,
      );
      expect(enteredWriteTxn, isTrue);

      final modeSegButtons = tester
          .widgetList<SegmentedButton<bool>>(
            find.byType(SegmentedButton<bool>),
          )
          .toList();
      expect(modeSegButtons, hasLength(2));
      expect(modeSegButtons[1].onSelectionChanged, isNull);
      final recalcBtn = tester.widget<OutlinedButton>(
        find.ancestor(
          of: find.text('重新计算'),
          matching: find.byWidgetPredicate((w) => w is OutlinedButton),
        ),
      );
      expect(recalcBtn.onPressed, isNull);
      final refreshIconBtn = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.refresh),
      );
      expect(refreshIconBtn.onPressed, isNull);
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '1楼'))
            .onSelected,
        isNull,
      );

      throwOnNextGetMap = true;
      gate.complete();
      await _pumpUntilSettledSafely(
        tester,
        frames: 30,
        extraFramesAfterMatch: 10,
        until: () => find.textContaining('按站位同步：处理').evaluate().isNotEmpty,
      );
      expect(find.textContaining('按站位同步：处理'), findsOneWidget);
      expect(find.textContaining('同步区域标签失败:'), findsNothing);

      final modeSegAfter = tester
          .widgetList<SegmentedButton<bool>>(
            find.byType(SegmentedButton<bool>),
          )
          .toList();
      expect(modeSegAfter[1].onSelectionChanged, isNotNull);
      final recalcBtnAfter = tester.widget<OutlinedButton>(
        find.ancestor(
          of: find.text('重新计算'),
          matching: find.byWidgetPredicate((w) => w is OutlinedButton),
        ),
      );
      expect(recalcBtnAfter.onPressed, isNotNull);
      final syncBtnAfter = tester.widget<ElevatedButton>(
        find.ancestor(
          of: find.text('同步该区域标签'),
          matching: find.byWidgetPredicate((w) => w is ElevatedButton),
        ),
      );
      expect(syncBtnAfter.onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AreaDrawScreen 滚轮放大超过 3.0 后切换移动工具并拖拽松手保持倍率不弹回 3.0',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_draw_over3x_keep_');
        isar = await _openTestIsar(
          dir,
          'draw_over3x_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Dust2', backgroundPath: '');
        layer = MapLayer(name: 'Main', assetPath: '', sortOrder: 0);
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
        if (isar.isOpen) {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        }
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: AreaDrawScreen(
              gameMap: map,
              layer: layer,
              initialName: '大倍数区域',
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(PhotoView).evaluate().isNotEmpty,
      );

      final canvasRect = tester.getRect(find.byType(PhotoView));
      final controller = tester
          .widget<PhotoView>(find.byType(PhotoView))
          .controller! as PhotoViewController;

      for (var i = 0; i < 15; i++) {
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: canvasRect.center,
            scrollDelta: const Offset(0, -120),
          ),
        );
        await tester.pump();
      }
      final zoomedScale = controller.scale!;
      expect(zoomedScale, greaterThan(3.8));
      expect(zoomedScale, lessThanOrEqualTo(5.0));

      // 切换至移动工具并在画布拖拽松手，再切回画笔，倍率必须保持而不回弹到 3.0
      await tester.tap(find.text('移动'));
      await tester.pump();
      await tester.drag(find.byType(PhotoView), const Offset(32, 24));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(controller.scale!, closeTo(zoomedScale, 0.05));
      expect(controller.scale!, greaterThan(3.5));

      await tester.tap(find.text('画笔'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(controller.scale!, closeTo(zoomedScale, 0.05));
      expect(controller.scale!, greaterThan(3.5));
      expect(tester.takeException(), isNull);
    });
  });

  group('第十三轮区域画布与预览零视口边界回归', () {
    test(
        'AreaDrawCodec.computeImageBounds 与 computeAreaPreviewImageBounds 零宽高清零返回',
        () {
      for (final size in const [
        Size(400, 0),
        Size(0, 400),
        Size(0, 0),
        Size(-20, 100),
        Size(100, -20),
      ]) {
        final drawBounds =
            AreaDrawCodec.computeImageBounds(size.width, size.height);
        expect(drawBounds.width, 0.0);
        expect(drawBounds.height, 0.0);
        expect(drawBounds.offsetX, 0.0);
        expect(drawBounds.offsetY, 0.0);
        expect(drawBounds.width.isNaN || drawBounds.offsetX.isNaN, isFalse);

        final previewBounds =
            computeAreaPreviewImageBounds(size.width, size.height);
        expect(previewBounds.width, 0.0);
        expect(previewBounds.height, 0.0);
        expect(previewBounds.offsetX, 0.0);
        expect(previewBounds.offsetY, 0.0);
        expect(
          previewBounds.width.isNaN || previewBounds.offsetY.isNaN,
          isFalse,
        );
      }

      final normalDraw = AreaDrawCodec.computeImageBounds(400, 200);
      expect(normalDraw.width, 200.0);
      expect(normalDraw.height, 200.0);
      expect(normalDraw.offsetX, 100.0);
      expect(normalDraw.offsetY, 0.0);
    });

    testWidgets(
        'AreaDrawScreen 与 AreaAutoTagPreviewScreen 在零视口与压缩视口约束下不抛 ArgumentError(NaN)',
        (tester) async {
      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      late MapArea area;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_area_zero_viewport_');
        isar = await _openTestIsar(
          dir,
          'area_zero_vp_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'ZeroVpMap', backgroundPath: '');
        layer = MapLayer(name: '1楼', assetPath: '', sortOrder: 0);
        final strokes = AreaDrawCodec.encodeStrokes([
          DrawStroke(
            points: const [
              Offset(0.1, 0.1),
              Offset(0.3, 0.1),
              Offset(0.3, 0.3),
            ],
            widthRatio: 0.04,
            isEraser: false,
            isShape: true,
          ),
        ]);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          final tag = Tag(
            tagUuid: 'tag-zero-vp-uuid',
            name: '零视口区域',
            colorValue: Colors.teal.toARGB32(),
            dimension: TagDimension.area,
            mapId: map.id,
          );
          await isar.tags.put(tag);
          area = MapArea(
            name: '零视口区域',
            colorValue: Colors.teal.toARGB32(),
            strokes: strokes,
            mapId: map.id,
            layerId: layer.id,
            tagId: tag.id,
            createdAt: DateTime(2026, 1, 1),
          );
          await isar.mapAreas.put(area);
        });
      });

      try {
        for (final constraint in const [Size(400, 0), Size(400, 120)]) {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                home: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: constraint.width,
                    height: constraint.height,
                    child: AreaDrawScreen(
                      gameMap: map,
                      layer: layer,
                      initialName: '零视口测试',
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
          expect(find.byType(AreaDrawScreen), findsOneWidget);
          expect(find.byType(PhotoView), findsNothing);
          // 极小固定高度下工具栏自身可能触发 RenderFlex 溢出，但严禁出现 NaN 等异常
          while (true) {
            final err = tester.takeException();
            if (err == null) break;
            expect(err, isNot(isA<ArgumentError>()));
            expect(err.toString(), contains('A RenderFlex overflowed'));
          }

          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                home: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: constraint.width,
                    height: constraint.height,
                    child: AreaAutoTagPreviewScreen(gameMap: map, area: area),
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
          expect(find.byType(AreaAutoTagPreviewScreen), findsOneWidget);
          expect(find.byType(PhotoView), findsNothing);
          while (true) {
            final err = tester.takeException();
            if (err == null) break;
            expect(err, isNot(isA<ArgumentError>()));
            expect(err.toString(), contains('A RenderFlex overflowed'));
          }
        }
      } finally {
        await tester.runAsync(() => isar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.runAsync(() async {
          if (isar.isOpen) {
            await isar.close(deleteFromDisk: false);
          }
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
        });
      }
    });
  });

  group('第十四轮区域画布与预览重挂复位及无闪烁刷新回归', () {
    testWidgets('AreaDrawScreen 零宽高视口卸载重挂后复位 PhotoViewController 且首帧直接渲染子内容',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_draw_reattach_');
        isar = await _openTestIsar(
          dir,
          'draw_reattach_${DateTime.now().microsecondsSinceEpoch}',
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
        if (isar.isOpen) {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        }
      });

      var viewportSize = const Size(800, 600);
      late StateSetter rebuildBox;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: Align(
              alignment: Alignment.topLeft,
              child: StatefulBuilder(
                builder: (_, setState) {
                  rebuildBox = setState;
                  return SizedBox(
                    width: viewportSize.width,
                    height: viewportSize.height,
                    child: AreaDrawScreen(
                      gameMap: map,
                      layer: layer,
                      initialName: '重挂复位区域',
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(PhotoView).evaluate().isNotEmpty,
      );

      final rect = tester.getRect(find.byType(PhotoView));
      final controller = tester
          .widget<PhotoView>(find.byType(PhotoView))
          .controller! as PhotoViewController;
      // 非中心位置滚轮放大两次，确保 scale 放大且 position 产生平移
      for (var i = 0; i < 4; i++) {
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: rect.topLeft + const Offset(120, 100),
            scrollDelta: const Offset(0, -120),
          ),
        );
        await tester.pump();
      }
      expect(controller.scale!, greaterThan(1.3));
      expect(controller.position, isNot(Offset.zero));

      // 切为零宽高视口触发 _photoViewDetached = true 并卸载 PhotoView
      rebuildBox(() => viewportSize = const Size(400, 0));
      await tester.pump();
      expect(find.byType(PhotoView), findsNothing);

      // 恢复正常视口，首帧立即挂载 PhotoView 且控制器复位，StreamBuilder 带 initialData 渲染
      rebuildBox(() => viewportSize = const Size(800, 600));
      await tester.pump();
      expect(find.byType(PhotoView), findsOneWidget);
      expect(find.byType(CustomPaint), findsWidgets);
      expect(controller.scale ?? 1.0, closeTo(1.0, 1e-4));
      expect(controller.position, Offset.zero);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AreaAutoTagPreviewScreen 已有图层刷新保留当前缩放视角不重建遮罩，零宽高重挂后才复位控制器',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1280, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapArea area;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_preview_keep_zoom_');
        isar = await _openTestIsar(
          dir,
          'preview_keep_zoom_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final strokes = AreaDrawCodec.encodeStrokes([
          DrawStroke(
            points: const [
              Offset(0.1, 0.1),
              Offset(0.3, 0.1),
              Offset(0.3, 0.3),
              Offset(0.1, 0.3),
              Offset(0.1, 0.1),
            ],
            widthRatio: 0.04,
            isEraser: false,
            isShape: true,
          ),
        ]);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          final tag = Tag(
            tagUuid: 'tag-keep-zoom',
            name: 'A1烟',
            colorValue: Colors.teal.toARGB32(),
            dimension: TagDimension.area,
            mapId: map.id,
          );
          await isar.tags.put(tag);
          final g = Grenade(
            title: '区域内道具',
            type: GrenadeType.smoke,
            xRatio: 0.2,
            yRatio: 0.2,
          );
          await isar.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
          area = MapArea(
            name: 'A1烟',
            colorValue: Colors.teal.toARGB32(),
            strokes: strokes,
            mapId: map.id,
            layerId: layer.id,
            tagId: tag.id,
            createdAt: DateTime(2026, 1, 1),
          );
          await isar.mapAreas.put(area);
        });
      });
      addTearDown(() async {
        if (isar.isOpen) {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        }
      });

      Completer<void>? refreshGate;
      var refreshEntered = false;
      final interceptIsar = _AreaPreviewInterceptIsar(
        isar,
        onGetMap: (fetch) async {
          final gate = refreshGate;
          if (gate != null) {
            refreshGate = null;
            refreshEntered = true;
            await gate.future;
          }
          return fetch();
        },
      );

      var viewportSize = const Size(960, 720);
      late StateSetter rebuildBox;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(interceptIsar)],
          child: MaterialApp(
            home: Align(
              alignment: Alignment.topLeft,
              child: StatefulBuilder(
                builder: (_, setState) {
                  rebuildBox = setState;
                  return SizedBox(
                    width: viewportSize.width,
                    height: viewportSize.height,
                    child: AreaAutoTagPreviewScreen(gameMap: map, area: area),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(PhotoView).evaluate().isNotEmpty,
      );

      final controller = tester
          .widget<PhotoView>(find.byType(PhotoView))
          .controller! as PhotoViewController;
      controller.scale = 1.6;
      controller.position = const Offset(30, -25);
      await tester.pump();
      final zoomedScale = controller.scale!;
      final zoomedPos = controller.position;
      expect(zoomedScale, greaterThan(1.3));
      expect(zoomedPos, isNot(Offset.zero));

      // 点击刷新按钮挂起异步加载期间：不展示全屏转圈遮罩、不销毁 PhotoView，且完整保留缩放视角
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      refreshGate = gate;
      await tester.tap(find.byIcon(Icons.refresh).first);
      await tester.pump();
      await _pumpUntilSettledSafely(
        tester,
        frames: 20,
        extraFramesAfterMatch: 0,
        until: () => refreshEntered,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(PhotoView), findsOneWidget);
      expect(controller.scale!, closeTo(zoomedScale, 1e-4));
      expect(controller.position, zoomedPos);

      gate.complete();
      await _pumpUntilSettledSafely(
        tester,
        frames: 20,
        until: () => find.byType(PhotoView).evaluate().isNotEmpty,
      );
      expect(controller.scale!, closeTo(zoomedScale, 1e-4));
      expect(controller.position, zoomedPos);

      // 再收缩为零宽高触发卸载后重挂，控制器应按约定复位
      rebuildBox(() => viewportSize = const Size(400, 0));
      await tester.pump();
      expect(find.byType(PhotoView), findsNothing);

      rebuildBox(() => viewportSize = const Size(960, 720));
      await tester.pump();
      expect(find.byType(PhotoView), findsOneWidget);
      expect(controller.scale ?? 1.0, closeTo(1.0, 1e-4));
      expect(controller.position, Offset.zero);
      expect(tester.takeException(), isNull);
    });
  });

  group('第十五轮 AreaDrawScreen 收尾返程守卫、TagManager 模板层解析与开发编辑器多层预览回归', () {
    testWidgets('AreaDrawScreen 拖拽中途切换工具或楼层先自动收尾笔触，未保存返回二次确认且保存中拦截返回',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_area_draw_r15_');
        realIsar = await _openTestIsar(tempDir, 'area_draw_r15');
        map = GameMap(name: 'AreaDrawMap', backgroundPath: '');
        layer1 = MapLayer(name: '一层', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '二层', assetPath: '', sortOrder: 1);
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
      });

      var saveGateEnabled = false;
      var saveGateEntered = Completer<void>();
      var saveGateRelease = Completer<void>();
      final gateIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onGetMap: (fetch) => fetch(),
        onWriteTxn: <T>(run) async {
          if (saveGateEnabled) {
            if (!saveGateEntered.isCompleted) saveGateEntered.complete();
            await saveGateRelease.future;
          }
          return run();
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () {
                      Navigator.push<bool>(
                        ctx,
                        MaterialPageRoute(
                          builder: (_) => AreaDrawScreen(
                            gameMap: map,
                            layer: layer1,
                          ),
                        ),
                      );
                    },
                    child: const Text('进入区域绘制'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('进入区域绘制'));
        await tester.pumpAndSettle();

        final paintFinder = find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is AreaStrokePainter,
        );
        AreaStrokePainter currentPainter() =>
            tester.widget<CustomPaint>(paintFinder).painter!
                as AreaStrokePainter;

        final canvasRect = tester.getRect(paintFinder);
        // 1) 画笔拖拽中途（未松手）切换到移动工具，必须先自动收尾当前笔触
        await tester.tap(find.text('画笔'));
        await tester.pump();
        final g1 = await tester.startGesture(canvasRect.center);
        await g1.moveBy(const Offset(45, 0));
        await tester.pump();
        await g1.moveBy(const Offset(45, 0));
        await tester.pump();
        expect(currentPainter().strokes, isEmpty);
        expect(currentPainter().currentStroke.length, greaterThanOrEqualTo(2));

        await tester.tap(find.text('移动'));
        await tester.pump();
        expect(currentPainter().strokes.length, 1);
        expect(currentPainter().currentStroke, isEmpty);
        await g1.up();
        await tester.pump();

        // 2) 切回画笔再次拖拽中途直接点击楼层切换按钮，必须先收尾笔触再弹楼层弹窗
        await tester.tap(find.text('画笔'));
        await tester.pump();
        final g2 = await tester.startGesture(
          canvasRect.center + const Offset(0, 30),
        );
        await g2.moveBy(const Offset(45, 0));
        await tester.pump();
        await g2.moveBy(const Offset(45, 0));
        await tester.pump();
        expect(currentPainter().currentStroke.length, greaterThanOrEqualTo(2));

        await tester.tap(find.byIcon(Icons.layers_outlined));
        await tester.pumpAndSettle();
        expect(currentPainter().strokes.length, 2);
        expect(currentPainter().currentStroke, isEmpty);
        expect(find.text('选择区域所属楼层'), findsOneWidget);
        await tester.tap(find.text('一层').last);
        await tester.pumpAndSettle();
        await g2.up();
        await tester.pump();

        // 3) 有未保存内容触发返回，弹窗二次确认；选择继续编辑停留，再测保存中拦截返回
        await tester.enterText(find.byType(TextField).first, '未保存区域');
        await tester.pump();

        final drawCtx = tester.element(find.byType(AreaDrawScreen));
        unawaited(Navigator.maybePop(drawCtx));
        await tester.pumpAndSettle();
        expect(find.text('放弃未保存的更改？'), findsOneWidget);
        await tester.tap(find.text('继续编辑'));
        await tester.pumpAndSettle();
        expect(find.byType(AreaDrawScreen), findsOneWidget);

        // 开启写库闸门模拟保存进行中，此时尝试返回既不退出也不弹丢弃弹窗
        saveGateEnabled = true;
        await tester.tap(find.text('保存'));
        await tester.pump();
        for (var i = 0; i < 40 && !saveGateEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(saveGateEntered.isCompleted, isTrue);

        unawaited(
            Navigator.maybePop(tester.element(find.byType(AreaDrawScreen))));
        await tester.pump();
        expect(find.byType(AreaDrawScreen), findsOneWidget);
        expect(find.text('放弃未保存的更改？'), findsNothing);

        // 放行保存完成自动返回
        saveGateRelease.complete();
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.byType(AreaDrawScreen).evaluate().isEmpty,
        );
        expect(find.byType(AreaDrawScreen), findsNothing);
        expect(realIsar.mapAreas.countSync(), 1);
        expect(tester.takeException(), isNull);
      } finally {
        if (!saveGateRelease.isCompleted) saveGateRelease.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      }
    });

    testWidgets('TagManagerScreen 复用 layerId == null 区域模板时引导选层并落库有效 layerId',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_tag_reuse_layer_');
        realIsar = await _openTestIsar(tempDir, 'tag_reuse_layer');
        map = GameMap(name: 'ReuseLayerMap', backgroundPath: '');
        layer1 = MapLayer(name: 'A层', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: 'B层', assetPath: '', sortOrder: 1);
        final legacyTag = Tag(
          name: '旧模板区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: 1,
          tagUuid: 'legacy_tmpl_uuid',
        );
        final legacyArea = MapArea(
          name: '旧模板区',
          colorValue: 0xFF4CAF50,
          strokes: AreaDrawCodec.encodeStrokes([
            DrawStroke(
              points: const [
                Offset(0.2, 0.2),
                Offset(0.5, 0.2),
                Offset(0.5, 0.5),
                Offset(0.2, 0.5),
              ],
              widthRatio: 0.03,
              isEraser: false,
              isShape: true,
            ),
          ]),
          mapId: 1,
          layerId: null,
          tagId: 1,
          createdAt: DateTime.now(),
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putAllSync([layer1, layer2]);
          for (final l in [layer1, layer2]) {
            l.map.value = map;
            l.map.saveSync();
            map.layers.add(l);
          }
          map.layers.saveSync();
          legacyTag.mapId = map.id;
          realIsar.tags.putSync(legacyTag);
          legacyArea.mapId = map.id;
          legacyArea.tagId = legacyTag.id;
          realIsar.mapAreas.putSync(legacyArea);
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              home: TagManagerScreen(mapId: map.id, mapName: map.name),
            ),
          ),
        );
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('旧模板区').evaluate().isNotEmpty,
        );

        await tester.tap(find.byIcon(Icons.add));
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('新建标签').evaluate().isNotEmpty,
        );
        await tester.enterText(
          find.widgetWithText(TextField, '标签名称'),
          '复用新区域',
        );
        await tester.tap(find.text(TagDimension.getName(TagDimension.custom)));
        await tester.pump(const Duration(milliseconds: 300));
        await tester
            .tap(find.text(TagDimension.getName(TagDimension.area)).last);
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.text('仅创建标签（稍后配置）'));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('复用已有区域数据').last);
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.text('选择已有区域数据'));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.textContaining('旧模板区').last);
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.text('创建'));
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('B层').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('B层'));
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('复用新区域').evaluate().isNotEmpty,
        );

        final createdAreas =
            realIsar.mapAreas.filter().nameEqualTo('复用新区域').findAllSync();
        expect(createdAreas.length, 1);
        expect(createdAreas.single.layerId, layer2.id);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      }
    });

    testWidgets('DefaultAreaTagDevEditorScreen 聚合展示多层配置且多楼层预览弹窗按层挑选进入',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_dev_ed_multi_');
        realIsar = await _openTestIsar(tempDir, 'dev_ed_multi');
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer1 = MapLayer(name: '楼上', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '楼下', assetPath: '', sortOrder: 1);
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
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
        final firstAreaTag = realIsar.tags
            .filter()
            .mapIdEqualTo(map.id)
            .dimensionEqualTo(TagDimension.area)
            .isSystemEqualTo(true)
            .findFirstSync()!;
        final strokes = AreaDrawCodec.encodeStrokes([
          DrawStroke(
            points: const [
              Offset(0.2, 0.2),
              Offset(0.4, 0.2),
              Offset(0.4, 0.4),
              Offset(0.2, 0.4),
            ],
            widthRatio: 0.03,
            isEraser: false,
            isShape: true,
          ),
        ]);
        realIsar.writeTxnSync(() {
          realIsar.mapAreas.putAllSync([
            MapArea(
              name: firstAreaTag.name,
              colorValue: firstAreaTag.colorValue,
              strokes: strokes,
              mapId: map.id,
              layerId: layer1.id,
              tagId: firstAreaTag.id,
              createdAt: DateTime.now(),
            ),
            MapArea(
              name: firstAreaTag.name,
              colorValue: firstAreaTag.colorValue,
              strokes: strokes,
              mapId: map.id,
              layerId: layer2.id,
              tagId: firstAreaTag.id,
              createdAt: DateTime.now(),
            ),
          ]);
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              home: DefaultAreaTagDevEditorScreen(gameMap: map),
            ),
          ),
        );
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('已配置楼层：楼上、楼下').evaluate().isNotEmpty,
        );

        expect(find.text('已配置楼层：楼上、楼下'), findsOneWidget);
        await tester.tap(find.byIcon(Icons.auto_awesome).first);
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('选择要预览标注的楼层区域').evaluate().isNotEmpty,
        );
        expect(find.text('楼上'), findsWidgets);
        expect(find.text('楼下'), findsWidgets);

        await tester.tap(find.text('楼下').last);
        await _pumpUntilSettledSafely(
          tester,
          until: () =>
              find.byType(AreaAutoTagPreviewScreen).evaluate().isNotEmpty,
        );
        expect(find.byType(AreaAutoTagPreviewScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      }
    });
  });
}

class _AreaPreviewInterceptIsar implements Isar {
  final Isar _real;
  final Future<GameMap?> Function(Future<GameMap?> Function() fetch) onGetMap;
  final Future<T> Function<T>(Future<T> Function() run)? onWriteTxn;

  _AreaPreviewInterceptIsar(
    this._real, {
    required this.onGetMap,
    this.onWriteTxn,
  });

  @override
  bool get isOpen => _real.isOpen;

  @override
  IsarCollection<T> collection<T>() {
    if (T == GameMap) {
      return _InterceptingGameMapCollection(
        _real.collection<GameMap>(),
        onGetMap,
      ) as IsarCollection<T>;
    }
    return _real.collection<T>();
  }

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) {
    final handler = onWriteTxn;
    if (handler != null) {
      return handler<T>(() => _real.writeTxn(callback, silent: silent));
    }
    return _real.writeTxn(callback, silent: silent);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _InterceptingGameMapCollection implements IsarCollection<GameMap> {
  final IsarCollection<GameMap> _real;
  final Future<GameMap?> Function(Future<GameMap?> Function() fetch) _onGetMap;

  _InterceptingGameMapCollection(this._real, this._onGetMap);

  @override
  Future<GameMap?> get(Id id) => _onGetMap(() => _real.get(id));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
