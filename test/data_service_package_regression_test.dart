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
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/cloud_packages_screen.dart';
import 'package:grenade_helper/screens/export_select_screen.dart';
import 'package:grenade_helper/screens/import_preview_screen.dart';
import 'package:grenade_helper/screens/import_screen.dart';
import 'package:grenade_helper/screens/share_screen.dart';
import 'package:grenade_helper/services/cloud_package_service.dart';
import 'package:grenade_helper/services/data/data_package_models.dart';
import 'package:grenade_helper/services/data/lan_sync_package_builder.dart';
import 'package:grenade_helper/services/data/media_cleanup_delegate.dart';
import 'package:grenade_helper/services/data/package_archive_codec.dart';
import 'package:grenade_helper/services/data/package_export_engine.dart';
import 'package:grenade_helper/services/data/package_sync_helpers.dart';
import 'package:grenade_helper/services/data/package_tombstone_and_map_importer.dart';
import 'package:grenade_helper/services/data_service.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/migration_service.dart';
import 'package:grenade_helper/services/tag/system_tag_ensurer.dart';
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
  });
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
