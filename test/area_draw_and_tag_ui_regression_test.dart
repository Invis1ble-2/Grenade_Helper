import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:math' as math;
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
import 'package:grenade_helper/screens/area_auto_tag/area_preview_widgets.dart';
import 'package:grenade_helper/screens/area_auto_tag/area_scope_painter.dart';
import 'package:grenade_helper/screens/area_auto_tag_preview_screen.dart';
import 'package:grenade_helper/screens/area_draw/area_draw_models.dart';
import 'package:grenade_helper/screens/area_draw/area_stroke_painter.dart';
import 'package:grenade_helper/screens/area_draw_screen.dart';
import 'package:grenade_helper/screens/area_manager_screen.dart';
import 'package:grenade_helper/screens/default_area_tag_dev_editor_screen.dart';
import 'package:grenade_helper/screens/impact_point_picker_screen.dart';
import 'package:grenade_helper/screens/tag_manager/tag_group_list.dart';
import 'package:grenade_helper/screens/tag_manager/tag_manager_dialogs.dart';
import 'package:grenade_helper/screens/tag_manager_screen.dart';
import 'package:grenade_helper/services/area/area_geometry.dart';
import 'package:grenade_helper/services/area_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/tag/builtin_area_importer.dart';
import 'package:grenade_helper/services/tag/system_tag_ensurer.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:grenade_helper/widgets/color_picker_widget.dart';
import 'package:grenade_helper/widgets/grenade_tag_editor.dart';
import 'package:grenade_helper/widgets/square_brush.dart';
import 'package:grenade_helper/widgets/tag_editor/tag_editor_widgets.dart';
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

  group('UI-05/06 区域绘制与开发编辑页弹窗期卸载生命周期回归', () {
    testWidgets('AreaDrawScreen 切换楼层弹窗与颜色选择弹窗期间卸载页面不抛 setState 异常',
        (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_ui05_draw_dispose_');
        realIsar = await _openTestIsar(
          tempDir,
          'ui05_draw_dispose_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Nuke', backgroundPath: '');
        layer1 = MapLayer(name: '楼上', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '楼下', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
        });
      });

      try {
        var showDrawScreen = true;
        late StateSetter rebuildHost;

        Widget buildHost() => ProviderScope(
              overrides: [isarProvider.overrideWithValue(realIsar)],
              child: MaterialApp(
                home: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return showDrawScreen
                        ? AreaDrawScreen(gameMap: map, layer: layer1)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            );

        // 1) 切换楼层弹窗打开期间卸载页面并选层关闭弹窗
        await tester.pumpWidget(buildHost());
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.byTooltip('切换所属楼层').evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('切换所属楼层'));
        await tester.pumpAndSettle();
        expect(find.text('选择区域所属楼层'), findsOneWidget);

        rebuildHost(() => showDrawScreen = false);
        await tester.pump();
        await tester.tap(find.text('楼下'));
        await _pumpUntilSettledSafely(tester,
            frames: 6, extraFramesAfterMatch: 4);
        expect(find.text('选择区域所属楼层'), findsNothing);
        expect(tester.takeException(), isNull);

        // 2) 颜色选择器弹窗打开期间卸载页面并确认颜色关闭弹窗
        showDrawScreen = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.pumpWidget(buildHost());
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.byIcon(Icons.palette).evaluate().isNotEmpty,
        );
        await tester.tap(find.byIcon(Icons.palette));
        await tester.pumpAndSettle();
        expect(find.text('选择颜色'), findsOneWidget);

        rebuildHost(() => showDrawScreen = false);
        await tester.pump();
        await tester.tap(find.text('确定'));
        await _pumpUntilSettledSafely(tester,
            frames: 6, extraFramesAfterMatch: 4);
        expect(find.text('选择颜色'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      }
    });

    testWidgets('DefaultAreaTagDevEditorScreen 预览选层弹窗期间卸载页面不抛失活 context 导航异常',
        (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_ui06_editor_dispose_');
        realIsar = await _openTestIsar(
          tempDir,
          'ui06_editor_dispose_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Nuke', backgroundPath: '');
        layer1 = MapLayer(name: '楼上', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '楼下', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
        });
        await SystemTagEnsurer(realIsar)
            .ensureForMap(map, mapNameFallback: map.name);
        final firstAreaTag = await realIsar.tags
            .filter()
            .mapIdEqualTo(map.id)
            .dimensionEqualTo(TagDimension.area)
            .isSystemEqualTo(true)
            .sortBySortOrder()
            .findFirst();
        final strokes = jsonEncode([
          {
            'points': [
              {'x': 0.2, 'y': 0.2},
              {'x': 0.5, 'y': 0.2},
              {'x': 0.5, 'y': 0.5},
              {'x': 0.2, 'y': 0.5},
            ],
            'widthRatio': 0.01,
            'isEraser': false,
            'isShape': true,
            'isSquare': true,
          }
        ]);
        await realIsar.writeTxn(() async {
          await realIsar.mapAreas.putAll([
            MapArea(
              name: firstAreaTag!.name,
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
        var showEditor = true;
        late StateSetter rebuildHost;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              home: StatefulBuilder(
                builder: (_, setState) {
                  rebuildHost = setState;
                  return showEditor
                      ? DefaultAreaTagDevEditorScreen(gameMap: map)
                      : const SizedBox.shrink();
                },
              ),
            ),
          ),
        );
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('已配置楼层：楼上、楼下').evaluate().isNotEmpty,
        );

        await tester.tap(find.byIcon(Icons.auto_awesome).first);
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('选择要预览标注的楼层区域').evaluate().isNotEmpty,
        );

        rebuildHost(() => showEditor = false);
        await tester.pump();
        await tester.tap(find.text('楼下').last);
        await _pumpUntilSettledSafely(tester,
            frames: 6, extraFramesAfterMatch: 4);

        expect(find.byType(AreaAutoTagPreviewScreen), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      }
    });
  });

  group('R4-CORE-08/09/10 系统标签并发锁、防重入与防复活回归', () {
    test(
        'SystemTagEnsurer 并发读写黑名单 prefs 不丢失，且 _ensureForMap 与 BuiltinAreaImporter 不复活已删记录',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_r4_core08_');
      final realIsar = await _openTestIsar(
        tempDir,
        'r4_core08_${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(
          name: 'Default',
          assetPath: 'assets/maps/mirage.png',
          sortOrder: 0,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
        });

        // 1) 并发写入系统标签黑名单与预设区域黑名单，不应因 read-modify-write 竞态丢失
        final ensurer = SystemTagEnsurer(realIsar);
        await Future.wait([
          for (var i = 0; i < 8; i++)
            ensurer.markDeletedSystemTagUuid(map.id, 'sys-uuid-$i'),
          for (var i = 0; i < 8; i++)
            ensurer.markDeletedBuiltinAreaKey(
              map.id,
              'area-uuid-$i',
              'Default',
            ),
        ]);
        final deletedTagUuids = await ensurer.loadDeletedSystemTagUuids(map.id);
        final deletedAreaKeys =
            await ensurer.loadDeletedBuiltinAreaKeys(map.id);
        expect(deletedTagUuids.length, 8);
        expect(deletedAreaKeys.length, 8);

        // 2) _ensureForMap 进入 writeTxn 前并发删除待更新系统标签，不应复活
        final commonTag = Tag(
          tagUuid: 'legacy-non-system-uuid',
          name: '瞬爆',
          colorValue: 0xFF607D8B,
          dimension: TagDimension.purpose,
          isSystem: false,
          mapId: map.id,
        );
        await realIsar.writeTxn(() async {
          await realIsar.tags.put(commonTag);
        });
        var deleteTagBeforeEnsureTxn = true;
        final ensureInterceptIsar = _AreaPreviewInterceptIsar(
          realIsar,
          onWriteTxn: <T>(run) async {
            if (deleteTagBeforeEnsureTxn) {
              deleteTagBeforeEnsureTxn = false;
              await realIsar.writeTxn(() async {
                await realIsar.tags.delete(commonTag.id);
              });
            }
            return run();
          },
        );
        await SystemTagEnsurer(ensureInterceptIsar)
            .ensureForMap(map, mapNameFallback: map.name);
        expect(realIsar.tags.getSync(commonTag.id), isNull);

        // 3) BuiltinAreaImporter._reimportAreaDataForMap 进入 writeTxn 前并发删除待更新区域，不应复活
        await BuiltinAreaImporter(realIsar)
            .initializeForAllMaps(forceOverwrite: true);
        final builtinAreas =
            realIsar.mapAreas.filter().mapIdEqualTo(map.id).findAllSync();
        expect(builtinAreas, isNotEmpty);
        final targetArea = builtinAreas.first;
        await realIsar.writeTxn(() async {
          targetArea.strokes =
              '[{"points":[{"x":0.1,"y":0.1}],"isShape":false,"brushSize":0.02}]';
          await realIsar.mapAreas.put(targetArea);
        });
        var deleteAreaOnFirstTxn = 0;
        final importerInterceptIsar = _AreaPreviewInterceptIsar(
          realIsar,
          onWriteTxn: <T>(run) async {
            deleteAreaOnFirstTxn++;
            if (deleteAreaOnFirstTxn == 1) {
              await realIsar.writeTxn(() async {
                await realIsar.mapAreas.delete(targetArea.id);
              });
            }
            return run();
          },
        );
        await BuiltinAreaImporter(importerInterceptIsar)
            .initializeForAllMaps(forceOverwrite: true);
        expect(realIsar.mapAreas.getSync(targetArea.id), isNull);
      } finally {
        await _closeAndDeleteDir(tempDir, realIsar);
      }
    });

    test(
        'TagService.updateTag 与 AreaService.updateArea 在并发删库时不复活且不写黑名单，_syncTagLinksInTxn 防孤儿关联',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_r4_service_');
      final realIsar = await _openTestIsar(
        tempDir,
        'r4_service_${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(
          name: 'Default',
          assetPath: 'assets/maps/mirage.png',
          sortOrder: 0,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
        });

        // 1) TagService.updateTag：original == null 直接中止；事务前并发删除亦中止且不记黑名单
        final sysTag = Tag(
          tagUuid: 'sys-tag-to-delete',
          name: '旧系统区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
        );
        final staleMissingTag = Tag(
          tagUuid: 'missing-tag',
          name: '不存在标签',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          mapId: map.id,
        )..id = 99999;
        await realIsar.writeTxn(() async {
          await realIsar.tags.put(sysTag);
        });

        await TagService(realIsar).updateTag(staleMissingTag);
        expect(realIsar.tags.getSync(staleMissingTag.id), isNull);

        var interceptDeleteSysTag = true;
        final tagUpdateInterceptIsar = _AreaPreviewInterceptIsar(
          realIsar,
          onGetMap: (fetch) => fetch(),
          onWriteTxn: <T>(run) async {
            if (interceptDeleteSysTag) {
              interceptDeleteSysTag = false;
              await realIsar.writeTxn(() async {
                await realIsar.tags.delete(sysTag.id);
              });
            }
            return run();
          },
        );
        final editedSysTag = Tag(
          tagUuid: sysTag.tagUuid,
          name: '改名后系统区',
          colorValue: sysTag.colorValue,
          dimension: TagDimension.custom,
          isSystem: true,
          mapId: map.id,
        )..id = sysTag.id;
        await TagService(tagUpdateInterceptIsar).updateTag(editedSysTag);
        expect(realIsar.tags.getSync(sysTag.id), isNull);
        expect(
          await SystemTagEnsurer(realIsar).loadDeletedSystemTagUuids(map.id),
          isEmpty,
        );

        // 2) AreaService.updateArea：writeTxn 前并发删区域，复核 liveArea == null 后不复活且不记黑名单
        final areaService = AreaService(realIsar);
        final createdArea = await areaService.createArea(
          name: 'A1',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.5,"y":0.1},{"x":0.5,"y":0.5},{"x":0.1,"y":0.5}]}]',
          mapId: map.id,
          layerId: layer.id,
        );
        await realIsar.writeTxn(() async {
          final t = await realIsar.tags.get(createdArea.tagId);
          if (t != null) {
            t.isSystem = true;
            await realIsar.tags.put(t);
          }
        });
        var interceptDeleteArea = true;
        final areaUpdateInterceptIsar = _AreaPreviewInterceptIsar(
          realIsar,
          onGetMap: (fetch) => fetch(),
          onWriteTxn: <T>(run) async {
            if (interceptDeleteArea) {
              interceptDeleteArea = false;
              await realIsar.writeTxn(() async {
                await realIsar.mapAreas.delete(createdArea.id);
              });
            }
            return run();
          },
        );
        await AreaService(areaUpdateInterceptIsar).updateArea(
          area: createdArea,
          name: '改名A1',
          colorValue: 0xFF2196F3,
          strokes: createdArea.strokes,
          layerId: layer.id,
        );
        expect(realIsar.mapAreas.getSync(createdArea.id), isNull);
        expect(
          await SystemTagEnsurer(realIsar).loadDeletedSystemTagUuids(map.id),
          isEmpty,
        );
        expect(
          await SystemTagEnsurer(realIsar).loadDeletedBuiltinAreaKeys(map.id),
          isEmpty,
        );

        // 3) _syncTagLinksInTxn：并发删掉一个道具与标签时，不产生孤儿 GrenadeTag
        final areaForSync = await areaService.createArea(
          name: '中路区',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.8,"y":0.1},{"x":0.8,"y":0.8},{"x":0.1,"y":0.8}]}]',
          mapId: map.id,
          layerId: layer.id,
        );
        final gAlive = Grenade(
          title: 'Alive',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        final gDead = Grenade(
          title: 'Dead',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        await realIsar.writeTxn(() async {
          await realIsar.grenades.putAll([gAlive, gDead]);
          gAlive.layer.value = layer;
          gDead.layer.value = layer;
          await gAlive.layer.save();
          await gDead.layer.save();
        });

        var deleteDeadGrenadeInSync = true;
        final grenadeSyncInterceptIsar = _AreaPreviewInterceptIsar(
          realIsar,
          onGetMap: (fetch) => fetch(),
          onWriteTxn: <T>(run) async {
            if (deleteDeadGrenadeInSync) {
              deleteDeadGrenadeInSync = false;
              await realIsar.writeTxn(() async {
                await realIsar.grenades.delete(gDead.id);
              });
            }
            return run();
          },
        );
        final syncRes = await AreaService(grenadeSyncInterceptIsar)
            .syncAreaTag(areaForSync);
        expect(syncRes.addedLinks, 1);
        final links = realIsar.grenadeTags
            .filter()
            .tagIdEqualTo(areaForSync.tagId)
            .findAllSync();
        expect(links.map((e) => e.grenadeId).toList(), equals([gAlive.id]));

        // 当标签本身在 writeTxn 前被并发删除，不得写入任何新 GrenadeTag
        var deleteTagInAutoAll = true;
        final tagDeleteInterceptIsar = _AreaPreviewInterceptIsar(
          realIsar,
          onGetMap: (fetch) => fetch(),
          onWriteTxn: <T>(run) async {
            if (deleteTagInAutoAll) {
              deleteTagInAutoAll = false;
              await realIsar.writeTxn(() async {
                await realIsar.grenadeTags
                    .filter()
                    .tagIdEqualTo(areaForSync.tagId)
                    .deleteAll();
                await realIsar.tags.delete(areaForSync.tagId);
              });
            }
            return run();
          },
        );
        final autoAllRes = await AreaService(tagDeleteInterceptIsar)
            .autoTagAllGrenades(map.id);
        expect(autoAllRes.addedLinks, 0);
        expect(
          realIsar.grenadeTags
              .filter()
              .tagIdEqualTo(areaForSync.tagId)
              .findAllSync(),
          isEmpty,
        );
      } finally {
        await _closeAndDeleteDir(tempDir, realIsar);
      }
    });

    testWidgets('TagManagerScreen 加载中禁用新建，编辑/删除互斥不叠放且编辑转删除不自锁', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Tag customTag;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r4_tag_ui_');
        realIsar = await _openTestIsar(
          tempDir,
          'r4_tag_ui_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'CustomEmptyPreset', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        customTag = Tag(
          tagUuid: 'r4-ui-tag-1',
          name: '防重入测试标签',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          mapId: 1,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          customTag.mapId = map.id;
          await realIsar.tags.put(customTag);
        });
      });

      final initGate = Completer<void>();
      var holdInit = true;
      final gateIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onGetMap: (fetch) async {
          if (holdInit) {
            holdInit = false;
            await initGate.future;
          }
          return fetch();
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              home: TagManagerScreen(mapId: map.id, mapName: map.name),
            ),
          ),
        );
        await tester.pump();

        // 1) _isLoading 期间新建按钮应禁用且点击不弹窗
        final addBtnLoading = tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.add),
        );
        expect(addBtnLoading.onPressed, isNull);
        await tester.tap(find.byIcon(Icons.add));
        await tester.pump();
        expect(find.text('新建标签'), findsNothing);

        // 放行初始化等待标签列表出现
        initGate.complete();
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('防重入测试标签').evaluate().isNotEmpty,
        );
        final addBtnReady = tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.add),
        );
        expect(addBtnReady.onPressed, isNotNull);

        // 2) 快速连点标签触发编辑：只弹出 1 个编辑对话框，不叠放
        await tester.tap(find.text('防重入测试标签'));
        await tester.tap(find.text('防重入测试标签'));
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('编辑标签').evaluate().isNotEmpty,
        );
        expect(find.text('编辑标签'), findsOneWidget);

        // 3) 编辑弹窗内点击删除仍可进入删除确认弹窗并完成删除（不自锁）
        await tester.tap(find.text('删除'));
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('删除标签').evaluate().isNotEmpty,
        );
        expect(find.text('删除标签'), findsOneWidget);
        await tester.tap(find.text('删除').last);
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('防重入测试标签').evaluate().isEmpty,
        );
        expect(realIsar.tags.getSync(customTag.id), isNull);
        expect(tester.takeException(), isNull);
      } finally {
        if (!initGate.isCompleted) initGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      }
    });

    testWidgets('AreaManagerScreen 全图打标期间禁用操作入口且弹窗互斥不叠放', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late MapArea area;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r4_area_ui_');
        realIsar = await _openTestIsar(
          tempDir,
          'r4_area_ui_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'CustomAreaUiMap', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final tag = Tag(
          tagUuid: 'r4-area-ui-tag',
          name: '互斥区A',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: 1,
        );
        final grenade = Grenade(
          title: 'Smoke1',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();

          tag.mapId = map.id;
          await realIsar.tags.put(tag);
          area = MapArea(
            name: '互斥区A',
            colorValue: 0xFF4CAF50,
            strokes:
                '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.5,"y":0.1},{"x":0.5,"y":0.5},{"x":0.1,"y":0.5}]}]',
            mapId: map.id,
            layerId: layer.id,
            tagId: tag.id,
            createdAt: DateTime.now(),
          );
          await realIsar.mapAreas.put(area);
          await realIsar.grenades.put(grenade);
          grenade.layer.value = layer;
          await grenade.layer.save();
        });
      });

      var autoTagGateEnabled = false;
      final autoTagEntered = Completer<void>();
      final autoTagRelease = Completer<void>();
      final gateIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onGetMap: (fetch) => fetch(),
        onWriteTxn: <T>(run) async {
          if (autoTagGateEnabled) {
            autoTagGateEnabled = false;
            if (!autoTagEntered.isCompleted) autoTagEntered.complete();
            await autoTagRelease.future;
          }
          return run();
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              home: AreaManagerScreen(gameMap: map),
            ),
          ),
        );
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('互斥区A').evaluate().isNotEmpty,
        );

        // 1) 快速连点删除按钮仅弹出 1 个确认框
        await tester.tap(find.byIcon(Icons.delete_outline));
        await tester.tap(find.byIcon(Icons.delete_outline));
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('删除区域').evaluate().isNotEmpty,
        );
        expect(find.text('删除区域'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // 2) 全图自动打标执行期间（_isAutoTaggingAll == true）禁用新建、单区打标、编辑与删除
        autoTagGateEnabled = true;
        await tester.tap(find.byTooltip('全图自动添加区域标签'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('开始'));
        await _pumpUntilSettledSafely(
          tester,
          frames: 20,
          extraFramesAfterMatch: 0,
          until: () => autoTagEntered.isCompleted,
        );

        final fab = tester.widget<FloatingActionButton>(
          find.byType(FloatingActionButton),
        );
        expect(fab.onPressed, isNull);
        expect(
          tester
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.auto_awesome),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.edit_outlined),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.delete_outline),
              )
              .onPressed,
          isNull,
        );

        autoTagRelease.complete();
        await _pumpUntilSettledSafely(
          tester,
          until: () =>
              tester
                  .widget<FloatingActionButton>(
                      find.byType(FloatingActionButton))
                  .onPressed !=
              null,
        );
        expect(tester.takeException(), isNull);
      } finally {
        if (!autoTagRelease.isCompleted) autoTagRelease.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      }
    });
  });

  group('R8 AREA-01/02/03 多楼层绘制、渲染与标签服务回归', () {
    testWidgets('AREA-01 全楼层编辑保存保留其余楼层覆盖与道具标签，多楼层新建按层隔离并复用 tagId，单区域切层计入脏状态',
        (tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layerUp;
      late MapLayer layerDown;
      late Tag globalTag;
      late Grenade gOnLower;
      late MapArea singleArea;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_r8_area01_');
        isar = await _openTestIsar(
          dir,
          'r8_area01_${DateTime.now().microsecondsSinceEpoch}',
        );
        final now = DateTime.utc(2026, 3, 1);
        map = GameMap(name: 'Vertigo', backgroundPath: '');
        layerUp = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        layerDown = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        gOnLower = Grenade(
          title: '下层道具',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.putAll([layerUp, layerDown]);
          layerUp.map.value = map;
          layerDown.map.value = map;
          await layerUp.map.save();
          await layerDown.map.save();
          map.layers.addAll([layerUp, layerDown]);
          await map.layers.save();

          await isar.grenades.put(gOnLower);
          gOnLower.layer.value = layerDown;
          await gOnLower.layer.save();

          globalTag = Tag(
            tagUuid: 'r8-global-area-tag',
            name: '全层区域A',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            mapId: map.id,
            updated: now,
          );
          await isar.tags.put(globalTag);
          await isar.grenadeTags.put(
            GrenadeTag(grenadeId: gOnLower.id, tagId: globalTag.id),
          );
          await isar.mapAreas.put(
            MapArea(
              name: '全层区域A',
              colorValue: 0xFF4CAF50,
              strokes:
                  '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]',
              mapId: map.id,
              layerId: null,
              tagId: globalTag.id,
              createdAt: now,
              updated: now,
            ),
          );

          final singleTag = Tag(
            tagUuid: 'r8-single-area-tag',
            name: '单层可切层区',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.area,
            mapId: map.id,
            updated: now,
          );
          await isar.tags.put(singleTag);
          singleArea = MapArea(
            name: '单层可切层区',
            colorValue: 0xFF2196F3,
            strokes:
                '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.3,"y":0.1},{"x":0.2,"y":0.3}]}]',
            mapId: map.id,
            layerId: layerUp.id,
            tagId: singleTag.id,
            createdAt: now,
            updated: now,
          );
          await isar.mapAreas.put(singleArea);
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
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

      // 1) 仅编辑全楼层区域的上层后直接保存，不得丢失下层覆盖与下层道具标签绑定
      var savedGlobal = false;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () async {
                    final ok = await Navigator.push<bool>(
                      ctx,
                      MaterialPageRoute(
                        builder: (_) => AreaDrawScreen(
                          gameMap: map,
                          layer: layerUp,
                          existingTagId: globalTag.id,
                          initialName: '全层区域A',
                        ),
                      ),
                    );
                    savedGlobal = ok == true;
                  },
                  child: const Text('编辑全层'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('编辑全层'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('画笔').evaluate().isNotEmpty,
      );
      expect(currentStrokeCount(), 1);
      await tester.tap(find.text('画笔'));
      await tester.pump();
      final c1 = tester.getCenter(find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      ));
      await tester.dragFrom(c1 - const Offset(20, 20), const Offset(50, 0));
      await tester.pump();
      expect(currentStrokeCount(), 2);

      await tester.ensureVisible(find.text('保存'));
      await tester.pump();
      await tester.tap(find.text('保存'));
      for (var i = 0; i < 60 && !savedGlobal; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(savedGlobal, isTrue);
      final migratedAreas =
          isar.mapAreas.filter().tagIdEqualTo(globalTag.id).findAllSync();
      expect(
        migratedAreas.map((e) => e.layerId).toSet(),
        equals({layerUp.id, layerDown.id}),
      );
      expect(
        isar.grenadeTags
            .filter()
            .grenadeIdEqualTo(gOnLower.id)
            .and()
            .tagIdEqualTo(globalTag.id)
            .findAllSync(),
        hasLength(1),
      );

      // 2) 多楼层地图新建区域按楼层隔离草稿，首层新建 Tag、其余有效层复用 tagId
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      var savedCreated = false;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () async {
                    final ok = await Navigator.push<bool>(
                      ctx,
                      MaterialPageRoute(
                        builder: (_) => AreaDrawScreen(
                          gameMap: map,
                          layer: layerUp,
                        ),
                      ),
                    );
                    savedCreated = ok == true;
                  },
                  child: const Text('新建多楼层区域'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('新建多楼层区域'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('画笔').evaluate().isNotEmpty,
      );
      await tester.enterText(find.byType(TextField).first, '双层新建区');
      await tester.tap(find.text('画笔'));
      await tester.pump();
      final c2 = tester.getCenter(find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      ));
      await tester.dragFrom(c2 - const Offset(30, 30), const Offset(50, 0));
      await tester.pump();
      expect(currentStrokeCount(), 1);

      await tester.tap(find.byTooltip('切换所属楼层'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lower'));
      await tester.pumpAndSettle();
      expect(currentStrokeCount(), 0);

      await tester.dragFrom(c2 - const Offset(20, 10), const Offset(40, 0));
      await tester.pump();
      await tester.dragFrom(c2 + const Offset(0, 20), const Offset(40, 0));
      await tester.pump();
      expect(currentStrokeCount(), 2);

      await tester.tap(find.byTooltip('切换所属楼层'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Upper'));
      await tester.pumpAndSettle();
      expect(currentStrokeCount(), 1);

      await tester.ensureVisible(find.text('保存'));
      await tester.pump();
      await tester.tap(find.text('保存'));
      for (var i = 0; i < 60 && !savedCreated; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(savedCreated, isTrue);
      final createdAreas =
          isar.mapAreas.filter().nameEqualTo('双层新建区').findAllSync();
      expect(createdAreas, hasLength(2));
      expect(
        createdAreas.map((a) => a.layerId).toSet(),
        equals({layerUp.id, layerDown.id}),
      );
      expect(createdAreas.map((a) => a.tagId).toSet(), hasLength(1));

      // 3) 单区域编辑模式仅切换楼层计入 _hasUnsavedChanges，切回原层恢复干净
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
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
                          layer: layerUp,
                          area: singleArea,
                        ),
                      ),
                    );
                  },
                  child: const Text('编辑单区域'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('编辑单区域'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byTooltip('切换所属楼层').evaluate().isNotEmpty,
      );
      await tester.tap(find.byTooltip('切换所属楼层'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lower'));
      await tester.pumpAndSettle();
      unawaited(
          Navigator.maybePop(tester.element(find.byType(AreaDrawScreen))));
      await tester.pumpAndSettle();
      expect(find.text('放弃未保存的更改？'), findsOneWidget);
      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('切换所属楼层'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Upper'));
      await tester.pumpAndSettle();
      unawaited(
          Navigator.maybePop(tester.element(find.byType(AreaDrawScreen))));
      await tester.pumpAndSettle();
      expect(find.byType(AreaDrawScreen), findsNothing);
    });

    test(
        'AREA-02 AreaStrokePainter 与 AreaScopePainter 按 widthRatio 渲染无像素硬截断且多边形奇偶填充与零边界早退',
        () async {
      Future<Uint8List> renderRgba(CustomPainter painter, Size size) async {
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder);
        painter.paint(canvas, size);
        final picture = recorder.endRecording();
        final image =
            await picture.toImage(size.width.toInt(), size.height.toInt());
        try {
          final bytes =
              await image.toByteData(format: ui.ImageByteFormat.rawRgba);
          return bytes!.buffer.asUint8List();
        } finally {
          image.dispose();
          picture.dispose();
        }
      }

      int alphaAt(Uint8List rgba, int width, int x, int y) =>
          rgba[(y * width + x) * 4 + 3];

      // 1) 大尺寸画布 (width=2000) 下 widthRatio=0.08 直径 160px（突破原 120px 上限）
      const largeSize = Size(200, 200);
      const largeBounds = (
        width: 2000.0,
        height: 2000.0,
        offsetX: -900.0,
        offsetY: -900.0,
      );
      final largeStrokeRgba = await renderRgba(
        AreaStrokePainter(
          strokes: const [
            DrawStroke(
              points: [Offset(0.5, 0.5)],
              widthRatio: 0.08,
              isEraser: false,
            ),
          ],
          currentStroke: const [],
          currentStrokeWidthRatio: 0.08,
          currentIsEraser: false,
          currentIsSquare: false,
          penPoints: const [],
          color: Colors.red,
          opacity: 1.0,
          imageBounds: largeBounds,
          markerScale: 1.0,
        ),
        largeSize,
      );
      final largeScopeRgba = await renderRgba(
        const AreaScopePainter(
          strokes: [
            AreaStrokeData(
              points: [Offset(0.5, 0.5)],
              widthRatio: 0.08,
              isEraser: false,
            ),
          ],
          color: Colors.red,
          imageBounds: largeBounds,
        ),
        largeSize,
      );
      expect(alphaAt(largeStrokeRgba, 200, 170, 100), greaterThan(0));
      expect(alphaAt(largeScopeRgba, 200, 170, 100), greaterThan(0));

      // 2) 小尺寸画布 (width=200) 下 widthRatio=0.004 直径 0.8px（突破原 3.0px 下限）
      const smallSize = Size(200, 200);
      const smallBounds = (
        width: 200.0,
        height: 200.0,
        offsetX: 0.0,
        offsetY: 0.0,
      );
      final smallStrokeRgba = await renderRgba(
        AreaStrokePainter(
          strokes: const [
            DrawStroke(
              points: [Offset(0.5, 0.5)],
              widthRatio: 0.004,
              isEraser: false,
            ),
          ],
          currentStroke: const [],
          currentStrokeWidthRatio: 0.004,
          currentIsEraser: false,
          currentIsSquare: false,
          penPoints: const [],
          color: Colors.red,
          opacity: 1.0,
          imageBounds: smallBounds,
          markerScale: 1.0,
        ),
        smallSize,
      );
      expect(alphaAt(smallStrokeRgba, 200, 103, 100), 0);

      // 3) 自绕两圈同心多边形使用 evenOdd 填充使重叠内部保持透明
      const windingPoly = [
        Offset(0.2, 0.2),
        Offset(0.8, 0.2),
        Offset(0.8, 0.8),
        Offset(0.2, 0.8),
        Offset(0.2, 0.2),
        Offset(0.3, 0.3),
        Offset(0.7, 0.3),
        Offset(0.7, 0.7),
        Offset(0.3, 0.7),
        Offset(0.3, 0.3),
      ];
      final evenOddStrokeRgba = await renderRgba(
        AreaStrokePainter(
          strokes: const [
            DrawStroke(
              points: windingPoly,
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
          opacity: 1.0,
          imageBounds: smallBounds,
          markerScale: 1.0,
        ),
        smallSize,
      );
      final evenOddScopeRgba = await renderRgba(
        const AreaScopePainter(
          strokes: [
            AreaStrokeData(
              points: windingPoly,
              widthRatio: 0.02,
              isEraser: false,
              isShape: true,
            ),
          ],
          color: Colors.green,
          imageBounds: smallBounds,
        ),
        smallSize,
      );
      expect(alphaAt(evenOddStrokeRgba, 200, 100, 100), 0);
      expect(alphaAt(evenOddStrokeRgba, 200, 50, 50), greaterThan(0));
      expect(alphaAt(evenOddScopeRgba, 200, 100, 100), 0);
      expect(alphaAt(evenOddScopeRgba, 200, 50, 50), greaterThan(0));

      // 4) imageBounds.width <= 0 时早退零像素输出
      final zeroBoundsRgba = await renderRgba(
        AreaStrokePainter(
          strokes: const [
            DrawStroke(
              points: [Offset(0.5, 0.5)],
              widthRatio: 0.05,
              isEraser: false,
            ),
          ],
          currentStroke: const [],
          currentStrokeWidthRatio: 0.05,
          currentIsEraser: false,
          currentIsSquare: false,
          penPoints: const [Offset(0.1, 0.1)],
          color: Colors.red,
          opacity: 1.0,
          imageBounds: (width: 0.0, height: 100.0, offsetX: 0.0, offsetY: 0.0),
          markerScale: 1.0,
        ),
        const Size(64, 64),
      );
      expect(zeroBoundsRgba.every((b) => b == 0), isTrue);
    });

    testWidgets(
        'AREA-03 系统标签防篡改、全局预设兼容与清理、存活区域评估、道具标签写校验与 GrenadeTagEditor 实时订阅',
        (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap mapA;
      late GameMap mapB;
      late MapLayer layerA1;
      late MapLayer layerA2;
      late Tag customPurposeTag;
      late Grenade gA;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_r8_area03_');
        isar = await _openTestIsar(
          dir,
          'r8_area03_${DateTime.now().microsecondsSinceEpoch}',
        );
        mapA = GameMap(name: 'Mirage', backgroundPath: '');
        mapB = GameMap(name: 'Inferno', backgroundPath: '');
        layerA1 = MapLayer(
          name: 'Default',
          assetPath: 'assets/maps/mirage.png',
          sortOrder: 0,
        );
        layerA2 = MapLayer(
          name: 'Extra',
          assetPath: 'assets/maps/mirage_b.png',
          sortOrder: 1,
        );
        gA = Grenade(
          title: 'R8测试道具',
          type: GrenadeType.smoke,
          team: TeamType.ct,
          xRatio: 0.25,
          yRatio: 0.25,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.putAll([mapA, mapB]);
          await isar.mapLayers.putAll([layerA1, layerA2]);
          mapA.layers.addAll([layerA1, layerA2]);
          await mapA.layers.save();
          await isar.grenades.put(gA);
          gA.layer.value = layerA1;
          await gA.layer.save();
          customPurposeTag = Tag(
            tagUuid: 'custom-purpose-uuid-keep',
            name: '瞬爆',
            colorValue: 0xFF123456,
            dimension: TagDimension.purpose,
            isSystem: false,
            mapId: mapA.id,
          );
          await isar.tags.put(customPurposeTag);
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      // 1) SystemTagEnsurer 对有非空 tagUuid 且 !isSystem 的任意维度自定义标签跳过篡改
      await tester.runAsync(() => SystemTagEnsurer(isar).ensureForMap(mapA));
      final keptCustomPurpose = isar.tags.getSync(customPurposeTag.id)!;
      expect(keptCustomPurpose.isSystem, isFalse);
      expect(keptCustomPurpose.tagUuid, 'custom-purpose-uuid-keep');
      expect(keptCustomPurpose.colorValue, 0xFF123456);

      // 2) BuiltinAreaImporter 对系统标签下 layerId == null 记录非覆盖时不重复补建，覆盖时清理遗留记录
      final sysAreaTag = isar.tags
          .filter()
          .mapIdEqualTo(mapA.id)
          .dimensionEqualTo(TagDimension.area)
          .isSystemEqualTo(true)
          .findFirstSync()!;
      late MapArea legacyGlobalSysArea;
      await tester.runAsync(() async {
        await isar.writeTxn(() async {
          legacyGlobalSysArea = MapArea(
            name: sysAreaTag.name,
            colorValue: sysAreaTag.colorValue,
            strokes:
                '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.5,"y":0.1},{"x":0.5,"y":0.5},{"x":0.1,"y":0.5}]}]',
            mapId: mapA.id,
            layerId: null,
            tagId: sysAreaTag.id,
            createdAt: DateTime(2026, 1, 1),
          );
          await isar.mapAreas.put(legacyGlobalSysArea);
        });
        await BuiltinAreaImporter(isar).importMissingAreasForMap(mapA);
      });
      final afterNonOverwrite =
          isar.mapAreas.filter().tagIdEqualTo(sysAreaTag.id).findAllSync();
      expect(
        afterNonOverwrite.where((a) => a.layerId == null).length,
        1,
      );
      expect(
        afterNonOverwrite.where((a) => a.layerId != null),
        isEmpty,
      );

      // DefaultAreaTagDevEditorScreen 正确识别系统标签下 layerId == null 记录
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: DefaultAreaTagDevEditorScreen(gameMap: mapA),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('已配置楼层：全楼层').evaluate().isNotEmpty,
      );
      expect(find.text('已配置楼层：全楼层'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      await tester.runAsync(
        () => BuiltinAreaImporter(isar)
            .initializeForAllMaps(forceOverwrite: true),
      );
      expect(isar.mapAreas.getSync(legacyGlobalSysArea.id), isNull);

      // 3) AreaService._buildScopedAreaContext 查库取最新存活 MapArea
      final areaService = AreaService(isar);
      late MapArea scopedArea;
      await tester.runAsync(() async {
        scopedArea = await areaService.createArea(
          name: '旧名区域',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.4,"y":0.1},{"x":0.4,"y":0.4},{"x":0.1,"y":0.4}]}]',
          mapId: mapA.id,
          layerId: layerA1.id,
        );
        final snapshotCopy = MapArea(
          name: scopedArea.name,
          colorValue: scopedArea.colorValue,
          strokes: scopedArea.strokes,
          mapId: scopedArea.mapId,
          layerId: scopedArea.layerId,
          tagId: scopedArea.tagId,
          createdAt: scopedArea.createdAt,
        )..id = scopedArea.id;

        await areaService.updateArea(
          area: scopedArea,
          name: '新名区域',
          colorValue: 0xFFE91E63,
          strokes:
              '[{"isShape":true,"points":[{"x":0.7,"y":0.7},{"x":0.9,"y":0.7},{"x":0.9,"y":0.9},{"x":0.7,"y":0.9}]}]',
          layerId: layerA1.id,
        );
        final evaluated = await areaService.evaluateAreaScope(snapshotCopy);
        expect(evaluated.liveArea?.name, '新名区域');
        expect(evaluated.inAreaThrowIds, isEmpty);

        await areaService.deleteArea(scopedArea);
        final afterDelete = await areaService.evaluateAreaScope(snapshotCopy);
        expect(afterDelete.previewLayer, isNull);
      });

      // 4) TagService.addTagToGrenade / setGrenadeTags 拦截跨图与已删标签且不写孤儿
      final tagService = TagService(isar);
      late Tag otherMapTag;
      late Tag liveMapATag;
      await tester.runAsync(() async {
        otherMapTag = await tagService.createTag(mapB.id, '异图标签', 0xFFFF0000);
        liveMapATag = await tagService.createTag(mapA.id, '同图有效标', 0xFF00FF00);
        await tagService.addTagToGrenade(gA.id, otherMapTag.id);
        await tagService.addTagToGrenade(gA.id, 999999);
        expect(await tagService.getGrenadeTagIds(gA.id), isEmpty);

        await tagService.setGrenadeTags(
          gA.id,
          {otherMapTag.id, 999999, liveMapATag.id},
        );
        expect(
            await tagService.getGrenadeTagIds(gA.id), equals({liveMapATag.id}));
      });

      // 5) resolveDisplayedTagIds 过滤孤儿 ID，GrenadeTagEditor 订阅 tags/grenadeTags 实时刷新
      expect(
        resolveDisplayedTagIds(
          allTags: [liveMapATag],
          selectedIds: {liveMapATag.id, 999999},
          grenadeTeam: TeamType.ct,
        ),
        equals({liveMapATag.id}),
      );

      await tester.runAsync(() async {
        await isar.writeTxn(() async {
          await isar.grenadeTags
              .put(GrenadeTag(grenadeId: gA.id, tagId: 888888));
        });
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: GrenadeTagEditor(
              grenadeId: gA.id,
              mapId: mapA.id,
              tagService: tagService,
              grenadeTeam: gA.team,
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('2 个已选').evaluate().isNotEmpty,
      );
      expect(find.text('2 个已选'), findsOneWidget);
      if (find.byIcon(Icons.expand_more).evaluate().isNotEmpty) {
        await tester.tap(find.byIcon(Icons.expand_more));
        await tester.pump();
      }
      expect(find.text('同图有效标'), findsOneWidget);

      await tester.runAsync(() async {
        final extraTag =
            await tagService.createTag(mapA.id, '外部新增标', 0xFF009688);
        await tagService.addTagToGrenade(gA.id, extraTag.id);
      });
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('3 个已选').evaluate().isNotEmpty,
      );
      expect(find.text('外部新增标'), findsOneWidget);
      expect(find.text('3 个已选'), findsOneWidget);
    });

    testWidgets(
        'TagEditDialog、TagGroupList、SelectableTagChip 与 AreaPreviewHeader 在窄屏超长文案下不溢出',
        (tester) async {
      tester.view.physicalSize = const Size(260, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final longTag = Tag(
        tagUuid: 'long-tag-uuid-1',
        name: '超级无敌非常长用来测试窄屏省略显示防止溢出的自定义标签名称',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.custom,
        isSystem: true,
        mapId: 1,
      );
      TagDimension.setName(
        TagDimension.custom,
        '超长自定义标签分组名称用于验证窄屏不触发RenderFlex溢出',
      );
      addTearDown(() => TagDimension.setName(TagDimension.custom, ''));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                AreaPreviewHeader(
                  displayMatched: 12,
                  displayTotal: 34,
                  showImpact: false,
                  tagByImpact: false,
                  showOnlyMatched: true,
                  onShowImpactChanged: (_) {},
                  onTagByImpactChanged: (_) {},
                  onShowOnlyMatchedChanged: (_) {},
                ),
                SelectableTagChip(
                  tag: longTag,
                  selected: true,
                  onTap: () {},
                ),
                Expanded(
                  child: TagGroupList(
                    tags: [longTag],
                    onRenameGroup: (_) {},
                    onEditTag: (_) {},
                    onDeleteTag: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: TagEditDialog(
              initialDimension: TagDimension.area,
              areaTemplateOptions: [
                AreaTemplateOption(
                  areaId: 1,
                  label: '超长已有区域模板名称用于验证DropdownButtonFormField在窄弹窗中不会触发文本溢出',
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('仅创建标签（稍后配置）'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('复用已有区域数据').last);
      await tester.pumpAndSettle();
      expect(find.text('选择已有区域数据'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'AreaManagerScreen 与 DefaultAreaTagDevEditorScreen 加载异常不永久转圈且入口防连点',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Tag sysAreaTag;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r12_s5_lock_');
        realIsar = await _openTestIsar(
          tempDir,
          'r12_s5_lock_${DateTime.now().microsecondsSinceEpoch}',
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
          sysAreaTag = Tag(
            tagUuid: 'r12-s5-sys-area-1',
            name: '防连点测试区',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            isSystem: true,
            mapId: map.id,
          );
          await realIsar.tags.put(sysAreaTag);
          await realIsar.mapAreas.put(
            MapArea(
              name: '防连点测试区',
              colorValue: 0xFF4CAF50,
              strokes:
                  '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.3,"y":0.1},{"x":0.2,"y":0.3}]}]',
              mapId: map.id,
              layerId: layer.id,
              tagId: sysAreaTag.id,
              createdAt: DateTime.now(),
            ),
          );
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      final failingIsar = _AreaPreviewInterceptIsar(
        realIsar,
        throwOnMapAreasCollection: true,
      );

      // 1) AreaManagerScreen 加载异常时退出转圈并弹出错误提示
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(failingIsar)],
          child: MaterialApp(home: AreaManagerScreen(gameMap: map)),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.textContaining('加载区域失败'), findsOneWidget);

      // 2) AreaManagerScreen 正常加载后快速连点开发编辑器入口只打开 1 个页面
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: AreaManagerScreen(
              key: const ValueKey('area_mgr_normal'),
              gameMap: map,
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('防连点测试区').evaluate().isNotEmpty,
      );

      await tester.tap(find.byTooltip('默认标签开发编辑器'));
      await tester.tap(find.byTooltip('默认标签开发编辑器'));
      await _pumpUntilSettledSafely(
        tester,
        until: () =>
            find.byType(DefaultAreaTagDevEditorScreen).evaluate().isNotEmpty,
      );
      expect(find.byType(DefaultAreaTagDevEditorScreen), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      // 3) DefaultAreaTagDevEditorScreen 加载异常时退出转圈，正常时导出入口防连点
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(failingIsar)],
          child: MaterialApp(
            home: DefaultAreaTagDevEditorScreen(
              key: const ValueKey('dev_editor_fail'),
              gameMap: map,
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.textContaining('加载默认区域失败'), findsOneWidget);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: DefaultAreaTagDevEditorScreen(
              key: const ValueKey('dev_editor_lock'),
              gameMap: map,
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('防连点测试区').evaluate().isNotEmpty,
      );

      await tester.tap(find.byTooltip('导出当前地图默认区域常量'));
      await tester.tap(find.byTooltip('导出当前地图默认区域常量'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('导出当前地图默认区域常量').evaluate().isNotEmpty,
      );
      expect(find.text('导出当前地图默认区域常量'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('TagManagerScreen 加载异常不永久转圈、退页关库安全且删改异常不吞原错', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late Tag tagA;
      late Tag tagB;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r13_s5_tag_err_');
        realIsar = await _openTestIsar(
          tempDir,
          'r13_s5_tag_err_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        tagA = Tag(
          tagUuid: 'r13-s5-tag-a',
          name: '标签A',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          mapId: 1,
        );
        tagB = Tag(
          tagUuid: 'r13-s5-tag-b',
          name: '标签B',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.custom,
          mapId: 1,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          tagA.mapId = map.id;
          tagB.mapId = map.id;
          await realIsar.tags.putAll([tagA, tagB]);
        });
      });

      var isarClosedInTest = false;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        if (!isarClosedInTest) {
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
        }
      });

      final failingTagsIsar = _AreaPreviewInterceptIsar(
        realIsar,
        throwOnTagsCollection: true,
      );

      // 初始化读取标签集合抛错时应退出转圈并弹出提示
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(failingTagsIsar)],
          child: MaterialApp(
            home: TagManagerScreen(mapId: map.id, mapName: map.name),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.textContaining('初始化标签失败'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      // 正常加载后编辑重名报错不吞错，且删除 writeTxn 报错弹出删除失败提示
      var throwOnDeleteTxn = false;
      final txnInterceptIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onWriteTxn: <T>(run) async {
          if (throwOnDeleteTxn) {
            throw StateError('模拟删除失败');
          }
          return run();
        },
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(txnInterceptIsar)],
          child: MaterialApp(
            home: TagManagerScreen(
              key: const ValueKey('tag_mgr_err_recover'),
              mapId: map.id,
              mapName: map.name,
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('标签A').evaluate().isNotEmpty,
      );

      await tester.tap(find.text('标签A'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('编辑标签').evaluate().isNotEmpty,
      );
      await tester.enterText(find.widgetWithText(TextField, '标签名称'), '标签B');
      await tester.tap(find.text('保存'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.textContaining('当前分组下已存在同名标签').evaluate().isNotEmpty,
      );
      expect(find.textContaining('当前分组下已存在同名标签'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();

      throwOnDeleteTxn = true;
      await tester.longPress(find.text('标签A'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除标签').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('删除').last);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.textContaining('删除标签失败：模拟删除失败').evaluate().isNotEmpty,
      );
      expect(find.textContaining('删除标签失败：模拟删除失败'), findsOneWidget);

      // 确认删除弹窗打开后关闭数据库再点确认，应安全退出且不抛 IsarError
      throwOnDeleteTxn = false;
      await tester.longPress(find.text('标签A'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除标签').evaluate().isNotEmpty,
      );
      await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      isarClosedInTest = true;
      await tester.tap(find.text('删除').last);
      await _pumpUntilSettledSafely(tester,
          frames: 8, extraFramesAfterMatch: 4);
      expect(tester.takeException(), isNull);
    });

    testWidgets('TagManagerScreen 退页并关闭 Isar 后未完成初始化不触发 IsarError',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r13_s5_close_');
        realIsar = await _openTestIsar(
          tempDir,
          'r13_s5_close_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Inferno', backgroundPath: '');
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
        });
      });

      final gate = Completer<void>();
      final gatedIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onGetMap: (fetch) async {
          await gate.future;
          return fetch();
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(gatedIsar)],
          child: MaterialApp(
            home: TagManagerScreen(mapId: map.id, mapName: map.name),
          ),
        ),
      );
      await tester.pump();

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      gate.complete();
      await _pumpUntilSettledSafely(tester,
          frames: 8, extraFramesAfterMatch: 4);
      expect(tester.takeException(), isNull);
    });

    testWidgets('TagManagerScreen 重命名分组持有弹窗互斥锁且取消后恢复可操作', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r13_s5_rename_');
        realIsar = await _openTestIsar(
          tempDir,
          'r13_s5_rename_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Dust2', backgroundPath: '');
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.tags.put(
            Tag(
              tagUuid: 'r13-s5-rename-tag',
              name: '互斥分组测试标',
              colorValue: 0xFF4CAF50,
              dimension: TagDimension.custom,
              mapId: map.id,
            ),
          );
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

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
        until: () => find.text('互斥分组测试标').evaluate().isNotEmpty,
      );

      await tester.tap(find.byIcon(Icons.edit).first);
      await tester.tap(find.byIcon(Icons.edit).first, warnIfMissed: false);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('重命名分组').evaluate().isNotEmpty,
      );
      expect(find.text('重命名分组'), findsOneWidget);

      final addBtnLocked = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.add),
      );
      expect(addBtnLocked.onPressed, isNull);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      final addBtnUnlocked = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.add),
      );
      expect(addBtnUnlocked.onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('QuickCreateTagDialog 与三处 _selectLayer 在矮视口与多楼层下可滚动不溢出',
        (tester) async {
      tester.view.physicalSize = const Size(360, 260);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // 1) QuickCreateTagDialog 在矮视口+软键盘挤压下可滚动不溢出
      QuickTagDraft? createdDraft;
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 260),
              viewInsets: EdgeInsets.only(bottom: 70),
            ),
            child: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      createdDraft = await showDialog<QuickTagDraft>(
                        context: context,
                        builder: (_) => const QuickCreateTagDialog(),
                      );
                    },
                    child: const Text('打开快速创建'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开快速创建'));
      await tester.pumpAndSettle();
      expect(find.text('快速创建标签'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.enterText(find.byType(TextField), '矮屏标签');
      await tester.ensureVisible(find.text('创建'));
      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();
      expect(createdDraft?.name, '矮屏标签');
      expect(tester.takeException(), isNull);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late List<MapLayer> layers;
      late Tag areaTag;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r13_s5_layers_');
        realIsar = await _openTestIsar(
          tempDir,
          'r13_s5_layers_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'MultiFloorMap', backgroundPath: '');
        layers = List.generate(
          8,
          (i) => MapLayer(name: '楼层${i + 1}', assetPath: '', sortOrder: i),
        );
        areaTag = Tag(
          tagUuid: 'r13-s5-layer-area-tag',
          name: '多楼层模板区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: 1,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll(layers);
          for (final l in layers) {
            l.map.value = map;
            await l.map.save();
            map.layers.add(l);
          }
          await map.layers.save();
          areaTag.mapId = map.id;
          await realIsar.tags.put(areaTag);
          await realIsar.mapAreas.put(
            MapArea(
              name: '多楼层模板区',
              colorValue: 0xFF4CAF50,
              strokes:
                  '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.4,"y":0.4}]}]',
              mapId: map.id,
              layerId: null,
              tagId: areaTag.id,
              createdAt: DateTime.now(),
            ),
          );
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      // 2) AreaManagerScreen._selectLayer 在 8 个楼层和 260px 矮视口下不溢出
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(home: AreaManagerScreen(gameMap: map)),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('新建区域').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('新建区域'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('选择楼层').evaluate().isNotEmpty,
      );
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('楼层8'));
      await tester.tap(find.text('楼层8'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(AreaDrawScreen).evaluate().isNotEmpty,
      );
      expect(tester.takeException(), isNull);

      // 3) AreaDrawScreen._selectLayer 在 8 个楼层和 260px 矮视口下不溢出
      tester.view.physicalSize = const Size(520, 260);
      await tester.pump();
      await tester.tap(find.byTooltip('切换所属楼层'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('选择区域所属楼层').evaluate().isNotEmpty,
      );
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('楼层1'));
      await tester.tap(find.text('楼层1'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('选择区域所属楼层').evaluate().isEmpty,
      );
      expect(tester.takeException(), isNull);

      // 4) TagManagerScreen._selectLayer 在 8 个楼层和矮视口下不溢出
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      tester.view.physicalSize = const Size(420, 260);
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
        until: () => find.text('多楼层模板区').evaluate().isNotEmpty,
      );
      await tester.tap(find.byIcon(Icons.add));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('新建标签').evaluate().isNotEmpty,
      );
      await tester.enterText(
        find.widgetWithText(TextField, '标签名称'),
        '矮屏复用区域',
      );
      await tester.ensureVisible(
        find.text(TagDimension.getName(TagDimension.custom)),
      );
      await tester.tap(find.text(TagDimension.getName(TagDimension.custom)));
      await tester.pumpAndSettle();
      await tester.tap(find.text(TagDimension.getName(TagDimension.area)).last);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('仅创建标签（稍后配置）'));
      await tester.tap(find.text('仅创建标签（稍后配置）'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('复用已有区域数据').last);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('选择已有区域数据'));
      await tester.tap(find.text('选择已有区域数据'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('多楼层模板区').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('创建'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('选择楼层').evaluate().isNotEmpty,
      );
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('楼层8'));
      await tester.tap(find.text('楼层8'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('矮屏复用区域').evaluate().isNotEmpty,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('R15-S5-01 全部目标弹窗在矮视口下可滚动不溢出且 0 异常', (tester) async {
      tester.view.physicalSize = const Size(360, 260);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;
      late Tag sysAreaTag;
      late Tag customAreaTag;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r15_s5_01_');
        realIsar = await _openTestIsar(
          tempDir,
          'r15_s5_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer1 = MapLayer(name: '楼层A', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '楼层B', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
          sysAreaTag = Tag(
            tagUuid: 'r15-s5-sys-tag',
            name: '预设多楼层区域',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            isSystem: true,
            mapId: map.id,
          );
          customAreaTag = Tag(
            tagUuid: 'r15-s5-custom-tag',
            name: '自定义区域超长名称用于测试矮视口可滚动弹窗不溢出',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.area,
            isSystem: false,
            mapId: map.id,
          );
          await realIsar.tags.putAll([sysAreaTag, customAreaTag]);
          await realIsar.mapAreas.putAll([
            MapArea(
              name: sysAreaTag.name,
              colorValue: 0xFF4CAF50,
              strokes:
                  '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.3,"y":0.1},{"x":0.2,"y":0.3}]}]',
              mapId: map.id,
              layerId: layer1.id,
              tagId: sysAreaTag.id,
              createdAt: DateTime.now(),
            ),
            MapArea(
              name: sysAreaTag.name,
              colorValue: 0xFF4CAF50,
              strokes:
                  '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]',
              mapId: map.id,
              layerId: layer2.id,
              tagId: sysAreaTag.id,
              createdAt: DateTime.now(),
            ),
            MapArea(
              name: customAreaTag.name,
              colorValue: 0xFF2196F3,
              strokes:
                  '[{"isShape":true,"points":[{"x":0.5,"y":0.5},{"x":0.7,"y":0.5},{"x":0.6,"y":0.7}]}]',
              mapId: map.id,
              layerId: layer1.id,
              tagId: customAreaTag.id,
              createdAt: DateTime.now(),
            ),
          ]);
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      // 验证 tag_manager_dialogs 的三类弹窗在矮视口不溢出
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 260),
              viewInsets: EdgeInsets.only(bottom: 60),
            ),
            child: Builder(
              builder: (context) => Scaffold(
                body: Wrap(
                  children: [
                    ElevatedButton(
                      onPressed: () =>
                          showDeleteTagConfirmDialog(context, customAreaTag, 3),
                      child: const Text('删标'),
                    ),
                    ElevatedButton(
                      onPressed: () =>
                          showRenameTagGroupDialog(context, TagDimension.area),
                      child: const Text('改组'),
                    ),
                    ElevatedButton(
                      onPressed: () => showDialog<void>(
                        context: context,
                        builder: (_) => const TagEditDialog(
                          initialDimension: TagDimension.area,
                          areaTemplateOptions: [
                            AreaTemplateOption(areaId: 1, label: '模板区1'),
                          ],
                        ),
                      ),
                      child: const Text('编标'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('删标'));
      await tester.pumpAndSettle();
      expect(find.text('删除标签'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('改组'));
      await tester.pumpAndSettle();
      expect(find.text('重命名分组'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      tester.view.physicalSize = const Size(360, 320);
      await tester.pump();
      await tester.tap(find.text('编标'));
      await tester.pumpAndSettle();
      expect(find.text('新建标签'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // 验证 AreaManagerScreen 的删除区域与全图自动打标模式弹窗
      tester.view.physicalSize = const Size(360, 260);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(home: AreaManagerScreen(gameMap: map)),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byTooltip('全图自动添加区域标签').evaluate().isNotEmpty,
      );
      await tester.tap(find.byTooltip('全图自动添加区域标签'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('全图自动添加区域标签').evaluate().isNotEmpty,
      );
      expect(find.text('全图自动添加区域标签'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byIcon(Icons.delete_outline).first);
      await tester.tap(find.byIcon(Icons.delete_outline).first);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除区域').evaluate().isNotEmpty,
      );
      expect(find.text('删除区域'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // 验证 DefaultAreaTagDevEditorScreen 的选层、删除与导出常量弹窗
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
        until: () => find.byTooltip('导出当前地图默认区域常量').evaluate().isNotEmpty,
      );
      await tester.tap(find.byTooltip('导出当前地图默认区域常量'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('导出当前地图默认区域常量').evaluate().isNotEmpty,
      );
      expect(find.text('导出当前地图默认区域常量'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byTooltip('删除区域几何').first);
      await tester.tap(find.byTooltip('删除区域几何').first);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('选择要删除的楼层区域').evaluate().isNotEmpty,
      );
      expect(find.text('选择要删除的楼层区域'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('楼层A').last);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除区域数据').evaluate().isNotEmpty,
      );
      expect(find.text('删除区域数据'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // 验证 AreaDrawScreen 返回放弃更改弹窗
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.push<void>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => AreaDrawScreen(
                          gameMap: map,
                          layer: layer1,
                        ),
                      ),
                    );
                  },
                  child: const Text('去绘制'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('去绘制'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(AreaDrawScreen).evaluate().isNotEmpty,
      );
      await tester.enterText(find.byType(TextField).first, '未保存草稿');
      await tester.pump();
      await tester.binding.handlePopRoute();
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('放弃未保存的更改？').evaluate().isNotEmpty,
      );
      expect(find.text('放弃未保存的更改？'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('R15-S5-02 _loadTagBoundAreas 关库与异常恢复安全且不永久转圈', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;
      late Tag areaTag;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r15_s5_02_');
        realIsar = await _openTestIsar(
          tempDir,
          'r15_s5_02_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Inferno', backgroundPath: '');
        layer1 = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
          areaTag = Tag(
            tagUuid: 'r15-s5-02-tag',
            name: '关库安全测试区',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            mapId: map.id,
          );
          await realIsar.tags.put(areaTag);
        });
      });

      var isarClosed = false;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        if (!isarClosed) {
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
        }
      });

      // 1) 入口 isOpen == false 时安全返回并退出加载遮罩
      final closedProxyIsar = _AreaPreviewInterceptIsar(
        realIsar,
        overrideIsOpen: false,
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(closedProxyIsar)],
          child: MaterialApp(
            home: AreaDrawScreen(
              key: const ValueKey('draw_closed_entry'),
              gameMap: map,
              layer: layer1,
              existingTagId: areaTag.id,
              initialName: areaTag.name,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(tester.takeException(), isNull);

      // 2) 查询集合抛 IsarError 时由 catch 兜底并复位加载态
      final errorIsar = _AreaPreviewInterceptIsar(
        realIsar,
        throwOnMapAreasCollection: true,
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(errorIsar)],
          child: MaterialApp(
            home: AreaDrawScreen(
              key: const ValueKey('draw_query_error'),
              gameMap: map,
              layer: layer1,
              existingTagId: areaTag.id,
              initialName: areaTag.name,
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.textContaining('加载标签区域失败').evaluate().isNotEmpty,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.textContaining('加载标签区域失败'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 3) 异步查询挂起期间关闭 Isar，await 恢复后安全退出且无未捕获 IsarError
      final queryGate = Completer<void>();
      final gatedIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onQueryMapAreas: (fetch) async {
          final result = await fetch();
          await queryGate.future;
          return result;
        },
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(gatedIsar)],
          child: MaterialApp(
            home: AreaDrawScreen(
              key: const ValueKey('draw_close_midflight'),
              gameMap: map,
              layer: layer1,
              existingTagId: areaTag.id,
              initialName: areaTag.name,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      isarClosed = true;
      queryGate.complete();
      await _pumpUntilSettledSafely(tester,
          frames: 8, extraFramesAfterMatch: 4);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R15-S5-03 AreaDrawScreen 切换楼层与调色板连点仅弹出单层弹窗并正常解锁',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r15_s5_03_');
        realIsar = await _openTestIsar(
          tempDir,
          'r15_s5_03_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Overpass', backgroundPath: '');
        layer1 = MapLayer(name: 'A区层', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: 'B区层', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: AreaDrawScreen(gameMap: map, layer: layer1),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byTooltip('切换所属楼层').evaluate().isNotEmpty,
      );

      // 1) 快速连点切换所属楼层仅弹出单层楼层弹窗，选完后恢复可点击
      await tester.tap(find.byTooltip('切换所属楼层'));
      await tester.tap(find.byTooltip('切换所属楼层'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('选择区域所属楼层'), findsOneWidget);
      await tester.tap(find.text('B区层'));
      await tester.pumpAndSettle();
      expect(find.text('选择区域所属楼层'), findsNothing);
      expect(find.text('绘制区域 - B区层'), findsOneWidget);

      // 2) 快速连点调色板仅弹出单层颜色选择弹窗，取消后可再次打开
      await tester.tap(find.byIcon(Icons.palette));
      await tester.tap(find.byIcon(Icons.palette), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('选择颜色'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('选择颜色'), findsNothing);

      await tester.tap(find.byIcon(Icons.palette));
      await tester.pumpAndSettle();
      expect(find.text('选择颜色'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('R16-S5-01 showAreaMatchedGrenadesSheet 矮视口下命中6个道具完整展示且0溢出异常',
        (tester) async {
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final items = List.generate(
        6,
        (i) => Grenade(
          title: '命中道具标题-${i + 1}-超长名称防截断测试',
          type: GrenadeType.smoke,
          xRatio: 0.5,
          yRatio: 0.5,
        )..description = '爆点描述-${i + 1}',
      );

      for (final viewportSize in const [
        Size(360, 320),
        Size(360, 200),
        Size(800, 600),
      ]) {
        tester.view.physicalSize = viewportSize;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () =>
                        showAreaMatchedGrenadesSheet(context, items),
                    child: const Text('打开命中列表'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('打开命中列表'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('命中道具（6）'), findsOneWidget);
        expect(find.text(items.first.title), findsOneWidget);

        // 逐项滚入视口验证内层 ListView 与外层 SingleChildScrollView 互不冲突
        final listScrollable = find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        );
        for (final item in items) {
          await tester.scrollUntilVisible(
            find.text(item.title),
            80,
            scrollable: listScrollable,
          );
          await tester.pumpAndSettle();
          expect(find.text(item.title), findsOneWidget);
          expect(tester.takeException(), isNull);
        }

        // 关闭弹窗以重置下一视口验证
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.text('命中道具（6）'), findsNothing);
        expect(tester.takeException(), isNull);
      }
    });
  });

  group('R19-S5-01/02 同帧连点防叠开与防穿透退页回归', () {
    testWidgets('R19-S5-01 AreaDrawScreen 爆点保存、选层与放弃更改弹窗同帧连点不穿透宿主页',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r19_s5_01_');
        realIsar = await _openTestIsar(
          tempDir,
          'r19_s5_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'MirageR19', backgroundPath: '');
        layer1 = MapLayer(name: '一层', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '二层', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      var impactResultCount = 0;
      Map<String, dynamic>? lastImpactResult;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Column(
                  children: [
                    const Text('宿主页-DrawHost'),
                    ElevatedButton(
                      onPressed: () async {
                        final res = await Navigator.push<Map<String, dynamic>>(
                          ctx,
                          MaterialPageRoute(
                            builder: (_) =>
                                AreaDrawScreen.impactArea(layer: layer1),
                          ),
                        );
                        impactResultCount++;
                        lastImpactResult = res;
                      },
                      child: const Text('进入爆点绘制'),
                    ),
                    ElevatedButton(
                      onPressed: () => Navigator.push<bool>(
                        ctx,
                        MaterialPageRoute(
                          builder: (_) =>
                              AreaDrawScreen(gameMap: map, layer: layer1),
                        ),
                      ),
                      child: const Text('进入区域绘制'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      // 1) 爆点模式同帧连点保存仅关闭当前页，不穿透弹出宿主页
      await tester.tap(find.text('进入爆点绘制'));
      await tester.pumpAndSettle();
      expect(find.text('绘制爆点区域'), findsOneWidget);
      await tester.tap(find.text('保存'));
      await tester.tap(find.text('保存'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.byType(AreaDrawScreen), findsNothing);
      expect(find.text('宿主页-DrawHost'), findsOneWidget);
      expect(impactResultCount, 1);
      expect(lastImpactResult, equals({'strokes': null}));

      // 2) 区域模式选层弹窗同帧连点不穿透，再触发未保存放弃弹窗同帧连点不穿透
      await tester.tap(find.text('进入区域绘制'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('切换所属楼层'));
      await tester.pumpAndSettle();
      expect(find.text('选择区域所属楼层'), findsOneWidget);
      await tester.tap(find.text('二层'));
      await tester.tap(find.text('二层'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('选择区域所属楼层'), findsNothing);
      expect(find.text('绘制区域 - 二层'), findsOneWidget);

      await tester.enterText(find.byType(TextField).first, '同帧放弃');
      await tester.pump();
      unawaited(
        Navigator.maybePop(tester.element(find.byType(AreaDrawScreen))),
      );
      await tester.pumpAndSettle();
      expect(find.text('放弃未保存的更改？'), findsOneWidget);

      // 同帧连点“继续编辑”后页面仍停留，且宿主页未受影响
      await tester.tap(find.text('继续编辑'));
      await tester.tap(find.text('继续编辑'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('放弃未保存的更改？'), findsNothing);
      expect(find.byType(AreaDrawScreen), findsOneWidget);

      // 再次触发返回并同帧连点“放弃更改”，只退出绘制页并保留宿主页
      unawaited(
        Navigator.maybePop(tester.element(find.byType(AreaDrawScreen))),
      );
      await tester.pumpAndSettle();
      expect(find.text('放弃未保存的更改？'), findsOneWidget);
      await tester.tap(find.text('放弃更改'));
      await tester.tap(find.text('放弃更改'), warnIfMissed: false);
      await tester.pumpAndSettle();
      // 3) 再进入区域模式，输入名称并绘制后同帧连点保存不穿透宿主页
      await tester.tap(find.text('进入区域绘制'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '普通模式同帧保存');
      await tester.tap(find.text('画笔'));
      await tester.pump();
      final paintRect = tester.getRect(
        find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is AreaStrokePainter,
        ),
      );
      final drawGesture = await tester.startGesture(paintRect.center);
      await drawGesture.moveBy(const Offset(50, 20));
      await drawGesture.up();
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.tap(find.text('保存'), warnIfMissed: false);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(AreaDrawScreen).evaluate().isEmpty,
      );
      expect(find.byType(AreaDrawScreen), findsNothing);
      expect(find.text('宿主页-DrawHost'), findsOneWidget);
      expect(realIsar.mapAreas.countSync(), 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R19-S5-02 AreaManagerScreen 选层、自动打标与删除确认弹窗同帧连点不穿透宿主页',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r19_s5_02_am_');
        realIsar = await _openTestIsar(
          tempDir,
          'r19_s5_02_am_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'InfernoR19', backgroundPath: '');
        layer1 = MapLayer(name: '楼层一', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '楼层二', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
        });
        await AreaService(realIsar).createArea(
          name: '中路区域',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]',
          mapId: map.id,
          layerId: layer1.id,
        );
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () => Navigator.push<void>(
                    ctx,
                    MaterialPageRoute(
                      builder: (_) => AreaManagerScreen(gameMap: map),
                    ),
                  ),
                  child: const Text('打开区域管理'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开区域管理'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('中路区域').evaluate().isNotEmpty,
      );

      // 1) 新建区域选层弹窗同帧连点仅打开单层绘制页
      await tester.tap(find.text('新建区域'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('选择楼层').evaluate().isNotEmpty,
      );
      expect(find.text('选择楼层'), findsOneWidget);
      await tester.tap(find.text('楼层一'));
      await tester.tap(find.text('楼层一'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.byType(AreaDrawScreen), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(AreaManagerScreen), findsOneWidget);

      // 2) 自动打标模式弹窗同帧连点取消不穿透弹出 AreaManagerScreen
      await tester.tap(find.byTooltip('全图自动添加区域标签'));
      await tester.pumpAndSettle();
      expect(find.text('全图自动添加区域标签'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('全图自动添加区域标签'), findsNothing);
      expect(find.byType(AreaManagerScreen), findsOneWidget);

      // 3) 删除区域弹窗同帧连点删除不穿透弹出 AreaManagerScreen
      await tester.tap(find.byIcon(Icons.delete_outline).first);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除区域').evaluate().isNotEmpty,
      );
      expect(find.text('删除区域'), findsOneWidget);
      await tester.tap(find.text('删除'));
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('暂无区域').evaluate().isNotEmpty,
      );
      expect(find.byType(AreaManagerScreen), findsOneWidget);
      expect(realIsar.mapAreas.countSync(), 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R19-S5-02 TagEditDialog 与 TagManager 弹窗同帧连点不叠开也不穿透宿主页',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r19_s5_02_tm_');
        realIsar = await _openTestIsar(
          tempDir,
          'r19_s5_02_tm_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Dust2R19', backgroundPath: '');
        layer1 = MapLayer(name: 'A层', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: 'B层', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () => Navigator.push<void>(
                    ctx,
                    MaterialPageRoute(
                      builder: (_) =>
                          TagManagerScreen(mapId: map.id, mapName: map.name),
                    ),
                  ),
                  child: const Text('打开标签管理'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开标签管理'));
      await _pumpUntilSettledSafely(
        tester,
        until: () =>
            find.byTooltip('新建标签').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      // 1) 同帧连点新建标签仅弹出单个 TagEditDialog
      await tester.tap(find.byTooltip('新建标签'));
      await tester.tap(find.byTooltip('新建标签'), warnIfMissed: false);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(TagEditDialog).evaluate().isNotEmpty,
      );
      expect(find.byType(TagEditDialog), findsOneWidget);

      // 空名称提交仅校验失败，不提前闭合，填名后同帧连点创建不穿透 TagManagerScreen
      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();
      expect(find.byType(TagEditDialog), findsOneWidget);
      await tester.enterText(
        find.descendant(
          of: find.byType(TagEditDialog),
          matching: find.byType(TextField),
        ),
        '同帧新建标签',
      );
      await tester.tap(find.text('创建'));
      await tester.tap(find.text('创建'), warnIfMissed: false);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('同帧新建标签').evaluate().isNotEmpty,
      );
      expect(find.byType(TagEditDialog), findsNothing);
      expect(find.byType(TagManagerScreen), findsOneWidget);

      // 2) 分组重命名弹窗同帧连点不穿透
      await tester.tap(find.byIcon(Icons.edit).first);
      await tester.pumpAndSettle();
      expect(find.text('重命名分组'), findsOneWidget);
      await tester.tap(find.text('保存'));
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('重命名分组'), findsNothing);
      expect(find.byType(TagManagerScreen), findsOneWidget);

      // 3) 编辑转删除标签与删除确认弹窗同帧连点不穿透
      await tester.tap(find.text('同帧新建标签'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(TagEditDialog).evaluate().isNotEmpty,
      );
      await tester.tap(find.text('删除'));
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除标签').evaluate().isNotEmpty,
      );
      expect(find.text('删除标签'), findsOneWidget);
      await tester.tap(find.text('删除').last);
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('同帧新建标签').evaluate().isEmpty,
      );
      expect(find.byType(TagManagerScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'R19-S5-02 GrenadeTagEditor._createQuickTag 与 QuickCreateTagDialog 同帧连点不叠开也不穿透宿主页',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r19_s5_02_qe_');
        realIsar = await _openTestIsar(
          tempDir,
          'r19_s5_02_qe_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'AncientR19', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '中路烟',
          type: GrenadeType.smoke,
          xRatio: 0.5,
          yRatio: 0.5,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          grenade.layer.value = layer;
          await realIsar.grenades.put(grenade);
          await grenade.layer.save();
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      final tagService = TagService(realIsar);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () => Navigator.push<void>(
                  ctx,
                  MaterialPageRoute(
                    builder: (_) => Scaffold(
                      body: GrenadeTagEditor(
                        grenadeId: grenade.id,
                        mapId: map.id,
                        tagService: tagService,
                      ),
                    ),
                  ),
                ),
                child: const Text('进入道具标签页'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('进入道具标签页'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byTooltip('快速创建标签').evaluate().isNotEmpty,
      );

      // 1) 同帧连点快速创建按钮不叠开 QuickCreateTagDialog
      await tester.tap(find.byTooltip('快速创建标签'));
      await tester.tap(find.byTooltip('快速创建标签'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.byType(QuickCreateTagDialog), findsOneWidget);

      // 2) 空名称点击创建不闭合，同帧连点取消不穿透弹出宿主页面
      await tester.tap(find.text('创建'));
      await tester.pump();
      expect(find.byType(QuickCreateTagDialog), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.byType(QuickCreateTagDialog), findsNothing);
      expect(find.byType(GrenadeTagEditor), findsOneWidget);

      // 3) 再次打开并输入名称，同帧连点创建不穿透，且成功落库绑定
      await tester.tap(find.byTooltip('快速创建标签'));
      await tester.pumpAndSettle();
      expect(find.byType(QuickCreateTagDialog), findsOneWidget);
      await tester.enterText(
        find.descendant(
          of: find.byType(QuickCreateTagDialog),
          matching: find.byType(TextField),
        ),
        '快创防穿透',
      );
      await tester.tap(find.text('创建'));
      await tester.tap(find.text('创建'), warnIfMissed: false);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('快创防穿透').evaluate().isNotEmpty,
      );
      expect(find.byType(QuickCreateTagDialog), findsNothing);
      expect(find.byType(GrenadeTagEditor), findsOneWidget);
      expect(find.text('快创防穿透'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R19-S5-02 DefaultAreaTagDevEditorScreen 选层、删除与导出弹窗同帧连点不穿透宿主页',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r19_s5_02_dev_');
        realIsar = await _openTestIsar(
          tempDir,
          'r19_s5_02_dev_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'NukeR19', backgroundPath: '');
        layer1 = MapLayer(name: '上层', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '下层', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
          final sysTag = Tag(
            tagUuid: 'r19-s5-dev-sys-area-1',
            name: '开发测试预设区',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            isSystem: true,
            mapId: map.id,
          );
          await realIsar.tags.put(sysTag);
        });
        final sysTag = await realIsar.tags
            .filter()
            .mapIdEqualTo(map.id)
            .dimensionEqualTo(TagDimension.area)
            .isSystemEqualTo(true)
            .findFirst();
        const strokes =
            '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]';
        await AreaService(realIsar).createArea(
          name: sysTag!.name,
          colorValue: sysTag.colorValue,
          strokes: strokes,
          mapId: map.id,
          layerId: layer1.id,
          existingTagId: sysTag.id,
        );
        await AreaService(realIsar).createArea(
          name: sysTag.name,
          colorValue: sysTag.colorValue,
          strokes: strokes,
          mapId: map.id,
          layerId: layer2.id,
          existingTagId: sysTag.id,
        );
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () => Navigator.push<void>(
                    ctx,
                    MaterialPageRoute(
                      builder: (_) =>
                          DefaultAreaTagDevEditorScreen(gameMap: map),
                    ),
                  ),
                  child: const Text('打开开发编辑器'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开开发编辑器'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byTooltip('导出当前地图默认区域常量').evaluate().isNotEmpty,
      );

      // 1) 导出常量弹窗同帧连点关闭不穿透
      await tester.tap(find.byTooltip('导出当前地图默认区域常量'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('导出当前地图默认区域常量').evaluate().isNotEmpty,
      );
      expect(find.text('导出当前地图默认区域常量'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.tap(find.text('关闭'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('导出当前地图默认区域常量'), findsNothing);
      expect(find.byType(DefaultAreaTagDevEditorScreen), findsOneWidget);

      // 2) 删除选层弹窗 + 删除确认弹窗同帧连点均不穿透
      await tester.tap(find.byTooltip('删除区域几何').first);
      await tester.pumpAndSettle();
      expect(find.text('选择要删除的楼层区域'), findsOneWidget);
      await tester.tap(find.text('上层'));
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('删除区域数据'), findsOneWidget);
      await tester.tap(find.text('删除'));
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除区域数据').evaluate().isEmpty,
      );
      expect(find.byType(DefaultAreaTagDevEditorScreen), findsOneWidget);
      expect(realIsar.mapAreas.countSync(), 1);
      expect(tester.takeException(), isNull);
    });
  });

  group('R24-S5 标签与区域 UI 关库安全守卫', () {
    testWidgets('GrenadeTagEditor 关库后点击芯片、角色标签及快速创建弹窗确认均安全不抛 IsarError',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r24_s5_editor_');
        realIsar = await _openTestIsar(
          tempDir,
          'r24_s5_editor_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'MirageR24', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '跳台烟',
          type: GrenadeType.smoke,
          xRatio: 0.5,
          yRatio: 0.5,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          grenade.layer.value = layer;
          await realIsar.grenades.put(grenade);
          await grenade.layer.save();
          await realIsar.tags.putAll([
            Tag(
              tagUuid: 'r24-role-ct',
              name: 'CT方',
              colorValue: 0xFF2196F3,
              dimension: TagDimension.role,
              isSystem: true,
              mapId: map.id,
            ),
            Tag(
              tagUuid: 'r24-custom-1',
              name: '常规烟',
              colorValue: 0xFF4CAF50,
              dimension: TagDimension.custom,
              mapId: map.id,
            ),
          ]);
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      final tagService = TagService(realIsar);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: GrenadeTagEditor(
              grenadeId: grenade.id,
              mapId: map.id,
              tagService: tagService,
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('常规烟').evaluate().isNotEmpty,
      );
      expect(find.text('CT方'), findsOneWidget);
      expect(find.text('常规烟'), findsOneWidget);

      // 打开快速创建弹窗后，在提交前关闭 Isar
      await tester.tap(find.byTooltip('快速创建标签'));
      await tester.pumpAndSettle();
      expect(find.byType(QuickCreateTagDialog), findsOneWidget);
      await tester.enterText(
        find.descendant(
          of: find.byType(QuickCreateTagDialog),
          matching: find.byType(TextField),
        ),
        '关库测试标',
      );
      await tester.runAsync(() => realIsar.close());
      await tester.tap(find.text('创建'));
      await _pumpUntilSettledSafely(tester);
      expect(find.byType(QuickCreateTagDialog), findsNothing);

      // 关库态点击普通标签芯片、角色标签芯片及快速创建入口均安全无异常
      await tester.tap(find.text('常规烟'));
      await tester.tap(find.text('CT方'));
      await tester.tap(find.byTooltip('快速创建标签'));
      await _pumpUntilSettledSafely(tester);
      expect(find.byType(QuickCreateTagDialog), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('TagManagerScreen 弹窗确认前关库安全返回且不抛 IsarError', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r24_s5_tm_');
        realIsar = await _openTestIsar(
          tempDir,
          'r24_s5_tm_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'InfernoR24', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.tags.put(
            Tag(
              tagUuid: 'r24-tm-custom-1',
              name: '待删标签',
              colorValue: 0xFF4CAF50,
              dimension: TagDimension.custom,
              mapId: map.id,
            ),
          );
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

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
        until: () => find.text('待删标签').evaluate().isNotEmpty,
      );

      // 打开删除标签确认弹窗，并在确认删除前关闭 Isar
      await tester.tap(find.text('待删标签'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(TagEditDialog).evaluate().isNotEmpty,
      );
      await tester.tap(find.text('删除'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除标签').evaluate().isNotEmpty,
      );
      await tester.runAsync(() => realIsar.close());
      await tester.tap(find.text('删除').last);
      await _pumpUntilSettledSafely(tester);
      expect(find.byType(TagManagerScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'AreaManagerScreen、DefaultAreaTagDevEditorScreen 与 AreaAutoTagPreviewScreen 关库态安全不崩溃',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapArea area;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r24_s5_areas_');
        realIsar = await _openTestIsar(
          tempDir,
          'r24_s5_areas_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
        final sysAreaTag = await realIsar.tags
            .filter()
            .mapIdEqualTo(map.id)
            .dimensionEqualTo(TagDimension.area)
            .isSystemEqualTo(true)
            .findFirst();
        area = await AreaService(realIsar).createArea(
          name: sysAreaTag!.name,
          colorValue: sysAreaTag.colorValue,
          strokes:
              '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]',
          mapId: map.id,
          layerId: layer.id,
          existingTagId: sysAreaTag.id,
        );
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      // 1) AreaManagerScreen 删除弹窗确认前关库安全返回
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(home: AreaManagerScreen(gameMap: map)),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text(area.name).evaluate().isNotEmpty,
      );
      await tester.tap(find.byIcon(Icons.delete_outline).first);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除区域').evaluate().isNotEmpty,
      );
      await tester.runAsync(() => realIsar.close());
      await tester.tap(find.text('删除'));
      await _pumpUntilSettledSafely(tester);
      expect(find.byType(AreaManagerScreen), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2) 关库态加载 DefaultAreaTagDevEditorScreen 与 AreaAutoTagPreviewScreen 不抛未捕获 IsarError
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: DefaultAreaTagDevEditorScreen(gameMap: map),
          ),
        ),
      );
      await _pumpUntilSettledSafely(tester);
      expect(find.byType(DefaultAreaTagDevEditorScreen), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: AreaAutoTagPreviewScreen(gameMap: map, area: area),
          ),
        ),
      );
      await _pumpUntilSettledSafely(tester);
      expect(find.byType(AreaAutoTagPreviewScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'DefaultAreaTagDevEditorScreen 删除弹窗前关库及 AreaAutoTagPreviewScreen 同步间隙关库安全返回',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapArea area;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r24_s5_dev_');
        realIsar = await _openTestIsar(
          tempDir,
          'r24_s5_dev_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
        });
        await TagService(realIsar).initializeSystemTags(map.id, map.name);
        final sysAreaTag = await realIsar.tags
            .filter()
            .mapIdEqualTo(map.id)
            .dimensionEqualTo(TagDimension.area)
            .isSystemEqualTo(true)
            .findFirst();
        area = await AreaService(realIsar).createArea(
          name: sysAreaTag!.name,
          colorValue: sysAreaTag.colorValue,
          strokes:
              '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]',
          mapId: map.id,
          layerId: layer.id,
          existingTagId: sysAreaTag.id,
        );
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      // 1) AreaAutoTagPreviewScreen 异步评估期间关库不抛未捕获 IsarError
      final interceptIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onQueryMapAreas: (fetch) async {
          final rows = await fetch();
          if (realIsar.isOpen) {
            await realIsar.close();
          }
          return rows;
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
      await _pumpUntilSettledSafely(tester);
      expect(find.byType(AreaAutoTagPreviewScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('R25-01 AreaDrawScreen 关库早退防误判回归', () {
    testWidgets('单层新建在关库态保存时安全中止、保留绘制内容且复位 _isSaving',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r25_01_single_');
        realIsar = await _openTestIsar(
          tempDir,
          'r25_01_single_${DateTime.now().microsecondsSinceEpoch}',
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
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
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
                          layer: layer,
                        ),
                      ),
                    );
                  },
                  child: const Text('打开绘制'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开绘制'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '关库测试区域');
      await tester.pump();

      final paintFinder = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      );
      final canvasRect = tester.getRect(paintFinder);
      await tester.tap(find.text('画笔'));
      await tester.pump();
      await tester.dragFrom(canvasRect.center, const Offset(60, 40));
      await tester.pump();

      final painterBeforeSave =
          tester.widget<CustomPaint>(paintFinder).painter! as AreaStrokePainter;
      expect(painterBeforeSave.strokes.length, 1);

      await tester.runAsync(() => realIsar.close());
      await tester.tap(find.text('保存'));
      await _pumpUntilSettledSafely(tester);

      expect(find.byType(AreaDrawScreen), findsOneWidget);
      expect(find.textContaining('创建成功'), findsNothing);
      expect(find.text('数据库已关闭，无法保存区域'), findsOneWidget);

      final painterAfterSave =
          tester.widget<CustomPaint>(paintFinder).painter! as AreaStrokePainter;
      expect(painterAfterSave.strokes.length, 1);

      final undoBtn = tester.widget<IconButton>(
        find.ancestor(
          of: find.byIcon(Icons.undo),
          matching: find.byType(IconButton),
        ),
      );
      expect(undoBtn.onPressed, isNotNull);
      expect(tester.widget<TextField>(find.byType(TextField).first).enabled,
          isTrue);

      unawaited(
        Navigator.maybePop(tester.element(find.byType(AreaDrawScreen))),
      );
      await tester.pumpAndSettle();
      expect(find.text('放弃未保存的更改？'), findsOneWidget);
      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(find.byType(AreaDrawScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('标签绑定多楼层模式在 createArea 间隙关库返回占位 ID 时安全中止且保留草稿',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;
      late Tag areaTag;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r25_01_multi_');
        realIsar = await _openTestIsar(
          tempDir,
          'r25_01_multi_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Nuke', backgroundPath: '');
        layer1 = MapLayer(name: '一层', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '二层', assetPath: '', sortOrder: 1);
        areaTag = Tag(
          tagUuid: 'r25-01-multi-tag-uuid',
          name: '外场',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: 1,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          for (final l in [layer1, layer2]) {
            l.map.value = map;
            await l.map.save();
            map.layers.add(l);
          }
          await map.layers.save();
          areaTag.mapId = map.id;
          await realIsar.tags.put(areaTag);
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      var closeOnWriteTxn = false;
      final interceptIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onWriteTxn: <T>(run) async {
          if (closeOnWriteTxn && realIsar.isOpen) {
            await realIsar.close();
          }
          return run();
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(interceptIsar)],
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
                          existingTagId: areaTag.id,
                          initialName: areaTag.name,
                          initialColor: areaTag.colorValue,
                          lockName: true,
                        ),
                      ),
                    );
                  },
                  child: const Text('打开标签绑定绘制'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开标签绑定绘制'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(AreaDrawScreen).evaluate().isNotEmpty,
      );

      final paintFinder = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      );
      final canvasRect = tester.getRect(paintFinder);
      await tester.tap(find.text('画笔'));
      await tester.pump();
      await tester.dragFrom(canvasRect.center, const Offset(60, 40));
      await tester.pump();

      closeOnWriteTxn = true;
      await tester.tap(find.text('保存'));
      await _pumpUntilSettledSafely(tester);

      expect(find.byType(AreaDrawScreen), findsOneWidget);
      expect(find.textContaining('已保存'), findsNothing);
      expect(find.text('数据库已关闭，无法保存区域'), findsOneWidget);

      final painterAfterSave =
          tester.widget<CustomPaint>(paintFinder).painter! as AreaStrokePainter;
      expect(painterAfterSave.strokes.length, 1);

      final undoBtn = tester.widget<IconButton>(
        find.ancestor(
          of: find.byIcon(Icons.undo),
          matching: find.byType(IconButton),
        ),
      );
      expect(undoBtn.onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets(
      'R31-03 AreaManagerScreen._loadAreas 异步查库期间退出页面并关闭 Isar 安全吞掉 IsarError 且不抛 StateError',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    late Directory tempDir;
    late Isar realIsar;
    late GameMap map;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_r31_03_area_mgr_');
      realIsar = await _openTestIsar(
        tempDir,
        'r31_03_area_mgr_${DateTime.now().microsecondsSinceEpoch}',
      );
      map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await realIsar.writeTxn(() async {
        await realIsar.gameMaps.put(map);
        await realIsar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();
      });
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
    });

    final tagQueryStarted = Completer<void>();
    final allowTagQueryFinish = Completer<void>();
    var sawClosedQueryIsarError = false;
    final interceptIsar = _AreaPreviewInterceptIsar(
      realIsar,
      onQueryTags: (fetch) async {
        if (!tagQueryStarted.isCompleted) {
          tagQueryStarted.complete();
        }
        await allowTagQueryFinish.future;
        try {
          if (!realIsar.isOpen) {
            return await realIsar.tags
                .filter()
                .mapIdEqualTo(map.id)
                .dimensionEqualTo(TagDimension.area)
                .findAll();
          }
          return await fetch();
        } on IsarError {
          sawClosedQueryIsarError = true;
          rethrow;
        }
      },
    );

    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [isarProvider.overrideWithValue(interceptIsar)],
        child: MaterialApp(
          navigatorKey: navKey,
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () {
                  Navigator.push<void>(
                    ctx,
                    MaterialPageRoute(
                      builder: (_) => AreaManagerScreen(gameMap: map),
                    ),
                  );
                },
                child: const Text('打开区域管理'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开区域管理'));
    await _pumpUntilSettledSafely(
      tester,
      until: () => tagQueryStarted.isCompleted,
    );
    expect(tagQueryStarted.isCompleted, isTrue);

    // 查库挂起期间退出页面触发 dispose，随后关闭 Isar 并放行查询以命中 catch 关库分支
    navKey.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(find.byType(AreaManagerScreen), findsNothing);

    await tester.runAsync(() => realIsar.close());
    allowTagQueryFinish.complete();
    await _pumpUntilSettledSafely(tester, frames: 8, extraFramesAfterMatch: 4);

    expect(sawClosedQueryIsarError, isTrue);
    expect(tester.takeException(), isNull);
  });

  group('R33-C2 事务原子性、内存保护与关联标签校验回归', () {
    testWidgets('C2-01 多楼层新建区域 writeTxn 失败原子回滚，无半成品且可无重名冲突重试', (tester) async {
      tester.view.physicalSize = const Size(1800, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layerUp;
      late MapLayer layerDown;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_c2_01_create_');
        realIsar = await _openTestIsar(
          dir,
          'c2_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Vertigo', backgroundPath: '');
        layerUp = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        layerDown = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layerUp, layerDown]);
          layerUp.map.value = map;
          layerDown.map.value = map;
          await layerUp.map.save();
          await layerDown.map.save();
          map.layers.addAll([layerUp, layerDown]);
          await map.layers.save();
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(dir, realIsar));
      });

      var failFirstTxn = true;
      final interceptIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onWriteTxn: <T>(run) {
          if (failFirstTxn) {
            failFirstTxn = false;
            throw IsarError('模拟多楼层新建失败');
          }
          return run();
        },
      );

      var saveResult = false;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(interceptIsar)],
          child: MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () async {
                    final ok = await Navigator.push<bool>(
                      context,
                      MaterialPageRoute(
                        builder: (_) =>
                            AreaDrawScreen(gameMap: map, layer: layerUp),
                      ),
                    );
                    saveResult = ok == true;
                  },
                  child: const Text('打开新建'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开新建'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('画笔').evaluate().isNotEmpty,
      );

      await tester.enterText(find.byType(TextField).first, '跨层原子区');
      await tester.tap(find.text('画笔'));
      await tester.pump();
      final canvasFinder = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      );
      final center = tester.getCenter(canvasFinder);
      await tester.dragFrom(
          center - const Offset(30, 30), const Offset(60, 60));
      await tester.pump();

      await tester.tap(find.byTooltip('切换所属楼层'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('Lower').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('Lower'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('绘制区域 - Lower').evaluate().isNotEmpty,
      );
      await tester.dragFrom(
          center + const Offset(10, 10), const Offset(50, 50));
      await tester.pump();

      await tester.ensureVisible(find.text('保存'));
      await tester.pump();
      await tester.tap(find.text('保存'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.textContaining('模拟多楼层新建失败').evaluate().isNotEmpty,
      );

      expect(saveResult, isFalse);
      expect(find.byType(AreaDrawScreen), findsOneWidget);
      expect(realIsar.tags.where().findAllSync(), isEmpty);
      expect(realIsar.mapAreas.where().findAllSync(), isEmpty);

      // 关闭底部错误提示条，避免遮挡第二次点击保存按钮
      ScaffoldMessenger.of(tester.element(find.byType(AreaDrawScreen)))
          .clearSnackBars();
      await _pumpUntilSettledSafely(tester,
          frames: 6, extraFramesAfterMatch: 2);

      // 故障恢复后不改名直接重试保存，应无重名死锁并成功落库两层
      await tester.tap(find.text('保存'));
      for (var i = 0; i < 60 && !saveResult; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(saveResult, isTrue);
      final savedTags = realIsar.tags.where().findAllSync();
      final savedAreas = realIsar.mapAreas.where().findAllSync();
      expect(savedTags.map((t) => t.name).toList(), equals(['跨层原子区']));
      expect(savedAreas.length, 2);
      expect(
        savedAreas.map((a) => a.layerId).toSet(),
        equals({layerUp.id, layerDown.id}),
      );
    });

    testWidgets('C2-02 多楼层编辑失败时不破坏旧绑定与黑名单/墓碑，恢复后可正常重试', (tester) async {
      tester.view.physicalSize = const Size(1800, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layerUp;
      late MapLayer layerDown;
      late Tag sysTag;
      late MapArea areaUp;
      late MapArea areaDown;
      const sysUuid = 'c2-02-sys-uuid';

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_c2_02_edit_');
        realIsar = await _openTestIsar(
          dir,
          'c2_02_${DateTime.now().microsecondsSinceEpoch}',
        );
        final now = DateTime(2026, 12, 1, 10);
        map = GameMap(name: 'Nuke', backgroundPath: '');
        layerUp = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        layerDown = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layerUp, layerDown]);
          layerUp.map.value = map;
          layerDown.map.value = map;
          await layerUp.map.save();
          await layerDown.map.save();
          map.layers.addAll([layerUp, layerDown]);
          await map.layers.save();
          sysTag = Tag(
            tagUuid: sysUuid,
            name: '预设双层区',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            isSystem: true,
            mapId: map.id,
            updated: now,
          );
          await realIsar.tags.put(sysTag);
          areaUp = MapArea(
            name: '预设双层区',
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
            name: '预设双层区',
            colorValue: 0xFF4CAF50,
            strokes:
                '[{"isShape":false,"points":[{"x":0.6,"y":0.6}],"brushSize":0.05}]',
            mapId: map.id,
            layerId: layerDown.id,
            tagId: sysTag.id,
            createdAt: now,
            updated: now,
          );
          await realIsar.mapAreas.putAll([areaUp, areaDown]);
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(dir, realIsar));
      });

      var failNextTxn = true;
      final interceptIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onWriteTxn: <T>(run) {
          if (failNextTxn) {
            failNextTxn = false;
            throw IsarError('模拟多楼层编辑失败');
          }
          return run();
        },
      );

      var saveResult = false;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(interceptIsar)],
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
                    saveResult = ok == true;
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

      await tester.tap(find.byTooltip('清除'));
      await tester.pump();
      await tester.enterText(find.byType(TextField).first, '重试成功改名区');
      await tester.pump();
      await tester.ensureVisible(find.text('保存'));
      await tester.pump();
      await tester.tap(find.text('保存'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.textContaining('模拟多楼层编辑失败').evaluate().isNotEmpty,
      );

      // 失败后旧绑定、系统标签与黑名单/墓碑均不得被破坏或提前写入
      expect(saveResult, isFalse);
      expect(realIsar.mapAreas.getSync(areaUp.id), isNotNull);
      expect(realIsar.mapAreas.getSync(areaDown.id), isNotNull);
      final untouchedTag = realIsar.tags.getSync(sysTag.id)!;
      expect(untouchedTag.isSystem, isTrue);
      expect(untouchedTag.tagUuid, sysUuid);
      expect(
        await tester.runAsync(
          () => SystemTagEnsurer(realIsar).loadDeletedBuiltinAreaKeys(map.id),
        ),
        isEmpty,
      );
      expect(
        await tester.runAsync(() => LanSyncLocalStore().loadEntityTombstones()),
        isEmpty,
      );

      // 关闭底部错误提示条，避免遮挡第二次点击保存按钮
      ScaffoldMessenger.of(tester.element(find.byType(AreaDrawScreen)))
          .clearSnackBars();
      await _pumpUntilSettledSafely(tester,
          frames: 6, extraFramesAfterMatch: 2);

      // 重试保存应成功清除 Upper、降级标签并记录原系统 UUID 黑名单
      await tester.tap(find.text('保存'));
      for (var i = 0; i < 60 && !saveResult; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(saveResult, isTrue);
      expect(realIsar.mapAreas.getSync(areaUp.id), isNull);
      final updatedDown = realIsar.mapAreas.getSync(areaDown.id)!;
      expect(updatedDown.name, '重试成功改名区');
      expect(
        await tester.runAsync(
          () => SystemTagEnsurer(realIsar).loadDeletedBuiltinAreaKeys(map.id),
        ),
        contains('$sysUuid|upper'),
      );
    });

    testWidgets('C2-03 updateArea/deleteArea 单事务原子提交且删除异常刷新真实列表防幽灵卡片',
        (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layerUp;
      late MapLayer layerDown;
      late Tag tag;
      late MapArea area;
      late Grenade grenade;
      final tOld = DateTime(2026, 12, 1, 9);

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_c2_03_atomic_');
        realIsar = await _openTestIsar(
          dir,
          'c2_03_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'TestC203Map', backgroundPath: '');
        layerUp = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        layerDown = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layerUp, layerDown]);
          layerUp.map.value = map;
          layerDown.map.value = map;
          await layerUp.map.save();
          await layerDown.map.save();
          map.layers.addAll([layerUp, layerDown]);
          await map.layers.save();
          tag = Tag(
            tagUuid: 'c2-03-sys-uuid',
            name: '原子区',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            isSystem: true,
            mapId: map.id,
            updated: tOld,
          );
          await realIsar.tags.put(tag);
          area = MapArea(
            name: '原子区',
            colorValue: 0xFF4CAF50,
            strokes:
                '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.4,"y":0.1},{"x":0.4,"y":0.4}]}]',
            mapId: map.id,
            layerId: layerUp.id,
            tagId: tag.id,
            createdAt: tOld,
            updated: tOld,
          );
          await realIsar.mapAreas.put(area);
          grenade = Grenade(
            title: 'A点烟',
            type: GrenadeType.smoke,
            xRatio: 0.2,
            yRatio: 0.2,
            created: tOld,
            updated: tOld,
            hasLocalEdits: false,
          );
          grenade.layer.value = layerUp;
          await realIsar.grenades.put(grenade);
          await grenade.layer.save();
          await realIsar.grenadeTags
              .put(GrenadeTag(grenadeId: grenade.id, tagId: tag.id));
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(dir, realIsar));
      });

      // 1) updateArea 失败时不污染传入 area 内存模型，成功时仅开 1 次 writeTxn
      var updateTxnCalls = 0;
      var failUpdateTxn = true;
      final updateInterceptIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onWriteTxn: <T>(run) {
          updateTxnCalls++;
          if (failUpdateTxn) {
            failUpdateTxn = false;
            throw IsarError('模拟更新失败');
          }
          return run();
        },
      );
      await tester.runAsync(() async {
        await expectLater(
          AreaService(updateInterceptIsar).updateArea(
            area: area,
            name: '新原子区',
            colorValue: 0xFFE91E63,
            strokes: area.strokes,
            layerId: layerDown.id,
          ),
          throwsA(isA<IsarError>()),
        );
      });
      expect(area.name, '原子区');
      expect(area.layerId, layerUp.id);
      expect(realIsar.grenadeTags.where().findAllSync(), hasLength(1));

      updateTxnCalls = 0;
      await tester.runAsync(() async {
        await AreaService(updateInterceptIsar).updateArea(
          area: area,
          name: '新原子区',
          colorValue: 0xFFE91E63,
          strokes: area.strokes,
          layerId: layerDown.id,
        );
      });
      expect(updateTxnCalls, 1);
      expect(area.name, '新原子区');
      expect(area.layerId, layerDown.id);
      expect(realIsar.grenadeTags.where().findAllSync(), isEmpty);
      final touchedGrenade = realIsar.grenades.getSync(grenade.id)!;
      expect(touchedGrenade.hasLocalEdits, isTrue);
      expect(touchedGrenade.updatedAt.isAfter(tOld), isTrue);

      // 2) AreaManagerScreen 删除异常时刷新真实列表，并发已删区域不得残留幽灵卡片
      var deleteTxnCalls = 0;
      final mgrInterceptIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onWriteTxn: <T>(run) async {
          deleteTxnCalls++;
          if (deleteTxnCalls == 1) {
            await realIsar.writeTxn(() async {
              await realIsar.mapAreas.delete(area.id);
            });
            throw IsarError('模拟删除后置故障');
          }
          return run();
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(mgrInterceptIsar)],
          child: MaterialApp(home: AreaManagerScreen(gameMap: map)),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('新原子区').evaluate().isNotEmpty,
      );
      expect(find.text('新原子区'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.delete_outline).first);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除区域').evaluate().isNotEmpty,
      );
      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.textContaining('删除区域失败').evaluate().isNotEmpty,
      );
      expect(find.text('新原子区'), findsNothing);

      // 3) DefaultAreaTagDevEditorScreen 删除异常时刷新真实列表，不残留已删区域数据
      late Tag sysAreaTag;
      late MapArea devArea;
      await tester.runAsync(() async {
        await realIsar.writeTxn(() async {
          sysAreaTag = Tag(
            tagUuid: 'c2-03-dev-sys-uuid',
            name: '默认开发区',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.area,
            isSystem: true,
            mapId: map.id,
          );
          await realIsar.tags.put(sysAreaTag);
          devArea = MapArea(
            name: '默认开发区',
            colorValue: 0xFF2196F3,
            strokes: area.strokes,
            mapId: map.id,
            layerId: layerUp.id,
            tagId: sysAreaTag.id,
            createdAt: tOld,
            updated: tOld,
          );
          await realIsar.mapAreas.put(devArea);
        });
      });

      var injectDevDeleteFailure = false;
      final devInterceptIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onWriteTxn: <T>(run) async {
          if (injectDevDeleteFailure) {
            injectDevDeleteFailure = false;
            await realIsar.writeTxn(() async {
              await realIsar.mapAreas.delete(devArea.id);
            });
            throw IsarError('模拟开发器删除失败');
          }
          return run();
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(devInterceptIsar)],
          child: MaterialApp(home: DefaultAreaTagDevEditorScreen(gameMap: map)),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('已配置楼层：Upper').evaluate().isNotEmpty,
      );

      // 加载完成后再开启删库故障注入，避开 initializeSystemTags 自身写事务
      injectDevDeleteFailure = true;
      await tester.tap(find.byTooltip('删除区域几何').first);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除区域数据').evaluate().isNotEmpty,
      );
      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.textContaining('删除区域失败').evaluate().isNotEmpty,
      );
      expect(find.text('已配置楼层：Upper'), findsNothing);
    });

    testWidgets(
        'C2-04 校验关联 Tag 存在并阻止假成功，syncAreaTag/autoTagAllGrenades 单事务更新时间戳',
        (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Tag tag;
      late MapArea area;
      late Grenade grenade;
      final tOld = DateTime(2026, 12, 1, 8);

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_c2_04_tag_check_');
        realIsar = await _openTestIsar(
          dir,
          'c2_04_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Inferno', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          tag = Tag(
            tagUuid: 'c2-04-tag-uuid',
            name: '香蕉道',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            mapId: map.id,
            updated: tOld,
          );
          await realIsar.tags.put(tag);
          area = MapArea(
            name: '香蕉道',
            colorValue: 0xFF4CAF50,
            strokes:
                '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.5,"y":0.1},{"x":0.5,"y":0.5},{"x":0.1,"y":0.5}]}]',
            mapId: map.id,
            layerId: layer.id,
            tagId: tag.id,
            createdAt: tOld,
            updated: tOld,
          );
          await realIsar.mapAreas.put(area);
          grenade = Grenade(
            title: '石板烟',
            type: GrenadeType.smoke,
            xRatio: 0.3,
            yRatio: 0.3,
            created: tOld,
            updated: tOld,
            hasLocalEdits: false,
          );
          grenade.layer.value = layer;
          await realIsar.grenades.put(grenade);
          await grenade.layer.save();
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(dir, realIsar));
      });

      // 1) syncAreaTag 与 autoTagAllGrenades 均在单次 writeTxn 内同步关联并更新时间戳
      var txnCount = 0;
      final countingIsar = _AreaPreviewInterceptIsar(
        realIsar,
        onWriteTxn: <T>(run) {
          txnCount++;
          return run();
        },
      );
      final syncSummary = await tester.runAsync(
        () => AreaService(countingIsar).syncAreaTag(area),
      );
      expect(txnCount, 1);
      expect(syncSummary!.addedLinks, 1);
      var updatedGrenade = realIsar.grenades.getSync(grenade.id)!;
      expect(updatedGrenade.hasLocalEdits, isTrue);
      expect(updatedGrenade.updatedAt.isAfter(tOld), isTrue);

      await tester.runAsync(() async {
        await realIsar.writeTxn(() async {
          await realIsar.grenadeTags.clear();
          updatedGrenade.hasLocalEdits = false;
          updatedGrenade.updatedAt = tOld;
          await realIsar.grenades.put(updatedGrenade);
        });
      });
      txnCount = 0;
      final allSummary = await tester.runAsync(
        () => AreaService(countingIsar).autoTagAllGrenades(map.id),
      );
      expect(txnCount, 1);
      expect(allSummary!.addedLinks, 1);
      updatedGrenade = realIsar.grenades.getSync(grenade.id)!;
      expect(updatedGrenade.hasLocalEdits, isTrue);
      expect(updatedGrenade.updatedAt.isAfter(tOld), isTrue);

      // 2) 打开预览页后外部删除 Tag，点击同步必须报错且绝不弹绿色同步成功
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: AreaAutoTagPreviewScreen(gameMap: map, area: area),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('同步该区域标签').evaluate().isNotEmpty,
      );

      await tester.runAsync(() async {
        await realIsar.writeTxn(() async {
          await realIsar.tags.delete(tag.id);
        });
        await expectLater(
          AreaService(realIsar).evaluateAreaScope(area),
          throwsA(isA<StateError>()),
        );
        await expectLater(
          AreaService(realIsar).syncAreaTag(area),
          throwsA(isA<StateError>()),
        );
      });

      await tester.tap(find.text('同步该区域标签'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.textContaining('同步区域标签失败').evaluate().isNotEmpty,
      );
      expect(find.textContaining('同步：处理'), findsNothing);
    });

    testWidgets('R35-C2-01 AreaAutoTagPreviewScreen 支持滚轮锚定缩放及 childSize 双击缩放协同',
        (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Tag tag;
      late MapArea area;
      late Grenade matchedGrenade;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_r35_c2_01_preview_');
        realIsar = await _openTestIsar(
          dir,
          'r35_c2_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        final now = DateTime(2026, 12, 1, 12);
        map = GameMap(name: 'Dust2', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          tag = Tag(
            tagUuid: 'r35-c2-01-tag-uuid',
            name: 'A大区',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            mapId: map.id,
            updated: now,
          );
          await realIsar.tags.put(tag);
          area = MapArea(
            name: 'A大区',
            colorValue: 0xFF4CAF50,
            strokes:
                '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.4,"y":0.1},{"x":0.4,"y":0.4},{"x":0.1,"y":0.4}]}]',
            mapId: map.id,
            layerId: layer.id,
            tagId: tag.id,
            createdAt: now,
            updated: now,
          );
          await realIsar.mapAreas.put(area);
          matchedGrenade = Grenade(
            title: 'A大烟',
            type: GrenadeType.smoke,
            xRatio: 0.25,
            yRatio: 0.25,
            created: now,
            updated: now,
          );
          matchedGrenade.layer.value = layer;
          await realIsar.grenades.put(matchedGrenade);
          await matchedGrenade.layer.save();
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(dir, realIsar));
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: AreaAutoTagPreviewScreen(gameMap: map, area: area),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(PhotoView).evaluate().isNotEmpty,
      );

      final photoView = tester.widget<PhotoView>(find.byType(PhotoView));
      final previewRect = tester.getRect(find.byType(PhotoView));
      final expectedBounds = computeAreaPreviewImageBounds(
        previewRect.width,
        previewRect.height,
      );
      expect(photoView.childSize, isNotNull);
      expect(photoView.childSize!.width, closeTo(expectedBounds.width, 1e-4));
      expect(photoView.childSize!.height, closeTo(expectedBounds.height, 1e-4));

      // 校验子画布零偏移对齐，避免与 PhotoView 居中布局叠加错位
      final scopePaint = tester.widget<CustomPaint>(
        find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is AreaScopePainter,
        ),
      );
      final scopeBounds = (scopePaint.painter! as AreaScopePainter).imageBounds;
      expect(scopeBounds.offsetX, 0.0);
      expect(scopeBounds.offsetY, 0.0);
      expect(scopeBounds.width, closeTo(expectedBounds.width, 1e-4));
      expect(scopeBounds.height, closeTo(expectedBounds.height, 1e-4));

      final controller = photoView.controller! as PhotoViewController;
      expect(controller.scale ?? 1.0, closeTo(1.0, 1e-4));
      expect(controller.position, Offset.zero);

      final coveredScale = math.max(
        previewRect.width / expectedBounds.width,
        previewRect.height / expectedBounds.height,
      );
      final minScale = 0.8;
      final maxScale = coveredScale * 4.0;
      expect(coveredScale, greaterThan(1.2));

      // 1) 双击空白区域应触发 contained -> covering 有效放大，再双击回到 1.0
      final doubleTapPoint = previewRect.center + const Offset(120, 0);
      await tester.tapAt(doubleTapPoint);
      await tester.pump(kDoubleTapMinTime + const Duration(milliseconds: 20));
      await tester.tapAt(doubleTapPoint);
      await tester.pumpAndSettle();
      expect(controller.scale!, closeTo(coveredScale, 0.02));

      await tester.tapAt(doubleTapPoint);
      await tester.pump(kDoubleTapMinTime + const Duration(milliseconds: 20));
      await tester.tapAt(doubleTapPoint);
      await tester.pumpAndSettle();
      expect(controller.scale!, closeTo(1.0, 0.02));
      expect(controller.position, Offset.zero);

      // 2) 视口中心滚轮向上放大：scale=1.1 且无偏移漂移
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: previewRect.center,
          scrollDelta: const Offset(0, -120),
        ),
      );
      await tester.pump();
      expect(controller.scale!, closeTo(1.1, 1e-4));
      expect(controller.position.dx, closeTo(0.0, 1e-4));
      expect(controller.position.dy, closeTo(0.0, 1e-4));

      // 3) 非中心指针位置滚轮放大：缩放比叠加且偏移保持有限值
      final offCenterLocal = Offset(
        previewRect.width * 0.65,
        previewRect.height * 0.35,
      );
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: previewRect.topLeft + offCenterLocal,
          scrollDelta: const Offset(0, -120),
        ),
      );
      await tester.pump();
      expect(controller.scale!, closeTo(1.21, 1e-4));
      expect(controller.position.dx.isFinite, isTrue);
      expect(controller.position.dy.isFinite, isTrue);

      // 4) 滚轮缩放与双击复位协同工作
      await tester.tapAt(doubleTapPoint);
      await tester.pump(kDoubleTapMinTime + const Duration(milliseconds: 20));
      await tester.tapAt(doubleTapPoint);
      await tester.pumpAndSettle();
      expect(controller.scale!, closeTo(1.0, 0.02));
      expect(controller.position, Offset.zero);

      // 5) 极端连续滚轮放大/缩小不越界且无 NaN
      for (var i = 0; i < 40; i++) {
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: previewRect.center,
            scrollDelta: const Offset(0, -120),
          ),
        );
        await tester.pump();
      }
      expect(controller.scale!.isFinite, isTrue);
      expect(controller.scale!, closeTo(maxScale, 1e-4));

      for (var i = 0; i < 50; i++) {
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: previewRect.center,
            scrollDelta: const Offset(0, 120),
          ),
        );
        await tester.pump();
      }
      expect(controller.scale!.isFinite, isTrue);
      expect(controller.scale!, closeTo(minScale, 1e-4));
      expect(controller.position, Offset.zero);
      expect(tester.takeException(), isNull);
    });
  });

  group('R41-C2 saveTagBoundMultiLayerAreas 全局区域迁移与清除 Default 墓碑/黑名单回归', () {
    test('系统标签未改名迁移全局区域时，补齐 Default 层防复活黑名单与 area 墓碑', () async {
      SharedPreferences.setMockInitialValues({});
      final dir =
          await Directory.systemTemp.createTemp('gh_r41_c2_sys_migrate_');
      final isar = await _openTestIsar(
        dir,
        'r41_c2_sys_migrate_${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        final map = GameMap(name: 'Vertigo', backgroundPath: '');
        final layerUp = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        final layerDown = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        const sysUuid = 'r41-c2-sys-uuid-1';
        late Tag sysTag;
        late MapArea globalArea;
        final now = DateTime(2026, 12, 1, 10);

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
            tagUuid: sysUuid,
            name: 'A包点',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            isSystem: true,
            mapId: map.id,
            updated: now,
          );
          await isar.tags.put(sysTag);
          globalArea = MapArea(
            name: 'A包点',
            colorValue: 0xFF4CAF50,
            strokes:
                '[{"isShape":false,"points":[{"x":0.2,"y":0.2}],"brushSize":0.05}]',
            mapId: map.id,
            layerId: null,
            tagId: sysTag.id,
            createdAt: now,
            updated: now,
          );
          await isar.mapAreas.put(globalArea);
        });

        final service = AreaService(isar);
        final result = await service.saveTagBoundMultiLayerAreas(
          mapId: map.id,
          tagId: sysTag.id,
          name: 'A包点',
          colorValue: 0xFF4CAF50,
          emptyLayerIds: [layerDown.id],
          activeLayers: [
            (
              layerId: layerUp.id,
              strokes:
                  '[{"isShape":false,"points":[{"x":0.3,"y":0.3}],"brushSize":0.05}]',
            ),
          ],
        );

        expect(result, isNotNull);
        final remainingGlobals = await isar.mapAreas
            .filter()
            .tagIdEqualTo(sysTag.id)
            .layerIdIsNull()
            .findAll();
        expect(remainingGlobals, isEmpty);
        final migrated = await isar.mapAreas.get(globalArea.id);
        expect(migrated, isNotNull);
        expect(migrated!.layerId, layerUp.id);

        final ensurer = SystemTagEnsurer(isar);
        final deletedAreaKeys =
            await ensurer.loadDeletedBuiltinAreaKeys(map.id);
        expect(deletedAreaKeys, contains('$sysUuid|default'));
        expect(deletedAreaKeys, isNot(contains('$sysUuid|upper')));

        final tombstones = await LanSyncLocalStore().loadEntityTombstones();
        expect(
          tombstones.values.any(
            (e) =>
                e.entityType == LanSyncEntityTombstoneType.area &&
                e.entityKey == '$sysUuid|default' &&
                e.mapName == 'Vertigo' &&
                e.payload['tagUuid'] == sysUuid &&
                e.payload['layerName'] == 'Default',
          ),
          isTrue,
        );
      } finally {
        await _closeAndDeleteDir(dir, isar);
      }
    });

    test('普通标签清除全局区域与楼层区域时，生成 Default 与被清空楼层的 area 墓碑', () async {
      SharedPreferences.setMockInitialValues({});
      final dir =
          await Directory.systemTemp.createTemp('gh_r41_c2_custom_clear_');
      final isar = await _openTestIsar(
        dir,
        'r41_c2_custom_clear_${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        final map = GameMap(name: 'Nuke', backgroundPath: '');
        final layerUp = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        final layerDown = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        const customUuid = 'r41-c2-custom-uuid-1';
        late Tag customTag;
        final now = DateTime(2026, 12, 1, 10);

        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.putAll([layerUp, layerDown]);
          layerUp.map.value = map;
          layerDown.map.value = map;
          await layerUp.map.save();
          await layerDown.map.save();
          map.layers.addAll([layerUp, layerDown]);
          await map.layers.save();
          customTag = Tag(
            tagUuid: customUuid,
            name: '外场通道',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.area,
            isSystem: false,
            mapId: map.id,
            updated: now,
          );
          await isar.tags.put(customTag);
          await isar.mapAreas.putAll([
            MapArea(
              name: '外场通道',
              colorValue: 0xFF2196F3,
              strokes:
                  '[{"isShape":false,"points":[{"x":0.2,"y":0.2}],"brushSize":0.05}]',
              mapId: map.id,
              layerId: null,
              tagId: customTag.id,
              createdAt: now,
              updated: now,
            ),
            MapArea(
              name: '外场通道',
              colorValue: 0xFF2196F3,
              strokes:
                  '[{"isShape":false,"points":[{"x":0.5,"y":0.5}],"brushSize":0.05}]',
              mapId: map.id,
              layerId: layerDown.id,
              tagId: customTag.id,
              createdAt: now,
              updated: now,
            ),
          ]);
        });

        final service = AreaService(isar);
        final result = await service.saveTagBoundMultiLayerAreas(
          mapId: map.id,
          tagId: customTag.id,
          name: '外场通道',
          colorValue: 0xFF2196F3,
          emptyLayerIds: [layerUp.id, layerDown.id],
          activeLayers: const [],
        );

        expect(result, isNotNull);
        final remainingAreas =
            await isar.mapAreas.filter().tagIdEqualTo(customTag.id).findAll();
        expect(remainingAreas, isEmpty);

        final deletedAreaKeys =
            await SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(map.id);
        expect(deletedAreaKeys, isEmpty);

        final tombstones = await LanSyncLocalStore().loadEntityTombstones();
        expect(
          tombstones.values.any(
            (e) =>
                e.entityType == LanSyncEntityTombstoneType.area &&
                e.entityKey == '$customUuid|default' &&
                e.mapName == 'Nuke' &&
                e.payload['layerName'] == 'Default',
          ),
          isTrue,
        );
        expect(
          tombstones.values.any(
            (e) =>
                e.entityType == LanSyncEntityTombstoneType.area &&
                e.entityKey == '$customUuid|lower' &&
                e.mapName == 'Nuke' &&
                e.payload['layerName'] == 'Lower',
          ),
          isTrue,
        );
      } finally {
        await _closeAndDeleteDir(dir, isar);
      }
    });

    test('系统标签改名降级并迁移全局区域时，旧系统 UUID 不遗漏 Default 黑名单与墓碑', () async {
      SharedPreferences.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('gh_r41_c2_demote_');
      final isar = await _openTestIsar(
        dir,
        'r41_c2_demote_${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        final map = GameMap(name: 'Overpass', backgroundPath: '');
        final layerUp = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        final layerDown = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        const oldSysUuid = 'r41-c2-old-sys-uuid';
        late Tag sysTag;
        late MapArea globalArea;
        final now = DateTime(2026, 12, 1, 10);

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
            name: 'B包点',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            isSystem: true,
            mapId: map.id,
            updated: now,
          );
          await isar.tags.put(sysTag);
          globalArea = MapArea(
            name: 'B包点',
            colorValue: 0xFF4CAF50,
            strokes:
                '[{"isShape":false,"points":[{"x":0.4,"y":0.4}],"brushSize":0.05}]',
            mapId: map.id,
            layerId: null,
            tagId: sysTag.id,
            createdAt: now,
            updated: now,
          );
          await isar.mapAreas.put(globalArea);
        });

        final service = AreaService(isar);
        final result = await service.saveTagBoundMultiLayerAreas(
          mapId: map.id,
          tagId: sysTag.id,
          name: 'B区改名',
          colorValue: 0xFF4CAF50,
          emptyLayerIds: [layerUp.id],
          activeLayers: [
            (
              layerId: layerDown.id,
              strokes:
                  '[{"isShape":false,"points":[{"x":0.6,"y":0.6}],"brushSize":0.05}]',
            ),
          ],
        );

        expect(result, isNotNull);
        final updatedTag = await isar.tags.get(sysTag.id);
        expect(updatedTag, isNotNull);
        expect(updatedTag!.isSystem, isFalse);
        expect(updatedTag.tagUuid, isNot(oldSysUuid));

        final ensurer = SystemTagEnsurer(isar);
        expect(
          await ensurer.loadDeletedSystemTagUuids(map.id),
          contains(oldSysUuid),
        );
        expect(
          await ensurer.loadDeletedBuiltinAreaKeys(map.id),
          contains('$oldSysUuid|default'),
        );

        final tombstones = await LanSyncLocalStore().loadEntityTombstones();
        expect(
          tombstones.values.any(
            (e) =>
                e.entityType == LanSyncEntityTombstoneType.area &&
                e.entityKey == '$oldSysUuid|default' &&
                e.payload['layerName'] == 'Default',
          ),
          isTrue,
        );
        expect(
          tombstones.values.any(
            (e) =>
                e.entityType == LanSyncEntityTombstoneType.tag &&
                e.entityKey == oldSysUuid,
          ),
          isTrue,
        );
      } finally {
        await _closeAndDeleteDir(dir, isar);
      }
    });

    testWidgets('R50-G4 Bug#12 空白橡皮擦不触发未保存拦截、切层保留重做栈、撤销重做与活动形状工具对齐',
        (tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_r50_g4_bug12_');
        isar = await _openTestIsar(
          dir,
          'r50_g4_bug12_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Vertigo', backgroundPath: '');
        layer1 = MapLayer(name: '上层', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '下层', assetPath: '', sortOrder: 1);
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
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      final paintFinder = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      );
      AreaStrokePainter currentPainter() =>
          tester.widget<CustomPaint>(paintFinder).painter! as AreaStrokePainter;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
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
                  child: const Text('打开绘制'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开绘制'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('橡皮').evaluate().isNotEmpty,
      );

      // 1) 空画布使用橡皮擦点击与拖拽应直接忽略且不触发未保存退出拦截。
      final canvasCenter = tester.getRect(paintFinder).center;
      await tester.tap(find.text('橡皮'));
      await tester.pump();
      await tester.tapAt(canvasCenter);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.dragFrom(canvasCenter, const Offset(60, 40));
      await tester.pump();
      expect(currentPainter().strokes, isEmpty);

      unawaited(
          Navigator.maybePop(tester.element(find.byType(AreaDrawScreen))));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(AreaDrawScreen).evaluate().isEmpty,
      );
      expect(find.text('放弃未保存的更改？'), findsNothing);
      expect(find.byType(AreaDrawScreen), findsNothing);

      // 2) 多楼层切换后保留各层独立 _redoStack，并验证圆形/方块撤销重做工具对齐。
      await tester.tap(find.text('打开绘制'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('画笔').evaluate().isNotEmpty,
      );
      final rect = tester.getRect(paintFinder);
      await tester.tap(find.text('画笔'));
      await tester.pump();
      await tester.dragFrom(rect.center, const Offset(50, 0));
      await tester.pump();
      expect(currentPainter().strokes.length, 1);

      await tester.tap(find.byIcon(Icons.undo));
      await tester.pump();
      expect(currentPainter().strokes, isEmpty);
      expect(
        tester
            .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.redo))
            .onPressed,
        isNotNull,
      );

      // 切换到下层绘制一笔，再切回上层验证上层的重做栈未被抹除。
      await tester.tap(find.byIcon(Icons.layers_outlined));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('选择区域所属楼层').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('下层').last);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('绘制区域 - 下层').evaluate().isNotEmpty,
      );
      await tester.dragFrom(rect.center, const Offset(0, 40));
      await tester.pump();
      expect(currentPainter().strokes.length, 1);

      await tester.tap(find.byIcon(Icons.layers_outlined));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('选择区域所属楼层').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('上层').last);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('绘制区域 - 上层').evaluate().isNotEmpty,
      );
      expect(currentPainter().strokes, isEmpty);
      expect(
        tester
            .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.redo))
            .onPressed,
        isNotNull,
      );
      await tester.tap(find.byIcon(Icons.redo));
      await tester.pump();
      expect(currentPainter().strokes.length, 1);

      // 3) 圆形工具放圆 -> 撤销清理 _activeShape -> 切方块工具重做保持静态渲染不被滑块篡改。
      await tester.tap(find.text('圆形'));
      await tester.pumpAndSettle();
      final circleRect = tester.getRect(paintFinder);
      await tester.tapAt(circleRect.center + const Offset(30, 30));
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes.length, 2);
      expect(currentPainter().strokes.last.shapeType, 1);
      expect(
        tester
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, Icons.add_circle_outline_rounded),
            )
            .onPressed,
        isNotNull,
      );

      await tester.tap(find.byIcon(Icons.undo));
      await tester.pump();
      expect(currentPainter().strokes.length, 1);
      expect(
        tester
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, Icons.add_circle_outline_rounded),
            )
            .onPressed,
        isNull,
      );

      await tester.tap(find.text('方块'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.redo));
      await tester.pump();
      expect(currentPainter().strokes.length, 2);
      expect(currentPainter().strokes.last.shapeType, 1);
      expect(
        tester
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, Icons.add_circle_outline_rounded),
            )
            .onPressed,
        isNull,
      );

      final beforeSliderPoints =
          List<Offset>.from(currentPainter().strokes.last.points);
      await tester.drag(find.byType(Slider).first, const Offset(80, 0));
      await tester.pump();
      expect(currentPainter().strokes.last.shapeType, 1);
      expect(currentPainter().strokes.last.points, beforeSliderPoints);

      // 清理栈中保留的未保存编辑状态以便平稳卸载页面。
      await tester.enterText(find.byType(TextField).first, '多层重做回归区');
      await tester.tap(find.text('保存'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(AreaDrawScreen).evaluate().isEmpty,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('R53 区域笔刷编解码、非有限点与零面积多边形回归', () {
    test('R53-D1-1: parseSquareBrush 与编解码逐条容错及非有限过滤', () {
      expect(parseSquareBrush({'brushShape': 1}), isTrue);
      expect(parseSquareBrush({'b': 1.0}), isTrue);
      expect(parseSquareBrush({'brushShape': double.infinity}), isFalse);
      expect(parseSquareBrush({'b': double.nan}), isFalse);

      // 构造含 1e309、脏字段、全非法点与合法 delta 混合的 JSON 字符串
      const mixedJson = '['
          '"corrupted_entry",'
          '{"q":"not_a_list","w":0.02},'
          '{"points":[[1e309,0.5]],"brushShape":1e309},'
          '{"q":[100,100,1e309,50,200,200],"w":1e309,"b":1,"shapeType":1e309},'
          '{"points":[{"x":0.5,"y":0.5},{"x":1e309,"y":0.2}],"widthRatio":-1,"e":1}'
          ']';

      final parsed = parseAreaStrokes(mixedJson);
      expect(parsed, hasLength(2));
      expect(parsed[0].isSquare, isTrue);
      expect(parsed[0].widthRatio, closeTo(0.018, 1e-6));
      expect(parsed[0].points, hasLength(2));
      expect(parsed[0].points[0].dx, closeTo(0.1, 1e-6));
      expect(parsed[0].points[0].dy, closeTo(0.1, 1e-6));
      expect(parsed[0].points[1].dx, closeTo(0.3, 1e-6));
      expect(parsed[0].points[1].dy, closeTo(0.3, 1e-6));
      expect(parsed[1].isEraser, isTrue);
      expect(parsed[1].points, [const Offset(0.5, 0.5)]);

      final decoded = AreaDrawCodec.decodeStrokes(mixedJson);
      expect(decoded, hasLength(2));
      expect(decoded[0].isSquare, isTrue);
      expect(decoded[0].shapeType, 0);
      expect(decoded[0].points, hasLength(2));
      expect(decoded[0].points[0].dx, closeTo(0.1, 1e-6));
      expect(decoded[0].points[0].dy, closeTo(0.1, 1e-6));
      expect(decoded[0].points[1].dx, closeTo(0.3, 1e-6));
      expect(decoded[0].points[1].dy, closeTo(0.3, 1e-6));
      expect(decoded[1].isEraser, isTrue);
      expect(decoded[1].points, [const Offset(0.5, 0.5)]);

      // encodeStrokes 过滤非有限点、非有限 center 并规范化异常 widthRatio
      final encodedJson = AreaDrawCodec.encodeStrokes(const [
        DrawStroke(
          points: [Offset(double.nan, 0.2), Offset(double.infinity, 0.3)],
          widthRatio: 0.02,
          isEraser: false,
        ),
        DrawStroke(
          points: [Offset(0.2, 0.2), Offset(double.nan, 0.5), Offset(0.6, 0.6)],
          widthRatio: double.nan,
          isEraser: false,
          isSquare: true,
          center: Offset(double.infinity, 0.5),
        ),
      ]);
      final reDecoded = AreaDrawCodec.decodeStrokes(encodedJson);
      expect(reDecoded, hasLength(1));
      expect(reDecoded.first.points,
          [const Offset(0.2, 0.2), const Offset(0.6, 0.6)]);
      expect(reDecoded.first.widthRatio, closeTo(kDefaultAreaBrushRatio, 1e-6));
      expect(reDecoded.first.center, isNull);
    });

    test('R53-D1-1: _isPointInSquareSweep 与点判对 NaN/Infinity 端点不误命中', () {
      const nanSquareStroke = [
        AreaStrokeData(
          points: [Offset(double.nan, 0.5), Offset(0.5, 0.5)],
          widthRatio: 0.02,
          isEraser: false,
          isSquare: true,
        ),
      ];
      expect(isPointInParsedStrokes(0.05, 0.05, nanSquareStroke), isFalse);
      expect(isPointInParsedStrokes(0.95, 0.95, nanSquareStroke), isFalse);
      expect(isPointInParsedStrokes(0.5, 0.5, nanSquareStroke), isTrue);

      const allNanSquareStroke = [
        AreaStrokeData(
          points: [
            Offset(double.nan, double.nan),
            Offset(double.infinity, 0.5)
          ],
          widthRatio: 0.02,
          isEraser: false,
          isSquare: true,
        ),
      ];
      expect(isPointInParsedStrokes(0.5, 0.5, allNanSquareStroke), isFalse);

      const extremeSquareStroke = [
        AreaStrokeData(
          points: [Offset(-1e308, -1e308), Offset(1e308, 1e308)],
          widthRatio: double.nan,
          isEraser: false,
          isSquare: true,
        ),
      ];
      expect(isPointInParsedStrokes(0.2, 0.2, extremeSquareStroke), isFalse);
    });

    test('R53-D1-1: AreaStrokePainter 与 AreaScopePainter 安全跳过非有限点与非正宽度', () {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);

      final strokePainter = AreaStrokePainter(
        strokes: const [
          DrawStroke(
            points: [Offset(double.nan, 0.2), Offset(double.infinity, 0.3)],
            widthRatio: 0.02,
            isEraser: false,
          ),
          DrawStroke(
            points: [Offset(0.2, 0.2), Offset(0.4, 0.4)],
            widthRatio: 0.0,
            isEraser: false,
            isSquare: true,
          ),
          DrawStroke(
            points: [Offset(0.2, 0.2), Offset(0.4, 0.4)],
            widthRatio: double.nan,
            isEraser: false,
          ),
          DrawStroke(
            points: [
              Offset(0.2, 0.2),
              Offset(double.nan, 0.3),
              Offset(0.4, 0.4)
            ],
            widthRatio: 0.02,
            isEraser: false,
            isSquare: true,
          ),
        ],
        currentStroke: const [Offset(double.nan, 0.1), Offset(0.3, 0.3)],
        currentStrokeWidthRatio: -0.01,
        currentIsEraser: false,
        currentIsSquare: true,
        penPoints: const [Offset(double.nan, 0.5), Offset(0.2, 0.2)],
        color: Colors.red,
        opacity: double.nan,
        imageBounds: (width: 400, height: 400, offsetX: 0, offsetY: 0),
        markerScale: double.nan,
      );
      strokePainter.paint(canvas, const Size(400, 400));

      const scopePainter = AreaScopePainter(
        strokes: [
          AreaStrokeData(
            points: [Offset(double.nan, 0.1), Offset(double.infinity, 0.2)],
            widthRatio: 0.02,
            isEraser: false,
          ),
          AreaStrokeData(
            points: [Offset(0.1, 0.1), Offset(0.5, 0.5)],
            widthRatio: -0.02,
            isEraser: false,
            isSquare: true,
          ),
          AreaStrokeData(
            points: [
              Offset(0.1, 0.1),
              Offset(double.nan, 0.2),
              Offset(0.3, 0.3)
            ],
            widthRatio: 0.02,
            isEraser: false,
            isSquare: true,
          ),
        ],
        color: Colors.blue,
        imageBounds: (width: 400, height: 400, offsetX: 0, offsetY: 0),
      );
      scopePainter.paint(canvas, const Size(400, 400));

      final picture = recorder.endRecording();
      picture.dispose();
    });

    test(
        'R53-D1-2: hasEffectiveAreaStrokes 过滤退化零面积多边形与全非有限点并保留 thinSlantedPoly',
        () {
      // 3 点重合零面积多边形
      expect(
        hasEffectiveAreaStrokes(const [
          AreaStrokeData(
            points: [Offset(0.2, 0.2), Offset(0.2, 0.2), Offset(0.2, 0.2)],
            widthRatio: 0.02,
            isEraser: false,
            isShape: true,
          ),
        ]),
        isFalse,
      );

      // 3 点共线零面积多边形
      expect(
        hasEffectiveAreaStrokes(const [
          AreaStrokeData(
            points: [Offset(0.1, 0.1), Offset(0.5, 0.5), Offset(0.9, 0.9)],
            widthRatio: 0.02,
            isEraser: false,
            isShape: true,
          ),
        ]),
        isFalse,
      );

      // 无橡皮擦时的全非有限点普通笔画与多边形
      expect(
        hasEffectiveAreaStrokes(const [
          AreaStrokeData(
            points: [Offset(double.nan, 0.5), Offset(0.2, double.infinity)],
            widthRatio: 0.02,
            isEraser: false,
          ),
        ]),
        isFalse,
      );
      expect(
        hasEffectiveAreaStrokes(const [
          AreaStrokeData(
            points: [
              Offset(double.nan, 0.1),
              Offset(0.5, 0.5),
              Offset(0.9, 0.9),
            ],
            widthRatio: 0.02,
            isEraser: false,
            isShape: true,
          ),
        ]),
        isFalse,
      );

      // 普通笔画含至少 1 个有限有效点仍为 true
      expect(
        hasEffectiveAreaStrokes(const [
          AreaStrokeData(
            points: [Offset(double.nan, 0.5), Offset(0.5, 0.5)],
            widthRatio: 0.02,
            isEraser: false,
          ),
        ]),
        isTrue,
      );

      // 极细有面积多边形（thinSlantedPoly 契约）返回 true
      expect(
        hasEffectiveAreaStrokes(const [
          AreaStrokeData(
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
        ]),
        isTrue,
      );
    });
  });

  group('R54 AreaDrawScreen 钢笔与预设形状点击落盘回归', () {
    testWidgets('R54-B-1: 钢笔>=3点拖拽第 0 锚点调整位置而非提前闭合，松手点击第 0 锚点闭合及各工具正常',
        (tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_r54_pen_drag_');
        isar = await _openTestIsar(
          dir,
          'r54_pen_drag_${DateTime.now().microsecondsSinceEpoch}',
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
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      final paintFinder = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      );
      AreaStrokePainter currentPainter() =>
          tester.widget<CustomPaint>(paintFinder).painter! as AreaStrokePainter;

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
        until: () => find.text('钢笔').evaluate().isNotEmpty,
      );

      final rect = tester.getRect(paintFinder);
      final p0 = rect.center + const Offset(-80, -60);
      final p1 = rect.center + const Offset(80, -60);
      final p2 = rect.center + const Offset(0, 80);

      // 1) 钢笔依次打 3 个锚点（等待 PhotoView 双击检测窗口结束）
      await tester.tap(find.text('钢笔'));
      await tester.pump();
      await tester.tapAt(p0);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tapAt(p1);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tapAt(p2);
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().penPoints.length, 3);
      expect(currentPainter().strokes, isEmpty);

      // 2) 长按第 0 锚点触发 onTapDown 后拖拽调整位置，不得提前闭合多边形
      final initialP0 = currentPainter().penPoints[0];
      final dragGesture = await tester.startGesture(p0);
      await tester.pump(const Duration(milliseconds: 150));
      expect(currentPainter().penPoints.length, 3);
      expect(currentPainter().strokes, isEmpty);

      const dragDelta = Offset(40, 30);
      await dragGesture.moveBy(dragDelta / 2);
      await tester.pump();
      await dragGesture.moveBy(dragDelta / 2);
      await tester.pump();
      await dragGesture.up();
      await tester.pump(const Duration(milliseconds: 400));

      expect(currentPainter().strokes, isEmpty);
      expect(currentPainter().penPoints.length, 3);
      final movedP0 = currentPainter().penPoints[0];
      expect(movedP0.dx, greaterThan(initialP0.dx));
      expect(movedP0.dy, greaterThan(initialP0.dy));

      // 3) 用 tester.dragFrom 再次微调第 0 锚点，依然不应闭合多边形
      const secondDragDelta = Offset(40, 20);
      await tester.dragFrom(p0 + dragDelta, secondDragDelta);
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes, isEmpty);
      expect(currentPainter().penPoints.length, 3);
      final movedAgainP0 = currentPainter().penPoints[0];
      expect(movedAgainP0.dx, greaterThan(movedP0.dx));
      expect(movedAgainP0.dy, greaterThan(movedP0.dy));

      // 4) 直接 tapAt 拖拽后的第 0 锚点位置应正常闭合多边形
      await tester.tapAt(p0 + dragDelta + secondDragDelta);
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().penPoints, isEmpty);
      expect(currentPainter().strokes.length, 1);
      expect(currentPainter().strokes.first.isShape, isTrue);
      expect(currentPainter().strokes.first.shapeType, 0);
      expect(currentPainter().strokes.first.points.length, 3);
      expect(currentPainter().strokes.first.points[0], movedAgainP0);

      // 5) 验证圆形、新建方块、橡皮擦在 tap/drag 下正常工作
      await tester.tap(find.text('圆形'));
      await tester.pumpAndSettle();
      await tester.tapAt(rect.center + const Offset(-40, 40));
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes.length, 2);
      expect(currentPainter().strokes.last.shapeType, 1);

      await tester.tap(find.byIcon(Icons.add_circle_outline_rounded));
      await tester.pump();
      await tester.tap(find.text('方块'));
      await tester.pumpAndSettle();
      await tester.tapAt(rect.center + const Offset(40, 40));
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes.length, 3);
      expect(currentPainter().strokes.last.shapeType, 2);

      await tester.tap(find.text('橡皮'));
      await tester.pump();
      await tester.dragFrom(rect.center, const Offset(40, 20));
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes.length, 4);
      expect(currentPainter().strokes.last.isEraser, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R54-B-2: onTapCancel 与双指手势中断不残留幽灵锚点与 preset 形状且保留 _redoStack',
        (tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_r54_cancel_');
        isar = await _openTestIsar(
          dir,
          'r54_cancel_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Inferno', backgroundPath: '');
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
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      final paintFinder = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      );
      AreaStrokePainter currentPainter() =>
          tester.widget<CustomPaint>(paintFinder).painter! as AreaStrokePainter;
      IconButton redoButton() => tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.redo));
      IconButton newShapeButton() => tester.widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.add_circle_outline_rounded),
          );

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
        until: () => find.text('画笔').evaluate().isNotEmpty,
      );

      final rect = tester.getRect(paintFinder);
      final pA = rect.center + const Offset(-40, -20);
      final pB = rect.center + const Offset(40, 20);

      // 先画一笔并撤销，构造非空 _redoStack
      await tester.tap(find.text('画笔'));
      await tester.pump();
      await tester.dragFrom(rect.center, const Offset(50, 0));
      await tester.pump();
      expect(currentPainter().strokes.length, 1);

      await tester.tap(find.byIcon(Icons.undo));
      await tester.pump();
      expect(currentPainter().strokes, isEmpty);
      expect(redoButton().onPressed, isNotNull);

      // 1) 钢笔工具按下触发 onTapDown 后取消（onTapCancel）不残留幽灵锚点且保留 _redoStack
      await tester.tap(find.text('钢笔'));
      await tester.pump();
      final penCancelGesture = await tester.startGesture(pA);
      await tester.pump(const Duration(milliseconds: 150));
      expect(currentPainter().penPoints, isEmpty);
      expect(redoButton().onPressed, isNotNull);
      await penCancelGesture.cancel();
      await tester.pump();
      expect(currentPainter().penPoints, isEmpty);
      expect(currentPainter().strokes, isEmpty);
      expect(redoButton().onPressed, isNotNull);

      // 2) 钢笔工具按下后被双指捏合手势抢占中断，同样不残留幽灵锚点且保留 _redoStack
      final f1 = await tester.startGesture(pA);
      await tester.pump(const Duration(milliseconds: 150));
      final f2 = await tester.startGesture(pA + const Offset(80, 0));
      await tester.pump(const Duration(milliseconds: 20));
      await f1.moveBy(const Offset(-12, 0));
      await f2.moveBy(const Offset(12, 0));
      await tester.pump();
      await f1.moveBy(const Offset(-12, 0));
      await f2.moveBy(const Offset(12, 0));
      await tester.pump();
      await f1.up();
      await f2.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().penPoints, isEmpty);
      expect(currentPainter().strokes, isEmpty);
      expect(redoButton().onPressed, isNotNull);

      // 3) 圆形与正方形在 onTapCancel 及双指中断下不残留 preset 形状或 _activeShape，且保留 _redoStack
      await tester.tap(find.text('圆形'));
      await tester.pumpAndSettle();
      final circleCancelGesture = await tester.startGesture(pB);
      await tester.pump(const Duration(milliseconds: 150));
      expect(currentPainter().strokes, isEmpty);
      await circleCancelGesture.cancel();
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes, isEmpty);
      expect(newShapeButton().onPressed, isNull);
      expect(redoButton().onPressed, isNotNull);

      await tester.tap(find.text('方块'));
      await tester.pumpAndSettle();
      final sf1 = await tester.startGesture(pB);
      await tester.pump(const Duration(milliseconds: 150));
      final sf2 = await tester.startGesture(pB + const Offset(80, 0));
      await tester.pump(const Duration(milliseconds: 20));
      await sf1.moveBy(const Offset(-12, 0));
      await sf2.moveBy(const Offset(12, 0));
      await tester.pump();
      await sf1.moveBy(const Offset(-12, 0));
      await sf2.moveBy(const Offset(12, 0));
      await tester.pump();
      await sf1.up();
      await sf2.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes, isEmpty);
      expect(newShapeButton().onPressed, isNull);
      expect(redoButton().onPressed, isNotNull);

      // 4) 验证重做栈未被上述取消手势清空，点击重做可恢复原笔画
      await tester.tap(find.byIcon(Icons.redo));
      await tester.pump();
      expect(currentPainter().strokes.length, 1);

      // 5) 慢速点击（>100ms 触发 tapDown 后正常抬手）在钢笔与圆形上均能正常落盘
      await tester.tap(find.text('钢笔'));
      await tester.pump();
      final slowPenTap = await tester.startGesture(pA);
      await tester.pump(const Duration(milliseconds: 150));
      await slowPenTap.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().penPoints.length, 1);

      await tester.tap(find.text('圆形'));
      await tester.pumpAndSettle();
      final slowCircleTap = await tester.startGesture(pB);
      await tester.pump(const Duration(milliseconds: 150));
      await slowCircleTap.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes.last.shapeType, 1);
      expect(tester.takeException(), isNull);
    });
  });

  group('R58-B4 区域与标签页面非栈顶与防连点守卫', () {
    testWidgets('R58-B4-1 AreaAutoTagPreviewScreen 命中点弹窗防连点且非栈顶不叠开',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late MapArea area;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r58_b4_1_');
        realIsar = await _openTestIsar(
          tempDir,
          'r58_b4_1_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'MirageR58', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          final grenade = Grenade(
            title: 'A点过点烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.5,
            yRatio: 0.5,
          );
          await realIsar.grenades.put(grenade);
          grenade.layer.value = layer;
          await grenade.layer.save();
        });
        area = await AreaService(realIsar).createArea(
          name: '中路区域',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.8,"y":0.2},{"x":0.8,"y":0.8},{"x":0.2,"y":0.8}]}]',
          mapId: map.id,
          layerId: layer.id,
        );
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            home: AreaAutoTagPreviewScreen(gameMap: map, area: area),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byIcon(Icons.place).evaluate().isNotEmpty,
      );
      expect(find.byIcon(Icons.place), findsOneWidget);

      final markerTap = tester
          .widget<GestureDetector>(
            find.ancestor(
              of: find.byIcon(Icons.place).first,
              matching: find.byType(GestureDetector),
            ),
          )
          .onTap;
      expect(markerTap, isNotNull);

      // 同帧连续触发两次回调仅弹出单个命中列表底部弹窗
      markerTap!();
      markerTap();
      await tester.pumpAndSettle();
      expect(find.text('命中道具（1）'), findsOneWidget);

      // 弹窗打开（宿主页非栈顶）期间再次触发回调不得叠开第二层弹窗
      markerTap();
      await tester.pumpAndSettle();
      expect(find.text('命中道具（1）'), findsOneWidget);

      // 关闭弹窗后互斥锁应已复位，再次点击标记点仍可正常打开
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('命中道具（1）'), findsNothing);

      await tester.tap(find.byIcon(Icons.place).first);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.text('命中道具（1）'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R58-B4-2 AreaManagerScreen 入口与异步等待期间非栈顶不弹出对话框或推入路由',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r58_b4_2_');
        realIsar = await _openTestIsar(
          tempDir,
          'r58_b4_2_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'InfernoR58', backgroundPath: '');
        layer1 = MapLayer(name: '一层', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '二层', assetPath: '', sortOrder: 1);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
        });
        await AreaService(realIsar).createArea(
          name: '守卫测试区',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.5,"y":0.2},{"x":0.35,"y":0.5}]}]',
          mapId: map.id,
          layerId: layer1.id,
        );
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      var holdDeleteQuery = false;
      final queryStarted = Completer<void>();
      final deleteGate = Completer<void>();
      final interceptIsar = _R58InterceptIsar(
        realIsar,
        onQueryMapAreas: (fetch) async {
          if (holdDeleteQuery) {
            holdDeleteQuery = false;
            if (!queryStarted.isCompleted) queryStarted.complete();
            await deleteGate.future;
          }
          return fetch();
        },
      );

      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(interceptIsar)],
          child: MaterialApp(
            navigatorKey: navKey,
            home: AreaManagerScreen(gameMap: map),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        frames: 60,
        until: () => find.text('守卫测试区').evaluate().isNotEmpty,
      );
      expect(find.text('守卫测试区'), findsOneWidget);

      final createTap = tester
          .widget<FloatingActionButton>(find.byType(FloatingActionButton))
          .onPressed;
      final quickAutoTagTap = tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.auto_fix_high),
          )
          .onPressed;
      final previewTap = tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.auto_awesome),
          )
          .onPressed;
      final editTap = tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.edit_outlined),
          )
          .onPressed;

      // 1) 点击删除挂起在 findAll 期间将页面压到非栈顶，恢复查询后不得弹出删除确认框
      holdDeleteQuery = true;
      await tester.tap(find.byIcon(Icons.delete_outline).first);
      await tester.runAsync(() => queryStarted.future);

      navKey.currentState!.push<void>(
        MaterialPageRoute(
          builder: (_) => const Scaffold(body: Text('外部占位页')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('外部占位页'), findsOneWidget);

      deleteGate.complete();
      await _pumpUntilSettledSafely(tester,
          frames: 6, extraFramesAfterMatch: 2);
      expect(find.text('删除区域'), findsNothing);
      expect(find.text('外部占位页'), findsOneWidget);

      // 2) 非栈顶状态下直接触发各入口回调均不得弹出弹窗或推入新页面
      createTap?.call();
      quickAutoTagTap?.call();
      previewTap?.call();
      editTap?.call();
      await _pumpUntilSettledSafely(tester,
          frames: 6, extraFramesAfterMatch: 2);
      expect(find.text('选择楼层'), findsNothing);
      expect(find.text('全图自动添加区域标签'), findsNothing);
      expect(find.byType(AreaDrawScreen), findsNothing);
      expect(find.byType(AreaAutoTagPreviewScreen), findsNothing);

      // 3) 回到栈顶后动作锁已释放，再次点击删除可正常弹出确认框
      navKey.currentState!.pop();
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.delete_outline).first);
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('删除区域').evaluate().isNotEmpty,
      );
      expect(find.text('删除区域'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R58-B4-3 TagManagerScreen 入口与异步等待期间非栈顶不弹出对话框或推入绘制页',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r58_b4_3_');
        realIsar = await _openTestIsar(
          tempDir,
          'r58_b4_3_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Dust2R58', backgroundPath: '');
        final layer = MapLayer(name: 'A层', assetPath: '', sortOrder: 0);
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.tags.put(
            Tag(
              tagUuid: 'r58-b4-3-custom-tag',
              name: '非栈顶测试标签',
              colorValue: 0xFF2196F3,
              dimension: TagDimension.custom,
              mapId: map.id,
            ),
          );
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      var holdTemplateQuery = false;
      final queryStarted = Completer<void>();
      final templateGate = Completer<void>();
      final interceptIsar = _R58InterceptIsar(
        realIsar,
        onQueryMapAreas: (fetch) async {
          if (holdTemplateQuery) {
            holdTemplateQuery = false;
            if (!queryStarted.isCompleted) queryStarted.complete();
            await templateGate.future;
          }
          return fetch();
        },
      );

      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(interceptIsar)],
          child: MaterialApp(
            navigatorKey: navKey,
            home: TagManagerScreen(mapId: map.id, mapName: map.name),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        frames: 60,
        until: () => find.text('非栈顶测试标签').evaluate().isNotEmpty,
      );
      expect(find.text('非栈顶测试标签'), findsOneWidget);

      final createTap = tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.add))
          .onPressed;
      final renameTap = tester
          .widget<GestureDetector>(
            find.ancestor(
              of: find.byIcon(Icons.edit).first,
              matching: find.byType(GestureDetector),
            ),
          )
          .onTap;
      final tagChipGesture = tester.widget<GestureDetector>(
        find.ancestor(
          of: find.text('非栈顶测试标签'),
          matching: find.byType(GestureDetector),
        ),
      );
      final tagTileTap = tagChipGesture.onTap;
      final tagDeleteLongPress = tagChipGesture.onLongPress;

      // 1) 点击新建标签在加载区域模板选项期间被外部推页盖住，恢复后不得弹出 TagEditDialog
      holdTemplateQuery = true;
      await tester.tap(find.byTooltip('新建标签'));
      await tester.runAsync(() => queryStarted.future);

      navKey.currentState!.push<void>(
        MaterialPageRoute(
          builder: (_) => const Scaffold(body: Text('标签占位页')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('标签占位页'), findsOneWidget);

      templateGate.complete();
      await _pumpUntilSettledSafely(tester,
          frames: 6, extraFramesAfterMatch: 2);
      expect(find.byType(TagEditDialog), findsNothing);
      expect(find.text('标签占位页'), findsOneWidget);

      // 2) 非栈顶期间触发新建/重命名/编辑/删除回调均不得弹出任何对话框
      createTap?.call();
      renameTap?.call();
      tagTileTap?.call();
      tagDeleteLongPress?.call();
      await _pumpUntilSettledSafely(tester,
          frames: 6, extraFramesAfterMatch: 2);
      expect(find.byType(TagEditDialog), findsNothing);
      expect(find.text('重命名分组'), findsNothing);
      expect(find.text('删除标签'), findsNothing);

      // 3) 回到栈顶后互斥锁已复位，再次点击新建标签可正常弹出 TagEditDialog
      navKey.currentState!.pop();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('新建标签'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.byType(TagEditDialog).evaluate().isNotEmpty,
      );
      expect(find.byType(TagEditDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R58-B4-4 DefaultAreaTagDevEditorScreen 入口与异步等待期间非栈顶不弹出弹窗或推入路由',
        (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r58_b4_4_');
        realIsar = await _openTestIsar(
          tempDir,
          'r58_b4_4_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'MirageDevR58', backgroundPath: '');
        layer1 = MapLayer(name: '一层', assetPath: '', sortOrder: 0);
        layer2 = MapLayer(name: '二层', assetPath: '', sortOrder: 1);
        late Tag sysTag;
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.putAll([layer1, layer2]);
          layer1.map.value = map;
          layer2.map.value = map;
          await layer1.map.save();
          await layer2.map.save();
          map.layers.addAll([layer1, layer2]);
          await map.layers.save();
          sysTag = Tag(
            tagUuid: 'r58-b4-4-sys-area',
            name: '默认测试区',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            isSystem: true,
            mapId: map.id,
          );
          await realIsar.tags.put(sysTag);
        });
        const strokes =
            '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.5,"y":0.2},{"x":0.35,"y":0.5}]}]';
        await AreaService(realIsar).createArea(
          name: '默认测试区',
          colorValue: 0xFF4CAF50,
          strokes: strokes,
          mapId: map.id,
          layerId: layer1.id,
          existingTagId: sysTag.id,
        );
        await AreaService(realIsar).createArea(
          name: '默认测试区',
          colorValue: 0xFF4CAF50,
          strokes: strokes,
          mapId: map.id,
          layerId: layer2.id,
          existingTagId: sysTag.id,
        );
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      var holdExportQuery = false;
      final exportStarted = Completer<void>();
      final exportGate = Completer<void>();
      final interceptIsar = _R58InterceptIsar(
        realIsar,
        onQueryMapAreas: (fetch) async {
          if (holdExportQuery) {
            holdExportQuery = false;
            if (!exportStarted.isCompleted) exportStarted.complete();
            await exportGate.future;
          }
          return fetch();
        },
      );

      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(interceptIsar)],
          child: MaterialApp(
            navigatorKey: navKey,
            home: DefaultAreaTagDevEditorScreen(gameMap: map),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        frames: 60,
        until: () => find.text('默认测试区').evaluate().isNotEmpty,
      );
      expect(find.text('默认测试区'), findsOneWidget);

      final exportTap = tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.code))
          .onPressed;
      final previewTap = tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.auto_awesome).first,
          )
          .onPressed;
      final editTap = tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.edit).first,
          )
          .onPressed;
      final deleteTap = tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.delete_outline).first,
          )
          .onPressed;

      // 1) 点击导出挂起期间页面被外部路由遮挡，恢复后不得弹出导出弹窗
      holdExportQuery = true;
      await tester.tap(find.widgetWithIcon(IconButton, Icons.code));
      await _pumpUntilSettledSafely(
        tester,
        frames: 40,
        extraFramesAfterMatch: 0,
        until: () => exportStarted.isCompleted,
      );
      expect(exportStarted.isCompleted, isTrue);

      navKey.currentState!.push<void>(
        MaterialPageRoute(
          builder: (_) => const Scaffold(body: Text('开发编辑器占位页')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('开发编辑器占位页'), findsOneWidget);

      exportGate.complete();
      await _pumpUntilSettledSafely(tester,
          frames: 6, extraFramesAfterMatch: 2);
      expect(find.text('导出当前地图默认区域常量'), findsNothing);
      expect(find.text('开发编辑器占位页'), findsOneWidget);

      // 2) 非栈顶期间触发预览/编辑/删除/导出回调均不得弹窗或推页
      exportTap?.call();
      previewTap?.call();
      editTap?.call();
      deleteTap?.call();
      await _pumpUntilSettledSafely(tester,
          frames: 6, extraFramesAfterMatch: 2);
      expect(find.text('选择要预览标注的楼层区域'), findsNothing);
      expect(find.text('选择要删除的楼层区域'), findsNothing);
      expect(find.byType(AreaDrawScreen), findsNothing);
      expect(find.text('导出当前地图默认区域常量'), findsNothing);

      // 3) 回到栈顶后 _isHandlingAction 已复位，再次点击导出可正常弹出代码弹窗
      navKey.currentState!.pop();
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithIcon(IconButton, Icons.code));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('导出当前地图默认区域常量').evaluate().isNotEmpty,
      );
      expect(find.text('导出当前地图默认区域常量'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('R61 AreaDrawScreen 撤销重做与手绘并发冲突回归', () {
    testWidgets('R61-1: 拖拽与按压间隙触发 Ctrl+Z/Ctrl+Y 或点击撤销重做后松手与取消不留幽灵笔画',
        (tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_r61_undo_pan_');
        isar = await _openTestIsar(
          dir,
          'r61_undo_pan_${DateTime.now().microsecondsSinceEpoch}',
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
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      final paintFinder = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      );
      AreaStrokePainter currentPainter() =>
          tester.widget<CustomPaint>(paintFinder).painter! as AreaStrokePainter;
      IconButton redoButton() => tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.redo));

      Future<void> sendCtrlKey(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(key);
        await tester.sendKeyUpEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
      }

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
        until: () => find.text('画笔').evaluate().isNotEmpty,
      );

      final rect = tester.getRect(paintFinder);
      await tester.tap(find.text('画笔'));
      await tester.pump();

      // 先正常画两笔，确保可撤销
      await tester.dragFrom(
          rect.center + const Offset(-100, -40), const Offset(50, 0));
      await tester.pump();
      await tester.dragFrom(
          rect.center + const Offset(-100, 20), const Offset(50, 0));
      await tester.pump();
      expect(currentPainter().strokes.length, 2);

      // 1) 拖拽第 3 笔进行中按 Ctrl+Z，继续移动并松手：半成品清空、不提交且不误清重做栈
      final dragUndoGesture =
          await tester.startGesture(rect.center + const Offset(20, -20));
      await tester.pump(const Duration(milliseconds: 20));
      await dragUndoGesture.moveBy(const Offset(35, 10));
      await tester.pump();
      expect(currentPainter().currentStroke, isNotEmpty);

      await sendCtrlKey(LogicalKeyboardKey.keyZ);
      expect(currentPainter().strokes.length, 1);
      expect(currentPainter().currentStroke, isEmpty);
      expect(redoButton().onPressed, isNotNull);

      await dragUndoGesture.moveBy(const Offset(40, 15));
      await tester.pump();
      expect(currentPainter().currentStroke, isEmpty);
      await dragUndoGesture.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes.length, 1);
      expect(currentPainter().currentStroke, isEmpty);
      expect(redoButton().onPressed, isNotNull);

      // 2) 拖拽进行中点击 AppBar 重做按钮后调用 cancel()：恢复历史笔画且不留幽灵笔画
      final dragRedoCancelGesture =
          await tester.startGesture(rect.center + const Offset(30, 30));
      await tester.pump(const Duration(milliseconds: 20));
      await dragRedoCancelGesture.moveBy(const Offset(45, 15));
      await tester.pump();
      expect(currentPainter().currentStroke, isNotEmpty);

      await tester.tap(find.byIcon(Icons.redo));
      await tester.pump();
      expect(currentPainter().strokes.length, 2);
      expect(currentPainter().currentStroke, isEmpty);
      expect(redoButton().onPressed, isNull);

      await dragRedoCancelGesture.cancel();
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes.length, 2);
      expect(currentPainter().currentStroke, isEmpty);

      // 3) onTapDown 与 onTapUp 间隙按 Ctrl+Z，之后转拖拽或直接松手均不提交幽灵笔画
      final gapDragGesture =
          await tester.startGesture(rect.center + const Offset(-20, 60));
      await tester.pump(const Duration(milliseconds: 120));
      expect(currentPainter().currentStroke.length, 1);

      await sendCtrlKey(LogicalKeyboardKey.keyZ);
      expect(currentPainter().strokes.length, 1);
      expect(currentPainter().currentStroke, isEmpty);
      expect(redoButton().onPressed, isNotNull);

      await gapDragGesture.moveBy(const Offset(45, 0));
      await tester.pump();
      expect(currentPainter().currentStroke, isEmpty);
      await gapDragGesture.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes.length, 1);
      expect(currentPainter().currentStroke, isEmpty);
      expect(redoButton().onPressed, isNotNull);

      // 4) 验证之后正常 Ctrl+Y 与正常手绘完全不受影响
      await sendCtrlKey(LogicalKeyboardKey.keyY);
      expect(currentPainter().strokes.length, 2);
      await tester.dragFrom(
          rect.center + const Offset(40, -60), const Offset(50, 0));
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes.length, 3);
      expect(currentPainter().currentStroke, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R61-2: 多楼层拖拽中撤销后切层与保存不提交半成品幽灵笔画且保留重做栈', (tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer1;
      late MapLayer layer2;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_r61_multilayer_');
        isar = await _openTestIsar(
          dir,
          'r61_multilayer_${DateTime.now().microsecondsSinceEpoch}',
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
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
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
                        ),
                      ),
                    );
                    saveFinished = ok == true;
                  },
                  child: const Text('打开绘制'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开绘制'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('画笔').evaluate().isNotEmpty,
      );

      final paintFinder = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      );
      AreaStrokePainter currentPainter() =>
          tester.widget<CustomPaint>(paintFinder).painter! as AreaStrokePainter;
      IconButton redoButton() => tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.redo));

      await tester.enterText(find.byType(TextField).first, 'R61测试区域');
      await tester.pump();
      await tester.tap(find.text('画笔'));
      await tester.pump();

      final rect = tester.getRect(paintFinder);
      await tester.dragFrom(
          rect.center + const Offset(-90, -30), const Offset(40, 0));
      await tester.pump();
      await tester.dragFrom(
          rect.center + const Offset(-90, 30), const Offset(40, 0));
      await tester.pump();
      expect(currentPainter().strokes.length, 2);

      // 拖拽第 3 笔途中点击 AppBar 撤销按钮，再松手并验证草稿与保存结果
      final thirdStroke =
          await tester.startGesture(rect.center + const Offset(20, 0));
      await tester.pump(const Duration(milliseconds: 20));
      await thirdStroke.moveBy(const Offset(45, 20));
      await tester.pump();
      expect(currentPainter().currentStroke, isNotEmpty);

      await tester.tap(find.byIcon(Icons.undo));
      await tester.pump();
      expect(currentPainter().strokes.length, 1);
      expect(currentPainter().currentStroke, isEmpty);
      expect(redoButton().onPressed, isNotNull);

      await thirdStroke.moveBy(const Offset(30, 10));
      await tester.pump();
      await thirdStroke.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes.length, 1);
      expect(currentPainter().currentStroke, isEmpty);
      expect(redoButton().onPressed, isNotNull);

      // 切换到 Lower 再切回 Upper，确认草稿缓存中无半成品幽灵笔画
      await tester.tap(find.byTooltip('切换所属楼层'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('Lower').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('Lower'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('绘制区域 - Lower').evaluate().isNotEmpty,
      );
      await tester.tap(find.byTooltip('切换所属楼层'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('Upper').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('Upper'));
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('绘制区域 - Upper').evaluate().isNotEmpty,
      );
      expect(currentPainter().strokes.length, 1);
      expect(currentPainter().currentStroke, isEmpty);
      expect(redoButton().onPressed, isNotNull);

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
          frames: 4, extraFramesAfterMatch: 6);

      final savedAreas =
          await tester.runAsync(() => isar.mapAreas.where().findAll()) ?? [];
      expect(savedAreas.length, 1);
      final savedStrokes =
          AreaDrawCodec.decodeStrokes(savedAreas.single.strokes);
      expect(savedStrokes.length, 1);
      expect(tester.takeException(), isNull);
    });
  });

  group('R64 高倍字号与窄屏布局回归', () {
    void expectNoLayoutErrors(
      WidgetTester tester,
      List<FlutterErrorDetails> capturedErrors,
    ) {
      expect(tester.takeException(), isNull);
      final overflowErrors = capturedErrors.where((d) {
        final msg = d.exceptionAsString();
        return msg.contains('overflowed') || msg.contains('RenderFlex');
      }).toList();
      expect(overflowErrors, isEmpty, reason: overflowErrors.join('\n'));
    }

    testWidgets(
      'R64-1: TagColorPicker 与颜色选择弹窗在 320x640 @ 3.0x 下零溢出并安全滚动',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        tester.platformDispatcher.textScaleFactorTestValue = 3.0;
        addTearDown(() {
          tester.platformDispatcher.clearTextScaleFactorTestValue();
          tester.view.reset();
        });

        final capturedErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          capturedErrors.add(details);
          prevOnError?.call(details);
        };
        addTearDown(() => FlutterError.onError = prevOnError);

        int? dialogResult;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 180,
                        child: TagColorPicker(
                          initialColor: 0xFFE91E63,
                          onColorSelected: (_) {},
                        ),
                      ),
                      ElevatedButton(
                        onPressed: () async {
                          dialogResult = await showTagColorPickerDialog(
                            context,
                            initialColor: 0xFF2196F3,
                          );
                        },
                        child: const Text('打开颜色弹窗'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('当前颜色'), findsOneWidget);
        expect(find.text('#E91E63'), findsOneWidget);
        expect(find.text('自定义颜色'), findsOneWidget);
        expectNoLayoutErrors(tester, capturedErrors);

        await tester.tap(find.text('自定义颜色'));
        await tester.pump();
        expect(find.text('收起自定义'), findsOneWidget);
        expectNoLayoutErrors(tester, capturedErrors);

        await tester.ensureVisible(find.text('打开颜色弹窗'));
        await tester.tap(find.text('打开颜色弹窗'));
        await tester.pumpAndSettle();
        expect(find.text('选择颜色'), findsOneWidget);
        expect(find.text('#2196F3'), findsOneWidget);
        expectNoLayoutErrors(tester, capturedErrors);

        await tester.tap(find.text('自定义颜色').last);
        await tester.pumpAndSettle();
        expectNoLayoutErrors(tester, capturedErrors);

        await tester.ensureVisible(find.text('确定'));
        await tester.tap(find.text('确定'));
        await tester.pumpAndSettle();
        expect(dialogResult, 0xFF2196F3);
        expectNoLayoutErrors(tester, capturedErrors);
      },
    );

    testWidgets(
      'R64-2: AreaDrawScreen 钢笔与形状模式在 320x640 @ 3.0x 下零溢出且画布可用',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        tester.platformDispatcher.textScaleFactorTestValue = 3.0;
        addTearDown(() {
          tester.platformDispatcher.clearTextScaleFactorTestValue();
          tester.view.reset();
        });

        final capturedErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          capturedErrors.add(details);
          prevOnError?.call(details);
        };
        addTearDown(() => FlutterError.onError = prevOnError);

        late Directory dir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer;
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('gh_r64_draw_ui_');
          isar = await _openTestIsar(
            dir,
            'r64_draw_ui_${DateTime.now().microsecondsSinceEpoch}',
          );
          map = GameMap(name: 'R64DrawMap', backgroundPath: '');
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
              home: AreaDrawScreen(gameMap: map, layer: layer),
            ),
          ),
        );
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('钢笔').evaluate().isNotEmpty,
        );
        expectNoLayoutErrors(tester, capturedErrors);

        final paintFinder = find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is AreaStrokePainter,
        );
        expect(tester.getSize(paintFinder).height, greaterThanOrEqualTo(150));

        await tester.ensureVisible(find.text('钢笔'));
        await tester.pump();
        await tester.tap(find.text('钢笔'));
        await tester.pump();
        expectNoLayoutErrors(tester, capturedErrors);
        expect(tester.getSize(paintFinder).height, greaterThanOrEqualTo(150));

        final canvasRect = tester.getRect(paintFinder);
        await tester.tapAt(canvasRect.center + const Offset(-40, -20));
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('取消锚点'), findsOneWidget);
        expectNoLayoutErrors(tester, capturedErrors);
        expect(tester.getSize(paintFinder).height, greaterThanOrEqualTo(150));

        await tester.tapAt(canvasRect.center + const Offset(40, -20));
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tapAt(canvasRect.center + const Offset(0, 30));
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('闭合填充'), findsOneWidget);
        expectNoLayoutErrors(tester, capturedErrors);

        await tester.ensureVisible(find.text('圆形'));
        await tester.pump();
        await tester.tap(find.text('圆形'));
        await tester.pump();
        expect(find.textContaining('形状大小:'), findsOneWidget);
        expect(
          tester.getSize(find.byType(Slider)).width,
          greaterThanOrEqualTo(200),
        );
        expect(tester.getSize(paintFinder).height, greaterThanOrEqualTo(150));
        expectNoLayoutErrors(tester, capturedErrors);

        await tester.ensureVisible(find.text('方块'));
        await tester.pump();
        await tester.tap(find.text('方块'));
        await tester.pump();
        expect(
          tester.getSize(find.byType(Slider)).width,
          greaterThanOrEqualTo(200),
        );
        expectNoLayoutErrors(tester, capturedErrors);

        await tester.ensureVisible(find.text('画笔'));
        await tester.pump();
        await tester.tap(find.text('画笔'));
        await tester.pump();
        expectNoLayoutErrors(tester, capturedErrors);
      },
    );

    testWidgets(
      'R64-3: AreaDrawScreen 锁定标签名头部容器 1.0x 保持40px 且 320x640 @ 3.0x 下不裁剪',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        tester.platformDispatcher.textScaleFactorTestValue = 1.0;
        addTearDown(() {
          tester.platformDispatcher.clearTextScaleFactorTestValue();
          tester.view.reset();
        });

        final capturedErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          capturedErrors.add(details);
          prevOnError?.call(details);
        };
        addTearDown(() => FlutterError.onError = prevOnError);

        late Directory dir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer;
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('gh_r64_lock_name_');
          isar = await _openTestIsar(
            dir,
            'r64_lock_name_${DateTime.now().microsecondsSinceEpoch}',
          );
          map = GameMap(name: 'R64LockMap', backgroundPath: '');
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

        const lockedLabel = '绑定标签：R64锁定区域超长名称测试';
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: AreaDrawScreen(
                gameMap: map,
                layer: layer,
                lockName: true,
                initialName: 'R64锁定区域超长名称测试',
                initialColor: 0xFF4CAF50,
              ),
            ),
          ),
        );
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text(lockedLabel).evaluate().isNotEmpty,
        );

        Finder lockedBoxFinder() => find.ancestor(
              of: find.text(lockedLabel),
              matching: find.byWidgetPredicate(
                (w) => w is Container && w.decoration != null,
              ),
            );

        expect(tester.getSize(lockedBoxFinder()).height, closeTo(40.0, 0.01));
        expectNoLayoutErrors(tester, capturedErrors);

        tester.platformDispatcher.textScaleFactorTestValue = 3.0;
        await tester.pump();

        final boxHeight = tester.getSize(lockedBoxFinder()).height;
        final textHeight = tester.getSize(find.text(lockedLabel)).height;
        expect(boxHeight, greaterThan(40.0));
        expect(boxHeight, greaterThanOrEqualTo(textHeight));
        final paintFinder = find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is AreaStrokePainter,
        );
        expect(tester.getSize(paintFinder).height, greaterThanOrEqualTo(150));
        expectNoLayoutErrors(tester, capturedErrors);
      },
    );

    testWidgets(
      'R64-4: AreaAutoTagPreviewScreen 单楼层与多楼层在 320x640 @ 3.0x 下零溢出并保留预览空间',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        tester.platformDispatcher.textScaleFactorTestValue = 3.0;
        addTearDown(() {
          tester.platformDispatcher.clearTextScaleFactorTestValue();
          tester.view.reset();
        });

        final capturedErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          capturedErrors.add(details);
          prevOnError?.call(details);
        };
        addTearDown(() => FlutterError.onError = prevOnError);

        late Directory dir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer1;
        late MapLayer layer2;
        late MapArea singleLayerArea;
        late MapArea multiLayerArea;
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('gh_r64_preview_ui_');
          isar = await _openTestIsar(
            dir,
            'r64_preview_ui_${DateTime.now().microsecondsSinceEpoch}',
          );
          map = GameMap(name: 'R64PreviewMap', backgroundPath: '');
          layer1 = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
          layer2 = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
          final tag = Tag(
            tagUuid: 'r64-preview-tag-1',
            name: 'R64测试区',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            mapId: 1,
          );
          final strokeJson = AreaDrawCodec.encodeStrokes([
            const DrawStroke(
              points: [Offset(0.2, 0.2), Offset(0.5, 0.5)],
              widthRatio: 0.08,
              isEraser: false,
            ),
          ]);
          final now = DateTime.now();
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.putAll([layer1, layer2]);
            layer1.map.value = map;
            layer2.map.value = map;
            await layer1.map.save();
            await layer2.map.save();
            map.layers.addAll([layer1, layer2]);
            await map.layers.save();
            tag.mapId = map.id;
            await isar.tags.put(tag);
            singleLayerArea = MapArea(
              name: '单楼层区域',
              colorValue: 0xFF4CAF50,
              strokes: strokeJson,
              mapId: map.id,
              layerId: layer1.id,
              tagId: tag.id,
              createdAt: now,
              updated: now,
            );
            multiLayerArea = MapArea(
              name: '全图多楼层区域',
              colorValue: 0xFF2196F3,
              strokes: strokeJson,
              mapId: map.id,
              layerId: null,
              tagId: tag.id,
              createdAt: now,
              updated: now,
            );
            await isar.mapAreas.putAll([singleLayerArea, multiLayerArea]);
          });
        });
        addTearDown(() async {
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: AreaAutoTagPreviewScreen(
                key: const ValueKey('r64-single-preview'),
                area: singleLayerArea,
                gameMap: map,
              ),
            ),
          ),
        );
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('重新计算').evaluate().isNotEmpty,
        );
        expect(find.text('重新计算'), findsOneWidget);
        expect(find.text('同步该区域标签'), findsOneWidget);
        expect(
          tester.getSize(find.byType(PhotoView)).height,
          greaterThanOrEqualTo(150),
        );
        expectNoLayoutErrors(tester, capturedErrors);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: AreaAutoTagPreviewScreen(
                key: const ValueKey('r64-multi-preview'),
                area: multiLayerArea,
                gameMap: map,
              ),
            ),
          ),
        );
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('预览楼层：').evaluate().isNotEmpty,
        );
        expect(find.text('预览楼层：'), findsOneWidget);
        expect(
          tester.getSize(find.byType(PhotoView)).height,
          greaterThanOrEqualTo(150),
        );
        expectNoLayoutErrors(tester, capturedErrors);
      },
    );

    testWidgets(
      'R64-5: GrenadeTagEditor 头部 Row 在 320px @ 3.0x 卡片内零横向溢出',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        tester.platformDispatcher.textScaleFactorTestValue = 3.0;
        addTearDown(() {
          tester.platformDispatcher.clearTextScaleFactorTestValue();
          tester.view.reset();
        });

        final capturedErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          capturedErrors.add(details);
          prevOnError?.call(details);
        };
        addTearDown(() => FlutterError.onError = prevOnError);

        late Directory dir;
        late Isar isar;
        late GameMap map;
        late Grenade grenade;
        late TagService tagService;
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('gh_r64_tag_editor_');
          isar = await _openTestIsar(
            dir,
            'r64_tag_editor_${DateTime.now().microsecondsSinceEpoch}',
          );
          tagService = TagService(isar);
          map = GameMap(name: 'R64TagEditorMap', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          grenade = Grenade(
            title: 'R64测试烟雾',
            type: GrenadeType.smoke,
            xRatio: 0.3,
            yRatio: 0.3,
          );
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            await isar.grenades.put(grenade);
            grenade.layer.value = layer;
            await grenade.layer.save();
            for (var i = 0; i < 12; i++) {
              final t = Tag(
                tagUuid: 'r64-tag-$i',
                name: '标签$i',
                colorValue: 0xFF4CAF50,
                dimension: TagDimension.custom,
                mapId: map.id,
              );
              await isar.tags.put(t);
              await isar.grenadeTags.put(
                GrenadeTag(grenadeId: grenade.id, tagId: t.id),
              );
            }
          });
        });
        addTearDown(() async {
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: GrenadeTagEditor(
                      grenadeId: grenade.id,
                      mapId: map.id,
                      tagService: tagService,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await _pumpUntilSettledSafely(
          tester,
          until: () => find.text('12 个已选').evaluate().isNotEmpty,
        );

        expect(find.text('标签'), findsOneWidget);
        expect(find.text('12 个已选'), findsOneWidget);
        expect(find.byTooltip('快速创建标签'), findsOneWidget);
        expectNoLayoutErrors(tester, capturedErrors);
      },
    );
  });

  group('Goal R1 区域绘制单击点绘与撤销抑制回归', () {
    testWidgets('R1-1: 画笔按下超过 150ms 后松手单点点绘可正常落盘，按住期间撤销松手不绘脏点', (tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_goal_r1_tap_');
        isar = await _openTestIsar(
          dir,
          'goal_r1_tap_${DateTime.now().microsecondsSinceEpoch}',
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
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      final paintFinder = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      );
      AreaStrokePainter currentPainter() =>
          tester.widget<CustomPaint>(paintFinder).painter! as AreaStrokePainter;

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
        until: () => find.text('画笔').evaluate().isNotEmpty,
      );

      final rect = tester.getRect(paintFinder);
      await tester.tap(find.text('画笔'));
      await tester.pump();

      // 1) 先正常画一笔以启用撤销，再按住 >= 150ms 后松手点绘提交第 2 笔
      await tester.dragFrom(
          rect.center + const Offset(-100, -40), const Offset(50, 0));
      await tester.pump();
      expect(currentPainter().strokes, hasLength(1));

      final holdTap = await tester.startGesture(rect.center);
      await tester.pump(const Duration(milliseconds: 160));
      expect(currentPainter().currentStroke, hasLength(1));
      await holdTap.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes, hasLength(2));
      expect(currentPainter().currentStroke, isEmpty);

      // 2) 按住期间按 Ctrl+Z 撤销后再松手，验证撤销第 2 笔且不误清抑制标记导致额外绘出脏点
      final suppressedHold =
          await tester.startGesture(rect.center + const Offset(40, 20));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(currentPainter().strokes, hasLength(1));

      await suppressedHold.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().strokes, hasLength(1));
      expect(currentPainter().currentStroke, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  group('Goal R3 区域绘制跨层钢笔重做栈保护回归', () {
    testWidgets('R3-1: 多楼层模式下钢笔全部撤销后切层切换为画笔再切回重做不生成幽灵锚点', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late MapLayer layerA;
      late MapLayer layerB;
      late Tag areaTag;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_r3_pen_redo_');
        isar = await _openTestIsar(
          dir,
          'r3_pen_redo_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'NukeR3', backgroundPath: '');
        layerA = MapLayer(name: 'A层', assetPath: '', sortOrder: 0);
        layerB = MapLayer(name: 'B层', assetPath: '', sortOrder: 1);
        areaTag = Tag(
          tagUuid: 'r3-pen-tag-1',
          name: '钢笔多楼层测试区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: 1,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.putAll([layerA, layerB]);
          layerA.map.value = map;
          layerB.map.value = map;
          await layerA.map.save();
          await layerB.map.save();
          map.layers.addAll([layerA, layerB]);
          await map.layers.save();
          areaTag.mapId = map.id;
          await isar.tags.put(areaTag);
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      final paintFinder = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is AreaStrokePainter,
      );
      AreaStrokePainter currentPainter() =>
          tester.widget<CustomPaint>(paintFinder).painter! as AreaStrokePainter;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: AreaDrawScreen(
              gameMap: map,
              layer: layerA,
              existingTagId: areaTag.id,
            ),
          ),
        ),
      );
      await _pumpUntilSettledSafely(
        tester,
        until: () => find.text('钢笔').evaluate().isNotEmpty,
      );

      // 1) 在 A 层切换钢笔并点击落点，再撤销清空
      await tester.tap(find.text('钢笔'));
      await tester.pump();
      final rect = tester.getRect(paintFinder);
      await tester.tapAt(rect.center);
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentPainter().penPoints, hasLength(1));

      await tester.tap(find.byTooltip('撤销 (Ctrl+Z)'));
      await tester.pump();
      expect(currentPainter().penPoints, isEmpty);

      // 2) 切换至 B 层后切为画笔，再切回 A 层点击重做
      await tester.tap(find.byTooltip('切换所属楼层'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('B层'));
      await _pumpUntilSettledSafely(tester);
      await tester.tap(find.text('画笔'));
      await tester.pump();

      await tester.tap(find.byTooltip('切换所属楼层'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('A层'));
      await _pumpUntilSettledSafely(tester);

      final redoBtn = find.byTooltip('重做 (Ctrl+Y)');
      if (redoBtn.evaluate().isNotEmpty) {
        await tester.tap(redoBtn);
        await tester.pump();
      }
      expect(currentPainter().penPoints, isEmpty);
      expect(find.text('闭合填充'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'R10-2: AreaManagerScreen 在 1.0x 与 3.0x 字号下滚至底部时末项卡片露出在扩展 FAB 上方且删除按钮可点击',
      (tester) async {
        addTearDown(tester.view.reset);

        late Directory dir;
        late Isar isar;
        late GameMap map;
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('gh_r10_2_fab_');
          isar = await _openTestIsar(
            dir,
            'r10_2_fab_${DateTime.now().microsecondsSinceEpoch}',
          );
          map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            for (var i = 0; i < 10; i++) {
              final tag = Tag(
                tagUuid: 'r10-2-tag-$i',
                name: 'R10区域_$i',
                colorValue: 0xFF4CAF50,
                dimension: TagDimension.area,
                isSystem: false,
                mapId: map.id,
              );
              await isar.tags.put(tag);
              await isar.mapAreas.put(
                MapArea(
                  name: 'R10区域_$i',
                  colorValue: 0xFF4CAF50,
                  strokes:
                      '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.1},{"x":0.2,"y":0.2}]}]',
                  mapId: map.id,
                  layerId: layer.id,
                  tagId: tag.id,
                  createdAt: DateTime(2026, 12, 1, 10, i),
                ),
              );
            }
          });
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        });

        for (final entry in const [
          (size: Size(360, 568), scale: 1.0),
          (size: Size(320, 568), scale: 3.0),
        ]) {
          tester.view.physicalSize = entry.size;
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
                overrides: [isarProvider.overrideWithValue(isar)],
                child: MaterialApp(
                  builder: (ctx, child) => MediaQuery(
                    data: MediaQuery.of(ctx).copyWith(
                      size: entry.size,
                      textScaler: TextScaler.linear(entry.scale),
                    ),
                    child: child!,
                  ),
                  home: AreaManagerScreen(gameMap: map),
                ),
              ),
            );
            await _pumpUntilSettledSafely(
              tester,
              until: () => find.byType(ListView).evaluate().isNotEmpty,
            );

            // 多步滚至实际 maxScrollExtent，确保懒布局完成后真正触底
            final scrollable = tester.state<ScrollableState>(
              find.descendant(
                of: find.byType(ListView),
                matching: find.byType(Scrollable),
              ),
            );
            for (var k = 0; k < 6; k++) {
              final target = scrollable.position.maxScrollExtent;
              scrollable.position.jumpTo(target);
              await tester.pump();
              if ((scrollable.position.maxScrollExtent - target).abs() <= 0.5 &&
                  k > 0) {
                break;
              }
            }
            await tester.pumpAndSettle();

            final lastCard = find.byType(Card).last;
            final fabFinder = find.byType(FloatingActionButton);
            expect(lastCard, findsOneWidget);
            expect(fabFinder, findsOneWidget);
            expect(
              tester.getRect(lastCard).bottom,
              lessThanOrEqualTo(tester.getRect(fabFinder).top),
            );

            // 若 3.0x 下末项卡片高于视口，将删除按钮滚入可视区后点击验证不被 FAB 遮挡
            final delBtn = find.descendant(
              of: lastCard,
              matching: find.byIcon(Icons.delete_outline),
            );
            await tester.ensureVisible(delBtn);
            await tester.pumpAndSettle();
            await tester.tap(delBtn);
            await tester.pump();
            await _pumpUntilSettledSafely(
              tester,
              until: () => find.byType(AlertDialog).evaluate().isNotEmpty,
            );
            expect(find.byType(AlertDialog), findsOneWidget);
            expect(find.byType(AreaDrawScreen), findsNothing);
            await tester.tap(find.text('取消'));
            await _pumpUntilSettledSafely(
              tester,
              until: () => find.byType(AlertDialog).evaluate().isEmpty,
            );

            expect(flutterErrors, isEmpty);
            expect(tester.takeException(), isNull);
          } finally {
            FlutterError.onError = prevOnError;
          }
        }
      },
    );

    testWidgets(
      'R13-1 AreaManagerScreen 在 320x568 padded 1.0x 与 3.0x 下尾部 3 按钮紧凑排版且区域标题宽度充足',
      (tester) async {
        addTearDown(tester.view.reset);

        late Directory dir;
        late Isar isar;
        late GameMap map;
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('gh_r13_1_');
          isar = await _openTestIsar(
            dir,
            'r13_1_${DateTime.now().microsecondsSinceEpoch}',
          );
          map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            final tag = Tag(
              tagUuid: 'r13-1-tag',
              name: 'A点中路控制区测试长标题',
              colorValue: 0xFF4CAF50,
              dimension: TagDimension.area,
              isSystem: false,
              mapId: map.id,
            );
            await isar.tags.put(tag);
            await isar.mapAreas.put(
              MapArea(
                name: 'A点中路控制区测试长标题',
                colorValue: 0xFF4CAF50,
                strokes:
                    '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.1},{"x":0.2,"y":0.2}]}]',
                mapId: map.id,
                layerId: layer.id,
                tagId: tag.id,
                createdAt: DateTime(2026, 12, 1),
              ),
            );
          });
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        });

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
                overrides: [isarProvider.overrideWithValue(isar)],
                child: MaterialApp(
                  theme: ThemeData.dark(useMaterial3: true).copyWith(
                    materialTapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  builder: (ctx, child) => MediaQuery(
                    data: MediaQuery.of(ctx).copyWith(
                      size: const Size(320, 568),
                      textScaler: TextScaler.linear(scale),
                    ),
                    child: child!,
                  ),
                  home: AreaManagerScreen(gameMap: map),
                ),
              ),
            );
            await _pumpUntilSettledSafely(
              tester,
              until: () => find.text('A点中路控制区测试长标题').evaluate().isNotEmpty,
            );

            expect(find.byIcon(Icons.auto_awesome), findsOneWidget);
            expect(find.byIcon(Icons.edit_outlined), findsOneWidget);
            expect(find.byIcon(Icons.delete_outline), findsOneWidget);

            final titleRect = tester.getRect(find.text('A点中路控制区测试长标题'));
            expect(
              titleRect.width,
              greaterThanOrEqualTo(60.0),
              reason: '${scale}x 下区域标题不应被尾部 3 个按钮挤窄至 30px',
            );
            expect(flutterErrors, isEmpty);
            expect(tester.takeException(), isNull);
          } finally {
            FlutterError.onError = prevOnError;
          }
        }
      },
    );

    testWidgets(
      'R13-2 AreaDrawScreen 多楼层模式在 320x568 padded 1.0x 与 3.0x 下 AppBar 标题宽度充足且 4 个按钮共存无溢出',
      (tester) async {
        addTearDown(tester.view.reset);

        late Directory dir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer1;
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('gh_r13_2_');
          isar = await _openTestIsar(
            dir,
            'r13_2_${DateTime.now().microsecondsSinceEpoch}',
          );
          map = GameMap(name: 'Nuke', backgroundPath: '');
          layer1 = MapLayer(name: 'B1层', assetPath: '', sortOrder: 0);
          final layer2 = MapLayer(name: 'F2层', assetPath: '', sortOrder: 1);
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
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        });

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
                overrides: [isarProvider.overrideWithValue(isar)],
                child: MaterialApp(
                  theme: ThemeData.dark(useMaterial3: true).copyWith(
                    materialTapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  builder: (ctx, child) => MediaQuery(
                    data: MediaQuery.of(ctx).copyWith(
                      size: const Size(320, 568),
                      textScaler: TextScaler.linear(scale),
                    ),
                    child: child!,
                  ),
                  home: AreaDrawScreen(gameMap: map, layer: layer1),
                ),
              ),
            );
            await _pumpUntilSettledSafely(
              tester,
              until: () => find.byTooltip('切换所属楼层').evaluate().isNotEmpty,
            );

            expect(find.byTooltip('切换所属楼层'), findsOneWidget);
            expect(find.byTooltip('撤销 (Ctrl+Z)'), findsOneWidget);
            expect(find.byTooltip('重做 (Ctrl+Y)'), findsOneWidget);
            expect(find.byTooltip('清除'), findsOneWidget);

            final titleRect = tester.getRect(find.textContaining('绘制区域'));
            expect(
              titleRect.width,
              greaterThanOrEqualTo(72.0),
              reason: '${scale}x 下多楼层 AppBar 标题不应被 4 个 actions 按钮挤爆',
            );
            expect(flutterErrors, isEmpty);
            expect(tester.takeException(), isNull);
          } finally {
            FlutterError.onError = prevOnError;
          }
        }
      },
    );

    testWidgets(
      'R20-1 AreaAutoTagPreviewScreen 在 900x425 padded 1.0x 多楼层全楼层区域下启用面板限高，地图预览区高度充足且无溢出',
      (tester) async {
        addTearDown(tester.view.reset);
        tester.view.physicalSize = const Size(900, 425);
        tester.view.devicePixelRatio = 1.0;

        late Directory dir;
        late Isar isar;
        late GameMap map;
        late MapArea area;
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('gh_r20_1_');
          isar = await _openTestIsar(
            dir,
            'r20_1_${DateTime.now().microsecondsSinceEpoch}',
          );
          map = GameMap(name: 'Nuke', backgroundPath: '');
          final layer1 = MapLayer(name: '楼层A', assetPath: '', sortOrder: 0);
          final layer2 = MapLayer(name: '楼层B', assetPath: '', sortOrder: 1);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.putAll([layer1, layer2]);
            layer1.map.value = map;
            layer2.map.value = map;
            await layer1.map.save();
            await layer2.map.save();
            map.layers.addAll([layer1, layer2]);
            await map.layers.save();
            final tag = Tag(
              tagUuid: 'r20-1-area-tag',
              name: '全楼层测试区',
              colorValue: 0xFF4CAF50,
              dimension: TagDimension.area,
              mapId: map.id,
            );
            await isar.tags.put(tag);
            area = MapArea(
              name: '全楼层测试区',
              colorValue: 0xFF4CAF50,
              strokes:
                  '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]',
              mapId: map.id,
              layerId: null,
              tagId: tag.id,
              createdAt: DateTime.now(),
            );
            await isar.mapAreas.put(area);
          });
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        });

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
                theme: ThemeData.dark(useMaterial3: true).copyWith(
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                ),
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(900, 425),
                    textScaler: const TextScaler.linear(1.0),
                  ),
                  child: child!,
                ),
                home: AreaAutoTagPreviewScreen(gameMap: map, area: area),
              ),
            ),
          );
          await _pumpUntilSettledSafely(
            tester,
            until: () =>
                find.byType(AreaPreviewHeader).evaluate().isNotEmpty &&
                find.byType(PhotoView).evaluate().isNotEmpty,
          );

          final photoRect = tester.getRect(find.byType(PhotoView));
          expect(photoRect.height, greaterThanOrEqualTo(130.0));
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
        }
      },
    );

    testWidgets(
      'R21-1 AreaAutoTagPreviewScreen 窗口高度跨过 460px 切换面板限高时复用 PhotoView 不丢失缩放与位置',
      (tester) async {
        addTearDown(tester.view.reset);
        tester.view.physicalSize = const Size(900, 720);
        tester.view.devicePixelRatio = 1.0;

        late Directory dir;
        late Isar isar;
        late GameMap map;
        late MapArea area;
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('gh_r21_1_');
          isar = await _openTestIsar(
            dir,
            'r21_1_${DateTime.now().microsecondsSinceEpoch}',
          );
          map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer1 = MapLayer(name: '楼层A', assetPath: '', sortOrder: 0);
          final layer2 = MapLayer(name: '楼层B', assetPath: '', sortOrder: 1);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.putAll([layer1, layer2]);
            layer1.map.value = map;
            layer2.map.value = map;
            await layer1.map.save();
            await layer2.map.save();
            map.layers.addAll([layer1, layer2]);
            await map.layers.save();
            final tag = Tag(
              tagUuid: 'r21-1-area-tag',
              name: '跨阈值预览区',
              colorValue: 0xFF4CAF50,
              dimension: TagDimension.area,
              mapId: map.id,
            );
            await isar.tags.put(tag);
            area = MapArea(
              name: '跨阈值预览区',
              colorValue: 0xFF4CAF50,
              strokes:
                  '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]',
              mapId: map.id,
              layerId: null,
              tagId: tag.id,
              createdAt: DateTime.now(),
            );
            await isar.mapAreas.put(area);
          });
        });

        final sizeNotifier = ValueNotifier<Size>(const Size(900, 720));
        addTearDown(() async {
          sizeNotifier.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: ValueListenableBuilder<Size>(
                valueListenable: sizeNotifier,
                builder: (context, viewportSize, child) => MaterialApp(
                  builder: (ctx, appChild) => MediaQuery(
                    data: MediaQuery.of(ctx).copyWith(
                      size: viewportSize,
                      textScaler: const TextScaler.linear(1.0),
                    ),
                    child: appChild!,
                  ),
                  home: child,
                ),
                child: AreaAutoTagPreviewScreen(gameMap: map, area: area),
              ),
            ),
          );
          await _pumpUntilSettledSafely(
            tester,
            until: () => find.byType(PhotoView).evaluate().isNotEmpty,
          );

          final photoElementBefore = tester.element(find.byType(PhotoView));
          final photoViewBefore =
              tester.widget<PhotoView>(find.byType(PhotoView));
          final controller = photoViewBefore.controller! as PhotoViewController;
          final previewRect = tester.getRect(find.byType(PhotoView));

          // 非中心点滚轮连续放大，产生明确的高缩放比与非零平移偏移
          final zoomAnchor = previewRect.topLeft +
              Offset(previewRect.width * 0.72, previewRect.height * 0.28);
          for (var i = 0; i < 4; i++) {
            await tester.sendEventToBinding(
              PointerScrollEvent(
                position: zoomAnchor,
                scrollDelta: const Offset(0, -120),
              ),
            );
            await tester.pump();
          }
          final scaleBefore = controller.scale!;
          final positionBefore = controller.position;
          expect(scaleBefore, greaterThan(1.3));
          expect(positionBefore.distance, greaterThan(1.0));

          // 窗口高度缩小跨越 460px 进入 constrainPanels 限高分支，验证 PhotoView 不被卸载重建
          tester.view.physicalSize = const Size(900, 425);
          sizeNotifier.value = const Size(900, 425);
          await tester.pump();

          expect(
            identical(
                tester.element(find.byType(PhotoView)), photoElementBefore),
            isTrue,
          );
          expect(controller.scale!, closeTo(scaleBefore, 1e-4));

          // 再恢复至 900x720 退出限高分支，仍复用同一 Element 且无异常
          tester.view.physicalSize = const Size(900, 720);
          sizeNotifier.value = const Size(900, 720);
          await tester.pump();

          expect(
            identical(
                tester.element(find.byType(PhotoView)), photoElementBefore),
            isTrue,
          );
          expect(controller.scale!, closeTo(scaleBefore, 1e-4));
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
        }
      },
    );

    testWidgets(
      'R22-2 AreaDrawScreen 与 ImpactPointPickerScreen 非中心滚轮缩小后改变窗口尺寸不被重置回 1.0x',
      (tester) async {
        addTearDown(tester.view.reset);
        tester.view.devicePixelRatio = 1.0;

        late Directory dir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer;
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('gh_r22_2_');
          isar = await _openTestIsar(
            dir,
            'r22_2_${DateTime.now().microsecondsSinceEpoch}',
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

        final sizeNotifier = ValueNotifier<Size>(const Size(900, 520));
        addTearDown(() async {
          sizeNotifier.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
        });

        Future<void> verifyWheelZoomOutPersistsOnResize(Widget page) async {
          tester.view.physicalSize = const Size(900, 520);
          sizeNotifier.value = const Size(900, 520);
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: ValueListenableBuilder<Size>(
                valueListenable: sizeNotifier,
                builder: (context, viewportSize, child) => MaterialApp(
                  builder: (ctx, appChild) => MediaQuery(
                    data: MediaQuery.of(ctx).copyWith(
                      size: viewportSize,
                      textScaler: const TextScaler.linear(1.0),
                    ),
                    child: appChild!,
                  ),
                  home: child,
                ),
                child: page,
              ),
            ),
          );
          await _pumpUntilSettledSafely(
            tester,
            until: () => find.byType(PhotoView).evaluate().isNotEmpty,
          );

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

          // 缩小窗口触发 PhotoView 边界重算，缩放倍率应保持缩小状态而不重置回 1.0
          tester.view.physicalSize = const Size(820, 440);
          sizeNotifier.value = const Size(820, 440);
          await tester.pump();
          expect(controller.scale!, lessThan(0.95));
        }

        await verifyWheelZoomOutPersistsOnResize(
          AreaDrawScreen(gameMap: map, layer: layer),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        await verifyWheelZoomOutPersistsOnResize(
          ImpactPointPickerScreen(
            grenadeId: 1,
            throwX: 0.4,
            throwY: 0.4,
            layerId: layer.id,
          ),
        );
        expect(tester.takeException(), isNull);
      },
    );
  });
}

