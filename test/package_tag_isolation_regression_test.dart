import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/services/data/data_package_models.dart';
import 'package:grenade_helper/services/data/lan_sync_package_builder.dart';
import 'package:grenade_helper/services/data/package_conflict_collector.dart';
import 'package:grenade_helper/services/data/package_export_engine.dart';
import 'package:grenade_helper/services/data/package_import_entity_upserter.dart';
import 'package:grenade_helper/services/data/package_sync_helpers.dart';
import 'package:grenade_helper/services/data_service.dart';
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
}
