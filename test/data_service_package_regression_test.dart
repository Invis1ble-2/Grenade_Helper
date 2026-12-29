import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/main.dart' show globalWindowService;
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/cloud_packages_screen.dart';
import 'package:grenade_helper/screens/export_select/export_bottom_action_bar.dart';
import 'package:grenade_helper/screens/export_select_screen.dart';
import 'package:grenade_helper/screens/grenade_detail_screen.dart';
import 'package:grenade_helper/screens/grenade_preview_screen.dart';
import 'package:grenade_helper/screens/import_history_detail_screen.dart';
import 'package:grenade_helper/screens/import_preview/import_preview_items.dart';
import 'package:grenade_helper/screens/import_preview/import_preview_map_selection_view.dart';
import 'package:grenade_helper/screens/import_preview_screen.dart';
import 'package:grenade_helper/screens/import_screen.dart';
import 'package:grenade_helper/screens/share_screen.dart';
import 'package:grenade_helper/services/cloud_package_service.dart';
import 'package:grenade_helper/services/data/data_package_models.dart';
import 'package:grenade_helper/services/data/lan_sync_package_builder.dart';
import 'package:grenade_helper/services/data/media_cleanup_delegate.dart';
import 'package:grenade_helper/services/data/package_archive_codec.dart';
import 'package:grenade_helper/services/data/package_export_engine.dart';
import 'package:grenade_helper/services/data/package_import_applier.dart';
import 'package:grenade_helper/services/data/package_import_entity_upserter.dart';
import 'package:grenade_helper/services/data/package_preview_parser.dart';
import 'package:grenade_helper/services/data/package_sync_helpers.dart';
import 'package:grenade_helper/services/data/package_tombstone_and_map_importer.dart';
import 'package:grenade_helper/services/data_service.dart';
import 'package:grenade_helper/services/default_area_export_service.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/map_management_service.dart';
import 'package:grenade_helper/services/migration_service.dart';
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/tag/system_tag_ensurer.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:grenade_helper/services/window_service.dart';
import 'package:grenade_helper/widgets/selectable_grenade_list_item.dart';
import 'package:grenade_helper/widgets/tag_editor/tag_role_helpers.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _DirectHttpOverrides extends HttpOverrides {}

class _FakeExportDirFilePicker extends FilePicker {
  final String? directoryPath;
  _FakeExportDirFilePicker(this.directoryPath);

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    bool lockParentWindow = false,
    String? initialDirectory,
  }) async {
    return directoryPath;
  }
}

void _mockTempPathProvider(Directory tempDir) {
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(pathProviderChannel, (call) async {
    return tempDir.path;
  });
  addTearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
  });
}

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
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await _initIsarCoreForTest();
  });

  test('formatBytes 与 normalizeMediaPath 行为保持一致', () {
    expect(DataService.formatBytes(0), '0 B');
    expect(DataService.formatBytes(512), '512 B');
    expect(DataService.formatBytes(1023), '1023 B');
    expect(DataService.formatBytes(1024), '1.0 KB');
    expect(DataService.formatBytes(1536), '1.5 KB');
    expect(DataService.formatBytes(100 * 1024), '100 KB');
    expect(DataService.formatBytes(1024 * 1024), '1.0 MB');
    expect(DataService.formatBytes(1024 * 1024 * 1024), '1.0 GB');

    expect(DataService.normalizeMediaPath('   '), '');
    final samplePath = p.join('temp_media', 'dir', '..', 'shot.jpg');
    final normalized = DataService.normalizeMediaPath('  $samplePath  ');
    expect(
        normalized, endsWith(p.join('temp_media', 'shot.jpg').toLowerCase()));
  });

  test('实体墓碑 Key 构造方法规范化并保持确定性', () async {
    final tempDir = await Directory.systemTemp.createTemp('gh_keys_test_');
    final isar = await _openTestIsar(tempDir, 'keys_test');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final service = DataService(isar);
    expect(
      service.entityTombstoneKey(entityType: ' tag ', entityKey: ' uuid-1 '),
      'tag|uuid-1',
    );
    expect(
      service.buildAreaEntityKey(tagUuid: ' abc ', layerName: ' Upper '),
      'abc|upper',
    );
    expect(
      service.buildFavoriteFolderEntityKey(
        mapName: ' Mirage ',
        nameKey: ' A_Execute ',
      ),
      'mirage|a_execute',
    );
    final keyA = service.buildImpactGroupEntityKey(
      mapName: ' Mirage ',
      layerName: ' Default ',
      type: GrenadeType.smoke,
      name: '  CT   Smoke  ',
      impactXRatio: 0.1234,
      impactYRatio: 0.5678,
    );
    final keyB = service.buildImpactGroupEntityKey(
      mapName: 'mirage',
      layerName: 'default',
      type: GrenadeType.smoke,
      name: 'ct smoke',
      impactXRatio: 0.1231,
      impactYRatio: 0.5682,
    );
    expect(keyA, 'mirage|default|0|ct smoke|0.123|0.568');
    expect(keyB, keyA);
  });

  test('estimateExportPackage 空列表与带媒体道具估算结果准确', () async {
    final tempDir = await Directory.systemTemp.createTemp('gh_estimate_test_');
    final isar = await _openTestIsar(tempDir, 'estimate_test');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final service = DataService(isar);
    final emptyEstimate = await service.estimateExportPackage(const []);
    expect(emptyEstimate.grenadeCount, 0);
    expect(emptyEstimate.mediaFileCount, 0);
    expect(emptyEstimate.estimatedPackageBytes, 0);
    expect(emptyEstimate.exceedsLimit, isFalse);

    final mediaFile = File(p.join(tempDir.path, 'lineup.jpg'))
      ..writeAsBytesSync(List<int>.generate(256, (i) => i % 256));
    final map = GameMap(
      name: 'Mirage',
      backgroundPath: 'assets/backgrounds/mirage_bg.webp',
      iconPath: 'assets/icons/mirage_icon.svg',
    );
    final layer = MapLayer(
        name: 'Default', assetPath: 'assets/maps/mirage.png', sortOrder: 0);
    final grenade = Grenade(
      title: 'Stairs Smoke',
      type: GrenadeType.smoke,
      xRatio: 0.4,
      yRatio: 0.6,
      uniqueId: 'g-est-1',
    );
    final step = GrenadeStep(title: 'Aim', description: 'Hold D', stepIndex: 0);
    final media = StepMedia(localPath: mediaFile.path, type: MediaType.image);

    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      map.layers.add(layer);
      await map.layers.save();
      await isar.grenades.put(grenade);
      grenade.layer.value = layer;
      await grenade.layer.save();
      await isar.grenadeSteps.put(step);
      grenade.steps.add(step);
      await grenade.steps.save();
      await isar.stepMedias.put(media);
      step.medias.add(media);
      await step.medias.save();
    });

    final estimate = await service.estimateExportPackage([grenade]);
    expect(estimate.grenadeCount, 1);
    expect(estimate.mediaFileCount, 1);
    expect(estimate.mediaBytes, 256);
    expect(estimate.dataJsonBytes, greaterThan(0));
    expect(estimate.manifestJsonBytes, greaterThan(0));
    expect(estimate.estimatedPackageBytes, greaterThan(256));
    expect(estimate.limitBytes, DataService.maxExportPackageSizeBytes);
    expect(estimate.exceedsLimit, isFalse);
  });

  test('小型 cs2pkg 临时打包 -> previewPackage -> importFromPreview 往返一致', () async {
    final rootDir = await Directory.systemTemp.createTemp('gh_pkg_roundtrip_');
    final sourceDir = Directory(p.join(rootDir.path, 'source'))..createSync();
    final targetDir = Directory(p.join(rootDir.path, 'target'))..createSync();
    final tempWorkDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();

    // 拦截 path_provider 通道，确保临时包输出在测试可控目录内
    const pathProviderChannel =
        MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      if (call.method == 'getTemporaryDirectory') {
        return tempWorkDir.path;
      }
      return tempWorkDir.path;
    });

    final sourceIsar = await _openTestIsar(sourceDir, 'pkg_src');
    final targetIsar = await _openTestIsar(targetDir, 'pkg_dst');
    addTearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, null);
      await sourceIsar.close(deleteFromDisk: true);
      await targetIsar.close(deleteFromDisk: true);
      if (await rootDir.exists()) {
        await rootDir.delete(recursive: true);
      }
    });

    final sourceMediaBytes = List<int>.generate(128, (i) => (i * 7) % 256);
    final sourceMediaFile = File(p.join(sourceDir.path, 'smoke_spot.jpg'))
      ..writeAsBytesSync(sourceMediaBytes);

    final srcMap = GameMap(
      name: 'Inferno',
      backgroundPath: 'assets/backgrounds/inferno_bg.webp',
      iconPath: 'assets/icons/inferno_icon.svg',
    );
    final srcLayer = MapLayer(
      name: 'Default',
      assetPath: 'assets/maps/inferno.png',
      sortOrder: 0,
    );
    final dstMap = GameMap(
      name: 'Inferno',
      backgroundPath: 'assets/backgrounds/inferno_bg.webp',
      iconPath: 'assets/icons/inferno_icon.svg',
    );
    final dstLayer = MapLayer(
      name: 'Default',
      assetPath: 'assets/maps/inferno.png',
      sortOrder: 0,
    );

    final now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    late Tag srcTag;
    late MapArea srcArea;
    late FavoriteFolder srcFolder;
    late ImpactGroup srcGroup;
    late Grenade srcGrenade;

    await sourceIsar.writeTxn(() async {
      await sourceIsar.gameMaps.put(srcMap);
      await sourceIsar.mapLayers.put(srcLayer);
      srcMap.layers.add(srcLayer);
      await srcMap.layers.save();

      srcTag = Tag(
        tagUuid: 'tag-area-banana',
        name: 'Banana',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.area,
        mapId: srcMap.id,
        updated: now,
      );
      await sourceIsar.tags.put(srcTag);

      srcArea = MapArea(
        name: 'Banana',
        colorValue: 0xFF4CAF50,
        strokes: '[{"x":0.1,"y":0.2}]',
        mapId: srcMap.id,
        layerId: srcLayer.id,
        tagId: srcTag.id,
        createdAt: now,
        updated: now,
      );
      await sourceIsar.mapAreas.put(srcArea);

      srcFolder = FavoriteFolder(
        mapId: srcMap.id,
        name: 'B Execute',
        nameKey: 'b execute',
        sortOrder: 1,
        created: now,
        updated: now,
      );
      await sourceIsar.favoriteFolders.put(srcFolder);

      srcGroup = ImpactGroup(
        name: 'CT Smoke',
        type: GrenadeType.smoke,
        impactXRatio: 0.45,
        impactYRatio: 0.35,
        layerId: srcLayer.id,
        created: now,
        updated: now,
      );
      await sourceIsar.impactGroups.put(srcGroup);

      srcGrenade = Grenade(
        title: 'CT Coffin Smoke',
        type: GrenadeType.smoke,
        team: TeamType.t,
        isFavorite: true,
        favoriteFolderId: srcFolder.id,
        xRatio: 0.25,
        yRatio: 0.75,
        uniqueId: 'grenade-roundtrip-1',
        created: now,
        updated: now,
      )
        ..author = 'tester'
        ..impactXRatio = 0.45
        ..impactYRatio = 0.35
        ..impactGroupId = srcGroup.id;
      await sourceIsar.grenades.put(srcGrenade);
      srcGrenade.layer.value = srcLayer;
      await srcGrenade.layer.save();

      final step =
          GrenadeStep(title: 'Stand', description: 'Jump throw', stepIndex: 0);
      await sourceIsar.grenadeSteps.put(step);
      step.grenade.value = srcGrenade;
      await step.grenade.save();
      srcGrenade.steps.add(step);
      await srcGrenade.steps.save();

      final media =
          StepMedia(localPath: sourceMediaFile.path, type: MediaType.image);
      await sourceIsar.stepMedias.put(media);
      media.step.value = step;
      await media.step.save();
      step.medias.add(media);
      await step.medias.save();

      await sourceIsar.grenadeTags
          .put(GrenadeTag(grenadeId: srcGrenade.id, tagId: srcTag.id));
    });

    await targetIsar.writeTxn(() async {
      await targetIsar.gameMaps.put(dstMap);
      await targetIsar.mapLayers.put(dstLayer);
      dstMap.layers.add(dstLayer);
      await dstMap.layers.save();
    });

    final sourceService = DataService(sourceIsar);
    final packagePath = await sourceService.buildLanSyncPackageToTemp(
      scopeType: 0,
      singleGrenade: srcGrenade,
    );
    addTearDown(() async {
      final pkgFile = File(packagePath);
      if (await pkgFile.exists()) {
        await pkgFile.delete();
      }
      final lanTempDir =
          Directory(p.join(p.dirname(packagePath), 'lan_sync_export_temp'));
      if (await lanTempDir.exists()) {
        await lanTempDir.delete(recursive: true);
      }
    });
    expect(File(packagePath).existsSync(), isTrue);

    final targetService = DataService(targetIsar);
    expect(await targetService.previewPackage('invalid.txt'), isNull);

    final preview = await targetService.previewPackage(
      packagePath,
      mode: ImportPackageMode.lanSync,
      requireTrustedPackage: true,
    );
    expect(preview, isNotNull);
    expect(preview!.isTrustedPackage, isTrue);
    expect(preview.isLegacyPackage, isFalse);
    expect(preview.schemaVersion, 7);
    expect(preview.canApplyTombstones, isTrue);
    expect(preview.totalCount, 1);
    expect(preview.tagsByUuid.keys, contains('tag-area-banana'));
    expect(preview.areas.length, 1);
    expect(preview.favoriteFolders.length, 1);
    expect(preview.impactGroups.length, 1);

    final item = preview.grenadesByMap['Inferno']!.single;
    expect(item.status, ImportStatus.newItem);
    expect(item.title, 'CT Coffin Smoke');

    final readBytes = await DataService.readPackageMediaBytes(
      packageFilePath: packagePath,
      packageMediaPath: 'smoke_spot.jpg',
      expectedSha256: preview.packageFileHashes['smoke_spot.jpg'],
      expectedSizeBytes: preview.packageFileSizes['smoke_spot.jpg'],
    );
    expect(readBytes, equals(sourceMediaBytes));

    final summary = await targetService.importFromPreview(
      preview,
      {item.uniqueId},
      mode: ImportPackageMode.lanSync,
    );
    expect(summary, contains('新增 1 个'));

    final importedGrenades = await targetIsar.grenades.where().findAll();
    expect(importedGrenades.length, 1);
    final imported = importedGrenades.single;
    expect(imported.uniqueId, 'grenade-roundtrip-1');
    expect(imported.title, 'CT Coffin Smoke');
    expect(imported.isFavorite, isTrue);
    expect(imported.favoriteFolderId, isNotNull);
    expect(imported.impactGroupId, isNotNull);

    await imported.steps.load();
    expect(imported.steps.length, 1);
    final importedStep = imported.steps.single;
    await importedStep.medias.load();
    expect(importedStep.medias.length, 1);
    final copiedMediaFile = File(importedStep.medias.single.localPath);
    expect(copiedMediaFile.existsSync(), isTrue);
    expect(copiedMediaFile.readAsBytesSync(), equals(sourceMediaBytes));

    final importedTags = await targetIsar.tags.where().findAll();
    final importedAreas = await targetIsar.mapAreas.where().findAll();
    final importedFolders = await targetIsar.favoriteFolders.where().findAll();
    final importedGroups = await targetIsar.impactGroups.where().findAll();
    final importedHistories = await targetIsar.importHistorys.where().findAll();
    expect(importedTags.map((e) => e.tagUuid), contains('tag-area-banana'));
    expect(importedAreas.length, 1);
    expect(importedFolders.single.nameKey, 'b execute');
    expect(importedGroups.single.name, 'CT Smoke');
    expect(importedHistories.single.newCount, 1);

    // 验证全量导出 DTO 均可通过 data_service.dart 访问
    const manifestEntry = PackageManifestFileEntry(
      path: 'data.json',
      kind: 'data',
      sizeBytes: 1,
      sha256: 'abc',
    );
    const manifestData = PackageManifestData(
      manifestVersion: 1,
      schemaVersion: 3,
      packageType: 'export',
      createdAt: 0,
      files: [manifestEntry],
      contentHmac: 'hmac',
    );
    const tagConflictType = TagConflictType.uuidMismatch;
    const tagResolution = ImportTagConflictResolution.shared;
    const areaResolution = ImportAreaConflictResolution.overwriteShared;
    const conflictBundle =
        ImportConflictBundle(tagConflicts: [], localTagByUuid: {});
    final tagConflictItem = TagConflictItem(
      type: tagConflictType,
      sharedTag: const PackageTagData(
        tagUuid: 'u',
        mapName: 'Inferno',
        name: 'n',
        dimension: 0,
        colorValue: 0,
        isSystem: false,
        updatedAt: 0,
      ),
      localTag: Tag(
        tagUuid: 'u',
        name: 'n',
        colorValue: 0,
        dimension: 0,
        mapId: 1,
      ),
    );
    const conflictNotice = ImportConflictNotice();
    const tombstoneResult =
        EntityTombstoneApplyResult(deletedCount: 0, skippedCount: 0);
    const orphanEntry = OrphanMediaFileEntry(path: 'a.jpg', sizeBytes: 1);
    const orphanScan = OrphanMediaScanResult(orphanFiles: [orphanEntry]);
    const orphanClean =
        OrphanMediaCleanupResult(deletedFiles: [], failedFiles: []);
    const manifestBundle = LanSyncManifestBundle();
    const manifestItem = LanSyncManifestItem(
      key: 'k',
      mapName: 'Inferno',
      digest: 'd',
      updatedAtMs: 0,
    );
    const pkgTag = PackageTagData(
      tagUuid: 'u',
      mapName: 'Inferno',
      name: 'n',
      dimension: 0,
      colorValue: 0,
      isSystem: false,
      updatedAt: 0,
    );
    const pkgArea = PackageAreaData(
      tagUuid: 'u',
      mapName: 'Inferno',
      layerName: 'Default',
      name: 'n',
      colorValue: 0,
      strokes: '[]',
      createdAt: 0,
      updatedAt: 0,
    );
    const pkgFolder = PackageFavoriteFolderData(
      mapName: 'Inferno',
      name: 'n',
      nameKey: 'n',
      sortOrder: 0,
      createdAt: 0,
      updatedAt: 0,
    );
    const pkgGroup = PackageImpactGroupData(
      mapName: 'Inferno',
      layerName: 'Default',
      name: 'n',
      type: 0,
      impactXRatio: 0,
      impactYRatio: 0,
      createdAt: 0,
      updatedAt: 0,
    );
    const pkgLayer = PackageMapLayerData(
      name: 'Default',
      assetPath: 'assets/maps/inferno.png',
      sortOrder: 0,
    );
    const pkgMap = PackageMapData(
      mapName: 'Inferno',
      backgroundPath: '',
      iconPath: '',
      layers: [pkgLayer],
    );
    expect(manifestData.isValid, isTrue);
    expect(tagConflictType, TagConflictType.uuidMismatch);
    expect(tagResolution, ImportTagConflictResolution.shared);
    expect(areaResolution, ImportAreaConflictResolution.overwriteShared);
    expect(conflictBundle.tagConflicts, isEmpty);
    expect(tagConflictItem.type, TagConflictType.uuidMismatch);
    expect(conflictNotice.hasConflicts, isFalse);
    expect(tombstoneResult.deletedCount, 0);
    expect(orphanScan.hasAnythingToClean, isTrue);
    expect(orphanClean.deletedBytes, 0);
    expect(manifestBundle.grenades, isEmpty);
    expect(manifestItem.key, 'k');
    expect(pkgTag.tagUuid, 'u');
    expect(pkgArea.layerName, 'Default');
    expect(pkgFolder.nameKey, 'n');
    expect(pkgGroup.name, 'n');
    expect(pkgMap.layers.length, 1);
  });

  test('导入自动清洗脏字段并保持单道具爆点 description 导出导入一致', () async {
    final rootDir = await Directory.systemTemp.createTemp('gh_sanitize_pkg_');
    final srcDir = Directory(p.join(rootDir.path, 'src'))..createSync();
    final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
    final tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
    _mockTempPathProvider(tmpDir);
    final srcIsar = await _openTestIsar(srcDir, 'sanitize_src');
    final dstIsar = await _openTestIsar(dstDir, 'sanitize_dst');
    addTearDown(() async {
      await srcIsar.close(deleteFromDisk: true);
      await dstIsar.close(deleteFromDisk: true);
      if (await rootDir.exists()) {
        await rootDir.delete(recursive: true);
      }
    });

    final srcMap = GameMap(name: 'Mirage', backgroundPath: '');
    final srcLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    final dstMap = GameMap(name: 'Mirage', backgroundPath: '');
    final dstLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    final now = DateTime.fromMillisecondsSinceEpoch(1700000100000);

    late Grenade cleanSmoke;
    late ImpactGroup dstOldGroup;
    late Grenade dstExistingWallbang;

    await srcIsar.writeTxn(() async {
      await srcIsar.gameMaps.put(srcMap);
      await srcIsar.mapLayers.put(srcLayer);
      srcMap.layers.add(srcLayer);
      await srcMap.layers.save();
      cleanSmoke = Grenade(
        title: 'VIP单向烟',
        type: GrenadeType.smoke,
        team: TeamType.ct,
        xRatio: 0.25,
        yRatio: 0.35,
        uniqueId: 'smoke-desc-roundtrip',
        created: now,
        updated: now,
      )
        ..impactXRatio = 0.55
        ..impactYRatio = 0.45
        ..description = 'VIP拱门单向烟爆点';
      await srcIsar.grenades.put(cleanSmoke);
      cleanSmoke.layer.value = srcLayer;
      await cleanSmoke.layer.save();
    });

    await dstIsar.writeTxn(() async {
      await dstIsar.gameMaps.put(dstMap);
      await dstIsar.mapLayers.put(dstLayer);
      dstMap.layers.add(dstLayer);
      await dstMap.layers.save();
      dstOldGroup = ImpactGroup(
        name: '旧爆点分组',
        type: GrenadeType.smoke,
        impactXRatio: 0.30,
        impactYRatio: 0.40,
        layerId: dstLayer.id,
      );
      await dstIsar.impactGroups.put(dstOldGroup);
      dstExistingWallbang = Grenade(
        title: '旧穿点',
        type: GrenadeType.wallbang,
        xRatio: 0.30,
        yRatio: 0.40,
        uniqueId: 'wb-dirty-1',
        created: DateTime.fromMillisecondsSinceEpoch(1699999000000),
        updated: DateTime.fromMillisecondsSinceEpoch(1699999000000),
      )
        ..impactGroupId = dstOldGroup.id
        ..impactXRatio = 0.60
        ..impactYRatio = 0.50;
      await dstIsar.grenades.put(dstExistingWallbang);
      dstExistingWallbang.layer.value = dstLayer;
      await dstExistingWallbang.layer.save();
    });

    // 验证单道具爆点 description 经过导出与导入后一致
    final roundtripPkgPath =
        await DataService(srcIsar).buildLanSyncPackageToTemp(
      scopeType: 0,
      singleGrenade: cleanSmoke,
    );
    addTearDown(() async {
      final pkgFile = File(roundtripPkgPath);
      if (await pkgFile.exists()) await pkgFile.delete();
      final lanTempDir = Directory(
          p.join(p.dirname(roundtripPkgPath), 'lan_sync_export_temp'));
      if (await lanTempDir.exists()) await lanTempDir.delete(recursive: true);
    });

    final dstService = DataService(dstIsar);
    final roundtripPreview = await dstService.previewPackage(roundtripPkgPath);
    expect(roundtripPreview, isNotNull);
    await dstService.importFromPreview(
      roundtripPreview!,
      {'smoke-desc-roundtrip'},
    );
    final importedSmoke = await dstIsar.grenades
        .filter()
        .uniqueIdEqualTo('smoke-desc-roundtrip')
        .findFirst();
    expect(importedSmoke?.description, 'VIP拱门单向烟爆点');
    expect(importedSmoke?.impactXRatio, closeTo(0.55, 1e-9));

    // 验证导入含脏字段的道具自动清洗非烟火涂鸦、零长度穿线与非法 impactGroupId
    final dirtyPkgPath = p.join(rootDir.path, 'dirty_fields.cs2pkg');
    final dirtyJson = jsonEncode({
      'schemaVersion': 7,
      'impactGroups': [
        {
          'mapName': 'Mirage',
          'layerName': 'Default',
          'name': '穿点非法组',
          'type': GrenadeType.wallbang,
          'impactXRatio': 0.30,
          'impactYRatio': 0.40,
          'createdAt': now.millisecondsSinceEpoch,
          'updatedAt': now.millisecondsSinceEpoch,
        },
      ],
      'grenades': [
        {
          'uniqueId': 'flash-dirty-1',
          'mapName': 'Mirage',
          'layerName': 'Default',
          'title': '带残留区域闪光',
          'type': GrenadeType.flash,
          'team': TeamType.t,
          'x': 0.20,
          'y': 0.30,
          'impactX': 0.50,
          'impactY': 0.50,
          'description': '闪光爆点',
          'impactAreaStrokes': '[{"points":[[0.5,0.5]],"widthRatio":0.05}]',
          'steps': <Map<String, dynamic>>[],
          'createdAt': now.millisecondsSinceEpoch,
          'updatedAt': now.millisecondsSinceEpoch,
        },
        {
          'uniqueId': 'wb-dirty-1',
          'mapName': 'Mirage',
          'layerName': 'Default',
          'title': '零长度脏穿点',
          'type': GrenadeType.wallbang,
          'team': TeamType.ct,
          'x': 0.30,
          'y': 0.40,
          'impactX': 0.30,
          'impactY': 0.40,
          'description': '穿点不应有爆点描述',
          'impactAreaStrokes': '[{"points":[[0.3,0.4]],"widthRatio":0.05}]',
          'impactGroupRef': {
            'mapName': 'Mirage',
            'layerName': 'Default',
            'name': '穿点非法组',
            'type': GrenadeType.wallbang,
            'impactXRatio': 0.30,
            'impactYRatio': 0.40,
          },
          'steps': <Map<String, dynamic>>[],
          'createdAt': now.millisecondsSinceEpoch,
          'updatedAt': now.millisecondsSinceEpoch,
        },
        {
          'uniqueId': 'smoke-no-impact-dirty-1',
          'mapName': 'Mirage',
          'layerName': 'Default',
          'title': '无爆点脏烟雾',
          'type': GrenadeType.smoke,
          'team': TeamType.all,
          'x': 0.40,
          'y': 0.60,
          'description': '无爆点不应保留描述',
          'impactAreaStrokes': '[{"points":[[0.4,0.6]],"widthRatio":0.05}]',
          'steps': <Map<String, dynamic>>[],
          'createdAt': now.millisecondsSinceEpoch,
          'updatedAt': now.millisecondsSinceEpoch,
        },
      ],
    });
    final encoder = ZipFileEncoder();
    encoder.create(dirtyPkgPath);
    encoder.addArchiveFile(ArchiveFile.string('data.json', dirtyJson));
    await encoder.close();

    final dirtyPreview = await dstService.previewPackage(dirtyPkgPath);
    expect(dirtyPreview, isNotNull);
    await dstService.importFromPreview(
      dirtyPreview!,
      {'flash-dirty-1', 'wb-dirty-1', 'smoke-no-impact-dirty-1'},
    );

    final cleanedFlash = await dstIsar.grenades
        .filter()
        .uniqueIdEqualTo('flash-dirty-1')
        .findFirst();
    expect(cleanedFlash?.impactAreaStrokes, isNull);
    expect(cleanedFlash?.impactXRatio, closeTo(0.50, 1e-9));
    expect(cleanedFlash?.description, '闪光爆点');

    final cleanedWallbang = await dstIsar.grenades
        .filter()
        .uniqueIdEqualTo('wb-dirty-1')
        .findFirst();
    expect(cleanedWallbang?.impactXRatio, isNull);
    expect(cleanedWallbang?.impactYRatio, isNull);
    expect(cleanedWallbang?.impactAreaStrokes, isNull);
    expect(cleanedWallbang?.impactGroupId, isNull);
    expect(cleanedWallbang?.description, isNull);

    final cleanedNoImpactSmoke = await dstIsar.grenades
        .filter()
        .uniqueIdEqualTo('smoke-no-impact-dirty-1')
        .findFirst();
    expect(cleanedNoImpactSmoke?.impactXRatio, isNull);
    expect(cleanedNoImpactSmoke?.impactYRatio, isNull);
    expect(cleanedNoImpactSmoke?.impactAreaStrokes, isNull);
    expect(cleanedNoImpactSmoke?.impactGroupId, isNull);
    expect(cleanedNoImpactSmoke?.description, isNull);
  });

  test('CloudPackageService.downloadFromUrl 从带 query 参数的 URL 提取合法 .cs2pkg 文件名',
      () async {
    final tmpDir =
        await Directory.systemTemp.createTemp('gh_cloud_pkg_download_');
    _mockTempPathProvider(tmpDir);
    await HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final downloadedFiles = <String>[];
      addTearDown(() async {
        await server.close(force: true);
        for (final path in downloadedFiles) {
          final file = File(path);
          if (await file.exists()) {
            await file.delete();
          }
        }
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final sampleBytes = [1, 2, 3, 4, 5];
      server.listen((req) {
        req.response.statusCode = HttpStatus.ok;
        req.response.contentLength = sampleBytes.length;
        req.response.add(sampleBytes);
        req.response.close();
      });

      final stamp = DateTime.now().microsecondsSinceEpoch;
      final withExtUrl =
          'http://127.0.0.1:${server.port}/packs/gh_reg_mirage_$stamp.cs2pkg?token=abc&v=2#frag';
      final withExtPath = await CloudPackageService.downloadFromUrl(withExtUrl);
      expect(withExtPath, isNotNull);
      downloadedFiles.add(withExtPath!);
      expect(p.basename(withExtPath), 'gh_reg_mirage_$stamp.cs2pkg');
      expect(File(withExtPath).readAsBytesSync(), equals(sampleBytes));

      final withoutExtUrl =
          'http://127.0.0.1:${server.port}/packs/gh_reg_nuke_$stamp?download=1';
      final withoutExtPath =
          await CloudPackageService.downloadFromUrl(withoutExtUrl);
      expect(withoutExtPath, isNotNull);
      downloadedFiles.add(withoutExtPath!);
      expect(p.basename(withoutExtPath), 'gh_reg_nuke_$stamp.cs2pkg');

      final rootUrl = 'http://127.0.0.1:${server.port}/?file=abc';
      final rootPath = await CloudPackageService.downloadFromUrl(rootUrl);
      expect(rootPath, isNotNull);
      downloadedFiles.add(rootPath!);
      expect(p.basename(rootPath), 'package.cs2pkg');
    }, _DirectHttpOverrides());
  });

  test('同步包同时携带收藏夹删除墓碑与迁移到默认收藏夹的道具更新时保留 isFavorite 与默认收藏夹归属', () async {
    final rootDir =
        await Directory.systemTemp.createTemp('gh_fav_tombstone_migrate_');
    final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
    final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
    final dstIsar = await _openTestIsar(dstDir, 'fav_tombstone_migrate');
    addTearDown(() async {
      await dstIsar.close(deleteFromDisk: true);
      if (await rootDir.exists()) {
        await rootDir.delete(recursive: true);
      }
    });

    final t1 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    final t2 = t1.add(const Duration(minutes: 5));
    SharedPreferences.setMockInitialValues({});
    final map = GameMap(name: 'Mirage', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    await dstIsar.writeTxn(() async {
      await dstIsar.gameMaps.put(map);
      await dstIsar.mapLayers.put(layer);
      map.layers.add(layer);
      await map.layers.save();
    });

    final folderService = FavoriteFolderService(dstIsar);
    final defaultFolder = await folderService.getOrCreateDefaultFolder(map.id);
    final oldFolder = await folderService.createFolder(map.id, '战术夹');
    final localG = Grenade(
      title: '迁移收藏烟',
      type: GrenadeType.smoke,
      team: TeamType.t,
      isFavorite: true,
      favoriteFolderId: oldFolder.id,
      xRatio: 0.25,
      yRatio: 0.35,
      uniqueId: 'g-fav-migrate',
      created: t1,
      updated: t1,
    );
    await dstIsar.writeTxn(() async {
      oldFolder.createdAt = t1;
      oldFolder.updatedAt = t1;
      defaultFolder.createdAt = t1;
      defaultFolder.updatedAt = t1;
      await dstIsar.favoriteFolders.putAll([oldFolder, defaultFolder]);
      await dstIsar.grenades.put(localG);
      localG.layer.value = layer;
      await localG.layer.save();
    });

    final pkgPath = p.join(rootDir.path, 'fav_migrate.cs2pkg');
    final payload = jsonEncode({
      'schemaVersion': lanSyncSchemaVersion,
      'favoriteFolders': [
        {
          'mapName': 'Mirage',
          'name': defaultFolder.name,
          'nameKey': defaultFolder.nameKey,
          'sortOrder': defaultFolder.sortOrder,
          'createdAt': t1.millisecondsSinceEpoch,
          'updatedAt': t1.millisecondsSinceEpoch,
        },
      ],
      'entityTombstones': [
        {
          'entityType': LanSyncEntityTombstoneType.favoriteFolder,
          'entityKey': 'mirage|战术夹',
          'mapName': 'Mirage',
          'deletedAt': t2.millisecondsSinceEpoch,
          'payload': {'nameKey': '战术夹'},
        },
      ],
      'grenades': [
        {
          'uniqueId': 'g-fav-migrate',
          'mapName': 'Mirage',
          'layerName': 'Default',
          'title': '迁移收藏烟',
          'type': GrenadeType.smoke,
          'team': TeamType.t,
          'x': 0.25,
          'y': 0.35,
          'isFavorite': true,
          'favoriteFolderRef': {
            'mapName': 'Mirage',
            'nameKey': defaultFolder.nameKey,
          },
          'createdAt': t1.millisecondsSinceEpoch,
          'updatedAt': t2.millisecondsSinceEpoch,
          'steps': <Map<String, dynamic>>[],
        },
      ],
    });
    await packageFilesInIsolate(
      PackageParams(
        exportDirPath: stageDir.path,
        zipPath: pkgPath,
        jsonData: payload,
        filesToCopy: const [],
        schemaVersion: lanSyncSchemaVersion,
        packageType: packageTypeLanSync,
      ),
    );

    final service = DataService(dstIsar);
    final preview = await service.previewPackage(
      pkgPath,
      mode: ImportPackageMode.lanSync,
      requireTrustedPackage: true,
    );
    expect(preview, isNotNull);
    await service.importFromPreview(
      preview!,
      {'g-fav-migrate'},
      mode: ImportPackageMode.lanSync,
    );

    expect(dstIsar.favoriteFolders.getSync(oldFolder.id), isNull);
    final imported = dstIsar.grenades.getSync(localG.id)!;
    expect(imported.isFavorite, isTrue);
    expect(imported.favoriteFolderId, defaultFolder.id);
    expect(imported.updatedAt, t2);
  });

  test('系统标签墓碑写入 deletedSystemTagUuids 防重启复活且 layerId==null 区域墓碑命中删除',
      () async {
    final rootDir =
        await Directory.systemTemp.createTemp('gh_sys_tag_null_area_tomb_');
    final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
    final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
    final dstIsar = await _openTestIsar(dstDir, 'sys_tag_null_area_tomb');
    addTearDown(() async {
      await dstIsar.close(deleteFromDisk: true);
      if (await rootDir.exists()) {
        await rootDir.delete(recursive: true);
      }
    });

    final t1 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    final t2 = t1.add(const Duration(minutes: 5));
    SharedPreferences.setMockInitialValues({});
    final map = GameMap(
      name: 'Mirage',
      backgroundPath: '',
      iconPath: 'assets/icons/mirage_icon.svg',
    );
    // 不命名 Default 楼层以验证 layerId==null 区域回退 Default 墓碑命中
    final upperLayer = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
    await dstIsar.writeTxn(() async {
      await dstIsar.gameMaps.put(map);
      await dstIsar.mapLayers.put(upperLayer);
      map.layers.add(upperLayer);
      await map.layers.save();
    });

    final ensurer = SystemTagEnsurer(dstIsar);
    await ensurer.ensureForAllMaps();
    final sysTag = (await dstIsar.tags.filter().mapIdEqualTo(map.id).findAll())
        .firstWhere((t) => t.isSystem && t.name == 'CT方');
    final sysUuid = sysTag.tagUuid;

    final areaTag = Tag(
      tagUuid: 'tag-null-layer-area',
      name: '历史无层区域',
      colorValue: 0xFF4CAF50,
      dimension: TagDimension.area,
      mapId: map.id,
      updated: t1,
    );
    late MapArea nullLayerArea;
    await dstIsar.writeTxn(() async {
      sysTag.updatedAt = t1;
      await dstIsar.tags.put(sysTag);
      await dstIsar.tags.put(areaTag);
      nullLayerArea = MapArea(
        name: '历史无层区域',
        colorValue: 0xFF4CAF50,
        strokes: '[]',
        mapId: map.id,
        layerId: null,
        tagId: areaTag.id,
        createdAt: t1,
        updated: t1,
      );
      await dstIsar.mapAreas.put(nullLayerArea);
    });

    final pkgPath = p.join(rootDir.path, 'tombstones.cs2pkg');
    final payload = jsonEncode({
      'schemaVersion': lanSyncSchemaVersion,
      'entityTombstones': [
        {
          'entityType': LanSyncEntityTombstoneType.tag,
          'entityKey': sysUuid,
          'mapName': 'Mirage',
          'deletedAt': t2.millisecondsSinceEpoch,
          'payload': {
            'tagUuid': sysUuid,
            'tagName': sysTag.name,
            'dimension': sysTag.dimension,
          },
        },
        {
          'entityType': LanSyncEntityTombstoneType.area,
          'entityKey': 'tag-null-layer-area|default',
          'mapName': 'Mirage',
          'deletedAt': t2.millisecondsSinceEpoch,
          'payload': {
            'tagUuid': 'tag-null-layer-area',
            'layerName': 'Default',
          },
        },
      ],
    });
    await packageFilesInIsolate(
      PackageParams(
        exportDirPath: stageDir.path,
        zipPath: pkgPath,
        jsonData: payload,
        filesToCopy: const [],
        schemaVersion: lanSyncSchemaVersion,
        packageType: packageTypeLanSync,
      ),
    );

    final service = DataService(dstIsar);
    final preview = await service.previewPackage(
      pkgPath,
      mode: ImportPackageMode.lanSync,
      requireTrustedPackage: true,
    );
    expect(preview, isNotNull);
    await service.importFromPreview(
      preview!,
      const {},
      mode: ImportPackageMode.lanSync,
    );

    expect(dstIsar.tags.getSync(sysTag.id), isNull);
    expect(dstIsar.mapAreas.getSync(nullLayerArea.id), isNull);

    final deletedUuids = await ensurer.loadDeletedSystemTagUuids(map.id);
    expect(deletedUuids, contains(sysUuid.trim().toLowerCase()));

    await ensurer.ensureForAllMaps();
    final revived = await dstIsar.tags
        .filter()
        .mapIdEqualTo(map.id)
        .and()
        .tagUuidEqualTo(sysUuid)
        .findFirst();
    expect(revived, isNull);
  });

  test(
      'packageFilesInIsolate 传入同名 basename 路径不写入重复 ZIP 条目且可被 previewPackage 解析',
      () async {
    final rootDir = await Directory.systemTemp.createTemp('gh_dup_basename_');
    final dirA = Directory(p.join(rootDir.path, 'a'))..createSync();
    final dirB = Directory(p.join(rootDir.path, 'b'))..createSync();
    final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
    final isarDir = Directory(p.join(rootDir.path, 'isar'))..createSync();
    final isar = await _openTestIsar(isarDir, 'dup_basename');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await rootDir.exists()) {
        await rootDir.delete(recursive: true);
      }
    });

    final dupA = File(p.join(dirA.path, 'dup.jpg'))
      ..writeAsBytesSync([1, 2, 3, 4]);
    final dupB = File(p.join(dirB.path, 'dup.jpg'))
      ..writeAsBytesSync([9, 8, 7, 6]);
    final uniqueImg = File(p.join(dirB.path, 'unique.png'))
      ..writeAsBytesSync([5, 6, 7]);
    final zipPath = p.join(rootDir.path, 'dedup.cs2pkg');

    await packageFilesInIsolate(
      PackageParams(
        exportDirPath: stageDir.path,
        zipPath: zipPath,
        jsonData: jsonEncode({
          'schemaVersion': exportSchemaVersion,
          'grenades': [
            {
              'uniqueId': 'g-dup-media',
              'mapName': 'Mirage',
              'layerName': 'Default',
              'title': '同名去重测试',
              'type': GrenadeType.smoke,
              'team': TeamType.t,
              'x': 0.2,
              'y': 0.3,
              'steps': [
                {
                  'title': 'Step 1',
                  'description': 'Desc',
                  'stepIndex': 0,
                  'medias': [
                    {'path': 'dup.jpg', 'type': MediaType.image},
                    {'path': 'unique.png', 'type': MediaType.image},
                  ],
                },
              ],
            },
          ],
        }),
        filesToCopy: [dupA.path, dupB.path, uniqueImg.path],
        schemaVersion: exportSchemaVersion,
        packageType: packageTypeExport,
      ),
    );

    final entryNames =
        await withOpenedCs2PackageArchive(zipPath, (archive) async {
      expect(archive, isNotNull);
      return archive!.where((e) => e.isFile).map((e) => e.name).toList();
    });
    expect(entryNames.where((name) => name == 'dup.jpg').length, 1);
    expect(entryNames.toSet(), {
      'data.json',
      'manifest.json',
      'dup.jpg',
      'unique.png',
    });
    expect(entryNames.length, 4);

    final preview = await DataService(isar).previewPackage(
      zipPath,
      requireTrustedPackage: true,
    );
    expect(preview, isNotNull);
    expect(preview!.isTrustedPackage, isTrue);
    expect(preview.availablePackageFiles, equals({'dup.jpg', 'unique.png'}));
    final readBytes = await DataService.readPackageMediaBytes(
      packageFilePath: zipPath,
      packageMediaPath: 'dup.jpg',
      expectedSha256: preview.packageFileHashes['dup.jpg'],
      expectedSizeBytes: preview.packageFileSizes['dup.jpg'],
    );
    expect(readBytes, equals([1, 2, 3, 4]));
  });

  test('PackageTombstoneAndMapImporter 保留远端原 deletedAt 写入未跳过墓碑且不降级本地较新墓碑',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('gh_tomb_persist_');
    final isar = await _openTestIsar(tempDir, 'tomb_persist');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    SharedPreferences.setMockInitialValues({});
    final map = GameMap(name: 'Mirage', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      map.layers.add(layer);
      await map.layers.save();
    });

    final baseNow = DateTime.now();
    final tCreated = baseNow.subtract(const Duration(hours: 2));
    final tRemoteOlderDelete =
        baseNow.subtract(const Duration(minutes: 40)).millisecondsSinceEpoch;
    final tRemoteGrenadeDelete =
        baseNow.subtract(const Duration(minutes: 30)).millisecondsSinceEpoch;
    final tRemoteTagDelete =
        baseNow.subtract(const Duration(minutes: 25)).millisecondsSinceEpoch;
    final tNewerEntity = baseNow.subtract(const Duration(minutes: 10));
    final tLocalNewerTomb =
        baseNow.subtract(const Duration(minutes: 5)).millisecondsSinceEpoch;

    final olderEntity = Tag(
      tagUuid: 'tag-newer-local',
      name: '本地较新标签',
      colorValue: 0xFF4CAF50,
      dimension: TagDimension.custom,
      mapId: map.id,
      updated: tNewerEntity,
    );
    final newerLocalGrenade = Grenade(
      title: '本地较新道具',
      type: GrenadeType.smoke,
      xRatio: 0.2,
      yRatio: 0.2,
      uniqueId: 'g-newer-local',
      created: tCreated,
      updated: tNewerEntity,
    );
    await isar.writeTxn(() async {
      await isar.tags.put(olderEntity);
      await isar.grenades.put(newerLocalGrenade);
      newerLocalGrenade.layer.value = layer;
      await newerLocalGrenade.layer.save();
    });

    final store = LanSyncLocalStore();
    await store.upsertGrenadeTombstones([
      LanSyncGrenadeTombstoneEntry(
        uniqueId: 'g-local-newer-tomb',
        mapName: 'Mirage',
        deletedAt: tLocalNewerTomb,
      ),
    ]);
    await store.upsertEntityTombstones([
      LanSyncEntityTombstoneEntry(
        entityType: LanSyncEntityTombstoneType.tag,
        entityKey: 'tag-local-newer-tomb',
        mapName: 'Mirage',
        deletedAt: tLocalNewerTomb,
      ),
    ]);

    final preview = PackagePreviewResult(
      grenadesByMap: const {},
      filePath: 'dummy.cs2pkg',
      memoryImages: const {},
      schemaVersion: lanSyncSchemaVersion,
      packageType: packageTypeLanSync,
      isTrustedPackage: true,
      isLegacyPackage: false,
      grenadeTombstones: [
        PackageGrenadeTombstoneData(
          uniqueId: 'g-missing-local',
          mapName: 'Mirage',
          deletedAt: tRemoteGrenadeDelete,
        ),
        PackageGrenadeTombstoneData(
          uniqueId: 'g-newer-local',
          mapName: 'Mirage',
          deletedAt: tRemoteOlderDelete,
        ),
        PackageGrenadeTombstoneData(
          uniqueId: 'g-local-newer-tomb',
          mapName: 'Mirage',
          deletedAt: tRemoteOlderDelete,
        ),
      ],
      entityTombstones: [
        PackageEntityTombstoneData(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'tag-missing-local',
          mapName: 'Mirage',
          deletedAt: tRemoteTagDelete,
          payload: const {'tagUuid': 'tag-missing-local'},
        ),
        PackageEntityTombstoneData(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'tag-newer-local',
          mapName: 'Mirage',
          deletedAt: tRemoteOlderDelete,
          payload: const {'tagUuid': 'tag-newer-local'},
        ),
        PackageEntityTombstoneData(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'tag-local-newer-tomb',
          mapName: 'Mirage',
          deletedAt: tRemoteOlderDelete,
          payload: const {'tagUuid': 'tag-local-newer-tomb'},
        ),
      ],
    );

    final importer =
        PackageTombstoneAndMapImporter(isar, MediaCleanupDelegate(isar));
    final gRes = await importer.applyGrenadeTombstones(preview);
    expect(gRes.deletedCount, 0);
    expect(gRes.skippedCount, 1);

    final eRes = await importer.applyEntityTombstones(preview);
    expect(eRes.deletedCount, 0);
    expect(eRes.skippedCount, 1);

    final gTombs = await store.loadGrenadeTombstones();
    expect(gTombs['g-missing-local']?.deletedAt, tRemoteGrenadeDelete);
    expect(gTombs.containsKey('g-newer-local'), isFalse);
    expect(gTombs['g-local-newer-tomb']?.deletedAt, tLocalNewerTomb);

    final eTombs = await store.loadEntityTombstones();
    final missingTagKey = buildEntityTombstoneKey(
      entityType: LanSyncEntityTombstoneType.tag,
      entityKey: 'tag-missing-local',
    );
    final skippedTagKey = buildEntityTombstoneKey(
      entityType: LanSyncEntityTombstoneType.tag,
      entityKey: 'tag-newer-local',
    );
    final newerTagKey = buildEntityTombstoneKey(
      entityType: LanSyncEntityTombstoneType.tag,
      entityKey: 'tag-local-newer-tomb',
    );
    expect(eTombs[missingTagKey]?.deletedAt, tRemoteTagDelete);
    expect(eTombs.containsKey(skippedTagKey), isFalse);
    expect(eTombs[newerTagKey]?.deletedAt, tLocalNewerTomb);
  });

  test('远端道具与实体墓碑支持 A→B→C 多端接力传递（即使 B 本地不存在对应实体）', () async {
    final rootDir = await Directory.systemTemp.createTemp('gh_tomb_abc_');
    final dirB = Directory(p.join(rootDir.path, 'b'))..createSync();
    final dirC = Directory(p.join(rootDir.path, 'c'))..createSync();
    final tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
    _mockTempPathProvider(tmpDir);
    final isarB = await _openTestIsar(dirB, 'node_b');
    final isarC = await _openTestIsar(dirC, 'node_c');
    addTearDown(() async {
      await isarB.close(deleteFromDisk: true);
      await isarC.close(deleteFromDisk: true);
      if (await rootDir.exists()) {
        await rootDir.delete(recursive: true);
      }
    });

    final oldTime = DateTime.now().subtract(const Duration(minutes: 30));
    final deleteAtMs =
        oldTime.add(const Duration(minutes: 10)).millisecondsSinceEpoch;

    // 仅在 C 端预置将被 A 删除的旧道具与旧收藏夹、旧爆点分组，B 端为空白节点
    final mapB = GameMap(name: 'Mirage', backgroundPath: '');
    final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    await isarB.writeTxn(() async {
      await isarB.gameMaps.put(mapB);
      await isarB.mapLayers.put(layerB);
      mapB.layers.add(layerB);
      await mapB.layers.save();
    });

    final mapC = GameMap(name: 'Mirage', backgroundPath: '');
    final layerC = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    late FavoriteFolder cFolder;
    late ImpactGroup cGroup;
    late Grenade cGrenade;
    await isarC.writeTxn(() async {
      await isarC.gameMaps.put(mapC);
      await isarC.mapLayers.put(layerC);
      mapC.layers.add(layerC);
      await mapC.layers.save();
      cFolder = FavoriteFolder(
        mapId: mapC.id,
        name: 'A端已删收藏夹',
        nameKey: 'a端已删收藏夹',
        created: oldTime,
        updated: oldTime,
      );
      await isarC.favoriteFolders.put(cFolder);
      cGroup = ImpactGroup(
        name: 'A端已删分组',
        type: GrenadeType.smoke,
        impactXRatio: 0.4,
        impactYRatio: 0.5,
        layerId: layerC.id,
        created: oldTime,
        updated: oldTime,
      );
      await isarC.impactGroups.put(cGroup);
      cGrenade = Grenade(
        title: 'A端已删道具',
        type: GrenadeType.smoke,
        xRatio: 0.2,
        yRatio: 0.3,
        uniqueId: 'g-abc-deleted',
        created: oldTime,
        updated: oldTime,
      );
      await isarC.grenades.put(cGrenade);
      cGrenade.layer.value = layerC;
      await cGrenade.layer.save();
    });

    // A 端打包墓碑发给 B
    final pkgAB = p.join(rootDir.path, 'a_to_b.cs2pkg');
    final groupKey = buildImpactGroupTombstoneKey(
      mapName: 'Mirage',
      layerName: 'Default',
      type: GrenadeType.smoke,
      name: 'A端已删分组',
      impactXRatio: 0.4,
      impactYRatio: 0.5,
    );
    await packageFilesInIsolate(
      PackageParams(
        exportDirPath: p.join(rootDir.path, 'stage_ab'),
        zipPath: pkgAB,
        jsonData: jsonEncode({
          'schemaVersion': lanSyncSchemaVersion,
          'grenadeTombstones': [
            {
              'uniqueId': 'g-abc-deleted',
              'mapName': 'Mirage',
              'deletedAt': deleteAtMs,
            },
          ],
          'entityTombstones': [
            {
              'entityType': LanSyncEntityTombstoneType.favoriteFolder,
              'entityKey': 'mirage|a端已删收藏夹',
              'mapName': 'Mirage',
              'deletedAt': deleteAtMs,
              'payload': {'nameKey': 'a端已删收藏夹'},
            },
            {
              'entityType': LanSyncEntityTombstoneType.impactGroup,
              'entityKey': groupKey,
              'mapName': 'Mirage',
              'deletedAt': deleteAtMs,
              'payload': {
                'name': 'A端已删分组',
                'layerName': 'Default',
                'type': GrenadeType.smoke,
                'impactXRatio': 0.4,
                'impactYRatio': 0.5,
              },
            },
          ],
        }),
        filesToCopy: const [],
        schemaVersion: lanSyncSchemaVersion,
        packageType: packageTypeLanSync,
      ),
    );

    // B 端导入（B 端本地没有上述道具与实体）
    SharedPreferences.setMockInitialValues({});
    final serviceB = DataService(isarB);
    final previewB = await serviceB.previewPackage(
      pkgAB,
      mode: ImportPackageMode.lanSync,
      requireTrustedPackage: true,
    );
    expect(previewB, isNotNull);
    await serviceB.importFromPreview(
      previewB!,
      const {},
      mode: ImportPackageMode.lanSync,
    );

    // B 端应已持久化 A 的墓碑并从本地存储读取打包转交 C
    final storeB = LanSyncLocalStore();
    final bGrenadeTombs = await storeB.loadGrenadeTombstones();
    final bEntityTombs = await storeB.loadEntityTombstones();
    expect(bGrenadeTombs['g-abc-deleted']?.deletedAt, deleteAtMs);
    expect(bEntityTombs, hasLength(2));

    final pkgBC = await serviceB.buildLanSyncPackageToTemp(
      scopeType: 2,
      grenadeTombstones: bGrenadeTombs.values
          .map((e) => PackageGrenadeTombstoneData(
                uniqueId: e.uniqueId,
                mapName: e.mapName,
                deletedAt: e.deletedAt,
              ))
          .toList(growable: false),
      entityTombstones: bEntityTombs.values
          .map((e) => PackageEntityTombstoneData(
                entityType: e.entityType,
                entityKey: e.entityKey,
                mapName: e.mapName,
                deletedAt: e.deletedAt,
                payload: e.payload,
              ))
          .toList(growable: false),
    );

    // 切换至独立的 C 端状态并导入 B→C 同步包
    SharedPreferences.setMockInitialValues({});
    final serviceC = DataService(isarC);
    final previewC = await serviceC.previewPackage(
      pkgBC,
      mode: ImportPackageMode.lanSync,
      requireTrustedPackage: true,
    );
    expect(previewC, isNotNull);
    await serviceC.importFromPreview(
      previewC!,
      const {},
      mode: ImportPackageMode.lanSync,
    );

    expect(isarC.grenades.getSync(cGrenade.id), isNull);
    expect(isarC.favoriteFolders.getSync(cFolder.id), isNull);
    expect(isarC.impactGroups.getSync(cGroup.id), isNull);
    expect(
      (await LanSyncLocalStore().loadGrenadeTombstones())['g-abc-deleted']
          ?.deletedAt,
      deleteAtMs,
    );
  });

  test('packageFilesInIsolate 成功及失败路径均清理临时 exportDir 且不误删输出包', () async {
    final rootDir = await Directory.systemTemp.createTemp('gh_export_cleanup_');
    addTearDown(() async {
      if (await rootDir.exists()) {
        await rootDir.delete(recursive: true);
      }
    });

    // 成功路径：临时目录应被清理，外部输出 .cs2pkg 文件完整保留
    final successStageDir = Directory(p.join(rootDir.path, 'stage_ok'));
    final successZipPath = p.join(rootDir.path, 'out_ok.cs2pkg');
    await packageFilesInIsolate(
      PackageParams(
        exportDirPath: successStageDir.path,
        zipPath: successZipPath,
        jsonData: jsonEncode({'schemaVersion': exportSchemaVersion}),
        filesToCopy: const [],
        schemaVersion: exportSchemaVersion,
        packageType: packageTypeExport,
      ),
    );
    expect(successStageDir.existsSync(), isFalse);
    expect(File(successZipPath).existsSync(), isTrue);

    // 失败路径：zipPath 指向已存在目录引发创建失败后仍应清理临时 exportDir
    final failStageDir = Directory(p.join(rootDir.path, 'stage_fail'));
    final blockingDir = Directory(p.join(rootDir.path, 'bad_zip_target'))
      ..createSync();
    await expectLater(
      () => packageFilesInIsolate(
        PackageParams(
          exportDirPath: failStageDir.path,
          zipPath: blockingDir.path,
          jsonData: jsonEncode({'schemaVersion': exportSchemaVersion}),
          filesToCopy: const [],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      ),
      throwsA(anything),
    );
    expect(failStageDir.existsSync(), isFalse);
    expect(blockingDir.existsSync(), isTrue);

    // 防误删守卫：若 zipPath 位于 exportDir 内部则不删除 exportDir 与输出包
    final nestedStageDir = Directory(p.join(rootDir.path, 'stage_nested'));
    final nestedZipPath = p.join(nestedStageDir.path, 'inside.cs2pkg');
    await packageFilesInIsolate(
      PackageParams(
        exportDirPath: nestedStageDir.path,
        zipPath: nestedZipPath,
        jsonData: jsonEncode({'schemaVersion': exportSchemaVersion}),
        filesToCopy: const [],
        schemaVersion: exportSchemaVersion,
        packageType: packageTypeExport,
      ),
    );
    expect(nestedStageDir.existsSync(), isTrue);
    expect(File(nestedZipPath).existsSync(), isTrue);
  });

  test('导出与导入完整保留步骤顺序与 StepMedia.sortOrder，并同步更新跨楼层变更的 existing.layer',
      () async {
    final rootDir =
        await Directory.systemTemp.createTemp('gh_layer_and_sort_order_');
    final srcDir = Directory(p.join(rootDir.path, 'src'))..createSync();
    final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
    final srcIsar = await _openTestIsar(srcDir, 'src_sort');
    final dstIsar = await _openTestIsar(dstDir, 'dst_sort');
    addTearDown(() async {
      await srcIsar.close(deleteFromDisk: true);
      await dstIsar.close(deleteFromDisk: true);
      if (await rootDir.exists()) {
        await rootDir.delete(recursive: true);
      }
    });

    final mFirst = File(p.join(srcDir.path, 'media_first.jpg'))
      ..writeAsBytesSync([1, 2, 3]);
    final mSecond = File(p.join(srcDir.path, 'media_second.jpg'))
      ..writeAsBytesSync([4, 5, 6]);

    final tOld = DateTime(2026, 11, 20, 10);
    final tNew = tOld.add(const Duration(hours: 2));

    // 源端在 Lower 楼层且故意以乱序存入 Step 与 StepMedia，校验导出按 stepIndex 与 sortOrder 排序
    final srcMap = GameMap(name: 'Nuke', backgroundPath: '');
    final srcUpper = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
    final srcLower = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
    late Grenade srcGrenade;
    await srcIsar.writeTxn(() async {
      await srcIsar.gameMaps.put(srcMap);
      await srcIsar.mapLayers.putAll([srcUpper, srcLower]);
      srcMap.layers.addAll([srcUpper, srcLower]);
      await srcMap.layers.save();

      srcGrenade = Grenade(
        title: '跨层保序烟',
        type: GrenadeType.smoke,
        xRatio: 0.4,
        yRatio: 0.5,
        uniqueId: 'g-cross-layer-order',
        created: tOld,
        updated: tNew,
      );
      await srcIsar.grenades.put(srcGrenade);
      srcGrenade.layer.value = srcLower;
      await srcGrenade.layer.save();

      final stepLater =
          GrenadeStep(title: '第二步', description: '后执行', stepIndex: 2);
      final stepFirst =
          GrenadeStep(title: '第一步', description: '先执行', stepIndex: 0);
      await srcIsar.grenadeSteps.putAll([stepLater, stepFirst]);
      stepLater.grenade.value = srcGrenade;
      stepFirst.grenade.value = srcGrenade;
      await stepLater.grenade.save();
      await stepFirst.grenade.save();
      srcGrenade.steps.addAll([stepLater, stepFirst]);
      await srcGrenade.steps.save();

      final mediaOrder9 = StepMedia(
        localPath: mSecond.path,
        type: MediaType.image,
        sortOrder: 9,
      );
      final mediaOrder2 = StepMedia(
        localPath: mFirst.path,
        type: MediaType.image,
        sortOrder: 2,
      );
      await srcIsar.stepMedias.putAll([mediaOrder9, mediaOrder2]);
      mediaOrder9.step.value = stepFirst;
      mediaOrder2.step.value = stepFirst;
      await mediaOrder9.step.save();
      await mediaOrder2.step.save();
      stepFirst.medias.addAll([mediaOrder9, mediaOrder2]);
      await stepFirst.medias.save();
    });

    final bundle =
        await PackageExportEngine(srcIsar).buildExportBundle([srcGrenade]);
    final exportedSteps =
        (bundle.grenades.single['steps'] as List).cast<Map<String, dynamic>>();
    expect(exportedSteps.map((s) => s['index']).toList(), equals([0, 2]));
    final exportedMedias =
        (exportedSteps.first['medias'] as List).cast<Map<String, dynamic>>();
    expect(exportedMedias.map((m) => m['sortOrder']).toList(), equals([2, 9]));
    expect(
      exportedMedias.map((m) => m['path']).toList(),
      equals(['media_first.jpg', 'media_second.jpg']),
    );

    // 打包时故意打乱包内步骤与媒体数组顺序，校验导入端重新按 index 与 sortOrder 排序落库
    final pkgPath = p.join(rootDir.path, 'cross_layer_order.cs2pkg');
    final tamperedGrenade = Map<String, dynamic>.from(bundle.grenades.single);
    final reversedSteps = exportedSteps.reversed
        .map((s) => Map<String, dynamic>.from(s))
        .toList();
    reversedSteps.last['medias'] = exportedMedias.reversed.toList();
    tamperedGrenade['steps'] = reversedSteps;

    await packageFilesInIsolate(
      PackageParams(
        exportDirPath: p.join(rootDir.path, 'stage_sort'),
        zipPath: pkgPath,
        jsonData: jsonEncode({
          'schemaVersion': exportSchemaVersion,
          'grenades': [tamperedGrenade],
        }),
        filesToCopy: bundle.filesToZip.toList(),
        schemaVersion: exportSchemaVersion,
        packageType: packageTypeExport,
      ),
    );

    // 目标端既有同名同 UUID 道具最初位于 Upper 楼层
    final dstMap = GameMap(name: 'Nuke', backgroundPath: '');
    final dstUpper = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
    final dstLower = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
    late Grenade existingOnUpper;
    await dstIsar.writeTxn(() async {
      await dstIsar.gameMaps.put(dstMap);
      await dstIsar.mapLayers.putAll([dstUpper, dstLower]);
      dstMap.layers.addAll([dstUpper, dstLower]);
      await dstMap.layers.save();

      existingOnUpper = Grenade(
        title: '跨层保序烟旧版',
        type: GrenadeType.smoke,
        xRatio: 0.4,
        yRatio: 0.5,
        uniqueId: 'g-cross-layer-order',
        created: tOld,
        updated: tOld,
      );
      await dstIsar.grenades.put(existingOnUpper);
      existingOnUpper.layer.value = dstUpper;
      await existingOnUpper.layer.save();
    });

    final dstService = DataService(dstIsar);
    final preview = await dstService.previewPackage(pkgPath);
    expect(preview, isNotNull);
    await dstService.importFromPreview(preview!, {'g-cross-layer-order'});

    final updated = await dstIsar.grenades.get(existingOnUpper.id);
    expect(updated, isNotNull);
    await updated!.layer.load();
    expect(updated.layer.value?.id, dstLower.id);

    await updated.steps.load();
    final savedSteps = updated.steps.toList()
      ..sort((a, b) => a.stepIndex.compareTo(b.stepIndex));
    expect(savedSteps.map((s) => s.title).toList(), equals(['第一步', '第二步']));
    expect(savedSteps.map((s) => s.stepIndex).toList(), equals([0, 2]));

    await savedSteps.first.medias.load();
    final savedMedias = savedSteps.first.medias.toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    expect(savedMedias.map((m) => m.sortOrder).toList(), equals([2, 9]));
    expect(
      savedMedias.map((m) => File(m.localPath).readAsBytesSync()).toList(),
      equals([
        [1, 2, 3],
        [4, 5, 6],
      ]),
    );
  });

  test('普通导入部分勾选时不导入未选地图元数据，且更新已有道具时包内非收藏不抹除本地收藏与收藏夹', () async {
    final rootDir =
        await Directory.systemTemp.createTemp('gh_partial_normal_fav_');
    final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
    final dstIsar = await _openTestIsar(dstDir, 'partial_normal_fav');
    addTearDown(() async {
      await dstIsar.close(deleteFromDisk: true);
      if (await rootDir.exists()) {
        await rootDir.delete(recursive: true);
      }
    });

    SharedPreferences.setMockInitialValues({});
    final tOld = DateTime(2026, 11, 20, 10);
    final tNew = tOld.add(const Duration(minutes: 30));

    final mapA = GameMap(name: 'Mirage', backgroundPath: '');
    final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    late FavoriteFolder localFavFolder;
    late Grenade localG1;
    await dstIsar.writeTxn(() async {
      await dstIsar.gameMaps.put(mapA);
      await dstIsar.mapLayers.put(layerA);
      mapA.layers.add(layerA);
      await mapA.layers.save();
    });
    localFavFolder =
        await FavoriteFolderService(dstIsar).createFolder(mapA.id, '本地专享夹');
    await dstIsar.writeTxn(() async {
      localG1 = Grenade(
        title: 'A图旧标题',
        type: GrenadeType.smoke,
        xRatio: 0.2,
        yRatio: 0.2,
        uniqueId: 'g-selected-a',
        isFavorite: true,
        favoriteFolderId: localFavFolder.id,
        created: tOld,
        updated: tOld,
      );
      await dstIsar.grenades.put(localG1);
      localG1.layer.value = layerA;
      await localG1.layer.save();
    });

    final pkgPath = p.join(rootDir.path, 'partial_multi_map.cs2pkg');
    await packageFilesInIsolate(
      PackageParams(
        exportDirPath: p.join(rootDir.path, 'stage_partial'),
        zipPath: pkgPath,
        jsonData: jsonEncode({
          'schemaVersion': exportSchemaVersion,
          'maps': [
            {
              'mapName': 'UnselectedCustomMap',
              'backgroundPath': '',
              'iconPath': '',
              'layers': [
                {'name': 'Default', 'assetPath': '', 'sortOrder': 0},
              ],
            },
          ],
          'tags': [
            {
              'tagUuid': 'tag-unselected-map',
              'mapName': 'UnselectedCustomMap',
              'name': '未选图区域',
              'dimension': TagDimension.area,
              'colorValue': 0xFF4CAF50,
              'isSystem': false,
              'updatedAt': tNew.millisecondsSinceEpoch,
            },
          ],
          'areas': [
            {
              'tagUuid': 'tag-unselected-map',
              'mapName': 'UnselectedCustomMap',
              'layerName': 'Default',
              'name': '未选图区域',
              'colorValue': 0xFF4CAF50,
              'strokes': '[{"isShape":true,"points":[{"x":0.1,"y":0.1}]}]',
              'createdAt': tNew.millisecondsSinceEpoch,
              'updatedAt': tNew.millisecondsSinceEpoch,
            },
          ],
          'favoriteFolders': [
            {
              'mapName': 'UnselectedCustomMap',
              'name': '未选图收藏夹',
              'nameKey': '未选图收藏夹',
              'sortOrder': 0,
              'createdAt': tNew.millisecondsSinceEpoch,
              'updatedAt': tNew.millisecondsSinceEpoch,
            },
          ],
          'impactGroups': [
            {
              'mapName': 'UnselectedCustomMap',
              'layerName': 'Default',
              'name': '未选图爆点组',
              'type': GrenadeType.smoke,
              'impactXRatio': 0.5,
              'impactYRatio': 0.5,
              'createdAt': tNew.millisecondsSinceEpoch,
              'updatedAt': tNew.millisecondsSinceEpoch,
            },
          ],
          'grenades': [
            {
              'uniqueId': 'g-selected-a',
              'mapName': 'Mirage',
              'layerName': 'Default',
              'title': 'A图更新后标题',
              'type': GrenadeType.smoke,
              'team': TeamType.t,
              'x': 0.2,
              'y': 0.2,
              'isFavorite': false,
              'tagUuids': <String>[],
              'steps': <Map<String, dynamic>>[],
              'createdAt': tOld.millisecondsSinceEpoch,
              'updatedAt': tNew.millisecondsSinceEpoch,
            },
            {
              'uniqueId': 'g-unselected-b',
              'mapName': 'UnselectedCustomMap',
              'layerName': 'Default',
              'title': '未勾选地图道具',
              'type': GrenadeType.smoke,
              'team': TeamType.ct,
              'x': 0.3,
              'y': 0.3,
              'tagUuids': ['tag-unselected-map'],
              'steps': <Map<String, dynamic>>[],
              'createdAt': tNew.millisecondsSinceEpoch,
              'updatedAt': tNew.millisecondsSinceEpoch,
            },
          ],
        }),
        filesToCopy: const [],
        schemaVersion: exportSchemaVersion,
        packageType: packageTypeExport,
      ),
    );

    final dstService = DataService(dstIsar);
    final preview = await dstService.previewPackage(pkgPath);
    expect(preview, isNotNull);
    await dstService.importFromPreview(
      preview!,
      {'g-selected-a'},
      mode: ImportPackageMode.normal,
    );

    // 1) 已勾选道具标题更新，但本地既有收藏与收藏夹归属不被 isFavorite: false 抹除
    final reloadedG1 = await dstIsar.grenades.get(localG1.id);
    expect(reloadedG1?.title, 'A图更新后标题');
    expect(reloadedG1?.isFavorite, isTrue);
    expect(reloadedG1?.favoriteFolderId, localFavFolder.id);

    // 2) 未勾选地图及其任何元数据均不被导入落库
    expect(
      await dstIsar.gameMaps
          .filter()
          .nameEqualTo('UnselectedCustomMap')
          .findFirst(),
      isNull,
    );
    expect(
      await dstIsar.tags
          .filter()
          .tagUuidEqualTo('tag-unselected-map')
          .findAll(),
      isEmpty,
    );
    expect(await dstIsar.mapAreas.where().count(), 0);
    expect(
      await dstIsar.favoriteFolders.filter().nameEqualTo('未选图收藏夹').findAll(),
      isEmpty,
    );
    expect(await dstIsar.impactGroups.where().count(), 0);
  });

  test('applyEntityTombstones 自动忽略残缺墓碑，且同包先删后建清理过时旧墓碑', () async {
    final rootDir =
        await Directory.systemTemp.createTemp('gh_malformed_and_recreate_');
    final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
    final dstIsar = await _openTestIsar(dstDir, 'malformed_and_recreate');
    addTearDown(() async {
      await dstIsar.close(deleteFromDisk: true);
      if (await rootDir.exists()) {
        await rootDir.delete(recursive: true);
      }
    });

    SharedPreferences.setMockInitialValues({});
    final tOldDelete = DateTime(2026, 11, 20, 10);
    final tEntityNewer = tOldDelete.add(const Duration(minutes: 15));
    final tNewerKeepDelete = tEntityNewer.add(const Duration(minutes: 15));

    final map = GameMap(name: 'Mirage', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    late Tag keepTag;
    late MapArea keepArea;
    late FavoriteFolder keepFolder;
    late ImpactGroup keepGroup;
    await dstIsar.writeTxn(() async {
      await dstIsar.gameMaps.put(map);
      await dstIsar.mapLayers.put(layer);
      map.layers.add(layer);
      await map.layers.save();
      keepTag = Tag(
        tagUuid: 'keep-tag-uuid',
        name: '保留标签',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.area,
        mapId: map.id,
        updated: tOldDelete,
      );
      await dstIsar.tags.put(keepTag);
      keepArea = MapArea(
        name: '保留标签',
        colorValue: 0xFF4CAF50,
        strokes: '[]',
        mapId: map.id,
        layerId: layer.id,
        tagId: keepTag.id,
        createdAt: tOldDelete,
        updated: tOldDelete,
      );
      await dstIsar.mapAreas.put(keepArea);
      keepFolder = FavoriteFolder(
        mapId: map.id,
        name: '保留收藏夹',
        nameKey: '保留收藏夹',
        created: tOldDelete,
        updated: tOldDelete,
      );
      await dstIsar.favoriteFolders.put(keepFolder);
      keepGroup = ImpactGroup(
        name: '保留爆点组',
        type: GrenadeType.smoke,
        impactXRatio: 0.4,
        impactYRatio: 0.4,
        layerId: layer.id,
        created: tOldDelete,
        updated: tOldDelete,
      );
      await dstIsar.impactGroups.put(keepGroup);
    });

    // 1) 残缺墓碑（缺必填字段/非有限浮点/非法类型）全部安全跳过，既不删现有数据也不写本地存储
    final importer =
        PackageTombstoneAndMapImporter(dstIsar, MediaCleanupDelegate(dstIsar));
    final malformedPreview = PackagePreviewResult(
      grenadesByMap: const {},
      filePath: 'malformed.cs2pkg',
      memoryImages: const {},
      schemaVersion: lanSyncSchemaVersion,
      packageType: packageTypeLanSync,
      isTrustedPackage: true,
      isLegacyPackage: false,
      entityTombstones: [
        PackageEntityTombstoneData(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'keep-tag-uuid',
          mapName: 'Mirage',
          deletedAt: tNewerKeepDelete.millisecondsSinceEpoch,
          payload: const {'tagUuid': '   '},
        ),
        PackageEntityTombstoneData(
          entityType: LanSyncEntityTombstoneType.area,
          entityKey: 'keep-tag-uuid|default',
          mapName: 'Mirage',
          deletedAt: tNewerKeepDelete.millisecondsSinceEpoch,
          payload: const {'tagUuid': 'keep-tag-uuid', 'layerName': ''},
        ),
        PackageEntityTombstoneData(
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          entityKey: 'mirage|保留收藏夹',
          mapName: 'Mirage',
          deletedAt: tNewerKeepDelete.millisecondsSinceEpoch,
          payload: const {},
        ),
        PackageEntityTombstoneData(
          entityType: LanSyncEntityTombstoneType.impactGroup,
          entityKey: 'bad-impact-group',
          mapName: 'Mirage',
          deletedAt: tNewerKeepDelete.millisecondsSinceEpoch,
          payload: const {
            'layerName': 'Default',
            'name': '保留爆点组',
            'type': GrenadeType.smoke,
            'impactXRatio': double.nan,
            'impactYRatio': 0.4,
          },
        ),
        PackageEntityTombstoneData(
          entityType: 'unknown_type',
          entityKey: 'k',
          mapName: 'Mirage',
          deletedAt: tNewerKeepDelete.millisecondsSinceEpoch,
          payload: const {},
        ),
      ],
    );
    final malformedRes = await importer.applyEntityTombstones(malformedPreview);
    expect(malformedRes.deletedCount, 0);
    expect(malformedRes.skippedCount, 0);
    expect(await dstIsar.tags.get(keepTag.id), isNotNull);
    expect(await dstIsar.mapAreas.get(keepArea.id), isNotNull);
    expect(await dstIsar.favoriteFolders.get(keepFolder.id), isNotNull);
    expect(await dstIsar.impactGroups.get(keepGroup.id), isNotNull);
    expect(await LanSyncLocalStore().loadEntityTombstones(), isEmpty);

    // 2) 同包内“先删后建”清理过时旧墓碑（仅清理 deletedAt <= 新建实体 updatedAt 的旧墓碑）
    final store = LanSyncLocalStore();
    await store.upsertGrenadeTombstones([
      LanSyncGrenadeTombstoneEntry(
        uniqueId: 'g-recreated',
        mapName: 'Mirage',
        deletedAt: tOldDelete.millisecondsSinceEpoch,
      ),
      LanSyncGrenadeTombstoneEntry(
        uniqueId: 'g-keep-newer-tomb',
        mapName: 'Mirage',
        deletedAt: tNewerKeepDelete.millisecondsSinceEpoch,
      ),
    ]);
    final recreatedGroupKey = buildImpactGroupTombstoneKey(
      mapName: 'Mirage',
      layerName: 'Default',
      type: GrenadeType.smoke,
      name: '重建爆点组',
      impactXRatio: 0.5,
      impactYRatio: 0.5,
    );
    await store.upsertEntityTombstones([
      LanSyncEntityTombstoneEntry(
        entityType: LanSyncEntityTombstoneType.tag,
        entityKey: 'tag-recreated',
        mapName: 'Mirage',
        deletedAt: tOldDelete.millisecondsSinceEpoch,
        payload: const {'tagUuid': 'tag-recreated'},
      ),
      LanSyncEntityTombstoneEntry(
        entityType: LanSyncEntityTombstoneType.area,
        entityKey: 'tag-recreated|default',
        mapName: 'Mirage',
        deletedAt: tOldDelete.millisecondsSinceEpoch,
        payload: const {'tagUuid': 'tag-recreated', 'layerName': 'Default'},
      ),
      LanSyncEntityTombstoneEntry(
        entityType: LanSyncEntityTombstoneType.favoriteFolder,
        entityKey: 'mirage|重建收藏夹',
        mapName: 'Mirage',
        deletedAt: tOldDelete.millisecondsSinceEpoch,
        payload: const {'nameKey': '重建收藏夹'},
      ),
      LanSyncEntityTombstoneEntry(
        entityType: LanSyncEntityTombstoneType.impactGroup,
        entityKey: recreatedGroupKey,
        mapName: 'Mirage',
        deletedAt: tOldDelete.millisecondsSinceEpoch,
        payload: const {
          'name': '重建爆点组',
          'layerName': 'Default',
          'type': GrenadeType.smoke,
          'impactXRatio': 0.5,
          'impactYRatio': 0.5,
        },
      ),
    ]);

    final pkgPath = p.join(rootDir.path, 'delete_then_recreate.cs2pkg');
    await packageFilesInIsolate(
      PackageParams(
        exportDirPath: p.join(rootDir.path, 'stage_recreate'),
        zipPath: pkgPath,
        jsonData: jsonEncode({
          'schemaVersion': lanSyncSchemaVersion,
          'tags': [
            {
              'tagUuid': 'tag-recreated',
              'mapName': 'Mirage',
              'name': '重建区域',
              'dimension': TagDimension.area,
              'colorValue': 0xFF4CAF50,
              'isSystem': false,
              'updatedAt': tEntityNewer.millisecondsSinceEpoch,
            },
          ],
          'areas': [
            {
              'tagUuid': 'tag-recreated',
              'mapName': 'Mirage',
              'layerName': 'Default',
              'name': '重建区域',
              'colorValue': 0xFF4CAF50,
              'strokes': '[{"isShape":true,"points":[{"x":0.1,"y":0.1}]}]',
              'createdAt': tEntityNewer.millisecondsSinceEpoch,
              'updatedAt': tEntityNewer.millisecondsSinceEpoch,
            },
          ],
          'favoriteFolders': [
            {
              'mapName': 'Mirage',
              'name': '重建收藏夹',
              'nameKey': '重建收藏夹',
              'sortOrder': 1,
              'createdAt': tEntityNewer.millisecondsSinceEpoch,
              'updatedAt': tEntityNewer.millisecondsSinceEpoch,
            },
          ],
          'impactGroups': [
            {
              'mapName': 'Mirage',
              'layerName': 'Default',
              'name': '重建爆点组',
              'type': GrenadeType.smoke,
              'impactXRatio': 0.5,
              'impactYRatio': 0.5,
              'createdAt': tEntityNewer.millisecondsSinceEpoch,
              'updatedAt': tEntityNewer.millisecondsSinceEpoch,
            },
          ],
          'grenadeTombstones': [
            {
              'uniqueId': 'g-recreated',
              'mapName': 'Mirage',
              'deletedAt': tOldDelete.millisecondsSinceEpoch,
            },
          ],
          'entityTombstones': [
            {
              'entityType': LanSyncEntityTombstoneType.tag,
              'entityKey': 'tag-recreated',
              'mapName': 'Mirage',
              'deletedAt': tOldDelete.millisecondsSinceEpoch,
              'payload': {'tagUuid': 'tag-recreated'},
            },
          ],
          'grenades': [
            {
              'uniqueId': 'g-recreated',
              'mapName': 'Mirage',
              'layerName': 'Default',
              'title': '先删后建道具',
              'type': GrenadeType.smoke,
              'team': TeamType.t,
              'x': 0.3,
              'y': 0.3,
              'tagUuids': ['tag-recreated'],
              'steps': <Map<String, dynamic>>[],
              'createdAt': tEntityNewer.millisecondsSinceEpoch,
              'updatedAt': tEntityNewer.millisecondsSinceEpoch,
            },
          ],
        }),
        filesToCopy: const [],
        schemaVersion: lanSyncSchemaVersion,
        packageType: packageTypeLanSync,
      ),
    );

    final dstService = DataService(dstIsar);
    final preview = await dstService.previewPackage(
      pkgPath,
      mode: ImportPackageMode.lanSync,
      requireTrustedPackage: true,
    );
    expect(preview, isNotNull);
    await dstService.importFromPreview(
      preview!,
      {'g-recreated'},
      mode: ImportPackageMode.lanSync,
    );

    final remainingGrenadeTombs = await store.loadGrenadeTombstones();
    expect(remainingGrenadeTombs.containsKey('g-recreated'), isFalse);
    expect(
      remainingGrenadeTombs['g-keep-newer-tomb']?.deletedAt,
      tNewerKeepDelete.millisecondsSinceEpoch,
    );

    final remainingEntityTombs = await store.loadEntityTombstones();
    expect(remainingEntityTombs, isEmpty);
  });

  test('FavoriteFolderService 纯大小写改名不写墓碑、空 nameKey 历史唯一校验，且改名墓碑迁移收藏道具',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('gh_fav_case_and_migrate_');
    final isar = await _openTestIsar(tempDir, 'fav_case_and_migrate');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    SharedPreferences.setMockInitialValues({});
    final now = DateTime.now();
    final tOld = now.subtract(const Duration(hours: 2));
    final tDelete = now.add(const Duration(minutes: 20));
    final map = GameMap(name: 'Mirage', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    late FavoriteFolder legacyEmptyKeyFolder;
    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      map.layers.add(layer);
      await map.layers.save();
      legacyEmptyKeyFolder = FavoriteFolder(
        mapId: map.id,
        name: 'LegacyBox',
        nameKey: '',
        created: tOld,
        updated: tOld,
      );
      await isar.favoriteFolders.put(legacyEmptyKeyFolder);
    });

    final folderService = FavoriteFolderService(isar);
    final otherFolder = await folderService.createFolder(map.id, 'OtherBox');

    // 空 nameKey 历史记录仍按归一化名参与唯一性冲突校验
    await expectLater(
      () => folderService.renameFolder(otherFolder.id, 'legacybox'),
      throwsA(isA<StateError>()),
    );

    // 纯大小写改名更新显示名并保持 nameKey 不变，不写无意义改名墓碑
    await folderService.renameFolder(otherFolder.id, 'OTHERBOX');
    final caseUpdated = await isar.favoriteFolders.get(otherFolder.id);
    expect(caseUpdated?.name, 'OTHERBOX');
    expect(caseUpdated?.nameKey, 'otherbox');
    expect(await LanSyncLocalStore().loadEntityTombstones(), isEmpty);

    // 分别验证带 renamedToNameKey 的墓碑迁移到新建目标夹与已有目标夹
    final gToNew = Grenade(
      title: '迁移至新夹',
      type: GrenadeType.smoke,
      xRatio: 0.2,
      yRatio: 0.2,
      isFavorite: true,
      favoriteFolderId: legacyEmptyKeyFolder.id,
      created: tOld,
      updated: tOld,
    );
    final oldSourceToExisting =
        await folderService.createFolder(map.id, 'SourceBox');
    final gToExisting = Grenade(
      title: '迁移至已有夹',
      type: GrenadeType.flash,
      xRatio: 0.3,
      yRatio: 0.3,
      isFavorite: true,
      favoriteFolderId: oldSourceToExisting.id,
      created: tOld,
      updated: tOld,
    );
    await isar.writeTxn(() async {
      await isar.grenades.putAll([gToNew, gToExisting]);
    });

    final importer =
        PackageTombstoneAndMapImporter(isar, MediaCleanupDelegate(isar));
    final migratePreview = PackagePreviewResult(
      grenadesByMap: const {},
      filePath: 'fav_rename_migrate.cs2pkg',
      memoryImages: const {},
      schemaVersion: lanSyncSchemaVersion,
      packageType: packageTypeLanSync,
      isTrustedPackage: true,
      isLegacyPackage: false,
      entityTombstones: [
        PackageEntityTombstoneData(
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          entityKey: 'mirage|legacybox',
          mapName: 'Mirage',
          deletedAt: tDelete.millisecondsSinceEpoch,
          payload: const {
            'name': 'LegacyBox',
            'nameKey': 'legacybox',
            'renamedToName': 'NewTargetBox',
            'renamedToNameKey': 'newtargetbox',
          },
        ),
        PackageEntityTombstoneData(
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          entityKey: 'mirage|sourcebox',
          mapName: 'Mirage',
          deletedAt: tDelete.millisecondsSinceEpoch,
          payload: const {
            'name': 'SourceBox',
            'nameKey': 'sourcebox',
            'renamedToName': 'OTHERBOX',
            'renamedToNameKey': 'otherbox',
          },
        ),
      ],
    );
    final migrateResult = await importer.applyEntityTombstones(migratePreview);
    expect(migrateResult.deletedCount, 2);

    expect(await isar.favoriteFolders.get(legacyEmptyKeyFolder.id), isNull);
    expect(await isar.favoriteFolders.get(oldSourceToExisting.id), isNull);

    final createdTarget = await isar.favoriteFolders
        .filter()
        .mapIdEqualTo(map.id)
        .and()
        .nameKeyEqualTo('newtargetbox')
        .findFirst();
    expect(createdTarget, isNotNull);
    expect(createdTarget!.name, 'NewTargetBox');

    final reloadedGNew = await isar.grenades.get(gToNew.id);
    expect(reloadedGNew?.isFavorite, isTrue);
    expect(reloadedGNew?.favoriteFolderId, createdTarget.id);

    final reloadedGExisting = await isar.grenades.get(gToExisting.id);
    expect(reloadedGExisting?.isFavorite, isTrue);
    expect(reloadedGExisting?.favoriteFolderId, otherFolder.id);
  });

  test('CloudPackageService 下载流断流异常与主动取消时安全关闭 IOSink 并清理残损临时文件', () async {
    final tmpDir =
        await Directory.systemTemp.createTemp('gh_cloud_abort_cleanup_');
    _mockTempPathProvider(tmpDir);
    await HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final cancelGate = Completer<void>();
      Socket? hangSocket;
      addTearDown(() async {
        if (!cancelGate.isCompleted) {
          cancelGate.complete();
        }
        hangSocket?.destroy();
        await server.close(force: true);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      server.listen((req) async {
        if (req.uri.path == '/drop_stream.cs2pkg') {
          final socket = await req.response.detachSocket(writeHeaders: false);
          socket.add(
            utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: 10240\r\n\r\n'),
          );
          socket.add(List<int>.filled(64, 7));
          await socket.flush();
          socket.destroy();
          return;
        }
        if (req.uri.path == '/hang_for_cancel.cs2pkg') {
          final socket = await req.response.detachSocket(writeHeaders: false);
          hangSocket = socket;
          socket.add(
            utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: 10240\r\n\r\n'),
          );
          socket.add(List<int>.filled(64, 9));
          await socket.flush();
          await cancelGate.future;
          socket.destroy();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      // 1) 下载流中途断流抛错时应清理 .part 临时文件且不残留句柄占用
      final droppedResult = await CloudPackageService.downloadPackage(
        'http://127.0.0.1:${server.port}/drop_stream.cs2pkg',
      );
      expect(droppedResult, isNull);
      expect(tmpDir.listSync(), isEmpty);

      // 2) 下载过程中主动取消时应安全关闭 IOSink 并清理 .part 临时文件
      const cancelTaskKey = 'cloud_cancel_task_1';
      var progressFired = false;
      final cancelledPath = await CloudPackageService.downloadPackage(
        'http://127.0.0.1:${server.port}/hang_for_cancel.cs2pkg',
        taskKey: cancelTaskKey,
        onProgress: (_, __) {
          if (!progressFired) {
            progressFired = true;
            CloudPackageService.cancelDownload(cancelTaskKey);
          }
        },
      );
      if (!cancelGate.isCompleted) {
        cancelGate.complete();
      }
      expect(progressFired, isTrue);
      expect(cancelledPath, isNull);
      expect(tmpDir.listSync(), isEmpty);
    }, _DirectHttpOverrides());
  });

  group('第六轮媒体重定位、跨图收藏修正、旧包空安全与导入导出体验回归', () {
    test(
        'CloudPackageService 并发同名下载隔离于独占 .dl_* 子目录且 cleanupDownloadedFile 清理目录',
        () async {
      final tmpDir =
          await Directory.systemTemp.createTemp('gh_cloud_unique_dl_');
      _mockTempPathProvider(tmpDir);
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() async {
          await server.close(force: true);
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });

        server.listen((req) async {
          req.response.statusCode = HttpStatus.ok;
          req.response.add(utf8.encode('pkg:${req.uri.query}'));
          await req.response.close();
        });

        final paths = await Future.wait([
          CloudPackageService.downloadPackage(
            'http://127.0.0.1:${server.port}/same_pack.cs2pkg?v=1',
          ),
          CloudPackageService.downloadPackage(
            'http://127.0.0.1:${server.port}/same_pack.cs2pkg?v=2',
          ),
        ]);
        expect(paths[0], isNotNull);
        expect(paths[1], isNotNull);
        expect(paths[0], isNot(paths[1]));
        expect(p.basename(File(paths[0]!).parent.path), startsWith('.dl_'));
        expect(p.basename(File(paths[1]!).parent.path), startsWith('.dl_'));
        expect(File(paths[0]!).readAsStringSync(), 'pkg:v=1');
        expect(File(paths[1]!).readAsStringSync(), 'pkg:v=2');

        await CloudPackageService.cleanupDownloadedFile(paths[0]);
        await CloudPackageService.cleanupDownloadedFile(paths[1]);
        expect(tmpDir.listSync(), isEmpty);
      }, _DirectHttpOverrides());
    });

    test(
        'MigrationService.migrateMediaPathsToCurrentDirectory 支持多级子路径消歧与唯一文件名重定位',
        () async {
      final dataDir = await Directory.systemTemp.createTemp('gh_mig_media_');
      final isar = await _openTestIsar(
        dataDir,
        'mig_media_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close();
        if (await dataDir.exists()) {
          await dataDir.delete(recursive: true);
        }
      });

      final fileA = File(p.join(dataDir.path, 'packA', 'sub', 'shot.png'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(const [1, 2]);
      final fileB = File(p.join(dataDir.path, 'packB', 'sub', 'shot.png'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(const [3, 4]);
      final fileUnique = File(p.join(dataDir.path, 'nested', 'only_one.mp4'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(const [5, 6]);
      final assetIgnored =
          File(p.join(dataDir.path, 'flutter_assets', 'only_one.mp4'))
            ..createSync(recursive: true)
            ..writeAsBytesSync(const [7, 8]);
      expect(fileA.existsSync(), isTrue);
      expect(assetIgnored.existsSync(), isTrue);

      final mDisambiguate = StepMedia(
        localPath: r'C:\old_root\packB\sub\shot.png',
        type: MediaType.image,
      );
      final mUnique = StepMedia(
        localPath: r'D:\legacy_data\videos\only_one.mp4',
        type: MediaType.video,
      );
      final mKeepAsset = StepMedia(
        localPath: 'assets/demo/shot.png',
        type: MediaType.image,
      );
      await isar.writeTxn(() async {
        await isar.stepMedias.putAll([mDisambiguate, mUnique, mKeepAsset]);
      });

      final fixed =
          await MigrationService(isar).migrateMediaPathsToCurrentDirectory();
      expect(fixed, 2);
      expect(
        (await isar.stepMedias.get(mDisambiguate.id))!.localPath,
        fileB.path,
      );
      expect(
        (await isar.stepMedias.get(mUnique.id))!.localPath,
        fileUnique.path,
      );
      expect(
        (await isar.stepMedias.get(mKeepAsset.id))!.localPath,
        'assets/demo/shot.png',
      );
    });

    test('跨图更新修正 folder.mapId、大小写无关匹配地图/层与缺失字段旧包空安全', () async {
      final dbDir = await Directory.systemTemp.createTemp('gh_legacy_case_db_');
      final tmpDir =
          await Directory.systemTemp.createTemp('gh_legacy_case_tmp_');
      final isar = await _openTestIsar(
        dbDir,
        'legacy_case_${DateTime.now().microsecondsSinceEpoch}',
      );
      _mockTempPathProvider(tmpDir);
      addTearDown(() async {
        await isar.close();
        if (await dbDir.exists()) {
          await dbDir.delete(recursive: true);
        }
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final tOld = DateTime(2026, 11, 20, 8);
      final tNew = DateTime(2026, 11, 22, 8);
      late GameMap mirage;
      late MapLayer mirageLayer;
      late FavoriteFolder infernoFolder;
      late Grenade existingMirageGrenade;
      await isar.writeTxn(() async {
        mirage = GameMap(name: 'De_Mirage', backgroundPath: '');
        mirageLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final inferno = GameMap(name: 'De_Inferno', backgroundPath: '');
        final infernoLayer =
            MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.putAll([mirage, inferno]);
        await isar.mapLayers.putAll([mirageLayer, infernoLayer]);
        mirageLayer.map.value = mirage;
        infernoLayer.map.value = inferno;
        await mirageLayer.map.save();
        await infernoLayer.map.save();
        mirage.layers.add(mirageLayer);
        inferno.layers.add(infernoLayer);
        await mirage.layers.save();
        await inferno.layers.save();

        // 故意让 Mirage 的本地收藏道具错误指向 Inferno 的收藏夹，触发导入后跨图修正
        infernoFolder = FavoriteFolder(
          name: 'Inferno收藏夹',
          nameKey: 'inferno收藏夹',
          mapId: inferno.id,
          created: tOld,
          updated: tOld,
        );
        await isar.favoriteFolders.put(infernoFolder);
        existingMirageGrenade = Grenade(
          title: '待修正收藏夹烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.4,
          yRatio: 0.4,
          isFavorite: true,
          favoriteFolderId: infernoFolder.id,
          uniqueId: 'g-fix-fav-map',
          created: tOld,
          updated: tOld,
        );
        existingMirageGrenade.layer.value = mirageLayer;
        await isar.grenades.put(existingMirageGrenade);
        await existingMirageGrenade.layer.save();
        mirageLayer.grenades.add(existingMirageGrenade);
        await mirageLayer.grenades.save();
      });

      final pkgPath = p.join(tmpDir.path, 'legacy_case_nullsafe.cs2pkg');
      final encoder = ZipFileEncoder();
      encoder.create(pkgPath);
      encoder.addArchiveFile(
        ArchiveFile.string(
          'data.json',
          jsonEncode({
            'schemaVersion': 1,
            'grenades': [
              {
                'uniqueId': 'g-fix-fav-map',
                'title': '跨图收藏更新且大小写匹配',
                'type': GrenadeType.smoke,
                'mapName': 'de_mirage',
                'layerName': 'default',
                'x': 0.45,
                'y': 0.45,
                'updatedAt': tNew.millisecondsSinceEpoch,
                'steps': const [],
              },
              {
                'title': '缺失team和mapName旧包道具',
                'type': GrenadeType.flash,
                'x': 0.2,
                'y': 0.3,
                'steps': [
                  {'title': '第1步', 'description': '无媒体旧步骤'},
                ],
              },
              {
                'uniqueId': 'g-case-new-mirage',
                'title': '大小写匹配新增烟',
                'type': GrenadeType.molotov,
                'mapName': 'DE_MIRAGE',
                'layerName': 'DEFAULT',
                'x': 0.6,
                'y': 0.6,
                'updatedAt': tNew.millisecondsSinceEpoch,
                'steps': const [],
              },
            ],
          }),
        ),
      );
      await encoder.close();

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(pkgPath);
      expect(preview, isNotNull);
      expect(preview!.totalCount, 3);
      expect(preview.grenadesByMap.containsKey('Unknown'), isTrue);

      await dataService.importFromPreview(
        preview,
        collectImportableGrenadeIds(preview),
        mode: ImportPackageMode.normal,
      );

      final updatedG = await isar.grenades.get(existingMirageGrenade.id);
      expect(updatedG, isNotNull);
      expect(updatedG!.title, '跨图收藏更新且大小写匹配');
      expect(updatedG.isFavorite, isTrue);
      expect(updatedG.favoriteFolderId, isNotNull);
      expect(updatedG.favoriteFolderId, isNot(infernoFolder.id));
      final fixedFolder =
          await isar.favoriteFolders.get(updatedG.favoriteFolderId!);
      expect(fixedFolder?.mapId, mirage.id);

      final newMirageG = await isar.grenades
          .filter()
          .uniqueIdEqualTo('g-case-new-mirage')
          .findFirst();
      expect(newMirageG, isNotNull);
      expect(newMirageG!.team, TeamType.all);
      await newMirageG.layer.load();
      expect(newMirageG.layer.value?.id, mirageLayer.id);
    });

    testWidgets('PackageExportEngine 自定义导出文件名合法化与 .cs2pkg 去重且退场后无控制器已释放异常',
        (tester) async {
      late Directory dbDir;
      late Directory tmpDir;
      late Directory exportOutDir;
      late Isar isar;
      late Grenade grenade;
      await tester.runAsync(() async {
        dbDir = await Directory.systemTemp.createTemp('gh_exp_dlg_db_');
        tmpDir = await Directory.systemTemp.createTemp('gh_exp_dlg_tmp_');
        exportOutDir = await Directory.systemTemp.createTemp('gh_exp_dlg_out_');
        isar = await _openTestIsar(
          dbDir,
          'exp_dlg_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          grenade = Grenade(
            title: '导出命名测试',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.5,
            yRatio: 0.5,
            uniqueId: 'g-export-name-1',
          );
          grenade.layer.value = layer;
          await isar.grenades.put(grenade);
          await grenade.layer.save();
          layer.grenades.add(grenade);
          await layer.grenades.save();
        });
      });
      _mockTempPathProvider(tmpDir);
      FilePicker.platform = _FakeExportDirFilePicker(exportOutDir.path);
      addTearDown(() async {
        FilePicker.platform = FilePickerWindows();
        await tester.runAsync(() async {
          await isar.close();
          for (final d in [dbDir, tmpDir, exportOutDir]) {
            if (await d.exists()) {
              await d.delete(recursive: true);
            }
          }
        });
      });

      late BuildContext hostContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                hostContext = context;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );

      var exportDone = false;
      Object? exportErr;
      final exportFuture = PackageExportEngine(isar)
          .exportSelectedGrenades(hostContext, [grenade]).then(
        (_) => exportDone = true,
        onError: (Object e) {
          exportErr = e;
          exportDone = true;
        },
      );
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump(const Duration(milliseconds: 40));
        if (find.text('导出文件').evaluate().isNotEmpty) break;
      }
      expect(find.text('导出文件'), findsOneWidget);

      await tester.enterText(
        find.byType(TextField),
        '  bad:name/pack.cs2pkg.CS2PKG  ',
      );
      await tester.pump();
      await tester.tap(find.text('选择位置'));
      await tester.pump();
      for (var i = 0; i < 60 && !exportDone; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
      await exportFuture;
      expect(exportErr, isNull);
      expect(exportDone, isTrue);
      await tester.pump(const Duration(milliseconds: 350));

      expect(tester.takeException(), isNull);
      final savedFile = File(p.join(exportOutDir.path, 'bad_name_pack.cs2pkg'));
      expect(savedFile.existsSync(), isTrue);
      expect(
        File(p.join(exportOutDir.path, 'bad_name_pack.cs2pkg.cs2pkg'))
            .existsSync(),
        isFalse,
      );
    });

    testWidgets(
        'R19-S1-01: _showMobileExportSheet 与 _ExportFileNameDialog 同帧连点及校验失败后提交不弹出底层路由',
        (tester) async {
      late Directory dbDir;
      late Directory tmpDir;
      late Isar isar;
      await tester.runAsync(() async {
        dbDir = await Directory.systemTemp.createTemp('gh_exp_guard_db_');
        tmpDir = await Directory.systemTemp.createTemp('gh_exp_guard_tmp_');
        isar = await _openTestIsar(
          dbDir,
          'exp_guard_${DateTime.now().microsecondsSinceEpoch}',
        );
      });
      var shareCalls = 0;
      const shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(shareChannel, (call) async {
        if (call.method == 'share') {
          shareCalls++;
        }
        return 'dev.fluttercommunity.plus/share/success';
      });
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(shareChannel, null);
        await tester.runAsync(() async {
          await isar.close();
          for (final d in [dbDir, tmpDir]) {
            if (await d.exists()) {
              await d.delete(recursive: true);
            }
          }
        });
      });

      late BuildContext hostContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (rootCtx) => Center(
                child: ElevatedButton(
                  onPressed: () {
                    Navigator.of(rootCtx).push(
                      MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                          body: Builder(
                            builder: (ctx) {
                              hostContext = ctx;
                              return const Center(
                                child: Text('EXPORT_HOST_PAGE'),
                              );
                            },
                          ),
                        ),
                      ),
                    );
                  },
                  child: const Text('OPEN_EXPORT_HOST'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OPEN_EXPORT_HOST'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('EXPORT_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);

      final engine = PackageExportEngine(isar);

      Future<void> waitFuture(Future<void> future) async {
        var done = false;
        Object? err;
        future.then(
          (_) => done = true,
          onError: (Object e) {
            err = e;
            done = true;
          },
        );
        for (var i = 0; i < 60 && !done; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(done, isTrue);
        if (err != null) throw err!;
      }

      // 1) _showMobileExportSheet：系统分享同帧连点及切换选项仅闭合底部面板
      final shareZipPath = p.join(tmpDir.path, 'mobile_share.cs2pkg');
      File(shareZipPath).writeAsBytesSync(const [1, 2, 3]);
      final shareSheetFuture =
          engine.showMobileExportSheetForTest(hostContext, shareZipPath);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('系统分享 (微信/QQ)'));
      await tester.tap(find.text('系统分享 (微信/QQ)'), warnIfMissed: false);
      await tester.tap(find.text('保存到文件夹'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('系统分享 (微信/QQ)'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 350));
      await waitFuture(shareSheetFuture);
      expect(shareCalls, 1);
      expect(find.text('EXPORT_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);

      // 2) _showMobileExportSheet：保存到文件夹同帧连点仅打开一层文件名弹窗
      final saveZipPath = p.join(tmpDir.path, 'mobile_save.cs2pkg');
      File(saveZipPath).writeAsBytesSync(const [4, 5, 6]);
      var saveSheetDone = false;
      final saveSheetFuture = engine
          .showMobileExportSheetForTest(hostContext, saveZipPath)
          .whenComplete(() => saveSheetDone = true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('保存到文件夹'));
      await tester.tap(find.text('保存到文件夹'), warnIfMissed: false);
      await tester.tap(find.text('系统分享 (微信/QQ)'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 350));
      expect(saveSheetDone, isFalse);
      expect(find.text('选择导出方式'), findsNothing);
      expect(find.text('导出文件'), findsOneWidget);
      expect(find.text('EXPORT_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);

      // 3) _ExportFileNameDialog：取消按钮同帧连点不弹出底层路由
      await tester.tap(find.text('取消'));
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await tester.tap(find.text('选择位置'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 350));
      await waitFuture(saveSheetFuture);
      expect(find.text('导出文件'), findsNothing);
      expect(find.text('EXPORT_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);

      // 4) _ExportFileNameDialog：校验失败不锁死，修正后 onSubmitted 与同帧点击仅闭合弹窗
      final submitDialogFuture = engine.showExportFileNameDialogForTest(
        hostContext,
        defaultFileName: 'initial_pack',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(TextField), '   ');
      await tester.pump();
      await tester.tap(find.text('选择位置'));
      await tester.pump();
      expect(find.text('请输入有效的文件名'), findsOneWidget);
      expect(find.text('导出文件'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '  fixed_pack.cs2pkg  ');
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.tap(find.text('选择位置'), warnIfMissed: false);
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('选择位置'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 350));
      expect(await submitDialogFuture, 'fixed_pack');
      expect(find.text('导出文件'), findsNothing);
      expect(find.text('EXPORT_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('ImportScreen URL 导入防重入、dispose 取消活跃下载与跳转在线道具库返回后刷新历史',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dbDir;
      late Directory tmpDir;
      late Isar isar;
      await tester.runAsync(() async {
        dbDir = await Directory.systemTemp.createTemp('gh_import_scr_db_');
        tmpDir = await Directory.systemTemp.createTemp('gh_import_scr_tmp_');
        isar = await _openTestIsar(
          dbDir,
          'import_scr_${DateTime.now().microsecondsSinceEpoch}',
        );
      });
      _mockTempPathProvider(tmpDir);
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close();
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        var downloadHits = 0;
        final downloadGate = Completer<void>();
        Socket? activeSocket;
        final server = await tester.runAsync(
          () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        );
        final origIndexBaseUrl = CloudPackageService.kIndexBaseUrl;
        CloudPackageService.kIndexBaseUrl = 'http://127.0.0.1:${server!.port}/';
        addTearDown(() async {
          CloudPackageService.kIndexBaseUrl = origIndexBaseUrl;
          if (!downloadGate.isCompleted) {
            downloadGate.complete();
          }
          activeSocket?.destroy();
          await tester.runAsync(() => server.close(force: true));
        });

        server.listen((req) async {
          if (req.uri.path == '/index.json') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({'version': 1, 'packages': []}));
            await req.response.close();
            return;
          }
          if (req.uri.path == '/slow_pack.cs2pkg') {
            downloadHits++;
            final socket = await req.response.detachSocket(writeHeaders: false);
            activeSocket = socket;
            socket.add(
              utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: 4096\r\n\r\n'),
            );
            socket.add(List<int>.filled(32, 1));
            await socket.flush();
            await downloadGate.future;
            socket.destroy();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: const MaterialApp(home: ImportScreen()),
          ),
        );
        await tester.pumpAndSettle();

        // 1) 跳转浏览在线道具库期间写入新导入历史，返回后页面自动刷新历史标签页
        await tester.tap(find.text('浏览在线道具库'));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('在线道具库').evaluate().isNotEmpty) break;
        }
        await tester.runAsync(() async {
          await isar.writeTxn(() async {
            await isar.importHistorys.put(
              ImportHistory(
                fileName: 'cloud_refreshed_pack.cs2pkg',
                importedAt: DateTime(2026, 11, 25, 12),
                newCount: 3,
                updatedCount: 1,
                skippedCount: 0,
              ),
            );
          });
        });
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();

        await tester.tap(find.text('导入历史'));
        await tester.pumpAndSettle();
        for (var i = 0; i < 20; i++) {
          if (find.text('cloud_refreshed_pack.cs2pkg').evaluate().isNotEmpty) {
            break;
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump();
        }
        expect(find.text('cloud_refreshed_pack.cs2pkg'), findsOneWidget);

        // 2) 切回导入页输入 URL 连续点击导入防重入，且卸载页面时取消活跃下载并清理临时目录
        await tester.tap(find.text('导入文件'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byType(TextField),
          'http://127.0.0.1:${server.port}/slow_pack.cs2pkg',
        );
        final importUrlButton = find.widgetWithText(ElevatedButton, '导入');
        expect(importUrlButton, findsOneWidget);
        await tester.tap(importUrlButton);
        await tester.pump();
        for (var i = 0; i < 40 && downloadHits == 0; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        expect(importUrlButton, findsNothing);
        // 再次提交 URL 输入框校验 _isUrlImporting 防重入
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        expect(downloadHits, 1);

        await tester.pumpWidget(const SizedBox.shrink());
        if (!downloadGate.isCompleted) {
          downloadGate.complete();
        }
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (tmpDir.listSync().isEmpty) break;
        }
        expect(tmpDir.listSync(), isEmpty);
      }, _DirectHttpOverrides());
    });
  });

  group('第七轮多子目录同名打包、损坏包、云包异常与导出分享回归', () {
    test(
        '多子目录同名及仅大小写不同媒体在 PackageExportEngine、LanSyncPackageBuilder 与 packageFilesInIsolate 均独立保留',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_multi_dir_img_');
      final isarA = await _openTestIsar(tempDir, 'multi_dir_a');
      final isarB = await _openTestIsar(tempDir, 'multi_dir_b');
      addTearDown(() async {
        await isarA.close(deleteFromDisk: true);
        await isarB.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final dirA = Directory(p.join(tempDir.path, 'sub_a'))..createSync();
      final dirB = Directory(p.join(tempDir.path, 'sub_b'))..createSync();
      final dirC = Directory(p.join(tempDir.path, 'sub_c'))..createSync();
      final bytesA = utf8.encode('IMAGE_CONTENT_A_111');
      final bytesB = utf8.encode('IMAGE_CONTENT_B_222222');
      final bytesC = utf8.encode('IMAGE_CONTENT_C_333333333');
      final fileA = File(p.join(dirA.path, 'Shot.png'))
        ..writeAsBytesSync(bytesA);
      final fileB = File(p.join(dirB.path, 'Shot.png'))
        ..writeAsBytesSync(bytesB);
      final fileC = File(p.join(dirC.path, 'shot.png'))
        ..writeAsBytesSync(bytesC);

      // 验证 PackageArchiveNameAllocator 按路径隔离且忽略文件名大小写生成唯一归档名
      final allocator = PackageArchiveNameAllocator();
      final nameA = allocator.allocate(fileA.path);
      final nameB = allocator.allocate(fileB.path);
      final nameC = allocator.allocate(fileC.path);
      expect(
        {nameA.toLowerCase(), nameB.toLowerCase(), nameC.toLowerCase()},
        hasLength(3),
      );
      expect(allocator.allocate(fileA.path), nameA);

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final grenade = Grenade(
        title: '多图同源烟',
        type: GrenadeType.smoke,
        team: TeamType.t,
        xRatio: 0.4,
        yRatio: 0.5,
        uniqueId: 'multi-dir-media-g1',
      );
      final step = GrenadeStep(title: '步骤1', description: '说明', stepIndex: 0);
      final mediaA =
          StepMedia(localPath: fileA.path, type: MediaType.image, sortOrder: 0);
      final mediaB =
          StepMedia(localPath: fileB.path, type: MediaType.image, sortOrder: 1);
      final mediaC =
          StepMedia(localPath: fileC.path, type: MediaType.image, sortOrder: 2);
      await isarA.writeTxn(() async {
        await isarA.gameMaps.put(map);
        await isarA.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        await isarA.grenades.put(grenade);
        grenade.layer.value = layer;
        await grenade.layer.save();
        await isarA.grenadeSteps.put(step);
        grenade.steps.add(step);
        await grenade.steps.save();
        await isarA.stepMedias.putAll([mediaA, mediaB, mediaC]);
        step.medias.addAll([mediaA, mediaB, mediaC]);
        await step.medias.save();
      });

      final engine = PackageExportEngine(isarA);
      final exportBundle = await engine.buildExportBundle([grenade]);
      final exportZipPath = p.join(tempDir.path, 'export_multi_media.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_export_multi'),
          zipPath: exportZipPath,
          jsonData: jsonEncode(exportBundle.toJson()),
          filesToCopy: exportBundle.filesToZip.toList(),
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
          archiveNameBySourcePath: exportBundle.archiveNameBySourcePath,
        ),
      );

      final lanBuilder = LanSyncPackageBuilder(isarA, engine);
      final lanBundle = await lanBuilder.buildLanSyncBundle([grenade]);
      final lanZipPath = p.join(tempDir.path, 'lan_multi_media.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_lan_multi'),
          zipPath: lanZipPath,
          jsonData: jsonEncode(lanBundle.toJson()),
          filesToCopy: lanBundle.filesToZip.toList(),
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
          archiveNameBySourcePath: lanBundle.archiveNameBySourcePath,
        ),
      );

      // 验证常规导出包与 LAN 同步包导入后三份不同内容的同/异大小写媒体全部独立保留
      final dataB = DataService(isarB);
      final exportPreview = await dataB.previewPackage(exportZipPath);
      expect(exportPreview, isNotNull);
      await dataB.importFromPreview(
        exportPreview!,
        collectImportableGrenadeIds(exportPreview),
      );

      final importedGrenade = await isarB.grenades
          .filter()
          .uniqueIdEqualTo('multi-dir-media-g1')
          .findFirst();
      expect(importedGrenade, isNotNull);
      await importedGrenade!.steps.load();
      await importedGrenade.steps.first.medias.load();
      final importedMedias = importedGrenade.steps.first.medias.toList()
        ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
      expect(importedMedias, hasLength(3));
      expect(File(importedMedias[0].localPath).readAsBytesSync(), bytesA);
      expect(File(importedMedias[1].localPath).readAsBytesSync(), bytesB);
      expect(File(importedMedias[2].localPath).readAsBytesSync(), bytesC);

      final lanPreview = await DataService(isarB).previewPackage(
        lanZipPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(lanPreview, isNotNull);
      expect(
        lanPreview!.packageFileHashes.keys,
        unorderedEquals(['Shot.png', 'Shot_2.png', 'shot_3.png']),
      );
    });

    test(
        '损坏 .cs2pkg 返回 null，浮点时间戳与空串 uniqueId 正常解析导入，主名严格清洗，MigrationService 相对路径固化',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_corrupt_mig_');
      final isarDir = Directory(p.join(tempDir.path, 'data'))..createSync();
      final isar = await _openTestIsar(isarDir, 'corrupt_mig');
      final mirage = GameMap(name: 'Mirage', backgroundPath: '');
      final defaultLayer =
          MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(mirage);
        await isar.mapLayers.put(defaultLayer);
        mirage.layers.add(defaultLayer);
        await mirage.layers.save();
      });
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final brokenPkg = File(p.join(tempDir.path, 'broken.cs2pkg'))
        ..writeAsStringSync('not-a-valid-zip-bytes');
      final dataService = DataService(isar);
      expect(await dataService.previewPackage(brokenPkg.path), isNull);

      // 构造含浮点时间戳和空字符串 uniqueId 的包验证宽松解析与自动分配 ID
      final floatPkgPath = p.join(tempDir.path, 'float_and_empty_uid.cs2pkg');
      final encoder = ZipFileEncoder();
      encoder.create(floatPkgPath);
      encoder.addArchiveFile(
        ArchiveFile.string(
          'data.json',
          jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'grenades': [
              {
                'uniqueId': '',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': '浮点与空ID烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'x': 0.4,
                'y': 0.6,
                'createdAt': 1700000000123.75,
                'updatedAt': 1700000000999.25,
                'steps': const [],
              },
            ],
          }),
        ),
      );
      await encoder.close();

      final floatPreview = await dataService.previewPackage(floatPkgPath);
      expect(floatPreview, isNotNull);
      expect(floatPreview!.totalCount, 1);
      final parsedItem = floatPreview.grenadesByMap.values.single.single;
      expect(parsedItem.uniqueId, isNotEmpty);
      await dataService.importFromPreview(
        floatPreview,
        {parsedItem.uniqueId},
      );
      final savedGrenades = await isar.grenades.where().findAll();
      expect(savedGrenades, hasLength(1));
      expect(savedGrenades.single.uniqueId, isNotEmpty);

      // 验证导出/云包/接收包文件名主名严格清洗保留字、控制字符、.. 及重复后缀
      expect(sanitizePackageFileStem('NUL'), '');
      expect(sanitizePackageFileStem('con.cs2pkg'), '');
      expect(sanitizePackageFileStem('..'), '');
      expect(
        sanitizePackageFileStem('pack\x00name\n.cs2pkg.cs2pkg '),
        'packname',
      );
      expect(
        sanitizePackageFileName(
          'AUX.cs2pkg',
          fallbackFileName: 'package.cs2pkg',
        ),
        'package.cs2pkg',
      );

      // 验证 MigrationService 将已落于 dataDir 的相对媒体路径固化为绝对规范路径
      final subMediaDir = Directory(p.join(isarDir.path, 'media'))
        ..createSync();
      final actualFile = File(p.join(subMediaDir.path, 'step_fixed.png'))
        ..writeAsBytesSync(const [1, 2, 3, 4]);
      final media = StepMedia(
        localPath: p.join('media', 'step_fixed.png'),
        type: MediaType.image,
        sortOrder: 0,
      );
      await isar.writeTxn(() async {
        await isar.stepMedias.put(media);
      });
      final migrated =
          await MigrationService(isar).migrateMediaPathsToCurrentDirectory();
      expect(migrated, 1);
      final updatedMedia = await isar.stepMedias.get(media.id);
      expect(p.isAbsolute(updatedMedia!.localPath), isTrue);
      expect(p.normalize(updatedMedia.localPath), p.normalize(actualFile.path));
    });

    testWidgets('CloudPackageService UTF-8 索引解码与流断清理、仅跳过较旧版本不误标云包已导',
        (tester) async {
      await HttpOverrides.runWithHttpOverrides(() async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        late HttpServer server;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_cloud_export_');
          _mockTempPathProvider(tempDir);
          isar = await _openTestIsar(
            tempDir,
            'cloud_export_${DateTime.now().microsecondsSinceEpoch}',
          );
          final mapA = GameMap(name: 'Mirage', backgroundPath: '');
          final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final g1 = Grenade(
            uniqueId: 'cloud-g1',
            title: '本地更新烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.2,
          )..updatedAt = DateTime(2026, 11, 25, 12);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(mapA);
            await isar.mapLayers.put(layerA);
            mapA.layers.add(layerA);
            await mapA.layers.save();
            await isar.grenades.put(g1);
            g1.layer.value = layerA;
            await g1.layer.save();
          });
        });

        final pkgOlderPath = p.join(tempDir.path, 'cloud_mixed.cs2pkg');
        late List<int> mixedPkgBytes;
        await tester.runAsync(() async {
          await packageFilesInIsolate(
            PackageParams(
              exportDirPath: p.join(tempDir.path, 'stage_cloud_mix'),
              zipPath: pkgOlderPath,
              jsonData: jsonEncode({
                'schemaVersion': exportSchemaVersion,
                'grenades': [
                  {
                    'uniqueId': 'cloud-g1',
                    'title': '云端待更旧版本',
                    'type': GrenadeType.smoke,
                    'team': TeamType.t,
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'x': 0.2,
                    'y': 0.2,
                    'createdAt': DateTime(2026, 11, 20).millisecondsSinceEpoch,
                    'updatedAt': DateTime(2026, 11, 22).millisecondsSinceEpoch,
                    'steps': const [],
                  },
                  {
                    'uniqueId': 'cloud-g3-remain',
                    'title': '另一道具',
                    'type': GrenadeType.he,
                    'team': TeamType.ct,
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'x': 0.6,
                    'y': 0.6,
                    'createdAt': DateTime(2026, 11, 25).millisecondsSinceEpoch,
                    'updatedAt':
                        DateTime(2026, 11, 25, 13).millisecondsSinceEpoch,
                    'steps': const [],
                  },
                ],
              }),
              filesToCopy: const [],
              schemaVersion: exportSchemaVersion,
              packageType: packageTypeExport,
            ),
          );
          mixedPkgBytes = await File(pkgOlderPath).readAsBytes();
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server.listen((req) async {
            if (req.uri.path.endsWith('index.json')) {
              // 不声明 charset 头，强制校验 fetchIndex 使用 utf8.decode(bodyBytes) 解码中文
              req.response.headers
                  .set('content-type', 'application/octet-stream');
              req.response.add(
                utf8.encode(
                  jsonEncode({
                    'version': 1,
                    'packages': [
                      {
                        'id': 'pkg_utf8_1',
                        'name': '中文道具包_测试',
                        'description': '含中文说明的包',
                        'author': '作者甲',
                        'map': 'mirage',
                        'version': '2.0.0',
                        'updated': '2026-11-25',
                        'url':
                            'http://127.0.0.1:${server.port}/packs/mixed.cs2pkg',
                      },
                    ],
                  }),
                ),
              );
              await req.response.close();
              return;
            }
            if (req.uri.path.endsWith('broken_stream.cs2pkg')) {
              final socket =
                  await req.response.detachSocket(writeHeaders: false);
              socket.add(
                utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: 4096\r\n\r\n'),
              );
              socket.add(const [1, 2, 3, 4]);
              await socket.flush();
              socket.destroy();
              return;
            }
            req.response.contentLength = mixedPkgBytes.length;
            req.response.add(mixedPkgBytes);
            await req.response.close();
          });
        });

        final prevBaseUrl = CloudPackageService.kIndexBaseUrl;
        CloudPackageService.kIndexBaseUrl = 'http://127.0.0.1:${server.port}/';
        addTearDown(() async {
          CloudPackageService.kIndexBaseUrl = prevBaseUrl;
          await tester.runAsync(() async {
            await server.close(force: true);
            await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        await tester.runAsync(() async {
          // 1) UTF-8 bodyBytes 索引解码
          final fetched = await CloudPackageService.fetchIndex();
          expect(fetched, isNotNull);
          expect(fetched!.packages.single.name, '中文道具包_测试');

          // 2) 下载流中断清理 .part 与临时目录不残留
          final dlFailed = await CloudPackageService.downloadFromUrl(
            'http://127.0.0.1:${server.port}/broken_stream.cs2pkg',
          );
          expect(dlFailed, isNull);
          expect(
            tempDir
                .listSync()
                .where((e) => p.basename(e.path).startsWith('.dl_')),
            isEmpty,
          );

          // 3) DataService 返回 '未导入：跳过 1 个较旧版本' 校验
          final dataService = DataService(isar);
          final previewForOld = await dataService.previewPackage(pkgOlderPath);
          expect(previewForOld, isNotNull);
          final skipRes = await dataService.importFromPreview(
            previewForOld!,
            const {'cloud-g1'},
          );
          expect(skipRes, '未导入：跳过 1 个较旧版本');

          // 让 cloud-g1 在首次打开预览时判定为可更新
          await isar.writeTxn(() async {
            final g1 = await isar.grenades
                .filter()
                .uniqueIdEqualTo('cloud-g1')
                .findFirst();
            g1!.updatedAt = DateTime(2026, 11, 20);
            await isar.grenades.put(g1);
          });
        });

        // 4) CloudPackagesScreen 收到 '未导入：...' 时不误标已导入
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: const MaterialApp(home: CloudPackagesScreen()),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (find.text('中文道具包_测试').evaluate().isNotEmpty) break;
        }
        expect(find.text('中文道具包_测试'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.download));
        await tester.pump();
        for (var i = 0; i < 120; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump();
          if (find.byType(ImportPreviewScreen).evaluate().isNotEmpty &&
              find.text('云端待更旧版本').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.byType(ImportPreviewScreen), findsOneWidget);

        // 确认导入前把本地 cloud-g1 改为最新时间并只选它，触发 '未导入：跳过 1 个较旧版本'
        await tester.runAsync(() async {
          await isar.writeTxn(() async {
            final g1 = await isar.grenades
                .filter()
                .uniqueIdEqualTo('cloud-g1')
                .findFirst();
            g1!.updatedAt = DateTime(2026, 11, 25, 14);
            await isar.grenades.put(g1);
          });
        });
        final secondTileCheck = find.descendant(
          of: find.ancestor(
            of: find.text('另一道具'),
            matching: find.byType(ListTile),
          ),
          matching: find.byType(Checkbox),
        );
        await tester.tap(secondTileCheck);
        await tester.pump();
        await tester.tap(find.textContaining('确认导入'));
        await tester.pump();

        for (var i = 0; i < 160; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (find.byType(CloudPackagesScreen).evaluate().isNotEmpty &&
              find.byType(ImportPreviewScreen).evaluate().isEmpty &&
              find.textContaining('未导入：跳过').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(
          await CloudPackageService.getLastImportedVersion('pkg_utf8_1'),
          isNull,
        );
        expect(find.textContaining('未导入：跳过'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });

    testWidgets('ExportSelectScreen 切图重置类型筛选，ShareScreen 空库按图分享提示',
        (tester) async {
      late Directory tempDir;
      late Isar isar;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_export_share_');
        isar = await _openTestIsar(
          tempDir,
          'export_share_${DateTime.now().microsecondsSinceEpoch}',
        );
        final mapA = GameMap(name: 'Mirage', backgroundPath: '');
        final mapB = GameMap(name: 'Inferno', backgroundPath: '');
        final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          uniqueId: 'exp-g1',
          title: '待导烟雾',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        final g2 = Grenade(
          uniqueId: 'exp-g2',
          title: '待导闪光',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.5,
          yRatio: 0.5,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.putAll([mapA, mapB]);
          await isar.mapLayers.putAll([layerA, layerB]);
          mapA.layers.add(layerA);
          mapB.layers.add(layerB);
          await mapA.layers.save();
          await mapB.layers.save();
          await isar.grenades.putAll([g1, g2]);
          g1.layer.value = layerA;
          g2.layer.value = layerB;
          await g1.layer.save();
          await g2.layer.save();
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
          key: const ValueKey('export_select_scope'),
          overrides: [isarProvider.overrideWithValue(isar)],
          child: const MaterialApp(
            key: ValueKey('export_select_app'),
            home: ExportSelectScreen(mode: 0),
          ),
        ),
      );
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.text('Mirage').evaluate().isNotEmpty &&
            find.text('预计大小').evaluate().isNotEmpty) {
          break;
        }
      }
      await tester.tap(find.text('Mirage'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final smokeChip = find.widgetWithText(FilterChip, '烟雾');
      await tester.ensureVisible(smokeChip);
      await tester.pump();
      await tester.tap(smokeChip);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.text('Inferno'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('待导闪光'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await isar.writeTxn(() async {
          await isar.grenades.clear();
          await isar.mapLayers.clear();
          await isar.gameMaps.clear();
        });
      });

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('share_empty_scope'),
          overrides: [isarProvider.overrideWithValue(isar)],
          child: const MaterialApp(
            key: ValueKey('share_empty_app'),
            home: ShareScreen(),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('暂无道具数据').evaluate().isNotEmpty) break;
      }
      expect(find.text('暂无道具数据'), findsOneWidget);
      await tester.tap(find.text('选择地图'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('暂无可分享的地图数据'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    }, timeout: const Timeout(Duration(seconds: 30)));

    testWidgets('ImportScreen 窄高视口(360x400)模拟软键盘渲染无溢出', (tester) async {
      tester.view.physicalSize = const Size(360, 400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dbDir;
      late Isar isar;
      await tester.runAsync(() async {
        dbDir = await Directory.systemTemp.createTemp('gh_import_narrow_');
        isar = await _openTestIsar(
          dbDir,
          'import_narrow_${DateTime.now().microsecondsSinceEpoch}',
        );
      });
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: const MaterialApp(home: ImportScreen()),
          ),
        );
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }

        expect(tester.takeException(), isNull);
        expect(find.text('选择文件'), findsOneWidget);
        expect(find.text('浏览在线道具库'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          await isar.close();
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
        });
      }
      expect(tester.takeException(), isNull);
    });

    test('默认收藏夹删除墓碑遇全部较新星标收藏时返回 skipped 并保留默认夹与较新收藏', () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_def_fav_tomb_skip_');
      final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
      final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
      final dstIsar = await _openTestIsar(dstDir, 'def_fav_tomb_skip');
      addTearDown(() async {
        await dstIsar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final t1 = DateTime(2026, 11, 26, 9, 0);
      final t2 = DateTime(2026, 11, 26, 9, 5);
      final t3 = DateTime(2026, 11, 26, 9, 10);
      SharedPreferences.setMockInitialValues({});
      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await dstIsar.writeTxn(() async {
        await dstIsar.gameMaps.put(map);
        await dstIsar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });

      final folderService = FavoriteFolderService(dstIsar);
      final defaultFolder =
          await folderService.getOrCreateDefaultFolder(map.id);
      final gNew = Grenade(
        title: '较新星标烟',
        type: GrenadeType.smoke,
        team: TeamType.t,
        isFavorite: true,
        favoriteFolderId: defaultFolder.id,
        xRatio: 0.3,
        yRatio: 0.3,
        uniqueId: 'def-fav-newer-1',
        created: t1,
        updated: t3,
      );
      await dstIsar.writeTxn(() async {
        defaultFolder.createdAt = t1;
        defaultFolder.updatedAt = t1;
        await dstIsar.favoriteFolders.put(defaultFolder);
        await dstIsar.grenades.put(gNew);
        gNew.layer.value = layer;
        await gNew.layer.save();
      });

      final tombstonePreview = PackagePreviewResult(
        grenadesByMap: const {},
        filePath: 'dummy.cs2pkg',
        memoryImages: const {},
        schemaVersion: lanSyncSchemaVersion,
        packageType: packageTypeLanSync,
        isTrustedPackage: true,
        isLegacyPackage: false,
        entityTombstones: [
          PackageEntityTombstoneData(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey: buildFavoriteFolderTombstoneKey(
              mapName: 'Mirage',
              nameKey: defaultFolder.nameKey,
            ),
            mapName: 'Mirage',
            deletedAt: t2.millisecondsSinceEpoch,
            payload: {'nameKey': defaultFolder.nameKey},
          ),
        ],
      );
      final importerResult = await PackageTombstoneAndMapImporter(
        dstIsar,
        MediaCleanupDelegate(dstIsar),
      ).applyEntityTombstones(
        tombstonePreview,
        allowedMapNames: const {'Mirage'},
      );
      expect(importerResult.skippedCount, 1);
      expect(importerResult.deletedCount, 0);

      final pkgPath = p.join(rootDir.path, 'def_fav_skip.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: stageDir.path,
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': buildFavoriteFolderTombstoneKey(
                  mapName: 'Mirage',
                  nameKey: defaultFolder.nameKey,
                ),
                'mapName': 'Mirage',
                'deletedAt': t2.millisecondsSinceEpoch,
                'payload': {'nameKey': defaultFolder.nameKey},
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );
      final service = DataService(dstIsar);
      final preview = await service.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      await service.importFromPreview(
        preview!,
        const {},
        mode: ImportPackageMode.lanSync,
      );

      expect(dstIsar.favoriteFolders.getSync(defaultFolder.id), isNotNull);
      final savedNew = dstIsar.grenades.getSync(gNew.id)!;
      expect(savedNew.isFavorite, isTrue);
      expect(savedNew.favoriteFolderId, defaultFolder.id);
    });

    test('默认收藏夹删除墓碑遇混合旧新收藏时仅取消较旧收藏并保留较新收藏与默认收藏夹', () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_def_fav_tomb_mixed_');
      final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
      final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
      final dstIsar = await _openTestIsar(dstDir, 'def_fav_tomb_mixed');
      addTearDown(() async {
        await dstIsar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final t1 = DateTime(2026, 11, 26, 10, 0);
      final t2 = DateTime(2026, 11, 26, 10, 5);
      final t3 = DateTime(2026, 11, 26, 10, 10);
      SharedPreferences.setMockInitialValues({});
      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await dstIsar.writeTxn(() async {
        await dstIsar.gameMaps.put(map);
        await dstIsar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });

      final folderService = FavoriteFolderService(dstIsar);
      final defaultFolder =
          await folderService.getOrCreateDefaultFolder(map.id);
      final gOld = Grenade(
        title: '较旧星标烟',
        type: GrenadeType.smoke,
        team: TeamType.t,
        isFavorite: true,
        favoriteFolderId: defaultFolder.id,
        xRatio: 0.2,
        yRatio: 0.2,
        uniqueId: 'def-fav-mix-old',
        created: t1,
        updated: t1,
      );
      final gNew = Grenade(
        title: '较新星标烟',
        type: GrenadeType.flash,
        team: TeamType.ct,
        isFavorite: true,
        favoriteFolderId: defaultFolder.id,
        xRatio: 0.6,
        yRatio: 0.6,
        uniqueId: 'def-fav-mix-new',
        created: t1,
        updated: t3,
      );
      await dstIsar.writeTxn(() async {
        defaultFolder.createdAt = t1;
        defaultFolder.updatedAt = t1;
        await dstIsar.favoriteFolders.put(defaultFolder);
        await dstIsar.grenades.putAll([gOld, gNew]);
        gOld.layer.value = layer;
        gNew.layer.value = layer;
        await gOld.layer.save();
        await gNew.layer.save();
      });

      final pkgPath = p.join(rootDir.path, 'def_fav_mixed.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: stageDir.path,
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': buildFavoriteFolderTombstoneKey(
                  mapName: 'Mirage',
                  nameKey: defaultFolder.nameKey,
                ),
                'mapName': 'Mirage',
                'deletedAt': t2.millisecondsSinceEpoch,
                'payload': {'nameKey': defaultFolder.nameKey},
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final service = DataService(dstIsar);
      final preview = await service.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      await service.importFromPreview(
        preview!,
        const {},
        mode: ImportPackageMode.lanSync,
      );

      final savedFolder = dstIsar.favoriteFolders.getSync(defaultFolder.id);
      expect(savedFolder, isNotNull);
      expect(savedFolder!.updatedAt, t3);

      final savedOld = dstIsar.grenades.getSync(gOld.id)!;
      expect(savedOld.isFavorite, isFalse);
      expect(savedOld.favoriteFolderId, isNull);

      final savedNew = dstIsar.grenades.getSync(gNew.id)!;
      expect(savedNew.isFavorite, isTrue);
      expect(savedNew.favoriteFolderId, defaultFolder.id);
    });
  });

  group('第十四轮默认收藏夹幽灵墓碑与同包意图排除回归', () {
    test('保留默认收藏夹时不持久化幽灵墓碑且全部较新场景也推进 updatedAt，非默认夹迁移同步推进默认夹时间', () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_def_fav_no_ghost_');
      final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
      final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
      final dstIsar = await _openTestIsar(dstDir, 'def_fav_no_ghost');
      addTearDown(() async {
        await dstIsar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final t1 = DateTime(2026, 11, 26, 14, 0);
      final t2 = DateTime(2026, 11, 26, 14, 5);
      final t3 = DateTime(2026, 11, 26, 14, 10);
      final t4 = DateTime(2026, 11, 26, 14, 15);
      SharedPreferences.setMockInitialValues({});

      final mapMirage = GameMap(name: 'Mirage', backgroundPath: '');
      final layerMirage =
          MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final mapInferno = GameMap(name: 'Inferno', backgroundPath: '');
      final layerInferno =
          MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final mapDust = GameMap(name: 'Dust2', backgroundPath: '');
      final layerDust = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await dstIsar.writeTxn(() async {
        await dstIsar.gameMaps.putAll([mapMirage, mapInferno, mapDust]);
        await dstIsar.mapLayers.putAll([layerMirage, layerInferno, layerDust]);
        mapMirage.layers.add(layerMirage);
        mapInferno.layers.add(layerInferno);
        mapDust.layers.add(layerDust);
        await mapMirage.layers.save();
        await mapInferno.layers.save();
        await mapDust.layers.save();
      });

      final folderService = FavoriteFolderService(dstIsar);
      // 1) Mirage: 默认夹仅含较新收藏 (olderFavorites.isEmpty -> skipped)，验证仍推进 updatedAt 且不写幽灵墓碑
      final defMirage =
          await folderService.getOrCreateDefaultFolder(mapMirage.id);
      // 2) Inferno: 默认夹含旧+新混合收藏 (deleted 语义)，验证不写幽灵墓碑
      final defInferno =
          await folderService.getOrCreateDefaultFolder(mapInferno.id);
      // 3) Dust2: 自定义夹含较新收藏迁移至默认夹，验证默认夹 updatedAt 同步推进且自定义夹正常记墓碑
      final defDust = await folderService.getOrCreateDefaultFolder(mapDust.id);
      final customDust = FavoriteFolder(
        mapId: mapDust.id,
        name: 'A大战术',
        nameKey: normalizeFolderNameKey('A大战术'),
        sortOrder: 2,
        created: t1,
        updated: t1,
      );

      final gMirageNew = Grenade(
        title: 'Mirage较新收藏',
        type: GrenadeType.smoke,
        team: TeamType.t,
        isFavorite: true,
        favoriteFolderId: defMirage.id,
        xRatio: 0.2,
        yRatio: 0.2,
        uniqueId: 'ghost-m-new',
        created: t1,
        updated: t3,
      );
      final gInfOld = Grenade(
        title: 'Inferno较旧收藏',
        type: GrenadeType.smoke,
        team: TeamType.t,
        isFavorite: true,
        favoriteFolderId: defInferno.id,
        xRatio: 0.3,
        yRatio: 0.3,
        uniqueId: 'ghost-i-old',
        created: t1,
        updated: t1,
      );
      final gInfNew = Grenade(
        title: 'Inferno较新收藏',
        type: GrenadeType.flash,
        team: TeamType.ct,
        isFavorite: true,
        favoriteFolderId: defInferno.id,
        xRatio: 0.4,
        yRatio: 0.4,
        uniqueId: 'ghost-i-new',
        created: t1,
        updated: t3,
      );
      final gDustCustomNew = Grenade(
        title: 'Dust2迁移较新收藏',
        type: GrenadeType.he,
        team: TeamType.ct,
        isFavorite: true,
        xRatio: 0.5,
        yRatio: 0.5,
        uniqueId: 'ghost-d-new',
        created: t1,
        updated: t4,
      );

      await dstIsar.writeTxn(() async {
        await dstIsar.favoriteFolders.put(customDust);
        defMirage.createdAt = t1;
        defMirage.updatedAt = t1;
        defInferno.createdAt = t1;
        defInferno.updatedAt = t1;
        defDust.createdAt = t1;
        defDust.updatedAt = t1;
        await dstIsar.favoriteFolders.putAll([defMirage, defInferno, defDust]);
        gDustCustomNew.favoriteFolderId = customDust.id;
        await dstIsar.grenades
            .putAll([gMirageNew, gInfOld, gInfNew, gDustCustomNew]);
        gMirageNew.layer.value = layerMirage;
        gInfOld.layer.value = layerInferno;
        gInfNew.layer.value = layerInferno;
        gDustCustomNew.layer.value = layerDust;
        await gMirageNew.layer.save();
        await gInfOld.layer.save();
        await gInfNew.layer.save();
        await gDustCustomNew.layer.save();
      });

      final pkgPath = p.join(rootDir.path, 'def_fav_no_ghost.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: stageDir.path,
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': buildFavoriteFolderTombstoneKey(
                  mapName: 'Mirage',
                  nameKey: defMirage.nameKey,
                ),
                'mapName': 'Mirage',
                'deletedAt': t2.millisecondsSinceEpoch,
                'payload': {'nameKey': defMirage.nameKey},
              },
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': buildFavoriteFolderTombstoneKey(
                  mapName: 'Inferno',
                  nameKey: defInferno.nameKey,
                ),
                'mapName': 'Inferno',
                'deletedAt': t2.millisecondsSinceEpoch,
                'payload': {'nameKey': defInferno.nameKey},
              },
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': buildFavoriteFolderTombstoneKey(
                  mapName: 'Dust2',
                  nameKey: customDust.nameKey,
                ),
                'mapName': 'Dust2',
                'deletedAt': t2.millisecondsSinceEpoch,
                'payload': {'nameKey': customDust.nameKey},
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final service = DataService(dstIsar);
      final preview = await service.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      await service.importFromPreview(
        preview!,
        const {},
        mode: ImportPackageMode.lanSync,
      );

      final savedMirageDef = dstIsar.favoriteFolders.getSync(defMirage.id)!;
      final savedInfernoDef = dstIsar.favoriteFolders.getSync(defInferno.id)!;
      final savedDustDef = dstIsar.favoriteFolders.getSync(defDust.id)!;
      expect(savedMirageDef.updatedAt, t3);
      expect(savedInfernoDef.updatedAt, t3);
      expect(savedDustDef.updatedAt, t4);
      expect(dstIsar.favoriteFolders.getSync(customDust.id), isNull);
      expect(dstIsar.grenades.getSync(gDustCustomNew.id)!.favoriteFolderId,
          defDust.id);

      final storedTombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const {LanSyncEntityTombstoneType.favoriteFolder},
      );
      final storedKeys =
          storedTombstones.values.map((e) => e.entityKey).toSet();
      expect(
        storedKeys,
        isNot(contains(buildFavoriteFolderTombstoneKey(
          mapName: 'Mirage',
          nameKey: defMirage.nameKey,
        ))),
      );
      expect(
        storedKeys,
        isNot(contains(buildFavoriteFolderTombstoneKey(
          mapName: 'Inferno',
          nameKey: defInferno.nameKey,
        ))),
      );
      expect(
        storedKeys,
        contains(buildFavoriteFolderTombstoneKey(
          mapName: 'Dust2',
          nameKey: customDust.nameKey,
        )),
      );
    });

    test('同包选中取消收藏或换夹道具不再误算入 newerFavorites 阻塞合法旧收藏夹删除墓碑', () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_fav_intent_exclude_');
      final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
      final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
      final dstIsar = await _openTestIsar(dstDir, 'fav_intent_exclude');
      addTearDown(() async {
        await dstIsar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final t1 = DateTime(2026, 11, 26, 15, 0);
      final t2 = DateTime(2026, 11, 26, 15, 5);
      final t3 = DateTime(2026, 11, 26, 15, 10);
      SharedPreferences.setMockInitialValues({});

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await dstIsar.writeTxn(() async {
        await dstIsar.gameMaps.put(map);
        await dstIsar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });

      final folderService = FavoriteFolderService(dstIsar);
      final defaultFolder =
          await folderService.getOrCreateDefaultFolder(map.id);
      final folderA = FavoriteFolder(
        mapId: map.id,
        name: '旧战术A',
        nameKey: normalizeFolderNameKey('旧战术A'),
        sortOrder: 2,
        created: t1,
        updated: t1,
      );
      final folderB = FavoriteFolder(
        mapId: map.id,
        name: '新战术B',
        nameKey: normalizeFolderNameKey('新战术B'),
        sortOrder: 3,
        created: t1,
        updated: t1,
      );
      await dstIsar.writeTxn(() async {
        defaultFolder.createdAt = t1;
        defaultFolder.updatedAt = t1;
        await dstIsar.favoriteFolders.putAll([defaultFolder, folderA, folderB]);
      });

      final gUnfav = Grenade(
        title: '同包取消收藏道具',
        type: GrenadeType.smoke,
        team: TeamType.t,
        isFavorite: true,
        favoriteFolderId: defaultFolder.id,
        xRatio: 0.2,
        yRatio: 0.2,
        uniqueId: 'intent-unfav-1',
        created: t1,
        updated: t3,
      );
      final gMoved = Grenade(
        title: '同包换夹道具',
        type: GrenadeType.flash,
        team: TeamType.ct,
        isFavorite: true,
        favoriteFolderId: folderA.id,
        xRatio: 0.6,
        yRatio: 0.6,
        uniqueId: 'intent-move-1',
        created: t1,
        updated: t3,
      );
      await dstIsar.writeTxn(() async {
        await dstIsar.grenades.putAll([gUnfav, gMoved]);
        gUnfav.layer.value = layer;
        gMoved.layer.value = layer;
        await gUnfav.layer.save();
        await gMoved.layer.save();
      });

      final pkgPath = p.join(rootDir.path, 'fav_intent_exclude.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: stageDir.path,
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'favoriteFolders': [
              {
                'mapName': 'Mirage',
                'name': '新战术B',
                'nameKey': folderB.nameKey,
                'sortOrder': 3,
                'createdAt': t1.millisecondsSinceEpoch,
                'updatedAt': t1.millisecondsSinceEpoch,
              },
            ],
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': buildFavoriteFolderTombstoneKey(
                  mapName: 'Mirage',
                  nameKey: defaultFolder.nameKey,
                ),
                'mapName': 'Mirage',
                'deletedAt': t2.millisecondsSinceEpoch,
                'payload': {'nameKey': defaultFolder.nameKey},
              },
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': buildFavoriteFolderTombstoneKey(
                  mapName: 'Mirage',
                  nameKey: folderA.nameKey,
                ),
                'mapName': 'Mirage',
                'deletedAt': t2.millisecondsSinceEpoch,
                'payload': {'nameKey': folderA.nameKey},
              },
            ],
            'grenades': [
              {
                'uniqueId': 'intent-unfav-1',
                'title': '同包取消收藏道具',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.2,
                'y': 0.2,
                'isFavorite': false,
                'createdAt': t1.millisecondsSinceEpoch,
                'updatedAt': t3.millisecondsSinceEpoch,
                'steps': const [],
              },
              {
                'uniqueId': 'intent-move-1',
                'title': '同包换夹道具',
                'type': GrenadeType.flash,
                'team': TeamType.ct,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.6,
                'y': 0.6,
                'isFavorite': true,
                'favoriteFolderRef': {
                  'mapName': 'Mirage',
                  'nameKey': folderB.nameKey,
                  'name': '新战术B',
                },
                'createdAt': t1.millisecondsSinceEpoch,
                'updatedAt': t3.millisecondsSinceEpoch,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final service = DataService(dstIsar);
      final preview = await service.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(preview, isNotNull);

      // 对照验证：未勾选同包道具时不误排除 newerFavorites，默认夹与 folderA 仍受保护保留
      await service.importFromPreview(
        preview!,
        const {},
        mode: ImportPackageMode.lanSync,
      );
      expect(dstIsar.favoriteFolders.getSync(defaultFolder.id), isNotNull);
      expect(dstIsar.favoriteFolders.getSync(folderA.id), isNotNull);

      // 勾选同包取消收藏/换夹道具后，不再阻挡合法旧收藏夹墓碑删除原夹
      await service.importFromPreview(
        preview,
        const {'intent-unfav-1', 'intent-move-1'},
        mode: ImportPackageMode.lanSync,
      );

      expect(dstIsar.favoriteFolders.getSync(defaultFolder.id), isNull);
      expect(dstIsar.favoriteFolders.getSync(folderA.id), isNull);
      final savedUnfav = dstIsar.grenades.getSync(gUnfav.id)!;
      expect(savedUnfav.isFavorite, isFalse);
      expect(savedUnfav.favoriteFolderId, isNull);
      final savedMoved = dstIsar.grenades.getSync(gMoved.id)!;
      expect(savedMoved.isFavorite, isTrue);
      expect(savedMoved.favoriteFolderId, folderB.id);
    });
  });

  group('第十五轮收藏夹因果时间、普通包收藏收敛与显式归档媒体名回归', () {
    test('接收端全取消/换夹包不凭空用挂钟时间复活默认夹，仅保留道具使用因果时间戳', () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_fav_causal_default_');
      final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
      final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
      final dstIsar = await _openTestIsar(dstDir, 'fav_causal_default');
      addTearDown(() async {
        await dstIsar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final t1 = DateTime(2026, 11, 27, 9, 0);
      final t2 = DateTime(2026, 11, 27, 9, 10);
      final t3 = DateTime(2026, 11, 27, 9, 20);
      SharedPreferences.setMockInitialValues({});

      final mapA = GameMap(name: 'Mirage', backgroundPath: '');
      final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final mapB = GameMap(name: 'Dust2', backgroundPath: '');
      final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await dstIsar.writeTxn(() async {
        await dstIsar.gameMaps.putAll([mapA, mapB]);
        await dstIsar.mapLayers.putAll([layerA, layerB]);
        mapA.layers.add(layerA);
        mapB.layers.add(layerB);
        await mapA.layers.save();
        await mapB.layers.save();
      });

      late FavoriteFolder customA;
      late FavoriteFolder customB;
      late Grenade gCancel;
      late Grenade gKeep;
      await dstIsar.writeTxn(() async {
        customA = FavoriteFolder(
          mapId: mapA.id,
          name: '战术A',
          nameKey: normalizeFolderNameKey('战术A'),
          sortOrder: 1,
          created: t1,
          updated: t1,
        );
        customB = FavoriteFolder(
          mapId: mapB.id,
          name: '战术B',
          nameKey: normalizeFolderNameKey('战术B'),
          sortOrder: 1,
          created: t1,
          updated: t1,
        );
        await dstIsar.favoriteFolders.putAll([customA, customB]);

        gCancel = Grenade(
          uniqueId: 'causal-cancel-1',
          title: '同包取消收藏道具',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
          isFavorite: true,
          favoriteFolderId: customA.id,
          created: t1,
          updated: t1,
        )..layer.value = layerA;
        gKeep = Grenade(
          uniqueId: 'causal-keep-1',
          title: '保留迁移默认夹道具',
          type: GrenadeType.flash,
          xRatio: 0.4,
          yRatio: 0.4,
          isFavorite: true,
          favoriteFolderId: customB.id,
          created: t1,
          updated: t1,
        )..layer.value = layerB;
        await dstIsar.grenades.putAll([gCancel, gKeep]);
        await gCancel.layer.save();
        await gKeep.layer.save();
      });

      final pkgPath = p.join(rootDir.path, 'fav_causal_default.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: stageDir.path,
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': buildFavoriteFolderTombstoneKey(
                  mapName: 'Mirage',
                  nameKey: customA.nameKey,
                ),
                'mapName': 'Mirage',
                'deletedAt': t2.millisecondsSinceEpoch,
                'payload': {
                  'nameKey': customA.nameKey,
                  'deleteStrategy':
                      FavoriteFolderDeleteStrategy.moveToDefault.name,
                },
              },
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': buildFavoriteFolderTombstoneKey(
                  mapName: 'Dust2',
                  nameKey: customB.nameKey,
                ),
                'mapName': 'Dust2',
                'deletedAt': t2.millisecondsSinceEpoch,
                'payload': {
                  'nameKey': customB.nameKey,
                  'deleteStrategy':
                      FavoriteFolderDeleteStrategy.moveToDefault.name,
                },
              },
            ],
            'grenades': [
              {
                'uniqueId': 'causal-cancel-1',
                'title': '同包取消收藏道具',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.2,
                'y': 0.2,
                'isFavorite': false,
                'createdAt': t1.millisecondsSinceEpoch,
                'updatedAt': t3.millisecondsSinceEpoch,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final service = DataService(dstIsar);
      final preview = await service.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      await service.importFromPreview(
        preview!,
        const {'causal-cancel-1'},
        mode: ImportPackageMode.lanSync,
      );

      // Mirage 无保留道具，不凭空新建默认夹；Dust2 保留道具迁入因果时间 t2 的默认夹
      final mirageFolders = await dstIsar.favoriteFolders
          .filter()
          .mapIdEqualTo(mapA.id)
          .findAll();
      expect(mirageFolders, isEmpty);

      final dustFolders = await dstIsar.favoriteFolders
          .filter()
          .mapIdEqualTo(mapB.id)
          .findAll();
      expect(dustFolders.length, 1);
      expect(
        dustFolders.single.name,
        FavoriteFolderService.defaultFolderName,
      );
      expect(dustFolders.single.updatedAt, t2);
      expect(
        dstIsar.grenades.getSync(gKeep.id)!.favoriteFolderId,
        dustFolders.single.id,
      );
    });

    test('collectImportConflictNotice 跳过改名墓碑并捕获夹内未被覆盖的较新收藏冲突', () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_fav_conflict_notice_');
      final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
      final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
      final dstIsar = await _openTestIsar(dstDir, 'fav_conflict_notice');
      addTearDown(() async {
        await dstIsar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final t1 = DateTime(2026, 11, 27, 10, 0);
      final t2 = DateTime(2026, 11, 27, 10, 10);
      final t3 = DateTime(2026, 11, 27, 10, 20);
      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await dstIsar.writeTxn(() async {
        await dstIsar.gameMaps.put(map);
        await dstIsar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });

      late FavoriteFolder renamedOldFolder;
      late FavoriteFolder deletedFolderWithNewerGrenade;
      await dstIsar.writeTxn(() async {
        renamedOldFolder = FavoriteFolder(
          mapId: map.id,
          name: '改名旧夹',
          nameKey: normalizeFolderNameKey('改名旧夹'),
          sortOrder: 1,
          created: t1,
          updated: t3,
        );
        deletedFolderWithNewerGrenade = FavoriteFolder(
          mapId: map.id,
          name: '被删夹',
          nameKey: normalizeFolderNameKey('被删夹'),
          sortOrder: 2,
          created: t1,
          updated: t1,
        );
        await dstIsar.favoriteFolders.putAll([
          renamedOldFolder,
          deletedFolderWithNewerGrenade,
        ]);
        final newerFavGrenade = Grenade(
          uniqueId: 'conflict-fav-newer',
          title: '夹内较新收藏道具',
          type: GrenadeType.smoke,
          xRatio: 0.5,
          yRatio: 0.5,
          isFavorite: true,
          favoriteFolderId: deletedFolderWithNewerGrenade.id,
          created: t1,
          updated: t3,
        )..layer.value = layer;
        await dstIsar.grenades.put(newerFavGrenade);
        await newerFavGrenade.layer.save();
      });

      final pkgPath = p.join(rootDir.path, 'fav_conflict_notice.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: stageDir.path,
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': buildFavoriteFolderTombstoneKey(
                  mapName: 'Mirage',
                  nameKey: renamedOldFolder.nameKey,
                ),
                'mapName': 'Mirage',
                'deletedAt': t2.millisecondsSinceEpoch,
                'payload': {
                  'nameKey': renamedOldFolder.nameKey,
                  'renamedToNameKey': normalizeFolderNameKey('改名新夹'),
                },
              },
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': buildFavoriteFolderTombstoneKey(
                  mapName: 'Mirage',
                  nameKey: deletedFolderWithNewerGrenade.nameKey,
                ),
                'mapName': 'Mirage',
                'deletedAt': t2.millisecondsSinceEpoch,
                'payload': {
                  'nameKey': deletedFolderWithNewerGrenade.nameKey,
                },
              },
            ],
            'grenades': [
              {
                'uniqueId': 'conflict-scope-anchor',
                'title': '同图作用域锚点道具',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.2,
                'y': 0.2,
                'createdAt': t1.millisecondsSinceEpoch,
                'updatedAt': t2.millisecondsSinceEpoch,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final service = DataService(dstIsar);
      final preview = await service.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      final notice = await service.collectImportConflictNotice(
        preview!,
        const {'conflict-scope-anchor'},
        mode: ImportPackageMode.lanSync,
      );
      expect(notice.newerLocalFavoriteFolderDeletes, ['Mirage / 被删夹']);
    });

    test('本地已收藏道具通过 normal 模式导入含 isFavorite=false 与带路径前缀媒体名的新版包后二次预览收敛为 skip',
        () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_normal_fav_converge_');
      final srcDir = Directory(p.join(rootDir.path, 'src'))..createSync();
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
      final mediaSrc = File(p.join(rootDir.path, 'step_pic.png'))
        ..writeAsBytesSync(<int>[1, 2, 3, 4, 5, 6, 7, 8]);
      final srcIsar = await _openTestIsar(srcDir, 'normal_fav_src');
      final isar = await _openTestIsar(dbDir, 'normal_fav_converge');
      addTearDown(() async {
        await srcIsar.close(deleteFromDisk: true);
        await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final t1 = DateTime(2026, 11, 27, 11, 0);
      final t2 = DateTime(2026, 11, 27, 11, 10);

      final srcMap = GameMap(name: 'Mirage', backgroundPath: '');
      final srcLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      late Grenade srcG;
      await srcIsar.writeTxn(() async {
        await srcIsar.gameMaps.put(srcMap);
        await srcIsar.mapLayers.put(srcLayer);
        srcMap.layers.add(srcLayer);
        await srcMap.layers.save();
        srcG = Grenade(
          uniqueId: 'normal-fav-g1',
          title: '新版标题',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.3,
          yRatio: 0.3,
          isFavorite: false,
          created: t1,
          updated: t2,
        )..layer.value = srcLayer;
        await srcIsar.grenades.put(srcG);
        await srcG.layer.save();
        final step = GrenadeStep(
          title: '站位',
          description: '对齐墙角',
          stepIndex: 0,
        )..grenade.value = srcG;
        await srcIsar.grenadeSteps.put(step);
        await step.grenade.save();
        srcG.steps.add(step);
        await srcG.steps.save();
        final media = StepMedia(
          localPath: mediaSrc.path,
          type: MediaType.image,
          sortOrder: 0,
        )..step.value = step;
        await srcIsar.stepMedias.put(media);
        await media.step.save();
        step.medias.add(media);
        await step.medias.save();
      });
      final exportBundle =
          await PackageExportEngine(srcIsar).buildExportBundle([srcG]);
      final exportedPayload =
          Map<String, dynamic>.from(exportBundle.grenades.single);
      exportedPayload['isFavorite'] = false;
      final exportedSteps = (exportedPayload['steps'] as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      final exportedMedias = (exportedSteps.single['medias'] as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      exportedMedias.single['path'] = 'media/${p.basename(mediaSrc.path)}';
      exportedSteps.single['medias'] = exportedMedias;
      exportedPayload['steps'] = exportedSteps;

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      late Grenade localG;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        localG = Grenade(
          uniqueId: 'normal-fav-g1',
          title: '旧标题',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.3,
          yRatio: 0.3,
          isFavorite: true,
          created: t1,
          updated: t1,
        )..layer.value = layer;
        await isar.grenades.put(localG);
        await localG.layer.save();
      });

      final pkgPath = p.join(rootDir.path, 'normal_fav_converge.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: stageDir.path,
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'packageType': packageTypeExport,
            'grenades': [exportedPayload],
          }),
          filesToCopy: [mediaSrc.path],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      );

      final service = DataService(isar);
      final preview1 = await service.previewPackage(pkgPath);
      expect(
        preview1!.grenadesByMap['Mirage']!.single.status,
        ImportStatus.update,
      );

      await service.importFromPreview(
        preview1,
        const {'normal-fav-g1'},
      );
      final updated = isar.grenades.getSync(localG.id)!;
      expect(updated.title, '新版标题');
      expect(updated.isFavorite, isTrue);

      final preview2 = await service.previewPackage(pkgPath);
      expect(
        preview2!.grenadesByMap['Mirage']!.single.status,
        ImportStatus.skip,
      );
    });

    test(
        'DataService.buildLanSyncPackageToTemp 透传 explicitArchiveNameBySourcePath 保留同名异路径媒体',
        () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_explicit_archive_name_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
      _mockTempPathProvider(tmpDir);
      final dir1 = Directory(p.join(rootDir.path, 'dir1'))..createSync();
      final dir2 = Directory(p.join(rootDir.path, 'dir2'))..createSync();
      final file1 = File(p.join(dir1.path, 'shot.png'))
        ..writeAsBytesSync(<int>[10, 20, 30, 40]);
      final file2 = File(p.join(dir2.path, 'shot.png'))
        ..writeAsBytesSync(<int>[50, 60, 70, 80, 90]);

      final isar = await _openTestIsar(dbDir, 'explicit_archive_name');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final service = DataService(isar);
      final pkgPath = await service.buildLanSyncPackageToTemp(
        scopeType: 2,
        explicitGrenadePayloads: [
          {
            'uniqueId': 'explicit-archive-g1',
            'title': '显式归档道具',
            'type': GrenadeType.smoke,
            'team': TeamType.t,
            'mapName': 'Mirage',
            'layerName': 'Default',
            'x': 0.5,
            'y': 0.5,
            'createdAt': 1700000000000,
            'updatedAt': 1700000001000,
            'steps': const [],
          },
        ],
        explicitFilesToZip: {file1.path, file2.path},
        explicitArchiveNameBySourcePath: {
          file1.path: 'first_shot.png',
          file2.path: 'second_shot.png',
        },
      );
      expect(pkgPath, isNotEmpty);

      final entries =
          await withOpenedCs2PackageArchive(pkgPath, (archive) async {
        expect(archive, isNotNull);
        return {
          for (final f in archive!.where((e) => e.isFile))
            f.name: List<int>.from(f.content as List<int>),
        };
      });
      expect(entries['first_shot.png'], [10, 20, 30, 40]);
      expect(entries['second_shot.png'], [50, 60, 70, 80, 90]);
    });

    test('CloudPackageService 截断流返回 null 并清理残包，taskKey 取消后不阻塞同 URL 再下载',
        () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_cloud_trunc_dl_');
      final tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
      _mockTempPathProvider(tmpDir);
      addTearDown(() async {
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        final fullBytes = <int>[1, 2, 3, 4, 5, 6, 7, 8, 9, 10];
        var mode = 'truncate';
        final requestStarted = Completer<void>();
        final releaseSlow = Completer<void>();
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((req) async {
          if (req.uri.path == '/trunc.cs2pkg') {
            if (mode == 'truncate') {
              final socket =
                  await req.response.detachSocket(writeHeaders: false);
              socket.write(
                'HTTP/1.1 200 OK\r\n'
                'Content-Length: 1000\r\n'
                'Connection: close\r\n\r\n',
              );
              socket.add(const [1, 2, 3, 4]);
              await socket.flush();
              socket.destroy();
              return;
            }
            if (mode == 'slow') {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentLength = fullBytes.length;
              req.response.add(fullBytes.sublist(0, 3));
              await req.response.flush();
              if (!requestStarted.isCompleted) requestStarted.complete();
              await releaseSlow.future.timeout(const Duration(seconds: 2));
              return;
            }
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentLength = fullBytes.length;
            req.response.add(fullBytes);
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        final url = 'http://127.0.0.1:${server.port}/trunc.cs2pkg';
        final truncRes = await CloudPackageService.downloadPackage(
          url,
          taskKey: 't-trunc',
        );
        expect(truncRes, isNull);
        final leftoverAfterTrunc = tmpDir
            .listSync(recursive: true)
            .where((e) => p.basename(e.path).startsWith('.dl_'))
            .toList();
        expect(leftoverAfterTrunc, isEmpty);

        mode = 'slow';
        final cancelFut = CloudPackageService.downloadPackage(
          url,
          taskKey: 't-cancel-1',
        );
        await requestStarted.future;
        CloudPackageService.cancelDownload('t-cancel-1');
        if (!releaseSlow.isCompleted) releaseSlow.complete();
        expect(await cancelFut, isNull);

        // 校验 _taskKeysByUrl 清理后，按 url 取消与再次同 url 下载均正常
        mode = 'full';
        CloudPackageService.cancelDownload(url);
        final okPath = await CloudPackageService.downloadPackage(
          url,
          taskKey: 't-ok-2',
        );
        expect(okPath, isNotNull);
        expect(await File(okPath!).readAsBytes(), fullBytes);
        await CloudPackageService.cleanupDownloadedFile(okPath);
      }, _DirectHttpOverrides());
    });

    testWidgets('CloudPackagesScreen 与 ImportScreen 栈顶互斥守卫防止并发推入多个预览页',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory rootDir;
      late Directory dbDir;
      late Directory tmpDir;
      late Directory stageDir;
      late Isar isar;
      late String pkgPath;
      late List<int> pkgBytes;
      await tester.runAsync(() async {
        rootDir = await Directory.systemTemp.createTemp('gh_import_nav_guard_');
        dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
        tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
        stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
        isar = await _openTestIsar(dbDir, 'import_nav_guard');
        pkgPath = p.join(rootDir.path, 'guard.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: stageDir.path,
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': exportSchemaVersion,
              'packageType': packageTypeExport,
              'grenades': [
                {
                  'uniqueId': 'guard-g1',
                  'title': '守卫烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.5,
                  'y': 0.5,
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: exportSchemaVersion,
            packageType: packageTypeExport,
          ),
        );
        pkgBytes = await File(pkgPath).readAsBytes();
      });
      _mockTempPathProvider(tmpDir);
      FilePicker? prevPicker;
      try {
        prevPicker = FilePicker.platform;
      } catch (_) {}
      final prevBaseUrl = CloudPackageService.kIndexBaseUrl;
      addTearDown(() async {
        FilePicker.platform = prevPicker ?? FilePickerWindows();
        CloudPackageService.kIndexBaseUrl = prevBaseUrl;
        await tester.runAsync(() async {
          if (isar.isOpen) {
            await isar.close(deleteFromDisk: true);
          }
          if (await rootDir.exists()) {
            await rootDir.delete(recursive: true);
          }
        });
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        final dlStarted = Completer<void>();
        final dlGate = Completer<void>();
        final server = await tester.runAsync(
          () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        );
        try {
          server!.listen((req) async {
            if (req.uri.path == '/index.json') {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({
                'updated': '2026-11-27',
                'packages': [
                  {
                    'id': 'pkg1',
                    'name': '包甲',
                    'description': 'desc1',
                    'author': 'a',
                    'map': 'Mirage',
                    'version': '1.0.0',
                    'updated': '2026-11-27',
                    'url': 'http://127.0.0.1:${server.port}/pkg1.cs2pkg',
                  },
                  {
                    'id': 'pkg2',
                    'name': '包乙',
                    'description': 'desc2',
                    'author': 'a',
                    'map': 'Mirage',
                    'version': '1.0.0',
                    'updated': '2026-11-27',
                    'url': 'http://127.0.0.1:${server.port}/pkg2.cs2pkg',
                  },
                ],
              }));
              await req.response.close();
              return;
            }
            if (req.uri.path == '/pkg1.cs2pkg') {
              if (!dlStarted.isCompleted) dlStarted.complete();
              await dlGate.future;
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentLength = pkgBytes.length;
              req.response.add(pkgBytes);
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
          });

          CloudPackageService.kIndexBaseUrl =
              'http://127.0.0.1:${server.port}/';
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: const MaterialApp(home: CloudPackagesScreen()),
            ),
          );
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)));
            await tester.pump(const Duration(milliseconds: 50));
            if (find.byIcon(Icons.download).evaluate().length == 2) break;
          }
          expect(find.byIcon(Icons.download), findsNWidgets(2));

          // 1) CloudPackagesScreen 首个包下载未完成时第二个包按钮禁用且不并发启动
          await tester.tap(find.byIcon(Icons.download).first);
          await tester.pump();
          for (var i = 0; i < 40 && !dlStarted.isCompleted; i++) {
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)));
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(dlStarted.isCompleted, isTrue);
          final secondBtn = tester.widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.download).first,
          );
          expect(secondBtn.onPressed, isNull);

          dlGate.complete();
          for (var i = 0; i < 80; i++) {
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)));
            await tester.pump(const Duration(milliseconds: 50));
            if (find.byType(ImportPreviewScreen).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty &&
                find.text('守卫烟').evaluate().isNotEmpty) {
              break;
            }
          }
          expect(find.byType(ImportPreviewScreen), findsOneWidget);
          expect(find.text('守卫烟'), findsOneWidget);
          Navigator.of(tester.element(find.byType(ImportPreviewScreen))).pop();
          for (var i = 0; i < 30; i++) {
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)));
            await tester.pump(const Duration(milliseconds: 50));
            if (find.byType(ImportPreviewScreen).evaluate().isEmpty) break;
          }
          for (var i = 0; i < 6; i++) {
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)));
            await tester.pump();
          }
          expect(find.byType(ImportPreviewScreen), findsNothing);

          // 2) ImportScreen 连续点击选择文件时禁用按钮并仅触发 1 次 pickFiles、推入 1 个预览页
          final picker = _SingleFileGatePicker(pkgPath);
          FilePicker.platform = picker;
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: const MaterialApp(home: ImportScreen()),
            ),
          );
          await tester.pump();
          await tester.tap(find.text('选择文件'));
          await tester.pump();
          final pickBtn = tester.widget<ButtonStyleButton>(
            find.ancestor(
              of: find.text('选择文件'),
              matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
            ),
          );
          expect(pickBtn.onPressed, isNull);
          await tester.tap(find.text('选择文件'), warnIfMissed: false);
          await tester.pump();
          expect(picker.pickCount, 1);
          picker.gate.complete();
          for (var i = 0; i < 80; i++) {
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)));
            await tester.pump(const Duration(milliseconds: 50));
            if (find.byType(ImportPreviewScreen).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty &&
                find.text('守卫烟').evaluate().isNotEmpty) {
              break;
            }
          }
          expect(picker.pickCount, 1);
          expect(find.byType(ImportPreviewScreen), findsOneWidget);
          expect(find.text('守卫烟'), findsOneWidget);
          Navigator.of(tester.element(find.byType(ImportPreviewScreen))).pop();
          for (var i = 0; i < 30; i++) {
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)));
            await tester.pump(const Duration(milliseconds: 50));
            if (find.byType(ImportPreviewScreen).evaluate().isEmpty) break;
          }
          expect(find.byType(ImportPreviewScreen), findsNothing);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        } finally {
          if (!dlGate.isCompleted) dlGate.complete();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => server!.close(force: true));
        }
      }, _DirectHttpOverrides());
    });

    test('CORE-R2-01: FavoriteFolderService.deleteFolder 仅在 writeTxn 成功后写墓碑',
        () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir =
          await Directory.systemTemp.createTemp('gh_folder_tombstone_txn_');
      final isar = await _openTestIsar(tempDir, 'folder_tombstone_txn');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });

      final folderService = FavoriteFolderService(isar);
      final folder = await folderService.createFolder(map.id, '常用烟');
      final grenade = Grenade(
        title: 'VIP烟',
        type: GrenadeType.smoke,
        team: TeamType.t,
        xRatio: 0.3,
        yRatio: 0.4,
        isFavorite: true,
        favoriteFolderId: folder.id,
      );
      await isar.writeTxn(() async {
        await isar.grenades.put(grenade);
        grenade.layer.value = layer;
        await grenade.layer.save();
      });

      final failingService = FavoriteFolderService(_FailingWriteTxnIsar(isar));
      await expectLater(
        () => failingService.deleteFolder(
          folder.id,
          FavoriteFolderDeleteStrategy.unfavorite,
        ),
        throwsStateError,
      );
      expect(await LanSyncLocalStore().loadEntityTombstones(), isEmpty);
      expect(await isar.favoriteFolders.get(folder.id), isNotNull);
      expect((await isar.grenades.get(grenade.id))!.isFavorite, isTrue);

      await folderService.deleteFolder(
        folder.id,
        FavoriteFolderDeleteStrategy.unfavorite,
      );
      final tombstones = await LanSyncLocalStore().loadEntityTombstones();
      expect(tombstones.length, 1);
      final tombstone = tombstones.values.first;
      expect(
        tombstone.entityType,
        LanSyncEntityTombstoneType.favoriteFolder,
      );
      expect(tombstone.entityKey, 'mirage|常用烟');
      expect(await isar.favoriteFolders.get(folder.id), isNull);
    });

    test('CORE-R2-06: 畸形 JSON 字段类型在预览、摘要与导入墓碑路径安全回退不抛 TypeError', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir =
          await Directory.systemTemp.createTemp('gh_malformed_json_pkg_');
      final isar = await _openTestIsar(tempDir, 'malformed_json_pkg');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final t100 = DateTime.fromMillisecondsSinceEpoch(100000);
      final t200 = DateTime.fromMillisecondsSinceEpoch(200000);
      final existingGrenade = Grenade(
        title: '本地保留标题',
        type: GrenadeType.flash,
        team: TeamType.ct,
        xRatio: 0.2,
        yRatio: 0.3,
        uniqueId: 'bad-json-g2',
        created: t100,
        updated: t100,
      );
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        await isar.grenades.put(existingGrenade);
        existingGrenade.layer.value = layer;
        await existingGrenade.layer.save();
      });

      final pkgPath = p.join(tempDir.path, 'malformed_fields.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_malformed'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'grenades': [
              {
                'uniqueId': 'bad-json-g1',
                'mapName': 'Mirage',
                'layerName': 123,
                'title': ['not-a-string'],
                'type': 'smoke',
                'author': 456,
                'sourceUrl': false,
                'sourceNote': {'nested': 1},
                'description': 999,
                'x': 'bad-x',
                'y': true,
                'impactX': 'bad-ix',
                'impactY': 'bad-iy',
                'impactAreaStrokes': 321,
                'updatedAt': t200.millisecondsSinceEpoch,
                'isFavorite': true,
                'favoriteFolderRef': {'mapName': 123, 'nameKey': null},
                'impactGroupRef': {
                  'mapName': 'Mirage',
                  'layerName': 123,
                  'name': 'A',
                  'type': '0',
                  'impactXRatio': 'x',
                  'impactYRatio': 0.5,
                },
                'steps': [
                  {
                    'title': 111,
                    'description': false,
                    'index': 'bad-idx',
                    'medias': [
                      'not-a-map',
                      {'path': 222, 'type': 'img', 'sortOrder': 'x'},
                    ],
                  },
                ],
              },
              {
                'uniqueId': 'bad-json-g2',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': 999,
                'x': 0.2,
                'y': 0.3,
                'updatedAt': t200.millisecondsSinceEpoch,
                'steps': 'not-a-list',
              },
            ],
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.tag,
                'entityKey': 't-bad',
                'mapName': 'Mirage',
                'deletedAt': t200.millisecondsSinceEpoch,
                'payload': {'tagUuid': 123},
              },
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': 'mirage|f-bad',
                'mapName': 'Mirage',
                'deletedAt': t200.millisecondsSinceEpoch,
                'payload': {
                  'nameKey': 123,
                  'renamedToNameKey': ['bad'],
                  'deleteStrategy': 999,
                },
              },
              {
                'entityType': LanSyncEntityTombstoneType.impactGroup,
                'entityKey': 'ig-bad',
                'mapName': 'Mirage',
                'deletedAt': t200.millisecondsSinceEpoch,
                'payload': {
                  'layerName': 1,
                  'name': 2,
                  'type': 'bad',
                  'impactXRatio': 'bad',
                  'impactYRatio': 'bad',
                },
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(preview, isNotNull);
      final previewItems = preview!.grenadesByMap['Mirage']!;
      expect(previewItems.length, 2);
      expect(previewItems.first.status, ImportStatus.newItem);
      expect(previewItems.last.status, ImportStatus.update);

      final selected = collectImportableGrenadeIds(preview);
      expect(
        () => buildSharedGrenadeDigest(
          previewItems.first.rawData,
          preview.packageFileHashes,
        ),
        returnsNormally,
      );
      expect(
        () => buildIncomingFavoriteIntentByUid(preview, selected),
        returnsNormally,
      );
      await expectLater(
        dataService.collectImportConflictNotice(
          preview,
          selected,
          mode: ImportPackageMode.lanSync,
        ),
        completes,
      );

      final importResult = await dataService.importFromPreview(
        preview,
        selected,
        mode: ImportPackageMode.lanSync,
      );
      expect(importResult, contains('成功导入'));

      final allGrenades = await isar.grenades.where().findAll();
      final created =
          allGrenades.firstWhere((g) => g.uniqueId == 'bad-json-g1');
      final updated =
          allGrenades.firstWhere((g) => g.uniqueId == 'bad-json-g2');
      expect(created.title, '');
      expect(created.description, isNull);
      expect(created.author, isNull);
      await created.steps.load();
      expect(created.steps.length, 1);
      expect(created.steps.first.title, '');
      expect(updated.title, '本地保留标题');
      expect(updated.updatedAt, t200);
    });

    test('R3-CORE-01: 模型 fromJson、shouldImportGrenadeOverLocal 与越界时间戳全链路安全回退',
        () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r3_core_01_bounds_');
      final isar = await _openTestIsar(tempDir, 'r3_core_01_bounds');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      expect(roundRatio3(double.infinity), 0.0);
      expect(roundRatio3(double.nan), 0.0);
      expect(
        () => PackageManifestFileEntry.fromJson({
          'path': 'a.png',
          'kind': 'media',
          'sizeBytes': double.infinity,
          'sha256': 'abc',
        }),
        returnsNormally,
      );
      expect(
        () => PackageManifestData.fromJson({
          'manifestVersion': 'bad',
          'schemaVersion': double.nan,
          'packageType': packageTypeLanSync,
          'createdAt': double.infinity,
          'files': <dynamic>[],
          'contentHmac': '00',
        }),
        returnsNormally,
      );
      final badGrenadeTomb = PackageGrenadeTombstoneData.fromJson({
        'uniqueId': 'g-tomb',
        'mapName': 'Mirage',
        'deletedAt': 'bad',
      });
      expect(badGrenadeTomb.deletedAt, 0);
      final badEntityTomb = PackageEntityTombstoneData.fromJson({
        'entityType': 'tag',
        'entityKey': 'k1',
        'mapName': 'Mirage',
        'deletedAt': double.infinity,
      });
      expect(badEntityTomb.deletedAt, 0);
      final badTag = PackageTagData.fromJson({
        'tagUuid': 't-1',
        'mapName': 'Mirage',
        'name': 'T1',
        'dimension': 'bad',
        'colorValue': double.infinity,
        'updatedAt': 'bad',
      });
      expect(badTag.updatedAt, 0);
      final badArea = PackageAreaData.fromJson({
        'tagUuid': 't-1',
        'mapName': 'Mirage',
        'layerName': 'Default',
        'name': 'A1',
        'colorValue': double.nan,
        'createdAt': double.infinity,
        'updatedAt': 'bad',
      });
      expect(badArea.createdAt, 0);
      expect(badArea.updatedAt, 0);
      final badFolder = PackageFavoriteFolderData.fromJson({
        'mapName': 'Mirage',
        'name': 'F1',
        'nameKey': 'f1',
        'sortOrder': 'bad',
        'createdAt': double.infinity,
        'updatedAt': double.nan,
      });
      expect(badFolder.createdAt, 0);
      expect(badFolder.updatedAt, 0);
      final badGroup = PackageImpactGroupData.fromJson({
        'mapName': 'Mirage',
        'layerName': 'Default',
        'name': 'G1',
        'type': 'bad',
        'impactXRatio': double.infinity,
        'impactYRatio': double.nan,
        'createdAt': 'bad',
        'updatedAt': double.infinity,
      });
      expect(badGroup.impactXRatio, 0.0);
      expect(badGroup.impactYRatio, 0.0);
      expect(badGroup.createdAt, 0);
      expect(badGroup.updatedAt, 0);
      expect(
        () => PackageMapLayerData.fromJson({
          'name': 'Default',
          'assetPath': '',
          'sortOrder': double.infinity,
        }),
        returnsNormally,
      );

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final t100 = DateTime.fromMillisecondsSinceEpoch(100000);
      final localGrenade = Grenade(
        title: '本地道具',
        type: GrenadeType.smoke,
        xRatio: 0.2,
        yRatio: 0.3,
        uniqueId: 'r3-01-g1',
        created: t100,
        updated: t100,
      );
      final localFolder = FavoriteFolder(
        mapId: 0,
        name: '收藏夹1',
        nameKey: '收藏夹1',
        sortOrder: 0,
        created: t100,
        updated: t100,
      );
      final localTag = Tag(
        tagUuid: 'r3-01-area-tag',
        name: 'A区',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.area,
        mapId: 0,
        updated: t100,
      );
      final localGroup = ImpactGroup(
        name: '孤立爆点',
        type: GrenadeType.smoke,
        impactXRatio: 0.5,
        impactYRatio: 0.5,
        layerId: 0,
        created: t100,
        updated: t100,
      );
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        await isar.grenades.put(localGrenade);
        localGrenade.layer.value = layer;
        await localGrenade.layer.save();
        localFolder.mapId = map.id;
        localTag.mapId = map.id;
        localGroup.layerId = layer.id;
        await isar.favoriteFolders.put(localFolder);
        await isar.tags.put(localTag);
        await isar.impactGroups.put(localGroup);
        await isar.mapAreas.put(MapArea(
          name: 'A区',
          colorValue: 0xFF4CAF50,
          strokes: '[{"points":[0.1,0.1]}]',
          mapId: map.id,
          layerId: layer.id,
          tagId: localTag.id,
          createdAt: t100,
          updated: t100,
        ));
      });

      final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
      expect(
        await builder.shouldImportGrenadeOverLocal(
          localGrenade,
          {
            'uniqueId': 'r3-01-g1',
            'updatedAt': 'invalid-updated-at',
          },
          const {},
        ),
        isFalse,
      );
      expect(
        await builder.shouldImportGrenadeOverLocal(
          localGrenade,
          {
            'uniqueId': 'r3-01-g1',
            'updatedAt': double.infinity,
          },
          const {},
        ),
        isFalse,
      );

      // 构造超过 DateTime ±8640000000000000 上限的时间戳验证全链路不抛 RangeError
      const overflowMs = 9000000000000000;
      final pkgPath = p.join(tempDir.path, 'overflow_ms.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_overflow_ms'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'r3-01-new-tag',
                'mapName': 'Mirage',
                'name': '越界新标',
                'dimension': TagDimension.area,
                'colorValue': 0xFF2196F3,
                'isSystem': false,
                'updatedAt': overflowMs,
              },
            ],
            'areas': [
              {
                'tagUuid': 'r3-01-new-tag',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '越界新标',
                'colorValue': 0xFF2196F3,
                'strokes': '[{"points":[0.2,0.2]}]',
                'createdAt': overflowMs,
                'updatedAt': overflowMs,
              },
            ],
            'favoriteFolders': [
              {
                'mapName': 'Mirage',
                'name': '越界新夹',
                'nameKey': '越界新夹',
                'sortOrder': 1,
                'createdAt': overflowMs,
                'updatedAt': overflowMs,
              },
            ],
            'impactGroups': [
              {
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '越界新组',
                'type': GrenadeType.smoke,
                'impactXRatio': 0.8,
                'impactYRatio': 0.8,
                'createdAt': overflowMs,
                'updatedAt': overflowMs,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r3-01-g2',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': '越界时间道具',
                'type': GrenadeType.smoke,
                'x': 0.4,
                'y': 0.4,
                'tagUuids': ['r3-01-new-tag'],
                'createdAt': overflowMs,
                'updatedAt': overflowMs,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final dataService = DataService(isar);
      final parsedPreview = await dataService.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(parsedPreview, isNotNull);

      final syntheticPreview = PackagePreviewResult(
        grenadesByMap: parsedPreview!.grenadesByMap,
        filePath: pkgPath,
        memoryImages: parsedPreview.memoryImages,
        schemaVersion: lanSyncSchemaVersion,
        packageType: packageTypeLanSync,
        isTrustedPackage: true,
        isLegacyPackage: false,
        tagsByUuid: parsedPreview.tagsByUuid,
        tags: parsedPreview.tags,
        areas: parsedPreview.areas,
        favoriteFolders: parsedPreview.favoriteFolders,
        impactGroups: parsedPreview.impactGroups,
        grenadeTombstones: const [
          PackageGrenadeTombstoneData(
            uniqueId: 'r3-01-g1',
            mapName: 'Mirage',
            deletedAt: overflowMs,
          ),
        ],
        entityTombstones: [
          const PackageEntityTombstoneData(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: 'r3-01-area-tag',
            mapName: 'Mirage',
            deletedAt: overflowMs,
            payload: {'tagUuid': 'r3-01-area-tag'},
          ),
          const PackageEntityTombstoneData(
            entityType: LanSyncEntityTombstoneType.area,
            entityKey: 'r3-01-area-tag|default',
            mapName: 'Mirage',
            deletedAt: overflowMs,
            payload: {'tagUuid': 'r3-01-area-tag', 'layerName': 'Default'},
          ),
          const PackageEntityTombstoneData(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey: 'mirage|收藏夹1',
            mapName: 'Mirage',
            deletedAt: overflowMs,
            payload: {'nameKey': '收藏夹1'},
          ),
          PackageEntityTombstoneData(
            entityType: LanSyncEntityTombstoneType.impactGroup,
            entityKey: buildImpactGroupTombstoneKey(
              mapName: 'Mirage',
              layerName: 'Default',
              type: GrenadeType.smoke,
              name: '孤立爆点',
              impactXRatio: 0.5,
              impactYRatio: 0.5,
            ),
            mapName: 'Mirage',
            deletedAt: overflowMs,
            payload: const {
              'layerName': 'Default',
              'name': '孤立爆点',
              'type': GrenadeType.smoke,
              'impactXRatio': 0.5,
              'impactYRatio': 0.5,
            },
          ),
        ],
      );

      final selected = collectImportableGrenadeIds(syntheticPreview);
      await expectLater(
        dataService.collectImportConflictNotice(
          syntheticPreview,
          selected,
          mode: ImportPackageMode.lanSync,
        ),
        completes,
      );
      final importRes = await dataService.importFromPreview(
        syntheticPreview,
        selected,
        mode: ImportPackageMode.lanSync,
      );
      expect(importRes, contains('成功导入'));
    });

    test('R3-CORE-07: 旧版包缺失 LAN ref 字段与 tagUuids 归一化后同内容摘要对称', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r3_core_07_digest_');
      final isar = await _openTestIsar(tempDir, 'r3_core_07_digest');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final tSame = DateTime.fromMillisecondsSinceEpoch(1700000000000);
      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final folder = FavoriteFolder(
        mapId: 0,
        name: '常用烟',
        nameKey: '常用烟',
        sortOrder: 0,
        created: tSame,
        updated: tSame,
      );
      final group = ImpactGroup(
        name: 'A点爆点组',
        type: GrenadeType.smoke,
        impactXRatio: 0.6,
        impactYRatio: 0.6,
        layerId: 0,
        created: tSame,
        updated: tSame,
      );
      final tagA = Tag(
        tagUuid: 'tag-a',
        name: 'A点',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.custom,
        mapId: 0,
        updated: tSame,
      );
      final tagB = Tag(
        tagUuid: 'tag-b',
        name: '快攻',
        colorValue: 0xFF2196F3,
        dimension: TagDimension.custom,
        mapId: 0,
        updated: tSame,
      );
      late Grenade localGrenade;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        folder.mapId = map.id;
        group.layerId = layer.id;
        tagA.mapId = map.id;
        tagB.mapId = map.id;
        await isar.favoriteFolders.put(folder);
        await isar.impactGroups.put(group);
        await isar.tags.putAll([tagA, tagB]);
        localGrenade = Grenade(
          title: 'VIP烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.3,
          uniqueId: 'legacy-digest-g1',
          isFavorite: true,
          created: tSame,
          updated: tSame,
        )
          ..impactXRatio = 0.6
          ..impactYRatio = 0.6
          ..favoriteFolderId = folder.id
          ..impactGroupId = group.id;
        await isar.grenades.put(localGrenade);
        localGrenade.layer.value = layer;
        await localGrenade.layer.save();
        await isar.grenadeTags.putAll([
          GrenadeTag(grenadeId: localGrenade.id, tagId: tagB.id),
          GrenadeTag(grenadeId: localGrenade.id, tagId: tagA.id),
        ]);
      });

      final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
      // 模拟旧版包仅含 isFavorite: true 与未排序/带空白的 tagUuids，缺失 favoriteFolderRef / impactGroupRef
      final legacySharedItem = <String, dynamic>{
        'uniqueId': 'legacy-digest-g1',
        'mapName': 'Mirage',
        'layerName': 'Default',
        'title': 'VIP烟',
        'type': GrenadeType.smoke,
        'team': TeamType.t,
        'author': null,
        'sourceUrl': null,
        'sourceNote': null,
        'description': null,
        'x': 0.2,
        'y': 0.3,
        'impactX': 0.6,
        'impactY': 0.6,
        'impactAreaStrokes': null,
        'tagUuids': [' tag-b ', '', 'tag-a', 'tag-b'],
        'isFavorite': true,
        'steps': const <Map<String, dynamic>>[],
        'createdAt': tSame.millisecondsSinceEpoch,
        'updatedAt': tSame.millisecondsSinceEpoch,
      };
      expect(
        await builder.shouldImportGrenadeOverLocal(
          localGrenade,
          legacySharedItem,
          const {},
          mode: ImportPackageMode.normal,
        ),
        isFalse,
      );

      final digestUnordered = buildSharedGrenadeDigest(
        {
          'uniqueId': 'g-norm',
          'title': 'Test',
          'tagUuids': [' z-tag ', '', 'a-tag', 'z-tag'],
          'steps': const <Map<String, dynamic>>[],
        },
        const {},
      );
      final digestOrdered = buildSharedGrenadeDigest(
        {
          'uniqueId': 'g-norm',
          'title': 'Test',
          'tagUuids': ['a-tag', 'z-tag'],
          'steps': const <Map<String, dynamic>>[],
        },
        const {},
      );
      expect(digestUnordered, digestOrdered);

      final digestMissingTags = buildSharedGrenadeDigest(
        {
          'uniqueId': 'g-norm',
          'title': 'Test',
          'steps': const <Map<String, dynamic>>[],
        },
        const {},
      );
      final digestEmptyTags = buildSharedGrenadeDigest(
        {
          'uniqueId': 'g-norm',
          'title': 'Test',
          'tagUuids': const <String>[],
          'steps': const <Map<String, dynamic>>[],
        },
        const {},
      );
      expect(digestMissingTags, digestEmptyTags);
    });
  });

  group('第四轮 R4-CORE-01/02/04/05 回归', () {
    testWidgets(
      'R4-CORE-01: ImportPreviewScreen 导入期间冻结返回/筛选/全选/勾选/预览且沿用初始选择快照',
      timeout: const Timeout(Duration(seconds: 20)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory rootDir;
        late Directory dbDir;
        late String pkgPath;
        late Isar isar;
        await tester.runAsync(() async {
          rootDir =
              await Directory.systemTemp.createTemp('gh_r4_import_freeze_');
          dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
          pkgPath = p.join(rootDir.path, 'multi_map.cs2pkg');
          isar = await _openTestIsar(dbDir, 'r4_import_freeze');
          final mapA = GameMap(name: 'Mirage', backgroundPath: '');
          final mapB = GameMap(name: 'Inferno', backgroundPath: '');
          final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.putAll([mapA, mapB]);
            await isar.mapLayers.putAll([layerA, layerB]);
            mapA.layers.add(layerA);
            mapB.layers.add(layerB);
            await mapA.layers.save();
            await mapB.layers.save();
            final g1 = Grenade(
              title: '拱门烟',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.2,
              yRatio: 0.3,
              uniqueId: 'r4-g1',
            );
            final g2 = Grenade(
              title: '中路闪',
              type: GrenadeType.flash,
              team: TeamType.t,
              xRatio: 0.4,
              yRatio: 0.5,
              uniqueId: 'r4-g2',
            );
            final g3 = Grenade(
              title: '香蕉火',
              type: GrenadeType.molotov,
              team: TeamType.ct,
              xRatio: 0.6,
              yRatio: 0.7,
              uniqueId: 'r4-g3',
            );
            await isar.grenades.putAll([g1, g2, g3]);
            g1.layer.value = layerA;
            g2.layer.value = layerA;
            g3.layer.value = layerB;
            await g1.layer.save();
            await g2.layer.save();
            await g3.layer.save();
          });

          final stageDir = Directory(p.join(rootDir.path, 'stage'))
            ..createSync();
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          await packageFilesInIsolate(
            PackageParams(
              exportDirPath: stageDir.path,
              zipPath: pkgPath,
              jsonData: jsonEncode({
                'schemaVersion': exportSchemaVersion,
                'packageType': packageTypeExport,
                'maps': [
                  {'mapName': 'Mirage', 'backgroundPath': '', 'iconPath': ''},
                  {'mapName': 'Inferno', 'backgroundPath': '', 'iconPath': ''},
                ],
                'grenades': [
                  {
                    'uniqueId': 'r4-g1',
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'title': '拱门烟',
                    'type': GrenadeType.smoke,
                    'team': TeamType.t,
                    'x': 0.2,
                    'y': 0.3,
                    'createdAt': nowMs,
                    'updatedAt': nowMs,
                    'steps': const <Map<String, dynamic>>[],
                  },
                  {
                    'uniqueId': 'r4-g2',
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'title': '中路闪',
                    'type': GrenadeType.flash,
                    'team': TeamType.t,
                    'x': 0.4,
                    'y': 0.5,
                    'createdAt': nowMs,
                    'updatedAt': nowMs,
                    'steps': const <Map<String, dynamic>>[],
                  },
                  {
                    'uniqueId': 'r4-g3',
                    'mapName': 'Inferno',
                    'layerName': 'Default',
                    'title': '香蕉火',
                    'type': GrenadeType.molotov,
                    'team': TeamType.ct,
                    'x': 0.6,
                    'y': 0.7,
                    'createdAt': nowMs,
                    'updatedAt': nowMs,
                    'steps': const <Map<String, dynamic>>[],
                  },
                ],
              }),
              filesToCopy: const [],
              schemaVersion: exportSchemaVersion,
              packageType: packageTypeExport,
            ),
          );
          await isar.writeTxn(() => isar.grenades.clear());
        });

        final txnEntered = Completer<void>();
        final txnGate = Completer<void>();
        var gateWriteTxn = false;
        final proxyIsar = _GateWriteTxnIsar(
          isar,
          onWriteTxn: () async {
            if (!gateWriteTxn) return;
            if (!txnEntered.isCompleted) txnEntered.complete();
            await txnGate.future;
          },
        );

        addTearDown(() async {
          if (!txnGate.isCompleted) txnGate.complete();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await rootDir.exists()) await rootDir.delete(recursive: true);
          });
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () {
                      Navigator.push(
                        ctx,
                        MaterialPageRoute(
                          builder: (_) =>
                              ImportPreviewScreen(filePath: pkgPath),
                        ),
                      );
                    },
                    child: const Text('打开预览'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开预览'));
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find
              .byType(ImportPreviewMapSelectionView)
              .evaluate()
              .isNotEmpty) {
            break;
          }
        }
        expect(find.byType(ImportPreviewMapSelectionView), findsOneWidget);

        await tester.tap(find.text('Mirage'));
        await tester.pumpAndSettle();
        expect(find.byType(ImportPreviewTypeFilterBar), findsOneWidget);
        expect(find.byType(ImportPreviewSelectAllBar), findsOneWidget);

        gateWriteTxn = true;
        await tester.tap(find.text('确认导入 (3 个道具)'));
        await tester.pump();
        for (var i = 0; i < 60 && !txnEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(txnEntered.isCompleted, isTrue);

        final popScope = tester.widget<PopScope>(find.byType(PopScope).last);
        expect(popScope.canPop, isFalse);
        final backBtn = tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.arrow_back),
        );
        expect(backBtn.onPressed, isNull);

        final smokeChip = tester.widget<FilterChip>(
          find.ancestor(
            of: find.text('烟雾'),
            matching: find.byType(FilterChip),
          ),
        );
        expect(smokeChip.onSelected, isNull);

        final selectAllCheckbox = tester.widget<Checkbox>(
          find.descendant(
            of: find.byType(ImportPreviewSelectAllBar),
            matching: find.byType(Checkbox),
          ),
        );
        expect(selectAllCheckbox.onChanged, isNull);

        final firstTile = tester.widget<ListTile>(
          find.descendant(
            of: find.byType(ImportPreviewGrenadeTile).first,
            matching: find.byType(ListTile),
          ),
        );
        expect(firstTile.enabled, isFalse);
        expect(firstTile.onTap, isNull);

        final previewBtn = tester.widget<IconButton>(
          find.descendant(
            of: find.byType(ImportPreviewGrenadeTile).first,
            matching: find.byType(IconButton),
          ),
        );
        expect(previewBtn.onPressed, isNull);

        await Navigator.maybePop(
          tester.element(find.byType(ImportPreviewScreen)),
        );
        await tester.pump();
        expect(find.byType(ImportPreviewScreen), findsOneWidget);

        txnGate.complete();
        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.byType(ImportPreviewScreen).evaluate().isEmpty) break;
        }
        expect(find.byType(ImportPreviewScreen), findsNothing);
        final imported = await tester.runAsync(
          () => isar.grenades.where().findAll(),
        );
        expect(imported!.map((e) => e.uniqueId).toSet(),
            {'r4-g1', 'r4-g2', 'r4-g3'});

        await tester.pumpWidget(
          MaterialApp(
            home: ImportPreviewMapSelectionView(
              preview: PackagePreviewResult(
                filePath: pkgPath,
                maps: const [],
                grenadesByMap: const {'Mirage': []},
                memoryImages: const {},
              ),
              isar: isar,
              enabled: false,
              onSelectMap: (_) {},
              bottomBar: const SizedBox.shrink(),
            ),
          ),
        );
        await tester.pump();
        final mapTile = tester.widget<ListTile>(find.byType(ListTile).first);
        expect(mapTile.enabled, isFalse);
        expect(mapTile.onTap, isNull);
      },
    );

    testWidgets(
      'R4-CORE-02: 墓碑组件对越界 deletedAt 与畸形 payload 字段类型安全回退不抛异常',
      (tester) async {
        const outOfRangeMs = 9999999999999999;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListView(
                children: [
                  ImportPreviewTombstoneTile(
                    item: PackageGrenadeTombstoneData(
                      uniqueId: 'g-oob',
                      mapName: 'Mirage',
                      deletedAt: outOfRangeMs,
                    ),
                    localGrenade: null,
                  ),
                  ImportPreviewEntityTombstoneTile(
                    item: PackageEntityTombstoneData(
                      entityType: LanSyncEntityTombstoneType.tag,
                      entityKey: 'tag-key',
                      mapName: 'Mirage',
                      deletedAt: outOfRangeMs,
                      payload: {
                        'tagName': 123,
                        'dimension': double.nan,
                      },
                    ),
                  ),
                  ImportPreviewEntityTombstoneTile(
                    item: PackageEntityTombstoneData(
                      entityType: LanSyncEntityTombstoneType.area,
                      entityKey: 'area-key',
                      mapName: 'Mirage',
                      deletedAt: outOfRangeMs,
                      payload: {
                        'tagName': ['bad'],
                        'layerName': {'bad': true},
                      },
                    ),
                  ),
                  ImportPreviewEntityTombstoneTile(
                    item: PackageEntityTombstoneData(
                      entityType: LanSyncEntityTombstoneType.favoriteFolder,
                      entityKey: 'folder-key',
                      mapName: 'Mirage',
                      deletedAt: outOfRangeMs,
                      payload: {'name': 999},
                    ),
                  ),
                  ImportPreviewEntityTombstoneTile(
                    item: PackageEntityTombstoneData(
                      entityType: LanSyncEntityTombstoneType.impactGroup,
                      entityKey: 'group-key',
                      mapName: 'Mirage',
                      deletedAt: outOfRangeMs,
                      payload: {
                        'name': false,
                        'layerName': 456,
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('标签：tag-key'), findsOneWidget);
        expect(find.text('区域：area-key'), findsOneWidget);
        expect(find.text('收藏夹：folder-key'), findsOneWidget);
        expect(find.text('爆点分组：group-key'), findsOneWidget);
        expect(find.textContaining('Mirage · -'), findsWidgets);
      },
    );

    test(
      'R4-CORE-04: FavoriteFolderService Zone可重入串行锁防死锁且并发创建/改名/删夹不重名不复活',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            await Directory.systemTemp.createTemp('gh_r4_fav_lock_');
        final isar = await _openTestIsar(tempDir, 'r4_fav_lock');
        addTearDown(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
        });

        final service = FavoriteFolderService(isar);

        // 1) 同调用链可重入不自死锁：getOrCreateDefaultFolder -> createFolder；deleteFolder(moveToDefault) -> getOrCreateDefaultFolder -> createFolder
        final tempFolder = await service.createFolder(map.id, '临时夹');
        final gMove = Grenade(
          title: '待迁移烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.3,
          isFavorite: true,
          favoriteFolderId: tempFolder.id,
        );
        await isar.writeTxn(() async {
          await isar.grenades.put(gMove);
          gMove.layer.value = layer;
          await gMove.layer.save();
        });
        await service.deleteFolder(
          tempFolder.id,
          FavoriteFolderDeleteStrategy.moveToDefault,
        );
        final foldersAfterMove = await service.getFoldersByMap(map.id);
        expect(foldersAfterMove.length, 1);
        expect(
          foldersAfterMove.first.name,
          FavoriteFolderService.defaultFolderName,
        );
        final movedGrenade = await isar.grenades.get(gMove.id);
        expect(movedGrenade!.favoriteFolderId, foldersAfterMove.first.id);

        // 2) 并发创建同名收藏夹仅 1 个成功，另一个抛重名异常
        final results = await Future.wait([
          service
              .createFolder(map.id, '常用烟')
              .then<Object?>((f) => f, onError: (Object e) => e),
          service
              .createFolder(map.id, ' 常用烟 ')
              .then<Object?>((f) => f, onError: (Object e) => e),
        ]);
        expect(results.whereType<FavoriteFolder>().length, 1);
        expect(results.whereType<StateError>().length, 1);

        // 3) 并发删除与改名/收藏同一收藏夹不会复活已删收藏夹
        final target = results.whereType<FavoriteFolder>().first;
        final gRace = Grenade(
          title: '竞态闪',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        await isar.writeTxn(() async {
          await isar.grenades.put(gRace);
          gRace.layer.value = layer;
          await gRace.layer.save();
        });
        await Future.wait([
          service.deleteFolder(
            target.id,
            FavoriteFolderDeleteStrategy.unfavorite,
          ),
          service.renameFolder(target.id, '新名').catchError((_) {}),
          service
              .setFavorite(gRace.id, favorite: true, folderId: target.id)
              .catchError((_) {}),
        ]);
        expect(await isar.favoriteFolders.get(target.id), isNull);
        final gRaceAfter = await isar.grenades.get(gRace.id);
        expect(gRaceAfter!.favoriteFolderId, isNull);

        // 4) 已删道具在 setFavorite / moveFavorite 中不会被事务外快照复活
        final gDeleted = Grenade(
          title: '待删雷',
          type: GrenadeType.he,
          team: TeamType.t,
          xRatio: 0.5,
          yRatio: 0.5,
        );
        await isar.writeTxn(() async {
          await isar.grenades.put(gDeleted);
          gDeleted.layer.value = layer;
          await gDeleted.layer.save();
        });
        await isar.writeTxn(() => isar.grenades.delete(gDeleted.id));
        await service.setFavorite(gDeleted.id, favorite: true);
        expect(await isar.grenades.get(gDeleted.id), isNull);
      },
    );

    test(
      'R4-CORE-05: watchMapFavorites 取消后丢弃旧快照并安全关闭控制器',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            await Directory.systemTemp.createTemp('gh_r4_fav_watch_');
        final isar = await _openTestIsar(tempDir, 'r4_fav_watch');
        addTearDown(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        await isar.writeTxn(() => isar.gameMaps.put(map));

        final service = FavoriteFolderService(isar);
        final events = <List<FolderWithGrenades>>[];
        final errors = <Object>[];
        final firstReceived = Completer<void>();

        final sub = service.watchMapFavorites(map.id).listen(
          (data) {
            events.add(data);
            if (!firstReceived.isCompleted) firstReceived.complete();
          },
          onError: errors.add,
        );
        await firstReceived.future;
        expect(events, isNotEmpty);

        // 触发连续写入并在异步加载期间立即取消订阅，不应抛错或死锁
        unawaited(service.createFolder(map.id, 'A'));
        unawaited(service.createFolder(map.id, 'B'));
        await sub.cancel();
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(errors, isEmpty);

        // 再次订阅后快速连续写入，最终快照应包含全部最新收藏夹
        final latestEvents = <List<FolderWithGrenades>>[];
        final sub2 = service.watchMapFavorites(map.id).listen(latestEvents.add);
        await service.createFolder(map.id, 'C');
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(
          latestEvents.last.map((e) => e.folder.name).toSet(),
          containsAll({'A', 'B', 'C'}),
        );
        await sub2.cancel();
      },
    );
  });

  group('R8 数据包导出归档、导入合并与迁移回归', () {
    test('PKG-01: .jfif 支持、过滤无效 StepMedia、跳过并发删除对象及摘要过滤对称性', () async {
      expect(trackedImageExtensions.contains('.jfif'), isTrue);
      expect(trackedMediaExtensions.contains('.jfif'), isTrue);

      final rootDir = await Directory.systemTemp.createTemp('gh_r8_pkg01_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final mediaDir = Directory(p.join(rootDir.path, 'media'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r8_pkg01');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final jfifFile = File(p.join(mediaDir.path, 'shot.jfif'))
        ..writeAsBytesSync(const [1, 2, 3, 4]);
      final txtFile = File(p.join(mediaDir.path, 'notes.txt'))
        ..writeAsStringSync('not media');
      final missingPath = p.join(mediaDir.path, 'missing.jpg');

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final tSame = DateTime(2026, 11, 28, 10);
      late Grenade liveGrenade;
      late Grenade deletedGrenade;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();

        liveGrenade = Grenade(
          title: 'A烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.4,
          yRatio: 0.5,
          uniqueId: 'pkg01-live',
          created: tSame,
          updated: tSame,
        );
        deletedGrenade = Grenade(
          title: '待并发删除',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.2,
          yRatio: 0.3,
          uniqueId: 'pkg01-deleted',
          created: tSame,
          updated: tSame,
        );
        await isar.grenades.putAll([liveGrenade, deletedGrenade]);
        liveGrenade.layer.value = layer;
        deletedGrenade.layer.value = layer;
        await liveGrenade.layer.save();
        await deletedGrenade.layer.save();

        final step = GrenadeStep(title: '步骤1', description: '说明', stepIndex: 0);
        await isar.grenadeSteps.put(step);
        liveGrenade.steps.add(step);
        await liveGrenade.steps.save();

        final mEmpty =
            StepMedia(localPath: '   ', type: MediaType.image, sortOrder: 0);
        final mMissing = StepMedia(
            localPath: missingPath, type: MediaType.image, sortOrder: 1);
        final mTxt = StepMedia(
            localPath: txtFile.path, type: MediaType.image, sortOrder: 2);
        final mJfif = StepMedia(
            localPath: jfifFile.path, type: MediaType.image, sortOrder: 3);
        await isar.stepMedias.putAll([mEmpty, mMissing, mTxt, mJfif]);
        step.medias.addAll([mEmpty, mMissing, mTxt, mJfif]);
        await step.medias.save();
      });

      // 模拟 deletedGrenade 在内存中持有但已在 Isar 中并发删除
      await isar.writeTxn(() => isar.grenades.delete(deletedGrenade.id));

      final engine = PackageExportEngine(isar);
      final bundle =
          await engine.buildExportBundle([deletedGrenade, liveGrenade]);
      expect(bundle.grenades, hasLength(1));
      expect(bundle.grenades.single['uniqueId'], 'pkg01-live');
      final exportedMedias = ((bundle.grenades.single['steps'] as List).single
          as Map)['medias'] as List;
      expect(exportedMedias, hasLength(1));
      expect((exportedMedias.single as Map)['path'], 'shot.jfif');
      expect(bundle.filesToZip, equals({jfifFile.path}));

      final lanBuilder = LanSyncPackageBuilder(isar, engine);
      final localDigest = await lanBuilder.buildLocalGrenadeDigest(liveGrenade);
      final jfifHash = sha256BytesHex(jfifFile.readAsBytesSync());

      // 未传 availableArchiveFiles 时保留合法媒体，传入时过滤包外缺失项并过滤不支持扩展名
      final baseSharedPayload =
          Map<String, dynamic>.from(bundle.grenades.single);
      baseSharedPayload['steps'] = [
        {
          'title': '步骤1',
          'description': '说明',
          'index': 0,
          'medias': [
            {'path': '', 'type': MediaType.image, 'sortOrder': 0},
            {'path': 'notes.txt', 'type': MediaType.image, 'sortOrder': 2},
            {'path': 'shot.jfif', 'type': MediaType.image, 'sortOrder': 3},
          ],
        },
      ];
      final digestWithoutFilter = buildSharedGrenadeDigest(
        baseSharedPayload,
        {'shot.jfif': jfifHash},
      );
      expect(digestWithoutFilter, localDigest);

      final pkgPayload = Map<String, dynamic>.from(bundle.grenades.single);
      pkgPayload['steps'] = [
        {
          'title': '步骤1',
          'description': '说明',
          'index': 0,
          'medias': [
            {'path': 'shot.jfif', 'type': MediaType.image, 'sortOrder': 3},
            {'path': 'absent.png', 'type': MediaType.image, 'sortOrder': 4},
          ],
        },
      ];
      final pkgPath = p.join(rootDir.path, 'pkg01_missing_media.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'grenades': [pkgPayload],
          }),
          filesToCopy: [jfifFile.path],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      );
      final preview = await DataService(isar).previewPackage(pkgPath);
      expect(preview, isNotNull);
      expect(
          preview!.grenadesByMap['Mirage']!.single.status, ImportStatus.skip);
    });

    test('PKG-02: 更新道具后清理无引用且附近无存活非穿点爆点的旧 ImpactGroup 并写墓碑，保留包内显式分组', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir = await Directory.systemTemp.createTemp('gh_r8_pkg02_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r8_pkg02');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 28, 10);
      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      late ImpactGroup orphanOldGroup;
      late ImpactGroup preservedExplicitGroup;
      late ImpactGroup nearbySurvivorGroup;
      late Grenade updatedGrenade;
      late Grenade neighborGrenade;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();

        orphanOldGroup = ImpactGroup(
          name: '待清旧烟组',
          type: GrenadeType.smoke,
          impactXRatio: 0.15,
          impactYRatio: 0.15,
          layerId: layer.id,
          created: tOld,
          updated: tOld,
        );
        preservedExplicitGroup = ImpactGroup(
          name: '包内显式保留组',
          type: GrenadeType.smoke,
          impactXRatio: 0.35,
          impactYRatio: 0.35,
          layerId: layer.id,
          created: tOld,
          updated: tOld,
        );
        nearbySurvivorGroup = ImpactGroup(
          name: '邻近留存组',
          type: GrenadeType.molotov,
          impactXRatio: 0.60,
          impactYRatio: 0.60,
          layerId: layer.id,
          created: tOld,
          updated: tOld,
        );
        await isar.impactGroups.putAll([
          orphanOldGroup,
          preservedExplicitGroup,
          nearbySurvivorGroup,
        ]);

        updatedGrenade = Grenade(
          title: '移位烟',
          type: GrenadeType.smoke,
          xRatio: 0.1,
          yRatio: 0.1,
          uniqueId: 'pkg02-g1',
          created: tOld,
          updated: tOld,
        )
          ..impactXRatio = 0.15
          ..impactYRatio = 0.15
          ..impactGroupId = orphanOldGroup.id;
        neighborGrenade = Grenade(
          title: '同圈火',
          type: GrenadeType.molotov,
          xRatio: 0.5,
          yRatio: 0.5,
          uniqueId: 'pkg02-g2',
          created: tOld,
          updated: tOld,
        )
          ..impactXRatio = 0.605
          ..impactYRatio = 0.605;
        await isar.grenades.putAll([updatedGrenade, neighborGrenade]);
        updatedGrenade.layer.value = layer;
        neighborGrenade.layer.value = layer;
        await updatedGrenade.layer.save();
        await neighborGrenade.layer.save();
      });

      final pkgPath = p.join(rootDir.path, 'pkg02.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'impactGroups': [
              {
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '包内显式保留组',
                'type': GrenadeType.smoke,
                'impactXRatio': 0.35,
                'impactYRatio': 0.35,
                'createdAt': tOld.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'pkg02-g1',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': '移位烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'x': 0.1,
                'y': 0.1,
                'impactX': 0.85,
                'impactY': 0.85,
                'steps': const <Map<String, dynamic>>[],
                'createdAt': tOld.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(preview, isNotNull);
      await dataService.importFromPreview(
        preview!,
        {'pkg02-g1'},
        mode: ImportPackageMode.lanSync,
      );

      expect(await isar.impactGroups.get(orphanOldGroup.id), isNull);
      expect(await isar.impactGroups.get(preservedExplicitGroup.id), isNotNull);
      expect(await isar.impactGroups.get(nearbySurvivorGroup.id), isNotNull);

      final tombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: [LanSyncEntityTombstoneType.impactGroup],
      );
      final deletedKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.smoke,
        name: '待清旧烟组',
        impactXRatio: 0.15,
        impactYRatio: 0.15,
      );
      expect(tombstones.values.any((e) => e.entityKey == deletedKey), isTrue);
    });

    test('PKG-03: normal 模式缺失或 null favoriteFolderRef 的收藏自动归档并保留同图原收藏夹',
        () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir = await Directory.systemTemp.createTemp('gh_r8_pkg03_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r8_pkg03');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 28, 10);
      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });
      final customFolder =
          await FavoriteFolderService(isar).createFolder(map.id, '常用战术');
      late Grenade existingFav;
      await isar.writeTxn(() async {
        existingFav = Grenade(
          title: '旧收藏',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
          uniqueId: 'pkg03-existing',
          isFavorite: true,
          favoriteFolderId: customFolder.id,
          created: tOld,
          updated: tOld,
        );
        await isar.grenades.put(existingFav);
        existingFav.layer.value = layer;
        await existingFav.layer.save();
      });

      final pkgPath = p.join(rootDir.path, 'pkg03_normal_fav.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'grenades': [
              {
                'uniqueId': 'pkg03-new-null-ref',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': '新收藏无夹引用',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'x': 0.3,
                'y': 0.3,
                'isFavorite': true,
                'favoriteFolderRef': null,
                'steps': const <Map<String, dynamic>>[],
                'createdAt': tNew.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
              {
                'uniqueId': 'pkg03-existing',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': '更新保留原夹',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'x': 0.2,
                'y': 0.2,
                'isFavorite': true,
                'steps': const <Map<String, dynamic>>[],
                'createdAt': tOld.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      );

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(pkgPath);
      expect(preview, isNotNull);
      await dataService.importFromPreview(
        preview!,
        {'pkg03-new-null-ref', 'pkg03-existing'},
        mode: ImportPackageMode.normal,
      );

      final defaultFolder =
          await FavoriteFolderService(isar).getOrCreateDefaultFolder(map.id);
      final created = await isar.grenades
          .filter()
          .uniqueIdEqualTo('pkg03-new-null-ref')
          .findFirst();
      expect(created?.isFavorite, isTrue);
      expect(created?.favoriteFolderId, defaultFolder.id);

      final updated = await isar.grenades.get(existingFav.id);
      expect(updated?.isFavorite, isTrue);
      expect(updated?.favoriteFolderId, customFolder.id);
    });

    test('PKG-04: 打包异常清理残留半截包且媒体缓存按区分大小写文件名与哈希隔离', () async {
      final rootDir = await Directory.systemTemp.createTemp('gh_r8_pkg04_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final dataDir = Directory(p.join(rootDir.path, 'data'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r8_pkg04');
      _mockTempPathProvider(rootDir);
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      // 构造 exportDirPath 与 zipPath 父目录冲突以在写入阶段触发异常，验证不残留 zip 文件
      final badExportDir = Directory(p.join(rootDir.path, 'conflict_dir'))
        ..createSync();
      final zipAsDirPath = p.join(rootDir.path, 'bad_target.cs2pkg');
      Directory(zipAsDirPath).createSync();
      await expectLater(
        packageFilesInIsolate(
          PackageParams(
            exportDirPath: badExportDir.path,
            zipPath: zipAsDirPath,
            jsonData: '{}',
            filesToCopy: const [],
            schemaVersion: exportSchemaVersion,
            packageType: packageTypeExport,
          ),
        ),
        throwsA(anything),
      );
      expect(File(zipAsDirPath).existsSync(), isFalse);

      final zipForCache = p.join(rootDir.path, 'case_cache.cs2pkg');
      final bytesUpper = const [11, 22, 33];
      final bytesLower = const [44, 55, 66];
      final encoder = ZipFileEncoder();
      encoder.create(zipForCache);
      encoder.addArchiveFile(ArchiveFile.bytes('A.png', bytesUpper));
      encoder.addArchiveFile(ArchiveFile.bytes('a.png', bytesLower));
      await encoder.close();

      final hashUpper = sha256BytesHex(bytesUpper);
      final hashLower = sha256BytesHex(bytesLower);
      final preview = PackagePreviewResult(
        grenadesByMap: const {},
        filePath: zipForCache,
        memoryImages: const {},
        availablePackageFiles: const {'A.png', 'a.png'},
        packageFileHashes: {'A.png': hashUpper, 'a.png': hashLower},
        packageFileSizes: {
          'A.png': bytesUpper.length,
          'a.png': bytesLower.length,
        },
      );

      final importer = PackageTombstoneAndMapImporter(
        isar,
        MediaCleanupDelegate(isar),
      );
      final cache = <String, String>{};
      late String? outUpper;
      late String? outLower;
      await withOpenedCs2PackageArchive(zipForCache, (archive) async {
        outUpper = await importer.materializePackageMediaFile(
          preview: preview,
          packageArchive: archive,
          packageMediaPath: 'A.png',
          dataPath: dataDir.path,
          importedMediaPathCache: cache,
        );
        outLower = await importer.materializePackageMediaFile(
          preview: preview,
          packageArchive: archive,
          packageMediaPath: 'a.png',
          dataPath: dataDir.path,
          importedMediaPathCache: cache,
        );
      });
      expect(outUpper, isNotNull);
      expect(outLower, isNotNull);
      expect(outUpper, isNot(outLower));
      expect(File(outUpper!).readAsBytesSync(), bytesUpper);
      expect(File(outLower!).readAsBytesSync(), bytesLower);
      expect(cache.containsKey('A.png|$hashUpper'), isTrue);
      expect(cache.containsKey('a.png|$hashLower'), isTrue);
    });

    test('PKG-05: upsertMapsForImport 对自定义地图 backgroundPath 拒绝 assets 路径',
        () async {
      final rootDir = await Directory.systemTemp.createTemp('gh_r8_pkg05_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final dataDir = Directory(p.join(rootDir.path, 'data'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r8_pkg05');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final localBg = File(p.join(dataDir.path, 'local_bg.png'))
        ..writeAsBytesSync(const [1, 2, 3]);
      final existingCustom =
          GameMap(name: 'CustomExisting', backgroundPath: localBg.path);
      final existingLayer =
          MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(existingCustom);
        await isar.mapLayers.put(existingLayer);
        existingCustom.layers.add(existingLayer);
        await existingCustom.layers.save();
      });

      final importer = PackageTombstoneAndMapImporter(
        isar,
        MediaCleanupDelegate(isar),
      );
      final preview = PackagePreviewResult(
        grenadesByMap: const {},
        filePath: 'dummy.cs2pkg',
        memoryImages: const {},
        maps: [
          PackageMapData(
            mapName: 'CustomNew',
            backgroundPath: 'assets/maps/hack_bg.webp',
            iconPath: '',
            layers: const [
              PackageMapLayerData(name: 'Default', assetPath: '', sortOrder: 0),
            ],
          ),
          PackageMapData(
            mapName: 'CustomExisting',
            backgroundPath: 'assets/maps/override_bg.webp',
            iconPath: '',
            layers: const [
              PackageMapLayerData(name: 'Default', assetPath: '', sortOrder: 0),
            ],
          ),
        ],
      );

      await importer.upsertMapsForImport(
        preview,
        packageArchive: null,
        dataPath: dataDir.path,
        importedMediaPathCache: {},
      );

      final createdMap =
          await isar.gameMaps.filter().nameEqualTo('CustomNew').findFirst();
      expect(createdMap, isNotNull);
      expect(createdMap!.backgroundPath, isEmpty);

      final reloadedExisting = await isar.gameMaps.get(existingCustom.id);
      expect(reloadedExisting?.backgroundPath, localBg.path);
    });

    test('PKG-06: upsertTagsForImport 计入被合并标签且 moveToDefault 清理未迁入残留道具',
        () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir = await Directory.systemTemp.createTemp('gh_r8_pkg06_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r8_pkg06');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 28, 10);
      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      late Tag tagWinner;
      late Tag tagOccupant;
      late FavoriteFolder victimFolder;
      late Grenade staleUnfavGrenade;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();

        tagWinner = Tag(
          tagUuid: 'pkg06-tag-win',
          name: '旧名A',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: tOld,
        );
        tagOccupant = Tag(
          tagUuid: 'pkg06-tag-occ',
          name: '统一名',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: tNew,
        );
        await isar.tags.putAll([tagWinner, tagOccupant]);

        victimFolder = FavoriteFolder(
          mapId: map.id,
          name: '待删夹',
          nameKey: '待删夹',
          created: tOld,
          updated: tOld,
        );
        await isar.favoriteFolders.put(victimFolder);

        staleUnfavGrenade = Grenade(
          title: '脏关联道具',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
          uniqueId: 'pkg06-stale-g',
          isFavorite: false,
          favoriteFolderId: victimFolder.id,
          created: tOld,
          updated: tOld,
        );
        await isar.grenades.put(staleUnfavGrenade);
        staleUnfavGrenade.layer.value = layer;
        await staleUnfavGrenade.layer.save();
      });

      // occupant 更新时间为 tNew，winner 改名为“统一名”但时间戳为 tOld.add(1m)，将合并进 occupant 并从 toPut 移除
      final tMid = tOld.add(const Duration(minutes: 1));
      var changedTagCount = -1;
      await PackageImportEntityUpserter(isar).upsertTagsForImport(
        PackagePreviewResult(
          grenadesByMap: const {},
          filePath: 'dummy.cs2pkg',
          memoryImages: const {},
          schemaVersion: exportSchemaVersion,
          tags: [
            PackageTagData(
              tagUuid: 'pkg06-tag-win',
              mapName: 'Mirage',
              name: '统一名',
              dimension: TagDimension.custom,
              colorValue: 0xFF4CAF50,
              isSystem: false,
              updatedAt: tMid.millisecondsSinceEpoch,
            ),
          ],
        ),
        const {'pkg06-tag-win'},
        tagResolutions: const {},
        onChangedCount: (count) => changedTagCount = count,
      );
      expect(changedTagCount, 1);
      expect(await isar.tags.get(tagWinner.id), isNull);

      final importer = PackageTombstoneAndMapImporter(
        isar,
        MediaCleanupDelegate(isar),
      );
      await importer.applyEntityTombstones(
        PackagePreviewResult(
          grenadesByMap: const {},
          filePath: 'dummy.cs2pkg',
          memoryImages: const {},
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
          isTrustedPackage: true,
          entityTombstones: [
            PackageEntityTombstoneData(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                mapName: 'Mirage',
                nameKey: '待删夹',
              ),
              mapName: 'Mirage',
              deletedAt: tNew.millisecondsSinceEpoch,
              payload: {
                'nameKey': '待删夹',
                'deleteStrategy':
                    FavoriteFolderDeleteStrategy.moveToDefault.name,
              },
            ),
          ],
        ),
      );
      final reloadedStale = await isar.grenades.get(staleUnfavGrenade.id);
      expect(reloadedStale?.isFavorite, isFalse);
      expect(reloadedStale?.favoriteFolderId, isNull);
    });

    test('PKG-07: MigrationService 归并重复收藏夹/清孤儿收藏/补空白 UUID 与 strokeWidth 兜底',
        () async {
      final rootDir = await Directory.systemTemp.createTemp('gh_r8_pkg07_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r8_pkg07');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final map = GameMap(name: 'Mirage', backgroundPath: 'assets/bg.webp');
      final layer = MapLayer(
          name: 'Default', assetPath: 'assets/radar.svg', sortOrder: 0);
      late FavoriteFolder keepFolder;
      late FavoriteFolder dupFolder;
      late Grenade dupMember;
      late Grenade orphanFav;
      late Grenade whitespaceUuid;
      late Tag areaTag;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();

        keepFolder = FavoriteFolder(
          mapId: map.id,
          name: '战术',
          nameKey: '战术',
          sortOrder: 0,
        );
        dupFolder = FavoriteFolder(
          mapId: map.id,
          name: ' 战术 ',
          nameKey: '',
          sortOrder: 1,
        );
        await isar.favoriteFolders.putAll([keepFolder, dupFolder]);

        dupMember = Grenade(
          title: '成员道具',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
          uniqueId: '   ',
          isFavorite: true,
          favoriteFolderId: dupFolder.id,
        );
        orphanFav = Grenade(
          title: '孤儿收藏',
          type: GrenadeType.flash,
          xRatio: 0.3,
          yRatio: 0.3,
          uniqueId: 'pkg07-orphan',
          isFavorite: true,
          favoriteFolderId: dupFolder.id,
        );
        whitespaceUuid = dupMember;
        await isar.grenades.putAll([dupMember, orphanFav]);
        dupMember.layer.value = layer;
        await dupMember.layer.save();

        areaTag = Tag(
          tagUuid: 'pkg07-area-tag',
          name: '中路',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
        );
        await isar.tags.put(areaTag);
        await isar.mapAreas.put(MapArea(
          name: '中路',
          colorValue: 0xFF4CAF50,
          strokes: jsonEncode([
            {
              'strokeWidth': 32.0,
              'points': [
                {'x': 0.1, 'y': 0.1},
                {'x': 0.3, 'y': 0.3},
              ],
            },
          ]),
          mapId: map.id,
          layerId: layer.id,
          tagId: areaTag.id,
          createdAt: DateTime.now(),
        ));
      });

      final migration = MigrationService(isar);
      expect(await migration.migrateGrenadeUuids(), 1);
      final fixedUuidGrenade = await isar.grenades.get(whitespaceUuid.id);
      expect(fixedUuidGrenade?.uniqueId?.trim(), isNotEmpty);

      expect(await migration.migrateFavoriteFolders(), greaterThanOrEqualTo(2));
      expect(await isar.favoriteFolders.get(keepFolder.id), isNotNull);
      expect(await isar.favoriteFolders.get(dupFolder.id), isNull);
      final migratedMember = await isar.grenades.get(dupMember.id);
      expect(migratedMember?.isFavorite, isTrue);
      expect(migratedMember?.favoriteFolderId, keepFolder.id);
      final cleanedOrphan = await isar.grenades.get(orphanFav.id);
      expect(cleanedOrphan?.isFavorite, isFalse);
      expect(cleanedOrphan?.favoriteFolderId, isNull);

      final exported = await const DefaultAreaExportService()
          .exportCurrentMapDefaultAreaPresets(
        map: map,
        isar: isar,
      );
      expect(exported, contains('"w":40'));
    });
  });

  group('第十轮 package_sync_helpers 与 CloudPackageService 边界及并发回归', () {
    test('roundRatio3 与 readSafeDateTimeFromMs 覆盖 1e308 与 int64 最小值等极值边界', () {
      expect(roundRatio3(1e308), 0.0);
      expect(roundRatio3(-1e308), 0.0);
      expect(roundRatio3(double.infinity), 0.0);
      expect(roundRatio3(double.negativeInfinity), 0.0);
      expect(roundRatio3(double.nan), 0.0);
      expect(roundRatio3(0.1236), 0.124);

      final fallback = DateTime.fromMillisecondsSinceEpoch(123456);
      const int64Min = -0x8000000000000000;
      expect(readSafeDateTimeFromMs(int64Min, fallback: fallback), fallback);
      expect(readSafeDateTimeFromMs(null, fallback: fallback), fallback);
      expect(
        readSafeDateTimeFromMs(8640000000000001, fallback: fallback),
        fallback,
      );
      expect(
        readSafeDateTimeFromMs(-8640000000000001, fallback: fallback),
        fallback,
      );
      expect(
        readSafeDateTimeFromMs(8640000000000000, fallback: fallback),
        DateTime.fromMillisecondsSinceEpoch(8640000000000000),
      );
      expect(
        readSafeDateTimeFromMs(-8640000000000000, fallback: fallback),
        DateTime.fromMillisecondsSinceEpoch(-8640000000000000),
      );
    });

    test('CloudPackageService 并发同 taskKey 覆盖退出不误删新请求按 url 取消索引', () async {
      final tmpDir =
          await Directory.systemTemp.createTemp('gh_r10_cloud_cancel_');
      _mockTempPathProvider(tmpDir);
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final req1Arrived = Completer<void>();
        final req1Release = Completer<void>();
        final req2Arrived = Completer<void>();
        final req2Release = Completer<void>();
        Socket? req2Socket;
        var reqCount = 0;

        addTearDown(() async {
          if (!req1Release.isCompleted) req1Release.complete();
          if (!req2Release.isCompleted) req2Release.complete();
          req2Socket?.destroy();
          await server.close(force: true);
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });

        server.listen((req) async {
          reqCount++;
          if (reqCount == 1) {
            if (!req1Arrived.isCompleted) req1Arrived.complete();
            await req1Release.future.timeout(const Duration(seconds: 5));
            try {
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
            } catch (_) {}
            return;
          }
          if (!req2Arrived.isCompleted) req2Arrived.complete();
          final socket = await req.response.detachSocket(writeHeaders: false);
          req2Socket = socket;
          socket.add(
            utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: 10240\r\n\r\n'),
          );
          socket.add(List<int>.filled(32, 7));
          await socket.flush();
          await req2Release.future.timeout(const Duration(seconds: 5));
          socket.destroy();
        });

        final url = 'http://127.0.0.1:${server.port}/concurrent_pack.cs2pkg';
        const sharedTaskKey = 'r10-shared-task-key';

        final fut1 = CloudPackageService.downloadPackage(
          url,
          taskKey: sharedTaskKey,
        );
        await req1Arrived.future;

        final req2Progress = Completer<void>();
        final fut2 = CloudPackageService.downloadPackage(
          url,
          taskKey: sharedTaskKey,
          onProgress: (_, __) {
            if (!req2Progress.isCompleted) req2Progress.complete();
          },
        );
        await req2Arrived.future;
        await req2Progress.future;

        // 确保旧请求已在被替换后退出 finally，再按 url 触发取消以验证索引仍在
        expect(await fut1, isNull);
        CloudPackageService.cancelDownload(url);
        expect(
          await fut2.timeout(const Duration(seconds: 3)),
          isNull,
        );
        if (!req1Release.isCompleted) req1Release.complete();
        if (!req2Release.isCompleted) req2Release.complete();
        expect(tmpDir.listSync(), isEmpty);
      }, _DirectHttpOverrides());
    });
  });

  group('R12-S2-06 导入串行锁与系统区域墓碑 prefs 序列化回归', () {
    test('并发两次调用 importFromPreview 串行落库且不产生重复实体或悬空引用', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r12_concurrent_import_');
      final srcDir = Directory(p.join(rootDir.path, 'src'))..createSync();
      final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
      final tempDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
      _mockTempPathProvider(tempDir);

      final srcIsar = await _openTestIsar(srcDir, 'r12_src');
      final dstIsar = await _openTestIsar(dstDir, 'r12_dst');
      addTearDown(() async {
        if (srcIsar.isOpen) await srcIsar.close(deleteFromDisk: true);
        if (dstIsar.isOpen) await dstIsar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final mediaBytes = List<int>.generate(64, (i) => (i * 5) % 256);
      final mediaFile = File(p.join(srcDir.path, 'r12_spot.jpg'))
        ..writeAsBytesSync(mediaBytes);
      final now = DateTime.fromMillisecondsSinceEpoch(1760000000000);

      final srcMap = GameMap(
        name: 'Mirage',
        backgroundPath: 'assets/backgrounds/mirage_bg.webp',
        iconPath: 'assets/icons/mirage_icon.svg',
      );
      final srcLayer = MapLayer(
        name: 'Default',
        assetPath: 'assets/maps/mirage.png',
        sortOrder: 0,
      );
      final dstMap = GameMap(
        name: 'Mirage',
        backgroundPath: 'assets/backgrounds/mirage_bg.webp',
        iconPath: 'assets/icons/mirage_icon.svg',
      );
      final dstLayer = MapLayer(
        name: 'Default',
        assetPath: 'assets/maps/mirage.png',
        sortOrder: 0,
      );

      late Grenade srcGrenade;
      await srcIsar.writeTxn(() async {
        await srcIsar.gameMaps.put(srcMap);
        await srcIsar.mapLayers.put(srcLayer);
        srcMap.layers.add(srcLayer);
        await srcMap.layers.save();

        final srcTag = Tag(
          tagUuid: 'r12-tag-a-site',
          name: 'A区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: srcMap.id,
          updated: now,
        );
        await srcIsar.tags.put(srcTag);

        final srcArea = MapArea(
          name: 'A区',
          colorValue: 0xFF4CAF50,
          strokes: '[{"x":0.2,"y":0.3}]',
          mapId: srcMap.id,
          layerId: srcLayer.id,
          tagId: srcTag.id,
          createdAt: now,
          updated: now,
        );
        await srcIsar.mapAreas.put(srcArea);

        final srcFolder = FavoriteFolder(
          mapId: srcMap.id,
          name: 'A点爆弹',
          nameKey: 'a点爆弹',
          sortOrder: 0,
          created: now,
          updated: now,
        );
        await srcIsar.favoriteFolders.put(srcFolder);

        final srcGroup = ImpactGroup(
          name: 'Jungle Smoke',
          type: GrenadeType.smoke,
          impactXRatio: 0.42,
          impactYRatio: 0.58,
          layerId: srcLayer.id,
          created: now,
          updated: now,
        );
        await srcIsar.impactGroups.put(srcGroup);

        srcGrenade = Grenade(
          title: 'VIP Jungle Smoke',
          type: GrenadeType.smoke,
          team: TeamType.t,
          isFavorite: true,
          favoriteFolderId: srcFolder.id,
          xRatio: 0.18,
          yRatio: 0.82,
          uniqueId: 'r12-concurrent-g1',
          created: now,
          updated: now,
        )
          ..impactXRatio = 0.42
          ..impactYRatio = 0.58
          ..impactGroupId = srcGroup.id;
        await srcIsar.grenades.put(srcGrenade);
        srcGrenade.layer.value = srcLayer;
        await srcGrenade.layer.save();

        final step = GrenadeStep(
          title: 'JumpThrow',
          description: 'Aim top',
          stepIndex: 0,
        );
        await srcIsar.grenadeSteps.put(step);
        step.grenade.value = srcGrenade;
        await step.grenade.save();
        srcGrenade.steps.add(step);
        await srcGrenade.steps.save();

        final media =
            StepMedia(localPath: mediaFile.path, type: MediaType.image);
        await srcIsar.stepMedias.put(media);
        media.step.value = step;
        await media.step.save();
        step.medias.add(media);
        await step.medias.save();

        await srcIsar.grenadeTags.put(
          GrenadeTag(grenadeId: srcGrenade.id, tagId: srcTag.id),
        );
      });

      await dstIsar.writeTxn(() async {
        await dstIsar.gameMaps.put(dstMap);
        await dstIsar.mapLayers.put(dstLayer);
        dstMap.layers.add(dstLayer);
        await dstMap.layers.save();
      });

      final srcService = DataService(srcIsar);
      final pkgPath = await srcService.buildLanSyncPackageToTemp(
        scopeType: 0,
        singleGrenade: srcGrenade,
      );
      addTearDown(() async {
        final pkgFile = File(pkgPath);
        if (await pkgFile.exists()) await pkgFile.delete();
        final lanTempDir =
            Directory(p.join(p.dirname(pkgPath), 'lan_sync_export_temp'));
        if (await lanTempDir.exists()) {
          await lanTempDir.delete(recursive: true);
        }
      });

      final dstService = DataService(dstIsar);
      final preview = await dstService.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(preview, isNotNull);

      final selected = {'r12-concurrent-g1'};
      final results = await Future.wait([
        dstService.importFromPreview(
          preview!,
          selected,
          mode: ImportPackageMode.lanSync,
        ),
        dstService.importFromPreview(
          preview,
          selected,
          mode: ImportPackageMode.lanSync,
        ),
      ]);
      expect(results, everyElement(isNotEmpty));

      final grenades = await dstIsar.grenades.where().findAll();
      final tags = await dstIsar.tags.where().findAll();
      final areas = await dstIsar.mapAreas.where().findAll();
      final folders = await dstIsar.favoriteFolders.where().findAll();
      final groups = await dstIsar.impactGroups.where().findAll();
      final steps = await dstIsar.grenadeSteps.where().findAll();
      final medias = await dstIsar.stepMedias.where().findAll();
      final grenadeTags = await dstIsar.grenadeTags.where().findAll();

      expect(grenades.length, 1);
      expect(tags.length, 1);
      expect(areas.length, 1);
      expect(folders.length, 1);
      expect(groups.length, 1);
      expect(steps.length, 1);
      expect(medias.length, 1);
      expect(grenadeTags.length, 1);

      final imported = grenades.single;
      await imported.layer.load();
      await imported.steps.load();
      await imported.steps.first.medias.load();
      expect(imported.layer.value?.id, dstLayer.id);
      expect(imported.favoriteFolderId, folders.single.id);
      expect(imported.impactGroupId, groups.single.id);
      expect(imported.steps.single.id, steps.single.id);
      expect(imported.steps.single.medias.single.id, medias.single.id);
      expect(grenadeTags.single.grenadeId, imported.id);
      expect(grenadeTags.single.tagId, tags.single.id);
    });

    test('importFromPreview 前置异常不阻塞同 Isar 队列且支持同调用链 Zone 重入', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r12_import_queue_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r12_queue');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });

      var txnCalls = 0;
      var activeTxn = false;
      var overlapDetected = false;
      final firstEnteredTxn = Completer<void>();
      final releaseFirstTxn = Completer<void>();
      late DataService gatedService;

      final gatedIsar = _GateWriteTxnIsar(
        isar,
        onWriteTxn: () async {
          if (activeTxn) overlapDetected = true;
          activeTxn = true;
          try {
            txnCalls++;
            if (txnCalls == 1) {
              if (!firstEnteredTxn.isCompleted) firstEnteredTxn.complete();
              await releaseFirstTxn.future.timeout(const Duration(seconds: 5));
              throw StateError('simulated import writeTxn failure');
            }
            // 在同调用链 Zone 内重入 importFromPreview 应直接放行而不死锁
            final reentrantMsg = await gatedService.importFromPreview(
              PackagePreviewResult(
                grenadesByMap: const {},
                filePath: 'reentrant.cs2pkg',
                memoryImages: const {},
              ),
              const <String>{},
            );
            expect(reentrantMsg, '未选择任何道具');
          } finally {
            activeTxn = false;
          }
        },
      );
      gatedService = DataService(gatedIsar);

      final nowMs = DateTime(2026, 11, 28, 12).millisecondsSinceEpoch;
      PackagePreviewResult buildTagOnlyPreview(String tagUuid, String tagName) {
        return PackagePreviewResult(
          grenadesByMap: const {},
          filePath: '$tagUuid.cs2pkg',
          memoryImages: const {},
          schemaVersion: exportSchemaVersion,
          changedTagCount: 1,
          tags: [
            PackageTagData(
              tagUuid: tagUuid,
              mapName: 'Mirage',
              name: tagName,
              dimension: TagDimension.custom,
              colorValue: 0xFF4CAF50,
              isSystem: false,
              updatedAt: nowMs,
            ),
          ],
        );
      }

      final firstFuture = gatedService.importFromPreview(
        buildTagOnlyPreview('r12-fail-tag', '失败标签'),
        const <String>{},
      );
      await firstEnteredTxn.future;

      final secondFuture = gatedService.importFromPreview(
        buildTagOnlyPreview('r12-ok-tag', '成功标签'),
        const <String>{},
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(txnCalls, 1);

      releaseFirstTxn.complete();
      await expectLater(firstFuture, throwsA(isA<StateError>()));
      final secondMsg = await secondFuture.timeout(const Duration(seconds: 5));
      expect(secondMsg, contains('标签同步 1 条'));
      expect(overlapDetected, isFalse);

      final savedTags = await isar.tags.where().findAll();
      expect(savedTags.map((t) => t.tagUuid), ['r12-ok-tag']);
    });

    test('applyEntityTombstones 并发删除系统区域时走 SystemTagEnsurer 序列化写入不丢失 prefs 键',
        () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r12_sys_area_tomb_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r12_sys_area');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final tOld = DateTime(2026, 11, 20, 10);
      final tDel = DateTime(2026, 11, 28, 10);
      final map = GameMap(name: 'Nuke', backgroundPath: '');
      final defaultLayer =
          MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final upperLayer = MapLayer(name: 'Upper', assetPath: '', sortOrder: 1);
      const sysTagUuid = 'Sys-Tag-UUID-Nuke-A';

      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([defaultLayer, upperLayer]);
        map.layers.addAll([defaultLayer, upperLayer]);
        await map.layers.save();

        final sysTag = Tag(
          tagUuid: sysTagUuid,
          name: 'A点',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: map.id,
          isSystem: true,
          updated: tOld,
        );
        await isar.tags.put(sysTag);

        await isar.mapAreas.putAll([
          MapArea(
            name: 'A点',
            colorValue: 0xFF4CAF50,
            strokes: '[{"x":0.1,"y":0.1}]',
            mapId: map.id,
            layerId: defaultLayer.id,
            tagId: sysTag.id,
            createdAt: tOld,
            updated: tOld,
          ),
          MapArea(
            name: 'A点',
            colorValue: 0xFF4CAF50,
            strokes: '[{"x":0.2,"y":0.2}]',
            mapId: map.id,
            layerId: upperLayer.id,
            tagId: sysTag.id,
            createdAt: tOld,
            updated: tOld,
          ),
        ]);
      });

      final importer = PackageTombstoneAndMapImporter(
        isar,
        MediaCleanupDelegate(isar),
      );
      PackagePreviewResult buildAreaTombstonePreview(String layerName) {
        return PackagePreviewResult(
          grenadesByMap: const {},
          filePath: 'area_$layerName.cs2pkg',
          memoryImages: const {},
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
          isTrustedPackage: true,
          entityTombstones: [
            PackageEntityTombstoneData(
              entityType: LanSyncEntityTombstoneType.area,
              entityKey: buildAreaTombstoneKey(
                tagUuid: sysTagUuid,
                layerName: layerName,
              ),
              mapName: 'Nuke',
              deletedAt: tDel.millisecondsSinceEpoch,
              payload: {
                'tagUuid': sysTagUuid,
                'layerName': layerName,
              },
            ),
          ],
        );
      }

      await Future.wait([
        importer.applyEntityTombstones(buildAreaTombstonePreview('Default')),
        importer.applyEntityTombstones(buildAreaTombstonePreview('Upper')),
        SystemTagEnsurer(isar)
            .markDeletedBuiltinAreaKey(map.id, sysTagUuid, 'Lower'),
      ]);

      expect(await isar.mapAreas.where().findAll(), isEmpty);
      final prefs = await SharedPreferences.getInstance();
      final prefsKeys = prefs.getStringList(
        'tag_service.deleted_builtin_area_keys.v1.${map.id}',
      );
      expect(
        prefsKeys,
        unorderedEquals([
          'sys-tag-uuid-nuke-a|default',
          'sys-tag-uuid-nuke-a|lower',
          'sys-tag-uuid-nuke-a|upper',
        ]),
      );
      expect(
        await SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(map.id),
        equals({
          'sys-tag-uuid-nuke-a|default',
          'sys-tag-uuid-nuke-a|lower',
          'sys-tag-uuid-nuke-a|upper',
        }),
      );
    });
  });

  group('R24-S2 关库安全回归测试', () {
    testWidgets(
      'ShareScreen / SelectableGrenadeListItem / ImportPreviewMapSelectionView 在关库后重建与加载不抛 IsarError',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        late Grenade unloadedGrenade;
        late Grenade loadedGrenade;
        late ImportHistory history;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r24_s2_closed_');
          isar = await _openTestIsar(
            tempDir,
            'r24_s2_closed_${DateTime.now().microsecondsSinceEpoch}',
          );
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final g = Grenade(
            uniqueId: 'r24-s2-g1',
            title: '闭库回归烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.3,
            yRatio: 0.4,
          );
          history = ImportHistory(
            fileName: 'r24_s2_hist.cs2pkg',
            importedAt: DateTime(2026, 11, 29),
            newCount: 1,
            updatedCount: 0,
          );
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            await isar.grenades.put(g);
            g.layer.value = layer;
            await g.layer.save();
            await isar.importHistorys.put(history);
            history.grenades.add(g);
            await history.grenades.save();
          });

          unloadedGrenade = isar.grenades.where().findAllSync().single;
          loadedGrenade = isar.grenades.where().findAllSync().single;
          loadedGrenade.layer.loadSync();
          loadedGrenade.layer.value?.map.loadSync();
        });
        _mockTempPathProvider(tempDir);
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

        // 1) ShareScreen 与 ImportHistoryDetailScreen 先在开库下完成初始化加载，再关库并触发重建
        final tick = ValueNotifier<int>(0);
        addTearDown(tick.dispose);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: ValueListenableBuilder<int>(
              valueListenable: tick,
              builder: (_, value, __) => MaterialApp(
                home: DefaultTabController(
                  length: 2,
                  child: Column(
                    children: [
                      const Expanded(child: ShareScreen()),
                      Text('tick:$value'),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.text('数据库中共有 1 个道具').evaluate().isNotEmpty) break;
        }
        expect(find.text('数据库中共有 1 个道具'), findsOneWidget);
        expect(find.text('分布在 1 张地图中'), findsOneWidget);

        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: false);
        });
        expect(isar.isOpen, isFalse);

        tick.value = 1;
        await tester.pump();
        await tester.tap(find.text('选择地图'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('共有 1 张地图包含道具'), findsOneWidget);
        expect(find.text('总计 1 个道具'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 2) SelectableGrenadeListItem：未加载链接遇关库安全降级，已预加载链接保留文案，未入库错误不吞
        expect(unloadedGrenade.layer.isLoaded, isFalse);
        expect(loadedGrenade.layer.isLoaded, isTrue);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListView(
                children: [
                  SelectableGrenadeListItem(
                    grenade: unloadedGrenade,
                    selected: false,
                    onChanged: (_) {},
                    onPreview: () {},
                  ),
                  SelectableGrenadeListItem(
                    grenade: loadedGrenade,
                    selected: true,
                    onChanged: (_) {},
                    onPreview: () {},
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('Mirage'), findsOneWidget);
        expect(find.text('Default'), findsOneWidget);
        expect(find.text('-'), findsNWidgets(2));

        final unattachedGrenade = Grenade(
          title: '未入库道具',
          type: GrenadeType.smoke,
          xRatio: 0.1,
          yRatio: 0.1,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SelectableGrenadeListItem(
                grenade: unattachedGrenade,
                selected: false,
                onChanged: (_) {},
                onPreview: () {},
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isA<IsarError>());

        // 3) ImportPreviewMapSelectionView 在关库下构建不抛 IsarError 并安全回退
        await tester.pumpWidget(
          MaterialApp(
            home: ImportPreviewMapSelectionView(
              preview: PackagePreviewResult(
                filePath: p.join(tempDir.path, 'closed_preview.cs2pkg'),
                maps: const [],
                grenadesByMap: const {'Mirage': []},
                memoryImages: const {},
              ),
              isar: isar,
              onSelectMap: (_) {},
              bottomBar: const SizedBox.shrink(),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('Mirage'), findsOneWidget);

        // 4) ShareScreen / ExportSelectScreen / ImportHistoryDetailScreen / ImportScreen 在关库状态下初始化异步加载均不抛 IsarError
        for (final screen in <Widget>[
          const ShareScreen(),
          const ExportSelectScreen(mode: 0),
          ImportHistoryDetailScreen(historyId: history.id),
          const ImportScreen(),
        ]) {
          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(home: screen),
            ),
          );
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
        }
      },
    );

    testWidgets(
      'ImportHistoryDetailScreen 开库加载后关库重建与异步恢复后关库守卫不抛 IsarError',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar realIsar;
        late ImportHistory history;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r24_s2_hist_');
          realIsar = await _openTestIsar(
            tempDir,
            'r24_s2_hist_${DateTime.now().microsecondsSinceEpoch}',
          );
          final map = GameMap(name: 'Inferno', backgroundPath: '');
          final layer = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
          final grenade = Grenade(
            uniqueId: 'r24-s2-hist-g1',
            title: '历史详情闭库烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.4,
            yRatio: 0.5,
          );
          history = ImportHistory(
            fileName: 'r24_s2_detail.cs2pkg',
            importedAt: DateTime(2026, 11, 29),
            newCount: 1,
            updatedCount: 0,
          );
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
            await realIsar.importHistorys.put(history);
            history.grenades.add(grenade);
            await history.grenades.save();
          });
        });
        _mockTempPathProvider(tempDir);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (realIsar.isOpen) await realIsar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        final tick = ValueNotifier<int>(0);
        addTearDown(tick.dispose);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: ValueListenableBuilder<int>(
              valueListenable: tick,
              builder: (_, value, __) => MaterialApp(
                home: Column(
                  children: [
                    Expanded(
                      child: ImportHistoryDetailScreen(historyId: history.id),
                    ),
                    Text('hist-tick:$value'),
                  ],
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.text('历史详情闭库烟').evaluate().isNotEmpty) break;
        }
        expect(find.text('历史详情闭库烟'), findsOneWidget);
        expect(find.text('Inferno'), findsOneWidget);

        await tester.runAsync(() async {
          await realIsar.close(deleteFromDisk: false);
        });
        expect(realIsar.isOpen, isFalse);

        tick.value = 1;
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('Inferno'), findsOneWidget);
      },
    );
  });

  group('R25-05 关库加载态复位回归测试', () {
    testWidgets(
      'ShareScreen / ExportSelectScreen / ImportHistoryDetailScreen 预关库初始化不卡在转圈',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar closedIsar;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r25_05_pre_');
          closedIsar = await _openTestIsar(
            tempDir,
            'r25_05_pre_${DateTime.now().microsecondsSinceEpoch}',
          );
          await closedIsar.close(deleteFromDisk: false);
        });
        expect(closedIsar.isOpen, isFalse);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (closedIsar.isOpen) await closedIsar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(closedIsar)],
            child: const MaterialApp(home: ShareScreen()),
          ),
        );
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('暂无道具数据'), findsOneWidget);

        for (final mode in <int>[0, 1, 2]) {
          await tester.pumpWidget(
            ProviderScope(
              key: UniqueKey(),
              overrides: [isarProvider.overrideWithValue(closedIsar)],
              child: MaterialApp(home: ExportSelectScreen(mode: mode)),
            ),
          );
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
          expect(find.byType(CircularProgressIndicator), findsNothing);
        }

        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(closedIsar)],
            child: const MaterialApp(
              home: ImportHistoryDetailScreen(historyId: 1),
            ),
          ),
        );
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('记录不存在'), findsOneWidget);
      },
    );

    testWidgets(
      'ShareScreen / ExportSelectScreen / ImportHistoryDetailScreen 挂起刷新期间关库安全结束加载态',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar shareIsar;
        late Isar exportIsar;
        late Isar historyIsar;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r25_05_hang_');
          final ts = DateTime.now().microsecondsSinceEpoch;
          shareIsar = await _openTestIsar(tempDir, 'r25_05_share_$ts');
          exportIsar = await _openTestIsar(tempDir, 'r25_05_export_$ts');
          historyIsar = await _openTestIsar(tempDir, 'r25_05_hist_$ts');
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (shareIsar.isOpen) await shareIsar.close(deleteFromDisk: true);
            if (exportIsar.isOpen) await exportIsar.close(deleteFromDisk: true);
            if (historyIsar.isOpen) {
              await historyIsar.close(deleteFromDisk: true);
            }
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        // 1) ShareScreen 在待删刷新挂起期间关库后，应退出转圈并显示空态
        final shareEntered = Completer<void>();
        final shareRelease = Completer<void>();
        Future<void> shareFlusher() async {
          if (!shareEntered.isCompleted) shareEntered.complete();
          await shareRelease.future;
        }

        MapManagementService.registerPendingDeleteFlusher(
          shareIsar,
          shareFlusher,
        );
        addTearDown(() {
          if (!shareRelease.isCompleted) shareRelease.complete();
          MapManagementService.unregisterPendingDeleteFlusher(
            shareIsar,
            shareFlusher,
          );
        });

        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(shareIsar)],
            child: const MaterialApp(home: ShareScreen()),
          ),
        );
        await tester.pump();
        await tester.runAsync(() => shareEntered.future);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        await tester.runAsync(() => shareIsar.close(deleteFromDisk: false));
        shareRelease.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('暂无道具数据'), findsOneWidget);

        // 2) ExportSelectScreen 在待删刷新挂起期间关库后，应退出转圈
        final exportEntered = Completer<void>();
        final exportRelease = Completer<void>();
        Future<void> exportFlusher() async {
          if (!exportEntered.isCompleted) exportEntered.complete();
          await exportRelease.future;
        }

        MapManagementService.registerPendingDeleteFlusher(
          exportIsar,
          exportFlusher,
        );
        addTearDown(() {
          if (!exportRelease.isCompleted) exportRelease.complete();
          MapManagementService.unregisterPendingDeleteFlusher(
            exportIsar,
            exportFlusher,
          );
        });

        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(exportIsar)],
            child: const MaterialApp(home: ExportSelectScreen(mode: 0)),
          ),
        );
        await tester.runAsync(() => exportEntered.future);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        await tester.runAsync(() => exportIsar.close(deleteFromDisk: false));
        exportRelease.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(CircularProgressIndicator), findsNothing);

        // 3) ImportHistoryDetailScreen 在异步查库挂起期间关库后，应退出转圈并显示记录不存在
        final histEntered = Completer<void>();
        final histRelease = Completer<void>();
        addTearDown(() {
          if (!histRelease.isCompleted) histRelease.complete();
        });
        final gatedHistoryIsar = _GateImportHistoryGetIsar(
          historyIsar,
          onGetHistory: () async {
            if (!histEntered.isCompleted) histEntered.complete();
            await histRelease.future;
          },
        );

        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [isarProvider.overrideWithValue(gatedHistoryIsar)],
            child: const MaterialApp(
              home: ImportHistoryDetailScreen(historyId: 1),
            ),
          ),
        );
        await tester.runAsync(() => histEntered.future);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        await tester.runAsync(() => historyIsar.close(deleteFromDisk: false));
        histRelease.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('记录不存在'), findsOneWidget);
      },
    );
  });

  group('R31-05 / R31-06 预览导航与导入导出并发互斥回归', () {
    testWidgets(
      'R31-05: ImportPreviewScreen 预览跳转期触发导入不重复写库、导入期禁预览并安全回传结果',
      timeout: const Timeout(Duration(seconds: 25)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory rootDir;
        late Directory dbDir;
        late String pkgPath;
        late Isar isar;
        await tester.runAsync(() async {
          rootDir =
              await Directory.systemTemp.createTemp('gh_r31_05_import_nav_');
          dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
          pkgPath = p.join(rootDir.path, 'single_map.cs2pkg');
          isar = await _openTestIsar(dbDir, 'r31_05_import_nav');
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            map.layers.add(layer);
            await map.layers.save();
          });
          final stageDir = Directory(p.join(rootDir.path, 'stage'))
            ..createSync();
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          await packageFilesInIsolate(
            PackageParams(
              exportDirPath: stageDir.path,
              zipPath: pkgPath,
              jsonData: jsonEncode({
                'schemaVersion': exportSchemaVersion,
                'packageType': packageTypeExport,
                'maps': [
                  {'mapName': 'Mirage', 'backgroundPath': '', 'iconPath': ''},
                ],
                'grenades': [
                  {
                    'uniqueId': 'r31-05-g1',
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'title': 'R31测试烟',
                    'type': GrenadeType.smoke,
                    'team': TeamType.t,
                    'x': 0.25,
                    'y': 0.35,
                    'createdAt': nowMs,
                    'updatedAt': nowMs,
                    'steps': const <Map<String, dynamic>>[],
                  },
                ],
              }),
              filesToCopy: const [],
              schemaVersion: exportSchemaVersion,
              packageType: packageTypeExport,
            ),
          );
        });

        final txnEntered = Completer<void>();
        final txnGate = Completer<void>();
        var gateWriteTxn = false;
        final proxyIsar = _GateWriteTxnIsar(
          isar,
          onWriteTxn: () async {
            if (!gateWriteTxn) return;
            if (!txnEntered.isCompleted) txnEntered.complete();
            await txnGate.future;
          },
        );

        addTearDown(() async {
          if (!txnGate.isCompleted) txnGate.complete();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await rootDir.exists()) await rootDir.delete(recursive: true);
          });
        });

        String? importResult;
        var hasReturnedResult = false;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () async {
                      importResult = await Navigator.push<String>(
                        ctx,
                        MaterialPageRoute(
                          builder: (_) =>
                              ImportPreviewScreen(filePath: pkgPath),
                        ),
                      );
                      hasReturnedResult = true;
                    },
                    child: const Text('打开导入预览'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开导入预览'));
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.text('R31测试烟').evaluate().isNotEmpty) break;
        }
        expect(find.text('R31测试烟'), findsOneWidget);

        final bottomBarFinder = find.byType(ImportPreviewBottomActionBar);
        final importBtn = tester.widget<ElevatedButton>(
          find.descendant(
            of: bottomBarFinder,
            matching: find.byType(ElevatedButton),
          ),
        );
        expect(importBtn.onPressed, isNotNull);

        // 1) 同帧先触发预览再尝试点击/直接调用导入回调，均应被并发锁与路由校验拦截
        final previewBtnFinder = find.descendant(
          of: find.byType(ImportPreviewGrenadeTile).first,
          matching: find.byType(IconButton),
        );
        await tester.tap(previewBtnFinder);
        importBtn.onPressed!.call();
        await tester.pump();

        final absorbDuringNav = tester.widget<AbsorbPointer>(
          find
              .ancestor(
                of: bottomBarFinder,
                matching: find.byType(AbsorbPointer),
              )
              .first,
        );
        expect(absorbDuringNav.absorbing, isTrue);
        await tester.tap(
          find.descendant(
            of: bottomBarFinder,
            matching: find.byType(ElevatedButton),
          ),
          warnIfMissed: false,
        );
        await tester.pumpAndSettle();

        expect(find.byType(GrenadePreviewScreen), findsOneWidget);
        expect(find.byType(ImportPreviewScreen), findsNothing);
        expect(hasReturnedResult, isFalse);
        final countDuringPreview =
            await tester.runAsync(() => isar.grenades.count());
        expect(countDuringPreview, 0);

        Navigator.of(tester.element(find.byType(GrenadePreviewScreen))).pop();
        await tester.pumpAndSettle();
        expect(find.byType(GrenadePreviewScreen), findsNothing);
        expect(find.byType(ImportPreviewScreen), findsOneWidget);

        // 2) 返回预览列表后，导入挂起期间应禁用预览入口，放行后安全关闭并回传结果
        gateWriteTxn = true;
        await tester.tap(
          find.descendant(
            of: bottomBarFinder,
            matching: find.byType(ElevatedButton),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 60 && !txnEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(txnEntered.isCompleted, isTrue);

        final previewBtnDuringImport = tester.widget<IconButton>(
          find.descendant(
            of: find.byType(ImportPreviewGrenadeTile).first,
            matching: find.byType(IconButton),
          ),
        );
        expect(previewBtnDuringImport.onPressed, isNull);
        expect(find.byType(GrenadePreviewScreen), findsNothing);

        txnGate.complete();
        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (hasReturnedResult &&
              find.byType(ImportPreviewScreen).evaluate().isEmpty) {
            break;
          }
        }
        expect(find.byType(ImportPreviewScreen), findsNothing);
        expect(hasReturnedResult, isTrue);
        expect(importResult, isNotNull);
        expect(importResult, isNotEmpty);
        final imported =
            await tester.runAsync(() => isar.grenades.where().findAll());
        expect(imported!.map((e) => e.uniqueId).toList(), ['r31-05-g1']);
      },
    );

    testWidgets(
      'R31-06: ExportSelectScreen 预览跳转期触发导出不向详情页强弹保存框且导出期禁预览',
      timeout: const Timeout(Duration(seconds: 25)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r31_06_export_nav_');
          isar = await _openTestIsar(
            tempDir,
            'r31_06_export_nav_${DateTime.now().microsecondsSinceEpoch}',
          );
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final grenade = Grenade(
            uniqueId: 'r31-06-g1',
            title: 'R31导出烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.3,
            yRatio: 0.4,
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

        _mockTempPathProvider(tempDir);
        FilePicker.platform = _FakeExportDirFilePicker(null);
        addTearDown(() async {
          FilePicker.platform = FilePickerWindows();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) await tempDir.delete(recursive: true);
          });
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: const MaterialApp(
              home: ExportSelectScreen(mode: 0),
            ),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (find.text('Mirage').evaluate().isNotEmpty &&
              find.textContaining('预计导出包体').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.text('Mirage'), findsOneWidget);
        expect(find.textContaining('预计导出包体'), findsOneWidget);

        await tester.tap(find.text('Mirage'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('R31导出烟'), findsOneWidget);

        final exportBtn = tester.widget<ElevatedButton>(
          find.widgetWithText(ElevatedButton, '分享 (1 个道具)'),
        );
        expect(exportBtn.onPressed, isNotNull);

        // 1) 同帧先触发详情预览再尝试调用导出回调/点击底部导出，不应在下层打包并在详情页弹保存框
        await tester.tap(find.byIcon(Icons.visibility).first);
        exportBtn.onPressed!.call();
        await tester.pump();

        final absorbDuringNav = tester.widget<AbsorbPointer>(
          find
              .ancestor(
                of: find.widgetWithText(ElevatedButton, '分享 (1 个道具)'),
                matching: find.byType(AbsorbPointer),
              )
              .first,
        );
        expect(absorbDuringNav.absorbing, isTrue);
        await tester.tap(
          find.widgetWithText(ElevatedButton, '分享 (1 个道具)'),
          warnIfMissed: false,
        );
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }

        expect(find.byType(GrenadeDetailScreen), findsOneWidget);
        expect(find.text('导出文件'), findsNothing);
        expect(find.text('选择导出方式'), findsNothing);

        Navigator.of(tester.element(find.byType(GrenadeDetailScreen))).pop();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          final absorbAfterPop = tester.widget<AbsorbPointer>(
            find
                .ancestor(
                  of: find.byType(ExportBottomActionBar),
                  matching: find.byType(AbsorbPointer),
                )
                .first,
          );
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty &&
              !absorbAfterPop.absorbing &&
              find.textContaining('预计导出包体').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        expect(find.text('R31导出烟'), findsOneWidget);
        expect(
          tester
              .widget<ElevatedButton>(
                find.widgetWithText(ElevatedButton, '分享 (1 个道具)'),
              )
              .onPressed,
          isNotNull,
        );

        // 2) 返回导出列表后触发导出，导出期间点击预览不压入详情页
        await tester.tap(find.widgetWithText(ElevatedButton, '分享 (1 个道具)'));
        await tester.pump();
        expect(
          find.descendant(
            of: find.byType(ExportBottomActionBar),
            matching: find.byType(CircularProgressIndicator),
          ),
          findsOneWidget,
        );
        await tester.tap(
          find.byIcon(Icons.visibility).first,
          warnIfMissed: false,
        );
        await tester.pump();
        expect(find.byType(GrenadeDetailScreen), findsNothing);

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('导出文件').evaluate().isNotEmpty ||
              find.text('选择导出方式').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.byType(GrenadeDetailScreen), findsNothing);
        if (find.text('取消').evaluate().isNotEmpty) {
          await tester.tap(find.text('取消'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
        } else if (find.text('选择导出方式').evaluate().isNotEmpty) {
          Navigator.of(tester.element(find.text('选择导出方式'))).pop();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
        }
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R33-C5 地图物化回滚与导入原子提交回归测试', () {
    test('C5-01: upsertMapsForImport 物化中途异常与 writeTxn 失败均回滚新落盘媒体与缓存并保留旧媒体',
        () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir = await Directory.systemTemp.createTemp('gh_r33_c5_01_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final dataDir = Directory(p.join(rootDir.path, 'data'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r33_c5_01');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final oldBg = File(p.join(dataDir.path, 'old_custom_bg.png'))
        ..writeAsBytesSync(const [1, 2, 3, 4]);
      final preCached = File(p.join(dataDir.path, 'pre_cached_icon.png'))
        ..writeAsBytesSync(const [5, 6, 7, 8]);
      final existingMap = GameMap(
        name: 'CustomArena',
        backgroundPath: oldBg.path,
        iconPath: '',
      );
      final existingLayer =
          MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(existingMap);
        await isar.mapLayers.put(existingLayer);
        existingMap.layers.add(existingLayer);
        await existingMap.layers.save();
      });

      final bg1Bytes = const [10, 20, 30, 40];
      final icon1Bytes = const [11, 21, 31, 41];
      final layer1Bytes = const [12, 22, 32, 42];
      final bg2Bytes = const [13, 23, 33, 43];
      final bg1Hash = sha256BytesHex(bg1Bytes);
      final icon1Hash = sha256BytesHex(icon1Bytes);
      final layer1Hash = sha256BytesHex(layer1Bytes);
      final bg2Hash = sha256BytesHex(bg2Bytes);

      // 1) 物化阶段中途抛异常时回滚此前落盘文件与新增缓存，且保留预先缓存项
      final throwingArchive = Archive()
        ..addFile(ArchiveFile.bytes('new_bg1.png', bg1Bytes))
        ..addFile(ArchiveFile.bytes('new_icon1.png', icon1Bytes))
        ..addFile(_ThrowingArchiveFile('broken_layer.png', 16));
      final brokenHash = sha256BytesHex(const [99, 98, 97]);
      final brokenPreview = PackagePreviewResult(
        grenadesByMap: const {},
        filePath: 'broken_map.cs2pkg',
        memoryImages: const {},
        availablePackageFiles: const {
          'new_bg1.png',
          'new_icon1.png',
          'broken_layer.png',
        },
        packageFileHashes: {
          'new_bg1.png': bg1Hash,
          'new_icon1.png': icon1Hash,
          'broken_layer.png': brokenHash,
        },
        packageFileSizes: {
          'new_bg1.png': bg1Bytes.length,
          'new_icon1.png': icon1Bytes.length,
          'broken_layer.png': 16,
        },
        maps: const [
          PackageMapData(
            mapName: 'NewMapOne',
            backgroundPath: 'new_bg1.png',
            iconPath: 'new_icon1.png',
            layers: [
              PackageMapLayerData(
                name: 'Default',
                assetPath: 'broken_layer.png',
                sortOrder: 0,
              ),
            ],
          ),
        ],
      );

      final preCacheKey = 'pre_cached_icon.png|prehash';
      final mediaCache = <String, String>{preCacheKey: preCached.path};
      final importer = PackageTombstoneAndMapImporter(
        isar,
        MediaCleanupDelegate(isar),
      );
      await expectLater(
        importer.upsertMapsForImport(
          brokenPreview,
          packageArchive: throwingArchive,
          dataPath: dataDir.path,
          importedMediaPathCache: mediaCache,
        ),
        throwsA(isA<StateError>()),
      );
      expect(mediaCache.keys.toList(), [preCacheKey]);
      expect(mediaCache[preCacheKey], preCached.path);
      final filesAfterMidFail = dataDir
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .toSet();
      expect(filesAfterMidFail, {'old_custom_bg.png', 'pre_cached_icon.png'});
      expect(
        await isar.gameMaps.filter().nameEqualTo('NewMapOne').findFirst(),
        isNull,
      );

      // 2) writeTxn 内部失败时回滚全部地图新媒体与缓存，不删旧背景且 DB 无半写
      final validArchive = Archive()
        ..addFile(ArchiveFile.bytes('new_bg1.png', bg1Bytes))
        ..addFile(ArchiveFile.bytes('new_icon1.png', icon1Bytes))
        ..addFile(ArchiveFile.bytes('new_layer1.png', layer1Bytes))
        ..addFile(ArchiveFile.bytes('new_bg2.png', bg2Bytes));
      final validPreview = PackagePreviewResult(
        grenadesByMap: const {},
        filePath: 'valid_maps.cs2pkg',
        memoryImages: const {},
        availablePackageFiles: const {
          'new_bg1.png',
          'new_icon1.png',
          'new_layer1.png',
          'new_bg2.png',
        },
        packageFileHashes: {
          'new_bg1.png': bg1Hash,
          'new_icon1.png': icon1Hash,
          'new_layer1.png': layer1Hash,
          'new_bg2.png': bg2Hash,
        },
        packageFileSizes: {
          'new_bg1.png': bg1Bytes.length,
          'new_icon1.png': icon1Bytes.length,
          'new_layer1.png': layer1Bytes.length,
          'new_bg2.png': bg2Bytes.length,
        },
        maps: const [
          PackageMapData(
            mapName: 'NewMapOne',
            backgroundPath: 'new_bg1.png',
            iconPath: 'new_icon1.png',
            layers: [
              PackageMapLayerData(
                name: 'Default',
                assetPath: 'new_layer1.png',
                sortOrder: 0,
              ),
            ],
          ),
          PackageMapData(
            mapName: 'CustomArena',
            backgroundPath: 'new_bg2.png',
            iconPath: '',
            layers: [
              PackageMapLayerData(name: 'Default', assetPath: '', sortOrder: 0),
            ],
          ),
        ],
      );

      final failIsar = _FailInsideWriteTxnIsar(isar, failOnCall: 1);
      final failingImporter = PackageTombstoneAndMapImporter(
        failIsar,
        MediaCleanupDelegate(failIsar),
      );
      await expectLater(
        failingImporter.upsertMapsForImport(
          validPreview,
          packageArchive: validArchive,
          dataPath: dataDir.path,
          importedMediaPathCache: mediaCache,
        ),
        throwsA(isA<StateError>()),
      );

      expect(mediaCache.keys.toList(), [preCacheKey]);
      final filesAfterTxnFail = dataDir
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .toSet();
      expect(filesAfterTxnFail, {'old_custom_bg.png', 'pre_cached_icon.png'});
      expect(oldBg.existsSync(), isTrue);
      expect(
        await isar.gameMaps.filter().nameEqualTo('NewMapOne').findFirst(),
        isNull,
      );
      final reloadedExisting = await isar.gameMaps.get(existingMap.id);
      expect(reloadedExisting?.backgroundPath, oldBg.path);
    });

    test('C5-02: importFromPreview 写库失败时原子回滚道具/墓碑/分组/ImportHistory 且不丢旧媒体与写脏墓碑',
        () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir = await Directory.systemTemp.createTemp('gh_r33_c5_02_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r33_c5_02');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 29, 10);

      // 预置旧媒体文件在 dbDir（即 DataService 使用的 isar.directory）
      final oldMediaA = File(p.join(dbDir.path, 'old_media_a.jpg'))
        ..writeAsBytesSync(const [1, 3, 5, 7]);
      final oldMediaVictim = File(p.join(dbDir.path, 'old_media_victim.jpg'))
        ..writeAsBytesSync(const [2, 4, 6, 8]);
      final newMediaASource = File(p.join(stageDir.path, 'src_new_a.jpg'))
        ..writeAsBytesSync(const [11, 13, 15, 17]);
      final newMediaBSource = File(p.join(stageDir.path, 'src_new_b.jpg'))
        ..writeAsBytesSync(const [21, 23, 25, 27]);

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      late Tag sysTag;
      late Tag keepTag;
      late ImpactGroup oldGroup;
      late Grenade existingGrenade;
      late Grenade victimGrenade;

      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();

        sysTag = Tag(
          tagUuid: 'c5-sys-tag-uuid',
          name: '待删系统标',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          isSystem: true,
          mapId: map.id,
          updated: tOld,
        );
        keepTag = Tag(
          tagUuid: 'c5-keep-tag-uuid',
          name: '保留标签',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.custom,
          isSystem: false,
          mapId: map.id,
          updated: tOld,
        );
        await isar.tags.putAll([sysTag, keepTag]);

        oldGroup = ImpactGroup(
          name: '旧爆点组',
          type: GrenadeType.smoke,
          impactXRatio: 0.4,
          impactYRatio: 0.4,
          layerId: layer.id,
          created: tOld,
          updated: tOld,
        );
        await isar.impactGroups.put(oldGroup);

        existingGrenade = Grenade(
          uniqueId: 'c5-existing-g',
          title: '旧标题烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
          created: tOld,
          updated: tOld,
        )
          ..impactXRatio = 0.4
          ..impactYRatio = 0.4
          ..impactGroupId = oldGroup.id;
        await isar.grenades.put(existingGrenade);
        existingGrenade.layer.value = layer;
        await existingGrenade.layer.save();
        final stepA =
            GrenadeStep(title: 'Old', description: 'Old', stepIndex: 0);
        await isar.grenadeSteps.put(stepA);
        stepA.grenade.value = existingGrenade;
        await stepA.grenade.save();
        existingGrenade.steps.add(stepA);
        await existingGrenade.steps.save();
        final mediaA =
            StepMedia(localPath: oldMediaA.path, type: MediaType.image);
        await isar.stepMedias.put(mediaA);
        mediaA.step.value = stepA;
        await mediaA.step.save();
        stepA.medias.add(mediaA);
        await stepA.medias.save();

        victimGrenade = Grenade(
          uniqueId: 'c5-victim-g',
          title: '待墓碑删除烟',
          type: GrenadeType.smoke,
          team: TeamType.ct,
          xRatio: 0.6,
          yRatio: 0.6,
          created: tOld,
          updated: tOld,
        );
        await isar.grenades.put(victimGrenade);
        victimGrenade.layer.value = layer;
        await victimGrenade.layer.save();
        final stepV =
            GrenadeStep(title: 'Vic', description: 'Vic', stepIndex: 0);
        await isar.grenadeSteps.put(stepV);
        stepV.grenade.value = victimGrenade;
        await stepV.grenade.save();
        victimGrenade.steps.add(stepV);
        await victimGrenade.steps.save();
        final mediaV =
            StepMedia(localPath: oldMediaVictim.path, type: MediaType.image);
        await isar.stepMedias.put(mediaV);
        mediaV.step.value = stepV;
        await mediaV.step.save();
        stepV.medias.add(mediaV);
        await stepV.medias.save();
      });

      final pkgPath = p.join(rootDir.path, 'c5_atomic.cs2pkg');
      final pkgPayload = jsonEncode({
        'schemaVersion': lanSyncSchemaVersion,
        'packageType': packageTypeLanSync,
        'grenades': [
          {
            'uniqueId': 'c5-existing-g',
            'mapName': 'Mirage',
            'layerName': 'Default',
            'title': '新标题烟',
            'type': GrenadeType.smoke,
            'team': TeamType.t,
            'x': 0.2,
            'y': 0.2,
            'impactX': null,
            'impactY': null,
            'impactGroupRef': null,
            'createdAt': tOld.millisecondsSinceEpoch,
            'updatedAt': tNew.millisecondsSinceEpoch,
            'steps': [
              {
                'title': 'NewA',
                'description': 'StepA',
                'index': 0,
                'medias': [
                  {
                    'path': 'media/new_a.jpg',
                    'type': MediaType.image,
                    'sortOrder': 0,
                  },
                ],
              },
            ],
          },
          {
            'uniqueId': 'c5-new-g',
            'mapName': 'Mirage',
            'layerName': 'Default',
            'title': '全新道具闪',
            'type': GrenadeType.flash,
            'team': TeamType.ct,
            'x': 0.3,
            'y': 0.3,
            'tagUuids': ['c5-keep-tag-uuid'],
            'createdAt': tNew.millisecondsSinceEpoch,
            'updatedAt': tNew.millisecondsSinceEpoch,
            'steps': [
              {
                'title': 'NewB',
                'description': 'StepB',
                'index': 0,
                'medias': [
                  {
                    'path': 'media/new_b.jpg',
                    'type': MediaType.image,
                    'sortOrder': 0,
                  },
                ],
              },
            ],
          },
        ],
        'grenadeTombstones': [
          {
            'uniqueId': 'c5-victim-g',
            'mapName': 'Mirage',
            'deletedAt': tNew.millisecondsSinceEpoch,
          },
        ],
        'entityTombstones': [
          {
            'entityType': LanSyncEntityTombstoneType.tag,
            'entityKey': 'c5-sys-tag-uuid',
            'mapName': 'Mirage',
            'deletedAt': tNew.millisecondsSinceEpoch,
            'payload': {'tagUuid': 'c5-sys-tag-uuid'},
          },
        ],
      });
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'pack_stage'),
          zipPath: pkgPath,
          jsonData: pkgPayload,
          filesToCopy: [newMediaASource.path, newMediaBSource.path],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
          archiveNameBySourcePath: {
            newMediaASource.path: 'new_a.jpg',
            newMediaBSource.path: 'new_b.jpg',
          },
        ),
      );

      final preview = await DataService(isar).previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(preview, isNotNull);

      // 实体墓碑、道具墓碑、道具、分组清理与 ImportHistory 在单次原子 writeTxn 提交
      final failOnGrenadeTxnIsar = _FailInsideWriteTxnIsar(isar, failOnCall: 1);
      final failingService = DataService(failOnGrenadeTxnIsar);
      await expectLater(
        failingService.importFromPreview(
          preview!,
          const {'c5-existing-g', 'c5-new-g'},
          mode: ImportPackageMode.lanSync,
        ),
        throwsA(isA<StateError>()),
      );

      // 1) 失败后 DB 原子回滚：无半写道具、无误删旧道具与爆点分组、无孤立 ImportHistory
      final reloadedExisting = await isar.grenades.get(existingGrenade.id);
      expect(reloadedExisting, isNotNull);
      expect(reloadedExisting!.title, '旧标题烟');
      expect(reloadedExisting.impactGroupId, oldGroup.id);
      await reloadedExisting.steps.load();
      expect(reloadedExisting.steps, hasLength(1));
      await reloadedExisting.steps.first.medias.load();
      expect(
        reloadedExisting.steps.first.medias.single.localPath,
        oldMediaA.path,
      );

      expect(await isar.grenades.get(victimGrenade.id), isNotNull);
      expect(await isar.grenades.where().count(), 2);
      expect(await isar.impactGroups.get(oldGroup.id), isNotNull);
      expect(await isar.importHistorys.where().count(), 0);

      // 2) 旧媒体未丢失，磁盘无本批新物化的孤儿文件，外部墓碑存储无脏写入
      expect(oldMediaA.existsSync(), isTrue);
      expect(oldMediaVictim.existsSync(), isTrue);
      final mediaFilesAfterFail = dbDir
          .listSync()
          .whereType<File>()
          .where((f) => trackedMediaExtensions
              .contains(p.extension(f.path).toLowerCase()))
          .map((f) => p.basename(f.path))
          .toSet();
      expect(
        mediaFilesAfterFail,
        {'old_media_a.jpg', 'old_media_victim.jpg'},
      );
      final store = LanSyncLocalStore();
      expect(await store.loadGrenadeTombstones(), isEmpty);
      expect(await store.loadEntityTombstones(), isEmpty);
      expect(
        await SystemTagEnsurer(isar).loadDeletedSystemTagUuids(map.id),
        isEmpty,
      );

      // 3) 恢复正常 DB 重试导入：原子成功提交，旧媒体被安全物理删除且历史与外部墓碑一致落盘
      final okSummary = await DataService(isar).importFromPreview(
        preview,
        const {'c5-existing-g', 'c5-new-g'},
        mode: ImportPackageMode.lanSync,
      );
      expect(okSummary, contains('成功导入'));
      expect(oldMediaA.existsSync(), isFalse);
      expect(oldMediaVictim.existsSync(), isFalse);
      expect(await isar.grenades.get(victimGrenade.id), isNull);
      expect(await isar.impactGroups.get(oldGroup.id), isNull);

      final updatedG = await isar.grenades
          .filter()
          .uniqueIdEqualTo('c5-existing-g')
          .findFirst();
      final createdG =
          await isar.grenades.filter().uniqueIdEqualTo('c5-new-g').findFirst();
      expect(updatedG?.title, '新标题烟');
      expect(createdG?.title, '全新道具闪');
      final createdTags = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(createdG!.id)
          .findAll();
      expect(createdTags.map((t) => t.tagId).toList(), [keepTag.id]);

      final histories = await isar.importHistorys.where().findAll();
      expect(histories, hasLength(1));
      await histories.single.grenades.load();
      expect(
        histories.single.grenades.map((g) => g.uniqueId).toSet(),
        {'c5-existing-g', 'c5-new-g'},
      );

      expect(
        (await store.loadGrenadeTombstones()).keys,
        contains('c5-victim-g'),
      );
      final savedEntityTombs = await store.loadEntityTombstones();
      expect(
        savedEntityTombs.values.map((e) => e.entityType).toSet(),
        containsAll([
          LanSyncEntityTombstoneType.tag,
          LanSyncEntityTombstoneType.impactGroup,
        ]),
      );
      expect(
        await SystemTagEnsurer(isar).loadDeletedSystemTagUuids(map.id),
        contains('c5-sys-tag-uuid'),
      );
    });
  });

  group('R34-01 前置实体墓碑与副作用一致性回归测试', () {
    test('R34-01-A: 前置实体墓碑提交后若后续道具媒体损坏中止，防复活黑名单与墓碑不丢失且已提交标签清理过期墓碑', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir = await Directory.systemTemp.createTemp('gh_r34_01_a_');
      final dbDir = Directory(p.join(rootDir.path, 'db'));
      await dbDir.create();
      final stageDir = Directory(p.join(rootDir.path, 'stage'));
      await stageDir.create();
      final isar = await _openTestIsar(dbDir, 'r34_01_a');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 29, 10);
      final tNewer = DateTime(2026, 11, 30, 10);

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      late Tag sysTagToDelete;
      late Tag sysTagForArea;
      late MapArea builtinAreaToDelete;
      late FavoriteFolder folderToDelete;
      late ImpactGroup groupToDelete;
      late Grenade linkedGrenade;

      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();

        sysTagToDelete = Tag(
          tagUuid: 'r34-sys-del-uuid',
          name: '待删系统标签',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          isSystem: true,
          mapId: map.id,
          updated: tOld,
        );
        sysTagForArea = Tag(
          tagUuid: 'r34-sys-area-uuid',
          name: '内置区域标签',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
          updated: tOld,
        );
        await isar.tags.putAll([sysTagToDelete, sysTagForArea]);

        builtinAreaToDelete = MapArea(
          name: sysTagForArea.name,
          colorValue: sysTagForArea.colorValue,
          strokes: '[[[0.1,0.1],[0.2,0.2]]]',
          mapId: map.id,
          tagId: sysTagForArea.id,
          layerId: layer.id,
          createdAt: tOld,
          updated: tOld,
        );
        await isar.mapAreas.put(builtinAreaToDelete);

        folderToDelete = FavoriteFolder(
          mapId: map.id,
          name: '待删收藏夹',
          nameKey: normalizeFolderNameKey('待删收藏夹'),
          sortOrder: 1,
          created: tOld,
          updated: tOld,
        );
        await isar.favoriteFolders.put(folderToDelete);

        groupToDelete = ImpactGroup(
          name: '待删爆点组',
          type: GrenadeType.smoke,
          impactXRatio: 0.45,
          impactYRatio: 0.45,
          layerId: layer.id,
          created: tOld,
          updated: tOld,
        );
        await isar.impactGroups.put(groupToDelete);

        linkedGrenade = Grenade(
          uniqueId: 'r34-linked-g',
          title: '已有道具',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
          isFavorite: true,
          favoriteFolderId: folderToDelete.id,
          created: tOld,
          updated: tOld,
        )
          ..impactXRatio = 0.45
          ..impactYRatio = 0.45
          ..impactGroupId = groupToDelete.id;
        await isar.grenades.put(linkedGrenade);
        linkedGrenade.layer.value = layer;
        await linkedGrenade.layer.save();
        await isar.grenadeTags.put(
          GrenadeTag(grenadeId: linkedGrenade.id, tagId: sysTagToDelete.id),
        );
      });

      // 预置一条待同步新标签的旧墓碑，验证补偿清理能精确清理已提交标签而不误删前置删除墓碑
      final store = LanSyncLocalStore();
      await store.upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'r34-new-tag-uuid',
          mapName: 'Mirage',
          deletedAt: tOld.millisecondsSinceEpoch,
          payload: const {'tagUuid': 'r34-new-tag-uuid'},
        ),
      ]);

      final mediaSource = File(p.join(stageDir.path, 'broken_grenade.jpg'));
      await mediaSource.writeAsBytes(
        List<int>.generate(4096, (i) => i % 29),
      );
      final pkgPath = p.join(rootDir.path, 'r34_corrupt_media.cs2pkg');
      final pkgJsonMap = <String, dynamic>{
        'schemaVersion': lanSyncSchemaVersion,
        'packageType': packageTypeLanSync,
        'tags': [
          {
            'mapName': 'Mirage',
            'tagUuid': 'r34-new-tag-uuid',
            'name': '同包新标签',
            'colorValue': 0xFFFF9800,
            'dimension': TagDimension.custom,
            'sortOrder': 1,
            'isSystem': false,
            'updatedAt': tNewer.millisecondsSinceEpoch,
          },
        ],
        'grenades': [
          {
            'uniqueId': 'r34-broken-g',
            'mapName': 'Mirage',
            'layerName': 'Default',
            'title': '损坏媒体道具',
            'type': GrenadeType.smoke,
            'team': TeamType.t,
            'x': 0.5,
            'y': 0.5,
            'tagUuids': ['r34-new-tag-uuid'],
            'createdAt': tNew.millisecondsSinceEpoch,
            'updatedAt': tNew.millisecondsSinceEpoch,
            'steps': [
              {
                'title': 'Step1',
                'description': 'Desc1',
                'index': 0,
                'medias': [
                  {
                    'path': 'media/broken_grenade.jpg',
                    'type': MediaType.image,
                    'sortOrder': 0,
                  },
                ],
              },
            ],
          },
        ],
        'entityTombstones': [
          {
            'entityType': LanSyncEntityTombstoneType.tag,
            'entityKey': 'r34-sys-del-uuid',
            'mapName': 'Mirage',
            'deletedAt': tNew.millisecondsSinceEpoch,
            'payload': {'tagUuid': 'r34-sys-del-uuid'},
          },
          {
            'entityType': LanSyncEntityTombstoneType.area,
            'entityKey': buildAreaTombstoneKey(
              tagUuid: 'r34-sys-area-uuid',
              layerName: 'Default',
            ),
            'mapName': 'Mirage',
            'deletedAt': tNew.millisecondsSinceEpoch,
            'payload': {
              'tagUuid': 'r34-sys-area-uuid',
              'layerName': 'Default',
            },
          },
          {
            'entityType': LanSyncEntityTombstoneType.favoriteFolder,
            'entityKey': buildFavoriteFolderTombstoneKey(
              mapName: 'Mirage',
              nameKey: normalizeFolderNameKey('待删收藏夹'),
            ),
            'mapName': 'Mirage',
            'deletedAt': tNew.millisecondsSinceEpoch,
            'payload': {
              'nameKey': normalizeFolderNameKey('待删收藏夹'),
            },
          },
          {
            'entityType': LanSyncEntityTombstoneType.impactGroup,
            'entityKey': buildImpactGroupTombstoneKey(
              mapName: 'Mirage',
              layerName: 'Default',
              type: GrenadeType.smoke,
              name: '待删爆点组',
              impactXRatio: 0.45,
              impactYRatio: 0.45,
            ),
            'mapName': 'Mirage',
            'deletedAt': tNew.millisecondsSinceEpoch,
            'payload': {
              'layerName': 'Default',
              'name': '待删爆点组',
              'type': GrenadeType.smoke,
              'impactXRatio': 0.45,
              'impactYRatio': 0.45,
            },
          },
        ],
      };

      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'pack_stage'),
          zipPath: pkgPath,
          jsonData: jsonEncode(pkgJsonMap),
          filesToCopy: [mediaSource.path],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
          archiveNameBySourcePath: {mediaSource.path: 'broken_grenade.jpg'},
        ),
      );

      final preview = await DataService(isar).previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(preview, isNotNull);
      expect(preview!.canApplyTombstones, isTrue);

      // 预览通过后构造无密码归档并破坏媒体条目的 deflate 数据块，使解压道具媒体必抛 ArchiveException
      final mediaBytes = await mediaSource.readAsBytes();
      final rawArchive = Archive()
        ..addFile(ArchiveFile.bytes(
            packageDataFileName, utf8.encode(jsonEncode(pkgJsonMap))))
        ..addFile(ArchiveFile.bytes('broken_grenade.jpg', mediaBytes));
      final encodedZip = ZipEncoder().encode(rawArchive);
      final namePattern = utf8.encode('broken_grenade.jpg');
      var localNameOffset = -1;
      for (var i = 0; i <= encodedZip.length - namePattern.length; i++) {
        var matched = true;
        for (var j = 0; j < namePattern.length; j++) {
          if (encodedZip[i + j] != namePattern[j]) {
            matched = false;
            break;
          }
        }
        if (matched) {
          localNameOffset = i;
          break;
        }
      }
      expect(localNameOffset, greaterThanOrEqualTo(30));
      final filenameLen = encodedZip[localNameOffset - 4] |
          (encodedZip[localNameOffset - 3] << 8);
      final extraLen = encodedZip[localNameOffset - 2] |
          (encodedZip[localNameOffset - 1] << 8);
      final payloadStart = localNameOffset + filenameLen + extraLen;
      for (var k = 0; k < 4; k++) {
        encodedZip[payloadStart + k] = 0xFF;
      }
      await File(pkgPath).writeAsBytes(encodedZip, flush: true);

      await expectLater(
        DataService(isar).importFromPreview(
          preview,
          const {'r34-broken-g'},
          mode: ImportPackageMode.lanSync,
        ),
        throwsA(isA<FormatException>()),
      );

      // 1) DB 中前置墓碑对应实体已真实删除，道具未落库，同包新标签已提交
      expect(
        await isar.tags.filter().tagUuidEqualTo('r34-sys-del-uuid').findFirst(),
        isNull,
      );
      expect(await isar.mapAreas.get(builtinAreaToDelete.id), isNull);
      expect(await isar.favoriteFolders.get(folderToDelete.id), isNull);
      expect(await isar.impactGroups.get(groupToDelete.id), isNull);
      expect(
        await isar.grenades
            .filter()
            .uniqueIdEqualTo('r34-broken-g')
            .findFirst(),
        isNull,
      );
      expect(
        await isar.tags.filter().tagUuidEqualTo('r34-new-tag-uuid').findFirst(),
        isNotNull,
      );

      // 2) 防复活黑名单与实体墓碑均同步落盘不丢失，且已提交新标签的旧墓碑已被补偿清理
      final ensurer = SystemTagEnsurer(isar);
      expect(
        await ensurer.loadDeletedSystemTagUuids(map.id),
        contains('r34-sys-del-uuid'),
      );
      expect(
        await ensurer.loadDeletedBuiltinAreaKeys(map.id),
        contains(SystemTagEnsurer.buildDeletedBuiltinAreaKey(
          'r34-sys-area-uuid',
          'Default',
        )),
      );

      final savedTombstones = await store.loadEntityTombstones();
      expect(
        savedTombstones.values.map((e) => e.entityKey).toSet(),
        containsAll([
          'r34-sys-del-uuid',
          buildAreaTombstoneKey(
            tagUuid: 'r34-sys-area-uuid',
            layerName: 'Default',
          ),
          buildFavoriteFolderTombstoneKey(
            mapName: 'Mirage',
            nameKey: normalizeFolderNameKey('待删收藏夹'),
          ),
          buildImpactGroupTombstoneKey(
            mapName: 'Mirage',
            layerName: 'Default',
            type: GrenadeType.smoke,
            name: '待删爆点组',
            impactXRatio: 0.45,
            impactYRatio: 0.45,
          ),
        ]),
      );
      expect(
        savedTombstones.values.any((e) => e.entityKey == 'r34-new-tag-uuid'),
        isFalse,
      );

      // 3) 磁盘无新物化的孤儿媒体残留
      final mediaFiles = <String>{};
      await for (final entity in dbDir.list()) {
        if (entity is File &&
            trackedMediaExtensions
                .contains(p.extension(entity.path).toLowerCase())) {
          mediaFiles.add(p.basename(entity.path));
        }
      }
      expect(mediaFiles, isEmpty);
    });

    test('R34-01-B: 前置墓碑事务自身失败时 100% 干净回滚，前置提交后后续 writeTxn 失败时黑名单与墓碑同步不分裂',
        () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir = await Directory.systemTemp.createTemp('gh_r34_01_b_');
      final dbDir = Directory(p.join(rootDir.path, 'db'));
      await dbDir.create();
      final stageDir = Directory(p.join(rootDir.path, 'stage'));
      await stageDir.create();
      final isar = await _openTestIsar(dbDir, 'r34_01_b');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 29, 10);

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      late Tag sysTag;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        sysTag = Tag(
          tagUuid: 'r34b-sys-tag-uuid',
          name: '系统待删标签',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          isSystem: true,
          mapId: map.id,
          updated: tOld,
        );
        await isar.tags.put(sysTag);
      });

      final mapBgSource = File(p.join(stageDir.path, 'custom_bg.png'));
      await mapBgSource.writeAsBytes(const [1, 2, 3, 4, 5]);
      final pkgPath = p.join(rootDir.path, 'r34_b.cs2pkg');
      final pkgPayload = jsonEncode({
        'schemaVersion': lanSyncSchemaVersion,
        'packageType': packageTypeLanSync,
        'maps': [
          {
            'mapName': 'CustomArenaB',
            'backgroundPath': 'custom_bg.png',
            'iconPath': '',
            'layers': [
              {'name': 'Default', 'assetPath': '', 'sortOrder': 0},
            ],
          },
        ],
        'tags': [
          {
            'mapName': 'Mirage',
            'tagUuid': 'r34b-new-tag-uuid',
            'name': '新标签B',
            'colorValue': 0xFF03A9F4,
            'dimension': TagDimension.custom,
            'sortOrder': 1,
            'isSystem': false,
            'updatedAt': tNew.millisecondsSinceEpoch,
          },
        ],
        'entityTombstones': [
          {
            'entityType': LanSyncEntityTombstoneType.tag,
            'entityKey': 'r34b-sys-tag-uuid',
            'mapName': 'Mirage',
            'deletedAt': tNew.millisecondsSinceEpoch,
            'payload': {'tagUuid': 'r34b-sys-tag-uuid'},
          },
        ],
      });
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'pack_stage'),
          zipPath: pkgPath,
          jsonData: pkgPayload,
          filesToCopy: [mapBgSource.path],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
          archiveNameBySourcePath: {mapBgSource.path: 'custom_bg.png'},
        ),
      );

      final preview = await DataService(isar).previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(preview, isNotNull);

      // 1) 第 1 次 writeTxn（前置 applyEntityTombstones）自身失败：尚未写入任何变更，100% 干净回滚
      final failCall1Isar = _FailInsideWriteTxnIsar(isar, failOnCall: 1);
      await expectLater(
        DataService(failCall1Isar).importFromPreview(
          preview!,
          const {},
          mode: ImportPackageMode.lanSync,
        ),
        throwsA(isA<StateError>()),
      );
      expect(await isar.tags.get(sysTag.id), isNotNull);
      expect(
        await SystemTagEnsurer(isar).loadDeletedSystemTagUuids(map.id),
        isEmpty,
      );
      expect(await LanSyncLocalStore().loadEntityTombstones(), isEmpty);
      final filesAfterCall1Fail = <String>[];
      await for (final entity in dbDir.list()) {
        if (entity is File &&
            trackedMediaExtensions
                .contains(p.extension(entity.path).toLowerCase())) {
          filesAfterCall1Fail.add(p.basename(entity.path));
        }
      }
      expect(filesAfterCall1Fail, isEmpty);

      // 2) 第 1 次 writeTxn 成功、第 2 次 writeTxn（commitPreparedMaps）失败：已删实体黑名单与墓碑必须同步落盘
      final failCall2Isar = _FailInsideWriteTxnIsar(isar, failOnCall: 2);
      await expectLater(
        DataService(failCall2Isar).importFromPreview(
          preview,
          const {},
          mode: ImportPackageMode.lanSync,
        ),
        throwsA(isA<StateError>()),
      );
      expect(await isar.tags.get(sysTag.id), isNull);
      expect(
        await SystemTagEnsurer(isar).loadDeletedSystemTagUuids(map.id),
        contains('r34b-sys-tag-uuid'),
      );
      final savedTombsAfterCall2 =
          await LanSyncLocalStore().loadEntityTombstones();
      expect(
        savedTombsAfterCall2.values.map((e) => e.entityKey),
        contains('r34b-sys-tag-uuid'),
      );
      expect(
        await isar.gameMaps.filter().nameEqualTo('CustomArenaB').findFirst(),
        isNull,
      );
      final filesAfterCall2Fail = <String>[];
      await for (final entity in dbDir.list()) {
        if (entity is File &&
            trackedMediaExtensions
                .contains(p.extension(entity.path).toLowerCase())) {
          filesAfterCall2Fail.add(p.basename(entity.path));
        }
      }
      expect(filesAfterCall2Fail, isEmpty);
    });

    test('R36-S1-01/S2-02/S4-01: 缺失时间戳不覆盖本地新数据、媒体类型按扩展名推导且导入坐标安全钳制', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir = await Directory.systemTemp.createTemp('gh_r36_pkg_fix_');
      final dbDir = Directory(p.join(rootDir.path, 'db'));
      await dbDir.create(recursive: true);
      final isar = await _openTestIsar(dbDir, 'r36_pkg_fix');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final tLocal = DateTime(2026, 2, 1, 12, 0, 0);
      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final localTag = Tag(
        tagUuid: 'r36-tag-1',
        name: '本地最新标签',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.area,
        mapId: 0,
        updated: tLocal,
      );
      final localFolder = FavoriteFolder(
        mapId: 0,
        name: '本地最新收藏夹',
        nameKey: 'r36-folder-1',
        sortOrder: 5,
        created: tLocal,
        updated: tLocal,
      );
      final localGroup = ImpactGroup(
        name: '本地最新爆点组',
        type: GrenadeType.smoke,
        impactXRatio: 0.45,
        impactYRatio: 0.55,
        layerId: 0,
        created: tLocal,
        updated: tLocal,
      );
      final localGrenadeKeep = Grenade(
        title: '本地保留道具',
        type: GrenadeType.smoke,
        xRatio: 0.35,
        yRatio: 0.65,
        uniqueId: 'r36-keep-g1',
        created: tLocal,
        updated: tLocal,
      );
      final localGrenadeUpdate = Grenade(
        title: '本地待更新坐标道具',
        type: GrenadeType.smoke,
        xRatio: 0.42,
        yRatio: 0.58,
        uniqueId: 'r36-update-g2',
        created: tLocal,
        updated: tLocal,
      )
        ..impactXRatio = 0.5
        ..impactYRatio = 0.5;
      late MapArea localArea;
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        localTag.mapId = map.id;
        localFolder.mapId = map.id;
        localGroup.layerId = layer.id;
        await isar.tags.put(localTag);
        await isar.favoriteFolders.put(localFolder);
        await isar.impactGroups.put(localGroup);
        localArea = MapArea(
          name: '本地最新区域',
          colorValue: 0xFF4CAF50,
          strokes: '[{"points":[{"x":0.2,"y":0.2}]}]',
          mapId: map.id,
          layerId: layer.id,
          tagId: localTag.id,
          createdAt: tLocal,
          updated: tLocal,
        );
        await isar.mapAreas.put(localArea);
        await isar.grenades.putAll([localGrenadeKeep, localGrenadeUpdate]);
        localGrenadeKeep.layer.value = layer;
        localGrenadeUpdate.layer.value = layer;
        await localGrenadeKeep.layer.save();
        await localGrenadeUpdate.layer.save();
      });

      final sourceDir = Directory(p.join(rootDir.path, 'media_src'));
      await sourceDir.create(recursive: true);
      final imgFile = File(p.join(sourceDir.path, 'step_img.png'));
      final vidFile = File(p.join(sourceDir.path, 'step_vid.mp4'));
      await imgFile.writeAsBytes(const [137, 80, 78, 71, 13, 10, 26, 10]);
      await vidFile.writeAsBytes(const [0, 0, 0, 24, 102, 116, 121, 112]);

      final pkgPath = p.join(rootDir.path, 'r36_fix_pkg.cs2pkg');
      final tNewer = tLocal.add(const Duration(minutes: 10));
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'r36-tag-1',
                'mapName': 'Mirage',
                'name': '旧包无时间戳标签',
                'dimension': TagDimension.area,
                'colorValue': 0xFFE91E63,
                'isSystem': false,
              },
            ],
            'areas': [
              {
                'tagUuid': 'r36-tag-1',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '旧包无时间戳区域',
                'colorValue': 0xFFE91E63,
                'strokes': '[{"points":[{"x":0.9,"y":0.9}]}]',
              },
            ],
            'favoriteFolders': [
              {
                'mapName': 'Mirage',
                'name': '旧包无时间戳收藏夹',
                'nameKey': 'r36-folder-1',
                'sortOrder': 99,
              },
            ],
            'impactGroups': [
              {
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '旧包无时间戳爆点组',
                'type': GrenadeType.smoke,
                'impactXRatio': 0.45,
                'impactYRatio': 0.55,
              },
            ],
            'grenadeTombstones': [
              {
                'uniqueId': 'r36-keep-g1',
                'mapName': 'Mirage',
              },
            ],
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.tag,
                'entityKey': 'r36-tag-1',
                'mapName': 'Mirage',
                'deletedAt': 'bad',
                'payload': {'tagUuid': 'r36-tag-1'},
              },
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': 'mirage|r36-folder-1',
                'mapName': 'Mirage',
                'deletedAt': 0,
                'payload': {'nameKey': 'r36-folder-1'},
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r36-new-clamp-g3',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': '越界坐标与媒体类型推导道具',
                'type': GrenadeType.smoke,
                'x': -0.35,
                'y': 1.45,
                'impactX': -0.2,
                'impactY': 1.8,
                'createdAt': tNewer.millisecondsSinceEpoch,
                'updatedAt': tNewer.millisecondsSinceEpoch,
                'steps': [
                  {
                    'title': '步骤1',
                    'description': '',
                    'index': 0,
                    'medias': [
                      {
                        'path': 'step_vid.mp4',
                        'type': 99,
                        'sortOrder': 0,
                      },
                      {
                        'path': 'step_img.png',
                        'type': 1.5,
                        'sortOrder': 1,
                      },
                      {
                        'path': 'step_vid.mp4',
                        'sortOrder': 2,
                      },
                    ],
                  },
                ],
              },
            ],
          }),
          filesToCopy: [imgFile.path, vidFile.path],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
          archiveNameBySourcePath: {
            imgFile.path: 'step_img.png',
            vidFile.path: 'step_vid.mp4',
          },
        ),
      );

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(preview, isNotNull);
      expect(preview!.tags.single.updatedAt, 0);
      expect(preview.areas.single.createdAt, 0);
      expect(preview.areas.single.updatedAt, 0);
      expect(preview.favoriteFolders.single.createdAt, 0);
      expect(preview.favoriteFolders.single.updatedAt, 0);
      expect(preview.impactGroups.single.createdAt, 0);
      expect(preview.impactGroups.single.updatedAt, 0);
      expect(preview.grenadeTombstones.single.deletedAt, 0);
      expect(preview.entityTombstones.every((e) => e.deletedAt == 0), isTrue);

      final importMsg = await dataService.importFromPreview(
        preview,
        {'r36-new-clamp-g3'},
        mode: ImportPackageMode.lanSync,
      );
      expect(importMsg, contains('成功导入'));

      // 校验缺失/非法时间戳与 0 墓碑不覆盖且不删除本地新实体
      final afterTag = await isar.tags.get(localTag.id);
      expect(afterTag?.name, '本地最新标签');
      expect(afterTag?.updatedAt, tLocal);
      final afterArea = await isar.mapAreas.get(localArea.id);
      expect(afterArea?.name, '本地最新区域');
      expect(afterArea?.updatedAt, tLocal);
      final afterFolder = await isar.favoriteFolders.get(localFolder.id);
      expect(afterFolder?.name, '本地最新收藏夹');
      expect(afterFolder?.sortOrder, 5);
      final afterGroup = await isar.impactGroups.get(localGroup.id);
      expect(afterGroup?.name, '本地最新爆点组');
      expect(await isar.grenades.get(localGrenadeKeep.id), isNotNull);

      // 校验新建道具坐标钳制与媒体类型推导
      final created = await isar.grenades
          .filter()
          .uniqueIdEqualTo('r36-new-clamp-g3')
          .findFirst();
      expect(created, isNotNull);
      expect(created!.xRatio, 0.0);
      expect(created.yRatio, 1.0);
      expect(created.impactXRatio, 0.0);
      expect(created.impactYRatio, 1.0);
      await created.steps.load();
      final medias = created.steps.first.medias;
      await medias.load();
      final sortedMedias = medias.toList()
        ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
      expect(sortedMedias.map((m) => m.type).toList(), [
        MediaType.video,
        MediaType.image,
        MediaType.video,
      ]);

      // 构造含 !isFinite 坐标的 Synthetic Preview 验证更新与新建时的非有限值回退
      final nanPreview = PackagePreviewResult(
        grenadesByMap: {
          'Mirage': [
            GrenadePreviewItem(
              rawData: {
                'uniqueId': 'r36-update-g2',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': '非有限更新',
                'type': GrenadeType.smoke,
                'x': double.nan,
                'y': 2.5,
                'impactX': double.infinity,
                'impactY': 0.5,
                'description': '应随非法爆点清空',
                'updatedAt': tNewer.millisecondsSinceEpoch,
                'steps': const [],
              },
              uniqueId: 'r36-update-g2',
              title: '非有限更新',
              type: GrenadeType.smoke,
              mapName: 'Mirage',
              layerName: 'Default',
              status: ImportStatus.update,
              updatedAt: tNewer,
            ),
            GrenadePreviewItem(
              rawData: {
                'uniqueId': 'r36-nan-new-g4',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': '非有限新建',
                'type': GrenadeType.smoke,
                'x': double.infinity,
                'y': double.negativeInfinity,
                'impactX': double.nan,
                'impactY': 0.4,
                'updatedAt': tNewer.millisecondsSinceEpoch,
                'steps': const [],
              },
              uniqueId: 'r36-nan-new-g4',
              title: '非有限新建',
              type: GrenadeType.smoke,
              mapName: 'Mirage',
              layerName: 'Default',
              status: ImportStatus.newItem,
              updatedAt: tNewer,
            ),
          ],
        },
        filePath: pkgPath,
        memoryImages: const {},
        schemaVersion: lanSyncSchemaVersion,
        packageType: packageTypeLanSync,
        isTrustedPackage: true,
        isLegacyPackage: false,
      );
      await dataService.importFromPreview(
        nanPreview,
        {'r36-update-g2', 'r36-nan-new-g4'},
        mode: ImportPackageMode.lanSync,
      );

      final afterUpdate = await isar.grenades.get(localGrenadeUpdate.id);
      expect(afterUpdate, isNotNull);
      expect(afterUpdate!.xRatio, 0.42);
      expect(afterUpdate.yRatio, 1.0);
      expect(afterUpdate.impactXRatio, isNull);
      expect(afterUpdate.impactYRatio, isNull);
      expect(afterUpdate.description, isNull);

      final afterNanNew = await isar.grenades
          .filter()
          .uniqueIdEqualTo('r36-nan-new-g4')
          .findFirst();
      expect(afterNanNew, isNotNull);
      expect(afterNanNew!.xRatio, 0.0);
      expect(afterNanNew.yRatio, 0.0);
      expect(afterNanNew.impactXRatio, isNull);
      expect(afterNanNew.impactYRatio, isNull);
    });
  });

  group('R42-S2 CloudPackageService _taskKeysByUrl 清理与同 taskKey 切换 URL 回归', () {
    test('cancelDownload(taskKey) 后精确清空 _taskKeysByUrl 且不误删同 URL 其他 taskKey',
        () async {
      final tmpDir =
          await Directory.systemTemp.createTemp('gh_r42_s2_cancel_map_');
      _mockTempPathProvider(tmpDir);
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final sockets = <Socket>[];
        final gates = <Completer<void>>[];
        final soloProgress = Completer<void>();
        final packAProgress = Completer<void>();
        final packBProgress = Completer<void>();
        var packReqCount = 0;

        addTearDown(() async {
          for (final gate in gates) {
            if (!gate.isCompleted) gate.complete();
          }
          for (final socket in sockets) {
            socket.destroy();
          }
          await server.close(force: true);
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });

        server.listen((req) async {
          final socket = await req.response.detachSocket(writeHeaders: false);
          sockets.add(socket);
          final gate = Completer<void>();
          gates.add(gate);
          socket.add(
            utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: 4096\r\n\r\n'),
          );
          socket.add(List<int>.filled(16, 1));
          await socket.flush();
          await gate.future.timeout(const Duration(seconds: 5));
          socket.destroy();
        });

        final soloUrl = 'http://127.0.0.1:${server.port}/r42_solo.cs2pkg';
        final soloFut = CloudPackageService.downloadPackage(
          soloUrl,
          taskKey: 'r42-key-solo',
          onProgress: (_, __) {
            if (!soloProgress.isCompleted) soloProgress.complete();
          },
        );
        await soloProgress.future.timeout(const Duration(seconds: 3));
        expect(
          CloudPackageService.debugTrackedTaskKeysForUrl(soloUrl),
          {'r42-key-solo'},
        );
        expect(CloudPackageService.debugTrackedUrlCount, 1);

        CloudPackageService.cancelDownload('r42-key-solo');
        expect(
          CloudPackageService.debugTrackedTaskKeysForUrl(soloUrl),
          isEmpty,
        );
        expect(CloudPackageService.debugTrackedUrlCount, 0);
        expect(await soloFut.timeout(const Duration(seconds: 3)), isNull);
        expect(CloudPackageService.debugTrackedUrlCount, 0);

        final packUrl = 'http://127.0.0.1:${server.port}/r42_shared.cs2pkg';
        final futA = CloudPackageService.downloadPackage(
          packUrl,
          taskKey: 'r42-key-a',
          onProgress: (_, __) {
            packReqCount++;
            if (!packAProgress.isCompleted) packAProgress.complete();
          },
        );
        await packAProgress.future.timeout(const Duration(seconds: 3));

        final futB = CloudPackageService.downloadPackage(
          packUrl,
          taskKey: 'r42-key-b',
          onProgress: (_, __) {
            packReqCount++;
            if (!packBProgress.isCompleted) packBProgress.complete();
          },
        );
        await packBProgress.future.timeout(const Duration(seconds: 3));
        expect(packReqCount, greaterThanOrEqualTo(2));
        expect(
          CloudPackageService.debugTrackedTaskKeysForUrl(packUrl),
          {'r42-key-a', 'r42-key-b'},
        );

        CloudPackageService.cancelDownload('r42-key-a');
        expect(
          CloudPackageService.debugTrackedTaskKeysForUrl(packUrl),
          {'r42-key-b'},
        );
        expect(await futA.timeout(const Duration(seconds: 3)), isNull);

        CloudPackageService.cancelDownload(packUrl);
        expect(await futB.timeout(const Duration(seconds: 3)), isNull);
        expect(
            CloudPackageService.debugTrackedTaskKeysForUrl(packUrl), isEmpty);
        expect(CloudPackageService.debugTrackedUrlCount, 0);
        expect(await tmpDir.list().toList(), isEmpty);
      }, _DirectHttpOverrides());
    });

    test('同 taskKey 切换 URL 后 cancelDownload(oldUrl) 不误伤 newUrl 下载', () async {
      final tmpDir =
          await Directory.systemTemp.createTemp('gh_r42_s2_switch_url_');
      _mockTempPathProvider(tmpDir);
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final sockets = <Socket>[];
        final oldReleaseGates = <Completer<void>>[];
        final newGate1 = Completer<void>();
        final newGate2 = Completer<void>();
        final oldArrived1 = Completer<void>();
        final oldArrived2 = Completer<void>();
        final newProgress1 = Completer<void>();
        final newProgress2 = Completer<void>();
        final payload = List<int>.generate(64, (i) => (i + 11) % 256);

        addTearDown(() async {
          for (final gate in oldReleaseGates) {
            if (!gate.isCompleted) gate.complete();
          }
          if (!newGate1.isCompleted) newGate1.complete();
          if (!newGate2.isCompleted) newGate2.complete();
          for (final socket in sockets) {
            socket.destroy();
          }
          await server.close(force: true);
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });

        server.listen((req) async {
          final path = req.uri.path;
          if (path == '/old1.cs2pkg' || path == '/old2.cs2pkg') {
            final socket = await req.response.detachSocket(writeHeaders: false);
            sockets.add(socket);
            final gate = Completer<void>();
            oldReleaseGates.add(gate);
            socket.add(
              utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: 4096\r\n\r\n'),
            );
            socket.add(const [1, 2, 3, 4]);
            await socket.flush();
            if (path == '/old1.cs2pkg' && !oldArrived1.isCompleted) {
              oldArrived1.complete();
            }
            if (path == '/old2.cs2pkg' && !oldArrived2.isCompleted) {
              oldArrived2.complete();
            }
            await gate.future.timeout(const Duration(seconds: 5));
            socket.destroy();
            return;
          }
          if (path == '/new1.cs2pkg' || path == '/new2.cs2pkg') {
            final gate = path == '/new1.cs2pkg' ? newGate1 : newGate2;
            final socket = await req.response.detachSocket(writeHeaders: false);
            sockets.add(socket);
            socket.add(
              utf8.encode(
                'HTTP/1.1 200 OK\r\nContent-Length: ${payload.length}\r\n\r\n',
              ),
            );
            socket.add(payload.sublist(0, 16));
            await socket.flush();
            await gate.future.timeout(const Duration(seconds: 5));
            socket.add(payload.sublist(16));
            await socket.flush();
            await socket.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        const sharedKey = 'r42-switch-task-key';
        final oldUrl1 = 'http://127.0.0.1:${server.port}/old1.cs2pkg';
        final newUrl1 = 'http://127.0.0.1:${server.port}/new1.cs2pkg';

        // 场景一：先 cancelDownload(taskKey) 再同 key 下载 newUrl1，oldUrl1 取消不得误伤 newUrl1
        final oldFut1 = CloudPackageService.downloadPackage(
          oldUrl1,
          taskKey: sharedKey,
        );
        await oldArrived1.future.timeout(const Duration(seconds: 3));
        CloudPackageService.cancelDownload(sharedKey);
        expect(
          CloudPackageService.debugTrackedTaskKeysForUrl(oldUrl1),
          isEmpty,
        );

        final newFut1 = CloudPackageService.downloadPackage(
          newUrl1,
          taskKey: sharedKey,
          onProgress: (_, __) {
            if (!newProgress1.isCompleted) newProgress1.complete();
          },
        );
        await newProgress1.future.timeout(const Duration(seconds: 3));
        CloudPackageService.cancelDownload(oldUrl1);
        newGate1.complete();

        expect(await oldFut1.timeout(const Duration(seconds: 3)), isNull);
        final newPath1 = await newFut1.timeout(const Duration(seconds: 3));
        expect(newPath1, isNotNull);
        expect(await File(newPath1!).readAsBytes(), payload);
        await CloudPackageService.cleanupDownloadedFile(newPath1);
        expect(CloudPackageService.debugTrackedUrlCount, 0);

        // 场景二：oldUrl2 尚未结束时直接以同 taskKey 覆盖为 newUrl2，cancelDownload(oldUrl2) 不得误伤 newUrl2
        final oldUrl2 = 'http://127.0.0.1:${server.port}/old2.cs2pkg';
        final newUrl2 = 'http://127.0.0.1:${server.port}/new2.cs2pkg';
        final oldFut2 = CloudPackageService.downloadPackage(
          oldUrl2,
          taskKey: sharedKey,
        );
        await oldArrived2.future.timeout(const Duration(seconds: 3));

        final newFut2 = CloudPackageService.downloadPackage(
          newUrl2,
          taskKey: sharedKey,
          onProgress: (_, __) {
            if (!newProgress2.isCompleted) newProgress2.complete();
          },
        );
        await newProgress2.future.timeout(const Duration(seconds: 3));
        expect(
          CloudPackageService.debugTrackedTaskKeysForUrl(oldUrl2),
          isEmpty,
        );
        expect(
          CloudPackageService.debugTrackedTaskKeysForUrl(newUrl2),
          {sharedKey},
        );

        CloudPackageService.cancelDownload(oldUrl2);
        expect(await oldFut2.timeout(const Duration(seconds: 3)), isNull);
        newGate2.complete();

        final newPath2 = await newFut2.timeout(const Duration(seconds: 3));
        expect(newPath2, isNotNull);
        expect(await File(newPath2!).readAsBytes(), payload);
        await CloudPackageService.cleanupDownloadedFile(newPath2);
        expect(CloudPackageService.debugTrackedUrlCount, 0);
        expect(await tmpDir.list().toList(), isEmpty);
      }, _DirectHttpOverrides());
    });
  });

  group('R50-G5 云包取消预览、skip 冲突排除、大小写归档与待删屏障回归', () {
    test('Bug #17: collectImportConflictNotice 排除同时间戳无差异 skip 项且仅上报本地较新项',
        () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r50_g5_skip_notice_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r50_g5_skip_notice');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final tSame = DateTime(2026, 11, 20, 10);
      final tNewer = DateTime(2026, 11, 25, 10);
      await isar.writeTxn(() async {
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();

        final sameLocal = Grenade(
          title: '同时间戳无差异',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
          uniqueId: 'skip-same-u1',
          created: tSame,
          updated: tSame,
        );
        final newerLocal = Grenade(
          title: '本地更新版本',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.5,
          yRatio: 0.5,
          uniqueId: 'skip-newer-u2',
          created: tSame,
          updated: tNewer,
        );
        await isar.grenades.putAll([sameLocal, newerLocal]);
        sameLocal.layer.value = layer;
        newerLocal.layer.value = layer;
        await sameLocal.layer.save();
        await newerLocal.layer.save();
        layer.grenades.addAll([sameLocal, newerLocal]);
        await layer.grenades.save();
      });

      final pkgPath = p.join(rootDir.path, 'skip_notice.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'packageType': packageTypeExport,
            'grenades': [
              {
                'uniqueId': 'skip-same-u1',
                'title': '同时间戳无差异',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.2,
                'y': 0.2,
                'createdAt': tSame.millisecondsSinceEpoch,
                'updatedAt': tSame.millisecondsSinceEpoch,
                'steps': const [],
              },
              {
                'uniqueId': 'skip-newer-u2',
                'title': '包内较旧版本',
                'type': GrenadeType.flash,
                'team': TeamType.ct,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'createdAt': tSame.millisecondsSinceEpoch,
                'updatedAt': tSame.millisecondsSinceEpoch,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      );

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(pkgPath);
      expect(preview, isNotNull);
      final notice = await dataService.collectImportConflictNotice(
        preview!,
        const {'skip-same-u1', 'skip-newer-u2'},
      );
      expect(
        notice.newerLocalGrenades.map((e) => e.uniqueId).toList(),
        ['skip-newer-u2'],
      );
    });

    test('Bug #17: MapManagementService.isCustomMap 对齐大小写/反斜杠资产路径及待删屏障与归档大小写回退',
        () async {
      expect(
        MapManagementService.isCustomMap(
          GameMap(name: 'Mirage', backgroundPath: r'Assets\maps\mirage.png'),
        ),
        isFalse,
      );
      expect(
        MapManagementService.isCustomMap(
          GameMap(name: 'Custom', backgroundPath: '/data/custom_bg.png'),
        ),
        isTrue,
      );

      final rootDir =
          await Directory.systemTemp.createTemp('gh_r50_g5_case_archive_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r50_g5_case_archive');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final bgBytes = const [1, 2, 3, 4, 5, 6, 7];
      final pkgPath = p.join(rootDir.path, 'case_map_bg.cs2pkg');
      final encoder = ZipFileEncoder();
      encoder.create(pkgPath);
      encoder.addArchiveFile(ArchiveFile.bytes('radar_map.png', bgBytes));
      encoder.addArchiveFile(
        ArchiveFile.string(
          packageDataFileName,
          jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'maps': [
              {
                'mapName': 'CustomCaseMap',
                'backgroundPath': 'Radar_Map.PNG',
                'iconPath': '',
                'layers': [
                  {
                    'name': 'Default',
                    'assetPath': 'RADAR_MAP.PNG',
                    'sortOrder': 0,
                  },
                ],
              },
            ],
            'grenades': const [],
          }),
        ),
      );
      await encoder.close();

      await withOpenedCs2PackageArchive(pkgPath, (archive) async {
        expect(archive, isNotNull);
        final matched =
            findArchiveFileByNameOrBasename(archive!, 'Radar_Map.PNG');
        expect(matched, isNotNull);
        expect(matched!.content, bgBytes);
      });

      var flushCalls = 0;
      Future<void> flusher() async {
        flushCalls++;
      }

      MapManagementService.registerPendingDeleteFlusher(isar, flusher);
      addTearDown(
        () => MapManagementService.unregisterPendingDeleteFlusher(
          isar,
          flusher,
        ),
      );

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(pkgPath);
      expect(flushCalls, 1);
      expect(preview, isNotNull);
      expect(preview!.maps.single.backgroundPath, 'radar_map.png');
      expect(preview.maps.single.layers.single.assetPath, 'radar_map.png');

      await dataService.importFromPreview(preview, const {});
      expect(flushCalls, 2);

      final importedMap =
          await isar.gameMaps.filter().nameEqualTo('CustomCaseMap').findFirst();
      expect(importedMap, isNotNull);
      expect(File(importedMap!.backgroundPath).readAsBytesSync(), bgBytes);
      await importedMap.layers.load();
      expect(
        File(importedMap.layers.single.assetPath).readAsBytesSync(),
        bgBytes,
      );
    });

    testWidgets('Bug #17: CloudPackagesScreen 打开全最新包后点返回取消(result==null)不误标已导入',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final tempDir =
          Directory.systemTemp.createTempSync('gh_r50_g5_cloud_cancel_');
      final dbDir = Directory(p.join(tempDir.path, 'db'))..createSync();
      final dlTmpDir = Directory(p.join(tempDir.path, 'dl_tmp'))..createSync();
      _mockTempPathProvider(dlTmpDir);

      late Isar isar;
      late HttpServer server;
      final tSame = DateTime(2026, 11, 20, 10);

      await tester.runAsync(() async {
        isar = await _openTestIsar(dbDir, 'r50_g5_cloud_cancel');
        await isar.writeTxn(() async {
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          final local = Grenade(
            title: '云端已存在最新道具',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.3,
            yRatio: 0.3,
            uniqueId: 'cloud-cancel-g1',
            created: tSame,
            updated: tSame,
          );
          await isar.grenades.put(local);
          local.layer.value = layer;
          await local.layer.save();
          layer.grenades.add(local);
          await layer.grenades.save();
        });

        final pkgPath = p.join(tempDir.path, 'up_to_date.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tempDir.path, 'stage'),
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': exportSchemaVersion,
              'packageType': packageTypeExport,
              'grenades': [
                {
                  'uniqueId': 'cloud-cancel-g1',
                  'title': '云端已存在最新道具',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.3,
                  'y': 0.3,
                  'createdAt': tSame.millisecondsSinceEpoch,
                  'updatedAt': tSame.millisecondsSinceEpoch,
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: exportSchemaVersion,
            packageType: packageTypeExport,
          ),
        );
        final pkgBytes = File(pkgPath).readAsBytesSync();

        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          if (req.uri.path.endsWith('/index.json')) {
            final indexBytes = utf8.encode(
              jsonEncode({
                'version': 1,
                'packages': [
                  {
                    'id': 'pkg_cancel_check',
                    'name': '云端取消检查包',
                    'description': '已有全最新道具',
                    'author': 'Tester',
                    'version': '1.0.0',
                    'updated': '2026-11-20',
                    'map': 'mirage',
                    'url': 'http://127.0.0.1:${server.port}/up_to_date.cs2pkg',
                    'grenadeCount': 1,
                  },
                ],
              }),
            );
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.contentLength = indexBytes.length;
            req.response.add(indexBytes);
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.ok;
          req.response.contentLength = pkgBytes.length;
          req.response.add(pkgBytes);
          await req.response.close();
        });
      });

      final prevBaseUrl = CloudPackageService.kIndexBaseUrl;
      CloudPackageService.kIndexBaseUrl = 'http://127.0.0.1:${server.port}/';

      try {
        await HttpOverrides.runWithHttpOverrides(() async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: const MaterialApp(home: CloudPackagesScreen()),
            ),
          );
          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump();
            if (find.text('云端取消检查包').evaluate().isNotEmpty) break;
          }
          expect(find.text('云端取消检查包'), findsOneWidget);

          await tester.tap(find.byIcon(Icons.download));
          await tester.pump();
          for (var i = 0; i < 100; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump();
            if (find.byType(ImportPreviewScreen).evaluate().isNotEmpty &&
                find.text('云端已存在最新道具').evaluate().isNotEmpty) {
              break;
            }
          }
          expect(find.byType(ImportPreviewScreen), findsOneWidget);

          // 用户直接返回取消预览 (result == null)，绝不应标记为已导入
          Navigator.of(tester.element(find.byType(ImportPreviewScreen))).pop();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump();
            if (find.byType(CloudPackagesScreen).evaluate().isNotEmpty &&
                find.byType(ImportPreviewScreen).evaluate().isEmpty) {
              break;
            }
          }
          expect(
            await CloudPackageService.getLastImportedVersion(
                'pkg_cancel_check'),
            isNull,
          );
          expect(find.byIcon(Icons.check_circle), findsNothing);
        }, _DirectHttpOverrides());
      } finally {
        CloudPackageService.kIndexBaseUrl = prevBaseUrl;
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          await server.close(force: true);
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });
      }
    });
  });

  group('R51-4 归档查找大小写无关对齐与精确优先契约', () {
    test('resolvePackageArchiveFileKey 与 Entry 精确优先且仅在唯一时大小写回退', () {
      const files = {'Pic.PNG', 'Shot.png', 'shot.png'};
      final hashes = {
        'Pic.PNG': 'h_pic',
        'Shot.png': 'h_upper_shot',
        'shot.png': 'h_lower_shot',
      };

      expect(resolvePackageArchiveFileKey('Shot.png', files), 'Shot.png');
      expect(resolvePackageArchiveFileKey('shot.png', files), 'shot.png');
      expect(resolvePackageArchiveFileKey('SHOT.PNG', files), isNull);
      expect(resolvePackageArchiveFileKey('pic.png', files), 'Pic.PNG');
      expect(resolvePackageArchiveFileKey('media/pic.png', files), 'Pic.PNG');

      expect(
        resolvePackageArchiveFileEntry('Shot.png', hashes)?.value,
        'h_upper_shot',
      );
      expect(
        resolvePackageArchiveFileEntry('shot.png', hashes)?.value,
        'h_lower_shot',
      );
      expect(resolvePackageArchiveFileEntry('SHOT.PNG', hashes), isNull);
      expect(
        resolvePackageArchiveFileEntry('media/pic.png', hashes)?.value,
        'h_pic',
      );
    });

    test(
        'buildSharedGrenadeDigest、isLocalFileEquivalentToPackagePath 与 materializePackageMediaFile 对齐大小写无关查找',
        () async {
      final rootDir = await Directory.systemTemp.createTemp('gh_r51_4_case_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final dataDir = Directory(p.join(rootDir.path, 'data'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r51_4_case');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final picBytes = const [1, 2, 3, 4, 5];
      final shotUpperBytes = const [11, 22, 33];
      final shotLowerBytes = const [44, 55, 66];
      final picHash = sha256BytesHex(picBytes);
      final shotUpperHash = sha256BytesHex(shotUpperBytes);
      final shotLowerHash = sha256BytesHex(shotLowerBytes);

      final localPic = File(p.join(dataDir.path, 'local_pic.png'))
        ..writeAsBytesSync(picBytes);
      final localMismatch = File(p.join(dataDir.path, 'local_bad.png'))
        ..writeAsBytesSync(const [9, 9, 9]);

      final hashes = {
        'Pic.PNG': picHash,
        'Shot.png': shotUpperHash,
        'shot.png': shotLowerHash,
      };
      const available = {'Pic.PNG', 'Shot.png', 'shot.png'};

      // 大小写不一致但归档内唯一存在时，哈希校验与 missing-noop 均不得失灵
      expect(
        await isLocalFileEquivalentToPackagePath(
          localPath: localPic.path,
          sharedRawPath: 'media/pic.png',
          packageFileHashes: hashes,
          availablePackageFiles: available,
          treatMissingPackageFileAsNoop: true,
        ),
        isTrue,
      );
      expect(
        await isLocalFileEquivalentToPackagePath(
          localPath: localMismatch.path,
          sharedRawPath: 'media/pic.png',
          packageFileHashes: hashes,
          availablePackageFiles: available,
          treatMissingPackageFileAsNoop: true,
        ),
        isFalse,
      );
      expect(
        await isLocalFileEquivalentToPackagePath(
          localPath: localPic.path,
          sharedRawPath: 'pic.png',
          packageFileHashes: hashes,
        ),
        isTrue,
      );

      // 摘要计算对唯一大小写差异媒体保持一致，且对共存大小写条目保持精确优先
      Map<String, dynamic> buildItem(String mediaPath) => {
            'uniqueId': 'r51-4-g',
            'title': '测试道具',
            'type': GrenadeType.smoke,
            'x': 0.25,
            'y': 0.75,
            'steps': [
              {
                'index': 0,
                'title': 's1',
                'description': 'd1',
                'medias': [
                  {'type': MediaType.image, 'sortOrder': 0, 'path': mediaPath},
                ],
              },
            ],
          };

      expect(
        buildSharedGrenadeDigest(
          buildItem('media/pic.png'),
          hashes,
          availableArchiveFiles: available,
        ),
        buildSharedGrenadeDigest(
          buildItem('Pic.PNG'),
          hashes,
          availableArchiveFiles: available,
        ),
      );
      expect(
        buildSharedGrenadeDigest(
          buildItem('media/pic.png'),
          hashes,
        ),
        buildSharedGrenadeDigest(
          buildItem('Pic.PNG'),
          hashes,
        ),
      );
      expect(
        buildSharedGrenadeDigest(
          buildItem('Shot.png'),
          hashes,
          availableArchiveFiles: available,
        ),
        isNot(
          buildSharedGrenadeDigest(
            buildItem('shot.png'),
            hashes,
            availableArchiveFiles: available,
          ),
        ),
      );

      // materializePackageMediaFile 通过媒体路径大小写回退提取并校验哈希
      final zipPath = p.join(rootDir.path, 'case_fallback.cs2pkg');
      final encoder = ZipFileEncoder();
      encoder.create(zipPath);
      encoder.addArchiveFile(ArchiveFile.bytes('Pic.PNG', picBytes));
      await encoder.close();

      final preview = PackagePreviewResult(
        grenadesByMap: const {},
        filePath: zipPath,
        memoryImages: const {},
        availablePackageFiles: const {'Pic.PNG'},
        packageFileHashes: {'Pic.PNG': picHash},
        packageFileSizes: {'Pic.PNG': picBytes.length},
      );
      final importer = PackageTombstoneAndMapImporter(
        isar,
        MediaCleanupDelegate(isar),
      );
      final cache = <String, String>{};
      late String? outPath;
      await withOpenedCs2PackageArchive(zipPath, (archive) async {
        outPath = await importer.materializePackageMediaFile(
          preview: preview,
          packageArchive: archive,
          packageMediaPath: 'media/pic.png',
          dataPath: dataDir.path,
          importedMediaPathCache: cache,
        );
      });
      expect(outPath, isNotNull);
      expect(File(outPath!).readAsBytesSync(), picBytes);
      expect(cache.containsKey('Pic.PNG|$picHash'), isTrue);
    });
  });

  group('R52-5 云包下载异步挂起点取消与任务替换清理回归', () {
    late Directory tmpDir;
    late HttpServer server;
    final sockets = <Socket>[];

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('gh_r52_5_cloud_cancel_');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        const pathProviderChannel =
            MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, null);
        for (final socket in sockets) {
          socket.destroy();
        }
        sockets.clear();
        await server.close(force: true);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });
    });

    test('R52-5 在 getTemporaryDirectory 挂起期间 cancelDownload 返回 null 且无目录残留',
        () async {
      final tempDirRequested = Completer<void>();
      final releaseTempDir = Completer<void>();
      const pathProviderChannel =
          MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, (call) async {
        if (!tempDirRequested.isCompleted) {
          tempDirRequested.complete();
        }
        await releaseTempDir.future.timeout(const Duration(seconds: 5));
        return tmpDir.path;
      });
      addTearDown(() {
        if (!releaseTempDir.isCompleted) {
          releaseTempDir.complete();
        }
      });

      final payload = List<int>.generate(64, (i) => (i + 3) % 256);
      server.listen((req) async {
        if (req.uri.path == '/r52_5_tempdir.cs2pkg') {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentLength = payload.length;
          req.response.add(payload);
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        const taskKey = 'r52-5-tempdir-cancel';
        final url = 'http://127.0.0.1:${server.port}/r52_5_tempdir.cs2pkg';
        final downloadFut = CloudPackageService.downloadPackage(
          url,
          taskKey: taskKey,
        );
        await tempDirRequested.future.timeout(const Duration(seconds: 3));
        CloudPackageService.cancelDownload(taskKey);
        releaseTempDir.complete();

        expect(await downloadFut.timeout(const Duration(seconds: 3)), isNull);
        expect(tmpDir.listSync(recursive: true), isEmpty);
        expect(CloudPackageService.debugTrackedTaskKeysForUrl(url), isEmpty);
        expect(CloudPackageService.debugTrackedUrlCount, 0);
      }, _DirectHttpOverrides());
    });

    test('R52-5 在下载落盘期间触发 cancelDownload 返回 null 且彻底删除 .dl_* 临时目录', () async {
      _mockTempPathProvider(tmpDir);
      final payload = List<int>.generate(128, (i) => (i * 5) % 256);
      server.listen((req) async {
        if (req.uri.path == '/r52_5_flush_cancel.cs2pkg') {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentLength = payload.length;
          req.response.add(payload);
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        const taskKey = 'r52-5-disk-cancel';
        final url = 'http://127.0.0.1:${server.port}/r52_5_flush_cancel.cs2pkg';
        var cancelledDuringDiskWrite = false;
        var sawWorkDirBeforeCancel = false;

        final result = await CloudPackageService.downloadPackage(
          url,
          taskKey: taskKey,
          onProgress: (received, total) {
            if (!cancelledDuringDiskWrite && received == total) {
              cancelledDuringDiskWrite = true;
              sawWorkDirBeforeCancel = tmpDir
                  .listSync()
                  .any((e) => p.basename(e.path).startsWith('.dl_'));
              CloudPackageService.cancelDownload(taskKey);
            }
          },
        );

        expect(cancelledDuringDiskWrite, isTrue);
        expect(sawWorkDirBeforeCancel, isTrue);
        expect(result, isNull);
        expect(tmpDir.listSync(recursive: true), isEmpty);
        expect(CloudPackageService.debugTrackedTaskKeysForUrl(url), isEmpty);
        expect(CloudPackageService.debugTrackedUrlCount, 0);
      }, _DirectHttpOverrides());
    });

    test('R52-5 异步挂起恢复时发现已被同 taskKey 新任务替换则中止且不误删新任务注册表项', () async {
      var tempDirCalls = 0;
      final oldTempDirRequested = Completer<void>();
      final releaseOldTempDir = Completer<void>();
      const pathProviderChannel =
          MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, (call) async {
        final callIndex = ++tempDirCalls;
        if (callIndex == 1) {
          if (!oldTempDirRequested.isCompleted) {
            oldTempDirRequested.complete();
          }
          await releaseOldTempDir.future.timeout(const Duration(seconds: 5));
        }
        return tmpDir.path;
      });

      final newStreamGate = Completer<void>();
      final newProgressArrived = Completer<void>();
      addTearDown(() {
        if (!releaseOldTempDir.isCompleted) {
          releaseOldTempDir.complete();
        }
        if (!newStreamGate.isCompleted) {
          newStreamGate.complete();
        }
      });

      final oldPayload = List<int>.generate(32, (i) => i);
      final newPayload = List<int>.generate(64, (i) => (i + 7) % 256);
      server.listen((req) async {
        if (req.uri.path == '/r52_5_old.cs2pkg') {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentLength = oldPayload.length;
          req.response.add(oldPayload);
          await req.response.close();
          return;
        }
        if (req.uri.path == '/r52_5_new.cs2pkg') {
          final socket = await req.response.detachSocket(writeHeaders: false);
          sockets.add(socket);
          socket.add(
            utf8.encode(
              'HTTP/1.1 200 OK\r\nContent-Length: ${newPayload.length}\r\n\r\n',
            ),
          );
          socket.add(newPayload.sublist(0, 16));
          await socket.flush();
          await newStreamGate.future.timeout(const Duration(seconds: 5));
          socket.add(newPayload.sublist(16));
          await socket.flush();
          await socket.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        const sharedKey = 'r52-5-shared-key';
        final oldUrl = 'http://127.0.0.1:${server.port}/r52_5_old.cs2pkg';
        final newUrl = 'http://127.0.0.1:${server.port}/r52_5_new.cs2pkg';

        final oldFut = CloudPackageService.downloadPackage(
          oldUrl,
          taskKey: sharedKey,
        );
        await oldTempDirRequested.future.timeout(const Duration(seconds: 3));

        final newFut = CloudPackageService.downloadPackage(
          newUrl,
          taskKey: sharedKey,
          onProgress: (_, __) {
            if (!newProgressArrived.isCompleted) {
              newProgressArrived.complete();
            }
          },
        );
        await newProgressArrived.future.timeout(const Duration(seconds: 3));

        releaseOldTempDir.complete();
        expect(await oldFut.timeout(const Duration(seconds: 3)), isNull);
        expect(
          CloudPackageService.debugTrackedTaskKeysForUrl(oldUrl),
          isEmpty,
        );
        expect(
          CloudPackageService.debugTrackedTaskKeysForUrl(newUrl),
          {sharedKey},
        );

        newStreamGate.complete();
        final newPath = await newFut.timeout(const Duration(seconds: 3));
        expect(newPath, isNotNull);
        expect(await File(newPath!).readAsBytes(), newPayload);

        await CloudPackageService.cleanupDownloadedFile(newPath);
        expect(tmpDir.listSync(recursive: true), isEmpty);
        expect(CloudPackageService.debugTrackedUrlCount, 0);
      }, _DirectHttpOverrides());
    });
  });

  group('R53-E2 POSIX路径归一化与basename末段点过滤回归', () {
    test(
        'normalizePackageArchivePath与extractArchiveFileNameFromPackagePath边界正确',
        () {
      expect(normalizePackageArchivePath('./dir2/smoke.png'), 'dir2/smoke.png');
      expect(normalizePackageArchivePath(r'dir2\smoke.png'), 'dir2/smoke.png');
      expect(
        normalizePackageArchivePath(r'.\dir1\.\dir2//smoke.png'),
        'dir1/dir2/smoke.png',
      );
      expect(normalizePackageArchivePath('./'), '');
      expect(normalizePackageArchivePath('.'), '');

      expect(extractArchiveFileNameFromPackagePath('./'), '');
      expect(extractArchiveFileNameFromPackagePath('.'), '');
      expect(extractArchiveFileNameFromPackagePath('dir/.'), '');
      expect(extractArchiveFileNameFromPackagePath('dir/./'), '');
      expect(extractArchiveFileNameFromPackagePath(r'dir\.'), '');
      expect(extractArchiveFileNameFromPackagePath('/'), '');
      expect(
        extractArchiveFileNameFromPackagePath('./dir2/smoke.png'),
        'smoke.png',
      );
      expect(
        extractArchiveFileNameFromPackagePath(r'dir2\smoke.png'),
        'smoke.png',
      );
    });

    test('resolvePackageArchiveFileKey与Entry精确锁定归一化路径并保留大小写回退', () {
      const files = {
        'smoke.png',
        'dir1/smoke.png',
        'dir2/smoke.png',
        'Pic.PNG'
      };
      final hashes = {
        'smoke.png': 'h_root',
        'dir1/smoke.png': 'h_dir1',
        'dir2/smoke.png': 'h_dir2',
        'Pic.PNG': 'h_pic',
      };

      expect(resolvePackageArchiveFileKey('./dir2/smoke.png', files),
          'dir2/smoke.png');
      expect(resolvePackageArchiveFileKey(r'dir2\smoke.png', files),
          'dir2/smoke.png');
      expect(
        resolvePackageArchiveFileKey('./dir2//./smoke.png', files),
        'dir2/smoke.png',
      );
      expect(
        resolvePackageArchiveFileEntry('./dir2/smoke.png', hashes)?.value,
        'h_dir2',
      );
      expect(
        resolvePackageArchiveFileEntry(r'dir2\smoke.png', hashes)?.value,
        'h_dir2',
      );
      expect(resolvePackageArchiveFileKey('./', files), isNull);
      expect(resolvePackageArchiveFileKey('dir/.', files), isNull);
      expect(resolvePackageArchiveFileEntry('dir/.', hashes), isNull);
      expect(resolvePackageArchiveFileKey('media/pic.png', files), 'Pic.PNG');

      // 包内原始键带前缀时返回原始键，确保包哈希字典直接命中
      final prefixedHashes = {
        './dir2/smoke.png': 'h_prefixed_dir2',
        'dir1/smoke.png': 'h_dir1',
      };
      final matchedKey = resolvePackageArchiveFileKey(
        r'dir2\smoke.png',
        prefixedHashes.keys,
      );
      expect(matchedKey, './dir2/smoke.png');
      expect(prefixedHashes[matchedKey], 'h_prefixed_dir2');
    });
  });

  group('R58 导入解析与写库关库防护回归', () {
    test(
        'R58-01 PackagePreviewParser.previewPackage 损坏包仍返回 null 且关库 IsarError 向调用方透传',
        () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = await Directory.systemTemp.createTemp('gh_r58_01_');
      final isar = await _openTestIsar(
        tempDir,
        'r58_01_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final brokenPkgPath = p.join(tempDir.path, 'broken_r58.cs2pkg');
      await File(brokenPkgPath).writeAsString('not-a-valid-cs2pkg-archive');
      final lanSyncBuilder =
          LanSyncPackageBuilder(isar, PackageExportEngine(isar));
      final parser = PackagePreviewParser(isar, lanSyncBuilder);

      expect(await parser.previewPackage(brokenPkgPath), isNull);

      final validPkgPath = p.join(tempDir.path, 'valid_r58.cs2pkg');
      final payload = jsonEncode({
        'version': 1,
        'grenades': [
          {
            'uniqueId': 'r58-01-grenade',
            'mapName': 'Mirage',
            'layerName': 'Default',
            'title': 'R58 烟雾弹',
            'type': GrenadeType.smoke,
            'team': TeamType.t,
            'x': 0.4,
            'y': 0.5,
            'steps': [],
          },
        ],
      });
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_01'),
          zipPath: validPkgPath,
          jsonData: payload,
          filesToCopy: const [],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      );

      await isar.close();
      await expectLater(
        parser.previewPackage(validPkgPath),
        throwsA(isA<IsarError>()),
      );
    });

    test('R58-02 PackageImportApplier.importFromPreview 关库钩子保护与写库中途关库安全跳过清理并收口',
        () async {
      SharedPreferences.setMockInitialValues({});
      final prevDesktop = SettingsService.debugIsDesktopOverride;
      final prevWindowService = globalWindowService;
      SettingsService.debugIsDesktopOverride = true;

      final rootDir = await Directory.systemTemp.createTemp('gh_r58_02_');
      final docsDir = Directory(p.join(rootDir.path, 'docs'));
      final dbDir = Directory(p.join(rootDir.path, 'db'));
      await docsDir.create(recursive: true);
      await dbDir.create(recursive: true);
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const winChannel = MethodChannel('window_manager');
      const trayChannel = MethodChannel('tray_manager');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => docsDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async => true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, (call) async => true);

      final isar = await _openTestIsar(
        dbDir,
        'r58_02_${DateTime.now().microsecondsSinceEpoch}',
      );
      final settings = SettingsService();
      await settings.init();
      final windowService = WindowService(settings);
      globalWindowService = windowService;

      addTearDown(() async {
        SettingsService.debugIsDesktopOverride = prevDesktop;
        globalWindowService = prevWindowService;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, null);
        await windowService.dispose();
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      late GameMap mirageMap;
      await isar.writeTxn(() async {
        mirageMap = GameMap(name: 'Mirage', backgroundPath: '', iconPath: '');
        await isar.gameMaps.put(mirageMap);
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.mapLayers.put(layer);
        layer.map.value = mirageMap;
        await layer.map.save();
        mirageMap.layers.add(layer);
        await mirageMap.layers.save();
      });

      final pkgPath = p.join(rootDir.path, 'r58_02.cs2pkg');
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final pkgPayload = jsonEncode({
        'version': lanSyncSchemaVersion,
        'packageType': packageTypeLanSync,
        'tags': [
          {
            'tagUuid': 'r58-02-tag-uuid',
            'mapName': 'Mirage',
            'name': 'R58标签',
            'dimension': TagDimension.custom,
            'colorValue': 0xFF2196F3,
            'groupName': '自定义',
            'isSystem': false,
            'updatedAt': nowMs,
          },
        ],
        'grenades': [
          {
            'uniqueId': 'r58-02-grenade',
            'mapName': 'Mirage',
            'layerName': 'Default',
            'title': 'R58 导入道具',
            'type': GrenadeType.smoke,
            'team': TeamType.t,
            'x': 0.3,
            'y': 0.6,
            'updatedAt': nowMs,
            'tagUuids': ['r58-02-tag-uuid'],
            'steps': [],
          },
        ],
      });
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage_02'),
          zipPath: pkgPath,
          jsonData: pkgPayload,
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final preview = await DataService(isar).previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(preview, isNotNull);

      var closeDbCalls = 0;
      windowService.onCloseDatabase = () async {
        closeDbCalls++;
      };

      final txnEntered = Completer<void>();
      final txnRelease = Completer<void>();
      final gatedIsar = _GateWriteTxnIsar(
        isar,
        onWriteTxn: () async {
          if (!txnEntered.isCompleted) {
            txnEntered.complete();
          }
          await txnRelease.future;
        },
      );
      final gatedApplier = _buildTestImportApplier(gatedIsar);
      final importFuture = gatedApplier.importFromPreview(
        preview!,
        const {'r58-02-grenade'},
        mode: ImportPackageMode.lanSync,
      );

      await txnEntered.future;
      final exitFuture = windowService.forceExitApp();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(closeDbCalls, 0);

      txnRelease.complete();
      final importSummary = await importFuture;
      expect(importSummary, contains('成功导入'));
      await exitFuture;
      expect(closeDbCalls, 1);

      // 场景 2：tags 已落库后在道具写事务阶段突发关库，catch 与 stale tombstone 清理应安全跳过
      final closeIsar = _CloseOnWriteTxnCallIsar(isar, closeOnCall: 2);
      final closeApplier = _buildTestImportApplier(closeIsar);
      final pkg2Path = p.join(rootDir.path, 'r58_02_b.cs2pkg');
      final pkg2Payload = jsonEncode({
        'version': lanSyncSchemaVersion,
        'packageType': packageTypeLanSync,
        'tags': [
          {
            'tagUuid': 'r58-02-tag-uuid-2',
            'mapName': 'Mirage',
            'name': 'R58标签2',
            'dimension': TagDimension.custom,
            'colorValue': 0xFF4CAF50,
            'groupName': '自定义',
            'isSystem': false,
            'updatedAt': nowMs + 10,
          },
        ],
        'grenades': [
          {
            'uniqueId': 'r58-02-grenade-2',
            'mapName': 'Mirage',
            'layerName': 'Default',
            'title': 'R58 导入道具2',
            'type': GrenadeType.flash,
            'team': TeamType.ct,
            'x': 0.5,
            'y': 0.5,
            'updatedAt': nowMs + 10,
            'tagUuids': ['r58-02-tag-uuid-2'],
            'steps': [],
          },
        ],
      });
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage_02_b'),
          zipPath: pkg2Path,
          jsonData: pkg2Payload,
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );
      final preview2 = await DataService(isar).previewPackage(
        pkg2Path,
        mode: ImportPackageMode.lanSync,
      );
      expect(preview2, isNotNull);

      final closedResult = await closeApplier.importFromPreview(
        preview2!,
        const {'r58-02-grenade-2'},
        mode: ImportPackageMode.lanSync,
      );
      expect(closedResult, '数据库已关闭');
      expect(isar.isOpen, isFalse);
    });
  });

  group('R63 数据导入导出与在线库高倍缩放回归', () {
    testWidgets(
      'R63-01 PackageExportEngine._showMobileExportSheet 与 _ExportFileNameDialog 在高倍缩放与矮视口可滚动不溢出',
      (tester) async {
        final tmpDir =
            Directory.systemTemp.createTempSync('gh_r63_mobile_export_');
        final dbDir = Directory(p.join(tmpDir.path, 'db'))..createSync();
        late Isar isar;
        await tester.runAsync(() async {
          isar = await _openTestIsar(dbDir, 'r63_mobile_export');
        });
        addTearDown(() async {
          tester.view.reset();
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.close(deleteFromDisk: true);
            }
            if (tmpDir.existsSync()) {
              tmpDir.deleteSync(recursive: true);
            }
          });
        });

        final engine = PackageExportEngine(isar);
        late BuildContext hostContext;

        Future<void> pumpHost(Size size, double scale) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1.0;
          await tester.pumpWidget(
            MaterialApp(
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: TextScaler.linear(scale),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) {
                    hostContext = ctx;
                    return const Text('HOST');
                  },
                ),
              ),
            ),
          );
        }

        Future<void> waitSheetFuture(Future<void> future) async {
          var done = false;
          Object? err;
          future.then(
            (_) => done = true,
            onError: (Object e) {
              err = e;
              done = true;
            },
          );
          for (var i = 0; i < 60 && !done; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(done, isTrue);
          if (err != null) throw err!;
        }

        await pumpHost(const Size(800, 600), 1.0);
        final normalZip = p.join(tmpDir.path, 'normal.cs2pkg');
        File(normalZip).writeAsBytesSync(const [1, 2, 3]);
        final normalFuture =
            engine.showMobileExportSheetForTest(hostContext, normalZip);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        final sheetMaterialRect = tester.getRect(
          find
              .ancestor(
                of: find.text('选择导出方式'),
                matching: find.byType(Material),
              )
              .first,
        );
        expect(sheetMaterialRect.height, lessThan(260));
        expect(tester.takeException(), isNull);
        Navigator.of(hostContext).pop();
        await tester.pump(const Duration(milliseconds: 350));
        await waitSheetFuture(normalFuture);

        await pumpHost(const Size(300, 260), 2.2);
        final scaledZip = p.join(tmpDir.path, 'scaled.cs2pkg');
        File(scaledZip).writeAsBytesSync(const [4, 5, 6]);
        final scaledFuture =
            engine.showMobileExportSheetForTest(hostContext, scaledZip);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(SingleChildScrollView), findsWidgets);
        expect(tester.takeException(), isNull);
        Navigator.of(hostContext).pop();
        await tester.pump(const Duration(milliseconds: 350));
        await waitSheetFuture(scaledFuture);

        await pumpHost(const Size(300, 240), 2.2);
        final dialogFuture = engine.showExportFileNameDialogForTest(
          hostContext,
          defaultFileName: 'r63_pack',
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          tester.widget<AlertDialog>(find.byType(AlertDialog)).scrollable,
          isTrue,
        );
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.text('取消'));
        await tester.tap(find.text('取消'));
        await tester.pump(const Duration(milliseconds: 350));
        expect(await dialogFuture, isNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R63-02 ImportScreen URL 标题行与历史双徽章在极窄高倍缩放下不横向溢出',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final tmpDir = Directory.systemTemp.createTempSync('gh_r63_import_');
        final dbDir = Directory(p.join(tmpDir.path, 'db'))..createSync();
        late Isar isar;
        await tester.runAsync(() async {
          isar = await _openTestIsar(dbDir, 'r63_import_ui');
          await isar.writeTxn(() async {
            await isar.importHistorys.put(
              ImportHistory(
                fileName: 'r63_very_long_history_package_name.cs2pkg',
                importedAt: DateTime(2026, 12, 1, 10, 30),
                newCount: 15,
                updatedCount: 9,
                skippedCount: 0,
              ),
            );
          });
        });
        addTearDown(() async {
          tester.view.reset();
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.close(deleteFromDisk: true);
            }
            if (tmpDir.existsSync()) {
              tmpDir.deleteSync(recursive: true);
            }
          });
        });

        tester.view.physicalSize = const Size(240, 560);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(2.0),
                ),
                child: child!,
              ),
              home: const ImportScreen(),
            ),
          ),
        );
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }

        expect(
          find.ancestor(
            of: find.text('从 URL 导入'),
            matching: find.byType(Flexible),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('导入历史'));
        await tester.pumpAndSettle();

        final badgeWrapFinder = find.ancestor(
          of: find.text('新增 15'),
          matching: find.byType(Wrap),
        );
        expect(badgeWrapFinder, findsOneWidget);
        final badgeWrap = tester.widget<Wrap>(badgeWrapFinder);
        expect(badgeWrap.spacing, 8);
        expect(badgeWrap.runSpacing, 4);
        expect(find.text('更新 9'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R63-03 CloudPackagesScreen 搜索栏与筛选芯片栏在 1.0x 保持 48/50 且高倍缩放不被上下裁剪',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final tmpDir = Directory.systemTemp.createTempSync('gh_r63_cloud_');
        final dbDir = Directory(p.join(tmpDir.path, 'db'))..createSync();
        late Isar isar;
        late HttpServer server;

        await tester.runAsync(() async {
          isar = await _openTestIsar(dbDir, 'r63_cloud_ui');
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server.listen((req) async {
            final indexBytes = utf8.encode(
              jsonEncode({
                'version': 1,
                'packages': [
                  {
                    'id': 'pkg-mirage',
                    'name': 'Mirage 道具合集',
                    'description': 'Mirage package',
                    'author': 'Tester',
                    'version': '1.0.0',
                    'updated': '2026-12-01',
                    'map': 'mirage',
                    'url': 'http://127.0.0.1:${server.port}/a.cs2pkg',
                  },
                  {
                    'id': 'pkg-dust2',
                    'name': 'Dust2 道具合集',
                    'description': 'Dust2 package',
                    'author': 'Tester',
                    'version': '1.0.0',
                    'updated': '2026-12-01',
                    'map': 'dust2',
                    'url': 'http://127.0.0.1:${server.port}/b.cs2pkg',
                  },
                ],
              }),
            );
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.contentLength = indexBytes.length;
            req.response.add(indexBytes);
            await req.response.close();
          });
        });

        final prevBaseUrl = CloudPackageService.kIndexBaseUrl;
        CloudPackageService.kIndexBaseUrl = 'http://127.0.0.1:${server.port}/';
        addTearDown(() async {
          CloudPackageService.kIndexBaseUrl = prevBaseUrl;
          tester.view.reset();
          await tester.runAsync(() async {
            await server.close(force: true);
            if (isar.isOpen) {
              await isar.close(deleteFromDisk: true);
            }
            if (tmpDir.existsSync()) {
              tmpDir.deleteSync(recursive: true);
            }
          });
        });

        Future<void> pumpCloud(Size size, double scale) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1.0;
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: TextScaler.linear(scale),
                  ),
                  child: child!,
                ),
                home: const CloudPackagesScreen(),
              ),
            ),
          );
          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.text('Mirage 道具合集').evaluate().isNotEmpty) break;
          }
        }

        await HttpOverrides.runWithHttpOverrides(() async {
          await pumpCloud(const Size(360, 640), 1.0);
          final prefFinder1x = find.descendant(
            of: find.byType(AppBar),
            matching: find.byType(PreferredSize),
          );
          expect(
            tester.widget<PreferredSize>(prefFinder1x).preferredSize.height,
            48.0,
          );
          final chipBarFinder1x = find
              .ancestor(
                of: find.byType(FilterChip).first,
                matching: find.byType(Container),
              )
              .first;
          expect(tester.getRect(chipBarFinder1x).height, closeTo(50.0, 0.5));
          expect(tester.takeException(), isNull);

          await pumpCloud(const Size(320, 640), 2.0);
          final prefFinder2x = find.descendant(
            of: find.byType(AppBar),
            matching: find.byType(PreferredSize),
          );
          final appBarRect2x = tester.getRect(find.byType(AppBar));
          final prefRect2x = tester.getRect(prefFinder2x);
          final textFieldRect2x = tester.getRect(find.byType(TextField));
          expect(
            tester.widget<PreferredSize>(prefFinder2x).preferredSize.height,
            greaterThan(48.0),
          );
          expect(textFieldRect2x.top, greaterThanOrEqualTo(appBarRect2x.top));
          expect(
              textFieldRect2x.bottom, lessThanOrEqualTo(appBarRect2x.bottom));
          expect(textFieldRect2x.top, greaterThanOrEqualTo(prefRect2x.top));
          expect(textFieldRect2x.bottom, lessThanOrEqualTo(prefRect2x.bottom));

          final chipBarFinder2x = find
              .ancestor(
                of: find.byType(FilterChip).first,
                matching: find.byType(Container),
              )
              .first;
          final chipBarRect2x = tester.getRect(chipBarFinder2x);
          final chipRect2x = tester.getRect(find.byType(FilterChip).first);
          expect(chipBarRect2x.height, greaterThan(50.0));
          expect(chipRect2x.top, greaterThanOrEqualTo(chipBarRect2x.top - 0.5));
          expect(
              chipRect2x.bottom, lessThanOrEqualTo(chipBarRect2x.bottom + 0.5));
          expect(tester.takeException(), isNull);
        }, _DirectHttpOverrides());
      },
    );
  });

  group('Goal R1 同包重复道具去重与防孤儿回归', () {
    test('R1-6: 同包重复 uniqueId 预览按最新 updatedAt 去重且直接传重复预览批导入不重复建行或遗留孤儿步骤媒体',
        () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_goal_r1_dedupe_');
      final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
      final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
      final mediaSrc = File(p.join(stageDir.path, 'media_dup.png'))
        ..writeAsBytesSync(const [1, 2, 3, 4]);
      final dstIsar = await _openTestIsar(dstDir, 'goal_r1_dedupe');
      addTearDown(() async {
        await dstIsar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await dstIsar.writeTxn(() async {
        await dstIsar.gameMaps.put(map);
        await dstIsar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });

      final olderMs = DateTime(2026, 11, 20, 10, 0).millisecondsSinceEpoch;
      final newerMs = DateTime(2026, 11, 20, 12, 0).millisecondsSinceEpoch;
      final latestMs = DateTime(2026, 11, 20, 14, 0).millisecondsSinceEpoch;

      final pkgPath = p.join(rootDir.path, 'dup_unique_id.cs2pkg');
      final encoder = ZipFileEncoder()..create(pkgPath);
      final payloadBytes = utf8.encode(jsonEncode({
        'schemaVersion': lanSyncSchemaVersion,
        'grenades': [
          {
            'uniqueId': 'dup-grenade-u1',
            'mapName': 'Mirage',
            'layerName': 'Default',
            'title': '新版标题',
            'type': GrenadeType.smoke,
            'team': TeamType.t,
            'x': 0.25,
            'y': 0.25,
            'updatedAt': newerMs,
            'steps': [
              {
                'title': '新步骤',
                'description': '新描述',
                'stepIndex': 0,
                'medias': [
                  {
                    'path': 'media/media_dup.png',
                    'type': MediaType.image,
                    'sortOrder': 0,
                  }
                ],
              }
            ],
          },
          {
            'uniqueId': 'dup-grenade-u1',
            'mapName': 'Mirage',
            'layerName': 'Default',
            'title': '旧版标题',
            'type': GrenadeType.smoke,
            'team': TeamType.t,
            'x': 0.25,
            'y': 0.25,
            'updatedAt': olderMs,
            'steps': [
              {
                'title': '旧步骤',
                'description': '旧描述',
                'stepIndex': 0,
                'medias': [],
              }
            ],
          },
        ],
      }));
      encoder.addArchiveFile(
        ArchiveFile('data.json', payloadBytes.length, payloadBytes),
      );
      await encoder.addFile(mediaSrc, 'media/media_dup.png');
      encoder.close();

      final service = DataService(dstIsar);
      final preview = await service.previewPackage(pkgPath);
      expect(preview, isNotNull);
      final mirageItems = preview!.grenadesByMap['Mirage']!;
      expect(mirageItems, hasLength(1));
      expect(mirageItems.first.title, '新版标题');

      final newSummary = await service.importFromPreview(
        preview,
        const {'dup-grenade-u1'},
      );
      expect(newSummary, contains('成功导入：新增 1 个'));
      expect(
        dstIsar.grenades.filter().uniqueIdEqualTo('dup-grenade-u1').countSync(),
        1,
      );
      expect(dstIsar.grenadeSteps.countSync(), 1);
      expect(dstIsar.stepMedias.countSync(), 1);

      // 场景 2：直接向 importFromPreview 传入同目标重复预览批，新在前旧在后仍保留最新且无孤儿记录
      final rawLatest = <String, dynamic>{
        'uniqueId': 'dup-grenade-u1',
        'mapName': 'Mirage',
        'layerName': 'Default',
        'title': '最新覆盖标题',
        'type': GrenadeType.smoke,
        'team': TeamType.t,
        'x': 0.25,
        'y': 0.25,
        'updatedAt': latestMs,
        'steps': [
          {
            'title': '最新步骤',
            'description': '最新描述',
            'stepIndex': 0,
            'medias': [
              {
                'path': 'missing_noop.png',
                'type': MediaType.image,
                'sortOrder': 0,
              }
            ],
          }
        ],
      };
      final rawMiddle = <String, dynamic>{
        'uniqueId': 'dup-grenade-u1',
        'mapName': 'Mirage',
        'layerName': 'Default',
        'title': '次新标题不应反覆盖',
        'type': GrenadeType.smoke,
        'team': TeamType.t,
        'x': 0.25,
        'y': 0.25,
        'updatedAt': newerMs + 1000,
        'steps': [
          {
            'title': '次新步骤',
            'description': '次新描述',
            'stepIndex': 0,
            'medias': [],
          }
        ],
      };
      final directPreview = PackagePreviewResult(
        grenadesByMap: {
          'Mirage': [
            GrenadePreviewItem(
              rawData: rawLatest,
              uniqueId: 'dup-grenade-u1',
              title: '最新覆盖标题',
              type: GrenadeType.smoke,
              mapName: 'Mirage',
              layerName: 'Default',
              status: ImportStatus.update,
              updatedAt: DateTime.fromMillisecondsSinceEpoch(latestMs),
            ),
            GrenadePreviewItem(
              rawData: rawMiddle,
              uniqueId: 'dup-grenade-u1',
              title: '次新标题不应反覆盖',
              type: GrenadeType.smoke,
              mapName: 'Mirage',
              layerName: 'Default',
              status: ImportStatus.update,
              updatedAt: DateTime.fromMillisecondsSinceEpoch(newerMs + 1000),
            ),
          ],
        },
        filePath: pkgPath,
        memoryImages: const {},
      );
      final updateSummary = await service.importFromPreview(
        directPreview,
        const {'dup-grenade-u1'},
      );
      expect(updateSummary, contains('更新 1 个'));
      final savedList = dstIsar.grenades
          .filter()
          .uniqueIdEqualTo('dup-grenade-u1')
          .findAllSync();
      expect(savedList, hasLength(1));
      expect(savedList.first.title, '最新覆盖标题');
      expect(dstIsar.grenadeSteps.countSync(), 1);
      expect(
          dstIsar.grenadeSteps.where().findAllSync().first.description, '最新描述');
      expect(dstIsar.stepMedias.countSync(), 0);
    });
  });

  group('Goal R2 缺失时间戳比较、隐式默认夹清墓碑与延迟墓碑外键对齐回归', () {
    test('R2-2: 同包重复 uniqueId 中缺失 updatedAt 不抬升为当前时间，保留合法较新记录', () async {
      final rootDir = await Directory.systemTemp.createTemp('gh_goal_r2_ts_');
      final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
      final dstIsar = await _openTestIsar(dstDir, 'goal_r2_ts');
      addTearDown(() async {
        await dstIsar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final localMs = DateTime(2026, 11, 10, 10, 0).millisecondsSinceEpoch;
      final incomingMs = DateTime(2026, 11, 15, 10, 0).millisecondsSinceEpoch;
      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      final existing = Grenade(
        title: '本地旧标题',
        type: GrenadeType.smoke,
        team: TeamType.t,
        xRatio: 0.2,
        yRatio: 0.2,
        uniqueId: 'r2-ts-u1',
        created: DateTime.fromMillisecondsSinceEpoch(localMs),
        updated: DateTime.fromMillisecondsSinceEpoch(localMs),
      );
      await dstIsar.writeTxn(() async {
        await dstIsar.gameMaps.put(map);
        await dstIsar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        await dstIsar.grenades.put(existing);
        existing.layer.value = layer;
        await existing.layer.save();
      });

      final pkgPath = p.join(rootDir.path, 'r2_missing_ts.cs2pkg');
      final encoder = ZipFileEncoder()..create(pkgPath);
      final payloadBytes = utf8.encode(jsonEncode({
        'schemaVersion': lanSyncSchemaVersion,
        'grenades': [
          {
            'uniqueId': 'r2-ts-u1',
            'mapName': 'Mirage',
            'layerName': 'Default',
            'title': '无时间戳损坏条目',
            'type': GrenadeType.smoke,
            'team': TeamType.t,
            'x': 0.2,
            'y': 0.2,
            'steps': [],
          },
          {
            'uniqueId': 'r2-ts-u1',
            'mapName': 'Mirage',
            'layerName': 'Default',
            'title': '带合法时间戳新版本',
            'type': GrenadeType.smoke,
            'team': TeamType.t,
            'x': 0.2,
            'y': 0.2,
            'updatedAt': incomingMs,
            'steps': [],
          },
        ],
      }));
      encoder.addArchiveFile(
        ArchiveFile('data.json', payloadBytes.length, payloadBytes),
      );
      encoder.close();

      final service = DataService(dstIsar);
      final preview = await service.previewPackage(pkgPath);
      expect(preview, isNotNull);
      final item = preview!.grenadesByMap['Mirage']!.single;
      expect(item.title, '带合法时间戳新版本');
      expect(item.status, ImportStatus.update);

      final summary = await service.importFromPreview(preview, {'r2-ts-u1'});
      expect(summary, contains('更新 1 个'));
      expect(dstIsar.grenades.getSync(existing.id)!.title, '带合法时间戳新版本');
    });

    test('R2-3: 删除默认收藏夹留有旧墓碑后隐式重建默认夹，单调推高时间并清理旧墓碑', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_goal_r2_def_fav_');
      final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
      final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
      final dstIsar = await _openTestIsar(dstDir, 'goal_r2_def_fav');
      addTearDown(() async {
        await dstIsar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
        SharedPreferences.setMockInitialValues({});
      });

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await dstIsar.writeTxn(() async {
        await dstIsar.gameMaps.put(map);
        await dstIsar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });

      final folderService = FavoriteFolderService(dstIsar);
      final oldDefault = await folderService.getOrCreateDefaultFolder(map.id);
      await folderService.deleteFolder(
        oldDefault.id,
        FavoriteFolderDeleteStrategy.unfavorite,
      );
      final futureDeleteMs =
          DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch;
      final defaultKey =
          normalizeFolderNameKey(FavoriteFolderService.defaultFolderName);
      final tombKey = buildFavoriteFolderTombstoneKey(
        mapName: 'Mirage',
        nameKey: defaultKey,
      );
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          entityKey: tombKey,
          mapName: 'Mirage',
          deletedAt: futureDeleteMs,
          payload: {
            'nameKey': defaultKey,
            'deleteStrategy': FavoriteFolderDeleteStrategy.unfavorite.name,
          },
        ),
      ]);

      final pkgPath = p.join(rootDir.path, 'r2_revive_def_fav.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: stageDir.path,
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'grenades': [
              {
                'uniqueId': 'r2-fav-grenade-1',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': '无夹字段旧包收藏烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'x': 0.3,
                'y': 0.3,
                'isFavorite': true,
                'updatedAt': DateTime.now().millisecondsSinceEpoch,
                'steps': [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeExport,
        ),
      );

      final service = DataService(dstIsar);
      final preview = await service.previewPackage(pkgPath);
      expect(preview, isNotNull);
      await service.importFromPreview(preview!, {'r2-fav-grenade-1'});

      final recreatedDefault =
          dstIsar.favoriteFolders.where().findAllSync().single;
      expect(
        recreatedDefault.updatedAt.millisecondsSinceEpoch,
        greaterThan(futureDeleteMs),
      );
      final remainingTombstones =
          await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.favoriteFolder],
        mapKeys: const ['Mirage'],
      );
      expect(remainingTombstones, isEmpty);
    });

    test('R2-4: 增量同步携带延迟角色标签墓碑与同阵营道具时事务后不残留孤儿 GrenadeTag', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_goal_r2_role_tomb_');
      final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
      final stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
      final dstIsar = await _openTestIsar(dstDir, 'goal_r2_role_tomb');
      addTearDown(() async {
        await dstIsar.close(deleteFromDisk: true);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
        SharedPreferences.setMockInitialValues({});
      });

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await dstIsar.writeTxn(() async {
        await dstIsar.gameMaps.put(map);
        await dstIsar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });
      await TagService(dstIsar).initializeSystemTags(map.id, map.name);
      final roleT = dstIsar.tags
          .filter()
          .mapIdEqualTo(map.id)
          .and()
          .dimensionEqualTo(TagDimension.role)
          .findAllSync()
          .firstWhere((t) => roleTagToTeamType(t) == TeamType.t);

      final nowMs = DateTime.now().millisecondsSinceEpoch + 10000;
      final pkgPath = p.join(rootDir.path, 'r2_role_tombstone.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: stageDir.path,
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.tag,
                'entityKey': roleT.tagUuid,
                'mapName': 'Mirage',
                'deletedAt': nowMs,
                'payload': {'tagUuid': roleT.tagUuid},
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r2-role-g1',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': '无T标同步烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'x': 0.4,
                'y': 0.4,
                'tagUuids': [],
                'updatedAt': nowMs,
                'steps': [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final service = DataService(dstIsar);
      final preview = await service.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(preview, isNotNull);
      await service.importFromPreview(
        preview!,
        {'r2-role-g1'},
        mode: ImportPackageMode.lanSync,
      );

      expect(dstIsar.tags.getSync(roleT.id), isNull);
      expect(
        dstIsar.grenadeTags.filter().tagIdEqualTo(roleT.id).countSync(),
        0,
      );
    });
  });

  group('Goal R4 数据清理、实体淘汰墓碑与预览范围回归', () {
    test('R4-2: MediaCleanupDelegate 删除道具与空爆点分组均生成严格单调递增墓碑', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = await Directory.systemTemp.createTemp('gh_r4_2_cleanup_');
      final isar = await _openTestIsar(tempDir, 'r4_2_cleanup');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final futureUpdatedAt = DateTime.now().add(const Duration(seconds: 90));
      final futureMs = futureUpdatedAt.millisecondsSinceEpoch;
      late GameMap map;
      late MapLayer layer;
      late ImpactGroup orphanGroup;
      late ImpactGroup directDeleteGroup;
      late Grenade g1;

      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        layer.map.value = map;
        await layer.map.save();

        orphanGroup = ImpactGroup(
          name: '孤立未来组',
          type: GrenadeType.smoke,
          impactXRatio: 0.3,
          impactYRatio: 0.3,
          layerId: layer.id,
          updated: futureUpdatedAt,
        );
        directDeleteGroup = ImpactGroup(
          name: '直删未来组',
          type: GrenadeType.flash,
          impactXRatio: 0.5,
          impactYRatio: 0.5,
          layerId: layer.id,
          updated: futureUpdatedAt,
        );
        await isar.impactGroups.putAll([orphanGroup, directDeleteGroup]);

        g1 = Grenade(
          title: '未来烟雾',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
          uniqueId: 'r4-2-g1',
          updated: futureUpdatedAt,
        )..impactGroupId = orphanGroup.id;
        await isar.grenades.put(g1);
        g1.layer.value = layer;
        await g1.layer.save();
      });

      final orphanKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.smoke,
        name: '孤立未来组',
        impactXRatio: 0.3,
        impactYRatio: 0.3,
      );
      final staleTombstoneMs = futureMs + 5000;
      await LanSyncLocalStore().upsertGrenadeTombstones([
        LanSyncGrenadeTombstoneEntry(
          uniqueId: 'r4-2-g1',
          mapName: 'Mirage',
          deletedAt: staleTombstoneMs,
        ),
      ]);
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.impactGroup,
          entityKey: orphanKey,
          mapName: 'Mirage',
          deletedAt: staleTombstoneMs,
        ),
      ]);

      final delegate = MediaCleanupDelegate(isar);
      await delegate.deleteGrenades([g1]);

      final gTombstones = await LanSyncLocalStore().loadGrenadeTombstones();
      expect(gTombstones['r4-2-g1']?.deletedAt, greaterThan(staleTombstoneMs));

      final orphanTombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
        entityKeys: [orphanKey],
        mapKeys: const ['Mirage'],
      );
      expect(
        orphanTombstones.values.single.deletedAt,
        greaterThan(staleTombstoneMs),
      );

      await delegate.deleteImpactGroup(directDeleteGroup);
      final directKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.flash,
        name: '直删未来组',
        impactXRatio: 0.5,
        impactYRatio: 0.5,
      );
      final directTombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
        entityKeys: [directKey],
        mapKeys: const ['Mirage'],
      );
      expect(directTombstones.values.single.deletedAt, greaterThan(futureMs));
    });

    test('R4-5 & R4-7b: 标签UUID淘汰墓碑与导入孤立爆点分组均严格单调递增', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = await Directory.systemTemp.createTemp('gh_r4_5_7b_mono_');
      final isar = await _openTestIsar(tempDir, 'r4_5_7b_mono');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final futureUpdatedAt = DateTime.now().add(const Duration(seconds: 90));
      final futureMs = futureUpdatedAt.millisecondsSinceEpoch;
      final staleMs = futureMs + 4000;

      late GameMap map;
      late MapLayer layer;
      late Tag survivorTag;
      late Tag obsoleteTag;
      late MapArea obsoleteArea;
      late Grenade gBound;
      late Grenade gUnassign;
      late ImpactGroup orphanGroup;
      final survivorUpdatedAt =
          DateTime.fromMillisecondsSinceEpoch(futureMs + 15000);

      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        layer.map.value = map;
        await layer.map.save();

        survivorTag = Tag(
          tagUuid: 'r4-7b-new-uuid',
          name: '合并目标自定义',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: survivorUpdatedAt,
        );
        obsoleteTag = Tag(
          tagUuid: 'r4-7b-old-uuid',
          name: 'A区旧',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: futureUpdatedAt,
        );
        await isar.tags.putAll([survivorTag, obsoleteTag]);

        obsoleteArea = MapArea(
          name: 'A区旧',
          colorValue: 0xFF2196F3,
          strokes: '[]',
          mapId: map.id,
          layerId: layer.id,
          tagId: obsoleteTag.id,
          createdAt: futureUpdatedAt,
          updated: futureUpdatedAt,
        );
        await isar.mapAreas.put(obsoleteArea);

        orphanGroup = ImpactGroup(
          name: '迁移后空组',
          type: GrenadeType.smoke,
          impactXRatio: 0.4,
          impactYRatio: 0.4,
          layerId: layer.id,
          updated: futureUpdatedAt,
        );
        await isar.impactGroups.put(orphanGroup);

        gBound = Grenade(
          title: '待合并关联烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.1,
          yRatio: 0.1,
          uniqueId: 'r4-7b-g1',
          updated: futureUpdatedAt,
        );
        gUnassign = Grenade(
          title: '解绑移除爆点烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.4,
          yRatio: 0.4,
          uniqueId: 'r4-5-g1',
          updated: futureUpdatedAt,
        )
          ..impactXRatio = 0.4
          ..impactYRatio = 0.4
          ..impactGroupId = orphanGroup.id;
        await isar.grenades.putAll([gBound, gUnassign]);
        gBound.layer.value = layer;
        gUnassign.layer.value = layer;
        await gBound.layer.save();
        await gUnassign.layer.save();
        await isar.grenadeTags.put(
          GrenadeTag(grenadeId: gBound.id, tagId: obsoleteTag.id),
        );
      });

      final oldAreaKey = buildAreaTombstoneKey(
        tagUuid: 'r4-7b-old-uuid',
        layerName: 'Default',
      );
      final orphanGroupKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.smoke,
        name: '迁移后空组',
        impactXRatio: 0.4,
        impactYRatio: 0.4,
      );
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'r4-7b-old-uuid',
          mapName: 'Mirage',
          deletedAt: staleMs,
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.area,
          entityKey: oldAreaKey,
          mapName: 'Mirage',
          deletedAt: staleMs,
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.impactGroup,
          entityKey: orphanGroupKey,
          mapName: 'Mirage',
          deletedAt: staleMs,
        ),
      ]);

      final pkgPath = p.join(tempDir.path, 'r4_5_7b.cs2pkg');
      final stageDir = Directory(p.join(tempDir.path, 'stage'))..createSync();
      final incomingMs = futureMs + 10000;
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: stageDir.path,
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'maps': [
              {'mapName': 'Mirage', 'backgroundPath': '', 'iconPath': ''},
            ],
            'tags': [
              {
                'tagUuid': 'r4-7b-old-uuid',
                'mapName': 'Mirage',
                'name': '合并目标自定义',
                'colorValue': 0xFF4CAF50,
                'dimension': TagDimension.custom,
                'isSystem': false,
                'sortOrder': 0,
                'updatedAt': incomingMs,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r4-5-g1',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': '解绑移除爆点烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'x': 0.4,
                'y': 0.4,
                'impactX': null,
                'impactY': null,
                'tagUuids': ['r4-7b-old-uuid'],
                'updatedAt': incomingMs,
                'steps': [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(preview, isNotNull);
      await dataService.importFromPreview(
        preview!,
        {'r4-5-g1'},
        mode: ImportPackageMode.lanSync,
      );

      final oldTagTomb = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.tag],
        entityKeys: const ['r4-7b-old-uuid'],
        mapKeys: const ['Mirage'],
      );
      expect(
        oldTagTomb.values.single.deletedAt,
        greaterThan(survivorUpdatedAt.millisecondsSinceEpoch),
      );

      final oldAreaTomb = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.area],
        entityKeys: [oldAreaKey],
        mapKeys: const ['Mirage'],
      );
      expect(
        oldAreaTomb.values.single.deletedAt,
        greaterThan(survivorUpdatedAt.millisecondsSinceEpoch),
      );

      final orphanGroupTomb = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
        entityKeys: [orphanGroupKey],
        mapKeys: const ['Mirage'],
      );
      expect(orphanGroupTomb.values.single.deletedAt, greaterThan(staleMs));
    });

    testWidgets(
      'R4-8: ImportPreviewScreen 有道具地图筛选为空时不误显其他地图的元数据变更卡片',
      timeout: const Timeout(Duration(seconds: 20)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        late Directory rootDir;
        late String pkgPath;
        late Isar isar;
        await tester.runAsync(() async {
          rootDir = await Directory.systemTemp.createTemp('gh_r4_8_preview_');
          final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
          pkgPath = p.join(rootDir.path, 'r4_8_multi.cs2pkg');
          isar = await _openTestIsar(dbDir, 'r4_8_preview');
          final mirage = GameMap(name: 'Mirage', backgroundPath: '');
          final inferno = GameMap(name: 'Inferno', backgroundPath: '');
          final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.putAll([mirage, inferno]);
            await isar.mapLayers.putAll([layerA, layerB]);
            mirage.layers.add(layerA);
            inferno.layers.add(layerB);
            await mirage.layers.save();
            await inferno.layers.save();
          });

          final stageDir = Directory(p.join(rootDir.path, 'stage'))
            ..createSync();
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          await packageFilesInIsolate(
            PackageParams(
              exportDirPath: stageDir.path,
              zipPath: pkgPath,
              jsonData: jsonEncode({
                'schemaVersion': lanSyncSchemaVersion,
                'packageType': packageTypeLanSync,
                'maps': [
                  {'mapName': 'Mirage', 'backgroundPath': '', 'iconPath': ''},
                  {'mapName': 'Inferno', 'backgroundPath': '', 'iconPath': ''},
                ],
                'tags': [
                  {
                    'tagUuid': 'r4-8-inferno-tag',
                    'mapName': 'Inferno',
                    'name': '香蕉道元数据标签',
                    'colorValue': 0xFF4CAF50,
                    'dimension': TagDimension.custom,
                    'isSystem': false,
                    'sortOrder': 0,
                    'updatedAt': nowMs,
                  },
                ],
                'grenades': [
                  {
                    'uniqueId': 'r4-8-mirage-g1',
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'title': 'Mirage 唯一烟',
                    'type': GrenadeType.smoke,
                    'team': TeamType.t,
                    'x': 0.2,
                    'y': 0.3,
                    'updatedAt': nowMs,
                    'steps': [],
                  },
                ],
              }),
              filesToCopy: const [],
              schemaVersion: lanSyncSchemaVersion,
              packageType: packageTypeLanSync,
            ),
          );
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await rootDir.exists()) await rootDir.delete(recursive: true);
          });
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: ImportPreviewScreen(
                filePath: pkgPath,
                importMode: ImportPackageMode.lanSync,
                requireTrustedPackage: true,
              ),
            ),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('Mirage').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();

        // 1) 进入 Mirage 并按闪光筛选为空时，本图无元数据变更，应显示"无匹配的道具"而非"元数据变更"
        await tester.tap(find.text('Mirage'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('闪光'));
        await tester.tap(find.text('闪光'));
        await tester.pumpAndSettle();
        expect(find.text('无匹配的道具'), findsOneWidget);
        expect(find.text('元数据变更'), findsNothing);

        // 2) 返回后进入 Inferno（无道具且存在本图元数据变更），应显示"元数据变更"卡片
        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Inferno'));
        await tester.pumpAndSettle();
        expect(find.text('元数据变更'), findsOneWidget);
      },
    );
  });

  group('Goal R5 标签合并旧 UUID 区域墓碑时间戳回归', () {
    test(
      'R5-4: 合并同名旧标签时，为旧UUID生成的标签墓碑 deletedAt 严格大于保留楼层区域的 updatedAt',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir = await Directory.systemTemp.createTemp('gh_r5_4_merge_');
        final isar = await _openTestIsar(tempDir, 'r5_4_merge');
        addTearDown(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        final baseAt = DateTime.now().add(const Duration(seconds: 20));
        final survivorUpdatedAt = DateTime.fromMillisecondsSinceEpoch(
          baseAt.millisecondsSinceEpoch + 10000,
        );
        final keptAreaFutureAt = DateTime.fromMillisecondsSinceEpoch(
          baseAt.millisecondsSinceEpoch + 30000,
        );

        late GameMap map;
        late MapLayer layerDefault;
        late MapLayer layerLower;
        late Tag survivorTag;
        late Tag obsoleteTag;
        await isar.writeTxn(() async {
          map = GameMap(name: 'Mirage', backgroundPath: '');
          layerDefault = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          layerLower = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
          await isar.gameMaps.put(map);
          await isar.mapLayers.putAll([layerDefault, layerLower]);
          map.layers.addAll([layerDefault, layerLower]);
          await map.layers.save();
          layerDefault.map.value = map;
          layerLower.map.value = map;
          await layerDefault.map.save();
          await layerLower.map.save();

          survivorTag = Tag(
            tagUuid: 'r5-4-survivor-uuid',
            name: '合并保留区域名',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            mapId: map.id,
            updated: survivorUpdatedAt,
          );
          obsoleteTag = Tag(
            tagUuid: 'r5-4-obsolete-uuid',
            name: '旧名称待合并',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.area,
            mapId: map.id,
            updated: baseAt,
          );
          await isar.tags.putAll([survivorTag, obsoleteTag]);
          await isar.mapAreas.putAll([
            // 目标保留标签已有 Default 楼层区域；Lower 楼层将由旧标签迁移并保留
            MapArea(
              name: '合并保留区域名',
              colorValue: 0xFF4CAF50,
              strokes: '[]',
              mapId: map.id,
              layerId: layerDefault.id,
              tagId: survivorTag.id,
              createdAt: survivorUpdatedAt,
              updated: survivorUpdatedAt,
            ),
            MapArea(
              name: '旧名称待合并',
              colorValue: 0xFF2196F3,
              strokes: '[]',
              mapId: map.id,
              layerId: layerDefault.id,
              tagId: obsoleteTag.id,
              createdAt: baseAt,
              updated: baseAt,
            ),
            MapArea(
              name: '旧名称待合并',
              colorValue: 0xFF2196F3,
              strokes: '[]',
              mapId: map.id,
              layerId: layerLower.id,
              tagId: obsoleteTag.id,
              createdAt: keptAreaFutureAt,
              updated: keptAreaFutureAt,
            ),
          ]);
        });

        final pkgPath = p.join(tempDir.path, 'r5_4_merge.cs2pkg');
        final stageDir = Directory(p.join(tempDir.path, 'stage'))..createSync();
        final incomingMs = baseAt.millisecondsSinceEpoch + 5000;
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: stageDir.path,
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'maps': [
                {'mapName': 'Mirage', 'backgroundPath': '', 'iconPath': ''},
              ],
              'tags': [
                {
                  'tagUuid': 'r5-4-obsolete-uuid',
                  'mapName': 'Mirage',
                  'name': '合并保留区域名',
                  'colorValue': 0xFF4CAF50,
                  'dimension': TagDimension.area,
                  'isSystem': false,
                  'sortOrder': 0,
                  'updatedAt': incomingMs,
                },
              ],
              'grenades': const [],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );

        final dataService = DataService(isar);
        final preview = await dataService.previewPackage(
          pkgPath,
          mode: ImportPackageMode.lanSync,
          requireTrustedPackage: true,
        );
        await dataService.importFromPreview(
          preview!,
          const <String>{},
          mode: ImportPackageMode.lanSync,
        );

        final tombs = await LanSyncLocalStore().loadEntityTombstones(
          entityTypes: const [LanSyncEntityTombstoneType.tag],
          entityKeys: const ['r5-4-obsolete-uuid'],
          mapKeys: const ['Mirage'],
        );
        expect(tombs.length, 1);
        expect(
          tombs.values.single.deletedAt,
          greaterThan(keptAreaFutureAt.millisecondsSinceEpoch),
        );
      },
    );
  });

  group('Goal R6 导入大小写归一与云端包取消态回归', () {
    test(
      'R6-1: 导入大写 tagUuid 标签匹配本地小写同 UUID 标签不触发误夺舍和自杀墓碑',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir = await Directory.systemTemp.createTemp('gh_r6_1_case_');
        final isar = await _openTestIsar(tempDir, 'r6_1_case');
        addTearDown(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        final oldAt = DateTime(2026, 12, 1, 10, 0);
        final incomingMs = oldAt.millisecondsSinceEpoch + 60000;
        late GameMap map;
        late MapLayer layer;
        late Tag localTag;
        await isar.writeTxn(() async {
          map = GameMap(name: 'Mirage', backgroundPath: '');
          layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          layer.map.value = map;
          await layer.map.save();
          localTag = Tag(
            tagUuid: 'abc-123',
            name: 'Mid',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.custom,
            mapId: map.id,
            updated: oldAt,
          );
          await isar.tags.put(localTag);
        });

        final pkgPath = p.join(tempDir.path, 'r6_1_upper_uuid.cs2pkg');
        final stageDir = Directory(p.join(tempDir.path, 'stage'))..createSync();
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: stageDir.path,
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'maps': [
                {'mapName': 'Mirage', 'backgroundPath': '', 'iconPath': ''},
              ],
              'tags': [
                {
                  'tagUuid': 'ABC-123',
                  'mapName': 'Mirage',
                  'name': 'Mid-New',
                  'colorValue': 0xFF4CAF50,
                  'dimension': TagDimension.custom,
                  'isSystem': false,
                  'sortOrder': 0,
                  'updatedAt': incomingMs,
                },
              ],
              'grenades': [
                {
                  'uniqueId': 'r6-1-smoke',
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'title': 'R6大小写标签烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'x': 0.5,
                  'y': 0.5,
                  'updatedAt': incomingMs,
                  'tagUuids': ['ABC-123'],
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );

        final dataService = DataService(isar);
        final preview = await dataService.previewPackage(
          pkgPath,
          mode: ImportPackageMode.lanSync,
          requireTrustedPackage: true,
        );
        expect(preview, isNotNull);

        final conflicts = await dataService.collectTagConflicts(
          preview!,
          const {'r6-1-smoke'},
          mode: ImportPackageMode.lanSync,
        );
        expect(conflicts.tagConflicts, isEmpty);

        await dataService.importFromPreview(
          preview,
          const {'r6-1-smoke'},
          mode: ImportPackageMode.lanSync,
        );

        final allTags = await isar.tags.where().findAll();
        expect(allTags.length, 1);
        expect(allTags.single.id, localTag.id);
        expect(allTags.single.name, 'Mid-New');

        final importedGrenade = await isar.grenades
            .filter()
            .uniqueIdEqualTo('r6-1-smoke')
            .findFirst();
        expect(importedGrenade, isNotNull);
        final links = await isar.grenadeTags
            .filter()
            .grenadeIdEqualTo(importedGrenade!.id)
            .findAll();
        expect(links.map((e) => e.tagId), [localTag.id]);

        final selfTombstones = await LanSyncLocalStore().loadEntityTombstones(
          entityTypes: const [LanSyncEntityTombstoneType.tag],
          entityKeys: const ['abc-123'],
          mapKeys: const ['Mirage'],
        );
        expect(selfTombstones, isEmpty);
      },
    );

    testWidgets(
      'R6-4: CloudPackagesScreen 下载完成进入预览时立即移除取消按钮并屏蔽误触取消',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late Directory rootDir;
        late Directory dbDir;
        late Directory tmpDir;
        late Directory stageDir;
        late Isar isar;
        late List<int> pkgBytes;
        await tester.runAsync(() async {
          rootDir = await Directory.systemTemp.createTemp('gh_r6_4_cloud_');
          dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
          tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
          stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
          isar = await _openTestIsar(dbDir, 'r6_4_cloud');
          final pkgPath = p.join(rootDir.path, 'r6_4.cs2pkg');
          await packageFilesInIsolate(
            PackageParams(
              exportDirPath: stageDir.path,
              zipPath: pkgPath,
              jsonData: jsonEncode({
                'schemaVersion': exportSchemaVersion,
                'packageType': packageTypeExport,
                'grenades': [
                  {
                    'uniqueId': 'r6-4-g1',
                    'title': 'R6云包烟',
                    'type': GrenadeType.smoke,
                    'team': TeamType.t,
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'x': 0.5,
                    'y': 0.5,
                    'steps': const [],
                  },
                ],
              }),
              filesToCopy: const [],
              schemaVersion: exportSchemaVersion,
              packageType: packageTypeExport,
            ),
          );
          pkgBytes = await File(pkgPath).readAsBytes();
        });
        _mockTempPathProvider(tmpDir);
        final prevBaseUrl = CloudPackageService.kIndexBaseUrl;
        addTearDown(() async {
          CloudPackageService.kIndexBaseUrl = prevBaseUrl;
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await rootDir.exists()) await rootDir.delete(recursive: true);
          });
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          final dlGate = Completer<void>();
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          try {
            server!.listen((req) async {
              if (req.uri.path == '/index.json') {
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({
                  'updated': '2026-12-03',
                  'packages': [
                    {
                      'id': 'r6_pkg',
                      'name': 'R6测试包',
                      'description': 'desc',
                      'author': 'tester',
                      'map': 'Mirage',
                      'version': '1.0.0',
                      'updated': '2026-12-03',
                      'url': 'http://127.0.0.1:${server.port}/r6_pkg.cs2pkg',
                    },
                  ],
                }));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/r6_pkg.cs2pkg') {
                await dlGate.future;
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentLength = pkgBytes.length;
                req.response.add(pkgBytes);
                await req.response.close();
                return;
              }
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
            });

            CloudPackageService.kIndexBaseUrl =
                'http://127.0.0.1:${server.port}/';
            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isar)],
                child: const MaterialApp(home: CloudPackagesScreen()),
              ),
            );
            for (var i = 0; i < 40; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)),
              );
              await tester.pump(const Duration(milliseconds: 40));
              if (find.byIcon(Icons.download).evaluate().isNotEmpty) break;
            }
            await tester.tap(find.byIcon(Icons.download).first);
            await tester.pump();
            expect(find.byIcon(Icons.close), findsOneWidget);

            dlGate.complete();
            for (var i = 0; i < 80; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)),
              );
              await tester.pump(const Duration(milliseconds: 40));
              if (find.byType(ImportPreviewScreen).evaluate().isNotEmpty &&
                  find.byType(CircularProgressIndicator).evaluate().isEmpty) {
                break;
              }
            }
            expect(find.byType(ImportPreviewScreen), findsOneWidget);
            // 预览已推入，底层 CloudPackagesScreen 卡片中的下载取消图标已清除
            expect(
              find.descendant(
                of: find.byType(CloudPackagesScreen, skipOffstage: false),
                matching: find.byIcon(Icons.close, skipOffstage: false),
                skipOffstage: false,
              ),
              findsNothing,
            );
            expect(find.text('已取消下载'), findsNothing);

            Navigator.of(tester.element(find.byType(ImportPreviewScreen)))
                .pop();
            for (var i = 0; i < 40; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)),
              );
              await tester.pump(const Duration(milliseconds: 40));
              if (find.byType(ImportPreviewScreen).evaluate().isEmpty) break;
            }
            for (var i = 0; i < 6; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)),
              );
              await tester.pump();
            }
            expect(find.byType(ImportPreviewScreen), findsNothing);
            expect(find.text('已取消下载'), findsNothing);
          } finally {
            await tester.runAsync(() async {
              await server?.close(force: true);
            });
          }
        }, _DirectHttpOverrides());
      },
    );
  });

  group('Goal R7 同步摘要与预览计数大小写归一回归', () {
    test(
      'R7-1: 同步摘要与重复导入对 tagUuid/tagUuids 做大小写归一，异构大小写标签收敛为跳过',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            await Directory.systemTemp.createTemp('gh_r7_1_digest_');
        final isar = await _openTestIsar(tempDir, 'r7_1_digest');
        addTearDown(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        expect(
          digestJsonValue(
            normalizePayloadForSyncDigest({
              'tagUuid': 'AbC-123',
              'tagUuids': ['ZZZ-2', 'aaa-1'],
            }),
          ),
          digestJsonValue(
            normalizePayloadForSyncDigest({
              'tagUuid': 'abc-123',
              'tagUuids': ['AAA-1', 'zzz-2'],
            }),
          ),
        );

        final t0 = DateTime(2026, 12, 2, 12, 0);
        late GameMap map;
        late MapLayer layer;
        late Tag localTag;
        late Grenade localGrenade;
        await isar.writeTxn(() async {
          map = GameMap(name: 'Mirage', backgroundPath: '');
          layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          layer.map.value = map;
          await layer.map.save();
          localTag = Tag(
            tagUuid: 'r7-case-uuid',
            name: 'A点',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.custom,
            mapId: map.id,
            updated: t0,
          );
          await isar.tags.put(localTag);
          localGrenade = Grenade(
            uniqueId: 'r7-1-grenade',
            title: 'R7同内容大小写烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.5,
            yRatio: 0.5,
            created: t0,
            updated: t0,
          );
          await isar.grenades.put(localGrenade);
          localGrenade.layer.value = layer;
          await localGrenade.layer.save();
          await isar.grenadeTags.put(
            GrenadeTag(grenadeId: localGrenade.id, tagId: localTag.id),
          );
        });

        final bundle = await LanSyncPackageBuilder(
          isar,
          PackageExportEngine(isar),
        ).buildLanSyncBundle([localGrenade]);
        final exportedGrenade =
            Map<String, dynamic>.from(bundle.grenades.single)
              ..['tagUuids'] = const ['R7-CASE-UUID'];
        final exportedTag = Map<String, dynamic>.from(bundle.tags.single)
          ..['tagUuid'] = 'R7-CASE-UUID';

        final pkgPath = p.join(tempDir.path, 'r7_1_same_content.cs2pkg');
        final stageDir = Directory(p.join(tempDir.path, 'stage'))..createSync();
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: stageDir.path,
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'maps': bundle.maps,
              'tags': [exportedTag],
              'grenades': [exportedGrenade],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );

        final preview = await DataService(isar).previewPackage(
          pkgPath,
          mode: ImportPackageMode.lanSync,
          requireTrustedPackage: true,
        );
        expect(preview, isNotNull);
        expect(preview!.metadataChangeCount, 0);
        final item = preview.grenadesByMap['Mirage']!.single;
        expect(item.status, ImportStatus.skip);
      },
    );

    test(
      'R7-2: 跨图大小写占用标签预览不虚报变更，且 upsertAreasForImport 裸键小写决议生效',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            await Directory.systemTemp.createTemp('gh_r7_2_preview_');
        final isar = await _openTestIsar(tempDir, 'r7_2_preview');
        addTearDown(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        final t0 = DateTime(2026, 12, 2, 10, 0);
        final t1Ms = t0.millisecondsSinceEpoch + 30000;
        late GameMap mapA;
        late GameMap mapB;
        late MapLayer layerB;
        late Tag areaTagB;
        await isar.writeTxn(() async {
          mapA = GameMap(name: 'Mirage', backgroundPath: '');
          mapB = GameMap(name: 'Dust2', backgroundPath: '');
          await isar.gameMaps.putAll([mapA, mapB]);
          layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.mapLayers.put(layerB);
          mapB.layers.add(layerB);
          await mapB.layers.save();
          layerB.map.value = mapB;
          await layerB.map.save();
          await isar.tags.putAll([
            Tag(
              tagUuid: 'r7-shared-uuid',
              name: '独占A',
              colorValue: 0xFF4CAF50,
              dimension: TagDimension.custom,
              mapId: mapA.id,
              updated: t0,
            ),
            Tag(
              tagUuid: 'r7-local-b',
              name: 'B点默认',
              colorValue: 0xFF2196F3,
              dimension: TagDimension.custom,
              mapId: mapB.id,
              updated: t0,
            ),
            areaTagB = Tag(
              tagUuid: 'r7-area-uuid',
              name: '中路区域',
              colorValue: 0xFFFF9800,
              dimension: TagDimension.area,
              mapId: mapB.id,
              updated: t0,
            ),
          ]);
          await isar.mapAreas.put(
            MapArea(
              name: '中路区域',
              colorValue: 0xFFFF9800,
              strokes:
                  '[{"isShape":true,"points":[[0.1,0.1],[0.2,0.1],[0.2,0.2]]}]',
              mapId: mapB.id,
              layerId: layerB.id,
              tagId: areaTagB.id,
              createdAt: t0,
              updated: t0,
            ),
          );
        });

        final pkgPath = p.join(tempDir.path, 'r7_2_cross_map.cs2pkg');
        final stageDir = Directory(p.join(tempDir.path, 'stage'))..createSync();
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: stageDir.path,
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'maps': [
                {'mapName': 'Dust2', 'backgroundPath': '', 'iconPath': ''},
              ],
              'tags': [
                {
                  'tagUuid': 'R7-SHARED-UUID',
                  'mapName': 'Dust2',
                  'name': 'B点默认',
                  'colorValue': 0xFF2196F3,
                  'dimension': TagDimension.custom,
                  'isSystem': false,
                  'sortOrder': 0,
                  'updatedAt': t1Ms,
                },
              ],
              'grenades': const [],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );

        final preview = await DataService(isar).previewPackage(
          pkgPath,
          mode: ImportPackageMode.lanSync,
          requireTrustedPackage: true,
        );
        expect(preview, isNotNull);
        expect(preview!.metadataChangeCount, 0);

        final areaPreview = PackagePreviewResult(
          filePath: '',
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
          grenadesByMap: const {},
          memoryImages: const {},
          areas: [
            PackageAreaData(
              mapName: 'Dust2',
              tagUuid: 'R7-AREA-UUID',
              name: '中路区域',
              colorValue: 0xFFFF9800,
              layerName: 'Default',
              strokes:
                  '[{"isShape":true,"points":[[0.5,0.5],[0.7,0.5],[0.7,0.7]]}]',
              createdAt: t0.millisecondsSinceEpoch,
              updatedAt: t1Ms,
            ),
          ],
        );
        final upserter = PackageImportEntityUpserter(isar);
        await upserter.upsertAreasForImport(
          areaPreview,
          const {'R7-AREA-UUID'},
          tagIdByUuid: {
            scopedTagUuidKey('Dust2', 'R7-AREA-UUID'): areaTagB.id,
          },
          areaResolutions: const {
            'r7-area-uuid': ImportAreaConflictResolution.keepLocal,
          },
        );
        final keptArea =
            await isar.mapAreas.filter().tagIdEqualTo(areaTagB.id).findFirst();
        expect(keptArea, isNotNull);
        expect(keptArea!.strokes, contains('0.1'));
      },
    );
  });

  group('Goal R8 区域候选择优一致与同包收藏夹道具同删墓碑回归', () {
    test(
      'R8-1: upsertAreasForImport 在同时间戳异 UUID 别名区域并存时优先保留正主标签区域',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir = await Directory.systemTemp.createTemp('gh_r8_1_area_');
        final isar = await _openTestIsar(tempDir, 'r8_1_area');
        addTearDown(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        const sLocal =
            '[{"isShape":true,"points":[[0.1,0.1],[0.2,0.1],[0.2,0.2]]}]';
        const sOther =
            '[{"isShape":true,"points":[[0.6,0.6],[0.8,0.6],[0.8,0.8]]}]';
        final t0 = DateTime(2026, 12, 1, 10, 0);
        final t1Ms = t0.millisecondsSinceEpoch + 60000;
        late GameMap map;
        late MapLayer layer;
        late Tag mainTag;
        await isar.writeTxn(() async {
          map = GameMap(name: 'Mirage', backgroundPath: '');
          layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          layer.map.value = map;
          await layer.map.save();
          mainTag = Tag(
            tagUuid: 'uuid-main',
            name: 'A点',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.area,
            mapId: map.id,
            updated: t0,
          );
          await isar.tags.put(mainTag);
          await isar.mapAreas.put(
            MapArea(
              name: 'A点',
              colorValue: 0xFF4CAF50,
              strokes: sLocal,
              mapId: map.id,
              layerId: layer.id,
              tagId: mainTag.id,
              createdAt: t0,
              updated: t0,
            ),
          );
        });

        final areaPreview = PackagePreviewResult(
          filePath: '',
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
          grenadesByMap: const {},
          memoryImages: const {},
          areas: [
            PackageAreaData(
              mapName: 'Mirage',
              tagUuid: 'UUID-MAIN',
              name: 'A点',
              colorValue: 0xFF4CAF50,
              layerName: 'Default',
              strokes: sLocal,
              createdAt: t0.millisecondsSinceEpoch,
              updatedAt: t1Ms,
            ),
            PackageAreaData(
              mapName: 'Mirage',
              tagUuid: 'uuid-alias',
              name: 'A点',
              colorValue: 0xFF4CAF50,
              layerName: 'Default',
              strokes: sOther,
              createdAt: t0.millisecondsSinceEpoch,
              updatedAt: t1Ms,
            ),
          ],
        );

        await PackageImportEntityUpserter(isar).upsertAreasForImport(
          areaPreview,
          const {'UUID-MAIN', 'uuid-alias'},
          tagIdByUuid: {
            scopedTagUuidKey('Mirage', 'UUID-MAIN'): mainTag.id,
            scopedTagUuidKey('Mirage', 'uuid-alias'): mainTag.id,
          },
          areaResolutions: const {},
        );

        final savedArea =
            await isar.mapAreas.filter().tagIdEqualTo(mainTag.id).findFirst();
        expect(savedArea, isNotNull);
        expect(savedArea!.strokes, contains('0.1'));
        expect(savedArea.strokes, isNot(contains('0.8')));
      },
    );

    test(
      'R8-2: LAN 同包同时携带默认收藏夹删除墓碑与夹内道具删除墓碑时正常删除且不复活默认收藏夹',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir = await Directory.systemTemp.createTemp('gh_r8_2_fav_');
        final isar = await _openTestIsar(tempDir, 'r8_2_fav');
        addTearDown(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        final t1000 = DateTime.fromMillisecondsSinceEpoch(1000000);
        final t2000Ms = 1001000;
        final t2500 = DateTime.fromMillisecondsSinceEpoch(1001500);
        final t3000Ms = 1002000;
        late GameMap map;
        late MapLayer layer;
        late FavoriteFolder defaultFolder;
        late Grenade grenade;
        await isar.writeTxn(() async {
          map = GameMap(name: 'Mirage', backgroundPath: '');
          layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          layer.map.value = map;
          await layer.map.save();
          defaultFolder = FavoriteFolder(
            mapId: map.id,
            name: FavoriteFolderService.defaultFolderName,
            nameKey: FavoriteFolderService.defaultFolderName,
            sortOrder: 0,
            created: t1000,
            updated: t1000,
          );
          await isar.favoriteFolders.put(defaultFolder);
          grenade = Grenade(
            uniqueId: 'r8-2-grenade',
            title: 'R8同删收藏烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            isFavorite: true,
            favoriteFolderId: defaultFolder.id,
            xRatio: 0.4,
            yRatio: 0.4,
            created: t1000,
            updated: t2500,
          );
          await isar.grenades.put(grenade);
          grenade.layer.value = layer;
          await grenade.layer.save();
        });

        final pkgPath = p.join(tempDir.path, 'r8_2_tomb_pair.cs2pkg');
        final stageDir = Directory(p.join(tempDir.path, 'stage'))..createSync();
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: stageDir.path,
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'maps': [
                {'mapName': 'Mirage', 'backgroundPath': '', 'iconPath': ''},
              ],
              'grenades': const [],
              'grenadeTombstones': [
                {
                  'uniqueId': 'r8-2-grenade',
                  'mapName': 'Mirage',
                  'deletedAt': t3000Ms,
                },
              ],
              'entityTombstones': [
                {
                  'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                  'entityKey': FavoriteFolderService.defaultFolderName,
                  'mapName': 'Mirage',
                  'deletedAt': t2000Ms,
                  'payload': {
                    'nameKey': FavoriteFolderService.defaultFolderName,
                    'folderName': FavoriteFolderService.defaultFolderName,
                    'deleteStrategy':
                        FavoriteFolderDeleteStrategy.unfavorite.name,
                  },
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );

        final dataService = DataService(isar);
        final preview = await dataService.previewPackage(
          pkgPath,
          mode: ImportPackageMode.lanSync,
          requireTrustedPackage: true,
        );
        expect(preview, isNotNull);

        final notice = await dataService.collectImportConflictNotice(
          preview!,
          const <String>{},
          mode: ImportPackageMode.lanSync,
        );
        expect(notice.newerLocalFavoriteFolderDeletes, isEmpty);

        await dataService.importFromPreview(
          preview,
          const <String>{},
          mode: ImportPackageMode.lanSync,
        );

        expect(await isar.grenades.where().findAll(), isEmpty);
        expect(await isar.favoriteFolders.where().findAll(), isEmpty);
      },
    );
  });

  group('Goal R10 系统区域防复活黑名单同步一致性回归', () {
    test(
      'R10-1a: 墓碑删除系统区域标签成对写入 deletedBuiltinAreaKeys，重建该系统标签后内置区域不再凭空复活',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir = await Directory.systemTemp.createTemp('gh_r10_1a_');
        final isar = await _openTestIsar(tempDir, 'r10_1a');
        addTearDown(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        late GameMap map;
        late MapLayer defaultLayer;
        await isar.writeTxn(() async {
          map = GameMap(name: 'Mirage', backgroundPath: '');
          defaultLayer = MapLayer(
            name: 'Default',
            assetPath: 'assets/maps/mirage.png',
            sortOrder: 0,
          );
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(defaultLayer);
          map.layers.add(defaultLayer);
          await map.layers.save();
          defaultLayer.map.value = map;
          await defaultLayer.map.save();
        });
        await TagService(isar).initializeSystemTags(map.id, map.name);

        final systemAreaTags = (await isar.tags
                .filter()
                .mapIdEqualTo(map.id)
                .and()
                .dimensionEqualTo(TagDimension.area)
                .and()
                .isSystemEqualTo(true)
                .findAll())
            .toList(growable: false);
        expect(systemAreaTags, isNotEmpty);
        final targetTag = systemAreaTags.first;
        final targetUuid = targetTag.tagUuid.trim().toLowerCase();
        final targetAreas = await isar.mapAreas
            .filter()
            .mapIdEqualTo(map.id)
            .and()
            .tagIdEqualTo(targetTag.id)
            .findAll();
        expect(targetAreas, isNotEmpty);
        final tTombMs = DateTime.now().millisecondsSinceEpoch + 10000;
        final tRebuildMs = tTombMs + 20000;

        // 1) 导入携带系统区域标签与同图层区域墓碑的可信 LAN 同步包
        final pkgTombPath = p.join(tempDir.path, 'r10_tomb.cs2pkg');
        final stageDir = Directory(p.join(tempDir.path, 'stage1'))
          ..createSync();
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: stageDir.path,
            zipPath: pkgTombPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'maps': [
                {'mapName': 'Mirage', 'backgroundPath': '', 'iconPath': ''},
              ],
              'grenades': const [],
              'entityTombstones': [
                {
                  'entityType': LanSyncEntityTombstoneType.tag,
                  'entityKey': targetUuid,
                  'mapName': 'Mirage',
                  'deletedAt': tTombMs,
                  'payload': {
                    'tagUuid': targetUuid,
                    'tagName': targetTag.name,
                    'dimension': TagDimension.area,
                    'deleteRelatedAreas': true,
                  },
                },
                {
                  'entityType': LanSyncEntityTombstoneType.area,
                  'entityKey': '$targetUuid|default',
                  'mapName': 'Mirage',
                  'deletedAt': tTombMs,
                  'payload': {
                    'tagUuid': targetUuid,
                    'tagName': targetTag.name,
                    'layerName': 'Default',
                  },
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
        final ds = DataService(isar);
        final preview1 = await ds.previewPackage(
          pkgTombPath,
          mode: ImportPackageMode.lanSync,
          requireTrustedPackage: true,
        );
        await ds.importFromPreview(
          preview1!,
          const <String>{},
          mode: ImportPackageMode.lanSync,
        );

        final deletedAreaKeys =
            await SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(map.id);
        expect(deletedAreaKeys, contains('$targetUuid|default'));

        // 2) 另一端（无该区域几何）推送更新时间戳的系统标签重建它
        final pkgRebuildPath = p.join(tempDir.path, 'r10_rebuild.cs2pkg');
        final stageDir2 = Directory(p.join(tempDir.path, 'stage2'))
          ..createSync();
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: stageDir2.path,
            zipPath: pkgRebuildPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'maps': [
                {'mapName': 'Mirage', 'backgroundPath': '', 'iconPath': ''},
              ],
              'tags': [
                {
                  'tagUuid': targetUuid,
                  'mapName': 'Mirage',
                  'name': targetTag.name,
                  'colorValue': targetTag.colorValue,
                  'dimension': TagDimension.area,
                  'isSystem': true,
                  'sortOrder': targetTag.sortOrder,
                  'updatedAt': tRebuildMs,
                },
              ],
              'grenades': const [],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
        final preview2 = await ds.previewPackage(
          pkgRebuildPath,
          mode: ImportPackageMode.lanSync,
          requireTrustedPackage: true,
        );
        await ds.importFromPreview(
          preview2!,
          const <String>{},
          mode: ImportPackageMode.lanSync,
        );
        await TagService(isar).initializeSystemTags(map.id, map.name);

        final restoredTag = await isar.tags
            .filter()
            .mapIdEqualTo(map.id)
            .and()
            .tagUuidEqualTo(targetUuid, caseSensitive: false)
            .findFirst();
        expect(restoredTag, isNotNull);
        final revivedAreas = await isar.mapAreas
            .filter()
            .mapIdEqualTo(map.id)
            .and()
            .tagIdEqualTo(restoredTag!.id)
            .findAll();
        expect(revivedAreas, isEmpty);
      },
    );

    testWidgets(
      'R12-2 CloudPackagesScreen 与 ImportScreen 快速退场重入发起下载时旧页面 dispose 不误杀新实例在途下载',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late Directory rootDir;
        late Directory dbDir;
        late Directory tmpDir;
        late Directory stageDir;
        late Isar isar;
        late List<int> pkgBytes;
        await tester.runAsync(() async {
          rootDir = await Directory.systemTemp.createTemp('gh_r12_2_dl_');
          dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
          tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
          stageDir = Directory(p.join(rootDir.path, 'stage'))..createSync();
          isar = await _openTestIsar(dbDir, 'r12_2_dl');
          final pkgPath = p.join(rootDir.path, 'r12_2.cs2pkg');
          await packageFilesInIsolate(
            PackageParams(
              exportDirPath: stageDir.path,
              zipPath: pkgPath,
              jsonData: jsonEncode({
                'schemaVersion': exportSchemaVersion,
                'packageType': packageTypeExport,
                'grenades': [
                  {
                    'uniqueId': 'r12-2-g1',
                    'title': 'R12云端重入烟',
                    'type': GrenadeType.smoke,
                    'team': TeamType.t,
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'x': 0.5,
                    'y': 0.5,
                    'steps': const [],
                  },
                ],
              }),
              filesToCopy: const [],
              schemaVersion: exportSchemaVersion,
              packageType: packageTypeExport,
            ),
          );
          pkgBytes = await File(pkgPath).readAsBytes();
        });
        _mockTempPathProvider(tmpDir);
        final prevBaseUrl = CloudPackageService.kIndexBaseUrl;
        addTearDown(() async {
          CloudPackageService.kIndexBaseUrl = prevBaseUrl;
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await rootDir.exists()) await rootDir.delete(recursive: true);
          });
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          var pkgHits = 0;
          var urlHits = 0;
          final firstPkgGate = Completer<void>();
          final secondPkgGate = Completer<void>();
          final firstUrlGate = Completer<void>();
          final secondUrlGate = Completer<void>();
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          addTearDown(() async {
            if (!firstPkgGate.isCompleted) firstPkgGate.complete();
            if (!secondPkgGate.isCompleted) secondPkgGate.complete();
            if (!firstUrlGate.isCompleted) firstUrlGate.complete();
            if (!secondUrlGate.isCompleted) secondUrlGate.complete();
            await tester.runAsync(() => server!.close(force: true));
          });

          server!.listen((req) async {
            if (req.uri.path == '/index.json') {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({
                'updated': '2026-12-03',
                'packages': [
                  {
                    'id': 'r12_pkg',
                    'name': 'R12重入测试包',
                    'description': 'desc',
                    'author': 'tester',
                    'map': 'Mirage',
                    'version': '1.0.0',
                    'updated': '2026-12-03',
                    'url': 'http://127.0.0.1:${server.port}/r12_pkg.cs2pkg',
                  },
                ],
              }));
              await req.response.close();
              return;
            }
            if (req.uri.path == '/r12_pkg.cs2pkg') {
              final hit = ++pkgHits;
              await (hit == 1 ? firstPkgGate.future : secondPkgGate.future);
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentLength = pkgBytes.length;
              req.response.add(pkgBytes);
              await req.response.close();
              return;
            }
            if (req.uri.path == '/r12_url.cs2pkg') {
              final hit = ++urlHits;
              await (hit == 1 ? firstUrlGate.future : secondUrlGate.future);
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentLength = pkgBytes.length;
              req.response.add(pkgBytes);
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
          });

          CloudPackageService.kIndexBaseUrl =
              'http://127.0.0.1:${server.port}/';

          PageRoute<void> timedRoute(Widget child) => PageRouteBuilder<void>(
                transitionDuration: const Duration(milliseconds: 450),
                reverseTransitionDuration: const Duration(milliseconds: 450),
                pageBuilder: (_, __, ___) => child,
                transitionsBuilder: (_, animation, __, page) => FadeTransition(
                  opacity: animation,
                  child: page,
                ),
              );

          // 1) CloudPackagesScreen 快速退场重入同包下载：A dispose 不误杀 B
          late NavigatorState nav1;
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                home: Builder(
                  builder: (ctx) {
                    nav1 = Navigator.of(ctx);
                    return const Scaffold(body: Text('Root1'));
                  },
                ),
              ),
            ),
          );
          await tester.pump();
          nav1.push(
            timedRoute(const CloudPackagesScreen(key: ValueKey('r12_cloud_a'))),
          );
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find
                .descendant(
                  of: find.byKey(const ValueKey('r12_cloud_a')),
                  matching: find.byIcon(Icons.download),
                )
                .evaluate()
                .isNotEmpty) {
              break;
            }
          }
          await tester.pump(const Duration(milliseconds: 500));
          await tester.tap(
            find
                .descendant(
                  of: find.byKey(const ValueKey('r12_cloud_a')),
                  matching: find.byIcon(Icons.download),
                )
                .first,
          );
          await tester.pump();
          for (var i = 0; i < 40 && pkgHits < 1; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump();
          }
          expect(pkgHits, 1);

          nav1.pop();
          await tester.pump(const Duration(milliseconds: 80));
          nav1.push(
            timedRoute(const CloudPackagesScreen(key: ValueKey('r12_cloud_b'))),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 150));
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find
                .descendant(
                  of: find.byKey(const ValueKey('r12_cloud_b')),
                  matching: find.byIcon(Icons.download),
                )
                .evaluate()
                .isNotEmpty) {
              break;
            }
          }
          // 确认仍在退场动画期间完成触发第二次下载
          await tester.tap(
            find
                .descendant(
                  of: find.byKey(const ValueKey('r12_cloud_b')),
                  matching: find.byIcon(Icons.download),
                )
                .first,
          );
          await tester.pump();
          for (var i = 0; i < 40 && pkgHits < 2; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump();
          }
          expect(pkgHits, 2);

          // 完成旧页面 A 的退场动画触发 A.dispose()，随后放行 B 响应
          await tester.pump(const Duration(milliseconds: 500));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          firstPkgGate.complete();
          secondPkgGate.complete();
          for (var i = 0; i < 80; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 40));
            if (find.byType(ImportPreviewScreen).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty) {
              break;
            }
          }
          expect(find.byType(ImportPreviewScreen), findsOneWidget);

          // 2) ImportScreen URL 导入快速退场重入：A dispose 不误杀 B
          late NavigatorState nav2;
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                home: Builder(
                  builder: (ctx) {
                    nav2 = Navigator.of(ctx);
                    return const Scaffold(body: Text('Root2'));
                  },
                ),
              ),
            ),
          );
          await tester.pump();
          nav2.push(
            timedRoute(const ImportScreen(key: ValueKey('r12_imp_a'))),
          );
          await tester.pumpAndSettle();
          final targetUrl = 'http://127.0.0.1:${server.port}/r12_url.cs2pkg';
          await tester.enterText(
            find.descendant(
              of: find.byKey(const ValueKey('r12_imp_a')),
              matching: find.byType(TextField),
            ),
            targetUrl,
          );
          await tester.tap(
            find.descendant(
              of: find.byKey(const ValueKey('r12_imp_a')),
              matching: find.widgetWithText(ElevatedButton, '导入'),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 40 && urlHits < 1; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump();
          }
          expect(urlHits, 1);

          nav2.pop();
          await tester.pump(const Duration(milliseconds: 80));
          nav2.push(
            timedRoute(const ImportScreen(key: ValueKey('r12_imp_b'))),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 220));
          await tester.enterText(
            find.descendant(
              of: find.byKey(const ValueKey('r12_imp_b')),
              matching: find.byType(TextField),
            ),
            targetUrl,
          );
          await tester.tap(
            find.descendant(
              of: find.byKey(const ValueKey('r12_imp_b')),
              matching: find.widgetWithText(ElevatedButton, '导入'),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 40 && urlHits < 2; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump();
          }
          expect(urlHits, 2);

          await tester.pump(const Duration(milliseconds: 500));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          firstUrlGate.complete();
          secondUrlGate.complete();
          for (var i = 0; i < 80; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 40));
            if (find.byType(ImportPreviewScreen).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty) {
              break;
            }
          }
          expect(find.byType(ImportPreviewScreen), findsOneWidget);
        }, _DirectHttpOverrides());
      },
    );

    testWidgets(
      'R14-2 CloudPackagesScreen 在 320x568 padded 3.0x 含「有更新」徽章时包名不被挤成单字竖排',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        await CloudPackageService.markPackageImported('r14_pkg', '0.9.0');
        addTearDown(tester.view.reset);

        final prevBaseUrl = CloudPackageService.kIndexBaseUrl;
        addTearDown(() => CloudPackageService.kIndexBaseUrl = prevBaseUrl);

        await HttpOverrides.runWithHttpOverrides(() async {
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          addTearDown(() => tester.runAsync(() => server!.close(force: true)));

          server!.listen((req) async {
            if (req.uri.path == '/index.json') {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({
                'updated': '2026-12-03',
                'packages': [
                  {
                    'id': 'r14_pkg',
                    'name': 'Mirage全图实用道具集合包',
                    'description': '含常用烟雾与瞬爆闪点位合集',
                    'author': 'tester',
                    'map': 'Mirage',
                    'version': '1.0.0',
                    'updated': '2026-12-03',
                    'url': 'http://127.0.0.1:${server.port}/r14_pkg.cs2pkg',
                  },
                ],
              }));
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
          });

          CloudPackageService.kIndexBaseUrl =
              'http://127.0.0.1:${server.port}/';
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
                theme: ThemeData.dark(useMaterial3: true).copyWith(
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                ),
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(320, 568),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: const CloudPackagesScreen(),
              ),
            );
            for (var i = 0; i < 40; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)),
              );
              await tester.pump(const Duration(milliseconds: 30));
              if (find.text('Mirage全图实用道具集合包').evaluate().isNotEmpty) break;
            }

            expect(find.text('有更新'), findsOneWidget);
            final titleRect = tester.getRect(find.text('Mirage全图实用道具集合包'));
            expect(titleRect.width, greaterThanOrEqualTo(100.0));
            expect(flutterErrors, isEmpty);
            expect(tester.takeException(), isNull);
          } finally {
            FlutterError.onError = prevOnError;
          }
        }, _DirectHttpOverrides());
      },
    );

    testWidgets(
      'R14-3 ImportPreviewGrenadeTile 在 320x568 padded 3.0x 下道具标题不被状态徽章挤成纯省略号',
      (tester) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final preview = GrenadePreviewItem(
          rawData: const <String, dynamic>{},
          uniqueId: 'r14-3-g',
          title: 'VIP高闪投掷教学点位',
          type: GrenadeType.flash,
          mapName: 'Mirage',
          layerName: 'Default',
          author: 'Tester',
          status: ImportStatus.newItem,
          updatedAt: DateTime(2026, 12, 1),
        );

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData.dark(useMaterial3: true).copyWith(
                materialTapTargetSize: MaterialTapTargetSize.padded,
              ),
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(ctx).copyWith(
                  size: const Size(320, 568),
                  textScaler: const TextScaler.linear(3.0),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: ListView(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  children: [
                    ImportPreviewGrenadeTile(
                      grenade: preview,
                      isSelected: true,
                      onChanged: (_) {},
                      onPreview: () {},
                    ),
                  ],
                ),
              ),
            ),
          );
          await tester.pump();

          expect(find.text('新增'), findsOneWidget);
          final titleRect = tester.getRect(find.text('VIP高闪投掷教学点位'));
          expect(titleRect.width, greaterThanOrEqualTo(100.0));
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
        }
      },
    );

    test('R18-1 越界 updatedAt 与 createdAt 的外部包无法绕过 LWW 覆盖本地实体或回退时间戳', () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r18_1_overflow_ts_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(
        dbDir,
        'r18_1_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final futureBase = DateTime.now().add(const Duration(hours: 2));
      const overflowMs = 9000000000000000;
      late GameMap map;
      late MapLayer layer;
      late Grenade localGrenade;
      late Tag localTag;
      late MapArea localArea;
      late FavoriteFolder localFolder;
      late ImpactGroup localGroup;

      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();

        localTag = Tag(
          tagUuid: 'r18-tag-uuid-1',
          name: '本地新版标签',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: futureBase,
        );
        await isar.tags.put(localTag);

        localArea = MapArea(
          name: '本地新版区域',
          colorValue: 0xFF4CAF50,
          strokes: '[[0.1,0.1],[0.2,0.2]]',
          mapId: map.id,
          layerId: layer.id,
          tagId: localTag.id,
          createdAt: futureBase,
          updated: futureBase,
        );
        await isar.mapAreas.put(localArea);

        localFolder = FavoriteFolder(
          mapId: map.id,
          name: '本地新版收藏夹',
          nameKey: 'local_folder_r18',
          sortOrder: 0,
          created: futureBase,
          updated: futureBase,
        );
        await isar.favoriteFolders.put(localFolder);

        localGroup = ImpactGroup(
          name: '本地新版分组',
          type: GrenadeType.smoke,
          impactXRatio: 0.50,
          impactYRatio: 0.50,
          layerId: layer.id,
          created: futureBase,
          updated: futureBase,
        );
        await isar.impactGroups.put(localGroup);

        localGrenade = Grenade(
          title: '本地新版道具',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.25,
          yRatio: 0.25,
          uniqueId: 'r18-grenade-u1',
          created: futureBase,
          updated: futureBase,
        )
          ..impactXRatio = 0.50
          ..impactYRatio = 0.50
          ..impactGroupId = localGroup.id;
        await isar.grenades.put(localGrenade);
        localGrenade.layer.value = layer;
        await localGrenade.layer.save();
        layer.grenades.add(localGrenade);
        await layer.grenades.save();
      });

      final pkgPath = p.join(rootDir.path, 'r18_1_overflow.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'packageType': packageTypeExport,
            'tags': [
              {
                'tagUuid': 'r18-tag-uuid-1',
                'mapName': 'Mirage',
                'name': '篡改旧标签',
                'dimension': TagDimension.custom,
                'colorValue': 0xFFF44336,
                'isSystem': false,
                'updatedAt': overflowMs,
              },
            ],
            'areas': [
              {
                'tagUuid': 'r18-tag-uuid-1',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '篡改旧区域',
                'colorValue': 0xFFF44336,
                'strokes': '[[0.9,0.9]]',
                'createdAt': overflowMs,
                'updatedAt': overflowMs,
              },
            ],
            'favoriteFolders': [
              {
                'mapName': 'Mirage',
                'name': '篡改旧收藏夹',
                'nameKey': 'local_folder_r18',
                'sortOrder': 3,
                'createdAt': overflowMs,
                'updatedAt': overflowMs,
              },
            ],
            'impactGroups': [
              {
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '本地新版分组',
                'type': GrenadeType.smoke,
                'impactXRatio': 0.5004,
                'impactYRatio': 0.50,
                'createdAt': overflowMs,
                'updatedAt': overflowMs,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r18-grenade-u1',
                'title': '篡改旧道具',
                'type': GrenadeType.smoke,
                'team': TeamType.ct,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.85,
                'y': 0.85,
                'createdAt': overflowMs,
                'updatedAt': overflowMs,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      );

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(pkgPath);
      expect(preview, isNotNull);
      final previewItem = preview!.grenadesByMap['Mirage']!.single;
      expect(previewItem.status, ImportStatus.skip);
      expect(preview.metadataChangeCount, 0);

      await dataService.importFromPath(pkgPath);

      final dbGrenade = isar.grenades.getSync(localGrenade.id)!;
      final dbTag = isar.tags.getSync(localTag.id)!;
      final dbArea = isar.mapAreas.getSync(localArea.id)!;
      final dbFolder = isar.favoriteFolders.getSync(localFolder.id)!;
      final dbGroup = isar.impactGroups.getSync(localGroup.id)!;

      expect(dbGrenade.title, '本地新版道具');
      expect(dbGrenade.team, TeamType.t);
      expect(
        dbGrenade.updatedAt.millisecondsSinceEpoch,
        futureBase.millisecondsSinceEpoch,
      );
      expect(dbTag.name, '本地新版标签');
      expect(
        dbTag.updatedAt.millisecondsSinceEpoch,
        futureBase.millisecondsSinceEpoch,
      );
      expect(dbArea.name, '本地新版区域');
      expect(
        dbArea.updatedAt.millisecondsSinceEpoch,
        futureBase.millisecondsSinceEpoch,
      );
      expect(dbFolder.name, '本地新版收藏夹');
      expect(
        dbFolder.updatedAt.millisecondsSinceEpoch,
        futureBase.millisecondsSinceEpoch,
      );
      expect(dbGroup.name, '本地新版分组');
      expect(dbGroup.impactXRatio, closeTo(0.50, 0.0001));
      expect(
        dbGroup.updatedAt.millisecondsSinceEpoch,
        futureBase.millisecondsSinceEpoch,
      );
    });

    test('R18-2 拒绝从外部包新建 0 有效楼层自定义地图且不阻断已有自定义地图更新', () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r18_2_zero_layer_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(
        dbDir,
        'r18_2_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      await isar.writeTxn(() async {
        final existingCustom = GameMap(
          name: 'ExistingCustomMap',
          backgroundPath: '',
          iconPath: '',
        );
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(existingCustom);
        await isar.mapLayers.put(layer);
        layer.map.value = existingCustom;
        await layer.map.save();
        existingCustom.layers.add(layer);
        await existingCustom.layers.save();
      });

      final emptyOnlyPkg = p.join(rootDir.path, 'r18_2_empty_only.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage1'),
          zipPath: emptyOnlyPkg,
          jsonData: jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'packageType': packageTypeExport,
            'maps': [
              {
                'mapName': 'EmptyCustomMap',
                'backgroundPath': '',
                'iconPath': '',
                'layers': const [],
              },
              {
                'mapName': 'BlankLayerCustomMap',
                'backgroundPath': '',
                'iconPath': '',
                'layers': [
                  {'name': '   ', 'assetPath': '', 'sortOrder': 0},
                ],
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: const [],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      );

      final dataService = DataService(isar);
      final emptyPreview = await dataService.previewPackage(emptyOnlyPkg);
      expect(emptyPreview, isNotNull);
      expect(emptyPreview!.maps, isEmpty);
      expect(emptyPreview.changedMapCount, 0);
      expect(emptyPreview.metadataChangeCount, 0);

      await dataService.importFromPath(emptyOnlyPkg);
      expect(
        await isar.gameMaps.filter().nameEqualTo('EmptyCustomMap').findFirst(),
        isNull,
      );
      expect(
        await isar.gameMaps
            .filter()
            .nameEqualTo('BlankLayerCustomMap')
            .findFirst(),
        isNull,
      );

      final iconBytes = const [9, 8, 7, 6];
      final mixedPkg = p.join(rootDir.path, 'r18_2_mixed.cs2pkg');
      final encoder = ZipFileEncoder();
      encoder.create(mixedPkg);
      encoder.addArchiveFile(ArchiveFile.bytes('custom_icon.png', iconBytes));
      encoder.addArchiveFile(
        ArchiveFile.string(
          packageDataFileName,
          jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'maps': [
              {
                'mapName': 'EmptyCustomMap',
                'backgroundPath': '',
                'iconPath': 'custom_icon.png',
                'layers': const [],
              },
              {
                'mapName': 'ExistingCustomMap',
                'backgroundPath': '',
                'iconPath': 'custom_icon.png',
                'layers': const [],
              },
            ],
            'grenades': const [],
          }),
        ),
      );
      await encoder.close();

      final mixedPreview = await dataService.previewPackage(mixedPkg);
      expect(mixedPreview, isNotNull);
      expect(
        mixedPreview!.maps.map((m) => m.mapName).toList(),
        ['ExistingCustomMap'],
      );
      expect(mixedPreview.changedMapCount, 1);

      await dataService.importFromPath(mixedPkg);
      expect(
        await isar.gameMaps.filter().nameEqualTo('EmptyCustomMap').findFirst(),
        isNull,
      );
      final updatedExisting = await isar.gameMaps
          .filter()
          .nameEqualTo('ExistingCustomMap')
          .findFirst();
      expect(updatedExisting, isNotNull);
      expect(
        File(updatedExisting!.iconPath).readAsBytesSync(),
        iconBytes,
      );
    });

    test('R19-1 道具越界时间戳不破坏本地较新收藏保护、冲突检测及新建道具时间戳单调性', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r19_1_grenade_ts_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(
        dbDir,
        'r19_1_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      const overflowMs = 9000000000000000;
      final t0 = DateTime.now().subtract(const Duration(minutes: 10));
      final t1 = DateTime.now().subtract(const Duration(minutes: 5));
      final t2 = DateTime.now().subtract(const Duration(minutes: 1));
      late GameMap map;
      late MapLayer layer;
      late FavoriteFolder folder;
      late Grenade localFavGrenade;

      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();

        folder = FavoriteFolder(
          mapId: map.id,
          name: '战术夹',
          nameKey: 'tactics_r19',
          sortOrder: 1,
          created: t0,
          updated: t0,
        );
        await isar.favoriteFolders.put(folder);

        localFavGrenade = Grenade(
          title: '本地较新收藏道具',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
          uniqueId: 'r19-1-fav-g1',
          created: t0,
          updated: t2,
        )
          ..isFavorite = true
          ..favoriteFolderId = folder.id;
        await isar.grenades.put(localFavGrenade);
        localFavGrenade.layer.value = layer;
        await localFavGrenade.layer.save();
        layer.grenades.add(localFavGrenade);
        await layer.grenades.save();
      });

      final pkgPath = p.join(rootDir.path, 'r19_1_lan.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': buildFavoriteFolderTombstoneKey(
                  mapName: 'Mirage',
                  nameKey: 'tactics_r19',
                ),
                'mapName': 'Mirage',
                'deletedAt': t1.millisecondsSinceEpoch,
                'payload': {
                  'nameKey': 'tactics_r19',
                  'deleteStrategy':
                      FavoriteFolderDeleteStrategy.unfavorite.name,
                },
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r19-1-fav-g1',
                'title': '过时取消收藏道具',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.8,
                'y': 0.8,
                'isFavorite': false,
                'createdAt': t0.millisecondsSinceEpoch,
                'updatedAt': overflowMs,
                'steps': const [],
              },
              {
                'uniqueId': 'r19-1-new-overflow',
                'title': '新建越界时间道具',
                'type': GrenadeType.flash,
                'team': TeamType.ct,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.4,
                'y': 0.4,
                'createdAt': overflowMs,
                'updatedAt': overflowMs,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(preview, isNotNull);

      final notice = await dataService.collectImportConflictNotice(
        preview!,
        {'r19-1-fav-g1', 'r19-1-new-overflow'},
        mode: ImportPackageMode.lanSync,
      );
      expect(
        notice.newerLocalGrenades.map((e) => e.uniqueId).toList(),
        ['r19-1-fav-g1'],
      );
      expect(notice.newerLocalFavoriteFolderDeletes, hasLength(1));

      await dataService.importFromPreview(
        preview,
        {'r19-1-fav-g1', 'r19-1-new-overflow'},
        mode: ImportPackageMode.lanSync,
      );

      final dbFav = isar.grenades.getSync(localFavGrenade.id)!;
      expect(dbFav.isFavorite, isTrue);
      expect(dbFav.favoriteFolderId, isNotNull);
      final retainedFolder =
          isar.favoriteFolders.getSync(dbFav.favoriteFolderId!);
      expect(retainedFolder, isNotNull);
      expect(
          FavoriteFolderService(isar).isDefaultFolder(retainedFolder!), isTrue);
      expect(dbFav.title, '本地较新收藏道具');

      final dbCreated = await isar.grenades
          .filter()
          .uniqueIdEqualTo('r19-1-new-overflow')
          .findFirst();
      expect(dbCreated, isNotNull);
      expect(dbCreated!.updatedAt.millisecondsSinceEpoch, 0);
      expect(dbCreated.createdAt.millisecondsSinceEpoch, 0);
    });

    test('R22-1 收藏夹改名同步与等价内容导入单调推进 updatedAt 并清理过期删除墓碑', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r22_1_entity_ts_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(
        dbDir,
        'r22_1_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final tOldMs = nowMs - 600000;
      final tOld = DateTime.fromMillisecondsSinceEpoch(tOldMs);
      final staleFolderBMs = nowMs + 60000;
      final staleGroupMs = nowMs + 50000;
      final staleTagMs = nowMs + 50000;
      final renameTombstoneMs = nowMs - 300000;
      final incomingLatestMs = nowMs + 120000;

      late GameMap map;
      late MapLayer layer;
      late FavoriteFolder folderA;
      late ImpactGroup localGroup;
      late Tag localTag;

      Future<void> seedBaseEntities() async {
        await isar.writeTxn(() async {
          await isar.clear();
          map = GameMap(name: 'Mirage', backgroundPath: '');
          layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();

          folderA = FavoriteFolder(
            mapId: map.id,
            name: 'A',
            nameKey: 'a',
            sortOrder: 0,
            created: tOld,
            updated: tOld,
          );
          await isar.favoriteFolders.put(folderA);

          localGroup = ImpactGroup(
            name: 'A点默认烟',
            type: GrenadeType.smoke,
            impactXRatio: 0.45,
            impactYRatio: 0.55,
            layerId: layer.id,
            created: tOld,
            updated: tOld,
          );
          await isar.impactGroups.put(localGroup);

          localTag = Tag(
            tagUuid: 'r22-1-custom-tag',
            name: '快攻战术',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.custom,
            groupName: '战术',
            isSystem: false,
            sortOrder: 0,
            mapId: map.id,
            updated: tOld,
          );
          await isar.tags.put(localTag);
        });
      }

      // 场景 1：本地收藏夹跨键改名命中目标名高时间戳旧墓碑时，改名墓碑时间仍保持因果单调递增
      await seedBaseEntities();
      final store = LanSyncLocalStore();
      final keyA = buildFavoriteFolderTombstoneKey(
        mapName: 'Mirage',
        nameKey: 'a',
      );
      final keyB = buildFavoriteFolderTombstoneKey(
        mapName: 'Mirage',
        nameKey: 'b',
      );
      await store.upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          entityKey: keyB,
          mapName: 'Mirage',
          deletedAt: staleFolderBMs,
          payload: {
            'nameKey': 'b',
            'deleteStrategy': FavoriteFolderDeleteStrategy.unfavorite.name,
          },
        ),
      ]);
      await FavoriteFolderService(isar).renameFolder(folderA.id, 'B');
      final tombstonesAfterLocalRename = await store.loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.favoriteFolder],
      );
      final renameEntry = tombstonesAfterLocalRename.values
          .where((e) => e.entityKey == keyA)
          .singleOrNull;
      expect(renameEntry, isNotNull);
      expect(renameEntry!.deletedAt, greaterThan(staleFolderBMs));
      final renamedLocalB = isar.favoriteFolders.getSync(folderA.id)!;
      expect(renamedLocalB.nameKey, 'b');
      expect(
        renamedLocalB.updatedAt.millisecondsSinceEpoch,
        greaterThan(renameEntry.deletedAt),
      );

      // 场景 2：跨设备导入旧改名墓碑 + 等价内容更高 updatedAt 的 FavoriteFolder / ImpactGroup / Tag
      SharedPreferences.setMockInitialValues({});
      await seedBaseEntities();
      final groupKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.smoke,
        name: 'A点默认烟',
        impactXRatio: 0.45,
        impactYRatio: 0.55,
      );
      await store.upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          entityKey: keyB,
          mapName: 'Mirage',
          deletedAt: staleFolderBMs,
          payload: {
            'nameKey': 'b',
            'deleteStrategy': FavoriteFolderDeleteStrategy.unfavorite.name,
          },
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.impactGroup,
          entityKey: groupKey,
          mapName: 'Mirage',
          deletedAt: staleGroupMs,
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'r22-1-custom-tag',
          mapName: 'Mirage',
          deletedAt: staleTagMs,
        ),
      ]);

      final pkgSyncPath = p.join(rootDir.path, 'r22_1_sync.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage_sync'),
          zipPath: pkgSyncPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': keyA,
                'mapName': 'Mirage',
                'deletedAt': renameTombstoneMs,
                'payload': {
                  'nameKey': 'a',
                  'renamedToNameKey': 'b',
                  'renamedToName': 'B',
                },
              },
            ],
            'tags': [
              {
                'tagUuid': 'r22-1-custom-tag',
                'mapName': 'Mirage',
                'name': '快攻战术',
                'colorValue': 0xFF4CAF50,
                'dimension': TagDimension.custom,
                'groupName': '战术',
                'isSystem': false,
                'updatedAt': incomingLatestMs,
              },
            ],
            'favoriteFolders': [
              {
                'mapName': 'Mirage',
                'name': 'B',
                'nameKey': 'b',
                'sortOrder': 0,
                'createdAt': tOldMs,
                'updatedAt': incomingLatestMs,
              },
            ],
            'impactGroups': [
              {
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': 'A点默认烟',
                'type': GrenadeType.smoke,
                'impactXRatio': 0.45,
                'impactYRatio': 0.55,
                'createdAt': tOldMs,
                'updatedAt': incomingLatestMs,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r22-1-anchor-smoke',
                'title': 'R22锚点道具',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.25,
                'y': 0.25,
                'impactX': 0.45,
                'impactY': 0.55,
                'impactGroupName': 'A点默认烟',
                'isFavorite': true,
                'favoriteFolderName': 'B',
                'favoriteFolderNameKey': 'b',
                'tagUuids': ['r22-1-custom-tag'],
                'createdAt': tOldMs,
                'updatedAt': incomingLatestMs,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final dataService = DataService(isar);
      final syncPreview = await dataService.previewPackage(
        pkgSyncPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(syncPreview, isNotNull);
      final syncSummary = await dataService.importFromPreview(
        syncPreview!,
        {'r22-1-anchor-smoke'},
        mode: ImportPackageMode.lanSync,
      );
      expect(syncSummary, isNot(contains('标签同步')));
      expect(syncSummary, isNot(contains('收藏夹同步')));
      expect(syncSummary, isNot(contains('爆点分组同步')));

      final dbFolderB = await isar.favoriteFolders
          .filter()
          .mapIdEqualTo(map.id)
          .nameKeyEqualTo('b')
          .findFirst();
      final dbGroup = isar.impactGroups.getSync(localGroup.id);
      final dbTag = isar.tags.getSync(localTag.id);
      expect(dbFolderB, isNotNull);
      expect(dbFolderB!.updatedAt.millisecondsSinceEpoch, incomingLatestMs);
      expect(dbGroup, isNotNull);
      expect(dbGroup!.updatedAt.millisecondsSinceEpoch, incomingLatestMs);
      expect(dbTag, isNotNull);
      expect(dbTag!.updatedAt.millisecondsSinceEpoch, incomingLatestMs);

      final remainingTombstones = await store.loadEntityTombstones();
      expect(
        remainingTombstones.values.where((e) => e.entityKey == keyB),
        isEmpty,
      );
      expect(
        remainingTombstones.values.where((e) => e.entityKey == groupKey),
        isEmpty,
      );
      expect(
        remainingTombstones.values
            .where((e) => e.entityKey == 'r22-1-custom-tag'),
        isEmpty,
      );

      // 第三阶段：来自第三方节点的过期删除墓碑再次同步，均应因本地 updatedAt 已推进而被安全拦截
      final staleTombstonePkgPath = p.join(rootDir.path, 'r22_1_stale.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage_stale'),
          zipPath: staleTombstonePkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': keyB,
                'mapName': 'Mirage',
                'deletedAt': staleFolderBMs,
                'payload': {
                  'nameKey': 'b',
                  'deleteStrategy':
                      FavoriteFolderDeleteStrategy.unfavorite.name,
                },
              },
              {
                'entityType': LanSyncEntityTombstoneType.impactGroup,
                'entityKey': groupKey,
                'mapName': 'Mirage',
                'deletedAt': staleGroupMs,
              },
              {
                'entityType': LanSyncEntityTombstoneType.tag,
                'entityKey': 'r22-1-custom-tag',
                'mapName': 'Mirage',
                'deletedAt': staleTagMs,
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );
      final stalePreview = await dataService.previewPackage(
        staleTombstonePkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(stalePreview, isNotNull);
      await dataService.importFromPreview(
        stalePreview!,
        const <String>{},
        mode: ImportPackageMode.lanSync,
      );

      expect(
        await isar.favoriteFolders
            .filter()
            .mapIdEqualTo(map.id)
            .nameKeyEqualTo('b')
            .findFirst(),
        isNotNull,
      );
      expect(isar.impactGroups.getSync(localGroup.id), isNotNull);
      expect(isar.tags.getSync(localTag.id), isNotNull);
    });

    test('R23-1 LAN 全量同步无道具变更且无墓碑时不短路，静默推进等价实体时间戳并清旧墓碑', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r23_1_full_sync_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(
        dbDir,
        'r23_1_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final tOldMs = nowMs - 600000;
      final tOld = DateTime.fromMillisecondsSinceEpoch(tOldMs);
      final staleMs = nowMs + 40000;
      final incomingLatestMs = nowMs + 120000;
      const areaStrokes =
          '[{"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2},{"x":0.4,"y":0.4}],"widthRatio":0.03,"isEraser":false,"isShape":true}]';

      late GameMap map;
      late MapLayer layer;
      late FavoriteFolder folderB;
      late ImpactGroup localGroup;
      late Tag customTag;
      late Tag areaTag;
      late MapArea localArea;

      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();

        folderB = FavoriteFolder(
          mapId: map.id,
          name: 'B',
          nameKey: 'b',
          sortOrder: 0,
          created: tOld,
          updated: tOld,
        );
        await isar.favoriteFolders.put(folderB);

        localGroup = ImpactGroup(
          name: 'R23默认组',
          type: GrenadeType.smoke,
          impactXRatio: 0.45,
          impactYRatio: 0.55,
          layerId: layer.id,
          created: tOld,
          updated: tOld,
        );
        await isar.impactGroups.put(localGroup);

        customTag = Tag(
          tagUuid: 'r23-1-custom-tag',
          name: 'R23快攻',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          groupName: '战术',
          isSystem: false,
          sortOrder: 0,
          mapId: map.id,
          updated: tOld,
        );
        areaTag = Tag(
          tagUuid: 'r23-1-area-tag',
          name: 'R23拱门',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.area,
          isSystem: false,
          sortOrder: 0,
          mapId: map.id,
          updated: tOld,
        );
        await isar.tags.putAll([customTag, areaTag]);

        localArea = MapArea(
          name: 'R23拱门',
          colorValue: 0xFF2196F3,
          strokes: areaStrokes,
          mapId: map.id,
          layerId: layer.id,
          tagId: areaTag.id,
          createdAt: tOld,
          updated: tOld,
        );
        await isar.mapAreas.put(localArea);
      });

      final store = LanSyncLocalStore();
      final folderKey = buildFavoriteFolderTombstoneKey(
        mapName: 'Mirage',
        nameKey: 'b',
      );
      final groupKey = buildImpactGroupTombstoneKey(
        mapName: 'Mirage',
        layerName: 'Default',
        type: GrenadeType.smoke,
        name: 'R23默认组',
        impactXRatio: 0.45,
        impactYRatio: 0.55,
      );
      final areaKey = buildAreaTombstoneKey(
        tagUuid: 'r23-1-area-tag',
        layerName: 'Default',
      );
      await store.upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          entityKey: folderKey,
          mapName: 'Mirage',
          deletedAt: staleMs,
          payload: {
            'nameKey': 'b',
            'deleteStrategy': FavoriteFolderDeleteStrategy.unfavorite.name,
          },
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.impactGroup,
          entityKey: groupKey,
          mapName: 'Mirage',
          deletedAt: staleMs,
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'r23-1-custom-tag',
          mapName: 'Mirage',
          deletedAt: staleMs,
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.area,
          entityKey: areaKey,
          mapName: 'Mirage',
          deletedAt: staleMs,
        ),
      ]);

      final pkgPath = p.join(rootDir.path, 'r23_1_full_sync.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage_full'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'r23-1-custom-tag',
                'mapName': 'Mirage',
                'name': 'R23快攻',
                'colorValue': 0xFF4CAF50,
                'dimension': TagDimension.custom,
                'groupName': '战术',
                'isSystem': false,
                'updatedAt': incomingLatestMs,
              },
              {
                'tagUuid': 'r23-1-area-tag',
                'mapName': 'Mirage',
                'name': 'R23拱门',
                'colorValue': 0xFF2196F3,
                'dimension': TagDimension.area,
                'isSystem': false,
                'updatedAt': incomingLatestMs,
              },
            ],
            'areas': [
              {
                'tagUuid': 'r23-1-area-tag',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': 'R23拱门',
                'colorValue': 0xFF2196F3,
                'strokes': areaStrokes,
                'createdAt': tOldMs,
                'updatedAt': incomingLatestMs,
              },
            ],
            'favoriteFolders': [
              {
                'mapName': 'Mirage',
                'name': 'B',
                'nameKey': 'b',
                'sortOrder': 0,
                'createdAt': tOldMs,
                'updatedAt': incomingLatestMs,
              },
            ],
            'impactGroups': [
              {
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': 'R23默认组',
                'type': GrenadeType.smoke,
                'impactXRatio': 0.45,
                'impactYRatio': 0.55,
                'createdAt': tOldMs,
                'updatedAt': incomingLatestMs,
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(preview, isNotNull);
      expect(preview!.metadataChangeCount, 0);

      final summary = await dataService.importFromPreview(
        preview,
        const <String>{},
        mode: ImportPackageMode.lanSync,
      );
      expect(summary, '同步成功：数据已是最新');

      expect(
        isar.favoriteFolders
            .getSync(folderB.id)!
            .updatedAt
            .millisecondsSinceEpoch,
        incomingLatestMs,
      );
      expect(
        isar.impactGroups
            .getSync(localGroup.id)!
            .updatedAt
            .millisecondsSinceEpoch,
        incomingLatestMs,
      );
      expect(
        isar.tags.getSync(customTag.id)!.updatedAt.millisecondsSinceEpoch,
        incomingLatestMs,
      );
      expect(
        isar.mapAreas.getSync(localArea.id)!.updatedAt.millisecondsSinceEpoch,
        incomingLatestMs,
      );

      final remainingTombstones = await store.loadEntityTombstones();
      expect(remainingTombstones, isEmpty);

      // 验证第三方随后发来过期删除墓碑时，四类已校准实体均不被误删
      final stalePkgPath = p.join(rootDir.path, 'r23_1_stale.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage_stale'),
          zipPath: stalePkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.favoriteFolder,
                'entityKey': folderKey,
                'mapName': 'Mirage',
                'deletedAt': staleMs,
                'payload': {
                  'nameKey': 'b',
                  'deleteStrategy':
                      FavoriteFolderDeleteStrategy.unfavorite.name,
                },
              },
              {
                'entityType': LanSyncEntityTombstoneType.impactGroup,
                'entityKey': groupKey,
                'mapName': 'Mirage',
                'deletedAt': staleMs,
              },
              {
                'entityType': LanSyncEntityTombstoneType.tag,
                'entityKey': 'r23-1-custom-tag',
                'mapName': 'Mirage',
                'deletedAt': staleMs,
              },
              {
                'entityType': LanSyncEntityTombstoneType.area,
                'entityKey': areaKey,
                'mapName': 'Mirage',
                'deletedAt': staleMs,
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );
      final stalePreview = await dataService.previewPackage(
        stalePkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      await dataService.importFromPreview(
        stalePreview!,
        const <String>{},
        mode: ImportPackageMode.lanSync,
      );
      expect(isar.favoriteFolders.getSync(folderB.id), isNotNull);
      expect(isar.impactGroups.getSync(localGroup.id), isNotNull);
      expect(isar.tags.getSync(customTag.id), isNotNull);
      expect(isar.mapAreas.getSync(localArea.id), isNotNull);
    });

    test('R25-1 外部导入清洗越界 grenade.type、拦截非法/碰撞 impactGroups 及空名 tags', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r25_1_sanitize_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(
        dbDir,
        'r25_1_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final tOldMs = DateTime.now().millisecondsSinceEpoch - 600000;
      final tOld = DateTime.fromMillisecondsSinceEpoch(tOldMs);
      final tNewMs = DateTime.now().millisecondsSinceEpoch + 60000;

      late GameMap map;
      late MapLayer layer;
      late Grenade existingFlash;
      late ImpactGroup zeroGroup;
      late Tag areaTag;
      late MapArea localArea;

      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();

        existingFlash = Grenade(
          title: '已有闪光',
          type: GrenadeType.flash,
          team: TeamType.t,
          xRatio: 0.3,
          yRatio: 0.3,
          uniqueId: 'r25-existing-flash',
          created: tOld,
          updated: tOld,
        );
        await isar.grenades.put(existingFlash);
        existingFlash.layer.value = layer;
        await existingFlash.layer.save();

        zeroGroup = ImpactGroup(
          name: '合法零点组',
          type: GrenadeType.smoke,
          impactXRatio: 0.0,
          impactYRatio: 0.0,
          layerId: layer.id,
          created: tOld,
          updated: tOld,
        );
        await isar.impactGroups.put(zeroGroup);

        areaTag = Tag(
          tagUuid: 'r25-area-tag',
          name: '原区域名',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: false,
          sortOrder: 0,
          mapId: map.id,
          updated: tOld,
        );
        await isar.tags.put(areaTag);
        localArea = MapArea(
          name: '原区域名',
          colorValue: 0xFF4CAF50,
          strokes:
              '[{"points":[{"x":0.2,"y":0.2},{"x":0.3,"y":0.2}],"widthRatio":0.03,"isEraser":false,"isShape":true}]',
          mapId: map.id,
          layerId: layer.id,
          tagId: areaTag.id,
          createdAt: tOld,
          updated: tOld,
        );
        await isar.mapAreas.put(localArea);
      });

      final pkgPath = p.join(rootDir.path, 'r25_1_dirty.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'packageType': packageTypeExport,
            'tags': [
              {
                'tagUuid': 'r25-area-tag',
                'mapName': 'Mirage',
                'name': '   ',
                'colorValue': 0xFFF44336,
                'dimension': TagDimension.area,
                'isSystem': false,
                'updatedAt': tNewMs,
              },
              {
                'tagUuid': 'r25-empty-new',
                'mapName': 'Mirage',
                'name': '',
                'colorValue': 0xFF2196F3,
                'dimension': TagDimension.custom,
                'isSystem': false,
                'updatedAt': tNewMs,
              },
            ],
            'impactGroups': [
              {
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '穿点非法组',
                'type': GrenadeType.wallbang,
                'impactXRatio': 0.5,
                'impactYRatio': 0.5,
                'createdAt': tNewMs,
                'updatedAt': tNewMs,
              },
              {
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '越界坐标组',
                'type': GrenadeType.smoke,
                'impactXRatio': 50.0,
                'impactYRatio': -20.0,
                'createdAt': tNewMs,
                'updatedAt': tNewMs,
              },
              {
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '合法零点组',
                'type': GrenadeType.smoke,
                'impactXRatio': 1e306,
                'impactYRatio': 0.0,
                'createdAt': tNewMs,
                'updatedAt': tNewMs,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r25-existing-flash',
                'title': '已有闪光改',
                'type': 99,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.3,
                'y': 0.3,
                'createdAt': tOldMs,
                'updatedAt': tNewMs,
                'steps': const [],
              },
              {
                'uniqueId': 'r25-new-oob',
                'title': '越界新建烟',
                'type': -5,
                'team': TeamType.ct,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.4,
                'y': 0.4,
                'createdAt': tNewMs,
                'updatedAt': tNewMs,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      );

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(pkgPath);
      expect(preview, isNotNull);
      expect(preview!.tags, isEmpty);
      expect(preview.impactGroups, isEmpty);

      final items = preview.grenadesByMap['Mirage']!;
      expect(
        items.firstWhere((e) => e.uniqueId == 'r25-existing-flash').type,
        GrenadeType.smoke,
      );
      expect(
        items.firstWhere((e) => e.uniqueId == 'r25-new-oob').type,
        GrenadeType.smoke,
      );

      await dataService.importFromPreview(
        preview,
        const {'r25-existing-flash', 'r25-new-oob'},
      );

      final dbFlash = isar.grenades.getSync(existingFlash.id)!;
      expect(dbFlash.type, GrenadeType.flash);
      final dbNewOob = await isar.grenades
          .filter()
          .uniqueIdEqualTo('r25-new-oob')
          .findFirst();
      expect(dbNewOob, isNotNull);
      expect(dbNewOob!.type, GrenadeType.smoke);

      expect(isar.impactGroups.countSync(), 1);
      final dbZeroGroup = isar.impactGroups.getSync(zeroGroup.id)!;
      expect(dbZeroGroup.impactXRatio, 0.0);
      expect(dbZeroGroup.impactYRatio, 0.0);

      expect(isar.tags.getSync(areaTag.id)!.name, '原区域名');
      expect(isar.mapAreas.getSync(localArea.id)!.name, '原区域名');
      expect(
        await isar.tags.filter().tagUuidEqualTo('r25-empty-new').findFirst(),
        isNull,
      );
    });

    test('R26-1 保护默认收藏夹身份与防自删、统一无 uniqueId 越界坐标预览冲突及拦截伪造地图背景', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r26_1_consistency_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(
        dbDir,
        'r26_1_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final t1Ms = DateTime.now().millisecondsSinceEpoch - 600000;
      final t1 = DateTime.fromMillisecondsSinceEpoch(t1Ms);
      final t2Ms = DateTime.now().millisecondsSinceEpoch - 60000;
      final t2 = DateTime.fromMillisecondsSinceEpoch(t2Ms);
      final tFutureMs = DateTime.now().millisecondsSinceEpoch + 60000;
      final customBgFile = File(p.join(dbDir.path, 'custom_bg.png'))
        ..writeAsBytesSync(const [1, 2, 3, 4]);

      late GameMap mirage;
      late GameMap customMap;
      late GameMap isolatedDirtyMap;
      late Grenade legacyGrenade;

      await isar.writeTxn(() async {
        mirage = GameMap(name: 'Mirage', backgroundPath: '');
        final mLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(mirage);
        await isar.mapLayers.put(mLayer);
        mLayer.map.value = mirage;
        await mLayer.map.save();
        mirage.layers.add(mLayer);
        await mirage.layers.save();

        legacyGrenade = Grenade(
          title: 'Smoke A',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 1.0,
          yRatio: 0.5,
          uniqueId: 'r26-local-legacy-id',
          created: t1,
          updated: t2,
        );
        await isar.grenades.put(legacyGrenade);
        legacyGrenade.layer.value = mLayer;
        await legacyGrenade.layer.save();

        customMap = GameMap(
          name: 'CustomR26',
          backgroundPath: customBgFile.path,
        );
        final cLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(customMap);
        await isar.mapLayers.put(cLayer);
        cLayer.map.value = customMap;
        await cLayer.map.save();
        customMap.layers.add(cLayer);
        await customMap.layers.save();

        isolatedDirtyMap = GameMap(name: 'MirageDirty', backgroundPath: '');
        final dLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(isolatedDirtyMap);
        await isar.mapLayers.put(dLayer);
        dLayer.map.value = isolatedDirtyMap;
        await dLayer.map.save();
        isolatedDirtyMap.layers.add(dLayer);
        await isolatedDirtyMap.layers.save();

        final dirtyDefaultFolder = FavoriteFolder(
          mapId: isolatedDirtyMap.id,
          name: 'LegacyFake',
          nameKey:
              normalizeFolderNameKey(FavoriteFolderService.defaultFolderName),
          sortOrder: 0,
          created: t1,
          updated: t1,
        );
        await isar.favoriteFolders.put(dirtyDefaultFolder);
        final dirtyGrenade = Grenade(
          title: 'DirtyFav',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.5,
          yRatio: 0.5,
          created: t1,
          updated: t1,
        )
          ..isFavorite = true
          ..favoriteFolderId = dirtyDefaultFolder.id;
        await isar.grenades.put(dirtyGrenade);
        dirtyGrenade.layer.value = dLayer;
        await dirtyGrenade.layer.save();
      });

      // 1) 验证 name/nameKey 双键识别防默认夹自删
      final folderService = FavoriteFolderService(isar);
      final dirtyFolder = await isar.favoriteFolders
          .filter()
          .mapIdEqualTo(isolatedDirtyMap.id)
          .findFirst();
      expect(dirtyFolder, isNotNull);
      expect(folderService.isDefaultFolder(dirtyFolder!), isTrue);
      await expectLater(
        folderService.deleteFolder(
          dirtyFolder.id,
          FavoriteFolderDeleteStrategy.moveToDefault,
        ),
        throwsStateError,
      );
      expect(isar.favoriteFolders.getSync(dirtyFolder.id), isNotNull);

      // 2) 验证导入默认夹防改名/防克隆、旧版无 uniqueId 越界坐标预览冲突一致、自定义图伪装 assets/ 计数归零
      final pkgPath = p.join(rootDir.path, 'r26_1_pkg.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'packageType': packageTypeExport,
            'maps': [
              {
                'mapName': 'CustomR26',
                'backgroundPath': 'assets/maps/mirage.png',
                'iconPath': '',
                'layers': [
                  {'name': 'Default', 'assetPath': '', 'sortOrder': 0},
                ],
              },
            ],
            'favoriteFolders': [
              {
                'mapName': 'Mirage',
                'name': 'FakeName',
                'nameKey': normalizeFolderNameKey(
                    FavoriteFolderService.defaultFolderName),
                'sortOrder': 0,
                'createdAt': t1Ms,
                'updatedAt': tFutureMs,
              },
              {
                'mapName': 'Mirage',
                'name': FavoriteFolderService.defaultFolderName,
                'nameKey': 'fake_default_clone',
                'sortOrder': 1,
                'createdAt': t1Ms,
                'updatedAt': tFutureMs,
              },
            ],
            'grenades': [
              {
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': 'Smoke A',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'x': 1.5,
                'y': 0.5,
                'isFavorite': true,
                'favoriteFolderRef': {
                  'mapName': 'Mirage',
                  'nameKey': normalizeFolderNameKey(
                      FavoriteFolderService.defaultFolderName),
                },
                'createdAt': t1Ms,
                'updatedAt': t1Ms,
                'steps': const [],
              },
              {
                'uniqueId': 'r26-clone-carrier',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'title': 'Carry',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'x': 0.2,
                'y': 0.2,
                'isFavorite': true,
                'favoriteFolderRef': {
                  'mapName': 'Mirage',
                  'nameKey': 'fake_default_clone',
                },
                'createdAt': t1Ms,
                'updatedAt': tFutureMs,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      );

      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(pkgPath);
      expect(preview, isNotNull);
      expect(preview!.changedMapCount, 0);

      final mirageItems = preview.grenadesByMap['Mirage']!;
      final legacyPreviewItem =
          mirageItems.firstWhere((e) => e.title == 'Smoke A');
      expect(legacyPreviewItem.status, ImportStatus.skip);

      final notice = await dataService.collectImportConflictNotice(
        preview,
        {legacyPreviewItem.uniqueId, 'r26-clone-carrier'},
      );
      expect(
        notice.newerLocalGrenades.map((e) => e.title).toList(),
        ['Smoke A'],
      );

      await dataService.importFromPreview(
        preview,
        {legacyPreviewItem.uniqueId, 'r26-clone-carrier'},
      );
      final mirageFolders =
          await isar.favoriteFolders.filter().mapIdEqualTo(mirage.id).findAll();
      expect(mirageFolders, hasLength(1));
      expect(
          mirageFolders.single.name, FavoriteFolderService.defaultFolderName);
      expect(
        mirageFolders.single.nameKey,
        normalizeFolderNameKey(FavoriteFolderService.defaultFolderName),
      );

      // 3) 单独验证仅包含伪造 assets/ 背景路径与仅含默认夹别名改写的包 metadataChangeCount 均为 0
      final noopBgPkgPath = p.join(rootDir.path, 'r26_1_noop_bg.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage_noop'),
          zipPath: noopBgPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'packageType': packageTypeExport,
            'maps': [
              {
                'mapName': 'CustomR26',
                'backgroundPath': 'assets/maps/mirage.png',
                'iconPath': '',
                'layers': [
                  {'name': 'Default', 'assetPath': '', 'sortOrder': 0},
                ],
              },
            ],
            'favoriteFolders': [
              {
                'mapName': 'Mirage',
                'name': 'FakeName',
                'nameKey': normalizeFolderNameKey(
                    FavoriteFolderService.defaultFolderName),
                'sortOrder': 0,
                'createdAt': t1Ms,
                'updatedAt': tFutureMs,
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: const [],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      );
      final noopPreview = await dataService.previewPackage(noopBgPkgPath);
      expect(noopPreview, isNotNull);
      expect(noopPreview!.changedMapCount, 0);
      expect(noopPreview.metadataChangeCount, 0);
    });

    test('R27-1 普通导出包不静默改写同几何区域 updatedAt，且地图非法非媒体路径预览变更计数归零', () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r27_1_area_map_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(
        dbDir,
        'r27_1_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final t1Ms = nowMs - 600000;
      final t2Ms = nowMs - 300000;
      final t3Ms = nowMs + 60000;
      final t1 = DateTime.fromMillisecondsSinceEpoch(t1Ms);
      const areaStrokes =
          '[{"points":[{"x":0.1,"y":0.1},{"x":0.3,"y":0.1},{"x":0.3,"y":0.3}],"widthRatio":0.03,"isEraser":false,"isShape":true}]';

      final bgFile = File(p.join(dbDir.path, 'custom_r27_bg.png'))
        ..writeAsBytesSync(const [1, 2, 3, 4]);

      late GameMap mirage;
      late Tag areaTag;
      late MapArea localArea;

      await isar.writeTxn(() async {
        mirage = GameMap(name: 'Mirage', backgroundPath: '');
        final mLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(mirage);
        await isar.mapLayers.put(mLayer);
        mLayer.map.value = mirage;
        await mLayer.map.save();
        mirage.layers.add(mLayer);
        await mirage.layers.save();

        areaTag = Tag(
          tagUuid: 'r27-1-area-uuid',
          name: 'R27区域',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: false,
          sortOrder: 0,
          mapId: mirage.id,
          updated: t1,
        );
        await isar.tags.put(areaTag);
        localArea = MapArea(
          name: 'R27区域',
          colorValue: 0xFF4CAF50,
          strokes: areaStrokes,
          mapId: mirage.id,
          layerId: mLayer.id,
          tagId: areaTag.id,
          createdAt: t1,
          updated: t1,
        );
        await isar.mapAreas.put(localArea);

        final customMap = GameMap(
          name: 'CustomR27',
          backgroundPath: bgFile.path,
        );
        final cLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(customMap);
        await isar.mapLayers.put(cLayer);
        cLayer.map.value = customMap;
        await cLayer.map.save();
        customMap.layers.add(cLayer);
        await customMap.layers.save();
      });

      // 1) 普通导出包携带同几何但更大 updatedAt 的区域与新道具，不应静默篡改本地 MapArea.updatedAt
      final exportPkgPath = p.join(rootDir.path, 'r27_1_export.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage_export'),
          zipPath: exportPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'packageType': packageTypeExport,
            'tags': [
              {
                'tagUuid': 'r27-1-area-uuid',
                'mapName': 'Mirage',
                'name': 'R27区域',
                'colorValue': 0xFF4CAF50,
                'dimension': TagDimension.area,
                'isSystem': false,
                'updatedAt': t1Ms,
              },
            ],
            'areas': [
              {
                'tagUuid': 'r27-1-area-uuid',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': 'R27区域',
                'colorValue': 0xFF4CAF50,
                'strokes': areaStrokes,
                'createdAt': t1Ms,
                'updatedAt': t3Ms,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r27-1-new-smoke',
                'title': 'R27导入烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.2,
                'y': 0.2,
                'createdAt': t1Ms,
                'updatedAt': t3Ms,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      );

      final dataService = DataService(isar);
      final exportPreview = await dataService.previewPackage(exportPkgPath);
      expect(exportPreview, isNotNull);
      await dataService.importFromPreview(
        exportPreview!,
        const {'r27-1-new-smoke'},
      );
      expect(
        isar.mapAreas.getSync(localArea.id)!.updatedAt.millisecondsSinceEpoch,
        t1Ms,
      );

      // 验证另一端在 t2 (t1 < t2 < t3) 产生的合法区域删除墓碑不会被普通导出包误阻断
      final deletePkgPath = p.join(rootDir.path, 'r27_1_lan_delete.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage_delete'),
          zipPath: deletePkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.area,
                'entityKey': buildAreaTombstoneKey(
                  tagUuid: 'r27-1-area-uuid',
                  layerName: 'Default',
                ),
                'mapName': 'Mirage',
                'deletedAt': t2Ms,
                'payload': {
                  'tagUuid': 'r27-1-area-uuid',
                  'layerName': 'Default',
                },
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );
      final deletePreview = await dataService.previewPackage(
        deletePkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      await dataService.importFromPreview(
        deletePreview!,
        const <String>{},
        mode: ImportPackageMode.lanSync,
      );
      expect(isar.mapAreas.getSync(localArea.id), isNull);

      // 2) 自定义地图背景/图标指向 ".." 与非媒体文件 note.txt 时，预览计数应与实际导入一致归零
      final invalidMapPathPkg = p.join(rootDir.path, 'r27_1_map_noop.cs2pkg');
      final encoder = ZipFileEncoder();
      encoder.create(invalidMapPathPkg);
      encoder.addArchiveFile(ArchiveFile.string('note.txt', 'not a media'));
      encoder.addArchiveFile(
        ArchiveFile.string(
          'data.json',
          jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'packageType': packageTypeExport,
            'maps': [
              {
                'mapName': 'CustomR27',
                'backgroundPath': '..',
                'iconPath': 'note.txt',
                'layers': [
                  {'name': 'Default', 'assetPath': '', 'sortOrder': 0},
                ],
              },
            ],
            'grenades': const [],
          }),
        ),
      );
      await encoder.close();

      final mapNoopPreview =
          await dataService.previewPackage(invalidMapPathPkg);
      expect(mapNoopPreview, isNotNull);
      expect(mapNoopPreview!.changedMapCount, 0);
      expect(mapNoopPreview.metadataChangeCount, 0);
    });

    test('R28-1 地图媒体物化后在 commitPreparedMaps 前关库早退自动回滚，且重复楼层名预览变更计数一致',
        () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r28_1_map_rollback_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final mediaDir = Directory(p.join(dbDir.path, 'media'))..createSync();
      final isar = await _openTestIsar(
        dbDir,
        'r28_1_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final tOld = DateTime.fromMillisecondsSinceEpoch(nowMs - 600000);
      final localRadarBytes = Uint8List.fromList(const [9, 8, 7, 6, 5, 4]);
      final localRadarFile = File(p.join(mediaDir.path, 'local_r28_radar.png'))
        ..writeAsBytesSync(localRadarBytes);
      final newRadarFile = File(p.join(rootDir.path, 'new_r28_radar.png'))
        ..writeAsBytesSync(const [1, 2, 3, 4, 5]);
      final dupOtherFile = File(p.join(rootDir.path, 'dup_other_radar.png'))
        ..writeAsBytesSync(const [6, 7, 8, 9]);

      late GameMap existingMap;
      await isar.writeTxn(() async {
        existingMap = GameMap(name: 'CustomR28', backgroundPath: '');
        final layer = MapLayer(
          name: 'Default',
          assetPath: localRadarFile.path,
          sortOrder: 0,
        );
        await isar.gameMaps.put(existingMap);
        await isar.mapLayers.put(layer);
        layer.map.value = existingMap;
        await layer.map.save();
        existingMap.layers.add(layer);
        await existingMap.layers.save();
      });

      // 1) 大小写重复楼层名：sortOrder=0 的 Default 与本地完全等价，sortOrder=99 的 default 应按去重跳过
      final dupLayersPkgPath = p.join(rootDir.path, 'r28_1_dup_layers.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage_dup'),
          zipPath: dupLayersPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'packageType': packageTypeExport,
            'maps': [
              {
                'mapName': 'CustomR28',
                'backgroundPath': '',
                'iconPath': '',
                'layers': [
                  {
                    'name': 'default',
                    'assetPath': p.basename(dupOtherFile.path),
                    'sortOrder': 99,
                  },
                  {
                    'name': 'Default',
                    'assetPath': p.basename(localRadarFile.path),
                    'sortOrder': 0,
                  },
                ],
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: [localRadarFile.path, dupOtherFile.path],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
        ),
      );
      final dataService = DataService(isar);
      final dupPreview = await dataService.previewPackage(dupLayersPkgPath);
      expect(dupPreview, isNotNull);
      expect(dupPreview!.changedMapCount, 0);
      expect(dupPreview.metadataChangeCount, 0);

      // 2) 准备含前置实体墓碑与新自定义地图图片的受信 LAN 包，在 applyEntityTombstones 后于 commitPreparedMaps 前关库
      final tOldMs = tOld.millisecondsSinceEpoch;
      await isar.writeTxn(() async {
        final mirage = GameMap(name: 'Mirage', backgroundPath: '');
        final mLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(mirage);
        await isar.mapLayers.put(mLayer);
        mLayer.map.value = mirage;
        await mLayer.map.save();
        mirage.layers.add(mLayer);
        await mirage.layers.save();
        await isar.tags.put(
          Tag(
            tagUuid: 'r28-pre-tombstone-tag',
            name: '待删前置标',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.custom,
            mapId: mirage.id,
            updated: tOld,
          ),
        );
      });

      final rollbackPkgPath = p.join(rootDir.path, 'r28_1_rollback.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(rootDir.path, 'stage_rollback'),
          zipPath: rollbackPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'maps': [
              {
                'mapName': 'NewMapR28',
                'backgroundPath': p.basename(newRadarFile.path),
                'iconPath': '',
                'layers': [
                  {'name': 'Default', 'assetPath': '', 'sortOrder': 0},
                ],
              },
            ],
            'tags': [
              {
                'tagUuid': 'r28-pre-tombstone-tag',
                'mapName': 'Mirage',
                'name': '待删前置标',
                'colorValue': 0xFF4CAF50,
                'dimension': TagDimension.custom,
                'isSystem': false,
                'updatedAt': tOldMs,
              },
            ],
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.tag,
                'entityKey': 'r28-pre-tombstone-tag',
                'mapName': 'Mirage',
                'deletedAt': nowMs + 60000,
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: [newRadarFile.path],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );
      final rollbackPreview = await dataService.previewPackage(
        rollbackPkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(rollbackPreview, isNotNull);

      final beforePngCount = dbDir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.toLowerCase().endsWith('.png'))
          .length;

      final proxyIsar = _CloseAfterFirstWriteTxnIsar(isar);
      final proxyApplier = _buildTestImportApplier(proxyIsar);
      final msg = await proxyApplier.importFromPreview(
        rollbackPreview!,
        const <String>{},
        mode: ImportPackageMode.lanSync,
      );
      expect(msg, '数据库已关闭');

      final afterPngCount = dbDir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.toLowerCase().endsWith('.png'))
          .length;
      expect(afterPngCount, beforePngCount);
    });
  });
}

class _GateWriteTxnIsar implements Isar {
  final Isar _inner;
  final Future<void> Function() onWriteTxn;

  _GateWriteTxnIsar(this._inner, {required this.onWriteTxn});

  @override
  IsarCollection<T> collection<T>() => _inner.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) async {
    await onWriteTxn();
    return _inner.writeTxn(callback, silent: silent);
  }

  @override
  bool get isOpen => _inner.isOpen;

  @override
  String get name => _inner.name;

  @override
  String? get directory => _inner.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FailingWriteTxnIsar implements Isar {
  final Isar _inner;

  _FailingWriteTxnIsar(this._inner);

  @override
  IsarCollection<T> collection<T>() => _inner.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) {
    return Future<T>.error(StateError('simulated writeTxn failure'));
  }

  @override
  bool get isOpen => _inner.isOpen;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SingleFileGatePicker extends FilePicker {
  final String filePath;
  final Completer<void> gate = Completer<void>();
  int pickCount = 0;

  _SingleFileGatePicker(this.filePath);

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    pickCount++;
    await gate.future;
    return FilePickerResult([
      PlatformFile(name: p.basename(filePath), path: filePath, size: 10),
    ]);
  }
}

class _GateGetImportHistoryCollection implements IsarCollection<ImportHistory> {
  final IsarCollection<ImportHistory> _inner;
  final Future<void> Function() onGet;
  final bool Function() isOpenCheck;

  _GateGetImportHistoryCollection(
    this._inner, {
    required this.onGet,
    required this.isOpenCheck,
  });

  @override
  Future<ImportHistory?> get(Id id) async {
    await onGet();
    if (!isOpenCheck()) return null;
    return _inner.get(id);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _GateImportHistoryGetIsar implements Isar {
  final Isar _inner;
  final Future<void> Function() onGetHistory;

  _GateImportHistoryGetIsar(this._inner, {required this.onGetHistory});

  @override
  IsarCollection<T> collection<T>() {
    final col = _inner.collection<T>();
    if (T == ImportHistory) {
      return _GateGetImportHistoryCollection(
        col as IsarCollection<ImportHistory>,
        onGet: onGetHistory,
        isOpenCheck: () => _inner.isOpen,
      ) as IsarCollection<T>;
    }
    return col;
  }

  @override
  bool get isOpen => _inner.isOpen;

  @override
  String get name => _inner.name;

  @override
  String? get directory => _inner.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FailInsideWriteTxnIsar implements Isar {
  final Isar _inner;
  final int failOnCall;
  int _writeTxnCount = 0;

  _FailInsideWriteTxnIsar(this._inner, {this.failOnCall = 1});

  @override
  IsarCollection<T> collection<T>() => _inner.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) {
    final current = ++_writeTxnCount;
    return _inner.writeTxn(() async {
      final result = await callback();
      if (current == failOnCall) {
        throw StateError('simulated mid-txn failure #$current');
      }
      return result;
    }, silent: silent);
  }

  @override
  bool get isOpen => _inner.isOpen;

  @override
  String get name => _inner.name;

  @override
  String? get directory => _inner.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ThrowingArchiveFile extends ArchiveFile {
  _ThrowingArchiveFile(String name, int size)
      : super(name, size, const <int>[]);

  @override
  Uint8List get content => throw StateError('simulated archive read failure');
}

PackageImportApplier _buildTestImportApplier(Isar isar) {
  final mediaCleanup = MediaCleanupDelegate(isar);
  final lanSyncBuilder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
  final previewParser = PackagePreviewParser(isar, lanSyncBuilder);
  final entityUpserter = PackageImportEntityUpserter(isar);
  final tombstoneImporter = PackageTombstoneAndMapImporter(isar, mediaCleanup);
  return PackageImportApplier(
    isar,
    mediaCleanupDelegate: mediaCleanup,
    lanSyncBuilder: lanSyncBuilder,
    previewParser: previewParser,
    entityUpserter: entityUpserter,
    tombstoneAndMapImporter: tombstoneImporter,
  );
}

class _CloseOnWriteTxnCallIsar implements Isar {
  final Isar _inner;
  final int closeOnCall;
  int _writeTxnCount = 0;

  _CloseOnWriteTxnCallIsar(this._inner, {required this.closeOnCall});

  @override
  IsarCollection<T> collection<T>() => _inner.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) async {
    final current = ++_writeTxnCount;
    if (current == closeOnCall && _inner.isOpen) {
      await _inner.close();
    }
    return _inner.writeTxn(callback, silent: silent);
  }

  @override
  bool get isOpen => _inner.isOpen;

  @override
  String get name => _inner.name;

  @override
  String? get directory => _inner.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CloseAfterFirstWriteTxnIsar implements Isar {
  final Isar _inner;
  int _writeTxnCount = 0;

  _CloseAfterFirstWriteTxnIsar(this._inner);

  @override
  IsarCollection<T> collection<T>() => _inner.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) async {
    final result = await _inner.writeTxn(callback, silent: silent);
    final current = ++_writeTxnCount;
    if (current == 1 && _inner.isOpen) {
      await _inner.close();
    }
    return result;
  }

  @override
  bool get isOpen => _inner.isOpen;

  @override
  String get name => _inner.name;

  @override
  String? get directory => _inner.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
