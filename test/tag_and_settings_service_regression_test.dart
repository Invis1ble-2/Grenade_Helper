import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/data/builtin_area_region_presets.dart';
import 'package:grenade_helper/data/map_area_presets.dart';
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/settings/hotkey_editor_dialog.dart';
import 'package:grenade_helper/screens/settings/settings_data_dialogs.dart';
import 'package:grenade_helper/screens/settings/settings_sections.dart';
import 'package:grenade_helper/screens/settings_screen.dart';
import 'package:grenade_helper/services/area/area_geometry.dart';
import 'package:grenade_helper/services/area_service.dart';
import 'package:grenade_helper/services/data/package_sync_helpers.dart'
    show buildAreaTombstoneKey;
import 'package:grenade_helper/services/default_area_export_service.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/map_management_service.dart';
import 'package:grenade_helper/services/settings/desktop_settings_storage.dart';
import 'package:grenade_helper/services/settings/hotkey_models.dart'
    show defaultHotkeyBindings;
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/tag/builtin_area_importer.dart';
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

  group('第五轮默认区域防复活、系统标签降级与维度持久化回归', () {
    test(
        'deleteArea(deleteTag:false) 清理本层绑定且 importMissingAreasForMap 不复活；forceOverwrite 恢复且不覆盖同名自定义区域',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_area_no_resurrect_');
      final isar = await _openTestIsar(tempDir, 'area_no_resurrect');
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
      final defaultLayer = MapLayer(
        name: 'Default',
        assetPath: 'assets/maps/mirage.png',
        sortOrder: 0,
      );
      final secondLayer = MapLayer(
        name: 'Second',
        assetPath: 'assets/maps/mirage_second.png',
        sortOrder: 1,
      );
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([defaultLayer, secondLayer]);
        map.layers.addAll([defaultLayer, secondLayer]);
        await map.layers.save();
      });

      final tagService = TagService(isar);
      final areaService = AreaService(isar);
      final importer = BuiltinAreaImporter(isar);
      await tagService.initializeSystemTags(map.id, map.name);

      final jungleTag = (await tagService.getAllTags(map.id))
          .firstWhere((t) => t.name == 'Jungle');
      final a1Tag = (await tagService.getAllTags(map.id))
          .firstWhere((t) => t.name == 'A1');
      final jungleDefaultArea = await isar.mapAreas
          .filter()
          .mapIdEqualTo(map.id)
          .tagIdEqualTo(jungleTag.id)
          .and()
          .layerIdEqualTo(defaultLayer.id)
          .findFirst();
      expect(jungleDefaultArea, isNotNull);

      // 在 secondLayer 补充同标签自定义几何块，验证删除 defaultLayer 几何时仅清理本层绑定
      final jungleSecondArea = await areaService.createArea(
        name: 'Jungle',
        colorValue: jungleTag.colorValue,
        strokes: '[{"isShape":true,"points":[{"x":0.1,"y":0.1}]}]',
        mapId: map.id,
        layerId: secondLayer.id,
        existingTagId: jungleTag.id,
      );
      expect(jungleSecondArea.tagId, jungleTag.id);

      final oldTime = DateTime(2026, 1, 1);
      final gDefault = Grenade(
        title: '默认层道具',
        type: GrenadeType.smoke,
        xRatio: 0.4,
        yRatio: 0.6,
        created: oldTime,
        updated: oldTime,
        hasLocalEdits: false,
      );
      final gSecond = Grenade(
        title: '二层道具',
        type: GrenadeType.smoke,
        xRatio: 0.4,
        yRatio: 0.6,
        created: oldTime,
        updated: oldTime,
        hasLocalEdits: false,
      );
      await isar.writeTxn(() async {
        await isar.grenades.putAll([gDefault, gSecond]);
        gDefault.layer.value = defaultLayer;
        await gDefault.layer.save();
        gSecond.layer.value = secondLayer;
        await gSecond.layer.save();
        await isar.grenadeTags.putAll([
          GrenadeTag(grenadeId: gDefault.id, tagId: jungleTag.id),
          GrenadeTag(grenadeId: gSecond.id, tagId: jungleTag.id),
        ]);
      });

      await areaService.deleteArea(jungleDefaultArea!, deleteTag: false);

      // Jungle 系统标签保留，但本层几何已删且本层绑定已清理，二层绑定保留
      expect(await isar.tags.get(jungleTag.id), isNotNull);
      expect(await isar.mapAreas.get(jungleDefaultArea.id), isNull);
      expect(
        await isar.grenadeTags
            .filter()
            .grenadeIdEqualTo(gDefault.id)
            .tagIdEqualTo(jungleTag.id)
            .count(),
        0,
      );
      expect(
        await isar.grenadeTags
            .filter()
            .grenadeIdEqualTo(gSecond.id)
            .tagIdEqualTo(jungleTag.id)
            .count(),
        1,
      );
      final touchedDefault = await isar.grenades.get(gDefault.id);
      expect(touchedDefault?.hasLocalEdits, isTrue);
      expect(touchedDefault!.updatedAt.isAfter(oldTime), isTrue);

      // 非破坏重导缺失区域不会复活用户删除的 Jungle 默认几何
      await importer.importMissingAreasForMap(map);
      final afterMissingImport = await isar.mapAreas
          .filter()
          .mapIdEqualTo(map.id)
          .tagIdEqualTo(jungleTag.id)
          .and()
          .layerIdEqualTo(defaultLayer.id)
          .findAll();
      expect(afterMissingImport, isEmpty);

      // 删除系统 A1 并创建同名用户自定义区域 (isSystem == false)
      await tagService.deleteTag(a1Tag.id, deleteRelatedAreas: true);
      const customUserStrokes =
          '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.3,"y":0.2}]}]';
      const customUserColor = 0xFF991122;
      final userCustomA1 = await areaService.createArea(
        name: 'A1',
        colorValue: customUserColor,
        strokes: customUserStrokes,
        mapId: map.id,
        layerId: defaultLayer.id,
      );
      final userCustomA1Tag = (await isar.tags.get(userCustomA1.tagId))!;
      expect(userCustomA1Tag.isSystem, isFalse);

      // forceOverwrite: true 恢复已删默认 Jungle 几何，且不覆盖已有同名用户自定义区域
      await importer.initializeForAllMaps(forceOverwrite: true);
      final restoredJungle = await isar.mapAreas
          .filter()
          .mapIdEqualTo(map.id)
          .tagIdEqualTo(jungleTag.id)
          .and()
          .layerIdEqualTo(defaultLayer.id)
          .findAll();
      expect(restoredJungle, hasLength(1));

      final keptUserTag = await isar.tags.get(userCustomA1Tag.id);
      final keptUserArea = await isar.mapAreas.get(userCustomA1.id);
      expect(keptUserTag?.isSystem, isFalse);
      expect(keptUserTag?.colorValue, customUserColor);
      expect(keptUserArea?.tagId, userCustomA1Tag.id);
      expect(keptUserArea?.colorValue, customUserColor);
      expect(keptUserArea?.strokes, customUserStrokes);
    });

    test(
        'TagService.updateTag 与 AreaService.updateArea 触发系统标签改名降级时 touch 关联道具并写旧 UUID 墓碑',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_sys_demote_tomb_');
      final isar = await _openTestIsar(tempDir, 'sys_demote_tomb');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final oldTime = DateTime(2026, 1, 1);
      final map = GameMap(
        name: 'Mirage',
        backgroundPath: '',
        iconPath: 'assets/icons/mirage_icon.svg',
      );
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final uuidA1 = TagUuidService.buildSystemTagUuid(
        mapName: 'Mirage',
        mapIconPath: 'assets/icons/mirage_icon.svg',
        dimension: TagDimension.area,
        tagName: 'A1',
      );
      final uuidVip = TagUuidService.buildSystemTagUuid(
        mapName: 'Mirage',
        mapIconPath: 'assets/icons/mirage_icon.svg',
        dimension: TagDimension.area,
        tagName: 'VIP',
      );

      late Tag tagA1;
      late Tag tagVip;
      late MapArea areaVip;
      late Grenade grenadeA1;
      late Grenade grenadeVip;

      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();

        tagA1 = Tag(
          tagUuid: uuidA1,
          name: 'A1',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
          updated: oldTime,
        );
        tagVip = Tag(
          tagUuid: uuidVip,
          name: 'VIP',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
          updated: oldTime,
        );
        await isar.tags.putAll([tagA1, tagVip]);

        areaVip = MapArea(
          name: 'VIP',
          colorValue: 0xFF4CAF50,
          strokes: '[]',
          mapId: map.id,
          layerId: layer.id,
          tagId: tagVip.id,
          createdAt: oldTime,
          updated: oldTime,
        );
        await isar.mapAreas.put(areaVip);

        grenadeA1 = Grenade(
          title: 'A1绑定道具',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
          created: oldTime,
          updated: oldTime,
          hasLocalEdits: false,
        );
        grenadeVip = Grenade(
          title: 'VIP绑定道具',
          type: GrenadeType.flash,
          xRatio: 0.3,
          yRatio: 0.3,
          created: oldTime,
          updated: oldTime,
          hasLocalEdits: false,
        );
        await isar.grenades.putAll([grenadeA1, grenadeVip]);
        await isar.grenadeTags.putAll([
          GrenadeTag(grenadeId: grenadeA1.id, tagId: tagA1.id),
          GrenadeTag(grenadeId: grenadeVip.id, tagId: tagVip.id),
        ]);
      });

      final tagService = TagService(isar);
      final areaService = AreaService(isar);

      tagA1.name = '自定义A1';
      await tagService.updateTag(tagA1);
      await areaService.updateArea(
        area: areaVip,
        name: '自定义VIP',
        colorValue: 0xFFFF9800,
        strokes: '[]',
        layerId: layer.id,
      );

      final deletedUuids =
          await SystemTagEnsurer(isar).loadDeletedSystemTagUuids(map.id);
      expect(deletedUuids,
          containsAll([uuidA1.toLowerCase(), uuidVip.toLowerCase()]));

      final touchedA1 = await isar.grenades.get(grenadeA1.id);
      final touchedVip = await isar.grenades.get(grenadeVip.id);
      expect(touchedA1?.hasLocalEdits, isTrue);
      expect(touchedA1!.updatedAt.isAfter(oldTime), isTrue);
      expect(touchedVip?.hasLocalEdits, isTrue);
      expect(touchedVip!.updatedAt.isAfter(oldTime), isTrue);

      final tagTombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.tag],
      );
      expect(
        tagTombstones.containsKey('${LanSyncEntityTombstoneType.tag}|$uuidA1'),
        isTrue,
      );
      expect(
        tagTombstones.containsKey('${LanSyncEntityTombstoneType.tag}|$uuidVip'),
        isTrue,
      );
      final areaTombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.area],
      );
      expect(
        areaTombstones
            .containsKey('${LanSyncEntityTombstoneType.area}|$uuidVip|default'),
        isTrue,
      );
    });

    test('标签分组自定义维度名称持久化、重启重载恢复与恢复默认', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_dim_name_persist_');
      final isar = await _openTestIsar(tempDir, 'dim_name_persist');
      addTearDown(() async {
        TagDimension.loadFromMap(const {});
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
      });

      final tagService = TagService(isar);
      final ensurer = SystemTagEnsurer(isar);

      await tagService.saveCustomDimensionName(TagDimension.role, '攻防阵营');
      await tagService.saveCustomDimensionName(TagDimension.purpose, '战术意图');
      expect(TagDimension.getName(TagDimension.role), '攻防阵营');
      expect(TagDimension.getName(TagDimension.purpose), '战术意图');

      // 清空内存静态缓存模拟冷重启，再调用 initializeSystemTags 重载持久化维度名
      TagDimension.loadFromMap(const {});
      expect(TagDimension.getName(TagDimension.role), '角色');
      await tagService.initializeSystemTags(map.id, map.name);
      expect(TagDimension.getName(TagDimension.role), '攻防阵营');
      expect(TagDimension.getName(TagDimension.purpose), '战术意图');

      // 传空白恢复默认，仅移除对应维度而保留其余自定义维度名
      await tagService.saveCustomDimensionName(TagDimension.role, '   ');
      expect(TagDimension.getName(TagDimension.role), '角色');
      expect(TagDimension.getName(TagDimension.purpose), '战术意图');
      expect(await ensurer.loadCustomDimensionNames(),
          {TagDimension.purpose: '战术意图'});

      // 清空全部自定义维度名后持久化键移除
      await tagService.saveCustomDimensionName(TagDimension.purpose, '');
      expect(TagDimension.getName(TagDimension.purpose), '目的');
      final prefs = await SharedPreferences.getInstance();
      expect(
          prefs.containsKey('tag_service.custom_dimension_names.v1'), isFalse);
    });
  });

  group('第五轮设置迁移、热键同步与界面 clamp 回归', () {
    test('SettingsService.moveData 拦截同路径与父子嵌套，跳过忽略项并支持跨 Zone 互斥写锁', () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_move_data_guard_');
      addTearDown(() async {
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final srcDir = Directory(p.join(rootDir.path, 'src'))..createSync();
      final childDir = Directory(p.join(srcDir.path, 'nested_target'))
        ..createSync();
      final dstDir = Directory(p.join(rootDir.path, 'dst'));

      File(p.join(srcDir.path, 'keep.txt')).writeAsStringSync('hello');
      File(p.join(srcDir.path, 'lock')).writeAsStringSync('lock');
      File(p.join(srcDir.path, 'temp_write.tmp')).writeAsStringSync('tmp');
      File(p.join(srcDir.path, 'default.isar.lock')).writeAsStringSync('lck');

      // 同路径与父子嵌套拦截防止无限递归拷贝
      await SettingsService.moveData(
          srcDir.path, '${srcDir.path}${p.separator}');
      await expectLater(
        () => SettingsService.moveData(srcDir.path, childDir.path),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        () => SettingsService.moveData(childDir.path, srcDir.path),
        throwsA(isA<StateError>()),
      );

      // 正常目录迁移跳过系统忽略项与 .tmp 临时文件
      await SettingsService.moveData(srcDir.path, dstDir.path);
      expect(File(p.join(dstDir.path, 'keep.txt')).readAsStringSync(), 'hello');
      expect(File(p.join(dstDir.path, 'lock')).existsSync(), isFalse);
      expect(File(p.join(dstDir.path, 'temp_write.tmp')).existsSync(), isFalse);
      expect(
        File(p.join(dstDir.path, 'default.isar.lock')).existsSync(),
        isFalse,
      );

      // 跨 Zone 并发调用 DesktopSettingsStorage.saveSettingsEntries 不死锁且不丢失键
      final settingsFile = File(p.join(rootDir.path, 'zoned_settings.json'));
      await Future.wait([
        for (var i = 0; i < 6; i++)
          runZoned(
            () => DesktopSettingsStorage.saveSettingsEntries(
              settingsFile,
              {'zone_key_$i': i},
            ),
          ),
      ]);
      final loaded =
          await DesktopSettingsStorage.loadSettingsFile(settingsFile);
      for (var i = 0; i < 6; i++) {
        expect(loaded['zone_key_$i'], i);
      }
    });

    test('SettingsService.resetHotkeys 先同步清除内存缓存再落盘，防止并发读取脏热键', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final rootDir =
          await Directory.systemTemp.createTemp('gh_reset_hotkeys_sync_');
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
      await settings.saveHotkey(
        HotkeyAction.nextGrenade,
        const HotkeyConfig(key: LogicalKeyboardKey.keyB),
      );
      expect(
        settings.getHotkeys()[HotkeyAction.nextGrenade]?.key,
        LogicalKeyboardKey.keyB,
      );

      // 发起重置且尚未 await 落盘时，同步读取内存即刻恢复默认热键
      final resetFuture = settings.resetHotkeys();
      expect(
        settings.getHotkeys()[HotkeyAction.nextGrenade]?.key,
        LogicalKeyboardKey.pageDown,
      );
      await resetFuture;

      final settingsFile =
          File(p.join(appSupportDir.path, 'data', 'settings.json'));
      final diskMap =
          jsonDecode(settingsFile.readAsStringSync()) as Map<String, dynamic>;
      expect(diskMap.containsKey('desktop_hotkeys'), isFalse);
    });

    testWidgets('HotkeyEditorDialog 支持 Meta 修饰键录制并保存', (tester) async {
      HotkeyConfig? savedConfig;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: HotkeyEditorDialog(
              action: HotkeyAction.toggleOverlay,
              label: '显示/隐藏悬浮窗',
              currentConfig: const HotkeyConfig(key: LogicalKeyboardKey.keyG),
              onSave: (config) async {
                savedConfig = config;
                return null;
              },
            ),
          ),
        ),
      );

      await tester.tap(find.text('G'));
      await tester.pump();
      expect(find.text('请按下新的快捷键组合...'), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();

      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      expect(savedConfig, isNotNull);
      expect(savedConfig!.key, LogicalKeyboardKey.keyK);
      expect(savedConfig!.modifiers, contains(LogicalKeyboardKey.meta));
      expect(tester.takeException(), isNull);
    });

    testWidgets('SettingsSections 对越界透明度与索引安全 clamp 渲染不抛 RangeError',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  DesktopOverlaySection(
                    overlayOpacity: 0.0,
                    overlaySize: -1,
                    overlayNavSpeed: 99,
                    onOverlayOpacityChanged: (_) {},
                    onOverlaySizeChanged: (_) {},
                    onOverlayNavSpeedChanged: (_) {},
                  ),
                  DesktopOverlaySection(
                    overlayOpacity: double.nan,
                    overlaySize: 99,
                    overlayNavSpeed: -5,
                    onOverlayOpacityChanged: (_) {},
                    onOverlaySizeChanged: (_) {},
                    onOverlayNavSpeedChanged: (_) {},
                  ),
                  GeneralAppearanceSection(
                    isDesktop: true,
                    themeMode: 99,
                    closeToTray: true,
                    onThemeModeChanged: (_) {},
                    onCloseToTrayChanged: (_) {},
                  ),
                  MapDisplaySection(
                    isDesktop: true,
                    mapLineColor: 0xFFE040FB,
                    mapLineOpacity: 2.0,
                    impactAreaOpacity: -1.0,
                    mapMarkerUseEmoji: false,
                    onMapLineColorChanged: (_) {},
                    onMapLineOpacityChanged: (_) {},
                    onImpactAreaOpacityChanged: (_) {},
                    onMapMarkerUseEmojiChanged: (_) {},
                  ),
                  MarkerOperationSection(
                    isDesktop: false,
                    grenadeCreateMode: -3,
                    showMapGrenadeList: false,
                    highDensityClusterMode: true,
                    markerMoveMode: 99,
                    joystickOpacity: 0.0,
                    joystickSpeed: -2,
                    onGrenadeCreateModeChanged: (_) {},
                    onShowMapGrenadeListChanged: (_) {},
                    onHighDensityClusterModeChanged: (_) {},
                    onMarkerMoveModeChanged: (_) {},
                    onJoystickOpacityChanged: (_) {},
                    onJoystickSpeedChanged: (_) {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('30%'), findsOneWidget);
      expect(find.text('小 (500×800)'), findsOneWidget);
      expect(find.text('大 (600×950)'), findsOneWidget);
      expect(find.text('90%'), findsOneWidget);
      expect(find.text('100%'), findsOneWidget);
      expect(find.text('10%'), findsNWidgets(2));
      expect(find.text('5 档'), findsOneWidget);
      expect(find.text('1 档'), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    });
  });

  group('第六轮设置激活刷新、数据目录二次切换与区域标签删图闭环回归', () {
    Future<void> closeAndDeleteDir(Directory dir, List<Isar> isars) async {
      for (final isar in isars) {
        if (isar.isOpen) {
          await isar.close();
        }
      }
      // Windows libmdbx 释放 .isar-lck 句柄存在短暂延迟，等待锁消失后再删目录
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        if (!await dir.exists()) return;
        final hasLock = await dir.list(recursive: true, followLinks: false).any(
            (e) => e.path.endsWith('.isar-lck') || e.path.endsWith('.tmp'));
        if (!hasLock) break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    }

    testWidgets('SettingsScreen 在 isActiveTab 从 false 切为 true 时同步刷新最新配置',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory rootDir;
      late Directory dbDir;
      late Isar isar;
      await tester.runAsync(() async {
        rootDir = await Directory.systemTemp.createTemp('gh_settings_tab_');
        dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
        isar = await _openTestIsar(
          dbDir,
          'settings_tab_${DateTime.now().microsecondsSinceEpoch}',
        );
      });
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => rootDir.path);
      addTearDown(() async {
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 120));
          await closeAndDeleteDir(rootDir, [isar]);
        });
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
      });

      final settings = SettingsService();
      await tester.runAsync(() => settings.init());

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: SettingsScreen(settingsService: settings, isActiveTab: false),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('快捷键与悬浮窗'));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ListView), const Offset(0, -1200));
      await tester.pumpAndSettle();
      expect(find.text('3 档'), findsWidgets);

      // 外部先修改持久化配置，切入激活页签后应自动刷新显示最新 5 档
      var speedUpdated = false;
      unawaited(
        settings.setOverlayNavSpeed(5).whenComplete(() => speedUpdated = true),
      );
      for (var i = 0; i < 40 && !speedUpdated; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        await tester.pump(const Duration(milliseconds: 15));
      }
      expect(speedUpdated, isTrue);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: SettingsScreen(settingsService: settings, isActiveTab: true),
          ),
        ),
      );
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('5 档').evaluate().isNotEmpty) break;
      }
      expect(find.text('5 档'), findsWidgets);
      // 等待 _reloadSettingsFromService 后续 _loadDataPath 文件读取完成再卸载
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('SettingsDataActions 未重启二次切换以活跃 isar.directory 为源目录并支持直接切回',
        (tester) async {
      late Directory rootDir;
      late Directory dirA;
      late Directory dirB;
      late Directory dirC;
      late Isar isarA;
      await tester.runAsync(() async {
        rootDir = await Directory.systemTemp.createTemp('gh_data_switch2_');
        dirA = Directory(p.join(rootDir.path, 'dirA'))..createSync();
        dirB = Directory(p.join(rootDir.path, 'dirB'))..createSync();
        dirC = Directory(p.join(rootDir.path, 'dirC'))..createSync();
        isarA = await _openTestIsar(dirA, 'default');
        await isarA.writeTxn(() async {
          await isarA.gameMaps.put(
            GameMap(name: 'ActiveMapInA', backgroundPath: ''),
          );
        });
        File(p.join(dirA.path, 'media_in_a.png'))
            .writeAsBytesSync(const [1, 2, 3]);
      });

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => rootDir.path);
      final picker = _FakeSettingsDirPicker();
      FilePicker.platform = picker;
      addTearDown(() async {
        FilePicker.platform = FilePickerWindows();
        await tester.runAsync(() async {
          await closeAndDeleteDir(rootDir, [isarA]);
        });
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
      });

      final settings = SettingsService();
      await tester.runAsync(() async {
        await settings.init();
        // 模拟首次未重启切换：配置已指向 dirB，但活跃 Isar 仍在 dirA
        await settings.setCustomDataPath(dirB.path);
      });

      late BuildContext hostContext;
      late WidgetRef hostRef;
      var updatedPath = dirB.path;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isarA)],
          child: MaterialApp(
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) {
                  hostContext = context;
                  hostRef = ref;
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        ),
      );

      // 1) 未重启二次切换至 dirC：必须从活跃 dirA（而非空的 dirB）热备份 default.isar 与媒体
      picker.nextDir = dirC.path;
      var switchDone = false;
      unawaited(
        SettingsDataActions.changeDataDirectory(
          context: hostContext,
          settingsService: settings,
          currentDataPath: updatedPath,
          onPathUpdated: (val) => updatedPath = val,
          ref: hostRef,
        ).whenComplete(() => switchDone = true),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('立即迁移').evaluate().isNotEmpty) break;
      }
      expect(find.text('立即迁移'), findsOneWidget);
      await tester.tap(find.text('立即迁移'));
      for (var i = 0; i < 60 && !switchDone; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      await tester.pump();
      expect(find.text('我知道了'), findsOneWidget);
      await tester.tap(find.text('我知道了'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();

      expect(updatedPath, dirC.path);
      expect(File(p.join(dirC.path, 'media_in_a.png')).existsSync(), isTrue);
      expect(File(p.join(dirC.path, 'default.isar')).existsSync(), isTrue);
      GameMap? copiedMap;
      await tester.runAsync(() async {
        // 复制一份独立库名打开校验，避免与仍活跃的 default 实例冲突
        File(p.join(dirC.path, 'default.isar'))
            .copySync(p.join(dirC.path, 'verify_c.isar'));
        final migratedIsarC = await _openTestIsar(dirC, 'verify_c');
        copiedMap = migratedIsarC.gameMaps
            .filter()
            .nameEqualTo('ActiveMapInA')
            .findFirstSync();
        await migratedIsarC.close(deleteFromDisk: true);
      });
      expect(copiedMap, isNotNull);

      // 2) 未重启状态下直接切回当前活跃源目录 dirA，应提示无需重启并恢复配置
      picker.nextDir = dirA.path;
      var backDone = false;
      unawaited(
        SettingsDataActions.changeDataDirectory(
          context: hostContext,
          settingsService: settings,
          currentDataPath: updatedPath,
          onPathUpdated: (val) => updatedPath = val,
          ref: hostRef,
        ).whenComplete(() => backDone = true),
      );
      for (var i = 0; i < 40 && !backDone; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump();
      expect(backDone, isTrue);
      expect(updatedPath, dirA.path);
      expect(find.text('已切回当前正在使用的数据目录，无需重启'), findsOneWidget);
      final effectiveAfterBack =
          await tester.runAsync(() => settings.getEffectiveDataPath());
      expect(effectiveAfterBack, dirA.path);
    });

    test('DesktopSettingsStorage.moveData 迁移活跃库失败时清理半截临时文件', () async {
      final root = await Directory.systemTemp.createTemp('gh_move_fail_');
      final srcDir = Directory(p.join(root.path, 'src'))..createSync();
      final dstDir = Directory(p.join(root.path, 'dst'))..createSync();
      final activeIsar = await _openTestIsar(srcDir, 'default');
      addTearDown(() async {
        await activeIsar.close();
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      // 在目标目录放置同名目录占坑以触发 rename 失败，验证清理 .migrating.tmp 不残留半截文件
      Directory(p.join(dstDir.path, 'default.isar')).createSync();
      await expectLater(
        () => DesktopSettingsStorage.moveData(
          srcDir.path,
          dstDir.path,
          activeIsar: activeIsar,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        File(p.join(dstDir.path, 'default.isar.migrating.tmp')).existsSync(),
        isFalse,
      );
      expect(
        File(p.join(dstDir.path, 'default.isar.migrating.bak')).existsSync(),
        isFalse,
      );
    });

    test('AreaService.deleteArea 同层尚有同 tagId 区域时不写删除记录，最后一个被删时才写', () async {
      final dir = await Directory.systemTemp.createTemp('gh_area_del_multi_');
      final isar = await _openTestIsar(
        dir,
        'area_del_multi_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close();
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final now = DateTime(2026, 11, 25, 10);
      late GameMap map;
      late MapLayer layer;
      late Tag sysTag;
      late MapArea area1;
      late MapArea area2;
      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();
        sysTag = Tag(
          tagUuid: 'sys-a-site-uuid',
          name: 'A包点',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
          updated: now,
        );
        await isar.tags.put(sysTag);
        area1 = MapArea(
          name: 'A包点',
          colorValue: 0xFF4CAF50,
          strokes: '[{"isShape":true,"points":[{"x":0.2,"y":0.2}]}]',
          mapId: map.id,
          layerId: layer.id,
          tagId: sysTag.id,
          createdAt: now,
          updated: now,
        );
        area2 = MapArea(
          name: 'A包点',
          colorValue: 0xFF4CAF50,
          strokes: '[{"isShape":true,"points":[{"x":0.4,"y":0.4}]}]',
          mapId: map.id,
          layerId: layer.id,
          tagId: sysTag.id,
          createdAt: now,
          updated: now,
        );
        await isar.mapAreas.putAll([area1, area2]);
      });

      final areaService = AreaService(isar);
      final ensurer = SystemTagEnsurer(isar);
      await areaService.deleteArea(area1, deleteTag: false);
      expect(await ensurer.loadDeletedBuiltinAreaKeys(map.id), isEmpty);
      expect(await LanSyncLocalStore().loadEntityTombstones(), isEmpty);

      // 删除同层最后一个同 tagId 区域时才记录黑名单与墓碑
      await areaService.deleteArea(area2, deleteTag: false);
      expect(
        await ensurer.loadDeletedBuiltinAreaKeys(map.id),
        contains('sys-a-site-uuid|default'),
      );
      expect(
        (await LanSyncLocalStore().loadEntityTombstones()).values.any(
              (e) =>
                  e.entityType == LanSyncEntityTombstoneType.area &&
                  e.entityKey == 'sys-a-site-uuid|default',
            ),
        isTrue,
      );
    });

    test('AreaService.updateArea 切层离开清理旧层 GrenadeTag、touch 道具并记录系统删除黑名单',
        () async {
      final dir = await Directory.systemTemp.createTemp('gh_area_leave_layer_');
      final isar = await _openTestIsar(
        dir,
        'area_leave_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close();
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final tOld = DateTime(2026, 11, 20, 8);
      late GameMap map;
      late MapLayer layerUp;
      late MapLayer layerDown;
      late Tag sysTag;
      late MapArea area;
      late Grenade gUp;
      await isar.writeTxn(() async {
        map = GameMap(name: 'Vertigo', backgroundPath: '');
        layerUp = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        layerDown = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([layerUp, layerDown]);
        layerUp.map.value = map;
        layerDown.map.value = map;
        await layerUp.map.save();
        await layerDown.map.save();
        map.layers.addAll([layerUp, layerDown]);
        await map.layers.save();

        sysTag = Tag(
          tagUuid: 'sys-vertigo-a-uuid',
          name: 'A斜坡',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
          updated: tOld,
        );
        await isar.tags.put(sysTag);
        area = MapArea(
          name: 'A斜坡',
          colorValue: 0xFF4CAF50,
          strokes: '[{"isShape":true,"points":[{"x":0.2,"y":0.2}]}]',
          mapId: map.id,
          layerId: layerUp.id,
          tagId: sysTag.id,
          createdAt: tOld,
          updated: tOld,
        );
        await isar.mapAreas.put(area);

        gUp = Grenade(
          title: '上层道具',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
          created: tOld,
          updated: tOld,
          hasLocalEdits: false,
        );
        gUp.layer.value = layerUp;
        await isar.grenades.put(gUp);
        await gUp.layer.save();
        layerUp.grenades.add(gUp);
        await layerUp.grenades.save();
        await isar.grenadeTags.put(
          GrenadeTag(grenadeId: gUp.id, tagId: sysTag.id),
        );
      });

      await AreaService(isar).updateArea(
        area: area,
        name: 'A斜坡',
        colorValue: 0xFF4CAF50,
        strokes: '[{"isShape":true,"points":[{"x":0.5,"y":0.5}]}]',
        layerId: layerDown.id,
      );

      final links =
          await isar.grenadeTags.filter().grenadeIdEqualTo(gUp.id).findAll();
      expect(links, isEmpty);
      final touchedG = await isar.grenades.get(gUp.id);
      expect(touchedG!.hasLocalEdits, isTrue);
      expect(touchedG.updatedAt.isAfter(tOld), isTrue);
      expect(
        await SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(map.id),
        contains('sys-vertigo-a-uuid|upper'),
      );
    });

    test('AreaService.autoTagAllGrenades 保留无 MapArea 几何记录的区域标签手动绑定并同步有几何标签',
        () async {
      final dir = await Directory.systemTemp.createTemp('gh_auto_tag_nogeom_');
      final isar = await _openTestIsar(
        dir,
        'auto_tag_nogeom_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close();
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final tOld = DateTime(2026, 11, 20, 9);
      late GameMap map;
      late MapLayer layer;
      late Tag manualOnlyAreaTag;
      late Tag geomAreaTag;
      late Grenade gManualOnly;
      late Grenade gGeomSync;
      await isar.writeTxn(() async {
        map = GameMap(name: 'Dust2', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();
        manualOnlyAreaTag = Tag(
          tagUuid: 'manual-only-area-tag-uuid',
          name: '无几何手绑区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: tOld,
        );
        geomAreaTag = Tag(
          tagUuid: 'geom-area-tag-uuid',
          name: '有几何自动区',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: tOld,
        );
        await isar.tags.putAll([manualOnlyAreaTag, geomAreaTag]);
        gManualOnly = Grenade(
          title: '仅手绑无几何道具',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.8,
          yRatio: 0.8,
          created: tOld,
          updated: tOld,
          hasLocalEdits: false,
        );
        gGeomSync = Grenade(
          title: '有几何应自动补标道具',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
          created: tOld,
          updated: tOld,
          hasLocalEdits: false,
        );
        gManualOnly.layer.value = layer;
        gGeomSync.layer.value = layer;
        await isar.grenades.putAll([gManualOnly, gGeomSync]);
        await gManualOnly.layer.save();
        await gGeomSync.layer.save();
        layer.grenades.addAll([gManualOnly, gGeomSync]);
        await layer.grenades.save();
        await isar.grenadeTags.putAll([
          GrenadeTag(grenadeId: gManualOnly.id, tagId: manualOnlyAreaTag.id),
          GrenadeTag(grenadeId: gManualOnly.id, tagId: geomAreaTag.id),
        ]);
      });

      // 先验证全图没有任何 MapArea 时，无几何区域标签手动绑定保留且不误标 hasLocalEdits
      await AreaService(isar).autoTagAllGrenades(map.id);
      var manualLinks = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(gManualOnly.id)
          .findAll();
      expect(
        manualLinks.map((e) => e.tagId).toSet(),
        equals({manualOnlyAreaTag.id, geomAreaTag.id}),
      );
      var untouchedManual = await isar.grenades.get(gManualOnly.id);
      expect(untouchedManual!.hasLocalEdits, isFalse);
      expect(untouchedManual.updatedAt, tOld);

      // 为 geomAreaTag 添加 MapArea 几何后，仅对有几何记录的标签做增删同步，仍保留无几何手绑标签
      await isar.writeTxn(() async {
        await isar.mapAreas.put(
          MapArea(
            name: '有几何自动区',
            colorValue: 0xFF2196F3,
            strokes:
                '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.3,"y":0.1},{"x":0.3,"y":0.3},{"x":0.1,"y":0.3}]}]',
            mapId: map.id,
            layerId: layer.id,
            tagId: geomAreaTag.id,
            createdAt: tOld,
            updated: tOld,
          ),
        );
      });
      await AreaService(isar).autoTagAllGrenades(map.id);
      manualLinks = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(gManualOnly.id)
          .findAll();
      expect(manualLinks.map((e) => e.tagId).toList(), [manualOnlyAreaTag.id]);
      final geomLinks = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(gGeomSync.id)
          .findAll();
      expect(geomLinks.map((e) => e.tagId).toList(), [geomAreaTag.id]);
      final updatedManual = await isar.grenades.get(gManualOnly.id);
      final updatedGeom = await isar.grenades.get(gGeomSync.id);
      expect(updatedManual!.hasLocalEdits, isTrue);
      expect(updatedGeom!.hasLocalEdits, isTrue);
    });

    test('TagService.deleteTag touch 关联道具，BuiltinAreaImporter 名称大小写去空格归一化匹配',
        () async {
      final dir = await Directory.systemTemp.createTemp('gh_tag_del_builtin_');
      final isar = await _openTestIsar(
        dir,
        'tag_del_builtin_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close();
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final tOld = DateTime(2026, 11, 20, 10);
      late GameMap mirage;
      late Tag customTag;
      late Tag existingSysAreaTag;
      late Grenade g;
      final mirageFloors = builtinAreaRegionPresets['mirage']!;
      final firstFloor = mirageFloors.entries.first;
      final firstPreset = firstFloor.value.first;
      final firstPresetName = firstPreset.name;
      var targetFloorAsset = firstPreset.floorKey ?? firstFloor.key;
      if (firstPreset.floorStrokesJson != null) {
        final decodedFloors =
            jsonDecode(firstPreset.floorStrokesJson!) as Map<String, dynamic>;
        targetFloorAsset = decodedFloors.keys.first;
      }
      await isar.writeTxn(() async {
        mirage = GameMap(
          name: 'Mirage',
          backgroundPath: 'assets/maps/mirage.svg',
        );
        final layer = MapLayer(
          name: 'Default',
          assetPath: targetFloorAsset,
          sortOrder: 0,
        );
        await isar.gameMaps.put(mirage);
        await isar.mapLayers.put(layer);
        layer.map.value = mirage;
        await layer.map.save();
        mirage.layers.add(layer);
        await mirage.layers.save();

        customTag = Tag(
          tagUuid: 'custom-del-touch-uuid',
          name: '待删自定义标',
          colorValue: 0xFF9C27B0,
          dimension: TagDimension.custom,
          mapId: mirage.id,
          updated: tOld,
        );
        // 用首尾空白与小写匹配内置区域几何预设名
        existingSysAreaTag = Tag(
          tagUuid: 'custom-case-matched-uuid',
          name: '  ${firstPresetName.toLowerCase()}  ',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: mirage.id,
          updated: tOld,
        );
        await isar.tags.putAll([customTag, existingSysAreaTag]);

        g = Grenade(
          title: '测试touch道具',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.4,
          yRatio: 0.4,
          created: tOld,
          updated: tOld,
          hasLocalEdits: false,
        );
        g.layer.value = layer;
        await isar.grenades.put(g);
        await g.layer.save();
        layer.grenades.add(g);
        await layer.grenades.save();
        await isar.grenadeTags.put(
          GrenadeTag(grenadeId: g.id, tagId: customTag.id),
        );
      });

      await TagService(isar).deleteTag(customTag.id);
      final touchedG = await isar.grenades.get(g.id);
      expect(touchedG!.hasLocalEdits, isTrue);
      expect(touchedG.updatedAt.isAfter(tOld), isTrue);

      await BuiltinAreaImporter(isar).importMissingAreasForMap(mirage);
      final areas = await isar.mapAreas
          .filter()
          .tagIdEqualTo(existingSysAreaTag.id)
          .findAll();
      expect(areas, isNotEmpty);
    });

    test(
        'MapManagementService 删图直清系统标签不发系统标签墓碑且 DefaultAreaExportService 按 updatedAt 去重',
        () async {
      final dir = await Directory.systemTemp.createTemp('gh_map_del_export_');
      final isar = await _openTestIsar(
        dir,
        'map_del_export_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close();
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 22, 10);
      late GameMap customMap;
      late MapLayer layer;
      late Tag sysTag;
      late Tag customTag;
      await isar.writeTxn(() async {
        customMap = GameMap(
          name: 'CustomArenaX',
          backgroundPath: p.join(dir.path, 'custom_bg.png'),
        );
        layer = MapLayer(
          name: 'Default',
          assetPath: p.join(dir.path, 'custom_layer.png'),
          sortOrder: 0,
        );
        await isar.gameMaps.put(customMap);
        await isar.mapLayers.put(layer);
        layer.map.value = customMap;
        await layer.map.save();
        customMap.layers.add(layer);
        await customMap.layers.save();

        sysTag = Tag(
          tagUuid: 'sys-arena-no-tomb-uuid',
          name: '中路',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: customMap.id,
          updated: tOld,
        );
        customTag = Tag(
          tagUuid: 'custom-arena-tomb-uuid',
          name: '自定义区',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.custom,
          isSystem: false,
          mapId: customMap.id,
          updated: tOld,
        );
        await isar.tags.putAll([sysTag, customTag]);

        // id 较小但 updatedAt 更新的记录应胜出导出
        final newerSmallerIdArea = MapArea(
          name: '中路',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":false,"points":[{"x":0.88,"y":0.88}],"brushSize":0.05}]',
          mapId: customMap.id,
          layerId: layer.id,
          tagId: sysTag.id,
          createdAt: tOld,
          updated: tNew,
        );
        final olderLargerIdArea = MapArea(
          name: '中路',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":false,"points":[{"x":0.11,"y":0.11}],"brushSize":0.05}]',
          mapId: customMap.id,
          layerId: layer.id,
          tagId: sysTag.id,
          createdAt: tNew,
          updated: tOld,
        );
        await isar.mapAreas.putAll([newerSmallerIdArea, olderLargerIdArea]);
      });

      final exportedCode = await const DefaultAreaExportService()
          .exportCurrentMapDefaultAreaPresets(map: customMap, isar: isar);
      expect(exportedCode, contains('880'));
      expect(exportedCode, isNot(contains('110')));

      await MapManagementService(isar).deleteCustomMaps([customMap]);
      expect(await isar.tags.get(sysTag.id), isNull);
      expect(await isar.tags.get(customTag.id), isNull);
      final tombstones = await LanSyncLocalStore().loadEntityTombstones();
      expect(
        tombstones.values.any((e) => e.entityKey == 'sys-arena-no-tomb-uuid'),
        isFalse,
      );
      expect(
        tombstones.values.any((e) => e.entityKey == 'custom-arena-tomb-uuid'),
        isTrue,
      );
    });
  });

  group('第七轮目录恢复默认、同名自定义区标与退化多边形导出回归', () {
    testWidgets('SettingsDataActions 手动选回默认目录与恢复默认均可清除 custom_data_path.txt',
        (tester) async {
      late Directory rootDir;
      late Directory dirB;
      late Isar isarB;
      await tester.runAsync(() async {
        rootDir = await Directory.systemTemp.createTemp('gh_restore_default_');
        dirB = Directory(p.join(rootDir.path, 'dirB'))..createSync();
        isarB = await _openTestIsar(dirB, 'default');
      });

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => rootDir.path);
      final picker = _FakeSettingsDirPicker();
      FilePicker.platform = picker;
      addTearDown(() async {
        FilePicker.platform = FilePickerWindows();
        await tester.runAsync(() async {
          if (isarB.isOpen) {
            await isarB.close();
          }
          for (var i = 0; i < 15; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            if (!await rootDir.exists()) break;
            final hasLock = await rootDir
                .list(recursive: true, followLinks: false)
                .any((e) =>
                    e.path.endsWith('.isar-lck') || e.path.endsWith('.tmp'));
            if (!hasLock) break;
          }
          if (await rootDir.exists()) {
            await rootDir.delete(recursive: true);
          }
        });
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
      });

      final settings = SettingsService();
      late String defaultDataPath;
      await tester.runAsync(() async {
        await settings.init();
        defaultDataPath = await SettingsService.getDefaultDataPath();
        await settings.setCustomDataPath(dirB.path);
      });
      final configFile = File(p.join(rootDir.path, 'custom_data_path.txt'));
      expect(configFile.existsSync(), isTrue);

      late BuildContext hostContext;
      late WidgetRef hostRef;
      var updatedPath = dirB.path;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isarB)],
          child: MaterialApp(
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) {
                  hostContext = context;
                  hostRef = ref;
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        ),
      );

      // 1) 手动选回默认目录时直接归一化清除 custom_data_path.txt 并更新路径
      picker.nextDir = defaultDataPath;
      var manualDone = false;
      unawaited(
        SettingsDataActions.changeDataDirectory(
          context: hostContext,
          settingsService: settings,
          currentDataPath: updatedPath,
          onPathUpdated: (val) => updatedPath = val,
          ref: hostRef,
        ).whenComplete(() => manualDone = true),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('不迁移直接切换').evaluate().isNotEmpty) break;
      }
      await tester.tap(find.text('不迁移直接切换'));
      for (var i = 0; i < 40 && !manualDone; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('我知道了').evaluate().isNotEmpty) {
          await tester.tap(find.text('我知道了'));
        }
      }
      await tester.pump(const Duration(milliseconds: 300));
      expect(updatedPath, defaultDataPath);
      expect(settings.getCustomDataPath(), isNull);
      expect(configFile.existsSync(), isFalse);

      // 2) 若遗留 custom_data_path.txt 指向默认目录，点击恢复默认仍应清除配置并刷新路径
      await tester.runAsync(() async {
        await settings.setCustomDataPath(defaultDataPath);
      });
      expect(configFile.existsSync(), isTrue);
      updatedPath = 'stale-path';
      var resetDone = false;
      unawaited(
        SettingsDataActions.resetToDefaultPath(
          context: hostContext,
          settingsService: settings,
          currentDataPath: updatedPath,
          defaultDataPath: defaultDataPath,
          onPathUpdated: (val) => updatedPath = val,
          ref: hostRef,
        ).whenComplete(() => resetDone = true),
      );
      for (var i = 0; i < 40 && !resetDone; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump();
      expect(resetDone, isTrue);
      expect(updatedPath, defaultDataPath);
      expect(settings.getCustomDataPath(), isNull);
      expect(configFile.existsSync(), isFalse);
      expect(find.text('已恢复默认数据目录配置'), findsOneWidget);
    });

    test('BuiltinAreaImporter 遇同名自定义区标保留不重建，同维度再编辑不重名异常', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_builtin_custom_');
      final isar = await _openTestIsar(
        tempDir,
        'builtin_custom_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final inferno = GameMap(name: 'Inferno', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      const validCustomStrokes =
          '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.3,"y":0.4}]}]';
      late Tag customAreaTag;
      late MapArea customArea;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(inferno);
        await isar.mapLayers.put(layer);
        inferno.layers.add(layer);
        await inferno.layers.save();
        customAreaTag = Tag(
          tagUuid: 'custom-inferno-a1-uuid',
          name: 'A1',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.area,
          isSystem: false,
          mapId: inferno.id,
        );
        await isar.tags.put(customAreaTag);
        customArea = MapArea(
          name: 'A1',
          colorValue: 0xFF2196F3,
          strokes: validCustomStrokes,
          mapId: inferno.id,
          layerId: layer.id,
          tagId: customAreaTag.id,
          createdAt: DateTime.utc(2026, 1, 1),
        );
        await isar.mapAreas.put(customArea);
      });

      await BuiltinAreaImporter(isar).initializeForAllMaps();

      final a1Tags = await isar.tags
          .filter()
          .mapIdEqualTo(inferno.id)
          .dimensionEqualTo(TagDimension.area)
          .nameEqualTo('A1')
          .findAll();
      expect(a1Tags, hasLength(1));
      expect(a1Tags.single.id, customAreaTag.id);
      expect(a1Tags.single.isSystem, isFalse);
      expect(a1Tags.single.colorValue, 0xFF2196F3);

      final persistedArea = await isar.mapAreas.get(customArea.id);
      expect(persistedArea, isNotNull);
      expect(persistedArea!.strokes, validCustomStrokes);

      // 同名同维度再编辑校验（带 excludingTagId 或 TagService.updateTag）不报重名异常
      await AreaService(isar).ensureAreaTagNameUnique(
        mapId: inferno.id,
        name: 'A1',
        dimension: TagDimension.area,
        excludingTagId: customAreaTag.id,
      );
      await TagService(isar).updateTag(customAreaTag);
    });

    test(
        'hasEffectiveAreaStrokes、isPointInParsedStrokes 与 DefaultAreaExportService 过滤全擦空与退化多边形',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_area_empty_');
      final isar = await _openTestIsar(
        tempDir,
        'area_empty_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      // 1) 橡皮擦全擦空判定为空且点位不命中
      final erasedAllStrokes = <AreaStrokeData>[
        const AreaStrokeData(
          points: [Offset(0.5, 0.5)],
          widthRatio: 0.02,
          isEraser: false,
        ),
        const AreaStrokeData(
          points: [Offset(0.5, 0.5)],
          widthRatio: 0.08,
          isEraser: true,
        ),
      ];
      expect(hasEffectiveAreaStrokes(erasedAllStrokes), isFalse);
      expect(isPointInParsedStrokes(0.5, 0.5, erasedAllStrokes), isFalse);

      // 2) < 3 点 isShape: true 退化多边形既不有效也不命中
      final degeneratePoly = <AreaStrokeData>[
        const AreaStrokeData(
          points: [Offset(0.3, 0.3), Offset(0.5, 0.5)],
          widthRatio: 0.02,
          isEraser: false,
          isShape: true,
        ),
      ];
      expect(hasEffectiveAreaStrokes(degeneratePoly), isFalse);
      expect(isPointInParsedStrokes(0.3, 0.3, degeneratePoly), isFalse);
      expect(isPointInParsedStrokes(0.4, 0.4, degeneratePoly), isFalse);

      // 3) DefaultAreaExportService 过滤全擦空与退化多边形，仅在无有效区域时返回无区域空模板
      final map = GameMap(name: 'Inferno', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      late Tag sysTag;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        sysTag = Tag(
          tagUuid: 'sys-inferno-mid',
          name: '中路',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
        );
        await isar.tags.put(sysTag);
        final erasedArea = MapArea(
          name: '中路',
          colorValue: 0xFF4CAF50,
          strokes: jsonEncode([
            {
              'isShape': false,
              'isEraser': false,
              'brushSize': 0.02,
              'points': [
                {'x': 0.5, 'y': 0.5},
              ],
            },
            {
              'isShape': false,
              'isEraser': true,
              'brushSize': 0.08,
              'points': [
                {'x': 0.5, 'y': 0.5},
              ],
            },
          ]),
          mapId: map.id,
          layerId: layer.id,
          tagId: sysTag.id,
          createdAt: DateTime.utc(2026, 1, 1),
        );
        final degenerateArea = MapArea(
          name: '中路',
          colorValue: 0xFF4CAF50,
          strokes: jsonEncode([
            {
              'isShape': true,
              'isEraser': false,
              'points': [
                {'x': 0.2, 'y': 0.2},
                {'x': 0.4, 'y': 0.4},
              ],
            },
          ]),
          mapId: map.id,
          layerId: layer.id,
          tagId: sysTag.id,
          createdAt: DateTime.utc(2026, 1, 1),
        );
        final collapsedDegenerateArea = MapArea(
          name: '中路',
          colorValue: 0xFF4CAF50,
          strokes: jsonEncode([
            {
              'isShape': true,
              'isEraser': false,
              'points': [
                {'x': 0.20001, 'y': 0.20001},
                {'x': 0.20002, 'y': 0.20002},
                {'x': 0.4, 'y': 0.4},
              ],
            },
          ]),
          mapId: map.id,
          layerId: layer.id,
          tagId: sysTag.id,
          createdAt: DateTime.utc(2026, 1, 1),
        );
        await isar.mapAreas
            .putAll([erasedArea, degenerateArea, collapsedDegenerateArea]);
      });

      final emptyTemplate = await const DefaultAreaExportService()
          .exportCurrentMapDefaultAreaPresets(map: map, isar: isar);
      expect(emptyTemplate, contains("'inferno': {"));
      expect(emptyTemplate, contains('// 当前地图暂无可导出的默认区域数据'));
      expect(emptyTemplate, isNot(contains('中路')));

      // 同图另增 1 个有效区域，验证全擦空与退化区域被跳过而有效区域仍正常导出
      await isar.writeTxn(() async {
        final a1Tag = Tag(
          tagUuid: 'sys-inferno-a1',
          name: 'A1',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
        );
        await isar.tags.put(a1Tag);
        await isar.mapAreas.put(
          MapArea(
            name: 'A1',
            colorValue: 0xFF2196F3,
            strokes: jsonEncode([
              {
                'isShape': true,
                'isEraser': false,
                'points': [
                  {'x': 0.2, 'y': 0.2},
                  {'x': 0.4, 'y': 0.2},
                  {'x': 0.3, 'y': 0.4},
                ],
              },
            ]),
            mapId: map.id,
            layerId: layer.id,
            tagId: a1Tag.id,
            createdAt: DateTime.utc(2026, 1, 1),
          ),
        );
      });
      final mixedTemplate = await const DefaultAreaExportService()
          .exportCurrentMapDefaultAreaPresets(map: map, isar: isar);
      expect(mixedTemplate, contains("name: 'A1'"));
      expect(mixedTemplate, isNot(contains("name: '中路'")));
    });
  });

  group('第十五轮设置并发 reload、待生效目录同步与内置区域颜色/系统 UUID 隔离回归', () {
    test('SettingsService 非桌面端 reload 并发写版本保护，桌面端切换目录后写入同步落入待生效 settings.json',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({'overlay_nav_speed': 1});
      final prevDesktopOverride = SettingsService.debugIsDesktopOverride;
      addTearDown(() {
        SettingsService.debugIsDesktopOverride = prevDesktopOverride;
      });

      // 1) 非桌面端 reload 期间若发生并发写推进 _writeVersion，reload 不得回滚新内存值或重复通知
      SettingsService.debugIsDesktopOverride = false;
      final mobileService = SettingsService();
      await mobileService.init();
      expect(mobileService.getOverlayNavSpeed(), 1);
      var notifyCount = 0;
      mobileService.addListener(() => notifyCount++);

      final reloadFut = mobileService.reload();
      final writeFut = mobileService.setOverlayNavSpeed(5);
      await Future.wait([reloadFut, writeFut]);
      expect(notifyCount, 1);

      // 2) 桌面端切换数据目录后未重启期间写入设置，同步落入待生效目标目录 settings.json
      SettingsService.debugIsDesktopOverride = true;
      final rootDir =
          await Directory.systemTemp.createTemp('gh_pending_settings_sync_');
      final defaultDir = Directory(p.join(rootDir.path, 'default'))
        ..createSync();
      final pendingDir = Directory(p.join(rootDir.path, 'pending'))
        ..createSync();
      File(p.join(pendingDir.path, 'settings.json')).writeAsStringSync('{}');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              pathChannel, (call) async => defaultDir.path);
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final desktopService = SettingsService();
      await desktopService.init();
      await desktopService.setCustomDataPath(pendingDir.path);
      await desktopService.setOverlayNavSpeed(4);

      final pendingSaved = await DesktopSettingsStorage.loadSettingsFile(
        File(p.join(pendingDir.path, 'settings.json')),
      );
      expect(pendingSaved['overlay_nav_speed'], 4);
    });

    test(
        'BuiltinAreaImporter(forceOverwrite: true) 对齐预设颜色不虚增计数并清墓碑，createArea/updateArea 清理对应墓碑与黑名单',
        () async {
      SharedPreferences.setMockInitialValues({});
      final dir =
          await Directory.systemTemp.createTemp('gh_builtin_color_tomb_');
      final isar = await _openTestIsar(
        dir,
        'builtin_color_tomb_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      late GameMap mirage;
      late MapLayer layer;
      await isar.writeTxn(() async {
        mirage = GameMap(
          name: 'Mirage',
          backgroundPath: 'assets/maps/mirage.png',
          iconPath: 'assets/icons/mirage_icon.svg',
        );
        layer = MapLayer(
          name: 'Default',
          assetPath: 'assets/maps/mirage.png',
          sortOrder: 0,
        );
        await isar.gameMaps.put(mirage);
        await isar.mapLayers.put(layer);
        layer.map.value = mirage;
        await layer.map.save();
        mirage.layers.add(layer);
        await mirage.layers.save();
      });

      // 首次强制初始化内置区域，再以相同状态二次强制初始化，验证不虚增 updatedAreas
      final importer = BuiltinAreaImporter(isar);
      await importer.initializeForAllMaps(forceOverwrite: true);
      final sampleArea =
          (await isar.mapAreas.filter().mapIdEqualTo(mirage.id).findAll())
              .first;
      final sampleTag = (await isar.tags.get(sampleArea.tagId))!;
      final tombstoneKey = buildAreaTombstoneKey(
        tagUuid: sampleTag.tagUuid,
        layerName: 'Default',
      );
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: sampleTag.tagUuid,
          mapName: 'Mirage',
          deletedAt: 1700000000000,
          payload: {'tagUuid': sampleTag.tagUuid},
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.area,
          entityKey: tombstoneKey,
          mapName: 'Mirage',
          deletedAt: 1700000000000,
          payload: {'tagUuid': sampleTag.tagUuid, 'layerName': 'Default'},
        ),
      ]);

      final secondSummary =
          await importer.initializeForAllMaps(forceOverwrite: true);
      expect(secondSummary.updatedAreas, 0);
      final remainingTombstones =
          await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const {
          LanSyncEntityTombstoneType.tag,
          LanSyncEntityTombstoneType.area,
        },
      );
      expect(
        remainingTombstones.values.any((e) => e.entityKey == tombstoneKey),
        isFalse,
      );

      // 删除某系统区后记录黑名单与墓碑，经 AreaService.createArea / updateArea 重建后应自动清理
      final areaService = AreaService(isar);
      await SystemTagEnsurer(isar)
          .markDeletedBuiltinAreaKey(mirage.id, sampleTag.tagUuid, 'Default');
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.area,
          entityKey: tombstoneKey,
          mapName: 'Mirage',
          deletedAt: 1700000001000,
          payload: {'tagUuid': sampleTag.tagUuid, 'layerName': 'Default'},
        ),
      ]);
      await areaService.updateArea(
        area: sampleArea,
        name: sampleArea.name,
        colorValue: sampleArea.colorValue,
        strokes: sampleArea.strokes,
        layerId: layer.id,
      );
      final clearedBlacklist =
          await SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(mirage.id);
      expect(
        clearedBlacklist,
        isNot(contains(SystemTagEnsurer.buildDeletedBuiltinAreaKey(
            sampleTag.tagUuid, 'Default'))),
      );
      final afterAreaTombs = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const {LanSyncEntityTombstoneType.area},
      );
      expect(
        afterAreaTombs.values.any((e) => e.entityKey == tombstoneKey),
        isFalse,
      );

      await areaService.createArea(
        name: sampleTag.name,
        colorValue: sampleTag.colorValue,
        strokes: sampleArea.strokes,
        mapId: mirage.id,
        layerId: layer.id,
        existingTagId: sampleTag.id,
      );
      expect(
        await SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(mirage.id),
        isNot(contains(SystemTagEnsurer.buildDeletedBuiltinAreaKey(
            sampleTag.tagUuid, 'Default'))),
      );
    });

    test('SystemTagEnsurer.ensureTagUuids 在两张共用同一内置图标地图间不误判冲突也不覆盖时间戳',
        () async {
      final dir =
          await Directory.systemTemp.createTemp('gh_shared_icon_tag_uuid_');
      final isar = await _openTestIsar(
        dir,
        'shared_icon_uuid_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final tOld = DateTime(2026, 11, 20, 12);
      const sharedIcon = 'assets/icons/mirage_icon.svg';
      final deterministicUuid = TagUuidService.buildSystemTagUuid(
        mapName: '地图甲',
        mapIconPath: sharedIcon,
        dimension: TagDimension.role,
        tagName: '进攻方(T)',
      );

      late Tag tagMap1;
      late Tag tagMap2;
      await isar.writeTxn(() async {
        final map1 = GameMap(
          name: '地图甲',
          backgroundPath: '',
          iconPath: sharedIcon,
        );
        final map2 = GameMap(
          name: '地图乙',
          backgroundPath: '',
          iconPath: sharedIcon,
        );
        await isar.gameMaps.putAll([map1, map2]);
        tagMap1 = Tag(
          tagUuid: deterministicUuid,
          name: '进攻方(T)',
          colorValue: 0xFFFF9800,
          dimension: TagDimension.role,
          isSystem: true,
          mapId: map1.id,
          updated: tOld,
        );
        tagMap2 = Tag(
          tagUuid: deterministicUuid,
          name: '进攻方(T)',
          colorValue: 0xFFFF9800,
          dimension: TagDimension.role,
          isSystem: true,
          mapId: map2.id,
          updated: tOld,
        );
        await isar.tags.putAll([tagMap1, tagMap2]);
      });

      final summary = await SystemTagEnsurer(isar).ensureTagUuids();
      expect(summary.migratedCount, 0);
      final reloaded1 = (await isar.tags.get(tagMap1.id))!;
      final reloaded2 = (await isar.tags.get(tagMap2.id))!;
      expect(reloaded1.tagUuid, deterministicUuid);
      expect(reloaded2.tagUuid, deterministicUuid);
      expect(reloaded1.updatedAt, tOld);
      expect(reloaded2.updatedAt, tOld);
    });
  });

  group('第八轮设置目录加载解耦与系统区标防劫持回归', () {
    testWidgets(
        'SettingsScreen 在 reload 与 getEffectiveDataPath 期间并发修改普通设置仍完成数据目录渲染而不卡加载中',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory rootDir;
      late Directory dbDir;
      late Isar isar;
      await tester.runAsync(() async {
        rootDir = await Directory.systemTemp.createTemp('gh_settings_epoch_');
        dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
        isar = await _openTestIsar(
          dbDir,
          'settings_epoch_${DateTime.now().microsecondsSinceEpoch}',
        );
      });
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => rootDir.path);
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
      });

      final reloadGate = Completer<void>();
      final dataPathGate = Completer<void>();
      final settings = _DelayedDataPathSettingsService(
        reloadGate: reloadGate,
        dataPathGate: dataPathGate,
        effectivePath: p.join(rootDir.path, 'custom_repo_dir'),
      );
      await tester.runAsync(() => settings.init());

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home:
                  SettingsScreen(settingsService: settings, isActiveTab: true),
            ),
          ),
        );
        await tester.pump();

        // 1) reload 未完成时先修改普通设置（递增 _mutationEpoch），再释放 reloadGate，应继续调用 _loadDataPath
        await tester.tap(find.text('浅色'));
        await tester.pump();
        reloadGate.complete();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (settings.reloadCompleted) break;
        }
        expect(settings.reloadCompleted, isTrue);

        // 切到数据管理页观察此时仍在等待 dataPathGate，显示加载中...
        await tester.tap(find.text('数据管理'));
        await tester.pumpAndSettle();
        expect(find.text('加载中...'), findsOneWidget);

        // 2) getEffectiveDataPath 挂起期间再切回修改普通设置（再次递增 _mutationEpoch），随后完成路径加载
        await tester.tap(find.text('外观与地图'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('深色'));
        await tester.pump();
        dataPathGate.complete();
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }

        await tester.tap(find.text('数据管理'));
        await tester.pumpAndSettle();
        expect(find.text('加载中...'), findsNothing);
        expect(
          find.text(p.join(rootDir.path, 'custom_repo_dir')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      } finally {
        if (!reloadGate.isCompleted) reloadGate.complete();
        if (!dataPathGate.isCompleted) dataPathGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 16; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) {
            await rootDir.delete(recursive: true);
          }
        });
      }
    });

    test('BuiltinAreaImporter forceOverwrite 与 SystemTagEnsurer 闭环不劫持同名自定义区域标签',
        () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir =
          await Directory.systemTemp.createTemp('gh_hijack_closure_');
      final isar = await _openTestIsar(
        tempDir,
        'hijack_closure_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final inferno = GameMap(name: 'Inferno', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(inferno);
        await isar.mapLayers.put(layer);
        inferno.layers.add(layer);
        await inferno.layers.save();
      });

      // 1) 初始化内置系统标签与区域后，删除内置区标 A1 与 香蕉道
      await BuiltinAreaImporter(isar).initializeForAllMaps();
      await SystemTagEnsurer(isar).ensureForMap(inferno);

      final builtinA1 = await isar.tags
          .filter()
          .mapIdEqualTo(inferno.id)
          .dimensionEqualTo(TagDimension.area)
          .nameEqualTo('A1')
          .findFirst();
      final builtinBanana = await isar.tags
          .filter()
          .mapIdEqualTo(inferno.id)
          .dimensionEqualTo(TagDimension.area)
          .nameEqualTo('香蕉道')
          .findFirst();
      expect(builtinA1, isNotNull);
      expect(builtinBanana, isNotNull);

      final tagService = TagService(isar);
      await tagService.deleteTag(builtinA1!.id);
      await tagService.deleteTag(builtinBanana!.id);

      // 2) 自建同名自定义区域标签 A1（保留独特 UUID、颜色、分组名与自定义区域多边形）
      const customUuid = 'user-custom-a1-uuid-keep';
      const customColor = 0xFF00BCD4;
      const customGroup = '我的自定义分组';
      const customStrokes =
          '[{"isShape":true,"points":[{"x":0.15,"y":0.15},{"x":0.35,"y":0.15},{"x":0.25,"y":0.35}]}]';
      late Tag customA1;
      late MapArea customA1Area;
      await isar.writeTxn(() async {
        customA1 = Tag(
          tagUuid: customUuid,
          name: 'A1',
          colorValue: customColor,
          dimension: TagDimension.area,
          groupName: customGroup,
          isSystem: false,
          mapId: inferno.id,
        );
        await isar.tags.put(customA1);
        customA1Area = MapArea(
          name: 'A1',
          colorValue: customColor,
          strokes: customStrokes,
          mapId: inferno.id,
          layerId: layer.id,
          tagId: customA1.id,
          createdAt: DateTime.utc(2026, 2, 1),
        );
        await isar.mapAreas.put(customA1Area);
      });

      // 3) 依次执行 BuiltinAreaImporter(forceOverwrite: true) 与 SystemTagEnsurer.ensureForMap
      await BuiltinAreaImporter(isar)
          .initializeForAllMaps(forceOverwrite: true);
      await SystemTagEnsurer(isar).ensureForMap(inferno);

      final a1Tags = await isar.tags
          .filter()
          .mapIdEqualTo(inferno.id)
          .dimensionEqualTo(TagDimension.area)
          .nameEqualTo('A1')
          .findAll();
      expect(a1Tags, hasLength(1));
      final preservedTag = a1Tags.single;
      expect(preservedTag.id, customA1.id);
      expect(preservedTag.isSystem, isFalse);
      expect(preservedTag.tagUuid, customUuid);
      expect(preservedTag.colorValue, customColor);
      expect(preservedTag.groupName, customGroup);

      final a1Areas =
          await isar.mapAreas.filter().tagIdEqualTo(customA1.id).findAll();
      expect(a1Areas, hasLength(1));
      expect(a1Areas.single.id, customA1Area.id);
      expect(a1Areas.single.strokes, customStrokes);

      // 未被自定义占位的已删内置区标 香蕉道 正常按 forceOverwrite 恢复为系统标签
      final restoredBanana = await isar.tags
          .filter()
          .mapIdEqualTo(inferno.id)
          .dimensionEqualTo(TagDimension.area)
          .nameEqualTo('香蕉道')
          .findFirst();
      expect(restoredBanana, isNotNull);
      expect(restoredBanana!.isSystem, isTrue);
    });

    testWidgets('SettingsScreen 页面卸载后触发目录切换路径回调及等待确认框/异步重置期间退页不抛异常',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory rootDir;
      late Directory dirA;
      late Directory dirB;
      late Isar isar;
      await tester.runAsync(() async {
        rootDir = await Directory.systemTemp.createTemp('gh_settings_disp_');
        dirA = Directory(p.join(rootDir.path, 'dirA'))..createSync();
        dirB = Directory(p.join(rootDir.path, 'dirB'))..createSync();
        isar = await _openTestIsar(dirA, 'default');
      });

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => rootDir.path);
      final picker = _FakeSettingsDirPicker();
      FilePicker.platform = picker;
      addTearDown(() async {
        FilePicker.platform = FilePickerWindows();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) {
            await rootDir.delete(recursive: true);
          }
        });
      });

      final pathGate = Completer<void>();
      final resetGate = Completer<void>();
      final settings = _AsyncControlledSettingsService(
        customDataPathGate: pathGate,
        resetHotkeysGate: resetGate,
      );
      await tester.runAsync(() async {
        await settings.init();
        await settings.setCustomDataPath(dirB.path);
      });
      settings.enableGates = true;

      var showSettings = true;
      late StateSetter rebuildHost;

      Widget buildHost(Key key) {
        return ProviderScope(
          key: key,
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: StatefulBuilder(
              builder: (_, setState) {
                rebuildHost = setState;
                return showSettings
                    ? SettingsScreen(
                        settingsService: settings,
                        isActiveTab: true,
                      )
                    : const Scaffold(body: Center(child: Text('已退出设置页')));
              },
            ),
          ),
        );
      }

      // 1) 目录切换挂起在 setCustomDataPath 时先卸载 SettingsScreen，随后释放完成触发 _updateDataPath
      await tester.pumpWidget(buildHost(const ValueKey('settings_disp_1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('数据管理'));
      await tester.pumpAndSettle();
      picker.nextDir = dirA.path;
      await tester.tap(find.text('更改目录'));
      for (var i = 0; i < 40 && !settings.setCustomDataPathEntered; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(settings.setCustomDataPathEntered, isTrue);

      rebuildHost(() => showSettings = false);
      await tester.pumpAndSettle();
      expect(find.text('已退出设置页'), findsOneWidget);

      pathGate.complete();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(tester.takeException(), isNull);

      // 2) 重置热键：先等待确认框期间退页再点确定；再测确认后异步 resetHotkeys 期间退页
      showSettings = true;
      await tester.pumpWidget(buildHost(const ValueKey('settings_disp_2')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('快捷键与悬浮窗'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('恢复默认快捷键'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复默认快捷键'));
      await tester.pumpAndSettle();
      expect(find.text('恢复默认快捷键？'), findsOneWidget);

      rebuildHost(() => showSettings = false);
      await tester.pump();
      await tester.tap(find.text('确定'));
      for (var i = 0; i < 40 && !settings.resetHotkeysEntered; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(settings.resetHotkeysEntered, isTrue);
      resetGate.complete();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(tester.takeException(), isNull);

      // 3) 再次挂载确认框点确定后才退页，resetHotkeys 完成时同样安全无异常
      final resetGate2 = Completer<void>();
      settings.resetHotkeysGate = resetGate2;
      settings.resetHotkeysEntered = false;
      showSettings = true;
      await tester.pumpWidget(buildHost(const ValueKey('settings_disp_3')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('快捷键与悬浮窗'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('恢复默认快捷键'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复默认快捷键'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确定'));
      for (var i = 0; i < 40 && !settings.resetHotkeysEntered; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(settings.resetHotkeysEntered, isTrue);

      rebuildHost(() => showSettings = false);
      await tester.pumpAndSettle();
      resetGate2.complete();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'SettingsDataActions._switchDataDirectory 跨 await getEffectiveDataPath 期间卸载不抛 ref.read StateError',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory rootDir;
      late Directory dirA;
      late Directory dirB;
      late Isar isar;
      await tester.runAsync(() async {
        rootDir = await Directory.systemTemp.createTemp('gh_set_switch_disp_');
        dirA = Directory(p.join(rootDir.path, 'dirA'))..createSync();
        dirB = Directory(p.join(rootDir.path, 'dirB'))..createSync();
        isar = await _openTestIsar(dirA, 'default');
      });

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => rootDir.path);
      final picker = _FakeSettingsDirPicker()..nextDir = dirA.path;
      FilePicker.platform = picker;
      addTearDown(() async {
        FilePicker.platform = FilePickerWindows();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) {
            await rootDir.delete(recursive: true);
          }
        });
      });

      final dataPathGate = Completer<void>();
      final settings = _SwitchAwaitControlledSettingsService(
        dataPathGate: dataPathGate,
        effectivePath: dirB.path,
      );
      await tester.runAsync(() async {
        await settings.init();
        await settings.setCustomDataPath(dirB.path);
      });
      settings.gateEnabled = true;

      var showSettings = true;
      late StateSetter rebuildHost;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: StatefulBuilder(
              builder: (_, setState) {
                rebuildHost = setState;
                return showSettings
                    ? SettingsScreen(
                        settingsService: settings,
                        isActiveTab: true,
                      )
                    : const Scaffold(body: Center(child: Text('已退出设置页')));
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('数据管理'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('更改目录'));

      for (var i = 0; i < 40 && !settings.getEffectiveDataPathEntered; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(settings.getEffectiveDataPathEntered, isTrue);

      // 跨 getEffectiveDataPath 挂起窗口期卸载 SettingsScreen，使 ref 失效后再放行
      rebuildHost(() => showSettings = false);
      await tester.pumpAndSettle();
      expect(find.text('已退出设置页'), findsOneWidget);

      dataPathGate.complete();
      for (var i = 0; i < 30 && !settings.customPathClearedOrUpdated; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(settings.customPathClearedOrUpdated, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  group('第十三轮 SettingsDataActions 进度框路由精确关闭回归', () {
    testWidgets('阻塞进度框执行期间根导航栈顶压入新弹窗，成功完成与抛异常均仅关闭进度框并保留顶层弹窗', (tester) async {
      final dbDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('gh_settings_prog_dialog_'),
      );
      late Isar realIsar;
      await tester.runAsync(() async {
        realIsar = await _openTestIsar(
          dbDir!,
          'settings_prog_${DateTime.now().microsecondsSinceEpoch}',
        );
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.put(
            GameMap(
              name: 'Mirage',
              backgroundPath: 'assets/maps/mirage.png',
              iconPath: 'assets/icons/mirage_icon.svg',
            ),
          );
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: true);
          }
          if (await dbDir!.exists()) {
            await dbDir.delete(recursive: true);
          }
        });
      });

      var txnGate = Completer<void>();
      var txnEntered = Completer<void>();
      var throwOnTxn = false;
      final proxyIsar = _SettingsGateWriteTxnIsar(
        realIsar,
        onWriteTxn: () async {
          if (!txnEntered.isCompleted) txnEntered.complete();
          await txnGate.future;
          if (throwOnTxn) {
            throw StateError('simulated settings import error');
          }
        },
      );

      var actionClicks = 0;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(proxyIsar)],
          child: MaterialApp(
            home: Consumer(
              builder: (ctx, ref, _) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      actionClicks++;
                      unawaited(
                        SettingsDataActions
                            .initializeBuiltinAreaMetadataForAllMaps(
                          context: ctx,
                          ref: ref,
                        ),
                      );
                    },
                    child: const Text('触发默认区域导入'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      Future<void> runCase({required bool failTxn}) async {
        txnGate = Completer<void>();
        txnEntered = Completer<void>();
        throwOnTxn = failTxn;

        await tester.tap(find.text('触发默认区域导入'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('开始导入'));
        await tester.pump();
        for (var i = 0; i < 60 && !txnEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(txnEntered.isCompleted, isTrue);
        expect(find.text('正在导入默认区域标签与区域数据...'), findsOneWidget);

        // 任务挂起期间向根导航压入上层更新提示弹窗，覆盖在进度框之上
        final hostContext = tester.element(find.text('触发默认区域导入'));
        unawaited(
          showDialog<void>(
            context: hostContext,
            useRootNavigator: true,
            builder: (dialogCtx) => AlertDialog(
              title: const Text('发现新版本提示'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogCtx),
                  child: const Text('稍后处理'),
                ),
              ],
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('发现新版本提示'), findsOneWidget);

        txnGate.complete();
        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.text('正在导入默认区域标签与区域数据...').evaluate().isEmpty) {
            break;
          }
        }

        expect(find.text('正在导入默认区域标签与区域数据...'), findsNothing);
        expect(find.text('发现新版本提示'), findsOneWidget);

        await tester.tap(find.text('稍后处理'));
        await tester.pumpAndSettle();
        expect(find.text('发现新版本提示'), findsNothing);
      }

      await runCase(failTxn: false);
      expect(find.textContaining('已处理1张地图'), findsOneWidget);

      ScaffoldMessenger.of(tester.element(find.text('触发默认区域导入')))
          .clearSnackBars();
      await tester.pump();
      await tester.runAsync(() async {
        await realIsar.writeTxn(() async {
          await realIsar.tags.clear();
          await realIsar.mapAreas.clear();
        });
      });

      await runCase(failTxn: true);
      expect(find.textContaining('重导入失败:'), findsOneWidget);

      // 验证界面未锁死，底层按钮可正常响应点击
      final clicksBefore = actionClicks;
      await tester.tap(find.text('触发默认区域导入'));
      await tester.pumpAndSettle();
      expect(actionClicks, clicksBefore + 1);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}

class _SettingsGateWriteTxnIsar implements Isar {
  final Isar _real;
  final Future<void> Function() onWriteTxn;

  _SettingsGateWriteTxnIsar(this._real, {required this.onWriteTxn});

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

class _AsyncControlledSettingsService extends SettingsService {
  final Completer<void> customDataPathGate;
  Completer<void> resetHotkeysGate;
  bool enableGates = false;
  bool setCustomDataPathEntered = false;
  bool resetHotkeysEntered = false;

  _AsyncControlledSettingsService({
    required this.customDataPathGate,
    required this.resetHotkeysGate,
  });

  @override
  Future<void> setCustomDataPath(String? path) async {
    if (enableGates) {
      setCustomDataPathEntered = true;
      if (!customDataPathGate.isCompleted) {
        await customDataPathGate.future;
      }
    }
    await super.setCustomDataPath(path);
  }

  @override
  Future<void> resetHotkeys() async {
    if (enableGates) {
      resetHotkeysEntered = true;
      if (!resetHotkeysGate.isCompleted) {
        await resetHotkeysGate.future;
      }
    }
    await super.resetHotkeys();
  }
}

class _DelayedDataPathSettingsService extends SettingsService {
  final Completer<void> reloadGate;
  final Completer<void> dataPathGate;
  final String effectivePath;
  bool reloadCompleted = false;

  _DelayedDataPathSettingsService({
    required this.reloadGate,
    required this.dataPathGate,
    required this.effectivePath,
  });

  @override
  Future<void> reload() async {
    await reloadGate.future;
    await super.reload();
    reloadCompleted = true;
  }

  @override
  Future<String> getEffectiveDataPath() async {
    await dataPathGate.future;
    return effectivePath;
  }
}

class _FakeSettingsDirPicker extends FilePicker {
  String? nextDir;

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    bool lockParentWindow = false,
    String? initialDirectory,
  }) async {
    return nextDir;
  }
}

class _SwitchAwaitControlledSettingsService extends SettingsService {
  final Completer<void> dataPathGate;
  final String effectivePath;
  bool gateEnabled = false;
  bool getEffectiveDataPathEntered = false;
  bool customPathClearedOrUpdated = false;

  _SwitchAwaitControlledSettingsService({
    required this.dataPathGate,
    required this.effectivePath,
  });

  @override
  Future<String> getEffectiveDataPath() async {
    if (gateEnabled) {
      getEffectiveDataPathEntered = true;
      if (!dataPathGate.isCompleted) {
        await dataPathGate.future;
      }
      return effectivePath;
    }
    return super.getEffectiveDataPath();
  }

  @override
  Future<void> setCustomDataPath(String? path) async {
    await super.setCustomDataPath(path);
    customPathClearedOrUpdated = true;
  }
}