class _AreaPreviewInterceptIsar implements Isar {
  final Isar _real;
  final Future<GameMap?> Function(Future<GameMap?> Function() fetch)? onGetMap;
  final Future<T> Function<T>(Future<T> Function() run)? onWriteTxn;
  final Future<List<MapArea>> Function(Future<List<MapArea>> Function() fetch)?
      onQueryMapAreas;
  final Future<List<Tag>> Function(Future<List<Tag>> Function() fetch)?
      onQueryTags;
  final bool? overrideIsOpen;
  final bool throwOnMapAreasCollection;
  final bool throwOnTagsCollection;

  _AreaPreviewInterceptIsar(
    this._real, {
    this.onGetMap,
    this.onWriteTxn,
    this.onQueryMapAreas,
    this.onQueryTags,
    this.overrideIsOpen,
    this.throwOnMapAreasCollection = false,
    this.throwOnTagsCollection = false,
  });

  @override
  bool get isOpen => overrideIsOpen ?? _real.isOpen;

  @override
  IsarCollection<T> collection<T>() {
    if (throwOnMapAreasCollection && T == MapArea) {
      throw IsarError('模拟 IsarError: 区域集合读取异常');
    }
    if (throwOnTagsCollection && T == Tag) {
      throw StateError('模拟标签集合读取异常');
    }
    final mapInterceptor = onGetMap;
    if (T == GameMap && mapInterceptor != null) {
      return _InterceptingGameMapCollection(
        _real.collection<GameMap>(),
        mapInterceptor,
      ) as IsarCollection<T>;
    }
    final areaInterceptor = onQueryMapAreas;
    if (T == MapArea && areaInterceptor != null) {
      return _InterceptingMapAreaCollection(
        _real.collection<MapArea>(),
        areaInterceptor,
      ) as IsarCollection<T>;
    }
    final tagInterceptor = onQueryTags;
    if (T == Tag && tagInterceptor != null) {
      return _InterceptingTagCollection(
        _real.collection<Tag>(),
        tagInterceptor,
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

mixin _InterceptingCollectionMixin<E> implements IsarCollection<E> {
  IsarCollection<E> get _real;
  Future<List<E>> Function(Future<List<E>> Function() fetch) get _onQuery;

  @override
  Isar get isar => _real.isar;

  @override
  CollectionSchema<E> get schema => _real.schema;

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
    if (R == E) {
      return _InterceptingQuery<E>(
        query as Query<E>,
        _onQuery,
      ) as Query<R>;
    }
    return query;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _InterceptingMapAreaCollection
    with _InterceptingCollectionMixin<MapArea> {
  @override
  final IsarCollection<MapArea> _real;
  @override
  final Future<List<MapArea>> Function(Future<List<MapArea>> Function() fetch)
      _onQuery;

  _InterceptingMapAreaCollection(this._real, this._onQuery);
}

class _InterceptingTagCollection extends IsarCollection<Tag>
    with _InterceptingCollectionMixin<Tag> {
  @override
  final IsarCollection<Tag> _real;
  @override
  final Future<List<Tag>> Function(Future<List<Tag>> Function() fetch) _onQuery;

  _InterceptingTagCollection(this._real, this._onQuery);

  @override
  Future<List<Tag?>> getAll(List<Id> ids) => _real.getAll(ids);
}

class _InterceptingQuery<E> implements Query<E> {
  final Query<E> _real;
  final Future<List<E>> Function(Future<List<E>> Function() fetch) _onQuery;

  _InterceptingQuery(this._real, this._onQuery);

  @override
  Isar get isar => _real.isar;

  @override
  Future<List<E>> findAll() => _onQuery(() => _real.findAll());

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

class _R58InterceptIsar implements Isar {
  final Isar _real;
  final Future<List<MapArea>> Function(Future<List<MapArea>> Function() fetch)
      onQueryMapAreas;

  _R58InterceptIsar(this._real, {required this.onQueryMapAreas});

  @override
  bool get isOpen => _real.isOpen;

  @override
  IsarCollection<T> collection<T>() {
    if (T == MapArea) {
      return _R58InterceptMapAreaCollection(
        _real.collection<MapArea>(),
        onQueryMapAreas,
      ) as IsarCollection<T>;
    }
    return _real.collection<T>();
  }

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) {
    return _real.writeTxn(callback, silent: silent);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _R58InterceptMapAreaCollection extends IsarCollection<MapArea>
    with _InterceptingCollectionMixin<MapArea> {
  @override
  final IsarCollection<MapArea> _real;
  @override
  final Future<List<MapArea>> Function(Future<List<MapArea>> Function() fetch)
      _onQuery;

  _R58InterceptMapAreaCollection(this._real, this._onQuery);
}
