import 'dart:async';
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
import 'package:grenade_helper/screens/grenade_detail/detail_step_widgets.dart';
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

    // 无原生插件时 create 阶段抛错不再挂起等待，立即脱离加载态展示错误文本
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.textContaining('UnimplementedError'), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: VideoPlayerWidget(file: fileB),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.textContaining('UnimplementedError'), findsOneWidget);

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

  group('第八轮详情清除爆点守卫与部分重复媒体重排回归', () {
    testWidgets(
        'ImpactPointSectionCard 按 throwMode 与 hasThrowPoint 精确切换隐藏/清除爆点/清除三态',
        (tester) async {
      var clearTapCount = 0;

      // 1) throwMode && !hasThrowPoint：不显示任何清除按钮
      final unsetThrowGrenade = Grenade(
        title: '未设投掷点烟',
        type: GrenadeType.smoke,
        xRatio: 0.5,
        yRatio: 0.5,
      )
        ..impactXRatio = 0.5
        ..impactYRatio = 0.5;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: ImpactPointSectionCard(
              grenade: unsetThrowGrenade,
              isEditing: true,
              pickThrowPoint: true,
              onViewImpactPoint: () {},
              onPickThrowPoint: () {},
              onPickImpactPoint: () {},
              onClearImpactPoint: () => clearTapCount++,
              onDrawImpactArea: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('设置投掷点'), findsOneWidget);
      expect(find.text('清除'), findsNothing);
      expect(find.text('清除爆点'), findsNothing);

      // 2) throwMode && hasThrowPoint：显示「清除爆点」按钮并可回调
      final hasThrowGrenade = Grenade(
        title: '已设投掷点烟',
        type: GrenadeType.smoke,
        xRatio: 0.2,
        yRatio: 0.2,
      )
        ..impactXRatio = 0.6
        ..impactYRatio = 0.6;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: ImpactPointSectionCard(
              grenade: hasThrowGrenade,
              isEditing: true,
              pickThrowPoint: true,
              onViewImpactPoint: () {},
              onPickThrowPoint: () {},
              onPickImpactPoint: () {},
              onClearImpactPoint: () => clearTapCount++,
              onDrawImpactArea: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('修改投掷点'), findsOneWidget);
      expect(find.text('清除爆点'), findsOneWidget);
      expect(find.text('清除'), findsNothing);
      await tester.tap(find.text('清除爆点'));
      await tester.pump();
      expect(clearTapCount, 1);

      // 3) !throwMode：保持显示「清除」按钮
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: ImpactPointSectionCard(
              grenade: hasThrowGrenade,
              isEditing: true,
              pickThrowPoint: false,
              onViewImpactPoint: () {},
              onPickThrowPoint: () {},
              onPickImpactPoint: () {},
              onClearImpactPoint: () => clearTapCount++,
              onDrawImpactArea: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('修改爆点'), findsOneWidget);
      expect(find.text('清除'), findsOneWidget);
      expect(find.text('清除爆点'), findsNothing);
      await tester.tap(find.text('清除'));
      await tester.pump();
      expect(clearTapCount, 2);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'GrenadeDetailScreen._swapMediaOrder 在部分重复 sortOrder([0, 0, 1]) 时真实重排并写库',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const pngBytes = <int>[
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
      late Isar isar;
      late Grenade gSwap;
      late StepMedia mA;
      late StepMedia mB;
      late StepMedia mC;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_media_dup_swap_');
        isar = await _openTestIsar(tempDir, 'media_dup_swap');
        final fA = File(p.join(tempDir.path, 'img_a.png'))
          ..writeAsBytesSync(pngBytes);
        final fB = File(p.join(tempDir.path, 'img_b.png'))
          ..writeAsBytesSync(pngBytes);
        final fC = File(p.join(tempDir.path, 'img_c.png'))
          ..writeAsBytesSync(pngBytes);

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gSwap = Grenade(
          title: '重复排序媒体烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        final step = GrenadeStep(title: '站位', description: '看点', stepIndex: 0);
        mA = StepMedia(localPath: fA.path, type: MediaType.image, sortOrder: 0);
        mB = StepMedia(localPath: fB.path, type: MediaType.image, sortOrder: 0);
        mC = StepMedia(localPath: fC.path, type: MediaType.image, sortOrder: 1);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          await isar.grenades.put(gSwap);
          gSwap.layer.value = layer;
          await gSwap.layer.save();
          await isar.grenadeSteps.put(step);
          gSwap.steps.add(step);
          await gSwap.steps.save();
          await isar.stepMedias.putAll([mA, mB, mC]);
          step.medias.addAll([mA, mB, mC]);
          await step.medias.save();
        });
      });
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                grenadeId: gSwap.id,
                isEditing: true,
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.byTooltip('下移').evaluate().length == 3) break;
        }
        expect(find.byTooltip('下移'), findsNWidgets(3));

        List<int> uiMediaOrder() => tester
            .widgetList<StepMediaItemRow>(find.byType(StepMediaItemRow))
            .map((w) => w.media.id)
            .toList();

        // 对首项 (sortOrder == 0) 点击下移与第二项 (sortOrder == 0) 交换，应先归一化 [0,1,2] 再交换为 [1,0,2]
        final downBtn = find.byTooltip('下移').first;
        await tester.ensureVisible(downBtn);
        await tester.pump();
        await tester.tap(downBtn);
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          final order = uiMediaOrder();
          if (order.length == 3 &&
              order[0] == mB.id &&
              order[1] == mA.id &&
              order[2] == mC.id) {
            break;
          }
        }
        expect(uiMediaOrder(), equals([mB.id, mA.id, mC.id]));

        final afterFirstDown = [
          isar.stepMedias.getSync(mA.id)!,
          isar.stepMedias.getSync(mB.id)!,
          isar.stepMedias.getSync(mC.id)!,
        ]..sort((x, y) => x.sortOrder.compareTo(y.sortOrder));
        expect(
          afterFirstDown.map((e) => e.id).toList(),
          equals([mB.id, mA.id, mC.id]),
        );
        expect(
            afterFirstDown.map((e) => e.sortOrder).toList(), equals([0, 1, 2]));

        // 再对最后一项 (mC) 点击上移，应与 mA 交换变成 [mB, mC, mA]
        final upBtn = find.byTooltip('上移').last;
        await tester.ensureVisible(upBtn);
        await tester.pump();
        await tester.tap(upBtn);
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          final order = uiMediaOrder();
          if (order.length == 3 &&
              order[0] == mB.id &&
              order[1] == mC.id &&
              order[2] == mA.id) {
            break;
          }
        }
        expect(uiMediaOrder(), equals([mB.id, mC.id, mA.id]));

        final afterUp = [
          isar.stepMedias.getSync(mA.id)!,
          isar.stepMedias.getSync(mB.id)!,
          isar.stepMedias.getSync(mC.id)!,
        ]..sort((x, y) => x.sortOrder.compareTo(y.sortOrder));
        expect(
            afterUp.map((e) => e.id).toList(), equals([mB.id, mC.id, mA.id]));
        expect(afterUp.map((e) => e.sortOrder).toList(), equals([0, 1, 2]));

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
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });

    testWidgets(
        'GrenadeDetailScreen 修改标题保存与交换媒体排序后立即退页不抛 ref 异常且 hasLocalEdits 落库',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const pngBytes = <int>[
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
      late Isar isar;
      late Grenade gTitle;
      late Grenade gMedia;
      late StepMedia m1;
      late StepMedia m2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_detail_fast_pop_');
        isar = await _openTestIsar(tempDir, 'detail_fast_pop');
        final f1 = File(p.join(tempDir.path, 'fast_1.png'))
          ..writeAsBytesSync(pngBytes);
        final f2 = File(p.join(tempDir.path, 'fast_2.png'))
          ..writeAsBytesSync(pngBytes);

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gTitle = Grenade(
          title: '待改标题烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
          hasLocalEdits: false,
        );
        gMedia = Grenade(
          title: '待排媒体烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
          hasLocalEdits: false,
        );
        final step = GrenadeStep(title: '步骤', description: '说明', stepIndex: 0);
        m1 = StepMedia(localPath: f1.path, type: MediaType.image, sortOrder: 0);
        m2 = StepMedia(localPath: f2.path, type: MediaType.image, sortOrder: 1);

        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          await isar.grenades.putAll([gTitle, gMedia]);
          gTitle.layer.value = layer;
          gMedia.layer.value = layer;
          await gTitle.layer.save();
          await gMedia.layer.save();
          await isar.grenadeSteps.put(step);
          gMedia.steps.add(step);
          await gMedia.steps.save();
          await isar.stepMedias.putAll([m1, m2]);
          step.medias.addAll([m1, m2]);
          await step.medias.save();
        });
      });

      final navKey = GlobalKey<NavigatorState>();
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              navigatorKey: navKey,
              theme: AppTheme.dark(),
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: Column(
                    children: [
                      ElevatedButton(
                        onPressed: () => Navigator.push(
                          ctx,
                          MaterialPageRoute(
                            builder: (_) => GrenadeDetailScreen(
                              grenadeId: gTitle.id,
                              isEditing: true,
                            ),
                          ),
                        ),
                        child: const Text('打开标题编辑'),
                      ),
                      ElevatedButton(
                        onPressed: () => Navigator.push(
                          ctx,
                          MaterialPageRoute(
                            builder: (_) => GrenadeDetailScreen(
                              grenadeId: gMedia.id,
                              isEditing: true,
                            ),
                          ),
                        ),
                        child: const Text('打开排序编辑'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

        // 1) 修改标题点击保存后立即返回退页，事务期间不抛 ref 异常且落库成功
        await tester.tap(find.text('打开标题编辑'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.byTooltip('保存标题').evaluate().isNotEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 400));
        await tester.enterText(find.byType(TextField).first, '快速退页新标题');
        await tester.tap(find.byTooltip('保存标题'));
        navKey.currentState!.pop();
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          final updated = isar.grenades.getSync(gTitle.id);
          if (updated != null && updated.title == '快速退页新标题') break;
        }
        expect(tester.takeException(), isNull);
        final savedTitleGrenade = isar.grenades.getSync(gTitle.id)!;
        expect(savedTitleGrenade.title, '快速退页新标题');
        expect(savedTitleGrenade.hasLocalEdits, isTrue);
        await tester.pumpAndSettle();

        // 2) 点击交换媒体排序下移后立即退页，事务不抛 ref 异常且顺序与 hasLocalEdits 落库
        await tester.tap(find.text('打开排序编辑'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.byTooltip('下移').evaluate().isNotEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.byTooltip('下移').first);
        navKey.currentState!.pop();
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          final gNow = isar.grenades.getSync(gMedia.id);
          if (gNow != null && gNow.hasLocalEdits) break;
        }
        expect(tester.takeException(), isNull);
        expect(isar.stepMedias.getSync(m1.id)!.sortOrder, 1);
        expect(isar.stepMedias.getSync(m2.id)!.sortOrder, 0);
        expect(isar.grenades.getSync(gMedia.id)!.hasLocalEdits, isTrue);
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
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });
  });

  group('第十三轮 GrenadeDetailScreen 删库挂起态安全回归', () {
    testWidgets('异步删除挂起期间禁用删除按钮、拦截返回弹窗，顶层覆盖弹窗时删毕仍精确移除详情页自身路由',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_detail_del_gate_');
        realIsar = await _openTestIsar(
          tempDir,
          'detail_del_gate_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: '待删详情道具',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          grenadeId = await realIsar.grenades.put(grenade);
          grenade.layer.value = layer;
          await grenade.layer.save();
        });
      });

      final deleteGate = Completer<void>();
      final deleteEntered = Completer<void>();
      var gateEnabled = false;
      final proxyIsar = _DetailGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!gateEnabled) return;
          if (!deleteEntered.isCompleted) deleteEntered.complete();
          await deleteGate.future;
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Center(
                    child: ElevatedButton(
                      onPressed: () {
                        Navigator.of(ctx).push(
                          MaterialPageRoute<void>(
                            builder: (_) => GrenadeDetailScreen(
                              grenadeId: grenadeId,
                              isEditing: true,
                            ),
                          ),
                        );
                      },
                      child: const Text('打开待删详情'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('打开待删详情'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.byIcon(Icons.delete_outline).evaluate().isNotEmpty) break;
        }
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);

        // 先改动标题使 _hasTitleChanges 为真，以验证删除挂起期间不会弹出未保存提示
        await tester.enterText(find.byType(TextField), '修改后待删标题');
        await tester.pump();

        gateEnabled = true;
        await tester.tap(find.byIcon(Icons.delete_outline));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('删除'));
        await tester.pump();

        for (var i = 0; i < 40 && !deleteEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(deleteEntered.isCompleted, isTrue);

        final delBtn = tester.widget<IconButton>(
          find.ancestor(
            of: find.byIcon(Icons.delete_outline),
            matching: find.byType(IconButton),
          ),
        );
        expect(delBtn.onPressed, isNull);

        // 删除挂起期间触发系统返回，必须被拦截而不弹出未保存标题询问框
        await tester.binding.handlePopRoute();
        await tester.pump();
        expect(find.textContaining('未保存'), findsNothing);
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);

        // 再在详情页上方推入独立弹窗覆盖，验证删毕精确 removeRoute 移除详情页自身
        final detailCtx = tester.element(find.byType(GrenadeDetailScreen));
        unawaited(
          showDialog<void>(
            context: detailCtx,
            builder: (dialogCtx) => AlertDialog(
              title: const Text('删除期间上层弹窗'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogCtx),
                  child: const Text('关闭上层弹窗'),
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('删除期间上层弹窗'), findsOneWidget);

        deleteGate.complete();
        for (var i = 0; i < 50; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        expect(find.text('删除期间上层弹窗'), findsOneWidget);

        await tester.tap(find.text('关闭上层弹窗'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('打开待删详情'), findsOneWidget);
        expect(realIsar.grenades.getSync(grenadeId), isNull);
        expect(tester.takeException(), isNull);
      } finally {
        if (!deleteGate.isCompleted) deleteGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: true);
          }
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });

    testWidgets('GrenadeDetailScreen 进入删库状态后用 IgnorePointer 屏蔽主体交互并禁用写入与添加步骤入口',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_detail_lock_ui_');
        realIsar = await _openTestIsar(
          tempDir,
          'detail_lock_ui_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: '删库屏蔽交互道具',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          grenadeId = await realIsar.grenades.put(grenade);
          grenade.layer.value = layer;
          await grenade.layer.save();
        });
      });

      final deleteGate = Completer<void>();
      final deleteEntered = Completer<void>();
      var gateEnabled = false;
      var writeTxnCallsDuringDelete = 0;
      final proxyIsar = _DetailGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!gateEnabled) return;
          writeTxnCallsDuringDelete++;
          if (!deleteEntered.isCompleted) {
            deleteEntered.complete();
          }
          await deleteGate.future;
        },
      );

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => ElevatedButton(
                    onPressed: () {
                      Navigator.of(ctx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => GrenadeDetailScreen(
                            grenadeId: grenadeId,
                            isEditing: true,
                          ),
                        ),
                      );
                    },
                    child: const Text('打开锁屏详情'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开锁屏详情'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.byIcon(Icons.delete_outline).evaluate().isNotEmpty) break;
        }

        // 点击删除进入 _isDeleting = true：即使仍在确认弹窗等待期间，页面主体已被 IgnorePointer 屏蔽
        gateEnabled = true;
        await tester.tap(find.byIcon(Icons.delete_outline));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('确认删除'), findsOneWidget);

        final scaffoldAncestor = find.ancestor(
          of: find.byType(Scaffold),
          matching: find.byType(IgnorePointer),
        );
        expect(
          scaffoldAncestor.evaluate().any((e) {
            final widget = e.widget as IgnorePointer;
            return widget.ignoring;
          }),
          isTrue,
        );

        final titleField = tester.widget<TextField>(find.byType(TextField));
        expect(titleField.enabled, isFalse);

        final favBtn = tester.widget<IconButton>(
          find.ancestor(
            of: find.byIcon(Icons.star_border),
            matching: find.byType(IconButton),
          ),
        );
        expect(favBtn.onPressed, isNull);

        final addStepFab = tester.widget<FloatingActionButton>(
          find.byType(FloatingActionButton),
        );
        expect(addStepFab.onPressed, isNull);

        // 确认删除后进入异步删库挂起态，交互屏蔽保持有效且无多余写库
        await tester.tap(find.text('删除'));
        await tester.pump();
        for (var i = 0; i < 40 && !deleteEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(deleteEntered.isCompleted, isTrue);
        expect(writeTxnCallsDuringDelete, 1);

        deleteGate.complete();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (realIsar.grenades.getSync(grenadeId) == null) break;
        }
        expect(realIsar.grenades.getSync(grenadeId), isNull);
        expect(tester.takeException(), isNull);
      } finally {
        if (!deleteGate.isCompleted) deleteGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: true);
          }
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });
  });
}

class _DetailGateWriteTxnIsar implements Isar {
  final Isar _real;
  final Future<void> Function() onWriteTxn;

  _DetailGateWriteTxnIsar(this._real, {required this.onWriteTxn});

  @override
  IsarCollection<T> collection<T>() => _real.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) async {
    await onWriteTxn();
    return _real.writeTxn(callback, silent: silent);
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
