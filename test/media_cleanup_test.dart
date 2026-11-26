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
}
