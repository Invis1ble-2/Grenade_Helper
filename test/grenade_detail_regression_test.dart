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
import 'package:grenade_helper/screens/area_draw_screen.dart';
import 'package:grenade_helper/screens/grenade_detail/detail_dialogs.dart';
import 'package:grenade_helper/screens/grenade_detail_screen.dart';
import 'package:grenade_helper/screens/impact_picker/impact_picker_widgets.dart';
import 'package:grenade_helper/screens/impact_point_picker_screen.dart';
import 'package:grenade_helper/services/media_handle_service.dart';
import 'package:grenade_helper/theme/app_design_system.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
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

void main() {
  setUpAll(() async {
    await _initIsarCoreForTest();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('GrenadeDetailScreen 加载不存在的 grenadeId 展示安全兜底页并可正常返回',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    late Directory tempDir;
    late Isar isar;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_missing_detail_');
      isar = await _openTestIsar(tempDir, 'missing_detail');
    });

    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(ctx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const GrenadeDetailScreen(
                            grenadeId: 999999,
                            isEditing: false,
                          ),
                        ),
                      );
                    },
                    child: const Text('打开详情'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开详情'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('道具不存在或已被删除').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();

      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(AppBar), findsOneWidget);
      expect(find.text('道具详情'), findsOneWidget);
      expect(find.text('道具不存在或已被删除'), findsOneWidget);

      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(find.text('打开详情'), findsOneWidget);
      expect(find.text('道具不存在或已被删除'), findsNothing);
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

  testWidgets(
      'showAddStepBottomSheet 接收 initialTitle 与 initialDescription 预填初始文本',
      (tester) async {
    AddStepResult? result;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () async {
                result = await showAddStepBottomSheet(
                  ctx,
                  initialTitle: '回填标题：瞄点',
                  initialDescription: '回填说明：准星对齐窗框右上角',
                );
              },
              child: const Text('打开新增步骤'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开新增步骤'));
    await tester.pumpAndSettle();

    expect(find.text('添加步骤'), findsOneWidget);
    expect(find.text('回填标题：瞄点'), findsOneWidget);
    expect(find.text('回填说明：准星对齐窗框右上角'), findsOneWidget);

    final fields =
        tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields, hasLength(2));
    expect(fields[0].controller?.text, '回填标题：瞄点');
    expect(fields[1].controller?.text, '回填说明：准星对齐窗框右上角');

    await tester.tap(find.text('保存 (仅文字)'));
    await tester.pumpAndSettle();

    expect(result, isNotNull);
    expect(result!.action, AddStepAction.textOnly);
    expect(result!.title, '回填标题：瞄点');
    expect(result!.description, '回填说明：准星对齐窗框右上角');
    expect(tester.takeException(), isNull);
  });

  testWidgets('VideoPlayerWidget 在无原生播放器平台插件下切换 file 与销毁不抛未捕获异常',
      (tester) async {
    final fileA = File(p.join(Directory.current.path, 'video_switch_a.mp4'));
    final fileB = File(p.join(Directory.current.path, 'video_switch_b.mp4'));

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: VideoPlayerWidget(file: fileA),
        ),
      ),
    );
    await tester.pump();

    // 无原生插件时 VideoPlayerController.initialize 无法完成，界面保持加载指示器
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: VideoPlayerWidget(file: fileB),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    // 确保 unmount 后 unregister 生效，后续释放调用不会报错
    await MediaHandleService.releaseLocalPaths([fileA.path, fileB.path]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ImpactPointPickerScreen 与 AreaDrawScreen 在缺楼层时渲染兜底页面并支持返回',
      (tester) async {
    late Directory tempDir;
    late Isar isar;
    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_missing_layer_');
      isar = await _openTestIsar(
        tempDir,
        'missing_layer_db_${DateTime.now().microsecondsSinceEpoch}',
      );
    });

    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Column(
                children: [
                  Builder(
                    builder: (ctx) => ElevatedButton(
                      onPressed: () {
                        Navigator.of(ctx).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const ImpactPointPickerScreen(
                              grenadeId: 1,
                              throwX: 0.5,
                              throwY: 0.5,
                              layerId: 999999,
                            ),
                          ),
                        );
                      },
                      child: const Text('打开选点'),
                    ),
                  ),
                  Builder(
                    builder: (ctx) => ElevatedButton(
                      onPressed: () {
                        Navigator.of(ctx).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const AreaDrawScreen.impactArea(
                              layerId: 999999,
                            ),
                          ),
                        );
                      },
                      child: const Text('打开绘制区域'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开选点'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('关联楼层不存在').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
      expect(find.text('关联楼层不存在'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(BackButton), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('打开选点'), findsOneWidget);

      await tester.tap(find.text('打开绘制区域'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('关联楼层不存在').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
      expect(find.text('关联楼层不存在'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(BackButton), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('打开绘制区域'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.runAsync(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
    }
  });

  group('第七轮爆点详情、重合投掷点隐藏与缺失媒体占位回归', () {
    testWidgets('零长重合爆点退出再进详情仍自动显示设置投掷点，且选点页不渲染重合假投掷点', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar isar;
      late Grenade gZero;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_detail_zero_pt_');
        isar = await _openTestIsar(tempDir, 'detail_zero_pt');
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gZero = Grenade(
          title: '未设真实投掷点烟',
          type: GrenadeType.smoke,
          xRatio: 0.45,
          yRatio: 0.55,
        )
          ..impactXRatio = 0.45
          ..impactYRatio = 0.55;
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          await isar.grenades.put(gZero);
          gZero.layer.value = layer;
          await gZero.layer.save();
        });
      });

      try {
        // 模拟退出详情后以默认的 pickThrowPoint: false 重进编辑态
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                grenadeId: gZero.id,
                isEditing: true,
                pickThrowPoint: false,
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.text('投掷点位置').evaluate().isNotEmpty) break;
        }

        expect(find.text('投掷点位置'), findsOneWidget);
        expect(find.text('尚未设置投掷点'), findsOneWidget);
        expect(find.text('设置投掷点'), findsOneWidget);

        await tester.ensureVisible(find.text('设置投掷点'));
        await tester.pump();
        await tester.tap(find.text('设置投掷点'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (find.byType(ImpactPointPickerScreen).evaluate().isNotEmpty &&
              find.byType(ImpactPointMarker).evaluate().isNotEmpty) {
            break;
          }
        }

        expect(find.byType(ImpactPointPickerScreen), findsOneWidget);
        // 仅渲染爆点图标，跳过零长重合的假投掷点图标
        expect(find.byType(ImpactPointMarker), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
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
    });

    testWidgets('详情页缺失文件与 0 字节步骤图展示图片不存在占位不崩溃', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar isar;
      late Grenade gBrokenImg;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_detail_broken_');
        isar = await _openTestIsar(tempDir, 'detail_broken');
        final zeroImg = File(p.join(tempDir.path, 'empty_step.png'))
          ..createSync();
        final missingPath = p.join(tempDir.path, 'non_existent_step.png');

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gBrokenImg = Grenade(
          title: '断图测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        final step = GrenadeStep(title: '步骤1', description: '站位', stepIndex: 0);
        final mMissing = StepMedia(
          localPath: missingPath,
          type: MediaType.image,
          sortOrder: 0,
        );
        final mZero = StepMedia(
          localPath: zeroImg.path,
          type: MediaType.image,
          sortOrder: 1,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          await isar.grenades.put(gBrokenImg);
          gBrokenImg.layer.value = layer;
          await gBrokenImg.layer.save();
          await isar.grenadeSteps.put(step);
          gBrokenImg.steps.add(step);
          await gBrokenImg.steps.save();
          await isar.stepMedias.putAll([mMissing, mZero]);
          step.medias.addAll([mMissing, mZero]);
          await step.medias.save();
        });
      });
      addTearDown(() async {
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
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              grenadeId: gBrokenImg.id,
              isEditing: false,
            ),
          ),
        ),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('图片不存在或无法加载').evaluate().length == 2) break;
      }

      expect(find.text('图片不存在或无法加载'), findsNWidgets(2));
      expect(find.byIcon(Icons.broken_image_outlined), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });
}
