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
import 'package:grenade_helper/main.dart' as app_main;
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/overlay_snapshot.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/app_shell.dart';
import 'package:grenade_helper/screens/settings/hotkey_editor_dialog.dart';
import 'package:grenade_helper/screens/settings/settings_data_dialogs.dart';
import 'package:grenade_helper/screens/settings/settings_sections.dart';
import 'package:grenade_helper/screens/settings_screen.dart';
import 'package:grenade_helper/services/area/area_geometry.dart';
import 'package:grenade_helper/services/area_service.dart';
import 'package:grenade_helper/services/data/media_cleanup_delegate.dart';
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
import 'package:grenade_helper/services/tag/tag_preset_resolver.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:grenade_helper/services/tag_uuid_service.dart';
import 'package:grenade_helper/services/window_service.dart';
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
      final latestCache = afterDelete.last;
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
      await desktopService.setOverlayNavSpeed(3);
      final skippedPendingSaved = await DesktopSettingsStorage.loadSettingsFile(
        File(p.join(pendingDir.path, 'settings.json')),
      );
      expect(skippedPendingSaved['overlay_nav_speed'], isNull);

      await desktopService.setCustomDataPath(
        pendingDir.path,
        syncPendingSettings: true,
      );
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
          if (isar.isOpen) {
            await isar.close(deleteFromDisk: true);
          }
          for (var attempt = 0; attempt < 5; attempt++) {
            if (!await rootDir.exists()) break;
            try {
              await rootDir.delete(recursive: true);
              break;
            } on FileSystemException {
              if (attempt == 4) rethrow;
              await Future<void>.delayed(const Duration(milliseconds: 40));
            }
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
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      settings.getEffectiveDataPathEntered = false;
      settings.customPathClearedOrUpdated = false;
      settings.gateEnabled = true;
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
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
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

  group('UI-04 系统标签与内置区域并发初始化互斥回归', () {
    test(
        '并发调用 initializeSystemTags、ensureForMap 与 importMissingAreasForMap 不产生重复数据',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_ui04_concurrent_');
      final isar = await _openTestIsar(tempDir, 'ui04_concurrent');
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

      await Future.wait<void>([
        TagService(isar).initializeSystemTags(map.id, map.name),
        TagService(isar).initializeSystemTags(map.id, map.name),
        SystemTagEnsurer(isar).ensureForMap(map, mapNameFallback: map.name),
        SystemTagEnsurer(isar).ensureForAllMaps(),
        BuiltinAreaImporter(isar).importMissingAreasForMap(map),
        BuiltinAreaImporter(isar).initializeForAllMaps(),
      ]);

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

      final tags = await isar.tags.filter().mapIdEqualTo(map.id).findAll();
      final tagKeys = tags
          .map((t) => '${t.dimension}:${t.name.trim().toLowerCase()}')
          .toSet();
      final tagUuids = tags.map((t) => t.tagUuid.trim().toLowerCase()).toSet();
      expect(tags, hasLength(expectedAreaCount + expectedCommonCount));
      expect(tagKeys, hasLength(tags.length));
      expect(tagUuids, hasLength(tags.length));

      final areas = await isar.mapAreas.filter().mapIdEqualTo(map.id).findAll();
      final areaKeys = areas.map((a) => '${a.tagId}:${a.layerId}').toSet();
      expect(areas.length, greaterThan(0));
      expect(areaKeys, hasLength(areas.length));
    });

    test('同一 mapId 前序初始化异常时串行队列不卡死，后续调用正常落库', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_ui04_error_recover_');
      final isar = await _openTestIsar(tempDir, 'ui04_error_recover');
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

      var failFirstTxn = true;
      final flakyIsar = _SettingsGateWriteTxnIsar(
        isar,
        onWriteTxn: () async {
          if (failFirstTxn) {
            failFirstTxn = false;
            throw StateError('模拟首次事务失败');
          }
        },
      );

      final first =
          TagService(flakyIsar).initializeSystemTags(map.id, map.name);
      final second =
          TagService(flakyIsar).initializeSystemTags(map.id, map.name);

      await expectLater(first, throwsA(isA<StateError>()));
      await second;

      final tags = await isar.tags.filter().mapIdEqualTo(map.id).findAll();
      final areas = await isar.mapAreas.filter().mapIdEqualTo(map.id).findAll();
      expect(tags, isNotEmpty);
      expect(areas, isNotEmpty);
      expect(areas.map((a) => '${a.tagId}:${a.layerId}').toSet(),
          hasLength(areas.length));
    });
  });

  group('第四轮 R4-CORE-03/07 回归', () {
    testWidgets(
      'R4-CORE-03: 扫描孤儿媒体与迁移数据目录前均先刷新已注册待删地图回调',
      timeout: const Timeout(Duration(seconds: 20)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory rootDir;
        late Directory dirA;
        late Directory dirB;
        late Isar isarA;
        await tester.runAsync(() async {
          rootDir = await Directory.systemTemp.createTemp('gh_r4_flush_');
          dirA = Directory(p.join(rootDir.path, 'dirA'))..createSync();
          dirB = Directory(p.join(rootDir.path, 'dirB'))..createSync();
          isarA = await _openTestIsar(dirA, 'default');
          await isarA.writeTxn(() async {
            await isarA.gameMaps.put(
              GameMap(name: 'PendingDeleteMap', backgroundPath: ''),
            );
          });
        });

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => rootDir.path);
        final picker = _FakeSettingsDirPicker();
        FilePicker.platform = picker;

        var flushCalls = 0;
        Future<void> flusher() async {
          flushCalls++;
          await isarA.writeTxn(() async {
            await isarA.gameMaps
                .filter()
                .nameEqualTo('PendingDeleteMap')
                .deleteAll();
          });
        }

        MapManagementService.registerPendingDeleteFlusher(isarA, flusher);

        addTearDown(() async {
          MapManagementService.unregisterPendingDeleteFlusher(isarA, flusher);
          FilePicker.platform = FilePickerWindows();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isarA.isOpen) await isarA.close(deleteFromDisk: true);
            if (await rootDir.exists()) {
              try {
                await rootDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        });

        final settings = SettingsService();
        await tester.runAsync(() async {
          await settings.init();
          await settings.setCustomDataPath(dirA.path);
        });

        late BuildContext hostCtx;
        late WidgetRef hostRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isarA)],
            child: MaterialApp(
              home: Consumer(
                builder: (ctx, ref, _) {
                  hostCtx = ctx;
                  hostRef = ref;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          ),
        );
        await tester.pump();

        // 1) scanAndCleanupOrphanMediaFiles 扫描前先刷新待删队列
        unawaited(
          SettingsDataActions.scanAndCleanupOrphanMediaFiles(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.text('未发现可清理的孤儿媒体文件').evaluate().isNotEmpty) break;
        }
        expect(flushCalls, 1);
        final mapsAfterScan =
            await tester.runAsync(() => isarA.gameMaps.where().findAll());
        expect(mapsAfterScan, isEmpty);

        // 2) _switchDataDirectory (立即迁移) 及 DesktopSettingsStorage.moveData 先刷新待删队列
        await tester.runAsync(() async {
          await isarA.writeTxn(() async {
            await isarA.gameMaps.put(
              GameMap(name: 'PendingDeleteMap', backgroundPath: ''),
            );
          });
        });
        picker.nextDir = dirB.path;
        unawaited(
          SettingsDataActions.changeDataDirectory(
            context: hostCtx,
            settingsService: settings,
            currentDataPath: dirA.path,
            onPathUpdated: (_) {},
            ref: hostRef,
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('立即迁移').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        await tester.tap(find.text('立即迁移'));
        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.text('需要重启').evaluate().isNotEmpty) break;
        }
        expect(find.text('需要重启'), findsOneWidget);
        expect(flushCalls, greaterThanOrEqualTo(2));
        await tester.tap(find.text('我知道了'));
        await tester.pumpAndSettle();

        await tester.runAsync(() async {
          if (isarA.isOpen) await isarA.close();
        });
        final migratedDb = await tester.runAsync(
          () => _openTestIsar(dirB, 'default'),
        );
        final migratedMaps =
            await tester.runAsync(() => migratedDb!.gameMaps.where().findAll());
        expect(migratedMaps, isEmpty);
        await tester.runAsync(() => migratedDb!.close());
      },
    );

    testWidgets(
      'R4-CORE-07: 重导默认区域、清空地图道具与删除自定义地图均挂载且在 finally 卸载关库守卫',
      timeout: const Timeout(Duration(seconds: 20)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar realIsar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r4_hook_guard_');
          realIsar = await _openTestIsar(tempDir, 'r4_hook_guard');
          await realIsar.writeTxn(() async {
            final builtinMap = GameMap(
              name: 'Mirage',
              backgroundPath: 'assets/maps/mirage.png',
            );
            final customMap = GameMap(
              name: 'CustomArena',
              backgroundPath: '',
            );
            final layer =
                MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
            await realIsar.gameMaps.putAll([builtinMap, customMap]);
            await realIsar.mapLayers.put(layer);
            builtinMap.layers.add(layer);
            await builtinMap.layers.save();
            final grenade = Grenade(
              title: '测试烟',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.2,
              yRatio: 0.2,
            );
            await realIsar.grenades.put(grenade);
            grenade.layer.value = layer;
            await grenade.layer.save();
          });
        });

        final settings = SettingsService();
        final spyWindowService = _SpyWindowService(settings);
        app_main.globalWindowService = spyWindowService;

        var txnGate = Completer<void>();
        var txnEntered = Completer<void>();
        var throwOnTxn = false;
        final proxyIsar = _SettingsGateWriteTxnIsar(
          realIsar,
          onWriteTxn: () async {
            if (!txnEntered.isCompleted) txnEntered.complete();
            await txnGate.future;
            if (throwOnTxn) {
              throw StateError('simulated hook txn error');
            }
          },
        );

        addTearDown(() async {
          if (!txnGate.isCompleted) txnGate.complete();
          app_main.globalWindowService = null;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            await spyWindowService.dispose();
            if (realIsar.isOpen) await realIsar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        });

        late BuildContext hostCtx;
        late WidgetRef hostRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              home: Consumer(
                builder: (ctx, ref, _) {
                  hostCtx = ctx;
                  hostRef = ref;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          ),
        );
        await tester.pump();

        // 1) initializeBuiltinAreaMetadataForAllMaps（含异常分支）挂钩并在 finally 移除
        txnGate = Completer<void>();
        txnEntered = Completer<void>();
        throwOnTxn = true;
        unawaited(
          SettingsDataActions.initializeBuiltinAreaMetadataForAllMaps(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('开始导入'));
        await tester.pump();
        for (var i = 0; i < 60 && !txnEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(txnEntered.isCompleted, isTrue);
        expect(spyWindowService.activeHookCount, 1);
        txnGate.complete();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.textContaining('重导入失败').evaluate().isNotEmpty) break;
        }
        expect(spyWindowService.activeHookCount, 0);
        expect(spyWindowService.addCount, 1);
        expect(spyWindowService.removeCount, 1);

        // 2) _performDeleteMapGrenades 挂钩并在 finally 移除
        txnGate = Completer<void>();
        txnEntered = Completer<void>();
        throwOnTxn = false;
        unawaited(
          SettingsDataActions.showDeleteMapGrenadesDialog(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('选择地图').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.textContaining('Mirage').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认删除'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确定删除'));
        await tester.pump();
        for (var i = 0; i < 60 && !txnEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(txnEntered.isCompleted, isTrue);
        expect(spyWindowService.activeHookCount, 1);
        txnGate.complete();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.textContaining('已删除「Mirage」').evaluate().isNotEmpty) break;
        }
        expect(spyWindowService.activeHookCount, 0);
        expect(spyWindowService.addCount, 2);
        expect(spyWindowService.removeCount, 2);

        // 3) _performDeleteCustomMaps 挂钩并在 finally 移除
        txnGate = Completer<void>();
        txnEntered = Completer<void>();
        throwOnTxn = false;
        unawaited(
          SettingsDataActions.showDeleteCustomMapsDialog(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('CustomArena').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        await tester.tap(find.text('CustomArena'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除选中'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确定删除'));
        await tester.pump();
        for (var i = 0; i < 60 && !txnEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(txnEntered.isCompleted, isTrue);
        expect(spyWindowService.activeHookCount, 1);
        txnGate.complete();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.textContaining('已删除 1 张自定义地图').evaluate().isNotEmpty) break;
        }
        expect(spyWindowService.activeHookCount, 0);
        expect(spyWindowService.addCount, 3);
        expect(spyWindowService.removeCount, 3);
      },
    );

    testWidgets(
      '第八轮 OVL-01 & PAGE-02: 不迁移切目录不覆写待生效 settings.json；清理孤儿媒体挂钩关库守卫',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        SettingsService.debugIsDesktopOverride = true;
        final prevPicker = FilePicker.platform;
        final picker = _FakeSettingsDirPicker();
        FilePicker.platform = picker;

        late Directory rootDir;
        late Directory defaultDir;
        late Directory dirA;
        late Directory dirB;
        late Isar realIsar;
        await tester.runAsync(() async {
          rootDir = await Directory.systemTemp.createTemp('gh_r8_settings_');
          defaultDir = Directory(p.join(rootDir.path, 'default'))..createSync();
          dirA = Directory(p.join(rootDir.path, 'dirA'))..createSync();
          dirB = Directory(p.join(rootDir.path, 'dirB'))..createSync();
          File(p.join(dirB.path, 'settings.json'))
              .writeAsStringSync('{"overlay_nav_speed":1}');
          realIsar = await _openTestIsar(dirA, 'default');
          await realIsar.writeTxn(() async {
            await realIsar.grenadeSteps.put(
              GrenadeStep(title: '孤儿步骤', description: '', stepIndex: 0),
            );
          });
        });

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => defaultDir.path);

        final settings = SettingsService();
        await tester.runAsync(() async {
          await settings.init();
          await settings.setCustomDataPath(dirA.path);
        });

        final spyWindowService = _SpyWindowService(settings);
        app_main.globalWindowService = spyWindowService;
        var txnGate = Completer<void>();
        var txnEntered = Completer<void>();
        final proxyIsar = _SettingsGateWriteTxnIsar(
          realIsar,
          onWriteTxn: () async {
            if (!txnEntered.isCompleted) txnEntered.complete();
            await txnGate.future;
          },
        );

        addTearDown(() async {
          if (!txnGate.isCompleted) txnGate.complete();
          SettingsService.debugIsDesktopOverride = null;
          FilePicker.platform = prevPicker;
          app_main.globalWindowService = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            await spyWindowService.dispose();
            if (realIsar.isOpen) await realIsar.close(deleteFromDisk: true);
            if (await rootDir.exists()) {
              try {
                await rootDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        });

        late BuildContext hostCtx;
        late WidgetRef hostRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              home: Consumer(
                builder: (ctx, ref, _) {
                  hostCtx = ctx;
                  hostRef = ref;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          ),
        );
        await tester.pump();

        // 1) 选择“不迁移直接切换”到 dirB，随后修改设置不得覆写 dirB 的 settings.json
        picker.nextDir = dirB.path;
        var switchDone = false;
        unawaited(
          SettingsDataActions.changeDataDirectory(
            context: hostCtx,
            settingsService: settings,
            currentDataPath: dirA.path,
            onPathUpdated: (_) {},
            ref: hostRef,
          ).whenComplete(() => switchDone = true),
        );
        for (var i = 0; i < 200; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('不迁移直接切换').evaluate().isNotEmpty) break;
        }
        expect(find.text('不迁移直接切换'), findsOneWidget);
        await tester.pumpAndSettle();
        await tester.tap(find.text('不迁移直接切换'));
        for (var i = 0;
            i < 200 &&
                (!switchDone || find.text('我知道了').evaluate().isEmpty);
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        await tester.pump();
        expect(find.text('我知道了'), findsOneWidget);
        await tester.tap(find.text('我知道了'));
        await tester.pumpAndSettle();

        await tester.runAsync(() => settings.setOverlayNavSpeed(5));
        final dirBSettings = await tester.runAsync(
          () => DesktopSettingsStorage.loadSettingsFile(
            File(p.join(dirB.path, 'settings.json')),
          ),
        );
        expect(dirBSettings?['overlay_nav_speed'], 1);

        // 2) scanAndCleanupOrphanMediaFiles 清理阶段挂钩关库守卫并在 finally 移除
        unawaited(
          SettingsDataActions.scanAndCleanupOrphanMediaFiles(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('立即清理').evaluate().isNotEmpty) break;
        }
        expect(find.text('立即清理'), findsOneWidget);
        await tester.tap(find.text('立即清理'));
        await tester.pump();
        for (var i = 0; i < 60 && !txnEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(txnEntered.isCompleted, isTrue);
        expect(spyWindowService.activeHookCount, 1);
        txnGate.complete();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.textContaining('清除 1 条残留记录').evaluate().isNotEmpty) break;
        }
        expect(spyWindowService.activeHookCount, 0);
        expect(spyWindowService.addCount, 1);
        expect(spyWindowService.removeCount, 1);
      },
    );

    testWidgets(
      '第十一轮 R11-S7-01: migrate 分支在 setCustomDataPath 完成后才解除关库守卫',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        SettingsService.debugIsDesktopOverride = true;
        final prevPicker = FilePicker.platform;
        final picker = _FakeSettingsDirPicker();
        FilePicker.platform = picker;

        late Directory rootDir;
        late Directory defaultDir;
        late Directory dirA;
        late Directory dirB;
        late Isar realIsar;
        await tester.runAsync(() async {
          rootDir = await Directory.systemTemp.createTemp('gh_r11_migrate_');
          defaultDir = Directory(p.join(rootDir.path, 'default'))..createSync();
          dirA = Directory(p.join(rootDir.path, 'dirA'))..createSync();
          dirB = Directory(p.join(rootDir.path, 'dirB'))..createSync();
          realIsar = await _openTestIsar(dirA, 'default');
        });

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => defaultDir.path);

        final pathGate = Completer<void>();
        final resetGate = Completer<void>();
        final settings = _AsyncControlledSettingsService(
          customDataPathGate: pathGate,
          resetHotkeysGate: resetGate,
        );
        await tester.runAsync(() async {
          await settings.init();
          await settings.setCustomDataPath(dirA.path);
        });

        final spyWindowService = _SpyWindowService(settings);
        app_main.globalWindowService = spyWindowService;

        addTearDown(() async {
          if (!pathGate.isCompleted) pathGate.complete();
          if (!resetGate.isCompleted) resetGate.complete();
          SettingsService.debugIsDesktopOverride = null;
          FilePicker.platform = prevPicker;
          app_main.globalWindowService = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            await spyWindowService.dispose();
            if (realIsar.isOpen) await realIsar.close(deleteFromDisk: true);
            if (await rootDir.exists()) {
              try {
                await rootDir.delete(recursive: true);
              } catch (_) {}
            }
          });
        });

        late BuildContext hostCtx;
        late WidgetRef hostRef;
        String? updatedPath;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              home: Consumer(
                builder: (ctx, ref, _) {
                  hostCtx = ctx;
                  hostRef = ref;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          ),
        );
        await tester.pump();

        settings.enableGates = true;
        picker.nextDir = dirB.path;
        unawaited(
          SettingsDataActions.changeDataDirectory(
            context: hostCtx,
            settingsService: settings,
            currentDataPath: dirA.path,
            onPathUpdated: (path) => updatedPath = path,
            ref: hostRef,
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('立即迁移').evaluate().isNotEmpty) break;
        }
        expect(find.text('立即迁移'), findsOneWidget);
        await tester.tap(find.text('立即迁移'));
        await tester.pump();

        for (var i = 0; i < 80 && !settings.setCustomDataPathEntered; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(settings.setCustomDataPathEntered, isTrue);
        expect(spyWindowService.activeHookCount, 1);
        expect(spyWindowService.addCount, 1);
        expect(spyWindowService.removeCount, 0);
        expect(updatedPath, isNull);
        expect(find.text('需要重启'), findsNothing);

        pathGate.complete();
        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.text('需要重启').evaluate().isNotEmpty) break;
        }
        expect(find.text('需要重启'), findsOneWidget);
        expect(spyWindowService.activeHookCount, 0);
        expect(spyWindowService.addCount, 1);
        expect(spyWindowService.removeCount, 1);
        expect(updatedPath, dirB.path);
        expect(settings.getCustomDataPath(), dirB.path);

        await tester.tap(find.text('我知道了'));
        await tester.pumpAndSettle();
      },
    );
  });

  group('第十三轮 R13-S7-01 & R13-S7-02 弹窗窄屏与矮视口回归', () {
    testWidgets(
      'R13-S7-01: showDeleteMapGrenadesDialog 在 360px 窄屏与超长地图名下不溢出',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        const longMapName =
            'VeryLongMapName_R13_S7_01_0123456789_ABCDEFGHIJKLMN_OPQRSTUVWXYZ';
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r13_del_grenades_');
          isar = await _openTestIsar(tempDir, 'r13_del_grenades');
          final map = GameMap(name: longMapName, backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final grenade = Grenade(
            title: '长图名测试道具',
            type: GrenadeType.smoke,
            xRatio: 0.5,
            yRatio: 0.5,
          );
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            await isar.grenades.put(grenade);
            layer.grenades.add(grenade);
            await layer.grenades.save();
            map.layers.add(layer);
            await map.layers.save();
          });
        });

        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late BuildContext hostCtx;
        late WidgetRef hostRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: Consumer(
                builder: (ctx, ref, _) {
                  hostCtx = ctx;
                  hostRef = ref;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          ),
        );
        await tester.pump();

        unawaited(
          SettingsDataActions.showDeleteMapGrenadesDialog(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('选择地图').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final dropdown = tester.widget<DropdownButton<GameMap>>(
          find.byType(DropdownButton<GameMap>),
        );
        expect(dropdown.isExpanded, isTrue);

        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.tap(find.textContaining('VeryLongMapName_R13_S7_01').last);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
      },
    );

    testWidgets(
      'R13-S7-02: showDeleteCustomMapsDialog 在 360px 窄屏矮视口下可滚动不溢出且常规桌面高度保持 280',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r13_del_custom_');
          isar = await _openTestIsar(tempDir, 'r13_del_custom');
          await isar.writeTxn(() async {
            for (var i = 0; i < 8; i++) {
              final map = GameMap(
                name: 'VeryLongCustomMapName_R13_S7_02_0123456789_$i',
                backgroundPath: '',
              );
              await isar.gameMaps.put(map);
            }
          });
        });

        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.physicalSize = const Size(360, 320);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late BuildContext hostCtx;
        late WidgetRef hostRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: Consumer(
                builder: (ctx, ref, _) {
                  hostCtx = ctx;
                  hostRef = ref;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          ),
        );
        await tester.pump();

        unawaited(
          SettingsDataActions.showDeleteCustomMapsDialog(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('勾选要删除的自定义地图：').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
        expect(dialog.scrollable, isTrue);
        expect(
          tester.getSize(find.byType(ListView)).height,
          closeTo(320.0 * 0.42, 0.01),
        );

        await tester.tap(find
            .textContaining('VeryLongCustomMapName_R13_S7_02_0123456789_0'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('已选择 1 张地图'), findsOneWidget);

        await tester.ensureVisible(find.text('取消'));
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);

        // 验证常规桌面视口下列表高度仍保持 280.0
        tester.view.physicalSize = const Size(1280, 800);
        await tester.pump();
        unawaited(
          SettingsDataActions.showDeleteCustomMapsDialog(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('勾选要删除的自定义地图：').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(
          tester.getSize(find.byType(ListView)).height,
          closeTo(280.0, 0.01),
        );
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
      },
    );
  });

  group('第十四轮 R14-S7-01 清空地图道具弹窗矮视口滚动回归', () {
    testWidgets(
      'R14-S7-01: showDeleteMapGrenadesDialog 在 360x320 与 640x360 矮视口下可滚动不溢出',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r14_del_grenades_');
          isar = await _openTestIsar(tempDir, 'r14_del_grenades');
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final grenade = Grenade(
            title: '矮视口测试道具',
            type: GrenadeType.smoke,
            xRatio: 0.5,
            yRatio: 0.5,
          );
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            await isar.grenades.put(grenade);
            layer.grenades.add(grenade);
            await layer.grenades.save();
            map.layers.add(layer);
            await map.layers.save();
          });
        });

        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late BuildContext hostCtx;
        late WidgetRef hostRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: Consumer(
                builder: (ctx, ref, _) {
                  hostCtx = ctx;
                  hostRef = ref;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          ),
        );
        await tester.pump();

        for (final size in const [Size(360, 320), Size(640, 360)]) {
          tester.view.physicalSize = size;
          await tester.pump();

          unawaited(
            SettingsDataActions.showDeleteMapGrenadesDialog(
              context: hostCtx,
              ref: hostRef,
            ),
          );
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.text('清空地图道具').evaluate().isNotEmpty) break;
          }
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull);
          final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
          expect(dialog.scrollable, isTrue);

          await tester.ensureVisible(
            find.text('此操作不可撤销！所有道具及其媒体文件将被永久删除。'),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          await tester.ensureVisible(find.text('取消'));
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsNothing);
        }
      },
    );
  });

  group('第十八轮 R18-S7-01 设置与数据弹窗同帧防连点回归', () {
    testWidgets(
      'R18-S7-01: scanAndCleanupOrphanMediaFiles、showDeleteMapGrenadesDialog 与 showDeleteCustomMapsDialog 同帧连点不穿透 AppShell 或二次确认框',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r18_settings_dlg_');
          isar = await _openTestIsar(tempDir, 'r18_settings_dlg');
          final mirage = GameMap(name: 'Mirage', backgroundPath: '');
          final mirageLayer =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final grenade = Grenade(
            title: 'R18测试道具',
            type: GrenadeType.smoke,
            xRatio: 0.4,
            yRatio: 0.4,
          );
          final customMap = GameMap(name: 'CustomCache', backgroundPath: '');
          final customLayer =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(mirage);
            await isar.mapLayers.put(mirageLayer);
            await isar.grenades.put(grenade);
            mirageLayer.grenades.add(grenade);
            await mirageLayer.grenades.save();
            mirage.layers.add(mirageLayer);
            await mirage.layers.save();
            await isar.gameMaps.put(customMap);
            await isar.mapLayers.put(customLayer);
            customMap.layers.add(customLayer);
            await customMap.layers.save();
            await isar.grenadeSteps.put(
              GrenadeStep(title: '孤儿步骤', description: '', stepIndex: 0),
            );
          });
        });

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);
        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        addTearDown(() async {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        Future<void> pumpDialogTransition() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
        }

        Future<void> waitDialog(Finder finder) async {
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 25));
            if (finder.evaluate().isNotEmpty) break;
          }
          await pumpDialogTransition();
        }

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: AppShell(settingsService: settings),
            ),
          ),
        );
        await pumpDialogTransition();

        await tester.tap(find.text('设置'));
        await pumpDialogTransition();
        await tester.tap(find.text('数据管理'));
        await pumpDialogTransition();

        // 1) scanAndCleanupOrphanMediaFiles 同帧连点取消不弹出 AppShell
        await tester.ensureVisible(find.text('清理孤儿媒体文件'));
        await pumpDialogTransition();
        await tester.tap(find.text('清理孤儿媒体文件'));
        await waitDialog(find.text('发现孤儿媒体文件'));
        expect(find.text('发现孤儿媒体文件'), findsOneWidget);

        final orphanCancelBtn = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('取消'),
            matching: find.byType(TextButton),
          ),
        );
        orphanCancelBtn.onPressed!();
        orphanCancelBtn.onPressed!();
        await pumpDialogTransition();
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byType(AppShell), findsOneWidget);

        // 2) showDeleteMapGrenadesDialog 同帧连点“确认删除”不关掉新弹出的“二次确认”框
        await tester.ensureVisible(find.text('清空地图道具'));
        await pumpDialogTransition();
        await tester.tap(find.text('清空地图道具'));
        await waitDialog(find.byType(AlertDialog));
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await pumpDialogTransition();
        await tester.tap(find.textContaining('Mirage').last);
        await pumpDialogTransition();

        final delGrenadesBtn = tester.widget<ElevatedButton>(
          find.ancestor(
            of: find.text('确认删除'),
            matching: find.byType(ElevatedButton),
          ),
        );
        delGrenadesBtn.onPressed!();
        delGrenadesBtn.onPressed!();
        await pumpDialogTransition();
        expect(find.text('二次确认'), findsOneWidget);
        expect(find.byType(AppShell), findsOneWidget);

        final delGrenadesCancel2 = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('取消'),
            matching: find.byType(TextButton),
          ),
        );
        delGrenadesCancel2.onPressed!();
        delGrenadesCancel2.onPressed!();
        await pumpDialogTransition();
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byType(AppShell), findsOneWidget);

        // 3) showDeleteCustomMapsDialog 同帧连点“删除选中”不关掉新弹出的“二次确认”框
        await tester.ensureVisible(find.text('删除自定义地图'));
        await pumpDialogTransition();
        await tester.tap(find.text('删除自定义地图'));
        await waitDialog(find.byType(AlertDialog));
        await tester.tap(find.text('CustomCache'));
        await pumpDialogTransition();

        final delMapsBtn = tester.widget<ElevatedButton>(
          find.ancestor(
            of: find.text('删除选中'),
            matching: find.byType(ElevatedButton),
          ),
        );
        delMapsBtn.onPressed!();
        delMapsBtn.onPressed!();
        await pumpDialogTransition();
        expect(find.text('二次确认'), findsOneWidget);
        expect(find.byType(AppShell), findsOneWidget);

        final delMapsCancel2 = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('取消'),
            matching: find.byType(TextButton),
          ),
        );
        delMapsCancel2.onPressed!();
        delMapsCancel2.onPressed!();
        await pumpDialogTransition();
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byType(AppShell), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R18-S7-01: _resetHotkeysToDefault 与 HotkeyEditorDialog 同帧连点取消/保存不重入且不穿透 AppShell',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final prevDesktop = SettingsService.debugIsDesktopOverride;
        SettingsService.debugIsDesktopOverride = true;
        addTearDown(() => SettingsService.debugIsDesktopOverride = prevDesktop);

        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r18_hotkey_dlg_');
          isar = await _openTestIsar(tempDir, 'r18_hotkey_dlg');
        });

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);
        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        addTearDown(() async {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        Future<void> pumpDialogTransition() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
        }

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: AppShell(settingsService: settings),
            ),
          ),
        );
        await pumpDialogTransition();

        await tester.tap(find.text('设置'));
        await pumpDialogTransition();
        await tester.tap(find.text('快捷键与悬浮窗'));
        await pumpDialogTransition();

        // 1) _resetHotkeysToDefault 同帧连点取消不穿透 AppShell
        await tester.ensureVisible(find.text('恢复默认快捷键'));
        await pumpDialogTransition();
        await tester.tap(find.text('恢复默认快捷键'));
        await pumpDialogTransition();
        expect(find.text('恢复默认快捷键？'), findsOneWidget);

        final resetCancelBtn = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('取消'),
            matching: find.byType(TextButton),
          ),
        );
        resetCancelBtn.onPressed!();
        resetCancelBtn.onPressed!();
        await pumpDialogTransition();
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byType(AppShell), findsOneWidget);

        // 2) HotkeyEditorDialog 同帧连点取消不穿透 AppShell
        final hostContext = tester.element(find.byType(SettingsScreen));
        unawaited(
          showDialog<void>(
            context: hostContext,
            builder: (_) => HotkeyEditorDialog(
              action: HotkeyAction.toggleOverlay,
              label: '显示/隐藏悬浮窗',
              currentConfig: const HotkeyConfig(key: LogicalKeyboardKey.keyG),
              onSave: (_) async => null,
            ),
          ),
        );
        await pumpDialogTransition();
        expect(find.byType(HotkeyEditorDialog), findsOneWidget);

        final hotkeyCancelBtn = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('取消'),
            matching: find.byType(TextButton),
          ),
        );
        hotkeyCancelBtn.onPressed!();
        hotkeyCancelBtn.onPressed!();
        await pumpDialogTransition();
        expect(find.byType(HotkeyEditorDialog), findsNothing);
        expect(find.byType(AppShell), findsOneWidget);

        // 3) HotkeyEditorDialog 同帧连点保存仅触发单次 onSave 且闭合不穿透 AppShell
        var saveCallCount = 0;
        final saveCompleter = Completer<String?>();
        unawaited(
          showDialog<void>(
            context: hostContext,
            builder: (_) => HotkeyEditorDialog(
              action: HotkeyAction.toggleOverlay,
              label: '显示/隐藏悬浮窗',
              currentConfig: const HotkeyConfig(key: LogicalKeyboardKey.keyG),
              onSave: (_) {
                saveCallCount++;
                return saveCompleter.future;
              },
            ),
          ),
        );
        await pumpDialogTransition();

        final hotkeySaveBtn = tester.widget<ElevatedButton>(
          find.ancestor(
            of: find.text('保存'),
            matching: find.byType(ElevatedButton),
          ),
        );
        hotkeySaveBtn.onPressed!();
        hotkeySaveBtn.onPressed!();
        await tester.pump();
        expect(saveCallCount, 1);

        saveCompleter.complete(null);
        await pumpDialogTransition();
        expect(find.byType(HotkeyEditorDialog), findsNothing);
        expect(find.byType(AppShell), findsOneWidget);

        // 4) HotkeyEditorDialog 同帧先点取消再点保存不触发 onSave 且不穿透 AppShell
        var cancelFirstSaveCalls = 0;
        unawaited(
          showDialog<void>(
            context: hostContext,
            builder: (_) => HotkeyEditorDialog(
              action: HotkeyAction.toggleOverlay,
              label: '显示/隐藏悬浮窗',
              currentConfig: const HotkeyConfig(key: LogicalKeyboardKey.keyG),
              onSave: (_) async {
                cancelFirstSaveCalls++;
                return null;
              },
            ),
          ),
        );
        await pumpDialogTransition();

        final hotkeyCancel2 = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('取消'),
            matching: find.byType(TextButton),
          ),
        );
        final hotkeySave2 = tester.widget<ElevatedButton>(
          find.ancestor(
            of: find.text('保存'),
            matching: find.byType(ElevatedButton),
          ),
        );
        hotkeyCancel2.onPressed!();
        hotkeySave2.onPressed!();
        await pumpDialogTransition();
        expect(cancelFirstSaveCalls, 0);
        expect(find.byType(HotkeyEditorDialog), findsNothing);
        expect(find.byType(AppShell), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R24-S5 服务层关库安全守卫', () {
    test('TagService 关库后调用公开读写方法安全返回零值且不抛 IsarError', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r24_s5_tag_closed_');
      final isar = await _openTestIsar(
        tempDir,
        'r24_s5_tag_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final grenade = Grenade(
        title: 'A1烟',
        type: GrenadeType.smoke,
        xRatio: 0.5,
        yRatio: 0.5,
      );
      late Tag tag;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();
        grenade.layer.value = layer;
        await isar.grenades.put(grenade);
        await grenade.layer.save();
        tag = Tag(
          tagUuid: 'r24-s5-tag-1',
          name: '中路',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          mapId: map.id,
        );
        await isar.tags.put(tag);
      });

      final tagService = TagService(isar);
      await isar.close();

      await tagService.initializeSystemTags(map.id, map.name);
      final ensureSummary = await tagService.ensureSystemTagsForAllMaps();
      expect(ensureSummary.processedMaps, 0);
      final areaMetaSummary =
          await tagService.initializeBuiltinAreaMetadataForAllMaps();
      expect(areaMetaSummary.processedMaps, 0);
      expect(await tagService.getAllTags(map.id), isEmpty);
      expect(await tagService.getTagsByDimension(map.id), isEmpty);
      final created = await tagService.createTag(map.id, '关库新标', 0xFF2196F3);
      expect(created.id, Isar.autoIncrement);
      await tagService.updateTag(tag);
      final uuidSummary = await tagService.ensureTagUuids();
      expect(uuidSummary.migratedCount, 0);
      await tagService.deleteTag(tag.id);
      await tagService.addTagToGrenade(grenade.id, tag.id);
      await tagService.removeTagFromGrenade(grenade.id, tag.id);
      expect(await tagService.getGrenadeTagIds(grenade.id), isEmpty);
      expect(await tagService.getGrenadeTags(grenade.id), isEmpty);
      expect(await tagService.filterByTags([grenade], {tag.id}), isEmpty);
      expect(await tagService.getTacticalPackages([grenade]), isEmpty);
      await tagService.setGrenadeTags(grenade.id, {tag.id});
    });

    test('FavoriteFolderService 关库后调用公开读写方法安全返回且不抛 IsarError', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r24_s5_fav_closed_');
      final isar = await _openTestIsar(
        tempDir,
        'r24_s5_fav_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Inferno', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final grenade = Grenade(
        title: '香蕉道火',
        type: GrenadeType.molotov,
        xRatio: 0.4,
        yRatio: 0.4,
      );
      late FavoriteFolder folder;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();
        grenade.layer.value = layer;
        await isar.grenades.put(grenade);
        await grenade.layer.save();
        folder = FavoriteFolder(
          mapId: map.id,
          name: '战术收藏',
          nameKey: '战术收藏',
        );
        await isar.favoriteFolders.put(folder);
      });

      final favService = FavoriteFolderService(isar);
      await isar.close();

      expect(await favService.getFoldersByMap(map.id), isEmpty);
      expect(await favService.getFolderById(folder.id), isNull);
      final defFolder = await favService.getOrCreateDefaultFolder(map.id);
      expect(defFolder.id, Isar.autoIncrement);
      final createdFolder = await favService.createFolder(map.id, '新夹');
      expect(createdFolder.id, Isar.autoIncrement);
      await favService.renameFolder(folder.id, '改名夹');
      expect(await favService.getMapFavoriteGrenades(map.id), isEmpty);
      expect(await favService.loadMapFavorites(map.id), isEmpty);
      await favService.setFavorite(
        grenade.id,
        favorite: true,
        folderId: folder.id,
      );
      await favService.setFavorite(grenade.id, favorite: false);
      await favService.moveFavorite(grenade.id, folder.id);
      await favService.deleteFolder(
        folder.id,
        FavoriteFolderDeleteStrategy.unfavorite,
      );
    });

    test('AreaService 关库态及 writeTxn 前竞态关库均安全返回且不抛 IsarError', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r24_s5_area_closed_');
      final isar = await _openTestIsar(
        tempDir,
        'r24_s5_area_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Dust2', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final grenade = Grenade(
        title: 'A大烟',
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
        grenade.layer.value = layer;
        await isar.grenades.put(grenade);
        await grenade.layer.save();
      });

      final areaService = AreaService(isar);
      const strokes =
          '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.5,"y":0.1},{"x":0.3,"y":0.5}]}]';
      final area = await areaService.createArea(
        name: 'A大区域',
        colorValue: 0xFF4CAF50,
        strokes: strokes,
        mapId: map.id,
        layerId: layer.id,
      );

      // 1) writeTxn 触发前异步关库竞态验证
      final gatedIsar = _SettingsGateWriteTxnIsar(
        isar,
        onWriteTxn: () async {
          if (isar.isOpen) {
            await isar.close();
          }
        },
      );
      final syncSummary = await AreaService(gatedIsar).syncAreaTag(area);
      expect(syncSummary.processedGrenades, 0);

      // 2) 完全关库态直接调用全部公开方法
      await areaService.ensureAreaTagNameUnique(mapId: map.id, name: '任意名');
      expect(await areaService.getAreas(map.id), isEmpty);
      expect(
        await areaService.getAreasForPoint(map.id, 0.3, 0.3, layerId: layer.id),
        isEmpty,
      );
      final unpersistedArea = await areaService.createArea(
        name: '关库区域',
        colorValue: 0xFF4CAF50,
        strokes: strokes,
        mapId: map.id,
        layerId: layer.id,
      );
      expect(unpersistedArea.id, Isar.autoIncrement);
      await areaService.updateArea(
        area: area,
        name: '改名区域',
        colorValue: 0xFF4CAF50,
        strokes: strokes,
        layerId: layer.id,
      );
      await areaService.deleteArea(area);
      await areaService.autoTagGrenade(grenade, map.id, layerId: layer.id);
      final allSummary = await areaService.autoTagAllGrenades(map.id);
      expect(allSummary.processedGrenades, 0);
      final scopePreview = await areaService.evaluateAreaScope(area);
      expect(scopePreview.liveArea, isNull);
      expect(scopePreview.grenades, isEmpty);
      final closedSync = await areaService.syncAreaTag(area);
      expect(closedSync.processedGrenades, 0);
    });
  });

  group('R33-C7 设置持久化异常处理与旧版迁移回滚回归', () {
    test('C7-01: saveSettingsEntries 写盘失败显式抛错，损坏配置先备份 .corrupted.<ts> 再写入不静默毁损',
        () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r33_c7_01_storage_');
      addTearDown(() async {
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      // 1) 同名目录占坑触发写入失败，saveSettingsEntries 必须显式抛错而非返回 null
      final blockedSettingsPath = p.join(rootDir.path, 'blocked_settings.json');
      await Directory(blockedSettingsPath).create(recursive: true);
      await expectLater(
        () => DesktopSettingsStorage.saveSettingsEntries(
          File(blockedSettingsPath),
          {'overlay_opacity': 0.5},
        ),
        throwsA(isA<FileSystemException>()),
      );

      // 2) 损坏的 settings.json 在增量写入前备份为 .corrupted.<ts>，保留原配置碎片
      final corruptedDir = Directory(p.join(rootDir.path, 'corrupted_dir'));
      await corruptedDir.create(recursive: true);
      final settingsFile = File(p.join(corruptedDir.path, 'settings.json'));
      const rawCorrupted = '{"desktop_hotkeys": "broken_value", "old": ';
      await settingsFile.writeAsString(rawCorrupted, flush: true);

      final saved = await DesktopSettingsStorage.saveSettingsEntries(
        settingsFile,
        {'overlay_opacity': 0.72},
      );
      expect(saved['overlay_opacity'], closeTo(0.72, 1e-9));

      final entities = await corruptedDir.list().toList();
      final backups = entities
          .whereType<File>()
          .where(
              (f) => p.basename(f.path).startsWith('settings.json.corrupted.'))
          .toList();
      expect(backups, hasLength(1));
      expect(await backups.single.readAsString(), rawCorrupted);

      final updatedOnDisk =
          jsonDecode(await settingsFile.readAsString()) as Map<String, dynamic>;
      expect(updatedOnDisk['overlay_opacity'], closeTo(0.72, 1e-9));
    });

    testWidgets(
        'C7-01: SettingsService 写入失败回滚缓存且不通知监听/不同步待生效目录，SettingsScreen 热键弹窗不假关闭',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevDesktopOverride = SettingsService.debugIsDesktopOverride;
      SettingsService.debugIsDesktopOverride = true;

      late Directory rootDir;
      late Directory defaultDir;
      late Directory pendingDir;
      late Directory dbDir;
      late Isar isar;
      await tester.runAsync(() async {
        rootDir = await Directory.systemTemp.createTemp('gh_r33_c7_01_svc_');
        defaultDir = Directory(p.join(rootDir.path, 'default'));
        pendingDir = Directory(p.join(rootDir.path, 'pending'));
        dbDir = Directory(p.join(rootDir.path, 'db'));
        await defaultDir.create(recursive: true);
        await pendingDir.create(recursive: true);
        await dbDir.create(recursive: true);
        await File(p.join(pendingDir.path, 'settings.json'))
            .writeAsString('{}', flush: true);
        isar = await _openTestIsar(
          dbDir,
          'r33_c7_01_${DateTime.now().microsecondsSinceEpoch}',
        );
      });

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              pathChannel, (call) async => defaultDir.path);
      addTearDown(() async {
        SettingsService.debugIsDesktopOverride = prevDesktopOverride;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) {
            await rootDir.delete(recursive: true);
          }
        });
      });

      final settings = SettingsService();
      await tester.runAsync(() async {
        await settings.init();
        await settings.setOverlayOpacity(0.8);
        await settings.setCustomDataPath(
          pendingDir.path,
          syncPendingSettings: true,
        );
      });

      var listenerCount = 0;
      settings.addListener(() => listenerCount++);

      // 用同名目录占坑 settings.json 制造写盘失败
      final activeSettingsFile =
          File(p.join(defaultDir.path, 'data', 'settings.json'));
      await tester.runAsync(() async {
        await activeSettingsFile.delete();
        await Directory(activeSettingsFile.path).create(recursive: true);
      });

      await tester.runAsync(() async {
        await expectLater(
          () => settings.setOverlayOpacity(0.35),
          throwsA(isA<FileSystemException>()),
        );
      });
      expect(settings.getOverlayOpacity(), closeTo(0.8, 1e-9));
      expect(listenerCount, 0);

      final pendingAfterFail = await tester.runAsync(
        () => DesktopSettingsStorage.loadSettingsFile(
          File(p.join(pendingDir.path, 'settings.json')),
        ),
      );
      expect(pendingAfterFail?.containsKey('overlay_opacity'), isFalse);

      // Widget 验证：SettingsScreen._showHotkeyEditor 感知保存失败并保持弹窗开启显示错误
      var onHotkeyChangedCalled = false;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: SettingsScreen(
              settingsService: settings,
              isActiveTab: true,
              onHotkeyChanged: (_, __) async {
                onHotkeyChangedCalled = true;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('快捷键与悬浮窗'));
      await tester.pumpAndSettle();

      final toggleTile = find.ancestor(
        of: find.text('显示/隐藏悬浮窗'),
        matching: find.byType(ListTile),
      );
      await tester.tap(
        find.descendant(of: toggleTile, matching: find.byIcon(Icons.edit)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(HotkeyEditorDialog), findsOneWidget);

      await tester.tap(
        find.descendant(
          of: find.byType(HotkeyEditorDialog),
          matching: find.text('Alt + G'),
        ),
      );
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      await tester.tap(find.text('保存'));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('保存失败，请重试').evaluate().isNotEmpty) break;
      }

      expect(find.byType(HotkeyEditorDialog), findsOneWidget);
      expect(find.text('保存失败，请重试'), findsOneWidget);
      expect(onHotkeyChangedCalled, isFalse);
      expect(listenerCount, 0);
      expect(
        settings.getHotkeys()[HotkeyAction.toggleOverlay]?.toDisplayString(),
        'Alt + G',
      );

      // 移除占坑目录后重试保存，可正常成功并关闭弹窗
      await tester.runAsync(() async {
        await Directory(activeSettingsFile.path).delete(recursive: true);
      });
      await tester.tap(find.text('保存'));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(HotkeyEditorDialog).evaluate().isEmpty) break;
      }
      expect(find.byType(HotkeyEditorDialog), findsNothing);
      expect(onHotkeyChangedCalled, isTrue);
      expect(
        settings.getHotkeys()[HotkeyAction.toggleOverlay]?.toDisplayString(),
        'Ctrl + K',
      );
    });

    testWidgets(
        'C7-02: writeCustomDataPathToConfigFile 与 setCustomDataPath 失败不分裂状态，_switchDataDirectory 提示错误',
        (tester) async {
      final prevDesktopOverride = SettingsService.debugIsDesktopOverride;
      SettingsService.debugIsDesktopOverride = true;
      final picker = _FakeSettingsDirPicker();
      FilePicker.platform = picker;

      late Directory rootDir;
      late Directory defaultDir;
      late Directory dirA;
      late Directory dirB;
      late Isar isarA;
      await tester.runAsync(() async {
        rootDir = await Directory.systemTemp.createTemp('gh_r33_c7_02_');
        defaultDir = Directory(p.join(rootDir.path, 'default'));
        dirA = Directory(p.join(rootDir.path, 'dirA'));
        dirB = Directory(p.join(rootDir.path, 'dirB'));
        await defaultDir.create(recursive: true);
        await dirA.create(recursive: true);
        await dirB.create(recursive: true);
        isarA = await _openTestIsar(dirA, 'default');
      });

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              pathChannel, (call) async => defaultDir.path);
      addTearDown(() async {
        SettingsService.debugIsDesktopOverride = prevDesktopOverride;
        FilePicker.platform = FilePickerWindows();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isarA.isOpen) await isarA.close(deleteFromDisk: true);
          if (await rootDir.exists()) {
            await rootDir.delete(recursive: true);
          }
        });
      });

      final settings = SettingsService();
      await tester.runAsync(() async {
        await settings.init();
        await settings.setCustomDataPath(dirA.path);
      });

      var listenerCount = 0;
      settings.addListener(() => listenerCount++);

      // 用同名目录占坑 custom_data_path.txt，使写入与删除均抛出 FileSystemException
      final configFile = File(p.join(defaultDir.path, 'custom_data_path.txt'));
      await tester.runAsync(() async {
        await configFile.delete();
        await Directory(configFile.path).create(recursive: true);
      });

      await tester.runAsync(() async {
        await expectLater(
          () => DesktopSettingsStorage.writeCustomDataPathToConfigFile(
            dirB.path,
          ),
          throwsA(isA<FileSystemException>()),
        );
        await expectLater(
          () => settings.setCustomDataPath(
            dirB.path,
            syncPendingSettings: true,
          ),
          throwsA(isA<FileSystemException>()),
        );
      });
      expect(settings.getCustomDataPath(), dirA.path);
      expect(listenerCount, 0);

      // 随后写普通设置不会误同步到失败目标 dirB
      await tester.runAsync(() async {
        await File(p.join(dirB.path, 'settings.json'))
            .writeAsString('{}', flush: true);
        await settings.setOverlayNavSpeed(5);
      });
      final dirBSettings = await tester.runAsync(
        () => DesktopSettingsStorage.loadSettingsFile(
          File(p.join(dirB.path, 'settings.json')),
        ),
      );
      expect(dirBSettings?.containsKey('overlay_nav_speed'), isFalse);

      // UI 目录切换（不迁移直接切换）捕获失败并提示错误，不更新路径也不弹重启框
      late BuildContext hostCtx;
      late WidgetRef hostRef;
      var updatedPath = dirA.path;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isarA)],
          child: MaterialApp(
            home: Scaffold(
              body: Consumer(
                builder: (ctx, ref, _) {
                  hostCtx = ctx;
                  hostRef = ref;
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        ),
      );

      picker.nextDir = dirB.path;
      var done = false;
      unawaited(
        SettingsDataActions.changeDataDirectory(
          context: hostCtx,
          settingsService: settings,
          currentDataPath: updatedPath,
          onPathUpdated: (val) => updatedPath = val,
          ref: hostRef,
        ).whenComplete(() => done = true),
      );
      for (var i = 0; i < 200; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('不迁移直接切换').evaluate().isNotEmpty) break;
      }
      expect(find.text('不迁移直接切换'), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.tap(find.text('不迁移直接切换'));
      for (var i = 0; i < 200 && !done; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump();

      expect(done, isTrue);
      expect(updatedPath, dirA.path);
      expect(settings.getCustomDataPath(), dirA.path);
      expect(find.text('需要重启'), findsNothing);
      expect(find.textContaining('保存数据目录配置失败'), findsOneWidget);
      await tester.pumpAndSettle();

      // 恢复默认（删除 custom_data_path.txt）失败时同样中止并提示错误
      await tester.runAsync(() async {
        await Directory(configFile.path).delete(recursive: true);
        await configFile.writeAsString(dirA.path, flush: true);
      });
      var lockedHandle =
          await tester.runAsync(() => configFile.open(mode: FileMode.append));
      addTearDown(() async {
        final handle = lockedHandle;
        lockedHandle = null;
        if (handle != null) {
          await tester.runAsync(() => handle.close());
        }
      });
      final defaultDataPath =
          await tester.runAsync(() => SettingsService.getDefaultDataPath());
      var resetDone = false;
      unawaited(
        SettingsDataActions.resetToDefaultPath(
          context: hostCtx,
          settingsService: settings,
          currentDataPath: updatedPath,
          defaultDataPath: defaultDataPath!,
          onPathUpdated: (val) => updatedPath = val,
          ref: hostRef,
        ).whenComplete(() => resetDone = true),
      );
      for (var i = 0; i < 200; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('不迁移直接切换').evaluate().isNotEmpty) break;
      }
      expect(find.text('不迁移直接切换'), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.tap(find.text('不迁移直接切换'));
      for (var i = 0; i < 200 && !resetDone; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump();
      expect(resetDone, isTrue);
      expect(updatedPath, dirA.path);
      expect(settings.getCustomDataPath(), dirA.path);
      expect(find.text('需要重启'), findsNothing);
      final handleToClose = lockedHandle;
      lockedHandle = null;
      if (handleToClose != null) {
        await tester.runAsync(() => handleToClose.close());
      }
    });

    test('C7-03: getDataPathBeforeInit 旧版迁移中途失败时回滚不残留半迁移目录且后续可恢复', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r33_c7_03_legacy_');
      final appSupportDir = Directory(p.join(rootDir.path, 'app_support'));
      final legacyRoot = Directory(p.join(rootDir.path, 'legacy_app'));
      final legacyDataDir = Directory(p.join(legacyRoot.path, 'data'));
      await appSupportDir.create(recursive: true);
      await legacyDataDir.create(recursive: true);
      await File(p.join(legacyDataDir.path, 'a_media.png'))
          .writeAsBytes(const [10, 20, 30], flush: true);
      await File(p.join(legacyDataDir.path, 'default.isar'))
          .writeAsBytes(const [1, 2, 3, 4], flush: true);

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              pathChannel, (call) async => appSupportDir.path);
      DesktopSettingsStorage.debugLegacyAppRootOverride = legacyRoot.path;

      addTearDown(() async {
        DesktopSettingsStorage.debugLegacyAppRootOverride = null;
        DesktopSettingsStorage.debugLegacyMoveDataOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      // 1) 模拟迁移中途已拷入部分文件但未拷出 default.isar 时失败
      DesktopSettingsStorage.debugLegacyMoveDataOverride = (from, to) async {
        final dst = Directory(to);
        await dst.create(recursive: true);
        await File(p.join(to, 'a_media.png'))
            .writeAsBytes(const [10, 20, 30], flush: true);
        throw const FileSystemException('simulated mid-migration failure');
      };

      await expectLater(
        () => DesktopSettingsStorage.getDataPathBeforeInit(),
        throwsA(isA<FileSystemException>()),
      );

      final targetDir = Directory(p.join(appSupportDir.path, 'data'));
      final stagingDir =
          Directory('${p.join(appSupportDir.path, 'data')}.legacy_migrating');
      expect(await targetDir.exists(), isFalse);
      expect(await stagingDir.exists(), isFalse);
      expect(
        await File(p.join(legacyDataDir.path, 'default.isar')).exists(),
        isTrue,
      );

      // 2) 恢复正常后再次启动调用 getDataPathBeforeInit，可完整迁移所有旧版数据
      DesktopSettingsStorage.debugLegacyMoveDataOverride = null;
      final resolved = await DesktopSettingsStorage.getDataPathBeforeInit();
      expect(resolved, targetDir.path);
      expect(
        await File(p.join(targetDir.path, 'default.isar')).readAsBytes(),
        const [1, 2, 3, 4],
      );
      expect(
        await File(p.join(targetDir.path, 'a_media.png')).readAsBytes(),
        const [10, 20, 30],
      );
      expect(await stagingDir.exists(), isFalse);
    });
  });

  group('R36-S7 设置类型安全读取与存储异常隔离回归', () {
    test('R36-S7-01: SettingsService 读取损坏类型及非有限数值时安全回退默认值', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r36_s7_01_types_');
      final appSupportDir = Directory(p.join(rootDir.path, 'app_support'));
      final dataDir = Directory(p.join(appSupportDir.path, 'data'));
      await dataDir.create(recursive: true);

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              pathChannel, (call) async => appSupportDir.path);
      final prevDesktopOverride = SettingsService.debugIsDesktopOverride;
      SettingsService.debugIsDesktopOverride = true;
      SharedPreferences.setMockInitialValues({});

      addTearDown(() async {
        SettingsService.debugIsDesktopOverride = prevDesktopOverride;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final settingsFile = File(p.join(dataDir.path, 'settings.json'));
      await settingsFile.writeAsString(
        jsonEncode({
          'overlay_size': '2',
          'theme_mode': true,
          'overlay_nav_speed': 4.8,
          'overlay_opacity': '0.5',
          'joystick_opacity': 1,
          'overlay_x': 'bad_x',
          'overlay_y': [1, 2],
          'close_to_tray': 'false',
          'show_map_grenade_list': 1,
          'desktop_hotkeys': 12345,
        }),
        flush: true,
      );

      final settings = SettingsService();
      await settings.init();

      expect(settings.getOverlaySize(), 1);
      expect(settings.getThemeMode(), 2);
      expect(settings.getOverlayNavSpeed(), 4);
      expect(settings.getOverlayOpacity(), closeTo(0.9, 1e-9));
      expect(settings.getJoystickOpacity(), closeTo(1.0, 1e-9));
      expect(settings.getOverlayX(), isNull);
      expect(settings.getOverlayY(), isNull);
      expect(settings.getCloseToTray(), isTrue);
      expect(settings.getShowMapGrenadeList(), isFalse);

      final defaults = defaultHotkeyBindings();
      final hotkeysFromInt = settings.getHotkeys();
      expect(
        hotkeysFromInt[HotkeyAction.toggleOverlay]?.key.keyId,
        defaults[HotkeyAction.toggleOverlay]?.key.keyId,
      );

      // 空字符串和损坏 JSON 均安全回退默认热键
      await settingsFile.writeAsString(
        jsonEncode({'desktop_hotkeys': ''}),
        flush: true,
      );
      await settings.reload();
      expect(
        settings.getHotkeys()[HotkeyAction.toggleOverlay]?.key.keyId,
        defaults[HotkeyAction.toggleOverlay]?.key.keyId,
      );

      await settingsFile.writeAsString(
        jsonEncode({'desktop_hotkeys': '{broken_json'}),
        flush: true,
      );
      await settings.reload();
      expect(
        settings.getHotkeys()[HotkeyAction.toggleOverlay]?.key.keyId,
        defaults[HotkeyAction.toggleOverlay]?.key.keyId,
      );

      // Map 形态的 desktop_hotkeys 也能安全解码而不抛 TypeError
      final customHotkey = HotkeyConfig(
        key: LogicalKeyboardKey.keyK,
        modifiers: {LogicalKeyboardKey.controlLeft},
      );
      await settingsFile.writeAsString(
        jsonEncode({
          'desktop_hotkeys': {
            HotkeyAction.toggleOverlay.name: customHotkey.toJson(),
          },
        }),
        flush: true,
      );
      await settings.reload();
      expect(
        settings.getHotkeys()[HotkeyAction.toggleOverlay]?.key.keyId,
        LogicalKeyboardKey.keyK.keyId,
      );

      // 非有限浮点值 NaN/Infinity 安全回退默认值与 null，不抛 UnsupportedError
      final memSettings = SettingsService();
      await memSettings.setOverlayOpacity(double.nan);
      await memSettings.setOverlayPosition(
        double.infinity,
        double.negativeInfinity,
      );
      expect(memSettings.getOverlayOpacity(), closeTo(0.9, 1e-9));
      expect(memSettings.getOverlayX(), isNull);
      expect(memSettings.getOverlayY(), isNull);

      // 通过共享首选项迁移路径将 NaN/Infinity 注入 _cache，验证 init 后读取安全回退
      final nanDir = Directory(p.join(rootDir.path, 'nan_support'));
      await nanDir.create(recursive: true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => nanDir.path);
      SharedPreferences.setMockInitialValues({
        'overlay_opacity': double.nan,
        'overlay_x': double.infinity,
      });
      final nanSettings = SettingsService();
      await nanSettings.init();
      expect(nanSettings.getOverlayOpacity(), closeTo(0.9, 1e-9));
      expect(nanSettings.getOverlayX(), isNull);
    });

    test('R36-S7-02: saveSettingsEntries 遇非法 UTF-8 损坏文件先备份再恢复写入', () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r36_s7_02_utf8_');
      addTearDown(() async {
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final settingsFile = File(p.join(rootDir.path, 'settings.json'));
      const invalidUtf8 = [0xFF, 0xFE, 0x00, 0x80];
      await settingsFile.writeAsBytes(invalidUtf8, flush: true);

      final saved = await DesktopSettingsStorage.saveSettingsEntries(
        settingsFile,
        {'overlay_opacity': 0.68, 'theme_mode': 1},
      );
      expect(saved['overlay_opacity'], closeTo(0.68, 1e-9));
      expect(saved['theme_mode'], 1);

      final entities = await rootDir.list().toList();
      final backups = entities
          .whereType<File>()
          .where(
              (f) => p.basename(f.path).startsWith('settings.json.corrupted.'))
          .toList();
      expect(backups, hasLength(1));
      expect(await backups.single.readAsBytes(), invalidUtf8);

      final decodedOnDisk =
          jsonDecode(await settingsFile.readAsString()) as Map<String, dynamic>;
      expect(decodedOnDisk['overlay_opacity'], closeTo(0.68, 1e-9));
      expect(decodedOnDisk['theme_mode'], 1);
    });

    test('R36-S7-02: migrateFromSharedPreferences 单键异常隔离并继续迁移其余合法键', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r36_s7_02_migrate_');
      addTearDown(() async {
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      SharedPreferences.setMockInitialValues({
        'theme_mode': 1,
        'overlay_opacity': 'not_a_double',
        'overlay_size': 2,
        'close_to_tray': 'not_a_bool',
        'custom_throwing_key': 'trigger',
        'overlay_nav_speed': 5,
      });

      final cache = <String, dynamic>{};
      final settingsFile = File(p.join(rootDir.path, 'settings.json'));
      await DesktopSettingsStorage.migrateFromSharedPreferences(
        cache: cache,
        settingsFile: settingsFile,
        readers: {
          'theme_mode': (prefs) => prefs.getInt('theme_mode'),
          'overlay_opacity': (prefs) => prefs.getDouble('overlay_opacity'),
          'overlay_size': (prefs) => prefs.getInt('overlay_size'),
          'close_to_tray': (prefs) => prefs.getBool('close_to_tray'),
          'custom_throwing_key': (_) => throw const FormatException('corrupt'),
          'overlay_nav_speed': (prefs) => prefs.getInt('overlay_nav_speed'),
        },
      );

      expect(cache['theme_mode'], 1);
      expect(cache['overlay_size'], 2);
      expect(cache['overlay_nav_speed'], 5);
      expect(cache.containsKey('overlay_opacity'), isFalse);
      expect(cache.containsKey('close_to_tray'), isFalse);
      expect(cache.containsKey('custom_throwing_key'), isFalse);

      expect(await settingsFile.exists(), isTrue);
      final persisted =
          jsonDecode(await settingsFile.readAsString()) as Map<String, dynamic>;
      expect(persisted, {
        'theme_mode': 1,
        'overlay_size': 2,
        'overlay_nav_speed': 5,
      });
    });
  });

  group('R37-C7 热键编辑、重置锁与设置数据弹窗激活校验回归', () {
    testWidgets(
      'R37-C7-01: HotkeyEditorDialog 保存期间顶层压入新弹窗时成功仅精准移除自身、失败复位忙锁可取消',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late BuildContext hostContext;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Builder(
              builder: (ctx) {
                hostContext = ctx;
                return const Scaffold(body: SizedBox.shrink());
              },
            ),
          ),
        );
        await tester.pump();

        Future<void> pumpDialogTransition() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
        }

        // 1) onSave 挂起期间顶层弹出新弹窗，保存成功后仅精准移除 HotkeyEditorDialog 且保留顶层弹窗
        final saveSuccessGate = Completer<String?>();
        unawaited(
          showDialog<void>(
            context: hostContext,
            builder: (_) => HotkeyEditorDialog(
              action: HotkeyAction.toggleOverlay,
              label: '显示/隐藏悬浮窗',
              currentConfig: const HotkeyConfig(key: LogicalKeyboardKey.keyG),
              onSave: (_) => saveSuccessGate.future,
            ),
          ),
        );
        await pumpDialogTransition();
        expect(find.byType(HotkeyEditorDialog), findsOneWidget);

        await tester.tap(find.text('保存'));
        await tester.pump();

        unawaited(
          showDialog<void>(
            context: hostContext,
            builder: (ctx) => AlertDialog(
              title: const Text('顶层更新弹窗'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('关闭更新'),
                ),
              ],
            ),
          ),
        );
        await pumpDialogTransition();
        expect(find.text('顶层更新弹窗'), findsOneWidget);

        saveSuccessGate.complete(null);
        await pumpDialogTransition();
        expect(find.byType(HotkeyEditorDialog), findsNothing);
        expect(find.text('顶层更新弹窗'), findsOneWidget);

        await tester.tap(find.text('关闭更新'));
        await pumpDialogTransition();
        expect(find.byType(AlertDialog), findsNothing);

        // 2) onSave 返回错误期间顶层弹出新弹窗，关闭顶层后底层仍可恢复编辑或取消不锁死
        final saveErrorGate = Completer<String?>();
        unawaited(
          showDialog<void>(
            context: hostContext,
            builder: (_) => HotkeyEditorDialog(
              action: HotkeyAction.toggleOverlay,
              label: '显示/隐藏悬浮窗',
              currentConfig: const HotkeyConfig(key: LogicalKeyboardKey.keyG),
              onSave: (_) => saveErrorGate.future,
            ),
          ),
        );
        await pumpDialogTransition();

        await tester.tap(find.text('保存'));
        await tester.pump();

        unawaited(
          showDialog<void>(
            context: hostContext,
            builder: (ctx) => AlertDialog(
              title: const Text('顶层赞助弹窗'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('关闭赞助'),
                ),
              ],
            ),
          ),
        );
        await pumpDialogTransition();

        saveErrorGate.complete('热键冲突');
        await pumpDialogTransition();

        expect(find.text('顶层赞助弹窗'), findsOneWidget);
        await tester.tap(find.text('关闭赞助'));
        await pumpDialogTransition();

        expect(find.byType(HotkeyEditorDialog), findsOneWidget);
        expect(find.text('热键冲突'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await pumpDialogTransition();
        expect(find.byType(HotkeyEditorDialog), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R37-C7-03: SettingsScreen 热键编辑防叠加且 resetHotkeys 落盘期间禁止打开读取过期配置',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final prevDesktop = SettingsService.debugIsDesktopOverride;
        SettingsService.debugIsDesktopOverride = true;
        addTearDown(() => SettingsService.debugIsDesktopOverride = prevDesktop);

        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r37_c7_03_set_');
          isar = await _openTestIsar(tempDir, 'r37_c7_03_set');
        });
        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);

        final resetGate = Completer<void>();
        final settings = _AsyncControlledSettingsService(
          customDataPathGate: Completer<void>(),
          resetHotkeysGate: resetGate,
        );
        await tester.runAsync(() async {
          await settings.init();
          await settings.saveHotkey(
            HotkeyAction.toggleOverlay,
            const HotkeyConfig(key: LogicalKeyboardKey.keyK),
          );
        });

        addTearDown(() async {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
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
              home:
                  SettingsScreen(settingsService: settings, isActiveTab: true),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('快捷键与悬浮窗'));
        await tester.pumpAndSettle();

        // 1) 同帧连点两行编辑按钮仅弹出 1 个 HotkeyEditorDialog
        final editButtons = tester
            .widgetList<IconButton>(
              find.widgetWithIcon(IconButton, Icons.edit),
            )
            .toList(growable: false);
        expect(editButtons.length, greaterThanOrEqualTo(2));
        editButtons[0].onPressed!();
        editButtons[1].onPressed!();
        await tester.pumpAndSettle();
        expect(find.byType(HotkeyEditorDialog), findsOneWidget);
        expect(find.textContaining('显示/隐藏悬浮窗'), findsWidgets);

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(HotkeyEditorDialog), findsNothing);

        // 2) resetHotkeys() 异步落盘期间互斥锁拦截打开热键编辑器，落盘完成后打开读取最新默认值
        settings.enableGates = true;
        await tester.ensureVisible(find.text('恢复默认快捷键'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('恢复默认快捷键'));
        await tester.pumpAndSettle();
        expect(find.text('恢复默认快捷键？'), findsOneWidget);

        await tester.tap(find.text('确定'));
        for (var i = 0; i < 40 && !settings.resetHotkeysEntered; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(settings.resetHotkeysEntered, isTrue);

        final firstEditBtn = tester
            .widgetList<IconButton>(
              find.widgetWithIcon(IconButton, Icons.edit),
            )
            .first;
        firstEditBtn.onPressed!();
        await tester.pump();
        expect(find.byType(HotkeyEditorDialog), findsNothing);

        resetGate.complete();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.text('快捷键已恢复默认').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();

        final refreshedEditBtn = tester
            .widgetList<IconButton>(
              find.widgetWithIcon(IconButton, Icons.edit),
            )
            .first;
        refreshedEditBtn.onPressed!();
        await tester.pumpAndSettle();
        expect(find.byType(HotkeyEditorDialog), findsOneWidget);
        final defaultDisplay =
            defaultHotkeyBindings()[HotkeyAction.toggleOverlay]!
                .toDisplayString();
        expect(
          find.descendant(
            of: find.byType(HotkeyEditorDialog),
            matching: find.text('当前: $defaultDisplay'),
          ),
          findsOneWidget,
        );

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R37-C7-04: SettingsDataActions 查库或选目录期间切离 IndexedStack Tab 不越层弹框，切回及独立挂载正常',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final prevDesktop = SettingsService.debugIsDesktopOverride;
        SettingsService.debugIsDesktopOverride = true;
        addTearDown(() => SettingsService.debugIsDesktopOverride = prevDesktop);

        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory tempDir;
        late Directory targetDir;
        late Isar realIsar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r37_c7_04_data_');
          targetDir =
              await Directory.systemTemp.createTemp('gh_r37_c7_04_target_');
          realIsar = await _openTestIsar(tempDir, 'r37_c7_04_data');
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final custom = GameMap(name: 'CustomC704', backgroundPath: '');
          await realIsar.writeTxn(() async {
            await realIsar.gameMaps.put(map);
            await realIsar.gameMaps.put(custom);
          });
        });

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);
        final picker = _DelayedDirPicker();
        FilePicker.platform = picker;
        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        addTearDown(() async {
          FilePicker.platform = FilePickerWindows();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (realIsar.isOpen) await realIsar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
            if (await targetDir.exists()) {
              await targetDir.delete(recursive: true);
            }
          });
        });

        Future<void> pumpShellTransition() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
        }

        // 1) 在 AppShell(IndexedStack) 中验证：选目录挂起期间切换 Tab，不越层在首页弹出迁移弹窗
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: AppShell(settingsService: settings),
            ),
          ),
        );
        await pumpShellTransition();
        await tester.tap(find.text('设置'));
        await pumpShellTransition();
        await tester.tap(find.text('数据管理'));
        await pumpShellTransition();

        final dirGate = Completer<String?>();
        picker.nextFuture = dirGate.future;
        await tester.tap(find.text('更改目录'));
        await tester.pump();
        // 同帧再点清理或删除自定义地图均被互斥锁拦住
        await tester.tap(find.text('删除自定义地图'));
        await tester.pump();

        // 切回首页 Tab，使 SettingsScreen 在 IndexedStack 内处于非激活态
        await tester.tap(find.text('地图库'));
        await pumpShellTransition();

        dirGate.complete(targetDir.path);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await pumpShellTransition();
        expect(find.text('迁移现有数据？'), findsNothing);
        expect(find.byType(AlertDialog), findsNothing);

        // 切回设置 Tab 后，互斥锁已释放，可正常点击弹出迁移弹窗与删除自定义地图弹窗
        await tester.tap(find.text('设置'));
        await pumpShellTransition();
        picker.nextFuture = Future<String?>.value(targetDir.path);
        await tester.tap(find.text('更改目录'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('迁移现有数据？').evaluate().isNotEmpty) break;
        }
        await pumpShellTransition();
        expect(find.text('迁移现有数据？'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await pumpShellTransition();

        // 2) 非激活态直接调用 SettingsDataActions 且异步查库期间切为非 current，均不越层弹框
        late BuildContext hostCtx;
        late WidgetRef hostRef;
        var activeTab = true;
        late StateSetter setHostState;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: StatefulBuilder(
                builder: (_, setState) {
                  setHostState = setState;
                  return IndexedStack(
                    index: activeTab ? 0 : 1,
                    children: [
                      Consumer(
                        builder: (ctx, ref, _) {
                          hostCtx = ctx;
                          hostRef = ref;
                          return const Scaffold(body: Text('设置页模拟'));
                        },
                      ),
                      const Scaffold(body: Text('其它Tab模拟')),
                    ],
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump();

        // 非激活 Tab 时直接调用被拦截
        setHostState(() => activeTab = false);
        await tester.pump();
        await SettingsDataActions.showDeleteMapGrenadesDialog(
          context: hostCtx,
          ref: hostRef,
        );
        await SettingsDataActions.showDeleteCustomMapsDialog(
          context: hostCtx,
          ref: hostRef,
        );
        expect(find.byType(AlertDialog), findsNothing);

        // 切回激活后可正常弹框（验证独立/激活场景兼容）
        setHostState(() => activeTab = true);
        await tester.pump();
        unawaited(
          SettingsDataActions.showDeleteCustomMapsDialog(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (find.text('删除自定义地图').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        expect(find.text('删除自定义地图'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('第三十八轮 R38-S7-01 设置页二段删除弹窗全周期锁回归', () {
    testWidgets(
      'R38-S7-01: showDeleteMapGrenadesDialog 与 showDeleteCustomMapsDialog 二段确认及退场期间锁持续有效且删除落盘',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r38_s7_01_del_');
          isar = await _openTestIsar(tempDir, 'r38_s7_01_del');
          final mirage = GameMap(name: 'Mirage', backgroundPath: '');
          final mirageLayer =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final grenade = Grenade(
            title: 'R38测试道具',
            type: GrenadeType.smoke,
            xRatio: 0.4,
            yRatio: 0.4,
          );
          final customMap = GameMap(name: 'CustomR38', backgroundPath: '');
          final customLayer =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(mirage);
            await isar.mapLayers.put(mirageLayer);
            await isar.grenades.put(grenade);
            mirageLayer.grenades.add(grenade);
            await mirageLayer.grenades.save();
            mirage.layers.add(mirageLayer);
            await mirage.layers.save();
            await isar.gameMaps.put(customMap);
            await isar.mapLayers.put(customLayer);
            customMap.layers.add(customLayer);
            await customMap.layers.save();
          });
        });

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);
        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        addTearDown(() async {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        Future<void> pumpTransition() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
        }

        Future<void> waitUntilFound(Finder finder) async {
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 25));
            if (finder.evaluate().isNotEmpty) break;
          }
          await pumpTransition();
        }

        // 1) AppShell + SettingsScreen 链路：验证 _isOpeningDataDialog 全周期不提前释放
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: AppShell(settingsService: settings),
            ),
          ),
        );
        await pumpTransition();
        await tester.tap(find.text('设置'));
        await pumpTransition();
        await tester.tap(find.text('数据管理'));
        await pumpTransition();

        // 打开清空地图道具 D1，选择 Mirage 后点确认删除
        await tester.ensureVisible(find.text('清空地图道具'));
        await pumpTransition();
        await tester.tap(find.text('清空地图道具'));
        await waitUntilFound(find.byType(AlertDialog));
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await pumpTransition();
        await tester.tap(find.textContaining('Mirage').last);
        await pumpTransition();
        await tester.tap(find.text('确认删除'));
        // 推进超过 D1 150ms 退场窗，此时 D1 已完全退场、D2 在屏
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('二次确认'), findsOneWidget);
        expect(find.byType(AlertDialog), findsOneWidget);

        final dataSection = tester.widget<DataManagementSection>(
          find.byType(DataManagementSection),
        );
        dataSection.onBatchSelectDelete();
        dataSection.onDeleteCustomMaps();
        await tester.pump();
        expect(find.text('二次确认'), findsOneWidget);
        expect(find.byType(AlertDialog), findsOneWidget);

        // 点击 D2 确定删除，并在 D2 退场窗内触发并发入口（验证不穿透且不静默中止）
        await tester.tap(find.text('确定删除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        dataSection.onBatchSelectDelete();
        dataSection.onInitializeBuiltinAreaMetadata();
        dataSection.onDeleteCustomMaps();
        await waitUntilFound(find.text('已删除「Mirage」的 1 个道具'));
        expect(find.text('已删除「Mirage」的 1 个道具'), findsOneWidget);
        expect(find.text('批量选择删除'), findsOneWidget);
        await tester.runAsync(() async {
          expect(await isar.grenades.where().count(), 0);
        });
        ScaffoldMessenger.of(
          tester.element(find.byType(SettingsScreen)),
        ).clearSnackBars();
        await tester.pump();

        // 删除完成后锁释放，可正常打开删除自定义地图 D1
        dataSection.onDeleteCustomMaps();
        await waitUntilFound(find.text('勾选要删除的自定义地图：'));
        await tester.tap(find.text('CustomR38'));
        await pumpTransition();
        await tester.tap(find.text('删除选中'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('二次确认'), findsOneWidget);
        expect(find.byType(AlertDialog), findsOneWidget);

        dataSection.onBatchSelectDelete();
        dataSection.onDeleteMapGrenades();
        await tester.pump();
        expect(find.text('二次确认'), findsOneWidget);
        expect(find.byType(AlertDialog), findsOneWidget);

        // D2 退场窗内并发入口同样被拦截，自定义地图确认删除稳定落盘
        await tester.tap(find.text('确定删除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        dataSection.onBatchSelectDelete();
        dataSection.onDeleteMapGrenades();
        dataSection.onInitializeBuiltinAreaMetadata();
        await waitUntilFound(find.text('已删除 1 张自定义地图'));
        expect(find.text('已删除 1 张自定义地图'), findsOneWidget);
        await tester.runAsync(() async {
          final remainingMaps = await isar.gameMaps.where().findAll();
          expect(remainingMaps.map((m) => m.name).toList(), ['Mirage']);
        });

        // 2) 直接调用 SettingsDataActions：验证 _activeDialogContexts 覆盖 D1->D2->退场->删除全周期
        await tester.runAsync(() async {
          final extraGrenade = Grenade(
            title: 'R38直调道具',
            type: GrenadeType.flash,
            xRatio: 0.5,
            yRatio: 0.5,
          );
          final extraCustom =
              GameMap(name: 'CustomDirectR38', backgroundPath: '');
          await isar.writeTxn(() async {
            final mirage =
                await isar.gameMaps.filter().nameEqualTo('Mirage').findFirst();
            await mirage!.layers.load();
            final layer = mirage.layers.first;
            await isar.grenades.put(extraGrenade);
            layer.grenades.add(extraGrenade);
            await layer.grenades.save();
            await isar.gameMaps.put(extraCustom);
          });
        });

        late BuildContext hostCtx;
        late WidgetRef hostRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Consumer(
                builder: (ctx, ref, _) {
                  hostCtx = ctx;
                  hostRef = ref;
                  return const Scaffold(body: Text('SettingsDirectHost'));
                },
              ),
            ),
          ),
        );
        await tester.pump();

        unawaited(
          SettingsDataActions.showDeleteMapGrenadesDialog(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        await waitUntilFound(find.text('选择要清空道具的地图：'));
        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await pumpTransition();
        await tester.tap(find.textContaining('Mirage').last);
        await pumpTransition();
        await tester.tap(find.text('确认删除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('二次确认'), findsOneWidget);

        // D2 展示期间直接并发调用被 _activeDialogContexts 拦截
        unawaited(
          SettingsDataActions.showDeleteCustomMapsDialog(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        await tester.pump();
        expect(find.text('删除自定义地图'), findsNothing);
        expect(find.text('二次确认'), findsOneWidget);

        // D2 退场窗内直接并发调用仍被 _activeDialogContexts 拦截，删除不被静默中止
        await tester.tap(find.text('确定删除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        unawaited(
          SettingsDataActions.showDeleteCustomMapsDialog(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        await waitUntilFound(find.text('已删除「Mirage」的 1 个道具'));
        expect(find.text('删除自定义地图'), findsNothing);
        await tester.runAsync(() async {
          expect(await isar.grenades.where().count(), 0);
        });
        ScaffoldMessenger.of(hostCtx).clearSnackBars();
        await tester.pump();

        // 全周期结束后锁释放，可再次正常发起删除自定义地图并完成删除
        unawaited(
          SettingsDataActions.showDeleteCustomMapsDialog(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        await waitUntilFound(find.text('勾选要删除的自定义地图：'));
        await tester.tap(find.text('CustomDirectR38'));
        await pumpTransition();
        await tester.tap(find.text('删除选中'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('二次确认'), findsOneWidget);
        await tester.tap(find.text('确定删除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        unawaited(
          SettingsDataActions.initializeBuiltinAreaMetadataForAllMaps(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        await waitUntilFound(find.text('已删除 1 张自定义地图'));
        expect(find.text('重导入默认区域标签/数据？'), findsNothing);
        await tester.runAsync(() async {
          final remainingMaps = await isar.gameMaps.where().findAll();
          expect(remainingMaps.map((m) => m.name).toList(), ['Mirage']);
        });
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('第四十三轮 R43-C7 HotkeyEditorDialog 失焦与销毁监听态复位回归', () {
    testWidgets('R43-C7-01: 监听态失焦后复位 UI 与回调且可再次点击录键保存', (tester) async {
      final listeningStates = <bool>[];
      HotkeyConfig? savedConfig;
      late BuildContext hostContext;

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Builder(
            builder: (context) {
              hostContext = context;
              return const Scaffold(body: Text('HotkeyFocusHost'));
            },
          ),
        ),
      );

      unawaited(
        showDialog<void>(
          context: hostContext,
          builder: (_) => HotkeyEditorDialog(
            action: HotkeyAction.toggleOverlay,
            label: '显示/隐藏悬浮窗',
            currentConfig: const HotkeyConfig(key: LogicalKeyboardKey.keyG),
            onListeningChanged: listeningStates.add,
            onSave: (config) async {
              savedConfig = config;
              return null;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('G'), findsOneWidget);
      await tester.tap(find.text('G'));
      await tester.pump();
      expect(find.text('请按下新的快捷键组合...'), findsOneWidget);
      expect(listeningStates, [true]);

      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();

      expect(find.text('请按下新的快捷键组合...'), findsNothing);
      expect(find.text('G'), findsOneWidget);
      expect(listeningStates, [true, false]);

      await tester.tap(find.text('G'));
      await tester.pump();
      expect(find.text('请按下新的快捷键组合...'), findsOneWidget);
      expect(listeningStates, [true, false, true]);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      expect(find.text('Ctrl + K'), findsOneWidget);
      expect(listeningStates, [true, false, true, false]);

      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      expect(find.byType(HotkeyEditorDialog), findsNothing);
      expect(savedConfig, isNotNull);
      expect(savedConfig!.key, LogicalKeyboardKey.keyK);
      expect(savedConfig!.modifiers, {LogicalKeyboardKey.control});
      expect(tester.takeException(), isNull);
    });

    testWidgets('R43-C7-02: 监听态直接取消关闭或销毁弹窗无异常且复位监听回调', (tester) async {
      final cancelStates = <bool>[];
      late BuildContext hostContext;

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Builder(
            builder: (context) {
              hostContext = context;
              return const Scaffold(body: Text('HotkeyCancelHost'));
            },
          ),
        ),
      );

      unawaited(
        showDialog<void>(
          context: hostContext,
          builder: (_) => HotkeyEditorDialog(
            action: HotkeyAction.toggleOverlay,
            label: '显示/隐藏悬浮窗',
            currentConfig: const HotkeyConfig(key: LogicalKeyboardKey.keyG),
            onListeningChanged: cancelStates.add,
            onSave: (_) async => null,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('G'));
      await tester.pump();
      expect(find.text('请按下新的快捷键组合...'), findsOneWidget);
      expect(cancelStates, [true]);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      expect(find.byType(HotkeyEditorDialog), findsNothing);
      expect(cancelStates, [true, false]);
      expect(tester.takeException(), isNull);

      final disposeStates = <bool>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: HotkeyEditorDialog(
              action: HotkeyAction.toggleOverlay,
              label: '显示/隐藏悬浮窗',
              currentConfig: const HotkeyConfig(key: LogicalKeyboardKey.keyG),
              onListeningChanged: disposeStates.add,
              onSave: (_) async => null,
            ),
          ),
        ),
      );

      await tester.tap(find.text('G'));
      await tester.pump();
      expect(disposeStates, [true]);

      // 直接卸载正在监听的弹窗验证不会触发 setState after dispose
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pump();

      expect(find.byType(HotkeyEditorDialog), findsNothing);
      expect(disposeStates, [true, false]);
      expect(tester.takeException(), isNull);
    });
  });

  group('SystemTagEnsurer SharedPreferences 脏数据防护', () {
    test('读取或写入非预期类型脏数据时不抛 TypeError 且能安全降级与写入自愈', () async {
      final savedCustomNames = TagDimension.getCustomNames();
      final tempDir =
          await Directory.systemTemp.createTemp('gh_sys_tag_dirty_prefs_');
      final isar = await _openTestIsar(tempDir, 'sys_tag_dirty_prefs');
      addTearDown(() async {
        TagDimension.loadFromMap(savedCustomNames);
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
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
      });

      final ensurer = SystemTagEnsurer(isar);
      final areaKey = 'tag_service.deleted_builtin_area_keys.v1.${map.id}';
      final sysKey = 'tag_service.deleted_system_tag_uuids.v1.${map.id}';
      const dimKey = 'tag_service.custom_dimension_names.v1';

      // 验证内置区域删除键在 int 与 Map 脏数据下安全降级并可写入自愈。
      SharedPreferences.setMockInitialValues(<String, Object>{
        areaKey: 42,
      });
      expect(await ensurer.loadDeletedBuiltinAreaKeys(map.id), isEmpty);
      await ensurer.clearDeletedBuiltinAreaKeys(map.id, [
        (tagUuid: 'UUID-A', layerName: 'Default'),
      ]);
      expect(await ensurer.loadDeletedBuiltinAreaKeys(map.id), isEmpty);
      await ensurer.markDeletedBuiltinAreaKey(map.id, ' UUID-A ', ' Default ');
      expect(
        await ensurer.loadDeletedBuiltinAreaKeys(map.id),
        {'uuid-a|default'},
      );
      final prefsAfterAreaMark = await SharedPreferences.getInstance();
      expect(
        prefsAfterAreaMark.getStringList(areaKey),
        ['uuid-a|default'],
      );

      SharedPreferences.setMockInitialValues(<String, Object>{
        areaKey: <String, Object>{'bad': true},
      });
      expect(await ensurer.loadDeletedBuiltinAreaKeys(map.id), isEmpty);
      await ensurer.clearDeletedBuiltinAreaKeys(map.id, [
        (tagUuid: 'UUID-A', layerName: 'Default'),
      ]);
      expect(await ensurer.loadDeletedBuiltinAreaKeys(map.id), isEmpty);

      // 验证混合元素 List 仅保留合法 String 且清空后移除脏键。
      SharedPreferences.setMockInitialValues(<String, Object>{
        areaKey: <Object>[
          ' UUID-A | Default ',
          99,
          <String, Object>{'x': 1}
        ],
      });
      expect(
        await ensurer.loadDeletedBuiltinAreaKeys(map.id),
        {'uuid-a|default'},
      );
      await ensurer.clearDeletedBuiltinAreaKeys(map.id, [
        (tagUuid: 'uuid-a', layerName: 'default'),
      ]);
      final prefsAfterAreaClear = await SharedPreferences.getInstance();
      expect(prefsAfterAreaClear.containsKey(areaKey), isFalse);

      // 验证自定义分组名称在 int、Map 与混合 List 脏数据下安全降级并写入自愈。
      TagDimension.loadFromMap({TagDimension.custom: '旧自定义'});
      for (final dirtyValue in <Object>[
        123,
        <String, Object>{'99': 'mapValue'},
        <Object>['{"99":"bad"}', 456],
      ]) {
        SharedPreferences.setMockInitialValues(<String, Object>{
          dimKey: dirtyValue,
        });
        expect(await ensurer.loadCustomDimensionNames(), isEmpty);
        await ensurer.applyPersistedCustomDimensionNames();
        expect(TagDimension.getCustomNames(), isEmpty);
      }

      SharedPreferences.setMockInitialValues(<String, Object>{
        dimKey: 789,
      });
      await ensurer.saveCustomDimensionName(TagDimension.custom, ' 战术分组 ');
      expect(
        await ensurer.loadCustomDimensionNames(),
        {TagDimension.custom: '战术分组'},
      );
      expect(
        TagDimension.getCustomNames()[TagDimension.custom],
        '战术分组',
      );
      final prefsAfterDimSave = await SharedPreferences.getInstance();
      expect(prefsAfterDimSave.getString(dimKey), isA<String>());

      // 验证系统标签删除 UUID 在 int、Map 与混合 List 脏数据下安全降级并写入自愈。
      SharedPreferences.setMockInitialValues(<String, Object>{
        sysKey: 999,
      });
      expect(await ensurer.loadDeletedSystemTagUuids(map.id), isEmpty);
      await ensurer.clearDeletedSystemTagUuids(map.id, ['SYS-1']);
      expect(await ensurer.loadDeletedSystemTagUuids(map.id), isEmpty);
      await ensurer.markDeletedSystemTagUuid(map.id, ' SYS-1 ');
      expect(await ensurer.loadDeletedSystemTagUuids(map.id), {'sys-1'});
      final prefsAfterSysMark = await SharedPreferences.getInstance();
      expect(prefsAfterSysMark.getStringList(sysKey), ['sys-1']);

      SharedPreferences.setMockInitialValues(<String, Object>{
        sysKey: <String, Object>{'bad': 1},
      });
      expect(await ensurer.loadDeletedSystemTagUuids(map.id), isEmpty);
      await ensurer.clearDeletedSystemTagUuids(map.id, ['sys-1']);
      expect(await ensurer.loadDeletedSystemTagUuids(map.id), isEmpty);

      final blockedUuid = TagUuidService.buildSystemTagUuid(
        mapName: map.name,
        mapIconPath: map.iconPath,
        dimension: TagDimension.role,
        tagName: 'CT方',
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        dimKey: <String, Object>{'corrupted': true},
        sysKey: <Object>[blockedUuid.toUpperCase(), 123, false],
      });
      expect(
        await ensurer.loadDeletedSystemTagUuids(map.id),
        {blockedUuid.trim().toLowerCase()},
      );

      // 验证 ensureSystemTagsForAllMaps 在脏 prefs 下不崩溃且仍尊重有效删除记录。
      final summary = await TagService(isar).ensureSystemTagsForAllMaps();
      expect(summary.processedMaps, 1);
      expect(summary.addedTags, greaterThan(0));
      final tags = await TagService(isar).getAllTags(map.id);
      expect(
        tags.any(
          (t) => t.dimension == TagDimension.role && t.name == 'CT方',
        ),
        isFalse,
      );

      await ensurer.clearDeletedSystemTagUuids(map.id, [blockedUuid]);
      final prefsAfterSysClear = await SharedPreferences.getInstance();
      expect(prefsAfterSysClear.containsKey(sysKey), isFalse);
    });

    test(
        'R50-G4 Bug#13 autoTagAllGrenades 对同名多块区域 areaMatches 按 grenadeId 去重统计',
        () async {
      final dir = await Directory.systemTemp.createTemp('gh_r50_g4_bug13_');
      final isar = await _openTestIsar(
        dir,
        'r50_g4_bug13_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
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

      String box(double min, double max) => jsonEncode([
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

      final areaService = AreaService(isar);
      final upperBlock = await areaService.createArea(
        name: 'A包点',
        colorValue: 0xFF4CAF50,
        mapId: map.id,
        layerId: upperLayer.id,
        strokes: box(0.1, 0.5),
      );
      await areaService.createArea(
        name: 'A包点',
        colorValue: 0xFF4CAF50,
        mapId: map.id,
        layerId: null,
        existingTagId: upperBlock.tagId,
        strokes: box(0.2, 0.7),
      );

      final gOverlap = Grenade(
        title: '双块重叠命中',
        type: GrenadeType.smoke,
        xRatio: 0.3,
        yRatio: 0.3,
      );
      final gLowerOnly = Grenade(
        title: '仅全局块命中',
        type: GrenadeType.flash,
        xRatio: 0.6,
        yRatio: 0.6,
      );
      await isar.writeTxn(() async {
        await isar.grenades.putAll([gOverlap, gLowerOnly]);
        gOverlap.layer.value = upperLayer;
        gLowerOnly.layer.value = lowerLayer;
        await gOverlap.layer.save();
        await gLowerOnly.layer.save();
      });

      final summary = await areaService.autoTagAllGrenades(map.id);
      expect(summary.matchedGrenades, 2);
      expect(summary.areaMatches['A包点'], 2);
      expect(summary.addedLinks, 2);
    });

    test('R50-G4 Bug#14 TagService.updateTag 修改非系统标签属性时推进 updatedAt 且保持未编辑标志',
        () async {
      final dir = await Directory.systemTemp.createTemp('gh_r50_g4_bug14_ts_');
      final isar = await _openTestIsar(
        dir,
        'r50_g4_bug14_ts_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final oldTime = DateTime(2026, 1, 1);
      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      late Tag customTag;
      late Grenade gImported;
      late Grenade gLocalEdited;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        customTag = Tag(
          tagUuid: 'custom-rename-ts-uuid',
          name: '原始自定义',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          isSystem: false,
          mapId: map.id,
          updated: oldTime,
        );
        await isar.tags.put(customTag);
        gImported = Grenade(
          title: '导入未编辑道具',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
          created: oldTime,
          updated: oldTime,
          hasLocalEdits: false,
        );
        gLocalEdited = Grenade(
          title: '本地已编辑道具',
          type: GrenadeType.flash,
          xRatio: 0.5,
          yRatio: 0.5,
          created: oldTime,
          updated: oldTime,
          hasLocalEdits: true,
        );
        await isar.grenades.putAll([gImported, gLocalEdited]);
        await isar.grenadeTags.putAll([
          GrenadeTag(grenadeId: gImported.id, tagId: customTag.id),
          GrenadeTag(grenadeId: gLocalEdited.id, tagId: customTag.id),
        ]);
      });

      final tagService = TagService(isar);
      // 未修改名称/颜色/维度时不推进道具时间戳。
      await tagService.updateTag(customTag);
      expect((await isar.grenades.get(gImported.id))!.updatedAt, oldTime);

      customTag
        ..name = '改名后自定义'
        ..colorValue = 0xFFE91E63
        ..dimension = TagDimension.purpose;
      await tagService.updateTag(customTag);

      final updatedImported = (await isar.grenades.get(gImported.id))!;
      final updatedLocal = (await isar.grenades.get(gLocalEdited.id))!;
      expect(updatedImported.updatedAt.isAfter(oldTime), isTrue);
      expect(updatedImported.hasLocalEdits, isFalse);
      expect(updatedLocal.updatedAt.isAfter(oldTime), isTrue);
      expect(updatedLocal.hasLocalEdits, isTrue);
    });
  });

  group('R51 待生效设置目录同步回归', () {
    test('源目录无 settings.json 迁移后重启前改设置同步落盘，但目标目录不存在时安全跳过', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final prevDesktopOverride = SettingsService.debugIsDesktopOverride;
      SettingsService.debugIsDesktopOverride = true;
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r51_pending_sync_');
      final appSupportDir = Directory(p.join(rootDir.path, 'app_support'))
        ..createSync();
      final defaultDataDir = Directory(p.join(appSupportDir.path, 'data'));
      final targetDir = Directory(p.join(rootDir.path, 'target'));
      final missingDir = Directory(p.join(rootDir.path, 'missing_target'));
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async {
        if (call.method == 'getApplicationSupportDirectory') {
          return appSupportDir.path;
        }
        return rootDir.path;
      });
      addTearDown(() async {
        SettingsService.debugIsDesktopOverride = prevDesktopOverride;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final settings = SettingsService();
      await settings.init();
      expect(
        File(p.join(defaultDataDir.path, 'settings.json')).existsSync(),
        isFalse,
      );

      // 模拟首启源目录无 settings.json 时点击“立即迁移”，仅创建出目标目录
      await DesktopSettingsStorage.moveData(
        defaultDataDir.path,
        targetDir.path,
      );
      expect(targetDir.existsSync(), isTrue);
      final targetSettingsFile = File(p.join(targetDir.path, 'settings.json'));
      expect(targetSettingsFile.existsSync(), isFalse);

      await settings.setCustomDataPath(
        targetDir.path,
        syncPendingSettings: true,
      );
      await settings.setOverlayNavSpeed(4);
      await settings.setOverlayOpacity(0.65);

      expect(targetSettingsFile.existsSync(), isTrue);
      final synced =
          await DesktopSettingsStorage.loadSettingsFile(targetSettingsFile);
      expect(synced['overlay_nav_speed'], 4);
      expect(synced['overlay_opacity'], closeTo(0.65, 1e-9));

      // 模拟重启加载新目录，重启前修改的设置已生效且不丢失
      final restarted = SettingsService();
      await restarted.init();
      expect(restarted.getOverlayNavSpeed(), 4);
      expect(restarted.getOverlayOpacity(), closeTo(0.65, 1e-9));

      // 若切换为不迁移或目标目录不存在，修改设置均不得重建或误写入目标目录
      final noMigrateDir = Directory(p.join(rootDir.path, 'no_migrate'))
        ..createSync();
      await restarted.setCustomDataPath(
        noMigrateDir.path,
        syncPendingSettings: false,
      );
      await restarted.setOverlayNavSpeed(1);
      expect(
        File(p.join(noMigrateDir.path, 'settings.json')).existsSync(),
        isFalse,
      );

      await restarted.setCustomDataPath(
        missingDir.path,
        syncPendingSettings: true,
      );
      await restarted.setOverlayNavSpeed(2);
      expect(missingDir.existsSync(), isFalse);
      expect(
        File(p.join(missingDir.path, 'settings.json')).existsSync(),
        isFalse,
      );
    });
  });

  group('R53 标签区域归一化、落盘 trim、UUID 墓碑小写与内置区域优先认领', () {
    test('R53 判重归一化统一且 TagService/AreaService 写入名称 trim', () async {
      final dir = await Directory.systemTemp.createTemp('gh_r53_norm_trim_');
      final isar = await _openTestIsar(
        dir,
        'r53_norm_trim_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      late GameMap map;
      late MapLayer layerA;
      late MapLayer layerB;
      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        layerB = MapLayer(name: 'Upper', assetPath: '', sortOrder: 1);
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([layerA, layerB]);
        map.layers.addAll([layerA, layerB]);
        await map.layers.save();
      });

      expect(
        normalizeTagName('\u3000Ａ１  Mid\u3000\tDoor '),
        'a1 mid door',
      );
      expect(
        buildSystemTagKey(TagDimension.area, '  Ｍｉｄ\u3000\u3000Ｄｏｏｒ '),
        '${TagDimension.area}|mid door',
      );
      expect(
        TagUuidService.buildSystemTagUuid(
          mapName: 'Mirage',
          dimension: TagDimension.area,
          tagName: '  Ａ１\u3000',
        ),
        TagUuidService.buildSystemTagUuid(
          mapName: 'Mirage',
          dimension: TagDimension.area,
          tagName: 'a1',
        ),
      );

      final tagService = TagService(isar);
      final areaService = AreaService(isar);
      const strokes =
          '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.3,"y":0.1},{"x":0.3,"y":0.3}]}]';

      final t1 = await tagService.createTag(
        map.id,
        '  A1 烟雾  ',
        0xFF2196F3,
      );
      expect(t1.name, 'A1 烟雾');
      expect((await isar.tags.get(t1.id))!.name, 'A1 烟雾');
      await expectLater(
        tagService.createTag(map.id, '  ａ１\u3000\u3000烟雾 ', 0xFF2196F3),
        throwsStateError,
      );

      final t2 = await tagService.createTag(
        map.id,
        'B2 闪光',
        0xFF2196F3,
      );
      t2.name = '  B2 闪光点  ';
      await tagService.updateTag(t2);
      expect(t2.name, 'B2 闪光点');
      expect((await isar.tags.get(t2.id))!.name, 'B2 闪光点');
      t2.name = '  ａ１  烟雾 ';
      await expectLater(tagService.updateTag(t2), throwsStateError);

      final area1 = await areaService.createArea(
        name: '  Mid Door  ',
        colorValue: 0xFF4CAF50,
        strokes: strokes,
        mapId: map.id,
        layerId: layerA.id,
      );
      expect(area1.name, 'Mid Door');
      expect((await isar.mapAreas.get(area1.id))!.name, 'Mid Door');
      expect((await isar.tags.get(area1.tagId))!.name, 'Mid Door');
      await expectLater(
        areaService.createArea(
          name: 'ｍｉｄ\u3000\u3000ｄｏｏｒ',
          colorValue: 0xFF4CAF50,
          strokes: strokes,
          mapId: map.id,
          layerId: layerB.id,
        ),
        throwsStateError,
      );

      final multiAreas = await areaService.createMultiLayerAreas(
        name: '  Cat Walk  ',
        colorValue: 0xFF4CAF50,
        mapId: map.id,
        layers: [
          (layerId: layerA.id, strokes: strokes),
          (layerId: layerB.id, strokes: strokes),
        ],
      );
      expect(multiAreas, hasLength(2));
      for (final area in multiAreas) {
        expect(area.name, 'Cat Walk');
        expect((await isar.mapAreas.get(area.id))!.name, 'Cat Walk');
      }
      expect((await isar.tags.get(multiAreas.first.tagId))!.name, 'Cat Walk');
      await expectLater(
        areaService.createMultiLayerAreas(
          name: '  ｃａｔ\u3000ｗａｌｋ ',
          colorValue: 0xFF4CAF50,
          mapId: map.id,
          layers: [(layerId: layerA.id, strokes: strokes)],
        ),
        throwsStateError,
      );

      final savedMulti = await areaService.saveTagBoundMultiLayerAreas(
        mapId: map.id,
        tagId: multiAreas.first.tagId,
        name: '  Cat  Walk  V2  ',
        colorValue: 0xFF4CAF50,
        emptyLayerIds: const [],
        activeLayers: [
          (layerId: layerA.id, strokes: strokes),
          (layerId: layerB.id, strokes: strokes),
        ],
      );
      expect(savedMulti, isNotNull);
      expect(
        (await isar.tags.get(multiAreas.first.tagId))!.name,
        'Cat  Walk  V2',
      );
      for (final list in savedMulti!.areasByLayerId.values) {
        expect(list.single.name, 'Cat  Walk  V2');
      }
      await expectLater(
        areaService.saveTagBoundMultiLayerAreas(
          mapId: map.id,
          tagId: multiAreas.first.tagId,
          name: 'ｍｉｄ\u3000ｄｏｏｒ',
          colorValue: 0xFF4CAF50,
          emptyLayerIds: const [],
          activeLayers: [(layerId: layerA.id, strokes: strokes)],
        ),
        throwsStateError,
      );

      await areaService.updateArea(
        area: area1,
        name: '  Mid  Door  New  ',
        colorValue: 0xFF4CAF50,
        strokes: strokes,
        layerId: layerA.id,
      );
      expect(area1.name, 'Mid  Door  New');
      expect((await isar.mapAreas.get(area1.id))!.name, 'Mid  Door  New');
      expect((await isar.tags.get(area1.tagId))!.name, 'Mid  Door  New');
      await expectLater(
        areaService.updateArea(
          area: area1,
          name: 'ｃａｔ\u3000ｗａｌｋ\u3000ｖ２',
          colorValue: 0xFF4CAF50,
          strokes: strokes,
          layerId: layerA.id,
        ),
        throwsStateError,
      );
    });

    test('R53 墓碑与防复活黑名单构造、写入及清理统一小写 tagUuid', () async {
      final dir = await Directory.systemTemp.createTemp('gh_r53_uuid_lower_');
      final isar = await _openTestIsar(
        dir,
        'r53_uuid_lower_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      const upperUuidTag = 'ABCDEF01-1111-2222-3333-444455556666';
      const lowerUuidTag = 'abcdef01-1111-2222-3333-444455556666';
      const upperUuidArea = 'FEDCBA98-1111-2222-3333-444455556666';
      const lowerUuidArea = 'fedcba98-1111-2222-3333-444455556666';
      const upperUuidRestore = 'AAAABBBB-1111-2222-3333-444455556666';
      const lowerUuidRestore = 'aaaabbbb-1111-2222-3333-444455556666';

      late GameMap map;
      late MapLayer layerDefault;
      late Tag tagDel;
      late Tag areaTagDel;
      late Tag restoreTag;
      late MapArea areaDel;
      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layerDefault = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layerDefault);
        map.layers.add(layerDefault);
        await map.layers.save();

        tagDel = Tag(
          tagUuid: upperUuidTag,
          name: '系统区A',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
        );
        areaTagDel = Tag(
          tagUuid: upperUuidArea,
          name: '系统区B',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
        );
        restoreTag = Tag(
          tagUuid: upperUuidRestore,
          name: '系统区C',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
        );
        await isar.tags.putAll([tagDel, areaTagDel, restoreTag]);

        areaDel = MapArea(
          name: '系统区B',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.1},{"x":0.2,"y":0.2}]}]',
          mapId: map.id,
          layerId: layerDefault.id,
          tagId: areaTagDel.id,
          createdAt: DateTime.now(),
        );
        final areaTagLink = MapArea(
          name: '系统区A',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"isShape":true,"points":[{"x":0.3,"y":0.3},{"x":0.4,"y":0.3},{"x":0.4,"y":0.4}]}]',
          mapId: map.id,
          layerId: layerDefault.id,
          tagId: tagDel.id,
          createdAt: DateTime.now(),
        );
        await isar.mapAreas.putAll([areaDel, areaTagLink]);
      });

      final tagService = TagService(isar);
      final areaService = AreaService(isar);

      // 验证 deleteTag 与 deleteArea 写入的墓碑与黑名单均为小写 UUID。
      await tagService.deleteTag(tagDel.id);
      await areaService.deleteArea(areaDel, deleteTag: true);

      final prefs = await SharedPreferences.getInstance();
      final deletedTagPrefs = prefs.getStringList(
        'tag_service.deleted_system_tag_uuids.v1.${map.id}',
      );
      final deletedAreaPrefs = prefs.getStringList(
        'tag_service.deleted_builtin_area_keys.v1.${map.id}',
      );
      expect(deletedTagPrefs, containsAll([lowerUuidTag, lowerUuidArea]));
      expect(
        deletedAreaPrefs,
        containsAll(['$lowerUuidTag|default', '$lowerUuidArea|default']),
      );

      final tombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const {
          LanSyncEntityTombstoneType.tag,
          LanSyncEntityTombstoneType.area,
        },
      );
      final tagTombstoneA =
          tombstones['${LanSyncEntityTombstoneType.tag}|$lowerUuidTag'];
      final areaTombstoneA = tombstones[
          '${LanSyncEntityTombstoneType.area}|$lowerUuidTag|default'];
      final tagTombstoneB =
          tombstones['${LanSyncEntityTombstoneType.tag}|$lowerUuidArea'];
      final areaTombstoneB = tombstones[
          '${LanSyncEntityTombstoneType.area}|$lowerUuidArea|default'];
      expect(tagTombstoneA, isNotNull);
      expect(tagTombstoneA!.entityKey, lowerUuidTag);
      expect(tagTombstoneA.payload['tagUuid'], lowerUuidTag);
      expect(areaTombstoneA, isNotNull);
      expect(areaTombstoneA!.entityKey, '$lowerUuidTag|default');
      expect(areaTombstoneA.payload['tagUuid'], lowerUuidTag);
      expect(tagTombstoneB, isNotNull);
      expect(tagTombstoneB!.entityKey, lowerUuidArea);
      expect(tagTombstoneB.payload['tagUuid'], lowerUuidArea);
      expect(areaTombstoneB, isNotNull);
      expect(areaTombstoneB!.entityKey, '$lowerUuidArea|default');
      expect(areaTombstoneB.payload['tagUuid'], lowerUuidArea);

      // 预设小写墓碑与黑名单后，用大写 UUID 标签重建区域应能清理对应小写墓碑与黑名单。
      await SystemTagEnsurer(isar).markDeletedBuiltinAreaKey(
        map.id,
        lowerUuidRestore,
        'Default',
      );
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: lowerUuidRestore,
          mapName: 'Mirage',
          deletedAt: 1700000000000,
          payload: {'tagUuid': lowerUuidRestore},
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.area,
          entityKey: '$lowerUuidRestore|default',
          mapName: 'Mirage',
          deletedAt: 1700000000000,
          payload: {'tagUuid': lowerUuidRestore, 'layerName': 'Default'},
        ),
      ]);
      await areaService.createArea(
        name: '系统区C',
        colorValue: 0xFF4CAF50,
        strokes:
            '[{"isShape":true,"points":[{"x":0.5,"y":0.5},{"x":0.6,"y":0.5},{"x":0.6,"y":0.6}]}]',
        mapId: map.id,
        layerId: layerDefault.id,
        existingTagId: restoreTag.id,
      );
      final afterRestoreTombstones =
          await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const {
          LanSyncEntityTombstoneType.tag,
          LanSyncEntityTombstoneType.area,
        },
      );
      expect(
        afterRestoreTombstones
            .containsKey('${LanSyncEntityTombstoneType.tag}|$lowerUuidRestore'),
        isFalse,
      );
      expect(
        afterRestoreTombstones.containsKey(
          '${LanSyncEntityTombstoneType.area}|$lowerUuidRestore|default',
        ),
        isFalse,
      );
      final remainingBlacklist =
          await SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(map.id);
      expect(
        remainingBlacklist.contains('$lowerUuidRestore|default'),
        isFalse,
      );
    });

    test('R53 BuiltinAreaImporter 优先按 tagUuid 匹配自定义改名系统标签并去重预设名', () async {
      final dir = await Directory.systemTemp.createTemp('gh_r53_importer_');
      final isar = await _openTestIsar(
        dir,
        'r53_importer_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final mirageFloors = builtinAreaRegionPresets['mirage']!;
      final firstFloor = mirageFloors.entries.first;
      final firstPreset = firstFloor.value.first;
      var targetFloorAsset = firstPreset.floorKey ?? firstFloor.key;
      if (firstPreset.floorStrokesJson != null) {
        final decodedFloors =
            jsonDecode(firstPreset.floorStrokesJson!) as Map<String, dynamic>;
        targetFloorAsset = decodedFloors.keys.first;
      }

      final expectedUuid = TagUuidService.buildSystemTagUuid(
        mapName: 'Mirage',
        mapIconPath: 'assets/icons/mirage_icon.svg',
        dimension: TagDimension.area,
        tagName: firstPreset.name,
      );

      late GameMap mirage;
      late Tag renamedSysTag;
      await isar.writeTxn(() async {
        mirage = GameMap(
          name: 'Mirage',
          backgroundPath: 'assets/maps/mirage.svg',
          iconPath: 'assets/icons/mirage_icon.svg',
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

        // 自定义改名但保留系统 tagUuid（故意用大写测试大小写归一化匹配）。
        renamedSysTag = Tag(
          tagUuid: expectedUuid.toUpperCase(),
          name: '自定义改名预设区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: mirage.id,
        );
        await isar.tags.put(renamedSysTag);
      });

      final importer = BuiltinAreaImporter(isar);
      // 直接调用 importMissingAreasForMap 验证优先通过 normalizeTagUuid(expectedUuid) 认领。
      await importer.importMissingAreasForMap(mirage);
      final areas =
          await isar.mapAreas.filter().tagIdEqualTo(renamedSysTag.id).findAll();
      expect(areas, isNotEmpty);

      // 再调用 initializeForAllMaps 验证不会因改名而重复新建同名系统标签，且归一化去重生效。
      await importer.initializeForAllMaps();
      final areaTags = await isar.tags
          .filter()
          .mapIdEqualTo(mirage.id)
          .dimensionEqualTo(TagDimension.area)
          .findAll();
      final uuidHits = areaTags
          .where((t) =>
              normalizeTagUuid(t.tagUuid) == normalizeTagUuid(expectedUuid))
          .toList();
      expect(uuidHits, hasLength(1));
      expect(uuidHits.single.id, renamedSysTag.id);
      expect(uuidHits.single.tagUuid, expectedUuid);

      final presetNames = mapAreaPresets['mirage'] ?? const <String>[];
      final normalizedAreaTagNames =
          areaTags.map((t) => normalizeTagName(t.name)).toSet();
      expect(
        normalizedAreaTagNames.contains(normalizeTagName(firstPreset.name)),
        isFalse,
      );
      expect(areaTags.length, greaterThanOrEqualTo(presetNames.length));
    });
  });

  group('R54 HotkeyConfig.tryFromJson 修饰键白名单回归', () {
    test(
        'R54-D1 HotkeyConfig.tryFromJson 过滤普通按键 keyId 避免混入 modifiers，且同步保护 getHotkeys 与 decodeHotkeys',
        () async {
      // 1) 混入普通按键 keyA / space 与合法修饰键 alt / shiftLeft 时，仅保留合法修饰键
      final mixed = HotkeyConfig.tryFromJson({
        'keyId': LogicalKeyboardKey.keyG.keyId,
        'modifierIds': [
          LogicalKeyboardKey.keyA.keyId,
          LogicalKeyboardKey.alt.keyId,
          LogicalKeyboardKey.space.keyId,
          LogicalKeyboardKey.shiftLeft.keyId,
        ],
      });
      expect(mixed, isNotNull);
      expect(mixed!.key, LogicalKeyboardKey.keyG);
      expect(
        mixed.modifiers,
        equals({LogicalKeyboardKey.alt, LogicalKeyboardKey.shiftLeft}),
      );
      expect(mixed.toDisplayString(), 'Alt + Shift + G');

      // 2) modifierIds 全为普通按键时仅保留主键，未知 keyId 仍返回 null
      final onlyNonModifier = HotkeyConfig.tryFromJson({
        'keyId': LogicalKeyboardKey.keyK.keyId,
        'modifierIds': [LogicalKeyboardKey.keyA.keyId],
      });
      expect(onlyNonModifier, isNotNull);
      expect(onlyNonModifier!.key, LogicalKeyboardKey.keyK);
      expect(onlyNonModifier.modifiers, isEmpty);
      expect(
        HotkeyConfig.tryFromJson(const {
          'keyId': 0x00000067,
          'modifierIds': [0x88888888],
        }),
        isNull,
      );

      // 3) SettingsService.getHotkeys 与 OverlayInitConfig.decodeHotkeys 均应自动过滤普通按键修饰项
      TestWidgetsFlutterBinding.ensureInitialized();
      SettingsService.debugIsDesktopOverride = false;
      addTearDown(() {
        SettingsService.debugIsDesktopOverride = null;
      });
      final pollutedHotkeysJson = {
        HotkeyAction.toggleOverlay.name: {
          'keyId': LogicalKeyboardKey.keyH.keyId,
          'modifierIds': [
            LogicalKeyboardKey.keyA.keyId,
            LogicalKeyboardKey.control.keyId,
          ],
        },
      };
      SharedPreferences.setMockInitialValues({
        'desktop_hotkeys': jsonEncode(pollutedHotkeysJson),
      });
      final settings = SettingsService();
      await settings.init();
      final loaded = settings.getHotkeys();
      expect(loaded[HotkeyAction.toggleOverlay]?.key, LogicalKeyboardKey.keyH);
      expect(
        loaded[HotkeyAction.toggleOverlay]?.modifiers,
        equals({LogicalKeyboardKey.control}),
      );

      final decoded = OverlayInitConfig.decodeHotkeys(pollutedHotkeysJson);
      expect(decoded[HotkeyAction.toggleOverlay]?.key, LogicalKeyboardKey.keyH);
      expect(
        decoded[HotkeyAction.toggleOverlay]?.modifiers,
        equals({LogicalKeyboardKey.control}),
      );
    });
  });

  group('Goal R3 标签与内置区域墓碑单调递增时间戳回归', () {
    test('R3-4: TagService.deleteTag 与 updateTag 为时钟偏快实体写入严格单调递增的 tag/area 墓碑',
        () async {
      SharedPreferences.setMockInitialValues({});
      late Directory dir;
      late Isar isar;
      await _initIsarCoreForTest();
      dir = await Directory.systemTemp.createTemp('gh_r3_tag_mono_');
      isar = await _openTestIsar(
        dir,
        'r3_tag_mono_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final futureT = DateTime.now().add(const Duration(seconds: 60));
      final olderExistingMs = futureT.millisecondsSinceEpoch + 5000;
      late GameMap map;
      late MapLayer layer;
      late Tag delTag;
      late Tag sysAreaTag;
      late MapArea delArea;
      late MapArea demoteArea;

      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();

        delTag = Tag(
          tagUuid: 'r3-fast-del-tag',
          name: '未来待删区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: futureT,
        );
        sysAreaTag = Tag(
          tagUuid: TagUuidService.buildSystemTagUuid(
            mapName: map.name,
            mapIconPath: map.iconPath,
            dimension: TagDimension.area,
            tagName: 'A点',
          ),
          name: 'A点',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
          updated: futureT,
        );
        await isar.tags.putAll([delTag, sysAreaTag]);
        delArea = MapArea(
          name: delTag.name,
          colorValue: delTag.colorValue,
          strokes: '[]',
          mapId: map.id,
          layerId: layer.id,
          tagId: delTag.id,
          createdAt: futureT,
          updated: futureT.add(const Duration(seconds: 10)),
        );
        demoteArea = MapArea(
          name: sysAreaTag.name,
          colorValue: sysAreaTag.colorValue,
          strokes: '[]',
          mapId: map.id,
          layerId: layer.id,
          tagId: sysAreaTag.id,
          createdAt: futureT,
          updated: futureT.add(const Duration(seconds: 20)),
        );
        await isar.mapAreas.putAll([delArea, demoteArea]);
      });

      final tagService = TagService(isar);
      // 预置既有旧墓碑，验证会推高至 strict max + 1
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'r3-fast-del-tag',
          mapName: 'Mirage',
          deletedAt: olderExistingMs,
        ),
      ]);

      await tagService.deleteTag(delTag.id, deleteRelatedAreas: true);
      final afterDelete = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [
          LanSyncEntityTombstoneType.tag,
          LanSyncEntityTombstoneType.area,
        ],
        mapKeys: const ['Mirage'],
      );
      final delTagTomb = afterDelete.values.firstWhere(
        (e) =>
            e.entityType == LanSyncEntityTombstoneType.tag &&
            e.entityKey == 'r3-fast-del-tag',
      );
      final delAreaTomb = afterDelete.values.firstWhere(
        (e) =>
            e.entityType == LanSyncEntityTombstoneType.area &&
            e.entityKey == 'r3-fast-del-tag|default',
      );
      expect(delTagTomb.deletedAt, greaterThan(olderExistingMs));
      expect(
        delAreaTomb.deletedAt,
        greaterThan(delArea.updatedAt.millisecondsSinceEpoch),
      );

      final oldSysUuid = normalizeTagUuid(sysAreaTag.tagUuid);
      sysAreaTag
        ..name = '改名降维标'
        ..dimension = TagDimension.custom;
      await tagService.updateTag(sysAreaTag);

      final afterUpdate = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [
          LanSyncEntityTombstoneType.tag,
          LanSyncEntityTombstoneType.area,
        ],
        mapKeys: const ['Mirage'],
      );
      final demoteTagTomb = afterUpdate.values.firstWhere(
        (e) =>
            e.entityType == LanSyncEntityTombstoneType.tag &&
            e.entityKey == oldSysUuid,
      );
      final demoteAreaTomb = afterUpdate.values.firstWhere(
        (e) =>
            e.entityType == LanSyncEntityTombstoneType.area &&
            e.entityKey == '$oldSysUuid|default',
      );
      expect(
        demoteTagTomb.deletedAt,
        greaterThan(demoteArea.updatedAt.millisecondsSinceEpoch),
      );
      expect(
        demoteAreaTomb.deletedAt,
        greaterThan(demoteArea.updatedAt.millisecondsSinceEpoch),
      );
    });

    test(
        'R3-5: BuiltinAreaImporter 强制重导入时推高系统区域标签与默认区域 updatedAt 超过未来删除墓碑并清除墓碑',
        () async {
      SharedPreferences.setMockInitialValues({});
      late Directory dir;
      late Isar isar;
      await _initIsarCoreForTest();
      dir = await Directory.systemTemp.createTemp('gh_r3_builtin_reimport_');
      isar = await _openTestIsar(
        dir,
        'r3_builtin_reimport_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final presetByFloor = builtinAreaRegionPresets['mirage'] ??
          const <String, List<BuiltinAreaPreset>>{};
      final mergedPresets =
          presetByFloor['_merged'] ?? const <BuiltinAreaPreset>[];
      final firstPreset = mergedPresets.first;
      final floorFileName = firstPreset.floorKey!;
      late GameMap map;
      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(
          name: 'Default',
          assetPath: floorFileName,
          sortOrder: 0,
        );
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();
      });

      final expectedUuid = normalizeTagUuid(
        TagUuidService.buildSystemTagUuid(
          mapName: map.name,
          mapIconPath: map.iconPath,
          dimension: TagDimension.area,
          tagName: firstPreset.name,
        ),
      );
      final areaKey = buildAreaTombstoneKey(
        tagUuid: expectedUuid,
        layerName: 'Default',
      );
      final futureDeletedAtMs = DateTime.now()
          .add(const Duration(seconds: 90))
          .millisecondsSinceEpoch;
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: expectedUuid,
          mapName: 'Mirage',
          deletedAt: futureDeletedAtMs,
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.area,
          entityKey: areaKey,
          mapName: 'Mirage',
          deletedAt: futureDeletedAtMs,
        ),
      ]);

      final importer = BuiltinAreaImporter(isar);
      await importer.initializeForAllMaps(forceOverwrite: true);

      final restoredTag = await isar.tags
          .filter()
          .mapIdEqualTo(map.id)
          .and()
          .tagUuidEqualTo(expectedUuid)
          .findFirst();
      expect(restoredTag, isNotNull);
      expect(
        restoredTag!.updatedAt.millisecondsSinceEpoch,
        greaterThan(futureDeletedAtMs),
      );

      final restoredArea = await isar.mapAreas
          .filter()
          .mapIdEqualTo(map.id)
          .and()
          .tagIdEqualTo(restoredTag.id)
          .findFirst();
      expect(restoredArea, isNotNull);
      expect(
        restoredArea!.updatedAt.millisecondsSinceEpoch,
        greaterThan(futureDeletedAtMs),
      );

      final remainingTombstones =
          await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [
          LanSyncEntityTombstoneType.tag,
          LanSyncEntityTombstoneType.area,
        ],
        entityKeys: [expectedUuid, areaKey],
        mapKeys: const ['Mirage'],
      );
      expect(remainingTombstones, isEmpty);
    });
  });

  group('Goal R4 区域与系统标签墓碑单调递增回归', () {
    test(
        'R4-1 & R4-6: resolveMonotonicEntityTimestampMs 与 SystemTagEnsurer 推高系统标签 updatedAt 并按 cutoff 清理墓碑',
        () async {
      SharedPreferences.setMockInitialValues({});
      await _initIsarCoreForTest();
      final dir = await Directory.systemTemp.createTemp('gh_r4_1_6_sys_');
      final isar = await _openTestIsar(
        dir,
        'r4_1_6_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      late GameMap map;
      await isar.writeTxn(() async {
        map = GameMap(
          name: 'Mirage',
          backgroundPath: 'assets/maps/mirage.png',
          iconPath: 'assets/icons/mirage.svg',
        );
        await isar.gameMaps.put(map);
      });

      final expectedUuid = normalizeTagUuid(
        TagUuidService.buildSystemTagUuid(
          mapName: 'Mirage',
          mapIconPath: 'assets/icons/mirage.svg',
          dimension: TagDimension.role,
          tagName: commonSystemTags[TagDimension.role]![0],
        ),
      );
      final expectedCtUuid = normalizeTagUuid(
        TagUuidService.buildSystemTagUuid(
          mapName: 'Mirage',
          mapIconPath: 'assets/icons/mirage.svg',
          dimension: TagDimension.role,
          tagName: commonSystemTags[TagDimension.role]![1],
        ),
      );
      final staleDeletedAt = DateTime.now()
          .add(const Duration(seconds: 90))
          .millisecondsSinceEpoch;
      final newerCtTombstoneAt = staleDeletedAt + 50000;

      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: expectedUuid,
          mapName: 'Mirage',
          deletedAt: staleDeletedAt,
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: expectedCtUuid,
          mapName: 'Mirage',
          deletedAt: newerCtTombstoneAt,
        ),
      ]);

      final resolvedMs =
          await LanSyncLocalStore().resolveMonotonicEntityTimestampMs(
        candidateMs: DateTime.now().millisecondsSinceEpoch,
        mapName: 'Mirage',
        strictlyAfterMs: [staleDeletedAt - 10],
        entityTypes: const [LanSyncEntityTombstoneType.tag],
        entityKeys: [expectedUuid],
      );
      expect(resolvedMs, greaterThan(staleDeletedAt));

      await SystemTagEnsurer(isar).ensureForMap(map);

      final tags = await isar.tags.filter().mapIdEqualTo(map.id).findAll();
      final tTag =
          tags.firstWhere((t) => normalizeTagUuid(t.tagUuid) == expectedUuid);
      expect(
          tTag.updatedAt.millisecondsSinceEpoch, greaterThan(staleDeletedAt));

      final remainingT = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.tag],
        entityKeys: [expectedUuid],
        mapKeys: const ['Mirage'],
      );
      expect(remainingT, isEmpty);

      final remainingCt = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.tag],
        entityKeys: [expectedCtUuid],
        mapKeys: const ['Mirage'],
      );
      expect(remainingCt, isEmpty);
    });

    test('R4-3: AreaService 全链路写入严格单调递增墓碑且处理同名 Default 楼层防误删及全局恢复清理', () async {
      SharedPreferences.setMockInitialValues({});
      await _initIsarCoreForTest();
      final dir = await Directory.systemTemp.createTemp('gh_r4_3_area_');
      final isar = await _openTestIsar(
        dir,
        'r4_3_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final futureUpdatedAt = DateTime.now().add(const Duration(seconds: 90));
      final futureMs = futureUpdatedAt.millisecondsSinceEpoch;
      late GameMap map;
      late MapLayer defaultLayer;
      late MapLayer bLayer;
      late Tag tag;
      late MapArea globalArea;
      late MapArea delArea;

      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        defaultLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        bLayer = MapLayer(name: 'B层', assetPath: '', sortOrder: 1);
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([defaultLayer, bLayer]);
        map.layers.addAll([defaultLayer, bLayer]);
        await map.layers.save();
        defaultLayer.map.value = map;
        bLayer.map.value = map;
        await defaultLayer.map.save();
        await bLayer.map.save();

        tag = Tag(
          tagUuid: 'r4-3-tag-uuid',
          name: '中路区域',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: futureUpdatedAt,
        );
        await isar.tags.put(tag);

        globalArea = MapArea(
          name: '中路区域',
          colorValue: 0xFF4CAF50,
          strokes: '[[[0.1,0.1],[0.2,0.2]]]',
          mapId: map.id,
          layerId: null,
          tagId: tag.id,
          createdAt: futureUpdatedAt,
          updated: futureUpdatedAt,
        );
        delArea = MapArea(
          name: '删除专用区域',
          colorValue: 0xFFFF9800,
          strokes: '[[[0.3,0.3],[0.4,0.4]]]',
          mapId: map.id,
          layerId: bLayer.id,
          tagId: 0,
          createdAt: futureUpdatedAt,
          updated: futureUpdatedAt,
        );
        final delTag = Tag(
          tagUuid: 'r4-3-del-tag',
          name: '删除专用区域',
          colorValue: 0xFFFF9800,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: futureUpdatedAt,
        );
        await isar.tags.put(delTag);
        delArea.tagId = delTag.id;
        await isar.mapAreas.putAll([globalArea, delArea]);
      });

      final service = AreaService(isar);
      // 1) 从全局区域(layerId == null -> Default)迁移到同名具体 Default 楼层时，不应误写 Default 层离开墓碑
      final saveResult = await service.saveTagBoundMultiLayerAreas(
        mapId: map.id,
        tagId: tag.id,
        name: '中路区域',
        colorValue: 0xFF4CAF50,
        emptyLayerIds: const [],
        activeLayers: [
          (layerId: defaultLayer.id, strokes: '[[[0.1,0.1],[0.2,0.2]]]'),
        ],
      );
      expect(saveResult, isNotNull);
      final defaultAreaKey = buildAreaTombstoneKey(
        tagUuid: 'r4-3-tag-uuid',
        layerName: 'Default',
      );
      final accidentalDefaultTomb =
          await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.area],
        entityKeys: [defaultAreaKey],
        mapKeys: const ['Mirage'],
      );
      expect(accidentalDefaultTomb, isEmpty);

      // 2) updateArea 移动到 B层，离开 Default 层产生 > futureMs 墓碑，随后再移回全局(layerId == null)并清理旧墓碑
      final migratedDefaultArea =
          saveResult!.areasByLayerId[defaultLayer.id]!.single;
      await service.updateArea(
        area: migratedDefaultArea,
        name: '中路区域',
        colorValue: 0xFF4CAF50,
        strokes: '[[[0.1,0.1],[0.2,0.2]]]',
        layerId: bLayer.id,
      );
      final leftDefaultTomb = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.area],
        entityKeys: [defaultAreaKey],
        mapKeys: const ['Mirage'],
      );
      expect(leftDefaultTomb.values.single.deletedAt, greaterThan(futureMs));
      final staleDefaultDeletedAt = leftDefaultTomb.values.single.deletedAt;

      await service.updateArea(
        area: migratedDefaultArea,
        name: '中路区域',
        colorValue: 0xFF4CAF50,
        strokes: '[[[0.1,0.1],[0.2,0.2]]]',
        layerId: null,
      );
      expect(
        migratedDefaultArea.updatedAt.millisecondsSinceEpoch,
        greaterThan(staleDefaultDeletedAt),
      );
      final clearedDefaultTomb = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.area],
        entityKeys: [defaultAreaKey],
        mapKeys: const ['Mirage'],
      );
      expect(clearedDefaultTomb, isEmpty);

      // 3) deleteArea 对存在更晚已有墓碑和未来 updatedAt 的区域写入严格递增墓碑
      final delAreaKey = buildAreaTombstoneKey(
        tagUuid: 'r4-3-del-tag',
        layerName: 'B层',
      );
      final preStaleDelMs = futureMs + 8000;
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.area,
          entityKey: delAreaKey,
          mapName: 'Mirage',
          deletedAt: preStaleDelMs,
        ),
      ]);
      await service.deleteArea(delArea);
      final afterDelTomb = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.area],
        entityKeys: [delAreaKey],
        mapKeys: const ['Mirage'],
      );
      expect(
        afterDelTomb.values.single.deletedAt,
        greaterThan(preStaleDelMs),
      );
    });

    test('R4-7a: BuiltinAreaImporter 强制重导入对齐非预设楼层系统区域时推高 updatedAt 超过未来墓碑并清理墓碑',
        () async {
      SharedPreferences.setMockInitialValues({});
      await _initIsarCoreForTest();
      final dir = await Directory.systemTemp.createTemp('gh_r4_7a_nonpreset_');
      final isar = await _openTestIsar(
        dir,
        'r4_7a_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final presetNames = mapAreaPresets['mirage']!;
      final firstName = presetNames.first;
      late GameMap map;
      late MapLayer customFloor;
      late Tag sysTag;
      late MapArea nonPresetArea;

      await isar.writeTxn(() async {
        map = GameMap(
          name: 'Mirage',
          backgroundPath: 'assets/maps/mirage.png',
          iconPath: 'assets/icons/mirage.svg',
        );
        customFloor = MapLayer(
          name: '自定义楼层',
          assetPath: 'custom_floor.png',
          sortOrder: 9,
        );
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(customFloor);
        map.layers.add(customFloor);
        await map.layers.save();
        customFloor.map.value = map;
        await customFloor.map.save();

        sysTag = Tag(
          tagUuid: TagUuidService.buildSystemTagUuid(
            mapName: 'Mirage',
            mapIconPath: 'assets/icons/mirage.svg',
            dimension: TagDimension.area,
            tagName: firstName,
          ),
          name: firstName,
          colorValue: 0xFF123456,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
        );
        await isar.tags.put(sysTag);

        nonPresetArea = MapArea(
          name: firstName,
          colorValue: 0xFF123456,
          strokes: '[[[0.1,0.1],[0.2,0.2]]]',
          mapId: map.id,
          layerId: customFloor.id,
          tagId: sysTag.id,
          createdAt: DateTime.now(),
        );
        await isar.mapAreas.put(nonPresetArea);
      });

      final sysUuid = normalizeTagUuid(sysTag.tagUuid);
      final customAreaKey = buildAreaTombstoneKey(
        tagUuid: sysUuid,
        layerName: '自定义楼层',
      );
      final futureMs = DateTime.now()
          .add(const Duration(seconds: 90))
          .millisecondsSinceEpoch;
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.area,
          entityKey: customAreaKey,
          mapName: 'Mirage',
          deletedAt: futureMs,
        ),
      ]);

      await BuiltinAreaImporter(isar)
          .initializeForAllMaps(forceOverwrite: true);

      final refreshed = await isar.mapAreas.get(nonPresetArea.id);
      expect(refreshed, isNotNull);
      expect(
          refreshed!.updatedAt.millisecondsSinceEpoch, greaterThan(futureMs));
      final leftTomb = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.area],
        entityKeys: [customAreaKey],
        mapKeys: const ['Mirage'],
      );
      expect(leftTomb, isEmpty);
    });
  });

  group('Goal R5 标签区域道具写回单调与删图关库防护回归', () {
    test(
      'R5-2: updateTag、道具标签与媒体清理、AreaService兄弟区域同步均保持单调递增且清残余墓碑',
      () async {
        SharedPreferences.setMockInitialValues({});
        final dir = await Directory.systemTemp.createTemp('gh_r5_2_mono_');
        final isar = await _openTestIsar(dir, 'r5_2_mono');
        addTearDown(() async {
          if (isar.isOpen) await isar.close();
          if (await dir.exists()) await dir.delete(recursive: true);
        });

        final futureBase = DateTime.now().add(const Duration(seconds: 90));
        final futureMs = futureBase.millisecondsSinceEpoch;
        final tombMs = futureMs + 5000;
        final siblingFuture =
            DateTime.fromMillisecondsSinceEpoch(futureMs + 8000);

        late GameMap map;
        late MapLayer layerA;
        late MapLayer layerB;
        late Tag customTag;
        late Tag areaTag;
        late Tag secondTag;
        late MapArea areaA;
        late MapArea areaB;
        late Grenade grenade;
        late GrenadeStep step;
        late StepMedia media;
        late ImpactGroup impactGroup;

        await isar.writeTxn(() async {
          map = GameMap(name: 'Mirage', backgroundPath: '');
          layerA = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
          layerB = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
          await isar.gameMaps.put(map);
          await isar.mapLayers.putAll([layerA, layerB]);
          layerA.map.value = map;
          layerB.map.value = map;
          await layerA.map.save();
          await layerB.map.save();
          map.layers.addAll([layerA, layerB]);
          await map.layers.save();

          customTag = Tag(
            tagUuid: 'r5-2-custom-uuid',
            name: 'R5Custom',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.custom,
            mapId: map.id,
            updated: futureBase,
          );
          secondTag = Tag(
            tagUuid: 'r5-2-second-uuid',
            name: 'R5Second',
            colorValue: 0xFF009688,
            dimension: TagDimension.custom,
            mapId: map.id,
            updated: futureBase,
          );
          areaTag = Tag(
            tagUuid: 'r5-2-area-uuid',
            name: 'R5AreaTag',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.area,
            mapId: map.id,
            updated: futureBase,
          );
          await isar.tags.putAll([customTag, secondTag, areaTag]);

          areaA = MapArea(
            name: 'R5AreaTag',
            colorValue: 0xFF2196F3,
            strokes:
                '[{"points":[[0.1,0.1],[0.5,0.1],[0.5,0.5],[0.1,0.5]],"isShape":true}]',
            mapId: map.id,
            layerId: layerA.id,
            tagId: areaTag.id,
            createdAt: futureBase,
            updated: futureBase,
          );
          areaB = MapArea(
            name: 'R5AreaTag',
            colorValue: 0xFF2196F3,
            strokes: '[{"points":[{"x":0.2,"y":0.2}]}]',
            mapId: map.id,
            layerId: layerB.id,
            tagId: areaTag.id,
            createdAt: futureBase,
            updated: siblingFuture,
          );
          await isar.mapAreas.putAll([areaA, areaB]);

          impactGroup = ImpactGroup(
            name: 'R5Group',
            type: GrenadeType.smoke,
            impactXRatio: 0.25,
            impactYRatio: 0.25,
            layerId: layerA.id,
            updated: futureBase,
          );
          await isar.impactGroups.put(impactGroup);

          grenade = Grenade(
            title: 'R5Grenade',
            type: GrenadeType.smoke,
            team: TeamType.all,
            xRatio: 0.25,
            yRatio: 0.25,
            updated: futureBase,
          )
            ..impactXRatio = 0.25
            ..impactYRatio = 0.25
            ..impactGroupId = impactGroup.id;
          await isar.grenades.put(grenade);
          grenade.layer.value = layerA;
          await grenade.layer.save();

          step = GrenadeStep(
            stepIndex: 0,
            title: 'Step1',
            description: 'desc',
          );
          await isar.grenadeSteps.put(step);
          step.grenade.value = grenade;
          await step.grenade.save();
          grenade.steps.add(step);
          await grenade.steps.save();

          media = StepMedia(localPath: '', type: MediaType.image);
          await isar.stepMedias.put(media);
          media.step.value = step;
          await media.step.save();
          step.medias.add(media);
          await step.medias.save();
        });

        // 预设残留标签旧墓碑，验证非降级 updateTag 单调推进并清理旧墓碑
        await LanSyncLocalStore().upsertEntityTombstones([
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: customTag.tagUuid,
            mapName: 'Mirage',
            deletedAt: tombMs,
          ),
        ]);

        final tagService = TagService(isar);
        customTag.name = 'R5CustomRenamed';
        await tagService.updateTag(customTag);
        final updatedCustomTag = await isar.tags.get(customTag.id);
        expect(
          updatedCustomTag!.updatedAt.millisecondsSinceEpoch,
          greaterThan(tombMs),
        );
        final remainingCustomTomb =
            await LanSyncLocalStore().loadEntityTombstones(
          entityTypes: const [LanSyncEntityTombstoneType.tag],
          entityKeys: [customTag.tagUuid],
          mapKeys: const ['Mirage'],
        );
        expect(remainingCustomTomb, isEmpty);

        // 验证道具关联写回（addTag / setTags / removeTag）及媒体清理均严格单调递增
        var prevGrenadeMs = (await isar.grenades.get(grenade.id))!
            .updatedAt
            .millisecondsSinceEpoch;
        await tagService.addTagToGrenade(grenade.id, secondTag.id);
        final afterAddMs = (await isar.grenades.get(grenade.id))!
            .updatedAt
            .millisecondsSinceEpoch;
        expect(afterAddMs, greaterThan(prevGrenadeMs));
        prevGrenadeMs = afterAddMs;

        await tagService.setGrenadeTags(
          grenade.id,
          {customTag.id, secondTag.id},
        );
        final afterSetMs = (await isar.grenades.get(grenade.id))!
            .updatedAt
            .millisecondsSinceEpoch;
        expect(afterSetMs, greaterThan(prevGrenadeMs));
        prevGrenadeMs = afterSetMs;

        await tagService.removeTagFromGrenade(grenade.id, secondTag.id);
        final afterRemoveMs = (await isar.grenades.get(grenade.id))!
            .updatedAt
            .millisecondsSinceEpoch;
        expect(afterRemoveMs, greaterThan(prevGrenadeMs));
        prevGrenadeMs = afterRemoveMs;

        final cleanupDelegate = MediaCleanupDelegate(isar);
        await cleanupDelegate.deleteStepMedia(media);
        final afterMediaMs = (await isar.grenades.get(grenade.id))!
            .updatedAt
            .millisecondsSinceEpoch;
        expect(afterMediaMs, greaterThan(prevGrenadeMs));
        prevGrenadeMs = afterMediaMs;

        await cleanupDelegate.deleteStep(step);
        final afterStepMs = (await isar.grenades.get(grenade.id))!
            .updatedAt
            .millisecondsSinceEpoch;
        expect(afterStepMs, greaterThan(prevGrenadeMs));
        prevGrenadeMs = afterStepMs;

        await cleanupDelegate.deleteImpactGroup(impactGroup);
        final afterGroupMs = (await isar.grenades.get(grenade.id))!
            .updatedAt
            .millisecondsSinceEpoch;
        expect(afterGroupMs, greaterThan(prevGrenadeMs));
        prevGrenadeMs = afterGroupMs;

        // AreaService.updateArea 与 syncAreaTag 对兄弟区域与道具时间戳均严格大于此前最晚兄弟区域
        final areaService = AreaService(isar);
        await areaService.updateArea(
          area: areaA,
          name: 'R5AreaTagUpdated',
          colorValue: 0xFFE91E63,
          strokes: areaA.strokes,
        );
        final refreshedAreaB = await isar.mapAreas.get(areaB.id);
        expect(
          refreshedAreaB!.updatedAt.millisecondsSinceEpoch,
          greaterThan(siblingFuture.millisecondsSinceEpoch),
        );

        await areaService.syncAreaTag(areaA);
        final afterSyncGrenadeMs = (await isar.grenades.get(grenade.id))!
            .updatedAt
            .millisecondsSinceEpoch;
        expect(afterSyncGrenadeMs, greaterThan(prevGrenadeMs));
      },
    );

    test(
      'R5-3: MapManagementService 在关库前、关库中与并发删图场景安全返回且无未捕获 IsarError',
      () async {
        SharedPreferences.setMockInitialValues({});
        final dir = await Directory.systemTemp.createTemp('gh_r5_3_del_map_');
        final realIsar = await _openTestIsar(dir, 'r5_3_del_map');
        addTearDown(() async {
          if (realIsar.isOpen) await realIsar.close();
          if (await dir.exists()) await dir.delete(recursive: true);
        });

        late GameMap customMapA;
        late GameMap customMapB;
        await realIsar.writeTxn(() async {
          customMapA = GameMap(
            name: 'R5CustomA',
            backgroundPath: p.join(dir.path, 'a.png'),
          );
          customMapB = GameMap(
            name: 'R5CustomB',
            backgroundPath: p.join(dir.path, 'b.png'),
          );
          await realIsar.gameMaps.putAll([customMapA, customMapB]);
        });

        // 并发先移除 customMapA，不应再被计入删除数
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.delete(customMapA.id);
        });
        expect(
          await MapManagementService(realIsar).deleteCustomMaps([customMapA]),
          0,
        );

        // 删除途中关库触发 IsarLifecycleGuards 安全吞掉并停止后续删除
        final closingProxy = _SettingsGateWriteTxnIsar(
          realIsar,
          onWriteTxn: () async {
            if (realIsar.isOpen) await realIsar.close();
          },
        );
        expect(
          await MapManagementService(closingProxy)
              .deleteCustomMaps([customMapB]),
          0,
        );
        // 已关库状态下再次调用同样安全返回 0
        expect(
          await MapManagementService(realIsar).deleteCustomMaps([customMapB]),
          0,
        );
      },
    );
  });

  group('Goal R10 系统区域改名降级内置区域黑名单测试', () {
    test(
      'R10-1b: TagService.updateTag 与 AreaService.updateArea 改名降级系统区域时均成对写入 deletedBuiltinAreaKeys',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir = await Directory.systemTemp.createTemp('gh_r10_1b_');
        final isar = await _openTestIsar(tempDir, 'r10_1b');
        addTearDown(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        late GameMap map;
        late MapLayer layer;
        await isar.writeTxn(() async {
          map = GameMap(name: 'Mirage', backgroundPath: '');
          layer = MapLayer(
            name: 'Default',
            assetPath: 'assets/maps/mirage.png',
            sortOrder: 0,
          );
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          layer.map.value = map;
          await layer.map.save();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);

        final sysAreasTags = await isar.tags
            .filter()
            .mapIdEqualTo(map.id)
            .and()
            .dimensionEqualTo(TagDimension.area)
            .and()
            .isSystemEqualTo(true)
            .findAll();
        expect(sysAreasTags.length, greaterThanOrEqualTo(2));

        // 1) TagService.updateTag 将第一个系统区域改名降级为自定义区域标签
        final tag1 = sysAreasTags[0];
        final oldUuid1 = tag1.tagUuid.trim().toLowerCase();
        tag1.name = '${tag1.name}_R10改名1';
        await TagService(isar).updateTag(tag1);

        // 2) AreaService.updateArea 将第二个系统区域改名降级为自定义区域标签
        final tag2 = sysAreasTags[1];
        final oldUuid2 = tag2.tagUuid.trim().toLowerCase();
        final area2 = await isar.mapAreas
            .filter()
            .mapIdEqualTo(map.id)
            .and()
            .tagIdEqualTo(tag2.id)
            .findFirst();
        expect(area2, isNotNull);
        await AreaService(isar).updateArea(
          area: area2!,
          name: '${tag2.name}_R10改名2',
          colorValue: area2.colorValue,
          strokes: area2.strokes,
          layerId: area2.layerId,
        );

        final deletedAreaKeys =
            await SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(map.id);
        expect(deletedAreaKeys, contains('$oldUuid1|default'));
        expect(deletedAreaKeys, contains('$oldUuid2|default'));
      },
    );
  });

  group('双层地图 F1 同时显示 F2 底图设置与 UI 开关测试', () {
    test('SettingsService 默认关闭双层叠显并支持持久化读写', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SettingsService.debugIsDesktopOverride = false;
      addTearDown(() {
        SettingsService.debugIsDesktopOverride = null;
      });
      SharedPreferences.setMockInitialValues({});
      final service = SettingsService();
      await service.init();
      expect(service.getShowUpperFloorOnLower(), isFalse);

      await service.setShowUpperFloorOnLower(true);
      expect(service.getShowUpperFloorOnLower(), isTrue);

      final reloaded = SettingsService();
      await reloaded.init();
      expect(reloaded.getShowUpperFloorOnLower(), isTrue);
    });

    testWidgets('MapDisplaySection 渲染双层地图叠显开关并响应切换', (tester) async {
      bool? latestValue;
      var currentValue = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => SingleChildScrollView(
                child: MapDisplaySection(
                  isDesktop: true,
                  mapLineColor: 0xFFE040FB,
                  mapLineOpacity: 0.6,
                  impactAreaOpacity: 0.4,
                  mapMarkerUseEmoji: false,
                  showUpperFloorOnLower: currentValue,
                  onMapLineColorChanged: (_) {},
                  onMapLineOpacityChanged: (_) {},
                  onImpactAreaOpacityChanged: (_) {},
                  onMapMarkerUseEmojiChanged: (_) {},
                  onShowUpperFloorOnLowerChanged: (val) {
                    latestValue = val;
                    setState(() => currentValue = val);
                  },
                ),
              ),
            ),
          ),
        ),
      );

      final switchTile = find.widgetWithText(
        SwitchListTile,
        '双层地图 F1 同时显示 F2 底图',
      );
      expect(switchTile, findsOneWidget);
      await tester.tap(switchTile);
      await tester.pump();
      expect(latestValue, isTrue);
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
  Future<void> setCustomDataPath(
    String? path, {
    bool syncPendingSettings = false,
  }) async {
    if (enableGates) {
      setCustomDataPathEntered = true;
      if (!customDataPathGate.isCompleted) {
        await customDataPathGate.future;
      }
    }
    await super.setCustomDataPath(
      path,
      syncPendingSettings: syncPendingSettings,
    );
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
  Future<void> setCustomDataPath(
    String? path, {
    bool syncPendingSettings = false,
  }) async {
    await super.setCustomDataPath(
      path,
      syncPendingSettings: syncPendingSettings,
    );
    customPathClearedOrUpdated = true;
  }
}

class _SpyWindowService extends WindowService {
  int addCount = 0;
  int removeCount = 0;
  final Set<Future<void> Function()> _trackedHooks = {};

  _SpyWindowService(super.settings);

  int get activeHookCount => _trackedHooks.length;

  @override
  void addBeforeCloseDatabaseHook(Future<void> Function() hook) {
    addCount++;
    _trackedHooks.add(hook);
    super.addBeforeCloseDatabaseHook(hook);
  }

  @override
  void removeBeforeCloseDatabaseHook(Future<void> Function() hook) {
    removeCount++;
    _trackedHooks.remove(hook);
    super.removeBeforeCloseDatabaseHook(hook);
  }
}

class _DelayedDirPicker extends FilePicker {
  Future<String?>? nextFuture;

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    bool lockParentWindow = false,
    String? initialDirectory,
  }) async {
    return await (nextFuture ?? Future<String?>.value(null));
  }
}
