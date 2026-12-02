import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:chewie/chewie.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/area_draw_screen.dart';
import 'package:grenade_helper/screens/grenade_detail/detail_badges_and_menus.dart';
import 'package:grenade_helper/screens/grenade_detail_screen.dart';
import 'package:grenade_helper/screens/impact_picker/impact_picker_painters.dart';
import 'package:grenade_helper/screens/impact_point_picker_screen.dart';
import 'package:grenade_helper/screens/tag_manager_screen.dart';
import 'package:grenade_helper/services/area_service.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/tag/builtin_area_importer.dart';
import 'package:grenade_helper/services/tag/system_tag_ensurer.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:grenade_helper/theme/app_design_system.dart';
import 'package:grenade_helper/widgets/grenade_tag_editor.dart';
import 'package:grenade_helper/widgets/instant_hide_desktop_video_controls.dart';
import 'package:grenade_helper/widgets/selectable_grenade_list_item.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:photo_view/photo_view.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:video_player/video_player.dart';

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

void main() {
  setUpAll(() async {
    await _initIsarCoreForTest();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('roleTagToTeamType and sortTagsForDisplay map and prioritize role tags',
      () {
    Tag makeTag(String name, int dimension, int sortOrder) => Tag(
          name: name,
          colorValue: 0xFF9C27B0,
          dimension: dimension,
          sortOrder: sortOrder,
          mapId: 1,
        );

    expect(
      roleTagToTeamType(makeTag('通用', TagDimension.role, 0)),
      TeamType.all,
    );
    expect(
      roleTagToTeamType(makeTag('CT方', TagDimension.role, 0)),
      TeamType.ct,
    );
    expect(
      roleTagToTeamType(makeTag('ct', TagDimension.role, 0)),
      TeamType.ct,
    );
    expect(
      roleTagToTeamType(makeTag('T方', TagDimension.role, 0)),
      TeamType.t,
    );
    expect(
      roleTagToTeamType(makeTag('T', TagDimension.role, 0)),
      TeamType.t,
    );
    expect(
      roleTagToTeamType(makeTag('CT方', TagDimension.custom, 0)),
      isNull,
    );

    final unsorted = <Tag>[
      for (int i = 0; i < 15; i++) makeTag('区域$i', TagDimension.area, i),
      makeTag('T方', TagDimension.role, 99),
      makeTag('通用', TagDimension.role, 100),
      makeTag('CT方', TagDimension.role, 98),
    ];

    final sorted = sortTagsForDisplay(unsorted);
    expect(sorted.take(3).map((t) => t.name).toList(), ['通用', 'CT方', 'T方']);
  });

  testWidgets(
      'GrenadeTagEditor falls back to grenade.team without silent DB write and enforces exclusive role sync',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    late Directory tempDir;
    late Isar isar;
    late GameMap map;
    late Tag roleAll;
    late Tag roleCt;
    late Tag roleT;
    late Tag areaTag;
    late Grenade grenade;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_role_tag_');
      isar = await _openTestIsar(tempDir, 'role_tag_test');
      map = GameMap(name: 'Mirage', backgroundPath: '');
      roleAll = Tag(
        name: '通用',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 2,
        mapId: 0,
      );
      roleCt = Tag(
        name: 'CT方',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 1,
        mapId: 0,
      );
      roleT = Tag(
        name: 'T方',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 0,
        mapId: 0,
      );
      areaTag = Tag(
        name: 'A点',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.area,
        isSystem: true,
        sortOrder: 3,
        mapId: 0,
      );
      grenade = Grenade(
        title: 'A1 烟雾',
        type: GrenadeType.smoke,
        team: TeamType.ct,
        hasLocalEdits: false,
        xRatio: 0.3,
        yRatio: 0.4,
      );

      isar.writeTxnSync(() {
        isar.gameMaps.putSync(map);
        for (final tag in [roleAll, roleCt, roleT, areaTag]) {
          tag.mapId = map.id;
        }
        isar.tags.putAllSync([roleAll, roleCt, roleT, areaTag]);
        isar.grenades.putSync(grenade);
        isar.grenadeTags.putSync(
          GrenadeTag(grenadeId: grenade.id, tagId: areaTag.id),
        );
      });
    });

    try {
      var changeCallbacks = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: GrenadeTagEditor(
              grenadeId: grenade.id,
              mapId: map.id,
              tagService: TagService(isar),
              onTagsChanged: () => changeCallbacks++,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () => find.text('2 个已选').evaluate().isNotEmpty,
      );

      expect(find.text('2 个已选'), findsOneWidget);
      expect(find.byIcon(Icons.check), findsNWidgets(2));
      expect(isar.grenades.getSync(grenade.id)?.hasLocalEdits, isFalse);
      expect(isar.grenadeTags.countSync(), 1);

      await tester.tap(find.text('T方'));
      await tester.pump();
      await _pumpUntil(tester, () => changeCallbacks == 1);

      final afterTapT = isar.grenades.getSync(grenade.id);
      final linksAfterT =
          isar.grenadeTags.filter().grenadeIdEqualTo(grenade.id).findAllSync();
      expect(afterTapT?.team, TeamType.t);
      expect(afterTapT?.hasLocalEdits, isTrue);
      expect(linksAfterT.map((e) => e.tagId).toSet(), {areaTag.id, roleT.id});

      await tester.tap(find.text('T方'));
      await tester.pump();
      await _pumpUntil(tester, () => changeCallbacks == 2);

      final afterUntapT = isar.grenades.getSync(grenade.id);
      final linksAfterAll =
          isar.grenadeTags.filter().grenadeIdEqualTo(grenade.id).findAllSync();
      expect(afterUntapT?.team, TeamType.all);
      expect(
          linksAfterAll.map((e) => e.tagId).toSet(), {areaTag.id, roleAll.id});

      await tester.tap(find.text('通用'));
      await tester.pump();
      await _pumpUntil(tester, () => find.text('2 个已选').evaluate().isNotEmpty);

      final afterTapAll = isar.grenades.getSync(grenade.id);
      final linksStayAll =
          isar.grenadeTags.filter().grenadeIdEqualTo(grenade.id).findAllSync();
      expect(afterTapAll?.team, TeamType.all);
      expect(
          linksStayAll.map((e) => e.tagId).toSet(), {areaTag.id, roleAll.id});
      expect(find.text('2 个已选'), findsOneWidget);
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
      'ImpactPointPickerScreen switches between wallbangLineMode and standard impact mode',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    late Directory tempDir;
    late Isar isar;
    late MapLayer layer;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_wallbang_pick_');
      isar = await _openTestIsar(tempDir, 'wallbang_pick_test');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      isar.writeTxnSync(() {
        isar.mapLayers.putSync(layer);
      });
    });

    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: ImpactPointPickerScreen(
              key: const ValueKey('wallbang_edit'),
              grenadeId: 1,
              throwX: 0.25,
              throwY: 0.35,
              layerId: layer.id,
              grenadeType: GrenadeType.wallbang,
              wallbangLineMode: true,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () => find.text('设置穿线方位').evaluate().isNotEmpty,
      );

      expect(find.text('设置穿线方位'), findsOneWidget);
      expect(find.text('穿点'), findsOneWidget);
      expect(find.text('穿线方向'), findsOneWidget);
      expect(find.text('点击地图任意位置设置穿线方位'), findsOneWidget);
      expect(find.byIcon(Icons.north_east_rounded), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(PhotoView),
          matching: find.byIcon(Icons.close),
        ),
        findsNothing,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: ImpactPointPickerScreen(
              key: const ValueKey('wallbang_view'),
              grenadeId: 1,
              initialX: 0.75,
              initialY: 0.65,
              throwX: 0.25,
              throwY: 0.35,
              layerId: layer.id,
              grenadeType: GrenadeType.wallbang,
              readOnly: true,
              wallbangLineMode: true,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () => find.text('查看穿线方位').evaluate().isNotEmpty,
      );

      expect(find.text('查看穿线方位'), findsOneWidget);
      expect(find.text('穿线方向'), findsNothing);
      expect(
        find.descendant(
          of: find.byType(PhotoView),
          matching: find.byIcon(Icons.close),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(PhotoView),
          matching: find.byType(CustomPaint),
        ),
        findsWidgets,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: ImpactPointPickerScreen(
              key: const ValueKey('standard_edit'),
              grenadeId: 1,
              initialX: 0.75,
              initialY: 0.65,
              throwX: 0.25,
              throwY: 0.35,
              layerId: layer.id,
              grenadeType: GrenadeType.smoke,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () => find.text('选择爆点位置').evaluate().isNotEmpty,
      );

      expect(find.text('投掷点'), findsOneWidget);
      expect(find.text('爆点'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(PhotoView),
          matching: find.byIcon(Icons.close),
        ),
        findsOneWidget,
      );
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
      'GrenadeDetailScreen hides top team dropdown in edit mode and handles wallbang line section',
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

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_wallbang_detail_');
      isar = await _openTestIsar(tempDir, 'wallbang_detail_test');
      map = GameMap(name: 'Mirage', backgroundPath: '');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      wallbang = Grenade(
        title: 'B小木门穿点',
        type: GrenadeType.wallbang,
        team: TeamType.ct,
        xRatio: 0.2,
        yRatio: 0.3,
      );

      isar.writeTxnSync(() {
        isar.gameMaps.putSync(map);
        isar.mapLayers.putSync(layer);
        map.layers.add(layer);
        map.layers.saveSync();
        isar.grenades.putSync(wallbang);
        wallbang.layer.value = layer;
        wallbang.layer.saveSync();
      });
    });

    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              key: const ValueKey('edit_empty'),
              grenadeId: wallbang.id,
              isEditing: true,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.text('穿线方位').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      expect(find.byType(DropdownButton<int>), findsOneWidget);
      expect(find.text('穿线方位'), findsOneWidget);
      expect(find.text('尚未设置穿线'), findsOneWidget);
      expect(find.text('设置穿线'), findsOneWidget);
      expect(find.text('绘制爆点范围'), findsNothing);
      expect(find.text('清除'), findsNothing);

      isar.writeTxnSync(() {
        wallbang.impactXRatio = 0.6;
        wallbang.impactYRatio = 0.4;
        isar.grenades.putSync(wallbang);
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              key: const ValueKey('edit_filled'),
              grenadeId: wallbang.id,
              isEditing: true,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.text('修改穿线').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      expect(find.text('方位终点 (0.600, 0.400)'), findsOneWidget);
      expect(find.text('修改穿线'), findsOneWidget);
      expect(find.text('清除'), findsOneWidget);
      expect(find.text('绘制爆点范围'), findsNothing);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              key: const ValueKey('view_filled'),
              grenadeId: wallbang.id,
              isEditing: false,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.text('查看').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      expect(find.text('CT'), findsOneWidget);
      expect(find.text('穿线方位'), findsOneWidget);
      expect(find.text('方位终点 (0.600, 0.400)'), findsOneWidget);
      expect(find.text('查看'), findsOneWidget);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              key: const ValueKey('edit_clear'),
              grenadeId: wallbang.id,
              isEditing: true,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.text('修改穿线').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      await tester.tap(find.text('清除'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('清除穿线'), findsOneWidget);
      expect(find.text('确定要清除已设置的穿线吗？'), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('清除'),
        ),
      );
      await tester.pump();
      await _pumpUntil(
        tester,
        () =>
            find.text('尚未设置穿线').evaluate().isNotEmpty &&
            find.text('穿线已清除').evaluate().isNotEmpty,
      );
      await _pumpUntil(
        tester,
        () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      for (var i = 0; i < 15; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }

      final cleared = isar.grenades.getSync(wallbang.id);
      expect(cleared?.impactXRatio, isNull);
      expect(cleared?.impactYRatio, isNull);
      expect(cleared?.hasLocalEdits, isTrue);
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
      'GrenadeTagEditor cleans dirty role links on tapping 通用 without deleting custom role tags',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    late Directory tempDir;
    late Isar isar;
    late GameMap map;
    late Tag roleAll;
    late Tag roleCt;
    late Tag roleT;
    late Tag customRoleTag;
    late Grenade grenade;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_dirty_role_');
      isar = await _openTestIsar(tempDir, 'dirty_role_test');
      map = GameMap(name: 'Mirage', backgroundPath: '');
      roleAll = Tag(
        name: '通用',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 0,
        mapId: 0,
      );
      roleCt = Tag(
        name: 'CT方',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 1,
        mapId: 0,
      );
      roleT = Tag(
        name: 'T方',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 2,
        mapId: 0,
      );
      customRoleTag = Tag(
        name: '狙击手',
        colorValue: 0xFF2196F3,
        dimension: TagDimension.role,
        isSystem: false,
        sortOrder: 3,
        mapId: 0,
      );
      grenade = Grenade(
        title: '历史脏数据道具',
        type: GrenadeType.smoke,
        team: TeamType.all,
        hasLocalEdits: false,
        xRatio: 0.3,
        yRatio: 0.4,
      );

      isar.writeTxnSync(() {
        isar.gameMaps.putSync(map);
        for (final tag in [roleAll, roleCt, roleT, customRoleTag]) {
          tag.mapId = map.id;
        }
        isar.tags.putAllSync([roleAll, roleCt, roleT, customRoleTag]);
        isar.grenades.putSync(grenade);
        isar.grenadeTags.putAllSync([
          GrenadeTag(grenadeId: grenade.id, tagId: roleCt.id),
          GrenadeTag(grenadeId: grenade.id, tagId: roleT.id),
          GrenadeTag(grenadeId: grenade.id, tagId: customRoleTag.id),
        ]);
      });
    });

    try {
      var changeCallbacks = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: GrenadeTagEditor(
              grenadeId: grenade.id,
              mapId: map.id,
              tagService: TagService(isar),
              onTagsChanged: () => changeCallbacks++,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () => find.text('2 个已选').evaluate().isNotEmpty,
      );

      expect(isar.grenades.getSync(grenade.id)?.hasLocalEdits, isFalse);

      await tester.tap(find.text('通用'));
      await tester.pump();
      await _pumpUntil(tester, () => changeCallbacks == 1);

      final linksAfterClean =
          isar.grenadeTags.filter().grenadeIdEqualTo(grenade.id).findAllSync();
      expect(
        linksAfterClean.map((e) => e.tagId).toSet(),
        {roleAll.id, customRoleTag.id},
      );
      expect(isar.grenades.getSync(grenade.id)?.team, TeamType.all);
      expect(isar.grenades.getSync(grenade.id)?.hasLocalEdits, isTrue);

      await tester.tap(find.text('通用'));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
      expect(changeCallbacks, 1);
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
      'GrenadeDetailScreen aligns read-only role tag fallback and cleans impact data when switching to wallbang',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    late Directory tempDir;
    late Isar isar;
    late GameMap map;
    late MapLayer layer;
    late Tag roleAll;
    late Tag roleCt;
    late Grenade zeroLengthSmoke;
    late Grenade nonZeroSmoke;
    late Grenade steplessNoImpact;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_switch_wallbang_');
      isar = await _openTestIsar(tempDir, 'switch_wallbang_test');
      map = GameMap(name: 'Mirage', backgroundPath: '');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      roleAll = Tag(
        name: '通用',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 0,
        mapId: 0,
      );
      roleCt = Tag(
        name: 'CT方',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 1,
        mapId: 0,
      );
      zeroLengthSmoke = Grenade(
        title: '爆点模式新建烟',
        type: GrenadeType.smoke,
        team: TeamType.ct,
        xRatio: 0.4,
        yRatio: 0.5,
      )
        ..impactXRatio = 0.4
        ..impactYRatio = 0.5
        ..impactAreaStrokes = '[{"points":[[0.4,0.5]],"widthRatio":0.05}]';
      nonZeroSmoke = Grenade(
        title: '普通爆点烟',
        type: GrenadeType.smoke,
        team: TeamType.ct,
        xRatio: 0.2,
        yRatio: 0.3,
      )
        ..impactXRatio = 0.7
        ..impactYRatio = 0.6
        ..impactGroupId = 42
        ..impactAreaStrokes = '[{"points":[[0.7,0.6]],"widthRatio":0.05}]';
      final step = GrenadeStep(title: '站位', description: '测试步骤', stepIndex: 0);
      steplessNoImpact = Grenade(
        title: '无步骤无爆点道具',
        type: GrenadeType.smoke,
        team: TeamType.ct,
        xRatio: 0.25,
        yRatio: 0.25,
      );

      isar.writeTxnSync(() {
        isar.gameMaps.putSync(map);
        roleAll.mapId = map.id;
        roleCt.mapId = map.id;
        isar.tags.putAllSync([roleAll, roleCt]);
        isar.mapLayers.putSync(layer);
        map.layers.add(layer);
        map.layers.saveSync();
        isar.grenades
            .putAllSync([zeroLengthSmoke, nonZeroSmoke, steplessNoImpact]);
        zeroLengthSmoke.layer.value = layer;
        zeroLengthSmoke.layer.saveSync();
        nonZeroSmoke.layer.value = layer;
        nonZeroSmoke.layer.saveSync();
        steplessNoImpact.layer.value = layer;
        steplessNoImpact.layer.saveSync();
        isar.grenadeSteps.putSync(step);
        zeroLengthSmoke.steps.add(step);
        zeroLengthSmoke.steps.saveSync();
      });
    });

    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              key: const ValueKey('readonly_stepless_tags'),
              grenadeId: steplessNoImpact.id,
              isEditing: false,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.text('CT方').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      expect(find.text('CT方'), findsOneWidget);
      expect(find.text('暂无教学步骤'), findsOneWidget);
      expect(find.text('未绑定标签'), findsNothing);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              key: const ValueKey('readonly_fallback'),
              grenadeId: zeroLengthSmoke.id,
              isEditing: false,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.text('CT方').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      expect(find.text('CT方'), findsOneWidget);
      expect(find.text('未绑定标签'), findsNothing);
      expect(isar.grenadeTags.countSync(), 0);
      expect(isar.grenades.getSync(zeroLengthSmoke.id)?.hasLocalEdits, isFalse);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              key: const ValueKey('zero_to_wallbang'),
              grenadeId: zeroLengthSmoke.id,
              isEditing: true,
              pickThrowPoint: true,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.byType(DropdownButton<int>).evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      await tester.tap(find.byType(DropdownButton<int>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('穿点').last);
      await tester.pump();
      await _pumpUntil(
        tester,
        () => find.text('尚未设置穿线').evaluate().isNotEmpty,
      );

      final convertedZero = isar.grenades.getSync(zeroLengthSmoke.id);
      expect(convertedZero?.type, GrenadeType.wallbang);
      expect(convertedZero?.impactXRatio, isNull);
      expect(convertedZero?.impactYRatio, isNull);
      expect(convertedZero?.impactAreaStrokes, isNull);
      expect(find.text('已设置'), findsNothing);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              key: const ValueKey('nonzero_to_wallbang'),
              grenadeId: nonZeroSmoke.id,
              isEditing: true,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.text('修改爆点').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      await tester.tap(find.byType(DropdownButton<int>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('穿点').last);
      await tester.pump();
      await _pumpUntil(
        tester,
        () => find.text('尚未设置穿线').evaluate().isNotEmpty,
      );

      final convertedNonZero = isar.grenades.getSync(nonZeroSmoke.id);
      expect(convertedNonZero?.type, GrenadeType.wallbang);
      expect(convertedNonZero?.impactXRatio, isNull);
      expect(convertedNonZero?.impactYRatio, isNull);
      expect(convertedNonZero?.impactAreaStrokes, isNull);
      expect(convertedNonZero?.impactGroupId, isNull);
      expect(find.text('设置穿线'), findsOneWidget);
      expect(find.text('已设置'), findsNothing);

      // 给穿点设置穿线后再切回普通道具，应同步清除已设置的穿线
      isar.writeTxnSync(() {
        final latest = isar.grenades.getSync(nonZeroSmoke.id)!;
        latest.impactXRatio = 0.8;
        latest.impactYRatio = 0.2;
        isar.grenades.putSync(latest);
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              key: const ValueKey('wallbang_to_smoke'),
              grenadeId: nonZeroSmoke.id,
              isEditing: true,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.text('修改穿线').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      await tester.tap(find.byType(DropdownButton<int>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('烟雾').last);
      await tester.pump();
      await _pumpUntil(
        tester,
        () => find.text('尚未设置爆点').evaluate().isNotEmpty,
      );

      final convertedBack = isar.grenades.getSync(nonZeroSmoke.id);
      expect(convertedBack?.type, GrenadeType.smoke);
      expect(convertedBack?.impactXRatio, isNull);
      expect(convertedBack?.impactYRatio, isNull);
      expect(convertedBack?.impactAreaStrokes, isNull);
      expect(convertedBack?.impactGroupId, isNull);
      expect(find.text('设置爆点'), findsOneWidget);
      expect(find.text('已设置'), findsNothing);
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
      'SelectableGrenadeListItem distinguishes 穿线 and 爆点 badges and AreaService excludes wallbang in impact mode',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    late Directory tempDir;
    late Isar isar;
    late GameMap map;
    late MapLayer layer;
    late Grenade smoke;
    late Grenade wallbang;
    late Grenade zeroWallbang;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_downstream_');
      isar = await _openTestIsar(tempDir, 'downstream_test');
      map = GameMap(name: 'Mirage', backgroundPath: '');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      smoke = Grenade(
        title: 'A点烟',
        type: GrenadeType.smoke,
        xRatio: 0.1,
        yRatio: 0.1,
      )
        ..impactXRatio = 0.5
        ..impactYRatio = 0.5;
      wallbang = Grenade(
        title: 'A点穿点',
        type: GrenadeType.wallbang,
        xRatio: 0.1,
        yRatio: 0.1,
      )
        ..impactXRatio = 0.5
        ..impactYRatio = 0.5;
      zeroWallbang = Grenade(
        title: '零长度穿点',
        type: GrenadeType.wallbang,
        xRatio: 0.5,
        yRatio: 0.5,
      )
        ..impactXRatio = 0.5
        ..impactYRatio = 0.5;

      isar.writeTxnSync(() {
        isar.gameMaps.putSync(map);
        isar.mapLayers.putSync(layer);
        map.layers.add(layer);
        map.layers.saveSync();
        isar.grenades.putAllSync([smoke, wallbang, zeroWallbang]);
        for (final g in [smoke, wallbang, zeroWallbang]) {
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
            body: ListView(
              children: [
                SelectableGrenadeListItem(
                  grenade: smoke,
                  selected: false,
                  onChanged: (_) {},
                  onPreview: () {},
                ),
                SelectableGrenadeListItem(
                  grenade: wallbang,
                  selected: false,
                  onChanged: (_) {},
                  onPreview: () {},
                ),
                SelectableGrenadeListItem(
                  grenade: zeroWallbang,
                  selected: false,
                  onChanged: (_) {},
                  onPreview: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('爆点'), findsOneWidget);
      expect(find.text('穿线'), findsOneWidget);
      expect(find.byIcon(Icons.north_east_rounded), findsOneWidget);

      await tester.runAsync(() async {
        final areaService = AreaService(isar);
        final area = await areaService.createArea(
          name: '中路区域',
          colorValue: 0xFF4CAF50,
          strokes: jsonEncode([
            {
              'points': [
                [0.45, 0.45],
                [0.55, 0.45],
                [0.55, 0.55],
                [0.45, 0.55],
              ],
              'isShape': true,
              'widthRatio': 0.02,
            }
          ]),
          mapId: map.id,
          layerId: layer.id,
        );

        final allSummary = await areaService.autoTagAllGrenades(
          map.id,
          useImpactPoint: true,
        );
        expect(allSummary.processedGrenades, 1);
        expect(allSummary.matchedGrenades, 1);

        final singleSummary = await areaService.syncAreaTag(
          area,
          useImpactPoint: true,
        );
        expect(singleSummary.processedGrenades, 1);
        expect(singleSummary.matchedGrenades, 1);

        final smokeLinks = await isar.grenadeTags
            .filter()
            .grenadeIdEqualTo(smoke.id)
            .findAll();
        final wallbangLinks = await isar.grenadeTags
            .filter()
            .grenadeIdEqualTo(wallbang.id)
            .findAll();
        expect(smokeLinks.map((e) => e.tagId), contains(area.tagId));
        expect(wallbangLinks, isEmpty);
      });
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
      'ImpactPointPickerScreen treats within-tolerance throwX/Y as unselected and blocks coincident taps in pickThrowPoint mode',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    late Directory tempDir;
    late Isar isar;
    late MapLayer layer;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_pick_throw_tol_');
      isar = await _openTestIsar(tempDir, 'pick_throw_tol_test');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      isar.writeTxnSync(() {
        isar.mapLayers.putSync(layer);
      });
    });

    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: ImpactPointPickerScreen(
              grenadeId: 1,
              initialX: 0.5 + 4e-7,
              initialY: 0.5 - 4e-7,
              throwX: 0.5 + 9e-7,
              throwY: 0.5 - 9e-7,
              layerId: layer.id,
              grenadeType: GrenadeType.smoke,
              pickThrowPoint: true,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () => find.text('选择投掷点位置').evaluate().isNotEmpty,
      );

      expect(find.text('已选择投掷点，点击确认保存'), findsNothing);
      expect(find.text('点击地图任意位置设置投掷点'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(PhotoView),
          matching: find.byIcon(Icons.place),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(PhotoView),
          matching: find.byIcon(Icons.close),
        ),
        findsOneWidget,
      );

      final stackBox = tester.renderObject<RenderBox>(
        find.descendant(
          of: find.byType(PhotoView),
          matching:
              find.byWidgetPredicate((w) => w is Stack && w.key is GlobalKey),
        ),
      );
      final bounds =
          computePickerImageBounds(stackBox.size.width, stackBox.size.height);
      final coincidentGlobal = stackBox.localToGlobal(
        Offset(
          bounds.offsetX + 0.5 * bounds.width,
          bounds.offsetY + 0.5 * bounds.height,
        ),
      );

      await tester.tapAt(coincidentGlobal);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      expect(find.text('投掷点不能与爆点重合，请选择其他位置'), findsOneWidget);
      expect(find.text('已选择投掷点，点击确认保存'), findsNothing);
      expect(find.text('点击地图任意位置设置投掷点'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(PhotoView),
          matching: find.byIcon(Icons.place),
        ),
        findsNothing,
      );

      final validGlobal = stackBox.localToGlobal(
        Offset(
          bounds.offsetX + 0.25 * bounds.width,
          bounds.offsetY + 0.25 * bounds.height,
        ),
      );
      await tester.tapAt(validGlobal);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      expect(find.text('已选择投掷点，点击确认保存'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(PhotoView),
          matching: find.byIcon(Icons.place),
        ),
        findsOneWidget,
      );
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
      'GrenadeDetailScreen clears impactAreaStrokes when switching smoke or molotov to flash or he and syncs onTeamChanged',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    late Directory tempDir;
    late Isar isar;
    late GameMap map;
    late MapLayer layer;
    late Tag roleAll;
    late Tag roleCt;
    late Tag roleT;
    late Grenade smokeWithArea;
    late Grenade molotovWithArea;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_detail_clear_area_');
      isar = await _openTestIsar(tempDir, 'detail_clear_area_test');
      map = GameMap(name: 'Mirage', backgroundPath: '');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      roleAll = Tag(
        name: '通用',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 0,
        mapId: 0,
      );
      roleCt = Tag(
        name: 'CT方',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 1,
        mapId: 0,
      );
      roleT = Tag(
        name: 'T方',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 2,
        mapId: 0,
      );
      smokeWithArea = Grenade(
        title: '带范围烟雾',
        type: GrenadeType.smoke,
        team: TeamType.ct,
        xRatio: 0.2,
        yRatio: 0.3,
      )
        ..impactXRatio = 0.7
        ..impactYRatio = 0.6
        ..impactGroupId = 12
        ..impactAreaStrokes = '[{"points":[[0.7,0.6]],"widthRatio":0.05}]';
      molotovWithArea = Grenade(
        title: '带范围燃烧',
        type: GrenadeType.molotov,
        team: TeamType.all,
        xRatio: 0.25,
        yRatio: 0.35,
      )
        ..impactXRatio = 0.75
        ..impactYRatio = 0.65
        ..impactGroupId = 13
        ..impactAreaStrokes = '[{"points":[[0.75,0.65]],"widthRatio":0.05}]';

      isar.writeTxnSync(() {
        isar.gameMaps.putSync(map);
        for (final tag in [roleAll, roleCt, roleT]) {
          tag.mapId = map.id;
        }
        isar.tags.putAllSync([roleAll, roleCt, roleT]);
        isar.mapLayers.putSync(layer);
        map.layers.add(layer);
        map.layers.saveSync();
        isar.grenades.putAllSync([smokeWithArea, molotovWithArea]);
        smokeWithArea.layer.value = layer;
        smokeWithArea.layer.saveSync();
        molotovWithArea.layer.value = layer;
        molotovWithArea.layer.saveSync();
      });
    });

    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              key: const ValueKey('smoke_to_flash'),
              grenadeId: smokeWithArea.id,
              isEditing: true,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.text('绘制爆点范围').evaluate().isNotEmpty &&
            find.text('T方').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      expect(
        tester
            .widget<GrenadeDetailHeader>(find.byType(GrenadeDetailHeader))
            .grenadeTeam,
        TeamType.ct,
      );

      await tester.tap(find.text('T方'));
      await tester.pump();
      await _pumpUntil(
        tester,
        () =>
            tester
                .widget<GrenadeDetailHeader>(find.byType(GrenadeDetailHeader))
                .grenadeTeam ==
            TeamType.t,
      );

      expect(
        tester
            .widget<GrenadeDetailHeader>(find.byType(GrenadeDetailHeader))
            .grenadeTeam,
        TeamType.t,
      );
      expect(isar.grenades.getSync(smokeWithArea.id)?.team, TeamType.t);
      expect(isar.grenades.getSync(smokeWithArea.id)?.impactGroupId, 12);

      await tester.enterText(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byType(TextField),
        ),
        '带范围烟雾-改名',
      );
      await tester.tap(find.byTooltip('保存标题'));
      await tester.pump();
      await _pumpUntil(
        tester,
        () => isar.grenades.getSync(smokeWithArea.id)?.title == '带范围烟雾-改名',
      );
      expect(isar.grenades.getSync(smokeWithArea.id)?.impactGroupId, 12);

      await tester.tap(find.byType(DropdownButton<int>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('闪光').last);
      await tester.pump();
      await _pumpUntil(
        tester,
        () =>
            isar.grenades.getSync(smokeWithArea.id)?.type ==
                GrenadeType.flash &&
            find.text('绘制爆点范围').evaluate().isEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      final switchedFlash = isar.grenades.getSync(smokeWithArea.id)!;
      expect(switchedFlash.type, GrenadeType.flash);
      expect(switchedFlash.impactAreaStrokes, isNull);
      expect(switchedFlash.impactXRatio, closeTo(0.7, 1e-9));
      expect(switchedFlash.impactYRatio, closeTo(0.6, 1e-9));
      expect(switchedFlash.impactGroupId, isNull);
      expect(switchedFlash.team, TeamType.t);
      expect(switchedFlash.hasLocalEdits, isTrue);
      expect(find.text('绘制爆点范围'), findsNothing);
      expect(find.text('修改爆点'), findsOneWidget);
      expect(find.text('坐标 (0.700, 0.600)'), findsOneWidget);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              key: const ValueKey('molotov_to_he'),
              grenadeId: molotovWithArea.id,
              isEditing: true,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.text('绘制爆点范围').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      await tester.enterText(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byType(TextField),
        ),
        '带范围燃烧-改名',
      );
      await tester.tap(find.byTooltip('保存标题'));
      await tester.pump();
      await _pumpUntil(
        tester,
        () => isar.grenades.getSync(molotovWithArea.id)?.title == '带范围燃烧-改名',
      );
      expect(isar.grenades.getSync(molotovWithArea.id)?.impactGroupId, 13);

      await tester.tap(find.byType(DropdownButton<int>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手雷').last);
      await tester.pump();
      await _pumpUntil(
        tester,
        () =>
            isar.grenades.getSync(molotovWithArea.id)?.type == GrenadeType.he &&
            find.text('绘制爆点范围').evaluate().isEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      final switchedHe = isar.grenades.getSync(molotovWithArea.id)!;
      expect(switchedHe.type, GrenadeType.he);
      expect(switchedHe.impactAreaStrokes, isNull);
      expect(switchedHe.impactXRatio, closeTo(0.75, 1e-9));
      expect(switchedHe.impactYRatio, closeTo(0.65, 1e-9));
      expect(switchedHe.impactGroupId, isNull);
      expect(switchedHe.hasLocalEdits, isTrue);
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
      'GrenadeDetailScreen 从 AreaDrawScreen.impactArea 清空保存将数据库 impactAreaStrokes 清为 null',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    late Directory tempDir;
    late Isar isar;
    late GameMap map;
    late MapLayer layer;
    late Grenade smokeWithArea;

    await tester.runAsync(() async {
      tempDir =
          await Directory.systemTemp.createTemp('gh_detail_clear_draw_area_');
      isar = await _openTestIsar(tempDir, 'detail_clear_draw_area_test');
      map = GameMap(name: 'Mirage', backgroundPath: '');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      smokeWithArea = Grenade(
        title: '待清空范围烟雾',
        type: GrenadeType.smoke,
        team: TeamType.t,
        xRatio: 0.2,
        yRatio: 0.3,
      )
        ..impactXRatio = 0.7
        ..impactYRatio = 0.6
        ..impactAreaStrokes =
            '[{"points":[[0.65,0.55],[0.75,0.65]],"widthRatio":0.05}]';

      isar.writeTxnSync(() {
        isar.gameMaps.putSync(map);
        isar.mapLayers.putSync(layer);
        map.layers.add(layer);
        map.layers.saveSync();
        isar.grenades.putSync(smokeWithArea);
        smokeWithArea.layer.value = layer;
        smokeWithArea.layer.saveSync();
      });
      await TagService(isar).initializeSystemTags(map.id, map.name);
    });

    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: GrenadeDetailScreen(
              grenadeId: smokeWithArea.id,
              isEditing: true,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.text('绘制爆点范围').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );

      await tester.tap(find.text('绘制爆点范围'));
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
            isar.grenades.getSync(smokeWithArea.id)?.impactAreaStrokes ==
                null &&
            find.text('✓ 爆点区域已保存').evaluate().isNotEmpty,
      );

      final updated = isar.grenades.getSync(smokeWithArea.id)!;
      expect(updated.impactAreaStrokes, isNull);
      expect(updated.hasLocalEdits, isTrue);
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

  testWidgets('InstantHideDesktopVideoControls 在初始加载及鼠标悬停时不强抢外部输入框焦点',
      (tester) async {
    final externalFocus = FocusNode();
    final videoController = VideoPlayerController.file(
      File(
          p.join(Directory.current.path, 'nonexistent_video_control_test.mp4')),
    );
    final chewieController = ChewieController(
      videoPlayerController: videoController,
      autoInitialize: false,
      autoPlay: false,
      showControlsOnInitialize: true,
      customControls: const InstantHideDesktopVideoControls(),
    );

    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Column(
              children: [
                TextField(
                  autofocus: true,
                  focusNode: externalFocus,
                ),
                SizedBox(
                  width: 480,
                  height: 270,
                  child: Chewie(controller: chewieController),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(InstantHideDesktopVideoControls), findsOneWidget);
      expect(externalFocus.hasFocus, isTrue);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(
        tester.getCenter(find.byType(InstantHideDesktopVideoControls)),
      );
      await tester.pump(const Duration(milliseconds: 150));

      expect(externalFocus.hasFocus, isTrue);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      chewieController.dispose();
      await videoController.dispose();
      externalFocus.dispose();
    }
  });

  testWidgets(
      'GrenadeTagEditor 并发删除目标角色标签时不写孤儿关联，且 removeTagFromGrenade 单事务更新并安全退出',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    late Directory tempDir;
    late Isar isar;
    late GameMap map;
    late MapLayer layer;
    late Tag roleAll;
    late Tag roleCt;
    late Tag roleT;
    late Tag customTag;
    late Grenade grenade;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_role_concurrent_');
      isar = await _openTestIsar(tempDir, 'role_concurrent_test');
      map = GameMap(name: 'Mirage', backgroundPath: '');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      roleAll = Tag(
        name: '通用',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 0,
        mapId: 0,
      );
      roleCt = Tag(
        name: 'CT方',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 1,
        mapId: 0,
      );
      roleT = Tag(
        name: 'T方',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 2,
        mapId: 0,
      );
      customTag = Tag(
        name: '快烟',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.custom,
        isSystem: false,
        sortOrder: 3,
        mapId: 0,
      );
      grenade = Grenade(
        title: '并发测试道具',
        type: GrenadeType.smoke,
        team: TeamType.all,
        hasLocalEdits: false,
        xRatio: 0.3,
        yRatio: 0.4,
        updated: DateTime(2026, 1, 1),
      );

      isar.writeTxnSync(() {
        isar.gameMaps.putSync(map);
        isar.mapLayers.putSync(layer);
        map.layers.add(layer);
        map.layers.saveSync();
        for (final tag in [roleAll, roleCt, roleT, customTag]) {
          tag.mapId = map.id;
        }
        isar.tags.putAllSync([roleAll, roleCt, roleT, customTag]);
        isar.grenades.putSync(grenade);
        grenade.layer.value = layer;
        grenade.layer.saveSync();
        isar.grenadeTags.putSync(
          GrenadeTag(grenadeId: grenade.id, tagId: customTag.id),
        );
      });
    });

    try {
      final tagService = TagService(isar);
      final beforeRemove = isar.grenades.getSync(grenade.id)!;
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tagService.removeTagFromGrenade(grenade.id, customTag.id);
      });
      final afterRemove = isar.grenades.getSync(grenade.id)!;
      expect(
        isar.grenadeTags.filter().grenadeIdEqualTo(grenade.id).findAllSync(),
        isEmpty,
      );
      expect(afterRemove.hasLocalEdits, isTrue);
      expect(afterRemove.updatedAt.isAfter(beforeRemove.updatedAt), isTrue);

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: GrenadeTagEditor(
              grenadeId: grenade.id,
              mapId: map.id,
              tagService: tagService,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () => find.text('T方').evaluate().isNotEmpty,
      );

      late Completer<void> mapQueueGate;
      late Future<void> gateTask;
      late Future<void> deleteFuture;
      await tester.runAsync(() async {
        mapQueueGate = Completer<void>();
        gateTask = SystemTagEnsurer.runSerializedForMap(
          isar,
          map.id,
          () => mapQueueGate.future,
        );
        deleteFuture = tagService.deleteTag(roleT.id);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });

      await tester.tap(find.text('T方'));
      await tester.pump();

      await tester.runAsync(() async {
        mapQueueGate.complete();
        await gateTask;
        await deleteFuture;
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await _pumpUntil(
        tester,
        () => find.text('T方').evaluate().isEmpty,
      );

      expect(
        isar.grenadeTags
            .filter()
            .grenadeIdEqualTo(grenade.id)
            .tagIdEqualTo(roleT.id)
            .findAllSync(),
        isEmpty,
      );
      expect(isar.grenades.getSync(grenade.id)?.team, TeamType.all);

      // 卸载页面并关闭数据库后调用写接口应安全退出。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() async {
        await isar.close(deleteFromDisk: true);
        await tagService.removeTagFromGrenade(grenade.id, customTag.id);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
    }
  });

  testWidgets(
      'FavoriteFolderService.watchMapFavorites 单次初始快照并在关闭数据库后安全退出',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    late Directory tempDir;
    late Isar isar;
    late GameMap map;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_fav_watch_');
      isar = await _openTestIsar(tempDir, 'fav_watch_test');
      map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });
    });

    try {
      final favService = FavoriteFolderService(isar);
      final snapshots = <List<FolderWithGrenades>>[];
      late StreamSubscription<List<FolderWithGrenades>> sub;
      await tester.runAsync(() async {
        await favService.createFolder(map.id, '常用烟');
        sub = favService.watchMapFavorites(map.id).listen(snapshots.add);
        await Future<void>.delayed(const Duration(milliseconds: 120));
      });

      expect(snapshots, hasLength(1));
      expect(snapshots.single.map((e) => e.folder.name), ['常用烟']);

      await tester.runAsync(() async {
        await isar.close(deleteFromDisk: true);
        await sub.cancel();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      expect(tester.takeException(), isNull);
    } finally {
      await tester.runAsync(() async {
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
    }
  });

  testWidgets(
      'R31-04: GrenadeTagEditor 连续切换标签后立即卸载仍应完成队列落盘并触发 onTagsChanged',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    late Directory tempDir;
    late Isar isar;
    late GameMap map;
    late MapLayer layer;
    late Tag roleAll;
    late Tag roleCt;
    late Tag roleT;
    late Tag tagA;
    late Tag tagB;
    late Grenade grenade;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_r31_04_toggle_');
      isar = await _openTestIsar(tempDir, 'r31_04_toggle_test');
      map = GameMap(name: 'Mirage', backgroundPath: '');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      roleAll = Tag(
        name: '通用',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 2,
        mapId: 0,
      );
      roleCt = Tag(
        name: 'CT方',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 1,
        mapId: 0,
      );
      roleT = Tag(
        name: 'T方',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.role,
        isSystem: true,
        sortOrder: 0,
        mapId: 0,
      );
      tagA = Tag(
        name: '过点烟',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.custom,
        sortOrder: 3,
        mapId: 0,
      );
      tagB = Tag(
        name: '单向烟',
        colorValue: 0xFF2196F3,
        dimension: TagDimension.custom,
        sortOrder: 4,
        mapId: 0,
      );
      grenade = Grenade(
        title: 'VIP 烟',
        type: GrenadeType.smoke,
        team: TeamType.all,
        hasLocalEdits: false,
        xRatio: 0.3,
        yRatio: 0.4,
      );

      isar.writeTxnSync(() {
        isar.gameMaps.putSync(map);
        isar.mapLayers.putSync(layer);
        map.layers.add(layer);
        map.layers.saveSync();
        for (final tag in [roleAll, roleCt, roleT, tagA, tagB]) {
          tag.mapId = map.id;
        }
        isar.tags.putAllSync([roleAll, roleCt, roleT, tagA, tagB]);
        isar.grenades.putSync(grenade);
        grenade.layer.value = layer;
        grenade.layer.saveSync();
      });
    });

    try {
      var changeCallbacks = 0;
      var teamCallbacks = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: GrenadeTagEditor(
              grenadeId: grenade.id,
              mapId: map.id,
              tagService: TagService(isar),
              grenadeTeam: grenade.team,
              onTeamChanged: (_) => teamCallbacks++,
              onTagsChanged: () => changeCallbacks++,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () => find.text('单向烟').evaluate().isNotEmpty,
      );

      // 卡住地图写队列，确保连续点击全部在卸载前处于排队态。
      late Completer<void> mapQueueGate;
      late Future<void> gateTask;
      await tester.runAsync(() async {
        mapQueueGate = Completer<void>();
        gateTask = SystemTagEnsurer.runSerializedForMap(
          isar,
          map.id,
          () => mapQueueGate.future,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });

      await tester.tap(find.text('过点烟'));
      await tester.tap(find.text('单向烟'));
      await tester.tap(find.text('T方'));
      await tester.pump();

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(find.byType(GrenadeTagEditor), findsNothing);

      await tester.runAsync(() async {
        mapQueueGate.complete();
        await gateTask;
      });
      await _pumpUntil(tester, () => changeCallbacks == 3);

      final links =
          isar.grenadeTags.filter().grenadeIdEqualTo(grenade.id).findAllSync();
      final updatedGrenade = isar.grenades.getSync(grenade.id);
      expect(links.map((e) => e.tagId).toSet(), {tagA.id, tagB.id, roleT.id});
      expect(updatedGrenade?.team, TeamType.t);
      expect(updatedGrenade?.hasLocalEdits, isTrue);
      expect(changeCallbacks, 3);
      expect(teamCallbacks, 0);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
    }
  });

  testWidgets(
      'R31-04: 确认快速建标后立即卸载 GrenadeTagEditor 仍应建标绑定并触发 onTagsChanged',
      timeout: const Timeout(Duration(seconds: 30)), (tester) async {
    late Directory tempDir;
    late Isar isar;
    late GameMap map;
    late MapLayer layer;
    late Grenade grenade;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('gh_r31_04_quick_');
      isar = await _openTestIsar(tempDir, 'r31_04_quick_test');
      map = GameMap(name: 'Mirage', backgroundPath: '');
      layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      grenade = Grenade(
        title: 'A1 闪光',
        type: GrenadeType.flash,
        team: TeamType.all,
        hasLocalEdits: false,
        xRatio: 0.2,
        yRatio: 0.5,
      );

      isar.writeTxnSync(() {
        isar.gameMaps.putSync(map);
        isar.mapLayers.putSync(layer);
        map.layers.add(layer);
        map.layers.saveSync();
        isar.grenades.putSync(grenade);
        grenade.layer.value = layer;
        grenade.layer.saveSync();
      });
    });

    try {
      var changeCallbacks = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: GrenadeTagEditor(
              grenadeId: grenade.id,
              mapId: map.id,
              tagService: TagService(isar),
              grenadeTeam: grenade.team,
              onTagsChanged: () => changeCallbacks++,
            ),
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () => find.byIcon(Icons.add_circle_outline).evaluate().isNotEmpty,
      );

      await tester.tap(find.byIcon(Icons.add_circle_outline));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '瞬爆闪');
      await tester.pump();

      // 卡住地图写队列，模拟确认创建后立即退出详情页的场景。
      late Completer<void> mapQueueGate;
      late Future<void> gateTask;
      await tester.runAsync(() async {
        mapQueueGate = Completer<void>();
        gateTask = SystemTagEnsurer.runSerializedForMap(
          isar,
          map.id,
          () => mapQueueGate.future,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });

      await tester.tap(find.text('创建'));
      await tester.pump();

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(find.byType(GrenadeTagEditor), findsNothing);

      await tester.runAsync(() async {
        mapQueueGate.complete();
        await gateTask;
      });
      await _pumpUntil(tester, () => changeCallbacks == 1);

      final createdTags = isar.tags
          .filter()
          .mapIdEqualTo(map.id)
          .and()
          .nameEqualTo('瞬爆闪')
          .findAllSync();
      expect(createdTags, hasLength(1));
      final links =
          isar.grenadeTags.filter().grenadeIdEqualTo(grenade.id).findAllSync();
      expect(links.map((e) => e.tagId).toSet(), {createdTags.single.id});
      expect(isar.grenades.getSync(grenade.id)?.hasLocalEdits, isTrue);
      expect(changeCallbacks, 1);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
    }
  });

  group('R33-C3 回归测试', () {
    test('C3-01: saveCustomDimensionName 持久化失败时不污染内存分组名', () async {
      final basePrefsStore = SharedPreferencesStorePlatform.instance;
      addTearDown(() {
        SharedPreferencesStorePlatform.instance = basePrefsStore;
        TagDimension.loadFromMap(const {});
      });

      final tempDir = await Directory.systemTemp.createTemp('gh_c3_01_');
      final isar = await _openTestIsar(tempDir, 'c3_01_test');
      try {
        final store = _ConfigurableFaultPrefsStore();
        SharedPreferencesStorePlatform.instance = store;
        final ensurer = SystemTagEnsurer(isar);

        await ensurer.saveCustomDimensionName(TagDimension.role, '初始阵营');
        expect(TagDimension.getName(TagDimension.role), '初始阵营');

        store.failSet = true;
        await expectLater(
          ensurer.saveCustomDimensionName(TagDimension.role, '脏分组名'),
          throwsStateError,
        );
        expect(TagDimension.getName(TagDimension.role), '初始阵营');
        final persistedAfterSetFail =
            (await store.getAll())['flutter.tag_service.custom_dimension_names.v1']
                as String?;
        expect(persistedAfterSetFail, isNotNull);
        expect(jsonDecode(persistedAfterSetFail!)['0'], '初始阵营');

        store.failSet = false;
        store.failRemove = true;
        await expectLater(
          ensurer.saveCustomDimensionName(TagDimension.role, ''),
          throwsStateError,
        );
        expect(TagDimension.getName(TagDimension.role), '初始阵营');
      } finally {
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    testWidgets(
      'C3-02: 目标并发删除时不误更新选中态与回调，且写入异常被安全提示不抛出未捕获异步异常',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer;
        late Tag tagDeleted;
        late Tag tagBound;
        late Tag tagFail;
        late Grenade grenade;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_c3_02_');
          isar = await _openTestIsar(tempDir, 'c3_02_test');
          map = GameMap(name: 'Mirage', backgroundPath: '');
          layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          tagDeleted = Tag(
            name: '并发被删标签',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.custom,
            sortOrder: 0,
            mapId: 0,
          );
          tagBound = Tag(
            name: '已绑定标签',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.custom,
            sortOrder: 1,
            mapId: 0,
          );
          tagFail = Tag(
            name: '异常标签',
            colorValue: 0xFFFF9800,
            dimension: TagDimension.custom,
            sortOrder: 2,
            mapId: 0,
          );
          grenade = Grenade(
            title: 'A 点烟',
            type: GrenadeType.smoke,
            team: TeamType.all,
            xRatio: 0.3,
            yRatio: 0.4,
          );

          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            map.layers.add(layer);
            await map.layers.save();
            for (final t in [tagDeleted, tagBound, tagFail]) {
              t.mapId = map.id;
            }
            await isar.tags.putAll([tagDeleted, tagBound, tagFail]);
            await isar.grenades.put(grenade);
            grenade.layer.value = layer;
            await grenade.layer.save();
            await isar.grenadeTags.put(
              GrenadeTag(grenadeId: grenade.id, tagId: tagBound.id),
            );
          });
        });

        try {
          var changeCount = 0;
          await tester.pumpWidget(
            MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: GrenadeTagEditor(
                  grenadeId: grenade.id,
                  mapId: map.id,
                  tagService: TagService(isar),
                  onTagsChanged: () => changeCount++,
                ),
              ),
            ),
          );
          await _pumpUntil(
            tester,
            () => find.text('并发被删标签').evaluate().isNotEmpty,
          );
          expect(find.text('1 个已选'), findsOneWidget);

          // 卡住写队列并并发删除 tagDeleted，随后点击该标签不应假选中或触发回调。
          late Completer<void> queueGate;
          late Future<void> gateTask;
          await tester.runAsync(() async {
            queueGate = Completer<void>();
            gateTask = SystemTagEnsurer.runSerializedForMap(
              isar,
              map.id,
              () => queueGate.future,
            );
            await isar.writeTxn(() async {
              await isar.tags.delete(tagDeleted.id);
            });
          });

          await tester.tap(find.text('并发被删标签'));
          await tester.pump();

          await tester.runAsync(() async {
            queueGate.complete();
            await gateTask;
            await Future<void>.delayed(const Duration(milliseconds: 50));
          });
          await tester.pump();

          expect(changeCount, 0);
          expect(
            isar.grenadeTags
                .filter()
                .grenadeIdEqualTo(grenade.id)
                .tagIdEqualTo(tagDeleted.id)
                .findAllSync(),
            isEmpty,
          );
          expect(find.text('1 个已选'), findsOneWidget);

          // 并发删除道具后点击已绑定标签试图移除，不应减少选中态或误触发回调。
          await tester.runAsync(() async {
            await isar.writeTxn(() async {
              await isar.grenades.delete(grenade.id);
            });
          });
          await tester.tap(find.text('已绑定标签'));
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump();
          expect(changeCount, 0);
          expect(find.text('1 个已选'), findsOneWidget);

          // 注入写入异常时 unawaited(_toggleTag) 应安全捕获并弹提示，不抛未捕获异常。
          final failingService = _FailingAddTagService(isar);
          var failWidgetChanges = 0;
          await tester.pumpWidget(
            MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: GrenadeTagEditor(
                  key: const ValueKey('failing_toggle_editor'),
                  grenadeId: grenade.id,
                  mapId: map.id,
                  tagService: failingService,
                  onTagsChanged: () => failWidgetChanges++,
                ),
              ),
            ),
          );
          await _pumpUntil(
            tester,
            () => find.text('异常标签').evaluate().isNotEmpty,
          );
          await tester.tap(find.text('异常标签'));
          await _pumpUntil(
            tester,
            () => find.textContaining('模拟绑定异常').evaluate().isNotEmpty,
          );
          expect(find.textContaining('模拟绑定异常'), findsOneWidget);
          expect(failWidgetChanges, 0);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.close(deleteFromDisk: true);
            }
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        }
      },
    );

    testWidgets(
      'C3-03: updateTag 与 _editTag 在 writeTxn 提交成功前不原地修改传入 Tag 字段',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late GameMap map;
        late Tag sysTag;
        late Tag duplicateTarget;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_c3_03_');
          isar = await _openTestIsar(tempDir, 'c3_03_test');
          map = GameMap(name: 'Mirage', backgroundPath: '');
          sysTag = Tag(
            tagUuid: 'sys-uuid-a1',
            name: '系统点位',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            isSystem: true,
            sortOrder: 0,
            mapId: 0,
          );
          duplicateTarget = Tag(
            tagUuid: 'custom-uuid-b1',
            name: '已有区域',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.area,
            isSystem: false,
            sortOrder: 1,
            mapId: 0,
          );
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            sysTag.mapId = map.id;
            duplicateTarget.mapId = map.id;
            await isar.tags.putAll([sysTag, duplicateTarget]);
          });
        });

        try {
          final originalUpdatedAt = DateTime(2025, 1, 1);
          final editedInput = Tag(
            tagUuid: sysTag.tagUuid,
            name: '新自定义名',
            colorValue: 0xFFFF5722,
            dimension: TagDimension.custom,
            isSystem: true,
            sortOrder: 0,
            mapId: map.id,
            updated: originalUpdatedAt,
          )..id = sysTag.id;

          final failingTxnIsar = _C3InterceptIsar(
            isar,
            onWriteTxn: <T>(run) async {
              throw StateError('模拟事务失败');
            },
          );
          await tester.runAsync(() async {
            await expectLater(
              TagService(failingTxnIsar).updateTag(editedInput),
              throwsStateError,
            );
          });
          expect(editedInput.isSystem, isTrue);
          expect(editedInput.tagUuid, 'sys-uuid-a1');
          expect(editedInput.updatedAt, originalUpdatedAt);
          expect(isar.tags.getSync(sysTag.id)?.name, '系统点位');
          expect(isar.tags.getSync(sysTag.id)?.isSystem, isTrue);

          // 校验 TagManagerScreen._editTag 重名失败时，列表中的原 tag 对象保持干净未脏改。
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                home: TagManagerScreen(mapId: map.id, mapName: map.name),
              ),
            ),
          );
          await _pumpUntil(
            tester,
            () =>
                find.byType(CircularProgressIndicator).evaluate().isEmpty &&
                find.text('系统点位').evaluate().isNotEmpty,
          );

          await tester.ensureVisible(find.text('系统点位'));
          await tester.pump();
          await tester.tap(find.text('系统点位'));
          await _pumpUntil(
            tester,
            () => find.byType(AlertDialog).evaluate().isNotEmpty,
          );
          await tester.enterText(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.byType(TextField),
            ).first,
            '已有区域',
          );
          await tester.pump();
          await tester.tap(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.text('保存'),
            ),
          );
          await _pumpUntil(
            tester,
            () => find.textContaining('当前分组下已存在同名标签').evaluate().isNotEmpty,
          );

          expect(find.textContaining('当前分组下已存在同名标签'), findsOneWidget);
          expect(find.text('系统点位'), findsOneWidget);
          expect(isar.tags.getSync(sysTag.id)?.name, '系统点位');
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.close(deleteFromDisk: true);
            }
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        }
      },
    );

    testWidgets(
      'C3-04: _loadData 在读取异常与关库/空快照下必复位 _isLoading，不再卡在加载圈',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        late GameMap map;
        late Grenade grenade;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_c3_04_');
          isar = await _openTestIsar(tempDir, 'c3_04_test');
          map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          grenade = Grenade(
            title: '加载测试',
            type: GrenadeType.smoke,
            team: TeamType.all,
            xRatio: 0.2,
            yRatio: 0.2,
          );
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            map.layers.add(layer);
            await map.layers.save();
            await isar.grenades.put(grenade);
            grenade.layer.value = layer;
            await grenade.layer.save();
          });
        });

        try {
          // 1) 读取标签抛异常时复位加载圈并显示错误提示。
          final failLoadService = _FailingLoadTagService(isar);
          await tester.pumpWidget(
            MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: GrenadeTagEditor(
                  grenadeId: grenade.id,
                  mapId: map.id,
                  tagService: failLoadService,
                ),
              ),
            ),
          );
          await _pumpUntil(
            tester,
            () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
          );
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(find.textContaining('模拟加载异常'), findsOneWidget);
          expect(tester.takeException(), isNull);

          // 2) 加载门闸挂起期间关闭数据库（snapshot == null），应安全复位 _isLoading。
          final gatedLoadService = _GatedLoadTagService(isar);
          await tester.pumpWidget(
            MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: GrenadeTagEditor(
                  key: const ValueKey('gated_editor'),
                  grenadeId: grenade.id,
                  mapId: map.id,
                  tagService: gatedLoadService,
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.byType(CircularProgressIndicator), findsOneWidget);

          await tester.runAsync(() async {
            await isar.close(deleteFromDisk: true);
            gatedLoadService.loadGate.complete();
          });
          await _pumpUntil(
            tester,
            () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
          );
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.close(deleteFromDisk: true);
            }
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        }
      },
    );

    test(
      'C3-05: forceOverwrite 仅在 writeTxn 成功后清黑名单，且 deleteTag 优先落盘黑名单并对墓碑容错',
      () async {
        final basePrefsStore = SharedPreferencesStorePlatform.instance;
        addTearDown(() => SharedPreferencesStorePlatform.instance = basePrefsStore);

        final tempDir = await Directory.systemTemp.createTemp('gh_c3_05_');
        final isar = await _openTestIsar(tempDir, 'c3_05_test');
        try {
          final store = _ConfigurableFaultPrefsStore();
          SharedPreferencesStorePlatform.instance = store;

          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(
            name: 'Default',
            assetPath: 'assets/maps/mirage.png',
            sortOrder: 0,
          );
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            map.layers.add(layer);
            await map.layers.save();
          });

          // 1) 初始化系统标签与内置区域后删除带预设区域的标签，检查防复活黑名单。
          final ensurer = SystemTagEnsurer(isar);
          final importer = BuiltinAreaImporter(isar);
          await ensurer.ensureForAllMaps();
          await importer.initializeForAllMaps();

          final areaTag = await isar.tags
              .filter()
              .mapIdEqualTo(map.id)
              .dimensionEqualTo(TagDimension.area)
              .nameEqualTo('Jungle')
              .findFirst();
          expect(areaTag, isNotNull);
          final deletedUuid = areaTag!.tagUuid;

          // 模拟墓碑写入抛错，deleteTag 仍应先落盘防复活黑名单并完成本地删除。
          store.failKeySubstring = 'lan_sync_entity_tombstones_v1';
          await TagService(isar).deleteTag(areaTag.id, deleteRelatedAreas: true);

          expect(await isar.tags.get(areaTag.id), isNull);
          expect(
            await ensurer.loadDeletedSystemTagUuids(map.id),
            contains(deletedUuid.trim().toLowerCase()),
          );
          expect(await ensurer.loadDeletedBuiltinAreaKeys(map.id), isNotEmpty);

          // 普通启动确保不会复活已删系统标签。
          await ensurer.ensureForAllMaps();
          final resurrected = await isar.tags
              .filter()
              .mapIdEqualTo(map.id)
              .tagUuidEqualTo(deletedUuid)
              .findFirst();
          expect(resurrected, isNull);

          // 2) forceOverwrite 时若 writeTxn 抛错，不得提前清除删除黑名单。
          store.failKeySubstring = null;
          final failingImporterIsar = _C3InterceptIsar(
            isar,
            onWriteTxn: <T>(run) async {
              throw StateError('模拟导入事务失败');
            },
          );
          await expectLater(
            BuiltinAreaImporter(failingImporterIsar)
                .initializeForAllMaps(forceOverwrite: true),
            throwsStateError,
          );
          expect(
            await ensurer.loadDeletedSystemTagUuids(map.id),
            contains(deletedUuid.trim().toLowerCase()),
          );
          expect(await ensurer.loadDeletedBuiltinAreaKeys(map.id), isNotEmpty);

          // 正常 forceOverwrite 成功后才清除删除黑名单并恢复标签。
          await importer.initializeForAllMaps(forceOverwrite: true);
          expect(await ensurer.loadDeletedSystemTagUuids(map.id), isEmpty);
          expect(await ensurer.loadDeletedBuiltinAreaKeys(map.id), isEmpty);
          final restored = await isar.tags
              .filter()
              .mapIdEqualTo(map.id)
              .tagUuidEqualTo(deletedUuid)
              .findFirst();
          expect(restored, isNotNull);
        } finally {
          if (isar.isOpen) {
            await isar.close(deleteFromDisk: true);
          }
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        }
      },
    );

    test(
      'R50-G4 Bug#14 TagService 维护 TagDimension.role 与 Grenade.team 双向一致性',
      () async {
        final tempDir =
            await Directory.systemTemp.createTemp('gh_r50_g4_role_sync_');
        final isar = await _openTestIsar(
          tempDir,
          'r50_g4_role_sync_${DateTime.now().microsecondsSinceEpoch}',
        );
        try {
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          late Tag roleAll;
          late Tag roleCt;
          late Tag roleT;
          late Tag customRole;
          late Tag customTag;
          late Grenade g1;
          late Grenade g2;

          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            map.layers.add(layer);
            await map.layers.save();

            roleAll = Tag(
              name: '通用',
              colorValue: 0xFF9C27B0,
              dimension: TagDimension.role,
              isSystem: true,
              sortOrder: 0,
              mapId: map.id,
            );
            roleCt = Tag(
              name: 'CT方',
              colorValue: 0xFF9C27B0,
              dimension: TagDimension.role,
              isSystem: true,
              sortOrder: 1,
              mapId: map.id,
            );
            roleT = Tag(
              name: 'T方',
              colorValue: 0xFF9C27B0,
              dimension: TagDimension.role,
              isSystem: true,
              sortOrder: 2,
              mapId: map.id,
            );
            customRole = Tag(
              name: '狙击手',
              colorValue: 0xFF2196F3,
              dimension: TagDimension.role,
              isSystem: false,
              sortOrder: 3,
              mapId: map.id,
            );
            customTag = Tag(
              name: '过点烟',
              colorValue: 0xFF4CAF50,
              dimension: TagDimension.custom,
              isSystem: false,
              sortOrder: 4,
              mapId: map.id,
            );
            await isar.tags.putAll([
              roleAll,
              roleCt,
              roleT,
              customRole,
              customTag,
            ]);

            g1 = Grenade(
              title: '双向同步道具1',
              type: GrenadeType.smoke,
              team: TeamType.all,
              hasLocalEdits: false,
              xRatio: 0.3,
              yRatio: 0.3,
            );
            g2 = Grenade(
              title: '双向同步道具2',
              type: GrenadeType.flash,
              team: TeamType.t,
              hasLocalEdits: false,
              xRatio: 0.5,
              yRatio: 0.5,
            );
            await isar.grenades.putAll([g1, g2]);
            g1.layer.value = layer;
            g2.layer.value = layer;
            await g1.layer.save();
            await g2.layer.save();
          });

          final tagService = TagService(isar);

          // 1) addTagToGrenade 互斥切换角色标签并同步 team，脏数据同标重绑亦修正 team。
          await tagService.addTagToGrenade(g1.id, roleCt.id);
          expect((await isar.grenades.get(g1.id))!.team, TeamType.ct);
          expect(await tagService.getGrenadeTagIds(g1.id), {roleCt.id});

          await tagService.addTagToGrenade(g1.id, roleT.id);
          expect((await isar.grenades.get(g1.id))!.team, TeamType.t);
          expect(await tagService.getGrenadeTagIds(g1.id), {roleT.id});

          await isar.writeTxn(() async {
            final dirty = (await isar.grenades.get(g1.id))!;
            dirty.team = TeamType.all;
            await isar.grenades.put(dirty);
          });
          await tagService.addTagToGrenade(g1.id, roleT.id);
          expect((await isar.grenades.get(g1.id))!.team, TeamType.t);

          // 2) removeTagFromGrenade 移除生效角色标签后 team 回到 all 且不补插通用。
          await tagService.removeTagFromGrenade(g1.id, roleT.id);
          expect((await isar.grenades.get(g1.id))!.team, TeamType.all);
          expect(await tagService.getGrenadeTagIds(g1.id), isEmpty);

          // 3) setGrenadeTags 互斥保留单个角色标签并在全摘除时归位 all。
          await tagService.setGrenadeTags(
            g1.id,
            {roleCt.id, roleT.id, customTag.id},
          );
          expect(
            await tagService.getGrenadeTagIds(g1.id),
            {roleT.id, customTag.id},
          );
          expect((await isar.grenades.get(g1.id))!.team, TeamType.t);

          await tagService.setGrenadeTags(g1.id, {customTag.id});
          expect(await tagService.getGrenadeTagIds(g1.id), {customTag.id});
          expect((await isar.grenades.get(g1.id))!.team, TeamType.all);

          // 4) updateTag 改维度/改名导致角色映射变化时同步修正道具 team 与互斥标签。
          await tagService.addTagToGrenade(g1.id, customRole.id);
          await tagService.addTagToGrenade(g1.id, roleT.id);
          customRole.name = 'CT';
          await tagService.updateTag(customRole);
          expect((await isar.grenades.get(g1.id))!.team, TeamType.ct);
          expect(
            await tagService.getGrenadeTagIds(g1.id),
            {customTag.id, customRole.id},
          );

          customRole
            ..name = '已转普通'
            ..dimension = TagDimension.custom;
          await tagService.updateTag(customRole);
          expect((await isar.grenades.get(g1.id))!.team, TeamType.all);

          // 5) deleteTag 删除角色标签后受影响道具 team 回退为 all。
          await tagService.addTagToGrenade(g2.id, roleCt.id);
          expect((await isar.grenades.get(g2.id))!.team, TeamType.ct);
          await tagService.deleteTag(roleCt.id);
          expect((await isar.grenades.get(g2.id))!.team, TeamType.all);
        } finally {
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        }
      },
    );
  });

  group('R53 roleTagToTeamType 全角与空白容错回归', () {
    test('R53 roleTagToTeamType 兼容全角字母、全半角空格及大小写混合', () {
      Tag makeRole(String name, {int dimension = TagDimension.role}) => Tag(
            name: name,
            colorValue: 0xFF9C27B0,
            dimension: dimension,
            mapId: 1,
          );

      expect(roleTagToTeamType(makeRole('ＣＴ')), TeamType.ct);
      expect(roleTagToTeamType(makeRole('\u3000ｃｔ方 ')), TeamType.ct);
      expect(roleTagToTeamType(makeRole('\u3000Ｔ\u3000')), TeamType.t);
      expect(roleTagToTeamType(makeRole('  ｔ方\u3000')), TeamType.t);
      expect(roleTagToTeamType(makeRole('\u3000通用 ')), TeamType.all);
      expect(roleTagToTeamType(makeRole('ＣＴ 方')), isNull);
      expect(
        roleTagToTeamType(
          makeRole('ＣＴ', dimension: TagDimension.custom),
        ),
        isNull,
      );
    });
  });

  group('R56 SelectableGrenadeListItem 窄屏 _MetaText 溢出回归', () {
    testWidgets(
      'R56 SelectableGrenadeListItem renders without RenderFlex overflow under narrow constraints and long meta labels',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        late Grenade grenade;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r56_');
          isar = await _openTestIsar(tempDir, 'r56_test');
          final map = GameMap(
            name: '超长测试地图名称_VeryLongCompetitiveMapNameForOverflowCheck',
            backgroundPath: '',
          );
          final layer = MapLayer(
            name: '超长测试层级名称_VeryLongFloorLayerNameForNarrowCardLayout',
            assetPath: '',
            sortOrder: 0,
          );
          grenade = Grenade(
            title: '超长道具标题用于验证窄屏下的卡片排版与截断效果是否正常',
            type: GrenadeType.wallbang,
            xRatio: 0.1,
            yRatio: 0.1,
          )
            ..author = '超长作者名称_VeryLongAuthorNameForMetaTextOverflowCheck'
            ..impactXRatio = 0.5
            ..impactYRatio = 0.5;

          isar.writeTxnSync(() {
            isar.gameMaps.putSync(map);
            isar.mapLayers.putSync(layer);
            map.layers.add(layer);
            map.layers.saveSync();
            isar.grenades.putSync(grenade);
            grenade.layer.value = layer;
            grenade.layer.saveSync();
          });
        });

        final capturedErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          capturedErrors.add(details);
          prevOnError?.call(details);
        };

        try {
          // 320px/304px 卡片宽度下 Wrap 区域剩余宽度窄于 160px，验证内部 _MetaText 不溢出
          for (final width in [320.0, 304.0]) {
            await tester.pumpWidget(
              MaterialApp(
                theme: AppTheme.dark(),
                home: Scaffold(
                  body: Align(
                    alignment: Alignment.topLeft,
                    child: SizedBox(
                      width: width,
                      child: SelectableGrenadeListItem(
                        grenade: grenade,
                        selected: width == 320.0,
                        onChanged: (_) {},
                        onPreview: () {},
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            expect(tester.takeException(), isNull);
          }

          expect(
            capturedErrors.where(
              (d) => d.exceptionAsString().contains('RenderFlex'),
            ),
            isEmpty,
          );
          expect(find.text('穿线'), findsOneWidget);
        } finally {
          FlutterError.onError = prevOnError;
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
}

class _ConfigurableFaultPrefsStore extends InMemorySharedPreferencesStore {
  bool failSet = false;
  bool failRemove = false;
  String? failKeySubstring;

  _ConfigurableFaultPrefsStore() : super.empty();

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    if (failSet ||
        (failKeySubstring != null && key.contains(failKeySubstring!))) {
      if (failKeySubstring != null && key.contains(failKeySubstring!)) {
        return Future<bool>.error(StateError('模拟墓碑写入异常'));
      }
      return Future<bool>.value(false);
    }
    return super.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) {
    if (failRemove) {
      return Future<bool>.value(false);
    }
    return super.remove(key);
  }
}

class _FailingAddTagService extends TagService {
  _FailingAddTagService(super.isar);

  @override
  Future<void> addTagToGrenade(int grenadeId, int tagId) {
    return Future<void>.error(StateError('模拟绑定异常'));
  }
}

class _FailingLoadTagService extends TagService {
  _FailingLoadTagService(super.isar);

  @override
  Future<List<Tag>> getAllTags(int mapId) {
    return Future<List<Tag>>.error(StateError('模拟加载异常'));
  }
}

class _GatedLoadTagService extends TagService {
  final Completer<void> loadGate = Completer<void>();

  _GatedLoadTagService(super.isar);

  @override
  Future<List<Tag>> getAllTags(int mapId) async {
    await loadGate.future;
    return super.getAllTags(mapId);
  }
}

class _C3InterceptIsar implements Isar {
  final Isar _real;
  final Future<T> Function<T>(Future<T> Function() run)? onWriteTxn;

  _C3InterceptIsar(this._real, {this.onWriteTxn});

  @override
  bool get isOpen => _real.isOpen;

  @override
  String get name => _real.name;

  @override
  String? get directory => _real.directory;

  @override
  IsarCollection<T> collection<T>() => _real.collection<T>();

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
