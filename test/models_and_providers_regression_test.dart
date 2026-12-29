import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/cloud_package.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/overlay_snapshot.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/map/map_providers.dart';
import 'package:grenade_helper/services/overlay_state_service.dart';
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/widgets/path_image_provider.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;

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

/// 等待监听中的异步 Provider 产出满足条件的非加载态数据
Future<List<Grenade>> _waitForFilteredData(
  ProviderContainer container,
  int layerId,
  bool Function(List<Grenade>) predicate,
) async {
  final completer = Completer<List<Grenade>>();
  late final ProviderSubscription<AsyncValue<List<Grenade>>> sub;
  sub = container.listen<AsyncValue<List<Grenade>>>(
    filteredGrenadesProvider(layerId),
    (_, next) {
      next.whenData((list) {
        if (!completer.isCompleted && predicate(list)) {
          completer.complete(list);
        }
      });
    },
    fireImmediately: true,
  );
  try {
    return await completer.future.timeout(const Duration(seconds: 5));
  } finally {
    sub.close();
  }
}

void main() {
  setUpAll(() async {
    await _initIsarCoreForTest();
  });

  group('Providers baseline & intToThemeMode', () {
    test('intToThemeMode maps persisted integers consistently', () {
      expect(intToThemeMode(1), ThemeMode.light);
      expect(intToThemeMode(2), ThemeMode.dark);
      expect(intToThemeMode(0), ThemeMode.system);
      expect(intToThemeMode(-1), ThemeMode.system);
      expect(intToThemeMode(99), ThemeMode.system);
    });

    test('global providers expose expected initial values', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      expect(container.read(themeModeProvider), 2);
      expect(container.read(teamFilterProvider), TeamType.all);
      expect(container.read(onlyFavoritesProvider), isFalse);
      expect(
        container.read(typeFilterProvider),
        equals(<int>{
          GrenadeType.smoke,
          GrenadeType.flash,
          GrenadeType.molotov,
          GrenadeType.he,
          GrenadeType.wallbang,
        }),
      );
      expect(container.read(showSpawnPointsProvider), isFalse);
      expect(container.read(showCasualSpawnPointsProvider), isFalse);
      expect(container.read(showHostagePointsProvider), isFalse);
      expect(container.read(mapLineColorProvider), 0xFFE040FB);
      expect(container.read(mapLineOpacityProvider), 0.6);
      expect(container.read(impactAreaOpacityProvider), 0.4);
    });
  });

  group('TagDimension & model constants', () {
    test('constant values remain unchanged', () {
      expect(GrenadeType.smoke, 0);
      expect(GrenadeType.flash, 1);
      expect(GrenadeType.molotov, 2);
      expect(GrenadeType.he, 3);
      expect(GrenadeType.wallbang, 4);

      expect(TeamType.all, 0);
      expect(TeamType.ct, 1);
      expect(TeamType.t, 2);
      expect(TeamType.onlyAll, 3);

      expect(MediaType.image, 0);
      expect(MediaType.video, 1);

      expect(TagDimension.role, 0);
      expect(TagDimension.area, 1);
      expect(TagDimension.phase, 2);
      expect(TagDimension.spawn, 3);
      expect(TagDimension.purpose, 4);
      expect(TagDimension.custom, 99);
    });

    test('TagDimension custom names override and reset cleanly', () {
      final saved = TagDimension.getCustomNames();
      addTearDown(() => TagDimension.loadFromMap(saved));

      TagDimension.loadFromMap(const {});
      expect(TagDimension.getName(TagDimension.role), '角色');
      expect(TagDimension.getName(TagDimension.area), '区域');
      expect(TagDimension.getName(TagDimension.phase), '阶段');
      expect(TagDimension.getName(TagDimension.spawn), '身位');
      expect(TagDimension.getName(TagDimension.purpose), '目的');
      expect(TagDimension.getName(TagDimension.custom), '自定义');
      expect(TagDimension.getName(12345), '未知');

      TagDimension.setName(TagDimension.phase, '  进点时机  ');
      expect(TagDimension.getName(TagDimension.phase), '进点时机');

      final snapshot = TagDimension.getCustomNames();
      snapshot[TagDimension.area] = '不应污染内部状态';
      expect(TagDimension.getName(TagDimension.area), '区域');

      TagDimension.setName(TagDimension.phase, '   ');
      expect(TagDimension.getName(TagDimension.phase), '阶段');
    });
  });

  group('OverlaySnapshot serialization & Isar mapping', () {
    test('OverlayInitConfig round-trips through JSON cleanly', () {
      final config = OverlayInitConfig(
        x: 240.5,
        y: 120.25,
        sizeIndex: 2,
        opacity: 0.75,
        navSpeedLevel: 4,
        useLegacyIcons: true,
        hotkeys: {
          HotkeyAction.toggleOverlay: HotkeyConfig(
            key: LogicalKeyboardKey.keyG,
            modifiers: {LogicalKeyboardKey.alt},
          ),
          HotkeyAction.nextGrenade: HotkeyConfig(
            key: LogicalKeyboardKey.pageDown,
          ),
        },
        mapSnapshot: const OverlayMapSnapshot(
          mapId: 7,
          mapName: 'Mirage',
          layerId: 11,
          layerAssetPath: 'assets/maps/mirage.svg',
          grenades: [
            OverlayGrenadeItem(
              id: 101,
              title: 'VIP 烟',
              type: GrenadeType.smoke,
              xRatio: 0.42,
              yRatio: 0.63,
              steps: [
                OverlayStepItem(
                  stepIndex: 0,
                  title: '站位',
                  description: '贴紧垃圾桶',
                  medias: [
                    OverlayMediaItem(
                      localPath: 'media/step0.png',
                      type: MediaType.image,
                      sortOrder: 0,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      );

      final jsonMap = config.toJson();
      expect(
        jsonMap.keys,
        containsAll([
          'x',
          'y',
          'sizeIndex',
          'opacity',
          'navSpeedLevel',
          'useLegacyIcons',
          'hotkeys',
          'mapSnapshot',
        ]),
      );

      final encoded = jsonEncode(jsonMap);
      final decoded = OverlayInitConfig.fromJson(
        jsonDecode(encoded) as Map<String, dynamic>,
      );

      expect(decoded.x, 240.5);
      expect(decoded.y, 120.25);
      expect(decoded.sizeIndex, 2);
      expect(decoded.opacity, 0.75);
      expect(decoded.navSpeedLevel, 4);
      expect(decoded.useLegacyIcons, isTrue);
      expect(
        decoded.hotkeys[HotkeyAction.toggleOverlay]?.key,
        LogicalKeyboardKey.keyG,
      );
      expect(
        decoded.hotkeys[HotkeyAction.toggleOverlay]?.modifiers,
        contains(LogicalKeyboardKey.alt),
      );
      expect(
        decoded.hotkeys[HotkeyAction.nextGrenade]?.key,
        LogicalKeyboardKey.pageDown,
      );

      final snap = decoded.mapSnapshot!;
      expect(snap.mapId, 7);
      expect(snap.mapName, 'Mirage');
      expect(snap.layerId, 11);
      expect(snap.layerAssetPath, 'assets/maps/mirage.svg');
      expect(snap.grenades, hasLength(1));
      expect(snap.grenades.first.id, 101);
      expect(snap.grenades.first.title, 'VIP 烟');
      expect(snap.grenades.first.type, GrenadeType.smoke);
      expect(snap.grenades.first.xRatio, 0.42);
      expect(snap.grenades.first.yRatio, 0.63);
      expect(snap.grenades.first.steps.first.description, '贴紧垃圾桶');
      expect(
        snap.grenades.first.steps.first.medias.first.localPath,
        'media/step0.png',
      );
    });

    test('Overlay snapshot classes preserve JSON fallback defaults', () {
      final emptyConfig = OverlayInitConfig.fromJson(const {});
      expect(emptyConfig.x, 100.0);
      expect(emptyConfig.y, 100.0);
      expect(emptyConfig.sizeIndex, 1);
      expect(emptyConfig.opacity, 0.9);
      expect(emptyConfig.navSpeedLevel, 3);
      expect(emptyConfig.useLegacyIcons, isFalse);
      expect(emptyConfig.hotkeys, isEmpty);
      expect(emptyConfig.mapSnapshot, isNull);
      expect(OverlayInitConfig.decodeHotkeys(null), isEmpty);

      final minimalSnap =
          OverlayMapSnapshot.fromJson({'mapId': 1, 'layerId': 2});
      expect(minimalSnap.mapName, '');
      expect(minimalSnap.layerAssetPath, '');
      expect(minimalSnap.grenades, isEmpty);

      final minimalGrenade = OverlayGrenadeItem.fromJson({
        'id': 3,
        'xRatio': 0.1,
        'yRatio': 0.2,
      });
      expect(minimalGrenade.title, '');
      expect(minimalGrenade.type, GrenadeType.smoke);
      expect(minimalGrenade.steps, isEmpty);

      final minimalStep = OverlayStepItem.fromJson(const {});
      expect(minimalStep.stepIndex, 0);
      expect(minimalStep.title, '');
      expect(minimalStep.description, '');
      expect(minimalStep.medias, isEmpty);

      final minimalMedia = OverlayMediaItem.fromJson(const {});
      expect(minimalMedia.localPath, '');
      expect(minimalMedia.type, MediaType.image);
      expect(minimalMedia.sortOrder, 0);
    });

    test('OverlayMapSnapshot.fromIsar sorts steps and medias and locks lists',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_overlay_isar_');
      final isar = await _openTestIsar(tempDir, 'overlay_snapshot_test');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Inferno');
      final layer = MapLayer(
        name: 'Default',
        assetPath: 'assets/maps/inferno.svg',
        sortOrder: 0,
      );
      final grenade = Grenade(
        title: '棺材烟',
        type: GrenadeType.smoke,
        xRatio: 0.3,
        yRatio: 0.4,
      );
      final step2 = GrenadeStep(title: 'S2', description: '出手', stepIndex: 1);
      final step0 = GrenadeStep(title: 'S0', description: '站位', stepIndex: 0);
      final media1 = StepMedia(
        localPath: 'b.mp4',
        type: MediaType.video,
        sortOrder: 1,
      );
      final media0 = StepMedia(
        localPath: 'a.png',
        type: MediaType.image,
        sortOrder: 0,
      );

      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();

        await isar.grenades.put(grenade);
        grenade.layer.value = layer;
        await grenade.layer.save();

        await isar.grenadeSteps.putAll([step2, step0]);
        grenade.steps.addAll([step2, step0]);
        await grenade.steps.save();

        await isar.stepMedias.putAll([media1, media0]);
        step0.medias.addAll([media1, media0]);
        await step0.medias.save();
      });

      final snapshot = OverlayMapSnapshot.fromIsar(map, layer);
      expect(snapshot.mapId, map.id);
      expect(snapshot.layerId, layer.id);
      expect(snapshot.grenades, hasLength(1));

      final snapGrenade = snapshot.grenades.first;
      expect(snapGrenade.steps.map((s) => s.stepIndex).toList(), [0, 1]);
      expect(
        snapGrenade.steps.first.medias.map((m) => m.localPath).toList(),
        ['a.png', 'b.mp4'],
      );
      expect(
        () => (snapshot.grenades as List).clear(),
        throwsUnsupportedError,
      );
    });

    test('R53-A1 OverlayMapSnapshot.fromIsar 跳过非有限坐标脏道具且可安全 jsonEncode',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r53_overlay_isar_');
      final isar = await _openTestIsar(tempDir, 'r53_overlay_snapshot_test');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final map = GameMap(name: 'Mirage');
      final layer = MapLayer(
        name: 'Default',
        assetPath: 'assets/maps/mirage.svg',
        sortOrder: 0,
      );
      final validGrenade = Grenade(
        title: '合法烟',
        type: GrenadeType.smoke,
        xRatio: 0.4,
        yRatio: 0.6,
      );
      final nanX = Grenade(
        title: 'NaN X',
        type: GrenadeType.smoke,
        xRatio: double.nan,
        yRatio: 0.5,
      );
      final infY = Grenade(
        title: 'Inf Y',
        type: GrenadeType.flash,
        xRatio: 0.5,
        yRatio: double.infinity,
      );
      final negInfX = Grenade(
        title: 'NegInf X',
        type: GrenadeType.he,
        xRatio: double.negativeInfinity,
        yRatio: 0.2,
      );

      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
        await isar.grenades.putAll([validGrenade, nanX, infY, negInfX]);
        for (final g in [validGrenade, nanX, infY, negInfX]) {
          g.layer.value = layer;
          await g.layer.save();
        }
      });

      final snapshot = OverlayMapSnapshot.fromIsar(map, layer);
      expect(snapshot.grenades, hasLength(1));
      expect(snapshot.grenades.single.title, '合法烟');
      expect(() => jsonEncode(snapshot.toJson()), returnsNormally);
    });

    test('R53-A2 OverlaySnapshot 各模型 fromJson 容忍脏类型、数字字符串、非有限数并钳位/过滤', () {
      expect(OverlayInitConfig.decodeHotkeys(null), isEmpty);

      final config = OverlayInitConfig.fromJson({
        'x': '240.5',
        'y': double.nan,
        'sizeIndex': '99',
        'opacity': double.infinity,
        'navSpeedLevel': '-3',
        'useLegacyIcons': 'not-bool',
        'hotkeys': 'not-a-map',
        'mapSnapshot': {
          'mapId': '7',
          'mapName': 123,
          'layerId': double.nan,
          'layerAssetPath': null,
          'grenades': [
            null,
            'bad-item',
            42,
            {
              'id': '101',
              'title': '合法与超界钳位',
              'type': '2',
              'xRatio': '1.5',
              'yRatio': -0.25,
              'steps': [
                'bad-step',
                {
                  'stepIndex': '1',
                  'title': 999,
                  'description': '站位',
                  'medias': [
                    null,
                    {'localPath': 'a.png', 'type': '1', 'sortOrder': '2'},
                  ],
                },
              ],
            },
            {
              'id': 102,
              'xRatio': double.nan,
              'yRatio': 0.5,
            },
            {
              'id': 103,
              'xRatio': 0.5,
              'yRatio': 'not-a-number',
            },
          ],
        },
      });

      expect(config.x, 240.5);
      expect(config.y, 100.0);
      expect(config.sizeIndex, 2);
      expect(config.opacity, 0.9);
      expect(config.navSpeedLevel, 1);
      expect(config.useLegacyIcons, isFalse);
      expect(config.hotkeys, isEmpty);

      final snap = config.mapSnapshot!;
      expect(snap.mapId, 7);
      expect(snap.mapName, '');
      expect(snap.layerId, 0);
      expect(snap.layerAssetPath, '');
      expect(snap.grenades, hasLength(1));
      expect(snap.grenades.single.id, 101);
      expect(snap.grenades.single.type, 2);
      expect(snap.grenades.single.xRatio, 1.0);
      expect(snap.grenades.single.yRatio, 0.0);
      expect(snap.grenades.single.steps, hasLength(1));
      expect(snap.grenades.single.steps.single.stepIndex, 1);
      expect(snap.grenades.single.steps.single.title, '');
      expect(snap.grenades.single.steps.single.medias, hasLength(1));
      expect(snap.grenades.single.steps.single.medias.single.type, 1);
      expect(snap.grenades.single.steps.single.medias.single.sortOrder, 2);

      final fallbackGrenade = OverlayGrenadeItem.fromJson({
        'id': double.infinity,
        'xRatio': double.nan,
        'yRatio': 'bad',
        'steps': 'not-a-list',
      });
      expect(fallbackGrenade.id, 0);
      expect(fallbackGrenade.xRatio, 0.0);
      expect(fallbackGrenade.yRatio, 0.0);
      expect(fallbackGrenade.steps, isEmpty);
    });
  });

  group('CloudPackage & CloudPackageIndex', () {
    test(
        'CloudPackage parses defaults, serializes conditionally, and picks URL',
        () {
      final minimal = CloudPackage.fromJson({
        'id': 'pkg-1',
        'name': 'Mirage Basics',
        'url': 'https://r2.example.com/mirage.cs2pkg',
      });
      expect(minimal.description, '');
      expect(minimal.author, '未知');
      expect(minimal.map, isNull);
      expect(minimal.version, '1.0.0');
      expect(minimal.updated, '');
      expect(minimal.cdnUrl, isNull);
      expect(
          minimal.getDownloadUrl(true), 'https://r2.example.com/mirage.cs2pkg');
      expect(minimal.toJson().containsKey('cdnUrl'), isFalse);

      const withEmptyCdn = CloudPackage(
        id: 'pkg-2',
        name: 'Dust2',
        description: 'Desc',
        author: 'Tester',
        map: 'dust2',
        version: '2.1.0',
        updated: '2026-01-01',
        url: 'https://main.example.com/d2.cs2pkg',
        cdnUrl: '',
      );
      expect(
        withEmptyCdn.getDownloadUrl(true),
        'https://main.example.com/d2.cs2pkg',
      );

      const withCdn = CloudPackage(
        id: 'pkg-3',
        name: 'Anubis',
        description: 'Desc',
        author: 'Author',
        version: '1.2.0',
        updated: '2026-02-01',
        url: 'https://main.example.com/anubis.cs2pkg',
        cdnUrl: 'https://cdn.example.com/anubis.cs2pkg',
      );
      expect(
        withCdn.getDownloadUrl(true),
        'https://cdn.example.com/anubis.cs2pkg',
      );
      expect(
        withCdn.getDownloadUrl(false),
        'https://main.example.com/anubis.cs2pkg',
      );

      final json = withCdn.toJson();
      expect(json['cdnUrl'], 'https://cdn.example.com/anubis.cs2pkg');
      final roundTrip = CloudPackage.fromJson(json);
      expect(roundTrip.id, withCdn.id);
      expect(roundTrip.version, '1.2.0');
      expect(roundTrip.cdnUrl, withCdn.cdnUrl);
    });

    test('CloudPackageIndex parses full and empty payloads', () {
      final emptyIndex = CloudPackageIndex.fromJson(const {});
      expect(emptyIndex.version, 1);
      expect(emptyIndex.updated, isNull);
      expect(emptyIndex.sources, isEmpty);
      expect(emptyIndex.packages, isEmpty);

      final index = CloudPackageIndex.fromJson({
        'version': 2,
        'updated': '2026-03-01',
        'sources': ['contrib/a.json'],
        'packages': [
          {
            'id': 'p1',
            'name': 'Pkg 1',
            'url': 'https://example.com/p1.cs2pkg',
            'map': 'ancient',
          },
        ],
      });
      expect(index.version, 2);
      expect(index.updated, '2026-03-01');
      expect(index.sources, ['contrib/a.json']);
      expect(index.packages, hasLength(1));
      expect(index.packages.first.map, 'ancient');
      expect(() => (index.packages as List).clear(), throwsUnsupportedError);
    });

    test(
        'CloudPackage.tryFromJson 与 getDownloadUrl 校验 http/https URL、CDN 回退及 map 空白归一化',
        () {
      expect(
        CloudPackage.tryFromJson({
          'id': 'bad-empty-url',
          'name': 'Bad',
          'url': '   ',
        }),
        isNull,
      );
      expect(
        CloudPackage.tryFromJson({
          'id': 'bad-scheme',
          'name': 'Bad',
          'url': 'javascript:alert(1)',
        }),
        isNull,
      );
      expect(
        CloudPackage.tryFromJson({
          'id': 'bad-file',
          'name': 'Bad',
          'url': 'file:///C:/pkg.cs2pkg',
        }),
        isNull,
      );
      expect(
        CloudPackage.tryFromJson({
          'id': 'bad-host',
          'name': 'Bad',
          'url': 'https:///pkg.cs2pkg',
        }),
        isNull,
      );

      final parsed = CloudPackage.tryFromJson({
        'id': 'trimmed-pkg',
        'name': 'Trimmed Pkg',
        'map': '   ',
        'url': '  https://main.example.com/pkg.cs2pkg  ',
        'cdnUrl': '  ftp://cdn.example.com/pkg.cs2pkg  ',
      });
      expect(parsed, isNotNull);
      expect(parsed!.map, isNull);
      expect(parsed.url, 'https://main.example.com/pkg.cs2pkg');
      expect(parsed.cdnUrl, isNull);
      expect(
        parsed.getDownloadUrl(true),
        'https://main.example.com/pkg.cs2pkg',
      );

      final parsedWithValidCdn = CloudPackage.tryFromJson({
        'id': 'valid-cdn-pkg',
        'name': 'Valid CDN Pkg',
        'map': '  mirage  ',
        'url': 'http://main.example.com/pkg.cs2pkg',
        'cdnUrl': '  https://cdn.example.com/pkg.cs2pkg  ',
      });
      expect(parsedWithValidCdn, isNotNull);
      expect(parsedWithValidCdn!.map, 'mirage');
      expect(
        parsedWithValidCdn.cdnUrl,
        'https://cdn.example.com/pkg.cs2pkg',
      );
      expect(
        parsedWithValidCdn.getDownloadUrl(true),
        'https://cdn.example.com/pkg.cs2pkg',
      );
      expect(
        parsedWithValidCdn.getDownloadUrl(false),
        'http://main.example.com/pkg.cs2pkg',
      );

      const constructedInvalidCdn = CloudPackage(
        id: 'ctor-invalid-cdn',
        name: 'Ctor',
        description: '',
        author: 'A',
        version: '1.0.0',
        updated: '',
        url: '  https://main.example.com/ctor.cs2pkg  ',
        cdnUrl: '  javascript:void(0)  ',
      );
      expect(
        constructedInvalidCdn.getDownloadUrl(true),
        'https://main.example.com/ctor.cs2pkg',
      );

      final filteredIndex = CloudPackageIndex.fromJson({
        'version': 1,
        'packages': [
          {
            'id': 'bad',
            'name': 'Bad',
            'url': 'ftp://bad.example.com/a.cs2pkg',
          },
          {
            'id': 'ok',
            'name': 'Ok',
            'url': 'http://ok.example.com/a.cs2pkg',
            'cdnUrl': '   ',
            'map': '',
          },
        ],
      });
      expect(filteredIndex.packages, hasLength(1));
      expect(filteredIndex.packages.single.id, 'ok');
      expect(filteredIndex.packages.single.map, isNull);
      expect(filteredIndex.packages.single.cdnUrl, isNull);
    });
  });

  group('filteredGrenadesProvider', () {
    test('filters grenades by layer, type, team, and favorite reactively',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_provider_filter_');
      final isar = await _openTestIsar(tempDir, 'provider_filter_test');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final layer1 = MapLayer(name: 'L1', assetPath: '', sortOrder: 0);
      final layer2 = MapLayer(name: 'L2', assetPath: '', sortOrder: 1);

      final gSmokeAllFav = Grenade(
        title: 'Smoke All Fav',
        type: GrenadeType.smoke,
        team: TeamType.all,
        isFavorite: true,
        xRatio: 0.1,
        yRatio: 0.1,
      );
      final gFlashCt = Grenade(
        title: 'Flash CT',
        type: GrenadeType.flash,
        team: TeamType.ct,
        isFavorite: false,
        xRatio: 0.2,
        yRatio: 0.2,
      );
      final gWallbangTFav = Grenade(
        title: 'Wallbang T Fav',
        type: GrenadeType.wallbang,
        team: TeamType.t,
        isFavorite: true,
        xRatio: 0.3,
        yRatio: 0.3,
      );
      final gOtherLayer = Grenade(
        title: 'Other Layer',
        type: GrenadeType.smoke,
        team: TeamType.all,
        isFavorite: true,
        xRatio: 0.4,
        yRatio: 0.4,
      );

      await isar.writeTxn(() async {
        await isar.mapLayers.putAll([layer1, layer2]);
        await isar.grenades
            .putAll([gSmokeAllFav, gFlashCt, gWallbangTFav, gOtherLayer]);

        gSmokeAllFav.layer.value = layer1;
        gFlashCt.layer.value = layer1;
        gWallbangTFav.layer.value = layer1;
        gOtherLayer.layer.value = layer2;

        await gSmokeAllFav.layer.save();
        await gFlashCt.layer.save();
        await gWallbangTFav.layer.save();
        await gOtherLayer.layer.save();
      });

      final container = ProviderContainer(
        overrides: [isarProvider.overrideWithValue(isar)],
      );
      addTearDown(container.dispose);

      // 保持 autoDispose Provider 订阅以接收异步更新
      final keepAliveSub = container.listen(
        filteredGrenadesProvider(layer1.id),
        (_, __) {},
        fireImmediately: true,
      );
      addTearDown(keepAliveSub.close);

      final initial = await _waitForFilteredData(
        container,
        layer1.id,
        (list) => list.length == 3,
      );
      expect(
        initial.map((g) => g.title),
        unorderedEquals(['Smoke All Fav', 'Flash CT', 'Wallbang T Fav']),
      );

      container.read(typeFilterProvider.notifier).state = {
        GrenadeType.smoke,
        GrenadeType.wallbang,
      };
      expect(
        container
            .read(filteredGrenadesProvider(layer1.id))
            .requireValue
            .map((g) => g.title),
        unorderedEquals(['Smoke All Fav', 'Wallbang T Fav']),
      );

      container.read(teamFilterProvider.notifier).state = TeamType.onlyAll;
      expect(
        container
            .read(filteredGrenadesProvider(layer1.id))
            .requireValue
            .map((g) => g.title),
        ['Smoke All Fav'],
      );

      container.read(typeFilterProvider.notifier).state = {
        GrenadeType.smoke,
        GrenadeType.flash,
        GrenadeType.molotov,
        GrenadeType.he,
        GrenadeType.wallbang,
      };
      container.read(teamFilterProvider.notifier).state = TeamType.ct;
      expect(
        container
            .read(filteredGrenadesProvider(layer1.id))
            .requireValue
            .map((g) => g.title),
        ['Flash CT'],
      );

      container.read(teamFilterProvider.notifier).state = TeamType.t;
      expect(
        container
            .read(filteredGrenadesProvider(layer1.id))
            .requireValue
            .map((g) => g.title),
        ['Wallbang T Fav'],
      );

      container.read(teamFilterProvider.notifier).state = TeamType.all;
      container.read(onlyFavoritesProvider.notifier).state = true;
      expect(
        container
            .read(filteredGrenadesProvider(layer1.id))
            .requireValue
            .map((g) => g.title),
        unorderedEquals(['Smoke All Fav', 'Wallbang T Fav']),
      );

      final gMolotovAllFav = Grenade(
        title: 'Molotov All Fav',
        type: GrenadeType.molotov,
        team: TeamType.all,
        isFavorite: true,
        xRatio: 0.5,
        yRatio: 0.5,
      );
      await isar.writeTxn(() async {
        await isar.grenades.put(gMolotovAllFav);
        gMolotovAllFav.layer.value = layer1;
        await gMolotovAllFav.layer.save();
      });

      final updated = await _waitForFilteredData(
        container,
        layer1.id,
        (list) => list.any((g) => g.title == 'Molotov All Fav'),
      );
      expect(
        updated.map((g) => g.title),
        unorderedEquals(['Smoke All Fav', 'Wallbang T Fav', 'Molotov All Fav']),
      );
    });
  });

  group('R58 map_providers 关库并发查询与 Watch 流异常防护', () {
    test('R58-2 loadBoundTagIdsOnMap、loadValidTagIds 与 tagMatchedGrenadeIdsProvider 关库降级与开库抛错',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r58_map_query_');
      final realIsar = await _openTestIsar(tempDir, 'r58_map_query_test');
      addTearDown(() async {
        if (realIsar.isOpen) {
          await realIsar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final gameMap = GameMap(name: 'Mirage', iconPath: '', backgroundPath: '');
      final layer = MapLayer(name: 'L1', assetPath: '', sortOrder: 0);
      final grenade = Grenade(
        title: 'A Smoke',
        type: GrenadeType.smoke,
        team: TeamType.all,
        xRatio: 0.2,
        yRatio: 0.2,
      );
      final areaTag = Tag(
        name: 'A区',
        colorValue: 0xFFFF0000,
        dimension: TagDimension.area,
        mapId: 1,
      );
      await realIsar.writeTxn(() async {
        await realIsar.gameMaps.put(gameMap);
        await realIsar.mapLayers.put(layer);
        await realIsar.grenades.put(grenade);
        layer.map.value = gameMap;
        await layer.map.save();
        grenade.layer.value = layer;
        await grenade.layer.save();
        areaTag.mapId = gameMap.id;
        await realIsar.tags.put(areaTag);
        await realIsar.grenadeTags.put(
          GrenadeTag(grenadeId: grenade.id, tagId: areaTag.id),
        );
      });

      // 1) 正常开库时应完整返回绑定标签与匹配道具
      final openBound = await loadBoundTagIdsOnMap(realIsar, gameMap.id);
      expect(openBound, equals({areaTag.id}));
      final openValid = await loadValidTagIds(realIsar, [areaTag.id]);
      expect(openValid, equals({areaTag.id}));

      // 2) 通过故障注入代理验证 IsarError 在开库时正常抛出、关库时安全降级
      final proxyIsar = _FaultInjectingIsar(realIsar);
      proxyIsar.throwOnQuery = () {
        if (proxyIsar.closeOnNextQuery) {
          proxyIsar.isOpenOverride = false;
        }
        throw IsarError('simulated query error');
      };

      // 开库态 IsarError 必须原样 rethrow
      proxyIsar.isOpenOverride = true;
      proxyIsar.closeOnNextQuery = false;
      await expectLater(
        loadBoundTagIdsOnMap(proxyIsar, gameMap.id),
        throwsA(isA<IsarError>()),
      );
      await expectLater(
        loadValidTagIds(proxyIsar, [areaTag.id]),
        throwsA(isA<IsarError>()),
      );

      final openContainer = ProviderContainer(
        overrides: [isarProvider.overrideWithValue(proxyIsar)],
      );
      addTearDown(openContainer.dispose);
      openContainer.read(selectedTagIdsProvider.notifier).state = {areaTag.id};
      await expectLater(
        openContainer.read(tagMatchedGrenadeIdsProvider.future),
        throwsA(isA<IsarError>()),
      );

      // 关库竞态下 IsarError 应安全降级为空集合或 null
      proxyIsar.isOpenOverride = true;
      proxyIsar.closeOnNextQuery = true;
      expect(await loadBoundTagIdsOnMap(proxyIsar, gameMap.id), isEmpty);

      proxyIsar.isOpenOverride = true;
      proxyIsar.closeOnNextQuery = true;
      expect(await loadValidTagIds(proxyIsar, [areaTag.id]), isEmpty);

      proxyIsar.isOpenOverride = true;
      proxyIsar.closeOnNextQuery = true;
      final closedContainer = ProviderContainer(
        overrides: [isarProvider.overrideWithValue(proxyIsar)],
      );
      addTearDown(closedContainer.dispose);
      closedContainer.read(selectedTagIdsProvider.notifier).state = {areaTag.id};
      expect(
        await closedContainer.read(tagMatchedGrenadeIdsProvider.future),
        isNull,
      );
    });

    test('R58-2 grenadeTagRevisionProvider 与 mapFilteredGrenadesProvider Watch 异常与 asyncMap 防护',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r58_map_watch_');
      final realIsar = await _openTestIsar(tempDir, 'r58_map_watch_test');
      addTearDown(() async {
        if (realIsar.isOpen) {
          await realIsar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final layer = MapLayer(name: 'L1', assetPath: '', sortOrder: 0);
      final grenade = Grenade(
        title: 'Watch Smoke',
        type: GrenadeType.smoke,
        team: TeamType.all,
        xRatio: 0.3,
        yRatio: 0.3,
      );
      await realIsar.writeTxn(() async {
        await realIsar.mapLayers.put(layer);
        await realIsar.grenades.put(grenade);
        grenade.layer.value = layer;
        await grenade.layer.save();
      });

      // 1) grenadeTagRevisionProvider watchLazy onError: 关库静默、开库报错
      final proxyForClosed = _FaultInjectingIsar(realIsar);
      final closedRevContainer = ProviderContainer(
        overrides: [isarProvider.overrideWithValue(proxyForClosed)],
      );
      addTearDown(closedRevContainer.dispose);
      final revStatesClosed = <AsyncValue<int>>[];
      final revSubClosed = closedRevContainer.listen<AsyncValue<int>>(
        grenadeTagRevisionProvider,
        (_, next) => revStatesClosed.add(next),
        fireImmediately: true,
      );
      addTearDown(revSubClosed.close);
      await Future<void>.delayed(Duration.zero);

      proxyForClosed.isOpenOverride = false;
      proxyForClosed.emitWatchLazyError(IsarError('closed lazy error'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(revStatesClosed.any((s) => s.hasError), isFalse);

      final proxyForOpen = _FaultInjectingIsar(realIsar);
      final openRevContainer = ProviderContainer(
        overrides: [isarProvider.overrideWithValue(proxyForOpen)],
      );
      addTearDown(openRevContainer.dispose);
      final revErrorCompleter = Completer<Object>();
      final revSubOpen = openRevContainer.listen<AsyncValue<int>>(
        grenadeTagRevisionProvider,
        (_, next) {
          if (next.hasError && !revErrorCompleter.isCompleted) {
            revErrorCompleter.complete(next.error!);
          }
        },
        fireImmediately: true,
      );
      addTearDown(revSubOpen.close);
      await Future<void>.delayed(Duration.zero);

      proxyForOpen.emitWatchLazyError(IsarError('open lazy error'));
      expect(
        await revErrorCompleter.future.timeout(const Duration(seconds: 2)),
        isA<IsarError>(),
      );

      // 2) mapFilteredGrenadesProvider watch onError: 关库静默、开库报错
      final proxyWatchClosed = _FaultInjectingIsar(realIsar);
      final mapWatchClosedContainer = ProviderContainer(
        overrides: [isarProvider.overrideWithValue(proxyWatchClosed)],
      );
      addTearDown(mapWatchClosedContainer.dispose);
      final mapStatesClosed = <AsyncValue<List<Grenade>>>[];
      final mapSubClosed = mapWatchClosedContainer.listen<AsyncValue<List<Grenade>>>(
        mapFilteredGrenadesProvider(layer.id),
        (_, next) => mapStatesClosed.add(next),
        fireImmediately: true,
      );
      addTearDown(mapSubClosed.close);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      proxyWatchClosed.isOpenOverride = false;
      proxyWatchClosed.emitWatchQueryError(IsarError('closed watch error'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(mapStatesClosed.any((s) => s.hasError), isFalse);

      final proxyWatchOpen = _FaultInjectingIsar(realIsar);
      final mapWatchOpenContainer = ProviderContainer(
        overrides: [isarProvider.overrideWithValue(proxyWatchOpen)],
      );
      addTearDown(mapWatchOpenContainer.dispose);
      final mapErrorCompleter = Completer<Object>();
      final mapSubOpen = mapWatchOpenContainer.listen<AsyncValue<List<Grenade>>>(
        mapFilteredGrenadesProvider(layer.id),
        (_, next) {
          if (next.hasError && !mapErrorCompleter.isCompleted) {
            mapErrorCompleter.complete(next.error!);
          }
        },
        fireImmediately: true,
      );
      addTearDown(mapSubOpen.close);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      proxyWatchOpen.emitWatchQueryError(IsarError('open watch error'));
      expect(
        await mapErrorCompleter.future.timeout(const Duration(seconds: 2)),
        isA<IsarError>(),
      );

      // 3) mapFilteredGrenadesProvider asyncMap: tagMatchedGrenadeIdsProvider 抛 IsarError 时开库报错、关库降级 []
      final openTagCompleter = Completer<Set<int>?>();
      final openAsyncContainer = ProviderContainer(
        overrides: [
          isarProvider.overrideWithValue(realIsar),
          tagMatchedGrenadeIdsProvider
              .overrideWith((ref) => openTagCompleter.future),
        ],
      );
      addTearDown(openAsyncContainer.dispose);
      final asyncMapErrorCompleter = Completer<Object>();
      final openAsyncSub = openAsyncContainer.listen<AsyncValue<List<Grenade>>>(
        mapFilteredGrenadesProvider(layer.id),
        (_, next) {
          if (next.hasError && !asyncMapErrorCompleter.isCompleted) {
            asyncMapErrorCompleter.complete(next.error!);
          }
        },
        fireImmediately: true,
      );
      addTearDown(openAsyncSub.close);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      openTagCompleter.completeError(IsarError('open asyncMap error'));
      expect(
        await asyncMapErrorCompleter.future.timeout(const Duration(seconds: 2)),
        isA<IsarError>(),
      );

      final closedTagCompleter = Completer<Set<int>?>();
      final closedAsyncContainer = ProviderContainer(
        overrides: [
          isarProvider.overrideWithValue(realIsar),
          tagMatchedGrenadeIdsProvider
              .overrideWith((ref) => closedTagCompleter.future),
        ],
      );
      addTearDown(closedAsyncContainer.dispose);
      final closedDataCompleter = Completer<List<Grenade>>();
      final closedStates = <AsyncValue<List<Grenade>>>[];
      final closedAsyncSub =
          closedAsyncContainer.listen<AsyncValue<List<Grenade>>>(
        mapFilteredGrenadesProvider(layer.id),
        (_, next) {
          closedStates.add(next);
          next.whenData((list) {
            if (!closedDataCompleter.isCompleted) {
              closedDataCompleter.complete(list);
            }
          });
        },
        fireImmediately: true,
      );
      addTearDown(closedAsyncSub.close);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      await realIsar.close(deleteFromDisk: true);
      closedTagCompleter.completeError(IsarError('closed asyncMap error'));
      final degraded =
          await closedDataCompleter.future.timeout(const Duration(seconds: 2));
      expect(degraded, isEmpty);
      expect(closedStates.any((s) => s.hasError), isFalse);
    });
  });

  group('Dual-floor F1 underlay resolution & overlay state gating', () {
    test('resolveDualFloorUnderlayPath returns F2 asset only for F1 when enabled',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_dual_floor_underlay_');
      final isar = await _openTestIsar(tempDir, 'dual_floor_underlay_test');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      late GameMap dualMap;
      late MapLayer lowerLayer;
      late MapLayer upperLayer;
      late GameMap singleMap;
      late MapLayer singleLayer;

      await isar.writeTxn(() async {
        dualMap = GameMap(name: 'Vertigo');
        lowerLayer = MapLayer(
          name: 'Level 50 (Lower)',
          assetPath: 'assets/maps/vertigo_lower.png',
          sortOrder: 0,
        );
        upperLayer = MapLayer(
          name: 'Level 51 (Upper)',
          assetPath: 'assets/maps/vertigo_upper.png',
          sortOrder: 1,
        );
        await isar.gameMaps.put(dualMap);
        await isar.mapLayers.putAll([lowerLayer, upperLayer]);
        dualMap.layers.addAll([lowerLayer, upperLayer]);
        await dualMap.layers.save();

        singleMap = GameMap(name: 'Mirage');
        singleLayer = MapLayer(
          name: 'Default',
          assetPath: 'assets/maps/mirage.png',
          sortOrder: 0,
        );
        await isar.gameMaps.put(singleMap);
        await isar.mapLayers.put(singleLayer);
        singleMap.layers.add(singleLayer);
        await singleMap.layers.save();
      });

      expect(
        resolveDualFloorUnderlayPath(
          enabled: false,
          currentLayer: lowerLayer,
          knownLayers: [lowerLayer, upperLayer],
        ),
        isNull,
      );
      expect(
        resolveDualFloorUnderlayPath(
          enabled: true,
          currentLayer: lowerLayer,
          knownLayers: [upperLayer, lowerLayer],
        ),
        'assets/maps/vertigo_upper.png',
      );
      // 未传 knownLayers 时通过 Isar 关联自动反查双层结构
      expect(
        resolveDualFloorUnderlayPath(
          enabled: true,
          currentLayer: lowerLayer,
        ),
        'assets/maps/vertigo_upper.png',
      );
      expect(
        resolveDualFloorUnderlayPath(
          enabled: true,
          currentLayer: upperLayer,
          knownLayers: [lowerLayer, upperLayer],
        ),
        isNull,
      );
      expect(
        resolveDualFloorUnderlayPath(
          enabled: true,
          currentLayer: singleLayer,
        ),
        isNull,
      );

      final f1Snap = OverlayMapSnapshot.fromIsar(dualMap, lowerLayer);
      final f2Snap = OverlayMapSnapshot.fromIsar(dualMap, upperLayer);
      expect(f1Snap.upperLayerAssetPath, 'assets/maps/vertigo_upper.png');
      expect(f2Snap.upperLayerAssetPath, isNull);

      final roundTripSnap = OverlayMapSnapshot.fromJson(f1Snap.toJson());
      expect(
        roundTripSnap.upperLayerAssetPath,
        'assets/maps/vertigo_upper.png',
      );

      final overlayState = OverlayStateService();
      addTearDown(overlayState.dispose);
      overlayState.applyMapSnapshot(f1Snap);
      expect(overlayState.upperLayerAssetPath, isNull);
      overlayState.setShowUpperFloorOnLower(true);
      expect(
        overlayState.upperLayerAssetPath,
        'assets/maps/vertigo_upper.png',
      );
      overlayState.applyMapSnapshot(f2Snap);
      expect(overlayState.upperLayerAssetPath, isNull);
    });

    testWidgets('ContainedLayerImage stacks underlay only when underlayPath set',
        (tester) async {
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: ContainedLayerImage(
            path: 'assets/maps/vertigo_lower.png',
            width: 200,
            height: 200,
          ),
        ),
      );
      expect(find.byType(Image), findsOneWidget);
      expect(find.byType(Opacity), findsNothing);

      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: ContainedLayerImage(
            path: 'assets/maps/vertigo_lower.png',
            underlayPath: 'assets/maps/vertigo_upper.png',
            underlayOpacity: 0.55,
            width: 200,
            height: 200,
          ),
        ),
      );
      expect(find.byType(Image), findsNWidgets(2));
      final opacityWidget = tester.widget<Opacity>(find.byType(Opacity));
      expect(opacityWidget.opacity, closeTo(0.55, 1e-6));
    });
  });
}

class _FaultInjectingIsar extends Fake implements Isar {
  final Isar inner;
  bool isOpenOverride = true;
  bool closeOnNextQuery = false;
  void Function()? throwOnQuery;
  final List<void Function(Object)> _lazyErrorEmitters = [];
  final List<void Function(Object)> _queryErrorEmitters = [];

  _FaultInjectingIsar(this.inner);

  @override
  bool get isOpen => isOpenOverride;

  @override
  IsarCollection<T> collection<T>() =>
      _FaultInjectingCollection<T>(this, inner.collection<T>());

  void emitWatchLazyError(Object error) {
    for (final emit in _lazyErrorEmitters) {
      emit(error);
    }
  }

  void emitWatchQueryError(Object error) {
    for (final emit in _queryErrorEmitters) {
      emit(error);
    }
  }
}

class _FaultInjectingCollection<OBJ> extends Fake
    implements IsarCollection<OBJ> {
  final _FaultInjectingIsar proxyIsar;
  final IsarCollection<OBJ> inner;

  _FaultInjectingCollection(this.proxyIsar, this.inner);

  @override
  Isar get isar => proxyIsar;

  @override
  CollectionSchema<OBJ> get schema => inner.schema;

  @override
  Future<List<OBJ?>> getAll(List<Id> ids) {
    proxyIsar.throwOnQuery?.call();
    return inner.getAll(ids);
  }

  @override
  Stream<void> watchLazy({bool fireImmediately = false}) {
    final ctrl = StreamController<void>();
    proxyIsar._lazyErrorEmitters.add((error) {
      if (!ctrl.isClosed) {
        ctrl.addError(error);
      }
    });
    final sub = inner.watchLazy(fireImmediately: fireImmediately).listen(
          ctrl.add,
          onError: ctrl.addError,
        );
    ctrl.onCancel = () async {
      await sub.cancel();
      await ctrl.close();
    };
    return ctrl.stream;
  }

  @override
  QueryBuilder<OBJ, OBJ, QWhere> where({
    bool distinct = false,
    Sort sort = Sort.asc,
  }) {
    final qb = QueryBuilderInternal(
      collection: this,
      whereDistinct: distinct,
      whereSort: sort,
    );
    return QueryBuilder(qb);
  }

  @override
  QueryBuilder<OBJ, OBJ, QFilterCondition> filter() => where().filter();

  @override
  Query<R> buildQuery<R>({
    List<WhereClause> whereClauses = const [],
    bool whereDistinct = false,
    Sort whereSort = Sort.asc,
    FilterOperation? filter,
    List<SortProperty> sortBy = const [],
    List<DistinctProperty> distinctBy = const [],
    int? offset,
    int? limit,
    String? property,
  }) {
    // ignore: experimental_member_use
    final innerQuery = inner.buildQuery<R>(
      whereClauses: whereClauses,
      whereDistinct: whereDistinct,
      whereSort: whereSort,
      filter: filter,
      sortBy: sortBy,
      distinctBy: distinctBy,
      offset: offset,
      limit: limit,
      property: property,
    );
    return _FaultInjectingQuery<R>(proxyIsar, innerQuery);
  }
}

class _FaultInjectingQuery<T> extends Fake implements Query<T> {
  final _FaultInjectingIsar proxyIsar;
  final Query<T> inner;

  _FaultInjectingQuery(this.proxyIsar, this.inner);

  @override
  Isar get isar => proxyIsar;

  @override
  Future<List<T>> findAll() {
    proxyIsar.throwOnQuery?.call();
    return inner.findAll();
  }

  @override
  Future<T?> findFirst() {
    proxyIsar.throwOnQuery?.call();
    return inner.findFirst();
  }

  @override
  Stream<List<T>> watch({bool fireImmediately = false}) {
    final ctrl = StreamController<List<T>>();
    proxyIsar._queryErrorEmitters.add((error) {
      if (!ctrl.isClosed) {
        ctrl.addError(error);
      }
    });
    final sub = inner.watch(fireImmediately: fireImmediately).listen(
          ctrl.add,
          onError: ctrl.addError,
        );
    ctrl.onCancel = () async {
      await sub.cancel();
      await ctrl.close();
    };
    return ctrl.stream;
  }
}
