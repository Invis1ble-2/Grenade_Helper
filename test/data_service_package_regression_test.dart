import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/services/cloud_package_service.dart';
import 'package:grenade_helper/services/data/data_package_models.dart';
import 'package:grenade_helper/services/data/package_archive_codec.dart';
import 'package:grenade_helper/services/data_service.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/tag/system_tag_ensurer.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _DirectHttpOverrides extends HttpOverrides {}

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
}
