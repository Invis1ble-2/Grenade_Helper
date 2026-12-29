import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:chewie/chewie.dart';
// ignore: implementation_imports
import 'package:chewie/src/notifiers/index.dart';
// ignore: implementation_imports
import 'package:chewie/src/player_with_controls.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/bootstrap/app_globals.dart' as app_globals;
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/area_draw_screen.dart';
import 'package:grenade_helper/screens/grenade_detail/detail_badges_and_menus.dart';
import 'package:grenade_helper/screens/grenade_detail/detail_dialogs.dart';
import 'package:grenade_helper/screens/grenade_detail/detail_media_helpers.dart';
import 'package:grenade_helper/screens/grenade_detail/detail_step_widgets.dart';
import 'package:grenade_helper/screens/grenade_detail_screen.dart';
import 'package:grenade_helper/screens/grenade_preview_screen.dart';
import 'package:grenade_helper/screens/grenade_select_delete_screen.dart';
import 'package:grenade_helper/screens/impact_picker/impact_picker_painters.dart';
import 'package:grenade_helper/screens/impact_picker/impact_picker_widgets.dart';
import 'package:grenade_helper/screens/impact_point_picker_screen.dart';
import 'package:grenade_helper/screens/import_history_detail_screen.dart';
import 'package:grenade_helper/services/data_service.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/media_handle_service.dart';
import 'package:grenade_helper/services/overlay_ipc_server.dart';
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:grenade_helper/theme/app_design_system.dart';
import 'package:grenade_helper/widgets/color_picker_widget.dart';
import 'package:grenade_helper/widgets/instant_hide_desktop_video_controls.dart';
import 'package:grenade_helper/widgets/joystick_widget.dart';
import 'package:grenade_helper/widgets/video_controls/desktop_video_bottom_bar.dart';
import 'package:grenade_helper/widgets/video_controls/desktop_video_overlays.dart';
// ignore: depend_on_referenced_packages
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:photo_view/photo_view.dart';
import 'package:pro_image_editor/pro_image_editor.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/link.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:video_player/video_player.dart';
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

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

      // 1) throwMode && !hasThrowPoint：也应展示「清除爆点」并触发回调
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
      expect(find.text('清除爆点'), findsOneWidget);
      await tester.tap(find.text('清除爆点'));
      await tester.pump();
      expect(clearTapCount, 1);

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
      expect(clearTapCount, 2);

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
      expect(clearTapCount, 3);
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

        // 等待首次重排后的 _loadData 异步刷新完成并释放 _busyStepIds
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }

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

  group('第十五轮 详情页并发删库清理、空步骤校验与无投掷点爆点拾取拦截回归', () {
    testWidgets(
        '_AddStepBottomSheet 空提交展示内联错误提示，_saveStep 与 _editStep 并发删库时中止写库不留孤儿',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      late int stepId;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_detail_conc_step_');
        realIsar = await _openTestIsar(
          tempDir,
          'detail_conc_step_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: '并发步骤测试雷',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.35,
          yRatio: 0.45,
        );
        final step = GrenadeStep(
          title: '已有步骤',
          description: '已有说明',
          stepIndex: 0,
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
          realIsar.grenadeSteps.putSync(step);
          step.grenade.value = grenade;
          step.grenade.saveSync();
          grenade.steps.add(step);
          grenade.steps.saveSync();
        });
        grenadeId = grenade.id;
        stepId = step.id;
      });

      var gateEnabled = false;
      var gateEntered = Completer<void>();
      var gateRelease = Completer<void>();
      final gateIsar = _DetailGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!gateEnabled) return;
          if (!gateEntered.isCompleted) gateEntered.complete();
          await gateRelease.future;
        },
      );

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(grenadeId: grenadeId, isEditing: true),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.byIcon(Icons.delete_outline).evaluate().isNotEmpty) break;
        }
        expect(find.byIcon(Icons.delete_outline), findsOneWidget);

        // 1) _AddStepBottomSheet 空提交在内联输入框展示 errorText，输入后自动清除
        await tester.tap(find.byType(FloatingActionButton));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.ensureVisible(find.text('保存 (仅文字)'));
        await tester.pump();
        await tester.tap(find.text('保存 (仅文字)'));
        await tester.pump();
        expect(find.text('请至少输入标题或说明'), findsOneWidget);

        await tester.enterText(
          find.widgetWithText(TextField, '步骤标题 (可选)'),
          '并发新增步骤',
        );
        await tester.pump();
        expect(find.text('请至少输入标题或说明'), findsNothing);

        // 2) _saveStep 在目标道具已被并发删除后写库，必须中止而不创建孤儿步骤
        gateEnabled = true;
        await tester.tap(find.text('保存 (仅文字)'));
        await tester.pump();
        for (var i = 0; i < 40 && !gateEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(gateEntered.isCompleted, isTrue);

        // 先测 _editStep 并发删步骤：先把门放行前改为先删除 stepId，保留 grenade 测 _editStep
        realIsar.writeTxnSync(() {
          realIsar.grenadeSteps.deleteSync(stepId);
        });
        // 此处先测完 _saveStep 的并发删道具：删掉 grenadeId 再放行 writeTxn
        realIsar.writeTxnSync(() {
          realIsar.grenades.deleteSync(grenadeId);
        });
        gateRelease.complete();
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(realIsar.grenadeSteps.countSync(), 0);
        expect(tester.takeException(), isNull);
      } finally {
        if (!gateRelease.isCompleted) gateRelease.complete();
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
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

    testWidgets('_editStep 与 _appendMediaToStep 在步骤并发删除后中止写库，并清理临时视频文件',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      final prevDesktop = SettingsService.debugIsDesktopOverride;
      SettingsService.debugIsDesktopOverride = true;
      addTearDown(() => SettingsService.debugIsDesktopOverride = prevDesktop);

      late Directory tempDir;
      late Directory extDir;
      late Isar realIsar;
      late int grenadeId;
      late int editStepId;
      late int mediaStepId;
      late File srcVideoFile;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_detail_media_del_');
        extDir = await Directory.systemTemp.createTemp('gh_detail_src_vid_');
        srcVideoFile = File(p.join(extDir.path, 'clip_src.mp4'))
          ..writeAsBytesSync([0, 1, 2, 3, 4, 5]);
        realIsar = await _openTestIsar(
          tempDir,
          'detail_media_del_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: '步骤并发删除雷',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.35,
          yRatio: 0.45,
        );
        final editStep = GrenadeStep(
          title: '待编辑步骤',
          description: '原始描述',
          stepIndex: 0,
        );
        final mediaStep = GrenadeStep(
          title: '待加视频步骤',
          description: '媒体描述',
          stepIndex: 1,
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
          realIsar.grenadeSteps.putAllSync([editStep, mediaStep]);
          for (final s in [editStep, mediaStep]) {
            s.grenade.value = grenade;
            s.grenade.saveSync();
            grenade.steps.add(s);
          }
          grenade.steps.saveSync();
        });
        grenadeId = grenade.id;
        editStepId = editStep.id;
        mediaStepId = mediaStep.id;
      });

      const pasteChannel = MethodChannel('pasteboard');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pasteChannel, (call) async {
        if (call.method == 'files') return <String>[srcVideoFile.path];
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pasteChannel, null);
      });

      var gateEnabled = false;
      var gateEntered = Completer<void>();
      var gateRelease = Completer<void>();
      final gateIsar = _DetailGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!gateEnabled) return;
          if (!gateEntered.isCompleted) gateEntered.complete();
          await gateRelease.future;
        },
      );

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(grenadeId: grenadeId, isEditing: true),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.byTooltip('编辑步骤').evaluate().isNotEmpty) break;
        }

        // 1) _editStep 期间目标步骤被并发删除：中止写库且不抛异常
        gateEnabled = true;
        await tester.tap(find.byTooltip('编辑步骤').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.enterText(
          find.widgetWithText(TextField, '步骤标题'),
          '并发修改后',
        );
        await tester.ensureVisible(find.text('保存修改'));
        await tester.pump();
        await tester.tap(find.text('保存修改'));
        await tester.pump();
        for (var i = 0; i < 40 && !gateEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(gateEntered.isCompleted, isTrue);
        realIsar.writeTxnSync(() {
          realIsar.grenadeSteps.deleteSync(editStepId);
        });
        gateRelease.complete();
        for (var i = 0; i < 15; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(realIsar.grenadeSteps.getSync(editStepId), isNull);
        expect(find.text('步骤已更新'), findsNothing);

        // 2) _appendMediaToStep 复制临时视频后，写库门拦截期间步骤被删除，放行后临时视频被自动清理
        gateEntered = Completer<void>();
        gateRelease = Completer<void>();
        await tester.tap(find.byTooltip('追加视频').last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.ensureVisible(find.text('从剪切板粘贴'));
        await tester.pump();
        await tester.tap(find.text('从剪切板粘贴'));
        await tester.pump();
        for (var i = 0; i < 50 && !gateEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(gateEntered.isCompleted, isTrue);

        List<File> copiedVideos() => tempDir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.toLowerCase().endsWith('.mp4'))
            .toList();
        expect(copiedVideos().length, 1);

        realIsar.writeTxnSync(() {
          realIsar.grenadeSteps.deleteSync(mediaStepId);
        });
        gateRelease.complete();
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (copiedVideos().isEmpty) break;
        }
        expect(realIsar.stepMedias.countSync(), 0);
        expect(copiedVideos(), isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        if (!gateRelease.isCompleted) gateRelease.complete();
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
          if (await extDir.exists()) {
            await extDir.delete(recursive: true);
          }
        });
      }
    });

    testWidgets('editDetailStepImage 在并发删库时中止提交、回滚 localPath 并删除临时图片文件',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      // 合法 1x1 PNG 供 ProImageEditor 解码打开编辑器
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      late Directory tempDir;
      late Isar realIsar;
      late Grenade grenade;
      late StepMedia media;
      late String origPath;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_edit_img_conc_');
        realIsar = await _openTestIsar(
          tempDir,
          'edit_img_conc_${DateTime.now().microsecondsSinceEpoch}',
        );
        origPath = p.join(tempDir.path, 'orig_step.png');
        await File(origPath).writeAsBytes(pngBytes);
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '编图并发删除雷',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        final step = GrenadeStep(title: '步骤', description: '', stepIndex: 0);
        media = StepMedia(localPath: origPath, type: MediaType.image);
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
          realIsar.grenadeSteps.putSync(step);
          step.grenade.value = grenade;
          step.grenade.saveSync();
          grenade.steps.add(step);
          grenade.steps.saveSync();
          realIsar.stepMedias.putSync(media);
          media.step.value = step;
          media.step.saveSync();
          step.medias.add(media);
          step.medias.saveSync();
        });
      });

      var gateEntered = Completer<void>();
      var gateRelease = Completer<void>();
      final gateIsar = _DetailGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!gateEntered.isCompleted) gateEntered.complete();
          await gateRelease.future;
        },
      );

      var committedCalls = 0;
      Future<bool>? editFuture;
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    editFuture = editDetailStepImage(
                      ctx,
                      isar: gateIsar,
                      grenade: grenade,
                      media: media,
                      onCommitted: () async => committedCalls++,
                    );
                  },
                  child: const Text('打开图片编辑'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开图片编辑'));
        await tester.pump();
        for (var i = 0; i < 50; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.byIcon(Icons.done).evaluate().isNotEmpty) break;
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.byIcon(Icons.done), findsOneWidget);

        await tester.tap(find.byIcon(Icons.done));
        await tester.pump();
        for (var i = 0; i < 60 && !gateEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(gateEntered.isCompleted, isTrue);

        List<File> tempJpgs() => tempDir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.toLowerCase().endsWith('.jpg'))
            .toList();
        expect(tempJpgs().length, 1);

        realIsar.writeTxnSync(() {
          realIsar.stepMedias.deleteSync(media.id);
        });
        gateRelease.complete();

        var editDone = false;
        bool? result;
        editFuture!.then((value) {
          result = value;
          editDone = true;
        });
        for (var i = 0; i < 60 && !editDone; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(editDone, isTrue);
        expect(result, isFalse);
        expect(committedCalls, 0);
        expect(media.localPath, origPath);
        expect(File(origPath).existsSync(), isTrue);
        expect(tempJpgs(), isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        if (!gateRelease.isCompleted) gateRelease.complete();
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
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

    testWidgets('ImpactPointPickerScreen 普通模式下拾取与投掷点重合坐标时拦截并提示，不选中目标位置',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      late MapLayer layer;
      late Grenade grenade;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_picker_overlap_');
        realIsar = await _openTestIsar(
          tempDir,
          'picker_overlap_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '重合拦截测试烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.4,
          yRatio: 0.5,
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

      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      Offset? pickedResult;
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () async {
                      pickedResult = await Navigator.push<Offset>(
                        ctx,
                        MaterialPageRoute(
                          builder: (_) => ImpactPointPickerScreen(
                            grenadeId: grenade.id,
                            throwX: 0.4,
                            throwY: 0.5,
                            layerId: layer.id,
                          ),
                        ),
                      );
                    },
                    child: const Text('打开拾取'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开拾取'));
        await tester.pump();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (find.byType(PhotoView).evaluate().isNotEmpty &&
              find.text('确认').evaluate().isNotEmpty) {
            break;
          }
        }
        await tester.pump(const Duration(milliseconds: 400));

        final box = tester.renderObject<RenderBox>(
          find.descendant(
            of: find.byType(PhotoView),
            matching:
                find.byWidgetPredicate((w) => w is Stack && w.key is GlobalKey),
          ),
        );
        final bounds = computePickerImageBounds(
          box.size.width,
          box.size.height,
        );

        // 1) 点击与投掷点 (0.4, 0.5) 重合位置，拦截并提示错误
        await tester.tapAt(
          box.localToGlobal(
            Offset(
              bounds.offsetX + 0.4 * bounds.width,
              bounds.offsetY + 0.5 * bounds.height,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('爆点不能与投掷点重合，请选择其他位置'), findsOneWidget);

        // 收起首个提示后点击确认，仍未选中有效位置
        ScaffoldMessenger.of(
          tester.element(find.byType(ImpactPointPickerScreen)),
        ).hideCurrentSnackBar();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('确认'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('请先点击地图选择爆点位置'), findsOneWidget);
        expect(pickedResult, isNull);

        // 2) 点击非重合位置 (0.7, 0.5) 后可确认返回
        await tester.tapAt(
          box.localToGlobal(
            Offset(
              bounds.offsetX + 0.7 * bounds.width,
              bounds.offsetY + 0.5 * bounds.height,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('确认'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(pickedResult, isNotNull);
        expect(pickedResult!.dx, closeTo(0.7, 0.02));
        expect(pickedResult!.dy, closeTo(0.5, 0.02));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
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
  });

  group('UI-09 详情页收藏操作与点位区域跳转并发防重入回归', () {
    testWidgets('GrenadeDetailScreen 连点星标收藏、修改爆点位置与绘制爆点范围均只弹出单个弹窗/推入单层路由',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_ui09_detail_');
        realIsar = await _openTestIsar(
          tempDir,
          'ui09_detail_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: 'UI09并发守卫测试烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.35,
          yRatio: 0.45,
        )
          ..impactXRatio = 0.65
          ..impactYRatio = 0.55;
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
        grenadeId = grenade.id;
      });

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(grenadeId: grenadeId, isEditing: true),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byIcon(Icons.star_border).evaluate().isNotEmpty) break;
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // 1) 连点星标按钮，仅弹出 1 个“选择收藏夹”弹窗，关闭后可再次打开
        await tester.tap(find.byIcon(Icons.star_border));
        await tester.tap(find.byIcon(Icons.star_border), warnIfMissed: false);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(AlertDialog).evaluate().isNotEmpty) break;
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('选择收藏夹'), findsOneWidget);

        await tester.tap(find.text('取消'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(AlertDialog), findsNothing);

        await tester.tap(find.byIcon(Icons.star_border));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(AlertDialog).evaluate().isNotEmpty) break;
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(AlertDialog), findsNothing);

        Future<void> pumpRouteTransition() async {
          await tester.pump();
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 80));
          }
        }

        // 2) 连点“修改爆点”，仅推入 1 层 ImpactPointPickerScreen，返回一次即回详情页
        await tester.tap(find.text('修改爆点'));
        await tester.tap(find.text('修改爆点'), warnIfMissed: false);
        final pickerCloseFinder = find.descendant(
          of: find.byType(AppBar),
          matching: find.byIcon(Icons.close),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (pickerCloseFinder.evaluate().isNotEmpty) break;
        }
        await pumpRouteTransition();
        expect(find.byType(ImpactPointPickerScreen), findsOneWidget);

        await tester.tap(pickerCloseFinder);
        await pumpRouteTransition();
        expect(find.byType(ImpactPointPickerScreen), findsNothing);
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);

        // 3) 连点“绘制爆点范围”，仅推入 1 层 AreaDrawScreen，返回一次即回详情页，且之后仍可重开
        await tester.tap(find.text('绘制爆点范围'));
        await tester.tap(find.text('绘制爆点范围'), warnIfMissed: false);
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byIcon(Icons.undo).evaluate().isNotEmpty) break;
        }
        await pumpRouteTransition();
        expect(find.byType(AreaDrawScreen), findsOneWidget);

        await tester.tap(find.byType(BackButton));
        await pumpRouteTransition();
        expect(find.byType(AreaDrawScreen), findsNothing);
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);

        await tester.tap(find.text('绘制爆点范围'));
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byIcon(Icons.undo).evaluate().isNotEmpty) break;
        }
        await pumpRouteTransition();
        expect(find.byType(AreaDrawScreen), findsOneWidget);
        await tester.tap(find.byType(BackButton));
        await pumpRouteTransition();
        expect(find.byType(AreaDrawScreen), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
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

  group('UI-R2-03 教学步骤媒体列表项 Key 复用与视频组件 State 保活回归', () {
    testWidgets(
        'GrenadeDetailScreen 步内视频上移/下移及删除前置图片后复用 VideoPlayerWidgetState 不重开',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      late int imageMediaId;
      late int videoMediaId;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_ui_r2_03_');
        realIsar = await _openTestIsar(
          tempDir,
          'ui_r2_03_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: 'UI-R2-03媒体保活测试烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.35,
          yRatio: 0.45,
        );
        final step = GrenadeStep(
          title: '站位与投掷',
          description: '先看图片再看视频',
          stepIndex: 0,
        );
        final imageFile = File(p.join(tempDir.path, 'front_image.png'));
        await imageFile.writeAsBytes(const <int>[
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
        ]);
        final videoFile = File(p.join(tempDir.path, 'rear_video.mp4'));
        await videoFile.writeAsBytes(const <int>[4, 5, 6, 7]);
        final imgMedia = StepMedia(
          localPath: imageFile.path,
          type: MediaType.image,
          sortOrder: 0,
        );
        final vidMedia = StepMedia(
          localPath: videoFile.path,
          type: MediaType.video,
          sortOrder: 1,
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
          realIsar.grenadeSteps.putSync(step);
          step.grenade.value = grenade;
          step.grenade.saveSync();
          grenade.steps.add(step);
          grenade.steps.saveSync();
          realIsar.stepMedias.putSync(imgMedia);
          realIsar.stepMedias.putSync(vidMedia);
          imgMedia.step.value = step;
          imgMedia.step.saveSync();
          vidMedia.step.value = step;
          vidMedia.step.saveSync();
          step.medias.addAll([imgMedia, vidMedia]);
          step.medias.saveSync();
        });
        grenadeId = grenade.id;
        imageMediaId = imgMedia.id;
        videoMediaId = vidMedia.id;
      });

      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(grenadeId: grenadeId, isEditing: true),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(VideoPlayerWidget).evaluate().isNotEmpty) break;
        }
        await tester.pump();

        expect(find.byType(StepMediaItemRow), findsNWidgets(2));
        expect(find.byType(VideoPlayerWidget), findsOneWidget);
        final initialRows = tester
            .widgetList<StepMediaItemRow>(find.byType(StepMediaItemRow))
            .toList();
        expect(initialRows.map((r) => r.media.id).toList(),
            [imageMediaId, videoMediaId]);
        final videoStateBefore = tester
            .state<VideoPlayerWidgetState>(find.byType(VideoPlayerWidget));
        expect(videoStateBefore.mounted, isTrue);

        // 1) 上移后置视频，使顺序变为 [视频, 图片]，验证 VideoPlayerWidgetState 实例复用
        final videoRowFinder = find.byWidgetPredicate(
          (w) => w is StepMediaItemRow && w.media.id == videoMediaId,
        );
        final moveUpButton = find.descendant(
          of: videoRowFinder,
          matching: find.byIcon(Icons.arrow_upward),
        );
        await tester.ensureVisible(moveUpButton);
        await tester.pump();
        await tester.tap(moveUpButton);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          final rows = tester
              .widgetList<StepMediaItemRow>(find.byType(StepMediaItemRow))
              .toList();
          if (rows.length == 2 && rows.first.media.id == videoMediaId) break;
        }
        await tester.pump();

        final reorderedRows = tester
            .widgetList<StepMediaItemRow>(find.byType(StepMediaItemRow))
            .toList();
        expect(reorderedRows.map((r) => r.media.id).toList(),
            [videoMediaId, imageMediaId]);
        final videoStateAfterMoveUp = tester
            .state<VideoPlayerWidgetState>(find.byType(VideoPlayerWidget));
        expect(identical(videoStateAfterMoveUp, videoStateBefore), isTrue);
        expect(videoStateAfterMoveUp.mounted, isTrue);

        // 2) 下移视频恢复为 [图片, 视频]，再删除前置图片，验证 VideoPlayerWidgetState 仍复用
        final moveDownButton = find.descendant(
          of: videoRowFinder,
          matching: find.byIcon(Icons.arrow_downward),
        );
        await tester.ensureVisible(moveDownButton);
        await tester.pump();
        await tester.tap(moveDownButton);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          final rows = tester
              .widgetList<StepMediaItemRow>(find.byType(StepMediaItemRow))
              .toList();
          if (rows.length == 2 && rows.first.media.id == imageMediaId) break;
        }
        await tester.pump();
        expect(
          identical(
            tester
                .state<VideoPlayerWidgetState>(find.byType(VideoPlayerWidget)),
            videoStateBefore,
          ),
          isTrue,
        );

        final imageRowFinder = find.byWidgetPredicate(
          (w) => w is StepMediaItemRow && w.media.id == imageMediaId,
        );
        final deleteImageButton = find.descendant(
          of: imageRowFinder,
          matching: find.byIcon(Icons.delete),
        );
        await tester.ensureVisible(deleteImageButton);
        await tester.pump();
        await tester.tap(deleteImageButton);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('确认删除'), findsOneWidget);
        await tester.tap(find.text('删除'));
        await tester.pump();
        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(StepMediaItemRow).evaluate().length == 1) break;
        }
        await tester.pump();

        expect(
          realIsar.stepMedias.getSync(imageMediaId),
          isNull,
        );
        expect(find.byType(StepMediaItemRow), findsOneWidget);
        expect(
          tester
              .widget<StepMediaItemRow>(find.byType(StepMediaItemRow))
              .media
              .id,
          videoMediaId,
        );
        final videoStateAfterDeleteFront = tester
            .state<VideoPlayerWidgetState>(find.byType(VideoPlayerWidget));
        expect(identical(videoStateAfterDeleteFront, videoStateBefore), isTrue);
        expect(videoStateAfterDeleteFront.mounted, isTrue);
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
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: true);
          }
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      }
    });

    testWidgets(
        'GrenadeStepCard 对未落库媒体(id<=0)使用 ObjectKey 兜底，重排与删前项仍复用视频 State',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_ui_r2_03_unsaved_');
        realIsar = await _openTestIsar(
          tempDir,
          'ui_r2_03_unsaved_${DateTime.now().microsecondsSinceEpoch}',
        );
      });

      final imgMedia = StepMedia(
        localPath: p.join(Directory.current.path, 'unsaved_img.png'),
        type: MediaType.image,
        sortOrder: 0,
      )..id = 0;
      final vidMedia = StepMedia(
        localPath: p.join(Directory.current.path, 'unsaved_vid.mp4'),
        type: MediaType.video,
        sortOrder: 1,
      )..id = -1;
      final step = GrenadeStep(
        title: '未落库媒体兜底',
        description: '验证 ObjectKey 保活',
        stepIndex: 0,
      );
      realIsar.writeTxnSync(() {
        realIsar.grenadeSteps.putSync(step);
      });
      step.medias.loadSync();
      step.medias.addAll([imgMedia, vidMedia]);

      Widget buildCard() {
        return MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: GrenadeStepCard(
                step: step,
                isEditing: true,
                onEditStep: () {},
                onAddImage: () {},
                onAddVideo: () {},
                onDeleteStep: () {},
                onSwapMediaOrder: (_, __) {},
                onOpenFullscreenImage: (_) {},
                onEditImage: (_) {},
                onDeleteMedia: (_) {},
              ),
            ),
          ),
        );
      }

      try {
        await tester.pumpWidget(buildCard());
        await tester.pump();

        final stateBefore = tester
            .state<VideoPlayerWidgetState>(find.byType(VideoPlayerWidget));
        expect(stateBefore.mounted, isTrue);

        // 调换内存媒体顺序：[img, vid] -> [vid, img]
        imgMedia.sortOrder = 1;
        vidMedia.sortOrder = 0;
        await tester.pumpWidget(buildCard());
        await tester.pump();

        final rowsAfterSwap = tester
            .widgetList<StepMediaItemRow>(find.byType(StepMediaItemRow))
            .toList();
        expect(identical(rowsAfterSwap.first.media, vidMedia), isTrue);
        final stateAfterSwap = tester
            .state<VideoPlayerWidgetState>(find.byType(VideoPlayerWidget));
        expect(identical(stateAfterSwap, stateBefore), isTrue);
        expect(stateAfterSwap.mounted, isTrue);

        // 恢复后删除前置图片：[img, vid] -> [vid]
        imgMedia.sortOrder = 0;
        vidMedia.sortOrder = 1;
        await tester.pumpWidget(buildCard());
        await tester.pump();
        step.medias.remove(imgMedia);
        await tester.pumpWidget(buildCard());
        await tester.pump();

        expect(find.byType(StepMediaItemRow), findsOneWidget);
        final stateAfterRemove = tester
            .state<VideoPlayerWidgetState>(find.byType(VideoPlayerWidget));
        expect(identical(stateAfterRemove, stateBefore), isTrue);
        expect(stateAfterRemove.mounted, isTrue);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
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

  group('R3-CORE-02 步内媒体重排并发删除防复活与步级锁回归', () {
    testWidgets(
        'GrenadeDetailScreen._swapMediaOrder 在并发删库窗口期不复活已删 StepMedia 并刷新界面',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      late int mediaAId;
      late int mediaBId;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r3_core_02_swap_');
        realIsar = await _openTestIsar(
          tempDir,
          'r3_core_02_swap_${DateTime.now().microsecondsSinceEpoch}',
        );
        final pathA = p.join(tempDir.path, 'a.png');
        final pathB = p.join(tempDir.path, 'b.png');
        await File(pathA).writeAsBytes(pngBytes, flush: true);
        await File(pathB).writeAsBytes(pngBytes, flush: true);

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: 'R3-CORE-02重排并发测试烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.35,
          yRatio: 0.45,
        );
        final step =
            GrenadeStep(title: '步骤一', description: '单媒并发删', stepIndex: 0);
        final mediaA =
            StepMedia(localPath: pathA, type: MediaType.image, sortOrder: 0);
        final mediaB =
            StepMedia(localPath: pathB, type: MediaType.image, sortOrder: 1);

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
          realIsar.grenadeSteps.putSync(step);
          step.grenade.value = grenade;
          step.grenade.saveSync();
          grenade.steps.add(step);
          grenade.steps.saveSync();
          realIsar.stepMedias.putAllSync([mediaA, mediaB]);
          mediaA.step.value = step;
          mediaB.step.value = step;
          mediaA.step.saveSync();
          mediaB.step.saveSync();
          step.medias.addAll([mediaA, mediaB]);
          step.medias.saveSync();
        });
        grenadeId = grenade.id;
        mediaAId = mediaA.id;
        mediaBId = mediaB.id;
      });

      var gateEnabled = false;
      final gateEntered = Completer<void>();
      final gateRelease = Completer<void>();
      final gateIsar = _DetailGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!gateEnabled) return;
          if (!gateEntered.isCompleted) gateEntered.complete();
          await gateRelease.future;
        },
      );

      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(grenadeId: grenadeId, isEditing: true),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(StepMediaItemRow).evaluate().length == 2 &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty) {
            break;
          }
        }
        expect(find.byType(StepMediaItemRow), findsNWidgets(2));

        gateEnabled = true;
        final mediaBRow = find.byWidgetPredicate(
          (w) => w is StepMediaItemRow && w.media.id == mediaBId,
        );
        final moveUpB = find.descendant(
          of: mediaBRow,
          matching: find.byIcon(Icons.arrow_upward),
        );
        await tester.ensureVisible(moveUpB);
        await tester.pump();
        await tester.tap(moveUpB);
        await tester.pump();
        for (var i = 0; i < 40 && !gateEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(gateEntered.isCompleted, isTrue);

        realIsar.writeTxnSync(() {
          realIsar.stepMedias.deleteSync(mediaAId);
        });
        gateEnabled = false;
        gateRelease.complete();

        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(StepMediaItemRow).evaluate().length == 1) break;
        }

        expect(realIsar.stepMedias.getSync(mediaAId), isNull);
        expect(realIsar.stepMedias.getSync(mediaBId)?.sortOrder, 1);
        expect(find.byType(StepMediaItemRow), findsOneWidget);
        expect(
          find.byWidgetPredicate(
            (w) => w is StepMediaItemRow && w.media.id == mediaAId,
          ),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      } finally {
        if (!gateRelease.isCompleted) gateRelease.complete();
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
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

    testWidgets('GrenadeDetailScreen._swapMediaOrder 在步骤被并发删除时中止写库不复活步骤与媒体',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      late int stepId;
      late int mediaAId;
      late int mediaBId;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r3_core_02_step_');
        realIsar = await _openTestIsar(
          tempDir,
          'r3_core_02_step_${DateTime.now().microsecondsSinceEpoch}',
        );
        final pathA = p.join(tempDir.path, 'sa.png');
        final pathB = p.join(tempDir.path, 'sb.png');
        await File(pathA).writeAsBytes(pngBytes, flush: true);
        await File(pathB).writeAsBytes(pngBytes, flush: true);

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: 'R3-CORE-02整步并发测试烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.35,
          yRatio: 0.45,
        );
        final step =
            GrenadeStep(title: '待删步骤', description: '整步并发删', stepIndex: 0);
        final mediaA =
            StepMedia(localPath: pathA, type: MediaType.image, sortOrder: 0);
        final mediaB =
            StepMedia(localPath: pathB, type: MediaType.image, sortOrder: 1);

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
          realIsar.grenadeSteps.putSync(step);
          step.grenade.value = grenade;
          step.grenade.saveSync();
          grenade.steps.add(step);
          grenade.steps.saveSync();
          realIsar.stepMedias.putAllSync([mediaA, mediaB]);
          mediaA.step.value = step;
          mediaB.step.value = step;
          mediaA.step.saveSync();
          mediaB.step.saveSync();
          step.medias.addAll([mediaA, mediaB]);
          step.medias.saveSync();
        });
        grenadeId = grenade.id;
        stepId = step.id;
        mediaAId = mediaA.id;
        mediaBId = mediaB.id;
      });

      var gateEnabled = false;
      final gateEntered = Completer<void>();
      final gateRelease = Completer<void>();
      final gateIsar = _DetailGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!gateEnabled) return;
          if (!gateEntered.isCompleted) gateEntered.complete();
          await gateRelease.future;
        },
      );

      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(grenadeId: grenadeId, isEditing: true),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(StepMediaItemRow).evaluate().length == 2 &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty) {
            break;
          }
        }
        expect(find.byType(StepMediaItemRow), findsNWidgets(2));

        gateEnabled = true;
        final mediaBRow = find.byWidgetPredicate(
          (w) => w is StepMediaItemRow && w.media.id == mediaBId,
        );
        final moveUpB = find.descendant(
          of: mediaBRow,
          matching: find.byIcon(Icons.arrow_upward),
        );
        await tester.ensureVisible(moveUpB);
        await tester.pump();
        await tester.tap(moveUpB);
        await tester.pump();
        for (var i = 0; i < 40 && !gateEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(gateEntered.isCompleted, isTrue);

        realIsar.writeTxnSync(() {
          realIsar.stepMedias.deleteAllSync([mediaAId, mediaBId]);
          realIsar.grenadeSteps.deleteSync(stepId);
        });
        gateEnabled = false;
        gateRelease.complete();

        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(StepMediaItemRow).evaluate().isEmpty) break;
        }

        expect(realIsar.grenadeSteps.getSync(stepId), isNull);
        expect(realIsar.stepMedias.getSync(mediaAId), isNull);
        expect(realIsar.stepMedias.getSync(mediaBId), isNull);
        expect(find.byType(StepMediaItemRow), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        if (!gateRelease.isCompleted) gateRelease.complete();
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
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

    testWidgets('GrenadeDetailScreen 删媒体异步清理期间拦截同步骤重排/并发删除，且弹窗确认期间卸载页面不再删库',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      final prevReleaser = MediaHandleService.externalReleaser;
      addTearDown(() {
        MediaHandleService.externalReleaser = prevReleaser;
      });

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      late int mediaAId;
      late int mediaBId;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r3_core_02_lock_');
        realIsar = await _openTestIsar(
          tempDir,
          'r3_core_02_lock_${DateTime.now().microsecondsSinceEpoch}',
        );
        final pathA = p.join(tempDir.path, 'lock_a.png');
        final pathB = p.join(tempDir.path, 'lock_b.png');
        await File(pathA).writeAsBytes(pngBytes, flush: true);
        await File(pathB).writeAsBytes(pngBytes, flush: true);

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: 'R3-CORE-02步级锁测试烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.35,
          yRatio: 0.45,
        );
        final step =
            GrenadeStep(title: '锁定步骤', description: '步级锁验证', stepIndex: 0);
        final mediaA =
            StepMedia(localPath: pathA, type: MediaType.image, sortOrder: 0);
        final mediaB =
            StepMedia(localPath: pathB, type: MediaType.image, sortOrder: 1);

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
          realIsar.grenadeSteps.putSync(step);
          step.grenade.value = grenade;
          step.grenade.saveSync();
          grenade.steps.add(step);
          grenade.steps.saveSync();
          realIsar.stepMedias.putAllSync([mediaA, mediaB]);
          mediaA.step.value = step;
          mediaB.step.value = step;
          mediaA.step.saveSync();
          mediaB.step.saveSync();
          step.medias.addAll([mediaA, mediaB]);
          step.medias.saveSync();
        });
        grenadeId = grenade.id;
        mediaAId = mediaA.id;
        mediaBId = mediaB.id;
      });

      final releaseEntered = Completer<void>();
      final releaseGate = Completer<void>();
      MediaHandleService.externalReleaser = (_) async {
        if (!releaseEntered.isCompleted) {
          releaseEntered.complete();
          await releaseGate.future;
        }
      };

      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      Route<void>? pushedRoute;
      NavigatorState? rootNavigator;

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Builder(
                builder: (ctx) {
                  rootNavigator = Navigator.of(ctx);
                  return Scaffold(
                    body: ElevatedButton(
                      onPressed: () {
                        pushedRoute = MaterialPageRoute<void>(
                          builder: (_) => GrenadeDetailScreen(
                            grenadeId: grenadeId,
                            isEditing: true,
                          ),
                        );
                        Navigator.of(ctx).push(pushedRoute!);
                      },
                      child: const Text('打开详情页'),
                    ),
                  );
                },
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开详情页'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(StepMediaItemRow).evaluate().length == 2 &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty) {
            break;
          }
        }
        await tester.pump(const Duration(milliseconds: 300));

        // 1) 删除 mediaA 并在异步文件清理窗口期卡住
        final mediaARow = find.byWidgetPredicate(
          (w) => w is StepMediaItemRow && w.media.id == mediaAId,
        );
        final delMediaABtn = find.descendant(
          of: mediaARow,
          matching: find.byIcon(Icons.delete),
        );
        await tester.ensureVisible(delMediaABtn);
        await tester.pump();
        await tester.tap(delMediaABtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('确认删除'), findsOneWidget);
        await tester.tap(find.text('删除'));
        await tester.pump();

        for (var i = 0; i < 40 && !releaseEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(releaseEntered.isCompleted, isTrue);

        // 清理窗口期内尝试重排 mediaB 与删除步骤，应均被 _busyStepIds 拦截
        final mediaBRow = find.byWidgetPredicate(
          (w) => w is StepMediaItemRow && w.media.id == mediaBId,
        );
        final moveUpB = find.descendant(
          of: mediaBRow,
          matching: find.byIcon(Icons.arrow_upward),
        );
        await tester.ensureVisible(moveUpB);
        await tester.pump();
        await tester.tap(moveUpB);
        await tester.pump();
        await tester.ensureVisible(find.byTooltip('删除步骤'));
        await tester.pump();
        await tester.tap(find.byTooltip('删除步骤'));
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.byType(AlertDialog), findsNothing);
        expect(realIsar.stepMedias.getSync(mediaAId), isNull);
        expect(realIsar.stepMedias.getSync(mediaBId)?.sortOrder, 1);

        // 放行异步清理，等待刷新完成，锁随之释放
        releaseGate.complete();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(StepMediaItemRow).evaluate().length == 1) break;
        }
        expect(find.byType(StepMediaItemRow), findsOneWidget);
        expect(realIsar.stepMedias.getSync(mediaAId), isNull);

        // 2) 弹出删除 mediaB 确认框后卸载详情路由再点删除，!mounted 检查应阻断删库
        final delMediaBBtn = find.descendant(
          of: mediaBRow,
          matching: find.byIcon(Icons.delete),
        );
        await tester.ensureVisible(delMediaBBtn);
        await tester.pump();
        await tester.tap(delMediaBBtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('确认删除'), findsOneWidget);

        rootNavigator!.removeRoute(pushedRoute!);
        await tester.pump();
        await tester.tap(find.text('删除'));
        await tester.pump(const Duration(milliseconds: 300));
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }

        expect(realIsar.stepMedias.getSync(mediaBId), isNotNull);
        expect(tester.takeException(), isNull);
      } finally {
        if (!releaseGate.isCompleted) releaseGate.complete();
        MediaHandleService.externalReleaser = prevReleaser;
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        PaintingBinding.instance.imageCache.clear();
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

  group('R4-UI-03~05 步级并发锁与长文本溢出回归测试', () {
    testWidgets('R4-UI-03 _swapMediaOrder 写库与刷新期间占用 _busyStepIds 并在完成后释放',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      late int mediaAId;
      late int mediaBId;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r4_ui03_swap_');
        realIsar = await _openTestIsar(
          tempDir,
          'r4_ui03_swap_${DateTime.now().microsecondsSinceEpoch}',
        );
        final pathA = p.join(tempDir.path, 'swap_a.png');
        final pathB = p.join(tempDir.path, 'swap_b.png');
        await File(pathA).writeAsBytes(pngBytes, flush: true);
        await File(pathB).writeAsBytes(pngBytes, flush: true);

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: 'R4-UI-03重排锁测试烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.35,
          yRatio: 0.45,
        );
        final step =
            GrenadeStep(title: '步骤一', description: '重排锁', stepIndex: 0);
        final mediaA =
            StepMedia(localPath: pathA, type: MediaType.image, sortOrder: 0);
        final mediaB =
            StepMedia(localPath: pathB, type: MediaType.image, sortOrder: 1);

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
          realIsar.grenadeSteps.putSync(step);
          step.grenade.value = grenade;
          step.grenade.saveSync();
          grenade.steps.add(step);
          grenade.steps.saveSync();
          realIsar.stepMedias.putAllSync([mediaA, mediaB]);
          mediaA.step.value = step;
          mediaB.step.value = step;
          mediaA.step.saveSync();
          mediaB.step.saveSync();
          step.medias.addAll([mediaA, mediaB]);
          step.medias.saveSync();
        });
        grenadeId = grenade.id;
        mediaAId = mediaA.id;
        mediaBId = mediaB.id;
      });

      var gateEnabled = false;
      var writeTxnCalls = 0;
      final gateEntered = Completer<void>();
      final gateRelease = Completer<void>();
      final gateIsar = _DetailGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!gateEnabled) return;
          writeTxnCalls++;
          if (!gateEntered.isCompleted) gateEntered.complete();
          await gateRelease.future;
        },
      );

      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(grenadeId: grenadeId, isEditing: true),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(StepMediaItemRow).evaluate().length == 2 &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty) {
            break;
          }
        }
        expect(find.byType(StepMediaItemRow), findsNWidgets(2));

        gateEnabled = true;
        final mediaBRow = find.byWidgetPredicate(
          (w) => w is StepMediaItemRow && w.media.id == mediaBId,
        );
        final moveUpB = find.descendant(
          of: mediaBRow,
          matching: find.byIcon(Icons.arrow_upward),
        );
        await tester.ensureVisible(moveUpB);
        await tester.pump();
        await tester.tap(moveUpB);
        await tester.pump();

        for (var i = 0; i < 40 && !gateEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(gateEntered.isCompleted, isTrue);

        // 重排写库未结束期间，同步骤再次重排、编辑步骤、删除步骤应均被拦截
        final mediaARow = find.byWidgetPredicate(
          (w) => w is StepMediaItemRow && w.media.id == mediaAId,
        );
        final moveDownA = find.descendant(
          of: mediaARow,
          matching: find.byIcon(Icons.arrow_downward),
        );
        await tester.ensureVisible(moveDownA);
        await tester.pump();
        await tester.tap(moveDownA);
        await tester.ensureVisible(find.byTooltip('编辑步骤'));
        await tester.pump();
        await tester.tap(find.byTooltip('编辑步骤'));
        await tester.ensureVisible(find.byTooltip('删除步骤'));
        await tester.pump();
        await tester.tap(find.byTooltip('删除步骤'));
        await tester.pump(const Duration(milliseconds: 200));

        expect(writeTxnCalls, 1);
        expect(find.text('编辑步骤'), findsNothing);
        expect(find.byType(AlertDialog), findsNothing);

        // 放行并关闭闸门，等待写库与刷新完成释放锁
        gateEnabled = false;
        gateRelease.complete();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (realIsar.stepMedias.getSync(mediaBId)?.sortOrder == 0) break;
        }
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(realIsar.stepMedias.getSync(mediaBId)?.sortOrder, 0);
        expect(realIsar.stepMedias.getSync(mediaAId)?.sortOrder, 1);

        await tester.ensureVisible(find.byTooltip('编辑步骤'));
        await tester.pump();
        await tester.tap(find.byTooltip('编辑步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('编辑步骤'), findsOneWidget);

        await tester.binding.handlePopRoute();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
      } finally {
        if (!gateRelease.isCompleted) gateRelease.complete();
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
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

    testWidgets(
        'R4-UI-04 _editStep 与 _editImage 统一受 _busyStepIds 互斥保护并在结束/提前返回后释放锁',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      late int mediaId;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r4_ui04_lock_');
        realIsar = await _openTestIsar(
          tempDir,
          'r4_ui04_lock_${DateTime.now().microsecondsSinceEpoch}',
        );
        final missingPath = p.join(tempDir.path, 'missing_edit_img.png');
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: 'R4-UI-04编辑互斥锁测试烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.35,
          yRatio: 0.45,
        );
        final step =
            GrenadeStep(title: '步骤一', description: '互斥验证', stepIndex: 0);
        final media = StepMedia(
            localPath: missingPath, type: MediaType.image, sortOrder: 0);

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
          realIsar.grenadeSteps.putSync(step);
          step.grenade.value = grenade;
          step.grenade.saveSync();
          grenade.steps.add(step);
          grenade.steps.saveSync();
          realIsar.stepMedias.putSync(media);
          media.step.value = step;
          media.step.saveSync();
          step.medias.add(media);
          step.medias.saveSync();
        });
        grenadeId = grenade.id;
        mediaId = media.id;
      });

      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(grenadeId: grenadeId, isEditing: true),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(StepMediaItemRow).evaluate().isNotEmpty &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty) {
            break;
          }
        }
        expect(find.byType(StepMediaItemRow), findsOneWidget);

        // 1) 打开编辑步骤底部弹窗期间，_busyStepIds 应拦截同步骤的删除步骤调用
        await tester.tap(find.byTooltip('编辑步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('编辑步骤'), findsOneWidget);

        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == '删除步骤',
              ),
            )
            .onPressed
            ?.call();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(AlertDialog), findsNothing);

        // 取消弹窗后锁释放
        await tester.binding.handlePopRoute();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // 2) 调用不存在图片上的 _editImage（带 stepId），提前返回后不应残留锁死
        final mediaRow = find.byWidgetPredicate(
          (w) => w is StepMediaItemRow && w.media.id == mediaId,
        );
        tester.widget<StepMediaItemRow>(mediaRow).onEditImage();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 100));

        await tester.tap(find.byTooltip('删除步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('删除步骤'), findsOneWidget);

        await tester.tap(find.text('取消'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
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

    testWidgets(
        'R4-UI-05 GrenadePreviewScreen 与 GrenadeDetailFooter 在窄屏长文本下 ellipsis 且无溢出',
        (tester) async {
      tester.view.physicalSize = const Size(300, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final longAuthor = '超长作者名称_${'Author_' * 12}';
      final longMapName = '超长地图名称_${'Mirage_' * 10}';
      final longLayerName = '超长楼层名称_${'Upper_' * 10}';

      final previewItem = GrenadePreviewItem(
        rawData: const <String, dynamic>{'steps': <dynamic>[]},
        uniqueId: 'preview-r4-ui05',
        title: '预览窄屏测试道具',
        type: GrenadeType.smoke,
        mapName: longMapName,
        layerName: longLayerName,
        author: longAuthor,
        status: ImportStatus.newItem,
        updatedAt: DateTime(2026, 1, 1, 12, 0),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: GrenadePreviewScreen(
            grenade: previewItem,
            memoryImages: const <String, List<int>>{},
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      final previewMapText = tester.widget<Text>(
        find.text('$longMapName - $longLayerName'),
      );
      expect(previewMapText.maxLines, 1);
      expect(previewMapText.overflow, TextOverflow.ellipsis);
      expect(
        find.byWidgetPredicate(
          (w) => w is Align && w.alignment == Alignment.centerRight,
        ),
        findsOneWidget,
      );

      final previewAuthorText = tester.widget<Text>(
        find.text('作者: $longAuthor'),
      );
      expect(previewAuthorText.maxLines, 1);
      expect(previewAuthorText.overflow, TextOverflow.ellipsis);

      // GrenadeDetailFooter 的创建时间栏在 Ahem 字体下约 543px，560px 窄宽仍远小于超长作者文本，可独立校验作者行省略
      tester.view.physicalSize = const Size(560, 720);
      final footerGrenade = Grenade(
        title: '详情底栏测试道具',
        type: GrenadeType.smoke,
        xRatio: 0.5,
        yRatio: 0.5,
      )..author = longAuthor;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: GrenadeDetailFooter(
              grenade: footerGrenade,
              isEditing: true,
              onEditAuthor: () {},
              onEditSource: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      final footerAuthorText = tester.widget<Text>(
        find.text('作者: $longAuthor'),
      );
      expect(footerAuthorText.maxLines, 1);
      expect(footerAuthorText.overflow, TextOverflow.ellipsis);
    });
  });

  group('第十六轮 DET-01..05 详情媒体与视频播放器修复回归', () {
    testWidgets(
        'DET-01 VideoPlayerWidget 对 <=0 或 >87600h 时长置 isLive 并包裹 Size.zero 视口',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _DetailFakeVideoPlayerPlatform(
        durationBuilder: (_) => Duration.zero,
      );
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File fileZero;
      late File fileHuge;
      late File fileNormal;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_det01_video_');
        fileZero = File(p.join(tempDir.path, 'zero.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        fileHuge = File(p.join(tempDir.path, 'huge.mp4'))
          ..writeAsBytesSync(const [5, 6, 7, 8]);
        fileNormal = File(p.join(tempDir.path, 'normal.mp4'))
          ..writeAsBytesSync(const [9, 10, 11, 12]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 300));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      Future<void> pumpVideo(File file, Size mqSize) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: MediaQuery(
              data: MediaQueryData(size: mqSize),
              child: Scaffold(
                body: SizedBox(
                  width: 320,
                  height: 180,
                  child: VideoPlayerWidget(
                    key: ValueKey('${file.path}_${mqSize.width}'),
                    file: file,
                  ),
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
          await tester.pump(const Duration(milliseconds: 20));
          if (find.byType(Chewie).evaluate().isNotEmpty) break;
        }
      }

      // 1) duration == 0 与 Size.zero：isLive == true 且 Chewie 收到非零 MediaQuery
      await pumpVideo(fileZero, Size.zero);
      final zeroChewie = tester.widget<Chewie>(find.byType(Chewie));
      expect(zeroChewie.controller.isLive, isTrue);
      final zeroChewieMq = MediaQuery.of(
        tester.element(find.byType(Chewie)),
      );
      expect(zeroChewieMq.size, const Size(1, 1));
      expect(tester.takeException(), isNull);

      // 2) duration > 87600h：isLive == true
      fakePlatform.durationBuilder = (_) => const Duration(hours: 87601);
      await pumpVideo(fileHuge, const Size(1280, 720));
      final hugeChewie = tester.widget<Chewie>(find.byType(Chewie));
      expect(hugeChewie.controller.isLive, isTrue);

      // 3) 正常时长进入全屏后窗口最小化 (Size.zero)：isLive == false 且全屏同样受 1x1 保护
      fakePlatform.durationBuilder = (_) => const Duration(seconds: 12);
      var mqSize = const Size(1280, 720);
      late StateSetter setMq;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) {
            setMq = setState;
            return MaterialApp(
              theme: AppTheme.dark(),
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(ctx).copyWith(size: mqSize),
                child: child!,
              ),
              home: Scaffold(
                body: SizedBox(
                  width: 640,
                  height: 360,
                  child: VideoPlayerWidget(file: fileNormal),
                ),
              ),
            );
          },
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byIcon(Icons.fullscreen).evaluate().isNotEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 300));
      final normalChewie = tester.widget<Chewie>(find.byType(Chewie));
      expect(normalChewie.controller.isLive, isFalse);

      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.byType(PlayerWithControls), findsWidgets);

      setMq(() => mqSize = Size.zero);
      await tester.pump();
      final fullScreenMq = MediaQuery.of(
        tester.element(find.byType(PlayerWithControls).last),
      );
      expect(fullScreenMq.size, const Size(1, 1));
      expect(tester.takeException(), isNull);

      setMq(() => mqSize = const Size(1280, 720));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byIcon(Icons.fullscreen_exit));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'DET-01 DesktopVideoBottomBar 在 duration <= Duration.zero 时跳过 MaterialVideoProgressBar',
        (tester) async {
      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _DetailFakeVideoPlayerPlatform(
        durationBuilder: (_) => Duration.zero,
      );
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      final controller = VideoPlayerController.file(File('zero_bar.mp4'));
      await tester.runAsync(() => controller.initialize());
      final chewie = ChewieController(
        videoPlayerController: controller,
        autoInitialize: false,
        autoPlay: false,
        isLive: false,
      );
      addTearDown(() async {
        chewie.dispose();
        await controller.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 600,
              height: 120,
              child: DesktopVideoBottomBar(
                barHeight: 72,
                hideStuff: false,
                chewieController: chewie,
                controller: controller,
                latestValue: controller.value,
                subtitleOn: false,
                onPlayPause: () {},
                onToggleMute: () {},
                onToggleSubtitle: () {},
                onOpenOptions: () {},
                onExpandCollapse: () {},
                onDragStart: () {},
                onDragUpdate: () {},
                onDragEnd: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(MaterialVideoProgressBar), findsNothing);
      expect(tester.takeException(), isNull);

      // 非零时长则正常渲染进度条
      fakePlatform.durationBuilder = (_) => const Duration(seconds: 15);
      final controller2 = VideoPlayerController.file(File('valid_bar.mp4'));
      await tester.runAsync(() => controller2.initialize());
      final chewie2 = ChewieController(
        videoPlayerController: controller2,
        autoInitialize: false,
        autoPlay: false,
        isLive: false,
      );
      addTearDown(() async {
        chewie2.dispose();
        await controller2.dispose();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 600,
              height: 120,
              child: DesktopVideoBottomBar(
                barHeight: 72,
                hideStuff: false,
                chewieController: chewie2,
                controller: controller2,
                latestValue: controller2.value,
                subtitleOn: false,
                onPlayPause: () {},
                onToggleMute: () {},
                onToggleSubtitle: () {},
                onOpenOptions: () {},
                onExpandCollapse: () {},
                onDragStart: () {},
                onDragUpdate: () {},
                onDragEnd: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(MaterialVideoProgressBar), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'DET-02 _pickMediaForNewStep / _saveStep 早退及视频 copy 失败均清理残留媒体文件',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Directory srcDir;
      late Isar realIsar;
      late int grenadeId;
      late File srcVideo;
      late Directory badVideoDir;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_det02_data_');
        srcDir = await Directory.systemTemp.createTemp('gh_det02_src_');
        realIsar = await _openTestIsar(
          tempDir,
          'det02_${DateTime.now().microsecondsSinceEpoch}',
        );
        srcVideo = File(p.join(srcDir.path, 'clip.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4, 5]);
        // 以目录冒充 .mp4 文件使 File.copy 抛出文件系统异常
        badVideoDir = Directory(p.join(srcDir.path, 'corrupt_dir.mp4'))
          ..createSync();

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: 'DET02测试烟',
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
          realIsar.grenades.putSync(g);
          g.layer.value = layer;
          g.layer.saveSync();
        });
        grenadeId = g.id;
      });

      List<File> copiedVideos() => tempDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.toLowerCase().endsWith('.mp4'))
          .toList();

      var returnBadVideo = true;
      Completer<void>? pasteGate;
      const pasteChannel = MethodChannel('pasteboard');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pasteChannel, (call) async {
        if (call.method == 'files') {
          final currentGate = pasteGate;
          if (currentGate != null) {
            await currentGate.future;
          }
          return <String>[
            returnBadVideo ? badVideoDir.path : srcVideo.path,
          ];
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pasteChannel, null);
      });

      var gateEnabled = false;
      var gateEntered = Completer<void>();
      var gateRelease = Completer<void>();
      final gateIsar = _DetailGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!gateEnabled) return;
          if (!gateEntered.isCompleted) gateEntered.complete();
          await gateRelease.future;
        },
      );

      try {
        // 1) processVideoFromClipboard copy 抛异常进入 catch 时不残留目标 mp4
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    processVideoFromClipboard(ctx, tempDir.path);
                  },
                  child: const Text('测试视频异常'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('测试视频异常'));
        await tester.pump();
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.textContaining('复制视频失败').evaluate().isNotEmpty) break;
        }
        expect(find.textContaining('复制视频失败'), findsOneWidget);
        expect(copiedVideos(), isEmpty);

        // 2) _saveStep 事务中发现 grenade 已删除早退时清理刚复制的视频
        returnBadVideo = false;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(grenadeId: grenadeId, isEditing: true),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('添加步骤').evaluate().isNotEmpty) break;
        }

        gateEnabled = true;
        await tester.tap(find.text('添加步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.enterText(
          find.widgetWithText(TextField, '说明文字'),
          '步骤描述',
        );
        await tester.tap(find.text('加视频并保存'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('从剪切板粘贴'));
        await tester.pump();
        for (var i = 0; i < 50 && !gateEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(gateEntered.isCompleted, isTrue);
        expect(copiedVideos().length, 1);

        realIsar.writeTxnSync(() {
          realIsar.grenades.deleteSync(grenadeId);
        });
        gateRelease.complete();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (copiedVideos().isEmpty) break;
        }
        expect(copiedVideos(), isEmpty);

        // 3) _pickMediaForNewStep 在 pick 期间页面卸载 (!mounted) 早退前清理媒体文件
        late int g2Id;
        await tester.runAsync(() async {
          final layer = realIsar.mapLayers.where().findFirstSync()!;
          final g2 = Grenade(
            title: 'DET02卸载烟',
            type: GrenadeType.smoke,
            xRatio: 0.4,
            yRatio: 0.4,
          );
          realIsar.writeTxnSync(() {
            realIsar.grenades.putSync(g2);
            g2.layer.value = layer;
            g2.layer.saveSync();
          });
          g2Id = g2.id;
        });

        gateEnabled = false;
        final unmountGate = Completer<void>();
        pasteGate = unmountGate;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                key: const ValueKey('g2_unmount'),
                grenadeId: g2Id,
                isEditing: true,
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('添加步骤').evaluate().isNotEmpty) break;
        }

        await tester.tap(find.text('添加步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('加视频并保存'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('从剪切板粘贴'));
        await tester.pump();

        // 等待进入 Pasteboard 挂起后卸载详情页，再放行复制与早退清理
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        unmountGate.complete();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(copiedVideos(), isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        if (!gateRelease.isCompleted) gateRelease.complete();
        final pendingPasteGate = pasteGate;
        if (pendingPasteGate != null && !pendingPasteGate.isCompleted) {
          pendingPasteGate.complete();
        }
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
          if (await srcDir.exists()) {
            await srcDir.delete(recursive: true);
          }
        });
      }
    });

    testWidgets(
        'DET-03 buildUniqueDetailMediaPath 同名递增避让与 openDetailImageEditor isSaving 防重入锁',
        (tester) async {
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      late Directory tempDir;
      late File srcImage;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_det03_');
        srcImage = File(p.join(tempDir.path, 'shared_orig.png'))
          ..writeAsBytesSync(pngBytes);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        await tester.runAsync(() async {
          for (var i = 0; i < 10; i++) {
            if (!await tempDir.exists()) break;
            try {
              await tempDir.delete(recursive: true);
              break;
            } catch (_) {
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          }
        });
      });

      // 1) 同名文件存在时递增后缀避让，不覆写已有文件
      final fixedTime = DateTime.fromMillisecondsSinceEpoch(1700000000000);
      final p0 = buildUniqueDetailMediaPath(
        tempDir.path,
        extension: '.jpg',
        timestamp: fixedTime,
      );
      expect(p.basename(p0), '1700000000000.jpg');
      File(p0).writeAsBytesSync(const [1]);

      final p1 = buildUniqueDetailMediaPath(
        tempDir.path,
        extension: 'jpg',
        timestamp: fixedTime,
      );
      expect(p.basename(p1), '1700000000000_1.jpg');
      File(p1).writeAsBytesSync(const [2]);

      final p2 = buildUniqueDetailMediaPath(
        tempDir.path,
        extension: '.jpg',
        timestamp: fixedTime,
      );
      expect(p.basename(p2), '1700000000000_2.jpg');

      // 2) openDetailImageEditor 并发重复触发 onImageEditingComplete 仅执行一次，异常解锁后可再存
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var saveCalls = 0;
      var failFirst = false;
      Completer<void>? saveGate;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () {
                  openDetailImageEditor(
                    ctx,
                    file: srcImage,
                    onSave: (_) async {
                      saveCalls++;
                      final currentSaveGate = saveGate;
                      if (currentSaveGate != null) {
                        await currentSaveGate.future;
                      }
                      if (failFirst) {
                        failFirst = false;
                        throw StateError('mock save error');
                      }
                    },
                  );
                },
                child: const Text('打开编辑器'),
              ),
            ),
          ),
        ),
      );

      saveGate = Completer<void>();
      await tester.tap(find.text('打开编辑器'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.byType(ProImageEditor).evaluate().isNotEmpty) break;
      }
      expect(find.byType(ProImageEditor), findsOneWidget);

      final editor = tester.widget<ProImageEditor>(find.byType(ProImageEditor));
      final onComplete = editor.callbacks.onImageEditingComplete!;
      final f1 = onComplete(Uint8List.fromList(pngBytes));
      final f2 = onComplete(Uint8List.fromList(pngBytes));
      expect(saveCalls, 1);

      saveGate.complete();
      await tester.runAsync(() => Future.wait([f1, f2]));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(ProImageEditor), findsNothing);
      expect(saveCalls, 1);

      // 3) 首次 onSave 抛异常后 isSaving 复位，二次触发可成功保存并关闭
      saveCalls = 0;
      saveGate = null;
      failFirst = true;
      await tester.tap(find.text('打开编辑器'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.byType(ProImageEditor).evaluate().isNotEmpty) break;
      }
      final editor2 =
          tester.widget<ProImageEditor>(find.byType(ProImageEditor));
      final onComplete2 = editor2.callbacks.onImageEditingComplete!;
      await expectLater(
        onComplete2(Uint8List.fromList(pngBytes)),
        throwsStateError,
      );
      await tester.pump();
      expect(saveCalls, 1);
      expect(find.byType(ProImageEditor), findsOneWidget);

      await expectLater(
        onComplete2(Uint8List.fromList(pngBytes)),
        completes,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(saveCalls, 2);
      expect(find.byType(ProImageEditor), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'DET-04 移动爆点/清除/切为wallbang 清空 description、清理原爆点无存活未绑定空组写墓碑与 wasUnsetThrow 平移',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late Grenade gMove;
      late Grenade gClear;
      late Grenade gToWallbang;
      late Grenade gSurvivor;
      late ImpactGroup orphanMove;
      late ImpactGroup orphanClear;
      late ImpactGroup orphanWallbang;
      late ImpactGroup keptSurvivorGroup;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_det04_');
        realIsar = await _openTestIsar(
          tempDir,
          'det04_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Dust2', backgroundPath: '');
        final layer = MapLayer(name: 'Main', assetPath: '', sortOrder: 0);

        // 1) wasUnsetThrow 移动测试道具，原爆点 (0.5, 0.5)
        gMove = Grenade(
          title: '移动爆点烟',
          type: GrenadeType.smoke,
          xRatio: 0.5,
          yRatio: 0.5,
        )
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5
          ..description = '原移动爆点描述';

        // 2) 清除爆点测试道具，原爆点 (0.2, 0.2)
        gClear = Grenade(
          title: '清除爆点烟',
          type: GrenadeType.smoke,
          xRatio: 0.1,
          yRatio: 0.1,
        )
          ..impactXRatio = 0.2
          ..impactYRatio = 0.2
          ..description = '原清除爆点描述';

        // 3) 切为 wallbang 测试道具，原爆点 (0.8, 0.8) 下同时有另一存活道具兜底
        gToWallbang = Grenade(
          title: '切穿点烟',
          type: GrenadeType.smoke,
          xRatio: 0.7,
          yRatio: 0.7,
        )
          ..impactXRatio = 0.8
          ..impactYRatio = 0.8
          ..description = '原切穿点描述';

        // 4) 仅在 (0.85, 0.85) 提供存活爆点兜底，不与 (0.8, 0.8) 冲突，另有 (0.35, 0.35) 测试保留
        gSurvivor = Grenade(
          title: '远处存活烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        )
          ..impactXRatio = 0.35
          ..impactYRatio = 0.35;

        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();

          for (final g in [gMove, gClear, gToWallbang, gSurvivor]) {
            realIsar.grenades.putSync(g);
            g.layer.value = layer;
            g.layer.saveSync();
          }

          orphanMove = ImpactGroup(
            name: '孤立移动空组',
            type: GrenadeType.smoke,
            impactXRatio: 0.505,
            impactYRatio: 0.5,
            layerId: layer.id,
          );
          orphanClear = ImpactGroup(
            name: '孤立清除空组',
            type: GrenadeType.smoke,
            impactXRatio: 0.205,
            impactYRatio: 0.2,
            layerId: layer.id,
          );
          orphanWallbang = ImpactGroup(
            name: '孤立穿点空组',
            type: GrenadeType.smoke,
            impactXRatio: 0.805,
            impactYRatio: 0.8,
            layerId: layer.id,
          );
          keptSurvivorGroup = ImpactGroup(
            name: '存活爆点空组',
            type: GrenadeType.smoke,
            impactXRatio: 0.355,
            impactYRatio: 0.35,
            layerId: layer.id,
          );
          realIsar.impactGroups.putAllSync([
            orphanMove,
            orphanClear,
            orphanWallbang,
            keptSurvivorGroup,
          ]);
        });
      });

      try {
        Future<void> openDetail(Grenade target) async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(realIsar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: GrenadeDetailScreen(
                  key: ValueKey('det04_${target.id}'),
                  grenadeId: target.id,
                  isEditing: true,
                ),
              ),
            ),
          );
          for (var i = 0; i < 150; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(ImpactPointSectionCard).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty) {
              break;
            }
          }
        }

        Future<void> pickPointViaImpactPicker(double rx, double ry) async {
          final card = tester.widget<ImpactPointSectionCard>(
            find.byType(ImpactPointSectionCard),
          );
          card.onPickImpactPoint();
          await tester.pump();
          final pickerStackFinder = find.descendant(
            of: find.byType(PhotoView),
            matching: find.byWidgetPredicate(
              (w) => w is Stack && w.key is GlobalKey,
            ),
          );
          for (var i = 0; i < 150; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (pickerStackFinder.evaluate().isNotEmpty &&
                find.text('确认').evaluate().isNotEmpty) {
              break;
            }
          }
          await tester.pump(const Duration(milliseconds: 300));
          expect(pickerStackFinder, findsOneWidget);
          final box = tester.renderObject<RenderBox>(pickerStackFinder);
          final bounds =
              computePickerImageBounds(box.size.width, box.size.height);
          await tester.tapAt(
            box.localToGlobal(
              Offset(
                bounds.offsetX + rx * bounds.width,
                bounds.offsetY + ry * bounds.height,
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.tap(find.text('确认'));
          for (var i = 0; i < 150; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(ImpactPointPickerScreen).evaluate().isEmpty) break;
          }
          await tester.pump(const Duration(milliseconds: 350));
        }

        // A) 移动 < 0.02：wasUnsetThrow 同步平移投掷点，但保留 description 且不删空组
        await openDetail(gMove);
        await pickPointViaImpactPicker(0.51, 0.5);
        for (var i = 0; i < 150; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          final g = realIsar.grenades.getSync(gMove.id);
          if (g != null &&
              (g.impactXRatio! - 0.51).abs() < 0.01 &&
              find.text('✓ 爆点已设置').evaluate().isNotEmpty) {
            break;
          }
        }
        await tester.pump();
        await tester.pump();
        final movedNear = realIsar.grenades.getSync(gMove.id)!;
        expect(movedNear.impactXRatio!, closeTo(0.51, 0.01));
        expect(movedNear.xRatio, closeTo(movedNear.impactXRatio!, 1e-6));
        expect(movedNear.yRatio, closeTo(movedNear.impactYRatio!, 1e-6));
        expect(movedNear.description, '原移动爆点描述');
        expect(realIsar.impactGroups.getSync(orphanMove.id), isNotNull);

        // B) 移动 >= 0.02：wasUnsetThrow 同步平移，清空 description 并清理原处未绑定空组写墓碑
        ScaffoldMessenger.of(
          tester.element(find.byType(GrenadeDetailScreen)),
        ).clearSnackBars();
        await tester.pump();
        await pickPointViaImpactPicker(0.65, 0.65);
        for (var i = 0; i < 150; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (realIsar.impactGroups.getSync(orphanMove.id) == null &&
              find.text('✓ 爆点已设置').evaluate().isNotEmpty) {
            break;
          }
        }
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        final movedFar = realIsar.grenades.getSync(gMove.id)!;
        expect(movedFar.impactXRatio!, closeTo(0.65, 0.01));
        expect(movedFar.xRatio, closeTo(movedFar.impactXRatio!, 1e-6));
        expect(movedFar.yRatio, closeTo(movedFar.impactYRatio!, 1e-6));
        expect(movedFar.description, isNull);
        expect(realIsar.impactGroups.getSync(orphanMove.id), isNull);
        expect(realIsar.impactGroups.getSync(keptSurvivorGroup.id), isNotNull);

        // C) 清除爆点：清空 description 并清理未绑定空组
        await openDetail(gClear);
        await tester.ensureVisible(find.text('清除'));
        await tester.pump();
        await tester.tap(find.text('清除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('清除').last);
        for (var i = 0; i < 150; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (realIsar.impactGroups.getSync(orphanClear.id) == null &&
              find.text('爆点已清除').evaluate().isNotEmpty) {
            break;
          }
        }
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        final cleared = realIsar.grenades.getSync(gClear.id)!;
        expect(cleared.impactXRatio, isNull);
        expect(cleared.description, isNull);
        expect(realIsar.impactGroups.getSync(orphanClear.id), isNull);

        // D) 切为 wallbang：清空 description 并清理未绑定空组
        await openDetail(gToWallbang);
        await tester.tap(find.byType(DropdownButton<int>));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('穿点').last);
        for (var i = 0; i < 150; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (realIsar.impactGroups.getSync(orphanWallbang.id) == null) break;
        }
        for (var i = 0; i < 15; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        final switched = realIsar.grenades.getSync(gToWallbang.id)!;
        expect(switched.type, GrenadeType.wallbang);
        expect(switched.description, isNull);
        expect(realIsar.impactGroups.getSync(orphanWallbang.id), isNull);
        expect(realIsar.impactGroups.getSync(keptSurvivorGroup.id), isNotNull);

        // 核验 3 个被删空组均写入同步墓碑
        final tombstones = await LanSyncLocalStore().loadEntityTombstones(
          entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
        );
        expect(tombstones.length, 3);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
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

    testWidgets('DET-05 历史空标题安全打开、主动提交空标题拦截与 trim、GrenadeDetailHeader 未知类型兜底',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // 1) 未知 grenadeType 不触发 DropdownButton 断言崩溃且展示兜底文本
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: GrenadeDetailHeader(
              isEditing: true,
              grenadeType: 99,
              grenadeTeam: TeamType.all,
              stepCount: 0,
              onTypeChanged: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('道具'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2) 历史空标题与主动提交空标题拦截
      late Directory tempDir;
      late Isar realIsar;
      late Grenade gEmpty;
      late Grenade gNamed;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_det05_');
        realIsar = await _openTestIsar(
          tempDir,
          'det05_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gEmpty = Grenade(
          title: '',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        gNamed = Grenade(
          title: '原始标题',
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
          realIsar.grenades.putAllSync([gEmpty, gNamed]);
          gEmpty.layer.value = layer;
          gEmpty.layer.saveSync();
          gNamed.layer.value = layer;
          gNamed.layer.saveSync();
        });
      });

      try {
        final navKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              navigatorKey: navKey,
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Column(
                    children: [
                      ElevatedButton(
                        onPressed: () => Navigator.of(ctx).push(
                          MaterialPageRoute<void>(
                            builder: (_) => GrenadeDetailScreen(
                              grenadeId: gEmpty.id,
                              isEditing: true,
                            ),
                          ),
                        ),
                        child: const Text('打开空标题'),
                      ),
                      ElevatedButton(
                        onPressed: () => Navigator.of(ctx).push(
                          MaterialPageRoute<void>(
                            builder: (_) => GrenadeDetailScreen(
                              grenadeId: gNamed.id,
                              isEditing: true,
                            ),
                          ),
                        ),
                        child: const Text('打开正常标题'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

        // 打开历史空标题：不报错不拦截，且直接返回不弹未保存确认框
        await tester.tap(find.text('打开空标题'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byTooltip('保存标题').evaluate().isNotEmpty) break;
        }
        expect(find.text('标题不能为空'), findsNothing);
        await tester.binding.handlePopRoute();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.byTooltip('保存标题'), findsNothing);
        expect(find.text('打开空标题'), findsOneWidget);

        // 打开正常标题，测试按钮/回车/退出保存均拦截空标题，非空则 trim 保存
        await tester.tap(find.text('打开正常标题'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byTooltip('保存标题').evaluate().isNotEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 500));
        final titleField = find.descendant(
          of: find.byType(AppBar),
          matching: find.byType(TextField),
        );

        // a) 点击保存按钮拦截纯空格
        await tester.enterText(titleField, '   ');
        await tester.tap(find.byTooltip('保存标题'));
        await tester.pump();
        expect(find.text('标题不能为空'), findsOneWidget);
        expect(realIsar.grenades.getSync(gNamed.id)?.title, '原始标题');

        // b) 回车提交拦截纯空格
        await tester.showKeyboard(titleField);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(find.text('标题不能为空'), findsOneWidget);
        expect(realIsar.grenades.getSync(gNamed.id)?.title, '原始标题');

        // c) 退出弹窗点保存并退出拦截纯空格并留在本页
        await tester.binding.handlePopRoute();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('标题未保存'), findsOneWidget);
        await tester.tap(find.text('保存并退出'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('标题不能为空'), findsOneWidget);
        expect(find.byTooltip('保存标题'), findsOneWidget);
        expect(realIsar.grenades.getSync(gNamed.id)?.title, '原始标题');

        // d) 输入带前后空格的新标题，点击保存后自动 trim 并落库
        await tester.enterText(titleField, '  修正后标题  ');
        await tester.tap(find.byTooltip('保存标题'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (realIsar.grenades.getSync(gNamed.id)?.title == '修正后标题') break;
        }
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        expect(realIsar.grenades.getSync(gNamed.id)?.title, '修正后标题');
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 16; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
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

  group('第十二轮 S6 并发守卫与极窄视频控制栏回归', () {
    testWidgets('R12-S6-01 连续触发 _startAddStep 仅执行一次且删除中取消选图不再重弹表单',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r12_s6_01_');
        realIsar = await _openTestIsar(
          tempDir,
          'r12_s6_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: 'S6_01测试烟',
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
          realIsar.grenades.putSync(g);
          g.layer.value = layer;
          g.layer.saveSync();
        });
        grenadeId = g.id;
      });

      Completer<List<String>>? pasteGate;
      const pasteChannel = MethodChannel('pasteboard');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pasteChannel, (call) async {
        if (call.method == 'files') {
          final gate = pasteGate;
          if (gate != null) return gate.future;
          return const <String>[];
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pasteChannel, null);
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(grenadeId: grenadeId, isEditing: true),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('添加步骤').evaluate().isNotEmpty) break;
        }

        // 1) 连续触发 _startAddStep 仅弹出一个底部表单
        await tester.tap(find.text('添加步骤'));
        await tester.pump();
        final fab = tester.widget<FloatingActionButton>(
          find.byType(FloatingActionButton),
        );
        fab.onPressed!();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('保存 (仅文字)'), findsOneWidget);

        await tester.binding.handlePopRoute();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('保存 (仅文字)'), findsNothing);

        // 2) 解锁后可正常打开；选图挂起期间点击删除，选图取消后不再重弹添加步骤表单
        pasteGate = Completer<List<String>>();
        await tester.tap(find.text('添加步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('保存 (仅文字)'), findsOneWidget);

        await tester.tap(find.text('加图并保存'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('从剪切板粘贴'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        await tester.tap(find.byIcon(Icons.delete_outline));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('确认删除'), findsOneWidget);

        pasteGate.complete(const <String>[]);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('保存 (仅文字)'), findsNothing);
        expect(find.text('确认删除'), findsOneWidget);

        await tester.tap(find.text('取消').last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.takeException(), isNull);
      } finally {
        if (pasteGate != null && !pasteGate.isCompleted) {
          pasteGate.complete(const <String>[]);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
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

    testWidgets('R12-S6-02 showFavoriteFolderPickerDialog 取消或删除中不滞留弹窗',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late int mapId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r12_s6_02_fav_');
        realIsar = await _openTestIsar(
          tempDir,
          'r12_s6_02_fav_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
        });
        mapId = map.id;
      });

      var cancelled = false;
      Completer<void>? getFoldersGate;
      var cancelOnCreate = false;
      final slowService = _SlowFavoriteFolderService(
        realIsar,
        onGetFolders: () async {
          final gate = getFoldersGate;
          if (gate != null && !gate.isCompleted) {
            await gate.future;
          }
          if (cancelOnCreate) {
            cancelled = true;
          }
        },
      );

      int? dialogResult = -1;
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async {
                    dialogResult = await showFavoriteFolderPickerDialog(
                      ctx,
                      folderService: slowService,
                      mapId: mapId,
                      isCancelled: () => cancelled,
                    );
                  },
                  child: const Text('打开收藏夹选择'),
                ),
              ),
            ),
          ),
        );

        // 1) getFoldersByMap 异步期间置为已取消，恢复后直接返回 null 且不弹出窗口
        getFoldersGate = Completer<void>();
        await tester.tap(find.text('打开收藏夹选择'));
        await tester.pump();
        cancelled = true;
        getFoldersGate.complete();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (dialogResult == null) break;
        }
        expect(dialogResult, isNull);
        expect(find.text('选择收藏夹'), findsNothing);

        // 2) 弹窗内新建收藏夹异步查询期间置为已取消，自动关闭弹窗并返回 null
        cancelled = false;
        getFoldersGate = null;
        dialogResult = -1;
        await tester.tap(find.text('打开收藏夹选择'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('选择收藏夹').evaluate().isNotEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('选择收藏夹'), findsOneWidget);

        cancelOnCreate = true;
        await tester.tap(find.text('新建收藏夹'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.enterText(find.byType(TextField), '测试新收藏夹');
        await tester.tap(find.text('创建'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (dialogResult == null && find.text('选择收藏夹').evaluate().isEmpty) {
            break;
          }
        }
        expect(dialogResult, isNull);
        expect(find.text('选择收藏夹'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        if (getFoldersGate != null && !getFoldersGate.isCompleted) {
          getFoldersGate.complete();
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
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

    testWidgets('R12-S6-02 清除爆点期间删库不弹虚假成功提示', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r12_s6_02_clr_');
        realIsar = await _openTestIsar(
          tempDir,
          'r12_s6_02_clr_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: '清除删库测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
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
          realIsar.grenades.putSync(g);
          g.layer.value = layer;
          g.layer.saveSync();
        });
        grenadeId = g.id;
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(grenadeId: grenadeId, isEditing: true),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('清除').evaluate().isNotEmpty) break;
        }

        await tester.ensureVisible(find.text('清除'));
        await tester.pump();
        await tester.tap(find.text('清除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('确定要清除已设置的爆点吗？'), findsOneWidget);

        // 确认前底层记录被删除，确认后不应弹出“爆点已清除”提示
        realIsar.writeTxnSync(() {
          realIsar.grenades.deleteSync(grenadeId);
        });
        await tester.tap(find.text('清除').last);
        for (var i = 0; i < 15; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }

        expect(find.text('爆点已清除'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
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

    testWidgets('R12-S6-03 极窄与极矮桌面视频控制栏及底栏在 200x50 与 Size.zero 下不溢出',
        (tester) async {
      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _DetailFakeVideoPlayerPlatform(
        durationBuilder: (_) => const Duration(seconds: 15),
      );
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      final controller = VideoPlayerController.file(File('compact_bar.mp4'));
      await tester.runAsync(() => controller.initialize());
      final chewie = ChewieController(
        videoPlayerController: controller,
        autoInitialize: false,
        autoPlay: false,
        isLive: false,
        showOptions: true,
        subtitle: Subtitles([
          Subtitle(
            index: 0,
            start: Duration.zero,
            end: const Duration(seconds: 5),
            text: '极窄测试字幕',
          ),
        ]),
      );
      final notifier = PlayerNotifier.init()..hideStuff = false;
      addTearDown(() async {
        notifier.dispose();
        chewie.dispose();
        await controller.dispose();
      });

      Widget buildBarAt(Size size) => MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: SizedBox(
                width: size.width,
                height: size.height,
                child: DesktopVideoBottomBar(
                  barHeight: 72,
                  hideStuff: false,
                  chewieController: chewie,
                  controller: controller,
                  latestValue: controller.value,
                  subtitleOn: true,
                  onPlayPause: () {},
                  onToggleMute: () {},
                  onToggleSubtitle: () {},
                  onOpenOptions: () {},
                  onExpandCollapse: () {},
                  onDragStart: () {},
                  onDragUpdate: () {},
                  onDragEnd: () {},
                ),
              ),
            ),
          );

      await tester.pumpWidget(buildBarAt(const Size(200, 50)));
      await tester.pump();
      expect(find.byType(MaterialVideoProgressBar), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(buildBarAt(const Size(100, 30)));
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(buildBarAt(Size.zero));
      await tester.pump();
      expect(tester.takeException(), isNull);

      Widget buildControlsAt(Size size) => MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: SizedBox(
                width: size.width,
                height: size.height,
                child: ChewieControllerProvider(
                  controller: chewie,
                  child: ChangeNotifierProvider<PlayerNotifier>.value(
                    value: notifier,
                    child: const InstantHideDesktopVideoControls(),
                  ),
                ),
              ),
            ),
          );

      await tester.pumpWidget(buildControlsAt(const Size(200, 50)));
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(buildControlsAt(const Size(200, 120)));
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(buildControlsAt(Size.zero));
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  group('第十三轮 R13-S6 窄屏溢出、防重入与并发删库/选图取消回归', () {
    testWidgets('R13-S6-01 296x120 带字幕控制栏与 72~115px 带字幕高度控制面板不溢出',
        (tester) async {
      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _DetailFakeVideoPlayerPlatform(
        durationBuilder: (_) =>
            const Duration(hours: 2, minutes: 34, seconds: 56),
      );
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      final controller = VideoPlayerController.file(File('s6_narrow_bar.mp4'));
      await tester.runAsync(() => controller.initialize());
      final chewie = ChewieController(
        videoPlayerController: controller,
        autoInitialize: false,
        autoPlay: false,
        isLive: false,
        showOptions: true,
        subtitle: Subtitles([
          Subtitle(
            index: 0,
            start: Duration.zero,
            end: const Duration(seconds: 5),
            text: '窄屏与矮高字幕防溢出回归验证',
          ),
        ]),
      );
      final notifier = PlayerNotifier.init()..hideStuff = false;
      addTearDown(() async {
        notifier.dispose();
        chewie.dispose();
        await controller.dispose();
      });

      Widget buildBarAt(Size size) => MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: SizedBox(
                width: size.width,
                height: size.height,
                child: DesktopVideoBottomBar(
                  barHeight: 72,
                  hideStuff: false,
                  chewieController: chewie,
                  controller: controller,
                  latestValue: controller.value,
                  subtitleOn: true,
                  onPlayPause: () {},
                  onToggleMute: () {},
                  onToggleSubtitle: () {},
                  onOpenOptions: () {},
                  onExpandCollapse: () {},
                  onDragStart: () {},
                  onDragUpdate: () {},
                  onDragEnd: () {},
                ),
              ),
            ),
          );

      await tester.pumpWidget(buildBarAt(const Size(296, 120)));
      await tester.pump();
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      expect(find.byType(MaterialVideoProgressBar), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(buildBarAt(const Size(480, 120)));
      await tester.pump();
      expect(find.byType(SingleChildScrollView), findsNothing);
      expect(find.byType(MaterialVideoProgressBar), findsOneWidget);
      expect(tester.takeException(), isNull);

      Widget buildControlsAt(Size size) => MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: SizedBox(
                width: size.width,
                height: size.height,
                child: ChewieControllerProvider(
                  controller: chewie,
                  child: ChangeNotifierProvider<PlayerNotifier>.value(
                    value: notifier,
                    child: const InstantHideDesktopVideoControls(),
                  ),
                ),
              ),
            ),
          );

      await tester.pumpWidget(buildControlsAt(const Size(400, 115)));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.subtitles));
      await tester.pump();
      expect(find.byType(DesktopVideoSubtitleOverlay), findsOneWidget);
      expect(tester.takeException(), isNull);

      for (final size in const [
        Size(400, 90),
        Size(400, 72),
        Size(296, 120),
      ]) {
        await tester.pumpWidget(buildControlsAt(size));
        await tester.pump();
        expect(tester.takeException(), isNull);
      }

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('R13-S6-02 GrenadeSelectDeleteScreen 窄屏下拉不溢出与连点预览防重入',
        (tester) async {
      tester.view.physicalSize = const Size(260, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap longMap;
      late GameMap normalMap;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_s6_del_');
        realIsar = await _openTestIsar(
          tempDir,
          's6_del_${DateTime.now().microsecondsSinceEpoch}',
        );
        longMap = GameMap(
          name: '这是一张非常非常长的地图名称用于测试窄屏下拉菜单不溢出_Mirage_Extended',
          backgroundPath: '',
        );
        normalMap = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: '窄屏预览防重入烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putAllSync([longMap, normalMap]);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = normalMap;
          layer.map.saveSync();
          normalMap.layers.add(layer);
          normalMap.layers.saveSync();
          realIsar.grenades.putSync(g);
          g.layer.value = layer;
          g.layer.saveSync();
          layer.grenades.add(g);
          layer.grenades.saveSync();
        });
      });

      final observer = _DetailCountingNavigatorObserver();
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              navigatorObservers: [observer],
              home: const GrenadeSelectDeleteScreen(),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          final dropdownFinder = find.byType(DropdownButton<GameMap>);
          if (dropdownFinder.evaluate().isNotEmpty) {
            final btn = tester.widget<DropdownButton<GameMap>>(dropdownFinder);
            if (btn.items != null && btn.items!.isNotEmpty) break;
          }
        }

        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.tap(find.text(longMap.name).last);
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('该地图暂无道具').evaluate().isNotEmpty) break;
        }
        expect(find.text('该地图暂无道具'), findsOneWidget);
        expect(tester.takeException(), isNull);

        tester.view.physicalSize = const Size(360, 640);
        await tester.pump();
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text(normalMap.name).last);
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byIcon(Icons.visibility_outlined).evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.byIcon(Icons.visibility_outlined), findsOneWidget);
        expect(tester.takeException(), isNull);

        final pushesBefore = observer.pushedCount;
        final previewBtn = tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.visibility_outlined),
        );
        previewBtn.onPressed!.call();
        previewBtn.onPressed!.call();
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty) {
            break;
          }
        }
        expect(observer.pushedCount - pushesBefore, 1);
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets('R13-S6-03 JoystickBottomSheet 横屏矮窗(640x240)可滚动不溢出且正常确认',
        (tester) async {
      tester.view.physicalSize = const Size(640, 240);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var confirmed = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: ElevatedButton(
                  onPressed: () {
                    showJoystickBottomSheet(
                      context: ctx,
                      opacity: 0.9,
                      speedLevel: 2,
                      clusterName: 'A1烟',
                      onMove: (_) {},
                      onConfirm: () => confirmed = true,
                      onCancel: () {},
                    );
                  },
                  child: const Text('打开摇杆'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开摇杆'));
      await tester.pumpAndSettle();
      expect(find.byType(JoystickBottomSheet), findsOneWidget);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(find.text('确认'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认'));
      await tester.pumpAndSettle();
      expect(confirmed, isTrue);
      expect(find.byType(JoystickBottomSheet), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R13-S6-04 并发删库后编辑标题与作者不弹虚假成功提示且不写作者历史', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int gTitleId;
      late int gAuthorId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_s6_conc_');
        realIsar = await _openTestIsar(
          tempDir,
          's6_conc_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          title: '待并发删标题烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        final g2 = Grenade(
          title: '待并发删作者烟',
          type: GrenadeType.smoke,
          xRatio: 0.5,
          yRatio: 0.5,
        )..author = '旧作者';
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
          realIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          for (final g in [g1, g2]) {
            realIsar.grenades.putSync(g);
            g.layer.value = layer;
            g.layer.saveSync();
          }
        });
        gTitleId = g1.id;
        gAuthorId = g2.id;
      });

      try {
        // 1) 打开详情后并发删库，保存标题不弹「标题已更新」并同步到缺失兜底态
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                key: const ValueKey('s6_conc_title'),
                grenadeId: gTitleId,
                isEditing: true,
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byTooltip('保存标题').evaluate().isNotEmpty) break;
        }
        realIsar.writeTxnSync(() => realIsar.grenades.deleteSync(gTitleId));
        await tester.enterText(find.byType(TextField).first, '不应成功的标题');
        await tester.tap(find.byTooltip('保存标题'));
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('道具不存在或已被删除').evaluate().isNotEmpty) break;
        }
        expect(find.text('标题已更新'), findsNothing);
        expect(find.text('道具不存在或已被删除'), findsOneWidget);

        // 2) 编辑作者表单确认前并发删库，不弹「作者已更新」且不记录到 author_history
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                key: const ValueKey('s6_conc_author'),
                grenadeId: gAuthorId,
                isEditing: true,
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('作者: 旧作者').evaluate().isNotEmpty) break;
        }
        await tester.ensureVisible(find.text('作者: 旧作者'));
        await tester.pump();
        await tester.tap(find.text('作者: 旧作者'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.enterText(
          find.widgetWithText(TextField, '作者名'),
          '幽灵作者',
        );
        realIsar.writeTxnSync(() => realIsar.grenades.deleteSync(gAuthorId));
        await tester.tap(find.text('保存'));
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('道具不存在或已被删除').evaluate().isNotEmpty) break;
        }
        expect(find.text('作者已更新'), findsNothing);
        expect(find.text('道具不存在或已被删除'), findsOneWidget);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getStringList('author_history') ?? const [], isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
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

    testWidgets('R13-S6-04 选图/剪贴板取图取消标志生效时不推入 openDetailImageEditor',
        (tester) async {
      final pngBytes = Uint8List.fromList(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        ),
      );
      late Directory tempDir;
      late File srcImg;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_s6_cancel_img_');
        srcImg = File(p.join(tempDir.path, 'clip.png'))
          ..writeAsBytesSync(pngBytes);
      });

      Completer<void>? pasteGate;
      const pasteChannel = MethodChannel('pasteboard');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pasteChannel, (call) async {
        if (call.method == 'files') {
          final currentGate = pasteGate;
          if (currentGate != null) {
            await currentGate.future;
          }
          return <String>[srcImg.path];
        }
        return null;
      });
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pasteChannel, null);
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      var cancelled = false;
      String? resultPath = 'sentinel';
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

      pasteGate = Completer<void>();
      final future = processImageFromClipboard(
        hostCtx,
        tempDir.path,
        isCancelled: () => cancelled,
      ).then((value) => resultPath = value);
      await tester.pump();
      cancelled = true;
      pasteGate.complete();
      await tester.runAsync(() => future);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(resultPath, isNull);
      expect(find.byType(ProImageEditor), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('第二十二轮 R14-S6 详情弹窗与底栏防溢出回归', () {
    testWidgets('R14-S6-01 4个详情编辑底栏表单在矮视口与软键盘下不溢出', (tester) async {
      tester.view.physicalSize = const Size(360, 360);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late BuildContext hostCtx;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(
              viewInsets: const EdgeInsets.only(bottom: 220),
            ),
            child: child!,
          ),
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

      final addFuture = showAddStepBottomSheet(
        hostCtx,
        initialTitle: '站位',
        initialDescription: '贴墙角站好',
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      await tester.ensureVisible(find.text('保存 (仅文字)'));
      await tester.tap(find.text('保存 (仅文字)'));
      await tester.pumpAndSettle();
      final addResult = await addFuture;
      expect(addResult?.action, AddStepAction.textOnly);
      expect(tester.takeException(), isNull);

      final editStepFuture = showEditStepBottomSheet(
        hostCtx,
        initialTitle: '瞄点',
        initialDescription: '准星对准天线顶端',
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      await tester.ensureVisible(find.text('保存修改'));
      await tester.tap(find.text('保存修改'));
      await tester.pumpAndSettle();
      final editStepResult = await editStepFuture;
      expect(editStepResult?.title, '瞄点');
      expect(tester.takeException(), isNull);

      final editAuthorFuture = showEditAuthorBottomSheet(
        hostCtx,
        initialAuthor: '作者A',
        authorHistory: const ['作者一', '作者二', '作者三', '作者四', '作者五', '作者六'],
        defaultAuthor: '默认作者',
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      await tester.ensureVisible(find.text('保存'));
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(await editAuthorFuture, '作者A');
      expect(tester.takeException(), isNull);

      final editSourceFuture = showEditSourceBottomSheet(
        hostCtx,
        initialUrl: 'https://example.com/smoke',
        initialNote: '测试备注',
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      await tester.ensureVisible(find.text('保存'));
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      final editSourceResult = await editSourceFuture;
      expect(editSourceResult?.url, 'https://example.com/smoke');
      expect(tester.takeException(), isNull);
    });

    testWidgets('R14-S6-02 showDetailMediaSourcePicker 在 360px 矮视口下不溢出',
        (tester) async {
      tester.view.physicalSize = const Size(360, 360);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late BuildContext hostCtx;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(
              textScaler: const TextScaler.linear(1.6),
            ),
            child: child!,
          ),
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

      final future = showDetailMediaSourcePicker(hostCtx, true);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(SingleChildScrollView), findsOneWidget);

      await tester.ensureVisible(find.text('从剪切板粘贴'));
      await tester.tap(find.text('从剪切板粘贴'));
      await tester.pumpAndSettle();
      expect(await future, DetailMediaSource.clipboard);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R14-S6-03 showTagColorPickerDialog 在矮视口展开自定义滑块不溢出',
        (tester) async {
      tester.view.physicalSize = const Size(360, 360);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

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

      final future = showTagColorPickerDialog(
        hostCtx,
        initialColor: 0xFFE91E63,
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(find.text('自定义颜色'));
      await tester.tap(find.text('自定义颜色'));
      await tester.pumpAndSettle();
      expect(find.text('收起自定义'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(await future, 0xFFE91E63);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R14-S6-04 GrenadeDetailFooter 在 320px 窄屏与放大字号下换行不溢出',
        (tester) async {
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final grenade = Grenade(
        title: '底栏时间测试道具',
        type: GrenadeType.smoke,
        xRatio: 0.5,
        yRatio: 0.5,
      )
        ..createdAt = DateTime(2026, 1, 2, 10, 30)
        ..updatedAt = DateTime(2026, 1, 3, 14, 45);

      tester.view.physicalSize = const Size(320, 480);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 480),
              textScaler: TextScaler.linear(1.8),
            ),
            child: Scaffold(
              body: GrenadeDetailFooter(
                grenade: grenade,
                isEditing: true,
                onEditAuthor: () {},
                onEditSource: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      final narrowCreateFinder = find.textContaining('创建:');
      final narrowEditFinder = find.textContaining('最后编辑:');
      expect(narrowCreateFinder, findsOneWidget);
      expect(narrowEditFinder, findsOneWidget);
      final narrowCreateRect = tester.getRect(narrowCreateFinder);
      final narrowEditRect = tester.getRect(narrowEditFinder);
      expect(narrowEditRect.top, greaterThan(narrowCreateRect.top));

      tester.view.physicalSize = const Size(960, 480);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: MediaQuery(
            data: const MediaQueryData(size: Size(960, 480)),
            child: Scaffold(
              body: GrenadeDetailFooter(
                grenade: grenade,
                isEditing: false,
                onEditAuthor: () {},
                onEditSource: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      final wideCreateRect = tester.getRect(find.textContaining('创建:'));
      final wideEditRect = tester.getRect(find.textContaining('最后编辑:'));
      expect((wideCreateRect.center.dy - wideEditRect.center.dy).abs(),
          lessThan(2.0));
    });
  });

  group('第二十三轮 R15-S6 弹窗矮视口安全滚动回归', () {
    testWidgets('R15-S6-01 detail_dialogs 5 处弹窗在 360x260 矮视口与 800x600 下安全滚动不溢出',
        (tester) async {
      tester.view.physicalSize = const Size(360, 260);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int mapId;
      late List<int> folderIds;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r15_s6_dlg_');
        realIsar = await _openTestIsar(
          tempDir,
          'r15_s6_dlg_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        realIsar.writeTxnSync(() {
          realIsar.gameMaps.putSync(map);
        });
        mapId = map.id;
        final service = FavoriteFolderService(realIsar);
        folderIds = [];
        for (var i = 1; i <= 6; i++) {
          final created = await service.createFolder(mapId, '测试收藏夹_$i');
          folderIds.add(created.id);
        }
      });

      final folderService = FavoriteFolderService(realIsar);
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

        // 1) 新建收藏夹输入弹窗在 360x260 下可滚动且无异常
        final createFuture = showCreateFavoriteFolderDialog(hostCtx);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('新建收藏夹'), findsOneWidget);
        await tester.enterText(find.byType(TextField), '常用烟雾');
        await tester.ensureVisible(find.text('创建'));
        await tester.tap(find.text('创建'));
        await tester.pumpAndSettle();
        expect(await createFuture, '常用烟雾');
        expect(tester.takeException(), isNull);

        // 2) 清除爆点确认弹窗在 360x260 下安全弹出
        final clearFuture = showClearImpactPointDialog(
          hostCtx,
          isWallbang: false,
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('清除爆点'), findsOneWidget);
        await tester.tap(find.text('清除'));
        await tester.pumpAndSettle();
        expect(await clearFuture, isTrue);
        expect(tester.takeException(), isNull);

        // 3) 通用删除确认弹窗长文本在 360x260 下可滚动不溢出
        final deleteConfirmFuture = showDetailDeleteConfirmDialog(
          hostCtx,
          title: '删除步骤',
          content: List.filled(6, '确认删除该步骤及其关联媒体文件？').join('\n'),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('删除步骤'), findsOneWidget);
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        expect(await deleteConfirmFuture, isTrue);
        expect(tester.takeException(), isNull);

        // 4) 标题未保存三按钮弹窗在 360x260 下不溢出
        final unsavedFuture = showUnsavedTitleDialog(hostCtx);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('标题未保存'), findsOneWidget);
        await tester.ensureVisible(find.text('保存并退出'));
        await tester.tap(find.text('保存并退出'));
        await tester.pumpAndSettle();
        expect(await unsavedFuture, 'save');
        expect(tester.takeException(), isNull);

        // 5) 收藏夹单选弹窗在 360x260 矮视口下不触发无界约束或溢出异常
        final pickerShortFuture = showFavoriteFolderPickerDialog(
          hostCtx,
          folderService: folderService,
          mapId: mapId,
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('选择收藏夹').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        expect(find.text('选择收藏夹'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.text('确定'));
        await tester.tap(find.text('确定'));
        await tester.pumpAndSettle();
        expect(await pickerShortFuture, folderIds.first);
        expect(tester.takeException(), isNull);

        // 同步验证 800x600 常规视口下收藏夹单选弹窗同样无异常
        tester.view.physicalSize = const Size(800, 600);
        await tester.pumpAndSettle();
        final pickerWideFuture = showFavoriteFolderPickerDialog(
          hostCtx,
          folderService: folderService,
          mapId: mapId,
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('选择收藏夹').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        expect(find.text('选择收藏夹'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(await pickerWideFuture, isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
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

    testWidgets('R15-S6-02 GrenadeSelectDeleteScreen 批量删除确认弹窗在 360x260 矮视口下不溢出',
        (tester) async {
      tester.view.physicalSize = const Size(360, 260);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r15_s6_del_');
        realIsar = await _openTestIsar(
          tempDir,
          'r15_s6_del_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: 'A点过点烟',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.5,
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
          layer.grenades.add(grenade);
          layer.grenades.saveSync();
        });
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: const GrenadeSelectDeleteScreen(),
            ),
          ),
        );

        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          final dropdownFinder = find.byType(DropdownButton<GameMap>);
          if (dropdownFinder.evaluate().isNotEmpty) {
            final btn = tester.widget<DropdownButton<GameMap>>(dropdownFinder);
            if (btn.items != null && btn.items!.isNotEmpty) break;
          }
        }

        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text(map.name).last);
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('A点过点烟').evaluate().isNotEmpty) break;
        }
        expect(find.text('A点过点烟'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('A点过点烟'));
        await tester.pumpAndSettle();
        expect(find.text('删除选中 (1)'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('删除选中 (1)'));
        await tester.pumpAndSettle();
        expect(find.text('确认删除'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.text('确认删除'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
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

  group('R20-S6 路由闭合守卫与防穿透回归', () {
    testWidgets('R20-S6-01 媒体来源选择、全屏看图与图片编辑闭合守卫不穿透宿主页', (tester) async {
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      late Directory tempDir;
      late File srcImage;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r20_s6_01_');
        srcImage = File(p.join(tempDir.path, 'sample.png'))
          ..writeAsBytesSync(pngBytes);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        await tester.runAsync(() async {
          for (var i = 0; i < 10; i++) {
            if (!await tempDir.exists()) break;
            try {
              await tempDir.delete(recursive: true);
              break;
            } catch (_) {
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          }
        });
      });

      late BuildContext childCtx;
      DetailMediaSource? pickedSource;
      Completer<void>? saveGate;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (rootCtx) => ElevatedButton(
                onPressed: () {
                  Navigator.of(rootCtx).push(
                    MaterialPageRoute<void>(
                      builder: (_) => PopScope(
                        canPop: false,
                        child: Scaffold(
                          body: Builder(
                            builder: (ctx) {
                              childCtx = ctx;
                              return const Text('详情宿主子页');
                            },
                          ),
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
      expect(find.text('详情宿主子页'), findsOneWidget);

      // 1) showDetailMediaSourcePicker 同帧连调两次不会穿透关闭宿主子页
      final sourceFuture = showDetailMediaSourcePicker(childCtx, true)
          .then((v) => pickedSource = v);
      await tester.pumpAndSettle();
      final galleryTile = tester.widget<ListTile>(
        find.ancestor(
          of: find.text('从图库选择'),
          matching: find.byType(ListTile),
        ),
      );
      galleryTile.onTap!();
      galleryTile.onTap!();
      await tester.pumpAndSettle();
      await sourceFuture;
      expect(pickedSource, DetailMediaSource.gallery);
      expect(find.text('详情宿主子页'), findsOneWidget);

      // 2) showFullscreenDetailImage 关闭按钮同帧连调两次不会穿透关闭宿主子页
      showFullscreenDetailImage(childCtx, srcImage.path);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final closeBtn = tester.widget<IconButton>(
        find.ancestor(
          of: find.byIcon(Icons.close),
          matching: find.byType(IconButton),
        ),
      );
      closeBtn.onPressed!();
      closeBtn.onPressed!();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(PhotoView), findsNothing);
      expect(find.text('详情宿主子页'), findsOneWidget);

      // 3) openDetailImageEditor 保存挂起期间上层覆盖新路由时不误 pop 上层路由
      saveGate = Completer<void>();
      final editorFuture = openDetailImageEditor(
        childCtx,
        file: srcImage,
        onSave: (_) => saveGate!.future,
      );
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.byType(ProImageEditor).evaluate().isNotEmpty) break;
      }
      expect(find.byType(ProImageEditor), findsOneWidget);
      final editor = tester.widget<ProImageEditor>(find.byType(ProImageEditor));
      final saveFuture = editor
          .callbacks.onImageEditingComplete!(Uint8List.fromList(pngBytes));
      await tester.pump();
      unawaited(
        showDialog<void>(
          context: childCtx,
          builder: (dlgCtx) => AlertDialog(
            title: const Text('编辑器上层覆盖弹窗'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dlgCtx),
                child: const Text('关闭覆盖弹窗'),
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('编辑器上层覆盖弹窗'), findsOneWidget);
      saveGate.complete();
      await tester.runAsync(() => saveFuture);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('编辑器上层覆盖弹窗'), findsOneWidget);
      await tester.tap(find.text('关闭覆盖弹窗'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(ProImageEditor), findsOneWidget);
      Navigator.of(childCtx).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      await editorFuture;
      expect(find.text('详情宿主子页'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R20-S6-02 detail_dialogs 全弹窗与底栏同帧连点防穿透及空名称校验可重试',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late int mapId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r20_s6_02_');
        realIsar = await _openTestIsar(
          tempDir,
          'r20_s6_02_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        realIsar.writeTxnSync(() => realIsar.gameMaps.putSync(map));
        mapId = map.id;
      });
      final folderService = FavoriteFolderService(realIsar);

      try {
        late BuildContext childCtx;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (rootCtx) => ElevatedButton(
                  onPressed: () {
                    Navigator.of(rootCtx).push(
                      MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                          body: Builder(
                            builder: (ctx) {
                              childCtx = ctx;
                              return const Text('弹窗宿主子页');
                            },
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
        expect(find.text('弹窗宿主子页'), findsOneWidget);

        // 1) showFavoriteFolderPickerDialog 内嵌 showCreateFavoriteFolderDialog 同帧连点不穿透
        final pickerFuture = showFavoriteFolderPickerDialog(
          childCtx,
          folderService: folderService,
          mapId: mapId,
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (find.text('选择收藏夹').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        expect(find.byType(SingleChildScrollView), findsOneWidget);
        await tester.tap(find.text('新建收藏夹'));
        await tester.pumpAndSettle();
        final cancelCreateBtn = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('取消').last,
            matching: find.byType(TextButton),
          ),
        );
        cancelCreateBtn.onPressed!();
        cancelCreateBtn.onPressed!();
        await tester.pumpAndSettle();
        expect(find.text('输入收藏夹名称'), findsNothing);
        expect(find.text('新建收藏夹'), findsOneWidget);
        expect(find.text('选择收藏夹'), findsOneWidget);

        // 2) showFavoriteFolderPickerDialog 确定同帧连调两次不穿透宿主子页
        final confirmFolderBtn = tester.widget<ElevatedButton>(
          find.ancestor(
            of: find.text('确定'),
            matching: find.byType(ElevatedButton),
          ),
        );
        confirmFolderBtn.onPressed!();
        confirmFolderBtn.onPressed!();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (find.text('选择收藏夹').evaluate().isEmpty) break;
        }
        await tester.pumpAndSettle();
        expect(await pickerFuture, isNotNull);
        expect(find.text('弹窗宿主子页'), findsOneWidget);

        // 3) showClearImpactPointDialog / showDetailDeleteConfirmDialog / showUnsavedTitleDialog
        final clearFuture = showClearImpactPointDialog(
          childCtx,
          isWallbang: false,
        );
        await tester.pumpAndSettle();
        final clearConfirmBtn = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('清除'),
            matching: find.byType(TextButton),
          ),
        );
        clearConfirmBtn.onPressed!();
        clearConfirmBtn.onPressed!();
        await tester.pumpAndSettle();
        expect(await clearFuture, isTrue);
        expect(find.text('弹窗宿主子页'), findsOneWidget);

        final delFuture = showDetailDeleteConfirmDialog(
          childCtx,
          title: '确认删除',
          content: '测试删除内容',
        );
        await tester.pumpAndSettle();
        final delCancelBtn = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('取消'),
            matching: find.byType(TextButton),
          ),
        );
        delCancelBtn.onPressed!();
        delCancelBtn.onPressed!();
        await tester.pumpAndSettle();
        expect(await delFuture, isNull);
        expect(find.text('弹窗宿主子页'), findsOneWidget);

        final unsavedFuture = showUnsavedTitleDialog(childCtx);
        await tester.pumpAndSettle();
        final saveExitBtn = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('保存并退出'),
            matching: find.byType(TextButton),
          ),
        );
        saveExitBtn.onPressed!();
        saveExitBtn.onPressed!();
        await tester.pumpAndSettle();
        expect(await unsavedFuture, 'save');
        expect(find.text('弹窗宿主子页'), findsOneWidget);

        // 4) showAddStepBottomSheet 空名称校验失败不锁死，修正后同帧连点不穿透
        final addFuture = showAddStepBottomSheet(childCtx);
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存 (仅文字)'));
        await tester.pumpAndSettle();
        expect(find.text('请至少输入标题或说明'), findsOneWidget);
        await tester.enterText(find.byType(TextField).last, '补充说明');
        await tester.pump();
        final addSaveBtn = tester.widget<ElevatedButton>(
          find.ancestor(
            of: find.text('保存 (仅文字)'),
            matching: find.byType(ElevatedButton),
          ),
        );
        addSaveBtn.onPressed!();
        addSaveBtn.onPressed!();
        await tester.pumpAndSettle();
        expect((await addFuture)?.description, '补充说明');
        expect(find.text('弹窗宿主子页'), findsOneWidget);

        // 5) showEditStepBottomSheet / showEditAuthorBottomSheet / showEditSourceBottomSheet
        final editStepFuture = showEditStepBottomSheet(
          childCtx,
          initialTitle: '标题1',
          initialDescription: '说明1',
        );
        await tester.pumpAndSettle();
        final editStepBtn = tester.widget<ElevatedButton>(
          find.ancestor(
            of: find.text('保存修改'),
            matching: find.byType(ElevatedButton),
          ),
        );
        editStepBtn.onPressed!();
        editStepBtn.onPressed!();
        await tester.pumpAndSettle();
        expect((await editStepFuture)?.title, '标题1');
        expect(find.text('弹窗宿主子页'), findsOneWidget);

        final editAuthorFuture = showEditAuthorBottomSheet(
          childCtx,
          initialAuthor: '作者X',
          authorHistory: const [],
          defaultAuthor: '默认',
        );
        await tester.pumpAndSettle();
        final editAuthorBtn = tester.widget<ElevatedButton>(
          find.ancestor(
            of: find.text('保存'),
            matching: find.byType(ElevatedButton),
          ),
        );
        editAuthorBtn.onPressed!();
        editAuthorBtn.onPressed!();
        await tester.pumpAndSettle();
        expect(await editAuthorFuture, '作者X');
        expect(find.text('弹窗宿主子页'), findsOneWidget);

        final editSourceFuture = showEditSourceBottomSheet(
          childCtx,
          initialUrl: 'https://example.com',
          initialNote: '备注',
        );
        await tester.pumpAndSettle();
        final editSourceBtn = tester.widget<ElevatedButton>(
          find.ancestor(
            of: find.text('保存'),
            matching: find.byType(ElevatedButton),
          ),
        );
        editSourceBtn.onPressed!();
        editSourceBtn.onPressed!();
        await tester.pumpAndSettle();
        expect((await editSourceFuture)?.url, 'https://example.com');
        expect(find.text('弹窗宿主子页'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets(
        'R20-S6-03 _deleteGrenade 路由失活后不误 pop 父宿主页且 _handlePopInvoked 被覆盖时不穿透',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId1;
      late int grenadeId2;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r20_s6_03_');
        realIsar = await _openTestIsar(
          tempDir,
          'r20_s6_03_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          title: '失活不误删父页道具',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        final g2 = Grenade(
          title: '未保存标题防穿透道具',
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
          realIsar.grenades.putAllSync([g1, g2]);
          g1.layer.value = layer;
          g1.layer.saveSync();
          g2.layer.value = layer;
          g2.layer.saveSync();
          layer.grenades.addAll([g1, g2]);
          layer.grenades.saveSync();
        });
        grenadeId1 = g1.id;
        grenadeId2 = g2.id;
      });

      final deleteEntered = Completer<void>();
      final deleteGate = Completer<void>();
      var gateEnabled = false;
      final gatedIsar = _DetailGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!gateEnabled) return;
          if (!deleteEntered.isCompleted) deleteEntered.complete();
          await deleteGate.future;
        },
      );

      final navKey = GlobalKey<NavigatorState>();
      Route<void>? detailRoute;
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              navigatorKey: navKey,
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (rootCtx) => ElevatedButton(
                    onPressed: () {
                      Navigator.of(rootCtx).push(
                        MaterialPageRoute<void>(
                          builder: (parentCtx) => Scaffold(
                            body: Column(
                              children: [
                                const Text('父宿主页'),
                                ElevatedButton(
                                  onPressed: () {
                                    detailRoute = MaterialPageRoute<void>(
                                      builder: (_) => GrenadeDetailScreen(
                                        grenadeId: grenadeId1,
                                        isEditing: true,
                                      ),
                                    );
                                    Navigator.of(parentCtx).push(detailRoute!);
                                  },
                                  child: const Text('打开待删详情'),
                                ),
                                ElevatedButton(
                                  onPressed: () {
                                    detailRoute = MaterialPageRoute<void>(
                                      builder: (_) => GrenadeDetailScreen(
                                        grenadeId: grenadeId2,
                                        isEditing: true,
                                      ),
                                    );
                                    Navigator.of(parentCtx).push(detailRoute!);
                                  },
                                  child: const Text('打开编辑标题详情'),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                    child: const Text('进入父宿主页'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('进入父宿主页'));
        await tester.pumpAndSettle();
        expect(find.text('父宿主页'), findsOneWidget);

        // 1) _deleteGrenade 删库完成前详情路由失活，完成后绝不误 pop 父宿主页
        await tester.tap(find.text('打开待删详情'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byIcon(Icons.delete_outline).evaluate().isNotEmpty) break;
        }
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
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(deleteEntered.isCompleted, isTrue);
        navKey.currentState!.removeRoute(detailRoute!);
        await tester.pump();
        deleteGate.complete();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (realIsar.grenades.getSync(grenadeId1) == null) break;
        }
        expect(realIsar.grenades.getSync(grenadeId1), isNull);
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        expect(find.text('父宿主页'), findsOneWidget);

        // 2) _handlePopInvoked 连点三键保存不穿透父宿主页
        gateEnabled = false;
        await tester.tap(find.text('打开编辑标题详情'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(TextField).evaluate().isNotEmpty) break;
        }
        await tester.enterText(find.byType(TextField).first, '已修改标题');
        await tester.pump();
        await tester.binding.handlePopRoute();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('标题未保存'), findsOneWidget);
        final discardBtn = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('放弃修改'),
            matching: find.byType(TextButton),
          ),
        );
        discardBtn.onPressed!();
        discardBtn.onPressed!();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('父宿主页'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        if (!deleteGate.isCompleted) deleteGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets('R20-S6-04 与 R20-S6-05 批量删除确认弹窗与选色弹窗同帧连点不穿透且失活不推进度窗',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late GameMap map;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r20_s6_04_05_');
        realIsar = await _openTestIsar(
          tempDir,
          'r20_s6_04_05_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: '批量删除防穿透道具',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.5,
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
          layer.grenades.add(grenade);
          layer.grenades.saveSync();
        });
      });

      final navKey = GlobalKey<NavigatorState>();
      Route<void>? selectDeleteRoute;
      late BuildContext colorHostCtx;
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              navigatorKey: navKey,
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (rootCtx) => Column(
                    children: [
                      const Text('根主页'),
                      ElevatedButton(
                        onPressed: () {
                          selectDeleteRoute = MaterialPageRoute<void>(
                            builder: (_) => const GrenadeSelectDeleteScreen(),
                          );
                          Navigator.of(rootCtx).push(selectDeleteRoute!);
                        },
                        child: const Text('进入批量删除'),
                      ),
                      ElevatedButton(
                        onPressed: () {
                          Navigator.of(rootCtx).push(
                            MaterialPageRoute<void>(
                              builder: (_) => Scaffold(
                                body: Builder(
                                  builder: (ctx) {
                                    colorHostCtx = ctx;
                                    return const Text('选色宿主页');
                                  },
                                ),
                              ),
                            ),
                          );
                        },
                        child: const Text('进入选色宿主页'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

        // 1) R20-S6-05 showTagColorPickerDialog 确定与取消同帧连调不穿透选色宿主页
        await tester.tap(find.text('进入选色宿主页'));
        await tester.pumpAndSettle();
        final colorFuture = showTagColorPickerDialog(
          colorHostCtx,
          initialColor: presetColors.first,
        );
        await tester.pumpAndSettle();
        final colorOkBtn = tester.widget<ElevatedButton>(
          find.ancestor(
            of: find.text('确定'),
            matching: find.byType(ElevatedButton),
          ),
        );
        colorOkBtn.onPressed!();
        colorOkBtn.onPressed!();
        await tester.pumpAndSettle();
        expect(await colorFuture, presetColors.first);
        expect(find.text('选色宿主页'), findsOneWidget);
        navKey.currentState!.pop();
        await tester.pumpAndSettle();

        // 2) R20-S6-04 确认删除弹窗取消同帧连调不穿透，且页面失活后确认不推入进度弹窗
        await tester.tap(find.text('进入批量删除'));
        await tester.pumpAndSettle();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          final dropdownFinder = find.byType(DropdownButton<GameMap>);
          if (dropdownFinder.evaluate().isNotEmpty) {
            final btn = tester.widget<DropdownButton<GameMap>>(dropdownFinder);
            if (btn.items != null && btn.items!.isNotEmpty) break;
          }
        }
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text(map.name).last);
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('批量删除防穿透道具').evaluate().isNotEmpty) break;
        }
        await tester.tap(find.text('批量删除防穿透道具'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除选中 (1)'));
        await tester.pumpAndSettle();
        expect(find.text('确认删除'), findsOneWidget);
        final delCancelBtn = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('取消'),
            matching: find.byType(TextButton),
          ),
        );
        delCancelBtn.onPressed!();
        delCancelBtn.onPressed!();
        await tester.pumpAndSettle();
        expect(find.byType(GrenadeSelectDeleteScreen), findsOneWidget);

        await tester.tap(find.text('删除选中 (1)'));
        await tester.pumpAndSettle();
        navKey.currentState!.removeRoute(selectDeleteRoute!);
        await tester.pump();
        final delConfirmBtn = tester.widget<ElevatedButton>(
          find.ancestor(
            of: find.text('删除'),
            matching: find.byType(ElevatedButton),
          ),
        );
        delConfirmBtn.onPressed!();
        await tester.pumpAndSettle();
        expect(find.text('正在删除...'), findsNothing);
        expect(find.text('根主页'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });
  });

  group('R21-S6 图片编辑器闭合守卫回归', () {
    testWidgets(
        'R21-S6-01 openDetailImageEditor onCloseEditor 与 onImageEditingComplete 共享闭合锁不穿透底层详情页且兼容 DET-03 重试',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      late File srcImage;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r21_s6_01_');
        realIsar = await _openTestIsar(
          tempDir,
          'r21_s6_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        srcImage = File(p.join(tempDir.path, 'editor_sample.png'))
          ..writeAsBytesSync(pngBytes);
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: '编辑器闭合守卫道具',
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
          layer.grenades.add(grenade);
          layer.grenades.saveSync();
        });
        grenadeId = grenade.id;
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (rootCtx) => ElevatedButton(
                    onPressed: () {
                      Navigator.of(rootCtx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => GrenadeDetailScreen(
                            grenadeId: grenadeId,
                            isEditing: true,
                          ),
                        ),
                      );
                    },
                    child: const Text('打开详情页'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开详情页'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(TextField).evaluate().isNotEmpty) break;
        }
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);
        final detailCtx = tester.element(find.byType(GrenadeDetailScreen));

        Future<ProImageEditor> waitEditorReady() async {
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(ProImageEditor).evaluate().isNotEmpty &&
                find.byTooltip('取消').evaluate().isNotEmpty &&
                find.byTooltip('完成').evaluate().isNotEmpty) {
              break;
            }
          }
          expect(find.byType(ProImageEditor), findsOneWidget);
          return tester.widget<ProImageEditor>(find.byType(ProImageEditor));
        }

        IconButton findActionBtn(String tooltip) {
          return tester.widget<IconButton>(
            find.ancestor(
              of: find.byTooltip(tooltip),
              matching: find.byType(IconButton),
            ),
          );
        }

        Future<void> pumpEditorClosed(Future<void> editorFuture) async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump(const Duration(milliseconds: 400));
          await editorFuture;
        }

        // 1) 连点编辑器取消按钮触发两次 onCloseEditor 仅关闭编辑器，不穿透底层 GrenadeDetailScreen
        var saveCalls = 0;
        final closeBtnFuture = openDetailImageEditor(
          detailCtx,
          file: srcImage,
          onSave: (_) async {
            saveCalls++;
          },
        );
        await waitEditorReady();
        final cancelBtn = findActionBtn('取消');
        cancelBtn.onPressed!();
        cancelBtn.onPressed!();
        await pumpEditorClosed(closeBtnFuture);
        expect(saveCalls, 0);
        expect(find.byType(ProImageEditor), findsNothing);
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);

        // 2) 空编辑连点完成按钮走真实 doneEditing -> onImageEditingComplete + 尾随 onCloseEditor，仅保存一次且不穿透底层 GrenadeDetailScreen
        final emptyDoneFuture = openDetailImageEditor(
          detailCtx,
          file: srcImage,
          onSave: (_) async {
            saveCalls++;
          },
        );
        await waitEditorReady();
        final doneBtn = findActionBtn('完成');
        doneBtn.onPressed!();
        doneBtn.onPressed!();
        await tester.pump();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(ProImageEditor).evaluate().isEmpty) break;
        }
        await pumpEditorClosed(emptyDoneFuture);
        expect(saveCalls, 1);
        expect(find.byType(ProImageEditor), findsNothing);
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);

        // 3) 保存进行中触发 onCloseEditor 不提前关闭且不阻断关闭；保存完成关闭后 doneEditing 尾随 onCloseEditor 不穿透
        saveCalls = 0;
        final saveGate = Completer<void>();
        final savingFuture = openDetailImageEditor(
          detailCtx,
          file: srcImage,
          onSave: (_) async {
            saveCalls++;
            await saveGate.future;
          },
        );
        final editorSaving = await waitEditorReady();
        final savingDone = editorSaving.callbacks.onImageEditingComplete!(
          Uint8List.fromList(pngBytes),
        );
        await tester.pump();
        expect(saveCalls, 1);

        editorSaving.callbacks.onCloseEditor!(EditorMode.main);
        await tester.pump();
        expect(find.byType(ProImageEditor), findsOneWidget);

        saveGate.complete();
        await tester.runAsync(() => savingDone);
        await tester.pump();
        editorSaving.callbacks.onCloseEditor!(EditorMode.main);
        await pumpEditorClosed(savingFuture);
        expect(find.byType(ProImageEditor), findsNothing);
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);

        // 4) 兼容 DET-03：首次保存抛异常后 isSaving 复位，二次保存成功关闭后再调用 onCloseEditor 仍不穿透
        saveCalls = 0;
        var failOnce = true;
        final retryFuture = openDetailImageEditor(
          detailCtx,
          file: srcImage,
          onSave: (_) async {
            saveCalls++;
            if (failOnce) {
              failOnce = false;
              throw StateError('mock save error');
            }
          },
        );
        final editorRetry = await waitEditorReady();
        final onCompleteRetry = editorRetry.callbacks.onImageEditingComplete!;
        await expectLater(
          onCompleteRetry(Uint8List.fromList(pngBytes)),
          throwsStateError,
        );
        await tester.pump();
        expect(saveCalls, 1);
        expect(find.byType(ProImageEditor), findsOneWidget);

        await expectLater(
          onCompleteRetry(Uint8List.fromList(pngBytes)),
          completes,
        );
        await tester.pump();
        editorRetry.callbacks.onCloseEditor!(EditorMode.main);
        await pumpEditorClosed(retryFuture);
        expect(saveCalls, 2);
        expect(find.byType(ProImageEditor), findsNothing);
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets('R22-S6-01 子编辑器取消返回主编辑器及同帧连点不穿透且后续仍可连续切换或关闭主编辑器',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      late File srcImage;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r22_s6_01_');
        realIsar = await _openTestIsar(
          tempDir,
          'r22_s6_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        srcImage = File(p.join(tempDir.path, 'editor_sub_sample.png'))
          ..writeAsBytesSync(pngBytes);
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: '子编辑器闭合回归道具',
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
          layer.grenades.add(grenade);
          layer.grenades.saveSync();
        });
        grenadeId = grenade.id;
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (rootCtx) => ElevatedButton(
                    onPressed: () {
                      Navigator.of(rootCtx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => GrenadeDetailScreen(
                            grenadeId: grenadeId,
                            isEditing: true,
                          ),
                        ),
                      );
                    },
                    child: const Text('打开详情页'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开详情页'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(TextField).evaluate().isNotEmpty) break;
        }
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);
        final detailCtx = tester.element(find.byType(GrenadeDetailScreen));

        Future<void> waitUntilFound(Finder finder) async {
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (finder.evaluate().isNotEmpty) break;
          }
          expect(finder, findsOneWidget);
        }

        Future<void> pumpRoutePopped() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump(const Duration(milliseconds: 400));
        }

        var saveCalls = 0;
        final editorFuture = openDetailImageEditor(
          detailCtx,
          file: srcImage,
          onSave: (_) async {
            saveCalls++;
          },
        );
        await waitUntilFound(find.byTooltip('滤镜'));
        await waitUntilFound(find.byTooltip('画笔'));
        await pumpRoutePopped();

        // 1) 打开滤镜子编辑器并单击取消按钮，正常退回主编辑器且不置位主编辑器闭合锁
        await tester.ensureVisible(find.byTooltip('滤镜'));
        await tester.pump();
        await tester.tap(find.byTooltip('滤镜'));
        await waitUntilFound(
          find.descendant(
            of: find.byType(FilterEditor),
            matching: find.byTooltip('取消'),
          ),
        );
        await pumpRoutePopped();
        await tester.tap(
          find.descendant(
            of: find.byType(FilterEditor),
            matching: find.byTooltip('取消'),
          ),
        );
        await pumpRoutePopped();
        expect(find.byType(FilterEditor), findsNothing);
        expect(find.byType(ProImageEditor), findsOneWidget);
        expect(
          find.byType(GrenadeDetailScreen, skipOffstage: false),
          findsOneWidget,
        );

        // 2) 连续再打开画笔子编辑器，同帧连点两次取消按钮仅关闭画笔子编辑器，不穿透主编辑器
        await tester.ensureVisible(find.byTooltip('画笔'));
        await tester.pump();
        await tester.tap(find.byTooltip('画笔'));
        final paintCancelFinder = find.descendant(
          of: find.byType(PaintEditor),
          matching: find.byTooltip('取消'),
        );
        await waitUntilFound(paintCancelFinder);
        await pumpRoutePopped();
        final paintCancelBtn = tester.widget<IconButton>(
          find.ancestor(
            of: paintCancelFinder,
            matching: find.byType(IconButton),
          ),
        );
        paintCancelBtn.onPressed!();
        paintCancelBtn.onPressed!();
        await pumpRoutePopped();
        expect(find.byType(PaintEditor), findsNothing);
        expect(find.byType(ProImageEditor), findsOneWidget);
        expect(
          find.byType(GrenadeDetailScreen, skipOffstage: false),
          findsOneWidget,
        );

        // 3) 回到主编辑器后仍可正常通过主编辑器取消按钮关闭，且不穿透底层 GrenadeDetailScreen
        final mainCancelBtn = tester.widget<IconButton>(
          find.ancestor(
            of: find.descendant(
              of: find.byType(ProImageEditor),
              matching: find.byTooltip('取消'),
            ),
            matching: find.byType(IconButton),
          ),
        );
        mainCancelBtn.onPressed!();
        await pumpRoutePopped();
        await editorFuture;
        expect(saveCalls, 0);
        expect(find.byType(ProImageEditor), findsNothing);
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() => realIsar.writeTxn(() async {}));
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });
  });

  group('R24-S6 Isar 关库安全回归', () {
    testWidgets('R24-S6-01 editDetailStepImage 在入口关库、保存前关库与事务关库时均安全中止且不留残留文件',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      late Directory tempDir;
      late Isar closedIsar;
      late Isar preSaveIsar;
      late Isar gateRealIsar;
      late Grenade g1;
      late Grenade g2;
      late Grenade g3;
      late StepMedia m1;
      late StepMedia m2;
      late StepMedia m3;
      late String origPath;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r24_s6_01_');
        origPath = p.join(tempDir.path, 'orig_r24_step.png');
        await File(origPath).writeAsBytes(pngBytes);

        Future<(Isar, Grenade, StepMedia)> seedDb(String name) async {
          final db = await _openTestIsar(tempDir, name);
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final grenade = Grenade(
            title: 'R24编图雷_$name',
            type: GrenadeType.smoke,
            team: TeamType.all,
            xRatio: 0.3,
            yRatio: 0.3,
          );
          final step = GrenadeStep(title: '步骤', description: '', stepIndex: 0);
          final media = StepMedia(localPath: origPath, type: MediaType.image);
          db.writeTxnSync(() {
            db.gameMaps.putSync(map);
            db.mapLayers.putSync(layer);
            layer.map.value = map;
            layer.map.saveSync();
            map.layers.add(layer);
            map.layers.saveSync();
            db.grenades.putSync(grenade);
            grenade.layer.value = layer;
            grenade.layer.saveSync();
            db.grenadeSteps.putSync(step);
            step.grenade.value = grenade;
            step.grenade.saveSync();
            grenade.steps.add(step);
            grenade.steps.saveSync();
            db.stepMedias.putSync(media);
            media.step.value = step;
            media.step.saveSync();
            step.medias.add(media);
            step.medias.saveSync();
          });
          return (db, grenade, media);
        }

        final ts = DateTime.now().microsecondsSinceEpoch;
        (closedIsar, g1, m1) = await seedDb('r24_s6_closed_$ts');
        await closedIsar.close();
        (preSaveIsar, g2, m2) = await seedDb('r24_s6_presave_$ts');
        (gateRealIsar, g3, m3) = await seedDb('r24_s6_gate_$ts');
      });

      final gateEntered = Completer<void>();
      final gateRelease = Completer<void>();
      final gateIsar = _DetailGateWriteTxnIsar(
        gateRealIsar,
        onWriteTxn: () async {
          if (!gateEntered.isCompleted) gateEntered.complete();
          await gateRelease.future;
        },
      );

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      List<File> tempJpgs() => tempDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.toLowerCase().endsWith('.jpg'))
          .toList();

      var committedCalls = 0;
      late BuildContext hostCtx;
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Builder(
              builder: (ctx) {
                hostCtx = ctx;
                return const Scaffold(body: SizedBox.shrink());
              },
            ),
          ),
        );
        await tester.pump();

        // 1) 入口已关库直接返回 false 且不打开编辑器
        final closedRes = await editDetailStepImage(
          hostCtx,
          isar: closedIsar,
          grenade: g1,
          media: m1,
          onCommitted: () async => committedCalls++,
        );
        expect(closedRes, isFalse);
        expect(find.byType(ProImageEditor), findsNothing);
        expect(tempJpgs(), isEmpty);

        // 2) 编辑器打开后、落盘写文件前关库，onSave 安全返回且不留新文件
        var preSaveDone = false;
        bool? preSaveResult;
        unawaited(
          editDetailStepImage(
            hostCtx,
            isar: preSaveIsar,
            grenade: g2,
            media: m2,
            onCommitted: () async => committedCalls++,
          ).then((value) {
            preSaveResult = value;
            preSaveDone = true;
          }),
        );
        for (var i = 0; i < 50; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.byIcon(Icons.done).evaluate().isNotEmpty) break;
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.byIcon(Icons.done), findsOneWidget);

        await tester.runAsync(() => preSaveIsar.close());
        await tester.tap(find.byIcon(Icons.done));
        await tester.pump();
        for (var i = 0; i < 60 && !preSaveDone; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(preSaveDone, isTrue);
        expect(preSaveResult, isFalse);
        expect(m2.localPath, origPath);
        expect(tempJpgs(), isEmpty);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));

        // 3) 写入新图后进入 writeTxn 阶段关库，回滚 localPath 并删除新创建的临时图且不抛 IsarError
        var gateDone = false;
        bool? gateResult;
        unawaited(
          editDetailStepImage(
            hostCtx,
            isar: gateIsar,
            grenade: g3,
            media: m3,
            onCommitted: () async => committedCalls++,
          ).then((value) {
            gateResult = value;
            gateDone = true;
          }),
        );
        for (var i = 0; i < 50; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.byIcon(Icons.done).evaluate().isNotEmpty) break;
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.byIcon(Icons.done));
        await tester.pump();
        for (var i = 0; i < 60 && !gateEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(gateEntered.isCompleted, isTrue);
        expect(tempJpgs().length, 1);

        await tester.runAsync(() => gateRealIsar.close());
        gateRelease.complete();

        for (var i = 0; i < 60 && !gateDone; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(gateDone, isTrue);
        expect(gateResult, isFalse);
        expect(committedCalls, 0);
        expect(m3.localPath, origPath);
        expect(File(origPath).existsSync(), isTrue);
        expect(tempJpgs(), isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        if (!gateRelease.isCompleted) gateRelease.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          for (final db in [closedIsar, preSaveIsar, gateRealIsar]) {
            if (db.isOpen) {
              await db.close(deleteFromDisk: false);
            }
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets('R24-S6-02 GrenadeDetailScreen 关库态初始化及加载后关库重建与交互安全不崩溃',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar closedIsar;
      late Isar detailIsar;
      late int detailGrenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r24_s6_02_');
        final ts = DateTime.now().microsecondsSinceEpoch;
        closedIsar = await _openTestIsar(tempDir, 'r24_closed_ui_$ts');
        await closedIsar.close();

        detailIsar = await _openTestIsar(tempDir, 'r24_detail_ui_$ts');
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: 'R24详情关库测试雷',
          type: GrenadeType.smoke,
          team: TeamType.ct,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        final step = GrenadeStep(title: '步骤一', description: '站位', stepIndex: 0);
        detailIsar.writeTxnSync(() {
          detailIsar.gameMaps.putSync(map);
          detailIsar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          detailIsar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
          detailIsar.grenadeSteps.putSync(step);
          step.grenade.value = grenade;
          step.grenade.saveSync();
          grenade.steps.add(step);
          grenade.steps.saveSync();
        });
        detailGrenadeId = grenade.id;
      });

      try {
        // 1) 关库态直接打开 GrenadeDetailScreen 安全展示兜底页不抛 IsarError
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(closedIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                grenadeId: detailGrenadeId,
                isEditing: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('道具不存在或已被删除'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 2) GrenadeDetailScreen 正常加载后关库：重建、收藏、删除与添加步骤均安全中止
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(detailIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                grenadeId: detailGrenadeId,
                isEditing: true,
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('步骤一').evaluate().isNotEmpty) break;
        }
        expect(find.text('步骤一'), findsWidgets);
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        await tester.runAsync(() => detailIsar.writeTxn(() async {}));

        await tester.runAsync(() => detailIsar.close());
        tester.view.physicalSize = const Size(960, 720);
        await tester.pump();
        expect(tester.takeException(), isNull);

        await tester.tap(find.byIcon(Icons.star_border));
        await tester.pump();
        await tester.tap(find.byIcon(Icons.delete_outline));
        await tester.pump();
        await tester.tap(find.text('添加步骤'));
        await tester.pump();
        expect(find.text('确认删除'), findsNothing);
        expect(find.text('选择收藏夹'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          for (final db in [closedIsar, detailIsar]) {
            if (db.isOpen) {
              await db.close(deleteFromDisk: false);
            }
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets('R24-S6-03 GrenadeSelectDeleteScreen 关库态加载与确认删除后关库安全中止不崩溃',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar closedIsar;
      late Isar deleteIsar;
      late GameMap deleteMap;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r24_s6_03_');
        final ts = DateTime.now().microsecondsSinceEpoch;
        closedIsar = await _openTestIsar(tempDir, 'r24_closed_del_$ts');
        await closedIsar.close();

        deleteIsar = await _openTestIsar(tempDir, 'r24_delete_ui_$ts');
        deleteMap = GameMap(name: 'Inferno', backgroundPath: '');
        final delLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final delGrenade = Grenade(
          title: 'R24批量删关库雷',
          type: GrenadeType.smoke,
          xRatio: 0.5,
          yRatio: 0.5,
        );
        deleteIsar.writeTxnSync(() {
          deleteIsar.gameMaps.putSync(deleteMap);
          deleteIsar.mapLayers.putSync(delLayer);
          delLayer.map.value = deleteMap;
          delLayer.map.saveSync();
          deleteMap.layers.add(delLayer);
          deleteMap.layers.saveSync();
          deleteIsar.grenades.putSync(delGrenade);
          delGrenade.layer.value = delLayer;
          delGrenade.layer.saveSync();
          delLayer.grenades.add(delGrenade);
          delLayer.grenades.saveSync();
        });
      });

      try {
        // 1) 关库态直接打开 GrenadeSelectDeleteScreen 不抛 IsarError
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(closedIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: const GrenadeSelectDeleteScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(GrenadeSelectDeleteScreen), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 2) 弹出删除确认后关库，点击删除安全中止且不推入进度弹窗
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(deleteIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: const GrenadeSelectDeleteScreen(),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          final dropdownFinder = find.byType(DropdownButton<GameMap>);
          if (dropdownFinder.evaluate().isNotEmpty) {
            final btn = tester.widget<DropdownButton<GameMap>>(dropdownFinder);
            if (btn.items != null && btn.items!.isNotEmpty) break;
          }
        }
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text(deleteMap.name).last);
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('R24批量删关库雷').evaluate().isNotEmpty) break;
        }
        await tester.tap(find.text('R24批量删关库雷'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除选中 (1)'));
        await tester.pumpAndSettle();
        expect(find.text('确认删除'), findsOneWidget);

        await tester.runAsync(() => deleteIsar.close());
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        expect(find.text('正在删除...'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          for (final db in [closedIsar, deleteIsar]) {
            if (db.isOpen) {
              await db.close(deleteFromDisk: false);
            }
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });
  });

  group('R36-S6 详情媒体预校验、链接白名单与剪贴板异常回归', () {
    testWidgets('R36-S6-01 图库选图、剪贴板取图与编辑步骤图片在推入编辑器前预校验解码并清理临时文件',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final validPngBytes = Uint8List.fromList(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        ),
      );
      final prevDesktopOverride = SettingsService.debugIsDesktopOverride;
      final prevPicker = ImagePickerPlatform.instance;
      const pasteChannel = MethodChannel('pasteboard');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');

      late Directory tempDir;
      late Directory clipTempDir;
      late File brokenImg;
      late File emptyImg;
      late File validImg;
      late Isar realIsar;
      late Grenade grenade;
      late StepMedia brokenMedia;
      late StepMedia validMedia;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r36_s6_01_');
        clipTempDir = Directory(p.join(tempDir.path, 'clip_temp'));
        await clipTempDir.create(recursive: true);
        brokenImg = File(p.join(tempDir.path, 'broken.png'));
        await brokenImg.writeAsString('not-a-valid-png');
        emptyImg = File(p.join(tempDir.path, 'empty.png'));
        await emptyImg.writeAsBytes(const <int>[]);
        validImg = File(p.join(tempDir.path, 'valid.png'));
        await validImg.writeAsBytes(validPngBytes);

        realIsar = await _openTestIsar(
          tempDir,
          'r36_s6_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: 'R36预校验雷',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        final step = GrenadeStep(title: '步骤', description: '', stepIndex: 0);
        brokenMedia =
            StepMedia(localPath: brokenImg.path, type: MediaType.image);
        validMedia = StepMedia(localPath: validImg.path, type: MediaType.image);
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
          await realIsar.grenadeSteps.put(step);
          step.grenade.value = grenade;
          await step.grenade.save();
          grenade.steps.add(step);
          await grenade.steps.save();
          await realIsar.stepMedias.put(brokenMedia);
          await realIsar.stepMedias.put(validMedia);
          brokenMedia.step.value = step;
          validMedia.step.value = step;
          await brokenMedia.step.save();
          await validMedia.step.save();
          step.medias.addAll([brokenMedia, validMedia]);
          await step.medias.save();
        });
      });

      String? pickedImagePath;
      Uint8List? clipboardImageBytes;
      List<String> clipboardFiles = const <String>[];
      ImagePickerPlatform.instance = _DetailFakeImagePickerPlatform(
        onPickImage: () async {
          final path = pickedImagePath;
          return path == null ? null : XFile(path);
        },
      );
      SettingsService.debugIsDesktopOverride = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pasteChannel, (call) async {
        if (call.method == 'image') {
          final bytes = clipboardImageBytes;
          if (bytes == null) return null;
          if (Platform.isWindows) {
            final pbFile = File(
              p.join(
                tempDir.path,
                '_pb_img_${DateTime.now().microsecondsSinceEpoch}.png',
              ),
            );
            await pbFile.writeAsBytes(bytes);
            return pbFile.path;
          }
          return bytes;
        }
        if (call.method == 'files') return clipboardFiles;
        return null;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async {
        return clipTempDir.path;
      });

      addTearDown(() async {
        SettingsService.debugIsDesktopOverride = prevDesktopOverride;
        ImagePickerPlatform.instance = prevPicker;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pasteChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await tester.pumpWidget(const SizedBox.shrink());
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      });

      final navObserver = _DetailCountingNavigatorObserver();
      late BuildContext hostCtx;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          navigatorObservers: [navObserver],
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

      // 1) 图库选图遇到损坏、空文件或缺失文件均拦截并提示，不推入编辑器且不删原文件
      for (final badPath in [
        brokenImg.path,
        emptyImg.path,
        p.join(tempDir.path, 'missing.png'),
      ]) {
        pickedImagePath = badPath;
        final res = await tester.runAsync(
          () => pickAndProcessDetailMedia(
            hostCtx,
            dataPath: tempDir.path,
            isImage: true,
          ),
        );
        await tester.pump();
        expect(res, isNull);
        expect(navObserver.pushedCount, 0);
        expect(find.byType(ProImageEditor), findsNothing);
        expect(find.textContaining('图片文件无效或已损坏'), findsOneWidget);
        ScaffoldMessenger.of(hostCtx).clearSnackBars();
        await tester.pump();
      }
      expect(await tester.runAsync(() => brokenImg.exists()), isTrue);
      expect(await tester.runAsync(() => emptyImg.exists()), isTrue);

      // 2) processImageFromClipboard 字节损坏时提示并清理临时文件，不推入编辑器
      clipboardImageBytes = Uint8List.fromList([1, 2, 3, 4]);
      clipboardFiles = const <String>[];
      final badClipImgRes = await tester.runAsync(
        () => processImageFromClipboard(hostCtx, tempDir.path),
      );
      await tester.pump();
      expect(badClipImgRes, isNull);
      expect(navObserver.pushedCount, 0);
      expect(find.byType(ProImageEditor), findsNothing);
      expect(find.textContaining('图片文件无效或已损坏'), findsOneWidget);
      final leftClipTemps = await tester.runAsync(
        () async => clipTempDir.list().toList(),
      );
      expect(leftClipTemps, isEmpty);
      ScaffoldMessenger.of(hostCtx).clearSnackBars();
      await tester.pump();

      // 3) processImageFromClipboard 文件列表指向损坏图时不推入编辑器且保留原文件
      clipboardImageBytes = null;
      clipboardFiles = [brokenImg.path];
      final badClipFileRes = await tester.runAsync(
        () => processImageFromClipboard(hostCtx, tempDir.path),
      );
      await tester.pump();
      expect(badClipFileRes, isNull);
      expect(navObserver.pushedCount, 0);
      expect(find.byType(ProImageEditor), findsNothing);
      expect(find.textContaining('图片文件无效或已损坏'), findsOneWidget);
      expect(await tester.runAsync(() => brokenImg.exists()), isTrue);
      ScaffoldMessenger.of(hostCtx).clearSnackBars();
      await tester.pump();

      // 4) editDetailStepImage 遇到损坏或缺失步骤图时拦截并提示，不推入编辑器
      var committedCalls = 0;
      final badEditRes = await tester.runAsync(
        () => editDetailStepImage(
          hostCtx,
          isar: realIsar,
          grenade: grenade,
          media: brokenMedia,
          onCommitted: () async => committedCalls++,
        ),
      );
      await tester.pump();
      expect(badEditRes, isFalse);
      expect(committedCalls, 0);
      expect(navObserver.pushedCount, 0);
      expect(find.byType(ProImageEditor), findsNothing);
      expect(find.textContaining('图片文件无效或已损坏'), findsOneWidget);
      ScaffoldMessenger.of(hostCtx).clearSnackBars();
      await tester.pump();

      // 5) 最小合法 1x1 PNG 正常通过预校验并成功推入编辑器
      pickedImagePath = validImg.path;
      var validPickDone = false;
      String? validPickResult = 'sentinel';
      unawaited(
        pickAndProcessDetailMedia(
          hostCtx,
          dataPath: tempDir.path,
          isImage: true,
        ).then((value) {
          validPickResult = value;
          validPickDone = true;
        }),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
        if (find.byType(ProImageEditor).evaluate().isNotEmpty &&
            find.byTooltip('取消').evaluate().isNotEmpty) {
          break;
        }
      }
      expect(navObserver.pushedCount, 1);
      expect(find.byType(ProImageEditor), findsOneWidget);
      await tester.tap(find.byTooltip('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      for (var i = 0; i < 40 && !validPickDone; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(validPickDone, isTrue);
      expect(validPickResult, isNull);
      expect(find.byType(ProImageEditor), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'R36-S6-02 GrenadeDetailFooter._launchSourceUrl 仅放行 http/https 且拒绝对非网页 URI 发起跳转',
        (tester) async {
      final prevLauncher = UrlLauncherPlatform.instance;
      final fakeLauncher = _DetailFakeUrlLauncherPlatform();
      UrlLauncherPlatform.instance = fakeLauncher;
      addTearDown(() {
        UrlLauncherPlatform.instance = prevLauncher;
      });

      final blockedUrls = <String>[
        'file:///C:/Windows/System32/calc.exe',
        'smb://192.168.1.10/share/payload.exe',
        'ms-msdt:/id PCWDiagnostic',
        'http://',
        'https:///only-path',
      ];
      for (final badUrl in blockedUrls) {
        final grenade = Grenade(
          title: '链接测试雷',
          type: GrenadeType.smoke,
          xRatio: 0.5,
          yRatio: 0.5,
        )..sourceUrl = badUrl;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: GrenadeDetailFooter(
                grenade: grenade,
                isEditing: false,
                onEditAuthor: () {},
                onEditSource: () {},
              ),
            ),
          ),
        );
        await tester.tap(find.textContaining('出处:'));
        await tester.pump();
        expect(fakeLauncher.launchedUrls, isEmpty);
        expect(find.text('仅支持打开 http 或 https 网页链接'), findsOneWidget);
      }

      final allowedUrls = <String>[
        'https://example.com/lineup?id=1',
        'HTTP://example.org/guide',
      ];
      for (final goodUrl in allowedUrls) {
        final grenade = Grenade(
          title: '合法链接雷',
          type: GrenadeType.smoke,
          xRatio: 0.5,
          yRatio: 0.5,
        )..sourceUrl = goodUrl;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: GrenadeDetailFooter(
                grenade: grenade,
                isEditing: false,
                onEditAuthor: () {},
                onEditSource: () {},
              ),
            ),
          ),
        );
        await tester.tap(find.textContaining('出处:'));
        await tester.pump();
      }
      expect(fakeLauncher.launchedUrls, [
        'https://example.com/lineup?id=1',
        'http://example.org/guide',
      ]);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'R36-S6-03 processImageFromClipboard 与 processVideoFromClipboard 捕获平台/IO 异常并清理临时文件',
        (tester) async {
      final validPngBytes = Uint8List.fromList(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        ),
      );
      const pasteChannel = MethodChannel('pasteboard');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');

      late Directory tempDir;
      late Directory clipTempDir;
      late File blockingFile;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r36_s6_03_');
        clipTempDir = Directory(p.join(tempDir.path, 'clip_temp'));
        await clipTempDir.create(recursive: true);
        blockingFile = File(p.join(tempDir.path, 'not_a_dir'));
        await blockingFile.writeAsString('occupy');
      });

      Future<Object?> Function(MethodCall call)? pasteHandler;
      String? tempPathOverride;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        pasteChannel,
        (call) async => pasteHandler?.call(call),
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        pathChannel,
        (call) async => tempPathOverride ?? clipTempDir.path,
      );

      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pasteChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      });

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

      // 1) Pasteboard.image 抛出 PlatformException
      pasteHandler = (call) async {
        if (call.method == 'image') {
          throw PlatformException(code: 'CLIPBOARD_LOCKED', message: '剪贴板被占用');
        }
        return null;
      };
      final imgErr1 = await tester.runAsync(
        () => processImageFromClipboard(hostCtx, tempDir.path),
      );
      await tester.pump();
      expect(imgErr1, isNull);
      expect(find.textContaining('读取剪切板图片失败'), findsOneWidget);
      ScaffoldMessenger.of(hostCtx).clearSnackBars();
      await tester.pump();

      // 2) Pasteboard.files 在取图分支抛出 PlatformException
      pasteHandler = (call) async {
        if (call.method == 'image') return null;
        if (call.method == 'files') {
          throw PlatformException(code: 'IO_BUSY', message: '读取文件列表失败');
        }
        return null;
      };
      final imgErr2 = await tester.runAsync(
        () => processImageFromClipboard(hostCtx, tempDir.path),
      );
      await tester.pump();
      expect(imgErr2, isNull);
      expect(find.textContaining('读取剪切板图片失败'), findsOneWidget);
      ScaffoldMessenger.of(hostCtx).clearSnackBars();
      await tester.pump();

      // 3) 写入临时图片文件抛出 FileSystemException 时提示并保证不留残留文件
      tempPathOverride = blockingFile.path;
      pasteHandler = (call) async {
        if (call.method == 'image') {
          if (Platform.isWindows) {
            final pbFile = File(
              p.join(
                tempDir.path,
                '_pb_valid_${DateTime.now().microsecondsSinceEpoch}.png',
              ),
            );
            await pbFile.writeAsBytes(validPngBytes);
            return pbFile.path;
          }
          return validPngBytes;
        }
        return null;
      };
      final imgErr3 = await tester.runAsync(
        () => processImageFromClipboard(hostCtx, tempDir.path),
      );
      await tester.pump();
      expect(imgErr3, isNull);
      expect(find.textContaining('读取剪切板图片失败'), findsOneWidget);
      expect(await tester.runAsync(() => clipTempDir.list().toList()), isEmpty);
      tempPathOverride = null;
      ScaffoldMessenger.of(hostCtx).clearSnackBars();
      await tester.pump();

      // 4) processVideoFromClipboard 在 Pasteboard.files 抛出 PlatformException 时提示并返回 null
      pasteHandler = (call) async {
        if (call.method == 'files') {
          throw PlatformException(
              code: 'CLIPBOARD_LOCKED', message: '视频剪贴板不可用');
        }
        return null;
      };
      final vidErr1 = await tester.runAsync(
        () => processVideoFromClipboard(hostCtx, tempDir.path),
      );
      await tester.pump();
      expect(vidErr1, isNull);
      expect(find.textContaining('读取剪切板视频失败'), findsOneWidget);
      ScaffoldMessenger.of(hostCtx).clearSnackBars();
      await tester.pump();

      // 5) 页面卸载后 (!mounted) 发生平台异常也不崩溃且不抛未捕获异常
      final unmountedGate = Completer<void>();
      pasteHandler = (call) async {
        await unmountedGate.future;
        throw PlatformException(code: 'LOCKED', message: 'late error');
      };
      final lateImgFuture = processImageFromClipboard(hostCtx, tempDir.path);
      final lateVidFuture = processVideoFromClipboard(hostCtx, tempDir.path);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      unmountedGate.complete();
      expect(await tester.runAsync(() => lateImgFuture), isNull);
      expect(await tester.runAsync(() => lateVidFuture), isNull);
      expect(tester.takeException(), isNull);
    });
  });

  group('R37-C4-01 详情页媒体路由互斥与编辑取消守卫回归', () {
    testWidgets(
        'C4-01-1 GrenadeDetailScreen 多步并发编图、选图互斥及未保存返回弹窗不叠压多个 ProImageEditor',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final pngBytes = Uint8List.fromList(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        ),
      );
      final prevDesktopOverride = SettingsService.debugIsDesktopOverride;
      final prevPicker = ImagePickerPlatform.instance;

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      late File img1;
      late File img2;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r37_c4_01_1_');
        realIsar = await _openTestIsar(
          tempDir,
          'r37_c4_01_1_${DateTime.now().microsecondsSinceEpoch}',
        );
        img1 = File(p.join(tempDir.path, 'step1.png'))
          ..writeAsBytesSync(pngBytes);
        img2 = File(p.join(tempDir.path, 'step2.png'))
          ..writeAsBytesSync(pngBytes);
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: '多步并发互斥测试雷',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        final step1 = GrenadeStep(title: '步骤一', description: '', stepIndex: 0);
        final step2 = GrenadeStep(title: '步骤二', description: '', stepIndex: 1);
        final media1 = StepMedia(localPath: img1.path, type: MediaType.image);
        final media2 = StepMedia(localPath: img2.path, type: MediaType.image);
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
          layer.grenades.add(grenade);
          await layer.grenades.save();
          await realIsar.grenadeSteps.putAll([step1, step2]);
          step1.grenade.value = grenade;
          step2.grenade.value = grenade;
          await step1.grenade.save();
          await step2.grenade.save();
          grenade.steps.addAll([step1, step2]);
          await grenade.steps.save();
          await realIsar.stepMedias.putAll([media1, media2]);
          media1.step.value = step1;
          media2.step.value = step2;
          await media1.step.save();
          await media2.step.save();
          step1.medias.add(media1);
          step2.medias.add(media2);
          await step1.medias.save();
          await step2.medias.save();
        });
        grenadeId = grenade.id;
      });

      Completer<XFile?>? pickGate;
      SettingsService.debugIsDesktopOverride = false;
      ImagePickerPlatform.instance = _DetailFakeImagePickerPlatform(
        onPickImage: () async {
          final currentGate = pickGate;
          if (currentGate != null) {
            return currentGate.future;
          }
          return null;
        },
      );

      addTearDown(() async {
        SettingsService.debugIsDesktopOverride = prevDesktopOverride;
        ImagePickerPlatform.instance = prevPicker;
        await tester.pumpWidget(const SizedBox.shrink());
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      });

      final navObserver = _DetailCountingNavigatorObserver();
      late BuildContext rootCtx;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            navigatorObservers: [navObserver],
            home: Scaffold(
              body: Builder(
                builder: (ctx) {
                  rootCtx = ctx;
                  return ElevatedButton(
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
                    child: const Text('打开详情页'),
                  );
                },
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开详情页'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.byType(GrenadeStepCard).evaluate().length == 2) break;
      }
      expect(find.byType(GrenadeDetailScreen), findsOneWidget);
      final pushesBeforeActions = navObserver.pushedCount;

      final editImageIcons = find.byWidgetPredicate(
        (w) => w is Icon && w.icon == Icons.edit && w.size == 14,
      );
      expect(editImageIcons, findsNWidgets(2));

      // 1) 同帧连点步骤一与步骤二编辑图片按钮，页面级互斥锁仅允许推入 1 个 ProImageEditor
      await tester.tap(editImageIcons.at(0));
      await tester.tap(editImageIcons.at(1));
      await tester.pump();
      for (var i = 0; i < 50; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
        if (find.byType(ProImageEditor).evaluate().isNotEmpty &&
            find.byTooltip('取消').evaluate().isNotEmpty) {
          break;
        }
      }
      expect(navObserver.pushedCount, pushesBeforeActions + 1);
      expect(find.byType(ProImageEditor), findsOneWidget);

      await tester.tap(find.byTooltip('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(ProImageEditor), findsNothing);
      expect(find.byType(GrenadeDetailScreen), findsOneWidget);

      // 2) 图片解码异步挂起期间，若选图锁定或弹出未保存返回弹窗使详情页失去 isCurrent，阻止推入 ProImageEditor
      pickGate = Completer<XFile?>();
      final addImageBtns = find.byTooltip('追加图片');
      expect(addImageBtns, findsNWidgets(2));
      await tester.tap(addImageBtns.first);
      await tester.pump();
      // 选图挂起中点击步骤二编图按钮应被页面级互斥锁拦截
      await tester.tap(editImageIcons.at(1));
      await tester.pump();
      expect(navObserver.pushedCount, pushesBeforeActions + 1);
      expect(find.byType(ProImageEditor), findsNothing);

      pickGate.complete(null);
      pickGate = null;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();

      // 修改标题后先触发编图，再立刻触发返回弹出未保存提示，验证解码完成也不叠压 ProImageEditor
      await tester.enterText(find.byType(TextField).first, '标题已改动');
      await tester.pump();
      final detailStateCtx = tester.element(find.byType(GrenadeDetailScreen));
      await tester.tap(editImageIcons.at(0));
      unawaited(Navigator.maybePop(detailStateCtx));
      await tester.pump();
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('继续编辑').evaluate().isNotEmpty) break;
      }
      expect(find.text('继续编辑'), findsOneWidget);
      expect(find.byType(ProImageEditor), findsNothing);

      await tester.tap(find.text('继续编辑'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(ProImageEditor), findsNothing);
      expect(find.byType(GrenadeDetailScreen), findsOneWidget);
      expect(rootCtx.mounted, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('C4-01-2 GrenadeDetailScreen 编辑图片异步校验期间并发删库与非顶层调用均中止推入残余编辑器',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final pngBytes = Uint8List.fromList(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        ),
      );

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      late Grenade grenade;
      late StepMedia media;
      late File imgFile;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r37_c4_01_2_');
        realIsar = await _openTestIsar(
          tempDir,
          'r37_c4_01_2_${DateTime.now().microsecondsSinceEpoch}',
        );
        imgFile = File(p.join(tempDir.path, 'del_race.png'))
          ..writeAsBytesSync(pngBytes);
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '删库防穿透雷',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        final step = GrenadeStep(title: '步骤一', description: '', stepIndex: 0);
        media = StepMedia(localPath: imgFile.path, type: MediaType.image);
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
          layer.grenades.add(grenade);
          await layer.grenades.save();
          await realIsar.grenadeSteps.put(step);
          step.grenade.value = grenade;
          await step.grenade.save();
          grenade.steps.add(step);
          await grenade.steps.save();
          await realIsar.stepMedias.put(media);
          media.step.value = step;
          await media.step.save();
          step.medias.add(media);
          await step.medias.save();
        });
        grenadeId = grenade.id;
      });

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      });

      final navObserver = _DetailCountingNavigatorObserver();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            navigatorObservers: [navObserver],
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
                  child: const Text('打开详情页'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开详情页'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.byType(GrenadeStepCard).evaluate().isNotEmpty) break;
      }
      expect(find.byType(GrenadeDetailScreen), findsOneWidget);

      // 1) 点击编图后在异步校验阶段立即触发删库并确认，详情页退出后绝不穿透弹出残余 ProImageEditor
      final editImageIcon = find.byWidgetPredicate(
        (w) => w is Icon && w.icon == Icons.edit && w.size == 14,
      );
      await tester.tap(editImageIcon);
      await tester.tap(find.byIcon(Icons.delete_outline));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('确认删除'), findsOneWidget);

      await tester.tap(find.text('删除'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(GrenadeDetailScreen), findsNothing);
      expect(find.byType(ProImageEditor), findsNothing);

      // 2) 直接验证 editDetailStepImage 在非顶层路由（isCurrent == false）与 isCancelled 生效时拦截推入
      final rootCtx = tester.element(find.text('打开详情页'));
      unawaited(
        showDialog<void>(
          context: rootCtx,
          builder: (dlgCtx) => const AlertDialog(title: Text('上层遮挡弹窗')),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('上层遮挡弹窗'), findsOneWidget);

      final pushesBeforeBlocked = navObserver.pushedCount;
      final blockedByTopRoute = await tester.runAsync(
        () => editDetailStepImage(
          rootCtx,
          isar: realIsar,
          grenade: grenade,
          media: media,
          onCommitted: () async {},
        ),
      );
      await tester.pump();
      expect(blockedByTopRoute, isFalse);
      expect(navObserver.pushedCount, pushesBeforeBlocked);
      expect(find.byType(ProImageEditor), findsNothing);

      Navigator.of(rootCtx).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final blockedByCancelled = await tester.runAsync(
        () => editDetailStepImage(
          rootCtx,
          isar: realIsar,
          grenade: grenade,
          media: media,
          isCancelled: () => true,
          onCommitted: () async {},
        ),
      );
      await tester.pump();
      expect(blockedByCancelled, isFalse);
      expect(navObserver.pushedCount, pushesBeforeBlocked);
      expect(find.byType(ProImageEditor), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('R38-S6 详情页收藏与点位跳转并发路由守卫回归', () {
    testWidgets(
        'R38-S6-01-1 showFavoriteFolderPickerDialog 异步加载返回后若宿主已非顶层路由则放弃弹出',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late int mapId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r38_s6_01_1_');
        realIsar = await _openTestIsar(
          tempDir,
          'r38_s6_01_1_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
        });
        mapId = map.id;
      });

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      });

      Completer<void>? getFoldersGate;
      Completer<void>? createDefaultGate;
      final slowService = _SlowFavoriteFolderService(
        realIsar,
        onGetFolders: () async {
          final gate = getFoldersGate;
          if (gate != null && !gate.isCompleted) {
            await gate.future;
          }
        },
        onGetOrCreateDefault: () async {
          final gate = createDefaultGate;
          if (gate != null && !gate.isCompleted) {
            await gate.future;
          }
        },
      );

      final navObserver = _DetailCountingNavigatorObserver();
      int? dialogResult = -1;
      late BuildContext hostCtx;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          navigatorObservers: [navObserver],
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                hostCtx = ctx;
                return ElevatedButton(
                  onPressed: () async {
                    dialogResult = await showFavoriteFolderPickerDialog(
                      ctx,
                      folderService: slowService,
                      mapId: mapId,
                    );
                  },
                  child: const Text('打开收藏夹选择'),
                );
              },
            ),
          ),
        ),
      );

      // 1) 点确定创建默认夹异步挂起期间推入新页面，返回后不穿透叠压选择弹窗
      await tester.tap(find.text('打开收藏夹选择'));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (find.text('选择收藏夹').evaluate().isNotEmpty) break;
      }
      expect(find.text('选择收藏夹'), findsOneWidget);
      expect(
          find.text(FavoriteFolderService.defaultFolderName), findsOneWidget);

      createDefaultGate = Completer<void>();
      await tester.tap(find.text('确定'));
      await tester.pump();
      unawaited(
        Navigator.of(hostCtx).push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Center(child: Text('新推入页面'))),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('新推入页面'), findsOneWidget);
      final pushesAfterNewPage = navObserver.pushedCount;

      createDefaultGate.complete();
      createDefaultGate = null;
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (dialogResult == null && find.text('选择收藏夹').evaluate().isEmpty) {
          break;
        }
      }
      expect(dialogResult, isNull);
      expect(find.text('选择收藏夹'), findsNothing);
      expect(find.text('新推入页面'), findsOneWidget);
      expect(navObserver.pushedCount, pushesAfterNewPage);

      Navigator.of(hostCtx).pop();
      await tester.pumpAndSettle();
      expect(find.text('新推入页面'), findsNothing);

      // 2) getFoldersByMap 异步挂起期间弹出上层弹窗，返回后不穿透叠压在上方
      dialogResult = -1;
      getFoldersGate = Completer<void>();
      await tester.tap(find.text('打开收藏夹选择'));
      await tester.pump();
      unawaited(
        showDialog<void>(
          context: hostCtx,
          builder: (_) => const AlertDialog(title: Text('上层遮挡弹窗')),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('上层遮挡弹窗'), findsOneWidget);
      final pushesAfterOverlayDialog = navObserver.pushedCount;

      getFoldersGate.complete();
      getFoldersGate = null;
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (dialogResult == null) break;
      }
      expect(dialogResult, isNull);
      expect(find.text('选择收藏夹'), findsNothing);
      expect(find.text('上层遮挡弹窗'), findsOneWidget);
      expect(navObserver.pushedCount, pushesAfterOverlayDialog);

      Navigator.of(hostCtx).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'R38-S6-01-2 GrenadeDetailScreen 收藏操作与编辑/点位/退场返回互斥，且收藏弹窗内新建收藏夹可正常完成',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r38_s6_01_2_');
        realIsar = await _openTestIsar(
          tempDir,
          'r38_s6_01_2_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: '收藏互斥测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.35,
          yRatio: 0.45,
        )
          ..impactXRatio = 0.65
          ..impactYRatio = 0.55;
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
          layer.grenades.add(grenade);
          await layer.grenades.save();
        });
        grenadeId = grenade.id;
      });

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      });

      final navObserver = _DetailCountingNavigatorObserver();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            navigatorObservers: [navObserver],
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
                  child: const Text('打开详情页'),
                ),
              ),
            ),
          ),
        ),
      );

      Future<void> openDetail() async {
        await tester.tap(find.text('打开详情页'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
              find.byIcon(Icons.star_border).evaluate().isNotEmpty) {
            break;
          }
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);
      }

      await openDetail();

      // 1) 同帧先点星标再点修改爆点/添加步骤，互斥锁阻止叠压点位页或加步表单，且弹出收藏夹后可正常新建收藏夹
      await tester.tap(find.byIcon(Icons.star_border));
      await tester.tap(find.text('修改爆点'), warnIfMissed: false);
      await tester.tap(find.text('添加步骤'), warnIfMissed: false);
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('选择收藏夹').evaluate().isNotEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('选择收藏夹'), findsOneWidget);
      expect(find.byType(ImpactPointPickerScreen), findsNothing);
      expect(find.text('步骤标题'), findsNothing);

      // 收藏弹窗打开后自身遮挡详情页，此时点击新建收藏夹并创建不应被误判取消
      await tester.tap(find.text('新建收藏夹'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('输入收藏夹名称'), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, 'R38新建收藏夹');
      await tester.tap(find.text('创建'));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('输入收藏夹名称').evaluate().isEmpty &&
            find.text('R38新建收藏夹').evaluate().isNotEmpty) {
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('选择收藏夹'), findsOneWidget);
      expect(find.text('R38新建收藏夹'), findsOneWidget);

      await tester.tap(find.text('确定'));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.byIcon(Icons.star).evaluate().isNotEmpty) break;
      }
      expect(find.byIcon(Icons.star), findsOneWidget);

      // 取消收藏复原为未收藏状态
      await tester.tap(find.byIcon(Icons.star));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.byIcon(Icons.star_border).evaluate().isNotEmpty) break;
      }
      expect(find.byIcon(Icons.star_border), findsOneWidget);

      // 2) 添加步骤表单打开中（_isAddingStep）直接触发星标回调被互斥锁拦截
      await tester.tap(find.text('添加步骤'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('保存 (仅文字)'), findsOneWidget);
      final starBtnWhileAdding = tester.widget<IconButton>(
        find.ancestor(
          of: find.byIcon(Icons.star_border),
          matching: find.byType(IconButton),
        ),
      );
      starBtnWhileAdding.onPressed!();
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(find.text('选择收藏夹'), findsNothing);
      expect(find.text('保存 (仅文字)'), findsOneWidget);
      final detailCtx = tester.element(find.byType(GrenadeDetailScreen));
      Navigator.of(detailCtx).pop();
      await tester.pumpAndSettle();
      expect(find.text('保存 (仅文字)'), findsNothing);

      // 3) 修改标题后点星标并立刻触发返回，弹出未保存标题弹窗后绝不叠压选择收藏夹
      await tester.enterText(find.byType(TextField).first, '标题已改动');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.star_border));
      unawaited(Navigator.maybePop(detailCtx));
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('标题未保存').evaluate().isNotEmpty) break;
      }
      expect(find.text('标题未保存'), findsOneWidget);
      expect(find.text('选择收藏夹'), findsNothing);
      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(find.text('标题未保存'), findsNothing);
      expect(find.text('选择收藏夹'), findsNothing);

      // 4) 无标题改动退场动画期间（_isClosingPage）点星标后立刻返回，退出后绝不穿透残留弹窗
      await tester.tap(find.byTooltip('保存标题'));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('标题已更新').evaluate().isNotEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 800));
      expect(ModalRoute.of(detailCtx)?.isCurrent, isTrue);
      expect(find.text('选择收藏夹'), findsNothing);
      final pushesBeforePop = navObserver.pushedCount;
      await tester.tap(find.byIcon(Icons.star_border));
      unawaited(Navigator.maybePop(detailCtx));
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(GrenadeDetailScreen), findsNothing);
      expect(find.text('选择收藏夹'), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
      expect(navObserver.pushedCount, pushesBeforePop);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'R38-S6-02 _viewImpactPoint/_pickThrowPoint/_pickImpactPoint/_drawImpactArea 异步加载楼层后拦截退场与非顶层叠压',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int normalGrenadeId;
      late int throwModeGrenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r38_s6_02_');
        realIsar = await _openTestIsar(
          tempDir,
          'r38_s6_02_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final normalGrenade = Grenade(
          title: '点位守卫测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.35,
          yRatio: 0.45,
        )
          ..impactXRatio = 0.65
          ..impactYRatio = 0.55;
        final throwModeGrenade = Grenade(
          title: '投掷点守卫测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.65,
          yRatio: 0.55,
        )
          ..impactXRatio = 0.65
          ..impactYRatio = 0.55;
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.putAll([normalGrenade, throwModeGrenade]);
          normalGrenade.layer.value = layer;
          throwModeGrenade.layer.value = layer;
          await normalGrenade.layer.save();
          await throwModeGrenade.layer.save();
          layer.grenades.addAll([normalGrenade, throwModeGrenade]);
          await layer.grenades.save();
        });
        normalGrenadeId = normalGrenade.id;
        throwModeGrenadeId = throwModeGrenade.id;
      });

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      });

      final navObserver = _DetailCountingNavigatorObserver();
      late BuildContext homeCtx;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            navigatorObservers: [navObserver],
            home: Scaffold(
              body: Builder(
                builder: (ctx) {
                  homeCtx = ctx;
                  return const Center(child: Text('首页宿主'));
                },
              ),
            ),
          ),
        ),
      );

      Future<BuildContext> pushDetail({
        required int id,
        required bool isEditing,
        bool pickThrowPoint = false,
      }) async {
        unawaited(
          Navigator.of(homeCtx).push<void>(
            MaterialPageRoute<void>(
              builder: (_) => GrenadeDetailScreen(
                grenadeId: id,
                isEditing: isEditing,
                pickThrowPoint: pickThrowPoint,
              ),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(ImpactPointSectionCard).evaluate().isNotEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);
        return tester.element(find.byType(GrenadeDetailScreen));
      }

      Future<void> waitDetailClosed() async {
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(GrenadeDetailScreen), findsNothing);
      }

      // 1) _pickImpactPoint 与 _drawImpactArea 在未保存标题弹窗期间及无改动退场期间均不叠压目标页
      var detailCtx = await pushDetail(id: normalGrenadeId, isEditing: true);
      await tester.enterText(find.byType(TextField).first, '点位测试改动');
      await tester.pump();

      await tester.tap(find.text('修改爆点'));
      unawaited(Navigator.maybePop(detailCtx));
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('标题未保存').evaluate().isNotEmpty) break;
      }
      expect(find.text('标题未保存'), findsOneWidget);
      expect(find.byType(ImpactPointPickerScreen), findsNothing);
      await tester.tap(find.text('继续编辑'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(ImpactPointPickerScreen), findsNothing);

      await tester.tap(find.text('绘制爆点范围'));
      unawaited(Navigator.maybePop(detailCtx));
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('标题未保存').evaluate().isNotEmpty) break;
      }
      expect(find.text('标题未保存'), findsOneWidget);
      expect(find.byType(AreaDrawScreen), findsNothing);
      await tester.tap(find.text('放弃修改'));
      await waitDetailClosed();
      expect(find.byType(AreaDrawScreen), findsNothing);

      // 无改动退场动画期间触发 _pickImpactPoint
      detailCtx = await pushDetail(id: normalGrenadeId, isEditing: true);
      final pushesBeforePickImpactExit = navObserver.pushedCount;
      await tester.tap(find.text('修改爆点'));
      unawaited(Navigator.maybePop(detailCtx));
      await tester.pump();
      await waitDetailClosed();
      expect(find.byType(ImpactPointPickerScreen), findsNothing);
      expect(navObserver.pushedCount, pushesBeforePickImpactExit);

      // 无改动退场动画期间触发 _drawImpactArea
      detailCtx = await pushDetail(id: normalGrenadeId, isEditing: true);
      final pushesBeforeDrawExit = navObserver.pushedCount;
      await tester.tap(find.text('绘制爆点范围'));
      unawaited(Navigator.maybePop(detailCtx));
      await tester.pump();
      await waitDetailClosed();
      expect(find.byType(AreaDrawScreen), findsNothing);
      expect(navObserver.pushedCount, pushesBeforeDrawExit);

      // 2) _viewImpactPoint 在无改动退场动画期间与非顶层弹窗下均不叠压 ImpactPointPickerScreen
      detailCtx = await pushDetail(id: normalGrenadeId, isEditing: false);
      final pushesBeforeViewExit = navObserver.pushedCount;
      await tester.tap(find.text('查看'));
      unawaited(Navigator.maybePop(detailCtx));
      await tester.pump();
      await waitDetailClosed();
      expect(find.byType(ImpactPointPickerScreen), findsNothing);
      expect(navObserver.pushedCount, pushesBeforeViewExit);

      // 3) _pickThrowPoint 在未保存标题弹窗期间及无改动退场动画期间均不叠压 ImpactPointPickerScreen
      detailCtx = await pushDetail(
        id: throwModeGrenadeId,
        isEditing: true,
        pickThrowPoint: true,
      );
      await tester.enterText(find.byType(TextField).first, '投掷点测试改动');
      await tester.pump();
      await tester.tap(find.text('设置投掷点'));
      unawaited(Navigator.maybePop(detailCtx));
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('标题未保存').evaluate().isNotEmpty) break;
      }
      expect(find.text('标题未保存'), findsOneWidget);
      expect(find.byType(ImpactPointPickerScreen), findsNothing);
      await tester.tap(find.text('放弃修改'));
      await waitDetailClosed();
      expect(find.byType(ImpactPointPickerScreen), findsNothing);

      detailCtx = await pushDetail(
        id: throwModeGrenadeId,
        isEditing: true,
        pickThrowPoint: true,
      );
      final pushesBeforePickThrowExit = navObserver.pushedCount;
      await tester.tap(find.text('设置投掷点'));
      unawaited(Navigator.maybePop(detailCtx));
      await tester.pump();
      await waitDetailClosed();
      expect(find.byType(ImpactPointPickerScreen), findsNothing);
      expect(navObserver.pushedCount, pushesBeforePickThrowExit);
      expect(tester.takeException(), isNull);
    });
  });

  group('R50 详情页步骤定位、占位防篡位与无变更防脏写回归', () {
    testWidgets('R50-Bug5 _focusStep 可滚动定位视口外远端步骤与回跳首步',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r50_bug5_');
        realIsar = await _openTestIsar(
          tempDir,
          'r50_bug5_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: '长步骤教学烟',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.3,
        );
        final steps = List<GrenadeStep>.generate(
          20,
          (i) => GrenadeStep(
            title: '步骤${i + 1}标题',
            description: i == 0
                ? '目标第1步说明\n${List.filled(8, '第一段辅助定位文本').join('\n')}'
                : (i == 19
                    ? '目标第20步说明\n${List.filled(8, '末段辅助定位文本').join('\n')}'
                    : '第${i + 1}步占位\n${List.filled(8, '填充换行内容用于撑出视口').join('\n')}'),
            stepIndex: i,
          ),
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
          await realIsar.grenadeSteps.putAll(steps);
          for (final s in steps) {
            s.grenade.value = g;
            await s.grenade.save();
          }
          g.steps.addAll(steps);
          await g.steps.save();
        });
        grenadeId = g.id;
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                grenadeId: grenadeId,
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
          if (find.text('步骤1标题').evaluate().isNotEmpty &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty) {
            break;
          }
        }
        await tester.pumpAndSettle();

        expect(find.textContaining('目标第1步说明'), findsOneWidget);
        expect(find.textContaining('目标第20步说明'), findsNothing);

        final sidebarScrollable = find.byType(Scrollable).first;
        final step20Nav = find.text('步骤20标题');
        await tester.scrollUntilVisible(
          step20Nav,
          120,
          scrollable: sidebarScrollable,
        );
        await tester.pumpAndSettle();
        await tester.tap(step20Nav);
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          if (find.textContaining('目标第20步说明').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        expect(find.textContaining('目标第20步说明'), findsOneWidget);

        final step1Nav = find.text('步骤1标题');
        await tester.scrollUntilVisible(
          step1Nav,
          -120,
          scrollable: sidebarScrollable,
        );
        await tester.pumpAndSettle();
        await tester.tap(step1Nav);
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          if (find.textContaining('目标第1步说明').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        expect(find.textContaining('目标第1步说明'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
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

    testWidgets('R50-Bug6 占位态禁止清除爆点且切穿点未改点位再切回保留占位坐标不篡位',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r50_bug6_');
        realIsar = await _openTestIsar(
          tempDir,
          'r50_bug6_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: '占位防护烟',
          type: GrenadeType.smoke,
          xRatio: 0.45,
          yRatio: 0.55,
        )
          ..impactXRatio = 0.45
          ..impactYRatio = 0.55;
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
        });
        grenadeId = g.id;
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                grenadeId: grenadeId,
                isEditing: true,
                pickThrowPoint: true,
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.text('清除爆点').evaluate().isNotEmpty) break;
        }

        // 1) 占位态点清除爆点应拦截并提示先设置投掷点位，不弹确认框也不清空爆点
        await tester.ensureVisible(find.text('清除爆点'));
        await tester.pump();
        await tester.tap(find.text('清除爆点'));
        await tester.pump();
        expect(find.text('请先设置投掷点位'), findsOneWidget);
        expect(find.text('确定要清除已设置的爆点吗？'), findsNothing);
        final afterBlockedClear = realIsar.grenades.getSync(grenadeId)!;
        expect(afterBlockedClear.impactXRatio, closeTo(0.45, 1e-6));
        expect(afterBlockedClear.impactYRatio, closeTo(0.55, 1e-6));

        // 2) 占位态切穿点后再切回烟雾弹（未设置穿线），应恢复零长度占位防止爆点篡位成投掷点
        await tester.tap(find.byType(DropdownButton<int>));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('穿点').last);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (realIsar.grenades.getSync(grenadeId)?.type ==
              GrenadeType.wallbang) {
            break;
          }
        }
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (find.text('尚未设置穿线').evaluate().isNotEmpty) break;
        }
        final inWallbang = realIsar.grenades.getSync(grenadeId)!;
        expect(inWallbang.type, GrenadeType.wallbang);
        expect(inWallbang.impactXRatio, isNull);

        await tester.tap(find.byType(DropdownButton<int>));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('烟雾').last);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (realIsar.grenades.getSync(grenadeId)?.type == GrenadeType.smoke) {
            break;
          }
        }
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (find.text('尚未设置投掷点').evaluate().isNotEmpty) break;
        }
        final restored = realIsar.grenades.getSync(grenadeId)!;
        expect(restored.type, GrenadeType.smoke);
        expect(restored.xRatio, closeTo(0.45, 1e-6));
        expect(restored.yRatio, closeTo(0.55, 1e-6));
        expect(restored.impactXRatio, closeTo(0.45, 1e-6));
        expect(restored.impactYRatio, closeTo(0.55, 1e-6));
        expect(find.text('尚未设置投掷点'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.writeTxn(() async {});
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets('R50-Bug7 详情页无实质变更保存不写 hasLocalEdits 且不推进 updatedAt',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final oldTime = DateTime(2026, 2, 1, 10, 0, 0);
      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r50_bug7_');
        realIsar = await _openTestIsar(
          tempDir,
          'r50_bug7_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: '导入锁定烟',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.3,
          isImported: true,
          hasLocalEdits: false,
          created: oldTime,
          updated: oldTime,
        )
          ..author = '原作者A'
          ..sourceUrl = 'https://example.com/guide'
          ..sourceNote = '原视频出处';
        final step = GrenadeStep(
          title: '原站位',
          description: '原瞄点说明',
          stepIndex: 0,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
          await realIsar.grenadeSteps.put(step);
          step.grenade.value = g;
          await step.grenade.save();
          g.steps.add(step);
          await g.steps.save();
        });
        grenadeId = g.id;
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                grenadeId: grenadeId,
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
          if (find.text('原站位').evaluate().isNotEmpty) break;
        }

        // 1) 未改标题直接点保存标题（含仅前后空格情况）
        await tester.tap(find.byTooltip('保存标题'));
        await tester.pump();
        await tester.enterText(find.byType(TextField).first, '  导入锁定烟  ');
        await tester.tap(find.byTooltip('保存标题'));
        await tester.pump();

        // 2) 重选相同道具类型
        await tester.tap(find.byType(DropdownButton<int>));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('烟雾').last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // 3) 打开编辑步骤直接点保存修改
        await tester.tap(find.byTooltip('编辑步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('保存修改'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // 4) 打开编辑出处直接点保存
        await tester.ensureVisible(find.textContaining('原视频出处'));
        await tester.pump();
        await tester.tap(find.textContaining('原视频出处'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('保存'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        final unchanged = realIsar.grenades.getSync(grenadeId)!;
        expect(unchanged.hasLocalEdits, isFalse);
        expect(unchanged.updatedAt, oldTime);
        expect(find.byIcon(Icons.lock_outline), findsOneWidget);

        // 5) 真实修改步骤后应标记 hasLocalEdits = true 并推进 updatedAt
        await tester.ensureVisible(find.byTooltip('编辑步骤'));
        await tester.pump();
        await tester.tap(find.byTooltip('编辑步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.enterText(find.byType(TextField).last, '修改后的瞄点说明');
        await tester.tap(find.text('保存修改'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (realIsar.grenades.getSync(grenadeId)?.hasLocalEdits == true) {
            break;
          }
        }
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        final edited = realIsar.grenades.getSync(grenadeId)!;
        expect(edited.hasLocalEdits, isTrue);
        expect(edited.updatedAt.isAfter(oldTime), isTrue);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.writeTxn(() async {});
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });
  });

  group('R51 详情页加步循环退场与编辑弹窗互斥守卫回归', () {
    testWidgets('R51-2-01 _startAddStep 媒体选取取消遇到未保存标题弹窗与无改动退场均不重弹表单',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r51_2_01_');
        realIsar = await _openTestIsar(
          tempDir,
          'r51_2_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: 'R51加步测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.4,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
        });
        grenadeId = g.id;
      });

      Completer<List<String>>? pasteGate;
      const pasteChannel = MethodChannel('pasteboard');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pasteChannel, (call) async {
        if (call.method == 'files') {
          final gate = pasteGate;
          if (gate != null) return gate.future;
          return const <String>[];
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pasteChannel, null);
      });

      try {
        late BuildContext homeCtx;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) {
                    homeCtx = ctx;
                    return const Center(child: Text('首页宿主'));
                  },
                ),
              ),
            ),
          ),
        );

        Future<BuildContext> pushDetail() async {
          unawaited(
            Navigator.of(homeCtx).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => GrenadeDetailScreen(
                  grenadeId: grenadeId,
                  isEditing: true,
                ),
              ),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.text('添加步骤').evaluate().isNotEmpty) break;
          }
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text('添加步骤'), findsOneWidget);
          return tester.element(find.byType(GrenadeDetailScreen));
        }

        // 1) 有未保存标题改动时选图挂起期间触发 maybePop（_isHandlingPop），取消选图后不叠弹加步表单
        var detailCtx = await pushDetail();
        await tester.enterText(find.byType(TextField).first, '未保存标题改动');
        await tester.pump();
        pasteGate = Completer<List<String>>();
        await tester.tap(find.text('添加步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('保存 (仅文字)'), findsOneWidget);
        await tester.tap(find.text('加图并保存'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('从剪切板粘贴'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('标题未保存').evaluate().isNotEmpty) break;
        }
        expect(find.text('标题未保存'), findsOneWidget);

        pasteGate.complete(const <String>[]);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('保存 (仅文字)'), findsNothing);
        expect(find.text('标题未保存'), findsOneWidget);

        await tester.tap(find.text('继续编辑'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('标题未保存'), findsNothing);
        await tester.tap(find.text('添加步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('保存 (仅文字)'), findsOneWidget);
        Navigator.of(detailCtx).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('保存 (仅文字)'), findsNothing);

        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('标题未保存').evaluate().isNotEmpty) break;
        }
        await tester.tap(find.text('放弃修改'));
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(GrenadeDetailScreen), findsNothing);

        // 2) 无标题改动退场（_isClosingPage）动画首帧触发取消选图，退出后不残留孤儿表单
        detailCtx = await pushDetail();
        pasteGate = Completer<List<String>>();
        await tester.tap(find.text('添加步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('加图并保存'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('从剪切板粘贴'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        pasteGate.complete(const <String>[]);
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        expect(find.text('保存 (仅文字)'), findsNothing);
        expect(find.byType(BottomSheet), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        if (pasteGate != null && !pasteGate.isCompleted) {
          pasteGate.complete(const <String>[]);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.writeTxn(() async {});
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets(
        'R51-2-02 _clearImpactPoint/_editStep/_confirmDeleteMedia/_deleteStep/_editAuthor/_editSource 互斥与退场不叠弹窗',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r51_2_02_');
        realIsar = await _openTestIsar(
          tempDir,
          'r51_2_02_${DateTime.now().microsecondsSinceEpoch}',
        );
        final missingPath = p.join(tempDir.path, 'missing_r51_2_02.png');
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: 'R51弹窗互斥烟',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.3,
        )
          ..impactXRatio = 0.7
          ..impactYRatio = 0.8
          ..author = '旧作者'
          ..sourceUrl = 'https://example.com';
        final step = GrenadeStep(
          title: '步骤一',
          description: '互斥退场测试',
          stepIndex: 0,
        );
        final media = StepMedia(
          localPath: missingPath,
          type: MediaType.image,
          sortOrder: 0,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
          await realIsar.grenadeSteps.put(step);
          step.grenade.value = g;
          await step.grenade.save();
          g.steps.add(step);
          await g.steps.save();
          await realIsar.stepMedias.put(media);
          media.step.value = step;
          await media.step.save();
          step.medias.add(media);
          await step.medias.save();
        });
        grenadeId = g.id;
      });

      try {
        late BuildContext homeCtx;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) {
                    homeCtx = ctx;
                    return const Center(child: Text('首页宿主'));
                  },
                ),
              ),
            ),
          ),
        );

        Future<BuildContext> pushDetail() async {
          unawaited(
            Navigator.of(homeCtx).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => GrenadeDetailScreen(
                  grenadeId: grenadeId,
                  isEditing: true,
                ),
              ),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(GrenadeDetailFooter).evaluate().isNotEmpty &&
                find.byType(StepMediaItemRow).evaluate().isNotEmpty) {
              break;
            }
          }
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(ImpactPointSectionCard), findsOneWidget);
          expect(find.byType(GrenadeStepCard), findsOneWidget);
          expect(find.byType(StepMediaItemRow), findsOneWidget);
          expect(find.byType(GrenadeDetailFooter), findsOneWidget);
          return tester.element(find.byType(GrenadeDetailScreen));
        }

        void triggerAllSixEntries() {
          tester
              .widget<ImpactPointSectionCard>(
                  find.byType(ImpactPointSectionCard))
              .onClearImpactPoint();
          final stepCard =
              tester.widget<GrenadeStepCard>(find.byType(GrenadeStepCard));
          stepCard.onEditStep();
          stepCard.onDeleteStep();
          tester
              .widget<StepMediaItemRow>(find.byType(StepMediaItemRow))
              .onDeleteMedia();
          final footer = tester
              .widget<GrenadeDetailFooter>(find.byType(GrenadeDetailFooter));
          footer.onEditAuthor();
          footer.onEditSource();
        }

        // 1) _isAddingStep 与 _isMediaOrRouteBusy 期间各入口互不叠压且关闭后正常释放锁
        var detailCtx = await pushDetail();
        await tester.tap(find.text('添加步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('保存 (仅文字)'), findsOneWidget);
        triggerAllSixEntries();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text('编辑步骤'), findsNothing);
        expect(find.text('编辑作者'), findsNothing);
        expect(find.text('编辑原始出处'), findsNothing);
        Navigator.of(detailCtx).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        await tester.tap(find.text('清除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('确定要清除已设置的爆点吗？'), findsOneWidget);
        triggerAllSixEntries();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('编辑步骤'), findsNothing);
        expect(find.text('编辑作者'), findsNothing);
        expect(find.text('编辑原始出处'), findsNothing);
        await tester.tap(find.text('取消'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        tester
            .widget<GrenadeDetailFooter>(find.byType(GrenadeDetailFooter))
            .onEditAuthor();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('编辑作者'), findsOneWidget);
        Navigator.of(detailCtx).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        // 2) 未保存标题弹窗期间（_isHandlingPop）调用各入口均拦截不叠压弹窗
        await tester.enterText(find.byType(TextField).first, '改标题待返回');
        await tester.pump();
        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('标题未保存').evaluate().isNotEmpty) break;
        }
        expect(find.text('标题未保存'), findsOneWidget);
        triggerAllSixEntries();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('标题未保存'), findsOneWidget);
        expect(find.text('编辑步骤'), findsNothing);
        expect(find.text('编辑作者'), findsNothing);
        expect(find.text('编辑原始出处'), findsNothing);
        await tester.tap(find.text('放弃修改'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(GrenadeDetailScreen), findsNothing);

        // 3) 无改动退场首帧（_isClosingPage）触发各入口均被拦截，退出后不残留弹窗
        detailCtx = await pushDetail();
        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        triggerAllSixEntries();
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byType(BottomSheet), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.writeTxn(() async {});
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });
  });

  group('R52 详情页追加媒体与删除退场守卫回归', () {
    testWidgets(
        'R52-1-01 _appendMediaToStep 遇未保存标题弹窗、无改动退场首帧及事务挂起均不脏写 StepMedia',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Directory sourceDir;
      late File sampleVideo;
      late Isar realIsar;
      late int grenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r52_1_01_');
        sourceDir = await Directory.systemTemp.createTemp('gh_r52_1_src_');
        sampleVideo = File(p.join(sourceDir.path, 'sample.mp4'));
        await sampleVideo.writeAsBytes(const <int>[1, 2, 3, 4, 5, 6]);
        realIsar = await _openTestIsar(
          tempDir,
          'r52_1_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: 'R52追加媒体烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.4,
        );
        final step = GrenadeStep(
          title: '步骤一',
          description: '追加媒体守卫测试',
          stepIndex: 0,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
          await realIsar.grenadeSteps.put(step);
          step.grenade.value = g;
          await step.grenade.save();
          g.steps.add(step);
          await g.steps.save();
        });
        grenadeId = g.id;
      });

      Completer<List<String>>? pasteGate;
      const pasteChannel = MethodChannel('pasteboard');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pasteChannel, (call) async {
        if (call.method == 'files') {
          final gate = pasteGate;
          if (gate != null) return gate.future;
          return <String>[sampleVideo.path];
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pasteChannel, null);
      });

      var writeGateEnabled = false;
      var writeEntered = Completer<void>();
      var writeGate = Completer<void>();
      final gatedIsar = _DetailGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!writeGateEnabled) return;
          if (!writeEntered.isCompleted) writeEntered.complete();
          await writeGate.future;
        },
      );

      List<FileSystemEntity> listCopiedMp4Files() => tempDir
          .listSync(recursive: true)
          .where((e) => e.path.toLowerCase().endsWith('.mp4'))
          .toList();

      try {
        late BuildContext homeCtx;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) {
                    homeCtx = ctx;
                    return const Center(child: Text('首页宿主'));
                  },
                ),
              ),
            ),
          ),
        );

        Future<BuildContext> pushDetail() async {
          unawaited(
            Navigator.of(homeCtx).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => GrenadeDetailScreen(
                  grenadeId: grenadeId,
                  isEditing: true,
                ),
              ),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(GrenadeStepCard).evaluate().isNotEmpty) break;
          }
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(GrenadeStepCard), findsOneWidget);
          return tester.element(find.byType(GrenadeDetailScreen));
        }

        // 1) 有未保存标题改动触发返回确认期间，选媒体返回真实文件亦不脏写 StepMedia
        var detailCtx = await pushDetail();
        await tester.enterText(find.byType(TextField).first, 'R52未保存标题');
        await tester.pump();
        pasteGate = Completer<List<String>>();
        tester
            .widget<GrenadeStepCard>(find.byType(GrenadeStepCard))
            .onAddVideo();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('从剪切板粘贴'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('标题未保存').evaluate().isNotEmpty) break;
        }
        expect(find.text('标题未保存'), findsOneWidget);

        tester
            .widget<GrenadeStepCard>(find.byType(GrenadeStepCard))
            .onAddVideo();
        await tester.pump();
        expect(find.text('从剪切板粘贴'), findsNothing);

        pasteGate.complete(<String>[sampleVideo.path]);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(realIsar.stepMedias.countSync(), 0);
        expect(listCopiedMp4Files(), isEmpty);

        await tester.tap(find.text('放弃修改'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(GrenadeDetailScreen), findsNothing);

        // 2) 无改动退场首帧完成选媒体并触发重入均不脏写 StepMedia
        detailCtx = await pushDetail();
        pasteGate = Completer<List<String>>();
        tester
            .widget<GrenadeStepCard>(find.byType(GrenadeStepCard))
            .onAddVideo();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('从剪切板粘贴'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        tester
            .widget<GrenadeStepCard>(find.byType(GrenadeStepCard))
            .onAddVideo();
        pasteGate.complete(<String>[sampleVideo.path]);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        expect(realIsar.stepMedias.countSync(), 0);
        expect(listCopiedMp4Files(), isEmpty);

        // 3) 写库事务门闩等待期间触发返回确认弹窗，放行后事务守卫拦截并清理临时文件
        detailCtx = await pushDetail();
        await tester.enterText(find.byType(TextField).first, 'R52事务守卫标题');
        await tester.pump();
        pasteGate = null;
        writeGateEnabled = true;
        writeEntered = Completer<void>();
        writeGate = Completer<void>();
        tester
            .widget<GrenadeStepCard>(find.byType(GrenadeStepCard))
            .onAddVideo();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('从剪切板粘贴'));
        await tester.pump();
        for (var i = 0; i < 40 && !writeEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(writeEntered.isCompleted, isTrue);

        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('标题未保存').evaluate().isNotEmpty) break;
        }
        expect(find.text('标题未保存'), findsOneWidget);

        writeGate.complete();
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (listCopiedMp4Files().isEmpty) break;
        }
        expect(realIsar.stepMedias.countSync(), 0);
        expect(listCopiedMp4Files(), isEmpty);

        await tester.tap(find.text('放弃修改'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        writeGateEnabled = false;
        if (!writeGate.isCompleted) writeGate.complete();
        if (pasteGate != null && !pasteGate.isCompleted) {
          pasteGate.complete(const <String>[]);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 8; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.writeTxn(() async {});
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
          if (await sourceDir.exists()) {
            try {
              await sourceDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets('R52-2-01 _deleteGrenade 遇并发弹窗、未保存返回确认、退场首帧及确认期间路由失活均安全拦截',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r52_2_01_');
        realIsar = await _openTestIsar(
          tempDir,
          'r52_2_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: 'R52删除守卫烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.4,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
        });
        grenadeId = g.id;
      });

      final navKey = GlobalKey<NavigatorState>();
      Route<void>? detailRoute;
      try {
        late BuildContext homeCtx;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              navigatorKey: navKey,
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) {
                    homeCtx = ctx;
                    return const Center(child: Text('首页宿主'));
                  },
                ),
              ),
            ),
          ),
        );

        Future<BuildContext> pushDetail() async {
          detailRoute = MaterialPageRoute<void>(
            builder: (_) => GrenadeDetailScreen(
              grenadeId: grenadeId,
              isEditing: true,
            ),
          );
          unawaited(Navigator.of(homeCtx).push<void>(detailRoute!));
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byIcon(Icons.delete_outline).evaluate().isNotEmpty) break;
          }
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byIcon(Icons.delete_outline), findsOneWidget);
          return tester.element(find.byType(GrenadeDetailScreen));
        }

        IconButton findDeleteButton() => tester.widget<IconButton>(
              find.ancestor(
                of: find.byIcon(Icons.delete_outline),
                matching: find.byType(IconButton),
              ),
            );

        bool isPageIgnored() => find
            .ancestor(
              of: find.byType(Scaffold),
              matching: find.byType(IgnorePointer),
            )
            .evaluate()
            .any((e) => (e.widget as IgnorePointer).ignoring);

        // 1) 添加步骤弹窗打开期间，触发删除回调被互斥守卫拦截不叠弹确认框
        var detailCtx = await pushDetail();
        final deleteCallback = findDeleteButton().onPressed!;
        await tester.tap(find.text('添加步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('保存 (仅文字)'), findsOneWidget);
        deleteCallback();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('确认删除'), findsNothing);
        Navigator.of(detailCtx).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // 2) 未保存标题弹窗期间，外层 IgnorePointer 与删除按钮同步锁定，继续编辑后恢复
        await tester.enterText(find.byType(TextField).first, 'R52改标题待确认');
        await tester.pump();
        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('标题未保存').evaluate().isNotEmpty) break;
        }
        expect(find.text('标题未保存'), findsOneWidget);
        expect(isPageIgnored(), isTrue);
        expect(findDeleteButton().onPressed, isNull);
        deleteCallback();
        await tester.pump();
        expect(find.text('确认删除'), findsNothing);

        await tester.tap(find.text('继续编辑'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('标题未保存'), findsNothing);
        expect(isPageIgnored(), isFalse);
        expect(findDeleteButton().onPressed, isNotNull);

        await tester.enterText(find.byType(TextField).first, 'R52删除守卫烟');
        await tester.pump();

        // 3) 无标题改动退场首帧同步锁定 IgnorePointer 与删除按钮，且不触发删库
        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 16));
        expect(isPageIgnored(), isTrue);
        expect(findDeleteButton().onPressed, isNull);
        deleteCallback();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        expect(find.text('确认删除'), findsNothing);
        expect(realIsar.grenades.getSync(grenadeId), isNotNull);

        // 4) 确认删除弹窗等待期间路由失活后点击“删除”，守卫拦截删库且不误 pop 首页宿主
        detailCtx = await pushDetail();
        await tester.tap(find.byIcon(Icons.delete_outline));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('确认删除'), findsOneWidget);
        navKey.currentState!.removeRoute(detailRoute!);
        await tester.pump();
        await tester.tap(find.text('删除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('首页宿主'), findsOneWidget);
        expect(realIsar.grenades.getSync(grenadeId), isNotNull);

        // 5) 正常路径打开后仍可确认删除并返回首页宿主
        await pushDetail();
        await tester.tap(find.byIcon(Icons.delete_outline));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('删除'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (realIsar.grenades.getSync(grenadeId) == null &&
              find.byType(GrenadeDetailScreen).evaluate().isEmpty) {
            break;
          }
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(realIsar.grenades.getSync(grenadeId), isNull);
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        expect(find.text('首页宿主'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 8; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.writeTxn(() async {});
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });
  });

  group('R53 详情页删除确认与步骤写事务守卫回归', () {
    testWidgets('R53-C2-1 删除确认弹窗取消不误抛弃在途选图且确认后阻断并发写入并清理文件',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Directory sourceDir;
      late File sampleVideo;
      late Isar realIsar;
      late int grenadeId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r53_c2_1_');
        sourceDir = await Directory.systemTemp.createTemp('gh_r53_c2_1_src_');
        sampleVideo = File(p.join(sourceDir.path, 'sample_r53.mp4'));
        await sampleVideo.writeAsBytes(const <int>[1, 2, 3, 4, 5, 6]);
        realIsar = await _openTestIsar(
          tempDir,
          'r53_c2_1_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: 'R53删除确认测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.4,
        );
        final step = GrenadeStep(
          title: '步骤一',
          description: '删除确认与选图并发',
          stepIndex: 0,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
          await realIsar.grenadeSteps.put(step);
          step.grenade.value = g;
          await step.grenade.save();
          g.steps.add(step);
          await g.steps.save();
        });
        grenadeId = g.id;
      });

      Completer<List<String>>? pasteGate;
      const pasteChannel = MethodChannel('pasteboard');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pasteChannel, (call) async {
        if (call.method == 'files') {
          final gate = pasteGate;
          if (gate != null) return gate.future;
          return <String>[sampleVideo.path];
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pasteChannel, null);
      });

      List<FileSystemEntity> listCopiedMp4Files() => tempDir
          .listSync(recursive: true)
          .where((e) => e.path.toLowerCase().endsWith('.mp4'))
          .toList();

      try {
        late BuildContext homeCtx;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) {
                    homeCtx = ctx;
                    return const Center(child: Text('首页宿主'));
                  },
                ),
              ),
            ),
          ),
        );

        unawaited(
          Navigator.of(homeCtx).push<void>(
            MaterialPageRoute<void>(
              builder: (_) => GrenadeDetailScreen(
                grenadeId: grenadeId,
                isEditing: true,
              ),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeStepCard).evaluate().isNotEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(GrenadeStepCard), findsOneWidget);

        // 1) 在途选图期间打开确认删除弹窗并收到媒体文件，点取消后不误抛弃且正常落库
        pasteGate = Completer<List<String>>();
        tester
            .widget<GrenadeStepCard>(find.byType(GrenadeStepCard))
            .onAddVideo();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('从剪切板粘贴'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.byIcon(Icons.delete_outline));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('确认删除'), findsOneWidget);

        pasteGate.complete(<String>[sampleVideo.path]);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();
        expect(realIsar.stepMedias.countSync(), 0);
        expect(listCopiedMp4Files().length, 1);

        await tester.tap(find.text('取消'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (realIsar.stepMedias.countSync() == 1 &&
              find.byType(StepMediaItemRow).evaluate().isNotEmpty &&
              find.text('确认删除').evaluate().isEmpty) {
            break;
          }
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(realIsar.stepMedias.countSync(), 1);
        expect(find.byType(StepMediaItemRow), findsOneWidget);
        expect(listCopiedMp4Files().length, 1);

        // 2) 在途选图期间打开确认删除弹窗并收到媒体文件，点删除后阻断落库并清理全部媒体文件
        pasteGate = Completer<List<String>>();
        tester
            .widget<GrenadeStepCard>(find.byType(GrenadeStepCard))
            .onAddVideo();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('从剪切板粘贴'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.byIcon(Icons.delete_outline));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('确认删除'), findsOneWidget);

        pasteGate.complete(<String>[sampleVideo.path]);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();
        expect(realIsar.stepMedias.countSync(), 1);
        expect(listCopiedMp4Files().length, 2);

        await tester.tap(find.text('删除'));
        for (var i = 0; i < 50; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (realIsar.grenades.getSync(grenadeId) == null &&
              find.byType(GrenadeDetailScreen).evaluate().isEmpty &&
              listCopiedMp4Files().isEmpty) {
            break;
          }
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(realIsar.grenades.getSync(grenadeId), isNull);
        expect(realIsar.stepMedias.countSync(), 0);
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        expect(listCopiedMp4Files(), isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        if (pasteGate != null && !pasteGate.isCompleted) {
          pasteGate.complete(const <String>[]);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 8; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.writeTxn(() async {});
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
          if (await sourceDir.exists()) {
            try {
              await sourceDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets('R53-C2-2 _saveStep 与 _editStep 写库事务挂起遇返回确认或退场时内部守卫拦截脏写',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Directory sourceDir;
      late File sampleVideo;
      late Isar realIsar;
      late int grenadeId;
      late int initialStepId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r53_c2_2_');
        sourceDir = await Directory.systemTemp.createTemp('gh_r53_c2_2_src_');
        sampleVideo = File(p.join(sourceDir.path, 'sample_r53_step.mp4'));
        await sampleVideo.writeAsBytes(const <int>[1, 2, 3, 4, 5, 6]);
        realIsar = await _openTestIsar(
          tempDir,
          'r53_c2_2_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: 'R53步骤写锁烟',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.4,
        );
        final step = GrenadeStep(
          title: '初始步骤',
          description: '初始描述',
          stepIndex: 0,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
          await realIsar.grenadeSteps.put(step);
          step.grenade.value = g;
          await step.grenade.save();
          g.steps.add(step);
          await g.steps.save();
        });
        grenadeId = g.id;
        initialStepId = step.id;
      });

      const pasteChannel = MethodChannel('pasteboard');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pasteChannel, (call) async {
        if (call.method == 'files') {
          return <String>[sampleVideo.path];
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pasteChannel, null);
      });

      var writeGateEnabled = false;
      var writeEntered = Completer<void>();
      var writeGate = Completer<void>();
      final gatedIsar = _DetailGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!writeGateEnabled) return;
          if (!writeEntered.isCompleted) writeEntered.complete();
          await writeGate.future;
        },
      );

      List<FileSystemEntity> listCopiedMp4Files() => tempDir
          .listSync(recursive: true)
          .where((e) => e.path.toLowerCase().endsWith('.mp4'))
          .toList();

      try {
        late BuildContext homeCtx;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gatedIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) {
                    homeCtx = ctx;
                    return const Center(child: Text('首页宿主'));
                  },
                ),
              ),
            ),
          ),
        );

        Future<BuildContext> pushDetail() async {
          unawaited(
            Navigator.of(homeCtx).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => GrenadeDetailScreen(
                  grenadeId: grenadeId,
                  isEditing: true,
                ),
              ),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(GrenadeStepCard).evaluate().isNotEmpty) break;
          }
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(GrenadeStepCard), findsOneWidget);
          return tester.element(find.byType(GrenadeDetailScreen));
        }

        // 1) _saveStep 纯文字写入事务挂起期间弹出返回确认，放行后守卫拦截不新增步骤
        var detailCtx = await pushDetail();
        await tester.enterText(find.byType(TextField).first, 'R53未保存标题一');
        await tester.pump();
        await tester.tap(find.text('添加步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('保存 (仅文字)'), findsOneWidget);
        await tester.enterText(
          find
              .descendant(
                of: find.byType(BottomSheet),
                matching: find.byType(TextField),
              )
              .first,
          '脏写纯文字步骤',
        );
        await tester.pump();

        writeGateEnabled = true;
        writeEntered = Completer<void>();
        writeGate = Completer<void>();
        await tester.tap(find.text('保存 (仅文字)'));
        await tester.pump();
        for (var i = 0; i < 40 && !writeEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(writeEntered.isCompleted, isTrue);

        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('标题未保存').evaluate().isNotEmpty) break;
        }
        expect(find.text('标题未保存'), findsOneWidget);

        writeGateEnabled = false;
        writeGate.complete();
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(realIsar.grenadeSteps.countSync(), 1);
        await tester.tap(find.text('继续编辑'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // 2) _saveStep 带媒体写入事务挂起期间弹出返回确认，放行后拦截脏写并清理临时视频
        await tester.tap(find.text('添加步骤'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.enterText(
          find
              .descendant(
                of: find.byType(BottomSheet),
                matching: find.byType(TextField),
              )
              .first,
          '脏写媒体步骤',
        );
        await tester.pump();

        writeGateEnabled = true;
        writeEntered = Completer<void>();
        writeGate = Completer<void>();
        await tester.tap(find.text('加视频并保存'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('从剪切板粘贴'));
        await tester.pump();
        for (var i = 0; i < 40 && !writeEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(writeEntered.isCompleted, isTrue);

        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('标题未保存').evaluate().isNotEmpty) break;
        }
        expect(find.text('标题未保存'), findsOneWidget);

        writeGateEnabled = false;
        writeGate.complete();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (listCopiedMp4Files().isEmpty) break;
        }
        expect(realIsar.grenadeSteps.countSync(), 1);
        expect(realIsar.stepMedias.countSync(), 0);
        expect(listCopiedMp4Files(), isEmpty);

        await tester.tap(find.text('放弃修改'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        expect(find.byType(GrenadeDetailScreen), findsNothing);

        // 3) _editStep 写入事务挂起期间弹出返回确认，放行后守卫拦截不覆盖原标题与描述
        detailCtx = await pushDetail();
        await tester.enterText(find.byType(TextField).first, 'R53未保存标题二');
        await tester.pump();
        tester
            .widget<GrenadeStepCard>(find.byType(GrenadeStepCard))
            .onEditStep();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('保存修改'), findsOneWidget);
        await tester.enterText(
          find
              .descendant(
                of: find.byType(BottomSheet),
                matching: find.byType(TextField),
              )
              .first,
          '被拦截的新步骤名',
        );
        await tester.pump();

        writeGateEnabled = true;
        writeEntered = Completer<void>();
        writeGate = Completer<void>();
        await tester.tap(find.text('保存修改'));
        await tester.pump();
        for (var i = 0; i < 40 && !writeEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(writeEntered.isCompleted, isTrue);

        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('标题未保存').evaluate().isNotEmpty) break;
        }
        expect(find.text('标题未保存'), findsOneWidget);

        writeGateEnabled = false;
        writeGate.complete();
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        final persistedStep = realIsar.grenadeSteps.getSync(initialStepId);
        expect(persistedStep, isNotNull);
        expect(persistedStep!.title, '初始步骤');
        expect(persistedStep.description, '初始描述');

        await tester.tap(find.text('放弃修改'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        writeGateEnabled = false;
        if (!writeGate.isCompleted) writeGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 8; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.writeTxn(() async {});
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
          if (await sourceDir.exists()) {
            try {
              await sourceDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets(
        'R58-B3-02: GrenadeDetailScreen 写事务与删除链关库静默收敛且开库 IsarError 正常抛出',
        timeout: const Timeout(Duration(seconds: 45)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId;
      late StepMedia mediaA;
      late StepMedia mediaB;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r58_b3_02_');
        realIsar = await _openTestIsar(tempDir, 'r58_b3_02');
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g = Grenade(
          title: 'R58详情原名',
          type: GrenadeType.smoke,
          xRatio: 0.25,
          yRatio: 0.35,
        )
          ..impactXRatio = 0.50
          ..impactYRatio = 0.50;
        final step = GrenadeStep(
          title: 'R58步骤',
          description: 'R58描述',
          stepIndex: 0,
        );
        final imgA = File(p.join(tempDir.path, 'r58_a.jpg'))
          ..writeAsBytesSync(const [1, 2, 3]);
        final imgB = File(p.join(tempDir.path, 'r58_b.jpg'))
          ..writeAsBytesSync(const [4, 5, 6]);
        mediaA = StepMedia(
          localPath: imgA.path,
          type: MediaType.image,
          sortOrder: 0,
        );
        mediaB = StepMedia(
          localPath: imgB.path,
          type: MediaType.image,
          sortOrder: 1,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
          await realIsar.grenadeSteps.put(step);
          step.grenade.value = g;
          await step.grenade.save();
          g.steps.add(step);
          await g.steps.save();
          await realIsar.stepMedias.putAll([mediaA, mediaB]);
          mediaA.step.value = step;
          await mediaA.step.save();
          mediaB.step.value = step;
          await mediaB.step.save();
          step.medias.addAll([mediaA, mediaB]);
          await step.medias.save();
        });
        grenadeId = g.id;
      });

      final proxyIsar = _R58DetailIsarProxy(realIsar);

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                grenadeId: grenadeId,
                isEditing: true,
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeStepCard).evaluate().isNotEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(GrenadeStepCard), findsOneWidget);

        // 1) 开库状态下 writeTxn 抛 IsarError 时，_runTrackedWriteTxn、_confirmDeleteMedia 与 _deleteStep 均原样抛错
        Future<Object?> settleAsyncError(Future<Object?> future) async {
          Object? err;
          var settled = false;
          unawaited(future.then((v) {
            err = v;
            settled = true;
          }));
          for (var i = 0; i < 40 && !settled; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump();
          }
          expect(settled, isTrue);
          return err;
        }

        proxyIsar.throwOnWriteTxn = true;
        proxyIsar.closeBeforeThrow = false;
        final cardOpen =
            tester.widget<GrenadeStepCard>(find.byType(GrenadeStepCard));
        final dynamic dynSwap = cardOpen.onSwapMediaOrder;
        final swapErr = (dynSwap(0, 1) as Future<void>)
            .then<Object?>((_) => null, onError: (Object e) => e);
        expect(await settleAsyncError(swapErr), isA<IsarError>());

        final dynamic dynDelMedia = cardOpen.onDeleteMedia;
        final delMediaErr = (dynDelMedia(mediaA) as Future<void>)
            .then<Object?>((_) => null, onError: (Object e) => e);
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        expect(await settleAsyncError(delMediaErr), isA<IsarError>());

        final dynamic dynDelStep = cardOpen.onDeleteStep;
        final delStepErr = (dynDelStep() as Future<void>)
            .then<Object?>((_) => null, onError: (Object e) => e);
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        expect(await settleAsyncError(delStepErr), isA<IsarError>());

        // 2) 关库状态下（含事务前模拟关库）各编辑与删除链路均静默收敛，不抛未捕获异常
        proxyIsar.closeBeforeThrow = true;

        // _mutateGrenadeFields（保存标题）
        proxyIsar.forceClosed = false;
        await tester.enterText(find.byType(TextField).first, '关库拦截标题');
        await tester.tap(find.byTooltip('保存标题'));
        await tester.pump();
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
        expect(tester.takeException(), isNull);

        // _editStep
        proxyIsar.forceClosed = false;
        tester
            .widget<GrenadeStepCard>(find.byType(GrenadeStepCard))
            .onEditStep();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.enterText(
          find
              .descendant(
                of: find.byType(BottomSheet),
                matching: find.byType(TextField),
              )
              .first,
          '关库拦截步骤',
        );
        await tester.tap(find.text('保存修改'));
        await tester.pumpAndSettle();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        // _swapMediaOrder
        proxyIsar.forceClosed = false;
        tester
            .widget<GrenadeStepCard>(find.byType(GrenadeStepCard))
            .onSwapMediaOrder(0, 1);
        await tester.pump();
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(mediaA.sortOrder, 0);
        expect(mediaB.sortOrder, 1);

        // _updateImpactPoint（从 ImpactPointPickerScreen 返回新坐标时关库）
        proxyIsar.forceClosed = false;
        await tester.tap(find.text('修改爆点'));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(ImpactPointPickerScreen).evaluate().isNotEmpty) break;
        }
        expect(find.byType(ImpactPointPickerScreen), findsOneWidget);
        Navigator.of(tester.element(find.byType(ImpactPointPickerScreen)))
            .pop(const Offset(0.75, 0.75));
        await tester.pumpAndSettle();
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
        expect(tester.takeException(), isNull);

        // _confirmDeleteMedia
        proxyIsar.forceClosed = false;
        final cardClosed =
            tester.widget<GrenadeStepCard>(find.byType(GrenadeStepCard));
        final closedDelMedia =
            (cardClosed.onDeleteMedia as dynamic)(mediaA) as Future<void>;
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        await settleAsyncError(closedDelMedia);
        expect(tester.takeException(), isNull);

        // _deleteStep
        proxyIsar.forceClosed = false;
        final closedDelStep =
            (cardClosed.onDeleteStep as dynamic)() as Future<void>;
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        await settleAsyncError(closedDelStep);
        expect(tester.takeException(), isNull);

        expect(realIsar.grenades.getSync(grenadeId)?.title, 'R58详情原名');
        expect(realIsar.stepMedias.countSync(), 2);
        expect(realIsar.grenadeSteps.countSync(), 1);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: true);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });
  });

  group('R60 详情步骤卡窄视口与高倍缩放回归测试', () {
    testWidgets('R60-03 GrenadeStepCard 编辑态在窄视口与多位数步骤标签及高倍缩放下零溢出且按钮可交互',
        (tester) async {
      addTearDown(tester.view.reset);

      for (final scenario in const [
        (width: 320.0, scale: 1.0),
        (width: 320.0, scale: 2.0),
        (width: 280.0, scale: 2.2),
      ]) {
        var editCount = 0;
        var addImageCount = 0;
        var addVideoCount = 0;
        var deleteCount = 0;
        final step = GrenadeStep(
          title: '超长步骤标题测试：对齐窗框右上角边缘后起跳并同步左键投掷闪光弹',
          description: '步骤描述',
          stepIndex: 9,
        )..id = 10;

        tester.view.physicalSize = Size(scenario.width, 600);
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(scenario.scale),
              ),
              child: child!,
            ),
            home: Scaffold(
              body: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  GrenadeStepCard(
                    step: step,
                    isEditing: true,
                    onEditStep: () => editCount++,
                    onAddImage: () => addImageCount++,
                    onAddVideo: () => addVideoCount++,
                    onDeleteStep: () => deleteCount++,
                    onSwapMediaOrder: (_, __) {},
                    onOpenFullscreenImage: (_) {},
                    onEditImage: (_) {},
                    onDeleteMedia: (_) {},
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('#10'), findsOneWidget);
        final titleFinder = find.text(step.title);
        expect(titleFinder, findsOneWidget);
        final titleWidget = tester.widget<Text>(titleFinder);
        expect(titleWidget.maxLines, 2);
        expect(titleWidget.overflow, TextOverflow.ellipsis);

        for (final tooltip in const ['编辑步骤', '追加图片', '追加视频', '删除步骤']) {
          final btnFinder = find.byTooltip(tooltip);
          expect(btnFinder, findsOneWidget);
          final size = tester.getSize(btnFinder);
          expect(size.width, lessThanOrEqualTo(36));
          expect(size.height, lessThanOrEqualTo(36));
          await tester.tap(btnFinder);
        }
        await tester.pump();
        expect(editCount, 1);
        expect(addImageCount, 1);
        expect(addVideoCount, 1);
        expect(deleteCount, 1);
      }
    });
  });

  group('R61 详情页 _updateGrenade 并发与退场竞态回归', () {
    testWidgets('R61-01 写事务未提交或失败时不提前篡改 _originalTitle 且已提交销毁仍通知 reload_data',
        timeout: const Timeout(Duration(seconds: 45)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int grenadeId1;
      late int grenadeId2;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r61_01_');
        realIsar = await _openTestIsar(
          tempDir,
          'r61_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          title: 'R61原标题一',
          type: GrenadeType.smoke,
          xRatio: 0.25,
          yRatio: 0.35,
        );
        final g2 = Grenade(
          title: 'R61原标题二',
          type: GrenadeType.smoke,
          xRatio: 0.45,
          yRatio: 0.55,
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.putAll([g1, g2]);
          g1.layer.value = layer;
          await g1.layer.save();
          g2.layer.value = layer;
          await g2.layer.save();
          layer.grenades.addAll([g1, g2]);
          await layer.grenades.save();
        });
        grenadeId1 = g1.id;
        grenadeId2 = g2.id;
      });

      final overlayServer = _R61RecordingOverlayServer(
        realIsar,
        SettingsService(),
      );
      app_globals.globalOverlayServer = overlayServer;
      addTearDown(() => app_globals.globalOverlayServer = null);

      final proxyIsar = _R61DetailIsarProxy(realIsar);
      var beforeGateEnabled = false;
      var beforeEntered = Completer<void>();
      var beforeGate = Completer<void>();
      var afterGateEnabled = false;
      var afterEntered = Completer<void>();
      var afterGate = Completer<void>();

      proxyIsar.onBeforeWriteTxn = () async {
        if (!beforeGateEnabled) return;
        if (!beforeEntered.isCompleted) beforeEntered.complete();
        await beforeGate.future;
      };
      proxyIsar.onAfterWriteTxn = () async {
        if (!afterGateEnabled) return;
        if (!afterEntered.isCompleted) afterEntered.complete();
        await afterGate.future;
      };

      try {
        Future<BuildContext> openDetail(int targetId) async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(proxyIsar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: Scaffold(
                  body: Builder(
                    builder: (rootCtx) => Center(
                      child: ElevatedButton(
                        onPressed: () {
                          Navigator.of(rootCtx).push(
                            MaterialPageRoute<void>(
                              builder: (_) => GrenadeDetailScreen(
                                grenadeId: targetId,
                                isEditing: true,
                              ),
                            ),
                          );
                        },
                        child: const Text('进入详情'),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('进入详情'));
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byTooltip('保存标题').evaluate().isNotEmpty) break;
          }
          expect(find.byType(GrenadeDetailScreen), findsOneWidget);
          return tester.element(find.byType(GrenadeDetailScreen));
        }

        // 1) 点保存标题在写事务未提交前触发返回，必须弹出未保存确认且放弃修改后拦截脏写、不发 reload_data
        var detailCtx = await openDetail(grenadeId1);
        await tester.enterText(find.byType(TextField).first, 'R61未提交新标题');
        await tester.pump();

        beforeGateEnabled = true;
        beforeEntered = Completer<void>();
        beforeGate = Completer<void>();
        await tester.tap(find.byTooltip('保存标题'));
        await tester.pump();
        for (var i = 0; i < 40 && !beforeEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(beforeEntered.isCompleted, isTrue);

        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('标题未保存').evaluate().isNotEmpty) break;
        }
        expect(find.text('标题未保存'), findsOneWidget);
        expect(overlayServer.commands, isEmpty);

        await tester.tap(find.text('放弃修改'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        expect(find.byType(GrenadeDetailScreen), findsNothing);

        beforeGateEnabled = false;
        beforeGate.complete();
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(realIsar.grenades.getSync(grenadeId1)?.title, 'R61原标题一');
        expect(overlayServer.commands, isEmpty);

        // 2) 写事务失败（关库拦截）时不提前修改 _originalTitle，仍保留未保存提示
        detailCtx = await openDetail(grenadeId1);
        await tester.enterText(find.byType(TextField).first, 'R61失败后保留未保存');
        await tester.pump();

        proxyIsar.closeBeforeThrow = true;
        proxyIsar.throwOnWriteTxn = true;
        await tester.tap(find.byTooltip('保存标题'));
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        proxyIsar.throwOnWriteTxn = false;
        proxyIsar.closeBeforeThrow = false;
        proxyIsar.forceClosed = false;
        expect(realIsar.grenades.getSync(grenadeId1)?.title, 'R61原标题一');
        expect(overlayServer.commands, isEmpty);

        unawaited(Navigator.maybePop(detailCtx));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('标题未保存').evaluate().isNotEmpty) break;
        }
        expect(find.text('标题未保存'), findsOneWidget);
        await tester.tap(find.text('保存并退出'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        expect(realIsar.grenades.getSync(grenadeId1)?.title, 'R61失败后保留未保存');
        expect(overlayServer.commands, ['reload_data']);
        overlayServer.commands.clear();

        // 3) 写前未删除且事务已提交后页面销毁，仍通知 reload_data
        await openDetail(grenadeId2);
        await tester.enterText(find.byType(TextField).first, 'R61落库后销毁标题');
        await tester.pump();

        afterGateEnabled = true;
        afterEntered = Completer<void>();
        afterGate = Completer<void>();
        await tester.tap(find.byTooltip('保存标题'));
        await tester.pump();
        for (var i = 0; i < 40 && !afterEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(afterEntered.isCompleted, isTrue);

        await tester.pumpWidget(const SizedBox.shrink());
        afterGateEnabled = false;
        afterGate.complete();
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (overlayServer.commands.contains('reload_data')) break;
        }
        expect(realIsar.grenades.getSync(grenadeId2)?.title, 'R61落库后销毁标题');
        expect(overlayServer.commands, contains('reload_data'));
        expect(tester.takeException(), isNull);
      } finally {
        beforeGateEnabled = false;
        afterGateEnabled = false;
        if (!beforeGate.isCompleted) beforeGate.complete();
        if (!afterGate.isCompleted) afterGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 8; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.writeTxn(() async {});
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets('R61-02 并发连续切换道具类型串行保序落库、保留穿点占位坐标且不静默丢弃切回',
        timeout: const Timeout(Duration(seconds: 45)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late int placeholderId;
      late int switchBackId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r61_02_');
        realIsar = await _openTestIsar(
          tempDir,
          'r61_02_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final gPlaceholder = Grenade(
          title: 'R61占位连切烟',
          type: GrenadeType.smoke,
          xRatio: 0.42,
          yRatio: 0.58,
        )
          ..impactXRatio = 0.42
          ..impactYRatio = 0.58;
        final gSwitchBack = Grenade(
          title: 'R61切回防丢烟',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.3,
        )
          ..impactXRatio = 0.7
          ..impactYRatio = 0.6;
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(map);
          await realIsar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          await realIsar.grenades.putAll([gPlaceholder, gSwitchBack]);
          gPlaceholder.layer.value = layer;
          await gPlaceholder.layer.save();
          gSwitchBack.layer.value = layer;
          await gSwitchBack.layer.save();
        });
        placeholderId = gPlaceholder.id;
        switchBackId = gSwitchBack.id;
      });

      var firstGateEnabled = false;
      var firstEntered = Completer<void>();
      var firstGate = Completer<void>();
      final writeTypes = <int>[];
      final gateIsar = _R61DetailIsarProxy(
        realIsar,
        onBeforeWriteTxn: () async {
          if (!firstGateEnabled) return;
          firstGateEnabled = false;
          if (!firstEntered.isCompleted) firstEntered.complete();
          await firstGate.future;
        },
        onAfterWriteTxn: () async {
          final targetId = writeTypes.length < 2 ? placeholderId : switchBackId;
          final persisted = await realIsar.grenades.get(targetId);
          if (persisted != null) {
            writeTypes.add(persisted.type);
          }
        },
      );

      try {
        // 1) 占位态并发连切 smoke -> wallbang -> flash，闪光弹必须保留占位坐标 (0.42, 0.58)
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                key: const ValueKey('r61_placeholder_switch'),
                grenadeId: placeholderId,
                isEditing: true,
                pickThrowPoint: true,
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('尚未设置投掷点').evaluate().isNotEmpty) break;
        }
        expect(find.text('尚未设置投掷点'), findsOneWidget);

        firstGateEnabled = true;
        firstEntered = Completer<void>();
        firstGate = Completer<void>();
        final header1 = tester.widget<GrenadeDetailHeader>(
          find.byType(GrenadeDetailHeader),
        );
        header1.onTypeChanged(GrenadeType.wallbang);
        await tester.pump();
        for (var i = 0; i < 40 && !firstEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(firstEntered.isCompleted, isTrue);

        // 第一个事务尚未落库时立刻触发切为闪光弹，必须排队等待并使用最新占位缓存恢复坐标
        header1.onTypeChanged(GrenadeType.flash);
        await tester.pump();
        firstGate.complete();

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (writeTypes.length >= 2 &&
              realIsar.grenades.getSync(placeholderId)?.type ==
                  GrenadeType.flash &&
              find.text('尚未设置投掷点').evaluate().isNotEmpty) {
            break;
          }
        }
        final finalPlaceholder = realIsar.grenades.getSync(placeholderId)!;
        expect(writeTypes, [GrenadeType.wallbang, GrenadeType.flash]);
        expect(finalPlaceholder.type, GrenadeType.flash);
        expect(finalPlaceholder.xRatio, closeTo(0.42, 1e-6));
        expect(finalPlaceholder.yRatio, closeTo(0.58, 1e-6));
        expect(finalPlaceholder.impactXRatio, closeTo(0.42, 1e-6));
        expect(finalPlaceholder.impactYRatio, closeTo(0.58, 1e-6));
        expect(find.text('尚未设置投掷点'), findsOneWidget);

        // 2) 并发连切 smoke -> flash -> smoke，切回烟雾弹不得因旧内存态被静默丢弃
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(gateIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: GrenadeDetailScreen(
                key: const ValueKey('r61_switch_back'),
                grenadeId: switchBackId,
                isEditing: true,
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('修改爆点').evaluate().isNotEmpty) break;
        }

        firstGateEnabled = true;
        firstEntered = Completer<void>();
        firstGate = Completer<void>();
        final header2 = tester.widget<GrenadeDetailHeader>(
          find.byType(GrenadeDetailHeader),
        );
        header2.onTypeChanged(GrenadeType.flash);
        await tester.pump();
        for (var i = 0; i < 40 && !firstEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(firstEntered.isCompleted, isTrue);

        header2.onTypeChanged(GrenadeType.smoke);
        await tester.pump();
        firstGate.complete();

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (writeTypes.length >= 4 &&
              realIsar.grenades.getSync(switchBackId)?.type ==
                  GrenadeType.smoke &&
              tester
                      .widget<GrenadeDetailHeader>(
                        find.byType(GrenadeDetailHeader),
                      )
                      .grenadeType ==
                  GrenadeType.smoke) {
            break;
          }
        }
        final finalSwitchBack = realIsar.grenades.getSync(switchBackId)!;
        expect(
          writeTypes,
          [
            GrenadeType.wallbang,
            GrenadeType.flash,
            GrenadeType.flash,
            GrenadeType.smoke,
          ],
        );
        expect(finalSwitchBack.type, GrenadeType.smoke);
        expect(tester.takeException(), isNull);
      } finally {
        firstGateEnabled = false;
        if (!firstGate.isCompleted) firstGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 8; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.writeTxn(() async {});
            await realIsar.close(deleteFromDisk: false);
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });
  });

  group('R63 详情页与导入详情窄屏高倍缩放零溢出回归', () {
    Future<List<FlutterErrorDetails>> runWithErrorCapture(
      Future<void> Function() body,
    ) async {
      final errors = <FlutterErrorDetails>[];
      final oldHandler = FlutterError.onError;
      FlutterError.onError = (details) {
        errors.add(details);
      };
      try {
        await body();
      } finally {
        FlutterError.onError = oldHandler;
      }
      return errors;
    }

    Widget wrapViewport({
      required double scale,
      required Widget child,
    }) {
      return MaterialApp(
        theme: AppTheme.dark(),
        builder: (context, inner) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
          ),
          child: inner!,
        ),
        home: Scaffold(body: child),
      );
    }

    testWidgets(
      'R63-01 ImpactPointSectionCard 非编辑态已设点位在 320x640 @ 3.0x 与 1.0x 零溢出且可点击查看',
      (tester) async {
        addTearDown(tester.view.reset);

        for (final scale in const [1.0, 3.0]) {
          for (final type in const [GrenadeType.smoke, GrenadeType.wallbang]) {
            var viewCount = 0;
            final grenade = Grenade(
              title: '测试道具',
              type: type,
              xRatio: 0.25,
              yRatio: 0.35,
            )
              ..impactXRatio = 0.65
              ..impactYRatio = 0.75;

            tester.view.physicalSize = const Size(320, 640);
            tester.view.devicePixelRatio = 1.0;

            final errors = await runWithErrorCapture(() async {
              await tester.pumpWidget(
                wrapViewport(
                  scale: scale,
                  child: ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      ImpactPointSectionCard(
                        grenade: grenade,
                        isEditing: false,
                        pickThrowPoint: false,
                        onViewImpactPoint: () => viewCount++,
                        onPickThrowPoint: () {},
                        onPickImpactPoint: () {},
                        onClearImpactPoint: () {},
                        onDrawImpactArea: () {},
                      ),
                    ],
                  ),
                ),
              );
              await tester.pumpAndSettle();
            });

            expect(errors, isEmpty);
            expect(tester.takeException(), isNull);
            final setFinder = find.text('已设置');
            final viewFinder = find.text('查看');
            expect(setFinder, findsOneWidget);
            expect(viewFinder, findsOneWidget);

            final setRect = tester.getRect(setFinder);
            final viewRect = tester.getRect(viewFinder);
            expect(setRect.left, greaterThanOrEqualTo(0));
            expect(setRect.right, lessThanOrEqualTo(320));
            expect(viewRect.left, greaterThanOrEqualTo(0));
            expect(viewRect.right, lessThanOrEqualTo(320));

            if (scale == 1.0) {
              expect(
                  (setRect.center.dy - viewRect.center.dy).abs(), lessThan(8));
            }

            await tester.tap(viewFinder);
            await tester.pump();
            expect(viewCount, 1);
          }
        }
      },
    );

    testWidgets(
      'R63-02 ImpactPointSectionCard 编辑态 throwMode && canClear 在 320x640 @ 3.0x 与 1.0x 零溢出且按钮可点击',
      (tester) async {
        addTearDown(tester.view.reset);

        for (final scale in const [1.0, 3.0]) {
          var pickThrowCount = 0;
          var clearCount = 0;
          var drawAreaCount = 0;
          final grenade = Grenade(
            title: '投掷点烟雾',
            type: GrenadeType.smoke,
            xRatio: 0.2,
            yRatio: 0.2,
          )
            ..impactXRatio = 0.6
            ..impactYRatio = 0.6;

          tester.view.physicalSize = const Size(320, 640);
          tester.view.devicePixelRatio = 1.0;

          final errors = await runWithErrorCapture(() async {
            await tester.pumpWidget(
              wrapViewport(
                scale: scale,
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    ImpactPointSectionCard(
                      grenade: grenade,
                      isEditing: true,
                      pickThrowPoint: true,
                      onViewImpactPoint: () {},
                      onPickThrowPoint: () => pickThrowCount++,
                      onPickImpactPoint: () {},
                      onClearImpactPoint: () => clearCount++,
                      onDrawImpactArea: () => drawAreaCount++,
                    ),
                  ],
                ),
              ),
            );
            await tester.pumpAndSettle();
          });

          expect(errors, isEmpty);
          expect(tester.takeException(), isNull);

          final throwBtn = find.text('修改投掷点');
          final clearBtn = find.text('清除爆点');
          final drawBtn = find.text('绘制爆点范围');
          expect(throwBtn, findsOneWidget);
          expect(clearBtn, findsOneWidget);
          expect(drawBtn, findsOneWidget);

          final throwRect = tester.getRect(throwBtn);
          final clearRect = tester.getRect(clearBtn);
          final drawRect = tester.getRect(drawBtn);
          for (final rect in [throwRect, clearRect, drawRect]) {
            expect(rect.left, greaterThanOrEqualTo(0));
            expect(rect.right, lessThanOrEqualTo(320));
          }

          if (scale == 1.0) {
            expect(
                (throwRect.center.dy - clearRect.center.dy).abs(), lessThan(8));
          } else {
            expect(clearRect.top, greaterThanOrEqualTo(throwRect.bottom));
          }

          await tester.tap(throwBtn);
          await tester.tap(clearBtn);
          await tester.tap(drawBtn);
          await tester.pump();
          expect(pickThrowCount, 1);
          expect(clearCount, 1);
          expect(drawAreaCount, 1);
        }
      },
    );

    testWidgets(
      'R63-03 GrenadeStepCard 编辑态在 320x640 @ 3.0x 含 #100 零溢出且不零宽挤压',
      (tester) async {
        addTearDown(tester.view.reset);

        for (final scenario in const [
          (scale: 1.0, stepIndex: 9, badge: '#10'),
          (scale: 3.0, stepIndex: 9, badge: '#10'),
          (scale: 3.0, stepIndex: 99, badge: '#100'),
        ]) {
          var editCount = 0;
          var addImageCount = 0;
          var addVideoCount = 0;
          var deleteCount = 0;
          final step = GrenadeStep(
            title: '超长步骤标题测试：对齐窗框右上角边缘后起跳并同步左键投掷闪光弹',
            description: '步骤描述',
            stepIndex: scenario.stepIndex,
          )..id = scenario.stepIndex + 1;

          tester.view.physicalSize = const Size(320, 640);
          tester.view.devicePixelRatio = 1.0;

          final errors = await runWithErrorCapture(() async {
            await tester.pumpWidget(
              wrapViewport(
                scale: scenario.scale,
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    GrenadeStepCard(
                      step: step,
                      isEditing: true,
                      onEditStep: () => editCount++,
                      onAddImage: () => addImageCount++,
                      onAddVideo: () => addVideoCount++,
                      onDeleteStep: () => deleteCount++,
                      onSwapMediaOrder: (_, __) {},
                      onOpenFullscreenImage: (_) {},
                      onEditImage: (_) {},
                      onDeleteMedia: (_) {},
                    ),
                  ],
                ),
              ),
            );
            await tester.pumpAndSettle();
          });

          expect(errors, isEmpty);
          expect(tester.takeException(), isNull);

          final badgeFinder = find.text(scenario.badge);
          final titleFinder = find.text(step.title);
          expect(badgeFinder, findsOneWidget);
          expect(titleFinder, findsOneWidget);

          final badgeRect = tester.getRect(badgeFinder);
          final titleRect = tester.getRect(titleFinder);
          expect(badgeRect.right, lessThanOrEqualTo(320));
          expect(titleRect.right, lessThanOrEqualTo(320));

          if (scenario.scale == 1.0) {
            expect(titleRect.top, lessThan(badgeRect.bottom));
          } else {
            expect(titleRect.top, greaterThan(badgeRect.bottom));
            expect(titleRect.width, greaterThanOrEqualTo(200));
          }

          for (final tooltip in const ['编辑步骤', '追加图片', '追加视频', '删除步骤']) {
            final btnFinder = find.byTooltip(tooltip);
            expect(btnFinder, findsOneWidget);
            final btnRect = tester.getRect(btnFinder);
            expect(btnRect.width, lessThanOrEqualTo(36));
            expect(btnRect.height, lessThanOrEqualTo(36));
            expect(btnRect.right, lessThanOrEqualTo(320));
            await tester.tap(btnFinder);
          }
          await tester.pump();
          expect(editCount, 1);
          expect(addImageCount, 1);
          expect(addVideoCount, 1);
          expect(deleteCount, 1);
        }
      },
    );

    testWidgets(
      'R63-04 GrenadeResponsiveStepLayout 窄屏步骤导航栏 1.0x 保持 58px 且 2.0x-3.0x 自适应不裁剪',
      (tester) async {
        addTearDown(tester.view.reset);

        for (final scale in const [1.0, 2.0, 3.0]) {
          GrenadeStep? selectedStep;
          final steps = [
            GrenadeStep(title: '站位对齐门框边缘', description: '', stepIndex: 0)
              ..id = 1,
            GrenadeStep(title: '准星瞄准天线顶端', description: '', stepIndex: 1)
              ..id = 2,
          ];

          tester.view.physicalSize = const Size(320, 640);
          tester.view.devicePixelRatio = 1.0;

          final errors = await runWithErrorCapture(() async {
            await tester.pumpWidget(
              wrapViewport(
                scale: scale,
                child: GrenadeResponsiveStepLayout(
                  steps: steps,
                  onSelectStep: (step) => selectedStep = step,
                  content: const Center(child: Text('内容区域')),
                ),
              ),
            );
            await tester.pumpAndSettle();
          });

          expect(errors, isEmpty);
          expect(tester.takeException(), isNull);

          final listFinder = find.byType(ListView);
          final chipFinder = find.byType(ActionChip).first;
          final labelFinder = find.text('站位对齐门框边缘');
          expect(listFinder, findsOneWidget);
          expect(chipFinder, findsOneWidget);
          expect(labelFinder, findsOneWidget);

          final navRect = tester.getRect(listFinder);
          final chipRect = tester.getRect(chipFinder);
          final labelRect = tester.getRect(labelFinder);
          if (scale == 1.0) {
            expect(navRect.height, 58.0);
          } else {
            expect(navRect.height, greaterThan(58.0));
          }
          expect(chipRect.top, greaterThanOrEqualTo(navRect.top));
          expect(chipRect.bottom, lessThanOrEqualTo(navRect.bottom));
          expect(labelRect.top, greaterThanOrEqualTo(chipRect.top));
          expect(labelRect.bottom, lessThanOrEqualTo(chipRect.bottom));

          await tester.tap(chipFinder);
          await tester.pump();
          expect(selectedStep?.id, 1);
        }
      },
    );

    testWidgets(
      'R63-05 ImportHistoryDetailScreen 顶部卡片时间行与多位统计栏在 320x640 @ 3.0x 与 1.0x 零溢出',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late int historyId;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r63_hist_');
          isar = await _openTestIsar(tempDir, 'r63_hist');
          final map = GameMap(name: 'Mirage', backgroundPath: 'bg.png');
          final layer = MapLayer(
            name: 'Default',
            assetPath: 'layer.png',
            sortOrder: 0,
          );
          final grenade = Grenade(
            title: '导入测试烟雾弹',
            type: GrenadeType.smoke,
            xRatio: 0.3,
            yRatio: 0.4,
          );
          final history = ImportHistory(
            fileName: 'lan_sync_test_package_20261202.csg',
            importedAt: DateTime(2026, 12, 2, 17, 55),
            newCount: 12345,
            updatedCount: 67890,
            skippedCount: 99999,
          );
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            layer.map.value = map;
            await isar.mapLayers.put(layer);
            await layer.map.save();
            grenade.layer.value = layer;
            await isar.grenades.put(grenade);
            await grenade.layer.save();
            historyId = await isar.importHistorys.put(history);
            history.grenades.add(grenade);
            await history.grenades.save();
          });
        });

        try {
          for (final scale in const [1.0, 3.0]) {
            tester.view.physicalSize = const Size(320, 640);
            tester.view.devicePixelRatio = 1.0;

            final errors = await runWithErrorCapture(() async {
              await tester.pumpWidget(
                ProviderScope(
                  overrides: [isarProvider.overrideWithValue(isar)],
                  child: MaterialApp(
                    key: ValueKey('r63_hist_app_$scale'),
                    theme: AppTheme.dark(),
                    builder: (context, inner) => MediaQuery(
                      data: MediaQuery.of(context).copyWith(
                        textScaler: TextScaler.linear(scale),
                      ),
                      child: inner!,
                    ),
                    home: ImportHistoryDetailScreen(historyId: historyId),
                  ),
                ),
              );
              for (var i = 0; i < 40; i++) {
                await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 20)),
                );
                await tester.pump(const Duration(milliseconds: 20));
                if (find.text('12345').evaluate().isNotEmpty) break;
              }
              await tester.pumpAndSettle();
            });

            expect(errors, isEmpty);
            expect(tester.takeException(), isNull);

            for (final text in const [
              '2026-12-02 17:55',
              '新增',
              '12345',
              '更新',
              '67890',
              '跳过',
              '99999',
            ]) {
              final finder = find.text(text);
              expect(finder, findsOneWidget);
              final rect = tester.getRect(finder);
              expect(rect.left, greaterThanOrEqualTo(0));
              expect(rect.right, lessThanOrEqualTo(320));
            }

            if (scale == 1.0) {
              final newY = tester.getRect(find.text('新增')).center.dy;
              final updY = tester.getRect(find.text('更新')).center.dy;
              final skipY = tester.getRect(find.text('跳过')).center.dy;
              expect((newY - updY).abs(), lessThan(2));
              expect((updY - skipY).abs(), lessThan(2));
            }
          }
        } finally {
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close();
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        }
      },
    );

    testWidgets(
      'R11-2 GrenadeDetailScreen 编辑态在 360x568@1.0x 与 320x568@3.0x 滚到底部时页脚不被扩展 FAB 遮挡',
      (tester) async {
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late int grenadeId;

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          tempDir = await Directory.systemTemp.createTemp('gh_r11_2_detail_');
          isar = await _openTestIsar(
            tempDir,
            'r11_2_detail_${DateTime.now().microsecondsSinceEpoch}',
          );

          late int mapId;
          late String mapName;
          await isar.writeTxn(() async {
            final map = GameMap(name: 'Mirage', backgroundPath: '');
            final layer =
                MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            final g = Grenade(
              title: 'R11-2 页脚遮挡测试',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.4,
              yRatio: 0.4,
            )
              ..author = 'Tester'
              ..sourceUrl = 'https://example.com/grenade-source';
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            await isar.grenades.put(g);
            g.layer.value = layer;
            await g.layer.save();
            for (var i = 0; i < 4; i++) {
              final step = GrenadeStep(
                stepIndex: i,
                title: '第 ${i + 1} 步瞄点说明',
                description: '用于将步骤列表高度撑开到需要滚动到底部的位置（第 ${i + 1} 步）',
              );
              await isar.grenadeSteps.put(step);
              step.grenade.value = g;
              await step.grenade.save();
              g.steps.add(step);
            }
            await g.steps.save();
            mapId = map.id;
            mapName = map.name;
            grenadeId = g.id;
          });
          await TagService(isar).initializeSystemTags(mapId, mapName);
        });

        final verticalListFinder = find.byWidgetPredicate(
          (w) => w is ListView && w.scrollDirection == Axis.vertical,
        );

        Future<void> waitLoaded() async {
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (verticalListFinder.evaluate().isNotEmpty) {
              break;
            }
          }
          expect(verticalListFinder, findsOneWidget);
        }

        try {
          for (final spec in const [
            (size: Size(360, 568), scale: 1.0),
            (size: Size(320, 568), scale: 3.0),
          ]) {
            tester.view.physicalSize = spec.size;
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
                    theme: AppTheme.dark(),
                    builder: (ctx, child) => MediaQuery(
                      data: MediaQuery.of(ctx).copyWith(
                        size: spec.size,
                        textScaler: TextScaler.linear(spec.scale),
                      ),
                      child: child!,
                    ),
                    home: GrenadeDetailScreen(
                      key: ValueKey('r11_2_${spec.size.width}_${spec.scale}'),
                      grenadeId: grenadeId,
                      isEditing: true,
                    ),
                  ),
                ),
              );
              await waitLoaded();

              expect(verticalListFinder, findsOneWidget);
              final scrollableState = tester.state<ScrollableState>(
                find.descendant(
                  of: verticalListFinder,
                  matching: find.byType(Scrollable),
                ),
              );
              // 懒加载列表滚动至真实 maxScrollExtent 稳定为止
              var prevExtent = -1.0;
              for (var i = 0; i < 12; i++) {
                final maxExtent = scrollableState.position.maxScrollExtent;
                scrollableState.position.jumpTo(maxExtent);
                await tester.pump();
                if ((scrollableState.position.maxScrollExtent - prevExtent)
                        .abs() <
                    0.5) {
                  break;
                }
                prevExtent = scrollableState.position.maxScrollExtent;
              }
              await tester.pump();

              final fabRect = tester.getRect(find.byType(FloatingActionButton));
              final footerRect =
                  tester.getRect(find.byType(GrenadeDetailFooter));
              expect(
                footerRect.bottom,
                lessThanOrEqualTo(fabRect.top),
                reason: '${spec.size} @ ${spec.scale}x 下页脚底部不应被扩展 FAB 遮挡',
              );

              if (spec.scale == 1.0) {
                await tester.tap(find.textContaining('出处:'));
                await tester.pump();
                await tester.pump(const Duration(milliseconds: 250));
                expect(find.text('编辑原始出处'), findsOneWidget);
                Navigator.of(tester.element(find.text('编辑原始出处'))).pop();
                await tester.pump();
                await tester.pump(const Duration(milliseconds: 250));
              }

              expect(flutterErrors, isEmpty);
              expect(tester.takeException(), isNull);
            } finally {
              FlutterError.onError = prevOnError;
            }
          }

          // 验证只读态保持原有 const EdgeInsets.all(16)
          tester.view.physicalSize = const Size(360, 568);
          tester.view.devicePixelRatio = 1.0;
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: GrenadeDetailScreen(
                  key: const ValueKey('r11_2_readonly'),
                  grenadeId: grenadeId,
                  isEditing: false,
                ),
              ),
            ),
          );
          await waitLoaded();
          final readOnlyListView = tester.widget<ListView>(verticalListFinder);
          expect(readOnlyListView.padding, const EdgeInsets.all(16));
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          for (var i = 0; i < 8; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 25));
          }
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.writeTxn(() async {});
              await isar.close(deleteFromDisk: false);
            }
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        }
      },
    );

    testWidgets(
      'R15-1 详情页切换阵营标签、修改标题与删除步骤对未来 updatedAt 道具均严格单调递增且不被 _markAsLocallyEdited 倒退覆盖',
      (tester) async {
        addTearDown(tester.view.reset);
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;

        late Directory tempDir;
        late Isar isar;
        late int grenadeId;
        late String ctRoleTagName;
        final futureBase = DateTime.now().add(const Duration(seconds: 30));

        await tester.runAsync(() async {
          await _initIsarCoreForTest();
          SharedPreferences.setMockInitialValues({});
          tempDir = await Directory.systemTemp.createTemp('gh_r15_1_detail_');
          isar = await _openTestIsar(
            tempDir,
            'r15_1_detail_${DateTime.now().microsecondsSinceEpoch}',
          );

          late int mapId;
          late String mapName;
          await isar.writeTxn(() async {
            final map = GameMap(name: 'Mirage', backgroundPath: '');
            final layer =
                MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            final g = Grenade(
              title: 'R15-1 原始标题',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.4,
              yRatio: 0.4,
              updated: futureBase,
            );
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            await isar.grenades.put(g);
            g.layer.value = layer;
            await g.layer.save();
            final step = GrenadeStep(
              stepIndex: 0,
              title: '步骤一',
              description: '待删除步骤',
            );
            await isar.grenadeSteps.put(step);
            step.grenade.value = g;
            await step.grenade.save();
            g.steps.add(step);
            await g.steps.save();
            mapId = map.id;
            mapName = map.name;
            grenadeId = g.id;
          });
          await TagService(isar).initializeSystemTags(mapId, mapName);
          final roleTags = await isar.tags
              .filter()
              .mapIdEqualTo(mapId)
              .dimensionEqualTo(TagDimension.role)
              .findAll();
          ctRoleTagName =
              roleTags.firstWhere((t) => t.name.contains('CT')).name;
        });

        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: GrenadeDetailScreen(
                  grenadeId: grenadeId,
                  isEditing: true,
                ),
              ),
            ),
          );
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.text(ctRoleTagName).evaluate().isNotEmpty &&
                find.byTooltip('删除步骤').evaluate().isNotEmpty) {
              break;
            }
          }
          expect(find.text(ctRoleTagName), findsOneWidget);

          // 1) 点击角色标签切换阵营（_toggleRoleTag）
          await tester.tap(find.text(ctRoleTagName));
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            final current = isar.grenades.getSync(grenadeId)!;
            if (current.team == TeamType.ct) break;
          }
          final afterRole = isar.grenades.getSync(grenadeId)!;
          expect(afterRole.team, TeamType.ct);
          expect(
            afterRole.updatedAt.millisecondsSinceEpoch,
            greaterThan(futureBase.millisecondsSinceEpoch),
          );

          // 2) 修改标题并保存（_mutateGrenadeFields）
          await tester.enterText(
            find.byType(TextField).first,
            'R15-1 更新后标题',
          );
          await tester.tap(find.byTooltip('保存标题'));
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (isar.grenades.getSync(grenadeId)!.title == 'R15-1 更新后标题') {
              break;
            }
          }
          final afterTitle = isar.grenades.getSync(grenadeId)!;
          expect(afterTitle.title, 'R15-1 更新后标题');
          expect(
            afterTitle.updatedAt.millisecondsSinceEpoch,
            greaterThan(afterRole.updatedAt.millisecondsSinceEpoch),
          );

          // 3) 删除步骤：DataService.deleteStep 后 _markAsLocallyEdited 不得倒退覆写时间戳
          await tester.tap(find.byTooltip('删除步骤'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          expect(find.byType(AlertDialog), findsOneWidget);
          await tester.tap(find.widgetWithText(TextButton, '删除'));
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.byTooltip('删除步骤').evaluate().isEmpty) break;
          }
          final afterDeleteStep = isar.grenades.getSync(grenadeId)!;
          expect(
            afterDeleteStep.updatedAt.millisecondsSinceEpoch,
            greaterThan(afterTitle.updatedAt.millisecondsSinceEpoch),
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          for (var i = 0; i < 8; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 25));
          }
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.writeTxn(() async {});
              await isar.close(deleteFromDisk: false);
            }
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        }
      },
    );

    testWidgets(
      'R15-3 GrenadeDetailHeader 编辑态 DropdownButton 设置 itemHeight: null 在 3.0x 下不被硬裁剪且 1.0x 维持 48px',
      (tester) async {
        addTearDown(tester.view.reset);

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
              MaterialApp(
                theme: AppTheme.dark(),
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(320, 568),
                    textScaler: TextScaler.linear(scale),
                  ),
                  child: child!,
                ),
                home: Scaffold(
                  body: GrenadeDetailHeader(
                    isEditing: true,
                    grenadeType: GrenadeType.smoke,
                    grenadeTeam: TeamType.t,
                    stepCount: 2,
                    onTypeChanged: (_) {},
                  ),
                ),
              ),
            );
            await tester.pump();

            final dropdownFinder = find.byType(DropdownButton<int>);
            expect(dropdownFinder, findsOneWidget);
            final dropdown = tester.widget<DropdownButton<int>>(dropdownFinder);
            expect(dropdown.itemHeight, isNull);
            final closedRect = tester.getRect(dropdownFinder);
            if (scale == 1.0) {
              expect(closedRect.height, closeTo(48.0, 0.5));
            } else {
              expect(closedRect.height, greaterThanOrEqualTo(60.0));
              await tester.tap(dropdownFinder);
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 250));
              final flashItemRect = tester.getRect(find.text('闪光').last);
              expect(flashItemRect.height, greaterThanOrEqualTo(44.0));
              final menuItemBox = tester.getRect(
                find
                    .ancestor(
                      of: find.text('闪光').last,
                      matching: find.byType(InkWell),
                    )
                    .first,
              );
              expect(menuItemBox.height, greaterThanOrEqualTo(60.0));
              Navigator.of(tester.element(find.text('闪光').last)).pop();
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 250));
            }

            expect(flutterErrors, isEmpty);
            expect(tester.takeException(), isNull);
          } finally {
            FlutterError.onError = prevOnError;
          }
        }
      },
    );
  });
}

