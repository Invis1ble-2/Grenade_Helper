import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/data/map_area_presets.dart';
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/screens/settings/settings_sections.dart';
import 'package:grenade_helper/services/area_service.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/settings/desktop_settings_storage.dart';
import 'package:grenade_helper/services/settings/hotkey_models.dart'
    show defaultHotkeyBindings;
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/tag/system_tag_ensurer.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:grenade_helper/services/tag_uuid_service.dart';
import 'package:grenade_helper/theme/app_design_system.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _initIsarCoreForTest() async {
  final libraries = <Abi, String>{};
  final packageConfigFile = File(
    p.join(Directory.current.path, '.dart_tool', 'package_config.json'),
  );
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

  group('TagUuidService 确定性 UUID 计算', () {
    test('相同系统标签语义输入跨大小写、空白与图标别名生成同一 UUID', () {
      final uuidA = TagUuidService.buildSystemTagUuid(
        mapName: 'Mirage',
        mapIconPath: 'assets/icons/mirage_icon.svg',
        dimension: TagDimension.area,
        tagName: '  A1   跳台 ',
      );
      final uuidB = TagUuidService.buildSystemTagUuid(
        mapName: '荒漠迷城',
        mapIconPath: r'assets\icons\MIRAGE_icon.svg',
        dimension: TagDimension.area,
        tagName: 'a1 跳台',
      );

      expect(uuidA, equals(uuidB));
      expect(uuidA, hasLength(36));
    });

    test('无标准图标路径时回退到地图名，且不同维度或标签生成不同 UUID', () {
      final fallbackA = TagUuidService.buildSystemTagUuid(
        mapName: '  Custom   Map ',
        mapIconPath: 'assets/custom/map.png',
        dimension: TagDimension.role,
        tagName: 'CT方',
      );
      final fallbackB = TagUuidService.buildSystemTagUuid(
        mapName: 'custom map',
        mapIconPath: null,
        dimension: TagDimension.role,
        tagName: 'ct方',
      );
      final otherDimension = TagUuidService.buildSystemTagUuid(
        mapName: 'custom map',
        mapIconPath: null,
        dimension: TagDimension.purpose,
        tagName: 'ct方',
      );

      expect(fallbackA, equals(fallbackB));
      expect(fallbackA, isNot(equals(otherDimension)));
      expect(
        TagUuidService.newRandomUuid(),
        isNot(equals(TagUuidService.newRandomUuid())),
      );
    });
  });

  group('TagService 系统标签初始化与迁移幂等性', () {
    test('initializeSystemTags 与 ensureSystemTagsForAllMaps 保持幂等并尊重删除记录',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_tag_service_reg_');
      final isar = await _openTestIsar(tempDir, 'tag_reg_test');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(
        name: 'Mirage',
        backgroundPath: 'assets/backgrounds/mirage.webp',
        iconPath: 'assets/icons/mirage_icon.svg',
      );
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

      final tagService = TagService(isar);
      await tagService.initializeSystemTags(map.id, map.name);

      final firstTags = await tagService.getAllTags(map.id);
      final expectedAreaCount = mapAreaPresets['mirage']
              ?.map((e) => e.trim().toLowerCase())
              .toSet()
              .length ??
          0;
      final expectedCommonCount = commonSystemTags.values.fold<int>(
        0,
        (sum, list) =>
            sum + list.map((e) => e.trim().toLowerCase()).toSet().length,
      );
      expect(firstTags.length, expectedAreaCount + expectedCommonCount);
      expect(
          firstTags.every((t) => t.isSystem && t.tagUuid.isNotEmpty), isTrue);

      final firstAreaCount = await isar.mapAreas.count();
      expect(firstAreaCount, greaterThan(0));

      // 重复初始化与全局校验不应产生重复标签或多余修改。
      await tagService.initializeSystemTags(map.id, map.name);
      final summary = await tagService.ensureSystemTagsForAllMaps();
      expect(summary.processedMaps, 1);
      expect(summary.addedTags, 0);
      expect(summary.updatedTags, 0);
      expect(summary.removedObsoleteTags, 0);
      expect(await isar.tags.count(), firstTags.length);
      expect(await isar.mapAreas.count(), firstAreaCount);

      // 删除系统标签后不应自动复活，清除记录后应恢复。
      final targetTag = firstTags.first;
      await tagService.deleteTag(targetTag.id);
      final afterDelete = await tagService.ensureSystemTagsForAllMaps();
      expect(afterDelete.addedTags, 0);

      await tagService.clearDeletedSystemTagRecordsForMap(map.id);
      final afterClear = await tagService.ensureSystemTagsForAllMaps();
      expect(afterClear.addedTags, 1);
      expect(await isar.tags.count(), firstTags.length);
    });

    test('ensureTagUuids 补齐空 UUID 与冲突 UUID 并保留唯一性', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_tag_uuid_migrate_');
      final isar = await _openTestIsar(tempDir, 'tag_uuid_migrate');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(
        name: 'Dust2',
        backgroundPath: '',
        iconPath: 'assets/icons/dust2_icon.svg',
      );
      late Tag sysEmpty;
      late Tag customDupA;
      late Tag customDupB;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        sysEmpty = Tag(
          tagUuid: '',
          name: 'CT方',
          colorValue: 0xFF9C27B0,
          dimension: TagDimension.role,
          isSystem: true,
          mapId: map.id,
        );
        customDupA = Tag(
          tagUuid: 'dup-uuid-1',
          name: '自定义A',
          colorValue: 0xFF607D8B,
          dimension: TagDimension.custom,
          isSystem: false,
          mapId: map.id,
        );
        customDupB = Tag(
          tagUuid: 'dup-uuid-1',
          name: '自定义B',
          colorValue: 0xFF607D8B,
          dimension: TagDimension.custom,
          isSystem: false,
          mapId: map.id,
        );
        await isar.tags.putAll([sysEmpty, customDupA, customDupB]);
      });

      final result = await TagService(isar).ensureTagUuids();
      expect(result.migratedCount, 2);

      final updated = await isar.tags.where().findAll();
      final uuids = updated.map((e) => e.tagUuid).toSet();
      expect(uuids, hasLength(3));
      expect(
        updated.firstWhere((e) => e.id == sysEmpty.id).tagUuid,
        TagUuidService.buildSystemTagUuid(
          mapName: map.name,
          mapIconPath: map.iconPath,
          dimension: TagDimension.role,
          tagName: 'CT方',
        ),
      );
    });

    test(
        'initializeBuiltinAreaMetadataForAllMaps 默认非破坏模式保护删改，forceOverwrite 强制恢复',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_builtin_area_meta_');
      final isar = await _openTestIsar(tempDir, 'builtin_area_meta');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(
        name: 'Mirage',
        backgroundPath: 'assets/backgrounds/mirage.webp',
        iconPath: 'assets/icons/mirage_icon.svg',
      );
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

      final tagService = TagService(isar);
      final areaService = AreaService(isar);
      await tagService.initializeSystemTags(map.id, map.name);

      final initialTags = await tagService.getAllTags(map.id);
      final jungleTag = initialTags.firstWhere((t) => t.name == 'Jungle');
      final a1Tag = initialTags.firstWhere((t) => t.name == 'A1');
      final a1Area = await isar.mapAreas
          .filter()
          .mapIdEqualTo(map.id)
          .and()
          .tagIdEqualTo(a1Tag.id)
          .findFirst();
      expect(a1Area, isNotNull);
      final originalA1Strokes = a1Area!.strokes;
      final originalA1Color = a1Area.colorValue;

      await tagService.deleteTag(jungleTag.id, deleteRelatedAreas: true);
      const customStrokes =
          '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.1},{"x":0.2,"y":0.2}]}]';
      const customColor = 0xFF123456;
      await areaService.updateArea(
        area: a1Area,
        name: 'A1',
        colorValue: customColor,
        strokes: customStrokes,
        layerId: layer.id,
      );

      final safeSummary =
          await tagService.initializeBuiltinAreaMetadataForAllMaps();
      expect(safeSummary.addedTags, 0);
      expect(safeSummary.updatedTags, 0);
      expect(safeSummary.addedAreas, 0);
      expect(safeSummary.updatedAreas, 0);
      expect(
        (await tagService.getAllTags(map.id)).any((t) => t.name == 'Jungle'),
        isFalse,
      );
      final keptTag = await isar.tags.get(a1Tag.id);
      final keptArea = await isar.mapAreas.get(a1Area.id);
      expect(keptTag?.colorValue, customColor);
      expect(keptArea?.colorValue, customColor);
      expect(keptArea?.strokes, customStrokes);

      final overwriteSummary = await tagService
          .initializeBuiltinAreaMetadataForAllMaps(forceOverwrite: true);
      expect(overwriteSummary.addedTags, greaterThanOrEqualTo(1));
      expect(overwriteSummary.updatedTags, greaterThanOrEqualTo(1));
      expect(overwriteSummary.addedAreas, greaterThanOrEqualTo(1));
      expect(overwriteSummary.updatedAreas, greaterThanOrEqualTo(1));

      final restoredJungle = (await tagService.getAllTags(map.id))
          .where((t) => t.name == 'Jungle')
          .toList();
      expect(restoredJungle, hasLength(1));
      expect(restoredJungle.single.isSystem, isTrue);

      final restoredTag = await isar.tags.get(a1Tag.id);
      final restoredArea = await isar.mapAreas.get(a1Area.id);
      expect(restoredTag?.colorValue, originalA1Color);
      expect(restoredArea?.colorValue, originalA1Color);
      expect(restoredArea?.strokes, originalA1Strokes);
    });
  });

  group('SettingsService 热键序列化与默认值校验', () {
    test('HotkeyConfig 序列化往返、显示文案与修饰键归一化冲突检测', () {
      final config = HotkeyConfig(
        key: LogicalKeyboardKey.keyK,
        modifiers: {
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.shiftRight,
        },
      );

      final restored = HotkeyConfig.fromJson(config.toJson());
      expect(restored.key, LogicalKeyboardKey.keyK);
      expect(
        restored.modifiers,
        {LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.shiftRight},
      );
      expect(restored.toDisplayString(), 'Ctrl + Shift + K');

      final equivalent = HotkeyConfig(
        key: LogicalKeyboardKey.keyK,
        modifiers: {LogicalKeyboardKey.control, LogicalKeyboardKey.shift},
      );
      expect(config.conflictsWith(equivalent), isTrue);

      final nonConflict = HotkeyConfig(
        key: LogicalKeyboardKey.keyK,
        modifiers: {LogicalKeyboardKey.alt},
      );
      expect(config.conflictsWith(nonConflict), isFalse);
    });

    test('SettingsService 默认设置值与热键保存、冲突拦截及重置流程保持一致', () async {
      final settings = SettingsService();
      final defaults = settings.getHotkeys();

      expect(defaults.length, HotkeyAction.values.length);
      expect(
        defaults[HotkeyAction.toggleOverlay]?.toDisplayString(),
        'Alt + G',
      );
      expect(
        defaults[HotkeyAction.toggleWallbang]?.toDisplayString(),
        'Alt + 0',
      );
      expect(settings.getOverlayOpacity(), 0.9);
      expect(settings.getOverlaySize(), 1);
      expect(SettingsService.calculateSizePixels(0), (500.0, 800.0));
      expect(SettingsService.calculateSizePixels(1), (550.0, 850.0));
      expect(SettingsService.calculateSizePixels(2), (600.0, 950.0));
      expect(settings.getCloseToTray(), isTrue);
      expect(settings.getOverlayX(), isNull);
      expect(settings.getOverlayY(), isNull);
      expect(settings.getOverlayNavSpeed(), 3);
      expect(settings.getThemeMode(), 2);
      expect(settings.getMarkerMoveMode(), 0);
      expect(settings.getGrenadeCreateMode(), 0);
      expect(settings.getShowMapGrenadeList(), isFalse);
      expect(settings.getHighDensityClusterMode(), isTrue);
      expect(settings.getMapMarkerUseEmoji(), isFalse);
      expect(settings.getJoystickOpacity(), 0.8);
      expect(settings.getJoystickSpeed(), 3);
      expect(settings.getLaunchCount(), 0);
      expect(settings.isDonationDialogShown(), isFalse);
      expect(settings.getMapLineColor(), 0xFFE040FB);
      expect(settings.getMapLineOpacity(), 0.6);
      expect(settings.getImpactAreaOpacity(), 0.4);

      final customBinding = HotkeyConfig(
        key: LogicalKeyboardKey.keyF,
        modifiers: {LogicalKeyboardKey.control, LogicalKeyboardKey.alt},
      );
      await settings.saveHotkey(HotkeyAction.nextGrenade, customBinding);

      final updated = settings.getHotkeys();
      expect(updated[HotkeyAction.nextGrenade]?.key, LogicalKeyboardKey.keyF);
      expect(
        updated[HotkeyAction.nextGrenade]?.modifiers,
        {LogicalKeyboardKey.control, LogicalKeyboardKey.alt},
      );

      await expectLater(
        () => settings.saveHotkey(
          HotkeyAction.prevGrenade,
          HotkeyConfig(
            key: LogicalKeyboardKey.keyF,
            modifiers: {
              LogicalKeyboardKey.controlLeft,
              LogicalKeyboardKey.altRight,
            },
          ),
        ),
        throwsA(isA<HotkeyConflictException>()),
      );

      await settings.resetHotkeys();
      final reset = settings.getHotkeys();
      expect(
        reset[HotkeyAction.nextGrenade]?.key,
        LogicalKeyboardKey.pageDown,
      );
    });

    test('桌面端无 settings.json 时迁移不被 _customDataPath 短路且保存及 reload 后路径不丢失',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final rootDir =
          await Directory.systemTemp.createTemp('gh_settings_migrate_');
      final appSupportDir = Directory(p.join(rootDir.path, 'app_support'))
        ..createSync();
      final customDataDir = Directory(p.join(rootDir.path, 'custom_data'))
        ..createSync();
      File(p.join(appSupportDir.path, 'custom_data_path.txt'))
          .writeAsStringSync(customDataDir.path, flush: true);

      const pathProviderChannel =
          MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, (call) async {
        if (call.method == 'getApplicationSupportDirectory') {
          return appSupportDir.path;
        }
        return rootDir.path;
      });
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, null);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      SharedPreferences.setMockInitialValues({
        'overlay_opacity': 0.55,
        'theme_mode': 1,
        'close_to_tray': false,
      });

      final resolvedSupport = await getApplicationSupportDirectory();
      expect(resolvedSupport.path, appSupportDir.path);
      expect(
        File(p.join(customDataDir.path, 'settings.json')).existsSync(),
        isFalse,
      );

      final settings = SettingsService();
      await settings.init();

      expect(settings.getCustomDataPath(), customDataDir.path);
      expect(settings.getOverlayOpacity(), 0.55);
      expect(settings.getThemeMode(), 1);
      expect(settings.getCloseToTray(), isFalse);

      final migratedFile = File(p.join(customDataDir.path, 'settings.json'));
      expect(migratedFile.existsSync(), isTrue);
      final migratedJson =
          jsonDecode(migratedFile.readAsStringSync()) as Map<String, dynamic>;
      expect(migratedJson.containsKey('custom_data_path'), isFalse);

      await settings.setOverlayOpacity(0.75);
      await settings.setShowMapGrenadeList(true);
      expect(settings.getCustomDataPath(), customDataDir.path);

      await settings.reload();
      expect(settings.getCustomDataPath(), customDataDir.path);
      expect(settings.getOverlayOpacity(), 0.75);
      expect(settings.getShowMapGrenadeList(), isTrue);
    });

    test('DesktopSettingsStorage.saveSettingsEntries 并发多键写入不丢失且 null 移除键',
        () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_settings_concurrent_');
      addTearDown(() async {
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final settingsFile = File(p.join(rootDir.path, 'settings.json'));
      // 并发提交多个不同键与删除操作验证串行落盘不相互覆盖
      final futures = <Future<Map<String, dynamic>?>>[
        for (var i = 0; i < 20; i++)
          DesktopSettingsStorage.saveSettingsEntries(
            settingsFile,
            {'concurrent_key_$i': i},
          ),
      ];
      final results = await Future.wait(futures);
      final finalFromWrites = results.last!;
      for (var i = 0; i < 20; i++) {
        expect(finalFromWrites['concurrent_key_$i'], i);
      }

      final diskBeforeDelete =
          await DesktopSettingsStorage.loadSettingsFile(settingsFile);
      for (var i = 0; i < 20; i++) {
        expect(diskBeforeDelete['concurrent_key_$i'], i);
      }

      final afterDelete = await Future.wait([
        DesktopSettingsStorage.saveSettingsEntries(
          settingsFile,
          {'concurrent_key_3': null, 'concurrent_key_7': null},
        ),
        DesktopSettingsStorage.saveSettingsEntries(
          settingsFile,
          {'added_after': 'ok', 'concurrent_key_12': null},
        ),
      ]);
      final latestCache = afterDelete.last!;
      expect(latestCache.containsKey('concurrent_key_3'), isFalse);
      expect(latestCache.containsKey('concurrent_key_7'), isFalse);
      expect(latestCache.containsKey('concurrent_key_12'), isFalse);
      expect(latestCache['added_after'], 'ok');
      expect(latestCache['concurrent_key_0'], 0);
      expect(latestCache['concurrent_key_19'], 19);

      final diskAfterDelete =
          jsonDecode(settingsFile.readAsStringSync()) as Map<String, dynamic>;
      expect(diskAfterDelete.containsKey('concurrent_key_3'), isFalse);
      expect(diskAfterDelete.containsKey('concurrent_key_7'), isFalse);
      expect(diskAfterDelete.containsKey('concurrent_key_12'), isFalse);
      expect(diskAfterDelete['added_after'], 'ok');
      expect(File('${settingsFile.path}.tmp').existsSync(), isFalse);
    });

    test('SettingsService 并发多键保存不丢失且 resetHotkeys 传入 null 删除配置键', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final rootDir =
          await Directory.systemTemp.createTemp('gh_settings_service_conc_');
      final appSupportDir = Directory(p.join(rootDir.path, 'app_support'))
        ..createSync();
      const pathProviderChannel =
          MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, (call) async {
        if (call.method == 'getApplicationSupportDirectory') {
          return appSupportDir.path;
        }
        return rootDir.path;
      });
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, null);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final settings = SettingsService();
      await settings.init();
      await Future.wait([
        settings.setOverlayOpacity(0.66),
        settings.setOverlaySize(2),
        settings.setCloseToTray(false),
        settings.setMapLineOpacity(0.45),
        settings.saveHotkey(
          HotkeyAction.nextGrenade,
          const HotkeyConfig(key: LogicalKeyboardKey.keyN),
        ),
      ]);

      expect(settings.getOverlayOpacity(), closeTo(0.66, 1e-9));
      expect(settings.getOverlaySize(), 2);
      expect(settings.getCloseToTray(), isFalse);
      expect(settings.getMapLineOpacity(), closeTo(0.45, 1e-9));
      expect(
        settings.getHotkeys()[HotkeyAction.nextGrenade]?.key,
        LogicalKeyboardKey.keyN,
      );

      final settingsFile =
          File(p.join(appSupportDir.path, 'data', 'settings.json'));
      var jsonOnDisk =
          jsonDecode(settingsFile.readAsStringSync()) as Map<String, dynamic>;
      expect(jsonOnDisk.containsKey('desktop_hotkeys'), isTrue);

      await settings.resetHotkeys();
      expect(
        settings.getHotkeys()[HotkeyAction.nextGrenade]?.key,
        LogicalKeyboardKey.pageDown,
      );
      jsonOnDisk =
          jsonDecode(settingsFile.readAsStringSync()) as Map<String, dynamic>;
      expect(jsonOnDisk.containsKey('desktop_hotkeys'), isFalse);
      expect(jsonOnDisk['overlay_size'], 2);
      expect(jsonOnDisk['close_to_tray'], isFalse);

      await settings.reload();
      expect(settings.getOverlayOpacity(), closeTo(0.66, 1e-9));
      expect(settings.getOverlaySize(), 2);
      expect(settings.getCloseToTray(), isFalse);
    });
  });

  group('AreaService 与 FavoriteFolderService 核心纯逻辑回归', () {
    test('AreaService 支持多边形区域、方形笔刷与橡皮擦覆盖判定', () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_area_geo_reg_');
      final isar = await _openTestIsar(tempDir, 'area_geo_reg');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final areaService = AreaService(isar);
      final shapeArea = MapArea(
        name: 'ShapeArea',
        colorValue: 0xFF4CAF50,
        mapId: 1,
        tagId: 1,
        createdAt: DateTime.now(),
        strokes: jsonEncode([
          {
            'isShape': true,
            'points': [
              {'x': 0.2, 'y': 0.2},
              {'x': 0.6, 'y': 0.2},
              {'x': 0.6, 'y': 0.6},
              {'x': 0.2, 'y': 0.6},
            ],
          },
          {
            'isEraser': true,
            'brushShape': 1,
            'widthRatio': 0.08,
            'points': [
              {'x': 0.4, 'y': 0.4},
            ],
          },
        ]),
      );

      expect(areaService.isPointInArea(0.25, 0.25, shapeArea), isTrue);
      expect(areaService.isPointInArea(0.42, 0.42, shapeArea), isFalse);
      expect(areaService.isPointInArea(0.8, 0.8, shapeArea), isFalse);
    });

    test('FavoriteFolderService 默认收藏夹唯一且空名称拒绝创建', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_fav_folder_reg_');
      final isar = await _openTestIsar(tempDir, 'fav_folder_reg');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final folderService = FavoriteFolderService(isar);
      final defaultA = await folderService.getOrCreateDefaultFolder(1);
      final defaultB = await folderService.getOrCreateDefaultFolder(1);

      expect(defaultA.id, defaultB.id);
      expect(folderService.isDefaultFolder(defaultA), isTrue);
      await expectLater(
        () => folderService.createFolder(1, '   '),
        throwsStateError,
      );
    });

    test('AreaService.syncAreaTag 多楼层与 useImpactPoint 下不误删跨层、wallbang 及无爆点标签',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_area_sync_multilayer_');
      final isar = await _openTestIsar(tempDir, 'area_sync_multilayer');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Nuke', backgroundPath: '');
      final upperLayer = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
      final lowerLayer = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([upperLayer, lowerLayer]);
        map.layers.addAll([upperLayer, lowerLayer]);
        await map.layers.save();
      });

      final areaService = AreaService(isar);
      final upperArea = await areaService.createArea(
        name: 'A包点',
        colorValue: 0xFF4CAF50,
        mapId: map.id,
        layerId: upperLayer.id,
        strokes: jsonEncode([
          {
            'isShape': true,
            'points': [
              {'x': 0.1, 'y': 0.1},
              {'x': 0.4, 'y': 0.1},
              {'x': 0.4, 'y': 0.4},
              {'x': 0.1, 'y': 0.4},
            ],
          },
        ]),
      );

      final upperHitImpact = Grenade(
        title: 'Upper Hit Impact',
        type: GrenadeType.smoke,
        xRatio: 0.8,
        yRatio: 0.8,
      )
        ..impactXRatio = 0.25
        ..impactYRatio = 0.25;
      final upperMissImpact = Grenade(
        title: 'Upper Miss Impact',
        type: GrenadeType.smoke,
        xRatio: 0.25,
        yRatio: 0.25,
      )
        ..impactXRatio = 0.85
        ..impactYRatio = 0.85;
      final upperNoImpact = Grenade(
        title: 'Upper No Impact',
        type: GrenadeType.flash,
        xRatio: 0.8,
        yRatio: 0.8,
      );
      final upperWallbang = Grenade(
        title: 'Upper Wallbang',
        type: GrenadeType.wallbang,
        xRatio: 0.8,
        yRatio: 0.8,
      )
        ..impactXRatio = 0.85
        ..impactYRatio = 0.85;
      final lowerSmoke = Grenade(
        title: 'Lower Smoke',
        type: GrenadeType.smoke,
        xRatio: 0.8,
        yRatio: 0.8,
      )
        ..impactXRatio = 0.85
        ..impactYRatio = 0.85;

      await isar.writeTxn(() async {
        await isar.grenades.putAll([
          upperHitImpact,
          upperMissImpact,
          upperNoImpact,
          upperWallbang,
          lowerSmoke,
        ]);
        for (final g in [
          upperHitImpact,
          upperMissImpact,
          upperNoImpact,
          upperWallbang,
        ]) {
          g.layer.value = upperLayer;
          await g.layer.save();
        }
        lowerSmoke.layer.value = lowerLayer;
        await lowerSmoke.layer.save();

        await isar.grenadeTags.putAll([
          GrenadeTag(grenadeId: upperMissImpact.id, tagId: upperArea.tagId),
          GrenadeTag(grenadeId: upperNoImpact.id, tagId: upperArea.tagId),
          GrenadeTag(grenadeId: upperWallbang.id, tagId: upperArea.tagId),
          GrenadeTag(grenadeId: lowerSmoke.id, tagId: upperArea.tagId),
        ]);
      });

      final summary =
          await areaService.syncAreaTag(upperArea, useImpactPoint: true);
      expect(summary.processedGrenades, 2);
      expect(summary.matchedGrenades, 1);
      expect(summary.addedLinks, 1);
      expect(summary.removedLinks, 1);

      final remainingLinks = await isar.grenadeTags
          .filter()
          .tagIdEqualTo(upperArea.tagId)
          .findAll();
      expect(
        remainingLinks.map((e) => e.grenadeId).toSet(),
        equals({
          upperHitImpact.id,
          upperNoImpact.id,
          upperWallbang.id,
          lowerSmoke.id,
        }),
      );
    });

    test('SettingsService 并发写入期间异步 reload() 不将内存新设置回滚为磁盘旧值', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final rootDir =
          await Directory.systemTemp.createTemp('gh_settings_reload_race_');
      final appSupportDir = Directory(p.join(rootDir.path, 'app_support'))
        ..createSync();
      final dataDir = Directory(p.join(appSupportDir.path, 'data'))
        ..createSync();

      Completer<String>? supportDirGate;
      const pathProviderChannel =
          MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, (call) async {
        if (call.method == 'getApplicationSupportDirectory') {
          final gate = supportDirGate;
          if (gate != null) {
            return gate.future;
          }
          return appSupportDir.path;
        }
        return rootDir.path;
      });
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, null);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final settings = SettingsService();
      await settings.init();
      await settings.setOverlayOpacity(0.30);

      final settingsFile = File(p.join(dataDir.path, 'settings.json'));
      expect(settingsFile.existsSync(), isTrue);

      supportDirGate = Completer<String>();
      final reloadFuture = settings.reload();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await settings.setOverlayOpacity(0.88);
      supportDirGate.complete(appSupportDir.path);
      await reloadFuture;

      expect(settings.getOverlayOpacity(), closeTo(0.88, 1e-9));
    });

    test('SystemTagEnsurer.ensureForAllMaps 保留已存在系统标签的用户自定义颜色', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_sys_tag_keep_color_');
      final isar = await _openTestIsar(tempDir, 'sys_tag_keep_color');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(
        name: 'Mirage',
        backgroundPath: '',
        iconPath: 'assets/icons/mirage_icon.svg',
      );
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
      });

      final ensurer = SystemTagEnsurer(isar);
      await ensurer.ensureForAllMaps();

      final tags = await isar.tags.filter().mapIdEqualTo(map.id).findAll();
      final roleTag = tags.firstWhere(
        (t) => t.dimension == TagDimension.role && t.name == 'CT方',
      );
      const customColor = 0xFF123456;
      await isar.writeTxn(() async {
        roleTag.colorValue = customColor;
        await isar.tags.put(roleTag);
      });

      await ensurer.ensureForAllMaps();
      final reloaded = await isar.tags.get(roleTag.id);
      expect(reloaded, isNotNull);
      expect(reloaded!.colorValue, customColor);
    });

    test('AreaService.autoTagAllGrenades 清除无 MapArea 空楼层道具的过时区域标签', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_auto_tag_empty_layer_');
      final isar = await _openTestIsar(tempDir, 'auto_tag_empty_layer');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Nuke', backgroundPath: '');
      final upperLayer = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
      final lowerLayer = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([upperLayer, lowerLayer]);
        map.layers.addAll([upperLayer, lowerLayer]);
        await map.layers.save();
      });

      final areaService = AreaService(isar);
      final upperArea = await areaService.createArea(
        name: 'A包点',
        colorValue: 0xFF4CAF50,
        mapId: map.id,
        layerId: upperLayer.id,
        strokes: jsonEncode([
          {
            'isShape': true,
            'points': [
              {'x': 0.1, 'y': 0.1},
              {'x': 0.4, 'y': 0.1},
              {'x': 0.4, 'y': 0.4},
              {'x': 0.1, 'y': 0.4},
            ],
          },
        ]),
      );

      final lowerGrenade = Grenade(
        title: '空楼层旧标道具',
        type: GrenadeType.smoke,
        xRatio: 0.25,
        yRatio: 0.25,
      );
      await isar.writeTxn(() async {
        await isar.grenades.put(lowerGrenade);
        lowerGrenade.layer.value = lowerLayer;
        await lowerGrenade.layer.save();
        await isar.grenadeTags.put(
          GrenadeTag(grenadeId: lowerGrenade.id, tagId: upperArea.tagId),
        );
      });

      final summary = await areaService.autoTagAllGrenades(map.id);
      expect(summary.removedLinks, 1);

      final remaining = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(lowerGrenade.id)
          .findAll();
      expect(remaining, isEmpty);
    });

    test('AreaService.updateArea 对系统区域标签改名时降级为随机 UUID、标记防复活并同步跨楼层名称颜色',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_update_sys_area_');
      final isar = await _openTestIsar(tempDir, 'update_sys_area');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(
        name: 'Vertigo',
        backgroundPath: '',
        iconPath: 'assets/icons/vertigo_icon.svg',
      );
      final upperLayer = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
      final lowerLayer = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
      final oldSystemUuid = TagUuidService.buildSystemTagUuid(
        mapName: 'Vertigo',
        mapIconPath: 'assets/icons/vertigo_icon.svg',
        dimension: TagDimension.area,
        tagName: 'A坡道',
      );
      late Tag sysAreaTag;
      late MapArea upperArea;
      late MapArea lowerArea;

      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([upperLayer, lowerLayer]);
        map.layers.addAll([upperLayer, lowerLayer]);
        await map.layers.save();

        sysAreaTag = Tag(
          tagUuid: oldSystemUuid,
          name: 'A坡道',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
        );
        await isar.tags.put(sysAreaTag);

        final now = DateTime(2026, 11, 24);
        upperArea = MapArea(
          name: 'A坡道',
          colorValue: 0xFF4CAF50,
          strokes: '[]',
          mapId: map.id,
          layerId: upperLayer.id,
          tagId: sysAreaTag.id,
          createdAt: now,
        );
        lowerArea = MapArea(
          name: 'A坡道',
          colorValue: 0xFF4CAF50,
          strokes: '[]',
          mapId: map.id,
          layerId: lowerLayer.id,
          tagId: sysAreaTag.id,
          createdAt: now,
        );
        await isar.mapAreas.putAll([upperArea, lowerArea]);
      });

      final areaService = AreaService(isar);
      await areaService.updateArea(
        area: upperArea,
        name: '自定义新坡道',
        colorValue: 0xFFE91E63,
        strokes: '[{"points":[[0.1,0.1]]}]',
        layerId: upperLayer.id,
      );

      final updatedTag = await isar.tags.get(sysAreaTag.id);
      expect(updatedTag, isNotNull);
      expect(updatedTag!.isSystem, isFalse);
      expect(updatedTag.name, '自定义新坡道');
      expect(updatedTag.colorValue, 0xFFE91E63);
      expect(updatedTag.tagUuid, isNot(oldSystemUuid));

      final deletedUuids =
          await SystemTagEnsurer(isar).loadDeletedSystemTagUuids(map.id);
      expect(deletedUuids, contains(oldSystemUuid.trim().toLowerCase()));

      final syncedLower = await isar.mapAreas.get(lowerArea.id);
      expect(syncedLower, isNotNull);
      expect(syncedLower!.name, '自定义新坡道');
      expect(syncedLower.colorValue, 0xFFE91E63);
    });

    test('HotkeyConfig.tryFromJson 遇未知 keyId 返回 null 不回退 keyG', () {
      expect(
        HotkeyConfig.tryFromJson(
            const {'keyId': 0x99999999, 'modifierIds': []}),
        isNull,
      );
      expect(
        HotkeyConfig.tryFromJson(const {
          'keyId': 0x00000067,
          'modifierIds': [0x88888888],
        }),
        isNull,
      );
      expect(HotkeyConfig.tryFromJson('invalid'), isNull);

      final valid = HotkeyConfig.tryFromJson(
        HotkeyConfig(key: LogicalKeyboardKey.keyH).toJson(),
      );
      expect(valid, isNotNull);
      expect(valid!.key, LogicalKeyboardKey.keyH);
    });

    testWidgets('DesktopHotkeySection 渲染隐藏悬浮窗、向上滚动与向下滚动热键项', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: DesktopHotkeySection(
                hotkeys: defaultHotkeyBindings(),
                onEditHotkey: (_, __) {},
                onResetHotkeys: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('隐藏悬浮窗'), findsOneWidget);
      expect(find.text('向上滚动'), findsOneWidget);
      expect(find.text('向下滚动'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test('AreaService.createArea 传入 existingTagId 改名系统预设标签时对称降级并防复活', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_create_area_demote_');
      final isar = await _openTestIsar(tempDir, 'create_area_demote');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(
        name: 'Mirage',
        backgroundPath: '',
        iconPath: 'assets/icons/mirage_icon.svg',
      );
      final upperLayer = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
      final lowerLayer = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
      final oldSystemUuid = TagUuidService.buildSystemTagUuid(
        mapName: 'Mirage',
        mapIconPath: 'assets/icons/mirage_icon.svg',
        dimension: TagDimension.area,
        tagName: 'A1',
      );
      late Tag sysAreaTag;
      late MapArea existingArea;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([upperLayer, lowerLayer]);
        map.layers.addAll([upperLayer, lowerLayer]);
        await map.layers.save();
        sysAreaTag = Tag(
          tagUuid: oldSystemUuid,
          name: 'A1',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
        );
        await isar.tags.put(sysAreaTag);
        existingArea = MapArea(
          name: 'A1',
          colorValue: 0xFF4CAF50,
          strokes: '[]',
          mapId: map.id,
          layerId: upperLayer.id,
          tagId: sysAreaTag.id,
          createdAt: DateTime(2026, 11, 24),
        );
        await isar.mapAreas.put(existingArea);
      });

      final areaService = AreaService(isar);
      final created = await areaService.createArea(
        name: '自定义A1大坡',
        colorValue: 0xFF2196F3,
        strokes: '[{"points":[[0.2,0.2]]}]',
        mapId: map.id,
        layerId: lowerLayer.id,
        existingTagId: sysAreaTag.id,
      );

      expect(created.tagId, sysAreaTag.id);
      final updatedTag = await isar.tags.get(sysAreaTag.id);
      expect(updatedTag, isNotNull);
      expect(updatedTag!.isSystem, isFalse);
      expect(updatedTag.name, '自定义A1大坡');
      expect(updatedTag.colorValue, 0xFF2196F3);
      expect(updatedTag.tagUuid, isNot(oldSystemUuid));

      final syncedSibling = await isar.mapAreas.get(existingArea.id);
      expect(syncedSibling?.name, '自定义A1大坡');
      expect(syncedSibling?.colorValue, 0xFF2196F3);

      final deletedUuids =
          await SystemTagEnsurer(isar).loadDeletedSystemTagUuids(map.id);
      expect(deletedUuids, contains(oldSystemUuid.trim().toLowerCase()));

      // 再次校验系统标签初始化不会重新复活已降级的旧系统区域标签
      await SystemTagEnsurer(isar).ensureForAllMaps();
      final afterEnsure = await isar.tags
          .filter()
          .mapIdEqualTo(map.id)
          .and()
          .tagUuidEqualTo(oldSystemUuid)
          .findAll();
      expect(afterEnsure, isEmpty);
    });

    test('AreaService.updateArea 切换 layerId 且旧楼层无剩余同标签区域时写入旧楼层 area 墓碑',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_area_layer_tomb_');
      final isar = await _openTestIsar(tempDir, 'area_layer_tomb');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Nuke', backgroundPath: '');
      final upperLayer = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
      final lowerLayer = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([upperLayer, lowerLayer]);
        map.layers.addAll([upperLayer, lowerLayer]);
        await map.layers.save();
      });

      final areaService = AreaService(isar);
      final areaA = await areaService.createArea(
        name: '双层区域',
        colorValue: 0xFF4CAF50,
        strokes: '[]',
        mapId: map.id,
        layerId: upperLayer.id,
      );
      final areaB = await areaService.createArea(
        name: '双层区域',
        colorValue: 0xFF4CAF50,
        strokes: '[]',
        mapId: map.id,
        layerId: upperLayer.id,
        existingTagId: areaA.tagId,
      );
      final tag = (await isar.tags.get(areaA.tagId))!;

      // 旧楼层仍有同标签区域 areaB 时切层不写入旧楼层墓碑
      await areaService.updateArea(
        area: areaA,
        name: '双层区域',
        colorValue: 0xFF4CAF50,
        strokes: '[]',
        layerId: lowerLayer.id,
      );
      var tombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.area],
      );
      expect(tombstones, isEmpty);

      // 移走旧楼层最后一块区域 areaB 后应写入旧楼层 area 墓碑
      await areaService.updateArea(
        area: areaB,
        name: '双层区域',
        colorValue: 0xFF4CAF50,
        strokes: '[]',
        layerId: lowerLayer.id,
      );
      tombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.area],
      );
      final expectedCompositeKey =
          '${LanSyncEntityTombstoneType.area}|${tag.tagUuid}|upper';
      expect(tombstones.keys, equals([expectedCompositeKey]));
      final entry = tombstones[expectedCompositeKey]!;
      expect(entry.mapName, 'Nuke');
      expect(entry.payload['tagUuid'], tag.tagUuid);
      expect(entry.payload['layerName'], 'Upper');
    });

    test('AreaService.syncAreaTag 同楼层多块区域与 layerId==null 区域合并命中且不互相摘除标签',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_area_merge_hit_');
      final isar = await _openTestIsar(tempDir, 'area_merge_hit');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      String squareStrokes(double min, double max) => jsonEncode([
            {
              'isShape': true,
              'points': [
                {'x': min, 'y': min},
                {'x': max, 'y': min},
                {'x': max, 'y': max},
                {'x': min, 'y': max},
              ],
            },
          ]);

      final map = GameMap(name: 'Vertigo', backgroundPath: '');
      final upperLayer = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
      final lowerLayer = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([upperLayer, lowerLayer]);
        map.layers.addAll([upperLayer, lowerLayer]);
        await map.layers.save();
      });

      final areaService = AreaService(isar);
      final upperBlockA = await areaService.createArea(
        name: '中路复合区',
        colorValue: 0xFF4CAF50,
        mapId: map.id,
        layerId: upperLayer.id,
        strokes: squareStrokes(0.1, 0.25),
      );
      final upperBlockB = await areaService.createArea(
        name: '中路复合区',
        colorValue: 0xFF4CAF50,
        mapId: map.id,
        layerId: upperLayer.id,
        existingTagId: upperBlockA.tagId,
        strokes: squareStrokes(0.4, 0.55),
      );
      expect(upperBlockB.tagId, upperBlockA.tagId);
      final globalArea = await areaService.createArea(
        name: '中路复合区',
        colorValue: 0xFF4CAF50,
        mapId: map.id,
        layerId: null,
        existingTagId: upperBlockA.tagId,
        strokes: squareStrokes(0.7, 0.85),
      );

      final gInBlockA = Grenade(
        title: 'Upper BlockA',
        type: GrenadeType.smoke,
        xRatio: 0.15,
        yRatio: 0.15,
      );
      final gInBlockB = Grenade(
        title: 'Upper BlockB',
        type: GrenadeType.smoke,
        xRatio: 0.45,
        yRatio: 0.45,
      );
      final gUpperOut = Grenade(
        title: 'Upper Out',
        type: GrenadeType.smoke,
        xRatio: 0.62,
        yRatio: 0.62,
      );
      final gLowerInGlobal = Grenade(
        title: 'Lower In Global',
        type: GrenadeType.smoke,
        xRatio: 0.78,
        yRatio: 0.78,
      );
      final gLowerInBlockAOnly = Grenade(
        title: 'Lower In UpperBlockOnly',
        type: GrenadeType.smoke,
        xRatio: 0.15,
        yRatio: 0.15,
      );

      await isar.writeTxn(() async {
        await isar.grenades.putAll([
          gInBlockA,
          gInBlockB,
          gUpperOut,
          gLowerInGlobal,
          gLowerInBlockAOnly,
        ]);
        for (final g in [gInBlockA, gInBlockB, gUpperOut]) {
          g.layer.value = upperLayer;
          await g.layer.save();
        }
        for (final g in [gLowerInGlobal, gLowerInBlockAOnly]) {
          g.layer.value = lowerLayer;
          await g.layer.save();
        }
        await isar.grenadeTags.putAll([
          GrenadeTag(grenadeId: gInBlockB.id, tagId: upperBlockA.tagId),
          GrenadeTag(grenadeId: gUpperOut.id, tagId: upperBlockA.tagId),
          GrenadeTag(
              grenadeId: gLowerInBlockAOnly.id, tagId: upperBlockA.tagId),
        ]);
      });

      // 同步 upperBlockA 应合并 upperBlockB 与 globalArea，只移除上层越界的 gUpperOut
      final layerSummary = await areaService.syncAreaTag(upperBlockA);
      expect(layerSummary.matchedGrenades, 2);
      expect(layerSummary.addedLinks, 1);
      expect(layerSummary.removedLinks, 1);

      var taggedIds = (await isar.grenadeTags
              .filter()
              .tagIdEqualTo(upperBlockA.tagId)
              .findAll())
          .map((e) => e.grenadeId)
          .toSet();
      expect(
        taggedIds,
        equals({gInBlockA.id, gInBlockB.id, gLowerInBlockAOnly.id}),
      );

      // 同步 layerId==null 全图区域应跨所有楼层合并命中并摘除下层越界标记
      final globalSummary = await areaService.syncAreaTag(globalArea);
      expect(globalSummary.processedGrenades, 5);
      expect(globalSummary.matchedGrenades, 3);
      expect(globalSummary.addedLinks, 1);
      expect(globalSummary.removedLinks, 1);

      taggedIds = (await isar.grenadeTags
              .filter()
              .tagIdEqualTo(upperBlockA.tagId)
              .findAll())
          .map((e) => e.grenadeId)
          .toSet();
      expect(
          taggedIds, equals({gInBlockA.id, gInBlockB.id, gLowerInGlobal.id}));
    });

    test('FavoriteFolderService.renameFolder 写入旧 nameKey 墓碑并同步关联道具编辑状态',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_fav_rename_tomb_');
      final isar = await _openTestIsar(tempDir, 'fav_rename_tomb');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final oldTime = DateTime(2026, 1, 1);
      final map = GameMap(name: 'Inferno', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });

      final folderService = FavoriteFolderService(isar);
      final folder = await folderService.createFolder(map.id, 'A点爆弹夹');
      final otherFolder = await folderService.createFolder(map.id, 'B点保留夹');
      final linkedGrenade = Grenade(
        title: '关联道具',
        type: GrenadeType.smoke,
        xRatio: 0.2,
        yRatio: 0.2,
        isFavorite: true,
        favoriteFolderId: folder.id,
        created: oldTime,
        updated: oldTime,
        hasLocalEdits: false,
      );
      final unrelatedGrenade = Grenade(
        title: '无关道具',
        type: GrenadeType.flash,
        xRatio: 0.3,
        yRatio: 0.3,
        isFavorite: true,
        favoriteFolderId: otherFolder.id,
        created: oldTime,
        updated: oldTime,
        hasLocalEdits: false,
      );
      await isar.writeTxn(() async {
        await isar.grenades.putAll([linkedGrenade, unrelatedGrenade]);
      });

      await folderService.renameFolder(folder.id, '新A点战术夹');

      final reloadedFolder = await isar.favoriteFolders.get(folder.id);
      expect(reloadedFolder?.name, '新A点战术夹');
      expect(reloadedFolder?.nameKey, '新a点战术夹');

      final reloadedLinked = await isar.grenades.get(linkedGrenade.id);
      final reloadedUnrelated = await isar.grenades.get(unrelatedGrenade.id);
      expect(reloadedLinked?.hasLocalEdits, isTrue);
      expect(reloadedLinked!.updatedAt.isAfter(oldTime), isTrue);
      expect(reloadedUnrelated?.hasLocalEdits, isFalse);
      expect(reloadedUnrelated?.updatedAt, oldTime);

      final tombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.favoriteFolder],
      );
      const expectedKey =
          '${LanSyncEntityTombstoneType.favoriteFolder}|inferno|a点爆弹夹';
      expect(tombstones.keys, equals([expectedKey]));
      final entry = tombstones[expectedKey]!;
      expect(entry.mapName, 'Inferno');
      expect(entry.payload['name'], 'A点爆弹夹');
      expect(entry.payload['nameKey'], 'a点爆弹夹');
    });
  });
}
