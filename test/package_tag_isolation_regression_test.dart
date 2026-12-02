import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/main.dart' show globalOverlayServer;
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/grenade_preview_screen.dart';
import 'package:grenade_helper/screens/import_preview/import_preview_items.dart';
import 'package:grenade_helper/screens/import_preview/import_preview_map_selection_view.dart';
import 'package:grenade_helper/screens/import_preview_screen.dart';
import 'package:grenade_helper/services/data/data_package_models.dart';
import 'package:grenade_helper/services/data/data_sync_and_media_models.dart';
import 'package:grenade_helper/services/data/lan_sync_package_builder.dart';
import 'package:grenade_helper/services/data/media_cleanup_delegate.dart';
import 'package:grenade_helper/services/data/package_archive_codec.dart';
import 'package:grenade_helper/services/data/package_conflict_collector.dart';
import 'package:grenade_helper/services/data/package_export_engine.dart';
import 'package:grenade_helper/services/data/package_import_entity_upserter.dart';
import 'package:grenade_helper/services/data/package_sync_helpers.dart';
import 'package:grenade_helper/services/data/package_tombstone_and_map_importer.dart';
import 'package:grenade_helper/services/data_service.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/overlay_ipc_server.dart';
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/tag/system_tag_ensurer.dart';
import 'package:grenade_helper/widgets/map_icon.dart';
import 'package:grenade_helper/widgets/tag_editor/tag_role_helpers.dart';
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

Future<(GameMap, MapLayer)> _createMapWithDefaultLayer(
  Isar isar,
  String mapName,
) async {
  final map = GameMap(name: mapName, backgroundPath: '');
  final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
  await isar.writeTxn(() async {
    await isar.gameMaps.put(map);
    await isar.mapLayers.put(layer);
    map.layers.add(layer);
    await map.layers.save();
  });
  return (map, layer);
}