class _DetailFakeVideoPlayerPlatform extends VideoPlayerPlatform {
  int _nextId = 1;
  final Map<int, StreamController<VideoEvent>> _streams = {};
  Duration Function(DataSource dataSource) durationBuilder;

  _DetailFakeVideoPlayerPlatform({required this.durationBuilder});

  Future<void> closeAll() async {
    for (final ctrl in _streams.values) {
      if (!ctrl.isClosed) {
        await ctrl.close();
      }
    }
    _streams.clear();
  }

  @override
  Future<void> init() async {}

  @override
  Future<void> dispose(int playerId) async {
    final ctrl = _streams.remove(playerId);
    if (ctrl != null && !ctrl.isClosed) {
      await ctrl.close();
    }
  }

  @override
  Future<int?> create(DataSource dataSource) async {
    final id = _nextId++;
    final ctrl = StreamController<VideoEvent>();
    _streams[id] = ctrl;
    ctrl.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: durationBuilder(dataSource),
        size: const Size(640, 360),
      ),
    );
    return id;
  }

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) =>
      create(options.dataSource);

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) =>
      _streams[playerId]?.stream ?? const Stream<VideoEvent>.empty();

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {}

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;

  @override
  Widget buildView(int playerId) => const SizedBox.shrink();

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const SizedBox.shrink();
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

