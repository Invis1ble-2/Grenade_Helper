import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/services/data/media_cleanup_delegate.dart';
import 'package:grenade_helper/services/data/package_sync_helpers.dart';
import 'package:grenade_helper/services/data_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/media_handle_service.dart';
import 'package:grenade_helper/services/migration_service.dart';
import 'package:grenade_helper/services/settings_service.dart';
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

  tearDown(() {
    MediaHandleService.externalReleaser = null;
  });

  test('deleteStep cascades StepMedia rows and deletes unused files only',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('gh_step_delete_');
    final isar = await _openTestIsar(tempDir, 'step_delete_test');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final uniqueImg = File(p.join(tempDir.path, 'unique.jpg'))
      ..writeAsBytesSync([1, 2, 3]);
    final uniqueVid = File(p.join(tempDir.path, 'unique.mp4'))
      ..writeAsBytesSync([4, 5, 6]);
    final sharedImg = File(p.join(tempDir.path, 'shared.jpg'))
      ..writeAsBytesSync([7, 8, 9]);

    final map = GameMap(name: 'Mirage', backgroundPath: 'assets/bg.webp');
    final layer =
        MapLayer(name: 'Default', assetPath: 'assets/radar.svg', sortOrder: 0);
    final grenade = Grenade(
        title: 'A Smoke', type: GrenadeType.smoke, xRatio: 0.5, yRatio: 0.5);
    final step1 = GrenadeStep(title: 'S1', description: 'D1', stepIndex: 0);
    final step2 = GrenadeStep(title: 'S2', description: 'D2', stepIndex: 1);
    final m1 = StepMedia(localPath: uniqueImg.path, type: MediaType.image);
    final m2 = StepMedia(localPath: uniqueVid.path, type: MediaType.video);
    final m3 = StepMedia(localPath: sharedImg.path, type: MediaType.image);
    final m4 = StepMedia(localPath: sharedImg.path, type: MediaType.image);

    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      map.layers.add(layer);
      await map.layers.save();

      await isar.grenades.put(grenade);
      grenade.layer.value = layer;
      await grenade.layer.save();

      await isar.grenadeSteps.putAll([step1, step2]);
      grenade.steps.addAll([step1, step2]);
      await grenade.steps.save();

      await isar.stepMedias.putAll([m1, m2, m3, m4]);
      step1.medias.addAll([m1, m2, m3]);
      await step1.medias.save();
      step2.medias.add(m4);
      await step2.medias.save();
    });

    final dataService = DataService(isar);
    final failed = await dataService.deleteStep(step1);

    expect(failed, isEmpty);
    expect(await isar.grenadeSteps.count(), 1);
    expect(await isar.stepMedias.count(), 1);
    expect(uniqueImg.existsSync(), isFalse);
    expect(uniqueVid.existsSync(), isFalse);
    expect(sharedImg.existsSync(), isTrue);
  });

  test('deleteStepMedia releases locked video handle before deleting file',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('gh_video_lock_');
    final isar = await _openTestIsar(tempDir, 'video_lock_test');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final videoFile = File(p.join(tempDir.path, 'locked.mp4'))
      ..writeAsBytesSync([1, 2, 3, 4]);
    RandomAccessFile? handle = await videoFile.open(mode: FileMode.append);
    final token = Object();
    var localReleased = false;
    var externalReleased = false;

    MediaHandleService.register(token, videoFile.path, () async {
      localReleased = true;
      await handle?.close();
      handle = null;
    });
    MediaHandleService.externalReleaser = (paths) async {
      externalReleased = paths.isNotEmpty;
    };
    addTearDown(() async {
      MediaHandleService.unregister(token);
      await handle?.close();
    });

    final map = GameMap(name: 'Inferno', backgroundPath: 'assets/bg.webp');
    final layer =
        MapLayer(name: 'Default', assetPath: 'assets/radar.svg', sortOrder: 0);
    final grenade = Grenade(
        title: 'B Molotov',
        type: GrenadeType.molotov,
        xRatio: 0.2,
        yRatio: 0.3);
    final step = GrenadeStep(title: 'S1', description: 'D1', stepIndex: 0);
    final media = StepMedia(localPath: videoFile.path, type: MediaType.video);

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

    final deleted = await DataService(isar).deleteStepMedia(media);

    expect(localReleased, isTrue);
    expect(externalReleased, isTrue);
    expect(deleted, isTrue);
    expect(videoFile.existsSync(), isFalse);
    expect(await isar.stepMedias.count(), 0);
  });

  test(
      'scanOrphanMediaFiles catches orphan-DB-shielded files, preserves custom maps, and skips flutter_assets',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('gh_orphan_scan_');
    final isar = await _openTestIsar(tempDir, 'orphan_scan_test');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final liveImg = File(p.join(tempDir.path, 'live.jpg'))
      ..writeAsBytesSync([1]);
    final customBg = File(p.join(tempDir.path, 'custom_bg.png'))
      ..writeAsBytesSync([2]);
    final customIcon = File(p.join(tempDir.path, 'custom_icon.svg'))
      ..writeAsBytesSync([3]);
    final customRadar = File(p.join(tempDir.path, 'custom_radar.webp'))
      ..writeAsBytesSync([4]);
    final shieldedByOrphanMedia =
        File(p.join(tempDir.path, 'from_deleted_step.jpg'))
          ..writeAsBytesSync([5]);
    final orphanWmv = File(p.join(tempDir.path, 'unused.wmv'))
      ..writeAsBytesSync([6]);
    final flutterAsset =
        File(p.join(tempDir.path, 'flutter_assets', 'assets', 'icon.png'))
          ..createSync(recursive: true)
          ..writeAsBytesSync([7]);

    final map = GameMap(
      name: 'CustomCache',
      backgroundPath: customBg.path,
      iconPath: customIcon.path,
    );
    final layer =
        MapLayer(name: 'Default', assetPath: customRadar.path, sortOrder: 0);
    final grenade = Grenade(
        title: 'Mid Smoke', type: GrenadeType.smoke, xRatio: 0.5, yRatio: 0.5);
    final liveStep =
        GrenadeStep(title: 'Live', description: 'Live', stepIndex: 0);
    final liveMedia = StepMedia(localPath: liveImg.path, type: MediaType.image);
    final orphanStep =
        GrenadeStep(title: 'OrphanStep', description: 'Dead', stepIndex: 1);
    final orphanMedia =
        StepMedia(localPath: shieldedByOrphanMedia.path, type: MediaType.image);

    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      map.layers.add(layer);
      await map.layers.save();
      await isar.grenades.put(grenade);
      grenade.layer.value = layer;
      await grenade.layer.save();
      await isar.grenadeSteps.putAll([liveStep, orphanStep]);
      grenade.steps.add(liveStep);
      await grenade.steps.save();
      await isar.stepMedias.putAll([liveMedia, orphanMedia]);
      liveStep.medias.add(liveMedia);
      await liveStep.medias.save();
    });

    final dataService = DataService(isar);
    final scan = await dataService.scanOrphanMediaFiles();
    final scannedPaths = scan.orphanFiles
        .map((e) => DataService.normalizeMediaPath(e.path))
        .toSet();

    expect(
      scannedPaths,
      equals({
        DataService.normalizeMediaPath(shieldedByOrphanMedia.path),
        DataService.normalizeMediaPath(orphanWmv.path),
      }),
    );
    expect(scan.orphanStepIds, equals([orphanStep.id]));
    expect(scan.orphanMediaIds, equals([orphanMedia.id]));

    final cleanup = await dataService.cleanupOrphanMediaFiles(
      scan.orphanFiles,
      orphanStepIds: scan.orphanStepIds,
      orphanMediaIds: scan.orphanMediaIds,
    );

    expect(cleanup.failedFiles, isEmpty);
    expect(cleanup.deletedFiles.length, 2);
    expect(cleanup.deletedStepRecords, 1);
    expect(cleanup.deletedMediaRecords, 1);

    expect(shieldedByOrphanMedia.existsSync(), isFalse);
    expect(orphanWmv.existsSync(), isFalse);
    expect(liveImg.existsSync(), isTrue);
    expect(customBg.existsSync(), isTrue);
    expect(customIcon.existsSync(), isTrue);
    expect(customRadar.existsSync(), isTrue);
    expect(flutterAsset.existsSync(), isTrue);
  });

  test('deleteGrenades cleans steps, medias, and files even when layer is null',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('gh_null_layer_');
    final isar = await _openTestIsar(tempDir, 'null_layer_test');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final img = File(p.join(tempDir.path, 'orphan_grenade.jpg'))
      ..writeAsBytesSync([1, 2]);
    final grenade = Grenade(
        title: 'Detached', type: GrenadeType.he, xRatio: 0.1, yRatio: 0.1);
    final step = GrenadeStep(title: 'S', description: 'D', stepIndex: 0);
    final media = StepMedia(localPath: img.path, type: MediaType.image);

    await isar.writeTxn(() async {
      await isar.grenades.put(grenade);
      await isar.grenadeSteps.put(step);
      grenade.steps.add(step);
      await grenade.steps.save();
      await isar.stepMedias.put(media);
      step.medias.add(media);
      await step.medias.save();
    });

    await DataService(isar).deleteGrenades([grenade]);

    expect(await isar.grenades.count(), 0);
    expect(await isar.grenadeSteps.count(), 0);
    expect(await isar.stepMedias.count(), 0);
    expect(img.existsSync(), isFalse);
  });

  test(
      'migrateMediaPathsToCurrentDirectory rewrites relocated local paths only',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('gh_migrate_paths_');
    final isar = await _openTestIsar(tempDir, 'migrate_paths_test');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final migratedMediaFile = File(p.join(tempDir.path, 'pic.jpg'))
      ..writeAsBytesSync([1]);
    final migratedBgFile = File(p.join(tempDir.path, 'bg.png'))
      ..writeAsBytesSync([2]);
    final migratedRadarFile = File(p.join(tempDir.path, 'radar.webp'))
      ..writeAsBytesSync([3]);

    final media = StepMedia(
      localPath: r'C:\OldLocation\data\pic.jpg',
      type: MediaType.image,
    );
    final customMap = GameMap(
      name: 'Custom',
      backgroundPath: r'C:\OldLocation\data\bg.png',
      iconPath: 'assets/icons/mirage_icon.svg',
    );
    final customLayer = MapLayer(
      name: 'Default',
      assetPath: r'C:\OldLocation\data\radar.webp',
      sortOrder: 0,
    );

    await isar.writeTxn(() async {
      await isar.stepMedias.put(media);
      await isar.gameMaps.put(customMap);
      await isar.mapLayers.put(customLayer);
    });

    final migratedCount =
        await MigrationService(isar).migrateMediaPathsToCurrentDirectory();

    expect(migratedCount, 3);
    final updatedMedia = await isar.stepMedias.get(media.id);
    final updatedMap = await isar.gameMaps.get(customMap.id);
    final updatedLayer = await isar.mapLayers.get(customLayer.id);

    expect(updatedMedia?.localPath, migratedMediaFile.path);
    expect(updatedMap?.backgroundPath, migratedBgFile.path);
    expect(updatedMap?.iconPath, 'assets/icons/mirage_icon.svg');
    expect(updatedLayer?.assetPath, migratedRadarFile.path);
  });

  test('SettingsService.copyDirectory skips flutter runtime and lock files',
      () async {
    final source = await Directory.systemTemp.createTemp('gh_copy_src_');
    final dest = await Directory.systemTemp.createTemp('gh_copy_dst_');
    addTearDown(() async {
      if (await source.exists()) await source.delete(recursive: true);
      if (await dest.exists()) await dest.delete(recursive: true);
    });

    File(p.join(source.path, 'default.isar')).writeAsBytesSync([1]);
    File(p.join(source.path, 'default.isar-lck')).writeAsBytesSync([2]);
    File(p.join(source.path, 'icudtl.dat')).writeAsBytesSync([3]);
    File(p.join(source.path, '12345.jpg')).writeAsBytesSync([4]);
    File(p.join(source.path, 'flutter_assets', 'kernel_blob.bin'))
      ..createSync(recursive: true)
      ..writeAsBytesSync([5]);

    await SettingsService.copyDirectory(source, dest);

    expect(File(p.join(dest.path, 'default.isar')).existsSync(), isTrue);
    expect(File(p.join(dest.path, '12345.jpg')).existsSync(), isTrue);
    expect(File(p.join(dest.path, 'default.isar-lck')).existsSync(), isFalse);
    expect(File(p.join(dest.path, 'icudtl.dat')).existsSync(), isFalse);
    expect(
        Directory(p.join(dest.path, 'flutter_assets')).existsSync(), isFalse);
  });

  test('deleteStep 删除中间步骤后将剩余步骤 stepIndex 重排为连续 0..N-1', () async {
    final tempDir =
        await Directory.systemTemp.createTemp('gh_step_reindex_reg_');
    final isar = await _openTestIsar(tempDir, 'step_reindex_reg');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final grenade = Grenade(
      title: 'A1 Smoke',
      type: GrenadeType.smoke,
      xRatio: 0.4,
      yRatio: 0.5,
    );
    final step0 = GrenadeStep(title: 'Step 0', description: 'D0', stepIndex: 0);
    final step1 = GrenadeStep(title: 'Step 1', description: 'D1', stepIndex: 1);
    final step2 = GrenadeStep(title: 'Step 2', description: 'D2', stepIndex: 2);

    await isar.writeTxn(() async {
      await isar.grenades.put(grenade);
      await isar.grenadeSteps.putAll([step0, step1, step2]);
      for (final s in [step0, step1, step2]) {
        s.grenade.value = grenade;
        await s.grenade.save();
      }
      grenade.steps.addAll([step0, step1, step2]);
      await grenade.steps.save();
    });

    await DataService(isar).deleteStep(step1);

    final remaining =
        await isar.grenadeSteps.where().sortByStepIndex().findAll();
    expect(remaining.map((s) => s.title).toList(), ['Step 0', 'Step 2']);
    expect(remaining.map((s) => s.stepIndex).toList(), [0, 1]);
  });

  test('deleteGrenades 同步删除关联 grenadeTags 并保留其他道具关联与标签定义', () async {
    final tempDir =
        await Directory.systemTemp.createTemp('gh_delete_grenade_tags_');
    final isar = await _openTestIsar(tempDir, 'delete_grenade_tags');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final gDelete = Grenade(
      title: 'To Delete',
      type: GrenadeType.flash,
      xRatio: 0.2,
      yRatio: 0.3,
    );
    final gKeep = Grenade(
      title: 'To Keep',
      type: GrenadeType.smoke,
      xRatio: 0.5,
      yRatio: 0.6,
    );
    final tagA = Tag(
      tagUuid: 'tag-a',
      name: 'A包点',
      colorValue: 0xFF4CAF50,
      dimension: TagDimension.area,
      mapId: 1,
    );
    final tagB = Tag(
      tagUuid: 'tag-b',
      name: '进攻',
      colorValue: 0xFFFF9800,
      dimension: TagDimension.phase,
      mapId: 1,
    );

    await isar.writeTxn(() async {
      await isar.grenades.putAll([gDelete, gKeep]);
      await isar.tags.putAll([tagA, tagB]);
      await isar.grenadeTags.putAll([
        GrenadeTag(grenadeId: gDelete.id, tagId: tagA.id),
        GrenadeTag(grenadeId: gDelete.id, tagId: tagB.id),
        GrenadeTag(grenadeId: gKeep.id, tagId: tagA.id),
      ]);
    });

    await DataService(isar).deleteGrenades([gDelete]);

    expect(await isar.grenades.get(gDelete.id), isNull);
    expect(await isar.grenades.get(gKeep.id), isNotNull);
    expect(
      await isar.grenadeTags.filter().grenadeIdEqualTo(gDelete.id).count(),
      0,
    );
    expect(
      await isar.grenadeTags.filter().grenadeIdEqualTo(gKeep.id).count(),
      1,
    );
    expect(await isar.tags.count(), 2);
  });

  test('MediaCleanupDelegate.scanOrphanMediaFiles 仅扫描 dataDir 顶层文件而不误判子目录',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('gh_scan_orphan_');
    final isar = await _openTestIsar(tempDir, 'scan_orphan_test');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final usedTopImg = File(p.join(tempDir.path, 'used_top.png'))
      ..writeAsBytesSync(const [1, 2, 3]);
    final orphanTopJpg = File(p.join(tempDir.path, 'orphan_top.jpg'))
      ..writeAsBytesSync(const [4, 5, 6, 7]);
    final orphanTopMp4 = File(p.join(tempDir.path, 'orphan_top.mp4'))
      ..writeAsBytesSync(const [8, 9, 10]);
    File(p.join(tempDir.path, 'notes.txt')).writeAsStringSync('ignore me');

    final userSubDir = Directory(p.join(tempDir.path, 'user_backup', 'nested'))
      ..createSync(recursive: true);
    File(p.join(userSubDir.path, 'keep_sub.png'))
        .writeAsBytesSync(const [11, 12]);
    File(p.join(userSubDir.path, 'keep_sub.mp4'))
        .writeAsBytesSync(const [13, 14]);
    final flutterAssetsDir = Directory(p.join(tempDir.path, 'flutter_assets'))
      ..createSync(recursive: true);
    File(p.join(flutterAssetsDir.path, 'asset.png'))
        .writeAsBytesSync(const [15, 16]);

    final map = GameMap(name: 'Mirage', backgroundPath: 'assets/bg.webp');
    final layer =
        MapLayer(name: 'Default', assetPath: 'assets/radar.svg', sortOrder: 0);
    final grenade = Grenade(
      title: 'Ref Grenade',
      type: GrenadeType.smoke,
      xRatio: 0.5,
      yRatio: 0.5,
    );
    final step = GrenadeStep(title: 'S1', description: 'D1', stepIndex: 0);
    final media = StepMedia(localPath: usedTopImg.path, type: MediaType.image);

    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      layer.map.value = map;
      await isar.mapLayers.put(layer);
      await layer.map.save();
      map.layers.add(layer);
      await map.layers.save();

      grenade.layer.value = layer;
      await isar.grenades.put(grenade);
      await grenade.layer.save();
      layer.grenades.add(grenade);
      await layer.grenades.save();

      step.grenade.value = grenade;
      await isar.grenadeSteps.put(step);
      await step.grenade.save();
      grenade.steps.add(step);
      await grenade.steps.save();

      media.step.value = step;
      await isar.stepMedias.put(media);
      await media.step.save();
      step.medias.add(media);
      await step.medias.save();
    });

    final result = await MediaCleanupDelegate(isar).scanOrphanMediaFiles();
    final orphanNames =
        result.orphanFiles.map((e) => p.basename(e.path)).toSet();
    expect(
      orphanNames,
      equals({p.basename(orphanTopJpg.path), p.basename(orphanTopMp4.path)}),
    );
  });

  test('MediaCleanupDelegate.deleteGrenades 删除爆点最后道具时删除孤立分组并写入墓碑', () async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = await Directory.systemTemp.createTemp('gh_orphan_group_');
    final isar = await _openTestIsar(tempDir, 'orphan_group_test');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final map = GameMap(name: 'Mirage', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    final emptyGroup = ImpactGroup(
      name: '孤立烟组',
      type: GrenadeType.smoke,
      layerId: 0,
      impactXRatio: 0.4,
      impactYRatio: 0.4,
    );
    final keepGroup = ImpactGroup(
      name: '留守火组',
      type: GrenadeType.molotov,
      layerId: 0,
      impactXRatio: 0.7,
      impactYRatio: 0.7,
    );
    late Grenade gDeleteOnly;
    late Grenade gDeleteWithSurvivor;
    late Grenade gSurvivor;

    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      layer.map.value = map;
      await isar.mapLayers.put(layer);
      await layer.map.save();
      map.layers.add(layer);
      await map.layers.save();

      emptyGroup.layerId = layer.id;
      keepGroup.layerId = layer.id;
      await isar.impactGroups.putAll([emptyGroup, keepGroup]);

      gDeleteOnly = Grenade(
        title: '最后颗烟',
        type: GrenadeType.smoke,
        xRatio: 0.2,
        yRatio: 0.2,
        uniqueId: 'del-last-smoke',
      )
        ..impactXRatio = 0.4
        ..impactYRatio = 0.4
        ..impactGroupId = emptyGroup.id;
      gDeleteWithSurvivor = Grenade(
        title: '被删火',
        type: GrenadeType.molotov,
        xRatio: 0.3,
        yRatio: 0.3,
        uniqueId: 'del-first-molly',
      )
        ..impactXRatio = 0.7
        ..impactYRatio = 0.7
        ..impactGroupId = keepGroup.id;
      gSurvivor = Grenade(
        title: '留守火',
        type: GrenadeType.molotov,
        xRatio: 0.35,
        yRatio: 0.35,
        uniqueId: 'keep-second-molly',
      )
        ..impactXRatio = 0.7
        ..impactYRatio = 0.7
        ..impactGroupId = keepGroup.id;
      await isar.grenades.putAll([gDeleteOnly, gDeleteWithSurvivor, gSurvivor]);
      for (final g in [gDeleteOnly, gDeleteWithSurvivor, gSurvivor]) {
        g.layer.value = layer;
        await g.layer.save();
        layer.grenades.add(g);
      }
      await layer.grenades.save();
    });

    final deletedCount = await MediaCleanupDelegate(isar).deleteGrenades(
      [gDeleteOnly, gDeleteWithSurvivor],
      recordSyncTombstones: true,
    );
    expect(deletedCount, 2);
    expect(await isar.impactGroups.get(emptyGroup.id), isNull);
    expect(await isar.impactGroups.get(keepGroup.id), isNotNull);

    final entityTombstones = await LanSyncLocalStore().loadEntityTombstones(
      entityTypes: [LanSyncEntityTombstoneType.impactGroup],
    );
    final deletedKey = buildImpactGroupTombstoneKey(
      mapName: 'Mirage',
      layerName: 'Default',
      type: GrenadeType.smoke,
      name: '孤立烟组',
      impactXRatio: 0.4,
      impactYRatio: 0.4,
    );
    final keptKey = buildImpactGroupTombstoneKey(
      mapName: 'Mirage',
      layerName: 'Default',
      type: GrenadeType.molotov,
      name: '留守火组',
      impactXRatio: 0.7,
      impactYRatio: 0.7,
    );
    expect(
      entityTombstones.values.any((e) => e.entityKey == deletedKey),
      isTrue,
    );
    expect(
      entityTombstones.values.any((e) => e.entityKey == keptKey),
      isFalse,
    );
  });

  test('MediaCleanupDelegate.deleteStepMedia 与 deleteStep 在道具已被删除时不复活已删道具',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('gh_no_revive_grenade_');
    final isar = await _openTestIsar(tempDir, 'no_revive_grenade');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final grenade = Grenade(
      title: '已并发删除道具',
      type: GrenadeType.smoke,
      xRatio: 0.4,
      yRatio: 0.4,
      uniqueId: 'no-revive-g1',
    );
    final step0 = GrenadeStep(title: 'S0', description: 'D0', stepIndex: 0);
    final step1 = GrenadeStep(title: 'S1', description: 'D1', stepIndex: 1);
    final mediaFile = File(p.join(tempDir.path, 'step_media.png'))
      ..writeAsBytesSync(const [1, 2, 3]);
    final media = StepMedia(
      localPath: mediaFile.path,
      type: MediaType.image,
      sortOrder: 0,
    );

    await isar.writeTxn(() async {
      await isar.grenades.put(grenade);
      await isar.grenadeSteps.putAll([step0, step1]);
      for (final s in [step0, step1]) {
        s.grenade.value = grenade;
        await s.grenade.save();
      }
      grenade.steps.addAll([step0, step1]);
      await grenade.steps.save();

      media.step.value = step0;
      await isar.stepMedias.put(media);
      await media.step.save();
      step0.medias.add(media);
      await step0.medias.save();
    });

    // 先加载关联关系，随后模拟另一异步路径已从 Isar 删除该 Grenade
    await media.step.load();
    await media.step.value!.grenade.load();
    await step1.grenade.load();
    await isar.writeTxn(() async {
      await isar.grenades.delete(grenade.id);
    });
    expect(await isar.grenades.get(grenade.id), isNull);

    final delegate = MediaCleanupDelegate(isar);
    await delegate.deleteStepMedia(media);
    expect(await isar.stepMedias.get(media.id), isNull);
    expect(await isar.grenades.get(grenade.id), isNull);

    await delegate.deleteStep(step1);
    expect(await isar.grenadeSteps.get(step1.id), isNull);
    expect(await isar.grenades.get(grenade.id), isNull);
  });

  test('R3-CORE-05: deleteAllGrenadesForMap 兜底清理孤立空 ImpactGroup 并补写墓碑',
      () async {
    SharedPreferences.setMockInitialValues({});
    final tempDir =
        await Directory.systemTemp.createTemp('gh_clear_map_orphan_groups_');
    final isar = await _openTestIsar(tempDir, 'clear_map_orphan_groups');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final map = GameMap(name: 'Mirage', backgroundPath: '');
    final emptyMap = GameMap(name: 'Inferno', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    final emptyLayer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    final orphanGroup = ImpactGroup(
      name: '遗留孤立烟组',
      type: GrenadeType.smoke,
      layerId: 0,
      impactXRatio: 0.25,
      impactYRatio: 0.35,
    );
    final attachedGroup = ImpactGroup(
      name: '正常关联火组',
      type: GrenadeType.molotov,
      layerId: 0,
      impactXRatio: 0.75,
      impactYRatio: 0.65,
    );
    final zeroGrenadeOrphanGroup = ImpactGroup(
      name: '零道具图空组',
      type: GrenadeType.flash,
      layerId: 0,
      impactXRatio: 0.5,
      impactYRatio: 0.5,
    );
    late Grenade remainingGrenade;

    await isar.writeTxn(() async {
      await isar.gameMaps.putAll([map, emptyMap]);
      layer.map.value = map;
      emptyLayer.map.value = emptyMap;
      await isar.mapLayers.putAll([layer, emptyLayer]);
      await layer.map.save();
      await emptyLayer.map.save();
      map.layers.add(layer);
      await map.layers.save();
      emptyMap.layers.add(emptyLayer);
      await emptyMap.layers.save();

      orphanGroup.layerId = layer.id;
      attachedGroup.layerId = layer.id;
      zeroGrenadeOrphanGroup.layerId = emptyLayer.id;
      await isar.impactGroups.putAll([
        orphanGroup,
        attachedGroup,
        zeroGrenadeOrphanGroup,
      ]);

      remainingGrenade = Grenade(
        title: '远端正常火',
        type: GrenadeType.molotov,
        xRatio: 0.1,
        yRatio: 0.1,
        uniqueId: 'clear-map-g1',
      )
        ..impactXRatio = 0.75
        ..impactYRatio = 0.65
        ..impactGroupId = attachedGroup.id;
      await isar.grenades.put(remainingGrenade);
      remainingGrenade.layer.value = layer;
      await remainingGrenade.layer.save();
      layer.grenades.add(remainingGrenade);
      await layer.grenades.save();
    });

    final delegate = MediaCleanupDelegate(isar);
    expect(await delegate.deleteAllGrenadesForMap(map), 1);
    expect(await delegate.deleteAllGrenadesForMap(emptyMap), 0);

    expect(await isar.impactGroups.get(orphanGroup.id), isNull);
    expect(await isar.impactGroups.get(attachedGroup.id), isNull);
    expect(await isar.impactGroups.get(zeroGrenadeOrphanGroup.id), isNull);

    final tombstones = await LanSyncLocalStore().loadEntityTombstones(
      entityTypes: [LanSyncEntityTombstoneType.impactGroup],
    );
    final orphanKey = buildImpactGroupTombstoneKey(
      mapName: 'Mirage',
      layerName: 'Default',
      type: GrenadeType.smoke,
      name: '遗留孤立烟组',
      impactXRatio: 0.25,
      impactYRatio: 0.35,
    );
    final zeroGrenadeKey = buildImpactGroupTombstoneKey(
      mapName: 'Inferno',
      layerName: 'Default',
      type: GrenadeType.flash,
      name: '零道具图空组',
      impactXRatio: 0.5,
      impactYRatio: 0.5,
    );
    expect(tombstones.values.any((e) => e.entityKey == orphanKey), isTrue);
    expect(tombstones.values.any((e) => e.entityKey == zeroGrenadeKey), isTrue);
  });

  test(
      'MAP-06 & PAGE-01: deleteImpactGroup 同步标记 hasLocalEdits 且同层有同语义分组不发墓碑，deleteGrenades 返回真实删除条数',
      () async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = await Directory.systemTemp.createTemp('gh_r8_cleanup_');
    final isar = await _openTestIsar(tempDir, 'r8_cleanup_test');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final tOld = DateTime(2026, 11, 20, 10);
    final map = GameMap(name: 'Mirage', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    late ImpactGroup dupGroupA;
    late ImpactGroup dupGroupB;
    late ImpactGroup soloGroup;
    late Grenade attachedGrenade;
    late Grenade ghostGrenade;
    late Grenade deletedTwiceGrenade;

    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      layer.map.value = map;
      await isar.mapLayers.put(layer);
      await layer.map.save();
      map.layers.add(layer);
      await map.layers.save();

      dupGroupA = ImpactGroup(
        name: 'A点烟',
        type: GrenadeType.smoke,
        layerId: layer.id,
        impactXRatio: 0.4,
        impactYRatio: 0.4,
        created: tOld,
        updated: tOld,
      );
      dupGroupB = ImpactGroup(
        name: 'A点烟',
        type: GrenadeType.smoke,
        layerId: layer.id,
        impactXRatio: 0.4,
        impactYRatio: 0.4,
        created: tOld,
        updated: tOld,
      );
      soloGroup = ImpactGroup(
        name: 'B点独组',
        type: GrenadeType.molotov,
        layerId: layer.id,
        impactXRatio: 0.8,
        impactYRatio: 0.8,
        created: tOld,
        updated: tOld,
      );
      await isar.impactGroups.putAll([dupGroupA, dupGroupB, soloGroup]);

      attachedGrenade = Grenade(
        title: '关联烟',
        type: GrenadeType.smoke,
        xRatio: 0.2,
        yRatio: 0.2,
        hasLocalEdits: false,
        uniqueId: 'r8-cleanup-g1',
        created: tOld,
        updated: tOld,
      )..impactGroupId = dupGroupA.id;
      ghostGrenade = Grenade(
        title: '并发已删道具',
        type: GrenadeType.flash,
        xRatio: 0.3,
        yRatio: 0.3,
        uniqueId: 'r8-cleanup-ghost',
        created: tOld,
        updated: tOld,
      )..impactGroupId = soloGroup.id;
      deletedTwiceGrenade = Grenade(
        title: '真实待删道具',
        type: GrenadeType.he,
        xRatio: 0.5,
        yRatio: 0.5,
        uniqueId: 'r8-cleanup-real',
        created: tOld,
        updated: tOld,
      );
      await isar.grenades.putAll([
        attachedGrenade,
        ghostGrenade,
        deletedTwiceGrenade,
      ]);
      for (final g in [attachedGrenade, ghostGrenade, deletedTwiceGrenade]) {
        g.layer.value = layer;
        await g.layer.save();
      }
    });

    // 并发提前删除 ghostGrenade，验证 deleteImpactGroup 不将其复活且 deleteGrenades 仅统计真实删除数
    await isar.writeTxn(() => isar.grenades.delete(ghostGrenade.id));

    final delegate = MediaCleanupDelegate(isar);
    await delegate.deleteImpactGroup(dupGroupA);
    final updatedAttached = await isar.grenades.get(attachedGrenade.id);
    expect(updatedAttached?.impactGroupId, isNull);
    expect(updatedAttached?.hasLocalEdits, isTrue);
    expect(updatedAttached!.updatedAt.isAfter(tOld), isTrue);

    final dupKey = buildImpactGroupTombstoneKey(
      mapName: 'Mirage',
      layerName: 'Default',
      type: GrenadeType.smoke,
      name: 'A点烟',
      impactXRatio: 0.4,
      impactYRatio: 0.4,
    );
    var tombstones = await LanSyncLocalStore().loadEntityTombstones(
      entityTypes: [LanSyncEntityTombstoneType.impactGroup],
    );
    expect(tombstones.values.any((e) => e.entityKey == dupKey), isFalse);

    await delegate.deleteImpactGroup(soloGroup);
    expect(await isar.grenades.get(ghostGrenade.id), isNull);
    final soloKey = buildImpactGroupTombstoneKey(
      mapName: 'Mirage',
      layerName: 'Default',
      type: GrenadeType.molotov,
      name: 'B点独组',
      impactXRatio: 0.8,
      impactYRatio: 0.8,
    );
    tombstones = await LanSyncLocalStore().loadEntityTombstones(
      entityTypes: [LanSyncEntityTombstoneType.impactGroup],
    );
    expect(tombstones.values.any((e) => e.entityKey == soloKey), isTrue);

    final actualDeleted = await delegate.deleteGrenades([
      ghostGrenade,
      deletedTwiceGrenade,
      deletedTwiceGrenade,
    ]);
    expect(actualDeleted, 1);
  });

  test('R12-S1-01: collectMediaReferenceSnapshot 不调用 isar.txn 且 isOpen 为 false 时兜底返回空快照',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('gh_r12_proxy_');
    final isar = await _openTestIsar(tempDir, 'r12_proxy_test');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final liveImg = File(p.join(tempDir.path, 'proxy_live.jpg'))
      ..writeAsBytesSync(const [1, 2]);
    final map = GameMap(name: 'Mirage', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    final grenade = Grenade(
      title: 'Proxy Smoke',
      type: GrenadeType.smoke,
      xRatio: 0.5,
      yRatio: 0.5,
    );
    final step = GrenadeStep(title: 'S1', description: 'D1', stepIndex: 0);
    final liveMedia = StepMedia(localPath: liveImg.path, type: MediaType.image);
    final orphanMedia = StepMedia(
      localPath: p.join(tempDir.path, 'proxy_orphan.jpg'),
      type: MediaType.image,
    );

    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      map.layers.add(layer);
      await map.layers.save();
      await isar.grenades.put(grenade);
      layer.grenades.add(grenade);
      await layer.grenades.save();
      await isar.grenadeSteps.put(step);
      grenade.steps.add(step);
      await grenade.steps.save();
      await isar.stepMedias.putAll([liveMedia, orphanMedia]);
      step.medias.add(liveMedia);
      await step.medias.save();
    });

    final proxy = _NoTxnProxyIsar(isar);
    final snapshot =
        await MediaCleanupDelegate(proxy).collectMediaReferenceSnapshot();
    expect(
      snapshot.liveReferencedPaths,
      equals({DataService.normalizeMediaPath(liveImg.path)}),
    );
    expect(snapshot.liveStepIds, equals({step.id}));
    expect(snapshot.liveMediaIds, equals({liveMedia.id}));
    expect(snapshot.orphanMediaIds, equals([orphanMedia.id]));

    proxy.forceClosed = true;
    final closedSnapshot =
        await MediaCleanupDelegate(proxy).collectMediaReferenceSnapshot();
    expect(closedSnapshot.liveReferencedPaths, isEmpty);
    expect(closedSnapshot.liveStepIds, isEmpty);
    expect(closedSnapshot.liveMediaIds, isEmpty);
    expect(closedSnapshot.orphanStepIds, isEmpty);
    expect(closedSnapshot.orphanMediaIds, isEmpty);
  });

  test('R12-S1-01: cleanupOrphanMediaFiles 并发更新后核对引用关系，不误删活记录与活媒体文件',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('gh_r12_cleanup_race_');
    final isar = await _openTestIsar(tempDir, 'r12_cleanup_race');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final reusedBeforeFile = File(p.join(tempDir.path, 'reused_before.jpg'))
      ..writeAsBytesSync(const [1]);
    final reusedDuringReleaseFile =
        File(p.join(tempDir.path, 'reused_during_release.mp4'))
          ..writeAsBytesSync(const [2]);
    final reusedRecordFile = File(p.join(tempDir.path, 'reused_record.jpg'))
      ..writeAsBytesSync(const [3]);
    final deadFile = File(p.join(tempDir.path, 'still_orphan.jpg'))
      ..writeAsBytesSync(const [4]);

    final map = GameMap(name: 'Inferno', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    final liveGrenade = Grenade(
      title: 'Live Grenade',
      type: GrenadeType.smoke,
      xRatio: 0.4,
      yRatio: 0.4,
    );
    final liveStep = GrenadeStep(title: 'LiveS', description: 'D', stepIndex: 0);
    final reusedStep =
        GrenadeStep(title: 'ReusedS', description: 'D', stepIndex: 1);
    final deadStep =
        GrenadeStep(title: 'DeadS', description: 'D', stepIndex: 2);
    final reusedMedia =
        StepMedia(localPath: reusedRecordFile.path, type: MediaType.image);
    final deadMedia =
        StepMedia(localPath: deadFile.path, type: MediaType.image);

    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      map.layers.add(layer);
      await map.layers.save();
      await isar.grenades.put(liveGrenade);
      layer.grenades.add(liveGrenade);
      await layer.grenades.save();
      await isar.grenadeSteps.putAll([liveStep, reusedStep, deadStep]);
      liveGrenade.steps.add(liveStep);
      await liveGrenade.steps.save();
      await isar.stepMedias.putAll([reusedMedia, deadMedia]);
    });

    final delegate = MediaCleanupDelegate(isar);
    final scan = await delegate.scanOrphanMediaFiles();
    expect(
      scan.orphanStepIds.toSet(),
      equals({reusedStep.id, deadStep.id}),
    );
    expect(
      scan.orphanMediaIds.toSet(),
      equals({reusedMedia.id, deadMedia.id}),
    );

    // 模拟弹窗确认期间并发重新引用了部分孤儿步骤、孤儿媒体及磁盘文件
    await isar.writeTxn(() async {
      final newMedia = StepMedia(
        localPath: reusedBeforeFile.path,
        type: MediaType.image,
      );
      await isar.stepMedias.put(newMedia);
      liveStep.medias.addAll([reusedMedia, newMedia]);
      await liveStep.medias.save();
      liveGrenade.steps.add(reusedStep);
      await liveGrenade.steps.save();
    });

    // 模拟在释放句柄让出事件循环期间，另一路径将媒体文件写入活引用
    var injectedDuringRelease = false;
    MediaHandleService.externalReleaser = (paths) async {
      if (injectedDuringRelease) return;
      final normalizedTarget =
          DataService.normalizeMediaPath(reusedDuringReleaseFile.path);
      if (paths
          .any((e) => DataService.normalizeMediaPath(e) == normalizedTarget)) {
        injectedDuringRelease = true;
        await isar.writeTxn(() async {
          final m = StepMedia(
            localPath: reusedDuringReleaseFile.path,
            type: MediaType.video,
          );
          await isar.stepMedias.put(m);
          liveStep.medias.add(m);
          await liveStep.medias.save();
        });
      }
    };

    final cleanup = await delegate.cleanupOrphanMediaFiles(
      scan.orphanFiles,
      orphanStepIds: scan.orphanStepIds,
      orphanMediaIds: scan.orphanMediaIds,
    );

    expect(cleanup.deletedStepRecords, 1);
    expect(cleanup.deletedMediaRecords, 1);
    expect(cleanup.failedFiles, isEmpty);
    expect(
      cleanup.deletedFiles
          .map((e) => DataService.normalizeMediaPath(e.path))
          .toList(),
      equals([DataService.normalizeMediaPath(deadFile.path)]),
    );
    expect(await isar.grenadeSteps.get(reusedStep.id), isNotNull);
    expect(await isar.stepMedias.get(reusedMedia.id), isNotNull);
    expect(await isar.grenadeSteps.get(deadStep.id), isNull);
    expect(await isar.stepMedias.get(deadMedia.id), isNull);
    expect(deadFile.existsSync(), isFalse);
    expect(reusedBeforeFile.existsSync(), isTrue);
    expect(reusedRecordFile.existsSync(), isTrue);
    expect(reusedDuringReleaseFile.existsSync(), isTrue);
  });

  test('R12-S1-02: deleteGrenades 在写事务内重载步骤与媒体，不遗留并发新增的孤儿记录与媒体文件',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('gh_r12_delete_grenades_');
    final isar = await _openTestIsar(tempDir, 'r12_delete_grenades');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final imgInitial = File(p.join(tempDir.path, 'initial.jpg'))
      ..writeAsBytesSync(const [1]);
    final imgConcurrent = File(p.join(tempDir.path, 'concurrent.jpg'))
      ..writeAsBytesSync(const [2]);
    final imgShared = File(p.join(tempDir.path, 'shared_keep.jpg'))
      ..writeAsBytesSync(const [3]);

    final map = GameMap(name: 'Dust2', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    final targetGrenade = Grenade(
      title: 'Target',
      type: GrenadeType.smoke,
      xRatio: 0.3,
      yRatio: 0.3,
    );
    final otherGrenade = Grenade(
      title: 'Other',
      type: GrenadeType.flash,
      xRatio: 0.6,
      yRatio: 0.6,
    );
    final initialStep =
        GrenadeStep(title: 'S0', description: 'D0', stepIndex: 0);
    final initialMedia =
        StepMedia(localPath: imgInitial.path, type: MediaType.image);
    final otherStep =
        GrenadeStep(title: 'OtherS0', description: 'OD0', stepIndex: 0);
    final otherSharedMedia =
        StepMedia(localPath: imgShared.path, type: MediaType.image);

    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      map.layers.add(layer);
      await map.layers.save();
      await isar.grenades.putAll([targetGrenade, otherGrenade]);
      targetGrenade.layer.value = layer;
      otherGrenade.layer.value = layer;
      await targetGrenade.layer.save();
      await otherGrenade.layer.save();
      layer.grenades.addAll([targetGrenade, otherGrenade]);
      await layer.grenades.save();

      await isar.grenadeSteps.putAll([initialStep, otherStep]);
      targetGrenade.steps.add(initialStep);
      await targetGrenade.steps.save();
      otherGrenade.steps.add(otherStep);
      await otherGrenade.steps.save();

      await isar.stepMedias.putAll([initialMedia, otherSharedMedia]);
      initialStep.medias.add(initialMedia);
      await initialStep.medias.save();
      otherStep.medias.add(otherSharedMedia);
      await otherStep.medias.save();
    });

    // 预加载陈旧步骤快照，随后并发写入新步骤与媒体再调用 deleteGrenades
    await targetGrenade.steps.load();
    final concurrentStep =
        GrenadeStep(title: 'S1', description: 'D1', stepIndex: 1);
    final concurrentMedia =
        StepMedia(localPath: imgConcurrent.path, type: MediaType.image);
    final concurrentSharedMedia =
        StepMedia(localPath: imgShared.path, type: MediaType.image);

    await isar.writeTxn(() async {
      final fresh = await isar.grenades.get(targetGrenade.id);
      expect(fresh, isNotNull);
      await isar.grenadeSteps.put(concurrentStep);
      fresh!.steps.add(concurrentStep);
      await fresh.steps.save();
      await isar.stepMedias.putAll([concurrentMedia, concurrentSharedMedia]);
      concurrentStep.medias.addAll([concurrentMedia, concurrentSharedMedia]);
      await concurrentStep.medias.save();
    });

    final deletedCount = await MediaCleanupDelegate(isar).deleteGrenades(
      [targetGrenade],
      recordSyncTombstones: false,
    );

    expect(deletedCount, 1);
    expect(await isar.grenades.get(targetGrenade.id), isNull);
    expect(await isar.grenadeSteps.get(initialStep.id), isNull);
    expect(await isar.grenadeSteps.get(concurrentStep.id), isNull);
    expect(await isar.stepMedias.get(initialMedia.id), isNull);
    expect(await isar.stepMedias.get(concurrentMedia.id), isNull);
    expect(await isar.stepMedias.get(concurrentSharedMedia.id), isNull);
    expect(imgInitial.existsSync(), isFalse);
    expect(imgConcurrent.existsSync(), isFalse);
    expect(imgShared.existsSync(), isTrue);
    expect(await isar.grenades.get(otherGrenade.id), isNotNull);
    expect(await isar.stepMedias.get(otherSharedMedia.id), isNotNull);
  });

  test('R24-S1-01: 数据库关闭后清理与扫描媒体均安全中止，不误判孤儿或删除存活媒体文件', () async {
    final tempDir =
        await Directory.systemTemp.createTemp('gh_r24_closed_guard_');
    var isarClosed = false;
    final isar = await _openTestIsar(tempDir, 'r24_closed_guard');
    addTearDown(() async {
      if (!isarClosed && isar.isOpen) {
        await isar.close(deleteFromDisk: true);
      }
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final liveImg = File(p.join(tempDir.path, 'live_keep.jpg'))
      ..writeAsBytesSync(const [1, 2, 3]);
    final extraImg = File(p.join(tempDir.path, 'extra_keep.jpg'))
      ..writeAsBytesSync(const [4, 5, 6]);
    final map = GameMap(name: 'Mirage', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    final grenade = Grenade(
      title: 'Live Smoke',
      type: GrenadeType.smoke,
      xRatio: 0.5,
      yRatio: 0.5,
    );
    final step = GrenadeStep(title: 'S1', description: 'D1', stepIndex: 0);
    final liveMedia = StepMedia(localPath: liveImg.path, type: MediaType.image);

    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      map.layers.add(layer);
      await map.layers.save();
      await isar.grenades.put(grenade);
      layer.grenades.add(grenade);
      await layer.grenades.save();
      await isar.grenadeSteps.put(step);
      grenade.steps.add(step);
      await grenade.steps.save();
      await isar.stepMedias.put(liveMedia);
      step.medias.add(liveMedia);
      await step.medias.save();
    });

    final proxy = _NoTxnProxyIsar(isar)..forceClosed = true;
    final closedProxyDelegate = MediaCleanupDelegate(proxy);

    final scanClosed = await closedProxyDelegate.scanOrphanMediaFiles();
    expect(scanClosed.orphanFiles, isEmpty);
    expect(scanClosed.orphanStepIds, isEmpty);
    expect(scanClosed.orphanMediaIds, isEmpty);

    expect(
      await closedProxyDelegate.deleteMediaFileIfUnused(liveImg.path),
      isFalse,
    );
    expect(
      await closedProxyDelegate.deleteMediaFileIfUnused(extraImg.path),
      isFalse,
    );
    expect(
      await closedProxyDelegate.deleteMediaFilesIfUnused([
        liveImg.path,
        extraImg.path,
      ]),
      equals([liveImg.path, extraImg.path]),
    );
    expect(liveImg.existsSync(), isTrue);
    expect(extraImg.existsSync(), isTrue);

    // 验证 releasePaths 异步释放句柄期间关库时同样不会执行磁盘删除
    proxy.forceClosed = false;
    MediaHandleService.externalReleaser = (_) async {
      proxy.forceClosed = true;
    };
    expect(
      await closedProxyDelegate.deleteMediaFileIfUnused(extraImg.path),
      isFalse,
    );
    expect(extraImg.existsSync(), isTrue);

    proxy.forceClosed = false;
    expect(
      await closedProxyDelegate.deleteMediaFilesIfUnused([extraImg.path]),
      equals([extraImg.path]),
    );
    expect(extraImg.existsSync(), isTrue);

    MediaHandleService.externalReleaser = null;
    await isar.close();
    isarClosed = true;

    final realClosedDelegate = MediaCleanupDelegate(isar);
    final realScanClosed = await realClosedDelegate.scanOrphanMediaFiles();
    expect(realScanClosed.orphanFiles, isEmpty);
    expect(
      await realClosedDelegate.deleteMediaFileIfUnused(liveImg.path),
      isFalse,
    );
    expect(
      await realClosedDelegate.deleteMediaFilesIfUnused([liveImg.path]),
      equals([liveImg.path]),
    );
    expect(liveImg.existsSync(), isTrue);
    expect(extraImg.existsSync(), isTrue);
  });

  test(
      'R41-C4: deleteStepMedia 与 deleteStep 删除导入道具媒体与步骤后立即同步更新库内与内存 hasLocalEdits 及 updatedAt',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('gh_r41_c4_');
    final isar = await _openTestIsar(tempDir, 'r41_c4_test');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final mediaImg = File(p.join(tempDir.path, 'imported_media.jpg'))
      ..writeAsBytesSync(const [1, 2, 3]);
    final stepVid = File(p.join(tempDir.path, 'imported_step.mp4'))
      ..writeAsBytesSync(const [4, 5, 6]);
    final tOld = DateTime(2026, 11, 1, 8);

    final map = GameMap(name: 'Mirage', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    final grenadeForMedia = Grenade(
      title: '导入道具-删媒体',
      type: GrenadeType.smoke,
      xRatio: 0.3,
      yRatio: 0.4,
      isImported: true,
      hasLocalEdits: false,
      uniqueId: 'r41-c4-media',
      created: tOld,
      updated: tOld,
    );
    final stepForMedia =
        GrenadeStep(title: 'SM', description: 'DM', stepIndex: 0);
    final mediaToDelete =
        StepMedia(localPath: mediaImg.path, type: MediaType.image);

    final grenadeForStep = Grenade(
      title: '导入道具-删步骤',
      type: GrenadeType.molotov,
      xRatio: 0.6,
      yRatio: 0.7,
      isImported: true,
      hasLocalEdits: false,
      uniqueId: 'r41-c4-step',
      created: tOld,
      updated: tOld,
    );
    final stepToDelete =
        GrenadeStep(title: 'S0', description: 'D0', stepIndex: 0);
    final stepKept = GrenadeStep(title: 'S1', description: 'D1', stepIndex: 1);
    final stepMediaToDelete =
        StepMedia(localPath: stepVid.path, type: MediaType.video);

    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      map.layers.add(layer);
      await map.layers.save();

      await isar.grenades.putAll([grenadeForMedia, grenadeForStep]);
      for (final g in [grenadeForMedia, grenadeForStep]) {
        g.layer.value = layer;
        await g.layer.save();
      }
      layer.grenades.addAll([grenadeForMedia, grenadeForStep]);
      await layer.grenades.save();

      await isar.grenadeSteps.putAll([stepForMedia, stepToDelete, stepKept]);
      stepForMedia.grenade.value = grenadeForMedia;
      await stepForMedia.grenade.save();
      grenadeForMedia.steps.add(stepForMedia);
      await grenadeForMedia.steps.save();

      for (final s in [stepToDelete, stepKept]) {
        s.grenade.value = grenadeForStep;
        await s.grenade.save();
      }
      grenadeForStep.steps.addAll([stepToDelete, stepKept]);
      await grenadeForStep.steps.save();

      await isar.stepMedias.putAll([mediaToDelete, stepMediaToDelete]);
      mediaToDelete.step.value = stepForMedia;
      await mediaToDelete.step.save();
      stepForMedia.medias.add(mediaToDelete);
      await stepForMedia.medias.save();

      stepMediaToDelete.step.value = stepToDelete;
      await stepMediaToDelete.step.save();
      stepToDelete.medias.add(stepMediaToDelete);
      await stepToDelete.medias.save();
    });

    final delegate = MediaCleanupDelegate(isar);

    // 验证在后续 releasePaths 异步等待句柄释放期间，库内与内存已同步落盘
    var mediaCheckedDuringRelease = false;
    MediaHandleService.externalReleaser = (_) async {
      final dbGrenade = await isar.grenades.get(grenadeForMedia.id);
      expect(dbGrenade?.hasLocalEdits, isTrue);
      expect(dbGrenade!.updatedAt.isAfter(tOld), isTrue);
      expect(grenadeForMedia.hasLocalEdits, isTrue);
      expect(grenadeForMedia.updatedAt, equals(dbGrenade.updatedAt));
      mediaCheckedDuringRelease = true;
    };

    final deletedMedia = await delegate.deleteStepMedia(mediaToDelete);
    expect(deletedMedia, isTrue);
    expect(mediaCheckedDuringRelease, isTrue);
    expect(mediaImg.existsSync(), isFalse);
    final persistedAfterMedia = await isar.grenades.get(grenadeForMedia.id);
    expect(persistedAfterMedia?.hasLocalEdits, isTrue);
    expect(persistedAfterMedia!.updatedAt.isAfter(tOld), isTrue);
    expect(grenadeForMedia.hasLocalEdits, isTrue);
    expect(grenadeForMedia.updatedAt, equals(persistedAfterMedia.updatedAt));

    var stepCheckedDuringRelease = false;
    MediaHandleService.externalReleaser = (_) async {
      final dbGrenade = await isar.grenades.get(grenadeForStep.id);
      expect(dbGrenade?.hasLocalEdits, isTrue);
      expect(dbGrenade!.updatedAt.isAfter(tOld), isTrue);
      expect(grenadeForStep.hasLocalEdits, isTrue);
      expect(grenadeForStep.updatedAt, equals(dbGrenade.updatedAt));
      stepCheckedDuringRelease = true;
    };

    final failedPaths = await delegate.deleteStep(stepToDelete);
    expect(failedPaths, isEmpty);
    expect(stepCheckedDuringRelease, isTrue);
    expect(stepVid.existsSync(), isFalse);
    final persistedAfterStep = await isar.grenades.get(grenadeForStep.id);
    expect(persistedAfterStep?.hasLocalEdits, isTrue);
    expect(persistedAfterStep!.updatedAt.isAfter(tOld), isTrue);
    expect(grenadeForStep.hasLocalEdits, isTrue);
    expect(grenadeForStep.updatedAt, equals(persistedAfterStep.updatedAt));
    final reindexedKept = await isar.grenadeSteps.get(stepKept.id);
    expect(reindexedKept?.stepIndex, 0);
  });

  test(
      'R58-B3-01: MediaCleanupDelegate 入口关库、writeTxn 间隙关库收敛且开库 IsarError 原样抛出',
      () async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = await Directory.systemTemp.createTemp('gh_r58_b3_01_');
    final isar = await _openTestIsar(tempDir, 'r58_b3_01');
    var isarClosed = false;
    addTearDown(() async {
      if (!isarClosed && isar.isOpen) {
        await isar.close(deleteFromDisk: true);
      } else if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final mediaImg = File(p.join(tempDir.path, 'r58_media.jpg'))
      ..writeAsBytesSync(const [1, 2, 3]);
    final stepImg = File(p.join(tempDir.path, 'r58_step.jpg'))
      ..writeAsBytesSync(const [4, 5, 6]);
    final orphanFile = File(p.join(tempDir.path, 'r58_orphan.jpg'))
      ..writeAsBytesSync(const [7, 8, 9]);

    final map = GameMap(name: 'Dust2', backgroundPath: '');
    final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
    final group = ImpactGroup(
      name: '中门烟组',
      type: GrenadeType.smoke,
      impactXRatio: 0.5,
      impactYRatio: 0.5,
      layerId: 0,
    );
    final grenade = Grenade(
      title: 'R58测试烟',
      type: GrenadeType.smoke,
      xRatio: 0.2,
      yRatio: 0.3,
      uniqueId: 'r58-b3-01-g',
    )
      ..impactXRatio = 0.5
      ..impactYRatio = 0.5;
    final step = GrenadeStep(title: 'S0', description: 'D0', stepIndex: 0);
    final media = StepMedia(localPath: mediaImg.path, type: MediaType.image);
    final stepMedia = StepMedia(localPath: stepImg.path, type: MediaType.image);
    final orphanStep =
        GrenadeStep(title: 'Orphan', description: 'Dead', stepIndex: 9);

    await isar.writeTxn(() async {
      await isar.gameMaps.put(map);
      await isar.mapLayers.put(layer);
      layer.map.value = map;
      await layer.map.save();
      map.layers.add(layer);
      await map.layers.save();

      group.layerId = layer.id;
      await isar.impactGroups.put(group);

      grenade.impactGroupId = group.id;
      await isar.grenades.put(grenade);
      grenade.layer.value = layer;
      await grenade.layer.save();
      layer.grenades.add(grenade);
      await layer.grenades.save();

      await isar.grenadeSteps.putAll([step, orphanStep]);
      step.grenade.value = grenade;
      await step.grenade.save();
      grenade.steps.add(step);
      await grenade.steps.save();

      await isar.stepMedias.putAll([media, stepMedia]);
      media.step.value = step;
      await media.step.save();
      stepMedia.step.value = step;
      await stepMedia.step.save();
      step.medias.addAll([media, stepMedia]);
      await step.medias.save();
    });

    final proxy = _R58CleanupProxyIsar(isar);
    final delegate = MediaCleanupDelegate(proxy);

    // 1) 开库状态下发生 IsarError 必须原样向外抛出
    proxy.throwOnWriteTxn = true;
    await expectLater(delegate.deleteStepMedia(media), throwsA(isA<IsarError>()));
    await expectLater(delegate.deleteStep(step), throwsA(isA<IsarError>()));
    await expectLater(
      delegate.cleanupOrphanMediaFiles(
        [OrphanMediaFileEntry(path: orphanFile.path, sizeBytes: 3)],
        orphanStepIds: [orphanStep.id],
      ),
      throwsA(isA<IsarError>()),
    );
    await expectLater(
      delegate.deleteGrenades([grenade]),
      throwsA(isA<IsarError>()),
    );
    await expectLater(
      delegate.deleteAllGrenadesForMap(map),
      throwsA(isA<IsarError>()),
    );
    await expectLater(
      delegate.deleteImpactGroup(group),
      throwsA(isA<IsarError>()),
    );

    // 2) 跨 writeTxn 异步间隙模拟关库后抛 IsarError 必须安全收敛且不删磁盘文件
    proxy.closeBeforeThrow = true;
    expect(await delegate.deleteStepMedia(media), isFalse);
    proxy.forceClosed = false;
    expect(
      await delegate.deleteStep(step),
      containsAll([mediaImg.path, stepImg.path]),
    );
    proxy.forceClosed = false;
    final cleanupClosed = await delegate.cleanupOrphanMediaFiles(
      [OrphanMediaFileEntry(path: orphanFile.path, sizeBytes: 3)],
      orphanStepIds: [orphanStep.id],
    );
    expect(cleanupClosed.deletedFiles, isEmpty);
    expect(cleanupClosed.failedFiles, isEmpty);
    proxy.forceClosed = false;
    expect(await delegate.deleteGrenades([grenade]), 0);
    proxy.forceClosed = false;
    expect(await delegate.deleteAllGrenadesForMap(map), 0);
    proxy.forceClosed = false;
    await delegate.deleteImpactGroup(group);

    expect(mediaImg.existsSync(), isTrue);
    expect(stepImg.existsSync(), isTrue);
    expect(orphanFile.existsSync(), isTrue);
    expect(await isar.grenades.count(), 1);
    expect(await isar.impactGroups.count(), 1);

    // 3) 真实关库后入口调用全部安全收口
    await isar.close();
    isarClosed = true;
    final closedDelegate = MediaCleanupDelegate(isar);
    expect(await closedDelegate.deleteStepMedia(media), isFalse);
    expect(await closedDelegate.deleteStep(step), isEmpty);
    final closedCleanup = await closedDelegate.cleanupOrphanMediaFiles(
      [OrphanMediaFileEntry(path: orphanFile.path, sizeBytes: 3)],
      orphanStepIds: [orphanStep.id],
    );
    expect(closedCleanup.deletedFiles, isEmpty);
    expect(await closedDelegate.deleteGrenades([grenade]), 0);
    expect(await closedDelegate.deleteAllGrenadesForMap(map), 0);
    await closedDelegate.deleteImpactGroup(group);
    expect(mediaImg.existsSync(), isTrue);
    expect(stepImg.existsSync(), isTrue);
    expect(orphanFile.existsSync(), isTrue);
  });
}

class _R58CleanupProxyIsar implements Isar {
  final Isar _inner;
  bool forceClosed = false;
  bool throwOnWriteTxn = false;
  bool closeBeforeThrow = false;

  _R58CleanupProxyIsar(this._inner);

  @override
  IsarCollection<T> collection<T>() => _inner.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) async {
    if (throwOnWriteTxn) {
      if (closeBeforeThrow) {
        forceClosed = true;
      }
      throw IsarError('Simulated writeTxn IsarError');
    }
    return _inner.writeTxn(callback, silent: silent);
  }

  @override
  bool get isOpen => !forceClosed && _inner.isOpen;

  @override
  String get name => _inner.name;

  @override
  String? get directory => _inner.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoTxnProxyIsar implements Isar {
  final Isar _inner;
  bool forceClosed = false;

  _NoTxnProxyIsar(this._inner);

  @override
  IsarCollection<T> collection<T>() => _inner.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) =>
      _inner.writeTxn(callback, silent: silent);

  @override
  bool get isOpen => !forceClosed && _inner.isOpen;

  @override
  String get name => _inner.name;

  @override
  String? get directory => _inner.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