void main() {
  setUpAll(() async {
    await _initIsarCoreForTest();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test(
      'PackagePreviewParser 与 PackageConflictCollector 按 (mapId, tagUuid) 隔离跨图同 UUID',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('gh_cross_map_uuid_');
    final isar = await _openTestIsar(tempDir, 'cross_map_uuid');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final (mapA, layerA) = await _createMapWithDefaultLayer(isar, 'MapA');
    final (mapB, layerB) = await _createMapWithDefaultLayer(isar, 'MapB');
    final tSame = DateTime(2026, 11, 24, 12);
    const sharedUuid = 'cross-map-shared-uuid';
    const areaStrokes = '[{"isShape":true,"points":[{"x":0.1,"y":0.1}]}]';

    // 仅在 MapA 预置与包中 MapB 完全同 UUID 同内容同时间戳的标签和区域
    late Tag tagOnA;
    late MapArea areaOnA;
    await isar.writeTxn(() async {
      tagOnA = Tag(
        tagUuid: sharedUuid,
        name: '共享包点',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.area,
        isSystem: false,
        mapId: mapA.id,
        updated: tSame,
      );
      await isar.tags.put(tagOnA);
      areaOnA = MapArea(
        name: '共享包点',
        colorValue: 0xFF4CAF50,
        strokes: areaStrokes,
        mapId: mapA.id,
        layerId: layerA.id,
        tagId: tagOnA.id,
        createdAt: tSame,
        updated: tSame,
      );
      await isar.mapAreas.put(areaOnA);
    });

    final pkgPath = p.join(tempDir.path, 'map_b_only.cs2pkg');
    final payload = jsonEncode({
      'schemaVersion': exportSchemaVersion,
      'tags': [
        {
          'tagUuid': sharedUuid,
          'mapName': 'MapB',
          'name': '共享包点',
          'dimension': TagDimension.area,
          'colorValue': 0xFF4CAF50,
          'isSystem': false,
          'updatedAt': tSame.millisecondsSinceEpoch,
        },
      ],
      'areas': [
        {
          'tagUuid': sharedUuid,
          'mapName': 'MapB',
          'layerName': 'Default',
          'name': '共享包点',
          'colorValue': 0xFF4CAF50,
          'strokes': areaStrokes,
          'createdAt': tSame.millisecondsSinceEpoch,
          'updatedAt': tSame.millisecondsSinceEpoch,
        },
      ],
      'grenades': [
        {
          'uniqueId': 'g-map-b-1',
          'mapName': 'MapB',
          'layerName': 'Default',
          'title': 'B图烟',
          'type': GrenadeType.smoke,
          'team': TeamType.t,
          'x': 0.2,
          'y': 0.3,
          'tagUuids': [sharedUuid],
          'steps': <Map<String, dynamic>>[],
          'createdAt': tSame.millisecondsSinceEpoch,
          'updatedAt': tSame.millisecondsSinceEpoch,
        },
      ],
    });
    final encoder = ZipFileEncoder();
    encoder.create(pkgPath);
    encoder.addArchiveFile(ArchiveFile.string('data.json', payload));
    await encoder.close();

    final dataService = DataService(isar);
    final preview = await dataService.previewPackage(pkgPath);
    expect(preview, isNotNull);
    expect(preview!.changedTagCount, 1);
    expect(preview.changedAreaCount, 1);

    final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
    final collector = PackageConflictCollector(isar, builder);

    // MapB 尚无该标签与区域，不得误命中 MapA 产生冲突
    final tagBundleNoMapB =
        await collector.collectTagConflicts(preview, {'g-map-b-1'});
    expect(tagBundleNoMapB.tagConflicts, isEmpty);
    expect(tagBundleNoMapB.localTagByUuid, isEmpty);

    final areaConflictsNoMapB = await collector.collectAreaConflicts(
      preview,
      {'g-map-b-1'},
      tagResolutions: const {},
    );
    expect(areaConflictsNoMapB, isEmpty);

    // 在 MapB 添加同 UUID 但内容不同且同时间戳的标签与区域，应准确命中 MapB 冲突
    late Tag tagOnB;
    await isar.writeTxn(() async {
      tagOnB = Tag(
        tagUuid: sharedUuid,
        name: 'B图旧冲突名',
        colorValue: 0xFFE91E63,
        dimension: TagDimension.area,
        isSystem: false,
        mapId: mapB.id,
        updated: tSame,
      );
      await isar.tags.put(tagOnB);
      final areaOnB = MapArea(
        name: 'B图旧冲突名',
        colorValue: 0xFFE91E63,
        strokes: '[{"isShape":true,"points":[{"x":0.8,"y":0.8}]}]',
        mapId: mapB.id,
        layerId: layerB.id,
        tagId: tagOnB.id,
        createdAt: tSame,
        updated: tSame,
      );
      await isar.mapAreas.put(areaOnB);
    });

    final tagBundleWithMapB =
        await collector.collectTagConflicts(preview, {'g-map-b-1'});
    expect(tagBundleWithMapB.tagConflicts, hasLength(1));
    expect(tagBundleWithMapB.tagConflicts.single.localTag.id, tagOnB.id);
    expect(tagBundleWithMapB.localTagByUuid[sharedUuid]?.id, tagOnB.id);

    final areaConflictsWithMapB = await collector.collectAreaConflicts(
      preview,
      {'g-map-b-1'},
      tagResolutions: const {sharedUuid: ImportTagConflictResolution.shared},
    );
    expect(areaConflictsWithMapB, hasLength(1));
    expect(areaConflictsWithMapB.single.mapName, 'MapB');
    expect(areaConflictsWithMapB.single.tagUuid, sharedUuid);
  });

  test(
      'PackageImportEntityUpserter.upsertTagsForImport 跨图同 UUID 不串图并隔离语义匹配与兜底查询',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('gh_upsert_cross_map_');
    final isar = await _openTestIsar(tempDir, 'upsert_cross_map');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final (mapA, _) = await _createMapWithDefaultLayer(isar, 'MapA');
    final (mapB, _) = await _createMapWithDefaultLayer(isar, 'MapB');
    final tOld = DateTime(2026, 11, 24, 10);
    final tNew = tOld.add(const Duration(minutes: 10));
    const uuidCreate = 'uuid-occupied-by-a-create';
    const uuidSemantic = 'uuid-occupied-by-a-semantic';
    const uuidNoMeta = 'uuid-no-tags-meta';

    late Tag tagA1;
    late Tag tagA2;
    late Tag tagBSemantic;
    late Tag tagANoMeta;
    await isar.writeTxn(() async {
      tagA1 = Tag(
        tagUuid: uuidCreate,
        name: 'A占用新建',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.custom,
        mapId: mapA.id,
        updated: tOld,
      );
      tagA2 = Tag(
        tagUuid: uuidSemantic,
        name: 'A占用语义',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.custom,
        mapId: mapA.id,
        updated: tOld,
      );
      tagBSemantic = Tag(
        tagUuid: 'b-original-uuid',
        name: '同语义标签',
        colorValue: 0xFF607D8B,
        dimension: TagDimension.purpose,
        mapId: mapB.id,
        updated: tOld,
      );
      tagANoMeta = Tag(
        tagUuid: uuidNoMeta,
        name: 'A无元数据兜底',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.custom,
        mapId: mapA.id,
        updated: tOld,
      );
      await isar.tags.putAll([tagA1, tagA2, tagBSemantic, tagANoMeta]);
    });

    final upserter = PackageImportEntityUpserter(isar);
    final previewWithMeta = PackagePreviewResult(
      grenadesByMap: const {},
      filePath: 'meta.cs2pkg',
      memoryImages: const {},
      schemaVersion: exportSchemaVersion,
      tagsByUuid: {
        uuidCreate: PackageTagData(
          tagUuid: uuidCreate,
          mapName: 'MapB',
          name: 'B全新标签',
          dimension: TagDimension.custom,
          colorValue: 0xFFFF9800,
          isSystem: false,
          updatedAt: tNew.millisecondsSinceEpoch,
        ),
        uuidSemantic: PackageTagData(
          tagUuid: uuidSemantic,
          mapName: 'MapB',
          name: '同语义标签',
          dimension: TagDimension.purpose,
          colorValue: 0xFF00BCD4,
          isSystem: false,
          updatedAt: tNew.millisecondsSinceEpoch,
        ),
      },
    );

    final mapped = await upserter.upsertTagsForImport(
      previewWithMeta,
      {uuidCreate, uuidSemantic},
      tagResolutions: const {},
    );

    // 1) MapB 新建标签分配新 UUID 不抢占 MapA，且返回新建的 MapB 标签 ID
    final createdOnB = await isar.tags.get(mapped[uuidCreate]!);
    expect(createdOnB, isNotNull);
    expect(createdOnB!.id, isNot(tagA1.id));
    expect(createdOnB.mapId, mapB.id);
    expect(createdOnB.tagUuid, isNot(uuidCreate));
    expect((await isar.tags.get(tagA1.id))!.tagUuid, uuidCreate);

    // 2) MapB 已有同语义标签更新颜色，但不改写为已被 MapA 占用的 UUID
    expect(mapped[uuidSemantic], tagBSemantic.id);
    final updatedSemanticOnB = await isar.tags.get(tagBSemantic.id);
    expect(updatedSemanticOnB!.colorValue, 0xFF00BCD4);
    expect(updatedSemanticOnB.tagUuid, 'b-original-uuid');

    // 3) tagsByUuid 为空时兜底查询也严格限定在道具所属地图 MapB
    final previewWithoutMeta = PackagePreviewResult(
      grenadesByMap: {
        'MapB': [
          GrenadePreviewItem(
            rawData: const {
              'mapName': 'MapB',
              'tagUuids': [uuidNoMeta],
            },
            uniqueId: 'g-b-nometa',
            title: 'B道具',
            type: GrenadeType.smoke,
            mapName: 'MapB',
            layerName: 'Default',
            status: ImportStatus.newItem,
            updatedAt: tNew,
          ),
        ],
      },
      filePath: 'nometa.cs2pkg',
      memoryImages: const {},
      schemaVersion: exportSchemaVersion,
    );
    final fallbackNoMapB = await upserter.upsertTagsForImport(
      previewWithoutMeta,
      {uuidNoMeta},
      tagResolutions: const {},
    );
    expect(fallbackNoMapB.containsKey(uuidNoMeta), isFalse);

    late Tag tagBNoMeta;
    await isar.writeTxn(() async {
      tagBNoMeta = Tag(
        tagUuid: uuidNoMeta,
        name: 'B无元数据兜底',
        colorValue: 0xFF9C27B0,
        dimension: TagDimension.custom,
        mapId: mapB.id,
        updated: tOld,
      );
      await isar.tags.put(tagBNoMeta);
    });
    final fallbackWithMapB = await upserter.upsertTagsForImport(
      previewWithoutMeta,
      {uuidNoMeta},
      tagResolutions: const {},
    );
    expect(fallbackWithMapB[uuidNoMeta], tagBNoMeta.id);
  });

  test('PackageImportEntityUpserter 同批标签修改 name/dimension 后清除旧语义键并启用新语义键',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('gh_semantic_cache_sync_');
    final isar = await _openTestIsar(tempDir, 'semantic_cache_sync');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final (map, _) = await _createMapWithDefaultLayer(isar, 'Mirage');
    final tOld = DateTime(2026, 11, 24, 10);
    final tNew = tOld.add(const Duration(minutes: 10));

    late Tag existingTag;
    await isar.writeTxn(() async {
      existingTag = Tag(
        tagUuid: 'uuid-renamed-1',
        name: '旧标签名',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.custom,
        mapId: map.id,
        updated: tOld,
      );
      await isar.tags.put(existingTag);
    });

    final preview = PackagePreviewResult(
      grenadesByMap: const {},
      filePath: 'batch.cs2pkg',
      memoryImages: const {},
      schemaVersion: exportSchemaVersion,
      tagsByUuid: {
        // 第一条将 existingTag 改名且改维度
        'uuid-renamed-1': PackageTagData(
          tagUuid: 'uuid-renamed-1',
          mapName: 'Mirage',
          name: '新目的名',
          dimension: TagDimension.purpose,
          colorValue: 0xFF2196F3,
          isSystem: false,
          updatedAt: tNew.millisecondsSinceEpoch,
        ),
        // 第二条使用已释放的旧语义，应独立新建而不误命中或篡改 existingTag
        'uuid-new-old-semantic': PackageTagData(
          tagUuid: 'uuid-new-old-semantic',
          mapName: 'Mirage',
          name: '旧标签名',
          dimension: TagDimension.custom,
          colorValue: 0xFFFF5722,
          isSystem: false,
          updatedAt: tNew.millisecondsSinceEpoch,
        ),
        // 第三条使用更新后的新语义，应命中 existingTag 而非重复创建
        'uuid-alias-new-semantic': PackageTagData(
          tagUuid: 'uuid-alias-new-semantic',
          mapName: 'Mirage',
          name: '新目的名',
          dimension: TagDimension.purpose,
          colorValue: 0xFF2196F3,
          isSystem: false,
          updatedAt: tNew.millisecondsSinceEpoch,
        ),
      },
    );

    final upserter = PackageImportEntityUpserter(isar);
    final mapped = await upserter.upsertTagsForImport(
      preview,
      {
        'uuid-renamed-1',
        'uuid-new-old-semantic',
        'uuid-alias-new-semantic',
      },
      tagResolutions: const {},
    );

    expect(mapped['uuid-renamed-1'], existingTag.id);
    expect(mapped['uuid-alias-new-semantic'], existingTag.id);
    expect(mapped['uuid-new-old-semantic'], isNotNull);
    expect(mapped['uuid-new-old-semantic'], isNot(existingTag.id));

    final allTags = await isar.tags.filter().mapIdEqualTo(map.id).findAll();
    expect(allTags, hasLength(2));

    final reloadedRenamed = await isar.tags.get(existingTag.id);
    expect(reloadedRenamed!.name, '新目的名');
    expect(reloadedRenamed.dimension, TagDimension.purpose);
    expect(reloadedRenamed.tagUuid, 'uuid-renamed-1');

    final reloadedNewOld =
        await isar.tags.get(mapped['uuid-new-old-semantic']!);
    expect(reloadedNewOld!.name, '旧标签名');
    expect(reloadedNewOld.dimension, TagDimension.custom);
    expect(reloadedNewOld.tagUuid, 'uuid-new-old-semantic');
  });

  test('同包多地图同 tagUuid 导出、预览解析(tags)、语义匹配区域冲突(含|不错位)与导入全链路隔离', () async {
    final rootDir =
        await Directory.systemTemp.createTemp('gh_full_chain_cross_uuid_');
    final srcDir = Directory(p.join(rootDir.path, 'src'))..createSync();
    final dstDir = Directory(p.join(rootDir.path, 'dst'))..createSync();
    final srcIsar = await _openTestIsar(srcDir, 'src_cross');
    final dstIsar = await _openTestIsar(dstDir, 'dst_cross');
    addTearDown(() async {
      await srcIsar.close(deleteFromDisk: true);
      await dstIsar.close(deleteFromDisk: true);
      if (await rootDir.exists()) {
        await rootDir.delete(recursive: true);
      }
    });

    const sharedUuid = 'multi-map-identical-uuid';
    final tBase = DateTime(2026, 11, 24, 12);
    const sharedStrokesA =
        '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.3,"y":0.1}]}]';
    const localConflictStrokesA =
        '[{"isShape":true,"points":[{"x":0.7,"y":0.7},{"x":0.9,"y":0.7}]}]';
    const sharedStrokesB =
        '[{"isShape":true,"points":[{"x":0.2,"y":0.2},{"x":0.4,"y":0.2}]}]';
    const localConflictStrokesB =
        '[{"isShape":true,"points":[{"x":0.8,"y":0.8},{"x":0.9,"y":0.8}]}]';

    final (srcMapA, srcLayerA) =
        await _createMapWithDefaultLayer(srcIsar, 'MapA');
    final (srcMapB, srcLayerB) =
        await _createMapWithDefaultLayer(srcIsar, 'MapB');
    late Grenade srcGrenadeA;
    late Grenade srcGrenadeB;
    await srcIsar.writeTxn(() async {
      final srcTagA = Tag(
        tagUuid: sharedUuid,
        name: 'A点|高台',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.area,
        isSystem: false,
        mapId: srcMapA.id,
        updated: tBase,
      );
      final srcTagB = Tag(
        tagUuid: sharedUuid,
        name: 'B包点|斜坡',
        colorValue: 0xFF2196F3,
        dimension: TagDimension.area,
        isSystem: false,
        mapId: srcMapB.id,
        updated: tBase,
      );
      await srcIsar.tags.putAll([srcTagA, srcTagB]);
      await srcIsar.mapAreas.putAll([
        MapArea(
          name: 'A点|高台',
          colorValue: 0xFF4CAF50,
          strokes: sharedStrokesA,
          mapId: srcMapA.id,
          layerId: srcLayerA.id,
          tagId: srcTagA.id,
          createdAt: tBase,
          updated: tBase,
        ),
        MapArea(
          name: 'B包点|斜坡',
          colorValue: 0xFF2196F3,
          strokes: sharedStrokesB,
          mapId: srcMapB.id,
          layerId: srcLayerB.id,
          tagId: srcTagB.id,
          createdAt: tBase,
          updated: tBase,
        ),
      ]);
      srcGrenadeA = Grenade(
        title: 'A图烟',
        type: GrenadeType.smoke,
        xRatio: 0.2,
        yRatio: 0.2,
        uniqueId: 'g-chain-a',
        created: tBase,
        updated: tBase,
      );
      srcGrenadeB = Grenade(
        title: 'B图烟',
        type: GrenadeType.smoke,
        xRatio: 0.3,
        yRatio: 0.3,
        uniqueId: 'g-chain-b',
        created: tBase,
        updated: tBase,
      );
      await srcIsar.grenades.putAll([srcGrenadeA, srcGrenadeB]);
      srcGrenadeA.layer.value = srcLayerA;
      await srcGrenadeA.layer.save();
      srcGrenadeB.layer.value = srcLayerB;
      await srcGrenadeB.layer.save();
      await srcIsar.grenadeTags.putAll([
        GrenadeTag(grenadeId: srcGrenadeA.id, tagId: srcTagA.id),
        GrenadeTag(grenadeId: srcGrenadeB.id, tagId: srcTagB.id),
      ]);
    });

    // 1) 导出阶段按 (mapId, uuid) 去重，同时保留两张图同 UUID 标签
    final exportEngine = PackageExportEngine(srcIsar);
    final bundle =
        await exportEngine.buildExportBundle([srcGrenadeA, srcGrenadeB]);
    expect(bundle.tags, hasLength(2));
    expect(
      bundle.tags.map((e) => e['mapName']).toSet(),
      equals({'MapA', 'MapB'}),
    );

    final pkgPath = p.join(rootDir.path, 'multi_map_same_uuid.cs2pkg');
    final encoder = ZipFileEncoder();
    encoder.create(pkgPath);
    encoder.addArchiveFile(
      ArchiveFile.string(
        'data.json',
        jsonEncode({
          'schemaVersion': exportSchemaVersion,
          'grenades': bundle.grenades,
          'tags': bundle.tags,
          'areas': bundle.areas,
          'maps': bundle.maps,
        }),
      ),
    );
    await encoder.close();

    // 目标端：MapA 用同语义不同 UUID 触发语义匹配冲突，MapB 用同 UUID 触发冲突
    final (dstMapA, dstLayerA) =
        await _createMapWithDefaultLayer(dstIsar, 'MapA');
    final (dstMapB, dstLayerB) =
        await _createMapWithDefaultLayer(dstIsar, 'MapB');
    late Tag dstTagASemantic;
    late Tag dstTagB;
    late MapArea dstAreaA;
    late MapArea dstAreaB;
    await dstIsar.writeTxn(() async {
      dstTagASemantic = Tag(
        tagUuid: 'dst-a-different-uuid',
        name: 'A点|高台',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.area,
        isSystem: false,
        mapId: dstMapA.id,
        updated: tBase,
      );
      dstTagB = Tag(
        tagUuid: sharedUuid,
        name: 'B包点|斜坡',
        colorValue: 0xFF2196F3,
        dimension: TagDimension.area,
        isSystem: false,
        mapId: dstMapB.id,
        updated: tBase,
      );
      await dstIsar.tags.putAll([dstTagASemantic, dstTagB]);
      dstAreaA = MapArea(
        name: 'A点|高台',
        colorValue: 0xFF4CAF50,
        strokes: localConflictStrokesA,
        mapId: dstMapA.id,
        layerId: dstLayerA.id,
        tagId: dstTagASemantic.id,
        createdAt: tBase,
        updated: tBase,
      );
      dstAreaB = MapArea(
        name: 'B包点|斜坡',
        colorValue: 0xFF2196F3,
        strokes: localConflictStrokesB,
        mapId: dstMapB.id,
        layerId: dstLayerB.id,
        tagId: dstTagB.id,
        createdAt: tBase,
        updated: tBase,
      );
      await dstIsar.mapAreas.putAll([dstAreaA, dstAreaB]);
    });

    // 2) 预览解析完整存入 PackagePreviewResult.tags
    final dstDataService = DataService(dstIsar);
    final preview = await dstDataService.previewPackage(pkgPath);
    expect(preview, isNotNull);
    expect(preview!.tags, hasLength(2));
    expect(
      preview.tags.map((e) => scopedTagUuidKey(e.mapName, e.tagUuid)).toSet(),
      equals({
        scopedTagUuidKey('MapA', sharedUuid),
        scopedTagUuidKey('MapB', sharedUuid),
      }),
    );

    // 3) 无 tagResolutions 时语义匹配标签同样触发区域冲突，且名称含 | 不错位
    final collector = PackageConflictCollector(
      dstIsar,
      LanSyncPackageBuilder(dstIsar, PackageExportEngine(dstIsar)),
    );
    final areaConflicts = await collector.collectAreaConflicts(
      preview,
      {'g-chain-a', 'g-chain-b'},
      tagResolutions: const {},
    );
    expect(areaConflicts, hasLength(2));
    final conflictA = areaConflicts.firstWhere((c) => c.mapName == 'MapA');
    final conflictB = areaConflicts.firstWhere((c) => c.mapName == 'MapB');
    expect(conflictA.tagUuid, sharedUuid);
    expect(conflictA.tagName, 'A点|高台');
    expect(conflictA.layers, equals(['Default']));
    expect(conflictB.tagUuid, sharedUuid);
    expect(conflictB.tagName, 'B包点|斜坡');
    expect(conflictB.layers, equals(['Default']));

    // 4) 全链路按 (mapName, tagUuid) 隔离导入与冲突决议，MapA 覆盖，MapB 保留本地
    await dstDataService.importFromPreview(
      preview,
      {'g-chain-a', 'g-chain-b'},
      areaResolutions: {
        scopedTagUuidKey('MapA', sharedUuid):
            ImportAreaConflictResolution.overwriteShared,
        scopedTagUuidKey('MapB', sharedUuid):
            ImportAreaConflictResolution.keepLocal,
      },
    );

    final importedGA = await dstIsar.grenades
        .filter()
        .uniqueIdEqualTo('g-chain-a')
        .findFirst();
    final importedGB = await dstIsar.grenades
        .filter()
        .uniqueIdEqualTo('g-chain-b')
        .findFirst();
    expect(importedGA, isNotNull);
    expect(importedGB, isNotNull);

    final gATags = await dstIsar.grenadeTags
        .filter()
        .grenadeIdEqualTo(importedGA!.id)
        .findAll();
    final gBTags = await dstIsar.grenadeTags
        .filter()
        .grenadeIdEqualTo(importedGB!.id)
        .findAll();
    expect(gATags.single.tagId, dstTagASemantic.id);
    expect(gBTags.single.tagId, dstTagB.id);

    expect((await dstIsar.mapAreas.get(dstAreaA.id))!.strokes, sharedStrokesA);
    expect(
      (await dstIsar.mapAreas.get(dstAreaB.id))!.strokes,
      localConflictStrokesB,
    );
  });

  test('collectImportableGrenadeIds 与含 ImportStatus.skip 及纯元数据包部分勾选判定精确一致',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('gh_skip_partial_check_');
    final isar = await _openTestIsar(tempDir, 'skip_partial_check');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final (mirage, mirageLayer) =
        await _createMapWithDefaultLayer(isar, 'Mirage');
    final (inferno, _) = await _createMapWithDefaultLayer(isar, 'Inferno');
    final (dust2, _) = await _createMapWithDefaultLayer(isar, 'Dust2');
    final tOld = DateTime(2026, 11, 20, 10);
    final tNew = tOld.add(const Duration(hours: 2));

    // 本地 Mirage 已有更新时间更晚的同 uniqueId 道具以使包内该条目解析为 ImportStatus.skip
    await isar.writeTxn(() async {
      final localNewer = Grenade(
        title: '本地更新版本',
        type: GrenadeType.smoke,
        team: TeamType.t,
        xRatio: 0.2,
        yRatio: 0.2,
        uniqueId: 'g-skip-1',
        created: tOld,
        updated: tNew,
      );
      localNewer.layer.value = mirageLayer;
      await isar.grenades.put(localNewer);
      await localNewer.layer.save();
      mirageLayer.grenades.add(localNewer);
      await mirageLayer.grenades.save();

      // Dust2 本地已有同时间但内容不同标签，用于检测全选可导入/部分勾选时冲突是否被过滤
      final localDustTag = Tag(
        tagUuid: 'dust-meta-tag-1',
        name: 'Dust旧标签',
        colorValue: 0xFF607D8B,
        dimension: TagDimension.custom,
        mapId: dust2.id,
        updated: tOld,
      );
      await isar.tags.put(localDustTag);
    });

    final pkgPath = p.join(tempDir.path, 'skip_and_meta.cs2pkg');
    final encoder = ZipFileEncoder();
    encoder.create(pkgPath);
    encoder.addArchiveFile(
      ArchiveFile.string(
        'data.json',
        jsonEncode({
          'schemaVersion': exportSchemaVersion,
          'grenades': [
            {
              'uniqueId': 'g-skip-1',
              'title': '包内较旧版本',
              'type': GrenadeType.smoke,
              'team': TeamType.t,
              'mapName': 'Mirage',
              'layerName': 'Default',
              'x': 0.2,
              'y': 0.2,
              'createdAt': tOld.millisecondsSinceEpoch,
              'updatedAt': tOld.millisecondsSinceEpoch,
              'steps': const [],
            },
            {
              'uniqueId': 'g-mirage-new',
              'title': 'Mirage新增',
              'type': GrenadeType.flash,
              'team': TeamType.ct,
              'mapName': 'Mirage',
              'layerName': 'Default',
              'x': 0.3,
              'y': 0.3,
              'createdAt': tNew.millisecondsSinceEpoch,
              'updatedAt': tNew.millisecondsSinceEpoch,
              'steps': const [],
            },
            {
              'uniqueId': 'g-inferno-new',
              'title': 'Inferno新增',
              'type': GrenadeType.molotov,
              'team': TeamType.t,
              'mapName': 'Inferno',
              'layerName': 'Default',
              'x': 0.4,
              'y': 0.4,
              'createdAt': tNew.millisecondsSinceEpoch,
              'updatedAt': tNew.millisecondsSinceEpoch,
              'steps': const [],
            },
          ],
          'tags': [
            {
              'tagUuid': 'dust-meta-tag-1',
              'mapName': 'Dust2',
              'name': 'Dust新冲突标签',
              'dimension': TagDimension.custom,
              'colorValue': 0xFFE91E63,
              'isSystem': false,
              'updatedAt': tOld.millisecondsSinceEpoch,
            },
            {
              'tagUuid': 'dust-new-tag-2',
              'mapName': 'Dust2',
              'name': 'Dust纯元新增',
              'dimension': TagDimension.custom,
              'colorValue': 0xFF4CAF50,
              'isSystem': false,
              'updatedAt': tNew.millisecondsSinceEpoch,
            },
          ],
          'areas': [
            {
              'tagUuid': 'dust-new-tag-2',
              'mapName': 'Dust2',
              'layerName': 'Default',
              'name': 'Dust纯元新增',
              'colorValue': 0xFF4CAF50,
              'strokes': '[{"isShape":true,"points":[{"x":0.1,"y":0.1}]}]',
              'createdAt': tNew.millisecondsSinceEpoch,
              'updatedAt': tNew.millisecondsSinceEpoch,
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

    final importableIds = collectImportableGrenadeIds(preview);
    expect(importableIds, equals({'g-mirage-new', 'g-inferno-new'}));
    expect(
      DataService.collectImportableGrenadeIds(preview),
      equals(importableIds),
    );

    final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
    final collector = PackageConflictCollector(isar, builder);

    // 1) 全空勾选且 totalCount > 0：不收集冲突且拒绝导入未选地图元数据
    final emptyConflicts = await collector.collectTagConflicts(
      preview,
      const {},
      mode: ImportPackageMode.normal,
    );
    expect(emptyConflicts.tagConflicts, isEmpty);
    final emptyMsg = await dataService.importFromPreview(
      preview,
      const {},
      mode: ImportPackageMode.normal,
    );
    expect(emptyMsg, '未选择任何道具');
    expect(
      await isar.tags.filter().tagUuidEqualTo('dust-new-tag-2').findFirst(),
      isNull,
    );

    // 2) 部分勾选可导入道具（排除了 g-inferno-new）：仅保留已选地图 Mirage，过滤 Dust2 元数据
    final partialConflicts = await collector.collectTagConflicts(
      preview,
      const {'g-mirage-new'},
      mode: ImportPackageMode.normal,
    );
    expect(partialConflicts.tagConflicts, isEmpty);

    // 3) 全选所有可导入道具（包含 skip 项被排除）：不误判为部分勾选，完整包含 Dust2 冲突与元数据
    final fullImportableConflicts = await collector.collectTagConflicts(
      preview,
      importableIds,
      mode: ImportPackageMode.normal,
    );
    expect(fullImportableConflicts.tagConflicts, hasLength(1));
    expect(
        fullImportableConflicts.tagConflicts.single.sharedTag.mapName, 'Dust2');

    await dataService.importFromPreview(
      preview,
      importableIds,
      tagResolutions: {
        scopedTagUuidKey('Dust2', 'dust-meta-tag-1'):
            ImportTagConflictResolution.local,
      },
      mode: ImportPackageMode.normal,
    );
    expect(
      await isar.tags.filter().tagUuidEqualTo('dust-new-tag-2').findFirst(),
      isNotNull,
    );
    expect(
      await isar.grenades.filter().uniqueIdEqualTo('g-inferno-new').findFirst(),
      isNotNull,
    );
    expect(mirage.id, greaterThan(0));
    expect(inferno.id, greaterThan(0));

    // 4) 纯元数据包（totalCount == 0 && metadataChangeCount > 0）即使勾选为空仍全量导入元数据
    final pureMetaPath = p.join(tempDir.path, 'pure_metadata.cs2pkg');
    final metaEncoder = ZipFileEncoder();
    metaEncoder.create(pureMetaPath);
    metaEncoder.addArchiveFile(
      ArchiveFile.string(
        'data.json',
        jsonEncode({
          'schemaVersion': exportSchemaVersion,
          'grenades': const [],
          'tags': [
            {
              'tagUuid': 'mirage-pure-meta-tag',
              'mapName': 'Mirage',
              'name': '纯元标签',
              'dimension': TagDimension.custom,
              'colorValue': 0xFF009688,
              'isSystem': false,
              'updatedAt': tNew.millisecondsSinceEpoch,
            },
          ],
          'favoriteFolders': [
            {
              'mapName': 'Mirage',
              'name': '纯元收藏夹',
              'nameKey': '纯元收藏夹',
              'sortOrder': 1,
              'isDefault': false,
              'updatedAt': tNew.millisecondsSinceEpoch,
            },
          ],
        }),
      ),
    );
    await metaEncoder.close();

    final metaPreview = await dataService.previewPackage(pureMetaPath);
    expect(metaPreview, isNotNull);
    expect(metaPreview!.totalCount, 0);
    expect(metaPreview.metadataChangeCount, greaterThan(0));
    await dataService.importFromPreview(
      metaPreview,
      const {},
      mode: ImportPackageMode.normal,
    );
    expect(
      await isar.tags
          .filter()
          .tagUuidEqualTo('mirage-pure-meta-tag')
          .findFirst(),
      isNotNull,
    );
    expect(
      await isar.favoriteFolders
          .filter()
          .mapIdEqualTo(mirage.id)
          .and()
          .nameEqualTo('纯元收藏夹')
          .findFirst(),
      isNotNull,
    );
  });

  test('跨图同 tagUuid 显式 mode 仅用作用域键决议不串图，且 _replaceGrenadeTags 严格校验 targetMapId',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('gh_scoped_mode_target_map_');
    final isar = await _openTestIsar(tempDir, 'scoped_mode_target_map');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final (mapA, _) = await _createMapWithDefaultLayer(isar, 'MapA');
    final (mapB, _) = await _createMapWithDefaultLayer(isar, 'MapB');
    final tSame = DateTime(2026, 11, 24, 9);
    const sharedUuid = 'cross-map-scoped-uuid';

    late Tag localTagA;
    late Tag localTagB;
    await isar.writeTxn(() async {
      localTagA = Tag(
        tagUuid: sharedUuid,
        name: 'A本地名',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.custom,
        mapId: mapA.id,
        updated: tSame,
      );
      localTagB = Tag(
        tagUuid: sharedUuid,
        name: 'B本地名',
        colorValue: 0xFF2196F3,
        dimension: TagDimension.custom,
        mapId: mapB.id,
        updated: tSame,
      );
      await isar.tags.putAll([localTagA, localTagB]);
    });

    final pkgPath = p.join(tempDir.path, 'cross_map_scoped_only.cs2pkg');
    final encoder = ZipFileEncoder();
    encoder.create(pkgPath);
    encoder.addArchiveFile(
      ArchiveFile.string(
        'data.json',
        jsonEncode({
          'schemaVersion': lanSyncSchemaVersion,
          'packageType': packageTypeLanSync,
          'grenades': [
            {
              'uniqueId': 'g-a-cross-check',
              'title': 'A图道具引用未定义UUID',
              'type': GrenadeType.smoke,
              'team': TeamType.t,
              'mapName': 'MapA',
              'layerName': 'Default',
              'x': 0.2,
              'y': 0.2,
              'tagUuids': ['only-defined-on-b-uuid'],
              'createdAt': tSame.millisecondsSinceEpoch,
              'updatedAt': tSame.millisecondsSinceEpoch,
              'steps': const [],
            },
          ],
          'tags': [
            {
              'tagUuid': sharedUuid,
              'mapName': 'MapA',
              'name': 'A分享新名',
              'dimension': TagDimension.custom,
              'colorValue': 0xFFFF9800,
              'isSystem': false,
              'updatedAt': tSame.millisecondsSinceEpoch,
            },
            {
              'tagUuid': sharedUuid,
              'mapName': 'MapB',
              'name': 'B分享新名',
              'dimension': TagDimension.custom,
              'colorValue': 0xFFE91E63,
              'isSystem': false,
              'updatedAt': tSame.millisecondsSinceEpoch,
            },
            {
              'tagUuid': 'only-defined-on-b-uuid',
              'mapName': 'MapB',
              'name': 'B专属标签',
              'dimension': TagDimension.custom,
              'colorValue': 0xFF9C27B0,
              'isSystem': false,
              'updatedAt': tSame.millisecondsSinceEpoch,
            },
          ],
        }),
      ),
    );
    await encoder.close();

    final dataService = DataService(isar);
    final preview = await dataService.previewPackage(
      pkgPath,
      mode: ImportPackageMode.lanSync,
    );
    expect(preview, isNotNull);

    final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
    final collector = PackageConflictCollector(isar, builder);
    final bundle = await collector.collectTagConflicts(
      preview!,
      const {'g-a-cross-check'},
      mode: ImportPackageMode.lanSync,
    );
    expect(bundle.tagConflicts, hasLength(2));

    // 仅传递作用域键，MapA 选 shared，MapB 选 local，验证互不串图
    await dataService.importFromPreview(
      preview,
      const {'g-a-cross-check'},
      mode: ImportPackageMode.lanSync,
      tagResolutions: {
        scopedTagUuidKey('MapA', sharedUuid):
            ImportTagConflictResolution.shared,
        scopedTagUuidKey('MapB', sharedUuid): ImportTagConflictResolution.local,
      },
    );

    expect((await isar.tags.get(localTagA.id))!.name, 'A分享新名');
    expect((await isar.tags.get(localTagB.id))!.name, 'B本地名');

    // A 图道具引用的 only-defined-on-b-uuid 在裸键回退命中 MapB 标签时应被 targetMapId 校验拦截
    final importedA = await isar.grenades
        .filter()
        .uniqueIdEqualTo('g-a-cross-check')
        .findFirst();
    expect(importedA, isNotNull);
    final attachedTags = await isar.grenadeTags
        .filter()
        .grenadeIdEqualTo(importedA!.id)
        .findAll();
    expect(attachedTags, isEmpty);
  });

  test('_cleanupStaleTombstonesAfterImport 仅清理实际复活 UUID 墓碑且不误删旧 UUID 墓碑',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('gh_stale_tombstone_keep_');
    final isar = await _openTestIsar(tempDir, 'stale_tombstone_keep');
    addTearDown(() async {
      await isar.close(deleteFromDisk: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final (mapA, _) = await _createMapWithDefaultLayer(isar, 'MapA');
    final (mapB, _) = await _createMapWithDefaultLayer(isar, 'MapB');
    final (mapC, _) = await _createMapWithDefaultLayer(isar, 'MapC');
    final tOld = DateTime(2026, 11, 20, 8);
    final tDelete = DateTime(2026, 11, 21, 8);
    final tNew = DateTime(2026, 11, 22, 8);
    const deadOldUuid = 'old-dead-tag-uuid';
    const revivedUuid = 'revived-c-tag-uuid';

    await isar.writeTxn(() async {
      // MapA 上存在语义相同但不同 UUID 的本地标签；MapB 已占用 deadOldUuid
      await isar.tags.putAll([
        Tag(
          tagUuid: 'local-kept-different-uuid',
          name: '语义同名标签',
          colorValue: 0xFF607D8B,
          dimension: TagDimension.custom,
          mapId: mapA.id,
          updated: tOld,
        ),
        Tag(
          tagUuid: deadOldUuid,
          name: 'B占用该UUID',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          mapId: mapB.id,
          updated: tOld,
        ),
      ]);
    });

    await LanSyncLocalStore().upsertEntityTombstones([
      LanSyncEntityTombstoneEntry(
        entityType: LanSyncEntityTombstoneType.tag,
        entityKey: deadOldUuid,
        mapName: 'MapA',
        deletedAt: tDelete.millisecondsSinceEpoch,
      ),
      LanSyncEntityTombstoneEntry(
        entityType: LanSyncEntityTombstoneType.tag,
        entityKey: revivedUuid,
        mapName: 'MapC',
        deletedAt: tDelete.millisecondsSinceEpoch,
      ),
    ]);

    final pkgPath = p.join(tempDir.path, 'cleanup_tombstone_check.cs2pkg');
    final encoder = ZipFileEncoder();
    encoder.create(pkgPath);
    encoder.addArchiveFile(
      ArchiveFile.string(
        'data.json',
        jsonEncode({
          'schemaVersion': lanSyncSchemaVersion,
          'packageType': packageTypeLanSync,
          'grenades': const [],
          'tags': [
            {
              'tagUuid': deadOldUuid,
              'mapName': 'MapA',
              'name': '语义同名标签',
              'dimension': TagDimension.custom,
              'colorValue': 0xFFFF9800,
              'isSystem': false,
              'updatedAt': tNew.millisecondsSinceEpoch,
            },
            {
              'tagUuid': revivedUuid,
              'mapName': 'MapC',
              'name': 'C图复活标签',
              'dimension': TagDimension.custom,
              'colorValue': 0xFF2196F3,
              'isSystem': false,
              'updatedAt': tNew.millisecondsSinceEpoch,
            },
          ],
        }),
      ),
    );
    await encoder.close();

    final dataService = DataService(isar);
    final preview = await dataService.previewPackage(
      pkgPath,
      mode: ImportPackageMode.lanSync,
    );
    expect(preview, isNotNull);

    // 对 MapA 选 shared（但因 deadOldUuid 被 MapB 占用或保留语义标签新 UUID），本地标签实际 UUID != deadOldUuid
    await dataService.importFromPreview(
      preview!,
      const {},
      mode: ImportPackageMode.lanSync,
      tagResolutions: {
        scopedTagUuidKey('MapA', deadOldUuid):
            ImportTagConflictResolution.shared,
      },
    );

    final mapATags = await isar.tags.filter().mapIdEqualTo(mapA.id).findAll();
    expect(mapATags.single.tagUuid, isNot(deadOldUuid));
    final mapCTags = await isar.tags.filter().mapIdEqualTo(mapC.id).findAll();
    expect(mapCTags.single.tagUuid, revivedUuid);

    final remainingTombstones =
        await LanSyncLocalStore().loadEntityTombstones();
    expect(
      remainingTombstones.values
          .any((e) => e.mapName == 'MapA' && e.entityKey == deadOldUuid),
      isTrue,
    );
    expect(
      remainingTombstones.values
          .any((e) => e.mapName == 'MapC' && e.entityKey == revivedUuid),
      isFalse,
    );
  });

  group('第七轮同步预览选择拦截与大小写归并回归', () {
    testWidgets('ImportPreviewScreen 在 lanSync 含可导入道具但手动取消全选且无其他变更时禁用确认并拦截导入',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late String pkgPath;
      final tNow = DateTime(2026, 11, 25, 10, 30);

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_prev_unselect_');
        isar = await _openTestIsar(
          tempDir,
          'prev_unselect_${DateTime.now().microsecondsSinceEpoch}',
        );
        await _createMapWithDefaultLayer(isar, 'Mirage');

        pkgPath = p.join(tempDir.path, 'deselect_check.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tempDir.path, 'stage_unselect'),
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': [
                {
                  'uniqueId': 'lan-new-grenade-1',
                  'title': '待勾选A点烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.25,
                  'y': 0.35,
                  'createdAt': tNow.millisecondsSinceEpoch,
                  'updatedAt': tNow.millisecondsSinceEpoch,
                  'steps': const [],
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
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final dataService = DataService(isar);
      late final PackagePreviewResult preview;
      await tester.runAsync(() async {
        preview = (await dataService.previewPackage(
          pkgPath,
          mode: ImportPackageMode.lanSync,
        ))!;
        // 验证手调底层接口传空选择时在 lanSync 下同样返回未选择提示
        final blockedResult = await dataService.importFromPreview(
          preview,
          const <String>{},
          mode: ImportPackageMode.lanSync,
        );
        expect(blockedResult, '未选择任何道具');
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: ImportPreviewScreen(
              filePath: pkgPath,
              importMode: ImportPackageMode.lanSync,
            ),
          ),
        ),
      );
      for (var i = 0; i < 120; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.byType(ImportPreviewBottomActionBar).evaluate().isNotEmpty ||
            find.text('返回').evaluate().isNotEmpty) {
          break;
        }
      }

      expect(find.textContaining('确认导入 (1 个道具)'), findsOneWidget);
      var confirmBtn = tester.widget<ElevatedButton>(
        find.descendant(
          of: find.byType(ImportPreviewBottomActionBar),
          matching: find.byType(ElevatedButton),
        ),
      );
      expect(confirmBtn.onPressed, isNotNull);

      // 手动取消全选所有道具且包内无元数据和墓碑变更时应禁用确认
      await tester.tap(
        find.descendant(
          of: find.byType(ImportPreviewSelectAllBar),
          matching: find.byType(Checkbox),
        ),
      );
      await tester.pump();

      confirmBtn = tester.widget<ElevatedButton>(
        find.descendant(
          of: find.byType(ImportPreviewBottomActionBar),
          matching: find.byType(ElevatedButton),
        ),
      );
      expect(confirmBtn.onPressed, isNull);
      expect(find.text('确认同步（数据已是最新）'), findsNothing);
      expect(find.text('确认导入'), findsOneWidget);
      expect(isar.grenades.countSync(), 0);
    });

    testWidgets('预览地图与楼层大小写无关归并，_buildTombstoneOnlyScreen 展示元数据卡且非资源图传空占位',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap mirageMap;
      late String multiMapPkgPath;
      late String tombstoneMetaPkgPath;
      final tNow = DateTime(2026, 11, 25, 11);

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_case_merge_');
        isar = await _openTestIsar(
          tempDir,
          'case_merge_${DateTime.now().microsecondsSinceEpoch}',
        );
        final (m, _) = await _createMapWithDefaultLayer(isar, 'Mirage');
        mirageMap = m;

        // 构造地图名大小写混用、楼层大小写混用及未落库自定义非资源图标路径的包
        multiMapPkgPath = p.join(tempDir.path, 'case_merge_multi.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tempDir.path, 'stage_case_merge'),
            zipPath: multiMapPkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'maps': [
                {
                  'mapName': 'mirage',
                  'backgroundPath': '',
                  'iconPath': '',
                  'layers': [
                    {'name': 'Default', 'assetPath': '', 'sortOrder': 0},
                    {'name': 'default', 'assetPath': '', 'sortOrder': 2},
                    {'name': 'B Site', 'assetPath': '', 'sortOrder': 1},
                    {'name': 'b site', 'assetPath': '', 'sortOrder': 3},
                  ],
                },
                {
                  'mapName': 'De_Custom',
                  'backgroundPath': 'custom_bg.png',
                  'iconPath': 'external_icon.png',
                  'layers': [
                    {'name': 'Main', 'assetPath': '', 'sortOrder': 0},
                  ],
                },
              ],
              'grenades': [
                {
                  'uniqueId': 'case-g1',
                  'title': '大A烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.2,
                  'y': 0.2,
                  'createdAt': tNow.millisecondsSinceEpoch,
                  'updatedAt': tNow.millisecondsSinceEpoch,
                  'steps': const [],
                },
                {
                  'uniqueId': 'case-g2',
                  'title': '小a烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'mirage',
                  'layerName': 'default',
                  'x': 0.3,
                  'y': 0.3,
                  'createdAt': tNow.millisecondsSinceEpoch,
                  'updatedAt': tNow.millisecondsSinceEpoch,
                  'steps': const [],
                },
                {
                  'uniqueId': 'case-g3',
                  'title': '自定义图烟',
                  'type': GrenadeType.flash,
                  'team': TeamType.ct,
                  'mapName': 'De_Custom',
                  'layerName': 'Main',
                  'x': 0.5,
                  'y': 0.5,
                  'createdAt': tNow.millisecondsSinceEpoch,
                  'updatedAt': tNow.millisecondsSinceEpoch,
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );

        // 构造纯墓碑且携带标签元数据变更的包
        tombstoneMetaPkgPath = p.join(tempDir.path, 'tombstone_meta.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tempDir.path, 'stage_tombstone_meta'),
            zipPath: tombstoneMetaPkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': const [],
              'tags': [
                {
                  'tagUuid': 'tombstone-meta-tag-1',
                  'mapName': 'Mirage',
                  'name': '纯删除伴随标签',
                  'dimension': TagDimension.custom,
                  'colorValue': 0xFF4CAF50,
                  'isSystem': false,
                  'updatedAt': tNow.millisecondsSinceEpoch,
                },
              ],
              'grenadeTombstones': [
                {
                  'uniqueId': 'deleted-grenade-id',
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'title': '已删道具',
                  'type': GrenadeType.smoke,
                  'deletedAt': tNow.millisecondsSinceEpoch,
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
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final dataService = DataService(isar);
      late final PackagePreviewResult multiPreview;
      await tester.runAsync(() async {
        multiPreview = (await dataService.previewPackage(
          multiMapPkgPath,
          mode: ImportPackageMode.lanSync,
        ))!;
      });
      // Mirage 与 mirage 归并为 1 项，与 De_Custom 共 2 张图
      expect(multiPreview.mapNames, ['Mirage', 'De_Custom']);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: ImportPreviewScreen(
              filePath: multiMapPkgPath,
              importMode: ImportPackageMode.lanSync,
            ),
          ),
        ),
      );
      for (var i = 0; i < 120; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.byType(ImportPreviewMapSelectionView).evaluate().isNotEmpty ||
            find.text('返回').evaluate().isNotEmpty) {
          break;
        }
      }

      expect(find.byType(ImportPreviewMapSelectionView), findsOneWidget);
      expect(find.text('2 个道具'), findsOneWidget);
      // 未落库自定义地图非资源 iconPath 传给 MapIcon 时应置为空串占位
      final customTile = find.ancestor(
        of: find.text('De_Custom'),
        matching: find.byType(ListTile),
      );
      final customIcon = tester.widget<MapIcon>(
        find.descendant(of: customTile, matching: find.byType(MapIcon)),
      );
      expect(customIcon.path, '');

      // 导入并校验 Mirage 楼层按大小写无关归并，不重复新建 default 与 b site
      await tester.runAsync(() async {
        await dataService.importFromPreview(
          multiPreview,
          collectImportableGrenadeIds(multiPreview),
          mode: ImportPackageMode.lanSync,
        );
        final reloadedMirage = await isar.gameMaps.get(mirageMap.id);
        await reloadedMirage!.layers.load();
        final layerNames = reloadedMirage.layers.map((l) => l.name).toList();
        expect(layerNames, unorderedEquals(['Default', 'B Site']));
      });

      // 验证纯墓碑场景下如果伴随元数据变更，列表仍显示元数据提示卡
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('tombstone_meta_scope'),
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: ImportPreviewScreen(
              key: const ValueKey('tombstone_meta_preview'),
              filePath: tombstoneMetaPkgPath,
              importMode: ImportPackageMode.lanSync,
            ),
          ),
        ),
      );
      for (var i = 0; i < 120; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.text('删除同步预览').evaluate().isNotEmpty ||
            find.text('返回').evaluate().isNotEmpty) {
          break;
        }
      }
      expect(find.text('删除同步预览'), findsOneWidget);
      expect(find.text('元数据变更'), findsOneWidget);
      expect(find.text('deleted-grenade-id'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('第八轮增量爆点分组、筛选边界与 skip 元数据导入回归', () {
    test('upsertImpactGroupsForImport 在增量包未含未改分组时凭 impactGroupRef 回填映射并保留接收端分组',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_inc_grp_');
      final isar = await _openTestIsar(
        tempDir,
        'inc_grp_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (_, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final tOld = DateTime(2026, 11, 20);
      final tNew = DateTime(2026, 11, 25);
      late ImpactGroup localGroup;
      late Grenade localGrenade;
      await isar.writeTxn(() async {
        localGroup = ImpactGroup(
          name: 'A包点烟组',
          type: GrenadeType.smoke,
          impactXRatio: 0.45,
          impactYRatio: 0.35,
          layerId: layer.id,
          created: tOld,
          updated: tOld,
        );
        await isar.impactGroups.put(localGroup);
        localGrenade = Grenade(
          uniqueId: 'inc-grp-g1',
          title: '旧标题烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.15,
          yRatio: 0.25,
          created: tOld,
          updated: tOld,
        )
          ..impactXRatio = 0.45
          ..impactYRatio = 0.35
          ..impactGroupId = localGroup.id;
        await isar.grenades.put(localGrenade);
        localGrenade.layer.value = layer;
        await localGrenade.layer.save();
      });

      final pkgPath = p.join(tempDir.path, 'inc_missing_group.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_inc_grp'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'impactGroups': const [],
            'grenades': [
              {
                'uniqueId': 'inc-grp-g1',
                'title': '增量更新后的烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'mirage',
                'layerName': 'default',
                'x': 0.15,
                'y': 0.25,
                'impactX': 0.45,
                'impactY': 0.35,
                'createdAt': tOld.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
                'impactGroupRef': {
                  'mapName': 'mirage',
                  'layerName': 'default',
                  'name': 'A包点烟组',
                  'type': GrenadeType.smoke,
                  'impactXRatio': 0.45,
                  'impactYRatio': 0.35,
                },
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
      final preview = (await dataService.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
      ))!;
      var changedCount = -1;
      final groupMap =
          await PackageImportEntityUpserter(isar).upsertImpactGroupsForImport(
        preview,
        selectedUniqueIds: const {'inc-grp-g1'},
        onChangedCount: (count) => changedCount = count,
      );
      expect(changedCount, 0);
      final expectedKey = impactGroupSemanticKey(
        mapName: 'mirage',
        layerName: 'default',
        type: GrenadeType.smoke,
        name: 'A包点烟组',
        impactXRatio: 0.45,
        impactYRatio: 0.35,
      );
      expect(groupMap[expectedKey], localGroup.id);

      final result = await dataService.importFromPreview(
        preview,
        const {'inc-grp-g1'},
        mode: ImportPackageMode.lanSync,
      );
      expect(result, startsWith('成功导入：'));
      final updatedGrenade = isar.grenades.getSync(localGrenade.id)!;
      expect(updatedGrenade.title, '增量更新后的烟');
      expect(updatedGrenade.impactGroupId, localGroup.id);
    });

    testWidgets(
        'PackageImportApplier 与 ImportPreviewScreen 放行全 skip 元数据、区分实际写入与零写入并统一 lanSync 筛选与墓碑阻断',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar isar;
      late _PkgOverlaySpy overlaySpy;
      final prevOverlay = globalOverlayServer;

      final tOld = DateTime(2026, 11, 20);
      final tSame = DateTime(2026, 11, 23);
      final tNew = DateTime(2026, 11, 25);

      late Grenade gMirageVictim;
      late Grenade gDustVictim;
      late Tag tMirageVictim;
      late Tag tDustVictim;
      late String skipMetaNormalPkgPath;
      late String skipZeroMetaPkgPath;
      late String multiLanPkgPath;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_skip_scope_');
        isar = await _openTestIsar(
          tempDir,
          'skip_scope_${DateTime.now().microsecondsSinceEpoch}',
        );
        overlaySpy = _PkgOverlaySpy(isar);
        globalOverlayServer = overlaySpy;

        final (mirage, mirageLayer) =
            await _createMapWithDefaultLayer(isar, 'Mirage');
        final (dust2, dustLayer) =
            await _createMapWithDefaultLayer(isar, 'Dust2');

        await isar.writeTxn(() async {
          final gSkip = Grenade(
            uniqueId: 'skip-only-g1',
            title: '本地最新烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.2,
            created: tOld,
            updated: tNew,
          );
          await isar.grenades.put(gSkip);
          gSkip.layer.value = mirageLayer;
          await gSkip.layer.save();

          final sameTag = Tag(
            tagUuid: 'same-meta-tag-1',
            name: '既有同态标',
            colorValue: 0xFF607D8B,
            dimension: TagDimension.custom,
            isSystem: false,
            mapId: mirage.id,
            updated: tSame,
          );
          await isar.tags.put(sameTag);

          gMirageVictim = Grenade(
            uniqueId: 'tomb-m1',
            title: 'Mirage待删烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.3,
            yRatio: 0.3,
            created: tOld,
            updated: tOld,
          );
          gDustVictim = Grenade(
            uniqueId: 'tomb-d1',
            title: 'Dust2留守烟',
            type: GrenadeType.smoke,
            team: TeamType.ct,
            xRatio: 0.4,
            yRatio: 0.4,
            created: tOld,
            updated: tOld,
          );
          await isar.grenades.putAll([gMirageVictim, gDustVictim]);
          gMirageVictim.layer.value = mirageLayer;
          gDustVictim.layer.value = dustLayer;
          await gMirageVictim.layer.save();
          await gDustVictim.layer.save();

          tMirageVictim = Tag(
            tagUuid: 'tomb-tag-m1',
            name: 'Mirage待删标',
            colorValue: 0xFF9C27B0,
            dimension: TagDimension.custom,
            isSystem: false,
            mapId: mirage.id,
            updated: tOld,
          );
          tDustVictim = Tag(
            tagUuid: 'tomb-tag-d1',
            name: 'Dust2留守标',
            colorValue: 0xFF009688,
            dimension: TagDimension.custom,
            isSystem: false,
            mapId: dust2.id,
            updated: tOld,
          );
          final tMirageConflict = Tag(
            tagUuid: 'conf-tag-m1',
            name: 'Mirage冲突标',
            colorValue: 0xFF111111,
            dimension: TagDimension.custom,
            isSystem: false,
            mapId: mirage.id,
            updated: tSame,
          );
          final tDustConflict = Tag(
            tagUuid: 'conf-tag-d1',
            name: 'Dust2冲突标',
            colorValue: 0xFF222222,
            dimension: TagDimension.custom,
            isSystem: false,
            mapId: dust2.id,
            updated: tSame,
          );
          await isar.tags.putAll([
            tMirageVictim,
            tDustVictim,
            tMirageConflict,
            tDustConflict,
          ]);
        });

        // 1) 普通包：全 skip 道具 + 新增标签元数据
        skipMetaNormalPkgPath = p.join(tempDir.path, 'skip_meta_normal.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tempDir.path, 'stage_skip_meta'),
            zipPath: skipMetaNormalPkgPath,
            jsonData: jsonEncode({
              'schemaVersion': exportSchemaVersion,
              'tags': [
                {
                  'tagUuid': 'new-skip-meta-tag',
                  'mapName': 'Mirage',
                  'name': '全跳过伴随新标',
                  'dimension': TagDimension.custom,
                  'colorValue': 0xFF4CAF50,
                  'isSystem': false,
                  'updatedAt': tNew.millisecondsSinceEpoch,
                },
              ],
              'grenades': [
                {
                  'uniqueId': 'skip-only-g1',
                  'title': '包内较旧烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.2,
                  'y': 0.2,
                  'createdAt': tOld.millisecondsSinceEpoch,
                  'updatedAt': tOld.millisecondsSinceEpoch,
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: exportSchemaVersion,
            packageType: packageTypeExport,
          ),
        );

        // 2) 普通包：全 skip 道具 + 与本地完全一致的同态标签（零真实元数据写入）
        skipZeroMetaPkgPath = p.join(tempDir.path, 'skip_zero_meta.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tempDir.path, 'stage_skip_zero'),
            zipPath: skipZeroMetaPkgPath,
            jsonData: jsonEncode({
              'schemaVersion': exportSchemaVersion,
              'tags': [
                {
                  'tagUuid': 'same-meta-tag-1',
                  'mapName': 'Mirage',
                  'name': '既有同态标',
                  'dimension': TagDimension.custom,
                  'colorValue': 0xFF607D8B,
                  'isSystem': false,
                  'updatedAt': tSame.millisecondsSinceEpoch,
                },
              ],
              'grenades': [
                {
                  'uniqueId': 'skip-only-g1',
                  'title': '包内较旧烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.2,
                  'y': 0.2,
                  'createdAt': tOld.millisecondsSinceEpoch,
                  'updatedAt': tOld.millisecondsSinceEpoch,
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: exportSchemaVersion,
            packageType: packageTypeExport,
          ),
        );

        // 3) 多图 lanSync 包：包含双方冲突、各自元数据与各自墓碑
        multiLanPkgPath = p.join(tempDir.path, 'multi_lan_scoped.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tempDir.path, 'stage_multi_lan'),
            zipPath: multiLanPkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'tags': [
                {
                  'tagUuid': 'conf-tag-m1',
                  'mapName': 'Mirage',
                  'name': 'Mirage冲突标改名',
                  'dimension': TagDimension.custom,
                  'colorValue': 0xFFFF5722,
                  'isSystem': false,
                  'updatedAt': tSame.millisecondsSinceEpoch,
                },
                {
                  'tagUuid': 'conf-tag-d1',
                  'mapName': 'Dust2',
                  'name': 'Dust2冲突标改名',
                  'dimension': TagDimension.custom,
                  'colorValue': 0xFFE91E63,
                  'isSystem': false,
                  'updatedAt': tSame.millisecondsSinceEpoch,
                },
                {
                  'tagUuid': 'extra-meta-m1',
                  'mapName': 'Mirage',
                  'name': 'Mirage额外元标',
                  'dimension': TagDimension.custom,
                  'colorValue': 0xFF2196F3,
                  'isSystem': false,
                  'updatedAt': tNew.millisecondsSinceEpoch,
                },
                {
                  'tagUuid': 'extra-meta-d1',
                  'mapName': 'Dust2',
                  'name': 'Dust2额外元标',
                  'dimension': TagDimension.custom,
                  'colorValue': 0xFF3F51B5,
                  'isSystem': false,
                  'updatedAt': tNew.millisecondsSinceEpoch,
                },
              ],
              'grenadeTombstones': [
                {
                  'uniqueId': 'tomb-m1',
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'title': 'Mirage待删烟',
                  'type': GrenadeType.smoke,
                  'deletedAt': tNew.millisecondsSinceEpoch,
                },
                {
                  'uniqueId': 'tomb-d1',
                  'mapName': 'Dust2',
                  'layerName': 'Default',
                  'title': 'Dust2留守烟',
                  'type': GrenadeType.smoke,
                  'deletedAt': tNew.millisecondsSinceEpoch,
                },
              ],
              'entityTombstones': [
                {
                  'entityType': LanSyncEntityTombstoneType.tag,
                  'entityKey': 'tomb-tag-m1',
                  'mapName': 'Mirage',
                  'deletedAt': tNew.millisecondsSinceEpoch,
                  'payload': {'tagUuid': 'tomb-tag-m1'},
                },
                {
                  'entityType': LanSyncEntityTombstoneType.tag,
                  'entityKey': 'tomb-tag-d1',
                  'mapName': 'Dust2',
                  'deletedAt': tNew.millisecondsSinceEpoch,
                  'payload': {'tagUuid': 'tomb-tag-d1'},
                },
              ],
              'grenades': [
                {
                  'uniqueId': 'lan-m-new',
                  'title': 'Mirage新增烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.55,
                  'y': 0.55,
                  'tagUuids': ['conf-tag-m1'],
                  'createdAt': tNew.millisecondsSinceEpoch,
                  'updatedAt': tNew.millisecondsSinceEpoch,
                  'steps': const [],
                },
                {
                  'uniqueId': 'lan-d-new',
                  'title': 'Dust2新增烟',
                  'type': GrenadeType.flash,
                  'team': TeamType.ct,
                  'mapName': 'Dust2',
                  'layerName': 'Default',
                  'x': 0.65,
                  'y': 0.65,
                  'tagUuids': ['conf-tag-d1'],
                  'createdAt': tNew.millisecondsSinceEpoch,
                  'updatedAt': tNew.millisecondsSinceEpoch,
                  'steps': const [],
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
        globalOverlayServer = prevOverlay;
        await tester.runAsync(() async {
          await overlaySpy.dispose();
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final dataService = DataService(isar);

      // 验证 A：全 skip + 实际元数据写入勾选 skip 道具时返回成功导入并触发 reload_data
      late PackagePreviewResult skipMetaPreview;
      late PackagePreviewResult skipZeroPreview;
      late PackagePreviewResult multiLanPreview;
      await tester.runAsync(() async {
        skipMetaPreview = (await dataService.previewPackage(
          skipMetaNormalPkgPath,
          mode: ImportPackageMode.normal,
        ))!;
        skipZeroPreview = (await dataService.previewPackage(
          skipZeroMetaPkgPath,
          mode: ImportPackageMode.normal,
        ))!;
        multiLanPreview = (await dataService.previewPackage(
          multiLanPkgPath,
          mode: ImportPackageMode.lanSync,
        ))!;

        overlaySpy.recordedCommands.clear();
        final zeroMsg = await dataService.importFromPreview(
          skipZeroPreview,
          const {'skip-only-g1'},
          mode: ImportPackageMode.normal,
        );
        expect(zeroMsg, '未导入：跳过 1 个较旧版本');
        expect(overlaySpy.recordedCommands, isEmpty);

        final skipWithWriteMsg = await dataService.importFromPreview(
          skipMetaPreview,
          const {'skip-only-g1'},
          mode: ImportPackageMode.normal,
        );
        expect(skipWithWriteMsg, startsWith('成功导入：'));
        expect(skipWithWriteMsg, contains('标签同步 1 条'));
        expect(skipWithWriteMsg, contains('跳过 1 个较旧版本'));
        expect(overlaySpy.recordedCommands, equals(['reload_data']));

        // 清掉刚才写入的新标，再测 ImportPreviewScreen 默认普通/云包对全 skip+元数据放行
        await isar.writeTxn(() async {
          await isar.tags
              .filter()
              .tagUuidEqualTo('new-skip-meta-tag')
              .deleteAll();
        });
      });

      String? normalScreenResult;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () async {
                  normalScreenResult = await Navigator.push<String>(
                    ctx,
                    MaterialPageRoute(
                      builder: (_) => ImportPreviewScreen(
                        filePath: skipMetaNormalPkgPath,
                        importMode: ImportPackageMode.normal,
                      ),
                    ),
                  );
                },
                child: const Text('打开普通跳过包'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开普通跳过包'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      for (var i = 0; i < 120; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.byType(ImportPreviewBottomActionBar).evaluate().isNotEmpty) {
          break;
        }
      }
      var confirmBtn = tester.widget<ElevatedButton>(
        find.descendant(
          of: find.byType(ImportPreviewBottomActionBar),
          matching: find.byType(ElevatedButton),
        ),
      );
      expect(confirmBtn.onPressed, isNotNull);
      await tester.tap(
        find.descendant(
          of: find.byType(ImportPreviewBottomActionBar),
          matching: find.byType(ElevatedButton),
        ),
      );
      for (var i = 0; i < 80 && normalScreenResult == null; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      expect(normalScreenResult, startsWith('成功导入：'));
      expect(
        isar.tags.filter().tagUuidEqualTo('new-skip-meta-tag').findAllSync(),
        hasLength(1),
      );

      // 验证 B：lanSync 下存在可导道具但全部取消勾选时禁用确认并阻断导入和墓碑
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('lan_deselect_with_meta_tomb'),
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: ImportPreviewScreen(
              filePath: multiLanPkgPath,
              importMode: ImportPackageMode.lanSync,
            ),
          ),
        ),
      );
      for (var i = 0; i < 120; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.byType(ImportPreviewMapSelectionView).evaluate().isNotEmpty) {
          break;
        }
      }
      for (final mapName in const ['Mirage', 'Dust2']) {
        await tester.tap(find.text(mapName));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.tap(
          find.descendant(
            of: find.byType(ImportPreviewSelectAllBar),
            matching: find.byType(Checkbox),
          ),
        );
        await tester.pump();
        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pump();
      }
      confirmBtn = tester.widget<ElevatedButton>(
        find.descendant(
          of: find.byType(ImportPreviewBottomActionBar),
          matching: find.byType(ElevatedButton),
        ),
      );
      expect(confirmBtn.onPressed, isNull);

      await tester.runAsync(() async {
        final blockedMsg = await dataService.importFromPreview(
          multiLanPreview,
          const <String>{},
          mode: ImportPackageMode.lanSync,
        );
        expect(blockedMsg, '未选择任何道具');
        expect(isar.grenades.getSync(gMirageVictim.id), isNotNull);
        expect(isar.grenades.getSync(gDustVictim.id), isNotNull);
        expect(isar.tags.getSync(tMirageVictim.id), isNotNull);
        expect(isar.tags.getSync(tDustVictim.id), isNotNull);
        expect(
          isar.tags.filter().tagUuidEqualTo('extra-meta-m1').findAllSync(),
          isEmpty,
        );
        final savedTombs = await LanSyncLocalStore().loadGrenadeTombstones();
        expect(savedTombs, isEmpty);

        // 验证 C：lanSync 部分勾选（仅选 Mirage 道具）冲突收集、墓碑应用与元数据三方过滤一致
        final tagConflicts = await dataService.collectTagConflicts(
          multiLanPreview,
          const {'lan-m-new'},
          mode: ImportPackageMode.lanSync,
        );
        expect(
          tagConflicts.tagConflicts.map((c) => c.sharedTag.tagUuid).toList(),
          equals(['conf-tag-m1']),
        );

        final partialMsg = await dataService.importFromPreview(
          multiLanPreview,
          const {'lan-m-new'},
          tagResolutions: const {
            'mirage|conf-tag-m1': ImportTagConflictResolution.local,
          },
          mode: ImportPackageMode.lanSync,
        );
        expect(partialMsg, startsWith('成功导入：'));
        expect(isar.grenades.getSync(gMirageVictim.id), isNull);
        expect(isar.tags.getSync(tMirageVictim.id), isNull);
        expect(
          isar.tags.filter().tagUuidEqualTo('extra-meta-m1').findAllSync(),
          hasLength(1),
        );
        expect(isar.grenades.getSync(gDustVictim.id), isNotNull);
        expect(isar.tags.getSync(tDustVictim.id), isNotNull);
        expect(
          isar.tags.filter().tagUuidEqualTo('extra-meta-d1').findAllSync(),
          isEmpty,
        );
        final postTombs = await LanSyncLocalStore().loadGrenadeTombstones();
        expect(postTombs.containsKey('tomb-m1'), isTrue);
        expect(postTombs.containsKey('tomb-d1'), isFalse);
      });

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    test('importFromPreview 在包文件缺失时返回文件格式错误或无数据且绝不执行墓碑删除', () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_missing_zip_');
      final isar = await _openTestIsar(
        tempDir,
        'missing_zip_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final folder = FavoriteFolder(
        mapId: map.id,
        name: '保留收藏夹',
        nameKey: '保留收藏夹',
      );
      final keepGrenade = Grenade(
        title: '保留道具',
        type: GrenadeType.smoke,
        xRatio: 0.3,
        yRatio: 0.3,
        uniqueId: 'keep-grenade-1',
        created: DateTime(2026, 11, 20),
        updated: DateTime(2026, 11, 20),
      );
      await isar.writeTxn(() async {
        await isar.favoriteFolders.put(folder);
        await isar.grenades.put(keepGrenade);
        keepGrenade.layer.value = layer;
        await keepGrenade.layer.save();
      });

      final tDelete = DateTime(2026, 11, 25).millisecondsSinceEpoch;
      final preview = PackagePreviewResult(
        filePath: p.join(tempDir.path, 'does_not_exist.cs2pkg'),
        memoryImages: const {},
        schemaVersion: lanSyncSchemaVersion,
        packageType: packageTypeLanSync,
        isTrustedPackage: true,
        isLegacyPackage: false,
        grenadesByMap: {
          'Mirage': [
            GrenadePreviewItem(
              rawData: {
                'uniqueId': 'incoming-new-1',
                'title': '待导入道具',
                'type': GrenadeType.smoke,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'steps': const [],
              },
              uniqueId: 'incoming-new-1',
              title: '待导入道具',
              type: GrenadeType.smoke,
              mapName: 'Mirage',
              layerName: 'Default',
              status: ImportStatus.newItem,
              updatedAt: DateTime(2026, 11, 25),
            ),
          ],
        },
        grenadeTombstones: [
          PackageGrenadeTombstoneData(
            uniqueId: 'keep-grenade-1',
            mapName: 'Mirage',
            deletedAt: tDelete,
          ),
        ],
        entityTombstones: [
          PackageEntityTombstoneData(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey: buildFavoriteFolderTombstoneKey(
              mapName: 'Mirage',
              nameKey: '保留收藏夹',
            ),
            mapName: 'Mirage',
            deletedAt: tDelete,
            payload: const {
              'nameKey': '保留收藏夹',
              'deleteStrategy': 'unfavorite',
            },
          ),
        ],
      );

      final result = await DataService(isar).importFromPreview(
        preview,
        const {'incoming-new-1'},
        mode: ImportPackageMode.lanSync,
      );
      expect(result, '文件格式错误或无数据');
      expect(isar.grenades.getSync(keepGrenade.id), isNotNull);
      expect(isar.favoriteFolders.getSync(folder.id), isNotNull);
      final store = LanSyncLocalStore();
      expect(await store.loadGrenadeTombstones(), isEmpty);
      expect(await store.loadEntityTombstones(), isEmpty);
    });

    test('applyEntityTombstones 面对降序输入(B删除排在A->B之前)按时间升序执行且不复活僵尸B', () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_folder_desc_');
      final isar = await _openTestIsar(
        tempDir,
        'folder_desc_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final t0 = DateTime(2026, 11, 25, 10, 0);
      final t1 = DateTime(2026, 11, 25, 10, 5).millisecondsSinceEpoch;
      final t2 = DateTime(2026, 11, 25, 10, 10).millisecondsSinceEpoch;

      final folderA = FavoriteFolder(
        mapId: map.id,
        name: 'A',
        nameKey: 'a',
        sortOrder: 1,
        created: t0,
        updated: t0,
      );
      final grenadeInA = Grenade(
        title: 'A夹内道具',
        type: GrenadeType.smoke,
        xRatio: 0.4,
        yRatio: 0.4,
        isFavorite: true,
        uniqueId: 'g-in-a',
        created: t0,
        updated: t0,
      );
      await isar.writeTxn(() async {
        await isar.favoriteFolders.put(folderA);
        grenadeInA.favoriteFolderId = folderA.id;
        await isar.grenades.put(grenadeInA);
        grenadeInA.layer.value = layer;
        await grenadeInA.layer.save();
      });

      final preview = PackagePreviewResult(
        filePath: 'dummy.cs2pkg',
        memoryImages: const {},
        grenadesByMap: const {},
        schemaVersion: lanSyncSchemaVersion,
        packageType: packageTypeLanSync,
        isTrustedPackage: true,
        isLegacyPackage: false,
        entityTombstones: [
          PackageEntityTombstoneData(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey: buildFavoriteFolderTombstoneKey(
              mapName: 'Mirage',
              nameKey: 'b',
            ),
            mapName: 'Mirage',
            deletedAt: t2,
            payload: const {
              'nameKey': 'b',
              'deleteStrategy': 'moveToDefault',
            },
          ),
          PackageEntityTombstoneData(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey: buildFavoriteFolderTombstoneKey(
              mapName: 'Mirage',
              nameKey: 'a',
            ),
            mapName: 'Mirage',
            deletedAt: t1,
            payload: const {
              'nameKey': 'a',
              'renamedToNameKey': 'b',
              'renamedToName': 'B',
            },
          ),
        ],
      );

      final importer =
          PackageTombstoneAndMapImporter(isar, MediaCleanupDelegate(isar));
      final res = await importer.applyEntityTombstones(preview);
      expect(res.deletedCount, 2);

      final folders =
          await isar.favoriteFolders.filter().mapIdEqualTo(map.id).findAll();
      expect(folders.any((f) => f.nameKey == 'a'), isFalse);
      expect(folders.any((f) => f.nameKey == 'b'), isFalse);
      final defaultFolder = folders
          .where((f) => f.name == FavoriteFolderService.defaultFolderName)
          .single;
      final refreshedGrenade = isar.grenades.getSync(grenadeInA.id)!;
      expect(refreshedGrenade.isFavorite, isTrue);
      expect(refreshedGrenade.favoriteFolderId, defaultFolder.id);
    });

    test('upsertFavoriteFoldersForImport 同内容仅updatedAt较新时不落库计数，全skip保持跳过提示',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_folder_noop_');
      final isar = await _openTestIsar(
        tempDir,
        'folder_noop_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final tLocalFolder = DateTime(2026, 11, 24, 10);
      final tPkgFolderNewer = DateTime(2026, 11, 25, 10);
      final tLocalGrenadeNewer = DateTime(2026, 11, 25, 12);
      final tPkgGrenadeOlder = DateTime(2026, 11, 24, 12);

      final localFolder = FavoriteFolder(
        mapId: map.id,
        name: 'A点常用',
        nameKey: 'a点常用',
        sortOrder: 3,
        created: tLocalFolder,
        updated: tLocalFolder,
      );
      final localGrenade = Grenade(
        title: '本地新版烟',
        type: GrenadeType.smoke,
        xRatio: 0.25,
        yRatio: 0.25,
        uniqueId: 'g-skip-folder-noop',
        created: tPkgGrenadeOlder,
        updated: tLocalGrenadeNewer,
      );
      await isar.writeTxn(() async {
        await isar.favoriteFolders.put(localFolder);
        await isar.grenades.put(localGrenade);
        localGrenade.layer.value = layer;
        await localGrenade.layer.save();
      });

      final directPreview = PackagePreviewResult(
        filePath: 'dummy.cs2pkg',
        memoryImages: const {},
        grenadesByMap: const {},
        schemaVersion: exportSchemaVersion,
        favoriteFolders: [
          PackageFavoriteFolderData(
            mapName: 'Mirage',
            name: 'A点常用',
            nameKey: 'a点常用',
            sortOrder: 3,
            createdAt: tLocalFolder.millisecondsSinceEpoch,
            updatedAt: tPkgFolderNewer.millisecondsSinceEpoch,
          ),
        ],
      );
      var changedCount = -1;
      await PackageImportEntityUpserter(isar).upsertFavoriteFoldersForImport(
        directPreview,
        onChangedCount: (count) => changedCount = count,
      );
      expect(changedCount, 0);
      expect(
        isar.favoriteFolders.getSync(localFolder.id)!.updatedAt,
        tLocalFolder,
      );

      final pkgPath = p.join(tempDir.path, 'skip_plus_same_folder.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_same_folder'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': exportSchemaVersion,
            'favoriteFolders': [
              {
                'mapName': 'Mirage',
                'name': 'A点常用',
                'nameKey': 'a点常用',
                'sortOrder': 3,
                'createdAt': tLocalFolder.millisecondsSinceEpoch,
                'updatedAt': tPkgFolderNewer.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'g-skip-folder-noop',
                'title': '包内旧烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.25,
                'y': 0.25,
                'createdAt': tPkgGrenadeOlder.millisecondsSinceEpoch,
                'updatedAt': tPkgGrenadeOlder.millisecondsSinceEpoch,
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
      final summary = await dataService.importFromPreview(
        preview!,
        const {'g-skip-folder-noop'},
      );
      expect(summary, '未导入：跳过 1 个较旧版本');
    });

    test('upsertTagsForImport 同包同图两份不同tagUuid同语义未落库标签映射正整数id且仅计数1次', () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_dup_sem_tag_');
      final isar = await _openTestIsar(
        tempDir,
        'dup_sem_tag_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, _) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final t1 = DateTime(2026, 11, 25, 10).millisecondsSinceEpoch;
      final t2 = DateTime(2026, 11, 25, 11).millisecondsSinceEpoch;

      final preview = PackagePreviewResult(
        filePath: 'dummy.cs2pkg',
        memoryImages: const {},
        schemaVersion: exportSchemaVersion,
        tags: [
          PackageTagData(
            tagUuid: 'dup-sem-u1',
            mapName: 'Mirage',
            name: '碰撞语义标',
            dimension: TagDimension.custom,
            colorValue: 0xFF4CAF50,
            isSystem: false,
            updatedAt: t1,
          ),
          PackageTagData(
            tagUuid: 'dup-sem-u2',
            mapName: 'Mirage',
            name: '碰撞语义标',
            dimension: TagDimension.custom,
            colorValue: 0xFF2196F3,
            isSystem: false,
            updatedAt: t2,
          ),
        ],
        grenadesByMap: {
          'Mirage': [
            GrenadePreviewItem(
              rawData: const {
                'uniqueId': 'g-dup-tag-ref',
                'mapName': 'Mirage',
                'tagUuids': ['dup-sem-u1', 'dup-sem-u2'],
              },
              uniqueId: 'g-dup-tag-ref',
              title: '引用双标签',
              type: GrenadeType.smoke,
              mapName: 'Mirage',
              layerName: 'Default',
              status: ImportStatus.newItem,
              updatedAt: DateTime(2026, 11, 25, 11),
            ),
          ],
        },
      );

      var changedCount = -1;
      final tagIdByUuid =
          await PackageImportEntityUpserter(isar).upsertTagsForImport(
        preview,
        const {'dup-sem-u1', 'dup-sem-u2'},
        tagResolutions: const {},
        onChangedCount: (count) => changedCount = count,
      );

      expect(changedCount, 1);
      final id1 = tagIdByUuid[scopedTagUuidKey('Mirage', 'dup-sem-u1')];
      final id2 = tagIdByUuid[scopedTagUuidKey('Mirage', 'dup-sem-u2')];
      expect(id1, isNotNull);
      expect(id2, isNotNull);
      expect(id1!, greaterThan(0));
      expect(id1, isNot(Isar.autoIncrement));
      expect(id2, equals(id1));

      final savedTags = await isar.tags
          .filter()
          .mapIdEqualTo(map.id)
          .and()
          .nameEqualTo('碰撞语义标')
          .findAll();
      expect(savedTags, hasLength(1));
      expect(savedTags.single.id, id1);
      expect(savedTags.single.colorValue, 0xFF2196F3);
    });

    test(
        'collectImportConflictNotice 部分勾选仅提示所选地图删除冲突，collectAreaConflicts 支持无tags纯区域包',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_notice_area_only_');
      final isar = await _openTestIsar(
        tempDir,
        'notice_area_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (mirage, mirageLayer) =
          await _createMapWithDefaultLayer(isar, 'Mirage');
      final (dust2, dustLayer) =
          await _createMapWithDefaultLayer(isar, 'Dust2');

      final tDelete = DateTime(2026, 11, 25, 10);
      final tLocalNewer = DateTime(2026, 11, 25, 12);
      final tSameArea = DateTime(2026, 11, 25, 11);

      final gMirageNewer = Grenade(
        title: 'Mirage待删冲突烟',
        type: GrenadeType.smoke,
        xRatio: 0.2,
        yRatio: 0.2,
        uniqueId: 'm-del-conflict',
        created: tDelete,
        updated: tLocalNewer,
      );
      final gDustNewer = Grenade(
        title: 'Dust2未选冲突烟',
        type: GrenadeType.smoke,
        xRatio: 0.3,
        yRatio: 0.3,
        uniqueId: 'd-del-conflict',
        created: tDelete,
        updated: tLocalNewer,
      );
      final fMirageNewer = FavoriteFolder(
        mapId: mirage.id,
        name: 'Mirage冲突夹',
        nameKey: 'mirage冲突夹',
        created: tDelete,
        updated: tLocalNewer,
      );
      final fDustNewer = FavoriteFolder(
        mapId: dust2.id,
        name: 'Dust2未选夹',
        nameKey: 'dust2未选夹',
        created: tDelete,
        updated: tLocalNewer,
      );
      final areaTagByUuid = Tag(
        tagUuid: 'pure-area-uuid-1',
        name: 'A包点区域',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.area,
        mapId: mirage.id,
        updated: tSameArea,
      );
      final areaTagBySemantic = Tag(
        tagUuid: 'local-sem-area-uuid',
        name: 'B包点语义区域',
        colorValue: 0xFFFF9800,
        dimension: TagDimension.area,
        mapId: mirage.id,
        updated: tSameArea,
      );
      await isar.writeTxn(() async {
        await isar.grenades.putAll([gMirageNewer, gDustNewer]);
        gMirageNewer.layer.value = mirageLayer;
        gDustNewer.layer.value = dustLayer;
        await gMirageNewer.layer.save();
        await gDustNewer.layer.save();
        await isar.favoriteFolders.putAll([fMirageNewer, fDustNewer]);
        await isar.tags.putAll([areaTagByUuid, areaTagBySemantic]);
        await isar.mapAreas.putAll([
          MapArea(
            name: 'A包点区域',
            colorValue: 0xFF4CAF50,
            strokes: '[{"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.2}]}]',
            mapId: mirage.id,
            layerId: mirageLayer.id,
            tagId: areaTagByUuid.id,
            createdAt: tSameArea,
            updated: tSameArea,
          ),
          MapArea(
            name: 'B包点语义区域',
            colorValue: 0xFFFF9800,
            strokes: '[{"points":[{"x":0.3,"y":0.3},{"x":0.4,"y":0.4}]}]',
            mapId: mirage.id,
            layerId: mirageLayer.id,
            tagId: areaTagBySemantic.id,
            createdAt: tSameArea,
            updated: tSameArea,
          ),
        ]);
      });

      final preview = PackagePreviewResult(
        filePath: 'dummy.cs2pkg',
        memoryImages: const {},
        schemaVersion: lanSyncSchemaVersion,
        packageType: packageTypeLanSync,
        isTrustedPackage: true,
        isLegacyPackage: false,
        tags: const [],
        areas: [
          PackageAreaData(
            tagUuid: 'pure-area-uuid-1',
            mapName: 'Mirage',
            layerName: 'Default',
            name: 'A包点区域',
            colorValue: 0xFF4CAF50,
            strokes: '[{"points":[{"x":0.7,"y":0.7},{"x":0.8,"y":0.8}]}]',
            createdAt: tSameArea.millisecondsSinceEpoch,
            updatedAt: tSameArea.millisecondsSinceEpoch,
          ),
          PackageAreaData(
            tagUuid: 'remote-diff-uuid-2',
            mapName: 'Mirage',
            layerName: 'Default',
            name: 'B包点语义区域',
            colorValue: 0xFFFF9800,
            strokes: '[{"points":[{"x":0.8,"y":0.8},{"x":0.9,"y":0.9}]}]',
            createdAt: tSameArea.millisecondsSinceEpoch,
            updatedAt: tSameArea.millisecondsSinceEpoch,
          ),
        ],
        grenadesByMap: {
          'Mirage': [
            GrenadePreviewItem(
              rawData: const {
                'uniqueId': 'm-pick-1',
                'mapName': 'Mirage',
              },
              uniqueId: 'm-pick-1',
              title: 'Mirage勾选烟',
              type: GrenadeType.smoke,
              mapName: 'Mirage',
              layerName: 'Default',
              status: ImportStatus.newItem,
              updatedAt: tLocalNewer,
            ),
          ],
          'Dust2': [
            GrenadePreviewItem(
              rawData: const {
                'uniqueId': 'd-unpicked-1',
                'mapName': 'Dust2',
              },
              uniqueId: 'd-unpicked-1',
              title: 'Dust2未勾选烟',
              type: GrenadeType.flash,
              mapName: 'Dust2',
              layerName: 'Default',
              status: ImportStatus.newItem,
              updatedAt: tLocalNewer,
            ),
          ],
        },
        grenadeTombstones: [
          PackageGrenadeTombstoneData(
            uniqueId: 'm-del-conflict',
            mapName: 'Mirage',
            deletedAt: tDelete.millisecondsSinceEpoch,
          ),
          PackageGrenadeTombstoneData(
            uniqueId: 'd-del-conflict',
            mapName: 'Dust2',
            deletedAt: tDelete.millisecondsSinceEpoch,
          ),
        ],
        entityTombstones: [
          PackageEntityTombstoneData(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey: buildFavoriteFolderTombstoneKey(
              mapName: 'Mirage',
              nameKey: 'mirage冲突夹',
            ),
            mapName: 'Mirage',
            deletedAt: tDelete.millisecondsSinceEpoch,
            payload: const {'nameKey': 'mirage冲突夹'},
          ),
          PackageEntityTombstoneData(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey: buildFavoriteFolderTombstoneKey(
              mapName: 'Dust2',
              nameKey: 'dust2未选夹',
            ),
            mapName: 'Dust2',
            deletedAt: tDelete.millisecondsSinceEpoch,
            payload: const {'nameKey': 'dust2未选夹'},
          ),
        ],
      );

      final dataService = DataService(isar);
      final notice = await dataService.collectImportConflictNotice(
        preview,
        const {'m-pick-1'},
        mode: ImportPackageMode.lanSync,
      );
      expect(
        notice.newerLocalDeleteConflicts.map((e) => e.uniqueId).toList(),
        equals(['m-del-conflict']),
      );
      expect(
        notice.newerLocalFavoriteFolderDeletes,
        equals(['Mirage / Mirage冲突夹']),
      );

      final areaConflicts = await dataService.collectAreaConflicts(
        preview,
        const {'m-pick-1'},
        tagResolutions: const {},
        mode: ImportPackageMode.lanSync,
      );
      expect(areaConflicts, hasLength(2));
      expect(
        areaConflicts.map((c) => c.tagName).toSet(),
        equals({'A包点区域', 'B包点语义区域'}),
      );
      expect(
        areaConflicts.every(
          (c) => c.mapName == 'Mirage' && c.layers.single == 'Default',
        ),
        isTrue,
      );
    });

    testWidgets('ImportPreviewScreen 多地图部分勾选时底部操作栏仅累加已选地图元数据与墓碑数',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar isar;
      late String pkgPath;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_preview_map_cnt_');
        isar = await _openTestIsar(
          tempDir,
          'preview_map_cnt_${DateTime.now().microsecondsSinceEpoch}',
        );
        await _createMapWithDefaultLayer(isar, 'Mirage');
        await _createMapWithDefaultLayer(isar, 'Dust2');

        final tNow = DateTime(2026, 11, 25, 14).millisecondsSinceEpoch;
        pkgPath = p.join(tempDir.path, 'multi_map_scoped_counts.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tempDir.path, 'stage_scoped_cnt'),
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'tags': [
                {
                  'tagUuid': 'cnt-m-1',
                  'mapName': 'Mirage',
                  'name': 'M标1',
                  'dimension': TagDimension.custom,
                  'colorValue': 0xFF4CAF50,
                  'isSystem': false,
                  'updatedAt': tNow,
                },
                {
                  'tagUuid': 'cnt-m-2',
                  'mapName': 'Mirage',
                  'name': 'M标2',
                  'dimension': TagDimension.custom,
                  'colorValue': 0xFF2196F3,
                  'isSystem': false,
                  'updatedAt': tNow,
                },
                {
                  'tagUuid': 'cnt-d-1',
                  'mapName': 'Dust2',
                  'name': 'D标1',
                  'dimension': TagDimension.custom,
                  'colorValue': 0xFFFF5722,
                  'isSystem': false,
                  'updatedAt': tNow,
                },
                {
                  'tagUuid': 'cnt-d-2',
                  'mapName': 'Dust2',
                  'name': 'D标2',
                  'dimension': TagDimension.custom,
                  'colorValue': 0xFF9C27B0,
                  'isSystem': false,
                  'updatedAt': tNow,
                },
                {
                  'tagUuid': 'cnt-d-3',
                  'mapName': 'Dust2',
                  'name': 'D标3',
                  'dimension': TagDimension.custom,
                  'colorValue': 0xFF795548,
                  'isSystem': false,
                  'updatedAt': tNow,
                },
              ],
              'grenadeTombstones': [
                {
                  'uniqueId': 'cnt-tomb-m1',
                  'mapName': 'Mirage',
                  'deletedAt': tNow,
                },
                {
                  'uniqueId': 'cnt-tomb-d1',
                  'mapName': 'Dust2',
                  'deletedAt': tNow,
                },
                {
                  'uniqueId': 'cnt-tomb-d2',
                  'mapName': 'Dust2',
                  'deletedAt': tNow,
                },
              ],
              'grenades': [
                {
                  'uniqueId': 'cnt-g-m1',
                  'title': 'Mirage道具',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.4,
                  'y': 0.4,
                  'createdAt': tNow,
                  'updatedAt': tNow,
                  'steps': const [],
                },
                {
                  'uniqueId': 'cnt-g-d1',
                  'title': 'Dust2道具',
                  'type': GrenadeType.flash,
                  'team': TeamType.ct,
                  'mapName': 'Dust2',
                  'layerName': 'Default',
                  'x': 0.6,
                  'y': 0.6,
                  'createdAt': tNow,
                  'updatedAt': tNow,
                  'steps': const [],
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
            home: ImportPreviewScreen(
              filePath: pkgPath,
              importMode: ImportPackageMode.lanSync,
            ),
          ),
        ),
      );

      for (var i = 0; i < 120; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.byType(ImportPreviewMapSelectionView).evaluate().isNotEmpty) {
          break;
        }
      }

      var bar = tester.widget<ImportPreviewBottomActionBar>(
        find.byType(ImportPreviewBottomActionBar),
      );
      expect(bar.grenadeCount, 2);
      expect(bar.metadataCount, 5);
      expect(bar.tombstoneCount, 3);
      expect(find.text('确认导入 (2 个道具 + 元数据 5 项 + 删除 3 条)'), findsOneWidget);

      await tester.tap(find.text('Dust2'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(
        find.descendant(
          of: find.byType(ImportPreviewSelectAllBar),
          matching: find.byType(Checkbox),
        ),
      );
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pump();

      bar = tester.widget<ImportPreviewBottomActionBar>(
        find.byType(ImportPreviewBottomActionBar),
      );
      expect(bar.grenadeCount, 1);
      expect(bar.metadataCount, 2);
      expect(bar.tombstoneCount, 1);
      expect(find.text('确认导入 (1 个道具 + 元数据 2 项 + 删除 1 条)'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  group('第十轮数据同步语义匹配、跨图预览统计与缓存清理回归', () {
    test(
        '无 tags 纯区域包及缺失 sharedTag 区域按 area.name 语义匹配覆写笔画并清墓碑，sharedTag 异名时不误匹配',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_area_semantic_pkg_');
      final isar = await _openTestIsar(tempDir, 'area_semantic_pkg');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (mirage, mirageLayer) =
          await _createMapWithDefaultLayer(isar, 'Mirage');
      final tOld = DateTime(2026, 11, 20, 10);
      final tSame = DateTime(2026, 11, 21, 10);
      final tNew = DateTime(2026, 11, 22, 10);

      late Tag tagA;
      late Tag tagB;
      late MapArea areaA;
      late MapArea areaB;
      await isar.writeTxn(() async {
        tagA = Tag(
          tagUuid: 'local-area-a-uuid',
          name: 'A区掩体',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: mirage.id,
          updated: tSame,
        );
        tagB = Tag(
          tagUuid: 'local-area-b-uuid',
          name: 'B区掩体',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.area,
          mapId: mirage.id,
          updated: tOld,
        );
        await isar.tags.putAll([tagA, tagB]);
        areaA = MapArea(
          name: 'A区掩体',
          colorValue: 0xFF4CAF50,
          strokes: '[{"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.2}]}]',
          mapId: mirage.id,
          layerId: mirageLayer.id,
          tagId: tagA.id,
          createdAt: tOld,
          updated: tSame,
        );
        areaB = MapArea(
          name: 'B区掩体',
          colorValue: 0xFF2196F3,
          strokes: '[{"points":[{"x":0.2,"y":0.2},{"x":0.3,"y":0.3}]}]',
          mapId: mirage.id,
          layerId: mirageLayer.id,
          tagId: tagB.id,
          createdAt: tOld,
          updated: tOld,
        );
        await isar.mapAreas.putAll([areaA, areaB]);
      });

      final store = LanSyncLocalStore();
      await store.upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.area,
          entityKey: buildAreaTombstoneKey(
            tagUuid: 'local-area-a-uuid',
            layerName: 'Default',
          ),
          mapName: 'Mirage',
          deletedAt: tOld.millisecondsSinceEpoch,
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.area,
          entityKey: buildAreaTombstoneKey(
            tagUuid: 'local-area-b-uuid',
            layerName: 'Default',
          ),
          mapName: 'Mirage',
          deletedAt: tOld.millisecondsSinceEpoch,
        ),
      ]);

      final dataService = DataService(isar);
      const strokesA = '[{"points":[{"x":0.6,"y":0.6},{"x":0.7,"y":0.7}]}]';
      final purePkgPath = p.join(tempDir.path, 'pure_area_only.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_pure_area'),
          zipPath: purePkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': const [],
            'areas': [
              {
                'tagUuid': 'remote-area-a-uuid',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': 'A区掩体',
                'colorValue': 0xFF4CAF50,
                'strokes': strokesA,
                'createdAt': tOld.millisecondsSinceEpoch,
                'updatedAt': tSame.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'pure-area-g1',
                'title': '纯区域引用烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'tagUuids': ['remote-area-a-uuid'],
                'createdAt': tSame.millisecondsSinceEpoch,
                'updatedAt': tSame.millisecondsSinceEpoch,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final purePreview = await dataService.previewPackage(
        purePkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(purePreview, isNotNull);
      final pureConflicts = await dataService.collectAreaConflicts(
        purePreview!,
        const {'pure-area-g1'},
        tagResolutions: const {},
        mode: ImportPackageMode.lanSync,
      );
      expect(pureConflicts, hasLength(1));
      expect(pureConflicts.single.tagUuid, 'remote-area-a-uuid');
      expect(pureConflicts.single.tagName, 'A区掩体');

      await dataService.importFromPreview(
        purePreview,
        const {'pure-area-g1'},
        areaResolutions: {
          scopedTagUuidKey('Mirage', 'remote-area-a-uuid'):
              ImportAreaConflictResolution.overwriteShared,
        },
        mode: ImportPackageMode.lanSync,
      );
      final updatedAreaA = await isar.mapAreas.get(areaA.id);
      expect(updatedAreaA?.strokes, strokesA);
      final tombstonesAfterPure = await store.loadEntityTombstones();
      expect(
        tombstonesAfterPure.values.any(
          (e) =>
              e.entityType == LanSyncEntityTombstoneType.area &&
              e.entityKey ==
                  buildAreaTombstoneKey(
                    tagUuid: 'local-area-a-uuid',
                    layerName: 'Default',
                  ),
        ),
        isFalse,
      );

      // 补验包内存在其他 tags 但缺失对应 sharedTag，且另一条 sharedTag 与 area.name 异名时不误匹配
      const strokesB = '[{"points":[{"x":0.8,"y":0.8},{"x":0.9,"y":0.9}]}]';
      final mixedPkgPath = p.join(tempDir.path, 'mixed_area_pkg.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_mixed_area'),
          zipPath: mixedPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'mismatch-shared-uuid',
                'mapName': 'Mirage',
                'name': '全新定义名',
                'dimension': TagDimension.area,
                'colorValue': 0xFFFF5722,
                'isSystem': false,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'remote-area-b-uuid',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': 'B区掩体',
                'colorValue': 0xFF2196F3,
                'strokes': strokesB,
                'createdAt': tOld.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'mismatch-shared-uuid',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': 'A区掩体',
                'colorValue': 0xFFFF5722,
                'strokes': strokesB,
                'createdAt': tOld.millisecondsSinceEpoch,
                'updatedAt': tSame.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'mixed-area-g1',
                'title': '混合区域道具',
                'type': GrenadeType.flash,
                'team': TeamType.ct,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.4,
                'y': 0.4,
                'tagUuids': ['remote-area-b-uuid', 'mismatch-shared-uuid'],
                'createdAt': tNew.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final mixedPreview = await dataService.previewPackage(
        mixedPkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(mixedPreview, isNotNull);
      final mixedConflicts = await dataService.collectAreaConflicts(
        mixedPreview!,
        const {'mixed-area-g1'},
        tagResolutions: const {},
        mode: ImportPackageMode.lanSync,
      );
      expect(mixedConflicts, isEmpty);

      await dataService.importFromPreview(
        mixedPreview,
        const {'mixed-area-g1'},
        mode: ImportPackageMode.lanSync,
      );
      final updatedAreaB = await isar.mapAreas.get(areaB.id);
      expect(updatedAreaB?.strokes, strokesB);
      final unchangedAreaA = await isar.mapAreas.get(areaA.id);
      expect(unchangedAreaA?.strokes, strokesA);
      final tombstonesAfterMixed = await store.loadEntityTombstones();
      expect(
        tombstonesAfterMixed.values.any(
          (e) =>
              e.entityType == LanSyncEntityTombstoneType.area &&
              e.entityKey ==
                  buildAreaTombstoneKey(
                    tagUuid: 'local-area-b-uuid',
                    layerName: 'Default',
                  ),
        ),
        isFalse,
      );
    });

    test('跨图已占用 tagUuid 不弹假冲突也不虚增预览计数，缺失地图/楼层仅在可创建时计数', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_preview_cross_creatable_');
      final isar = await _openTestIsar(tempDir, 'preview_cross_creatable');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (mapA, _) = await _createMapWithDefaultLayer(isar, 'MapA');
      final (mapB, _) = await _createMapWithDefaultLayer(isar, 'MapB');
      final tSame = DateTime(2026, 11, 23, 10);
      final tNew = DateTime(2026, 11, 24, 10);

      await isar.writeTxn(() async {
        await isar.tags.putAll([
          Tag(
            tagUuid: 'occupied-uuid',
            name: 'A占用标',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.custom,
            mapId: mapA.id,
            updated: tSame,
          ),
          Tag(
            tagUuid: 'local-b-only-uuid',
            name: '同名同内容标',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.custom,
            mapId: mapB.id,
            updated: tSame,
          ),
        ]);
      });

      final dataService = DataService(isar);
      final sameTimeCrossPreview = PackagePreviewResult(
        filePath: 'dummy.cs2pkg',
        memoryImages: const {},
        schemaVersion: lanSyncSchemaVersion,
        packageType: packageTypeLanSync,
        isTrustedPackage: true,
        isLegacyPackage: false,
        tags: [
          PackageTagData(
            tagUuid: 'occupied-uuid',
            mapName: 'MapB',
            name: '同名同内容标',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.custom,
            isSystem: false,
            updatedAt: tSame.millisecondsSinceEpoch,
          ),
        ],
        grenadesByMap: {
          'MapB': [
            GrenadePreviewItem(
              rawData: const {'uniqueId': 'g-cross-1', 'mapName': 'MapB'},
              uniqueId: 'g-cross-1',
              title: '跨图道具',
              type: GrenadeType.smoke,
              mapName: 'MapB',
              layerName: 'Default',
              status: ImportStatus.newItem,
              updatedAt: tSame,
            ),
          ],
        },
      );

      final conflicts = await dataService.collectTagConflicts(
        sameTimeCrossPreview,
        const {'g-cross-1'},
        mode: ImportPackageMode.lanSync,
      );
      expect(conflicts.tagConflicts, isEmpty);

      final uncreatablePkgPath =
          p.join(tempDir.path, 'uncreatable_meta.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_uncreatable'),
          zipPath: uncreatablePkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'occupied-uuid',
                'mapName': 'MapB',
                'name': '同名同内容标',
                'dimension': TagDimension.custom,
                'colorValue': 0xFF2196F3,
                'isSystem': false,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'ghost-tag-uuid',
                'mapName': 'GhostMap',
                'name': '幽灵地图标',
                'dimension': TagDimension.area,
                'colorValue': 0xFF4CAF50,
                'isSystem': false,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'ghost-tag-uuid',
                'mapName': 'GhostMap',
                'layerName': 'Default',
                'name': '幽灵区域',
                'colorValue': 0xFF4CAF50,
                'strokes': '[]',
                'createdAt': tNew.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'local-b-only-uuid',
                'mapName': 'MapB',
                'layerName': 'MissingLayer',
                'name': '缺失楼层区域',
                'colorValue': 0xFF2196F3,
                'strokes': '[]',
                'createdAt': tNew.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'favoriteFolders': [
              {
                'mapName': 'GhostMap',
                'name': '幽灵收藏夹',
                'nameKey': '幽灵收藏夹',
                'sortOrder': 1,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'impactGroups': [
              {
                'mapName': 'GhostMap',
                'layerName': 'Default',
                'type': GrenadeType.smoke,
                'name': '幽灵爆点',
                'impactXRatio': 0.5,
                'impactYRatio': 0.5,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
              {
                'mapName': 'MapB',
                'layerName': 'MissingLayer',
                'type': GrenadeType.flash,
                'name': '缺失楼层爆点',
                'impactXRatio': 0.3,
                'impactYRatio': 0.3,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );
      final uncreatablePreview = await dataService.previewPackage(
        uncreatablePkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(uncreatablePreview, isNotNull);
      expect(uncreatablePreview!.changedTagCount, 0);
      expect(uncreatablePreview.changedAreaCount, 0);
      expect(uncreatablePreview.changedFavoriteFolderCount, 0);
      expect(uncreatablePreview.changedImpactGroupCount, 0);
      expect(uncreatablePreview.changedMapCount, 0);
      expect(uncreatablePreview.metadataChangeCount, 0);

      // 同包携带 maps 自定义地图与楼层定义时，可创建的元数据项恢复正常计数
      final creatablePkgPath = p.join(tempDir.path, 'creatable_meta.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_creatable'),
          zipPath: creatablePkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'maps': [
              {
                'mapName': 'CustomArena',
                'backgroundPath': '',
                'iconPath': '',
                'layers': [
                  {'name': 'Floor2', 'assetPath': '', 'sortOrder': 0},
                ],
              },
            ],
            'tags': [
              {
                'tagUuid': 'custom-arena-area-uuid',
                'mapName': 'CustomArena',
                'name': '自定义区域',
                'dimension': TagDimension.area,
                'colorValue': 0xFF4CAF50,
                'isSystem': false,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'custom-arena-area-uuid',
                'mapName': 'CustomArena',
                'layerName': 'Floor2',
                'name': '自定义区域',
                'colorValue': 0xFF4CAF50,
                'strokes': '[{"points":[{"x":0.1,"y":0.1}]}]',
                'createdAt': tNew.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'favoriteFolders': [
              {
                'mapName': 'CustomArena',
                'name': '自定义收藏夹',
                'nameKey': '自定义收藏夹',
                'sortOrder': 1,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'impactGroups': [
              {
                'mapName': 'CustomArena',
                'layerName': 'Floor2',
                'type': GrenadeType.smoke,
                'name': '自定义爆点',
                'impactXRatio': 0.5,
                'impactYRatio': 0.5,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );
      final creatablePreview = await dataService.previewPackage(
        creatablePkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(creatablePreview, isNotNull);
      expect(creatablePreview!.changedMapCount, 1);
      expect(creatablePreview.changedTagCount, 1);
      expect(creatablePreview.changedAreaCount, 1);
      expect(creatablePreview.changedFavoriteFolderCount, 1);
      expect(creatablePreview.changedImpactGroupCount, 1);
      expect(creatablePreview.metadataChangeCount, 5);
    });

    test('upsertTagsForImport 改写 tagUuid 后清理旧跨图占用使他图沿用旧 UUID，且多条未落库缓存不互相误删',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_upsert_tag_cache_');
      final isar = await _openTestIsar(tempDir, 'upsert_tag_cache');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (mapA, _) = await _createMapWithDefaultLayer(isar, 'MapA');
      final (mapB, _) = await _createMapWithDefaultLayer(isar, 'MapB');
      final t1 = DateTime(2026, 11, 20, 10).millisecondsSinceEpoch;
      final t2 = DateTime(2026, 11, 21, 10).millisecondsSinceEpoch;
      final t3 = DateTime(2026, 11, 22, 10).millisecondsSinceEpoch;

      await isar.writeTxn(() async {
        await isar.tags.put(
          Tag(
            tagUuid: 'legacy-shared-uuid',
            name: '共用语义标',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.custom,
            mapId: mapA.id,
            updated: DateTime.fromMillisecondsSinceEpoch(t1),
          ),
        );
      });

      final upserter = PackageImportEntityUpserter(isar);
      final preview = PackagePreviewResult(
        grenadesByMap: const {},
        filePath: 'dummy.cs2pkg',
        memoryImages: const {},
        schemaVersion: lanSyncSchemaVersion,
        packageType: packageTypeLanSync,
        isTrustedPackage: true,
        isLegacyPackage: false,
        tags: [
          PackageTagData(
            tagUuid: 'renamed-a-uuid',
            mapName: 'MapA',
            name: '共用语义标',
            colorValue: 0xFF4CAF50,
            dimension: TagDimension.custom,
            isSystem: false,
            updatedAt: t2,
          ),
          PackageTagData(
            tagUuid: 'legacy-shared-uuid',
            mapName: 'MapB',
            name: 'B继承旧UUID',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.custom,
            isSystem: false,
            updatedAt: t2,
          ),
          PackageTagData(
            tagUuid: 'pending-u1',
            mapName: 'MapB',
            name: '未落库标签一',
            colorValue: 0xFFFF9800,
            dimension: TagDimension.custom,
            isSystem: false,
            updatedAt: t1,
          ),
          PackageTagData(
            tagUuid: 'pending-u2',
            mapName: 'MapB',
            name: '未落库标签一',
            colorValue: 0xFFFF9800,
            dimension: TagDimension.custom,
            isSystem: false,
            updatedAt: t2,
          ),
          PackageTagData(
            tagUuid: 'pending-u1',
            mapName: 'MapB',
            name: '未落库标签二',
            colorValue: 0xFF9C27B0,
            dimension: TagDimension.custom,
            isSystem: false,
            updatedAt: t2,
          ),
          PackageTagData(
            tagUuid: 'pending-u3',
            mapName: 'MapB',
            name: '未落库标签二',
            colorValue: 0xFF9C27B0,
            dimension: TagDimension.custom,
            isSystem: false,
            updatedAt: t3,
          ),
        ],
      );

      final tagIdByUuid = await upserter.upsertTagsForImport(
        preview,
        const {
          'renamed-a-uuid',
          'legacy-shared-uuid',
          'pending-u1',
          'pending-u2',
          'pending-u3',
        },
        tagResolutions: const {},
      );

      final mapATags = await isar.tags.filter().mapIdEqualTo(mapA.id).findAll();
      expect(mapATags, hasLength(1));
      expect(mapATags.single.tagUuid, 'renamed-a-uuid');

      final mapBTags = await isar.tags.filter().mapIdEqualTo(mapB.id).findAll();
      expect(mapBTags, hasLength(3));
      final inherited = mapBTags.where((t) => t.name == 'B继承旧UUID').single;
      expect(inherited.tagUuid, 'legacy-shared-uuid');

      final pendingOne = mapBTags.where((t) => t.name == '未落库标签一').single;
      final pendingTwo = mapBTags.where((t) => t.name == '未落库标签二').single;
      expect(pendingOne.tagUuid, 'pending-u2');
      expect(pendingTwo.tagUuid, 'pending-u3');
      expect(
          tagIdByUuid[scopedTagUuidKey('MapB', 'pending-u2')], pendingOne.id);
      expect(
          tagIdByUuid[scopedTagUuidKey('MapB', 'pending-u1')], pendingTwo.id);
      expect(
          tagIdByUuid[scopedTagUuidKey('MapB', 'pending-u3')], pendingTwo.id);
    });
  });

  group('第十一轮数据同步、预览与导入隔离回归', () {
    test('区域标签改名改色同步关联 MapArea 时推进 updatedAt 与计数且防旧墓碑误删', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_area_tag_sync_ts_');
      final isar = await _openTestIsar(tempDir, 'area_tag_sync_ts');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (mapA, layerA) = await _createMapWithDefaultLayer(isar, 'MapA');
      final t1 = DateTime(2026, 11, 20, 10);
      final t2 = DateTime(2026, 11, 21, 10);
      final t3 = DateTime(2026, 11, 22, 10);
      final t4 = DateTime(2026, 11, 23, 10);

      late Tag areaTag;
      late MapArea area;
      await isar.writeTxn(() async {
        areaTag = Tag(
          tagUuid: 'area-rename-u1',
          name: '旧区域名',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: mapA.id,
          updated: t1,
        );
        await isar.tags.put(areaTag);
        area = MapArea(
          name: '旧区域名',
          colorValue: 0xFF4CAF50,
          strokes: '[{"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.2}]}]',
          mapId: mapA.id,
          layerId: layerA.id,
          tagId: areaTag.id,
          createdAt: t1,
          updated: t1,
        );
        await isar.mapAreas.put(area);
      });

      final dataService = DataService(isar);
      final tagOnlyPkgPath = p.join(tempDir.path, 'tag_only_sync.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_tag_only'),
          zipPath: tagOnlyPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'area-rename-u1',
                'mapName': 'MapA',
                'name': '新区域名',
                'dimension': TagDimension.area,
                'colorValue': 0xFFE91E63,
                'isSystem': false,
                'updatedAt': t3.millisecondsSinceEpoch,
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final tagOnlyPreview = await dataService.previewPackage(
        tagOnlyPkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(tagOnlyPreview, isNotNull);
      final tagOnlyResult = await dataService.importFromPreview(
        tagOnlyPreview!,
        const {},
        mode: ImportPackageMode.lanSync,
      );
      expect(tagOnlyResult, contains('区域同步 1 条'));
      final syncedArea1 = await isar.mapAreas.get(area.id);
      expect(syncedArea1, isNotNull);
      expect(syncedArea1!.name, '新区域名');
      expect(syncedArea1.colorValue, 0xFFE91E63);
      expect(syncedArea1.updatedAt, t3);

      // 早于新更新时间 t3 的旧区域墓碑 t2 必须被跳过，不能误删本地已同步区域
      final staleTombPkgPath = p.join(tempDir.path, 'stale_area_tomb.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_stale_tomb'),
          zipPath: staleTombPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.area,
                'entityKey': buildAreaTombstoneKey(
                  tagUuid: 'area-rename-u1',
                  layerName: 'Default',
                ),
                'mapName': 'MapA',
                'deletedAt': t2.millisecondsSinceEpoch,
                'payload': {
                  'tagUuid': 'area-rename-u1',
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
      final staleTombPreview = await dataService.previewPackage(
        staleTombPkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(staleTombPreview, isNotNull);
      final staleTombResult = await dataService.importFromPreview(
        staleTombPreview!,
        const {},
        mode: ImportPackageMode.lanSync,
      );
      expect(staleTombResult, contains('忽略 1 条较新的区域删除'));
      expect(await isar.mapAreas.get(area.id), isNotNull);

      // 标签二次改名且携带内容等效但时间戳更新至 t4 的 area 载荷时，去重仅计 1 条区域同步
      final bothPkgPath = p.join(tempDir.path, 'both_tag_and_area.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_both_tag_area'),
          zipPath: bothPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'area-rename-u1',
                'mapName': 'MapA',
                'name': '再改区域名',
                'dimension': TagDimension.area,
                'colorValue': 0xFF009688,
                'isSystem': false,
                'updatedAt': t4.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'area-rename-u1',
                'mapName': 'MapA',
                'layerName': 'Default',
                'name': '再改区域名',
                'colorValue': 0xFF009688,
                'strokes': '[{"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.2}]}]',
                'createdAt': t1.millisecondsSinceEpoch,
                'updatedAt': t4.millisecondsSinceEpoch,
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );
      final bothPreview = await dataService.previewPackage(
        bothPkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(bothPreview, isNotNull);
      final bothResult = await dataService.importFromPreview(
        bothPreview!,
        const {},
        mode: ImportPackageMode.lanSync,
      );
      expect(bothResult, contains('区域同步 1 条'));
      final syncedArea2 = await isar.mapAreas.get(area.id);
      expect(syncedArea2?.updatedAt, t4);
      expect(syncedArea2?.name, '再改区域名');
    });

    test('区域标签降级为自定义维度时清理本地关联 MapArea 并记防复活键且不导出孤儿区域', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_area_demote_clean_');
      final isar = await _openTestIsar(tempDir, 'area_demote_clean');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (mapA, layerA) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 24, 10);

      late Tag sysAreaTag;
      late MapArea linkedArea;
      late Tag orphanCustomTag;
      late Grenade dummyGrenade;
      await isar.writeTxn(() async {
        sysAreaTag = Tag(
          tagUuid: 'sys-area-demote-u1',
          name: '内置A区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: mapA.id,
          updated: tOld,
        );
        orphanCustomTag = Tag(
          tagUuid: 'orphan-custom-u2',
          name: '普通自定义标',
          colorValue: 0xFF607D8B,
          dimension: TagDimension.custom,
          isSystem: false,
          mapId: mapA.id,
          updated: tOld,
        );
        await isar.tags.putAll([sysAreaTag, orphanCustomTag]);
        linkedArea = MapArea(
          name: '内置A区',
          colorValue: 0xFF4CAF50,
          strokes: '[{"points":[{"x":0.2,"y":0.2}]}]',
          mapId: mapA.id,
          layerId: layerA.id,
          tagId: sysAreaTag.id,
          createdAt: tOld,
          updated: tOld,
        );
        final orphanArea = MapArea(
          name: '残留非区域孤儿',
          colorValue: 0xFF607D8B,
          strokes: '[{"points":[{"x":0.5,"y":0.5}]}]',
          mapId: mapA.id,
          layerId: layerA.id,
          tagId: orphanCustomTag.id,
          createdAt: tOld,
          updated: tOld,
        );
        await isar.mapAreas.putAll([linkedArea, orphanArea]);
        dummyGrenade = Grenade(
          uniqueId: 'demote-check-g1',
          title: '导出校验道具',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.3,
          yRatio: 0.3,
          created: tNew,
          updated: tNew,
        );
        await isar.grenades.put(dummyGrenade);
        dummyGrenade.layer.value = layerA;
        await dummyGrenade.layer.save();
        await isar.grenadeTags.put(
          GrenadeTag(grenadeId: dummyGrenade.id, tagId: orphanCustomTag.id),
        );
      });

      final dataService = DataService(isar);
      final pkgPath = p.join(tempDir.path, 'demote_area_tag.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_demote_area'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'sys-area-demote-u1',
                'mapName': 'Mirage',
                'name': '降级改名自定义',
                'dimension': TagDimension.custom,
                'colorValue': 0xFFFF9800,
                'isSystem': false,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'sys-area-demote-u1',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '幽灵重建区',
                'colorValue': 0xFFFF9800,
                'strokes': '[{"points":[{"x":0.3,"y":0.3}]}]',
                'createdAt': tNew.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'grenades': const [],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final preview = await dataService.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(preview, isNotNull);
      await dataService.importFromPreview(
        preview!,
        const {},
        mode: ImportPackageMode.lanSync,
      );

      final updatedTag = await isar.tags.get(sysAreaTag.id);
      expect(updatedTag?.dimension, TagDimension.custom);
      expect(updatedTag?.name, '降级改名自定义');
      expect(
        await isar.mapAreas.filter().tagIdEqualTo(sysAreaTag.id).findAll(),
        isEmpty,
      );

      final deletedAreaKeys =
          await SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(mapA.id);
      expect(
        deletedAreaKeys,
        contains(
          SystemTagEnsurer.buildDeletedBuiltinAreaKey(
            'sys-area-demote-u1',
            'Default',
          ),
        ),
      );
      await SystemTagEnsurer(isar)
          .ensureForMap(mapA, mapNameFallback: 'Mirage');
      expect(
        await isar.mapAreas.filter().tagIdEqualTo(sysAreaTag.id).findAll(),
        isEmpty,
      );

      final exportBundle = await PackageExportEngine(isar).buildExportBundle([
        dummyGrenade,
      ]);
      expect(exportBundle.areas, isEmpty);
      final manifest = await dataService.buildLanSyncManifest(
        mapKeys: {normalizeMapNameKey('Mirage')},
      );
      expect(manifest.areas, isEmpty);
    });

    test('ImportPackageMode.lanSync 全部跳过较旧版本道具时返回成功提示文案', () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_lan_skip_msg_');
      final isar = await _openTestIsar(tempDir, 'lan_skip_msg');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (_, layerA) = await _createMapWithDefaultLayer(isar, 'MapA');
      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 24, 10);

      await isar.writeTxn(() async {
        final localGrenade = Grenade(
          uniqueId: 'g-skip-older-1',
          title: '本地较新烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.5,
          yRatio: 0.5,
          created: tOld,
          updated: tNew,
        );
        await isar.grenades.put(localGrenade);
        localGrenade.layer.value = layerA;
        await localGrenade.layer.save();
      });

      final pkgPath = p.join(tempDir.path, 'older_grenade.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_older_g'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'grenades': [
              {
                'uniqueId': 'g-skip-older-1',
                'title': '旧版本烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'MapA',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'createdAt': tOld.millisecondsSinceEpoch,
                'updatedAt': tOld.millisecondsSinceEpoch,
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
      );
      expect(preview, isNotNull);
      expect(preview!.grenadesByMap['MapA']!.single.status, ImportStatus.skip);

      final lanMsg = await dataService.importFromPreview(
        preview,
        const {'g-skip-older-1'},
        mode: ImportPackageMode.lanSync,
      );
      expect(lanMsg, contains('成功'));
      expect(lanMsg, '同步成功：跳过 1 个较旧版本');

      final normalMsg = await dataService.importFromPreview(
        preview,
        const {'g-skip-older-1'},
        mode: ImportPackageMode.normal,
      );
      expect(normalMsg, '未导入：跳过 1 个较旧版本');
    });

    test('PackagePreviewParser 对齐 schema<3、无楼层/孤儿地图跳过、拒更标签区域与缺媒体计数口径',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_preview_counts_v2_');
      final isar = await _openTestIsar(tempDir, 'preview_counts_v2');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 24, 10);
      final localBgFile = File(p.join(tempDir.path, 'local_bg.png'));
      final localLayerFile = File(p.join(tempDir.path, 'local_layer.png'));
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
      );
      await localBgFile.writeAsBytes(pngBytes);
      await localLayerFile.writeAsBytes(pngBytes);

      late GameMap customPicMap;
      await isar.writeTxn(() async {
        final emptyLayerMap = GameMap(name: 'NoLayerMap', backgroundPath: '');
        await isar.gameMaps.put(emptyLayerMap);

        customPicMap = GameMap(
          name: 'CustomPicMap',
          backgroundPath: localBgFile.path,
        );
        final picLayer = MapLayer(
          name: 'Default',
          assetPath: localLayerFile.path,
          sortOrder: 0,
        );
        await isar.gameMaps.put(customPicMap);
        await isar.mapLayers.put(picLayer);
        picLayer.map.value = customPicMap;
        await picLayer.map.save();
        customPicMap.layers.add(picLayer);
        await customPicMap.layers.save();

        await isar.tags.put(
          Tag(
            tagUuid: 'newer-local-custom-u1',
            name: '本地较新非区域',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.custom,
            mapId: customPicMap.id,
            updated: tNew,
          ),
        );
      });

      final dataService = DataService(isar);

      // 1) schemaVersion == 2 时收藏夹与爆点分组变化计数必须为 0
      final schema2PkgPath = p.join(tempDir.path, 'schema2_meta.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_schema2'),
          zipPath: schema2PkgPath,
          jsonData: jsonEncode({
            'schemaVersion': 2,
            'packageType': packageTypeExport,
            'favoriteFolders': [
              {
                'mapName': 'CustomPicMap',
                'name': '旧版忽略夹',
                'nameKey': '旧版忽略夹',
                'sortOrder': 1,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'impactGroups': [
              {
                'mapName': 'CustomPicMap',
                'layerName': 'Default',
                'type': GrenadeType.smoke,
                'name': '旧版忽略分组',
                'impactXRatio': 0.5,
                'impactYRatio': 0.5,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'schema2-g1',
                'title': '旧包道具',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'CustomPicMap',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'createdAt': tNew.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: 2,
          packageType: packageTypeExport,
        ),
      );
      final schema2Preview = await dataService.previewPackage(schema2PkgPath);
      expect(schema2Preview, isNotNull);
      expect(schema2Preview!.changedFavoriteFolderCount, 0);
      expect(schema2Preview.changedImpactGroupCount, 0);

      // 2) 无楼层/孤儿地图且不可建时标为 skip，拒更非区域标签不计入孤儿区域，缺媒体地图不计入 changedMapCount
      final alignedPkgPath = p.join(tempDir.path, 'aligned_preview.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_aligned'),
          zipPath: alignedPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'maps': [
              {
                'mapName': 'CustomPicMap',
                'backgroundPath': 'missing_pkg_bg.png',
                'iconPath': '',
                'layers': [
                  {
                    'name': 'Default',
                    'assetPath': 'missing_pkg_layer.png',
                    'sortOrder': 0,
                  },
                ],
              },
            ],
            'tags': [
              {
                'tagUuid': 'newer-local-custom-u1',
                'mapName': 'CustomPicMap',
                'name': '旧包强转区域',
                'dimension': TagDimension.area,
                'colorValue': 0xFF4CAF50,
                'isSystem': false,
                'updatedAt': tOld.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'newer-local-custom-u1',
                'mapName': 'CustomPicMap',
                'layerName': 'Default',
                'name': '不应计数的孤儿区',
                'colorValue': 0xFF4CAF50,
                'strokes': '[{"points":[{"x":0.1,"y":0.1}]}]',
                'createdAt': tOld.millisecondsSinceEpoch,
                'updatedAt': tOld.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'no-layer-g1',
                'title': '无楼层地图道具',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'NoLayerMap',
                'layerName': 'Default',
                'x': 0.2,
                'y': 0.2,
                'createdAt': tNew.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
                'steps': const [],
              },
              {
                'uniqueId': 'orphan-map-g1',
                'title': '孤儿地图道具',
                'type': GrenadeType.flash,
                'team': TeamType.ct,
                'mapName': 'OrphanMap',
                'layerName': 'Default',
                'x': 0.3,
                'y': 0.3,
                'createdAt': tNew.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );
      final alignedPreview = await dataService.previewPackage(
        alignedPkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(alignedPreview, isNotNull);
      expect(
        alignedPreview!.grenadesByMap['NoLayerMap']!.single.status,
        ImportStatus.skip,
      );
      expect(
        alignedPreview.grenadesByMap['OrphanMap']!.single.status,
        ImportStatus.skip,
      );
      expect(alignedPreview.changedTagCount, 0);
      expect(alignedPreview.changedAreaCount, 0);
      expect(alignedPreview.changedMapCount, 0);
    });

    testWidgets('GrenadePreviewScreen 外部包隔离宿主机路径并安全容错非预期脏 JSON 类型',
        (tester) async {
      tester.view.physicalSize = const Size(1000, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late File hostSecretImg;
      late File hostSecretVideo;
      late List<int> pngBytes;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_preview_dirty_');
        pngBytes = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
        );
        hostSecretImg = File(p.join(tempDir.path, 'host_secret.png'));
        hostSecretVideo = File(p.join(tempDir.path, 'host_secret.mp4'));
        await hostSecretImg.writeAsBytes(pngBytes);
        await hostSecretVideo.writeAsBytes(const [0, 1, 2, 3]);
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final externalHostPathItem = GrenadePreviewItem(
        uniqueId: 'ext-isolate-1',
        title: '外部包隔离校验',
        type: GrenadeType.smoke,
        mapName: 'Mirage',
        layerName: 'Default',
        status: ImportStatus.newItem,
        updatedAt: DateTime(2026, 11, 24),
        rawData: {
          'steps': [
            {
              'index': '2',
              'title': 12345,
              'description': {'nested': true},
              'medias': [
                {'sortOrder': '1', 'path': hostSecretImg.path, 'type': '0'},
                {'sortOrder': '2', 'path': hostSecretVideo.path, 'type': '1'},
                {'sortOrder': '0', 'path': 999, 'type': 'bad'},
              ],
            },
            {
              'index': '1',
              'title': '首步文本',
              'description': '正常描述',
              'medias': [
                {'sortOrder': '0', 'path': 'mem_ok.png', 'type': '0'},
              ],
            },
          ],
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          home: GrenadePreviewScreen(
            grenade: externalHostPathItem,
            memoryImages: {'mem_ok.png': pngBytes},
            packageFilePath: p.join(tempDir.path, 'missing_pkg.cs2pkg'),
            packageFileHashes: const {},
            packageFileSizes: const {},
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('首步文本'), findsOneWidget);
      expect(find.text('步骤 2'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('首步文本')).dy,
        lessThan(tester.getTopLeft(find.text('步骤 2')).dy),
      );
      expect(find.text('视频预览（导入后可播放）'), findsNothing);
      expect(find.text('无法加载媒体'), findsWidgets);
      final images = tester.widgetList<Image>(find.byType(Image)).toList();
      expect(images, hasLength(1));
      expect(images.single.image, isA<MemoryImage>());
    });

    test('同包内 sharedTag 更新且改名时不污染待判定区域时间戳，且 overwriteShared 生效', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_area_two_phase_');
      final isar = await _openTestIsar(tempDir, 'area_two_phase');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final t100 = DateTime.fromMillisecondsSinceEpoch(1700000000100);
      final t200 = DateTime.fromMillisecondsSinceEpoch(1700000000200);
      final t300 = DateTime.fromMillisecondsSinceEpoch(1700000000300);

      const localStrokesA =
          '[{"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.2}]}]';
      const sharedStrokesA =
          '[{"points":[{"x":0.3,"y":0.3},{"x":0.4,"y":0.4}]}]';
      const localStrokesB =
          '[{"points":[{"x":0.5,"y":0.5},{"x":0.6,"y":0.6}]}]';
      const sharedStrokesB =
          '[{"points":[{"x":0.7,"y":0.7},{"x":0.8,"y":0.8}]}]';

      late MapArea localAreaA;
      late MapArea localAreaB;
      await isar.writeTxn(() async {
        final tagA = Tag(
          tagUuid: 'two-phase-area-a',
          name: '旧区A',
          colorValue: 0xFF607D8B,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: t100,
        );
        final tagB = Tag(
          tagUuid: 'two-phase-area-b',
          name: '旧区B',
          colorValue: 0xFF795548,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: t200,
        );
        await isar.tags.putAll([tagA, tagB]);

        localAreaA = MapArea(
          name: '旧区A',
          colorValue: 0xFF607D8B,
          strokes: localStrokesA,
          mapId: map.id,
          layerId: layer.id,
          tagId: tagA.id,
          createdAt: t100,
          updated: t100,
        );
        localAreaB = MapArea(
          name: '旧区B',
          colorValue: 0xFF795548,
          strokes: localStrokesB,
          mapId: map.id,
          layerId: layer.id,
          tagId: tagB.id,
          createdAt: t100,
          updated: t200,
        );
        await isar.mapAreas.putAll([localAreaA, localAreaB]);
      });

      final pkgPath = p.join(tempDir.path, 'area_two_phase.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_two_phase'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'two-phase-area-a',
                'mapName': 'Mirage',
                'name': '新区A',
                'dimension': TagDimension.area,
                'colorValue': 0xFF4CAF50,
                'isSystem': false,
                'updatedAt': t300.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'two-phase-area-b',
                'mapName': 'Mirage',
                'name': '改名新区B',
                'dimension': TagDimension.area,
                'colorValue': 0xFFFF9800,
                'isSystem': false,
                'updatedAt': t300.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'two-phase-area-a',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '新区A',
                'colorValue': 0xFF4CAF50,
                'strokes': sharedStrokesA,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'two-phase-area-b',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '改名新区B',
                'colorValue': 0xFFFF9800,
                'strokes': sharedStrokesB,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'two-phase-g1',
                'title': '两阶段区域验证烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.35,
                'y': 0.35,
                'tagUuids': ['two-phase-area-a', 'two-phase-area-b'],
                'createdAt': t300.millisecondsSinceEpoch,
                'updatedAt': t300.millisecondsSinceEpoch,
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
      );
      expect(preview, isNotNull);

      final conflicts = await dataService.collectAreaConflicts(
        preview!,
        const {'two-phase-g1'},
        tagResolutions: const {},
        mode: ImportPackageMode.lanSync,
      );
      expect(
        conflicts.map((e) => e.tagUuid).toSet(),
        equals({'two-phase-area-b'}),
      );

      await dataService.importFromPreview(
        preview,
        const {'two-phase-g1'},
        areaResolutions: {
          scopedTagUuidKey('Mirage', 'two-phase-area-b'):
              ImportAreaConflictResolution.overwriteShared,
        },
        mode: ImportPackageMode.lanSync,
      );

      final savedA = await isar.mapAreas.get(localAreaA.id);
      expect(savedA, isNotNull);
      expect(savedA!.strokes, sharedStrokesA);
      expect(savedA.name, '新区A');
      expect(savedA.colorValue, 0xFF4CAF50);
      expect(
        savedA.updatedAt.millisecondsSinceEpoch,
        t300.millisecondsSinceEpoch,
      );

      final savedB = await isar.mapAreas.get(localAreaB.id);
      expect(savedB, isNotNull);
      expect(savedB!.strokes, sharedStrokesB);
      expect(savedB.name, '改名新区B');
      expect(savedB.colorValue, 0xFFFF9800);
      expect(
        savedB.updatedAt.millisecondsSinceEpoch,
        t300.millisecondsSinceEpoch,
      );
    });

    testWidgets('GrenadePreviewScreen 复用包内图片 Future，重建与滚出再滚回均不重读包文件或闪回加载',
        (tester) async {
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late File pkgFile;
      late List<int> pngBytes;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_preview_cache_');
        pngBytes = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
        );
        final imgFile = File(p.join(tempDir.path, 'cached_step_1.png'));
        await imgFile.writeAsBytes(pngBytes);
        pkgFile = File(p.join(tempDir.path, 'preview_cache.cs2pkg'));
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tempDir.path, 'stage_cache'),
            zipPath: pkgFile.path,
            jsonData: jsonEncode({'schemaVersion': 3}),
            filesToCopy: [imgFile.path],
            schemaVersion: exportSchemaVersion,
            packageType: packageTypeExport,
          ),
        );
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final fillerDesc = List.filled(18, '填充描述行，用于拉高步骤卡片以便滚出视口').join('\n');
      final item = GrenadePreviewItem(
        uniqueId: 'pkg-cache-1',
        title: '包内图片缓存复用验证',
        type: GrenadeType.smoke,
        mapName: 'Mirage',
        layerName: 'Default',
        status: ImportStatus.newItem,
        updatedAt: DateTime(2026, 11, 26),
        rawData: {
          'steps': [
            {
              'index': 0,
              'title': '首步含图',
              'description': '包内图片步骤',
              'medias': [
                {'sortOrder': 0, 'path': 'media/cached_step_1.png', 'type': 0},
              ],
            },
            for (var i = 1; i <= 10; i++)
              {
                'index': i,
                'title': '占位步骤 $i',
                'description': fillerDesc,
                'medias': const [],
              },
          ],
        },
      );

      final rebuildTick = ValueNotifier<int>(0);
      addTearDown(rebuildTick.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: ValueListenableBuilder<int>(
            valueListenable: rebuildTick,
            builder: (context, tick, _) => GrenadePreviewScreen(
              grenade: item,
              memoryImages: const {},
              packageFilePath: pkgFile.path,
            ),
          ),
        ),
      );

      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.byType(Image).evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty) {
          break;
        }
      }

      expect(find.byType(Image), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      final initialImg = tester.widget<Image>(find.byType(Image)).image;
      expect(initialImg, isA<MemoryImage>());
      expect((initialImg as MemoryImage).bytes, equals(pngBytes));

      // 删除磁盘包文件后验证重建与滚出再滚回仍完全依赖缓存 Future
      await tester.runAsync(() => pkgFile.delete());
      expect(pkgFile.existsSync(), isFalse);

      for (var round = 1; round <= 3; round++) {
        rebuildTick.value = round;
        await tester.pump();
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('无法加载媒体'), findsNothing);
        expect(find.byType(Image), findsOneWidget);
      }

      final scrollable = find.byType(Scrollable);
      await tester.drag(scrollable, const Offset(0, -3500));
      await tester.pump();
      await tester.drag(scrollable, const Offset(0, -3500));
      await tester.pump();
      expect(find.byType(Image), findsNothing);

      await tester.drag(scrollable, const Offset(0, 3500));
      await tester.pump();
      await tester.drag(scrollable, const Offset(0, 3500));
      await tester.pump();
      await tester.pump();

      expect(find.text('无法加载媒体'), findsNothing);
      expect(find.byType(Image), findsOneWidget);
      final restoredImg = tester.widget<Image>(find.byType(Image)).image;
      expect(restoredImg, isA<MemoryImage>());
      expect((restoredImg as MemoryImage).bytes, equals(pngBytes));
      expect(tester.takeException(), isNull);
    });

    test('同包先排异 UUID 标签复用待改名旧标签名称时两阶段匹配防夺舍，保留未变更本地道具原标签绑定', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_tag_two_phase_hijack_');
      final isar = await _openTestIsar(
        tempDir,
        'tag_two_phase_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final t100 = DateTime.fromMillisecondsSinceEpoch(1700000000100);
      final t200 = DateTime.fromMillisecondsSinceEpoch(1700000000200);
      const oldAreaStrokes =
          '[{"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.2}]}]';
      const newAreaStrokes =
          '[{"points":[{"x":0.6,"y":0.6},{"x":0.7,"y":0.7}]}]';

      late Tag oldCustomTag;
      late Tag oldAreaTag;
      late MapArea oldArea;
      late Grenade localGrenade;
      await isar.writeTxn(() async {
        oldCustomTag = Tag(
          tagUuid: 'uuid-custom-old',
          name: '原自定义标签',
          colorValue: 0xFF111111,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: t100,
        );
        oldAreaTag = Tag(
          tagUuid: 'uuid-area-old',
          name: '原区域名称',
          colorValue: 0xFF222222,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: t100,
        );
        await isar.tags.putAll([oldCustomTag, oldAreaTag]);

        oldArea = MapArea(
          name: '原区域名称',
          colorValue: 0xFF222222,
          strokes: oldAreaStrokes,
          mapId: map.id,
          layerId: layer.id,
          tagId: oldAreaTag.id,
          createdAt: t100,
          updated: t100,
        );
        await isar.mapAreas.put(oldArea);

        localGrenade = Grenade(
          title: '本地未变更绑定道具',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
          uniqueId: 'g-local-unchanged',
          created: t100,
          updated: t100,
        );
        await isar.grenades.put(localGrenade);
        localGrenade.layer.value = layer;
        await localGrenade.layer.save();
        await isar.grenadeTags.putAll([
          GrenadeTag(grenadeId: localGrenade.id, tagId: oldCustomTag.id),
          GrenadeTag(grenadeId: localGrenade.id, tagId: oldAreaTag.id),
        ]);
      });

      final pkgPath = p.join(tempDir.path, 'tag_two_phase_hijack.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_hijack'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            // 刻意把复用旧名的异 UUID 标签排在同 UUID 改名标签之前
            'tags': [
              {
                'tagUuid': 'uuid-custom-new',
                'mapName': 'Mirage',
                'name': '原自定义标签',
                'dimension': TagDimension.custom,
                'colorValue': 0xFF333333,
                'isSystem': false,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'uuid-custom-old',
                'mapName': 'Mirage',
                'name': '新自定义标签',
                'dimension': TagDimension.custom,
                'colorValue': 0xFF111111,
                'isSystem': false,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'uuid-area-new',
                'mapName': 'Mirage',
                'name': '原区域名称',
                'dimension': TagDimension.area,
                'colorValue': 0xFF444444,
                'isSystem': false,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'uuid-area-old',
                'mapName': 'Mirage',
                'name': '新区域名称',
                'dimension': TagDimension.area,
                'colorValue': 0xFF222222,
                'isSystem': false,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'uuid-area-new',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '原区域名称',
                'colorValue': 0xFF444444,
                'strokes': newAreaStrokes,
                'createdAt': t200.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'uuid-area-old',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '新区域名称',
                'colorValue': 0xFF222222,
                'strokes': oldAreaStrokes,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'g-shared-new',
                'title': '远端复用旧名道具',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.7,
                'y': 0.7,
                'tagUuids': ['uuid-custom-new', 'uuid-area-new'],
                'createdAt': t200.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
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
      );
      expect(preview, isNotNull);
      expect(preview!.changedTagCount, 4);
      expect(preview.changedAreaCount, 1);
      expect(preview.metadataChangeCount, 5);

      final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
      final collector = PackageConflictCollector(isar, builder);
      final tagConflictBundle = await collector.collectTagConflicts(
        preview,
        const {'g-shared-new'},
      );
      expect(tagConflictBundle.tagConflicts, isEmpty);
      final areaConflicts = await collector.collectAreaConflicts(
        preview,
        const {'g-shared-new'},
        tagResolutions: const {},
      );
      expect(areaConflicts, isEmpty);

      await dataService.importFromPreview(
        preview,
        const {'g-shared-new'},
        mode: ImportPackageMode.lanSync,
      );

      final updatedOldCustom = await isar.tags.get(oldCustomTag.id);
      final updatedOldAreaTag = await isar.tags.get(oldAreaTag.id);
      expect(updatedOldCustom, isNotNull);
      expect(updatedOldCustom!.tagUuid, 'uuid-custom-old');
      expect(updatedOldCustom.name, '新自定义标签');
      expect(updatedOldAreaTag, isNotNull);
      expect(updatedOldAreaTag!.tagUuid, 'uuid-area-old');
      expect(updatedOldAreaTag.name, '新区域名称');

      final newCustomTag = await isar.tags
          .filter()
          .mapIdEqualTo(map.id)
          .and()
          .tagUuidEqualTo('uuid-custom-new')
          .findFirst();
      final newAreaTag = await isar.tags
          .filter()
          .mapIdEqualTo(map.id)
          .and()
          .tagUuidEqualTo('uuid-area-new')
          .findFirst();
      expect(newCustomTag, isNotNull);
      expect(newCustomTag!.id, isNot(oldCustomTag.id));
      expect(newCustomTag.name, '原自定义标签');
      expect(newAreaTag, isNotNull);
      expect(newAreaTag!.id, isNot(oldAreaTag.id));
      expect(newAreaTag.name, '原区域名称');

      final updatedOldArea = await isar.mapAreas.get(oldArea.id);
      expect(updatedOldArea!.name, '新区域名称');
      expect(updatedOldArea.tagId, oldAreaTag.id);
      final createdNewArea = await isar.mapAreas
          .filter()
          .mapIdEqualTo(map.id)
          .and()
          .tagIdEqualTo(newAreaTag.id)
          .findFirst();
      expect(createdNewArea, isNotNull);
      expect(createdNewArea!.strokes, newAreaStrokes);

      final localLinks = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(localGrenade.id)
          .findAll();
      expect(
        localLinks.map((e) => e.tagId).toSet(),
        equals({oldCustomTag.id, oldAreaTag.id}),
      );

      final sharedGrenade = await isar.grenades
          .filter()
          .uniqueIdEqualTo('g-shared-new')
          .findFirst();
      final sharedLinks = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(sharedGrenade!.id)
          .findAll();
      expect(
        sharedLinks.map((e) => e.tagId).toSet(),
        equals({newCustomTag.id, newAreaTag.id}),
      );
    });

    test('upsertTagsForImport 先排异 UUID 复用旧名后排同 UUID 改名时返回独立 tagId 映射不夺舍',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_upsert_tag_two_phase_');
      final isar = await _openTestIsar(
        tempDir,
        'upsert_tag_two_phase_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, _) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final t100 = DateTime.fromMillisecondsSinceEpoch(1700000000100);
      final t200 = DateTime.fromMillisecondsSinceEpoch(1700000000200);
      late Tag localOldTag;
      await isar.writeTxn(() async {
        localOldTag = Tag(
          tagUuid: 'upsert-old-uuid',
          name: '中路控制',
          colorValue: 0xFF607D8B,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: t100,
        );
        await isar.tags.put(localOldTag);
      });

      final preview = PackagePreviewResult(
        filePath: 'dummy.cs2pkg',
        memoryImages: const {},
        schemaVersion: lanSyncSchemaVersion,
        tags: [
          PackageTagData(
            tagUuid: 'upsert-new-uuid',
            mapName: 'Mirage',
            name: '中路控制',
            dimension: TagDimension.custom,
            colorValue: 0xFF4CAF50,
            isSystem: false,
            updatedAt: t200.millisecondsSinceEpoch,
          ),
          PackageTagData(
            tagUuid: 'upsert-old-uuid',
            mapName: 'Mirage',
            name: '中路抢点',
            dimension: TagDimension.custom,
            colorValue: 0xFF607D8B,
            isSystem: false,
            updatedAt: t200.millisecondsSinceEpoch,
          ),
        ],
        grenadesByMap: {
          'Mirage': [
            GrenadePreviewItem(
              rawData: const {
                'uniqueId': 'g-upsert-ref',
                'mapName': 'Mirage',
                'tagUuids': ['upsert-new-uuid', 'upsert-old-uuid'],
              },
              uniqueId: 'g-upsert-ref',
              title: '两阶段验证',
              type: GrenadeType.smoke,
              mapName: 'Mirage',
              layerName: 'Default',
              status: ImportStatus.newItem,
              updatedAt: t200,
            ),
          ],
        },
      );

      final mapped =
          await PackageImportEntityUpserter(isar).upsertTagsForImport(
        preview,
        const {'upsert-new-uuid', 'upsert-old-uuid'},
        tagResolutions: const {},
      );
      final oldMappedId = mapped[scopedTagUuidKey('Mirage', 'upsert-old-uuid')];
      final newMappedId = mapped[scopedTagUuidKey('Mirage', 'upsert-new-uuid')];
      expect(oldMappedId, localOldTag.id);
      expect(newMappedId, isNotNull);
      expect(newMappedId, isNot(localOldTag.id));
      expect((await isar.tags.get(oldMappedId!))!.name, '中路抢点');
      expect((await isar.tags.get(newMappedId!))!.name, '中路控制');
    });
  });

  group('第十四轮标签改名合并、区域去重、混合大小写与同毫秒爆点分组回归', () {
    test('同 UUID 标签改名撞同图异 UUID 系统标签时完整合并关联并清理黑名单，且预览与导入一致', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_tag_rename_merge_');
      final isar = await _openTestIsar(
        tempDir,
        'tag_rename_merge_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      SharedPreferences.setMockInitialValues({});
      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final t100 = DateTime.fromMillisecondsSinceEpoch(1700000000100);
      final t150 = DateTime.fromMillisecondsSinceEpoch(1700000000150);
      final t200 = DateTime.fromMillisecondsSinceEpoch(1700000000200);
      const winnerStrokes =
          '[{"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.2}]}]';
      const occupantStrokes =
          '[{"points":[{"x":0.7,"y":0.7},{"x":0.8,"y":0.8}]}]';

      late Tag winner;
      late Tag occupant;
      late Grenade gBoth;
      late Grenade gOccOnly;
      await isar.writeTxn(() async {
        winner = Tag(
          tagUuid: 'uuid-winner',
          name: '旧区域A',
          colorValue: 0xFF111111,
          dimension: TagDimension.area,
          mapId: map.id,
          isSystem: false,
          updated: t100,
        );
        occupant = Tag(
          tagUuid: 'uuid-occ',
          name: '目标区域B',
          colorValue: 0xFF222222,
          dimension: TagDimension.area,
          mapId: map.id,
          isSystem: true,
          updated: t100,
        );
        await isar.tags.putAll([winner, occupant]);
        await isar.mapAreas.putAll([
          MapArea(
            name: '旧区域A',
            colorValue: 0xFF111111,
            strokes: winnerStrokes,
            mapId: map.id,
            layerId: layer.id,
            tagId: winner.id,
            createdAt: t100,
            updated: t100,
          ),
          MapArea(
            name: '目标区域B',
            colorValue: 0xFF222222,
            strokes: occupantStrokes,
            mapId: map.id,
            layerId: layer.id,
            tagId: occupant.id,
            createdAt: t100,
            updated: t150,
          ),
        ]);

        gBoth = Grenade(
          title: '双绑道具',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
          uniqueId: 'merge-g-both',
          created: t100,
          updated: t100,
        );
        gOccOnly = Grenade(
          title: '仅占坑道具',
          type: GrenadeType.flash,
          xRatio: 0.4,
          yRatio: 0.4,
          uniqueId: 'merge-g-occ',
          created: t100,
          updated: t100,
        );
        await isar.grenades.putAll([gBoth, gOccOnly]);
        gBoth.layer.value = layer;
        gOccOnly.layer.value = layer;
        await gBoth.layer.save();
        await gOccOnly.layer.save();
        await isar.grenadeTags.putAll([
          GrenadeTag(grenadeId: gBoth.id, tagId: winner.id),
          GrenadeTag(grenadeId: gBoth.id, tagId: occupant.id),
          GrenadeTag(grenadeId: gOccOnly.id, tagId: occupant.id),
        ]);
      });

      final pkgPath = p.join(tempDir.path, 'tag_rename_merge.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_merge'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'uuid-winner',
                'mapName': 'Mirage',
                'name': '目标区域B',
                'dimension': TagDimension.area,
                'colorValue': 0xFF333333,
                'isSystem': false,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'merge-g-new',
                'title': '同包引用合并双方道具',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'tagUuids': ['uuid-occ', 'uuid-winner'],
                'createdAt': t200.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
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
      );
      expect(preview, isNotNull);
      expect(preview!.changedTagCount, 1);

      final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
      final collector = PackageConflictCollector(isar, builder);
      final conflictBundle = await collector.collectTagConflicts(
        preview,
        const {'merge-g-new'},
      );
      expect(conflictBundle.tagConflicts, isEmpty);

      await dataService.importFromPreview(
        preview,
        const {'merge-g-new'},
        mode: ImportPackageMode.lanSync,
      );

      expect(await isar.tags.get(occupant.id), isNull);
      final savedWinner = await isar.tags.get(winner.id);
      expect(savedWinner, isNotNull);
      expect(savedWinner!.name, '目标区域B');

      final allAreas =
          await isar.mapAreas.filter().mapIdEqualTo(map.id).findAll();
      expect(allAreas.length, 1);
      expect(allAreas.single.tagId, winner.id);
      expect(allAreas.single.strokes, occupantStrokes);
      expect(allAreas.single.name, '目标区域B');

      final gNew = await isar.grenades
          .filter()
          .uniqueIdEqualTo('merge-g-new')
          .findFirst();
      for (final gId in [gBoth.id, gOccOnly.id, gNew!.id]) {
        final links =
            await isar.grenadeTags.filter().grenadeIdEqualTo(gId).findAll();
        expect(links.map((e) => e.tagId).toList(), [winner.id]);
      }

      final deletedSysUuids =
          await SystemTagEnsurer(isar).loadDeletedSystemTagUuids(map.id);
      expect(deletedSysUuids, contains('uuid-occ'));
    });

    test('链式改名 T1(A->B)+T2(B->C) 无冲突通过，且未移走 occupant 不被两阶段模拟槽位掩盖冲突', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_tag_chain_slot_');
      final isar = await _openTestIsar(
        tempDir,
        'tag_chain_slot_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, _) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final t100 = DateTime.fromMillisecondsSinceEpoch(1700000000100);
      final t200 = DateTime.fromMillisecondsSinceEpoch(1700000000200);
      final t300 = DateTime.fromMillisecondsSinceEpoch(1700000000300);

      late Tag t1;
      late Tag t2;
      late Tag tStay;
      await isar.writeTxn(() async {
        t1 = Tag(
          tagUuid: 'chain-u1',
          name: '槽位A',
          colorValue: 0xFF111111,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: t100,
        );
        t2 = Tag(
          tagUuid: 'chain-u2',
          name: '槽位B',
          colorValue: 0xFF222222,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: t100,
        );
        tStay = Tag(
          tagUuid: 'stay-u',
          name: '未移走槽位',
          colorValue: 0xFF333333,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: t300,
        );
        await isar.tags.putAll([t1, t2, tStay]);
      });

      // 场景1：链式改名 A->B 与 B->C 同时新标签复用 A，先跑 A->B 后跑 B->C 仍零冲突
      final chainPkgPath = p.join(tempDir.path, 'tag_chain_rename.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_chain'),
          zipPath: chainPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'chain-u1',
                'mapName': 'Mirage',
                'name': '槽位B',
                'dimension': TagDimension.custom,
                'colorValue': 0xFF111111,
                'isSystem': false,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'chain-u2',
                'mapName': 'Mirage',
                'name': '槽位C',
                'dimension': TagDimension.custom,
                'colorValue': 0xFF222222,
                'isSystem': false,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'chain-u3-reuse-a',
                'mapName': 'Mirage',
                'name': '槽位A',
                'dimension': TagDimension.custom,
                'colorValue': 0xFF444444,
                'isSystem': false,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'chain-g1',
                'title': '链式测试',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'tagUuids': ['chain-u1', 'chain-u2', 'chain-u3-reuse-a'],
                'createdAt': t200.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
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
      final chainPreview = await dataService.previewPackage(
        chainPkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(chainPreview!.changedTagCount, 3);
      final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
      final collector = PackageConflictCollector(isar, builder);
      final chainConflicts = await collector.collectTagConflicts(
        chainPreview,
        const {'chain-g1'},
      );
      expect(chainConflicts.tagConflicts, isEmpty);

      // 场景2：T1 试图改名为 '未移走槽位'(t200)，同时异 UUID 新标签也声明 '未移走槽位'(t200)，未移走者(t300)不得被掩盖
      final occPkgPath = p.join(tempDir.path, 'tag_occ_mask.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_occ'),
          zipPath: occPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'chain-u1',
                'mapName': 'Mirage',
                'name': '未移走槽位',
                'dimension': TagDimension.custom,
                'colorValue': 0xFF111111,
                'isSystem': false,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'foreign-u-occ',
                'mapName': 'Mirage',
                'name': '未移走槽位',
                'dimension': TagDimension.custom,
                'colorValue': 0xFF555555,
                'isSystem': false,
                'updatedAt': t300.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'occ-g1',
                'title': '占槽冲突校验',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'tagUuids': ['chain-u1', 'foreign-u-occ'],
                'createdAt': t300.millisecondsSinceEpoch,
                'updatedAt': t300.millisecondsSinceEpoch,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );
      final occPreview = await dataService.previewPackage(
        occPkgPath,
        mode: ImportPackageMode.lanSync,
      );
      final occConflicts = await collector.collectTagConflicts(
        occPreview!,
        const {'occ-g1'},
      );
      expect(occConflicts.tagConflicts.length, 1);
      expect(occConflicts.tagConflicts.single.localTag.id, tStay.id);
      expect(
          occConflicts.tagConflicts.single.sharedTag.tagUuid, 'foreign-u-occ');
    });

    test(
        'upsertAreasForImport 按 (mapId, tagId, layerId) 去重且大小写混合 mapName 下预览与冲突收集正常建库上下文',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_area_dedup_case_');
      final isar = await _openTestIsar(
        tempDir,
        'area_dedup_case_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final t100 = DateTime.fromMillisecondsSinceEpoch(1700000000100);
      final t200 = DateTime.fromMillisecondsSinceEpoch(1700000000200);
      final t300 = DateTime.fromMillisecondsSinceEpoch(1700000000300);

      const strokesRes = '[{"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.2}]}]';
      const strokesOld = '[{"points":[{"x":0.3,"y":0.3},{"x":0.4,"y":0.4}]}]';
      const strokesNewest =
          '[{"points":[{"x":0.8,"y":0.8},{"x":0.9,"y":0.9}]}]';

      late Tag tagOcc;
      late Tag tagMove;
      late Tag tagCase;
      await isar.writeTxn(() async {
        tagOcc = Tag(
          tagUuid: 'area-occ-uuid',
          name: '重合区域',
          colorValue: 0xFF111111,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: t100,
        );
        tagMove = Tag(
          tagUuid: 'area-move-uuid',
          name: '待改名区域',
          colorValue: 0xFF222222,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: t100,
        );
        tagCase = Tag(
          tagUuid: 'area-case-uuid',
          name: '大小写升级区',
          colorValue: 0xFF333333,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: t100,
        );
        await isar.tags.putAll([tagOcc, tagMove, tagCase]);
        // 为大小写场景预置同层本地 MapArea，测试 tags.mapName('MIRAGE') != areas.mapName('mirage') 时的冲突识别与计数
        await isar.mapAreas.put(
          MapArea(
            name: '大小写升级区',
            colorValue: 0xFF333333,
            strokes: strokesOld,
            mapId: map.id,
            layerId: layer.id,
            tagId: tagCase.id,
            createdAt: t100,
            updated: t200,
          ),
        );
      });

      final casePkgPath = p.join(tempDir.path, 'area_case_context.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_case'),
          zipPath: casePkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'area-case-uuid',
                'mapName': 'MIRAGE',
                'name': '大小写升级区',
                'dimension': TagDimension.area,
                'colorValue': 0xFF333333,
                'isSystem': false,
                'updatedAt': t300.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'area-case-uuid',
                'mapName': 'mirage',
                'layerName': 'Default',
                'name': '大小写升级区',
                'colorValue': 0xFF333333,
                'strokes': strokesNewest,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'case-g1',
                'title': '大小写上下文道具',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'tagUuids': ['area-case-uuid'],
                'createdAt': t300.millisecondsSinceEpoch,
                'updatedAt': t300.millisecondsSinceEpoch,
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
      final casePreview = await dataService.previewPackage(
        casePkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(casePreview!.changedAreaCount, 1);
      final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
      final collector = PackageConflictCollector(isar, builder);
      final areaConflicts = await collector.collectAreaConflicts(
        casePreview,
        const {'case-g1'},
        tagResolutions: const {},
      );
      expect(areaConflicts.length, 1);
      expect(areaConflicts.single.tagUuid, 'area-case-uuid');

      // 再测多 UUID 合并至同一 tagId 后同毫秒优先保留有 areaResolutions 候选，再测更新时间戳候选覆盖
      final upserter = PackageImportEntityUpserter(isar);
      final tiePreview = PackagePreviewResult(
        grenadesByMap: const {},
        filePath: 'dummy.cs2pkg',
        memoryImages: const {},
        schemaVersion: lanSyncSchemaVersion,
        tags: [
          PackageTagData(
            tagUuid: 'area-move-uuid',
            mapName: 'Mirage',
            name: '重合区域',
            dimension: TagDimension.area,
            colorValue: 0xFF222222,
            isSystem: false,
            updatedAt: t200.millisecondsSinceEpoch,
          ),
        ],
        areas: [
          PackageAreaData(
            tagUuid: 'area-move-uuid',
            mapName: 'Mirage',
            layerName: 'Default',
            name: '重合区域',
            colorValue: 0xFF222222,
            strokes: strokesRes,
            createdAt: t100.millisecondsSinceEpoch,
            updatedAt: t200.millisecondsSinceEpoch,
          ),
          PackageAreaData(
            tagUuid: 'area-occ-uuid',
            mapName: 'Mirage',
            layerName: 'Default',
            name: '重合区域',
            colorValue: 0xFF111111,
            strokes: strokesOld,
            createdAt: t100.millisecondsSinceEpoch,
            updatedAt: t200.millisecondsSinceEpoch,
          ),
        ],
      );
      final tagIdMap = await upserter.upsertTagsForImport(
        tiePreview,
        const {'area-move-uuid', 'area-occ-uuid'},
        tagResolutions: const {},
      );
      expect(tagIdMap[scopedTagUuidKey('Mirage', 'area-occ-uuid')],
          tagIdMap[scopedTagUuidKey('Mirage', 'area-move-uuid')]);
      final mergedTagId =
          tagIdMap[scopedTagUuidKey('Mirage', 'area-move-uuid')]!;

      await upserter.upsertAreasForImport(
        tiePreview,
        const {'area-move-uuid', 'area-occ-uuid'},
        tagIdByUuid: tagIdMap,
        areaResolutions: {
          scopedTagUuidKey('Mirage', 'area-move-uuid'):
              ImportAreaConflictResolution.overwriteShared,
        },
      );
      final areasAfterTie = await isar.mapAreas
          .filter()
          .mapIdEqualTo(map.id)
          .and()
          .tagIdEqualTo(mergedTagId)
          .findAll();
      expect(areasAfterTie.length, 1);
      expect(areasAfterTie.single.strokes, strokesRes);

      // 不同毫秒时应保留最新 updatedAt 候选 (t300 > t200)
      final newerPreview = PackagePreviewResult(
        grenadesByMap: const {},
        filePath: 'dummy2.cs2pkg',
        memoryImages: const {},
        schemaVersion: lanSyncSchemaVersion,
        areas: [
          PackageAreaData(
            tagUuid: 'area-move-uuid',
            mapName: 'Mirage',
            layerName: 'Default',
            name: '重合区域',
            colorValue: 0xFF222222,
            strokes: strokesOld,
            createdAt: t100.millisecondsSinceEpoch,
            updatedAt: t200.millisecondsSinceEpoch,
          ),
          PackageAreaData(
            tagUuid: 'area-occ-uuid',
            mapName: 'Mirage',
            layerName: 'Default',
            name: '重合区域',
            colorValue: 0xFF111111,
            strokes: strokesNewest,
            createdAt: t100.millisecondsSinceEpoch,
            updatedAt: t300.millisecondsSinceEpoch,
          ),
        ],
      );
      await upserter.upsertAreasForImport(
        newerPreview,
        const {'area-move-uuid', 'area-occ-uuid'},
        tagIdByUuid: tagIdMap,
        areaResolutions: const {},
      );
      final areasAfterNewer = await isar.mapAreas
          .filter()
          .mapIdEqualTo(map.id)
          .and()
          .tagIdEqualTo(mergedTagId)
          .findAll();
      expect(areasAfterNewer.length, 1);
      expect(areasAfterNewer.single.strokes, strokesNewest);
    });

    test('ImpactGroup 同毫秒内容不同时在预览计数与导入端均通过 shouldApplyIncomingUpdate 一致收敛',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_ig_same_ms_diff_');
      final isar = await _openTestIsar(
        tempDir,
        'ig_same_ms_diff_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (_, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final t100 = DateTime.fromMillisecondsSinceEpoch(1700000000100);
      late ImpactGroup localGroup;
      await isar.writeTxn(() async {
        localGroup = ImpactGroup(
          name: 'a点过点烟',
          type: GrenadeType.smoke,
          impactXRatio: 0.4001,
          impactYRatio: 0.5000,
          layerId: layer.id,
          created: t100,
          updated: t100,
        );
        await isar.impactGroups.put(localGroup);
      });

      final pkgPath = p.join(tempDir.path, 'ig_same_ms_diff.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_ig'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'impactGroups': [
              {
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': 'A点过点烟',
                'type': GrenadeType.smoke,
                'impactXRatio': 0.4002,
                'impactYRatio': 0.5000,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t100.millisecondsSinceEpoch,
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
      expect(preview!.changedImpactGroupCount, 1);

      await dataService.importFromPreview(
        preview,
        const {},
        mode: ImportPackageMode.lanSync,
      );

      final updated = await isar.impactGroups.get(localGroup.id);
      expect(updated, isNotNull);
      expect(updated!.name, 'A点过点烟');
      expect(updated.impactXRatio, 0.4002);

      // 再次预览同包已收敛，变更数归零
      final secondPreview = await dataService.previewPackage(
        pkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(secondPreview!.changedImpactGroupCount, 0);
    });
  });

  group('第十五轮标签语义碰撞保留、墓碑补写与区域静默计数回归', () {
    test('同语义标签碰撞保留 updatedAt 较新本地 occupant，预览/冲突与导入一致且写入淘汰旧 tagUuid 墓碑',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_tag_semantic_occ_');
      final isar = await _openTestIsar(
        tempDir,
        'tag_sem_occ_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final t100 = DateTime(2026, 11, 27, 10, 0);
      final t200 = DateTime(2026, 11, 27, 10, 10);
      final t300 = DateTime(2026, 11, 27, 10, 20);
      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');

      late Tag tagA;
      late Tag occupant;
      late Grenade gA;
      late Grenade gOcc;
      await isar.writeTxn(() async {
        tagA = Tag(
          tagUuid: 'uuid-old-a',
          name: '旧名A',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: t100,
        );
        occupant = Tag(
          tagUuid: 'uuid-new-occ',
          name: '目标语义',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: t300,
        );
        await isar.tags.putAll([tagA, occupant]);
        gA = Grenade(
          title: '标签A道具',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
          uniqueId: 'g-sem-a',
          created: t100,
          updated: t100,
        )..layer.value = layer;
        gOcc = Grenade(
          title: '占用者道具',
          type: GrenadeType.flash,
          xRatio: 0.4,
          yRatio: 0.4,
          uniqueId: 'g-sem-occ',
          created: t100,
          updated: t100,
        )..layer.value = layer;
        await isar.grenades.putAll([gA, gOcc]);
        await gA.layer.save();
        await gOcc.layer.save();
        await isar.grenadeTags.putAll([
          GrenadeTag(grenadeId: gA.id, tagId: tagA.id),
          GrenadeTag(grenadeId: gOcc.id, tagId: occupant.id),
        ]);
      });

      final pkgPath = p.join(tempDir.path, 'tag_semantic_occ.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_sem_occ'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'uuid-old-a',
                'mapName': 'Mirage',
                'name': '目标语义',
                'colorValue': 0xFFFF9800,
                'dimension': TagDimension.custom,
                'isSystem': false,
                'sortOrder': 0,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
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
      );
      expect(preview, isNotNull);
      final conflicts = await PackageConflictCollector(
        isar,
        LanSyncPackageBuilder(isar, PackageExportEngine(isar)),
      ).collectTagConflicts(
        preview!,
        const {},
      );
      expect(conflicts.tagConflicts, isEmpty);

      await dataService.importFromPreview(
        preview,
        const {},
        mode: ImportPackageMode.lanSync,
      );

      // 保留 updatedAt 较新的 occupant，淘汰旧改名 tagA
      expect(await isar.tags.get(tagA.id), isNull);
      final kept = await isar.tags.get(occupant.id);
      expect(kept, isNotNull);
      expect(kept!.tagUuid, 'uuid-new-occ');
      expect(kept.updatedAt, t300);

      final linksA =
          await isar.grenadeTags.filter().grenadeIdEqualTo(gA.id).findAll();
      expect(linksA.map((e) => e.tagId).toList(), [occupant.id]);

      final tombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const {LanSyncEntityTombstoneType.tag},
      );
      expect(
        tombstones.values.any((t) => t.entityKey == 'uuid-old-a'),
        isTrue,
      );
    });

    test('语义收养替换旧 tagUuid 时写入淘汰 tag 墓碑并保留存活区域', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_tag_adopt_tomb_');
      final isar = await _openTestIsar(
        tempDir,
        'tag_adopt_tomb_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final t100 = DateTime(2026, 11, 27, 11, 0);
      final t300 = DateTime(2026, 11, 27, 11, 20);
      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');

      late Tag oldAreaTag;
      await isar.writeTxn(() async {
        oldAreaTag = Tag(
          tagUuid: 'uuid-area-old',
          name: 'A大old',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: t100,
        );
        await isar.tags.put(oldAreaTag);
        await isar.mapAreas.put(
          MapArea(
            name: 'A大old',
            colorValue: 0xFF4CAF50,
            strokes:
                '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.3,"y":0.1},{"x":0.3,"y":0.3}]}]',
            mapId: map.id,
            layerId: layer.id,
            tagId: oldAreaTag.id,
            createdAt: t100,
            updated: t100,
          ),
        );
      });

      final pkgPath = p.join(tempDir.path, 'tag_adopt_tomb.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_adopt_tomb'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'uuid-area-adopted',
                'mapName': 'Mirage',
                'name': 'A大old',
                'colorValue': 0xFF2196F3,
                'dimension': TagDimension.area,
                'isSystem': false,
                'sortOrder': 0,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t300.millisecondsSinceEpoch,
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
      );
      await dataService.importFromPreview(
        preview!,
        const {},
        mode: ImportPackageMode.lanSync,
      );

      final adopted = await isar.tags.get(oldAreaTag.id);
      expect(adopted, isNotNull);
      expect(adopted!.tagUuid, 'uuid-area-adopted');
      expect(
        await isar.mapAreas.filter().tagIdEqualTo(oldAreaTag.id).findAll(),
        hasLength(1),
      );

      final tombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const {
          LanSyncEntityTombstoneType.tag,
          LanSyncEntityTombstoneType.area,
        },
      );
      final tagTomb = tombstones.values.where(
        (t) =>
            t.entityType == LanSyncEntityTombstoneType.tag &&
            t.entityKey == 'uuid-area-old',
      );
      expect(tagTomb, hasLength(1));
      expect(tagTomb.single.payload['deleteRelatedAreas'], isFalse);
      // 原区域层仍在存活标签名下保留，不应误写该层 area 删除墓碑
      expect(
        tombstones.values.any(
          (t) =>
              t.entityType == LanSyncEntityTombstoneType.area &&
              t.entityKey ==
                  buildAreaTombstoneKey(
                    tagUuid: 'uuid-area-old',
                    layerName: 'Default',
                  ),
        ),
        isFalse,
      );
    });

    test('同内容较新时间戳区域静默推进 updatedAt 时预览与导入计数不虚增，仅清理重复区域时计数', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_area_silent_count_');
      final isar = await _openTestIsar(
        tempDir,
        'area_silent_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final t100 = DateTime(2026, 11, 27, 12, 0);
      final t200 = DateTime(2026, 11, 27, 12, 10);
      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      const strokesJson =
          '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.3,"y":0.1},{"x":0.3,"y":0.3}]}]';

      late Tag tagSingle;
      late Tag tagDup;
      late MapArea singleArea;
      await isar.writeTxn(() async {
        tagSingle = Tag(
          tagUuid: 'area-single-uuid',
          name: '单区',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: t100,
        );
        tagDup = Tag(
          tagUuid: 'area-dup-uuid',
          name: '重复区',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: t100,
        );
        await isar.tags.putAll([tagSingle, tagDup]);
        singleArea = MapArea(
          name: '单区',
          colorValue: 0xFF4CAF50,
          strokes: strokesJson,
          mapId: map.id,
          layerId: layer.id,
          tagId: tagSingle.id,
          createdAt: t100,
          updated: t100,
        );
        await isar.mapAreas.putAll([
          singleArea,
          MapArea(
            name: '重复区',
            colorValue: 0xFF2196F3,
            strokes: strokesJson,
            mapId: map.id,
            layerId: layer.id,
            tagId: tagDup.id,
            createdAt: t100,
            updated: t100,
          ),
          MapArea(
            name: '重复区',
            colorValue: 0xFF2196F3,
            strokes: strokesJson,
            mapId: map.id,
            layerId: layer.id,
            tagId: tagDup.id,
            createdAt: t100,
            updated: t100,
          ),
        ]);
      });

      final singlePkgPath = p.join(tempDir.path, 'single_area_silent.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_single_area'),
          zipPath: singlePkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'area-single-uuid',
                'mapName': 'Mirage',
                'name': '单区',
                'colorValue': 0xFF4CAF50,
                'dimension': TagDimension.area,
                'isSystem': false,
                'sortOrder': 0,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t100.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'area-single-uuid',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '单区',
                'colorValue': 0xFF4CAF50,
                'strokes': strokesJson,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'area-silent-anchor-g1',
                'title': '静默区域锚点烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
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
      final singlePreview = await dataService.previewPackage(
        singlePkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(singlePreview!.changedAreaCount, 0);
      final singleResult = await dataService.importFromPreview(
        singlePreview,
        const {'area-silent-anchor-g1'},
        mode: ImportPackageMode.lanSync,
      );
      expect(singleResult, isNot(contains('区域')));
      expect((await isar.mapAreas.get(singleArea.id))!.updatedAt, t200);

      final dupPkgPath = p.join(tempDir.path, 'dup_area_cleanup.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_dup_area'),
          zipPath: dupPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'area-dup-uuid',
                'mapName': 'Mirage',
                'name': '重复区',
                'colorValue': 0xFF2196F3,
                'dimension': TagDimension.area,
                'isSystem': false,
                'sortOrder': 1,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t100.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'area-dup-uuid',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '重复区',
                'colorValue': 0xFF2196F3,
                'strokes': strokesJson,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'area-dup-anchor-g1',
                'title': '重复区域锚点烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.6,
                'y': 0.6,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final dupPreview = await dataService.previewPackage(
        dupPkgPath,
        mode: ImportPackageMode.lanSync,
      );
      final dupResult = await dataService.importFromPreview(
        dupPreview!,
        const {'area-dup-anchor-g1'},
        mode: ImportPackageMode.lanSync,
      );
      expect(dupResult, contains('区域'));
      final remainingDupAreas =
          await isar.mapAreas.filter().tagIdEqualTo(tagDup.id).findAll();
      expect(remainingDupAreas.length, 1);
    });

    test(
        'CORE-R2-07: 自定义地图随包新增楼层时预览不回退首层误匹配无 uniqueId 道具',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_custom_layer_preview_');
      final isar = await _openTestIsar(tempDir, 'custom_layer_preview');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final t100 = DateTime.fromMillisecondsSinceEpoch(100000);
      final t200 = DateTime.fromMillisecondsSinceEpoch(200000);
      final map = GameMap(name: 'CustomArena', backgroundPath: '');
      final layer1 = MapLayer(name: 'Layer1', assetPath: '', sortOrder: 0);
      final localOldLayerGrenade = Grenade(
        title: 'A区瞬爆烟',
        type: GrenadeType.smoke,
        team: TeamType.t,
        xRatio: 0.4,
        yRatio: 0.5,
        uniqueId: null,
        created: t100,
        updated: t200,
      );
      final localUidGrenade = Grenade(
        title: '已有UID道具',
        type: GrenadeType.flash,
        team: TeamType.ct,
        xRatio: 0.1,
        yRatio: 0.2,
        uniqueId: 'custom-uid-local-newer',
        created: t100,
        updated: t200,
      );
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([layer1]);
        map.layers.add(layer1);
        await map.layers.save();
        await isar.grenades.putAll([localOldLayerGrenade, localUidGrenade]);
        localOldLayerGrenade.layer.value = layer1;
        await localOldLayerGrenade.layer.save();
        localUidGrenade.layer.value = layer1;
        await localUidGrenade.layer.save();
      });

      final pkgPath = p.join(tempDir.path, 'custom_map_new_layer.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_custom_layer'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'maps': [
              {
                'mapName': 'CustomArena',
                'backgroundPath': '',
                'iconPath': '',
                'layers': [
                  {'name': 'Layer1', 'assetPath': '', 'sortOrder': 0},
                  {'name': 'Layer2', 'assetPath': '', 'sortOrder': 1},
                ],
              },
            ],
            'grenades': [
              {
                'title': 'A区瞬爆烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'CustomArena',
                'layerName': 'Layer2',
                'x': 0.4,
                'y': 0.5,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t100.millisecondsSinceEpoch,
                'steps': const [],
              },
              {
                'uniqueId': 'custom-uid-local-newer',
                'title': '已有UID道具',
                'type': GrenadeType.flash,
                'team': TeamType.ct,
                'mapName': 'CustomArena',
                'layerName': 'Layer2',
                'x': 0.1,
                'y': 0.2,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t100.millisecondsSinceEpoch,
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
      );
      expect(preview, isNotNull);
      final items = preview!.grenadesByMap['CustomArena']!;
      expect(items.length, 2);
      final noUidNewLayerItem =
          items.firstWhere((e) => e.title == 'A区瞬爆烟');
      final uidNewLayerItem =
          items.firstWhere((e) => e.uniqueId == 'custom-uid-local-newer');
      expect(noUidNewLayerItem.status, ImportStatus.newItem);
      expect(uidNewLayerItem.status, ImportStatus.skip);

      final selected = collectImportableGrenadeIds(preview);
      expect(selected, contains(noUidNewLayerItem.uniqueId));

      final importResult = await dataService.importFromPreview(
        preview,
        selected,
        mode: ImportPackageMode.lanSync,
      );
      expect(importResult, contains('新增 1 个'));

      final updatedMap = await isar.gameMaps.get(map.id);
      await updatedMap!.layers.load();
      expect(updatedMap.layers.map((l) => l.name), containsAll(['Layer1', 'Layer2']));
      final layer2 =
          updatedMap.layers.firstWhere((l) => l.name == 'Layer2');
      await layer2.grenades.load();
      expect(layer2.grenades.length, 1);
      expect(layer2.grenades.first.title, 'A区瞬爆烟');
      await layer1.grenades.load();
      expect(layer1.grenades.length, 2);
    });

    test(
        'CORE-R2-08: upsertTagsForImport 合并迁入 MapArea 同毫秒时按 id 较大者留存与冲突采集一致',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_merge_area_same_ms_');
      final isar = await _openTestIsar(tempDir, 'merge_area_same_ms');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final t100 = DateTime.fromMillisecondsSinceEpoch(100000);
      final t200 = DateTime.fromMillisecondsSinceEpoch(200000);
      final t300 = DateTime.fromMillisecondsSinceEpoch(300000);
      final t400 = DateTime.fromMillisecondsSinceEpoch(400000);
      final strokesShared = jsonEncode([
        {
          'points': [0.5, 0.5, 0.6, 0.6],
          'width': 0.02,
        }
      ]);
      final strokesFrom = jsonEncode([
        {
          'points': [0.3, 0.3, 0.4, 0.4],
          'width': 0.02,
        }
      ]);

      final toTag = Tag(
        name: '合并目标区',
        colorValue: 0xFF2196F3,
        dimension: TagDimension.area,
        mapId: map.id,
        tagUuid: 'merge-to-uuid',
        updated: t400,
      );
      final fromTag = Tag(
        name: '旧来源区',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.area,
        mapId: map.id,
        tagUuid: 'merge-from-uuid',
        updated: t100,
      );
      late MapArea toArea;
      late MapArea fromArea;
      await isar.writeTxn(() async {
        await isar.tags.putAll([toTag, fromTag]);
        toArea = MapArea(
          name: toTag.name,
          colorValue: toTag.colorValue,
          strokes: strokesShared,
          mapId: map.id,
          layerId: layer.id,
          tagId: toTag.id,
          createdAt: t100,
          updated: t200,
        );
        await isar.mapAreas.put(toArea);
        fromArea = MapArea(
          name: fromTag.name,
          colorValue: fromTag.colorValue,
          strokes: strokesFrom,
          mapId: map.id,
          layerId: layer.id,
          tagId: fromTag.id,
          createdAt: t100,
          updated: t200,
        );
        await isar.mapAreas.put(fromArea);
      });
      expect(fromArea.id, greaterThan(toArea.id));

      final pkgPath = p.join(tempDir.path, 'merge_area_same_ms.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_merge_area_same_ms'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'merge-from-uuid',
                'mapName': 'Mirage',
                'name': '合并目标区',
                'colorValue': 0xFF2196F3,
                'dimension': TagDimension.area,
                'isSystem': false,
                'sortOrder': 0,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t300.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'merge-from-uuid',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '合并目标区',
                'colorValue': 0xFF2196F3,
                'strokes': strokesShared,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'merge-area-anchor-g1',
                'title': '合并区域锚点烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t300.millisecondsSinceEpoch,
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
      );
      expect(preview, isNotNull);
      expect(preview!.changedAreaCount, 1);
      final areaConflicts = await dataService.collectAreaConflicts(
        preview,
        const {'merge-area-anchor-g1'},
        tagResolutions: const {},
        mode: ImportPackageMode.lanSync,
      );
      expect(areaConflicts.length, 1);
      expect(areaConflicts.first.tagUuid, 'merge-from-uuid');

      await dataService.importFromPreview(
        preview,
        const {'merge-area-anchor-g1'},
        areaResolutions: {
          scopedTagUuidKey('Mirage', 'merge-from-uuid'):
              ImportAreaConflictResolution.keepLocal,
        },
        mode: ImportPackageMode.lanSync,
      );

      final remainingAreas =
          await isar.mapAreas.filter().tagIdEqualTo(toTag.id).findAll();
      expect(remainingAreas.length, 1);
      expect(remainingAreas.first.id, fromArea.id);
      expect(
        normalizeStructuredJsonString(remainingAreas.first.strokes),
        normalizeStructuredJsonString(strokesFrom),
      );
    });

    test('R3-CORE-08: 仅名称或颜色不同的同几何区域不触发无效区域冲突与预览变更计数',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r3_core_08_area_geom_');
      final isar = await _openTestIsar(tempDir, 'r3_core_08_area_geom');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final t100 = DateTime.fromMillisecondsSinceEpoch(100000);
      final t200 = DateTime.fromMillisecondsSinceEpoch(200000);
      const areaUuid = 'r3-08-area-uuid';
      const localStrokes = '[{"points":[0.1,0.2],"width":0.02}]';
      const sharedStrokesSameGeom = '[{"width":0.02,"points":[0.1,0.2]}]';

      await isar.writeTxn(() async {
        final localTag = Tag(
          tagUuid: areaUuid,
          name: '本地包点名',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: t200,
        );
        await isar.tags.put(localTag);
        await isar.mapAreas.put(MapArea(
          name: '本地包点名',
          colorValue: 0xFF4CAF50,
          strokes: localStrokes,
          mapId: map.id,
          layerId: layer.id,
          tagId: localTag.id,
          createdAt: t100,
          updated: t100,
        ));
      });

      final pkgPath = p.join(tempDir.path, 'area_same_geom_diff_label.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_r3_08'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': areaUuid,
                'mapName': 'Mirage',
                'name': '远端包点名',
                'colorValue': 0xFFE91E63,
                'dimension': TagDimension.area,
                'isSystem': false,
                'updatedAt': t100.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': areaUuid,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '远端包点名',
                'colorValue': 0xFFE91E63,
                'strokes': sharedStrokesSameGeom,
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t100.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r3-08-anchor',
                'title': '锚点烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'tagUuids': [areaUuid],
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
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
      );
      expect(preview, isNotNull);
      expect(preview!.changedAreaCount, 0);

      final areaConflicts = await dataService.collectAreaConflicts(
        preview,
        const {'r3-08-anchor'},
        tagResolutions: const {},
        mode: ImportPackageMode.lanSync,
      );
      expect(areaConflicts, isEmpty);

      final importResult = await dataService.importFromPreview(
        preview,
        const {'r3-08-anchor'},
        mode: ImportPackageMode.lanSync,
      );
      expect(importResult, isNot(contains('区域同步')));
      final storedArea = await isar.mapAreas.where().findFirst();
      expect(storedArea?.name, '本地包点名');
      expect(storedArea?.colorValue, 0xFF4CAF50);
    });

    test(
        'R3-CORE-09: 系统区域标签降级并同批合并至非区域标签时保留 builtinArea 删除键与 area 墓碑',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r3_core_09_demote_merge_');
      final isar = await _openTestIsar(tempDir, 'r3_core_09_demote_merge');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final base = DateTime.now();
      final t100 = base.subtract(const Duration(minutes: 30));
      final t200 = base.subtract(const Duration(minutes: 20));
      final t300 = base.subtract(const Duration(minutes: 10));
      const sysAreaUuid = 'sys-area-demote-merge-uuid';
      const survivorUuid = 'newer-custom-survivor-uuid';

      late Tag sysAreaTag;
      late Tag newerCustomTag;
      await isar.writeTxn(() async {
        sysAreaTag = Tag(
          tagUuid: sysAreaUuid,
          name: 'A包点',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          isSystem: true,
          mapId: map.id,
          updated: t100,
        );
        newerCustomTag = Tag(
          tagUuid: survivorUuid,
          name: '合并目标普通标签',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.custom,
          isSystem: false,
          mapId: map.id,
          updated: t300,
        );
        await isar.tags.putAll([sysAreaTag, newerCustomTag]);
        await isar.mapAreas.put(MapArea(
          name: 'A包点',
          colorValue: 0xFF4CAF50,
          strokes: '[{"points":[0.3,0.4]}]',
          mapId: map.id,
          layerId: layer.id,
          tagId: sysAreaTag.id,
          createdAt: t100,
          updated: t100,
        ));
      });

      final pkgPath = p.join(tempDir.path, 'demote_then_merge.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_r3_09'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': sysAreaUuid,
                'mapName': 'Mirage',
                'name': '合并目标普通标签',
                'colorValue': 0xFF2196F3,
                'dimension': TagDimension.custom,
                'isSystem': false,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r3-09-anchor',
                'title': '锚点烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'tagUuids': [sysAreaUuid],
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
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
      );
      expect(preview, isNotNull);
      await dataService.importFromPreview(
        preview!,
        const {'r3-09-anchor'},
        mode: ImportPackageMode.lanSync,
      );

      expect(await isar.tags.get(sysAreaTag.id), isNull);
      expect(await isar.tags.get(newerCustomTag.id), isNotNull);
      expect(await isar.mapAreas.count(), 0);

      final deletedBuiltinAreaKeys =
          await SystemTagEnsurer(isar).loadDeletedBuiltinAreaKeys(map.id);
      expect(
        deletedBuiltinAreaKeys,
        contains(SystemTagEnsurer.buildDeletedBuiltinAreaKey(
            sysAreaUuid, 'Default')),
      );

      final entityTombstones = await LanSyncLocalStore().loadEntityTombstones();
      final tagTombstone = entityTombstones.values
          .where((e) =>
              e.entityType == LanSyncEntityTombstoneType.tag &&
              e.entityKey == sysAreaUuid)
          .firstOrNull;
      expect(tagTombstone, isNotNull);
      expect(tagTombstone!.payload['dimension'], TagDimension.area);
      expect(tagTombstone.payload['deleteRelatedAreas'], isTrue);

      final areaTombstone = entityTombstones.values
          .where((e) =>
              e.entityType == LanSyncEntityTombstoneType.area &&
              e.entityKey ==
                  buildAreaTombstoneKey(
                    tagUuid: sysAreaUuid,
                    layerName: 'Default',
                  ))
          .firstOrNull;
      expect(areaTombstone, isNotNull);
    });
  });

  group('R42-S1 packageFilesInIsolate 句柄释放与临时目录清理', () {
    test('输出路径为已存在目录时失败并彻底清理 exportDir', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r42_s1_invalid_out_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final mediaFile = File(p.join(tempDir.path, 'clip.png'))
        ..writeAsBytesSync(List<int>.generate(256, (i) => i % 251));
      final exportDir = Directory(p.join(tempDir.path, 'export_stage'));
      final blockedZipDir = Directory(p.join(tempDir.path, 'blocked_zip_dir'))
        ..createSync(recursive: true);

      await expectLater(
        packageFilesInIsolate(
          PackageParams(
            exportDirPath: exportDir.path,
            zipPath: blockedZipDir.path,
            jsonData: jsonEncode({'schemaVersion': exportSchemaVersion}),
            filesToCopy: [mediaFile.path],
            schemaVersion: exportSchemaVersion,
            packageType: packageTypeExport,
            archiveNameBySourcePath: {mediaFile.path: 'clip.png'},
          ),
        ),
        throwsA(isA<FileSystemException>()),
      );

      expect(exportDir.existsSync(), isFalse);
      expect(blockedZipDir.existsSync(), isTrue);
      mediaFile.writeAsStringSync('unlocked');
      mediaFile.deleteSync();
      expect(mediaFile.existsSync(), isFalse);
    });

    test('条目流读取异常时同步关闭读写流句柄并删除半成品 zip 与 exportDir', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r42_s1_entry_read_fail_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final mediaFile = File(p.join(tempDir.path, 'shot.jpg'))
        ..writeAsBytesSync(List<int>.generate(2048, (i) => (i * 17) % 256));
      final exportDir = Directory(p.join(tempDir.path, 'export_stage'));
      final zipFile = File(p.join(tempDir.path, 'partial_out.cs2pkg'));

      await expectLater(
        packageFilesForTest(
          PackageParams(
            exportDirPath: exportDir.path,
            zipPath: zipFile.path,
            jsonData: jsonEncode({'schemaVersion': exportSchemaVersion}),
            filesToCopy: [mediaFile.path],
            schemaVersion: exportSchemaVersion,
            packageType: packageTypeExport,
            archiveNameBySourcePath: {mediaFile.path: 'shot.jpg'},
          ),
          onEntryStreamOpenedForTest: (archiveName) {
            if (archiveName == 'shot.jpg') {
              throw FileSystemException('Simulated entry read error', archiveName);
            }
          },
        ),
        throwsA(isA<FileSystemException>()),
      );

      expect(zipFile.existsSync(), isFalse);
      expect(exportDir.existsSync(), isFalse);
      // 二次确认同路径写文件与删除不受 Windows 残留句柄锁定
      zipFile.writeAsStringSync('probe');
      zipFile.deleteSync();
      expect(zipFile.existsSync(), isFalse);
    });

    test('endEncode 前异常时安全关闭 OutputFileStream 并清理半成品 zip 与 exportDir',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r42_s1_end_encode_fail_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final mediaFile = File(p.join(tempDir.path, 'large_shot.jpg'))
        ..writeAsBytesSync(List<int>.generate(1200 * 1024, (i) => (i * 31) % 256));
      final exportDir = Directory(p.join(tempDir.path, 'export_stage'));
      final zipFile = File(p.join(tempDir.path, 'partial_end_encode.cs2pkg'));

      await expectLater(
        packageFilesForTest(
          PackageParams(
            exportDirPath: exportDir.path,
            zipPath: zipFile.path,
            jsonData: jsonEncode({'schemaVersion': exportSchemaVersion}),
            filesToCopy: [mediaFile.path],
            schemaVersion: exportSchemaVersion,
            packageType: packageTypeExport,
            archiveNameBySourcePath: {mediaFile.path: 'large_shot.jpg'},
          ),
          onBeforeEndEncodeForTest: () {
            throw StateError('Simulated write failure before endEncode');
          },
        ),
        throwsA(isA<StateError>()),
      );

      expect(zipFile.existsSync(), isFalse);
      expect(exportDir.existsSync(), isFalse);
      zipFile.writeAsStringSync('probe');
      zipFile.deleteSync();
      expect(zipFile.existsSync(), isFalse);
    });

    test('正常打包后可被 withOpenedCs2PackageArchive 正确解包校验且清理 exportDir',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r42_s1_roundtrip_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final mediaBytes = List<int>.generate(512, (i) => (i * 13) % 256);
      final mediaFile = File(p.join(tempDir.path, 'smoke.png'))
        ..writeAsBytesSync(mediaBytes);
      final exportDir = Directory(p.join(tempDir.path, 'export_stage'));
      final zipFile = File(p.join(tempDir.path, 'valid_out.cs2pkg'));
      final payloadJson = jsonEncode({
        'schemaVersion': exportSchemaVersion,
        'grenades': const [],
      });

      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: exportDir.path,
          zipPath: zipFile.path,
          jsonData: payloadJson,
          filesToCopy: [mediaFile.path],
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
          archiveNameBySourcePath: {mediaFile.path: 'smoke.png'},
        ),
      );

      expect(zipFile.existsSync(), isTrue);
      expect(exportDir.existsSync(), isFalse);

      final extractedBytes = await readPackageMediaBytesFromArchive(
        packageFilePath: zipFile.path,
        packageMediaPath: 'smoke.png',
      );
      expect(extractedBytes, mediaBytes);

      final hasManifestAndData = await withOpenedCs2PackageArchive(
        zipFile.path,
        (archive) async =>
            archive != null &&
            findArchiveFileByNameOrBasename(archive, packageDataFileName) !=
                null &&
            findArchiveFileByNameOrBasename(archive, packageManifestFileName) !=
                null,
      );
      expect(hasManifestAndData, isTrue);

      // 校验父侧兜底目录清理方法幂等安全
      final orphanDir = Directory(p.join(tempDir.path, 'orphan_export_dir'))
        ..createSync(recursive: true);
      File(p.join(orphanDir.path, 'leftover.txt')).writeAsStringSync('x');
      await cleanupPackageExportDir(orphanDir.path);
      expect(orphanDir.existsSync(), isFalse);
      await cleanupPackageExportDir(orphanDir.path);
    });
  });

  group('R50-G5 单层区域墓碑清理与内置角色标签对齐保护回归', () {
    test('Bug #13: 单层 area 墓碑删除后清理受删楼层悬空 GrenadeTag 且保留有区域楼层及全局区域保护',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r50_g5_bug13_area_');
      final isar = await _openTestIsar(tempDir, 'r50_g5_bug13_area');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 25, 10);
      late GameMap map;
      late MapLayer upperLayer;
      late MapLayer lowerLayer;
      late Tag areaTag;
      late Grenade upperGrenade;
      late Grenade lowerGrenade;

      await isar.writeTxn(() async {
        map = GameMap(name: 'Vertigo', backgroundPath: '');
        upperLayer = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        lowerLayer = MapLayer(name: 'Lower', assetPath: '', sortOrder: 1);
        await isar.gameMaps.put(map);
        await isar.mapLayers.putAll([upperLayer, lowerLayer]);
        upperLayer.map.value = map;
        lowerLayer.map.value = map;
        await upperLayer.map.save();
        await lowerLayer.map.save();
        map.layers.addAll([upperLayer, lowerLayer]);
        await map.layers.save();

        areaTag = Tag(
          tagUuid: 'vertigo-ramp-area-u1',
          name: '斜坡',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: tOld,
        );
        await isar.tags.put(areaTag);
        await isar.mapAreas.putAll([
          MapArea(
            name: '斜坡',
            colorValue: 0xFF4CAF50,
            strokes: '[{"points":[{"x":0.1,"y":0.1}]}]',
            mapId: map.id,
            layerId: upperLayer.id,
            tagId: areaTag.id,
            createdAt: tOld,
            updated: tOld,
          ),
          MapArea(
            name: '斜坡',
            colorValue: 0xFF4CAF50,
            strokes: '[{"points":[{"x":0.2,"y":0.2}]}]',
            mapId: map.id,
            layerId: lowerLayer.id,
            tagId: areaTag.id,
            createdAt: tOld,
            updated: tOld,
          ),
        ]);

        upperGrenade = Grenade(
          title: '上层道具',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.1,
          yRatio: 0.1,
          uniqueId: 'b13-upper',
          created: tOld,
          updated: tOld,
        );
        lowerGrenade = Grenade(
          title: '下层道具',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.2,
          yRatio: 0.2,
          uniqueId: 'b13-lower',
          created: tOld,
          updated: tOld,
        );
        await isar.grenades.putAll([upperGrenade, lowerGrenade]);
        upperGrenade.layer.value = upperLayer;
        lowerGrenade.layer.value = lowerLayer;
        await upperGrenade.layer.save();
        await lowerGrenade.layer.save();
        upperLayer.grenades.add(upperGrenade);
        lowerLayer.grenades.add(lowerGrenade);
        await upperLayer.grenades.save();
        await lowerLayer.grenades.save();

        await isar.grenadeTags.putAll([
          GrenadeTag(grenadeId: upperGrenade.id, tagId: areaTag.id),
          GrenadeTag(grenadeId: lowerGrenade.id, tagId: areaTag.id),
        ]);
      });

      final pkgPath = p.join(tempDir.path, 'delete_upper_area.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_b13'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'grenades': const [],
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.area,
                'entityKey': buildAreaTombstoneKey(
                  tagUuid: 'vertigo-ramp-area-u1',
                  layerName: 'Upper',
                ),
                'mapName': 'Vertigo',
                'deletedAt': tNew.millisecondsSinceEpoch,
                'payload': {
                  'tagUuid': 'vertigo-ramp-area-u1',
                  'layerName': 'Upper',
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
      await dataService.importFromPreview(
        preview!,
        const {},
        mode: ImportPackageMode.lanSync,
      );

      expect(
        await isar.grenadeTags
            .filter()
            .grenadeIdEqualTo(upperGrenade.id)
            .tagIdEqualTo(areaTag.id)
            .findAll(),
        isEmpty,
      );
      expect(
        await isar.grenadeTags
            .filter()
            .grenadeIdEqualTo(lowerGrenade.id)
            .tagIdEqualTo(areaTag.id)
            .findAll(),
        hasLength(1),
      );
      // 保持道具原 updatedAt，避免干扰同包更新
      final reloadedUpper = await isar.grenades.get(upperGrenade.id);
      expect(reloadedUpper?.updatedAt, tOld);

      // 删除剩余全局区域 (layerId == null) 应清理全图无区域覆盖楼层悬空绑定
      await isar.writeTxn(() async {
        await isar.mapAreas.filter().tagIdEqualTo(areaTag.id).deleteAll();
        await isar.mapAreas.put(
          MapArea(
            name: '斜坡',
            colorValue: 0xFF4CAF50,
            strokes: '[{"points":[{"x":0.3,"y":0.3}]}]',
            mapId: map.id,
            layerId: null,
            tagId: areaTag.id,
            createdAt: tOld,
            updated: tOld,
          ),
        );
      });
      final pkgGlobalPath = p.join(tempDir.path, 'delete_global_area.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_b13_global'),
          zipPath: pkgGlobalPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'grenades': const [],
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.area,
                'entityKey': buildAreaTombstoneKey(
                  tagUuid: 'vertigo-ramp-area-u1',
                  layerName: 'Default',
                ),
                'mapName': 'Vertigo',
                'deletedAt': tNew.millisecondsSinceEpoch,
                'payload': {
                  'tagUuid': 'vertigo-ramp-area-u1',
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
      final previewGlobal = await dataService.previewPackage(
        pkgGlobalPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      await dataService.importFromPreview(
        previewGlobal!,
        const {},
        mode: ImportPackageMode.lanSync,
      );
      expect(
        await isar.grenadeTags
            .filter()
            .grenadeIdEqualTo(lowerGrenade.id)
            .tagIdEqualTo(areaTag.id)
            .findAll(),
        isEmpty,
      );
    });

    test('Bug #14: 导入非法 team 归一化对齐内置角色标签，保护内置角色不被篡改，且墓碑删角色标签联动回退 team',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r50_g5_bug14_role_');
      final isar = await _openTestIsar(tempDir, 'r50_g5_bug14_role');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, _) = await _createMapWithDefaultLayer(isar, 'Mirage');
      await SystemTagEnsurer(isar).ensureForMap(map, mapNameFallback: 'Mirage');
      final allMapTags =
          await isar.tags.filter().mapIdEqualTo(map.id).findAll();
      final roleTags = allMapTags.where(isRoleTeamTag).toList();
      final tRole = findRoleTagByTeam(roleTags, TeamType.t)!;
      final ctRole = findRoleTagByTeam(roleTags, TeamType.ct)!;
      final allRole = findRoleTagByTeam(roleTags, TeamType.all)!;

      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 28, 10);
      final tTomb = DateTime.now().add(const Duration(minutes: 5));

      // 构造异常包：非法 team=999、混杂多个角色标签、并试图重命名及篡改 T方 维度
      final pkgPath = p.join(tempDir.path, 'malformed_roles.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_b14'),
          zipPath: pkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': tRole.tagUuid,
                'mapName': 'Mirage',
                'name': '被篡改T方',
                'dimension': TagDimension.custom,
                'colorValue': 0xFFFF0000,
                'isSystem': false,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'foreign-ct-uuid',
                'mapName': 'Mirage',
                'name': 'CT方',
                'dimension': TagDimension.role,
                'colorValue': ctRole.colorValue,
                'isSystem': true,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'b14-bad-team',
                'title': '非法阵营道具',
                'type': GrenadeType.smoke,
                'team': 999,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.4,
                'y': 0.5,
                'tagUuids': [tRole.tagUuid, 'foreign-ct-uuid'],
                'createdAt': tOld.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
                'steps': const [],
              },
              {
                'uniqueId': 'b14-ct-missing-role-tag',
                'title': '缺失角色标签的CT道具',
                'type': GrenadeType.flash,
                'team': TeamType.ct,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.6,
                'y': 0.6,
                'tagUuids': const [],
                'createdAt': tOld.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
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
      await dataService.importFromPreview(
        preview!,
        const {'b14-bad-team', 'b14-ct-missing-role-tag'},
        tagResolutions: {
          scopedTagUuidKey('Mirage', tRole.tagUuid):
              ImportTagConflictResolution.shared,
        },
        mode: ImportPackageMode.lanSync,
      );

      final savedTRole = await isar.tags.get(tRole.id);
      final savedCtRole = await isar.tags.get(ctRole.id);
      expect(savedTRole, isNotNull);
      expect(savedTRole!.name, 'T方');
      expect(savedTRole.dimension, TagDimension.role);
      expect(savedTRole.isSystem, isTrue);
      expect(savedCtRole, isNotNull);
      expect(savedCtRole!.tagUuid, ctRole.tagUuid);

      final badTeamGrenade = await isar.grenades
          .filter()
          .uniqueIdEqualTo('b14-bad-team')
          .findFirst();
      expect(badTeamGrenade, isNotNull);
      expect(badTeamGrenade!.team, TeamType.all);
      final badTeamLinks = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(badTeamGrenade.id)
          .findAll();
      expect(badTeamLinks.map((e) => e.tagId).toList(), [allRole.id]);

      final ctGrenade = await isar.grenades
          .filter()
          .uniqueIdEqualTo('b14-ct-missing-role-tag')
          .findFirst();
      expect(ctGrenade, isNotNull);
      expect(ctGrenade!.team, TeamType.ct);
      final ctLinks = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(ctGrenade.id)
          .findAll();
      expect(ctLinks.map((e) => e.tagId).toList(), [ctRole.id]);

      // 显式 tag 墓碑删除 CT方 后，CT 道具因无剩余角色标签同步回退为 TeamType.all 且不补插 通用 标签
      final tombPkgPath = p.join(tempDir.path, 'delete_ct_role_tomb.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_b14_tomb'),
          zipPath: tombPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'grenades': const [],
            'entityTombstones': [
              {
                'entityType': LanSyncEntityTombstoneType.tag,
                'entityKey': ctRole.tagUuid,
                'mapName': 'Mirage',
                'deletedAt': tTomb.millisecondsSinceEpoch,
                'payload': {
                  'tagUuid': ctRole.tagUuid,
                  'tagName': ctRole.name,
                },
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );
      final tombPreview = await dataService.previewPackage(
        tombPkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      await dataService.importFromPreview(
        tombPreview!,
        const {},
        mode: ImportPackageMode.lanSync,
      );

      expect(await isar.tags.get(ctRole.id), isNull);
      final updatedCtGrenade = await isar.grenades.get(ctGrenade.id);
      expect(updatedCtGrenade?.team, TeamType.all);
      final updatedCtLinks = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(ctGrenade.id)
          .findAll();
      expect(updatedCtLinks, isEmpty);
    });

    test('R51-5: collectTagConflicts、collectAreaConflicts 与预览计数对齐内置角色标签保护与别名复用',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r51_5_role_align_');
      final isar = await _openTestIsar(tempDir, 'r51_5_role_align');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final (map, _) = await _createMapWithDefaultLayer(isar, 'Mirage');
      await SystemTagEnsurer(isar).ensureForMap(map, mapNameFallback: 'Mirage');
      final allMapTags =
          await isar.tags.filter().mapIdEqualTo(map.id).findAll();
      final roleTags = allMapTags.where(isRoleTeamTag).toList();
      final tRole = findRoleTagByTeam(roleTags, TeamType.t)!;
      final ctRole = findRoleTagByTeam(roleTags, TeamType.ct)!;
      final allRole = findRoleTagByTeam(roleTags, TeamType.all)!;

      final tSame = tRole.updatedAt;
      final tSameCt = ctRole.updatedAt;
      final tSameAll = allRole.updatedAt;
      final tNew = DateTime(2026, 12, 1, 10);
      const areaStrokes =
          '[{"isShape":true,"points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.2}]}]';

      final sameTimePkgPath =
          p.join(tempDir.path, 'role_protect_same_time.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_r51_5_same'),
          zipPath: sameTimePkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': tRole.tagUuid,
                'mapName': 'Mirage',
                'name': '被篡改T方',
                'dimension': TagDimension.custom,
                'colorValue': 0xFFFF0000,
                'isSystem': false,
                'updatedAt': tSame.millisecondsSinceEpoch,
              },
              {
                'tagUuid': allRole.tagUuid,
                'mapName': 'Mirage',
                'name': '被篡改通用区域',
                'dimension': TagDimension.area,
                'colorValue': 0xFF00FF00,
                'isSystem': false,
                'updatedAt': tSameAll.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'alias-ct-uuid',
                'mapName': 'Mirage',
                'name': 'CT',
                'dimension': TagDimension.role,
                'colorValue': 0xFF123456,
                'isSystem': false,
                'updatedAt': tSameCt.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'same-name-ct-uuid',
                'mapName': 'Mirage',
                'name': 'CT方',
                'dimension': TagDimension.role,
                'colorValue': 0xFF654321,
                'isSystem': true,
                'updatedAt': tSameCt.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': allRole.tagUuid,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '被篡改通用区域',
                'colorValue': 0xFF00FF00,
                'strokes': areaStrokes,
                'createdAt': tSameAll.millisecondsSinceEpoch,
                'updatedAt': tSameAll.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r51-5-g-same',
                'title': '同时间戳角色保护测试道具',
                'type': GrenadeType.smoke,
                'team': TeamType.ct,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.3,
                'y': 0.4,
                'tagUuids': [
                  tRole.tagUuid,
                  allRole.tagUuid,
                  'alias-ct-uuid',
                  'same-name-ct-uuid',
                ],
                'createdAt': tSame.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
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
      final samePreview = await dataService.previewPackage(
        sameTimePkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(samePreview, isNotNull);
      expect(samePreview!.changedTagCount, 0);
      expect(samePreview.changedAreaCount, 0);
      expect(samePreview.metadataChangeCountByMap['mirage'] ?? 0, 0);

      final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
      final collector = PackageConflictCollector(isar, builder);
      final tagBundle = await collector.collectTagConflicts(
        samePreview,
        const {'r51-5-g-same'},
        mode: ImportPackageMode.lanSync,
      );
      expect(tagBundle.tagConflicts, isEmpty);
      expect(
        tagBundle.localTagByUuid[scopedTagUuidKey('Mirage', tRole.tagUuid)]?.id,
        tRole.id,
      );
      expect(
        tagBundle
            .localTagByUuid[scopedTagUuidKey('Mirage', allRole.tagUuid)]?.id,
        allRole.id,
      );
      expect(
        tagBundle.localTagByUuid[scopedTagUuidKey('Mirage', 'alias-ct-uuid')]
            ?.id,
        ctRole.id,
      );
      expect(
        tagBundle
            .localTagByUuid[scopedTagUuidKey('Mirage', 'same-name-ct-uuid')]
            ?.id,
        ctRole.id,
      );

      final areaConflicts = await collector.collectAreaConflicts(
        samePreview,
        const {'r51-5-g-same'},
        tagResolutions: {
          scopedTagUuidKey('Mirage', allRole.tagUuid):
              ImportTagConflictResolution.shared,
        },
        mode: ImportPackageMode.lanSync,
      );
      expect(areaConflicts, isEmpty);

      // 更新时间戳的同 UUID 篡改与异 UUID 别名复用同样不虚增预览计数且不新建冗余标签
      final newerPkgPath = p.join(tempDir.path, 'role_protect_newer.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_r51_5_newer'),
          zipPath: newerPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': tRole.tagUuid,
                'mapName': 'Mirage',
                'name': 'CT方',
                'dimension': TagDimension.role,
                'colorValue': 0xFFFF0000,
                'isSystem': true,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
              {
                'tagUuid': allRole.tagUuid,
                'mapName': 'Mirage',
                'name': '被篡改通用区域',
                'dimension': TagDimension.area,
                'colorValue': 0xFF00FF00,
                'isSystem': false,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'newer-alias-ct',
                'mapName': 'Mirage',
                'name': 'CT',
                'dimension': TagDimension.role,
                'colorValue': 0xFF123456,
                'isSystem': true,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': allRole.tagUuid,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': '被篡改通用区域',
                'colorValue': 0xFF00FF00,
                'strokes': areaStrokes,
                'createdAt': tNew.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r51-5-g-newer',
                'title': '新时间戳角色保护测试道具',
                'type': GrenadeType.flash,
                'team': TeamType.ct,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'tagUuids': ['newer-alias-ct'],
                'createdAt': tNew.millisecondsSinceEpoch,
                'updatedAt': tNew.millisecondsSinceEpoch,
                'steps': const [],
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final newerPreview = await dataService.previewPackage(
        newerPkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(newerPreview, isNotNull);
      expect(newerPreview!.changedTagCount, 0);
      expect(newerPreview.changedAreaCount, 0);
      expect(newerPreview.metadataChangeCountByMap['mirage'] ?? 0, 0);

      final newerBundle = await collector.collectTagConflicts(
        newerPreview,
        const {'r51-5-g-newer'},
        mode: ImportPackageMode.lanSync,
      );
      expect(newerBundle.tagConflicts, isEmpty);
      expect(
        newerBundle
            .localTagByUuid[scopedTagUuidKey('Mirage', 'newer-alias-ct')]?.id,
        ctRole.id,
      );

      await dataService.importFromPreview(
        newerPreview,
        const {'r51-5-g-newer'},
        mode: ImportPackageMode.lanSync,
      );
      final afterTags = await isar.tags.filter().mapIdEqualTo(map.id).findAll();
      expect(afterTags.where(isRoleTeamTag).length, roleTags.length);
      expect((await isar.tags.get(tRole.id))!.name, 'T方');
      expect((await isar.tags.get(allRole.id))!.dimension, TagDimension.role);
      final imported = await isar.grenades
          .filter()
          .uniqueIdEqualTo('r51-5-g-newer')
          .findFirst();
      final importedLinks = await isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(imported!.id)
          .findAll();
      expect(importedLinks.map((e) => e.tagId).toList(), [ctRole.id]);
    });
  });

  group('R52-4 归档大小写唯一回退与预览页面校验回归', () {
    test('findArchiveFileByNameOrBasename 与 resolvePackageArchiveFileKey 行为一致',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_r52_4_codec_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final upperBytes = [1, 2, 3, 4];
      final lowerBytes = [5, 6, 7, 8];
      final uniqueBytes = [9, 10, 11, 12];

      final zipPath = p.join(tempDir.path, 'r52_4_codec.cs2pkg');
      final encoder = ZipFileEncoder();
      encoder.create(zipPath);
      encoder.addArchiveFile(ArchiveFile.bytes('a/Img.png', upperBytes));
      encoder.addArchiveFile(ArchiveFile.bytes('b/img.png', lowerBytes));
      encoder.addArchiveFile(ArchiveFile.bytes('c/Unique.PNG', uniqueBytes));
      encoder.addArchiveFile(
        ArchiveFile.string(
          packageDataFileName,
          jsonEncode({'schemaVersion': exportSchemaVersion}),
        ),
      );
      await encoder.close();

      const candidateKeys = {'a/Img.png', 'b/img.png', 'c/Unique.PNG'};
      await withOpenedCs2PackageArchive(zipPath, (archive) async {
        expect(archive, isNotNull);
        final a = archive!;

        expect(
          findArchiveFileByNameOrBasename(a, 'a/Img.png')?.name,
          resolvePackageArchiveFileKey('a/Img.png', candidateKeys),
        );
        expect(
          findArchiveFileByNameOrBasename(a, 'b/img.png')?.name,
          resolvePackageArchiveFileKey('b/img.png', candidateKeys),
        );
        expect(
          findArchiveFileByNameOrBasename(a, 'Img.png')?.name,
          resolvePackageArchiveFileKey('Img.png', candidateKeys),
        );
        expect(
          findArchiveFileByNameOrBasename(a, 'img.png')?.name,
          resolvePackageArchiveFileKey('img.png', candidateKeys),
        );
        // 同包大小写混用冲突时必须拒绝回退并返回 null，绝不随机命中首条
        expect(resolvePackageArchiveFileKey('IMG.PNG', candidateKeys), isNull);
        expect(findArchiveFileByNameOrBasename(a, 'IMG.PNG'), isNull);
        expect(findArchiveFileByNameOrBasename(a, 'a/IMG.PNG'), isNull);

        expect(
          findArchiveFileByNameOrBasename(a, 'unique.png')?.name,
          resolvePackageArchiveFileKey('unique.png', candidateKeys),
        );
        expect(
          findArchiveFileByNameOrBasename(a, 'media/unique.png')?.name,
          resolvePackageArchiveFileKey('media/unique.png', candidateKeys),
        );
        expect(
          findArchiveFileByNameOrBasename(a, 'media/unique.png')?.content,
          equals(uniqueBytes),
        );
      });

      expect(
        await readPackageMediaBytesFromArchive(
          packageFilePath: zipPath,
          packageMediaPath: 'IMG.PNG',
        ),
        isNull,
      );
      expect(
        await readPackageMediaBytesFromArchive(
          packageFilePath: zipPath,
          packageMediaPath: 'media/unique.png',
        ),
        equals(uniqueBytes),
      );
      expect(
        await readPackageMediaBytesFromArchive(
          packageFilePath: zipPath,
          packageMediaPath: 'b/img.png',
        ),
        equals(lowerBytes),
      );
    });

    testWidgets(
        'GrenadePreviewScreen 唯一大小写偏移命中并严格校验哈希与尺寸，冲突时拒绝串用',
        (tester) async {
      tester.view.physicalSize = const Size(1000, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late File pkgFile;
      late List<int> pngBytesA;
      late List<int> pngBytesB;
      late List<int> pngBytesUnique;
      late List<int> pngBytesMem;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r52_4_preview_');
        pngBytesA = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
        );
        pngBytesB = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
        );
        pngBytesUnique = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
        );
        pngBytesMem = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEElEQVR42mNk+M+ABzDgAAAz5wP/n9y2/AAAAABJRU5ErkJggg==',
        );

        pkgFile = File(p.join(tempDir.path, 'r52_4_preview.cs2pkg'));
        final encoder = ZipFileEncoder();
        encoder.create(pkgFile.path);
        encoder.addArchiveFile(ArchiveFile.bytes('a/Img.png', pngBytesA));
        encoder.addArchiveFile(ArchiveFile.bytes('b/img.png', pngBytesB));
        encoder.addArchiveFile(
          ArchiveFile.bytes('c/Unique.PNG', pngBytesUnique),
        );
        encoder.addArchiveFile(
          ArchiveFile.string(
            packageDataFileName,
            jsonEncode({'schemaVersion': exportSchemaVersion}),
          ),
        );
        await encoder.close();
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final hashes = {
        'a/Img.png': sha256BytesHex(pngBytesA),
        'b/img.png': sha256BytesHex(pngBytesB),
        'c/Unique.PNG': sha256BytesHex(pngBytesUnique),
        'Clip.MP4': 'hash-clip',
      };
      final sizes = {
        'a/Img.png': pngBytesA.length,
        'b/img.png': pngBytesB.length,
        'c/Unique.PNG': pngBytesUnique.length,
        'Clip.MP4': 1024,
      };

      Future<void> pumpPreview({
        required GrenadePreviewItem item,
        required Map<String, String> fileHashes,
        required Map<String, int> fileSizes,
        Map<String, List<int>> memoryImages = const {},
      }) async {
        await tester.pumpWidget(
          MaterialApp(
            home: GrenadePreviewScreen(
              grenade: item,
              memoryImages: memoryImages,
              packageFilePath: pkgFile.path,
              packageFileHashes: fileHashes,
              packageFileSizes: fileSizes,
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (find.byType(CircularProgressIndicator).evaluate().isEmpty) {
            break;
          }
        }
      }

      GrenadePreviewItem buildItem(List<Map<String, dynamic>> medias) {
        return GrenadePreviewItem(
          uniqueId: 'r52-4-preview',
          title: 'R52-4 预览校验',
          type: GrenadeType.smoke,
          mapName: 'Mirage',
          layerName: 'Default',
          status: ImportStatus.newItem,
          updatedAt: DateTime(2026, 12, 1),
          rawData: {
            'steps': [
              {
                'index': 0,
                'title': '媒体步骤',
                'description': '检验大小写查询',
                'medias': medias,
              },
            ],
          },
        );
      }

      // 单一大小写偏移条目通过唯一回退正常加载图片、内存图与视频占位
      await pumpPreview(
        item: buildItem([
          {'sortOrder': 0, 'path': 'media/unique.png', 'type': MediaType.image},
          {'sortOrder': 1, 'path': 'media/mem.png', 'type': MediaType.image},
          {'sortOrder': 2, 'path': 'media/clip.mp4', 'type': MediaType.video},
        ]),
        fileHashes: hashes,
        fileSizes: sizes,
        memoryImages: {'Mem.PNG': pngBytesMem},
      );
      expect(tester.takeException(), isNull);
      expect(find.text('无法加载媒体'), findsNothing);
      expect(find.text('视频预览（导入后可播放）'), findsOneWidget);
      final loadedImages = tester.widgetList<Image>(find.byType(Image)).toList();
      expect(loadedImages, hasLength(2));
      expect((loadedImages[0].image as MemoryImage).bytes, equals(pngBytesUnique));
      expect((loadedImages[1].image as MemoryImage).bytes, equals(pngBytesMem));

      // 篡改唯一大小写偏移条目的期望 SHA256 时，不得因大小写不同而跳过校验
      await pumpPreview(
        item: buildItem([
          {'sortOrder': 0, 'path': 'media/unique.png', 'type': MediaType.image},
        ]),
        fileHashes: {...hashes, 'c/Unique.PNG': 'bad-sha256'},
        fileSizes: sizes,
      );
      expect(find.byType(Image), findsNothing);
      expect(find.text('无法加载媒体'), findsOneWidget);

      // 同包异大小写冲突时查询 IMG.PNG 与 CLIP.MP4 均拒绝串用
      await pumpPreview(
        item: buildItem([
          {'sortOrder': 0, 'path': 'IMG.PNG', 'type': MediaType.image},
          {'sortOrder': 1, 'path': 'MEM_DUP.PNG', 'type': MediaType.image},
          {'sortOrder': 2, 'path': 'DUP.MP4', 'type': MediaType.video},
        ]),
        fileHashes: {
          ...hashes,
          'a/Dup.mp4': 'h-a',
          'b/dup.mp4': 'h-b',
        },
        fileSizes: {
          ...sizes,
          'a/Dup.mp4': 100,
          'b/dup.mp4': 200,
        },
        memoryImages: {
          'a/Mem_Dup.png': pngBytesA,
          'b/mem_dup.png': pngBytesB,
        },
      );
      expect(find.byType(Image), findsNothing);
      expect(find.text('视频预览（导入后可播放）'), findsNothing);
      expect(find.text('无法加载媒体'), findsNWidgets(3));

      // 精确路径查询冲突组中各自条目可精准命中对应内容
      await pumpPreview(
        item: buildItem([
          {'sortOrder': 0, 'path': 'a/Img.png', 'type': MediaType.image},
          {'sortOrder': 1, 'path': 'b/img.png', 'type': MediaType.image},
        ]),
        fileHashes: hashes,
        fileSizes: sizes,
      );
      expect(find.text('无法加载媒体'), findsNothing);
      final exactImages = tester.widgetList<Image>(find.byType(Image)).toList();
      expect(exactImages, hasLength(2));
      expect((exactImages[0].image as MemoryImage).bytes, equals(pngBytesA));
      expect((exactImages[1].image as MemoryImage).bytes, equals(pngBytesB));
    });
  });

  group('R53-E2 归档POSIX归一化查找与末段点拒识回归', () {
    test('findArchiveFileByNameOrBasename与readPackageMediaBytesFromArchive对齐归一化路径',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_r53_e2_codec_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final rootBytes = [1, 1, 1];
      final dir1Bytes = [2, 2, 2];
      final dir2Bytes = [3, 3, 3];
      final uniqueDirBytes = [4, 4, 4];

      final zipPath = p.join(tempDir.path, 'r53_e2_codec.cs2pkg');
      final encoder = ZipFileEncoder();
      encoder.create(zipPath);
      encoder.addArchiveFile(ArchiveFile.bytes('smoke.png', rootBytes));
      encoder.addArchiveFile(ArchiveFile.bytes('dir1/smoke.png', dir1Bytes));
      encoder.addArchiveFile(ArchiveFile.bytes('dir2/smoke.png', dir2Bytes));
      encoder.addArchiveFile(
        ArchiveFile.bytes('c/Unique_Dir.PNG', uniqueDirBytes),
      );
      encoder.addArchiveFile(
        ArchiveFile.string(
          packageDataFileName,
          jsonEncode({'schemaVersion': exportSchemaVersion}),
        ),
      );
      await encoder.close();

      const candidateKeys = {
        'smoke.png',
        'dir1/smoke.png',
        'dir2/smoke.png',
        'c/Unique_Dir.PNG',
      };
      await withOpenedCs2PackageArchive(zipPath, (archive) async {
        expect(archive, isNotNull);
        final a = archive!;

        for (final query in const [
          './dir2/smoke.png',
          r'dir2\smoke.png',
          './dir2//./smoke.png',
        ]) {
          final matched = findArchiveFileByNameOrBasename(a, query);
          expect(matched?.name, 'dir2/smoke.png');
          expect(matched?.content, equals(dir2Bytes));
          expect(resolvePackageArchiveFileKey(query, candidateKeys), 'dir2/smoke.png');
        }

        expect(
          findArchiveFileByNameOrBasename(a, './c/unique_dir.png')?.name,
          'c/Unique_Dir.PNG',
        );
        expect(
          resolvePackageArchiveFileKey(r'c\unique_dir.png', candidateKeys),
          'c/Unique_Dir.PNG',
        );
        expect(findArchiveFileByNameOrBasename(a, './'), isNull);
        expect(findArchiveFileByNameOrBasename(a, 'dir/.'), isNull);
        expect(resolvePackageArchiveFileKey('./', candidateKeys), isNull);
        expect(resolvePackageArchiveFileKey('dir/.', candidateKeys), isNull);
      });

      expect(
        await readPackageMediaBytesFromArchive(
          packageFilePath: zipPath,
          packageMediaPath: './dir2/smoke.png',
        ),
        equals(dir2Bytes),
      );
      expect(
        await readPackageMediaBytesFromArchive(
          packageFilePath: zipPath,
          packageMediaPath: r'dir2\smoke.png',
        ),
        equals(dir2Bytes),
      );
      expect(
        await readPackageMediaBytesFromArchive(
          packageFilePath: zipPath,
          packageMediaPath: 'dir/.',
        ),
        isNull,
      );
    });
  });

  group('R54 语义标签归一化对齐与归档相对路径解析回归', () {
    test(
        'R54-A1: semanticTagKey 与包预览语义键对齐 TagUuidService.normalizeName 且识别 semanticMatch 不建双标签',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_r54_a1_');
      final isar = await _openTestIsar(tempDir, 'r54_a1');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final t100 = DateTime(2026, 12, 1, 10);
      final t200 = DateTime(2026, 12, 1, 11);
      final (map, layer) = await _createMapWithDefaultLayer(isar, 'Mirage');
      final tagA = Tag(
        tagUuid: 'local-a-uuid',
        name: 'A点',
        colorValue: 0xFF4CAF50,
        dimension: TagDimension.area,
        mapId: map.id,
        updated: t100,
      );
      final tagB = Tag(
        tagUuid: 'local-b-uuid',
        name: 'B 点',
        colorValue: 0xFF2196F3,
        dimension: TagDimension.area,
        mapId: map.id,
        updated: t100,
      );
      final tagAuto = Tag(
        tagUuid: 'local-c-uuid',
        name: 'C 点',
        colorValue: 0xFFFF9800,
        dimension: TagDimension.area,
        mapId: map.id,
        updated: t100,
      );
      await isar.writeTxn(() async {
        await isar.tags.putAll([tagA, tagB, tagAuto]);
      });

      expect(
        semanticTagKey(map.id, TagDimension.area, 'Ａ点'),
        semanticTagKey(map.id, TagDimension.area, 'A点'),
      );
      expect(
        semanticTagKey(map.id, TagDimension.area, 'Ｂ　　点'),
        semanticTagKey(map.id, TagDimension.area, 'B 点'),
      );

      final conflictPkgPath = p.join(tempDir.path, 'r54_a1_conflict.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_conflict'),
          zipPath: conflictPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'tags': [
              {
                'tagUuid': 'remote-a-uuid',
                'mapName': 'Mirage',
                'name': 'Ａ点',
                'dimension': TagDimension.area,
                'colorValue': 0xFF4CAF50,
                'isSystem': false,
                'updatedAt': t100.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'remote-b-uuid',
                'mapName': 'Mirage',
                'name': 'B　　点',
                'dimension': TagDimension.area,
                'colorValue': 0xFF2196F3,
                'isSystem': false,
                'updatedAt': t100.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'remote-c-uuid',
                'mapName': 'Mirage',
                'name': 'Ｃ  点',
                'dimension': TagDimension.area,
                'colorValue': 0xFFFF9800,
                'isSystem': false,
                'updatedAt': t200.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'remote-a-uuid',
                'mapName': 'Mirage',
                'layerName': 'Default',
                'name': 'Ａ点',
                'colorValue': 0xFF4CAF50,
                'strokes': '[{"points":[{"x":0.1,"y":0.1}]}]',
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t100.millisecondsSinceEpoch,
              },
            ],
            'grenades': [
              {
                'uniqueId': 'r54-g1',
                'title': '语义对齐烟',
                'type': GrenadeType.smoke,
                'team': TeamType.t,
                'mapName': 'Mirage',
                'layerName': 'Default',
                'x': 0.5,
                'y': 0.5,
                'tagUuids': ['remote-a-uuid', 'remote-b-uuid', 'remote-c-uuid'],
                'createdAt': t200.millisecondsSinceEpoch,
                'updatedAt': t200.millisecondsSinceEpoch,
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
        conflictPkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(preview, isNotNull);
      expect(preview!.changedTagCount, 3);
      expect(preview.changedAreaCount, 1);

      final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
      final collector = PackageConflictCollector(isar, builder);
      final tagConflicts = await collector.collectTagConflicts(
        preview,
        const {'r54-g1'},
      );
      expect(tagConflicts.tagConflicts, hasLength(2));
      expect(
        tagConflicts.tagConflicts.every(
          (c) => c.type == TagConflictType.semanticMatch,
        ),
        isTrue,
      );

      await dataService.importFromPreview(
        preview,
        const {'r54-g1'},
        mode: ImportPackageMode.lanSync,
        tagResolutions: {
          scopedTagUuidKey('Mirage', 'remote-a-uuid'):
              ImportTagConflictResolution.shared,
          scopedTagUuidKey('Mirage', 'remote-b-uuid'):
              ImportTagConflictResolution.local,
        },
      );

      final allTags =
          await isar.tags.filter().mapIdEqualTo(map.id).findAll();
      expect(allTags, hasLength(3));
      expect((await isar.tags.get(tagA.id))?.tagUuid, 'remote-a-uuid');
      expect((await isar.tags.get(tagB.id))?.tagUuid, 'local-b-uuid');
      expect((await isar.tags.get(tagAuto.id))?.tagUuid, 'remote-c-uuid');
      expect((await isar.tags.get(tagAuto.id))?.name, 'Ｃ  点');
      expect(await isar.mapAreas.filter().mapIdEqualTo(map.id).count(), 1);
      final savedGrenade = await isar.grenades
          .filter()
          .uniqueIdEqualTo('r54-g1')
          .findFirst();
      expect(savedGrenade, isNotNull);
      expect(layer.id, greaterThan(0));

      // 验证待建自定义地图在预览阶段对 creatableTagsByMapAndSemantic 的归一化回退
      final newMapPkgPath = p.join(tempDir.path, 'r54_a1_new_map.cs2pkg');
      await packageFilesInIsolate(
        PackageParams(
          exportDirPath: p.join(tempDir.path, 'stage_new_map'),
          zipPath: newMapPkgPath,
          jsonData: jsonEncode({
            'schemaVersion': lanSyncSchemaVersion,
            'packageType': packageTypeLanSync,
            'maps': [
              {
                'mapName': 'R54NewMap',
                'backgroundPath': '',
                'iconPath': '',
                'layers': [
                  {'name': 'Default', 'assetPath': '', 'sortOrder': 0},
                ],
              },
            ],
            'tags': [
              {
                'tagUuid': 'newmap-tag-a',
                'mapName': 'R54NewMap',
                'name': 'Ａ点',
                'dimension': TagDimension.area,
                'colorValue': 0xFF4CAF50,
                'isSystem': false,
                'updatedAt': t100.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'newmap-tag-b',
                'mapName': 'R54NewMap',
                'name': 'B　　点',
                'dimension': TagDimension.area,
                'colorValue': 0xFF2196F3,
                'isSystem': false,
                'updatedAt': t100.millisecondsSinceEpoch,
              },
            ],
            'areas': [
              {
                'tagUuid': 'orphan-area-uuid-a',
                'mapName': 'R54NewMap',
                'layerName': 'Default',
                'name': 'A点',
                'colorValue': 0xFF4CAF50,
                'strokes': '[{"points":[{"x":0.2,"y":0.2}]}]',
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t100.millisecondsSinceEpoch,
              },
              {
                'tagUuid': 'orphan-area-uuid-b',
                'mapName': 'R54NewMap',
                'layerName': 'Default',
                'name': 'B 点',
                'colorValue': 0xFF2196F3,
                'strokes': '[{"points":[{"x":0.3,"y":0.3}]}]',
                'createdAt': t100.millisecondsSinceEpoch,
                'updatedAt': t100.millisecondsSinceEpoch,
              },
            ],
          }),
          filesToCopy: const [],
          schemaVersion: lanSyncSchemaVersion,
          packageType: packageTypeLanSync,
        ),
      );

      final newMapPreview = await dataService.previewPackage(
        newMapPkgPath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      expect(newMapPreview, isNotNull);
      expect(newMapPreview!.changedAreaCount, 2);
    });

    test(
        'R54-A2: previewPackage 按归一化相对路径建索引并修复 resolveMapAssetPath 同名短路且保留重复与大小写契约',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_r54_a2_');
      final isar = await _openTestIsar(tempDir, 'r54_a2');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final dataService = DataService(isar);
      final rootBytes = const [1, 1, 1];
      final dir1Bytes = const [2, 2, 2];
      final dir2Bytes = const [3, 3, 3];
      final mediaBytes = const [4, 4, 4];

      final dataJsonMap = {
        'schemaVersion': exportSchemaVersion,
        'packageType': packageTypeExport,
        'maps': [
          {
            'mapName': 'R54DirMap',
            'backgroundPath': './dir2/smoke.png',
            'iconPath': r'dir1\smoke.png',
            'layers': [
              {
                'name': 'Default',
                'assetPath': './media/a.png',
                'sortOrder': 0,
              },
            ],
          },
          {
            'mapName': 'R54CaseCollisionMap',
            'backgroundPath': 'a/IMG.PNG',
            'iconPath': '',
            'layers': [
              {'name': 'Default', 'assetPath': '', 'sortOrder': 0},
            ],
          },
        ],
        'grenades': const [],
      };
      final dataBytes = utf8.encode(jsonEncode(dataJsonMap));
      final imgUpperBytes = const [5, 5, 5];
      final imgLowerBytes = const [6, 6, 6];
      final createdAtMs = DateTime.now().millisecondsSinceEpoch;
      final manifestFiles = [
        {
          'path': packageDataFileName,
          'kind': 'data',
          'sizeBytes': dataBytes.length,
          'sha256': sha256BytesHex(dataBytes),
        },
        {
          'path': 'smoke.png',
          'kind': 'media',
          'sizeBytes': rootBytes.length,
          'sha256': sha256BytesHex(rootBytes),
        },
        {
          'path': 'dir1/smoke.png',
          'kind': 'media',
          'sizeBytes': dir1Bytes.length,
          'sha256': sha256BytesHex(dir1Bytes),
        },
        {
          'path': 'dir2/smoke.png',
          'kind': 'media',
          'sizeBytes': dir2Bytes.length,
          'sha256': sha256BytesHex(dir2Bytes),
        },
        {
          'path': 'media/a.png',
          'kind': 'media',
          'sizeBytes': mediaBytes.length,
          'sha256': sha256BytesHex(mediaBytes),
        },
        {
          'path': 'a/Img.png',
          'kind': 'media',
          'sizeBytes': imgUpperBytes.length,
          'sha256': sha256BytesHex(imgUpperBytes),
        },
        {
          'path': 'b/img.png',
          'kind': 'media',
          'sizeBytes': imgLowerBytes.length,
          'sha256': sha256BytesHex(imgLowerBytes),
        },
      ]..sort(
          (a, b) => (a['path'] as String).compareTo(b['path'] as String),
        );
      final manifest = PackageManifestData(
        manifestVersion: packageManifestVersion,
        schemaVersion: exportSchemaVersion,
        packageType: packageTypeExport,
        createdAt: createdAtMs,
        files: manifestFiles
            .map((e) => PackageManifestFileEntry.fromJson(e))
            .toList(growable: false),
        contentHmac: computePackageContentHmac(
          schemaVersion: exportSchemaVersion,
          packageType: packageTypeExport,
          createdAtMs: createdAtMs,
          files: manifestFiles,
        ),
      );
      final trustedPkgPath = p.join(tempDir.path, 'r54_a2_trusted.cs2pkg');
      final trustedEncoder = ZipFileEncoder();
      trustedEncoder.create(trustedPkgPath);
      trustedEncoder.addArchiveFile(
        ArchiveFile.bytes(packageDataFileName, dataBytes),
      );
      trustedEncoder.addArchiveFile(
        ArchiveFile.string(
          packageManifestFileName,
          jsonEncode(canonicalizePackageJsonValue(manifest.toJson())),
        ),
      );
      trustedEncoder.addArchiveFile(ArchiveFile.bytes('smoke.png', rootBytes));
      trustedEncoder.addArchiveFile(
        ArchiveFile.bytes('dir1/smoke.png', dir1Bytes),
      );
      trustedEncoder.addArchiveFile(
        ArchiveFile.bytes('dir2/smoke.png', dir2Bytes),
      );
      trustedEncoder.addArchiveFile(
        ArchiveFile.bytes('media/a.png', mediaBytes),
      );
      trustedEncoder.addArchiveFile(
        ArchiveFile.bytes('a/Img.png', imgUpperBytes),
      );
      trustedEncoder.addArchiveFile(
        ArchiveFile.bytes('b/img.png', imgLowerBytes),
      );
      await trustedEncoder.close();

      final trustedPreview = await dataService.previewPackage(
        trustedPkgPath,
        requireTrustedPackage: true,
      );
      expect(trustedPreview, isNotNull);
      expect(trustedPreview!.isTrustedPackage, isTrue);
      expect(
        trustedPreview.availablePackageFiles,
        equals({
          'smoke.png',
          'dir1/smoke.png',
          'dir2/smoke.png',
          'media/a.png',
          'a/Img.png',
          'b/img.png',
        }),
      );
      final dirMap = trustedPreview.maps.firstWhere(
        (m) => m.mapName == 'R54DirMap',
      );
      expect(dirMap.backgroundPath, 'dir2/smoke.png');
      expect(dirMap.iconPath, 'dir1/smoke.png');
      expect(dirMap.layers.single.assetPath, 'media/a.png');

      // 同包 a/Img.png + b/img.png 下查询 a/IMG.PNG 不串用
      final collisionMap = trustedPreview.maps.firstWhere(
        (m) => m.mapName == 'R54CaseCollisionMap',
      );
      expect(
        resolvePackageArchiveFileKey(
          collisionMap.backgroundPath,
          trustedPreview.availablePackageFiles,
        ),
        isNull,
      );

      // legacy 包保留子目录上下文且不误把子目录 manifest.json 当成根目录包清单
      final legacyPkgPath = p.join(tempDir.path, 'r54_a2_legacy.cs2pkg');
      final legacyEncoder = ZipFileEncoder();
      legacyEncoder.create(legacyPkgPath);
      legacyEncoder.addArchiveFile(
        ArchiveFile.bytes(packageDataFileName, dataBytes),
      );
      legacyEncoder.addArchiveFile(
        ArchiveFile.bytes('dir1/smoke.png', dir1Bytes),
      );
      legacyEncoder.addArchiveFile(
        ArchiveFile.bytes('dir2/smoke.png', dir2Bytes),
      );
      legacyEncoder.addArchiveFile(
        ArchiveFile.string('media/manifest.json', '{}'),
      );
      await legacyEncoder.close();

      final legacyPreview = await dataService.previewPackage(legacyPkgPath);
      expect(legacyPreview, isNotNull);
      expect(legacyPreview!.isLegacyPackage, isTrue);
      expect(
        legacyPreview.availablePackageFiles,
        equals({'dir1/smoke.png', 'dir2/smoke.png', 'media/manifest.json'}),
      );
      final legacyDirMap = legacyPreview.maps.firstWhere(
        (m) => m.mapName == 'R54DirMap',
      );
      expect(legacyDirMap.backgroundPath, 'dir2/smoke.png');
      expect(legacyDirMap.iconPath, 'dir1/smoke.png');

      // 同一归一化相对路径重复（./dir1/dup.png 与 dir1/dup.png）必须拒包
      final dupPathPkg = p.join(tempDir.path, 'r54_a2_dup_norm.cs2pkg');
      final dupEncoder = ZipFileEncoder();
      dupEncoder.create(dupPathPkg);
      dupEncoder.addArchiveFile(
        ArchiveFile.bytes(packageDataFileName, dataBytes),
      );
      dupEncoder.addArchiveFile(
        ArchiveFile.bytes('./dir1/dup.png', dir1Bytes),
      );
      dupEncoder.addArchiveFile(
        ArchiveFile.bytes('dir1/dup.png', dir2Bytes),
      );
      await dupEncoder.close();

      expect(await dataService.previewPackage(dupPathPkg), isNull);
    });
  });
}

class _PkgOverlaySpy extends OverlayIpcServer {
  final List<String> recordedCommands = [];

  _PkgOverlaySpy(Isar isar)
      : super(isar: isar, settingsService: SettingsService());

  @override
  void sendCommand(String command, [Map<String, dynamic>? args]) {
    recordedCommands.add(command);
  }
}