class _SlowFavoriteFolderService extends FavoriteFolderService {
  final Future<void> Function() onGetFolders;
  final Future<void> Function()? onGetOrCreateDefault;

  _SlowFavoriteFolderService(
    super.isar, {
    required this.onGetFolders,
    this.onGetOrCreateDefault,
  });

  @override
  Future<List<FavoriteFolder>> getFoldersByMap(int mapId) async {
    await onGetFolders();
    return super.getFoldersByMap(mapId);
  }

  @override
  Future<FavoriteFolder> getOrCreateDefaultFolder(
    int mapId, {
    DateTime? timestamp,
  }) async {
    if (onGetOrCreateDefault != null) {
      await onGetOrCreateDefault!();
    }
    return super.getOrCreateDefaultFolder(mapId, timestamp: timestamp);
  }
}

class _DetailCountingNavigatorObserver extends NavigatorObserver {
  int pushedCount = 0;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute != null) {
      pushedCount++;
    }
    super.didPush(route, previousRoute);
  }
}

class _DetailFakeImagePickerPlatform extends ImagePickerPlatform {
  final Future<XFile?> Function() onPickImage;

  _DetailFakeImagePickerPlatform({required this.onPickImage});

  @override
  Future<XFile?> getImageFromSource({
    required ImageSource source,
    ImagePickerOptions options = const ImagePickerOptions(),
  }) =>
      onPickImage();
}

class _DetailFakeUrlLauncherPlatform extends UrlLauncherPlatform {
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

class _R58DetailIsarProxy implements Isar {
  final Isar _real;
  bool forceClosed = false;
  bool throwOnWriteTxn = false;
  bool closeBeforeThrow = false;

  _R58DetailIsarProxy(this._real);

  @override
  IsarCollection<T> collection<T>() => _real.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) async {
    if (throwOnWriteTxn) {
      if (closeBeforeThrow) {
        forceClosed = true;
      }
      throw IsarError('Simulated R58 detail IsarError');
    }
    return _real.writeTxn(callback, silent: silent);
  }

  @override
  bool get isOpen => !forceClosed && _real.isOpen;

  @override
  String get name => _real.name;

  @override
  String? get directory => _real.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _R61RecordingOverlayServer extends OverlayIpcServer {
  final List<String> commands = <String>[];

  _R61RecordingOverlayServer(Isar isar, SettingsService settingsService)
      : super(isar: isar, settingsService: settingsService);

  @override
  void sendCommand(String command, [Map<String, dynamic>? args]) {
    commands.add(command);
  }
}

class _R61DetailIsarProxy implements Isar {
  final Isar _real;
  bool forceClosed = false;
  bool throwOnWriteTxn = false;
  bool closeBeforeThrow = false;
  Future<void> Function()? onBeforeWriteTxn;
  Future<void> Function()? onAfterWriteTxn;

  _R61DetailIsarProxy(
    this._real, {
    this.onBeforeWriteTxn,
    this.onAfterWriteTxn,
  });

  @override
  IsarCollection<T> collection<T>() => _real.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) async {
    if (onBeforeWriteTxn != null) {
      await onBeforeWriteTxn!();
    }
    if (throwOnWriteTxn) {
      if (closeBeforeThrow) {
        forceClosed = true;
      }
      throw IsarError('Simulated R61 detail IsarError');
    }
    final result = await _real.writeTxn(callback, silent: silent);
    if (onAfterWriteTxn != null) {
      await onAfterWriteTxn!();
    }
    return result;
  }

  @override
  bool get isOpen => !forceClosed && _real.isOpen;

  @override
  String get name => _real.name;

  @override
  String? get directory => _real.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
